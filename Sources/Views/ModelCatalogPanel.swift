//
//  ModelCatalogPanel.swift
//  AlienMAC
//  v2.7.5：机型库面板。29 款具名机型的灯区表 + 逐键 LED 索引，按 VID:PID 反查本机型号。
//

import SwiftUI

struct ModelCatalogPanel: View {
    @ObservedObject private var catalog = ModelCatalog.shared
    @ObservedObject private var monitor = PeripheralMonitor.shared
    @ObservedObject private var official = AWCC6Zones.shared
    @Environment(\.dismiss) private var dismiss

    @State private var keyword = ""
    @State private var kindFilter = "全部"
    @State private var selectedName: String?
    @State private var selectedKeyIDs: Set<Int> = []
    @State private var toast: String?
    /// 灯区列表看社区表还是官方 6.x 原文（官方有数据时默认官方）
    @State private var officialOnly = true

    private var rows: [ModelEntry] {
        let all = catalog.search(keyword)
        guard kindFilter != "全部" else { return all }
        return all.filter { ($0.kind ?? "未分类") == kindFilter }
    }

    private var kindOptions: [String] { ["全部"] + catalog.kindCounts.map { $0.0 } }

    private var selected: ModelEntry? {
        if let n = selectedName, rows.contains(where: { $0.name == n }), let m = catalog.model(named: n) {
            return m
        }
        return rows.first
    }

    /// 本机正在连接的 Alienware/Dell 设备（优先取设备库里的整机控制器）
    private var localDevice: PeripheralDevice? {
        monitor.devices.first { $0.vendorID == 0x187C || $0.vendorID == 0x0D62 }
    }

