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
            UIColor.black.withAlphaComponent(0.45).setFill()
            UIRectFill(CGRect(origin: .zero, size: size))
            let card = CGRect(x: (size.width - 560) / 2, y: (size.height - 210) / 2, width: 560, height: 210)
            UIColor.black.withAlphaComponent(0.92).setFill()
            UIBezierPath(roundedRect: card, cornerRadius: 28).fill()
            UIColor.systemOrange.setStroke()
            UIBezierPath(roundedRect: card.insetBy(dx: 2.5, dy: 2.5), cornerRadius: 26).lineWidth = 5
            let titleFont = UIFont.systemFont(ofSize: 46, weight: .bold)
            ("手机电量低" as NSString).draw(in: CGRect(x: card.minX, y: card.minY + 18, width: card.width, height: 56),
                withAttributes: [.font: titleFont, .foregroundColor: UIColor.white,
                                 .paragraphStyle: centeredParagraph()])
            let percentFont = UIFont.monospacedDigitSystemFont(ofSize: 84, weight: .bold)
            ("\(percent)%" as NSString).draw(in: CGRect(x: card.minX, y: card.minY + 74, width: card.width, height: 100),
                withAttributes: [.font: percentFont, .foregroundColor: UIColor.systemOrange,
                                 .paragraphStyle: centeredParagraph()])
            let hintFont = UIFont.systemFont(ofSize: 28, weight: .regular)
            ("请尽快充电" as NSString).draw(in: CGRect(x: card.minX, y: card.minY + 172, width: card.width, height: 34),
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
}
