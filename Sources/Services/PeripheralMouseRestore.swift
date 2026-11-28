//
//  PeripheralMouseRestore.swift
//  AlienMAC
//
//  AW558 不存灯效：拔插、睡眠唤醒都会回到出厂灯色。
//  这里在设备重新出现时把最后一次成功应用的颜色重放一遍。
//  只在已验证档案（单色路径）上启用，失败不重试，避免插拔瞬间连撞接口。
//

import Foundation

enum PeripheralMouseRestore {
    static let autoKey = "peripheralMouseAutoRestore"

    static var autoEnabled: Bool {
        UserDefaults.standard.object(forKey: autoKey) as? Bool ?? true
    }

    /// 是否有可重放的状态（不触发写入）
    static func canRestore(vid: Int, pid: Int) -> Bool {
        PeripheralKnownGood.hasVerifiedSingleColor(vid: vid, pid: pid)
            && PeripheralLastColor.Store.shared.entry(vid: vid, pid: pid) != nil
    }

    /// 立即重放，返回回执；没有状态或未启用返回 nil
    @discardableResult
    static func restoreNow(vid: Int, pid: Int) -> String? {
        guard autoEnabled, canRestore(vid: vid, pid: pid),
              let entry = PeripheralLastColor.Store.shared.entry(vid: vid, pid: pid)
        else { return nil }
        let frame = FXMouseCodec.singleColor(r: entry.r, g: entry.g, b: entry.b, brightness: entry.brightness)
        let outcome = PeripheralLightSender.send(payload: frame, vid: vid, pid: pid)
        return "重放上次颜色 \(entry.r),\(entry.g),\(entry.b)：\(outcome.message)"
    }

    /// 延后重放：设备刚接入时接口还没稳定，等半秒再写
    static func scheduleRestore(vid: Int, pid: Int, delay: Double = 0.6, completion: ((String) -> Void)? = nil) {
        guard autoEnabled, canRestore(vid: vid, pid: pid) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard let line = restoreNow(vid: vid, pid: pid) else { return }
            NSLog("AlienMAC 外设自动重放：\(line)")
            completion?(line)
        }
    }

    /// 记录一次成功应用（只在 rc=0 后调用；rc 不可信，但仍是唯一可用信号）
    static func remember(r: Int, g: Int, b: Int, brightness: Int, vid: Int, pid: Int) {
        PeripheralLastColor.Store.shared.remember(
            .init(r: r, g: g, b: b, brightness: brightness), vid: vid, pid: pid)
    }
}
