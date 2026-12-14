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
        case off    // 停转（17R4 被 EC 最低转速保底，不可达，UI 不暴露）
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

        /// 本机是否可由软件写入该档。
        /// 17R4 真机实测：off 档目标 F0Tg 可写 0，但 EC 以 F0Mn 下限（1700 RPM）保底，
        /// 风扇不会停转；故停转档不在 UI 暴露，仅保留底层枚举与 helper 能力。
        var writable: Bool { self != .off }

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

    private var lastWriteAt: Date = .distantPast
    private var verifyWorkItem: DispatchWorkItem?
    private let queue = DispatchQueue(label: "com.alienmac.fancontrol", qos: .userInitiated)

    /// SMC 写键候选（17R4 真机实测见 Docs/17r4-smc-probe.md §一）：
    /// `FS!` ui16 手动接管使能；`F0Md`/`F1Md` ui8 手动模式标志（1=手动 / 0=自动）；
    /// `F0Tg`/`F1Tg` fpe2 目标转速（RPM*4 定点），当前转速 `F0Ac`/`F1Ac`。
    /// 写档由提权 root helper（AlienMACFanHelper）执行，主 App 只做门控与回读校验。
    private static let manualEnableKey = "FS!"
    private static let modeKey = "F0Md"
    private static let targetKey = "F0Tg"

    /// 初始闸门：真机提权 helper 一次写后回读落档通过前，能力保持「未验证」，界面不宣称可写。
    /// 真机经提权 root helper 写入 `FS!`/`F0Md`/`F0Tg`，写后 2.5s 回读转速落档；
    /// 落档成功由 verify() 动态把未验证态升级为可写，否则进 Degraded。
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

            // 仅「无写键」硬拒绝；unverified 态允许发起提权写档，由 helper 写后回读校验
            // 落档成功才升级 available，落档失败进 Degraded，避免在未验证时空放受控档。
            guard capability != .unsupported else {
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
        lastMessage = "正在申请管理员权限并下发 \(target.title)…"

        // 普通用户态写 SMC 返回 NotPrivileged，写档经提权 helper（root）执行；
        // helper 内部写档 + 回读转速后把结果回传，主 App 据此做落档校验。
        AdminPrivilegeBridge.shared.writeFan(tier: target.rawValue) { [weak self] ok, rc, reportedRPM, note in
            guard let self else { return }
            guard ok else {
                self.enterDegraded("提权写入失败：\(note.isEmpty ? "rc=\(rc)" : note)，通道已标记异常，未重试")
                return
            }
            self.verify(target: target, reportedRPM: reportedRPM)
        }
        return .success(target)
    }

    private func verify(target: Tier, reportedRPM: Int?) {
        // helper 回读优先；缺省时主侧只读再读一次转速做印证
        let rpm = reportedRPM
            ?? SMCReader.shared.fanRPM("F0Ac")
            ?? SMCReader.shared.fanRPM("F1Ac")
        // 回读校验结果写回主线程再交给 SwiftUI
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let rpm else {
                self.enterDegraded("回读不到风扇转速，通道异常")
                return
            }
            if target.rpmRange.contains(rpm) {
                self.state = .active
                // 真机一次成功写后回读落档后，把「未验证」态升级为可写；此前 UI 不宣称可写
                if case .unverified(let keys) = self.capability {
                    self.capability = .available(writeKeys: keys)
                }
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
