//
//  PeripheralPanel.swift
//  AlienMAC
//
//  外设 V8 面板：识别 Alienware / Dell HID 设备，抓取宏键按键
//

import SwiftUI

/// 试发用的预设色块
private struct MousePreset: Identifiable {
    let name: String
    let r: Int
    let g: Int
    let b: Int
    var id: String { name }
    var color: Color {
        Color(.sRGB, red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255, opacity: 1)
    }
    static let all: [MousePreset] = [
        MousePreset(name: "青", r: 0, g: 210, b: 255),
        MousePreset(name: "琥珀", r: 255, g: 96, b: 0),
        MousePreset(name: "红", r: 255, g: 40, b: 60),
        MousePreset(name: "绿", r: 60, g: 220, b: 120)
    ]
}

struct PeripheralPanel: View {
    @ObservedObject private var monitor = PeripheralMonitor.shared
    @ObservedObject private var viewModel = LightingViewModel.shared
    @ObservedObject private var overrides = PeripheralOverridesStore.shared
    @ObservedObject private var lan = LanPeerService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var bindSlot: String = "m1"
    enum PanelMode { case devices, catalog, debug }
    enum StartPage { case console, debug }
    private let startPage: StartPage
    @State private var mode: PanelMode = .devices

    init(startPage: StartPage = .console) {
        self.startPage = startPage
    }
    @State private var receipts: [String] = []
    @State private var receiptDevice: String = ""
    @State private var autoAppliedNote: String = ""
    @AppStorage("peripheralAutoApply") private var autoApplyEnabled: Bool = true
    @AppStorage("peripheralCyclePreset") private var cyclePreset: String = MouseCyclePlan.Preset.four.rawValue
    @AppStorage("peripheralCycleCustom") private var cycleCustom: String = ""
    @AppStorage("peripheralCycleInterval") private var cycleInterval: Double = 2.5
    @AppStorage("peripheralCycleRounds") private var cycleRounds: Int = 1
    @AppStorage(PeripheralMouseRestore.autoKey) private var mouseAutoRestore: Bool = true
    @AppStorage("peripheralMouseBrightness") private var mouseBrightness: Double = 100
    @State private var mousePickColor: Color = Color(.sRGB, red: 0, green: 0.82, blue: 1, opacity: 1)
    @State private var mouseColor2: Color = Color(.sRGB, red: 0.94, green: 0, blue: 0.94, opacity: 1)
    @State private var mouseEffect: AW558Profile.Effect = .color
    @State private var mouseTempo: Int = 2
    @State private var dpiValues: [Double] = [800, 1600, 3200]
    @State private var dpiOn: [Bool] = [true, true, true]
    @State private var reportRateIndex: Int = 0
    @State private var sleepIndex: Int = 0
    @State private var consoleTarget: PeripheralDevice?
    @State private var consoleRemote: AW558RemoteTarget?
    @State private var remoteDevice: PeripheralDevice?
    /// HID LampArray（Usage Page 0x59）探测结果：AWCC 6.x 不给外设灯区 JSON，只能走这条路拿官方灯珠名
    @State private var lampDevices: [LampArrayDeviceInfo] = []
    @State private var lampScanned = false
    @State private var lampScanNote = ""

