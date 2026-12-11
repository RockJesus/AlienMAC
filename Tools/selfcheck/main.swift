//
//  main.swift — 免 Xcode 自检（scripts/selfcheck.sh 编译运行）
//
//  只在 CLT 的 swiftc 下就能跑，覆盖不依赖外部框架的纯逻辑：
//  通道排序、错误码格式化、鼠标 0x5A 帧形状。用于替代“没装 Xcode 时跑不了 XCTest”的空档。
//

import Foundation
import CryptoKit

// 崩溃时也别把已跑出来的断言憋在缓冲区里
setbuf(stdout, nil)

var failed = 0
var passed = 0

func check(_ cond: Bool, _ name: String) {
    if cond {
        passed += 1
        print("PASS  \(name)")
    } else {
        failed += 1
        print("FAIL  \(name)")
    }
}

// MARK: - 通道选择（AW558 真机三接口）

let aw558: [LightChannelPlan.Channel] = [
    .init(usagePage: 0x01, usage: 0x06, maxInput: 8, maxOutput: 0),
    .init(usagePage: 0x0C, usage: 0x01, maxInput: 64, maxOutput: 0),
    .init(usagePage: 0x01, usage: 0x02, maxInput: 8, maxOutput: 0)
]
check(LightChannelPlan.bestIndex(aw558, payload: 64) == 1, "AW558 灯控落在消费控制接口 000C/01")
check(LightChannelPlan.ordered(aw558, payload: 64) == [1, 2, 0], "通道按得分排序为 1,2,0")
check(!LightChannelPlan.declaresCapacity(aw558[1], payload: 64), "消费接口输出长度读到 0 仍可试写")

let declared: [LightChannelPlan.Channel] = [
    .init(usagePage: 0x0C, usage: 0x01, maxInput: 64, maxOutput: 0),
    .init(usagePage: 0xFF00, usage: 0x01, maxInput: 0, maxOutput: 64)
]
check(LightChannelPlan.bestIndex(declared, payload: 64) == 1, "有真实 64B 输出管道的接口优先")
check(LightChannelPlan.declaresCapacity(declared[1], payload: 64), "64B 输出接口判定为已声明")

let twins: [LightChannelPlan.Channel] = [
    .init(usagePage: 0xFF00, usage: 0x02, maxInput: 0, maxOutput: 0),
    .init(usagePage: 0xFF00, usage: 0x03, maxInput: 0, maxOutput: 0)
]
check(LightChannelPlan.ordered(twins, payload: 64) == [0, 1], "同分时保持原顺序")
check(LightChannelPlan.bestIndex([], payload: 64) == nil, "空通道列表返回 nil")

// MARK: - 错误码文案

check(IOReturnText.code(Int32(bitPattern: 0xE00002E2)) == "0xE00002E2", "权限码按无符号打印")
check(!IOReturnText.code(Int32(bitPattern: 0xE00002E2)).contains("-"), "错误码不带负号")
check(IOReturnText.describe(Int32(bitPattern: 0xE00002E2)).contains("权限不足"), "权限码有中文解释")
check(IOReturnText.describe(Int32(bitPattern: 0xE00002C5)).contains("独占"), "独占码有中文解释")
check(IOReturnText.line(0) == "0x00000000（成功）", "成功码可读")

// MARK: - 鼠标 0x5A 帧形状

let green = FXMouseCodec.singleColor(r: 0, g: 255, b: 0)
check(green.count == FXMouseCodec.defaultPayloadLength, "单色帧长度 64")
check(Array(green.prefix(4)) == [0x07, 0x5A, 0x03, 0x01], "单色帧头 07 5A 03 01")
check(green[7] == FXMouseCodec.terminator, "单色帧第 8 字节是 A5")
check(Array(green[8...].prefix(8)) == Array(repeating: 0, count: 8), "尾部补零到 64")

let reset = FXMouseCodec.resetDefault()
check(Array(reset.prefix(4)) == [0x09, 0x5A, 0x10, 0x00], "恢复默认帧头 09 5A 10 00")
check(Array(reset[4...8].prefix(5)) == Array("Reset".utf8), "恢复默认载荷是 Reset")

// MARK: - 通道记忆（v2.8.2）

let sig558 = ChannelMemory.signature(aw558)
check(ChannelMemory.channelKey(aw558[1]) == "000C/01", "通道短名格式 000C/01")
check(ChannelMemory.signature([aw558[2], aw558[0], aw558[1]]) == sig558, "接口签名与枚举顺序无关")
check(ChannelMemory.key(vid: 0x04CA, pid: 0x00A5) == "04CA:00A5", "记忆键格式 04CA:00A5")

let entryHit = ChannelMemory.Entry(channel: "0001/06", signature: sig558)
check(ChannelMemory.order(channels: aw558, payload: 64, entry: entryHit) == [0, 1, 2],
      "记忆命中时把记住的 0001/06 提到最前")
check(ChannelMemory.order(channels: aw558, payload: 64,
                          entry: ChannelMemory.Entry(channel: "0001/06", signature: "X")) == [1, 2, 0],
      "签名不一致（插拔后接口变了）退回按得分排序")
check(ChannelMemory.order(channels: aw558, payload: 64,
                          entry: ChannelMemory.Entry(channel: "9999/01", signature: sig558)) == [1, 2, 0],
      "记住的通道已不在接口表里时忽略记忆")
check(ChannelMemory.order(channels: aw558, payload: 64, entry: nil) == [1, 2, 0], "没有记忆时就是得分排序")
check(ChannelMemory.matches(entryHit, channels: aw558), "签名一致时记忆有效")
check(!ChannelMemory.matches(entryHit, channels: declared), "签名不一致时记忆失效")

