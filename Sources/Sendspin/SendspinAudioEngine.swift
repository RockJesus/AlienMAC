//
//  SendspinAudioEngine.swift
//  AlienMAC
//
//  Sendspin PCM 输出管线（M2）：
//  - AVAudioSourceNode 渲染回调把线路 PCM（16/24-bit 交错）解码为 Float32 填缓冲。
//  - 连接格式交由引擎在源节点与主混音器之间协商（format: nil），避免 SetFormat 抛异常。
//  - 软件音量：amplitude=(volume/100)^1.5，volume=100 增益 1.0 直通不缩放；mute 硬静音。
//  - 显式绑定输出设备；0=跟随系统默认。是否 bit-perfect 由源/硬件采样率是否一致标注。
//
//  缓冲为按播放时间戳排序的 PCM 块队列；实时线程顺序消费，欠载填零。
//  完整水位/软校正调度在后续迭代校准（见 #110 时钟漂移）。
//

import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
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

/// 可用输出设备的只读描述（供设备选择/诊断）。
struct SendspinOutputDevice: Identifiable {
    let id: AudioDeviceID
    let name: String
    let sampleRate: Double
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
    /// 锁定使用的输出设备 ID；0 表示跟随系统默认。
    @Published var outputDeviceID: AudioDeviceID = 0

    private static let outputDelayKey = "sendspin.outputDelayMs"
    private static let volumeKey = "sendspin.volume"
    private static let outputDeviceKey = "sendspin.outputDeviceID"

    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    /// 引擎链路格式（标准 Float32 interleaved，供节点连接与 render 缓冲）。
    private var format: AVAudioFormat?
    /// 线路原始 PCM 参数（解码源样本用）。
    private var sourceBitDepth: Int = 16
    private var sourceChannels: Int = 2
    private var sourceSampleRate: Int = 44100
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
    private let futureTolerance: Int64 = 50_000
    /// 本地管线估算延迟：render 回调把样本写入缓冲到实际从硬件端口出声之间，
    /// 引擎/设备安全缓冲排队所占时间（µs）。调度判定基准叠加该值，使本地
    /// "现在"对齐到计划出声时刻，避免厚缓冲下把未到点块误判为等待而填零。
    private var pipelineLatencyUs: Int64 = 30_000

