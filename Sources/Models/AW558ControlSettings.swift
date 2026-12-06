//
//  AW558ControlSettings.swift
//  AlienMAC
//
//  AW558 全功能控制台的设置模型：灯效 / 亮度 / DPI 三档 / 回报率 / 睡眠 /
//  开机灯效 / 宏功能码。按 VID:PID 各存一份，插拔、重启后仍回到用户上次的配置。
//

import Foundation

/// 宏功能码（对应官方 13 个可分配按键的 switch code）
enum AW558MacroSwitch: Int, CaseIterable {
    case normal = 0
    case vendor = 1
    case sniper = 2

    var title: String {
        switch self {
        case .normal: return "默认"
        case .vendor: return "厂商模式"
        case .sniper: return "狙击键"
        }
    }

    var note: String {
        switch self {
        case .normal: return "按官方默认行为走，可再下发自定义宏序列"
        case .vendor: return "交给厂商模式处理（宏库 / 配置文件）"
        case .sniper: return "临时降 DPI，松开恢复（官方「狙击」）"
        }
    }
}

/// 官方 13 个可分配按键（buttonId 0…12）
enum AW558Button: Int, CaseIterable, Identifiable {
    case left = 0
    case right = 1
    case middle = 2
    case forward = 3
    case backward = 4
    case game1 = 5
    case game2 = 6
    case game3 = 7
    case game4 = 8
    case game9 = 9
    case game10 = 10
    case leftTilt = 11
    case rightTilt = 12

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .left: return "左键"
        case .right: return "右键"
        case .middle: return "中键"
        case .forward: return "前进键"
        case .backward: return "后退键"
        case .game1: return "Game1"
        case .game2: return "Game2"
        case .game3: return "Game3"
        case .game4: return "Game4"
        case .game9: return "Game9"
        case .game10: return "Game10"
        case .leftTilt: return "左倾"
        case .rightTilt: return "右倾"
        }
    }

    /// 侧键（官方宏模式键 M1/M2）
    static let modeButtons: [AW558Button] = [.forward, .backward]
}

/// 宏序列里的一步（对齐官方 MacroKeyDataType）
struct AW558MacroStep: Codable, Equatable {
    enum Kind: Int, Codable, Equatable {
        case end = 0
        case normalMake = 1
        case hotkeyMake = 2
        case mouseMake = 3
        case delay = 15
        case normalBreak = 129
        case hotkeyBreak = 130
        case mouseBreak = 131
    }

    var kind: Kind
    var data0: UInt8
    var data1: UInt8 = 0

    static func delay(milliseconds: Int) -> AW558MacroStep {
        let units = min(max(Int((Double(milliseconds) / 50.0).rounded()), 1), 65535)
        return AW558MacroStep(kind: .delay,
                              data0: UInt8(units & 0xFF),
                              data1: UInt8((units >> 8) & 0xFF))
    }

    static func key(_ hid: UInt8) -> [AW558MacroStep] {
        [AW558MacroStep(kind: .normalMake, data0: hid),
         AW558MacroStep(kind: .normalBreak, data0: hid)]
    }

    var text: String {
        switch kind {
        case .end: return "结束"
        case .normalMake: return "按键 0x\(String(format: "%02X", data0)) 按下"
        case .normalBreak: return "按键 0x\(String(format: "%02X", data0)) 抬起"
        case .hotkeyMake: return String(format: "组合键 0x%04X 按下", UInt16(data0) << 8 | UInt16(data1))
        case .hotkeyBreak: return String(format: "组合键 0x%04X 抬起", UInt16(data0) << 8 | UInt16(data1))
        case .mouseMake: return "鼠标键 \(data0) 按下"
        case .mouseBreak: return "鼠标键 \(data0) 抬起"
        case .delay: return "延迟 \((Int(data1) << 8 | Int(data0)) * 50) ms"
        }
    }
}

