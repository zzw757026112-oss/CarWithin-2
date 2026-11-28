package com.example.carwithin.ninebot

import java.security.MessageDigest

/**
 * AES-128 单块加密（纯软件实现，供 CCM/CTR 复用）。
 * 整个 BLE 协议只需要 ECB 单块能力，不需要分组模式。
 */
internal object Aes128 {
    private val sbox = intArrayOf(
        0x63, 0x7c, 0x77, 0x7b, 0xf2, 0x6b, 0x6f, 0xc5, 0x30, 0x01, 0x67, 0x2b, 0xfe, 0xd7, 0xab, 0x76,
        0xca, 0x82, 0xc9, 0x7d, 0xfa, 0x59, 0x47, 0xf0, 0xad, 0xd4, 0xa2, 0xaf, 0x9c, 0xa4, 0x72, 0xc0,
        0xb7, 0xfd, 0x93, 0x26, 0x36, 0x3f, 0xf7, 0xcc, 0x34, 0xa5, 0xe5, 0xf1, 0x71, 0xd8, 0x31, 0x15,
        0x04, 0xc7, 0x23, 0xc3, 0x18, 0x96, 0x05, 0x9a, 0x07, 0x12, 0x80, 0xe2, 0xeb, 0x27, 0xb2, 0x75,
        0x09, 0x83, 0x2c, 0x1a, 0x1b, 0x6e, 0x5a, 0xa0, 0x52, 0x3b, 0xd6, 0xb3, 0x29, 0xe3, 0x2f, 0x84,
        0x53, 0xd1, 0x00, 0xed, 0x20, 0xfc, 0xb1, 0x5b, 0x6a, 0xcb, 0xbe, 0x39, 0x4a, 0x4c, 0x58, 0xcf,
        0xd0, 0xef, 0xaa, 0xfb, 0x43, 0x4d, 0x33, 0x85, 0x45, 0xf9, 0x02, 0x7f, 0x50, 0x3c, 0x9f, 0xa8,
        0x51, 0xa3, 0x40, 0x8f, 0x92, 0x9d, 0x38, 0xf5, 0xbc, 0xb6, 0xda, 0x21, 0x10, 0xff, 0xf3, 0xd2,
        0xcd, 0x0c, 0x13, 0xec, 0x5f, 0x97, 0x44, 0x17, 0xc4, 0xa7, 0x7e, 0x3d, 0x64, 0x5d, 0x19, 0x73,
        0x60, 0x81, 0x4f, 0xdc, 0x22, 0x2a, 0x90, 0x88, 0x46, 0xee, 0xb8, 0x14, 0xde, 0x5e, 0x0b, 0xdb,
        0xe0, 0x32, 0x3a, 0x0a, 0x49, 0x06, 0x24, 0x5c, 0xc2, 0xd3, 0xac, 0x62, 0x91, 0x95, 0xe4, 0x79,
        0xe7, 0xc8, 0x37, 0x6d, 0x8d, 0xd5, 0x4e, 0xa9, 0x6c, 0x56, 0xf4, 0xea, 0x65, 0x7a, 0xae, 0x08,
        0xba, 0x78, 0x25, 0x2e, 0x1c, 0xa6, 0xb4, 0xc6, 0xe8, 0xdd, 0x74, 0x1f, 0x4b, 0xbd, 0x8b, 0x8a,
        0x70, 0x3e, 0xb5, 0x66, 0x48, 0x03, 0xf6, 0x0e, 0x61, 0x35, 0x57, 0xb9, 0x86, 0xc1, 0x1d, 0x9e,
        0xe1, 0xf8, 0x98, 0x11, 0x69, 0xd9, 0x8e, 0x94, 0x9b, 0x1e, 0x87, 0xe9, 0xce, 0x55, 0x28, 0xdf,
        0x8c, 0xa1, 0x89, 0x0d, 0xbf, 0xe6, 0x42, 0x68, 0x41, 0x99, 0x2d, 0x0f, 0xb0, 0x54, 0xbb, 0x16
    )

