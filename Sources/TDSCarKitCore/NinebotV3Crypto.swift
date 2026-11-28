// SPDX-License-Identifier: AGPL-3.0-only
// 九号 BLE V3 协议：AES-128 单块、AES-CCM（RFC 3610，nonce 8 字节 / tag 16 字节 / 无 AAD）、
// 0x6005 握手构造、0x6006 响应校验、会话 CTR + CBC-MAC。
// 无 CoreBluetooth 依赖，可在 macOS 上跑单元测试。
import Foundation
import Security

public enum NinebotV3Error: Error, LocalizedError {
    case invalidKeyLength(Int)
    case invalidNonceLength(Int)
    case malformedFrame(String)
    case checksumMismatch
    case keyExpired(Int)
    case authRejected(Int)
    case signatureMismatch
    case snMismatch
    case macFailure
    case counterZero

    public var errorDescription: String? {
        switch self {
        case .invalidKeyLength(let n): return "凭证长度非法（\(n) 字节）"
        case .invalidNonceLength(let n): return "随机数长度非法（\(n) 字节）"
        case .malformedFrame(let s): return "帧格式错误：\(s)"
        case .checksumMismatch: return "响应帧校验和错误"
        case .keyExpired(let s): return "凭证已过期或与车辆不匹配（key_state=\(s)）"
        case .authRejected(let r): return "车辆拒绝认证（result=\(r)）"
        case .signatureMismatch: return "声明密钥与车辆不匹配（签名校验失败）"
        case .snMismatch: return "车辆返回的 SN 与本机凭证不一致"
        case .macFailure: return "会话帧 MAC 校验失败"
        case .counterZero: return "车辆返回 counter=0 的帧，已拒绝"
        }
    }
}

public enum NinebotAES128 {
    private static let sbox: [UInt8] = [
        0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
        0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
        0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
        0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
        0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
        0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
        0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
        0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
        0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
        0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
        0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
        0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
        0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
        0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
        0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
        0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16
    ]

    private static func xt(_ x: UInt8) -> UInt8 {
        ((x << 1) ^ ((x & 0x80) != 0 ? 0x1b : 0)) & 0xff
    }

    static func expandKey(_ key: [UInt8]) -> [UInt8] {
        var w = [UInt8](repeating: 0, count: 176)
        for i in 0..<16 { w[i] = key[i] }
        var rcon: UInt8 = 1
        var i = 16
        while i < 176 {
            var t0 = w[i - 4], t1 = w[i - 3], t2 = w[i - 2], t3 = w[i - 1]
            if i % 16 == 0 {
                let a = sbox[Int(t1)], b = sbox[Int(t2)], c = sbox[Int(t3)], d = sbox[Int(t0)]
                t0 = a ^ rcon; t1 = b; t2 = c; t3 = d
                rcon = xt(rcon)
            }
            w[i] = w[i - 16] ^ t0
            w[i + 1] = w[i - 15] ^ t1
            w[i + 2] = w[i - 14] ^ t2
            w[i + 3] = w[i - 13] ^ t3
            i += 4
        }
        return w
    }

    static func encryptBlock(_ w: [UInt8], _ input: [UInt8], _ offset: Int, _ out: inout [UInt8], _ outOffset: Int) {
        var st = [UInt8](repeating: 0, count: 16)
        for r in 0..<4 {
            for c in 0..<4 {
                st[r * 4 + c] = input[offset + r + 4 * c] ^ w[4 * c + r]
            }
        }
        for round in 1...10 {
            var ns = [UInt8](repeating: 0, count: 16)
            for r in 0..<4 {
                for c in 0..<4 {
                    ns[r * 4 + c] = sbox[Int(st[r * 4 + ((c + r) & 3)])]
                }
            }
            if round != 10 {
                for c in 0..<4 {
                    let a0 = ns[c], a1 = ns[4 + c], a2 = ns[8 + c], a3 = ns[12 + c]
                    let x0 = xt(a0), x1 = xt(a1), x2 = xt(a2), x3 = xt(a3)
                    st[c] = x0 ^ x1 ^ a1 ^ a2 ^ a3
                    st[4 + c] = a0 ^ x1 ^ x2 ^ a2 ^ a3
                    st[8 + c] = a0 ^ a1 ^ x2 ^ x3 ^ a3
                    st[12 + c] = x0 ^ a0 ^ a1 ^ a2 ^ x3
                }
            } else {
                st = ns
            }
            let rk = round * 16
            for r in 0..<4 {
                for c in 0..<4 {
                    st[r * 4 + c] ^= w[rk + 4 * c + r]
                }
            }
        }
        for r in 0..<4 {
            for c in 0..<4 {
                out[outOffset + r + 4 * c] = st[r * 4 + c]
            }
        }
    }

