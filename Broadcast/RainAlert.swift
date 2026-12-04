import CoreVideo
import Foundation
import UIKit

/// 下雨提示横幅（1.0.70，镜像扩展侧）：与主 App 的 RainDialog 同款渲染
/// （全帧 848×480、顶部横条 420×80、x=180–600、y=20–100，避开右上灰色卡片）。
/// 扩展看不到主 App 的文件，所以渲染器在这里重复一份；两边保持同步。
/// 文案用纯字符串（扩展 target 没有 CWL，跟 SpeedingDialog 一致）。
enum RainDialog {
    static let frameSize = CGSize(width: 848, height: 480)

    static func render(weather: String) -> CGImage? {
        let size = frameSize
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            // 顶部横幅：420x80，x=180-600、y=20-100，避开右上灰色卡片（x=620-848）。
            let card = CGRect(x: 180, y: 20, width: 420, height: 80)
            UIColor.black.withAlphaComponent(0.92).setFill()
            UIBezierPath(roundedRect: card, cornerRadius: 16).fill()
            // 左侧蓝色竖条（8 宽）。
            UIColor.systemBlue.setFill()
            UIBezierPath(roundedRect: CGRect(x: card.minX, y: card.minY, width: 8, height: card.height), cornerRadius: 4).fill()
            // 蓝色圆标 + 白色“雨”字。
            let badge = CGRect(x: 200, y: 32, width: 56, height: 56)
            UIColor.systemBlue.setFill()
            UIBezierPath(ovalIn: badge).fill()
            let rainFont = UIFont.systemFont(ofSize: 32, weight: .bold)
            ("雨" as NSString).draw(in: CGRect(x: badge.minX, y: badge.minY + 6, width: badge.width, height: badge.height),
                withAttributes: [.font: rainFont, .foregroundColor: UIColor.white,
                                 .paragraphStyle: centeredParagraph()])
            // 第一行：今日有雨 + 天气（如 小雨）。
            let title = NSMutableAttributedString(string: "今日有雨", attributes: [.font: UIFont.systemFont(ofSize: 30, weight: .bold), .foregroundColor: UIColor.white])
            title.append(NSAttributedString(string: " · \(weather)", attributes: [.font: UIFont.systemFont(ofSize: 30, weight: .bold), .foregroundColor: UIColor.systemBlue]))
            title.draw(in: CGRect(x: 272, y: 30, width: 320, height: 36))
            // 第二行：出门注意安全。
            let hintFont = UIFont.systemFont(ofSize: 20, weight: .regular)
            ("出门注意安全" as NSString).draw(in: CGRect(x: 272, y: 68, width: 320, height: 26),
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

/// 镜像侧下雨状态机（1.0.70/1.0.72）：预报有雨就显示顶部横幅，5 秒后自动消失
/// （跟低电量弹窗一样）；预报无雨就隐藏。主 App 每 5 分钟查一次天气，有雨发 show 通知、
/// 无雨发 clear 通知；镜像开播时主 App 补发一次当前状态（扩展刚启动可能错过之前的通知）。
/// 只在镜像投屏进行中才被调用（ScreenScaler 的帧路径）。
final class RainWatcher {
    /// 弹窗开始显示的时刻（入场动效用）；nil 表示没在显示。
    private var shownSince: Date?
    private var cachedImage: CGImage?
    private var cachedWeather: String?

    /// 本帧要叠加的下雨横幅，或 nil。只在帧路径上调用。
    /// 1.0.72：横幅 5 秒自动消失（跟低电量弹窗一样）。shownSince 超过 5 秒就隐藏，
    /// 兜底主 App 的隐藏通知（通知可能漏掉，这里按时间自己消失）。
    func dialogIfNeeded(now: Date = Date()) -> CGImage? {
        // 新触发：有雨就显示（天气文案变了就重画）。
        if let weather = AlertRelay.takeRainShow() {
            if cachedWeather != weather {
                cachedWeather = weather
                cachedImage = RainDialog.render(weather: weather)
            }
            if shownSince == nil { shownSince = now }
        }
        // 清除：预报无雨就隐藏。
        if AlertRelay.takeRainClear() {
            shownSince = nil
            cachedImage = nil
            cachedWeather = nil
            return nil
        }
        // 5 秒自动消失：超过 5 秒就隐藏。
        if let shownSince, now.timeIntervalSince(shownSince) >= 5 {
            self.shownSince = nil
            cachedImage = nil
            cachedWeather = nil
            return nil
        }
        guard shownSince != nil, let image = cachedImage else { return nil }
        return image
    }

    /// 入场动效用的显示时刻（ScreenScaler 的 drawDialog 要用）。
    func shownElapsed(now: Date = Date()) -> TimeInterval? {
        guard let shownSince else { return nil }
        return now.timeIntervalSince(shownSince)
    }
}
