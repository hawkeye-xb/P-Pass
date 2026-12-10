// 「保存到相册」去重记录与旧 UserDefaults 键清理测试。
import Foundation
import XCTest
@testable import PPassCore

final class SavedToGalleryStoreTests: XCTestCase {
    func testRoundTripAndOverwrite() throws {
        let tmp = TempDir()
        let store = SavedToGalleryStore(directory: tmp.url)
        XCTAssertNil(store.localIdentifier(for: "h1"))
        XCTAssertNil(store.entry(for: "h1"))
        try store.remember(hash: "H1", localIdentifier: "L1", savedAtEpochMs: 1_000)
        try store.remember(hash: "h2", localIdentifier: "L2", savedAtEpochMs: 2_000)
        try store.remember(hash: "h3", localIdentifier: "L3")
        XCTAssertEqual(SavedToGalleryStore(directory: tmp.url).localIdentifier(for: "h1"), "L1")
        XCTAssertEqual(SavedToGalleryStore(directory: tmp.url).localIdentifier(for: "H1"), "L1")
        XCTAssertEqual(store.entry(for: "H1"), SavedToGalleryEntry(localIdentifier: "L1", savedAtEpochMs: 1_000))
        XCTAssertEqual(store.localIdentifier(for: "h2"), "L2")
        XCTAssertNotNil(store.entry(for: "h3")?.savedAtEpochMs)
        let entries = store.allEntries()
        XCTAssertEqual(Set(entries.keys), ["h1", "h2", "h3"])
        XCTAssertEqual(entries["h1"], SavedToGalleryEntry(localIdentifier: "L1", savedAtEpochMs: 1_000))
        XCTAssertEqual(entries["h2"], SavedToGalleryEntry(localIdentifier: "L2", savedAtEpochMs: 2_000))
        XCTAssertEqual(entries["h3"]?.localIdentifier, "L3")

        XCTAssertTrue(try store.remove(hash: "H1"))
        XCTAssertFalse(try store.remove(hash: "H1"))
        XCTAssertNil(store.localIdentifier(for: "h1"))
        XCTAssertNil(store.entry(for: "h1"))
        XCTAssertEqual(try store.remove(hashes: ["H2", "missing"]), 1)
        XCTAssertEqual(store.allEntries().mapValues(\.localIdentifier), ["h3": "L3"])
    }

    func testLegacyStringMapDecodesAlongsideStructuredEntries() throws {
        let tmp = TempDir()
        let fileURL = tmp.url.appendingPathComponent(SavedToGalleryStore.fileName)
        let legacyJSON = #"{"H_LEGACY": "L_OLD"}"#
        try Data(legacyJSON.utf8).write(to: fileURL)

        let store = SavedToGalleryStore(directory: tmp.url)
        XCTAssertEqual(store.entry(for: "h_legacy"), SavedToGalleryEntry(localIdentifier: "L_OLD", savedAtEpochMs: nil))
        XCTAssertEqual(store.localIdentifier(for: "H_LEGACY"), "L_OLD")

        try store.remember(hash: "H_NEW", localIdentifier: "L_NEW", savedAtEpochMs: 1_733_800_000_000)
        let all = store.allEntries()
        XCTAssertEqual(all["h_legacy"], SavedToGalleryEntry(localIdentifier: "L_OLD", savedAtEpochMs: nil))
        XCTAssertEqual(all["h_new"], SavedToGalleryEntry(localIdentifier: "L_NEW", savedAtEpochMs: 1_733_800_000_000))

        // 验证同文件混排旧 string 与新 structured 对象时解码与批量 remove 均正常
        let mixedJSON = #"""
        {
          "h_raw_legacy": "L_MIXED_OLD",
          "h_raw_struct": {"localIdentifier": "L_MIXED_NEW", "savedAtEpochMs": 1733800005000}
        }
        """#
        try Data(mixedJSON.utf8).write(to: fileURL)
        let mixedEntries = store.allEntries()
        XCTAssertEqual(mixedEntries["h_raw_legacy"], SavedToGalleryEntry(localIdentifier: "L_MIXED_OLD", savedAtEpochMs: nil))
        XCTAssertEqual(mixedEntries["h_raw_struct"], SavedToGalleryEntry(localIdentifier: "L_MIXED_NEW", savedAtEpochMs: 1_733_800_005_000))
        XCTAssertEqual(try store.remove(hashes: ["H_RAW_LEGACY", "unknown"]), 1)
        XCTAssertEqual(store.allEntries(), ["h_raw_struct": SavedToGalleryEntry(localIdentifier: "L_MIXED_NEW", savedAtEpochMs: 1_733_800_005_000)])
    }

    func testTheFileLivesInsideTheStorageRootWhichIsExcludedFromBackup() throws {
        let tmp = TempDir()
        let root = try StorageRoot.resolve(appPrivateDirectory: tmp.url, logger: NoopLogger())
        try SavedToGalleryStore(directory: root.url).remember(hash: "h", localIdentifier: "L")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.url.appendingPathComponent(SavedToGalleryStore.fileName).path))
        XCTAssertEqual(try root.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testLegacyUserDefaultsKeyIsRemoved() {
        let suite = "saved-to-gallery-legacy-test"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["h": "L"], forKey: SavedToGalleryStore.legacyDefaultsKey)
        SavedToGalleryStore.removeLegacyDefaults(defaults)
        XCTAssertNil(defaults.object(forKey: SavedToGalleryStore.legacyDefaultsKey))
    }

    func testRemoveIfMatchingDeletesOnlyWhenIdentifierMatches() throws {
        let tmp = TempDir()
        let store = SavedToGalleryStore(directory: tmp.url)
        let hash = String(repeating: "ab", count: 32)
        try store.remember(hash: hash, localIdentifier: "id_v1")

        XCTAssertFalse(try store.removeIfMatching(hash: hash, expectedLocalIdentifier: "id_other"))
        XCTAssertEqual(store.localIdentifier(for: hash), "id_v1", "标识不匹配时绝不可误删磁盘记录")

        XCTAssertTrue(try store.removeIfMatching(hash: hash.uppercased(), expectedLocalIdentifier: "id_v1"))
        XCTAssertNil(store.entry(for: hash), "标识精确匹配时应原子删除")

        XCTAssertFalse(try store.removeIfMatching(hash: hash, expectedLocalIdentifier: "id_v1"))
    }
}
