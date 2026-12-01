import Foundation
@testable import PPass
import PPassCore
import XCTest

/// #2181 行为单测：
/// - 3 Tab 切换（图库 / 相册 / 备份）与本地化标签
/// - 公共相册与我的相册分区、权限投影、离线只读/在线写入
/// - 多选批量状态机与批量存回（验证临时文件清理）
/// - 单图详情三态落脚点与来源设备投影
/// - #248 备份对账重复合并数计算
/// - 上传 `source_album` 解析（系统相册、素材文件夹、手选不上报）与线协议编码
/// - `albums.changed` 实时事件触发相册刷新
@MainActor
final class AlbumsAndBatchStateTests: XCTestCase {
    // MARK: - 3 Tab 底栏

    func testThreeTabsOrderAndSymbols() {
        XCTAssertEqual(AppModel.Tab.allCases, [.photos, .albums, .settings])
        XCTAssertEqual(MainTabs.galleryTabSymbol, "photo.on.rectangle")
        XCTAssertEqual(MainTabs.albumsTabSymbol, "rectangle.stack")
        XCTAssertEqual(MainTabs.backupTabSymbol, "arrow.triangle.2.circlepath")

        let app = AppModel(backend: FakeBackend.make(.normal))
        XCTAssertEqual(app.tab, .photos)
        app.tab = .albums
        XCTAssertEqual(app.tab, .albums)
        app.tab = .settings
        XCTAssertEqual(app.tab, .settings)
    }

    // MARK: - 公共与我的相册分区、权限与离线只读

    func testPartitionAlbumsSeparatesSharedAndMineForLocalDevice() {
        let albums = [
            AlbumSummaryV2(albumId: "s1", kind: AlbumKind.shared, ownerDevice: "dev-a", name: "Old Shared", updatedAt: 100),
            AlbumSummaryV2(albumId: "s2", kind: AlbumKind.shared, ownerDevice: "dev-b", name: "New Shared", updatedAt: 200),
            AlbumSummaryV2(albumId: "m1", kind: AlbumKind.source, ownerDevice: "dev-a", name: "Screenshots", updatedAt: 50),
            AlbumSummaryV2(albumId: "m2", kind: AlbumKind.source, ownerDevice: "dev-a", name: "Camera", updatedAt: 40),
            AlbumSummaryV2(albumId: "m3", kind: AlbumKind.source, ownerDevice: "dev-other", name: "Other Phone", updatedAt: 300),
        ]

        let sections = AlbumProjection.partitionAlbums(albums, localNodeId: "dev-a")
        XCTAssertEqual(sections.shared.map(\.albumId), ["s2", "s1"])
        XCTAssertEqual(sections.mine.map(\.albumId), ["m2", "m1"])
    }

    func testPartitionAlbumsMatchesOwnerCaseInsensitivelyAndMergesLocalScopeMirrorsWithoutDuplicates() {
        let remote = [
            AlbumSummaryV2(albumId: "m1", kind: AlbumKind.source, ownerDevice: "DEV-A", sourceKey: "cam", name: "Camera", updatedAt: 40),
        ]
        let mirrors = [
            LocalScopeAlbumMirror(sourceId: "cam", name: "camera", itemCount: 10, coverHash: nil),
            LocalScopeAlbumMirror(sourceId: "trip", name: "Trip 2026", itemCount: 8, coverHash: String(repeating: "f", count: 64)),
        ]
        let sections = AlbumProjection.partitionAlbums(remote, localNodeId: "dev-a", localScopeMirrors: mirrors)
        XCTAssertEqual(sections.mine.map(\.name), ["Camera", "Trip 2026"])
        XCTAssertTrue(AlbumProjection.isLocalMirrorAlbum(sections.mine[1]))
        XCTAssertFalse(AlbumProjection.isLocalMirrorAlbum(sections.mine[0]))
    }

