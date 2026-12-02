import AudioToolbox
import CoreVideo
import Foundation
import UIKit
import os.log

/// 超速弹窗（1.0.33，镜像扩展侧）：与主 App 的 SpeedingDialog 同款渲染
/// （全帧 848×480、红主题、中心 (424,340)、卡片 560×210、5 秒自动消失）。
/// 扩展看不到主 App 的文件，所以渲染器在这里重复一份；两边保持同步。
/// 文案用纯字符串（扩展 target 没有 CWL，跟 PhoneBatteryDialog 一致）。
enum SpeedingDialog {
    static let frameSize = CGSize(width: 848, height: 480)

    static func render(speedKph: Int, limitKph: Int) -> CGImage? {
        let size = frameSize
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIColor.black.withAlphaComponent(0.45).setFill()
            UIRectFill(CGRect(origin: .zero, size: size))
            // 与电量弹窗同一位置：中心 (424,340)，卡片 560x210。
            let cardCenter = CGPoint(x: 424, y: 340)
            let card = CGRect(x: cardCenter.x - 280, y: cardCenter.y - 105, width: 560, height: 210)
            UIColor.black.withAlphaComponent(0.92).setFill()
            UIBezierPath(roundedRect: card, cornerRadius: 28).fill()
            UIColor.systemRed.setStroke()
            UIBezierPath(roundedRect: card.insetBy(dx: 2.5, dy: 2.5), cornerRadius: 26).lineWidth = 5
            let titleFont = UIFont.systemFont(ofSize: 46, weight: .bold)
            ("超速" as NSString).draw(in: CGRect(x: card.minX, y: card.minY + 18, width: card.width, height: 56),
                withAttributes: [.font: titleFont, .foregroundColor: UIColor.white,
                                 .paragraphStyle: centeredParagraph()])
            let speedText = "\(speedKph) km/h"
            let speedFont = UIFont.monospacedDigitSystemFont(ofSize: 72, weight: .bold)
            (speedText as NSString).draw(in: CGRect(x: card.minX, y: card.minY + 74, width: card.width, height: 100),
                withAttributes: [.font: speedFont, .foregroundColor: UIColor.systemRed,
                                 .paragraphStyle: centeredParagraph()])
            let hint = "限速 \(limitKph) km/h，请减速"
            let hintFont = UIFont.systemFont(ofSize: 28, weight: .regular)
            (hint as NSString).draw(in: CGRect(x: card.minX, y: card.minY + 172, width: card.width, height: 34),
                withAttributes: [.font: hintFont, .foregroundColor: UIColor.lightGray,
                                 .paragraphStyle: centeredParagraph()])
        }.cgImage
    }

    private static func centeredParagraph() -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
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

    /// 待处理的超速触发事件（车速，限速）。SpeedingWatcher 每帧取一次，取走即清。
    private static var pendingShow: (kph: Int, limit: Int)?
    /// 待处理的超速清除事件（车速回落，重新武装）。取走即清。
    private static var pendingClear = false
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
}

/// 镜像侧超速状态机（1.0.33）：与 PhoneBatteryWatcher 同款一次性规则。
/// 主 App 发 show 通知时弹一次（红弹窗 + 震一下，5 秒后自己消失）；
/// 超速期间不反复弹；主 App 发 clear 通知（车速回落）才重新武装。
/// 只在镜像投屏进行中才被调用（ScreenScaler 的帧路径）。
final class SpeedingWatcher {
    static let displaySeconds: TimeInterval = 5

    private var armed = true
    private var shownUntil: Date?
    private var cachedImage: CGImage?

    /// 本帧要叠加的超速弹窗，或 nil。只在帧路径上调用（与 PhoneBatteryWatcher.dialogIfNeeded 同款）。
    func dialogIfNeeded(now: Date = Date()) -> CGImage? {
        // 新触发：只在已武装且当前没在显示时弹。
        if let show = AlertRelay.takeSpeedingShow() {
            if armed, shownUntil == nil {
                armed = false
                shownUntil = now.addingTimeInterval(Self.displaySeconds)
                cachedImage = SpeedingDialog.render(speedKph: show.kph, limitKph: show.limit)
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            }
        }
        // 车速回落：重新武装；正在显示的弹窗也随即隐藏（主 App 侧同款行为）。
        if AlertRelay.takeSpeedingClear() {
            armed = true
            if shownUntil != nil {
                shownUntil = nil
                cachedImage = nil
            }
        }
        guard let until = shownUntil else { return nil }
        if now >= until {
            shownUntil = nil
            cachedImage = nil
            return nil
        }
        return cachedImage
    }
}
