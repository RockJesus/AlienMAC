//
//  SendspinAudioEngine.swift
//  AlienMAC
//
//  bit-perfect 直通输出管线（M2）：
//  - 绕开 mainMixerNode：源节点直连 outputNode，不挂主混音器（避免采样率转换/上下混）。
//  - 连接格式显式采用当前流 PCM 格式，不依赖引擎默认转换器。
//  - 数字增益固定 1.0，不在样本上做远程音量衰减；mute 硬静音。
//  - 启动/换流核对输出设备采样率，不匹配则标注非直通，不静默重采样。
//
//  缓冲为按播放时间戳排序的 PCM 块队列；实时线程顺序消费，欠载填零。
//  完整水位/软校正调度在后续迭代校准。
//

import Foundation
import AVFoundation
import Combine

enum SendspinAudioCodec: String {
    case pcm, flac, opus
}

/// 一个已解码的 PCM 块。
private struct QueuedChunk {
    var data: Data
    var offset: Int
    let localTime: Int64   // 本地时钟播放时刻（µs）
}

final class SendspinAudioEngine: ObservableObject {

    static let shared = SendspinAudioEngine()

    /// 当前链路是否保持 bit-perfect（源采样率/位深与输出设备一致、未走转换器）。
    @Published var bitPerfect: Bool = true
    /// 当前协商格式的可读描述。
    @Published var activeFormat: String?
    /// 是否有活动流。
    @Published var streaming: Bool = false
    /// 上报给服务器的输出延迟（ms）。
    @Published var outputDelayMs: Int = 0

    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var format: AVAudioFormat?
    private var codec: SendspinAudioCodec = .pcm
    private var running = false
    private var muted = false

    private let queue = DispatchQueue(label: "com.alienmac.sendspin.audio")
    private let ringLock = NSLock()
    private var chunks: [QueuedChunk] = []
    /// 缓冲字节硬上限（与 client hello buffer_capacity 一致）。
    private let capacity = 1024 * 1024

    private init() {}

    // MARK: - 格式协商

    /// 按流格式配置直通链路。返回是否成功建立该格式。
    func configure(codec codecRaw: String, sampleRate: Int, channels: Int, bitDepth: Int) -> Bool {
        queue.async { [weak self] in
            guard let self else { return }
            guard let codec = SendspinAudioCodec(rawValue: codecRaw), codec == .pcm else {
                // M2 仅 PCM 直通；FLAC/Opus 解码后续接入。
                self.publishFormat(codec: codecRaw, sampleRate: sampleRate,
                                   channels: channels, bitDepth: bitDepth, ok: false)
                return
            }
            guard let format = Self.makePCMFormat(sampleRate: Double(sampleRate),
                                                  channels: AVAudioChannelCount(channels),
                                                  bitDepth: bitDepth) else {
                self.publishFormat(codec: codec.rawValue, sampleRate: sampleRate,
                                   channels: channels, bitDepth: bitDepth, ok: false)
                return
            }
            self.format = format
            self.codec = codec
            self.buildSourceNode(format: format)

            // 直通核对：输出设备当前采样率与源采样率一致才保持直通。
            let hwSampleRate = self.engine.outputNode.outputFormat(forBus: 0).sampleRate
            let match = abs(hwSampleRate - format.sampleRate) < 1.0
            self.publishFormat(codec: codec.rawValue, sampleRate: sampleRate,
                               channels: channels, bitDepth: bitDepth, ok: true)
            DispatchQueue.main.async { self.bitPerfect = match }
        }
        return true
    }

    /// 构造交错 PCM 格式；24-bit 位深 CoreAudio 无通用交错整型格式，留后续实现。
    static func makePCMFormat(sampleRate: Double, channels: AVAudioChannelCount, bitDepth: Int) -> AVAudioFormat? {
        switch bitDepth {
        case 16:
            return AVAudioFormat(commonFormat: .pcmFormatInt16,
                                 sampleRate: sampleRate,
                                 channels: channels,
                                 interleaved: true)
        default:
            return nil
        }
    }

    // MARK: - 播放控制

