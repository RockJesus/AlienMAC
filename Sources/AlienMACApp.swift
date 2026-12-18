//
//  AlienMACApp.swift
//  AlienMAC
//
//  macOS App 入口
//

import SwiftUI
import AppKit
import UserNotifications

/// App 标志（透明底，无背景框）
enum AppLogo {
    /// 优先用网页用的 4 倍分辨视图（204×244），退回到 47×57 的原图
    private static func sourceImage() -> NSImage? {
        for name in ["app_logo_web", "app_logo"] {
            if let url = Bundle.main.url(forResource: name, withExtension: "png"),
               let image = NSImage(contentsOf: url) {
                return image
            }
        }
        return nil
    }

    /// 按目标高度生成带 2 倍位图的图标。
    /// 之前是先把图缩放成 18px 存进 NSImage，顶栏显示 40pt 时就是拿 18px 硬放大，所以糊
    private static func makeIcon(height: CGFloat) -> NSImage {
        guard let src = sourceImage() else {
            return NSImage(systemSymbolName: "lightbulb.fill", accessibilityDescription: nil) ?? NSImage()
        }
        let ratio = src.size.width / max(src.size.height, 1)
        let pointSize = NSSize(width: (height * ratio).rounded(), height: height)
        let pixelSize = NSSize(width: (pointSize.width * 2).rounded(), height: (pointSize.height * 2).rounded())
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: Int(pixelSize.width), pixelsHigh: Int(pixelSize.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            return src
        }
        rep.size = pointSize
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        src.draw(in: NSRect(origin: .zero, size: pointSize))
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: pointSize)
        image.addRepresentation(rep)
        image.isTemplate = false
        return image
    }

    /// 菜单栏用的透明标志（菜单栏里也放大一档）
    static let menuBarIcon: NSImage = makeIcon(height: 22)
    /// 主界面左上角用的高清标志
    static let headerIcon: NSImage = makeIcon(height: 40)
}

@main
struct AlienMACApp: App {
    @StateObject private var viewModel: LightingViewModel
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // 允许 NSWindow.miniwindowImage 自定义最小化缩略图；该默认值必须早于 NSApplication init 读取
        UserDefaults.standard.set(true, forKey: "AppleDockIconEnabled")
        // 全局单例：Siri 意图、定时任务、语音控制都作用在同一个视图模型上
        let vm = LightingViewModel.shared
        _viewModel = StateObject(wrappedValue: vm)

        ScheduleController.shared.executor = { action in
            vm.perform(action)
        }
        VoiceControlController.shared.onCommand = { command in
            vm.perform(voice: command)
        }
        TriggerEngine.shared.start()
        PeripheralMonitor.shared.start()
        PeripheralMonitor.shared.onKeyEvent = { page, usage in
            MacroRouter.handle(usagePage: page, usage: usage)
        }
        if let key = ProcessInfo.processInfo.environment["ALIENMAC_SELFTEST_KEY"], let usage = Int(key) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                MacroRouter.handle(usagePage: 0x07, usage: usage)
            }
        }
        // `--dump-device-report <路径>`：采集一份设备报告就退出，不开窗口（作者排查 / 发布前自测）
        _ = DeviceReportService.dumpIfRequested()
    }


    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(viewModel)
        }
        .windowStyle(.titleBar)
        // 窗口初始尺寸与最小尺寸改在 AppDelegate 里用 NSWindow 设：
        // `.windowResizability` / `.defaultSize` 都是 macOS 13+ 才有的场景修饰器，12.x 编不过。
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .undoRedo) {
                Button("撤销灯光改动") {
                    LightingViewModel.shared.undo()
                }
                .keyboardShortcut("z", modifiers: .command)

                Button("重做灯光改动") {
                    LightingViewModel.shared.redo()
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
            }
        }

        // 菜单栏用 NSStatusItem 手工挂：MenuBarExtra 是 13+ 的 Scene，
        // 12.x 上根本不存在；NSStatusItem + NSPopover 在 12/13/14 行为一致，索性统一走这条。
    }
}

// MARK: - 菜单栏图标

