import AudioToolbox
import CoreVideo
import Foundation
import UIKit

/// Same centered low-battery dialog as the main app (PhoneBatteryOverlay),
/// rendered as a full-frame 848x480 image. The extension target cannot see
/// the main app's files, so the renderer is duplicated here on purpose;
/// keep the two in sync (size, colors, text).
enum PhoneBatteryDialog {
    static let frameSize = CGSize(width: 848, height: 480)

    static func render(percent: Int) -> CGImage? {
        let size = frameSize
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            // C 横向卡片（1.0.37，与主 App 同款、橙色主题）：440x120，中心 (424,350)。不画全屏遮罩。
            let card = CGRect(x: 204, y: 290, width: 440, height: 120)
            UIColor.black.withAlphaComponent(0.92).setFill()
            UIBezierPath(roundedRect: card, cornerRadius: 20).fill()
            UIColor.systemOrange.setFill()
            UIBezierPath(roundedRect: CGRect(x: card.minX, y: card.minY, width: 10, height: card.height), cornerRadius: 5).fill()
            let badge = CGRect(x: 234, y: 318, width: 64, height: 64)
            UIColor.systemOrange.setFill()
            UIBezierPath(ovalIn: badge).fill()
            let bangFont = UIFont.systemFont(ofSize: 44, weight: .bold)
            ("!" as NSString).draw(in: CGRect(x: badge.minX, y: badge.minY + 4, width: badge.width, height: badge.height),
                withAttributes: [.font: bangFont, .foregroundColor: UIColor.white,
                                 .paragraphStyle: centeredParagraph()])
            let titleFont = UIFont.systemFont(ofSize: 30, weight: .bold)
            ("手机电量低" as NSString).draw(in: CGRect(x: 316, y: 314, width: 170, height: 42),
                withAttributes: [.font: titleFont, .foregroundColor: UIColor.white,
                                 .paragraphStyle: leftParagraph()])
            let percentText = "\(percent)%"
            let percentFont = UIFont.monospacedDigitSystemFont(ofSize: 40, weight: .bold)
            (percentText as NSString).draw(in: CGRect(x: 486, y: 310, width: 140, height: 48),
                withAttributes: [.font: percentFont, .foregroundColor: UIColor.systemOrange,
                                 .paragraphStyle: leftParagraph()])
            let hint = "请尽快充电"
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

/// One-shot low-battery state for the broadcast extension. Same rule as the
/// main app: drops below 20% while armed shows the dialog for 5 seconds and
/// vibrates once; it does not re-fire while the level stays low, and re-arms
/// only after the level recovers to 20% or above.
///
/// Polled from the frame path (at most once a second) because the extension
/// does not get reliable battery-change notifications while broadcasting.
/// If the system cannot report a level, this never triggers (safe no-op).
final class PhoneBatteryWatcher {
    static let threshold: Float = 0.20
    static let displaySeconds: TimeInterval = 5

    private var armed = true
    private var shownUntil: Date?
    private var lastCheck = Date.distantPast
    private var cachedPercent: Int?
    private var cachedImage: CGImage?

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
    }

    /// The dialog image to draw over the current frame, or nil.
    func dialogIfNeeded(now: Date = Date()) -> CGImage? {
        // 1.0.33：电量提醒开关关了就不触发；正在显示的弹窗也随即隐藏。
        // 开关状态靠 AlertRelay（主 App 发 Darwin 通知接力过来；扩展读不到主 App 的 UserDefaults）。
        // 关掉时顺便重新武装：开关再打开且电量仍低于 20% 时，弹窗会重新出现。
        if !AlertRelay.batteryEnabled {
            if shownUntil != nil {
                shownUntil = nil
                cachedPercent = nil
                cachedImage = nil
            }
            armed = true
            return nil
        }
        if now.timeIntervalSince(lastCheck) >= 1 {
            lastCheck = now
            let level = UIDevice.current.batteryLevel
            if level >= 0 {
                let percent = Int(level * 100)
                if percent < 20 {
                    if armed, shownUntil == nil {
                        armed = false
                        shownUntil = now.addingTimeInterval(Self.displaySeconds)
                        cachedPercent = percent
                        cachedImage = PhoneBatteryDialog.render(percent: percent)
                        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
                    } else if shownUntil != nil, percent != cachedPercent {
                        cachedPercent = percent
                        cachedImage = PhoneBatteryDialog.render(percent: percent)
                    }
                } else {
                    armed = true
                }
            }
        }
        guard let until = shownUntil else { return nil }
        if now >= until {
            shownUntil = nil
            cachedPercent = nil
            cachedImage = nil
            return nil
        }
        return cachedImage
    }

    /// 弹窗已显示了多少秒（入场动效用），没在显示返回 nil。
    /// shownUntil 是到期时刻，displaySeconds 是 5 秒，所以已显示 = 5 - 剩余。
    func shownElapsed(now: Date = Date()) -> TimeInterval? {
        guard let until = shownUntil else { return nil }
        let remaining = until.timeIntervalSince(now)
        guard remaining > 0 else { return nil }
        return Self.displaySeconds - remaining
    }
}
