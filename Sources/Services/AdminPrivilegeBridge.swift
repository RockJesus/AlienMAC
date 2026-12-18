//
//  AdminPrivilegeBridge.swift
//  AlienMAC
//
//  提权通路：普通用户态写 SMC / NVRAM 返回 NotPrivileged，这里把 bundle 内的
//  root helper（AlienMACFanHelper）经 osascript `with administrator privileges` 拉起，
//  由 root 完成受控写入，结果以 JSON 回传主 App。
//
//  安全约束：
//  · 传给 helper 的参数只走白名单（off/low/high / set/clear / integrated/discrete），
//    不接受任意拼接字符串，避免提权脚本注入；
//  · helper 是一次性进程：写档 + 回读后即退出，不留常驻 root 守护；
//  · 提权被取消 / 失败时如实回传，主 App 不假装写入成功。
//

import Foundation

/// helper 回传结构（与 helper target 的 HelperReply 字段对齐，主侧独立定义一份）
private struct HelperReply: Codable {
    var ok: Bool
    var rc: Int32
    var rpm: Int?
    var note: String
    var shielded: Bool? = nil
    var hasBackup: Bool? = nil
}

/// OC 操作回传（屏蔽独显状态 + 基线备份情况）
struct OcReply {
    var ok: Bool
    var rc: Int32
    var note: String
    var shielded: Bool?
    var hasBackup: Bool?
}

/// helper 自检回传：字段与 helper target 的 SelfCheckReport 对齐
struct HelperSelfCheck {
    var ok: Bool
    var lines: [String]
}

private struct HelperSelfCheckWire: Codable {
    var ok: Bool
    var note: String
    var arch: String
    var uid: Int32
    var euid: Int32
    var root: Bool
    var smc: String
    var kext: String
    var oc: String
    var helper: String
}

final class AdminPrivilegeBridge {

    static let shared = AdminPrivilegeBridge()

    private static let helperName = "AlienMACFanHelper"

    /// bundle 内 helper 绝对路径
    var helperPath: String {
        Bundle.main.bundlePath + "/Contents/MacOS/" + Self.helperName
    }

    private let queue = DispatchQueue(label: "com.alienmac.adminbridge", qos: .userInitiated)

    private init() {}

    // MARK: - 白名单参数

    private static let fanTiers: Set<String> = ["off", "low", "high"]
    private static let gpuModes: Set<String> = ["integrated", "discrete"]

    // MARK: - 提权执行

    /// 提权写风扇档。completion 回传 (ok, rc, rpm, note)。
    func writeFan(tier: String, completion: @escaping (Bool, Int32, Int?, String) -> Void) {
        guard Self.fanTiers.contains(tier) else {
            completion(false, -1, nil, "非法风扇档位")
            return
        }
        runHelper(["fan", tier], completion: completion)
    }

    /// 提权写 GPU 模式标记。mode: integrated / discrete。
    func markGpu(mode: String, completion: @escaping (Bool, Int32, Int?, String) -> Void) {
        guard Self.gpuModes.contains(mode) else {
            completion(false, -1, nil, "非法 GPU 模式")
            return
        }
        runHelper(["nvram", "set", mode], completion: completion)
    }

    /// 提权清除 GPU 模式标记。
    func clearGpu(completion: @escaping (Bool, Int32, Int?, String) -> Void) {
        runHelper(["nvram", "clear"], completion: completion)
    }

    // MARK: - OpenCore 配置切换（重启生效）

    /// 提权改 OC 配置：integrated 屏蔽独显 / discrete 解除屏蔽。
    func setOc(mode: String, completion: @escaping (OcReply) -> Void) {
        guard Self.gpuModes.contains(mode) else {
            completion(OcReply(ok: false, rc: -1, note: "非法 GPU 模式", shielded: nil, hasBackup: nil))
            return
        }
        runHelperOc(["oc", "set", mode], completion: completion)
    }

