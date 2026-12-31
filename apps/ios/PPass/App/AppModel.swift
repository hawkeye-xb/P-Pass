import AVFoundation
import Foundation
import PPassCore
import StoreKit
import SwiftUI
import UIKit

enum PhotosGuide: String, Equatable {
    case enableScope = "scope"
    case enableBackground = "background"
    case none

    var logName: String { rawValue }
}

struct GuideFacts: Equatable {
    var scopeOn: Bool
    var firstUploaded: Bool
    var backgroundOn: Bool
    var finished: Bool
    var firstChoicePending: Bool = true
}

struct UserNotice: Identifiable, Equatable {
    enum Kind: Equatable {
        case generic
        case pickedIncomplete
    }

    let id = UUID()
    let title: String?
    let message: String
    let kind: Kind

    init(title: String? = nil, message: String, kind: Kind = .generic) {
        self.title = title
        self.message = message
        self.kind = kind
    }
}

@MainActor
final class AppModel: ObservableObject {
    enum Phase: Equatable {
        case onboarding
        case decision
        case chooseAlbums
        case main
    }

    nonisolated static func launchPhase(_ pairing: PairingStatus, onboarded: Bool) -> Phase {
        switch pairing {
        case .notPaired: return .onboarding
        case .lost: return .main
        case .paired: return onboarded ? .main : .decision
        }
    }

    enum Tab: Hashable, CaseIterable { case photos, albums, settings }

    let backend: Backend
    private let languageStore: AppLanguageStore
    @Published private(set) var language: AppLanguage
    @Published var settingsPath: [SettingsScreen.Route] = []
    @Published var phase: Phase { didSet { if phase != oldValue { decisionBusy = false } } }
    @Published private(set) var decisionBusy = false
    @Published var tab: Tab = .photos
    @Published private(set) var facts = FlowFacts()
    @Published private(set) var syncPairingId: String?
    @Published private(set) var access: MediaAccess = .full
    @Published private(set) var pickedBatch: PickedBatchSummary?
    @Published private(set) var autoRule = false
    @Published private(set) var ruleNote: String?
    private var pickerCallbackReceived = false
    // 系统选图器下滑或取消关闭时不触发完成回调，需在 sheet 收起时解锁决定页按钮并记取消日志
    @Published var pickerRequested = false {
        didSet {
            if !oldValue, pickerRequested {
                pickerCallbackReceived = false
                AppLog.log(phase == .decision ? "onboarding: picker presented" : "settings: picker presented")
            } else if oldValue, !pickerRequested {
                if !pickerCallbackReceived {
                    AppLog.log(phase == .decision ? "onboarding: pick cancelled, staying on decision" : "settings: picker cancelled")
                    if phase == .decision { decisionBusy = false }
                }
            }
        }
    }
    @Published var filePickerRequested = false {
        didSet { if oldValue, !filePickerRequested, phase == .decision { decisionBusy = false } }
    }
    @Published private(set) var pairing: PairingStatus = .notPaired
    @Published private(set) var scope: Set<String>?
    @Published private(set) var since: BackupSince?
    @Published private(set) var existingAlbums: Set<String>?
    private var knownScopeIds: Set<String> = []
    @Published var wantsScopeEditor = false
    @Published private(set) var backgroundNotice: BackgroundNotice?

    struct BackgroundNotice: Equatable {
        let body: String
        let canResolve: Bool
    }
    @Published var commandInFlight = false
    @Published private(set) var continuedBackupBanner: ContinuedBackupBannerState = .hidden
    @Published private(set) var continuedBackupRequestInFlight = false
    @Published var notice: UserNotice?
    @Published var showPairingRemovedNotice = false
    @Published var pendingWifiOff = false
    @Published private(set) var scopeUnreadable = false
    @Published private(set) var wifiOnly = true
    @Published private(set) var autoBackup = false
    @Published private(set) var backgroundCardDismissed = false
    @Published private(set) var reviewPromptState = ReviewPromptState()
    @Published private(set) var backgroundRefresh: BackgroundRefreshAvailability = .available
    @Published private(set) var notifyOnFailure = true
    @Published private(set) var notificationAuthorization: NotificationAuthorization = .notDetermined
    private var notificationRequestInFlight = false
    private(set) var transferMark: (orderId: Int64, bytes: Int64, at: Date)?
    @Published private(set) var folderCount = 0
    @Published private(set) var cacheBytes: Int64 = 0
    @Published private(set) var safeCleanupEstimatedBytes: Int64 = 0
    @Published private(set) var safeCleanupDesktopCapability: CleanupDesktopCapability = .unknown
    @Published private(set) var safeCleanupPeerRole: CleanupPeerRole = .unknown
    @Published private(set) var cleanupProjection = SafeCleanupProjection(pool: .empty)
    @Published private(set) var entitlementState: EntitlementState = .notStarted
    @Published private(set) var buyoutProducts: [BuyoutProduct] = []
    @Published private(set) var entitlementLedger = TrialLedgerRecord()
    @Published private(set) var verifiedEntitlementTransactionIds: Set<UInt64> = []
    @Published private(set) var buyoutFallbackBackupStats: BuyoutLocalBackupStats = .zero
    @Published private(set) var entitlementError: String?
    @Published var buyoutPresentation: BuyoutPresentation?
    @Published var buyoutToast: String?
    @Published private var liveState = TimelineLiveState()
    private var liveToken: UUID?
    private var cleanupReviewTask: Task<Void, Never>?
    private var cleanupReviewScheduled = false
    private var cleanupProjectionGeneration: UInt64 = 0
    private var pendingCommandTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingPickedNoticeTask: Task<Void, Never>?

    var hasPendingCleanupReviewTask: Bool { cleanupReviewScheduled }

