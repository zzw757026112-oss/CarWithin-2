import AudioToolbox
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

    static let rainPrefix = "com.hanlinzhou.carwithin.rain"
    /// 下雨预报：名字里带天气文案，如 ...rain.show.小雨（扩展侧据此渲染横幅）。
    /// 天气文案可能含中文，Darwin 通知名字支持 UTF-8，直接拼。
    static func postRainShow(weather: String) { post("\(rainPrefix).show.\(weather)") }
    /// 雨停/预报无雨：让扩展侧隐藏横幅。
    static func postRainClear() { post("\(rainPrefix).clear") }

    static let modePrefix = "com.hanlinzhou.carwithin.mode"
    /// 车把模式切换提醒（1.0.87）：...mode.volume.<音量 0–100> 或 ...mode.nav。
    /// 音量模式带当前音量（扩展侧画音量条用），导航模式不带。
    static func postModeSwitch(isVolume: Bool, volume: Float) {
        if isVolume {
            post("\(modePrefix).volume.\(Int((volume * 100).rounded()))")
        } else {
            post("\(modePrefix).nav")
        }
    }
}

/// 超速弹窗：与手机低电量提醒同一套形式（全帧 848×480、居中卡片、5 秒自动消失），
/// 只是红色主题、文案带当前车速。位置与电量弹窗一致：中心 (424,350)，下半区中间。
enum SpeedingDialog {
    static let frameSize = CGSize(width: 848, height: 480)

