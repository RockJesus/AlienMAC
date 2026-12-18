//
//  DeviceInventory.swift
//  AlienMAC
//
//  「提交设备」用的一次性全量采集：不再只报机身码 + 外设面板里那几个 VID，
//  而是把系统里所有可能接入的 HID 设备（按物理设备归并多接口）、显示器、音频设备
//  一次扫完，并逐台给出分类（笔记本 / 台式机 / 键盘 / 鼠标 / 耳机 / 显示器 …）。
//
//  连接方式不只有 USB：蓝牙、HID over I2C（内建键盘/触控板）、SPI 都会如实标出来，
//  并额外扫一遍 USB 设备树与蓝牙已配对列表，避免「不暴露 HID 的 Alienware 设备」被漏掉。
//
//  作者拿到这一份 JSON 就能直接入库：
//  - 机身：VID/PID、报文长度、每一路接口的 Report Descriptor（推断 APIv4 的关键）、
//    板载型号、固件版本、AWCC 版本；
//  - 外设：多接口合并后的 usage 对、Report Descriptor、LampArray 灯珠数与类型；
//  - 显示器：EDID 厂商码 + 型号码、内建/外接、分辨率；
//
//  隐私边界：序列号、UUID、位置 ID、设备唯一 UID 一律不读不写，
//  只保留「同款设备之间完全相同」的识别字段。
//

import Foundation
import AppKit
import CoreGraphics
import IOKit.hid
import IOBluetooth
import CoreBluetooth

// MARK: - 数据结构

/// 一个物理设备暴露的一路 HID 接口
struct InventoryInterface: Codable, Hashable {
    var usagePage: String
    var usage: String
    var usageText: String
    var maxInput: Int
    var maxOutput: Int
    var maxFeature: Int
    /// 该接口的 Report Descriptor（十六进制；过长会截断并标注原始字节数）
    var reportDescriptor: String
    /// 这个接口实际暴露的 Report ID：输入 / 输出 / 特征 各有哪些（入库要照着填）
    var reportIDs: String?
}

/// 一台物理设备（同一 VID/PID/产品名下的多路接口已合并）
struct InventoryDevice: Codable, Hashable {
    /// 笔记本 / 台式机 / 键盘 / 鼠标 / 耳机 / 显示器 / 手柄 / 触控板 / 其它 HID
    var kind: String
    var product: String
    var manufacturer: String
    var vid: String
    var pid: String
    /// USB / Bluetooth / SPI / …
    var transport: String
    /// USB 设备版本（bcdDevice，十六进制）；固件差异常体现在这里
    var usbVersion: String
    var interfaces: [InventoryInterface]
    /// 命中的机型库 / 外设库条目
    var catalog: String
    /// 灯效协议（外设库或型号关键字推断）
    var lightProtocol: String
    /// LampArray 属性报文：灯珠数 / 类型 / 最小刷新间隔
    var lampArray: String?
    var note: String?
}

/// 一台显示器（EDID 厂商码 / 型号码是入库要的关键）
struct InventoryDisplay: Codable, Hashable {
    var kind: String
    var name: String
    /// EDID 厂商码，如 0x10AC（Dell）
    var vendor: String
    /// EDID 型号码
    var model: String
    /// 型号码没写（0xFFFF/0x0000）时，用 EDID 0xFC 产品名做识别兜底
    var modelFallback: String? = nil
    var widthPixels: Int
    var heightPixels: Int
    var isBuiltIn: Bool
    var isMain: Bool
    var note: String?
}

/// 一台 USB 设备（不要求暴露 HID：耳机、显示器集线器、扩展坞都会在这里出现）
struct InventoryUSB: Codable, Hashable {
    var kind: String
    var product: String
    var manufacturer: String
    var vid: String
    var pid: String
    var bcdDevice: String
    var speed: String
    var deviceClass: String
    /// 这台 USB 设备是否也在 HID 清单里（true 表示可操作的那份在 HID 里）
    var inHID: Bool
    /// 拓扑层级：0 = 直接挂在控制器/根 Hub 上，1 = 挂在一级 Hub 下，依此类推
    var depth: Int
}