    private var timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private init() {
        outputDelayMs = UserDefaults.standard.integer(forKey: Self.outputDelayKey)
        let storedVol = UserDefaults.standard.integer(forKey: Self.volumeKey)
        volume = storedVol == 0 ? 100 : min(100, max(0, storedVol))
        amplitude = Self.gain(forVolume: volume)
        let storedDev = UserDefaults.standard.integer(forKey: Self.outputDeviceKey)
        outputDeviceID = AudioDeviceID(storedDev)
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
        SendspinLog.write("configure: 入口 codec=\(codecRaw) \(sampleRate)Hz \(channels)ch \(bitDepth)-bit")
        queue.async { [weak self] in
            guard let self else { SendspinLog.write("configure: block weak-self 为 nil"); return }
            SendspinLog.write("configure: block 已调度 format=\(self.format != nil)")
            guard let codec = SendspinAudioCodec(rawValue: codecRaw), codec == .pcm else {
                SendspinLog.write("configure: codec 不匹配 raw=\(codecRaw)")
                // M2 仅 PCM 直通；FLAC/Opus 解码后续接入。
                self.publishFormat(codec: codecRaw, sampleRate: sampleRate,
                                   channels: channels, bitDepth: bitDepth, ok: false)
                return
            }
            guard channels == 1 || channels == 2, bitDepth == 16 || bitDepth == 24 else {
                SendspinLog.write("configure: 不支持 \(channels)ch \(bitDepth)-bit")
                self.publishFormat(codec: codec.rawValue, sampleRate: sampleRate,
                                   channels: channels, bitDepth: bitDepth, ok: false)
                return
            }
            // 绑定输出设备；采样率跟随设备当前值，由引擎在源与硬件之间做转换。
            // （设备 SR 自动对齐曲目暂未启用：切换采样率会触发 coreaudiod 重配，
            //  当前调度链路在重配后出现块持续陈旧丢弃，待时钟调度稳定后再开。）
            let targetDev = self.applyOutputDevice()
            SendspinLog.write("configure: 输出设备 \(targetDev) 跟随当前采样率")
            self.engine.prepare()
            let hwOut = self.engine.outputNode.outputFormat(forBus: 0)
            let hwSR = hwOut.sampleRate > 0 ? hwOut.sampleRate : 48000.0
            let match = abs(hwSR - Double(sampleRate)) < 1.0
            // 重采样链路的内置转换器/非交错布局额外占用一段输入缓冲，调度基准需
            // 再多补偿约 40ms；直通链路沿用 30ms 基线。
            self.pipelineLatencyUs = match ? 30_000 : 70_000
            // 直通（源/硬件同 SR）：沿用硬件 SR、交错布局，走引擎默认协商；
            // 非直通：源节点按流采样率、非交错输出，由主混音器内置转换器重采样，
            // 避免把高采样率样本按硬件速率直接输出造成速率错配。
            guard let engineFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: match ? hwSR : Double(sampleRate),
                channels: AVAudioChannelCount(channels),
                interleaved: match) else {
                SendspinLog.write("configure: Float32 格式构造失败 \(sampleRate)Hz")
                self.publishFormat(codec: codec.rawValue, sampleRate: sampleRate,
                                   channels: channels, bitDepth: bitDepth, ok: false)
                return
            }
            SendspinLog.write("configure: 链路 Float32 \(engineFormat.sampleRate)Hz \(engineFormat.channelCount)ch 交错=\(engineFormat.isInterleaved) 线路=\(bitDepth)-bit 流=\(sampleRate)Hz 直通=\(match)")
            self.sourceBitDepth = bitDepth
            self.sourceChannels = channels
            self.sourceSampleRate = sampleRate
            self.format = engineFormat
            self.codec = codec
            self.clearBuffer()
            self.buildSourceNode(format: engineFormat, explicitFormat: !match)
            SendspinLog.write("configure: sourceNode 已 attach/connect")

            SendspinLog.write("configure: \(codec.rawValue) \(sampleRate)Hz \(channels)ch \(bitDepth)-bit 硬件=\(Int(hwSR))Hz 直通=\(match)")
            self.publishFormat(codec: codec.rawValue, sampleRate: sampleRate,
                               channels: channels, bitDepth: bitDepth, ok: true)
            DispatchQueue.main.async { self.bitPerfect = match }
        }
    }

    /// 线路源每帧字节数：16-bit 2 B/样本，24-bit packed 3 B/样本，交错按声道。
    private var sourceBytesPerFrame: Int {
        (sourceBitDepth == 24 ? 3 : 2) * sourceChannels
    }

    // MARK: - 播放控制

    func start() {
        SendspinLog.write("start: 入口 format=\(self.format != nil) running=\(self.running)")
        queue.async { [weak self] in
            guard let self else { SendspinLog.write("start: block weak-self 为 nil"); return }
            SendspinLog.write("start: block 已调度")
            guard self.format != nil else {
                SendspinLog.write("start: 无格式，跳过")
                return
            }
            guard !self.running else {
                SendspinLog.write("start: 已在运行")
                return
            }
            do {
                self.applyOutputDevice()
                try self.engine.start()
                self.running = true
                var devID = AudioDeviceID(0)
                var size = UInt32(MemoryLayout<AudioDeviceID>.size)
                if let au = self.engine.outputNode.audioUnit {
                    AudioUnitGetProperty(au, kAudioOutputUnitProperty_CurrentDevice,
                                         kAudioUnitScope_Global, 0, &devID, &size)
                }
                SendspinLog.write("start: 引擎已启动 输出设备=\(devID)")
                let mixer = self.engine.mainMixerNode
                let out = self.engine.outputNode
                SendspinLog.write("start: 节点数=\(self.engine.attachedNodes.count) mixerFormat=\(mixer.outputFormat(forBus: 0).sampleRate)Hz/\(mixer.outputFormat(forBus: 0).channelCount)ch outFormat=\(out.outputFormat(forBus: 0).sampleRate)Hz/\(out.outputFormat(forBus: 0).channelCount)ch sourceFormat=\(self.format?.sampleRate ?? 0)Hz")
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

    /// 锁定输出设备；传 0 回到跟随系统默认。持久化跨重启保留。
    func setOutputDevice(_ id: AudioDeviceID) {
        outputDeviceID = id
        UserDefaults.standard.set(Int(id), forKey: Self.outputDeviceKey)
    }

    /// Int 重载（供桥接/JSON 调用）。
    func setOutputDeviceID(_ raw: Int) {
        setOutputDevice(AudioDeviceID(raw))
    }

    /// 切换输出设备后调用：链路在跑则停下，等待下次 stream/start 重新建图以应用新绑定。
    func rebindIfRunning() {
        guard running else { return }
        stop()
    }

    /// 枚举系统可用输出设备（有输出声道）。
    static func listOutputDevices() -> [SendspinOutputDevice] {
        var propsize: UInt32 = 0
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),
                                             &addr, 0, nil, &propsize) == noErr else { return [] }
        let count = Int(propsize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                         0, nil, &propsize, &ids) == noErr else { return [] }

        var out: [SendspinOutputDevice] = []
        for id in ids {
            guard Self.deviceHasOutput(id) else { continue }
            var name = "?"
            var cfName: Unmanaged<CFString>?
            var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var nameAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceNameCFString,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            if AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &nameSize, &cfName) == noErr,
               let cfName { name = cfName.takeUnretainedValue() as String }

            var sr: Double = 0
            var srSize = UInt32(MemoryLayout<Double>.size)
            var srAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectGetPropertyData(id, &srAddr, 0, nil, &srSize, &sr)
            out.append(SendspinOutputDevice(id: id, name: name, sampleRate: sr))
        }
        return out
    }

    /// 设备是否带可用输出声道。
    private static func deviceHasOutput(_ id: AudioDeviceID) -> Bool {
        var cfgSize: UInt32 = 0
        var cfgAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: 1)
        guard AudioObjectGetPropertyDataSize(id, &cfgAddr, 0, nil, &cfgSize) == noErr, cfgSize > 0 else { return false }
        var cfg = AudioBufferList()
        var cfgSize2 = cfgSize
        guard AudioObjectGetPropertyData(id, &cfgAddr, 0, nil, &cfgSize2, &cfg) == noErr else { return false }
        return cfg.mNumberBuffers > 0
    }

    /// 当前系统默认输出设备 ID。
    static func defaultOutputDeviceID() -> AudioDeviceID {
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        return dev
    }

    /// 校验目标输出设备健康：存在、有输出声道、标称采样率有效。返回说明（健康为 nil）。
    private static func diagnoseDevice(_ id: AudioDeviceID) -> String? {
        guard deviceHasOutput(id) else { return "设备 \(id) 无输出声道" }
        var sr: Double = 0
        var srSize = UInt32(MemoryLayout<Double>.size)
        var srAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(id, &srAddr, 0, nil, &srSize, &sr)
        guard sr > 0 else { return "设备 \(id) 采样率无效" }
        return nil
    }

    /// 设备是否在任一可用采样率区间内支持指定采样率。
    private static func deviceSupportsSampleRate(_ id: AudioDeviceID, _ sr: Double) -> Bool {
        var sz = UInt32(0)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &sz) == noErr, sz > 0 else { return false }
        let n = Int(sz) / MemoryLayout<AudioValueRange>.size
        var ranges = [AudioValueRange](repeating: .init(), count: n)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &ranges) == noErr else { return false }
        return ranges.contains { sr >= $0.mMinimum - 1 && sr <= $0.mMaximum + 1 }
    }

    /// 请求设备切换到指定采样率；设备不支持或写入失败返回 false（保持原采样率，走引擎转换）。
    @discardableResult
    private static func setDeviceSampleRate(_ id: AudioDeviceID, _ sr: Double) -> Bool {
        guard deviceSupportsSampleRate(id, sr) else { return false }
        var value = sr
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let st = AudioObjectSetPropertyData(id, &addr, 0, nil,
                                            UInt32(MemoryLayout<Double>.size), &value)
        return st == noErr
    }

    /// 等待设备标称采样率收敛到目标值（coreaudiod 异步重配），超时返回当前值。
    private static func waitForSampleRate(_ id: AudioDeviceID, _ sr: Double, timeout: TimeInterval) -> Double {
        let end = Date().timeIntervalSinceNow + timeout
        var current = sr
        repeat {
            current = Self.deviceSampleRate(id)
            if abs(current - sr) < 1.0 { return current }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date().timeIntervalSinceNow < end
        return current
    }

    private static func deviceSampleRate(_ id: AudioDeviceID) -> Double {
        var sr: Double = 0
        var sz = UInt32(MemoryLayout<Double>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &sr)
        return sr
    }

    /// 引擎启动前把锁定设备绑定到输出 AU；0=跟随默认。返回实际生效设备 ID。
    @discardableResult
    private func applyOutputDevice() -> AudioDeviceID {
        let target = outputDeviceID != 0 ? outputDeviceID : Self.defaultOutputDeviceID()
        if let bad = Self.diagnoseDevice(target) {
            SendspinLog.write("音频设备预警: \(bad)；跟随默认继续（异常设备可能导致引擎初始化挂起）")
        }
        guard let au = engine.outputNode.audioUnit else { return target }
        if outputDeviceID != 0 {
            var dev = outputDeviceID
            let st = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice,
                                          kAudioUnitScope_Global, 0, &dev,
                                          UInt32(MemoryLayout<AudioDeviceID>.size))
            SendspinLog.write("绑定输出设备 \(outputDeviceID) status=\(st)")
        }
        return target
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
    ///   - sendAhead: 服务器发送提前量（预留）。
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

    private func buildSourceNode(format: AVAudioFormat, explicitFormat: Bool) {
        // 拆掉旧节点与连接。
        if let old = sourceNode {
            engine.disconnectNodeOutput(old)
            engine.detach(old)
        }

        let engineRef = self
        // 直通链路用默认便利构造（格式由引擎协商）；非直通按源采样率格式初始化，
        // 并在连接时显式指定，由主混音器内置转换器重采样。
        let source: AVAudioSourceNode
        if explicitFormat {
            source = AVAudioSourceNode(format: format) { _, _, frameCount, outputBuffer in
                engineRef.render(frameCount: frameCount, outputBuffer: outputBuffer)
            }
        } else {
            source = AVAudioSourceNode { _, _, frameCount, outputBuffer in
                engineRef.render(frameCount: frameCount, outputBuffer: outputBuffer)
            }
        }
        sourceNode = source
        let setup: () -> Void = { [self] in
            self.engine.attach(source)
            let linkFormat = explicitFormat ? format : nil
            self.engine.connect(source, to: self.engine.mainMixerNode, format: linkFormat)
        }
        if Thread.isMainThread {
            setup()
        } else {
            DispatchQueue.main.sync { setup() }
        }
    }

    /// 实时渲染回调：按本地时钟调度——到点块顺序拷贝，未来块等待填零，陈旧块丢弃；欠载填零。
    private func render(frameCount: AVAudioFrameCount,
                        outputBuffer: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        guard let format else { return noErr }
        let ch = sourceChannels
        let srcBPF = sourceBytesPerFrame
        let buffers = UnsafeMutableAudioBufferListPointer(outputBuffer)
        // 引擎协商结果通常为 non-interleaved（每声道一个 plane，buffers.count==声道数）；
        // 个别链路为 interleaved（单缓冲，声道交错）。两种布局都兼容。
        let nonInterleaved = buffers.count > 1
        let outCh = nonInterleaved ? buffers.count : ch
        var planes: [UnsafeMutableRawPointer] = []
        for b in buffers { if let m = b.mData { planes.append(m) } }
        guard !planes.isEmpty else { return noErr }
        let planeByteSize = Int(buffers[0].mDataByteSize)

        func writeSample(_ f: Int, _ c: Int, _ v: Float32) {
            if nonInterleaved {
                let p = planes[c].assumingMemoryBound(to: Float32.self)
                p[f] = v
            } else {
                let p = planes[0].assumingMemoryBound(to: Float32.self)
                p[f * outCh + c] = v
            }
        }

        if muted {
            for m in planes { memset(m, 0, planeByteSize) }
            return noErr
        }

        let now = nowMicros() + pipelineLatencyUs
        var framesRemaining = Int(frameCount)
        var dstFrames = 0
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

            let remainSrcBytes = chunk.data.count - chunk.offset
            let remainFrames = remainSrcBytes / srcBPF
            if remainFrames <= 0 {
                chunks.removeFirst()
                continue
            }
            let takeFrames = min(framesRemaining, remainFrames)
            let bits = sourceBitDepth
            chunk.data.withUnsafeBytes { src in
                guard let base = src.baseAddress else { return }
                for f in 0..<takeFrames {
                    let srcOff = chunk.offset + f * srcBPF
                    for c in 0..<ch {
                        let sample: Float32
                        if bits == 16 {
                            let lo = base.load(fromByteOffset: srcOff + c*2, as: UInt8.self)
                            let hi = base.load(fromByteOffset: srcOff + c*2 + 1, as: UInt8.self)
                            let raw = Int16(lo) | (Int16(hi) << 8)
                            sample = Float32(raw) / 32768.0
                        } else {
                            let lo = base.load(fromByteOffset: srcOff + c*3, as: UInt8.self)
                            let mid = base.load(fromByteOffset: srcOff + c*3 + 1, as: UInt8.self)
                            let hi = base.load(fromByteOffset: srcOff + c*3 + 2, as: UInt8.self)
                            var raw = Int32(lo) | (Int32(mid) << 8) | (Int32(hi) << 16)
                            if raw & 0x800000 != 0 { raw -= 0x1000000 }
                            sample = Float32(raw) / 8388608.0
                        }
                        let outC = nonInterleaved ? min(c, outCh - 1) : c
                        writeSample(dstFrames + f, outC, sample)
                    }
                }
            }
            chunk.offset += takeFrames * srcBPF
            if chunk.offset >= chunk.data.count {
                chunks.removeFirst()
            } else {
                chunks[0] = chunk
            }
            framesRemaining -= takeFrames
            dstFrames += takeFrames
        }
        ringLock.unlock()

        let dstBytesPerFrame = 4 * outCh
        let dstOffset = dstFrames * dstBytesPerFrame

        // 软件音量：仅当增益 <1 时对已写入样本做幅度缩放；volume=100 增益 1.0 直通不处理。
        if dstFrames > 0, amplitude < 0.999999 {
            if nonInterleaved {
                for m in planes { applyGain(to: m, bytes: dstFrames * 4) }
            } else {
                applyGain(to: planes[0], bytes: dstOffset)
            }
        }

        // 欠载部分填零，不插帧/不变速。
        if nonInterleaved {
            let zeroBytes = (Int(frameCount) - dstFrames) * 4
            for m in planes { memset(m.advanced(by: dstFrames * 4), 0, zeroBytes) }
        } else {
            let zeroBytes = planeByteSize - dstOffset
            if zeroBytes > 0 { memset(planes[0].advanced(by: dstOffset), 0, zeroBytes) }
        }
        return noErr
    }

    /// 对已写入 Float32 样本施加线性增益。实时线程内调用。
    private func applyGain(to dst: UnsafeMutableRawPointer, bytes: Int) {
        var ptr = dst.assumingMemoryBound(to: Float32.self)
        let samples = bytes / 4
        let g = Float32(amplitude)
        for _ in 0..<samples {
            var scaled = ptr.pointee * g
            if scaled > 1 { scaled = 1 } else if scaled < -1 { scaled = -1 }
            ptr.pointee = scaled
            ptr = ptr.advanced(by: 1)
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
