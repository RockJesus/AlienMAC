//
//  CompatMatrix.swift
//  AlienMAC
//
//  全机型 / 全外设的 Mock 覆盖矩阵：把内置机型库里的每一款、外设库里的每一条，
//  都当成一台模拟设备走一遍真实组包路径（FXSceneBuilder / 外设编码器），
//  再交给 Mock 设备解回来比对。
//
//  它回答的是「这套代码覆盖到哪」：
//    pass  = 库里有灯区、协议族确定、帧能组出来且回读一致
//    infer = 能组包，但协议族是从机型类别推断的（库里没有协议行），要真机验证
//    fail  = 结构/回读对不上，属于代码问题
//    skip  = 库里没有灯区，或该外设族还没有编码器（不猜帧）
//

import Foundation

enum CompatStatus: String, Codable {
    case pass, infer, fail, skip

    var title: String {
        switch self {
        case .pass:  return "通过"
        case .infer: return "待验证"
        case .fail:  return "失败"
        case .skip:  return "未覆盖"
        }
    }
}

struct CompatRow: Identifiable, Codable, Hashable {
    var id: String
    /// 分组：机型 / 外设 / 整机内置
    var group: String
    var name: String
    var detail: String
    var family: String
    var lights: Int
    var frames: Int
    var status: CompatStatus
    var reason: String
}

struct CompatReport: Codable {
    var generatedAt: String
    var appVersion: String
    var rows: [CompatRow]
    var notes: [String]

    var total: Int { rows.count }
    func count(_ s: CompatStatus) -> Int { rows.filter { $0.status == s }.count }
    var passCount: Int { count(.pass) }
    var inferCount: Int { count(.infer) }
    var failCount: Int { count(.fail) }
    var skipCount: Int { count(.skip) }
    /// 可下发覆盖率 = 能组出帧的比例（通过 + 待验证）
    var coveredRatio: Double {
        total == 0 ? 0 : Double(passCount + inferCount) / Double(total)
    }
    func rows(in group: String) -> [CompatRow] { rows.filter { $0.group == group } }
    var groups: [String] {
        var seen: [String] = []
        for r in rows where !seen.contains(r.group) { seen.append(r.group) }
        return seen
    }
}

enum CompatMatrix {

    /// 一组固定色，保证每次跑出来的比对结果可复现
    private static let palette: [FXRGBA] = [
        FXRGBA(r: 0x00, g: 0xC8, b: 0x50),
        FXRGBA(r: 0x00, g: 0x82, b: 0xFF),
        FXRGBA(r: 0xC8, g: 0x32, b: 0xFF),
        FXRGBA(r: 0xFF, g: 0x64, b: 0x00),
        FXRGBA(r: 0xFF, g: 0xC8, b: 0x00),
    ]

    /// 跑全量矩阵（纯计算，不碰 HID）
    static func run() -> CompatReport {
        var rows: [CompatRow] = []
        rows.append(contentsOf: modelRows())
        rows.append(contentsOf: builtinRows())
        rows.append(contentsOf: peripheralRows(group: "外设", devices: PeripheralCatalog.shared.devices))
        rows.append(contentsOf: peripheralRows(group: "整机内置", devices: PeripheralCatalog.shared.chassisDevices))

        let notes = [
            "机型 \(ModelCatalog.shared.modelCount) 款 / 外设 \(PeripheralCatalog.shared.devices.count) 条 / 整机与内置键盘 \(PeripheralCatalog.shared.chassisCount) 条",
            "「待验证」= 库里有灯区但没有协议行，协议族按机型类别推断；帧结构与回读都对得上，但没在真机上确认过",
            "「未覆盖」= 库里没有灯区数据，或该外设族还没有内置编码器（不猜帧）",
            "「App 内置」= AlienwareCatalog 自带机型表（老 v1–v3 机器，AWCC 6.x 库里没有）；v3 的 12 字节通路按 17 R4 实抓帧建了 Mock 解码，灯区表实机核对过的机型才算通过",
            "本测试只验证组包与解码的一致性，不验证 USB 通道、固件差异与逐 LED 寻址",
            priorityNote(),
        ]

        return CompatReport(generatedAt: ISO8601DateFormatter().string(from: Date()),
                            appVersion: AppVersion.full,
                            rows: rows, notes: notes)
    }

    // MARK: - 机型

