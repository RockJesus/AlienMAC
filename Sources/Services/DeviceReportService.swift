//
//  DeviceReportService.swift
//  AlienMAC
//
//  「一键提交我的 Alienware 设备」：把本机实际识别到的机身码、协议族、灯区命中情况、
//  HID 设备清单打包成一份 JSON。用户不需要填表、不需要会抓包，
//  点一下就能把这份文件发给作者，作者据此把新型号并进机型库/外设库。
//
//  设计约束：
//  - 只收设备识别相关字段，不碰用户名、路径、剪贴板、按键内容；
//  - 提交是「生成文件 + 打开 GitHub issue」两步都可见，不做后台静默上传；
//  - 落盘位置固定两处：桌面（给用户自己看/发邮件）与 App 支持目录（给作者批量导入）。
//

import Foundation
import AppKit
import ApplicationServices

struct DeviceReportHID: Codable, Hashable {
    var vid: String
    var pid: String
    var product: String
    var manufacturer: String
    var transport: String
    /// 内置灯控 / 外设 / 未收录
    var role: String
    var catalog: String
}

struct DeviceReportPayload: Codable {
    var schema: String = "alienmac.device-report/1"
    var generatedAt: String
    var appVersion: String
    var system: [String: String]
    var chassis: [String: String]
    var modelMatch: [String: String]
    var permissions: [String: String]
    var hid: [DeviceReportHID]
    var note: String
}

enum DeviceReportService {

    static let submissionsFolderName = "submissions"

