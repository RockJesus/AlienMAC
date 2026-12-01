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

    /// 按 SMC 声明的 dataType 解码；温度/功耗/转速共用这一条通路
    private func numeric(_ key: String) -> (type: String, value: Double)? {
        guard let info = keyInfo(key), let bytes = rawBytes(key, size: info.size) else { return nil }
        switch info.type {
        case "sp78":
            guard bytes.count >= 2 else { return nil }
            return (info.type, Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))) / 256.0)
        case "sp96":
            guard bytes.count >= 2 else { return nil }
            return (info.type, Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))) / 64.0)
        case "sp3c":
            guard bytes.count >= 2 else { return nil }
            return (info.type, Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))) / 4096.0)
        case "flt ":
            guard bytes.count >= 4 else { return nil }
            let raw = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            let value = Double(Float(bitPattern: raw))
            guard value.isFinite else { return nil }
            return (info.type, value)
        case "fpe2":
            guard bytes.count >= 2 else { return nil }
            return (info.type, Double(Int(bytes[0]) << 8 | Int(bytes[1])) / 4.0)
        case "ui16":
            guard bytes.count >= 2 else { return nil }
            return (info.type, Double(Int(bytes[0]) << 8 | Int(bytes[1])))
        case "ui8 ":
            guard let first = bytes.first else { return nil }
            return (info.type, Double(first))
        default:
            return nil
        }
    }

    func temperature(_ key: String) -> Double? {
        guard let reading = numeric(key) else { return nil }
        switch reading.type {
        case "sp78", "sp87":
            guard reading.value > 0, reading.value < 130 else { return nil }
            return reading.value
        default:
            guard reading.value > 0, reading.value < 130 else { return nil }
            return reading.value
        }
    }

    /// 功耗：sp96/flt 两种在这台机器上都在用，统一折成瓦特。
    /// SMC 的功耗计数器偶尔会返回 0 一拍，这里保留最近一次有效读数做短时兜底，
    /// 避免面板上的「功耗」整块忽隐忽现。
    private var powerCache: [String: (value: Double, at: Date)] = [:]

    func watts(_ key: String) -> Double? {
        if let reading = numeric(key), reading.value > 0, reading.value < 400 {
            powerCache[key] = (reading.value, Date())
            return reading.value
        }
        if let cached = powerCache[key], Date().timeIntervalSince(cached.at) < 8 {
            return cached.value
        }
        return nil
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

    struct Sensor: Identifiable, Hashable {
        let key: String
        let label: String
        let value: Double
        let unit: String
        let kind: Kind
        var id: String { key }
    }

    enum Kind: String, Hashable { case temperature, power, fan }

    struct Snapshot {
        var cpuTemp: Double?
        var gpuTemp: Double?
        var memoryTemp: Double?
        var wifiTemp: Double?
        var enclosureTemp: Double?
        var cpuCores: [Sensor] = []
        var powerRails: [Sensor] = []
        var fanLeftRPM: Int?
        var fanRightRPM: Int?
        var fanLeftMax: Int?
        var fanRightMax: Int?
        /// 温度传感器（含 CPU 各核心 / GPU / 内存邻近 / 无线 / 机身），按面板顺序
        var thermals: [Sensor] = []
        /// 全部命中的键（含别名键），用于读取明细
        var hits: [(key: String, label: String, value: String)] = []
    }

    func snapshot() -> Snapshot {
        var s = Snapshot()

        // CPU 整体：TC0P → TC0D → TC0E → TC0F → TC0H
        for key in ["TC0P", "TC0D", "TC0E", "TC0F", "TC0H"] {
            guard s.cpuTemp == nil, let v = temperature(key) else { continue }
            s.cpuTemp = v
        }

        // 各核心：TC1C–TC8C（只收真实存在的）
        for index in 1...8 {
            let key = "TC\(index)C"
            guard let v = temperature(key) else { continue }
            s.cpuCores.append(Sensor(key: key, label: "核心 \(index)", value: v, unit: "°C", kind: .temperature))
        }

        for key in ["TG0P", "TG0D", "TG0E", "TG0F", "TG0H"] {
            guard s.gpuTemp == nil, let v = temperature(key) else { continue }
            s.gpuTemp = v
        }
        for key in ["Tm0P", "Tm0D", "TM0P"] {
            guard s.memoryTemp == nil, let v = temperature(key) else { continue }
            s.memoryTemp = v
        }
        for key in ["TW0P", "TW0D"] {
            guard s.wifiTemp == nil, let v = temperature(key) else { continue }
            s.wifiTemp = v
        }
        for key in ["TB0T", "Ts0P", "TA0P", "TB1T", "TB2T"] {
            guard s.enclosureTemp == nil, let v = temperature(key) else { continue }
            s.enclosureTemp = v
        }

        // 功耗：封装核心 / 核显 / 封装合计，是这台机器 SMC 真实给出的三路
        let powerKeys: [(String, String)] = [
            ("PC0C", "CPU 核心功耗"),
            ("PC0G", "核显功耗"),
            ("PCPT", "封装合计功耗")
        ]
        for (key, label) in powerKeys {
            guard let v = watts(key) else { continue }
            s.powerRails.append(Sensor(key: key, label: label, value: v, unit: "W", kind: .power))
        }

        s.fanLeftRPM = fanRPM("F0Ac")
        s.fanRightRPM = fanRPM("F1Ac")
        s.fanLeftMax = fanRPM("F0Mx")
        s.fanRightMax = fanRPM("F1Mx")

        // 面板顺序：CPU → 各核心 → GPU → 内存邻近 → 无线 → 机身
        if let v = s.cpuTemp {
            s.thermals.append(Sensor(key: "TC0P", label: "CPU", value: v, unit: "°C", kind: .temperature))
        }
        s.thermals.append(contentsOf: s.cpuCores)
        if let v = s.gpuTemp {
            s.thermals.append(Sensor(key: "TG0P", label: "GPU", value: v, unit: "°C", kind: .temperature))
        }
        if let v = s.memoryTemp {
            s.thermals.append(Sensor(key: "Tm0P", label: "内存邻近", value: v, unit: "°C", kind: .temperature))
        }
        if let v = s.wifiTemp {
            s.thermals.append(Sensor(key: "TW0P", label: "Wi-Fi", value: v, unit: "°C", kind: .temperature))
        }
        if let v = s.enclosureTemp {
            s.thermals.append(Sensor(key: "TB0T", label: "机身", value: v, unit: "°C", kind: .temperature))
        }

        // 读取明细：把这台机器上真正命中的键全部列出来（含温度别名与其它功耗键）
        for sensor in s.thermals {
            s.hits.append((sensor.key, sensor.label, String(format: "%.1f°C", sensor.value)))
        }
        for sensor in s.powerRails {
            s.hits.append((sensor.key, sensor.label, String(format: "%.1fW", sensor.value)))
        }
        for key in ["PC0R", "PCPC", "PCPG", "PCPR", "PCTR", "PCAM", "PCEC", "PCGC", "PC3C", "PCGM"] {
            guard let v = watts(key) else { continue }
            s.hits.append((key, "功耗(net)", String(format: "%.2f", v)))
        }
        for key in ["TC0D", "TC0E", "TC0F", "TC0H"] {
            guard let v = temperature(key) else { continue }
            s.hits.append((key, "CPU 邻近", String(format: "%.1f°C", v)))
        }
        if let v = s.fanLeftRPM { s.hits.append(("F0Ac", "左风扇", "\(v) RPM")) }
        if let v = s.fanRightRPM { s.hits.append(("F1Ac", "右风扇", "\(v) RPM")) }
        return s
    }
}