    private static func modelRows() -> [CompatRow] {
        ModelCatalog.shared.models.map { m in
            let base = CompatRow(id: "model:\(m.name)", group: "机型", name: m.name,
                                 detail: m.controllersText, family: "—",
                                 lights: m.zones.count, frames: 0, status: .skip, reason: "")

            guard !m.zones.isEmpty else {
                var r = base
                r.reason = m.chassisCode == nil ? "库内无灯区数据" : "只有整机码 \(m.chassisCode ?? "")，没有灯区表"
                return r
            }

            // 协议族：AWCC 机型行 → VID:PID 协议行 → 按机型类别推断（最后这条标待验证）
            let tron = m.protocolRule?.tron ?? ""
            let rowKey = protocolRowKey(for: m)
            let protocolRow = rowKey.flatMap { FXProtocolRows.row(key: $0) }
            let isV4: Bool
            switch tron {
            case "APIv4": isV4 = true
            case "APIv8": isV4 = false
            default:
                if let row = protocolRow {
                    isV4 = row.family == .v4
                } else {
                    isV4 = m.typeCode != 1 && m.typeCode != 8   // 台式机/组件多见于 v4 家族，笔记本走 v8
                }
            }
            let inferred = (m.protocolRule == nil || tron == "Unknown") && protocolRow == nil

            var r = base
            r.family = isV4 ? "v4" : "v8"

            // LightID 是 1 字节。AWCC 库里 999 是「整键盘」伪灯区，不是真灯号：
            // 组包时归一到 0x00（v4 全灯广播），否则 UInt8(999) 会直接崩。
            let wholeKeyboard = m.zones.contains { $0.index == 999 }
            let badIDs = m.zones.filter { $0.index < 0 || ($0.index > 0xFF && $0.index != 999) }
            guard badIDs.isEmpty else {
                r.status = .fail
                r.reason = "灯区索引超出 LightID 范围：\(badIDs.prefix(3).map { "\($0.index)" }.joined(separator: ","))"
                return r
            }

            var lights: [FXSceneLight] = []
            for (offset, zone) in m.zones.enumerated() {
                let id = UInt8(zone.index == 999 ? 0 : zone.index)
                if lights.contains(where: { $0.id == id }) { continue }   // 999 与真灯 0 撞号时只留一条
                lights.append(FXSceneLight(id: id, color: palette[offset % palette.count]))
            }
            let packets = isV4
                ? FXSceneBuilder.v4(lights: lights, dimming: 0x00)
                : FXSceneBuilder.v8(lights: lights, brightness: 0x0A)
            r.frames = packets.count

            guard !packets.isEmpty else {
                r.status = .fail
                r.reason = "场景组包为空"
                return r
            }

            let device = FXMockDevice(family: isV4 ? .v4 : .v8)
            packets.forEach { device.consume($0) }

            guard device.violations.isEmpty else {
                r.status = .fail
                r.reason = device.violations[0]
                return r
            }

            // 回读比对：应回的灯数 = 灯区数；每盏灯的颜色要在公差内
            let expected = lights.reduce(into: [UInt8: FXRGBA]()) { $0[$1.id] = $1.color }
            let decoded = device.lights
            if decoded.count != expected.count {
                r.status = .fail
                r.reason = "回读灯数 \(decoded.count) ≠ 灯区数 \(expected.count)"
                return r
            }
            for (id, color) in expected {
                guard let got = decoded[id]?.color else {
                    r.status = .fail
                    r.reason = "灯 \(id) 没有被回读出来"
                    return r
                }
                if abs(Int(got.r) - Int(color.r)) > 2
                    || abs(Int(got.g) - Int(color.g)) > 2
                    || abs(Int(got.b) - Int(color.b)) > 2 {
                    r.status = .fail
                    r.reason = "灯 \(id) 回读色 \(got.hex) ≠ 下发色 \(color.hex)"
                    return r
                }
            }

            let multiLed = m.zones.filter { $0.leds > 1 }.count
            if wholeKeyboard {
                r.status = .infer
                r.reason = "库里用 AWCC 的 999 伪灯区表示整键盘，只能整键盘上色（组包归一到 0x00 全灯广播）"
                return r
            }
            r.status = inferred ? .infer : .pass
            if !inferred, tron.isEmpty, let row = protocolRow, let key = rowKey {
                r.reason = "协议行 \(key) · \(row.family.title)（\(row.evidence)）；Mock 回读一致"
            } else {
                r.reason = inferred
                    ? "协议族按 \(m.kind ?? "机型类别") 推断为 \(r.family)，未在真机确认"
                    : (multiLed > 0 ? "含 \(multiLed) 个多灯灯区，按灯区整组下发" : "协议行 \(tron)，帧结构与回读一致")
            }
            return r
        }
    }

    // MARK: - App 自带机型表（老协议族）

