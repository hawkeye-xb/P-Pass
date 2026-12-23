import Foundation
import PPassCore
import UIKit

/// 演示数据（通过 PPASS_SCENARIO 切换状态用于界面预览与截图）。
enum FakeScenario: String, CaseIterable {
    case normal, sending, paused, waiting, allSafe, trouble
    case partialAccess, noAccess, noAlbums, lost, notPaired
    case timelineEmpty, timelineLoading, timelineError
    case notices
    case backgroundOff

    static var current: FakeScenario {
        DebugLaunchInput.scenario.flatMap(FakeScenario.init(rawValue:)) ?? .normal
    }
}

enum FakeBackend {
    static func makeDemoBuyoutEntitlement() -> FakeEntitlementService {
        FakeEntitlementService(
            state: .unlocked(.family),
            products: [],
            ledgerSnapshot: TrialLedgerRecord(
                cumulativeBackedUpCount: 1_284,
                cumulativeFreedBytes: 4_831_838_208
            )
        )
    }

    static func make(
        _ s: FakeScenario = .current,
        entitlement: FakeEntitlementService? = nil,
        route: LaunchRoute? = LaunchRoute.current
    ) -> Backend {
        let media = FakeMediaLibrary(scenario: s)
        let resolvedEntitlement = entitlement ?? (route == .buyout ? makeDemoBuyoutEntitlement() : FakeEntitlementService())
        let cleanup: any SafeCleanupService = route == .cleanup ? FakeSafeCleanupService() : NoopSafeCleanupService()
        return Backend(
            isDemo: true,
            timeline: FakeTimeline(scenario: s),
            live: FakeTimelineLive(),
            media: media,
            pairing: FakePairing(scenario: s),
            engine: FakeEngine(scenario: s, media: media),
            pairingRemovedNotice: FakePairingRemovedNotice(),
            reviewPrompt: FakeReviewPromptService(),
            safeCleanup: cleanup,
            entitlement: resolvedEntitlement
        )
    }
}

final class FakeSafeCleanupService: SafeCleanupService {
    var peerRole: CleanupPeerRole { .member }
    var desktopCapability: CleanupDesktopCapability { .supported }

    func refreshDesktopCapability() async {}

    func loadPool() async -> SafeCleanupSnapshotPool {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let dayMs: Int64 = 86_400_000
        let candidates: [SafeCleanupRawCandidate] = (0..<24).map { i in
            let id = String(format: "demo-cleanup-%02d", i + 1)
            let hash = String(format: "%064x", 1_000 + i)
            let estimatedBytes: Int64 = 76_000_000 + Int64(i % 4) * 500_000
            return SafeCleanupRawCandidate(
                localIdentifier: id,
                orderId: Int64(i + 1),
                source: .backedUpOrder,
                primaryHash: hash,
                orderConfirmed: true,
                creationDateMs: nowMs - Int64(95 + i * 3) * dayMs,
                isFavorite: i == 3 || i == 11,
                locallyAvailable: true,
                canDelete: true,
                estimatedBytes: estimatedBytes
            )
        }
        return SafeCleanupSnapshotPool(
            rawCandidates: candidates,
            photoAccessDenied: false,
            folderSummary: nil,
            capturedAtMs: nowMs
        )
    }

    func scan(scope: SafeCleanupScope, options: CleanupFilterOptions) async -> SafeCleanupScanSnapshot {
        let pool = await loadPool()
        let projection = SafeCleanupProjection(pool: pool)
        return SafeCleanupScanSnapshot.project(
            from: projection,
            scope: scope,
            options: options,
            nowMs: pool.capturedAtMs
        )
    }

    func thumbnail(for candidate: SafeCleanupCandidate, targetPx: Int) async -> UIImage? {
        let side = CGFloat(max(120, targetPx))
        let seed = FakeImages.stableSeed(candidate.primaryHash)
        return FakeImages.demoPhoto(seed: seed, longSide: side)
            ?? FakeImages.tile(seed: seed, size: CGSize(width: side, height: side))
    }

    func verify(candidates: [SafeCleanupCandidate]) async throws -> SafeCleanupVerificationOutcome {
        .nothingToDelete(skippedMissingCount: candidates.count)
    }

    func executeDeletion(
        plan: SafeCleanupVerifiedPlan,
        onProgress: @escaping @Sendable (SafeCleanupBatchProgress) -> Void
    ) async throws -> SafeCleanupExecutionResult {
        SafeCleanupExecutionResult(
            deletedCount: 0,
            freedBytes: 0,
            committedBatches: 0,
            totalBatches: 0,
            skippedMissingCount: 0,
            skippedCannotDeleteCount: 0,
            cancelledMidWay: false,
            includesCloudOptimizedItems: false
        )
    }
}

