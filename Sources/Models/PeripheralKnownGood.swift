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

    /// 内置兜底：资源文件缺失或被改坏时仍能工作
    static let builtin: [Profile] = [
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

    /// 优先读 Resources/peripheral-known-good.json，缺失/解析失败退回内置表
    static let all: [Profile] = {
        guard let url = Bundle.main.url(forResource: "peripheral-known-good", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let decoded = decode(data: data), !decoded.isEmpty
        else { return builtin }
        return decoded
    }()

    private struct FileProfile: Decodable {
        var vid: String
        var pid: String
        var shortName: String
        var name: String
        var channel: String
        var payloadLength: Int
        var reportID: Int
        var verifiedSingleColor: Bool
        var verifiedReset: Bool
        var note: String
    }

    private struct FileRoot: Decodable {
        var profiles: [FileProfile]
    }

    /// 纯函数：把 JSON 解成档案表，便于自检
    static func decode(data: Data) -> [Profile]? {
        guard let root = try? JSONDecoder().decode(FileRoot.self, from: data) else { return nil }
        return root.profiles.compactMap { p in
            guard let vid = parseHex(p.vid), let pid = parseHex(p.pid),
                  p.payloadLength > 0, p.reportID >= 0
            else { return nil }
            return Profile(vid: vid, pid: pid, name: p.name, shortName: p.shortName,
                           channel: p.channel, payloadLength: p.payloadLength, reportID: p.reportID,
                           verifiedSingleColor: p.verifiedSingleColor, verifiedReset: p.verifiedReset,
                           note: p.note)
        }
    }

    static func parseHex(_ s: String) -> Int? {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        let body = trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X")
            ? String(trimmed.dropFirst(2)) : trimmed
        return Int(body, radix: 16)
    }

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

/// 已知会抢 HID 灯控的软件：只用来提前提示，不假装能检测内核级独占
enum PeripheralOccupancy {
    private static let rivals: [(key: String, label: String)] = [
        ("awcc", "Alienware Command Center"),
        ("alienware command center", "Alienware Command Center"),
        ("synapse", "Razer Synapse"),
        ("icue", "Corsair iCUE"),
        ("ghub", "Logitech G HUB"),
        ("openrgb", "OpenRGB"),
        ("signalrgb", "SignalRGB")
    ]

    /// 从进程名里挑出可能占灯的软件（大小写不敏感）
    static func conflicts(in processNames: [String]) -> [String] {
        var hits: [String] = []
        for name in processNames {
            let lower = name.lowercased()
            for r in rivals where lower.contains(r.key) && !hits.contains(r.label) {
                hits.append(r.label)
            }
        }
        return hits
    }

    static func hint(for names: [String]) -> String? {
        let hits = conflicts(in: names)
        guard !hits.isEmpty else { return nil }
        return "检测到 \(hits.joined(separator: "、")) 正在运行；写灯报 0xE00002C5 时先退出它"
    }
}
