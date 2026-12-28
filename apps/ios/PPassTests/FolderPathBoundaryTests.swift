import XCTest
import PPassCore
@testable import PPass

final class FolderPathBoundaryTests: XCTestCase {
    func testDirtyAndFailedPagesDiscardOldSnapshot() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = dir.appendingPathComponent("Root", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let registry = FolderRegistry(directory: dir, logger: NoopLogger())
        let id = try registry.addFolder(at: root, displayName: "Root")
        let folder = FolderMediaSource(registry: registry, sourceId: id, directory: dir, logger: NoopLogger())
        let source: MediaSource = CompositeMediaSource(library: folder)
        let file = root.appendingPathComponent("a.jpg")
        try Data([1]).write(to: file)
        let initial = try await source.inScope(after: nil, limit: 1)
        XCTAssertEqual(initial.count, 1)
        try fm.removeItem(at: file)
        source.invalidateFolderScan()
        let refreshed = try await source.inScope(after: "a", limit: 1)
        XCTAssertTrue(refreshed.isEmpty)
        try Data([1]).write(to: file)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        do { _ = try await source.inScope(after: nil, limit: 1); XCTFail("权限丢失不能发布空快照") }
        catch is SourceUnavailable {}
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let rebuilt = try await source.inScope(after: "a", limit: 1)
        XCTAssertEqual(rebuilt.map(\.mediaId), initial.map(\.mediaId))
    }

    func testCanonicalSegmentsAndSymlinkEscape() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = dir.appendingPathComponent("Root", isDirectory: true)
        let other = dir.appendingPathComponent("Root2", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        let file = other.appendingPathComponent("clip.mov")
        try Data([1]).write(to: file)
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: other)
        for candidate in [root, file, link.appendingPathComponent("clip.mov")] {
            XCTAssertThrowsError(try FolderPaths.relative(root: root, item: candidate)) { XCTAssertTrue($0 is FolderSourceError) }
        }
        XCTAssertThrowsError(try FolderPaths.checkedFile(root: root, relativePath: "link/clip.mov"))
        XCTAssertNil(try FolderPaths.checkedFile(root: root, relativePath: "gone.jpg"))
        let alias = dir.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        let sub = root.appendingPathComponent("sub")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        let item = sub.appendingPathComponent("a.mov")
        try Data([1]).write(to: item)
        for base in [alias, root, URL(fileURLWithPath: root.path, isDirectory: false)] {
            XCTAssertEqual(try FolderPaths.relative(root: base, item: item.resolvingSymlinksInPath()), "sub/a.mov")
        }
        XCTAssertEqual(try FolderPaths.relative(root: URL(fileURLWithPath: "/var"), item: URL(fileURLWithPath: "/private/var/mobile/App/Docs/A/clip.mov")), "mobile/App/Docs/A/clip.mov")
        for bad in ["/x", "x/../y", "", "x//y", "x/", "x\u{0}y"] { XCTAssertThrowsError(try FolderPaths.normalize(bad)) }
    }
}