    private fun xt(x: Int) = ((x shl 1) xor (if (x and 0x80 != 0) 0x1b else 0)) and 0xff

    fun expandKey(key: ByteArray): IntArray {
        require(key.size == 16) { "AES-128 key must be 16 bytes" }
        val w = IntArray(176)
        for (i in 0 until 16) w[i] = key[i].toInt() and 0xff
        var rcon = 1
        var i = 16
        while (i < 176) {
            var t0 = w[i - 4]
            var t1 = w[i - 3]
            var t2 = w[i - 2]
            var t3 = w[i - 1]
            if (i and 15 == 0) {
                val a = sbox[t1]
                val b = sbox[t2]
                val c = sbox[t3]
                val d = sbox[t0]
                t0 = a xor rcon
                t1 = b
                t2 = c
                t3 = d
                rcon = xt(rcon)
            }
            w[i] = w[i - 16] xor t0
            w[i + 1] = w[i - 15] xor t1
            w[i + 2] = w[i - 14] xor t2
            w[i + 3] = w[i - 13] xor t3
            i += 4
        }
        return w
    }

    /** 加密 in[off, off+16) 写入 out[outOff, outOff+16)，零分配。 */
    fun encryptBlock(w: IntArray, sind: IntArray, inBuf: ByteArray, off: Int, out: ByteArray, outOff: Int) {
        for (r in 0 until 4) {
            for (c in 0 until 4) {
                sind[r * 4 + c] = (inBuf[off + r + 4 * c].toInt() and 0xff) xor w[4 * c + r]
            }
        }
        for (round in 1..10) {
            val ns = IntArray(16)
            for (r in 0 until 4) {
                for (c in 0 until 4) {
                    ns[r * 4 + c] = sbox[sind[r * 4 + ((c + r) and 3)]]
                }
            }
            if (round != 10) {
                for (c in 0 until 4) {
                    val a0 = ns[c]
                    val a1 = ns[4 + c]
                    val a2 = ns[8 + c]
                    val a3 = ns[12 + c]
                    val x0 = xt(a0)
                    val x1 = xt(a1)
                    val x2 = xt(a2)
                    val x3 = xt(a3)
                    sind[c] = x0 xor x1 xor a1 xor a2 xor a3
                    sind[4 + c] = a0 xor x1 xor x2 xor a2 xor a3
                    sind[8 + c] = a0 xor a1 xor x2 xor x3 xor a3
                    sind[12 + c] = x0 xor a0 xor a1 xor a2 xor x3
                }
            } else {
                ns.copyInto(sind)
            }
            val rk = round * 16
            for (r in 0 until 4) {
                for (c in 0 until 4) {
                    sind[r * 4 + c] = sind[r * 4 + c] xor w[rk + 4 * c + r]
                }
            }
        }
        for (r in 0 until 4) {
            for (c in 0 until 4) {
                out[outOff + r + 4 * c] = sind[r * 4 + c].toByte()
            }
        }
    }
}

internal object NinebotCrypto {
    fun sha1(data: ByteArray): ByteArray = MessageDigest.getInstance("SHA-1").digest(data)

