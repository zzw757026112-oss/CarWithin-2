package com.example.carwithin.ninebot

/**
 * 握手成功后的会话加密层。
 * AES-128 密钥 = SHA1(SN 补零到 16B ‖ appEnc)[0..15]；
 * 每帧 nonce13 = BE32(counter) ‖ appEnc[0..7] ‖ 0x00；
 * 正文用 CTR(XOR) 加密，附 4 字节 CBC-MAC（用 A0 = 0x01‖nonce13 的 AES 输出异或隐藏）。
 */
internal class NinebotSessionCipher(sn: String, appEnc: ByteArray) {
    data class Decrypted(val plain: ByteArray, val counter: Int)
    data class Encrypted(val wire: ByteArray, val counter: Int)

    private val aesKey: ByteArray
    private val authPrefix8: ByteArray
    private var txCounter = 1

    init {
        require(sn.isNotEmpty()) { "SN 不能为空" }
        require(appEnc.size == 16) { "appEnc 必须是 16 字节" }
        val padded = ByteArray(32)
        val snBytes = sn.toByteArray(Charsets.US_ASCII)
        snBytes.copyInto(padded, 0, 0, minOf(16, snBytes.size))
        appEnc.copyInto(padded, 16)
        aesKey = NinebotCrypto.sha1(padded).copyOfRange(0, 16)
        authPrefix8 = appEnc.copyOfRange(0, 8)
    }

    fun resetCounter() {
        txCounter = 1
    }

    /** 读寄存器请求：plain = [5A A5 01][0x3E][board][0x01][register][length]。 */
    fun buildRead(board: Int, register: Int, length: Int): Encrypted =
        encryptFrame(
            byteArrayOf(
                NinebotFrames.SYNC0.toByte(),
                NinebotFrames.SYNC1.toByte(),
                0x01,
                0x3E,
                (board and 0xff).toByte(),
                0x01,
                (register and 0xff).toByte(),
                (length and 0xff).toByte()
            ),
            null
        )

    fun encryptFrame(plain: ByteArray, counterOverride: Int?): Encrypted {
        require(plain.size >= 4) { "帧过短" }
        require(plain.size - 3 <= 255) { "载荷过大" }
        val counter = counterOverride?.and(0xffff) ?: run {
            val next = if (txCounter == 0xffff) 1 else txCounter + 1
            txCounter = next
            next
        }
        val nonce = nonce13(counter)
        val mac = cbcMac(plain, nonce)
        val body = ctrXor(plain.copyOfRange(3, plain.size), nonce)
        val a0ks = ByteArray(16)
        aesEncrypt(counterBlockA0(nonce), a0ks)

        val wire = ByteArray(plain.size + 6)
        wire[0] = plain[0]
        wire[1] = plain[1]
        wire[2] = plain[2]
        body.copyInto(wire, 3)
        for (i in 0 until 4) wire[3 + body.size + i] = (mac[i].toInt() xor a0ks[i].toInt()).toByte()
        wire[body.size + 7] = ((counter ushr 8) and 0xff).toByte()
        wire[body.size + 8] = (counter and 0xff).toByte()
        return Encrypted(wire, counter)
    }

    /**
     * 解密车辆回帧。counter 为 0 视为降级/异常帧直接拒绝；
     * MAC 不匹配抛异常，避免把被篡改的数据当成读数。
     */
    fun decryptFrame(frame: ByteArray): Decrypted {
        if (frame.size < 13) throw NinebotException("会话帧过短（${frame.size}B）")
        if ((frame[0].toInt() and 0xff) != NinebotFrames.SYNC0 ||
            (frame[1].toInt() and 0xff) != NinebotFrames.SYNC1
        ) throw NinebotException("会话帧头不匹配")

        val macStart = frame.size - 6
        val counter = ((frame[frame.size - 2].toInt() and 0xff) shl 8) or (frame[frame.size - 1].toInt() and 0xff)
        if (counter == 0) throw NinebotException("车辆返回了 counter=0 的帧，已拒绝")

        val nonce = nonce13(counter)
        val ct = frame.copyOfRange(3, macStart)
        val plain = ByteArray(3 + ct.size)
        plain[0] = frame[0]
        plain[1] = frame[1]
        plain[2] = frame[2]
        ctrXor(ct, nonce).copyInto(plain, 3)

        val a0ks = ByteArray(16)
        aesEncrypt(counterBlockA0(nonce), a0ks)
        val mac = ByteArray(4)
        for (i in 0 until 4) mac[i] = (frame[macStart + i].toInt() xor a0ks[i].toInt()).toByte()
        if (!constantTimeEquals(mac, cbcMac(plain, nonce))) {
            throw NinebotException("会话帧 MAC 校验失败")
        }
        return Decrypted(plain, counter)
    }

