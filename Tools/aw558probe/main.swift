import Foundation

// AW558 真机体检：顺序跑 AW558Capability.probes，逐条打印原始回包与判定
let vid = 0x04CA, pid = 0x00A5

print("AW558 能力体检 · \(String(format: "%04X:%04X", vid, pid))")
print(String(repeating: "─", count: 64))

let present = PeripheralLightSender.isPresent(vid: vid, pid: pid)
print("设备枚举：\(present ? "在总线上" : "未找到")")
var rows: [AW558CapabilityRow] = []

for probe in AW558Capability.probes {
    let t0 = Date()
    let outcome = PeripheralLightSender.readInterrupt(
        payload: probe.payload,
        vid: vid,
        pid: pid,
        accept: { bytes in AW558Reply.parse(bytes, expectCommand: probe.command, expectSub: probe.subCommand) != nil }
    )
    let ms = Int(Date().timeIntervalSince(t0) * 1000)

    var reply: AW558Reply? = nil
    if let bytes = outcome.bytes {
        reply = AW558Reply.parse(bytes, expectCommand: probe.command, expectSub: probe.subCommand)
        print("\n▸ \(probe.name)  \(String(format: "%02X/%02X", probe.command, probe.subCommand))  \(ms)ms")
        print("  回包 \(bytes.prefix(12).map { String(format: "%02X", $0) }.joined(separator: " "))")
    } else {
        print("\n▸ \(probe.name)  \(String(format: "%02X/%02X", probe.command, probe.subCommand))  \(ms)ms")
        print("  无匹配回包 — \(outcome.message)")
    }

    let status = AW558Capability.classify(reply, devicePresent: present)
    print("  结论 \(status.title)\(reply.map { "  status=\($0.statusText)" } ?? "")")
    rows.append(AW558CapabilityRow(name: probe.name,
                                   command: probe.command,
                                   subCommand: probe.subCommand,
                                   status: status,
                                   detail: reply.flatMap { probe.detail($0) } ?? ""))
}

print("\n" + String(repeating: "─", count: 64))
print(AW558Capability.summary(rows))

// --watch：连续读 17/00，档位一变就打印——用来核对「payload[1] 0 基」的映射
if CommandLine.arguments.contains("--watch") {
    print("\n监听按键状态 20 秒（现在按鼠标 DPI 键切换档位）…")
    var last = -1
    for _ in 0..<40 {
        if let outcome = Optional(PeripheralLightSender.readInterrupt(
            payload: FXMouseCodec.buttonState(), vid: vid, pid: pid,
            accept: { AW558Reply.parse($0, expectCommand: 0x17, expectSub: 0x00) != nil })),
           let bytes = outcome.bytes,
           let reply = AW558Reply.parse(bytes, expectCommand: 0x17, expectSub: 0x00),
           let slot = reply.activeDPISlot, slot != last {
            last = slot
            print("  第 \(slot) 档  payload=\(reply.payload.map { String(format: "%02X", $0) }.joined(separator: " "))")
        }
        usleep(500_000)
    }
}

// 顺便打一份状态快照样例，核对 [设备] / [配置] 标注
let defaults = AW558ControlSettings()
let live = PeripheralLightSender.readInterrupt(
    payload: FXMouseCodec.buttonState(), vid: vid, pid: pid,
    accept: { AW558Reply.parse($0, expectCommand: 0x17, expectSub: 0x00) != nil })
let liveReply = live.bytes.flatMap { AW558Reply.parse($0, expectCommand: 0x17, expectSub: 0x00) }
let snapshot = AW558Snapshot(vidPid: String(format: "%04X:%04X", vid, pid),
                             present: present,
                             activeSlot: liveReply?.activeDPISlot,
                             buttonFlag: liveReply?.buttonFlag,
                             configuredStages: defaults.dpiValues,
                             enabledStages: defaults.dpiEnabled,
                             capabilitySummary: AW558Capability.summary(rows))
print("\n" + String(repeating: "─", count: 64))
print(snapshot.render())

// --keys：按键标志学习窗口（默认 30 秒），期间把键挨个按一遍
if CommandLine.arguments.contains("--keys") {
    let idx = CommandLine.arguments.firstIndex(of: "--keys").flatMap { $0 + 1 < CommandLine.arguments.count ? Int(CommandLine.arguments[$0 + 1]) : nil }
    let seconds = idx ?? 30
    print("\n按键标志学习 \(seconds) 秒：现在把 13 个键挨个按一遍…")
    var watch = AW558KeyWatch()
    let samples = max(seconds * 50, 10)
    for i in 0..<samples {
        let read = PeripheralLightSender.readInterrupt(
            payload: FXMouseCodec.buttonState(), vid: vid, pid: pid,
            accept: { AW558Reply.parse($0, expectCommand: 0x17, expectSub: 0x00) != nil })
        let reply = read.bytes.flatMap { AW558Reply.parse($0, expectCommand: 0x17, expectSub: 0x00) }
        watch.record(reply?.isOK == true ? reply?.buttonFlag : nil)
        if i < samples - 1 { usleep(20_000) }
    }
    print(watch.table().joined(separator: "\n"))
    print(watch.summary())
    print(watch.hint())
}

// --mouse：标准 HID 鼠标接口按键监听（默认 8 秒）
if CommandLine.arguments.contains("--mouse") {
    let idx = CommandLine.arguments.firstIndex(of: "--mouse").flatMap { $0 + 1 < CommandLine.arguments.count ? Double(CommandLine.arguments[$0 + 1]) : nil }
    let seconds = idx ?? 8
    print("\n标准 HID 按键监听 \(Int(seconds)) 秒：现在按左右中键和侧键…")
    let watch = PeripheralLightSender.watchMouseButtons(seconds: seconds, vid: vid, pid: pid)
    print(watch.table().joined(separator: "\n"))
    print(watch.summary())
}
