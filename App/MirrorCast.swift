import Foundation
import ReplayKit
import UIKit

/// 镜像投屏控制器（1.0.17 新增，1.0.18 改用系统选择器视图）：主 App 侧管理录屏广播扩展的启动/停止。
///
/// 机制：iOS 录屏广播扩展（Broadcast/，ScreenCast target）是独立进程，
/// 由系统录屏框架拉起。主 App 用 RPSystemBroadcastPickerView（Pro+ 同款做法，
/// preferredExtension 预选我们的扩展）弹出开播确认，用户点一下即开播。
///
/// 1.0.17 曾用 RPBroadcastActivityViewController 弹选择器，实测点「开始镜像投屏」
/// 即卡死（界面灰掉无响应），故 1.0.18 改走 RPSystemBroadcastPickerView。
/// 启停都由系统选择器接管，不再持有 RPBroadcastController，也不再调
/// startBroadcast/finishBroadcast。
/// 开播状态由扩展自己报（Darwin 通知，见 broadcastStartedName）：
/// 扩展的 broadcastStarted/broadcastFinished 里发通知，主 App 订阅后改状态。
/// 这是唯一来源——只有我们自己的扩展开播才算镜像，手机自带录屏根本不经过
/// 扩展，所以再也不会误显示。1.0.18–1.0.21 用 isCaptured 跟踪是错的：
/// 控制中心录屏也会让 isCaptured 变 true；1.0.21 加的时间戳门也有洞，
/// 选择器弹出后用户一取消，时间戳还留着，120 秒内一录屏就误判。
///
/// iOS 限制（回報过用户）：开播必须用户点一下确认，App 不能零点击编程
/// 拉起扩展。所以「镜像自动启动」是半自动：车机蓝牙就绪后自动发 0x71
/// 开导航投屏（不用用户动手），再自动弹出开播选择器，用户点一下
/// 「开始直播」即开播。App 在后台时弹不出选择器，那时只发 0x71，
/// 等用户回到前台再手动点「开始镜像投屏」。
///
/// 互斥：镜像与 CarPlay 二选一。开始镜像时若 CarPlay 在跑，先停 CarPlay；
/// 启动 CarPlay 时若镜像在跑，先停镜像。只停对方的推流，不碰蓝牙/配对/0x71。
final class MirrorCastController: NSObject {
    /// 录屏扩展 bundle id（与 ScreenCast target 的 PRODUCT_BUNDLE_IDENTIFIER 一致）。
    static let extensionBundleID = "com.hanlinzhou.SameDeviceCarPlayPoC.screencast"

    /// 扩展开播/停播的 Darwin 通知名（扩展在 broadcastStarted/broadcastFinished 里发）。
    static let broadcastStartedName: CFString = "com.hanlinzhou.carwithin.broadcast.started" as CFString
    static let broadcastFinishedName: CFString = "com.hanlinzhou.carwithin.broadcast.finished" as CFString
    /// 扩展开播心跳的 Darwin 通知名（扩展开播后每 2 秒发一次，1.0.29）。
    static let broadcastHeartbeatName: CFString = "com.hanlinzhou.carwithin.broadcast.heartbeat" as CFString
    /// 最近一次收到心跳的时间（1.0.29 看门狗用）。
    private var lastHeartbeatAt: Date?
    /// 看门狗：每 2 秒查一次，正在镜像但超过 6 秒没心跳，说明扩展已死
    /// 或停播通知丢了，自己回“准备就绪”，不卡在“正在镜像投屏”。
    private var heartbeatWatchdog: Timer?

