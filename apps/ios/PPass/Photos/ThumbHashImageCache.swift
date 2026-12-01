import Foundation
import PPassCore
import UIKit

/// 将 `ThumbHash` Base64 解码为 `UIImage` 并做内存缓存，供网格与大图查看器复用。
final class ThumbHashImageCache: @unchecked Sendable {
    static let shared = ThumbHashImageCache()

    private let cache = NSCache<NSString, UIImage>()

    init() {
        cache.countLimit = 400
    }

    func image(for base64: String) -> UIImage? {
        let key = base64 as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let decoded = ThumbHashDecoder.decode(base64: base64),
              let uiImage = Self.makeUIImage(from: decoded)
        else { return nil }
        cache.setObject(uiImage, forKey: key)
        return uiImage
    }

    func clear() {
        cache.removeAllObjects()
    }

    static func makeUIImage(from rgba: ThumbHashRGBA) -> UIImage? {
        let width = rgba.width
        let height = rgba.height
        guard width > 0, height > 0, rgba.rgba.count == width * height * 4 else { return nil }
        let data = Data(rgba.rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
        guard let cgImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
