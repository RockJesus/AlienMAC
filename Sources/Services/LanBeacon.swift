//
//  LanBeacon.swift
//  AlienMAC
//
//  Bonjour 之外的兜底发现：UDP 广播心跳 + 同网段端口扫描。
//  有些路由器/AP 隔离了组播，或者 macOS 本地网络权限没放开时，
//  mDNS 会静默失败，这两条路能把对端捞回来。
//

import Foundation
import Darwin

final class LanBeacon {

    static let shared = LanBeacon()

    struct Hello {
        let host: String
        let port: Int
        let name: String
        let model: String
    }

    private let queue = DispatchQueue(label: "com.alienmac.lan.beacon")
    private var sock: Int32 = -1
    private var source: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var payload: [String: Any] = [:]
    private var localID: String = ""

    var onPeer: ((Hello) -> Void)?

    private init() {}

    // MARK: 生命周期

    func start(localID: String, port: Int, name: String, model: String, version: String) {
        self.localID = localID
        payload = ["id": localID, "name": name, "port": port, "model": model, "version": version]
        guard sock < 0 else { return }

        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(LanBeacon.port).bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            close(fd)
            return
        }
        sock = fd

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.drain() }
        src.resume()
        source = src

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 3.0)
        t.setEventHandler { [weak self] in self?.announce() }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel(); timer = nil
        source?.cancel(); source = nil
        if sock >= 0 { close(sock); sock = -1 }
    }

    // MARK: 发

    private func announce() {
        guard sock >= 0, let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        var targets = ["255.255.255.255"]
        if let b = LanBeacon.broadcastAddress() { targets.append(b) }
        for host in targets {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(LanBeacon.port).bigEndian
            addr.sin_addr.s_addr = inet_addr(host)
            _ = data.withUnsafeBytes { raw in
                withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(sock, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    // MARK: 收

    private func drain() {
        guard sock >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 2048)
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(sock, &buffer, buffer.count, 0, $0, &len)
            }
        }
        guard n > 0 else { return }
        let data = Data(buffer.prefix(n))
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = obj["id"] as? String, id != localID else { return }
        var hostC = addr.sin_addr
        var hostBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &hostC, &hostBuf, UInt32(INET_ADDRSTRLEN))
        let host = String(cString: hostBuf)
        guard !host.isEmpty, !host.hasPrefix("127.") else { return }
        let hello = Hello(
            host: host,
            port: obj["port"] as? Int ?? LanBeacon.defaultPort,
            name: obj["name"] as? String ?? host,
            model: obj["model"] as? String ?? ""
        )
        DispatchQueue.main.async { [weak self] in self?.onPeer?(hello) }
    }

    // MARK: 地址计算

    static let port: UInt16 = 8898
    static let defaultPort = 8899

    /// 按 en0/en1 的掩码算定向广播地址，避免只发 255.255.255.255 被某些 AP 丢弃
    static func broadcastAddress() -> String? {
        guard let ip = WebBridge.lanIPv4(), let mask = netmask(for: ip) else { return nil }
        let ipN = ipv4ToInt(ip)
        let maskN = ipv4ToInt(mask)
        guard ipN != 0, maskN != 0 else { return nil }
        let bcast = (ipN | ~maskN) & 0xFFFFFFFF
        return intToIPv4(bcast)
    }

    static func netmask(for ip: String) -> String? {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
        defer { freeifaddrs(pointer) }
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let item = current {
            defer { current = item.pointee.ifa_next }
            guard let addr = item.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  let maskPtr = item.pointee.ifa_netmask else { continue }
            var host = [CChar](repeating: 0, count: 64)
            getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            if String(cString: host) == ip {
                var m = [CChar](repeating: 0, count: 64)
                getnameinfo(maskPtr, socklen_t(maskPtr.pointee.sa_len), &m, socklen_t(m.count), nil, 0, NI_NUMERICHOST)
                return String(cString: m)
            }
        }
        return nil
    }

    private static func ipv4ToInt(_ s: String) -> UInt32 {
        var a = in_addr()
        inet_aton(s, &a)
        return UInt32(bigEndian: a.s_addr)
    }

    private static func intToIPv4(_ v: UInt32) -> String {
        var a = in_addr(s_addr: v.bigEndian)
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &a, &buf, UInt32(INET_ADDRSTRLEN))
        return String(cString: buf)
    }

    /// 同网段扫描候选地址（默认只扫本机所在 /24）
    static func scanCandidates() -> [String] {
        guard let ip = WebBridge.lanIPv4() else { return [] }
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return [] }
        return (1...254).compactMap { last -> String? in
            guard last != parts[3] else { return nil }
            return "\(parts[0]).\(parts[1]).\(parts[2]).\(last)"
        }
    }

    /// TCP 端口是否可连（非阻塞 connect + 短超时，不产生 HTTP 请求）
    static func canConnect(host: String, port: Int, timeout: TimeInterval = 0.18) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var flags = fcntl(fd, F_GETFL, 0)
        flags |= O_NONBLOCK
        _ = fcntl(fd, F_SETFL, flags)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        inet_aton(host, &addr.sin_addr)
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ms = Int32(timeout * 1000)
        guard poll(&pfd, 1, ms) > 0 else { return false }
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
        return err == 0
    }
}
