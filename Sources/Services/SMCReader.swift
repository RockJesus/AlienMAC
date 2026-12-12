//
//  SMCReader.swift
//  AlienMAC
//
//  AW17R4 的温控数据来自 Apple SMC（与风扇驱动同一路），这里只做「读」：
//  温度 / 风扇 / 功耗 / 电压 全部走标准 SMC key，不做任何写入。
//
//  设计要点：键表不再写死。先读 #KEY 拿到键总数，逐个取键名+类型缓存，
//  之后按类型分类（T*/F*Ac/PC*/VC*），这样换机型也能把该机真实暴露的传感器读全，
//  读不到的就真的没有，面板不编造数值。
//

import Foundation
import IOKit

final class SMCReader {
    static let shared = SMCReader()

    /// 当前进程跑在 Apple Silicon 上吗？
    /// 用运行期 sysctl/uname 判断而不是编译期 `#if arch(...)`：通用包里两个切片编译条件不同，
    /// 但「这颗键表长什么样」取决于正在跑的那台机器，只有运行期信息才对。
    static let isAppleSilicon: Bool = {
        var flag: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.optional.arm64", &flag, &size, nil, 0) == 0, flag == 1 { return true }
        var info = utsname()
        uname(&info)
        let machine = withUnsafePointer(to: &info.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
        return machine.contains("arm64")
    }()

    /// 面板上要写明这台机器属于哪一族：Intel 与 M 系的键表是两套完全不同的命名。
    static var machineClass: String { isAppleSilicon ? "Apple Silicon" : "Intel" }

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
    private let cmdReadIndex: UInt8 = 8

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
        var count = 0
        for scalar in string.unicodeScalars {
            result = (result << 8) + (scalar.value & 0xFF)
            count += 1
        }
        // `FS!` 这类短键内部第四字节是空格，补空格才能按四字符 fourCC 查到。
        while count < 4 {
            result = (result << 8) + 0x20
            count += 1
        }
        return result
    }

