//
//  ModelCatalog.swift
//  AlienMAC
//
//  内置机型库（AWCC 设备库 v3）：29 个具名机型 / 1954 条灯区 / 365 条逐键 LED 索引。
//  数据源为社区实测表（T-Troll devices.csv + 10/11/12 三张表），随 App 打包（Resources/ModelCatalog.json）。
//  口径：原表直录，没有逐键映射的机型 keys 为空 —— 不推断、不补空。
//

import Foundation
import Combine

struct ModelController: Codable, Hashable, Identifiable {
    let vid: String
    let pid: String
    let name: String

    var id: String { "\(vid):\(pid):\(name)" }
    /// 规范化成 "187C:0530"
    var key: String { "\(vid.uppercased()):\(pid.uppercased())" }
}

struct ModelZone: Codable, Hashable {
    let index: Int
    let name: String
    let leds: Int
    let controller: String
}

struct ModelKey: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    let leds: [Int]
}

struct ModelProtocolRule: Codable, Hashable {
    let category: String
    let tron: String
    let keyboard: String
    let fan: String
    let note: String
    /// 12 表里那一行的原始机型名（可能与本机型名不同，靠别名对照归位）
    let source: String?
    /// 为什么能对上这一行（同名 / 合并行 / 连字符写法）
    let basis: String?
}

/// 12 表与 11 表机型名不一致时登记的一条对照
struct ModelProtocolAlias: Codable, Hashable {
    let source: String
    let targets: [String]
    let basis: String
}

/// 外部对照规则文件里的一条：自带协议值，便于别人补上内置表没对上的行
struct ExternalAliasRule: Codable, Hashable, Identifiable {
    let source: String
    let targets: [String]
    let basis: String
    let tron: String
    let keyboard: String
    let fan: String
    let note: String?

    var id: String { "\(source)->\(targets.joined(separator: "|"))" }
}

struct ExternalAliasFile: Codable {
    let schema: String
    let note: String?
    let aliases: [ExternalAliasRule]
}

/// 12 表里有、但 11 表没有对应机型的协议行
struct ModelUnmatchedProtocol: Codable, Hashable {
    let model: String
    let category: String
    let tron: String
    let keyboard: String
    let fan: String
    let note: String
}

struct ModelEntry: Codable, Hashable, Identifiable {
    let name: String
    let typeCode: Int
    let controllers: [ModelController]
    let zones: [ModelZone]
    let keys: [ModelKey]
    let protocolRule: ModelProtocolRule?
    let zoneCount: Int
    let zoneLedTotal: Int
    let perKeyCount: Int
    let keyLedTotal: Int
    let summaryZones: Int
    let summaryLedTotal: Int
    /// 机型域分类：笔记本 / 台式机 / 内置键盘 / 组件
    let kind: String?
    /// AWCC 6.14 官方整机码（基础码，如 0x0304）；AWCC 5 旧机型可能为空
    let chassisCode: String?
    /// 同一机型在官方里的全部码（含 _Upsell 变体）
    let chassisVariants: [String]
    /// 官方灯珠数（来自 LigthingInfo.Leds）
    let chassisLEDCount: Int?
    /// 官方设备类型：Laptop / Desktop / Keyboard / Component
    let chassisDeviceType: String?
    /// 官方世代：6.x 有整机码时为空；AWCC 5 旧机型为 "AWCC 5"
    let chassisGeneration: String?
    /// AWCC 5 官方模型 id（如 Area51R4），旧表里没有则为空
    let chassisLegacyID: String?
    /// AWCC 5 官方灯珠数
    let chassisLegacyLEDCount: Int?

    var id: String { name }

