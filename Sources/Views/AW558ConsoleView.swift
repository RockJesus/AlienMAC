//
//  AW558ConsoleView.swift
//  AlienMAC
//
//  AW558 全功能控制台：左侧分类导航 + 右侧操作区，跑在独立 sheet 里，
//  不再把八种灯效、三档 DPI、宏和续航设置全挤在外设列表的一行里。
//

import SwiftUI

/// 局域网里的另一台机器上的 AW558：本机只做界面与下发，硬件在对端
struct AW558RemoteTarget: Identifiable, Hashable {
    let id: String      // host:port
    let name: String    // 对端机器名
    let host: String
    let port: Int
}

struct AW558ConsoleView: View {
    let device: PeripheralDevice
    let remote: AW558RemoteTarget?
    var onClose: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    private enum Tab: String, CaseIterable, Identifiable {
        case lighting, dpi, performance, macro, device
        var id: String { rawValue }
        var title: String {
            switch self {
            case .lighting: return "灯效"
            case .dpi: return "DPI"
            case .performance: return "性能与省电"
            case .macro: return "宏按键"
            case .device: return "设备维护"
            }
        }
        var icon: String {
            switch self {
            case .lighting: return "light.max"
            case .dpi: return "scope"
            case .performance: return "bolt.horizontal"
            case .macro: return "keyboard"
            case .device: return "wrench.and.screwdriver"
            }
        }
    }

    @ObservedObject private var sync = AW558Sync.shared
    @State private var tab: Tab = .lighting
    @State private var settings: AW558ControlSettings
    @State private var statusLine: String = "就绪"
    @State private var statusOK: Bool = true
    @State private var log: [String] = []
    @State private var colorTarget: Int = 0
    @State private var macroButton: AW558Button = .forward
    @State private var macroScript: String = "KEY 04\nDELAY 120\nKEY 05"
    @State private var confirmReset = false
    @State private var capabilityRows: [AW558CapabilityRow] = []
    @State private var liveDPISlot: Int? = nil
    @State private var liveDPIDetail: String = "未读取"
    @State private var devicePresent: Bool = true
    @State private var keyWatchLines: [String] = []
    @State private var keyWatchSummary: String = ""
    @State private var keyWatchHint: String = ""
    @State private var keyWatchRunning = false
    @State private var mouseWatchLines: [String] = []
    @State private var mouseWatchSummary: String = ""
    @State private var mouseWatchRunning = false
    @State private var showAdvancedMacro = false
    @State private var remoteLoaded = false
    @State private var remoteLoading = false
    @State private var remotePushTask: DispatchWorkItem?
    @State private var remoteOnline = true
    @State private var remoteNeedsResend = false

