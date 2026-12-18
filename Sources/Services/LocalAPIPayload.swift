//
//  LocalAPIPayload.swift
//  AlienMAC
//
//  HA 自定义集成（ha-alienware）用的本地接口 v1：状态快照 + 灯光命令。
//  契约固定写在 https://github.com/RockJesus/ha-alienware/blob/main/docs/api.md，
//  字段有任何增删都要同时改 version——集成那边版本对不上会直接拒连，
//  比连上去之后读到一堆不认识的东西更好查。
//
//  只读 SMC 和外设监控的现成快照，不额外开销；WebBridge 已经把这套服务常驻在 8899。
//

import AppKit
import Foundation
import IOKit
import SwiftUI

enum LocalAPI {

    /// 接口版本，与 docs/api.md 和集成的 API_VERSION 三处必须一致
    static let version = 1
    static let tokenKey = "AlienMAC.localAPIToken"

    /// 访问令牌。空串表示不校验——只在可信内网这么用，公网必须设。
    static var token: String {
        get { UserDefaults.standard.string(forKey: tokenKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: tokenKey) }
    }

    static var authRequired: Bool { !token.isEmpty }

    // MARK: - 身份

    private static var cachedSerial: String?

    /// 机器序列号。集成拿它当 unique_id，换 IP 也能认出是同一台机器。
    static var serial: String {
        if let cachedSerial { return cachedSerial }
        let value = readSerialNumber() ?? "ALIENMAC-\(Host.current().localizedName ?? "mac")"
        cachedSerial = value
        return value
    }

    static var modelName: String {
        LightingViewModel.shared.controller.model.name
    }

    /// 机器名（Bonjour 里那台 Mac 的名字），如 iMac / alienware。
    /// 复用 hostInfo 的取法，不在主线程做 DNS 反解。
    static var hostLabel: String {
        let raw = rawHostName
        let name = raw.hasSuffix(".local") ? String(raw.dropLast(6)) : raw
        return name.isEmpty ? "Mac" : name
    }

    /// 集成里设备卡片的标题。
    ///
    /// 只写机型不够：iMac 上没有 Alienware 机身，model 退化成泛化名「Alienware」，
    /// 而 17 R4 起机那一刻模型还没握手完也还是「Alienware」，两台机器在 HA 的
    /// 「已发现」里就是两张一模一样的卡，用户不知道该点哪张。带上机器名才分得开。
    static var deviceName: String { "\(modelName) · \(hostLabel)" }

