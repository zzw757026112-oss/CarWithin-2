import CoreBluetooth
import Foundation

/// 九号 BLE V2 会话：P 键配对一次存密钥，之后自动启动时直接发 0x71 让仪表打开导航投屏。
///
/// 协议与 FaultGrace/NinebotDashX 的 NinebotVehicleConnection 同源（本仓库
/// Sources/TDSCarKitCore 里已有同一套 V2Crypto / VehicleBLEFrame /
/// VehicleNavigationPolicy / Advertisement / DiscoveryEvidence）：
///   扫描九号广播 → 连 6E400001 服务 → 0x5B 取认证参数 → 0x5D 用保存密钥认证
///   → 0x71(dst 0x23, [1]) 开导航 → 等仪表 ACK（src 0x23, cmd 0x71, idx 0）
///   → 会话期间回 0x71 idx 0x30 询问；停时发 0x71 [0]。
/// 配对：0x5C 下发 32 字节新密钥 → 车机就绪后按 P 键 → 0x5D 认证成功才存密钥。
///
/// 关键：车上有两台蓝牙，0x71 只走其中一台。实测（DashX 诊断日志 2026-11-30 19:03）
/// 配对的车辆是序列号名那台 23DAB2501J091S，0x5D 认证、0x71 开导航、0x25 续航、
/// 0x26 车速等车辆数据全走连到它的那条 BLE。本 opener 不认名字、只认九号厂商
/// 广播（Advertisement manufacturer 0x4e42/0x4e43/0x1f0f + 协议 v2/v3）来找这台
/// 设备，所以扫到的是 23DAB2501J091S；带 🛵 的「九号电动091S」是经典蓝牙音频，
/// 只用作自动启动的触发条件（AutoStartCoordinator 的音频路由名），绝不是 BLE 目标。
/// 配对页选车时也按这个区分：选序列号名的车辆蓝牙，不要选带 🛵 的音频蓝牙。
///
/// 只在主队列跑；回调只报日志与状态。任何一步失败都只记日志，不抛错、
/// 不中断正在跑的 CarPlay 会话；导航中 BLE 断开时最多重连 5 次。
final class NinebotNaviOpener: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    enum Phase: String {
        case idle, scanning, connecting, discovering, preparing, authenticating
        case pairing, starting, active, stopping, reconnecting, failed
    }

    var onLog: ((String) -> Void)?
    var onStatus: ((String) -> Void)?
    var onPairingVehicles: (([NinebotVehicle]) -> Void)?
    var onPairingReady: (() -> Void)?
    var onPairingDone: ((NinebotVehicle) -> Void)?
    /// 残留密钥出现/消失时通知设置页刷新（显示/隐藏“清除残留密钥”行）。
    var onStaleKeyChanged: (() -> Void)?
    /// 超速提醒：车速超过限速时报车速（km/h），回落/超时后报 nil 隐藏弹窗。
    /// 由 ReceiverViewController 接到 NativeReceiver 去画弹窗、震动。
    var onSpeedingChange: ((Int?) -> Void)?

    var pairedVehicleName: String? { garage.selected?.name }
    /// 一键重新配对可用：空闲且已选过一台车（上游 1.0.8 / b15574b5）。
    var canQuickRePair: Bool {
        purpose == nil && pendingRePair == nil && peripheral == nil && garage.selected != nil
    }
    /// 有残留密钥可清：空闲且检测到未完成配对的残留密钥（上游 1.0.8 / 3f96e0cf）。
    var canClearStaleKey: Bool {
        purpose == nil && pendingRePair == nil && peripheral == nil && staleKeyVehicleID != nil
    }
    var isActive: Bool { phase == .active }
    var isBusy: Bool {
        switch phase {
        case .scanning, .connecting, .discovering, .preparing, .authenticating, .pairing, .starting, .reconnecting:
            return true
        default:
            return false
        }
    }

    private enum Purpose { case pairing, projection }

    private struct Outgoing {
        let data: Data
        var offset: Int = 0
    }

    private static let service = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let writeID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let notifyID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let garageKey = "ninebot.vehicle.selection"

    private var central: CBCentralManager?
    private let keyStore = NinebotVehicleKeyStore()
    private var garage: NinebotVehicleSelection {
        get {
            UserDefaults.standard.data(forKey: Self.garageKey)
                .flatMap { try? JSONDecoder().decode(NinebotVehicleSelection.self, from: $0) }
            ?? NinebotVehicleSelection()
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: Self.garageKey) }
    }

    private var purpose: Purpose?
    private var attemptVehicle: NinebotVehicle?
    private var autoPairOnPrecomm = false
    private var wantsSession = false
    private var pairingScan = false
    private var directedScan = false
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var scanDetails: [UUID: DiscoveryEvidence] = [:]
    private var pairingVehicles: [NinebotVehicle] = []
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var crypto = V2Crypto()
    private var assembler = VehicleBLEFrameAssembler(encrypted: true, maxBufferedBytes: 1024)
    private var authParameter: Data?
    private var serialNumber: Data?
    private var nameBytes = Data()
    private var candidateKeys: [Data] = []
    private var authenticationAttempts = VehicleAuthenticationAttempts()
    private var currentKey: Data?
    private var authenticated = false
    private var outgoing: [Outgoing] = []
    private var queuedBytes = 0
    private var lastWriteProgress = DispatchTime.now().uptimeNanoseconds
    private var epoch: UInt64 = 0
    private var deadlineTask: DispatchWorkItem?
    private var retryTask: DispatchWorkItem?
    private var reconnectTask: DispatchWorkItem?
    private var writeWatchdog: DispatchWorkItem?
    private var disconnectFallbackTask: DispatchWorkItem?
    private var scanTimeoutTask: DispatchWorkItem?
    private var phase: Phase = .idle
    private var pairingReadyNotified = false
    private var retries = 0
    private var pairingAckWaitRetries = 0
    private var reconnectCount = 0
    private var pairingDeadline: UInt64 = 0
    // 1.0.31 一键重配 + 过期密钥重置（上游 1.0.8 / b15574b5、3f96e0cf）。
    private var pendingRePair: NinebotVehicle?
    private var rePairScanTargetID: UUID?
    private var staleKeyVehicleID: UUID?
    private(set) var staleKeyVehicleName: String?
    /// 配对诊断日志留底（最多 80 条），与 onLog 透传的日志同一份内容。
    private var debugLogs: [String] = []
    /// 1.0.31 开机动画延迟：认证后等 1 秒再发第一条 0x71 的定时任务。
    private var navigationDelayTask: DispatchWorkItem?
    /// 1.0.33 超速提醒：车速 0x26 轮询任务 + 状态机 + 当前车速。
    /// currentSpeedKph 对外只读（1.0.68 防抢屏用它判断是否停车：0 或 nil 都算停车）。
    private var speedPollTask: DispatchWorkItem?
    private(set) var currentSpeedKph: Double?
    private lazy var speedingMonitor: SpeedingMonitor = {
        let monitor = SpeedingMonitor()
        monitor.onChange = { [weak self] speed in self?.onSpeedingChange?(speed) }
        return monitor
    }()
    private var disconnecting = false
    private var reconnectAfterDisconnect = false
    private var invalidPacketCount = 0
    private var dashboardExitHandled = false
    private var endingAfterExitReply = false
    private var endingAfterStopWrite = false
    private var stopWriteSubmitted = false

    // MARK: - 对外入口

    /// 自动启动后调用：用已配对车辆开导航。未配对、进行中或已打开时直接返回。
    func openNavigation() {
        guard !isBusy, phase != .active else { return }
        guard let vehicle = garage.selected else {
            onStatus?(CWL("未配对九号车辆，请先在自动启动页点「配对九号车辆」。"))
            return
        }
        begin(.projection, vehicle: vehicle)
        connectToVehicle(vehicle)
    }

    /// 防官方投屏抢屏（1.0.68）：导航已开时定期重发 0x71 [1]，把仪表锁在导航模式，
    /// 避免后台的九号出行抢回画面。只在已认证且 phase == .active 时发，其他状态直接返回。
    /// 注意 openNavigation() 在 phase == .active 时直接返回，所以这里单独走 send，不复用它。
    func reassertNavigation() {
        guard authenticated, phase == .active, purpose == .projection, wantsSession, !disconnecting else { return }
        do {
            try send(command: 0x71, destination: 0x23, payload: Data([1]))
            logBLE(CWL("防抢屏：重发 0x71 [1] 保持导航"))
        } catch {
            logBLE(CWL("防抢屏：重发 0x71 失败：{1}", [error.localizedDescription]))
        }
    }

    /// 停止导航：已认证且在开导航/导航中时先发 0x71 [0] 再断开，否则直接断开。
    /// CarPlay 重启（自动重开、Wi-Fi 切换）时不要调这里，导航会话应保持。
    func stopNavigation() {
        // 从没启动过就什么都不做，别把状态行刷成“已停止”盖掉配对完成等有用信息。
        guard phase != .idle || peripheral != nil else { return }
        guard purpose == .projection, wantsSession else {
            finishDisconnect(message: CWL("车辆导航连接已停止。"))
            return
        }
        wantsSession = false
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAfterDisconnect = false
        retryTask?.cancel()
        deadlineTask?.cancel()
        if disconnecting {
            finishAttempt()
            return
        }
        guard let peripheral, peripheral.state == .connected, authenticated,
              phase == .starting || phase == .active else {
            finishDisconnect(message: CWL("车辆导航连接已停止。"))
            return
        }
        retainOnlyPartialWrite()
        transition(.stopping, CWL("正在通知仪表停止导航…"))
        endingAfterStopWrite = true
        stopWriteSubmitted = false
        armDeadline(seconds: 2) { opener in
            opener.finishDisconnect(message: opener.stopWriteSubmitted
                ? CWL("停止指令已发送，会话已断开。") : CWL("会话已断开；停止指令未完整发送。"))
        }
        do {
            try send(command: 0x71, destination: 0x23, payload: Data([0]))
        } catch { finishDisconnect(message: CWL("已断开；停止指令未能发送。")) }
    }

    /// 开始配对扫描：10 秒内把扫到的可配对车辆通过 onPairingVehicles 回调出来。
    func startPairingScan() {
        guard !isBusy, phase != .active else { return }
        pairingScan = true
        pairingVehicles = []
        prepareCentral()
        guard central?.state == .poweredOn else {
            pairingScan = false
            reportBluetoothState()
            return
        }
        central?.stopScan()
        scanDetails.removeAll()
        peripherals.removeAll()
        logBLE("开始扫描九号车辆（配对）")
        transition(.scanning, CWL("正在扫描九号车辆…"))
        central?.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        scanTimeoutTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.pairingScan else { return }
            self.pairingScan = false
            if self.central?.isScanning == true { self.central?.stopScan() }
            if self.phase == .scanning { self.transition(.idle, CWL("扫描结束。")) }
            self.onPairingVehicles?(self.pairingVehicles)
        }
        scanTimeoutTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: task)
    }

    /// 选定一台车开始配对：连上后下发新密钥，等车机就绪（onPairingReady）后按 P 键确认。
    func pair(_ vehicle: NinebotVehicle) {
        // 注意：pair() 是从配对扫描的结果里调过来的，那时 phase 正好是 .scanning，
        // 而 isBusy 在 .scanning 时为 true。旧的 `guard !isBusy` 会在这里静默返回，
        // 导致扫得到车却永远连不上（日志里只有“发现车辆”，从无“发起连接”）。
        // 只拦真正不能打断的 .active 会话，.idle/.scanning/.failed 都可以开始配对。
        guard phase == .idle || phase == .scanning || phase == .failed else {
            logBLE("配对被拦下：phase=\(phase.rawValue)，请先等当前会话结束。")
            return
        }
        logBLE("开始配对 \(vehicle.name) · v\(vehicle.protocolVersion)")
        pairingScan = false
        scanTimeoutTask?.cancel()
        central?.stopScan()
        autoPairOnPrecomm = true
        begin(.pairing, vehicle: vehicle)
        connectToVehicle(vehicle)
    }

    /// 一键重新配对（上游 1.0.8 / b15574b5）：已配对过的车不用重新扫描，
    /// 直接连上就下发新密钥，等车机就绪后按 P 键确认。切回九号出行连过蓝牙
    /// 导致认证失败时，用这个即可，不用删除重扫。
    func rePairSelectedVehicle() {
        guard purpose == nil, pendingRePair == nil, peripheral == nil,
              let vehicle = garage.selected else { return }
        logBLE("发起一键重新配对：\(vehicle.name)")
        pendingRePair = vehicle
        prepareCentral()
        if central?.state == .poweredOn { startPendingRePair() }
        else { reportBluetoothState() }
    }

    private func startPendingRePair() {
        guard peripheral == nil, let vehicle = pendingRePair else { return }
        pendingRePair = nil
        autoPairOnPrecomm = true
        begin(.pairing, vehicle: vehicle)
        if let item = peripherals[vehicle.id] ?? central?.retrievePeripherals(withIdentifiers: [vehicle.id]).first {
            connectPeripheral(item)
        } else {
            rePairScanTargetID = vehicle.id
            logBLE("系统缓存中无已保存外设，启动定向扫描：\(vehicle.name)")
            central?.stopScan()
            central?.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            transition(.scanning, CWL("正在查找已保存车辆 {1}…", [vehicle.name]))
            armDeadline(seconds: 15) { opener in
                opener.rePairScanTargetID = nil
                if opener.central?.isScanning == true { opener.central?.stopScan() }
                opener.fail(CWL("未扫描到已保存车辆，请确认车辆已通电且未被其他 App 占用蓝牙。"), retryable: false)
            }
        }
    }

    /// 清除残留密钥（上游 1.0.8 / 3f96e0cf）：上次配对没走完、车又不在已配对
    /// 列表里时，钥匙串里会剩一个没确认的候选密钥。清掉它才能重新扫描配对。
    func clearStaleKey() {
        guard purpose == nil, pendingRePair == nil, peripheral == nil,
              let id = staleKeyVehicleID else { return }
        let name = staleKeyVehicleName ?? id.uuidString
        do {
            try keyStore.remove(for: id)
            staleKeyVehicleID = nil
            staleKeyVehicleName = nil
            onStaleKeyChanged?()
            logBLE("已清除未完成配对的残留密钥：\(name)")
            transition(.idle, CWL("已清除本机残留密钥，请重新扫描并点选车辆以按 P 键配对。"))
        } catch {
            logBLE("清除残留密钥失败：\(error.localizedDescription)")
            transition(.failed, CWL("删除配对记录失败（{1}）。", [error.localizedDescription]))
        }
    }

    /// 清空配对诊断日志留底。
    func clearDebugLogs() {
        debugLogs.removeAll()
    }

    /// 配对诊断日志留底（最多 80 条），与 onLog 透传的日志同一份内容。
    var pairingDebugLogs: [String] { debugLogs }

    func forgetVehicle() {
        guard let vehicle = garage.selected else { return }
        try? keyStore.remove(for: vehicle.id)
        var changed = garage
        changed.remove(vehicle.id)
        garage = changed
        onStatus?(CWL("已清除九号配对。"))
    }

    func cancelPairing() {
        pairingScan = false
        scanTimeoutTask?.cancel()
        pendingRePair = nil
        rePairScanTargetID = nil
        autoPairOnPrecomm = false
        central?.stopScan()
        guard purpose == .pairing else { return }
        if disconnecting { finishAttempt() }
        else { finishDisconnect(message: CWL("已结束车辆配对连接。")) }
    }

    // MARK: - 会话流程

    private func begin(_ purpose: Purpose, vehicle: NinebotVehicle) {
        self.purpose = purpose
        attemptVehicle = vehicle
        wantsSession = true
        reconnectCount = 0
        authenticationAttempts = VehicleAuthenticationAttempts()
    }

    private func connectToVehicle(_ vehicle: NinebotVehicle) {
        prepareCentral()
        guard central?.state == .poweredOn else {
            reportBluetoothState()
            return
        }
        if let item = peripherals[vehicle.id] ?? central?.retrievePeripherals(withIdentifiers: [vehicle.id]).first {
            connectPeripheral(item)
            return
        }
        // 系统缓存里没有已保存外设，定向扫描找它。
        directedScan = true
        central?.stopScan()
        central?.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        transition(.scanning, CWL("正在查找已保存车辆 {1}…", [vehicle.name]))
        armDeadline(seconds: 15) { opener in
            opener.directedScan = false
            if opener.central?.isScanning == true { opener.central?.stopScan() }
            opener.fail(CWL("未扫描到已保存车辆，请确认车辆已通电且未被其他 App 占用蓝牙。"), retryable: false)
        }
    }

    private func connectPeripheral(_ item: CBPeripheral) {
        guard let central, central.state == .poweredOn, wantsSession, let selection = attemptVehicle,
              item.identifier == selection.id,
              Advertisement.canAttemptLocalAuthentication(version: selection.protocolVersion) else { return }
        resetAttempt()
        peripheral = item
        peripherals[item.identifier] = item
        item.delegate = self
        nameBytes = Data(selection.name.utf8.suffix(16))
        logBLE("发起连接 \(selection.name) · purpose=\(purpose == .pairing ? "pairing" : "projection") · v\(selection.protocolVersion) · state=\(item.state.rawValue)")
        transition(.connecting, CWL("正在连接 {1}…", [selection.name]))
        if item.state == .disconnecting {
            disconnecting = true
            reconnectAfterDisconnect = true
            transition(.reconnecting, CWL("等待上一条蓝牙连接完全断开后再恢复会话。"))
            scheduleDisconnectFallback()
        } else {
            // 系统已连的外设也可能只属于另一个 App，先经本 central 认领再用它的 GATT 服务。
            central.connect(item)
            armDeadline(seconds: 15) { $0.fail(CWL("蓝牙连接超时。"), retryable: true) }
        }
    }

    private func discover(_ item: CBPeripheral) {
        guard isCurrent(item), !disconnecting, wantsSession else { return }
        deadlineTask?.cancel()
        logBLE("蓝牙已连接，开始发现服务 6E400001")
        transition(.discovering, CWL("正在查找指令服务和通知通道…"))
        item.discoverServices([Self.service])
        armDeadline(seconds: 12) { $0.fail(CWL("蓝牙服务发现或通知启用超时。"), retryable: true) }
    }

    private func beginPrecommunication() {
        guard wantsSession, !disconnecting, let selection = attemptVehicle else { return }
        do {
            deadlineTask?.cancel()
            assembler.reset()
            crypto = V2Crypto()
            crypto.resetSerial()
            try crypto.setKey(nameBytes, nil)
            let record = try keyStore.load(for: selection.id)
            // 上游 1.0.8 / 3f96e0cf：有没确认的候选密钥、又没有已确认密钥、
            // 车还不在已配对列表里，说明上次配对没走完，记为残留密钥待清除。
            if record.confirmedKey == nil, record.pendingKey != nil,
               !garage.vehicles.contains(where: { $0.id == selection.id }) {
                staleKeyVehicleID = selection.id
                staleKeyVehicleName = selection.name
                onStaleKeyChanged?()
            }
            candidateKeys = autoPairOnPrecomm ? [] : authenticationAttempts.remaining(from: record.authenticationCandidates)
            logBLE("开始 0x5B PRE_COMM：nameLen=\(nameBytes.count) · confirmed=\(record.confirmedKey?.count ?? 0)B · pending=\(record.pendingKey?.count ?? 0)B · candidates=\(candidateKeys.count) · autoPair=\(autoPairOnPrecomm)")
            retries = 0
            transition(.preparing, CWL("正在读取车辆认证参数…"))
            try send(command: 0x5b, destination: 0x04)
            scheduleHandshakeRetry(for: .preparing)
        } catch { fail(CWL("读取认证参数失败：{1}", [error.localizedDescription]), retryable: false) }
    }

    private func beginAuthentication(with key: Data) {
        guard let authParameter, let serialNumber else { return }
        do {
            retryTask?.cancel()
            retries = 0
            currentKey = key
            try crypto.setKey(key, authParameter)
            logBLE("开始 0x5D AUTH：keyLen=\(key.count)B · snLen=\(serialNumber.count)B")
            transition(.authenticating, CWL("正在用本机保存的密钥认证…"))
            try send(command: 0x5d, destination: 0x04, payload: serialNumber)
            scheduleHandshakeRetry(for: .authenticating)
        } catch { fail(CWL("认证指令发送失败：{1}", [error.localizedDescription]), retryable: false) }
    }

    /// 明确由界面触发的配对：生成 32 字节候选密钥并下发，等车机就绪后按 P 键。
    private func beginPairing(forceNew: Bool = false) {
        guard purpose == .pairing, let selection = attemptVehicle, let authParameter else { return }
        do {
            let key = try keyStore.prepareCandidate(for: selection.id, forceNew: forceNew)
            authenticationAttempts = VehicleAuthenticationAttempts()
            candidateKeys.removeAll()
            currentKey = key
            wantsSession = true
            try crypto.setKey(nameBytes, authParameter)
            pairingAckWaitRetries = 0
            pairingReadyNotified = false
            pairingDeadline = DispatchTime.now().uptimeNanoseconds + 60_000_000_000
            transition(.pairing, CWL("正在等待车机进入配对状态（约 5–8 秒），请先不要按 P 键…"))
            try send(command: 0x5c, destination: 0x04, payload: key)
            schedulePairingRetry()
        } catch {
            fail(CWL("无法开始配对：{1}", [error.localizedDescription]), retryable: false)
        }
    }

    /// 1.0.31 开机动画延迟：认证通过后先等 1 秒再发第一条 0x71，让仪表放完
    /// 开机动画再开导航。App 先开、车后开时，立刻发 0x71 会撞上仪表开机动画
    /// 导致动画重播一次。只延迟第一条 0x71，之后的重试（每 1 秒，最多 4 次）
    /// 与自动启动的重试逻辑都不动。
    /// 1.0.85：4 秒改 1 秒——认证本身要 2–5 秒，已盖掉开机动画大半时间；
    /// 实车验证手动启动没撞上动画；就算第一条被吞，重试每 1 秒补发兜底。
    private func requestNavigation() {
        retries = 0
        transition(.starting, CWL("认证成功，等待仪表启动完成（1 秒）后再开启导航…"))
        navigationDelayTask?.cancel()
        let captured = epoch
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == captured, self.phase == .starting,
                  self.wantsSession, !self.disconnecting else { return }
            do {
                try self.send(command: 0x71, destination: 0x23, payload: Data([1]))
                self.scheduleHandshakeRetry(for: .starting)
            } catch { self.fail(CWL("开启导航失败：{1}", [error.localizedDescription]), retryable: true) }
        }
        navigationDelayTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: task)
    }

    private func handle(_ frame: VehicleBLEFrame) {
        let dataDetail = frame.command == 0x71 && !frame.payload.isEmpty
            ? " data=" + frame.payload.map { String(format: "%02X", Int($0)) }.joined()
            : ""
        logBLE("RX src=0x\(String(format: "%02X", Int(frame.src))) dst=0x\(String(format: "%02X", Int(frame.dst))) cmd=0x\(String(format: "%02X", Int(frame.command))) idx=0x\(String(format: "%02X", Int(frame.index))) len=\(frame.payload.count)\(dataDetail) phase=\(phase.rawValue)")
        guard frame.dst == 0x3e, !disconnecting else { return }
        if frame.src == 0x23, frame.command == 0x71 {
            if frame.index == 0xff, frame.payload == Data([0]), authenticated, purpose == .projection {
                handleDashboardExit()
            } else if frame.index == 0x30, authenticated, wantsSession, purpose == .projection {
                // 仪表异步询问是否仍在导航：不是开始 ACK，不开定时器，直接回 [1]。
                do {
                    try send(command: 0x71, destination: 0x23, index: 0x30, payload: Data([1]))
                } catch { fail(CWL("回复仪表导航状态失败。"), retryable: true) }
            } else if isNavigationStartAcknowledgement(frame) {
                if phase == .starting, authenticated, wantsSession {
                    retryTask?.cancel()
                    reconnectCount = 0
                    logBLE("仪表已确认导航开启（0x71 ACK）")
                    transition(.active, CWL("仪表已确认导航开启。"))
                    // 导航已开：重置超速状态机并开始每 0.5 秒读车速（1.0.33）。
                    speedingMonitor.beginCasting()
                    scheduleSpeedPoll()
                }
                // STOP 与 START 共用空 ACK。迟到的旧 START ACK 不能清掉还在排队的 STOP。
            }
            return
        }
        // 车速回包（1.0.33，DashX StockVehicleTelemetry 同款）：仪表板 src 0x01、
        // cmd 0x04 回复、idx 0x26。注意它不走 src 0x04 的认证分支，要在这里先接住。
        if frame.src == 0x01, frame.command == 0x04, frame.index == 0x26 {
            handleSpeedReply(frame)
            return
        }
        guard frame.src == 0x04 else { return }
        do {
            switch (phase, frame.command) {
            case (.preparing, 0x5b):
                let remaining = frame.payload.count - 16
                let advLen = attemptVehicle?.serialLength
                let serialLength: Int
                if let advLen, advLen > 0, advLen <= 64, remaining >= advLen {
                    serialLength = advLen
                } else if remaining > 0, remaining <= 64 {
                    serialLength = remaining
                } else {
                    serialLength = 14
                }
                logBLE("0x5B 回包：idx=\(frame.index) · payloadLen=\(frame.payload.count) · rem=\(remaining) · advSNLen=\(advLen.map(String.init) ?? "nil") · usedSNLen=\(serialLength)")
                guard serialLength > 0, serialLength <= 64,
                      frame.payload.count >= 16 + serialLength else {
                    fail(CWL("车辆返回的认证信息长度无效。"), retryable: false)
                    return
                }
                retryTask?.cancel()
                authParameter = Data(frame.payload.prefix(16))
                serialNumber = Data(frame.payload.dropFirst(16).prefix(serialLength))
                try crypto.setAuthParam(authParameter!)
                crypto.startSerial()
                if frame.index != 0, !candidateKeys.isEmpty {
                    beginAuthentication(with: candidateKeys.removeFirst())
                } else {
                    guard purpose == .pairing else {
                        fail(CWL("此车需要重新配对。请到自动启动页重新配对九号车辆。"), retryable: false)
                        return
                    }
                    if autoPairOnPrecomm {
                        autoPairOnPrecomm = false
                        transition(.pairing, CWL("正在下发配对请求…"))
                        beginPairing(forceNew: true)
                    } else {
                        wantsSession = false
                        transition(.pairing, CWL("点击「配对九号车辆」重新配对，然后按一下车上的 P 键确认。"))
                    }
                }
            case (.pairing, 0x5c):
                if frame.index == 1, let key = currentKey, let selection = attemptVehicle {
                    retryTask?.cancel()
                    logBLE("0x5C 已收到车端确认(idx=1)，切入 0x5D 认证")
                    try keyStore.acknowledgeWrite(key, for: selection.id)
                    candidateKeys.removeAll()
                    beginAuthentication(with: key)
                } else if frame.index == 0 {
                    pairingAckWaitRetries = 0
                    pairingDeadline = DispatchTime.now().uptimeNanoseconds + 60_000_000_000
                    logBLE("车机已进入配对确认状态(0x5C idx=0)，现在请按 P 键")
                    transition(.pairing, CWL("车机已就绪！请现在短按一下车上的 P 键确认配对。"))
                    if !pairingReadyNotified {
                        pairingReadyNotified = true
                        onPairingReady?()
                    }
                }
                // 反复收到 idx=0 说明车辆还在等 P 键。
            case (.authenticating, 0x5d):
                retryTask?.cancel()
                if frame.index == 1, let key = currentKey, let selection = attemptVehicle {
                    try keyStore.confirmAuthentication(key, for: selection.id)
                    // 认证成功说明密钥有效，之前记的残留密钥不再是残留（上游 3f96e0cf）。
                    if staleKeyVehicleID != nil {
                        staleKeyVehicleID = nil
                        staleKeyVehicleName = nil
                        onStaleKeyChanged?()
                    }
                    authenticated = true
                    authenticationAttempts = VehicleAuthenticationAttempts()
                    candidateKeys.removeAll()
                    logBLE("0x5D 认证成功！purpose=\(purpose == .pairing ? "pairing" : "projection")")
                    if purpose == .pairing {
                        let alreadySelected = garage.selected?.id == selection.id
                        var changed = garage
                        changed.save(selection)
                        changed.select(selection.id)
                        garage = changed
                        onPairingDone?(selection)
                        finishDisconnect(message: alreadySelected
                            ? CWL("配对完成。现在可以直接启动投屏。")
                            : CWL("配对完成：{1}。自动启动时将直接打开导航投屏。", [selection.name]))
                    } else if purpose == .projection && wantsSession {
                        requestNavigation()
                    }
                } else {
                    logBLE("0x5D 被车端拒绝：idx=\(frame.index)")
                    authenticationFailed(CWL("车辆未接受保存的密钥。"))
                }
            default: break
            }
        } catch { fail(CWL("认证处理失败：{1}", [error.localizedDescription]), retryable: false) }
    }

    /// 车速回包解析（1.0.33，DashX StockVehicleTelemetry 同款）：
    /// payload 2 字节小端 UInt16，车速 = word / 10 km/h；word > 3000 视为无效。
    /// 读不到或无效时不更新车速（不触发、不清除已有状态）。
    private func handleSpeedReply(_ frame: VehicleBLEFrame) {
        guard frame.payload.count == 2 else { return }
        let word = UInt16(frame.payload[0]) | (UInt16(frame.payload[1]) << 8)
        guard word <= 3000 else { return }
        let kph = Double(word) / 10
        currentSpeedKph = kph
        speedingMonitor.updateSpeed(kph)
    }

    /// 导航激活后每 0.5 秒向仪表板读一次车速（DashX 同款轮询间隔）。
    /// 只在导航进行中（.active）跑；断开/失败时经 resetAttempt 取消。
    /// 读失败不影响导航，只记日志，下次轮询再试。
    private func scheduleSpeedPoll(after delay: TimeInterval = 0.5) {
        speedPollTask?.cancel()
        let captured = epoch
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == captured else { return }
            guard self.phase == .active, self.authenticated, self.purpose == .projection,
                  self.wantsSession, !self.disconnecting else { return }
            do {
                try self.send(command: 0x01, destination: 0x01, index: 0x26, payload: Data([2]))
            } catch {
                self.logBLE("读车速失败：\(error.localizedDescription)")
            }
            self.scheduleSpeedPoll(after: 0.5)
        }
        speedPollTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    /// 仪表对 0x71 开导航的确认：空包或 [0]/[1] 都算（实测回包不固定只发空包）。
    private func isNavigationStartAcknowledgement(_ frame: VehicleBLEFrame) -> Bool {
        frame.src == 0x23 && frame.dst == 0x3e && frame.command == 0x71 && frame.index == 0
            && (frame.payload.isEmpty || frame.payload == Data([0]) || frame.payload == Data([1]))
    }

    private func send(command: UInt8, destination: UInt8, index: UInt8 = 0, payload: Data = Data()) throws {
        guard let peripheral, peripheral.state == .connected, writeCharacteristic != nil else {
            throw SessionError.message(CWL("蓝牙发送通道尚未就绪。"))
        }
        let frame = VehicleBLEFrame(src: 0x3e, dst: destination, command: command, index: index, payload: payload)
        guard VehicleNavigationPolicy.permits(frame, pairing: purpose == .pairing && phase == .pairing,
                                             authenticated: authenticated,
                                             wantsNavigation: purpose == .projection && wantsSession) else {
            throw SessionError.message(CWL("当前车辆会话不允许发送该命令。"))
        }
        let plain = try frame.encode()
        let wire = try crypto.encrypt(plain)
        logBLE("TX dst=0x\(String(format: "%02X", Int(destination))) cmd=0x\(String(format: "%02X", Int(command))) idx=0x\(String(format: "%02X", Int(index))) payloadLen=\(payload.count) wireLen=\(wire.count) canWriteNR=\(peripheral.canSendWriteWithoutResponse)")
        guard outgoing.count < 16, queuedBytes + wire.count <= 4096 else {
            throw SessionError.message(CWL("蓝牙发送队列拥塞。"))
        }
        let wasEmpty = outgoing.isEmpty
        outgoing.append(Outgoing(data: wire))
        queuedBytes += wire.count
        if wasEmpty { lastWriteProgress = DispatchTime.now().uptimeNanoseconds }
        pumpWrites()
    }

    private func pumpWrites() {
        guard let peripheral, peripheral.state == .connected, let characteristic = writeCharacteristic,
              !disconnecting else { return }
        let maximum = peripheral.maximumWriteValueLength(for: .withoutResponse)
        guard maximum > 0 else { fail(CWL("蓝牙协商的写入长度无效。"), retryable: false); return }
        while peripheral.canSendWriteWithoutResponse && !outgoing.isEmpty {
            var first = outgoing[0]
            let end = min(first.data.count, first.offset + maximum)
            let chunk = first.data.subdata(in: first.offset..<end)
            peripheral.writeValue(chunk, for: characteristic, type: .withoutResponse)
            first.offset = end
            queuedBytes -= chunk.count
            lastWriteProgress = DispatchTime.now().uptimeNanoseconds
            if first.offset == first.data.count { outgoing.removeFirst() }
            else { outgoing[0] = first }
        }
        writeWatchdog?.cancel()
        writeWatchdog = nil
        if !outgoing.isEmpty { scheduleWriteWatchdog() }
        else if endingAfterExitReply {
            // writeNR 没有协议 ACK。给控制器一个有限的刷出窗口，再断开，
            // 期间绝不再把导航置 1。
            endingAfterExitReply = false
            armDeadline(seconds: 0.5) { $0.finishDisconnect(message: CWL("仪表已主动结束导航，会话已停止。")) }
        } else if endingAfterStopWrite {
            endingAfterStopWrite = false
            stopWriteSubmitted = true
            armDeadline(seconds: 0.5) { $0.finishDisconnect(message: CWL("停止指令已发送，会话已断开。")) }
        }
    }

    private func retainOnlyPartialWrite() {
        if let first = outgoing.first, first.offset > 0 {
            outgoing = [first]
            queuedBytes = first.data.count - first.offset
        } else {
            outgoing.removeAll()
            queuedBytes = 0
        }
    }

    private func handleDashboardExit() {
        // 仪表会连发三次。立即清意图、只处理一次，避免迟到的 ACK 或重连把它复活。
        guard !dashboardExitHandled else { return }
        dashboardExitHandled = true
        wantsSession = false
        reconnectAfterDisconnect = false
        reconnectTask?.cancel()
        retryTask?.cancel()
        retainOnlyPartialWrite()
        transition(.stopping, CWL("仪表已主动结束导航，正在确认退出；不会自动重新开启。"))
        endingAfterExitReply = true
        armDeadline(seconds: 2) { $0.finishDisconnect(message: CWL("仪表已主动结束导航，会话已停止。")) }
        do {
            try send(command: 0x71, destination: 0x23, index: 0xff)
        } catch { finishDisconnect(message: CWL("仪表已主动结束导航，会话已停止。")) }
    }

    private func scheduleWriteWatchdog() {
        let captured = epoch
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == captured, !self.outgoing.isEmpty else { return }
            if DispatchTime.now().uptimeNanoseconds - self.lastWriteProgress >= 8_000_000_000 {
                self.fail(CWL("蓝牙写入长时间受阻，将重新建立会话。"), retryable: true)
            } else { self.pumpWrites() }
        }
        writeWatchdog = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: task)
    }

    private func scheduleHandshakeRetry(for expected: Phase) {
        retryTask?.cancel()
        let captured = epoch
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == captured, self.phase == expected,
                  self.wantsSession, !self.disconnecting else { return }
            guard self.outgoing.isEmpty else { self.scheduleHandshakeRetry(for: expected); return }
            guard self.retries < (expected == .starting ? 4 : 2) else {
                if expected == .authenticating { self.authenticationFailed(CWL("车辆密钥认证超时。")) }
                else {
                    let timeout = expected == .starting
                        ? CWL("仪表开启导航确认超时。")
                        : CWL("读取车辆认证参数超时。")
                    self.fail(timeout, retryable: true)
                }
                return
            }
            self.retries += 1
            do {
                switch expected {
                case .preparing: try self.send(command: 0x5b, destination: 0x04)
                case .authenticating:
                    guard let serial = self.serialNumber else { return }
                    try self.send(command: 0x5d, destination: 0x04, payload: serial)
                case .starting: try self.send(command: 0x71, destination: 0x23, payload: Data([1]))
                default: return
                }
                self.scheduleHandshakeRetry(for: expected)
            } catch { self.fail(CWL("蓝牙重试发送失败。"), retryable: true) }
        }
        retryTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + (expected == .starting ? 1 : 3), execute: task)
    }

    private func schedulePairingRetry() {
        retryTask?.cancel()
        let captured = epoch
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == captured, self.phase == .pairing, self.wantsSession else { return }
            if DispatchTime.now().uptimeNanoseconds >= self.pairingDeadline {
                self.transition(.failed, CWL("等待 P 键确认超时。请重新点击「配对九号车辆」，等提示「车机已就绪」后再按车上的 P 键。"))
                self.finishAttempt()
                return
            }
            do {
                if self.outgoing.isEmpty, let key = self.currentKey {
                    try self.send(command: 0x5c, destination: 0x04, payload: key)
                }
                self.schedulePairingRetry()
            } catch { self.fail(CWL("配对发送失败，待确认密钥仍已保存。"), retryable: false) }
        }
        retryTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: task)
    }

    private func armDeadline(seconds: Double, action: @escaping (NinebotNaviOpener) -> Void) {
        deadlineTask?.cancel()
        let captured = epoch
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == captured else { return }
            action(self)
        }
        deadlineTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: task)
    }

    private func resetAttempt() {
        epoch &+= 1
        deadlineTask?.cancel()
        retryTask?.cancel()
        writeWatchdog?.cancel()
        disconnectFallbackTask?.cancel()
        navigationDelayTask?.cancel()
        speedPollTask?.cancel()
        deadlineTask = nil
        retryTask = nil
        writeWatchdog = nil
        disconnectFallbackTask = nil
        navigationDelayTask = nil
        speedPollTask = nil
        currentSpeedKph = nil
        // 会话结束：超速状态机复位（正在显示的弹窗经 onChange(nil) 隐藏）。
        speedingMonitor.beginCasting()
        outgoing.removeAll()
        queuedBytes = 0
        assembler.reset()
        crypto = V2Crypto()
        authenticated = false
        authParameter = nil
        serialNumber = nil
        currentKey = nil
        candidateKeys.removeAll()
        writeCharacteristic = nil
        notifyCharacteristic = nil
        invalidPacketCount = 0
        pairingAckWaitRetries = 0
        pairingReadyNotified = false
        dashboardExitHandled = false
        endingAfterExitReply = false
        endingAfterStopWrite = false
        stopWriteSubmitted = false
        disconnecting = false
    }

    private func scheduleDisconnectFallback() {
        disconnectFallbackTask?.cancel()
        let captured = epoch
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == captured, self.disconnecting else { return }
            self.logBLE("断开连接回调超时，强制复位 BLE 状态（reconnect=\(self.reconnectAfterDisconnect)）")
            let retry = self.wantsSession && self.reconnectAfterDisconnect
            self.disconnecting = false
            self.reconnectAfterDisconnect = false
            self.peripheral = nil
            if retry { self.scheduleReconnect() }
            else if self.purpose != nil { self.finishAttempt() }
        }
        disconnectFallbackTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: task)
    }

    private func authenticationFailed(_ reason: String) {
        logBLE("认证失败：\(reason)")
        if let currentKey { authenticationAttempts.reject(currentKey) }
        if !authenticationAttempts.remaining(from: candidateKeys).isEmpty {
            fail(CWL("{1} 将重新握手尝试另一份已保存密钥。", [reason]), retryable: true)
        } else {
            fail(CWL("{1} 已停止自动重试。可在自动启动页清除配对后重新配对。", [reason]), retryable: false)
        }
    }

    private func fail(_ message: String, retryable: Bool) {
        logBLE("状态失败(phase=\(phase.rawValue), retryable=\(retryable), reconnectCount=\(reconnectCount))：\(message)")
        reconnectTask?.cancel()
        reconnectTask = nil
        let shouldReconnect = retryable && wantsSession && reconnectCount < 5
        transition(shouldReconnect ? .reconnecting : .failed, message)
        if !shouldReconnect { finishAttempt() }
        resetAttempt()
        reconnectAfterDisconnect = shouldReconnect
        if let peripheral, peripheral.state != .disconnected {
            disconnecting = true
            central?.cancelPeripheralConnection(peripheral)
            scheduleDisconnectFallback()
        } else {
            peripheral = nil
            if shouldReconnect { scheduleReconnect() }
        }
    }

    private func finishDisconnect(message: String) {
        logBLE("结束连接：\(message)")
        finishAttempt()
        resetAttempt()
        reconnectAfterDisconnect = false
        transition(.idle, message)
        if let peripheral, peripheral.state != .disconnected {
            disconnecting = true
            central?.cancelPeripheralConnection(peripheral)
            scheduleDisconnectFallback()
        } else {
            peripheral = nil
        }
    }

    private func finishAttempt() {
        wantsSession = false
        purpose = nil
        attemptVehicle = nil
        autoPairOnPrecomm = false
        rePairScanTargetID = nil
        directedScan = false
        pairingScan = false
    }

    private func scheduleReconnect() {
        guard wantsSession, central?.state == .poweredOn, !disconnecting else { return }
        guard reconnectCount < 5 else {
            finishAttempt()
            transition(.failed, CWL("连续重连失败。请重新发起连接。"))
            return
        }
        reconnectTask?.cancel()
        reconnectCount += 1
        let delay = min(20.0, pow(2.0, Double(reconnectCount)))
        transition(.reconnecting, CWL("连接中断，{1} 秒后重连（{2}/5）；不会自动重新配对。", [String(Int(delay)), String(reconnectCount)]))
        let captured = epoch
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == captured, self.wantsSession else { return }
            self.reconnectVehicle()
        }
        reconnectTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    private func reconnectVehicle() {
        guard let central, central.state == .poweredOn, let selection = attemptVehicle,
              Advertisement.canAttemptLocalAuthentication(version: selection.protocolVersion),
              wantsSession, peripheral == nil else { return }
        if let item = peripherals[selection.id] ?? central.retrievePeripherals(withIdentifiers: [selection.id]).first {
            connectPeripheral(item)
        } else {
            finishAttempt()
            transition(.failed, CWL("系统找不到已保存的车辆，请重新扫描。"))
        }
    }

    private func isCurrent(_ item: CBPeripheral) -> Bool { peripheral === item }

    private func transition(_ next: Phase, _ message: String) {
        phase = next
        onStatus?(message)
    }

    private func prepareCentral() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionShowPowerAlertKey: true])
    }

    private func logBLE(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "\(formatter.string(from: Date())) \(message)"
        debugLogs.append(line)
        if debugLogs.count > 80 { debugLogs.removeFirst(debugLogs.count - 80) }
        onLog?("九号 BLE：\(line)")
    }

    private func reportBluetoothState() {
        guard let central else { return }
        switch central.state {
        case .poweredOff: transition(.failed, CWL("蓝牙已关闭，请在系统设置开启。"))
        case .unauthorized: transition(.failed, CWL("未获蓝牙权限，请在系统设置允许此 App 使用蓝牙。"))
        case .unsupported: transition(.failed, CWL("此设备不支持低功耗蓝牙。"))
        case .resetting: transition(.failed, CWL("系统蓝牙正在重置，等待恢复。"))
        case .unknown: transition(.failed, CWL("正在等待系统蓝牙就绪。"))
        case .poweredOn: break
        @unknown default: transition(.failed, CWL("系统蓝牙暂不可用。"))
        }
    }

    private enum SessionError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let value) = self { return value }; return nil }
    }
}