/// 每只 AW558 一份的设置
struct AW558ControlSettings: Codable, Equatable {
    var effectRaw: Int = AW558Profile.Effect.color.rawValue
    var color1: String = "00F0F0"
    var color2: String = "F000F0"
    var brightness: Int = 100
    var tempo: Int = 1                     // 0 慢 / 1 中 / 2 快（由 tempoMs 折出来的展示值）
    /// 节奏毫秒（100–20000）。外设协议只有三档，但 HA 的 number 实体、以及
    /// 「日落逐渐变慢」这类自动化给的都是连续毫秒，所以真值存这里，
    /// 下发硬件时才就近折成档位。Optional 是为了让旧存档能正常解码。
    var tempoMs: Int? = nil

    // AW558 只有 3 档可用（官方元数据 DPI_1…3）；4/5 号槽位留给 Blackhand，默认关闭
    var dpiValues: [Int] = [800, 1600, 3200, 3200, 3200]
    var dpiYValues: [Int] = [800, 1600, 3200, 3200, 3200]
    var dpiEnabled: [Bool] = [true, true, true, false, false]
    var separateXY: Bool = false

    var reportRateIndex: Int = 0            // 0…7 → 1…8 ms
    var sleepTimerIndex: Int = 0            // 0 关 / 1 10 / … / 6 90 分
    var sleepBreathing: Bool = true         // true 呼吸 / false 熄灭
    var welcomeMode: Int = 0                // 0 光谱 / 1 关闭 / 2 保持固件默认

    var macroSwitch: [Int] = Array(repeating: 0, count: 13)
    var macroSequences: [Int: [AW558MacroStep]] = [:]

    /// 修正越界值（旧版本偏好 / 手改 JSON 都可能带进脏值）
    func sanitized() -> AW558ControlSettings {
        var s = self
        let effects = AW558Profile.Effect.allCases.map { $0.rawValue }
        if !effects.contains(s.effectRaw) { s.effectRaw = AW558Profile.Effect.color.rawValue }
        s.color1 = AW558ControlSettings.normalizedHex(s.color1, fallback: "00F0F0")
        s.color2 = AW558ControlSettings.normalizedHex(s.color2, fallback: "F000F0")
        s.brightness = min(max(s.brightness / 10 * 10, 0), 100)
        // 节奏以毫秒为唯一真值，档位由它折出来：这样「滑块拖到 3000」
        // 和「HA 写 3000」落的是同一个数，而 UI 上的三档只是快捷方式。
        // 旧存档没有 tempoMs，用它的档位代表值补齐，行为与升级前一致。
        let ms = s.tempoMs ?? AW558Profile.tempoMs[min(max(s.tempo, 0), 2)]
        s.tempoMs = min(max(ms, 100), 20000)
        s.tempo = AW558Profile.tempoStep(ms: Double(s.tempoMs ?? 2500))

        s.dpiValues = AW558ControlSettings.normalizedDPI(s.dpiValues)
        s.dpiYValues = AW558ControlSettings.normalizedDPI(s.dpiYValues)
        var enabled = s.dpiEnabled
        if enabled.count != 5 {
            enabled = Array(repeating: true, count: 5)
        }
        enabled[0] = true                    // 官方 DPI1 固定启用
        // 超出本机型档位数的槽位一律关掉：AW558 只有 3 档，写 4/5 只会在循环里跳过
        if AW558Profile.dpiSlotCount < enabled.count {
            for i in AW558Profile.dpiSlotCount..<enabled.count { enabled[i] = false }
        }
        s.dpiEnabled = enabled
        s.reportRateIndex = min(max(s.reportRateIndex, 0), 7)
        s.sleepTimerIndex = min(max(s.sleepTimerIndex, 0), 6)
        s.welcomeMode = min(max(s.welcomeMode, 0), 2)
        if s.macroSwitch.count != 13 {
            var fixed = Array(repeating: 0, count: 13)
            for (i, v) in s.macroSwitch.prefix(13).enumerated() { fixed[i] = min(max(v, 0), 2) }
            s.macroSwitch = fixed
        }
        return s
    }

