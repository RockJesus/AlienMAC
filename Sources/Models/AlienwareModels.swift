//
//  AlienwareModels.swift
//  AlienMAC
//
//  Alienware 机型 / 协议目录与识别
//  协议划分参考 AlienFX 协议族（APIv1 ~ APIv4），本 App 直接驱动的是 APIv3（12 字节 HID Report）
//

import Foundation

/// AlienFX 协议世代
enum AlienFXProtocol: String, Codable, CaseIterable {
    case apiV0 = "APIv0"
    case apiV1 = "APIv1"
    case apiV2 = "APIv2"
    case apiV3 = "APIv3"
    case apiV4 = "APIv4"
    case apiV5 = "APIv5"
    case apiV8 = "APIv8"
    case unknown = "未知"

    /// 已接入下发通道的协议：v3（12 字节 SET_REPORT）、v4（33 字节无 Report ID）、v8（65 字节 Feature + Report）
    var supportsControl: Bool {
        switch self {
        case .apiV3, .apiV4, .apiV8: return true
        default: return false
        }
    }

    var summary: String {
        switch self {
        case .apiV0: return "ACPI 4 字节，Aurora R7 等早期台式"
        case .apiV1: return "HID 8 字节，极早期笔记本"
        case .apiV2: return "HID 9 字节 / 4-bit 色深，M11x / 13 R2 / 17 R3"
        case .apiV3: return "HID 12 字节 / 8-bit 色深，17 R4 / 17 R5 等"
        case .apiV4: return "AW-ELC 34 字节，m/x 系列、新的 Aurora 与 G 系列"
        case .apiV5: return "HID Feature 64 字节，逐键 RGB 键盘机型"
        case .apiV8: return "USB Interrupt 65 字节，AW768 / AW410K 外设"
        case .unknown: return "未能判断"
        }
    }
}

/// APIv4 机身灯的 LightID 条目（来自 AlienFX 上游机型映射）
struct AlienFXLightID: Identifiable, Equatable, Hashable {
    let id: UInt8
    let name: String
}

enum FXv4ChassisLights {
    /// Area-51m R2 机身五盏灯：v4 报文从第 6 字节起按 LightID 逐个列出
    static let area51mr2: [AlienFXLightID] = [
        AlienFXLightID(id: 0, name: "外星人头"),
        AlienFXLightID(id: 1, name: "触控板"),
        AlienFXLightID(id: 2, name: "电源键"),
        AlienFXLightID(id: 3, name: "上环"),
        AlienFXLightID(id: 4, name: "下环")
    ]
}

/// 一台机器上的单个 AlienFX 控制器。部分机型（如 Area-51m R2）键盘与机身分属两个 HID 设备、两套协议。
struct AlienFXControllerSpec: Identifiable, Equatable, Hashable {
    enum Role: String, Codable {
        case keyboard = "键盘"
        case chassis = "机身"
        case lightBar = "灯带"
        case peripheral = "外设"
    }

    let role: Role
    let vendorID: UInt16
    let productID: UInt16
    /// HID 报文长度（v4 = 34 字节输出报文，v5 = 64 字节 Feature）
    let byteLength: Int
    let `protocol`: AlienFXProtocol
    /// 本 App 当前是否能真正下发
    let supported: Bool
    let note: String

    var id: String { "\(role.rawValue)-\(String(format: "%04X:%04X", vendorID, productID))" }

    /// 例如「机身 187C:0550 · APIv4 · 34 字节」
    var summary: String {
        String(format: "%@ %04X:%04X · %@ · %d 字节", role.rawValue, vendorID, productID,
               `protocol`.rawValue, byteLength)
    }
}

