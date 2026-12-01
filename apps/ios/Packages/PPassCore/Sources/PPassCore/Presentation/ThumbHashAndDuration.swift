// 视频时长格式化与 ThumbHash 解码（纯 Swift，无 UIKit 依赖，#2175 / #848）。
// ThumbHash 解码严格按 Evan Wallace 官方 ThumbHash 参考实现移植。
import Foundation

/// 视频时长格式化（`m:ss` / `h:mm:ss`）。
public enum VideoDurationFormatter {
    /// 将毫秒格式化为 `m:ss`（不足 1 小时）或 `h:mm:ss`（满 1 小时）；nil 或 <= 0 返回 nil。
    public static func format(durationMs: Int64?) -> String? {
        guard let ms = durationMs, ms > 0 else { return nil }
        let totalSeconds = Int((ms + 500) / 1000)
        let clamped = max(totalSeconds, 1)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let seconds = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// 解码后的 RGBA 像素缓冲（每像素 4 字节，非预乘 RGBA8888）。
public struct ThumbHashRGBA: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let rgba: [UInt8]

    public init(width: Int, height: Int, rgba: [UInt8]) {
        self.width = width
        self.height = height
        self.rgba = rgba
    }
}

/// Evan Wallace ThumbHash 解码器（Base64 或原始字节 → RGBA8888）。
public enum ThumbHashDecoder {
    /// 从 Base64 字符串解码；非法 Base64 或字节过短返回 nil。
    public static func decode(base64: String) -> ThumbHashRGBA? {
        guard let data = Data(base64Encoded: base64) else { return nil }
        return decode(bytes: [UInt8](data))
    }

