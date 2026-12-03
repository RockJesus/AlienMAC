//
//  PeripheralLightSender.swift
//  AlienMAC
//
//  外设灯效下发：只在硬件验证过的协议族上开放（当前为鼠标 0x5A）。
//  macOS 侧必须用 Output Report（IOHIDDeviceSetReport），不能用 Feature。
//
//  v2.7.9 实测修正（AW558 04CA:00A5）：
//  - 灯控通道不是鼠标主接口（0001/02），而是消费控制接口 000C/01 的 64 字节 output；
//  - 该接口只声明 64B 输入、不声明输出长度（maxOutputReportSize 读到 0），
//    按"声明长度"当门槛会把唯一能用的通道挡掉，所以改为"按声明排序 + 允许试写"；
//  - IOHIDDeviceSetReport 的 rc 在这个设备上不可信（伪造 rid 0xFF 也回 0），
//    因此文案必须写明"rc 成功 ≠ 设备已接收，请肉眼确认"。
//
//  v2.8.0 修正（iMac + AW558 实测）：
//  - IOHIDManagerOpen 在未授权"输入监控"的 App 里返回 0xE00002E2（kIOReturnNotPermitted），
//    旧代码把它当致命错误直接放弃；实测"只写不发"根本不需要 open manager，改为不 open；
//  - 键盘/鼠标主接口（0001/xx）对普通 App 一律 0xE00002E2，所以打开失败要跳过、继续试下一个通道，
//    不能"第一个失败就整体失败"；
//  - 错误码按 UInt32 打印（旧代码把有符号负数当十六进制，出现 0x-1ffffd1e 这种畸形串），并附中文解释。
//

//  v2.8.2：把"逐通道试写"提取成通用路径——
//  - 通道记忆：上次成功的接口连签名一起存进偏好，下次先试它；插拔后接口签名变了自动作废；
//  - 报文类型可切换（Output / Feature）与 ReportID 可传，键盘族将来比对完帧就能直接复用同一套流程；
//  - 新增只读探测：只枚举接口并尝试打开、不写任何字节，接上新外设时先看清哪个接口放行。
//

import Foundation
import IOKit.hid

/// 通道打分：纯函数，便于单测（不碰真机）
enum LightChannelPlan {
    struct Channel: Hashable {
        var usagePage: Int
        var usage: Int
        var maxInput: Int
        var maxOutput: Int
    }

    /// 越靠前越可能是灯控接口
    /// - 消费控制接口 0x0C/0x01：Alienware 鼠标灯控实测落点（AW558）
    /// - 声明了 ≥64B 报文的接口：有真实 64 字节管道
    /// - 鼠标主接口 0x01/0x02：旧逻辑的默认，实测 AW558 打不通
    static func score(_ c: Channel, payload: Int) -> Int {
        var s = 0
        if c.usagePage == 0x0C && c.usage == 0x01 { s += 60 }
        if c.maxOutput >= payload { s += 100 } else if c.maxOutput >= 8 { s += 20 }
        if c.maxInput >= payload { s += 25 } else if c.maxInput >= 64 { s += 15 }
        if c.usagePage == 0x01 && c.usage == 0x02 { s += 10 }
        if c.maxOutput >= payload && c.maxInput >= payload { s += 5 }
        return s
    }

    static func bestIndex(_ channels: [Channel], payload: Int) -> Int? {
        guard !channels.isEmpty else { return nil }
        return ordered(channels, payload: payload).first
    }

    /// 按得分从高到低排好的通道下标；同分时保留原顺序，保证每次点同一设备落到同一通道
    static func ordered(_ channels: [Channel], payload: Int) -> [Int] {
        channels.indices.sorted { a, b in
            let sa = score(channels[a], payload: payload)
            let sb = score(channels[b], payload: payload)
            return sa == sb ? a < b : sa > sb
        }
    }

    /// 通道是否声明了足够长度的 **输出**（灯效是写命令；false 时仍可试写，但文案要说明是试写）
    static func declaresCapacity(_ c: Channel, payload: Int) -> Bool {
        c.maxOutput >= payload
    }
}

/// IOReturn 的人话解释：0xE00002E2 这种码必须能看懂，否则用户只知道"失败"
enum IOReturnText {
    /// 一律按无符号 32 位打印，杜绝 0x-1ffffd1e
    static func code(_ r: Int32) -> String {
        String(format: "0x%08X", UInt32(bitPattern: r))
    }

