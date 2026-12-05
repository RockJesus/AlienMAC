//
//  HomeAssistantBridge.swift
//  AlienMAC
//
//  接入 Home Assistant（MQTT Discovery）：把键盘灯与整机灯作为两盏带 RGB 与灯效的灯发布到 HA，
//  并把检测到的 Alienware / Dell 外设作为只读实体（连接状态、类别、灯区数、接口页）一并发布；
//  同时订阅 HA 下发的开关 / 亮度 / 颜色 / 灯效命令。配合 HA 的 Mosquitto broker 加载项使用。
//

import Foundation
import Combine
import SwiftUI
import AppKit

final class HomeAssistantBridge: ObservableObject {
    static let shared = HomeAssistantBridge()

    // MARK: - 配置（持久化）

    /// 初始化期间不要触发 didSet 里的落盘/连接，否则会先按空值覆盖已有配置
    private var isLoading = true

    @Published var enabled: Bool = false {
        didSet { guard !isLoading else { return }; persist(); enabled ? start() : stop() }
    }
    @Published var host: String = "" { didSet { guard !isLoading else { return }; persist(); scheduleReconnectAfterEdit() } }
    @Published var port: String = "1883" { didSet { guard !isLoading else { return }; persist(); scheduleReconnectAfterEdit() } }
    @Published var username: String = "" { didSet { guard !isLoading else { return }; persist(); scheduleReconnectAfterEdit() } }
    @Published var password: String = "" { didSet { guard !isLoading else { return }; persist(); scheduleReconnectAfterEdit() } }
    @Published var topicPrefix: String = "alienmac" { didSet { guard !isLoading else { return }; persist(); scheduleReconnectAfterEdit() } }
    /// 每 10 分钟自动断线自检（静默，只把失败写到状态行）
    @Published var periodicSelfCheck: Bool = false {
        didSet {
            guard !isLoading else { return }
            UserDefaults.standard.set(periodicSelfCheck, forKey: "AlienMAC.haSelfCheck")
            schedulePeriodicSelfCheck()
        }
    }

    // MARK: - 状态

    @Published private(set) var status: String = "未启用"
    @Published private(set) var lastCommandText: String = ""
    @Published private(set) var connected: Bool = false
    /// 已经停止自动重连（连续失败或 broker 拒绝登录），需要用户改配置/点重连
    @Published private(set) var gaveUp: Bool = false
    /// 已发布到 HA 的实体总数（2 盏灯 + 每台外设若干只读实体），界面直接显示，省得去 HA 里数
    @Published private(set) var entityCount: Int = 0
    /// 断线自检（主动 offline 再重连）的结果文案
    @Published private(set) var selfCheckText: String = ""

    // MARK: - 内部

    private let client = MQTTClient()
    private var stateTimer: Timer?
    private var lastSignature = ""
    /// 外设清单签名：VID:PID + 型号，变了才重发 discovery
    private var lastPeripheralSignature = ""
    /// 温度/风扇签名与上次采样时间（5 秒一采，别跟着 1.5 秒心跳读全表 SMC）
    private var lastClimateSignature = ""
    private var lastClimateAt = Date.distantPast
    private var selfCheckTimer: Timer?
    private var publishedPeripheralVidPids: Set<String> = []
    /// 改主机/账号/前缀后别让用户手动点「重连」：输入停顿 1 秒自动重连一次
    private var editReconnectWork: DispatchWorkItem?
    private var lastFailReason = ""

    private init() {
        let defaults = UserDefaults.standard
        enabled = defaults.bool(forKey: "AlienMAC.haEnabled")
        host = defaults.string(forKey: "AlienMAC.haHost") ?? ""
        port = defaults.string(forKey: "AlienMAC.haPort") ?? "1883"
        username = defaults.string(forKey: "AlienMAC.haUser") ?? ""
        // 密码优先读本地密钥文件；旧版明文/钥匙串里的值迁移一次后清掉
        if let stored = SecretStore.get(account: "mqtt.password"), !stored.isEmpty {
            password = stored
        } else if let legacy = defaults.string(forKey: "AlienMAC.haPass"), !legacy.isEmpty {
            password = legacy
            if SecretStore.set(legacy, account: "mqtt.password") {
                defaults.removeObject(forKey: "AlienMAC.haPass")
            }
        } else if let legacy = KeychainStore.get(account: "mqtt.password"), !legacy.isEmpty {
            password = legacy
            if SecretStore.set(legacy, account: "mqtt.password") {
                KeychainStore.delete(account: "mqtt.password")
            }
        } else {
            password = ""
        }
        topicPrefix = defaults.string(forKey: "AlienMAC.haPrefix") ?? "alienmac"
        periodicSelfCheck = defaults.bool(forKey: "AlienMAC.haSelfCheck")
        isLoading = false
    }

