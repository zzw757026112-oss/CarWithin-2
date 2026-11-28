// SPDX-License-Identifier: AGPL-3.0-only
#if canImport(CoreBluetooth)
import CoreBluetooth
import Foundation

public struct NinebotDevice: Identifiable, Hashable {
    public let id: UUID
    public let name: String
}

public struct NinebotTelemetry: Equatable {
    public var speedKmh: Double?
    public var powerWatts: Int?
    public var batteryPercent: Int?
    public var voltageVolts: Double?
    public var updatedAt: Date?

    public var hasAny: Bool {
        speedKmh != nil || powerWatts != nil || batteryPercent != nil || voltageVolts != nil
    }
}

public enum NinebotConnectionState: Equatable {
    case idle
    case scanning
    case connecting
    case handshaking(sn: String)
    case connected(vehicle: String, firmware: String)
    case failed(String)
}

/// 九号 BLE 只读客户端：连接 → 0x6005/0x6006 握手 → 轮询寄存器 → 解码遥测。
/// 只发读寄存器请求，不包含任何写车辆参数的指令。
/// 注意：不标注 @MainActor，避免 @StateObject 默认值在非隔离上下文初始化时报
/// "call to main actor-isolated initializer"；回调统一用 Task { @MainActor in } 回到主线程。
public final class NinebotBLEClient: NSObject, ObservableObject {
    @Published public private(set) var state: NinebotConnectionState = .idle
    @Published public private(set) var telemetry = NinebotTelemetry()
    @Published public private(set) var devices: [NinebotDevice] = []
    @Published public private(set) var logs: [String] = []

    private enum UUIDs {
        static let service = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
        static let write = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
        static let notify = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    }

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var accumulator = NinebotFrameAccumulator()
    private var cipher: NinebotSessionCipher?
    private var credential: NinebotCredential?
    private var handshakeNonce: [UInt8]?
    private var pendingRead: CheckedContinuation<[UInt8]?, Never>?
    private var pendingRegister: Int = -1
    private var pollTask: Task<Void, Never>?
    private var handshakeTimeout: Task<Void, Never>?

    private static let boardDIS = 1
    private static let speedReg = 38
    private static let powerReg = 189
    private static let batteryReg = 181
    private static let voltageReg = 51

    public override init() {
        super.init()
    }

