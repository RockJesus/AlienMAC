//
//  ContentView.swift
//  AlienMAC
//
//  主界面：真实比例 3D 笔记本 + 玻璃控制面板
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

extension Notification.Name {
    /// 内联二级页请求回到灯效页（替代原来的 sheet dismiss）
    static let alienClosePanelPage = Notification.Name("AlienMACClosePanelPage")
}

/// 右侧竖排一级入口（原顶栏那一排按钮）
enum SidebarPage: String, CaseIterable, Identifiable {
    case light, touchpad, keys, presets, models, peripherals, vision, lan, sendspin, settings, debug, hackintosh

    var id: String { rawValue }

    /// 编辑灯区的页面：这些页面才在模型上画描边
    static let outlinePages: Set<SidebarPage> = [.light, .touchpad, .keys]

    var title: String {
        switch self {
        case .light: return "电脑"
        case .touchpad: return "触摸板"
        case .keys: return "按键"
        case .presets: return "预设"
        case .models: return "机型"
        case .peripherals: return "外设"
        case .vision: return "视听"
        case .lan: return "网络"
        case .sendspin: return "扬声器"
        case .settings: return "设置"
        case .debug: return "调试"
        case .hackintosh: return "黑苹果"
        }
    }

    var icon: String {
        switch self {
        case .light: return "lightbulb"
        case .touchpad: return "hand.point.up.left"
        case .keys: return "keyboard"
        case .presets: return "square.grid.2x2"
        case .models: return "laptopcomputer.and.arrow.down"
        case .peripherals: return "keyboard.badge.ellipsis"
        case .vision: return "eye"
        case .lan: return "network"
        case .sendspin: return "hifispeaker.fill"
        case .settings: return "gearshape"
        case .debug: return "waveform.path.ecg"
        case .hackintosh: return "applelogo"
        }
    }
}

/// 视听页（原「视觉」）的二级 tab：摄像头 / 扬声器（扬声器原先是左侧一级入口，现并入视听页）
enum VisionTab: String, CaseIterable, Identifiable {
    case camera, speaker

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .camera: return "摄像头"
        case .speaker: return "扬声器"
        }
    }

    var icon: String {
        switch self {
        case .camera: return "camera"
        case .speaker: return "hifispeaker.fill"
        }
    }

    var subtitle: String {
        switch self {
        case .camera: return "在场"
        case .speaker: return "网络音频"
        }
    }
}

/// SF Symbols 里「触发」「散热」这两个是 macOS 13 才有的，部署目标却是 12.0：
/// 在旧系统上 Image(systemName:) 只会画出一块空白，图标看着像丢了。
/// 所以按运行时真实存在的名字挑，缺了就退回低版本就有的同义符号。
enum SFSymbolPick {
    static func first(_ candidates: [String]) -> String {
        for name in candidates where NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil {
            return name
        }
        return candidates.last ?? "questionmark"
    }
}

struct ContentView: View {
    @EnvironmentObject var viewModel: LightingViewModel
    /// 直接观察 HID 控制器，保证调试日志实时刷新（日志追加不会触发 viewModel 的 objectWillChange）
    @ObservedObject private var fx = AlienFXController.shared
    @ObservedObject private var awcc6 = AWCC6Presets.shared
    @ObservedObject private var power = PowerStateWatcher.shared
    /// 外设连接：机身穿 FX 控制器，AW558 这类走外设通道，两者状态分开算
    @ObservedObject private var peripherals = PeripheralMonitor.shared

    @State private var awcc6Animation = "不套用"
    @State private var powerMapExpanded = false
    @State private var lidOpen = ProcessInfo.processInfo.environment["ALIENMAC_LID"] != "closed"
    @State private var pose: ScenePose = {
        switch ProcessInfo.processInfo.environment["ALIENMAC_POSE"] {
        case "top": return .top
        case "rear": return .rear
        default: return .hero
        }
    }()
    @State private var page: SidebarPage = {
        if let raw = ProcessInfo.processInfo.environment["ALIENMAC_PAGE"] {
            // 机型已并入调试页，旧入口回落到调试页
            if raw == "models" { return .debug }
            // 触摸板 / 按键已并入灯效页，旧入口落到灯效页
            if raw == "touchpad" || raw == "keys" || raw == "thermal" { return .light }
            if raw == "compat" { return .debug }
            // 扬声器已并入视听页二级 tab，旧入口落到视听页
            if raw == "sendspin" { return .vision }
            if let p = SidebarPage(rawValue: raw) { return p }
        }
        return .light
    }()
    @State private var debugSection: Int = {
        if let raw = ProcessInfo.processInfo.environment["ALIENMAC_PAGE"] {
            if raw == "compat" { return 0 }
            if raw == "models" { return 1 }
        }
        if let raw = ProcessInfo.processInfo.environment["ALIENMAC_DEBUG_SECTION"],
           let n = Int(raw), (0...4).contains(n) { return n }
        return 1
    }()
    @State private var showPresets = false
    @State private var showModels = false
    @State private var showSettings = false
    @State private var showPeripherals = false
    @State private var module: AlienModule = {
        if let raw = ProcessInfo.processInfo.environment["ALIENMAC_MODULE"],
           let m = AlienModule(rawValue: raw) { return m }
        let pageRaw = ProcessInfo.processInfo.environment["ALIENMAC_PAGE"]
        if pageRaw == "touchpad" { return .touchpad }
        if pageRaw == "keys" { return .keys }
        if pageRaw == "thermal" { return .thermal }
        return .fx
    }()
    @State private var visionTab: VisionTab = {
        let env = ProcessInfo.processInfo.environment
        if env["ALIENMAC_PAGE"] == "sendspin" { return .speaker }
        if let raw = env["ALIENMAC_VISION_TAB"], let t = VisionTab(rawValue: raw) { return t }
        return .camera
    }()
    @State private var showDebug = false
    /// 右下角「提交设备」浮层（内嵌，不弹独立窗口）
    @State private var showDeviceReport = false
    /// 右下角「打赏」浮层（微信 / 支付宝收款码）
    @State private var showReward = false
    /// 右侧控制面板是否整体折叠
    @State private var panelCollapsed = ProcessInfo.processInfo.environment["ALIENMAC_PANEL"] == "collapsed"
    @State private var showSavePresetSheet = false
    /// 预设面板是二级 sheet，不能再往它上面弹 sheet，改成面板内联命名
    @State private var inlinePresetNaming = false
    @State private var importResult = ""
    @State private var showImportResult = false
    @State private var newPresetName = ""
    @State private var screenHoverPoint: CGPoint?
    @State private var showKeyMap = false
    @State private var showUpdate = false
    /// 左下角播放器 WebView 视口高度，由前端按展开/折叠实测回传
    @State private var playerHeight: CGFloat = 90
    @State private var copyFlash = false
    @StateObject private var updater = UpdateChecker()
    @StateObject private var gesture = HandGestureController.shared
    @StateObject private var voice = VoiceControlController.shared
    @StateObject private var schedule = ScheduleController.shared

    @State private var showAddSchedule = false
    @State private var scheduleTime = Date()
    @State private var scheduleWeekdays: Set<Int> = []
    @State private var scheduleAction: ScheduleAction = .keyboardOff

    /// 3D 拆解（爆炸视图）；ALIENMAC_EXPLODED=1 时直接进拆解（自检截图用）
    @State private var exploded = ProcessInfo.processInfo.environment["ALIENMAC_EXPLODED"] == "1"
    @State private var lidBeforeExplode = true

    /// 灯效页二级 tab 的镜头/选区副作用：触摸板飞特写、按键进键盘选键、其它回整机
    private func applyLightingScope(_ item: AlienModule) {
        switch item {
        case .touchpad:
            viewModel.selectTouchpadOnly()
            LaptopSceneNSView.shared?.focusTouchpad()
        case .keys:
            LaptopSceneNSView.shared?.focusKeyboard()
        case .fx, .presets, .thermal:
            LaptopSceneNSView.shared?.clearDetailFocus()
        }
    }

    /// 灯区描边只在编辑灯效的页面出现
    private func syncOutlines() {
        // 二级 tab 里只有真正在编辑灯区的三个才画描边（预设 / 散热都不画）
        let lightingTabs: Set<AlienModule> = [.fx, .touchpad, .keys]
        let editing = (page == .light && lightingTabs.contains(module)) || SidebarPage.outlinePages.contains(page)
        if viewModel.outlinesEnabled != editing { viewModel.outlinesEnabled = editing }
    }

    var body: some View {
        ZStack {
            background

            GeometryReader { geo in
                // 面板展开时右侧让出面板宽度 + 18pt 呼吸位，场景只在左侧剩余区域内居中；折叠后全宽居中。
                let panelReserved: CGFloat = panelCollapsed ? 0 : AppTheme.panelWidth + 18
                let areaWidth = geo.size.width - panelReserved
                LaptopSceneView(viewModel: viewModel, lidOpen: $lidOpen, pose: pose,
                                exploded: exploded,
                                onScreenHover: { screenHoverPoint = $0 },
                                onMouseTap: {
                                    page = .peripherals
                                    LaptopSceneNSView.shared?.focusPeripheral()
                                },
                                keyPick: page == .light && module == .keys)
                    .onAppear {
                        syncOutlines()
                        // 直接落在外设页（含截图钩子）时，也要一开始就是外设特写机位
                        if page == .peripherals {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                                LaptopSceneNSView.shared?.focusPeripheral(animated: false)
                            }
                        }
                    }
                    .onChange(of: page) { _ in syncOutlines() }
                    .onChange(of: module) { _ in syncOutlines() }
                    .frame(width: areaWidth, height: geo.size.height)
                    .overlay(alignment: .topLeading) { screenHoverCapsule(in: geo.size) }
                    .overlay(alignment: .topLeading) {
                        // 在当前可用区域内水平居中：折叠按整窗宽居中，展开按让出侧边栏后的剩余区域居中
                        GeometryReader { proxy in
                            cameraPill
                                .position(
                                    x: proxy.size.width / 2,
                                    // 铺满全窗后，胶囊贴 App 底部固定边距悬浮
                                    y: proxy.size.height - 30
                                )
                        }
                        .allowsHitTesting(true)
                    }
                    .position(x: areaWidth / 2,
                              y: geo.size.height / 2)
            }
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                bottomBar
            }
            .padding(18)

