@testable import PPass
@testable import PPassCore
import SwiftUI
import UIKit
import XCTest

private func integrationHash(_ byte: UInt8) -> String {
    String(repeating: String(format: "%02x", byte), count: 32)
}

@MainActor
final class SafeCleanupIntegrationTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDirs: [URL] = []

    override func setUp() {
        super.setUp()
        suiteName = "ppass.tests.cleanup.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        L.reset()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppass-cleanup-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private final class StubPairing: PairingService {
        var currentStatus: PairingStatus
        var pairedAt: Int64?

        init(status: PairingStatus, pairedAt: Int64? = 1_700_000_000_000) {
            self.currentStatus = status
            self.pairedAt = pairedAt
        }

        func status() -> PairingStatus { currentStatus }
        func pairedAtMs() -> Int64? { pairedAt }
        func pair(code: String, onCode: @escaping PairCodeSink) async -> PairOutcome { .joined(firstTime: false) }
        func cancel() async {}
        func disconnect() async { currentStatus = .notPaired }
        func clearLocal() async { currentStatus = .notPaired }
    }

    private final class StubSafeCleanupService: SafeCleanupService {
        var peerRole: CleanupPeerRole
        var desktopCapability: CleanupDesktopCapability
        var scanSnapshot: SafeCleanupScanSnapshot

        init(
            peerRole: CleanupPeerRole = .member,
            desktopCapability: CleanupDesktopCapability = .supported,
            scanSnapshot: SafeCleanupScanSnapshot = .empty
        ) {
            self.peerRole = peerRole
            self.desktopCapability = desktopCapability
            self.scanSnapshot = scanSnapshot
        }

        func refreshDesktopCapability() async {}

        func scan(scope: SafeCleanupScope, options: CleanupFilterOptions) async -> SafeCleanupScanSnapshot {
            scanSnapshot
        }

        func verify(candidates: [SafeCleanupCandidate]) async throws -> SafeCleanupVerificationOutcome {
            .readyToDelete(SafeCleanupVerifiedPlan(verifiedCandidates: candidates, skippedMissingCount: 0))
        }

        func executeDeletion(
            plan: SafeCleanupVerifiedPlan,
            onProgress: @escaping @Sendable (SafeCleanupBatchProgress) -> Void
        ) async throws -> SafeCleanupExecutionResult {
            SafeCleanupExecutionResult(
                deletedCount: plan.verifiedCandidates.count,
                freedBytes: plan.totalEstimatedBytes,
                committedBatches: 1,
                totalBatches: 1,
                skippedMissingCount: 0,
                skippedCannotDeleteCount: 0,
                cancelledMidWay: false,
                includesCloudOptimizedItems: plan.hasCloudOptimizedItems
            )
        }
    }

    private final class FixedVerifier: SafeCleanupCapabilityVerifying, @unchecked Sendable {
        func checkDesktopCapability() async throws {}
        func verifyPresent(hashes: [String]) async throws -> AssetVerifyPresentReply {
            AssetVerifyPresentReply(verified: hashes, missing: [])
        }
    }

    private final class ScriptedDeleter: SystemPhotoDeleting, @unchecked Sendable {
        private var index = 0
        private let outcomes: [SystemDeleteBatchOutcome]

        init(outcomes: [SystemDeleteBatchOutcome]) {
            self.outcomes = outcomes
        }

        func filterDeletableIdentifiers(_ identifiers: [String]) async -> Set<String> {
            Set(identifiers)
        }

        func deleteAssets(localIdentifiers: [String]) async throws -> SystemDeleteBatchOutcome {
            defer { index += 1 }
            return index < outcomes.count ? outcomes[index] : .deleted
        }
    }

    private struct FakeOriginalReader: LocalOriginalReading {
        func currentPhotoAccess() -> LocalPhotoLibraryAccess { .full }
        func thumb(mediaId: String, sourceVersion: String, isVideo: Bool, maxPx: Int) async -> UIImage? { nil }
        func copy(mediaId: String, sourceVersion: String, isVideo: Bool, dest: URL, progress: @escaping @Sendable (Double) -> Void) async -> Bool { false }
    }

    private final class StubLiveFeed: TimelineLiveFeed {
        private let state: TimelineLiveState

        init(connected: Bool) {
            var s = TimelineLiveState()
            s.connected = connected
            self.state = s
        }

        @MainActor func observe(_ handler: @escaping @MainActor (TimelineLiveEvent) -> Void) -> UUID {
            handler(.state(state))
            return UUID()
        }

        @MainActor func remove(_ token: UUID) {}
        @MainActor func retry() {}
    }

    private func makeApp(
        dir: URL,
        isDemo: Bool = false,
        pairingStatus: PairingStatus = .paired(desktopName: "Home-Mac"),
        online: Bool = true,
        peerRole: CleanupPeerRole = .member,
        desktopCapability: CleanupDesktopCapability = .supported
    ) throws -> (AppModel, StubLiveFeed, ReviewPromptPrefs) {
        let live = StubLiveFeed(connected: online)
        let prefs = ReviewPromptPrefs(directory: dir)
        let cleanup = StubSafeCleanupService(peerRole: peerRole, desktopCapability: desktopCapability)
        let media = FakeMediaLibrary(scenario: .allSafe)
        let backend = Backend(
            isDemo: isDemo,
            timeline: FakeTimeline(scenario: .allSafe),
            live: live,
            media: media,
            pairing: StubPairing(status: pairingStatus),
            engine: FakeEngine(scenario: .allSafe, media: media),
            reviewPrompt: LiveReviewPromptService(prefs: prefs, logger: NoopLogger()),
            safeCleanup: cleanup
        )
        let app = AppModel(backend: backend, languageStore: AppLanguageStore(userDefaults: defaults))
        app.refresh()
        return (app, live, prefs)
    }

    /// 在真实 `UIWindowScene` 宿主中渲染 SwiftUI 视图，收集实时布局文案与像素渲染结果。
    private func renderInScene<Content: View>(
        _ view: Content,
        size: CGSize = CGSize(width: 393, height: 852)
    ) throws -> (snapshot: SafeCleanupRenderedSnapshot, png: Data) {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )
        var captured = SafeCleanupRenderedSnapshot()
        let wrapped = view.onPreferenceChange(SafeCleanupRenderedPreferenceKey.self) { snapshot in
            captured = snapshot
        }
        let host = UIHostingController(rootView: wrapped)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))

        let renderer = UIGraphicsImageRenderer(size: window.bounds.size)
        let img = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        return (captured, img.pngData() ?? Data())
    }

    func testLedgerCommitterMidBatchCancelWithRealStoresINV7() async throws {
        let dir = try makeTempDir()
        let orders = try SQLiteOrderStore(directory: dir, logger: NoopLogger())
        let savedStore = SavedToGalleryStore(directory: dir, logger: NoopLogger())

        let h1 = integrationHash(0x01)
        let h2 = integrationHash(0x02)
        let h3 = integrationHash(0x03)
        let h4 = integrationHash(0x04)

        let o1 = try orders.insert(
            NewOrder(mediaId: "ph-1", sourceVersion: "v1", bucketId: "alb-1", contentHash: h1, state: .confirmed, pairingId: "pair-1"),
            advance: nil, scanTo: nil, audit: nil
        )
        let o2 = try orders.insert(
            NewOrder(mediaId: "ph-2", sourceVersion: "v1", bucketId: "alb-1", contentHash: h2, state: .confirmed, pairingId: "pair-1"),
            advance: nil, scanTo: nil, audit: nil
        )
        let o3 = try orders.insert(
            NewOrder(mediaId: "ph-3", sourceVersion: "v1", bucketId: "alb-1", contentHash: h3, state: .confirmed, pairingId: "pair-1"),
            advance: nil, scanTo: nil, audit: nil
        )
        let o4 = try orders.insert(
            NewOrder(mediaId: "ph-4", sourceVersion: "v1", bucketId: "alb-1", contentHash: h4, state: .confirmed, pairingId: "pair-1"),
            advance: nil, scanTo: nil, audit: nil
        )

        try savedStore.remember(hash: h1, localIdentifier: "ph-1")
        try savedStore.remember(hash: h3, localIdentifier: "ph-3")

        let localLib = LocalFirstOriginals(
            reader: FakeOriginalReader(),
            loadIndex: { LocalSourceIndex.read(from: orders) },
            orderStore: orders,
            savedStore: savedStore
        )

        XCTAssertTrue(localLib.hasIndexedEntry(hash: h1))
        XCTAssertTrue(localLib.hasIndexedEntry(hash: h2))
        XCTAssertTrue(localLib.hasIndexedEntry(hash: h3))
        XCTAssertTrue(localLib.hasIndexedEntry(hash: h4))

        let committer = LiveSafeCleanupLedgerCommitter(
            orders: orders,
            savedToGalleryStore: savedStore,
            localLibrary: localLib
        )
        let executor = SafeCleanupExecutor(
            verifier: FixedVerifier(),
            deleter: ScriptedDeleter(outcomes: [.deleted, .cancelled]),
            ledgerCommitter: committer,
            verifyBatchMax: 200,
            deleteBatchMax: 2
        )

        let candidates = [
            SafeCleanupCandidate(localIdentifier: "ph-1", orderIds: [o1.id], source: .both, primaryHash: h1, estimatedBytes: 100),
            SafeCleanupCandidate(localIdentifier: "ph-2", orderIds: [o2.id], source: .backedUpOrder, primaryHash: h2, estimatedBytes: 200),
            SafeCleanupCandidate(localIdentifier: "ph-3", orderIds: [o3.id], source: .both, primaryHash: h3, estimatedBytes: 300),
            SafeCleanupCandidate(localIdentifier: "ph-4", orderIds: [o4.id], source: .backedUpOrder, primaryHash: h4, estimatedBytes: 400),
        ]

        guard case .readyToDelete(let plan) = try await executor.verify(candidates: candidates) else {
            return XCTFail("expected readyToDelete")
        }
        let result = try await executor.executeDeletion(plan: plan)

        // 批 1 已删且已持久落账；批 2 用户取消，零写入、不丢失批 1 成果
        XCTAssertEqual(result.deletedCount, 2)
        XCTAssertEqual(result.freedBytes, 300)
        XCTAssertEqual(result.committedBatches, 1)
        XCTAssertEqual(result.totalBatches, 2)
        XCTAssertTrue(result.cancelledMidWay)

        XCTAssertEqual(try orders.get(o1.id)?.sourceMissing, true)
        XCTAssertEqual(try orders.get(o2.id)?.sourceMissing, true)
        XCTAssertEqual(try orders.get(o3.id)?.sourceMissing, false)
        XCTAssertEqual(try orders.get(o4.id)?.sourceMissing, false)

        let remainingSaved = savedStore.allEntries()
        XCTAssertNil(remainingSaved[h1])
        XCTAssertNotNil(remainingSaved[h3])

        XCTAssertFalse(localLib.hasIndexedEntry(hash: h1))
        XCTAssertFalse(localLib.hasIndexedEntry(hash: h2))
        XCTAssertTrue(localLib.hasIndexedEntry(hash: h3))
        XCTAssertTrue(localLib.hasIndexedEntry(hash: h4))
    }

    func testEntryVisibilityMatrixAndFirstCleanupNativeReviewINV8() async throws {
        let dir = try makeTempDir()

        // 1. Demo / Guest / Unsupported / Offline / Enabled
        let (demoApp, _, _) = try makeApp(dir: dir, isDemo: true)
        XCTAssertEqual(demoApp.safeCleanupEntryState, .hidden)

        let (guestApp, _, _) = try makeApp(dir: dir, peerRole: .guest)
        XCTAssertEqual(guestApp.safeCleanupEntryState, .hidden)

        let (upgradeApp, _, _) = try makeApp(dir: dir, desktopCapability: .unsupported)
        XCTAssertEqual(upgradeApp.safeCleanupEntryState, .disabledUpgradeDesktop)

        let (offlineApp, _, _) = try makeApp(dir: dir, online: false, desktopCapability: .supported)
        XCTAssertEqual(offlineApp.safeCleanupEntryState, .disabledOffline(estimatedBytes: 0))

        let (memberApp, _, prefs) = try makeApp(dir: dir)
        XCTAssertEqual(memberApp.safeCleanupEntryState, .enabled(estimatedBytes: 0))

        // 相册入口矩阵：共享隐藏 / 他机隐藏 / folder:* 只读 / 本机 source 可用
        let sharedAlbum = AlbumSummaryV2(
            albumId: "sh-1", kind: AlbumKind.shared, ownerDevice: "dev-self",
            sourceKey: nil, name: "Family", coverHash: nil, itemCount: 5, rev: 1, createdAt: 0, updatedAt: 0
        )
        let remoteSourceAlbum = AlbumSummaryV2(
            albumId: "src-remote", kind: AlbumKind.source, ownerDevice: "other-phone",
            sourceKey: "recents", name: "Other", coverHash: nil, itemCount: 5, rev: 1, createdAt: 0, updatedAt: 0
        )
        let folderAlbum = AlbumSummaryV2(
            albumId: "local-scope:folder:uuid-1", kind: AlbumKind.source, ownerDevice: "dev-self",
            sourceKey: "folder:uuid-1", name: "CameraImport", coverHash: nil, itemCount: 5, rev: 1, createdAt: 0, updatedAt: 0
        )
        let localSourceAlbum = AlbumSummaryV2(
            albumId: "local-scope:ph-album-1", kind: AlbumKind.source, ownerDevice: "dev-self",
            sourceKey: "ph-album-1", name: "Recents", coverHash: nil, itemCount: 5, rev: 1, createdAt: 0, updatedAt: 0
        )

        XCTAssertEqual(memberApp.albumCleanupEntryKind(for: sharedAlbum, localNodeId: "dev-self"), .hidden)
        XCTAssertEqual(memberApp.albumCleanupEntryKind(for: remoteSourceAlbum, localNodeId: "dev-self"), .hidden)
        XCTAssertEqual(memberApp.albumCleanupEntryKind(for: folderAlbum, localNodeId: "dev-self"), .folderReadOnlySummary)
        XCTAssertEqual(memberApp.albumCleanupEntryKind(for: localSourceAlbum, localNodeId: "dev-self"), .cleanupEntry(.enabled(estimatedBytes: 0)))

        // 2. INV-8: 首次真实释放触发系统原生评分（无前置弹窗），且终身互斥首页横幅
        var reviewCalls = 0
        memberApp.cleanupReviewDelayNs = 10_000_000 // 10ms in tests
        memberApp.cleanupReviewRequester = { reviewCalls += 1 }

        // Demo 下不触发
        var demoCalls = 0
        demoApp.cleanupReviewDelayNs = 10_000_000
        demoApp.cleanupReviewRequester = { demoCalls += 1 }
        let okResult = SafeCleanupExecutionResult(
            deletedCount: 3, freedBytes: 1_024, committedBatches: 1, totalBatches: 1,
            skippedMissingCount: 0, skippedCannotDeleteCount: 0, cancelledMidWay: false, includesCloudOptimizedItems: false
        )
        demoApp.scheduleCleanupReviewIfEligible(for: okResult)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(demoCalls, 0)

        // 中途取消 / deletedCount == 0 不触发
        let zeroResult = SafeCleanupExecutionResult(
            deletedCount: 0, freedBytes: 0, committedBatches: 0, totalBatches: 1,
            skippedMissingCount: 1, skippedCannotDeleteCount: 0, cancelledMidWay: false, includesCloudOptimizedItems: false
        )
        memberApp.scheduleCleanupReviewIfEligible(for: zeroResult)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(reviewCalls, 0)

        // 首次非 Demo 真实成功：延迟后直接触发 1 次且落盘抑制后续
        memberApp.scheduleCleanupReviewIfEligible(for: okResult)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(reviewCalls, 1)
        XCTAssertTrue(prefs.state().cleanupReviewRequested)
        XCTAssertTrue(prefs.state().isSuppressed)
        XCTAssertFalse(memberApp.showsReviewPromptBanner)

        // 二次不再触发
        memberApp.scheduleCleanupReviewIfEligible(for: okResult)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(reviewCalls, 1)
    }

    func testRenderedConfirmationResultAndFolderReadOnlyCopyINVM39() throws {
        L.apply(.zh, defaults: defaults)

        let cloudCand = SafeCleanupCandidate(
            localIdentifier: "cloud-1", orderIds: [1], source: .backedUpOrder,
            primaryHash: integrationHash(0x51), isLivePhoto: false,
            protectAnchorTimeMs: 1_700_000_000_000, isFavorite: true, locallyAvailable: false, estimatedBytes: 4_096
        )
        let snapshot = SafeCleanupScanSnapshot(
            filterResult: SafeCleanupFilterResult(
                eligible: [cloudCand],
                totalEstimatedBytes: 4_096,
                cloudOptimizedCount: 1,
                favoriteIncludedCount: 1,
                excludedByTimeWindowCount: 2,
                excludedByFavoriteCount: 0,
                excludedByCannotDeleteCount: 1,
                excludedByIncompleteLivePhotoCount: 1,
                excludedByUnconfirmedOrMissingCount: 0,
                excludedByFolderSourceCount: 1
            ),
            photoAccessDenied: false,
            folderSummary: FolderCleanupSummary(folderCount: 1, localPhotoCount: 10, backedUpCount: 3)
        )

        let confirmRendered = try renderInScene(
            SafeCleanupConfirmationContent(
                scopeTitle: "全部照片",
                snapshot: snapshot,
                options: .constant(CleanupFilterOptions(protectionWindow: .days30, includeFavorites: true)),
                canExecute: true,
                onStartCleanup: {}
            )
        )
        let snapConfirm = confirmRendered.snapshot

        XCTAssertEqual(
            snapConfirm.text(for: "icloudNotice"),
            "\(L.f("ios_cleanup_notice_icloud_warning_title", 1))\n\(L.s("ios_cleanup_notice_icloud_warning_body"))"
        )
        XCTAssertGreaterThan(snapConfirm.frame(for: "icloudNotice")?.height ?? 0, 20)
        XCTAssertEqual(
            snapConfirm.text(for: "recentlyDeletedNotice"),
            "\(L.s("ios_cleanup_notice_recently_deleted_title"))\n\(L.s("ios_cleanup_notice_recently_deleted_body"))"
        )
        XCTAssertGreaterThan(snapConfirm.frame(for: "recentlyDeletedNotice")?.height ?? 0, 20)
        XCTAssertEqual(snapConfirm.text(for: "favoritesBadge"), L.f("ios_cleanup_favorites_badge", 1))
        XCTAssertEqual(snapConfirm.text(for: "window_7"), L.s("ios_cleanup_window_7d"))
        XCTAssertEqual(snapConfirm.text(for: "window_30"), L.s("ios_cleanup_window_30d"))
        XCTAssertEqual(snapConfirm.text(for: "window_90"), L.s("ios_cleanup_window_90d"))
        XCTAssertEqual(snapConfirm.text(for: "window_0"), L.s("ios_cleanup_window_all"))
        XCTAssertEqual(snapConfirm.text(for: "folderSummary"), L.f("ios_cleanup_folder_readonly_hint", 1, 3))

        // 含云端项高显眼警告 vs 普通同步提示真实渲染像素与文案必须可区分
        let cloudNoticeRender = try renderInScene(
            SafeCleanupNoticesCard(hasCloudOptimizedItems: true, cloudItemCount: 2)
        )
        let stdNoticeRender = try renderInScene(
            SafeCleanupNoticesCard(hasCloudOptimizedItems: false, cloudItemCount: 0)
        )
        XCTAssertNotEqual(cloudNoticeRender.png, stdNoticeRender.png)
        XCTAssertTrue((cloudNoticeRender.snapshot.text(for: "icloudNotice") ?? "").contains(L.f("ios_cleanup_notice_icloud_warning_title", 2)))
        XCTAssertTrue((stdNoticeRender.snapshot.text(for: "icloudNotice") ?? "").contains(L.s("ios_cleanup_notice_icloud_standard_title")))

        let resultView = SafeCleanupResultContent(
            result: SafeCleanupExecutionResult(
                deletedCount: 2, freedBytes: 4_096, committedBatches: 1, totalBatches: 1,
                skippedMissingCount: 1, skippedCannotDeleteCount: 0, cancelledMidWay: false, includesCloudOptimizedItems: false
            ),
            onDone: {}
        )
        let resultRender = try renderInScene(resultView)
        XCTAssertEqual(resultRender.snapshot.text(for: "resultTitle"), L.s("ios_cleanup_result_title"))
        XCTAssertEqual(
            resultRender.snapshot.text(for: "icloudNotice"),
            "\(L.s("ios_cleanup_notice_icloud_standard_title"))\n\(L.s("ios_cleanup_notice_icloud_standard_body"))"
        )
        XCTAssertEqual(
            resultRender.snapshot.text(for: "recentlyDeletedNotice"),
            "\(L.s("ios_cleanup_notice_recently_deleted_title"))\n\(L.s("ios_cleanup_notice_recently_deleted_body"))"
        )

        let folderRender = try renderInScene(SafeCleanupFolderReadOnlyBanner())
        XCTAssertEqual(folderRender.snapshot.text(for: "folderReadOnlyBanner"), L.s("ios_cleanup_folder_album_readonly"))
        XCTAssertGreaterThan(folderRender.snapshot.frame(for: "folderReadOnlyBanner")?.height ?? 0, 12)
    }
}