@MainActor
final class FakeEntitlementService: EntitlementService {
    var state: EntitlementState {
        didSet { notify() }
    }
    var products: [BuyoutProduct] {
        didSet { notify() }
    }
    var ledgerSnapshot: TrialLedgerRecord {
        didSet { notify() }
    }
    var verifiedTransactionIds: Set<UInt64> {
        didSet { notify() }
    }
    var fallbackBackupStats: BuyoutLocalBackupStats {
        didSet { notify() }
    }
    var lastError: String? {
        didSet { notify() }
    }
    var hasCompletedStoreKitCheck: Bool {
        didSet { notify() }
    }

    var startHandler: (() async -> Void)?
    var refreshHandler: (() async -> Void)?
    var refreshFallbackBackupStatsHandler: (() async -> Void)?
    var reloadProductsHandler: (() async throws -> [BuyoutProduct])?
    var purchaseHandler: ((String) async throws -> BuyoutPurchaseOutcome)?
    var restoreHandler: (() async throws -> Void)?
    var graceHandler: (() throws -> Void)?

    private var observers: [@MainActor () -> Void] = []

    nonisolated init(
        state: EntitlementState = .notStarted,
        products: [BuyoutProduct] = [],
        ledgerSnapshot: TrialLedgerRecord = TrialLedgerRecord(),
        verifiedTransactionIds: Set<UInt64> = [],
        fallbackBackupStats: BuyoutLocalBackupStats = .zero,
        lastError: String? = nil,
        hasCompletedStoreKitCheck: Bool = true
    ) {
        self.state = state
        self.products = products
        self.ledgerSnapshot = ledgerSnapshot
        self.verifiedTransactionIds = verifiedTransactionIds
        self.fallbackBackupStats = fallbackBackupStats
        self.lastError = lastError
        self.hasCompletedStoreKitCheck = hasCompletedStoreKitCheck
    }

    func observe(_ onChange: @escaping @MainActor () -> Void) {
        observers.append(onChange)
    }

    func notify() {
        for observer in observers {
            observer()
        }
    }

    func start() async {
        await startHandler?()
        notify()
    }

    func refresh() async {
        await refreshHandler?()
        notify()
    }

    func refreshFallbackBackupStats() async {
        await refreshFallbackBackupStatsHandler?()
        notify()
    }

    func reloadProducts() async throws -> [BuyoutProduct] {
        if let reloadProductsHandler {
            let loaded = try await reloadProductsHandler()
            products = loaded
            lastError = nil
            return loaded
        }
        notify()
        return products
    }

    func purchase(productId: String) async throws -> BuyoutPurchaseOutcome {
        if let purchaseHandler {
            let outcome = try await purchaseHandler(productId)
            notify()
            return outcome
        }
        return .userCancelled
    }

    func restorePurchases() async throws {
        if let restoreHandler {
            try await restoreHandler()
            notify()
            return
        }
        notify()
    }

    func activateOneTimeGrace() throws {
        if let graceHandler {
            try graceHandler()
            notify()
            return
        }
        guard case .expiredReadOnly(canExtendGrace: true) = state else {
            if ledgerSnapshot.graceStartAtMs != nil {
                throw TrialLedgerError.graceAlreadyUsed
            }
            throw TrialLedgerError.graceNotEligible
        }
        let now = max(ledgerSnapshot.lastObservedNowMs, 1_700_000_000_000)
        var updated = ledgerSnapshot
        updated.graceStartAtMs = now
        ledgerSnapshot = updated
        state = .grace(daysRemaining: 7)
    }
}

final class FakeMediaLibrary: MediaLibrary {
    private let scenario: FakeScenario
    private var scope: Set<String>?
    private var since: BackupSince = .since(ms: Int64(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 * 1000))
    private var known: Set<String>
    private let all: [AlbumBucket] = [
        AlbumBucket(id: "camera", name: "Recents", count: 1_284, isCameraAlbum: true),
        AlbumBucket(id: "screens", name: "Screenshots", count: 316),
        AlbumBucket(id: "family", name: "Family", count: 92),
        AlbumBucket(id: "wechat", name: "WeChat", count: 2_047),
        AlbumBucket(id: "noname", name: nil, count: 12),
        AlbumBucket(id: "trip", name: "Trip 2026", count: 58),
    ]