            if !panelCollapsed {
                controlPanel
                    .padding(.trailing, 18)
                    .padding(.top, 18)
                    .padding(.bottom, 18)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            }
        }
        .frame(minWidth: 1140, minHeight: 780)
        // 一级入口不再弹窗：全部在右侧面板内联显示
        .onChange(of: showPresets) { on in if on { page = .presets } }
        .onChange(of: showModels) { on in if on { page = .models } }
        .onChange(of: showSettings) { on in if on { page = .settings } }
        .onChange(of: showPeripherals) { on in if on { page = .peripherals } }
        .onChange(of: showKeyMap) { on in if on { page = .keys } }
        .onChange(of: showDebug) { on in if on { page = .debug } }
        .onChange(of: page) { new in
            // 从面板里的「关闭」退回来时，page 回到灯效
            if new != .light {
                showPresets = (new == .presets)
                showModels = (new == .models)
                showSettings = (new == .settings)
                showPeripherals = (new == .peripherals)
                showKeyMap = (new == .keys)
                showDebug = (new == .debug)
            }
        }
        .onReceive(viewModel.objectWillChange) { _ in
            PerfProbe.shared.hit("vm.change")
        }
        .onReceive(NotificationCenter.default.publisher(for: .alienClosePanelPage)) { _ in
            page = .light
            showPresets = false; showModels = false; showSettings = false
            showPeripherals = false; showKeyMap = false; showDebug = false
        }
        // ⌘0 视角复位：用零尺寸的隐形按钮收快捷键，比在 NSView 里挂本地事件监听干净，
        // 也不会跟普通输入抢按键（不带 ⌘ 的 0 照旧打进去）
        .background(
            Button("视角复位") { LaptopSceneNSView.shared?.resetView() }
                .keyboardShortcut("0", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
        )
        .onAppear {
            if let raw = ProcessInfo.processInfo.environment["ALIENMAC_PAGE"],
               let target = SidebarPage(rawValue: raw) {
                page = target
            }
            // 截图/自检用：启动即展开右下角「提交设备」浮层
            if ProcessInfo.processInfo.environment["ALIENMAC_DEVICE_PANEL"] == "1" {
                showDeviceReport = true
            }
            if ProcessInfo.processInfo.environment["ALIENMAC_SHEET"] == "peripherals" {
                showPeripherals = true
            }
            if ProcessInfo.processInfo.environment["ALIENMAC_REWARD_PANEL"] == "1" {
                showReward = true
            }
            // 截图/自检用：启动即选中全部灯区，便于核对选中态配色
            if ProcessInfo.processInfo.environment["ALIENMAC_SELECT_ALL"] == "1" {
                viewModel.selectedZones = Set(LightZone.allIndividual)
            }
        }
        .onAppear {
            power.applyHandler = { state, anim in
                viewModel.applyPowerStateLight(state, animation: anim)
            }
            power.start()
        }
        .overlay(alignment: .bottomTrailing) {
            if showDeviceReport {
                DeviceReportPanel(isOpen: $showDeviceReport)
                    .padding(.trailing, 16)
                    .padding(.bottom, 54)   // 让出底部状态条 + 版本号胶囊
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if showReward {
                RewardPanel(isOpen: $showReward)
                    .padding(.trailing, 16)
                    .padding(.bottom, 54)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if panelCollapsed {
                Button {
                    panelCollapsed = false
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color.secondary.opacity(0.85))
                        .frame(width: 30, height: 30)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("展开控制面板")
                // 与折叠按钮同一落点：面板尾距 18 + 底栏内边距 16（水平）/ 底栏高 44、按钮 30 居中（垂直 7）
                .padding(.trailing, 34)
                .padding(.bottom, 25)
            }
        }
        .overlay(alignment: .bottomLeading) {
            PlayerWebView(height: $playerHeight)
                // 宽度按展开卡 372 + left 22 留余量；高度由前端实测回传，展开/折叠自适应
                .frame(width: 410, height: playerHeight)
                .padding(.leading, 34)
                .padding(.bottom, 18)
        }
        .onAppear {
            if ProcessInfo.processInfo.environment["ALIENMAC_COPYFLASH"] == "1" { copyFlash = true }
            updater.checkOnLaunchIfNeeded()
            // 手机访问：开机即开服务，扫码就能用，不需要手动开关
            WebBridge.shared.bind(viewModel)
            WebBridge.shared.start()
            PlayerStaticServer.shared.start()
            LanPeerService.shared.bind(viewModel)
            KVMService.shared.start()
        }
    }

    /// 单条「电源状态 → 官方动画」映射
    private func powerMapRow(_ st: AWCC6PowerState) -> some View {
        let current = power.overrideName(for: st)
        let official = power.officialAnimation(for: st)
        return HStack(spacing: 6) {
            Text(st.label)
                .font(.system(size: 10 * AppTheme.fontScale))
                .frame(width: 118, alignment: .leading)
            Text(verbatim: "官方 \(official?.Description ?? st.officialName) #\(official?.primaryID.map(String.init) ?? "-")")
                .font(.system(size: 9 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            Menu(current ?? "跟随官方") {
                Button("跟随官方") { power.setOverride(nil, for: st) }
                Divider()
                ForEach(awcc6.animations) { a in
                    Button("\(a.Description) #\(a.primaryID.map(String.init) ?? "-")") {
                        power.setOverride(a.Description, for: st)
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
            .frame(width: 210)
        }
    }

    /// 鼠标悬停在模型屏幕上时跟随光标的胶囊提示
    private func screenHoverCapsule(in size: CGSize) -> some View {
        Group {
            if let point = screenHoverPoint {
                HStack(spacing: 7) {
                    Image(systemName: "cursorarrow.click.2")
                        .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
                    Text("点击跳转 RockJesus 博客")
                        .font(.system(size: 14 * AppTheme.fontScale, weight: .medium))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .background(
                    Capsule().fill(Color(red: 0.10, green: 0.45, blue: 0.75).opacity(0.42))
                )
                .overlay(
                    Capsule().strokeBorder(Color.cyan.opacity(0.45), lineWidth: 0.8)
                )
                .shadow(color: Color.cyan.opacity(0.22), radius: 8, y: 3)
                .position(x: min(max(point.x, 88), max(size.width - 88, 88)),
                          y: max(point.y - 24, 18))
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.14), value: screenHoverPoint == nil)
    }

    // MARK: - 背景

    private var background: some View {
        ZStack {
            Color.black
            RadialGradient(
                colors: [
                    Color(red: 0.05, green: 0.12, blue: 0.22),
                    Color(red: 0.02, green: 0.03, blue: 0.06),
                    Color.black
                ],
                center: .init(x: 0.42, y: 0.38),
                startRadius: 60,
                endRadius: 900
            )
            LinearGradient(
                colors: [Color(red: 0.55, green: 0.1, blue: 0.7).opacity(0.12), .clear],
                startPoint: .bottomTrailing, endPoint: .center
            )
        }
        .ignoresSafeArea()
    }

    // MARK: - 顶栏

    private var topBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 10) {
                // 用 2 倍位图的高清版，不再把 18px 的小图硬放大；比例跟原图一致
                Image(nsImage: AppLogo.headerIcon)
                VStack(alignment: .leading, spacing: 1) {
                    Text("AlienMAC")
                        .font(.system(size: 17 * AppTheme.fontScale, weight: .semibold))
                    HStack(spacing: 6) {
                        Text(topSubtitle)
                            .font(.system(size: 11.5 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                        if viewModel.controller.modelNeedsConfirmation {
                            // 弱判定：这个 PID 在库里对多款机器，当前机型是按拓扑推断的，
                            // 别让用户以为灯区表已经对上了 —— 点一下就能交报告
                            Button { showDeviceReport = true } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "questionmark.circle")
                                        .font(.system(size: 8.5 * AppTheme.fontScale, weight: .semibold))
                                    Text("机型待确认")
                                        .font(.system(size: 9.5 * AppTheme.fontScale, weight: .medium))
                                }
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.yellow.opacity(0.16)))
                                .foregroundColor(.yellow)
                            }
                            .buttonStyle(.plain)
                            .help("当前机型是按共用 PID 的控制器拓扑推断的，灯区表可能不对。点这里提交一份设备报告，我把你这台正式并进机型库。")
                        }
                    }
                }
            }

            // 版本/更新入口已挪到面板右下角状态条，这里只留连接状态
            statusBadge

            Spacer()

        }
    }

    /// 顶部居中的视角胶囊（正面/俯视/后视 ｜ 合盖 拆解），跟面板胶囊同一套比例
    private var cameraPill: some View {
        GlassPillGroup {
            ForEach(ScenePose.allCases) { item in
                GlassPill(title: item.label, kind: pose == item ? .active : .normal) {
                    pose = item
                }
            }

            Rectangle().fill(Color.white.opacity(0.12))
                .frame(width: 1, height: 14)
                .padding(.horizontal, 3)

            GlassPill(title: lidOpen ? "合盖" : "开盖",
                      kind: lidOpen ? .normal : .active) {
                lidOpen.toggle()
            }

            GlassPill(title: "拆解", kind: exploded ? .accent : .normal) {
                setExploded(!exploded)
            }
        }
    }

    /// 顶栏版本号：没有新版时显示当前版本，已是最新时带个对勾。
    /// 点一下就是手动检查更新
    private func versionBadge(latest: Bool) -> some View {
        let checking = updater.state == .checking
        return Button {
            updater.check()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: checking ? "arrow.triangle.2.circlepath"
                      : (latest ? "checkmark.seal.fill" : "shippingbox.fill"))
                    .font(.system(size: 11.5 * AppTheme.fontScale, weight: .semibold))
                    .foregroundColor(checking ? .secondary
                                     : (latest ? Color(red: 0.3, green: 0.9, blue: 0.62) : .secondary))
                Text(checking ? "检查更新中…" : "v\(UpdateChecker.currentVersion)")
                    .font(.system(size: 13 * AppTheme.fontScale, weight: .medium,
                                  design: checking ? .default : .monospaced))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.08), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(checking ? "正在检查更新" : "点击检查更新")
    }

    /// 顶栏「新版本」胶囊：跟在「已连接」后面，点开就是更新弹窗
    private func updatePill(_ version: String) -> some View {
        Button { page = .settings; showUpdate = true } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
                Text("新版本 v\(version)")
                    .font(.system(size: 13.5 * AppTheme.fontScale, weight: .semibold))
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(
                Capsule().fill(LinearGradient(colors: [Color(red: 0.15, green: 0.85, blue: 1).opacity(0.30),
                                                      Color(red: 0.65, green: 0.35, blue: 1).opacity(0.30)],
                                              startPoint: .leading, endPoint: .trailing))
            )
            .overlay(Capsule().stroke(Color.cyan.opacity(0.55), lineWidth: 1))
            .shadow(color: Color.cyan.opacity(0.25), radius: 8)
        }
        .buttonStyle(.plain)
    }

    /// 本机在线的外设（排除机身内置灯控）：AW558 这类鼠标算外设，不算「机身」
    private var livePeripherals: [PeripheralDevice] {
        // 一只鼠标会挂好几个 HID 接口，按 VID:PID 去重才算「几台」
        var seen = Set<String>()
        return peripherals.devices.filter { d in
            guard !d.isBuiltIn else { return false }
            guard PeripheralCatalog.shared.family(for: d).canSend else { return false }
            return seen.insert("\(d.vendorID):\(d.productID)").inserted
        }
    }

    /// 外设短名：设备库里的型号优先，取不到就用 HID 产品名
    private var peripheralName: String? {
        guard let first = livePeripherals.first else { return nil }
        if let model = PeripheralCatalog.shared.device(vid: first.vendorID, pid: first.productID)?.model,
           !model.isEmpty {
            // 设备库 model 常是整串产品名，压成型号码（AW558）
            return Self.shortHardwareName(model)
        }
        return Self.shortHardwareName(first.product)
    }

    /// 从 "Alienware Advanced Gaming Mouse AW558" 里挑出 AW558 这种型号码
    private static func shortHardwareName(_ raw: String) -> String {
        let tokens = raw.split(separator: " ").map(String.init)
        if let code = tokens.first(where: { t in
            let up = t.uppercased()
            guard up.hasPrefix("AW"), up.count > 2 else { return false }
            return up.dropFirst(2).allSatisfy { $0.isNumber }
        }) { return code }
        return tokens.last ?? raw
    }

    /// 设备连接状态：机身 FX 与外设各算一份
    private enum LinkState { case none, host, peripheral, both }

    private var linkState: LinkState {
        let hasPeripheral = !livePeripherals.isEmpty
        if viewModel.isConnected && hasPeripheral { return .both }
        if viewModel.isConnected { return .host }
        if hasPeripheral { return .peripheral }
        return .none
    }

    /// 顶栏副标题：断连时直接说清它在等什么，不再和右侧状态点重复表达同一件事；
    /// 连上（或只剩外设）后回到「Alienware + 型号」。
    private var topSubtitle: String {
        if case .none = linkState { return "未连接 · 等机身灯控" }
        return viewModel.controller.model.brandTitle
    }

    /// 顶栏状态徽标 / 底栏共用的口径文案
    private var linkSummary: String {
        switch linkState {
        case .none:       return "未连接"
        case .host:       return "已连接"
        case .both:       return "机身 + \(livePeripherals.count) 外设"
        case .peripheral: return (peripheralName ?? "外设") + " 已连接"
        }
    }

    private var linkColor: Color {
        switch linkState {
        case .none:       return .red
        case .host:       return Color(red: 0.2, green: 0.95, blue: 0.6)
        case .both:       return Color(red: 0.2, green: 0.95, blue: 0.6)
        case .peripheral: return Color(red: 0.30, green: 0.85, blue: 1.0)
        }
    }

    /// 顶栏状态：断连时只留一颗红点（「未连接」已写在副标题里，不必两处重复），
    /// 连上后展开成「设备 + 状态」的胶囊。
    private var statusBadge: some View {
        Group {
            if case .none = linkState {
                Circle()
                    .fill(linkColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: linkColor, radius: 4)
                    .padding(.horizontal, 4)
            } else {
                HStack(spacing: 5) {
                    Circle()
                        .fill(linkColor)
                        .frame(width: 6, height: 6)
                        .shadow(color: linkColor, radius: 3)
                    Text(linkSummary)
                        .font(.system(size: 11.5 * AppTheme.fontScale, weight: .medium))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.08), lineWidth: 1))
            }
        }
        .help(linkHelp)
    }

    private var linkHelp: String {
        var parts: [String] = []
        parts.append(viewModel.isConnected
                     ? "机身 FX 控制器：已连接（\(viewModel.controller.model.name)）"
                     : "机身 FX 控制器：未连接（这台机器没有 Alienware 机身灯控）")
        if let name = peripheralName {
            parts.append("外设：\(name) ×\(livePeripherals.count)，可下发")
        } else {
            parts.append("外设：未检测到可下发的外设")
        }
        return parts.joined(separator: "\n")
    }

    private func glassButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 11 * AppTheme.fontScale, weight: .medium))
                Text(title).font(.system(size: 11.5 * AppTheme.fontScale, weight: .medium))
            }
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.1), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 右侧控制面板

    private var controlPanel: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                sidebarNav
                Rectangle()
                    .fill(Color.white.opacity(0.05))
                    .frame(height: 1)
                    .padding(.horizontal, PanelMetrics.pagePadding)
                sidebarContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            panelStatusBar
        }
        .frame(width: 510)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(Color.white.opacity(0.1), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.4), radius: 24, y: 10)
        // 调色、次色、效果、速度、亮度：改动即写硬件，不用再点「应用」
        .onChange(of: viewModel.currentColor) { _ in viewModel.liveApply() }
        .onChange(of: viewModel.secondaryColor) { _ in viewModel.liveApply() }
        .onChange(of: viewModel.currentEffect) { _ in viewModel.liveApply() }
        .onChange(of: viewModel.tempo) { _ in viewModel.liveApply() }
        .onChange(of: viewModel.brightness) { _ in viewModel.onBrightnessChanged() }
    }

    // MARK: 状态条右下角的更新入口

    private var updateEntryTitle: String {
        switch updater.state {
        case .available(let v, _, _, _): return "新版本 v\(v)"
        case .checking: return "检查中"
        default: return "v\(AppInfo.shortVersion)"
        }
    }

    private var updateEntryIcon: String {
        switch updater.state {
        case .available: return "arrow.down.circle.fill"
        case .checking: return "arrow.triangle.2.circlepath"
        default: return "shippingbox.fill"
        }
    }

    private var updateEntryHighlighted: Bool {
        if case .available = updater.state { return true }
        return false
    }

    private var updateEntryColor: Color {
        switch updater.state {
        case .available: return Color(red: 0.25, green: 0.85, blue: 1)
        case .checking: return Color(nsColor: .secondaryLabelColor)
        default: return Color(red: 0.36, green: 0.82, blue: 1.0)
        }
    }

    private var updateEntryHelp: String {
        switch updater.state {
        case .available(let v, _, _, _): return "发现 v\(v)，点开查看更新说明"
        case .checking: return "正在检查更新"
        default: return "点击打开版本更新"
        }
    }

    /// 更新中心：状态条点开后在右侧面板内联展示，不开新窗口
    private func openUpdateCenter() {
        page = .settings
        showUpdate = true
        switch updater.state {
        case .idle, .failed: updater.check()
        default: break
        }
    }

    @AppStorage("AlienMAC.profile") private var profileLogEnabled = false
    @AppStorage("AlienMAC.pauseOnUnfocus") private var pauseOnUnfocusEnabled = true
    /// 反向旋转：翻一下拖动与双指的方向，3D 视图每次手势都现读这个键，改完立即生效
    @AppStorage("AlienMAC.invertOrbit") private var invertOrbit = false

    /// 面板底部状态条：短内容页不再留一截空玻璃，同时把设备/效果/版本固定在手边
    private var panelStatusBar: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color.white.opacity(0.07))
                .frame(height: 1)
            HStack(spacing: 0) {
                RewardBadge {
                    withAnimation(.easeOut(duration: 0.16)) { showReward.toggle() }
                }
                Spacer(minLength: 5)
                statusLink("globe", "RockJesus", "RockJesus 博客 · rockjesus.cn", "https://rockjesus.cn", Color(red: 0.30, green: 0.85, blue: 1.0))
                Spacer(minLength: 5)
                statusLink("chevron.left.forwardslash.chevron.right", "GitHub", "源码仓库 · github.com/RockJesus", "https://github.com/RockJesus", Color(red: 0.72, green: 0.55, blue: 1.0))
                Spacer(minLength: 5)
                DeviceReportBadge {
                    withAnimation(.easeOut(duration: 0.16)) { showDeviceReport.toggle() }
                }
                Spacer(minLength: 5)
                Button {
                    openUpdateCenter()
                } label: {
                    HStack(spacing: 4) {
                        if case .checking = updater.state {
                            ProgressView().controlSize(.mini).scaleEffect(0.7)
                        }
                        Image(systemName: updateEntryIcon)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(updateEntryColor)
                        Text(updateEntryTitle)
                            .font(.system(size: 11.5 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(updateEntryColor)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .background(
                        Capsule().fill(updateEntryColor.opacity(updateEntryHighlighted ? 0.34 : 0.20))
                    )
                    .overlay(
                        Capsule().strokeBorder(updateEntryColor.opacity(updateEntryHighlighted ? 0.85 : 0.55), lineWidth: 1)
                    )
                    .shadow(color: updateEntryColor.opacity(updateEntryHighlighted ? 0.45 : 0.28), radius: updateEntryHighlighted ? 8 : 5)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(updateEntryHelp)
                Spacer(minLength: 8)
                Button {
                    panelCollapsed = true
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color.secondary.opacity(0.85))
                        .frame(width: 30, height: 30)
                        .background(Capsule().fill(Color.white.opacity(0.06)))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("折叠控制面板")
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
        }
    }

    /// 状态条上的常驻外链入口（作者博客 / GitHub），胶囊按钮，悬停变青
    private func statusLink(_ icon: String, _ label: String, _ help: String, _ url: String, _ tint: Color) -> some View {
        StatusIconChip(icon: icon, label: label, help: help, url: url, tint: tint)
    }

    private struct StatusIconChip: View {
        let icon: String
        let label: String
        let help: String
        let url: String
        let tint: Color
        @State private var hover = false

        var body: some View {
            Button {
                if let u = URL(string: url) { NSWorkspace.shared.open(u) }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                    Text(label)
                        .font(.system(size: 11 * AppTheme.fontScale, weight: .medium))
                }
                .foregroundColor(tint.opacity(hover ? 1 : 0.95))
                .padding(.horizontal, 6)
                .frame(height: 24)
                .background(Capsule().fill(tint.opacity(hover ? 0.34 : 0.20)))
                .overlay(
                    Capsule().strokeBorder(tint.opacity(hover ? 0.85 : 0.55), lineWidth: 1)
                )
                .shadow(color: tint.opacity(hover ? 0.45 : 0.28), radius: hover ? 8 : 5)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.14)) { hover = hovering }
            }
            .help(help)
        }
    }

    /// 状态条打赏按钮：胶囊外观，点击弹出微信 / 支付宝收款码浮层
    private struct RewardBadge: View {
        let action: () -> Void
        @State private var hover = false
        private let tint = Color(red: 0.98, green: 0.55, blue: 0.42)

        var body: some View {
            Button {
                action()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text("打赏")
                        .font(.system(size: 11 * AppTheme.fontScale, weight: .medium))
                }
                .foregroundColor(tint.opacity(hover ? 1 : 0.95))
                .padding(.horizontal, 6)
                .frame(height: 24)
                .background(Capsule().fill(tint.opacity(hover ? 0.34 : 0.20)))
                .overlay(Capsule().strokeBorder(tint.opacity(hover ? 0.85 : 0.55), lineWidth: 1))
                .shadow(color: tint.opacity(hover ? 0.45 : 0.28), radius: hover ? 8 : 5)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.14)) { hover = hovering }
            }
            .help("打赏支持作者")
        }
    }

    /// 进入 / 退出 3D 拆解：拆解默认开盖，退出时把顶盖还原成进入前的状态
    private func setExploded(_ on: Bool) {
        guard on != exploded else { return }
        if on {
            lidBeforeExplode = lidOpen
            lidOpen = true
        } else {
            lidOpen = lidBeforeExplode
        }
        exploded = on
    }

    /// 竖排一级入口的点击分发：点「灯效」时顺带切换拆解——
    /// 从别的页面点进来，直接进灯效页并炸开模型；已经在灯效页再点一下，就收／开拆解。
    /// 点「触摸板」时顺带把镜头飞到触控板特写，离开这一页再飞回整机机位。
    private func handleSidebarTap(_ item: SidebarPage) {
        if item == .touchpad {
            viewModel.selectTouchpadOnly()
            LaptopSceneNSView.shared?.focusTouchpad()
        } else if item == .keys {
            LaptopSceneNSView.shared?.focusKeyboard()
        } else if item == .peripherals {
            // 外设页看的是那只 AW558，镜头直接飞过去俯视特写
            LaptopSceneNSView.shared?.focusPeripheral()
        } else {
            LaptopSceneNSView.shared?.clearDetailFocus()
        }
        if item == .light {
            if page == .light {
                setExploded(!exploded)
            } else {
                page = .light
                setExploded(true)
            }
            return
        }
        page = item
    }

    /// 顶部横向一级入口：与模块 tab 同一套胶囊，选中青色
    private var sidebarNav: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassPillGroup {
                ForEach(SidebarPage.allCases.filter { $0 != .presets && $0 != .models && $0 != .touchpad && $0 != .keys && $0 != .sendspin }) { item in
                    GlassPill(title: item.title,
                              icon: item.icon,
                              kind: page == item ? .accent : .normal,
                              hint: item.title) {
                        handleSidebarTap(item)
                    }
                }
            }
            .padding(.leading, PanelMetrics.pagePadding)
            .padding(.vertical, 12)
        }
    }

    /// 右侧内容：灯效页保留原模块 tab；其它一级入口把原弹窗内容内联
    @ViewBuilder
    private var sidebarContent: some View {
        if page == .light {
            // 灯效页：滚动区下面单独留一条提示位。拆解视图没了左下角图例，
            // 操作提示放这儿既不进滚动、也不会盖住左侧 3D 画面。
            VStack(spacing: 0) {
                moduleTabs
                    .padding(.horizontal, PanelMetrics.pagePadding)
                    .padding(.top, 12)
                    .padding(.bottom, 2)
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        switch module {
                        case .fx:
                            panelContent
                                .padding(.horizontal, PanelMetrics.pagePadding)
                                .padding(.top, 4)
                        case .touchpad:
                            touchpadPane
                                .padding(.horizontal, PanelMetrics.pagePadding)
                                .padding(.top, 4)
                                .padding(.bottom, PanelMetrics.bottomInset)
                        case .keys:
                            keyMapSheet
                        case .presets:
                            presetsPane(inline: true)
                        case .thermal:
                            ThermalPanel(inline: true)
                                .padding(.horizontal, PanelMetrics.pagePadding)
                                .padding(.top, 4)
                                .padding(.bottom, PanelMetrics.bottomInset)
                        }
                    }
                }
                if module == .fx && exploded {
                    Text("拖动 / 双指滑动旋转 · 滚轮缩放")
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(.white.opacity(0.34))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, PanelMetrics.pagePadding)
                        .padding(.top, 6)
                        .padding(.bottom, 4)
                        .allowsHitTesting(false)
                }
            }
            .task {
                try? await Task.sleep(nanoseconds: 350_000_000)
                applyLightingScope(module)
            }
            .onChange(of: module) { item in applyLightingScope(item) }
        } else {
            Group {
                switch page {
                case .keys:
                    keyMapSheet
                case .presets:
                    presetsPane(inline: false)
                case .models:
                    AWCCModelLibraryView()
                case .peripherals:
                    PeripheralPanel(startPage: .console)
                case .vision:
                    VStack(spacing: 0) {
                        visionTabs
                            .padding(.horizontal, PanelMetrics.pagePadding)
                            .padding(.top, 12)
                            .padding(.bottom, 2)
                        ScrollView(.vertical, showsIndicators: false) {
                            switch visionTab {
                            case .camera:
                                VisionPanel(inline: true)
                            case .speaker:
                                SendspinPanel(inline: true)
                            }
                        }
                    }
                case .lan:
                    LanPanel().environmentObject(viewModel)
                case .sendspin:
                    SendspinPanel()
                case .settings:
                    settingsSheet
                case .debug:
                    VStack(spacing: 0) {
                        HStack {
                            PillSegmented(options: [(0, "兼容"), (1, "机型"), (2, "外设库"), (3, "外设调试"), (4, "主机日志")],
                                          selection: $debugSection)
                            .frame(width: 470)
                            Spacer()
                        }
                        .padding(.horizontal, 18)
                        .padding(.top, 10)
                        .padding(.bottom, 8)
                        Divider().opacity(0.35)
                        switch debugSection {
                        case 0:
                            CompatPanel()
                        case 1:
                            AWCCModelLibraryView(inline: true)
                        case 2:
                            PeripheralCatalogPanel(inline: true)
                        case 3:
                            PeripheralPanel(startPage: .debug)
                        default:
                            debugSheet
                        }
                    }
                case .hackintosh:
                    HackintoshPanel()
                default:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    /// 视听页二级 tab：摄像头 / 扬声器
    private var visionTabs: some View {
        HStack(spacing: 8) {
            GlassPillGroup {
                ForEach(VisionTab.allCases) { item in
                    GlassPill(title: item.shortTitle,
                              icon: item.icon,
                              kind: visionTab == item ? .accent : .normal,
                              hint: "\(item.shortTitle) · \(item.subtitle)") {
                        withAnimation(.easeOut(duration: 0.15)) { visionTab = item }
                    }
                }
            }
            Spacer(minLength: 0)
            Text(visionTab.subtitle)
                .font(.system(size: 10.5 * AppTheme.fontScale))
                .foregroundColor(Color.secondary.opacity(0.55))
        }
    }

    /// 顶部四模块切换：与顶栏/底栏同一套胶囊，不再自造圆角块
    private var moduleTabs: some View {
        HStack(spacing: 8) {
            GlassPillGroup {
                ForEach(AlienModule.allCases) { item in
                    GlassPill(title: item.shortTitle,
                              icon: item.icon,
                              kind: module == item ? .accent : .normal,
                              hint: "\(item.shortTitle) · \(item.subtitle)") {
                        withAnimation(.easeOut(duration: 0.15)) { module = item }
                    }
                }
            }
            Spacer(minLength: 0)
            Text(module.subtitle)
                .font(.system(size: 10.5 * AppTheme.fontScale))
                .foregroundColor(Color.secondary.opacity(0.55))
        }
    }

    private var panelContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelPageHeader(title: "灯效编辑", subtitle: "调色即时生效") {
                Text(selectionText)
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
            }

            sectionCard("灯区选择", "选中后只作用于选中的灯区，全不选＝全部灯区") {
                zoneChipGrid
            }

            if !viewModel.controller.hardwareControllable, let info = viewModel.controller.deviceInfo {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13 * AppTheme.fontScale))
                        .foregroundColor(.orange)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("已识别 \(info.model.name)")
                            .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
                        Text("\(info.proto.rawValue) 协议与当前驱动不同，界面可预览，灯光暂不会下发。")
                            .font(.system(size: 12 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange.opacity(0.10)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.orange.opacity(0.35), lineWidth: 1))
            }

            sectionCard("颜色与效果", "主颜色 + 8 种效果，改完即时下发") {
                VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ColorPicker("", selection: $viewModel.currentColor, supportsOpacity: false)
                    .labelsHidden()
                    .scaleEffect(0.85)
                VStack(alignment: .leading, spacing: 2) {
                    Text("主颜色").font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                    Text(hexString(from: viewModel.currentColor))
                        .font(.system(size: 14 * AppTheme.fontScale, design: .monospaced))
                }
                Spacer()
            }

            // 效果
            VStack(alignment: .leading, spacing: 6) {
                Text("效果").font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                    ForEach(LightEffect.allCases) { effect in
                        Button {
                            viewModel.currentEffect = effect
                        } label: {
                            Text(effect.rawValue)
                                .font(.system(size: 13 * AppTheme.fontScale))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(viewModel.currentEffect == effect
                                              ? Color(red: 0.0, green: 0.82, blue: 1).opacity(0.22)
                                              : Color.white.opacity(0.05))
                                )
                                .overlay(
                                    Capsule(style: .continuous)
                                        .stroke(viewModel.currentEffect == effect
                                                ? Color(red: 0.0, green: 0.82, blue: 1).opacity(0.75)
                                                : Color.white.opacity(0.08), lineWidth: 1)
                                )
                                .foregroundColor(viewModel.currentEffect == effect ? .primary : .secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

                }
            }

            // AWCC 6 官方预设：22 种动画名 + 12 色官方色板
            if !awcc6.animations.isEmpty {
                sectionCard("AWCC 6 官方预设", "官方色板 12 色 · 22 条动画，选中动画立即套用") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Spacer()
                        Text(verbatim: "\(awcc6.runnableCount) 可套用 / \(awcc6.animations.count) 条")
                            .font(.system(size: 11 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.secondary)
                    }

                    HStack(spacing: 6) {
                        ForEach(awcc6.palette, id: \.self) { hex in
                            Button {
                                if let c = HexColor.color(hex) {
                                    viewModel.currentColor = c
                                }
                            } label: {
                                Circle()
                                    .fill(HexColor.color(hex) ?? .clear)
                                    .frame(width: 16, height: 16)
                                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .help(hex)
                        }
                        Text("官方色板")
                            .font(.system(size: 11 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                            .padding(.leading, 4)
                        Spacer()
                    }

                    Picker("官方动画", selection: $awcc6Animation) {
                        Text("不套用").tag("不套用")
                        ForEach(awcc6.animations) { a in
                            Text(verbatim: "\(a.Description) · \(a.ModelCount) 款").tag(a.Description)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .controlSize(.small)
                    .onChange(of: awcc6Animation) { name in
                        guard let a = awcc6.animations.first(where: { $0.Description == name }) else { return }
                        guard a.isRunnable else { return }
                        viewModel.applyAWCC6(a)
                    }

                    if let a = awcc6.animations.first(where: { $0.Description == awcc6Animation }) {
                        Text(verbatim: "\(a.Description) · ID \(a.idList)：\(a.note)，AWCC 6 中 \(a.ModelCount) 款机型支持")
                            .font(.system(size: 11 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    // 电源状态联动：AC 充满 / 充电中 / 电池工作中 / 低电量 → 官方状态动画
                    HStack(spacing: 8) {
                        Toggle(isOn: $viewModel.awcc6PowerLink) {
                            Text("电源状态联动")
                                .font(.system(size: 11.5 * AppTheme.fontScale))
                                .foregroundColor(.secondary)
                        }
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        Text(viewModel.awcc6PowerLink ? "开" : "关")
                            .font(.system(size: 10.5 * AppTheme.fontScale))
                            .foregroundColor(viewModel.awcc6PowerLink ? .green : .secondary)
                        Button("立即套用") { power.reapply() }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5 * AppTheme.fontScale))
                            .foregroundColor(.cyan)
                            .disabled(!viewModel.awcc6PowerLink)
                        Spacer(minLength: 0)
                    }
                    if viewModel.awcc6PowerLink {
                        Text(verbatim: power.statusText)
                            .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: "电源状态动画只驱动电源键灯区：充满常亮绿、充电呼吸橙、休眠慢呼吸、电池蓝、低电量脉冲红；休眠两态在合盖/系统睡眠前套用。")
                            .font(.system(size: 10 * AppTheme.fontScale))
                            .foregroundColor(.secondary.opacity(0.8))
                            .fixedSize(horizontal: false, vertical: true)

                        DisclosureGroup(isExpanded: $powerMapExpanded) {
                            VStack(spacing: 5) {
                                ForEach(AWCC6PowerState.allCases, id: \.rawValue) { st in
                                    powerMapRow(st)
                                }
                                HStack(spacing: 6) {
                                    Text(verbatim: "映射只换效果与节奏，颜色仍按电源状态语义。")
                                        .font(.system(size: 9.5 * AppTheme.fontScale))
                                        .foregroundColor(.secondary.opacity(0.8))
                                    Spacer(minLength: 0)
                                    Button("全部恢复官方") { power.resetOverrides() }
                                        .buttonStyle(.plain)
                                        .font(.system(size: 10 * AppTheme.fontScale))
                                        .foregroundColor(.cyan)
                                }
                            }
                            .padding(.top, 4)
                        } label: {
                            HStack(spacing: 6) {
                                Text("电源状态映射")
                                    .font(.system(size: 11 * AppTheme.fontScale))
                                Text(verbatim: power.overrides.isEmpty ? "全部跟随官方" : "\(power.overrides.count) 项自定义")
                                    .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                                    .foregroundColor(power.overrides.isEmpty ? .secondary : .purple)
                            }
                        }
                    }
                }
            }

            }

            if viewModel.currentEffect.needsSecondaryColor || viewModel.isSoftwareEffect {
            sectionCard("次颜色与节奏", "需要两种颜色的效果才显示次色；软效果用速度控制") {
                VStack(alignment: .leading, spacing: 12) {
            if viewModel.currentEffect.needsSecondaryColor {
                HStack(spacing: 10) {
                    ColorPicker("", selection: $viewModel.secondaryColor, supportsOpacity: false)
                        .labelsHidden()
                        .scaleEffect(0.85)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("次颜色").font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                        Text(hexString(from: viewModel.secondaryColor))
                            .font(.system(size: 14 * AppTheme.fontScale, design: .monospaced))
                    }
                    Spacer()
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("速度").font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                        Spacer()
                        Text("\(Int(viewModel.tempo)) ms").font(.system(size: 12 * AppTheme.fontScale, design: .monospaced)).foregroundColor(.secondary)
                    }
                    Slider(value: $viewModel.tempo, in: 500...8000, step: 250)
                }
            }

            if viewModel.isSoftwareEffect {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(viewModel.currentEffect == .spectrum ? "循环周期" : "扫过速度")
                            .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                        Spacer()
                        Text("\(Int(viewModel.tempo)) ms").font(.system(size: 12 * AppTheme.fontScale, design: .monospaced)).foregroundColor(.secondary)
                    }
                    Slider(value: $viewModel.tempo, in: 500...8000, step: 250)
                    Text(viewModel.currentEffect == .spectrum
                         ? "彩虹按灯区顺序绕一圈，14 个灯区同屏不同色。"
                         : (viewModel.currentEffect == .wave ? "亮带沿灯区顺序推过去，速度即一趟的时间。" : "一个灯区点亮后逐格移动，其余压暗。"))
                        .font(.system(size: 12 * AppTheme.fontScale)).foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

                }
            }
            }

            sectionCard("亮度", "全局亮度，0–100%") {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("亮度").font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                    Spacer()
                    Text("\(Int(viewModel.brightness))%").font(.system(size: 12 * AppTheme.fontScale, design: .monospaced)).foregroundColor(.secondary)
                }
                Slider(value: $viewModel.brightness, in: 0...100)
            }

            }

            if viewModel.selectedZones.contains(.touchpad) {
                Text("触摸板整面背光与边光的开关、强度在「触摸板」tab 里调。")
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
            }

            sectionCard("应用与撤销", "改完即时生效；撤销 / 重做 / 存为预设都在这里") {
            // 操作
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(Color(red: 0, green: 0.82, blue: 1))
                    Text(viewModel.selectedKeys.isEmpty
                         ? (viewModel.selectedZones.isEmpty ? "调色即时生效 · 未选灯区时作用于全部" : "调色即时生效，无需再点应用")
                         : "单键上色 · 硬件按所在分区显示")
                        .font(.system(size: 12.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                }

                if !viewModel.selectedKeys.isEmpty {
                    Button {
                        viewModel.clearKeyCustom()
                    } label: {
                        Label("清除单键配色", systemImage: "arrow.uturn.backward")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AlienPillButtonStyle())
                }

                HStack(spacing: 8) {
                    Button {
                        viewModel.applyToAll()
                    } label: {
                        Label("应用", systemImage: "checkmark.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AlienPillButtonStyle(prominent: true))
                    .help("把当前配色/效果应用到全部灯区并写入设置")

                    Button {
                        viewModel.cancelEdits()
                    } label: {
                        Text("取消").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AlienPillButtonStyle())
                    .disabled(!viewModel.hasUnappliedEdits)
                    .help("放弃本轮未应用的改动，退回上次应用的状态")
                }

                HStack(spacing: 8) {
                    Button {
                        viewModel.undo()
                    } label: {
                        Label("撤销", systemImage: "arrow.uturn.backward")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AlienPillButtonStyle())
                    .disabled(!viewModel.canUndo)
                    .help("⌘Z 撤销上一步灯光改动")

                    Button {
                        viewModel.redo()
                    } label: {
                        Label("重做", systemImage: "arrow.uturn.forward")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AlienPillButtonStyle())
                    .disabled(!viewModel.canRedo)
                    .help("⇧⌘Z 重做下一步")

                    Button {
                        viewModel.toggleLights()
                    } label: {
                        Text(viewModel.isLightsOff ? "开灯" : "关灯").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AlienPillButtonStyle())
                }

                zoneActionSection

                Button {
                    newPresetName = suggestedPresetName
                    page = .presets
                    showPresets = true
                    inlinePresetNaming = true
                } label: {
                    Label("存为预设", systemImage: "star")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(AlienPillButtonStyle())

                VStack(alignment: .leading, spacing: 8) {
                    Text("快捷主题")
                        .font(.system(size: 12.5 * AppTheme.fontScale, weight: .medium))
                        .foregroundColor(.secondary)
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8),
                                        GridItem(.flexible(), spacing: 8)], spacing: 8) {
                        quickPresetChip(.alienBlue)
                        quickPresetChip(.cyberRed)
                        quickPresetChip(.matrixGreen)
                        quickPresetChip(.aurora)
                    }
                }
                .padding(.top, 2)

            }
            }
        }
    }

    /// 每区动作：AWCC 高级模式里“每区一行动作”的等价面板
    @ViewBuilder
    private var zoneActionSection: some View {
        if !viewModel.zoneActions.isEmpty || !viewModel.selectedZones.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("每区动作")
                        .font(.system(size: 12.5 * AppTheme.fontScale, weight: .medium))
                        .foregroundColor(.secondary)
                    Spacer(minLength: 0)
                    if !viewModel.zoneActions.isEmpty {
                        Button("清空") { viewModel.clearAllActions() }
                            .buttonStyle(.plain)
                            .font(.system(size: 11.5 * AppTheme.fontScale))
                            .foregroundColor(Color.secondary.opacity(0.7))
                    }
                    Button {
                        viewModel.assignActionToSelected()
                    } label: {
                        Label("指派", systemImage: "plus.circle")
                            .font(.system(size: 11.5 * AppTheme.fontScale))
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.cyan)
                    .pillSurface(.cyan)
                    .disabled(viewModel.selectedZones.isEmpty)
                    .help("用当前配色/效果给选中灯区建立独立动作")
                }

                if viewModel.zoneActions.isEmpty {
                    Text(viewModel.selectedZones.isEmpty
                         ? "选中灯区后可单独指派效果，让它不再跟随全局"
                         : "点「指派」让 \(viewModel.selectedZones.count) 个选中灯区各跑自己的效果")
                        .font(.system(size: 11.5 * AppTheme.fontScale))
                        .foregroundColor(Color.secondary.opacity(0.55))
                        .lineLimit(2)
                } else {
                    ForEach(viewModel.zoneActionList) { action in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(action.primary.swiftUIColor)
                                .frame(width: 8, height: 8)
                            Text(action.zone.displayName)
                                .font(.system(size: 12 * AppTheme.fontScale))
                                .lineLimit(1)
                            Text(action.summary)
                                .font(.system(size: 11 * AppTheme.fontScale))
                                .foregroundColor(Color.secondary.opacity(0.7))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Button {
                                viewModel.toggleActionLoop(for: action.zone)
                            } label: {
                                Image(systemName: action.loop ? "repeat" : "repeat.1")
                                    .font(.system(size: 11 * AppTheme.fontScale))
                                    .foregroundColor(action.loop ? .cyan : Color.secondary.opacity(0.6))
                            }
                            .buttonStyle(.plain)
                            .help(action.loop ? "循环执行" : "只执行一次后回到全局")
                            Button {
                                viewModel.removeAction(for: action.zone)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10 * AppTheme.fontScale))
                                    .foregroundColor(Color.secondary.opacity(0.6))
                            }
                            .buttonStyle(.plain)
                            .help("删除该动作，回到跟随全局")
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    /// 右侧面板的快捷主题小胶囊
    private func quickPresetChip(_ preset: LightingPreset) -> some View {
        Button {
            viewModel.applyPreset(preset)
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(LinearGradient(colors: [preset.primaryColor.opacity(0.95),
                                                  preset.primaryColor.opacity(0.45)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 9, height: 9)
                    .overlay(Circle().stroke(Color.white.opacity(0.25), lineWidth: 0.6))
                Text(preset.rawValue)
                    .font(.system(size: 11.5 * AppTheme.fontScale, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(preset.primaryColor.opacity(0.28), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
        .help("应用「\(preset.rawValue)」主题")
    }

    /// 跳转外部网页的按钮：玻璃底 + 青紫渐变描边
    private func linkButton(_ title: String, icon: String, url: String) -> some View {
        Button {
            if let target = URL(string: url) { NSWorkspace.shared.open(target) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 12.5 * AppTheme.fontScale, weight: .medium))
                Text(title).font(.system(size: 15 * AppTheme.fontScale, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule().stroke(
                    LinearGradient(colors: [Color(red: 0.15, green: 0.85, blue: 1).opacity(0.45),
                                            Color(red: 0.65, green: 0.35, blue: 1).opacity(0.45)],
                                   startPoint: .leading, endPoint: .trailing),
                    lineWidth: 1)
            )
            .shadow(color: Color(red: 0.15, green: 0.85, blue: 1).opacity(0.15), radius: 6)
        }
        .buttonStyle(.plain)
        .help(url)
    }

    // MARK: - 触摸板页（只放细调，颜色与效果走 AlienFX）

    private var touchpadPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelPageHeader(title: "触摸板", subtitle: "颜色与效果在 AlienFX 里调") {
                Text(verbatim: "区域 7 · 触摸板")
                    .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            sectionCard("触摸板细调", "整面背光与边光各自开关、各自亮度") {
                touchpadDetail
            }
        }
    }

    // MARK: - 触摸板细调

    private var touchpadDetail: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Spacer()
                PanelPillButton(title: "恢复默认", icon: "arrow.counterclockwise") { viewModel.resetTouchpad() }
            }

            touchpadRow(title: "整面背光",
                        color: $viewModel.touchpad.padColor,
                        follows: $viewModel.touchpad.padFollowsZone,
                        value: $viewModel.touchpad.padBrightness,
                        valueLabel: "整面亮度")

            Divider().opacity(0.25)

            touchpadRow(title: "边光",
                        color: $viewModel.touchpad.edgeColor,
                        follows: $viewModel.touchpad.edgeFollowsZone,
                        value: $viewModel.touchpad.edgeBrightness,
                        valueLabel: "边光强度",
                        showEdgeToggle: true)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color(red: 0, green: 0.82, blue: 1).opacity(0.22), lineWidth: 1)
        )
    }

    private func touchpadRow(title: String,
                             color: Binding<Color>,
                             follows: Binding<Bool>,
                             value: Binding<Double>,
                             valueLabel: String,
                             showEdgeToggle: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 8) {
            ColorPicker("", selection: color, supportsOpacity: false)
                .labelsHidden()
                .scaleEffect(0.8)
                .disabled(follows.wrappedValue)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Toggle("\(title)跟随灯区色", isOn: follows)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12.5 * AppTheme.fontScale))
                    if showEdgeToggle {
                        Toggle("显示", isOn: $viewModel.touchpad.edgeEnabled)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 12.5 * AppTheme.fontScale))
                    }
                }
                HStack {
                    Text(valueLabel).font(.system(size: 12 * AppTheme.fontScale)).foregroundColor(.secondary)
                    Spacer()
                    Text("\(Int(value.wrappedValue))%")
                        .font(.system(size: 12 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Slider(value: value, in: 0...100, step: 1)
            }
        }
    }

    // MARK: - 灯区选择（收进右侧「灯效编辑」面板）

    private var zoneChipGrid: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Spacer(minLength: 8)
                PanelPillButton(title: "全选") { viewModel.selectedZones = Set(LightZone.orderedHardware) }
                PanelPillButton(title: "清空") {
                    viewModel.selectedZones.removeAll()
                    viewModel.selectedKeys.removeAll()
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 7, alignment: .leading)],
                      alignment: .leading, spacing: 7) {
                ForEach(LightZone.orderedHardware) { zone in
                    ZonePill(zone: zone,
                             selected: viewModel.selectedZones.contains(zone),
                             hovered: viewModel.hoveredZone == zone,
                             color: viewModel.zoneColors[zone] ?? .black)
                    .onTapGesture { viewModel.toggleZone(zone) }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(zone.displayName)
                    .accessibilityValue(viewModel.selectedZones.contains(zone) ? "已选择" : "未选择")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAddTraits(viewModel.selectedZones.contains(zone) ? .isSelected : [])
                    .accessibilityAction { viewModel.toggleZone(zone) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(statusLine + " · 拖动或双指滑动旋转 · 滚轮缩放 · 点按键上色 · 点屏幕开官网")
    }

    /// 底部只剩运行态提示（手势 / 语音），灯区条已搬进右侧面板
    @ViewBuilder
    private var bottomBar: some View {
        if gesture.status.isRunning || voice.status.isRunning {
            HStack(spacing: 8) {
                if gesture.status.isRunning {
                    HStack(spacing: 5) {
                        Image(systemName: "hand.raised.fill").font(.system(size: 12 * AppTheme.fontScale))
                        Text(gesture.handPresent ? "手势 · 已识别" : "手势开启")
                            .font(.system(size: 12 * AppTheme.fontScale))
                    }
                    .foregroundColor(gesture.handPresent ? .cyan : .secondary)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color.white.opacity(0.06), in: Capsule())
                    .fixedSize()
                }
                if voice.status.isRunning {
                    HStack(spacing: 5) {
                        Image(systemName: "mic.fill").font(.system(size: 12 * AppTheme.fontScale))
                        Text(voice.lastText.isEmpty ? "语音 · 正在听" : "语音 · 已听到")
                            .font(.system(size: 12 * AppTheme.fontScale))
                    }
                    .foregroundColor(.cyan)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color.white.opacity(0.06), in: Capsule())
                    .fixedSize()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var statusLine: String {
        if let key = viewModel.hoveredKey { return KeyboardCatalog.displayName(for: key) }
        if let zone = viewModel.hoveredZone { return zone.displayName }
        if !viewModel.selectedKeys.isEmpty { return "已选 \(viewModel.selectedKeys.count) 个按键" }
        if viewModel.selectedZones.isEmpty { return "点灯区或单个按键进行多选" }
        return "已选 \(viewModel.selectedZones.count) 个灯区"
    }

    private var selectionText: String {
        if !viewModel.selectedKeys.isEmpty {
            return viewModel.selectedKeys.count == 1
                ? KeyboardCatalog.displayName(for: viewModel.selectedKeys.first ?? "")
                : "\(viewModel.selectedKeys.count) 个按键"
        }
        let count = viewModel.selectedZones.count
        if count == 0 { return "未选择" }
        if count == 1 { return viewModel.selectedZones.first?.numberedName ?? "1 个" }
        return "\(count) 个灯区"
    }

    // MARK: - 键盘按键映射

    private var keyMapSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelPageHeader(title: "按键", subtitle: "点键选中后用主颜色上色") {
                Text(viewModel.selectedKeys.isEmpty ? "未选按键" : "已选 \(viewModel.selectedKeys.count) 个按键")
                    .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.secondary)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    sectionCard("键位", "17 R4 硬件只有 4 区背光，下发时取该区出现最多的颜色") {
                    VStack(alignment: .leading, spacing: 18) {
                    keyRowGroup(title: "主键区")
                    HStack(alignment: .top, spacing: 26) {
                        VStack(alignment: .leading, spacing: 8) {
                            groupTitle("数字键盘")
                            VStack(spacing: 4) {
                                ForEach(0..<5, id: \.self) { row in
                                    HStack(spacing: 4) {
                                        ForEach(0..<4, id: \.self) { col in
                                            keyChip("num-r\(row)c\(col)")
                                        }
                                    }
                                }
                            }
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            groupTitle("导航键")
                            VStack(spacing: 4) {
                                ForEach(0..<3, id: \.self) { index in
                                    keyChip("nav-\(index)")
                                }
                            }
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            groupTitle("宏键")
                            VStack(spacing: 4) {
                                ForEach(0..<5, id: \.self) { index in
                                    keyChip("macro-\(index)", width: 26, height: 20)
                                }
                            }
                        }
                        Spacer()
                    }

                    keymapZoneLegend
                    }
                    }

                    sectionCard("宏键槽位（TactX）", "定义 Δ1–Δ5 与顶部宏键做什么，改完即时保存") {
                    TactXPanel()
                        .environmentObject(viewModel)
                    }
                }
                .padding(.vertical, 4)
                .panelScrollGutter()
            }

            HStack(spacing: 8) {
                PanelPillButton(title: "用主颜色填充", icon: "paintbrush.fill", kind: .primary) {
                    viewModel.liveApply()
                }
                PanelPillButton(title: "清除单键配色", icon: "arrow.uturn.backward") {
                    viewModel.clearKeyCustom()
                }
                Spacer()
                PanelPillButton(title: "全不选") { viewModel.selectedKeys.removeAll() }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func groupTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
            .foregroundColor(.secondary)
    }

    private func keyRowGroup(title: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            groupTitle(title)
            VStack(spacing: 4) {
                ForEach(0..<5, id: \.self) { row in
                    HStack(spacing: 4) {
                        ForEach(0..<14, id: \.self) { col in
                            if row == 4 && col >= 4 && col <= 6 {
                                Spacer().frame(width: 32, height: 24)
                            } else {
                                keyChip("main-r\(row)c\(col)")
                            }
                        }
                    }
                }
            }
        }
    }

    /// 按键弹窗底部的硬件分区说明（4 区背光的实际落点）
    private var keymapZoneLegend: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("硬件背光分区")
                .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
            HStack(spacing: 10) {
                ForEach([LightZone.keyboardLeft, .keyboardMidLeft, .keyboardMidRight, .keyboardRight]) { zone in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(viewModel.zoneColors[zone] ?? .black)
                            .frame(width: 8, height: 8)
                            .overlay(Circle().stroke(Color.white.opacity(0.25), lineWidth: 0.6))
                        Text(zone.displayName)
                            .font(.system(size: 11.5 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.05), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.09), lineWidth: 0.8))
                }
            }
        }
        .padding(.top, 4)
    }

    /// 菜单栏可选指标（id 与 MenuBarController 对齐）
    static let menuIndicatorOptions: [(id: String, label: String)] = [
        ("cpu", "CPU"),
        ("net", "网速"),
        ("temp", "温度"),
        ("memory", "内存"),
        ("battery", "电池")
    ]

    /// AWCC 风格预设色板
    static let awccPalette: [(name: String, color: Color)] = [
        ("白", Color(white: 1.0)),
        ("冰蓝", Color(red: 0.42, green: 0.86, blue: 1.0)),
        ("青", Color(red: 0.0, green: 0.82, blue: 1.0)),
        ("蓝", Color(red: 0.0, green: 0.45, blue: 1.0)),
        ("靛蓝", Color(red: 0.28, green: 0.2, blue: 0.95)),
        ("紫", Color(red: 0.55, green: 0.0, blue: 1.0)),
        ("品红", Color(red: 1.0, green: 0.0, blue: 0.72)),
        ("粉", Color(red: 1.0, green: 0.36, blue: 0.62)),
        ("红", Color(red: 1.0, green: 0.11, blue: 0.13)),
        ("橙", Color(red: 1.0, green: 0.42, blue: 0.0)),
        ("琥珀", Color(red: 1.0, green: 0.66, blue: 0.0)),
        ("黄", Color(red: 1.0, green: 0.9, blue: 0.0)),
        ("青柠", Color(red: 0.55, green: 1.0, blue: 0.0)),
        ("绿", Color(red: 0.1, green: 1.0, blue: 0.25)),
        ("青绿", Color(red: 0.0, green: 1.0, blue: 0.6)),
        ("暖白", Color(red: 1.0, green: 0.88, blue: 0.72))
    ]

    private func keyChip(_ id: String, width: CGFloat = 32, height: CGFloat = 24) -> some View {
        let selected = viewModel.selectedKeys.contains(id)
        let color = viewModel.keyDisplayColor(id)
        return Button {
            viewModel.toggleKey(id)
        } label: {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(LinearGradient(colors: [color.opacity(0.95), color.opacity(0.62)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: width, height: height)
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(selected ? Color.cyan : Color.white.opacity(0.10),
                                lineWidth: selected ? 1.8 : 0.8)
                )
                .overlay(alignment: .top) {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.white.opacity(0.22))
                        .frame(height: 1.5)
                        .padding(.horizontal, 4)
                        .padding(.top, 1)
                }
                .shadow(color: selected ? color.opacity(0.75) : .black.opacity(0.28),
                        radius: selected ? 6 : 2, y: selected ? 0 : 1)
        }
        .buttonStyle(.plain)
        .help(KeyboardCatalog.displayName(for: id))
        .accessibilityLabel(KeyboardCatalog.displayName(for: id))
    }

    // MARK: - 预设弹窗

    /// 预设面板：既能作为左侧一级页（inline=false，带关闭），也能作为灯效页的二级 tab 内嵌
    private func presetsPane(inline: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            PanelPageHeader(title: "预设", subtitle: "内置主题 · AWCC 官方主题 · 我的预设") {
                if !inline {
                    PanelPillButton(title: "关闭", icon: "xmark") { page = .light; showPresets = false }
                } else {
                    Text("\(LightingPreset.allCases.count) 套内置 · \(viewModel.awccThemes.count) 套官方")
                        .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    sectionCard("预设主题", "点卡片立即套到当前灯区") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                        ForEach(LightingPreset.allCases) { preset in
                            PresetCard(preset: preset) { viewModel.applyPreset(preset) }
                        }
                    }
                    }

                    sectionCard("AWCC 自带主题", "\(viewModel.awccThemes.count) 套官方预置 · 来自机型资源") {

                    if viewModel.awccThemes.isEmpty {
                        Text("没读到 awcc-catalog.json，机型资源没有打进包里。")
                            .font(.system(size: 14 * AppTheme.fontScale)).foregroundColor(.secondary)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                            ForEach(viewModel.awccThemes) { theme in
                                AWCCThemeTile(theme: theme) {
                                    _ = viewModel.applyAWCCBuiltInTheme(theme)
                                }
                            }
                        }
                    }
                    }

                    sectionCard("我的预设", "自定义配色；可导出/导入 JSON，或直接读 AWCC 的 .ath") {
                    HStack {
                        Spacer()
                        Button {
                            exportPresetFile()
                        } label: {
                            Label("导出预设", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(AlienPillButtonStyle())
                        .help("把“我的预设”导出成 JSON，可分享或备份")
                        Button {
                            importPresetFile()
                        } label: {
                            Label("导入预设", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(AlienPillButtonStyle())
                        .help("从 JSON 恢复预设，同名预设会自动加后缀，不覆盖")
                        Button {
                            importATHThemeFile()
                        } label: {
                            Label("导入 .ath", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(AlienPillButtonStyle())
                        .help("读取 AWCC 保存的主题文件，把每区配色搬过来")
                        Button {
                            newPresetName = suggestedPresetName
                            inlinePresetNaming = true
                        } label: {
                            Label("保存当前", systemImage: "plus.circle")
                        }
                        .buttonStyle(AlienPillButtonStyle())
                    }

                    if inlinePresetNaming {
                        HStack(spacing: 8) {
                            Text("范围：\(selectedZoneDescription)")
                                .font(.system(size: 13 * AppTheme.fontScale))
                                .foregroundColor(.secondary)
                            TextField("预设名称", text: $newPresetName)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { commitInlinePreset() }
                            Button("取消") { inlinePresetNaming = false }
                            Button("保存") { commitInlinePreset() }
                                .buttonStyle(AlienPillButtonStyle(prominent: true))
                                .disabled(newPresetName.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                        .padding(.vertical, 4)
                    }

                    if viewModel.customPresets.isEmpty {
                        Text("还没有自定义预设。调好颜色和效果后点“保存当前”。")
                            .font(.system(size: 14 * AppTheme.fontScale)).foregroundColor(.secondary)
                            .padding(.vertical, 12)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12)], spacing: 12) {
                            ForEach(viewModel.customPresets) { preset in
                                CustomPresetCard(preset: preset)
                                    .onTapGesture { viewModel.applyCustomPreset(preset) }
                                    .contextMenu {
                                        Button("应用") { viewModel.applyCustomPreset(preset) }
                                        Button("删除", role: .destructive) { viewModel.deleteCustomPreset(preset) }
                                    }
                            }
                        }
                    }
                    }
                }
                .panelScrollGutter()
            }

            if showImportResult && !importResult.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle")
                        .foregroundColor(.green)
                    Text(importResult)
                        .font(.system(size: 12.5 * AppTheme.fontScale))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("知道了") { showImportResult = false }
                        .buttonStyle(.plain)
                        .foregroundColor(.secondary)
                        .pillSurface(.secondary)
                }
                .padding(10)
                .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(inline ? 18 : 22)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// 导出“我的预设”为 JSON
    private func exportPresetFile() {
        guard !viewModel.customPresets.isEmpty else {
            importResult = "还没有自定义预设，先保存一个再导出"
            showImportResult = true
            return
        }
        let panel = NSSavePanel()
        panel.title = "导出预设"
        panel.prompt = "导出"
        panel.nameFieldStringValue = "AlienMAC-Presets.json"
        if let type = UTType(filenameExtension: "json") {
            panel.allowedContentTypes = [type]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importResult = viewModel.exportPresets(to: url)
        showImportResult = true
    }

    /// 从 JSON 导入预设
    private func importPresetFile() {
        let panel = NSOpenPanel()
        panel.title = "导入预设"
        panel.prompt = "导入"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if let type = UTType(filenameExtension: "json") {
            panel.allowedContentTypes = [type]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importResult = viewModel.importPresets(from: url)
        showImportResult = true
    }

    /// 选一个 .ath 文件并导入
    private func importATHThemeFile() {
        let panel = NSOpenPanel()
        panel.title = "选择 AWCC 主题"
        panel.prompt = "导入"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if let type = UTType(filenameExtension: "ath") {
            panel.allowedContentTypes = [type]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importResult = viewModel.importATHTheme(url: url)
        showImportResult = true
    }

    // MARK: - 更新

    private var updateButtonTitle: String {
        if updater.state == .checking { return "检查中…" }
        return "检查更新"
    }

    @ViewBuilder
    private func updateInfoRow(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon).font(.system(size: 11 * AppTheme.fontScale)).foregroundColor(.cyan.opacity(0.8))
            Text(text)
                .font(.system(size: 12.5 * AppTheme.fontScale))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var updateStatusLine: some View {
        switch updater.state {
        case .idle:
            Text("尚未检查").font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在向 GitHub 查询最新版本…").font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
            }
        case .upToDate(let latest):
            Label("已是最新版本（GitHub 最新 v\(latest)）", systemImage: "checkmark.circle.fill")
                .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(Color(red: 0.3, green: 0.9, blue: 0.55))
        case .available(let v, _, _, _):
            Label("发现新版本 v\(v)", systemImage: "arrow.down.circle.fill")
                .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.cyan)
        case .failed(let msg):
            Label("检查失败：\(msg)", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.orange)
        }
    }

    @ViewBuilder
    private func noteLine(_ raw: String) -> some View {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty {
            EmptyView()
        } else if line.hasPrefix("### ") {
            Text(line.dropFirst(4)).font(.system(size: 14 * AppTheme.fontScale, weight: .semibold)).padding(.top, 2)
        } else if line.hasPrefix("## ") {
            Text(line.dropFirst(3)).font(.system(size: 15.5 * AppTheme.fontScale, weight: .bold)).padding(.top, 2)
        } else if line.hasPrefix("# ") {
            Text(line.dropFirst(2)).font(.system(size: 15.5 * AppTheme.fontScale, weight: .bold))
        } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
            HStack(alignment: .top, spacing: 6) {
                Text("•").font(.system(size: 14 * AppTheme.fontScale)).foregroundColor(.cyan)
                Text(line.dropFirst(2)).font(.system(size: 14 * AppTheme.fontScale))
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text(line).font(.system(size: 14 * AppTheme.fontScale))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var updateSheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("版本更新").font(.system(size: 17.5 * AppTheme.fontScale, weight: .semibold))
                    Text("当前 v\(UpdateChecker.currentVersion) · 来源 RockJesus/AlienMAC Releases")
                        .font(.system(size: 13 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("关闭") { showUpdate = false }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 12)

            HStack(spacing: 12) {
                Toggle("启动时自动检查（12 小时）", isOn: $updater.autoCheckEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                Spacer()
                Button {
                    updater.check()
                } label: {
                    HStack(spacing: 5) {
                        if updater.state == .checking {
                            ProgressView().controlSize(.mini).scaleEffect(0.7)
                        }
                        Text(updateButtonTitle)
                    }
                }
                .disabled(updater.state == .checking)
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 8)

            updateStatusLine
                .padding(.horizontal, 22)
                .padding(.bottom, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if case .available(_, let notes, _, _) = updater.state {
                        if notes.isEmpty {
                            Text("这个版本没有附带更新说明。")
                                .font(.system(size: 14 * AppTheme.fontScale)).foregroundColor(.secondary)
                        } else {
                            VStack(alignment: .leading, spacing: 7) {
                                ForEach(Array(notes.components(separatedBy: "\n").enumerated()), id: \.offset) { _, raw in
                                    noteLine(raw)
                                }
                            }
                        }
                    } else {
                        Text("暂时没有可用的更新信息，可以到 Release 页面看看。")
                            .font(.system(size: 14 * AppTheme.fontScale)).foregroundColor(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.045)))
                .padding(.horizontal, 22)

                VStack(alignment: .leading, spacing: 8) {
                    Label("更新怎么走", systemImage: "shippingbox")
                        .font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
                        .foregroundColor(.secondary)
                    updateInfoRow("arrow.down.circle", "安装包（zip / dmg）会覆盖 /Applications/AlienMAC.app，装完自动重启，灯效设置保持不变")
                    updateInfoRow("clock.arrow.circlepath", "启动时自动检查一次，运行中每 6 小时再查；也可以在这里手动点「检查更新」")
                    updateInfoRow("bolt.horizontal.circle", "下载走分段并发（6～8 路按线路速度自适应）+ 多源兜底，实测比单线快 3 倍以上")
                    updateInfoRow("checkmark.shield", "下载完先对 Release 声明的 sha256，再校验签名与版本号")
                    updateInfoRow("checkmark.seal", "包里带签名哈希，下载后先校验再替换，装坏了可以用 ZIP 手动覆盖")
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.03)))
                .padding(.horizontal, 22)
                .padding(.top, 10)
            }

            if updater.isInstalling || updater.installError != nil {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        Text(updater.installStage)
                            .font(.system(size: 12.5 * AppTheme.fontScale, weight: .medium))
                            .foregroundColor(updater.installError == nil ? .secondary : Color(red: 1, green: 0.45, blue: 0.42))
                        Spacer()
                        Text("\(Int(updater.installProgress * 100))%")
                            .font(.system(size: 12 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    ProgressView(value: updater.installProgress)
                        .progressViewStyle(.linear)
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 10)
            }

            HStack(spacing: 10) {
                Button("打开发布页") { updater.openReleasePage() }
                Button("下载安装包到浏览器") { updater.openDownloadPage() }
                Spacer()
                if case .available = updater.state {
                    Button("稍后") { showUpdate = false }
                        .disabled(updater.isInstalling)
                    Button {
                        updater.installUpdate()
                    } label: {
                        Label(updater.isInstalling ? "正在更新…" : "立即更新",
                              systemImage: updater.isInstalling ? "arrow.triangle.2.circlepath" : "arrow.down.circle.fill")
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(updater.isInstalling)
                } else {
                    Button("返回设置") { showUpdate = false }
                }
            }
            .padding(22)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    // MARK: - 设置弹窗

    private var addScheduleSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("添加定时任务").font(.system(size: 17.5 * AppTheme.fontScale, weight: .semibold))
                Spacer()
                Button("取消") { showAddSchedule = false }
                    .keyboardShortcut(.cancelAction)
            }

            HStack(spacing: 12) {
                Text("时间").frame(width: 48, alignment: .leading)
                DatePicker("", selection: $scheduleTime, displayedComponents: .hourAndMinute)
                    .labelsHidden()
                    .datePickerStyle(.stepperField)
                Spacer()
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("重复").font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                HStack(spacing: 6) {
                    ForEach(0..<7, id: \.self) { bit in
                        let names = ["日", "一", "二", "三", "四", "五", "六"]
                        Button {
                            if scheduleWeekdays.contains(bit) { scheduleWeekdays.remove(bit) }
                            else { scheduleWeekdays.insert(bit) }
                        } label: {
                            Text(names[bit])
                                .font(.system(size: 15 * AppTheme.fontScale, weight: .medium))
                                .frame(width: 30, height: 26)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(scheduleWeekdays.contains(bit)
                                              ? Color(red: 0.0, green: 0.82, blue: 1).opacity(0.22)
                                              : Color.white.opacity(0.05))
                                )
                                .overlay(
                                    Capsule(style: .continuous)
                                        .stroke(scheduleWeekdays.contains(bit)
                                                ? Color(red: 0.0, green: 0.82, blue: 1).opacity(0.7)
                                                : Color.white.opacity(0.08), lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                Text(scheduleWeekdays.isEmpty ? "不选＝每天" : "只在选中的星期执行")
                    .font(.system(size: 12 * AppTheme.fontScale)).foregroundColor(.secondary)
            }

            HStack(spacing: 12) {
                Text("动作").frame(width: 48, alignment: .leading)
                Picker("", selection: $scheduleAction) {
                    ForEach(ScheduleAction.allCases) { action in
                        Text(action.rawValue).tag(action)
                    }
                }
                .labelsHidden()
                Spacer()
            }

            Spacer(minLength: 0)

            HStack {
                Spacer()
                Button("添加") {
                    let comps = Calendar.current.dateComponents([.hour, .minute], from: scheduleTime)
                    let mask = scheduleWeekdays.reduce(0) { $0 | (1 << $1) }
                    schedule.add(ScheduleRule(hour: comps.hour ?? 23,
                                              minute: comps.minute ?? 0,
                                              weekdayMask: mask,
                                              action: scheduleAction))
                    showAddSchedule = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var settingsSheet: AnyView {
        showUpdate ? AnyView(updateSheet) : AnyView(settingsContent)
    }

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelPageHeader(title: "设置", subtitle: "机型与协议 · 快捷键 · 启动行为") {
                PanelPillButton(title: "关闭", icon: "xmark") { page = .light; showSettings = false }
            }
            .padding(.horizontal, PanelMetrics.pagePadding).padding(.top, 16).padding(.bottom, PanelMetrics.headerGap)

            ScrollView {
                VStack(alignment: .leading, spacing: PanelMetrics.cardSpacing) {
                    settingSection(title: "机型与协议", icon: "laptopcomputer") {
                        if let info = viewModel.controller.deviceInfo {
                            InfoRow(label: "机型", value: viewModel.controller.model.name
                                    + (viewModel.controller.manualModelID == nil ? "（自动识别）" : "（手动指定）"))
                            InfoRow(label: "设备", value: info.productName)
                            InfoRow(label: "VID / PID", value: "0x\(String(format: "%04X", info.vendorID)) / 0x\(String(format: "%04X", info.productID))")
                            InfoRow(label: "协议", value: "\(info.proto.rawValue) · \(info.outputReportSize) 字节报文")
                            InfoRow(label: "灯区", value: viewModel.controller.model.zoneDescription)
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(info.proto.supportsControl ? Color(red: 0.2, green: 0.95, blue: 0.6) : Color.orange)
                                    .frame(width: 7, height: 7)
                                Text(info.proto.supportsControl ? "可直接控制灯光" : "已识别，协议暂未接入控制")
                                    .font(.system(size: 13 * AppTheme.fontScale))
                                    .foregroundColor(info.proto.supportsControl ? Color(red: 0.3, green: 0.9, blue: 0.55) : .orange)
                            }
                            if !viewModel.controller.model.controllers.isEmpty {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("控制器拓扑")
                                        .font(.system(size: 13 * AppTheme.fontScale))
                                        .foregroundColor(.secondary)
                                    ForEach(viewModel.controller.model.controllers) { spec in
                                        HStack(spacing: 8) {
                                            Circle()
                                                .fill(spec.supported ? Color(red: 0.2, green: 0.95, blue: 0.6) : Color.orange)
                                                .frame(width: 7, height: 7)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(spec.summary)
                                                    .font(.system(size: 13 * AppTheme.fontScale, design: .monospaced))
                                                Text(spec.note)
                                                    .font(.system(size: 12 * AppTheme.fontScale))
                                                    .foregroundColor(.secondary)
                                                    .fixedSize(horizontal: false, vertical: true)
                                            }
                                            Spacer(minLength: 0)
                                            Text(spec.supported ? "已接入" : "仅识别")
                                                .font(.system(size: 12 * AppTheme.fontScale))
                                                .foregroundColor(spec.supported ? Color(red: 0.3, green: 0.9, blue: 0.55) : .orange)
                                        }
                                    }
                                }
                            }
                        } else {
                            Text("未检测到灯控设备，接上 Alienware 后会自动识别。")
                                .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                        }

                        HStack(spacing: 10) {
                            Text("机型").frame(width: 54, alignment: .leading)
                            Picker("", selection: Binding(
                                get: { viewModel.controller.manualModelID ?? "auto" },
                                set: { viewModel.controller.selectModel($0 == "auto" ? nil : $0) }
                            )) {
                                Text("自动识别").tag("auto")
                                ForEach(AlienwareCatalog.models) { item in
                                    Text("\(item.name) · \(item.protocol.rawValue)").tag(item.id)
                                }
                            }
                            .labelsHidden()
                            Spacer()
                            Button("重新检测") { viewModel.controller.redetect() }
                        }
                        Text("按设备产品名与 USB 报文长度自动判断机型与协议；识别不准时可手动指定。APIv3（12 字节，17 R4 实测 13 个灯区）、APIv4（34 字节，按机身灯下发）与 APIv8 可以直接控光；APIv5 是逐键 RGB 键盘（如 Area-51m R2 的键盘控制器），只识别机型不下发，避免覆盖 AWCC 的逐键布局。")
                            .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    settingSection(title: "视角操作", icon: "arrow.uturn.backward") {
                        Toggle("反向旋转（拖动与双指都反着来）", isOn: $invertOrbit)
                        InfoRow(label: "旋转", value: "拖动 / 双指滑动")
                        InfoRow(label: "缩放", value: "捏合 / 滚轮 / ⌥ + 双指")
                        InfoRow(label: "复位", value: "⌘0")
                        Text("默认「往右推机身往右转」，跟手指同向；觉得反了就打开反向旋转，拖动和双指一起翻过来。双指甩出去后惯性只留一半，松手很快就停，不会一路转到头。⌘0 回到当前视角组（正面/俯视/后视）的标准机位，缩放也一起归位。")
                            .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    settingSection(title: "手势旋转", icon: "hand.raised") {
                        Toggle("用摄像头手势旋转 3D 机型", isOn: $gesture.enabled)
                        HStack(spacing: 8) {
                            Circle()
                                .fill(gesture.status.isRunning ? Color(red: 0.2, green: 0.95, blue: 0.6) : Color.white.opacity(0.25))
                                .frame(width: 7, height: 7)
                            Text(gesture.status.label)
                                .font(.system(size: 13 * AppTheme.fontScale))
                                .foregroundColor(gesture.status.isRunning ? Color(red: 0.3, green: 0.9, blue: 0.55) : .secondary)
                            if gesture.status.isRunning {
                                Text(gesture.handPresent ? "已识别到手掌" : "等待手掌入镜")
                                    .font(.system(size: 13 * AppTheme.fontScale))
                                    .foregroundColor(gesture.handPresent ? .cyan : .secondary)
                            }
                        }
                        if gesture.status == .denied {
                            Button("打开摄像头权限设置") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .font(.system(size: 13 * AppTheme.fontScale))
                            .buttonStyle(.link)
                        }
                        HStack {
                            Text("灵敏度").frame(width: 64, alignment: .leading)
                            Slider(value: $gesture.sensitivity, in: 0.5...2.0, step: 0.1)
                            Text(String(format: "%.1fx", gesture.sensitivity))
                                .font(.system(.caption, design: .monospaced))
                                .frame(width: 44, alignment: .trailing)
                        }
                        Text("手掌对着摄像头左右移动＝绕机身转，上下移动＝调俯仰，方向和鼠标拖动一致；灵敏度越高，手移动同样距离转得越多。画面只在本机做识别，不保存、不上传。")
                            .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    settingSection(title: "语音控制", icon: "mic") {
                        Toggle("用语音控制灯光", isOn: $voice.enabled)
                        HStack(spacing: 8) {
                            Circle()
                                .fill(voice.status.isRunning ? Color(red: 0.2, green: 0.95, blue: 0.6) : Color.white.opacity(0.25))
                                .frame(width: 7, height: 7)
                            Text(voice.status.label)
                                .font(.system(size: 13 * AppTheme.fontScale))
                                .foregroundColor(voice.status.isRunning ? Color(red: 0.3, green: 0.9, blue: 0.55) : .secondary)
                            Spacer()
                        }
                        if voice.status.isRunning {
                            Text(voice.lastText.isEmpty ? "等你说话，试试「关闭键盘灯」" : "听到：\(voice.lastText)")
                                .font(.system(size: 13 * AppTheme.fontScale))
                                .foregroundColor(voice.lastText.isEmpty ? .secondary : .cyan)
                                .lineLimit(2)
                        }
                        if voice.status == .denied {
                            HStack(spacing: 10) {
                                Button("打开麦克风权限") {
                                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                                .buttonStyle(.link).font(.system(size: 13 * AppTheme.fontScale))
                                Button("打开语音识别权限") {
                                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                                .buttonStyle(.link).font(.system(size: 13 * AppTheme.fontScale))
                            }
                        }
                        Text("口令：关闭键盘灯 / 打开键盘灯 / 关灯 / 开灯 / 亮一点 / 暗一点 / 光谱·光波·扫描·呼吸·脉冲·渐变·常亮。音频只在本机识别，不保存不上传；Siri 与快捷指令里也有「关闭键盘灯」等动作。")
                            .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    settingSection(title: "定时任务", icon: "clock") {
                        Toggle("按设定时间自动执行", isOn: $schedule.masterEnabled)
                        if schedule.rules.isEmpty {
                            Text("还没有定时任务。添加一条，例如「每天 23:00 关闭键盘灯」。")
                                .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                        } else {
                            ForEach(schedule.rules) { rule in
                                HStack(spacing: 10) {
                                    Text(rule.timeText)
                                        .font(.system(size: 15.5 * AppTheme.fontScale, weight: .medium, design: .monospaced))
                                        .frame(width: 50, alignment: .leading)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(rule.action.rawValue).font(.system(size: 14 * AppTheme.fontScale))
                                        Text(rule.repeatText).font(.system(size: 12 * AppTheme.fontScale)).foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Toggle("", isOn: Binding(
                                        get: { rule.enabled },
                                        set: { schedule.setEnabled($0, for: rule) }
                                    ))
                                    .labelsHidden()
                                    .scaleEffect(0.8)
                                    Button {
                                        schedule.remove(rule)
                                    } label: {
                                        Image(systemName: "trash").font(.system(size: 13 * AppTheme.fontScale))
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundColor(.secondary)
                                    .pillSurface(.secondary)
                                }
                            }
                        }
                        if showAddSchedule {
                            addScheduleSheet
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                        HStack(spacing: 10) {
                            Button {
                                scheduleTime = Date()
                                scheduleWeekdays = []
                                scheduleAction = .keyboardOff
                                withAnimation { showAddSchedule.toggle() }
                            } label: {
                                Label(showAddSchedule ? "收起" : "添加定时", systemImage: showAddSchedule ? "minus" : "plus")
                            }
                            .buttonStyle(AlienPillButtonStyle())
                            Spacer()
                            if !schedule.lastFiredText.isEmpty {
                                Text("最近触发 \(schedule.lastFiredText)")
                                    .font(.system(size: 12 * AppTheme.fontScale)).foregroundColor(.secondary)
                            }
                        }
                        Text("到点由应用直接下发；同一分钟只触发一次。应用需保持运行，可在「启动」里设为开机自启。")
                            .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    settingSection(title: "触发器", icon: "bolt.fill") {
                        TriggerRulesSection()
                    }

                    settingSection(title: "菜单栏指标", icon: "menubar.rectangle") {
                        Text("常驻在顶部状态栏的监控项，可多选；多项时可并排或轮流显示。")
                            .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            ForEach(Self.menuIndicatorOptions, id: \.id) { opt in
                                let on = viewModel.menuBarIndicators.contains(opt.id)
                                Button {
                                    if let i = viewModel.menuBarIndicators.firstIndex(of: opt.id) {
                                        viewModel.menuBarIndicators.remove(at: i)
                                    } else {
                                        viewModel.menuBarIndicators.append(opt.id)
                                    }
                                } label: {
                                    Text(opt.label)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundColor(on ? Color.cyan : .secondary)
                                        .padding(.horizontal, 10).padding(.vertical, 4)
                                        .background(Capsule(style: .continuous)
                                            .fill(on ? Color.cyan.opacity(0.14) : Color.secondary.opacity(0.08)))
                                        .overlay(Capsule(style: .continuous)
                                            .stroke(on ? Color.cyan.opacity(0.3) : Color.clear, lineWidth: 1))
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        Toggle("多项时轮流单项显示", isOn: $viewModel.menuBarRotate)
                        if viewModel.menuBarRotate {
                            HStack {
                                Text("轮换间隔").frame(width: 64, alignment: .leading)
                                Slider(value: $viewModel.rotateInterval, in: 2...10, step: 1)
                                Text(String(format: "%.0fs", viewModel.rotateInterval))
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(width: 44, alignment: .trailing)
                            }
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("温度告警").frame(width: 64, alignment: .leading)
                                Slider(value: $viewModel.tempThreshold, in: 60...100, step: 1)
                                Text(String(format: "%.0f°", viewModel.tempThreshold))
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(width: 44, alignment: .trailing)
                            }
                            HStack {
                                Text("网速告警").frame(width: 64, alignment: .leading)
                                Slider(value: $viewModel.netThreshold, in: 0...500, step: 10)
                                Text(viewModel.netThreshold <= 0 ? "关" : String(format: "%.0fK", viewModel.netThreshold))
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(width: 44, alignment: .trailing)
                            }
                            HStack {
                                Text("内存告警").frame(width: 64, alignment: .leading)
                                Slider(value: $viewModel.memThreshold, in: 70...100, step: 1)
                                Text(String(format: "%.0f%%", viewModel.memThreshold))
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(width: 44, alignment: .trailing)
                            }
                            HStack {
                                Text("低电告警").frame(width: 64, alignment: .leading)
                                Slider(value: Binding(
                                    get: { Double(viewModel.battLowThreshold) },
                                    set: { viewModel.battLowThreshold = Int($0) }),
                                    in: 5...40, step: 1)
                                Text("\(viewModel.battLowThreshold)%")
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(width: 44, alignment: .trailing)
                            }
                        }
                        Text("超过阈值的指标在菜单栏变红并加 ⚠️；网速阈值为 0 时关闭网速告警。台式机无电池时电池项自动隐藏。")
                            .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if viewModel.notificationAuth != "authorized" {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "bell.slash")
                                    .foregroundColor(viewModel.notificationAuth == "denied" ? .red : .yellow)
                                    .padding(.top, 1)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(viewModel.notificationAuth == "denied"
                                         ? "通知已被 macOS 拦截：越限只在菜单栏变色，不会弹窗；需在系统通知设置里重新允许 AlienMAC。"
                                         : "通知尚未授权：越限只在菜单栏变色，不会弹出系统通知。点击下方按钮可前往允许。")
                                        .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Button("打开系统通知设置") {
                                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") {
                                            NSWorkspace.shared.open(url)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .onAppear {
                        MenuBarController.shared.refreshAuthorizationStatus()
                    }

                    settingSection(title: "启动", icon: "power") {
                        Toggle("启动应用时下发上次灯光配置", isOn: $viewModel.restoreOnLaunch)
                        Text("默认开启：连上控制器就按上次的灯区、颜色、效果和速度重刷一遍。就绪序列里抓包带来的紫色配色帧已跳过，所以不会先闪一下再变色；关掉后 app 完全不动灯光，设备会停在自身保存的状态（一般是灭灯）。")
                            .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                    }

                    settingSection(title: "登录项", icon: "person.badge.clock") {
                        Toggle("登录 macOS 时自动启动 AlienMAC", isOn: $viewModel.launchAtLogin)
                        HStack(spacing: 8) {
                            Text("当前状态：\(viewModel.loginStatusText)")
                                .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                            Button("打开登录项设置") {
                                LaunchAtLogin.openSystemSettings()
                            }
                            .font(.system(size: 13 * AppTheme.fontScale))
                            .buttonStyle(.link)
                        }
                        if let error = viewModel.loginError {
                            Text(error)
                                .font(.system(size: 13 * AppTheme.fontScale))
                                .foregroundColor(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    settingSection(title: "全局快捷键", icon: "command") {
                        Toggle("启用全局快捷键", isOn: $viewModel.hotkeysEnabled)
                        VStack(alignment: .leading, spacing: 4) {
                            shortcutRow("⌥⌘L", "开灯 / 关灯切换")
                            shortcutRow("⌥⌘↑", "亮度 +10%")
                            shortcutRow("⌥⌘↓", "亮度 -10%")
                        }
                    }

                    settingSection(title: "预设颜色", icon: "paintpalette") {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 8), spacing: 8) {
                            ForEach(Array(Self.awccPalette.enumerated()), id: \.offset) { _, entry in
                                Button {
                                    viewModel.applyPresetColor(entry.color)
                                } label: {
                                    Circle()
                                        .fill(entry.color)
                                        .frame(height: 22)
                                        .overlay(Circle().stroke(Color.white.opacity(0.12), lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                                .help(entry.name)
                            }
                        }
                        Text("AWCC 那套预设颜色：点一下直接刷到当前灯区（选了单键时刷到这些键）。")
                            .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                    }

                    settingSection(title: "灯区校准", icon: "slider.horizontal.3") {
                        HStack {
                            Text("屏幕 Logo 亮度补偿")
                            Slider(value: $viewModel.screenLogoBoost, in: 1.0...2.5, step: 0.1)
                            Text(String(format: "%.1fx", viewModel.screenLogoBoost))
                                .font(.system(.caption, design: .monospaced))
                                .frame(width: 46, alignment: .trailing)
                        }
                        Text("屏幕下方导光条偏暗时，可提高该系数让 Logo 亮度与其他灯区接近。")
                            .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                    }

                    settingSection(title: "开机键", icon: "power.circle") {
                        HStack(spacing: 10) {
                            Text("单击（点 3D 电源键）").frame(width: 150, alignment: .leading)
                            Picker("", selection: $viewModel.powerButton.clickAction) {
                                ForEach(SettingsStore.PowerAction.allCases) { action in
                                    Text(action.title).tag(action)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 220)
                        }
                        HStack(spacing: 10) {
                            Text("双击").frame(width: 150, alignment: .leading)
                            Picker("", selection: $viewModel.powerButton.doubleClickAction) {
                                ForEach(SettingsStore.PowerAction.allCases) { action in
                                    Text(action.title).tag(action)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 220)
                        }
                        HStack(spacing: 10) {
                            Text("长按 1.2 秒").frame(width: 150, alignment: .leading)
                            Picker("", selection: $viewModel.powerButton.holdAction) {
                                ForEach(SettingsStore.PowerAction.allCases) { action in
                                    Text(action.title).tag(action)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 220)
                        }
                        Toggle("重启 / 关机前弹窗二次确认", isOn: $viewModel.powerButton.confirmDangerous)
                        Text("单击默认只选中灯区上色；给双击或长按挑一个系统动作就能把电源键当快捷开关用。单击与双击互斥，设了其中一个，另一个会自动回到无动作。")
                            .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Divider().padding(.vertical, 2)
                        Text("本机电源键无独立 RGB，指示灯由固件按电源状态（AC/DC/充电/睡眠）自动点亮；下列颜色与亮度只影响 3D 预览，不会下发到设备。")
                            .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Toggle("电源键灯效跟随灯区颜色", isOn: $viewModel.powerButton.lightFollowsZone)
                        HStack(spacing: 10) {
                            ColorPicker("预览颜色", selection: $viewModel.powerButton.lightColor, supportsOpacity: false)
                                .frame(width: 108, alignment: .leading)
                                .disabled(viewModel.powerButton.lightFollowsZone)
                            Slider(value: $viewModel.powerButton.lightBrightness, in: 0...100, step: 5)
                            Text("\(Int(viewModel.powerButton.lightBrightness.rounded()))%")
                                .font(.system(.caption, design: .monospaced))
                                .frame(width: 40, alignment: .trailing)
                        }
                        Text("预览仅作用于 3D 模型上的电源键材质，真机指示灯不受此设置影响。")
                            .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                    }

                    Text("版本与更新已挪到面板右下角状态条：点版本号打开更新中心，自动检查开关也在那里。")
                        .font(.system(size: 12.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    settingSection(title: "性能", icon: "speedometer") {
                        Toggle("记录性能诊断日志", isOn: $profileLogEnabled)
                        Text("开启后每 5 秒把渲染次数与各定时器耗时写入 /tmp/alienmac-prof.log，排查卡顿用；默认关闭，关闭时零开销。")
                            .font(.system(size: 12.5 * AppTheme.fontScale)).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Toggle("失焦后暂停视频与光效（省电）", isOn: $pauseOnUnfocusEnabled)
                        Text("开启后：只要 AlienMAC 在最前，屏内壁纸视频就无限循环、按 30fps 出帧，不会因为静置而中断或定格；切到别的应用（失焦）立刻暂停视频与灯效动画、停止出帧，CPU 归零，点回来瞬间恢复。关闭则失焦后仍继续播放（费电）。")
                            .font(.system(size: 12.5 * AppTheme.fontScale)).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    settingSection(title: "关于", icon: "info.circle") {
                        InfoRow(label: "应用", value: "AlienMAC")
                        InfoRow(label: "版本", value: AppInfo.version)
                        InfoRow(label: "支持机型", value: "Alienware 17 R4 (424 × 332 × 30 mm)")
                        InfoRow(label: "数据目录", value: "~/Library/Application Support/AlienMAC")
                        InfoRow(label: "作者", value: "RockJesus")
                        Text("作者博客与 GitHub 已常驻右下角状态条：地球图标打开 rockjesus.cn，</> 图标打开 github.com/RockJesus。")
                            .font(.system(size: 12.5 * AppTheme.fontScale)).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, PanelMetrics.pagePadding)
                .padding(.top, 2)
                .padding(.bottom, PanelMetrics.bottomInset + 8)
                .panelScrollGutter()
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)

    }

    private func settingSection<Content: View>(title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        sectionCard(title: title, icon: icon, content: content)
    }

    private func shortcutRow(_ keys: String, _ description: String) -> some View {
        HStack(spacing: 10) {
            Text(keys)
                .font(.system(size: 15 * AppTheme.fontScale, weight: .medium))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.08)))
            Text(description).font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
        }
    }

    // MARK: - 调试弹窗

    /// 日志始终跟到最新一行
    private func scrollLogToBottom(_ proxy: ScrollViewProxy) {
        guard let last = fx.logMessages.indices.last else { return }
        DispatchQueue.main.async {
            proxy.scrollTo(last, anchor: .bottom)
        }
    }

    /// 调试页页头副标题：手动逐灯时的进度提示
    private var manualTestText: String {
        guard viewModel.manualTestIndex >= 0,
              LightZone.orderedHardware.indices.contains(viewModel.manualTestIndex) else {
            return "逐灯测试 · 手动调试 · 报文收发"
        }
        let zone = LightZone.orderedHardware[viewModel.manualTestIndex]
        return "手动 \(viewModel.manualTestIndex + 1)/\(LightZone.orderedHardware.count) · \(zone.displayName)"
    }

    private var debugSheet: some View {
        VStack(spacing: 0) {
            PanelPageHeader(title: "HID 通信日志", subtitle: manualTestText) {
                PanelPillButton(title: "关闭", icon: "xmark") { page = .light; showDebug = false }
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    PanelPillButton(title: viewModel.isTestingZones ? "停止测试" : "逐灯测试",
                                    icon: viewModel.isTestingZones ? "stop.fill" : "light.max",
                                    kind: .primary) {
                        viewModel.isTestingZones ? viewModel.stopZoneTest() : viewModel.startZoneTest()
                    }
                    PanelPillButton(title: "上一区", icon: "chevron.left") { viewModel.manualPreviousZone() }
                    PanelPillButton(title: "下一区", icon: "chevron.right") { viewModel.manualNextZone() }
                    if viewModel.manualTestIndex >= 0 {
                        PanelPillButton(title: "恢复配色", icon: "arrow.counterclockwise") { viewModel.endManualZoneTest() }
                    }
                    PanelPillButton(title: "", icon: "arrow.clockwise") { viewModel.rescan() }
                    PanelPillButton(title: "", icon: "power") { viewModel.resetController() }
                    PanelPillButton(title: "", icon: "trash") { viewModel.controller.clearLog() }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
            }

            Divider().opacity(0.4)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(fx.logMessages.enumerated()), id: \.offset) { index, msg in
                            Text(msg)
                                .font(.system(size: 12 * AppTheme.fontScale, design: .monospaced))
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(index)
                        }
                    }
                    .padding(14)
                }
                .onAppear { scrollLogToBottom(proxy) }
                .onChange(of: fx.logMessages.count) { _ in scrollLogToBottom(proxy) }
            }

            Divider()

            // Grid / GridRow 是 macOS 13+ 的容器，12.x 没有。
            // 换成等宽的 HStack：两列各占一半，行号对齐靠信息行自身左对齐就够，
            // 不需要 Grid 的跨行基线对齐能力。
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    InfoRow(label: "VID / PID", value: viewModel.controller.deviceInfo.map { "0x\(String(format: "%04X", $0.vendorID)) / 0x\(String(format: "%04X", $0.productID))" } ?? "—")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    InfoRow(label: "协议", value: viewModel.controller.deviceInfo?.proto.rawValue ?? "—")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    InfoRow(label: "固件", value: viewModel.controller.firmwareVersion ?? "—")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    InfoRow(label: "板载型号", value: viewModel.controller.boardModelCode ?? "—")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                InfoRow(label: "连接", value: linkSummary + (livePeripherals.isEmpty ? "" : "（外设通道可用）"))
            }
            .padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 保存预设弹窗

    private var savePresetSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("保存为预设").font(.title3).fontWeight(.semibold)
            Text("范围：\(selectedZoneDescription)").font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
            TextField("预设名称", text: $newPresetName)
                .textFieldStyle(.roundedBorder)
                .onSubmit { commitPreset() }
            HStack {
                Spacer()
                Button("取消") { showSavePresetSheet = false }.keyboardShortcut(.cancelAction)
                Button("保存") { commitPreset() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(AlienPillButtonStyle(prominent: true))
                    .disabled(newPresetName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 360)
    }

    private var selectedZoneDescription: String {
        if viewModel.selectedZones.isEmpty { return "全部灯区" }
        if viewModel.selectedZones.count == LightZone.orderedHardware.count { return "全部灯区" }
        if viewModel.selectedZones.count == 1 { return viewModel.selectedZones.first?.displayName ?? "1 个灯区" }
        return "\(viewModel.selectedZones.count) 个选中灯区"
    }

    private var suggestedPresetName: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return "预设 \(formatter.string(from: Date()))"
    }

    private func commitPreset() {
        if viewModel.saveCurrentAsPreset(name: newPresetName) {
            showSavePresetSheet = false
        }
    }

    private func commitInlinePreset() {
        if viewModel.saveCurrentAsPreset(name: newPresetName) {
            inlinePresetNaming = false
        }
    }

    private func hexString(from color: Color) -> String {
        guard let nsColor = NSColor(color).usingColorSpace(.deviceRGB) else { return "#000000" }
        let r = Int((nsColor.redComponent * 255).rounded())
        let g = Int((nsColor.greenComponent * 255).rounded())
        let b = Int((nsColor.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

// MARK: - 底部灯区胶囊

struct ZoneCheckbox: View {
    let color: Color
    let selected: Bool
    let hovered: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                .fill(selected ? color : Color.white.opacity(hovered ? 0.10 : 0.04))
            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                .strokeBorder(
                    selected ? Color.white.opacity(0.55) : Color.white.opacity(hovered ? 0.38 : 0.22),
                    lineWidth: 1
                )
            if selected {
                Image(systemName: "checkmark")
                    .font(.system(size: 8.5, weight: .heavy))
                    .foregroundColor(.white)
                    .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
        }
        .frame(width: 15, height: 15)
        .shadow(color: selected ? color.opacity(0.55) : .clear, radius: 4)
        .animation(.easeOut(duration: 0.16), value: selected)
    }
}

struct ZonePill: View {
    let zone: LightZone
    let selected: Bool
    let hovered: Bool
    let color: Color

    var body: some View {
        HStack(spacing: 7) {
            ZoneCheckbox(color: color, selected: selected, hovered: hovered)
            Text(zone.displayName)
                .font(.system(size: 12 * AppTheme.fontScale, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? .primary : .secondary)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            Capsule().fill(
                selected
                    ? color.opacity(0.18)
                    : Color.white.opacity(hovered ? 0.10 : 0.05)
            )
        )
        .overlay(
            Capsule().stroke(
                selected ? color.opacity(0.85) : Color.white.opacity(hovered ? 0.16 : 0.06),
                lineWidth: 1
            )
        )
        .overlay(
            // 选中态加一圈内发光，深色背景下轮廓更清楚
            Capsule()
                .inset(by: 1.5)
                .stroke(color.opacity(selected ? 0.42 : 0), lineWidth: 1.2)
        )
        .shadow(color: selected ? color.opacity(0.4) : .clear, radius: 6)
        .contentShape(Capsule())
        .help(zone.awccZone.map { "AWCC 区域 \($0) · \(zone.displayName)" } ?? zone.displayName)
    }
}

// MARK: - 自定义预设卡片

struct CustomPresetCard: View {
    let preset: CustomPreset

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RoundedRectangle(cornerRadius: 8)
                .fill(
                    LinearGradient(
                        colors: preset.effect.needsSecondaryColor
                            ? [preset.color, preset.secondaryColor]
                            : [preset.color, preset.color.opacity(0.55)],
                        startPoint: .leading, endPoint: .trailing
                    )
                )
                .frame(height: 46)
                .shadow(color: preset.color.opacity(0.35), radius: 6)

            Text(preset.name).font(.system(size: 14 * AppTheme.fontScale, weight: .medium)).lineLimit(1)
            if let mark = preset.officialMark {
                Text(mark)
                    .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.purple)
                    .lineLimit(1)
            }
            HStack {
                Text(preset.effect.rawValue)
                Text("·")
                Text(preset.scopeDescription)
            }
            .font(.system(size: 12 * AppTheme.fontScale)).foregroundColor(.secondary)
        }
        .panelCard(padding: 12)
        .contentShape(Rectangle())
    }
}

// MARK: - 内置预设卡片

struct PresetCard: View {
    let preset: LightingPreset
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                presetSwatch
                    .frame(height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .shadow(color: preset.primaryColor.opacity(0.35), radius: 6)
                Text(preset.rawValue).font(.system(size: 14 * AppTheme.fontScale, weight: .medium))
                Text(preset.effect.rawValue).font(.system(size: 12 * AppTheme.fontScale)).foregroundColor(.secondary)
            }
            .panelCard(padding: 12)
        }
        .buttonStyle(.plain)
    }

    /// 色块按效果给不同预览：光谱/光波/扫描给多色，脉冲/呼吸给主次色过渡，常亮给纯色
    @ViewBuilder
    private var presetSwatch: some View {
        switch preset.effect {
        case .spectrum, .wave:
            LinearGradient(colors: [.red, .orange, .yellow, .green, .cyan, .blue, .purple],
                           startPoint: .leading, endPoint: .trailing)
        case .scanner:
            LinearGradient(stops: [
                .init(color: preset.primaryColor.opacity(0.22), location: 0),
                .init(color: preset.primaryColor, location: 0.42),
                .init(color: Color.white.opacity(0.9), location: 0.5),
                .init(color: preset.primaryColor, location: 0.58),
                .init(color: preset.primaryColor.opacity(0.22), location: 1)
            ], startPoint: .leading, endPoint: .trailing)
        case .pulse, .morph, .breathing:
            LinearGradient(colors: [preset.primaryColor, preset.secondaryColor],
                           startPoint: .leading, endPoint: .trailing)
        case .color:
            LinearGradient(colors: [preset.primaryColor, preset.primaryColor.opacity(0.62)],
                           startPoint: .top, endPoint: .bottom)
        }
    }
}

// MARK: - 信息行

struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        PanelInfoRow(label: label, value: value)
    }
}

// MARK: - 版本信息

enum AppInfo {
    static var shortVersion: String { AppVersion.short }
    static var version: String { AppVersion.full }
}

/// 状态条上的呼吸点：连接时青色慢呼吸，断开时灰点常亮。
/// 呼吸改用 CoreAnimation 图层动画（渲染服务端逐帧，不经过 SwiftUI）：
/// 原来用 repeatForever 的 SwiftUI 动画会让整个视图图 60fps 重绘，静置时白烧 20%+ CPU。
struct PulsingDot: View {
    let active: Bool

    var body: some View {
        BreathingDotView(active: active)
            .frame(width: 6, height: 6)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct BreathingDotView: NSViewRepresentable {
    let active: Bool

    func makeNSView(context: Context) -> BreathingDotLayerView {
        BreathingDotLayerView(frame: NSRect(x: 0, y: 0, width: 6, height: 6))
    }

    func updateNSView(_ view: BreathingDotLayerView, context: Context) {
        view.apply(active: active)
    }
}

final class BreathingDotLayerView: NSView {
    private let core = CAShapeLayer()
    private let ring = CAShapeLayer()
    private var active = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        core.lineWidth = 0
        ring.fillColor = nil
        ring.lineWidth = 1
        layer?.addSublayer(ring)
        layer?.addSublayer(core)
    }

    required init?(coder: NSCoder) { fatalError("未实现") }

    override func layout() {
        super.layout()
        let side = min(bounds.width, bounds.height)
        let rect = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        let path = CGPath(ellipseIn: rect, transform: nil)
        core.path = path
        ring.path = path
    }

    func apply(active: Bool) {
        guard active != self.active else { return }
        self.active = active
        let tint = NSColor(srgbRed: 0, green: 0.82, blue: 1, alpha: 1)
        core.fillColor = (active ? tint : NSColor.white.withAlphaComponent(0.28)).cgColor
        ring.strokeColor = (active ? tint : NSColor.clear).cgColor
        ring.removeAnimation(forKey: "pulse")
        core.removeAnimation(forKey: "breathe")
        guard active else { ring.opacity = 0; return }
        ring.opacity = 1

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1
        scale.toValue = 2.1
        scale.duration = 1.6
        scale.repeatCount = .infinity
        scale.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.8
        fade.toValue = 0
        fade.duration = 1.6
        fade.repeatCount = .infinity
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)

        ring.add(scale, forKey: "pulse")
        ring.add(fade, forKey: "fade")

        let breathe = CABasicAnimation(keyPath: "opacity")
        breathe.fromValue = 1
        breathe.toValue = 0.55
        breathe.duration = 0.8
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        core.add(breathe, forKey: "breathe")
    }
}

#if DEBUG
#Preview {
    ContentView()
}
#endif

// MARK: - AWCC 自带主题卡片

struct AWCCThemeTile: View {
    let theme: AWCCThemeInfo
    var onApply: () -> Void

    @State private var previewing = false
    private var swatches: [RGBColor] { AWCCThemeBridge.swatches(from: theme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(theme.name.replacingOccurrences(of: "Advanced - ", with: "")
                     .replacingOccurrences(of: "Basic - ", with: ""))
                    .font(.system(size: 13.5 * AppTheme.fontScale, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button {
                    withAnimation(.easeOut(duration: 0.16)) { previewing.toggle() }
                } label: {
                    Image(systemName: previewing ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary.opacity(0.75))
                        .frame(width: 16, height: 16)
                        .background(Circle().fill(Color.white.opacity(0.06)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(previewing ? "收起每区配色" : "展开每区配色")
            }

            HStack(spacing: 3) {
                ForEach(Array(swatches.enumerated()), id: \.offset) { _, color in
                    RoundedRectangle(cornerRadius: 3)
                        .fill(color.swiftUIColor)
                        .frame(height: 14)
                }
                if swatches.isEmpty {
                    Text("—").font(.system(size: 11 * AppTheme.fontScale)).foregroundStyle(.secondary)
                }
            }

            Text(theme.family ?? "")
                .font(.system(size: 10.5 * AppTheme.fontScale))
                .foregroundStyle(.secondary)

            if previewing {
                ThemeZonePreview(theme: theme)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(previewing ? 0.09 : 0.05)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .stroke(Color.white.opacity(previewing ? 0.22 : 0.08), lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture { onApply() }
        .help("点卡片套用这套主题；右上角箭头展开每区配色")
        .animation(.easeOut(duration: 0.16), value: previewing)
    }
}

/// 主题每区实际配色：悬停时才折算（主题动作条数多，别在常驻布局里算）
struct ThemeZonePreview: View {
    let theme: AWCCThemeInfo

    private var rows: [(zone: LightZone, color: Color, effect: String)] {
        AWCCThemeBridge.zoneActions(from: theme)
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map { (zone: $0.key,
                    color: $0.value.primary.swiftUIColor,
                    effect: LightEffect(code: $0.value.effectCode).rawValue) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider().opacity(0.35)
            if rows.isEmpty {
                Text("这套主题没有可折算的灯区动作")
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(rows.prefix(8).enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(row.color)
                            .frame(width: 12, height: 8)
                        Text(row.zone.displayName)
                            .font(.system(size: 10.5 * AppTheme.fontScale))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Text(row.effect)
                            .font(.system(size: 10 * AppTheme.fontScale))
                            .foregroundStyle(.secondary.opacity(0.6))
                    }
                }
                if rows.count > 8 {
                    Text("还有 \(rows.count - 8) 个灯区")
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundStyle(.secondary.opacity(0.6))
                }
            }
        }
    }
}

/// 自动换行布局：灯区胶囊按自然宽度从左排到右，超出宽度自动折行。
/// Layout 协议是 macOS 13+ 才有，12.x 上退回「单行横向滚动」——胶囊保持自然宽度、
/// 不被拉伸，只是超宽时横向滑动而不是折行，功能不丢。
struct FlowLayout<Content: View>: View {
    var spacing: CGFloat = 7
    @ViewBuilder var content: () -> Content
    var body: some View {
        if #available(macOS 13.0, *) {
            // _FlowCore 是 Layout，13+ 上可直接当视图用（Layout 自带 callAsFunction）
            _FlowCore(spacing: spacing) { content() }
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: spacing) { content() }
            }
        }
    }
}

@available(macOS 13.0, *)
private struct _FlowCore: Layout {
    var spacing: CGFloat = 7

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > maxWidth, x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : max(x, 0), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
