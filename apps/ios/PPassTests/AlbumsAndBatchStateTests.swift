import Foundation
@testable import PPass
import PPassCore
import SwiftUI
import UIKit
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

    func testBatchSaveAndShareRunConcurrentlyUpToThreeAtOnce() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ppass-batch-conc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let items = try (0 ..< 6).map { idx -> TimelineItem in
            let hash = String(format: "%064d", idx + 1)
            let url = dir.appendingPathComponent("item-\(idx).jpg")
            try Data([0xFF, 0xD8, 0xFF]).write(to: url)
            return TimelineItem(id: hash, takenAt: Date(), isVideo: false, width: 10, height: 10, bytes: 3, isMine: false)
        }
        var urlMap: [String: URL] = [:]
        for (idx, item) in items.enumerated() {
            urlMap[item.id] = dir.appendingPathComponent("item-\(idx).jpg")
        }

        let gate = ConcurrencyProbeGate()
        let timeline = GatedBatchTimeline(urls: urlMap, gate: gate)
        let media = StubBatchMediaLibrary(outcomes: [:])

        let saveTask = Task {
            await BatchMediaActions.saveBatch(items: items, timeline: timeline, media: media)
        }
        // 等待前 3 路槽位全部进入并核验此时并发度 == 3；释放 1 路让第 4 个补位后，整个窗口最大并发度仍严守 <= 3。
        await gate.waitUntilEntered(count: 3)
        let firstWave = await gate.currentInFlight()
        await gate.releaseOne()
        await gate.waitUntilEntered(count: 4)
        let peakAfterRefill = await gate.currentMaxObserved()
        await gate.releaseAll()
        let summary = await saveTask.value
        XCTAssertEqual(summary, BatchSaveSummary(saved: 6, alreadyExisted: 0, failed: 0))
        XCTAssertEqual(firstWave, 3, "批量存回必须 3 路并发执行，当前实测并发度=\(firstWave)")
        XCTAssertEqual(peakAfterRefill, 3, "补位后最大并发度不得超过 3，当前实测=\(peakAfterRefill)")

        // 为 prepareShare 重建临时文件并验证同样 3 路并发
        for (idx, _) in items.enumerated() {
            try Data([0xFF, 0xD8, 0xFF]).write(to: dir.appendingPathComponent("item-\(idx).jpg"))
        }
        let shareGate = ConcurrencyProbeGate()
        let shareTimeline = GatedBatchTimeline(urls: urlMap, gate: shareGate)
        let shareTask = Task {
            await BatchMediaActions.prepareShare(items: items, timeline: shareTimeline)
        }
        await shareGate.waitUntilEntered(count: 3)
        let shareWave = await shareGate.currentInFlight()
        await shareGate.releaseOne()
        await shareGate.waitUntilEntered(count: 4)
        let sharePeak = await shareGate.currentMaxObserved()
        await shareGate.releaseAll()
        let shareResult = await shareTask.value
        let payload = try XCTUnwrap(shareResult)
        XCTAssertEqual(shareWave, 3, "批量分享准备必须 3 路并发执行，当前实测并发度=\(shareWave)")
        XCTAssertEqual(sharePeak, 3, "批量分享补位后最大并发度不得超过 3，当前实测=\(sharePeak)")
        XCTAssertEqual(payload.urls, items.compactMap { urlMap[$0.id] }, "并发分享必须保持原输入顺序")
        payload.discardable.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    func testBatchSaveAndShareReportProgressPreserveReverseOrderAndCleanOnCancel() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ppass-batch-prog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let items = try (0 ..< 5).map { idx -> TimelineItem in
            let hash = String(format: "%064x", idx + 10)
            let url = dir.appendingPathComponent("p-\(idx).jpg")
            try Data([0xFF, 0xD8, 0xFF]).write(to: url)
            return TimelineItem(id: hash, takenAt: Date(), isVideo: idx == 2, width: idx == 2 ? 1080 : 1920, height: idx == 2 ? 1920 : 1080, bytes: 3, isMine: false)
        }
        let urlMap = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, dir.appendingPathComponent("p-\($0).jpg")) })

        // 1. SaveBatch 进度回调单调递增 1/5..5/5，图片清理而视频保留
        let saveTimeline = StubBatchTimeline(urls: urlMap)
        let media = StubBatchMediaLibrary(outcomes: [items[0].id: .alreadyExists])
        var saveProgress: [(Int, Int)] = []
        let summary = await BatchMediaActions.saveBatch(items: items, timeline: saveTimeline, media: media) { done, total in
            saveProgress.append((done, total))
        }
        XCTAssertEqual(summary, BatchSaveSummary(saved: 4, alreadyExisted: 1, failed: 0))
        XCTAssertEqual(saveProgress.map(\.0), [1, 2, 3, 4, 5])
        XCTAssertTrue(saveProgress.allSatisfy { $0.1 == 5 })
        for item in items where !item.isVideo {
            XCTAssertFalse(FileManager.default.fileExists(atPath: urlMap[item.id]!.path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: urlMap[items[2].id]!.path), "视频原缓存文件在存回时不应被当作非视频临时文件删掉")

        // 2. PrepareShare 逆序释放门仍保持原输入顺序，且视频不进 discardable
        for idx in 0 ..< 5 {
            try Data([0xFF, 0xD8, 0xFF]).write(to: dir.appendingPathComponent("p-\(idx).jpg"))
        }
        let orderGate = ReverseReleaseGate()
        let shareTimeline = PerItemGatedTimeline(urls: urlMap, gate: orderGate)
        var shareProgress: [(Int, Int)] = []
        let shareTask = Task {
            await BatchMediaActions.prepareShare(items: items, timeline: shareTimeline) { done, total in
                shareProgress.append((done, total))
            }
        }
        await orderGate.waitUntilEntered(count: 3)
        // 逆序释放全部（保证后进先完成）
        for item in items.reversed() {
            await orderGate.release(id: item.id)
        }
        let payloadOpt = await shareTask.value
        let payload = try XCTUnwrap(payloadOpt)
        XCTAssertEqual(payload.urls, items.compactMap { urlMap[$0.id] }, "即使后完成也必须严格按输入顺序返回分享列表")
        XCTAssertEqual(shareProgress.map(\.0), [1, 2, 3, 4, 5])
        XCTAssertEqual(payload.discardable.count, 4, "只有 4 张非视频照片进入 discardable")
        XCTAssertFalse(payload.discardable.contains(urlMap[items[2].id]!))
        payload.discardable.forEach { try? FileManager.default.removeItem(at: $0) }

        // 3. 中途取消时返回 nil 且已产出的非视频临时文件被全部清理
        for idx in 0 ..< 5 where idx != 2 {
            try Data([0xFF, 0xD8, 0xFF]).write(to: dir.appendingPathComponent("p-\(idx).jpg"))
        }
        let cancelGate = ReverseReleaseGate()
        let cancelTimeline = PerItemGatedTimeline(urls: urlMap, gate: cancelGate)
        let cancelTask = Task {
            await BatchMediaActions.prepareShare(items: items, timeline: cancelTimeline)
        }
        await cancelGate.waitUntilEntered(id: items[0].id)
        await cancelGate.release(id: items[0].id)
        cancelTask.cancel()
        await cancelGate.releaseAll()
        let cancelledPayload = await cancelTask.value
        XCTAssertNil(cancelledPayload, "取消批量分享准备必须返回 nil")
        XCTAssertFalse(FileManager.default.fileExists(atPath: urlMap[items[0].id]!.path), "取消后已生成的非视频临时文件必须立即清理")
    }

    func testSourceAlbumDetailToolbarShowsMoreMenuAfterAsyncLoad() async throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )
        let suiteName = "ppass.tests.source-toolbar.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            L.reset()
        }
        L.apply(.zh, defaults: defaults)

        let gate = AsyncSuspensionGate()
        let entries = (0..<6).map { idx in
            AlbumEntry(
                item: TimelineItem(
                    id: String(format: "%064x", idx + 1),
                    takenAt: Date(),
                    isVideo: false,
                    width: 100,
                    height: 100,
                    bytes: 128,
                    isMine: true
                ),
                addedBy: "dev-me",
                addedAt: Int64(idx + 1)
            )
        }
        let albumService = GatedAlbumItemsService(entries: entries, gate: gate)
        let fake = FakeBackend.make(.normal)
        let backend = Backend(
            isDemo: true,
            timeline: StubLocalNodeTimeline(nodeId: "dev-me"),
            live: OnlineTimelineLiveFeed(),
            media: fake.media,
            pairing: fake.pairing,
            engine: fake.engine,
            albums: albumService
        )
        let app = AppModel(backend: backend, languageStore: AppLanguageStore(userDefaults: defaults))
        let albumsModel = AlbumsModel()
        let sourceAlbum = AlbumSummaryV2(
            albumId: "src-live",
            kind: AlbumKind.source,
            ownerDevice: "dev-me",
            name: "实况照片",
            itemCount: 6
        )

        let host = UIHostingController(
            rootView: SourceAlbumPushHostView(sourceAlbum: sourceAlbum, albumsModel: albumsModel)
                .environmentObject(app)
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            teardownHostedWindow(host, window)
        }

        pumpHostedLayout(host, in: window, duration: 0.4)
        await gate.waitUntilWaiting()

        // 阶段 1：异步加载完成前（entries.isEmpty），pushed source 相册顶栏不应显示更多菜单、加图或取消按钮，也不应留空玻璃胶囊。
        pumpNaturalRunLoop(duration: 0.4)
        let navBar = try XCTUnwrap(findNavigationBar(in: host.view), "NavigationStack 必须渲染 UINavigationBar")
        let navController = findNavigationController(in: host)
        XCTAssertTrue(
            trailingNavBarControls(in: navBar, window: window).isEmpty,
            "加载完成前空 source 相册不应展示右侧按钮。\n\(describeNavBar(navBar, navController: navController))"
        )
        XCTAssertEqual(
            trailingPlatterCount(in: navBar, window: window),
            0,
            "加载完成前空 source 相册不应渲染右侧空 PlatterView 胶囊。\n\(describeNavBar(navBar, navController: navController))"
        )

        // 阶段 2：服务返回后，详情页还要在 MainActor 写入 entries，SwiftUI 才会更新顶栏。
        // 不在主线程嵌套跑 RunLoop；异步等真实菜单与胶囊同时可见，超时后由下方断言给出现场。
        await gate.release()
        let menuVisible = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in
            MainActor.assumeIsolated {
                let controls = trailingNavBarControls(in: navBar, window: window)
                return controls.count == 1 && controls[0].hasMenu && controls[0].frameInWindow.height > 10
                    && trailingPlatterCount(in: navBar, window: window) >= 1
            }
        }, object: nil)
        await fulfillment(of: [menuVisible], timeout: 5)

        let trailingControls = trailingNavBarControls(in: navBar, window: window)
        XCTAssertEqual(
            trailingControls.count,
            1,
            "瑕疵 B：source 相册异步加载出 6 项后顶栏未渲染可见更多菜单（非零高度控件数=\(trailingControls.count)，renderedTexts=\(collectRenderedTexts(in: host.view))）。\n\(describeNavBar(navBar, navController: navController))"
        )
        XCTAssertGreaterThanOrEqual(
            trailingPlatterCount(in: navBar, window: window),
            1,
            "瑕疵 B：source 相册异步加载出 6 项后顶栏应渲染可见玻璃胶囊。\n\(describeNavBar(navBar, navController: navController))"
        )
        if let menuControl = trailingControls.first {
            XCTAssertTrue(
                menuControl.hasMenu,
                "瑕疵 B：source 相册顶栏唯一控件应为更多菜单 Menu。\n\(describeNavBar(navBar, navController: navController))"
            )
            XCTAssertGreaterThan(menuControl.frameInWindow.height, 10, "顶栏菜单控件高度不得塌陷为 0")
        }
    }

    func testAlbumDetailToolbarTransitionsInLiveNavigationBar() throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )
        let suiteName = "ppass.tests.toolbar-live.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            L.reset()
        }
        L.apply(.zh, defaults: defaults)

        let sourceOnline = AlbumProjection.permissions(
            for: AlbumSummaryV2(albumId: "m1", kind: AlbumKind.source, ownerDevice: "dev-me", name: "实况照片"),
            localNodeId: "dev-me",
            isOnline: true
        )
        let memberOnline = AlbumProjection.permissions(
            for: AlbumSummaryV2(albumId: "s2", kind: AlbumKind.shared, ownerDevice: "dev-other", name: "家庭"),
            localNodeId: "dev-me",
            isOnline: true
        )
        let creatorOnline = AlbumProjection.permissions(
            for: AlbumSummaryV2(albumId: "s1", kind: AlbumKind.shared, ownerDevice: "dev-me", name: "旅行"),
            localNodeId: "dev-me",
            isOnline: true
        )

        let drive = ToolbarDriveModel(permissions: sourceOnline, hasItems: false, multiSelectActive: false)
        let host = UIHostingController(rootView: ToolbarDriveHostView(drive: drive))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            teardownHostedWindow(host, window)
        }

        var initialSetup = true
        func pumpAndInspect() throws -> (navBar: UINavigationBar, navController: UINavigationController?, trailing: [NavBarTrailingControl], platters: Int) {
            if initialSetup {
                initialSetup = false
                pumpHostedLayout(host, in: window, duration: 0.4)
            } else {
                pumpNaturalRunLoop(duration: 0.35)
            }
            let navBar = try XCTUnwrap(findNavigationBar(in: host.view), "必须渲染 UINavigationBar")
            return (
                navBar,
                findNavigationController(in: host),
                trailingNavBarControls(in: navBar, window: window),
                trailingPlatterCount(in: navBar, window: window)
            )
        }

        // 1. source 相册：空（0 控件 + 0 右侧 PlatterView）-> 非空 -> 进入多选 -> 取消多选回到非空态
        var snap = try pumpAndInspect()
        XCTAssertTrue(
            snap.trailing.isEmpty,
            "source 空相册顶栏不应有右侧控件。\n\(describeNavBar(snap.navBar, navController: snap.navController))"
        )
        XCTAssertEqual(
            snap.platters,
            0,
            "source 空相册顶栏不应留右侧空玻璃胶囊。\n\(describeNavBar(snap.navBar, navController: snap.navController))"
        )

        drive.hasItems = true
        snap = try pumpAndInspect()
        XCTAssertEqual(
            snap.trailing.count,
            1,
            "source 相册 hasItems false -> true 后必须渲染非零高度的更多菜单控件。\n\(describeNavBar(snap.navBar, navController: snap.navController))"
        )
        XCTAssertEqual(snap.trailing.first?.hasMenu, true, "source 非空相册右侧唯一控件应为 Menu")
        if let menuHeight = snap.trailing.first?.frameInWindow.height {
            XCTAssertGreaterThan(menuHeight, 10, "顶栏菜单控件高度不得塌陷为 0")
        }
        XCTAssertGreaterThanOrEqual(
            snap.platters,
            1,
            "source 非空相册顶栏应渲染可见玻璃胶囊。\n\(describeNavBar(snap.navBar, navController: snap.navController))"
        )

        drive.multiSelectActive = true
        snap = try pumpAndInspect()
        XCTAssertEqual(
            snap.trailing.count,
            1,
            "进入多选后必须渲染取消按钮。\n\(describeNavBar(snap.navBar, navController: snap.navController))"
        )
        XCTAssertEqual(snap.trailing.first?.hasMenu, false, "多选态取消按钮不是 Menu")

        drive.multiSelectActive = false
        snap = try pumpAndInspect()
        XCTAssertEqual(
            snap.trailing.count,
            1,
            "退出多选回到非空 source 相册后必须恢复渲染更多菜单。\n\(describeNavBar(snap.navBar, navController: snap.navController))"
        )
        XCTAssertEqual(snap.trailing.first?.hasMenu, true, "退出多选后右侧唯一控件应恢复为 Menu")
        if let menuHeight = snap.trailing.first?.frameInWindow.height {
            XCTAssertGreaterThan(menuHeight, 10, "退出多选恢复的顶栏菜单控件高度不得塌陷为 0")
        }

        // 2. shared 普通成员相册：空态只有 + -> 有图态同时有 + 与 ... -> 进入多选 -> 退出多选恢复 + 与 ...
        drive.permissions = memberOnline
        drive.hasItems = false
        drive.multiSelectActive = false
        snap = try pumpAndInspect()
        XCTAssertEqual(snap.trailing.count, 1, "shared 成员空相册应展示 + 按钮")
        XCTAssertEqual(snap.trailing.first?.hasMenu, false, "shared 成员空相册只有 + 按钮（非 Menu）")

        drive.hasItems = true
        snap = try pumpAndInspect()
        XCTAssertEqual(
            snap.trailing.count,
            2,
            "shared 成员非空相册必须同时展示 + 与 ... 两个独立控件。\n\(describeNavBar(snap.navBar, navController: snap.navController))"
        )
        if snap.trailing.count == 2 {
            let addCtrl = snap.trailing[0]
            let menuCtrl = snap.trailing[1]
            XCTAssertFalse(addCtrl.hasMenu, "左侧第 1 个控件应为 + 按钮")
            XCTAssertTrue(menuCtrl.hasMenu, "右侧第 2 个控件应为 ... 菜单")
            XCTAssertLessThan(addCtrl.frameInWindow.midX, menuCtrl.frameInWindow.midX, "+ 按钮应位于 ... 菜单左侧")
        }
        XCTAssertGreaterThanOrEqual(
            snap.platters,
            1,
            "shared 成员非空相册顶栏应渲染可见玻璃胶囊。\n\(describeNavBar(snap.navBar, navController: snap.navController))"
        )

        drive.multiSelectActive = true
        snap = try pumpAndInspect()
        XCTAssertEqual(snap.trailing.count, 1, "shared 成员进入多选后只渲染取消按钮")
        XCTAssertEqual(snap.trailing.first?.hasMenu, false, "shared 成员多选取消按钮非 Menu")

        drive.multiSelectActive = false
        snap = try pumpAndInspect()
        XCTAssertEqual(
            snap.trailing.count,
            2,
            "shared 成员退出多选后必须恢复 + 与 ... 两个控件。\n\(describeNavBar(snap.navBar, navController: snap.navController))"
        )
        if snap.trailing.count == 2 {
            XCTAssertFalse(snap.trailing[0].hasMenu, "恢复后左侧第 1 个控件应为 + 按钮")
            XCTAssertTrue(snap.trailing[1].hasMenu, "恢复后右侧第 2 个控件应为 ... 菜单")
            XCTAssertLessThan(snap.trailing[0].frameInWindow.midX, snap.trailing[1].frameInWindow.midX)
        }

        // 3. shared 创建者空相册：同时渲染独立 + 与 ... 且 + 在 ... 左侧
        drive.permissions = creatorOnline
        drive.hasItems = false
        drive.multiSelectActive = false
        snap = try pumpAndInspect()
        XCTAssertEqual(
            snap.trailing.count,
            2,
            "shared 创建者空相册应同时展示 + 与 ... 两个控件。\n\(describeNavBar(snap.navBar, navController: snap.navController))"
        )
        if snap.trailing.count == 2 {
            XCTAssertFalse(snap.trailing[0].hasMenu, "左侧第 1 个控件应为 + 按钮")
            XCTAssertTrue(snap.trailing[1].hasMenu, "右侧第 2 个控件应为 ... 菜单")
            XCTAssertLessThan(snap.trailing[0].frameInWindow.midX, snap.trailing[1].frameInWindow.midX)
        }
    }

    func testSharedAlbumPickerRowAndBatchActionButtonExposeFullWidthHitArea() throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )
        let suiteName = "ppass.tests.picker-hit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            L.reset()
        }
        L.apply(.zh, defaults: defaults)

        let albums = [
            AlbumSummaryV2(albumId: "s1", kind: AlbumKind.shared, ownerDevice: "dev-me", name: "A", itemCount: 1),
            AlbumSummaryV2(albumId: "s2", kind: AlbumKind.shared, ownerDevice: "dev-me", name: "Family", itemCount: 5),
        ]

        // 1. 真实挂载 SharedAlbumPickerSheet，校验 UICollectionView 渲染行数、宽度与最小行高
        let sheet = SharedAlbumPickerSheet(sharedAlbums: albums) { _ in }
        let sheetHost = UIHostingController(rootView: sheet)
        let sheetWindow = UIWindow(windowScene: scene)
        sheetWindow.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        sheetWindow.rootViewController = sheetHost
        sheetWindow.makeKeyAndVisible()
        defer { teardownHostedWindow(sheetHost, sheetWindow) }

        pumpHostedLayout(sheetHost, in: sheetWindow, duration: 0.35)

        let cv = try XCTUnwrap(firstCollectionView(in: sheetHost.view), "SharedAlbumPickerSheet 必须渲染 List (UICollectionView)")
        cv.layoutIfNeeded()
        XCTAssertEqual(cv.numberOfItems(inSection: 0), 2)
        let cell0 = try XCTUnwrap(cv.cellForItem(at: IndexPath(item: 0, section: 0)))
        XCTAssertGreaterThan(cell0.frame.width, 300, "选择器行宽度应占满分组列表")
        XCTAssertGreaterThanOrEqual(cell0.frame.height, PPUI.Layout.rowMinHeight, "选择器行高应满足最小点击区")
        let renderedTexts = collectRenderedTexts(in: sheetHost.view)
        XCTAssertTrue(renderedTexts.contains { $0.contains("选择公共相册") }, "选择器顶栏标题应渲染，实际：\(renderedTexts)")

        // 2. 校验 BatchActionBar 内每个操作按钮均具备 maxWidth == .infinity 与包在 VStack 外层的 .contentShape(Rectangle())，并能正确触发回调
        var saveCount = 0
        var shareCount = 0
        var addCount = 0
        var removeCount = 0
        let barTree = BatchActionBar(
            selectedCount: 2,
            busy: false,
            busyStatus: nil,
            canAddToShared: true,
            canRemoveFromAlbum: true,
            onSave: { saveCount += 1 },
            onShare: { shareCount += 1 },
            onAddToShared: { addCount += 1 },
            onRemoveFromAlbum: { removeCount += 1 }
        ).body

        for (label, trigger) in [
            ("存回相册", { XCTAssertEqual(saveCount, 1) }),
            ("分享", { XCTAssertEqual(shareCount, 1) }),
            ("加入相册", { XCTAssertEqual(addCount, 1) }),
            ("移出相册", { XCTAssertEqual(removeCount, 1) }),
        ] {
            let btn = try XCTUnwrap(findButton(in: barTree, labeled: label), "BatchActionBar 缺少按钮 \(label)")
            let btnLabel = try XCTUnwrap(Mirror(reflecting: btn).children.first(where: { $0.label == "label" })?.value)
            XCTAssertTrue(
                viewTreeHasInfiniteMaxWidthFrame(btnLabel, requireLeading: false),
                "BatchActionBar[\(label)] 必须设置 .frame(maxWidth: .infinity) 撑满分配宽度"
            )
            XCTAssertTrue(
                viewTreeHasContentShapeRectangleWrapping(btnLabel, innerTypePrefixes: ["VStack"]),
                "BatchActionBar[\(label)] 必须在外层声明 .contentShape(Rectangle()) 包裹整列 VStack"
            )
            let action = try XCTUnwrap(findButtonAction(in: btn, labeled: label))
            action()
            trigger()
        }

        // 3. 核查 SharedAlbumPickerRow 真实宿主测量宽度、全宽 leading 布局 + 包裹 HStack/Spacer 的 .contentShape(Rectangle()) 及点击回调
        var pickedFromRow: [AlbumSummaryV2] = []
        let rowView = SharedAlbumPickerRow(album: albums[0]) { picked in
            pickedFromRow.append(picked)
        }
        let fittedHost = UIHostingController(rootView: rowView)
        let fittedSize = fittedHost.sizeThatFits(in: CGSize(width: 343, height: 70))
        XCTAssertGreaterThanOrEqual(fittedSize.width, 340, "SharedAlbumPickerRow 在 343pt 容器下必须横向铺满，实际：\(fittedSize.width)")
        XCTAssertGreaterThan(fittedSize.height, 0, "SharedAlbumPickerRow 测量高度必须非零")

        let rowTree = rowView.body
        let rowBtn = try XCTUnwrap(findButton(in: rowTree, labeled: "A"), "SharedAlbumPickerRow 缺少行 Button")
        let rowLabel = try XCTUnwrap(Mirror(reflecting: rowBtn).children.first(where: { $0.label == "label" })?.value)
        XCTAssertTrue(
            viewTreeHasInfiniteMaxWidthFrame(rowLabel, requireLeading: true),
            "瑕疵 A：SharedAlbumPickerRow 必须设置 .frame(maxWidth: .infinity, alignment: .leading) 铺满整行"
        )
        XCTAssertTrue(
            viewTreeHasContentShapeRectangleWrapping(rowLabel, innerTypePrefixes: ["HStack", "Spacer"]),
            "瑕疵 A：SharedAlbumPickerRow 必须声明 .contentShape(Rectangle()) 包裹整行 HStack 与 Spacer，消除空白点击死区"
        )
        let rowAction = try XCTUnwrap(findButtonAction(in: rowBtn, labeled: "A"))
        rowAction()
        XCTAssertEqual(pickedFromRow.map(\.albumId), ["s1"], "触发行按钮回调必须精准选中目标相册")
    }

    func testAlbumDetailTopBarActionsTruthTableAndToolbarViewHierarchy() throws {
        let creatorOnline = AlbumProjection.permissions(
            for: AlbumSummaryV2(albumId: "s1", kind: AlbumKind.shared, ownerDevice: "dev-me", name: "Trip"),
            localNodeId: "dev-me",
            isOnline: true
        )
        let memberOnline = AlbumProjection.permissions(
            for: AlbumSummaryV2(albumId: "s2", kind: AlbumKind.shared, ownerDevice: "dev-other", name: "Family"),
            localNodeId: "dev-me",
            isOnline: true
        )
        let sourceOnline = AlbumProjection.permissions(
            for: AlbumSummaryV2(albumId: "m1", kind: AlbumKind.source, ownerDevice: "dev-me", name: "Camera"),
            localNodeId: "dev-me",
            isOnline: true
        )

        let a1 = AlbumProjection.detailTopBarActions(permissions: creatorOnline, hasItems: true, multiSelectActive: false)
        XCTAssertEqual(a1, AlbumDetailTopBarActions(showAddPhotos: true, showMoreMenu: true, menuShowSelect: true, menuShowRename: true, menuShowDelete: true))

        let a2 = AlbumProjection.detailTopBarActions(permissions: memberOnline, hasItems: true, multiSelectActive: false)
        XCTAssertEqual(a2, AlbumDetailTopBarActions(showAddPhotos: true, showMoreMenu: true, menuShowSelect: true, menuShowRename: false, menuShowDelete: false))

        let a3 = AlbumProjection.detailTopBarActions(permissions: sourceOnline, hasItems: true, multiSelectActive: false)
        XCTAssertEqual(a3, AlbumDetailTopBarActions(showAddPhotos: false, showMoreMenu: true, menuShowSelect: true, menuShowRename: false, menuShowDelete: false))

        let a4 = AlbumProjection.detailTopBarActions(permissions: creatorOnline, hasItems: true, multiSelectActive: true)
        XCTAssertEqual(a4, AlbumDetailTopBarActions(showAddPhotos: false, showMoreMenu: false, menuShowSelect: false, menuShowRename: false, menuShowDelete: false))

        // 离线状态下写权限均禁用，但顶栏按钮与更多菜单入口投影与在线一致（点击时触发离线提示）。
        let creatorOffline = AlbumProjection.permissions(
            for: AlbumSummaryV2(albumId: "s1", kind: AlbumKind.shared, ownerDevice: "dev-me", name: "Trip"),
            localNodeId: "dev-me",
            isOnline: false
        )
        let memberOffline = AlbumProjection.permissions(
            for: AlbumSummaryV2(albumId: "s2", kind: AlbumKind.shared, ownerDevice: "dev-other", name: "Family"),
            localNodeId: "dev-me",
            isOnline: false
        )
        let sourceOffline = AlbumProjection.permissions(
            for: AlbumSummaryV2(albumId: "m1", kind: AlbumKind.source, ownerDevice: "dev-me", name: "Camera"),
            localNodeId: "dev-me",
            isOnline: false
        )
        XCTAssertFalse(creatorOffline.canAddItems || creatorOffline.canRename || creatorOffline.canDelete)
        XCTAssertFalse(memberOffline.canAddItems || memberOffline.canRename || memberOffline.canDelete)
        XCTAssertFalse(sourceOffline.canAddItems || sourceOffline.canRename || sourceOffline.canDelete)
        XCTAssertEqual(
            AlbumProjection.detailTopBarActions(permissions: creatorOffline, hasItems: false, multiSelectActive: false),
            AlbumDetailTopBarActions(showAddPhotos: true, showMoreMenu: true, menuShowSelect: false, menuShowRename: true, menuShowDelete: true)
        )
        XCTAssertEqual(
            AlbumProjection.detailTopBarActions(permissions: creatorOffline, hasItems: true, multiSelectActive: false),
            AlbumDetailTopBarActions(showAddPhotos: true, showMoreMenu: true, menuShowSelect: true, menuShowRename: true, menuShowDelete: true)
        )
        XCTAssertEqual(
            AlbumProjection.detailTopBarActions(permissions: memberOffline, hasItems: false, multiSelectActive: false),
            AlbumDetailTopBarActions(showAddPhotos: true, showMoreMenu: false, menuShowSelect: false, menuShowRename: false, menuShowDelete: false)
        )
        XCTAssertEqual(
            AlbumProjection.detailTopBarActions(permissions: memberOffline, hasItems: true, multiSelectActive: false),
            AlbumDetailTopBarActions(showAddPhotos: true, showMoreMenu: true, menuShowSelect: true, menuShowRename: false, menuShowDelete: false)
        )
        XCTAssertEqual(
            AlbumProjection.detailTopBarActions(permissions: sourceOffline, hasItems: false, multiSelectActive: false),
            AlbumDetailTopBarActions(showAddPhotos: false, showMoreMenu: false, menuShowSelect: false, menuShowRename: false, menuShowDelete: false)
        )
        XCTAssertEqual(
            AlbumProjection.detailTopBarActions(permissions: sourceOffline, hasItems: true, multiSelectActive: false),
            AlbumDetailTopBarActions(showAddPhotos: false, showMoreMenu: true, menuShowSelect: true, menuShowRename: false, menuShowDelete: false)
        )

        let suiteName = "ppass.tests.toolbar.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            L.reset()
        }
        L.apply(.zh, defaults: defaults)

        var selectTapped = 0
        let menuZh = AlbumDetailMoreMenuItems(
            actions: a1,
            onEnterMultiSelect: { selectTapped += 1 },
            onRename: {},
            onDelete: {}
        ).body
        XCTAssertTrue(viewTreeContainsText(menuZh, "选择"), "更多菜单必须包含「选择」")
        XCTAssertTrue(viewTreeContainsText(menuZh, "重命名"), "更多菜单必须包含「重命名」")
        XCTAssertTrue(viewTreeContainsText(menuZh, "删除相册"), "更多菜单必须包含「删除相册」")
        // 「添加照片」只作为顶栏 + 按钮的 accessibilityLabel，不应以 Menu label（Label + photo.badge.plus）重复塞进 ... 菜单
        XCTAssertFalse(viewTreeContainsText(menuZh, "photo.badge.plus"), "INV-2: 「添加照片」已露到顶栏 +，不应再重复藏进 ... 菜单")

        let selectAction = try XCTUnwrap(findButtonAction(in: menuZh, labeled: "选择"))
        selectAction()
        XCTAssertEqual(selectTapped, 1)

        L.apply(.en, defaults: defaults)
        let menuEn = AlbumDetailMoreMenuItems(
            actions: a1,
            onEnterMultiSelect: {},
            onRename: {},
            onDelete: {}
        ).body
        XCTAssertTrue(viewTreeContainsText(menuEn, "Select"))
        XCTAssertTrue(viewTreeContainsText(menuEn, "Rename"))
        XCTAssertTrue(viewTreeContainsText(menuEn, "Delete album"))
    }

    func testNavBarSubtreeVisibilityAllowsNonClippingZeroSizedPassThroughAncestors() {
        let navBar = UINavigationBar(frame: CGRect(x: 0, y: 0, width: 393, height: 54))
        let passThrough = UIView(frame: .zero)
        passThrough.clipsToBounds = false
        let control = UIView(frame: CGRect(x: 333, y: 4, width: 30, height: 36))
        navBar.addSubview(passThrough)
        passThrough.addSubview(control)

        // 1. 模拟 iOS 27 `_UIInheritedView (0x0, clipsToBounds == false)`：不得误判可见子控件不可见
        XCTAssertTrue(
            isNavBarSubtreeVisible(control, in: navBar),
            "非裁剪 0x0 透传祖先不应拦截可见的 30x36 子控件"
        )

        // 2. 当 0x0 祖先开启 clipsToBounds 时，子控件应被裁剪为不可见
        passThrough.clipsToBounds = true
        XCTAssertFalse(
            isNavBarSubtreeVisible(control, in: navBar),
            "开启 clipsToBounds 的 0x0 祖先必须判定子控件不可见"
        )

        // 3. 当祖先为非零尺寸但开启 clipsToBounds 且裁剪区域与子控件（x=333）不相交时，返回 false
        passThrough.frame = CGRect(x: 0, y: 0, width: 100, height: 44)
        XCTAssertFalse(
            isNavBarSubtreeVisible(control, in: navBar),
            "被 clipsToBounds 祖先裁剪出视口的子控件必须判定不可见"
        )

        // 4. 关闭裁剪后，目标控件自身高度塌陷为 0 时仍返回 false
        passThrough.clipsToBounds = false
        control.frame = CGRect(x: 333, y: 4, width: 30, height: 0)
        XCTAssertFalse(
            isNavBarSubtreeVisible(control, in: navBar),
            "自身高度为 0 的目标控件必须判定不可见"
        )
    }

    func testSharedAlbumPickerOpensImmediatelyFromCacheAndSilentlyRefreshes() async throws {
        let cached = [
            AlbumSummaryV2(albumId: "s1", kind: AlbumKind.shared, ownerDevice: "me", name: "Cached Trip", updatedAt: 10),
        ]
        let refreshed = [
            AlbumSummaryV2(albumId: "s1", kind: AlbumKind.shared, ownerDevice: "me", name: "Cached Trip", updatedAt: 10),
            AlbumSummaryV2(albumId: "s2", kind: AlbumKind.shared, ownerDevice: "me", name: "Fresh Album", updatedAt: 20),
        ]
        let gate = AsyncSuspensionGate()
        let service = GatedAlbumService(cached: cached, remote: refreshed, gate: gate)
        let controller = SharedAlbumPickerController()

        // 1. 离线拦截：提示离线且不弹窗
        let offlineErr = controller.open(albums: service, localNodeId: "me", isOnline: false)
        XCTAssertNotNil(offlineErr)
        XCTAssertFalse(controller.isPresented)

        // 2. 在线点击「加入相册」：listAlbums() 尚未返回前，弹窗已秒开并展示 cachedAlbums()
        let onlineErr = controller.open(albums: service, localNodeId: "me", isOnline: true)
        XCTAssertNil(onlineErr)
        XCTAssertTrue(controller.isPresented, "INV-4: 点击加入相册必须立即秒弹选择器，不能等 listAlbums() 返回")
        XCTAssertTrue(controller.refreshing)
        XCTAssertEqual(controller.sharedAlbums.map(\.name), ["Cached Trip"])

        // 3. 放行后台 listAlbums() 后等待刷新 task 完成，验证静默更新列表并结束 refreshing
        await gate.waitUntilWaiting()
        await gate.release()
        await controller.waitForRefresh()
        XCTAssertFalse(controller.refreshing)
        XCTAssertEqual(controller.sharedAlbums.map(\.name), ["Fresh Album", "Cached Trip"])
    }

    func testSharedAlbumPickerOlderRefreshDoesNotClearNewerRefreshingState() async throws {
        let gateA = AsyncSuspensionGate()
        let gateB = AsyncSuspensionGate()
        let gateC = AsyncSuspensionGate()
        let cachedA = [AlbumSummaryV2]()
        let remoteA = [AlbumSummaryV2(albumId: "stale-a", kind: AlbumKind.shared, ownerDevice: "me", name: "Stale A", updatedAt: 1)]
        let cachedB = [AlbumSummaryV2]()
        let remoteB = [AlbumSummaryV2(albumId: "fresh-b", kind: AlbumKind.shared, ownerDevice: "me", name: "Fresh B", updatedAt: 2)]
        let service = SequencedDualGateAlbumService(
            batches: [
                .init(cached: cachedA, remote: remoteA, gate: gateA, shouldFail: false),
                .init(cached: cachedB, remote: remoteB, gate: gateB, shouldFail: false),
                .init(cached: cachedB, remote: [], gate: gateC, shouldFail: true),
            ]
        )
        let controller = SharedAlbumPickerController()

        // 1. 打开第 1 代（请求 A 挂起，cache 为空）
        XCTAssertNil(controller.open(albums: service, localNodeId: "me", isOnline: true))
        let genA = controller.refreshGeneration
        XCTAssertTrue(controller.refreshing)
        await gateA.waitUntilWaiting()

        // 2. 快速关闭并重新打开第 2 代（请求 B 挂起中）
        controller.dismiss()
        XCTAssertNil(controller.open(albums: service, localNodeId: "me", isOnline: true))
        let genB = controller.refreshGeneration
        XCTAssertTrue(controller.isPresented)
        XCTAssertTrue(controller.refreshing)
        await gateB.waitUntilWaiting()

        // 3. 放行旧请求 A 并确定性等待 A 退出（包含其 defer）：绝不可将正在加载的 B 错设为 refreshing = false，也不能覆盖列表
        await gateA.release()
        await controller.waitForGeneration(genA)
        XCTAssertTrue(controller.refreshing, "旧代次刷新结束后不得清除新代次 B 的 refreshing 加载态")
        XCTAssertTrue(controller.sharedAlbums.isEmpty, "旧代次结果不得覆盖当前代次列表")

        // 4. 放行当前请求 B：正常更新列表并清掉 refreshing
        await gateB.release()
        await controller.waitForGeneration(genB)
        XCTAssertFalse(controller.refreshing)
        XCTAssertEqual(controller.sharedAlbums.map(\.name), ["Fresh B"])

        // 5. 当前代次请求失败：仍须正常清除 refreshing
        controller.dismiss()
        XCTAssertNil(controller.open(albums: service, localNodeId: "me", isOnline: true))
        let genC = controller.refreshGeneration
        XCTAssertTrue(controller.refreshing)
        await gateC.waitUntilWaiting()
        await gateC.release()
        await controller.waitForGeneration(genC)
        XCTAssertFalse(controller.refreshing)
    }

    func testBatchActionBarRendersBusyIndicatorAndBilingualProgressTexts() throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )
        let suiteName = "ppass.tests.batchbar.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            L.reset()
        }

        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 240)
        defer { window.isHidden = true }

        func measureHeight(busy: Bool, status: BatchBusyStatus?, lang: AppLanguage) -> (height: CGFloat, tree: Any) {
            L.apply(lang, defaults: defaults)
            let view = BatchActionBar(
                selectedCount: 5,
                busy: busy,
                busyStatus: status,
                canAddToShared: true,
                canRemoveFromAlbum: true,
                onSave: {},
                onShare: {},
                onAddToShared: {},
                onRemoveFromAlbum: {}
            )
            let host = UIHostingController(rootView: view)
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            let height = host.sizeThatFits(in: CGSize(width: 393, height: 400)).height
            return (height, view.body)
        }

        let idle = measureHeight(busy: false, status: nil, lang: .zh)
        XCTAssertFalse(viewTreeContainsType(idle.tree, prefix: "ProgressView"))

        func assertBusyStatus(_ status: BatchBusyStatus, lang: AppLanguage, expected: String) {
            let rendered = measureHeight(busy: true, status: status, lang: lang)
            XCTAssertGreaterThan(
                rendered.height,
                idle.height,
                "busy 态工具栏必须显式展开状态/进度行（高度应大于 idle 态）"
            )
            XCTAssertTrue(
                viewTreeContainsType(rendered.tree, prefix: "ProgressView"),
                "busy 态工具栏必须渲染 ProgressView 加载指示器"
            )
            XCTAssertTrue(
                viewTreeContainsText(rendered.tree, expected),
                "未找到预期文案 \(expected)"
            )
        }

        assertBusyStatus(.saving(completed: 2, total: 10), lang: .zh, expected: "正在存回 2/10")
        assertBusyStatus(.sharing(completed: 3, total: 8), lang: .zh, expected: "正在准备分享 3/8")
        assertBusyStatus(.addingToAlbum, lang: .zh, expected: "正在加入相册…")
        assertBusyStatus(.removingFromAlbum, lang: .zh, expected: "正在移出…")

        assertBusyStatus(.saving(completed: 2, total: 10), lang: .en, expected: "Saving 2/10")
        assertBusyStatus(.sharing(completed: 3, total: 8), lang: .en, expected: "Preparing to share 3/8")
        assertBusyStatus(.addingToAlbum, lang: .en, expected: "Adding to album…")
        assertBusyStatus(.removingFromAlbum, lang: .en, expected: "Removing…")
    }

    func testThumbGridKeepsSquareAspectRatioForLandscapePortraitAnd9x16Video() {
        XCTAssertEqual(Thumb.tileAspectRatio(width: 1920, height: 1080), 1)
        XCTAssertEqual(Thumb.tileAspectRatio(width: 1080, height: 1440), 1)
        XCTAssertEqual(Thumb.tileAspectRatio(width: 1080, height: 1920), 1)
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

        var base = FlowFetchRequest(queueSequence: 1, captureAtMs: 123, pairGroupId: "g",
                                    pairRole: "companion", pairKind: "live_photo", pairPrimaryHash: "hash")
        let folder = resolver.enrich(base, bucketId: ScopeKey.encode(albums: ["folder:f1"], capturedAtMs: 123))
        let wire = try JSONDecoder().decode(FlowFetchRequest.self, from: JSONEncoder().encode(folder))
        base.sourceKind = "folder"
        base.sourceAlbum = "Work Scans"
        XCTAssertEqual(wire, base)
        XCTAssertEqual(resolver.enrich(base, bucketId: "folder:unknown").sourceKind, "folder")
        XCTAssertEqual(resolver.enrich(base, bucketId: nil), base)
        let library = resolver.enrich(base, bucketId: "trip")
        XCTAssertEqual(library.sourceKind, "library")
        XCTAssertEqual(library.sourceAlbum, "Kyoto 2026")
        base.source = "picked"
        let picked = resolver.enrich(base, bucketId: "folder:f1")
        XCTAssertEqual(picked.sourceKind, "picked")
        XCTAssertNil(picked.sourceAlbum)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(picked)) as? [String: Any])
        XCTAssertNil(json["source_album"])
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

    // MARK: - #2253 (D#2243) 我的相册只读副标题与「备份范围 ›」直达入口

    /// 真组件渲染 + 点击回调 + 中英双语 + 跨 Tab 跳备份范围页链路验证。
    /// 反证：若撤回副标题新文案、删掉 `MyAlbumsSectionHeaderView` 中的「备份范围 ›」按钮或断开 `openScopeEditor()`，以下断言必红。
    func testMyAlbumsHeaderRendersBilingualCopyAndScopeButtonOpensBackupScope() throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )
        let suiteName = "ppass.tests.albums.scope.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            L.reset()
        }

        let app = AppModel(backend: FakeBackend.make(.normal), languageStore: AppLanguageStore(userDefaults: defaults))
        app.setLanguage(.zh)
        app.tab = .albums

        let host = UIHostingController(rootView: RootView().environmentObject(app))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func pumpLayout() {
            host.view.frame = window.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        }

        pumpLayout()

        // 1) 中文界面：验证 Albums Tab 真挂载 + AlbumsScreen 生产工厂构造的分组头实际渲染文案与按钮回调
        let zhTabTexts = collectRenderedTexts(in: host.view)
        XCTAssertTrue(zhTabTexts.contains("相册"), "相册 Tab 顶栏应渲染「相册」，实际：\(zhTabTexts)")

        let screen = AlbumsScreen()
        let emptySections = AlbumSections(shared: [], mine: [])
        let zhSectionsTree = screen.sectionsContent(app: app, sections: emptySections)
        let zhHeader = try XCTUnwrap(
            findMyAlbumsHeader(in: zhSectionsTree),
            "AlbumsScreen 必须渲染 MyAlbumsSectionHeaderView（若回退为纯标题则此处必红）"
        ).body
        XCTAssertTrue(viewTreeContainsText(zhHeader, "我的相册"), "分组头必须渲染中文标题「我的相册」")
        XCTAssertTrue(
            viewTreeContainsText(zhHeader, "按手机备份范围自动生成，增删请到备份范围调整"),
            "分组头必须渲染中文只读副标题"
        )
        XCTAssertTrue(viewTreeContainsText(zhHeader, "chevron.right"), "入口按钮必须带 chevron.right 指示图标")
        let zhScopeAction = try XCTUnwrap(
            findButtonAction(in: zhHeader, labeled: "备份范围"),
            "我的相册标题右侧必须渲染「备份范围 ›」按钮"
        )

        // 冷路径触发按钮回调：从相册 Tab 切到备份 Tab 并由 SettingsScreen 消费 wantsScopeEditor 推入 .bucket
        zhScopeAction()
        pumpLayout()

        XCTAssertEqual(app.tab, .settings, "点击「备份范围 ›」后应切到备份 Tab")
        XCTAssertFalse(app.wantsScopeEditor, "SettingsScreen 挂载后应立即消费 wantsScopeEditor")
        XCTAssertEqual(app.settingsPath, [.bucket], "冷路径从相册 Tab 跳入应直接推入备份范围选择页 .bucket")
        let zhBucketTexts = collectRenderedTexts(in: host.view)
        XCTAssertTrue(zhBucketTexts.contains("备份范围"), "推入后导航栏应渲染「备份范围」，实际：\(zhBucketTexts)")

        // 2) 英文界面 + 热路径：备份 Tab 曾停留在 .more，切回相册 Tab 并切英文后再点「Backup range ›」
        app.settingsPath = [.more]
        app.tab = .albums
        app.setLanguage(.en)
        pumpLayout()

        let enTabTexts = collectRenderedTexts(in: host.view)
        XCTAssertTrue(enTabTexts.contains("Albums"), "切到英文后相册 Tab 顶栏应渲染 Albums，实际：\(enTabTexts)")

        let enSectionsTree = screen.sectionsContent(app: app, sections: emptySections)
        let enHeader = try XCTUnwrap(
            findMyAlbumsHeader(in: enSectionsTree),
            "英文界面 AlbumsScreen 必须渲染 MyAlbumsSectionHeaderView"
        ).body
        XCTAssertTrue(viewTreeContainsText(enHeader, "My albums"), "英文分组头必须渲染 My albums")
        XCTAssertTrue(
            viewTreeContainsText(
                enHeader,
                "Generated automatically from your phone's backup range. Add or remove albums in Backup range."
            ),
            "英文分组头必须渲染同步后的只读副标题"
        )
        let enScopeAction = try XCTUnwrap(
            findButtonAction(in: enHeader, labeled: "Backup range"),
            "英文界面标题右侧必须渲染 Backup range 按钮"
        )

        enScopeAction()
        pumpLayout()

        XCTAssertEqual(app.tab, .settings, "热路径点击 Backup range 应切回备份 Tab")
        XCTAssertFalse(app.wantsScopeEditor)
        XCTAssertEqual(app.settingsPath, [.bucket], "热路径从相册 Tab 跳入应替换旧路径并直达 .bucket")
        let enBucketTexts = collectRenderedTexts(in: host.view)
        XCTAssertTrue(enBucketTexts.contains("Backup range"), "英文推入后导航栏应渲染 Backup range，实际：\(enBucketTexts)")
    }

    func testLiveAlbumServiceStaleAndCancelledRefreshDoNotOverwriteNewerOfflineCache() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ppass-live-albums-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let index = try OfflineMetadataIndex(directory: dir)
        let timeline = LiveTimeline(client: { nil }, myNodeId: { nil }, fetchBlob: { _, _, _ in "" }, logger: NoopLogger())

        let gateOld = AsyncSuspensionGate()
        let gateNew = AsyncSuspensionGate()
        let gateCancel = AsyncSuspensionGate()
        let counterLock = NSLock()
        var callCount = 0

        let oldReply = AlbumListReplyV2(
            albumsRev: 1,
            albums: [AlbumSummaryV2(albumId: "s-old", kind: AlbumKind.shared, ownerDevice: "dev", name: "Old", itemCount: 1)]
        )
        let newReply = AlbumListReplyV2(
            albumsRev: 2,
            albums: [AlbumSummaryV2(albumId: "s-new", kind: AlbumKind.shared, ownerDevice: "dev", name: "New", itemCount: 2)]
        )
        let cancelledReply = AlbumListReplyV2(
            albumsRev: 3,
            albums: [AlbumSummaryV2(albumId: "s-cancelled", kind: AlbumKind.shared, ownerDevice: "dev", name: "Cancelled", itemCount: 3)]
        )

        let service = LiveAlbumService(
            client: { nil },
            timeline: timeline,
            offlineIndex: index,
            logger: NoopLogger(),
            fetchListAlbums: {
                let idx: Int = counterLock.withLock {
                    callCount += 1
                    return callCount
                }
                switch idx {
                case 1:
                    await gateOld.awaitGate()
                    return oldReply
                case 2:
                    await gateNew.awaitGate()
                    return newReply
                default:
                    await gateCancel.awaitGate()
                    return cancelledReply
                }
            }
        )

        // 1. 旧刷新先发并挂起，新刷新后发先完成写入离线缓存，再放行旧刷新——旧响应不得覆盖新版离线缓存
        let oldTask = Task { try await service.listAlbums() }
        await gateOld.waitUntilWaiting()

        let newTask = Task { try await service.listAlbums() }
        await gateNew.waitUntilWaiting()
        await gateNew.release()
        _ = try await newTask.value
        XCTAssertEqual(try index.listAlbums().map(\.albumId), ["s-new"])

        await gateOld.release()
        _ = try await oldTask.value
        XCTAssertEqual(try index.listAlbums().map(\.albumId), ["s-new"], "被取代的旧 listAlbums 响应不得覆写新版离线相册缓存")

        // 2. 被取消的刷新在返回后也不得写入离线缓存
        let cancelTask = Task { try await service.listAlbums() }
        await gateCancel.waitUntilWaiting()
        cancelTask.cancel()
        await gateCancel.release()
        _ = try? await cancelTask.value
        XCTAssertEqual(try index.listAlbums().map(\.albumId), ["s-new"], "已取消的 listAlbums 任务不得写入离线相册缓存")
    }

    private struct NavBarTrailingControl {
        let frameInWindow: CGRect
        let hasMenu: Bool
        let className: String
    }

    private func pumpNaturalRunLoop(duration: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(duration))
    }

    private func pumpHostedLayout(_ host: UIViewController, in window: UIWindow, duration: TimeInterval = 0.05) {
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(duration))
        host.view.layoutIfNeeded()
    }

    private func teardownHostedWindow(_ host: UIViewController, _ window: UIWindow) {
        host.willMove(toParent: nil)
        window.rootViewController = nil
        window.isHidden = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    private func firstCollectionView(in root: UIView) -> UICollectionView? {
        if let cv = root as? UICollectionView { return cv }
        for sub in root.subviews {
            if let found = firstCollectionView(in: sub) { return found }
        }
        return nil
    }

    private func findNavigationBar(in root: UIView) -> UINavigationBar? {
        if let bar = root as? UINavigationBar { return bar }
        for sub in root.subviews {
            if let found = findNavigationBar(in: sub) { return found }
        }
        return nil
    }

    private func findNavigationController(in vc: UIViewController) -> UINavigationController? {
        if let nav = vc as? UINavigationController { return nav }
        for child in vc.children {
            if let found = findNavigationController(in: child) { return found }
        }
        return nil
    }

    private func accessibilityIdentifier(of node: AnyObject) -> String? {
        if let ident = node as? UIAccessibilityIdentification {
            return ident.accessibilityIdentifier
        }
        if let obj = node as? NSObject {
            let sel = NSSelectorFromString("accessibilityIdentifier")
            if obj.responds(to: sel) {
                return obj.perform(sel)?.takeUnretainedValue() as? String
            }
        }
        return nil
    }

    private func isNavBarSubtreeVisible(_ view: UIView, in navBar: UINavigationBar) -> Bool {
        guard !view.isHidden, view.alpha > 0.01, view.bounds.width > 0.5, view.bounds.height > 0.5 else {
            return false
        }
        var cur = view.superview
        while let v = cur {
            guard !v.isHidden, v.alpha > 0.01 else {
                return false
            }
            if v.clipsToBounds {
                guard v.bounds.width > 0.5, v.bounds.height > 0.5 else {
                    return false
                }
                let clipped = view.convert(view.bounds, to: v).intersection(v.bounds)
                guard !clipped.isNull, clipped.width > 0.5, clipped.height > 0.5 else {
                    return false
                }
            }
            if v === navBar {
                return true
            }
            cur = v.superview
        }
        return false
    }

    private func trailingNavBarControls(in navBar: UINavigationBar, window: UIWindow) -> [NavBarTrailingControl] {
        let navBarRect = navBar.convert(navBar.bounds, to: window)

        // 查找 NavigationBarPlatterContainer 内位于右侧且可见（不被裁剪或自身塌陷为 0）的真实交互控件
        var controls: [NavBarTrailingControl] = []
        func collectControls(in view: UIView) {
            if let btn = view as? UIButton {
                let rect = btn.convert(btn.bounds, to: window)
                if isNavBarSubtreeVisible(btn, in: navBar), rect.midX > navBarRect.midX {
                    controls.append(NavBarTrailingControl(
                        frameInWindow: rect,
                        hasMenu: btn.menu != nil || btn.showsMenuAsPrimaryAction || String(describing: type(of: btn)).contains("HostingUIButton"),
                        className: String(describing: type(of: btn))
                    ))
                }
                return
            }
            let typeName = String(describing: type(of: view))
            if (typeName.contains("ScrollPocketElementInteractionRepresentable") || typeName == "_UIInteractionView"),
               view.subviews.isEmpty {
                let rect = view.convert(view.bounds, to: window)
                if isNavBarSubtreeVisible(view, in: navBar), rect.midX > navBarRect.midX, rect.width >= 10, rect.height >= 10 {
                    controls.append(NavBarTrailingControl(
                        frameInWindow: rect,
                        hasMenu: false,
                        className: typeName
                    ))
                    return
                }
            }
            for sub in view.subviews {
                collectControls(in: sub)
            }
        }
        collectControls(in: navBar)
        return controls.sorted { $0.frameInWindow.minX < $1.frameInWindow.minX }
    }

    private func trailingPlatterCount(in navBar: UINavigationBar, window: UIWindow) -> Int {
        let navBarRect = navBar.convert(navBar.bounds, to: window)

        var count = 0
        func walk(_ view: UIView) {
            let typeName = String(describing: type(of: view))
            let isIOS26Platter = typeName == "PlatterView" || typeName.hasSuffix(".PlatterView")
            let isIOS27Glass = typeName == "UIPlatformGlassInteractionView" || typeName.hasSuffix(".UIPlatformGlassInteractionView")
            if isIOS26Platter || isIOS27Glass {
                let rect = view.convert(view.bounds, to: window)
                if isNavBarSubtreeVisible(view, in: navBar), rect.width > 1, rect.height > 1, rect.midX > navBarRect.midX {
                    count += 1
                }
                return
            }
            for sub in view.subviews {
                walk(sub)
            }
        }
        walk(navBar)
        return count
    }

    private func describeViewHierarchy(_ root: UIView) -> String {
        var lines: [String] = []
        var visited = Set<ObjectIdentifier>()
        func dumpNode(_ node: AnyObject, depth: Int) {
            let oid = ObjectIdentifier(node)
            guard visited.insert(oid).inserted else { return }
            let pad = String(repeating: "  ", count: depth)
            if let view = node as? UIView {
                let id = view.accessibilityIdentifier ?? "nil"
                let lbl = view.accessibilityLabel ?? "nil"
                let text = (view as? UILabel)?.text ?? ""
                var extra = ""
                if let btn = view as? UIButton {
                    extra = " btnTitle=\(btn.currentTitle ?? "nil") hasMenu=\(btn.menu != nil) showsMenu=\(btn.showsMenuAsPrimaryAction)"
                }
                lines.append("\(pad)\(type(of: view)) frame=\(view.frame) hidden=\(view.isHidden) alpha=\(view.alpha) clips=\(view.clipsToBounds) id=\(id) label=\(lbl) text=\(text)\(extra)")
                for sub in view.subviews {
                    dumpNode(sub, depth: depth + 1)
                }
            } else if let obj = node as? NSObject {
                let id = accessibilityIdentifier(of: obj) ?? "nil"
                let lbl = obj.accessibilityLabel ?? "nil"
                lines.append("\(pad)AX:\(type(of: obj)) axFrame=\(obj.accessibilityFrame) id=\(id) label=\(lbl)")
            }
            if let obj = node as? NSObject {
                if let elements = obj.accessibilityElements {
                    for child in elements {
                        dumpNode(child as AnyObject, depth: depth + 1)
                    }
                }
                let count = obj.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    for i in 0 ..< count {
                        if let child = obj.accessibilityElement(at: i) {
                            dumpNode(child as AnyObject, depth: depth + 1)
                        }
                    }
                }
            }
        }
        dumpNode(root, depth: 0)
        return lines.joined(separator: "\n")
    }

    private func describeNavBar(_ navBar: UINavigationBar, navController: UINavigationController?) -> String {
        var lines: [String] = []
        let items = navController?.topViewController?.navigationItem.rightBarButtonItems ?? []
        lines.append("rightBarButtonItems=\(items.count)")
        for (idx, item) in items.enumerated() {
            lines.append("  item[\(idx)] title=\(item.title ?? "nil") id=\(item.accessibilityIdentifier ?? "nil") label=\(item.accessibilityLabel ?? "nil") customView=\(String(describing: item.customView))")
        }
        lines.append(describeViewHierarchy(navBar))
        return lines.joined(separator: "\n")
    }

    private func findButton(in root: Any, labeled expectedLabel: String) -> Any? {
        let typeName = String(describing: type(of: root))
        let mirror = Mirror(reflecting: root)
        if typeName.hasPrefix("Button<"), viewTreeContainsText(root, expectedLabel) {
            return root
        }
        for child in mirror.children {
            if let found = findButton(in: child.value, labeled: expectedLabel) {
                return found
            }
        }
        return nil
    }

    private func viewTreeHasContentShapeRectangleWrapping(_ value: Any, innerTypePrefixes: [String]) -> Bool {
        let typeName = String(describing: type(of: value))
        let mirror = Mirror(reflecting: value)
        if typeName.hasPrefix("ModifiedContent<") {
            let modifier = mirror.children.first(where: { $0.label == "modifier" })?.value
            let content = mirror.children.first(where: { $0.label == "content" })?.value
            if let modifier, let content {
                let modName = String(describing: type(of: modifier))
                if modName.contains("ContentShapeModifier"),
                   modName.contains("Rectangle"),
                   innerTypePrefixes.allSatisfy({ viewTreeContainsType(content, prefix: $0) }) {
                    return true
                }
            }
        }
        for child in mirror.children {
            if viewTreeHasContentShapeRectangleWrapping(child.value, innerTypePrefixes: innerTypePrefixes) {
                return true
            }
        }
        return false
    }

    private func viewTreeHasInfiniteMaxWidthFrame(_ value: Any, requireLeading: Bool = false) -> Bool {
        let typeName = String(describing: type(of: value))
        let mirror = Mirror(reflecting: value)
        if typeName.hasPrefix("_FlexFrameLayout") {
            let maxWidthVal = mirror.children.first(where: { $0.label == "maxWidth" })?.value
            let isInfinite = (maxWidthVal as? CGFloat) == .infinity
            if isInfinite {
                if !requireLeading {
                    return true
                }
                if let alignment = mirror.children.first(where: { $0.label == "alignment" })?.value as? Alignment,
                   alignment == .leading {
                    return true
                }
            }
        }
        for child in mirror.children {
            if viewTreeHasInfiniteMaxWidthFrame(child.value, requireLeading: requireLeading) {
                return true
            }
        }
        return false
    }

    private func findMyAlbumsHeader(in root: Any) -> MyAlbumsSectionHeaderView? {
        if let header = root as? MyAlbumsSectionHeaderView { return header }
        for child in Mirror(reflecting: root).children {
            if let found = findMyAlbumsHeader(in: child.value) { return found }
        }
        return nil
    }

    private func viewTreeContainsText(_ value: Any, _ target: String) -> Bool {
        if let s = value as? String, s == target { return true }
        if let key = value as? LocalizedStringKey {
            let mirror = Mirror(reflecting: key)
            if let k = mirror.children.first(where: { $0.label == "key" })?.value as? String, k == target {
                return true
            }
        }
        for child in Mirror(reflecting: value).children {
            if viewTreeContainsText(child.value, target) { return true }
        }
        return false
    }

    private func viewTreeContainsType(_ value: Any, prefix: String) -> Bool {
        if String(describing: type(of: value)).hasPrefix(prefix) { return true }
        for child in Mirror(reflecting: value).children {
            if viewTreeContainsType(child.value, prefix: prefix) { return true }
        }
        return false
    }

    private func findButtonAction(in root: Any, labeled expectedLabel: String) -> (@MainActor () -> Void)? {
        let typeName = String(describing: type(of: root))
        let mirror = Mirror(reflecting: root)
        if typeName.hasPrefix("Button<"),
           viewTreeContainsText(root, expectedLabel),
           let actionObj = mirror.children.first(where: { $0.label == "action" })?.value {
            let closureVal = Mirror(reflecting: actionObj).children.first(where: { $0.label == "closure" })?.value
            if let fn = closureVal as? (@MainActor () -> Void) {
                return fn
            }
            if let fn = closureVal as? (() -> Void) {
                return { fn() }
            }
        }
        for child in mirror.children {
            if let found = findButtonAction(in: child.value, labeled: expectedLabel) {
                return found
            }
        }
        return nil
    }

    private func collectRenderedTexts(in root: UIView) -> [String] {
        var result: [String] = []
        var visited = Set<ObjectIdentifier>()

        func walk(_ node: AnyObject) {
            let oid = ObjectIdentifier(node)
            guard visited.insert(oid).inserted else { return }
            if let label = node as? UILabel, let text = label.text, !text.isEmpty {
                result.append(text)
            }
            if let obj = node as? NSObject {
                if let a11y = obj.accessibilityLabel, !a11y.isEmpty {
                    result.append(a11y)
                }
                if let elements = obj.accessibilityElements {
                    for child in elements {
                        walk(child as AnyObject)
                    }
                }
                let count = obj.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    for i in 0 ..< count {
                        if let child = obj.accessibilityElement(at: i) {
                            walk(child as AnyObject)
                        }
                    }
                }
            }
            if let view = node as? UIView {
                for sub in view.subviews {
                    walk(sub)
                }
            }
        }

        walk(root)
        return result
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