    private fun nonce13(counter: Int): ByteArray {
        val n = ByteArray(13)
        n[0] = ((counter ushr 24) and 0xff).toByte()
        n[1] = ((counter ushr 16) and 0xff).toByte()
        n[2] = ((counter ushr 8) and 0xff).toByte()
        n[3] = (counter and 0xff).toByte()
        authPrefix8.copyInto(n, 4)
        n[12] = 0
        return n
    }

    private fun counterBlockA0(nonce: ByteArray): ByteArray {
        val b = ByteArray(16)
        b[0] = 0x01
        nonce.copyInto(b, 1)
        return b
    }

    private fun aesEncrypt(input: ByteArray, out: ByteArray) {
        Aes128.encryptBlock(Aes128.expandKey(aesKey), IntArray(16), input, 0, out, 0)
    }

    private fun cbcMac(plain: ByteArray, nonce: ByteArray): ByteArray {
        if (plain.size < 3 || plain.size - 3 > 255) throw NinebotException("MAC 输入长度非法")
        val b0 = ByteArray(16)
        b0[0] = 0x59
        nonce.copyInto(b0, 1)
        b0[14] = 0
        b0[15] = (plain.size - 3).toByte()

        val w = Aes128.expandKey(aesKey)
        val sind = IntArray(16)
        val x = ByteArray(16)
        Aes128.encryptBlock(w, sind, b0, 0, x, 0)
        x[0] = (x[0].toInt() xor plain[0].toInt()).toByte()
        x[1] = (x[1].toInt() xor plain[1].toInt()).toByte()
        x[2] = (x[2].toInt() xor plain[2].toInt()).toByte()
        Aes128.encryptBlock(w, sind, x, 0, x, 0)

        var off = 3
        val end = plain.size
        while (off < end) {
            val n = minOf(16, end - off)
            for (i in 0 until n) x[i] = (x[i].toInt() xor plain[off + i].toInt()).toByte()
            Aes128.encryptBlock(w, sind, x, 0, x, 0)
            off += 16
        }
        return x.copyOfRange(0, 4)
    }

    private fun ctrXor(data: ByteArray, nonce: ByteArray): ByteArray {
        if (data.isEmpty()) return ByteArray(0)
        val w = Aes128.expandKey(aesKey)
        val sind = IntArray(16)
        val out = ByteArray(data.size)
        val block = ByteArray(16)
        block[0] = 0x01
        nonce.copyInto(block, 1)
        var i = 0
        var counter = 1
        while (i < data.size) {
            block[14] = 0
            block[15] = (counter and 0xff).toByte()
            val ks = ByteArray(16)
            Aes128.encryptBlock(w, sind, block, 0, ks, 0)
            val n = minOf(16, data.size - i)
            for (j in 0 until n) out[i + j] = (data[i + j].toInt() xor ks[j].toInt()).toByte()
            counter = (counter + 1) and 0xff
            i += 16
        }
        return out
    }

    private fun constantTimeEquals(a: ByteArray, b: ByteArray): Boolean {
        if (a.size != b.size) return false
        var diff = 0
        for (i in a.indices) diff = diff or (a[i].toInt() xor b[i].toInt())
        return diff == 0
    }
}
