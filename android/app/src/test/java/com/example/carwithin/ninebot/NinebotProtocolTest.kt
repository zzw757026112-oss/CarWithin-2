package com.example.carwithin.ninebot

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 用真实抓包帧做回归：同一台车上官方 App 发出的 0x6005 与会话帧。
 * 凭证来自该车（SN 23DGF2626J0931），仅作为协议实现的测试向量。
 */
class NinebotProtocolTest {

    private val key = NinebotFrames.unhex("6a9aae9a000805200007404016839cee")!!
    private val challengeFrame = NinebotFrames.unhex(
        "5aa5223e0460051316185e4fed6985c2a5ff9b991503d8580eb29adef92dde0208452f9e06423a55a9b3f0"
    )!!
    private val challengeFrame2 = NinebotFrames.unhex(
        "5aa5223e0460051316132245a6e12c417ecb7d5d32e2627b45be2da194f1f80208d1af3122fe1e850bb4f0"
    )!!
    private val sessionFrame = NinebotFrames.unhex("5aa50122aee350f7214da2c50002")!!

    @Test
    fun ccmDecryptsRealChallengeFrame() {
        val (ct, nonce) = splitChallenge(challengeFrame)
        val plain = NinebotCrypto.ccmDecrypt(key, nonce, ct)
        assertNotNull("CCM 必须能用该凭证解开真实帧", plain)
        assertEquals(0x0c, plain!![0].toInt())
        assertEquals(0x04, plain[1].toInt())
        assertEquals(0x6b0acfc8L, tsOf(plain))
    }

    @Test
    fun rebuildChallengeMatchesCapturedBytes() {
        for ((frame, ts) in listOf(challengeFrame to 0x6b0acfc8L, challengeFrame2 to 0x6b0addd0L)) {
            val (_, nonce) = splitChallenge(frame)
            val rebuilt = NinebotHandshake.buildChallenge(key, ts, nonce, frame[4].toInt() and 0xff).frame
            assertArrayEquals("重建的 0x6005 必须与抓包逐字节相同", frame, rebuilt)
        }
    }

    @Test
    fun ccmRejectsWrongKeyAndTampering() {
        val (ct, nonce) = splitChallenge(challengeFrame)
        val wrongKey = key.copyOf().also { it[0] = (it[0].toInt() xor 1).toByte() }
        assertNull(NinebotCrypto.ccmDecrypt(wrongKey, nonce, ct))

        val badTag = ct.copyOf().also { it[it.size - 1] = (it[it.size - 1].toInt() xor 0xff).toByte() }
        assertNull(NinebotCrypto.ccmDecrypt(key, nonce, badTag))

        val badBody = ct.copyOf().also { it[0] = (it[0].toInt() xor 1).toByte() }
        assertNull(NinebotCrypto.ccmDecrypt(key, nonce, badBody))
    }

    @Test
    fun sessionCipherVerifiesRealFrameMac() {
        val cipher = NinebotSessionCipher("23DGF2626J0931", key)
        val decrypted = cipher.decryptFrame(sessionFrame)
        assertEquals(2, decrypted.counter)
        assertEquals(0x3E, decrypted.plain[3].toInt())
        assertEquals(0x01, decrypted.plain[5].toInt())
    }

    @Test
    fun sessionCipherRoundTrip() {
        val cipher = NinebotSessionCipher("23DGF2626J0931", key)
        val wire = cipher.buildRead(1, 38, 2)
        val plain = cipher.decryptFrame(wire.wire).plain
        assertArrayEquals(byteArrayOf(0x3E, 0x01, 0x01, 0x26, 0x02), plain.copyOfRange(3, plain.size))
    }

    @Test
    fun frameAccumulatorReassemblesChunks() {
        val acc = FrameAccumulator()
        val frames = listOf(0 until 10, 10 until 30, 30 until challengeFrame.size)
            .flatMap { acc.feed(challengeFrame.copyOfRange(it.first, it.last + 1)) }
        assertEquals(1, frames.size)
        assertArrayEquals(challengeFrame, frames[0])

        val encrypted = FrameAccumulator().apply { encryptedMode = true }
        val got = listOf(0 until 5, 5 until sessionFrame.size)
            .flatMap { encrypted.feed(sessionFrame.copyOfRange(it.first, it.last + 1)) }
        assertEquals(1, got.size)
        assertArrayEquals(sessionFrame, got[0])
    }

