//
//  OcConfigController.swift
//  AlienMACFanHelper
//
//  root 身份执行的 OpenCore 配置切换：定位 OC EFI → 备份基线 → 按目标模式
//  改写 boot-args（-wegnoegpu 屏蔽独显）→ plutil 校验 → 回读状态。
//  本文件只被独立 helper target 编译，不进主 App 二进制。
//
//  边界（必须在主侧 UI 如实告知）：
//  · macOS 无 mux 控制 API，运行中不能热切；本控制器只改下次启动加载的 OC 配置。
//  · 17R4 GTX1060 在 macOS 26 无 Web Driver，独显直连内屏点不亮；独显方向为占位。
//  · 只动 boot-args 里的 -wegnoegpu 标记，不碰核显注入 / PlatformInfo / 其他 kext。
//

import Foundation

/// OC 配置一次操作的结果（主侧 HelperReply 字段与之对齐）
struct OcResult {
    var ok: Bool
    var rc: Int32
    var note: String
    var shielded: Bool?   // 当前是否屏蔽独显（integrated 态）
    var hasBackup: Bool?  // 是否存在 alienmac 基线备份
}

enum OcConfig {

    private static let bootArgsGUID = "7C436110-AB2A-4BBB-A880-FE41995C9F82"
    private static let shieldFlag = "-wegnoegpu"
    private static let backupSuffix = ".bak-alienmac"

    // MARK: - 定位 OC

    static func ocDirectory() -> String? {
        // 1) 已挂载卷
        if let mounted = mountedOcRoot() { return mounted }
        // 2) 挂载候选 EFI 分区后再找
        mountEfiCandidates()
        return mountedOcRoot()
    }

    private static func mountedOcRoot() -> String? {
        guard let volumes = try? FileManager.default.contentsOfDirectory(atPath: "/Volumes") else { return nil }
        for vol in volumes {
            let ocDir = "/Volumes/\(vol)/EFI/OC"
            let cfg = ocDir + "/config.plist"
            let efi = ocDir + "/OpenCore.efi"
            // 必须同时存在配置与引导器，避免只凭 config.plist 误命中无关盘
            if FileManager.default.fileExists(atPath: cfg),
               FileManager.default.fileExists(atPath: efi) {
                return ocDir
            }
        }
        return nil
    }

    private static func mountEfiCandidates() {
        // 解析 diskutil list 找 EFI 分区，挂载后由 mountedOcRoot 识别。
        // 行形如：   1:                EFI NO NAME   199.2 MB   disk0s1
        let out = run("/usr/sbin/diskutil", ["list"])
        let lines = out.split(separator: "\n")
        for line in lines {
            let s = String(line)
            guard s.contains("EFI") else { continue }
            guard let range = s.range(of: "disk[0-9]+s[0-9]+", options: .regularExpression) else { continue }
            _ = run("/usr/sbin/diskutil", ["mount", String(s[range])])
        }
    }

    // MARK: - 模式切换

    static func apply(mode: String) -> OcResult {
        guard mode == "integrated" || mode == "discrete" else {
            return OcResult(ok: false, rc: -2, note: "非法模式 \(mode)", shielded: nil, hasBackup: nil)
        }
        guard let ocDir = ocDirectory() else {
            return OcResult(ok: false, rc: -1, note: "未找到 OpenCore EFI（非 17R4 或 EFI 未挂载）", shielded: nil, hasBackup: nil)
        }
        let shieldDiscrete = (mode == "integrated")

        // 首次改写前备份基线；已有备份不覆盖，保留原始基线
        if !hasBackup(ocDir) { _ = backupBaseline(ocDir) }

        guard var dict = loadConfig(ocDir) else {
            return OcResult(ok: false, rc: -3, note: "config.plist 解析失败", shielded: nil, hasBackup: hasBackup(ocDir))
        }

        let args = bootArgs(of: dict)
        let nextArgs = shieldDiscrete ? addFlag(args, shieldFlag) : removeFlag(args, shieldFlag)
        guard nextArgs != args else {
            let nowShielded = args.contains(shieldFlag)
            return OcResult(ok: true, rc: 0, note: "已是目标模式", shielded: nowShielded, hasBackup: hasBackup(ocDir))
        }
        setBootArgs(&dict, nextArgs)

        guard saveConfig(ocDir, dict), lint(ocDir) else {
            return OcResult(ok: false, rc: -4, note: "写回或校验失败，未覆盖原配置", shielded: nil, hasBackup: hasBackup(ocDir))
        }

        // 回读校验：确认磁盘上的实际状态与目标一致
        guard let verify = loadConfig(ocDir) else {
            return OcResult(ok: false, rc: -5, note: "回读校验失败", shielded: nil, hasBackup: hasBackup(ocDir))
        }
        let verifyShielded = bootArgs(of: verify).contains(shieldFlag)
        guard verifyShielded == shieldDiscrete else {
            return OcResult(ok: false, rc: -6, note: "回读与目标不一致", shielded: verifyShielded, hasBackup: hasBackup(ocDir))
        }
        return OcResult(ok: true, rc: 0, note: "已写入 \(mode)，重启后由 OpenCore 加载", shielded: verifyShielded, hasBackup: true)
    }