/// 菜单栏常驻图标与弹出面板。
/// 用 NSPopover 承载 SwiftUI 的 MenuBarContent，等价于 MenuBarExtra 的 `.window` 样式：
/// 点图标弹面板，点面板外自动收起。
final class MenuBarController: NSObject, NSPopoverDelegate {
    static let shared = MenuBarController()

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var outsideMonitors: [Any] = []
    private var statTimer: Timer?
    /// 轮换模式下当前显示的指标下标
    private var rotateIndex = 0
    /// 轮换步进计数（按配置间隔切一项）
    private var rotateTick = 0
    /// 上一轮处于告警状态的指标 id（用于只在越限边沿发一次通知）
    private var lastAlerted: Set<String> = []

    func install() {
        guard statusItem == nil else { return }
        requestNotificationAuthorization()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = AppLogo.menuBarIcon
            button.imageScaling = .scaleProportionallyDown
            button.imagePosition = .imageLeft
            button.target = self
            button.action = #selector(togglePopover)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
        startStatTimer()
    }

    /// 菜单栏常驻小指标：CPU 占用 + 上下行网速，每 2.5 秒刷新；点击仍弹主面板。
    private func startStatTimer() {
        statTimer?.invalidate()
        statTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            self?.refreshStatTitle()
        }
        refreshStatTitle()
    }

    /// 单个菜单栏指标：文案 + 告警级别 + 通知正文
    private struct IndicatorPart {
        let id: String
        let text: String
        /// 红色告警（触发边沿通知）
        let alert: Bool
        /// 黄色提醒（偏高，不通知、不加 ⚠️）
        let warn: Bool
        let alertDetail: String?
    }

    private func refreshStatTitle() {
        guard let button = statusItem?.button else { return }
        let vm = LightingViewModel.shared
        let stat = SystemStatReader.shared.snapshot()

        let requested = vm.menuBarIndicators.isEmpty ? ["cpu", "net"] : vm.menuBarIndicators
        let allParts = Self.parts(for: requested, stat: stat, vm: vm)
        let parts0 = allParts.isEmpty ? Self.parts(for: ["cpu", "net"], stat: stat, vm: vm) : allParts

        // 告警边沿检测基于全量指标（轮换渲染不影响告警判断），只在越限瞬间通知一次
        notifyAlerts(parts: parts0)

        // 轮换模式：按配置间隔每项停留，到点再切下一项
        var parts = parts0
        if vm.menuBarRotate, parts.count > 1 {
            let period = max(1, Int(round(max(1, vm.rotateInterval) / 2.5)))
            rotateTick += 1
            if rotateTick >= period {
                rotateIndex = (rotateIndex + 1) % parts.count
                rotateTick = 0
            }
            parts = [parts[rotateIndex]]
        } else {
            rotateIndex = 0
            rotateTick = 0
        }

        let normal: [NSAttributedString.Key: Any] = [
            .font: NSFont.menuBarFont(ofSize: 0),
            .foregroundColor: NSColor.labelColor
        ]
        let alert: [NSAttributedString.Key: Any] = [
            .font: NSFont.menuBarFont(ofSize: 0),
            .foregroundColor: NSColor.systemRed
        ]
        let warn: [NSAttributedString.Key: Any] = [
            .font: NSFont.menuBarFont(ofSize: 0),
            .foregroundColor: NSColor.systemYellow
        ]
        let attr = NSMutableAttributedString()
        attr.append(NSAttributedString(string: " ", attributes: normal))
        for (i, part) in parts.enumerated() {
            if i > 0 { attr.append(NSAttributedString(string: "  ", attributes: normal)) }
            let text = part.alert ? "⚠️\(part.text)" : part.text
            let attrs = part.alert ? alert : (part.warn ? warn : normal)
            attr.append(NSAttributedString(string: text, attributes: attrs))
        }
        button.attributedTitle = attr
    }

    /// 只在某指标从正常越到告警边沿时发一条通知，持续告警不重复轰炸
    private func notifyAlerts(parts: [IndicatorPart]) {
        let current = Set(parts.filter { $0.alert }.map { $0.id })
        let newly = current.subtracting(lastAlerted)
        lastAlerted = current
        for id in newly {
            guard let part = parts.first(where: { $0.id == id }), let detail = part.alertDetail else { continue }
            Self.sendAlert(detail)
        }
    }

    private func requestNotificationAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            if granted { NSLog("AlienMAC 告警通知已授权") }
            self?.refreshNotificationAuthorization()
        }
        refreshNotificationAuthorization()
    }

    /// 设置页出现时主动复查一次通知授权状态（从系统设置返回后刷新提示）
    func refreshAuthorizationStatus() {
        refreshNotificationAuthorization()
    }

    /// 回填通知授权状态到 ViewModel，供设置页区分「未决定 / 已拒绝」文案
    private func refreshNotificationAuthorization() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let state: String
            switch settings.authorizationStatus {
            case .authorized, .provisional: state = "authorized"
            case .denied: state = "denied"
            default: state = "unknown"
            }
            DispatchQueue.main.async {
                LightingViewModel.shared.notificationAuth = state
            }
        }
    }

    private static func sendAlert(_ detail: String) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = "AlienMAC 告警"
        content.body = detail
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(req)
    }

    private static func parts(for ids: [String], stat: SystemStat, vm: LightingViewModel) -> [IndicatorPart] {
        var out: [IndicatorPart] = []
        for id in ids {
            switch id {
            case "cpu":
                if let user = stat.cpuUser, let sys = stat.cpuSys {
                    out.append(IndicatorPart(id: id, text: String(format: "%.0f%%", user + sys), alert: false, warn: false, alertDetail: nil))
                }
            case "net":
                let downK = stat.netDown / 1024
                let upK = stat.netUp / 1024
                let peakK = max(downK, upK)
                let alert = vm.netThreshold > 0 && peakK >= vm.netThreshold
                let detail = alert ? String(format: "网速 %.0fK/s 超过阈值 %.0fK/s", peakK, vm.netThreshold) : nil
                out.append(IndicatorPart(id: id, text: "↓\(netText(stat.netDown)) ↑\(netText(stat.netUp))", alert: alert, warn: false, alertDetail: detail))
            case "temp":
                if let t = stat.maxTemp {
                    let alert = t >= vm.tempThreshold
                    let detail = alert ? String(format: "温度 %.0f° 超过阈值 %.0f°", t, vm.tempThreshold) : nil
                    out.append(IndicatorPart(id: id, text: String(format: "%.0f°", t), alert: alert, warn: false, alertDetail: detail))
                }
            case "memory":
                if let m = stat.memoryUsedPercent {
                    let overThreshold = m >= vm.memThreshold
                    let pressure = stat.memoryPressure
                    // 紧张(4)：红色告警并发通知；偏高(2)：黄色提醒不通知；正常按占用阈值判断
                    var alert = overThreshold
                    var warn = false
                    var detail: String?
                    if pressure == 4 {
                        alert = true
                        detail = String(format: "内存压力紧张，占用 %.0f%%", m)
                    } else if pressure == 2 {
                        warn = !alert
                    }
                    if alert, detail == nil {
                        detail = String(format: "内存 %.0f%% 超过阈值 %.0f%%", m, vm.memThreshold)
                    }
                    out.append(IndicatorPart(id: id, text: String(format: "%.0f%%", m), alert: alert, warn: warn, alertDetail: detail))
                }
            case "battery":
                if let b = stat.batteryPercent {
                    let alert = !stat.batteryCharging && b <= vm.battLowThreshold
                    let detail = alert ? String(format: "电量 %d%% 低于 %d%%", b, vm.battLowThreshold) : nil
                    out.append(IndicatorPart(id: id, text: stat.batteryCharging ? "⚡\(b)%" : "\(b)%", alert: alert, warn: false, alertDetail: detail))
                }
            default:
                break
            }
        }
        return out
    }

    private static func netText(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 1024 * 1024 {
            return String(format: "%.1fM", bytesPerSecond / 1024 / 1024)
        }
        if bytesPerSecond >= 1024 {
            return String(format: "%.0fK", bytesPerSecond / 1024)
        }
        return "0"
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        // MenuBarExtra 会给内容自动垫一层系统材质，NSPopover 不会。
        // 内容区自带 `.frame(width: 300)` 但没有背景色，直接塞进 popover 会透出背后的窗口，
        // 所以这里手工套一层 NSVisualEffectView(.popover)，视觉上和系统弹窗一致。
        let host = NSHostingController(rootView: MenuBarContent(viewModel: LightingViewModel.shared))
        host.view.layoutSubtreeIfNeeded()
        var size = host.view.fittingSize
        if !size.width.isFinite || size.width < 1 { size.width = 300 }
        if !size.height.isFinite || size.height < 1 { size.height = 320 }
        NSLog("AlienMAC 菜单栏面板 fitting=%{public}@", NSStringFromSize(size))
        // SwiftUI 的 fittingSize 不含末行描边余量，实测会切掉「⌥⌘L … 退出」那一行的下沿，
        // 这里补 10pt 让它完整露出（少补会切字，多补会留白）。
        size.height += 10
        host.view.frame = NSRect(origin: .zero, size: size)
        host.view.autoresizingMask = [.width, .height]

        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.addSubview(host.view)
        let container = NSViewController()
        container.view = effect

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentSize = size
        popover.contentViewController = container
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
        self.popover = popover
        startOutsideMonitors()
    }

    /// transient 在个别场景下不会自动收起，这里再加本地 + 全局点击监听做兜底：
    /// 弹窗显示期间，只要点击不在弹窗自己的窗口内，就主动关闭。
    private func startOutsideMonitors() {
        stopOutsideMonitors()
        let closeIfNeeded: (NSEvent) -> Void = { [weak self] event in
            DispatchQueue.main.async {
                guard let self, let pop = self.popover, pop.isShown else { return }
                // 拿不到弹窗窗口引用时保守处理，不误关弹窗内操作
                guard let panel = pop.contentViewController?.view.window else { return }
                // 点击落在弹窗自己的窗口内（点色板 / 按钮 / 滑块）不拦截
                if let win = event.window, win == panel { return }
                pop.performClose(nil)
            }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            closeIfNeeded(event)
            return event
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            closeIfNeeded(event)
        }
        outsideMonitors = [local, global]
    }

    private func stopOutsideMonitors() {
        outsideMonitors.forEach { NSEvent.removeMonitor($0) }
        outsideMonitors = []
    }

    func popoverDidClose(_ notification: Notification) {
        popover = nil
        stopOutsideMonitors()
    }
}

