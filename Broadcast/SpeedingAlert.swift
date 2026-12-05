import AudioToolbox
import CoreVideo
import Foundation
import UIKit
import os.log

/// 超速弹窗（1.0.33，镜像扩展侧）：与主 App 的 SpeedingDialog 同款渲染
/// （全帧 848×480、红主题、中心 (424,350)、卡片 440×120、5 秒自动消失）。
/// 扩展看不到主 App 的文件，所以渲染器在这里重复一份；两边保持同步。
/// 文案用纯字符串（扩展 target 没有 CWL，跟 PhoneBatteryDialog 一致）。
enum SpeedingDialog {
    static let frameSize = CGSize(width: 848, height: 480)

    static func render(speedKph: Int, limitKph: Int) -> CGImage? {
        let size = frameSize
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            // C 横向卡片（1.0.37，与主 App 同款）：440x120，中心 (424,350)。不画全屏遮罩。
            let card = CGRect(x: 204, y: 290, width: 440, height: 120)
            UIColor.black.withAlphaComponent(0.92).setFill()
            UIBezierPath(roundedRect: card, cornerRadius: 20).fill()
            UIColor.systemRed.setFill()
            UIBezierPath(roundedRect: CGRect(x: card.minX, y: card.minY, width: 10, height: card.height), cornerRadius: 5).fill()
            let badge = CGRect(x: 234, y: 318, width: 64, height: 64)
            UIColor.systemRed.setFill()
            UIBezierPath(ovalIn: badge).fill()
            let bangFont = UIFont.systemFont(ofSize: 44, weight: .bold)
            ("!" as NSString).draw(in: CGRect(x: badge.minX, y: badge.minY + 4, width: badge.width, height: badge.height),
                withAttributes: [.font: bangFont, .foregroundColor: UIColor.white,
                                 .paragraphStyle: centeredParagraph()])
            let titleFont = UIFont.systemFont(ofSize: 34, weight: .bold)
            ("超速" as NSString).draw(in: CGRect(x: 316, y: 312, width: 100, height: 44),
                withAttributes: [.font: titleFont, .foregroundColor: UIColor.white,
                                 .paragraphStyle: leftParagraph()])
            let speedText = "\(speedKph) km/h"
            let speedFont = UIFont.monospacedDigitSystemFont(ofSize: 40, weight: .bold)
            (speedText as NSString).draw(in: CGRect(x: 412, y: 310, width: 220, height: 48),
                withAttributes: [.font: speedFont, .foregroundColor: UIColor.systemRed,
                                 .paragraphStyle: leftParagraph()])
            let hint = "限速 \(limitKph) km/h，请减速"
            let hintFont = UIFont.systemFont(ofSize: 24, weight: .regular)
            (hint as NSString).draw(in: CGRect(x: 316, y: 366, width: 320, height: 32),
                withAttributes: [.font: hintFont, .foregroundColor: UIColor.lightGray,
                                 .paragraphStyle: leftParagraph()])
        }.cgImage
    }

    private static func centeredParagraph() -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        return paragraph
    }

    private static func leftParagraph() -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = .byTruncatingTail
        return paragraph
    }
}

/// Darwin 通知接力（主 App → 录屏扩展，1.0.33）：扩展读不到主 App 的
/// UserDefaults，车速也只在主 App 的 BLE 会话里，所以超速与电量开关状态
/// 都靠主 App 的 Darwin 通知接力过来。通知不带 userInfo，数据编码在名字里。
///
/// 超速触发的名字是动态的（...speeding.show.<车速>.<限速>），没法按固定名
/// 订阅，所以这里用 name=NULL（监听全部 Darwin 通知），回调里只做字符串
/// 前缀判断再返回，不做重活。回调可能在任意线程来，只存状态，不渲染。
enum AlertRelay {
    private static let log = Logger(subsystem: "com.hanlinzhou.carwithin", category: "broadcast")
    private static let lock = NSLock()

    static let speedingPrefix = "com.hanlinzhou.carwithin.speeding"
    static let batterySwitchPrefix = "com.hanlinzhou.carwithin.alerts.battery"
    static let rainPrefix = "com.hanlinzhou.carwithin.rain"
    static let modePrefix = "com.hanlinzhou.carwithin.mode"