    static func encryptECB(_ key: [UInt8], _ block: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        encryptBlock(expandKey(key), block, 0, &out, 0)
        return out
    }
}

public enum NinebotCCM {
    /// 加密明文，返回 密文 + 16 字节 tag。
    public static func encrypt(key: [UInt8], nonce: [UInt8], plain: [UInt8]) throws -> [UInt8] {
        guard key.count == 16 else { throw NinebotV3Error.invalidKeyLength(key.count) }
        guard nonce.count == 8 else { throw NinebotV3Error.invalidNonceLength(nonce.count) }
        let w = NinebotAES128.expandKey(key)
        let l = 15 - nonce.count

        var b0 = [UInt8](repeating: 0, count: 16)
        b0[0] = UInt8(((16 - 2) / 2) << 3 | (l - 1))
        for i in 0..<nonce.count { b0[1 + i] = nonce[i] }
        var mlen = UInt64(plain.count)
        for i in 0..<l {
            b0[15 - i] = UInt8(mlen & 0xff)
            mlen >>= 8
        }
        var x = [UInt8](repeating: 0, count: 16)
        NinebotAES128.encryptBlock(w, b0, 0, &x, 0)
        var off = 0
        while off < plain.count {
            var block = [UInt8](repeating: 0, count: 16)
            let n = min(16, plain.count - off)
            for i in 0..<n { block[i] = plain[off + i] }
            for i in 0..<16 { block[i] ^= x[i] }
            NinebotAES128.encryptBlock(w, block, 0, &x, 0)
            off += 16
        }
        let tag = x

        var out = [UInt8](repeating: 0, count: plain.count + 16)
        var counter: UInt64 = 1
        var pos = 0
        while pos < plain.count {
            let ks = NinebotAES128.encryptECB(key, counterBlock(nonce, counter))
            let n = min(16, plain.count - pos)
            for i in 0..<n { out[pos + i] = plain[pos + i] ^ ks[i] }
            counter += 1
            pos += 16
        }
        let a0ks = NinebotAES128.encryptECB(key, counterBlock(nonce, 0))
        for i in 0..<16 { out[plain.count + i] = tag[i] ^ a0ks[i] }
        return out
    }

    /// 校验 tag 并解密；tag 不匹配返回 nil。
    public static func decrypt(key: [UInt8], nonce: [UInt8], cipherAndTag: [UInt8]) -> [UInt8]? {
        guard key.count == 16, nonce.count == 8, cipherAndTag.count >= 16 else { return nil }
        let w = NinebotAES128.expandKey(key)
        let l = 15 - nonce.count
        let plen = cipherAndTag.count - 16
        let a0ks = NinebotAES128.encryptECB(key, counterBlock(nonce, 0))
        var tag = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { tag[i] = cipherAndTag[plen + i] ^ a0ks[i] }

        var plain = [UInt8](repeating: 0, count: plen)
        var counter: UInt64 = 1
        var pos = 0
        while pos < plen {
            let ks = NinebotAES128.encryptECB(key, counterBlock(nonce, counter))
            let n = min(16, plen - pos)
            for i in 0..<n { plain[pos + i] = cipherAndTag[pos + i] ^ ks[i] }
            counter += 1
            pos += 16
        }

        var b0 = [UInt8](repeating: 0, count: 16)
        b0[0] = UInt8(((16 - 2) / 2) << 3 | (l - 1))
        for i in 0..<nonce.count { b0[1 + i] = nonce[i] }
        var mlen = UInt64(plen)
        for i in 0..<l {
            b0[15 - i] = UInt8(mlen & 0xff)
            mlen >>= 8
        }
        var x = [UInt8](repeating: 0, count: 16)
        NinebotAES128.encryptBlock(w, b0, 0, &x, 0)
        var off = 0
        while off < plen {
            var block = [UInt8](repeating: 0, count: 16)
            let n = min(16, plen - off)
            for i in 0..<n { block[i] = plain[off + i] }
            for i in 0..<16 { block[i] ^= x[i] }
            NinebotAES128.encryptBlock(w, block, 0, &x, 0)
            off += 16
        }
        guard x == tag else { return nil }
        return plain
    }

