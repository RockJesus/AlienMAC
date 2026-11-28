//
//  AWCCModelCodes.swift
//  AlienMAC
//
//  固件型号名 → AWCC 资源名（DataID 3 = MODEL_NAME 的返回值）
//
//  表来自 AWCC 4.8.23 的 AlienFX.Communication.Core / Models.xml：
//  设备自报的是 F17S / M17xR3 / Alienware17R4 这类短码，AWCC 再用它挑灯区资源。
//  macOS 侧先用它对上机型，比按 USB ProductName 猜准得多（ProductName 里常只有
//  "Alienware" 甚至被系统改写成 "USB Composite Device"）。
//

import Foundation

struct AWCCModelCodeEntry: Codable, Hashable, Identifiable {
    var code: String
    var resource: String
    var id: String { code }
}

enum AWCCModelCodes {

    /// 纯解析（自检里不依赖 Bundle）
    static func decode(data: Data) -> [AWCCModelCodeEntry]? {
        struct File: Codable { var entries: [AWCCModelCodeEntry] }
        return try? JSONDecoder().decode(File.self, from: data).entries
    }

    /// 从 App 包里的 awcc-model-codes.json 读表
    static let shared: [AWCCModelCodeEntry] = {
        let bundle = Bundle.main
        let urls = [
            bundle.url(forResource: "awcc-model-codes", withExtension: "json"),
            bundle.url(forResource: "awcc-model-codes", withExtension: "json", subdirectory: "Resources")
        ]
        for case let url? in urls {
            if let data = try? Data(contentsOf: url), let entries = decode(data: data) {
                return entries
            }
        }
        return []
    }()

    /// 规范化固件回包：去掉不可打印字节、空白与结尾的 0
    static func normalize(_ raw: String) -> String {
        let cleaned = raw.unicodeScalars
            .filter { $0.value >= 0x20 && $0.value <= 0x7E }
            .map(String.init)
            .joined()
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 从一段 ASCII 里取型号短码：优先整段命中表项，其次取表里出现过的子串
    /// （某些固件会在前后带版本号或填充）
    static func code(in raw: String, table: [AWCCModelCodeEntry] = AWCCModelCodes.shared) -> String? {
        let text = normalize(raw)
        guard !text.isEmpty else { return nil }
        if let exact = table.first(where: { $0.code.caseInsensitiveCompare(text) == .orderedSame }) {
            return exact.code
        }
        // 最长优先，避免 "M17x" 抢先命中 "M17xR3"
        let sorted = table.sorted { $0.code.count > $1.code.count }
        for entry in sorted where text.range(of: entry.code, options: .caseInsensitive) != nil {
            return entry.code
        }
        return nil
    }

    /// 从 12 字节回包里取可打印 ASCII（跳过 report ID 与 0 填充）
    static func ascii(fromReport buf: [UInt8]) -> String? {
        var bytes = buf.dropFirst()
        while let first = bytes.first, first == 0x00 || first == 0x02 {
            bytes = bytes.dropFirst()
        }
        let printable = bytes.filter { $0 >= 0x20 && $0 <= 0x7E }
        guard printable.count >= 3 else { return nil }
        return String(decoding: printable, as: UTF8.self)
    }

    /// 型号短码对应哪个 AWCC 机型资源（表里没有就 nil）
    static func resource(for code: String, table: [AWCCModelCodeEntry] = AWCCModelCodes.shared) -> String? {
        table.first { $0.code.caseInsensitiveCompare(code) == .orderedSame }?.resource
    }

    /// 反向查询：某个 AWCC 机型资源有哪些固件短码（机型库里显示用）
    static func codes(forResource resource: String, table: [AWCCModelCodeEntry] = AWCCModelCodes.shared) -> [String] {
        table.filter { $0.resource.caseInsensitiveCompare(resource) == .orderedSame }.map(\.code)
    }
}
