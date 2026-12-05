import AVFoundation
import MediaPlayer
import UIKit

/// 车把按键控制 CarPlay（1.0.48 起；1.0.50 切歌改用闭包版 addTarget(handler:)；1.0.51 上下对调、弹回只在尽头、接管时占住正在播放位；1.0.52 占位加播放速率/激活会话、定时主动查接管状态；1.0.53 占位时播无声音频 + 置 playback category + 显式 enable 命令；1.0.54 会话改不可混音（照春风 HandlebarRemote），无声音量 0.01；1.0.55 上下调换回来（用户要求）、确认/返回改走音量键双击（错了，1.0.56 撤掉）；1.0.56 撤双击、无声音频改 AVAudioPlayer+静音 WAV（照春风）、定时保活重抢正在播放位；1.0.57 再注册 play/pause 命令；1.0.58 加设置页诊断（上次收到按下/上次滚动/正在播放位/接管状态），不再猜、按实车凭据修；1.0.59 诊断加持久占位记录（上次占住正在播放位+占住时无声播没播）；1.0.60 把其余可能发来的命令也注册上（快进/快退/跳过/停止），1.0.59 实车证明占位没问题但按下还是从未收到，命令可能不是 toggle/play/pause 而是另一种；1.0.60 实车+备忘录测试证明 MPRemoteCommandCenter 这条路死了（全部命令注册了还是从未收到）、按下也不是 HID 键盘按键（备忘录里打不出字），所以 1.0.61 改走双滚：同方向两下、间隔 ≤2 秒 = 确认/返回（用户 2026-12-03 16:03 定的规则），走能用的音量通道，不再等按下命令；1.0.62 窗口 2 秒→1 秒（用户说 2 秒容易误触）、方向调换（双滚上=返回，双滚下=确认，用户要求更符合逻辑），双滚方案实车验证成功；诊断行在 1.0.62 里删掉（双滚已验证成功，诊断用不到了，用户要求删）；1.0.63 加摇一摇切音量模式（用户 2026-12-03 16:43 要求）：导航模式下 0.5 秒内反方向滚一下 = 摇一摇，切到音量模式（滚轮调音量、不导航），3 秒不动自动回导航；1.0.87 切模式时仪表弹窗提醒 + 手机震一下，弹窗 5 秒自动消失（onModeChange 回调；音量模式下滚轮改音量只刷新音量条、不震）。
///
/// 映射（用户 2026-12-03 定，1.0.55 修、1.0.56 撤双击后）：
///   滚轮往上滚 = 上，滚轮往下滚 = 下，
///   按下滚轮（播放暂停）= 确认，长按滚轮 = 返回。
///   左右（上一曲/下一曲）用户 2026-12-03 说算了、不要了。
///
/// 注意（用户 2026-12-03 14:58 纠正）：车把是**一个滚轮**，不是几个独立按键。
/// 滚轮往上滚是加音量、往下滚是减音量，按下是播放暂停——没法双击。
/// 1.0.55 的“双击音量加=确认、双击音量减=返回”是错的（滚轮连滚两下就是
/// 往上/下两格，会被误认成确认/返回），1.0.56 撤掉，确认/返回只能走滚轮按下
///（播放暂停键），也就是 MPRemoteCommandCenter 那条路，必须把正在播放位
/// 真正占住才行。
///
/// 原理：方向统一发给 CarPlay 的旋钮 HID（`receiver.press`），iOS 自己移焦点，
/// 不用猜 CarPlay 界面布局、不用自己画焦点、不用合成点击——旋钮就是
/// 宝马 iDrive 那套，CarPlay 原生支持。
///   上 = .knobPrevious（上一项），下 = .knobNext（下一项），
///   确认 = .select，返回 = .back。
///
/// 输入来源：
///   滚轮上下走 AVAudioSession.outputVolume 的 KVO（可靠，任何 App 播放都触发），
///   认出方向后把音量弹回目标值（这样导航不改音量）；目标值取开启时的音量，
///   若在 0 或 1 的尽头则先挪到 0.5，保证上下都有余量。
///   滚轮按下/长按走 MPRemoteCommandCenter（togglePlayPause）：按下=确认，
///   0.35 秒内再按一下（长按重复发命令也算）=返回。
///   这条路要通，必须让系统认定 CarWithin 正在播放（不可混音 .playback 会话
///   + 真在播的无声音频 + nowPlayingInfo）。1.0.50–1.0.54 四轮都没通，
///   1.0.56 改用 AVAudioPlayer+静音 WAV（照春风，AVAudioEngine 在 CarPlay
///   会话下可能悄悄启动失败）并加定时保活（无声停了就重播、重抢正在播放位）。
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
    /// 模式切换回调（1.0.87）：摇一摇切到音量模式、3 秒自动回导航、音量模式下
    /// 滚轮改音量时都调。参数：是否音量模式、当前音量（0…1）、这次要不要震一下
    /// （只在真正切模式时震，滚轮改音量只刷新音量条、不震）。
    var onModeChange: (Bool, Float, Bool) -> Void = { _, _, _ in }
    /// 当前是否在音量模式（1.0.87，供按键说明弹窗显示实时状态）。只读。
    var isVolumeModeNow: Bool { isVolumeMode }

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
    /// 双滚判定（1.0.61）：上一次滚动的时间与方向（1=往上滚，-1=往下滚）。
    /// 同方向两下、间隔 ≤1 秒 = 双滚；间隔 >1 秒或换方向 = 正常上下。
    private var lastScrollAt: Date?
    private var lastScrollDirection = 0
    /// 音量模式（1.0.63）：摇一摇切进来后，滚轮改调音量、不导航；3 秒不动自动回导航。
    /// 默认导航模式（false）。只在接管中才有意义。
    private var isVolumeMode = false
    /// 音量模式自动退出的倒计时（3 秒）。每滚一下重排一次；到点回导航模式。
    private var volumeModeExitWorkItem: DispatchWorkItem?
    /// 上一次判定时是否在接管：刚变成“该接管”那一刻记下目标音量。
    private var wasHandling = false
    /// 闭包版 addTarget(handler:) 返回的 token，stop 时用它注销。
    private var previousTrackToken: Any?
    private var nextTrackToken: Any?
    private var togglePlayPauseToken: Any?
    private var playToken: Any?
    private var pauseToken: Any?
    /// 1.0.60：其余可能发来的命令的 token（快进/快退/跳过/停止）。
    private var seekForwardToken: Any?
    private var seekBackwardToken: Any?
    private var skipForwardToken: Any?
    private var skipBackwardToken: Any?
    private var stopToken: Any?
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
            // 接管结束：音量模式别留着，下次接管从导航模式重新开始。
            exitVolumeMode()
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

    private var silentPlayer: AVAudioPlayer?

    /// 1 秒静音 WAV（8kHz 单声道 16-bit PCM，全零），照春风 SilentWAV 的做法。
    private static func makeSilentWAV(sampleRate: Int = 8000, seconds: Double = 1) -> Data {
        let frames = Int(Double(sampleRate) * seconds)
        let dataSize = frames * 2 // 16-bit 单声道
        var w = Data(capacity: 44 + dataSize)
        func u32(_ v: UInt32) { w.append(contentsOf: withUnsafeBytes(of: v.littleEndian) { Array($0) }) }
        func u16(_ v: UInt16) { w.append(contentsOf: withUnsafeBytes(of: v.littleEndian) { Array($0) }) }
        w.append(contentsOf: "RIFF".utf8); u32(UInt32(36 + dataSize))
        w.append(contentsOf: "WAVE".utf8)
        w.append(contentsOf: "fmt ".utf8); u32(16)
        u16(1) // PCM
        u16(1) // 单声道
        u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * 2)) // byte rate
        u16(2) // block align
        u16(16) // bits
        w.append(contentsOf: "data".utf8); u32(UInt32(dataSize))
        w.append(Data(count: dataSize)) // 全零 = 静音
        return w
    }

    /// 播 1 秒静音循环（无声，只为占住“正在播放”）。音量 0.01（照春风的
    /// 做法：静音 PCM 循环、音量 0.01，几乎听不见，但让系统认定在播）。
    /// 1.0.56：改用 AVAudioPlayer + 静音 WAV。之前用的 AVAudioEngine 在
    /// CarPlay 会话下可能悄悄启动失败（错误被吞掉、无声没播起来），占位
    /// 就失效了——1.0.53/1.0.54 按下没效果很可能就是这个原因。
    /// AVAudioPlayer 更简单可靠。
    private func startSilentAudio() {
        if let player = silentPlayer, player.isPlaying { return }
        do {
            let player = try AVAudioPlayer(data: Self.makeSilentWAV())
            player.volume = 0.01
            player.numberOfLoops = -1 // 无限循环
            player.prepareToPlay()
            player.play()
            silentPlayer = player
        } catch {
            silentPlayer = nil
        }
    }

    private func stopSilentAudio() {
        silentPlayer?.stop()
        silentPlayer = nil
    }

    /// 定时保活（1.0.56）：无声音频若停了（被 CarPlay 音频打断、会话被停用），
    /// 正在播放位就丢了、滚轮按下收不到。2 秒定时器里查一次，停了就重播并重
    /// 置 nowPlayingInfo，把位抢回来。
    private func keepAliveNowPlaying() {
        guard didClaimNowPlaying, isEnabled, shouldHandle() else { return }
        guard silentPlayer == nil || silentPlayer?.isPlaying != true else { return }
        startSilentAudio()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "CarWithin",
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            MPMediaItemPropertyPlaybackDuration: 3600.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
        ]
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
        // 1.0.57：再把 play / pause 也注册上。之前只注册了 togglePlayPause，
        // 但滚轮按下在没放音乐时发的可能是单独的 Play 命令（不是 Toggle），
        // 那样 toggle 的 handler 永远收不到。Play 和 Pause 都走同一个按下
        // 处理（确认/长按返回），跟 toggle 完全一样。
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        previousTrackToken = center.previousTrackCommand.addTarget { [weak self] _ in
            self?.handlePreviousTrack() ?? .commandFailed
        }
        nextTrackToken = center.nextTrackCommand.addTarget { [weak self] _ in
            self?.handleNextTrack() ?? .commandFailed
        }
        togglePlayPauseToken = center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.handleTogglePlayPause() ?? .commandFailed
        }
        playToken = center.playCommand.addTarget { [weak self] _ in
            self?.handleTogglePlayPause() ?? .commandFailed
        }
        pauseToken = center.pauseCommand.addTarget { [weak self] _ in
            self?.handleTogglePlayPause() ?? .commandFailed
        }
        // 1.0.60：把其余可能发来的命令也注册上（快进/快退/跳过/停止）。1.0.59
        // 实车诊断证明占位没问题（15:46:49 占住、无声在播），但按下还是从未收到——
        // 命令可能根本不是 toggle/play/pause，而是另一种。都走同一个按下处理
        // （确认/长按返回），种类记下来，诊断里能看到车把到底发的是哪一种。
        center.seekForwardCommand.isEnabled = true
        center.seekBackwardCommand.isEnabled = true
        center.skipForwardCommand.isEnabled = true
        center.skipBackwardCommand.isEnabled = true
        center.stopCommand.isEnabled = true
        seekForwardToken = center.seekForwardCommand.addTarget { [weak self] _ in
            self?.handleTogglePlayPause() ?? .commandFailed
        }
        seekBackwardToken = center.seekBackwardCommand.addTarget { [weak self] _ in
            self?.handleTogglePlayPause() ?? .commandFailed
        }
        skipForwardToken = center.skipForwardCommand.addTarget { [weak self] _ in
            self?.handleTogglePlayPause() ?? .commandFailed
        }
        skipBackwardToken = center.skipBackwardCommand.addTarget { [weak self] _ in
            self?.handleTogglePlayPause() ?? .commandFailed
        }
        stopToken = center.stopCommand.addTarget { [weak self] _ in
            self?.handleTogglePlayPause() ?? .commandFailed
        }
        // 1.0.52：每 2 秒主动查一次接管状态。只靠按键触发 claim 不够——
        // 用户先按切歌键时命令还没发过来，isHandlingNow 不会被调到，占位
        // 永远等不到；定时查让 CarPlay 一跑起来就占位，不用先按音量键。
        // 1.0.56：顺带做保活——无声音频若停了就重播、重抢正在播放位。
        stateTimer?.invalidate()
        stateTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            _ = self?.isHandlingNow()
            self?.keepAliveNowPlaying()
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
        if let token = playToken { center.playCommand.removeTarget(token) }
        if let token = pauseToken { center.pauseCommand.removeTarget(token) }
        if let token = seekForwardToken { center.seekForwardCommand.removeTarget(token) }
        if let token = seekBackwardToken { center.seekBackwardCommand.removeTarget(token) }
        if let token = skipForwardToken { center.skipForwardCommand.removeTarget(token) }
        if let token = skipBackwardToken { center.skipBackwardCommand.removeTarget(token) }
        if let token = stopToken { center.stopCommand.removeTarget(token) }
        previousTrackToken = nil
        nextTrackToken = nil
        togglePlayPauseToken = nil
        playToken = nil
        pauseToken = nil
        seekForwardToken = nil
        seekBackwardToken = nil
        skipForwardToken = nil
        skipBackwardToken = nil
        stopToken = nil
        playPauseWorkItem?.cancel()
        playPauseWorkItem = nil
        // 音量模式别留着（1.0.63）：停掉后下次从导航模式重新开始。
        exitVolumeMode()
    }

    /// 接管开始时调：记下当前音量当目标值（在尽头则挪到 0.5，保证上下都有余量）。
    func noteHandlingBegan() {
        // 新会话从导航模式开始（1.0.63）：上次的音量模式不带过来。
        exitVolumeMode()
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

    /// 进音量模式（1.0.63）：清掉导航判定状态，重排 3 秒自动退出。
    private func enterVolumeMode() {
        isVolumeMode = true
        lastScrollAt = nil
        lastScrollDirection = 0
        scheduleVolumeModeExit()
        // 1.0.87：切模式了，通知调用方弹仪表提醒 + 震一下。
        onModeChange(true, AVAudioSession.sharedInstance().outputVolume, true)
    }

    /// 出音量模式（回到导航）：取消倒计时，清掉导航判定状态。
    /// 幂等：已经是导航模式时调也没事。
    /// 1.0.87：只有 3 秒自动回导航那次才通知（notify=true，切模式了）；
    /// 接管开始/结束、stop 时的退出只是复位，不通知。
    private func exitVolumeMode(notify: Bool = false) {
        let wasVolumeMode = isVolumeMode
        isVolumeMode = false
        volumeModeExitWorkItem?.cancel()
        volumeModeExitWorkItem = nil
        lastScrollAt = nil
        lastScrollDirection = 0
        if notify, wasVolumeMode {
            onModeChange(false, AVAudioSession.sharedInstance().outputVolume, true)
        }
    }

    /// 重排音量模式 3 秒自动退出（每滚一下调一次，3 秒不动才回导航）。
    private func scheduleVolumeModeExit() {
        volumeModeExitWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.exitVolumeMode(notify: true)
        }
        volumeModeExitWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: workItem)
    }

    private func handleVolumeChange(_ newVolume: Float) {
        if snappingVolume {
            snappingVolume = false
            lastVolume = newVolume
            return
        }
        let oldVolume = lastVolume
        lastVolume = newVolume
        guard isHandlingNow() else {
            // 不接管时（没在 CarPlay 界面、没启动、开关关了）：音量模式别留着，
            // 下次接管从导航模式重新开始。
            if isVolumeMode { exitVolumeMode() }
            return
        }
        guard abs(newVolume - oldVolume) > 0.001 else { return }
        // 1.0.63：音量模式——摇一摇切进来后，滚轮只调音量、不导航。
        // 每滚一下把 3 秒自动退出重排一次；3 秒不动自动回导航模式。
        if isVolumeMode {
            scheduleVolumeModeExit()
            // 1.0.87：音量变了，刷新仪表提醒上的音量条（不震，只在切模式时震）。
            onModeChange(true, newVolume, false)
            // 音量是真的在变，别弹回（导航模式才弹回）；也不发导航、不记双滚状态。
            return
        }
        let dir = newVolume > oldVolume ? 1 : -1
        let now = Date()
        // 1.0.63：摇一摇——导航模式下，0.5 秒内反方向滚一下 = 摇一摇，切到音量模式。
        // 上一下已经发了导航（立即发、不等），这里补一个反方向把它抵消，焦点回到原位，
        // 再切音量模式。0.5 秒窗口比双滚的 1 秒更紧，正常导航滚过头再滚回来一般没这么快，
        // 不容易误触发。双滚后 lastScrollAt 已清，不会把确认/返回当成摇一摇。
        if let lastAt = lastScrollAt, dir != lastScrollDirection, now.timeIntervalSince(lastAt) <= 0.5 {
            // 抵消上一下的导航：上一下往上（knobPrevious）就补一下往下，反之亦然。
            if lastScrollDirection == 1 {
                onControl(.knobNext)
            } else {
                onControl(.knobPrevious)
            }
            enterVolumeMode()
            return
        }
        // 1.0.56：双击撤掉（滚轮没法双击，1.0.55 错了）。恢复单击立即发上/下，
        // 不等双击窗口，延迟也没了。
        // 上下方向按用户要求调换回来：滚轮往上滚 = knobPrevious（上），
        // 滚轮往下滚 = knobNext（下）。
        // 1.0.61：双滚 = 确认/返回（用户 2026-12-03 16:03 定的规则）。
        // 按下那条路已证死（1.0.60 全部命令注册了还是从未收到，备忘录测试
        // 也证明按下不是 HID 键盘按键），改走能用的音量通道，不再等按下命令。
        // 1.0.62：窗口 2 秒→1 秒（用户说 2 秒容易误触），方向调换（用户要求，
        // 更符合逻辑）：双滚上 = 返回，双滚下 = 确认。
        // 规则：同方向两下、间隔 ≤1 秒 = 双滚；间隔 >1 秒或换方向 = 正常上下。
        // 双滚下 = 确认：第一下已把焦点移下去一格，所以先补一下往上、回到
        // 原来那项，再确认（不然会确认到下面那项）；双滚上 = 返回（返回不
        // 依赖焦点，不用补）。第一滚照常立即发上下，不等、不卡顿；双滚只在
        // 第二滚到达时判定。代价：想连上/下移多格，每两滚之间须隔 1 秒以上，
        // 否则第二滚会被当成确认/返回。
        // 1.0.63：摇一摇（0.5 秒内反方向）会先被上面拦走切音量模式，到这里的
        // 换方向一定是超过 0.5 秒的慢换向，按正常上下处理。
        if let lastAt = lastScrollAt, dir == lastScrollDirection, now.timeIntervalSince(lastAt) <= 1.0 {
            // 双滚。
            lastScrollAt = nil
            lastScrollDirection = 0
            if dir == 1 {
                // 1.0.62：双滚上 = 返回。返回不依赖焦点，不用补，直接发返回。
                onControl(.back)
            } else {
                // 1.0.62：双滚下 = 确认。补一下往上回到原来那项，再确认。
                onControl(.knobPrevious) // 补一下往上，回到原来那项
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    self?.onControl(.select)
                }
            }
        } else {
            // 正常上下。
            lastScrollAt = now
            lastScrollDirection = dir
            if dir == 1 {
                onControl(.knobPrevious) // 滚轮往上滚 = 上
            } else {
                onControl(.knobNext) // 滚轮往下滚 = 下
            }
        }
        // 1.0.51 修：别每按一次都弹回音量（那是 1.0.50 延迟的主因：每按一次就
        // 走一遍 MPVolumeView 滑杆、触发一次多余 KVO）。
        // 改成只在快到尽头（>0.9 或 <0.1）时才弹回 0.5，平时让音量随按键漂，
        // 方向只看增减。这样大多数按键都不用等弹回，快得多。
        if newVolume > 0.9 || newVolume < 0.1 {
            setSystemVolume(0.5)
            lastVolume = 0.5
        }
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