/// 一台已配对的蓝牙设备（地址不采集）
struct InventoryBluetooth: Codable, Hashable {
    var kind: String
    var name: String
    var classOfDevice: String
    var services: String
    var connected: Bool
}

enum DeviceInventory {

    /// 分类展示顺序：机身在最前，其余按外设大类
    static let kindOrder: [String] = [
        "笔记本", "台式机", "一体机", "键鼠套装", "键盘", "鼠标", "耳机", "显示器",
        "手柄", "触控板", "摄像头", "存储", "网络", "其它 USB", "蓝牙设备",
        "蓝牙适配器", "集线器", "其它 HID"
    ]

    struct Result {
        var devices: [InventoryDevice] = []
        var displays: [InventoryDisplay] = []
        var usb: [InventoryUSB] = []
        var bluetooth: [InventoryBluetooth] = []
        var elapsedMS: Int = 0
    }

    /// 一次采集全部可接入设备
    /// 建一次 CBCentralManager 才会弹出「允许访问蓝牙」的授权框；
    /// 必须持有静态引用，否则弹窗还没点就随对象一起释放了
    private static var bluetoothPrompt: CBCentralManager?

    /// 无界面的 `--dump-device-report` 不弹授权框，免得自测时被人点掉
    static var promptBluetooth = true

    static func requestBluetoothAccess() {
        guard promptBluetooth else { return }
        guard CBCentralManager.authorization == .notDetermined, bluetoothPrompt == nil else { return }
        bluetoothPrompt = CBCentralManager(delegate: nil, queue: nil)
    }

    static func capture() -> Result {
        let started = Date()
        // 先把授权框弹出来，后面的 USB / 显示器扫描刚好给它留出点击时间
        requestBluetoothAccess()
        var result = Result()
        let machineKind = SMBIOS.machineKind() ?? "笔记本"
        let lampMap = Dictionary(LampArrayProbe.scan().map { ($0.key, $0) },
                                 uniquingKeysWith: { first, _ in first })
        result.devices = scanHID(machineKind: machineKind, lampMap: lampMap)
        result.displays = scanDisplays()
        result.usb = scanUSB(hidDevices: result.devices)
        result.bluetooth = scanBluetooth()
        result.elapsedMS = Int(Date().timeIntervalSince(started) * 1000)
        return result
    }

    /// 分类计数（机身、外设、显示器、音频都算进去）
    static func categoryCounts(_ result: Result) -> [String: Int] {
        var counts: [String: Int] = [:]
        for device in result.devices { counts[device.kind, default: 0] += 1 }
        for display in result.displays { counts[display.kind, default: 0] += 1 }
        // USB 里没走 HID 的那部分（耳机、集线器、扩展坞）也要算进分类
        for device in result.usb where !device.inHID && device.kind != "集线器" {
            counts[device.kind, default: 0] += 1
        }
        for device in result.bluetooth {
            let name = device.name.lowercased()
            let duplicated = result.devices.contains { $0.product.lowercased().contains(name) || name.contains($0.product.lowercased()) }
                || result.displays.contains { $0.name.lowercased().contains(name) }
            if !duplicated { counts[device.kind, default: 0] += 1 }
        }
        return counts
    }

    // MARK: - HID 全量扫描

