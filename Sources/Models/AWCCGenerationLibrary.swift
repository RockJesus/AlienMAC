//
//  AWCCGenerationLibrary.swift
//  AlienMAC
//
//  AWCC 历代支持机型总库：一本表把「官方支持过的笔记本 / 台式机」全部列出来，
//  再把两套既有数据挂到每一行上——
//    · AWCCCatalogStore（4.8 资源表：灯区掩码、能力开关、官方调色板、默认主题）
//    · ModelCatalog（6.x 整机码 / VID:PID / 社区实测灯区与逐键 LED）
//  没命中的机型不补空，详情里直说「灯表待补」，也不替用户猜归属。
//

import Foundation
import Combine

// MARK: - 原始表

struct AWCCGenerationModel: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var kind: String
    var family: String
    var line: String
    var year: Int
    var generations: [String]
    var resource: String?
    var aliases: [String]
    var note: String?
}

struct AWCCGenerationFile: Codable {
    var schema: Int
    var source: String
    var note: String?
    var models: [AWCCGenerationModel]
}

// MARK: - 合并后的一行

struct ModelLibraryItem: Identifiable {
    var record: AWCCGenerationModel
    /// 4.8 资源表（灯区掩码 / 能力 / 调色板 / 默认主题）
    var legacy: AWCCModelInfo?
    /// 6.x 社区实测整机条目（整机码 / VID:PID / 灯区）
    var chassis: ModelEntry?
    /// 同机型的内置键盘条目（逐键 LED）
    var keyboard: ModelEntry?

    var id: String { record.id }
    var name: String { record.name }
    var kind: String { record.kind }
    var line: String { record.line }
    var year: Int { record.year }
    var generations: [String] { record.generations }

    var zoneCount: Int {
        if let chassis, chassis.zoneCount > 0 { return chassis.zoneCount }
        if let legacy { return legacy.zoneRows.count }
        return 0
    }

    var ledTotal: Int {
        if let chassis, chassis.zoneLedTotal > 0 { return chassis.zoneLedTotal }
        if let legacy { return legacy.leds.count }
        return 0
    }

    var perKeyCount: Int {
        if let chassis, chassis.perKeyCount > 0 { return chassis.perKeyCount }
        if let keyboard { return keyboard.perKeyCount }
        return 0
    }

    var chassisCodes: [String] { chassis?.chassisVariants ?? [] }
    var chassisCode: String? { chassis?.chassisCode }
    var controllers: [ModelController] { chassis?.controllers ?? [] }

    /// 本 App 能不能真的点灯：有 4.8 资源、或 6.x 同代协议才有依据
    var support: AWCCControlSupport {
        if let legacy { return legacy.controlSupport }
        if chassis != nil {
            return kind == "台式机" ? .noUserChannel : .sameProtocolUnverified
        }
        return .unknown
    }

    /// 社区表里这一条其实是「几款机型共用一行」时，把被借用的名字交出来。
    /// 只认真正的同族合并（归一化后与自身机型名不同），自己精确命中则不算。
    var sharedChassisName: String? {
        guard let chassis, chassis.zoneCount > 0, chassis.name.contains("/") else { return nil }
        let own = AWCCGenerationLibrary.normalize(record.name)
        let row = AWCCGenerationLibrary.normalize(chassis.name)
        return row == own ? nil : chassis.name
    }

    /// 灯表来源：不让人把推导当成实测
    var zoneSource: String {
        if let chassis, chassis.zoneCount > 0 {
            let base = chassis.chassisCode == nil ? "社区实测（AWCC 5）" : "社区实测（6.x）"
            if let shared = sharedChassisName { return base + " · 按 \(shared) 同族" }
            return base
        }
        if legacy != nil { return "AWCC 4.8 资源表" }
        return "待补"
    }

    var hasLightingTable: Bool { zoneSource != "待补" }

    var generationText: String {
        record.generations.isEmpty ? "—" : record.generations.joined(separator: " / ")
    }
}

// MARK: - 总库

final class AWCCGenerationLibrary: ObservableObject {

    static let shared = AWCCGenerationLibrary()

