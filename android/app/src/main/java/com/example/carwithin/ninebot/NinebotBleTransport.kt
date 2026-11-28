package com.example.carwithin.ninebot

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import java.util.ArrayDeque
import java.util.UUID

data class NinebotDevice(val name: String, val address: String)

/**
 * Android GATT 传输层，只负责「扫描 / 连接 / 收发字节」。
 * 协议解析全部在 NinebotBleClient 里，方便 iOS 端复用同一套逻辑。
 */
@SuppressLint("MissingPermission")
class NinebotBleTransport(context: Context) {

    var onNotification: ((ByteArray) -> Unit)? = null
    var onConnected: (() -> Unit)? = null
    var onDisconnected: ((String?) -> Unit)? = null
    var onLog: ((String) -> Unit)? = null
    var onDeviceFound: ((NinebotDevice) -> Unit)? = null

    private val appContext = context.applicationContext
    private val handler = Handler(Looper.getMainLooper())
    private val adapter: BluetoothAdapter? =
        (appContext.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter

    private var gatt: BluetoothGatt? = null
    private var writeChar: BluetoothGattCharacteristic? = null
    private var scanning = false
    private var mtu = 23
    private val writeQueue = ArrayDeque<ByteArray>()
    private var writing = false

    val isBluetoothEnabled: Boolean get() = adapter?.isEnabled == true

    fun startScan() {
        val scanner = adapter?.bluetoothLeScanner ?: run {
            onLog?.invoke("蓝牙未开启或设备不支持 BLE")
            return
        }
        if (scanning) return
        scanning = true
        val settings = ScanSettings.Builder()
            .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
            .build()
        scanner.startScan(null, settings, scanCallback)
        handler.postDelayed({ stopScan() }, SCAN_TIMEOUT_MS)
    }

    fun stopScan() {
        if (!scanning) return
        scanning = false
        runCatching { adapter?.bluetoothLeScanner?.stopScan(scanCallback) }
    }

    fun connect(address: String) {
        stopScan()
        disconnect()
        val device = adapter?.getRemoteDevice(address) ?: run {
            onLog?.invoke("无法获取设备 $address")
            return
        }
        gatt = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            device.connectGatt(appContext, false, gattCallback, TRANSPORT_LE)
        } else {
            device.connectGatt(appContext, false, gattCallback)
        }
    }

    fun disconnect() {
        writeQueue.clear()
        writing = false
        runCatching { gatt?.disconnect() }
        runCatching { gatt?.close() }
        gatt = null
        writeChar = null
    }

    /** 按 MTU 切片顺序写入，避免连续 write 覆盖。 */
    fun write(data: ByteArray) {
        if (writeChar == null) {
            onLog?.invoke("连接尚未就绪，丢弃一帧")
            return
        }
        val chunk = (mtu - 3).coerceAtLeast(20)
        var offset = 0
        while (offset < data.size) {
            val end = minOf(offset + chunk, data.size)
            writeQueue.add(data.copyOfRange(offset, end))
            offset = end
        }
        pumpWrite()
    }

    private fun pumpWrite() {
        if (writing) return
        val next = writeQueue.poll() ?: return
        val characteristic = writeChar ?: return
        val current = gatt ?: return
        writing = true
        characteristic.writeType = BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
        characteristic.value = next
        if (!current.writeCharacteristic(characteristic)) {
            writing = false
            onLog?.invoke("写入失败")
        }
    }

    private val scanCallback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            val name = result.scanRecord?.deviceName ?: result.device.name ?: return
            val address = result.device.address ?: return
            onDeviceFound?.invoke(NinebotDevice(name, address))
        }

        override fun onScanFailed(errorCode: Int) {
            scanning = false
            onLog?.invoke("扫描失败（code=$errorCode）")
        }
    }

    private val gattCallback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
                gatt = g
                g.requestMtu(REQUEST_MTU)
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                disconnect()
                onDisconnected?.invoke(if (status == BluetoothGatt.GATT_SUCCESS) null else "GATT 断开（status=$status）")
            }
        }

        override fun onMtuChanged(g: BluetoothGatt, newMtu: Int, status: Int) {
            mtu = if (status == BluetoothGatt.GATT_SUCCESS) newMtu else 23
            g.discoverServices()
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            if (status != BluetoothGatt.GATT_SUCCESS) {
                onDisconnected?.invoke("服务发现失败（status=$status）")
                return
            }
            val service = g.getService(UUID.fromString(NinebotNus.SERVICE)) ?: run {
                onDisconnected?.invoke("该设备不是九号 NUS 通道")
                return
            }
            val notify = service.getCharacteristic(UUID.fromString(NinebotNus.NOTIFY))
            val write = service.getCharacteristic(UUID.fromString(NinebotNus.WRITE))
            if (notify == null || write == null) {
                onDisconnected?.invoke("缺少 NUS 特征值")
                return
            }
            writeChar = write
            g.setCharacteristicNotification(notify, true)
            val descriptor = notify.getDescriptor(UUID.fromString(NinebotNus.CCCD))
            if (descriptor != null) {
                descriptor.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                g.writeDescriptor(descriptor)
            }
            onConnected?.invoke()
        }

        override fun onCharacteristicWrite(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int) {
            writing = false
            pumpWrite()
        }

        override fun onCharacteristicChanged(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic) {
            if (characteristic.uuid.toString().equals(NinebotNus.NOTIFY, ignoreCase = true)) {
                onNotification?.invoke(characteristic.value ?: return)
            }
        }

        override fun onCharacteristicChanged(
            g: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
            value: ByteArray
        ) {
            if (characteristic.uuid.toString().equals(NinebotNus.NOTIFY, ignoreCase = true)) {
                onNotification?.invoke(value)
            }
        }
    }

    private companion object {
        const val SCAN_TIMEOUT_MS = 12_000L
        const val REQUEST_MTU = 517
        const val TRANSPORT_LE = 2 // BluetoothDevice.TRANSPORT_LE
    }
}

internal object NinebotNus {
    const val SERVICE = "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
    const val WRITE = "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
    const val NOTIFY = "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"
    const val CCCD = "00002902-0000-1000-8000-00805F9B34FB"
}
