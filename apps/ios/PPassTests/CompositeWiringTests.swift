// LiveBackend 装配的 wiring 测试——统一经 Composite、
// 按全部 folderSources 装配多来源、folder:<sourceId> 按 mediaId 里的 sourceId 精确路由、folder 与相册统一范围和时间过滤。
// 用装配函数本体核对：LiveBackend 引擎拿到的 media / importer / inScope 就是 assembleMedia / engineInScope 的产物，
// 不构造 LiveBackend（要真钥匙串 / 控制面）；装配件用与 FolderImporterTests 相同的本地临时目录 + 真 NativeProvider。
import XCTest
import PPassCore
@testable import PPass

final class CompositeWiringTests: XCTestCase {
    private var dir: URL!
    private var registry: FolderRegistry!
    private var native: NativeProvider!
    private let logger = OSLogger()

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("wiring-\(UUID().uuidString)")
        registry = FolderRegistry(directory: dir, logger: logger)
        native = try NativeProvider(root: dir, loopback: true)
    }

    override func tearDownWithError() throws {
        native?.ffi.shutdown()
        try? FileManager.default.removeItem(at: dir)
    }

    /// 登记一个真实目录（含一个文件），返回 sourceId。
    private func addFolder(_ name: String, file: String = "a.jpg") throws -> String {
        let root = dir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "data".write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        return try registry.addFolder(at: root, displayName: name)
    }

    /// 与 LiveBackend.init 同一装配路径：photoSource 用假源（不碰 PhotoKit），其余全是真装配产物。
    private func assemble(folderSources: [FolderRecord]) throws -> (media: MediaSource, importer: MediaImporter) {
        let photo = WiringFakeSource()
        photo.photos = [MediaSnapshot(mediaId: "photo:x", sourceVersion: "1", bucketId: "b")]
        return try LiveBackend.assembleMedia(folderSources: folderSources, registry: registry, directory: dir,
                                             photoSource: photo, photoImporter: WiringFakeImporter(),
                                             provider: native!, logger: logger)
    }

    // 统一经 Composite：无登记目录也是 Composite 装配（不是裸 PhotoMediaSource）。
    // 反证：装配回退成「空目录直接返回 PhotoMediaSource」→ 断言红。
    func testAssemblyWithoutFolderSourcesStillUsesComposite() throws {
        let assembled = try assemble(folderSources: [])
        XCTAssertTrue(assembled.media is CompositeMediaSource, "无目录也要经 Composite（不另做实施分支）")
        XCTAssertTrue(assembled.importer is CompositeImporter, "无目录也要经 CompositeImporter")
    }

    // 无目录分支行为与直接装配一致：photo id 走 library；folder id 查不到（不误路由到 PhotoKit）。
    func testAssemblyWithoutFolderSourcesBehavesLikeLibrary() async throws {
        let assembled = try assemble(folderSources: [])
        let p = try await assembled.media.lookup("photo:x")
        XCTAssertEqual(p?.snapshot.mediaId, "photo:x", "photo id 路由到 library")
        let f = try await assembled.media.lookup("folder:s:x")
        XCTAssertNil(f, "没有目录来源时 folder id 查不到（不被误路由到 PhotoKit）")
        let batch = try await assembled.media.inScope(after: nil, limit: 10)
        XCTAssertEqual(batch.map(\.mediaId), ["photo:x"], "单源经 Composite 与直接装配结果一致")
    }

    // 有登记目录 = 按全部 folderSources 逐个装配；folder:<sourceId> 按 mediaId 里的 sourceId 精确路由。
    // 反证：只装第一个来源（folderSources[0]）或全部 folder id 路由到 others.first → 第二个来源的 id 查不到 → 红。
    func testAssemblyRoutesEveryFolderSourceBySourceId() async throws {
        let s1 = try addFolder("lib-one")
        let s2 = try addFolder("lib-two")
        let assembled = try assemble(folderSources: registry.allRecords())
        let batch = try await assembled.media.inScope(after: nil, limit: 10)
        let ids = batch.map(\.mediaId)
        let id1 = try XCTUnwrap(ids.first { $0.hasPrefix("folder:\(s1):") }, "来源 1 的 id 要出现在装配扫描里")
        let id2 = try XCTUnwrap(ids.first { $0.hasPrefix("folder:\(s2):") }, "来源 2 的 id 要出现在装配扫描里（全部来源都装配）")
        // 精确路由：id 只会被自己的来源答出（目录来源对别人前缀的 id 返回 nil），bucketId 带自己的 sourceId。
        let d1 = try await assembled.media.lookup(id1)
        XCTAssertEqual(ScopeKey.decode(try XCTUnwrap(d1).snapshot.bucketId).albums, ["folder:\(s1)"], "folder:\(s1) 的 id 要路由到来源 1")
        let d2 = try await assembled.media.lookup(id2)
        XCTAssertEqual(ScopeKey.decode(try XCTUnwrap(d2).snapshot.bucketId).albums, ["folder:\(s2)"], "folder:\(s2) 的 id 要路由到来源 2")
        // 装配里没有的 sourceId：路由不到（不误落 library，也不误落到别的目录来源）。
        let unknown = try await assembled.media.lookup("folder:gone:z")
        XCTAssertNil(unknown)
    }

    // inScope（装配注入三处之一）：folder 与 PhotoKit 共用选中来源和拍摄时间判定。
    // 反证：恢复 folder: 豁免 → selected=[] 仍返回 true；去掉时间判定 → old 仍返回 true。
    func testEngineInScopeAppliesSelectionAndCaptureTimeForFolder() {
        let folder = "folder:source-a"
        let current = ScopeKey.encode(albums: [folder], capturedAtMs: 124)
        let old = ScopeKey.encode(albums: [folder], capturedAtMs: 122)
        XCTAssertTrue(LiveBackend.engineInScope(current, selected: [folder], since: .since(ms: 123)))
        XCTAssertFalse(LiveBackend.engineInScope(folder, selected: [], since: .all), "旧格式 folder 键也不能绕过取消勾选")
        XCTAssertFalse(LiveBackend.engineInScope(current, selected: [], since: .all), "取消勾选文件夹后不在范围内")
        XCTAssertFalse(LiveBackend.engineInScope(old, selected: [folder], since: .since(ms: 123)), "文件夹同样按拍摄时间过滤")
        XCTAssertFalse(LiveBackend.engineInScope("album-x", selected: [], since: .all), "PhotoKit 未选中的相册不在范围内")
        XCTAssertTrue(LiveBackend.engineInScope("album-x", selected: ["album-x"], since: .all), "PhotoKit 选中的相册在范围内")
    }

    // 引擎 selected 与目录源使用同一份有效范围：旧版目录并入，pendingScope 和新版明确取消都排除。
    // 反证：只把 savedScope 原值传给引擎 → legacy 不在 selected，ScopeKey.inScope 判 false。
    func testEngineSelectedScopeIncludesLegacyFoldersButNotPendingOrUnchecked() throws {
        let legacy = try addFolder("legacy")
        let pending = try addFolder("pending")
        var pendingRecord = try XCTUnwrap(registry.record(id: pending))
        pendingRecord.status = FolderMediaSource.pendingScopeStatus
        XCTAssertTrue(registry.upsert(pendingRecord))

        let legacyScope = LiveBackend.engineSelectedScope(saved: ["album"], known: ["album"], records: registry.allRecords())
        XCTAssertTrue(legacyScope.contains("folder:\(legacy)"), "只保存过相册范围的旧版目录仍并入")
        XCTAssertFalse(legacyScope.contains("folder:\(pending)"), "待保存目录不能提前并入")
        XCTAssertEqual(LiveBackend.activeFolderCount(records: registry.allRecords()), 1, "有效范围计数排除 pendingScope")
        let key = ScopeKey.encode(albums: ["folder:\(legacy)"], capturedAtMs: 123)
        XCTAssertTrue(LiveBackend.engineInScope(key, selected: legacyScope, since: .all), "引擎不会再跳过旧版目录")

        let neverSaved = LiveBackend.engineSelectedScope(saved: nil, known: [], records: registry.allRecords())
        XCTAssertTrue(neverSaved.contains("folder:\(legacy)"), "savedScope=nil 的旧目录也保持备份")

        let unchecked = LiveBackend.engineSelectedScope(saved: [], known: ["folder:\(legacy)"], records: registry.allRecords())
        XCTAssertFalse(unchecked.contains("folder:\(legacy)"), "新版明确取消后不再并入")
    }

    // release 广播经 Composite 走到全部导入器且幂等（装配口径：广播，不按 hash 推断来源）。
    func testWiringReleaseReachesAllImporters() {
        let photo = WiringFakeImporter()
        let folder = WiringFakeImporter()
        let composite = CompositeImporter(library: photo, others: [folder])
        let handle = ImportHandle(contentHash: "hash-x", importId: 1, revokeEpoch: 0)
        composite.release(handle)
        composite.release(handle)
        XCTAssertEqual(photo.released.get(), ["hash-x", "hash-x"], "广播且幂等：两次调用两次送达")
        XCTAssertEqual(folder.released.get(), ["hash-x", "hash-x"], "广播且幂等：两次调用两次送达")
    }

    // MARK: 运行时目录集合替换（设置页添加 / 移除 / 重新授权后进引擎的唯一出口）

    // 添加：替换后新来源的媒体在 Composite 扫描里出现。
    // 反证：replaceFolderSources 改成 no-op（集合固定在 init）→ inScope 扫不到 → 红。
    func testReplaceFolderSourcesMakesNewSourceDiscoverable() async throws {
        let assembled = try assemble(folderSources: [])
        let id = try addFolder("late-added")
        let media = try XCTUnwrap(assembled.media as? CompositeMediaSource, "装配产物是 Composite")
        media.replaceFolderSources([FolderMediaSource(registry: registry, sourceId: id, directory: dir, logger: logger)])
        let batch = try await assembled.media.inScope(after: nil, limit: 10)
        XCTAssertNotNil(batch.first(where: { $0.mediaId.hasPrefix("folder:\(id):") }), "替换后新目录的媒体要能被发现")
    }

    // 移除：替换后旧来源不再被发现、id 不被认领。
    // 反证：替换后仍保留旧来源 → 第一条红；误路由到 library → 第二条红。
    func testReplaceFolderSourcesDropsRemovedSource() async throws {
        let s1 = try addFolder("removed-later")
        let assembled = try assemble(folderSources: registry.allRecords())
        let media = try XCTUnwrap(assembled.media as? CompositeMediaSource)
        media.replaceFolderSources([])
        let batch = try await assembled.media.inScope(after: nil, limit: 10)
        XCTAssertFalse(batch.contains { $0.mediaId.hasPrefix("folder:\(s1):") }, "移除后不再发现")
        let routed = try await assembled.media.lookup("folder:\(s1):x")
        XCTAssertNil(routed, "移除后 id 不被认领（缺席口径）")
    }

    // 导入侧同步替换：folder id 按新集合分发；集合里没有 → 装配错误直接暴露（不静默吞掉）。
    // 反证：只替换 media 不替换 importer（或 importer 忽略替换）→ folder id 仍被旧集合认领 → 红。
    func testReplaceFolderSourcesUpdatesImporterRouting() async throws {
        let s1 = try addFolder("importer-removed")
        let assembled = try assemble(folderSources: registry.allRecords())
        let importer = try XCTUnwrap(assembled.importer as? CompositeImporter, "装配产物是 CompositeImporter")
        importer.replaceFolderSources([])
        let details = MediaDetails(snapshot: MediaSnapshot(mediaId: "folder:\(s1):opaque", sourceVersion: "1", bucketId: "folder:\(s1)"),
                                   fileName: "f.jpg", mimeType: "image/jpeg", sizeBytes: 1, captureAtMs: 0)
        do {
            _ = try await assembled.importer.importMedia(details, ownership: ImportOwnershipToken(pairingId: "p1", expectedEpoch: 0), onFetch: { _ in })
            XCTFail("移除后 folder id 要暴露装配错误，不被旧集合认领")
        } catch is FolderMediaMissing {
            // 期望
        } catch {
            XCTFail("错误类型不对：\(type(of: error))")
        }
    }

    // SourceUnavailable 从装配产物穿透：整条 Flow 等待的口径（引擎侧由 SourceUnavailableEngineTests 覆盖）。
    // 触发用 异常口径第一行「书签不存在、损坏」：确定性，不依赖模拟器对已删目标的解析行为。
    // 反证：装配层把它吞成 nil / 空集 → 引擎按「没有待办」结束而不是等待 → 红。
    func testWiringSourceUnavailablePassesThrough() async throws {
        let s = try addFolder("gone")
        var record = try XCTUnwrap(registry.record(id: s), "登记的来源要能读到")
        record.bookmark = Data("not-a-bookmark".utf8)
        registry.upsert(record)
        let assembled = try assemble(folderSources: registry.allRecords())
        do {
            _ = try await assembled.media.inScope(after: nil, limit: 10)
            XCTFail("SourceUnavailable 要穿透")
        } catch is SourceUnavailable {
            // 期望
        } catch {
            XCTFail("错误类型不对：\(type(of: error))")
        }
    }
}

