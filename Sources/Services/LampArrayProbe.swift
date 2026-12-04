//
//  LampArrayProbe.swift
//  AlienMAC
//  v2.21.7：AWCC 6.x 不给外设下发灯区 JSON，外设的灯区名只能从 HID LampArray
//  （Usage Page 0x59 / Usage 0x01）的描述符与属性报文里读。这里做两件事：
//  1) 枚举系统里所有暴露 LampArray 的 HID 设备（键盘 / 鼠标 / 耳机）；
//  2) 读 LampArrayAttributesReport（Feature Report ID 1），解析灯珠数量、包围盒与最小刷新间隔。
//
//  注意：读 Feature Report 需要设备被打开，未授权「输入监控」时 IOHIDDeviceOpen 会返回
//  kIOReturnNotPermitted，这里如实记录，不把它当成「没有灯区」。
//

import Foundation
import IOKit.hid

/// 一台暴露 HID LampArray 的外设
struct LampArrayDeviceInfo: Identifiable, Hashable {
    let id: String
    let name: String
    let vendorID: Int
    let productID: Int
    let transport: String
    /// 官方属性报文里给的灯珠数（读不到就是 nil）
    let lampCount: Int?
    /// LampArrayKind（1 键盘 / 2 鼠标 / 3 游戏手柄 / 4 外设 / 5 显示器 …）
    let kind: Int?
    let minUpdateIntervalUS: Int?
    /// 一句话说明：读到了什么、为什么没读到
    let note: String

    var key: String { String(format: "%04X:%04X", vendorID, productID) }

    var kindText: String {
        switch kind {
        case 1: return "键盘"
        case 2: return "鼠标"
        case 3: return "游戏手柄"
        case 4: return "外设"
        case 5: return "显示器"
        case nil: return "未上报"
        default: return "类型 \(kind!)"
        }
    }
}

enum LampArrayProbe {

    static let lampPage = 0x59
    static let lampUsage = 0x01

    private static func prop(_ dev: IOHIDDevice, _ key: String) -> Int {
        (IOHIDDeviceGetProperty(dev, key as CFString) as? NSNumber)?.intValue ?? 0
    }

    private static func strProp(_ dev: IOHIDDevice, _ key: String) -> String {
        (IOHIDDeviceGetProperty(dev, key as CFString) as? String) ?? ""
    }

    /// 扫描全系统的 LampArray 设备
    static func scan() -> [LampArrayDeviceInfo] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches: [[String: Any]] = [[
            kIOHIDDeviceUsagePageKey: lampPage,
            kIOHIDDeviceUsageKey: lampUsage
        ]]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        defer {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }

        guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return [] }
        return set.map { dev in
            let vid = prop(dev, kIOHIDVendorIDKey)
            let pid = prop(dev, kIOHIDProductIDKey)
            let product = strProp(dev, kIOHIDProductKey)
            let vendor = strProp(dev, kIOHIDManufacturerKey)
            let name = product.isEmpty ? (vendor.isEmpty ? "未命名 HID 设备" : vendor) : product
            let attributes = readAttributes(dev)
            return LampArrayDeviceInfo(
                id: String(format: "%04X:%04X:%d:%d", vid, pid,
                           prop(dev, kIOHIDPrimaryUsagePageKey), prop(dev, kIOHIDPrimaryUsageKey)),
                name: name,
                vendorID: vid,
                productID: pid,
                transport: strProp(dev, kIOHIDTransportKey),
                lampCount: attributes?.lampCount,
                kind: attributes?.kind,
                minUpdateIntervalUS: attributes?.minUpdateInterval,
                note: attributes?.note ?? "LampArray 属性报文读取失败"
            )
        }
        .sorted { lhs, rhs in
            if (lhs.lampCount ?? 0) != (rhs.lampCount ?? 0) { return (lhs.lampCount ?? 0) > (rhs.lampCount ?? 0) }
            return lhs.name < rhs.name
        }
    }

    private struct Attributes {
        var lampCount: Int?
        var kind: Int?
        var minUpdateInterval: Int?
        var note: String
    }

    /// 读 LampArrayAttributesReport（Feature Report ID 1，20 字节小端）
    private static func readAttributes(_ dev: IOHIDDevice) -> Attributes? {
        let openRC = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        defer { if openRC == kIOReturnSuccess { IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone)) } }
        guard openRC == kIOReturnSuccess else {
            let code = String(format: "0x%08X", UInt32(bitPattern: openRC))
            return Attributes(lampCount: nil, kind: nil, minUpdateInterval: nil,
                              note: "设备打不开（\(code)）：多半是没给这个 App「输入监控」权限")
        }

        var buf = [UInt8](repeating: 0, count: 32)
        var length = CFIndex(buf.count)
        let rc = buf.withUnsafeMutableBufferPointer { p in
            IOHIDDeviceGetReport(dev, kIOHIDReportTypeFeature, 1, p.baseAddress!, &length)
        }
        guard rc == kIOReturnSuccess, length >= 4 else {
            let code = String(format: "0x%08X", UInt32(bitPattern: rc))
            return Attributes(lampCount: nil, kind: nil, minUpdateInterval: nil,
                              note: "没有 LampArrayAttributesReport（\(code)）：这台设备的 LampArray 只给了灯珠元素，没给属性报文")
        }

        let bytes = Array(buf.prefix(Int(length)))
        // 有些栈会把 Report ID 回填在第 0 字节，剥掉再按小端解
        let offset = bytes.first == 1 ? 1 : 0
        func u16(_ i: Int) -> Int? {
            let p = offset + i
            guard p + 1 < bytes.count else { return nil }
            return Int(bytes[p]) | Int(bytes[p + 1]) << 8
        }
        func u32(_ i: Int) -> Int? {
            let p = offset + i
            guard p + 3 < bytes.count else { return nil }
            return Int(bytes[p]) | Int(bytes[p + 1]) << 8 | Int(bytes[p + 2]) << 16 | Int(bytes[p + 3]) << 24
        }

        let lampCount = u16(0)
        let kind = u16(14)
        let interval = u32(16)
        let note = "属性报文 \(bytes.count) 字节"
        return Attributes(lampCount: lampCount, kind: kind, minUpdateInterval: interval, note: note)
    }
}