    /**
     * RFC 3610 AES-CCM：无 AAD，nonce 8 字节（L=7），tag 16 字节。
     * 协议只用这一组参数，因此不做通用化。
     */
    fun ccmEncrypt(key: ByteArray, nonce: ByteArray, plain: ByteArray): ByteArray {
        require(key.size == 16)
        require(nonce.size == 8)
        require(plain.size <= 0xff)
        val w = Aes128.expandKey(key)
        val sind = IntArray(16)
        val blocks = (plain.size + 15) / 16
        val out = ByteArray(plain.size + 16)

        // CBC-MAC
        val b0 = ByteArray(16)
        b0[0] = (((16 - 2) / 2) shl 3 or (15 - nonce.size - 1)).toByte()
        nonce.copyInto(b0, 1)
        var mlen = plain.size.toLong()
        for (i in 0 until (15 - nonce.size)) {
            b0[15 - i] = (mlen and 0xff).toByte()
            mlen = mlen ushr 8
        }
        val x = ByteArray(16)
        Aes128.encryptBlock(w, sind, b0, 0, x, 0)
        var off = 0
        while (off < plain.size) {
            val blk = ByteArray(16)
            val n = minOf(16, plain.size - off)
            plain.copyInto(blk, 0, off, off + n)
            for (i in 0 until 16) blk[i] = (blk[i].toInt() xor x[i].toInt()).toByte()
            Aes128.encryptBlock(w, sind, blk, 0, x, 0)
            off += 16
        }
        val tag = x.copyOf(16)

        // CTR 加密正文
        for (b in 0 until blocks) {
            val a = counterBlock(nonce, (b + 1).toLong())
            val ks = ByteArray(16)
            Aes128.encryptBlock(w, sind, a, 0, ks, 0)
            val n = minOf(16, plain.size - b * 16)
            for (i in 0 until n) out[b * 16 + i] = (plain[b * 16 + i].toInt() xor ks[i].toInt()).toByte()
        }
        // 加密 tag
        val a0ks = ByteArray(16)
        Aes128.encryptBlock(w, sind, counterBlock(nonce, 0), 0, a0ks, 0)
        for (i in 0 until 16) out[plain.size + i] = (tag[i].toInt() xor a0ks[i].toInt()).toByte()
        return out
    }

    /** 校验并解密；tag 不匹配返回 null。 */
    fun ccmDecrypt(key: ByteArray, nonce: ByteArray, cipherAndTag: ByteArray): ByteArray? {
        if (key.size != 16 || nonce.size != 8 || cipherAndTag.size < 16) return null
        val w = Aes128.expandKey(key)
        val sind = IntArray(16)
        val plen = cipherAndTag.size - 16
        val a0ks = ByteArray(16)
        Aes128.encryptBlock(w, sind, counterBlock(nonce, 0), 0, a0ks, 0)
        val tag = ByteArray(16)
        for (i in 0 until 16) tag[i] = (cipherAndTag[plen + i].toInt() xor a0ks[i].toInt()).toByte()

        val plain = ByteArray(plen)
        val blocks = (plen + 15) / 16
        for (b in 0 until blocks) {
            val ks = ByteArray(16)
            Aes128.encryptBlock(w, sind, counterBlock(nonce, (b + 1).toLong()), 0, ks, 0)
            val n = minOf(16, plen - b * 16)
            for (i in 0 until n) plain[b * 16 + i] = (cipherAndTag[b * 16 + i].toInt() xor ks[i].toInt()).toByte()
        }
        val b0 = ByteArray(16)
        b0[0] = (((16 - 2) / 2) shl 3 or (15 - nonce.size - 1)).toByte()
        nonce.copyInto(b0, 1)
        var mlen = plen.toLong()
        for (i in 0 until (15 - nonce.size)) {
            b0[15 - i] = (mlen and 0xff).toByte()
            mlen = mlen ushr 8
        }
        val x = ByteArray(16)
        Aes128.encryptBlock(w, sind, b0, 0, x, 0)
        var off = 0
        while (off < plen) {
            val blk = ByteArray(16)
            val n = minOf(16, plen - off)
            plain.copyInto(blk, 0, off, off + n)
            for (i in 0 until 16) blk[i] = (blk[i].toInt() xor x[i].toInt()).toByte()
            Aes128.encryptBlock(w, sind, blk, 0, x, 0)
            off += 16
        }
        for (i in 0 until 16) if (x[i] != tag[i]) return null
        return plain
    }

    private fun counterBlock(nonce: ByteArray, counter: Long): ByteArray {
        val b = ByteArray(16)
        b[0] = (15 - nonce.size - 1).toByte()
        nonce.copyInto(b, 1)
        var c = counter
        for (i in 0 until (15 - nonce.size)) {
            b[15 - i] = (c and 0xff).toByte()
            c = c ushr 8
        }
        return b
    }
}
