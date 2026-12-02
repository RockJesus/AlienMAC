//
//  main.swift — 免 Xcode 自检（scripts/selfcheck.sh 编译运行）
//
//  只在 CLT 的 swiftc 下就能跑，覆盖不依赖外部框架的纯逻辑：
//  通道排序、错误码格式化、鼠标 0x5A 帧形状。用于替代“没装 Xcode 时跑不了 XCTest”的空档。
//

import Foundation
import IOKit.hid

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

let featureChannels: [LightChannelPlan.Channel] = [
    .init(usagePage: 0x01, usage: 0x06, maxInput: 65, maxOutput: 0),
    .init(usagePage: 0xFF00, usage: 0x01, maxInput: 0, maxOutput: 0, maxFeature: 65)
]
check(LightChannelPlan.bestIndex(featureChannels, payload: 65,
                                 reportType: kIOHIDReportTypeFeature) == 1,
      "Feature 报文优先选择声明足够容量的接口")
check(LightChannelPlan.declaresCapacity(featureChannels[1], payload: 65,
                                        reportType: kIOHIDReportTypeFeature),
      "Feature 接口容量按 Feature 长度判断")

let v8Packets = FXSceneBuilder.v8(
    lights: [FXSceneLight(id: 0x01, color: FXRGBA(r: 0xFF, g: 0x2D, b: 0x00))],
    brightness: 0x02
)
check(v8Packets.count == 3, "v8 最小场景包含握手、颜色和亮度")
check(v8Packets[0].transport == .setFeature && v8Packets[0].payload.count == 65,
      "v8 READY 使用 65B Feature")
check(v8Packets[1].transport == .write && v8Packets[1].payload.count == 65,
      "v8 颜色帧使用 65B Output")
check(v8Packets[2].transport == .setFeature && v8Packets[2].payload.count == 65,
      "v8 亮度使用 65B Feature")
let v8Export = PeripheralFrameExport.frames(family: .keyboardV8, color: (r: 255, g: 0, b: 0),
                                            brightnessPercent: 80)
check(v8Export.map(\.reportType) == ["Feature", "Output", "Feature"],
      "v8 参考帧导出正确区分 Feature 与 Output")
check(v8Export.allSatisfy { $0.bytes.count == 65 },
      "v8 参考帧统一补齐为 65B")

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

print("")
print(failed == 0 ? "ALL \(passed) PASS" : "\(failed) FAILED / \(passed) PASS")
exit(failed == 0 ? 0 : 1)