    override init() {
        super.init()
        startObservingBroadcastState()
        // 1.0.43/1.0.47：回前台时把心跳基线刷成“3 秒前”。App 在后台被挂起时收不到心跳，
        // lastHeartbeatAt 停在切后台那一刻；一回前台看门狗立刻看到“超过 6 秒没心跳”
        // 就误判扩展死了，把 isMirroring 打回 false，三角变回 ▶。
        // 1.0.47 把宽限从 6 秒砍到 3 秒：心跳每 2 秒一次，3 秒够等一轮心跳，
        // 扩展真死了 3 秒后看门狗就判死，不用等满 6 秒（用户嫌 6 秒太慢）。
        NotificationCenter.default.addObserver(
            self, selector: #selector(noteForeground),
            name: UIApplication.willEnterForegroundNotification, object: nil)
        // 1.0.45/1.0.46/1.0.47：锁屏断开重连。锁屏会杀掉录屏广播（iOS 行为），解锁后须重新开播。
        // 切后台那一刻记下来（App 被挂起前一定能收到 didEnterBackground）。
        // 1.0.47 再加锁屏通知：有开机密码的机子锁屏时一定会发，收到它就等于确认
        // 广播已被锁屏杀掉，解锁回前台不必等看门狗，直接弹选择器（约 0 秒）。
        // 没密码的机子发不出锁屏通知，走 didEnterBackground + 看门狗兜底路（约 3 秒）。
        NotificationCenter.default.addObserver(
            self, selector: #selector(noteEnteredBackground),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(noteDeviceLocked),
            name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
    }

    /// 回前台：心跳基线刷成“3 秒前”，防看门狗拿切后台前的旧时间戳误判扩展已死，
    /// 同时只给 3 秒宽限（够等一轮 2 秒心跳），扩展真死了 3 秒后就判死。
    @objc private func noteForeground() {
        lastHeartbeatAt = Date() - 3.0
    }

    /// 锁屏断开后待重连（1.0.45）：锁屏时正在镜像，广播会被 iOS 杀掉，记下来，
    /// 解锁回镜像界面时自动弹开播选择器。只记一次，重连尝试后清掉。
    private(set) var needsReconnectAfterLock = false

    /// 锁屏已确认杀掉广播（1.0.47）：收到锁屏通知时正在镜像，广播必死无疑。
    /// 有这个标记，解锁回前台可直接断言已死、立即弹选择器，不必等看门狗。
    private(set) var lockKilledBroadcast = false

    /// 锁屏通知到了：若正在镜像，广播马上会被 iOS 杀掉，记一笔“已确认死”。
    /// 锁屏通知在 App 被挂起前送达，所以这里还能跑。
    @objc private func noteDeviceLocked() {
        if isMirroring {
            lockKilledBroadcast = true
            needsReconnectAfterLock = true
        }
    }

    /// 切后台了：若正在镜像，广播可能被杀（锁屏一定会杀），记一笔待重连。
    /// didEnterBackground 在 App 被挂起前一定送达，所以这里还能跑。
    @objc private func noteEnteredBackground() {
        if isMirroring {
            needsReconnectAfterLock = true
        }
    }

    /// 锁屏断开后立即重连（1.0.47）：解锁回前台时调，约 0 秒弹选择器。
    /// 只有锁屏通知确认过“广播已死”才走这条路：锁屏必杀广播，isMirroring
    /// 那个旧的 true 可以直接翻回 false，不必等看门狗。
    /// 切后台没锁屏时广播可能还活着，绝不能硬判死，走下面的看门狗路。
    /// 返回 true 表示已弹出选择器。
    @discardableResult
    func reconnectAfterLockImmediately(from presenter: UIViewController) -> Bool {
        guard lockKilledBroadcast else { return false }
        lockKilledBroadcast = false
        needsReconnectAfterLock = false
        if isMirroring {
            setMirroring(false)
        }
        guard UIApplication.shared.applicationState == .active else { return false }
        guard presenter.isViewLoaded, presenter.view.window != nil else { return false }
        onRequestOpenNavigation?()
        startMirror(from: presenter)
        return true
    }

    /// 锁屏断开后重连（1.0.45）：解锁回镜像界面时调。自动弹开播选择器，
    /// 用户点一下「开始直播」即恢复。iOS 限制：开播必须用户点一下确认，
    /// App 不能零点击编程拉起扩展，所以这里是半自动，不是全自动。
    /// 返回 true 表示已弹出选择器。
    @discardableResult
    func reconnectAfterLockIfNeeded(from presenter: UIViewController) -> Bool {
        guard needsReconnectAfterLock else { return false }
        // 1.0.46：先判 isMirroring 再清标记。解锁那一刻 isMirroring 还是旧的 true
        //（扩展已死但 App 还没发现，看门狗约 6 秒后才翻回 false），
        // 若先清标记再返回，这一枪就白白消耗掉，之后再也不会重连。
        guard !isMirroring else { return false }
        needsReconnectAfterLock = false
        lockKilledBroadcast = false
        guard UIApplication.shared.applicationState == .active else { return false }
        // 防线（1.0.30 同款）：view 还没进 window 时不弹选择器，系统弹框没地方挂会闪退。
        guard presenter.isViewLoaded, presenter.view.window != nil else { return false }
        // 仪表可能已退出接收态，补发 0x71 让它先进接收态（与自动启动同款）。
        onRequestOpenNavigation?()
        startMirror(from: presenter)
        return true
    }

    /// 订阅扩展的开播/停播 Darwin 通知（扩展是独立进程，靠 Darwin 通知跨进程报状态）。
    private func startObservingBroadcastState() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        let handler: CFNotificationCallback = { _, observer, name, _, _ in
            guard let observer, let name else { return }
            // 只把 Sendable 的 Unmanaged 指针带进主线程闭包，里面再还原成 controller：
            // 直接在 @Sendable 闭包里捕获非 Sendable 的 controller，Swift 6 编译不过。
            let unmanaged = Unmanaged<MirrorCastController>.fromOpaque(observer)
            let isHeartbeat = name.rawValue == MirrorCastController.broadcastHeartbeatName
            let started = name.rawValue == MirrorCastController.broadcastStartedName
            // Darwin 通知回调不在主线程，回主线程改状态。
            DispatchQueue.main.async {
                let controller = unmanaged.takeUnretainedValue()
                if isHeartbeat {
                    // 心跳只续时间：证明扩展还活着、还在播。
                    controller.lastHeartbeatAt = Date()
                    // 1.0.42：心跳本身就是“扩展在播”的证明。开播通知只发一次，
                    // 若 App 当时被挂起/通知没送达，isMirroring 会一直是 false，
                    // 仪表出画面了但按钮三角不变——收到心跳就自己纠回 true。
                    if !controller.isMirroring {
                        controller.setMirroring(true)
                    }
                    return
                }
                if started { controller.broadcastDidStart() }
                else { controller.broadcastDidFinish() }
            }
        }
        CFNotificationCenterAddObserver(center, observer, handler,
                                        Self.broadcastStartedName, nil, .deliverImmediately)
        CFNotificationCenterAddObserver(center, observer, handler,
                                        Self.broadcastFinishedName, nil, .deliverImmediately)
        CFNotificationCenterAddObserver(center, observer, handler,
                                        Self.broadcastHeartbeatName, nil, .deliverImmediately)
        // 看门狗与心跳订阅同起：App 一启动就跑，正在镜像才起作用。
        heartbeatWatchdog = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.isMirroring else { return }
            if let last = self.lastHeartbeatAt, Date().timeIntervalSince(last) <= 6.0 { return }
            // 超过 6 秒没心跳：扩展已死或停播通知丢了，状态是 stale 的，自己纠回来。
            self.setMirroring(false)
        }
    }

    /// 扩展真的开播了（用户在系统确认框点了「开始直播」）：标正在镜像，
    /// 再发 0x71 让仪表进投屏接收态（仪表须先进接收态才回 RTCP pong）。
    private func broadcastDidStart() {
        guard !isMirroring else { return }
        lastHeartbeatAt = Date()
        setMirroring(true)
        // 扩展刚启动：把当前电量提醒开关状态补发一次（1.0.33）。
        // 扩展读不到主 App 的 UserDefaults，靠这个 Darwin 通知接力。
        AlertRelay.postBatterySwitchCurrent()
        onRequestOpenNavigation?()
    }

    /// 扩展停播了：标不在镜像。
    private func broadcastDidFinish() {
        guard isMirroring else { return }
        lastHeartbeatAt = nil
        setMirroring(false)
    }

    /// 镜像方向 UserDefaults key：0=自动，90/180/270=手动指定。
    static let rotationKey = "carwithin.mirror.rotation"
    /// 显示模式 UserDefaults key：0 铺满 / 1 完整 / 2 拉伸。
    static let displayModeKey = "carwithin.mirror.displayMode"
    /// 画质档位 UserDefaults key：0 清晰 / 1 均衡 / 2 流畅。
    static let qualityKey = "carwithin.mirror.quality"

    /// 当前是否在镜像（屏幕正在被录制/广播）。
    private(set) var isMirroring = false

    /// 系统录屏选择器视图（Pro+ 同款）：preferredExtension 预选我们的扩展，
    /// 编程触发它内部的按钮即弹出系统开播确认。挂在 presenter 的 view 上，
    /// 放在屏幕外（不可见但留在层级里），「开始镜像投屏」按钮本身只负责
    /// 视觉，点按由本选择器接管。
    private var pickerView: RPSystemBroadcastPickerView?

    /// 状态变化回调（主线程）：镜像开/停时刷新首页按钮与状态文字。
    var onStateChanged: ((Bool) -> Void)?
    /// 开播失败回调（主线程）：把原因显示给用户。
    var onError: ((String) -> Void)?
    /// 需要停 CarPlay 时的回调（主线程）：由 ReceiverViewController 接管。
    var onRequestStopCarPlay: (() -> Void)?
    /// 需要发 0x71 开导航投屏时的回调（主线程）：由 ReceiverViewController 接管。
    var onRequestOpenNavigation: (() -> Void)?

    /// 镜像方向：0=自动，90/180/270=手动指定。改了立刻经 Darwin 通知发给扩展。
    var rotationDegrees: Int {
        get { UserDefaults.standard.integer(forKey: Self.rotationKey) }
        set {
            let clamped = [0, 90, 180, 270].contains(newValue) ? newValue : 0
            UserDefaults.standard.set(clamped, forKey: Self.rotationKey)
            OrientationRelay.setManualRotation(clamped)
        }
    }

    /// 显示模式：0 铺满 / 1 完整 / 2 拉伸。改了立刻经 Darwin 通知发给扩展。
    var displayMode: Int {
        get { UserDefaults.standard.integer(forKey: Self.displayModeKey) }
        set {
            let clamped = min(max(newValue, 0), 2)
            UserDefaults.standard.set(clamped, forKey: Self.displayModeKey)
            DisplayFitRelay.setMode(clamped)
        }
    }

    /// 画质档位：0 清晰（20 FPS / 2 Mbps）/ 1 均衡（30 FPS / 1.5 Mbps）/
    /// 2 流畅（25 FPS / 800 kbps）。改了立刻经 Darwin 通知发给扩展，
    /// 编码器在下次开播时按新档位配，播中改档位下次开播才生效。
    var quality: Int {
        get { UserDefaults.standard.integer(forKey: Self.qualityKey) }
        set {
            let clamped = min(max(newValue, 0), 2)
            UserDefaults.standard.set(clamped, forKey: Self.qualityKey)
            QualityRelay.setQuality(clamped)
        }
    }

    /// 主 App 启动时调一次：开始发方向与显示模式（每 2 秒重发，扩展晚启动也能学会）。
    func startPostingRelays() {
        OrientationRelay.startPosting()
        DisplayFitRelay.startPosting()
        QualityRelay.startPosting()
        // 把存好的方向与模式立刻发一次（startPosting 内部会读 UserDefaults 发模式；
        // 方向由 postCurrent 发当前设备方向，手动方向由 postManualRotation 发存好的值）。
        OrientationRelay.setManualRotation(rotationDegrees)
        DisplayFitRelay.setMode(displayMode)
        QualityRelay.setQuality(quality)
    }

    // MARK: - 系统选择器

    /// 把选择器视图挂到 presenter 的 view 上（屏幕外，不可见但留在层级里）。
    /// 必须带一个非零 frame 创建：零 frame 创建时内部按钮按零尺寸布局，
    /// 之后再改尺寸也不会重新布局，按钮就一直空白（Pro+ 注释）。
    private func attachPicker(to presenter: UIViewController) {
        guard pickerView == nil else { return }
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        picker.preferredExtension = Self.extensionBundleID
        picker.showsMicrophoneButton = false
        // 放在屏幕外：不挡住「开始镜像投屏」按钮的视觉，点按由 triggerPicker 编程触发。
        picker.frame = CGRect(x: -100, y: -100, width: 44, height: 44)
        presenter.view.addSubview(picker)
        pickerView = picker
    }

    /// 编程点一下选择器内部的按钮，弹出系统录屏确认框。
    /// 未开播时弹「开始直播」确认，开播中时弹「停止直播」确认，系统自己按状态切换。
    private func triggerPicker() {
        guard let picker = pickerView else { return }
        func findButton(in view: UIView) -> UIButton? {
            if let button = view as? UIButton { return button }
            for subview in view.subviews {
                if let button = findButton(in: subview) { return button }
            }
            return nil
        }
        if let button = findButton(in: picker) {
            button.sendActions(for: .touchUpInside)
        } else {
            onError?(CWL("打不开系统录屏选择器，请重试。"))
        }
    }

    // MARK: - 手动启动 / 停止

    /// 点「开始镜像投屏」：触发系统选择器，弹出开播确认，用户点一下即开播。
    /// 开始前先请对方停 CarPlay（互斥）由调用方做（mirrorStartTapped 里已停）。
    func startMirror(from presenter: UIViewController) {
        guard !isMirroring else { return }
        attachPicker(to: presenter)
        triggerPicker()
    }

    /// 点「停止镜像投屏」：再触发一次选择器，弹出停播确认，用户点一下即停播。
    /// 手动停就是不想重连，把锁屏待重连标记清掉，免得停播后又自动弹出来。
    func stopMirror() {
        guard isMirroring else { return }
        needsReconnectAfterLock = false
        lockKilledBroadcast = false
        triggerPicker()
    }

    // MARK: - 自动启动（半自动）

    /// 车机蓝牙就绪时由自动启动流程调（与 CarPlay 自动启动同一触发）。
    /// 0x71 不管前后台都自动发（BLE 后台可用）；开播选择器只有 App 在前台
    /// 时才能弹出来——后台时只发 0x71，返回 false，调用方不要再弹，
    /// 也不要因此去启动 CarPlay（用户要的是镜像），等用户回前台手动点。
    /// 返回 true 表示已弹出选择器（等用户点确认）。
    @discardableResult
    func autoStartMirrorIfNeeded(from presenter: UIViewController) -> Bool {
        guard !isMirroring else { return false }
        onRequestOpenNavigation?()
        guard UIApplication.shared.applicationState == .active else { return false }
        // 防线（1.0.30）：view 还没进 window 时不弹选择器，系统弹框没地方挂会闪退。
        guard presenter.isViewLoaded, presenter.view.window != nil else { return false }
        startMirror(from: presenter)
        return true
    }

    // MARK: - 内部

    private func setMirroring(_ mirroring: Bool) {
        guard isMirroring != mirroring else { return }
        isMirroring = mirroring
        onStateChanged?(mirroring)
    }
}