    private static func readSerialNumber() -> String? {
        let service = IOServiceGetMatchingService(
            kIOMasterPortDefault, IOServiceMatching("IOPlatformExpertDevice")
        )
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let raw = IORegistryEntryCreateCFProperty(
            service,
            "IOPlatformSerialNumber" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Bonjour

    /// NWListener 的 TXT 是 DNS-SD 的 length-prefixed 原始字节，不是 plist 字典。
    /// serial 必须在里面：集成没有它就没法判断「这台是不是我加过的那台」。
    static func txtRecord() -> Data {
        let fields: [(String, String)] = [
            ("name", deviceName),
            ("model", modelName),
            // 机器名单独发一条：集成拿它给发现卡片补「哪台机器」，
            // 老版 App 没有这条就只能退回 SRV 主机名。
            ("host", hostLabel),
            ("serial", serial),
            ("api", "\(version)"),
            ("auth", authRequired ? "1" : "0"),
            ("path", "/api/v1")
        ]
        var data = Data()
        for (key, value) in fields {
            let entry = Data("\(key)=\(value)".utf8)
            // 单条上限 255 字节；超长的宁可整条丢掉也别塞坏整个 TXT
            guard entry.count <= 255 else { continue }
            data.append(UInt8(entry.count))
            data.append(entry)
        }
        return data
    }

    /// Bonjour 服务名。带序列号是为了同一网段多台 Alienware 不重名。
    static var serviceName: String { "AlienMAC-\(serial)" }

    // MARK: - 鉴权

    static func authorized(_ authorization: String) -> Bool {
        let expected = token
        guard !expected.isEmpty else { return true }
        let raw = authorization.trimmingCharacters(in: .whitespaces)
        let prefix = "bearer "
        guard raw.lowercased().hasPrefix(prefix) else { return false }
        return String(raw.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces) == expected
    }

    // MARK: - 状态快照

    /// 13 个灯区的稳定 id / 类型。id 一旦发布就不能改——HA 是拿它当实体 unique_id 的。
    /// kind 决定集成那边建什么颜色的灯：
    ///   rgb        —— 真能下发颜色的 11 盏硬件灯
    ///   brightness —— 宏键只吃亮度（官方 OnlyForBrightnessSupport）
    ///   switch     —— 电源键在 17 R4 上没有可寻址的灯，映射的是 App 里「灯效跟随灯区」开关
    private static let zoneLights: [(zone: LightZone, id: String, kind: String)] = [
        (.alienHead,        "zone_alien_head",    "rgb"),
        (.screenLogo,       "zone_screen_logo",   "rgb"),
        (.powerButton,      "zone_power_button",  "switch"),
        (.macroKeys,        "zone_macro_keys",    "brightness"),
        (.keyboardLeft,     "zone_kb_left",       "rgb"),
        (.keyboardMidLeft,  "zone_kb_mid_left",   "rgb"),
        (.keyboardMidRight, "zone_kb_mid_right",  "rgb"),
        (.keyboardRight,    "zone_kb_right",      "rgb"),
        (.touchpad,         "zone_touchpad",      "rgb"),
        (.tronLeft,         "zone_tron_left",     "rgb"),
        (.tronRight,        "zone_tron_right",    "rgb"),
        (.lcdPanelLeft,     "zone_lcd_left",      "rgb"),
        (.lcdPanelRight,    "zone_lcd_right",     "rgb")
    ]

    static func stateJSON() -> String {
        encode(state()) ?? "{\"error\":\"encode-failed\"}"
    }

    static func state() -> [String: Any] {
        let vm = LightingViewModel.shared
        let fx = AlienFXController.shared
        let lightingInfo: [String: Any] = [
            "available": fx.isConnected,
            "model": fx.deviceInfo?.productName ?? LocalAPI.modelName,
            "firmware": fx.firmwareVersion ?? "",
            // 没接管就是 0 区：HA 里一眼能分出「没插本体」和「插了但只认到 9 个区」
            "zones": fx.isConnected ? zoneLights.count : 0,
            "protocol": fx.deviceInfo?.proto.rawValue ?? ""
        ]
        let allOn = !vm.isLightsOff
        let keyboardOn = allOn && zoneLit(.keyboardMidLeft)
        let (r, g, b) = rgbComponents(of: vm.currentColor)
        // 界面上的亮度是 0–100，HA 的 brightness 也是 0–100，中间不再换算，
        // 免得到处乘 2.55 之后四舍五入把 1% 抹成 0%（那等于关灯）。
        let brightness = Int(vm.brightness.rounded())
        let effect = vm.currentEffect.rawValue
        let effects = LightEffect.allCases.map { $0.rawValue }

        // 没有真机身灯控时，这 13 个区只活在 App 的 3D 模型里，推上去就是一排
        // 点了没反应的实体，所以干脆不发。接上 Alienware 本体后 available 翻真，
        // 集成下一轮轮询自己会把实体建出来，不需要重装。
        let chassisAvailable = AlienFXController.shared.isConnected
        var lights: [[String: Any]] = []
        if chassisAvailable {
            // 先摊 13 个灯区，再放两个聚合灯。聚合灯是 v1 就有的 id，
            // 老用户 HA 里的实体和自动化靠它们活着，扩灯区不能把它们改掉。
            lights = zoneLights.map { item in
                var entry: [String: Any] = [
                    "id": item.id,
                    "name": item.zone.displayName,
                    "zone": Int(item.zone.rawValue),
                    "kind": item.kind,
                    "brightness": brightness,
                    "rgb": rgbArray(of: vm.zoneDisplayColor(item.zone)),
                    // 集成按 device 把实体分到不同设备卡片：这 13 区属于机身
                    "device": "chassis"
                ]
                switch item.kind {
                case "switch":
                    entry["on"] = vm.powerButton.lightFollowsZone
                    entry["brightness"] = Int(vm.powerButton.lightBrightness.rounded())
                case "brightness":
                    entry["on"] = allOn && brightness > 0
                default:
                    entry["on"] = allOn && zoneLit(item.zone)
                    // 这一区有自己的动作就用它的效果，没有才回退到全局效果。
                    // HA 里每个区都有独立的效果下拉，报错效果会让下拉跳回全局值。
                    entry["effect"] = (vm.zoneActions[item.zone]?.effect ?? vm.currentEffect).rawValue
                    entry["effects"] = effects
                    // 节奏：AlienFX 是毫秒值（100–20000），HA 那边只给慢/中/快三档
                    entry["tempo"] = Int(vm.tempo.rounded())
                    entry["tempo_ms"] = Int(vm.tempo.rounded())
                    entry["tempo_title"] = tempoTitle(vm.tempo)
                    entry["tempos"] = tempoTitles
                }
                return entry
            }

            lights.append([
                "id": "keyboard",
                "name": "键盘灯",
                "kind": "group",
                "on": keyboardOn,
                "brightness": brightness,
                "rgb": [r, g, b],
                "effect": effect,
                "effects": effects,
                "tempo": Int(vm.tempo.rounded()),
                "tempo_ms": Int(vm.tempo.rounded()),
                "tempo_title": tempoTitle(vm.tempo),
                "tempos": tempoTitles,
                "device": "chassis"
            ])
            lights.append([
                "id": "chassis",
                "name": "整机灯",
                "kind": "group",
                "on": allOn,
                "brightness": brightness,
                "rgb": [r, g, b],
                "effect": effect,
                "effects": effects,
                "tempo": Int(vm.tempo.rounded()),
                "tempo_ms": Int(vm.tempo.rounded()),
                "tempo_title": tempoTitle(vm.tempo),
                "tempos": tempoTitles,
                "device": "chassis"
            ])
        }

        // AW558 只在真的插着时出现。集成按 id 建实体，拔掉就自动禁用，
        // 所以这里不需要预留一个 always-present 的占位灯。
        let sync = AW558Sync.shared
        if sync.present {
            let settings = sync.settings
            let (mr, mg, mb) = hexRGB(settings.color1)
            lights.append([
                "id": "periph_aw558",
                // HA 里实体名 = 设备名 + 本字段。设备卡已经叫「AW558」，
                // 这里再带一遍设备名就成了「AW558 AW558 灯」，所以只报「灯」
                "name": "灯",
                "kind": "group",
                "on": settings.brightness > 0,
                "brightness": settings.brightness,
                "rgb": [mr, mg, mb],
                "effect": AW558Profile.Effect(rawValue: settings.effectRaw)?.title ?? "",
                "effects": AW558Profile.Effect.allCases.map { $0.title },
                // 1=慢 2=中 3=快，和写入端 tempo:1…3 同一套序号，也同机身 tempos 的顺序。
                // 以前报的是协议 0 起下标，写一个数、读回少一档，脚本会以为没生效。
                "tempo": min(3, max(1, settings.tempo + 1)),
                // 外设协议只有三档，但报真实毫秒值：HA 的 number 实体写 3000 之后
                // 回读也应是 3000（而不是被抹成 2500），否则看起来像没生效
                "tempo_ms": settings.tempoMsResolved,
                "tempo_title": AW558Profile.tempoTitles[min(2, max(0, settings.tempo))],
                "tempos": AW558Profile.tempoTitles,
                // 灯的 device 键必须跟 peripherals 里那条一致，否则 HA 里多一张同名设备卡
                "device": peripheralKey(aw558VidPid() ?? "04CA:00A5")
            ])
        }

        let snapshot = SMCReader.shared.snapshot()
        var climate: [String: Any] = [:]
        // 读不到就不放这个键：集合里没有键，集成就不建实体，
        // 避免 Intel 机型上挂一堆永远显示未知的 GPU / 内存温度。
        if let value = snapshot.cpuTemp { climate["cpu"] = round1(value) }
        if let value = snapshot.gpuTemp { climate["gpu"] = round1(value) }
        if let value = snapshot.enclosureTemp { climate["enclosure"] = round1(value) }
        if let value = snapshot.memoryTemp { climate["memory"] = round1(value) }

        // 每格温度的实际来源键（SMC 的 TC0C、显卡驱动的 NVAccel·Temperature…）。
        // HA 里点开实体就能看到来源，不用再猜这个数是 SMC 读的还是驱动给的。
        var climateSource: [String: String] = [:]
        if snapshot.cpuTemp != nil, let key = snapshot.cpuTempKey { climateSource["cpu"] = key }
        if snapshot.gpuTemp != nil, let key = snapshot.gpuTempKey { climateSource["gpu"] = key }

        // 缺失的那几格直接写清原因：集成按「有键才建实体」，没有 GPU 实体时
        // 用户不知道是机型不支持还是集成坏了，把原因带上就能自己判断。
        var climateMissing: [String: String] = [:]
        if snapshot.gpuTemp == nil {
            climateMissing["gpu"] = snapshot.machineClass == "Intel"
                ? "SMC 里没有 TG* 系列键，IOAccelerator 也没暴露温度（核显机型常见）"
                : "SMC 里没有 GPU 温度键"
        }
        if snapshot.memoryTemp == nil {
            climateMissing["memory"] = "SMC 未暴露内存邻近温度键（多数 iMac 都这样）"
        }

        let fans: [[String: Any]] = snapshot.fans.map { fan in
            [
                "index": fan.index,
                "rpm": fan.rpm ?? 0,
                "max_rpm": fan.maxRPM ?? 0
            ]
        }

        // 一台外设会暴露多个 HID 接口（本体页 / 厂商私有页 / LED 页），
        // 按 VID:PID 合并成一台，否则 HA 里冒出七八个同名设备互相打架。
        var peripheralMap: [String: PeripheralDevice] = [:]
        for device in PeripheralMonitor.shared.devices where !device.isBuiltIn {
            if peripheralMap[device.vidPid] == nil { peripheralMap[device.vidPid] = device }
        }
        let peripherals: [[String: Any]] = peripheralMap.values
            .sorted { $0.vidPid < $1.vidPid }
            .map { device in
                var entry: [String: Any] = [
                    "id": device.vidPid,
                    "name": device.product,
                    // label 是给 HA 设备卡片用的短名（AW558 而不是整串产品名）
                    "label": shortProductName(device.product),
                    "connected": true,
                    "category": device.category,
                    "vid_pid": device.vidPid,
                    "device": peripheralKey(device.vidPid)
                ]
                // AW558 的 DPI 档位与回报率就摆在控制台里，顺手报给 HA，
                // 免得为了看一眼当前回报率还得翻开 App。别的外设没有这套设置，就不报。
                if device.product.uppercased().contains("AW558") {
                    let s = AW558Sync.shared.settings
                    entry["dpi_stages"] = zip(s.dpiValues, s.dpiEnabled)
                        .filter { $0.1 }
                        .map { $0.0 }
                    // reportRateIndex 0…7 对应 1…8 ms
                    entry["report_rate_ms"] = 1 + s.reportRateIndex
                }
                return entry
            }

        return [
            "name": deviceName,
            "model": modelName,
            "serial": serial,
            "app": "AlienMAC",
            "app_version": AppInfo.shortVersion,
            "api_version": version,
            "lights": lights,
            "climate": climate,
            "climate_source": climateSource,
            "climate_missing": climateMissing,
            "fans": fans,
            "peripherals": peripherals,
            // 宿主电脑与机身灯控分开报：集成按这两个字段决定挂几张设备卡
            "host": hostInfo,
            "lighting": lightingInfo,
            // 集成/脚本按能力建实体，别再靠版本号猜这一版认不认 hex、认不认 tempo_ms
            "capabilities": capabilities
        ]
    }

    /// 写灯接口的能力清单。只有真实现了才写 true，避免下游照着一张过期表瞎填参数。
    static var capabilities: [String: Any] {
        [
            "color_hex": true,          // rgb 可写 "#RRGGBB"
            "color_rgb_array": true,    // rgb 可写 [r,g,b]
            "tempo_ms": true,           // 单区/分组/外设都可写 tempo_ms 毫秒
            "tempo_index": true,        // tempo 可写 1…3 档位序号
            "tempo_titles": tempoTitles,
            "unknown_effect_error": true,  // 灯效名不认识回 400
            "brightness_max": 100
        ]
    }

    // MARK: - 设备归属

    /// 本机 hostname（gethostname，只取系统名，不做 DNS/反向解析，避免 NSHost 阻塞主线程）。
    private static var rawHostName: String {
        var buf = [CChar](repeating: 0, count: 256)
        guard gethostname(&buf, 256) == 0 else { return "Mac" }
        return String(cString: buf)
    }

    /// 宿主电脑信息。集成拿它建「宿主」那张设备卡，别再跟 Alienware 机身混成一台。
    private static var hostInfo: [String: Any] {
        let raw = rawHostName   // iMac.local
        let name = raw.hasSuffix(".local") ? String(raw.dropLast(6)) : raw
        return [
            "name": name,
            "model": hardwareModel(),
            "vendor": "Apple",
            "os": ProcessInfo.processInfo.operatingSystemVersionString
        ]
    }

    /// hw.model，例如 iMac20,1。机型是宿主设备的身份，不是 Alienware 机身的。
    private static func hardwareModel() -> String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "Mac" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buf, &size, nil, 0) == 0 else { return "Mac" }
        return String(cString: buf)
    }

