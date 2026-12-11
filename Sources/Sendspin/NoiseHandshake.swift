//
//  NoiseHandshake.swift
//  AlienMAC
//
//  Noise KKpsk2 握手：本机为 responder（client），服务器为 initiator。
//  套件 25519_ChaChaPoly_SHA256。prologue = client/init 原始字节 || server/init 原始字节。
//

import Foundation
import CryptoKit

/// 握手阶段解析出的消息 1 元数据。
struct NoiseHandshakeOffer {
    let pskID: String
    let pskCategory: String   // lt | pr | sn
}

final class SendspinNoiseHandshake {

    private let state: NoiseSymmetricState
    private let localStatic: Curve25519.KeyAgreement.PrivateKey
    private let remoteStatic: Curve25519.KeyAgreement.PublicKey

    /// responder 临时密钥（msg2 生成）。
    private var ephemeral: Curve25519.KeyAgreement.PrivateKey?
    /// initiator 临时公钥（msg1 读到）。
    private var remoteEphemeral: Curve25519.KeyAgreement.PublicKey?

    private var offer: NoiseHandshakeOffer?
    private var splitDone = false

    init(localStatic: Curve25519.KeyAgreement.PrivateKey,
         remoteStatic: Curve25519.KeyAgreement.PublicKey,
         prologue: Data) {
        let name = "Noise_KKpsk2_25519_ChaChaPoly_SHA256"
        state = NoiseSymmetricState(protocolName: name)
        state.mixPrologue(prologue)
        // KK 前置静态：按握手前消息流顺序混入 initiator 静态、responder 静态，两端一致。
        state.mixHash(Data(remoteStatic.rawRepresentation))
        state.mixHash(Data(localStatic.publicKey.rawRepresentation))
        self.localStatic = localStatic
        self.remoteStatic = remoteStatic
    }

    /// 处理服务器 Noise 消息 1（initiator → responder），返回其中携带的 PSK 标识与类别。
    func handleMessage1(_ message1: Data) throws -> NoiseHandshakeOffer {
        guard message1.count >= 32 else { throw NoiseError.decryptFailed }

        // e_i || encrypted payload
        let ePubData = message1.prefix(32)
        let rest = message1.dropFirst(32)
        guard let remoteE = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(ePubData)) else {
            throw NoiseError.decryptFailed
        }
        remoteEphemeral = remoteE

        state.mixHash(Data(ePubData))
        // psk 握手：e 公钥除混入握手哈希外，还要混入链密钥（与参考 Noise 库行为一致）。
        state.mixKey(Data(ePubData))
        // es：initiator 临时公钥 × responder 静态私钥
        let es = NoiseDH.sharedSecret(local: localStatic, remote: remoteE)
        let ss = NoiseDH.sharedSecret(local: localStatic, remote: remoteStatic)
        state.mixKey(es)
        state.mixKey(ss)

        let payload = try state.decryptAndHash(Data(rest))
        guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let pskID = json["psk_id"] as? String,
              let category = json["psk_category"] as? String,
              ["lt", "pr", "sn"].contains(category) else {
            throw NoiseError.decryptFailed
        }
        offer = NoiseHandshakeOffer(pskID: pskID, pskCategory: category)
        return offer!
    }

    /// 用选定 PSK 生成 Noise 消息 2（responder → initiator）。
    func buildMessage2(psk: Data) throws -> Data {
        guard offer != nil else { throw NoiseError.decryptFailed }

        let localE = Curve25519.KeyAgreement.PrivateKey()
        ephemeral = localE
        let ePub = Data(localE.publicKey.rawRepresentation)
        state.mixHash(ePub)
        // psk 握手：e 公钥除混入握手哈希外，还要混入链密钥。
        state.mixKey(ePub)

        // ee：responder 临时 × initiator 临时；se：responder 临时 × initiator 静态
        guard let remoteE = remoteEphemeral else { throw NoiseError.decryptFailed }
        state.mixKey(NoiseDH.sharedSecret(local: localE, remote: remoteE))
        state.mixKey(NoiseDH.sharedSecret(local: localE, remote: remoteStatic))

        // psk2：PSK 在第二条消息末尾（se 之后）混入。
        state.mixKeyAndHash(psk)

        let payload = try state.encryptAndHash(plaintext: Data("{}".utf8))
        return ePub + payload
    }

    /// 握手完成，拆分传输方向密钥。responder 侧发送用第二个 cipher、接收用第一个。
    func transportSplit() throws -> (send: NoiseCipherState, receive: NoiseCipherState) {
        guard !splitDone else { throw NoiseError.decryptFailed }
        splitDone = true
        let (c1, c2) = state.split()
        return (send: c2, receive: c1)
    }

    var handshakeHash: Data { state.handshakeHash }
}
