//
//  MQTTClient.swift
//  AlienMAC
//
//  极简 MQTT 3.1.1 客户端（TCP，QoS0 订阅 + QoS0/1 发布），只依赖 Network.framework。
//  足够把灯光状态接入 Home Assistant 的 Mosquitto 加载项。
//

import Foundation
import Network

final class MQTTClient {

    struct Config {
        var host: String
        var port: UInt16
        var username: String
        var password: String
        var clientID: String
        var willTopic: String = ""
        var willPayload: String = ""
    }

    var onConnected: (() -> Void)?
    var onDisconnected: (() -> Void)?
    /// 第一次连不上 / 连接被拒时回调，用来在界面上给出「连接失败」而不是一直转圈
    var onFailure: ((String) -> Void)?
    /// 自动重连的第几次、还要等多久（秒），界面据此显示「第 2 次重试，18 秒后」
    var onRetry: ((Int, TimeInterval) -> Void)?
    /// 连续失败或 broker 明确拒绝（密码错）后停止重连，等用户改配置或手动点「重连」
    var onGaveUp: ((String) -> Void)?
    /// 放弃快速重试后，每隔几秒做一次慢速探测
    var onSlowRetry: ((TimeInterval) -> Void)?
    var onMessage: ((String, String) -> Void)?

    private(set) var isConnected = false
    private var connection: NWConnection?
    private var buffer = Data()
    private var subscribeQueue: [String] = []
    private var packetID: UInt16 = 1
    private var pingTimer: DispatchSourceTimer?
    private var reconnectWork: DispatchWorkItem?
    /// 是否已经排着一次重连：界面用它决定要不要保留倒计时文案，避免被后到的失败回调盖掉
    var waitingRetry: Bool {
        if let w = reconnectWork, !w.isCancelled { return true }
        return false
    }
    private var connectTimeoutWork: DispatchWorkItem?
    /// 当前这一轮连接是否已经报过错，避免 .waiting 反复触发时刷屏
    private var reportedFailure = false
    private var config: Config?
    private var wantConnected = false
    /// 连续失败次数：连上就清零，用来做退避和「别再白试了」的上限
    private var reconnectAttempt = 0
    private static let maxReconnectAttempts = 6
    /// 快速重试放弃后改成慢速探测，broker 半夜重启也能自己接回来
    private static let slowRetryInterval: TimeInterval = 300
    private var lastFailureReason = ""
    private let queue = DispatchQueue(label: "com.alienmac.mqtt")

    // MARK: - 连接

    func connect(_ config: Config) {
        self.config = config
        wantConnected = true
        reconnectAttempt = 0
        lastFailureReason = ""
        openSocket(config)
    }

    /// TCP 层是否已经握手成功。用来区分「端口根本没连上」和「连上了但 CONNACK 之前就被对端 FIN」
    /// 这两种完全不同的失败：前者改网络/端口，后者要改 CONNECT 报文或 broker 配置。
    private var tcpReady = false

