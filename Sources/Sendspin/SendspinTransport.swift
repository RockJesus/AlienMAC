//
//  SendspinTransport.swift
//  AlienMAC
//
//  mDNS 服务器发现（client-initiated）与 WebSocket 明文通道封装。
//  发现服务：_sendspin-server._tcp.local.，path 取自 TXT 记录。
//

import Foundation
import Network

/// 发现到的一台 Sendspin 服务器。
struct SendspinEndpoint: Identifiable, Equatable {
    var id: String { "\(host):\(port)" }
    var name: String
    var host: String
    var port: UInt16
    var path: String

    var wsURL: URL? {
        var comp = URLComponents()
        comp.scheme = "ws"
        comp.host = host
        comp.port = Int(port)
        comp.path = path.isEmpty ? SendspinBasics.serverPath : path
        return comp.url
    }

    /// 解析手动输入：支持 `host`、`host:port`、`ws://host:port/path`。
    static func parse(_ input: String) -> SendspinEndpoint? {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        for prefix in ["wss://", "ws://", "https://", "http://"] {
            if s.lowercased().hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        var path = SendspinBasics.serverPath
        if let slash = s.firstIndex(of: "/") {
            let candidate = String(s[slash...])
            if candidate.count > 1 { path = candidate }
            s = String(s[..<slash])
        }
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        guard let host = parts.first, !host.isEmpty else { return nil }
        var port = SendspinBasics.serverDefaultPort
        if parts.count >= 2, let p = UInt16(parts[1]), p > 0 { port = p }
        return SendspinEndpoint(name: String(host), host: String(host), port: port, path: path)
    }
}

/// Bonjour 浏览局域网内的 Sendspin 服务器。
final class SendspinDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate, ObservableObject {

    @Published var endpoints: [SendspinEndpoint] = []
    @Published var isSearching = false

    private let browser = NetServiceBrowser()
    private var resolving: [NetService] = []

    func start() {
        stop()
        // NetServiceBrowser 必须在主线程（带 RunLoop）调度，后台 queue 无 RunLoop 会导致 delegate 不回调。
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.browser.delegate = self
            self.browser.searchForServices(ofType: "_sendspin-server._tcp.", inDomain: "local.")
            self.isSearching = true
        }
    }

    func stop() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.browser.stop()
            self.resolving.removeAll()
            self.isSearching = false
        }
    }

    // MARK: - NetServiceBrowserDelegate

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        NSLog("[Sendspin] 发现服务: \(service.name)")
        service.delegate = self
        resolving.append(service)
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        NSLog("[Sendspin] 移除服务: \(service.name)")
        resolving.removeAll { $0.name == service.name }
        DispatchQueue.main.async { [weak self] in
            self?.endpoints.removeAll { $0.name == service.name }
        }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let host = Self.ipv4(from: sender.addresses), sender.port > 0 else {
            NSLog("[Sendspin] 解析失败（无 IPv4 地址）: \(sender.name)")
            return
        }
        let txt = Self.parseTXTRecord(sender.txtRecordData())
        let endpoint = SendspinEndpoint(
            name: txt["name"] ?? sender.name,
            host: host,
            port: UInt16(sender.port),
            path: txt["path"] ?? SendspinBasics.serverPath)
        NSLog("[Sendspin] 解析成功: \(endpoint.host):\(endpoint.port) \(endpoint.path)")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.endpoints.removeAll { $0.id == endpoint.id }
            self.endpoints.append(endpoint)
        }
    }

    // MARK: - 工具

    static func parseTXTRecord(_ data: Data?) -> [String: String] {
        guard let data else { return [:] }
        var dict: [String: String] = [:]
        var idx = 0
        while idx < data.count {
            let len = Int(data[idx]); idx += 1
            guard idx + len <= data.count else { break }
            let pair = data.subdata(in: idx..<idx + len)
            idx += len
            if let s = String(data: pair, encoding: .utf8), let eq = s.firstIndex(of: "=") {
                dict[String(s[..<eq])] = String(s[s.index(after: eq)...])
            }
        }
        return dict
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
                if result == 0 { return String(cString: hostname) }
            }
        }
        return nil
    }
}

/// WebSocket 明文通道：收发 Sendspin 消息；Noise 加解密由上层编排层接入。
final class SendspinTransport {

    enum TransportError: Error {
        case invalidURL
        case disconnected
    }

    var onMessage: ((SendspinMessage, Data) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onClose: ((Error?) -> Void)?

    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var receiveLoop: Task<Void, Never>?
    private var isClosed = false

    func connect(to endpoint: SendspinEndpoint) throws {
        guard let url = endpoint.wsURL else { throw TransportError.invalidURL }
        SendspinLog.write("WS 连接 \(url.absoluteString)")
        let session = URLSession(configuration: .default)
        self.session = session
        let task = session.webSocketTask(with: url)
        self.task = task
        isClosed = false
        task.resume()
        startReceiveLoop()
    }

    /// 发送明文 JSON 消息；返回线上原始字节（供 prologue 留存）。
    @discardableResult
    func sendJSON(type: String, payload: [String: Any]) -> Data? {
        guard let data = SendspinMessage.encode(type: type, payload: payload) else { return nil }
        sendText(data)
        return data
    }

    func sendText(_ data: Data) {
        task?.send(.string(String(data: data, encoding: .utf8) ?? "")) { [weak self] error in
            if let error { self?.onClose?(error) }
        }
    }

    /// 加密通道：直接发送 Noise 密文帧（不再叠加类型前缀）。
    func sendRawBinary(_ data: Data) {
        task?.send(.data(data)) { [weak self] error in
            if let error { self?.onClose?(error) }
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        receiveLoop?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session = nil
    }

    // MARK: - 接收循环

    private func startReceiveLoop() {
        receiveLoop = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, let task = self.task {
                do {
                    let message = try await task.receive()
                    switch message {
                    case .string(let text):
                        if let data = text.data(using: .utf8),
                           let msg = SendspinMessage.decode(data) {
                            self.onMessage?(msg, data)
                        }
                    case .data(let data):
                        SendspinLog.write("收到二进制帧 \(data.count)B")
                        self.onBinary?(data)
                    @unknown default:
                        break
                    }
                } catch {
                    let ns = error as NSError
                    SendspinLog.write("接收循环错误: \(error.localizedDescription) [code=\(ns.code) domain=\(ns.domain)]")
                    self.onClose?(error)
                    return
                }
            }
        }
    }
}