    static func restore() -> OcResult {
        guard let ocDir = ocDirectory() else {
            return OcResult(ok: false, rc: -1, note: "未找到 OpenCore EFI", shielded: nil, hasBackup: nil)
        }
        guard hasBackup(ocDir) else {
            return OcResult(ok: false, rc: -2, note: "无基线备份可恢复", shielded: nil, hasBackup: false)
        }
        guard restoreBaseline(ocDir), lint(ocDir) else {
            return OcResult(ok: false, rc: -3, note: "恢复或校验失败", shielded: nil, hasBackup: true)
        }
        guard let dict = loadConfig(ocDir) else {
            return OcResult(ok: false, rc: -4, note: "恢复后解析失败", shielded: nil, hasBackup: true)
        }
        return OcResult(ok: true, rc: 0, note: "已恢复基线配置", shielded: bootArgs(of: dict).contains(shieldFlag), hasBackup: true)
    }

    static func status() -> OcResult {
        guard let ocDir = ocDirectory(), let dict = loadConfig(ocDir) else {
            return OcResult(ok: false, rc: -1, note: "未找到 OC 配置", shielded: nil, hasBackup: nil)
        }
        return OcResult(ok: true, rc: 0, note: "", shielded: bootArgs(of: dict).contains(shieldFlag), hasBackup: hasBackup(ocDir))
    }

    // MARK: - plist 读写

    private static func loadConfig(_ ocDir: String) -> [String: Any]? {
        let cfg = ocDir + "/config.plist"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: cfg)),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plist as? [String: Any] else { return nil }
        return dict
    }

    private static func saveConfig(_ ocDir: String, _ dict: [String: Any]) -> Bool {
        let cfg = ocDir + "/config.plist"
        guard let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) else { return false }
        do {
            try data.write(to: URL(fileURLWithPath: cfg), options: .atomic)
            return true
        } catch { return false }
    }

    private static func lint(_ ocDir: String) -> Bool {
        runReturn("/usr/bin/plutil", ["-lint", ocDir + "/config.plist"]) == 0
    }

    private static func bootArgs(of dict: [String: Any]) -> String {
        let nv = dict["NVRAM"] as? [String: Any]
        let add = nv?["Add"] as? [String: Any]
        let guid = add?[bootArgsGUID] as? [String: Any]
        return guid?["boot-args"] as? String ?? ""
    }

    private static func setBootArgs(_ dict: inout [String: Any], _ args: String) {
        var nv = (dict["NVRAM"] as? [String: Any]) ?? [:]
        var add = (nv["Add"] as? [String: Any]) ?? [:]
        var guid = (add[bootArgsGUID] as? [String: Any]) ?? [:]
        guid["boot-args"] = args
        add[bootArgsGUID] = guid
        nv["Add"] = add
        dict["NVRAM"] = nv
    }

    // MARK: - 基线备份

    private static func hasBackup(_ ocDir: String) -> Bool {
        FileManager.default.fileExists(atPath: ocDir + "/config.plist" + backupSuffix)
    }

    private static func backupBaseline(_ ocDir: String) -> Bool {
        let src = ocDir + "/config.plist"
        let dst = src + backupSuffix
        do {
            try FileManager.default.copyItem(atPath: src, toPath: dst)
            return true
        } catch { return false }
    }

    private static func restoreBaseline(_ ocDir: String) -> Bool {
        let src = ocDir + "/config.plist" + backupSuffix
        let dst = ocDir + "/config.plist"
        do {
            try FileManager.default.removeItem(atPath: dst)
            try FileManager.default.copyItem(atPath: src, toPath: dst)
            return true
        } catch { return false }
    }

    // MARK: - boot-args 标记增删

    private static func addFlag(_ args: String, _ flag: String) -> String {
        let parts = args.split(separator: " ").map(String.init)
        if parts.contains(flag) { return args }
        return (parts + [flag]).joined(separator: " ")
    }

    private static func removeFlag(_ args: String, _ flag: String) -> String {
        let parts = args.split(separator: " ").map(String.init).filter { $0 != flag }
        return parts.joined(separator: " ")
    }

    // MARK: - 进程

    private static func run(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run(); p.waitUntilExit() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func runReturn(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
    }
}
