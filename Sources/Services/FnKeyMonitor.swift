//
//  FnKeyMonitor.swift
//  AlienMAC
//
//  Fn+F1…F12 功能键双通道旁听（只监听，不吞键、不改变系统音量/亮度行为）。
//
//  两条通道（码表对照见 Docs/17r4-fn-keys.md）：
//  ① systemDefined（NX_SYSDEFINED）：亮度 / 音量 / 静音这类消费者键的常规落点；
//  ② 原始 HID：厂商私有页 0xFF00 + 键盘 + 消费者集合，Alienware 专有键最可能在这里。
//
//  Windows 实测私有 scan 对照（仅供语义参照，macOS 码值不保证同数字）：
//   F1=0x04(放大器)  F6=0x43(集/独显切换)  F7=0x39(显卡模式)  F9=0x05(亮度减)
//   F10=0x06(亮度加)  F11=0x01(触摸板)；F3/F4/F5 为标准 VK 静音/音量减/音量加。
//  注意：私有键在黑苹果输入栈更底层（EC → VoodooPS2Keyboard），用户态钩子够不到；
//   本服务不预设私有键标识，识别不出的原始码进 recentUnknown，真机先采一批再回填映射表。
//

import Foundation
import AppKit
import IOKit
import IOKit.hid

final class FnKeyMonitor: ObservableObject {

    static let shared = FnKeyMonitor()

    // MARK: - 事件模型

    /// 识别出的功能（对照 17R4 手册 Fn+F1…F12）
    enum FnAction: String, CaseIterable, Identifiable {
        case ampDisconnect   // F1 断开 Alienware 显卡放大器
        case wireless        // F2 无线开关（EC-only，常无事件）
        case mute            // F3 音频静音
        case volumeDown      // F4 音量减
        case volumeUp        // F5 音量加
        case gpuSwitch       // F6 / F7 显卡模式切换
        case displaySwitch   // F8 切换外接显示屏
        case brightnessDown  // F9 亮度减
        case brightnessUp    // F10 亮度加
        case touchpad        // F11 触摸板开关
        case alienfx         // F12 AlienFX 灯光开关

        var id: String { rawValue }

        var title: String {
            switch self {
            case .ampDisconnect:  return "显卡放大器"
            case .wireless:       return "无线开关"
            case .mute:           return "静音"
            case .volumeDown:     return "音量减"
            case .volumeUp:       return "音量加"
            case .gpuSwitch:      return "显卡模式"
            case .displaySwitch:  return "外接屏"
            case .brightnessDown: return "亮度减"
            case .brightnessUp:   return "亮度加"
            case .touchpad:       return "触摸板"
            case .alienfx:        return "AlienFX 开关"
            }
        }
    }

    enum Source: String, Hashable {
        case sysdef   // NX systemDefined
        case hid      // 原始 HID 报文
    }

    struct FnKeyEvent: Identifiable, Hashable {
        let id = UUID()
        let source: Source
        /// 原始标识：sysdef 为 `sysdef:<keyCode>`；hid 为 `hid:<page>:<usage>`
        let code: String
        /// 识别到的功能；nil = 真机尚未登记该标识
        let action: FnAction?
        let at: Date
    }

    // MARK: - 对外状态

    /// 最近一次按键（UI 角标/OSD 用）
    @Published private(set) var lastEvent: FnKeyEvent?
    /// 真机采集到、但映射表里还没登记的原始标识（去重保留最近若干条）
    @Published private(set) var recentUnknown: [String] = []
    /// 监听是否已启动
    @Published private(set) var isRunning = false

    /// 命中回调（主线程）；与 @Published 状态并行，供 ViewModel 做联动
    var onEvent: ((FnKeyEvent) -> Void)?

    // MARK: - 私有

    private var sysdefMonitor: Any?
    private var keyDownMonitor: Any?
    private var keyDownLocalMonitor: Any?
    private var hidManager: IOHIDManager?
    private var fnDevices: Set<IOHIDDevice> = []
    private var lastSeen: [String: Date] = [:]
    private let dedupeWindow: TimeInterval = 0.10
    private let unknownCap = 12