    /// 节奏三档的中文名，和 App 里「慢 / 中 / 快」按钮一致
    private static let tempoTitles = ["慢", "中", "快"]

    /// HA 只给三档，机身灯区的毫秒值按这两个阈值折成档位
    private static func tempoTitle(_ ms: Double) -> String {
        if ms >= 3500 { return "慢" }
        if ms <= 1500 { return "快" }
        return "中"
    }

    /// 慢 / 中 / 快 → 毫秒。取 App 里已有的动画时长口径：
    /// 呼吸 4000、波动/光谱 2500、脉冲 1200。
    private static func tempoMs(from value: Any?) -> Double? {
        if let text = value as? String {
            switch text {
            case "慢": return 4000
            case "快": return 1200
            case "中": return 2500
            default: return nil
            }
        }
        if let number = value as? NSNumber {
            let ms = number.doubleValue
            // 1…3 当档位序号（顺序与 state 里的 tempos 一致：1=慢 2=中 3=快），
            // 省得脚本为了传一档还得写中文；旧脚本传 2 被静默丢弃，改成能落。
            if ms == ms.rounded(), ms >= 1, ms <= 3 {
                switch Int(ms) {
                case 1: return 4000
                case 2: return 2500
                default: return 1200
                }
            }
            if ms >= 100 { return min(20000, ms) }
        }
        return nil
    }