    func testSharedAlbumPermissionsRespectCreatorAndOnlineState() {
        let shared = AlbumSummaryV2(albumId: "s1", kind: AlbumKind.shared, ownerDevice: "dev-creator", name: "Family")
        let source = AlbumSummaryV2(albumId: "m1", kind: AlbumKind.source, ownerDevice: "dev-creator", name: "Recents")

        let creatorOnline = AlbumProjection.permissions(for: shared, localNodeId: "dev-creator", isOnline: true)
        XCTAssertTrue(creatorOnline.isShared)
        XCTAssertTrue(creatorOnline.isCreator)
        XCTAssertTrue(creatorOnline.canAddItems)
        XCTAssertTrue(creatorOnline.canRename)
        XCTAssertTrue(creatorOnline.canDelete)

        let creatorOffline = AlbumProjection.permissions(for: shared, localNodeId: "dev-creator", isOnline: false)
        XCTAssertFalse(creatorOffline.canAddItems)
        XCTAssertFalse(creatorOffline.canRename)
        XCTAssertFalse(creatorOffline.canDelete)
        XCTAssertFalse(AlbumProjection.canCreateSharedAlbum(isOnline: false))
        XCTAssertTrue(AlbumProjection.canCreateSharedAlbum(isOnline: true))

        let memberOnline = AlbumProjection.permissions(for: shared, localNodeId: "dev-member", isOnline: true)
        XCTAssertTrue(memberOnline.canAddItems)
        XCTAssertFalse(memberOnline.isCreator)
        XCTAssertFalse(memberOnline.canRename)
        XCTAssertFalse(memberOnline.canDelete)

        let mineOnline = AlbumProjection.permissions(for: source, localNodeId: "dev-creator", isOnline: true)
        XCTAssertFalse(mineOnline.isShared)
        XCTAssertFalse(mineOnline.canAddItems)
        XCTAssertFalse(mineOnline.canRename)
        XCTAssertFalse(mineOnline.canDelete)
    }

    func testSharedAlbumItemRemovalAllowsCreatorAllAndMemberOnlyOwn() {
        let shared = AlbumSummaryV2(albumId: "s1", kind: AlbumKind.shared, ownerDevice: "dev-creator", name: "Trip")
        let e1 = AlbumEntry(
            item: TimelineItem(id: String(repeating: "a", count: 64), takenAt: Date(), isVideo: false, width: 100, height: 100, bytes: 10, isMine: true),
            addedBy: "dev-creator",
            addedAt: 1
        )
        let e2 = AlbumEntry(
            item: TimelineItem(id: String(repeating: "b", count: 64), takenAt: Date(), isVideo: false, width: 100, height: 100, bytes: 10, isMine: false),
            addedBy: "dev-member",
            addedAt: 2
        )
        let selected: Set<String> = [e1.item.id, e2.item.id]

        XCTAssertEqual(
            AlbumProjection.removableHashes(in: shared, entries: [e1, e2], selectedHashes: selected, localNodeId: "dev-creator", isOnline: true),
            [e1.item.id, e2.item.id]
        )
        XCTAssertEqual(
            AlbumProjection.removableHashes(in: shared, entries: [e1, e2], selectedHashes: selected, localNodeId: "dev-member", isOnline: true),
            [e2.item.id]
        )
        XCTAssertEqual(
            AlbumProjection.removableHashes(in: shared, entries: [e1, e2], selectedHashes: selected, localNodeId: "dev-creator", isOnline: false),
            []
        )
    }

    // MARK: - 多选状态机与批量存回（验证临时文件清理）

    func testMultiSelectStateTransitions() {
        var state = MultiSelectState()
        XCTAssertFalse(state.active)
        state = state.entering(with: "h1")
        XCTAssertTrue(state.active)
        XCTAssertEqual(state.selectedHashes, ["h1"])
        state = state.toggling("h2")
        XCTAssertEqual(state.selectedHashes, ["h1", "h2"])
        state = state.toggling("h1")
        XCTAssertEqual(state.selectedHashes, ["h2"])
        state = state.retainingVisible(["h3"])
        XCTAssertTrue(state.active)
        XCTAssertTrue(state.selectedHashes.isEmpty)
        state = state.cleared()
        XCTAssertFalse(state.active)
    }

