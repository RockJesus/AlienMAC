//
//  AWCC6Zones.swift
//  AlienMAC
//  v2.21.5：把 AWCC 6.x 官方灯区表整体接进机型库 —— 140 台设备的具名灯珠、灯组、动画能力、宏键。
//  数据来自 Resources/awcc6-zones.json（scripts/awcc6-extract.py 从 dellupdater.dell.com 拉取并解密）。
//
//  与社区表的区别：ModelCatalog.json 是第三方实测（灯区名可能是英文意译、逐键多为空），
//  这里是 Dell 自家 6.x 元数据原文，灯珠 Description / Groups / MacroInfo 都是官方写法。
//  两层并存：社区表管「这款机型有哪些灯区」，官方表管「每个灯珠官方叫什么、属于哪个组、支持哪些动画」。
//

import Foundation

// MARK: - 数据模型

/// 官方单颗灯珠
struct AWCC6Zone: Codable, Hashable, Identifiable {
    let index: Int
    let name: String
    /// 官方 Location 位掩码（同一物理位置共用）
    let location: Int?
    /// 官方标记这颗灯关不掉（例如电源键灯常亮）
    let fixed: Bool?
    /// 电源状态灯
    let power: Bool?
    /// 参与宏模式
    let macro: Bool?

    var id: Int { index }

    var flagsText: String {
        var parts: [String] = []
        if fixed == true { parts.append("常亮") }
        if power == true { parts.append("电源") }
        if macro == true { parts.append("宏") }
        return parts.joined(separator: "·")
    }
}

/// 官方灯组（一个组就是一串灯珠索引）
struct AWCC6Group: Codable, Hashable, Identifiable {
    let name: String
    let leds: [Int]

    var id: String { name }
}

/// 官方动画能力
struct AWCC6Anim: Codable, Hashable, Identifiable {
    let name: String
    let animID: Int?
    let brightness: Bool?
    let tempo: Bool?
    let duration: Bool?
    let colors: Int?
    let directions: Int?
    let angle: Bool?
    let durations: [Int]?

    var id: String { "\(animID ?? -1)-\(name)" }

    private enum CodingKeys: String, CodingKey {
        case name
        case animID = "id"
        case brightness, tempo, duration, colors, directions, angle, durations
    }

    /// 官方支持的调节维度，界面一行说清
    var capabilityText: String {
        var parts: [String] = []
        if colors ?? 0 > 0 { parts.append("\(colors!) 色") }
        if brightness == true { parts.append("亮度") }
        if tempo == true { parts.append("节奏") }
        if duration == true { parts.append("时长") }
        if angle == true { parts.append("角度") }
        return parts.isEmpty ? "固定" : parts.joined(separator: "·")
    }

    /// 官方动画名 → 本机灯光效果；名字对不上就返回 nil（界面不给「套用」按钮）
    var localEffect: LightEffect? {
        let n = name.lowercased()
        if n.contains("scanner") { return .scanner }
        if n.contains("rainbow") || n.contains("wave") { return .wave }
        if n.contains("spectrum") { return .spectrum }
        if n.contains("breathing") || n.contains("breath") { return .breathing }
        if n.contains("morph") || n.contains("shift") { return .morph }
        if n.contains("pulse") { return .pulse }
        if n.contains("color") || n.contains("static") { return .color }
        return nil
    }

    /// 套用时的节奏（毫秒）：官方给了 durations 就取首值，否则按住 2000ms
    var suggestedTempo: Double {
        if let d = durations?.first, d > 0 { return Double(d) }
        return 2000
    }
}

/// 官方宏键
struct AWCC6Key: Codable, Hashable, Identifiable {
    let name: String
    let scan: Int?

    var id: String { "\(scan ?? -1)-\(name)" }
}

/// 官方全局灯效能力
struct AWCC6Caps: Codable, Hashable {
    let brightness: String?
    let customAnimations: Int?
    let directions: Int?
    let onKeyPress: Bool?

    var summary: String {
        var parts: [String] = []
        if let b = brightness { parts.append("亮度 \(b)") }
        if let c = customAnimations { parts.append("自定义 \(c) 组") }
        if directions ?? 0 > 0 { parts.append("方向 \(directions!)") }
        parts.append((onKeyPress == true) ? "按键触发" : "无按键触发")
        return parts.joined(separator: " · ")
    }
}

/// 官方一台设备的完整灯表
struct AWCC6Device: Codable, Hashable, Identifiable {
    let model: String
    let name: String
    let vid: String?
    let pid: String?
    let deviceType: Int?
    let version: String?
    let leds: [AWCC6Zone]
    let groups: [AWCC6Group]
    let animations: [AWCC6Anim]
    let keys: [AWCC6Key]
    let caps: AWCC6Caps?
    let mainLedID: Int?

    var id: String { model }