    private enum CodingKeys: String, CodingKey {
        case name, typeCode, controllers, zones, keys
        case protocolRule = "protocol"
        case zoneCount, zoneLedTotal, perKeyCount, keyLedTotal, summaryZones, summaryLedTotal
        case kind
        case chassisCode, chassisVariants, chassisLEDCount, chassisDeviceType
        case chassisGeneration, chassisLegacyID, chassisLegacyLEDCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        typeCode = try c.decodeIfPresent(Int.self, forKey: .typeCode) ?? 0
        controllers = try c.decodeIfPresent([ModelController].self, forKey: .controllers) ?? []
        zones = try c.decodeIfPresent([ModelZone].self, forKey: .zones) ?? []
        keys = try c.decodeIfPresent([ModelKey].self, forKey: .keys) ?? []
        protocolRule = try c.decodeIfPresent(ModelProtocolRule.self, forKey: .protocolRule)
        zoneCount = try c.decodeIfPresent(Int.self, forKey: .zoneCount) ?? zones.count
        zoneLedTotal = try c.decodeIfPresent(Int.self, forKey: .zoneLedTotal) ?? 0
        perKeyCount = try c.decodeIfPresent(Int.self, forKey: .perKeyCount) ?? keys.count
        keyLedTotal = try c.decodeIfPresent(Int.self, forKey: .keyLedTotal) ?? 0
        summaryZones = try c.decodeIfPresent(Int.self, forKey: .summaryZones) ?? zoneCount
        summaryLedTotal = try c.decodeIfPresent(Int.self, forKey: .summaryLedTotal) ?? 0
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        chassisCode = try c.decodeIfPresent(String.self, forKey: .chassisCode)
        chassisVariants = try c.decodeIfPresent([String].self, forKey: .chassisVariants) ?? []
        chassisLEDCount = try c.decodeIfPresent(Int.self, forKey: .chassisLEDCount)
        chassisDeviceType = try c.decodeIfPresent(String.self, forKey: .chassisDeviceType)
        chassisGeneration = try c.decodeIfPresent(String.self, forKey: .chassisGeneration)
        chassisLegacyID = try c.decodeIfPresent(String.self, forKey: .chassisLegacyID)
        chassisLegacyLEDCount = try c.decodeIfPresent(Int.self, forKey: .chassisLegacyLEDCount)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(typeCode, forKey: .typeCode)
        try c.encode(controllers, forKey: .controllers)
        try c.encode(zones, forKey: .zones)
        try c.encode(keys, forKey: .keys)
        try c.encodeIfPresent(protocolRule, forKey: .protocolRule)
        try c.encode(zoneCount, forKey: .zoneCount)
        try c.encode(zoneLedTotal, forKey: .zoneLedTotal)
        try c.encode(perKeyCount, forKey: .perKeyCount)
        try c.encode(keyLedTotal, forKey: .keyLedTotal)
        try c.encode(summaryZones, forKey: .summaryZones)
        try c.encode(summaryLedTotal, forKey: .summaryLedTotal)
        try c.encodeIfPresent(kind, forKey: .kind)
        try c.encodeIfPresent(chassisCode, forKey: .chassisCode)
        try c.encode(chassisVariants, forKey: .chassisVariants)
        try c.encodeIfPresent(chassisLEDCount, forKey: .chassisLEDCount)
        try c.encodeIfPresent(chassisDeviceType, forKey: .chassisDeviceType)
        try c.encodeIfPresent(chassisGeneration, forKey: .chassisGeneration)
        try c.encodeIfPresent(chassisLegacyID, forKey: .chassisLegacyID)
        try c.encodeIfPresent(chassisLegacyLEDCount, forKey: .chassisLegacyLEDCount)
    }