    init(scenario: FakeScenario) {
        self.scenario = scenario
        scope = scenario == .noAlbums ? [] : ["camera", "family"]
        known = ["camera", "screens", "family", "wechat", "noname"]
    }

    func access() -> MediaAccess {
        switch scenario {
        case .partialAccess: return .partial
        case .noAccess: return .none
        default: return .full
        }
    }

    func requestAccess() async -> MediaAccess { access() }
    func albums() async throws -> [AlbumBucket] { all }
    func savedScope() throws -> Set<String>? { scope }
    func savedSince() throws -> BackupSince? { scope == nil ? nil : since }
    func knownAlbums() -> Set<String> { known }
    func existingAlbumIds() async -> Set<String>? { access() == .full ? Set(all.map(\.id)) : nil }

    func saveScope(_ selected: Set<String>, known: Set<String>, since: BackupSince) async throws {
        scope = selected
        self.since = since
        self.known = known
    }

    func cover(_ album: AlbumBucket, side: CGFloat) async -> UIImage? {
        let seed = FakeImages.stableSeed(album.id)
        return FakeImages.demoPhoto(seed: seed, longSide: side * 1.6)
            ?? FakeImages.tile(seed: seed, size: CGSize(width: side * 1.6, height: side))
    }

    func saveToGallery(fileURL: URL, isVideo: Bool, hash: String) async throws -> SaveToGalleryOutcome {
        .saved
    }

    var inScopeTotal: Int64 { Int64(all.filter { scope?.contains($0.id) == true }.reduce(0) { $0 + $1.count }) }
}

final class FakePairing: PairingService {
    private var current: PairingStatus

    init(scenario: FakeScenario) {
        switch scenario {
        case .notPaired: current = .notPaired
        case .lost: current = .lost(desktopName: "Home-Computer")
        default: current = .paired(desktopName: "Home-Computer")
        }
    }

    func status() -> PairingStatus { current }
    func pairedAtMs() -> Int64? { Int64(Date().addingTimeInterval(-86_400 * 12).timeIntervalSince1970 * 1000) }

    /// 演示规则：串里带 `t=deny` → 电脑拒绝；`t=expired` → 过期；`t=fail` → 连不上；其余 → 加入成功。
    func pair(code: String, onCode: @escaping PairCodeSink) async -> PairOutcome {
        await onCode(PairCodeShown(code: "482916", desktop: PairDesktopInfo(name: "Home-Computer", fingerprint: "AB12 CD34"), phoneNode: ""))
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        if code.contains("t=deny") { return .refused(note: nil, ownerSaidNo: true) }
        if code.contains("t=expired") { return .refused(note: .expired, ownerSaidNo: false) }
        if code.contains("t=fail") { return .failed(diagnostic: "demo: unreachable") }
        current = .paired(desktopName: "Home-Computer")
        return .joined(firstTime: true)
    }

    func cancel() async {}

    func disconnect() async {
        try? await Task.sleep(nanoseconds: 600_000_000)
        current = .notPaired
    }

    func clearLocal() async { current = .notPaired }
}

enum FakeBackendError: Error { case demoHasNoLedger }

final class FakePairingRemovedNotice: PairingRemovedNoticeService {
    var pendingFlag = false
    func pending() -> Bool { pendingFlag }
    func dismiss() { pendingFlag = false }
}

final class FakeReviewPromptService: ReviewPromptService {
    private var current = ReviewPromptState()
    func state() -> ReviewPromptState { current }
    func recordBannerRated() throws { current.bannerRated = true }
    func recordBannerDismissed() throws { current.bannerDismissed = true }
    func recordMoreEntryTapped() throws { current.moreEntryTapped = true }
    func recordCleanupReviewRequested() throws { current.cleanupReviewRequested = true }
}

final class FakeEngine: BackupEngine {
    private let scenario: FakeScenario
    private let media: FakeMediaLibrary
    private var paused: Bool
    private var listeners: [() -> Void] = []

    init(scenario: FakeScenario, media: FakeMediaLibrary) {
        self.scenario = scenario
        self.media = media
        paused = scenario == .paused
        auto = scenario != .backgroundOff
    }

