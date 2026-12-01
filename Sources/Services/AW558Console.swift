//
//  AW558Console.swift
//  AlienMAC
//
//  AW558 全功能下发：8 灯效 / 亮度节奏 / 五档 DPI / X-Y 分离 / 回报率 /
//  睡眠计时器与睡眠灯效 / 开机灯效 / 宏功能码与宏序列 / 按键状态读取 / 恢复出厂。
//  全部帧取自 AWCC 6 Guldan 驱动反编译（Guldan_VID_04CA_PID_00A5）。
//

import Foundation

enum AW558Console {
    struct Report {
        var lines: [String]
        var ok: Bool
    }

    /// 真实 HID 出帧计数（网页 /api/state 的 awWrites/awFails 就取这里）
    static var writeCount = 0
    static var failCount = 0
    static var lastWrite: Date?

    /// 所有鼠标帧统一走这里，顺带记账
    @discardableResult
    private static func send(payload: [UInt8], vid: Int, pid: Int) -> PeripheralLightSender.Outcome {
        let outcome = PeripheralLightSender.send(payload: payload, vid: vid, pid: pid)
        writeCount += 1
        if !outcome.ok { failCount += 1 }
        lastWrite = Date()
        return outcome
    }

    /// 一次「灯效 + 亮度 + 节奏」完整下发
    static func applyLighting(_ settings: AW558ControlSettings, vid: Int, pid: Int) -> Report {
        let effect = settings.effect
        let c1 = AW558Profile.rgb(settings.color1)
        let c2 = AW558Profile.rgb(settings.color2)
        var colors: [(Int, Int, Int)] = []
        switch effect.colorCount {
        case 0: colors = []
        case 1: colors = [c1]
        default: colors = [c1, c2]
        }
        let frames = AW558Profile.frames(effect: effect,
                                        colors: colors,
                                        tempo: AW558Profile.tempoIndex(settings.tempo),
                                        brightness: settings.brightness)
        var lines: [String] = []
        var allOK = true
        for (label, frame) in frames {
            let outcome = send(payload: frame, vid: vid, pid: pid)
            allOK = allOK && outcome.ok
            lines.append("\(label) · \(outcome.message)")
        }
        if allOK {
            PeripheralMouseRestore.remember(r: c1.0, g: c1.1, b: c1.2,
                                            brightness: settings.brightness,
                                            vid: vid, pid: pid)
        }
        return Report(lines: lines, ok: allOK)
    }

    /// 关灯：一帧全 0 单色（固件是否真熄灭以肉眼为准）
    static func blackout(vid: Int, pid: Int) -> Report {
        let frame = FXMouseCodec.singleColor(r: 0, g: 0, b: 0, brightness: 0)
        let outcome = send(payload: frame, vid: vid, pid: pid)
        return Report(lines: ["关灯 · \(outcome.message)"], ok: outcome.ok)
    }

    /// 五档 DPI + 启用位（官方顺序：先写各档，再写启用）
    static func applyDPI(_ settings: AW558ControlSettings, vid: Int, pid: Int) -> Report {
        var lines: [String] = []
        var allOK = true
        for i in 0..<5 {
            let x = settings.dpiValues[i]
            let y = settings.separateXY ? settings.dpiYValues[i] : x
            let frame = FXMouseCodec.dpi(index: i,
                                        x: Int(AW558Profile.dpiCode(x)),
                                        y: Int(AW558Profile.dpiCode(y)))
            let outcome = send(payload: frame, vid: vid, pid: pid)
            allOK = allOK && outcome.ok
            var note = ""
            if AW558Profile.dpiExceedsTable(x) || AW558Profile.dpiExceedsTable(y) {
                note = "（超出官方码表 \(AW558Profile.dpiMaxSupported)，按表末码下发）"
            }
            let axis = settings.separateXY ? "X\(x)/Y\(y)" : "\(x)"
            lines.append("DPI\(i + 1) \(axis) 码 \(AW558Profile.dpiCode(x))/\(AW558Profile.dpiCode(y))\(note) · \(outcome.message)")
        }
        let enable = FXMouseCodec.dpiEnable(settings.dpiEnabled)
        let enableOutcome = send(payload: enable, vid: vid, pid: pid)
        allOK = allOK && enableOutcome.ok
        lines.append("DPI 启用 \(settings.dpiEnabled.map { $0 ? "1" : "0" }.joined(separator: "/")) · \(enableOutcome.message)")
        return Report(lines: lines, ok: allOK)
    }

    /// 回报率 / 睡眠 / 开机灯效
    static func applyPerformance(_ settings: AW558ControlSettings, vid: Int, pid: Int) -> Report {
        var lines: [String] = []
        var allOK = true

        let rate = FXMouseCodec.reportRate(index: settings.reportRateIndex)
        let rateOutcome = send(payload: rate, vid: vid, pid: pid)
        allOK = allOK && rateOutcome.ok
        lines.append("回报率 \(settings.reportRateIndex + 1) ms · \(rateOutcome.message)")

        let sleep = FXMouseCodec.sleepTimer(index: settings.sleepTimerIndex,
                                           breathing: settings.sleepBreathing)
        let sleepOutcome = send(payload: sleep, vid: vid, pid: pid)
        allOK = allOK && sleepOutcome.ok
        let timerText = settings.sleepTimerIndex == 0
            ? "关"
            : ["", "10", "15", "30", "45", "60", "90"][settings.sleepTimerIndex] + " 分"
        lines.append("睡眠 \(timerText) · \(settings.sleepBreathing ? "呼吸" : "熄灭") · \(sleepOutcome.message)")

        let welcome = FXMouseCodec.bootLight(option: settings.welcomeMode)
        let welcomeOutcome = send(payload: welcome, vid: vid, pid: pid)
        allOK = allOK && welcomeOutcome.ok
        lines.append("开机灯效 \(settings.welcomeMode == 0 ? "光谱" : "关闭") · \(welcomeOutcome.message)")
        return Report(lines: lines, ok: allOK)
    }