    static func describe(_ r: Int32) -> String {
        switch UInt32(bitPattern: r) {
        case 0xE00002E2: return "权限不足（系统设置 › 隐私与安全性 › 输入监控 勾选 AlienMAC）"
        case 0xE00002C5: return "设备被独占（先退出 AWCC 或其它灯控）"
        case 0xE00002C0: return "设备已不在（可能被拔掉或休眠）"
        case 0xE00002C7: return "接口不支持这次写入"
        case 0xE00002D9: return "接口已被占用"
        case 0: return "成功"
        default: return "未分类错误"
        }
    }

    static func line(_ r: Int32) -> String {
        "\(code(r))（\(describe(r))）"
    }
}

/// 外设「按机身协议试发」用的 12 字节帧
///
/// AWCC 4.x 的外设模块（PID 0x0515 鼠标 / 0x0516 键盘）灯效在 if#2，
/// 而 if#2 上跑的到底是不是机身那套 12 字节链，官方没有文档。
/// 这里按机身 v3 的帧形状组一帧 SETCOLOR，只用于“试一帧看灯变不变”，
/// 不参与任何正常下发路径。
enum PeripheralChassisFrame {
    static let reportID = 2
    static let length = 12

    /// 02 | 03(SETCOLOR) | zone | maskH | maskM | maskL | R G B | 0 0 0
    /// 第 1 字节就是 Report ID（IOHIDDeviceSetReport 同时也要传 reportID=2，与机身链路一致）
    static func setColor(zone: UInt8 = 0x00,
                         mask: UInt32 = 0x7CEF,
                         r: UInt8 = 0x00,
                         g: UInt8 = 0xA0,
                         b: UInt8 = 0xFF) -> [UInt8] {
        [UInt8(reportID), 0x03,
         zone,
         UInt8((mask >> 16) & 0xFF), UInt8((mask >> 8) & 0xFF), UInt8(mask & 0xFF),
         r, g, b, 0x00, 0x00, 0x00]
    }

    static func hex(_ frame: [UInt8]) -> String {
        frame.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}

enum PeripheralLightSender {
    struct Outcome {
        /// 报文已写出（rc == success）；**不代表设备接收**
        var ok: Bool
        var message: String
        /// 实际使用的接口，如 "000C/01 · output 64B"
        var channel: String
        /// 试过的通道（按尝试顺序），便于对照日志
        var tried: [String] = []
        /// 这次是否用上了通道记忆（首次点色为 false，第二次起应为 true）
        var fromMemory: Bool = false
        /// 这次是否命中已验证外设档案（通道是实测结论，不是评分猜的）
        var pinned: Bool = false
    }