    init(name: String, typeCode: Int, controllers: [ModelController], zones: [ModelZone],
         keys: [ModelKey], protocolRule: ModelProtocolRule?,
         zoneCount: Int, zoneLedTotal: Int, perKeyCount: Int, keyLedTotal: Int,
         summaryZones: Int, summaryLedTotal: Int, kind: String? = nil,
         chassisCode: String? = nil, chassisVariants: [String] = [],
         chassisLEDCount: Int? = nil, chassisDeviceType: String? = nil,
         chassisGeneration: String? = nil, chassisLegacyID: String? = nil,
         chassisLegacyLEDCount: Int? = nil) {
        self.kind = kind
        self.chassisCode = chassisCode
        self.chassisVariants = chassisVariants
        self.chassisLEDCount = chassisLEDCount
        self.chassisDeviceType = chassisDeviceType
        self.chassisGeneration = chassisGeneration
        self.chassisLegacyID = chassisLegacyID
        self.chassisLegacyLEDCount = chassisLegacyLEDCount
        self.name = name
        self.typeCode = typeCode
        self.controllers = controllers
        self.zones = zones
        self.keys = keys
        self.protocolRule = protocolRule
        self.zoneCount = zoneCount
        self.zoneLedTotal = zoneLedTotal
        self.perKeyCount = perKeyCount
        self.keyLedTotal = keyLedTotal
        self.summaryZones = summaryZones
        self.summaryLedTotal = summaryLedTotal
    }

    /// 换一条协议行（用于外部对照注入），其余字段原样保留
    func setting(protocolRule p: ModelProtocolRule?) -> ModelEntry {
        ModelEntry(name: name, typeCode: typeCode, controllers: controllers, zones: zones,
                   keys: keys, protocolRule: p,
                   zoneCount: zoneCount, zoneLedTotal: zoneLedTotal,
                   perKeyCount: perKeyCount, keyLedTotal: keyLedTotal,
                   summaryZones: summaryZones, summaryLedTotal: summaryLedTotal, kind: kind,
                   chassisCode: chassisCode, chassisVariants: chassisVariants,
                   chassisLEDCount: chassisLEDCount, chassisDeviceType: chassisDeviceType,
                   chassisGeneration: chassisGeneration, chassisLegacyID: chassisLegacyID,
                   chassisLegacyLEDCount: chassisLegacyLEDCount)
    }

    var hasPerKey: Bool { !keys.isEmpty }

    var controllersText: String {
        controllers.isEmpty ? "—" : controllers.map { $0.key }.joined(separator: " · ")
    }

    var protocolText: String {
        guard let p = protocolRule else { return "v3 表里没有这款的协议行" }
        return "\(p.tron) / \(p.keyboard) / \(p.fan)"
    }

    /// 该机型所有键引用到的 LED 索引上限（没有逐键映射时退回灯区总 LED）
    var ledIndexCeiling: Int {
        let fromKeys = keys.flatMap { $0.leds }.max() ?? -1
        return max(fromKeys, 0)
    }
}

struct ModelCatalogFile: Codable {
    let schema: String
    let source: String
    let provenance: String
    let generatedAt: String
    let models: [ModelEntry]
    let protocolAliases: [ModelProtocolAlias]?
    let unmatchedProtocols: [ModelUnmatchedProtocol]?
}

final class ModelCatalog: ObservableObject {
    static let shared = ModelCatalog()

    @Published private(set) var models: [ModelEntry]
    /// 已导入的外部对照（来源不是内置表，界面要标「未验证」）
    private(set) var externalAliases: [ExternalAliasRule] = []
    let source: String
    let generatedAt: String
    let protocolAliases: [ModelProtocolAlias]
    let unmatchedProtocols: [ModelUnmatchedProtocol]

    var modelCount: Int { models.count }

    /// VID:PID → 库里共用这个键的机型数。>1 说明该键一对多（0x0550 三十多款），
    /// 界面上要标出来，免得有人以为按 PID 就能认准机型。
    private(set) lazy var pidShareCount: [String: Int] = {
        var counts: [String: Int] = [:]
        for m in models {
            for key in Set(m.controllers.map { $0.key }) {
                counts[key, default: 0] += 1
            }
        }
        return counts
    }()