    func testBatchSaveCleansUpTemporaryPhotoFiles() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ppass-batch-save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tempFile1 = dir.appendingPathComponent("photo1.jpg")
        let tempFile2 = dir.appendingPathComponent("photo2.jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: tempFile1)
        try Data([0xFF, 0xD8, 0xFF]).write(to: tempFile2)

        let item1 = TimelineItem(id: String(repeating: "1", count: 64), takenAt: Date(), isVideo: false, width: 10, height: 10, bytes: 3, isMine: true)
        let item2 = TimelineItem(id: String(repeating: "2", count: 64), takenAt: Date(), isVideo: false, width: 10, height: 10, bytes: 3, isMine: false)
        let timeline = StubBatchTimeline(urls: [item1.id: tempFile1, item2.id: tempFile2])
        let media = StubBatchMediaLibrary(outcomes: [item1.id: .saved, item2.id: .alreadyExists])

        let summary = await BatchMediaActions.saveBatch(items: [item1, item2], timeline: timeline, media: media)
        XCTAssertEqual(summary, BatchSaveSummary(saved: 1, alreadyExisted: 1, failed: 0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempFile1.path), "照片存回后临时文件必须立即清理（1x 占盘）")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempFile2.path), "重复跳过时照片临时文件也必须清理")
    }

    // MARK: - 单图详情三态落脚点与来源设备投影

    func testAssetDetailPresenceAndSourcesProjection() {
        let mineItem = TimelineItem(
            id: String(repeating: "c", count: 64),
            takenAt: Date(),
            isVideo: false,
            width: 1000,
            height: 800,
            bytes: 1234,
            isMine: true,
            srcDevice: "dev-me",
            sourceCount: 3
        )
        let both = AssetDetailProjection.detailInfo(
            item: mineItem,
            onLocalDevice: true,
            thisDeviceLabel: "本机",
            otherDeviceLabel: "家人设备"
        )
        XCTAssertEqual(both.presence, .localAndDesktop)
        XCTAssertEqual(both.backupSources, ["本机", "家人设备"])
        XCTAssertEqual(both.extraSourceCount, 1)

        let desktopOnly = AssetDetailProjection.detailInfo(
            item: TimelineItem(id: String(repeating: "d", count: 64), takenAt: Date(), isVideo: false, width: 100, height: 100, bytes: 10, isMine: false, srcDevice: "dev-family", sourceCount: 1),
            onLocalDevice: false,
            thisDeviceLabel: "本机",
            otherDeviceLabel: "家人设备"
        )
        XCTAssertEqual(desktopOnly.presence, .desktopOnly)
        XCTAssertEqual(desktopOnly.backupSources, ["家人设备"])
        XCTAssertEqual(desktopOnly.extraSourceCount, 0)

        XCTAssertEqual(AssetDetailProjection.presence(onDesktop: false, onLocalDevice: true), .localOnly)
    }

    // MARK: - #248 备份对账重复合并数计算

    func testMergedDuplicateCountCountsOnlyConfirmedInScopeDuplicates() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ppass-dedup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SQLiteOrderStore(directory: dir, logger: NoopLogger())
        defer { store.close() }
        func addOrder(mediaId: String, album: String, hash: String?, confirm: Bool, missing: Bool = false) throws {
            let initial: OrderState = confirm ? .transferring : .pending
            let row = try store.insert(NewOrder(
                mediaId: mediaId,
                sourceVersion: "v1",
                bucketId: ScopeKey.encode(albums: [album], capturedAtMs: 1_000),
                contentHash: hash,
                state: initial,
                pairingId: "p1"
            ))
            if confirm {
                _ = try store.transition(row.id, expected: [.transferring], to: .confirmed)
            }
            if missing {
                _ = try store.setSourceMissing(row.id, missing: true, audit: nil)
            }
        }

        try addOrder(mediaId: "m1", album: "cam", hash: "aaa", confirm: true)
        try addOrder(mediaId: "m2", album: "cam", hash: "aaa", confirm: true)
        try addOrder(mediaId: "m3", album: "cam", hash: "bbb", confirm: true)
        try addOrder(mediaId: "m4", album: "cam", hash: "aaa", confirm: true, missing: true)
        try addOrder(mediaId: "m5", album: "other", hash: "aaa", confirm: true)
        try addOrder(mediaId: "m6", album: "cam", hash: "aaa", confirm: false)

        XCTAssertEqual(AssetDetailProjection.readMergedDuplicateCount(from: store, selectedScope: ["cam"]), 1)
        XCTAssertEqual(AssetDetailProjection.readMergedDuplicateCount(from: store, selectedScope: []), 0)
    }

    // MARK: - source_album 解析与线协议编码

    func testSourceAlbumResolverHandlesMediaAlbumFolderAndPicked() throws {
        let resolver = SourceAlbumResolver(
            lookupFolderName: { id in id == "f1" ? "Work Scans" : nil },
            listAlbumNames: {
                [
                    (id: "cam", name: "Recents", isCameraAlbum: true),
                    (id: "trip", name: "Kyoto 2026", isCameraAlbum: false),
                ]
            }
        )

        // 手选单次传输不上报
        XCTAssertNil(resolver.resolve(source: "picked", bucketId: ScopeKey.encode(albums: ["trip"], capturedAtMs: 1_000)))
        // 优先具体相册名，而非 Recents
        XCTAssertEqual(resolver.resolve(source: nil, bucketId: ScopeKey.encode(albums: ["cam", "trip"], capturedAtMs: 1_000)), "Kyoto 2026")
        // 仅在最近项目时返回 Recents
        XCTAssertEqual(resolver.resolve(source: nil, bucketId: ScopeKey.encode(albums: ["cam"], capturedAtMs: 1_000)), "Recents")
        // 授权素材文件夹返回显示名
        XCTAssertEqual(resolver.resolve(source: nil, bucketId: ScopeKey.encode(albums: ["folder:f1"], capturedAtMs: 1_000)), "Work Scans")

        // FlowFetchRequestV2: sourceAlbum 为 nil 时 JSON 省略 source_album 字段
        let base = FlowFetchRequest(queueSequence: 1, pairingId: "p", leaseToken: "l", contentHash: "h", fileName: "a.jpg", mediaType: "image/jpeg", provider: "t", captureAtMs: 1, sizeBytes: 10, source: nil)
        let omitted = try JSONEncoder().encode(FlowFetchRequestV2(from: base, sourceAlbum: nil))
        let omittedText = String(decoding: omitted, as: UTF8.self)
        XCTAssertFalse(omittedText.contains("source_album"))

        let present = try JSONEncoder().encode(FlowFetchRequestV2(from: base, sourceAlbum: "Kyoto 2026"))
        let presentText = String(decoding: present, as: UTF8.self)
        XCTAssertTrue(presentText.contains("\"source_album\":\"Kyoto 2026\""))
    }

    // MARK: - albums.changed 实时刷新

    func testAlbumsModelRefreshesOnAlbumsChangedEvent() async {
        let service = StubAlbumService(
            cached: [AlbumSummaryV2(albumId: "s0", kind: AlbumKind.shared, name: "Cached")],
            remoteBatches: [
                [AlbumSummaryV2(albumId: "s1", kind: AlbumKind.shared, name: "First")],
                [AlbumSummaryV2(albumId: "s1", kind: AlbumKind.shared, name: "Updated")],
            ]
        )
        let feed = StubAlbumsLiveFeed()
        let model = AlbumsModel()
        model.bind(service)
        model.attach(feed)

        await model.loadFirst()
        XCTAssertEqual(model.albums.map(\.name), ["First"])

        feed.send(.albumsChanged)
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(model.albums.map(\.name), ["Updated"])
        model.detach()
    }
}