    var settingsOpener: @MainActor () -> Void = {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    var cameraAuthorized: () -> Bool = { AVCaptureDevice.authorizationStatus(for: .video) == .authorized }
    var isForegroundActive: @MainActor () -> Bool = { LiveBackend.isSystemForegroundActive() }
    var nowMsProvider: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    var cleanupReviewDelayNs: UInt64 = UInt64(ReviewPromptPolicy.cleanupReviewDelayMs) * 1_000_000
    var cleanupReviewSleep: (@Sendable (UInt64) async throws -> Void)?
    /// 关闭前一条紧急弹窗后等待 UIKit alert 退场动画（~250ms）再弹手选提醒，避免真机合并吞掉二次弹窗。
    var pickedNoticePresentDelayNs: UInt64 = 300_000_000
    var pickedNoticeSleep: (@Sendable (UInt64) async throws -> Void)?
    var cleanupReviewRequester: @MainActor () -> Void = {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            return
        }
        AppStore.requestReview(in: scene)
    }
    @Published var resumeToScan = false

    init(
        backend: Backend,
        languageStore: AppLanguageStore = AppLanguageStore(),
        isForegroundActive: @escaping @MainActor () -> Bool = { LiveBackend.isSystemForegroundActive() }
    ) {
        self.backend = backend
        self.languageStore = languageStore
        self.isForegroundActive = isForegroundActive
        let initialLanguage = languageStore.load()
        self.language = initialLanguage
        L.apply(initialLanguage, defaults: languageStore.userDefaults)
        let status = backend.pairing.status()
        phase = Self.launchPhase(status, onboarded: status != .notPaired && backend.engine.onboardedCurrent())
        refresh()
        syncEntitlement()
        // iOS 修改系统照片权限会终止进程，回到 App 时可能是冷启动
        resumeAutoRuleAfterSettings()
        refreshExistingAlbums()
        refreshNotificationAuthorization()
        backend.engine.observe { [weak self] in Task { @MainActor in self?.refresh() } }
        backend.entitlement?.observe { [weak self] in self?.syncEntitlement() }
        liveToken = backend.live.observe { [weak self] event in
            guard case .state(let s) = event, let self else { return }
            let becameConnected = !self.liveState.connected && s.connected
            self.liveState = s
            if becameConnected {
                self.refreshSafeCleanupSummary()
            }
        }
    }

    deinit {
        guard let token = liveToken else { return }
        let feed = backend.live
        Task { @MainActor in feed.remove(token) }
    }

    func sceneBecameActive() {
        refresh()
        if let entitlement = backend.entitlement {
            Task {
                await entitlement.refresh()
                syncEntitlement()
            }
        }
        resumeAutoRuleAfterSettings()
        refreshExistingAlbums()
        refreshNotificationAuthorization()
    }

    func refreshAccess() { access = backend.media.access() }

    func refreshNotificationAuthorization() {
        Task {
            notificationAuthorization = await backend.engine.notificationAuthorization()
        }
    }

    func refreshExistingAlbums() {
        Task {
            existingAlbums = await backend.media.existingAlbumIds()
        }
    }

    func refresh() {
        syncPairingId = backend.engine.syncPairingId
        facts = backend.engine.facts()
        pickedBatch = backend.engine.pickedSummary()
        if notice?.kind == .pickedIncomplete, !(pickedBatch?.needsUserAlert ?? false) {
            notice = nil
        }
        autoRule = backend.engine.autoRule()
        continuedBackupBanner = backend.engine.continuedBackupBanner()
        if let v = facts.view, let id = v.currentOrderId {
            if transferMark?.orderId != id || transferMark?.bytes != v.currentBytesSent { transferMark = (id, v.currentBytesSent, Date()) }
        } else { transferMark = nil }
        let accessBefore = access
        access = backend.media.access()
        if access != accessBefore { AppLog.log("photo access now \(access) (was \(accessBefore))") }
        pairing = backend.pairing.status()
        if backend.pairingRemovedNotice.pending() {
            if pairing == .notPaired { showPairingRemovedNotice = true }
            else { backend.pairingRemovedNotice.dismiss() }
        }
        let next = Self.phase(phase, whenPairing: pairing)
        if next != phase { AppLog.log("pairing cleared while in \(phase); back to onboarding"); tab = .photos; phase = next }
        rereadSavedScope()
        wifiOnly = backend.engine.wifiOnly()
        autoBackup = backend.engine.autoBackup()
        backgroundCardDismissed = backend.engine.backgroundCardDismissed()
        reviewPromptState = backend.reviewPrompt.state()
        notifyOnFailure = backend.engine.notifyOnFailure()
        backgroundRefresh = backend.engine.backgroundRefresh()
        backgroundNotice = Self.backgroundNotice(backgroundRefresh, backgroundRequested: autoBackup)
        folderCount = backend.engine.folderSourceCount()
        cacheBytes = backend.cacheStorage.totalCacheBytes()
        safeCleanupPeerRole = backend.safeCleanup.peerRole
        safeCleanupDesktopCapability = backend.safeCleanup.desktopCapability
        syncEntitlement()
        presentPickedIncompleteNoticeIfNeeded()
    }

    /// 手选批次存在未展示的失败/中断结果、未发系统通知且 App 处于活跃前台时，弹出一次原生 `UserNotice` alert。
    /// 若当前已有其他紧急提示框，暂不覆盖，等关闭或下次刷新时呈现。
    func presentPickedIncompleteNoticeIfNeeded() {
        guard notice == nil else { return }
        guard pairing != .notPaired else { return }
        guard isForegroundActive() else { return }
        guard let summary = pickedBatch, summary.needsUserAlert else { return }
        let (title, body) = FailureNotifier.pickedIncompleteCopy(for: summary)
        notice = UserNotice(title: title, message: body, kind: .pickedIncomplete)
    }

    func dismissNotice(id expectedID: UUID? = nil) {
        guard let current = notice else { return }
        if let expectedID, current.id != expectedID { return }
        let wasPicked = (current.kind == .pickedIncomplete)
        notice = nil
        if wasPicked {
            dismissPickedNotice()
        } else {
            schedulePendingPickedNoticePresentation()
        }
    }