    let file: AWCCGenerationFile?
    let source: String
    let items: [ModelLibraryItem]
    /// 官方 6.x 元数据检索索引：机型 id → 型号 / 灯珠名 / 灯组名 / 动画名 / 宏键名（已小写拼接）
    private let officialIndex: [String: String]
    /// 同一份索引的可显示原名，用于「官方：NumPad」这类命中提示
    private let officialParts: [String: [String]]

    /// 列表分组顺序（先笔记本后台式，从老到新）
    static let lineOrder: [String] = [
        "M 系列", "数字系列", "m 系列", "x 系列", "m16 / m18", "2025 新命名",
        "Area-51", "Aurora", "X51", "Alpha", "配件", "资源代号", "Dell G 系列"
    ]

    private init() {
        let loaded = Self.loadFile()
        file = loaded
        source = loaded?.source ?? ""
        let built = Self.buildItems(from: loaded?.models ?? [])
        items = built
        let index = Self.buildOfficialIndex(items: built)
        officialIndex = index.hay
        officialParts = index.parts
    }

    /// 把每台机型对应的 AWCC 6.x 官方灯珠名/灯组/动画/宏键拼成一段可检索文本
    private static func buildOfficialIndex(items: [ModelLibraryItem])
        -> (hay: [String: String], parts: [String: [String]]) {
        let zones = AWCC6Zones.shared
        var hay: [String: String] = [:]
        var parts: [String: [String]] = [:]
        for item in items {
            let vp = item.controllers.first.flatMap { c -> (UInt32, UInt32)? in
                guard let v = UInt32(c.vid, radix: 16), let p = UInt32(c.pid, radix: 16) else { return nil }
                return (v, p)
            }
            guard let d = zones.device(forChassis: item.chassisCode, variants: item.chassisCodes,
                                       vid: vp?.0, pid: vp?.1) else { continue }
            // 命中提示只报灯珠/灯组/动画/宏键，不复述机型名本身
            let named = d.leds.map(\.name) + d.groups.map(\.name) + d.animations.map(\.name) + d.keys.map(\.name)
            parts[item.id] = named
            hay[item.id] = ([d.name, d.model, d.deviceTypeText] + named).joined(separator: " ").lowercased()
        }
        return (hay, parts)
    }

    /// 该机型是否有 AWCC 6.x 官方灯表
    func hasOfficial(item: ModelLibraryItem) -> Bool { officialIndex[item.id] != nil }