    init(device: PeripheralDevice, remote: AW558RemoteTarget? = nil, onClose: (() -> Void)? = nil) {
        self.device = device
        self.remote = remote
        self.onClose = onClose
        if let remote, let cached = AW558ConsoleView.cachedRemote(remote) {
            _settings = State(initialValue: cached)
        } else {
            _settings = State(initialValue: AW558SettingsStore.load(vid: device.vendorID, pid: device.productID))
        }
        if remote == nil {
            AW558Sync.shared.attach(vid: device.vendorID, pid: device.productID, name: device.product)
        }
        switch ProcessInfo.processInfo.environment["ALIENMAC_AW558_TAB"]?.lowercased() {
        case "dpi": _tab = State(initialValue: .dpi)
        case "perf": _tab = State(initialValue: .performance)
        case "macro": _tab = State(initialValue: .macro)
        case "device": _tab = State(initialValue: .device)
        default: break
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let remote { remoteBanner(remote) }
            tabStrip
            Divider().opacity(0.3)
            ScrollView {
                content
                    .padding(.horizontal, 13)
                    .padding(.vertical, 12)
            }
            Divider().opacity(0.3)
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.98))
        .onChange(of: settings) { newValue in
            if remoteLoading { return }
            if remote != nil {
                scheduleRemotePush()
            } else {
                AW558SettingsStore.save(newValue.sanitized(), vid: device.vendorID, pid: device.productID)
                sync.update(from: newValue, vid: device.vendorID, pid: device.productID, name: device.product)
            }
        }
        .onReceive(sync.$revision.dropFirst()) { _ in
            guard remote == nil else { return }
            // 局域网对端改了参数：把面板同步过去（值相同就不动，避免回推）
            if sync.settings != settings { settings = sync.settings }
        }
        .onAppear {
            if let remote, !remoteLoaded { loadRemote(remote) }
            devicePresent = PeripheralLightSender.isPresent(vid: device.vendorID, pid: device.productID)
            // 面板一打开就静默读一次真实档位，省得用户以为高亮是配置值
            if remote == nil, devicePresent {
                let live = AW558Console.readActiveDPISlot(vid: device.vendorID, pid: device.productID)
                liveDPISlot = live.slot
                liveDPIDetail = live.detail
            }
        }
        .task(id: device.vidPid) {
            // 设备插拔只在本地看得到，远程面板不做这个轮询
            guard remote == nil else { return }
            while !Task.isCancelled {
                let now = PeripheralLightSender.isPresent(vid: device.vendorID, pid: device.productID)
                if now != devicePresent { devicePresent = now }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        .task(id: remote?.id) {
            guard let remote else { return }
            while !Task.isCancelled {
                await heartbeatRemote(remote)
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    // MARK: - 远程缓存

    static func cacheKey(_ remote: AW558RemoteTarget) -> String { "aw558.remote.\(remote.id)" }

    static func cachedRemote(_ remote: AW558RemoteTarget) -> AW558ControlSettings? {
        guard let data = UserDefaults.standard.data(forKey: cacheKey(remote)),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return AW558Sync.settings(from: obj)
    }

    private func storeRemoteCache(_ target: AW558RemoteTarget) {
        let payload = AW558Sync.payload(settings: settings.sanitized(), name: device.product)
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        UserDefaults.standard.set(data, forKey: Self.cacheKey(target))
    }

    // MARK: - 页头 / 导航 / 页脚

    private var header: some View {
        HStack(spacing: 9) {
            if onClose != nil {
                Button {
                    onClose?()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11 * AppTheme.fontScale, weight: .semibold))
                        .foregroundColor(.cyan)
                        .padding(6)
                        .background(Color.white.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help("返回外设列表")
            }

            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.cyan.opacity(0.14))
                Image(systemName: "computermouse")
                    .font(.system(size: 16 * AppTheme.fontScale, weight: .medium))
                    .foregroundColor(.cyan)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text("AW558 控制台")
                    .font(.system(size: 14 * AppTheme.fontScale, weight: .semibold))
                HStack(spacing: 6) {
                    if let remote {
                        Text("远程 · \(remote.name)")
                            .font(.system(size: 9.5 * AppTheme.fontScale, weight: .semibold))
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundColor(.orange)
                        HStack(spacing: 3) {
                            Circle()
                                .fill(remoteOnline ? Color.green : Color.orange)
                                .frame(width: 5, height: 5)
                            Text(remoteOnline ? "在线" : "离线")
                                .font(.system(size: 9 * AppTheme.fontScale))
                                .foregroundColor(remoteOnline ? .green : .orange)
                        }
                    }
                    Text(device.vidPid)
                        .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.secondary)
                    if let profile = PeripheralKnownGood.profile(vid: device.vendorID, pid: device.productID) {
                        Text("已验证 \(profile.channel)")
                            .font(.system(size: 9 * AppTheme.fontScale))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.green.opacity(0.16), in: Capsule())
                            .foregroundColor(.green)
                    }
                    Text("\(interfaceCount) 接口")
                        .font(.system(size: 9 * AppTheme.fontScale))
                        .foregroundColor(Color.secondary.opacity(0.65))
                }
            }

            Spacer(minLength: 0)

            Button {
                applyAll()
            } label: {
                Label(remote == nil ? "全套应用" : "发送到对端", systemImage: "arrow.down.circle.fill")
                    .font(.system(size: 10.5 * AppTheme.fontScale, weight: .medium))
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(Color.cyan.opacity(0.2), in: Capsule())
                    .foregroundColor(.cyan)
            }
            .buttonStyle(.plain)
            .help("按当前所有设置重发一遍：灯效 → DPI → 回报率/睡眠/开机 → 宏功能码")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func remoteBanner(_ remote: AW558RemoteTarget) -> some View {
        HStack(spacing: 7) {
            Image(systemName: remoteOnline ? "wifi" : "wifi.slash")
                .font(.system(size: 10 * AppTheme.fontScale, weight: .semibold))
                .foregroundColor(remoteOnline ? .orange : .yellow)
            Text(remoteOnline
                 ? "正在控制 \(remote.name)（\(remote.host):\(remote.port)）上的 AW558：改动实时发送过去并写进对方鼠标。宏序列只在本机生效。"
                 : "\(remote.name) 当前离线：界面先按上次读到的参数，改动会缓存，等它恢复后自动补发。")
                .font(.system(size: 10 * AppTheme.fontScale))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.08))
    }

    private var tabStrip: some View {
        HStack(spacing: 4) {
            ForEach(Tab.allCases) { item in
                Button {
                    tab = item
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: item.icon)
                            .font(.system(size: 9.5 * AppTheme.fontScale))
                        Text(item.title)
                            .font(.system(size: 10.5 * AppTheme.fontScale, weight: tab == item ? .medium : .regular))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(tab == item ? Color.cyan.opacity(0.16) : Color.white.opacity(0.04),
                                in: RoundedRectangle(cornerRadius: 6))
                    .foregroundColor(tab == item ? .cyan : Color.secondary.opacity(0.85))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusOK ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(statusLine)
                .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(statusOK ? Color.secondary : .orange)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button("复制日志") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(log.joined(separator: "\n"), forType: .string)
            }
            .buttonStyle(.plain)
            .font(.system(size: 10.5 * AppTheme.fontScale))
            .foregroundColor(.cyan)
            Button("清空") { log.removeAll() }
                .buttonStyle(.plain)
                .font(.system(size: 10.5 * AppTheme.fontScale))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.black.opacity(0.12))
    }

    // MARK: - 内容分页

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .lighting: lightingTab
        case .dpi: dpiTab
        case .performance: performanceTab
        case .macro: macroTab
        case .device: deviceTab
        }
    }

    private var lightingTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text("当前 \(settings.effect.title) · \(settings.brightness)% · #\(settings.color1)")
                    .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(Color.secondary.opacity(0.7))
                Spacer(minLength: 0)
                primaryButton("应用灯效", icon: "light.max") { applyLighting() }
                plainButton("关灯") { run("关灯") { AW558Console.blackout(vid: device.vendorID, pid: device.productID) } }
            }
            sectionCard(title: "官方灯效",
                        subtitle: "AW558 只有 1 个灯区；8 种模式与 AWCC 6 Guldan 一一对应") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 2), spacing: 7) {
                    ForEach(AW558Profile.Effect.allCases) { effect in
                        effectTile(effect)
                    }
                }
            }

            sectionCard(title: "颜色",
                        subtitle: "官方 12 预设色；渐变 Morph 需要两种颜色") {
                HStack(spacing: 14) {
                    if settings.effect.colorCount > 0 {
                        colorWell(title: "颜色 1", hex: $settings.color1, target: 0)
                    }
                    if settings.effect.colorCount > 1 {
                        colorWell(title: "颜色 2", hex: $settings.color2, target: 1)
                    }
                    if settings.effect.colorCount == 0 {
                        Text("该灯效由设备自走，不下发颜色")
                            .font(.system(size: 11 * AppTheme.fontScale))
                            .foregroundColor(Color.secondary.opacity(0.7))
                    }
                    Spacer(minLength: 0)
                    // 预览
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(previewGradient)
                        .frame(width: 96, height: 30)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.12)))
                        .help("颜色预览（不下发）")
                }

                HStack(spacing: 7) {
                    Text("预设")
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                    ForEach(0..<AW558Profile.presetColors.count, id: \.self) { i in
                        let item = AW558Profile.presetColors[i]
                        Button {
                            setColor(hex: String(item.0.dropFirst()), target: colorTarget)
                        } label: {
                            Circle()
                                .fill(Color(.sRGB, red: Double(item.1) / 255,
                                               green: Double(item.2) / 255,
                                               blue: Double(item.3) / 255, opacity: 1))
                                .frame(width: 22, height: 22)
                                .overlay(Circle().stroke(Color.white.opacity(isActivePreset(item) ? 0.85 : 0.18),
                                                         lineWidth: isActivePreset(item) ? 2 : 1))
                        }
                        .buttonStyle(.plain)
                        .help(item.0)
                    }
                    if settings.effect.colorCount > 1 {
                        Picker("", selection: $colorTarget) {
                            Text("→ 色1").tag(0)
                            Text("→ 色2").tag(1)
                        }
                        .labelsHidden()
                        .controlSize(.mini)
                        .frame(width: 62)
                    }
                }
            }

            sectionCard(title: "亮度与节奏",
                        subtitle: "亮度 0–100 步进 10；节奏 = 官方 High / Medium / Low") {
                HStack(spacing: 12) {
                    Text("亮度")
                        .font(.system(size: 11 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                    Slider(value: Binding(
                        get: { Double(settings.brightness) },
                        set: { settings.brightness = Int($0) }
                    ), in: 0...100, step: 10)
                    .frame(width: 260)
                    Text("\(settings.brightness)%")
                        .font(.system(size: 11 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.cyan)
                    ForEach([0, 30, 60, 100], id: \.self) { v in
                        Button("\(v)%") { settings.brightness = v }
                            .buttonStyle(.plain)
                            .font(.system(size: 10 * AppTheme.fontScale))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.white.opacity(0.08), in: Capsule())
                            .foregroundColor(.secondary)
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 12) {
                    Text("节奏")
                        .font(.system(size: 11 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                    Picker("", selection: $settings.tempo) {
                        ForEach(0..<3, id: \.self) { i in
                            Text(AW558Profile.tempoTitles[i]).tag(i)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 150)
                    .disabled(!settings.effect.usesTempo)
                    Text(settings.effect.usesTempo ? "当前灯效支持节奏" : "当前灯效没有节奏参数")
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundColor(Color.secondary.opacity(0.6))
                    Spacer(minLength: 0)
                }

                HStack(spacing: 10) {
                    primaryButton("应用灯效", icon: "light.max") { run("灯效") { AW558Console.applyLighting(settings, vid: device.vendorID, pid: device.productID) } }
                    plainButton("关灯（实验）") { run("关灯") { AW558Console.blackout(vid: device.vendorID, pid: device.productID) } }
                    Text("macOS 写入返回码不可信，灯是否变化以肉眼为准。")
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundColor(Color.secondary.opacity(0.55))
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var dpiTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("三档 DPI · X/Y \(settings.separateXY ? "分离" : "同值")")
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(Color.secondary.opacity(0.7))
                Text("设备实际：\(liveDPISlot.map { "第 \($0) 档" } ?? liveDPIDetail)")
                    .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(liveDPISlot == nil ? Color.secondary.opacity(0.6) : Color.cyan.opacity(0.85))
                Spacer(minLength: 0)
                plainButton("读取实际档位") {
                    let live = AW558Console.readActiveDPISlot(vid: device.vendorID, pid: device.productID)
                    liveDPISlot = live.slot
                    liveDPIDetail = live.detail
                    statusLine = live.slot.map { "设备当前第 \($0) 档" } ?? live.detail
                    statusOK = live.slot != nil
                }
                primaryButton("应用 DPI", icon: "scope") { applyDPI() }
            }
            sectionCard(title: "三档 DPI",
                        subtitle: "AW558 官方元数据只有 DPI_1…3（默认 800/1600/3200）；DPI4/5 是 Blackhand(AW958/959) 的档位，这里不参与下发") {
                ForEach(0..<5, id: \.self) { i in
                    let usable = i < settings.dpiSlotCount
                    HStack(spacing: 10) {
                        Toggle("", isOn: Binding(
                            get: { settings.dpiEnabled[i] },
                            set: { settings.dpiEnabled[i] = $0 }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .labelsHidden()
                        .frame(width: 30)
                        .disabled(i == 0 || !usable)
                        .help(i == 0 ? "官方 DPI1 固定启用" : (usable ? "这一档是否参与循环切换" : "AW558 无此档位"))

                        Text("DPI\(i + 1)")
                            .font(.system(size: 11.5 * AppTheme.fontScale,
                                          weight: liveDPISlot == i + 1 ? .bold : .medium))
                            .foregroundColor(liveDPISlot == i + 1 ? Color.cyan : .primary)
                            .frame(width: 46, alignment: .leading)

                        if liveDPISlot == i + 1 {
                            Text("当前")
                                .font(.system(size: 9 * AppTheme.fontScale, weight: .semibold))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Color.cyan.opacity(0.18), in: Capsule())
                                .foregroundColor(Color.cyan)
                        }

                        TextField("", value: Binding(
                            get: { settings.dpiValues[i] },
                            set: { settings.dpiValues[i] = $0 }
                        ), format: .number)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11 * AppTheme.fontScale, design: .monospaced))
                        .frame(width: 70)
                        .disabled(!usable)

                        Stepper("", value: Binding(
                            get: { settings.dpiValues[i] },
                            set: { settings.dpiValues[i] = $0 }
                        ), in: 200...12000, step: 100)
                        .labelsHidden()
                        .controlSize(.mini)
                        .disabled(!usable)

                        if settings.separateXY {
                            Text("Y")
                                .font(.system(size: 10 * AppTheme.fontScale))
                                .foregroundColor(.secondary)
                            TextField("", value: Binding(
                                get: { settings.dpiYValues[i] },
                                set: { settings.dpiYValues[i] = $0 }
                            ), format: .number)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11 * AppTheme.fontScale, design: .monospaced))
                            .frame(width: 70)
                        }

                        Text("码 \(AW558Profile.dpiCode(settings.dpiValues[i]))")
                            .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(Color.cyan.opacity(usable ? 0.75 : 0.3))

                        if !usable {
                            Text("Blackhand 专属")
                                .font(.system(size: 9.5 * AppTheme.fontScale))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.14), in: Capsule())
                                .foregroundColor(.secondary)
                        }

                        if AW558Profile.dpiExceedsTable(settings.dpiValues[i]) {
                            Text("超出码表")
                                .font(.system(size: 9.5 * AppTheme.fontScale))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Color.orange.opacity(0.16), in: Capsule())
                                .foregroundColor(.orange)
                        }

                        Spacer(minLength: 0)

                        ForEach([800, 1600, 3200], id: \.self) { v in
                            if settings.dpiValues[i] != v {
                                Button("\(v)") { settings.dpiValues[i] = v }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 9.5 * AppTheme.fontScale))
                                    .foregroundColor(Color.secondary.opacity(0.7))
                            }
                        }
                    }
                    if i < 4 { Divider().opacity(0.2) }
                }
            }

            sectionCard(title: "X / Y 分离",
                        subtitle: "官方 SeparateXYValues；关闭时两轴取同一个 DPI") {
                HStack(spacing: 12) {
                    Toggle("X / Y 分别设置", isOn: $settings.separateXY)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.system(size: 11 * AppTheme.fontScale))
                    if settings.separateXY {
                        Button("Y 跟随 X") {
                            settings.dpiYValues = settings.dpiValues
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(.cyan)
                    }
                    Spacer(minLength: 0)
                    primaryButton("应用 DPI", icon: "scope") { applyDPI() }
                }
            }
        }
    }

    private var performanceTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionCard(title: "回报率",
                        subtitle: "官方 1–8 ms 八档；数值越小上报越密") {
                Picker("", selection: $settings.reportRateIndex) {
                    ForEach(0..<8, id: \.self) { i in
                        Text("\(i + 1) ms").tag(i)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            sectionCard(title: "睡眠计时器",
                        subtitle: "闲置到点后按所选方式处理灯光；官方 0–6 档") {
                HStack(spacing: 12) {
                    Picker("", selection: $settings.sleepTimerIndex) {
                        Text("关闭").tag(0)
                        ForEach(1..<7, id: \.self) { i in
                            Text(["", "10", "15", "30", "45", "60", "90"][i] + " 分").tag(i)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 100)

                    Picker("", selection: $settings.sleepBreathing) {
                        Text("熄灭").tag(false)
                        Text("呼吸").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 150)
                    .disabled(settings.sleepTimerIndex == 0)

                    Text(settings.sleepTimerIndex == 0 ? "关闭后不进入睡眠灯效" : "到点后按所选方式处理灯光")
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundColor(Color.secondary.opacity(0.6))
                    Spacer(minLength: 0)
                }
            }

            sectionCard(title: "开机灯效",
                        subtitle: "上电 / 唤醒时的一次性灯效（官方 WelcomeMode 三态）") {
                Picker("", selection: $settings.welcomeMode) {
                    Text("光谱 Spectrum").tag(0)
                    Text("关闭").tag(1)
                    Text("保持固件默认").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 340)
            }

            sectionCard(title: "macOS 系统项",
                        subtitle: "这些不写设备，走系统 API / 系统设置") {
                VStack(alignment: .leading, spacing: 5) {
                    systemRow("鼠标加速", detail: "系统设置 › 鼠标 › 指针速度与加速")
                    systemRow("左右键互换", detail: "系统设置 › 鼠标 › 主按钮")
                    systemRow("双击速度 / 滚动速度", detail: "系统设置 › 鼠标 / 辅助功能")
                    systemRow("倾斜滚轮", detail: "AW558 固件不声明，官方界面同样不提供")
                }
            }

            HStack {
                primaryButton("应用性能与省电", icon: "bolt.horizontal") { applyPerformance() }
                Spacer(minLength: 0)
            }
        }
    }

    private var macroTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("13 键功能码 · 模式键 M1/M2")
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(Color.secondary.opacity(0.7))
                Spacer(minLength: 0)
                primaryButton("下发功能码", icon: "keyboard") { applyMacroSwitch() }
            }
            sectionCard(title: "模式键 M1 / M2",
                        subtitle: "官方 NumberOfModes=1；M1 落在 button 3（前进键），M2 落在 button 4（后退键）") {
                HStack(spacing: 10) {
                    macroModeChip("M1", button: .forward)
                    macroModeChip("M2", button: .backward)
                    Spacer(minLength: 0)
                    plainButton("读按键状态（需输入监控）") {
                        run("按键状态") { AW558Console.readButtonStatus(vid: device.vendorID, pid: device.productID) }
                    }
                }
            }

            sectionCard(title: "13 键功能码",
                        subtitle: "默认 = 官方行为；厂商模式 = 交给宏库；狙击键 = 临时降 DPI。按住重复官方不支持") {
                VStack(spacing: 0) {
                    ForEach(AW558Button.allCases) { button in
                        HStack(spacing: 8) {
                            Text(button.title)
                                .font(.system(size: 11 * AppTheme.fontScale))
                                .frame(width: 62, alignment: .leading)
                            Picker("", selection: Binding(
                                get: { settings.macroSwitch[button.rawValue] },
                                set: { settings.macroSwitch[button.rawValue] = $0 }
                            )) {
                                ForEach(AW558MacroSwitch.allCases, id: \.rawValue) { item in
                                    Text(item.title).tag(item.rawValue)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 100)
                            Text(AW558MacroSwitch(rawValue: settings.macroSwitch[button.rawValue])?.note ?? "")
                                .font(.system(size: 9.5 * AppTheme.fontScale))
                                .foregroundColor(Color.secondary.opacity(0.55))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 2)
                        if button != AW558Button.allCases.last { Divider().opacity(0.15) }
                    }
                }

                HStack(spacing: 10) {
                    primaryButton("下发功能码", icon: "keyboard") { applyMacroSwitch() }
                    Text("只发 21/0（13 个 switchCode），不会改动已存宏序列。")
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundColor(Color.secondary.opacity(0.55))
                    Spacer(minLength: 0)
                }
            }

            sectionCard(title: "宏序列（高级）",
                        subtitle: "33/0 分帧下发；KEY 为 HID 用法码，DELAY 以 50 ms 为单位") {
                DisclosureGroup(isExpanded: $showAdvancedMacro) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Text("写到")
                                .font(.system(size: 10.5 * AppTheme.fontScale))
                                .foregroundColor(.secondary)
                            Picker("", selection: $macroButton) {
                                ForEach(AW558Button.allCases) { b in
                                    Text(b.title).tag(b)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 110)
                            Text("例：KEY 04 → DELAY 120 → KEY 05")
                                .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                                .foregroundColor(Color.secondary.opacity(0.6))
                            Spacer(minLength: 0)
                        }
                        TextEditor(text: $macroScript)
                            .font(.system(size: 11 * AppTheme.fontScale, design: .monospaced))
                            .frame(height: 96)
                            .padding(6)
                            .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
                        HStack(spacing: 10) {
                            primaryButton("下发宏序列", icon: "play.fill") { applyMacroSequence() }
                            Text("会覆盖该键原有宏；官方只允许 button 3…10 落宏。")
                                .font(.system(size: 10 * AppTheme.fontScale))
                                .foregroundColor(Color.secondary.opacity(0.55))
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(.top, 8)
                } label: {
                    Text("展开宏序列编辑器")
                        .font(.system(size: 11 * AppTheme.fontScale))
                        .foregroundColor(.cyan)
                }
            }
        }
    }

    private var deviceTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionCard(title: "设备信息",
                        subtitle: "只读；固件版本 AW558 回包恒为 0000h，官方即显示「已是最新」") {
                HStack(spacing: 6) {
                    Circle()
                        .fill(devicePresent ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 7, height: 7)
                    Text(devicePresent ? "在线 · 已枚举到 \(device.vidPid)" : "未连接 · 总线上没有 \(device.vidPid)")
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(devicePresent ? Color.green.opacity(0.85) : .secondary)
                    Spacer(minLength: 0)
                }
                .padding(.bottom, 4)
                infoRow("型号", value: "AW558 · 0x00A5_Guldan")
                infoRow("VID / PID", value: device.vidPid)
                infoRow("灯区", value: "Mouse Top · LED 1 · 单区")
                infoRow("固件", value: "0000h（已是最新）")
                infoRow("宏能力", value: "SupportedActions=31 · 13 键 · Delay 0–1000 ms")
                infoRow("不支持", value: "LOD / 表面校准 / 按住重复")
            }

            sectionCard(title: "按键标志学习",
                        subtitle: "17/00 回包的 payload[0] 实测 12000 点恒为 01（20 ms 间隔、按键全程无变化），该字节不承载按键状态；此处保留复测") {
                HStack(spacing: 10) {
                    primaryButton(keyWatchRunning ? "学习中…" : "开始学习（18 秒 · 20 ms）", icon: "hand.tap") {
                        guard remote == nil else {
                            statusLine = "按键学习只在本机执行（对端不采样）"
                            statusOK = false
                            return
                        }
                        guard !keyWatchRunning else { return }
                        keyWatchRunning = true
                        keyWatchLines = []
                        keyWatchSummary = "采样中…"
                        keyWatchHint = "现在开始按键：左/右/中/前进/后退/Game1–4/Game9/Game10/左右倾"
                        Task {
                            let watch = await AW558Console.watchButtonFlagsAsync(
                                vid: device.vendorID, pid: device.productID,
                                samples: 900, interval: 0.02) { snapshot in
                                    keyWatchSummary = snapshot.summary()
                                }
                            keyWatchLines = watch.table()
                            keyWatchSummary = watch.summary()
                            keyWatchHint = watch.hint()
                            keyWatchRunning = false
                            statusOK = !watch.isEmpty
                            statusLine = "按键学习完成 · \(watch.summary())"
                            log.append("按键学习 · \(watch.summary())")
                            if log.count > 40 { log.removeFirst(log.count - 40) }
                        }
                    }
                    if !keyWatchSummary.isEmpty {
                        Text(keyWatchSummary)
                            .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(Color.secondary.opacity(0.75))
                    }
                    Spacer(minLength: 0)
                }
                if !keyWatchLines.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(keyWatchLines, id: \.self) { line in
                            Text(line)
                                .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                                .foregroundColor(Color.cyan.opacity(0.8))
                        }
                    }
                }
                if !keyWatchHint.isEmpty {
                    Text(keyWatchHint)
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundColor(Color.secondary.opacity(0.6))
                }
                Text("只采样不写设备；同一取值反复出现说明这个字节与按键无关，映射需要另找证据。")
                    .font(.system(size: 9.5 * AppTheme.fontScale))
                    .foregroundColor(Color.secondary.opacity(0.45))
            }

            sectionCard(title: "按键通道（标准 HID）",
                        subtitle: "按键真正的出处：标准鼠标接口的按键位图。首次使用需在 系统设置 › 隐私与安全性 › 输入监控 勾选 AlienMAC") {
                HStack(spacing: 10) {
                    primaryButton(mouseWatchRunning ? "监听中…" : "监听 10 秒", icon: "cursorarrow.click") {
                        guard remote == nil else {
                            statusLine = "按键监听只在本机执行（对端不采样）"
                            statusOK = false
                            return
                        }
                        guard !mouseWatchRunning else { return }
                        mouseWatchRunning = true
                        mouseWatchLines = []
                        mouseWatchSummary = "监听中…（现在按左/右/中键和侧键）"
                        Task {
                            let watch = await AW558Console.watchMouseButtonsAsync(
                                seconds: 10, vid: device.vendorID, pid: device.productID) { result in
                                    mouseWatchSummary = result.summary()
                                }
                            mouseWatchLines = watch.table()
                            mouseWatchSummary = watch.summary()
                            mouseWatchRunning = false
                            statusOK = !watch.pressedMasks.isEmpty
                            statusLine = watch.summary()
                            log.append("按键监听 · \(watch.summary())")
                            if log.count > 40 { log.removeFirst(log.count - 40) }
                        }
                    }
                    if !mouseWatchSummary.isEmpty {
                        Text(mouseWatchSummary)
                            .font(.system(size: 10 * AppTheme.fontScale))
                            .foregroundColor(isPermissionError(mouseWatchSummary) ? Color.orange.opacity(0.9) : Color.secondary.opacity(0.75))
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                if !mouseWatchLines.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(mouseWatchLines, id: \.self) { line in
                            Text(line)
                                .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                                .foregroundColor(Color.cyan.opacity(0.8))
                        }
                    }
                }
                if isPermissionError(mouseWatchSummary) {
                    Text("打不开不是设备问题：系统拒绝了 HID 读取。到 系统设置 › 隐私与安全性 › 输入监控 勾选 AlienMAC，然后重启 App 再试。")
                        .font(.system(size: 9.5 * AppTheme.fontScale))
                        .foregroundColor(.orange.opacity(0.85))
                }
            }

            sectionCard(title: "能力体检",
                        subtitle: "四条只读命令跑一遍，41 = 支持、E0 = 设备不支持（不是读失败）；不改任何设备状态") {
                HStack(spacing: 10) {
                    primaryButton("开始体检", icon: "stethoscope") {
                        if remote != nil {
                            statusLine = "体检只在本机执行（对端不跑只读探测）"
                            statusOK = false
                            return
                        }
                        let result = AW558Console.probeCapabilities(vid: device.vendorID, pid: device.productID)
                        capabilityRows = result.rows
                        log.append(contentsOf: result.lines)
                        if log.count > 40 { log.removeFirst(log.count - 40) }
                        let supported = result.rows.filter { $0.status == .supported }.count
                        statusOK = supported > 0
                        statusLine = AW558Capability.summary(result.rows)
                    }
                    plainButton("复制状态快照") {
                        let text = AW558Console.snapshotText(
                            vid: device.vendorID, pid: device.productID,
                            settings: settings,
                            capabilitySummary: capabilityRows.isEmpty ? "未体检" : AW558Capability.summary(capabilityRows))
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        log.append("状态快照已复制（\(text.split(separator: "\n").count) 行）")
                        if log.count > 40 { log.removeFirst(log.count - 40) }
                        statusOK = devicePresent
                        statusLine = devicePresent ? "状态快照已复制到剪贴板" : "快照已复制，但设备未连接"
                    }
                    if !capabilityRows.isEmpty {
                        Text(AW558Capability.summary(capabilityRows))
                            .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(Color.secondary.opacity(0.75))
                    }
                    Spacer(minLength: 0)
                }

                if capabilityRows.isEmpty {
                    Text("点「开始体检」读取设备实际支持的命令；结果只反映这只鼠标，不写配置。")
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundColor(Color.secondary.opacity(0.55))
                } else {
                    VStack(spacing: 0) {
                        ForEach(capabilityRows) { row in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: row.status.symbol)
                                    .font(.system(size: 10 * AppTheme.fontScale))
                                    .foregroundColor(capabilityColor(row.status))
                                    .frame(width: 14)
                                Text(row.name)
                                    .font(.system(size: 11 * AppTheme.fontScale))
                                    .frame(width: 104, alignment: .leading)
                                Text(row.commandText)
                                    .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                                    .foregroundColor(Color.secondary.opacity(0.6))
                                    .frame(width: 52, alignment: .leading)
                                Text(row.status.title)
                                    .font(.system(size: 9.5 * AppTheme.fontScale, weight: .medium))
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(capabilityColor(row.status).opacity(0.16), in: Capsule())
                                    .foregroundColor(capabilityColor(row.status))
                                Text(row.detail)
                                    .font(.system(size: 9.5 * AppTheme.fontScale))
                                    .foregroundColor(Color.secondary.opacity(0.6))
                                    .lineLimit(2)
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 3)
                            if row.id != capabilityRows.last?.id { Divider().opacity(0.15) }
                        }
                    }
                }
            }

            sectionCard(title: "诊断",
                        subtitle: "走中断 IN 回调（AWCC 同款通道），需要输入监控权限；E0 表示设备不支持该命令，不是读取失败") {
                HStack(spacing: 10) {
                    plainButton("读传感器参数（20/2）") {
                        run("传感器参数") { AW558Console.readSensorParams(vid: device.vendorID, pid: device.productID) }
                    }
                    plainButton("读按键状态（23/0）") {
                        run("按键状态") { AW558Console.readButtonStatus(vid: device.vendorID, pid: device.productID) }
                    }
                    plainButton("读宏 前进键（33/1）") {
                        run("读宏") {
                            AW558Console.readMacroKey(buttonId: AW558Button.forward.rawValue,
                                                      vid: device.vendorID, pid: device.productID)
                        }
                    }
                    plainButton("表面校准（20/0）") {
                        run("表面校准") { AW558Console.calibrate(vid: device.vendorID, pid: device.productID) }
                    }
                    Spacer(minLength: 0)
                }
            }

            sectionCard(title: "恢复出厂",
                        subtitle: "16/0 payload \"Reset\"：设备端灯效、DPI、回报率、宏全部回到官方默认") {
                HStack(spacing: 10) {
                    Button {
                        confirmReset.toggle()
                    } label: {
                        Label("恢复出厂设置", systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11 * AppTheme.fontScale, weight: .medium))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Color.red.opacity(0.18), in: Capsule())
                            .foregroundColor(.red)
                    }
                    .buttonStyle(.plain)
                    Text("会同时清掉本机存的这只鼠标的配置")
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundColor(Color.secondary.opacity(0.55))
                    Spacer(minLength: 0)
                }

                if confirmReset {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("确认恢复出厂？设备与本机这只 AW558 的配置都会被清空，不能撤销。")
                            .font(.system(size: 10.5 * AppTheme.fontScale))
                            .foregroundColor(.red.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 10) {
                            Button("确认恢复") {
                                run("恢复出厂") { AW558Console.factoryReset(vid: device.vendorID, pid: device.productID) }
                                settings = AW558ControlSettings()
                                confirmReset = false
                                statusLine = "已恢复出厂；界面数值同步回官方默认"
                                statusOK = true
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5 * AppTheme.fontScale, weight: .medium))
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(Color.red.opacity(0.25), in: Capsule())
                            .foregroundColor(.red)
                            Button("取消") { confirmReset = false }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5 * AppTheme.fontScale))
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                }
            }
        }
    }

    // MARK: - 组件

    private func sectionCard<Content: View>(title: String, subtitle: String,
                                            @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(Color.secondary.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
            }
            content()
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .stroke(Color.white.opacity(0.06), lineWidth: 1))
    }

    private func effectTile(_ effect: AW558Profile.Effect) -> some View {
        let selected = settings.effectRaw == effect.rawValue
        return Button {
            settings.effectRaw = effect.rawValue
            if effect.colorCount == 2 && settings.color2 == "F000F0" { settings.color2 = "0000FF" }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: icon(for: effect))
                        .font(.system(size: 13 * AppTheme.fontScale))
                        .foregroundColor(selected ? .cyan : Color.secondary.opacity(0.8))
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11 * AppTheme.fontScale))
                            .foregroundColor(.cyan)
                    }
                }
                Text(effect.title)
                    .font(.system(size: 11.5 * AppTheme.fontScale, weight: .medium))
                    .lineLimit(1)
                Text(effect.colorCount == 0 ? "设备自走" : (effect.colorCount == 1 ? "1 色" : "2 色"))
                    .font(.system(size: 9.5 * AppTheme.fontScale))
                    .foregroundColor(Color.secondary.opacity(0.6))
            }
            .padding(.horizontal, 8).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.cyan.opacity(0.12) : Color.white.opacity(0.04),
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .stroke(selected ? Color.cyan.opacity(0.6) : Color.white.opacity(0.05), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(effect.usesTempo ? "支持节奏" : "没有节奏参数")
    }

    private func icon(for effect: AW558Profile.Effect) -> String {
        switch effect {
        case .morph: return "circle.leeward.half.circle"
        case .pulse: return "waveform.path.ecg"
        case .color: return "circle.fill"
        case .breathing: return "wind"
        case .spectrum: return "rainbow"
        case .fireworks: return "sparkles"
        case .defaultBlue: return "snowflake"
        case .rotary: return "arrow.triangle.2.circlepath"
        }
    }

    private func colorWell(title: String, hex: Binding<String>, target: Int) -> some View {
        let rgb = AW558Profile.rgb(hex.wrappedValue)
        return HStack(spacing: 8) {
            ColorPicker("", selection: Binding(
                get: { Color(.sRGB, red: Double(rgb.0) / 255,
                               green: Double(rgb.1) / 255,
                               blue: Double(rgb.2) / 255, opacity: 1) },
                set: { newValue in
                    let ns = NSColor(newValue).usingColorSpace(.sRGB) ?? .white
                    hex.wrappedValue = String(format: "%02X%02X%02X",
                                              Int(round(ns.redComponent * 255)),
                                              Int(round(ns.greenComponent * 255)),
                                              Int(round(ns.blueComponent * 255)))
                }
            ), supportsOpacity: false)
            .labelsHidden()
            .frame(width: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 10 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                Text("#\(hex.wrappedValue)")
                    .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(Color.cyan.opacity(0.8))
            }
            if settings.effect.colorCount > 1 {
                Button {
                    colorTarget = target
                } label: {
                    Circle()
                        .stroke(colorTarget == target ? Color.cyan : Color.clear, lineWidth: 2)
                        .frame(width: 8, height: 8)
                }
                .buttonStyle(.plain)
                .help("预设色应用到这一路")
            }
        }
    }

    private var previewGradient: LinearGradient {
        let c1 = AW558Profile.rgb(settings.color1)
        let c2 = settings.effect.colorCount > 1 ? AW558Profile.rgb(settings.color2) : c1
        let k = Double(settings.brightness) / 100.0
        return LinearGradient(
            colors: [Color(.sRGB, red: Double(c1.0) / 255 * k, green: Double(c1.1) / 255 * k,
                           blue: Double(c1.2) / 255 * k, opacity: 1),
                     Color(.sRGB, red: Double(c2.0) / 255 * k, green: Double(c2.1) / 255 * k,
                           blue: Double(c2.2) / 255 * k, opacity: 1)],
            startPoint: .leading, endPoint: .trailing)
    }

    private func isActivePreset(_ item: (String, Int, Int, Int)) -> Bool {
        let hex = settings.effect.colorCount > 1 && colorTarget == 1 ? settings.color2 : settings.color1
        return hex.uppercased() == String(item.0.dropFirst()).uppercased()
    }

    private func setColor(hex: String, target: Int) {
        if target == 1 && settings.effect.colorCount > 1 {
            settings.color2 = hex
        } else {
            settings.color1 = hex
        }
    }

    private func macroModeChip(_ label: String, button: AW558Button) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 11 * AppTheme.fontScale, weight: .semibold, design: .monospaced))
                .foregroundColor(.cyan)
            Text("→ \(button.title)（button \(button.rawValue)）")
                .font(.system(size: 10.5 * AppTheme.fontScale))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(Color.white.opacity(0.06), in: Capsule())
    }

    private func systemRow(_ title: String, detail: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "gearshape")
                .font(.system(size: 9.5 * AppTheme.fontScale))
                .foregroundColor(Color.secondary.opacity(0.5))
            Text(title)
                .font(.system(size: 11 * AppTheme.fontScale))
            Text(detail)
                .font(.system(size: 10 * AppTheme.fontScale))
                .foregroundColor(Color.secondary.opacity(0.6))
            Spacer(minLength: 0)
        }
    }

    /// 权限类失败与设备类失败分开显示
    private func isPermissionError(_ text: String) -> Bool {
        text.contains("权限") || text.contains("E00002E2") || text.contains("打不开")
    }

    private func capabilityColor(_ status: AW558CapabilityStatus) -> Color {
        switch status {
        case .supported: return .green
        case .unsupported: return .secondary
        case .failed: return .orange
        case .noReply: return .yellow
        case .notConnected: return Color.secondary.opacity(0.7)
        }
    }

    private func infoRow(_ title: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(title)
                .font(.system(size: 11 * AppTheme.fontScale))
                .foregroundColor(.secondary)
                .frame(width: 72, alignment: .leading)
            Text(value)
                .font(.system(size: 11 * AppTheme.fontScale, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func primaryButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 11.5 * AppTheme.fontScale, weight: .medium))
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Color.cyan.opacity(0.18), in: Capsule())
                .foregroundColor(.cyan)
        }
        .buttonStyle(.plain)
    }

    private func plainButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11 * AppTheme.fontScale))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Color.white.opacity(0.07), in: Capsule())
                .foregroundColor(.secondary)
        }
        .buttonStyle(.plain)
    }

    private var interfaceCount: Int {
        PeripheralMonitor.shared.devices.filter { $0.vidPid == device.vidPid }.count
    }

    // MARK: - 远程控制（局域网）

    private func loadRemote(_ remote: AW558RemoteTarget) {
        remoteLoaded = true
        guard let url = URL(string: "http://\(remote.host):\(remote.port)/api/state") else { return }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            guard let data,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let aw = obj["aw558"] as? [String: Any] else {
                DispatchQueue.main.async {
                    remoteOnline = false
                    statusOK = false
                    if ProcessInfo.processInfo.environment["ALIENMAC_AW558_PUSH"] == "1" {
                        // 取证：对端离线时先改一组参数，验证恢复后自动补发
                        var draft = Self.cachedRemote(remote) ?? settings
                        draft.color1 = "00FF88"
                        draft.brightness = 60
                        remoteLoading = true
                        settings = draft
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { remoteLoading = false }
                        storeRemoteCache(remote)
                        remoteNeedsResend = true
                        statusLine = "读取 \(remote.name) 的鼠标参数失败（已缓存自检改动，等恢复后补发）"
                        return
                    }
                    statusLine = "读取 \(remote.name) 的鼠标参数失败（先用上次缓存）"
                }
                return
            }
            let parsed = AW558Sync.settings(from: aw)
            DispatchQueue.main.async {
                // 首次铺参数会触发 onChange：先挡住，避免刚进门就把同款参数回推一遍（会白写好几十帧）
                remoteLoading = true
                settings = parsed
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { remoteLoading = false }
                statusOK = true
                remoteOnline = true
                storeRemoteCache(remote)
                statusLine = "已读取 \(remote.name) 当前参数"
                log.append("远程目标 \(remote.name) · DPI \(parsed.dpiValues.first ?? 0) · \(parsed.brightness)%")
                if ProcessInfo.processInfo.environment["ALIENMAC_AW558_PUSH"] == "1" {
                    // 取证：读完立刻推一组固定参数，验证「界面 → 对端 → 鼠标」整条链路
                    settings.color1 = "00FF88"
                    settings.brightness = 60
                    pushRemote(label: "自检")
                }
            }
        }.resume()
    }

    /// 每 5 秒探一次对端：维持在线标记，恢复后把缓存的改动补发
    private func heartbeatRemote(_ remote: AW558RemoteTarget) async {
        guard let url = URL(string: "http://\(remote.host):\(remote.port)/api/state") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  obj["aw558"] is [String: Any] else {
                throw URLError(.badServerResponse)
            }
            await MainActor.run {
                if !remoteOnline {
                    statusOK = true
                    statusLine = "已重新连上 \(remote.name)"
                    log.append("重连 \(remote.name) · 恢复下发")
                }
                remoteOnline = true
                if remoteNeedsResend {
                    remoteNeedsResend = false
                    pushRemote(label: "重连补发")
                }
            }
        } catch {
            await MainActor.run {
                if remoteOnline {
                    statusOK = false
                    statusLine = "\(remote.name) 离线，改动会缓存并在恢复后补发"
                    log.append("离线 \(remote.name) · \(error.localizedDescription)")
                }
                remoteOnline = false
            }
        }
    }

    /// 改动合并 250ms 再发，避免拖滑杆时刷一屏请求
    private func scheduleRemotePush() {
        remotePushTask?.cancel()
        let item = DispatchWorkItem { pushRemote(label: nil) }
        remotePushTask = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    private func pushRemote(label: String?) {
        guard let remote else { return }
        let clean = settings.sanitized()
        let body: [String: Any] = [
            "type": "sync",
            "aw558": AW558Sync.payload(settings: clean, name: device.product)
        ]
        guard let url = URL(string: "http://\(remote.host):\(remote.port)/api/peer"),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        request.timeoutInterval = 3
        URLSession.shared.dataTask(with: request) { _, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                if let error {
                    remoteOnline = false
                    remoteNeedsResend = true
                    statusOK = false
                    statusLine = "发送到 \(remote.name) 失败：\(error.localizedDescription)（缓存，恢复后补发）"
                } else if code == 403 {
                    remoteNeedsResend = true
                    statusOK = false
                    statusLine = "\(remote.name) 关了「允许被控」（缓存，恢复后补发）"
                } else {
                    remoteOnline = true
                    remoteNeedsResend = false
                    storeRemoteCache(remote)
                    statusOK = true
                    let prefix = label.map { "\($0) · " } ?? ""
                    statusLine = "\(prefix)已发送 \(remote.name) · DPI \(clean.dpiValues.first ?? 0) · \(clean.brightness)%"
                }
            }
        }.resume()
    }

    // MARK: - 动作

    private func run(_ label: String, _ work: () -> AW558Console.Report) {
        let report = work()
        append(report, label: label)
    }

    private func append(_ report: AW558Console.Report, label: String) {
        log.append(contentsOf: report.lines)
        if log.count > 40 { log.removeFirst(log.count - 40) }
        statusOK = report.ok
        statusLine = "\(label) · " + (report.lines.last ?? (report.ok ? "完成" : "失败"))
        AW558SettingsStore.save(settings, vid: device.vendorID, pid: device.productID)
    }

    private func applyLighting() {
        if remote != nil { pushRemote(label: "灯效"); return }
        run("灯效") { AW558Console.applyLighting(settings, vid: device.vendorID, pid: device.productID) }
    }

    private func applyDPI() {
        if remote != nil { pushRemote(label: "DPI"); return }
        run("DPI") { AW558Console.applyDPI(settings, vid: device.vendorID, pid: device.productID) }
    }

    private func applyPerformance() {
        if remote != nil { pushRemote(label: "性能与省电"); return }
        run("性能与省电") { AW558Console.applyPerformance(settings, vid: device.vendorID, pid: device.productID) }
    }

    private func applyMacroSwitch() {
        if remote != nil {
            statusOK = false
            statusLine = "远程模式不传宏功能码，插到本机再改"
            return
        }
        run("宏功能码") { AW558Console.applyMacroSwitchCodes(settings, vid: device.vendorID, pid: device.productID) }
    }

    private func applyMacroSequence() {
        let steps = AW558ControlSettings.parseMacro(macroScript)
        guard !steps.isEmpty else {
            statusLine = "宏脚本没有可识别的步骤"
            statusOK = false
            return
        }
        run("宏序列") {
            AW558Console.applyMacroSequence(buttonId: macroButton.rawValue, steps: steps,
                                            vid: device.vendorID, pid: device.productID)
        }
        settings.macroSequences[macroButton.rawValue] = steps
    }

    private func applyAll() {
        if remote != nil { pushRemote(label: "全套"); return }
        run("全套应用") { AW558Console.applyAll(settings, vid: device.vendorID, pid: device.productID) }
    }

    private func resetToOfficialDefaults() {
        settings = AW558ControlSettings()
        statusLine = "界面已回到官方默认（尚未下发）"
        statusOK = true
    }
}
