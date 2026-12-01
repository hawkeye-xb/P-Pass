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

    func testThumbHashDecoderDecodesValidHashAndRejectsInvalidInput() {
        // 标准 ThumbHash 样本（Evan Wallace 参考向量）
        let validBase64 = "1QcSHQRnh493V4dIh4eXh1h4kJUI"
        let rgba = ThumbHashDecoder.decode(base64: validBase64)
        XCTAssertNotNil(rgba)
        if let rgba {
            XCTAssertGreaterThan(rgba.width, 0)
            XCTAssertGreaterThan(rgba.height, 0)
            XCTAssertEqual(rgba.rgba.count, rgba.width * rgba.height * 4)
        }

        XCTAssertNil(ThumbHashDecoder.decode(base64: "not-valid-base64!!!"))
        XCTAssertNil(ThumbHashDecoder.decode(bytes: [1, 2, 3, 4]))
    }
}
