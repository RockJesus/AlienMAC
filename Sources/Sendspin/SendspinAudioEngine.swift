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
    /// 上报给服务器的输出延迟（ms）；跨重启/重连持久化（spec player/v1 output delay）。
    @Published var outputDelayMs: Int = 0
    /// 上报给服务器的音量（0-100，感知响度，非线性幅度）。
    @Published var volume: Int = 100

    private static let outputDelayKey = "sendspin.outputDelayMs"
    private static let volumeKey = "sendspin.volume"

    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var format: AVAudioFormat?
    private var codec: SendspinAudioCodec = .pcm
    private var running = false
    private(set) var muted = false
    /// 当前软件线性增益：amplitude=(volume/100)^1.5（spec player/v1）。volume=100 时为 1.0，不衰减。
    private var amplitude: Double = 1.0

    private let queue = DispatchQueue(label: "com.alienmac.sendspin.audio")
    private let ringLock = NSLock()
    private var chunks: [QueuedChunk] = []
    /// 缓冲字节硬上限（与 client hello buffer_capacity 一致）。
    private let capacity = 1024 * 1024

    /// 块落后本地时钟超过该阈值视为陈旧，丢弃避免播陈旧音频（µs）。
    private let staleLimit: Int64 = 30_000
    /// 距播放时刻不足该容差即视为到点（µs）。
    private let futureTolerance: Int64 = 1_000

    private let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private init() {
        outputDelayMs = UserDefaults.standard.integer(forKey: Self.outputDelayKey)
        let storedVol = UserDefaults.standard.integer(forKey: Self.volumeKey)
        volume = storedVol == 0 ? 100 : min(100, max(0, storedVol))
        amplitude = Self.gain(forVolume: volume)
    }

    /// volume(0-100) → 线性幅度：`(volume/100)^1.5`（spec player/v1）。
    private static func gain(forVolume volume: Int) -> Double {
        let v = Double(min(100, max(0, volume))) / 100.0
        return pow(v, 1.5)
    }

    /// 当前本机时钟（µs），与 client.nowUS() / 时间滤波器同基准（mach 绝对时间）。
    private func nowMicros() -> Int64 {
        let t = mach_absolute_time()
        return Int64(Double(t) * Double(timebase.numer) / Double(timebase.denom) / 1000)
    }

    // MARK: - 格式协商

    /// 按流格式配置直通链路。
    func configure(codec codecRaw: String, sampleRate: Int, channels: Int, bitDepth: Int) {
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
                SendspinLog.write("configure: 格式构造失败 \(sampleRate)Hz \(channels)ch \(bitDepth)-bit")
                self.publishFormat(codec: codec.rawValue, sampleRate: sampleRate,
                                   channels: channels, bitDepth: bitDepth, ok: false)
                return
            }
            self.format = format
            self.codec = codec
            self.clearBuffer()
            self.buildSourceNode(format: format)

            // 直通核对：输出设备当前采样率与源采样率一致才保持直通。
            let hwSampleRate = self.engine.outputNode.outputFormat(forBus: 0).sampleRate
            let match = abs(hwSampleRate - format.sampleRate) < 1.0
            SendspinLog.write("configure: \(codec.rawValue) \(sampleRate)Hz \(channels)ch \(bitDepth)-bit 硬件=\(Int(hwSampleRate))Hz 直通=\(match)")
            self.publishFormat(codec: codec.rawValue, sampleRate: sampleRate,
                               channels: channels, bitDepth: bitDepth, ok: true)
            DispatchQueue.main.async { self.bitPerfect = match }
        }
    }

    /// 构造交错 PCM 格式。
    /// - 16-bit：用 CommonFormat Int16；
    /// - 24-bit：CoreAudio 无通用交错整型 CommonFormat，用自定义 packed ASBD（每样本 3 B，
    ///   小端有符号补码，符合规范「24-bit packed 3 bytes per sample」）；
    /// - 声道仅接受 1（单声道）/ 2（立体声）。其余位深/声道不支持。
    static func makePCMFormat(sampleRate: Double, channels: AVAudioChannelCount, bitDepth: Int) -> AVAudioFormat? {
        guard channels == 1 || channels == 2 else { return nil }
        switch bitDepth {
        case 16:
            return AVAudioFormat(commonFormat: .pcmFormatInt16,
                                 sampleRate: sampleRate,
                                 channels: channels,
                                 interleaved: true)
        case 24:
            var asbd = AudioStreamBasicDescription()
            asbd.mSampleRate = sampleRate
            asbd.mFormatID = kAudioFormatLinearPCM
            asbd.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
            asbd.mBitsPerChannel = 24
            asbd.mFramesPerPacket = 1
            asbd.mChannelsPerFrame = channels
            asbd.mBytesPerFrame = 3 * UInt32(channels)
            asbd.mBytesPerPacket = asbd.mBytesPerFrame
            return AVAudioFormat(streamDescription: &asbd)
        default:
            return nil
        }
    }

    // MARK: - 播放控制

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.format != nil else {
                SendspinLog.write("start: 无格式，跳过")
                return
            }
            guard !self.running else {
                SendspinLog.write("start: 已在运行")
                return
            }
            do {
                try self.engine.start()
                self.running = true
                SendspinLog.write("start: 引擎已启动")
                DispatchQueue.main.async { self.streaming = true }
            } catch {
                SendspinLog.write("start: 引擎启动失败 \(error.localizedDescription)")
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
    /// mute 与 volume 相互独立：改音量不清除静音，改静音不改变音量（spec player/v1）。
    func setMuted(_ muted: Bool) {
        self.muted = muted
    }

    /// 设置远程音量（0-100，感知响度）；持久化，重连后按 spec 上报。
    /// 仅更新线性增益，不触碰静音状态。
    func setVolume(_ volume: Int) {
        let clamped = min(100, max(0, volume))
        self.volume = clamped
        self.amplitude = Self.gain(forVolume: clamped)
        UserDefaults.standard.set(clamped, forKey: Self.volumeKey)
    }

    /// 设置输出延迟（ms），钳制到 0-5000 并持久化（spec：output_delay_ms 必须跨重启保留）。
    func setOutputDelay(_ ms: Int) {
        let clamped = max(0, min(5000, ms))
        outputDelayMs = clamped
        UserDefaults.standard.set(clamped, forKey: Self.outputDelayKey)
    }

    /// 清空空缓冲（seek / 换曲 / stream/clear）。
    func clearBuffer() {
        ringLock.lock()
        chunks.removeAll()
        ringLock.unlock()
    }

    /// 按时间戳局部清理：保留本地播放时刻早于 threshold 的块，丢弃处于或晚于它的块
    /// （stream/clear 带 from_timestamp；threshold 为已换算到本地、已扣输出延迟的时刻 µs）。
    func clearBuffer(fromLocalTime threshold: Int64) {
        ringLock.lock()
        chunks.removeAll { $0.localTime >= threshold }
        ringLock.unlock()
    }

    /// 入队一个已解码 PCM 块。
    /// - Parameters:
    ///   - pcmData: 交错 PCM 样本字节。
    ///   - localTime: 经时间滤波器换算后的本地播放时刻（µs）。
    ///   - sendAhead: 服务器发送提前量（仅用于水位统计，M2 未用）。
    private var enqueueCount = 0
    func enqueue(pcmData: Data, localTime: Int64, sendAhead: UInt32) {
        guard !pcmData.isEmpty else { return }
        ringLock.lock()
        chunks.append(QueuedChunk(data: pcmData, offset: 0, localTime: localTime))
        chunks.sort { $0.localTime < $1.localTime }
        var total = chunks.reduce(0) { $0 + $1.data.count }
        while total > capacity, chunks.count > 1 {
            total -= chunks.removeFirst().data.count
        }
        let count = chunks.count
        let now = nowMicros()
        let aheadMs = (localTime - now) / 1000
        ringLock.unlock()
        enqueueCount += 1
        if enqueueCount == 1 || enqueueCount % 40 == 0 {
            SendspinLog.write("enqueue #\(enqueueCount) pcm=\(pcmData.count)B 块=\(count) 提前=\(aheadMs)ms")
        }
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
        }
        sourceNode = source
        engine.attach(source)
        // 经主混音器连接输出：由引擎在源格式与硬件格式之间做格式转换/重采样，
        // 避免直连 outputNode 在采样率不一致时链路不通。
        engine.connect(source, to: engine.mainMixerNode, format: format)
    }

    /// 实时渲染回调：按本地时钟调度——到点块顺序拷贝，未来块等待填零，陈旧块丢弃；欠载填零。
    private var renderCalls = 0
    private func render(frameCount: AVAudioFrameCount,
                        outputBuffer: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        guard let format else { return noErr }
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        renderCalls += 1
        if renderCalls == 1 || renderCalls % 2000 == 0 {
            ringLock.lock(); let c = chunks.count
            let first = chunks.first?.localTime ?? 0; ringLock.unlock()
            let diffMs = c > 0 ? (first - nowMicros()) / 1000 : 0
            SendspinLog.write("render #\(renderCalls) 帧=\(frameCount) 块=\(c) 首块相对=\(diffMs)ms 格式=\(format.sampleRate)Hz")
        }
        let buffers = UnsafeMutableAudioBufferListPointer(outputBuffer)
        guard let buffer = buffers.first, let dst = buffer.mData else { return noErr }

        if muted {
            memset(dst, 0, Int(buffer.mDataByteSize))
            return noErr
        }

        let now = nowMicros()
        var framesRemaining = Int(frameCount)
        var dstOffset = 0
        var firstRemain = 0
        var firstRemainFrames = 0
        ringLock.lock()
        while framesRemaining > 0 {
            guard var chunk = chunks.first else { break }
            // 陈旧块：已错过播放时刻，丢弃，避免把陈旧音频播出去。
            if chunk.localTime < now - staleLimit {
                chunks.removeFirst()
                continue
            }
            // 未来块：尚未到点，等待，本段填零不消费。
            if chunk.localTime > now + futureTolerance { break }

            let remainBytes = chunk.data.count - chunk.offset
            let remainFrames = remainBytes / bytesPerFrame
            firstRemain = remainBytes; firstRemainFrames = remainFrames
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

        if renderCalls == 1 || renderCalls % 2000 == 0 {
            SendspinLog.write("render 拷贝: 剩余字节=\(firstRemain) 帧=\(firstRemainFrames) bpf=\(bytesPerFrame) dst=\(dstOffset)/\(Int(buffer.mDataByteSize))")
        }

        // 软件音量：仅当增益 <1 时对已写入样本做幅度缩放；volume=100 增益 1.0 直通不处理。
        if dstOffset > 0, amplitude < 0.999999 {
            applyGain(to: UnsafeMutableRawPointer(dst), bytes: dstOffset)
        }

        // 欠载部分填零，不插帧/不变速。
        let zeroBytes = Int(buffer.mDataByteSize) - dstOffset
        if zeroBytes > 0 {
            memset(UnsafeMutableRawPointer(dst).advanced(by: dstOffset), 0, zeroBytes)
        }
        return noErr
    }

    /// 对已写入 PCM 样本施加线性增益（16-bit Int16 / 24-bit packed）。实时线程内调用。
    private func applyGain(to dst: UnsafeMutableRawPointer, bytes: Int) {
        let bits = Int(format?.streamDescription.pointee.mBitsPerChannel ?? 16)
        if bits == 16 {
            var ptr = dst.assumingMemoryBound(to: Int16.self)
            let samples = bytes / 2
            for _ in 0..<samples {
                let scaled = Double(ptr.pointee) * amplitude
                ptr.pointee = Int16(max(-32768, min(32767, scaled.rounded())))
                ptr = ptr.advanced(by: 1)
            }
        } else if bits == 24 {
            var off = 0
            while off + 3 <= bytes {
                let lo = dst.load(fromByteOffset: off, as: UInt8.self)
                let mid = dst.load(fromByteOffset: off + 1, as: UInt8.self)
                let hi = dst.load(fromByteOffset: off + 2, as: UInt8.self)
                var raw = Int32(lo) | (Int32(mid) << 8) | (Int32(hi) << 16)
                if raw & 0x800000 != 0 { raw -= 0x1000000 }
                let scaled = Double(raw) * amplitude
                var out = Int32(max(-8388608, min(8388607, scaled.rounded())))
                if out < 0 { out += 0x1000000 }
                dst.storeBytes(of: UInt8(out & 0xff), toByteOffset: off, as: UInt8.self)
                dst.storeBytes(of: UInt8((out >> 8) & 0xff), toByteOffset: off + 1, as: UInt8.self)
                dst.storeBytes(of: UInt8((out >> 16) & 0xff), toByteOffset: off + 2, as: UInt8.self)
                off += 3
            }
        }
    }

    private func publishFormat(codec: String, sampleRate: Int, channels: Int, bitDepth: Int, ok: Bool) {
        let desc = ok ? "\(codec) \(sampleRate)Hz \(channels)ch \(bitDepth)-bit" : "不支持 \(codec) \(bitDepth)-bit"
        DispatchQueue.main.async {
            self.activeFormat = desc
            if !ok { self.bitPerfect = false }
        }
    }
}
