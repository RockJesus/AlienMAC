//
//  SendspinIdentity.swift
//  AlienMAC
//
//  本机 Sendspin 身份：X25519 静态密钥对、pairing PSK、长期 PSK 配对记录（LRU）。
//  敏感材料落 SecretStore（secrets.json，0600）。
//

import Foundation
import CryptoKit

final class SendspinIdentity {

    static let shared = SendspinIdentity()

    private enum Key {
        static let privateKey = "sendspin.privateKey"
        static let pairingPSK = "sendspin.pairingPSK"
        static let records = "sendspin.records"
    }

    /// 配对记录 LRU 上限（spec：至少保留 5 条；在连记录不可淘汰）。
    private let maxRecords = 5

    private(set) var privateKey: Curve25519.KeyAgreement.PrivateKey
    private(set) var pairingPSK: Data
    /// server_id(base64url) → long-term PSK，按最近使用排序（队首最新）。
    private var records: [String: Data]
    /// 记录最近访问时间戳，供 LRU 淘汰。
    private var recordAccess: [String: Date]

    var publicKey: Curve25519.KeyAgreement.PublicKey { privateKey.publicKey }
    var publicKeyBytes: Data { Data(publicKey.rawRepresentation) }
    /// client_id = base64url(公钥)。
    var clientID: String { SendspinBasics.base64urlEncode(publicKeyBytes) }

    private init() {
        // 静态私钥
        if let saved = SecretStore.get(account: Key.privateKey),
           let data = SendspinBasics.base64urlDecode(saved),
           let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data) {
            privateKey = key
        } else {
            privateKey = Curve25519.KeyAgreement.PrivateKey()
            SecretStore.set(SendspinBasics.base64urlEncode(Data(privateKey.rawRepresentation)),
                            account: Key.privateKey)
        }

        // pairing PSK（32B CSPRNG，长期保留，可与任意多个服务器配对）
        if let saved = SecretStore.get(account: Key.pairingPSK),
           let data = SendspinBasics.base64urlDecode(saved), data.count == 32 {
            pairingPSK = data
        } else {
            pairingPSK = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            SecretStore.set(SendspinBasics.base64urlEncode(pairingPSK), account: Key.pairingPSK)
        }

        // 配对记录
        records = [:]
        recordAccess = [:]
        if let saved = SecretStore.get(account: Key.records),
           let dict = try? JSONDecoder().decode([String: String].self, from: Data(saved.utf8)) {
            for (serverID, pskB64) in dict {
                if let psk = SendspinBasics.base64urlDecode(pskB64), psk.count == 32 {
                    records[serverID] = psk
                    recordAccess[serverID] = Date.distantPast
                }
            }
        }
    }

    // MARK: - 配对记录

    /// 取回某服务器的长期 PSK；命中即刷新访问时间。
    func longTermPSK(for serverID: String) -> Data? {
        guard let psk = records[serverID] else { return nil }
        recordAccess[serverID] = Date()
        return psk
    }

    /// 写入 / 更新配对记录；超出上限时淘汰最久未用且不在连的记录。
    /// - Parameter activeServerIDs: 当前在连、不可淘汰的 server_id。
    func storeRecord(serverID: String, psk: Data, activeServerIDs: Set<String> = []) {
        records[serverID] = psk
        recordAccess[serverID] = Date()
        while records.count > maxRecords {
            var oldest: String?
            var oldestDate = Date.distantFuture
            for (id, date) in recordAccess where !activeServerIDs.contains(id) {
                if date < oldestDate { oldest = id; oldestDate = date }
            }
            guard let victim = oldest else { break }
            records.removeValue(forKey: victim)
            recordAccess.removeValue(forKey: victim)
        }
        persistRecords()
    }

    /// 是否持有任意长期配对记录（spec：持有记录的客户端在未配对会话不得列 set_name）。
    var hasAnyRecord: Bool { !records.isEmpty }

    /// 删除指定服务器的配对记录（server/unpair）。
    func removeRecord(serverID: String) {
        records.removeValue(forKey: serverID)
        recordAccess.removeValue(forKey: serverID)
        persistRecords()
    }

    /// 按 psk_id 与类别反查 PSK；返回 (psk, serverID 或 nil)。
    /// 类别：lt=长期记录，pr=配对 PSK；sn(Sentinel) 不入库，由调用方兜底。
    func matchPSK(pskID: String, category: String) -> (psk: Data, serverID: String?)? {
        switch category {
        case "lt":
            for (serverID, psk) in records {
                if SendspinBasics.pskID(of: psk) == pskID {
                    recordAccess[serverID] = Date()
                    return (psk, serverID)
                }
            }
        case "pr":
            if SendspinBasics.pskID(of: pairingPSK) == pskID {
                return (pairingPSK, nil)
            }
        default:
            break
        }
        return nil
    }

    /// 当前全部候选 PSK 标识（握手第一轮让服务器知道本机持有哪些）。
    var candidatePSKIDs: [(id: String, category: String)] {
        var out: [(String, String)] = [(SendspinBasics.pskID(of: pairingPSK), "pr")]
        for (serverID, psk) in records {
            out.append((SendspinBasics.pskID(of: psk), "lt"))
            _ = serverID
        }
        return out
    }

    private func persistRecords() {
        var dict: [String: String] = [:]
        for (serverID, psk) in records {
            dict[serverID] = SendspinBasics.base64urlEncode(psk)
        }
        if let data = try? JSONEncoder().encode(dict),
           let json = String(data: data, encoding: .utf8) {
            SecretStore.set(json, account: Key.records)
        }
    }
}
