//
//  AW558Console.swift
//  AlienMAC
//
//  AW558 全功能下发：8 灯效 / 亮度节奏 / 三档 DPI / X-Y 分离 / 回报率 /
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
                                        tempo: AW558Profile.tempoIndex(AW558Profile.tempoStep(ms: Double(settings.tempoMsResolved))),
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

    /// 有效档位 DPI + 启用位（官方顺序：先写各档，再写启用；AW558 = 3 档）
    static func applyDPI(_ settings: AW558ControlSettings, vid: Int, pid: Int) -> Report {
        var lines: [String] = []
        var allOK = true
        for i in 0..<settings.dpiSlotCount {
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
        var enableFlags = settings.dpiEnabled
        while enableFlags.count < 5 { enableFlags.append(false) }
        let enable = FXMouseCodec.dpiEnable(enableFlags)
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
        let welcomeText = ["光谱", "关闭", "保持固件默认"][min(max(settings.welcomeMode, 0), 2)]
        lines.append("开机灯效 \(welcomeText) · \(welcomeOutcome.message)")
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
        guard bytes.count <= FXMouseCodec.macroMaxBytes else {
            return Report(lines: ["宏序列 \(bytes.count)B 超出上限 \(FXMouseCodec.macroMaxBytes)B（\(FXMouseCodec.macroMaxEvents) 事件），未下发"], ok: false)
        }
        guard sequence.count <= FXMouseCodec.macroMaxEvents else {
            return Report(lines: ["宏序列 \(sequence.count) 个事件超出上限 \(FXMouseCodec.macroMaxEvents)，未下发"], ok: false)
        }
        var lines: [String] = []
        var allOK = true

        let header = FXMouseCodec.macroKeySetHeader(buttonId: buttonId, byteCount: bytes.count)
        let headerOutcome = send(payload: header, vid: vid, pid: pid)
        allOK = allOK && headerOutcome.ok
        lines.append("宏头 键\(buttonId) \(bytes.count)B · \(headerOutcome.message)")

        var offset = 0
        var seq = 0
        while offset < bytes.count {
            let chunk = Array(bytes[offset..<min(offset + FXMouseCodec.macroChunkBytes, bytes.count)])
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
    /// - Note: 走中断 IN 回调（AWCC 在 Windows 侧就是 ReadFile 输入管道），
    ///   旧的 GetReport(Input) 在 macOS 上读不到中断数据，会一直「读失败」。
    static func readButtonStatus(vid: Int, pid: Int) -> Report {
        request(cmd: 0x17, sub: 0x00,
                payload: FXMouseCodec.buttonState(),
                label: "读按键状态", vid: vid, pid: pid) { reply in
            let flag = reply.buttonFlag.map { "按键标志 \($0)" } ?? "按键标志 —"
            let dpi = reply.activeDPISlot.map { "当前 DPI\($0)" } ?? "当前 DPI 未知"
            return "\(flag) · \(dpi) · \(reply.hex)"
        }
    }

    /// 读传感器参数（20/2）：AW558 实测回 0xE0，这里只是把"不支持"说清楚
    static func readSensorParams(vid: Int, pid: Int) -> Report {
        request(cmd: 0x14, sub: 0x02,
                payload: FXMouseCodec.sensorParamRead(),
                label: "读传感器参数", vid: vid, pid: pid) { reply in
            reply.hex
        }
    }

    /// 读某键已存的宏（33/1）：AW558 实测全部回 0xE0（宏只能主机侧保存）
    static func readMacroKey(buttonId: Int, vid: Int, pid: Int) -> Report {
        request(cmd: 0x21, sub: 0x01,
                payload: FXMouseCodec.macroKeyRead(buttonId: buttonId),
                label: "读宏 键\(buttonId)", vid: vid, pid: pid) { reply in
            reply.hex
        }
    }

    /// 表面校准（20/0）：AW558 官方不提供，预期 0xE0
    static func calibrate(vid: Int, pid: Int) -> Report {
        request(cmd: 0x14, sub: 0x00,
                payload: FXMouseCodec.calibration(),
                label: "表面校准", vid: vid, pid: pid) { reply in
            reply.hex
        }
    }

    /// 一条「写请求 + 等应答」的统一路径：按 cmd/sub 匹配回包，把 41 / E0 讲明白
    private static func request(cmd: UInt8, sub: UInt8,
                                payload: [UInt8],
                                label: String,
                                vid: Int, pid: Int,
                                detail: (AW558Reply) -> String) -> Report {
        let read = PeripheralLightSender.readInterrupt(
            payload: payload, vid: vid, pid: pid,
            accept: { AW558Reply.parse($0, expectCommand: cmd, expectSub: sub) != nil })
        guard read.ok, let bytes = read.bytes,
              let reply = AW558Reply.parse(bytes, expectCommand: cmd, expectSub: sub) else {
            return Report(lines: ["\(label) · \(read.message)"], ok: false)
        }
        let body = "\(label) · \(reply.statusText) · \(detail(reply))"
        return Report(lines: [body], ok: reply.isOK)
    }


    /// 读设备当前实际档位（17/00），给界面做「实际状态」高亮用。
    /// - Note: 档位是 0 基索引，真机按 DPI 键切换实测 01→第 2 档、02→第 3 档。
    static func readActiveDPISlot(vid: Int, pid: Int) -> (slot: Int?, flag: UInt8?, detail: String) {
        let read = PeripheralLightSender.readInterrupt(
            payload: FXMouseCodec.buttonState(), vid: vid, pid: pid,
            accept: { AW558Reply.parse($0, expectCommand: 0x17, expectSub: 0x00) != nil })
        guard let bytes = read.bytes,
              let reply = AW558Reply.parse(bytes, expectCommand: 0x17, expectSub: 0x00) else {
            return (nil, nil, read.message)
        }
        guard reply.isOK else { return (nil, reply.buttonFlag, reply.statusText) }
        return (reply.activeDPISlot, reply.buttonFlag, "成功 41")
    }

    /// 按键标志学习：在一段时间内反复读 17/00，把出现过的不同取值记下来。
    /// 只采样、不写设备；progress 用来把中间结果推给界面。
    static func watchButtonFlags(vid: Int, pid: Int,
                                 samples: Int = 900,
                                 interval: TimeInterval = 0.02,
                                 progress: ((AW558KeyWatch) -> Void)? = nil) -> AW558KeyWatch {
        var watch = AW558KeyWatch()
        for index in 0..<samples {
            let read = PeripheralLightSender.readInterrupt(
                payload: FXMouseCodec.buttonState(), vid: vid, pid: pid,
                accept: { AW558Reply.parse($0, expectCommand: 0x17, expectSub: 0x00) != nil })
            let reply = read.bytes.flatMap { AW558Reply.parse($0, expectCommand: 0x17, expectSub: 0x00) }
            watch.record(reply?.isOK == true ? reply?.buttonFlag : nil)
            progress?(watch)
            if index < samples - 1 { Thread.sleep(forTimeInterval: interval) }
        }
        return watch
    }

    /// 版给界面用：每采一次就 await 一下，界面才不会卡住 30 秒
    @MainActor
    static func watchButtonFlagsAsync(vid: Int, pid: Int,
                                      samples: Int = 900,
                                      interval: TimeInterval = 0.02,
                                      progress: ((AW558KeyWatch) -> Void)? = nil) async -> AW558KeyWatch {
        var watch = AW558KeyWatch()
        for index in 0..<samples {
            if Task.isCancelled { break }
            let read = PeripheralLightSender.readInterrupt(
                payload: FXMouseCodec.buttonState(), vid: vid, pid: pid,
                accept: { AW558Reply.parse($0, expectCommand: 0x17, expectSub: 0x00) != nil })
            let reply = read.bytes.flatMap { AW558Reply.parse($0, expectCommand: 0x17, expectSub: 0x00) }
            watch.record(reply?.isOK == true ? reply?.buttonFlag : nil)
            progress?(watch)
            if index < samples - 1 {
                try? await Task.sleep(nanoseconds: UInt64(max(interval, 0.05) * 1_000_000_000))
            }
        }
        return watch
    }

    /// 监听标准鼠标接口的按键位图。放到后台线程跑自己的 runloop，界面不卡。
    static func watchMouseButtonsAsync(seconds: TimeInterval, vid: Int, pid: Int,
                                       progress: @escaping (AW558MouseButtonWatch) -> Void) async -> AW558MouseButtonWatch {
        await withCheckedContinuation { continuation in
            let thread = Thread {
                let result = PeripheralLightSender.watchMouseButtons(seconds: seconds, vid: vid, pid: pid)
                DispatchQueue.main.async { progress(result) }
                continuation.resume(returning: result)
            }
            thread.stackSize = 1 << 20
            thread.start()
        }
    }

    /// 生成一段可直接粘贴的状态快照：能读的标 [设备]，只能配的标 [配置]
    static func snapshotText(vid: Int, pid: Int,
                             settings: AW558ControlSettings,
                             capabilitySummary: String) -> String {
        let present = PeripheralLightSender.isPresent(vid: vid, pid: pid)
        let live = present ? readActiveDPISlot(vid: vid, pid: pid) : (slot: nil, flag: nil, detail: "未连接")
        let snapshot = AW558Snapshot(vidPid: String(format: "%04X:%04X", vid, pid),
                                     present: present,
                                     activeSlot: live.slot,
                                     buttonFlag: live.flag,
                                     configuredStages: settings.dpiValues,
                                     enabledStages: settings.dpiEnabled,
                                     capabilitySummary: capabilitySummary)
        return snapshot.render()
    }

    /// 能力体检：按顺序跑一组只读命令，逐条给结论（不改设备状态）
    static func probeCapabilities(vid: Int, pid: Int) -> (rows: [AW558CapabilityRow], lines: [String]) {
        var rows: [AW558CapabilityRow] = []
        // 先看一眼设备在不在：决定「没插好」还是「插好了但没人应」
        let present = PeripheralLightSender.isPresent(vid: vid, pid: pid)
        for probe in AW558Capability.probes {
            let read = PeripheralLightSender.readInterrupt(
                payload: probe.payload, vid: vid, pid: pid,
                accept: { AW558Reply.parse($0, expectCommand: probe.command, expectSub: probe.subCommand) != nil })
            let reply = read.bytes.flatMap {
                AW558Reply.parse($0, expectCommand: probe.command, expectSub: probe.subCommand)
            }
            let status = AW558Capability.classify(reply, devicePresent: present)
            var detail = reply.map { $0.statusText } ?? (present
                ? "设备在总线上，这条命令 \(read.message)"
                : "没有枚举到 \(String(format: "%04X:%04X", vid, pid))，先检查数据线/接收器")
            if let extra = reply.map({ probe.detail($0) }), !extra.isEmpty { detail += " · \(extra)" }
            if status == .unsupported,
               let note = AW558Capability.unsupportedNotes[String(format: "%02X/%02X", probe.command, probe.subCommand)] {
                detail += " · \(note)"
            }
            rows.append(AW558CapabilityRow(name: probe.name,
                                           command: probe.command,
                                           subCommand: probe.subCommand,
                                           status: status,
                                           detail: detail))
        }
        let lines = rows.map { "\($0.name)（\($0.commandText)）· \($0.status.title) · \($0.detail)" }
        return (rows, lines)
    }

    /// 把体检结果塞进统一日志结构
    static func probeReport(vid: Int, pid: Int) -> Report {
        let result = probeCapabilities(vid: vid, pid: pid)
        let supported = result.rows.filter { $0.status == .supported }.count
        let headline = AW558Capability.summary(result.rows) + "（成功 \(supported)）"
        return Report(lines: result.lines + [headline], ok: supported > 0)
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