/// 机型条目
struct AlienwareModel: Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let shortName: String
    let category: String        // 笔记本 / 台式 / 外设
    let generation: String
    let `protocol`: AlienFXProtocol
    let zones: Int?             // 已知灯区数
    let zonesVerified: Bool     // 是否本机实测
    /// 设备产品字符串（USB product string）里可能出现的关键词，用于自动匹配
    let productTokens: [String]
    /// 该机型的控制器拓扑（可空；填了就能看出哪个控制器已接入、哪个只是识别）
    var controllers: [AlienFXControllerSpec] = []

    var zoneDescription: String {
        guard let zones else { return "未知（以设备回报为准）" }
        return "\(zones) 个" + (zonesVerified ? "（实测）" : "")
    }

    /// 控制器拓扑一行摘要，没有填就返回空字符串
    var controllerSummary: String {
        guard !controllers.isEmpty else { return "" }
        return controllers.map { $0.summary + ($0.supported ? "（已接入）" : "（仅识别）") }
            .joined(separator: "；")
    }

    /// 顶栏副标题用的「品牌 + 型号」。
    /// 未识别机型时占位条目的 shortName 本身就是 "Alienware"，直接拼会显示成
    /// "Alienware Alienware"，所以这里先按前缀去重，保证品牌只出现一次。
    var brandTitle: String {
        let trimmed = shortName.trimmingCharacters(in: .whitespaces)
        let lowered = trimmed.lowercased()
        if trimmed.isEmpty || lowered == "alienware" { return "Alienware" }
        if lowered.hasPrefix("alienware") { return trimmed }
        return "Alienware \(trimmed)"
    }
}