// MARK: - 巡回配置（v2.8.2）

check(MouseCyclePlan.steps(preset: "four", custom: "").count == 4, "四色预设 4 发")
check(MouseCyclePlan.steps(preset: "duo", custom: "").count == 2, "双色预设 2 发")

let customSteps = MouseCyclePlan.parseHex("FF0000, 00A0FF:蓝;#00FF00")
check(customSteps.count == 3, "自定义序列解析出 3 个色")
check(customSteps[1].name == "蓝" && customSteps[1].r == 0 && customSteps[1].g == 0xA0 && customSteps[1].b == 0xFF,
      "「名称:色值」写法生效")
check(customSteps[2].name == "00FF00" && customSteps[2].g == 255, "# 前缀可解析，缺省名用色值")
check(MouseCyclePlan.parseHex("青:00D2FF").first?.name == "青", "「名称:色值」反过来也认（青:00D2FF）")
check(MouseCyclePlan.parseHex("ZZZ,12345").isEmpty, "非法色值全部跳过")
check(MouseCyclePlan.parseHex("").isEmpty, "空文本解析为空")
check(MouseCyclePlan.steps(preset: "custom", custom: "bad").count == 4, "自定义写坏时退回四色，不会什么都不发")
check(MouseCyclePlan.parseHex(Array(repeating: "FF0000", count: 20).joined(separator: ",")).count == 12,
      "自定义序列最多 12 发")

check(MouseCyclePlan.clampedRounds(0) == 1 && MouseCyclePlan.clampedRounds(99) == 9, "轮次夹在 1…9")
check(MouseCyclePlan.clampedInterval(0) == 0.3 && MouseCyclePlan.clampedInterval(99) == 10, "间隔夹在 0.3…10 s")
check(MouseCyclePlan.clampedInterval(.nan) == 2.5, "非法间隔退回 2.5 s")
check(MouseCyclePlan.totalSends(stepCount: 4, rounds: 2) == 8, "总发送数 = 序列长度 × 轮次")
check(MouseCyclePlan.endSummary(last: MouseCyclePlan.four.last, sends: 8).contains("绿"),
      "结束回执写明停在哪个色")

// MARK: - 回执日志（v2.8.2）

let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
let receipt = ReceiptLog.line("已写 000C/01", at: fixedDate)
check(receipt.contains(" · 已写 000C/01"), "回执格式是「时间 · 内容」")
check(receipt.prefix(2).allSatisfy { $0.isNumber }, "回执带 HH:mm:ss 时间戳")

var rolling: [String] = []
for i in 0..<8 { rolling = ReceiptLog.append("l\(i)", to: rolling) }
check(rolling.count == 5, "回执只留最近 5 条")
check(rolling.first == "l3" && rolling.last == "l7", "回执丢掉最旧的、保留最新的")
check(ReceiptLog.text(["a", "b"]) == "a\nb", "复制按钮按行拼接")

// MARK: - 控制器状态码与就绪策略（v2.8.3）

check(FXDeviceStatus.describe(0x10).contains("Ready"), "0x10 解释为 Ready")
check(FXDeviceStatus.describe(0xE5).contains("未知"), "码表外的字节标未知")
check(FXDeviceStatus.busy.isRetryable && FXDeviceStatus.waitingForPowerState.isRetryable, "Busy / 等电源状态可重试")
check(FXDeviceStatus.unsupportedCommand.isTerminal && FXDeviceStatus.error.isTerminal, "不支持命令 / 报错算终态")
check(FXDeviceStatus.ready.advice.contains("就绪"), "Ready 有中文说明")

check(FXReadyPolicy.decide(raw: 0x10, elapsed: 0) == .ready, "0x10 直接放行")
check(FXReadyPolicy.decide(raw: 0x11, elapsed: 0.1) == .wait, "Busy 继续等")
check(FXReadyPolicy.decide(raw: 0xF0, elapsed: 0.1) == .wait, "等电源状态继续等")
if case let .proceed(note) = FXReadyPolicy.decide(raw: 0x11, elapsed: FXReadyPolicy.timeout) {
    check(note.contains("Busy"), "超时后说明停在哪个状态")
} else {
    check(false, "超时后应转为 proceed")
}
if case let .proceed(note) = FXReadyPolicy.decide(raw: 0x12, elapsed: 0.1) {
    check(note.contains("UnsupportedCommand"), "不支持命令别白等两秒")
} else {
    check(false, "0x12 应立即转为 proceed")
}
if case let .proceed(note) = FXReadyPolicy.decide(raw: nil, elapsed: 0.1) {
    check(note.contains("读回不可用"), "读不到就退回定时等待")
} else {
    check(false, "nil 应转为 proceed")
}
check(FXReadyPolicy.decide(raw: 0, elapsed: 0.1) != .ready, "0x00 当作没读到，不当 Ready")
check(FXReadyPolicy.readySummary(waited: 0) == "控制器就绪", "0 ms 不多写")
check(FXReadyPolicy.readySummary(waited: 0.35).contains("350 ms"), "等过 50 ms 才带耗时")

check(FXFirmwareVersion.decode([0x33, 0x2E, 0x30, 0x2E, 0x30, 0, 0, 0]) == "3.0.0", "固件串 3.0.0 解出来")
check(FXFirmwareVersion.decode([0x76, 0x33, 0x2E, 0x30, 0x2E, 0x30, 0x30, 0x00]) == "v3.0.00", "带 v 前缀也认")
check(FXFirmwareVersion.decode([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]) == nil, "非 ASCII 垃圾返回 nil")
check(FXFirmwareVersion.decode([0x76, 0, 0, 0, 0, 0, 0, 0]) == nil, "没有数字不算版本串")
check(FXFirmwareVersion.decode([0x33, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30]) == "30000000",
      "版本串最多读 8 字节")