    private func persist() {
        let defaults = UserDefaults.standard
        defaults.set(enabled, forKey: "AlienMAC.haEnabled")
        defaults.set(host, forKey: "AlienMAC.haHost")
        defaults.set(port, forKey: "AlienMAC.haPort")
        defaults.set(username, forKey: "AlienMAC.haUser")
        if !SecretStore.set(password, account: "mqtt.password") {
            // 文件不可写时才退回 UserDefaults，避免密码直接丢失
            defaults.set(password, forKey: "AlienMAC.haPass")
        } else {
            defaults.removeObject(forKey: "AlienMAC.haPass")
        }
        defaults.set(topicPrefix, forKey: "AlienMAC.haPrefix")
    }

    // MARK: - 话题

    private var prefix: String {
        let raw = topicPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "alienmac" : raw
    }
    private var availabilityTopic: String { "\(prefix)/availability" }
    private var keyboardStateTopic: String { "\(prefix)/keyboard/state" }
    private var keyboardCommandTopic: String { "\(prefix)/keyboard/set" }
    private var chassisStateTopic: String { "\(prefix)/chassis/state" }
    private var chassisCommandTopic: String { "\(prefix)/chassis/set" }
    private var keyboardConfigTopic: String { "homeassistant/light/\(prefix)_keyboard/config" }
    private var chassisConfigTopic: String { "homeassistant/light/\(prefix)_chassis/config" }

    /// App 启动时调用：已启用就直接连
    private static var didBootstrap = false