enum AlienwareCatalog {
    /// 已知机型。协议字段来自 AlienFX 协议族公开资料与实测，灯区数仅在实测过的机型填写。
    static let models: [AlienwareModel] = [
        AlienwareModel(id: "17r4", name: "Alienware 17 R4", shortName: "17 R4",
                       category: "笔记本", generation: "2016 · AW1517",
                       protocol: .apiV3, zones: 13, zonesVerified: true,
                       productTokens: ["aw1517", "17 r4"]),
        AlienwareModel(id: "17r5", name: "Alienware 17 R5", shortName: "17 R5",
                       category: "笔记本", generation: "2018",
                       protocol: .apiV3, zones: nil, zonesVerified: false,
                       productTokens: ["aw1518", "17 r5"]),
        AlienwareModel(id: "15r3", name: "Alienware 15 R3", shortName: "15 R3",
                       category: "笔记本", generation: "2016",
                       protocol: .apiV3, zones: nil, zonesVerified: false,
                       productTokens: ["aw1515", "15 r3"]),
        AlienwareModel(id: "15r4", name: "Alienware 15 R4", shortName: "15 R4",
                       category: "笔记本", generation: "2018",
                       protocol: .apiV3, zones: nil, zonesVerified: false,
                       productTokens: ["aw1519", "15 r4"]),
        AlienwareModel(id: "13r2", name: "Alienware 13 R2", shortName: "13 R2",
                       category: "笔记本", generation: "2015",
                       protocol: .apiV2, zones: nil, zonesVerified: false,
                       productTokens: ["aw1315", "13 r2"]),
        AlienwareModel(id: "15r2", name: "Alienware 15 R2", shortName: "15 R2",
                       category: "笔记本", generation: "2015",
                       protocol: .apiV2, zones: nil, zonesVerified: false,
                       productTokens: ["aw1513", "15 r2"]),
        AlienwareModel(id: "m14x", name: "Alienware M14x", shortName: "M14x",
                       category: "笔记本", generation: "2011",
                       protocol: .apiV1, zones: nil, zonesVerified: false,
                       productTokens: ["m14x"]),
        AlienwareModel(id: "m15r1", name: "Alienware m15 R1 / R2 / R3 / R6", shortName: "m15",
                       category: "笔记本", generation: "2018-2021 · 4 区键盘",
                       protocol: .apiV4, zones: nil, zonesVerified: false,
                       productTokens: ["m15"]),
        AlienwareModel(id: "m15r4", name: "Alienware m15 R4 / R5", shortName: "m15 R4",
                       category: "笔记本", generation: "2021",
                       protocol: .apiV4, zones: nil, zonesVerified: false,
                       productTokens: ["m15 r4"]),
        AlienwareModel(id: "m17r1", name: "Alienware m17 R1", shortName: "m17",
                       category: "笔记本", generation: "2019 · 4 区键盘",
                       protocol: .apiV4, zones: nil, zonesVerified: false,
                       productTokens: ["m17"]),
        AlienwareModel(id: "m17r3", name: "Alienware m17 R3", shortName: "m17 R3",
                       category: "笔记本", generation: "2020",
                       protocol: .apiV4, zones: nil, zonesVerified: false,
                       productTokens: ["m17 r3"]),
        AlienwareModel(id: "x15r2", name: "Alienware x15 R2", shortName: "x15 R2",
                       category: "笔记本", generation: "2022",
                       protocol: .apiV4, zones: nil, zonesVerified: false,
                       productTokens: ["x15"]),
        AlienwareModel(id: "x17r2", name: "Alienware x17 R2", shortName: "x17 R2",
                       category: "笔记本", generation: "2022",
                       protocol: .apiV4, zones: nil, zonesVerified: false,
                       productTokens: ["x17"]),
        AlienwareModel(id: "a51mr2", name: "Alienware Area-51m R2", shortName: "A51m R2",
                       category: "笔记本", generation: "2020 · 仅机身 v4",
                       protocol: .apiV4, zones: 5, zonesVerified: false,
                       productTokens: ["area-51m", "area51m"],
                       controllers: [
                        AlienFXControllerSpec(role: .chassis, vendorID: 0x187C, productID: 0x0550,
                                              byteLength: 34, protocol: .apiV4, supported: true,
                                              note: "机身灯 ID 0 外星人头 / 1 触控板 / 2 电源键 / 3 上环 / 4 下环；亮度压暗 0x64 - level*0x64/0xFF"),
                        AlienFXControllerSpec(role: .keyboard, vendorID: 0x0D62, productID: 0x1A1C,
                                              byteLength: 64, protocol: .apiV5, supported: false,
                                              note: "逐键 RGB 键盘，走 64 字节 Feature 报文；本版只识别机型，不向键盘下发任何帧")
                       ]),
        AlienwareModel(id: "ac16251", name: "Alienware 16X Aurora (AC16251)", shortName: "16X Aurora",
                       category: "笔记本", generation: "2025",
                       protocol: .apiV4, zones: 4, zonesVerified: false,
                       // 只留机型专属串：AW-ELC 是所有 v4 机型共用的通用串，留在关键词里会误认机型
                       productTokens: ["ac16251"]),
        AlienwareModel(id: "aurora-r7", name: "Alienware Aurora R7", shortName: "Aurora R7",
                       category: "台式", generation: "2017",
                       protocol: .apiV0, zones: nil, zonesVerified: false,
                       productTokens: ["aurora r7"]),
        AlienwareModel(id: "aurora-r10", name: "Alienware Aurora R10 / R12 / R14", shortName: "Aurora R10+",
                       category: "台式", generation: "2020-2022",
                       protocol: .apiV4, zones: nil, zonesVerified: false,
                       productTokens: ["aurora r10", "aurora r12", "aurora r14"]),
        AlienwareModel(id: "g5", name: "Dell G5 / G7 系列", shortName: "G5 / G7",
                       category: "笔记本", generation: "2019-2021",
                       protocol: .apiV4, zones: nil, zonesVerified: false,
                       productTokens: ["g5 15", "g7"]),
        AlienwareModel(id: "aw768", name: "Alienware AW768 / AW410K 键盘", shortName: "AW768",
                       category: "外设", generation: "2018",
                       protocol: .apiV8, zones: nil, zonesVerified: false,
                       productTokens: ["aw768", "aw410k"]),
        AlienwareModel(id: "aw610m", name: "Alienware AW610M 鼠标", shortName: "AW610M",
                       category: "外设", generation: "2019",
                       protocol: .unknown, zones: nil, zonesVerified: false,
                       productTokens: ["aw610m"])
    ]

    /// 产品字符串里的通用串：一堆 v4 机型都报这个，不能当机型证据。
    /// 早期实现把 AW-ELC 当关键词挂在 16X Aurora 上，结果所有 v4 机器都被认成那一款。
    static let genericProductTokens: Set<String> = [
        "aw-elc", "aw-elc2", "aw-sys", "aw-", "alienware",
        "usb composite device", "usb input device", "hid-compliant device",
    ]

    /// 型号匹配（兼容旧调用）：只要结果，不要置信度
    static func match(productName: String, productID: UInt32) -> AlienwareModel? {
        matchDetailed(productName: productName, productID: productID, hint: nil)?.model
    }

    /// 型号匹配的判定结果。confidence 说明这个结论有多硬，
    /// 界面与设备报告都据此决定敢不敢直接显示灯区表。
    struct MatchResult {
        var model: AlienwareModel
        var confidence: MatchConfidence
        /// 与结论同分的其它候选（命中不唯一时列出，界面据此提示「可能是这几款」）
        var candidates: [AlienwareModel]
    }

