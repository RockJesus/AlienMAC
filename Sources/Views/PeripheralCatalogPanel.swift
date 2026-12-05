//
//  PeripheralCatalogPanel.swift
//  AlienMAC
//
//  设备库面板：225 条 AWCC 授权设备 / 11 款元数据 / 343 条官方灯区
//

import SwiftUI

struct PeripheralCatalogPanel: View {

    /// 内嵌在别的页面里时不显示「关闭」
    var inline: Bool = false
    @ObservedObject private var catalog = PeripheralCatalog.shared
    @ObservedObject private var extensionStore = AWCCExtensionStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var keyword: String = ""
    @State private var category: String = "全部"
    @State private var channel: String = "全部"
    @State private var importNote: String = ""
    @State private var noteOpen = false
    @State private var showModels = ProcessInfo.processInfo.environment["ALIENMAC_MODELS"] == "1"

    private let channels = ["全部", "可下发", "只识别"]

    private static let categoryPriority = ["鼠标", "键盘", "显示器", "耳机", "接收器"]

    private var categories: [String] {
        var list = ["全部", "有元数据"]
        let rest = Set(catalog.devices.map { $0.category }).filter { !list.contains($0) }
        let sorted = rest.sorted { a, b in
            let ia = Self.categoryPriority.firstIndex(of: a) ?? Self.categoryPriority.count
            let ib = Self.categoryPriority.firstIndex(of: b) ?? Self.categoryPriority.count
            if ia != ib { return ia < ib }
            return a < b
        }
        list.append(contentsOf: sorted)
        return list
    }

    private var rows: [CatalogDevice] {
        var list = catalog.search(keyword)
        if category == "有元数据" {
            list = list.filter { catalog.models[$0.model] != nil }
        } else if category != "全部" {
            list = list.filter { $0.category == category }
        }
        switch channel {
        case "可下发": list = list.filter { $0.family.canSend }
        case "只识别": list = list.filter { !$0.family.canSend }
        default: break
        }
        // 授权表里同一条 VID:PID:型号 会重复出现，去掉重复行
        var seen = Set<String>()
        return list.filter { seen.insert($0.id).inserted }
    }

    /// 按类别分段，空段不占位；鼠标 / 键盘排前面，其余按名字
    private var groups: [(String, [CatalogDevice])] {
        let priority = ["鼠标", "键盘", "显示器", "耳机", "接收器"]
        var order: [String] = []
        var bucket: [String: [CatalogDevice]] = [:]
        for row in rows {
            if bucket[row.category] == nil { order.append(row.category) }
            bucket[row.category, default: []].append(row)
        }
        let sorted = order.sorted { a, b in
            let ia = priority.firstIndex(of: a) ?? priority.count
            let ib = priority.firstIndex(of: b) ?? priority.count
            if ia != ib { return ia < ib }
            return a < b
        }
        return sorted.map { ($0, bucket[$0] ?? []) }.filter { !$0.1.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PanelMetrics.headerGap) {
            header

            if showModels {
                Button {
                    showModels = false
                } label: {
                    Label("返回设备库", systemImage: "chevron.left")
                        .font(.system(size: 11.5 * AppTheme.fontScale))
                }
                .buttonStyle(.plain)
                .foregroundColor(.cyan)
                ModelCatalogPanel()
            } else {
                filterBar
                list
                footnote
            }
        }
        .padding(PanelMetrics.pagePadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            if ProcessInfo.processInfo.environment["ALIENMAC_CATALOG_MOUSE"] == "1" {
                keyword = "鼠标"
            }
        }
    }

    // MARK: - 页头

