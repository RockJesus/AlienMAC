//
//  PeripheralKnownGood.swift
//  AlienMAC
//
//  已验证外设档案与「上次颜色」记忆。
//
//  背景：AW558（04CA:00A5）在 iMac 上实测走 000C/01 的 64 字节 Output、reportID 0，
//  通道评分只是"猜"，这里把猜出来的结论固化成档案：命中就第一个试，失败再退回评分。
//  颜色不存设备（鼠标断电即回默认），所以 App 侧记最后一次成功应用的颜色，插拔/唤醒后重放。
//

import Foundation

enum PeripheralKnownGood {
    struct Profile: Equatable {
        var vid: Int
        var pid: Int
        var name: String
        var shortName: String
        var channel: String      // "000C/01"
        var payloadLength: Int
        var reportID: Int
        /// 只有单色路径在真机上验证过
        var verifiedSingleColor: Bool
        /// 恢复默认/关灯属于实验项
        var verifiedReset: Bool
        var note: String
    }

    static let all: [Profile] = [
        Profile(vid: 0x04CA, pid: 0x00A5,
                name: "Alienware Advanced Gaming Mouse AW558",
                shortName: "AW558",
                channel: "000C/01",
                payloadLength: 64,
                reportID: 0,
                verifiedSingleColor: true,
                verifiedReset: false,
                note: "iMac 实测：消费控制接口 000C/01，64B output，reportID 0")
    ]

    static func profile(vid: Int, pid: Int) -> Profile? {
        all.first { $0.vid == vid && $0.pid == pid }
    }

    static func hasVerifiedSingleColor(vid: Int, pid: Int) -> Bool {
        profile(vid: vid, pid: pid)?.verifiedSingleColor == true
    }
}

/// 上次成功应用的单色（只存 RGB + 亮度，不存帧）
enum PeripheralLastColor {
    struct Entry: Codable, Equatable {
        var r: Int
        var g: Int
        var b: Int
        var brightness: Int
    }

    static func key(vid: Int, pid: Int) -> String {
        String(format: "%04X:%04X", vid, pid)
    }

    final class Store {
        static let shared = Store()

        private let defaultsKey = "peripheralLastColor"
        private let defaults: UserDefaults
        private var entries: [String: Entry] = [:]

        init(defaults: UserDefaults = .standard) {
            self.defaults = defaults
            if let data = defaults.data(forKey: defaultsKey),
               let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
                entries = decoded
            }
        }

        func entry(vid: Int, pid: Int) -> Entry? {
            entries[key(vid: vid, pid: pid)]
        }

        func remember(_ entry: Entry, vid: Int, pid: Int) {
            let k = key(vid: vid, pid: pid)
            guard entries[k] != entry else { return }
            entries[k] = entry
            save()
        }

        func forget(vid: Int, pid: Int) {
            entries.removeValue(forKey: key(vid: vid, pid: pid))
            save()
        }

        private func save() {
            guard let data = try? JSONEncoder().encode(entries) else { return }
            defaults.set(data, forKey: defaultsKey)
        }
    }

    /// 插拔/唤醒后重放：纯逻辑，便于自检
    static func shouldRestore(vid: Int, pid: Int, autoEnabled: Bool) -> Bool {
        autoEnabled && PeripheralKnownGood.hasVerifiedSingleColor(vid: vid, pid: pid)
            && Store.shared.entry(vid: vid, pid: pid) != nil
    }
}