    var body: some View {
        VStack(spacing: 0) {
            if mode == .devices {
                deviceConsolePage
            } else {
                debugPage
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onChange(of: monitor.devices.count) { _ in applyProfiles(); autoOpenAW558IfNeeded() }
        .onAppear {
            if startPage == .debug { mode = .debug }
            monitor.refresh()
            applyProfiles()
            if !lampScanned { lampScan() }
            if ProcessInfo.processInfo.environment["ALIENMAC_CAPTURE"] == "1" {
                monitor.isCapturing = true
            }
            if ProcessInfo.processInfo.environment["ALIENMAC_EXPORT"] == "1" {
                monitor.exportDiagnostics()
            }
            if ProcessInfo.processInfo.environment["ALIENMAC_CATALOG"] == "1" {
                mode = .catalog
            }
            if ProcessInfo.processInfo.environment["ALIENMAC_DEBUG"] == "1"
                || ProcessInfo.processInfo.environment["ALIENMAC_PERIPHERAL_MODE"] == "debug" {
                mode = .debug
            }
            autoOpenAW558IfNeeded()
            if ProcessInfo.processInfo.environment["ALIENMAC_AW558"] == "1" {
                // 取证 / 演示用：没有真机时用一只合成的 AW558 把控制台直接摊开
                let device = monitor.devices.first(where: { $0.vendorID == 0x04CA && $0.productID == 0x00A5 })
                    ?? PeripheralDevice(id: 0xA5580001, product: "AW558 Gaming Mouse",
                                        manufacturer: "Alienware", vendorID: 0x04CA, productID: 0x00A5,
                                        usagePage: 0x0C, usage: 0x01, maxInputReportSize: 64,
                                        transport: "USB")
                consoleTarget = device
            }
            autoOpenRemoteIfAsked()
        }
        .onChange(of: lan.peers.count) { _ in autoOpenRemoteIfAsked() }
    }

    /// 外设页只有控制台：AW558 直接摊开，没有设备时给一句提示
    private var deviceConsolePage: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("外设控制台")
                    .font(.system(size: 15 * AppTheme.fontScale, weight: .semibold))
                Spacer()
                Button {
                    monitor.refresh()
                    autoOpenAW558IfNeeded()
                } label: {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                        .font(.system(size: 11 * AppTheme.fontScale))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.07)))
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 10)

            if !aw558Peers.isEmpty {
                remoteStrip
            }

            lampStrip

            if let remote = consoleRemote, let device = remoteDevice {
                AW558ConsoleView(device: device, remote: remote) {
                    consoleRemote = nil
                    remoteDevice = nil
                }
            } else if let target = consoleTarget {
                AW558ConsoleView(device: target)
            } else {
                emptyConsole
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - LampArray 外设（HID Usage Page 0x59）

    /// 一条横条：LampArray 设备数量 + 探测按钮 + 每台设备的官方灯珠数
    private var lampStrip: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "lightbulb")
                    .font(.system(size: 10.5 * AppTheme.fontScale, weight: .semibold))
                    .foregroundColor(.cyan)
                Text("LampArray 外设")
                    .font(.system(size: 11 * AppTheme.fontScale, weight: .semibold))
                Text(lampScanned
                     ? (lampDevices.isEmpty ? "本机没有暴露 HID 0x59 的外设" : "\(lampDevices.count) 台 · 官方灯珠数来自属性报文")
                     : "未探测")
                    .font(.system(size: 10 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                Spacer(minLength: 0)
                Button {
                    lampScan()
                } label: {
                    Text(lampScanned ? "重新探测" : "探测")
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.07)))
            }
            if !lampDevices.isEmpty {
                ForEach(lampDevices) { dev in
                    HStack(spacing: 8) {
                        Text(dev.name)
                            .font(.system(size: 10.5 * AppTheme.fontScale, weight: .medium))
                            .lineLimit(1)
                        Text(dev.kindText)
                            .font(.system(size: 9.5 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                        Text(dev.key)
                            .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.secondary)
                        Text(verbatim: dev.lampCount.map { "\($0) 灯珠" } ?? "灯珠数未读")
                            .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(dev.lampCount == nil ? .orange : .cyan)
                        if let us = dev.minUpdateIntervalUS, us > 0 {
                            Text(verbatim: String(format: "≥%.1fms/帧", Double(us) / 1000))
                                .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            if !lampScanNote.isEmpty {
                Text(lampScanNote)
                    .font(.system(size: 9.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.03))
    }

    private func lampScan() {
        DispatchQueue.global(qos: .userInitiated).async {
            let found = LampArrayProbe.scan()
            DispatchQueue.main.async {
                lampDevices = found
                lampScanned = true
                let denied = found.filter { $0.lampCount == nil }.count
                if found.isEmpty {
                    lampScanNote = "本机没有 LampArray 设备（AW558 / 内置键盘走 AWCC 私有灯区，不走 0x59）。"
                } else if denied > 0 {
                    lampScanNote = "\(denied) 台读不到属性报文：没有「输入监控」权限，或该设备只给了灯珠元素。"
                } else {
                    lampScanNote = ""
                }
            }
        }
    }

    // MARK: - 对端鼠标（局域网）

    private var aw558Peers: [LanPeer] {
        lan.peers.filter { $0.reachable && !$0.aw558Summary.isEmpty }
    }

    private var remoteStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "wifi")
                    .font(.system(size: 10.5 * AppTheme.fontScale, weight: .semibold))
                    .foregroundColor(.orange)
                Text("对端鼠标")
                    .font(.system(size: 11 * AppTheme.fontScale, weight: .semibold))
                Text("另一台机器上插着 AW558，可直接在这里控制")
                    .font(.system(size: 10 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                Spacer(minLength: 0)
            }
            ForEach(aw558Peers) { peer in
                HStack(spacing: 8) {
                    Circle()
                        .fill(peer.reachable ? Color.green : Color.gray)
                        .frame(width: 6, height: 6)
                    Text(peer.name)
                        .font(.system(size: 11 * AppTheme.fontScale, weight: .medium))
                    Text("\(peer.host):\(peer.port)")
                        .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.secondary)
                    Text(peer.aw558Summary)
                        .font(.system(size: 9.5 * AppTheme.fontScale))
                        .foregroundColor(.cyan.opacity(0.85))
                    Text("v\(peer.version)")
                        .font(.system(size: 9 * AppTheme.fontScale))
                        .foregroundColor(Color.secondary.opacity(0.7))
                    Spacer(minLength: 0)
                    if consoleRemote?.id == peer.id {
                        Button("正在控制") {} 
                            .buttonStyle(.plain)
                            .font(.system(size: 10 * AppTheme.fontScale))
                            .foregroundColor(.orange)
                            .disabled(true)
                    } else {
                        Button("控制这台") { openRemote(peer) }
                            .buttonStyle(.plain)
                            .font(.system(size: 10 * AppTheme.fontScale, weight: .medium))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundColor(.orange)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.03))
    }

    private func openRemote(_ peer: LanPeer) {
        openRemote(host: peer.host, port: peer.port, name: peer.name, id: peer.id)
    }

    private func openRemote(host: String, port: Int, name: String, id: String) {
        remoteDevice = PeripheralDevice(id: 0xA5580002,
                                        product: "AW558 @ \(name)",
                                        manufacturer: "Alienware",
                                        vendorID: 0x04CA, productID: 0x00A5,
                                        usagePage: 0x0C, usage: 0x01,
                                        maxInputReportSize: 64, transport: "LAN")
        consoleRemote = AW558RemoteTarget(id: id, name: name, host: host, port: port)
    }

    /// 取证 / 演示用：ALIENMAC_AW558_REMOTE=host:port 直接打开对端控制台
    private func autoOpenRemoteIfAsked() {
        guard consoleRemote == nil,
              let raw = ProcessInfo.processInfo.environment["ALIENMAC_AW558_REMOTE"] else { return }
        let parts = raw.split(separator: ":")
        guard parts.count == 2, let port = Int(parts[1]) else { return }
        let host = String(parts[0])
        let peer = lan.peers.first(where: { $0.host == host })
        openRemote(host: host, port: port,
                   name: peer?.name ?? "对端", id: peer?.id ?? "\(host):\(port)")
    }

    /// 没插鼠标时的空态：说清插什么、会自动发生什么、去哪里看别的外设
    private var emptyConsole: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "computermouse")
                    .font(.system(size: 20))
                    .foregroundColor(Color.cyan.opacity(0.65))
                VStack(alignment: .leading, spacing: 2) {
                    Text("没有检测到 AW558")
                        .font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
                    Text(aw558Peers.isEmpty
                         ? "插上鼠标后这里自动切成控制台，不用再点一次"
                         : "本机没插鼠标；上面检测到对端有 AW558，可直接远程控制")
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
            .padding(.bottom, 10)

            VStack(alignment: .leading, spacing: 6) {
                stepRow("1", "USB 线直连机身，别经过 Hub 或显示器")
                stepRow("2", "系统信息 → USB 里应出现 04CA:00A5")
                stepRow("3", "回本页点「重新扫描」，控制台会自动摊开")
            }

            HStack(spacing: 8) {
                Button("去调试页看全部外设") { mode = .debug }
                    .buttonStyle(.plain)
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.cyan.opacity(0.18)))
                Button("复制诊断") { monitor.exportDiagnostics() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.07)))
                Spacer()
            }
            .padding(.top, 12)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.07), lineWidth: 1))
        .padding(.horizontal, 18)
    }

    private func stepRow(_ n: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(n)
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                .foregroundColor(.cyan.opacity(0.9))
                .frame(width: 15, height: 15)
                .background(Circle().fill(Color.cyan.opacity(0.16)))
            Text(text)
                .font(.system(size: 10.8 * AppTheme.fontScale))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 调试页：全部外设、快捷下发、通道记忆、别名、宏键捕获与 HID 自检
    private var debugPage: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if startPage == .console {
                    Button {
                        mode = .devices
                        autoOpenAW558IfNeeded()
                    } label: {
                        Label("返回外设", systemImage: "chevron.left")
                            .font(.system(size: 11.5 * AppTheme.fontScale))
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.cyan)
                }
                if mode == .catalog {
                    Text("设备库")
                        .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 8)
            Divider().opacity(0.3)
            if mode == .catalog {
                PeripheralCatalogPanel()
            } else {
                PeripheralDebugPanel(extraTop: AnyView(peripheralQuickRows))
            }
        }
    }

    private func deviceRow(_ device: PeripheralDevice, full: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: device.isBuiltIn ? "laptopcomputer" : "keyboard")
                .font(.system(size: 13 * AppTheme.fontScale))
                .foregroundColor(device.isBuiltIn ? .cyan : .secondary)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(device.product)
                        .font(.system(size: 12.5 * AppTheme.fontScale, weight: .medium))
                    Text(device.category)
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.white.opacity(0.1), in: Capsule())
                        .foregroundColor(.secondary)
                    let proto = PeripheralLightingMap.protocol(for: device)
                    Text(proto.title)
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background((proto.canSendFromApp ? Color.cyan : Color.orange).opacity(0.16), in: Capsule())
                        .foregroundColor(proto.canSendFromApp ? .cyan : .orange)
                }
                Text("\(device.vidPid) · \(interfaceCount(device)) 个接口 · \(channelHint(device)) · \(device.transport)")
                    .font(.system(size: 11 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(Color.secondary.opacity(0.7))
                if let module = device.chassisModule {
                    Text("AWCC 模块 \(module.summary)\(module.note.isEmpty ? "" : " · \(module.note)")")
                        .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(Color.cyan.opacity(0.75))
                } else if let note = device.fallbackNote {
                    Text(note)
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(Color.orange.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let hit = device.catalogDevice {
                    Text("设备库 \(hit.model) · \(hit.category) · 灯区 \(device.ledCount) · 亮度刻度 \(hit.brightnessScale)")
                        .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(Color.cyan.opacity(0.75))
                }
                if PeripheralLightingMap.protocol(for: device) == .mouse5A {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            if let profile = PeripheralKnownGood.profile(vid: device.vendorID, pid: device.productID) {
                                Text("已验证 \(profile.shortName) · \(profile.channel) · \(profile.payloadLength)B")
                                    .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                                    .foregroundColor(Color.green.opacity(0.8))
                            }
                            Toggle("插拔/唤醒自动恢复", isOn: $mouseAutoRestore)
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                                .font(.system(size: 10 * AppTheme.fontScale))
                                .fixedSize()
                            Spacer(minLength: 0)
                            if isAW558(device) && startPage == .console {
                            Button {
                                consoleTarget = device
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "slider.horizontal.3")
                                        .font(.system(size: 10 * AppTheme.fontScale))
                                    Text("AW558 控制台")
                                        .font(.system(size: 11 * AppTheme.fontScale, weight: .medium))
                                    Text("8 灯效 · 5 DPI · 宏")
                                        .font(.system(size: 9.5 * AppTheme.fontScale))
                                        .foregroundColor(Color.cyan.opacity(0.7))
                                }
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .background(Color.cyan.opacity(0.2), in: Capsule())
                                .foregroundColor(.cyan)
                            }
                            .buttonStyle(.plain)
                            .help("亮度/节奏、三档 DPI、回报率、睡眠、开机灯效、13 键宏与恢复出厂")
                            }
                        }

                        HStack(spacing: 8) {
                            ColorPicker("", selection: $mousePickColor, supportsOpacity: false)
                                .labelsHidden()
                                .frame(width: 28)
                            Button("应用颜色") { applyMouseColor(device) }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5 * AppTheme.fontScale, weight: .medium))
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Color.cyan.opacity(0.18), in: Capsule())
                                .foregroundColor(.cyan)
                            ForEach(MousePreset.all) { item in
                                Button(item.name) { sendMouseColor(device, preset: item) }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 10.5 * AppTheme.fontScale))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Color.white.opacity(0.08), in: Capsule())
                                    .foregroundColor(item.color)
                            }
                            Text("亮度")
                                .font(.system(size: 10 * AppTheme.fontScale))
                                .foregroundColor(.secondary)
                            Slider(value: $mouseBrightness, in: 0...100, step: 10)
                                .frame(width: 96)
                            Text("\(Int(mouseBrightness))%")
                                .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                                .foregroundColor(Color.cyan.opacity(0.8))
                            Button("关灯") { blackoutMouse(device) }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5 * AppTheme.fontScale))
                                .foregroundColor(.secondary)
                            Spacer(minLength: 0)
                        }

                        let saved = AW558SettingsStore.load(vid: device.vendorID, pid: device.productID)
                        HStack(spacing: 10) {
                            if isAW558(device) {
                                summaryChip(icon: "light.max", text: saved.effect.title + " · \(saved.brightness)%")
                                summaryChip(icon: "scope", text: "DPI " + saved.dpiValues.prefix(3).map(String.init).joined(separator: "/"))
                                summaryChip(icon: "bolt.horizontal", text: "回报率 \(saved.reportRateIndex + 1) ms")
                                summaryChip(icon: "moon.zzz", text: saved.sleepTimerIndex == 0 ? "睡眠关" : "睡眠 \(["", "10", "15", "30", "45", "60", "90"][saved.sleepTimerIndex]) 分")
                            }
                            Button("巡回") { cycleMouseColors(device) }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5 * AppTheme.fontScale))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.cyan.opacity(0.16), in: Capsule())
                                .foregroundColor(.cyan)
                                .help("按下面选的序列与间隔逐发试写，肉眼一次看完就知道通道通不通")
                            Spacer(minLength: 0)
                        }

                        if let hint = PeripheralOccupancy.hint(for: NSWorkspaceProcessNames.all) {
                            Text(hint)
                                .font(.system(size: 10 * AppTheme.fontScale))
                                .foregroundColor(Color.orange.opacity(0.8))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        cycleSettingsRow
                        if let entry = memoryEntry(device) {
                            HStack(spacing: 6) {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 9 * AppTheme.fontScale))
                                    .foregroundColor(Color.cyan.opacity(0.7))
                                Text("通道记忆 \(entry.channel)（下次直接先试它）")
                                    .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                                    .foregroundColor(Color.cyan.opacity(0.75))
                                Button("忘掉") {
                                    PeripheralLightSender.forgetChannel(vid: device.vendorID, pid: device.productID)
                                    record("已清掉通道记忆，下次按得分重新试", device: device)
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 10 * AppTheme.fontScale))
                                .foregroundColor(.secondary)
                            }
                        }
                        if receiptDevice == device.vidPid, !receipts.isEmpty {
                            receiptLog(device)
                        }
                    }

                } else if !device.isBuiltIn {
                    HStack(spacing: 6) {
                        Button("试发机身帧") { sendChassisFrame(device) }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5 * AppTheme.fontScale))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                            .foregroundColor(.orange)
                            .help("按机身的 12 字节 SETCOLOR 帧（report 2）往外设 if#2 试发一帧：只用来判断这个接口吃不吃机身协议，不写任何存档")
                        Button("HID 通道探测") { probeChannels(device) }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5 * AppTheme.fontScale))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.white.opacity(0.08), in: Capsule())
                            .foregroundColor(.cyan)
                            .help("只枚举接口并尝试打开，不写任何字节；接上新键盘/显示器时先看哪个接口放行")
                        Text("只读，不会改动设备")
                            .font(.system(size: 10 * AppTheme.fontScale))
                            .foregroundColor(Color.secondary.opacity(0.55))
                    }
                    if receiptDevice == device.vidPid, !receipts.isEmpty {
                        receiptLog(device)
                    }
                }
                HStack(spacing: 5) {
                    Image(systemName: "tag")
                        .font(.system(size: 9.5 * AppTheme.fontScale))
                        .foregroundColor(Color.secondary.opacity(0.5))
                    TextField("别名（留空表示不改名）", text: Binding(
                        get: { monitor.alias(for: device) },
                        set: { monitor.setAlias($0, for: device) }
                    ))
                    .textFieldStyle(.plain)
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(9)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }


    /// 同一 VID/PID 的多个 HID 接口合并成一行（一只鼠标常暴露鼠标/消费/键盘三接口）
    private var groupedDevices: [PeripheralDevice] {
        var seen: [String: PeripheralDevice] = [:]
        for d in monitor.devices where seen[d.vidPid] == nil { seen[d.vidPid] = d }
        return seen.values.sorted { $0.vidPid < $1.vidPid }
    }

    private func interfaceCount(_ device: PeripheralDevice) -> Int {
        monitor.devices.filter { $0.vidPid == device.vidPid }.count
    }

    /// 进「外设」页就直接摊开 AW558 控制台；调试/设备库模式不抢
    private func autoOpenAW558IfNeeded() {
        guard mode == .devices, consoleTarget == nil else { return }
        guard ProcessInfo.processInfo.environment["ALIENMAC_DEBUG"] != "1",
              ProcessInfo.processInfo.environment["ALIENMAC_PERIPHERAL_MODE"] != "debug",
              ProcessInfo.processInfo.environment["ALIENMAC_CATALOG"] != "1" else { return }
        if let aw = monitor.devices.first(where: { isAW558($0) }) { consoleTarget = aw }
    }

    private func isAW558(_ device: PeripheralDevice) -> Bool {
        device.vendorID == 0x04CA && device.productID == 0x00A5
    }

    /// 调试页顶部：全部外设 + 快捷下发 + 通道记忆/别名 + 宏键捕获
    private var peripheralQuickRows: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("已识别外设")
                    .font(.system(size: 12 * AppTheme.fontScale, weight: .semibold))
                Text("\(groupedDevices.count) 个")
                    .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.cyan)
                Spacer(minLength: 0)
                Toggle("自动落位", isOn: $autoApplyEnabled)
                    .toggleStyle(.switch).controlSize(.mini)
                    .font(.system(size: 10 * AppTheme.fontScale)).fixedSize()
                Toggle("全部", isOn: $monitor.showAllDevices)
                    .toggleStyle(.switch).controlSize(.mini)
                    .font(.system(size: 10 * AppTheme.fontScale)).fixedSize()
                Button {
                    mode = .catalog
                } label: {
                    Text("外设库 \(PeripheralCatalog.shared.devices.count)")
                        .font(.system(size: 10 * AppTheme.fontScale))
                }
                .buttonStyle(.plain).foregroundColor(.cyan)
                Button { monitor.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).foregroundColor(.secondary)
                Button {
                    if let path = monitor.exportDiagnostics() {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                    }
                } label: { Image(systemName: "square.and.arrow.up") }
                    .buttonStyle(.plain).foregroundColor(.secondary)
                    .help("导出外设诊断 JSON")
            }

            if monitor.devices.isEmpty {
                Text(monitor.showAllDevices ? "本机没有可读的 HID 设备。" : "没有识别到 Alienware / Dell 的 HID 外设。插上键盘、鼠标或耳机底座后会自动出现；只想看看本机 HID 结构，可以打开「全部」。")
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundColor(Color.secondary.opacity(0.65))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(groupedDevices, id: \.vidPid) { device in
                    deviceRow(device)
                }
            }

            if !autoAppliedNote.isEmpty {
                Text(autoAppliedNote)
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundColor(.green)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("这里是全部外设的调试区：应用颜色、亮度、巡回、通道记忆、别名与宏键捕获。灯效/DPI/宏的正规入口在「外设」页的控制台。通道按得分逐个试，写灯不需要「输入监控」权限；macOS 写入返回码不可信，以肉眼确认。")
                .font(.system(size: 10 * AppTheme.fontScale))
                .foregroundColor(Color.secondary.opacity(0.6))
                .fixedSize(horizontal: false, vertical: true)

            captureSection
            bindSection
            Divider().opacity(0.3)
        }
    }

        private func summaryChip(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9 * AppTheme.fontScale))
                .foregroundColor(Color.cyan.opacity(0.65))
            Text(text)
                .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(Color.secondary.opacity(0.75))
        }
    }

    /// 灯控实际会落到哪个接口（照 LightChannelPlan 的打分给出提示）
    private func channelHint(_ device: PeripheralDevice) -> String {
        if AlienChassisPIDs.isPeripheral(pid: device.productID) {
            return "灯效 if#2 / 存档 if#3"
        }
        guard PeripheralLightingMap.protocol(for: device) == .mouse5A else {
            return "输入报文 \(device.maxInputReportSize) B"
        }
        return "灯控 0x0C/0x01 · 64B"
    }

    /// 档案命中自动落位：已验证档案里存了灯区/效果/颜色，就替用户选回去
    private func applyProfiles() {
        guard autoApplyEnabled else { return }
        let connected = monitor.devices.map { (vid: Int($0.vendorID), pid: Int($0.productID), key: $0.vidPid) }
        let plans = PeripheralAutoApply.plans(connected: connected, overrides: overrides.items)
        guard let plan = plans.first else { return }
        let zones = LightZone.allIndividual.filter { plan.zones.contains(Int($0.rawValue)) }
        viewModel.selectedZones = Set(zones)
        if let effect = plan.effect { viewModel.currentEffect = LightEffect(code: effect) }
        if let rgb = plan.rgb {
            viewModel.currentColor = Color(.sRGB,
                                           red: Double(rgb.r) / 255,
                                           green: Double(rgb.g) / 255,
                                           blue: Double(rgb.b) / 255,
                                           opacity: 1)
        }
        autoAppliedNote = PeripheralAutoApply.summary(plans)
    }

    /// 巡回的可配置项：序列、自定义色值、间隔、轮次（都记进偏好，下次还按这套）
    private var cycleSettingsRow: some View {
        HStack(spacing: 7) {
            Text("巡回")
                .font(.system(size: 9.5 * AppTheme.fontScale))
                .foregroundColor(Color.secondary.opacity(0.6))
            Picker("", selection: $cyclePreset) {
                ForEach(MouseCyclePlan.Preset.allCases) { preset in
                    Text(preset.title).tag(preset.rawValue)
                }
            }
            .labelsHidden()
            .controlSize(.mini)
            .frame(width: 68)

            if cyclePreset == MouseCyclePlan.Preset.custom.rawValue {
                TextField("FF0000,00A0FF", text: $cycleCustom)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.mini)
                    .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                    .frame(width: 116)
                    .help("逗号/分号/空格分隔，支持 #RRGGBB 与「名称:RRGGBB」")
            }

            Picker("", selection: $cycleInterval) {
                ForEach(MouseCyclePlan.intervals, id: \.self) { value in
                    Text(MouseCyclePlan.intervalTitle(value)).tag(value)
                }
            }
            .labelsHidden()
            .controlSize(.mini)
            .frame(width: 62)

            Stepper(value: $cycleRounds, in: 1...9) {
                Text("\(MouseCyclePlan.clampedRounds(cycleRounds)) 轮")
                    .font(.system(size: 10 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
            }
            .controlSize(.mini)
            .fixedSize()

            let steps = MouseCyclePlan.steps(preset: cyclePreset, custom: cycleCustom)
            Text("共 \(MouseCyclePlan.totalSends(stepCount: steps.count, rounds: cycleRounds)) 发")
                .font(.system(size: 9.5 * AppTheme.fontScale))
                .foregroundColor(Color.secondary.opacity(0.55))

            Spacer(minLength: 0)
        }
        .padding(.top, 1)
    }

    /// 回执日志：最近 5 条、带时间戳、可整段复制
    private func receiptLog(_ device: PeripheralDevice) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text("回执")
                    .font(.system(size: 9.5 * AppTheme.fontScale))
                    .foregroundColor(Color.secondary.opacity(0.6))
                Spacer(minLength: 0)
                Button("复制") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(ReceiptLog.text(receipts), forType: .string)
                }
                .buttonStyle(.plain)
                .font(.system(size: 10 * AppTheme.fontScale))
                .foregroundColor(.cyan)
                Button("清空") {
                    receipts.removeAll()
                    receiptDevice = ""
                }
                .buttonStyle(.plain)
                .font(.system(size: 10 * AppTheme.fontScale))
                .foregroundColor(.secondary)
            }
            ForEach(Array(receipts.reversed().enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(line.contains("失败") || line.contains("打不开") ? .orange : .green)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(7)
        .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 6))
    }

    /// 记忆里这条通道现在还算不算数（插拔后接口签名变了就不算）
    private func memoryEntry(_ device: PeripheralDevice) -> ChannelMemory.Entry? {
        guard let entry = ChannelMemory.Store.shared.entry(vid: device.vendorID, pid: device.productID) else {
            return nil
        }
        let group = monitor.devices.filter { $0.vidPid == device.vidPid }
        let channels = group.map {
            LightChannelPlan.Channel(usagePage: Int($0.usagePage), usage: Int($0.usage),
                                     maxInput: Int($0.maxInputReportSize), maxOutput: 0)
        }
        return ChannelMemory.matches(entry, channels: channels) ? entry : nil
    }

    private func record(_ text: String, device: PeripheralDevice) {
        receipts = ReceiptLog.append(ReceiptLog.line(text), to: receipts)
        receiptDevice = device.vidPid
    }

    // MARK: - 官方特效 / DPI / 回报率 / 睡眠（AWCC 5.10.2.0 对齐）

    @ViewBuilder
    private func effectRow(_ device: PeripheralDevice) -> some View {
        HStack(spacing: 6) {
                Picker("", selection: $mouseEffect) {
                    ForEach(AW558Profile.Effect.allCases, id: \.rawValue) { e in
                        Text(e.title).tag(e)
                    }
                }
                .labelsHidden()
                .frame(width: 132)
                .controlSize(.mini)

                if mouseEffect.colorCount > 0 {
                    ColorPicker("", selection: $mousePickColor, supportsOpacity: false)
                        .labelsHidden().frame(width: 26)
                }
                if mouseEffect.colorCount > 1 {
                    ColorPicker("", selection: $mouseColor2, supportsOpacity: false)
                        .labelsHidden().frame(width: 26)
                }
                if mouseEffect.usesTempo {
                    Picker("", selection: $mouseTempo) {
                        ForEach(0..<3, id: \.self) { i in
                            Text(AW558Profile.tempoTitles[i]).tag(i)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 60)
                    .controlSize(.mini)
                }
                Button("应用特效") { applyMouseEffect(device) }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5 * AppTheme.fontScale, weight: .medium))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color.cyan.opacity(0.18), in: Capsule())
                    .foregroundColor(.cyan)
                Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func dpiRow(_ device: PeripheralDevice) -> some View {
        HStack(spacing: 6) {
                Text("DPI")
                    .font(.system(size: 10 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                ForEach(0..<3, id: \.self) { i in
                    HStack(spacing: 3) {
                        Button(dpiOn[i] ? "●" : "○") { dpiOn[i].toggle() }
                            .buttonStyle(.plain)
                            .font(.system(size: 9 * AppTheme.fontScale))
                            .foregroundColor(dpiOn[i] ? .cyan : Color.secondary.opacity(0.6))
                            .help("这一档是否参与循环切换（DPI1 官方固定启用）")
                        TextField("", value: Binding(
                            get: { Int(dpiValues[i]) },
                            set: { dpiValues[i] = Double(min(max($0, 200), 12000)) }
                        ), format: .number)
                        .textFieldStyle(.plain)
                        .frame(width: 48)
                        .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                        .padding(.horizontal, 4).padding(.vertical, 2)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                Button("应用 DPI") { applyMouseDPI(device) }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .foregroundColor(.secondary)
                Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func rateRow(_ device: PeripheralDevice) -> some View {
        HStack(spacing: 6) {
                Text("回报率")
                    .font(.system(size: 10 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                Picker("", selection: $reportRateIndex) {
                    ForEach(0..<8, id: \.self) { i in Text("\(i + 1) ms").tag(i) }
                }
                .labelsHidden().frame(width: 66).controlSize(.mini)
                Button("应用") { applyMouseReportRate(device) }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(.cyan)

                Text("睡眠灯")
                    .font(.system(size: 10 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                Picker("", selection: $sleepIndex) {
                    Text("关").tag(0)
                    ForEach(1..<7, id: \.self) { i in
                        Text(["", "10", "15", "30", "45", "60", "90"][i] + " 分").tag(i)
                    }
                }
                .labelsHidden().frame(width: 72).controlSize(.mini)
                Button("应用") { applyMouseSleep(device) }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(.cyan)
                Spacer(minLength: 0)
        }
    }

    /// 鼠标族单色应用（0x5A · 64 字节 Output Report）；成功就把颜色记下来，供插拔/唤醒重放
    private func sendMouseColor(_ device: PeripheralDevice, preset: MousePreset) {
        sendMouseRGB(device, r: preset.r, g: preset.g, b: preset.b, label: "「\(preset.name)」")
    }

    private func applyMouseColor(_ device: PeripheralDevice) {
        let rgb = sRGBComponents(mousePickColor)
        sendMouseRGB(device, r: rgb.r, g: rgb.g, b: rgb.b,
                     label: "自定义 \(rgb.r),\(rgb.g),\(rgb.b)")
    }

    private func blackoutMouse(_ device: PeripheralDevice) {
        // 实验路径：黑=全 0，某些固件会直接熄灯，某些会显示很暗的黑；都不影响正常单色
        sendMouseRGB(device, r: 0, g: 0, b: 0, label: "关灯", remember: false)
    }

    private func sendMouseRGB(_ device: PeripheralDevice, r: Int, g: Int, b: Int,
                              label: String, remember: Bool = true) {
        let brightness = Int(mouseBrightness.rounded())
        let frame = FXMouseCodec.singleColor(r: r, g: g, b: b, brightness: brightness)
        let outcome = PeripheralLightSender.send(payload: frame, vid: device.vendorID, pid: device.productID)
        let memoryNote = outcome.pinned ? "" : (outcome.fromMemory ? "（通道记忆命中）" : "")
        record("\(label) · \(brightness)%\(outcome.message)\(memoryNote)", device: device)
        if outcome.ok, remember {
            PeripheralMouseRestore.remember(r: r, g: g, b: b, brightness: brightness,
                                            vid: device.vendorID, pid: device.productID)
        }
    }

    /// 亮度按官方刻度取整（0–100，步进 10）
    private var mouseBrightnessStepped: Int {
        min(100, max(0, Int((mouseBrightness / 10).rounded()) * 10))
    }

    private func applyMouseEffect(_ device: PeripheralDevice) {
        let c1 = sRGBComponents(mousePickColor)
        var colors = [(c1.r, c1.g, c1.b)]
        if mouseEffect.colorCount > 1 {
            let c2 = sRGBComponents(mouseColor2)
            colors.append((c2.r, c2.g, c2.b))
        }
        if mouseEffect.colorCount == 0 { colors = [] }
        let frames = AW558Profile.frames(effect: mouseEffect, colors: colors,
                                         tempo: AW558Profile.tempoIndex(mouseTempo),
                                         brightness: mouseBrightnessStepped)
        for (label, frame) in frames {
            let outcome = PeripheralLightSender.send(payload: frame, vid: device.vendorID, pid: device.productID)
            record("特效 \(label) \(outcome.message)", device: device)
        }
    }

    private func applyMouseDPI(_ device: PeripheralDevice) {
        for i in 0..<3 {
            let v = Int(dpiValues[i])
            let code = Int(AW558Profile.dpiCode(v))
            let frame = FXMouseCodec.dpi(index: i, x: code, y: code)
            let outcome = PeripheralLightSender.send(payload: frame, vid: device.vendorID, pid: device.productID)
            record("DPI\(i + 1) \(v)（码 \(code)）\(outcome.message)", device: device)
        }
        let enable = FXMouseCodec.dpiEnable(dpiOn + [false, false])
        let outcome = PeripheralLightSender.send(payload: enable, vid: device.vendorID, pid: device.productID)
        record("DPI 启用 \(dpiOn.map { $0 ? "1" : "0" }.joined())\(outcome.message)", device: device)
    }

    private func applyMouseReportRate(_ device: PeripheralDevice) {
        let frame = FXMouseCodec.reportRate(index: reportRateIndex)
        let outcome = PeripheralLightSender.send(payload: frame, vid: device.vendorID, pid: device.productID)
        record("回报率 \(reportRateIndex + 1) ms\(outcome.message)", device: device)
    }

    private func applyMouseSleep(_ device: PeripheralDevice) {
        let frame = FXMouseCodec.sleepTimer(index: sleepIndex, breathing: sleepIndex > 0)
        let outcome = PeripheralLightSender.send(payload: frame, vid: device.vendorID, pid: device.productID)
        record("睡眠灯 \(sleepIndex == 0 ? "关" : "呼吸") \(outcome.message)", device: device)
    }

    private func sRGBComponents(_ color: Color) -> (r: Int, g: Int, b: Int) {
        guard let ns = NSColor(color).usingColorSpace(.sRGB) else { return (0, 0, 0) }
        return (Int(round(ns.redComponent * 255)),
                Int(round(ns.greenComponent * 255)),
                Int(round(ns.blueComponent * 255)))
    }

    private func resetMouse(_ device: PeripheralDevice) {
        let frame = FXMouseCodec.resetDefault()
        let outcome = PeripheralLightSender.send(payload: frame, vid: device.vendorID, pid: device.productID)
        record("恢复默认 \(outcome.message)", device: device)
    }

    /// 只读探测：不写字节，只看哪些接口放行（键盘/显示器比对帧之前先做这步）
    private func probeChannels(_ device: PeripheralDevice) {
        record("探测 \(device.product)：\(PeripheralLightSender.probe(vid: device.vendorID, pid: device.productID))",
               device: device)
    }

    /// 按机身 12 字节协议试发一帧（外设 if#2 实验路径，只发不存）
    private func sendChassisFrame(_ device: PeripheralDevice) {
        let frame = PeripheralChassisFrame.setColor()
        let outcome = PeripheralLightSender.sendChassisFrame(vid: device.vendorID, pid: device.productID,
                                                             frame: frame)
        record("机身帧试发 \(PeripheralChassisFrame.hex(frame)) → \(outcome.message)"
               + (outcome.tried.count > 1 ? " · 试过 \(outcome.tried.joined(separator: " / "))" : ""),
               device: device)
    }

    /// 巡回：按所选序列逐发试写，每发间隔可调，轮次可调。
    /// 返回码不可信，肉眼一次看完若干发就知道通道到底通不通。
    private func cycleMouseColors(_ device: PeripheralDevice) {
        let steps = MouseCyclePlan.steps(preset: cyclePreset, custom: cycleCustom)
        let rounds = MouseCyclePlan.clampedRounds(cycleRounds)
        let interval = MouseCyclePlan.clampedInterval(cycleInterval)
        let total = MouseCyclePlan.totalSends(stepCount: steps.count, rounds: rounds)
        sendCycleStep(device, steps: steps, interval: interval, total: total, index: 0)
    }

    private func sendCycleStep(_ device: PeripheralDevice,
                               steps: [MouseCyclePlan.Step],
                               interval: Double,
                               total: Int,
                               index: Int) {
        guard index < total, !steps.isEmpty else {
            record(MouseCyclePlan.endSummary(last: steps.last, sends: total), device: device)
            return
        }
        let step = steps[index % steps.count]
        let frame = FXMouseCodec.singleColor(r: step.r, g: step.g, b: step.b)
        let outcome = PeripheralLightSender.send(payload: frame, vid: device.vendorID, pid: device.productID)
        let memoryNote = outcome.fromMemory ? "（通道记忆命中）" : ""
        record("巡回 \(index + 1)/\(total)「\(step.name)」：\(outcome.message)\(memoryNote)", device: device)
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) {
            sendCycleStep(device, steps: steps, interval: interval, total: total, index: index + 1)
        }
    }

    private var bindSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("物理宏键")
                .font(.system(size: 12.5 * AppTheme.fontScale, weight: .medium))

            if monitor.lastUsage == 0 {
                Text("先在上面按一下宏键拿到 usage，再选槽位绑定。")
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                    .foregroundColor(Color.secondary.opacity(0.6))
            } else {
                HStack(spacing: 8) {
                    Text(String(format: "当前按键 0x%02X / 0x%02X", monitor.lastUsagePage, monitor.lastUsage))
                        .font(.system(size: 11.5 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.secondary)
                    Spacer(minLength: 0)
                    Picker("", selection: $bindSlot) {
                        ForEach(MacroBinding.allSlots, id: \.self) { slot in
                            Text(MacroBinding.slotTitle(slot)).tag(slot)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 120)
                    Button("绑定") {
                        viewModel.assignPhysicalKey(page: monitor.lastUsagePage,
                                                    usage: monitor.lastUsage, to: bindSlot)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(viewModel.macroBindings[bindSlot]?.action == MacroAction.none)
                }
                if viewModel.macroBindings[bindSlot]?.action == MacroAction.none {
                    Text("这个槽位还没配动作，先去左侧「按键」页给它选动作，再回来绑定。")
                        .font(.system(size: 11 * AppTheme.fontScale))
                        .foregroundColor(Color.orange.opacity(0.8))
                }
                if let occupied = MacroRouter.slotBound(toPage: monitor.lastUsagePage, usage: monitor.lastUsage),
                   occupied != bindSlot {
                    Text("该按键已绑在 \(MacroBinding.slotTitle(occupied))，重新绑定会把它挪到新槽位。")
                        .font(.system(size: 11 * AppTheme.fontScale))
                        .foregroundColor(Color.secondary.opacity(0.6))
                }
            }

            if viewModel.physicalKeyBindings.isEmpty {
                Text("还没有物理键绑定。")
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                    .foregroundColor(Color.secondary.opacity(0.5))
            } else {
                ForEach(viewModel.physicalKeyBindings) { binding in
                    HStack(spacing: 8) {
                        Text(MacroBinding.slotTitle(binding.slot))
                            .font(.system(size: 12 * AppTheme.fontScale, weight: .medium))
                            .frame(width: 72, alignment: .leading)
                        Text(binding.keyText)
                            .font(.system(size: 11 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.cyan)
                        Text(binding.summary)
                            .font(.system(size: 11.5 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Button("解绑") { viewModel.clearPhysicalKey(slot: binding.slot) }
                            .buttonStyle(.plain)
                            .font(.system(size: 11 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                    }
                    .padding(8)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }

    private var captureSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $monitor.isCapturing) {
                Text("宏键捕获")
                    .font(.system(size: 12.5 * AppTheme.fontScale, weight: .medium))
            }
            .toggleStyle(.switch)

            Text("默认开启，监听 Dell/Alienware 外设的按键报文（不独占设备，键鼠照常可用）。按一下宏键就能看到它的 usage page / usage，下面直接选槽位绑定，绑定后按该键即执行「按键」页里配好的动作。")
                .font(.system(size: 11.5 * AppTheme.fontScale))
                .foregroundColor(Color.secondary.opacity(0.65))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Circle()
                    .fill(monitor.isCapturing ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 7, height: 7)
                Text(monitor.lastEvent.isEmpty ? (monitor.isCapturing ? "等待按键…" : "未开始捕获") : monitor.lastEvent)
                    .font(.system(size: 12 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(monitor.lastEvent.isEmpty ? Color.secondary.opacity(0.7) : .primary)
                Spacer(minLength: 0)
                if !monitor.lastEvent.isEmpty {
                    Button("复制") {
                        let text = "page \(monitor.lastUsagePage) usage \(monitor.lastUsage)"
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                    .foregroundColor(.cyan)
                }
            }
            .padding(10)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))

            Text("macOS 10.15 起读取按键需要「系统设置 → 隐私与安全性 → 输入监控」授权，没授权时列表可能为空；关掉开关会暂停监听，已绑定的物理键也随之失效。")
                .font(.system(size: 11 * AppTheme.fontScale))
                .foregroundColor(Color.secondary.opacity(0.5))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }
}
