package com.example.carwithin.ninebot

import android.content.Context
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/** 连接状态，直接给 Compose 渲染。 */
sealed interface NinebotState {
    data object Idle : NinebotState
    data object Scanning : NinebotState
    data object Connecting : NinebotState
    data class Handshaking(val sn: String) : NinebotState
    data class Connected(val vehicleName: String, val firmware: String) : NinebotState
    data class Error(val message: String) : NinebotState
}

/** 只读遥测，字段与协议寄存器一一对应。 */
data class NinebotTelemetry(
    val speedKmh: Double? = null,
    val powerWatts: Int? = null,
    val batteryPercent: Int? = null,
    val voltageVolts: Double? = null,
    val estimatedRangeKm: Double? = null,
    val remainingRangeKm: Double? = null,
    val tripMaxSpeedKmh: Double? = null,
    val tripDistanceKm: Double? = null,
    val tripDurationSec: Int? = null,
    val updatedAtMs: Long = 0L
) {
    val hasAny: Boolean
        get() = speedKmh != null || batteryPercent != null || voltageVolts != null || powerWatts != null
}

/**
 * 九号 BLE 只读客户端：连接 → 0x6005/0x6006 握手 → 轮询寄存器 → 解码遥测。
 * 不含任何写车辆动作的指令。
 */
class NinebotBleClient(context: Context) {

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val transport = NinebotBleTransport(context)

    private val _state = MutableStateFlow<NinebotState>(NinebotState.Idle)
    val state = _state.asStateFlow()

    private val _telemetry = MutableStateFlow(NinebotTelemetry())
    val telemetry = _telemetry.asStateFlow()

    private val _logs = MutableStateFlow<List<String>>(emptyList())
    val logs = _logs.asStateFlow()

    private var accumulator = FrameAccumulator()
    private var cipher: NinebotSessionCipher? = null
    private var credential: NinebotCredential? = null
    private var pollJob: Job? = null
    private var pendingRead: CompletableDeferred<ByteArray>? = null
    private var pendingRegister: Int = -1

    val devices = MutableStateFlow<List<NinebotDevice>>(emptyList())

    init {
        transport.onLog = { log(it) }
        transport.onDeviceFound = { device ->
            val current = devices.value
            if (current.none { it.address == device.address }) {
                devices.value = (current + device).sortedBy { it.name }
            }
        }
        transport.onConnected = { startHandshake() }
        transport.onDisconnected = { reason ->
            pollJob?.cancel()
            cipher = null
            pendingRead?.cancel()
            pendingRead = null
            _state.value = if (reason == null) NinebotState.Idle else NinebotState.Error(reason)
        }
        transport.onNotification = { chunk -> onNotification(chunk) }
    }

    fun startScan() {
        devices.value = emptyList()
        _state.value = NinebotState.Scanning
        transport.startScan()
    }

    fun stopScan() {
        transport.stopScan()
        if (_state.value is NinebotState.Scanning) _state.value = NinebotState.Idle
    }

    fun connect(device: NinebotDevice, credential: NinebotCredential) {
        if (!credential.isValid()) {
            _state.value = NinebotState.Error("凭证不完整：需要 SN 和 32 位十六进制 appEnc")
            return
        }
        this.credential = credential
        accumulator = FrameAccumulator()
        cipher = null
        _telemetry.value = NinebotTelemetry()
        _state.value = NinebotState.Connecting
        log("连接 ${device.name}（${device.address}）· SN=${credential.normalizedSn} · 密钥=${credential.masked}")
        transport.connect(device.address)
    }

    fun disconnect() {
        pollJob?.cancel()
        transport.disconnect()
        cipher = null
        pendingRead?.cancel()
        pendingRead = null
        _state.value = NinebotState.Idle
    }

    fun close() {
        disconnect()
        scope.cancel()
    }

    private fun startHandshake() {
        val cred = credential ?: return
        val challenge = NinebotHandshake.buildChallenge(cred.appEnc, System.currentTimeMillis() / 1000)
        handshakeNonce = challenge.nonce
        accumulator.encryptedMode = false
        _state.value = NinebotState.Handshaking(cred.normalizedSn)
        transport.write(challenge.frame)
        scope.launch {
            delay(HANDSHAKE_TIMEOUT_MS)
            if (_state.value is NinebotState.Handshaking) {
                _state.value = NinebotState.Error("握手超时，请确认凭证与车辆匹配")
                transport.disconnect()
            }
        }
    }

