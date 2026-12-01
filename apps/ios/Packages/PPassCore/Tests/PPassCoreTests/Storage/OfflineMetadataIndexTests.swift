import Foundation
import XCTest
@testable import PPassCore

final class OfflineMetadataIndexTests: XCTestCase {
    func testUpsertAndListAssetsOrderedByTakenAtDesc() throws {
        let tmp = TempDir()
        let index = try OfflineMetadataIndex(directory: tmp.url)
        let h1 = String(repeating: "11", count: 32)
        let h2 = String(repeating: "22", count: 32)

        try index.upsertAssets([
            OfflineAssetRecord(hash: h1, takenAt: 100, mediaType: "photo", width: 4032, height: 3024, bytes: 1_500_000, thumbhash: "AQIDBA==", srcDevice: "dev-a"),
            OfflineAssetRecord(hash: h2, takenAt: 200, mediaType: "video", width: 1920, height: 1080, bytes: 8_000_000, durationMs: 65_000, thumbhash: "BwgJCg==", srcDevice: "dev-b"),
        ])

        let list = try index.listAssets()
        XCTAssertEqual(list.count, 2)
        XCTAssertEqual(list[0].hash, h2)
        XCTAssertEqual(list[0].durationMs, 65_000)
        XCTAssertEqual(list[0].thumbhash, "BwgJCg==")
        XCTAssertEqual(list[1].hash, h1)
        XCTAssertEqual(list[1].srcDevice, "dev-a")

        // 更新已有记录时，nil 字段不覆盖既有非空值
        try index.upsertAssets([
            OfflineAssetRecord(hash: h2, takenAt: 200, mediaType: "video", width: 1920, height: 1080, bytes: 8_000_000, durationMs: nil, thumbhash: nil, srcDevice: nil),
        ])
        let updated = try index.listAssets()
        XCTAssertEqual(updated[0].durationMs, 65_000)
        XCTAssertEqual(updated[0].thumbhash, "BwgJCg==")
    }

    func testAlbumSnapshotsRoundTripAndReplace() throws {
        let tmp = TempDir()
        let index = try OfflineMetadataIndex(directory: tmp.url)

        try index.replaceAlbums([
            OfflineAlbumSnapshot(albumId: "alb-1", name: "Trip", rev: 3, coverHash: String(repeating: "ab", count: 32), itemCount: 12, updatedAt: 500),
            OfflineAlbumSnapshot(albumId: "alb-2", name: "Family", rev: 3, coverHash: nil, itemCount: 4, updatedAt: 600),
        ], rev: 3)

        XCTAssertEqual(try index.albumsRev(), 3)
        let albums = try index.listAlbums()
        XCTAssertEqual(albums.map(\.albumId), ["alb-2", "alb-1"])
        XCTAssertEqual(albums[1].itemCount, 12)
    }
}
