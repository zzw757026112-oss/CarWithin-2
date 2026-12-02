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
    private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
    private var cachedJPEG: Data?
    private var cachedBounds: CGRect?

    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        bmsOverlay = image.map { CIImage(cgImage: $0) }
        bmsConfiguration = configuration
        cachedJPEG = nil
    }

    func setPhoneBatteryOverlay(_ image: CGImage?) {
        phoneBatteryOverlay = image.map { CIImage(cgImage: $0) }
        cachedJPEG = nil
    }

    func setSpeedingOverlay(_ image: CGImage?) {
        speedingOverlay = image.map { CIImage(cgImage: $0) }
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
        if bmsOverlay == nil, phoneBatteryOverlay == nil, speedingOverlay == nil, CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height { return image }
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
    /// the speeding dialog is composited last so it stays visible.
    private func compositedPhoneDialog(over canvas: CIImage, in bounds: CGRect) -> CIImage {
        var result = canvas
        if let phoneBatteryOverlay {
            result = compositeDialog(phoneBatteryOverlay, over: result, in: bounds)
        }
        if let speedingOverlay {
            result = compositeDialog(speedingOverlay, over: result, in: bounds)
        }
        return result
    }

    private func compositeDialog(_ dialog: CIImage, over canvas: CIImage, in bounds: CGRect) -> CIImage {
        let factor = bounds.width / PhoneBatteryDialog.frameSize.width
        let scaled = dialog.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        let positioned = scaled.transformed(by: CGAffineTransform(
            translationX: (bounds.width - scaled.extent.width) / 2 - scaled.extent.minX,
            y: (bounds.height - scaled.extent.height) / 2 - scaled.extent.minY))
        return positioned.composited(over: canvas).cropped(to: bounds)
    }
}