    /// 提权恢复 OC 基线备份。
    func restoreOc(completion: @escaping (OcReply) -> Void) {
        runHelperOc(["oc", "restore"], completion: completion)
    }

    /// 只读 OC 屏蔽状态与备份情况。普通用户态直跑 helper，绝不提权、不在开机时弹密码框；
    /// EFI 未挂载导致读不到时，面板给出中性提示，提权挂载留到用户点档位 / 恢复基线时进行。
    func ocStatus(completion: @escaping (OcReply) -> Void) {
        runHelperPlainOc(["oc", "status"], completion: completion)
    }

    /// 提权只读探测写键是否存在（不需要写权限，但统一走 helper 路径便于 root 环境判定）。
    func probe(completion: @escaping (Bool, Int32, String) -> Void) {
        runHelper(["probe"]) { ok, rc, _, note in
            completion(ok, rc, note)
        }
    }

    /// helper 只读自检（普通用户态直跑，不提权、不弹密码框）。
    /// 把架构 / 身份 / SMC / kext / OC 分开报，方便判断风扇写档失败到底卡在哪一层。
    func selfCheck(completion: @escaping (HelperSelfCheck) -> Void) {
        queue.async {
            let helper = self.helperPath
            guard FileManager.default.fileExists(atPath: helper) else {
                DispatchQueue.main.async {
                    completion(HelperSelfCheck(ok: false, lines: [
                        "helper 路径：\(helper)",
                        "状态：文件不存在，说明这个 app 包没带 AlienMACFanHelper"
                    ]))
                }
                return
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: helper)
            process.arguments = ["selfcheck"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            process.terminationHandler = { proc in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let raw = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                var lines: [String]
                var ok = false
                if let wire = try? JSONDecoder().decode(HelperSelfCheckWire.self,
                                                        from: Data(raw.utf8)) {
                    ok = wire.ok
                    lines = [
                        "helper 路径：\(helper)",
                        "架构：\(wire.arch) · 身份：\(wire.root ? "root(\(wire.euid))" : "用户(\(wire.uid))")",
                        "SMC 通路：\(wire.smc)",
                        "ACPI kext：\(wire.kext)",
                        "OC 配置：\(wire.oc)"
                    ]
                } else {
                    lines = [
                        "helper 路径：\(helper)",
                        "状态：helper 返回无法解析（退出码 \(proc.terminationStatus)）",
                        raw.isEmpty ? "输出：空" : "输出：\(raw)"
                    ]
                }
                let out = HelperSelfCheck(ok: ok, lines: lines)
                DispatchQueue.main.async { completion(out) }
            }

            do {
                try process.run()
            } catch {
                DispatchQueue.main.async {
                    completion(HelperSelfCheck(ok: false, lines: [
                        "helper 路径：\(helper)",
                        "状态：无法启动（\(error.localizedDescription)），可能签名被系统拒绝"
                    ]))
                }
            }
        }
    }

    // MARK: - 底层：osascript 提权跑临时脚本

    private func runHelper(_ args: [String], completion: @escaping (Bool, Int32, Int?, String) -> Void) {
        queue.async {
            guard FileManager.default.fileExists(atPath: self.helperPath) else {
                DispatchQueue.main.async {
                    completion(false, -2, nil, "提权 helper 缺失，请重新安装 AlienMAC")
                }
                return
            }

            // 临时脚本：exec 白名单参数的 helper；参数已在上面校验，不做 shell 字符串拼接。
            let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("alienmac-helper-\(UUID().uuidString).sh")
            let script = "#!/bin/bash\nexec \"\(self.helperPath)\" \(args.joined(separator: " "))\n"
            do {
                try script.write(to: tmp, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmp.path)
            } catch {
                DispatchQueue.main.async {
                    completion(false, -3, nil, "提权脚本写入失败：\(error.localizedDescription)")
                }
                return
            }
            defer { try? FileManager.default.removeItem(at: tmp) }

            let command = "do shell script \"bash \(tmp.path)\" with administrator privileges"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", command]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            process.terminationHandler = { proc in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let reply = Self.parseReply(raw)
                DispatchQueue.main.async {
                    completion(proc.terminationStatus == 0 && reply?.ok == true,
                               reply?.rc ?? proc.terminationStatus,
                               reply?.rpm,
                               reply?.note ?? raw)
                }
            }

            do {
                try process.run()
            } catch {
                DispatchQueue.main.async {
                    completion(false, -4, nil, "无法调用 osascript：\(error.localizedDescription)")
                }
            }
        }
    }

