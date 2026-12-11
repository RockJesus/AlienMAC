//
//  SendspinMessages.swift
//  AlienMAC
//
//  Sendspin 消息信封与二进制封装：JSON 信封 {type,payload}、二进制类型前缀、分片重组。
//

import Foundation

/// 二进制消息类型（spec §Binary message type structure）。
enum SendspinBinType {
    static let json: UInt8 = 0
    static let fragment: UInt8 = 1
    static let playerChunk: UInt8 = 4
}

/// 一条 Sendspin JSON 消息信封。
struct SendspinMessage {
    var type: String
    var payload: [String: Any]

    static func encode(type: String, payload: [String: Any]) -> Data? {
        let envelope: [String: Any] = ["type": type, "payload": payload]
        return try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
    }

    static func decode(_ data: Data) -> SendspinMessage? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String,
              let payload = json["payload"] as? [String: Any] else { return nil }
        return SendspinMessage(type: type, payload: payload)
    }

    /// 二进制封装：首字节类型 + 主体。
    static func wrapBinary(type: UInt8, body: Data) -> Data {
        var out = Data([type])
        out.append(body)
        return out
    }

    /// 解包二进制消息：返回类型与主体；空主体视为协议错误返回 nil。
    static func unwrapBinary(_ data: Data) -> (type: UInt8, body: Data)? {
        guard data.count >= 1 else { return nil }
        return (data[0], data.dropFirst())
    }
}

/// 分片重组器：单方向同时只一片在途；首片带 orig_type 与 flags。
final class SendspinReassembler {
    private var inFlightType: UInt8?
    private var buffer = Data()

    /// 喂入一条分片消息；返回重组完成后的完整 (orig_type, body)，未完成返回 nil。
    ///  malformed 序列返回 nil（调用方按静默失败关闭连接）。
    func feed(type: UInt8, body: Data) -> (type: UInt8, body: Data)? {
        guard type == SendspinBinType.fragment, body.count >= 2 else { return nil }
        let flags = body[0]
        let first = (flags & 0b10) != 0
        let last = (flags & 0b01) != 0

        if first {
            guard body.count >= 3 else { return nil }
            let origType = body[1]
            guard origType != SendspinBinType.fragment else { return nil }
            inFlightType = origType
            buffer = Data(body.dropFirst(2))
        } else {
            guard inFlightType != nil else { return nil }
            buffer.append(body.dropFirst(1))
        }

        guard last else { return nil }
        let result = (inFlightType!, buffer)
        inFlightType = nil
        buffer = Data()
        return result
    }

    var inFlight: Bool { inFlightType != nil }

    func reset() {
        inFlightType = nil
        buffer = Data()
    }
}
