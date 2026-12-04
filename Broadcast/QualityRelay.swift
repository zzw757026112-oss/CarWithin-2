import Foundation
import os.log

/// 镜像画质档位：主 App 里改，录屏扩展里收。
///
/// 三档（1.0.70，Pro+ 预设有现成参数）：
///   0 清晰（20 FPS / 2 Mbps）：画面最清晰，Pro+ 五寸默认档。
///   1 均衡（30 FPS / 1.5 Mbps）：帧率高一点、码率低一点，折中。
///   2 流畅（25 FPS / 800 kbps）：Pro+ 官方 HUD 档，码率最低、最流畅，
///     画质稍糊，Wi-Fi 差时用。
/// 默认清晰（0），与改档位前的镜像参数一致。
///
/// 通道是 Darwin 通知（CFNotificationCenterGetDarwinNotifyCenter），
/// 和显示模式接力同一个办法：不需要 App Groups、不需要任何 entitlement，
/// 自签名免费证书也能用。Darwin 通知不带 userInfo，档位值编码在
/// 通知名字里，只占 3 个名字：
///   com.hanlinzhou.carwithin.mirror.quality.0（清晰，默认）
///   com.hanlinzhou.carwithin.mirror.quality.1（均衡）
///   com.hanlinzhou.carwithin.mirror.quality.2（流畅）
///
/// App 改了档位立刻发一次，另外每 2 秒重发一次当前值——扩展可能
/// 在档位改完之后才启动，靠周期重发在 2 秒内学会。帧路径只读一个
/// 缓存的 Int（NSLock 保护），不分配、不阻塞。
///
/// 注意：编码器在开播时按当前档位配好 fps/bitrate，播中改档位下次开播才生效
/// （编码器不中途重建）。UI 上会写明。
enum QualityRelay {
    static let prefix = "com.hanlinzhou.carwithin.mirror.quality"

    /// 档位：0 清晰，1 均衡，2 流畅。
    static let qualityClear = 0
    static let qualityBalanced = 1
    static let qualitySmooth = 2

    /// 各档位的编码参数。
    static func fps(for quality: Int) -> Int32 {
        switch quality {
        case qualitySmooth: return 25
        case qualityBalanced: return 30
        default: return 20
        }
    }

    static func bitrate(for quality: Int) -> UInt32 {
        switch quality {
        case qualitySmooth: return 800_000
        case qualityBalanced: return 1_500_000
        default: return 2_000_000
        }
    }

    static func label(for quality: Int) -> String {
        switch quality {
        case qualitySmooth: return "流畅"
        case qualityBalanced: return "均衡"
        default: return "清晰"
        }
    }

    private static let log = Logger(subsystem: "com.hanlinzhou.carwithin", category: "broadcast")
    private static let lock = NSLock()
    private static var _current = qualityClear

    /// 扩展读这个：最近一次收到的档位值；没收到过就是默认 0（清晰）。
    static var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return _current
    }

    private static func name(for quality: Int) -> CFString {
        "\(prefix).\(quality)" as CFString
    }

    private static func quality(fromName name: CFString) -> Int? {
        let s = name as String
        guard s.hasPrefix(prefix + "."),
              let q = Int(s.dropFirst(prefix.count + 1)),
              (qualityClear...qualitySmooth).contains(q) else { return nil }
        return q
    }

    // MARK: - 扩展：收

    private static var observing = false

    /// 扩展启动时调一次（SampleHandler.init）：订阅 3 个档位通知。
    /// 回调可能在任意线程来，只存一个 Int 值，不做别的。
    static func startObserving() {
        lock.lock()
        guard !observing else { lock.unlock(); return }
        observing = true
        lock.unlock()

        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for quality in [qualityClear, qualityBalanced, qualitySmooth] {
            CFNotificationCenterAddObserver(center, nil, { _, _, name, _, _ in
                guard let name, let q = QualityRelay.quality(fromName: name.rawValue) else { return }
                QualityRelay.setCurrent(q)
            }, name(for: quality), nil, .deliverImmediately)
        }
    }

    private static func setCurrent(_ quality: Int) {
        lock.lock()
        let changed = quality != _current
        _current = quality
        lock.unlock()
        if changed {
            log.info("画质档位接力：App 说现在是 \(QualityRelay.label(for: quality))")
        }
    }

    // MARK: - 主 App：发

    private static var postingStarted = false
    private static var postTimer: DispatchSourceTimer?
    private static var _posted = qualityClear

    /// 主 App 启动时调一次。先读用户存好的档位值发一次，另外每 2 秒重发一次当前值。
    static func startPosting() {
        guard !postingStarted else { return }
        postingStarted = true
        lock.lock()
        _posted = QualityRelay.clampedQuality(UserDefaults.standard.integer(forKey: "carwithin.mirror.quality"))
        lock.unlock()
        post()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + 2, repeating: .seconds(2))
        timer.setEventHandler { QualityRelay.post() }
        timer.resume()
        postTimer = timer
    }

    /// 主 App：用户在镜像卡片里改了画质档位。存下并立刻发一次，
    /// 之后每 2 秒随周期重发，扩展晚启动也能在 2 秒内学会，下次开播生效。
    static func setQuality(_ quality: Int) {
        lock.lock()
        _posted = QualityRelay.clampedQuality(quality)
        lock.unlock()
        post()
        log.info("画质档位已发：\(quality)")
    }

    private static func clampedQuality(_ quality: Int) -> Int {
        min(max(quality, qualityClear), qualitySmooth)
    }

    private static func post() {
        lock.lock()
        let quality = _posted
        lock.unlock()
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(rawValue: name(for: quality)), nil, nil, true)
    }
}