private actor ConcurrencyProbeGate {
    private var inFlight = 0
    private var totalEntered = 0
    private var maxObserved = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var enterWaiter: (Int, CheckedContinuation<Void, Never>)?
    private var released = false

    func enter() async {
        inFlight += 1
        totalEntered += 1
        if inFlight > maxObserved { maxObserved = inFlight }
        if let (target, cont) = enterWaiter, totalEntered >= target {
            enterWaiter = nil
            cont.resume()
        }
        if !released {
            await withCheckedContinuation { cont in
                waiters.append(cont)
            }
        }
        inFlight -= 1
    }

    func waitUntilEntered(count: Int) async {
        if totalEntered >= count { return }
        await withCheckedContinuation { cont in
            enterWaiter = (count, cont)
        }
    }

    func currentInFlight() -> Int {
        inFlight
    }

    func currentMaxObserved() -> Int {
        maxObserved
    }

    func releaseOne() {
        guard !waiters.isEmpty else { return }
        let first = waiters.removeFirst()
        first.resume()
    }

    func releaseAll() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for w in pending { w.resume() }
    }
}

private final class GatedBatchTimeline: TimelineSource {
    let urls: [String: URL]
    let gate: ConcurrencyProbeGate
    init(urls: [String: URL], gate: ConcurrencyProbeGate) {
        self.urls = urls
        self.gate = gate
    }
    func page(cursor: String?, reason: TimelinePageReason) async throws -> PPass.TimelinePage { PPass.TimelinePage(items: [], nextCursor: nil) }
    func thumbnail(_ item: TimelineItem, large: Bool) async throws -> UIImage { UIImage() }
    func cachedOriginal(_ item: TimelineItem) -> URL? { nil }
    func original(_ item: TimelineItem, progress: @escaping (Double) -> Void) async throws -> URL {
        await gate.enter()
        guard let url = urls[item.id] else { throw FakeError.unreachable }
        return url
    }
}