    /// 颜色入参统一解析：脚本/curl 习惯写 "#RRGGBB"，App 和 HA 写 [r,g,b]，两种都收。
    /// 非法 hex 返回 nil（当没写这个字段），而不是悄悄按黑色下发。
    private static func color(from value: Any?) -> Color? {
        if let rgb = value as? [NSNumber], rgb.count == 3 {
            return Color(
                red: min(1, max(0, rgb[0].doubleValue / 255)),
                green: min(1, max(0, rgb[1].doubleValue / 255)),
                blue: min(1, max(0, rgb[2].doubleValue / 255))
            )
        }
        if let text = value as? String {
            let clean = text.replacingOccurrences(of: "#", with: "")
            guard clean.count == 6, let raw = UInt32(clean, radix: 16) else { return nil }
            // 三个分量必须先转 Double 再做除法：Int/Int 是整除，会把 0x33 这类中间值算成 0
            let r = Double((raw >> 16) & 0xFF) / 255
            let g = Double((raw >> 8) & 0xFF) / 255
            let b = Double(raw & 0xFF) / 255
            return Color(red: r, green: g, blue: b)
        }
        return nil
    }

    /// 外设设备键。集成拿它把同一条外设的灯和连接状态归到同一张设备卡。
    private static func peripheralKey(_ vidPid: String) -> String {
        "periph:" + vidPid.lowercased().replacingOccurrences(of: ":", with: "_")
    }

