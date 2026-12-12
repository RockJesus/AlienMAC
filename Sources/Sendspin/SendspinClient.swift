//
//  SendspinClient.swift
//  AlienMAC
//
//  Sendspin 客户端编排状态机（player@v1 角色）：
//  发现 → WebSocket 连接 → init 交换 → Noise KKpsk2 握手 → hello/activate
//  → 时钟同步 burst → client/state 上报。
//  音频直通管线（#100）与配对闭环（#101）在此骨架上后续接入。
//

import Foundation
import CryptoKit

enum SendspinSessionState: String {
    case idle
    case connecting
    case handshaking
    case awaitingActivate
    case synchronized
    case active
    case closed
    case error
}

final class SendspinClient: ObservableObject {

    static let shared = SendspinClient()

    @Published var state: SendspinSessionState = .idle
    @Published var serverName: String?
    @Published var serverID: String?
    /// 握手匹配的 PSK 类别：lt / pr / sn。
    @Published var matchedCategory: String?
    @Published var activeRoles: [String] = []
    @Published var activities: [String] = []
    @Published var available: Bool = true
    @Published var timeSampleCount: Int = 0
    @Published var statusText: String = "未连接"

    private let identity = SendspinIdentity.shared
    private let audioEngine = SendspinAudioEngine.shared
    private var transport: SendspinTransport?
    private var handshake: SendspinNoiseHandshake?
    private var sendCipher: NoiseCipherState?
    private var recvCipher: NoiseCipherState?
    private let reassembler = SendspinReassembler()
    private let timeFilter = SendspinTimeFilter()

    private var endpoint: SendspinEndpoint?
    private var prologueClient: Data?
    private var prologueServer: Data?
    private var encrypted = false
    private var remoteStatic: Curve25519.KeyAgreement.PublicKey?
    private var manualClose = false
    private var reconnectAttempt = 0
    private var pairingIndex = 0
    private var pendingLTPSK: Data?

    // 时钟 burst 状态
    private var timeBusy = false
    private var pendingT1: Int64?
    private var burstCount = 0
    private var pendingMeasurements: [(m: TimeFilterMeasurement, maxError: Int64)] = []
    private var burstTimer: DispatchSourceTimer?
    private var burstsCompleted = 0

    /// prologue / Noise 握手阶段 30s 超时（spec connection.md failure handling）。
    private var handshakeTimer: DispatchSourceTimer?

    /// 配对尝试超时：从首条 pair-init 起 2 分钟（spec pairing.md entering/leaving pairing）。
    private var pairingTimer: DispatchSourceTimer?

    private let queue = DispatchQueue(label: "com.alienmac.sendspin.client")

    private let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private static let displayNameKey = "sendspin.displayName"
    private var persistedName: String?

    private var localName: String {
        if let n = persistedName, !n.isEmpty { return n }
        return Host.current().localizedName ?? "AlienMAC"
    }

