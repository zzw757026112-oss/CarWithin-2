package com.example.carwithin.ninebot

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import org.json.JSONObject
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * 一辆车的离线凭证：SN + 16 字节 appEnc（协议里 0x6005 的 CCM 密钥）。
 * 同一个凭证里可能带云端下发的有效期字段，这里只保留、不参与校验。
 */
data class NinebotCredential(
    val sn: String,
    val appEncHex: String,
    val efTimestampSec: Double? = null,
    val exTime: Double? = null,
    val reTime: Double? = null
) {
    val appEnc: ByteArray
        get() = requireNotNull(NinebotFrames.unhex(appEncHex)) { "appEnc 不是合法十六进制" }

    val normalizedSn: String get() = sn.trim().uppercase()

    val masked: String
        get() = if (appEncHex.length >= 8) {
            appEncHex.take(4) + "****" + appEncHex.takeLast(4)
        } else "****"

    fun isValid(): Boolean = normalizedSn.length >= 8 && appEncHex.length == 32 &&
        NinebotFrames.unhex(appEncHex)?.size == 16

    fun toJson(): JSONObject = JSONObject().apply {
        put("sn", normalizedSn)
        put("appEncHex", appEncHex.lowercase())
        efTimestampSec?.let { put("efTimestampSec", it) }
        exTime?.let { put("exTimeRaw", it) }
        reTime?.let { put("reTimeMinutes", it) }
    }

    companion object {
        fun fromJson(json: JSONObject): NinebotCredential = NinebotCredential(
            sn = json.getString("sn"),
            appEncHex = json.getString("appEncHex"),
            efTimestampSec = if (json.has("efTimestampSec")) json.getDouble("efTimestampSec") else null,
            exTime = if (json.has("exTimeRaw")) json.getDouble("exTimeRaw") else null,
            reTime = if (json.has("reTimeMinutes")) json.getDouble("reTimeMinutes") else null
        )
    }
}

/** 把用户输入（32 位 hex 或整段 JSON）解析成凭证。SN 单独一个输入框时走 hex 分支。 */
object NinebotCredentialParser {

    fun parse(input: String, sn: String): NinebotCredential {
        val text = input.trim()
        if (text.isEmpty()) throw NinebotException("请输入 32 位十六进制离线凭证或完整授权 JSON")

        if (text.startsWith("{")) {
            val root = runCatching { JSONObject(text) }.getOrElse { throw NinebotException("授权 JSON 格式错误") }
            val body = root.optJSONObject("data") ?: root
            val appEncRaw = body.optString("appEnc").takeIf { it.isNotEmpty() }
                ?: throw NinebotException("JSON 里缺少 appEnc")
            val snRaw = body.optString("sn").takeIf { it.isNotEmpty() } ?: sn
            val hex = normalizeHex(appEncRaw)
            val merged = NinebotCredential(
                sn = snRaw,
                appEncHex = hex,
                efTimestampSec = optDouble(body, "efTimestamp")?.let { if (it > 1.0E10) it / 1000.0 else it },
                exTime = optDouble(body, "exTime"),
                reTime = optDouble(body, "reTime")
            )
            if (!merged.isValid()) throw NinebotException("JSON 解析出的 SN 或凭证长度不合法")
            return merged
        }

        val hex = normalizeHex(text)
        val merged = NinebotCredential(sn = sn, appEncHex = hex)
        if (!merged.isValid()) throw NinebotException("凭证必须是 32 位十六进制（16 字节），且 SN 不能为空")
        return merged
    }

    private fun optDouble(json: JSONObject, key: String): Double? =
        if (json.has(key)) json.optDouble(key, Double.NaN).takeIf { !it.isNaN() } else null

    private fun normalizeHex(raw: String): String {
        val cleaned = raw.trim().removePrefix("0x").replace(" ", "").replace(":", "").replace("-", "").lowercase()
        if (cleaned.length != 32) throw NinebotException("凭证必须是 32 位十六进制（16 字节）")
        val bytes = NinebotFrames.unhex(cleaned) ?: throw NinebotException("凭证包含非法十六进制字符")
        if (bytes.size != 16) throw NinebotException("凭证必须是 16 字节")
        return cleaned
    }
}

/**
 * 凭证落盘：Android Keystore 生成的 AES-GCM 密钥加密后存 SharedPreferences，
 * 磁盘上只有密文，卸载重装即失效。
 */
class NinebotCredentialStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun load(): NinebotCredential? {
        val blob = prefs.getString(KEY, null) ?: return null
        return runCatching {
            val parts = blob.split(":")
            if (parts.size != 2) return null
            val iv = Base64.decode(parts[0], Base64.NO_WRAP)
            val data = Base64.decode(parts[1], Base64.NO_WRAP)
            val cipher = Cipher.getInstance(TRANSFORM)
            cipher.init(Cipher.DECRYPT_MODE, secretKey(), GCMParameterSpec(128, iv))
            NinebotCredential.fromJson(JSONObject(String(cipher.doFinal(data), Charsets.UTF_8)))
        }.getOrNull()
    }

    fun save(credential: NinebotCredential) {
        val cipher = Cipher.getInstance(TRANSFORM)
        cipher.init(Cipher.ENCRYPT_MODE, secretKey())
        val data = cipher.doFinal(credential.toJson().toString().toByteArray(Charsets.UTF_8))
        val blob = Base64.encodeToString(cipher.iv, Base64.NO_WRAP) + ":" + Base64.encodeToString(data, Base64.NO_WRAP)
        prefs.edit().putString(KEY, blob).apply()
    }

    fun clear() {
        prefs.edit().remove(KEY).apply()
    }

    private fun secretKey(): SecretKey {
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (keyStore.getEntry(ALIAS, null) as? KeyStore.SecretKeyEntry)?.let { return it.secretKey }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        generator.init(
            KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()
        )
        return generator.generateKey()
    }

    private companion object {
        const val PREFS = "ninebot_creds"
        const val KEY = "v3_creds_enc_v1"
        const val ALIAS = "carwithin_ninebot_creds"
        const val TRANSFORM = "AES/GCM/NoPadding"
    }
}