    static func render(speedKph: Int, limitKph: Int) -> CGImage? {
        let size = frameSize
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            // C 横向卡片（1.0.37，用户选）：440x120，中心 (424,350)，x=204-644、y=290-410。
            // 不画全屏遮罩（只画卡片本身），不挡地图、右上灰卡片也碰不到。
            let card = CGRect(x: 204, y: 290, width: 440, height: 120)
            UIColor.black.withAlphaComponent(0.92).setFill()
            UIBezierPath(roundedRect: card, cornerRadius: 20).fill()
            // 左侧红色竖条（10 宽）。
            UIColor.systemRed.setFill()
            UIBezierPath(roundedRect: CGRect(x: card.minX, y: card.minY, width: 10, height: card.height), cornerRadius: 5).fill()
            // 红色圆标 + 白色感叹号。
            let badge = CGRect(x: 234, y: 318, width: 64, height: 64)
            UIColor.systemRed.setFill()
            UIBezierPath(ovalIn: badge).fill()
            let bangFont = UIFont.systemFont(ofSize: 44, weight: .bold)
            ("!" as NSString).draw(in: CGRect(x: badge.minX, y: badge.minY + 4, width: badge.width, height: badge.height),
                withAttributes: [.font: bangFont, .foregroundColor: UIColor.white,
                                 .paragraphStyle: centeredParagraph()])
            // 第一行：超速 + 车速。
            let titleFont = UIFont.systemFont(ofSize: 34, weight: .bold)
            (CWL("超速") as NSString).draw(in: CGRect(x: 316, y: 312, width: 100, height: 44),
                withAttributes: [.font: titleFont, .foregroundColor: UIColor.white,
                                 .paragraphStyle: leftParagraph()])
            let speedText = "\(speedKph) km/h"
            let speedFont = UIFont.monospacedDigitSystemFont(ofSize: 40, weight: .bold)
            (speedText as NSString).draw(in: CGRect(x: 412, y: 310, width: 220, height: 48),
                withAttributes: [.font: speedFont, .foregroundColor: UIColor.systemRed,
                                 .paragraphStyle: leftParagraph()])
            // 第二行：限速提示。
            let hint = CWL("限速 {1} km/h，请减速", ["\(limitKph)"])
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

/// 车把模式切换提醒（1.0.87）：与超速弹窗同一套形式（全帧 848×480、居中卡片），
/// 只是卡片更宽（520×128，副标题 + 音量条才放得下）、颜色按模式分（音量蓝 / 导航绿）。
/// 位置与超速弹窗一致：中心 (424,350)，x=164–684、y=286–414，入场动效共用同一套。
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
            // 左侧主题色竖条（10 宽）。
            theme.setFill()
            UIBezierPath(roundedRect: CGRect(x: card.minX, y: card.minY, width: 10, height: card.height), cornerRadius: 5).fill()
            // 圆形徽标 + 白色 SF Symbol。
            let badge = CGRect(x: 196, y: 318, width: 64, height: 64)
            theme.setFill()
            UIBezierPath(ovalIn: badge).fill()
            let symbolName = isVolume ? "speaker.wave.2.fill" : "hand.point.up.left.fill"
            if let symbol = UIImage(systemName: symbolName)?.withTintColor(.white, renderingMode: .alwaysOriginal) {
                symbol.draw(in: badge.insetBy(dx: 14, dy: 14))
            }
            // 第一行：模式名。
            let titleFont = UIFont.systemFont(ofSize: 34, weight: .bold)
            let title = isVolume ? CWL("音量模式") : CWL("导航模式")
            (title as NSString).draw(in: CGRect(x: 284, y: 306, width: 380, height: 44),
                withAttributes: [.font: titleFont, .foregroundColor: UIColor.white,
                                 .paragraphStyle: leftParagraph()])
            // 第二行：说明。
            let hintFont = UIFont.systemFont(ofSize: 24, weight: .regular)
            let hint = isVolume ? CWL("滚轮调音量 · 3 秒后自动回导航") : CWL("滚轮控制 CarPlay")
            (hint as NSString).draw(in: CGRect(x: 284, y: 354, width: 380, height: 32),
                withAttributes: [.font: hintFont, .foregroundColor: UIColor.lightGray,
                                 .paragraphStyle: leftParagraph()])
            // 音量模式：底部音量条。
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
/// 车速首次超过限速时触发一次（弹窗 + 震一下），超速期间一直亮着；不反复弹；
/// 车速回落到限速以下才隐藏并重新武装，下次超速再弹。开关关掉时不触发。
/// 触发与清除同时经 AlertRelay 发 Darwin 通知给镜像扩展。
/// 超速提醒（用户 2026-12-03 定）：不自动消失。超速就一直亮着，车速降回限速以下才消失。
/// 低电量弹窗仍 5 秒自动消失（那边的 Timer 在主线程、正常工作，别动）。
final class SpeedingMonitor {
    /// 超速期间周期震动的间隔（秒）。首次震动由 NativeReceiver 首次显示时触发，
    /// 之后每 5 秒震一次，直到车速回落（用户 2026-12-03 定：每次超速都振动）。
    static let vibrateIntervalSeconds: TimeInterval = 5

    /// 要显示的车速（km/h），或 nil 表示隐藏弹窗。
    var onChange: ((Int?) -> Void)?

    private var armed = true
    private var showing = false
    /// 上次震动的时刻（周期震动用）。
    private var lastVibrateAt: Date?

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
                // 首次震动由 NativeReceiver 首次显示时触发；这里只记时刻，5 秒后开始周期震动。
                lastVibrateAt = Date()
            } else if showing {
                // 超速期间每 5 秒震一次，提醒仍在超速；不是每 0.5 秒轮询都震。
                if let last = lastVibrateAt {
                    if Date().timeIntervalSince(last) >= Self.vibrateIntervalSeconds {
                        lastVibrateAt = Date()
                        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
                    }
                } else {
                    lastVibrateAt = Date()
                }
            }
            // 已警告过且仍超速：保持亮着，不重弹。
        } else {
            // 车速回落到限速以下：隐藏弹窗并重新武装，下次超速再弹。
            armed = true
            if showing {
                showing = false
                onChange?(nil)
                AlertRelay.postSpeedingClear()
            }
            lastVibrateAt = nil
        }
    }

    /// 投屏会话开始时重置：一次新鲜警告的机会（与电量提醒的 beginCasting 同款）。
    func beginCasting() {
        lastVibrateAt = nil
        if showing {
            showing = false
            onChange?(nil)
        }
        armed = true
    }
}