    enum MatchConfidence: String, Codable {
        case exact = "高（产品名 + 控制器拓扑一致）"
        case name = "中（产品名关键词命中）"
        case topology = "弱（产品名是通用串，按 PID 控制器拓扑推断）"
        case pid = "弱（仅 PID 硬映射）"

        var isTrustworthy: Bool { self == .exact || self == .name }
    }

    /// 型号匹配：产品名关键词（通用串不计）与控制器拓扑 PID 两边打分，
    /// 两张都对上才算高置信，只有一边对上时如实标弱，绝不「第一条命中就当准」。
    /// - Parameter hint: 额外提示串（设备报告里可以塞 App 已认出的机型名，帮忙加权）
    static func matchDetailed(productName: String, productID: UInt32,
                              hint: String?) -> MatchResult? {
        let pid = UInt16(truncatingIfNeeded: productID)
        let lowered = [productName, hint ?? ""].joined(separator: " ").lowercased()

        // 控制器拓扑里 PID 精确一致的候选（0x0550 这类一对多 PID 全落在这里）
        let byTopology = models.filter { model in
            model.controllers.contains { $0.productID == pid }
        }

        // 产品名关键词候选：按命中字符总长打分，「m15 r4」比「m15」更像
        var byName: [(model: AlienwareModel, weight: Int)] = []
        for model in models {
            let weight = model.productTokens.reduce(0) { sum, token in
                guard !genericProductTokens.contains(token), lowered.contains(token) else { return sum }
                return sum + token.count
            }
            if weight > 0 { byName.append((model, weight)) }
        }
        byName.sort { $0.weight > $1.weight }

        // 1) 名称与拓扑双命中：最可信
        if let best = byName.first {
            let tied = byName.filter { $0.weight == best.weight }.map { $0.model }
            if let both = tied.first(where: { t in byTopology.contains { $0.id == t.id } }) {
                return MatchResult(model: both, confidence: .exact, candidates: [])
            }
        }
        // 2) 只有名称命中（关键词不是通用串）
        if let best = byName.first {
            let tied = byName.filter { $0.weight == best.weight }.map { $0.model }
            return MatchResult(model: best.model, confidence: .name,
                               candidates: tied.count > 1 ? tied : [])
        }
        // 3) 只有拓扑命中：产品名是 AW-ELC 之类的通用串，按内置拓扑推断
        if let only = byTopology.first {
            return MatchResult(model: only, confidence: .topology,
                               candidates: byTopology.count > 1 ? byTopology : [])
        }
        // 4) 老 v3 机只有 PID 硬映射（17 R4 的 0x0530）
        if pid == 0x0530, let r4 = models.first(where: { $0.id == "17r4" }) {
            return MatchResult(model: r4, confidence: .pid, candidates: [])
        }
        return nil
    }

    /// 未识别机型时的占位条目
    static func placeholder(productName: String) -> AlienwareModel {
        AlienwareModel(id: "unknown", name: productName.isEmpty ? "未识别 Alienware 设备" : productName,
                       shortName: productName.isEmpty ? "Alienware" : productName,
                       category: "未知", generation: "—",
                       protocol: .unknown, zones: nil, zonesVerified: false,
                       productTokens: [])
    }

    /// 机身在 AWCC PID 表里、但产品名对不上任何机型的兜底条目。
    /// 例：17 R4 之外的 0x0520 / 0x0529，至少能认出「这是机身控制器、走 12 字节族」，
    /// 而不是当成未知设备丢进外设列表。
    static func chassisFallback(productName: String, productID: UInt32,
                                protocol proto: AlienFXProtocol) -> AlienwareModel? {
        guard let module = AlienChassisPIDs.info(pid: Int(productID)),
              module.kind == .chassis else { return nil }
        let title = productName.isEmpty ? "Alienware 机身控制器" : productName
        return AlienwareModel(id: "chassis-\(String(format: "%04x", module.pid))",
                              name: "\(title)（PID \(module.pidText)）",
                              shortName: module.pidText,
                              category: "笔记本",
                              generation: "AWCC 4.x \(module.transport.rawValue)",
                              protocol: proto,
                              zones: nil,
                              zonesVerified: false,
                              productTokens: [])
    }
}
