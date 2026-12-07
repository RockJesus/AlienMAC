//
//  CompatPanel.swift
//  AlienMAC
//
//  「兼容」页：全机型 / 全外设 Mock 覆盖矩阵 + 设备提交入口。
//  矩阵是纯本地计算（不碰 HID），跑一次几百毫秒，所以点按钮即跑，不用进度条。
//

import SwiftUI
import AppKit

struct CompatPanel: View {
    @State private var report: CompatReport?
    @State private var filter: CompatStatus? = nil
    @State private var running = false
    @State private var group = "机型"
    @State private var exportNote = ""

    private var shownRows: [CompatRow] {
        guard let report else { return [] }
        return report.rows(in: group).filter { filter == nil || $0.status == filter }
    }

    var body: some View {
        GeometryReader { geo in
            // 嵌在调试页里时可用宽度只有全页的一半左右，统计卡/选择器要跟着收窄，
            // 否则「导出」会被切掉、74.2% 那张卡会顶到窗口边缘。
            let compact = geo.size.width < 780
            ScrollView {
                VStack(alignment: .leading, spacing: PanelMetrics.cardSpacing) {
                    header(compact)
                    if let report { stats(report, compact) }
                    picker(compact)
                    table(compact)
                    if !exportNote.isEmpty {
                        Text(exportNote)
                            .font(.system(size: 11 * AppTheme.fontScale))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(compact ? 14 : PanelMetrics.pagePadding)
            }
        }
        .onAppear { if report == nil { run() } }
    }

    private func header(_ compact: Bool) -> some View {
        if compact {
            return AnyView(
                HStack(spacing: 8) {
                    Text("兼容覆盖")
                        .font(.system(size: 14 * AppTheme.fontScale, weight: .semibold))
                    Spacer(minLength: 8)
                    PanelPillButton(title: running ? "运行中…" : "重跑", icon: "play.fill", kind: .primary) { run() }
                    PanelPillButton(title: "导出", icon: "square.and.arrow.up") { export() }
                }
            )
        }
        return AnyView(
            PanelPageHeader(title: "兼容覆盖",
                            subtitle: "内置机型库与外设库逐条走真实组包路径，再用 Mock 设备解回来比对") {
                HStack(spacing: 8) {
                    PanelPillButton(title: running ? "运行中…" : "重跑矩阵", icon: "play.fill", kind: .primary) { run() }
                    PanelPillButton(title: "导出", icon: "square.and.arrow.up") { export() }
                }
            }
        )
    }

    private func stats(_ r: CompatReport, _ compact: Bool) -> some View {
        let pad: CGFloat = compact ? 9 : 14
        let big: CGFloat = compact ? 17 : 22
        let small: CGFloat = compact ? 9.5 : 10.5
        return HStack(spacing: compact ? 7 : 10) {
            statCard("通过", r.passCount, .green, pad: pad, big: big, small: small)
            statCard("待验证", r.inferCount, .orange, pad: pad, big: big, small: small)
            statCard("失败", r.failCount, .red, pad: pad, big: big, small: small)
            statCard("未覆盖", r.skipCount, .secondary, pad: pad, big: big, small: small)
            VStack(alignment: .leading, spacing: 2) {
                Text(String(format: "%.1f%%", r.coveredRatio * 100))
                    .font(.system(size: big * AppTheme.fontScale, weight: .semibold, design: .rounded))
                Text(compact ? "覆盖 · 共 \(r.total) 条" : "可下发覆盖 · 共 \(r.total) 条")
                    .font(.system(size: small * AppTheme.fontScale))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, pad).padding(.vertical, pad - 2)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))
            .fixedSize()
            Spacer(minLength: 0)
        }
    }