    /// 搜索词命中的官方名称（灯珠 / 灯组 / 动画 / 宏键），最多 3 条，用于结果行提示
    func officialHits(for item: ModelLibraryItem, keyword: String) -> [String] {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !kw.isEmpty, let names = officialParts[item.id] else { return [] }
        var hits: [String] = []
        for name in names where name.lowercased().contains(kw) {
            if !hits.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                hits.append(name)
            }
            if hits.count >= 3 { break }
        }
        return hits
    }

    private static func loadFile() -> AWCCGenerationFile? {
        let bundle = Bundle.main
        let candidates: [URL?] = [
            bundle.url(forResource: "awcc-generation-models", withExtension: "json"),
            bundle.url(forResource: "awcc-generation-models", withExtension: "json", subdirectory: "Resources")
        ]
        for case let url? in candidates {
            guard let data = try? Data(contentsOf: url) else { continue }
            if let decoded = try? JSONDecoder().decode(AWCCGenerationFile.self, from: data) {
                return decoded
            }
        }
        return nil
    }

    // MARK: 统计

    var notebookCount: Int { items.filter { $0.kind == "笔记本" }.count }
    var desktopCount: Int { items.filter { $0.kind == "台式机" }.count }
    var accessoryCount: Int { items.filter { $0.kind == "配件" }.count }
    var withTableCount: Int { items.filter { $0.hasLightingTable }.count }
    var legacyCount: Int { items.filter { $0.legacy != nil }.count }
    var chassisCount: Int { items.filter { $0.chassis != nil }.count }
    var perKeyCount: Int { items.filter { $0.perKeyCount > 0 }.count }

    func item(id: String) -> ModelLibraryItem? { items.first { $0.id == id } }

    // MARK: 过滤

    func filtered(kind: String, generation: String, keyword: String) -> [ModelLibraryItem] {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return items.filter { item in
            if kind != "全部" && item.kind != kind { return false }
            if generation != "全部" && !item.generations.contains(where: { $0.hasPrefix(generation) }) { return false }
            guard !kw.isEmpty else { return true }
            let singles = [item.record.resource ?? "", item.chassisCode ?? "", item.record.note ?? ""]
            let hay = ([item.name, item.record.family, item.record.line]
                       + item.record.aliases
                       + item.chassisCodes
                       + item.controllers.map { "\($0.vid):\($0.pid)" }
                       + singles).joined(separator: " ").lowercased()
            if hay.contains(kw) { return true }
            // 官方 6.x 口径：灯珠名 / 灯组名 / 动画名 / 宏键名 也能搜到机型
            return officialIndex[item.id]?.contains(kw) ?? false
        }
    }

    /// 按 line 分组，组内按年份、名称排序；同一年份里资源表在册的排前面
    func grouped(_ list: [ModelLibraryItem]) -> [(String, [ModelLibraryItem])] {
        var buckets: [String: [ModelLibraryItem]] = [:]
        for item in list { buckets[item.line, default: []].append(item) }
        let order = Self.lineOrder.filter { buckets[$0] != nil }
            + buckets.keys.filter { !Self.lineOrder.contains($0) }.sorted()
        return order.map { line in
            let rows = buckets[line, default: []].sorted { lhs, rhs in
                if lhs.year != rhs.year { return lhs.year < rhs.year }
                if (lhs.legacy != nil) != (rhs.legacy != nil) { return lhs.legacy != nil }
                return lhs.name < rhs.name
            }
            return (line, rows)
        }
    }

    // MARK: 合并

    private static func buildItems(from records: [AWCCGenerationModel]) -> [ModelLibraryItem] {
        let catalogModels = ModelCatalog.shared.models
        let legacies = AWCCCatalogStore.shared.models

        var chassisIndex: [String: [ModelEntry]] = [:]
        var keyboardIndex: [String: [ModelEntry]] = [:]
        for entry in catalogModels {
            let norm = normalize(entry.name)
            guard !norm.isEmpty else { continue }
            switch entry.kind {
            case "笔记本", "台式机": chassisIndex[norm, default: []].append(entry)
            case "内置键盘":        keyboardIndex[norm, default: []].append(entry)
            default: break
            }
        }

        return records.map { record in
            let keys = ([record.name] + record.aliases).map(normalize).filter { !$0.isEmpty }
            let legacy = record.resource.flatMap { res in
                legacies.first { $0.id.caseInsensitiveCompare(res) == .orderedSame }
            }
            return ModelLibraryItem(
                record: record,
                legacy: legacy,
                chassis: pick(keys: keys, in: chassisIndex),
                keyboard: pick(keys: keys, in: keyboardIndex)
            )
        }
    }

    /// 同名/别名精确命中；多条命中时取灯区最多的那条（社区表里同一机型常有 4 区与全键两条）
    private static func pick(keys: [String], in index: [String: [ModelEntry]]) -> ModelEntry? {
        var candidates: [ModelEntry] = []
        for key in keys {
            if let rows = index[key] { candidates.append(contentsOf: rows) }
        }
        return candidates.max { lhs, rhs in
            if lhs.zoneCount != rhs.zoneCount { return lhs.zoneCount < rhs.zoneCount }
            return lhs.perKeyCount < rhs.perKeyCount
        }
    }

    /// 归一化：去掉品牌词、空格、连字符与「· 变体」后缀、括号备注、键盘后缀
    static func normalize(_ raw: String) -> String {
        var text = raw.lowercased()
        if let cut = text.firstIndex(of: "·") { text = String(text[..<cut]) }
        text = text.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression)
        for token in ["alienware", "dell", " ", "-", "_", "/", ".", "（", "）", "(", ")"] {
            text = text.replacingOccurrences(of: token, with: "")
        }
        for suffix in ["cherrymechanicalaikb", "cherrymechanicalkb", "advancedkb", "standardkb",
                       "standardkeyboard", "4zone", "keyboard"] {
            if text.hasSuffix(suffix) { text = String(text.dropLast(suffix.count)) }
        }
        return text
    }
}