    private static func counterBlock(_ nonce: [UInt8], _ counter: UInt64) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 16)
        b[0] = UInt8(15 - nonce.count - 1)
        for i in 0..<nonce.count { b[1 + i] = nonce[i] }
        var c = counter
        for i in 0..<(15 - nonce.count) {
            b[15 - i] = UInt8(c & 0xff)
            c >>= 8
        }
        return b
    }
}

public enum NinebotFrames {
    public static func checksum(_ body: [UInt8]) -> [UInt8] {
        var sum: UInt32 = 0
        for b in body { sum = sum &+ UInt32(b) }
        let v = (~sum) & 0xffff
        return [UInt8(v & 0xff), UInt8((v >> 8) & 0xff)]
    }

    public static func parseTLV(_ buf: [UInt8]) throws -> [Int: [UInt8]] {
        var out: [Int: [UInt8]] = [:]
        var i = 0
        while i < buf.count {
            guard i + 2 <= buf.count else { throw NinebotV3Error.malformedFrame("TLV 头截断") }
            let type = Int(buf[i])
            let len = Int(buf[i + 1])
            let end = i + 2 + len
            guard end <= buf.count else { throw NinebotV3Error.malformedFrame("TLV 长度越界") }
            out[type] = Array(buf[(i + 2)..<end])
            i = end
        }
        return out
    }

    public static func hex(_ bytes: [UInt8], limit: Int = Int.max) -> String {
        bytes.prefix(limit).map { String(format: "%02x", $0) }.joined()
    }

    public static func unhex(_ text: String) -> [UInt8]? {
        let cleaned = text.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "0x", with: "")
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        guard cleaned.count % 2 == 0, !cleaned.isEmpty else { return nil }
        var out = [UInt8]()
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let v = UInt8(String(cleaned[idx..<next]), radix: 16) else { return nil }
            out.append(v)
            idx = next
        }
        return out
    }
}

/// 把 BLE 通知分片还原成完整帧：明文握手帧 total = buf[2] + 9，会话加密帧 total = buf[2] + 13。
public final class NinebotFrameAccumulator {
    private var buffer: [UInt8] = []
    public var encryptedMode = false
    private let maxBuffer: Int

    public init(maxBuffer: Int = 2048) { self.maxBuffer = maxBuffer }

    public func reset() {
        buffer = []
        encryptedMode = false
    }

    public func feed(_ chunk: [UInt8]) -> [[UInt8]] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(contentsOf: chunk)
        if buffer.count > maxBuffer { buffer = Array(buffer.suffix(maxBuffer)) }
        var frames: [[UInt8]] = []
        while let frame = next() { frames.append(frame) }
        return frames
    }

    private func next() -> [UInt8]? {
        guard buffer.count >= 3 else { return nil }
        var start = -1
        for i in 0..<(buffer.count - 1) where buffer[i] == 0x5A && buffer[i + 1] == 0xA5 {
            start = i
            break
        }
        if start < 0 {
            buffer = buffer.last == 0x5A ? [0x5A] : []
            return nil
        }
        if start > 0 { buffer = Array(buffer[start...]) }
        guard buffer.count >= 3 else { return nil }
        let total = Int(buffer[2]) + (encryptedMode ? 13 : 9)
        guard buffer.count >= total else { return nil }
        let frame = Array(buffer[0..<total])
        buffer = Array(buffer[total...])
        return frame
    }
}