    func facts() -> FlowFacts {
        let n = media.inScopeTotal
        var f = FlowFacts(view: EngineSnapshot(), confirmed: n, inScopeTotal: n,
                          lastSuccessAt: Int64(Date().timeIntervalSince1970 * 1000) - 42 * 60_000)
        switch scenario {
        case .sending:
            f.view = EngineSnapshot(state: .running, pending: 37, doneThisRound: 11, currentFileName: "IMG_4821.HEIC")
        case .paused:
            f.view = EngineSnapshot(state: paused ? .paused : .running, pending: 37, doneThisRound: 11,
                                    currentFileName: paused ? nil : "IMG_4821.HEIC")
        case .waiting:
            f.view = EngineSnapshot(state: .waiting, waitReason: .desktopUnreachable, pending: 37)
        case .trouble:
            f.view = EngineSnapshot(state: .idle, pending: 3)
            f.failed = 3
        case .normal:
            f.view = EngineSnapshot(state: .idle, pending: 37)
        case .notices:
            f.missingSourceUnacknowledged = 3
        default:
            break
        }
        if scenario == .paused { f.view?.state = paused ? .paused : .running }
        return f
    }

    func observe(_ onChange: @escaping () -> Void) { listeners.append(onChange) }

    func pauseOrResume() async {
        paused.toggle()
        listeners.forEach { $0() }
    }

    private var auto = true
    func autoBackup() -> Bool { auto }
    func setAutoBackup(_ on: Bool) throws { auto = on; listeners.forEach { $0() } }
    private var cardDismissed = false
    func backgroundCardDismissed() -> Bool { cardDismissed }
    func dismissBackgroundCard() throws { cardDismissed = true; listeners.forEach { $0() } }
    private var pendingAccess = false
    func pendingFullPhotoAccess() -> Bool { pendingAccess }
    func setPendingFullPhotoAccess(_ pending: Bool) throws { pendingAccess = pending }
    private var wifi = true
    func wifiOnly() -> Bool { wifi }
    func setWifiOnly(_ on: Bool) throws { wifi = on; listeners.forEach { $0() } }
    func wake() async {}
    private var rule = true
    func autoRule() -> Bool { rule }
    func setAutoRule(_ on: Bool) throws { rule = on; listeners.forEach { $0() } }
    func sendAllowedPhotos() async -> Int { 0 }
    func pickedSummary() -> PickedBatchSummary? { nil }
    func addPicked(_ items: [(fileName: String, mimeType: String, payload: PickedPayload)]) async -> Int { items.count }
    func retryFailed() async throws {}
    func remainingSnapshot() async throws -> RemainingSnapshot { throw FakeBackendError.demoHasNoLedger }
    func cancelRemaining(_ snapshot: RemainingSnapshot) async throws -> Int? { nil }
    func restoreSkipped() async throws {}
    func acknowledgeMissingSource() {}
    private var notify = true
    func notifyOnFailure() -> Bool { notify }
    func setNotifyOnFailure(_ on: Bool) throws { notify = on; listeners.forEach { $0() } }
    var fakeAuthorization: NotificationAuthorization = .authorized
    func notificationAuthorization() async -> NotificationAuthorization { fakeAuthorization }
    func requestNotificationAuthorization() async -> NotificationAuthorization { fakeAuthorization }
    @MainActor func openNotificationSettings() {}
    private lazy var onboarded = scenario != .notPaired
    func finishOnboarding() throws { onboarded = true }
    func onboardedCurrent() -> Bool { onboarded }

    func backgroundRefresh() -> BackgroundRefreshAvailability { scenario == .notices ? .denied : .available }

    // MARK: 素材文件夹
    private struct FakeFolder {
        let id: String
        let displayName: String
    }
    private var folders: [FakeFolder] = []
    func folderSourceCount() -> Int { folders.count }
    func folderSources() async -> [FolderSourceInfo] {
        folders.map { FolderSourceInfo(id: $0.id, displayName: $0.displayName, available: true) }
    }
    func addFolderSource(at url: URL, displayName: String) async throws {
        folders.append(FakeFolder(id: UUID().uuidString.lowercased(), displayName: displayName))
        listeners.forEach { $0() }
    }
    func reauthorizeFolderSource(id: String, at url: URL) async throws {
        guard folders.contains(where: { $0.id == id }) else { throw FakeBackendError.demoHasNoLedger }
    }
    func removeFolderSource(id: String) throws {
        folders.removeAll { $0.id == id }
        listeners.forEach { $0() }
    }
}

final class FakeTimelineLive: TimelineLiveFeed {
    @MainActor func observe(_ handler: @escaping @MainActor (TimelineLiveEvent) -> Void) -> UUID { handler(.state(TimelineLiveState())); return UUID() }
    @MainActor func remove(_ token: UUID) {}
    @MainActor func retry() {}
}
