//
//  AWCCModelLibraryView.swift
//  AlienMAC
//
//  机型总库：AWCC 历代支持过的笔记本 / 台式机一本清账。
//  每一行挂两套来源——4.8 资源表（灯区掩码、能力、调色板、默认主题）与
//  6.x 实测整机码表（整机码 / VID:PID / 灯区 / 逐键 LED）；两套都没有就明写「灯表待补」。
//

import SwiftUI

struct AWCCModelLibraryView: View {

    /// 内嵌在别的页面里时不显示「关闭」
    var inline: Bool = false

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = AWCCGenerationLibrary.shared
    @ObservedObject private var monitor = PeripheralMonitor.shared
    @ObservedObject private var official = AWCC6Zones.shared
    /// 官方动画一键套用走主灯控模型
    @EnvironmentObject private var lighting: LightingViewModel

    @State private var selectedID: String? = ProcessInfo.processInfo.environment["ALIENMAC_LIBRARY_MODEL"]
    @State private var showProtocols = false
    @State private var protocolNoteOpen = false
    @State private var keyword = ProcessInfo.processInfo.environment["ALIENMAC_LIBRARY_KEYWORD"] ?? ""
    @State private var kindFilter = "全部"
    @State private var generationFilter = "全部"
    /// 从详情返回列表时要落回的机型（点开时记下）
    @State private var pendingScrollID: String?

    private var models: [ModelLibraryItem] { library.items }
    private var rows: [ModelLibraryItem] { library.filtered(kind: kindFilter, generation: generationFilter, keyword: keyword) }
    private var groups: [(String, [ModelLibraryItem])] { library.grouped(rows) }

    private var selected: ModelLibraryItem? {
        guard let selectedID else { return nil }
        return library.item(id: selectedID)
    }

    private var localDevice: PeripheralDevice? {
        monitor.devices.first { $0.vendorID == 0x187C || $0.vendorID == 0x0D62 }
    }

    private var localChassisNames: Set<String> {
        guard let d = localDevice else { return [] }
        return Set(ModelCatalog.shared.models(vid: UInt32(d.vendorID), pid: UInt32(d.productID)).map(\.name))
    }

