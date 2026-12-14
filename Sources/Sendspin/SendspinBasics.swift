//
//  SendspinBasics.swift
//  AlienMAC
//
//  Sendspin 协议基础：常量、base64url / base32 编解码、PSK 标识与字节序辅助。
//  规范：https://github.com/Sendspin/spec
//

import Foundation
import CryptoKit
import Darwin
#if canImport(ifaddrs)
#endif
#if canImport(netif)
#endif

enum SendspinBasics {

    /// 协商的 Noise 密码套件（首版仅 ChaChaPoly；AES-GCM 二期）。
    static let suiteChaCha = "25519_ChaChaPoly_SHA256"

    /// 首版角色：网络扬声器（player@v1）。
    static let playerRole = "player@v1"

    /// 发现服务名（client-initiated 浏览）。
    static let serverServiceType = "_sendspin-server._tcp.local."
    static let serverDefaultPort: UInt16 = 8927
    static let serverPath = "/sendspin"

    /// Sentinel PSK：SHA-256("sendspin-sentinel-psk-v1")，无候选 PSK 匹配时兜底。
    static let sentinelPSK: Data = {
        let label = "sendspin-sentinel-psk-v1".data(using: .utf8)!
        return Data(SHA256.hash(data: label).withUnsafeBytes { Data($0) })
    }()

    /// 公布的 Sentinel psk_id（base64url）。
    static let sentinelPSKID = "GFsV9tLaSQm9HcFWpKsgYQOr7wFTvNUtkmFwuVz3zoo"

    // MARK: - base64url（无填充）

    static func base64urlEncode(_ data: Data) -> String {
        var s = data.base64EncodedString()
        s = s.replacingOccurrences(of: "+", with: "-")
        s = s.replacingOccurrences(of: "/", with: "_")
        return s.replacingOccurrences(of: "=", with: "")
    }

