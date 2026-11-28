package com.example.carwithin.ninebot

import android.Manifest
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp

/**
 * 九号蓝牙设置页：凭证导入 + 扫描连接 + 只读遥测。
 * 不含任何写车辆参数的入口。
 */
@Composable
fun NinebotScreen(client: NinebotBleClient, store: NinebotCredentialStore, onBack: () -> Unit) {
    val context = LocalContext.current
    val state by client.state.collectAsState()
    val telemetry by client.telemetry.collectAsState()
    val logs by client.logs.collectAsState()
    val devices by client.devices.collectAsState()

    val saved = remember { store.load() }
    var sn by rememberSaveable { mutableStateOf(saved?.normalizedSn ?: "") }
    var credentialText by rememberSaveable { mutableStateOf(saved?.appEncHex ?: "") }
    var message by remember { mutableStateOf<String?>(null) }

    val permissionLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { granted ->
        if (granted.values.all { it }) client.startScan()
        else message = "缺少蓝牙权限，无法扫描车辆"
    }

    fun requiredPermissions(): Array<String> =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
        } else {
            arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
        }

    Column(
        Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
            TextButton(onClick = onBack) { Text("返回") }
            Text("九号蓝牙", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)
        }

        Text(
            "只读连接：读取车速、功率、电量、电压，不会向车辆写入任何参数。凭证据仅使用一次。",
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )

        OutlinedTextField(
            value = sn,
            onValueChange = { sn = it.uppercase() },
            label = { Text("车辆 SN") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        OutlinedTextField(
            value = credentialText,
            onValueChange = { credentialText = it },
            label = { Text("离线凭证（32 位十六进制或授权 JSON）") },
            modifier = Modifier.fillMaxWidth(),
        )

        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Button(onClick = {
                message = try {
                    val credential = NinebotCredentialParser.parse(credentialText, sn)
                    store.save(credential)
                    sn = credential.normalizedSn
                    credentialText = credential.appEncHex
                    "已加密保存到本机（Keystore）"
                } catch (e: NinebotException) {
                    e.message
                }
            }) { Text("保存凭证") }

            Button(onClick = {
                val credential = try {
                    NinebotCredentialParser.parse(credentialText, sn)
                } catch (e: NinebotException) {
                    message = e.message
                    return@Button
                }
                sn = credential.normalizedSn
                message = null
                permissionLauncher.launch(requiredPermissions())
            }) { Text("扫描车辆") }
        }

        message?.let {
            Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.primary)
        }

        if (devices.isNotEmpty()) {
            HorizontalDivider()
            Text("附近设备", style = MaterialTheme.typography.titleSmall)
            devices.forEach { device ->
                Row(
                    Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = androidx.compose.ui.Alignment.CenterVertically,
                ) {
                    Column {
                        Text(device.name, style = MaterialTheme.typography.bodyMedium)
                        Text(device.address, style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    Button(onClick = {
                        val credential = try {
                            NinebotCredentialParser.parse(credentialText, sn)
                        } catch (e: NinebotException) {
                            message = e.message
                            return@Button
                        }
                        store.save(credential)
                        client.connect(device, credential)
                    }) { Text("连接") }
                }
            }
        }

        HorizontalDivider()
        Text("连接状态", style = MaterialTheme.typography.titleSmall)
        Text(
            when (val s = state) {
                is NinebotState.Idle -> "未连接"
                is NinebotState.Scanning -> "正在扫描…"
                is NinebotState.Connecting -> "正在连接…"
                is NinebotState.Handshaking -> "正在握手（SN=${s.sn}）"
                is NinebotState.Connected -> "已连接：${s.vehicleName.ifEmpty { "九号车辆" }}"
                is NinebotState.Error -> "错误：${s.message}"
            },
            style = MaterialTheme.typography.bodyMedium,
        )

        if (telemetry.hasAny) {
            HorizontalDivider()
            Text("实时数据", style = MaterialTheme.typography.titleSmall)
            TelemetryRow("车速", telemetry.speedKmh?.let { String.format("%.1f km/h", it) })
            TelemetryRow("功率", telemetry.powerWatts?.let { "$it W" })
            TelemetryRow("电量", telemetry.batteryPercent?.let { "$it %" })
            TelemetryRow("电压", telemetry.voltageVolts?.let { String.format("%.1f V", it) })
        }

        if (state is NinebotState.Connected || state is NinebotState.Handshaking) {
            TextButton(onClick = { client.disconnect() }) { Text("断开连接") }
        }

        if (logs.isNotEmpty()) {
            HorizontalDivider()
            Text("日志", style = MaterialTheme.typography.titleSmall)
            logs.takeLast(12).forEach {
                Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}

@Composable
private fun TelemetryRow(label: String, value: String?) {
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
        Text(label, style = MaterialTheme.typography.bodyMedium)
        Text(value ?: "--", style = MaterialTheme.typography.bodyMedium)
    }
}