    /// 待处理的超速触发事件（车速，限速）。SpeedingWatcher 每帧取一次，取走即清。
    private static var pendingShow: (kph: Int, limit: Int)?
    /// 待处理的超速清除事件（车速回落，重新武装）。取走即清。
    private static var pendingClear = false
    /// 待处理的下雨触发事件（天气文案，如“小雨”）。RainWatcher 每帧取一次，取走即清。
    private static var pendingRainShow: String?
    /// 待处理的下雨清除事件（预报无雨）。取走即清。
    private static var pendingRainClear = false
    /// 待处理的模式切换提醒（是否音量模式，音量 0–100）。ModeToastWatcher 每帧取一次，取走即清。
    private static var pendingModeShow: (isVolume: Bool, volume: Int)?
    /// 手机低电量提醒开关的最新状态（默认开）。主 App 在开关变化与镜像开播时补发。
    private static var _batteryEnabled = true

    static var batteryEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _batteryEnabled
    }

    private static var observing = false

    /// 扩展启动时调一次（ScreenScaler.init）：订阅提醒类 Darwin 通知。
    /// 用 name=NULL 监听全部，只按前缀过滤（超速 show 的名字带动态车速，无法定名订阅）。
    static func startObserving() {
        lock.lock()
        guard !observing else { lock.unlock(); return }
        observing = true
        lock.unlock()

        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(center, nil, { _, _, name, _, _ in
            guard let name else { return }
            AlertRelay.handle(name: name.rawValue as String)
        }, nil, nil, .deliverImmediately)
    }

    private static func handle(name: String) {
        // 超速触发：...speeding.show.<车速>.<限速>
        if name.hasPrefix(speedingPrefix + ".show.") {
            let rest = name.dropFirst((speedingPrefix + ".show.").count)
            let parts = rest.split(separator: ".")
            guard parts.count == 2, let kph = Int(parts[0]), let limit = Int(parts[1]) else { return }
            lock.lock()
            pendingShow = (kph: kph, limit: limit)
            lock.unlock()
            log.info("超速接力：主 App 说车速 \(kph) km/h（限速 \(limit)）")
            return
        }
        // 超速清除：...speeding.clear
        if name == speedingPrefix + ".clear" {
            lock.lock()
            pendingClear = true
            lock.unlock()
            log.info("超速接力：车速回落，重新武装")
            return
        }
        // 电量提醒开关：...alerts.battery.1 开 / .0 关
        if name == batterySwitchPrefix + ".1" || name == batterySwitchPrefix + ".0" {
            let enabled = name.hasSuffix(".1")
            lock.lock()
            _batteryEnabled = enabled
            lock.unlock()
            log.info("电量提醒开关接力：\(enabled ? "开" : "关")")
            return
        }
        // 下雨触发：...rain.show.<天气文案>（如 小雨）
        if name.hasPrefix(rainPrefix + ".show.") {
            let weather = String(name.dropFirst((rainPrefix + ".show.").count))
            guard !weather.isEmpty else { return }
            lock.lock()
            pendingRainShow = weather
            lock.unlock()
            log.info("下雨接力：主 App 说今日有雨（\(weather)）")
            return
        }
        // 下雨清除：...rain.clear
        if name == rainPrefix + ".clear" {
            lock.lock()
            pendingRainClear = true
            lock.unlock()
            log.info("下雨接力：预报无雨，隐藏横幅")
            return
        }
        // 模式切换提醒：...mode.volume.<音量 0–100> / ...mode.nav
        if name.hasPrefix(modePrefix + ".volume.") {
            let rest = name.dropFirst((modePrefix + ".volume.").count)
            if let v = Int(rest) {
                lock.lock()
                pendingModeShow = (isVolume: true, volume: v)
                lock.unlock()
                log.info("模式提醒接力：切到音量模式（音量 \(v)%）")
            }
            return
        }
        if name == modePrefix + ".nav" {
            lock.lock()
            pendingModeShow = (isVolume: false, volume: 0)
            lock.unlock()
            log.info("模式提醒接力：切回导航模式")
            return
        }
        // 其他 Darwin 通知：与提醒无关，直接忽略。
    }

    /// 取走待处理的超速触发事件（没有则返回 nil）。只在帧路径上调用。
    static func takeSpeedingShow() -> (kph: Int, limit: Int)? {
        lock.lock(); defer { lock.unlock() }
        let show = pendingShow
        pendingShow = nil
        return show
    }

    /// 取走待处理的超速清除事件。只在帧路径上调用。
    static func takeSpeedingClear() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let clear = pendingClear
        pendingClear = false
        return clear
    }

    /// 取走待处理的下雨触发事件（天气文案，没有则返回 nil）。只在帧路径上调用。
    static func takeRainShow() -> String? {
        lock.lock(); defer { lock.unlock() }
        let show = pendingRainShow
        pendingRainShow = nil
        return show
    }

    /// 取走待处理的下雨清除事件。只在帧路径上调用。
    static func takeRainClear() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let clear = pendingRainClear
        pendingRainClear = false
        return clear
    }

    /// 取走待处理的模式切换提醒（没有则返回 nil）。只在帧路径上调用。
    static func takeModeShow() -> (isVolume: Bool, volume: Int)? {
        lock.lock(); defer { lock.unlock() }
        let show = pendingModeShow
        pendingModeShow = nil
        return show
    }
}

