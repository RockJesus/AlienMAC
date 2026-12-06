//
//  MobileAccessView.swift
//  AlienMAC
//
//  手机访问弹窗：二维码 + 局域网地址，扫码即开，不用手输 IP
//

import SwiftUI
import AppKit

struct MobileAccessView: View {

    /// true = 嵌在右侧面板里（玻璃底、无独立黑底、没有「完成」按钮）
    var inline: Bool = false

    @ObservedObject var bridge = WebBridge.shared
    @ObservedObject var port80 = Port80Bridge.shared
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    /// 令牌是本机 UserDefaults 里的值，改了要手动同步给界面才会刷新
    @State private var localToken = LocalAPI.token

    var body: some View {
        VStack(alignment: .leading, spacing: PanelMetrics.cardSpacing) {
            PanelPageHeader(title: "手机访问", subtitle: "同一 Wi-Fi 下扫码即开，不用装 App、不用输 IP") {
                statusPill
            }

            HStack(alignment: .top, spacing: 14) {
                qrBox

                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("访问域名").font(.system(size: 12)).foregroundColor(.secondary)
                        Text(bridge.address.isEmpty ? "正在启动服务…" : bridge.address)
                            .font(.system(size: 16, weight: .semibold, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .foregroundStyle(LinearGradient(colors: [Color(red: 0.3, green: 0.95, blue: 1),
                                                                      Color(red: 0.75, green: 0.5, blue: 1)],
                                                           startPoint: .leading, endPoint: .trailing))
                        Text(bridge.ipAddress.isEmpty ? "" : "备用直连 \(bridge.ipAddress)")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                    }

                    HStack(spacing: 8) {
                        smallButton(copied ? "已复制" : "复制", icon: copied ? "checkmark" : "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(bridge.address, forType: .string)
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
                        }
                        smallButton("打开网页", icon: "safari") {
                            if let url = URL(string: bridge.address) { NSWorkspace.shared.open(url) }
                        }
                        smallButton("IP", icon: "network") {
                            if let url = URL(string: bridge.ipAddress) { NSWorkspace.shared.open(url) }
                        }
                    }

                    port80Row

                    haDiscoveryRow

                    Text(bridge.clientCount > 0 ? "已连接 \(bridge.clientCount) 台设备，改动实时双向同步" :
                            "等待手机扫码连接 · 页面里的机身建模与 app 实时同步")
                        .font(.system(size: 12))
                        .foregroundColor(bridge.clientCount > 0 ? Color(red: 0.2, green: 0.95, blue: 0.6) : .secondary)

                    Text(port80.enabled
                         ? "提示：手机和这台 Mac 连同一个路由器，直接打开上面的域名即可，不用带端口。域名解析不了时点「IP」用直连地址。"
                         : "提示：默认地址带端口。想只输入域名，就点上面的「启用」把 80 端口借过来（要输一次管理员密码，随时可停用）。")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if inline {
                inlineCapabilityCard
                inlineSecurityCard
            } else {
                HStack {
                    Spacer()
                    Button("完成") { MobileAccessWindow.shared.close() }
                        .buttonStyle(AlienPillButtonStyle(prominent: true))
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(inline ? 18 : 16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background {
            if !inline {
                ZStack {
                    Color.black.opacity(0.92)
                    RadialGradient(colors: [Color(red: 0.05, green: 0.16, blue: 0.30).opacity(0.9), .clear],
                                   center: .topLeading, startRadius: 10, endRadius: 520)
                }
            }
        }
    }

    /// 内联页面用：手机端实际能操作什么，避免只看到二维码不知道能干嘛
    private var inlineCapabilityCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("手机端能做什么")
                .font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
            ForEach([
                ("paintpalette", "选灯区、调色、换效果，改动实时回到本机灯光"),
                ("square.grid.2x2", "套用预设与官方主题，和桌面端同一份配置"),
                ("thermometer.medium", "看 CPU / GPU / 风扇读数，只读不写 EC"),
                ("camera", "摄像头预览与在场判定（需在本机授权）")
            ], id: \.0) { row in
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: row.0)
                        .font(.system(size: 11))
                        .foregroundColor(.cyan.opacity(0.8))
                        .frame(width: 16)
                    Text(row.1)
                        .font(.system(size: 11 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.045)))
    }

    /// 内联页面用：把「只在局域网」讲清楚
    private var inlineSecurityCard: some View {
        HStack(spacing: 9) {
            Image(systemName: "wifi.shield")
                .font(.system(size: 13))
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("只在本机局域网")
                    .font(.system(size: 11.5 * AppTheme.fontScale, weight: .medium))
                Text("二维码只编码这台 Mac 的地址，音频/画面不出内网；关掉服务或退出 App 即断")
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.045)))
    }

    /// HA 自动发现：不用在这里做任何配置，卡片只把「广播名 + 是否需要令牌」亮出来。
    /// 生成令牌是为了 wifi 里有不认识的设备时还能守住接口。
    private var haDiscoveryRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color(red: 0.3, green: 0.95, blue: 1))
                VStack(alignment: .leading, spacing: 2) {
                    // 卡片右侧被令牌按钮占掉一块，标题再长就会折成两行，缩成 HA 缩写刚好一行
                    Text("HA 可自动发现")
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    Text(LocalAPI.authRequired ? "已开令牌校验" : "内网免令牌")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    // 广播名单独一行：挤在同一行会被截成「…02HM3Y2PN5T」，序列号认不出来就没法手动核对
                    Text(LocalAPI.serviceName)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(Color(red: 0.3, green: 0.95, blue: 1).opacity(0.9))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .layoutPriority(1)
                Spacer(minLength: 6)
                Button(LocalAPI.authRequired ? "取消令牌" : "生成令牌") {
                    LocalAPI.token = LocalAPI.authRequired ? "" : Self.makeToken()
                    localToken = LocalAPI.token
                    WebBridge.shared.refreshAdvertisement()
                }
                .buttonStyle(AlienPillButtonStyle())
                .controlSize(.small)
                .fixedSize()
            }

            if localToken.isEmpty {
                Text("HA 装好 ha-alienware 集成后，在「添加集成」里会出现这台机器，点一下就能加。")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 8) {
                    Text(localToken)
                        .font(.system(size: 10.5, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                    Button("复制") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(localToken, forType: .string)
                    }
                    .buttonStyle(AlienPillButtonStyle())
                    .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
    }

    /// 只够内网用的长度：24 个十六进制字符，肉眼抄得动，猜不出来
    private static func makeToken() -> String {
        let raw = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        return String((raw + raw).prefix(24))
    }

    private var port80Row: some View {        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: port80.enabled ? "checkmark.seal.fill" : "number.slash")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(port80.enabled ? Color(red: 0.2, green: 0.95, blue: 0.6) : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(port80.enabled ? "无端口访问已开" : "不要端口号？")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(.primary)
                    Text(port80.enabled ? "手机直接输 \(bridge.address.replacingOccurrences(of: "http://", with: "")) 就能打开"
                         : "把 80 端口借给 app，手机就不用输 :\(WebBridge.shared.currentPort)")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button(port80.enabled ? "停用" : "启用") {
                    if port80.enabled { port80.disable() } else { port80.enable() }
                }
                .buttonStyle(AlienPillButtonStyle())
                .controlSize(.small)
                .disabled(port80.busy)
            }
            if !port80.message.isEmpty {
                Text(port80.message)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
    }

    private var statusPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(bridge.isRunning ? Color(red: 0.2, green: 0.95, blue: 0.6) : Color.orange)
                .frame(width: 7, height: 7)
                .shadow(color: bridge.isRunning ? .green : .orange, radius: 4)
            Text(bridge.isRunning ? "服务已开启" : "启动中…")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.08), lineWidth: 1))
    }

    private var qrBox: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.white)
                .frame(width: 186, height: 186)
            // 开了 80 端口通道就编码「纯域名」；没开时仍用 IP，保证一扫就开
            let qrText = port80.enabled ? bridge.address : (bridge.ipAddress.isEmpty ? bridge.address : bridge.ipAddress)
            if let image = WebBridge.qrImage(qrText, size: 188),
               bridge.isRunning {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 168, height: 168)
            } else {
                ProgressView()
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.cyan.opacity(0.45), lineWidth: 1)
        )
        .shadow(color: Color.cyan.opacity(0.25), radius: 16)
    }

    private func smallButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 12, weight: .medium))
                Text(title).font(.system(size: 12.5, weight: .medium))
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}


/// 独立浮动窗口：点按钮弹出，不遮挡也不阻塞主界面
final class MobileAccessWindow: NSWindowController {

    static let shared = MobileAccessWindow()

    private convenience init() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 540, height: 466),
                            styleMask: [.titled, .closable, .fullSizeContentView, .utilityWindow],
                            backing: .buffered,
                            defer: false)
        panel.title = "手机访问"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        panel.backgroundColor = .black
        panel.contentView = NSHostingView(rootView: MobileAccessView())
        panel.setContentSize(NSSize(width: 540, height: 466))
        // 贴右侧摆放，不压住中间的 3D 机身
        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            panel.setFrameTopLeftPoint(NSPoint(x: visible.maxX - 556, y: visible.maxY - 40))
        }
        self.init(window: panel)
    }

    func show() {
        guard let window = window else { return }
        if !window.isVisible, let screen = NSScreen.main {
            let visible = screen.visibleFrame
            window.setFrameTopLeftPoint(NSPoint(x: visible.maxX - 556, y: visible.maxY - 40))
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
