//
//  SMBIOSReader.swift
//  AlienMAC
//
//  读 AppleSMBIOS 里的原始 SMBIOS 结构表，取 Type 1（System Information）的
//  厂商 / 产品名 / 版本。设备报告里带上这三项，作者一眼能看出
//  「这台机器对外报的是哪款」，黑苹果上也能看出 SMBIOS 被改成了什么。
//
//  只取这三项：序列号、UUID、资产标签一律不读、不带出，跟其它报告字段一样守住隐私边界。
//

import Foundation
import IOKit

enum SMBIOS {

    /// "Alienware / Alienware Area-51m R2 / 1.0"；读不到返回 nil
    /// 只取 Type 1 的产品名，用于「本机不是 Alienware 机身」时说清这是台什么机器
    static func type1Product() -> String? {
        guard let table = rawTable(), let info = type1(in: table) else { return nil }
        return info.product
    }

    static func type1Summary() -> String? {
        guard let table = rawTable(), let info = type1(in: table) else { return nil }
        var parts: [String] = []
        if let m = info.manufacturer { parts.append(m) }
        if let p = info.product { parts.append(p) }
        if let v = info.version, v != info.product { parts.append(v) }
        return parts.isEmpty ? nil : parts.joined(separator: " / ")
    }

    /// 机身类型：从 Type 3（System Enclosure）的 Chassis Type 判笔记本还是台式机。
    /// 黑苹果把 SMBIOS 改成 iMac20,x 时这里仍报笔记本机箱，所以比 hw.model 可靠。
    static func chassisType() -> (code: Int, text: String)? {
        guard let table = rawTable(), let code = byte(in: table, type: 3, offset: 0x05) else { return nil }
        let text: String
        switch code {
        case 0x03, 0x04, 0x05, 0x06, 0x07, 0x10: text = "台式机"
        case 0x08, 0x09, 0x0A, 0x0E: text = "笔记本"
        case 0x0D: text = "一体机"
        case 0x1E, 0x1F: text = "平板"
        case 0x0B: text = "手持设备"
        case 0x0C: text = "扩展坞"
        default: text = "未分类（代码 \(code)）"
        }
        return (code, text)
    }

    /// 报告分类用的机身大类："笔记本" / "台式机" / "一体机" …；读不到返回 nil
    static func machineKind() -> String? {
        guard let type = chassisType() else { return nil }
        switch type.text {
        case "笔记本", "台式机", "一体机": return type.text
        default: return nil
        }
    }

    // MARK: - 取原始结构表

    private static func rawTable() -> [UInt8]? {
        guard let matching = IOServiceMatching("AppleSMBIOS") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let prop = IORegistryEntryCreateCFProperty(service, "SMBIOS" as CFString,
                                                        kCFAllocatorDefault, 0) else { return nil }
        guard let data = prop.takeRetainedValue() as? Data else { return nil }
        return [UInt8](data)
    }

    // MARK: - 解析 Type 1

    /// 读任意结构里某个格式化字段的 1 字节值（Type 3 的机箱类型等）
    private static func byte(in table: [UInt8], type: UInt8, offset: Int) -> Int? {
        var i = 0
        while i + 4 <= table.count {
            let rowType = table[i]
            let length = Int(table[i + 1])
            if rowType == 0x7F { break }
            guard length >= 4, i + length <= table.count else { break }
            // 跳过结构化区后面的字符串区
            var j = i + length
            while j < table.count {
                let start = j
                while j < table.count, table[j] != 0 { j += 1 }
                if j == start { j += 1; break }
                j += 1
            }
            if rowType == type, offset < length { return Int(table[i + offset]) }
            i = j
        }
        return nil
    }

    private static func type1(in table: [UInt8]) -> (manufacturer: String?, product: String?, version: String?)? {
        var i = 0
        while i + 4 <= table.count {
            let type = table[i]
            let length = Int(table[i + 1])
            if type == 0x7F { break }                       // End-of-table
            guard length >= 4, i + length <= table.count else { break }

            // 格式化区后面跟一串 NUL 结尾字符串，遇到空串（连续两个 0）结束
            var strings: [String] = []
            var j = i + length
            while j < table.count {
                let start = j
                while j < table.count, table[j] != 0 { j += 1 }
                if j == start { j += 1; break }
                strings.append(String(decoding: table[start..<j], as: UTF8.self))
                j += 1
            }

            if type == 1 {
                func str(_ offset: Int) -> String? {
                    guard offset < length else { return nil }
                    let index = Int(table[i + offset])
                    guard index >= 1, index <= strings.count else { return nil }
                    let value = strings[index - 1].trimmingCharacters(in: .whitespacesAndNewlines)
                    return value.isEmpty ? nil : value
                }
                return (str(0x04), str(0x05), str(0x06))
            }
            i = j
        }
        return nil
    }
}
