import CoreImage
import CoreVideo
import Foundation
import ImageIO

/// Shared canvas for Ninebot JPEG and Ninebot/ZEEHO H.264 outputs. Used only on the output queue.
final class InstrumentVideoCanvas {
    private var bmsOverlay: CIImage?
    private var bmsConfiguration = ANTBMSCardConfiguration()
    /// Full-frame (848x480) centered dialog, e.g. the phone low-battery alert.
    /// Rendered at dialog size and scaled to the output bounds on composite.
    private var phoneBatteryOverlay: CIImage?
    /// 超速弹窗（1.0.33）：与电量弹窗同一位置、同一套合成，只在超速时显示。
    private var speedingOverlay: CIImage?
    /// 下雨提示横幅（1.0.70）：顶部横条，只在预报有雨时显示。
    private var rainOverlay: CIImage?
    /// 车把模式切换提醒（1.0.87）：居中卡片，与超速弹窗同一位置、同一套合成。
    private var modeToastOverlay: CIImage?
    /// 入场动效（1.0.37）：弹窗出现时刻，用于算 0.35 秒滑入进度。
    private var phoneBatteryShownAt: Date?
    private var speedingShownAt: Date?
    private var rainShownAt: Date?
    private var modeToastShownAt: Date?
    private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
    private var cachedJPEG: Data?
    private var cachedBounds: CGRect?

    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        bmsOverlay = image.map { CIImage(cgImage: $0) }
        bmsConfiguration = configuration
        cachedJPEG = nil
    }

    func setPhoneBatteryOverlay(_ image: CGImage?) {
        if image != nil, phoneBatteryOverlay == nil { phoneBatteryShownAt = Date() }
        if image == nil { phoneBatteryShownAt = nil }
        phoneBatteryOverlay = image.map { CIImage(cgImage: $0) }
        cachedJPEG = nil
    }

    func setSpeedingOverlay(_ image: CGImage?) {
        if image != nil, speedingOverlay == nil { speedingShownAt = Date() }
        if image == nil { speedingShownAt = nil }
        speedingOverlay = image.map { CIImage(cgImage: $0) }
        cachedJPEG = nil
    }

    func setRainOverlay(_ image: CGImage?) {
        if image != nil, rainOverlay == nil { rainShownAt = Date() }
        if image == nil { rainShownAt = nil }
        rainOverlay = image.map { CIImage(cgImage: $0) }
        cachedJPEG = nil
    }

    func setModeToastOverlay(_ image: CGImage?) {
        if image != nil, modeToastOverlay == nil { modeToastShownAt = Date() }
        if image == nil { modeToastShownAt = nil }
        modeToastOverlay = image.map { CIImage(cgImage: $0) }
        cachedJPEG = nil
    }

    func jpeg(_ image: CVPixelBuffer, in bounds: CGRect, refresh: Bool) -> Data? {
        if refresh || cachedJPEG == nil || cachedBounds != bounds {
            cachedJPEG = compositor.jpegRepresentation(of: fittedCanvas(image, in: bounds),
                colorSpace: CGColorSpaceCreateDeviceRGB(),
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8])
            cachedBounds = bounds
        }
        return cachedJPEG
    }

    private enum CanvasError: LocalizedError {
        case allocation(CVReturn)
        var errorDescription: String? {
            switch self { case .allocation(let status): "无法分配仪表缩放画面（\(status)）" }
        }
    }

    func fittedImage(_ image: CVPixelBuffer, width: Int, height: Int) throws -> CVPixelBuffer {
        if bmsOverlay == nil, phoneBatteryOverlay == nil, speedingOverlay == nil, rainOverlay == nil, modeToastOverlay == nil, CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height { return image }
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                         [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw CanvasError.allocation(status) }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        compositor.render(fittedCanvas(image, in: bounds), to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
        return buffer
    }

    func fittedCanvas(_ image: CVPixelBuffer, in bounds: CGRect) -> CIImage {
        let source = CIImage(cvPixelBuffer: image)
        let scale = min(bounds.width / source.extent.width, bounds.height / source.extent.height)
        let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let positioned = scaled.transformed(by: CGAffineTransform(
            translationX: (bounds.width - scaled.extent.width) / 2,
            y: (bounds.height - scaled.extent.height) / 2))
        let canvas = positioned.composited(over: CIImage(color: .black)).cropped(to: bounds)
        guard let bmsOverlay else { return compositedPhoneDialog(over: canvas, in: bounds) }
        let overlayWidth = bounds.width * CGFloat(bmsConfiguration.size.widthFraction)
        let factor = overlayWidth / bmsOverlay.extent.width
        let scaledOverlay = bmsOverlay.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        let margin = max(6, bounds.width * 0.007)
        let overlay = scaledOverlay.transformed(by: CGAffineTransform(
            translationX: bmsConfiguration.position.isAtRight ? bounds.maxX - margin - scaledOverlay.extent.width : margin,
            y: bmsConfiguration.position.isAtTop ? bounds.maxY - margin - scaledOverlay.extent.height : margin))
        return compositedPhoneDialog(over: overlay.composited(over: canvas).cropped(to: bounds), in: bounds)
    }

    /// Centers the full-frame alert dialogs over the picture (phone-battery and
    /// speeding share the same position and style). The dialogs are rendered at
    /// 848x480 and scaled to the output bounds; they sit above the BMS card
    /// because they are modal alerts, not status chips. If both fire at once,
    /// the speeding dialog is composited last so it stays visible; the mode
    /// toast is composited after that so a mode switch stays visible.
    private func compositedPhoneDialog(over canvas: CIImage, in bounds: CGRect) -> CIImage {
        var result = canvas
        if let phoneBatteryOverlay {
            result = compositeDialog(phoneBatteryOverlay, over: result, in: bounds, shownAt: phoneBatteryShownAt)
        }
        if let speedingOverlay {
            result = compositeDialog(speedingOverlay, over: result, in: bounds, shownAt: speedingShownAt)
        }
        if let rainOverlay {
            result = compositeDialog(rainOverlay, over: result, in: bounds, shownAt: rainShownAt)
        }
        if let modeToastOverlay {
            result = compositeDialog(modeToastOverlay, over: result, in: bounds, shownAt: modeToastShownAt)
        }
        return result
    }

    /// 入场动效（1.0.37）：出现后 0.35 秒内，卡片从下方 36px 处滑入 + 从 0.90 放大到 1.0 + 淡入，
    /// 缓动 ease-out cubic。卡片中心在对话框坐标系是 (424,130)（Core Image y 朝上，
    /// UIKit 卡片中心 y=350 距顶，对应距底 480-350=130），在 bounds 坐标系乘 factor。
    /// C 设计无全屏遮罩，整张图只有卡片不透明，整体变换只动卡片。
    private func compositeDialog(_ dialog: CIImage, over canvas: CIImage, in bounds: CGRect, shownAt: Date?) -> CIImage {
        let factor = bounds.width / PhoneBatteryDialog.frameSize.width
        let scaled = dialog.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        var positioned = scaled.transformed(by: CGAffineTransform(
            translationX: (bounds.width - scaled.extent.width) / 2 - scaled.extent.minX,
            y: (bounds.height - scaled.extent.height) / 2 - scaled.extent.minY))
        if let shownAt {
            let elapsed = Date().timeIntervalSince(shownAt)
            if elapsed < 0.35 {
                // 缓动用 Double 算，传给 Core Image/CGFloat 的接口时再转 CGFloat。
                let p = max(0, min(1, elapsed / 0.35))
                let e = 1 - pow(1 - p, 3)
                let s = 0.90 + 0.10 * e
                let dy = (1 - e) * 36 * Double(factor)
                let cx = bounds.width / 2
                let cy = 130 * factor
                let t = CGAffineTransform(translationX: -cx, y: -cy)
                    .concatenating(CGAffineTransform(scaleX: CGFloat(s), y: CGFloat(s)))
                    .concatenating(CGAffineTransform(translationX: cx, y: cy - CGFloat(dy)))
                positioned = positioned.transformed(by: t)
                // 淡入：CIImage 没有 applyingAlpha（1.0.37-1.0.40 都死在这行），
                // 用 CIColorMatrix 把 RGBA 四通道同乘 e（预乘图，四通道同乘才是正确的淡入）。
                let a = CGFloat(e)
                positioned = positioned.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: a, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: a, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: a, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: a)
                ])
            }
        }
        return positioned.composited(over: canvas).cropped(to: bounds)
    }
}
