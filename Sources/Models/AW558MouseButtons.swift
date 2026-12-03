//
//  AW558MouseButtons.swift
//  AlienMAC
//
//  实测结论（v2.21.3，12000 点、20 ms 间隔）：厂商通道 17/00 的 payload[0] 恒为 0x01，
//  按键按下/松开都不改变它——按键状态不在那条通道上。
//  按键真正的出处是标准 HID 鼠标接口（Usage Page 0x01 / Usage 0x02）的按键位图。
//

import Foundation

enum AW558MouseButtons {
    /// 标准 HID 鼠标报告第一字节的按键位图 → 键名；0x00 表示没有按下
    static func names(for mask: UInt8) -> [String] {
        var names: [String] = []
        let table: [(UInt8, String)] = [
            (0x01, "左键"), (0x02, "右键"), (0x04, "中键"),
            (0x08, "侧键4"), (0x10, "侧键5"), (0x20, "侧键6"),
            (0x40, "侧键7"), (0x80, "侧键8")
        ]
        for (bit, name) in table where mask & bit != 0 { names.append(name) }
        return names
    }

    /// 位图 → 一行可读文本
    static func describe(_ mask: UInt8) -> String {
        let names = names(for: mask)
        if names.isEmpty { return "0x00 无按键" }
        return "0x" + String(format: "%02X", mask) + " " + names.joined(separator: "+")
    }
}

/// 一段时间内从标准鼠标接口采到的按键位图分布
struct AW558MouseButtonWatch {
    private(set) var counts: [UInt8: Int] = [:]
    private(set) var order: [UInt8] = []
    private(set) var reports: Int = 0
    /// 匹配到的鼠标接口数量 / 成功打开的数量（用于区分「没打开」和「没人按」）
    var matchedDevices: Int = 0
    var openedDevices: Int = 0
    /// 打开失败时记下的系统错误码（打不开通常是权限，不是设备问题）
    var openErrorCode: String = ""

    init() {}

    mutating func record(_ mask: UInt8?) {
        guard let mask else { return }
        reports += 1
        if counts[mask] == nil { order.append(mask) }
        counts[mask, default: 0] += 1
    }

    var isEmpty: Bool { counts.isEmpty }

    /// 按下过的组合（排除 0x00 空闲态），按首次出现顺序
    var pressedMasks: [UInt8] { order.filter { $0 != 0x00 } }

    func table() -> [String] {
        order.map { mask in
            "\(AW558MouseButtons.describe(mask))  出现 \(counts[mask] ?? 0) 次"
        }
    }

    func summary() -> String {
        if matchedDevices == 0 { return "没匹配到鼠标接口（04CA:00A5 的标准 HID 鼠标接口不可见）" }
        if openedDevices == 0 {
            return openErrorCode.isEmpty
                ? "匹配到 \(matchedDevices) 个接口，但都打不开"
                : "匹配到 \(matchedDevices) 个接口，但打不开：\(openErrorCode)"
        }
        if reports == 0 { return "已打开 \(openedDevices) 个接口，但这段时间没有任何报告（鼠标没动也没按）" }
        if pressedMasks.isEmpty { return "收到 \(reports) 份报告，但全程没有按键按下" }
        return "采集 \(reports) 份报告 · 检出 \(pressedMasks.count) 种按键组合"
    }
}