// MARK: - AWCC 4.x 机身 PID 族

check(AlienChassisPIDs.all.count == 17, "PID 表收录 17 个模块")
check(AlienChassisPIDs.isBuiltInLighting(vendorID: 0x187C, productID: 0x0530), "0x0530 是机身灯控")
check(AlienChassisPIDs.isBuiltInLighting(vendorID: 0x187C, productID: 0x0520), "0x0520 也算机身灯控")
check(!AlienChassisPIDs.isBuiltInLighting(vendorID: 0x187C, productID: 0x0515), "0x0515 鼠标不算机身")
check(!AlienChassisPIDs.isBuiltInLighting(vendorID: 0x04CA, productID: 0x00A5), "AW558 不算机身")
check(AlienChassisPIDs.isPeripheral(pid: 0x0515), "0x0515 归外设")
check(AlienChassisPIDs.isPeripheral(pid: 0x0516), "0x0516 归外设")
check(!AlienChassisPIDs.isPeripheral(pid: 0x0530), "0x0530 不归外设")
check(AlienChassisPIDs.isChassisLighting(pid: 0x0530), "0x0530 是机身影控")
check(!AlienChassisPIDs.isChassisLighting(pid: 0x0528), "0x0528 只是 IOBoard 通道")
check(AlienChassisPIDs.info(pid: 0x0529)?.capabilities.contains(.brightness) == true, "0x0529 带亮度能力")
check(AlienChassisPIDs.fallbackNote(vendorID: 0x187C, productID: 0x9999).contains("Generic"),
      "未收录 Alienware PID 退回 Generic")
check(AlienChassisPIDs.fallbackNote(vendorID: 0x0955, productID: 0x0001).contains("Graphics Amplifier"),
      "NVIDIA VID 说明为 Graphics Amplifier")
check(AlienwareCatalog.chassisFallback(productName: "Alienware", productID: 0x0520, protocol: .apiV3)?.id == "chassis-0520",
      "机身兜底条目 id 带 PID")
check(AlienwareCatalog.chassisFallback(productName: "Alienware", productID: 0x0520, protocol: .apiV3)?.protocol == .apiV3,
      "机身兜底沿用报文长度判出的协议")
check(AlienwareCatalog.chassisFallback(productName: "Alienware", productID: 0x0515, protocol: .apiV3) == nil,
      "外设 PID 不生成机身兜底")

// MARK: - 型号码表（Models.xml）