private actor ReverseReleaseGate {
    private var totalEntered = 0
    private var enteredIds: Set<String> = []
    private var releasedIds: Set<String> = []
    private var releaseAllFlag = false
    private var waitersById: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var enterWaiter: (Int, CheckedContinuation<Void, Never>)?
    private var enterIdWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func enter(id: String) async {
        totalEntered += 1
        enteredIds.insert(id)
        if let (target, cont) = enterWaiter, totalEntered >= target {
            enterWaiter = nil
            cont.resume()
        }
        if let idWaiters = enterIdWaiters.removeValue(forKey: id) {
            for w in idWaiters { w.resume() }
        }
        if !releaseAllFlag && !releasedIds.contains(id) {
            await withCheckedContinuation { cont in
                waitersById[id, default: []].append(cont)
            }
        }
    }

    func waitUntilEntered(count: Int) async {
        if totalEntered >= count { return }
        await withCheckedContinuation { cont in
            enterWaiter = (count, cont)
        }
    }

    func waitUntilEntered(id: String) async {
        if enteredIds.contains(id) { return }
        await withCheckedContinuation { cont in
            enterIdWaiters[id, default: []].append(cont)
        }
    }

    func release(id: String) {
        releasedIds.insert(id)
        let pending = waitersById.removeValue(forKey: id) ?? []
        for w in pending { w.resume() }
    }

    func releaseAll() {
        releaseAllFlag = true
        let all = waitersById.values.flatMap { $0 }
        waitersById.removeAll()
        for w in all { w.resume() }
    }
}