/// 镜像侧超速状态机（1.0.33，1.0.38 改）：不自动消失，与主 App 同款。
/// 主 App 发 show 通知时弹一次（红弹窗 + 震一下），超速期间一直亮着不消失；
/// 主 App 发 clear 通知（车速回落）才隐藏并重新武装。低电量弹窗仍 5 秒自动消失。
/// 只在镜像投屏进行中才被调用（ScreenScaler 的帧路径）。
final class SpeedingWatcher {
    /// 超速期间周期震动的间隔（秒），与主 App 同款。
    static let vibrateIntervalSeconds: TimeInterval = 5

    private var armed = true
    /// 弹窗开始显示的时刻（入场动效用）；nil 表示没在显示。
    private var shownSince: Date?
    /// 上次震动的时刻（周期震动用）。
    private var lastVibrateAt: Date?
    private var cachedImage: CGImage?

    /// 本帧要叠加的超速弹窗，或 nil。只在帧路径上调用（与 PhoneBatteryWatcher.dialogIfNeeded 同款）。
    func dialogIfNeeded(now: Date = Date()) -> CGImage? {
        // 新触发：只在已武装且当前没在显示时弹。
        if let show = AlertRelay.takeSpeedingShow() {
            if armed, shownSince == nil {
                armed = false
                shownSince = now
                lastVibrateAt = now
                cachedImage = SpeedingDialog.render(speedKph: show.kph, limitKph: show.limit)
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            }
        }
        // 车速回落：重新武装；正在显示的弹窗也随即隐藏（主 App 侧同款行为）。
        if AlertRelay.takeSpeedingClear() {
            armed = true
            shownSince = nil
            lastVibrateAt = nil
            cachedImage = nil
        }
        // 超速期间每 5 秒震一次（与主 App 同款），提醒仍在超速。
        if shownSince != nil {
            if let last = lastVibrateAt {
                if now.timeIntervalSince(last) >= Self.vibrateIntervalSeconds {
                    lastVibrateAt = now
                    AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
                }
            } else {
                lastVibrateAt = now
            }
        }
        return cachedImage
    }

    /// 弹窗已显示了多少秒（入场动效用），没在显示返回 nil。
    func shownElapsed(now: Date = Date()) -> TimeInterval? {
        guard let since = shownSince else { return nil }
        return now.timeIntervalSince(since)
    }
}

/// 车把模式切换提醒（1.0.87，镜像扩展侧）：与主 App 的 ModeToastDialog 同款渲染
/// （全帧 848×480、居中卡片 520×128、中心 (424,350)），只是文案用纯字符串
/// （扩展 target 没有 CWL）。扩展看不到主 App 的文件，所以渲染器在这里重复一份。
enum ModeToastDialog {
    static let frameSize = CGSize(width: 848, height: 480)

