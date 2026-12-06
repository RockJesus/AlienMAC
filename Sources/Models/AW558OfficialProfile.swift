//
//  AW558OfficialProfile.swift
//  AlienMAC
//
//  AW558 官方能力表：取自 AWCC 5.10.2.0 界面 + Guldan 驱动反编译 + ModelResources 元数据。
//  只有 1 个灯区（Mouse Top / LED 1），8 种官方特效，亮度 0–100 步进 10，节奏 慢/中/快。
//  帧形状对齐 65 字节请求帧 [00][LEN][5A][CMD][SUB]…[A5]，本机写出时 report id 由 IOHID 单独传，
//  所以这里从 LEN 开始组 64 字节载荷（与已硬件验证的单色路径同一形状）。
//

import Foundation

enum AW558Profile {
    /// 官方 8 特效（ID 是 AWCC 元数据里的 EffectID）
    enum Effect: Int, CaseIterable, Identifiable {
        case morph = 1
        case pulse = 2
        case color = 4
        case breathing = 7
        case spectrum = 8
        case fireworks = 14
        case defaultBlue = 19
        case rotary = 27

        var id: Int { rawValue }

        var title: String {
            switch self {
            case .morph:       return "渐变 Morph"
            case .pulse:       return "脉冲 Pulse"
            case .color:       return "常亮 Color"
            case .breathing:   return "呼吸 Breathing"
            case .spectrum:    return "光谱 Spectrum"
            case .fireworks:   return "烟花 Fireworks"
            case .defaultBlue: return "官方蓝 Static"
            case .rotary:      return "旋转 Rotary"
            }
        }

        /// 官方要求几种颜色（0 = 设备自走，不下发颜色）
        var colorCount: Int {
            switch self {
            case .morph: return 2
            case .spectrum, .rotary, .defaultBlue: return 0
            default: return 1
            }
        }

        /// 界面是否给节奏控件
        var usesTempo: Bool { self != .color && self != .defaultBlue }

        /// 出厂默认配色（官方元数据）
        var defaultColors: [(Int, Int, Int)] {
            switch self {
            case .morph:     return [(240, 0, 240), (0, 0, 255)]
            case .fireworks: return [(0, 255, 255)]
            default:         return [(0, 240, 240)]
            }
        }

        /// 是否用固定 7 色彩虹（Spectrum / Rotary 都走 03/03 七彩帧）
        var usesRainbowPalette: Bool {
            self == .spectrum || self == .rotary
        }

        /// BacklitMode / BacklitColor 枚举值
        var mode: Int {
            switch self {
            case .morph:       return 3
            case .pulse:       return 1
            case .breathing:   return 2
            case .spectrum:    return 4
            case .fireworks:   return 6
            // AWCC 元数据：预设 27「Rotary」实际下发 wire mode 8 = RotaryRainbow
            case .rotary:      return 8
            case .defaultBlue, .color: return 9
            }
        }

        var backlitColor: Int {   // 0 Off / 1 Single / 2 TwoColor / 3 Rainbow
            switch self {
            case .morph: return 2
            case .spectrum, .rotary: return 3
            default: return 1
            }
        }
    }

    /// 官方 Spectrum / Rotary 固定七彩（元数据 0xFFFF0000 … 0xFF800080）
    static let rainbowPalette: [(Int, Int, Int)] = [
        (255, 0, 0), (255, 165, 0), (255, 255, 0), (0, 128, 0),
        (0, 192, 255), (0, 0, 255), (128, 0, 128)
    ]

    /// 官方 12 预设色（界面「预设颜色 ×12」）
    static let presetColors: [(String, Int, Int, Int)] = [
        ("#0000F0", 0x00, 0x00, 0xF0), ("#1E3CF0", 0x1E, 0x3C, 0xF0),
        ("#28A0F0", 0x28, 0xA0, 0xF0), ("#000000", 0x00, 0x00, 0x00),
        ("#14DC12", 0x14, 0xDC, 0x12), ("#78F000", 0x78, 0xF0, 0x00),
        ("#C8F400", 0xC8, 0xF4, 0x00), ("#F08000", 0xF0, 0x80, 0x00),
        ("#F00000", 0xF0, 0x00, 0x00), ("#B40078", 0xB4, 0x00, 0x78),
        ("#B400B4", 0xB4, 0x00, 0xB4), ("#3200F0", 0x32, 0x00, 0xF0)
    ]

    /// AW558 只有 3 档 DPI（官方元数据 DPI_1…DPI_3，默认 800/1600/3200）。
    /// 协议里仍有 5 个槽位，DPI4/DPI5 是 Blackhand（AW958/959）的 12000 档，本机不下发不显示。
    static let dpiSlotCount = 3