    // MARK: - 真机采集探针流水（不进仓库，落 diagnostics/fn-key-probe.log）

    private let probeQueue = DispatchQueue(label: "com.alienmac.fnprobe", qos: .utility)

    private var probeLogURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        return base.appendingPathComponent("AlienMAC", isDirectory: true)
            .appendingPathComponent("diagnostics", isDirectory: true)
            .appendingPathComponent("fn-key-probe.log")
    }

    private func probeLog(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(stamp)\t\(message)\n"
        let url = probeLogURL
        probeQueue.async {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: url.path) {
                    FileManager.default.createFile(atPath: url.path, contents: nil)
                }
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                if let data = line.data(using: .utf8) { try handle.write(contentsOf: data) }
            } catch {
                // 探针流水写失败不影响监听主流程
            }
        }
    }

    private init() {}

    // MARK: - 启动 / 停止

    func start() {
        guard !isRunning else { return }
        startSystemDefined()
        startHID()
        isRunning = true
    }

    func stop() {
        if let monitor = sysdefMonitor {
            NSEvent.removeMonitor(monitor)
            sysdefMonitor = nil
        }
        if let monitor = keyDownMonitor {
            NSEvent.removeMonitor(monitor)
            keyDownMonitor = nil
        }
        if let monitor = keyDownLocalMonitor {
            NSEvent.removeMonitor(monitor)
            keyDownLocalMonitor = nil
        }
        if let manager = hidManager {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerSetDeviceMatching(manager, nil)
            hidManager = nil
        }
        for device in fnDevices {
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        fnDevices.removeAll()
        lastSeen.removeAll()
        isRunning = false
    }

    // MARK: - 通道 ①：systemDefined

    private func startSystemDefined() {
        sysdefMonitor = NSEvent.addGlobalMonitorForEvents(matching: .systemDefined) { [weak self] event in
            guard event.subtype.rawValue == 8 else { return }  // NX_SUBTYPE_AUX_CONTROL_BUTTONS
            let data = event.data1
            let keyCode = (data & 0xFFFF0000) >> 16
            let flags = data & 0x0000FFFF
            let isDown = ((flags & 0xFF00) >> 8) == 0x0A       // 0x0A = key down
            guard isDown else { return }
            let code = "sysdef:\(keyCode)"
            let action = Self.sysdefAction(keyCode: Int(keyCode))
            self?.ingest(source: .sysdef, code: code, action: action)
        }

        // PS/2 键盘通道：标准键的 keyDown；私有 EC 键通常不到这里，仅作对照采集。
        let keyDownHandler: (NSEvent) -> Void = { [weak self] event in
            let phase = event.type == .keyDown ? "down" : "up"
            let code = String(format: "keydown:%X", event.keyCode)
            self?.probeLog("ns event \(phase) keyCode=\(event.keyCode) mod=\(event.modifierFlags.rawValue)")
            if event.type == .keyDown {
                self?.ingest(source: .sysdef, code: code, action: nil)
            }
        }
        keyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
            keyDownHandler(event)
        }
        // 焦点落在本 App 窗口内时全局 monitor 收不到，再挂一条 local 兜底。
        keyDownLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
            keyDownHandler(event)
            return event
        }
    }

    /// NX_KEYTYPE 标准消费者键映射（包内 §5 口径：音量 0/1、亮度 2/3、静音 7）。
    private static func sysdefAction(keyCode: Int) -> FnAction? {
        switch keyCode {
        case 0:  return .volumeUp
        case 1:  return .volumeDown
        case 2:  return .brightnessUp
        case 3:  return .brightnessDown
        case 7:  return .mute
        default: return nil
        }
    }

    // MARK: - 通道 ②：原始 HID

    private func startHID() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches: [[String: Any]] = [
            [kIOHIDVendorIDKey: 0x187C, kIOHIDProductIDKey: 0x0530],           // AW1517 机身灯/私有键
            [kIOHIDDeviceUsagePageKey: 0x01,   kIOHIDDeviceUsageKey: 0x06],  // Keyboard
            [kIOHIDDeviceUsagePageKey: 0x0C,   kIOHIDDeviceUsageKey: 0x01],  // Consumer Control
            [kIOHIDDeviceUsagePageKey: 0xFF00, kIOHIDDeviceUsageKey: 0x01],  // Vendor (Alienware)
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)

        let context = Unmanaged.passUnretained(self).toOpaque()
        // 设备级兜底：manager 因内置 PS2 键盘被保护而整体返回 NotPermitted 时，
        // 仍对 VID 0x187C 的 AW1517 单独 open 并挂设备级 value 回调，避免被拖累。
        IOHIDManagerRegisterDeviceMatchingCallback(manager, fnDeviceMatchingCallback, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, fnDeviceRemovalCallback, context)

        IOHIDManagerRegisterInputValueCallback(manager, alienmacHIDValueCallback, context)
        IOHIDManagerRegisterInputReportCallback(manager, alienmacHIDReportCallback, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        probeLog("HID manager open result=\(String(format:"0x%X", result))")
        // 注意：匹配集合里可能混有受保护的内置键盘 / 触控板，manager 级 open 会对个别设备返回
        // NotPermitted；这里不整体退出，回调与设备快照照常挂上，逐个设备的可达性看快照与事件流水。
        hidManager = manager
        logDeviceSnapshot(manager)
    }

    /// 把当前匹配到的 HID 设备清单写进探针流水，便于核对私有键落在哪个集合。
    private func logDeviceSnapshot(_ manager: IOHIDManager) {
        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else {
            probeLog("HID devices: <none>")
            return
        }
        probeLog("HID devices=\(devices.count)")
        for device in devices {
            let vid = IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int ?? -1
            let pid = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int ?? -1
            let name = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? ""
            let page = IOHIDDeviceGetProperty(device, kIOHIDDeviceUsagePageKey as CFString) as? Int ?? -1
            let usage = IOHIDDeviceGetProperty(device, kIOHIDDeviceUsageKey as CFString) as? Int ?? -1
            let elements = IOHIDDeviceCopyMatchingElements(device, nil, 0) as? [IOHIDElement] ?? []
            // 逐设备单独 open 探测可达性：manager 级 open 聚合了所有匹配设备的最坏返回码，
            // 必须单设备 open 才能区分 AW1517 是真被拒还是被内置键盘拖累。
            let openRC = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
            probeLog(String(format: "  dev vid=%04X pid=%04X page=%04X usage=%04X elements=%d openRC=0x%X name=%@",
                            vid, pid, page, usage, elements.count, openRC, name))
            // AW1517 离线转储元素表：无需按键即可把元素的 usagePage/usage/type/collection 落探针流水，
            // 便于下次真机对照 0x0C Consumer 子用法含义；内置 PS2 键盘跳过。
            if vid == 0x187C {
                for elem in elements {
                    let ePage = IOHIDElementGetUsagePage(elem)
                    let eUsage = IOHIDElementGetUsage(elem)
                    let eType = IOHIDElementGetType(elem)
                    probeLog(String(format: "      elem page=%04X usage=%04X type=%d",
                                    ePage, eUsage, eType.rawValue))
                }
            }
            if openRC == kIOReturnSuccess { IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone)) }
        }
    }

    // MARK: - 设备级兜底通道

    fileprivate func handleDeviceMatched(_ device: IOHIDDevice) {
        let vid = IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int ?? -1
        guard vid == 0x187C else { return }   // 只兜底机身 AW1517
        let openRC = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        probeLog(String(format: "device-match AW1517 openRC=0x%X", openRC))
        guard openRC == kIOReturnSuccess else { return }
        IOHIDDeviceRegisterInputValueCallback(device, alienmacHIDValueCallback,
                                               Unmanaged.passUnretained(self).toOpaque())
        fnDevices.insert(device)
    }

    fileprivate func handleDeviceRemoved(_ device: IOHIDDevice) {
        fnDevices.remove(device)
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    /// 消费者页（0x0C）常见用法；厂商页（0xFF00）标识待真机采集后回填。
    static func hidAction(usagePage: UInt32, usage: UInt32) -> FnAction? {
        if usagePage == 0x0C {
            switch usage {
            case 0xE9: return .volumeUp
            case 0xEA: return .volumeDown
            case 0xE2: return .mute
            case 0x6F: return .brightnessUp
            case 0x70: return .brightnessDown
            default:    return nil
            }
        }
        return nil
    }

    // MARK: - 汇合 / 去重

    func ingest(source: Source, code: String, action: FnAction?) {
        // 同一物理键会在十几毫秒内被两条通道各报一次，100ms 内去重
        let now = Date()
        if let last = lastSeen[code], now.timeIntervalSince(last) < dedupeWindow { return }
        lastSeen[code] = now

        let event = FnKeyEvent(source: source, code: code, action: action, at: now)
        probeLog("event source=\(source.rawValue) code=\(code) action=\(action?.rawValue ?? "unknown")")

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lastEvent = event
            if action == nil { self.recordUnknown(code) }
            self.onEvent?(event)
        }
    }

    private func recordUnknown(_ code: String) {
        recentUnknown.removeAll { $0 == code }
        recentUnknown.insert(code, at: 0)
        if recentUnknown.count > unknownCap { recentUnknown.removeLast() }
    }

    /// 原始报文兜底：私有 EC 键若没有被 HID 元素树拆成 value，仍可按报文字节采集。
    fileprivate func ingestRawReport(reportID: UInt32, report: UnsafeMutablePointer<UInt8>?, length: CFIndex) {
        guard let report, length > 0 else { return }
        let bytes = (0..<Int(length)).map { report[$0] }
        guard bytes.contains(where: { $0 != 0 }) else { return }
        let hex = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        let code = String(format: "raw:%02X:%@", reportID, hex)
        ingest(source: .hid, code: code, action: nil)
    }
}

