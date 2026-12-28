// FolderImporter 的合同测试（引用导入 / by_reference / 失败口径 / release 幂等）。
// 用真 NativeProvider（FFI provider 对本地临时目录）+ 本地媒体目录；不需要真机授权。
import XCTest
import PPassCore
@testable import PPass

final class FolderImporterTests: XCTestCase {
    private var dir: URL!
    private var providerDir: URL!
    private var registry: FolderRegistry!
    private var sourceId: String!
    private var root: URL!
    private var native: NativeProvider!
    private var importer: FolderImporter!
    private let logger = OSLogger()

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("folderimport-\(UUID().uuidString)")
        providerDir = dir.appendingPathComponent("blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: providerDir, withIntermediateDirectories: true)
        registry = FolderRegistry(directory: dir, logger: logger)
        root = dir.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        sourceId = try registry.addFolder(at: root, displayName: "library")
        native = try NativeProvider(root: dir, loopback: true, gcIntervalMs: 1_000)
        importer = FolderImporter(registry: registry, sourceId: sourceId, directory: dir, provider: native, logger: logger)
    }

    override func tearDownWithError() throws {
        native?.ffi.shutdown()
        try? FileManager.default.removeItem(at: dir)
    }

    private func put(_ rel: String, content: String) throws {
        let url = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private func mediaId(rel: String) -> String {
        let opaque = registry.opaqueId(sourceId: sourceId, relativePath: rel)
        return "folder:\(sourceId!):\(opaque)"
    }

    private func details(for rel: String) throws -> MediaDetails {
        let url = root.appendingPathComponent(rel)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let modifiedMs = values.contentModificationDate.map { Int64($0.timeIntervalSince1970 * 1000) }
        return MediaDetails(
            snapshot: MediaSnapshot(mediaId: mediaId(rel: rel), sourceVersion: FolderMediaSource.sourceVersion(modifiedAtMs: modifiedMs, sizeBytes: Int64(values.fileSize ?? 0)), bucketId: "folder:\(sourceId!)"),
            fileName: (rel as NSString).lastPathComponent, mimeType: "image/jpeg", sizeBytes: Int64(values.fileSize ?? 0), captureAtMs: modifiedMs ?? 0, folderIdentity: try FolderPaths.identity(of: file))
    }

    private func ownership() -> ImportOwnershipToken {
        ImportOwnershipToken(pairingId: "p1", expectedEpoch: native.ffi.currentRevokeEpoch())
    }

    // 引用导入（>16KiB，越过 provider 的 inline 阈值）：by_reference 必须 = true。
    // 反证：把实现换成会复制的 importFile（返回 by_reference=false）→ 断言红。
    func testLargeFileImportsByReference() async throws {
        let payload = String(repeating: "B", count: 40 * 1024)
        try put("big.jpg", content: payload)
        let details = try details(for: "big.jpg")
        let result = try await importer.importMedia(details, ownership: ownership()) { _ in }
        guard case let .imported(handle, size) = result else { return XCTFail("要 imported") }
        let hash = handle.contentHash
        XCTAssertEqual(size, Int64(payload.utf8.count))
        let present = try native.ffi.hasBlob(hash: hash)
        XCTAssertTrue(present, "内容进了 provider store")
        XCTAssertEqual(hash.count, 64, "BLAKE3 hex")
        let stillThere = try native.ffi.hasBlob(hash: hash)
        XCTAssertTrue(stillThere, "引用导入的内容在 store 里")
    }

    // 崩溃重启后（provider 重建、进程内引用映射清空）同一文件必须仍走引用导入，
    // 不能退化成复制整份文件（占盘 1x）。反证：去掉 provider 启动时对旧 store 的退役，
    // 重启后会按 already_in_store 回退复制，store 里出现 .data 载荷。
    func testRestartImportsSameFileByReferenceAgain() async throws {
        let payload = String(repeating: "R", count: 64 * 1024)
        try put("resume.jpg", content: payload)
        let details = try details(for: "resume.jpg")
        let first = try await importer.importMedia(details, ownership: ownership()) { _ in }
        guard case let .imported(firstHandle, _) = first else { return XCTFail("要 imported") }

        // 模拟进程被杀：不 release，直接关掉 provider，再用同一目录重建。
        native.ffi.shutdown()
        native = try NativeProvider(root: dir, loopback: true)
        importer = FolderImporter(registry: registry, sourceId: sourceId, directory: dir, provider: native, logger: logger)

        let second = try await importer.importMedia(details, ownership: ownership()) { _ in }
        guard case let .imported(secondHandle, _) = second else { return XCTFail("重启后要 imported，不能按单张失败") }
        XCTAssertEqual(secondHandle.contentHash, firstHandle.contentHash, "同一文件同一 hash")
        let data = try storeFiles(extension: "data")
        XCTAssertTrue(data.isEmpty, "重启后不许复制整份文件：\(data)")
    }

    // provider store 里的某类文件。
    private func storeFiles(extension ext: String) throws -> [URL] {
        let root = providerDir.appendingPathComponent("iroh-blobs-provider")
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return []
        }
        return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == ext }
    }

    // 小文件（≤16KiB）：store 预期 inline（fallback=small、by_reference=false）——是 provider 的正确形态，不是「静默复制回退」。
    func testSmallFileAcceptsExpectedInlineFallback() async throws {
        try put("img.jpg", content: "jpeg-bytes-123")
        let details = try details(for: "img.jpg")
        let result = try await importer.importMedia(details, ownership: ownership()) { _ in }
        guard case let .imported(handle, size) = result else { return XCTFail("要 imported") }
        XCTAssertEqual(size, Int64("jpeg-bytes-123".utf8.count))
        let present = try native.ffi.hasBlob(hash: handle.contentHash)
        XCTAssertTrue(present, "内容进了 provider store")
        XCTAssertEqual(handle.contentHash.count, 64, "BLAKE3 hex")
    }

    func testMissingFileReturnsSourceMissing() async throws {
        try put("gone.jpg", content: "x")
        let details = try details(for: "gone.jpg")
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone.jpg"))
        let result = try await importer.importMedia(details, ownership: ownership()) { _ in }
        XCTAssertEqual(result, .sourceMissing)
    }

    func testReplacementAfterLookupWithSameSizeAndTimeDefersBeforeFFI() async throws {
        let path = "recording.mov"
        let url = root.appendingPathComponent(path)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try put(path, content: String(repeating: "A", count: 65536))
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: url.path)
        let source = FolderMediaSource(registry: registry, sourceId: sourceId, directory: dir, logger: logger)
        let lookedUp = try await source.lookup(mediaId(rel: path))
        let old = try XCTUnwrap(lookedUp)
        try put(path, content: String(repeating: "B", count: 65536))
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: url.path)
        let replaced = try await source.lookup(old.snapshot.mediaId)
        let fresh = try XCTUnwrap(replaced)
        XCTAssertEqual(old.snapshot.sourceVersion, fresh.snapshot.sourceVersion)
        XCTAssertNotEqual(old.folderIdentity, fresh.folderIdentity)
        let stale = try await importer.importMedia(old, ownership: ownership()) { _ in }
        XCTAssertEqual(stale, .sourceChanged)
        let result = try await importer.importMedia(fresh, ownership: ownership()) { _ in }
        guard case let .imported(handle, _) = result else { return XCTFail() }
        XCTAssertEqual(handle.importId, 1, "旧 lookup 不得进入 FFI")
        importer.release(handle)
    }

    func testSharedReferenceRejectedOnceAndScopeOwnershipIsExact() async throws {
        let payload = String(repeating: "M", count: 65536)
        try put("a.mov", content: payload)
        try put("b.mov", content: payload)
        let first = try await importer.importMedia(try details(for: "a.mov"), ownership: ownership()) { _ in }
        let rejected = try await importer.importMedia(try details(for: "b.mov"), ownership: ownership()) { _ in }
        XCTAssertEqual(rejected, .referenceRejected)
        let next = try await importer.importMedia(try details(for: "a.mov"), ownership: ownership()) { _ in }
        guard case let .imported(a, _) = first, case let .imported(b, _) = next else { return XCTFail() }
        XCTAssertEqual(b.importId, a.importId + 2, "每次 FFI 调用分配一个 id，拒绝只调用一次")
        let leaseA = try XCTUnwrap(importer.scope(for: a))
        let leaseB = try XCTUnwrap(importer.scope(for: b))
        importer.release(a)
        importer.release(a)
        XCTAssertTrue(leaseA.isClosed)
        XCTAssertFalse(leaseB.isClosed)
        XCTAssertEqual(try native.ffi.heldImportCount(hash: b.contentHash), 1)
        importer.releaseHeld()
        XCTAssertTrue(leaseB.isClosed)
        XCTAssertEqual(try native.ffi.heldImportCount(hash: b.contentHash), 0)
    }

    // 同一内容只导入一次（第二次 import 同一文件返回同一 hash 与独立 importId，隔离释放）。
    func testSameContentImportsToSameHash() async throws {
        try put("a.jpg", content: "shared-bytes")
        try put("b.jpg", content: "shared-bytes")
        let r1 = try await importer.importMedia(try details(for: "a.jpg"), ownership: ownership()) { _ in }
        let r2 = try await importer.importMedia(try details(for: "b.jpg"), ownership: ownership()) { _ in }
        guard case let .imported(h1, _) = r1, case let .imported(h2, _) = r2 else { return XCTFail() }
        XCTAssertEqual(h1.contentHash, h2.contentHash, "同内容同 hash（桌面按内容去重的前提）")
        XCTAssertNotEqual(h1.importId, h2.importId, "同内容不同持有者必须有独立 importId")
        XCTAssertEqual(try native.ffi.heldImportCount(hash: h1.contentHash), 2)
        importer.release(h1)
        XCTAssertEqual(try native.ffi.heldImportCount(hash: h1.contentHash), 1, "释放 h1 不得误清 h2")
        importer.release(h2)
        XCTAssertEqual(try native.ffi.heldImportCount(hash: h1.contentHash), 0)
    }

    // TC-CORE-009 反证：原生导入已成功入表但 FolderImporter 拒收回退时，必须立即精确释放本次 importId，
    // 且同 hash 另一个活跃持有者仍可正常供数读取。
    func testRejectedFallbackReleasesNativeHandleWithoutTouchingOtherHolder() async throws {
        // 小文件（<= INLINE_MAX_BYTES）每次原生导入都会稳定返回 byReference=false, fallback="small"；
        // 既真实入表分配独立 importId，又能在严格 importer 拒收回退后验证每次失败均精确释放自身句柄。
        let payload = "small-payload-for-rejected-fallback-guard-test"
        try put("holder-a.jpg", content: payload)
        try put("holder-b.jpg", content: payload)

        // 先由默认 importer（接受 small）成功导入 holder-a.jpg，建立同 hash 的另一活跃持有者
        let rA = try await importer.importMedia(try details(for: "holder-a.jpg"), ownership: ownership()) { _ in }
        guard case let .imported(handleA, _) = rA else { return XCTFail("holder A must import") }
        XCTAssertEqual(try native.ffi.heldImportCount(hash: handleA.contentHash), 1)

        // 第二个严格导入器拒收全部回退（acceptedFallbacks 为空）：原生 importMedia 成功入表后
        // FolderImporter 拒收；同段释放兜底必须将每次失败的 importId 精确释放归零，不泄漏、不误伤 holderA。
        let strictImporter = FolderImporter(
            registry: registry,
            sourceId: sourceId,
            directory: dir,
            provider: native,
            logger: logger,
            acceptedFallbacks: []
        )
        let rejected = try await strictImporter.importMedia(try details(for: "holder-b.jpg"), ownership: ownership()) { _ in }
        XCTAssertEqual(rejected, .referenceRejected)

        // 关键断言：被拒收的本次引用已归零（计数回落为 1 而非泄漏为 2/3），且 holder A 仍可正常供数！
        XCTAssertEqual(
            try native.ffi.heldImportCount(hash: handleA.contentHash),
            1,
            "FolderImporter 回退拒收时必须立刻精确释放本次原生句柄，且不得误伤同 hash 的其他持有者"
        )
        let res = native.ffi.beginServeReservation()
        let served = try native.ffi.serveLeased(
            hash: handleA.contentHash,
            importId: handleA.importId,
            expectedEpoch: handleA.revokeEpoch,
            reservationId: res
        )
        XCTAssertFalse(served.ticket.isEmpty)
        importer.release(handleA)
        XCTAssertEqual(try native.ffi.heldImportCount(hash: handleA.contentHash), 0)
    }

    // release 幂等、不抛；GC 收敛后 store 不再持有（BLOB-03）。
    func testReleaseIsIdempotentAndGcConverges() async throws {
        try put("r.jpg", content: "release-me")
        let r = try await importer.importMedia(try details(for: "r.jpg"), ownership: ownership()) { _ in }
        guard case let .imported(handle, _) = r else { return XCTFail() }
        importer.release(handle)
        importer.release(handle)
        let deadline = Date().addingTimeInterval(70)
        var gone = false
        while Date() < deadline {
            if !(try native.ffi.hasBlob(hash: handle.contentHash)) { gone = true; break }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
        XCTAssertTrue(gone, "release 后 GC 收敛，store 不再持有")
    }

    // 映射里没有的 opaque → .sourceMissing（照片库还列着、原图读不到的同一口径）。
    func testUnknownOpaqueReturnsSourceMissing() async throws {
        let details = MediaDetails(
            snapshot: MediaSnapshot(mediaId: "folder:\(sourceId!):no-such-opaque", sourceVersion: "1:1", bucketId: "folder:\(sourceId!)"),
            fileName: "x.jpg", mimeType: "image/jpeg", sizeBytes: 1, captureAtMs: 0)
        let result = try await importer.importMedia(details, ownership: ownership()) { _ in }
        XCTAssertEqual(result, .sourceMissing)
    }

    // 持久化边界：损坏的映射（含 .. 的路径）不导入（拒绝，返回 sourceMissing 而不是打开根外文件）。
    func testUnsafeStoredPathIsNotImported() async throws {
        try put("evil.jpg", content: "evil")
        let details = try details(for: "evil.jpg")
        let opaque = FolderMediaSource.opaqueId(of: details.snapshot.mediaId, sourceId: sourceId)!
        var tampered = registry.record(id: sourceId)!
        tampered.items[opaque] = "../outside.jpg"
        registry.upsert(tampered)
        XCTAssertNil(registry.relativePath(sourceId: sourceId, opaqueId: opaque), "越界路径拿不出来")
        let result = try await importer.importMedia(details, ownership: ownership()) { _ in }
        XCTAssertEqual(result, .sourceMissing, "越界路径拒绝，不导入")
    }

    // 非 folder 前缀的 mediaId → 确定性拒绝（Composite 分发的前提是前缀严格匹配）。
    func testForeignMediaIdIsRejected() async throws {
        let details = MediaDetails(
            snapshot: MediaSnapshot(mediaId: "photo:abc", sourceVersion: "1:1", bucketId: "b"),
            fileName: "x.jpg", mimeType: "image/jpeg", sizeBytes: 1, captureAtMs: 0)
        let result = try await importer.importMedia(details, ownership: ownership()) { _ in }
        XCTAssertEqual(result, .referenceRejected)
    }
}