    static let dpiStages = [800, 1600, 3200]

    /// Blackhand 才用到的高档位，AI 面板只用于给 AW558 标注「不适用」
    static let otherDeviceDPIStages = [9000, 12000]

    /// Guldan 的 DPI 码表：200…5000 每 100 一档，映射到 1 字节码；
    /// 官方默认里的 9000/12000 超出这张表，按表末码 115 下发（UI 会给出提示）
    private static let dpiCodes: [Int] = [
        4, 6, 8, 11, 13, 15, 18, 20, 22, 25,
        27, 29, 32, 34, 36, 39, 41, 43, 46, 48,
        50, 52, 55, 57, 59, 62, 64, 66, 69, 71,
        73, 76, 78, 80, 83, 85, 87, 90, 92, 94,
        97, 99, 101, 104, 106, 108, 111, 113, 115
    ]

    static let dpiMaxSupported = 200 + (dpiCodes.count - 1) * 100   // 5000

    static func dpiCode(_ value: Int) -> UInt8 {
        let step = (value / 100) - 2          // 200 → 0
        guard step >= 0 else { return 4 }     // 低于 200 落到 200
        guard step < dpiCodes.count else { return UInt8(dpiCodes.last ?? 115) }
        return UInt8(dpiCodes[step])
    }

    /// 这个值是否会超出官方码表（UI 用来说明「按 5000 下发」）
    static func dpiExceedsTable(_ value: Int) -> Bool { value > dpiMaxSupported }

    /// "#RRGGBB" / "RRGGBB" → 三元组
    static func rgb(_ hex: String) -> (Int, Int, Int) {
        let cleaned = hex.uppercased().filter { $0.isHexDigit }
        guard cleaned.count >= 6,
              let value = Int(cleaned.suffix(6), radix: 16) else { return (0, 240, 240) }
        return ((value >> 16) & 0xFF, (value >> 8) & 0xFF, value & 0xFF)
    }

    /// 节奏：官方 BacklitTempo 0=High(快) / 1=Medium / 2=Low(慢)
    static func tempoIndex(_ slowToFast: Int) -> Int {
        switch slowToFast {
        case 0: return 2
        case 1: return 1
        default: return 0
        }
    }

    static let tempoTitles = ["慢", "中", "快"]

    /// 三档对应的代表毫秒。外设协议（BacklitTempo）只有三档，HA 那边
    /// number.*_节奏毫秒 下发连续值时按这套口径就近吸附，上报也用它对齐量纲。
    static let tempoMs = [4000, 2500, 1200]

    /// 毫秒 → 人话档位（0 慢 / 1 中 / 2 快）。
    /// 阈值与 HA 集成 side 的 tempo_title 完全一致：≥3500 慢、≤1500 快、其余中，
    /// 两边不一致时会出现「HA 显示中、App 滑块显示慢」的错位。
    static func tempoStep(ms: Double) -> Int {
        if ms >= 3500 { return 0 }
        if ms <= 1500 { return 2 }
        return 1
    }

    /// 一次特效切换要发的全部帧（先颜色、后模式，和 AWCC 的顺序一致）
    static func frames(effect: Effect,
                       colors: [(Int, Int, Int)],
                       tempo: Int,
                       brightness: Int) -> [(String, [UInt8])] {
        var out: [(String, [UInt8])] = []
        switch effect {
        case .morph:
            let a = colors.first ?? (240, 0, 240)
            let b = colors.count > 1 ? colors[1] : (0, 0, 255)
            out.append(("双色", FXMouseCodec.dualColor(a, b, brightness: brightness)))
        case .spectrum, .rotary:
            // 官方元数据固定 7 色（ARGB）：红 / 橙 / 黄 / 绿 / 青 / 蓝 / 紫
            out.append(("七彩", FXMouseCodec.sevenColor(rainbowPalette, brightness: brightness)))
        case .defaultBlue:
            out.append(("官方蓝", FXMouseCodec.singleColor(r: 0, g: 240, b: 240, brightness: brightness)))
        default:
            let c = colors.first ?? (0, 240, 240)
            out.append(("单色", FXMouseCodec.singleColor(r: c.0, g: c.1, b: c.2, brightness: brightness)))
        }
        out.append(("模式 \(effect.title) · \(effect.mode)",
                    FXMouseCodec.mode(mode: effect.mode, type: 0, color: effect.backlitColor,
                                      tempo: tempo, duration: 0, option: 1)))
        return out
    }
}