    private let kinds = ["全部", "笔记本", "台式机", "配件"]
    private let generations = ["全部", "AWCC 4", "AWCC 5", "AWCC 6"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if showProtocols {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        showProtocols = false
                    } label: {
                        Label("返回机型总库", systemImage: "chevron.left")
                            .font(.system(size: 11.5 * AppTheme.fontScale))
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.cyan)
                    .pillSurface(.cyan)
                    FXProtocolReferenceView()
                }
            } else if let model = selected {
                HStack(spacing: 8) {
                    Button {
                        pendingScrollID = model.id
                        selectedID = nil
                    } label: {
                        Label("机型列表", systemImage: "chevron.left")
                            .font(.system(size: 11.5 * AppTheme.fontScale))
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.cyan)
                    .pillSurface(.cyan)
                    Text("· \(model.name)")
                        .font(.system(size: 12 * AppTheme.fontScale))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                }
                detail(model)
                protocolNote
            } else {
                Text(summaryLine)
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                filterBar
                modelList
                protocolNote
            }
        }
        .padding(PanelMetrics.pagePadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - 头部

    private var header: some View {
        PanelPageHeader(title: "机型总库",
                        subtitle: "\(models.count) 款 · 笔记 \(library.notebookCount) · 台机 \(library.desktopCount)"
                            + (library.accessoryCount > 0 ? " · 配件 \(library.accessoryCount)" : "")) {
            if official.isAvailable {
                Text(verbatim: "官方灯区 \(official.ledTotal)/\(official.deviceCount)")
                    .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundStyle(.green.opacity(0.9))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.green.opacity(0.10), in: Capsule())
                    .overlay(Capsule().stroke(Color.green.opacity(0.22), lineWidth: 1))
                    .help("AWCC 6.x 服务端元数据原文：灯珠名 / 灯组 / 动画能力 / 宏键")
            }
            PanelPillButton(title: "协议族", icon: "list.bullet.rectangle") { showProtocols.toggle() }
            if !inline {
                PanelPillButton(title: "关闭", icon: "xmark") {
                    NotificationCenter.default.post(name: .alienClosePanelPage, object: nil)
                    dismiss()
                }
            }
        }
    }

    private var summaryLine: String {
        "灯表 \(library.withTableCount)/\(models.count) · 4.8 资源 \(library.legacyCount) · 6.x 整机 \(library.chassisCount) · 逐键 \(library.perKeyCount) · 官方灯区名 \(official.ledTotal) / \(official.deviceCount) 台"
    }

    // MARK: - 过滤条

    private var filterBar: some View {
        VStack(spacing: 8) {
            PanelSearchField(placeholder: "搜机型 / 资源 id / 整机码 / VID:PID / 灯珠名", text: $keyword)

            HStack(spacing: 6) {
                filterCaption("类型")
                ForEach(kinds, id: \.self) { kind in
                    chipButton(kind, active: kindFilter == kind) { kindFilter = kind }
                }
                Spacer(minLength: 0)
                Text(verbatim: "\(rows.count)")
                    .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                filterCaption("代际")
                ForEach(generations, id: \.self) { gen in
                    chipButton(gen, active: generationFilter == gen) { generationFilter = gen }
                }
                Spacer(minLength: 0)
            }
        }
    }

    /// 两排筛选的小标题（类型 / 代际），避免两个「全部」分不清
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

    private var modelList: some View {
        let localNames = localChassisNames
        return ScrollViewReader { proxy in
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

                    ForEach(group.1) { item in
                        rowView(item, localNames: localNames).id(item.id)
                    }
                }
                if rows.isEmpty {
                    Text("没有匹配的机型")
                        .font(.system(size: 11 * AppTheme.fontScale))
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                }
            }
            .padding(.bottom, 12)
            }
            .onAppear {
                guard let id = pendingScrollID else { return }
                pendingScrollID = nil
                DispatchQueue.main.async {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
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

    private func rowView(_ item: ModelLibraryItem, localNames: Set<String>) -> some View {
        let isLocal = item.chassis.map { localNames.contains($0.name) } ?? false
        return Button {
            selectedID = item.id
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(supportColor(item.support))
                    .frame(width: 6, height: 6)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.name)
                            .font(.system(size: 12.5 * AppTheme.fontScale, weight: .medium))
                            .lineLimit(1)
                        if isLocal {
                            Text("本机")
                                .font(.system(size: 9 * AppTheme.fontScale))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.green.opacity(0.18)))
                                .foregroundStyle(Color.green)
                        }
                        if item.kind != "笔记本" {
                            Text(item.kind)
                                .font(.system(size: 9 * AppTheme.fontScale))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.purple.opacity(0.16)))
                                .foregroundStyle(Color.purple.opacity(0.9))
                        }
                    }
                    Text(verbatim: subtitle(item))
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    let hits = library.officialHits(for: item, keyword: keyword)
                    if !hits.isEmpty {
                        Text(verbatim: "官方：" + hits.joined(separator: " · "))
                            .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                            .foregroundStyle(Color.green.opacity(0.85))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                rowTrailing(item)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(selectedID == item.id ? Color.cyan.opacity(0.18) : Color.white.opacity(0.04))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 行尾两个数字列：固定宽度右对齐，整列数字上下成一条竖线
    private func rowTrailing(_ item: ModelLibraryItem) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: item.perKeyCount > 0 ? "逐键 \(item.perKeyCount)" : "")
                .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .trailing)

            Group {
                if item.hasLightingTable {
                    Text(verbatim: "\(item.zoneCount) 区")
                        .foregroundStyle(Color.cyan.opacity(0.8))
                } else {
                    Text("待补")
                        .foregroundStyle(Color.orange.opacity(0.8))
                }
            }
            .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
            .frame(width: 36, alignment: .trailing)
        }
        .lineLimit(1)
    }

    private func subtitle(_ item: ModelLibraryItem) -> String {        var parts: [String] = []
        if item.year > 0 { parts.append("\(item.year)") }
        parts.append(item.generationText)
        if let res = item.record.resource { parts.append("资源 \(res)") }
        if let code = item.chassisCode { parts.append(code) }
        return parts.joined(separator: " · ")
    }

    private func supportColor(_ support: AWCCControlSupport) -> Color {
        switch support {
        case .verifiedControl:        return .green
        case .sameProtocolUnverified: return .cyan
        case .needsOtherProtocol:     return .orange
        case .noUserChannel:          return .gray
        case .unknown:                return .pink
        }
    }

    // MARK: - 协议说明

    private var protocolNote: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { protocolNoteOpen.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11))
                        .foregroundColor(.cyan.opacity(0.85))
                    Text("表里的几列是什么意思")
                        .font(.system(size: 11.5 * AppTheme.fontScale, weight: .medium))
                    Spacer()
                    Image(systemName: protocolNoteOpen ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule(style: .continuous).fill(Color.white.opacity(0.05)))
                .overlay(Capsule(style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)

            if protocolNoteOpen {
                Text(library.source)
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("「资源」= AWCC 4.8 AlienFX.ModelResources 里的机型 id；「整机码」= AWCC 6.x 的 chassis code。灯区数与逐键数来自对应资源的实测表，没有就写「待补」，不按同族推数。台式机的灯走 ACPI/WMI，macOS 用户态没有下发通道，所以标「无通道」，列表只作对照。")
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white.opacity(0.04)))
    }

    // MARK: - 详情

    private func detail(_ item: ModelLibraryItem) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.name).font(.system(size: 16 * AppTheme.fontScale, weight: .semibold))
                    tag(item.support.shortTitle, color: supportColor(item.support))
                    if let legacy = item.legacy, legacy.verified {
                        tag("灯表逐盏核对", color: .green)
                    }
                    if item.kind != "笔记本" {
                        tag(item.kind, color: .purple.opacity(0.9))
                    }
                    Spacer()
                }

                if let note = item.record.note, !note.isEmpty {
                    Text(note)
                        .font(.system(size: 12.5 * AppTheme.fontScale))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                FlowLayout(spacing: 6) {
                    if item.year > 0 { chip("\(item.year) 年") }
                    chip(item.generationText)
                    chip("家族 \(item.record.family)")
                    if let res = item.record.resource { chip("资源 \(res)") }
                    if let code = item.chassisCode { chip("整机码 \(code)") }
                    ForEach(item.extraChassisCodes, id: \.self) { chip($0) }
                    if item.hasLightingTable {
                        chip("灯区 \(item.zoneCount)")
                        chip("LED \(item.ledTotal)")
                    } else {
                        chip("灯表待补")
                    }
                    if item.perKeyCount > 0 { chip("逐键 \(item.perKeyCount)") }
                    ForEach(item.controllerLabels, id: \.self) { chip($0) }
                }

                Text("来源：\(item.zoneSource)")
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                    .foregroundStyle(.secondary)

                if let legacy = item.legacy {
                    zoneTable(legacy)
                    if !legacy.palette.isEmpty {
                        Text("官方调色板 \(legacy.palette.count) 色 · 默认主题「\(legacy.defaultTheme.name ?? "—")」")
                            .font(.system(size: 11.5 * AppTheme.fontScale))
                            .foregroundStyle(.secondary)
                    }
                } else if let chassis = item.chassis {
                    catalogZoneTable(chassis)
                } else if let keyboard = item.keyboard {
                    Text("只有键盘控制器条目，整机灯表未在官方资源里找到：")
                        .font(.system(size: 11.5 * AppTheme.fontScale))
                        .foregroundStyle(.secondary)
                    catalogZoneTable(keyboard)
                } else {
                    Text("这款机型在官方资源表和社区实测表里都没有独立灯区条目。先把型号记在案，等拿到实机再补灯表。")
                        .font(.system(size: 12 * AppTheme.fontScale))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let d = officialDevice(for: item) {
                    officialZoneTable(d, communityZoneCount: item.zoneCount)
                }
            }
            .padding(.trailing, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 选中机型对应的 AWCC 6.x 官方灯表：整机码优先，退回 VID:PID
    private func officialDevice(for item: ModelLibraryItem) -> AWCC6Device? {
        let vp = item.controllers.first.flatMap { c -> (UInt32, UInt32)? in
            guard let v = UInt32(c.vid, radix: 16), let p = UInt32(c.pid, radix: 16) else { return nil }
            return (v, p)
        }
        return official.device(forChassis: item.chassisCode, variants: item.chassisCodes,
                               vid: vp?.0, pid: vp?.1)
    }

    /// 官方 6.x 灯区名：Dell 元数据原文，灯珠 Description / Groups / 动画能力都照抄
    private func officialZoneTable(_ d: AWCC6Device, communityZoneCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("官方 6.x 灯区名")
                    .font(.system(size: 12 * AppTheme.fontScale, weight: .semibold))
                    .foregroundStyle(.green)
                Text(verbatim: "\(d.model) · \(d.deviceTypeText) · \(d.leds.count) 灯珠 / \(d.groups.count) 组 / \(d.animations.count) 动画"
                     + (d.keys.isEmpty ? "" : " / \(d.keys.count) 宏键"))
                    .font(.system(size: 11 * AppTheme.fontScale, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Text(verbatim: "口径：社区实测 \(communityZoneCount) 区 / 官方 \(d.leds.count) 灯珠"
                 + (communityZoneCount != d.leds.count ? "（社区按物理灯区计数，官方按单颗灯珠计数，两者不必相等）" : ""))
                .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            if let caps = d.caps {
                Text(caps.summary)
                    .font(.system(size: 11 * AppTheme.fontScale, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    cell("灯组", width: 98, header: true)
                    cell("#", width: 34, header: true)
                    cell("官方灯珠名", width: 208, header: true)
                    cell("标记", width: 72, header: true)
                    Spacer()
                }
                .padding(.vertical, 5)
                ForEach(Array(d.groupedLeds.enumerated()), id: \.element.0) { gi, group in
                    let label = group.0 == "未分组" ? "—" : group.0
                    ForEach(Array(group.1.enumerated()), id: \.element.id) { li, z in
                        HStack(spacing: 0) {
                            cell(li == 0 ? label : "", width: 98)
                            cell("\(z.index)", width: 34, mono: true)
                            cell(z.name, width: 208)
                            cell(z.flagsText, width: 72)
                            Spacer()
                        }
                        .padding(.vertical, 2)
                        .background(li == 0 && gi % 2 == 1 ? Color.white.opacity(0.02) : Color.clear)
                        Divider().opacity(0.12)
                    }
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.green.opacity(0.05)))
            if !d.animations.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("官方动画（点一下套用到本机灯区）")
                        .font(.system(size: 11 * AppTheme.fontScale))
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 6)], alignment: .leading, spacing: 6) {
                        ForEach(d.animations) { anim in
                            if let effect = anim.localEffect {
                                Button {
                                    lighting.applyOfficialAnimation(effect, tempo: anim.suggestedTempo, officialName: anim.name)
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(anim.name)
                                            .lineLimit(1)
                                        Text(effect.rawValue)
                                            .foregroundStyle(Color.cyan.opacity(0.85))
                                    }
                                    .font(.system(size: 10.5 * AppTheme.fontScale))
                                    .padding(.horizontal, 7).padding(.vertical, 3)
                                    .background(Capsule().fill(Color.cyan.opacity(0.14)))
                                    .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .help("套用为 \(effect.rawValue)，节奏 \(Int(anim.suggestedTempo))ms")
                            } else {
                                Text(anim.name + "（\(anim.capabilityText)）")
                                    .font(.system(size: 10.5 * AppTheme.fontScale))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 7).padding(.vertical, 3)
                                    .background(Capsule().fill(Color.white.opacity(0.05)))
                            }
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if d.isKeyboardLayout {
                let shown = d.leds.prefix(36)
                Text("官方键位（一颗灯一颗键，前 \(shown.count)/\(d.leds.count) 键）："
                     + shown.map { "\($0.name)#\($0.index)" }.joined(separator: " "))
                    .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 11 * AppTheme.fontScale, weight: .medium))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.16)))
            .foregroundStyle(color)
    }

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11 * AppTheme.fontScale))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .fixedSize(horizontal: true, vertical: false)
            .background(Capsule().fill(Color.white.opacity(0.08)))
    }

    private func zoneTable(_ model: AWCCModelInfo) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                cell("区域", width: 30, header: true)
                cell("灯区", width: 100, header: true)
                cell("chain", width: 42, header: true)
                cell("掩码", width: 80, header: true)
                Spacer()
            }
            .padding(.vertical, 5)

            ForEach(model.zoneRows) { row in
                HStack(spacing: 0) {
                    cell("\(row.zoneID)", width: 30)
                    cell(row.name, width: 100)
                    cell(row.groupHex, width: 42, mono: true)
                    cell(row.maskHex, width: 80, mono: true)
                    if row.zoneID == 1 {
                        Text("电源壳 · 只看电源状态")
                            .font(.system(size: 10.5 * AppTheme.fontScale))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 3)
                Divider().opacity(0.15)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.04)))
    }

    /// 6.x 实测表：给的是灯区名 + 该区灯珠数 + 控制器，没有 chain/掩码
    private func catalogZoneTable(_ model: ModelEntry) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                cell("#", width: 34, header: true)
                cell("灯区", width: 190, header: true)
                cell("灯珠", width: 46, header: true)
                cell("控制器", width: 90, header: true)
                Spacer()
            }
            .padding(.vertical, 5)
            ForEach(sortedZones(model), id: \.self) { zone in
                HStack(spacing: 0) {
                    cell("\(zone.index)", width: 34, mono: true)
                    cell(zone.name, width: 190)
                    cell("\(zone.leds)", width: 46, mono: true)
                    cell(zone.controller, width: 90)
                    Spacer()
                }
                .padding(.vertical, 3)
                Divider().opacity(0.15)
            }
            if model.zones.isEmpty {
                Text("这一条只有整机身份，没有灯区明细")
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.04)))
    }

    /// 社区表的合并行里，多个控制器各有一套 0 号起始的灯区；
    /// 按控制器再按序号排，去掉完全重复的行，才不会出现一串 0,0,1,2,3,0,1。
    private func sortedZones(_ model: ModelEntry) -> [ModelZone] {
        var seen = Set<ModelZone>()
        let unique = model.zones.filter { seen.insert($0).inserted }
        return unique.sorted {
            if $0.controller != $1.controller { return $0.controller < $1.controller }
            if $0.index != $1.index { return $0.index < $1.index }
            return $0.leds > $1.leds
        }
    }

    private func cell(_ text: String, width: CGFloat, header: Bool = false, mono: Bool = false) -> some View {
        Text(text)
            .font(.system(size: (header ? 11 : 11.5) * AppTheme.fontScale,
                          weight: header ? .semibold : .regular,
                          design: mono ? .monospaced : .default))
            .foregroundStyle(header ? Color.secondary : Color.primary)
            .lineLimit(1)
            .frame(width: width, alignment: .leading)
    }
}