    /// AWCC 6.x 机型库只收 v4/v8 那一代；17 R4 这类 v1–v3 机器在 AlienwareCatalog 里，
    /// 既不能漏报成「未覆盖」，也不能假装 Mock 验证过——Mock 只实现 v4/v8 解码。
    private static func builtinRows() -> [CompatRow] {
        AlienwareCatalog.models.map { m in
            var r = CompatRow(id: "builtin:\(m.id)", group: "App 内置", name: m.name,
                              detail: [m.generation ?? "", m.category].filter { !$0.isEmpty }.joined(separator: " · "),
                              family: m.protocol.rawValue, lights: m.zones ?? 0, frames: 0,
                              status: .skip, reason: "")

            switch m.protocol {
            case .apiV4, .apiV8:
                guard let count = m.zones, count > 0 else {
                    r.reason = "只登记了整机，没有灯区表，帧结构无法构造"
                    return r
                }
                let lights = (0..<count).map { FXSceneLight(id: UInt8($0), color: palette[$0 % palette.count]) }
                let packets = m.protocol == .apiV4
                    ? FXSceneBuilder.v4(lights: lights)
                    : FXSceneBuilder.v8(lights: lights)
                r.frames = packets.count
                r.status = .infer
                r.reason = "组包 \(packets.count) 帧；机型表未标实测，等真机确认"
                return r

            case .apiV3:
                return v3Row(m, base: r)

            default:
                r.reason = "\(m.protocol.rawValue) 老协议族，App 未接下发通道"
                return r
            }
        }
    }


    // MARK: - v3（12 字节）逐灯核对

    /// 17 R4 的 11 盏可下色灯区：v3 组号 + 组内 24 位掩码真值
    /// （AWCC 官方 SystemLedsZones.xml，并在真机上逐盏点亮复核过）
    static var v3ReferenceZones: [(group: UInt8, mask: UInt32)] {
        LightZone.orderedHardware.compactMap { zone in
            zone.hardwareAddress.map { ($0.group, $0.mask) }
        }
    }

    /// v3 走「组号 + 24 位掩码」寻址，组号/掩码没法从灯区数推出来，
    /// 所以只对灯区表在真机逐盏核对过的机型做逐灯比对（目前是 17 R4）。
    private static func v3Row(_ m: AlienwareModel, base: CompatRow) -> CompatRow {
        var r = base
        guard m.zonesVerified, let zoneCount = m.zones, zoneCount > 0 else {
            r.status = .infer
            r.reason = m.zones.map { "\($0) 灯区已登记但未上机核对；v3 解码已就绪，缺组号/掩码真值" }
                ?? "v3 12 字节族；灯区数未知，组号与掩码无从构造"
            return r
        }

        // 17 R4 的 11 个可下色灯区：组号与掩码取自 AWCC 官方 SystemLedsZones.xml，
        // 并在真机上逐盏点亮复核过（LightZone.hardwareAddress）
        let zones: [(group: UInt8, mask: UInt32, color: FXRGBA)] =
            v3ReferenceZones.enumerated().map { offset, zone in
                (zone.group, zone.mask, palette[offset % palette.count])
            }
        guard !zones.isEmpty else {
            r.status = .fail
            r.reason = "v3 灯区没有硬件地址，组包为空"
            return r
        }

        let packets = FXSceneBuilder.v3(zones: zones)
        r.frames = packets.count
        guard !packets.isEmpty else {
            r.status = .fail
            r.reason = "v3 场景组包为空"
            return r
        }

        let device = FXMockDevice(family: .v3)
        packets.forEach { device.consume($0) }
        guard device.violations.isEmpty else {
            r.status = .fail
            r.reason = device.violations[0]
            return r
        }

        let expected = Dictionary(zones.map { ($0.group, $0.color) }, uniquingKeysWith: { a, _ in a })
        let decoded = device.lights
        guard decoded.count == expected.count else {
            r.status = .fail
            r.reason = "v3 回读组数 \(decoded.count) ≠ 灯区数 \(expected.count)"
            return r
        }
        for (group, color) in expected {
            guard let got = decoded[group]?.color else {
                r.status = .fail
                r.reason = String(format: "v3 组 %02X 没有被回读出来", group)
                return r
            }
            if abs(Int(got.r) - Int(color.r)) > 2
                || abs(Int(got.g) - Int(color.g)) > 2
                || abs(Int(got.b) - Int(color.b)) > 2 {
                r.status = .fail
                r.reason = String(format: "v3 组 %02X 回读色 %@ ≠ 下发色 %@", group, got.hex, color.hex)
                return r
            }
        }

        r.status = .pass
        if let live = liveV3Proof(m) {
            r.reason = "v3 12 字节：\(zones.count) 盏灯逐帧下发，Mock 逐盏回读一致；\(live)"
        } else {
            r.reason = "v3 12 字节：\(zones.count) 盏灯按官方组号/掩码逐帧下发，Mock 逐盏回读一致（灯区表取自 17 R4 实机抓帧，本机未接该机型）"
        }
        return r
    }

