//
//  main.swift
//  AlienMACFanHelper
//
//  独立提权 helper（root 身份由主 App 经 osascript `with administrator privileges` 拉起）。
//  只做两类受控动作，结果以 JSON 打到 stdout，退出码 0=成功 / 1=失败：
//
//    AlienMACFanHelper fan <off|low|high>      写风扇档并回读转速
//    AlienMACFanHelper nvram set <mode>        写 GPU 模式标记（integrated|discrete）
//    AlienMACFanHelper nvram clear             清除 GPU 模式标记
//    AlienMACFanHelper oc set <mode>           改 OC 配置：integrated 屏蔽独显 / discrete 解除屏蔽
//    AlienMACFanHelper oc restore              恢复 OC 基线备份
//    AlienMACFanHelper oc status               只读 OC 屏蔽状态与备份情况
//    AlienMACFanHelper probe                   只读探测写键是否存在
//    AlienMACFanHelper selfcheck               只读自检：架构 / 身份 / SMC / kext / OC
//    AlienMACFanHelper acpi gops               只读经 kext 调 GOPS 读 CDSP 位图
//    AlienMACFanHelper acpi swuv               经 kext 投递 SWUV toggle mux
//
//  本文件不进主 App 二进制；主 App 不直接调用，全部经提权 bridge 拉起本 helper。
//

import Foundation

struct HelperReply: Codable {
    var ok: Bool
    var rc: Int32
    var rpm: Int?
    var note: String
    var shielded: Bool? = nil
    var hasBackup: Bool? = nil
    var value: Int? = nil
}

func printReply(_ reply: HelperReply) -> Never {
    if let data = try? JSONEncoder().encode(reply),
       let text = String(data: data, encoding: .utf8) {
        print(text)
    } else {
        let rpmText = reply.rpm.map { String($0) } ?? "null"
        let shieldText = reply.shielded.map { $0 ? "true" : "false" } ?? "null"
        let backupText = reply.hasBackup.map { $0 ? "true" : "false" } ?? "null"
        let valueText = reply.value.map { String($0) } ?? "null"
        print("{\"ok\":\(reply.ok),\"rc\":\(reply.rc),\"rpm\":\(rpmText),\"note\":\"\(reply.note)\",\"shielded\":\(shieldText),\"hasBackup\":\(backupText),\"value\":\(valueText)}")
    }
    exit(reply.ok ? 0 : 1)
}

func runFan(_ args: [String]) {
    guard let tier = args.first else {
        printReply(HelperReply(ok: false, rc: -1, rpm: nil, note: "缺少风扇档位"))
    }
    let result = SMCControl.writeTier(tier)
    printReply(HelperReply(ok: result.ok, rc: result.rc, rpm: result.rpm, note: result.note))
}

func runNVRAM(_ args: [String]) {
    guard let action = args.first else {
        printReply(HelperReply(ok: false, rc: -1, rpm: nil, note: "缺少 nvram 动作"))
    }
    let key = "alienmac-gpu-mode"
    var arguments: [String]
    switch action {
    case "set":
        guard let mode = args.dropFirst().first,
              mode == "integrated" || mode == "discrete" else {
            printReply(HelperReply(ok: false, rc: -1, rpm: nil, note: "缺少或非法的 GPU 模式"))
        }
        arguments = ["\(key)=\(mode)"]
    case "clear":
        arguments = ["-d", key]
    default:
        printReply(HelperReply(ok: false, rc: -1, rpm: nil, note: "未知 nvram 动作 \(action)"))
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/nvram")
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
    } catch {
        printReply(HelperReply(ok: false, rc: -2, rpm: nil, note: "无法调用 nvram：\(error.localizedDescription)"))
    }
    process.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let err = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if process.terminationStatus == 0 {
        printReply(HelperReply(ok: true, rc: 0, rpm: nil, note: ""))
    } else {
        printReply(HelperReply(ok: false, rc: process.terminationStatus, rpm: nil,
                               note: err.isEmpty ? "nvram 写入失败" : err))
    }
}