    private func openSocket(_ config: Config) {
        closeSocket()
        buffer.removeAll()
        reportedFailure = false
        tcpReady = false

        guard let port = NWEndpoint.Port(rawValue: config.port) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(config.host), port: port, using: .tcp)
        connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.queue.async {
                    self.tcpReady = true
                    self.sendConnectPacket(config)
                }
            case .waiting(let error):
                // 端口不通 / 被防火墙拦下时 NWConnection 会一直停在 waiting，
                // 以前这里什么都不做，界面就永远显示「正在连接」。
                self.queue.async { self.reportFailure(Self.describe(error)) }
            case .failed, .cancelled:
                self.queue.async { self.handleDrop() }
            default:
                break
            }
        }
        conn.start(queue: queue)
        startConnectTimeout(config)
        receiveLoop(on: conn)
    }

    /// Timer 必须建在有 runloop 的线程上。之前 ping / 建链超时是从网络回调线程里建的，
    /// 那种 Timer 加进主 runloop 也不保证触发，pin 心跳和超时提示都可能静默失效。
    private func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    /// 建链超时：TCP 握手 10 秒还没进 MQTT 会话就给个明确的失败提示。
    /// 之前用 Timer 挂在主 runloop 上，界面进入拖拽/弹窗模式时会话里不触发，
    /// 表现就是「一直显示连不上，再也没重试」。改成 DispatchWorkItem 就不再依赖 runloop 模式。
    private func startConnectTimeout(_ config: Config) {
        connectTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.queue.async {
                guard !self.isConnected else { return }
                self.reportFailure("10 秒内没连上 \(config.host):\(config.port)")
                self.handleDrop()
            }
        }
        connectTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    private func reportFailure(_ reason: String) {
        lastFailureReason = reason
        guard !reportedFailure else { return }
        reportedFailure = true
        DispatchQueue.main.async { self.onFailure?(reason) }
    }

    private static func describe(_ error: NWError) -> String {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: return "对方端口拒绝连接（端口没开放）"
            case .ETIMEDOUT:    return "连接超时（网络不通或被防火墙拦了）"
            case .ENETUNREACH, .EHOSTUNREACH: return "主机不可达（地址写错了或不在同一网络）"
            default: return "网络错误 \(code.rawValue)"
            }
        default:
            return error.debugDescription
        }
    }

    func disconnect() {
        wantConnected = false
        reconnectWork?.cancel(); reconnectWork = nil
        connectTimeoutWork?.cancel(); connectTimeoutWork = nil
        closeSocket()
        isConnected = false
        tcpReady = false
    }

    private func closeSocket() {
        pingTimer?.cancel(); pingTimer = nil
        connectTimeoutWork?.cancel(); connectTimeoutWork = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }

    private func handleDrop() {
        let wasConnected = isConnected
        isConnected = false
        pingTimer?.cancel(); pingTimer = nil
        if wasConnected { DispatchQueue.main.async { self.onDisconnected?() } }
        // TCP 已经通了却在 CONNACK 之前被对端关掉：这不是网络问题，是握手层被拒。
        // 以前这种情形什么原因都不写，界面只留一句干巴巴的「连不上」，最难查。
        if !wasConnected && tcpReady {
            reportFailure("端口通了但对方立刻断开（CONNECT 被拒：检查客户端 ID、broker 是否允许该账号、以及 1883 是否真是 MQTT 端口）")
        }
        tcpReady = false
        guard wantConnected else { return }
        DispatchQueue.main.async { self.scheduleReconnect() }
    }

    /// 退避重连：6s → 12s → 24s …，上限 60s；连不上 6 次就转慢速探测（每 5 分钟一次）。
    /// 以前是固定 6 秒无限重连：broker 没开时每 6 秒白连一次，log 刷屏、网卡一直被唤醒。
    private func scheduleReconnect() {
        guard wantConnected, config != nil else { return }
        // 已经排着一次重连就别再排了，否则连续几次失败会把次数算多、提前放弃
        if let w = reconnectWork, !w.isCancelled { return }
        reconnectAttempt += 1
        let delay: TimeInterval
        if reconnectAttempt <= Self.maxReconnectAttempts {
            delay = min(6.0 * pow(2.0, Double(reconnectAttempt - 1)), 60.0)
            onRetry?(reconnectAttempt, delay)
        } else {
            // 快速重试用完了：报一次「已暂停」，之后每 5 分钟探一次，不做无限 6 秒硬连
            if reconnectAttempt == Self.maxReconnectAttempts + 1 {
                let reason = lastFailureReason.isEmpty ? "连不上 broker" : lastFailureReason
                onGaveUp?(reason)
            }
            delay = Self.slowRetryInterval
            onSlowRetry?(delay)
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reconnectWork = nil
            guard let cfg = self.config, self.wantConnected else { return }
            self.openSocket(cfg)
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - 收包

    private func receiveLoop(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.queue.async {
                    self.buffer.append(data)
                    self.processBuffer()
                }
            }
            if isComplete || error != nil {
                self.queue.async { self.handleDrop() }
                return
            }
            if self.connection === conn {
                self.receiveLoop(on: conn)
            }
        }
    }

    private func processBuffer() {
        while true {
            guard buffer.count >= 2 else { return }
            let first = buffer[buffer.startIndex]
            var index = buffer.startIndex + 1
            var multiplier = 1
            var length = 0
            var byte: UInt8 = 0x80
            while (byte & 0x80) != 0 {
                guard index < buffer.endIndex else { return }
                byte = buffer[index]
                index += 1
                length += Int(byte & 0x7F) * multiplier
                multiplier *= 128
                if multiplier > 128 * 128 * 128 { return }
            }
            guard buffer.count >= (index - buffer.startIndex) + length else { return }
            let body = buffer.subdata(in: index..<(index + length))
            buffer.removeSubrange(buffer.startIndex..<(index + length))
            handlePacket(first: first, body: body)
        }
    }

    private func handlePacket(first: UInt8, body: Data) {
        let type = first >> 4
        switch type {
        case 2:  // CONNACK
            guard body.count >= 2 else {
                handleDrop()
                return
            }
            if body[1] != 0 {
                let reason = Self.describeReturnCode(body[1])
                DispatchQueue.main.async { self.onFailure?(reason) }
                // 密码错 / 未授权：再重试一万次也是错，直接停手等用户改配置
                if body[1] == 4 || body[1] == 5 {
                    DispatchQueue.main.async {
                        self.wantConnected = false
                        self.isConnected = false
                        self.closeSocket()
                        self.onGaveUp?(reason)
                    }
                } else {
                    handleDrop()
                }
                return
            }
            reconnectAttempt = 0
            lastFailureReason = ""
            isConnected = true
            DispatchQueue.main.async { self.onConnected?() }
            for topic in subscribeQueue { sendSubscribe(topic) }
            startPing()
        case 3:  // PUBLISH
            let qos = (first >> 1) & 0x03
            var idx = 0
            if qos > 0 { idx += 2 }
            guard body.count >= idx + 2 else { return }
            let topicLen = Int(body[idx]) << 8 | Int(body[idx + 1])
            idx += 2
            guard body.count >= idx + topicLen else { return }
            let topic = String(data: body.subdata(in: idx..<(idx + topicLen)), encoding: .utf8) ?? ""
            idx += topicLen
            let payload = String(data: body.subdata(in: idx..<body.count), encoding: .utf8) ?? ""
            DispatchQueue.main.async { self.onMessage?(topic, payload) }
        default:
            break
        }
    }

    // MARK: - 发包

    private func startPing() {
        onMain { [weak self] in
            guard let self else { return }
            self.pingTimer?.cancel()
            let source = DispatchSource.makeTimerSource(queue: self.queue)
            source.schedule(deadline: .now() + 25, repeating: 25)
            source.setEventHandler { [weak self] in self?.sendPing() }
            source.resume()
            self.pingTimer = source
        }
    }

    private static func describeReturnCode(_ code: UInt8) -> String {
        switch code {
        case 1: return "broker 不支持 MQTT 3.1.1"
        case 2: return "客户端 id 被 broker 拒绝"
        case 3: return "broker 暂时不可用"
        case 4: return "用户名或密码错误"
        case 5: return "账号未获授权（没有发布/订阅权限）"
        default: return "broker 拒绝连接（返回码 \(code)）"
        }
    }

    private func send(_ data: Data) {
        connection?.send(content: data, completion: .contentProcessed { _ in })
    }

    private func sendConnectPacket(_ config: Config) {
        var payload = Data()
        payload.appendString(config.clientID)
        var flags: UInt8 = 0x02  // clean session
        if !config.willTopic.isEmpty {
            flags |= 0x04 | 0x20  // will + will retain
            payload.appendString(config.willTopic)
            // MQTT 3.1.1 的 Will Message 是「带 2 字节长度前缀」的二进制字段，
            // 直接写裸字节会让后面的用户名字段整体错位，broker 收到畸形 CONNECT
            // 会直接断开（表现为 TCP 连上就 READ_CLOSE、HA 永远发现不了实体）。
            payload.appendString(config.willPayload)
        }
        if !config.username.isEmpty {
            flags |= 0x80
            payload.appendString(config.username)
            if !config.password.isEmpty {
                flags |= 0x40
                payload.appendString(config.password)
            }
        }

        var body = Data()
        body.append(0x00); body.append(0x04)
        body.append(contentsOf: Array("MQTT".utf8))
        body.append(0x04)          // protocol level 3.1.1
        body.append(flags)
        body.append(0x00); body.append(0x1E)  // keepalive 30s
        body.append(payload)

        var packet = Data([0x10])
        packet.append(mqttLength(body.count))
        packet.append(body)
        send(packet)
    }

    func publish(topic: String, payload: String, retain: Bool) {
        guard topic.isEmpty == false else { return }
        queue.async {
            guard self.isConnected else { return }
            var body = Data()
            body.appendString(topic)
            body.append(contentsOf: Array(payload.utf8))
            var packet = Data([0x30 | (retain ? 0x01 : 0x00)])
            packet.append(self.mqttLength(body.count))
            packet.append(body)
            self.send(packet)
        }
    }

    func subscribe(_ topic: String) {
        if subscribeQueue.contains(topic) { return }
        subscribeQueue.append(topic)
        guard isConnected else { return }
        queue.async { self.sendSubscribe(topic) }
    }

    private func sendSubscribe(_ topic: String) {
        var body = Data()
        body.append(0x00); body.append(0x01)
        body.appendString(topic)
        body.append(0x00)  // QoS0
        var packet = Data([0x82])
        packet.append(mqttLength(body.count))
        packet.append(body)
        send(packet)
    }

    private func sendPing() {
        guard isConnected else { return }
        send(Data([0xC0, 0x00]))
    }

    private func mqttLength(_ length: Int) -> Data {
        var value = length
        var out = Data()
        repeat {
            var byte = UInt8(value % 128)
            value /= 128
            if value > 0 { byte |= 0x80 }
            out.append(byte)
        } while value > 0
        return out
    }
}

private extension Data {
    /// MQTT 的 UTF-8 Encoded String：2 字节长度前缀 + 内容
    mutating func appendString(_ string: String) {
        let bytes = Array(string.utf8)
        append(UInt8((bytes.count >> 8) & 0xFF))
        append(UInt8(bytes.count & 0xFF))
        append(contentsOf: bytes)
    }
}