    private init() {
        persistedName = UserDefaults.standard.string(forKey: Self.displayNameKey)
        SendspinLog.reset()
        SendspinLog.write("进程启动 client_id=\(identity.clientID)")
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    /// 配对 token（SP:0）：client_key || pairing_psk，供服务器端录入配对。
    var pairingToken: String {
        SendspinBasics.pairingToken(clientKey: identity.publicKeyBytes, pairingPSK: identity.pairingPSK)
    }

    /// 当前连接端点 ID（面板高亮用）。
    var endpointID: String? { endpoint?.id }

    // MARK: - 连接 / 断开

    func connect(_ endpoint: SendspinEndpoint) {
        queue.async { self._connect(endpoint) }
    }

    func disconnect() {
        manualClose = true
        queue.async { self.teardown(notify: true) }
    }

    private func _connect(_ endpoint: SendspinEndpoint) {
        teardown(notify: false)
        self.endpoint = endpoint
        manualClose = false
        SendspinLog.write("connect -> \(endpoint.host):\(endpoint.port) \(endpoint.path)")

        let transport = SendspinTransport()
        transport.onMessage = { [weak self] msg, raw in
            self?.queue.async { self?.handlePlaintext(msg, raw: raw) }
        }
        transport.onBinary = { [weak self] raw in
            let data = Data(raw)   // 入队前独立拷贝，避免跨队列共享 URLSession 缓冲
            self?.queue.async { self?.handleRawBinary(data) }
        }
        transport.onClose = { [weak self] err in
            self?.queue.async { self?.handleClose(err) }
        }
        self.transport = transport

        do {
            try transport.connect(to: endpoint)
        } catch {
            publishState(.error, "连接失败：\(endpoint.host)")
            return
        }

        publishState(.connecting, "正在与 \(endpoint.name) 握手…")
        startHandshakeTimeout()

        let initPayload: [String: Any] = [
            "client_id": identity.clientID,
            "version": 1,
            "suite": SendspinBasics.suiteChaCha
        ]
        // prologue 必须是线上原始 JSON 字节，复用同一份编码结果。
        prologueClient = transport.sendJSON(type: "client/init", payload: initPayload)
    }

    // MARK: - 明文阶段（init / Noise 握手消息）

    private func handlePlaintext(_ msg: SendspinMessage, raw: Data) {
        // 已切入加密通道后，任何明文 WS 消息都是静默失败。
        if encrypted { silentClose(); return }
        SendspinLog.write("明文消息: \(msg.type) (\(raw.count)B)")
        switch msg.type {
        case "server/error":
            let reason = msg.payload["reason"] as? String ?? "unknown"
            SendspinLog.write("server/error: \(reason)")
            publishState(.error, "服务器拒绝：\(reason)")
            teardown(notify: false)

        case "server/init":
            guard let sid = msg.payload["server_id"] as? String,
                  (msg.payload["version"] as? NSNumber)?.intValue == 1,
                  let remote = NoiseDH.publicKey(from: sid) else {
                SendspinLog.write("server/init 解析失败")
                silentClose()
                return
            }
            SendspinLog.write("server/init ok sid=\(sid)")
            serverID = sid
            remoteStatic = remote
            prologueServer = raw

        case "noise/handshake":
            guard let b64 = msg.payload["data"] as? String,
                  let data = SendspinBasics.base64urlDecode(b64) else {
                SendspinLog.write("noise msg1 解码失败")
                silentClose()
                return
            }
            processNoiseMessage1(data)

        default:
            break
        }
    }

    private func processNoiseMessage1(_ message1: Data) {
        guard let remoteStatic, let prologueClient, let prologueServer else {
            SendspinLog.write("msg1 缺少前置静态/prologue")
            silentClose(); return
        }
        SendspinLog.write("msg1 长度=\(message1.count)")
        var prologue = Data()
        prologue.append(prologueClient)
        prologue.append(prologueServer)

        let hs = SendspinNoiseHandshake(localStatic: identity.privateKey,
                                        remoteStatic: remoteStatic,
                                        prologue: prologue)
        handshake = hs

        let offer: NoiseHandshakeOffer
        do {
            offer = try hs.handleMessage1(message1)
        } catch {
            SendspinLog.write("msg1 解析失败: \(error.localizedDescription)")
            silentClose(); return
        }
        SendspinLog.write("msg1 offer psk_id=\(offer.pskID) category=\(offer.pskCategory)")

        // 选 PSK：按类别 + psk_id 匹配；未命中回落 Sentinel。
        var psk: Data
        var category: String
        if let matched = identity.matchPSK(pskID: offer.pskID, category: offer.pskCategory) {
            if offer.pskCategory == "lt" {
                // 长期记录必须与本次 server_id 绑定，mismatch 视为握手失败。
                guard let recordServerID = matched.serverID, recordServerID == serverID else {
                    SendspinLog.write("lt PSK 与 server_id 绑定不一致")
                    silentClose(); return
                }
            }
            psk = matched.psk
            category = offer.pskCategory
            SendspinLog.write("PSK 命中: \(category)")
        } else {
            psk = SendspinBasics.sentinelPSK
            category = "sn"
            SendspinLog.write("PSK 未命中，回落 Sentinel")
        }

        do {
            let msg2 = try hs.buildMessage2(psk: psk)
            SendspinLog.write("msg2 长度=\(msg2.count)，发送噪声响应")
            transport?.sendJSON(type: "noise/handshake",
                                payload: ["data": SendspinBasics.base64urlEncode(msg2)])
            let (send, recv) = try hs.transportSplit()
            sendCipher = send
            recvCipher = recv
            encrypted = true
            matchedCategory = category
            SendspinLog.write("加密通道已建立，等待激活")
            publishState(.awaitingActivate, "加密通道已建立，等待服务器激活…")
        } catch {
            SendspinLog.write("msg2/派生失败: \(error.localizedDescription)")
            silentClose()
        }
    }

    // MARK: - 加密阶段

    private func handleRawBinary(_ frame: Data) {
        guard encrypted, let recvCipher else {
            SendspinLog.write("二进制帧 \(frame.count)B 但未建立加密通道，关闭")
            silentClose(); return
        }
        let plaintext: Data
        do {
            plaintext = try recvCipher.decrypt(ad: Data(), ciphertext: frame)
        } catch {
            SendspinLog.write("二进制帧 \(frame.count)B 解密失败: \(error.localizedDescription)")
            silentClose(); return
        }
        guard let unwrapped = SendspinMessage.unwrapBinary(plaintext) else {
            SendspinLog.write("解密后空明文，关闭")
            silentClose(); return
        }
        SendspinLog.write("二进制帧 \(frame.count)B 解密后 \(plaintext.count)B 类型=\(unwrapped.type)")

        switch unwrapped.type {
        case SendspinBinType.json:
            guard let msg = SendspinMessage.decode(unwrapped.body) else {
                SendspinLog.write("json 二进制体解码失败: \(unwrapped.body.count)B")
                silentClose(); return }
            handleEncrypted(msg)
        case SendspinBinType.fragment:
            guard let assembled = reassembler.feed(type: SendspinBinType.fragment, body: unwrapped.body) else { return }
            guard let msg = SendspinMessage.decode(assembled.body) else {
                SendspinLog.write("分片重组后解码失败")
                return }
            handleEncrypted(msg)
        case SendspinBinType.playerChunk:
            handlePlayerChunk(unwrapped.body)
        default:
            SendspinLog.write("忽略未实现二进制类型 \(unwrapped.type)，body=\(unwrapped.body.count)B")
            break
        }
    }

    private func handleEncrypted(_ msg: SendspinMessage) {
        SendspinLog.write("加密消息: \(msg.type)")
        switch msg.type {
        case "server/hello":
            cancelHandshakeTimeout()
            serverName = msg.payload["name"] as? String
            SendspinLog.write("server/hello payload=\(msg.payload)")
            sendClientHello()

        case "server/activate":
            SendspinLog.write("server/activate payload=\(msg.payload)")
            applyActivate(msg.payload)

        case "server/time":
            handleServerTime(msg.payload)

        case "stream/start":
            handleStreamStart(msg.payload)

        case "stream/clear":
            handleStreamClear(msg.payload)

        case "stream/end":
            audioEngine.stop()

        case "server/command":
            SendspinLog.write("server/command payload=\(msg.payload)")
            handleCommand(msg.payload)

        case "server/pair-finalize":
            persistPairingRecord()

        case "server/unpair":
            handleUnpair()

        case "pair/abort":
            cancelPairingTimeout()
            pendingLTPSK = nil

        case "group/update", "server/state":
            // M1 留桩：角色状态（#101）后续接入。
            break

        case "client/goodbye":
            handleClose(nil)

        default:
            break
        }
    }

    // MARK: - Hello / 激活

    private func sendClientHello() {
        // bit-perfect 直通链路：首版仅协商 PCM；FLAC 无损解码、Opus 二期/M4。
        // 优先级从高到低：立体声 → 单声道；PCM 标准位深 16-bit（24-bit 留待引擎稳定后再声明）。
        let formats: [[String: Any]] = [
            ["codec": "pcm", "channels": 2, "sample_rate": 48000, "bit_depth": 16],
            ["codec": "pcm", "channels": 2, "sample_rate": 44100, "bit_depth": 16],
            ["codec": "pcm", "channels": 1, "sample_rate": 48000, "bit_depth": 16],
            ["codec": "pcm", "channels": 1, "sample_rate": 44100, "bit_depth": 16]
        ]

        // player@v1 支持能力：列出本端可接受的命令（与 client/state player 段一致）。
        let playerSupportCommands: [String] = ["mute", "volume"]

        // 后端（MA 2.10.16）按启发式区分 standalone native 播放器：product_name 命中
        // {Web Browser, Web Player, Mobile Application, PWA} 或 manufacturer=="Music Assistant"
        // 即判为 web/app 原生播放器；其余一律降级为 PROTOCOL 协议设备、被 universal_player 包壳。
        // 复刻官方 companion 上报 manufacturer，使其被识别为可独立播放的原生 player。
        var deviceInfo: [String: Any] = [
            "product_name": "AlienMAC",
            "manufacturer": "Music Assistant",
            "software_version": appVersion
        ]
        if let mac = SendspinBasics.primaryHardwareMAC() {
            deviceInfo["mac_address"] = mac
        }

        let hello: [String: Any] = [
            "name": localName,
            "device_info": deviceInfo,
            "supported_roles": [SendspinBasics.playerRole],
            "player@v1_support": [
                "supported_formats": formats,
                "buffer_capacity": 1024 * 1024,
                "supported_commands": playerSupportCommands
            ],
            "supported_pair_methods": ["pairing_psk": ["locations": ["device"]]],
            "unpaired_access": ["enabled": true]
        ]
        sendEncryptedJSON(type: "client/hello", payload: hello)
    }

    private func applyActivate(_ payload: [String: Any]) {
        activities = payload["activities"] as? [String] ?? []
        activeRoles = payload["active_roles"] as? [String] ?? []

        // admissibility：按握手匹配的 PSK 类别校验允许的活动集。
        // LT PSK 仅允许空或 playback；pr/sn 在未配对访问开启时允许 playback/pairing 组合。
        if !activationAdmissible(activities: activities) {
            sendGoodbye(reason: "unauthorized")
            silentClose()
            return
        }

        // 新 activate 结束配对尝试：替代 pair-finalize，丢弃未落库的 PSK（spec pairing.md 39 行）。
        if !activities.contains("pairing"), pendingLTPSK != nil {
            cancelPairingTimeout()
            pendingLTPSK = nil
        }

        if activities.contains("pairing") {
            handlePairingActivate(payload["pairing"] as? [String: Any])
        }
        if activeRoles.contains(SendspinBasics.playerRole) {
            startTimeBurst()
        }
        publishState(.awaitingActivate, "已激活角色：\(activeRoles.joined(separator: ", "))")
    }

    /// 按匹配 PSK 类别判断活动集是否可接纳（spec server/activate 允许活动集表）。
    private func activationAdmissible(activities: [String]) -> Bool {
        switch matchedCategory {
        case "lt":
            // 长期记录：仅空活动集或单独 playback。
            return activities.isEmpty || activities == ["playback"]
        default:
            // pr / sn：本地未配对访问开启，允许 playback/pairing 任意组合。
            return true
        }
    }

    // MARK: - 配对（pairing_psk 流程）

    /// 处理 pairing 激活：校验匹配 PSK 为配对 PSK，随即 init + finalize 直传新长期 PSK。
    private func handlePairingActivate(_ pairObj: [String: Any]?) {
        guard let method = pairObj?["method"] as? String else { return }
        // 仅实现 pairing_psk；其余方法回 method_not_supported，保持连接。
        guard method == "pairing_psk" else {
            sendPairAbort("method_not_supported")
            return
        }
        // 接收侧不变量：本连接必须是用配对 PSK 完成的 Noise 握手。
        guard matchedCategory == "pr" else {
            sendPairAbort("method_not_supported")
            return
        }

        pairingIndex += 1
        let ltPSK = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        pendingLTPSK = ltPSK
        // pair-init 与 pair-finalize 背靠背发送，不等服务器响应。
        sendEncryptedJSON(type: "client/pair-init", payload: ["pairing_index": pairingIndex])
        sendEncryptedJSON(type: "client/pair-finalize",
                          payload: ["long_term_psk": SendspinBasics.base64urlEncode(ltPSK)])
        startPairingTimeout()
    }

    /// 收到 server/pair-finalize 后落库配对记录（LT PSK + server_id）。
    private func persistPairingRecord() {
        guard let sid = serverID, let psk = pendingLTPSK else { return }
        cancelPairingTimeout()
        identity.storeRecord(serverID: sid, psk: psk)
        pendingLTPSK = nil
    }

    /// server/unpair：持有长期记录则删除记录、回 goodbye(unpaired) 并关闭；未配对会话忽略。
    private func handleUnpair() {
        guard matchedCategory == "lt", let sid = serverID else { return }
        identity.removeRecord(serverID: sid)
        sendGoodbye(reason: "unpaired")
        silentClose()
    }

    private func sendPairAbort(_ reason: String) {
        cancelPairingTimeout()
        pendingLTPSK = nil
        sendEncryptedJSON(type: "pair/abort", payload: ["reason": reason])
    }

    private func startPairingTimeout() {
        cancelPairingTimeout()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 120)
        timer.setEventHandler { [weak self] in
            guard let self, self.pendingLTPSK != nil else { return }
            self.sendPairAbort("attempt_timeout")
        }
        timer.resume()
        pairingTimer = timer
    }

