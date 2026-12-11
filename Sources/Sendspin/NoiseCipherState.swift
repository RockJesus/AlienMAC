//
//  NoiseCipherState.swift
//  AlienMAC
//
//  Noise 协议原语：CipherState（ChaChaPoly 方向密钥）与 SymmetricState（握手哈希/链密钥/HKDF）。
//  套件：25519_ChaChaPoly_SHA256。按 Noise Protocol Framework 标准实现。
//

import Foundation
import CryptoKit

enum NoiseError: Error {
    case decryptFailed
    case missingKey
    case nonceOverflow
}

/// 单方向 Noise 传输加密状态。
final class NoiseCipherState {
    private var key: SymmetricKey?
    private var nonce: UInt64 = 0
    /// 每方向消息计数；到达该值重派生密钥（Noise 标准 rekey）。
    private let rekeyAfter: UInt64 = 65535

    init(key: SymmetricKey? = nil) {
        self.key = key
    }

    func encrypt(ad: Data, plaintext: Data) throws -> Data {
        guard let key else { throw NoiseError.missingKey }
        let box = try ChaChaPoly.seal(plaintext,
                                      using: key,
                                      nonce: noiseNonce(nonce),
                                      authenticating: ad)
        advanceNonce()
        // 线上帧为 密文||tag（16B），不携带 nonce；nonce 由双方计数器派生。
        return box.ciphertext + box.tag
    }

    func decrypt(ad: Data, ciphertext: Data) throws -> Data {
        guard let key else { throw NoiseError.missingKey }
        guard ciphertext.count >= 16 else { throw NoiseError.decryptFailed }
        let tag = ciphertext.suffix(16)
        let ct = ciphertext.dropLast(16)
        let box = try ChaChaPoly.SealedBox(nonce: noiseNonce(nonce), ciphertext: Data(ct), tag: Data(tag))
        let plaintext = try ChaChaPoly.open(box, using: key, authenticating: ad)
        advanceNonce()
        return plaintext
    }

    private func advanceNonce() {
        nonce += 1
        if nonce >= rekeyAfter {
            let zero = SymmetricKey(size: .bits256)
            if let box = try? ChaChaPoly.seal(Data(count: 32), using: zero, nonce: noiseNonce(nonce)) {
                self.key = SymmetricKey(data: Array(box.combined.prefix(32)))
            }
            nonce = 0
        }
    }

    /// Noise ChaChaPoly nonce：4 字节零前缀 + 8 字节小端计数器。
    private func noiseNonce(_ n: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(count: 12)
        bytes[4..<12] = withUnsafeBytes(of: n.littleEndian) { Data($0) }
        return try! ChaChaPoly.Nonce(data: bytes)
    }
}

/// Noise SymmetricState：握手期间维护 h、链密钥 ck 与当前消息密钥。
final class NoiseSymmetricState {
    var h: Data
    var ck: Data
    var key: SymmetricKey?

    init(protocolName: String) {
        var name = Data(protocolName.utf8)
        if name.count < 32 {
            name.append(Data(count: 32 - name.count))
        } else if name.count > 32 {
            let digest = SHA256.hash(data: name)
            name = Data(digest.withUnsafeBytes { Data($0) })
        }
        h = name
        ck = h
        key = nil
    }

    // MARK: - 握手哈希

    func mixHash(_ data: Data) {
        var combined = h
        combined.append(data)
        h = Data(SHA256.hash(data: combined).withUnsafeBytes { Data($0) })
    }

    /// 载入 prologue 原始字节。
    func mixPrologue(_ data: Data) { mixHash(data) }

    // MARK: - 密钥派生

    func mixKey(_ data: Data) {
        let out = hkdf(salt: ck, input: data, count: 2)
        ck = Data(out.prefix(32))
        key = SymmetricKey(data: Array(out.dropFirst(32).prefix(32)))
    }

    /// psk2：同时混入链密钥与握手哈希。
    func mixKeyAndHash(_ psk: Data) {
        let out = hkdf(salt: ck, input: psk, count: 3)
        // HKDF 三输出：out1=新链密钥 ck，out2=temp_h（混入握手哈希），out3=temp_k（消息密钥）。
        ck = Data(out.prefix(32))
        let tempH = Data(out.dropFirst(32).prefix(32))
        let tempK = Data(out.dropFirst(64).prefix(32))
        var hh = h
        hh.append(tempH)
        h = Data(SHA256.hash(data: hh).withUnsafeBytes { Data($0) })
        key = SymmetricKey(data: Array(tempK))
    }

    /// 握手完成，拆出两个方向的传输 CipherState。
    func split() -> (send: NoiseCipherState, receive: NoiseCipherState) {
        let out = hkdf(salt: ck, input: Data(), count: 2)
        let k1 = SymmetricKey(data: Array(out.prefix(32)))
        let k2 = SymmetricKey(data: Array(out.dropFirst(32).prefix(32)))
        return (NoiseCipherState(key: k1), NoiseCipherState(key: k2))
    }

    /// 握手结束时的哈希（重握手 prologue / pairing sid 用）。
    var handshakeHash: Data { h }

    // MARK: - 消息加解密（握手阶段）

    func encryptAndHash(plaintext: Data) throws -> Data {
        guard let key else {
            mixHash(plaintext)
            return plaintext
        }
        let ad = h
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: zeroNonce(), authenticating: ad)
        let sealed = box.ciphertext + box.tag
        mixHash(sealed)
        return sealed
    }

    func decryptAndHash(_ ciphertext: Data) throws -> Data {
        guard let key else {
            mixHash(ciphertext)
            return ciphertext
        }
        guard ciphertext.count >= 16 else { throw NoiseError.decryptFailed }
        let ad = h
        let tag = ciphertext.suffix(16)
        let ct = ciphertext.dropLast(16)
        let box = try ChaChaPoly.SealedBox(nonce: zeroNonce(), ciphertext: Data(ct), tag: Data(tag))
        let plaintext = try ChaChaPoly.open(box, using: key, authenticating: ad)
        mixHash(ciphertext)
        return plaintext
    }

    // MARK: - 内部

    private func hkdf(salt: Data, input: Data, count: Int) -> Data {
        // Noise HKDF：salt = chain_key(ck)，ikm = input。
        let derived = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: input),
                                             salt: salt,
                                             info: Data(),
                                             outputByteCount: count * 32)
        return derived.withUnsafeBytes { Data($0) }
    }

    private func zeroNonce() -> ChaChaPoly.Nonce {
        try! ChaChaPoly.Nonce(data: Data(count: 12))
    }
}

/// X25519 DH 辅助。
enum NoiseDH {
    static func sharedSecret(local: Curve25519.KeyAgreement.PrivateKey,
                             remote: Curve25519.KeyAgreement.PublicKey) -> Data {
        let secret = try! local.sharedSecretFromKeyAgreement(with: remote)
        return secret.withUnsafeBytes { Data($0) }
    }

    static func publicKey(from base64url: String) -> Curve25519.KeyAgreement.PublicKey? {
        guard let data = SendspinBasics.base64urlDecode(base64url),
              data.count == 32 else { return nil }
        return try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: data)
    }
}
