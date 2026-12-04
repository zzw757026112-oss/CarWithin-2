import CoreMedia
import Foundation
import ReplayKit
import os.log

/// 录屏广播扩展：系统录屏（控制中心 → 屏幕录制 → 选 CarWithin）启动后，
/// iOS 把整块屏幕的帧送到这里，扩展缩放、编码、发给仪表。
/// CarWithin 版：只接方向与显示模式两个接力，不叠 HUD、不读 BMS/车速。
///
/// 只处理视频帧（.video），音频直接丢弃（仪表协议不传音频）。
/// 扩展与主 App 之间没有 App Groups：仪表由扩展自己用 RTCP ping 发现，
/// 所以开始镜像前，仪表必须已进投屏接收态。
final class SampleHandler: RPBroadcastSampleHandler {
    private let log = Logger(subsystem: "com.hanlinzhou.carwithin", category: "broadcast")
    private let caster = ScreenCaster()
    /// 开播心跳：每 2 秒发一次 Darwin 通知，主 App 靠它续“正在镜像投屏”；
    /// 扩展异常退出、心跳断了，主 App 超过 6 秒没收到就自己回“准备就绪”，
    /// 不再依赖停播通知一定送达（1.0.29）。
    /// 1.0.44：心跳不再用 Timer 发——broadcastStarted 可能不在主线程，
    /// Timer.scheduledTimer 会挂到一个不跑的 runloop 上，永远不发，
    /// 主 App 看门狗 6 秒没心跳就误判停播，前台盯着 ■ 也会变回 ▶。
    /// 改由 processSampleBuffer 的视频帧驱动（帧只在开播时才流）。
    private var lastHeartbeatAt: Date?

    override init() {
        super.init()
        // 方向接力：App 发 Darwin 通知告诉扩展现在手机是横是竖
        //（扩展自己在 iOS 16 下测不到），越早订阅越好。
        OrientationRelay.startObserving()
        // 完整显示接力：App 发 Darwin 通知告诉扩展用户开了完整显示
        //（扩展自己读不到 App 的设置），越早订阅越好。1.3.7 新增。
        DisplayFitRelay.startObserving()
        // 画质档位接力：App 发 Darwin 通知告诉扩展用户选了哪档画质
        //（扩展自己读不到 App 的设置），越早订阅越好。1.0.70 新增。
        QualityRelay.startObserving()
    }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        // CarWithin 没有授权码，开播就直接推流。
        log.info("mirror broadcast started")
        // 告诉主 App：我们自己的扩展真的开播了。主 App 靠它判断“正在镜像投屏”，
        // 不再看 isCaptured——手机自带录屏根本不经过扩展，不会再误显示。
        // 1.0.21 的 isCaptured + 时间戳做法有洞：选择器弹出后用户取消，
        // 时间戳还留着，120 秒内一录屏就误判。
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(rawValue: "com.hanlinzhou.carwithin.broadcast.started" as CFString), nil, nil, true)
        lastHeartbeatAt = Date()
        caster.start()
    }

    override func broadcastPaused() {
        caster.setPaused(true)
    }

    override func broadcastResumed() {
        caster.setPaused(false)
    }

    override func broadcastFinished() {
        log.info("mirror broadcast finished")
        lastHeartbeatAt = nil
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(rawValue: "com.hanlinzhou.carwithin.broadcast.finished" as CFString), nil, nil, true)
        caster.stop()
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        switch sampleBufferType {
        case .video:
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            // 心跳（1.0.44）：视频帧驱动，每 2 秒发一次。帧只在开播时才流，
            // 所以这是最可靠的“扩展还活着在播”证明，不依赖 Timer 的 runloop。
            let now = Date()
            if lastHeartbeatAt == nil || now.timeIntervalSince(lastHeartbeatAt!) >= 2.0 {
                lastHeartbeatAt = now
                CFNotificationCenterPostNotification(
                    CFNotificationCenterGetDarwinNotifyCenter(),
                    CFNotificationName(rawValue: "com.hanlinzhou.carwithin.broadcast.heartbeat" as CFString), nil, nil, true)
            }
            caster.submitFrame(pixelBuffer)
        case .audioApp, .audioMic:
            break // 仪表只收画面，音频丢弃
        @unknown default:
            break
        }
    }
}
