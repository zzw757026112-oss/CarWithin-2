// SPDX-License-Identifier: AGPL-3.0-only
#if os(iOS) && canImport(SwiftUI)
import SwiftUI
import Foundation

/// 九号蓝牙设置页：凭证导入 + 扫描连接 + 只读遥测。
public struct NinebotSettingsView: View {
    @StateObject private var client = NinebotBLEClient()
    @State private var sn: String = NinebotCredentialStore.load()?.normalizedSN ?? ""
    @State private var credentialText: String = NinebotCredentialStore.load()?.appEncHex ?? ""
    @State private var message: String?

    public init() {}

    public var body: some View {
        List {
            Section {
                TextField("车辆 SN", text: $sn)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                TextField("离线凭证（32 位十六进制或授权 JSON）", text: $credentialText, axis: .vertical)
                    .lineLimit(2...4)
                    .autocorrectionDisabled()
            } header: {
                Text("凭证")
            } footer: {
                Text("只读连接：仅读取车速、功率、电量、电压，不向车辆写入任何参数。凭证存入 Keychain。")
            }

            Section {
                Button("保存凭证") { save() }
                Button("扫描车辆") { scan() }
                if case .scanning = client.state {
                    Button("停止扫描", role: .cancel) { client.stopScan() }
                }
            }

            if let message {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }

            if !client.devices.isEmpty {
                Section("附近设备") {
                    ForEach(client.devices) { device in
                        Button {
                            connect(device)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name)
                                Text(device.id.uuidString).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            Section("连接状态") {
                Text(statusText)
                if client.telemetry.hasAny {
                    row("车速", client.telemetry.speedKmh.map { String(format: "%.1f km/h", $0) })
                    row("功率", client.telemetry.powerWatts.map { "\($0) W" })
                    row("电量", client.telemetry.batteryPercent.map { "\($0) %" })
                    row("电压", client.telemetry.voltageVolts.map { String(format: "%.1f V", $0) })
                }
                if case .connected = client.state {
                    Button("断开连接", role: .destructive) { client.disconnect() }
                }
            }

            if !client.logs.isEmpty {
                Section("日志") {
                    ForEach(Array(client.logs.suffix(12).enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("九号蓝牙")
        .onAppear { client.prepare() }
    }

    private var statusText: String {
        switch client.state {
        case .idle: return "未连接"
        case .scanning: return "正在扫描…"
        case .connecting: return "正在连接…"
        case .handshaking(let sn): return "正在握手（SN=\(sn)）"
        case .connected(let vehicle, _): return "已连接：\(vehicle.isEmpty ? "九号车辆" : vehicle)"
        case .failed(let reason): return "错误：\(reason)"
        }
    }

    @ViewBuilder
    private func row(_ title: String, _ value: String?) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value ?? "--").foregroundStyle(.secondary)
        }
    }

    private func parseCredential() -> NinebotCredential? {
        do {
            let credential = try NinebotCredentialParser.parse(credentialText, sn: sn)
            sn = credential.normalizedSN
            credentialText = credential.appEncHex
            return credential
        } catch {
            message = error.localizedDescription
            return nil
        }
    }

    private func save() {
        guard let credential = parseCredential() else { return }
        do {
            try NinebotCredentialStore.save(credential)
            message = "已保存到 Keychain"
        } catch {
            message = error.localizedDescription
        }
    }

    private func scan() {
        guard parseCredential() != nil else { return }
        message = nil
        client.startScan()
    }

    private func connect(_ device: NinebotDevice) {
        guard let credential = parseCredential() else { return }
        try? NinebotCredentialStore.save(credential)
        message = nil
        client.connect(device, credential: credential)
    }
}
#endif

#if os(iOS) && canImport(UIKit)
import UIKit

/// 给 UIKit 界面用的入口：把九号蓝牙页包成可 push/present 的控制器。
public enum NinebotSettingsEntry {
    public static func makeHostingController() -> UIViewController {
        UIHostingController(rootView: NavigationStack { NinebotSettingsView() })
    }
}
#endif