extension NinebotNaviOpener {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else {
            pairingScan = false
            directedScan = false
            pendingRePair = nil
            rePairScanTargetID = nil
            reconnectTask?.cancel()
            resetAttempt()
            peripheral = nil
            if phase == .stopping { finishAttempt() }
            reportBluetoothState()
            return
        }
        if pairingScan { startPairingScan() }
        else if pendingRePair != nil { startPendingRePair() }
        else if wantsSession, peripheral == nil { reconnectVehicle() }
        else if phase == .failed { transition(.idle, CWL("蓝牙已就绪。")) }
    }

    func centralManager(_ central: CBCentralManager, didDiscover item: CBPeripheral,
                        advertisementData: [String: Any], rssi _: NSNumber) {
        if directedScan, let selection = attemptVehicle, item.identifier == selection.id {
            directedScan = false
            deadlineTask?.cancel()
            central.stopScan()
            peripherals[item.identifier] = item
            logBLE("定向扫描已找到车辆，立即连接")
            connectPeripheral(item)
            return
        }
        // 一键重配的定向扫描：找到已保存车辆就立即连接（上游 b15574b5）。
        if let targetID = rePairScanTargetID, item.identifier == targetID {
            rePairScanTargetID = nil
            deadlineTask?.cancel()
            central.stopScan()
            peripherals[item.identifier] = item
            logBLE("定向扫描已找到车辆，立即连接")
            connectPeripheral(item)
            return
        }
        guard pairingScan else { return }
        var evidence = scanDetails[item.identifier] ?? DiscoveryEvidence()
        let identified = evidence.merge(
            manufacturerData: advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
            localName: advertisementData[CBAdvertisementDataLocalNameKey] as? String,
            isConnectable: (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
        )
        guard identified, let advertisement = evidence.advertisement else {
            guard !evidence.localName.isEmpty || evidence.hasConnectableAdvertisement,
                  scanDetails[item.identifier] != nil || scanDetails.count < 100 else { return }
            scanDetails[item.identifier] = evidence
            return
        }
        if scanDetails[item.identifier] == nil && scanDetails.count >= 100 {
            guard let unverified = scanDetails.first(where: { $0.value.advertisement == nil })?.key else { return }
            scanDetails.removeValue(forKey: unverified)
        }
        if peripherals[item.identifier] == nil && peripherals.count >= 100 {
            guard let unverified = peripherals.keys.first(where: {
                $0 != peripheral?.identifier && scanDetails[$0]?.advertisement == nil
            }) else { return }
            peripherals.removeValue(forKey: unverified)
            pairingVehicles.removeAll { $0.id == unverified }
        }
        peripherals[item.identifier] = item
        scanDetails[item.identifier] = evidence
        let displayName = evidence.localName.isEmpty ? (item.name ?? CWL("未命名设备")) : evidence.localName
        guard evidence.isEligible else { return }
        logBLE("发现车辆：\(displayName) · mfg=0x\(String(format: "%04X", Int(advertisement.manufacturerID))) · v\(advertisement.protocolVersion)")
        let vehicle = NinebotVehicle(id: item.identifier, name: displayName,
                                     protocolVersion: advertisement.protocolVersion,
                                     serialLength: advertisement.serialNumberLength)
        if let index = pairingVehicles.firstIndex(where: { $0.id == vehicle.id }) {
            pairingVehicles[index] = vehicle
        } else {
            pairingVehicles.append(vehicle)
        }
        onPairingVehicles?(pairingVehicles)
    }

    func centralManager(_ central: CBCentralManager, didConnect item: CBPeripheral) {
        guard isCurrent(item), !disconnecting, wantsSession else {
            central.cancelPeripheralConnection(item)
            return
        }
        discover(item)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect item: CBPeripheral, error: Error?) {
        guard isCurrent(item) else { return }
        logBLE("BLE 建链失败：\(error?.localizedDescription ?? "未知错误")")
        resetAttempt()
        peripheral = nil
        if wantsSession { scheduleReconnect() }
        else if purpose != nil { finishDisconnect(message: CWL("车辆蓝牙连接已断开。")) }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral item: CBPeripheral, error: Error?) {
        guard isCurrent(item) else { return }
        logBLE("BLE 断开：phase=\(phase.rawValue) · disconnecting=\(disconnecting) · err=\(error?.localizedDescription ?? "无")")
        if !disconnecting && phase == .authenticating {
            authenticationFailed(CWL("认证期间连接中断。"))
            return
        }
        if !disconnecting && phase == .pairing {
            fail(CWL("配对连接已中断，已停止自动重试；待确认密钥已保留。"), retryable: false)
            return
        }
        let retry = wantsSession && (reconnectAfterDisconnect || phase != .stopping)
        resetAttempt()
        peripheral = nil
        reconnectAfterDisconnect = false
        if retry { scheduleReconnect() }
        else if purpose != nil { finishDisconnect(message: CWL("车辆蓝牙连接已断开。")) }
    }
}