    /// 产品名短写：「Alienware Advanced Gaming Mouse AW558」→「AW558」。
    private static func shortProductName(_ product: String) -> String {
        let noise: Set<String> = [
            "alienware", "advanced", "gaming", "mouse", "keyboard", "headset",
            "dell", "wired", "wireless", "usb", "mouse,"
        ]
        let kept = product.split(separator: " ")
            .map(String.init)
            .filter { !noise.contains($0.lowercased()) }
        let short = kept.joined(separator: " ")
        return short.isEmpty ? product : short
    }

    /// 当前插着的 AW558 的 VID:PID（大写冒号形式）。没插就返回 nil。
    private static func aw558VidPid() -> String? {
        PeripheralMonitor.shared.devices
            .first { $0.product.uppercased().contains("AW558") }?.vidPid
    }

    // MARK: - 灯光命令

    /// 返回 (HTTP 状态码, JSON 文本)。集成只关心 2xx / 4xx / 5xx 三类。
    static func applyLight(id: String, body: [String: Any]) -> (Int, String) {
        if id.hasPrefix("periph_") {
            return applyPeripheralLight(body)
        }
        if let zone = zoneLights.first(where: { $0.id == id }) {
            return applyZoneLight(zone.zone, kind: zone.kind, body: body)
        }
        guard id == "keyboard" || id == "chassis" else {
            return (404, "{\"ok\":false,\"error\":\"unknown-light\"}")
        }
        return applyChassisLight(id: id, body: body)
    }

