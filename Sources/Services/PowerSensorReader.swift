//
//  PowerSensorReader.swift
//  AlienMAC
//
//  温度以外的电源类传感器：电池、电池电流、电源适配器。
//
//  为什么不用 SMC 键：M 系上 B0AC / B0AV 这一族单位不统一（同一台机器上电流按 1/10 mA、
//  电压按 mV，另一台又换标度），照字面解码会给出「20 A 电池电流」这种物理上不可能的数。
//  IOAppleSmartBattery 的属性含义在 Intel 与 Apple Silicon 上都是固定的，读数不随机型漂移，
//  所以电池这一类统一走 IOKit；SMC 只保留它擅长的电压 / 功耗 / 风扇那几路。
//
//  读不到就返回空数组：台式机（iMac）没有电池节点，界面上这一整类不出现，
//  而不是显示一堆 0 让人以为电池坏了。
//

import Foundation
import IOKit

enum PowerSensorReader {

    /// 电池与适配器读数，直接组装成面板要的行
    static func hits() -> [SMCReader.KeyHit] {
        guard let props = smartBattery() else { return [] }
        var rows: [SMCReader.KeyHit] = []

        func number(_ key: String) -> Double? {
            if let n = props[key] as? NSNumber { return n.doubleValue }
            return nil
        }
        func flag(_ key: String) -> Bool { (props[key] as? NSNumber)?.boolValue ?? false }

        // ---- 电池 ----
        // 电量：CurrentCapacity / MaxCapacity 是百分比，两个都是 0–100 的整数
        if let cur = number("CurrentCapacity"), let max = number("MaxCapacity"), max > 0 {
            let pct = cur / max * 100
            rows.append(SMCReader.KeyHit(key: "CurrentCapacity", label: "剩余电量",
                                         value: String(format: "%.0f %%", pct), group: .battery))
        }
        // 容量：设计容量是出厂标称，满充容量是当前实际能装多少，两者相除就是健康度
        let design = number("DesignCapacity")
        let fullCapacity = number("AppleRawMaxCapacity") ?? number("NominalChargeCapacity")
        if let fullCapacity {
            rows.append(SMCReader.KeyHit(key: "AppleRawMaxCapacity", label: "满充容量",
                                         value: String(format: "%.0f mAh", fullCapacity), group: .battery))
        }
        if let design {
            rows.append(SMCReader.KeyHit(key: "DesignCapacity", label: "设计容量",
                                         value: String(format: "%.0f mAh", design), group: .battery))
        }
        if let design, let fullCapacity, design > 0 {
            rows.append(SMCReader.KeyHit(key: "DesignCapacity", label: "电池健康",
                                         value: String(format: "%.0f %%", min(100, fullCapacity / design * 100)),
                                         group: .battery))
        }
        if let cycles = number("CycleCount") {
            rows.append(SMCReader.KeyHit(key: "CycleCount", label: "循环次数",
                                         value: String(format: "%.0f 次", cycles), group: .battery))
        }
        // 电池温度：AppleSmartBattery 给的是十分之一开尔文（3034 → 30.3℃）
        if let raw = number("Temperature"), raw > 2000, raw < 4000 {
            rows.append(SMCReader.KeyHit(key: "Temperature", label: "电池温度",
                                         value: String(format: "%.1f ℃", raw / 10 - 273.15),
                                         group: .battery))
        }
        if let v = number("Voltage"), v > 100 {
            rows.append(SMCReader.KeyHit(key: "Voltage", label: "电池电压",
                                         value: String(format: "%.2f V", v / 1000), group: .battery))
        }
        // 剩余时间只在放电时由系统估算；插电时这个字段会是极大值，只收 24 小时以内的
        if let mins = number("TimeRemaining"), mins > 0, mins < 1440 {
            let h = Int(mins) / 60
            let m = Int(mins) % 60
            rows.append(SMCReader.KeyHit(key: "TimeRemaining", label: "预计可用",
                                         value: h > 0 ? "\(h) 小时 \(m) 分" : "\(m) 分", group: .battery))
        }

        // ---- 电流 ----
        // Amperage 单位 mA，放电为负。直接显示 -1.06 A 会让人以为是故障，所以把方向写进值里
        if let ma = number("Amperage") {
            let amp = ma / 1000
            let direction = amp < -20 ? "放电" : (amp > 20 ? "充电" : "待机")
            rows.append(SMCReader.KeyHit(key: "Amperage", label: "电池电流",
                                         value: String(format: "%.2f A · %@", abs(amp), direction),
                                         group: .current))
        }

        // ---- 电源适配器 ----
        let external = flag("ExternalConnected")
        let charging = flag("IsCharging")
        let fullyCharged = flag("FullyCharged")
        rows.append(SMCReader.KeyHit(key: "ExternalConnected", label: "供电方式",
                                     value: external ? "接电源" : "仅电池", group: .adapter))
        rows.append(SMCReader.KeyHit(key: "IsCharging", label: "充电状态",
                                     value: charging ? "充电中" : (fullyCharged ? "已充满" : "未充电"),
                                     group: .adapter))
        // 适配器功率在 AdapterDetails 里，未插电时这个字典只有一个 FamilyCode=0
        if let adapter = props["AdapterDetails"] as? [String: Any],
           let watts = (adapter["Watts"] as? NSNumber)?.doubleValue, watts > 0 {
            rows.append(SMCReader.KeyHit(key: "AdapterDetails", label: "适配器功率",
                                         value: String(format: "%.0f W", watts), group: .adapter))
        }
        if let details = props["ChargerData"] as? [String: Any],
           let v = (details["ChargingVoltage"] as? NSNumber)?.doubleValue, v > 1000 {
            rows.append(SMCReader.KeyHit(key: "ChargerData", label: "充电电压",
                                         value: String(format: "%.2f V", v / 1000), group: .adapter))
        }
        return rows
    }

    /// 取第一个 AppleSmartBattery 节点的属性；台式机没有这个节点
    private static func smartBattery() -> [String: Any]? {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"), &iter) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iter) }
        let entry = IOIteratorNext(iter)
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        var unmanaged: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(entry, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = unmanaged?.takeRetainedValue() as? [String: Any] else { return nil }
        return dict
    }
}
