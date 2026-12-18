//
//  SMCControl.swift
//  AlienMACFanHelper
//
//  root 身份执行的 SMC 风扇档写入 + 回读转速。本文件只被独立 helper target 编译，
// 不进主 App 二进制；主 App 侧的只读读取仍走 SMCReader，互不影响。
//
//  硬件事实（17R4）：风扇三态离散——停 / 低 ~1700 / 高 ~4300 RPM，无连续调速；
//  只有 CPU 风扇可被软件接管，GPU 风扇由 EC 自管。
//
//  键位（真机实测 Docs/17r4-smc-probe.md）：
//  · FS!  ui16 手动接管使能（1=接管 / 0=交回自动）
//  · F0Md ui8  手动模式标志（1=手动 / 0=自动）
//  · F0Tg fpe2 目标转速（RPM*4 大端两字节定点）
//  · F0Ac/F1Ac 当前转速回读
//

import Foundation
import IOKit

/// 一次写档 + 回读的结果
struct WriteResult {
    var ok: Bool
    var rc: Int32
    var rpm: Int?
    var note: String
}

enum SMCControl {

    static let manualEnableKey = "FS!"
    static let modeKey = "F0Md"
    static let targetKey = "F0Tg"
    static let readKeys = ["F0Ac", "F1Ac"]

    // MARK: SMC 结构（与主 App FanController 同构，helper 侧独立维护）

    private struct Vers {
        var major: UInt8 = 0
        var minor: UInt8 = 0
        var build: UInt8 = 0
        var reserved: UInt8 = 0
        var release: UInt16 = 0
    }

    private struct PLimit {
        var version: UInt16 = 0
        var length: UInt16 = 0
        var cpuPLimit: UInt32 = 0
        var gpuPLimit: UInt32 = 0
        var memPLimit: UInt32 = 0
    }

    private struct KeyInfo {
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
    }

    private struct WriteKeyData {
        var key: UInt32 = 0
        var vers = Vers()
        var pLimitData = PLimit()
        var keyInfo = KeyInfo()
        var padding: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
            (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
             0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }

    private static let cmdWriteBytes: UInt8 = 6

    // MARK: 公开入口

    /// 按档位写 SMC，随后回读转速。tier: off / low / high。
    static func writeTier(_ tier: String) -> WriteResult {
        let targetRPM: Int
        switch tier {
        case "off":  targetRPM = 0
        case "low":  targetRPM = 1700
        case "high": targetRPM = 4300
        default:
            return WriteResult(ok: false, rc: -1, rpm: nil, note: "未知档位 \(tier)")
        }

        var conn: io_connect_t = 0
        guard open(&conn) else {
            return WriteResult(ok: false, rc: -2, rpm: nil, note: "打不开 AppleSMC 服务")
        }
        defer { IOObjectRelease(conn) }

        // 1) 手动接管使能
        let enableOK = writeManualEnable(conn, true)
        guard enableOK.ok else { return enableOK }
        // 2) 手动模式标志
        let modeOK = writeManualMode(conn, true)
        guard modeOK.ok else { return modeOK }
        // 3) 目标转速
        let targetOK = writeTargetRPM(conn, targetRPM)
        guard targetOK.ok else { return targetOK }

        // 写档后等待 EC / 虚拟 SMC 把转速落到新档位，再回读稳态值做落档校验；
        // 立即回读会拿到过渡拍，高档可能误判为未跟上。
        Thread.sleep(forTimeInterval: 2.5)

        // 回读转速（root 下也可能被 EC 拒绝；如实回报，不假装成功）
        let rpm = readRPM(conn)
        return WriteResult(ok: true, rc: 0, rpm: rpm, note: "")
    }

    /// 只读探测：写键是否存在（不需要写权限）。
    static func writeKeysPresent() -> [String] {
        var conn: io_connect_t = 0
        guard open(&conn) else { return [] }
        defer { IOObjectRelease(conn) }
        return [manualEnableKey, modeKey, targetKey].filter { keyExists(conn, $0) }
    }

    /// 只读自检：能否打开 AppleSMC 用户客户端（不读不写任何键）。
    /// 返回 nil 表示通路正常，否则为失败原因，供 helper selfcheck 上报。
    static func connectivity() -> String? {
        var conn: io_connect_t = 0
        guard open(&conn) else {
            return "打不开 AppleSMC（VirtualSMC 未加载或被拒绝）"
        }
        IOObjectRelease(conn)
        return nil
    }

    // MARK: 底层 SMC 调用

    private static func open(_ conn: inout io_connect_t) -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS
    }

    private static func fourCC(_ string: String) -> UInt32 {
        var result: UInt32 = 0
        var count = 0
        for scalar in string.unicodeScalars {
            result = (result << 8) + (scalar.value & 0xFF)
            count += 1
        }
        while count < 4 {
            result = (result << 8) + 0x20
            count += 1
        }
        return result
    }