    /// 枚举 vid/pid 下的接口并按得分逐个尝试，写一次 report
    /// - Parameters:
    ///   - reportID: 设备要求带 Report ID 时传（鼠标 0x5A 帧固定 0）
    ///   - reportType: 灯效是写命令，绝大多数走 Output；APIv8 键盘的握手走 Feature
    ///   - useMemory: 是否参考偏好里记下的通道（探测时为 false）
    static func send(payload: [UInt8],
                     vid: Int,
                     pid: Int,
                     reportID: Int = 0,
                     reportType: IOHIDReportType = kIOHIDReportTypeOutput,
                     useMemory: Bool = true) -> Outcome {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches: [[String: Any]] = [[
            kIOHIDVendorIDKey: vid,
            kIOHIDProductIDKey: pid
        ]]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        defer {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        }

        // 注意：这里**不调用** IOHIDManagerOpen。只往下写报文时不需要它；
        // 未授权"输入监控"的 App 调它只会拿到 0xE00002E2，把整个下发挡在门口。
        guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, !set.isEmpty else {
            return Outcome(ok: false,
                           message: "没有匹配到 \(String(format: "%04X:%04X", vid, pid))（可能被其它灯控软件占用）",
                           channel: "—")
        }

        let candidates = Array(set).sorted { lhs, rhs in
            // 稳定顺序，避免每次点同一设备选到不同接口
            let l = intProp(lhs, kIOHIDPrimaryUsagePageKey), r = intProp(rhs, kIOHIDPrimaryUsagePageKey)
            if l != r { return l < r }
            return intProp(lhs, kIOHIDPrimaryUsageKey) < intProp(rhs, kIOHIDPrimaryUsageKey)
        }
        let channels = candidates.map { dev in
            LightChannelPlan.Channel(usagePage: intProp(dev, kIOHIDPrimaryUsagePageKey),
                                     usage: intProp(dev, kIOHIDPrimaryUsageKey),
                                     maxInput: intProp(dev, kIOHIDMaxInputReportSizeKey),
                                     maxOutput: intProp(dev, kIOHIDMaxOutputReportSizeKey))
        }
        guard !channels.isEmpty else {
            return Outcome(ok: false, message: "未找到灯控通道", channel: "—")
        }

        let store = ChannelMemory.Store.shared
        let memoryEntry = useMemory ? store.entry(vid: vid, pid: pid) : nil
        var order = ChannelMemory.order(channels: channels, payload: payload.count, entry: memoryEntry)
        // 已验证档案（目前只有 AW558）优先：直接把实测通道提到第一位，失败再退回评分/记忆
        let pinIndex: Int? = {
            guard useMemory,
                  let profile = PeripheralKnownGood.profile(vid: vid, pid: pid),
                  let hit = channels.firstIndex(where: { ChannelMemory.channelKey($0) == profile.channel })
            else { return nil }
            return hit
        }()
        if let pinIndex {
            order = [pinIndex] + order.filter { $0 != pinIndex }
        }

        var tried: [String] = []
        var failures: [String] = []
        var memoryHit = false

        // 按得分（或记忆优先）逐个试，打不开就换下一个：
        // 键盘/鼠标主接口本来就会被系统拒绝，不该拖累真正能用的通道
        for idx in order {
            let device = candidates[idx]
            let channel = channels[idx]
            let channelText = ChannelMemory.channelKey(channel)
            let isMemory = memoryEntry?.channel == channelText
            if isMemory { memoryHit = true }
            tried.append(channelText)

            let devOpen = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
            guard devOpen == kIOReturnSuccess else {
                failures.append("\(channelText) 打不开 \(IOReturnText.code(devOpen))")
                // 记忆里的通道打不开：设备可能换了口，趁早忘掉
                if isMemory { store.forget(vid: vid, pid: pid) }
                continue
            }

            let declares = LightChannelPlan.declaresCapacity(channel, payload: payload.count)
            let buffer = payload
            let result = buffer.withUnsafeBufferPointer { ptr -> IOReturn in
                guard let base = ptr.baseAddress else { return kIOReturnError }
                return IOHIDDeviceSetReport(device, reportType, CFIndex(reportID), base, payload.count)
            }
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))

            if result == kIOReturnSuccess {
                let full = "\(channelText) · output \(payload.count)B"
                let isPinned = (pinIndex == idx)
                let note = declares
                    ? "rc=0（该返回码不可信，请确认灯是否变化）"
                    : "rc=0，但接口只声明 \(channel.maxOutput)/\(channel.maxInput)B，属试写（请确认灯是否变化）"
                store.remember(channel: channelText, channels: channels, vid: vid, pid: pid)
                let pinNote = isPinned ? "（已验证通道，跳过试错）" : ""
                return Outcome(ok: true, message: "已写 \(full)\(pinNote)，\(note)",
                               channel: full, tried: tried, fromMemory: isMemory, pinned: isPinned)
            }
            failures.append("\(channelText) 写入 \(IOReturnText.code(result))")
            if isMemory { store.forget(vid: vid, pid: pid) }
        }