    func bootstrap() {
        guard !Self.didBootstrap else { return }
        Self.didBootstrap = true
        if enabled { start() }
        // 取证/演示用：headless 跑起来后自动做一次断线自检（界面按钮用 AX 点不到时靠这个验证）
        if ProcessInfo.processInfo.environment["ALIENMAC_HA_SELFCHECK"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.runSelfCheck() }
        }
        // 取证用：伪装一条 HA 下发的鼠标灯命令，验证「收命令 → 改共享设置 → 下发真机 → 回状态」整条链
        if ProcessInfo.processInfo.environment["ALIENMAC_HA_AW558_TEST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                self?.applyAW558LightCommand(#"{"state":"ON","brightness":60,"color":{"r":0,"g":240,"b":255},"effect":"呼吸 Breathing"}"#)
            }
        }
    }

    /// 设置页「重连」按钮
    func reconnect() {
        guard enabled else { return }
        gaveUp = false
        lastFailReason = ""
        client.disconnect()
        start()
    }

    /// 配置在界面上被改了就自动重连（防抖 1 秒），不然改了主机还得记得手点「重连」
    private func scheduleReconnectAfterEdit() {
        guard enabled else { return }
        editReconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reconnect() }
        editReconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    // MARK: - 启停

    private func start() {
        guard enabled else { return }
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else {
            status = "请填写 Home Assistant 的 MQTT 主机地址"
            return
        }
        let p = UInt16(port.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1883
        status = "正在连接 \(h):\(p)…"

        client.onConnected = { [weak self] in self?.handleConnected() }
        client.onDisconnected = { [weak self] in self?.handleDisconnected() }
        gaveUp = false
        lastFailReason = ""
        client.onFailure = { [weak self] reason in
            guard let self else { return }
            self.connected = false
            self.lastFailReason = reason
            if self.gaveUp {
                // 已经停掉快速重试了：慢速探测失败时保留「已暂停」的说明，只更新原因
                self.status = "\(reason) · 快速重试已停，改好配置会自动重连；之后每 5 分钟再探一次，也可点「重连」"
            } else if self.client.waitingRetry {
                // 已经排着下一次重连：别把「第 N 次重试，X 秒后」的倒计时盖掉
            } else {
                self.status = "连不上 \(h):\(p) · \(reason)"
            }
        }
        client.onRetry = { [weak self] attempt, delay in
            guard let self else { return }
            self.connected = false
            let reason = self.lastFailReason.isEmpty ? "" : "（\(self.lastFailReason)）"
            self.status = "连不上 \(h):\(p)\(reason) · 第 \(attempt) 次重试，\(Int(delay)) 秒后"
        }
        client.onSlowRetry = { [weak self] delay in
            guard let self else { return }
            self.connected = false
            let reason = self.lastFailReason.isEmpty ? "" : "（\(self.lastFailReason)）"
            self.status = "已暂停快速重连\(reason) · 每 \(Int(delay / 60)) 分钟再探一次，也可点「重连」"
        }
        client.onGaveUp = { [weak self] reason in
            guard let self else { return }
            self.connected = false
            self.gaveUp = true
            self.status = "\(reason) · 快速重试已停，改好配置会自动重连；之后每 5 分钟再探一次，也可点「重连」"
        }
        client.onMessage = { [weak self] topic, payload in
            self?.handleMessage(topic: topic, payload: payload)
        }

        let cfg = MQTTClient.Config(
            host: h,
            port: p,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password,
            clientID: "alienmac-\(UUID().uuidString.prefix(8))",
            willTopic: availabilityTopic,
            willPayload: "offline"
        )
        client.connect(cfg)
    }

    private func stop() {
        editReconnectWork?.cancel(); editReconnectWork = nil
        gotGaveUpReset()
        stateTimer?.invalidate(); stateTimer = nil
        selfCheckTimer?.invalidate(); selfCheckTimer = nil
        lastSignature = ""
        lastClimateSignature = ""
        connected = false
        if client.isConnected {
            client.publish(topic: availabilityTopic, payload: "offline", retain: true)
        }
        client.disconnect()
        status = "未启用"
    }

    private func gotGaveUpReset() { gaveUp = false; lastFailReason = "" }

    private func handleConnected() {
        connected = true
        gaveUp = false
        lastFailReason = ""
        NSLog("HA_MQTT_CONNECTED")
        client.publish(topic: availabilityTopic, payload: "online", retain: true)
        publishDiscovery()
        publishPeripherals(force: true)
        updateStatusText()
        client.subscribe(keyboardCommandTopic)
        client.subscribe(chassisCommandTopic)
        startStateTimer()
        schedulePeriodicSelfCheck()
    }

    /// 状态文案统一在这里拼，实体数一变（插拔外设）就跟着更新
    private func updateStatusText() {
        let peripheralCount = currentPeripherals().count
        let fans = SMCReader.shared.snapshot().fans.count
        var parts = ["2 盏灯"]
        if peripheralCount > 0 { parts.append("\(peripheralCount) 台外设") }
        if AW558Sync.shared.present { parts.append("1 盏鼠标灯") }
        parts.append("\(4 + fans) 项温控")
        status = "已连接 · 已发布 \(entityCount) 个实体（\(parts.joined(separator: " + "))）"
    }

    /// 断线自检：主动把 availability 置 offline 再断开，2 秒后自动重连。
    /// 用来确认 LWT / 可用性链路真的通（HA 里实体应灰掉再亮起），而不是只看界面写「已连接」。
    /// quiet = true 是定时自检用的：成功不打扰界面，只把失败写出来。
    func runSelfCheck(quiet: Bool = false) {
        guard enabled, client.isConnected else {
            if quiet {
                status = "定时自检：当前未连接"
            } else {
                selfCheckText = "先等连接成功再自检"
            }
            return
        }
        if !quiet { selfCheckText = "已发 offline 并断开，2 秒后重连…" }
        client.publish(topic: availabilityTopic, payload: "offline", retain: true)
        client.disconnect()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self else { return }
            self.reconnect()
            guard !quiet else { return }
            self.selfCheckText = "已重连：HA 里这几个实体应先是灰的、随后恢复"
        }
    }

    /// 定时自检：打开开关后每 10 分钟静默跑一次完整自检
    private func schedulePeriodicSelfCheck() {
        selfCheckTimer?.invalidate()
        selfCheckTimer = nil
        guard enabled && periodicSelfCheck else { return }
        let timer = Timer(timeInterval: 600, repeats: true) { [weak self] _ in
            self?.runSelfCheck(quiet: true)
        }
        RunLoop.main.add(timer, forMode: .common)
        selfCheckTimer = timer
    }

    private func handleDisconnected() {
        connected = false
        NSLog("HA_MQTT_DISCONNECTED")
        status = "连接断开，正在自动重连…"
        stateTimer?.invalidate(); stateTimer = nil
    }

    // MARK: - Discovery

    private func publishDiscovery() {
        // identifiers 必须跟 topic 前缀一起变：以前写死 "alienmac"，两台机器接同一个 broker
        // 会被 HA 合并成同一台设备，实体互相覆盖。
        let device: [String: Any] = [
            "identifiers": ["\(prefix)"],
            "name": prefix == "alienmac" ? "AlienMAC" : "AlienMAC（\(prefix)）",
            "manufacturer": "RockJesus",
            "model": "Alienware 17 R4"
        ]

        let keyboard: [String: Any] = [
            "name": "键盘灯",
            "unique_id": "\(prefix)_keyboard",
            "schema": "json",
            "command_topic": keyboardCommandTopic,
            "state_topic": keyboardStateTopic,
            "availability_topic": availabilityTopic,
            "payload_available": "online",
            "payload_not_available": "offline",
            "supported_color_modes": ["rgb"],
            "brightness": true,
            "effect": true,
            "effect_list": LightEffect.allCases.map { $0.rawValue },
            "device": device
        ]

        let chassis: [String: Any] = [
            "name": "整机灯",
            "unique_id": "\(prefix)_chassis",
            "schema": "json",
            "command_topic": chassisCommandTopic,
            "state_topic": chassisStateTopic,
            "availability_topic": availabilityTopic,
            "payload_available": "online",
            "payload_not_available": "offline",
            "supported_color_modes": ["rgb"],
            "brightness": true,
            "effect": true,
            "effect_list": LightEffect.allCases.map { $0.rawValue },
            "device": device
        ]

        if let payload = encode(keyboard) {
            client.publish(topic: keyboardConfigTopic, payload: payload, retain: true)
        }
        if let payload = encode(chassis) {
            client.publish(topic: chassisConfigTopic, payload: payload, retain: true)
        }
        publishClimateDiscovery()
    }

    // MARK: - 温度与风扇

    /// 温度 4 只固定发（本机没有的那路 state 留空，HA 显示未知），风扇按实际台数发。
    /// 用同一个设备 identifier，HA 里就挂在 AlienMAC 这台设备下，不用再建一堆孤立实体。
    private func publishClimateDiscovery() {
        let device: [String: Any] = [
            "identifiers": ["\(prefix)"],
            "name": prefix == "alienmac" ? "AlienMAC" : "AlienMAC（\(prefix)）",
            "manufacturer": "RockJesus",
            "model": "Alienware 17 R4"
        ]
        let temps: [(String, String)] = [
            ("cpu_temp", "CPU 温度"),
            ("gpu_temp", "GPU 温度"),
            ("enclosure_temp", "机身温度"),
            ("memory_temp", "内存温度")
        ]
        for (slug, name) in temps {
            let cfg: [String: Any] = [
                "name": name,
                "unique_id": "\(prefix)_\(slug)",
                "state_topic": "\(prefix)/sensor/\(slug)",
                "unit_of_measurement": "°C",
                "device_class": "temperature",
                "state_class": "measurement",
                "availability_topic": availabilityTopic,
                "payload_available": "online",
                "payload_not_available": "offline",
                "device": device
            ]
            if let text = encode(cfg) {
                client.publish(topic: "homeassistant/sensor/\(prefix)_\(slug)/config", payload: text, retain: true)
            }
        }
        // 风扇台数随机型变（iMac 2 台、笔记本 1 台、Air 0 台），按当前快照的真实台数发
        let fanCount = SMCReader.shared.snapshot().fans.count
        for index in stride(from: 1, through: fanCount, by: 1) {
            let cfg: [String: Any] = [
                "name": "风扇 \(index) 转速",
                "unique_id": "\(prefix)_fan\(index)_rpm",
                "state_topic": "\(prefix)/sensor/fan\(index)_rpm",
                "unit_of_measurement": "rpm",
                "state_class": "measurement",
                "icon": "mdi:fan",
                "availability_topic": availabilityTopic,
                "payload_available": "online",
                "payload_not_available": "offline",
                "device": device
            ]
            if let text = encode(cfg) {
                client.publish(topic: "homeassistant/sensor/\(prefix)_fan\(index)_rpm/config", payload: text, retain: true)
            }
        }
    }

    /// 温度/风扇 5 秒一采：SMC 读全表不便宜，1.5 秒心跳里每轮都读会把 CPU 拉起来
    private func publishClimateState(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastClimateAt) >= 5 else { return }
        lastClimateAt = now

        let snap = SMCReader.shared.snapshot()
        func text(_ value: Double?) -> String {
            guard let value, value > 0 else { return "" }
            return String(format: "%.1f", value)
        }
        var parts: [String] = []
        let temps: [(String, Double?)] = [
            ("cpu_temp", snap.cpuTemp),
            ("gpu_temp", snap.gpuTemp),
            ("enclosure_temp", snap.enclosureTemp),
            ("memory_temp", snap.memoryTemp)
        ]
        for (slug, value) in temps {
            let payload = text(value)
            parts.append("\(slug)=\(payload)")
            client.publish(topic: "\(prefix)/sensor/\(slug)", payload: payload, retain: true)
        }
        for fan in snap.fans {
            let rpm = fan.rpm.map(String.init) ?? ""
            parts.append("fan\(fan.index)=\(rpm)")
            client.publish(topic: "\(prefix)/sensor/fan\(fan.index)_rpm", payload: rpm, retain: true)
        }
        let signature = parts.joined(separator: ",")
        guard force || signature != lastClimateSignature else { return }
        lastClimateSignature = signature
    }

    // MARK: - 外设实体

    /// 一台物理外设会暴露多个 HID 接口（本体页、厂商私有页、LED 页），按 VID:PID 合并成一台，
    /// 否则 HA 里会冒出七八个同名设备互相打架。
    private func currentPeripherals() -> [PeripheralDevice] {
        var map: [String: PeripheralDevice] = [:]
        for d in PeripheralMonitor.shared.devices where !d.isBuiltIn {
            if map[d.vidPid] == nil { map[d.vidPid] = d }
        }
        return map.values.sorted { $0.vidPid < $1.vidPid }
    }

    /// 实体 id / topic 里的设备段：用前缀 + VID_PID，两台机器接同一 broker 也不会撞
    private func peripheralSlug(_ vidPid: String) -> String {
        "\(prefix)_\(vidPid.replacingOccurrences(of: ":", with: "_").lowercased())"
    }

    private func peripheralTopic(_ vidPid: String, _ leaf: String) -> String {
        "\(prefix)/periph/\(peripheralSlug(vidPid))/\(leaf)"
    }

    private func publishPeripherals(force: Bool = false) {
        // AW558Sync 默认要等外设页打开才 attach；HA 这边得自己拉一次，否则鼠标灯永远不出现
        AW558Sync.shared.syncWithMonitor()
        let list = currentPeripherals()
        let signature = list.map { "\($0.vidPid)#\($0.catalogModel)" }.joined(separator: ",")
        let changed = signature != lastPeripheralSignature
        lastPeripheralSignature = signature

        // 拔掉的设备要清掉 discovery，否则 HA 里会永远留着一台「在线」的外设
        let alive = Set(list.map { $0.vidPid })
        for gone in publishedPeripheralVidPids.subtracting(alive) {
            clearPeripheral(gone)
        }
        publishedPeripheralVidPids = alive

        for d in list {
            if changed || force { publishPeripheralDiscovery(d) }
            pushPeripheralState(d)
        }
        updateEntityCount()
        // 外设是插拔后才有/才消失的：清单变了就同步状态文案，否则界面会一直停在初次连接那句
        if changed && connected { updateStatusText() }
    }

    /// 每台外设一组只读实体：连接状态 + 类别 + 灯区数 + 接口页。
    /// 先只做「看得见」：外设灯控下发要等真机协议稳定后再开放，免得 HA 一样板操作把外设灯打乱。
    private func publishPeripheralDiscovery(_ d: PeripheralDevice) {
        let slug = peripheralSlug(d.vidPid)
        let availability: [[String: Any]] = [
            ["topic": availabilityTopic, "payload_available": "online", "payload_not_available": "offline"],
            ["topic": peripheralTopic(d.vidPid, "availability"), "payload_available": "online", "payload_not_available": "offline"]
        ]
        let device: [String: Any] = [
            "identifiers": ["\(slug)"],
            "name": d.catalogModel,
            "manufacturer": d.manufacturer.isEmpty ? "Alienware" : d.manufacturer,
            "model": d.catalogModel,
            "via_device": prefix
        ]

        let connected: [String: Any] = [
            "name": "连接",
            "unique_id": "\(slug)_connected",
            "state_topic": peripheralTopic(d.vidPid, "connected"),
            "payload_on": "ON",
            "payload_off": "OFF",
            "device_class": "connectivity",
            "availability": availability,
            "device": device
        ]
        let category: [String: Any] = [
            "name": "类别",
            "unique_id": "\(slug)_category",
            "state_topic": peripheralTopic(d.vidPid, "category"),
            "icon": "mdi:usb",
            "availability": availability,
            "device": device
        ]
        let leds: [String: Any] = [
            "name": "灯区数",
            "unique_id": "\(slug)_leds",
            "state_topic": peripheralTopic(d.vidPid, "leds"),
            "unit_of_measurement": "区",
            "entity_category": "diagnostic",
            "availability": availability,
            "device": device
        ]
        let iface: [String: Any] = [
            "name": "接口",
            "unique_id": "\(slug)_iface",
            "state_topic": peripheralTopic(d.vidPid, "iface"),
            "entity_category": "diagnostic",
            "availability": availability,
            "device": device
        ]

        let entries: [(String, [String: Any])] = [
            ("binary_sensor/\(slug)_connected", connected),
            ("sensor/\(slug)_category", category),
            ("sensor/\(slug)_leds", leds),
            ("sensor/\(slug)_iface", iface)
        ]
        for (topic, payload) in entries {
            if let text = encode(payload) {
                client.publish(topic: "homeassistant/\(topic)/config", payload: text, retain: true)
            }
        }

        // AW558 是唯一已经打通协议层的外设（8 种官方灯效 + 亮度 + 颜色），给它多发一盏真能控的灯。
        // 其它外设只保留只读实体：协议没验证过的设备不下发，免得 HA 一次样板操作把灯打乱。
        if isAW558(d) {
            let light: [String: Any] = [
                "name": "鼠标灯",
                "unique_id": "\(slug)_light",
                "schema": "json",
                "command_topic": peripheralTopic(d.vidPid, "light/set"),
                "state_topic": peripheralTopic(d.vidPid, "light/state"),
                "availability": availability,
                "supported_color_modes": ["rgb"],
                "brightness": true,
                "brightness_scale": 100,
                "effect": true,
                "effect_list": AW558Profile.Effect.allCases.map { $0.title },
                "device": device
            ]
            if let text = encode(light) {
                client.publish(topic: "homeassistant/light/\(slug)_light/config", payload: text, retain: true)
            }
            client.subscribe(peripheralTopic(d.vidPid, "light/set"))
        }
    }

    private func isAW558(_ d: PeripheralDevice) -> Bool {
        d.catalogModel.uppercased().contains("AW558") || (d.vendorID == 0x04CA && d.productID == 0x00A5)
    }

    private func pushPeripheralState(_ d: PeripheralDevice) {
        client.publish(topic: peripheralTopic(d.vidPid, "availability"), payload: "online", retain: true)
        client.publish(topic: peripheralTopic(d.vidPid, "connected"), payload: "ON", retain: true)
        client.publish(topic: peripheralTopic(d.vidPid, "category"), payload: d.category, retain: true)
        client.publish(topic: peripheralTopic(d.vidPid, "leds"), payload: "\(d.ledCount)", retain: true)
        client.publish(topic: peripheralTopic(d.vidPid, "iface"), payload: "\(d.vidPid) · \(d.usageText)", retain: true)
        if isAW558(d) { pushAW558LightState() }
    }

    /// 把 AW558 当前灯效回给 HA：灯效名用官方中文标题，颜色用 color1 的 RGB
    private func pushAW558LightState() {
        let sync = AW558Sync.shared
        guard sync.present else { return }
        let vidPid = String(format: "%04X:%04X", sync.vid, sync.pid)
        let s = sync.settings
        let (r, g, b) = hexRGB(s.color1)
        let effect = AW558Profile.Effect(rawValue: s.effectRaw)?.title ?? ""
        var payload: [String: Any] = [
            "state": s.brightness > 0 ? "ON" : "OFF",
            "brightness": s.brightness,
            "color_mode": "rgb",
            "color": ["r": r, "g": g, "b": b]
        ]
        if !effect.isEmpty { payload["effect"] = effect }
        if let text = encode(payload) {
            client.publish(topic: peripheralTopic(vidPid, "light/state"), payload: text, retain: true)
        }
    }

    /// HA 下发「鼠标灯」命令：改的是共享设置，随后一次性下发到真机
    private func applyAW558LightCommand(_ payload: String) {
        let sync = AW558Sync.shared
        guard sync.present else { return }
        var s = sync.settings
        if let data = payload.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let state = object["state"] as? String {
                // AW558 没有独立的关灯指令，亮度归零就是灭；再开时回到 100，避免开着却是黑的
                if state.uppercased() == "OFF" {
                    s.brightness = 0
                } else if s.brightness == 0 {
                    s.brightness = 100
                }
            }
            if let number = object["brightness"] as? NSNumber {
                s.brightness = max(0, min(100, number.intValue))
            }
            if let color = object["color"] as? [String: Any] {
                let r = (color["r"] as? NSNumber)?.intValue ?? 0
                let g = (color["g"] as? NSNumber)?.intValue ?? 0
                let b = (color["b"] as? NSNumber)?.intValue ?? 0
                s.color1 = String(format: "%02X%02X%02X", max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b)))
            }
            if let effect = object["effect"] as? String,
               let hit = AW558Profile.Effect.allCases.first(where: { $0.title == effect }) {
                s.effectRaw = hit.rawValue
            }
        }
        sync.update(from: s, vid: sync.vid, pid: sync.pid, name: sync.deviceName)
        sync.applyToHardware()
        lastCommandText = "外设灯 · \(payload)"
        pushAW558LightState()
    }

    private func hexRGB(_ hex: String) -> (Int, Int, Int) {
        let clean = hex.replacingOccurrences(of: "#", with: "")
        guard clean.count == 6, let value = UInt32(clean, radix: 16) else { return (0, 0, 0) }
        return (Int((value >> 16) & 0xFF), Int((value >> 8) & 0xFF), Int(value & 0xFF))
    }

    /// 空 payload + retain 是 MQTT Discovery 的删除约定：HA 收到就移除该实体
    private func clearPeripheral(_ vidPid: String) {
        let slug = peripheralSlug(vidPid)
        let topics = [
            "homeassistant/binary_sensor/\(slug)_connected/config",
            "homeassistant/sensor/\(slug)_category/config",
            "homeassistant/sensor/\(slug)_leds/config",
            "homeassistant/sensor/\(slug)_iface/config",
            "homeassistant/light/\(slug)_light/config",
            peripheralTopic(vidPid, "availability")
        ]
        for topic in topics { client.publish(topic: topic, payload: "", retain: true) }
    }

    private func updateEntityCount() {
        // 2 盏灯 + 每台外设 4 只只读实体 + AW558 那盏鼠标灯 + 温度 4 只 + 每台风扇 1 只
        var count = 2 + currentPeripherals().count * 4
        if AW558Sync.shared.present { count += 1 }
        count += 4
        count += SMCReader.shared.snapshot().fans.count
        entityCount = count
    }

    // MARK: - 状态上报

    private func startStateTimer() {
        stateTimer?.invalidate()
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.publishStateIfChanged()
            // 外设是随时插拔的：同一个心跳里顺带核对清单，插上就补实体、拔掉就清掉
            self?.publishPeripherals()
            // 温度内部自己按 5 秒节流，AW558 灯况只在设备在线时才发
            self?.publishClimateState()
            self?.pushAW558LightState()
        }
        RunLoop.main.add(timer, forMode: .common)
        stateTimer = timer
        publishStateIfChanged(force: true)
        publishClimateState(force: true)
    }

    private func publishStateIfChanged(force: Bool = false) {
        let vm = LightingViewModel.shared
        let allOn = !vm.isLightsOff
        let keyboardOn = allOn && zoneLit(.keyboardMidLeft)
        let (r, g, b) = rgbComponents(of: vm.currentColor)
        let brightness = Int((vm.brightness / 100.0 * 255).rounded())
        let effect = vm.currentEffect.rawValue

        let signature = "\(keyboardOn)-\(allOn)-\(brightness)-\(r),\(g),\(b)-\(effect)"
        guard force || signature != lastSignature else { return }
        lastSignature = signature

        var keyboardPayload: [String: Any] = [
            "state": keyboardOn ? "ON" : "OFF",
            "brightness": brightness,
            "color_mode": "rgb",
            "color": ["r": r, "g": g, "b": b],
            "effect": effect
        ]
        var chassisPayload = keyboardPayload
        chassisPayload["state"] = allOn ? "ON" : "OFF"
        keyboardPayload["state"] = keyboardOn ? "ON" : "OFF"

        if let p = encode(keyboardPayload) { client.publish(topic: keyboardStateTopic, payload: p, retain: true) }
        if let p = encode(chassisPayload) { client.publish(topic: chassisStateTopic, payload: p, retain: true) }
    }

    // MARK: - 命令处理

    private func handleMessage(topic: String, payload: String) {
        if payload.trimmingCharacters(in: .whitespacesAndNewlines) == "OFFLINE" { return }
        NSLog("HA_COMMAND %@ %@", topic, payload)

        // 外设灯的下行命令先分流，后面的灯光逻辑只认键盘/整机两个 topic
        if topic.contains("/periph/") && topic.hasSuffix("/light/set") {
            applyAW558LightCommand(payload)
            return
        }

        let vm = LightingViewModel.shared
        let isKeyboard = topic.hasSuffix("keyboard/set")
        var desiredOn: Bool? = nil
        var desiredBrightness: Double? = nil
        var desiredColor: Color? = nil
        var desiredEffect: LightEffect? = nil

        if let data = payload.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let state = object["state"] as? String {
                desiredOn = state.uppercased() == "ON"
            }
            if let number = object["brightness"] as? NSNumber {
                desiredBrightness = Double(max(0, min(255, number.intValue))) / 2.55
            }
            if let color = object["color"] as? [String: Any] {
                let r = (color["r"] as? NSNumber).map { Double($0.intValue) / 255 } ?? 0
                let g = (color["g"] as? NSNumber).map { Double($0.intValue) / 255 } ?? 0
                let b = (color["b"] as? NSNumber).map { Double($0.intValue) / 255 } ?? 0
                desiredColor = Color(red: r, green: g, blue: b)
            }
            if let effect = object["effect"] as? String, let parsed = LightEffect(rawValue: effect) {
                desiredEffect = parsed
            }
        }

        if let color = desiredColor { vm.currentColor = color }
        if let effect = desiredEffect { vm.currentEffect = effect }
        if let brightness = desiredBrightness {
            vm.brightness = brightness
            vm.onBrightnessChanged()
        }

        if let on = desiredOn {
            if isKeyboard {
                if on { vm.applyCurrentToKeyboard() } else { vm.setKeyboardLights(on: false) }
            } else {
                if on { vm.applyToAll() } else { vm.perform(.allOff) }
            }
        } else if desiredColor != nil || desiredEffect != nil {
            // 只调色不开关：按当前状态把新颜色推下去
            if isKeyboard { vm.applyCurrentToKeyboard() } else { vm.applyToAll() }
        }

        lastCommandText = "\(topic.hasSuffix("keyboard/set") ? "键盘" : "整机") · \(payload)"
        publishStateIfChanged(force: true)
    }

    // MARK: - 工具

    private func encode(_ object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    private func zoneLit(_ zone: LightZone) -> Bool {
        let vm = LightingViewModel.shared
        guard let color = vm.zoneColors[zone],
              let ns = NSColor(color).usingColorSpace(.sRGB) else { return false }
        return ns.redComponent + ns.greenComponent + ns.blueComponent > 0.08
    }

    private func rgbComponents(of color: Color) -> (Int, Int, Int) {
        guard let ns = NSColor(color).usingColorSpace(.sRGB) else { return (0, 0, 0) }
        return (Int((ns.redComponent * 255).rounded()),
                Int((ns.greenComponent * 255).rounded()),
                Int((ns.blueComponent * 255).rounded()))
    }
}