    private static func parseReply(_ raw: String) -> HelperReply? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(HelperReply.self, from: data)
    }

    /// 普通用户态直跑 helper（不经 osascript 提权），仅供只读探测使用；写操作仍走提权通路。
    private func runHelperPlainOc(_ args: [String], completion: @escaping (OcReply) -> Void) {
        queue.async {
            guard FileManager.default.fileExists(atPath: self.helperPath) else {
                DispatchQueue.main.async {
                    completion(OcReply(ok: false, rc: -2, note: "提权 helper 缺失，请重新安装 AlienMAC",
                                       shielded: nil, hasBackup: nil))
                }
                return
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: self.helperPath)
            process.arguments = args
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            process.terminationHandler = { proc in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let reply = Self.parseReply(raw)
                let out = OcReply(ok: proc.terminationStatus == 0 && reply?.ok == true,
                                  rc: reply?.rc ?? proc.terminationStatus,
                                  note: reply?.note ?? raw,
                                  shielded: reply?.shielded,
                                  hasBackup: reply?.hasBackup)
                DispatchQueue.main.async { completion(out) }
            }

            do {
                try process.run()
            } catch {
                DispatchQueue.main.async {
                    completion(OcReply(ok: false, rc: -4, note: "无法启动 helper：\(error.localizedDescription)",
                                       shielded: nil, hasBackup: nil))
                }
            }
        }
    }

    /// OC 专用提权执行：回传屏蔽状态与备份情况。脚本构造与白名单校验同 runHelper。
    private func runHelperOc(_ args: [String], completion: @escaping (OcReply) -> Void) {
        queue.async {
            guard FileManager.default.fileExists(atPath: self.helperPath) else {
                DispatchQueue.main.async {
                    completion(OcReply(ok: false, rc: -2, note: "提权 helper 缺失，请重新安装 AlienMAC",
                                       shielded: nil, hasBackup: nil))
                }
                return
            }

            let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("alienmac-oc-\(UUID().uuidString).sh")
            let script = "#!/bin/bash\nexec \"\(self.helperPath)\" \(args.joined(separator: " "))\n"
            do {
                try script.write(to: tmp, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmp.path)
            } catch {
                DispatchQueue.main.async {
                    completion(OcReply(ok: false, rc: -3, note: "提权脚本写入失败：\(error.localizedDescription)",
                                       shielded: nil, hasBackup: nil))
                }
                return
            }
            defer { try? FileManager.default.removeItem(at: tmp) }

            let command = "do shell script \"bash \(tmp.path)\" with administrator privileges"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", command]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            process.terminationHandler = { proc in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let reply = Self.parseReply(raw)
                let out = OcReply(ok: proc.terminationStatus == 0 && reply?.ok == true,
                                  rc: reply?.rc ?? proc.terminationStatus,
                                  note: reply?.note ?? raw,
                                  shielded: reply?.shielded,
                                  hasBackup: reply?.hasBackup)
                DispatchQueue.main.async { completion(out) }
            }

            do {
                try process.run()
            } catch {
                DispatchQueue.main.async {
                    completion(OcReply(ok: false, rc: -4, note: "无法调用 osascript：\(error.localizedDescription)",
                                       shielded: nil, hasBackup: nil))
                }
            }
        }
    }
}