    @Test
    fun checksumMatchesCapturedFrame() {
        val body = challengeFrame.copyOfRange(2, challengeFrame.size - 2)
        val chk = NinebotFrames.checksum(body)
        assertArrayEquals(challengeFrame.copyOfRange(challengeFrame.size - 2, challengeFrame.size), chk)
    }

    @Test
    fun credentialParserAcceptsHexAndJson() {
        val hexOnly = NinebotCredentialParser.parse("6a9aae9a000805200007404016839cee", "23DGF2626J0931")
        assertTrue(hexOnly.isValid())
        assertEquals("6a9a", hexOnly.masked.take(4))

        val json = """{"data":{"sn":"23DGF2626J0931","appEnc":"6a9aae9a000805200007404016839cee","efTimestamp":1788522138}}"""
        val fromJson = NinebotCredentialParser.parse(json, "")
        assertTrue(fromJson.isValid())
        assertEquals("23DGF2626J0931", fromJson.normalizedSn)
    }

    private fun splitChallenge(frame: ByteArray): Pair<ByteArray, ByteArray> {
        val ctLen = frame[8].toInt() and 0xff
        val ct = frame.copyOfRange(9, 9 + ctLen)
        val nonce = frame.copyOfRange(9 + ctLen + 2, 9 + ctLen + 10)
        return ct to nonce
    }

    private fun tsOf(plain: ByteArray): Long =
        (plain[2].toLong() and 0xff) or ((plain[3].toLong() and 0xff) shl 8) or
            ((plain[4].toLong() and 0xff) shl 16) or ((plain[5].toLong() and 0xff) shl 24)

    // ── 以下覆盖 0x6006 响应校验与帧处理的边界 ──────────────────────────────

    /** 用同一把凭证造一个合法的 0x6006 响应帧。 */
    private fun buildResponse(
        appEnc: ByteArray,
        sn: String,
        nonce: ByteArray,
        authResult: Int = 1,
        keyState: Int = 0,
        tamperTlv: Boolean = false
    ): ByteArray {
        val sig = NinebotCrypto.ccmEncrypt(appEnc, nonce, sn.toByteArray(Charsets.US_ASCII))
        val tlv = java.io.ByteArrayOutputStream()
        tlv.write(byteArrayOf(1, 1, authResult.toByte()))
        tlv.write(byteArrayOf(15, 1, keyState.toByte()))
        tlv.write(byteArrayOf(24, sig.size.toByte()))
        tlv.write(sig)
        val name = "九号测试车".toByteArray(Charsets.UTF_8)
        tlv.write(byteArrayOf(20, name.size.toByte()))
        tlv.write(name)
        val body = tlv.toByteArray()
        val frame = ByteArray(7 + body.size + 2)
        frame[0] = 0x5A
        frame[1] = 0xA5.toByte()
        frame[2] = body.size.toByte()
        frame[3] = 0x04
        frame[4] = 0x3E
        frame[5] = 0x60
        frame[6] = 0x06
        body.copyInto(frame, 7)
        val chk = NinebotFrames.checksum(frame.copyOfRange(2, frame.size - 2))
        if (tamperTlv) chk[0] = (chk[0].toInt() xor 0xff).toByte()
        frame[frame.size - 2] = chk[0]
        frame[frame.size - 1] = chk[1]
        return frame
    }

    @Test
    fun verifyResponseAcceptsValidFrame() {
        val nonce = NinebotHandshake.newNonce()
        val sn = "23DGF2626J0931"
        val frame = buildResponse(key, sn, nonce)
        val info = NinebotHandshake.verifyResponse(frame, sn, key, nonce)
        assertEquals("九号测试车", info.vehicleName)
    }