    /// 单个灯区的命令。颜色、效果只对这一区生效；
    /// 亮度是硬件全局寄存器（AlienFX 没有分区亮度），所以谁调都是全体一起动。
    private static func applyZoneLight(
        _ zone: LightZone, kind: String, body: [String: Any]
    ) -> (Int, String) {
        let vm = LightingViewModel.shared
        let desiredBrightness = (body["brightness"] as? NSNumber).map {
            min(100, max(0, $0.doubleValue))
        }
        let desiredOn = (body["on"] as? NSNumber)?.boolValue

        switch kind {
        case "switch":
            // 电源键：唯一可写的是 App 里的「灯效跟随灯区」开关，不下发硬件
            if let on = desiredOn { vm.powerButton.lightFollowsZone = on }
            return (200, "{\"ok\":true}")

        case "brightness":
            // 宏键：不枚举可寻址灯，只跟全局亮度；关灯即亮度归零
            if let value = desiredBrightness {
                vm.brightness = value
                vm.onBrightnessChanged()
            } else if let on = desiredOn {
                vm.brightness = on ? (vm.brightness == 0 ? 100 : vm.brightness) : 0
                vm.onBrightnessChanged()
            }
            return (200, "{\"ok\":true}")

        default:
            let desiredColor = color(from: body["rgb"])
            var desiredEffect: LightEffect?
            if let name = body["effect"] as? String {
                guard let hit = LightEffect(rawValue: name) else {
                    // 静默忽略会让脚本以为写成功了，灯却不动；直接说不认识这个效果
                    return (400, "{\"ok\":false,\"error\":\"unknown-effect\"}")
                }
                desiredEffect = hit
            }
            // 单区以前只认 tempo，HA 的 number.*_节奏毫秒 写 tempo_ms 会被丢掉
            let desiredTempo = tempoMs(from: body["tempo_ms"] ?? body["tempo"])
            if let value = desiredBrightness {
                vm.brightness = value
                // 同条请求还带颜色/效果/节奏时，亮度不触发整场景延迟重刷，
                // 否则 0.12s 后的重刷会把刚写入的分区色覆盖回全局快照色；纯调亮度仍要重刷。
                let hasColorSide = desiredColor != nil || desiredEffect != nil || desiredTempo != nil
                vm.onBrightnessChanged(reapplyScene: !hasColorSide)
            }
            vm.applyZoneFromRemote(zone, color: desiredColor, effect: desiredEffect,
                                   on: desiredOn, tempo: desiredTempo)
            return (200, "{\"ok\":true}")
        }
    }

    private static func applyChassisLight(id: String, body: [String: Any]) -> (Int, String) {
        let vm = LightingViewModel.shared

        let desiredOn = (body["on"] as? NSNumber)?.boolValue
        let desiredBrightness = (body["brightness"] as? NSNumber).map {
            min(100, max(0, $0.doubleValue))
        }
        let desiredColor = color(from: body["rgb"])
        var desiredEffect: LightEffect?
        if let name = body["effect"] as? String {
            guard let hit = LightEffect(rawValue: name) else {
                return (400, "{\"ok\":false,\"error\":\"unknown-effect\"}")
            }
            desiredEffect = hit
        }
        // HA 的 number.*_节奏毫秒 写的是连续毫秒，优先认它；老接口的
        // tempo（字符串档位或数字毫秒）继续兼容
        let desiredTempo = tempoMs(from: body["tempo_ms"] ?? body["tempo"])

        if let color = desiredColor { vm.currentColor = color }
        if let effect = desiredEffect { vm.currentEffect = effect }
        if let tempo = desiredTempo { vm.tempo = tempo }
        if let brightness = desiredBrightness {
            vm.brightness = brightness
            // 同条请求若还带颜色/效果/节奏，不能再触发整场景延迟重刷，否则会覆盖刚写的机身色；
            // 纯调亮度时仍按新亮度把整场景重刷一遍，保证颜色灯跟着变亮变暗。
            let hasColorSide = desiredColor != nil || desiredEffect != nil || desiredTempo != nil
            vm.onBrightnessChanged(reapplyScene: !hasColorSide)
        }

        if let on = desiredOn {
            if id == "keyboard" {
                if on { vm.applyCurrentToKeyboard() } else { vm.setKeyboardLights(on: false) }
            } else {
                if on { vm.applyToAll() } else { vm.perform(.allOff) }
            }
        } else if desiredColor != nil || desiredEffect != nil || desiredTempo != nil {
            // 只调色/只调节奏不开关：按当前状态推下去，别把灯顺手点开
            if id == "keyboard" { vm.applyCurrentToKeyboard() } else { vm.applyToAll() }
        }
        return (200, "{\"ok\":true}")
    }

