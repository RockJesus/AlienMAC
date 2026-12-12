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

        /// SMC fpe2 目标转速（RPM*4 定点）写入值
        var targetRPM: Int {
            switch self {
            case .off:  return 0
            case .low:  return 1700
            case .high: return 4300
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
        case unverified(writeKeys: [String])  // 键位在，但写通道未开放 / 未完成回读验证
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
    /// 注意：写通路编码仍待 #119 真机写一档回读校验后才开放。
    private static let manualEnableKey = "FS!"
    private static let modeKey = "F0Md"
    private static let targetKey = "F0Tg"

    /// 真机写通道是否已回读验证通过。
    /// 17R4 真机标准 ParamStruct 写入 `FS!`/`F0Md`/`F0Tg` 返回 `kIOReturnNotPrivileged`，
    /// 回读未落档；该结论见 Docs/17r4-smc-probe.md。保持 false，界面一律按只读处理，不开放受控档。
    private static let writeChannelVerified = false

    private init() {
        probeCapability()
    }

    // MARK: - 能力探测

    private func probeCapability() {
        let present = Set(SMCReader.shared.allKeys().map(\.key))
        let writeKeys = [Self.manualEnableKey, Self.modeKey, Self.targetKey].filter { present.contains($0) }
        // 至少要有手动使能 + 模式标志两条，才认为存在写通路；目标转速键不足以接管
        guard present.contains(Self.manualEnableKey), present.contains(Self.modeKey) else {
            capability = .unsupported
            return
        }
        // 保守闸门：真机写回读验证未通过前，不判定为可写，避免在编码/通道未确认时下发。
        capability = Self.writeChannelVerified
            ? .available(writeKeys: writeKeys)
            : .unverified(writeKeys: writeKeys)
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
                if case .unverified = capability {
                    lastMessage = "风扇键位已探测到，但写通道未开放或未完成回读；当前只读"
                } else {
                    lastMessage = "本机未暴露风扇写键，仅支持只读转速"
                }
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
        case .off:  ok = writeChannel(target: .off)
        case .low:  ok = writeChannel(target: .low)
        case .high: ok = writeChannel(target: .high)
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

    private struct Vers {
        var major: UInt8 = 0
        var minor: UInt8 = 0
        var build: UInt8 = 0
        var reserved: UInt8 = 0
        var release: UInt16 = 0
    }

    private struct PLimit {
        var version: UInt16 = 0
        var length: UInt16 = 0
        var cpuPLimit: UInt32 = 0
        var gpuPLimit: UInt32 = 0
        var memPLimit: UInt32 = 0
    }

    private struct KeyInfo {
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
    }

    private struct WriteKeyData {
        var key: UInt32 = 0
        var vers = Vers()
        var pLimitData = PLimit()
        var keyInfo = KeyInfo()
        var padding: UInt16 = 0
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
        var count = 0
        for scalar in string.unicodeScalars {
            result = (result << 8) + (scalar.value & 0xFF)
            count += 1
        }
        while count < 4 {
            result = (result << 8) + 0x20
            count += 1
        }
        return result
    }

    /// 按 SMC 三档下发：先使能手动接管，再写手动模式标志和目标转速。
    private func writeChannel(target: Tier) -> Bool {
        guard writeManualEnable(true) else { return false }
        guard writeManualMode(true) else { return false }
        return writeTargetRPM(target.targetRPM)
    }

    private func writeManualEnable(_ enabled: Bool) -> Bool {
        // FS! 为 ui16：大端两字节；1=接管，0=交回自动（本机交回自动实测无效）
        let value = UInt16(enabled ? 1 : 0)
        let bytes: [UInt8] = [UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
        return writeBytes(Self.manualEnableKey, bytes: bytes)
    }

    private func writeManualMode(_ enabled: Bool) -> Bool {
        // F0Md 为 ui8：1=手动 / 0=自动
        return writeBytes(Self.modeKey, bytes: [enabled ? 1 : 0])
    }

    private func writeTargetRPM(_ rpm: Int) -> Bool {
        // F0Tg 为 fpe2：RPM*4 的大端两字节定点值
        let scaled = UInt16(clamping: max(0, rpm) * 4)
        let bytes: [UInt8] = [UInt8((scaled >> 8) & 0xFF), UInt8(scaled & 0xFF)]
        return writeBytes(Self.targetKey, bytes: bytes)
    }

    private func writeBytes(_ key: String, bytes: [UInt8]) -> Bool {
        guard open(), !bytes.isEmpty, bytes.count <= 32 else { return false }
        var input = WriteKeyData()
        var output = WriteKeyData()
        input.key = fourCC(key)
        input.keyInfo.dataSize = UInt32(bytes.count)
        input.data8 = cmdWriteBytes
        if let meta = SMCReader.shared.keyMeta(key) {
            input.keyInfo.dataType = fourCC(meta.type)
        }
        for (index, byte) in bytes.enumerated() {
            switch index {
            case 0: input.bytes.0 = byte
            case 1: input.bytes.1 = byte
            case 2: input.bytes.2 = byte
            case 3: input.bytes.3 = byte
            case 4: input.bytes.4 = byte
            case 5: input.bytes.5 = byte
            case 6: input.bytes.6 = byte
            case 7: input.bytes.7 = byte
            case 8: input.bytes.8 = byte
            case 9: input.bytes.9 = byte
            case 10: input.bytes.10 = byte
            case 11: input.bytes.11 = byte
            case 12: input.bytes.12 = byte
            case 13: input.bytes.13 = byte
            case 14: input.bytes.14 = byte
            case 15: input.bytes.15 = byte
            case 16: input.bytes.16 = byte
            case 17: input.bytes.17 = byte
            case 18: input.bytes.18 = byte
            case 19: input.bytes.19 = byte
            case 20: input.bytes.20 = byte
            case 21: input.bytes.21 = byte
            case 22: input.bytes.22 = byte
            case 23: input.bytes.23 = byte
            case 24: input.bytes.24 = byte
            case 25: input.bytes.25 = byte
            case 26: input.bytes.26 = byte
            case 27: input.bytes.27 = byte
            case 28: input.bytes.28 = byte
            case 29: input.bytes.29 = byte
            case 30: input.bytes.30 = byte
            case 31: input.bytes.31 = byte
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
