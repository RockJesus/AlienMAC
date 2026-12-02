//
//  AlienFXHIDManager.swift
//  AlienMAC
//
//  基于 IOKit HID Manager 的用户态 USB HID 通信层
//  协议参考: T-Troll/alienfx-tools APIv3 实现
//  无需 kext、无需关闭 SIP，纯用户态访问
//

import Foundation
import IOKit
import IOKit.hid

/// HID 通信管理器，负责设备发现、连接和原始字节收发
final class AlienFXHIDManager {

    static let shared = AlienFXHIDManager()

    // MARK: - 状态

    /// 是否已连接到 AlienFX 设备
    private(set) var isConnected: Bool = false {
        didSet { connectionCallback?(isConnected) }
    }

    /// 连接状态变化回调
    var connectionCallback: ((Bool) -> Void)?

    /// 调试日志回调
    var logCallback: ((String) -> Void)?

    /// 已发现的 AlienFX 设备信息
    struct DeviceInfo {
        var productName: String
        var vendorID: UInt32
        var productID: UInt32
        var outputReportSize: Int
        var proto: AlienFXProtocol
        var model: AlienwareModel
    }

    private(set) var deviceInfo: DeviceInfo? {
        didSet { deviceInfoCallback?(deviceInfo) }
    }

    var deviceInfoCallback: ((DeviceInfo?) -> Void)?

    /// 本机亮度下限（AWCC 机型能力里的 MinimumBrightness，17 R4 是 20，14/17/18 与 M 系列是 50，桌面机常为 100 不可调）
    var minBrightness: Int = 20

    /// 手动指定的机型（nil = 自动识别）
    var manualModelID: String? {
        didSet { reidentify() }
    }

    /// 控制器固件版本（GET_VERSION 读回；读不到保持 nil，不编假值）
    private(set) var firmwareVersion: String? {
        didSet { firmwareCallback?(firmwareVersion) }
    }

    /// 固件版本变化回调
    var firmwareCallback: ((String?) -> Void)?

    /// 设备自报的型号短码（DataID 3 = MODEL_NAME；解析出来的是 F17S / Alienware17R4 这类）
    private(set) var boardModelCode: String? {
        didSet { boardModelCallback?(boardModelCode) }
    }

    /// 板载型号变化回调
    var boardModelCallback: ((String?) -> Void)?

    /// 状态读回失败一次后就别再每帧重试，退回定时等待
    private var statusReadbackBroken = false

    // MARK: - 私有属性

    private var manager: IOHIDManager?
    private var device: IOHIDDevice?
    private var chain: UInt8 = 1
    private let stateLock = NSLock()
    private var _inTransaction = false