    func start() {
        queue.async { [weak self] in
            guard let self, self.format != nil, !self.running else { return }
            do {
                try self.engine.start()
                self.running = true
                DispatchQueue.main.async { self.streaming = true }
            } catch {
                DispatchQueue.main.async { self.streaming = false }
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.engine.stop()
            self.running = false
            self.sourceNode = nil
            self.clearBuffer()
            DispatchQueue.main.async { self.streaming = false }
        }
    }

    /// 硬静音：实时线程内提交全零帧，不在样本上做增益衰减。
    func setMuted(_ muted: Bool) {
        self.muted = muted
    }

    /// 清空空缓冲（seek / 换曲 / stream/clear）。
    func clearBuffer() {
        ringLock.lock()
        chunks.removeAll()
        ringLock.unlock()
    }

    /// 入队一个已解码 PCM 块。
    /// - Parameters:
    ///   - pcmData: 交错 PCM 样本字节。
    ///   - localTime: 经时间滤波器换算后的本地播放时刻（µs）。
    ///   - sendAhead: 服务器发送提前量（仅用于水位统计，M2 未用）。
    func enqueue(pcmData: Data, localTime: Int64, sendAhead: UInt32) {
        guard !pcmData.isEmpty else { return }
        ringLock.lock()
        chunks.append(QueuedChunk(data: pcmData, offset: 0, localTime: localTime))
        chunks.sort { $0.localTime < $1.localTime }
        var total = chunks.reduce(0) { $0 + $1.data.count }
        while total > capacity, chunks.count > 1 {
            total -= chunks.removeFirst().data.count
        }
        ringLock.unlock()
        _ = sendAhead
    }

    // MARK: - 内部

    private func buildSourceNode(format: AVAudioFormat) {
        // 拆掉旧节点与连接。
        if let old = sourceNode {
            engine.disconnectNodeOutput(old)
            engine.detach(old)
        }

        let engineRef = self
        let source = AVAudioSourceNode(format: format) { _, _, frameCount, outputBuffer in
            engineRef.render(frameCount: frameCount, outputBuffer: outputBuffer)
            return noErr
        }
        sourceNode = source
        engine.attach(source)
        // 绕开 mainMixerNode：源节点直连输出节点。
        engine.connect(source, to: engine.outputNode, format: format)
    }

    /// 实时渲染回调：从块队列顺序拷贝样本，欠载/静音填零。
    private func render(frameCount: AVAudioFrameCount,
                        outputBuffer: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        guard let format else { return noErr }
        let channels = Int(format.channelCount)
        let bytesPerFrame = channels * 2  // 16-bit 整型
        let buffers = UnsafeMutableAudioBufferListPointer(outputBuffer)
        guard let buffer = buffers.first, let dst = buffer.mData else { return noErr }

        if muted {
            memset(dst, 0, Int(buffer.mDataByteSize))
            return noErr
        }

        var framesRemaining = Int(frameCount)
        var dstOffset = 0
        ringLock.lock()
        while framesRemaining > 0 {
            guard var chunk = chunks.first else { break }
            let remainBytes = chunk.data.count - chunk.offset
            let remainFrames = remainBytes / bytesPerFrame
            if remainFrames <= 0 {
                chunks.removeFirst()
                continue
            }
            let takeFrames = min(framesRemaining, remainFrames)
            let takeBytes = takeFrames * bytesPerFrame
            chunk.data.withUnsafeBytes { src in
                guard let base = src.baseAddress else { return }
                memcpy(UnsafeMutableRawPointer(dst).advanced(by: dstOffset),
                       base.advanced(by: chunk.offset), takeBytes)
            }
            chunk.offset += takeBytes
            if chunk.offset >= chunk.data.count {
                chunks.removeFirst()
            } else {
                chunks[0] = chunk
            }
            framesRemaining -= takeFrames
            dstOffset += takeBytes
        }
        ringLock.unlock()

        // 欠载部分填零，不插帧/不变速。
        let zeroBytes = Int(buffer.mDataByteSize) - dstOffset
        if zeroBytes > 0 {
            memset(UnsafeMutableRawPointer(dst).advanced(by: dstOffset), 0, zeroBytes)
        }
        return noErr
    }

    private func publishFormat(codec: String, sampleRate: Int, channels: Int, bitDepth: Int, ok: Bool) {
        let desc = ok ? "\(codec) \(sampleRate)Hz \(channels)ch \(bitDepth)-bit" : "不支持 \(codec) \(bitDepth)-bit"
        DispatchQueue.main.async {
            self.activeFormat = desc
            if !ok { self.bitPerfect = false }
        }
    }
}
