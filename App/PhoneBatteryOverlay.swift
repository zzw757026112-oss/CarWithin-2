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
            UIColor.black.withAlphaComponent(0.45).setFill()
            UIRectFill(CGRect(origin: .zero, size: size))
            // 弹窗中心下移（用户 2026-12-02 发图定）：下半区中间 (424,340)，
            // 避开右上仪表自带灰色卡片（y<100）。卡片 560x210 不变。
            let cardCenter = CGPoint(x: 424, y: 340)
            let card = CGRect(x: cardCenter.x - 280, y: cardCenter.y - 105, width: 560, height: 210)
            UIColor.black.withAlphaComponent(0.92).setFill()
            UIBezierPath(roundedRect: card, cornerRadius: 28).fill()
            UIColor.systemOrange.setStroke()
            UIBezierPath(roundedRect: card.insetBy(dx: 2.5, dy: 2.5), cornerRadius: 26).lineWidth = 5
            let title = CWL("手机电量低")
            let titleFont = UIFont.systemFont(ofSize: 46, weight: .bold)
            (title as NSString).draw(in: CGRect(x: card.minX, y: card.minY + 18, width: card.width, height: 56),
                withAttributes: [.font: titleFont, .foregroundColor: UIColor.white,
                                 .paragraphStyle: centeredParagraph()])
            let percentText = "\(percent)%"
            let percentFont = UIFont.monospacedDigitSystemFont(ofSize: 84, weight: .bold)
            (percentText as NSString).draw(in: CGRect(x: card.minX, y: card.minY + 74, width: card.width, height: 100),
                withAttributes: [.font: percentFont, .foregroundColor: UIColor.systemOrange,
                                 .paragraphStyle: centeredParagraph()])
            let hint = CWL("请尽快充电")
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
