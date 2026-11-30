import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// 电脑缩略图校验：先验 JPEG 魔数，再用 `CGImageSource` 只读文件头尺寸（≤1024）后才解码。
enum DesktopThumb {
    static let maxEdge = 1024

    enum Rejection: Error, Equatable, CustomStringConvertible {
        case notJpeg, unreadable, tooLarge(width: Int, height: Int)
        var description: String {
            switch self {
            case .notJpeg: return "not JPEG"
            case .unreadable: return "unreadable header"
            case let .tooLarge(w, h): return "too large \(w)x\(h)"
            }
        }
    }

    /// JPEG 文件以 SOI（FF D8）开头，紧跟一个标记段（FF xx）。
    static func hasJpegMagic(_ data: Data) -> Bool {
        data.count >= 3 && data.prefix(3).elementsEqual([0xFF, 0xD8, 0xFF])
    }

    /// 纯判定：魔数 + 文件头里读出的类型与宽高。
    static func judge(magicOk: Bool, typeIdentifier: String?, width: Int, height: Int) -> Rejection? {
        if !magicOk || (typeIdentifier != nil && typeIdentifier != UTType.jpeg.identifier) { return .notJpeg }
        if width <= 0 || height <= 0 { return .unreadable }
        if width > maxEdge || height > maxEdge { return .tooLarge(width: width, height: height) }
        return nil
    }

    static func decode(_ data: Data) throws -> UIImage {
        guard hasJpegMagic(data) else { throw Rejection.notJpeg } // 魔数不对，连文件头都不交给解码器
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { throw Rejection.unreadable }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any]
        let width = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        if let rejection = judge(magicOk: true, typeIdentifier: CGImageSourceGetType(source) as String?, width: width, height: height) {
            throw rejection
        }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Rejection.unreadable }
        return UIImage(cgImage: image)
    }
}