    private func schedulePendingPickedNoticePresentation() {
        pendingPickedNoticeTask?.cancel()
        let delayNs = pickedNoticePresentDelayNs
        let sleepFn = pickedNoticeSleep ?? { ns in try await Task.sleep(nanoseconds: ns) }
        pendingPickedNoticeTask = Task { @MainActor [weak self] in
            if delayNs > 0 {
                do {
                    try await sleepFn(delayNs)
                } catch {
                    return
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.pendingPickedNoticeTask = nil
            self.presentPickedIncompleteNoticeIfNeeded()
        }
    }

    func waitForPendingPickedNoticePresentation() async {
        await pendingPickedNoticeTask?.value
    }

    func dismissPickedNotice() {
        pendingPickedNoticeTask?.cancel()
        pendingPickedNoticeTask = nil
        backend.engine.dismissPickedNotice()
        if notice?.kind == .pickedIncomplete {
            notice = nil
        }
        pickedBatch = backend.engine.pickedSummary()
    }

    func handleNotificationTap(identifier: String, userInfo: [String: String] = [:]) {
        guard FailureNotifier.isPickedIncompleteNotification(identifier: identifier, userInfo: userInfo) else { return }
        AppLog.log("notify: dismissing picked incomplete notice on notification tap")
        dismissPickedNotice()
    }

    func syncEntitlement() {
        guard let entitlement = backend.entitlement else { return }
        entitlementState = entitlement.state
        buyoutProducts = entitlement.products
        entitlementLedger = entitlement.ledgerSnapshot
        verifiedEntitlementTransactionIds = entitlement.verifiedTransactionIds
        buyoutFallbackBackupStats = entitlement.fallbackBackupStats
        entitlementError = entitlement.lastError
    }

    func presentBuyout(trigger: BuyoutPresentationTrigger) {
        buyoutPresentation = BuyoutPresentation(trigger: trigger)
    }

    @discardableResult
    func requireWriteOrPresentBuyout() -> Bool {
        syncEntitlement()
        guard entitlementState.canWriteAndCleanup else {
            presentBuyout(trigger: .expiredGate)
            return false
        }
        return true
    }

    func requestPickPhotos() {
        guard requireWriteOrPresentBuyout() else { return }
        pickerRequested = true
    }

    func requestPickFiles() {
        guard requireWriteOrPresentBuyout() else { return }
        filePickerRequested = true
    }

    func refreshEntitlement() async {
        guard let entitlement = backend.entitlement else { return }
        await entitlement.refresh()
        syncEntitlement()
    }

    func refreshBuyoutFallbackStats() async {
        guard let entitlement = backend.entitlement else { return }
        await entitlement.refreshFallbackBackupStats()
        syncEntitlement()
    }

    func reloadBuyoutProducts() async throws -> [BuyoutProduct] {
        guard let entitlement = backend.entitlement else { return [] }
        let loaded = try await entitlement.reloadProducts()
        syncEntitlement()
        return loaded
    }

    func purchaseBuyout(productId: String) async throws -> BuyoutPurchaseOutcome {
        guard let entitlement = backend.entitlement else { return .userCancelled }
        let outcome = try await entitlement.purchase(productId: productId)
        syncEntitlement()
        return outcome
    }

    func restoreBuyoutPurchases() async throws {
        guard let entitlement = backend.entitlement else { return }
        try await entitlement.restorePurchases()
        syncEntitlement()
    }

    func activateOneTimeGrace() throws {
        guard let entitlement = backend.entitlement else { throw TrialLedgerError.graceNotEligible }
        try entitlement.activateOneTimeGrace()
        syncEntitlement()
    }

    func extendGraceFromHero() {
        do {
            try activateOneTimeGrace()
            buyoutToast = L.s("ios_buyout_grace_activated_toast")
            Haptics.success()
        } catch {
            AppLog.log("entitlement: hero grace activation failed: \(error)")
            notice = UserNotice(message: error.localizedDescription)
            Haptics.failure()
        }
    }

    var effectiveLocale: Locale { L.currentLocale }

    func setLanguage(_ next: AppLanguage) {
        guard next != language else { return }
        languageStore.save(next)
        L.apply(next, defaults: languageStore.userDefaults)
        language = next
        refresh()
        AppLog.log("settings: language changed to \(next.rawValue)")
    }

    func refreshCacheBytes() {
        cacheBytes = backend.cacheStorage.totalCacheBytes()
    }

    func clearCache() {
        backend.cacheStorage.clearCache()
        cacheBytes = backend.cacheStorage.totalCacheBytes()
        AppLog.log("settings: cleared three-bucket cache, now=\(cacheBytes) bytes")
    }

    private func rereadSavedScope() {
        do {
            scope = try backend.media.savedScope()
            since = try backend.media.savedSince()
            knownScopeIds = backend.media.knownAlbums()
            scopeUnreadable = false
        } catch {
            if !scopeUnreadable { AppLog.log("backup-scope: unreadable: \(error)") }
            scope = nil
            since = nil
            scopeUnreadable = true
        }
    }

    func refreshFolderCount() {
        folderCount = backend.engine.folderSourceCount()
        rereadSavedScope()
    }

    private func settingWriteFailed(_ what: String, _ error: Error) {
        if case EntitlementGateError.readOnlyBlocked = error {
            refresh()
            presentBuyout(trigger: .expiredGate)
            return
        }
        AppLog.log("settings: write failed (\(what)): \(error)")
        refresh()
        notice = UserNotice(message: L.s("setting_save_failed"))
    }

    private func commandFailed(_ what: String, _ error: Error) {
        if case EntitlementGateError.readOnlyBlocked = error {
            presentBuyout(trigger: .expiredGate)
            return
        }
        AppLog.log("command failed (\(what)): \(error)")
        notice = UserNotice(message: L.s("command_failed"))
    }

    private func launchCommandTask(_ body: @escaping @MainActor (AppModel) async -> Void) {
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.pendingCommandTasks.removeValue(forKey: id) }
            guard let self else { return }
            await body(self)
        }
        pendingCommandTasks[id] = task
    }

    func waitForPendingCommands() async {
        while let next = pendingCommandTasks.values.first {
            await next.value
        }
    }