func runAcpi(_ args: [String]) {
    guard let action = args.first else {
        printReply(HelperReply(ok: false, rc: -1, rpm: nil, note: "缺少 acpi 动作（gops / swuv）"))
    }
    let result: AcpiCtl.Result
    switch action {
    case "gops":
        result = AcpiCtl.gops()
    case "swuv":
        result = AcpiCtl.swuv()
    default:
        printReply(HelperReply(ok: false, rc: -3, rpm: nil, note: "未知 acpi 动作 \(action)"))
    }
    printReply(HelperReply(ok: result.ok, rc: result.rc, rpm: nil, note: result.note,
                           value: result.value.map { Int($0) }))
}

func runProbe() {
    let present = SMCControl.writeKeysPresent()
    printReply(HelperReply(ok: true, rc: 0, rpm: nil, note: present.joined(separator: ","),
                           shielded: nil, hasBackup: nil))
}

func runOc(_ args: [String]) {
    guard let action = args.first else {
        printReply(HelperReply(ok: false, rc: -1, rpm: nil, note: "缺少 oc 动作（set / restore / status）",
                               shielded: nil, hasBackup: nil))
    }
    let result: OcResult
    switch action {
    case "set":
        guard let mode = args.dropFirst().first else {
            printReply(HelperReply(ok: false, rc: -2, rpm: nil, note: "缺少 OC 模式",
                                   shielded: nil, hasBackup: nil))
        }
        result = OcConfig.apply(mode: mode)
    case "restore":
        result = OcConfig.restore()
    case "status":
        result = OcConfig.status()
    default:
        printReply(HelperReply(ok: false, rc: -3, rpm: nil, note: "未知 oc 动作 \(action)",
                               shielded: nil, hasBackup: nil))
    }
    printReply(HelperReply(ok: result.ok, rc: result.rc, rpm: nil, note: result.note,
                           shielded: result.shielded, hasBackup: result.hasBackup))
}

/// 自检报告：把「签名 / 权限 / 设备通路 / OC 状态」四类失败原因分开上报，
/// 主 App 直接逐行展示，不用再靠差分猜测风扇写档为什么失败。
struct SelfCheckReport: Codable {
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

func currentArch() -> String {
    var uts = utsname()
    _ = uname(&uts)
    let size = MemoryLayout.size(ofValue: uts.machine)
    return withUnsafePointer(to: &uts.machine) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: size) { String(cString: $0) }
    }
}

func runSelfCheck() {
    let uid = Int32(bitPattern: getuid())
    let euid = Int32(bitPattern: geteuid())
    let smcProblem = SMCControl.connectivity()
    let kextProblem = AcpiCtl.availability()
    let oc = OcConfig.status()
    let ocText: String
    if oc.ok {
        let shield = oc.shielded.map { $0 ? "已屏蔽独显" : "独显未屏蔽" } ?? "屏蔽状态未知"
        let backup = oc.hasBackup.map { $0 ? "有基线备份" : "无基线备份" } ?? ""
        ocText = backup.isEmpty ? shield : "\(shield)，\(backup)"
    } else {
        ocText = "读不到 OC 配置：\(oc.note)"
    }

    let report = SelfCheckReport(
        ok: smcProblem == nil,
        note: smcProblem == nil ? "SMC 通路可用" : (smcProblem ?? ""),
        arch: currentArch(),
        uid: uid,
        euid: euid,
        root: euid == 0,
        smc: smcProblem ?? "正常",
        kext: kextProblem ?? "正常",
        oc: ocText,
        helper: CommandLine.arguments.first ?? "AlienMACFanHelper"
    )
    if let data = try? JSONEncoder().encode(report),
       let text = String(data: data, encoding: .utf8) {
        print(text)
    }
    exit(report.ok ? 0 : 1)
}

let arguments = CommandLine.arguments.dropFirst()
guard let command = arguments.first else {
    printReply(HelperReply(ok: false, rc: -1, rpm: nil, note: "缺少子命令（fan / nvram / oc / probe）",
                           shielded: nil, hasBackup: nil))
}

switch command {
case "fan":
    runFan(Array(arguments.dropFirst()))
case "nvram":
    runNVRAM(Array(arguments.dropFirst()))
case "oc":
    runOc(Array(arguments.dropFirst()))
case "acpi":
    runAcpi(Array(arguments.dropFirst()))
case "probe":
    runProbe()
case "selfcheck":
    runSelfCheck()
default:
    printReply(HelperReply(ok: false, rc: -1, rpm: nil, note: "未知命令 \(command)",
                           shielded: nil, hasBackup: nil))
}