    /// 如果当前连着的真机就是这一行，用实机读到的 VID:PID / 协议族 / 输出报长当证据，
    /// 否则退回「灯区表来自实机抓帧」的说法，避免在别的机器上冒充真机核对过。
    private static func liveV3Proof(_ m: AlienwareModel) -> String? {
        guard let info = AlienFXController.shared.deviceInfo else { return nil }
        let product = info.productName.lowercased()
        let modelName = info.model.name.lowercased()
        let hit = m.productTokens.contains { token in
            !token.isEmpty && (product.contains(token.lowercased()) || modelName.contains(token.lowercased()))
        } || modelName == m.name.lowercased()
        guard hit else { return nil }
        let fw = AlienFXController.shared.firmwareVersion ?? "未读到"
        return String(format: "本机实机在线核对（%04X:%04X · %@ · %d 字节输出 · 固件 %@）",
                      info.vendorID, info.productID, info.proto.rawValue, info.outputReportSize, fw)
    }

    /// 机型对应的 VID:PID 协议行 key（优先取 187C 主灯控制器）
    private static func protocolRowKey(for m: ModelEntry) -> String? {
        guard let controller = m.controllers.first(where: { $0.vid.uppercased() == "187C" })
                ?? m.controllers.first else { return nil }
        return FXProtocolRows.key(vid: controller.vid, pid: controller.pid)
    }

    /// 优先补谁的协议行：先看用户提交的机型分布，没有上报就按库内同段机型最多的段
    private static func priorityNote() -> String {
        let lead = DeviceReportService.modelLeaderboard()
        if let top = lead.first {
            return "设备上报最多：\(top.name) × \(top.count)，优先补它的协议行"
        }
        return "还没有设备上报；协议行这轮先补 187C:0550（AWCC 库同段机型最多，共 \(ModelCatalog.shared.models.filter { ($0.controllers.first?.pid.uppercased() ?? "").hasSuffix("550") }.count) 款）"
    }

    // MARK: - 外设

    private static func peripheralRows(group: String, devices: [CatalogDevice]) -> [CompatRow] {
        devices.map { d in
            let name = "\(d.model) · \(d.vendor)"
            let detail = String(format: "%04X:%04X · %@", d.vid, d.pid, d.category)
            var r = CompatRow(id: "\(group):\(d.vid):\(d.pid)", group: group, name: name,
                              detail: detail, family: d.family.title, lights: 0, frames: 0,
                              status: .skip, reason: "")

            guard d.family != .none else {
                // 187C:1015 起是新一批 Dell 标的 AW 显示器（AW2725Q / AW3425DW 等），
                // 协议族表里还没有这一段，别误报成"无灯效"
                if d.vid == 0x187C && d.pid >= 0x1015 {
                    r.reason = String(format: "新 PID 段 187C:%04X 协议族未录入，暂跳过（等用户上报或抓包补）", d.pid)
                } else {
                    r.reason = "该 VID/PID 属无灯效设备（耳机 / USB 桥）"
                }
                return r
            }

            let frames = PeripheralFrameExport.frames(family: d.family)
            r.frames = frames.count
            guard !frames.isEmpty else {
                r.status = .skip
                r.reason = "\(d.family.title) 还没有内置编码器，等真机抓包后补"
                return r
            }

            // 结构自检：不许有 0 长度帧，长度不得超过 HID 报文上限
            if let bad = frames.first(where: { $0.bytes.isEmpty || $0.bytes.count > 65 }) {
                r.status = .fail
                r.reason = "帧「\(bad.name)」长度 \(bad.bytes.count) 不合法"
                return r
            }

            // 编码帧回读校验：把导出帧交给对应 Mock 解码器，挑出前导码 / 常量位 / 长度自洽问题
            let mockIssues = Self.verifyPeripheralFrames(family: d.family, frames: frames)
            guard mockIssues.isEmpty else {
                r.status = .fail
                r.reason = "Mock 解码：\(mockIssues[0])"
                return r
            }

            r.status = d.family.canSend ? .pass : .infer
            r.reason = d.family.canSend
                ? "编码器可用（\(frames.count) 帧），该族已硬件验证"
                : "编码器可用（\(frames.count) 帧），但该族尚未硬件验证"
            return r
        }
    }