    private fun onNotification(chunk: ByteArray) {
        val cred = credential ?: return
        for (frame in accumulator.feed(chunk)) {
            try {
                when (_state.value) {
                    is NinebotState.Handshaking -> {
                        val info = NinebotHandshake.verifyResponse(frame, cred.normalizedSn, cred.appEnc, lastNonce())
                        cipher = NinebotSessionCipher(cred.normalizedSn, cred.appEnc)
                        accumulator.encryptedMode = true
                        _state.value = NinebotState.Connected(info.vehicleName, info.firmware)
                        log("握手成功：${info.vehicleName.ifEmpty { "九号车辆" }} · 固件 ${info.firmware.ifEmpty { "未知" }}")
                        startPolling()
                    }
                    is NinebotState.Connected -> {
                        val decrypted = cipher?.decryptFrame(frame) ?: continue
                        handleSessionFrame(decrypted.plain)
                    }
                    else -> Unit
                }
            } catch (e: NinebotException) {
                log("协议错误：${e.message}")
                _state.value = NinebotState.Error(e.message ?: "协议错误")
                transport.disconnect()
            }
        }
    }

    private var handshakeNonce: ByteArray? = null

    private fun lastNonce(): ByteArray = handshakeNonce ?: throw NinebotException("缺少握手随机数")

    private fun handleSessionFrame(plain: ByteArray) {
        if (plain.size < 7) return
        val register = plain[6].toInt() and 0xff
        if (register != pendingRegister) return
        val len = plain[2].toInt() and 0xff
        val end = minOf(7 + len, plain.size)
        if (end <= 7) return
        pendingRead?.complete(plain.copyOfRange(7, end))
    }

    private fun startPolling() {
        pollJob?.cancel()
        pollJob = scope.launch {
            val fields = listOf(
                PollField(SPEED_REG, 2, ::decodeSpeed),
                PollField(POWER_REG, 2, ::decodePower),
                PollField(BATTERY_REG, 2, ::decodeBattery),
                PollField(VOLTAGE_REG, 2, ::decodeVoltage)
            )
            var index = 0
            while (true) {
                val field = fields[index % fields.size]
                index++
                val payload = readRegister(field.register, field.length)
                if (payload != null) field.onPayload(payload)
                delay(POLL_INTERVAL_MS)
            }
        }
    }

    private suspend fun readRegister(register: Int, length: Int): ByteArray? {
        val session = cipher ?: return null
        val deferred = CompletableDeferred<ByteArray>()
        pendingRead = deferred
        pendingRegister = register
        val frame = session.buildRead(BOARD_DIS, register, length)
        transport.write(frame.wire)
        val result = withTimeoutOrNull(READ_TIMEOUT_MS) { deferred.await() }
        pendingRead = null
        pendingRegister = -1
        return result
    }

    private fun update(block: (NinebotTelemetry) -> NinebotTelemetry) {
        _telemetry.value = block(_telemetry.value)
    }

    private fun decodeSpeed(payload: ByteArray) {
        NinebotTelemetryDecoder.speedKmh(payload)?.let { value ->
            update { it.copy(speedKmh = value, updatedAtMs = System.currentTimeMillis()) }
        }
    }

    private fun decodePower(payload: ByteArray) {
        NinebotTelemetryDecoder.powerWatts(payload)?.let { value ->
            update { it.copy(powerWatts = value, updatedAtMs = System.currentTimeMillis()) }
        }
    }

    private fun decodeBattery(payload: ByteArray) {
        NinebotTelemetryDecoder.batteryPercent(payload)?.let { value ->
            update { it.copy(batteryPercent = value, updatedAtMs = System.currentTimeMillis()) }
        }
    }

    private fun decodeVoltage(payload: ByteArray) {
        NinebotTelemetryDecoder.voltageVolts(payload)?.let { value ->
            update { it.copy(voltageVolts = value, updatedAtMs = System.currentTimeMillis()) }
        }
    }

    private fun log(message: String) {
        _logs.value = (_logs.value + message).takeLast(60)
    }

    private class PollField(
        val register: Int,
        val length: Int,
        val onPayload: (ByteArray) -> Unit
    )

    private companion object {
        const val BOARD_DIS = 1
        const val SPEED_REG = 38
        const val POWER_REG = 189
        const val BATTERY_REG = 181
        const val VOLTAGE_REG = 51
        const val POLL_INTERVAL_MS = 600L
        const val READ_TIMEOUT_MS = 1_200L
        const val HANDSHAKE_TIMEOUT_MS = 8_000L
    }
}
