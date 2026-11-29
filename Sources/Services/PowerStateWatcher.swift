//
//  PowerStateWatcher.swift
//  AlienMAC
//  v2.10.5：把 AWCC 6 的 AC/DC 电源状态动画真正接到电源状态。
//  外接电源充满 / 充电中 / 电池工作中 / 低电量 → 套用官方对应动画，只作用于电源键灯区。
//

import Foundation
import AppKit
import Combine

/// 官方电源状态动画对应的四种可操作状态
enum AWCC6PowerState: String, CaseIterable {
    case acFull = "AC - Fully Charge"
    case acCharging = "AC - Charging"
    case dcWorking = "DC - Working"
    case dcLow = "DC - Low Battery"

    /// 官方动画名称（与 awcc6-presets.json 的 Description 对齐）
    var officialName: String { rawValue }

    /// 状态文案
    var label: String {
        switch self {
        case .acFull: return "外接电源 · 已充满"
        case .acCharging: return "外接电源 · 充电中"
        case .dcWorking: return "电池供电 · 工作中"
        case .dcLow: return "电池供电 · 低电量"
        }
    }

    /// 官方色板取色
    var colorHex: String {
        switch self {
        case .acFull: return "#14DC12"
        case .acCharging: return "#F08000"
        case .dcWorking: return "#28A0F0"
        case .dcLow: return "#F00000"
        }
    }

    /// 落到本 App 的效果：充满常亮、充电呼吸、工作常亮、低电量脉冲
    var effectCode: String {
        switch self {
        case .acFull, .dcWorking: return LightEffect.color.code
        case .acCharging: return LightEffect.breathing.code
        case .dcLow: return LightEffect.pulse.code
        }
    }

    var tempo: UInt16 {
        switch self {
        case .acCharging: return 2500
        case .dcLow: return 1200
        default: return 2000
        }
    }

    /// 由电源快照推断
    static func infer(_ info: PowerInfo) -> AWCC6PowerState {
        if info.isAC {
            if info.batteryCharging { return .acCharging }
            if let p = info.batteryPercent, p >= 97 { return .acFull }
            return .acFull
        }
        if let p = info.batteryPercent, p <= 20 { return .dcLow }
        return .dcWorking
    }
}

/// 轮询 + 系统电源/休眠通知，电源状态一变就套用官方动画
final class PowerStateWatcher: ObservableObject {
    static let shared = PowerStateWatcher()

    /// 当前状态
    @Published private(set) var state: AWCC6PowerState = .acFull
    /// 电源快照
    @Published private(set) var info: PowerInfo = .read()
    /// 已套用的官方动画名与 ID（给界面显示）
    @Published private(set) var appliedAnimation: String?
    @Published private(set) var appliedID: Int?
    /// 最近一次套用时间
    @Published private(set) var appliedAt: Date?
    /// 是否被休眠打断（休眠时不点灯）
    @Published private(set) var sleeping = false

    /// 套用回调，由 ContentView 注入（拿 viewModel 下发）
    var applyHandler: ((AWCC6PowerState, AWCC6Animation?) -> Void)?

    private var timer: Timer?
    private var started = false

    private init() {}

    /// 开始监听（幂等）
    func start() {
        guard !started else { return }
        started = true

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sleeping = true
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sleeping = false
            self?.refresh(force: true)
        }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.refresh(force: true)
        }

        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            self?.refresh(force: false)
        }
        refresh(force: true)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        started = false
    }

    /// 手动再套一次（界面「立即套用」按钮）
    func reapply() { refresh(force: true) }

    private func refresh(force: Bool) {
        guard !sleeping else { return }
        let snapshot = PowerInfo.read()
        let next = AWCC6PowerState.infer(snapshot)
        let changed = next != state || force
        info = snapshot
        state = next
        guard changed else { return }
        let animation = AWCC6Presets.shared.animation(named: next.officialName)
        appliedAnimation = next.officialName
        appliedID = animation?.primaryID
        appliedAt = Date()
        applyHandler?(next, animation)
    }

    /// 界面状态行
    var statusText: String {
        let base = info.batteryPercent.map { "\(state.label) · 电量 \($0)%" } ?? state.label
        let name = appliedAnimation ?? state.officialName
        let id = appliedID ?? AWCC6Presets.shared.animation(named: name)?.primaryID
        if let id {
            return "\(base) → 已套用 \(name) #\(id)，电源键灯区已变更"
        }
        return base
    }
}