private extension ModelLibraryItem {
    /// 详情里多列两个非 _Upsell 变体即可，刷满一行没意义
    var extraChassisCodes: [String] {
        let variants = chassisCodes.filter { !$0.contains("Upsell") }
        return variants.filter { $0 != chassisCode }
    }

    var controllerLabels: [String] {
        controllers.prefix(3).map { "\($0.vid):\($0.pid)" }
    }
}

// MARK: - 协议族参考表

/// 把 v2～v8 与 ACPI 的报文格式、传输、命令表并排列出来。
/// 目的是让「他协议」不再是一句结论：新机型连上时先按包长认出是哪一代，再决定接哪套命令。
struct FXProtocolReferenceView: View {

    @Environment(\.dismiss) private var dismiss

    @State private var mockRun: FXMockRunResult?
    @State private var smokeResult: String?

    /// v4/v8 实机下发开关（未验收，默认开放，出问题可一键掐掉）
    @AppStorage(AlienFXController.allowUnverifiedSendKey) private var allowUnverifiedSend = true
    /// 帧间隔，慢设备上可调大
    @AppStorage(AlienFXController.foreignGapKey) private var foreignGapMS = 4.0

    private var protocols: [FXProtocol] { FXProtocol.allCases.filter { $0 != .unknown } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("AlienFX 协议族").font(.system(size: 17.5 * AppTheme.fontScale, weight: .semibold))
                Text("按包长识别 · v3 实机核对 · v4/v8 已接发送路径但未上机 · 其余为公开实现的命令表")
                    .font(.system(size: 12.5 * AppTheme.fontScale))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("关闭") { NotificationCenter.default.post(name: .alienClosePanelPage, object: nil); dismiss() }.keyboardShortcut(.cancelAction)
            }

