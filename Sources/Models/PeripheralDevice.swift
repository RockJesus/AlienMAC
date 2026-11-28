//
//  PeripheralDevice.swift
//  AlienMAC
//
//  外设 V8：Alienware / Dell 外设识别结果
//

import Foundation

/// 一个 HID 外设（键盘、鼠标、耳机底座等）
struct PeripheralDevice: Identifiable, Hashable {
    var id: UInt64
    var product: String
    var manufacturer: String
    var vendorID: Int
    var productID: Int
    var usagePage: Int
    var usage: Int
    var maxInputReportSize: Int
    var transport: String

    /// 笔记本内置灯控：VID 187C 且落在 AWCC 的机身 PID 表里
    /// （0x511–0x530 这一族都算机身；0x515 鼠标 / 0x516 键盘仍按外设处理）
    var isBuiltIn: Bool {
        AlienChassisPIDs.isBuiltInLighting(vendorID: vendorID, productID: productID)
    }

    /// 命中的 AWCC PID 模块（传输方式、能力位）
    var chassisModule: AlienChassisPID? {
        AlienChassisPIDs.info(pid: productID)
    }

    /// 未收录的 Alienware PID：按 AWCC 的 Generic / Unsupported 兜底
    var fallbackNote: String? {
        guard vendorID == 0x187C || vendorID == 0x0955 else { return nil }
        guard chassisModule == nil, !isBuiltIn else { return nil }
        return AlienChassisPIDs.fallbackNote(vendorID: vendorID, productID: productID)
    }

    /// AWCC 里的外设大类（PID 表优先，其次按产品名粗分）
    var category: String {
        if let module = chassisModule { return module.kind.rawValue }
        let name = product.lowercased()
        if name.contains("mouse") { return "鼠标" }
        if name.contains("keyboard") { return "键盘" }
        if name.contains("headset") || name.contains("headphone") { return "耳机" }
        return "HID"
    }

    /// 设备库里命中的授权条目（VID/PID 精确匹配）
    var catalogDevice: CatalogDevice? {
        PeripheralCatalog.shared.device(vid: vendorID, pid: productID)
    }

    /// 带官方元数据的型号（灯区、宏键、按键名）
    var catalogProfile: CatalogModelProfile? {
        guard let hit = catalogDevice else { return nil }
        return PeripheralCatalog.shared.models[hit.model]
    }

    /// 官方型号名；设备库没收录时退回系统产品名
    var catalogModel: String {
        catalogDevice?.model ?? product
    }

    /// 官方灯区数量
    var ledCount: Int {
        catalogProfile?.leds.count ?? 0
    }

    var vidPid: String {
        String(format: "%04X:%04X", vendorID, productID)
    }

    var usageText: String {
        String(format: "0x%02X / 0x%02X", usagePage, usage)
    }
}