    static func base64urlDecode(_ string: String) -> Data? {
        var s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: "-", with: "+")
        s = s.replacingOccurrences(of: "_", with: "/")
        let pad = String(repeating: "=", count: (4 - s.count % 4) % 4)
        s += pad
        return Data(base64Encoded: s)
    }

    // MARK: - PSK 标识

    /// psk_id = base64url(SHA-256("sendspin-psk-id-v1" || PSK))
    static func pskID(of psk: Data) -> String {
        var h = SHA256()
        h.update(data: "sendspin-psk-id-v1".data(using: .utf8)!)
        h.update(data: psk)
        let digest = h.finalize()
        return base64urlEncode(Data(digest))
    }

    // MARK: - base32（RFC 4648），配对 token 用

    private static let base32Alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"

    static func base32Encode(_ data: Data) -> String {
        var output = ""
        var buffer: UInt32 = 0
        var bits = 0
        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                let index = Int((buffer >> bits) & 0x1F)
                output.append(base32Alphabet[base32Alphabet.index(base32Alphabet.startIndex, offsetBy: index)])
            }
        }
        if bits > 0 {
            let index = Int((buffer << (5 - bits)) & 0x1F)
            output.append(base32Alphabet[base32Alphabet.index(base32Alphabet.startIndex, offsetBy: index)])
        }
        return output
    }

    static func base32Decode(_ string: String) -> Data? {
        var output = Data()
        var buffer: UInt32 = 0
        var bits = 0
        for ch in string.uppercased() {
            if ch == "=" { continue }
            guard let idx = base32Alphabet.firstIndex(of: ch) else { return nil }
            let value = UInt32(base32Alphabet.distance(from: base32Alphabet.startIndex, to: idx))
            buffer = (buffer << 5) | value
            bits += 5
            if bits >= 8 {
                bits -= 8
                output.append(UInt8((buffer >> bits) & 0xFF))
            }
        }
        return output
    }

    /// 配对 token v0：payload = client_key(32B) || pairing_psk(32B)，共 64 字节。
    /// 编码：base32 → 去填充 → 每个 `2` 转 `9`，前缀 `SP:0`。
    static func pairingToken(clientKey: Data, pairingPSK: Data) -> String {
        var payload = Data()
        payload.append(clientKey)
        payload.append(pairingPSK)
        var body = base32Encode(payload)
        body = body.replacingOccurrences(of: "2", with: "9")
        return "SP:0" + body
    }

    /// 宽松解码配对 token；返回 (clientKey, pairingPSK)，版本须为 0。
    static func decodePairingToken(_ token: String) -> (clientKey: Data, pairingPSK: Data)? {
        var s = token.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if s.hasPrefix("SP:") { s.removeFirst(3) }
        guard let versionChar = s.first, versionChar == "0" else { return nil }
        s.removeFirst()
        s = s.replacingOccurrences(of: "9", with: "2")
        // 补填充到 8 的倍数
        let pad = String(repeating: "=", count: (8 - s.count % 8) % 8)
        s += pad
        guard let payload = base32Decode(s), payload.count >= 64 else { return nil }
        return (clientKey: payload.prefix(32), pairingPSK: payload.subdata(in: 32..<64))
    }

    // MARK: - 本机硬件 MAC（hello device_info.mac_address）

    /// 取首个处于 UP 状态的物理以太网接口（en 序列，优先 en0）的 MAC，
    /// 返回小写冒号分隔形式（spec：`aa:bb:cc:dd:ee:ff`）。
    /// 跳过 loopback/awdl/llw/utun/gif/stf 等非物理链路。
    static func primaryHardwareMAC() -> String? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return nil }
        defer { freeifaddrs(addrs) }

        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = ptr?.pointee {
            let name = String(cString: ifa.ifa_name)
            if name.hasPrefix("en"), (ifa.ifa_flags & UInt32(IFF_UP)) != 0,
               let mac = linkLayerMAC(ifa: ifa) {
                if name == "en0" { return mac }
                if fallback == nil { fallback = mac }
            }
            ptr = ifa.ifa_next
        }
        return fallback
    }

    private static func linkLayerMAC(ifa: ifaddrs) -> String? {
        guard let sa = ifa.ifa_addr?.withMemoryRebound(to: sockaddr_dl.self, capacity: 1, { $0 }) else { return nil }
        let dl = sa.pointee
        guard dl.sdl_family == AF_LINK, dl.sdl_alen == 6 else { return nil }
        // sockaddr_dl 头部 8 字节（len/family/index/type/nlen/alen/slen），
        // sdl_data 先放接口名（长度 sdl_nlen），MAC 紧跟其后。
        let base = UnsafeRawPointer(sa)
        let dataOff = 8 + Int(dl.sdl_nlen)
        var bytes: [UInt8] = []
        for i in 0..<6 { bytes.append(base.load(fromByteOffset: dataOff + i, as: UInt8.self)) }
        return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    // MARK: - 大端字节序

    static func writeBE64(_ value: Int64, into out: inout Data) {
        var v = value.bigEndian
        withUnsafeBytes(of: &v) { out.append(contentsOf: $0) }
    }

    static func writeBE32(_ value: UInt32, into out: inout Data) {
        var v = value.bigEndian
        withUnsafeBytes(of: &v) { out.append(contentsOf: $0) }
    }

    static func readBE64(_ data: Data, at offset: Int) -> Int64? {
        guard data.count >= offset + 8 else { return nil }
        return data.withUnsafeBytes { raw -> Int64? in
            guard raw.count >= offset + 8 else { return nil }
            var v: UInt64 = 0
            for i in 0..<8 { v = (v << 8) | UInt64(raw[offset + i]) }
            return Int64(bitPattern: v)
        }
    }

    static func readBE32(_ data: Data, at offset: Int) -> UInt32? {
        guard data.count >= offset + 4 else { return nil }
        return data.withUnsafeBytes { raw -> UInt32? in
            guard raw.count >= offset + 4 else { return nil }
            var v: UInt32 = 0
            for i in 0..<4 { v = (v << 8) | UInt32(raw[offset + i]) }
            return v
        }
    }
}