            HStack(spacing: 14) {
                Toggle("允许向 v4/v8 实机下发", isOn: $allowUnverifiedSend)
                    .toggleStyle(.switch)
                    .font(.system(size: 12 * AppTheme.fontScale))
                Picker("帧间隔", selection: $foreignGapMS) {
                    Text("4 ms").tag(4.0)
                    Text("8 ms").tag(8.0)
                    Text("16 ms").tag(16.0)
                }
                .pickerStyle(.menu)
                .frame(width: 150)
                .font(.system(size: 12 * AppTheme.fontScale))
                Text("每帧返回码与耗时写入 diagnostics/hid-tx-日期.log")
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(protocols) { proto in
                        card(proto)
                    }
                    Text("识别规则：VID 0x187C 按包长 9/12/34/65 分 v2/v3/v4/v6；VID 0x0D62 为 v5；65 字节再按 VID 分 v6(0x0424)/v7(0x0461)/v8(0x04F2)。命令表来自 alienfx-linux 的 AlienFX_SDK；v4/v8 的组包在 Mock 上零违规，且已接 IOHIDDevice 发送路径（失败帧重发一次），但还没有对应实机验收——首次上机建议先点「最小试发 1 盏灯」，再把 diagnostics 里的流水拿出来对。")
                        .font(.system(size: 12 * AppTheme.fontScale))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(PanelMetrics.pagePadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay {
            if let run = mockRun {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        mockRun = nil
                    } label: {
                        Label("返回协议族", systemImage: "chevron.left")
                            .font(.system(size: 11.5 * AppTheme.fontScale))
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.cyan)
                    .pillSurface(.cyan)
                    FXMockRunView(result: run)
                }
                .padding(14)
                .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .overlay(alignment: .bottom) {
            if let smokeResult {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle").foregroundColor(.cyan)
                    Text(smokeResult)
                        .font(.system(size: 12 * AppTheme.fontScale))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("知道了") { self.smokeResult = nil }
                        .buttonStyle(.plain)
                        .foregroundColor(.secondary)
                        .pillSurface(.secondary)
                }
                .padding(10)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                .padding(16)
            }
        }
    }