    /// 13 个按键的功能码（默认 / 厂商 / 狙击）
    static func applyMacroSwitchCodes(_ settings: AW558ControlSettings, vid: Int, pid: Int) -> Report {
        let frame = FXMouseCodec.macroSwitchCodes(settings.macroSwitch)
        let outcome = send(payload: frame, vid: vid, pid: pid)
        let sniper = AW558Button.allCases.filter { settings.macroSwitch[$0.rawValue] == 2 }.map(\.title)
        var line = "功能码下发 · \(outcome.message)"
        if !sniper.isEmpty { line += " · 狙击键：\(sniper.joined(separator: "、"))" }
        return Report(lines: [line], ok: outcome.ok)
    }

    /// 宏序列：先发头帧说明字节数，再按 57 字节一段发数据帧，最后把模式键落地
    static func applyMacroSequence(buttonId: Int, steps: [AW558MacroStep],
                                   vid: Int, pid: Int) -> Report {
        guard !steps.isEmpty else {
            return Report(lines: ["宏序列为空，未下发"], ok: false)
        }
        var sequence = steps
        if sequence.last?.kind != .end {
            sequence.append(AW558MacroStep(kind: .end, data0: 0, data1: 0))
        }
        let bytes = sequence.flatMap { [UInt8($0.kind.rawValue), $0.data0, $0.data1] }
        var lines: [String] = []
        var allOK = true

        let header = FXMouseCodec.macroKeySetHeader(buttonId: buttonId, byteCount: bytes.count)
        let headerOutcome = send(payload: header, vid: vid, pid: pid)
        allOK = allOK && headerOutcome.ok
        lines.append("宏头 键\(buttonId) \(bytes.count)B · \(headerOutcome.message)")

        var offset = 0
        var seq = 0
        while offset < bytes.count {
            let chunk = Array(bytes[offset..<min(offset + 57, bytes.count)])
            let frame = FXMouseCodec.macroKeySetChunk(seq: seq, bytes: chunk)
            let outcome = send(payload: frame, vid: vid, pid: pid)
            allOK = allOK && outcome.ok
            lines.append("宏数据 #\(seq) \(chunk.count)B · \(outcome.message)")
            offset += chunk.count
            seq += 1
        }

        // 33/2：告诉固件哪些键有宏（官方只覆盖 button 3…10）
        let final = FXMouseCodec.macroKeySetFinal(buttons: [buttonId])
        let finalOutcome = send(payload: final, vid: vid, pid: pid)
        allOK = allOK && finalOutcome.ok
        lines.append("宏落地 · \(finalOutcome.message)")
        return Report(lines: lines, ok: allOK)
    }

    /// 恢复出厂（16/0 "Reset"）
    static func factoryReset(vid: Int, pid: Int) -> Report {
        let frame = FXMouseCodec.resetDefault()
        let outcome = send(payload: frame, vid: vid, pid: pid)
        AW558SettingsStore.clear(vid: vid, pid: pid)
        return Report(lines: ["恢复出厂 · \(outcome.message)"], ok: outcome.ok)
    }

    /// 读按键状态（23/0）：返回是否 6 键版与当前 DPI 档
    static func readButtonStatus(vid: Int, pid: Int) -> Report {
        let read = PeripheralLightSender.read(payload: FXMouseCodec.buttonState(), vid: vid, pid: pid)
        guard let bytes = read.bytes, bytes.count >= 9 else {
            return Report(lines: ["读按键状态 · \(read.message)"], ok: false)
        }
        let is6 = bytes[6] == 1
        let dpiNo = Int(bytes[7]) + 1
        let raw = bytes.prefix(10).map { String(format: "%02X", $0) }.joined(separator: " ")
        return Report(lines: ["按键状态 · \(is6 ? "6 键版" : "13 键版") · 当前 DPI\(dpiNo) · \(raw)"], ok: true)
    }

    /// 读传感器参数（20/2）：AW558 官方界面不展示，仅保留原始回包
    static func readSensorParams(vid: Int, pid: Int) -> Report {
        let read = PeripheralLightSender.read(payload: FXMouseCodec.sensorParamRead(), vid: vid, pid: pid)
        guard let bytes = read.bytes, bytes.count >= 9 else {
            return Report(lines: ["读传感器参数 · \(read.message)"], ok: false)
        }
        let raw = bytes.prefix(10).map { String(format: "%02X", $0) }.joined(separator: " ")
        return Report(lines: ["传感器参数 · \(raw)"], ok: true)
    }

    /// 把设置里的灯效/DPI/性能一次性下发（「全套应用」按钮）
    static func applyAll(_ settings: AW558ControlSettings, vid: Int, pid: Int) -> Report {
        let lighting = applyLighting(settings, vid: vid, pid: pid)
        let dpi = applyDPI(settings, vid: vid, pid: pid)
        let performance = applyPerformance(settings, vid: vid, pid: pid)
        let macro = applyMacroSwitchCodes(settings, vid: vid, pid: pid)
        return Report(lines: lighting.lines + dpi.lines + performance.lines + macro.lines,
                      ok: lighting.ok && dpi.ok && performance.ok && macro.ok)
    }
}