    private func runCommand(_ what: String, _ op: @escaping () async throws -> Void) {
        guard !commandInFlight else { return }
        commandInFlight = true
        launchCommandTask { model in
            do { try await op() } catch { model.commandFailed(what, error) }
            model.commandInFlight = false
            model.refresh()
        }
    }
}

// MARK: - 连接与首页投影状态

extension AppModel {
    private var pairingLost: Bool { if case .lost = pairing { return true } else { return false } }

    var daysSinceLastReachable: Int? {
        let t = facts.lastReachableAt
        guard t > 0 else { return nil }
        return Int((Int64(Date().timeIntervalSince1970 * 1000) - t) / 86_400_000)
    }

    var pairedAtMs: Int64? { backend.pairing.pairedAtMs() }

    var connection: ConnectionState {
        connectionStateOf(
            pairingLost: pairingLost,
            state: liveState,
            daysUnreachable: daysSinceLastReachable
        )
    }

    var settingsAlert: Bool {
        HomeProjection.settingsAlert(
            connection: connection,
            hasBackgroundNotice: backgroundNotice != nil,
            entitlement: entitlementState
        )
    }

    var desktopName: String? {
        switch pairing {
        case .paired(let n), .lost(let n): return n
        case .notPaired: return nil
        }
    }

    var cancelRemainingCount: Int64? {
        guard !connection.needsRepair, facts.state == .paused || facts.state == .waiting else { return nil }
        return facts.remaining.flatMap { $0 > 0 ? $0 : nil }
    }

    var selectedAlbumCount: Int? {
        let albumScope = scope?.filter { !$0.hasPrefix("folder:") }
        return ScopePolicy.selectedExistingCount(selected: albumScope, existing: existingAlbums)
    }

    var selectedFolderCount: Int {
        let folderIds = scope?.filter { $0.hasPrefix("folder:") } ?? []
        if !folderIds.isEmpty { return folderIds.count }
        let unified = knownScopeIds.union(scope ?? []).contains { $0.hasPrefix("folder:") }
        return unified ? 0 : folderCount
    }

    var noAlbums: Bool {
        !ScopePolicy.hasUsableScope(selected: scope, known: knownScopeIds, existingAlbums: existingAlbums, folderCount: folderCount)
    }

    var sourceAvailability: SourceAvailability {
        SourceAvailability(autoRule: autoRule, photoAccess: access,
                           hasUsableFolder: SourceAvailability.hasUsableFolder(selected: scope, known: knownScopeIds, folderCount: folderCount),
                           hasSelectedAlbum: (selectedAlbumCount ?? 0) > 0)
    }

    var ruleHint: String? {
        if let ruleNote { return ruleNote }
        guard autoRule else { return nil }
        switch access {
        case .full: return nil
        case .partial: return sourceAvailability.needsFullPhotoAccessSettings ? L.s("auto_backup_rule_partial_hint") : nil
        case .none: return sourceAvailability.showsDeniedPhotoHint ? L.s("auto_backup_rule_none_hint") : nil
        }
    }

    var autoRuleBlocked: Bool { sourceAvailability.showsGlobalPhotoBlock }

    var backupAvailability: BackupAvailability {
        BackupAvailability(hasUsableSource: sourceAvailability.hasUsableSource,
                           isTransferring: uiState.isRunning)
    }

    nonisolated static func blockedHeroOffersSettings(autoRule: Bool, access: MediaAccess, hasUsableFolder: Bool = false) -> Bool {
        autoRule && access != .full && !hasUsableFolder
    }
    var blockedHeroOffersSettings: Bool { sourceAvailability.showsGlobalPhotoBlock }

    var showsMixedAlbumIncomplete: Bool { sourceAvailability.mixedAlbumIncomplete }

    var uiState: BackupUiState { HomeProjection.backupUiState(facts, noAlbums: noAlbums, pickedBatch: pickedBatch) }
    var triplet: BackupTriplet? { HomeProjection.triplet(facts, scopeSaved: scope != nil) }

    static func backgroundNotice(_ refresh: BackgroundRefreshAvailability, backgroundRequested: Bool) -> BackgroundNotice? {
        guard backgroundRequested else { return nil }
        switch refresh {
        case .available: return nil
        case .denied: return BackgroundNotice(body: L.s("background_refresh_off_notice"), canResolve: true)
        case .restricted: return BackgroundNotice(body: L.s("background_refresh_restricted_notice"), canResolve: false)
        }
    }
}

// MARK: - 引导位与范围决策

extension AppModel {
    nonisolated static func photosGuideOf(_ f: GuideFacts) -> PhotosGuide {
        if f.finished { return .none }
        if !f.scopeOn { return f.firstChoicePending ? .enableScope : .none }
        if f.firstUploaded && !f.backgroundOn { return .enableBackground }
        return .none
    }

    nonisolated static func scopeEmptyHintShown(_ f: GuideFacts, inScope: Int64?) -> Bool { f.scopeOn && inScope == 0 }

    var guideFacts: GuideFacts {
        GuideFacts(scopeOn: autoRule && (scopeUnreadable || !noAlbums), firstUploaded: facts.lastSuccessAt > 0,
                   backgroundOn: Self.backgroundBackupOn(intent: autoBackup, refresh: backgroundRefresh), finished: backgroundCardDismissed,
                   firstChoicePending: !scopeUnreadable && scope == nil && folderCount == 0)
    }

    nonisolated static func backgroundBackupOn(intent: Bool, refresh: BackgroundRefreshAvailability) -> Bool {
        switch refresh {
        case .available: return intent
        case .denied: return false
        case .restricted: return true
        }
    }

    var scopeGuideActionKey: String {
        if !autoRule && sourceAvailability.needsFullPhotoAccessSettings { return "auto_backup_blocked_action" }
        return "photos_guide_enable"
    }

    var backgroundGuideActionKey: String { backgroundRefresh == .available ? "photos_guide_enable" : "background_refresh_notice_action" }

    var photosGuide: PhotosGuide { Self.photosGuideOf(guideFacts) }