/// 0x6005 握手与会话加密。
public enum NinebotV3 {
    public struct Challenge {
        public let frame: [UInt8]
        public let nonce: [UInt8]
    }

    public struct HandshakeInfo {
        public let vehicleName: String
        public let firmware: String
    }

    public static func randomNonce() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytesHelper.fill(&bytes)
        return bytes
    }

    public static func buildChallenge(appEnc: [UInt8], unixSec: Int64, nonce: [UInt8]) throws -> Challenge {
        guard appEnc.count == 16 else { throw NinebotV3Error.invalidKeyLength(appEnc.count) }
        guard nonce.count == 8 else { throw NinebotV3Error.invalidNonceLength(nonce.count) }
        let ts: [UInt8] = [
            0x0c, 0x04,
            UInt8(truncatingIfNeeded: unixSec),
            UInt8(truncatingIfNeeded: unixSec >> 8),
            UInt8(truncatingIfNeeded: unixSec >> 16),
            UInt8(truncatingIfNeeded: unixSec >> 24)
        ]
        let body = try NinebotCCM.encrypt(key: appEnc, nonce: nonce, plain: ts)
        var inner = [UInt8]()
        inner.append(0x13)
        inner.append(UInt8(body.count))
        inner.append(contentsOf: body)
        inner.append(0x02)
        inner.append(UInt8(nonce.count))
        inner.append(contentsOf: nonce)

        var payload: [UInt8] = [UInt8(inner.count), 0x3E, 0x04, 0x60, 0x05]
        payload.append(contentsOf: inner)
        var frame: [UInt8] = [0x5A, 0xA5]
        frame.append(contentsOf: payload)
        frame.append(contentsOf: NinebotFrames.checksum(payload))
        return Challenge(frame: frame, nonce: nonce)
    }

    public static func verifyResponse(frame: [UInt8], sn: String, appEnc: [UInt8], nonce: [UInt8]) throws -> HandshakeInfo {
        guard frame.count >= 9 else { throw NinebotV3Error.malformedFrame("响应帧过短") }
        guard frame[0] == 0x5A, frame[1] == 0xA5, frame[5] == 0x60, frame[6] == 0x06 else {
            throw NinebotV3Error.malformedFrame("响应帧头不匹配")
        }
        let body = Array(frame[2..<(frame.count - 2)])
        let chk = NinebotFrames.checksum(body)
        guard chk[0] == frame[frame.count - 2], chk[1] == frame[frame.count - 1] else {
            throw NinebotV3Error.checksumMismatch
        }
        let tlv = try NinebotFrames.parseTLV(Array(frame[7..<(frame.count - 2)]))
        let keyState = tlv[15]?.first.map(Int.init) ?? 0xff
        let result = tlv[1]?.first.map(Int.init) ?? 0
        guard keyState <= 1 else { throw NinebotV3Error.keyExpired(keyState) }
        guard result == 1 else { throw NinebotV3Error.authRejected(result) }
        guard let crypted = tlv[24] else { throw NinebotV3Error.malformedFrame("缺少车辆签名") }
        guard let plain = NinebotCCM.decrypt(key: appEnc, nonce: nonce, cipherAndTag: crypted),
              plain == Array(sn.utf8) else { throw NinebotV3Error.signatureMismatch }
        return HandshakeInfo(
            vehicleName: tlv[20].flatMap { String(bytes: $0, encoding: .utf8) } ?? "",
            firmware: tlv[22].flatMap { String(bytes: $0, encoding: .utf8) } ?? ""
        )
    }
}

