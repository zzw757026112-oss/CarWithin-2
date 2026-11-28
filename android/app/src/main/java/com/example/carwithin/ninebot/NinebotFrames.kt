package com.example.carwithin.ninebot

/** 九号 5A A5 帧的公共常量与工具。 */
internal object NinebotFrames {
    const val SYNC0 = 0x5A
    const val SYNC1 = 0xA5

    /** 帧尾校验：字节和取反，小端 2 字节。body 为去掉 5A A5 与校验和本身的部分。 */
    fun checksum(body: ByteArray): ByteArray {
        var sum = 0L
        for (b in body) sum = (sum + (b.toInt() and 0xff)) and 0xffffffffL
        val v = (sum.inv() and 0xffff).toInt()
        return byteArrayOf((v and 0xff).toByte(), ((v ushr 8) and 0xff).toByte())
    }

    /** TLV：[type][len][value...]，与固件侧一致。 */
    fun parseTlv(buf: ByteArray): LinkedHashMap<Int, ByteArray> {
        val out = LinkedHashMap<Int, ByteArray>()
        var i = 0
        while (i < buf.size) {
            require(i + 2 <= buf.size) { "malformed tlv" }
            val type = buf[i].toInt() and 0xff
            val len = buf[i + 1].toInt() and 0xff
            val end = i + 2 + len
            require(end <= buf.size) { "malformed tlv" }
            out[type] = buf.copyOfRange(i + 2, end)
            i = end
        }
        return out
    }

    fun hex(bytes: ByteArray, limit: Int = bytes.size): String {
        val sb = StringBuilder()
        for (i in 0 until minOf(limit, bytes.size)) sb.append(String.format("%02x", bytes[i]))
        return sb.toString()
    }

    fun unhex(text: String): ByteArray? {
        val s = text.trim().replace(" ", "").replace(":", "").replace("-", "")
        if (s.length % 2 != 0 || s.isEmpty()) return null
        return runCatching {
            ByteArray(s.length / 2) { i -> s.substring(i * 2, i * 2 + 2).toInt(16).toByte() }
        }.getOrNull()
    }
}

/**
 * 把 BLE 通知分片还原成完整帧。
 * 长度规则来自协议：明文握手帧 total = buf[2] + 9；会话加密帧 total = buf[2] + 13。
 */
internal class FrameAccumulator(private val maxBuffer: Int = 2048) {
    private var buffer = ByteArray(0)
    var encryptedMode: Boolean = false

    fun reset() {
        buffer = ByteArray(0)
        encryptedMode = false
    }

    fun feed(chunk: ByteArray): List<ByteArray> {
        if (chunk.isEmpty()) return emptyList()
        val merged = ByteArray(buffer.size + chunk.size)
        buffer.copyInto(merged, 0)
        chunk.copyInto(merged, buffer.size)
        buffer = if (merged.size > maxBuffer) merged.copyOfRange(merged.size - maxBuffer, merged.size) else merged

        val frames = ArrayList<ByteArray>()
        while (true) {
            val frame = next() ?: break
            frames.add(frame)
        }
        return frames
    }

    private fun next(): ByteArray? {
        val buf = buffer
        if (buf.size < 3) return null
        var start = -1
        for (i in 0 until buf.size - 1) {
            if ((buf[i].toInt() and 0xff) == NinebotFrames.SYNC0 && (buf[i + 1].toInt() and 0xff) == NinebotFrames.SYNC1) {
                start = i
                break
            }
        }
        if (start < 0) {
            buffer = if ((buf[buf.size - 1].toInt() and 0xff) == NinebotFrames.SYNC0) byteArrayOf(NinebotFrames.SYNC0.toByte()) else ByteArray(0)
            return null
        }
        if (start > 0) buffer = buf.copyOfRange(start, buf.size)
        val cur = buffer
        if (cur.size < 3) return null
        val total = (cur[2].toInt() and 0xff) + if (encryptedMode) 13 else 9
        if (cur.size < total) return null
        val frame = cur.copyOfRange(0, total)
        buffer = cur.copyOfRange(total, cur.size)
        return frame
    }
}