    private static func writeManualEnable(_ conn: io_connect_t, _ enabled: Bool) -> WriteResult {
        // FS! ui16 大端两字节；1=接管
        let value = UInt16(enabled ? 1 : 0)
        let bytes: [UInt8] = [UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
        return writeBytes(conn, manualEnableKey, type: "ui16", bytes: bytes)
    }

    private static func writeManualMode(_ conn: io_connect_t, _ enabled: Bool) -> WriteResult {
        // F0Md ui8：1=手动 / 0=自动
        return writeBytes(conn, modeKey, type: "ui8", bytes: [enabled ? 1 : 0])
    }

    private static func writeTargetRPM(_ conn: io_connect_t, _ rpm: Int) -> WriteResult {
        // F0Tg fpe2：RPM*4 大端两字节定点
        let scaled = UInt16(clamping: max(0, rpm) * 4)
        let bytes: [UInt8] = [UInt8((scaled >> 8) & 0xFF), UInt8(scaled & 0xFF)]
        return writeBytes(conn, targetKey, type: "fpe2", bytes: bytes)
    }

    private static func writeBytes(_ conn: io_connect_t, _ key: String, type: String, bytes: [UInt8]) -> WriteResult {
        guard !bytes.isEmpty, bytes.count <= 32 else {
            return WriteResult(ok: false, rc: -3, rpm: nil, note: "写入字节数非法")
        }
        var input = WriteKeyData()
        var output = WriteKeyData()
        input.key = fourCC(key)
        input.keyInfo.dataSize = UInt32(bytes.count)
        input.keyInfo.dataType = fourCC(type)
        input.data8 = cmdWriteBytes
        for (index, byte) in bytes.enumerated() {
            switch index {
            case 0: input.bytes.0 = byte
            case 1: input.bytes.1 = byte
            case 2: input.bytes.2 = byte
            case 3: input.bytes.3 = byte
            case 4: input.bytes.4 = byte
            case 5: input.bytes.5 = byte
            case 6: input.bytes.6 = byte
            case 7: input.bytes.7 = byte
            case 8: input.bytes.8 = byte
            case 9: input.bytes.9 = byte
            case 10: input.bytes.10 = byte
            case 11: input.bytes.11 = byte
            case 12: input.bytes.12 = byte
            case 13: input.bytes.13 = byte
            case 14: input.bytes.14 = byte
            case 15: input.bytes.15 = byte
            case 16: input.bytes.16 = byte
            case 17: input.bytes.17 = byte
            case 18: input.bytes.18 = byte
            case 19: input.bytes.19 = byte
            case 20: input.bytes.20 = byte
            case 21: input.bytes.21 = byte
            case 22: input.bytes.22 = byte
            case 23: input.bytes.23 = byte
            case 24: input.bytes.24 = byte
            case 25: input.bytes.25 = byte
            case 26: input.bytes.26 = byte
            case 27: input.bytes.27 = byte
            case 28: input.bytes.28 = byte
            case 29: input.bytes.29 = byte
            case 30: input.bytes.30 = byte
            case 31: input.bytes.31 = byte
            default: break
            }
        }
        let inputSize = MemoryLayout<WriteKeyData>.stride
        var outputSize = inputSize
        let rc = IOConnectCallStructMethod(conn, 2, &input, inputSize, &output, &outputSize)
        if rc != KERN_SUCCESS {
            return WriteResult(ok: false, rc: rc, rpm: nil, note: "SMC 写入被拒（rc=0x\(String(rc, radix: 16))）")
        }
        return WriteResult(ok: true, rc: 0, rpm: nil, note: "")
    }

    private static func readRPM(_ conn: io_connect_t) -> Int? {
        for key in readKeys {
            if let rpm = fanRPM(conn, key) { return rpm }
        }
        return nil
    }

    /// 读键元信息（对齐主侧 SMCReader：method 2, data8=9）
    private static func readKeyInfo(_ conn: io_connect_t, _ key: String) -> (type: String, size: Int)? {
        var input = WriteKeyData()
        var output = WriteKeyData()
        input.key = fourCC(key)
        input.data8 = 9
        let inputSize = MemoryLayout<WriteKeyData>.stride
        var outputSize = inputSize
        let rc = IOConnectCallStructMethod(conn, 2, &input, inputSize, &output, &outputSize)
        guard rc == KERN_SUCCESS, output.keyInfo.dataSize > 0 else { return nil }
        return (fourCCText(output.keyInfo.dataType), Int(output.keyInfo.dataSize))
    }

    /// 读键字节（对齐主侧 SMCReader：method 2, data8=5）
    private static func readBytes(_ conn: io_connect_t, _ key: String, size: Int) -> [UInt8]? {
        var input = WriteKeyData()
        var output = WriteKeyData()
        input.key = fourCC(key)
        input.keyInfo.dataSize = UInt32(size)
        input.data8 = 5
        let inputSize = MemoryLayout<WriteKeyData>.stride
        var outputSize = inputSize
        let rc = IOConnectCallStructMethod(conn, 2, &input, inputSize, &output, &outputSize)
        guard rc == KERN_SUCCESS else { return nil }
        let mirror = Mirror(reflecting: output.bytes)
        var bytes: [UInt8] = []
        for child in mirror.children { if let v = child.value as? UInt8 { bytes.append(v) } }
        return Array(bytes.prefix(size))
    }

    private static func keyExists(_ conn: io_connect_t, _ key: String) -> Bool {
        readKeyInfo(conn, key) != nil
    }

    private static func fanRPM(_ conn: io_connect_t, _ key: String) -> Int? {
        guard let meta = readKeyInfo(conn, key), meta.size >= 2 else { return nil }
        guard let bytes = readBytes(conn, key, size: meta.size), bytes.count >= 2 else { return nil }
        let raw = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
        // fpe2 定点：转速 = raw / 4；其余类型按 ui16 直读兜底
        return meta.type == "fpe2" ? Int(raw) / 4 : Int(raw)
    }

    private static func fourCCText(_ raw: UInt32) -> String {
        let b = [UInt8((raw >> 24) & 0xFF), UInt8((raw >> 16) & 0xFF),
                 UInt8((raw >> 8) & 0xFF), UInt8(raw & 0xFF)]
        return String(bytes: b, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? ""
    }
}