        let head = failures.isEmpty ? "未找到可用通道" : "全部候选都失败"
        return Outcome(ok: false,
                       message: "\(head)：\(failures.joined(separator: "；"))",
                       channel: "—",
                       tried: tried,
                       fromMemory: memoryHit)
    }

    /// 在标准 HID 鼠标接口上监听按键位图（Usage Page 0x01 / Usage 0x02）。
    /// 与厂商通道无关：这是系统里鼠标真正用来上报左右中键的那条路。
    /// - Note: 必须在有 runloop 的线程上调用；界面侧放到后台线程跑，别卡主线程。
    static func watchMouseButtons(seconds: TimeInterval, vid: Int, pid: Int) -> AW558MouseButtonWatch {
        var watch = AW558MouseButtonWatch()
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches: [[String: Any]] = [[
            kIOHIDDeviceUsagePageKey: 0x01,
            kIOHIDDeviceUsageKey: 0x02,
            kIOHIDVendorIDKey: vid,
            kIOHIDProductIDKey: pid
        ]]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        defer {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        }

        guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, !set.isEmpty else {
            return watch
        }
        watch.matchedDevices = set.count

        let box = MouseButtonBox()
        var buffers: [(UnsafeMutablePointer<UInt8>, Int)] = []
        for device in set {
            let open = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
            guard open == kIOReturnSuccess else {
                if watch.openErrorCode.isEmpty {
                    watch.openErrorCode = "\(IOReturnText.code(open))（\(IOReturnText.describe(open))）"
                }
                continue
            }
            let size = 64
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
            buffer.initialize(repeating: 0, count: size)
            buffers.append((buffer, size))
            IOHIDDeviceRegisterInputReportCallback(
                device, buffer, CFIndex(size),
                { context, result, _, _, _, report, length in
                    guard let context, result == kIOReturnSuccess, length >= 1 else { return }
                    let box = Unmanaged<MouseButtonBox>.fromOpaque(context).takeUnretainedValue()
                    box.masks.append(report[0])
                },
                Unmanaged.passUnretained(box).toOpaque())
            IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        }
        watch.openedDevices = buffers.count
        guard !buffers.isEmpty else { return watch }

        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let slice = min(0.05, deadline.timeIntervalSinceNow)
            if slice <= 0 { break }
            CFRunLoopRunInMode(CFRunLoopMode.defaultMode, slice, true)
        }

        for device in set {
            IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        for (buffer, _) in buffers { buffer.deallocate() }

        for mask in box.masks { watch.record(mask) }
        return watch
    }

    /// 按键位图回调的持有者（C 回调拿不到 Swift 闭包，只能用 context 带过去）
    final class MouseButtonBox {
        var masks: [UInt8] = []
    }

    /// 设备是否在总线上：只枚举、不打开、不写字节。
    /// 用来把「没插好」和「插好了但没回话」区分开——后者通常是驱动/AWCC 占着接口。
    static func isPresent(vid: Int, pid: Int) -> Bool {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches: [[String: Any]] = [[
            kIOHIDVendorIDKey: vid,
            kIOHIDProductIDKey: pid
        ]]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        defer {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        }
        if let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, !set.isEmpty {
            return true
        }
        return false
    }

    /// 只读探测：枚举接口、逐个尝试打开、立刻关掉，**不写任何字节**。
    /// 接上新外设（尤其键盘/显示器）时先看清哪个接口放行，再去比对帧。
    static func probe(vid: Int, pid: Int) -> String {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches: [[String: Any]] = [[
            kIOHIDVendorIDKey: vid,
            kIOHIDProductIDKey: pid
        ]]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        defer {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        }

        guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, !set.isEmpty else {
            return "没有匹配到 \(String(format: "%04X:%04X", vid, pid))"
        }

        let candidates = Array(set).sorted { lhs, rhs in
            let l = intProp(lhs, kIOHIDPrimaryUsagePageKey), r = intProp(rhs, kIOHIDPrimaryUsagePageKey)
            if l != r { return l < r }
            return intProp(lhs, kIOHIDPrimaryUsageKey) < intProp(rhs, kIOHIDPrimaryUsageKey)
        }

        var parts: [String] = []
        for device in candidates {
            let page = intProp(device, kIOHIDPrimaryUsagePageKey)
            let usage = intProp(device, kIOHIDPrimaryUsageKey)
            let channelText = String(format: "%04X/%02X", page, usage)
            let inputB = intProp(device, kIOHIDMaxInputReportSizeKey)
            let outputB = intProp(device, kIOHIDMaxOutputReportSizeKey)
            let featureB = intProp(device, kIOHIDMaxFeatureReportSizeKey)

            let open = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))

            let state = open == kIOReturnSuccess
                ? "可打开"
                : "打不开 \(IOReturnText.code(open))（\(IOReturnText.describe(open))）"
            parts.append("\(channelText) in \(inputB) / out \(outputB) / feature \(featureB)：\(state)")
        }
        return parts.joined(separator: "；")
    }

    /// 按机身 12 字节协议试发一帧（外设 if#2 专用实验路径）
    /// - Returns: 与普通下发同样的回执结构；成功只代表报文写出，不代表设备接收
    static func sendChassisFrame(vid: Int, pid: Int, frame: [UInt8] = PeripheralChassisFrame.setColor()) -> Outcome {
        send(payload: frame, vid: vid, pid: pid,
             reportID: PeripheralChassisFrame.reportID,
             reportType: kIOHIDReportTypeOutput)
    }

    /// 只读请求：先写一帧请求，再把输入报告读回来（读按键状态、传感器参数用）
    /// - Note: 读输入报告需要「输入监控」权限；未授权时返回权限错误，调用方按只读失败处理即可
    struct ReadOutcome {
        var ok: Bool
        var bytes: [UInt8]?
        var message: String
    }

    /// 输入报告回调的持有者（回调是 C 函数指针，拿不到 Swift 闭包，只能靠 context 带过去）
    final class InterruptReportBox {
        let accept: ([UInt8]) -> Bool
        var result: [UInt8]?

        init(accept: @escaping ([UInt8]) -> Bool) {
            self.accept = accept
        }
    }

    static func read(payload: [UInt8],
                     vid: Int,
                     pid: Int,
                     reportID: Int = 0,
                     length: Int = 65,
                     attempts: Int = 10) -> ReadOutcome {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches: [[String: Any]] = [[kIOHIDVendorIDKey: vid, kIOHIDProductIDKey: pid]]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        defer {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        }
        guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, !set.isEmpty else {
            return ReadOutcome(ok: false, bytes: nil,
                               message: "没有匹配到 \(String(format: "%04X:%04X", vid, pid))")
        }

        // 优先消费控制接口 0x0C/0x01（AW558 实测灯控/命令都走这里）
        let candidates = Array(set).sorted { lhs, rhs in
            let lp = intProp(lhs, kIOHIDPrimaryUsagePageKey), rp = intProp(rhs, kIOHIDPrimaryUsagePageKey)
            let lPref = (lp == 0x0C) ? 0 : 1, rPref = (rp == 0x0C) ? 0 : 1
            if lPref != rPref { return lPref < rPref }
            if lp != rp { return lp < rp }
            return intProp(lhs, kIOHIDPrimaryUsageKey) < intProp(rhs, kIOHIDPrimaryUsageKey)
        }

        var lastError: String = "未找到可读接口"
        for device in candidates {
            let channelText = String(format: "%04X/%02X",
                                     intProp(device, kIOHIDPrimaryUsagePageKey),
                                     intProp(device, kIOHIDPrimaryUsageKey))
            let open = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
            guard open == kIOReturnSuccess else {
                lastError = "\(channelText) 打不开 \(IOReturnText.code(open))（\(IOReturnText.describe(open))）"
                continue
            }
            defer { IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone)) }

            let writeResult = payload.withUnsafeBufferPointer { ptr -> IOReturn in
                guard let base = ptr.baseAddress else { return kIOReturnError }
                return IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(reportID), base, payload.count)
            }
            guard writeResult == kIOReturnSuccess else {
                lastError = "\(channelText) 请求写出失败 \(IOReturnText.code(writeResult))"
                continue
            }

            for _ in 0..<max(attempts, 1) {
                var buffer = [UInt8](repeating: 0, count: length)
                var outLength = CFIndex(length)
                let readResult = buffer.withUnsafeMutableBufferPointer { ptr -> IOReturn in
                    guard let base = ptr.baseAddress else { return kIOReturnError }
                    return IOHIDDeviceGetReport(device, kIOHIDReportTypeInput, CFIndex(reportID), base, &outLength)
                }
                if readResult == kIOReturnSuccess, outLength > 0 {
                    return ReadOutcome(ok: true, bytes: Array(buffer.prefix(outLength)),
                                       message: "\(channelText) 读回 \(outLength)B")
                }
                lastError = "\(channelText) 读失败 \(IOReturnText.code(readResult))（\(IOReturnText.describe(readResult))）"
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        return ReadOutcome(ok: false, bytes: nil, message: lastError)
    }

    /// 中断读回：AWCC 在 Windows 侧是对输入管道 ReadFile，macOS 上对应的不是
    /// `IOHIDDeviceGetReport(kIOHIDReportTypeInput)`（那个只拿 Feature/缓存，读不到中断 IN），
    /// 必须注册输入报告回调再跑 runloop。轮询节奏对齐 Guldan 驱动：200 次 × 10 ms。
    ///
    /// - Parameters:
    ///   - accept: 收到一帧就交给它判断是不是要的那条应答（按 cmd/sub 匹配）；返回 false 继续等
    /// - Returns: 命中即为 ok=true，bytes 是原始回包（可能带 report id）
    static func readInterrupt(payload: [UInt8],
                              vid: Int,
                              pid: Int,
                              reportID: Int = 0,
                              bufferLength: Int = 65,
                              maxPolls: Int = 200,
                              interval: TimeInterval = 0.01,
                              accept: @escaping ([UInt8]) -> Bool = { _ in true }) -> ReadOutcome {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches: [[String: Any]] = [[kIOHIDVendorIDKey: vid, kIOHIDProductIDKey: pid]]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        defer {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        }
        guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, !set.isEmpty else {
            return ReadOutcome(ok: false, bytes: nil,
                               message: "没有匹配到 \(String(format: "%04X:%04X", vid, pid))")
        }

        // 命令通道固定是 0x0C/0x01；把它排到最前
        let candidates = Array(set).sorted { lhs, rhs in
            let lp = intProp(lhs, kIOHIDPrimaryUsagePageKey), rp = intProp(rhs, kIOHIDPrimaryUsagePageKey)
            let lPref = (lp == 0x0C) ? 0 : 1, rPref = (rp == 0x0C) ? 0 : 1
            if lPref != rPref { return lPref < rPref }
            return intProp(lhs, kIOHIDMaxInputReportSizeKey) > intProp(rhs, kIOHIDMaxInputReportSizeKey)
        }

        var lastError = "未找到可读接口"
        for device in candidates {
            let channelText = String(format: "%04X/%02X",
                                     intProp(device, kIOHIDPrimaryUsagePageKey),
                                     intProp(device, kIOHIDPrimaryUsageKey))

            let open = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
            guard open == kIOReturnSuccess else {
                lastError = "\(channelText) 打不开 \(IOReturnText.code(open))（\(IOReturnText.describe(open))）"
                continue
            }

            let box = InterruptReportBox(accept: accept)
            let bufferSize = max(bufferLength, 64)
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
            buffer.initialize(repeating: 0, count: bufferSize)

            IOHIDDeviceRegisterInputReportCallback(
                device, buffer, CFIndex(bufferSize),
                { context, result, _, _, _, report, length in
                    guard let context, result == kIOReturnSuccess, length > 0 else { return }
                    let box = Unmanaged<InterruptReportBox>.fromOpaque(context).takeUnretainedValue()
                    guard box.result == nil else { return }
                    let bytes = Array(UnsafeBufferPointer(start: report, count: Int(length)))
                    if box.accept(bytes) { box.result = bytes }
                },
                Unmanaged.passUnretained(box).toOpaque())
            IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

            defer {
                IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
                IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
            }

            // 先把请求写出去（请求帧和灯效帧同一条 output 通道）
            let writeResult = payload.withUnsafeBufferPointer { ptr -> IOReturn in
                guard let base = ptr.baseAddress else { return kIOReturnError }
                return IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(reportID), base, payload.count)
            }
            guard writeResult == kIOReturnSuccess else {
                lastError = "\(channelText) 请求写出失败 \(IOReturnText.code(writeResult))"
                continue
            }

            let deadline = Date().addingTimeInterval(Double(max(maxPolls, 1)) * interval)
            while Date() < deadline, box.result == nil {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(interval))
            }

            if let bytes = box.result {
                return ReadOutcome(ok: true, bytes: bytes,
                                   message: "\(channelText) 中断读回 \(bytes.count)B")
            }
            lastError = "\(channelText) \(maxPolls) 次轮询（每次 10 ms）内没有收到匹配的输入报告"
        }
        return ReadOutcome(ok: false, bytes: nil, message: lastError)
    }

    /// 清掉某设备的通道记忆（用户手动重置时用）
    static func forgetChannel(vid: Int, pid: Int) {
        ChannelMemory.Store.shared.forget(vid: vid, pid: pid)
    }

    private static func intProp(_ dev: IOHIDDevice, _ key: String) -> Int {
        (IOHIDDeviceGetProperty(dev, key as CFString) as? Int) ?? 0
    }
}
