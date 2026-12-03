import AVFoundation
import MediaPlayer
import UIKit

/// 车把按键控制 CarPlay（1.0.48 起；1.0.50 切歌改用闭包版 addTarget(handler:)；1.0.51 上下对调、弹回只在尽头、接管时占住正在播放位；1.0.52 占位加播放速率/激活会话、定时主动查接管状态；1.0.53 占位时播无声音频 + 置 playback category + 显式 enable 命令；1.0.54 会话改不可混音（照春风 HandlebarRemote），无声音量 0.01；1.0.55 上下调换回来（用户要求）、确认/返回改走音量键双击）。
///
/// 映射（用户 2026-12-03 定，1.0.55 修）：
///   音量加（单击）= 上，音量减（单击）= 下，
///   双击音量加 = 确认，双击音量减 = 返回。
///   左右（上一曲/下一曲）用户 2026-12-03 说算了、不要了。
///
/// 原理：方向统一发给 CarPlay 的旋钮 HID（`receiver.press`），iOS 自己移焦点，
/// 不用猜 CarPlay 界面布局、不用自己画焦点、不用合成点击——旋钮就是
/// 宝马 iDrive 那套，CarPlay 原生支持。
///   上 = .knobPrevious（上一项），下 = .knobNext（下一项），
///   确认 = .select，返回 = .back。
///
/// 输入来源：
///   音量加/减走 AVAudioSession.outputVolume 的 KVO（可靠，任何 App 播放都触发），
///   认出方向后把音量弹回目标值（这样导航不改音量）；目标值取开启时的音量，
///   若在 0 或 1 的尽头则先挪到 0.5，保证上下都有余量。
///   确认/返回改走音量键双击（1.0.55）：单击等 0.3 秒看第二下有没有来，
///   两下同向就是确认/返回，只一下就是上/下。单击会有 0.3 秒延迟（要等双击窗口），
///   这是双击判定必须付的代价。
///   上一曲/下一曲/播放暂停仍走 MPRemoteCommandCenter（尽力拦截；1.0.50–1.0.54
///   四轮实车测都没效果，CarPlayAudio 会重置音频会话、占位抢不过它，所以
///   确认/返回不再指望这条路，只留着当备用）。
final class HandlebarControl {
    /// 设置开关（UserDefaults key），默认关。
    static let enabledKey = "carwithin.handlebar.enabled"

