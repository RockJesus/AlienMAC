//
//  PowerStateWatcher.swift
//  AlienMAC
//  v2.10.6：AWCC 6 的 AC/DC 六条电源状态动画（含 Sleep）全部接入，
//  并支持把每个状态自定义映射到 22 条官方动画中的任意一条。
//

import Foundation
import AppKit
import Combine

/// 官方电源状态动画对应的六种状态
enum AWCC6PowerState: String, CaseIterable {
    case acFull = "AC - Fully Charge"
    case acCharging = "AC - Charging"
    case acSleep = "AC - Sleep"
    case dcWorking = "DC - Working"
    case dcLow = "DC - Low Battery"
    case dcSleep = "DC - Sleep"

    /// 官方动画名称（与 awcc6-presets.json 的 Description 对齐）
    var officialName: String { rawValue }

    /// 休眠两态只在合盖/系统睡眠前套用
    var isSleep: Bool { self == .acSleep || self == .dcSleep }

    /// 状态文案
    var label: String {
        switch self {
        case .acFull: return "外接电源 · 已充满"
        case .acCharging: return "外接电源 · 充电中"
        case .acSleep: return "外接电源 · 休眠"
        case .dcWorking: return "电池供电 · 工作中"
        case .dcLow: return "电池供电 · 低电量"
        case .dcSleep: return "电池供电 · 休眠"
        }
    }

    /// 官方色板取色（休眠两态压暗，表示待机）
    var colorHex: String {
        switch self {
        case .acFull: return "#14DC12"
        case .acCharging: return "#F08000"
        case .acSleep: return "#0A6E0A"
        case .dcWorking: return "#28A0F0"
        case .dcLow: return "#F00000"
        case .dcSleep: return "#14406E"
        }
    }

    /// 落到本 App 的效果：充满常亮、充电呼吸、休眠慢呼吸、工作常亮、低电量脉冲
    var effectCode: String {
        switch self {
        case .acFull, .dcWorking: return LightEffect.color.code
        case .acCharging: return LightEffect.breathing.code
        case .acSleep, .dcSleep: return LightEffect.breathing.code
        case .dcLow: return LightEffect.pulse.code
        }
    }

    var tempo: UInt16 {
        switch self {
        case .acCharging: return 2500
        case .acSleep, .dcSleep: return 4000
        case .dcLow: return 1200
        default: return 2000
        }
    }

    /// 当前电源来源对应的休眠态
    static func sleepState(for info: PowerInfo) -> AWCC6PowerState {
        info.isAC ? .acSleep : .dcSleep
    }

    /// 由电源快照推断（工作态四选一）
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

/// 轮询 + 系统电源/休眠通知，电源状态一变就套用官方动画；
/// 每个状态都可以被自定义映射到任意官方动画（默认跟随官方同名动画）。
final class PowerStateWatcher: ObservableObject {
    static let shared = PowerStateWatcher()

    /// 当前状态
    @Published private(set) var state: AWCC6PowerState = .acFull
    /// 电源快照
    @Published private(set) var info: PowerInfo = .read()
    /// 已套用的官方动画名与 ID（给界面显示）
    @Published private(set) var appliedAnimation: String?
    @Published private(set) var appliedID: Int?
    /// 刚套用的状态（含休眠态，供状态行显示）
    @Published private(set) var appliedState: AWCC6PowerState?
    /// 最近一次套用时间
    @Published private(set) var appliedAt: Date?
    /// 是否已进入休眠（休眠期间不再点灯）
    @Published private(set) var sleeping = false
    /// 自定义映射：状态 rawValue → 官方动画名（空表示跟随官方）
    @Published private(set) var overrides: [String: String] = [:]

    /// 套用回调，由 ContentView 注入（拿 viewModel 下发）
    var applyHandler: ((AWCC6PowerState, AWCC6Animation?) -> Void)?

    private var timer: Timer?
    private var started = false
    private let overrideKey = "awcc6.powerMap.v2"

    private init() {
        if let data = UserDefaults.standard.data(forKey: overrideKey),
           let dict = try? JSONDecoder().decode([String: String].self, from: data) {
            overrides = dict
        }
    }

    /// 开始监听（幂等）
    func start() {
        guard !started else { return }
        started = true

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.enterSleep()
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.sleeping = false
            self.refresh(force: true)
        }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.sleeping = false
            self.refresh(force: true)
        }

        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            PerfProbe.shared.hit("power")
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

    // MARK: - 官方动画解析

    /// 该状态当前实际会套用的动画：自定义优先，否则官方同名动画
    func animation(for state: AWCC6PowerState) -> AWCC6Animation? {
        if let name = overrides[state.rawValue],
           let a = AWCC6Presets.shared.animation(named: name) {
            return a
        }
        return AWCC6Presets.shared.animation(named: state.officialName)
    }

    /// 官方默认动画（不带自定义）
    func officialAnimation(for state: AWCC6PowerState) -> AWCC6Animation? {
        AWCC6Presets.shared.animation(named: state.officialName)
    }

    /// 界面绑定用：当前映射名，nil 表示跟随官方
    func overrideName(for state: AWCC6PowerState) -> String? { overrides[state.rawValue] }

    /// 设置映射；name 传 nil 即恢复跟随官方
    func setOverride(_ name: String?, for state: AWCC6PowerState) {
        if let name, !name.isEmpty {
            overrides[state.rawValue] = name
        } else {
            overrides.removeValue(forKey: state.rawValue)
        }
        persistOverrides()
        if !sleeping, state == self.state { refresh(force: true) }
        if sleeping, state.isSleep { refresh(force: true) }
    }

    /// 全部恢复官方
    func resetOverrides() {
        overrides = [:]
        persistOverrides()
        if !sleeping { refresh(force: true) }
    }

    private func persistOverrides() {
        if let data = try? JSONEncoder().encode(overrides) {
            UserDefaults.standard.set(data, forKey: overrideKey)
        }
    }

    // MARK: - 状态切换

    private func refresh(force: Bool) {
        guard !sleeping else { return }
        let snapshot = PowerInfo.read()
        let next = AWCC6PowerState.infer(snapshot)
        let changed = next != state || force
        info = snapshot
        state = next
        guard changed else { return }
        apply(next)
    }

    /// 进入休眠前：按当前电源来源套用 AC - Sleep / DC - Sleep
    private func enterSleep() {
        guard !sleeping else { return }
        let snapshot = PowerInfo.read()
        info = snapshot
        let sleepState = AWCC6PowerState.sleepState(for: snapshot)
        apply(sleepState)
        sleeping = true
    }

    private func apply(_ target: AWCC6PowerState) {
        let animation = animation(for: target)
        appliedState = target
        appliedAnimation = animation?.Description ?? target.officialName
        appliedID = animation?.primaryID
        appliedAt = Date()
        applyHandler?(target, animation)
    }

    /// 界面状态行
    var statusText: String {
        if sleeping {
            let name = appliedAnimation ?? appliedState?.officialName ?? "—"
            let id = appliedID.map { " #\($0)" } ?? ""
            return "已进入休眠 → 已套用 \(name)\(id)（唤醒后恢复工作态）"
        }
        let base = info.batteryPercent.map { "\(state.label) · 电量 \($0)%" } ?? state.label
        let name = appliedAnimation ?? state.officialName
        let id = appliedID ?? animation(for: state)?.primaryID
        let custom = overrides[state.rawValue] != nil ? "，自定义映射" : ""
        if let id {
            return "\(base) → 已套用 \(name) #\(id)\(custom)，电源键灯区已变更"
        }
        return base
    }
}