    /// 选中机型对应的 AWCC 6.x 官方灯表：整机码优先，退回 VID:PID
    private func officialDevice(for m: ModelEntry) -> AWCC6Device? {
        let vp = m.controllers.first.flatMap { c -> (UInt32, UInt32)? in
            guard let v = UInt32(c.vid, radix: 16), let p = UInt32(c.pid, radix: 16) else { return nil }
            return (v, p)
        }
        return official.device(forChassis: m.chassisCode, variants: m.chassisVariants,
                               vid: vp?.0, pid: vp?.1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            localCoverageLine
            Divider().opacity(0.25)
            HStack(alignment: .top, spacing: 0) {
                list
                Divider().opacity(0.25)
                detail
            }
            Divider().opacity(0.25)
            footer
        }
        .frame(width: 840, height: 640)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.98))
        .onAppear {
            if selectedName == nil {
                if let d = localDevice, let hit = catalog.models(vid: UInt32(d.vendorID), pid: UInt32(d.productID)).first {
                    selectedName = hit.name
                } else {
                    selectedName = rows.first?.name
                }
            }
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 8) {
            Text("机型库")
                .font(.system(size: 17.5 * AppTheme.fontScale, weight: .semibold))
            Text(verbatim: "\(catalog.modelCount) 机型 / \(catalog.zoneTotal) 灯区 / \(catalog.keyTotal) 逐键 LED")
                .font(.system(size: 11 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(.cyan)
            Text(verbatim: catalog.kindCounts.map { "\($0.0) \($0.1)" }.joined(separator: " · "))
                .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(.secondary)
            Text(verbatim: "官方归属 \(catalog.chassisIdentityCount)/\(catalog.modelCount)")
                .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(catalog.chassisIdentityCount == catalog.modelCount ? .green : .orange)
            Text(verbatim: "6.x 整机码 \(catalog.chassisCodeCount) · AWCC 5 世代 \(catalog.chassisLegacyCount)")
                .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(.purple.opacity(0.85))
            if official.isAvailable {
                Text(verbatim: "官方灯区名 \(official.ledTotal) @ \(official.deviceCount) 台")
                    .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.green.opacity(0.9))
                    .help("AWCC 6.x 服务端元数据原文：灯珠名 / 灯组 / 动画能力 / 宏键")
            }
            Spacer()
            if let m = selected {
                Button("导出 JSON") { exportJSON(m) }
                Button("复制灯区表") { copyTSV(m) }
            }
            Button("导入对照") { importAliases() }
            Button("对照模板") { exportAliasTemplate() }
            Button("关闭") { NotificationCenter.default.post(name: .alienClosePanelPage, object: nil); dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 6)
        .overlay(alignment: .bottomLeading) { EmptyView() }
    }

    private var localCoverageLine: some View {
        Group {
            if let d = localDevice {
                let hit = catalog.models(vid: UInt32(d.vendorID), pid: UInt32(d.productID))
                HStack(spacing: 6) {
                    Image(systemName: hit.isEmpty ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                        .font(.system(size: 9.5 * AppTheme.fontScale))
                    Text(catalog.coverageNote(vid: UInt32(d.vendorID), pid: UInt32(d.productID)))
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundColor(hit.isEmpty ? .orange : .green)
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 8)
    }

    // MARK: - 左侧列表

    private var list: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                TextField("搜机型 / VID:PID / 协议 / 灯珠名", text: $keyword)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12 * AppTheme.fontScale))
                Picker("", selection: $kindFilter) {
                    ForEach(kindOptions, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .frame(maxWidth: 96)
                if !keyword.isEmpty {
                    Button {
                        keyword = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 10 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.06)))

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(rows) { m in
                        rowView(m)
                    }
                    if rows.isEmpty {
                        Text("没有匹配的机型")
                            .font(.system(size: 11 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                            .padding(.top, 8)
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .frame(width: 320)
    }

    private func rowView(_ m: ModelEntry) -> some View {
        let isSelected = (selected?.name == m.name)
        let isLocal = localDevice.map { d in
            catalog.models(vid: UInt32(d.vendorID), pid: UInt32(d.productID)).contains { $0.name == m.name }
        } ?? false
        return Button {
            selectedName = m.name
            selectedKeyIDs = []
            officialOnly = true
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(m.name)
                        .font(.system(size: 12 * AppTheme.fontScale, weight: isSelected ? .semibold : .regular))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if isLocal {
                        Text("本机")
                            .font(.system(size: 9 * AppTheme.fontScale))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.green.opacity(0.18)))
                            .foregroundColor(.green)
                    }
                    if let k = m.kind {
                        Text(k)
                            .font(.system(size: 9 * AppTheme.fontScale))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.cyan.opacity(0.15)))
                            .foregroundColor(.cyan)
                    }
                    if let code = m.chassisCode {
                        Text(code)
                            .font(.system(size: 9 * AppTheme.fontScale, design: .monospaced))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.purple.opacity(0.16)))
                            .foregroundColor(.purple)
                    } else if let gen = m.chassisGeneration {
                        Text(verbatim: m.chassisLegacyID ?? gen)
                            .font(.system(size: 9 * AppTheme.fontScale, design: .monospaced))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.16)))
                            .foregroundColor(.orange)
                    }
                    Spacer(minLength: 0)
                    if m.hasPerKey {
                        Text("逐键")
                            .font(.system(size: 9 * AppTheme.fontScale))
                            .foregroundColor(.orange)
                    }
                }
                Text(verbatim: "\(m.controllersText) · \(m.zoneCount) 区 · \(m.summaryLedTotal) LED")
                    .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(isSelected ? Color.cyan.opacity(0.16) : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }

    private func chassisChip(_ label: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 9 * AppTheme.fontScale))
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(.purple)
        }
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.purple.opacity(0.12)))
    }

    // MARK: - 右侧详情

    @ViewBuilder
    private var detail: some View {
        if let m = selected {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(m.name)
                        .font(.system(size: 15 * AppTheme.fontScale, weight: .semibold))
                    Text("类型码 \(m.typeCode)")
                        .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                HStack(spacing: 6) {
                    ForEach(m.controllers) { c in
                        Text("\(c.key) \(c.name)")
                            .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.07)))
                            .foregroundColor(.cyan)
                    }
                }

                HStack(spacing: 8) {
                    let isExternal = m.protocolRule?.category == "外部对照"
                    protocolChip("Tron", m.protocolRule?.tron, external: isExternal)
                    protocolChip("键盘", m.protocolRule?.keyboard, external: isExternal)
                    protocolChip("风扇", m.protocolRule?.fan, external: isExternal)
                    if let p = m.protocolRule, p.source != nil {
                        Text("12 表行：\(p.source ?? "")")
                            .font(.system(size: 9 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                if let basis = m.protocolRule?.basis {
                    Text("协议对照依据：\(basis)")
                        .font(.system(size: 9 * AppTheme.fontScale))
                        .foregroundColor(.secondary.opacity(0.85))
                        .lineLimit(2)
                }

                HStack(spacing: 8) {
                    if let code = m.chassisCode {
                        chassisChip("官方整机码", code)
                        if let t = m.chassisDeviceType { chassisChip("官方类型", t) }
                        if let n = m.chassisLEDCount { chassisChip("官方灯珠", "\(n)") }
                        if m.chassisVariants.count > 1 {
                            chassisChip("变体", m.chassisVariants.joined(separator: " / "))
                        }
                    } else if let gen = m.chassisGeneration {
                        chassisChip("官方世代", gen)
                        if let legacy = m.chassisLegacyID {
                            chassisChip("AWCC 5 标识", legacy)
                            if let n = m.chassisLegacyLEDCount { chassisChip("旧表灯珠", "\(n)") }
                        } else {
                            Text("AWCC 5 旧表无此机型，仅按机型名归档")
                                .font(.system(size: 9.5 * AppTheme.fontScale))
                                .foregroundColor(.orange.opacity(0.9))
                        }
                    } else {
                        Text("无官方归属信息")
                            .font(.system(size: 9.5 * AppTheme.fontScale))
                            .foregroundColor(.orange.opacity(0.9))
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 10) {
                    Text(verbatim: "灯区 \(m.zoneCount) 条 · \(m.zoneLedTotal) LED")
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                    if m.hasPerKey {
                        Text(verbatim: "逐键 \(m.perKeyCount) 键 · 占用 \(m.keyLedTotal) LED")
                            .font(.system(size: 10.5 * AppTheme.fontScale))
                            .foregroundColor(.orange)
                    }
                    Spacer(minLength: 0)
                    if let d = officialDevice(for: m) {
                        Text(verbatim: "官方 \(d.leds.count) 灯珠 · \(d.groups.count) 组 · \(d.animations.count) 动画"
                             + (d.keys.isEmpty ? "" : " · \(d.keys.count) 宏键"))
                            .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.green.opacity(0.9))
                        Picker("", selection: $officialOnly) {
                            Text("官方 6.x").tag(true)
                            Text("社区表").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 132)
                    }
                }

                if officialOnly, let d = officialDevice(for: m) {
                    officialHeader(d)
                }

                ScrollView {
                    if officialOnly, let d = officialDevice(for: m) {
                        officialZoneList(d)
                    } else {
                        communityZoneList(m)
                    }
                }
                .frame(maxHeight: .infinity)

                if m.hasPerKey {
                    perKeySection(m)
                } else if let d = officialDevice(for: m), d.isKeyboardLayout, !d.leds.isEmpty {
                    officialKeyGrid(d)
                } else {
                    Text("这款机型在 v3 表里只有灯区级 LED 数，没有逐键 LED 索引 —— 不画假的键位，等下一版数据。")
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 12)
        } else {
            Text("选一款机型")
                .font(.system(size: 12 * AppTheme.fontScale))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func protocolChip(_ title: String, _ value: String?, external: Bool = false) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 9 * AppTheme.fontScale))
                .foregroundColor(.secondary)
            Text(value?.isEmpty == false ? value! : "—")
                .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(value?.isEmpty == false ? (external ? .orange : .green) : .secondary)
        }
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.05)))
    }

    // MARK: - 官方 6.x 灯区

    private func officialHeader(_ d: AWCC6Device) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: d.model)
                    .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.green.opacity(0.14)))
                    .foregroundColor(.green)
                Text(d.name)
                    .font(.system(size: 10 * AppTheme.fontScale))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text(d.deviceTypeText)
                    .font(.system(size: 9 * AppTheme.fontScale))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.cyan.opacity(0.15)))
                    .foregroundColor(.cyan)
                if let v = d.version {
                    Text(verbatim: "元数据 \(v)")
                        .font(.system(size: 9 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                if let m = d.mainLedID {
                    Text(verbatim: "主灯区 #\(m)")
                        .font(.system(size: 9 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 6) {
                Text(d.caps?.summary ?? "官方未给全局能力字段")
                    .font(.system(size: 9 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.secondary)
                Text(verbatim: "· 灯组 " + d.groups.map { "\($0.name)(\($0.leds.count))" }.joined(separator: " / "))
                    .font(.system(size: 9 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            if !d.animations.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(d.animations) { a in
                            if let effect = a.localEffect {
                                Button {
                                    LightingViewModel.shared.applyOfficialAnimation(
                                        effect, tempo: a.suggestedTempo, officialName: a.name)
                                } label: {
                                    Text(a.name + " ▸" + effect.rawValue)
                                        .font(.system(size: 8.5 * AppTheme.fontScale))
                                        .padding(.horizontal, 5).padding(.vertical, 1.5)
                                        .background(Capsule().fill(Color.green.opacity(0.16)))
                                        .foregroundColor(.green)
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .help("ID \(a.animID.map(String.init) ?? "-") · 点一下套用到本机 · \(a.capabilityText)")
                            } else {
                                Text(a.name)
                                    .font(.system(size: 8.5 * AppTheme.fontScale))
                                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                                    .background(Capsule().fill(Color.purple.opacity(0.14)))
                                    .foregroundColor(.purple)
                                    .help("ID \(a.animID.map(String.init) ?? "-") · \(a.capabilityText)")
                            }
                        }
                    }
                }
                .frame(height: 18)
            }
        }
    }

    private func officialZoneList(_ d: AWCC6Device) -> some View {
        LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(d.groupedLeds, id: \.0) { group in
                HStack(spacing: 6) {
                    Text(group.0)
                        .font(.system(size: 9.5 * AppTheme.fontScale, weight: .medium))
                        .foregroundColor(.green)
                    Text(verbatim: "\(group.1.count) 灯珠")
                        .font(.system(size: 8.5 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.secondary)
                    Rectangle().fill(Color.green.opacity(0.18)).frame(height: 1)
                }
                .padding(.top, 4)
                ForEach(group.1) { z in
                    HStack(spacing: 8) {
                        Text(String(format: "%03d", z.index))
                            .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(width: 28, alignment: .trailing)
                        Text(z.name)
                            .font(.system(size: 11 * AppTheme.fontScale))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if !z.flagsText.isEmpty {
                            Text(z.flagsText)
                                .font(.system(size: 8.5 * AppTheme.fontScale))
                                .foregroundColor(z.fixed == true ? .orange : .secondary)
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
    }

    private func communityZoneList(_ m: ModelEntry) -> some View {
        LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(m.zones, id: \.self) { z in
                HStack(spacing: 8) {
                    Text(String(format: "%03d", z.index))
                        .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.secondary)
                        .frame(width: 28, alignment: .trailing)
                    Text(z.name)
                        .font(.system(size: 11 * AppTheme.fontScale))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(verbatim: "\(z.leds) LED")
                        .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(z.leds > 0 ? .secondary : .secondary.opacity(0.5))
                    Text(z.controller)
                        .font(.system(size: 8.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary.opacity(0.7))
                        .lineLimit(1)
                        .frame(width: 120, alignment: .trailing)
                }
                .padding(.vertical, 1)
            }
        }
    }

    /// 键盘类官方表：一颗灯就是一颗键，按官方顺序铺成键位格
    private func officialKeyGrid(_ d: AWCC6Device) -> some View {
        let cols = [GridItem(.adaptive(minimum: 40 * AppTheme.fontScale), spacing: 3)]
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("官方键位（一颗灯一颗键）")
                    .font(.system(size: 10.5 * AppTheme.fontScale, weight: .medium))
                Text(verbatim: "\(d.leds.count) 键 · 索引即官方 LED 号")
                    .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.secondary)
                Spacer(minLength: 0)
            }
            ScrollView {
                LazyVGrid(columns: cols, alignment: .leading, spacing: 3) {
                    ForEach(d.leds) { z in
                        VStack(spacing: 0) {
                            Text(z.name)
                                .font(.system(size: 8 * AppTheme.fontScale))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                            Text("\(z.index)")
                                .font(.system(size: 7 * AppTheme.fontScale, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color.green.opacity(0.10)))
                    }
                }
            }
            .frame(maxHeight: 96)
        }
    }

    // MARK: - 逐键 LED

    private func perKeySection(_ m: ModelEntry) -> some View {
        let picked = m.keys.filter { selectedKeyIDs.contains($0.id) }
        let used = Set(picked.flatMap { $0.leds })
        let focused = picked.count == 1 ? picked.first : nil
        let ceiling = max(m.ledIndexCeiling, 1)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("逐键 LED 索引")
                    .font(.system(size: 10.5 * AppTheme.fontScale, weight: .medium))
                if let c = focused {
                    Text("\(c.name) → \(c.leds.map(String.init).joined(separator: ","))")
                        .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.orange)
                } else if picked.isEmpty {
                    Text("点键名开始选（可多选）")
                        .font(.system(size: 9.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                } else {
                    Text(verbatim: "已选 \(picked.count) 键 · \(used.count) 颗 LED")
                        .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.orange)
                }
                Spacer()
                if !picked.isEmpty {
                    Button("导出选区") { exportSelection(m) }
                        .buttonStyle(.borderless)
                }
            }
            Text(m.ledAudit.summary)
                .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(.secondary)

            if !picked.isEmpty {
                let preview = ModelExport.selectFramePreview(indices: Array(used))
                HStack(spacing: 6) {
                    Text(verbatim: preview.frames.isEmpty
                         ? "试排帧：无"
                         : "试排选灯帧 \(preview.frames.count) 帧 · 未验证")
                        .font(.system(size: 9.5 * AppTheme.fontScale))
                        .foregroundColor(.yellow)
                        .help(preview.note)
                        .fixedSize()
                    if let f = preview.frames.first {
                        Text(f.hex)
                            .font(.system(size: 8.5 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                    Button("复制帧") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(preview.frames.map { $0.hex }.joined(separator: "\n"), forType: .string)
                        flash("已复制 \(preview.frames.count) 帧 hex")
                    }
                    .buttonStyle(.borderless)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(m.keys) { k in
                        Button {
                            if selectedKeyIDs.contains(k.id) { selectedKeyIDs.remove(k.id) } else { selectedKeyIDs.insert(k.id) }
                        } label: {
                            Text(k.name)
                                .font(.system(size: 9 * AppTheme.fontScale))
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(Capsule().fill(selectedKeyIDs.contains(k.id) ? Color.orange.opacity(0.22) : Color.white.opacity(0.06)))
                                .foregroundColor(selectedKeyIDs.contains(k.id) ? .orange : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(height: 26)

            // LED 索引条：每格一颗 LED，被当前键占用的格亮起
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 1) {
                    ForEach(0...ceiling, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(used.contains(i) ? Color.orange : Color.white.opacity(0.09))
                            .frame(width: 4, height: used.contains(i) ? 14 : 8)
                            .overlay(alignment: .bottom) {
                                if i % 10 == 0 {
                                    Text("\(i)")
                                        .font(.system(size: 7.5, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .fixedSize()
                                        .offset(y: 9)
                                }
                            }
                    }
                }
                .frame(height: 24, alignment: .top)
                .padding(.bottom, 12)
            }
            .frame(height: 42)
        }
    }

    // MARK: - 导出

    private func exportJSON(_ m: ModelEntry) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = ModelExport.fileName(for: m)
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try ModelExport.jsonData(m)
            try data.write(to: url)
            flash("已导出 \(m.name)")
        } catch {
            flash("导出失败：\(error.localizedDescription)")
        }
    }

    private func exportSelection(_ m: ModelEntry) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = ModelExport.keySelectionFileName(for: m)
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try ModelExport.keySelection(m, keyIDs: selectedKeyIDs, generatedAt: catalog.generatedAt)
            try data.write(to: url)
            flash("已导出 \(selectedKeyIDs.count) 键的 LED 索引")
        } catch {
            flash("导出失败：\(error.localizedDescription)")
        }
    }

    private func exportAliasTemplate() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "AlienMAC-对照模板.json"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try ModelExport.aliasTemplate(unmatched: catalog.unmatchedProtocols)
            try data.write(to: url)
            flash("模板已导出（\(catalog.unmatchedProtocols.count) 行待填）")
        } catch {
            flash("导出失败：\(error.localizedDescription)")
        }
    }

    private func importAliases() {
        let panel = NSOpenPanel()
        panel.allowedFileTypes = ["json"]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(ExternalAliasFile.self, from: data),
              file.schema == "alienmac.aliases/1" else {
            flash("读不了：只认 alienmac.aliases/1")
            return
        }
        let applied = catalog.applyExternalAliases(file.aliases)
        flash(applied > 0 ? "外部对照补上 \(applied) 款（未验证）" : "没有可补的机型（已内置的不覆盖）")
    }

    private func copyTSV(_ m: ModelEntry) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(ModelExport.tsv(m), forType: .string)
        flash("灯区表已复制（\(m.zoneCount) 行）")
    }

    private func flash(_ text: String) {
        toast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if toast == text { toast = nil }
        }
    }

    // MARK: - 底栏

    private var footer: some View {
        HStack(spacing: 8) {
            Text("数据源：灯区与 LED 索引来自社区实测表 v3（\(catalog.generatedAt)，非 Dell 官方）；「官方 6.x」视图为 AWCC 服务端元数据原文（\(official.ledTotal) 灯珠 / \(official.groupTotal) 组 / \(official.animationTotal) 动画 @ \(official.deviceCount) 台）")
                .font(.system(size: 9.5 * AppTheme.fontScale))
                .foregroundColor(.secondary)
                .lineLimit(2)
            Spacer()
            if let t = toast {
                Text(t)
                    .font(.system(size: 9.5 * AppTheme.fontScale))
                    .foregroundColor(.green)
                    .lineLimit(1)
            }
            if !catalog.source.isEmpty {
                Text(verbatim: "\(catalog.perKeyModelCount) 款带逐键 · 协议 \(catalog.builtInProtocolCount)/\(catalog.withProtocolCount + catalog.unmatchedProtocols.count)"
                     + (catalog.externalAliases.isEmpty ? "" : " · 外部对照 \(catalog.externalAliases.count) 条（未验证）"))
                    .font(.system(size: 9 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
    }
}
