//
//  AWCC6Presets.swift
//  AlienMAC
//  v2.10.4：把 AWCC 6 官方预设接进界面 —— 22 种官方动画名 + 12 色官方色板。
//  数据来自 Resources/awcc6-presets.json（AWCC 6.14 服务端元数据提取）。
//

import SwiftUI

// MARK: - 官方动画

struct AWCC6Animation: Codable, Identifiable, Hashable {
    var Description: String
    var ModelCount: Int
    var IDs: [Int]

    var id: String { Description }

    /// 官方主 ID（组包下发的第一个动画编号）
    var primaryID: Int? { IDs.first }
    /// 全部官方 ID 文案
    var idList: String { IDs.map(String.init).joined(separator: "/") }

    /// 映射到本 App 能下发的效果
    var effect: LightEffect {
        let n = Description.lowercased()
        if n.contains("scanner") { return .scanner }
        if n.contains("spectrum") { return .spectrum }
        if n.contains("breathing") { return .breathing }
        if n.contains("pulse") { return .pulse }
        if n.contains("morph") || n.contains("gradient") || n.contains("aurora") { return .morph }
        if n.contains("rainbow") || n.contains("loop") { return .wave }
        return .color
    }

    /// 官方动画里能真正落到灯效的类型（其余是电源状态灯，仅作记录）
    var isRunnable: Bool {
        let n = Description.lowercased()
        return !(n.hasPrefix("ac -") || n.hasPrefix("dc -"))
    }

    var note: String {
        if !isRunnable { return "电源状态动画，六态全部接入电源联动（含 AC/DC Sleep，只驱动电源键灯区）" }
        switch effect {
        case .color: return "常亮，单色"
        case .pulse: return "脉冲，单色呼吸式闪动"
        case .morph: return "两色渐变"
        case .breathing: return "单色呼吸"
        case .spectrum: return "彩虹逐区循环"
        case .wave: return "亮带沿灯区推进"
        case .scanner: return "单格扫描"
        }
    }
}

// MARK: - 官方色板

struct AWCC6PresetsFile: Codable {
    var schema: String?
    var generated: String?
    var source: String?
    var animations: [AWCC6Animation]
    var palette: [String]
}

// MARK: - 载入

final class AWCC6Presets: ObservableObject {
    static let shared = AWCC6Presets()

    let animations: [AWCC6Animation]
    let palette: [String]

    private init() {
        var parsed: AWCC6PresetsFile?
        if let url = Bundle.main.url(forResource: "awcc6-presets", withExtension: "json"),
           let data = try? Data(contentsOf: url) {
            parsed = try? JSONDecoder().decode(AWCC6PresetsFile.self, from: data)
        }
        if parsed == nil {
            NSLog("AlienMAC AWCC 6 预设未找到或解码失败（awcc6-presets.json）")
        }
        animations = parsed?.animations ?? []
        palette = parsed?.palette ?? []
    }

    var runnableCount: Int { animations.filter { $0.isRunnable }.count }

    var powerAnimations: [AWCC6Animation] { animations.filter { !$0.isRunnable } }

    func animation(named name: String) -> AWCC6Animation? {
        if let exact = animations.first(where: { $0.Description == name }) { return exact }
        // 兼容 "AC-Fully Charge" 与官方 "AC - Fully Charge" 两种写法
        let key = AWCC6Presets.key(name)
        return animations.first { AWCC6Presets.key($0.Description) == key }
    }

    static func key(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: " - ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
    }
}

// MARK: - 色值工具

enum HexColor {
    static func color(_ hex: String) -> Color? {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        return Color(red: Double((v >> 16) & 0xFF) / 255,
                     green: Double((v >> 8) & 0xFF) / 255,
                     blue: Double(v & 0xFF) / 255)
    }
}