    var scopeEmptyHint: String? {
        guard Self.scopeEmptyHintShown(guideFacts, inScope: triplet?.n) else { return nil }
        let name = desktopName ?? L.s("storage_device_default")
        if case .since(let ms)? = since {
            return L.f("photos_scope_empty_since", SettingsScreen.scopeDate(Date(timeIntervalSince1970: Double(ms) / 1000)), name)
        }
        return L.f("photos_scope_empty_all", name)
    }

    func guideAction(_ guide: PhotosGuide) {
        switch guide {
        case .enableScope:
            guard requireWriteOrPresentBuyout() else { return }
            if autoRule { openScopeEditor() } else { setAutoRule(true) }
        case .enableBackground:
            guard requireWriteOrPresentBuyout() else { return }
            if !autoBackup { setAutoBackup(true) }
            if backgroundRefresh != .available { openAppSettings() }
        case .none:
            break
        }
    }

    func dismissGuide() {
        do {
            try backend.engine.dismissBackgroundCard()
            backgroundCardDismissed = true
            AppLog.log("photos-guide: dismissed")
        } catch { settingWriteFailed("onboarding-guide", error) }
    }

    func openScopeEditor() {
        tab = .settings
        wantsScopeEditor = true
    }

    var reviewPromptWriteURL: URL { ReviewPromptPolicy.writeReviewURL }

    var showsReviewPromptBanner: Bool {
        guard entitlementState.canWriteAndCleanup else { return false }
        let isTrouble: Bool
        if case .trouble = uiState { isTrouble = true } else { isTrouble = false }
        let activePairedAtMs: Int64?
        if case .paired = pairing { activePairedAtMs = pairedAtMs } else { activePairedAtMs = nil }
        return ReviewPromptPolicy.shouldShowBanner(
            ReviewPromptPolicy.Input(
                isDemo: backend.isDemo,
                pairedAtMs: activePairedAtMs,
                needsRepair: connection.needsRepair,
                nowMs: nowMsProvider(),
                confirmed: facts.confirmed,
                lastSuccessAt: facts.lastSuccessAt,
                countsReadable: facts.countsReadable,
                failed: facts.failed,
                unfinished: facts.unfinished,
                isRunning: uiState.isRunning || facts.state == .running,
                isPaused: uiState == .paused || facts.paused,
                isTrouble: isTrouble,
                state: reviewPromptState
            )
        )
    }

    func recordReviewBannerRateTapped() {
        reviewPromptState.bannerRated = true
        do {
            try backend.reviewPrompt.recordBannerRated()
            reviewPromptState = backend.reviewPrompt.state()
            AppLog.log("review-prompt: banner rate tapped")
        } catch {
            AppLog.log("review-prompt: banner rate persist failed: \(error)")
        }
    }

    func dismissReviewPromptBanner() {
        reviewPromptState.bannerDismissed = true
        do {
            try backend.reviewPrompt.recordBannerDismissed()
            reviewPromptState = backend.reviewPrompt.state()
            AppLog.log("review-prompt: banner dismissed")
        } catch {
            AppLog.log("review-prompt: banner dismiss persist failed: \(error)")
        }
    }

    func recordRateAppEntryTapped() {
        reviewPromptState.moreEntryTapped = true
        do {
            try backend.reviewPrompt.recordMoreEntryTapped()
            reviewPromptState = backend.reviewPrompt.state()
            AppLog.log("review-prompt: more entry tapped")
        } catch {
            AppLog.log("review-prompt: more entry persist failed: \(error)")
        }
    }

    private var isActivelyPaired: Bool {
        if case .paired = pairing { return true }
        return false
    }

    var safeCleanupEntryState: SafeCleanupEntryState {
        SafeCleanupEntryProjection.globalEntryState(
            isDemo: backend.isDemo,
            isPaired: isActivelyPaired,
            role: safeCleanupPeerRole,
            desktopCapability: safeCleanupDesktopCapability,
            isOnline: connection.status == .connected,
            estimatedBytes: safeCleanupEstimatedBytes
        )
    }

    func resolvedSourceAlbumId(for album: AlbumSummaryV2) -> String {
        if album.albumId.hasPrefix(AlbumKind.localMirrorPrefix) {
            return String(album.albumId.dropFirst(AlbumKind.localMirrorPrefix.count))
        }
        if let sourceKey = album.sourceKey, !sourceKey.isEmpty {
            return sourceKey
        }
        return album.albumId
    }

    func albumCleanupEntryKind(for album: AlbumSummaryV2, localNodeId: String?) -> AlbumCleanupEntryKind {
        let resolvedId = resolvedSourceAlbumId(for: album)
        let isLocalDevice = AlbumProjection.matchesLocalDevice(album.ownerDevice, localNodeId: localNodeId)
        return SafeCleanupEntryProjection.albumDetailEntryKind(
            isDemo: backend.isDemo,
            isPaired: isActivelyPaired,
            role: safeCleanupPeerRole,
            albumId: resolvedId,
            albumKind: album.kind,
            isLocalDeviceAlbum: isLocalDevice,
            desktopCapability: safeCleanupDesktopCapability,
            isOnline: connection.status == .connected,
            estimatedBytes: safeCleanupEstimatedBytes
        )
    }