    private func cancelPairingTimeout() {
        pairingTimer?.cancel()
        pairingTimer = nil
    }

    /// 优雅告别：发 client/goodbye 后由调用方关闭连接。
    private func sendGoodbye(reason: String) {
        sendEncryptedJSON(type: "client/goodbye", payload: ["reason": reason])
    }

    // MARK: - 时钟同步 burst

    private func startTimeBurst() {
        guard !timeBusy else { return }
        burstCount = 0
        sendTimeTick()
    }

    private func sendTimeTick() {
        timeBusy = true
        let t1 = nowUS()
        pendingT1 = t1
        sendEncryptedJSON(type: "client/time", payload: ["client_transmitted": t1])
    }

    private func handleServerTime(_ payload: [String: Any]) {
        guard let t1 = pendingT1,
              let t2 = int64(payload["server_received"]),
              let t3 = int64(payload["server_transmitted"]),
              let rt1 = int64(payload["client_transmitted"]), rt1 == t1 else { return }
        let t4 = nowUS()
        let measurement = TimeFilterMeasurement(t1: t1, t2: t2, t3: t3, t4: t4)
        let maxError = ((t4 - t1) - (t3 - t2)) / 2
        pendingMeasurements.append((measurement, maxError))
        pendingT1 = nil
        timeBusy = false
        burstCount += 1

        if burstCount < 8 {
            queue.asyncAfter(deadline: .now() + 0.02) { self.sendTimeTick() }
        } else {
            // 规范：有效 burst 内只取 max_error 最低的测量喂滤波器。
            if let best = pendingMeasurements.min(by: { $0.maxError < $1.maxError }) {
                timeFilter.update(best.m)
            }
            pendingMeasurements.removeAll()
            burstsCompleted += 1
            DispatchQueue.main.async { self.timeSampleCount = self.timeFilter.sampleCount }
            publishState(.synchronized, "时钟已同步（\(self.timeFilter.sampleCount) 样本）")
            sendClientState()
            scheduleNextBurst()
        }
    }