// MARK: - 测试替身

private final class StubBatchTimeline: TimelineSource {
    let urls: [String: URL]
    init(urls: [String: URL]) { self.urls = urls }
    func page(cursor: String?, reason: TimelinePageReason) async throws -> PPass.TimelinePage { PPass.TimelinePage(items: [], nextCursor: nil) }
    func thumbnail(_ item: TimelineItem, large: Bool) async throws -> UIImage { UIImage() }
    func cachedOriginal(_ item: TimelineItem) -> URL? { nil }
    func original(_ item: TimelineItem, progress: @escaping (Double) -> Void) async throws -> URL {
        guard let url = urls[item.id] else { throw FakeError.unreachable }
        return url
    }
}

private final class StubBatchMediaLibrary: MediaLibrary {
    let outcomes: [String: SaveToGalleryOutcome]
    init(outcomes: [String: SaveToGalleryOutcome]) { self.outcomes = outcomes }
    func access() -> MediaAccess { .full }
    func requestAccess() async -> MediaAccess { .full }
    func albums() async throws -> [AlbumBucket] { [] }
    func cover(_ album: AlbumBucket, side: CGFloat) async -> UIImage? { nil }
    func savedScope() throws -> Set<String>? { nil }
    func savedSince() throws -> BackupSince? { nil }
    func knownAlbums() -> Set<String> { [] }
    func existingAlbumIds() async -> Set<String>? { nil }
    func saveScope(_ selected: Set<String>, known: Set<String>, since: BackupSince) async throws {}
    func saveToGallery(fileURL: URL, isVideo: Bool, hash: String) async throws -> SaveToGalleryOutcome {
        outcomes[hash] ?? .saved
    }
}