    @Test
    fun verifyResponseRejectsBadKeyState() {
        val nonce = NinebotHandshake.newNonce()
        val sn = "23DGF2626J0931"
        val frame = buildResponse(key, sn, nonce, keyState = 2)
        val error = runCatching { NinebotHandshake.verifyResponse(frame, sn, key, nonce) }.exceptionOrNull()
        assertTrue("key_state=2 必须报过期，实际 $error", error is NinebotException && error.message!!.contains("过期"))
    }

    @Test
    fun verifyResponseRejectsWrongCredential() {
        val nonce = NinebotHandshake.newNonce()
        val sn = "23DGF2626J0931"
        val frame = buildResponse(key, sn, nonce)
        val otherKey = key.copyOf().also { it[0] = (it[0].toInt() xor 0x40).toByte() }
        val error = runCatching { NinebotHandshake.verifyResponse(frame, sn, otherKey, nonce) }.exceptionOrNull()
        assertTrue("错误凭证必须被签名拦下，实际 $error", error is NinebotException)
    }

    @Test
    fun verifyResponseRejectsChecksumError() {
        val nonce = NinebotHandshake.newNonce()
        val sn = "23DGF2626J0931"
        val frame = buildResponse(key, sn, nonce, tamperTlv = true)
        val error = runCatching { NinebotHandshake.verifyResponse(frame, sn, key, nonce) }.exceptionOrNull()
        assertTrue("校验和错误必须被拒，实际 $error", error is NinebotException && error.message!!.contains("校验和"))
    }

    @Test
    fun sessionCipherAdvancesCounter() {
        val cipher = NinebotSessionCipher("23DGF2626J0931", key)
        val a = cipher.buildRead(1, 38, 2)
        val b = cipher.buildRead(1, 38, 2)
        assertEquals(2, a.counter)
        assertEquals(3, b.counter)
        // 同一实例解回：计数器必须各自对得上
        assertEquals(a.counter, cipher.decryptFrame(a.wire).counter)
        assertEquals(b.counter, cipher.decryptFrame(b.wire).counter)
    }

    @Test
    fun sessionCipherRejectsTamperedFrame() {
        val cipher = NinebotSessionCipher("23DGF2626J0931", key)
        val wire = cipher.buildRead(1, 38, 2).wire
        val broken = wire.copyOf().also { it[it.size - 5] = (it[it.size - 5].toInt() xor 0xff).toByte() }
        val error = runCatching { cipher.decryptFrame(broken) }.exceptionOrNull()
        assertTrue("被篡改的会话帧必须 MAC 失败，实际 $error", error is NinebotException)
    }

    @Test
    fun accumulatorResyncsAfterGarbageAndSplitHeader() {
        val acc = FrameAccumulator()
        // 前导垃圾 + 只到一个 0x5A，再补 0xA5 与完整帧
        val frames = ArrayList<ByteArray>()
        frames += acc.feed(byteArrayOf(0x11, 0x22, 0x33))
        frames += acc.feed(byteArrayOf(0x5A))
        frames += acc.feed(challengeFrame.copyOfRange(1, challengeFrame.size))
        assertEquals(1, frames.size)
        assertArrayEquals(challengeFrame, frames[0])
    }

    @Test
    fun accumulatorWaitsForCompleteFrame() {
        val acc = FrameAccumulator()
        val partial = challengeFrame.copyOfRange(0, challengeFrame.size - 5)
        assertTrue("帧未收全时不能吐出", acc.feed(partial).isEmpty())
        val rest = acc.feed(challengeFrame.copyOfRange(challengeFrame.size - 5, challengeFrame.size))
        assertEquals(1, rest.size)
        assertArrayEquals(challengeFrame, rest[0])
    }

    // ── 遥测解码规则 ────────────────────────────────────────────────────────

    @Test
    fun decoderReadsLittleEndianU16() {
        assertEquals(550, NinebotTelemetryDecoder.rawU16(byteArrayOf(0x26, 0x02)))
        assertEquals(0x1234, NinebotTelemetryDecoder.rawU16(byteArrayOf(0x34, 0x12)))
        assertNull(NinebotTelemetryDecoder.rawU16(byteArrayOf(0x01)))
    }

