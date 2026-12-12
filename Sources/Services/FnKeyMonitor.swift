//
//  FnKeyMonitor.swift
//  AlienMAC
//
//  Fn+F1…F12 功能键双通道旁听（只监听，不吞键、不改变系统音量/亮度/亮度行为）。
//
//  两条通道（参考 alienware-monitor-bridge/docs/08-macos-f7-gpu-switch.md §5）：
//  ① systemDefined（NX_SYSDEFINED）：亮度 / 音量 / 静音这类消费者键的常规落点；
//  ② 原始 HID：厂商私有页 0xFF00 + 键盘 + 消费者集合，Alienware 专有键最可能在这里。
//
//  注意：Windows 侧实测扫描码（0x39/0x43/0x05…）在 macOS 上几乎肯定不是同一个数字，
//  本服务不预设私有键标识；识别不出的原始码进 recentUnknown，真机上先采一批再回填映射表。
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
    private var hidManager: IOHIDManager?
    private var lastSeen: [String: Date] = [:]
    private let dedupeWindow: TimeInterval = 0.10
    private let unknownCap = 12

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
        if let manager = hidManager {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerSetDeviceMatching(manager, nil)
            hidManager = nil
        }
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

        IOHIDManagerRegisterInputValueCallback(manager, alienmacHIDValueCallback,
                                               Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerRegisterInputReportCallback(manager, alienmacHIDReportCallback,
                                                 Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            NSLog("AlienMAC FnKeyMonitor IOHIDManagerOpen failed: \(result)")
            return
        }
        hidManager = manager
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