    private var header: some View {
        PanelPageHeader(title: "外设库",
                        subtitle: "\(catalog.devices.count) 外设 · \(catalog.modelCount) 元数据 · \(catalog.ledCount) 灯区") {
            if !extensionStore.profiles.isEmpty {
                Text(verbatim: "6.x 已导入 \(extensionStore.profiles.count)")
                    .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundStyle(.green.opacity(0.9))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.green.opacity(0.10), in: Capsule())
                    .overlay(Capsule().stroke(Color.green.opacity(0.22), lineWidth: 1))
                    .help("AWCC 6.x 提取结果里已收进的外设款数")
            }
            PanelPillButton(title: "机型库 \(ModelCatalog.shared.modelCount)", icon: "laptopcomputer") {
                showModels.toggle()
            }
            PanelPillButton(title: "导入 6.x", icon: "square.and.arrow.down") {
                importExtension()
            }
            if !inline {
                PanelPillButton(title: "关闭", icon: "xmark") {
                    NotificationCenter.default.post(name: .alienClosePanelPage, object: nil)
                    dismiss()
                }
            }
        }
    }

    // MARK: - 过滤条

    private var filterBar: some View {
        VStack(spacing: 8) {
            PanelSearchField(placeholder: "搜型号 / 类别 / VID:PID", text: $keyword)

            HStack(spacing: 6) {
                filterCaption("类别")
                ForEach(categories, id: \.self) { c in
                    chipButton(c, active: category == c) { category = c }
                }
                Spacer(minLength: 0)
                Text(verbatim: "\(rows.count)")
                    .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                filterCaption("通道")
                ForEach(channels, id: \.self) { c in
                    chipButton(c, active: channel == c) { channel = c }
                }
                Spacer(minLength: 0)
            }
        }
    }

    /// 两排筛选的小标题（类别 / 通道），避免两个「全部」分不清
    private func filterCaption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10 * AppTheme.fontScale))
            .foregroundStyle(Color.secondary.opacity(0.6))
            .frame(width: 24, alignment: .leading)
    }

    private func chipButton(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11 * AppTheme.fontScale, weight: active ? .semibold : .regular))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(active ? Color.cyan.opacity(0.22) : Color.white.opacity(0.05)))
                .overlay(Capsule().strokeBorder(active ? Color.cyan.opacity(0.55) : .clear, lineWidth: 1))
                .foregroundStyle(active ? Color.cyan : Color.secondary)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 列表

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(groups, id: \.0) { group in
                    HStack(spacing: 6) {
                        Text(group.0)
                            .font(.system(size: 12 * AppTheme.fontScale, weight: .semibold))
                            .foregroundStyle(.cyan.opacity(0.9))
                        Text(verbatim: "\(group.1.count)")
                            .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
                    }
                    .padding(.top, 8)

                    ForEach(group.1) { row in
                        rowView(row)
                    }
                }
                if rows.isEmpty {
                    Text("没有匹配的外设")
                        .font(.system(size: 11 * AppTheme.fontScale))
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                }
            }
            .padding(.bottom, PanelMetrics.bottomInset)
            .panelScrollGutter()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .mask(
            LinearGradient(stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.94),
                .init(color: .clear, location: 1)
            ], startPoint: .top, endPoint: .bottom)
        )
    }

    /// AWCC 6.x 安装包独占的外设型号（5.2.42 只有 VID/PID，没有灯区与按键元数据）
    private static let awcc6OnlyModels = ["AW420K", "AW920K", "AW320M", "AW620M", "AW720M"]

    private static func needsAWCC6Metadata(_ row: CatalogDevice) -> Bool {
        let text = (row.model + " " + row.codeName + " " + row.category).uppercased()
        if awcc6OnlyModels.contains(where: { text.contains($0) }) { return true }
        return row.category.contains("鼠标") || row.category.contains("键盘")
    }

    private func rowView(_ row: CatalogDevice) -> some View {
        let profile = catalog.models[row.model]
        let ext = extensionStore.profile(vid: row.vid, pid: row.pid)
        return HStack(spacing: 8) {
            // VID:PID 单独成列，完整 id（带型号）进 tooltip，别再被截成半截
            Text(verbatim: String(format: "%04X:%04X", row.vid, row.pid))
                .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .frame(width: 68, alignment: .leading)
                .help(row.id)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.model)
                    .font(.system(size: 12.5 * AppTheme.fontScale, weight: .medium))
                    .lineLimit(1)
                Text(profile != nil
                     ? "\(profile!.leds.count) 灯区 · \(profile!.keys.count) 按键 · 档位 \(profile!.profileSlots)"
                     : (ext?.displayDetail ?? "report \(row.reportID) · \(row.payload)B · \(row.category)"))
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(Color.secondary.opacity(0.65))
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            // 行尾两列固定宽度、右对齐：整列上下成一条竖线
            familyBadge(row)
            statusBadge(profile: profile, ext: ext, row: row)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.white.opacity(profile != nil ? 0.06 : 0.035))
        )
        .help(row.codeName.isEmpty ? row.model : "\(row.model) · \(row.codeName)")
    }

    private func familyBadge(_ row: CatalogDevice) -> some View {
        Text(Self.shortFamily(row.family))
            .font(.system(size: 10 * AppTheme.fontScale, weight: row.family.canSend ? .medium : .regular))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background((row.family.canSend ? Color.cyan : Color.white).opacity(row.family.canSend ? 0.16 : 0.07), in: Capsule())
            .foregroundColor(row.family.canSend ? .cyan : Color.secondary.opacity(0.85))
            .frame(width: 54, alignment: .trailing)
            .lineLimit(1)
            .help(row.family.title + (row.family.canSend ? "，可在本机下发" : "，只做识别与灯区展示"))
    }

    /// 族名压到四个字符内，长名字进 tooltip，不然右列只剩省略号
    private static func shortFamily(_ f: PeripheralFamily) -> String {
        switch f {
        case .mouse5A:    return "0x5A"
        case .keyboardV8: return "键盘 v8"
        case .keyboardV5: return "内置 v5"
        case .chassisV4:  return "整机 v4"
        case .displayV6:  return "显示 v6"
        case .none:       return "无灯效"
        }
    }

    @ViewBuilder
    private func statusBadge(profile: CatalogModelProfile?, ext: AWCCExtensionProfile?, row: CatalogDevice) -> some View {
        Group {
            if profile != nil {
                statusText("元数据", color: .orange)
            } else if ext != nil {
                statusText("6.x 元数据", color: .green)
            } else if Self.needsAWCC6Metadata(row) {
                statusText("6.x 待补", color: Color.secondary.opacity(0.75))
            } else {
                Text("")
            }
        }
        .frame(width: 78, alignment: .trailing)
    }

    private func statusText(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5 * AppTheme.fontScale))
            .lineLimit(1)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundColor(color)
    }

    // MARK: - 脚注

    private var footnote: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { noteOpen.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11))
                        .foregroundColor(.cyan.opacity(0.85))
                    Text("这里列哪些设备、通道那列是什么意思")
                        .font(.system(size: 11.5 * AppTheme.fontScale, weight: .medium))
                    Spacer()
                    if !importNote.isEmpty {
                        Text(importNote)
                            .font(.system(size: 10.5 * AppTheme.fontScale))
                            .foregroundColor(.green)
                            .lineLimit(1)
                    }
                    Image(systemName: noteOpen ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if noteOpen {
                Text("数据源：AWCC 5.2.42 反解设备库 + AWCC 6.14 FXMetadata。这里只列外设：鼠标 / 键盘 / 显示器 / 耳机 / 接收器；笔记本、台式机整机与内置键盘已独立成机型域，点页头「机型库」查看。")
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("通道：鼠标族 0x5A 已硬件验证可直接下发（青色）；键盘 v8、显示器 v6 目前只做识别与灯区展示（灰色）。右侧状态列里「元数据」= 5.2.42 有灯区表，「6.x 元数据」= 已导入 6.x 提取结果，「6.x 待补」= 只有 VID/PID，灯区与按键要从 6.x 安装包补。")
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white.opacity(0.04)))
    }

    private func importExtension() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let added = extensionStore.importFile(url)
        if added == 0 && extensionStore.profiles.isEmpty {
            importNote = "没读到 alienmac.awcc6/1 结构，文件没被采纳"
        } else {
            importNote = "已导入 \(added) 款 6.x 外设：\(extensionStore.sourceVersion.isEmpty ? "版本未知" : extensionStore.sourceVersion)"
        }
    }
}