// MARK: - AppDelegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var scrollBarApplyQueued = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        MenuBarController.shared.install()
        // Fn 功能键双通道旁听（只监听不吞键）；GPU 标记开机自检回滚
        FnKeyMonitor.shared.onEvent = { event in
            if event.action == .gpuSwitch {
                GpuModeController.shared.armPendingToggle()
            }
        }
        FnKeyMonitor.shared.start()
        GpuModeController.shared.selfHealIfNeeded(actualIsDiscrete: GpuModeController.detectActualIsDiscrete())
        // SwiftUI 懒加载出来的滚动区要等布局完成后再补刷一次
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            ScrollBarStyle.applyPersistentToAllWindows()
        }
        // 面板切换、内容增删导致滚动条重建时，重新套用常驻样式（0.08s 内合并一次）
        NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleScrollBarApply()
        }
        // 窗口尺寸：12.x 没有 defaultSize 修饰器，这里直接调 NSWindow。
        // 取屏幕可见区域与默认尺寸的较小值，避免在 1440×900 的笔记本上开出超屏窗口。
        DispatchQueue.main.async {
            guard let window = NSApp.windows.filter({ !($0 is NSPanel) }).first(where: { $0.title == "AlienMAC" })
                ?? NSApp.windows.filter({ !($0 is NSPanel) }).first else { return }
            window.contentMinSize = NSSize(width: 1180, height: 720)
            let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let width = min(AppTheme.defaultWindowWidth, visible.width - 40)
            let height = min(AppTheme.defaultWindowHeight, visible.height - 40)
            window.setContentSize(NSSize(width: width, height: height))
            window.center()
            window.makeKeyAndOrderFront(nil)
        }
        // 最小化前把 3D 场景当前帧塞进 miniwindowImage：系统自动抓的窗口快照抓不到
        // SceneKit/Metal 的 GPU 合成层，Dock 缩略图会退化成黑块/只剩标题。
        NotificationCenter.default.addObserver(
            forName: NSWindow.willMiniaturizeNotification,
            object: nil, queue: .main
        ) { note in
            guard let win = note.object as? NSWindow else { return }
            Self.applyMiniThumbnail(to: win)
        }
    }

    /// 用 SceneKit 视图当前帧作为最小化缩略图，兜底系统快照抓不到 GPU 层的问题。
    private static func applyMiniThumbnail(to window: NSWindow) {
        guard let view = LaptopSceneNSView.shared,
              view.bounds.width > 4, view.bounds.height > 4 else { return }
        window.miniwindowImage = view.snapshot()
    }

    private func scheduleScrollBarApply() {
        guard !scrollBarApplyQueued else { return }
        scrollBarApplyQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.scrollBarApplyQueued = false
            ScrollBarStyle.applyPersistentToAllWindows()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 同步写盘：异步版在进程退出后可能来不及写，最后几次设置改动会丢
        SettingsStore.shared.flush()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        LightingViewModel.shared.refreshLoginState()
    }

    // 不参与「恢复上次窗口」。
    // 崩过的那次就发生在恢复窗口时（SceneKit 渲染线程 EXC_BAD_ACCESS），之后 macOS 每次启动都弹
    // 「上次打开 AlienMAC 时它在重新打开窗口时意外退出，要再试一次吗」——那是模态弹窗，
    // 主窗口永远创建不出来、8899 也不监听，用户看到的就是「一直弹错、App 像打不开」。
    // 直接把状态恢复关掉，启动永远走干净的首次路径。
    func applicationShouldSaveApplicationState(_ sender: NSApplication) -> Bool { false }
    func applicationShouldRestoreApplicationState(_ sender: NSApplication) -> Bool { false }
}

