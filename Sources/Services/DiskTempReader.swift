//
//  DiskTempReader.swift
//  AlienMAC
//
//  SMC 不暴露硬盘温度（AW17R4 的 SATA/NVMe 盘要么走 SMART，要么干脆不上报），
//  这里用系统上的 smartmontools 补上：只读、只取 temperature.current 一个字段。
//  找不到 smartctl 时返回空数组，面板会显示「未安装」，绝不编造数值。
//

import Foundation

struct DiskTemp: Identifiable {
    let device: String
    let model: String
    let celsius: Double
    /// smartctl 的 smart_status.passed：true 通过、false 告警、nil 这块盘没报健康位
    var healthy: Bool? = nil
    var id: String { device }
}

final class DiskTempReader {
    static let shared = DiskTempReader()

    private var cache: [DiskTemp] = []
    private var lastScan = Date.distantPast
    private var scanning = false
    private let refreshInterval: TimeInterval = 30

    private init() {}

    /// smartctl 的常见落点：Homebrew(Intel/Apple Silicon)、MacPorts、手动安装
    private static let candidates = [
        "/usr/local/bin/smartctl",
        "/opt/homebrew/bin/smartctl",
        "/usr/local/sbin/smartctl",
        "/opt/homebrew/sbin/smartctl",
        "/opt/local/bin/smartctl"
    ]

    static var toolPath: String? {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isAvailable: Bool { toolPath != nil }

    /// 最近一次扫描结果：给「其它传感器 · 存储」类同步取值用，不在刷新里等子进程
    var cached: [DiskTemp] { cache }

    func current(completion: @escaping ([DiskTemp]) -> Void) {
        if Date().timeIntervalSince(lastScan) < refreshInterval || scanning {
            completion(cache)
            return
        }
        scanning = true
        DispatchQueue.global(qos: .utility).async {
            let fresh = Self.scan()
            DispatchQueue.main.async {
                self.cache = fresh
                self.lastScan = Date()
                self.scanning = false
                completion(fresh)
            }
        }
    }

    private static func scan() -> [DiskTemp] {
        guard let tool = toolPath else { return [] }
        var result: [DiskTemp] = []
        for device in physicalDisks() {
            guard let data = run(tool, ["-i", "-A", "-j", "/dev/\(device)"]),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let model = (json["model_name"] as? String)
                ?? (json["device"] as? [String: Any]).flatMap { $0["name"] as? String }
                ?? device
            guard let tempBlock = json["temperature"] as? [String: Any],
                  let celsius = (tempBlock["current"] as? NSNumber)?.doubleValue, celsius > 0 else { continue }
            // 同一块盘可能被多个 /dev/diskN 指向（APFS 合成卷 / 重复镜像），按型号去重
            if result.contains(where: { $0.model == model }) { continue }
            let healthy = (json["smart_status"] as? [String: Any])
                .flatMap { $0["passed"] as? NSNumber }?.boolValue
            result.append(DiskTemp(device: device, model: model, celsius: celsius, healthy: healthy))
        }
        return result
    }

    /// 只取整块物理盘：disk2/disk3 这类 APFS 合成卷会被 smartctl 挡掉，自然就过滤掉了
    private static func physicalDisks() -> [String] {
        guard let data = run("/usr/sbin/diskutil", ["list", "-plist"]),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let all = plist["AllDisks"] as? [String] else { return [] }
        let whole = all.filter { $0.range(of: "^disk[0-9]+$", options: .regularExpression) != nil }
        return Array(whole.prefix(8))
    }

    private static func run(_ path: String, _ args: [String]) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return data.isEmpty ? nil : data
        } catch {
            return nil
        }
    }
}