    private static func applyPeripheralLight(_ body: [String: Any]) -> (Int, String) {
        let sync = AW558Sync.shared
        guard sync.present else {
            // 鼠标拔了就是 409：集成那边会显示成「设备不在」，而不是当成命令写失败的 bug
            return (409, "{\"ok\":false,\"error\":\"peripheral-offline\"}")
        }
        var settings = sync.settings
        if let on = (body["on"] as? NSNumber)?.boolValue {
            // AW558 没有独立关灯指令，亮度归零就是灭；再开时回到 100，避免开着却是黑的
            if !on {
                settings.brightness = 0
            } else if settings.brightness == 0 {
                settings.brightness = 100
            }
        }
        if let brightness = (body["brightness"] as? NSNumber)?.intValue {
            settings.brightness = min(100, max(0, brightness))
        }
        if let picked = color(from: body["rgb"]) {
            let (r, g, b) = rgbComponents(of: picked)
            settings.color1 = String(format: "%02X%02X%02X", r, g, b)
        }
        if let name = body["effect"] as? String {
            guard let hit = AW558Profile.Effect.allCases.first(where: { $0.title == name }) else {
                // 外设灯效名不认识时同样报错，别让调用方以为写成功了
                return (400, "{\"ok\":false,\"error\":\"unknown-effect\"}")
            }
            settings.effectRaw = hit.rawValue
        }
        // 节奏：官方 BacklitTempo 三档（协议里 0=快 2=慢）。
        // 三条写灯路径统一走 tempoMs(from:)：毫秒原样落盘、字符串档位和 1…3 序号折成毫秒，
        // 下发时按 4000/2500/1200 就近取档。以前外设这里把数字当 0 起的下标，
        // tempo:2 在灯区是「中」、在外设却是「快」，同一个值两种效果。
        if let ms = tempoMs(from: body["tempo_ms"] ?? body["tempo"]) {
            settings.tempoMs = min(20000, max(100, Int(ms.rounded())))
        }
        sync.update(from: settings, vid: sync.vid, pid: sync.pid, name: sync.deviceName)
        sync.applyToHardware()
        return (200, "{\"ok\":true}")
    }

    // MARK: - 工具

    static func encode(_ object: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func round1(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }

    /// 灯区是否真的亮着：颜色分量和接近 0 就算灭，和手机的灯区提示同一个判定
    private static func zoneLit(_ zone: LightZone) -> Bool {
        let vm = LightingViewModel.shared
        guard let color = vm.zoneColors[zone],
              let ns = NSColor(color).usingColorSpace(.sRGB) else { return false }
        return ns.redComponent + ns.greenComponent + ns.blueComponent > 0.08
    }

    private static func rgbComponents(of color: Color) -> (Int, Int, Int) {
        guard let ns = NSColor(color).usingColorSpace(.sRGB) else { return (0, 0, 0) }
        return (
            Int((ns.redComponent * 255).rounded()),
            Int((ns.greenComponent * 255).rounded()),
            Int((ns.blueComponent * 255).rounded())
        )
    }

    /// JSON 只要 [r,g,b]，别把 NSColor 的 alpha 带出去
    private static func rgbArray(of color: Color) -> [Int] {
        let (r, g, b) = rgbComponents(of: color)
        return [r, g, b]
    }

    private static func hexRGB(_ hex: String) -> (Int, Int, Int) {
        let clean = hex.replacingOccurrences(of: "#", with: "")
        guard clean.count == 6, let value = UInt32(clean, radix: 16) else { return (0, 0, 0) }
        return (Int((value >> 16) & 0xFF), Int((value >> 8) & 0xFF), Int(value & 0xFF))
    }
}