private final class StubAlbumService: AlbumService {
    private let cached: [AlbumSummaryV2]
    private var batches: [[AlbumSummaryV2]]

    init(cached: [AlbumSummaryV2], remoteBatches: [[AlbumSummaryV2]]) {
        self.cached = cached
        self.batches = remoteBatches
    }

    func cachedAlbums() -> [AlbumSummaryV2] { cached }
    func listAlbums() async throws -> [AlbumSummaryV2] {
        guard !batches.isEmpty else { return [] }
        return batches.count > 1 ? batches.removeFirst() : batches[0]
    }
    func items(albumId: String, cursor: String?) async throws -> AlbumItemsPage {
        AlbumItemsPage(albumId: albumId, albumsRev: 0, entries: [], nextCursor: nil)
    }
    func createSharedAlbum(name: String) async throws -> AlbumSummaryV2 { AlbumSummaryV2(albumId: "new", kind: AlbumKind.shared, name: name) }
    func renameSharedAlbum(albumId: String, name: String) async throws -> AlbumSummaryV2 { AlbumSummaryV2(albumId: albumId, kind: AlbumKind.shared, name: name) }
    func deleteSharedAlbum(albumId: String) async throws {}
    func addItems(albumId: String, hashes: [String]) async throws -> Int { hashes.count }
    func removeItems(albumId: String, hashes: [String]) async throws -> Int { hashes.count }
}

private final class StubAlbumsLiveFeed: TimelineLiveFeed {
    @MainActor private var handlers: [UUID: @MainActor (TimelineLiveEvent) -> Void] = [:]
    @MainActor func observe(_ handler: @escaping @MainActor (TimelineLiveEvent) -> Void) -> UUID {
        let id = UUID()
        handlers[id] = handler
        return id
    }
    @MainActor func remove(_ token: UUID) { handlers[token] = nil }
    @MainActor func retry() {}
    @MainActor func send(_ event: TimelineLiveEvent) {
        for h in handlers.values { h(event) }
    }
}
