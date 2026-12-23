//
//  HackintoshPanel.swift
//  AlienMAC
//
//  黑苹果页：按机型列出 Alienware 笔记本 / 台式机对应的 OpenCore / Clover
//  EFI 引导文件下载入口，数据源随 App 打包（HackintoshCatalog.json）。
//

import SwiftUI

struct HackintoshPanel: View {

    @ObservedObject private var catalog = HackintoshCatalog.shared
    @State private var keyword: String = ""
    @State private var expanded: Set<String> = []

    private func match(_ list: [HackintoshModel]) -> [HackintoshModel] {
        let k = keyword.trimmingCharacters(in: .whitespaces).lowercased()
        guard !k.isEmpty else { return list }
        return list.filter {
            $0.name.lowercased().contains(k) || $0.folder.lowercased().contains(k)
        }
    }

    private var laptops: [HackintoshModel] { match(catalog.laptops) }
    private var desktops: [HackintoshModel] { match(catalog.desktops) }
    private var extras: [HackintoshModel] { match(catalog.extra) }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: PanelMetrics.cardSpacing) {
                header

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
                    sectionCard(title: "安装后补丁",
                                subtitle: "Clover 安装后残留清理 / 补丁",
                                icon: "wrench.and.screwdriver") {
                        ForEach(extras) { model in modelRow(model) }
                    }
                }

                Text("EFI 引导文件来自社区整理，刷写前请备份原 EFI；OC / Clover 版本按自己的系统选择。")
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(Color.secondary.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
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

    private func modelRow(_ model: HackintoshModel) -> some View {
        let isExpanded = expanded.contains(model.id)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                toggle(model.id)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10 * AppTheme.fontScale, weight: .semibold))
                        .foregroundColor(.secondary)
                    Text(model.name)
                        .font(.system(size: 12 * AppTheme.fontScale, weight: .medium))
                        .foregroundColor(.primary)
                    Spacer(minLength: 8)
                    Text("\(model.files.count) 个文件")
                        .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.secondary.opacity(0.7))
                    Button {
                        open(catalog.folderURL(model))
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 10.5 * AppTheme.fontScale))
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
                    .help("打开仓库目录")
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, 7)

            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    if model.files.isEmpty {
                        Text("该目录暂无可下载文件")
                            .font(.system(size: 10.5 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(model.files) { file in
                            fileRow(file)
                        }
                    }
                }
                .padding(.leading, 18)
                .padding(.bottom, 6)
            }

            Divider().opacity(0.12)
        }
    }

    private func fileRow(_ file: HackintoshFile) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text")
                .font(.system(size: 10 * AppTheme.fontScale))
                .foregroundColor(.secondary)
            Text(file.name)
                .font(.system(size: 11 * AppTheme.fontScale))
                .lineLimit(1)
                .truncationMode(.middle)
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
        .padding(.vertical, 4)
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
