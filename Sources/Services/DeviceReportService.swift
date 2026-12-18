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
    var schema: String = "alienmac.device-report/2"
    var generatedAt: String
    var appVersion: String
    var system: [String: String]
    var chassis: [String: String]
    var modelMatch: [String: String]
    var permissions: [String: String]
    /// 全量设备清单：机身 + 全部 HID 外设（多接口归并）
    var devices: [InventoryDevice]? = nil
    /// 显示器（EDID 厂商码 / 型号码）
    var displays: [InventoryDisplay]? = nil
    /// USB 设备树（含不暴露 HID 的耳机 / 集线器 / 扩展坞）
    var usb: [InventoryUSB]? = nil
    /// 蓝牙已配对设备（地址不采集）
    var bluetooth: [InventoryBluetooth]? = nil
    /// 分类计数：笔记本 / 键盘 / 鼠标 / 耳机 / 显示器 …
    var categories: [String: Int]? = nil
    /// 采集耗时（毫秒），用来判断是不是没权限扫不全
    var captureMS: Int? = nil
    /// 旧版字段：外设面板视角的 HID 列表（保留兼容）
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
        if let host = SMBIOS.type1Product(), !host.isEmpty { system["hostModel"] = host }
        // 机箱类型比 hw.model 可靠：黑苹果常把 SMBIOS 改成 iMac，机箱仍报笔记本
        if let chassisType = SMBIOS.chassisType() {
            system["bluetoothAuth"] = DeviceInventory.bluetoothAuthText()
        system["chassisType"] = "\(chassisType.text)（代码 \(chassisType.code)）"
        }
        if let kind = SMBIOS.machineKind() { system["machineKind"] = kind }
        system["cores"] = "\(ProcessInfo.processInfo.processorCount)（逻辑 \(ProcessInfo.processInfo.activeProcessorCount)）"
        system["memoryGB"] = String(format: "%.0f", Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824)
        if let awcc = awccVersion() { system["awcc"] = awcc }
        if let mark = GpuModeController.shared.marked?.rawValue { system["gpuModeMark"] = mark }

        // 全量清单一次扫完：机身、全部 HID 外设、显示器、音频都在这里
        let inventory = DeviceInventory.capture()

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
            chassis["boardModel"] = AlienFXController.shared.boardModelCode ?? "未读到"
            chassis["machineKind"] = info.model.category
            if let zones = info.model.zones {
                chassis["zonesInApp"] = "\(zones)（\(info.model.zonesVerified ? "本机实测" : "未实测")）"
            } else {
                chassis["zonesInApp"] = "未知"
            }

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

        // 旧字段 `hid`：按物理设备去重后的扁平列表（外设面板视角），给作者的旧脚本兜底
        let hid = inventory.devices.map { d -> DeviceReportHID in
            let role: String
            if ["笔记本", "台式机", "一体机"].contains(d.kind) {
                role = "内置灯控"
            } else if d.catalog.contains("Alienware")
                        || ["187C", "0955", "413C", "04CA", "0D62"].contains(d.vid) {
                role = "Alienware 外设"
            } else {
                role = "其它 HID"
            }
            return DeviceReportHID(vid: d.vid, pid: d.pid, product: d.product,
                                   manufacturer: d.manufacturer, transport: d.transport,
                                   role: role, catalog: d.catalog)
        }

        let payload = DeviceReportPayload(
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            appVersion: AppVersion.full,
            system: system,
            chassis: chassis,
            modelMatch: match,
            permissions: permissions,
            devices: inventory.devices,
            displays: inventory.displays,
            usb: inventory.usb,
            bluetooth: inventory.bluetooth,
            categories: DeviceInventory.categoryCounts(inventory),
            captureMS: inventory.elapsedMS,
            hid: hid,
            note: "一次采集覆盖机身与全部可接入 HID 外设（键盘/鼠标/耳机/显示器等）；只含设备识别字段，不含序列号、UUID、用户名、路径、按键与剪贴板内容。"
        )
        // 存一份快照（只留最近 3 份）并算出与上次的差异，摘要里会带出来
        saveSnapshot(payload)
        return payload
    }

    /// 分类一行摘要，面板和 issue 标题都用它
    static func categoryLine(_ payload: DeviceReportPayload) -> String {
        guard let counts = payload.categories, !counts.isEmpty else { return "未采集到可分类设备" }
        return DeviceInventory.kindOrder
            .compactMap { kind in counts[kind].map { "\(kind) \($0)" } }
            .joined(separator: " · ")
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

    /// 预填好的 GitHub issue：标题带机型，正文是分类摘要 + 完整数据（太长就改成拖附件）
    ///
    /// GitHub 的 issue 预填走 URL query，超长会被截断，所以完整 JSON 只在较短时内联，
    /// 否则要求把桌面上那份文件拖进来 —— 用户只需一次拖拽，不用手填任何字段。
    static func issueURL(_ payload: DeviceReportPayload) -> URL? {
        // chassis["product"] 在没接上灯控时会是一句占位说明，不能拿来当机型
        var model = payload.modelMatch["name"]
        if (model ?? "").isEmpty,
           let product = payload.chassis["product"], !product.contains("未连接灯控"), !product.isEmpty {
            model = product
        }
        let pid = payload.chassis["pid"] ?? "----"
        let deviceCount = (payload.devices ?? []).count + (payload.displays ?? []).count
        var title: String
        if let model {
            title = "设备提交：\(model) · PID \(pid)"
            if let zones = payload.modelMatch["zones"] { title += " · \(zones) 灯区" }
        } else {
            // 非 Alienware 机身：标题直接写清是外设清单，别让人以为机型没采到
            let host = payload.system["hostModel"] ?? "非 Alienware 机身"
            title = "外设提交：\(host) · \(deviceCount) 台设备"
        }

        var body = "### 一次采集结果（机身 + 全部外接设备 + USB/蓝牙设备树）\n\n"
        body += "<!-- 直接点 Create 即可，不需要补任何内容 -->\n\n"
        body += summaryMarkdown(payload)

        let full = json(payload)
        if full.count <= 3000 {
            body += "\n```json\n" + full + "\n```\n"
        } else {
            body += "\n**完整数据**（含每台设备的 Report Descriptor）已存到桌面："
            body += "`\(fileName(payload))`，请把它拖到这里，GitHub 会自动转成附件。\n"
        }

        var comps = URLComponents(string: "https://github.com/RockJesus/AlienMAC/issues/new")
        comps?.queryItems = [
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "body", value: body),
            URLQueryItem(name: "labels", value: "device-report"),
        ]
        return comps?.url
    }

    /// 给人看的分类摘要：作者扫一眼就知道这台机器有哪些设备、缺哪一类
    static func summaryMarkdown(_ payload: DeviceReportPayload) -> String {
        var lines: [String] = []
        var rows: [(String, Int, String)] = []
        if let counts = payload.categories {
            for kind in DeviceInventory.kindOrder {
                guard let n = counts[kind], n > 0 else { continue }
                let names = (payload.devices ?? []).filter { $0.kind == kind }.map { $0.product }
                    + (payload.displays ?? []).filter { $0.kind == kind }.map { $0.name }
                    + (payload.usb ?? []).filter { $0.kind == kind && !$0.inHID }.map { $0.product }
                    + (payload.bluetooth ?? []).filter { $0.kind == kind }.map { $0.name }
                let sample = names.prefix(3).joined(separator: "、")
                rows.append((kind, n, sample))
            }
        }
        if !rows.isEmpty {
            lines.append("| 分类 | 数量 | 设备 |")
            lines.append("| --- | --- | --- |")
            for row in rows { lines.append("| \(row.0) | \(row.1) | \(row.2) |") }
            lines.append("")
        }

        var chassis: [String] = []
        if let name = payload.modelMatch["name"] { chassis.append("机型 \(name)") }
        if let pid = payload.chassis["pid"] { chassis.append("PID \(pid)") }
        if let proto = payload.chassis["proto"] { chassis.append("协议 \(proto)") }
        if let zones = payload.modelMatch["zones"] { chassis.append("灯区 \(zones)") }
        if let board = payload.chassis["boardModel"], board != "未读到" { chassis.append("板载型号 \(board)") }
        if let fw = payload.chassis["firmware"], fw != "未读到" { chassis.append("固件 \(fw)") }
        if let conf = payload.modelMatch["confidence"] { chassis.append("判定 \(conf)") }
        if !chassis.isEmpty {
            lines.append("**机身**：" + chassis.joined(separator: " · "))
        } else {
            // 非 Alienware 机身：把本机型号和机箱类型说清楚，别只留一片空白
            var bodyLine = "未识别 Alienware 机身"
            var detail: [String] = []
            if let model = payload.system["hostModel"] { detail.append("本机 \(model)") }
            if let box = payload.system["chassisType"] { detail.append(box) }
            if !detail.isEmpty { bodyLine += "（" + detail.joined(separator: " · ") + "）" }
            lines.append("**机身**：\(bodyLine) · 仅外设可并入")
        }

        if let smbios = payload.system["smbios"] { lines.append("**SMBIOS**：\(smbios)") }
        if let chassisType = payload.system["chassisType"] { lines.append("**机箱类型**：\(chassisType)") }
        if let awcc = payload.system["awcc"] { lines.append("**AWCC**：\(awcc)") }
        if let usb = payload.usb, !usb.isEmpty {
            let nonHID = usb.filter { !$0.inHID }.count
            lines.append("**USB 设备树**：\(usb.count) 台（其中未走 HID \(nonHID) 台）")
        }
        if let auth = payload.system["bluetoothAuth"], auth != "已授权" {
            lines.append("**蓝牙授权**：\(auth)（在「系统设置 › 隐私与安全性 › 蓝牙」里允许本 App 才能读到已配对设备）")
        }
        if let bt = payload.bluetooth, !bt.isEmpty {
            lines.append("**蓝牙已配对**：\(bt.count) 台")
        } else {
            lines.append("**蓝牙**：未读到已配对设备（首次采集需在系统弹窗允许「蓝牙」访问）")
        }
        if let usb = payload.usb, !usb.isEmpty {
            // 按层级缩进，多级 Hub 下也能看出谁挂在谁下面
            lines.append("")
            lines.append("**USB 拓扑**：")
            for device in usb.prefix(24) {
                let indent = String(repeating: "　", count: min(device.depth, 4))
                let mark = device.inHID ? "" : "（非 HID）"
                lines.append("\(indent)└ \(device.product) \(device.vid):\(device.pid) \(device.speed)\(mark)")
            }
        }
        if let diff = lastDiff, !diff.isEmpty { lines.append("**较上次**：\(diff)") }
        if let mac = payload.system["macOS"] { lines.append("**系统**：\(mac)") }
        if let ms = payload.captureMS { lines.append("**采集耗时**：\(ms) ms") }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// 上一次采集与这一次的差异文字（进程内缓存，供摘要与面板复用）
    private(set) static var lastDiff: String?

    private static func snapshotsDir() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("AlienMAC/DeviceReports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 一台设备在差异比较里的身份串（不含序列号，只用分类 + 名字 + VID:PID）
    private static func deviceKeys(_ payload: DeviceReportPayload) -> Set<String> {
        var keys = Set<String>()
        for device in payload.devices ?? [] {
            keys.insert("\(device.kind)|\(device.product)|\(device.vid):\(device.pid)")
        }
        for display in payload.displays ?? [] {
            keys.insert("\(display.kind)|\(display.name)|\(display.vendor):\(display.model)")
        }
        for usb in payload.usb ?? [] where !usb.inHID {
            keys.insert("\(usb.kind)|\(usb.product)|\(usb.vid):\(usb.pid)")
        }
        for bt in payload.bluetooth ?? [] {
            keys.insert("\(bt.kind)|\(bt.name)|蓝牙")
        }
        return keys
    }

    private static func readSnapshotKeys(_ url: URL) -> Set<String>? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(DeviceReportPayload.self, from: data) else { return nil }
        return deviceKeys(payload)
    }

    /// 落一份快照，只保留最近 3 份；同时算出与上一份的差异
    static func saveSnapshot(_ payload: DeviceReportPayload) {
        guard let dir = snapshotsDir() else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]))?
            .filter { $0.lastPathComponent.hasPrefix("snap-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent } ?? []
        let previousKeys = files.first.flatMap { readSnapshotKeys($0) }

        if let previousKeys {
            let current = deviceKeys(payload)
            let added = current.subtracting(previousKeys)
            let removed = previousKeys.subtracting(current)
            var parts: [String] = []
            if !added.isEmpty { parts.append("新增 \(added.count) 台（\(added.prefix(3).map { $0.components(separatedBy: "|")[1] }.joined(separator: "、"))）") }
            if !removed.isEmpty { parts.append("移除 \(removed.count) 台（\(removed.prefix(3).map { $0.components(separatedBy: "|")[1] }.joined(separator: "、"))）") }
            lastDiff = parts.isEmpty ? "与上次一致" : parts.joined(separator: " · ")
        } else {
            lastDiff = nil
        }

        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let file = dir.appendingPathComponent("snap-\(stamp).json")
        _ = write(payload, to: file)
        // 只留最近 3 份
        let all = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("snap-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in all.dropFirst(3) { try? FileManager.default.removeItem(at: old) }
    }

    /// 存进任意路径（无界面导出 / 自测用）
    @discardableResult
    static func write(_ payload: DeviceReportPayload, to url: URL) -> Bool {
        do {
            try json(payload).write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    /// 无界面一次性导出：`AlienMAC --dump-device-report <路径>`
    ///
    /// 给作者排查「用户报上来扫不全」用，也用于发布前的端到端自测：
    /// 采集一份、把分类摘要打到 stdout，然后直接退出，不弹任何窗口。
    static func dumpIfRequested() -> Bool {
        let args = CommandLine.arguments
        DeviceInventory.promptBluetooth = false
        guard let index = args.firstIndex(of: "--dump-device-report"),
              index + 1 < args.count else { return false }
        let url = URL(fileURLWithPath: args[index + 1])

        // 机身那一段要等 HID 连上；最多等 5 秒，等不到也照常导出（外设/显示器不受影响）
        let deadline = Date().addingTimeInterval(5)
        while AlienFXController.shared.deviceInfo == nil, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }

        let payload = collect()
        let ok = write(payload, to: url)
        print(summaryMarkdown(payload))
        print("完整报告：\(url.path)（\(ok ? "已写入" : "写入失败")）")
        exit(ok ? 0 : 1)
    }

    /// 已安装的 Alienware Command Center 版本；没装返回 nil
    static func awccVersion() -> String? {
        let path = "/Applications/Alienware Command Center.app"
        guard FileManager.default.fileExists(atPath: path),
              let bundle = Bundle(path: path) else { return nil }
        let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String
        return version.map { "\($0)（已安装）" } ?? "已安装"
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
