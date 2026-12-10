import Foundation
import ImageIO
import UIKit

/// 第 3 层防 OOM 分级/区域解码器（`INV-7`，纯 `ImageIO`，零 `PhotoKit` 耦合）。
/// 所有解码在 `autoreleasepool` 与 `kCGImageSourceShouldCache = false` 下执行，绝不把 48MP+ 全尺寸像素常驻全局缓存。
enum OriginalImageDecoder {
    struct ImageDimensions: Equatable, Sendable {
        let pixelWidth: Int
        let pixelHeight: Int
    }

    static let maxDecodeEdgeCap: Int = 4096

    /// 仅读取图像头宽高（按 EXIF 方向矫正），0 像素解码开销。
    static func inspectDimensions(at url: URL) -> ImageDimensions? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options as CFDictionary) as? [CFString: Any],
              let rawW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let rawH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              rawW > 0, rawH > 0
        else {
            return nil
        }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        // EXIF 方向 5..8 含 90° / 270° 旋转，显示宽高对调。
        if orientation >= 5 && orientation <= 8 {
            return ImageDimensions(pixelWidth: rawH, pixelHeight: rawW)
        }
        return ImageDimensions(pixelWidth: rawW, pixelHeight: rawH)
    }

    /// 按屏幕分辨率上限下采样解码当前页静态原图（长边封顶 4096px）。
    static func decodeForDisplay(url: URL, maxPixelSize: Int) -> UIImage? {
        let clampedEdge = max(64, min(maxPixelSize, maxDecodeEdgeCap))
        return autoreleasepool {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
                return nil
            }
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: clampedEdge,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                return nil
            }
            return UIImage(cgImage: cgImage)
        }
    }

    /// 放大态（`Zoom > 1x`）仅按当前可视归一化矩形与视口像素密度裁剪局部高清区域，避免解码整张 48MP 位图。
    static func decodeVisibleRegion(
        url: URL,
        normalizedRect: CGRect,
        targetViewportPixelSize: CGSize
    ) -> UIImage? {
        let clampedRect = normalizedRect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clampedRect.isNull,
              clampedRect.width > 0.005,
              clampedRect.height > 0.005,
              targetViewportPixelSize.width >= 1,
              targetViewportPixelSize.height >= 1
        else {
            return nil
        }

        let dims = inspectDimensions(at: url)
        let fullLongEdge = dims.map { max($0.pixelWidth, $0.pixelHeight) } ?? maxDecodeEdgeCap
        let requiredFullW = targetViewportPixelSize.width / max(clampedRect.width, 0.01)
        let requiredFullH = targetViewportPixelSize.height / max(clampedRect.height, 0.01)
        let desiredEdge = Int(ceil(max(requiredFullW, requiredFullH)))
        let cappedEdge = max(128, min(desiredEdge, min(fullLongEdge, maxDecodeEdgeCap)))

        return autoreleasepool {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
                return nil
            }
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: cappedEdge,
            ]
            guard let scaledCG = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                return nil
            }
            let w = CGFloat(scaledCG.width)
            let h = CGFloat(scaledCG.height)
            let cropRect = CGRect(
                x: floor(clampedRect.minX * w),
                y: floor(clampedRect.minY * h),
                width: max(1, ceil(clampedRect.width * w)),
                height: max(1, ceil(clampedRect.height * h))
            ).intersection(CGRect(x: 0, y: 0, width: w, height: h))
            guard !cropRect.isNull, let cropped = scaledCG.cropping(to: cropRect) else {
                return UIImage(cgImage: scaledCG)
            }
            return UIImage(cgImage: cropped)
        }
    }
}