    func refreshSafeCleanupSummary() {
        safeCleanupPeerRole = backend.safeCleanup.peerRole
        safeCleanupDesktopCapability = backend.safeCleanup.desktopCapability
        guard !backend.isDemo, isActivelyPaired else {
            cleanupProjectionGeneration &+= 1
            safeCleanupEstimatedBytes = 0
            cleanupProjection = SafeCleanupProjection(pool: .empty)
            return
        }
        let gen = cleanupProjectionGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            let pool = await self.backend.safeCleanup.loadPool()
            guard gen == self.cleanupProjectionGeneration else { return }
            let projection = SafeCleanupProjection(pool: pool)
            self.cleanupProjection = projection
            let snapshot = SafeCleanupScanSnapshot.project(
                from: projection,
                scope: .allInBackupScope,
                options: CleanupFilterOptions(),
                nowMs: self.nowMsProvider()
            )
            self.safeCleanupEstimatedBytes = snapshot.estimatedBytes
            if self.connection.status == .connected,
               self.backend.safeCleanup.desktopCapability == .unknown {
                await self.backend.safeCleanup.refreshDesktopCapability()
            }
            self.safeCleanupPeerRole = self.backend.safeCleanup.peerRole
            self.safeCleanupDesktopCapability = self.backend.safeCleanup.desktopCapability
        }
    }

    /// 进图库多选或打开大图查看器时按需加载 L2 移除资格投影；`forceReload` 为 `true` 时先失效缓存池再重建。
    func refreshCleanupProjection(forceReload: Bool = false) {
        guard !backend.isDemo, isActivelyPaired else {
            cleanupProjectionGeneration &+= 1
            cleanupProjection = SafeCleanupProjection(pool: .empty)
            return
        }
        cleanupProjectionGeneration &+= 1
        if forceReload {
            backend.safeCleanup.invalidatePool()
        }
        let scheduledGen = cleanupProjectionGeneration
        Task { @MainActor [weak self] in
            guard let self, self.cleanupProjectionGeneration == scheduledGen else { return }
            await self.reloadCleanupProjection(forceReload: false)
        }
    }

    /// 可 `await` 版本：存回系统相册后先按需失效 L2 缓存池，再重建 `cleanupProjection` 与可释放容量估算。
    func reloadCleanupProjection(forceReload: Bool = false) async {
        guard !backend.isDemo, isActivelyPaired else {
            cleanupProjectionGeneration &+= 1
            cleanupProjection = SafeCleanupProjection(pool: .empty)
            safeCleanupEstimatedBytes = 0
            return
        }
        cleanupProjectionGeneration &+= 1
        if forceReload {
            backend.safeCleanup.invalidatePool()
        }
        let gen = cleanupProjectionGeneration
        let pool = await backend.safeCleanup.loadPool()
        guard gen == cleanupProjectionGeneration else { return }
        let projection = SafeCleanupProjection(pool: pool)
        cleanupProjection = projection
        let snapshot = SafeCleanupScanSnapshot.project(
            from: projection,
            scope: .allInBackupScope,
            options: CleanupFilterOptions(),
            nowMs: nowMsProvider()
        )
        safeCleanupEstimatedBytes = snapshot.estimatedBytes
    }

    /// 单张或多选「仅从手机移除」成功后零延迟更新 L2 投影与估算容量。
    func applyRemovedFromPhone(localIdentifiers: Set<String>) {
        cleanupProjectionGeneration &+= 1
        if !localIdentifiers.isEmpty {
            cleanupProjection = cleanupProjection.removing(localIdentifiers: localIdentifiers)
        } else {
            backend.safeCleanup.invalidatePool()
        }
        refreshSafeCleanupSummary()
    }

    func shouldRequestCleanupReview(for result: SafeCleanupExecutionResult, hadError: Bool = false) -> Bool {
        ReviewPromptPolicy.shouldRequestCleanupReview(
            ReviewPromptPolicy.CleanupReviewInput(
                isDemo: backend.isDemo,
                deletedCount: result.deletedCount,
                hadError: hadError || result.ledgerCommitFailed,
                cancelled: result.cancelledMidWay,
                state: reviewPromptState
            )
        )
    }

    func scheduleCleanupReviewIfEligible(for result: SafeCleanupExecutionResult, hadError: Bool = false) {
        guard !cleanupReviewScheduled else { return }
        guard shouldRequestCleanupReview(for: result, hadError: hadError) else { return }
        // Item 10：先仅置位瞬态待执行标记；仅在延迟结束后真正发起原生请求时才持久化终生标记。
        cleanupReviewScheduled = true
        let delayNs = cleanupReviewDelayNs
        let sleepFn = cleanupReviewSleep ?? { ns in try await Task.sleep(nanoseconds: ns) }
        cleanupReviewTask?.cancel()
        cleanupReviewTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if delayNs > 0 {
                    try await sleepFn(delayNs)
                }
            } catch {
                self.cleanupReviewScheduled = false
                self.cleanupReviewTask = nil
                return
            }
            guard !Task.isCancelled else {
                self.cleanupReviewScheduled = false
                self.cleanupReviewTask = nil
                return
            }
            self.cleanupReviewScheduled = false
            self.cleanupReviewTask = nil
            guard self.shouldRequestCleanupReview(for: result, hadError: hadError) else { return }
            self.reviewPromptState.cleanupReviewRequested = true
            do {
                try self.backend.reviewPrompt.recordCleanupReviewRequested()
                self.reviewPromptState = self.backend.reviewPrompt.state()
            } catch {
                AppLog.log("review-prompt: cleanup review persist failed: \(error)")
            }
            self.cleanupReviewRequester()
            AppLog.log("review-prompt: native review requested after safe cleanup")
        }
    }
}

// MARK: - 用户操作与引导流程

extension AppModel {
    var notifyToggleOn: Bool { NotifyToggle.displayValue(preference: notifyOnFailure, authorization: notificationAuthorization) }

    func setNotifyToggle(_ on: Bool) {
        guard on else {
            if writeNotifyOnFailure(false) {
                AppLog.log("settings: notify toggle off result=disabled")
            }
            return
        }
        Task {
            let auth = await backend.engine.notificationAuthorization()
            notificationAuthorization = auth
            switch NotifyToggle.turnOnAction(authorization: auth) {
            case .enable:
                if writeNotifyOnFailure(true) {
                    AppLog.log("settings: notify toggle on result=enabled")
                }
            case .requestAuthorization:
                guard !notificationRequestInFlight else { return }
                notificationRequestInFlight = true
                let after = await backend.engine.requestNotificationAuthorization()
                notificationRequestInFlight = false
                notificationAuthorization = after
                if writeNotifyOnFailure(after == .authorized) {
                    AppLog.log("settings: notify toggle on result=requested→\(after == .authorized ? "authorized" : "denied")")
                }
            case .openSystemSettings:
                AppLog.log("settings: notify toggle on result=openSettings")
                backend.engine.openNotificationSettings()
            }
        }
    }