/// 文件级 C 回调：设备接入（设备级兜底通道）。
private func fnDeviceMatchingCallback(context: UnsafeMutableRawPointer?, _ result: IOReturn,
                                      _ sender: UnsafeMutableRawPointer?, device: IOHIDDevice) {
    guard let context = context else { return }
    let me = Unmanaged<FnKeyMonitor>.fromOpaque(context).takeUnretainedValue()
    me.handleDeviceMatched(device)
}

/// 文件级 C 回调：设备移除。
private func fnDeviceRemovalCallback(context: UnsafeMutableRawPointer?, _ result: IOReturn,
                                     _ sender: UnsafeMutableRawPointer?, device: IOHIDDevice) {
    guard let context = context else { return }
    let me = Unmanaged<FnKeyMonitor>.fromOpaque(context).takeUnretainedValue()
    me.handleDeviceRemoved(device)
}

/// 文件级 C 回调：IOHID 输入值事件。闭包无法作为 C 函数指针，故落到顶层函数。
private func alienmacHIDValueCallback(context: UnsafeMutableRawPointer?, _ result: IOReturn,
                                      _ sender: UnsafeMutableRawPointer?, _ value: IOHIDValue?) {
    guard let context = context, let value = value else { return }
    let me = Unmanaged<FnKeyMonitor>.fromOpaque(context).takeUnretainedValue()
    let element = IOHIDValueGetElement(value)
    let usagePage = IOHIDElementGetUsagePage(element)
    let usage = IOHIDElementGetUsage(element)
    let intValue = IOHIDValueGetIntegerValue(value)
    guard intValue != 0 else { return }   // 只看按下
    let code = String(format: "hid:%04X:%04X", usagePage, usage)
    let action = FnKeyMonitor.hidAction(usagePage: usagePage, usage: usage)
    me.ingest(source: .hid, code: code, action: action)
}

/// 文件级 C 回调：原始输入报文兜底采集。
private func alienmacHIDReportCallback(context: UnsafeMutableRawPointer?, result: IOReturn,
                                       sender: UnsafeMutableRawPointer?, type: IOHIDReportType,
                                       reportID: UInt32, report: UnsafeMutablePointer<UInt8>,
                                       length: CFIndex) {
    guard let context, result == kIOReturnSuccess else { return }
    let me = Unmanaged<FnKeyMonitor>.fromOpaque(context).takeUnretainedValue()
    me.ingestRawReport(reportID: reportID, report: report, length: length)
}
