//
//  LanPeerService.swift
//  AlienMAC
//
//  局域网互控：同一网段里两台装了 AlienMAC 的机器互相发现、互改灯效、双向同步
//  - Bonjour 自动发现（WebBridge 广播 _http._tcp / AlienMAC）
//  - 轮询对方 /api/state，读对方的机型、亮度、效果、颜色
//  - 推送到对方 /api/peer（对方可一键拒绝被控）
//  - 双向同步：跟随的机器本机改动会推过去，对方改动也会落回本机（带回声抑制）
//

import Foundation
import Combine
import AppKit
import Network

// MARK: - 对端模型

struct LanPeer: Identifiable, Equatable {
    var id: String              // host:port
    var name: String            // 对方机器名
    var host: String            // 解析出的 IP
    var port: Int
    var modelName: String = ""  // 对方的 AlienFX 机型（无则「未接 AlienFX」）
    var connected: Bool = false
    var hardware: Bool = false
    var brightness: Int = 0
    var effectName: String = ""
    var primary: String = ""
    var lightsOff: Bool = false
    var version: String = ""
    var lastSeen: Date?
    var manual: Bool = false
    var paused: Bool = false    // 对方拒绝被控
    var aw558Summary: String = ""

    var reachable: Bool {
        guard let lastSeen else { return false }
        return Date().timeIntervalSince(lastSeen) < 6
    }
}

// MARK: - 服务

final class LanPeerService: NSObject, ObservableObject {

    static let shared = LanPeerService()

    @Published private(set) var peers: [LanPeer] = []
    /// 允许同网段其它 AlienMAC 改本机
    @Published var accepting: Bool = UserDefaults.standard.object(forKey: "AlienMAC.lan.accepting") as? Bool ?? true {
        didSet { UserDefaults.standard.set(accepting, forKey: "AlienMAC.lan.accepting") }
    }
    /// 双向同步的对端 id 集合
    @Published var syncIDs: Set<String> = [] {
        didSet { UserDefaults.standard.set(Array(syncIDs), forKey: "AlienMAC.lan.syncIDs") }
    }
    @Published private(set) var localIP: String = WebBridge.lanIPv4() ?? "127.0.0.1"
    @Published private(set) var localPort: Int = 0
    @Published var lastMessage: String = ""

    /// 本机唯一标识：用来识别自己、避免把自己当对端
    let localID: String

    private weak var vm: LightingViewModel?
    private var browser: NetServiceBrowser?
    private var resolving: [NetService] = []
    private var timer: Timer?
    private var manualHosts: [String] = []
    private var suppressUntil = Date.distantPast
    private var localChangeSink: AnyCancellable?
    private var pushWork: DispatchWorkItem?
    private var started = false

    private override init() {
        if let saved = UserDefaults.standard.string(forKey: "AlienMAC.lan.deviceID") {
            localID = saved
        } else {
            let fresh = UUID().uuidString
            UserDefaults.standard.set(fresh, forKey: "AlienMAC.lan.deviceID")
            localID = fresh
        }
        super.init()
        manualHosts = UserDefaults.standard.stringArray(forKey: "AlienMAC.lan.manual") ?? []
        if let saved = UserDefaults.standard.stringArray(forKey: "AlienMAC.lan.syncIDs") {
            syncIDs = Set(saved)
        }
        for host in manualHosts {
            let parts = host.split(separator: ":")
            let port = Int(parts.count > 1 ? String(parts[1]) : "") ?? 8899
            let h = String(parts[0])
            peers.append(LanPeer(id: "\(h):\(port)", name: h, host: h, port: port, manual: true))
        }
    }

    // MARK: 生命周期

    func bind(_ vm: LightingViewModel) {
        self.vm = vm
        localChangeSink = vm.objectWillChange.sink { [weak self] _ in
            self?.schedulePushLocal()
        }
        start()
    }