    // MARK: - 导出

    /// 把某族导出帧喂给对应 Mock 解码器，返回解码挑出的结构问题；无可解码族返回空。
    private static func verifyPeripheralFrames(family: PeripheralFamily,
                                               frames: [PeripheralExportFrame]) -> [String] {
        let mock: FXMockDevice
        switch family {
        case .keyboardV8: mock = FXMockDevice(family: .v8)
        case .chassisV4:  mock = FXMockDevice(family: .v4)
        case .mouse5A:    mock = FXMockDevice(family: .mouse5A)
        case .keyboardV5, .displayV6, .none: return []
        }
        for frame in frames {
            mock.consume(FXPacket(transport: .setReport, payload: frame.bytes, note: frame.name))
        }
        return mock.violations
    }

    static func json(_ report: CompatReport) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(report) else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    /// 给用户看的总览页：统计条 + 分组表格
    static func html(_ report: CompatReport) -> String {
        func pct(_ v: Double) -> String { String(format: "%.1f%%", v * 100) }

        var rowsHTML = ""
        for group in report.groups {
            let list = report.rows(in: group)
            rowsHTML += "<h2>\(escape(group)) <span class=\"dim\">\(list.count) 条</span></h2><table><thead><tr>"
            rowsHTML += "<th>名称</th><th>标识</th><th>协议族</th><th>灯/帧</th><th>结果</th><th>说明</th></tr></thead><tbody>"
            for r in list {
                rowsHTML += "<tr class=\"\(r.status.rawValue)\"><td>\(escape(r.name))</td><td class=\"mono\">\(escape(r.detail))</td>"
                rowsHTML += "<td class=\"mono\">\(escape(r.family))</td><td class=\"mono\">\(r.lights) / \(r.frames)</td>"
                rowsHTML += "<td><span class=\"tag\">\(r.status.title)</span></td><td>\(escape(r.reason))</td></tr>"
            }
            rowsHTML += "</tbody></table>"
        }

        let notesHTML = report.notes.map { "<li>\(escape($0))</li>" }.joined()

        return """
        <!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
        <title>AlienMAC 兼容性总览 \(escape(report.appVersion))</title>
        <style>
        :root{color-scheme:dark}
        body{margin:0;padding:40px;background:#08090c;color:#e8ecf4;
             font:14px/1.6 -apple-system,"SF Pro SC","PingFang SC",sans-serif}
        h1{font-size:24px;margin:0 0 4px}
        .dim{color:#7d879b;font-weight:400;font-size:13px}
        .cards{display:flex;gap:12px;margin:22px 0 28px;flex-wrap:wrap}
        .card{padding:14px 18px;border-radius:14px;background:#11141b;border:1px solid #1e2330;min-width:120px}
        .card b{display:block;font-size:26px;margin-bottom:2px}
        .pass b{color:#3ddc84}.infer b{color:#ffc857}.fail b{color:#ff5d5d}.skip b{color:#8d94a5}
        h2{font-size:16px;margin:28px 0 10px}
        table{width:100%;border-collapse:collapse;font-size:12.5px}
        th,td{text-align:left;padding:7px 10px;border-bottom:1px solid #1b2029;vertical-align:top}
        th{color:#8d94a5;font-weight:500;position:sticky;top:0;background:#08090c}
        .mono{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;color:#9aa6bd}
        tr.fail td{background:#2a1014}
        .tag{padding:1px 8px;border-radius:999px;font-size:11px;border:1px solid currentColor}
        tr.pass .tag{color:#3ddc84}tr.infer .tag{color:#ffc857}
        tr.fail .tag{color:#ff5d5d}tr.skip .tag{color:#8d94a5}
        ul{color:#9aa6bd;font-size:12.5px;padding-left:18px}
        </style></head><body>
        <h1>AlienMAC 全机型 / 全外设 Mock 覆盖</h1>
        <div class="dim">\(escape(report.generatedAt)) · App \(escape(report.appVersion)) · 共 \(report.total) 条</div>
        <div class="cards">
          <div class="card pass"><b>\(report.passCount)</b>通过</div>
          <div class="card infer"><b>\(report.inferCount)</b>待验证</div>
          <div class="card fail"><b>\(report.failCount)</b>失败</div>
          <div class="card skip"><b>\(report.skipCount)</b>未覆盖</div>
          <div class="card"><b>\(pct(report.coveredRatio))</b>可下发覆盖</div>
        </div>
        \(rowsHTML)
        <h2>口径</h2><ul>\(notesHTML)</ul>
        </body></html>
        """
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