    @discardableResult
    private func writeNotifyOnFailure(_ on: Bool) -> Bool {
        do { try backend.engine.setNotifyOnFailure(on); notifyOnFailure = on; return true }
        catch { settingWriteFailed("notify-on-failure", error); return false }
    }

    @MainActor func openSettingsFromBlockedHero() {
        AppLog.log("auto-rule: blocked (photo access=\(access)), opening app settings")
        openAppSettings()
    }

    @MainActor func adjustScopeFromIncompleteAlbum() {
        AppLog.log("auto-rule: mixed scope, photo access=\(access), opening scope editor")
        openScopeEditor()
    }

    func setAutoRule(_ on: Bool) {
        ruleNote = nil
        guard on else {
            do {
                try backend.engine.setAutoRule(false)
                autoRule = false
                AppLog.log("settings: auto-rule toggle off")
            } catch { settingWriteFailed("auto-rule", error) }
            return
        }
        guard requireWriteOrPresentBuyout() else { return }
        if backend.media.access() == .partial && !sourceAvailability.hasUsableFolder {
            do { try backend.engine.setPendingFullPhotoAccess(true) } catch { AppLog.log("auto-rule: pending mark write failed: \(error)") }
            AppLog.log("auto-rule: partial photo access, opening system settings for full access")
            openAppSettings()
            return
        }
        launchCommandTask { model in
            await model.enableAutoRuleWithoutPhotoGate()
        }
    }

    private func enableAutoRuleWithoutPhotoGate() async {
        access = backend.media.access()
        do { try backend.engine.setAutoRule(true); autoRule = true } catch { settingWriteFailed("auto-rule", error); return }
        AppLog.log("settings: auto-rule toggle on photo access=\(access)")
        refresh()
        if access == .full { refreshExistingAlbums() }
        if noAlbums { openScopeEditor() } else { await backend.engine.wakeForUserAction() }
    }

    private func applyAutoRuleAccess(_ granted: MediaAccess) async {
        guard requireWriteOrPresentBuyout() else { return }
        access = granted
        AppLog.log("settings: auto-rule photo access after prompt=\(granted)")
        switch granted {
        case .full:
            do { try backend.engine.setAutoRule(true); autoRule = true } catch { settingWriteFailed("auto-rule", error); return }
            refresh()
            refreshExistingAlbums()
            if noAlbums { openScopeEditor() } else { await backend.engine.wakeForUserAction() }
        case .partial:
            let n = await backend.engine.sendAllowedPhotos()
            ruleNote = L.s("auto_backup_rule_partial_hint")
            AppLog.log("auto-rule: partial photo access, sent allowed photos n=\(n), rule stays off")
        case .none:
            ruleNote = L.s("auto_backup_rule_denied_hint")
        }
        refresh()
    }

    func resumeAutoRuleAfterSettings() {
        guard backend.engine.pendingFullPhotoAccess() else { return }
        do { try backend.engine.setPendingFullPhotoAccess(false) } catch { AppLog.log("auto-rule: pending mark clear failed: \(error)"); return }
        guard phase == .main else { AppLog.log("auto-rule: back from settings outside main (\(phase)); dropped"); return }
        let now = backend.media.access()
        AppLog.log("auto-rule: back from settings, photo access=\(now)")
        launchCommandTask { model in
            await model.applyAutoRuleAccess(now)
        }
    }

    func pickedChosen(_ items: [(fileName: String, mimeType: String, payload: PickedPayload)]) {
        pickerCallbackReceived = true
        guard !items.isEmpty else {
            if phase == .decision {
                AppLog.log("onboarding: pick cancelled, staying on decision")
                decisionBusy = false
            } else {
                AppLog.log("settings: picker cancelled")
            }
            return
        }
        guard requireWriteOrPresentBuyout() else {
            if phase == .decision { decisionBusy = false }
            return
        }
        AppLog.log("picked: \(items.count) chosen")
        if phase == .decision { decisionBusy = true }
        launchCommandTask { model in
            let added = await model.backend.engine.addPicked(items)
            if added > 0 { AppLog.log("picked: \(added) registered") }
            model.refresh()
            guard model.phase == .decision else { return }
            guard added > 0 else {
                AppLog.log("onboarding: pick registered nothing, staying on decision")
                model.decisionBusy = false
                return
            }
            model.markDecided(via: "pick")
            model.phase = .main
        }
    }

    func decisionShown() {
        AppLog.log("onboarding: decision shown")
    }

    func decisionChooseScope() {
        guard phase == .decision, !decisionBusy, requireWriteOrPresentBuyout() else { return }
        do {
            try backend.engine.setAutoRule(true)
        } catch {
            settingWriteFailed("auto-rule", error)
            return
        }
        autoRule = true
        AppLog.log("onboarding: auto backup enabled, opening scope")
        phase = .chooseAlbums
    }

    func decisionPickPhotos() {
        guard !decisionBusy, requireWriteOrPresentBuyout() else { return }
        decisionBusy = true
        pickerRequested = true
    }

    func decisionPickFiles() {
        guard phase == .decision, !decisionBusy, requireWriteOrPresentBuyout() else { return }
        decisionBusy = true
        filePickerRequested = true
    }

    func leaveFirstScope() {
        guard phase == .chooseAlbums else { return }
        phase = .decision
    }

    private func markDecided(via: String) {
        do {
            try backend.engine.finishOnboarding()
            AppLog.log("onboarding: marked onboarded via=\(via)")
        } catch { settingWriteFailed("onboarded", error) }
    }

    func remainingSnapshot() async -> RemainingSnapshot? {
        do { return try await backend.engine.remainingSnapshot() } catch { commandFailed("remaining-snapshot", error); return nil }
    }

    func cancelRemaining(_ snapshot: RemainingSnapshot) {
        runCommand("cancel-remaining") { _ = try await self.backend.engine.cancelRemaining(snapshot) }
    }

