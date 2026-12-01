import Foundation
import XCTest
@testable import PPassCore

final class ThumbHashAndDurationTests: XCTestCase {
    func testVideoDurationFormatterFormatsMinutesAndHours() {
        XCTAssertNil(VideoDurationFormatter.format(durationMs: nil))
        XCTAssertNil(VideoDurationFormatter.format(durationMs: 0))
        XCTAssertNil(VideoDurationFormatter.format(durationMs: -100))
        XCTAssertEqual(VideoDurationFormatter.format(durationMs: 400), "0:01")
        XCTAssertEqual(VideoDurationFormatter.format(durationMs: 1_000), "0:01")
        XCTAssertEqual(VideoDurationFormatter.format(durationMs: 9_400), "0:09")
        XCTAssertEqual(VideoDurationFormatter.format(durationMs: 9_600), "0:10")
        XCTAssertEqual(VideoDurationFormatter.format(durationMs: 65_000), "1:05")
        XCTAssertEqual(VideoDurationFormatter.format(durationMs: 3_661_000), "1:01:01")
    }

    func testThumbHashDecoderDecodesValidHashAndVerifiesRGBChannels() {
        // 标准 ThumbHash 样本（Evan Wallace 参考向量）
        let validBase64 = "1QcSHQRnh493V4dIh4eXh1h4kJUI"
        let rgba = ThumbHashDecoder.decode(base64: validBase64)
        XCTAssertNotNil(rgba)
        if let rgba {
            XCTAssertGreaterThan(rgba.width, 0)
            XCTAssertGreaterThan(rgba.height, 0)
            XCTAssertEqual(rgba.rgba.count, rgba.width * rgba.height * 4)
        }

        // 像素级通道验证：构造零 AC 纯红 ThumbHash（l=21, p=47, q=63, lScale=pScale=qScale=0）
        let redHeader24: UInt32 = 21 | (47 << 6) | (63 << 12)
        let redBytes: [UInt8] = [
            UInt8(redHeader24 & 0xFF),
            UInt8((redHeader24 >> 8) & 0xFF),
            UInt8((redHeader24 >> 16) & 0xFF),
            3, 0,
        ]
        let red = ThumbHashDecoder.decode(bytes: redBytes)
        XCTAssertNotNil(red)
        if let red {
            XCTAssertGreaterThanOrEqual(red.rgba[0], 245, "R 通道应接近 255")
            XCTAssertLessThanOrEqual(red.rgba[1], 10, "G 通道应接近 0")
            XCTAssertLessThanOrEqual(red.rgba[2], 10, "B 通道应接近 0")
            XCTAssertEqual(red.rgba[3], 255, "无 alpha 时 A 通道应为 255")
        }

        // 像素级通道验证：构造零 AC 纯蓝 ThumbHash（l=21, p=0, q=32, lScale=pScale=qScale=0）
        let blueHeader24: UInt32 = 21 | (0 << 6) | (32 << 12)
        let blueBytes: [UInt8] = [
            UInt8(blueHeader24 & 0xFF),
            UInt8((blueHeader24 >> 8) & 0xFF),
            UInt8((blueHeader24 >> 16) & 0xFF),
            3, 0,
        ]
        let blue = ThumbHashDecoder.decode(bytes: blueBytes)
        XCTAssertNotNil(blue)
        if let blue {
            XCTAssertLessThanOrEqual(blue.rgba[0], 10, "R 通道应接近 0")
            XCTAssertLessThanOrEqual(blue.rgba[1], 10, "G 通道应接近 0")
            XCTAssertGreaterThanOrEqual(blue.rgba[2], 245, "B 通道应接近 255")
            XCTAssertEqual(blue.rgba[3], 255)
        }

        XCTAssertNil(ThumbHashDecoder.decode(base64: "not-valid-base64!!!"))
        XCTAssertNil(ThumbHashDecoder.decode(bytes: [1, 2, 3, 4]))
    }
}