    /// 官方 DeviceType：1 笔记本 / 6 内置键盘 / 8 台式机 / 9 内存条
    var deviceTypeText: String {
        switch deviceType ?? 0 {
        case 1: return "笔记本"
        case 6: return "内置键盘"
        case 8: return "台式机"
        case 9: return "组件"
        default: return "未分类"
        }
    }

    /// 是不是「一颗灯就是一颗键」的键盘表
    var isKeyboardLayout: Bool { deviceType == 6 }

    /// "187C:0551"
    var key: String {
        let v = AWCC6Device.norm(vid)
        let p = AWCC6Device.norm(pid)
        return "\(v):\(p)"
    }

    static func norm(_ s: String?) -> String {
        guard var s = s?.uppercased() else { return "" }
        if s.hasPrefix("0X") { s.removeFirst(2) }
        while s.count < 4 { s = "0" + s }
        return s
    }

    /// 灯珠按官方分组切好；不在任何组里的归到「未分组」，保持索引升序
    var groupedLeds: [(String, [AWCC6Zone])] {
        var remaining = Set(leds.map { $0.index })
        var out: [(String, [AWCC6Zone])] = []
        let byIndex = Dictionary(uniqueKeysWithValues: leds.map { ($0.index, $0) })
        for g in groups {
            var items: [AWCC6Zone] = []
            for i in g.leds {
                if let z = byIndex[i] { items.append(z); remaining.remove(i) }
            }
            if !items.isEmpty { out.append((g.name, items)) }
        }
        if !remaining.isEmpty {
            out.append(("未分组", remaining.sorted().compactMap { byIndex[$0] }))
        }
        return out
    }

    func leds(inGroup name: String) -> [AWCC6Zone] {
        guard let g = groups.first(where: { $0.name == name }) else { return [] }
        let byIndex = Dictionary(uniqueKeysWithValues: leds.map { ($0.index, $0) })
        return g.leds.compactMap { byIndex[$0] }
    }
}

// MARK: - 卡片

struct AWCC6ZonesFile: Codable {
    let schema: String?
    let generatedAt: String?
    let source: String?
    let deviceCount: Int?
    let ledCount: Int?
    let groupCount: Int?
    let animationCount: Int?
    let macroKeyCount: Int?
    let devices: [AWCC6Device]
}

// MARK: - 载入

final class AWCC6Zones: ObservableObject {
    static let shared = AWCC6Zones()

    let devices: [AWCC6Device]
    let generatedAt: String?
    let source: String?

    private var byModel: [String: AWCC6Device] = [:]
    private var byKey: [String: AWCC6Device] = [:]

    private init() {
        var parsed: AWCC6ZonesFile?
        if let url = Bundle.main.url(forResource: "awcc6-zones", withExtension: "json"),
           let data = try? Data(contentsOf: url) {
            parsed = try? JSONDecoder().decode(AWCC6ZonesFile.self, from: data)
        }
        if parsed == nil {
            NSLog("AlienMAC 官方 6.x 灯区表未找到或解码失败（awcc6-zones.json）")
        }
        devices = parsed?.devices ?? []
        generatedAt = parsed?.generatedAt
        source = parsed?.source
        for d in devices {
            byModel[d.model.uppercased()] = d
            if !d.key.isEmpty, byKey[d.key] == nil { byKey[d.key] = d }
        }
    }

    var isAvailable: Bool { !devices.isEmpty }
    var deviceCount: Int { devices.count }
    var ledTotal: Int { devices.reduce(0) { $0 + $1.leds.count } }
    var groupTotal: Int { devices.reduce(0) { $0 + $1.groups.count } }
    var animationTotal: Int { devices.reduce(0) { $0 + $1.animations.count } }
    var macroKeyTotal: Int { devices.reduce(0) { $0 + $1.keys.count } }
    var keyboardDeviceCount: Int { devices.filter { $0.isKeyboardLayout }.count }

    /// 按官方整机码取（0x1301 / 0x0404_AdvKB）
    func device(model: String) -> AWCC6Device? {
        byModel[model.uppercased()]
    }

    /// 按 VID:PID 取
    func device(vid: UInt32, pid: UInt32) -> AWCC6Device? {
        byKey[String(format: "%04X:%04X", vid, pid)]
    }

    /// 机型库的落点：先按整机码（含 _Upsell 等变体）对，再退回 VID:PID
    func device(forChassis code: String?, variants: [String] = [], vid: UInt32? = nil, pid: UInt32? = nil) -> AWCC6Device? {
        for c in [code].compactMap({ $0 }) + variants {
            if let d = device(model: c) { return d }
        }
        if let v = vid, let p = pid, let d = device(vid: v, pid: p) { return d }
        return nil
    }

    /// 同一整机基础码下的全部官方变体（0x0404 → StdKB / AdvKB / AdvCherryMechanicalKB…）
    func variants(of code: String) -> [AWCC6Device] {
        let base = code.split(separator: "_").first.map(String.init) ?? code
        return devices.filter { $0.model.split(separator: "_").first.map(String.init) == base }
    }
}
