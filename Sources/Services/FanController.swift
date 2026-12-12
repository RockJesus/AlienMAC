//
//  FanController.swift
//  AlienMAC
//
//  CPU 风扇三档受控 + 门控状态机（参考 alienware-monitor-bridge/docs/04-risks.md、06 实测结论）。
//
//  硬件事实（17R4，跨平台一致）：
//  · 风扇只有三态：停 / 低 / 高（实测 0 / 1700 / 4300~4400 RPM），不存在连续调速，UI 不得做滑杆；
//  · 只有 CPU 风扇可被软件接管，GPU 风扇由 EC 自管；
//  · 「交回 BIOS 自动」在本机实测无效（转速不回落），唯一真正恢复自动的方式是重启。
//
//  门控硬规则（照抄 04 篇）：
//  · 同一通道两次写入间隔 ≥ 20 秒；
//  · 写入失败 / 超时不重试，直接进 Degraded，需人工复位；
//  · 写成功 ≠ 生效，写后 2.5 秒回读转速校验是否落档；
//  · 温度熔断 92°C 直接拉高档（唯一允许突破 20s 间隔的路径），降回 85°C 以下再落档（滞回防抖）；
//  · Degraded 不允许自动回到 Active，必须人工复位或重启。
//
//  能力探测：黑苹果 VirtualSMC 未必暴露风扇写键；候选键一个都不存在时能力标 unsupported，
//  界面不开放任何写入，只读展示转速。
//

import Foundation
import IOKit

final class FanController: ObservableObject {

    static let shared = FanController()

    // MARK: - 档位

    enum Tier: String, CaseIterable, Identifiable {
        case off    // 停转
        case low    // 低档 ~1700
        case high   // 高档 ~4300

        var id: String { rawValue }

        var title: String {
            switch self {
            case .off:  return "停转"
            case .low:  return "低档"
            case .high: return "高档"
            }
        }

        /// 回读转速落档区间（RPM）
        var rpmRange: ClosedRange<Int> {
            switch self {
            case .off:  return 0...300
            case .low:  return 301...3000
            case .high: return 3001...99999
            }
        }
    }

    /// 状态机
    enum State: String, Equatable {
        case idle      // 未接管（EC/固件自动）
        case cooling   // 写入已下发，等回读校验
        case active    // 已接管某档
        case degraded  // 通道异常，需人工干预
    }

    // MARK: - 对外状态

    /// 当前状态机
    @Published private(set) var state: State = .idle
    /// 当前期望档位（未接管时为 nil）
    @Published private(set) var tier: Tier?
    /// 能力：本机是否暴露可写的风扇控制键
    @Published private(set) var capability: Capability = .unknown
    /// 最近一次写入 / 校验结果说明
    @Published private(set) var lastMessage: String?
    /// 温度熔断是否已触发（高档强制）
    @Published private(set) var thermalOverride = false

    /// 门控配置（对齐 04 篇默认值）
    let minWriteInterval: TimeInterval = 20.0
    let verifyDelay: TimeInterval = 2.5
    let maxTempC: Double = 92
    let resumeTempC: Double = 85

    enum Capability: Equatable {
        case unknown
        case unsupported          // 无写键，只读
        case available(writeKeys: [String])
    }

    // MARK: - 私有

    private var conn: io_connect_t = 0
    private var lastWriteAt: Date = .distantPast
    private var verifyWorkItem: DispatchWorkItem?
    private let queue = DispatchQueue(label: "com.alienmac.fancontrol", qos: .userInitiated)

    /// SMC 写键候选（17R4 真机实测见 Docs/17r4-smc-probe.md §一）：
    /// `FS!` ui16 手动接管使能；`F0Md`/`F1Md` ui8 手动模式标志（1=手动 / 0=自动）；
    /// `F0Tg`/`F1Tg` fpe2 目标转速（RPM*4 定点），当前转速 `F0Ac`/`F1Ac`。
    /// 注意：下方写通路编码仍是初版假设，待 #119 真机写一档回读校验后订正。
    private static let manualEnableKey = "FS!"
    private static let dutyKey = "F0Md"
    private static let autoToggleKey = "F0Tg"

    /// 真机写通道是否已回读验证通过。
    /// 17R4 黑苹果 VirtualSMC 是否开放风扇写通道、各键写后是否生效尚未真机写入回读确认；
    /// 在 #119 完成真机写一档并回读转速校验前保持 false，界面一律按只读处理，不开放受控档。
    private static let writeChannelVerified = false

    private init() {
        probeCapability()
    }

    // MARK: - 能力探测

    private func probeCapability() {
        // 保守闸门：真机写回读验证未通过前，不判定为可写，避免在编码/通道未确认时下发。
        guard Self.writeChannelVerified else {
            capability = .unsupported
            return
        }
        let present = SMCReader.shared.allKeys().map(\.key)
        let writeKeys = [Self.manualEnableKey, Self.dutyKey, Self.autoToggleKey].filter { present.contains($0) }
        // 至少要有手动使能 + 模式标志两条，才认为可写；只有目标转速键不足以接管
        if present.contains(Self.manualEnableKey) && present.contains(Self.dutyKey) {
            capability = .available(writeKeys: writeKeys)
        } else {
            capability = .unsupported
        }
    }

    var isWritable: Bool {
        if case .available = capability { return true }
        return false
    }

    // MARK: - 下发档位

