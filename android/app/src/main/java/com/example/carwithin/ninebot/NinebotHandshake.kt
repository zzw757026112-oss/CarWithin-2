package com.example.carwithin.ninebot

import java.security.SecureRandom

/** 0x6005 握手请求与 0x6006 响应校验。 */
internal object NinebotHandshake {
    const val CMD_CHALLENGE = 0x05
    const val CMD_RESPONSE = 0x06
    private const val TLV_AUTH_RESULT = 1
    private const val TLV_KEY_STATE = 15
    private const val TLV_VEHICLE_NAME = 20
    private const val TLV_FIRMWARE = 22
    private const val TLV_CRYPTED_SN = 24

    private val random = SecureRandom()

    data class Challenge(val frame: ByteArray, val nonce: ByteArray)

    data class Info(
        val keyState: Int,
        val authResult: Int,
        val vehicleName: String,
        val firmware: String
    )

    fun newNonce(): ByteArray = ByteArray(8).also { random.nextBytes(it) }

    /**
     * 构造 0x6005：CCM(appEnc, nonce, {0x0C, 0x04, unixSec_le32})，
     * 外层再套 [0x13][ctLen][ct+tag][0x02][0x08][nonce] 与 5A A5 帧头、校验和。
     */
    fun buildChallenge(appEnc: ByteArray, unixSec: Long, nonce: ByteArray = newNonce(), index: Int = 4): Challenge {
        require(appEnc.size == 16) { "appEnc must be 16 bytes" }
        require(nonce.size == 8) { "nonce must be 8 bytes" }
        val ts = byteArrayOf(
            0x0c, 0x04,
            (unixSec and 0xff).toByte(),
            ((unixSec ushr 8) and 0xff).toByte(),
            ((unixSec ushr 16) and 0xff).toByte(),
            ((unixSec ushr 24) and 0xff).toByte()
        )
        val body = NinebotCrypto.ccmEncrypt(appEnc, nonce, ts)
        val inner = ByteArray(body.size + 4 + nonce.size)
        inner[0] = 0x13
        inner[1] = body.size.toByte()
        body.copyInto(inner, 2)
        inner[2 + body.size] = 0x02
        inner[3 + body.size] = nonce.size.toByte()
        nonce.copyInto(inner, body.size + 4)

        val payload = ByteArray(inner.size + 5)
        payload[0] = inner.size.toByte()
        payload[1] = 0x3E
        payload[2] = (index and 0xff).toByte()
        payload[3] = 0x60
        payload[4] = CMD_CHALLENGE.toByte()
        inner.copyInto(payload, 5)

        val frame = ByteArray(2 + payload.size + 2)
        frame[0] = NinebotFrames.SYNC0.toByte()
        frame[1] = NinebotFrames.SYNC1.toByte()
        payload.copyInto(frame, 2)
        val chk = NinebotFrames.checksum(payload)
        frame[2 + payload.size] = chk[0]
        frame[3 + payload.size] = chk[1]
        return Challenge(frame, nonce)
    }

    /**
     * 校验 0x6006：帧头 → 校验和 → TLV → keyState/authResult → TLV24 里用 appEnc 加密的 SN。
     * 任一环节不通过抛 NinebotException。
     */
    fun verifyResponse(frame: ByteArray, sn: String, appEnc: ByteArray, nonce: ByteArray): Info {
        if (frame.size < 9) throw NinebotException("响应帧过短（${frame.size}B）")
        if ((frame[0].toInt() and 0xff) != NinebotFrames.SYNC0 ||
            (frame[1].toInt() and 0xff) != NinebotFrames.SYNC1 ||
            (frame[5].toInt() and 0xff) != 0x60 ||
            (frame[6].toInt() and 0xff) != CMD_RESPONSE
        ) throw NinebotException("响应帧头不匹配")

        val body = frame.copyOfRange(2, frame.size - 2)
        val chk = NinebotFrames.checksum(body)
        if (chk[0] != frame[frame.size - 2] || chk[1] != frame[frame.size - 1]) {
            throw NinebotException("响应帧校验和错误")
        }

        val tlv = NinebotFrames.parseTlv(frame.copyOfRange(7, frame.size - 2))
        val keyState = tlv[TLV_KEY_STATE]?.firstOrNull()?.toInt()?.and(0xff) ?: 0xff
        val authResult = tlv[TLV_AUTH_RESULT]?.firstOrNull()?.toInt()?.and(0xff) ?: 0
        if (keyState > 1) throw NinebotException("凭证已过期或与车辆不匹配（key_state=$keyState）")
        if (authResult != 1) throw NinebotException("车辆拒绝认证（result=$authResult）")

        val crypted = tlv[TLV_CRYPTED_SN] ?: throw NinebotException("响应缺少车辆签名")
        val plain = NinebotCrypto.ccmDecrypt(appEnc, nonce, crypted)
            ?: throw NinebotException("声明密钥与车辆不匹配（签名校验失败）")
        if (!plain.contentEquals(sn.toByteArray(Charsets.US_ASCII))) {
            throw NinebotException("车辆返回的 SN 与本机凭证不一致")
        }
        return Info(
            keyState = keyState,
            authResult = authResult,
            vehicleName = tlv[TLV_VEHICLE_NAME]?.let { String(it, Charsets.UTF_8) } ?: "",
            firmware = tlv[TLV_FIRMWARE]?.let { String(it, Charsets.UTF_8) } ?: ""
        )
    }
}