// MARK: - 菜单栏快捷控制

struct MenuBarContent: View {
    @ObservedObject var viewModel: LightingViewModel
    @ObservedObject private var monitor = PeripheralMonitor.shared
    @ObservedObject private var sync = AW558Sync.shared

    /// 外设快捷：鼠标当前下发的颜色（改亮度时据此重发）与外设亮度档
    @State private var mouseColor: Color?
    @State private var mouseBrightness: Double = 100
    @State private var mouseEffect: AW558Profile.Effect = .color
    @State private var mouseTempo: Int = 1   // 0 慢 / 1 中 / 2 快

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                // 弹出的面板里这只头和菜单栏那只一起放大，保持原图比例
                Image(nsImage: AppLogo.headerIcon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(height: 28)
                Text("AlienMAC")
                    .font(.system(size: 15 * AppTheme.fontScale, weight: .semibold))
                Button {
                    showMainWindow()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "macwindow")
                        Text("主界面")
                    }
                    .font(.system(size: 12 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                Spacer()
                Circle()
                    .fill(viewModel.isConnected ? Color.green : Color.red)
                    .frame(width: 8, height: 8)
            }

            Divider()

            // MARK: 电脑灯控
            HStack {
                sectionLabel("电脑")
                Spacer()
                Button {
                    swapColors(with: aw558)
                } label: {
                    Circle()
                        .fill(viewModel.currentColor)
                        .frame(width: 12, height: 12)
                    Text(hex(viewModel.currentColor))
                        .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("点按与鼠标当前色互换")
            }

            HStack(spacing: 8) {
                ForEach(Array(rainbowColors.enumerated()), id: \.offset) { _, color in
                    Button {
                        viewModel.currentColor = color
                        viewModel.currentEffect = .color
                        viewModel.liveApply()
                    } label: {
                        Circle()
                            .fill(color)
                            .frame(width: 22, height: 22)
                            .overlay(Circle().stroke(Color.gray.opacity(0.3), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }

            LightEffectRow(selected: viewModel.currentEffect, options: LightEffect.allCases) { effect in
                viewModel.currentEffect = effect
                viewModel.liveApply()
            }

            if !viewModel.customPresets.isEmpty {
                Text("我的预设")
                    .font(.system(size: 13 * AppTheme.fontScale))
                    .foregroundColor(.secondary)

                ForEach(viewModel.customPresets) { preset in
                    Button {
                        viewModel.applyCustomPreset(preset)
                    } label: {
                        HStack(spacing: 8) {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(LinearGradient(colors: [preset.color, preset.secondaryColor],
                                                     startPoint: .leading, endPoint: .trailing))
                                .frame(width: 24, height: 14)
                            Text(preset.name)
                            Spacer()
                            Text(preset.scopeDescription)
                                .font(.system(size: 12 * AppTheme.fontScale))
                                .foregroundColor(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack {
                Image(systemName: "sun.max.fill")
                Slider(value: $viewModel.brightness, in: 0...100) {
                    Text("亮度")
                } onEditingChanged: { editing in
                    if !editing { viewModel.onBrightnessChanged() }
                }
                Text("\(Int(viewModel.brightness))%")
                    .font(.system(size: 12 * AppTheme.fontScale))
                    .frame(width: 38, alignment: .trailing)
            }

            HStack(spacing: 8) {
                Button {
                    viewModel.toggleLights()
                } label: {
                    Label(viewModel.isLightsOff ? "开灯" : "关灯",
                          systemImage: viewModel.isLightsOff ? "lightbulb.fill" : "lightbulb.slash")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(AlienPillButtonStyle())

                Button {
                    viewModel.applyFromMenuBar()
                } label: {
                    Label("应用", systemImage: "checkmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(AlienPillButtonStyle(prominent: true))
            }

            // MARK: 外设灯控（AW558 鼠标；未接入则整组隐藏）
            if let mouse = aw558 {
                Divider()
                HStack {
                    sectionLabel("外设 · AW558")
                    Spacer()
                    Button {
                        swapColors(with: mouse)
                    } label: {
                        Circle()
                            .fill(mouseColor ?? viewModel.currentColor)
                            .frame(width: 12, height: 12)
                        Text(hex(mouseColor ?? viewModel.currentColor))
                            .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("点按与主机主色互换")
                }

                HStack(spacing: 8) {
                    ForEach(Array(rainbowColors.enumerated()), id: \.offset) { _, color in
                        Button {
                            mouseColor = color
                            mouseEffect = .color
                            sendMouse(color: color, device: mouse)
                        } label: {
                            Circle()
                                .fill(color)
                                .frame(width: 20, height: 20)
                                .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }

                MouseEffectRow(selected: mouseEffect, options: peripheralEffects) { effect in
                    applyMouseEffect(effect, device: mouse)
                }

                HStack(spacing: 6) {
                    Text("节奏")
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                    ForEach(0..<AW558Profile.tempoTitles.count, id: \.self) { i in
                        Button {
                            mouseTempo = i
                            applyMouseEffect(mouseEffect, device: mouse)
                        } label: {
                            Text(AW558Profile.tempoTitles[i])
                                .lineLimit(1)
                                .font(.system(size: 10.5 * AppTheme.fontScale))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Capsule()
                                    .fill(i == mouseTempo ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.12)))
                                .foregroundColor(i == mouseTempo ? .accentColor : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                HStack {
                    Image(systemName: "sun.max.fill")
                    Slider(value: $mouseBrightness, in: 0...100) {
                        Text("亮度")
                    } onEditingChanged: { editing in
                        if !editing { resendMouse(device: mouse) }
                    }
                    Text("\(Int(mouseBrightness))%")
                        .font(.system(size: 12 * AppTheme.fontScale))
                        .frame(width: 38, alignment: .trailing)
                }

                HStack(spacing: 8) {
                    Button { mouseFollowMainColor(mouse) } label: {
                        Label("鼠标同色", systemImage: "paintbrush.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AlienPillButtonStyle())

                    Button { mouseBlackout(mouse) } label: {
                        Label("鼠标熄灯", systemImage: "lightbulb.slash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AlienPillButtonStyle())
                }
            }

            Divider()

            HStack {
                Text("⌥⌘L 开关 · ⌥⌘↑↓ 亮度")
                    .font(.system(size: 12 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                Spacer()
                Button("退出") { NSApp.terminate(nil) }
                    .buttonStyle(.link)
                    .font(.system(size: 12 * AppTheme.fontScale))
            }
        }
        .padding()
        .frame(width: 310)
        .onReceive(sync.$settings) { s in
            // 主界面 / 远程改动外设设置后，弹窗本地状态跟随刷新（主界面 → 弹窗方向）
            mouseColor = Self.colorFromHex(s.color1)
            if let eff = AW558Profile.Effect(rawValue: s.effectRaw) {
                mouseEffect = eff
            }
            mouseBrightness = Double(s.brightness)
            mouseTempo = AW558Profile.tempoStep(ms: Double(s.tempoMsResolved))
        }
    }

    /// 彩虹基色（红橙黄绿青蓝紫），电脑与外设共用
    private var rainbowColors: [Color] {
        [
            Color(red: 1.0, green: 0.0, blue: 0.0),   // 红
            Color(red: 1.0, green: 0.5, blue: 0.0),   // 橙
            Color(red: 1.0, green: 1.0, blue: 0.0),   // 黄
            Color(red: 0.0, green: 0.78, blue: 0.0),  // 绿
            Color(red: 0.0, green: 0.88, blue: 0.88), // 青
            Color(red: 0.0, green: 0.31, blue: 0.94), // 蓝
            Color(red: 0.88, green: 0.0, blue: 0.94)  // 紫
        ]
    }

    /// 外设菜单栏可选的官方灯效（去掉烟花/官方蓝等偏门项）
    private let peripheralEffects: [AW558Profile.Effect] = [.color, .pulse, .breathing, .spectrum, .morph, .rotary]

    /// 当前接入的 AW558 鼠标；没有就不渲染外设快捷区
    private var aw558: PeripheralDevice? {
        monitor.devices.first(where: { $0.product.uppercased().contains("AW558") })
            ?? monitor.devices.first(where: { $0.vendorID == 0x04CA && $0.productID == 0x00A5 })
    }

    private func sRGB(_ color: Color) -> (r: Int, g: Int, b: Int) {
        guard let ns = NSColor(color).usingColorSpace(.sRGB) else { return (0, 0, 0) }
        return (Int(round(ns.redComponent * 255)),
                Int(round(ns.greenComponent * 255)),
                Int(round(ns.blueComponent * 255)))
    }

    /// 分组小标题：电脑 / 外设 的分区标题
    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12 * AppTheme.fontScale, weight: .semibold))
            .foregroundColor(.secondary)
    }

    /// 鼠标灯色跟随主机当前主色
    private func mouseFollowMainColor(_ device: PeripheralDevice) {
        mouseColor = viewModel.currentColor
        sendMouse(color: viewModel.currentColor, device: device)
    }

    /// 点选外设官方灯效：按当前鼠标色 + 亮度 + 节奏档位组装完整灯效设置下发
    private func applyMouseEffect(_ effect: AW558Profile.Effect, device: PeripheralDevice) {
        mouseEffect = effect
        var s = AW558ControlSettings()
        s.effectRaw = effect.rawValue
        s.color1 = hex(mouseColor ?? viewModel.currentColor)
        s.brightness = Int(mouseBrightness.rounded())
        s.tempoMs = AW558Profile.tempoMs[min(max(mouseTempo, 0), 2)]
        _ = AW558Console.applyLighting(s, vid: device.vendorID, pid: device.productID)
        sync.update(from: s, vid: device.vendorID, pid: device.productID)
    }

    /// 主机主色与鼠标当前色互换：主机 ← 鼠标色，鼠标 ← 主机色
    private func swapColors(with device: PeripheralDevice?) {
        let main = viewModel.currentColor
        let mouse = mouseColor ?? viewModel.currentColor
        viewModel.currentColor = mouse
        viewModel.liveApply()
        mouseColor = main
        if let device {
            sendMouse(color: main, device: device)
        }
    }

    /// 颜色转 6 位大写 hex（用于状态回显）
    private func hex(_ color: Color) -> String {
        let c = sRGB(color)
        return String(format: "%02X%02X%02X", c.r, c.g, c.b)
    }

    /// 6 位 hex 还原为 Color（外设设置回显用）
    private static func colorFromHex(_ hex: String) -> Color? {
        let v = Int(hex, radix: 16) ?? 0
        let r = Double((v >> 16) & 0xff) / 255
        let g = Double((v >> 8) & 0xff) / 255
        let b = Double(v & 0xff) / 255
        return Color(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }

    /// 外设亮度滑块松手后，按当前鼠标色重发一帧
    private func resendMouse(device: PeripheralDevice) {
        sendMouse(color: mouseColor ?? viewModel.currentColor, device: device)
    }

    /// 组装并下发鼠标单色帧（带外设当前亮度档）
    private func sendMouse(color: Color, device: PeripheralDevice) {
        let rgb = sRGB(color)
        let frame = FXMouseCodec.singleColor(r: rgb.r, g: rgb.g, b: rgb.b,
                                             brightness: Int(mouseBrightness.rounded()))
        _ = PeripheralLightSender.send(payload: frame, vid: device.vendorID, pid: device.productID)
        var push = AW558ControlSettings()
        push.color1 = hex(color)
        push.brightness = Int(mouseBrightness.rounded())
        sync.update(from: push, vid: device.vendorID, pid: device.productID)
    }

    /// 鼠标熄灯：全 0 单色帧
    private func mouseBlackout(_ device: PeripheralDevice) {
        let frame = FXMouseCodec.singleColor(r: 0, g: 0, b: 0, brightness: 0)
        _ = PeripheralLightSender.send(payload: frame, vid: device.vendorID, pid: device.productID)
    }

    /// 从菜单栏弹窗回到主界面：激活 App，并把主窗口上屏 / 取消最小化。
    /// 只调 NSApp.activate 在主窗口被最小化或藏在其他空间时不会有可见反应。
    /// 注意：SwiftUI 主窗口的 canBecomeMain 可能为 false，不能拿它当筛选条件，
    /// 否则会把主窗口滤掉、什么都不做；这里排除 NSPanel（popover）后按标题匹配，兜底取首个普通窗口。
    /// 主窗口被彻底关闭后 NSApp.windows 里可能已没有普通窗口，此时重建一个承载 ContentView 的窗口。
    private func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        let ordinary = NSApp.windows.filter { !($0 is NSPanel) }
        if let win = ordinary.first(where: { $0.title == "AlienMAC" }) ?? ordinary.first {
            if win.isMiniaturized { win.deminiaturize(nil) }
            win.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: ContentView().environmentObject(LightingViewModel.shared))
        let win = NSWindow(contentViewController: host)
        win.title = "AlienMAC"
        win.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        win.center()
        Self.reopenedWindow = win
        win.makeKeyAndOrderFront(nil)
    }

    /// 持有兜底重建的窗口，避免被释放后立刻消失
    private static var reopenedWindow: NSWindow?
}

/// 电脑灯效快捷行：常亮 / 脉冲 / 渐变 / 呼吸 / 光谱 / 光波 / 扫描
private struct LightEffectRow: View {
    let selected: LightEffect
    let options: [LightEffect]
    let onTap: (LightEffect) -> Void

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
            ForEach(options) { effect in
                Button {
                    onTap(effect)
                } label: {
                    Text(effect.rawValue)
                        .lineLimit(1)
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(Capsule()
                            .fill(effect == selected ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.12)))
                        .foregroundColor(effect == selected ? .accentColor : .primary)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// 外设（AW558）官方灯效快捷行
private struct MouseEffectRow: View {
    let selected: AW558Profile.Effect
    let options: [AW558Profile.Effect]
    let onTap: (AW558Profile.Effect) -> Void

    private func shortName(_ effect: AW558Profile.Effect) -> String {
        switch effect {
        case .color:       return "常亮"
        case .pulse:       return "脉冲"
        case .breathing:   return "呼吸"
        case .spectrum:    return "光谱"
        case .morph:       return "渐变"
        case .rotary:      return "旋转"
        case .fireworks:   return "烟花"
        case .defaultBlue: return "官方蓝"
        }
    }

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
            ForEach(options) { effect in
                Button {
                    onTap(effect)
                } label: {
                    Text(shortName(effect))
                        .lineLimit(1)
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(Capsule()
                            .fill(effect == selected ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.12)))
                        .foregroundColor(effect == selected ? .accentColor : .primary)
                }
                .buttonStyle(.plain)
            }
        }
    }
}
