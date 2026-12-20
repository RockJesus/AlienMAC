//
//  LanPanel.swift
//  AlienMAC
//
//  局域网互控面板：本机状态、发现的对端、手动添加、双向同步开关
//

import SwiftUI
import AppKit

struct LanPanel: View {

    /// 局域网页的分段。手机访问原本是侧栏里独立的一级入口，
    /// 它讲的其实就是「同一网段怎么连过来」，并到这一页少一个侧栏项。
    private enum LanTab: Hashable { case peers, kvm, phone, ha }

    @ObservedObject var lan = LanPeerService.shared
    @ObservedObject private var kvm = KVMService.shared
    @ObservedObject private var bridge = WebBridge.shared
    @EnvironmentObject private var viewModel: LightingViewModel

    @State private var tab: LanTab = .peers
    @State private var manualHost = ""
    @State private var manualPort = "8899"
    @State private var copiedAddress = false
    /// 键鼠共享体检结果。体检原本只走 /api/kvm/selftest，界面上看不到，
    /// 排查时还得另开终端；这里把同一份报告内嵌在卡片里，可直接复制。
    @State private var diagLines: [String] = []
    @State private var diagCopied = false
    /// 对端体检的一句话结论：键鼠不通时先分清是「本机的问题」还是「对端没授权」。
    @State private var peerNote = ""
    @State private var peerProbing = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                PillSegmented(options: [(LanTab.peers, "局域网互控"),
                                        (LanTab.kvm, "键鼠共享"),
                                        (LanTab.phone, "手机访问"),
                                        (LanTab.ha, "Home Assistant")],
                              selection: $tab)
                .frame(width: 400)
                Spacer()
            }
            .padding(.horizontal, PanelMetrics.pagePadding)
            .padding(.top, 10)
            .padding(.bottom, 8)

            Divider().opacity(0.35)

            switch tab {
            case .peers:
                peersPage
            case .kvm:
                kvmPage
            case .phone:
                ScrollView(.vertical) {
                    MobileAccessView(inline: true)
                }
                .panelScrollGutter()
            case .ha:
                haPage
            }
        }
        .onAppear {
            // 取证件用：ALIENMAC_LAN_TAB=kvm|phone|ha 直接落到对应分段
            switch ProcessInfo.processInfo.environment["ALIENMAC_LAN_TAB"] {
            case "kvm": tab = .kvm
            case "phone": tab = .phone
            case "ha": tab = .ha
            default: break
            }
        }
    }

    private var peersPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                localCard
                peerSection
                manualCard
                tipsCard

                if !lan.lastMessage.isEmpty {
                    Text(lan.lastMessage)
                        .font(.system(size: 11.5 * AppTheme.fontScale))
                        .foregroundColor(Color(red: 0.4, green: 0.95, blue: 0.7))
                }
            }
            .padding(18)
            .panelScrollGutter()
        }
    }

    /// 键鼠共享分段：跨屏键鼠 + 剪贴板是同一套信令，单独成段免得互控页被卡片堆满
    private var kvmPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                kvmCard
                kvmGuideCard
            }
            .padding(18)
            .panelScrollGutter()
        }
    }

    private var kvmGuideCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("怎么用")
                .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))

            ForEach(Array([
                ("1", "两台 Mac 都装 AlienMAC，连同一个路由器，并在各自的这一页打开上面的开关。"),
                ("2", "选「对端在屏幕的」哪一侧：光标顶到那侧边缘就会滑到另一台，滑回来就回到本机。"),
                ("3", "跨屏键鼠要两台都拿到「辅助功能」权限；只同步剪贴板不需要。列表里开关亮着却提示未授权，就把它关掉再打开一次——升级后旧授权会对不上这个程序。"),
                ("4", "剪贴板开着时，本机 ⌘C 的内容在对端直接 ⌘V，文本、图片、文件都走。")
            ].enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: 8) {
                    // 用 ZStack 画圆底：单靠 frame + background 会把数字挤成半个圆
                    ZStack {
                        Circle()
                            .fill(Color(red: 0.3, green: 0.9, blue: 1.0))
                            .frame(width: 15, height: 15)
                        Text(row.0)
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.black.opacity(0.8))
                    }
                    Text(row.1)
                        .font(.system(size: 11 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider().opacity(0.2)

            Text("注意：只在同一局域网内有效，不上公网；任一台关掉开关或退出 App，通道立刻断开。")
                .font(.system(size: 10.5 * AppTheme.fontScale))
                .foregroundColor(.secondary.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    // MARK: 头部

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "network")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(LinearGradient(colors: [Color(red: 0.2, green: 0.9, blue: 1),
                                                         Color(red: 0.8, green: 0.3, blue: 1)],
                                                startPoint: .topLeading, endPoint: .bottomTrailing))
            PanelPageHeader(title: "局域网互控", subtitle: "同一网段的两台 AlienMAC 互相发现、互改灯效、双向同步") {
            Spacer()
            Text(lan.accepting ? "可被控制" : "拒绝控制")
                .font(.system(size: 10.5 * AppTheme.fontScale, weight: .semibold))
                .foregroundColor(lan.accepting ? Color(red: 0.2, green: 0.95, blue: 0.6) : .orange)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill((lan.accepting ? Color(red: 0.2, green: 0.95, blue: 0.6) : Color.orange).opacity(0.15)))
            }
        }
    }

    /// Home Assistant 接入分段：Bonjour 广播状态与重新广播
    private var haPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                haCard
            }
            .padding(18)
            .panelScrollGutter()
        }
    }

    private var haCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(bridge.isRunning
                          ? Color(red: 0.2, green: 0.95, blue: 0.6)
                          : Color.white.opacity(0.25))
                    .frame(width: 7, height: 7)
                Text(bridge.isRunning
                     ? (bridge.address.isEmpty ? "局域网接口已启动" : "局域网接口已启动 · \(bridge.address)")
                     : "局域网接口未启动")
                    .font(.system(size: 13 * AppTheme.fontScale))
                    .foregroundColor(bridge.isRunning ? Color(red: 0.3, green: 0.9, blue: 0.55) : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if bridge.isRunning && bridge.clientCount > 0 {
                    Text("\(bridge.clientCount) 个连接")
                        .font(.system(size: 12 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                }
            }
            Text("广播名 \(LocalAPI.serviceName) · 序列号 \(LocalAPI.serial) · API v\(LocalAPI.version)")
                .font(.system(size: 12 * AppTheme.fontScale))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("重新广播") { WebBridge.shared.refreshAdvertisement() }
                    .buttonStyle(AlienPillButtonStyle())
                Spacer()
            }
            Text("这才是 HA 的接入口：app 在局域网里用 Bonjour 播 _alienmac._tcp，装了 ha-alienware 集成后，HA 会在「设备与服务 → 发现」里自己弹出一张卡片，点确认就连上 13 个灯区、温区、风扇和外设。不用填 broker 地址，也不经过 MQTT。")
                .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("换机、改端口或改了令牌后这里点一下「重新广播」，HA 收到的地址会跟着更新；集成没弹出来时，先确认它已经装好并重启过 HA。")
                .font(.system(size: 13 * AppTheme.fontScale)).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    // MARK: 本机

    private var localCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("本机")
                    .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
                Spacer()
                Text(viewModel.controller.model.shortName)
                    .font(.system(size: 11 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            HStack(spacing: 8) {
                Text(lan.localPort > 0 ? ("http://" + lan.localIP + ":" + String(lan.localPort)) : "服务启动中…")
                    .font(.system(size: 12.5 * AppTheme.fontScale, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .foregroundColor(Color(red: 0.4, green: 0.85, blue: 1.0))
                Button(copiedAddress ? "已复制" : "复制") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("http://\(lan.localIP):\(lan.localPort)", forType: .string)
                    copiedAddress = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copiedAddress = false }
                }
                .buttonStyle(.plain)
                .font(.system(size: 11 * AppTheme.fontScale, weight: .semibold))
                .foregroundColor(Color(red: 0.35, green: 0.9, blue: 1.0))
                Spacer()
                Toggle("允许同网段控制", isOn: $lan.accepting)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 11.5 * AppTheme.fontScale))
            }
            Text("两台机器都装 AlienMAC 并连同一路由，就会自动出现在下面的列表里；关掉开关后对方推过来的指令会被 403 拒绝。")
                .font(.system(size: 11 * AppTheme.fontScale))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    // MARK: 键鼠与剪贴板共享

    private var kvmCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("键鼠与剪贴板共享")
                    .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
                Text(kvm.enabled ? (kvm.capturing ? (kvm.latencyMs > 0 ? "控制对端 · \(kvm.latencyMs)ms" : "正在控制对端")
                                               : (kvm.receiving ? "对端正在控制本机" : "待命"))
                                 : "已关闭")
                    .font(.system(size: 10 * AppTheme.fontScale, weight: .semibold))
                    .foregroundColor(kvm.enabled ? Color(red: 0.2, green: 0.95, blue: 0.6) : .secondary)
                    .padding(.horizontal, 7).padding(.vertical, 2.5)
                    .background(Capsule().fill((kvm.enabled ? Color(red: 0.2, green: 0.95, blue: 0.6) : Color.gray).opacity(0.15)))
                Spacer()
                Toggle("", isOn: $kvm.enabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
            }

            HStack(spacing: 10) {
                Text("对端在屏幕的")
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                PillSegmented(options: ShareSide.allCases.map { ($0, $0.title) },
                              selection: $kvm.side, compact: true)
                .frame(width: 150)
                Text("鼠标顶到这一侧边缘就会滑到另一台电脑")
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                Spacer()
            }

            HStack(spacing: 10) {
                Text("共享剪贴板")
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                Toggle("", isOn: $kvm.clipboardEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                Text("复制文本、图片或文件，另一台直接 ⌘V 粘贴")
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                Spacer()
                if kvm.eventsSent > 0 {
                    Text("已发 \(kvm.eventsSent) 个输入事件")
                        .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.secondary.opacity(0.8))
                }
                if !kvm.lastClipSummary.isEmpty {
                    Text(kvm.lastClipSummary)
                        .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(Color(red: 0.4, green: 0.9, blue: 1.0).opacity(0.8))
                }
                // 收到的文件落在 ~/Library/Caches/AlienMAC/clip，路径太深，给个直达入口
                if !kvm.lastClipDir.isEmpty {
                    Button("在访达中显示") { kvm.revealLastClip() }
                        .buttonStyle(.plain)
                        .font(.system(size: 10 * AppTheme.fontScale, weight: .semibold))
                        .foregroundColor(Color(red: 0.35, green: 0.9, blue: 1.0))
                }
            }

            // 抓取期间守前台：失焦那段时间系统藏不住光标，指针会在两台同时动。
            // 打开后 App 会把前台抢回来（吞输入期间本来也点不到别处）；关掉只是牺牲这一层保护。
            HStack(spacing: 10) {
                Text("抓取时守前台")
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                Toggle("", isOn: $kvm.keepFocusEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                Text(kvm.keepFocusEnabled
                     ? "控着对端时自动留在前台，指针不会显形"
                     : "允许抓取中切去看别的 App，那段时间本机指针会露出来")
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(kvm.keepFocusEnabled ? .secondary : .orange.opacity(0.9))
                Spacer()
            }

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: kvm.axTrusted ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundColor(kvm.axTrusted ? Color(red: 0.2, green: 0.95, blue: 0.6) : .orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text(kvm.axTrusted
                         ? "已获辅助功能权限，键鼠可以跨屏；两台都需开启才双向生效。"
                         : (kvm.axState == .stale
                            ? "辅助功能授权已失效（签名变过，系统里的旧授权对不上这个程序）"
                            : "跨屏键鼠需要在「系统设置 › 隐私与安全性 › 辅助功能」里勾选 AlienMAC"))
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !kvm.axHint.isEmpty {
                        Text(kvm.axHint)
                            .font(.system(size: 10 * AppTheme.fontScale))
                            .foregroundColor(.orange.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    // 抓取期间本机输入全被吞掉，必须留一条本地的自救说明
                    Text("控着对端时连按两下 Esc，可立刻把控制权退回本机。")
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundColor(.secondary.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if !kvm.axTrusted {
                    Button("复检") { kvm.refreshAX() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11 * AppTheme.fontScale, weight: .semibold))
                        .foregroundColor(.secondary)
                    // 签名变过以后旧授权条目对不上当前程序，开关往往点不动；
                    // 这个按钮直接清掉旧条目并重新申请，设置页里只需拨一次开关
                    Button("重置授权") {
                        kvm.resetAXGrant()
                        kvm.requestAccessibility()
                        kvm.openAccessibilitySettings()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11 * AppTheme.fontScale, weight: .semibold))
                    .foregroundColor(.orange)
                    Button("去授权") {
                        kvm.requestAccessibility()
                        kvm.openAccessibilitySettings()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11 * AppTheme.fontScale, weight: .semibold))
                    .foregroundColor(Color(red: 0.35, green: 0.9, blue: 1.0))
                }
            }

            diagSection
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    // MARK: 键鼠共享诊断（内嵌，不弹窗）

    /// 体检结果原本只能靠 /api/kvm/selftest 在终端里看，重签后想确认「是不是旧授权对不上」
    /// 得来回切窗口。这里把它直接铺进卡片，报告可整段复制给对端核对。
    private var diagSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("诊断")
                    .font(.system(size: 11.5 * AppTheme.fontScale, weight: .semibold))
                    .foregroundColor(.secondary)
                Button(diagLines.isEmpty ? "运行体检" : "重新体检") {
                    runDiag()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5 * AppTheme.fontScale, weight: .semibold))
                .foregroundColor(Color(red: 0.35, green: 0.9, blue: 1.0))
                if !diagLines.isEmpty {
                    Button(diagCopied ? "已复制" : "复制报告") {
                        var text = diagLines.joined(separator: "\n")
                        if !peerNote.isEmpty { text += "\n" + peerNote }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        diagCopied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { diagCopied = false }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5 * AppTheme.fontScale, weight: .semibold))
                    .foregroundColor(diagCopied ? Color(red: 0.2, green: 0.95, blue: 0.6) : .secondary)
                }
                Button(peerProbing ? "查询中…" : "查对端") { probePeer() }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5 * AppTheme.fontScale, weight: .semibold))
                    .foregroundColor(.secondary)
                    .disabled(peerProbing)
                // 抓取/交还出错时指针可能被留在「透明光标」或隐藏计数里，这里给一条手动回来的路
                Button("恢复光标") { KVMService.shared.restoreCursorNow() }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5 * AppTheme.fontScale, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                if diagLines.isEmpty {
                    Text("查通道通不通、权限真不真、这版程序的签名指纹")
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundColor(.secondary.opacity(0.75))
                }
            }
            if !diagLines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(diagLines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(diagColor(for: line))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !peerNote.isEmpty {
                        Text(peerNote)
                            .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(peerNote.contains("未授权") || peerNote.contains("对不上") || peerNote.contains("没回应")
                                             ? .orange : Color(red: 0.2, green: 0.95, blue: 0.6))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.18)))
            }
        }
        .padding(.top, 2)
    }

    /// 只按报告里的关键字上色：结论行最重，出问题的那几行给橙，其余压成次要色
    private func diagColor(for line: String) -> Color {
        if line.hasPrefix("结论：") { return Color(red: 0.35, green: 0.9, blue: 1.0) }
        if line.contains("❌") || line.contains("没起来") || line.contains("未授权")
            || line.contains("已失效") || line.contains("对不上") || line.contains("有漏") {
            return .orange
        }
        return .secondary
    }

    private func runDiag() {
        let report = KVMService.shared.selfTestReport()
        let text = (report["report"] as? String) ?? ""
        diagLines = text.isEmpty ? ["体检没返回内容"] : text.components(separatedBy: "\n")
        diagCopied = false
    }

    /// 问对端要它自己的体检：分不清是谁的问题时，这一步最快。
    private func probePeer() {
        peerProbing = true
        peerNote = "正在问对端…"
        KVMService.shared.probePeer { health in
            DispatchQueue.main.async {
                peerProbing = false
                guard let health else {
                    peerNote = "对端没回应（不在线、端口没起来，或版本太老没有体检接口）"
                    return
                }
                let axText = health.trusted ? "已授权"
                    : (health.axState == "stale" ? "旧授权对不上，要去它那台点重置授权" : "未授权，要去它那台勾选")
                var s = "对端 \(health.host)：辅助功能 \(axText)，键盘监听 \(health.tapLayer.isEmpty ? "未知" : health.tapLayer)"
                let mine = KVMService.shared.selfSigningDigest().cdhash
                if !health.cdhash.isEmpty {
                    s += "，签名 \(String(health.cdhash.prefix(12)))…"
                    if !mine.isEmpty {
                        s += mine == health.cdhash ? "（与本机同一份）" : "（与本机不同，各自签各自的，不影响）"
                    }
                }
                peerNote = s
            }
        }
    }

    // MARK: 对端列表

    private var peerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("发现的设备")
                    .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
                Spacer()
                Text(lan.peers.isEmpty ? "0 台" : "\(lan.peers.count) 台")
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
            }
            HStack(spacing: 8) {
                Text(lan.discoveryStatus)
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary.opacity(0.85))
                    .lineLimit(2)
                Spacer()
                if lan.scanning {
                    ProgressView().controlSize(.small)
                }
                actionButton("扫描网段", icon: "dot.radiowaves.left.and.right", tint: Color(red: 0.36, green: 0.82, blue: 1.0)) {
                    lan.scanSubnet()
                }
            }
            if lan.peers.isEmpty {
                Text("还没有发现其它 AlienMAC。三件事最容易挡发现：系统设置→隐私与安全性→本地网络 里给 AlienMAC 打开；双方在同一 Wi-Fi 且路由器没开 AP 隔离；对方的「允许同网段控制」是开的。都确认还不行，点「扫描网段」或直接填 IP。")
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(lan.peers) { peer in
                    peerRow(peer)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    private func discoveryTag(_ by: String) -> String {
        switch by {
        case "scan": return "扫描"
        case "beacon": return "广播"
        case "manual": return "手动"
        default: return "Bonjour"
        }
    }

    private func peerRow(_ peer: LanPeer) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Circle()
                    .fill(peer.reachable ? Color(red: 0.2, green: 0.95, blue: 0.6) : Color.white.opacity(0.25))
                    .frame(width: 7, height: 7)
                Text(peer.name)
                    .font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
                    .lineLimit(1)
                Text(peer.modelName.isEmpty ? "未接 AlienFX" : peer.modelName)
                    .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.secondary)
                Spacer()
                Text(peer.host + ":" + String(peer.port))
                    .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.75))
                Text(discoveryTag(peer.foundBy))
                    .font(.system(size: 9 * AppTheme.fontScale))
                    .foregroundColor(.secondary.opacity(0.7))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.white.opacity(0.06), in: Capsule())
            }
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(peer.effectName.isEmpty ? "—" : peer.effectName) · \(peer.brightness)%" + (peer.lightsOff ? " · 已关灯" : ""))
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                    if !peer.aw558Summary.isEmpty {
                        Text(peer.aw558Summary)
                            .font(.system(size: 10 * AppTheme.fontScale))
                            .foregroundColor(Color(red: 0.72, green: 0.55, blue: 1.0).opacity(0.9))
                    }
                }
                Spacer()
                if peer.paused {
                    Text("对方已拒绝")
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundColor(.orange)
                }
                if lan.syncIDs.contains(peer.id) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.left.arrow.right.circle.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("双向同步")
                            .font(.system(size: 10 * AppTheme.fontScale, weight: .medium))
                    }
                    .foregroundColor(Color(red: 0.2, green: 0.95, blue: 0.6))
                    .padding(.horizontal, 7).padding(.vertical, 3.5)
                    .background(Capsule().fill(Color(red: 0.2, green: 0.95, blue: 0.6).opacity(0.12)))
                    .overlay(Capsule().stroke(Color(red: 0.2, green: 0.95, blue: 0.6).opacity(0.35), lineWidth: 0.8))
                    .help("发现后自动建立；任意一端改灯效都会同步到另一端")
                    Button {
                        lan.toggleSync(peer)
                    } label: {
                        Image(systemName: "pause.circle")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("暂停与这台的双向同步")
                } else {
                    actionButton("恢复同步", icon: "arrow.left.arrow.right", tint: Color(red: 0.36, green: 0.82, blue: 1.0)) {
                        lan.toggleSync(peer)
                    }
                }
                Button {
                    lan.remove(peer)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("从列表移除")
            }
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Color.white.opacity(0.07), lineWidth: 1))
    }

    private func actionButton(_ title: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 9.5, weight: .semibold))
                Text(title).font(.system(size: 10 * AppTheme.fontScale, weight: .medium))
            }
            .foregroundColor(tint)
            .padding(.horizontal, 7).padding(.vertical, 3.5)
            .background(Capsule().fill(tint.opacity(0.14)))
            .overlay(Capsule().stroke(tint.opacity(0.40), lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }

    // MARK: 手动添加

    private var manualCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("手动添加")
                .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
            HStack(spacing: 8) {
                TextField("对方 IP，例如 192.168.1.23", text: $manualHost)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                TextField("端口", text: $manualPort)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 62)
                    .font(.system(size: 11.5 * AppTheme.fontScale, design: .monospaced))
                Button("添加") {
                    lan.addManual(host: manualHost, port: Int(manualPort) ?? 8899)
                    manualHost = ""
                }
                .buttonStyle(AlienPillButtonStyle(prominent: true))
                .controlSize(.small)
            }
            Text("对方端口在它的「手机访问」页或本页地址里能看到，默认 8899。")
                .font(.system(size: 10.5 * AppTheme.fontScale))
                .foregroundColor(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    private var tipsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("双向同步怎么用")
                .font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
            tip("1", "两台都装 2.16.0 以上版本，连同一路由；Bonjour 自动发现，不需要记 IP。")
            tip("2", "发现对端后自动建立双向同步，不再需要点按钮；任意一台改灯效，另一台立刻跟随。")
            tip("3", "对端插着 AW558 时，外设页会出现它的鼠标条目，点「控制这台」即可远程改 DPI、灯效和亮度。")
            tip("4", "不想被跟随时点行尾的暂停；每份状态带递增序号，迟到的旧包会被丢掉，新设置不会被盖回去。")
            tip("5", "跨屏键鼠默认开启、两台都授权辅助功能后生效：鼠标撞到设定方向的那条边就滑到另一台，键盘同步过去；剪贴板文本、图片、文件（单个 ≤20MB）自动互传，另一台直接 ⌘V。")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    private func tip(_ index: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(index)
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundColor(Color(red: 0.35, green: 0.9, blue: 1.0))
                .frame(width: 12, height: 12)
                .background(Circle().fill(Color(red: 0.35, green: 0.9, blue: 1.0).opacity(0.16)))
            Text(text)
                .font(.system(size: 11 * AppTheme.fontScale))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.045))
    }
}
