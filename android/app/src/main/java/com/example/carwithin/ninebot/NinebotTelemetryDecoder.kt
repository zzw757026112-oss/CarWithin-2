package com.example.carwithin.ninebot

/**
 * 寄存器回包 → 物理量的解码规则。
 * 独立成纯函数，方便单测；规则与车辆上官方 App 的读数保持一致：
 * 小端 16 位原值，车速/电压等按比例换算，电压窗外的读数视为寄存器不适用。
 */
object NinebotTelemetryDecoder {
    const val VOLTAGE_MIN = 25.0
    const val VOLTAGE_MAX = 115.0

    /** 小端 16 位；长度不足返回 null。 */
    fun rawU16(payload: ByteArray): Int? {
        if (payload.size < 2) return null
        return ((payload[1].toInt() and 0xff) shl 8) or (payload[0].toInt() and 0xff)
    }

    fun speedKmh(payload: ByteArray): Double? = rawU16(payload)?.let { it * 0.1 }

    /** 功率为有符号 16 位：负值代表回充。 */
    fun powerWatts(payload: ByteArray): Int? = rawU16(payload)?.let { it.toShort().toInt() }

    fun batteryPercent(payload: ByteArray): Int? = rawU16(payload)?.let { it.coerceIn(0, 100) }

    /** 电压 = 原值 × 0.01V；落在 25~115V 之外说明该寄存器不适用，返回 null。 */
    fun voltageVolts(payload: ByteArray): Double? {
        val volts = rawU16(payload)?.let { it * 0.01 } ?: return null
        return if (volts < VOLTAGE_MIN || volts > VOLTAGE_MAX) null else volts
    }

    /** 续航/里程类寄存器统一按 0.1 换算。 */
    fun tenth(payload: ByteArray): Double? = rawU16(payload)?.let { it * 0.1 }

    fun seconds(payload: ByteArray): Int? = rawU16(payload)
}