    /// 按 ThumbHash 规范解码原始字节。
    public static func decode(bytes hash: [UInt8]) -> ThumbHashRGBA? {
        guard hash.count >= 5 else { return nil }

        // Read the constants
        let header24 = UInt32(hash[0]) | (UInt32(hash[1]) << 8) | (UInt32(hash[2]) << 16)
        let header16 = UInt16(hash[3]) | (UInt16(hash[4]) << 8)
        let lDc = Float(header24 & 63) / 63.0
        let pDc = Float((header24 >> 6) & 63) / 31.5 - 1.0
        let qDc = Float((header24 >> 12) & 63) / 31.5 - 1.0
        let lScale = Float((header24 >> 18) & 31) / 31.0
        let hasAlpha = (header24 >> 23) != 0
        let pScale = Float((header16 >> 3) & 63) / 63.0
        let qScale = Float((header16 >> 9) & 63) / 63.0
        let isLandscape = (header16 >> 15) != 0
        let lx = max(3, isLandscape ? (hasAlpha ? 5 : 7) : Int(header16 & 7))
        let ly = max(3, isLandscape ? Int(header16 & 7) : (hasAlpha ? 5 : 7))
        let aDc: Float
        let aScale: Float
        if hasAlpha {
            guard hash.count >= 6 else { return nil }
            aDc = Float(hash[5] & 15) / 15.0
            aScale = Float(hash[5] >> 4) / 15.0
        } else {
            aDc = 1.0
            aScale = 1.0
        }

        // Read the varying factors (boost saturation by 1.25x to compensate for quantization)
        let acStart = hasAlpha ? 6 : 5
        var acIndex = 0
        func decodeChannel(nx: Int, ny: Int, scale: Float) -> [Float] {
            var ac: [Float] = []
            for cy in 0..<ny {
                var cx = cy > 0 ? 0 : 1
                while cx * ny < nx * (ny - cy) {
                    let byteIdx = acStart + (acIndex >> 1)
                    let nibble: UInt8
                    if byteIdx < hash.count {
                        nibble = (hash[byteIdx] >> ((acIndex & 1) << 2)) & 15
                    } else {
                        nibble = 8
                    }
                    ac.append((Float(nibble) / 7.5 - 1.0) * scale)
                    acIndex += 1
                    cx += 1
                }
            }
            return ac
        }
        let lAc = decodeChannel(nx: lx, ny: ly, scale: lScale)
        let pAc = decodeChannel(nx: 3, ny: 3, scale: pScale * 1.25)
        let qAc = decodeChannel(nx: 3, ny: 3, scale: qScale * 1.25)
        let aAc = hasAlpha ? decodeChannel(nx: 5, ny: 5, scale: aScale) : []

        // Decode using the DCT into RGB
        let ratio = approxAspectRatio(hash: hash)
        let w = Int(round(ratio > 1 ? 32.0 : 32.0 * ratio))
        let h = Int(round(ratio > 1 ? 32.0 / ratio : 32.0))
        guard w > 0, h > 0 else { return nil }

        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        var fx = [Float](repeating: 0, count: max(lx, 5))
        var fy = [Float](repeating: 0, count: max(ly, 5))

        for y in 0..<h {
            for x in 0..<w {
                var l = lDc
                var p = pDc
                var q = qDc
                var a = aDc

                // Precompute the coefficients
                for cx in 0..<max(lx, hasAlpha ? 5 : 3) {
                    fx[cx] = cos(Float.pi / Float(w) * (Float(x) + 0.5) * Float(cx))
                }
                for cy in 0..<max(ly, hasAlpha ? 5 : 3) {
                    fy[cy] = cos(Float.pi / Float(h) * (Float(y) + 0.5) * Float(cy))
                }

                // Decode L
                var j = 0
                for cy in 0..<ly {
                    let fy2 = fy[cy] * 2.0
                    var cx = cy > 0 ? 0 : 1
                    while cx * ly < lx * (ly - cy) {
                        l += lAc[j] * fx[cx] * fy2
                        j += 1
                        cx += 1
                    }
                }

                // Decode P and Q
                j = 0
                for cy in 0..<3 {
                    let fy2 = fy[cy] * 2.0
                    var cx = cy > 0 ? 0 : 1
                    while cx < 3 - cy {
                        let f = fx[cx] * fy2
                        p += pAc[j] * f
                        q += qAc[j] * f
                        j += 1
                        cx += 1
                    }
                }

                // Decode A
                if hasAlpha {
                    j = 0
                    for cy in 0..<5 {
                        let fy2 = fy[cy] * 2.0
                        var cx = cy > 0 ? 0 : 1
                        while cx < 5 - cy {
                            a += aAc[j] * fx[cx] * fy2
                            j += 1
                            cx += 1
                        }
                    }
                }

                // Convert to RGB
                let b = l - 2.0 / 3.0 * p
                let r = (3.0 * l - b + q) / 2.0
                let g = r - q

                let idx = (y * w + x) * 4
                rgba[idx] = UInt8(max(0, min(255, Int(round(r * 255.0)))))
                rgba[idx + 1] = UInt8(max(0, min(255, Int(round(g * 255.0)))))
                rgba[idx + 2] = UInt8(max(0, min(255, Int(round(b * 255.0)))))
                rgba[idx + 3] = UInt8(max(0, min(255, Int(round(a * 255.0)))))
            }
        }
        return ThumbHashRGBA(width: w, height: h, rgba: rgba)
    }

    /// 估算宽高比（宽 / 高）。
    public static func approxAspectRatio(hash: [UInt8]) -> Float {
        guard hash.count >= 5 else { return 1.0 }
        let header = hash[3]
        let hasAlpha = (hash[2] & 0x80) != 0
        let isLandscape = (hash[4] & 0x80) != 0
        let lx = isLandscape ? (hasAlpha ? 5 : 7) : Int(header & 7)
        let ly = isLandscape ? Int(header & 7) : (hasAlpha ? 5 : 7)
        guard lx > 0, ly > 0 else { return 1.0 }
        return Float(lx) / Float(ly)
    }
}
