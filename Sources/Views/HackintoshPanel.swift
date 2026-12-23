//
//  HackintoshPanel.swift
//  AlienMAC
//
//  黑苹果页：推荐引导 / 补丁工具 + 按机型列出 Alienware 笔记本 / 台式机对应的
//  OpenCore / Clover EFI 文件下载入口。机型清单随 App 打包（HackintoshCatalog.json）。
//

import SwiftUI

struct HackintoshPanel: View {

    enum HackTab: Hashable { case efi, tools }

    @ObservedObject private var catalog = HackintoshCatalog.shared
    @State private var keyword: String = ""
    @State private var expanded: Set<String> = []
    @State private var tab: HackTab = .efi

    private static let ocColor = Color(red: 0.2, green: 0.95, blue: 0.6)
    private static let cloverColor = Color(red: 0.95, green: 0.62, blue: 0.28)

    private func match(_ list: [HackintoshModel]) -> [HackintoshModel] {
        let k = keyword.trimmingCharacters(in: .whitespaces).lowercased()
        guard !k.isEmpty else { return list }
        return list.filter { model in
            model.name.lowercased().contains(k) ||
            model.folder.lowercased().contains(k) ||
            model.files.contains { $0.name.lowercased().contains(k) }
        }
    }

    private var laptops: [HackintoshModel] { match(catalog.laptops) }
    private var desktops: [HackintoshModel] { match(catalog.desktops) }
    private var extras: [HackintoshModel] { match(catalog.extra) }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: PanelMetrics.cardSpacing) {
                header

                PillSegmented(
                    options: [(.efi, "EFI 引导下载"), (.tools, "推荐工具")],
                    selection: $tab
                )

                if tab == .efi {
                    PanelSearchField(placeholder: "搜索机型，如 17 R4 / Aurora / M15", text: $keyword)

                    if !laptops.isEmpty {
                        sectionCard(title: "笔记本",
                                    subtitle: "\(laptops.count) 款机型",
                                    icon: "laptopcomputer") {
                            ForEach(laptops) { model in modelRow(model) }
                        }
                    }

                    if !desktops.isEmpty {
                        sectionCard(title: "台式机 / 小机箱",
                                    subtitle: "\(desktops.count) 款机型",
                                    icon: "desktopcomputer") {
                            ForEach(desktops) { model in modelRow(model) }
                        }
                    }

                    if !extras.isEmpty {
                        sectionCard(title: "Clover 残留补丁",
                                    subtitle: "已过时 · 仅作旧机参考",
                                    icon: "clock.arrow.circlepath") {
                            ForEach(extras) { model in modelRow(model) }
                        }
                    }

                    Text("新装机优先 OpenCore / OCLP；Clover 配置为旧机历史遗留，仅作参考。刷写前请备份原 EFI。")
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(Color.secondary.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    toolsSection
                }
            }
            .padding(.horizontal, PanelMetrics.pagePadding)
            .padding(.top, 12)
            .padding(.bottom, PanelMetrics.bottomInset)
        }
    }

    private var header: some View {
        PanelPageHeader(title: "黑苹果", subtitle: "按机型下载 EFI 引导文件") {
            Button {
                open(catalog.repoURL)
            } label: {
                Label("打开仓库", systemImage: "arrow.up.forward")
                    .font(.system(size: 10.5 * AppTheme.fontScale))
            }
            .buttonStyle(.plain)
            .foregroundColor(.cyan)
            .pillSurface(.cyan)
            .help("在浏览器中打开 EFI 引导仓库")
        }
    }

    private var toolsSection: some View {
        sectionCard(title: "推荐工具", subtitle: "引导与补丁工具，点击 GitHub 跳转", icon: "wrench.and.screwdriver") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(catalog.tools) { toolRow($0) }
            }
        }
    }

    private func toolRow(_ tool: HackintoshTool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: tool.id == "nvdrv" ? "cpu" : "wrench.and.screwdriver")
                .font(.system(size: 12 * AppTheme.fontScale))
                .foregroundColor(.cyan)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.white.opacity(0.05)))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(tool.name)
                        .font(.system(size: 12 * AppTheme.fontScale, weight: .semibold))
                    Text(tool.tag)
                        .font(.system(size: 9 * AppTheme.fontScale, weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.cyan.opacity(0.12)))
                        .foregroundColor(.cyan)
                }
                Text(tool.title)
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundColor(.primary.opacity(0.9))
                Text(tool.desc)
                    .font(.system(size: 10 * AppTheme.fontScale))
                    .foregroundColor(Color.secondary.opacity(0.75))
            }
            Spacer(minLength: 8)
            Button {
                open(tool.url)
            } label: {
                Label("GitHub", systemImage: "arrow.up.forward")
                    .font(.system(size: 10 * AppTheme.fontScale))
            }
            .buttonStyle(.plain)
            .pillSurface(.cyan)
            .help("在浏览器中打开 \(tool.name) 仓库")
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.white.opacity(0.03)))
    }

    private func modelRow(_ model: HackintoshModel) -> some View {
        let searching = !keyword.trimmingCharacters(in: .whitespaces).isEmpty
        let matchedFile = searching ? model.files.contains { $0.name.lowercased().contains(keyword.lowercased()) } : false
        let isExpanded = expanded.contains(model.id) || matchedFile
        let shownFiles = searching && matchedFile
            ? model.files.filter { $0.name.lowercased().contains(keyword.lowercased()) }
            : model.files
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                toggle(model.id)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10 * AppTheme.fontScale, weight: .semibold))
                        .foregroundColor(.secondary)
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(model.name)
                            .font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
                            .foregroundColor(.primary)
                        Text("\(shownFiles.count) 个文件")
                            .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.secondary.opacity(0.7))
                    }
                    Spacer(minLength: 8)
                    Button {
                        open(catalog.folderURL(model))
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 11 * AppTheme.fontScale))
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
                    .help("打开仓库目录")
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, 8)

            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    if model.files.isEmpty {
                        Text("该目录暂无可下载文件")
                            .font(.system(size: 10.5 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(shownFiles) { file in
                            fileRow(file)
                        }
                    }
                }
                .padding(.leading, 20)
                .padding(.bottom, 6)
            }

            Divider().opacity(0.1)
        }
    }

    private func fileRow(_ file: HackintoshFile) -> some View {
        let kind = HackintoshCatalog.bootKind(name: file.name, folder: file.path)
        return HStack(spacing: 8) {
            Image(systemName: Self.extIcon(file.name))
                .font(.system(size: 10 * AppTheme.fontScale))
                .foregroundColor(.secondary)
            Text(file.name)
                .font(.system(size: 11 * AppTheme.fontScale))
                .lineLimit(1)
                .truncationMode(.middle)
            kindBadge(kind)
            Spacer(minLength: 8)
            Button {
                open(catalog.fileURL(file))
            } label: {
                Label("下载", systemImage: "arrow.down.circle")
                    .font(.system(size: 10 * AppTheme.fontScale))
            }
            .buttonStyle(.plain)
            .foregroundColor(.cyan)
            .help("在浏览器中下载该 EFI 文件")
        }
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private func kindBadge(_ kind: BootKind) -> some View {
        switch kind {
        case .oc:
            Text("OC")
                .font(.system(size: 9 * AppTheme.fontScale, weight: .medium))
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(Self.ocColor.opacity(0.14)))
                .overlay(Capsule().stroke(Self.ocColor.opacity(0.4), lineWidth: 1))
                .foregroundColor(Self.ocColor)
        case .clover:
            Text("Clover·过时")
                .font(.system(size: 9 * AppTheme.fontScale, weight: .medium))
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(Self.cloverColor.opacity(0.12)))
                .overlay(Capsule().stroke(Self.cloverColor.opacity(0.35), lineWidth: 1))
                .foregroundColor(Self.cloverColor)
        case .unknown:
            EmptyView()
        }
    }

    private static func extIcon(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "plist": return "doc.text"
        case "zip", "rar", "7z": return "archivebox"
        default: return "doc.text"
        }
    }

    private func toggle(_ id: String) {
        if expanded.contains(id) {
            expanded.remove(id)
        } else {
            expanded.insert(id)
        }
    }

    private func open(_ url: URL?) {
        guard let url else { return }
        NSWorkspace.shared.open(url)
    }
}