    static var submissionsFolder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("AlienMAC/\(submissionsFolderName)", isDirectory: true)
    }

    // MARK: - 采集

    static func collect() -> DeviceReportPayload {
        var system: [String: String] = [
            "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
            "arch": machineArch(),
            "model": sysctl("hw.model"),
        ]
        if let chip = sysctlOptional("machdep.cpu.brand_string") { system["cpu"] = chip }
        if let smbios = SMBIOS.type1Summary() { system["smbios"] = smbios }

        var chassis: [String: String] = [:]
        var match: [String: String] = [:]
        if let info = AlienFXController.shared.deviceInfo {
            chassis["product"] = info.productName
            chassis["vid"] = String(format: "%04X", info.vendorID)
            chassis["pid"] = String(format: "%04X", info.productID)
            chassis["proto"] = info.proto == .unknown
                ? "未知（\(info.outputReportSize)B 报文，按长度推断为 APIv4）"
                : info.proto.rawValue
            chassis["outputReport"] = "\(info.outputReportSize)"
            chassis["model"] = info.model.name
            chassis["firmware"] = AlienFXController.shared.firmwareVersion ?? "未读到"

            // 机型库命中：拿它反推灯区数与整机码，作者一眼能看出「这款到底有没有入库」
            let key = String(format: "%04X:%04X", info.vendorID, info.productID)
            // 同一个 PID 在库里往往对着一堆机器（0x0550 就有三十多款），只取第一条会认错机型，
            // 所以先用产品名 + 机型名给候选打分，一个都对不上就老实标「PID 共用」并列出候选。
            let hits = ModelCatalog.shared.models.filter { $0.controllers.contains { $0.key == key } }
            let hint = (info.productName + " " + info.model.name).lowercased()
            let ranked = hits.map { ($0, Self.nameScore($0.name, hint: hint)) }.sorted { $0.1 > $1.1 }
            if let best = ranked.first, best.1 > 0 {
                let hit = best.0
                match["name"] = hit.name
                match["zones"] = "\(hit.zoneCount)"
                match["protocolRow"] = hit.protocolRule?.tron ?? "无"
                match["chassisCode"] = hit.chassisCode ?? "无"
                match["kind"] = hit.kind ?? "未分类"
                if ranked.count > 1, ranked[1].1 == best.1 {
                    match["candidates"] = Self.candidateLine(ranked.map { $0.0 })
                    match["confidence"] = "弱（AWCC 设备库同分候选，未定机型）"
                } else {
                    match["confidence"] = "中（AWCC 设备库按产品名打分命中）"
                }
            } else if !hits.isEmpty {
                match["name"] = "未入库（PID \(key) 多家共用）"
                match["zones"] = "未知"
                match["kind"] = "未分类"
                match["candidates"] = Self.candidateLine(hits)
                match["confidence"] = "弱（PID 一对多，产品名是通用串）"
            } else if let result = AlienwareCatalog.matchDetailed(
                productName: info.productName,
                productID: UInt32(info.productID),
                hint: info.model.name.trimmingCharacters(in: .whitespaces)
            ) {
                // 与灯控实际使用的匹配走同一套判定，报告里写的机型就是 App 真在用哪一款
                let hit = result.model
                match["name"] = hit.name
                match["zones"] = hit.zones.map { "\($0)" } ?? "未知"
                match["protocolRow"] = hit.protocol.rawValue
                match["chassisCode"] = hit.generation
                match["kind"] = hit.category
                match["source"] = "App 自带机型表"
                match["confidence"] = result.confidence.rawValue
                if !hit.controllerSummary.isEmpty { match["controllers"] = hit.controllerSummary }
                if !result.candidates.isEmpty {
                    match["candidates"] = result.candidates.prefix(4).map { $0.name }.joined(separator: " / ")
                        + (result.candidates.count > 4 ? " 等 \(result.candidates.count) 款" : "")
                }
            } else {
                match["name"] = "未入库"
            }
        } else {
            chassis["product"] = "未连接灯控（可能被 AWCC 占用，或不是 Alienware）"
        }

        let permissions: [String: String] = [
            "accessibility": AXIsProcessTrusted() ? "on" : "off",
            "inputMonitoring": inputMonitoringGranted() ? "on" : "off",
        ]

        let hid = PeripheralMonitor.shared.devices.map { d -> DeviceReportHID in
            let role: String
            // 机型库能命中的一律算 Alienware 外设：AW558 这类 OEM 代工的 VID 是 04CA，
            // 只看 VID 会全部漏判
            if d.isBuiltIn { role = "内置灯控" }
            else if d.catalogDevice != nil
                        || d.vendorID == 0x187C || d.vendorID == 0x0955 || d.vendorID == 0x413C {
                role = "Alienware 外设"
            } else { role = "其它 HID" }
            let catalog = d.catalogDevice.map { "\($0.model) · \($0.family.title)" } ?? "未收录"
            return DeviceReportHID(vid: String(format: "%04X", d.vendorID),
                                   pid: String(format: "%04X", d.productID),
                                   product: d.product,
                                   manufacturer: d.manufacturer,
                                   transport: d.transport,
                                   role: role,
                                   catalog: catalog)
        }

        return DeviceReportPayload(
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            appVersion: AppVersion.full,
            system: system,
            chassis: chassis,
            modelMatch: match,
            permissions: permissions,
            hid: hid,
            note: "这份报告只含设备识别字段，不含用户名、文件路径、按键与剪贴板内容。"
        )
    }

    // MARK: - 机型打分

    /// 用机型名里的词在「产品名 + 机型名」里命中几个，用来在 PID 一对多时挑最像的那条。
    /// 只数长度 ≥3 的词，避免 "R2"、"m15" 这类短词被当成强证据。
    static func nameScore(_ modelName: String, hint: String) -> Int {
        let separators = CharacterSet(charactersIn: " ·/()（）,，-+")
        let words = modelName.lowercased()
            .components(separatedBy: separators)
            .filter { $0.count >= 3 }
        return words.reduce(0) { $0 + (hint.contains($1) ? 1 : 0) }
    }

    /// 候选机型只报前几条，报告是给人看的，不堆一屏
    static func candidateLine(_ models: [ModelEntry]) -> String {
        models.prefix(4).map { "\($0.name)（\($0.zoneCount) 区）" }.joined(separator: " / ")
            + (models.count > 4 ? " 等 \(models.count) 款" : "")
    }

    // MARK: - 输出

    static func json(_ payload: DeviceReportPayload) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(payload) else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    static func fileName(_ payload: DeviceReportPayload) -> String {
        let model = payload.chassis["pid"] ?? "unknown"
        let stamp = payload.generatedAt
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
        return "AlienMAC-\(model)-\(stamp).json"
    }

    /// 存一份到桌面，返回路径
    @discardableResult
    static func writeToDesktop(_ payload: DeviceReportPayload) -> URL? {
        let desk = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop")
        let url = desk.appendingPathComponent(fileName(payload))
        do {
            try json(payload).write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    /// 存进 App 支持目录（作者批量导入用），返回路径
    @discardableResult
    static func storeSubmission(_ payload: DeviceReportPayload) -> URL? {
        let folder = submissionsFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(fileName(payload))
        do {
            try json(payload).write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    static func copyToPasteboard(_ payload: DeviceReportPayload) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(json(payload), forType: .string)
    }

    /// 预填好的 GitHub issue：标题带机型，正文是报告本身（放在代码块里，避免被当作 markdown 渲染）
    static func issueURL(_ payload: DeviceReportPayload) -> URL? {
        let model = payload.modelMatch["name"] ?? payload.chassis["product"] ?? "未识别机型"
        let pid = payload.chassis["pid"] ?? "----"
        var title = "设备提交：\(model) · PID \(pid)"
        if let zones = payload.modelMatch["zones"] { title += " · \(zones) 灯区" }

        var body = "### 自动生成的设备报告\n\n"
        body += "<!-- 直接点 Submit 即可，不需要补任何内容 -->\n\n"
        body += "```json\n" + json(payload) + "\n```\n"

        var comps = URLComponents(string: "https://github.com/RockJesus/AlienMAC/issues/new")
        comps?.queryItems = [
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "body", value: body),
            URLQueryItem(name: "labels", value: "device-report"),
        ]
        return comps?.url
    }

    // MARK: - 导入（作者侧）

    struct Submission: Identifiable {
        var id: String { file.lastPathComponent }
        var file: URL
        var payload: DeviceReportPayload?
        var summary: String
    }

    /// 上报里出现最多的机型（「优先补谁的协议行」用）；没有上报就返回空
    static func modelLeaderboard() -> [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for item in loadSubmissions() {
            guard let name = item.payload?.modelMatch["name"], !name.isEmpty, name != "未入库" else { continue }
            counts[name, default: 0] += 1
        }
        return counts.sorted { $0.value > $1.value }.map { (name: $0.key, count: $0.value) }
    }

    static func loadSubmissions() -> [Submission] {
        let folder = submissionsFolder
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder,
                                                                       includingPropertiesForKeys: nil)
            .filter({ $0.pathExtension == "json" }) else { return [] }
        return files.map { url in
            let payload = (try? Data(contentsOf: url))
                .flatMap { try? JSONDecoder().decode(DeviceReportPayload.self, from: $0) }
            let summary: String
            if let p = payload {
                summary = "\(p.modelMatch["name"] ?? "未识别") · PID \(p.chassis["pid"] ?? "----") · \(p.appVersion)"
            } else {
                summary = "无法解析"
            }
            return Submission(file: url, payload: payload, summary: summary)
        }
        .sorted { $0.file.lastPathComponent > $1.file.lastPathComponent }
    }

    /// 把别人发来的报告复制进 submissions 目录
    @discardableResult
    static func importFile(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(DeviceReportPayload.self, from: data) else { return false }
        return storeSubmission(payload) != nil
    }

    // MARK: - 系统信息

    private static func machineArch() -> String {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { raw -> String in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
        return machine
    }

    private static func sysctl(_ name: String) -> String {
        sysctlOptional(name) ?? "未知"
    }

    private static func sysctlOptional(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }

    private static func inputMonitoringGranted() -> Bool {
        // IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) 在部分系统上会阻塞，
        // 这里退一步：能与 HID 管理器通信（拿到设备表）就算有输入监控
        !PeripheralMonitor.shared.devices.isEmpty
    }
}