extension NinebotNaviOpener {
    func peripheral(_ item: CBPeripheral, didDiscoverServices error: Error?) {
        guard isCurrent(item), !disconnecting, phase == .discovering else { return }
        guard error == nil, let service = item.services?.first(where: { $0.uuid == Self.service }) else {
            let uuids = item.services?.map(\.uuid.uuidString).joined(separator: ",") ?? "none"
            logBLE("服务发现失败：err=\(error?.localizedDescription ?? "无") · services=[\(uuids)]")
            fail(CWL("未发现九号指令服务。"), retryable: false)
            return
        }
        logBLE("已发现 6E400001 服务，查找读写特征")
        item.discoverCharacteristics([Self.writeID, Self.notifyID], for: service)
    }

    func peripheral(_ item: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard isCurrent(item), !disconnecting, phase == .discovering, service.uuid == Self.service else { return }
        guard error == nil,
              let write = service.characteristics?.first(where: { $0.uuid == Self.writeID }),
              write.properties.contains(.writeWithoutResponse),
              let notify = service.characteristics?.first(where: { $0.uuid == Self.notifyID }),
              notify.properties.contains(.notify) || notify.properties.contains(.indicate) else {
            logBLE("特征发现失败：err=\(error?.localizedDescription ?? "无")")
            fail(CWL("指令服务缺少写入或通知能力。"), retryable: false)
            return
        }
        writeCharacteristic = write
        notifyCharacteristic = notify
        let maxLen = item.maximumWriteValueLength(for: .withoutResponse)
        logBLE("特征就绪：maxWriteNR=\(maxLen) · isNotifying=\(notify.isNotifying)")
        if notify.isNotifying { beginPrecommunication() }
        else { item.setNotifyValue(true, for: notify) }
    }