    static func normalizedHex(_ raw: String, fallback: String) -> String {
        let cleaned = raw.uppercased().filter { $0.isHexDigit }
        let padded = cleaned.count >= 6 ? String(cleaned.suffix(6)) : fallback
        return padded
    }

    static func normalizedDPI(_ values: [Int]) -> [Int] {
        var out = values
        while out.count < 5 { out.append(out.last ?? 800) }
        out = out.prefix(5).map { min(max($0, 200), 12000) }
        return out
    }

    /// 解析宏脚本：每行一条，支持 `KEY 04`（按下并抬起）、`DELAY 100`（ms）、`MOUSE 01`
    /// `#` 开头为注释；HID 用法与官方 MacroKeyDataType 一致
    static func parseMacro(_ text: String) -> [AW558MacroStep] {
        var steps: [AW558MacroStep] = []
        for raw in text.split(separator: "\n") {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
            guard let op = parts.first?.uppercased() else { continue }
            let arg = parts.count > 1 ? parts[1] : ""
            switch op {
            case "KEY":
                if let v = UInt8(arg.replacingOccurrences(of: "0x", with: ""), radix: 16) {
                    steps += AW558MacroStep.key(v)
                }
            case "MOUSE":
                if let v = UInt8(arg) {
                    steps.append(AW558MacroStep(kind: .mouseMake, data0: v))
                    steps.append(AW558MacroStep(kind: .mouseBreak, data0: v))
                }
            case "DELAY":
                if let ms = Int(arg) { steps.append(.delay(milliseconds: ms)) }
            default:
                continue
            }
        }
        return steps
    }

    var macroScript: String {
        let steps = macroSequences[AW558Button.forward.rawValue] ?? []
        if steps.isEmpty { return "KEY 04\nDELAY 120\nKEY 05" }
        return steps.filter { $0.kind != .end }.map { step -> String in
            switch step.kind {
            case .delay:
                let units = (Int(step.data1) << 8) | Int(step.data0)
                return "DELAY \(units * 50)"
            case .normalMake: return "KEY \(String(format: "%02X", step.data0))"
            case .mouseMake: return "MOUSE \(step.data0)"
            default: return "# \(step.text)"
            }
        }.joined(separator: "\n")
    }

    var effect: AW558Profile.Effect {
        AW558Profile.Effect(rawValue: effectRaw) ?? .color
    }

    /// 对外一律用这个：老存档的 nil 在这里兜底成档位代表值
    var tempoMsResolved: Int {
        tempoMs ?? AW558Profile.tempoMs[min(max(tempo, 0), 2)]
    }

    /// 生效的 DPI 档数（AW558 = 3；Blackhand 系为 5）
    var dpiSlotCount: Int { min(AW558Profile.dpiSlotCount, dpiValues.count) }
}

/// 按设备存的偏好（UserDefaults + JSON）
enum AW558SettingsStore {
    static func storageKey(vid: Int, pid: Int) -> String {
        String(format: "aw558.console.%04X:%04X", vid, pid)
    }

    static func load(vid: Int, pid: Int) -> AW558ControlSettings {
        guard let data = UserDefaults.standard.data(forKey: storageKey(vid: vid, pid: pid)),
              let decoded = try? JSONDecoder().decode(AW558ControlSettings.self, from: data)
        else { return AW558ControlSettings() }
        return decoded.sanitized()
    }

    static func save(_ settings: AW558ControlSettings, vid: Int, pid: Int) {
        guard let data = try? JSONEncoder().encode(settings.sanitized()) else { return }
        UserDefaults.standard.set(data, forKey: storageKey(vid: vid, pid: pid))
    }

    static func clear(vid: Int, pid: Int) {
        UserDefaults.standard.removeObject(forKey: storageKey(vid: vid, pid: pid))
    }
}