    func start() {
        guard !started else { return }
        started = true
        localPort = Int(WebBridge.shared.currentPort)
        browser = NetServiceBrowser()
        browser?.delegate = self
        browser?.searchForServices(ofType: "_http._tcp.", inDomain: "local.")
        timer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            self?.refreshAll()
        }
        refreshAll()
    }

    func stop() {
        browser?.stop()
        browser = nil
        timer?.invalidate()
        timer = nil
        started = false
    }

    // MARK: 对外动作

    func addManual(host: String, port: Int) {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { return }
        let id = "\(h):\(port)"
        guard !peers.contains(where: { $0.id == id }) else { return }
        peers.append(LanPeer(id: id, name: h, host: h, port: port, manual: true))
        manualHosts.append(id)
        UserDefaults.standard.set(manualHosts, forKey: "AlienMAC.lan.manual")
        probe(id)
    }

    func remove(_ peer: LanPeer) {
        peers.removeAll { $0.id == peer.id }
        manualHosts.removeAll { $0 == peer.id }
        UserDefaults.standard.set(manualHosts, forKey: "AlienMAC.lan.manual")
        syncIDs.remove(peer.id)
    }

    func toggleSync(_ peer: LanPeer) {
        if syncIDs.contains(peer.id) {
            syncIDs.remove(peer.id)
            lastMessage = "已停止与 \(peer.name) 的双向同步"
        } else {
            syncIDs.insert(peer.id)
            lastMessage = "已开始与 \(peer.name) 双向同步"
            pushLocal(to: peer)
        }
    }

    /// 把本机当前灯效推送到对端
    func pushLocal(to peer: LanPeer) {
        guard let vm, let body = localActionBody(vm) else { return }
        send(body, to: peer.id)
        lastMessage = "已推送本机灯效 → \(peer.name)"
    }

    /// 从对端拉取一次
    func pullRemote(_ peer: LanPeer) {
        guard let vm else { return }
        guard let url = URL(string: "http://\(peer.host):\(peer.port)/api/state") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let data,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            DispatchQueue.main.async {
                self?.applyRemote(obj, to: peer, manualPull: true)
                vm.controller.log("已从 \(peer.name) 拉取灯效")
            }
        }.resume()
    }

    // MARK: 发现

    private func probe(_ id: String) {
        guard let peer = peers.first(where: { $0.id == id }),
              let url = URL(string: "http://\(peer.host):\(peer.port)/api/state") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.5
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            guard let self else { return }
            let http = resp as? HTTPURLResponse
            guard http?.statusCode == 200,
                  let data,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let deviceID = obj["deviceID"] as? String else {
                DispatchQueue.main.async { self.markOffline(id) }
                return
            }
            guard deviceID != self.localID else {
                DispatchQueue.main.async { self.peers.removeAll { $0.id == id } }
                return
            }
            DispatchQueue.main.async { self.ingest(obj, id: id) }
        }.resume()
    }

    private func refreshAll() {
        localIP = WebBridge.lanIPv4() ?? localIP
        if localPort == 0 { localPort = Int(WebBridge.shared.currentPort) }
        for peer in peers { probe(peer.id) }
    }

    private func markOffline(_ id: String) {
        guard let idx = peers.firstIndex(where: { $0.id == id }) else { return }
        // 保留旧信息，只让 reachable 自然失效
        peers[idx].lastSeen = peers[idx].lastSeen
    }

    private func ingest(_ obj: [String: Any], id: String) {
        guard let idx = peers.firstIndex(where: { $0.id == id }) else { return }
        let peer = peers[idx]
        var updated = peer
        updated.name = (obj["hostName"] as? String)?.replacingOccurrences(of: ".local", with: "") ?? peer.name
        updated.modelName = obj["modelName"] as? String ?? ""
        updated.connected = obj["connected"] as? Bool ?? false
        updated.hardware = obj["hardware"] as? Bool ?? false
        updated.version = obj["version"] as? String ?? ""
        updated.lastSeen = Date()
        let newBrightness = (obj["brightness"] as? NSNumber)?.intValue ?? 0
        let newEffect = obj["effect"] as? String ?? ""
        let newPrimary = obj["primary"] as? String ?? ""
        let newOff = obj["lightsOff"] as? Bool ?? false
        let changed = newBrightness != peer.brightness || newEffect != (obj["effect"] as? String ?? "")
        if let aw = obj["aw558"] as? [String: Any] {
            let dpi = (aw["dpi"] as? [Int])?.first ?? 0
            let bright = aw["brightness"] as? Int ?? 0
            let name = aw["name"] as? String ?? "AW558"
            updated.aw558Summary = "\(name) · DPI \(dpi) · 亮度 \(bright)%"
        } else {
            updated.aw558Summary = ""
        }
        peers[idx] = updated
        // 跟随状态：对方变了就把变化落到本机
        if syncIDs.contains(id), Date() > suppressUntil,
           changed || newPrimary != peer.primary || newOff != peer.lightsOff {
            applyRemote(obj, to: updated, manualPull: false)
        }
        peers[idx].brightness = newBrightness
        peers[idx].effectName = obj["effectName"] as? String ?? ""
        peers[idx].primary = newPrimary
        peers[idx].lightsOff = newOff
    }

    // MARK: 应用远端的灯效

    private func applyRemote(_ obj: [String: Any], to peer: LanPeer, manualPull: Bool) {
        guard let vm else { return }
        suppressUntil = Date().addingTimeInterval(2.0)
        var action: [String: Any] = ["type": "sync"]
        if let code = obj["effect"] as? String { action["effect"] = code }
        if let hex = obj["primary"] as? String { action["primary"] = hex }
        if let b = obj["brightness"] as? NSNumber { action["brightness"] = b.intValue }
        if let t = obj["tempo"] as? NSNumber { action["tempo"] = t.intValue }
        if let off = obj["lightsOff"] as? Bool { action["lightsOff"] = off }
        vm.handleWebAction(action)
        lastMessage = manualPull ? "已拉取 \(peer.name) 的灯效" : "已跟随 \(peer.name) 的改动"
    }

    // MARK: 推送本机

    private func localActionBody(_ vm: LightingViewModel) -> [String: Any]? {
        let snap = vm.webSnapshot()
        var body: [String: Any] = [
            "type": "sync",
            "effect": snap["effect"] as? String ?? "",
            "primary": snap["primary"] as? String ?? "",
            "brightness": snap["brightness"] as? Int ?? 100,
            "tempo": snap["tempo"] as? Int ?? 1000,
            "lightsOff": snap["lightsOff"] as? Bool ?? false
        ]
        if let aw = AW558Sync.shared.payload() { body["aw558"] = aw }
        return body
    }

    /// 本机改动后，稍等 0.6 秒合并，再推给所有跟随的对端
    private func schedulePushLocal() {
        guard Date() > suppressUntil else { return }
        pushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let vm = self.vm else { return }
            guard let body = self.localActionBody(vm) else { return }
            let targets = self.peers.filter { self.syncIDs.contains($0.id) && $0.reachable }
            guard !targets.isEmpty else { return }
            for peer in targets { self.send(body, to: peer.id) }
        }
        pushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func send(_ body: [String: Any], to id: String) {
        guard let peer = peers.first(where: { $0.id == id }),
              let url = URL(string: "http://\(peer.host):\(peer.port)/api/peer") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 3
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(localID, forHTTPHeaderField: "X-AlienMAC-Device")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [])
        URLSession.shared.dataTask(with: req) { [weak self] _, resp, _ in
            guard let self, (resp as? HTTPURLResponse)?.statusCode == 403 else { return }
            DispatchQueue.main.async {
                self.lastMessage = "\(peer.name) 关闭了局域网控制，推送被拒绝"
                if let idx = self.peers.firstIndex(where: { $0.id == id }) {
                    self.peers[idx].paused = true
                }
            }
        }.resume()
    }
}