private final class PerItemGatedTimeline: TimelineSource {
    let urls: [String: URL]
    let gate: ReverseReleaseGate
    init(urls: [String: URL], gate: ReverseReleaseGate) {
        self.urls = urls
        self.gate = gate
    }
    func page(cursor: String?, reason: TimelinePageReason) async throws -> PPass.TimelinePage { PPass.TimelinePage(items: [], nextCursor: nil) }
    func thumbnail(_ item: TimelineItem, large: Bool) async throws -> UIImage { UIImage() }
    func cachedOriginal(_ item: TimelineItem) -> URL? { nil }
    func original(_ item: TimelineItem, progress: @escaping (Double) -> Void) async throws -> URL {
        await gate.enter(id: item.id)
        guard let url = urls[item.id] else { throw FakeError.unreachable }
        return url
    }
}

private actor AsyncSuspensionGate {
    private var isWaiting = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var waitingObserver: CheckedContinuation<Void, Never>?

    func awaitGate() async {
        if released { return }
        isWaiting = true
        if let obs = waitingObserver {
            waitingObserver = nil
            obs.resume()
        }
        await withCheckedContinuation { cont in
            waiter = cont
        }
    }

    func waitUntilWaiting() async {
        if isWaiting { return }
        await withCheckedContinuation { cont in
            waitingObserver = cont
        }
    }

    func release() {
        released = true
        let w = waiter
        waiter = nil
        w?.resume()
    }
}