    /// 事务状态：所有写入都在串行队列内完成，这里再加锁，避免外部线程读取时撕裂
    private var inTransaction: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _inTransaction }
        set { stateLock.lock(); _inTransaction = newValue; stateLock.unlock() }
    }
    private let sendQueue = DispatchQueue(label: "com.alienfx.hid.send", qos: .userInitiated)

    // MARK: - 初始化

    private init() {
        setupManager()
    }

    deinit {
        if let manager = manager {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
    }

    // MARK: - 设备管理

    private func setupManager() {
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))

        guard let manager = manager else {
            log("Failed to create HID Manager")
            return
        }

        // 只按厂商匹配，具体型号与协议在设备接入时按产品名 / 报文长度判定
        let matchingDict: [String: Any] = [
            kIOHIDVendorIDKey: AlienFXDeviceID.vendorID
        ]
        IOHIDManagerSetDeviceMatching(manager, matchingDict as CFDictionary)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            guard let context = context else { return }
            let `self` = Unmanaged<AlienFXHIDManager>.fromOpaque(context).takeUnretainedValue()
            self.handleDeviceConnected(device)
        }, context)

        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, _ in
            guard let context = context else { return }
            let `self` = Unmanaged<AlienFXHIDManager>.fromOpaque(context).takeUnretainedValue()
            self.handleDeviceRemoved()
        }, context)

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)

        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if result != kIOReturnSuccess {
            log("IOHIDManagerOpen failed: \(result)")
        } else {
            log("HID Manager started, scanning Alienware lighting devices (VID:0x\(String(AlienFXDeviceID.vendorID, radix: 16)), 任意 PID)")
        }
    }

    private func handleDeviceConnected(_ deviceRef: IOHIDDevice) {
        let name = IOHIDDeviceGetProperty(deviceRef, kIOHIDProductKey as CFString) as? String ?? "Unknown"
        let vid = IOHIDDeviceGetProperty(deviceRef, kIOHIDVendorIDKey as CFString) as? UInt32 ?? 0
        let pid = IOHIDDeviceGetProperty(deviceRef, kIOHIDProductIDKey as CFString) as? UInt32 ?? 0
        let reportSize = IOHIDDeviceGetProperty(deviceRef, kIOHIDMaxOutputReportSizeKey as CFString) as? Int
            ?? IOHIDDeviceGetProperty(deviceRef, "MaxOutputReportSize" as CFString) as? Int
            ?? 0

        // 同一厂商下可能挂鼠标 / 键盘等外设，先按报文长度与产品名筛掉不是灯控的设备
        let looksLikeLighting = reportSize == 12 || reportSize == 34
            || name.lowercased().contains("alienfx")
            || name.lowercased().contains("aw-elc")
            || name.lowercased().contains("alienware")
        guard looksLikeLighting else {
            log("跳过非灯控设备: \(name) [PID:0x\(String(pid, radix: 16)) Report:\(reportSize)]")
            return
        }

        // 0x515 鼠标 / 0x516 键盘：灯效在 if#2、板载存储在 if#3，归外设面板管，
        // 不能被当成机身控制器抢过来（它们的产品名里也带 Alienware）
        if AlienChassisPIDs.isPeripheral(pid: Int(pid)) {
            let kind = AlienChassisPIDs.info(pid: Int(pid))?.kind.rawValue ?? "外设"
            log("跳过外设 PID 0x\(String(pid, radix: 16))（\(kind)，灯效走 if#2，交给外设面板）")
            return
        }

        device = deviceRef
        // 读回报（GET_STATUS / GET_VERSION / MODEL_NAME）需要设备处于打开状态；
        // 独占标志不传，系统输入不受影响。打不开只记一行，写路径照旧尝试。
        let openRC = IOHIDDeviceOpen(deviceRef, IOOptionBits(kIOHIDOptionsTypeNone))
        if openRC != kIOReturnSuccess {
            log("IOHIDDeviceOpen 返回 \(IOReturnText.line(openRC))，读写按尽力而为尝试")
        }
        isConnected = true
        inTransaction = false
        chain = 1

        let proto = Self.protocolForReport(size: reportSize, vendorID: Int(vid))
        var model = AlienwareCatalog.match(productName: name, productID: pid)
            ?? AlienwareCatalog.chassisFallback(productName: name, productID: pid, protocol: proto)
            ?? AlienwareCatalog.placeholder(productName: name)
        if let manual = manualModelID,
           let picked = AlienwareCatalog.models.first(where: { $0.id == manual }) {
            model = picked
        }
        deviceInfo = DeviceInfo(productName: name, vendorID: vid, productID: pid,
                                outputReportSize: reportSize, proto: proto, model: model)
        log("Device connected: \(name) [VID:0x\(String(vid, radix: 16)) PID:0x\(String(pid, radix: 16)) Report:\(reportSize)] → \(model.name) / \(proto.rawValue)")
        if let module = AlienChassisPIDs.info(pid: Int(pid)) {
            log("PID 模块：\(module.summary)\(module.note.isEmpty ? "" : "（\(module.note)）")")
        } else if vid == 0x187C {
            log(AlienChassisPIDs.fallbackNote(vendorID: Int(vid), productID: Int(pid)))
        }

        // 设备跑完 AWCC 的初始化序列后才认实时颜色；没有该资源时按普通模式直连
        if !AWCCDeviceInit.shared.isEmpty {
            Thread.sleep(forTimeInterval: 0.2)
            replayDeviceInit(includingColor: false) { sent in
                self.log("设备就绪握手已下发 \(sent)/\(AWCCDeviceInit.shared.handshakeCount) 帧（跳过 \(AWCCDeviceInit.shared.count - AWCCDeviceInit.shared.handshakeCount) 个配色帧，设备当前灯光保持不变）")
            }
        } else {
            log("未附带设备就绪序列（awcc-device-init.json 缺失），按普通模式连接")
        }

        // 握手之后读一次固件版本：以后"灯不对"第一句就能核对版本
        sendQueue.async { [weak self] in
            self?.probeFirmwareVersion()
        }

        // 再读一次板载型号名：比 ProductName 可靠，能直接对上 AWCC 的机型资源
        sendQueue.async { [weak self] in
            guard let self else { return }
            if self.probeBoardModelName() {
                self.log("板载型号：\(self.boardModelCode ?? "—")")
            }
        }
    }

    /// 按 MaxOutputReportSize + VID 判定协议族（规则来自 FXProtocolCatalog.detect）
    ///
    /// 65 字节并不等于 v8：v6/v7 也是 65 字节，必须再按 VID 区分
    /// （0x0424 显示器 / 0x0461 鼠标 / 0x04F2 外置键盘）。
    private static func protocolForReport(size: Int, vendorID: Int) -> AlienFXProtocol {
        switch FXProtocol.detect(packetLengthWithReportID: size, vendorID: vendorID) {
        case .v2:  return .apiV2
        case .v3:  return .apiV3
        case .v4:  return .apiV4
        case .v5:  return .apiV5
        case .v6, .v7: return .unknown   // AlienFXProtocol 没有 v6/v7，按“未接入”处理
        case .v8:  return .apiV8
        case .acpi: return .unknown
        case .unknown: return .unknown
        }
    }

    /// 手动切换机型 / 重新识别
    func reidentify() {
        guard let info = deviceInfo else { return }
        var model = AlienwareCatalog.match(productName: info.productName, productID: info.productID)
            ?? AlienwareCatalog.chassisFallback(productName: info.productName, productID: info.productID, protocol: info.proto)
            ?? AlienwareCatalog.placeholder(productName: info.productName)
        if let manual = manualModelID,
           let picked = AlienwareCatalog.models.first(where: { $0.id == manual }) {
            model = picked
        }
        deviceInfo = DeviceInfo(productName: info.productName, vendorID: info.vendorID,
                                productID: info.productID, outputReportSize: info.outputReportSize,
                                proto: info.proto, model: model)
        log("机型切换为: \(model.name)")
    }

    private func handleDeviceRemoved() {
        if let device {
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        device = nil
        deviceInfo = nil
        firmwareVersion = nil
        boardModelCode = nil
        statusReadbackBroken = false
        isConnected = false
        inTransaction = false
        log("Device disconnected")
    }

    func rescan() {
        guard let manager = manager else { return }
        IOHIDManagerSetDeviceMatching(manager, nil)
        let matchingDict: [String: Any] = [
            kIOHIDVendorIDKey: AlienFXDeviceID.vendorID
        ]
        IOHIDManagerSetDeviceMatching(manager, matchingDict as CFDictionary)
        reidentify()
    }

    // MARK: - 底层发送

    /// 发送 HID Output Report（同步，在调用线程执行）
    /// APIv3 报告总长 12 字节：[ReportID] + [11 字节数据]
    @discardableResult
    private func sendRaw(data: [UInt8], logTX: Bool = true) -> Bool {
        guard isConnected, let device = device else {
            log("Send failed: no device connected")
            return false
        }
        PerfProbe.shared.hit("hidSend")
        guard deviceInfo?.proto.supportsControl ?? true else {
            log("当前机型协议 \((deviceInfo?.proto.rawValue ?? "未知")) 暂未接入，已跳过下发")
            return false
        }

        // 构造完整报告：Report ID + 数据，补齐到 12 字节
        var report = [AlienFXDeviceID.reportID] + data
        while report.count < AlienFXDeviceID.reportLength {
            report.append(0x00)
        }
        if report.count > AlienFXDeviceID.reportLength {
            report = Array(report.prefix(AlienFXDeviceID.reportLength))
        }

        let result = IOHIDDeviceSetReport(
            device,
            kIOHIDReportTypeOutput,
            CFIndex(AlienFXDeviceID.reportID),
            report,
            report.count
        )

        if result != kIOReturnSuccess {
            log("IOHIDDeviceSetReport failed: 0x\(String(result, radix: 16))")
            return false
        }

        if logTX {
            log("TX: \(report.map { String(format: "%02X", $0) }.joined(separator: " "))")
        }
        return true
    }

    // MARK: - 状态与固件读回（v2.8.3）

    /// 读一次 12 字节 input report（首字节是状态码，或 GET_VERSION 的版本串）
    private func readInputReport(reportID: Int = Int(AlienFXDeviceID.reportID),
                                 noteFailure: Bool = true) -> [UInt8]? {
        guard isConnected, let device = device else { return nil }
        var buf = [UInt8](repeating: 0, count: AlienFXDeviceID.reportLength)
        var len = buf.count
        let rc = buf.withUnsafeMutableBufferPointer { ptr -> IOReturn in
            guard let base = ptr.baseAddress else { return kIOReturnError }
            return IOHIDDeviceGetReport(device, kIOHIDReportTypeInput, CFIndex(reportID), base, &len)
        }
        guard rc == kIOReturnSuccess, len >= 1 else {
            if !statusReadbackBroken {
                statusReadbackBroken = true
                if noteFailure {
                    log("状态读回不可用（\(IOReturnText.line(rc))），后续退回定时等待")
                }
            }
            return nil
        }
        return buf
    }

    /// 读板载型号名（DataID 3 = MODEL_NAME）
    ///
    /// 协议文档只给了 DataID 语义，没给 READ 的返回形状，所以按两条路各试一次：
    /// ① 直接 `02 0A 03`（READ 命令）；
    /// ② 按读存档走：`02 08 03` 写会话 → 读回 → `02 09 00` 结束。
    /// 两条都读不出可打印 ASCII 就当读不到，只记一行原始字节，不改动任何判断。
    /// - Returns: 是否拿到了能对上型号表的短码
    @discardableResult
    private func probeBoardModelName() -> Bool {
        guard isConnected else { return false }

        var raw: String?
        _ = sendRaw(data: [0x0A, 0x03], logTX: false)
        Thread.sleep(forTimeInterval: 0.02)
        if let buf = readInputReport(noteFailure: false) {
            raw = AWCCModelCodes.ascii(fromReport: buf)
        }

        if raw == nil {
            _ = sendRaw(data: [0x08, 0x03], logTX: false)
            Thread.sleep(forTimeInterval: 0.02)
            if let buf = readInputReport(noteFailure: false) {
                raw = AWCCModelCodes.ascii(fromReport: buf)
            }
            _ = sendRaw(data: [0x09, 0x00], logTX: false)
        }

        guard let text = raw else { return false }
        if let code = AWCCModelCodes.code(in: text) {
            boardModelCode = code
            return true
        }
        log("板载型号读回不像已知型号串：\(String(text.prefix(24)))")
        return false
    }

    /// 发一次 GET_STATUS 并读回状态码；nil = 读不到（0x00 也按读不到处理）
    func readDeviceStatus() -> UInt8? {
        guard isConnected, !statusReadbackBroken else { return nil }
        // 轮询用的查询不写 TX 日志：等 2 秒最多上百次，会把日志刷满
        _ = sendRaw(data: AWCCWire.statusQuery, logTX: false)
        Thread.sleep(forTimeInterval: 0.01)
        guard let buf = readInputReport(), buf[0] != 0 else { return nil }
        return buf[0]
    }

    /// 轮询到 Ready（最多 FXReadyPolicy.timeout）。返回 .proceed 时调用方按定时等待继续，
    /// 也就是说这一层只增加信息，永远不会把下发本身挡在门外。
    @discardableResult
    func waitForReady() -> FXReadyDecision {
        guard isConnected else { return .proceed("未连接，跳过状态轮询") }
        if statusReadbackBroken { return .proceed("状态读回不可用，按定时等待继续") }

        let began = CFAbsoluteTimeGetCurrent()
        var last: UInt8?
        while true {
            let elapsed = CFAbsoluteTimeGetCurrent() - began
            let raw = readDeviceStatus()
            last = raw ?? last
            switch FXReadyPolicy.decide(raw: raw, elapsed: elapsed) {
            case .ready:
                if elapsed > 0.05 { log(FXReadyPolicy.readySummary(waited: elapsed)) }
                return .ready
            case .wait:
                Thread.sleep(forTimeInterval: FXReadyPolicy.interval)
                continue
            case .proceed(let note):
                let tail = last.map { "（最后一次读到 \(FXDeviceStatus.describe($0))）" } ?? ""
                log(note + tail)
                return .proceed(note)
            }
        }
    }

    /// 读固件版本（GET_VERSION，命令 0x0B）：成功就记下来并写日志，读不到保持 nil
    @discardableResult
    func probeFirmwareVersion() -> String? {
        guard isConnected else { return nil }
        _ = sendRaw(data: [0x0B, 0x00], logTX: false)
        Thread.sleep(forTimeInterval: 0.02)
        guard let buf = readInputReport() else {
            log("固件版本读回失败（状态通道不可用）")
            return nil
        }
        // 文档说前 8 字节是版本串；真机上有的固件把版本串放在 report ID 之后，两种都试
        guard let version = FXFirmwareVersion.decode(buf) ?? FXFirmwareVersion.decode(Array(buf.dropFirst())) else {
            let head = buf.prefix(8).map { String(format: "%02X", $0) }.joined(separator: " ")
            log("固件版本读回内容不像版本串：\(head)")
            return nil
        }
        firmwareVersion = version
        log("控制器固件 \(version)")
        return version
    }

    /// 在串行队列中发送命令（带防崩溃延时）
    /// 按报文自带的 transport 下发 v4 / v8 帧（与 Mock 共用 FXSceneBuilder 的输出）
    ///
    /// - v4：33 字节，无 Report ID，OUTPUT report（ReportID 传 0）
    /// - v8：65 字节，Report ID 0x01；SET_FEATURE 先握手，WRITE 才是数据
    @discardableResult
    /// 单帧下发。返回码、耗时、原始报文都会落到 diagnostics 的流水里，方便没有抓包条件的机型对账。
    func send(packet: FXPacket, attempt: Int = 1) -> Bool {
        guard isConnected, let device = device else {
            log("Send failed: no device connected")
            return false
        }
        let proto = deviceInfo?.proto ?? .unknown

        let reportType: IOHIDReportType
        let reportID: CFIndex
        let expected: Int
        switch packet.transport {
        case .setReport:
            guard proto == .apiV4 else {
                log("v4 帧不属于当前协议 \(proto.rawValue)，已跳过")
                FXAuditLog.record(proto: proto.rawValue, transport: packet.transport.rawValue,
                                  reportID: 0, length: packet.payload.count, result: nil,
                                  elapsedMS: 0, payload: packet.payload, attempt: attempt)
                return false
            }
            reportType = kIOHIDReportTypeOutput
            reportID = 0
            expected = FXv4Codec.payloadLength
        case .setFeature:
            guard proto == .apiV8 else {
                log("v8 SET_FEATURE 不属于当前协议 \(proto.rawValue)，已跳过")
                FXAuditLog.record(proto: proto.rawValue, transport: packet.transport.rawValue,
                                  reportID: Int(FXv8Codec.reportID), length: packet.payload.count,
                                  result: nil, elapsedMS: 0, payload: packet.payload, attempt: attempt)
                return false
            }
            reportType = kIOHIDReportTypeFeature
            reportID = CFIndex(FXv8Codec.reportID)
            expected = FXv8Codec.payloadLength
        case .write:
            guard proto == .apiV8 else {
                log("v8 WRITE 不属于当前协议 \(proto.rawValue)，已跳过")
                FXAuditLog.record(proto: proto.rawValue, transport: packet.transport.rawValue,
                                  reportID: Int(FXv8Codec.reportID), length: packet.payload.count,
                                  result: nil, elapsedMS: 0, payload: packet.payload, attempt: attempt)
                return false
            }
            reportType = kIOHIDReportTypeOutput
            reportID = CFIndex(FXv8Codec.reportID)
            expected = FXv8Codec.payloadLength
        }

        guard packet.payload.count == expected else {
            log("帧长度异常：\(packet.payload.count) 字节，期望 \(expected)")
            FXAuditLog.record(proto: proto.rawValue, transport: packet.transport.rawValue,
                              reportID: Int(reportID), length: packet.payload.count, result: nil,
                              elapsedMS: 0, payload: packet.payload, attempt: attempt)
            return false
        }

        let began = CFAbsoluteTimeGetCurrent()
        let result = IOHIDDeviceSetReport(device, reportType, reportID, packet.payload, packet.payload.count)
        let elapsed = (CFAbsoluteTimeGetCurrent() - began) * 1000

        FXAuditLog.record(proto: proto.rawValue, transport: packet.transport.rawValue,
                          reportID: Int(reportID), length: packet.payload.count, result: result,
                          elapsedMS: elapsed, payload: packet.payload, attempt: attempt)

        guard result == kIOReturnSuccess else {
            log("IOHIDDeviceSetReport(\(packet.transport.rawValue)) failed: 0x\(String(result, radix: 16))")
            return false
        }
        log("TX \(packet.transport.rawValue): \(packet.hex)")
        return true
    }

    /// 一次场景下发的结果：除了成功/失败，还要留下重发次数和耗时，
    /// 真机上“第几帧开始出问题”要靠这些数字判断。
    struct SceneResult {
        var total: Int = 0
        var sent: Int = 0
        var retried: Int = 0
        var failed: Int = 0
        var elapsed: TimeInterval = 0

        var successRate: Double {
            total == 0 ? 0 : Double(sent) / Double(total)
        }

        var summary: String {
            "下发 \(sent)/\(total) 帧" +
            (retried > 0 ? "（重发 \(retried) 次）" : "") +
            (failed > 0 ? "（失败 \(failed) 帧）" : "") +
            String(format: " · 成功率 %.0f%% · 用时 %.0fms", successRate * 100, elapsed * 1000)
        }
    }

    /// 顺序下发一串帧。失败帧默认重发一次——v4/v8 都没有 ACK，偶发 IO 抖动只能靠重发兜。
    @discardableResult
    func sendScene(_ packets: [FXPacket], gap: TimeInterval = 0.004, retryFailedOnce: Bool = true) -> SceneResult {
        var result = SceneResult(total: packets.count)
        let began = CFAbsoluteTimeGetCurrent()
        for packet in packets {
            if send(packet: packet) {
                result.sent += 1
            } else if retryFailedOnce {
                result.retried += 1
                Thread.sleep(forTimeInterval: max(gap, 0.004))
                if send(packet: packet, attempt: 2) {
                    result.sent += 1
                } else {
                    result.failed += 1
                }
            } else {
                result.failed += 1
            }
            Thread.sleep(forTimeInterval: gap)
        }
        result.elapsed = CFAbsoluteTimeGetCurrent() - began
        return result
    }

    private func sendAsync(data: [UInt8], delay: TimeInterval = 0.03, completion: ((Bool) -> Void)? = nil) {
        sendQueue.async { [weak self] in
            guard let self = self else { return }
            let success = self.sendRaw(data: data)
            if delay > 0 {
                Thread.sleep(forTimeInterval: delay)
            }
            DispatchQueue.main.async {
                completion?(success)
            }
        }
    }

    // MARK: - 写会话（AWCC 真实协议）

    /// 收尾：`02 08 <DataID>` → `02 04 00` → `02 09 00` → `02 05 00`
    @discardableResult
    private func closeWireSession(_ dataID: UInt8 = AWCCWire.realtimeDataID, persistSlot: Bool = true) -> Bool {
        var ok = true
        if !sendRaw(data: AWCCWire.writeFinished(dataID)) { ok = false }
        Thread.sleep(forTimeInterval: 0.02)
        if !sendRaw(data: AWCCWire.latch) { ok = false }
        Thread.sleep(forTimeInterval: 0.02)
        // persistSlot = false：测试帧只上屏、不写进存储槽，避免设备关会话后按存储槽重画把测试帧顶掉
        if persistSlot {
            if !sendRaw(data: AWCCWire.saveSlot) { ok = false }
            Thread.sleep(forTimeInterval: 0.03)
        }
        if !sendRaw(data: AWCCWire.commit) { ok = false }
        inTransaction = false
        return ok
    }

    /// 打开写会话：复位 → 状态查询 → `02 08 <DataID>`
    @discardableResult
    private func openWireSession(_ dataID: UInt8 = AWCCWire.realtimeDataID) -> Bool {
        var ok = true
        if !sendRaw(data: AWCCWire.reset) { ok = false }
        // v2.8.3：按 GET_STATUS 码表轮询到 Ready（最多 2 s）；读不通就退回原来的 80 ms 定时等待
        if case .proceed = waitForReady() {
            Thread.sleep(forTimeInterval: 0.08)
        }
        if !sendRaw(data: AWCCWire.writeStart(dataID)) { ok = false }
        Thread.sleep(forTimeInterval: 0.02)
        inTransaction = true
        return ok
    }

    /// 重放设备就绪序列（AWCC 启动那 134 帧）
    func replayDeviceInit(gap: TimeInterval = 0.02,
                          includingColor: Bool = true,
                          completion: ((Int) -> Void)? = nil) {
        let seq = AWCCDeviceInit.shared
        guard !seq.isEmpty else {
            log("设备就绪序列为空，跳过")
            completion?(0)
            return
        }
        sendQueue.async { [weak self] in
            guard let self = self else { return }
            let sent = seq.replay(send: { self.sendRaw(data: $0) }, gap: gap, includingColor: includingColor)
            DispatchQueue.main.async { completion?(sent) }
        }
    }

    // MARK: - 事务控制

    /// 开始事务：重置控制器，等待就绪
    func beginTransaction(completion: ((Bool) -> Void)? = nil) {
        sendQueue.async { [weak self] in
            guard let self = self else { return }
            self.chain = 1
            // 复位 + 查状态
            let ok = self.sendRaw(data: AWCCWire.reset)
            if ok {
                self.inTransaction = true
                // v2.8.3：先按状态码等 Ready；读不通时退回原来的定时等待
                if case .proceed = self.waitForReady() {
                    Thread.sleep(forTimeInterval: 0.08)
                }
            }
            DispatchQueue.main.async {
                completion?(ok)
            }
        }
    }

    /// 结束事务：发送 UPDATE 命令使所有设置生效
    func endTransaction(completion: ((Bool) -> Void)? = nil) {
        sendQueue.async { [weak self] in
            guard let self = self else { return }
            // 提交: 02 05 00
            let ok = self.sendRaw(data: AWCCWire.commit)
            self.inTransaction = false
            Thread.sleep(forTimeInterval: 0.03)
            DispatchQueue.main.async {
                completion?(ok)
            }
        }
    }

    // MARK: - 高层命令

    /// 设置灯区颜色和效果（AWCC 写会话：一次会话里下发全部颜色帧）
    ///
    /// 只要有一盏灯，就必须走完整会话，缺环设备不执行：
    ///   02 07 04 复位 → 02 06 00 查状态 → 02 08 01 写开始 → [02 0E 00 tempo] → 逐灯 02 03 帧
    ///   → 02 08 01 → 02 04 00 → 02 09 00 → 02 05 00 提交
    func setZones(_ zones: LightZone, effect: LightEffect, color1: RGBColor, color2: RGBColor? = nil, tempo: UInt16 = 2000, completion: ((Bool) -> Void)? = nil) {
        let targets = LightZone.orderedHardware.filter { zones.contains($0) }
        guard !targets.isEmpty else {
            completion?(false)
            return
        }

        sendQueue.async { [weak self] in
            guard let self = self else { return }
            var allOk = self.openWireSession()
            // 与 AWCC 实机报文一致：亮度/速度前置帧 → 46ms 空档 → 逐区颜色 + 立即提交
            if !self.sendRaw(data: [0x0E, 0x00, 0x64,
                                    UInt8(tempo & 0xFF), UInt8((tempo >> 8) & 0xFF)]) { allOk = false }
            Thread.sleep(forTimeInterval: 0.046)

            for zone in targets {
                guard let address = zone.hardwareAddress else { continue }
                let colorCmd = self.makeColorCommand(group: address.group, mask: address.mask,
                                                     effect: effect, color1: color1, color2: color2)
                // 逐灯帧不逐条写日志：每帧 40+ 条 TX 会把日志面板和主线程打爆
                if !self.sendRaw(data: colorCmd, logTX: false) { allOk = false }
                if !self.sendRaw(data: AWCCWire.latch, logTX: false) { allOk = false }
                Thread.sleep(forTimeInterval: 0.001)
            }

            if !self.closeWireSession() { allOk = false }
            Thread.sleep(forTimeInterval: 0.02)

            DispatchQueue.main.async {
                completion?(allOk)
            }
        }
    }

    /// 批量设置多个灯区不同颜色（同一个写会话内逐区下发）
    func setZoneColors(_ zoneColors: [(zone: LightZone, effect: LightEffect, color1: RGBColor, color2: RGBColor?)], tempo: UInt16 = 2000, persistSlot: Bool = true, completion: ((Bool) -> Void)? = nil) {
        guard !zoneColors.isEmpty else {
            completion?(false)
            return
        }

        sendQueue.async { [weak self] in
            guard let self = self else { return }
            var allOk = self.openWireSession()

            // 按 AWCC 实机报文节奏走（Windows + USBPcap 逐帧核对过）：
            //   复位 → 02 06 00 → 02 0E 00 64 0B B8（亮度/速度前置） → 46ms 空档
            //   → 每个灯区一帧 02 03，紧跟一条 02 04 00 立即提交，帧间隔约 1ms
            //   → 02 1D/02 05 收尾
            // 关键点：AWCC 从不在末尾补发首帧，也不整轮攒着最后统一提交。
            if !self.sendRaw(data: [0x0E, 0x00, 0x64,
                                    UInt8(tempo & 0xFF), UInt8((tempo >> 8) & 0xFF)]) { allOk = false }
            Thread.sleep(forTimeInterval: 0.046)

            for item in zoneColors {
                guard let address = item.zone.hardwareAddress else { continue }
                let colorCmd = self.makeColorCommand(group: address.group, mask: address.mask,
                                                     effect: item.effect, color1: item.color1, color2: item.color2)
                if !self.sendRaw(data: colorCmd) { allOk = false }
                // 每区颜色帧后立刻提交，与 AWCC 一致（先发的灯区不会长时间停在未提交状态）
                if !self.sendRaw(data: AWCCWire.latch) { allOk = false }
                Thread.sleep(forTimeInterval: 0.001)
            }

            if !self.closeWireSession(AWCCWire.realtimeDataID, persistSlot: persistSlot) { allOk = false }
            Thread.sleep(forTimeInterval: 0.02)

            DispatchQueue.main.async {
                completion?(allOk)
            }
        }
    }

    /// 设置亮度
    ///
    /// 帧形态：`02 1C <20..100> <mode>`，mode 实测结论：
    ///   01 = 全局亮度；00 = 仅电池档（AC 下不变，设备存两套值）；
    ///   02 = PerZone，在 02 1C 上无效；03 越界被忽略。
    /// 硬件下限 20（AWCC 模型 MinimumBrightness=20），0 保留为关灯。
    func setBrightness(_ brightness: UInt8, batteryOnly: Bool = false, completion: ((Bool) -> Void)? = nil) {
        let raw = Int(brightness)
        let floor = min(100, max(1, minBrightness))
        let br = raw <= 0 ? 0 : min(max(raw, floor), 100)
        sendAsync(data: [0x1C, UInt8(br), batteryOnly ? 0x00 : 0x01], delay: 0.03, completion: completion)
    }

    /// 重置控制器
    func reset(completion: ((Bool) -> Void)? = nil) {
        sendQueue.async { [weak self] in
            guard let self = self else { return }
            self.chain = 1
            self.inTransaction = false
            let ok = self.sendRaw(data: AWCCWire.reset)
            Thread.sleep(forTimeInterval: 0.08)
            _ = self.sendRaw(data: AWCCWire.statusQuery)
            Thread.sleep(forTimeInterval: 0.02)
            DispatchQueue.main.async {
                completion?(ok)
            }
        }
    }

    /// 保存当前设置到设备闪存（02 09 00 → 02 05 00）
    func save(completion: ((Bool) -> Void)? = nil) {
        sendQueue.async { [weak self] in
            guard let self = self else { return }
            var ok = self.sendRaw(data: AWCCWire.saveSlot)
            Thread.sleep(forTimeInterval: 0.03)
            if !self.sendRaw(data: AWCCWire.commit) { ok = false }
            DispatchQueue.main.async { completion?(ok) }
        }
    }

    // MARK: - 电源按钮特殊处理

    /// 设置电源按钮颜色（电源按钮有独立的电源状态块，需逐个设置否则蓝色底色叠加）
    /// 电源状态块: 0=开机, 1=充电, 2=低电量, 3=睡眠
    ///
    /// 说明：17 R4 官方 Leds 表里**没有**电源按钮的可寻址灯（它只有 Zones 条目、没有 Led 条目），
    /// 所以这里只写状态块，颜色帧用 group 8 / 掩码 0，不会误点亮其它灯区。
    func setPowerButtonColor(effect: LightEffect, color1: RGBColor, color2: RGBColor? = nil, tempo: UInt16 = 2000, completion: ((Bool) -> Void)? = nil) {
        sendQueue.async { [weak self] in
            guard let self = self else { return }

            var allOk = true
            self.log("电源按钮在 17 R4 上无独立颜色通道（官方 Leds 表无此灯），仅写电源状态块")

            // 遍历所有电源状态块，逐个设置颜色并保存
            for state in 0...3 {
                // 1. 切换到该状态保存块 [0x08, state]
                if !self.sendRaw(data: [0x08, UInt8(state)]) { allOk = false }
                Thread.sleep(forTimeInterval: 0.02)

                // 2. 重置控制器
                if !self.sendRaw(data: AWCCWire.reset) { allOk = false }
                Thread.sleep(forTimeInterval: 0.08)

                // 渐变/呼吸效果需要先设置速度
                if effect.needsTempoCommand {
                    _ = self.sendRaw(data: [0x0E, UInt8(tempo & 0xFF), UInt8((tempo >> 8) & 0xFF)])
                    Thread.sleep(forTimeInterval: 0.02)
                }

                // 3. 电源状态块颜色（掩码 0 = 不点亮任何可寻址灯），仍在写会话内
                _ = self.sendRaw(data: AWCCWire.writeStart(AWCCWire.realtimeDataID))
                Thread.sleep(forTimeInterval: 0.02)
                let colorCmd = self.makeColorCommand(group: 0x08, mask: 0x000000,
                                                     effect: effect, color1: color1, color2: color2)
                if !self.sendRaw(data: colorCmd) { allOk = false }
                Thread.sleep(forTimeInterval: 0.03)

                // 4. 写结束 + 锁存
                if !self.sendRaw(data: AWCCWire.writeFinished(AWCCWire.realtimeDataID)) { allOk = false }
                Thread.sleep(forTimeInterval: 0.02)
                if !self.sendRaw(data: AWCCWire.latch) { allOk = false }
                Thread.sleep(forTimeInterval: 0.03)

                // 5. 保存到该状态块
                if !self.sendRaw(data: AWCCWire.saveSlot) { allOk = false }
                Thread.sleep(forTimeInterval: 0.05)
            }

            // 恢复正常保存块
            if !self.sendRaw(data: [0x08, 0x00]) { allOk = false }
            Thread.sleep(forTimeInterval: 0.02)

            // 最后 UPDATE 使设置生效
            if !self.sendRaw(data: AWCCWire.commit) { allOk = false }
            self.inTransaction = false
            Thread.sleep(forTimeInterval: 0.02)

            DispatchQueue.main.async {
                completion?(allOk)
            }
        }
    }

    // MARK: - 协议命令构造

    /// 构造 APIv3 颜色命令数据部分（11 字节，不含 Report ID）
    ///
    /// 正确结构（真机 17 R4 复核通过）:
    ///   [0] opcode      效果操作码 (3=常亮, 2=脉冲, 1=渐变)
    ///   [1] chain       组号（官方 Groups ID，不是自增序号）
    ///   [2] mask_high   组内掩码高字节 (bits 16-23)
    ///   [3] mask_mid    组内掩码中字节 (bits 8-15)
    ///   [4] mask_low    组内掩码低字节 (bits 0-7)
    ///   [5] R1          主颜色 Red
    ///   [6] G1          主颜色 Green
    ///   [7] B1          主颜色 Blue
    ///   [8] R2          次颜色 Red
    ///   [9] G2          次颜色 Green
    ///   [10] B2         次颜色 Blue
    private func makeColorCommand(group: UInt8, mask: UInt32, effect: LightEffect, color1: RGBColor, color2: RGBColor?) -> [UInt8] {
        // 呼吸必须单色淡入淡出：副色强制黑，否则等价于两色渐变
        let c2: RGBColor = effect == .breathing ? .off : (color2 ?? .off)

        return [
            effect.opcode,                          // [0] 操作码（注意：不是 0x03！）
            group,                                  // [1] 组号
            UInt8((mask >> 16) & 0xFF),             // [2] 掩码高字节
            UInt8((mask >> 8) & 0xFF),              // [3] 掩码中字节
            UInt8(mask & 0xFF),                     // [4] 掩码低字节
            color1.r, color1.g, color1.b,           // [5-7] 主颜色 RGB
            c2.r, c2.g, c2.b                        // [8-10] 次颜色 RGB
        ]
    }

    // MARK: - 日志

    private func log(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.logCallback?(message)
        }
    }
}