    @Test
    fun decoderScalesSpeedAndTenths() {
        assertEquals(55.0, NinebotTelemetryDecoder.speedKmh(byteArrayOf(0x26, 0x02))!!, 1e-9)
        assertEquals(12.3, NinebotTelemetryDecoder.tenth(byteArrayOf(0x7B, 0x00))!!, 1e-9)
    }

    @Test
    fun decoderTreatsPowerAsSigned() {
        // 0xFB86 = 64390 → 有符号 -1146（回充）
        assertEquals(-1146, NinebotTelemetryDecoder.powerWatts(byteArrayOf(0x86.toByte(), 0xFB.toByte())))
        assertEquals(320, NinebotTelemetryDecoder.powerWatts(byteArrayOf(0x40, 0x01)))
    }

    @Test
    fun decoderClampsBattery() {
        assertEquals(100, NinebotTelemetryDecoder.batteryPercent(byteArrayOf(0xFF.toByte(), 0x00)))
        assertEquals(0, NinebotTelemetryDecoder.batteryPercent(byteArrayOf(0x00, 0x00)))
        assertEquals(78, NinebotTelemetryDecoder.batteryPercent(byteArrayOf(0x4E, 0x00)))
    }

    @Test
    fun decoderDropsOutOfWindowVoltage() {
        // 48.00V 合法
        assertEquals(48.0, NinebotTelemetryDecoder.voltageVolts(byteArrayOf(0xC0.toByte(), 0x12))!!, 1e-9)
        // 20.00V 与 120.00V 都视为该寄存器不适用
        assertNull(NinebotTelemetryDecoder.voltageVolts(byteArrayOf(0xD0.toByte(), 0x07)))
        assertNull(NinebotTelemetryDecoder.voltageVolts(byteArrayOf(0xE0.toByte(), 0x2E)))
    }

    // ── 凭证解析的边界 ──────────────────────────────────────────────────────

    @Test
    fun parserNormalizesHexInput() {
        val credential = NinebotCredentialParser.parse("0x6A9AAE9A-0008-0520-0007-404016839CEE", "23dgf2626j0931")
        assertEquals("6a9aae9a000805200007404016839cee", credential.appEncHex)
        assertEquals("23DGF2626J0931", credential.normalizedSn)
        assertTrue(credential.isValid())
        assertEquals("6a9a****9cee", credential.masked)
    }

    @Test
    fun parserRejectsWrongLength() {
        val error = runCatching { NinebotCredentialParser.parse("6a9aae9a000805200007404016839ce", "23DGF2626J0931") }
            .exceptionOrNull()
        assertTrue("31 位必须被拒，实际 $error", error is NinebotException)
    }

    @Test
    fun parserRejectsNonHexCharacters() {
        val error = runCatching { NinebotCredentialParser.parse("zz9aae9a000805200007404016839cee", "23DGF2626J0931") }
            .exceptionOrNull()
        assertTrue("非十六进制必须被拒，实际 $error", error is NinebotException)
    }

    @Test
    fun parserAcceptsFlatJsonAndFallsBackToSnField() {
        val json = """{"appEnc":"6a9aae9a000805200007404016839cee"}"""
        val credential = NinebotCredentialParser.parse(json, "23DGF2626J0931")
        assertEquals("23DGF2626J0931", credential.normalizedSn)
        assertTrue(credential.isValid())
    }

    @Test
    fun parserRejectsJsonWithoutAppEnc() {
        val error = runCatching { NinebotCredentialParser.parse("""{"sn":"23DGF2626J0931"}""", "23DGF2626J0931") }
            .exceptionOrNull()
        assertTrue("缺 appEnc 必须被拒，实际 $error", error is NinebotException)
    }

    @Test
    fun credentialJsonRoundTripKeepsFields() {
        val credential = NinebotCredential(
            sn = "23DGF2626J0931",
            appEncHex = "6a9aae9a000805200007404016839cee",
            efTimestampSec = 1788522138.0,
            exTime = 525600.0,
            reTime = 475200.0
        )
        val restored = NinebotCredential.fromJson(credential.toJson())
        assertEquals(credential.normalizedSn, restored.normalizedSn)
        assertEquals(credential.appEncHex, restored.appEncHex)
        assertEquals(credential.efTimestampSec, restored.efTimestampSec)
    }
}