    private func scheduleNextBurst() {
        burstTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // 规范只限制 burst 间隔上限 10s；连接初期密集采样（1.5s）让 offset/drift
        // 快速收敛，稳定后回到 10s 常规间隔。
        let delay = burstsCompleted < 10 ? 1.5 : 10.0
        timer.schedule(deadline: .now() + delay)
        timer.setEventHandler { [weak self] in self?.startTimeBurst() }
        timer.resume()
        burstTimer = timer
    }

    private func startHandshakeTimeout() {
        handshakeTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30)
        timer.setEventHandler { [weak self] in self?.silentClose() }
        timer.resume()
        handshakeTimer = timer
    }

    private func cancelHandshakeTimeout() {
        handshakeTimer?.cancel()
        handshakeTimer = nil
    }

    // MARK: - 状态上报

    private func sendClientState() {
        // player/source 激活后，滤波器 count≥1 才发首条 client/state。
        guard timeFilter.sampleCount >= 1 else { return }
        // 持有配对记录的客户端在未配对会话不得列 set_name（spec server/command set_name）。
        let clientCommands: [String] = identity.hasAnyRecord ? [] : ["set_name"]
        var statePayload: [String: Any] = [
            "available": available,
            "client": ["supported_commands": clientCommands, "name": localName]
        ]
        if activeRoles.contains(SendspinBasics.playerRole) {
            // 持有配对记录的客户端在未配对会话不得列 set_output_delay（spec player/v1 output delay）。
            var playerCommands: [String] = ["mute", "volume"]
            if !identity.hasAnyRecord { playerCommands.append("set_output_delay") }
            statePayload["player"] = [
                "output_delay_ms": audioEngine.outputDelayMs,
                "required_lead_time_ms": 120,
                "min_buffer_ms": 120,
                "supported_commands": playerCommands,
                "volume": audioEngine.volume,
                "muted": audioEngine.muted
            ]
        }
        sendEncryptedJSON(type: "client/state", payload: statePayload)
    }

    // MARK: - 音频块（#100 接入）

    private func handlePlayerChunk(_ body: Data) {
        let head = body.prefix(12).map { String(format: "%02x", $0) }.joined()
        SendspinLog.write("playerChunk 到达 body=\(body.count)B head=\(head)")
        // 协议错误：短于 12 字节（timestamp 8 + send_ahead 4）必须关闭连接。
        guard body.count >= 12 else {
            SendspinLog.write("playerChunk 过短 \(body.count)B，关闭")
            silentClose(); return }
        guard let timestamp = SendspinBasics.readBE64(body, at: 0),
              let sendAhead = SendspinBasics.readBE32(body, at: 8) else {
            SendspinLog.write("playerChunk 时间戳解析失败")
            silentClose(); return
        }
        let pcm = Data(body.dropFirst(12))
        // 服务器时间戳 → 本地时钟，扣除输出延迟；迟到帧直接丢弃，不插帧/不变速。
        let localTs = timeFilter.computeClientTime(timestamp) - Int64(audioEngine.outputDelayMs) * 1000
        SendspinLog.write("playerChunk 解析 ts=\(timestamp) ahead=\(sendAhead) pcm=\(pcm.count)B local=\(localTs)")
        if localTs < nowUS() {
            SendspinLog.write("playerChunk 迟到丢弃 pcm=\(pcm.count)B")
            return
        }
        audioEngine.enqueue(pcmData: pcm, localTime: localTs, sendAhead: sendAhead)
    }

    // MARK: - 流与命令

    private func handleStreamStart(_ payload: [String: Any]) {
        guard let p = payload["player"] as? [String: Any] else {
            SendspinLog.write("stream/start 缺 player 段: \(payload)")
            return }
        let codec = p["codec"] as? String ?? "pcm"
        let sr = int(p["sample_rate"])
        let ch = int(p["channels"])
        let bd = int(p["bit_depth"])
        SendspinLog.write("stream/start codec=\(codec) \(sr)Hz \(ch)ch \(bd)-bit")
        audioEngine.configure(codec: codec, sampleRate: sr, channels: ch, bitDepth: bd)
        audioEngine.start()
    }

    private func handleStreamClear(_ payload: [String: Any]) {
        if let ft = int64(payload["from_timestamp"]) {
            // 服务器时钟 → 本地时钟，同样扣除输出延迟，与音频块调度口径一致。
            let localFrom = timeFilter.computeClientTime(ft) - Int64(audioEngine.outputDelayMs) * 1000
            audioEngine.clearBuffer(fromLocalTime: localFrom)
        } else {
            audioEngine.clearBuffer()
        }
    }

    private func handleCommand(_ payload: [String: Any]) {
        // client 级命令：set_name。
        if let c = payload["client"] as? [String: Any],
           c["command"] as? String == "set_name" {
            if let newName = c["name"] as? String { applySetName(newName) }
            return
        }
        guard let p = payload["player"] as? [String: Any],
              let cmd = p["command"] as? String else { return }
        switch cmd {
        case "mute":
            if let muted = p["mute"] as? Bool {
                audioEngine.setMuted(muted)
                sendClientState()
            }
        case "volume":
            if let vol = (p["volume"] as? NSNumber)?.intValue {
                audioEngine.setVolume(vol)
                sendClientState()
            }
        case "set_output_delay":
            if let ms = (p["output_delay_ms"] as? NSNumber)?.intValue {
                audioEngine.setOutputDelay(ms)
                sendClientState()
            }
        default:
            break
        }
    }

    /// set_name：校验 ≤64 字节 UTF-8，持久化跨重启/重连，随后回 state（spec client/state name）。
    private func applySetName(_ raw: String) {
        let bytes = Data(raw.utf8)
        guard !bytes.isEmpty, bytes.count <= 64 else { return }
        persistedName = raw
        UserDefaults.standard.set(raw, forKey: Self.displayNameKey)
        sendClientState()
    }

    // MARK: - 加密发送

    private func sendEncryptedJSON(type: String, payload: [String: Any]) {
        guard let sendCipher,
              let json = SendspinMessage.encode(type: type, payload: payload) else { return }
        var frame = Data([SendspinBinType.json])
        frame.append(json)
        guard let sealed = try? sendCipher.encrypt(ad: Data(), plaintext: frame) else {
            SendspinLog.write("加密发送失败: \(type)"); return
        }
        SendspinLog.write("发送加密消息: \(type)")
        transport?.sendRawBinary(sealed)
    }

    // MARK: - 收尾

    private func handleClose(_ error: Error?) {
        let reason = error?.localizedDescription
        SendspinLog.write("连接关闭: \(reason ?? "无错误")")
        publishState(.closed, reason == nil ? "连接已关闭" : "连接中断：\(reason!)")
        let ep = endpoint
        teardown(notify: false)
        // 非主动断开：指数退避重连到同一服务器（封顶 30s）。
        if !manualClose, let ep {
            reconnectAttempt += 1
            let delay = min(30.0, Double(1 << min(reconnectAttempt, 5)))
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, !self.manualClose else { return }
                self._connect(ep)
            }
        }
    }

    private func silentClose() {
        // 静默失败：不再发送任何消息，直接关闭；协议错误不自动重连。
        SendspinLog.write("静默失败关闭")
        manualClose = true
        publishState(.closed, "协议错误，连接关闭")
        teardown(notify: false)
    }

    private func teardown(notify: Bool) {
        burstTimer?.cancel()
        burstTimer = nil
        handshakeTimer?.cancel()
        handshakeTimer = nil
        cancelPairingTimeout()
        audioEngine.stop()
        transport?.close()
        transport = nil
        handshake = nil
        sendCipher = nil
        recvCipher = nil
        reassembler.reset()
        encrypted = false
        remoteStatic = nil
        prologueClient = nil
        prologueServer = nil
        pendingT1 = nil
        timeBusy = false
        burstCount = 0
        pendingMeasurements.removeAll()
        burstsCompleted = 0
        pendingLTPSK = nil
        pairingIndex = 0
        if !notify {
            // 状态已由调用方发布。
        }
    }

    private func publishState(_ state: SendspinSessionState, _ text: String) {
        NSLog("[Sendspin] state=\(state.rawValue) \(text)")
        DispatchQueue.main.async {
            self.state = state
            self.statusText = text
        }
    }

    private func int64(_ value: Any?) -> Int64? {
        (value as? NSNumber)?.int64Value
    }

    private func int(_ value: Any?) -> Int {
        (value as? NSNumber)?.intValue ?? 0
    }

    private func nowUS() -> Int64 {
        let t = mach_absolute_time()
        return Int64(Double(t) * Double(timebase.numer) / Double(timebase.denom) / 1000)
    }
}
