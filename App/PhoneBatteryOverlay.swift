import AudioToolbox
import UIKit

/// Monitors the phone battery and reports one-shot low-battery alerts.
///
/// Trigger: level drops below 20% while armed. The dialog shows for 5 seconds
/// and hides itself; it does not wait for charging. After it hides, it does
/// not fire again while the level stays below 20% — it re-arms only once the
/// level recovers to 20% or above, so a later drop triggers a fresh alert.
///
/// This class only tracks level transitions and timing. Whether anything is
/// actually shown (and the vibration) is the caller's job: `onChange` fires
/// on the main thread, and the receiver decides to display / vibrate.
final class PhoneBatteryMonitor {
    static let threshold: Float = 0.20
    static let displaySeconds: TimeInterval = 5

    /// Percent to show (0–19), or nil to hide the dialog.
    var onChange: ((Int?) -> Void)?

    private var armed = true
    private var showing = false
    private var hideTimer: Timer?
    private var observations: [NSObjectProtocol] = []

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let center = NotificationCenter.default
        observations.append(center.addObserver(forName: UIDevice.batteryLevelDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.refresh() })
        observations.append(center.addObserver(forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.refresh() })
    }

    deinit {
        hideTimer?.invalidate()
        observations.forEach { NotificationCenter.default.removeObserver($0) }
    }

    /// Current level percent, or nil when the system cannot report it.
    func currentPercent() -> Int? {
        let level = UIDevice.current.batteryLevel
        guard level >= 0 else { return nil }
        return Int(level * 100)
    }

    /// Re-evaluate the alert state. Called on battery notifications and when
    /// casting starts (so a phone already below 20% still gets one alert).
    /// 开关关掉时不触发（1.0.33 补的开关；之前漏了）。
    func refresh() {
        guard AlertSettings.phoneLowBatteryEnabled else { return }
        guard let percent = currentPercent() else { return }
        if percent < 20 {
            if armed, !showing {
                armed = false
                showing = true
                onChange?(percent)
                hideTimer?.invalidate()
                hideTimer = Timer.scheduledTimer(withTimeInterval: Self.displaySeconds, repeats: false) { [weak self] _ in
                    self?.hide()
                }
            } else if showing {
                onChange?(percent)
            }
            // Not armed and not showing: already warned while still low, stay quiet.
        } else {
            armed = true
            // If a dialog is still within its 5 seconds, leave it alone; it
            // hides on its own timer. Re-arming is what matters here.
        }
    }

    /// Called when a casting session starts: one fresh alert per session if
    /// the phone is already below 20%, then the usual one-shot-per-drop rule.
    func beginCasting() {
        hideTimer?.invalidate()
        hideTimer = nil
        if showing {
            showing = false
            onChange?(nil)
        }
        armed = true
        refresh()
    }

    private func hide() {
        hideTimer?.invalidate()
        hideTimer = nil
        guard showing else { return }
        showing = false
        onChange?(nil)
    }
}

/// Renders the centered low-battery dialog as a full-frame 848x480 image:
/// a dim scrim plus a centered card. The canvas composites it over the video.
enum PhoneBatteryDialog {
    static let frameSize = CGSize(width: 848, height: 480)

    static func render(percent: Int) -> CGImage? {
        let size = frameSize
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            // C 横向卡片（1.0.37，与超速同款、橙色主题）：440x120，中心 (424,350)。
            // 不画全屏遮罩，只画卡片本身。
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
            (CWL("手机电量低") as NSString).draw(in: CGRect(x: 316, y: 314, width: 170, height: 42),
                withAttributes: [.font: titleFont, .foregroundColor: UIColor.white,
                                 .paragraphStyle: leftParagraph()])
            let percentText = "\(percent)%"
            let percentFont = UIFont.monospacedDigitSystemFont(ofSize: 40, weight: .bold)
            (percentText as NSString).draw(in: CGRect(x: 486, y: 310, width: 140, height: 48),
                withAttributes: [.font: percentFont, .foregroundColor: UIColor.systemOrange,
                                 .paragraphStyle: leftParagraph()])
            let hint = CWL("请尽快充电")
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