    func peripheral(_ item: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard isCurrent(item), !disconnecting, characteristic === notifyCharacteristic else { return }
        guard error == nil, characteristic.isNotifying else {
            logBLE("开启通知失败：err=\(error?.localizedDescription ?? "无") · isNotifying=\(characteristic.isNotifying)")
            fail(CWL("蓝牙通知已关闭或启用失败。"), retryable: true)
            return
        }
        logBLE("BLE 通知已启用")
        if phase == .discovering { beginPrecommunication() }
    }

    func peripheral(_ item: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard isCurrent(item), !disconnecting, characteristic === notifyCharacteristic else { return }
        guard error == nil, let data = characteristic.value else {
            logBLE("读取通知值失败：err=\(error?.localizedDescription ?? "无")")
            fail(CWL("读取蓝牙通知失败。"), retryable: true)
            return
        }
        let captured = epoch
        for wire in assembler.append(data) {
            guard epoch == captured, !disconnecting else { return }
            do {
                let plain = try crypto.decrypt(wire)
                let frame = try VehicleBLEFrame.decode(plain)
                invalidPacketCount = 0
                handle(frame)
            } catch {
                invalidPacketCount += 1
                if invalidPacketCount == 1 || invalidPacketCount == 8 {
                    let wireSerial: UInt16 = wire.count >= 2
                        ? (UInt16(wire[wire.count - 2]) << 8 | UInt16(wire[wire.count - 1]))
                        : 0
                    logBLE("RX 解密/解析失败(#\(invalidPacketCount))：phase=\(phase.rawValue) · wireLen=\(wire.count) · wireSerial=\(wireSerial) · err=\(error.localizedDescription)")
                    if phase == .pairing && !pairingReadyNotified && wire.count == 13 && wireSerial == 2 {
                        logBLE("检测到车机就绪前收到旧会话包（可能提前按了 P 键），自动重连重新发起配对")
                        autoPairOnPrecomm = true
                        fail(CWL("检测到提前按了 P 键，正在自动重连重试；请等提示「车机已就绪」后再按 P 键…"), retryable: true)
                        return
                    }
                }
                if invalidPacketCount >= 8 {
                    if phase == .authenticating { authenticationFailed(CWL("保存的密钥无法验证车辆回复。")) }
                    else { fail(CWL("连续收到无法验证的蓝牙数据，将重新认证。"), retryable: wantsSession) }
                    return
                }
            }
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse item: CBPeripheral) {
        guard isCurrent(item), !disconnecting else { return }
        pumpWrites()
    }

    func peripheral(_ item: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard isCurrent(item), !disconnecting, invalidatedServices.contains(where: { $0.uuid == Self.service }) else { return }
        fail(CWL("车辆指令服务已变化，将重新连接。"), retryable: true)
    }
}