    var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.enabledKey) }
    }

    /// 调用方决定当前是否该接管按键：只在 CarPlay 界面且 CarPlay 已连接时才接管，
    /// 否则按键恢复原功能（调音量/切歌）。
    var shouldHandle: () -> Bool = { false }
    /// 按键翻译出的 CarPlay 控制，调用方接到后调 `receiver.press`。
    var onControl: (CarPlayControl) -> Void = { _ in }

    private var volumeObservation: NSKeyValueObservation?
    private var lastVolume: Float = 0.5
    /// 目标音量：导航时音量被弹回这里。开启接管时取当前音量（在尽头则挪到 0.5）。
    private var targetVolume: Float = 0.5
    /// 正在用代码弹回音量：这次 KVO 是自己引起的，忽略，不当一次按键。
    private var snappingVolume = false
    /// 音量滑杆（MPVolumeView 里那个），用来用代码改系统音量。
    private var volumeSlider: UISlider?
    /// 强持有 MPVolumeView：slider 是它的子视图，不留着它，slider 会跟着释放成野指针。
    private var retainedVolumeView: MPVolumeView?

    /// 播放暂停的双击/长按判定：第一下先等 0.35 秒，第二下到了就是返回，没到就是确认。
    private var playPauseWorkItem: DispatchWorkItem?
    private var playPausePending = false
    /// 音量键双击判定（1.0.55）：单击先等 0.3 秒看第二下有没有来，两下同向
    /// 就是确认/返回，只一下就是上/下。单击因此有 0.3 秒延迟。
    private var volumeTapWorkItem: DispatchWorkItem?
    private var volumeTapPendingIsUp: Bool?
    private var lastVolumeTapTime: TimeInterval = 0
    /// 上一次判定时是否在接管：刚变成“该接管”那一刻记下目标音量。
    private var wasHandling = false
    /// 闭包版 addTarget(handler:) 返回的 token，stop 时用它注销。
    private var previousTrackToken: Any?
    private var nextTrackToken: Any?
    private var togglePlayPauseToken: Any?
    /// 是否占住了“正在播放”位：切歌/播放暂停键（AVRCP）只会发给正在播放的 App，
    /// 没放音乐时没人占位、命令就没地方去，所以接管时 CarWithin 自己占位。
    private var didClaimNowPlaying = false
    /// 定时检查接管状态：claim 不能只靠按键触发——用户可能先按切歌键（那时
    /// 命令还没发过来，isHandlingNow 根本不会被调到），所以每 2 秒主动查一次，
    /// CarPlay 一跑起来且开关开着就占住正在播放位。
    private var stateTimer: Timer?

    /// 当前是否该接管（开关开着且在 CarPlay 界面且 CarPlay 已连接）。
    /// 刚变成“该接管”那一刻记下目标音量（在尽头则挪到 0.5）并占住“正在播放”位；
    /// 刚变成“不接管”那一刻把“正在播放”位还回去。
    private func isHandlingNow() -> Bool {
        let handling = isEnabled && shouldHandle()
        if handling && !wasHandling {
            noteHandlingBegan()
            claimNowPlaying()
        } else if !handling && wasHandling {
            releaseNowPlaying()
        }
        wasHandling = handling
        return handling
    }

    /// 占住“正在播放”位：切歌/播放暂停键的蓝牙命令（AVRCP）只发给正在播放的 App。
    /// 没放音乐时没人占位，命令直接丢了、CarWithin 根本收不到——所以接管开始时
    /// CarWithin 自己把 nowPlayingInfo 置上，让系统把命令发给它。
    /// 1.0.54 修（对照春风 opencfmoto-ios 的 HandlebarRemote.swift 查实）：
    /// 春风的确认/返回也是走 MPRemoteCommandCenter（togglePlayPause→select，
    /// next→forward，previous→backward），音量监听只是实验性的、可选的路径，
    /// 默认是关的。关键差在会话：春风用的是**不可混音**的 `.playback`
    ///（`options: []`），注释写明“iOS 只把 AVRCP 发给正在播放的 App，
    /// 而正在播放的 App 需要一个不可混音、真正在播的 .playback 会话”。
    /// 我 1.0.53 用的是 `.mixWithOthers`（可混音），系统根本不认 CarWithin
    /// 是正在播放的 App，命令还是发不过来。改成不可混音。
    /// 代价（春风也一样）：开接管会打断正在放的音乐（音乐 App 会暂停），
    /// 关接管或音乐 App 重新播放时会把它抢回去。
    /// 注意：这会暂时顶掉音乐 App 的锁屏正在播放显示，退出接管时还回去。
    private func claimNowPlaying() {
        guard !didClaimNowPlaying else { return }
        let session = AVAudioSession.sharedInstance()
        // 不可混音 .playback（options 为空）：只有这样系统才认本 App 是正在播放。
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
        startSilentAudio()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "CarWithin",
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            MPMediaItemPropertyPlaybackDuration: 3600.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
        ]
        didClaimNowPlaying = true
    }

    /// 把“正在播放”位还回去（退出接管时调）。
    private func releaseNowPlaying() {
        guard didClaimNowPlaying else { return }
        stopSilentAudio()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        didClaimNowPlaying = false
    }

    // MARK: - 无声音频（让系统认定本 App 正在播放，AVRCP 命令才会发过来）

    private var silentEngine: AVAudioEngine?
    private var silentPlayer: AVAudioPlayerNode?

    /// 播 1 秒静音循环（无声，只为占住“正在播放”）。音量 0.01（照春风的
    /// 做法：静音 PCM 循环、音量 0.01，几乎听不见，但让系统认定在播）。
    private func startSilentAudio() {
        guard silentEngine == nil else { return }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        player.volume = 0.01
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: nil)
        let format = engine.mainMixerNode.outputFormat(forBus: 0)
        let frameCount = AVAudioFrameCount(format.sampleRate) // 1 秒
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return }
        buffer.frameLength = frameCount // 全零 = 静音
        player.scheduleBuffer(buffer, at: nil, options: .loops)
        do {
            try engine.start()
            player.play()
            silentEngine = engine
            silentPlayer = player
        } catch {
            silentEngine = nil
            silentPlayer = nil
        }
    }

    private func stopSilentAudio() {
        silentPlayer?.stop()
        silentEngine?.stop()
        silentPlayer = nil
        silentEngine = nil
    }

    init() {
        lastVolume = AVAudioSession.sharedInstance().outputVolume
        targetVolume = lastVolume
    }

    deinit {
        stop()
    }

    /// 开始监听（App 启动时调一次；开关与接管条件在回调里再判）。
    func start() {
        volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let self, let newVolume = change.newValue else { return }
            self.handleVolumeChange(newVolume)
        }
        // 1.0.50 修：切歌/播放暂停改用闭包版 addTarget(handler:)。
        // selector 版 addTarget(self, action:) 在纯 Swift 类（非 NSObject 子类）上
        // 注册时直接 doesNotRecognizeSelector 闪退——1.0.48、1.0.49 两次崩溃日志
        // 都是同一处（HandlebarControl.start() → addTarget:action:usingExtendedStatus:），
        // 带 event 参数的签名也没救。闭包版不走 selector，不会再崩。
        let center = MPRemoteCommandCenter.shared()
        // 1.0.53：显式把三个命令置 enabled（缺省虽是 true，但显式置上更稳）。
        center.previousTrackCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        previousTrackToken = center.previousTrackCommand.addTarget { [weak self] _ in
            self?.handlePreviousTrack() ?? .commandFailed
        }
        nextTrackToken = center.nextTrackCommand.addTarget { [weak self] _ in
            self?.handleNextTrack() ?? .commandFailed
        }
        togglePlayPauseToken = center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.handleTogglePlayPause() ?? .commandFailed
        }
        // 1.0.52：每 2 秒主动查一次接管状态。只靠按键触发 claim 不够——
        // 用户先按切歌键时命令还没发过来，isHandlingNow 不会被调到，占位
        // 永远等不到；定时查让 CarPlay 一跑起来就占位，不用先按音量键。
        stateTimer?.invalidate()
        stateTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            _ = self?.isHandlingNow()
        }
    }

    /// 停止监听（一般不用调，单例跟 App 同寿）。
    func stop() {
        volumeObservation?.invalidate()
        volumeObservation = nil
        stateTimer?.invalidate()
        stateTimer = nil
        releaseNowPlaying()
        let center = MPRemoteCommandCenter.shared()
        if let token = previousTrackToken { center.previousTrackCommand.removeTarget(token) }
        if let token = nextTrackToken { center.nextTrackCommand.removeTarget(token) }
        if let token = togglePlayPauseToken { center.togglePlayPauseCommand.removeTarget(token) }
        previousTrackToken = nil
        nextTrackToken = nil
        togglePlayPauseToken = nil
        playPauseWorkItem?.cancel()
        playPauseWorkItem = nil
        volumeTapWorkItem?.cancel()
        volumeTapWorkItem = nil
        volumeTapPendingIsUp = nil
    }

    /// 接管开始时调：记下当前音量当目标值（在尽头则挪到 0.5，保证上下都有余量）。
    func noteHandlingBegan() {
        let current = AVAudioSession.sharedInstance().outputVolume
        targetVolume = current
        lastVolume = current
        if targetVolume <= 0.0 || targetVolume >= 1.0 {
            targetVolume = 0.5
            setSystemVolume(0.5)
            lastVolume = 0.5
        }
    }

    // MARK: - 音量键（上/下）

    private func handleVolumeChange(_ newVolume: Float) {
        if snappingVolume {
            snappingVolume = false
            lastVolume = newVolume
            return
        }
        let oldVolume = lastVolume
        lastVolume = newVolume
        guard isHandlingNow() else { return }
        guard abs(newVolume - oldVolume) > 0.001 else { return }
        // 1.0.51 修：别每按一次都弹回音量（那是 1.0.50 延迟的主因：每按一次就
        // 走一遍 MPVolumeView 滑杆、触发一次多余 KVO）。
        // 改成只在快到尽头（>0.9 或 <0.1）时才弹回 0.5，平时让音量随按键漂，
        // 方向只看增减。这样大多数按键都不用等弹回，快得多。
        if newVolume > 0.9 || newVolume < 0.1 {
            setSystemVolume(0.5)
            lastVolume = 0.5
        }
        // 1.0.55：确认/返回改走音量键双击。单击等 0.3 秒看第二下有没有来：
        // 0.3 秒内同向再来一下就是双击（音量加=确认，音量减=返回），
        // 没来就是单击（音量加=上，音量减=下）。
        // 上下方向按用户要求调换回来：音量加 = knobPrevious，音量减 = knobNext。
        let isUp = newVolume > oldVolume
        let now = Date().timeIntervalSince1970
        if let pendingIsUp = volumeTapPendingIsUp, pendingIsUp == isUp, now - lastVolumeTapTime < 0.3 {
            // 双击：取消等着的那一下单击，改发确认/返回。
            volumeTapWorkItem?.cancel()
            volumeTapWorkItem = nil
            volumeTapPendingIsUp = nil
            lastVolumeTapTime = 0
            if isUp {
                onControl(.select) // 双击音量加 = 确认
            } else {
                onControl(.back) // 双击音量减 = 返回
            }
            return
        }
        // 单击候选：先等 0.3 秒，第二下没来再发上/下。
        volumeTapWorkItem?.cancel()
        volumeTapPendingIsUp = isUp
        lastVolumeTapTime = now
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.volumeTapWorkItem = nil
            self.volumeTapPendingIsUp = nil
            if isUp {
                self.onControl(.knobPrevious) // 音量加 = 上
            } else {
                self.onControl(.knobNext) // 音量减 = 下
            }
        }
        volumeTapWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: workItem)
    }

    private func setSystemVolume(_ value: Float) {
        if volumeSlider == nil {
            let volumeView = MPVolumeView(frame: CGRect(x: -100, y: -100, width: 10, height: 10))
            volumeSlider = volumeView.subviews.compactMap { $0 as? UISlider }.first
            // 1.0.49 修：volumeView 必须留着。之前用 `_ = volumeView` 丢弃，
            // 函数返回就释放，slider 是它的子视图跟着释放，volumeSlider 成野指针，
            // 下次调 setValue 直接 crash。改成强引用持有。
            retainedVolumeView = volumeView
        }
        guard let slider = volumeSlider else { return }
        snappingVolume = true
        slider.setValue(value, animated: false)
        slider.sendActions(for: .touchUpInside)
    }

    // MARK: - 上一曲/下一曲/播放暂停（左/右/确认/返回）
    // 纯 Swift 方法，由 addTarget(handler:) 的闭包直接调，不走 selector。

    private func handlePreviousTrack() -> MPRemoteCommandHandlerStatus {
        guard isHandlingNow() else { return .commandFailed }
        // 1.0.55：跟音量键同理调换回来。上一曲（左）走 knobPrevious、
        // 下一曲（右）走 knobNext。注：这条路 1.0.50–1.0.54 四轮都没效果，
        // 左右用户已说不要了，只留着当备用。
        onControl(.knobPrevious) // 上一曲 = 左
        return .success
    }

    private func handleNextTrack() -> MPRemoteCommandHandlerStatus {
        guard isHandlingNow() else { return .commandFailed }
        onControl(.knobNext) // 下一曲 = 右
        return .success
    }

    private func handleTogglePlayPause() -> MPRemoteCommandHandlerStatus {
        guard isHandlingNow() else { return .commandFailed }
        if playPausePending {
            // 0.35 秒内第二下：长按（按住重复发命令）或双击 = 返回。
            playPausePending = false
            playPauseWorkItem?.cancel()
            playPauseWorkItem = nil
            onControl(.back)
            return .success
        }
        playPausePending = true
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.playPausePending = false
            self.playPauseWorkItem = nil
            self.onControl(.select) // 单下 = 确认
        }
        playPauseWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: workItem)
        return .success
    }
}