private final class GatedAlbumService: AlbumService {
    private let cached: [AlbumSummaryV2]
    private let remote: [AlbumSummaryV2]
    private let gate: AsyncSuspensionGate

    init(cached: [AlbumSummaryV2], remote: [AlbumSummaryV2], gate: AsyncSuspensionGate) {
        self.cached = cached
        self.remote = remote
        self.gate = gate
    }

    func cachedAlbums() -> [AlbumSummaryV2] { cached }
    func listAlbums() async throws -> [AlbumSummaryV2] {
        await gate.awaitGate()
        return remote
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

private final class SequencedDualGateAlbumService: AlbumService {
    struct Batch {
        let cached: [AlbumSummaryV2]
        let remote: [AlbumSummaryV2]
        let gate: AsyncSuspensionGate
        let shouldFail: Bool
    }

    private var cachedIndex = 0
    private var remoteIndex = 0
    private let batches: [Batch]

    init(batches: [Batch]) {
        self.batches = batches
    }

    func cachedAlbums() -> [AlbumSummaryV2] {
        let idx = min(cachedIndex, batches.count - 1)
        cachedIndex += 1
        return batches[idx].cached
    }

    func listAlbums() async throws -> [AlbumSummaryV2] {
        let idx = min(remoteIndex, batches.count - 1)
        remoteIndex += 1
        let batch = batches[idx]
        await batch.gate.awaitGate()
        if batch.shouldFail {
            throw FakeError.unreachable
        }
        return batch.remote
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

private final class OnlineTimelineLiveFeed: TimelineLiveFeed {
    @MainActor func observe(_ handler: @escaping @MainActor (TimelineLiveEvent) -> Void) -> UUID {
        var state = TimelineLiveState()
        state.connected = true
        handler(.state(state))
        return UUID()
    }
    @MainActor func remove(_ token: UUID) {}
    @MainActor func retry() {}
}

private final class StubLocalNodeTimeline: TimelineSource {
    let nodeId: String?
    init(nodeId: String?) { self.nodeId = nodeId }
    func page(cursor: String?, reason: TimelinePageReason) async throws -> PPass.TimelinePage {
        PPass.TimelinePage(items: [], nextCursor: nil)
    }
    func thumbnail(_ item: TimelineItem, large: Bool) async throws -> UIImage { UIImage() }
    func cachedOriginal(_ item: TimelineItem) -> URL? { nil }
    func original(_ item: TimelineItem, progress: @escaping (Double) -> Void) async throws -> URL {
        throw FakeError.unreachable
    }
    func localNodeId() -> String? { nodeId }
}

private final class GatedAlbumItemsService: AlbumService {
    private let entries: [AlbumEntry]
    private let gate: AsyncSuspensionGate

    init(entries: [AlbumEntry], gate: AsyncSuspensionGate) {
        self.entries = entries
        self.gate = gate
    }

    func cachedAlbums() -> [AlbumSummaryV2] { [] }
    func listAlbums() async throws -> [AlbumSummaryV2] { [] }
    func items(albumId: String, cursor: String?) async throws -> AlbumItemsPage {
        await gate.awaitGate()
        return AlbumItemsPage(albumId: albumId, albumsRev: 1, entries: entries, nextCursor: nil)
    }
    func createSharedAlbum(name: String) async throws -> AlbumSummaryV2 {
        AlbumSummaryV2(albumId: "new", kind: AlbumKind.shared, name: name)
    }
    func renameSharedAlbum(albumId: String, name: String) async throws -> AlbumSummaryV2 {
        AlbumSummaryV2(albumId: albumId, kind: AlbumKind.shared, name: name)
    }
    func deleteSharedAlbum(albumId: String) async throws {}
    func addItems(albumId: String, hashes: [String]) async throws -> Int { hashes.count }
    func removeItems(albumId: String, hashes: [String]) async throws -> Int { hashes.count }
}

@MainActor
private final class ToolbarDriveModel: ObservableObject {
    @Published var permissions: AlbumPermissions
    @Published var hasItems: Bool
    @Published var multiSelectActive: Bool

    init(permissions: AlbumPermissions, hasItems: Bool, multiSelectActive: Bool) {
        self.permissions = permissions
        self.hasItems = hasItems
        self.multiSelectActive = multiSelectActive
    }
}

private struct SourceAlbumPushHostView: View {
    let sourceAlbum: AlbumSummaryV2
    let albumsModel: AlbumsModel
    @State private var path: [AlbumSummaryV2] = []

    var body: some View {
        NavigationStack(path: $path) {
            Color.clear
                .navigationTitle(L.s("tab_albums"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button {} label: {
                            Label(L.s("albums_create_action"), systemImage: "plus")
                        }
                    }
                }
                .navigationDestination(for: AlbumSummaryV2.self) { album in
                    AlbumDetailScreen(initialAlbum: album, albumsModel: albumsModel)
                }
                .onAppear {
                    if path.isEmpty {
                        path = [sourceAlbum]
                    }
                }
        }
    }
}

private struct ToolbarDriveHostView: View {
    @ObservedObject var drive: ToolbarDriveModel
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            Color.clear
                .navigationTitle(L.s("tab_albums"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button {} label: {
                            Label(L.s("albums_create_action"), systemImage: "plus")
                        }
                    }
                }
                .navigationDestination(for: String.self) { _ in
                    ToolbarDriveDetailDestination(drive: drive)
                }
                .onAppear {
                    if path.isEmpty {
                        path = ["detail"]
                    }
                }
        }
    }
}

private struct ToolbarDriveDetailDestination: View {
    @ObservedObject var drive: ToolbarDriveModel

    var body: some View {
        Text("Album")
            .navigationTitle("Album")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .ppAlbumDetailToolbar(
                permissions: drive.permissions,
                hasItems: drive.hasItems,
                multiSelectActive: drive.multiSelectActive,
                onCancelMultiSelect: {},
                onAddPhotos: {},
                onEnterMultiSelect: {},
                onRename: {},
                onDelete: {}
            )
    }
}