/// 握手后的会话加密层。
public final class NinebotSessionCipher {
    public struct Decrypted { public let plain: [UInt8]; public let counter: Int }
    public struct Wire { public let bytes: [UInt8]; public let counter: Int }

    private let aesKey: [UInt8]
    private let authPrefix8: [UInt8]
    private var txCounter = 1

    public init(sn: String, appEnc: [UInt8]) throws {
        guard !sn.isEmpty else { throw NinebotV3Error.malformedFrame("SN 为空") }
        guard appEnc.count == 16 else { throw NinebotV3Error.invalidKeyLength(appEnc.count) }
        var padded = [UInt8](repeating: 0, count: 32)
        let snBytes = Array(sn.utf8)
        for i in 0..<min(16, snBytes.count) { padded[i] = snBytes[i] }
        for i in 0..<16 { padded[16 + i] = appEnc[i] }
        aesKey = Array(NinebotSHA1.hash(padded).prefix(16))
        authPrefix8 = Array(appEnc.prefix(8))
    }

    public func buildRead(board: Int, register: Int, length: Int) -> Wire {
        encryptFrame([0x5A, 0xA5, 0x01, 0x3E, UInt8(board & 0xff), 0x01,
                      UInt8(register & 0xff), UInt8(length & 0xff)], counter: nil)
    }

    public func encryptFrame(_ plain: [UInt8], counter counterOverride: Int?) -> Wire {
        let counter: Int
        if let counterOverride {
            counter = counterOverride & 0xffff
        } else {
            counter = txCounter == 0xffff ? 1 : txCounter + 1
            txCounter = counter
        }
        let nonce = nonce13(counter)
        let mac = cbcMAC(plain, nonce)
        let body = ctrXor(Array(plain[3...]), nonce)
        let a0ks = NinebotAES128.encryptECB(aesKey, counterBlockA0(nonce))

        var wire = [UInt8](repeating: 0, count: plain.count + 6)
        wire[0] = plain[0]
        wire[1] = plain[1]
        wire[2] = plain[2]
        for i in 0..<body.count { wire[3 + i] = body[i] }
        for i in 0..<4 { wire[3 + body.count + i] = mac[i] ^ a0ks[i] }
        wire[body.count + 7] = UInt8((counter >> 8) & 0xff)
        wire[body.count + 8] = UInt8(counter & 0xff)
        return Wire(bytes: wire, counter: counter)
    }

    public func decryptFrame(_ frame: [UInt8]) throws -> Decrypted {
        guard frame.count >= 13 else { throw NinebotV3Error.malformedFrame("会话帧过短") }
        guard frame[0] == 0x5A, frame[1] == 0xA5 else { throw NinebotV3Error.malformedFrame("会话帧头不匹配") }
        let macStart = frame.count - 6
        let counter = Int(frame[frame.count - 2]) << 8 | Int(frame[frame.count - 1])
        guard counter != 0 else { throw NinebotV3Error.counterZero }
        let nonce = nonce13(counter)
        let ct = Array(frame[3..<macStart])
        var plain = [frame[0], frame[1], frame[2]]
        plain.append(contentsOf: ctrXor(ct, nonce))

        let a0ks = NinebotAES128.encryptECB(aesKey, counterBlockA0(nonce))
        var mac = [UInt8](repeating: 0, count: 4)
        for i in 0..<4 { mac[i] = frame[macStart + i] ^ a0ks[i] }
        guard mac == cbcMAC(plain, nonce) else { throw NinebotV3Error.macFailure }
        return Decrypted(plain: plain, counter: counter)
    }

    private func nonce13(_ counter: Int) -> [UInt8] {
        var n = [UInt8](repeating: 0, count: 13)
        n[0] = UInt8((counter >> 24) & 0xff)
        n[1] = UInt8((counter >> 16) & 0xff)
        n[2] = UInt8((counter >> 8) & 0xff)
        n[3] = UInt8(counter & 0xff)
        for i in 0..<8 { n[4 + i] = authPrefix8[i] }
        return n
    }

