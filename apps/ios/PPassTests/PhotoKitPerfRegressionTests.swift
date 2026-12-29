import Foundation
import Photos
@testable import PPass
@testable import PPassCore
import PPassMedia
import XCTest

/// #2317 回归测试：钉住 INV-1..5（调用次数防回退契约）：
/// 1. 连续 100 次传图进度回调 + 10 次心跳刷新：PhotoKit 查询 = 0 次，保留内存缓存的 `inScopeTotal`；
/// 2. 全量对账翻 5 页（`countPage=256`）及 `scanStep` 尾页推进（`sourceBatch=64`）：仅枚举集合 1 次、不调用 `listAlbums()`，扫完或相册变更时释放缓存；
/// 3. 相册名 / 存在性校验与本地镜像均走轻量枚举 + 缓存（`listAlbums()` = 0 次），范围页 `albums()` 二次打开命中缓存并在失效/权限变化时重查；
/// 4. 有限权限 `PHAssetPayload.allowedImages()` 先截断再入队，入队前 `PHAssetResource` 解析 = 0 次，轮到传输时才按张懒解析。
final class PhotoKitPerfRegressionTests: XCTestCase {
    private final class CallRecorder<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [T] = []
        func append(_ item: T) { lock.withLock { items.append(item) } }
        func snapshot() -> [T] { lock.withLock { items } }
        func clear() { lock.withLock { items.removeAll() } }
    }

    private final class MutableAuth: PhotoAuthorizationProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var current: PhotoAccessLevel

        init(_ level: PhotoAccessLevel) {
            self.current = level
        }

        var level: PhotoAccessLevel {
            get { lock.withLock { current } }
            set { lock.withLock { current = newValue } }
        }

        func currentLevel() -> PhotoAccessLevel { level }
        func requestFullAccess() async -> PhotoAccessLevel { level }
    }

    private final class StubChangeHistory: ChangeHistoryReading, @unchecked Sendable {
        func currentToken() throws -> ChangeToken { ChangeToken(archived: Data("tok".utf8)) }
        func changes(since token: ChangeToken) throws -> [ChangeRecord] { [] }
    }

    private final class SpyPhotoLibrary: PhotoLibraryReading, @unchecked Sendable {
        private let lock = NSLock()
        private var collectionOrder: [LibraryCollection] = []
        private var assetsByCollection: [String: [String]] = [:]

        private(set) var collectionsCalls = 0
        private(set) var collectionSummariesCalls = 0
        private(set) var summaryCalls = 0
        private(set) var assetIdentifiersCalls = 0
        private(set) var filteredAssetIdentifiersCalls = 0
        private(set) var userAlbumContainingCalls = 0

        var totalPhotoKitCalls: Int {
            lock.withLock {
                collectionsCalls + collectionSummariesCalls + summaryCalls
                    + assetIdentifiersCalls + filteredAssetIdentifiersCalls + userAlbumContainingCalls
            }
        }

        func resetCounts() {
            lock.withLock {
                collectionsCalls = 0
                collectionSummariesCalls = 0
                summaryCalls = 0
                assetIdentifiersCalls = 0
                filteredAssetIdentifiersCalls = 0
                userAlbumContainingCalls = 0
            }
        }

        func addCollection(
            _ id: String,
            title: String?,
            type: PHAssetCollectionType = .album,
            subtype: PHAssetCollectionSubtype = .albumRegular,
            assets: [String] = []
        ) {
            lock.withLock {
                collectionOrder.append(LibraryCollection(id: id, title: title, type: type, subtype: subtype))
                assetsByCollection[id] = assets
            }
        }

        func appendAssets(_ ids: [String], toCollection id: String) {
            lock.withLock {
                assetsByCollection[id, default: []].append(contentsOf: ids)
            }
        }

        func collections() -> [LibraryCollection] {
            lock.withLock {
                collectionsCalls += 1
                return collectionOrder
            }
        }

        func collectionSummaries(
            matching isIncluded: (LibraryCollection) -> Bool
        ) -> [(collection: LibraryCollection, summary: CollectionSummary)] {
            lock.withLock {
                collectionSummariesCalls += 1
                return collectionOrder.compactMap { col in
                    guard isIncluded(col) else { return nil }
                    let ids = assetsByCollection[col.id] ?? []
                    return (
                        col,
                        CollectionSummary(imageCount: ids.count, videoCount: 0, newestAssetId: ids.last)
                    )
                }
            }
        }

        func summary(ofCollection id: String) -> CollectionSummary? {
            lock.withLock {
                summaryCalls += 1
                guard let ids = assetsByCollection[id] else { return nil }
                return CollectionSummary(imageCount: ids.count, videoCount: 0, newestAssetId: ids.last)
            }
        }

        func assetIdentifiers(inCollection id: String) -> [String]? {
            lock.withLock {
                assetIdentifiersCalls += 1
                return assetsByCollection[id]
            }
        }

        func assetIdentifiers(inCollection id: String, among assetIds: [String]) -> [String]? {
            lock.withLock {
                filteredAssetIdentifiersCalls += 1
                guard let ids = assetsByCollection[id] else { return nil }
                let wanted = Set(assetIds)
                return ids.filter { wanted.contains($0) }
            }
        }

        func userAlbumIdentifiers(containing assetIds: [String]) -> [String: [String]] {
            lock.withLock {
                userAlbumContainingCalls += 1
                var out: [String: [String]] = [:]
                for col in collectionOrder where col.type == .album {
                    let members = Set(assetsByCollection[col.id] ?? [])
                    for id in assetIds where members.contains(id) {
                        out[id, default: []].append(col.id)
                    }
                }
                return out
            }
        }
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ppass-2317-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - INV-1 / INV-5 ①：传图进度回调 100 次 + 心跳 10 次触发 0 次 PhotoKit 查询

    func testProgressCallbacksAndHeartbeatPerformZeroPhotoKitQueries() async throws {
        let dir = try makeTempDir("inv1")
        let scopeStore = BackupScopeStore(directory: dir, daemonNodeId: "node-1")
        try scopeStore.saveScope(selected: ["recents"], allCurrent: ["recents"], since: .all)

        let spy = SpyPhotoLibrary()
        spy.addCollection("recents", title: "Recents", type: .smartAlbum, subtype: .smartAlbumUserLibrary,
                          assets: ["a1", "a2", "a3", "a4", "a5"])

        let media = LiveMediaLibrary(
            scopeStore: { scopeStore },
            auth: MutableAuth(.full),
            library: spy,
            inTimeFilter: { ids, _ in ids }
        )
        let orders = try SQLiteOrderStore(directory: dir, logger: NoopLogger())
        defer { orders.close() }
        let control = FlowControlStore(directory: dir, logger: NoopLogger())
        let sentinel = SentinelStore(directory: dir, logger: NoopLogger())
        let model = LiveEngineModel()
        let viewBox = EngineViewBox()
        let noticeEvals = CallRecorder<Bool>()

        let coordinator = LiveBackend.FactsCoordinator(
            startMediaWatcher: {},
            readEngineView: { (true, viewBox.get()) },
            readOrderCounts: { nowMs, _ in
                Result { try OrderCounts.read(from: orders, missingSourceAckAt: control.missingSourceAckAt(), nowMs: nowMs) }
            },
            readMergedDuplicates: { 0 },
            readLastReachableAt: { sentinel.load().lastReachableAt },
            syncPairingLost: {},
            fetchInScopeTotal: { await media.inScopeTotal(folderCount: nil) },
            readBackgroundRefresh: { .available },
            publishFacts: { facts, refresh in await model.publish(facts, refresh) },
            evaluateNotices: { useCached in
                noticeEvals.append(useCached)
            }
        )

        await model.setRefresh { await coordinator.refreshEngineState() }
        await model.setRefreshMedia {
            media.invalidateCaches()
            await coordinator.refreshMediaFacts()
        }

        // 启动时做一次低频媒体刷新：查到 5 张并缓存进内存
        await coordinator.refreshMediaFacts()
        let initialFacts = await model.facts
        XCTAssertEqual(initialFacts.inScopeTotal, 5)
        XCTAssertEqual(spy.assetIdentifiersCalls, 1)
        XCTAssertEqual(spy.collectionSummariesCalls, 0)
        XCTAssertEqual(noticeEvals.snapshot().count, 1)

        spy.resetCounts()
        noticeEvals.clear()

        // 连续推 100 次传图进度回调 + 10 次心跳刷新：必须 0 次 PhotoKit 查询且保留内存中的 inScopeTotal
        for i in 1...100 {
            let view = EngineView(
                state: .running,
                pending: 100 - i,
                doneThisRound: i,
                current: CurrentItem(orderId: 1, fileName: "IMG_0001.HEIC", bytesSent: Int64(i * 1024), totalBytes: 102_400)
            )
            viewBox.set(view)
            await model.engineChanged(view)
        }
        for _ in 1...10 {
            await model.triggerEngineRefresh()
        }

        XCTAssertEqual(spy.totalPhotoKitCalls, 0, "传图进度回调 100 次 + 心跳 10 次必须触发 0 次 PhotoKit 查询")
        XCTAssertEqual(noticeEvals.snapshot().count, 0, "高频进度/心跳刷新不得触发通知重评")
        let afterProgressFacts = await model.facts
        XCTAssertEqual(afterProgressFacts.inScopeTotal, 5, "高频刷新必须保留内存缓存的 inScopeTotal")
        XCTAssertEqual(afterProgressFacts.view?.doneThisRound, 100)
        XCTAssertEqual(afterProgressFacts.view?.currentBytesSent, 100 * 1024)

        // 相册变更触发低频媒体刷新：重新查库并更新为 7 张
        spy.appendAssets(["a6", "a7"], toCollection: "recents")
        await model.triggerMediaRefresh()
        let afterMediaFacts = await model.facts
        XCTAssertEqual(afterMediaFacts.inScopeTotal, 7)
        XCTAssertEqual(spy.assetIdentifiersCalls, 1)
        XCTAssertEqual(noticeEvals.snapshot().count, 1)
    }

    // MARK: - INV-2 / INV-5 ②：全量对账翻 5 页仅枚举集合 1 次、不调 listAlbums()，扫完/变更释放

    func testFullReconcileFivePagesEnumeratesCollectionsOnceWithoutListAlbumsAndReleasesCache() async throws {
        let dir = try makeTempDir("inv2")
        let inbox = try Inbox(path: dir.appendingPathComponent("inbox.db").path, history: StubChangeHistory())
        let spy = SpyPhotoLibrary()

        let allIds = (1...1050).map { String(format: "asset-%04d", $0) }
        spy.addCollection("recents", title: "Recents", type: .smartAlbum, subtype: .smartAlbumUserLibrary, assets: allIds)
        spy.addCollection("album-a", title: "Album A", assets: Array(allIds.prefix(300)))
        spy.addCollection("album-b", title: "Album B", assets: Array(allIds.dropFirst(300).prefix(200)))
        spy.addCollection("album-c", title: "Album C", assets: [])
        spy.addCollection("cloud-shared", title: "Shared", type: .album, subtype: .albumCloudShared, assets: allIds)

        let source = PhotoMediaSource(
            selected: { ["recents", "album-a"] },
            since: { .all },
            inbox: inbox,
            library: spy,
            accessDecided: { true },
            absenceTrusted: { true },
            inTimeFilter: { ids, _ in ids },
            snapshotLoader: { ids, members, _ in
                ids.map { id in
                    MediaSnapshot(
                        mediaId: id,
                        sourceVersion: "v1",
                        bucketId: ScopeKey.encode(albums: members[id] ?? [], capturedAtMs: 1_000)
                    )
                }
            },
            log: { _ in }
        )

        var cursor: String? = nil
        var pages: [[MediaSnapshot]] = []
        while true {
            let page = try await source.inScope(after: cursor, limit: FlowEngine.countPage)
            if page.isEmpty { break }
            pages.append(page)
            cursor = page.last?.mediaId
        }
        // countPage = 256 -> 1050 张正好 5 页（256, 256, 256, 256, 26）
        XCTAssertEqual(pages.map(\.count), [256, 256, 256, 256, 26])
        let collected = pages.flatMap { $0 }
        XCTAssertEqual(collected.count, 1050)
        for i in 1..<collected.count {
            XCTAssertTrue(MediaOrder.precedes(collected[i - 1].mediaId, collected[i].mediaId), "翻页结果必须严格按 UTF-8 字节升序")
        }
        XCTAssertEqual(spy.collectionsCalls, 1, "翻 5 页必须只枚举集合 1 次")
        XCTAssertEqual(spy.collectionSummariesCalls, 0, "全量对账不得调用 listAlbums()/collectionSummaries")
        XCTAssertEqual(spy.summaryCalls, 0, "全量对账不得调用 summary(ofCollection:)")
        XCTAssertEqual(spy.assetIdentifiersCalls, 4, "1 次 recents + 3 个用户相册，不可选共享相册不查")
        XCTAssertFalse(source.hasScopeCache, "不满页扫完末页时应释放对账缓存")

        // 验证 scanStep（sourceBatch = 64）按单张推进游标直到 []：整轮仍只盘点 1 次并在返回 [] 后释放缓存
        spy.resetCounts()
        let smallDir = try makeTempDir("inv2-scan")
        let smallInbox = try Inbox(path: smallDir.appendingPathComponent("inbox.db").path, history: StubChangeHistory())
        let smallSpy = SpyPhotoLibrary()
        let smallIds = (1...100).map { String(format: "s-%03d", $0) }
        smallSpy.addCollection("recents", title: "Recents", type: .smartAlbum, subtype: .smartAlbumUserLibrary, assets: smallIds)
        let scanSource = PhotoMediaSource(
            selected: { ["recents"] },
            since: { .all },
            inbox: smallInbox,
            library: smallSpy,
            accessDecided: { true },
            absenceTrusted: { true },
            inTimeFilter: { ids, _ in ids },
            snapshotLoader: { ids, members, _ in
                ids.map { MediaSnapshot(mediaId: $0, sourceVersion: "v1", bucketId: ScopeKey.encode(albums: members[$0] ?? [], capturedAtMs: 1_000)) }
            },
            log: { _ in }
        )

        let firstBatch = try await scanSource.inScope(after: nil, limit: FlowEngine.sourceBatch)
        XCTAssertEqual(firstBatch.count, 64)
        XCTAssertTrue(scanSource.hasScopeCache, "满页返回后缓存应保持有效供后续翻页切片")

        var scanCursor = firstBatch[0].mediaId
        while true {
            let batch = try await scanSource.inScope(after: scanCursor, limit: FlowEngine.sourceBatch)
            if batch.isEmpty { break }
            scanCursor = batch[0].mediaId
        }
        XCTAssertEqual(smallSpy.collectionsCalls, 1, "scanStep 连续翻页直至空批仅盘点 1 次")
        XCTAssertFalse(scanSource.hasScopeCache, "遇到空批扫完后必须释放缓存")

        // 验证相册变更中途 invalidateScopeCache() 立即清缓存并感知新照片
        _ = try await scanSource.inScope(after: nil, limit: FlowEngine.sourceBatch)
        XCTAssertTrue(scanSource.hasScopeCache)
        smallSpy.appendAssets(["s-999"], toCollection: "recents")
        scanSource.invalidateScopeCache()
        XCTAssertFalse(scanSource.hasScopeCache, "相册变更触发 invalidateScopeCache 必须立即释放缓存")
        let afterInvalidate = try await scanSource.inScope(after: "s-100", limit: FlowEngine.sourceBatch)
        XCTAssertEqual(afterInvalidate.map(\.mediaId), ["s-999"])
    }

    // MARK: - INV-3 / INV-5 ③：相册名/存在性走轻量枚举 + 缓存，范围页二次打开命中缓存

    func testAlbumNamesAndExistenceNeverCallListAlbumsAndScopeScreenHitsCache() async throws {
        let dir = try makeTempDir("inv3")
        let scopeStore = BackupScopeStore(directory: dir, daemonNodeId: "node-inv3")
        try scopeStore.saveScope(selected: ["recents", "album-1"], allCurrent: ["recents", "album-1"], since: .all)

        let spy = SpyPhotoLibrary()
        spy.addCollection("recents", title: "Recents", type: .smartAlbum, subtype: .smartAlbumUserLibrary, assets: ["p1"])
        spy.addCollection("album-1", title: "Album 1", assets: ["p1"])

        let auth = MutableAuth(.full)
        let media = LiveMediaLibrary(
            scopeStore: { scopeStore },
            auth: auth,
            library: spy,
            inTimeFilter: { ids, _ in ids }
        )

        // 1) existingAlbumIds 两次：0 次 listAlbums/summary/资产 fetch，第 2 次命中轻量缓存
        let ids1 = await media.existingAlbumIds()
        let ids2 = await media.existingAlbumIds()
        XCTAssertEqual(ids1, ["recents", "album-1"])
        XCTAssertEqual(ids2, ["recents", "album-1"])
        XCTAssertEqual(spy.collectionSummariesCalls, 0, "existingAlbumIds 不得调用 listAlbums/collectionSummaries")
        XCTAssertEqual(spy.summaryCalls, 0, "existingAlbumIds 不得调用 summary")
        XCTAssertEqual(spy.assetIdentifiersCalls, 0, "existingAlbumIds 不得 fetch 相册内照片")
        XCTAssertEqual(spy.collectionsCalls, 1, "existingAlbumIds 连续调用应复用轻量目录缓存")

        // 2) SourceAlbumResolver 走轻量枚举（复用轻量缓存），0 次 listAlbums
        let resolver = SourceAlbumResolver(
            lookupFolderName: { _ in nil },
            listAlbumNames: { media.sourceAlbumEntries() }
        )
        let resolvedName = resolver.resolve(source: nil, bucketId: ScopeKey.encode(albums: ["recents", "album-1"], capturedAtMs: 1_000))
        XCTAssertEqual(resolvedName, "Album 1")
        XCTAssertEqual(spy.collectionSummariesCalls, 0, "SourceAlbumResolver 不得调用 listAlbums")
        XCTAssertEqual(spy.collectionsCalls, 1, "SourceAlbumResolver 共享轻量目录缓存")

        // 3) LiveAlbumService.localScopeMirrors 走 media.albumNames()（0 次 listAlbums）
        let orders = try SQLiteOrderStore(directory: dir, logger: NoopLogger())
        defer { orders.close() }
        let row = try orders.insert(NewOrder(
            mediaId: "p1",
            sourceVersion: "v1",
            bucketId: ScopeKey.encode(albums: ["album-1"], capturedAtMs: 1_000),
            contentHash: String(repeating: "a", count: 64),
            state: .transferring,
            pairingId: "pair-1"
        ))
        _ = try orders.transition(row.id, expected: [.transferring], to: .confirmed)
        let timeline = LiveTimeline(client: { nil }, myNodeId: { nil }, fetchBlob: { _, _, _ in "" }, logger: NoopLogger())
        let albumService = LiveAlbumService(
            client: { nil },
            timeline: timeline,
            offlineIndex: nil,
            orders: orders,
            media: media,
            folders: nil,
            logger: NoopLogger()
        )
        let mirrors = await albumService.localScopeMirrors()
        XCTAssertEqual(mirrors.map(\.name), ["Album 1"])
        XCTAssertEqual(spy.collectionSummariesCalls, 0, "localScopeMirrors 取相册名不得调用 listAlbums")
        XCTAssertEqual(spy.summaryCalls, 0)
        XCTAssertEqual(spy.assetIdentifiersCalls, 0)

        // 4) 范围页 media.albums()：首次 1 次 listAlbums，二次打开命中缓存，失效或授权变更后重查
        let page1 = try await media.albums()
        let page2 = try await media.albums()
        XCTAssertEqual(page1, page2)
        XCTAssertEqual(spy.collectionSummariesCalls, 1, "范围页二次打开必须命中 albums() 内存缓存")

        media.invalidateCaches()
        _ = try await media.albums()
        XCTAssertEqual(spy.collectionSummariesCalls, 2, "相册变更失效缓存后应重新加载 albums()")

        auth.level = .limited
        _ = try await media.albums()
        XCTAssertEqual(spy.collectionSummariesCalls, 3, "授权级别变化后缓存必须自动失效并重查")
    }

    // MARK: - INV-4 / INV-5 ④：有限权限入队前截断，PHAssetResource = 0 次，轮到传输才解析

    func testLimitedAccessAllowedImagesTruncatesAndDefersPHAssetResourceUntilTransfer() async throws {
        let dir = try makeTempDir("inv4")
        let queue = PickedQueue(directory: dir, logger: NoopLogger())
        let allAssetIds = (1...150).map { "limited-asset-\($0)" }

        let fetchLimits = CallRecorder<Int>()
        let resolvedAssets = CallRecorder<String>()

        let items = PHAssetPayload.allowedImages(
            limit: PickedQueue.maxPick,
            fetchIdentifiers: { limit in
                fetchLimits.append(limit)
                return Array(allAssetIds.prefix(limit))
            },
            metadataResolver: { id in
                resolvedAssets.append(id)
                if id == "limited-asset-1" { return ("IMG_0001.HEIC", "image/heic") }
                if id == "limited-asset-2" { return ("SHOT_0002.PNG", "image/png") }
                return nil
            }
        )

        XCTAssertEqual(fetchLimits.snapshot(), [PickedQueue.maxPick], "入队拉取标识必须直接按上限截断")
        XCTAssertEqual(items.count, PickedQueue.maxPick, "入队前截断为 100 张")
        XCTAssertEqual(resolvedAssets.snapshot(), [], "入队前必须 0 次调用 PHAssetResource 元信息解析")

        let added = queue.addBatch(items)
        XCTAssertEqual(added, PickedQueue.maxPick)
        XCTAssertEqual(queue.summary()?.total, PickedQueue.maxPick)
        XCTAssertEqual(resolvedAssets.snapshot(), [], "addBatch 后仍未轮到传输，不得触发 PHAssetResource 查询")

        // 模拟轮到第 1 张传输时懒解析
        let item1 = try XCTUnwrap(queue.nextOpen())
        queue.mark(item1.id, .transferring)
        let meta1 = await item1.resolvedMetadata()
        XCTAssertEqual(meta1.fileName, "IMG_0001.HEIC")
        XCTAssertEqual(meta1.mimeType, "image/heic")
        XCTAssertEqual(resolvedAssets.snapshot(), ["limited-asset-1"])
        queue.mark(item1.id, .delivered)

        // 模拟轮到第 2 张传输时懒解析
        let item2 = try XCTUnwrap(queue.nextOpen())
        queue.mark(item2.id, .transferring)
        let meta2 = await item2.resolvedMetadata()
        XCTAssertEqual(meta2.fileName, "SHOT_0002.PNG")
        XCTAssertEqual(meta2.mimeType, "image/png")
        XCTAssertEqual(resolvedAssets.snapshot(), ["limited-asset-1", "limited-asset-2"])
        queue.mark(item2.id, .delivered)

        // 模拟第 3 张（metadataResolver 返回 nil）回退占位名与 MIME，且其余 97 张仍未解析
        let item3 = try XCTUnwrap(queue.nextOpen())
        let meta3 = await item3.resolvedMetadata()
        XCTAssertEqual(meta3.fileName, item3.fileName)
        XCTAssertEqual(meta3.mimeType, item3.mimeType)
        XCTAssertEqual(resolvedAssets.snapshot(), ["limited-asset-1", "limited-asset-2", "limited-asset-3"])
    }
}
