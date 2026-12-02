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
    var effectCode: String = ""
    /// 对方状态序号（毫秒时间戳，单调递增）：用来丢弃迟到的旧包
    var seq: Int = 0
    var foundBy: String = "bonjour"   // bonjour / beacon / scan / manual
    var peerDeviceID: String = ""      // 对方的 deviceID，用来合并多网卡的同机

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
    /// 发现通道状态，面板上直接展示，省得盲猜
    @Published var bonjourServices: Int = 0
    @Published var scanning: Bool = false
    @Published var discoveryStatus: String = "尚未发现对端"


    /// 本机唯一标识：用来识别自己、避免把自己当对端
    let localID: String

    private weak var vm: LightingViewModel?
    private var browser: NetServiceBrowser?
    private var resolving: [NetService] = []
    private var timer: Timer?
    private var manualHosts: [String] = []
    private var suppressUntil = Date.distantPast
    /// 本次运行里已经自动建立过同步的对端，避免重复回推
    private var autoSynced: Set<String> = []
    private var localChangeSink: AnyCancellable?
    private var pushWork: DispatchWorkItem?
    /// 本机改动序号：毫秒时间戳，保证单调递增；对端只用它判断包的新旧
    /// 不参与 SwiftUI 订阅：序号是纯内部计数，走 @Published 会在后台线程触发
    /// objectWillChange，把 body 求值拉到非主线程上（曾导致栈溢出崩溃）
    private(set) var localSeq: Int = 0
    /// 每个对端最后接受的推送序号：迟到的旧包直接丢（否则会把刚改的参数盖回去）
    private var peerWriteSeq: [String: Int] = [:]
    private var started = false
    private var lastScanAt = Date.distantPast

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
            peers.append(LanPeer(id: "\(h):\(port)", name: h, host: h, port: port, manual: true, foundBy: "manual"))
        }
    }

    /// 调试用：把当前对端列表原样吐出来，排查「为什么重复/为什么发现不了」
    func debugJSON() -> String {
        let items: [[String: Any]] = peers.map {
            ["id": $0.id, "name": $0.name, "host": $0.host, "port": $0.port,
             "by": $0.foundBy, "manual": $0.manual, "reachable": $0.reachable,
             "v": $0.version]
        }
        let payload: [String: Any] = ["peers": items, "bonjour": bonjourServices, "status": discoveryStatus, "local": "\(localIP):\(localPort)"]
        return (try? JSONSerialization.data(withJSONObject: payload)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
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
            PerfProbe.shared.hit("lanpeer")
            self?.refreshAll()
        }
        LanBeacon.shared.onPeer = { [weak self] hello in
            self?.upsert(host: hello.host, port: hello.port, name: hello.name, foundBy: "beacon")
        }
        LanBeacon.shared.start(
            localID: localID,
            port: localPort,
            name: Host.current().localizedName ?? "AlienMAC",
            model: vm?.controller.model.name ?? "AlienMAC",
            version: AppInfo.shortVersion
        )
        discoveryStatus = "正在搜索 Bonjour 与广播…"
        refreshAll()
        // Bonjour 被路由器组播隔离时，兜底扫一遍网段
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.peers.allSatisfy({ !$0.reachable && !$0.manual }) else { return }
            self.scanSubnet()
        }
    }

    func stop() {
        LanBeacon.shared.stop()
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
        // 掉线很久的非手动对端直接清掉，避免扫描出来的旧地址越积越多
        let stale = peers.filter { !$0.manual && !$0.reachable && ($0.lastSeen.map { Date().timeIntervalSince($0) > 60 } ?? false) }
        if !stale.isEmpty {
            let ids = Set(stale.map { $0.id })
            peers.removeAll { ids.contains($0.id) }
            syncIDs.subtract(ids)
        }
        if peers.isEmpty, !scanning, Date().timeIntervalSince(lastScanAt) > 25 {
            discoveryStatus = "Bonjour 暂无结果，正在扫同网段…"
        }
    }

    /// 同网段扫描：只做 TCP 连接探测，命中后再拿 /api/state 核对身份
    func scanSubnet() {
        guard !scanning else { return }
        scanning = true
        lastScanAt = Date()
        let candidates = LanBeacon.scanCandidates()
        let ports = Array(Set([8899, localPort, 8900])).filter { $0 > 0 }
        discoveryStatus = "扫网段 \(candidates.count) 个地址…"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            var hits: [(String, Int)] = []
            let lock = NSLock()
            let group = DispatchGroup()
            let sem = DispatchSemaphore(value: 40)
            for host in candidates {
                for port in ports {
                    sem.wait()
                    group.enter()
                    DispatchQueue.global(qos: .utility).async {
                        defer { sem.signal(); group.leave() }
                        if LanBeacon.canConnect(host: host, port: port) {
                            lock.lock(); hits.append((host, port)); lock.unlock()
                        }
                    }
                }
            }
            group.wait()
            DispatchQueue.main.async {
                self.scanning = false
                if hits.isEmpty {
                    self.discoveryStatus = "网段没扫到对端：检查两台是否同一网段、对方是否允许局域网控制"
                } else {
                    self.discoveryStatus = "扫到 \(hits.count) 个可能的地址"
                    for (host, port) in hits {
                        self.upsert(host: host, port: port, name: host, foundBy: "scan")
                    }
                }
            }
        }
    }

    /// 广播 / 扫描 / Bonjour 共用：已有就刷新，没有就加进来再核对身份
    private func upsert(host: String, port: Int, name: String, foundBy: String) {
        // 端口 0 是广播里还没解析出端口的占位项，列出来只会变成一条假的「未接 AlienFX」
        guard port > 0, port < 65536, !host.isEmpty else { return }
        let id = "\(host):\(port)"
        // 本机自己的网卡地址（含 Wi‑Fi / USB 网卡 / 有线同时在线）一律不列成对端，
        // 否则一台机器会被自己数成几台，键鼠事件还会发回给自己
        if WebBridge.allIPv4s().contains(host) { return }
        if let idx = peers.firstIndex(where: { $0.host == host && $0.port == port }) {
            // 占位名（纯 IP）被真名替换，来源标记只升不降
            if peers[idx].name == host, name != host { peers[idx].name = name }
            if peers[idx].foundBy == "scan" { peers[idx].foundBy = foundBy }
            probe(peers[idx].id)
            return
        }
        // 兜底：极端情况下两边同时落库，落库后再按 host:port 去一次
        peers.removeAll { $0.host == host && $0.port == port }
        var peer = LanPeer(id: id, name: name, host: host, port: port, foundBy: foundBy)
        peer.id = id
        peers.append(peer)
        probe(id)
        if peers.count == 1 { discoveryStatus = "通过\(foundBy == "beacon" ? "广播" : foundBy == "scan" ? "网段扫描" : "Bonjour")发现 1 台" }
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
        updated.peerDeviceID = obj["deviceID"] as? String ?? updated.peerDeviceID
        updated.lastSeen = Date()
        let newBrightness = (obj["brightness"] as? NSNumber)?.intValue ?? 0
        let newEffect = obj["effect"] as? String ?? ""
        let newPrimary = obj["primary"] as? String ?? ""
        let newOff = obj["lightsOff"] as? Bool ?? false
        // 序号比上次见过的更旧 → 迟到的旧包，只刷新在线状态，不套用灯效
        let remoteSeq = (obj["seq"] as? NSNumber)?.intValue ?? 0
        let stale = remoteSeq > 0 && remoteSeq < peer.seq
        updated.seq = max(updated.seq, remoteSeq)
        let changed = newBrightness != peer.brightness || newEffect != peer.effectCode
        // 空对象 / 全零说明对方根本没插鼠标，不能当成「AW558 · DPI 0 · 0%」
        if let aw = obj["aw558"] as? [String: Any], !aw.isEmpty,
           ((aw["dpi"] as? [Int])?.first ?? 0) > 0 || (aw["brightness"] as? Int ?? 0) > 0 {
            let dpi = (aw["dpi"] as? [Int])?.first ?? 0
            let bright = aw["brightness"] as? Int ?? 0
            let name = aw["name"] as? String ?? "AW558"
            let shortName = name.uppercased().contains("AW558") ? "AW558" : name
            updated.aw558Summary = "\(shortName) · DPI \(dpi) · \(bright)%"
        } else {
            updated.aw558Summary = ""
        }
        updated.brightness = newBrightness
        updated.effectName = obj["effectName"] as? String ?? ""
        updated.primary = newPrimary
        updated.lightsOff = newOff
        updated.effectCode = newEffect

        // 同一台机器可能同时有 Wi‑Fi 和有线两个 IP：按 deviceID 合并，只留一条；
        // 被合并那条如果开了跟随同步，把标记转到保留下来的这条上
        if !updated.peerDeviceID.isEmpty {
            let dupes = peers.filter { $0.peerDeviceID == updated.peerDeviceID && $0.id != id }
            for dup in dupes where syncIDs.contains(dup.id) {
                syncIDs.remove(dup.id)
                syncIDs.insert(id)
            }
            peers.removeAll { $0.peerDeviceID == updated.peerDeviceID && $0.id != id }
        }
        // 合并后重新定位，别用已经失效的下标
        guard let live = peers.firstIndex(where: { $0.id == id }) else { return }
        peers[live] = updated

        // 发现即建立双向同步：第一次探到对端就自动跟随，并把本机状态推过去，
        // 之后两边任一改动都会互相跟随，不需要再点按钮。
        if !autoSynced.contains(id), !updated.paused, accepting {
            autoSynced.insert(id)
            if !syncIDs.contains(id) {
                syncIDs.insert(id)
                if updated.aw558Summary.isEmpty {
                    lastMessage = "已与 \(updated.name) 自动双向同步"
                }
            }
            pushLocal(to: updated)
        }

        // 跟随状态：对方变了就把变化落到本机
        if syncIDs.contains(id), Date() > suppressUntil, !stale,
           changed || newPrimary != peer.primary || newOff != peer.lightsOff {
            applyRemote(obj, to: updated, manualPull: false, seq: remoteSeq)
        }
    }


    // MARK: 应用远端的灯效

    private func applyRemote(_ obj: [String: Any], to peer: LanPeer, manualPull: Bool, seq: Int = 0) {
        guard let vm else { return }
        suppressUntil = Date().addingTimeInterval(2.0)
        // 跟随了对方的改动后，本机序号至少追上对方，避免自己的回声被对方当成新包
        if seq > localSeq { localSeq = seq }
        var action: [String: Any] = ["type": "sync"]
        if let code = obj["effect"] as? String { action["effect"] = code }
        if let hex = obj["primary"] as? String { action["primary"] = hex }
        if let b = obj["brightness"] as? NSNumber { action["brightness"] = b.intValue }
        if let t = obj["tempo"] as? NSNumber { action["tempo"] = t.intValue }
        if let off = obj["lightsOff"] as? Bool { action["lightsOff"] = off }
        if let aw = obj["aw558"] as? [String: Any] { action["aw558"] = aw }
        vm.handleWebAction(action)
        lastMessage = manualPull ? "已拉取 \(peer.name) 的灯效" : "已跟随 \(peer.name) 的改动"
    }

    // MARK: 推送本机

    /// 收到对端 POST /api/peer 时判断新旧：比本机当前状态（或该对端上次推来的）更旧就丢
    func shouldAcceptPeerWrite(from id: String, seq: Int) -> Bool {
        guard seq > 0 else { return true }          // 旧版本没带序号，照旧放行
        if let last = peerWriteSeq[id], seq <= last { return false }
        let floorSeq = max(localSeq, peerWriteSeq[id] ?? 0)
        if floorSeq > 0, seq <= floorSeq { return false }
        peerWriteSeq[id] = seq
        if seq > localSeq { localSeq = seq }
        return true
    }

    /// 毫秒时间戳做序号，同一毫秒内连点也保证严格递增
    private func nextLocalSeq() -> Int {
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        localSeq = max(localSeq + 1, ms)
        return localSeq
    }

    private func localActionBody(_ vm: LightingViewModel) -> [String: Any]? {
        let snap = vm.webSnapshot()
        // 每次推送带一个新的序号：对方只接受比它见过的更新的那份
        let stamp = nextLocalSeq()
        var body: [String: Any] = [
            "type": "sync",
            "deviceID": localID,
            "seq": stamp,
            "ts": Int(Date().timeIntervalSince1970 * 1000),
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
        // 只解析自家服务，别把打印机、NAS 之类的 _http 全拉进来
        guard service.name.hasPrefix("AlienMAC") || service.name.hasPrefix("MacBook") || service.name.hasPrefix("iMac") else { return }
        bonjourServices = resolving.count + 1
        discoveryStatus = "Bonjour 发现 \(bonjourServices) 个服务，正在解析…"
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
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.upsert(host: host, port: sender.port,
                        name: sender.name.replacingOccurrences(of: ".local", with: ""),
                        foundBy: "bonjour")
        }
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