// MARK: - Bonjour

extension LanPeerService: NetServiceBrowserDelegate, NetServiceDelegate {

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard service.type.contains("_http") else { return }
        service.delegate = self
        resolving.append(service)
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        resolving.removeAll { $0.name == service.name }
        if let known = peers.first(where: { $0.name == service.name && !$0.manual }) {
            peers.removeAll { $0.id == known.id }
        }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let host = Self.ipv4(from: sender.addresses), sender.port > 0 else { return }
        let id = "\(host):\(sender.port)"
        if id == "\(localIP):\(localPort)" { return }
        if peers.contains(where: { $0.id == id }) {
            probe(id)
            return
        }
        peers.append(LanPeer(id: id, name: sender.name.replacingOccurrences(of: ".local", with: ""), host: host, port: sender.port))
        probe(id)
    }

    private static func ipv4(from addresses: [Data]?) -> String? {
        guard let addresses else { return nil }
        for data in addresses {
            let family: UInt8 = data.withUnsafeBytes { $0.load(as: UInt8.self) }
            if family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = data.withUnsafeBytes { ptr -> Int32 in
                    let sock = ptr.bindMemory(to: sockaddr.self).baseAddress!
                    return getnameinfo(sock, socklen_t(data.count),
                                       &hostname, socklen_t(hostname.count),
                                       nil, 0, NI_NUMERICHOST)
                }
                if result == 0 {
                    return String(cString: hostname)
                }
            }
        }
        return nil
    }
}
