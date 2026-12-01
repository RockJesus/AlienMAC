//
//  SMCReader.swift
//  AlienMAC
//
//  AW17R4 的温控数据来自 Apple SMC（与风扇驱动同一路），这里只做「读」：
//  CPU / GPU / 机身温度、风扇当前转速与上下限，全部走标准 SMC key，不做任何写入。
//

import Foundation
import IOKit

final class SMCReader {
    static let shared = SMCReader()

    private var conn: io_connect_t = 0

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

    private struct KeyData {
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

    private let kernelIndexSMC: UInt32 = 2
    private let cmdReadKeyInfo: UInt8 = 9
    private let cmdReadBytes: UInt8 = 5

    private init() {}

    private func open() -> Bool {
        if conn != 0 { return true }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS
    }

    private func fourCC(_ string: String) -> UInt32 {
        var result: UInt32 = 0
        for scalar in string.unicodeScalars { result = (result << 8) + (scalar.value & 0xFF) }
        return result
    }

    private func call(_ input: inout KeyData, output: inout KeyData) -> kern_return_t {
        let inputSize = MemoryLayout<KeyData>.stride
        var outputSize = inputSize
        return IOConnectCallStructMethod(conn, kernelIndexSMC, &input, inputSize, &output, &outputSize)
    }

    private func keyInfo(_ key: String) -> (type: String, size: Int)? {
        guard open() else { return nil }
        var input = KeyData()
        var output = KeyData()
        input.key = fourCC(key)
        input.data8 = cmdReadKeyInfo
        guard call(&input, output: &output) == KERN_SUCCESS, output.keyInfo.dataSize > 0 else { return nil }
        let t = output.keyInfo.dataType
        let typeBytes = [UInt8((t >> 24) & 0xFF), UInt8((t >> 16) & 0xFF), UInt8((t >> 8) & 0xFF), UInt8(t & 0xFF)]
        return (String(bytes: typeBytes, encoding: .ascii) ?? "    ", Int(output.keyInfo.dataSize))
    }

    private func rawBytes(_ key: String, size: Int) -> [UInt8]? {
        guard open() else { return nil }
        var input = KeyData()
        var output = KeyData()
        input.key = fourCC(key)
        input.keyInfo.dataSize = UInt32(size)
        input.data8 = cmdReadBytes
        guard call(&input, output: &output) == KERN_SUCCESS else { return nil }
        let mirror = Mirror(reflecting: output.bytes)
        var bytes: [UInt8] = []
        for child in mirror.children { if let v = child.value as? UInt8 { bytes.append(v) } }
        return Array(bytes.prefix(size))
    }

    func temperature(_ key: String) -> Double? {
        guard let info = keyInfo(key), info.size >= 2,
              let bytes = rawBytes(key, size: info.size), bytes.count >= 2 else { return nil }
        let value = Double(bytes[0]) + Double(bytes[1]) / 256.0
        guard value > 0, value < 130 else { return nil }
        return value
    }

    func fanRPM(_ key: String) -> Int? {
        guard let info = keyInfo(key), let bytes = rawBytes(key, size: info.size) else { return nil }
        switch info.type {
        case "fpe2":
            guard bytes.count >= 2 else { return nil }
            return (Int(bytes[0]) << 8 | Int(bytes[1])) / 4
        case "flt ":
            guard bytes.count >= 4 else { return nil }
            let raw = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            let value = Float(bitPattern: raw)
            guard value.isFinite, value >= 0 else { return nil }
            return Int(value.rounded())
        case "sp78":
            guard bytes.count >= 2 else { return nil }
            return Int(bytes[0]) + Int(Double(bytes[1]) / 256.0)
        case "ui16":
            guard bytes.count >= 2 else { return nil }
            return Int(bytes[0]) << 8 | Int(bytes[1])
        case "ui8 ":
            return bytes.isEmpty ? nil : Int(bytes[0])
        default:
            return nil
        }
    }

    struct Snapshot {
        var cpuTemp: Double?
        var gpuTemp: Double?
        var enclosureTemp: Double?
        var fanLeftRPM: Int?
        var fanRightRPM: Int?
        var fanLeftMax: Int?
        var fanRightMax: Int?
        /// 实际命中的键与读到的值，面板用它说明「哪些键在这台机器上真的存在」
        var hits: [(key: String, label: String, value: String)] = []
    }

    func snapshot() -> Snapshot {
        var s = Snapshot()
        for key in ["TC0P", "TC0D", "TC0C", "TC1P"] {
            guard s.cpuTemp == nil, let v = temperature(key) else { continue }
            s.cpuTemp = v
            s.hits.append((key, "CPU", String(format: "%.1f°C", v)))
        }
        for key in ["TG0P", "TG0D", "TG1P"] {
            guard s.gpuTemp == nil, let v = temperature(key) else { continue }
            s.gpuTemp = v
            s.hits.append((key, "GPU", String(format: "%.1f°C", v)))
        }
        for key in ["TB0T", "Ts0P", "TA0P"] {
            guard s.enclosureTemp == nil, let v = temperature(key) else { continue }
            s.enclosureTemp = v
            s.hits.append((key, "机身", String(format: "%.1f°C", v)))
        }
        s.fanLeftRPM = fanRPM("F0Ac")
        s.fanRightRPM = fanRPM("F1Ac")
        s.fanLeftMax = fanRPM("F0Mx")
        s.fanRightMax = fanRPM("F1Mx")
        if let v = s.fanLeftRPM { s.hits.append(("F0Ac", "左风扇", "\(v) RPM")) }
        if let v = s.fanRightRPM { s.hits.append(("F1Ac", "右风扇", "\(v) RPM")) }
        return s
    }
}