    public func prepare() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main)
    }

    public func startScan() {
        prepare()
        guard let central, central.state == .poweredOn else {
            state = .failed("请开启蓝牙并允许 CarWithin 使用蓝牙")
            return
        }
        devices = []
        state = .scanning
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self, self.state == .scanning else { return }
            self.central?.stopScan()
            self.state = .idle
        }
    }

    public func stopScan() {
        central?.stopScan()
        if state == .scanning { state = .idle }
    }

    public func connect(_ device: NinebotDevice, credential: NinebotCredential) {
        guard credential.isValid, credential.appEnc != nil else {
            state = .failed("凭证不完整：需要 SN 和 32 位十六进制 appEnc")
            return
        }
        prepare()
        guard let central else { return }
        central.stopScan()
        self.credential = credential
        accumulator = NinebotFrameAccumulator()
        cipher = nil
        telemetry = NinebotTelemetry()
        state = .connecting
        log("连接 \(device.name) · SN=\(credential.normalizedSN) · 密钥=\(credential.masked)")
        guard let target = central.retrievePeripherals(withIdentifiers: [device.id]).first else {
            state = .failed("设备已不可用，请重新扫描")
            return
        }
        peripheral = target
        target.delegate = self
        central.connect(target, options: nil)
    }

    public func disconnect() {
        pollTask?.cancel()
        handshakeTimeout?.cancel()
        if let peripheral, let central { central.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        writeCharacteristic = nil
        cipher = nil
        state = .idle
    }

    // MARK: 握手与轮询

    private func sendChallenge() {
        guard let credential, let appEnc = credential.appEnc, let peripheral, let writeCharacteristic else { return }
        do {
            let challenge = try NinebotV3.buildChallenge(
                appEnc: appEnc,
                unixSec: Int64(Date().timeIntervalSince1970),
                nonce: NinebotV3.randomNonce()
            )
            handshakeNonce = challenge.nonce
            accumulator.encryptedMode = false
            state = .handshaking(sn: credential.normalizedSN)
            write(Data(challenge.frame), to: writeCharacteristic, on: peripheral)
            handshakeTimeout?.cancel()
            handshakeTimeout = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard let self, case .handshaking = self.state else { return }
                self.state = .failed("握手超时，请确认凭证与车辆匹配")
                self.disconnect()
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func handleHandshakeFrame(_ frame: [UInt8]) {
        guard let credential, let appEnc = credential.appEnc, let nonce = handshakeNonce else { return }
        do {
            let info = try NinebotV3.verifyResponse(frame: frame, sn: credential.normalizedSN, appEnc: appEnc, nonce: nonce)
            cipher = try NinebotSessionCipher(sn: credential.normalizedSN, appEnc: appEnc)
            accumulator.encryptedMode = true
            handshakeTimeout?.cancel()
            state = .connected(vehicle: info.vehicleName, firmware: info.firmware)
            log("握手成功：\(info.vehicleName.isEmpty ? "九号车辆" : info.vehicleName) · 固件 \(info.firmware.isEmpty ? "未知" : info.firmware)")
            startPolling()
        } catch {
            state = .failed(error.localizedDescription)
            disconnect()
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            let fields = [
                (Self.speedReg, 2), (Self.powerReg, 2), (Self.batteryReg, 2), (Self.voltageReg, 2)
            ]
            var index = 0
            while !Task.isCancelled {
                guard let self, self.cipher != nil else { return }
                let field = fields[index % fields.count]
                index += 1
                if let payload = await self.readRegister(field.0, length: field.1) {
                    self.decode(payload, register: field.0)
                }
                try? await Task.sleep(nanoseconds: 600_000_000)
            }
        }
    }

    private func readRegister(_ register: Int, length: Int) async -> [UInt8]? {
        guard let cipher, let peripheral, let writeCharacteristic else { return nil }
        let wire = cipher.buildRead(board: Self.boardDIS, register: register, length: length)
        let payload: [UInt8]? = await withCheckedContinuation { continuation in
            pendingRegister = register
            pendingRead = continuation
            write(Data(wire.bytes), to: writeCharacteristic, on: peripheral)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                self?.timeoutPending(register)
            }
        }
        pendingRead = nil
        pendingRegister = -1
        return payload
    }

    private func timeoutPending(_ register: Int) {
        guard pendingRegister == register, let continuation = pendingRead else { return }
        pendingRead = nil
        pendingRegister = -1
        continuation.resume(returning: nil)
    }

    private func handleSessionFrame(_ frame: [UInt8]) {
        guard let cipher else { return }
        do {
            let decrypted = try cipher.decryptFrame(frame)
            let plain = decrypted.plain
            guard plain.count >= 7 else { return }
            let register = Int(plain[6])
            guard register == pendingRegister else { return }
            let length = Int(plain[2])
            let end = min(7 + length, plain.count)
            guard end > 7 else { return }
            let payload = Array(plain[7..<end])
            let continuation = pendingRead
            pendingRead = nil
            pendingRegister = -1
            continuation?.resume(returning: payload)
        } catch {
            log("协议错误：\(error.localizedDescription)")
            state = .failed(error.localizedDescription)
            disconnect()
        }
    }

    private func decode(_ payload: [UInt8], register: Int) {
        guard payload.count >= 2 else { return }
        let raw = Int(payload[1]) << 8 | Int(payload[0])
        switch register {
        case Self.speedReg:
            telemetry.speedKmh = Double(raw) * 0.1
        case Self.powerReg:
            telemetry.powerWatts = Int(Int16(bitPattern: UInt16(raw)))
        case Self.batteryReg:
            telemetry.batteryPercent = min(max(raw, 0), 100)
        case Self.voltageReg:
            let volts = Double(raw) * 0.01
            // 25~115V 之外视为该寄存器不适用，丢弃避免显示假电压
            if volts < 25 || volts > 115 { return }
            telemetry.voltageVolts = volts
        default:
            return
        }
        telemetry.updatedAt = Date()
    }

    private func write(_ data: Data, to characteristic: CBCharacteristic, on peripheral: CBPeripheral) {
        let limit = max(20, peripheral.maximumWriteValueLength(for: .withoutResponse))
        var offset = 0
        while offset < data.count {
            let end = min(offset + limit, data.count)
            peripheral.writeValue(data.subdata(in: offset..<end), for: characteristic, type: .withoutResponse)
            offset = end
        }
    }

    private func log(_ message: String) {
        logs = Array((logs + [message]).suffix(60))
    }
}

extension NinebotBLEClient: CBCentralManagerDelegate {
    public nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            if central.state != .poweredOn, self.state == .scanning || self.state == .connecting {
                self.state = .failed("蓝牙不可用（\(central.state.rawValue)）")
            }
        }
    }

    public nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
        guard let name, !name.isEmpty else { return }
        Task { @MainActor in
            if !self.devices.contains(where: { $0.id == peripheral.identifier }) {
                self.devices.append(NinebotDevice(id: peripheral.identifier, name: name))
                self.devices.sort { $0.name < $1.name }
            }
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        peripheral.discoverServices([UUIDs.service])
    }

    public nonisolated func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in self.state = .failed(error?.localizedDescription ?? "连接失败") }
    }

    public nonisolated func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            self.pollTask?.cancel()
            self.cipher = nil
            if case .failed = self.state { return }
            self.state = error.map { .failed($0.localizedDescription) } ?? .idle
        }
    }
}

extension NinebotBLEClient: CBPeripheralDelegate {
    public nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == UUIDs.service }) else {
            Task { @MainActor in self.state = .failed("该设备不是九号 NUS 通道") }
            return
        }
        peripheral.discoverCharacteristics([UUIDs.write, UUIDs.notify], for: service)
    }

    public nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard error == nil else { return }
        let write = service.characteristics?.first { $0.uuid == UUIDs.write }
        let notify = service.characteristics?.first { $0.uuid == UUIDs.notify }
        guard let write, let notify else {
            Task { @MainActor in self.state = .failed("缺少 NUS 特征值") }
            return
        }
        Task { @MainActor in self.writeCharacteristic = write }
        peripheral.setNotifyValue(true, for: notify)
    }

    public nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard error == nil, characteristic.uuid == UUIDs.notify else { return }
        Task { @MainActor in self.sendChallenge() }
    }

    public nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard error == nil, characteristic.uuid == UUIDs.notify, let data = characteristic.value else { return }
        let chunk = [UInt8](data)
        Task { @MainActor in
            for frame in self.accumulator.feed(chunk) {
                switch self.state {
                case .handshaking:
                    self.handleHandshakeFrame(frame)
                case .connected:
                    self.handleSessionFrame(frame)
                default:
                    break
                }
            }
        }
    }
}
#endif
