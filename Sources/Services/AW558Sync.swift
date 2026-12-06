//
//  AW558Sync.swift
//  AlienMAC
//
//  AW558 参数的共享状态：控制台界面、手机网页、局域网互控三处共用一份设置，
//  避免面板里的改动只活在面板自己的 @State 里。
//

import Foundation
import SwiftUI
import Combine

final class AW558Sync: ObservableObject {

    static let shared = AW558Sync()

    @Published private(set) var settings = AW558ControlSettings()
    @Published private(set) var revision = 0
    @Published private(set) var deviceName: String?

    private(set) var vid = 0
    private(set) var pid = 0
    var present: Bool { vid != 0 }

    // MARK: 连接设备

    func attach(vid: Int, pid: Int, name: String) {
        guard self.vid != vid || self.pid != pid else { return }
        self.vid = vid
        self.pid = pid
        self.deviceName = name
        settings = AW558SettingsStore.load(vid: vid, pid: pid)
        revision += 1
    }

    func detach() {
        guard present else { return }
        vid = 0
        pid = 0
        deviceName = nil
        revision += 1
    }

    /// 从外设列表里找 AW558；找不到就标成未接入，避免把别人的参数当成自己的
    func syncWithMonitor() {
        let devices = PeripheralMonitor.shared.devices
        // 调试用：没有真鼠标时也可以验证互控载荷（ALIENMAC_AW558_VIRTUAL=1）
        if ProcessInfo.processInfo.environment["ALIENMAC_AW558_VIRTUAL"] == "1" {
            attach(vid: 0x04CA, pid: 0x00A5, name: "AW558（虚拟）")
            return
        }
        if let mouse = devices.first(where: { $0.product.uppercased().contains("AW558") })
            ?? devices.first(where: { $0.vendorID == 0x04CA && $0.productID == 0x00A5 }) {
            attach(vid: mouse.vendorID, pid: mouse.productID, name: mouse.product)
        } else if !devices.isEmpty {
            detach()
        }
    }

    // MARK: 面板改动

    func update(from new: AW558ControlSettings, vid: Int, pid: Int, name: String? = nil) {
        self.vid = vid
        self.pid = pid
        if let name { self.deviceName = name }
        let clean = new.sanitized()
        AW558SettingsStore.save(clean, vid: vid, pid: pid)
        guard clean != settings else { return }
        settings = clean
        revision += 1
    }

    // MARK: 同步载荷

    /// 给网页/对端看的一小份摘要，不含宏序列
    func payload() -> [String: Any]? {
        syncWithMonitor()
        guard present else { return nil }
        return Self.payload(settings: settings, name: deviceName ?? "AW558")
    }

    /// 把任意一份参数打包成互控载荷（本机没插鼠标时也能用，供远程控制）
    static func payload(settings: AW558ControlSettings, name: String) -> [String: Any] {
        let s = settings.sanitized()
        return [
            "name": name,
            "dpi": s.dpiValues,
            "dpiY": s.dpiYValues,
            "enabled": s.dpiEnabled,
            "separateXY": s.separateXY,
            "reportRate": s.reportRateIndex,
            "brightness": s.brightness,
            "effect": s.effectRaw,
            "color1": s.color1,
            "color2": s.color2,
            "tempo": s.tempo,
            // 毫秒是节奏的真值：对端只有三档时也能拿到完整口径，
            // HA 侧 number 写的连续值不会在跨机同步时被抹平成档位
            "tempoMs": s.tempoMsResolved
        ]
    }

    /// 对端推来的载荷 → 设置对象
    static func settings(from dict: [String: Any], base: AW558ControlSettings = AW558ControlSettings()) -> AW558ControlSettings {
        var s = base
        if let v = dict["dpi"] as? [Int] { s.dpiValues = AW558ControlSettings.normalizedDPI(v) }
        if let v = dict["dpiY"] as? [Int] { s.dpiYValues = AW558ControlSettings.normalizedDPI(v) }
        if let v = dict["enabled"] as? [Bool], v.count == 5 { s.dpiEnabled = v }
        if let v = dict["separateXY"] as? Bool { s.separateXY = v }
        if let v = dict["reportRate"] as? Int { s.reportRateIndex = v }
        if let v = dict["brightness"] as? Int { s.brightness = v }
        if let v = dict["effect"] as? Int { s.effectRaw = v }
        if let v = dict["color1"] as? String { s.color1 = v.uppercased() }
        if let v = dict["color2"] as? String { s.color2 = v.uppercased() }
        if let v = dict["tempo"] as? Int { s.tempo = v }
        // 先按档位兜底，再用毫秒覆盖；sanitized 会以毫秒为准重算档位
        if let v = dict["tempoMs"] as? Int { s.tempoMs = v }
        return s.sanitized()
    }

    /// 套用对端推来的 AW558 参数；本地接了鼠标就把参数写到硬件
    @discardableResult
    func applyRemote(_ dict: [String: Any]) -> Bool {
        syncWithMonitor()
        // 没接鼠标的机器也要收下这份参数：3D 模型的灯条要跟着对端的颜色/光效走
        let s = Self.settings(from: dict, base: settings)
        let storeVid = present ? vid : 0x04CA
        let storePid = present ? pid : 0x00A5
        AW558SettingsStore.save(s, vid: storeVid, pid: storePid)
        settings = s
        revision += 1
        guard present else { return false }
        _ = AW558Console.applyAll(s, vid: vid, pid: pid)
        return true
    }

    /// 把当前参数写回鼠标（面板上的「应用全部」也走这条）
    func applyToHardware() {
        guard present else { return }
        _ = AW558Console.applyAll(settings, vid: vid, pid: pid)
    }
}
