import XCTest
@testable import TDSCarKitCore

/// 用真实抓包帧做回归：同一台车上官方 App 发出的 0x6005 与会话帧。
/// 凭证来自该车（SN 23DGF2626J0931），仅作为协议实现的测试向量。
final class NinebotV3CryptoTests: XCTestCase {
    private let key = NinebotFrames.unhex("6a9aae9a000805200007404016839cee")!
    private let challengeFrame = NinebotFrames.unhex(
        "5aa5223e0460051316185e4fed6985c2a5ff9b991503d8580eb29adef92dde0208452f9e06423a55a9b3f0"
    )!
    private let challengeFrame2 = NinebotFrames.unhex(
        "5aa5223e0460051316132245a6e12c417ecb7d5d32e2627b45be2da194f1f80208d1af3122fe1e850bb4f0"
    )!
    private let sessionFrame = NinebotFrames.unhex("5aa50122aee350f7214da2c50002")!

    func testCCMDecryptsRealChallengeFrame() throws {
        let (ct, nonce) = split(challengeFrame)
        let plain = NinebotCCM.decrypt(key: key, nonce: nonce, cipherAndTag: ct)
        let unwrapped = try XCTUnwrap(plain)
        XCTAssertEqual(unwrapped[0], 0x0c)
        XCTAssertEqual(unwrapped[1], 0x04)
        XCTAssertEqual(timestamp(unwrapped), 0x6b0acfc8)
    }

    func testRebuildChallengeMatchesCapturedBytes() throws {
        for (frame, ts) in [(challengeFrame, Int64(0x6b0acfc8)), (challengeFrame2, Int64(0x6b0addd0))] {
            let (_, nonce) = split(frame)
            let rebuilt = try NinebotV3.buildChallenge(appEnc: key, unixSec: ts, nonce: nonce).frame
            XCTAssertEqual(rebuilt, frame, "重建的 0x6005 必须与抓包逐字节相同")
        }
    }

    func testCCMRejectsWrongKeyAndTampering() {
        let (ct, nonce) = split(challengeFrame)
        var wrongKey = key
        wrongKey[0] ^= 1
        XCTAssertNil(NinebotCCM.decrypt(key: wrongKey, nonce: nonce, cipherAndTag: ct))

        var badTag = ct
        badTag[badTag.count - 1] ^= 0xff
        XCTAssertNil(NinebotCCM.decrypt(key: key, nonce: nonce, cipherAndTag: badTag))

        var badBody = ct
        badBody[0] ^= 1
        XCTAssertNil(NinebotCCM.decrypt(key: key, nonce: nonce, cipherAndTag: badBody))
    }

    func testSessionCipherVerifiesRealFrameMAC() throws {
        let cipher = try NinebotSessionCipher(sn: "23DGF2626J0931", appEnc: key)
        let decrypted = try cipher.decryptFrame(sessionFrame)
        XCTAssertEqual(decrypted.counter, 2)
        XCTAssertEqual(decrypted.plain[3], 0x3E)
        XCTAssertEqual(decrypted.plain[5], 0x01)
    }

    func testSessionCipherRoundTrip() throws {
        let cipher = try NinebotSessionCipher(sn: "23DGF2626J0931", appEnc: key)
        let wire = cipher.buildRead(board: 1, register: 38, length: 2)
        let plain = try cipher.decryptFrame(wire.bytes).plain
        XCTAssertEqual(Array(plain[3...]), [0x3E, 0x01, 0x01, 0x26, 0x02])
    }

    func testFrameAccumulatorReassemblesChunks() {
        let accumulator = NinebotFrameAccumulator()
        var frames: [[UInt8]] = []
        for chunk in [Array(challengeFrame[0..<10]), Array(challengeFrame[10..<30]), Array(challengeFrame[30...])] {
            frames.append(contentsOf: accumulator.feed(chunk))
        }
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first, challengeFrame)

        let encrypted = NinebotFrameAccumulator()
        encrypted.encryptedMode = true
        var session: [[UInt8]] = []
        for chunk in [Array(sessionFrame[0..<5]), Array(sessionFrame[5...])] {
            session.append(contentsOf: encrypted.feed(chunk))
        }
        XCTAssertEqual(session.count, 1)
        XCTAssertEqual(session.first, sessionFrame)
    }

    func testChecksumMatchesCapturedFrame() {
        let body = Array(challengeFrame[2..<(challengeFrame.count - 2)])
        XCTAssertEqual(NinebotFrames.checksum(body), Array(challengeFrame.suffix(2)))
    }

    func testCredentialParserAcceptsHexAndJSON() throws {
        let hexOnly = try NinebotCredentialParser.parse("6a9aae9a000805200007404016839cee", sn: "23DGF2626J0931")
        XCTAssertTrue(hexOnly.isValid)
        XCTAssertEqual(String(hexOnly.masked.prefix(4)), "6a9a")

        let json = #"{"data":{"sn":"23DGF2626J0931","appEnc":"6a9aae9a000805200007404016839cee","efTimestamp":1788522138}}"#
        let fromJSON = try NinebotCredentialParser.parse(json, sn: "")
        XCTAssertTrue(fromJSON.isValid)
        XCTAssertEqual(fromJSON.normalizedSN, "23DGF2626J0931")
    }

    private func split(_ frame: [UInt8]) -> (ct: [UInt8], nonce: [UInt8]) {
        let ctLen = Int(frame[8])
        let ct = Array(frame[9..<(9 + ctLen)])
        let nonce = Array(frame[(9 + ctLen + 2)..<(9 + ctLen + 10)])
        return (ct, nonce)
    }

    private func timestamp(_ plain: [UInt8]) -> Int64 {
        Int64(plain[2]) | Int64(plain[3]) << 8 | Int64(plain[4]) << 16 | Int64(plain[5]) << 24
    }
}
