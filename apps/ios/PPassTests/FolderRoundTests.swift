import XCTest
import PPassCore
@testable import PPass

final class FolderRoundTests: XCTestCase {
    private let fm = FileManager.default
    private var dir: URL!
    private var registry: FolderRegistry!
    private var root: URL!
    private var id: String!
    private var source: FolderMediaSource!
    private let logger = NoopLogger()

    override func setUpWithError() throws {
        dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        root = dir.appendingPathComponent("Root", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        registry = FolderRegistry(directory: dir, logger: logger)
        id = try registry.addFolder(at: root, displayName: "Root")
        source = FolderMediaSource(registry: registry, sourceId: id, directory: dir, logger: logger)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: dir) }

    func testCompositeTruncatedPagesReuseEvenShortFolderPage() async throws {
        let second = dir.appendingPathComponent("Root2", isDirectory: true)
        try fm.createDirectory(at: second, withIntermediateDirectories: true)
        let otherId = try registry.addFolder(at: second, displayName: "Root2")
        let other = FolderMediaSource(registry: registry, sourceId: otherId, directory: dir, logger: logger)
        let combined = CompositeMediaSource(library: source, others: [other])
        for url in [root!, second] {
            for n in 0..<3 { try Data([1]).write(to: url.appendingPathComponent("\(n).jpg")) }
        }
        let expected = try await combined.inScope(after: nil, limit: 10).map(\.mediaId)
        var actual = try await combined.inScope(after: nil, limit: 2).map(\.mediaId)
        for url in [root!, second] {
            for n in 0..<3 { try fm.removeItem(at: url.appendingPathComponent("\(n).jpg")) }
            try Data([2]).write(to: url.appendingPathComponent("new.jpg"))
        }
        for _ in 0..<3 { actual += try await combined.inScope(after: actual.last, limit: 2).map(\.mediaId) }
        XCTAssertEqual(actual, expected)
        let next = try await combined.inScope(after: nil, limit: 10).map(\.mediaId)
        XCTAssertEqual(next.count, 2)
        XCTAssertTrue(Set(next).isDisjoint(with: expected))
    }

    func testCancelledEnumerationCannotConfirmAbsenceOrPublishMappings() async throws {
        let old = registry.opaqueId(sourceId: id, relativePath: "old.jpg")
        try Data([1]).write(to: root.appendingPathComponent("new.jpg"))
        let media = source!
        let present = try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await media.existingIds([media.mediaId(opaqueId: old)])
        }.value
        XCTAssertNil(present)
        XCTAssertEqual(registry.record(id: id)?.items, [old: "old.jpg"])
        let next = try await media.inScope(after: nil, limit: 1)
        XCTAssertEqual(next.count, 1)
    }

    func testUnreadableFileIsNotMissingOrSuccessfulScan() async throws {
        let url = root.appendingPathComponent("private.jpg")
        try Data([1]).write(to: url)
        let mediaId = source.mediaId(opaqueId: registry.opaqueId(sourceId: id, relativePath: "private.jpg"))
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        do { _ = try await source.lookup(mediaId); XCTFail("不可读文件不可当成正常详情或已删除") } catch is SourceUnavailable {}
        let presence = try await source.existingIds([mediaId])
        XCTAssertNil(presence)
    }

    func testLookupDetectsAtomicReplacementWithIdenticalVersion() async throws {
        let url = root.appendingPathComponent("same.jpg")
        let fixed = Date(timeIntervalSince1970: 1_700_000_000)
        let mediaId = source.mediaId(opaqueId: registry.opaqueId(sourceId: id, relativePath: "same.jpg"))
        func replace(_ byte: UInt8) async throws -> MediaDetails {
            try Data([byte]).write(to: url, options: .atomic)
            try fm.setAttributes([.modificationDate: fixed], ofItemAtPath: url.path)
            let details = try await source.lookup(mediaId)
            return try XCTUnwrap(details)
        }
        let before = try await replace(1)
        let after = try await replace(2)
        XCTAssertEqual(before.snapshot.sourceVersion, "1700000000000:1")
        XCTAssertEqual(before.snapshot, after.snapshot)
        XCTAssertNotEqual(before.withSize(1), after.withSize(1))
    }

    func testLegacyAndCollisionAcrossRestart() throws {
        let raw = "cafe\u{301}.jpg", nfc = "café.jpg"
        var record = try XCTUnwrap(registry.record(id: id))
        record.items = ["legacy": raw]
        XCTAssertTrue(registry.upsert(record))
        let disk = FolderRegistry(directory: dir, logger: logger)
        XCTAssertTrue(FolderPaths.same(try FolderPaths.normalize(raw), nfc))
        XCTAssertEqual(disk.opaqueId(sourceId: id, relativePath: nfc), "legacy")
        XCTAssertEqual(try disk.reconcile(sourceId: id, observedPaths: [nfc]), [])
        XCTAssertEqual(try disk.reconcile(sourceId: id, observedPaths: [nfc, raw]), [])
        let reloaded = FolderRegistry(directory: dir, logger: logger)
        let a = reloaded.opaqueId(sourceId: id, relativePath: raw)
        let b = reloaded.opaqueId(sourceId: id, relativePath: nfc)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(try reloaded.reconcile(sourceId: id, observedPaths: [raw, nfc]), [])
        XCTAssertEqual(try reloaded.reconcile(sourceId: id, observedPaths: [raw]), [b])
        XCTAssertEqual(reloaded.record(id: id)?.items.count, 2)
    }
}