    private func text(_ raw: UInt32) -> String {
        let bytes = [UInt8((raw >> 24) & 0xFF), UInt8((raw >> 16) & 0xFF),
                     UInt8((raw >> 8) & 0xFF), UInt8(raw & 0xFF)]
        let rawText = String(bytes: bytes, encoding: .ascii) ?? "????"
        return rawText.trimmingCharacters(in: .whitespaces)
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
        return (text(output.keyInfo.dataType), Int(output.keyInfo.dataSize))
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

    // MARK: - 键表枚举（缓存）

    struct KeyMeta: Hashable {
        let key: String
        let type: String
        let size: Int
    }

    private var keyCache: [KeyMeta] = []
    private var keyCacheAt: Date = .distantPast
    /// 键表本身很少变，60 秒刷一次就够；每 2 秒的采样只按缓存逐键读数
    private let keyCacheTTL: TimeInterval = 60

    /// 全量键表：先读 #KEY 拿数量，再逐索引取键名 + 类型
    func allKeys() -> [KeyMeta] {
        if !keyCache.isEmpty, Date().timeIntervalSince(keyCacheAt) < keyCacheTTL { return keyCache }
        guard open() else { return keyCache }

        var count = 0
        if let info = keyInfo("#KEY"), let bytes = rawBytes("#KEY", size: info.size), bytes.count >= 4 {
            count = Int(UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16
                        | UInt32(bytes[2]) << 8 | UInt32(bytes[3]))
        }
        guard count > 0, count < 8192 else { return keyCache }

        var metas: [KeyMeta] = []
        for index in 0..<count {
            var input = KeyData()
            var output = KeyData()
            input.data8 = cmdReadIndex
            input.data32 = UInt32(index)
            guard call(&input, output: &output) == KERN_SUCCESS else { continue }
            let name = text(output.key)
            // SMC 键名通常是 4 字符；`FS!` 这类三字符键末尾字节为 0，不能按长度 4 过滤掉。
            guard (3...4).contains(name.count), let info = keyInfo(name) else { continue }
            metas.append(KeyMeta(key: name, type: info.type, size: info.size))
        }
        if !metas.isEmpty {
            keyCache = metas
            keyCacheAt = Date()
        }
        return keyCache
    }

    /// 按键名读取缓存中的元类型；未枚举到返回 nil。
    func keyMeta(_ key: String) -> KeyMeta? {
        allKeys().first { $0.key == key }
    }

    // MARK: - 解码

    /// 按 SMC 声明的 dataType 解码；温度/功耗/转速/电压共用这一条通路
    private func numeric(_ key: String, type: String, size: Int) -> Double? {
        guard let bytes = rawBytes(key, size: size) else { return nil }
        return Self.decode(type: type, bytes: bytes)
    }

    private static func decode(type: String, bytes: [UInt8]) -> Double? {
        switch type {
        case "sp78", "sp87":
            guard bytes.count >= 2 else { return nil }
            let raw = Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
            return Double(raw) / (type == "sp87" ? 128.0 : 256.0)
        case "sp96":
            guard bytes.count >= 2 else { return nil }
            return Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))) / 64.0
        case "sp5a":
            guard bytes.count >= 2 else { return nil }
            return Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))) / 1024.0
        case "sp69", "sp4b":
            guard bytes.count >= 2 else { return nil }
            return Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1])))
                / (type == "sp69" ? 512.0 : 2048.0)
        case "sp3c":
            guard bytes.count >= 2 else { return nil }
            return Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))) / 4096.0
        case "flt ":
            guard bytes.count >= 4 else { return nil }
            let raw = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            let value = Float(bitPattern: raw)
            guard value.isFinite else { return nil }
            return Double(value)
        case "tlf ", " tlf":
            // 反序类型名 = 4 字节按小端存的 Float32（M1 上 TCMb/TCMz 这一族）
            guard bytes.count >= 4 else { return nil }
            let raw = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            let value = Float(bitPattern: raw)
            guard value.isFinite, value > -40, value < 200 else { return nil }
            return Double(value)
        case "ioft", "tfoi":
            // Apple Silicon 专属类型（M1 上 TG0B/TG0H/TG0V/TR0Z 都是它）：8 字节定长 Q16.16，
            // 后 4 字节恒为 0。坑在这 4 个字节是**小端**存的，类型名读出来也就成了反序的 "tfoi"，
            // 只认 "ioft" 会整段读空（GPU 那格因此一直是「未暴露」）。
            // 两种字节序都算一遍，取落在合理温度区间的那个，Intel 上的大端老数据也不会被误伤。
            guard bytes.count >= 4 else { return nil }
            let be = Int32(bitPattern: UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16
                           | UInt32(bytes[2]) << 8 | UInt32(bytes[3]))
            let le = Int32(bitPattern: UInt32(bytes[3]) << 24 | UInt32(bytes[2]) << 16
                           | UInt32(bytes[1]) << 8 | UInt32(bytes[0]))
            let candidates = [Double(le) / 65536.0, Double(be) / 65536.0]
            return candidates.first { $0 >= -40 && $0 <= 150 } ?? candidates[0]
        case "fpe2":
            guard bytes.count >= 2 else { return nil }
            return Double(Int(bytes[0]) << 8 | Int(bytes[1])) / 4.0
        case "fp2e":
            guard bytes.count >= 2 else { return nil }
            return Double(Int(bytes[0]) << 8 | Int(bytes[1])) / 16384.0
        case "ui16":
            guard bytes.count >= 2 else { return nil }
            return Double(Int(bytes[0]) << 8 | Int(bytes[1]))
        case "ui32":
            guard bytes.count >= 4 else { return nil }
            return Double(UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3]))
        case "ui8 ", "flag":
            return bytes.first.map(Double.init)
        case "si16":
            guard bytes.count >= 2 else { return nil }
            return Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1])))
        case "si8 ":
            return bytes.first.map { Double(Int8(bitPattern: $0)) }
        default:
            return nil
        }
    }

    /// 温度读数：0 < v < 130 才算有效（SMC 未就绪时会返回 0 或负数）
    func temperature(_ key: String) -> Double? {
        guard let meta = meta(for: key),
              let v = numeric(key, type: meta.type, size: meta.size),
              v >= 1, v <= 110 else { return nil }
        return v
    }

    /// 显卡温度：SMC 没有 GPU 温区时的兜底来源。
    ///
    /// 插独显的 Intel 机器（iMac20,1 + RTX 2070S 这类）SMC 里连一个 TG* 键都没有，
    /// 但显卡驱动的 IOAccelerator 节点一直在 PerformanceStatistics 里填 "Temperature(C)"，
    /// NVIDIA / AMD / 核显用的是同一个键名。没有这个兜底，climate 里就永远没有 gpu，
    /// HA 那边也就没有 GPU 温度实体。
    static func acceleratorTemperature() -> (value: Double, source: String)? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var best: (value: Double, source: String)?
        var service = IOIteratorNext(iterator)
        while service != 0 {
            let stats = IORegistryEntryCreateCFProperty(
                service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? [String: Any]
            if let raw = stats?["Temperature(C)"] as? NSNumber {
                let v = raw.doubleValue
                // 同一台机器可能有核显 + 独显两个 accelerator，取温度高的那个：
                // 核显读数常年在 40℃ 上下，取它会掩盖独显真实的 70℃。
                if v >= 1, v <= 120, best == nil || v > best!.value {
                    let ioClass = IORegistryEntryCreateCFProperty(
                        service, "IOClass" as CFString, kCFAllocatorDefault, 0
                    )?.takeRetainedValue() as? String ?? "IOAccelerator"
                    best = (v, "\(ioClass)·Temperature")
                }
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return best
    }

    /// 功耗：sp96/flt 两种在这台机器上都在用，统一折成瓦特。
    /// SMC 的功耗计数器偶尔会返回 0 一拍，这里保留最近一次有效读数做短时兜底，
    /// 避免面板上的「功耗」整块忽隐忽现。
    private var powerCache: [String: (value: Double, at: Date)] = [:]

    func watts(_ key: String) -> Double? {
        guard let meta = meta(for: key) else { return nil }
        if let v = numeric(key, type: meta.type, size: meta.size), v > 0, v < 400 {
            powerCache[key] = (v, Date())
            return v
        }
        if let cached = powerCache[key], Date().timeIntervalSince(cached.at) < 8 {
            return cached.value
        }
        return nil
    }

    func fanRPM(_ key: String) -> Int? {
        guard let meta = meta(for: key),
              let v = numeric(key, type: meta.type, size: meta.size), v >= 0, v < 20000 else { return nil }
        return Int(v.rounded())
    }

    func volts(_ key: String) -> Double? {
        guard let meta = meta(for: key),
              let v = numeric(key, type: meta.type, size: meta.size), v > 0, v < 30 else { return nil }
        return v
    }

    private var metaIndex: [String: KeyMeta] = [:]
    private var metaIndexAt: Date = .distantPast

    /// 单键元信息（查缓存表，找不到再单独问一次）
    func meta(for key: String) -> KeyMeta? {
        if metaIndexAt != keyCacheAt {
            var map: [String: KeyMeta] = [:]
            for m in keyCache { map[m.key] = m }
            metaIndex = map
            metaIndexAt = keyCacheAt
        }
        if let hit = metaIndex[key] { return hit }
        guard let info = keyInfo(key) else { return nil }
        let m = KeyMeta(key: key, type: info.type, size: info.size)
        metaIndex[key] = m
        return m
    }

    // MARK: - 面板数据

    struct Sensor: Identifiable, Hashable {
        let key: String
        let label: String
        let value: Double
        let unit: String
        let kind: Kind
        var id: String { key }
    }

    enum Kind: String, Hashable { case temperature, power, fan, voltage, other }

    struct FanState: Identifiable, Hashable {
        let index: Int
        let rpm: Int?
        let maxRPM: Int?
        let minRPM: Int?
        var label: String { "风扇 \(index)" }
        var id: Int { index }
        /// 百分比：有 Mx 键就用官方上限，没有（部分机型不暴露）就退回观测峰值
        func percent(peak: Int?) -> Double? {
            guard let rpm, let ceiling = maxRPM ?? peak, ceiling > 0 else { return nil }
            return min(1, Double(rpm) / Double(ceiling))
        }
    }

    /// 非温度键命中（功耗 / 电压 / 风扇）。
    /// 温度命中直接看 allTemps —— 面板里再列一遍只会和「全部温度传感器」完全重复。
    struct KeyHit: Identifiable, Hashable {
        let key: String
        /// 中文语义；没有登记过语义时等于键名，UI 会隐藏这一行避免重复
        let label: String
        let value: String
        let group: Group
        var id: String { group.rawValue + key }

        /// 面板按这个顺序分类列出：与「温度」并列的非温度读数。
        /// 顺序即界面顺序：先看散热相关（功耗/电压/电流/风扇），再看供电健康（电池/适配器），
        /// 最后是系统侧的运行状态（内存/存储）—— 这两类跟发热有关，但不是传感器芯片测出来的。
        enum Group: String, Hashable, CaseIterable {
            case power = "功耗", voltage = "电压", current = "电流", fan = "风扇"
            case battery = "电池", adapter = "电源适配器"
            case memory = "内存", storage = "存储"

            /// 小标题里的来源说明，写清这一类到底从哪儿读的，避免用户以为是 SMC
            var source: String {
                switch self {
                case .power, .voltage: return "SMC 功耗/电压键"
                case .current, .battery, .adapter: return "IOKit 电池节点"
                case .fan: return "SMC 转速键"
                case .memory: return "内核 vm 统计"
                case .storage: return "文件系统 + SMART"
                }
            }
        }
    }

    struct Snapshot {
        var cpuTemp: Double?
        var gpuTemp: Double?
        /// CPU/GPU 实际取数用的键名：Intel 与 M 系是两套命名，面板要照实说明来源
        var cpuTempKey: String?
        var gpuTempKey: String?
        /// 本机属于哪一族传感器表
        var machineClass: String = SMCReader.machineClass
        /// 键表里是否真有风扇转速键：M 系 MacBook Air 整机无风扇，空是正常的，不是读失败
        var fanKeysPresent: Bool = false
        var memoryTemp: Double?
        var wifiTemp: Double?
        var enclosureTemp: Double?
        var hotTemp: Double?
        var cpuCores: [Sensor] = []
        /// 这台机器 SMC 真实暴露的全部温度键（含 CPU/GPU/内存/无线/机身/盘位/电源等）
        var allTemps: [Sensor] = []
        var powerRails: [Sensor] = []
        var voltages: [Sensor] = []
        var fans: [FanState] = []
        /// 风扇个数声明（FNum），有些机型键位比实际风扇多
        var declaredFanCount: Int?
        var fanLeftRPM: Int?
        var fanRightRPM: Int?
        var fanLeftMax: Int?
        var fanRightMax: Int?
        var thermals: [Sensor] = []
        var extraHits: [KeyHit] = []
        /// 总命中键数：只数真从 SMC 读出来的（温度 + 功耗/电压/风扇）。
        /// 电池、适配器走 IOKit，内存走内核统计，存储走文件系统 + SMART，都不是 SMC 键，
        /// 混进来会让「N / 总键数」这个口径失真。
        var hitCount: Int {
            let smcGroups: Set<KeyHit.Group> = [.power, .voltage, .fan]
            return allTemps.count + extraHits.filter { smcGroups.contains($0.group) }.count
        }
        /// 键表规模，面板用来证明「扫了多少个键」
        var scannedKeys: Int = 0
    }

    /// 常见键的中文名；没登记的就直接显示键名
    private static let labels: [String: String] = [
        "TC0P": "CPU 邻近", "TC0D": "CPU 核心二极管", "TC0E": "CPU 封装",
        "TC0F": "CPU 封装 2", "TC0H": "CPU 散热片", "TC0C": "CPU",
        "TG0P": "GPU 邻近", "TG0D": "GPU 二极管", "TG0E": "GPU 封装",
        "TG0F": "GPU 封装 2", "TG0H": "GPU 散热片",
        "Tm0P": "内存邻近", "TM0P": "内存", "TM0S": "内存插槽",
        "TW0P": "Wi-Fi", "TB0T": "电池", "TB1T": "电池 2", "TB2T": "电池 3",
        "Ts0P": "掌托", "TA0P": "环境", "TA1P": "环境 2",
        "TH0P": "硬盘邻近", "TH0H": "硬盘散热片",
        "TN0P": "M.2 邻近", "TN0D": "M.2 盘",
        "TP0P": "电源邻近", "TPCD": "PCH 二极管", "TPCP": "PCH 邻近",
        "TCXC": "CPU 交叉", "TCXR": "CPU 交叉 2",
        "VC0C": "CPU 核心电压",
        // ---- Apple Silicon 键名（M 系把 CPU/GPU 收成簇，命名与 Intel 完全不同）----
        "Tc0a": "CPU 簇", "Tc0b": "CPU 簇 2", "Tc0x": "CPU 邻近", "Tc0z": "CPU 邻近 2",
        "TCMb": "CPU 内存簇", "TCMz": "CPU 内存簇 2",
        "TG0B": "GPU", "TG0C": "GPU 2", "TG0V": "GPU 热点",
        "TG1B": "GPU 集群 1", "TG2B": "GPU 集群 2", "TR0Z": "机身",
        "TH0T": "固态硬盘", "TH0x": "固态硬盘 2"
    ]

    /// 温度键 → 中文名。界面上一律只出中文，原始键名放进 .help 里备查。
    /// 厂商没登记语义的私有键（M 系一堆 Tp4z / Tc8x）按「子系统 + 编号 + 测点」推一个
    /// 读得懂的名字，不去硬猜它焊在哪颗芯片上 —— 猜错了比不给名字更误导。
    static func label(_ key: String) -> String {
        if let hit = labels[key] { return hit }
        // 非温度键：电压 / 功耗 / 风扇这几族直接给中文，别让 VC0C 这类键名漏到界面上
        if key.hasPrefix("F"), key.hasSuffix("Ac") { return "风扇转速" }
        if key.hasPrefix("PC") { return "功耗" }
        if key.hasPrefix("VC"), key.hasSuffix("C") { return "CPU 核心电压" }
        if key.hasPrefix("VC") { return "电压" }
        let chars = Array(key)
        guard chars.count >= 3, chars[0] == "T" else { return "温度点" }

        let family: String
        switch String(chars[1]).uppercased() {
        case "C": family = "CPU"
        case "G": family = "GPU"
        case "M": family = "内存"
        case "P", "V": family = "供电"
        case "B": family = "电池"
        case "A": family = "环境"
        case "S": family = "外壳"
        case "H": family = "硬盘"
        case "I": family = "接口"
        case "R": family = "机身"
        case "W": family = "无线"
        case "N": family = "固态盘"
        case "L": family = "屏幕"
        case "D": family = "显示"
        case "O": family = "光驱"
        case "E": family = "扩展"
        case "K": family = "键盘"
        default: family = "温度点"
        }

        // 编号：第三位是数字就直取；不是数字（TVD0、TVS1 这类）就退到键里最后一个数字
        var index: String?
        if let n = Int(String(chars[2])), n > 0 {
            index = "\(n)"
        } else if let digit = key.reversed().first(where: { $0.isNumber }), digit != "0" {
            index = String(digit)
        }

        // 部位词（邻近 / 核心 / 封装…）比编号重要，中文习惯是「CPU 核心 7」读着顺，
        // 测点编号则跟在子系统后面念：「供电 4 测点 1」
        var site: String?
        switch String(chars[3]) {
        case "P": site = "邻近"
        case "D", "d": site = "二极管"
        case "H": site = "散热片"
        case "C": site = "核心"
        case "E": site = "封装"
        case "F": site = "封装 2"
        case "V": site = "热点"
        case "z": site = "测点 1"
        case "x": site = "测点 2"
        case "b": site = "测点 3"
        default: break
        }

        var parts = [family]
        if let site, site.hasPrefix("测点") {
            if let index { parts.append(index) }
            parts.append(site)
        } else if let site {
            parts.append(site)
            if let index { parts.append(index) }
        } else if let index {
            parts.append(index)
        }
        return parts.joined(separator: " ")
    }

    func snapshot() -> Snapshot {
        var s = Snapshot()
        let keys = allKeys()
        s.scannedKeys = keys.count

        // ---- 温度：凡是 T* 键、数值落在 0–130 的都收 ----
        // SMC 常把同一路温度挂成大小写两套键（TC0P / TC0p），只保留大写那套，避免面板重复
        var seenTemp = Set<String>()
        var usedNames: [String: Int] = [:]
        for meta in keys where meta.key.hasPrefix("T") {
            let bucket = meta.key.uppercased()
            guard !seenTemp.contains(bucket) else { continue }
            // 大写键先到先得；小写同名键直接跳过
            guard meta.key == meta.key.uppercased() || !keys.contains(where: { $0.key == bucket }) else { continue }
            // 上限卡 110℃：M 系存在几条语义不明的键（如 TR5d）会解出 128℃ 这种
            // 物理上不可能的值（Apple Silicon 到 105℃ 就降频关机了），
            // 留在列表里会把「最高温」和排序一起带偏，直接不收。
            guard let v = numeric(meta.key, type: meta.type, size: meta.size), v >= 1, v <= 110 else { continue }
            seenTemp.insert(bucket)
            // 同一路温度在中英文键上是两套写法，中文名可能撞（供电 4 测点 1 出现两次这类），
            // 撞了就补序号，保证网格里每张卡都能被单独指认
            var name = SMCReader.label(meta.key)
            if let n = usedNames[name] {
                usedNames[name] = n + 1
                name += " 副\(n + 1)"
            } else {
                usedNames[name] = 1
            }
            s.allTemps.append(Sensor(key: meta.key, label: name,
                                     value: v, unit: "°C", kind: .temperature))
        }
        s.allTemps.sort { $0.key < $1.key }

        // CPU 整体：Intel 走 TC0P 一族；M 系没有 0x 这套命名，改读 Tc0a/Tc0x（性能簇与邻近）
        for key in ["TC0P", "TC0D", "TC0E", "TC0F", "TC0H", "TC0C",
                    "Tc0a", "Tc0x", "TC0A", "TCMb"] {
            // 下限 10℃：个别键位在 M 系上会被解成 0.1℃ 这类明显错值，跳过继续试下一个键
            guard s.cpuTemp == nil, let v = temperature(key), v >= 10 else { continue }
            s.cpuTemp = v
            s.cpuTempKey = key
        }
        // 顺序即优先级：Intel 上 TG0P/TG0D 是显卡邻近与二极管；M 系只有 TG0B/TG0C/TG0H 这一族，
        // 把 TG0B 提到 TG0H 前面，Air 上那格才显示 GPU 本体而不是散热片温度。
        for key in ["TG0P", "TG0D", "TG0E", "TG0F", "TG0B", "TG0C", "TG0H"] {
            guard s.gpuTemp == nil, let v = temperature(key), v >= 10 else { continue }
            s.gpuTemp = v
            s.gpuTempKey = key
        }
        // SMC 里整族没有 GPU 温区时改问显卡驱动。iMac20,1 这类插独显的机器
        // TG* 键一个都没有（SMC 总共只暴露 CPU 那十几路），但 IOAccelerator 的
        // PerformanceStatistics 里一直有 "Temperature(C)"，NVIDIA 与 AMD 驱动都会填。
        // 读不到才算这台机真没有这个传感器，climate 里也就不放 gpu 键。
        if s.gpuTemp == nil, let probe = Self.acceleratorTemperature() {
            s.gpuTemp = probe.value
            s.gpuTempKey = probe.source
        }
        // M 系没有 Tm0P，内存控制器温度挂在 TCMb/TCMz（CPU 内存簇）上
        for key in ["Tm0P", "Tm0D", "TM0P", "TCMb", "TCMz"] {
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

        // 各核心：TC1C–TC9C
        for index in 1...9 {
            let key = "TC\(index)C"
            guard let v = temperature(key) else { continue }
            s.cpuCores.append(Sensor(key: key, label: "核心 \(index)", value: v, unit: "°C", kind: .temperature))
        }

        s.hotTemp = s.allTemps.map(\.value).max()

        // ---- 风扇：FNum 声明个数，实读 FxAc / FxMx / FxMn ----
        s.fanKeysPresent = keys.contains { $0.key.hasPrefix("F") && $0.key.count == 4 && $0.key.hasSuffix("Ac") }
        if let meta = meta(for: "FNum"), let v = numeric("FNum", type: meta.type, size: meta.size) {
            s.declaredFanCount = Int(v)
        }
        let fanCount = max(s.declaredFanCount ?? 0, 2)
        for index in 0..<min(fanCount, 10) {
            let rpm = fanRPM("F\(index)Ac")
            let maxRPM = fanRPM("F\(index)Mx")
            let minRPM = fanRPM("F\(index)Mn")
            guard rpm != nil || maxRPM != nil else { continue }
            s.fans.append(FanState(index: index, rpm: rpm, maxRPM: maxRPM, minRPM: minRPM))
        }
        // 只显示真的在转的（多数机型空键位读 0），一个都没转就全留
        let spinning = s.fans.filter { ($0.rpm ?? 0) > 0 }
        if !spinning.isEmpty { s.fans = spinning }

        s.fanLeftRPM = s.fans.first?.rpm
        s.fanLeftMax = s.fans.first?.maxRPM
        s.fanRightRPM = s.fans.dropFirst().first?.rpm
        s.fanRightMax = s.fans.dropFirst().first?.maxRPM

        // ---- 功耗：PC*（CPU/封装/整机）与 PG*（独显）全收，按瓦特排序 ----
        for meta in keys where meta.key.hasPrefix("PC") || meta.key.hasPrefix("PG") {
            guard let v = watts(meta.key) else { continue }
            s.powerRails.append(Sensor(key: meta.key, label: SMCReader.powerLabel(meta.key),
                                       value: v, unit: "W", kind: .power))
        }
        // M 系没有 PC* 这一族，整机功率挂在 PSTR（系统总功耗）上，补这一路兜底
        if s.powerRails.isEmpty, let v = watts("PSTR") {
            s.powerRails.append(Sensor(key: "PSTR", label: "整机功耗", value: v, unit: "W", kind: .power))
        }
        s.powerRails.sort { $0.value > $1.value }
        // PCPR / PCTR 这类同一物理量会挂两个键，按中文名去重，保留最大值那条
        var seenPower = Set<String>()
        s.powerRails = s.powerRails.filter { seenPower.insert($0.label).inserted }

        // ---- 电压：VC* ----
        for meta in keys where meta.key.hasPrefix("VC") {
            guard let v = volts(meta.key) else { continue }
            s.voltages.append(Sensor(key: meta.key, label: SMCReader.label(meta.key),
                                     value: v, unit: "V", kind: .voltage))
        }

        // ---- 面板主序列：CPU → 各核心 → GPU → 内存 → 无线 → 机身 ----
        if let v = s.cpuTemp {
            s.thermals.append(Sensor(key: s.cpuTempKey ?? "CPU", label: "CPU", value: v, unit: "°C", kind: .temperature))
        }
        s.thermals.append(contentsOf: s.cpuCores)
        if let v = s.gpuTemp {
            s.thermals.append(Sensor(key: s.gpuTempKey ?? "GPU", label: "GPU", value: v, unit: "°C", kind: .temperature))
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

        // ---- 非温度命中清单 ----
        // 温度条目刻意不进来：它们已经在 allTemps 里按温度排好，重复列一遍只是把同一批数出两遍。
        for sensor in s.powerRails {
            s.extraHits.append(KeyHit(key: sensor.key,
                                      label: SMCReader.powerLabel(sensor.key),
                                      value: String(format: "%.1f W", sensor.value),
                                      group: .power))
        }
        for sensor in s.voltages {
            s.extraHits.append(KeyHit(key: sensor.key,
                                      label: sensor.label,
                                      value: String(format: "%.3f V", sensor.value),
                                      group: .voltage))
        }
        for fan in s.fans {
            if let rpm = fan.rpm {
                s.extraHits.append(KeyHit(key: "F\(fan.index)Ac", label: fan.label,
                                          value: "\(rpm) RPM", group: .fan))
            }
            if let mx = fan.maxRPM {
                s.extraHits.append(KeyHit(key: "F\(fan.index)Mx", label: "\(fan.label) 上限",
                                          value: "\(mx) RPM", group: .fan))
            }
        }

        // ---- 电池 / 电流 / 适配器：走 IOKit 的 AppleSmartBattery，不走 SMC ----
        // 台式机没有这个节点，返回空数组，面板里电池与适配器两类直接不出现。
        s.extraHits.append(contentsOf: PowerSensorReader.hits())

        // ---- 内存 / 存储：SMC 没有这两类，走内核统计与文件系统 ----
        // 硬盘健康要跑 smartctl 子进程，这里只读 DiskTempReader 的 30 秒缓存，绝不阻塞 2 秒刷新。
        s.extraHits.append(contentsOf: SystemSensorReader.hits(disks: DiskTempReader.shared.cached))
        return s
    }

    private static func powerLabel(_ key: String) -> String {
        switch key {
        case "PC0C": return "CPU 核心功耗"
        case "PC0G": return "核显功耗"
        case "PCPT": return "封装合计功耗"
        case "PCPC", "PC0R": return "CPU 功耗"
        case "PCPG": return "GPU 功耗"
        case "PG0C", "PG0R", "PG1C", "PG1R": return "独显功耗"
        case "PCPR", "PCTR": return "整机功耗"
        case "PCAM": return "内存功耗"
        case "PCEC": return "供电输入"
        case "PCGC": return "核显输入"
        case "PC3C": return "CPU 3.3V 轨"
        case "PCGM": return "核显功耗 2"
        default: return "功耗 \(key)"
        }
    }
}