    static func render(isVolume: Bool, volume: Float) -> CGImage? {
        let size = frameSize
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let theme: UIColor = isVolume ? .systemBlue : .systemGreen
            let card = CGRect(x: 164, y: 286, width: 520, height: 128)
            UIColor.black.withAlphaComponent(0.92).setFill()
            UIBezierPath(roundedRect: card, cornerRadius: 20).fill()
            theme.setFill()
            UIBezierPath(roundedRect: CGRect(x: card.minX, y: card.minY, width: 10, height: card.height), cornerRadius: 5).fill()
            let badge = CGRect(x: 196, y: 318, width: 64, height: 64)
            theme.setFill()
            UIBezierPath(ovalIn: badge).fill()
            let symbolName = isVolume ? "speaker.wave.2.fill" : "hand.point.up.left.fill"
            if let symbol = UIImage(systemName: symbolName)?.withTintColor(.white, renderingMode: .alwaysOriginal) {
                symbol.draw(in: badge.insetBy(dx: 14, dy: 14))
            }
            let titleFont = UIFont.systemFont(ofSize: 34, weight: .bold)
            let title = isVolume ? "音量模式" : "导航模式"
            (title as NSString).draw(in: CGRect(x: 284, y: 306, width: 380, height: 44),
                withAttributes: [.font: titleFont, .foregroundColor: UIColor.white,
                                 .paragraphStyle: leftParagraph()])
            let hintFont = UIFont.systemFont(ofSize: 24, weight: .regular)
            let hint = isVolume ? "滚轮调音量 · 3 秒后自动回导航" : "滚轮控制 CarPlay"
            (hint as NSString).draw(in: CGRect(x: 284, y: 354, width: 380, height: 32),
                withAttributes: [.font: hintFont, .foregroundColor: UIColor.lightGray,
                                 .paragraphStyle: leftParagraph()])
            if isVolume {
                let bar = CGRect(x: 284, y: 392, width: 356, height: 10)
                UIColor.white.withAlphaComponent(0.25).setFill()
                UIBezierPath(roundedRect: bar, cornerRadius: 5).fill()
                let fillWidth = bar.width * CGFloat(min(1, max(0, volume)))
                if fillWidth > 0 {
                    theme.setFill()
                    UIBezierPath(roundedRect: CGRect(x: bar.minX, y: bar.minY, width: fillWidth, height: bar.height), cornerRadius: 5).fill()
                }
            }
        }.cgImage
    }

    private static func leftParagraph() -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = .byTruncatingTail
        return paragraph
    }
}

/// 镜像侧模式切换提醒（1.0.87）：主 App 发 show 通知时弹一次，5 秒自动消失。
/// 震一下只在主 App 侧做，扩展侧不震（避免 CarPlay 和镜像同时跑时震两次）。
/// 只在镜像投屏进行中才被调用（ScreenScaler 的帧路径）。
final class ModeToastWatcher {
    /// 弹窗开始显示的时刻（入场动效与 5 秒自动消失用）；nil 表示没在显示。
    private var shownSince: Date?
    private var cachedImage: CGImage?

    /// 本帧要叠加的模式提醒弹窗，或 nil。只在帧路径上调用（与 SpeedingWatcher.dialogIfNeeded 同款）。
    func dialogIfNeeded(now: Date = Date()) -> CGImage? {
        // 新触发：每次切模式都重新显示（刷新 5 秒）。
        if let show = AlertRelay.takeModeShow() {
            shownSince = now
            cachedImage = ModeToastDialog.render(isVolume: show.isVolume, volume: Float(show.volume) / 100)
        }
        // 5 秒自动消失。
        if let since = shownSince, now.timeIntervalSince(since) >= 5 {
            shownSince = nil
            cachedImage = nil
        }
        return cachedImage
    }

    /// 弹窗已显示了多少秒（入场动效用），没在显示返回 nil。
    func shownElapsed(now: Date = Date()) -> TimeInterval? {
        guard let since = shownSince else { return nil }
        return now.timeIntervalSince(since)
    }
}