    private func verifyColor(_ v: FXProtocol.Verification) -> Color {
        switch v {
        case .verified:     return .green
        case .mockVerified: return .cyan
        case .tableOnly:    return .orange
        case .noPath:       return .gray
        }
    }

    /// 只有已经能组包的协议才给试跑入口
    private func mockFamily(_ proto: FXProtocol) -> FXMockFamily? {
        switch proto {
        case .v3: return .v3
        case .v4: return .v4
        case .v8: return .v8
        default:  return nil
        }
    }

    /// v3 试跑用 17 R4 的组号/掩码真值（与真机下发同一份表）
    private var v3Zones: [(group: UInt8, mask: UInt32, color: FXRGBA)] {
        let palette = [FXRGBA(r: 0x00, g: 0xC8, b: 0x50), FXRGBA(r: 0x00, g: 0x82, b: 0xFF),
                       FXRGBA(r: 0xC8, g: 0x32, b: 0xFF), FXRGBA(r: 0xFF, g: 0x64, b: 0x00)]
        return CompatMatrix.v3ReferenceZones.enumerated().map { offset, zone in
            (zone.group, zone.mask, palette[offset % palette.count])
        }
    }

    private func card(_ proto: FXProtocol) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(proto.title).font(.system(size: 14.5 * AppTheme.fontScale, weight: .semibold))
                Text("\(proto.packetLength) 字节 · Report ID \(proto.reportIDText)")
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                    .foregroundStyle(.secondary)
                Text(proto.verification.rawValue)
                    .font(.system(size: 11 * AppTheme.fontScale, weight: .medium))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(verifyColor(proto.verification).opacity(0.16)))
                    .foregroundStyle(verifyColor(proto.verification))
                if mockFamily(proto) != nil {
                    Text("实机未验收")
                        .font(.system(size: 10.5 * AppTheme.fontScale, weight: .medium))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .overlay(Capsule().stroke(Color.orange.opacity(0.6), lineWidth: 1))
                        .foregroundStyle(.orange)
                }
                if let family = mockFamily(proto) {
                    Button {
                        mockRun = FXMockScenario.run(family: family, v3Zones: v3Zones)
                    } label: {
                        Label("Mock 试跑", systemImage: "play.circle")
                            .font(.system(size: 11 * AppTheme.fontScale, weight: .medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.cyan)
                    .pillSurface(.cyan)

                    Button {
                        AlienFXController.shared.runForeignSmokeTest(target: proto.alienFXProtocol) { smokeResult = $0 }
                    } label: {
                        Label("最小试发 1 盏灯", systemImage: "bolt.circle")
                            .font(.system(size: 11 * AppTheme.fontScale, weight: .medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.orange)
                    .pillSurface(.orange)
                    .help("只点亮第一盏灯并压暗，用于首次上机核对；返回码写入 diagnostics")
                }
                Spacer()
            }

            Text("\(proto.scope) · \(proto.transport)")
                .font(.system(size: 12 * AppTheme.fontScale))
                .foregroundStyle(.secondary)

            if proto.commands.isEmpty {
                Text("没有可用命令").font(.system(size: 12 * AppTheme.fontScale)).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(proto.commands) { cmd in
                        HStack(alignment: .top, spacing: 10) {
                            Text(cmd.name)
                                .font(.system(size: 11.5 * AppTheme.fontScale, weight: .medium))
                                .frame(width: 88, alignment: .leading)
                            Text(cmd.bytes)
                                .font(.system(size: 11.5 * AppTheme.fontScale, design: .monospaced))
                                .frame(width: 300, alignment: .leading)
                            Text(cmd.note)
                                .font(.system(size: 11.5 * AppTheme.fontScale))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, 3)
                        Divider().opacity(0.12)
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.04)))
    }
}