let codesJSON = """
{"entries":[{"code":"F17S","resource":"F17Skullcap"},{"code":"M17x","resource":"M17x"},{"code":"M17xR3","resource":"M17xR3"},{"code":"Alienware17R4","resource":"Alienware17R4"}]}
"""
let codeTable = AWCCModelCodes.decode(data: Data(codesJSON.utf8)) ?? []
check(codeTable.count == 4, "型号码表解析")
check(AWCCModelCodes.code(in: "F17S", table: codeTable) == "F17S", "整段命中型号短码")
check(AWCCModelCodes.code(in: "\u{0}F17S  \u{0}", table: codeTable) == "F17S", "去掉 0 填充仍能命中")
check(AWCCModelCodes.code(in: "M17xR3", table: codeTable) == "M17xR3", "最长优先，不被 M17x 抢走")
check(AWCCModelCodes.code(in: "random text", table: codeTable) == nil, "对不上型号表返回 nil")
check(AWCCModelCodes.resource(for: "F17S", table: codeTable) == "F17Skullcap", "短码映射到资源名")
check(AWCCModelCodes.codes(forResource: "Alienware17R4", table: codeTable) == ["Alienware17R4"], "资源名反查短码")
let junkReport: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
check(AWCCModelCodes.ascii(fromReport: junkReport) == nil, "全 0 回包不当型号串")
let codeReport: [UInt8] = [0x02, 0x46, 0x31, 0x37, 0x53, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
check(AWCCModelCodes.ascii(fromReport: codeReport) == "F17S", "回包里取出可打印型号串")

// MARK: - 外设机身帧

let chassisFrame = PeripheralChassisFrame.setColor()
check(chassisFrame.count == 12, "机身帧 12 字节")
check(chassisFrame[0] == 0x02 && chassisFrame[1] == 0x03, "帧头 02 03（SETCOLOR）")
check(Array(chassisFrame[3...5]) == [0x00, 0x7C, 0xEF], "掩码 0x7CEF 落在 mask 三字节")
check(PeripheralChassisFrame.reportID == 2, "外设试发也走 report 2")

// MARK: - 已验证外设档案与颜色重放

check(PeripheralKnownGood.all.count == 1, "已验证档案目前只有 AW558 一条")
check(PeripheralKnownGood.profile(vid: 0x04CA, pid: 0x00A5)?.channel == "000C/01", "AW558 固化通道 000C/01")
check(PeripheralKnownGood.profile(vid: 0x04CA, pid: 0x00A5)?.reportID == 0, "AW558 reportID 0")
check(PeripheralKnownGood.hasVerifiedSingleColor(vid: 0x04CA, pid: 0x00A5), "单色路径已验收")
check(PeripheralKnownGood.parseHex("0x04CA") == 0x04CA, "十六进制 VID 解析")
check(PeripheralKnownGood.parseHex("00A5") == 0x00A5, "无前缀十六进制解析")
check(PeripheralKnownGood.parseHex("zz") == nil, "非法十六进制返回 nil")
let goodJSON = """
{"schema":1,"profiles":[{"vid":"0x04CA","pid":"0x00A5","shortName":"AW558","name":"AW558","channel":"000C/01","payloadLength":64,"reportID":0,"verifiedSingleColor":true,"verifiedReset":false,"note":"test"}]}
"""
let decodedProfiles = PeripheralKnownGood.decode(data: Data(goodJSON.utf8))
check(decodedProfiles?.count == 1, "档案 JSON 解析")
check(decodedProfiles?.first?.channel == "000C/01", "JSON 里的通道")
check(PeripheralKnownGood.decode(data: Data("{bad".utf8)) == nil, "坏 JSON 返回 nil 不崩")
check(PeripheralOccupancy.conflicts(in: ["Alienware Command Center", "Safari"]) == ["Alienware Command Center"], "识别 AWCC 占用")
check(PeripheralOccupancy.conflicts(in: ["openrgb", "OpenRGB"]) == ["OpenRGB"], "同款只报一次")
check(PeripheralOccupancy.conflicts(in: ["Finder", "Safari"]).isEmpty, "无关应用不误报")
let dimFrame = FXMouseCodec.singleColor(r: 0, g: 210, b: 255, brightness: 50)
check(dimFrame.count == 64, "鼠标帧固定 64 字节")
check(Array(dimFrame[1...3]) == [0x5A, 0x03, 0x01], "单色帧头")
check(Array(dimFrame[4...6]) == [0x00, 0x69, 0x80], "亮度 50% 按 RGB 等比缩放")
check(PeripheralKnownGood.profile(vid: 0x04CA, pid: 0x00A5)?.verifiedReset == false, "恢复默认仍是实验项")
check(PeripheralKnownGood.profile(vid: 0x04CA, pid: 0x00A6) == nil, "同族未登记 PID 不冒充已验证")

let colorStore = PeripheralLastColor.Store(defaults: UserDefaults(suiteName: "AlienMAC.selfcheck")!)
colorStore.forget(vid: 0x04CA, pid: 0x00A5)
check(colorStore.entry(vid: 0x04CA, pid: 0x00A5) == nil, "初始没有上次颜色")
colorStore.remember(.init(r: 0, g: 210, b: 255, brightness: 100), vid: 0x04CA, pid: 0x00A5)
check(colorStore.entry(vid: 0x04CA, pid: 0x00A5) == .init(r: 0, g: 210, b: 255, brightness: 100), "记住上次颜色")
let defaultsA = UserDefaults(suiteName: "AlienMAC.selfcheck.a")!
let defaultsB = UserDefaults(suiteName: "AlienMAC.selfcheck.b")!
defaultsA.removePersistentDomain(forName: "AlienMAC.selfcheck.a")
defaultsB.removePersistentDomain(forName: "AlienMAC.selfcheck.b")
let sw = PeripheralLastColor.Store(defaults: defaultsA)
sw.remember(.init(r: 1, g: 2, b: 3, brightness: 100), vid: 0x04CA, pid: 0x00A5)
let reread = PeripheralLastColor.Store(defaults: defaultsA)
check(reread.entry(vid: 0x04CA, pid: 0x00A5) == .init(r: 1, g: 2, b: 3, brightness: 100), "颜色跨启动持久化")
check(PeripheralLastColor.Store(defaults: defaultsB).entry(vid: 0x04CA, pid: 0x00A5) == nil, "不同偏好库不串号")

// MARK: - AWCC 提取数据：官方灯效 / DPI / 回包（v2.20.7）

// 8 个官方预设 → wire mode（取自 Alienware_Peripherals_Metadata.dll 的 0x00A5_Guldan 资源）
let modeMap: [Int: Int] = AW558Profile.Effect.allCases.reduce(into: [:]) { $0[$1.rawValue] = $1.mode }
check(modeMap[1] == 3, "Morph(1) → Morphing 3")
check(modeMap[2] == 1, "Pulse(2) → Pulsing 1")
check(modeMap[4] == 9, "Color(4) → Color 9")
check(modeMap[7] == 2, "Breathing(7) → Breathing 2")
check(modeMap[8] == 4, "Spectrum(8) → Spectrum 4")
check(modeMap[14] == 6, "Fireworks(14) → FireWork 6")
check(modeMap[19] == 9, "Static Default Blue(19) → Color 9")
check(modeMap[27] == 8, "Rotary(27) → RotaryRainbow 8（元数据修正）")
check(AW558Profile.Effect.spectrum.backlitColor == 3, "Spectrum 用 Rainbow 颜色类型")
check(AW558Profile.Effect.rotary.backlitColor == 3, "Rotary 也用 Rainbow 颜色类型")
check(AW558Profile.rainbowPalette.count == 7, "官方七彩 7 色")
check(AW558Profile.rainbowPalette[1] == (255, 165, 0), "第二色是官方橙 FF A500")

let rotaryFrames = AW558Profile.frames(effect: .rotary, colors: [], tempo: 1, brightness: 100)
check(rotaryFrames.count == 2, "Rotary 一帧七彩 + 一帧模式")
check(Array(rotaryFrames[0].1.prefix(4)) == [0x19, 0x5A, 0x03, 0x03], "Rotary 先发七彩帧 19 5A 03 03")
check(Array(rotaryFrames[1].1.prefix(7)) == [0x0A, 0x5A, 0x03, 0x04, 0x08, 0x00, 0x03],
      "Rotary 模式帧 mode=8 color=3")

check(AW558Profile.dpiSlotCount == 3, "AW558 只有 3 档 DPI")
check(AW558Profile.dpiStages == [800, 1600, 3200], "三档默认 800/1600/3200")
check(AW558Profile.dpiCode(800) == 18, "800 → 码 18")
check(AW558Profile.dpiCode(3200) == 73, "3200 → 码 73")
check(AW558Profile.dpiCode(5000) == 115, "5000 → 表末码 115")
check(AW558Profile.dpiCode(12000) == 115, "超出码表按 115 下发")

var freshSettings = AW558ControlSettings()
check(freshSettings.welcomeMode == 0, "开机灯效默认光谱")
check(freshSettings.dpiEnabled == [true, true, true, false, false], "默认只启用 3 档")
check(freshSettings.dpiSlotCount == 3, "设置里的有效档数 3")
var dirtySettings = freshSettings
dirtySettings.welcomeMode = 5
dirtySettings.dpiEnabled = [true, true, true, true, true]
dirtySettings.dpiValues = [800, 1600, 3200, 9000, 12000]
let cleanSettings = dirtySettings.sanitized()
check(cleanSettings.welcomeMode == 2, "开机灯效越界收到 2")
check(cleanSettings.dpiEnabled == [true, true, true, false, false], "脏配置里 4/5 档被强制关掉")

// 回包解析：真机三段实测样例
let okReply: [UInt8] = [0x00, 0x09, 0xA5, 0x17, 0x00, 0x41, 0x01, 0x01, 0x00, 0xA5]
let parsedOK = AW558Reply.parse(okReply, expectCommand: 0x17, expectSub: 0x00)
check(parsedOK?.isOK == true, "23/0 回包判成功（41）")
check(parsedOK?.activeDPISlot == 2, "当前 DPI 档读到 2")
check(parsedOK?.buttonFlag == 1, "按键标志原值透出（不推断键数）")
check(AW558Reply.parse(okReply, expectCommand: 0x14, expectSub: 0x02) == nil, "cmd/sub 不匹配时不误认")

let unsupported: [UInt8] = [0x00, 0x05, 0xA5, 0x21, 0x01, 0xE0, 0x00, 0x00, 0x00, 0xA5]
let parsedUnsupported = AW558Reply.parse(unsupported, expectCommand: 0x21, expectSub: 0x01)
check(parsedUnsupported?.isUnsupported == true, "33/1 宏读回判不支持（E0）")
check(parsedUnsupported?.isOK == false, "E0 不算成功")
check(parsedUnsupported?.statusText == "设备不支持 E0", "E0 文案")

// 去掉 report id 的回包（IOHID 回调可能不带 ID）
let noID: [UInt8] = [0x09, 0xA5, 0x14, 0x02, 0xE0]
check(AW558Reply.parse(noID, expectCommand: 0x14, expectSub: 0x02)?.isUnsupported == true,
      "剥掉 report id 的回包也能解析")
check(AW558Reply.parse([0x00, 0x01], expectCommand: 0x17, expectSub: 0x00) == nil, "过短回包返回 nil")

// 校准帧与宏上限
check(Array(FXMouseCodec.calibration().prefix(5)) == [0x04, 0x5A, 0x14, 0x00, 0xA5], "校准帧 04 5A 14 00 A5")
check(FXMouseCodec.macroMaxBytes == 600 && FXMouseCodec.macroMaxEvents == 200, "宏上限 600B / 200 事件")
check(FXMouseCodec.macroChunkBytes == 57, "宏单帧 57B")
let chunkFrame = FXMouseCodec.macroKeySetChunk(seq: 3, bytes: Array(repeating: 0x11, count: 57))
check(chunkFrame.count == 64, "宏数据帧补零到 64")
check(Array(chunkFrame.prefix(5)) == [0x3E, 0x5A, 0x21, 0x00, 0x03], "宏数据帧头长度 3E + seq")
check(Array(FXMouseCodec.bootLight(option: 2).prefix(5)) == [0x05, 0x5A, 0x01, 0x00, 0x02], "开机灯效第三态 02")

// MARK: - 真机回包快照（v2.20.9，AW558 04CA:00A5）

// 2026-12-03 在 iMac 上实测抓到的原样字节，用来锁死解析不被后续改动破坏
let hwButton = AW558Reply.parse([0x09, 0xA5, 0x17, 0x00, 0x41, 0x01, 0x01, 0x00, 0x00, 0x5A, 0x00, 0x00],
                                expectCommand: 0x17, expectSub: 0x00)
check(hwButton != nil, "真机 17/00 回包可解析")
check(hwButton?.isOK == true && hwButton?.status == 0x41, "真机 17/00 状态 41")
check(hwButton?.activeDPISlot == 2, "真机 17/00 payload[1]=01 → 第 2 档（0 基 +1）")
// 交叉验证：按鼠标 DPI 键后抓到的 01 02，档位应当走到 3（0 基定论）
let hwButton3 = AW558Reply.parse([0x09, 0xA5, 0x17, 0x00, 0x41, 0x01, 0x02, 0x00, 0x00, 0x5A, 0x00],
                                 expectCommand: 0x17, expectSub: 0x00)
check(hwButton3?.activeDPISlot == 3, "真机按 DPI 键后 payload[1]=02 → 第 3 档（证明 0 基）")
check(hwButton3?.buttonFlag == 1, "按键标志位与档位变化无关")
check(hwButton?.buttonFlag == 1, "真机 17/00 按键标志位 01")

let hwSensor = AW558Reply.parse([0x05, 0xA5, 0x14, 0x02, 0xE0, 0x5A, 0x00], expectCommand: 0x14, expectSub: 0x02)
check(hwSensor?.isUnsupported == true, "真机 14/02 回 E0（无传感器参数）")
let hwMacro = AW558Reply.parse([0x05, 0xA5, 0x21, 0x01, 0xE0, 0x5A, 0x00], expectCommand: 0x21, expectSub: 0x01)
check(hwMacro?.isUnsupported == true, "真机 21/01 回 E0（宏不可回读）")
let hwCalib = AW558Reply.parse([0x05, 0xA5, 0x14, 0x00, 0xE0, 0x5A, 0x00], expectCommand: 0x14, expectSub: 0x00)
check(hwCalib?.isUnsupported == true, "真机 14/00 回 E0（无表面校准）")

check(AW558Capability.classify(nil, devicePresent: false) == .notConnected, "枚举不到设备 → 未连接")
check(AW558Capability.classify(nil, devicePresent: true) == .noReply, "设备在但不回话 → 无回包")
check(AW558CapabilityStatus.notConnected.title == "未连接", "未连接文案")
let hwRows = [
    AW558CapabilityRow(name: "读按键状态", command: 0x17, subCommand: 0x00, status: .supported, detail: ""),
    AW558CapabilityRow(name: "读传感器参数", command: 0x14, subCommand: 0x02, status: .unsupported, detail: ""),
    AW558CapabilityRow(name: "读宏（前进键）", command: 0x21, subCommand: 0x01, status: .unsupported, detail: ""),
    AW558CapabilityRow(name: "表面校准", command: 0x14, subCommand: 0x00, status: .unsupported, detail: "")
]
check(AW558Capability.summary(hwRows) == "4 项：1 支持 · 3 不支持", "真机四态汇总与实测一致")
let offRows = hwRows.map { row -> AW558CapabilityRow in
    var copy = row
    copy.status = .notConnected
    return copy
}
check(AW558Capability.summary(offRows) == "4 项：设备未连接", "设备拔掉时汇总不逐条刷屏")

// MARK: - 标准 HID 按键位图（v2.21.4）

check(AW558MouseButtons.names(for: 0x00).isEmpty, "0x00 没有按键")
check(AW558MouseButtons.names(for: 0x01) == ["左键"], "0x01 是左键")
check(AW558MouseButtons.names(for: 0x05) == ["左键", "中键"], "位图可组合，按位解析而非枚举值")
check(AW558MouseButtons.names(for: 0xFF).count == 8, "八位全开就是八个键")
check(AW558MouseButtons.describe(0x00) == "0x00 无按键", "空闲态文案")
check(AW558MouseButtons.describe(0x03) == "0x03 左键+右键", "组合文案")

var mbw = AW558MouseButtonWatch()
mbw.matchedDevices = 1; mbw.openedDevices = 1
mbw.record(0x00); mbw.record(0x01); mbw.record(0x00); mbw.record(0x01); mbw.record(0x04)
check(mbw.reports == 5, "报告计数")
check(mbw.pressedMasks == [0x01, 0x04], "空闲态不算按下，按下组合按顺序排")
check(mbw.summary() == "采集 5 份报告 · 检出 2 种按键组合", "汇总文案")
check(mbw.table().count == 3, "表格按出现的取值逐行给出")

var mbwIdle = AW558MouseButtonWatch()
mbwIdle.matchedDevices = 1; mbwIdle.openedDevices = 1
mbwIdle.record(0x00)
check(mbwIdle.summary() == "收到 1 份报告，但全程没有按键按下", "只移动不按键时说明清楚")
check(AW558MouseButtonWatch().summary().contains("没匹配到鼠标接口"), "没匹配到接口时说明清楚")
var mbwLocked = AW558MouseButtonWatch()
mbwLocked.matchedDevices = 2
check(mbwLocked.summary().contains("都打不开"), "接口打不开时提示被占用")

// MARK: - 按键标志学习（v2.21.2）

var kw = AW558KeyWatch()
check(kw.isEmpty && kw.summary() == "没有采样", "空学习窗口不冒充有数据")
check(kw.hint().contains("在线"), "空窗口提示先看设备在线")

kw.record(0x01); kw.record(0x01); kw.record(0x01)
check(kw.samples == 3 && kw.distinctFlags == [0x01], "同一取值只算一种")
check(kw.hint().contains("采样点太少"), "低采样数时先怀疑采样率，不急着下结论")

kw.record(0x03)
check(kw.distinctFlags == [0x01, 0x03], "多取值按首次出现顺序排")
check(kw.summary() == "2 种取值 · 变化 1 次 · 有效采样 4 次", "汇总计数与变化次数正确")
check(kw.transitions.count == 1 && kw.transitions[0].to == 0x03, "记录到 01→03 的变化")
check(kw.table().first?.hasPrefix("0x01  出现 3 次") == true, "表格首行是首次出现的取值")

kw.record(nil); kw.record(nil)
check(kw.missed == 2 && kw.samples == 4, "无回包不进分布")
check(kw.summary().contains("无回包 2 次"), "汇总带出无回包次数")

var kwOff = AW558KeyWatch()
kwOff.record(nil)
check(kwOff.summary() == "没读到回包 1 次（设备没响应）", "全程无回包时说明设备没响应")
check(kwOff.table().isEmpty, "没有有效样本时不产出取值表")

// MARK: - 状态快照（v2.21.1）

let snap = AW558Snapshot(vidPid: "04CA:00A5", present: true, activeSlot: 3,
                         buttonFlag: 1, configuredStages: [800, 1600, 3200, 3200, 3200],
                         enabledStages: [true, true, true, false, false],
                         capabilitySummary: "4 项：1 支持 · 3 不支持")
let snapText = snap.render()
check(snapText.contains("当前档位 [设备] 第 3 档（3200 DPI）"), "快照带出设备档位与对应配置值")
check(snapText.contains("按键标志 [设备] 0x01"), "快照按键标志按原值给出")
check(snapText.contains("档位配置 [配置] DPI1=800 · DPI2=1600 · DPI3=3200 · DPI4=3200(关)"), "快照区分配置来源并标出关闭档")
check(snap.conflictNote() == nil, "设备档位在配置里启用时不报不一致")

var snapConflict = snap
snapConflict.activeSlot = 4
check(snapConflict.conflictNote()?.contains("第 4 档") == true, "设备停在关闭档位时报不一致")
check(snapConflict.render().contains("不一致"), "不一致写进快照文本")

var snapOff = snap
snapOff.present = false
snapOff.activeSlot = nil
snapOff.buttonFlag = nil
check(snapOff.render().contains("当前档位 [设备] 读不到"), "设备断开时快照不编造档位")
check(snapOff.render().contains("未连接"), "设备断开时快照标明未连接")

// MARK: - 能力体检（v2.20.8）

check(AW558Capability.probes.count == 4, "体检固定 4 条只读命令")
check(AW558Capability.probes.map(\.name) == ["读按键状态", "读传感器参数", "读宏（前进键）", "表面校准"],
      "体检顺序：按键 → 传感器 → 宏 → 校准")
check(AW558Capability.probes.allSatisfy { $0.payload.count == 64 }, "体检请求帧都补零到 64")

let okProbe = AW558Reply.parse([0x00, 0x09, 0xA5, 0x17, 0x00, 0x41, 0x01, 0x02, 0x00, 0xA5],
                               expectCommand: 0x17, expectSub: 0x00)
check(AW558Capability.classify(okProbe) == .supported, "41 → 支持")
check(okProbe.flatMap { AW558Capability.probes[0].detail($0) } == "当前 DPI3", "体检详情带出当前 DPI 档")
let e0Probe = AW558Reply.parse([0x00, 0x05, 0xA5, 0x21, 0x01, 0xE0, 0x00, 0x00, 0x00, 0xA5],
                               expectCommand: 0x21, expectSub: 0x01)
check(AW558Capability.classify(e0Probe) == .unsupported, "E0 → 设备不支持")
check(AW558Capability.classify(nil) == .noReply, "没有回包 → 无回包")
let badProbe = AW558Reply.parse([0x00, 0x05, 0xA5, 0x17, 0x00, 0x02, 0x00, 0x00, 0x00, 0xA5],
                                expectCommand: 0x17, expectSub: 0x00)
check(AW558Capability.classify(badProbe) == .failed, "其它状态字节 → 失败")

let rows = [
    AW558CapabilityRow(name: "读按键状态", command: 0x17, subCommand: 0x00, status: .supported, detail: ""),
    AW558CapabilityRow(name: "读传感器参数", command: 0x14, subCommand: 0x02, status: .unsupported, detail: ""),
    AW558CapabilityRow(name: "读宏（前进键）", command: 0x21, subCommand: 0x01, status: .unsupported, detail: ""),
    AW558CapabilityRow(name: "表面校准", command: 0x14, subCommand: 0x00, status: .noReply, detail: "")
]
check(AW558Capability.summary(rows) == "4 项：1 支持 · 2 不支持 · 1 无回包", "体检汇总文案")
check(AW558Capability.summary([]) == "未体检", "空结果不冒充通过")
check(rows[0].commandText == "17/00", "命令短名格式 17/00")
check(AW558Capability.unsupportedNotes["21/01"]?.contains("回读") == true, "宏读回有官方解释")
check(AW558CapabilityStatus.supported.title == "支持" && AW558CapabilityStatus.noReply.title == "无回包", "结论文案")

// MARK: - Sendspin 协议（Noise KKpsk2 握手往返 + token / 时间滤波器）

// 配对 token v0 编解码往返
let tokKey = Curve25519.KeyAgreement.PrivateKey()
let tokPSK = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
let tokPub = Data(tokKey.publicKey.rawRepresentation)
let token = SendspinBasics.pairingToken(clientKey: tokPub, pairingPSK: tokPSK)
let decodedToken = SendspinBasics.decodePairingToken(token)
check(decodedToken?.clientKey == tokPub && decodedToken?.pairingPSK == tokPSK, "配对 token v0 编解码往返")
check(SendspinBasics.pskID(of: tokPSK) == SendspinBasics.pskID(of: tokPSK), "psk_id 确定性")

// 时间滤波器：两端时钟偏移稳定后换算可逆
let timeFilter = SendspinTimeFilter()
let fixedOffset: Int64 = 123_456
for i in 0..<120 {
    let t1 = Int64(i) * 1_000
    let t4 = t1 + 250
    let t2 = t1 + fixedOffset + 130
    let t3 = t4 + fixedOffset + 120
    timeFilter.update(TimeFilterMeasurement(t1: t1, t2: t2, t3: t3, t4: t4))
}
check(timeFilter.sampleCount >= 100, "时间滤波器累积满样本")
let serverT: Int64 = 5_000_000
let localT = timeFilter.computeClientTime(serverT)
let backT = timeFilter.computeServerTime(localT)
check(abs(backT - serverT) <= 1, "服务器↔本地时间换算往返可逆")

// Noise KKpsk2：initiator（模拟 server）↔ responder（SendspinNoiseHandshake）双向互解
let serverStatic = Curve25519.KeyAgreement.PrivateKey()
let clientStatic = Curve25519.KeyAgreement.PrivateKey()
let clientInit = Data(#"{"type":"client/init","payload":{"version":1}}"#.utf8)
let serverInit = Data(#"{"type":"server/init","payload":{"version":1}}"#.utf8)
var prologue = Data(); prologue.append(clientInit); prologue.append(serverInit)
let noisePSK = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
let noisePSKID = SendspinBasics.pskID(of: noisePSK)

// initiator 对等实现
let iState = NoiseSymmetricState(protocolName: "Noise_KKpsk2_25519_ChaChaPoly_SHA256")
iState.mixPrologue(prologue)
iState.mixHash(Data(serverStatic.publicKey.rawRepresentation))
iState.mixHash(Data(clientStatic.publicKey.rawRepresentation))
let iE = Curve25519.KeyAgreement.PrivateKey()
iState.mixHash(Data(iE.publicKey.rawRepresentation))
iState.mixKey(Data(iE.publicKey.rawRepresentation))
iState.mixKey(NoiseDH.sharedSecret(local: iE, remote: clientStatic.publicKey))
iState.mixKey(NoiseDH.sharedSecret(local: serverStatic, remote: clientStatic.publicKey))
let noisePayload: [String: Any] = ["psk_id": noisePSKID, "psk_category": "lt"]
let msg1Payload = (try? JSONSerialization.data(withJSONObject: noisePayload)) ?? Data()
let msg1 = Data(iE.publicKey.rawRepresentation) +
    ((try? iState.encryptAndHash(plaintext: msg1Payload)) ?? Data())

let responder = SendspinNoiseHandshake(localStatic: clientStatic,
                                        remoteStatic: serverStatic.publicKey,
                                        prologue: prologue)
var offerOK = false
do {
    let offer = try responder.handleMessage1(msg1)
    offerOK = offer.pskID == noisePSKID && offer.pskCategory == "lt"
} catch { offerOK = false }
check(offerOK, "Noise msg1 解密并解析 PSK 标识")

guard let msg2 = try? responder.buildMessage2(psk: noisePSK) else {
    check(false, "Noise msg2 生成"); exit(1)
}

guard let rE = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(msg2.prefix(32))) else {
    check(false, "Noise msg2 临时公钥解析"); exit(1)
}
iState.mixHash(Data(msg2.prefix(32)))
iState.mixKey(Data(msg2.prefix(32)))
iState.mixKey(NoiseDH.sharedSecret(local: iE, remote: rE))
iState.mixKey(NoiseDH.sharedSecret(local: serverStatic, remote: rE))
iState.mixKeyAndHash(noisePSK)
let rPlain = (try? iState.decryptAndHash(Data(msg2.dropFirst(32)))) ?? Data()
check(rPlain == Data("{}".utf8), "Noise msg2 解密为空对象")

let (iSend, iRecv) = iState.split()
let (cSend, cRecv) = try! responder.transportSplit()
let secret = Data("hello sendspin".utf8)
let sealedI = (try? iSend.encrypt(ad: Data(), plaintext: secret)) ?? Data()
let sealedC = (try? cSend.encrypt(ad: Data(), plaintext: secret)) ?? Data()
let r1 = (try? cRecv.decrypt(ad: Data(), ciphertext: sealedI)) == secret
let r2 = (try? iRecv.decrypt(ad: Data(), ciphertext: sealedC)) == secret
check(r1 && r2, "Noise 传输双向互解")

// MARK: - 消息信封 / 二进制封装 / 分片重组

let envelopeData = SendspinMessage.encode(type: "client/hello", payload: ["name": "AlienMAC", "n": 3])!
let envelope = SendspinMessage.decode(envelopeData)
check(envelope?.type == "client/hello" && envelope?.payload["name"] as? String == "AlienMAC" && envelope?.payload["n"] as? Int == 3,
      "JSON 信封编解码往返")

let binBody = Data([0x01, 0x02, 0x03, 0x04])
let wrapped = SendspinMessage.wrapBinary(type: SendspinBinType.playerChunk, body: binBody)
let unwrapped = SendspinMessage.unwrapBinary(wrapped)
check(unwrapped?.type == 4 && unwrapped?.body == binBody, "二进制类型前缀封装/解包")

// 分片：首片 flags=0b10，orig_type=0；中间片 flags=0b00；末片 flags=0b01
let reassembler = SendspinReassembler()
let partA = Data("hello ".utf8)
let partB = Data("send".utf8)
let partC = Data("pin".utf8)
var frag1 = Data([0b10, SendspinBinType.json]) + partA
var frag2 = Data([0b00]) + partB
var frag3 = Data([0b01]) + partC
check(reassembler.feed(type: SendspinBinType.fragment, body: frag1) == nil, "首片未完成重组")
check(reassembler.feed(type: SendspinBinType.fragment, body: frag2) == nil, "中间片未完成重组")
let assembled = reassembler.feed(type: SendspinBinType.fragment, body: frag3)
check(assembled?.type == SendspinBinType.json && assembled?.body == Data("hello sendpin".utf8),
      "分片重组拼接完整消息")
check(!reassembler.inFlight, "重组后清空在途状态")

// 乱序：先到中间片应被拒绝
let badReassembler = SendspinReassembler()
check(badReassembler.feed(type: SendspinBinType.fragment, body: frag2) == nil, "缺首片的分片被丢弃")

print("")
print(failed == 0 ? "ALL \(passed) PASS" : "\(failed) FAILED / \(passed) PASS")
exit(failed == 0 ? 0 : 1)