    /// 请求切档。返回被门控拒绝时给出原因；成功进入 cooling 等待回读。
    @discardableResult
    func request(_ target: Tier, currentTemp: Double?) -> Result<Tier, RejectReason> {
        queue.sync {
            // 熔断优先：超温直接高档，且不受间隔限制
            if let temp = currentTemp, temp >= maxTempC {
                thermalOverride = true
            } else if thermalOverride, let temp = currentTemp, temp < resumeTempC {
                thermalOverride = false
            }

            guard isWritable else {
                lastMessage = "本机未暴露风扇写键，仅支持只读转速"
                return .failure(.unsupported)
            }
            guard state != .degraded else {
                lastMessage = "风扇通道处于异常态，请先复位或重启"
                return .failure(.degraded)
            }
            guard state != .cooling else {
                lastMessage = "上一次写入仍在回读校验中，请勿连点"
                return .failure(.coolingDown)
            }
            let elapsed = Date().timeIntervalSince(lastWriteAt)
            if elapsed < minWriteInterval && !thermalOverride {
                return .failure(.minInterval(retryAfter: minWriteInterval - elapsed))
            }

            return apply(target)
        }
    }

    enum RejectReason: Error, Equatable {
        case unsupported
        case degraded
        case coolingDown
        case minInterval(retryAfter: TimeInterval)
        case ioFailed
    }

    // MARK: - 实际写入

    private func apply(_ target: Tier) -> Result<Tier, RejectReason> {
        state = .cooling
        tier = target
        lastWriteAt = Date()

        let ok: Bool
        switch target {
        case .off:  ok = writeDuty(0)
        case .low:  ok = writeDuty(33)
        case .high: ok = writeDuty(100)
        }

        guard ok else {
            enterDegraded("写入 SMC 失败，通道已标记异常，未重试")
            return .failure(.ioFailed)
        }

        // 回读校验：等 verifyDelay 再读转速，判断是否落档
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.verify(target: target)
        }
        verifyWorkItem = work
        queue.asyncAfter(deadline: .now() + verifyDelay, execute: work)
        lastMessage = "已下发 \(target.title)，正在回读校验…"
        return .success(target)
    }

    private func verify(target: Tier) {
        let rpm = SMCReader.shared.fanRPM("F0Ac") ?? SMCReader.shared.fanRPM("F1Ac")
        // 回读校验跑在串行队列的延迟回调里，状态写回主线程再交给 SwiftUI
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let rpm else {
                self.enterDegraded("回读不到风扇转速，通道异常")
                return
            }
            if target.rpmRange.contains(rpm) {
                self.state = .active
                self.lastMessage = "\(target.title)已生效 · \(rpm) RPM"
            } else {
                self.enterDegraded("写入被接受但转速未跟上（\(rpm) RPM，期望 \(target.title)）")
            }
        }
    }

    private func enterDegraded(_ message: String) {
        DispatchQueue.main.async {
            self.state = .degraded
            self.lastMessage = message
        }
    }

    /// 人工复位：清异常态。不主动写回自动（本机交回自动无效），仅解除软件侧锁定。
    func reset() {
        queue.sync {
            verifyWorkItem?.cancel()
            state = .idle
            tier = nil
            thermalOverride = false
            lastMessage = "已复位软件侧状态；风扇是否回到自动以固件为准，必要时重启"
        }
    }

    // MARK: - SMC 写通路（自建连接，隔离只读 SMCReader）

    private struct WriteKeyData {
        var key: UInt32 = 0
        var pad0: UInt32 = 0
        var pad1: UInt32 = 0
        var pad2: UInt32 = 0
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
            (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
             0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }

    private let cmdWriteBytes: UInt8 = 6

    private func open() -> Bool {
        if conn != 0 { return true }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS
    }

    private func fourCC(_ string: String) -> UInt32 {
        var result: UInt32 = 0
        for scalar in string.unicodeScalars { result = (result << 8) + (scalar.value & 0xFF) }
        return result
    }

    /// 写手动占空比（0–100%）。先使能手动，再写占空比；键缺失即失败。
    private func writeDuty(_ percent: Int) -> Bool {
        guard open() else { return false }
        // 手动使能
        if !writeFlag(Self.manualEnableKey, value: 1) { return false }
        // 占空比：fpe2 编码 = value/4 的定点；写两字节大端
        let scaled = UInt16(clamping: percent * 4)
        let bytes: [UInt8] = [UInt8((scaled >> 8) & 0xFF), UInt8(scaled & 0xFF)]
        return writeBytes(Self.dutyKey, bytes: bytes)
    }

    private func writeFlag(_ key: String, value: UInt8) -> Bool {
        writeBytes(key, bytes: [value])
    }

    private func writeBytes(_ key: String, bytes: [UInt8]) -> Bool {
        guard open() else { return false }
        var input = WriteKeyData()
        var output = WriteKeyData()
        input.key = fourCC(key)
        input.dataSize = UInt32(bytes.count)
        input.data8 = cmdWriteBytes
        for (index, byte) in bytes.prefix(32).enumerated() {
            switch index {
            case 0: input.bytes.0 = byte
            case 1: input.bytes.1 = byte
            case 2: input.bytes.2 = byte
            case 3: input.bytes.3 = byte
            case 4: input.bytes.4 = byte
            case 5: input.bytes.5 = byte
            case 6: input.bytes.6 = byte
            case 7: input.bytes.7 = byte
            default: break
            }
        }
        let inputSize = MemoryLayout<WriteKeyData>.stride
        var outputSize = inputSize
        let rc = IOConnectCallStructMethod(conn, 2, &input, inputSize, &output, &outputSize)
        return rc == KERN_SUCCESS
    }
}

extension FanController.RejectReason {
    var message: String {
        switch self {
        case .unsupported:      return "本机不支持风扇受控"
        case .degraded:         return "通道异常，请先复位"
        case .coolingDown:      return "正在校验上一次写入"
        case .minInterval(let s): return "写入间隔受限，\(Int(ceil(s))) 秒后再试"
        case .ioFailed:         return "写入失败，通道已标记异常"
        }
    }
}
