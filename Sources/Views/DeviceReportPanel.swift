//
//  DeviceReportPanel.swift
//  AlienMAC
//
//  右下角「提交设备」浮层。用户点一下 → 本地采集 → 预览 JSON →
//  三种出口：复制 / 存桌面 / 直接打开预填好的 GitHub issue。
//  不弹独立窗口，全部内嵌在当前界面右下角。
//

import SwiftUI
import AppKit

struct DeviceReportPanel: View {
    @Binding var isOpen: Bool

    @State private var payload: DeviceReportPayload?
    @State private var preview = ""
    @State private var flash = ""
    @State private var submissions = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("提交本机设备信息")
                    .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
                Spacer()
                Button {
                    isOpen = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .padding(5)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
            }

            Text("把这份报告发给我，我就能把你这台机型的灯区/协议并进 App。只含设备识别字段，不含用户名、路径与按键内容。")
                .font(.system(size: 10.5 * AppTheme.fontScale))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            identity

            ScrollView {
                Text(preview)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Color.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 150)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color.black.opacity(0.35)))

            HStack(spacing: 8) {
                PanelPillButton(title: "发到 GitHub", icon: "paperplane.fill", kind: .primary) { submit() }
                PanelPillButton(title: "复制 JSON", icon: "doc.on.doc") { copy() }
                PanelPillButton(title: "存到桌面", icon: "arrow.down.circle") { save() }
                Spacer()
            }

            HStack(spacing: 6) {
                if !flash.isEmpty {
                    Text(flash)
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundStyle(.green)
                        .lineLimit(2)
                }
                Spacer()
                if submissions > 0 {
                    Text("已收录 \(submissions) 份他人提交")
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(width: 360)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.1)))
        )
        .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
        .onAppear {
            collect()
            submissions = DeviceReportService.loadSubmissions().count
        }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 3) {
            row("机型", payload?.modelMatch["name"] ?? "未识别")
            row("VID:PID", "\(payload?.chassis["vid"] ?? "----"):\(payload?.chassis["pid"] ?? "----")")
            row("协议族", payload?.chassis["proto"] ?? "—")
            row("灯区", payload?.modelMatch["zones"] ?? "—")
            if let confidence = payload?.modelMatch["confidence"], !confidence.isEmpty {
                // 判定有多硬直接写出来：产品名对上、还是只有 PID 拓扑推断
                row("判定", confidence)
            }
            if let controllers = payload?.modelMatch["controllers"], !controllers.isEmpty {
                row("控制器", controllers)
            }
            row("SMBIOS", payload?.system["smbios"] ?? "未读到")
            if let candidates = payload?.modelMatch["candidates"], !candidates.isEmpty {
                // 同一个 PID 对上多款机器时把候选亮出来，别让人以为已经认准了
                row("候选机型", candidates)
            }
            row("HID 设备", "\(payload?.hid.count ?? 0) 个")
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(spacing: 8) {
            Text(k)
                .font(.system(size: 10 * AppTheme.fontScale))
                .foregroundStyle(.secondary)
                .frame(width: 62, alignment: .leading)
            Text(v)
                .font(.system(size: 10.5 * AppTheme.fontScale, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    private func collect() {
        let p = DeviceReportService.collect()
        payload = p
        preview = DeviceReportService.json(p)
    }

    private func submit() {
        guard let payload else { return }
        // 先落一份到 App 支持目录：即使 GitHub 打不开，文件也已经在
        _ = DeviceReportService.storeSubmission(payload)
        submissions = DeviceReportService.loadSubmissions().count
        if let url = DeviceReportService.issueURL(payload) {
            NSWorkspace.shared.open(url)
            flash = "已在浏览器打开预填好的提交页，点 Create 即可"
        } else {
            flash = "生成提交链接失败，用「复制 JSON」发给我也行"
        }
    }

    private func copy() {
        guard let payload else { return }
        DeviceReportService.copyToPasteboard(payload)
        flash = "JSON 已复制到剪贴板"
    }

    private func save() {
        guard let payload else { return }
        if let url = DeviceReportService.writeToDesktop(payload) {
            flash = "已存到 \(url.lastPathComponent)"
        } else {
            flash = "保存失败"
        }
    }
}

/// 底栏胶囊按钮：GitHub 之后、版本号之前，点开「提交本机设备信息」浮层
struct DeviceReportBadge: View {
    var action: () -> Void
    @State private var hover = false

    private let tint = Color(red: 0.36, green: 0.95, blue: 0.58)

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "paperplane")
                    .font(.system(size: 11, weight: .semibold))
                Text("提交设备")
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
        .onHover { hover = $0 }
        .help("把这台机器的 Alienware 设备信息一键提交给作者")
    }
}