    /// 该机型第一条控制器键在库里被几款机型共用（没有控制器时为 0）
    func sharedPIDCount(for m: ModelEntry) -> Int {
        guard let key = m.controllers.first?.key else { return 0 }
        return pidShareCount[key] ?? 0
    }
    var zoneTotal: Int { models.reduce(0) { $0 + $1.zoneCount } }
    var perKeyModelCount: Int { models.filter { $0.hasPerKey }.count }
    var keyTotal: Int { models.reduce(0) { $0 + $1.perKeyCount } }
    var withProtocolCount: Int { models.filter { $0.protocolRule != nil }.count }
    /// 机型域分类计数（笔记本 / 台式机 / 内置键盘 / 组件）
    var kindCounts: [(String, Int)] {
        var c: [String: Int] = [:]
        for m in models { c[m.kind ?? "未分类", default: 0] += 1 }
        return c.sorted { $0.value > $1.value }.map { ($0.key, $0.value) }
    }
    var builtInProtocolCount: Int { models.filter { $0.protocolRule != nil && $0.protocolRule?.category != "外部对照" }.count }
    /// 已挂官方 AWCC 6 整机码的机型数
    var chassisCodeCount: Int { models.filter { $0.chassisCode != nil }.count }
    var chassisLegacyCount: Int { models.filter { $0.chassisCode == nil && $0.chassisGeneration != nil }.count }
    /// 官方归属覆盖率：6.x 整机码 + AWCC 5 世代标记
    var chassisIdentityCount: Int {
        models.filter { $0.chassisCode != nil || $0.chassisGeneration != nil }.count
    }
    var chassisVariantCount: Int { models.reduce(0) { $0 + $1.chassisVariants.count } }

    /// 把外部对照规则并进来：只补仍然没有协议行的机型，已内置的不覆盖。
    /// 返回实际补上的机型数。
    @discardableResult
    func applyExternalAliases(_ rules: [ExternalAliasRule]) -> Int {
        var next = models
        var applied = 0
        for rule in rules {
            for (i, m) in next.enumerated() {
                guard rule.targets.contains(m.name), m.protocolRule == nil else { continue }
                let p = ModelProtocolRule(category: "外部对照", tron: rule.tron, keyboard: rule.keyboard,
                                          fan: rule.fan, note: rule.note ?? "",
                                          source: rule.source,
                                          basis: rule.basis + "（外部对照，未验证）")
                next[i] = m.setting(protocolRule: p)
                applied += 1
            }
        }
        if applied > 0 {
            models = next
            externalAliases.append(contentsOf: rules)
        }
        return applied
    }

    private convenience init() {
        var parsed: ModelCatalogFile?
        if let url = Bundle.main.url(forResource: "ModelCatalog", withExtension: "json"),
           let data = try? Data(contentsOf: url) {
            parsed = try? JSONDecoder().decode(ModelCatalogFile.self, from: data)
        } else {
            NSLog("AlienMAC 机型库未找到 ModelCatalog.json")
        }
        self.init(file: parsed)
        // 与 ALIENMAC_PROBE_IMPORT 同一套用法：启动时按路径导入外部对照，只补空、不改内置
        if let path = ProcessInfo.processInfo.environment["ALIENMAC_ALIAS_IMPORT"], !path.isEmpty,
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let file = try? JSONDecoder().decode(ExternalAliasFile.self, from: data),
           file.schema == "alienmac.aliases/1" {
            let applied = applyExternalAliases(file.aliases)
            NSLog("AlienMAC 外部对照：导入 \(file.aliases.count) 条，补上 \(applied) 款")
        }
        NSLog("AlienMAC 机型库：\(models.count) 款机型 / \(zoneTotal) 条灯区 / \(keyTotal) 条逐键 LED / \(withProtocolCount) 款有协议行")
    }

    /// 供测试与外部文件构造（不读 Bundle）
    init(file: ModelCatalogFile?) {
        models = file?.models ?? []
        source = file?.source ?? ""
        generatedAt = file?.generatedAt ?? ""
        protocolAliases = file?.protocolAliases ?? []
        unmatchedProtocols = file?.unmatchedProtocols ?? []
    }

    // MARK: - 查询

    func model(named name: String) -> ModelEntry? {
        models.first { $0.name == name }
    }

