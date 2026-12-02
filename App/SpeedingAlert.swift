import Foundation
import UIKit

/// 提醒功能的开关与限速（UserDefaults，重启不丢）。
/// 两个开关默认都是开；限速可自定义，范围 35–60 km/h，默认 60。
enum AlertSettings {
    static let phoneLowBatteryEnabledKey = "phoneLowBatteryAlertEnabled"
    static let speedingEnabledKey = "speedingAlertEnabled"
    static let speedLimitKey = "speedLimitKph"

    static var phoneLowBatteryEnabled: Bool {
        UserDefaults.standard.object(forKey: phoneLowBatteryEnabledKey) as? Bool ?? true
    }
    static var speedingEnabled: Bool {
        UserDefaults.standard.object(forKey: speedingEnabledKey) as? Bool ?? true
    }
    /// 限速 km/h，钳制到 35–60，默认 60。
    static var speedLimitKph: Int {
        let v = UserDefaults.standard.object(forKey: speedLimitKey) as? Int ?? 60
        return min(60, max(35, v))
    }
}

/// Darwin 通知接力（主 App → 录屏扩展）：不需要 App Groups、自签名也能用。
/// 通知不带 userInfo，数据编码在通知名字里（与 OrientationRelay 同款做法）。
enum AlertRelay {
    /// 主 App 发一个 Darwin 通知。名字须显式转 CFString（见 1.0.22–1.0.28 的教训）。
    static func post(_ name: String) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, CFNotificationName(rawValue: name as CFString), nil, nil, true)
    }

    static let speedingPrefix = "com.hanlinzhou.carwithin.speeding"
    /// 超速触发：名字里带当前车速与限速，如 ...speeding.show.72.60（扩展侧据此渲染文案）。
    static func postSpeedingShow(kph: Int, limitKph: Int) { post("\(speedingPrefix).show.\(kph).\(limitKph)") }
    /// 车速回落到限速以下：让扩展侧重新武装。
    static func postSpeedingClear() { post("\(speedingPrefix).clear") }

    static let batterySwitchPrefix = "com.hanlinzhou.carwithin.alerts.battery"
    /// 手机低电量提醒开关变化（.1 开 / .0 关），发给扩展侧的 PhoneBatteryWatcher。
    static func postBatterySwitch(enabled: Bool) { post("\(batterySwitchPrefix).\(enabled ? 1 : 0)") }
    /// 镜像开播时补发一次当前开关状态（扩展刚启动可能错过之前的变更通知）。
    static func postBatterySwitchCurrent() { postBatterySwitch(enabled: AlertSettings.phoneLowBatteryEnabled) }
}

/// 超速弹窗：与手机低电量提醒同一套形式（全帧 848×480、居中卡片、5 秒自动消失），
/// 只是红色主题、文案带当前车速。位置与电量弹窗一致：中心 (424,340)，下半区中间。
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
            let title = CWL("超速")
            let titleFont = UIFont.systemFont(ofSize: 46, weight: .bold)
            (title as NSString).draw(in: CGRect(x: card.minX, y: card.minY + 18, width: card.width, height: 56),
                withAttributes: [.font: titleFont, .foregroundColor: UIColor.white,
                                 .paragraphStyle: centeredParagraph()])
            let speedText = "\(speedKph) km/h"
            let speedFont = UIFont.monospacedDigitSystemFont(ofSize: 72, weight: .bold)
            (speedText as NSString).draw(in: CGRect(x: card.minX, y: card.minY + 74, width: card.width, height: 100),
                withAttributes: [.font: speedFont, .foregroundColor: UIColor.systemRed,
                                 .paragraphStyle: centeredParagraph()])
            let hint = CWL("限速 {1} km/h，请减速", ["\(limitKph)"])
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

/// 超速状态机：与 PhoneBatteryMonitor 同款一次性规则。
/// 车速首次超过限速时触发一次（弹窗 + 震一下，5 秒后自己消失）；超速期间不反复弹；
/// 车速回落到限速以下才重新武装，下次超速再弹。开关关掉时不触发。
/// 触发与清除同时经 AlertRelay 发 Darwin 通知给镜像扩展。
final class SpeedingMonitor {
    static let displaySeconds: TimeInterval = 5

    /// 要显示的车速（km/h），或 nil 表示隐藏弹窗。
    var onChange: ((Int?) -> Void)?

    private var armed = true
    private var showing = false
    private var hideTimer: Timer?

    /// 喂入最新车速（km/h），每 0.5 秒轮询一次。nil 表示本次没读到车速，不做状态变化。
    func updateSpeed(_ kph: Double?) {
        guard AlertSettings.speedingEnabled else { return }
        guard let kph else { return }
        let limit = Double(AlertSettings.speedLimitKph)
        if kph > limit {
            if armed, !showing {
                armed = false
                showing = true
                let speed = Int(kph)
                onChange?(speed)
                AlertRelay.postSpeedingShow(kph: speed, limitKph: Int(limit))
                hideTimer?.invalidate()
                hideTimer = Timer.scheduledTimer(withTimeInterval: Self.displaySeconds, repeats: false) { [weak self] _ in
                    self?.hideAfterTimeout()
                }
            }
            // 已在显示：不重弹、不重置计时；已警告过且仍超速：保持安静。
        } else {
            armed = true
            if showing {
                hideTimer?.invalidate()
                hideTimer = nil
                showing = false
                onChange?(nil)
                AlertRelay.postSpeedingClear()
            }
        }
    }

    /// 投屏会话开始时重置：一次新鲜警告的机会（与电量提醒的 beginCasting 同款）。
    func beginCasting() {
        hideTimer?.invalidate()
        hideTimer = nil
        if showing {
            showing = false
            onChange?(nil)
        }
        armed = true
    }

    private func hideAfterTimeout() {
        hideTimer?.invalidate()
        hideTimer = nil
        guard showing else { return }
        showing = false
        onChange?(nil)
        // 超时隐藏不发 clear（扩展侧自己也有 5 秒计时）；重新武装只发生在车速回落时。
    }
}