    private func statCard(_ title: String, _ value: Int, _ color: Color,
                          pad: CGFloat, big: CGFloat, small: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(value)")
                .font(.system(size: big * AppTheme.fontScale, weight: .semibold, design: .rounded))
                .foregroundStyle(color)
            Text(title)
                .font(.system(size: small * AppTheme.fontScale))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, pad).padding(.vertical, pad - 2)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))
        .fixedSize()
    }

    @ViewBuilder
    private func picker(_ compact: Bool) -> some View {
        let statusPick = PillSegmented(options: statusOptions, selection: Binding(
            get: { filter.map { $0.rawValue } ?? "all" },
            set: { filter = $0 == "all" ? nil : CompatStatus(rawValue: $0) }
        ))
        if compact {
            VStack(alignment: .leading, spacing: 8) {
                PillSegmented(options: groupOptions, selection: $group)
                    .frame(width: 300)
                HStack(spacing: 8) {
                    statusPick.frame(width: 300)
                    Text("\(shownRows.count) 条")
                        .font(.system(size: 11 * AppTheme.fontScale))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
            }
        } else {
            HStack(spacing: 10) {
                PillSegmented(options: groupOptions, selection: $group).frame(width: 300)
                statusPick.frame(width: 320)
                Spacer()
                Text("\(shownRows.count) 条")
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var groupOptions: [(String, String)] {
        guard let report else { return [("机型", "机型")] }
        return report.groups.map { ($0, $0) }
    }

    private var statusOptions: [(String, String)] {
        [("all", "全部"), (CompatStatus.pass.rawValue, "通过"),
         (CompatStatus.infer.rawValue, "待验证"),
         (CompatStatus.fail.rawValue, "失败"),
         (CompatStatus.skip.rawValue, "未覆盖")]
    }

    private func table(_ compact: Bool) -> some View {
        GeometryReader { geo in
            // 定宽列 + 说明吃剩余宽度。协议族并进「结果」列，省下来的宽度全给说明，
            // 否则「187C:0550 · 0D62:0A1C」和说明都会截断。
            // 嵌在调试页里可用宽度只有一半，列宽要跟着收，不然名称会被切掉。
            let nameW: CGFloat = compact ? 148 : 140
            let idW: CGFloat = compact ? 92 : 146
            let numW: CGFloat = compact ? 46 : 56
            let stW: CGFloat = compact ? 48 : 74
            let reasonW = max(compact ? 56 : 120,
                              geo.size.width - 24 - (nameW + idW + numW + stW))

            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Text("名称").frame(width: nameW, alignment: .leading)
                    Text("标识").frame(width: idW, alignment: .leading)
                    Text(compact ? "灯" : "灯/帧").frame(width: numW, alignment: .leading)
                    Text(compact ? "结果" : "协议 / 结果").frame(width: stW, alignment: .leading)
                    Text("说明").frame(width: reasonW, alignment: .leading)
                }
                .font(.system(size: 10.5 * AppTheme.fontScale, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.vertical, 7)
                Divider().opacity(0.25)

                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(shownRows) { row in
                            HStack(spacing: 0) {
                                text(row.name, nameW)
                                text(compact ? (row.detail.components(separatedBy: " · ").first ?? row.detail) : row.detail,
                                     idW, mono: true)
                                text("\(row.lights)/\(row.frames)", numW, mono: true)
                                HStack(spacing: compact ? 3 : 5) {
                                    if !compact {
                                        Text(row.family)
                                            .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 22, alignment: .leading)
                                    }
                                    Text(row.status.title)
                                        .font(.system(size: 9.5 * AppTheme.fontScale, weight: .medium))
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(Capsule().fill(color(row.status).opacity(0.16)))
                                        .foregroundStyle(color(row.status))
                                        .fixedSize()
                                    Spacer(minLength: 0)
                                }
                                .frame(width: stW, alignment: .leading)
                                text(row.reason, reasonW, secondary: true, lines: 2)
                            }
                            .padding(.vertical, 6)
                            Divider().opacity(0.12)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
        }
        .frame(minHeight: 260)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.035)))
    }

    private func text(_ value: String, _ width: CGFloat,
                      mono: Bool = false, secondary: Bool = false,
                      lines: Int = 1) -> some View {
        Text(value)
            .font(.system(size: (mono ? 10 : 11) * AppTheme.fontScale,
                          weight: .regular,
                          design: mono ? .monospaced : .default))
            .foregroundStyle(secondary ? Color.secondary : Color.primary)
            .lineLimit(lines)
            .truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: width - 8, alignment: .leading)
    }

    private func color(_ s: CompatStatus) -> Color {
        switch s {
        case .pass:  return .green
        case .infer: return .orange
        case .fail:  return .red
        case .skip:  return .secondary
        }
    }

    private func run() {
        running = true
        DispatchQueue.global(qos: .userInitiated).async {
            let r = CompatMatrix.run()
            DispatchQueue.main.async {
                report = r
                running = false
                if !r.groups.contains(group) { group = r.groups.first ?? "机型" }
            }
        }
    }

    private func export() {
        guard let report else { return }
        let html = CompatMatrix.html(report)
        let desk = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        let url = desk.appendingPathComponent("AlienMAC-兼容性总览.html")
        do {
            try html.write(to: url, atomically: true, encoding: .utf8)
            exportNote = "已导出到 \(url.path)"
            NSWorkspace.shared.open(url)
        } catch {
            exportNote = "导出失败：\(error.localizedDescription)"
        }
    }
}