    /// 按 VID/PID 反查机型（大小写与十六进制写法都容忍）
    func models(vid: String, pid: String) -> [ModelEntry] {
        let v = Self.normalizeHex(vid)
        let p = Self.normalizeHex(pid)
        guard !v.isEmpty, !p.isEmpty else { return [] }
        return models.filter { m in
            m.controllers.contains { Self.normalizeHex($0.vid) == v && Self.normalizeHex($0.pid) == p }
        }
    }

    func models(vid: UInt32, pid: UInt32) -> [ModelEntry] {
        models(vid: String(format: "%04X", vid), pid: String(format: "%04X", pid))
    }

    /// 同 VID 但 PID 不同的机型（用于「本机型号不在表里，但同厂控制器有这些」的提示）
    func models(vidOnly vid: String) -> [ModelEntry] {
        let v = Self.normalizeHex(vid)
        guard !v.isEmpty else { return [] }
        return models.filter { m in m.controllers.contains { Self.normalizeHex($0.vid) == v } }
    }

    /// 官方 6.x 灯珠名 / 灯组名 / 动画名 → 条目 id 的可检索文本（首次使用时构建一次）
    private var officialHayCache: [String: String]?

    private func officialHayMap() -> [String: String] {
        if let c = officialHayCache { return c }
        var out: [String: String] = [:]
        for m in models {
            let vp = m.controllers.first.flatMap { c -> (UInt32, UInt32)? in
                guard let v = UInt32(c.vid, radix: 16), let p = UInt32(c.pid, radix: 16) else { return nil }
                return (v, p)
            }
            guard let d = AWCC6Zones.shared.device(forChassis: m.chassisCode,
                                                  variants: m.chassisVariants,
                                                  vid: vp?.0, pid: vp?.1) else { continue }
            var parts: [String] = [d.name, d.model]
            parts.append(contentsOf: d.leds.map(\.name))
            parts.append(contentsOf: d.groups.map(\.name))
            parts.append(contentsOf: d.animations.map(\.name))
            out[m.id] = parts.joined(separator: " ").lowercased()
        }
        officialHayCache = out
        return out
    }

    func search(_ keyword: String) -> [ModelEntry] {
        let k = keyword.trimmingCharacters(in: .whitespaces)
        guard !k.isEmpty else { return models }
        let lower = k.lowercased()
        let official = officialHayMap()
        return models.filter { m in
            if m.name.lowercased().contains(lower)
                || m.controllersText.lowercased().contains(lower)
                || m.protocolText.lowercased().contains(lower) { return true }
            // 官方 6.x 口径：灯珠名 / 灯组名 / 动画名 也能定位到条目
            return official[m.id]?.contains(lower) ?? false
        }
    }

    static func normalizeHex(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces).uppercased()
        if t.hasPrefix("0X") { t = String(t.dropFirst(2)) }
        t = t.replacingOccurrences(of: ":", with: "")
        return t
    }

    /// 一句话说明本机 VID:PID 在 v3 表里的位置（没有就直说没有）
    func coverageNote(vid: UInt32, pid: UInt32) -> String {
        Self.coverageNote(in: models, vid: vid, pid: pid)
    }

    static func coverageNote(in models: [ModelEntry], vid: UInt32, pid: UInt32) -> String {
        let v = String(format: "%04X", vid)
        let p = String(format: "%04X", pid)
        let exact = models.filter { m in
            m.controllers.contains { normalizeHex($0.vid) == v && normalizeHex($0.pid) == p }
        }
        if !exact.isEmpty {
            return "v3 表里有 \(exact.count) 款机型用这个控制器：\(exact.map { $0.name }.joined(separator: "、"))"
        }
        let sameVid = models.filter { m in m.controllers.contains { normalizeHex($0.vid) == v } }
        if sameVid.isEmpty {
            return String(format: "v3 表里没有 %04X:%04X 这个控制器", vid, pid)
        }
        return String(format: "v3 表里没有 %04X:%04X；同 VID %04X 的机型有 %d 款（PID 不同，不能直接套用）",
                      vid, pid, vid, sameVid.count)
    }
}
