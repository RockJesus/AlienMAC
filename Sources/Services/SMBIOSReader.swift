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
    static func type1Summary() -> String? {
        guard let table = rawTable(), let info = type1(in: table) else { return nil }
        var parts: [String] = []
        if let m = info.manufacturer { parts.append(m) }
        if let p = info.product { parts.append(p) }
        if let v = info.version, v != info.product { parts.append(v) }
        return parts.isEmpty ? nil : parts.joined(separator: " / ")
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