    private static func scanHID(machineKind: String,
                                lampMap: [String: LampArrayDeviceInfo]) -> [InventoryDevice] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, nil)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(),
                                        CFRunLoopMode.defaultMode.rawValue)
        let openRC = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        defer {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetCurrent(),
                                              CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        let openedOK = openRC == kIOReturnSuccess

        var refs: [IOHIDDevice] = []
        if let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> {
            refs = Array(set)
        }

        // 按 VID/PID/产品名归并：一台键盘在系统里常常是 3–5 个接口
        var buckets: [String: [IOHIDDevice]] = [:]
        var order: [String] = []
        for ref in refs {
            let vid = intProp(ref, kIOHIDVendorIDKey)
            let pid = intProp(ref, kIOHIDProductIDKey)
            let product = strProp(ref, kIOHIDProductKey)
            let key = String(format: "%04X:%04X:%@", vid, pid, product)
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(ref)
        }

        var devices: [InventoryDevice] = []
        for key in order {
            guard let group = buckets[key], let first = group.first else { continue }
            let vid = intProp(first, kIOHIDVendorIDKey)
            let pid = intProp(first, kIOHIDProductIDKey)
            let product = strProp(first, kIOHIDProductKey)
            let manufacturer = strProp(first, kIOHIDManufacturerKey)
            let transports = Set(group.map { strProp($0, kIOHIDTransportKey) }.filter { !$0.isEmpty })

            let interfaces = group
                .map { makeInterface($0) }
                .sorted { $0.usagePage + $0.usage < $1.usagePage + $1.usage }

            let lampKey = String(format: "%04X:%04X", vid, pid)
            let lamp = lampMap[lampKey]

            let catalogDevice = PeripheralCatalog.shared.device(vid: vid, pid: pid)
            let chassisModule = AlienChassisPIDs.info(pid: pid)
            let isBuiltIn = AlienChassisPIDs.isBuiltInLighting(vendorID: vid, productID: pid)

            let probe = PeripheralDevice(
                id: 0, product: product, manufacturer: manufacturer,
                vendorID: vid, productID: pid,
                usagePage: intProp(first, kIOHIDPrimaryUsagePageKey),
                usage: intProp(first, kIOHIDPrimaryUsageKey),
                maxInputReportSize: intProp(first, kIOHIDMaxInputReportSizeKey),
                transport: transports.first ?? "-"
            )

            let kind = classify(product: product, vid: vid, pid: pid,
                                isBuiltIn: isBuiltIn, machineKind: machineKind,
                                chassisKind: chassisModule?.kind,
                                catalogFamily: catalogDevice?.family,
                                lampKind: lamp?.kind,
                                usagePairs: interfaces.map { (page: $0.usagePage, usage: $0.usage) })

            var catalogText = "未收录"
            if isBuiltIn, let module = chassisModule {
                catalogText = "机身库 · \(module.summary)"
            } else if let hit = catalogDevice {
                catalogText = "外设库 · \(hit.model) · \(hit.family.title)"
            } else if vid == 0x187C || vid == 0x0955 || vid == 0x413C || vid == 0x04CA {
                catalogText = "Alienware 系 VID，未收录"
            }

            var lampText: String? = nil
            if let lamp {
                let count = lamp.lampCount.map { "\($0) 灯" } ?? "灯数未读到"
                var line = "\(count) · \(lamp.kindText)"
                if let interval = lamp.minUpdateIntervalUS { line += " · \(interval / 1000) ms" }
                if lamp.lampCount == nil { line += "（\(lamp.note)）" }
                lampText = line
            }

            var notes: [String] = []
            if !openedOK { notes.append("IOHIDManager 打开失败，部分接口读不全（多半是没给「输入监控」）") }
            if let fallback = probe.fallbackNote { notes.append(fallback) }

            devices.append(InventoryDevice(
                kind: kind,
                product: product.isEmpty ? "未命名设备" : product,
                manufacturer: manufacturer.isEmpty ? "未知厂商" : manufacturer,
                vid: String(format: "%04X", vid),
                pid: String(format: "%04X", pid),
                transport: transports.sorted().map(normalizeTransport).joined(separator: "+"),
                usbVersion: String(format: "0x%04X", intProp(first, kIOHIDVersionNumberKey)),
                interfaces: interfaces,
                catalog: catalogText,
                lightProtocol: PeripheralLightingMap.protocol(for: probe).rawValue,
                lampArray: lampText,
                note: notes.isEmpty ? nil : notes.joined(separator: "；")
            ))
        }

        return devices.sorted { lhs, rhs in
            let li = kindOrder.firstIndex(of: lhs.kind) ?? 99
            let ri = kindOrder.firstIndex(of: rhs.kind) ?? 99
            if li != ri { return li < ri }
            return lhs.product.localizedStandardCompare(rhs.product) == .orderedAscending
        }
    }

    private static func makeInterface(_ ref: IOHIDDevice) -> InventoryInterface {
        let page = intProp(ref, kIOHIDPrimaryUsagePageKey)
        let usage = intProp(ref, kIOHIDPrimaryUsageKey)
        let descriptor: String
        if let data = IOHIDDeviceGetProperty(ref, "ReportDescriptor" as CFString) as? Data {
            descriptor = hex(data)
        } else {
            descriptor = "未读到"
        }
        return InventoryInterface(
            usagePage: String(format: "0x%02X", page),
            usage: String(format: "0x%02X", usage),
            usageText: usageText(page: page, usage: usage),
            maxInput: intProp(ref, kIOHIDMaxInputReportSizeKey),
            maxOutput: intProp(ref, kIOHIDMaxOutputReportSizeKey),
            maxFeature: intProp(ref, kIOHIDMaxFeatureReportSizeKey),
            reportDescriptor: descriptor,
            reportIDs: reportIDs(ref)
        )
    }

    /// 把接口里的元素按 输入 / 输出 / 特征 归类，只留 Report ID（去重、升序）
    ///
    /// 未知外设能不能接入，关键就看它有没有「特征报文 + Report ID」这一对：
    /// AWCC 的灯效写通路基本都走 Feature Report，ID 和长度对不上就写不进去。
    private static func reportIDs(_ ref: IOHIDDevice) -> String? {
        guard let elements = IOHIDDeviceCopyMatchingElements(ref, nil, 0) as? [IOHIDElement] else { return nil }
        var input = Set<UInt32>(), output = Set<UInt32>(), feature = Set<UInt32>()
        for element in elements {
            let id = IOHIDElementGetReportID(element)
            switch IOHIDElementGetType(element) {
            case kIOHIDElementTypeInput_Misc, kIOHIDElementTypeInput_Button,
                 kIOHIDElementTypeInput_Axis, kIOHIDElementTypeInput_ScanCodes:
                input.insert(id)
            case kIOHIDElementTypeOutput:
                output.insert(id)
            case kIOHIDElementTypeFeature:
                feature.insert(id)
            default:
                break
            }
        }
        func list(_ set: Set<UInt32>) -> String {
            set.sorted().map { String(format: "%d(0x%02X)", Int($0), Int($0)) }.joined(separator: ",")
        }
        var parts: [String] = []
        if !input.isEmpty { parts.append("输入 " + list(input)) }
        if !output.isEmpty { parts.append("输出 " + list(output)) }
        if !feature.isEmpty { parts.append("特征 " + list(feature)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func hex(_ data: Data, limit: Int = 768) -> String {
        let bytes = [UInt8](data.prefix(limit))
        let text = bytes.map { String(format: "%02X", $0) }.joined()
        return data.count > limit ? "\(text)…(共 \(data.count) B)" : text
    }

    // MARK: - 分类

    static func classify(product: String, vid: Int, pid: Int,
                         isBuiltIn: Bool, machineKind: String,
                         chassisKind: AlienChassisKind?,
                         catalogFamily: PeripheralFamily?,
                         lampKind: Int?,
                         usagePairs: [(page: String, usage: String)]) -> String {
        // 1) 机身灯控：直接按本机是笔记本还是台式机分类
        if isBuiltIn {
            if let chassisKind, chassisKind != .chassis {
                // 0x515 鼠标 / 0x516 键盘这类挂在 187C 下的外设
                switch chassisKind {
                case .mouse: return "鼠标"
                case .keyboard: return "键盘"
                default: break
                }
            }
            return machineKind
        }

        // 2) 外设库已登记的家族最可靠
        if let family = catalogFamily {
            switch family {
            case .mouse5A: return "鼠标"
            case .keyboardV8, .keyboardV5: return "键盘"
            case .displayV6: return "显示器"
            case .chassisV4: return machineKind
            case .none: break
            }
        }

        // 3) LampArray 属性报文里的类型（1 键盘 / 2 鼠标 / 3 手柄 / 4 外设 / 5 显示器）
        if let lampKind {
            switch lampKind {
            case 1: return "键盘"
            case 2: return "鼠标"
            case 3: return "手柄"
            case 5: return "显示器"
            default: break
            }
        }

        // 3.5) 产品名关键字先于 usage 判定：外设自己报的名字比通用 usage 更准
        // （Magic Trackpad 2 的 usage 与鼠标同为 0x01/0x02，只能靠名字区分）
        if let kind = nameKind(product) { return kind }

        // 4) HID usage 对
        let pages = Set(usagePairs.map { $0.page })
        let usages = Set(usagePairs.map { "\($0.page)/\($0.usage)" })
        let hasKeyboard = usages.contains("0x01/0x06") || usages.contains("0x01/0x07")
        let hasMouse = usages.contains("0x01/0x02")
        // 2.4G 键鼠套装是一个接收器同时报键盘和鼠标接口，别只归成键盘
        if hasKeyboard && hasMouse { return "键鼠套装" }
        if hasKeyboard { return "键盘" }
        if hasMouse { return "鼠标" }
        if usages.contains("0x0D/0x04") || usages.contains("0x0D/0x05") { return "触控板" }
        if usages.contains("0x01/0x04") || usages.contains("0x01/0x05") { return "手柄" }
        if pages.contains("0x59") { return "键盘" }   // 只挂灯阵没报类型，按键盘兜底
        if usages.contains("0x0B/0x05") || usages.contains("0x0B/0x09") { return "耳机" }

        // 5) 兜底：音频类关键字
        let name = product.lowercased()
        if name.contains("audio") || name.contains("sound") { return "耳机" }
        return "其它 HID"
    }

    private static func usageText(page: Int, usage: Int) -> String {
        switch (page, usage) {
        case (0x01, 0x00): return "桌面通用"
        case (0x01, 0x02): return "鼠标"
        case (0x01, 0x04): return "摇杆"
        case (0x01, 0x05): return "手柄"
        case (0x01, 0x06): return "键盘"
        case (0x01, 0x07): return "小键盘"
        case (0x01, 0x80): return "系统控制"
        case (0x0B, 0x05): return "耳机（电话）"
        case (0x0B, 0x09): return "免提"
        case (0x0C, 0x01): return "消费控制"
        case (0x0D, 0x04): return "触控板"
        case (0x0D, 0x05): return "数字化仪"
        case (0x59, 0x01): return "灯阵 LampArray"
        case (0x20, 0x01): return "传感器"
        default:
            if page >= 0xFF00 { return "厂商自定义（\(String(format: "0x%02X", page))）" }
            return String(format: "page 0x%02X / usage 0x%02X", page, usage)
        }
    }

    // MARK: - 显示器

    /// 一块屏的 EDID 关键字段（厂商码 / 型号码 / 屏名）
    private struct EDIDEntry {
        var vendorNumber: Int
        var productNumber: Int
        var manufacturer: String
        var productHex: String
        var name: String?
    }

    /// 从 IODisplayConnect 读 EDID：CGDisplayModelNumber 在不少外接屏上直接给 0xFFFF，
    /// 只有 EDID 里的 product code 才是入库能用的那个号。
    private static func edidEntries() -> [EDIDEntry] {
        guard let matching = IOServiceMatching("IODisplayConnect") else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var entries: [EDIDEntry] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            // EDID 挂在 IODisplayConnect 的下级节点（AppleDisplay / IODisplay）上，
            // 直接在自己身上取不到，必须按 IOService 平面递归搜
            guard let prop = IORegistryEntrySearchCFProperty(service, "IOService",
                                                             "IODisplayEDID" as CFString,
                                                             kCFAllocatorDefault,
                                                             IOOptionBits(kIORegistryIterateRecursively)),
                  let data = prop as? Data, data.count >= 128 else { continue }
            let bytes = [UInt8](data)
            guard bytes[0] == 0x00, bytes[1] == 0xFF, bytes[7] == 0x00 else { continue }

            // 厂商码：两字节大端，每 5 bit 一个字母
            let packed = (Int(bytes[8]) << 8) | Int(bytes[9])
            let letters = [10, 5, 0].map { shift -> String in
                let value = (packed >> shift) & 0x1F
                guard value >= 1, value <= 26 else { return "" }
                return String(UnicodeScalar(UInt8(0x40 + value)))
            }.joined()

            // 型号码小端；序列号（12–15）不读
            let product = Int(bytes[10]) | Int(bytes[11]) << 8

            var name: String? = nil
            for offset in stride(from: 54, to: min(bytes.count, 126), by: 18) {
                guard bytes[offset] == 0x00, bytes[offset + 1] == 0x00,
                      bytes[offset + 2] == 0x00, bytes[offset + 3] == 0xFC else { continue }
                var chars: [UInt8] = []
                for k in 5..<18 {
                    let byte = bytes[offset + k]
                    if byte == 0x0A { break }
                    if byte != 0 { chars.append(byte) }
                }
                let text = String(decoding: chars, as: UTF8.self).trimmingCharacters(in: .whitespaces)
                if !text.isEmpty { name = text }
                break
            }

            entries.append(EDIDEntry(vendorNumber: vendorNumberFromEdid(letters),
                                     productNumber: product,
                                     manufacturer: letters,
                                     productHex: String(format: "0x%04X", product),
                                     name: name))
        }
        return entries
    }

    /// EDID 里只有三字母厂商名，转回数值厂商码（与 CGDisplayVendorNumber 的映射一致）
    private static func vendorNumberFromEdid(_ letters: String) -> Int {
        guard letters.count == 3 else { return 0 }
        var value = 0
        for scalar in letters.unicodeScalars where scalar.value >= 0x41 && scalar.value <= 0x5A {
            value = (value << 5) | Int(scalar.value - 0x40)
        }
        return value
    }

    private static func scanDisplays() -> [InventoryDisplay] {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)

        let names = screenNames()
        let entries = edidEntries()
        var used = Set<Int>()

        return ids.prefix(Int(count)).map { id in
            let builtIn = CGDisplayIsBuiltin(id) != 0
            let cgVendor = CGDisplayVendorNumber(id)
            let cgModel = CGDisplayModelNumber(id)

            // 先按厂商 + 型号码精确配；再按厂商 + 屏名；都对不上才取同厂商的第一条
            func pick(_ predicate: (EDIDEntry) -> Bool) -> Int? {
                entries.indices.first { !used.contains($0) && predicate(entries[$0]) }
            }
            let screenName = names[id] ?? ""
            var index = pick { $0.vendorNumber == cgVendor && $0.productNumber == cgModel }
            if index == nil {
                index = pick { $0.vendorNumber == cgVendor && !screenName.isEmpty
                    && ($0.name ?? "").localizedCaseInsensitiveContains(screenName) }
            }
            if index == nil { index = pick { $0.vendorNumber == cgVendor } }
            if let index { used.insert(index) }
            let edid = index.map { entries[$0] }

            let vendor = edid.map { entry -> String in
                entry.manufacturer.isEmpty ? String(format: "0x%04X", cgVendor)
                    : String(format: "0x%04X（%@）", cgVendor, entry.manufacturer)
            } ?? String(format: "0x%04X", cgVendor)
            let model = edid.map { $0.productHex } ?? String(format: "0x%04X", cgModel)
            // 不少屏（DIY 面板、改过 EDID 的）型号码写 0xFFFF，名称却正常；
            // 这时把 0xFC 名称当型号兜底，报告里就不会出现「有厂商、没型号」
            let modelFallback: String? = (model == "0xFFFF" || model == "0x0000")
                ? edid?.name.flatMap { $0.isEmpty ? nil : $0 } : nil

            return InventoryDisplay(
                kind: "显示器",
                name: names[id] ?? edid?.name ?? (builtIn ? "内建显示屏" : "外接显示器"),
                vendor: vendor,
                model: model,
                modelFallback: modelFallback,
                widthPixels: CGDisplayPixelsWide(id),
                heightPixels: CGDisplayPixelsHigh(id),
                isBuiltIn: builtIn,
                isMain: CGDisplayIsMain(id) != 0,
                note: builtIn ? "本机内建屏" : nil
            )
        }
    }

    /// NSScreen 只能在主线程读；不在主线程就退回通用名称
    private static func screenNames() -> [CGDirectDisplayID: String] {
        guard Thread.isMainThread else { return [:] }
        var map: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            map[CGDirectDisplayID(number.uint32Value)] = screen.localizedName
        }
        return map
    }

    // MARK: - 连接方式

    /// IOKit 报的传输名统一成人能读的说法：蓝牙、HID over I2C 这些别只写个英文单词
    static func normalizeTransport(_ raw: String) -> String {
        switch raw.lowercased() {
        case "usb", "usbhost", "usb host": return "USB"
        case "bluetooth": return "蓝牙"
        case "bluetoothlowenergy", "bluetooth le", "ble": return "蓝牙 LE"
        case "spi": return "SPI（HID over SPI）"
        case "i2c": return "I2C（HID over I2C）"
        case "fifo": return "FIFO"
        case "", "-": return "未知"
        default: return raw
        }
    }

    // MARK: - USB 设备树

    /// 扫 USB 设备树：不要求暴露 HID，耳机、显示器集线器、扩展坞都在这里
    private static func scanUSB(hidDevices: [InventoryDevice]) -> [InventoryUSB] {
        var entries: [InventoryUSB] = []
        var seen = Set<String>()

        for className in ["IOUSBHostDevice", "IOUSBDevice"] {
            guard let matching = IOServiceMatching(className) else { continue }
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iterator) }

            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                func int(_ key: String) -> Int {
                    (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? NSNumber)?.intValue ?? 0
                }
                func str(_ key: String) -> String {
                    (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? String) ?? ""
                }
                let vid = int("idVendor")
                let pid = int("idProduct")
                guard vid != 0 || pid != 0 else { continue }
                let product = str("USB Product Name")
                let manufacturer = str("USB Vendor Name")
                // 同型号两台设备（比如两个一样的 Hub）物理位置不同，层级要参与去重
                let depth = usbDepth(service)
                let key = String(format: "%04X:%04X:%@:%d", vid, pid, product, depth)
                guard seen.insert(key).inserted else { continue }

                let hidHit = hidDevices.first { $0.vid == String(format: "%04X", vid) && $0.pid == String(format: "%04X", pid) }
                let deviceClass = int("bDeviceClass")
                let kind = hidHit?.kind ?? nameKind(product) ?? usbClassKind(deviceClass, product: product)

                entries.append(InventoryUSB(
                    kind: kind,
                    product: product.isEmpty ? "未命名 USB 设备" : product,
                    manufacturer: manufacturer.isEmpty ? "未知厂商" : manufacturer,
                    vid: String(format: "%04X", vid),
                    pid: String(format: "%04X", pid),
                    bcdDevice: String(format: "0x%04X", int("bcdDevice")),
                    speed: usbSpeed(int("Device Speed")),
                    deviceClass: usbClassText(deviceClass),
                    inHID: hidHit != nil,
                    depth: depth
                ))
            }
        }
        return entries.sorted { lhs, rhs in
            let li = kindOrder.firstIndex(of: lhs.kind) ?? 99
            let ri = kindOrder.firstIndex(of: rhs.kind) ?? 99
            if li != ri { return li < ri }
            return lhs.product.localizedStandardCompare(rhs.product) == .orderedAscending
        }
    }

    /// 往上数还有几级 USB 设备在祖先链上（Hub 越多层数越大）
    private static func usbDepth(_ service: io_registry_entry_t) -> Int {
        var depth = 0
        var current = service
        IOObjectRetain(current)
        while depth < 8 {
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS, parent != 0 else {
                IOObjectRelease(current)
                return depth
            }
            var buffer = [CChar](repeating: 0, count: 128)
            IOObjectGetClass(parent, &buffer)
            let name = String(cString: buffer)
            IOObjectRelease(current)
            current = parent
            if name == "IOUSBHostDevice" || name == "IOUSBDevice" {
                depth += 1
            } else if name == "IOUSBHostController" || name == "AppleUSBHostController" || name == "IOUSBController" {
                break
            }
        }
        IOObjectRelease(current)
        return depth
    }

    /// 蓝牙授权状态：没授权时 pairedDevices() 只会静默返回空，必须单独说清楚
    static func bluetoothAuthText() -> String {
        switch CBCentralManager.authorization {
        case .allowedAlways: return "已授权"
        case .denied: return "已拒绝"
        case .restricted: return "受限"
        case .notDetermined: return "未决定"
        @unknown default: return "未知"
        }
    }

    private static func usbSpeed(_ code: Int) -> String {
        switch code {
        case 0: return "低速 1.5Mbps"
        case 1: return "全速 12Mbps"
        case 2: return "高速 480Mbps"
        case 3: return "超速 5Gbps"
        case 4: return "超速+ 10Gbps"
        default: return "未知（\(code)）"
        }
    }

    private static func usbClassText(_ code: Int) -> String {
        switch code {
        case 0x00: return "复合/按接口定义"
        case 0x01: return "音频"
        case 0x02: return "通信"
        case 0x03: return "HID"
        case 0x07: return "打印机"
        case 0x08: return "大容量存储"
        case 0x09: return "集线器"
        case 0x0E: return "视频"
        case 0x0B: return "智能卡"
        case 0xE0: return "无线"
        case 0xEF: return "复合设备"
        case 0xFF: return "厂商自定义"
        default: return String(format: "0x%02X", code)
        }
    }

    private static func usbClassKind(_ code: Int, product: String = "") -> String {
        let name = product.lowercased()
        if name.contains("bluetooth") { return "蓝牙适配器" }
        switch code {
        case 0x01: return "耳机"        // 音频类：Alienware 耳机常只暴露音频接口
        case 0x08: return "存储"        // 大容量存储
        case 0x09: return "集线器"      // 集线器是桥接件，不计入设备分类
        case 0xE0: return "网络"        // 无线/网卡
        default: 
            if name.contains("storage") || name.contains("disk") || name.contains("ssd") || name.contains("reader") { return "存储" }
            if name.contains("hub") { return "集线器" }
            if name.contains("lan") || name.contains("ethernet") { return "网络" }
            return "其它 USB"
        }
    }

    // MARK: - 蓝牙

    /// 已配对的蓝牙设备：只看名字、设备大类、SDP 服务名，地址不采集
    private static func scanBluetooth() -> [InventoryBluetooth] {
        guard let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else { return [] }
        return paired.compactMap { device -> InventoryBluetooth? in
            let name = device.name ?? device.addressString
            guard let name, !name.isEmpty else { return nil }
            let cod = device.classOfDevice
            let services = (device.services as? [IOBluetoothSDPServiceRecord])?
                .compactMap { $0.getServiceName() }
                .joined(separator: " / ") ?? ""
            return InventoryBluetooth(
                kind: bluetoothKind(cod),
                name: name,
                classOfDevice: String(format: "0x%06X", cod),
                services: services.isEmpty ? "未读到" : services,
                connected: device.isConnected()
            )
        }
        .sorted { ($0.connected ? 1 : 0, $0.name) > ($1.connected ? 1 : 0, $1.name) }
    }

    /// 蓝牙设备大类（Class of Device）：0x01 电脑 / 0x04 音视频 / 0x05 外设
    private static func bluetoothKind(_ cod: UInt32) -> String {
        let major = Int((cod >> 8) & 0x1F)
        let minor = Int((cod >> 2) & 0x3F)
        switch major {
        case 0x04:
            return "耳机"
        case 0x05:
            switch minor {
            case 0x10: return "键盘"
            case 0x20, 0x40: return "鼠标"
            case 0x30: return "键鼠套装"
            default: return "蓝牙设备"
            }
        case 0x01, 0x02:
            return "蓝牙设备"
        default:
            return "蓝牙设备"
        }
    }

    /// 产品名关键字判定（HID 分类与 USB 分类共用）
    private static func nameKind(_ product: String) -> String? {
        let name = product.lowercased()
        let headsetWords = ["headset", "headphone", "earbud", "耳机"]
        if headsetWords.contains(where: { name.contains($0) }) { return "耳机" }
        // 触控板要排在鼠标前面：Magic Trackpad 的 usage 与鼠标一样是 0x01/0x02
        if name.contains("touchpad") || name.contains("trackpad") || name.contains("触控板") { return "触控板" }
        if name.contains("keyboard") || name.contains("键盘") { return "键盘" }
        if name.contains("mouse") || name.contains("鼠标") { return "鼠标" }
        if name.contains("monitor") || name.contains("display") || name.contains("显示器") { return "显示器" }
        if name.contains("camera") || name.contains("webcam") || name.contains("摄像头") { return "摄像头" }
        if name.contains("gamepad") || name.contains("controller") { return "手柄" }
        return nil
    }

    // MARK: - IOKit 取值

    private static func intProp(_ dev: IOHIDDevice, _ key: String) -> Int {
        (IOHIDDeviceGetProperty(dev, key as CFString) as? NSNumber)?.intValue ?? 0
    }

    private static func strProp(_ dev: IOHIDDevice, _ key: String) -> String {
        (IOHIDDeviceGetProperty(dev, key as CFString) as? String) ?? ""
    }
}