/// 测试用的锁盒子（LockedBox 是 PPassCore internal，App 测试 target 复制一份最小实现）。
private final class WiringBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func update<R>(_ f: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return f(&value) }
}

/// CompositeWiringTests 的最小假源（PhotoKit 侧不进本测试；目录来源走真 FolderMediaSource）。
private final class WiringFakeSource: MediaSource, @unchecked Sendable {
    var photos: [MediaSnapshot] = []
    let scanError = WiringBox<Error?>(nil)
    let lock = NSLock()

    func inScope(after: String?, limit: Int) async throws -> [MediaSnapshot] {
        if let e = scanError.get() { throw e }
        lock.lock(); defer { lock.unlock() }
        return Array(photos.filter { snap in after.map { MediaOrder.precedes($0, snap.mediaId) } ?? true }.prefix(limit))
    }

    func changes(after position: DiscoveryPosition, limit: Int) async throws -> [MediaSnapshot] { [] }
    func currentPosition() async throws -> DiscoveryPosition { DiscoveryPosition(raw: Data("wiring".utf8)) }
    func libraryIdentity() async throws -> String? { "wiring-lib" }

    func lookup(_ mediaId: String) async throws -> MediaDetails? {
        lock.lock(); defer { lock.unlock() }
        guard photos.contains(where: { MediaOrder.same($0.mediaId, mediaId) }) else { return nil }
        return MediaDetails(snapshot: MediaSnapshot(mediaId: mediaId, sourceVersion: "1", bucketId: "b"), fileName: "f", mimeType: "image/jpeg", sizeBytes: 1, captureAtMs: 0)
    }

    func existingIds(_ mediaIds: [String]) async throws -> Set<String>? {
        lock.lock(); defer { lock.unlock() }
        return Set(mediaIds.filter { id in photos.contains { MediaOrder.same($0.mediaId, id) } })
    }

    var preciseDiscovery: Bool { true }
}

private final class WiringFakeImporter: MediaImporter, @unchecked Sendable {
    let released = WiringBox<[String]>([])
    func importMedia(_ details: MediaDetails, ownership: ImportOwnershipToken, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
        .imported(contentHash: "hash", sizeBytes: 1)
    }
    func importPicked(_ item: PickedItem, ownership: ImportOwnershipToken) async throws -> ImportResult { throw PickedImportUnsupported() }
    func release(_ handle: ImportHandle) { released.update { $0.append(handle.contentHash) } }
}