    func restoreSkipped() {
        guard requireWriteOrPresentBuyout() else { return }
        runCommand("restore-skipped") { try await self.backend.engine.restoreSkipped() }
    }
    func acknowledgeMissingSource() { backend.engine.acknowledgeMissingSource(); refresh() }

    func setAutoBackup(_ on: Bool) {
        if on, !requireWriteOrPresentBuyout() { return }
        do { try backend.engine.setAutoBackup(on); autoBackup = on } catch { settingWriteFailed("auto-backup", error) }
    }

    func setWifiOnly(_ on: Bool) {
        if on { writeWifiOnly(true) } else { pendingWifiOff = true; AppLog.log("wifi-only: off requested, confirm shown") }
    }

    func confirmWifiOff() {
        pendingWifiOff = false
        AppLog.log("wifi-only: off confirmed")
        writeWifiOnly(false)
    }

    func cancelWifiOff() { pendingWifiOff = false; AppLog.log("wifi-only: off cancelled, still on") }

    func dismissWifiOffPrompt() { pendingWifiOff = false }

    private func writeWifiOnly(_ on: Bool) {
        do { try backend.engine.setWifiOnly(on); wifiOnly = on } catch { settingWriteFailed("wifi-only", error) }
    }

    @MainActor func openAppSettings() { settingsOpener() }

    func pauseOrResume() {
        if uiState == .paused || facts.paused {
            guard requireWriteOrPresentBuyout() else { return }
        }
        commandInFlight = true
        launchCommandTask { model in
            await model.backend.engine.pauseOrResume()
            model.commandInFlight = false
            model.refresh()
        }
    }

    func requestContinuedBackupFromHero() {
        guard !continuedBackupRequestInFlight, requireWriteOrPresentBuyout() else { return }
        continuedBackupRequestInFlight = true
        launchCommandTask { model in
            _ = await model.backend.engine.requestContinuedBackupForCurrentRound()
            model.continuedBackupRequestInFlight = false
            model.refresh()
        }
    }

    func syncItems() async throws -> [SyncItem] {
        try await backend.engine.syncItems()
    }

    private enum SyncRetryError: Error { case staleOrder }

    func retrySyncItem(_ id: SyncItem.ID) async throws {
        guard requireWriteOrPresentBuyout() else { return }
        guard try await backend.engine.retrySyncItem(id) else { throw SyncRetryError.staleOrder }
        refresh()
    }

    func retry() {
        guard requireWriteOrPresentBuyout() else { return }
        runCommand("retry-failed") { try await self.backend.engine.retryFailed() }
    }

    func paired(firstTime: Bool, settingSaveFailed: Bool) {
        if settingSaveFailed {
            AppLog.log("settings: write failed (auto-backup new desktop, ask again)")
            notice = UserNotice(message: L.s("setting_save_failed"))
        }
        refresh()
        refreshNotificationAuthorization()
        if firstTime {
            setAutoBackup(false)
            setAutoRule(false)
            phase = .decision
        } else {
            phase = .main
        }
    }

    func albumsChosen(_ selected: Set<String>, known: Set<String>, wantsAll: Bool, firstTime: Bool, onSaved: (() -> Void)? = nil) {
        Task {
            var previous: Set<String>?
            var previousSince: BackupSince?
            do { previous = try backend.media.savedScope(); previousSince = try backend.media.savedSince() } catch {
                AppLog.log("backup-scope: previous scope unreadable, treating every selected album as added: \(error)")
                previous = nil
                previousSince = nil
            }
            let since = ScopePolicy.sinceForSave(previous: previousSince, wantsAll: wantsAll, now: Date())
            let added = ScopePolicy.added(previous: previous, selected: selected)
            let widened = ScopePolicy.widened(previous: previousSince, next: since)
            do { try await backend.media.saveScope(selected, known: known, since: since) } catch {
                AppLog.log("backup-scope: save failed: \(error)")
                refresh()
                notice = UserNotice(message: L.s("scope_save_failed"))
                return
            }
            AppLog.log("backup-scope: saved sources=\(selected.count) since=\(since.isAll ? "all" : "today") added=\(added.count) widened=\(widened)")
            if firstTime { finishFirstScope() }
            refresh()
            refreshExistingAlbums()
            onSaved?()
            if !added.isEmpty || widened {
                if requireWriteOrPresentBuyout() {
                    await backend.engine.wakeForUserAction()
                    refresh()
                }
            }
        }
    }

    private func finishFirstScope() {
        AppLog.log("onboarding: first scope saved, entering home")
        markDecided(via: "scope")
        do { try backend.engine.setAutoRule(true); autoRule = true } catch { settingWriteFailed("auto-rule", error) }
        setAutoBackup(false)
        phase = .main
    }

    func disconnect() async {
        cleanupReviewTask?.cancel()
        cleanupReviewTask = nil
        cleanupReviewScheduled = false
        pendingPickedNoticeTask?.cancel()
        pendingPickedNoticeTask = nil
        await backend.pairing.disconnect()
        refresh()
        cleanupProjectionGeneration &+= 1
        safeCleanupEstimatedBytes = 0
        cleanupProjection = SafeCleanupProjection(pool: .empty)
        tab = .photos
        phase = .onboarding
    }

    nonisolated static func phase(_ phase: Phase, whenPairing pairing: PairingStatus) -> Phase {
        guard pairing == .notPaired, phase != .onboarding else { return phase }
        return .onboarding
    }

    func dismissPairingRemovedNotice() {
        backend.pairingRemovedNotice.dismiss()
        showPairingRemovedNotice = false
    }

    func consumeResumeToScan() { resumeToScan = false }

    func startOver() {
        cleanupReviewTask?.cancel()
        cleanupReviewTask = nil
        cleanupReviewScheduled = false
        pendingPickedNoticeTask?.cancel()
        pendingPickedNoticeTask = nil
        Task {
            await backend.pairing.clearLocal()
            refresh()
            cleanupProjectionGeneration &+= 1
            safeCleanupEstimatedBytes = 0
            cleanupProjection = SafeCleanupProjection(pool: .empty)
            tab = .photos
            resumeToScan = cameraAuthorized()
            phase = .onboarding
        }
    }
}