    private func counterBlockA0(_ nonce: [UInt8]) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 16)
        b[0] = 0x01
        for i in 0..<13 { b[1 + i] = nonce[i] }
        return b
    }

    private func cbcMAC(_ plain: [UInt8], _ nonce: [UInt8]) -> [UInt8] {
        var b0 = [UInt8](repeating: 0, count: 16)
        b0[0] = 0x59
        for i in 0..<13 { b0[1 + i] = nonce[i] }
        b0[15] = UInt8(plain.count - 3)
        var x = NinebotAES128.encryptECB(aesKey, b0)
        x[0] ^= plain[0]; x[1] ^= plain[1]; x[2] ^= plain[2]
        x = NinebotAES128.encryptECB(aesKey, x)
        var off = 3
        while off < plain.count {
            var block = [UInt8](repeating: 0, count: 16)
            let n = min(16, plain.count - off)
            for i in 0..<n { block[i] = plain[off + i] }
            for i in 0..<16 { block[i] ^= x[i] }
            x = NinebotAES128.encryptECB(aesKey, block)
            off += 16
        }
        return Array(x.prefix(4))
    }

    private func ctrXor(_ data: [UInt8], _ nonce: [UInt8]) -> [UInt8] {
        if data.isEmpty { return [] }
        var out = [UInt8](repeating: 0, count: data.count)
        var block = [UInt8](repeating: 0, count: 16)
        block[0] = 0x01
        for i in 0..<13 { block[1 + i] = nonce[i] }
        var i = 0
        var counter = 1
        while i < data.count {
            block[14] = 0
            block[15] = UInt8(counter & 0xff)
            let ks = NinebotAES128.encryptECB(aesKey, block)
            let n = min(16, data.count - i)
            for j in 0..<n { out[i + j] = data[i + j] ^ ks[j] }
            counter = (counter + 1) & 0xff
            i += 16
        }
        return out
    }
}

enum NinebotSHA1 {
    static func hash(_ data: [UInt8]) -> [UInt8] {
        var h: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
        var message = data
        let bitLen = UInt64(data.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for i in (0..<8).reversed() { message.append(UInt8((bitLen >> (UInt64(i) * 8)) & 0xff)) }

        var w = [UInt32](repeating: 0, count: 80)
        var offset = 0
        while offset < message.count {
            for i in 0..<16 {
                let base = offset + i * 4
                w[i] = (UInt32(message[base]) << 24) | (UInt32(message[base + 1]) << 16)
                    | (UInt32(message[base + 2]) << 8) | UInt32(message[base + 3])
            }
            for i in 16..<80 {
                w[i] = rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1)
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4]
            for i in 0..<80 {
                let f: UInt32
                let k: UInt32
                switch i {
                case 0..<20: f = (b & c) | (~b & d); k = 0x5A827999
                case 20..<40: f = b ^ c ^ d; k = 0x6ED9EBA1
                case 40..<60: f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC
                default: f = b ^ c ^ d; k = 0xCA62C1D6
                }
                let temp = rotl(a, 5) &+ f &+ e &+ k &+ w[i]
                e = d; d = c; c = rotl(b, 30); b = a; a = temp
            }
            h[0] = h[0] &+ a
            h[1] = h[1] &+ b
            h[2] = h[2] &+ c
            h[3] = h[3] &+ d
            h[4] = h[4] &+ e
            offset += 64
        }
        var out = [UInt8]()
        for word in h {
            out.append(UInt8((word >> 24) & 0xff))
            out.append(UInt8((word >> 16) & 0xff))
            out.append(UInt8((word >> 8) & 0xff))
            out.append(UInt8(word & 0xff))
        }
        return out
    }

    private static func rotl(_ value: UInt32, _ bits: UInt32) -> UInt32 {
        (value << bits) | (value >> (32 - bits))
    }
}

enum SecRandomCopyBytesHelper {
    static func fill(_ buffer: inout [UInt8]) -> Int32 {
        buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return SecRandomCopyBytes(kSecRandomDefault, raw.count, base)
        }
    }
}
