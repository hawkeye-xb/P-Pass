import Foundation
import Network
import PPassBackgroundTasks
import PPassCore
import PPassMedia
import PPassTransport
import UIKit
import UniformTypeIdentifiers

/// 真实端口总装。
final class LiveBackend: @unchecked Sendable {
    let root: StorageRoot
    let logger: CoreLogger = OSLogger()
    let plane: ControlPlane
    let pairingStore: PairingStore
    let onboarded: OnboardedDesktopsStore
    let media: LiveMediaLibrary
    let window = ExecutionWindow()
    let scheduler: PlannedWakeScheduler
    let continuedBackup: ContinuedBackupController
    let idleTimerCoordinator: IdleTimerCoordinator
    let continuedCycleTracker = ContinuedBackupCycleTracker()
    let engine: FlowEngine
    let catchup: ForegroundCatchup
    let provider: NativeProvider
    let providerParker: ProviderIdleParker
    let orders: SQLiteOrderStore
    let offlineIndex: OfflineMetadataIndex
    let savedToGalleryStore: SavedToGalleryStore
    let threeBucketCache: ThreeBucketCache
    let localLibrary: LocalFirstOriginals
    let control: FlowControlStore
    private let retryLeases: FlowRetryLeases
    /// 目录来源注册表（单进程唯一实例）及运行时替换 Composite 集合的落点。
    let folders: FolderRegistry
    private let compositeMedia: CompositeMediaSource
    private let compositeImporter: CompositeImporter
    private let folderPartsLock = NSLock()
    private var folderPartsCache: [String: (source: FolderMediaSource, importer: FolderImporter)] = [:]
    let settings: BackupSettings
    let autoPrefs: AutoBackupPrefs
    let notifyPrefs: NotifyOnFailurePrefs
    let cardPrefs: BackgroundBackupOfferPrefs
    let pendingAccessPrefs: PendingFullPhotoAccessPrefs
    let noticeStore: DefinitiveNoticeStore
    let pairingRemovedNotice: PairingRemovedNoticeStore
    let reviewPromptPrefs: ReviewPromptPrefs
    let picked: PickedQueue
    let autoRule: AutoBackupRulePrefs
    let pairingLoss = PairingLoss()
    let sentinel: SentinelStore
    let heartbeat: ForegroundHeartbeat
    let timelineLive: LiveTimelineFeed
    let network = NetworkState()
    let engineModel: LiveEngineModel
    let mediaWatcher: MediaChangeWatcher
    let providerLeaseCoordinator: ProviderLeaseCoordinator
    let livePhotoBackfill: LivePhotoBackfillCoordinator
    let entitlementAccess = EntitlementAccessBox()
    let entitlementStore: EntitlementStore
    let entitlementService: LiveEntitlementService
    private let notificationCenter: LocalNotificationCenterPort
    private(set) var rejectedCleanup: RejectedPairingCleanup!
    fileprivate let photoSource: PhotoMediaSource
    private let sourceAlbumResolver: SourceAlbumResolver
    private(set) var factsCoordinator: FactsCoordinator!
    private let timelineLock = NSLock()
    private var liveTimeline: LiveTimeline?
    private var originalsCoordinator: OriginalAssetCoordinator?
    private var safeCleanupService: LiveSafeCleanupService?
    private let latestViewBox = EngineViewBox()

    /// 拆分引擎态快刷新（0 次 PhotoKit 查询）与媒体事实重算（仅相册变更、改范围、回前台、授权变更、启动时触发）。
    final class FactsCoordinator: @unchecked Sendable {
        private let startMediaWatcher: @Sendable () -> Void
        private let readEngineView: @Sendable () async -> (known: Bool, view: EngineView)
        private let readOrderCounts: @Sendable (_ nowMs: Int64, _ refreshMedia: Bool) async -> Result<OrderCounts, Error>
        private let readMergedDuplicates: @Sendable () -> Int
        private let readLastReachableAt: @Sendable () -> Int64
        private let syncPairingLost: @Sendable () -> Void
        private let fetchInScopeTotal: @Sendable () async -> Int64?
        private let readBackgroundRefresh: @Sendable () async -> BackgroundRefreshAvailability
        private let publishFacts: @Sendable (FlowFacts, BackgroundRefreshAvailability) async -> Void
        private let evaluateNotices: @Sendable (_ useCachedAlbumsOnly: Bool) async -> Void
        private let nowMs: @Sendable () -> Int64

        private let cacheLock = NSLock()
        private var cachedInScopeTotal: Int64?
        private var mediaRefreshGeneration: UInt64 = 0

        init(
            startMediaWatcher: @escaping @Sendable () -> Void,
            readEngineView: @escaping @Sendable () async -> (known: Bool, view: EngineView),
            readOrderCounts: @escaping @Sendable (_ nowMs: Int64, _ refreshMedia: Bool) async -> Result<OrderCounts, Error>,
            readMergedDuplicates: @escaping @Sendable () -> Int,
            readLastReachableAt: @escaping @Sendable () -> Int64,
            syncPairingLost: @escaping @Sendable () -> Void,
            fetchInScopeTotal: @escaping @Sendable () async -> Int64?,
            readBackgroundRefresh: @escaping @Sendable () async -> BackgroundRefreshAvailability,
            publishFacts: @escaping @Sendable (FlowFacts, BackgroundRefreshAvailability) async -> Void,
            evaluateNotices: @escaping @Sendable (_ useCachedAlbumsOnly: Bool) async -> Void,
            nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
        ) {
            self.startMediaWatcher = startMediaWatcher
            self.readEngineView = readEngineView
            self.readOrderCounts = readOrderCounts
            self.readMergedDuplicates = readMergedDuplicates
            self.readLastReachableAt = readLastReachableAt
            self.syncPairingLost = syncPairingLost
            self.fetchInScopeTotal = fetchInScopeTotal
            self.readBackgroundRefresh = readBackgroundRefresh
            self.publishFacts = publishFacts
            self.evaluateNotices = evaluateNotices
            self.nowMs = nowMs
        }

        func refreshEngineState() async {
            let (known, view) = await readEngineView()
            let counts = await readOrderCounts(nowMs(), false)
            let mergedDuplicates = readMergedDuplicates()
            let backgroundRefresh = await readBackgroundRefresh()
            let cachedTotal = cacheLock.withLock { cachedInScopeTotal }
            var facts = FlowFacts(
                view: known ? EngineSnapshot(view) : nil,
                inScopeTotal: cachedTotal,
                lastReachableAt: readLastReachableAt()
            ).applying(counts: counts)
            facts.mergedDuplicates = mergedDuplicates
            syncPairingLost()
            await publishFacts(facts, backgroundRefresh)
        }

        func refreshMediaFacts() async {
            startMediaWatcher()
            let generation = cacheLock.withLock { () -> UInt64 in
                mediaRefreshGeneration &+= 1
                return mediaRefreshGeneration
            }
            let (known, view) = await readEngineView()
            let counts = await readOrderCounts(nowMs(), true)
            let inScopeTotal = await fetchInScopeTotal()
            cacheLock.withLock {
                if mediaRefreshGeneration == generation {
                    cachedInScopeTotal = inScopeTotal
                }
            }
            let mergedDuplicates = readMergedDuplicates()
            var facts = FlowFacts(
                view: known ? EngineSnapshot(view) : nil,
                inScopeTotal: inScopeTotal,
                lastReachableAt: readLastReachableAt()
            ).applying(counts: counts)
            facts.mergedDuplicates = mergedDuplicates
            syncPairingLost()
            await publishFacts(facts, await readBackgroundRefresh())
            await evaluateNotices(false)
        }

        func clearCachedMedia() {
            cacheLock.withLock {
                mediaRefreshGeneration &+= 1
                cachedInScopeTotal = nil
            }
        }
    }
    #if DEBUG
    let identityFingerprint: String
    #endif

    /// 存储根位于 App 私有目录 `Application Support/PPass/`（不可放 App Group，详见 StorageRoot）。
    static func resolveRoot(logger: CoreLogger) throws -> StorageRoot {
        let appSupport = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return try StorageRoot.resolve(appPrivateDirectory: appSupport, logger: logger)
    }

    /// 身份换新时清旧配对：此刻引擎未建，仅撤 BGTask 挂起唤醒。
    static func clearPairingBeforeStart(root: URL, logger: CoreLogger) throws {
        try applyDisconnectManifest(root: root, runtime: DisconnectActions(stopFlow: {}, cancelWakes: { BGTaskSubmitter().cancelAll() }, stopMedia: {}, clearThumbs: {}),
                                    logger: logger, external: .system)
    }

    static func resetIdentity(store: IdentitySecretStore = KeychainIdentityStore()) throws {
        let logger = OSLogger()
        let dir = try resolveRoot(logger: logger).url
        _ = try DeviceIdentity.becomeNewDevice(root: dir, store: store, reason: .userReset,
                                               clearPairing: { try clearPairingBeforeStart(root: dir, logger: logger) }, logger: logger)
    }

    /// 统一经 Composite 装配所有来源（与运行时替换、单测共用同一映射函数）。
    static func assembleMedia(folderSources: [FolderRecord], registry: FolderRegistry, directory: URL,
                              photoSource: MediaSource, photoImporter: MediaImporter,
                              provider: NativeProvider, logger: CoreLogger,
                              folderScope: FolderScopeProvider? = nil) -> (media: CompositeMediaSource, importer: CompositeImporter) {
        let parts = folderParts(records: folderSources, registry: registry, directory: directory, provider: provider, logger: logger, folderScope: folderScope)
        return (media: CompositeMediaSource(library: photoSource, others: parts.sources),
                importer: CompositeImporter(library: photoImporter, others: parts.importers))
    }

    static func folderParts(records: [FolderRecord], registry: FolderRegistry, directory: URL,
                            provider: NativeProvider, logger: CoreLogger,
                            folderScope: FolderScopeProvider? = nil) -> (sources: [FolderMediaSource], importers: [FolderImporter]) {
        (records.map { FolderMediaSource(registry: registry, sourceId: $0.id, directory: directory, logger: logger, scope: folderScope) },
         records.map { FolderImporter(registry: registry, sourceId: $0.id, directory: directory, provider: provider, logger: logger) })
    }

    static func engineInScope(_ bucketId: String, selected: Set<String>, since: BackupSince) -> Bool {
        ScopeKey.inScope(bucketId, selected: selected, since: since)
    }

    /// 有效选中集合：并入旧版目录，排除新版明确取消与待保存目录，不改存值。
    static func engineSelectedScope(saved: Set<String>?, known: Set<String>, records: [FolderRecord]) -> Set<String> {
        let available = Set(records.filter { $0.status != FolderMediaSource.pendingScopeStatus }
            .map { FolderMediaSource.bucketId(sourceId: $0.id) })
        let legacyFolders = ScopePolicy.initialFolderSelection(saved: saved, known: known, available: available)
        return (saved ?? []).union(legacyFolders)
    }

    static func activeFolderCount(records: [FolderRecord]) -> Int {
        records.filter { $0.status != FolderMediaSource.pendingScopeStatus }.count
    }

    /// 首次初始化自动备份规则：范围读失败时返回 nil 保留未初始化状态，不误落「关」。
    @discardableResult
    static func initializeAutoRuleIfAbsent(_ prefs: AutoBackupRulePrefs, access: MediaAccess,
                                           readScope: () throws -> Set<String>?, logger: CoreLogger = NoopLogger()) -> Bool? {
        if let stored = prefs.stored() { return stored }
        guard access == .full else { return prefs.initIfAbsent(current: false) }
        do {
            let saved = try readScope()
            return prefs.initIfAbsent(current: !(saved?.isEmpty ?? true))
        } catch {
            logger.log("auto-rule: scope unreadable, rule stays uninitialized: \(error)")
            return nil
        }
    }

    /// 通知侧「还有可用来源」口径：范围读失败按无来源（不猜来源），目录只数已保存有效的。
    static func noticeUsableSource(readScope: () throws -> Set<String>?, knownAlbums: Set<String>,
                                   folderRecords: [FolderRecord], photoAccess: MediaAccess,
                                   existingAlbumIds: (Set<String>) async -> Set<String>?,
                                   logger: CoreLogger = NoopLogger()) async -> Bool {
        let selected: Set<String>?
        do {
            selected = try readScope()
        } catch {
            logger.log("notify: scope unreadable, treating as no usable source: \(error)")
            return false
        }
        let albumSelected = selected?.contains { !$0.hasPrefix("folder:") } ?? false
        let existingAlbums = albumSelected ? await existingAlbumIds(selected ?? []) : nil
        return SourceAvailability.usableSource(selected: selected, known: knownAlbums,
                                               folderCount: activeFolderCount(records: folderRecords),
                                               existingAlbums: existingAlbums, photoAccess: photoAccess)
    }

    static func folderScopeProvider(media: LiveMediaLibrary, logger: CoreLogger) -> FolderScopeProvider {
        {
            do {
                let known = media.knownAlbums()
                guard let selected = try media.savedScope() else { return ([], known, .all) }
                return (selected, known, try media.savedSince() ?? .all)
            } catch {
                logger.log("backup-scope: folder scope unreadable, engine sees an empty scope: \(error)")
                return ([], ["folder:"], .all)
            }
        }
    }

    /// 先取钥匙串身份再碰存储：首次解锁前抛 `IdentityStoreError.locked` 供 AppBoot 等待。
    @MainActor
    init(
        identityStore: IdentitySecretStore = KeychainIdentityStore(),
        trialLedger: TrialKeychainLedger = TrialKeychainStore(),
        storeKit: StoreKit2Client = LiveStoreKit2Client(),
        notificationCenter: LocalNotificationCenterPort = LiveLocalNotificationCenter()
    ) throws {
        let fm = FileManager.default
        let logger = self.logger
        self.notificationCenter = notificationCenter
        root = try Self.resolveRoot(logger: logger)
        let dir = root.url
        let identity = try DeviceIdentity.load(root: dir, store: identityStore,
                                               clearPairing: { try Self.clearPairingBeforeStart(root: dir, logger: logger) }, logger: logger)
        plane = ControlPlane(secretKey: identity.key)
        #if DEBUG
        identityFingerprint = String(blake3Hex(data: identity.key).prefix(8))
        #endif
        pairingStore = PairingStore(root: dir)
        if let record = pairingStore.load() { LogRedact.registerDeviceNames([record.storageDeviceName]) } // 电脑名不进日志
        onboarded = OnboardedDesktopsStore(directory: dir, logger: logger)
        let pairingStore = self.pairingStore
        // 任何连接被配对电脑以 401/410 关闭均按配对失效触发清理，其余按连不上处理
        let onClosed = desktopCloseHandler(pairingStore: pairingStore, loss: pairingLoss, logger: logger)
        plane.setOnPeerClosed(onClosed)
        UnpairNotice.removeLegacyOutbox(root: dir, logger: logger)
        let savedStore = SavedToGalleryStore(directory: dir, logger: logger)
        savedToGalleryStore = savedStore
        media = LiveMediaLibrary(
            scopeStore: { BackupScopeStore(directory: dir, daemonNodeId: pairingStore.load()?.daemonNodeId, logger: logger) },
            savedStore: { savedStore }
        )
        provider = try NativeProvider(root: dir, onPeerClosed: onClosed)
        if let initialPairing = pairingStore.load(), !initialPairing.lost, !initialPairing.pairingId.isEmpty {
            provider.activatePairing(
                pairingId: initialPairing.pairingId,
                daemonNodeId: initialPairing.daemonNodeId,
                context: "startup",
                logger: logger
            )
        } else {
            provider.applyAllowedPeer(nil, context: "startup", logger: logger)
        }
        let parker = ProviderIdleParker(provider: provider, logger: logger)
        providerParker = parker
        orders = try SQLiteOrderStore(directory: dir, logger: logger)
        offlineIndex = try OfflineMetadataIndex(directory: dir, logger: logger)
        threeBucketCache = ThreeBucketCache(logger: logger)
        // 收件箱与账本同库独立连接：须在账本之后打开，防止损坏重建删掉文件
        let inbox = try Inbox(path: orders.path, history: PhotoKitChangeHistory(), log: { logger.log($0) })
        control = FlowControlStore(directory: dir, logger: logger)
        settings = BackupSettings(directory: dir, logger: logger)
        autoPrefs = AutoBackupPrefs(directory: dir, logger: logger)
        notifyPrefs = NotifyOnFailurePrefs(directory: dir, logger: logger)
        cardPrefs = BackgroundBackupOfferPrefs(directory: dir, logger: logger)
        pendingAccessPrefs = PendingFullPhotoAccessPrefs(directory: dir, logger: logger)
        noticeStore = DefinitiveNoticeStore(directory: dir, logger: logger)
        pairingRemovedNotice = PairingRemovedNoticeStore(directory: dir)
        reviewPromptPrefs = ReviewPromptPrefs(directory: dir, logger: logger)
        picked = PickedQueue(directory: dir, logger: logger)
        autoRule = AutoBackupRulePrefs(directory: dir, logger: logger)
        // 须在任何 markOnboarded 前定老用户通知开关默认值
        notifyPrefs.initIfAbsent(existingUser: pairingStore.load() != nil || onboarded.anyOnboarded())
        // 升级后仅补记一次当前配对电脑的已引导状态；写失败仅记日志（偏安全侧）
        let launchNode = pairingStore.load()?.daemonNodeId
        do {
            if try onboarded.initIfAbsent(daemonNodeId: launchNode, scopeNonEmpty: { Self.scopeNonEmpty(directory: dir, daemonNodeId: launchNode ?? "", logger: logger) }) {
                logger.log("onboarding: backfilled desktop=\(LogRedact.id(launchNode ?? "")) at init")
            }
        } catch { logger.log("onboarding: init backfill failed: \(error)") }
        let entitlementStore = EntitlementStore(
            storageRoot: dir,
            ledger: trialLedger,
            storeKit: storeKit,
            logger: logger
        )
        self.entitlementStore = entitlementStore
        let ordersForFallback = self.orders
        let offlineIndexForFallback = self.offlineIndex
        self.entitlementService = LiveEntitlementService(
            store: entitlementStore,
            localBackupStatsProvider: {
                BuyoutLocalBackupStatsReader.read(orders: ordersForFallback, offlineIndex: offlineIndexForFallback)
            },
            logger: logger
        )
        entitlementStore.primeFromLocalLedgerIfNeeded()
        _ = Self.applyEntitlementStateUpdate(
            entitlementAccess: entitlementAccess,
            window: window,
            newState: entitlementStore.state,
            storeKitVerified: entitlementStore.hasCompletedStoreKitCheck
        )
        let entitlementBox = self.entitlementAccess
        // 未配对或试用到期只读时不向系统注册任何后台唤醒任务，同时保留唤醒计划以便宽限/买断后无缝恢复
        scheduler = PlannedWakeScheduler(
            directory: dir,
            submitter: BGTaskSubmitter(),
            logger: logger,
            isPaired: { pairingStore.load() != nil },
            allowsScheduling: { entitlementBox.canWriteAndCleanup }
        )
        continuedBackup = ContinuedBackupController(
            logger: logger,
            formatCopy: Self.formatContinuedBackupCopy
        )
        idleTimerCoordinator = IdleTimerCoordinator(
            policy: .activeTransferExceptLowPower,
            logger: logger
        )

        let plane = self.plane
        let pairingId: @Sendable () -> String? = {
            guard let r = pairingStore.load(), !r.lost, !r.pairingId.isEmpty else { return nil }
            return r.pairingId
        }
        let desktop = ControlPlaneDesktop(client: ProtoClient(transport: CurrentPeerTransport(plane: plane, store: pairingStore)), localPairingId: pairingId)
        let media = self.media
        Self.initializeAutoRuleIfAbsent(autoRule, access: media.access(), readScope: { try media.savedScope() }, logger: logger)
        let folderRegistry = FolderRegistry(directory: dir, logger: logger)
        let sourceAlbumResolver = SourceAlbumResolver(
            lookupFolderName: { sourceId in folderRegistry.record(id: sourceId)?.displayName },
            listAlbumNames: { media.sourceAlbumEntries() }
        )
        self.sourceAlbumResolver = sourceAlbumResolver
        let offerDesktop = SourceAlbumAwareDesktop(
            inner: desktop,
            resolveBucketId: { [orders] seq in
                guard let id = Int64(exactly: seq) else { return nil }
                return (try? orders.get(id))?.bucketId
            },
            resolver: sourceAlbumResolver
        )
        let window = self.window
        let leaseCoordinator = ProviderLeaseCoordinator(isEngineBusy: { window.isHeld() })
        providerLeaseCoordinator = leaseCoordinator
        let primaryProvider = PrimaryCoordinatedBlobProvider(
            inner: FfiBlobProvider(provider: provider),
            coordinator: leaseCoordinator
        )
        retryLeases = FlowRetryLeases(store: control)
        let delivery = FlowDeliveryPort(provider: primaryProvider, currentPairingId: pairingId, desktop: offerDesktop,
                                        push: ControlPlanePush(transport: CurrentPeerTransport(plane: plane, store: pairingStore)), logger: logger, pairingLoss: pairingLoss, retries: retryLeases)
        let scope: @Sendable () -> Set<String> = {
            do {
                return Self.engineSelectedScope(saved: try media.savedScope(), known: media.knownAlbums(), records: folderRegistry.allRecords())
            } catch {
                logger.log("backup-scope: unreadable, engine sees an empty scope: \(error)")
                return []
            }
        }
        let since: @Sendable () -> BackupSince = {
            do { return try media.savedSince() ?? .all } catch {
                logger.log("backup-scope: since unreadable, album scope is empty anyway: \(error)")
                return .all
            }
        }
        let settings = self.settings
        let autoPrefs = self.autoPrefs
        let network = self.network
        let model = LiveEngineModel()
        engineModel = model
        // 用盒子延后绑定引擎单写者以确认删除审计 outbox
        let engineBox = EngineBox()
        let audit = AuditOutboxDispatcher(
            store: orders, desktop: FlowWiring.auditDesktop(store: pairingStore, desktop: desktop),
            acknowledge: { ids in await engineBox.engine?.acknowledgeAudit(ids) })
        let photoSource = PhotoMediaSource(selected: scope, since: since, inbox: inbox, log: { logger.log($0) })
        self.photoSource = photoSource
        let photoImporter = PhotoImporter(provider: provider, tempRoot: fm.temporaryDirectory.appendingPathComponent("ppass-originals"),
                                          pickedRoot: fm.temporaryDirectory.appendingPathComponent(OriginalCachePaths.pickedScratchDirName))
        let assembled = Self.assembleMedia(folderSources: folderRegistry.allRecords(), registry: folderRegistry, directory: dir,
                                           photoSource: photoSource, photoImporter: photoImporter, provider: provider, logger: logger,
                                           folderScope: Self.folderScopeProvider(media: media, logger: logger))
        folders = folderRegistry
        let local = LocalFirstOriginals(
            reader: IOSOriginalReader(folders: folderRegistry, logger: logger),
            loadIndex: { [orders] in LocalSourceIndex.read(from: orders) },
            orderStore: orders,
            savedStore: savedStore
        )
        localLibrary = local
        media.setLocalLibrary(local)
        compositeMedia = assembled.media
        compositeImporter = assembled.importer
        let continuedBackup = self.continuedBackup
        let idleTimer = self.idleTimerCoordinator
        let cycleTracker = self.continuedCycleTracker
        let viewBox = self.latestViewBox
        let pickedStore = self.picked
        let controlStore = self.control
        let ruleStore = self.autoRule
        let autoBackupPrefs = self.autoPrefs
        let settingsStore = self.settings
        let netState = self.network
        let pairingRef = self.pairingStore
        let companionUploader = FlowCompanionClipUploader(
            importer: FfiCompanionBlobImporter(provider: provider),
            retries: retryLeases,
            blobProvider: FfiBlobProvider(provider: provider),
            desktop: desktop,
            currentPairingId: pairingId,
            importOwnership: { [provider] pid in provider.ownershipToken(for: pid) },
            isEngineBusy: { window.isHeld() },
            leaseCoordinator: leaseCoordinator,
            pairingLoss: pairingLoss,
            logger: logger
        )
        let backfill = LivePhotoBackfillCoordinator(
            store: orders,
            fetcher: OriginalFetcher(tempRoot: fm.temporaryDirectory.appendingPathComponent("ppass-originals", isDirectory: true)),
            hasher: FfiHasher(),
            uploader: companionUploader,
            conditions: { isForeground in
                let level = PhotoKitAuthorization().currentLevel()
                return LivePhotoBackfillConditions(
                    paired: pairingRef.load().map { !$0.lost && !$0.pairingId.isEmpty } ?? false,
                    pausedByUser: controlStore.paused(),
                    autoRuleEnabled: (ruleStore.stored() ?? false) && entitlementBox.canWriteAndCleanup,
                    backgroundBackupEnabled: autoBackupPrefs.enabled() && entitlementBox.canWriteAndCleanup,
                    isForeground: isForeground,
                    wifiOnly: settingsStore.wifiOnly(),
                    onUnmetered: !netState.isExpensive,
                    batteryLow: BatteryState.isLow,
                    hasPhotoAccess: level == .full || level == .limited,
                    allowsVideo: !window.photosOnly
                )
            },
            isForegroundProvider: { window.isAppActive },
            currentPairingId: pairingId,
            livePhotoChecker: PhotoKitLivePhotoChecker(),
            sourceAlbumResolver: { order in
                sourceAlbumResolver.resolve(source: nil, bucketId: order.bucketId)
            },
            isEngineBusy: { leaseCoordinator.isPrimaryPreempting },
            onOrdersChanged: { await model.triggerEngineRefresh() },
            logger: logger
        )
        leaseCoordinator.setOnPrimaryPreempt {
            Task { await backfill.cancelForPrimaryPreempt() }
        }
        livePhotoBackfill = backfill
        engine = FlowEngine(
            store: orders, media: assembled.media,
            importer: assembled.importer,
            delivery: delivery,
            probe: PrewarmingProbe(provider: provider,
                                   inner: ControlPlaneProbe(currentPairingId: pairingId, desktop: desktop, logger: logger, pairingLoss: pairingLoss),
                                   logger: logger),
            presence: ControlPlanePresence(desktop: desktop), lease: window, scheduler: scheduler, control: control,
            conditions: {
                Conditions(paired: pairingId() != nil, autoBackupEnabled: autoPrefs.enabled(), wifiOnly: settings.wifiOnly(),
                           onUnmetered: !network.isExpensive, batteryLow: BatteryState.isLow)
            },
            inScope: { LiveBackend.engineInScope($0, selected: scope(), since: since()) },
            pairingId: pairingId,
            importOwnership: { [provider] pid in provider.ownershipToken(for: pid) },
            logger: logger,
            afterCycle: {
                photoSource.invalidateScopeCache()
                await FlowWiring.afterCycle(dispatcher: audit)()
            },
            afterRegularCycle: {
                // 主图轮结束后补传/跟进已确认 Live Photo 的配对 MOV（仍受停备与自动备份总开关硬门禁约束）。
                Task.detached(priority: .utility) {
                    _ = await backfill.runIfAllowed(isForeground: window.isAppActive)
                }
            },
            onOrderConfirmed: { [entitlementService = self.entitlementService] item in
                local.recordOrderConfirmed(
                    hash: item.primaryHash,
                    mediaId: item.mediaId,
                    sourceVersion: item.sourceVersion,
                    orderId: item.orderId,
                    archivedAtMs: item.confirmedAtMs
                )
                await entitlementService.recordConfirmedOrder(item)
                _ = await backfill.handlePrimaryConfirmed(item)
            },
            onPairingIdAdvertised: FlowWiring.pairingIdAdvertised(loss: pairingLoss, currentPairingId: pairingId),
            onView: { view in
                let seq = cycleTracker.nextViewSequence()
                let snap = engineBox.engine?.cycleSnapshot ?? FlowEngine.CycleSnapshot()
                let isExplicit = cycleTracker.isExplicit(for: snap)
                let hasOpenPicked = pickedStore.hasOpen()
                viewBox.set(view)
                continuedBackup.updateProgress(view: view, picked: pickedStore.summary())
                if view.state != .running {
                    cycleTracker.resetBannerState()
                }
                Task { @MainActor in
                    idleTimer.updateEngine(
                        view: view,
                        hasOpenPicked: hasOpenPicked,
                        initiatedByExplicitUserAction: isExplicit,
                        sequence: seq
                    )
                }
                Task { await model.engineChanged(view) }
            },
            picked: picked,
            isForeground: { [window = self.window] in window.isAppActive },
            autoRuleEnabled: { [rule = self.autoRule] in rule.stored() ?? false },
            writeAllowed: { entitlementBox.canWriteAndCleanup },
            onPickedConfirmed: { [entitlementService = self.entitlementService] newlyTransferred in
                await entitlementService.recordPickedConfirmed(newlyTransferred: newlyTransferred)
            },
            backgroundRemainingMs: { [window = self.window] in
                // BGTask 不提供可靠的剩余时长。只使用 UIKit 明确给出的有限窗口，未知时直接结轮。
                let remaining = await MainActor.run { UIApplication.shared.backgroundTimeRemaining }
                guard remaining.isFinite, remaining > 0, remaining < .greatestFiniteMagnitude else { return 0 }
                return min(Int64(min(remaining, 91) * 1000), window.shortRemainingMs)
            }
        )
        engineBox.engine = engine
        continuedBackup.setTarget(
            engine: engine,
            window: window,
            hasOpenPicked: { [pickedStore] in pickedStore.hasOpen() },
            pickedState: { [pickedStore] in pickedStore.currentState() },
            withLockedPickedState: { [pickedStore] body in pickedStore.withLockedState(body) },
            retainPickedBatch: { [pickedStore] in pickedStore.retainBatchResult($0) },
            releasePickedBatch: { [pickedStore] in pickedStore.releaseBatchResult($0) },
            canWrite: { entitlementBox.canWriteAndCleanup }
        )
        catchup = ForegroundCatchup(engine: engine)
        sentinel = SentinelStore(directory: dir, logger: logger)
        let loss = pairingLoss
        let liveFeed = LiveTimelineFeed(transport: CurrentPeerTransport(plane: plane, store: pairingStore),
                                        isPaired: { pairingStore.load() != nil }, logger: logger)
        timelineLive = liveFeed
        heartbeat = ForegroundHeartbeat(
            desktop: desktop, currentPairingId: pairingId, ledger: sentinel, now: { Int64(Date().timeIntervalSince1970 * 1000) },
            onReachable: { [engine = self.engine] in
                await engine.onDesktopReachable()
                liveFeed.session.onDesktopReachable()
                await model.triggerEngineRefresh()
            },
            onPairingLost: { pairingId, failure in
                loss.record(pairingId: pairingId, failure: failure)
                await model.triggerEngineRefresh()
            },
            logger: logger,
            isWaitingForDesktop: { [control = self.control] in control.waitReason() == .desktopUnreachable })
        let engine = self.engine
        let change = ForegroundMediaChange(isForeground: { window.isAppActive }, recount: { await model.triggerMediaRefresh() },
                                           trigger: { _ = await engine.trigger($0) }, logger: logger)
        mediaWatcher = MediaChangeWatcher(
            source: PhotoLibraryChangeSource(),
            unavailableReason: {
                guard pairingStore.load() != nil else { return "not paired" }
                return PhotoLibraryChangeSource.unavailableReason(level: PhotoKitAuthorization().currentLevel())
            },
            onChange: {
                media.invalidateCaches()
                local.notifyLibraryChanged()
                photoSource.invalidateScopeCache()
                sourceAlbumResolver.invalidateCache()
                Task { await change.handle() }
            },
            logger: logger)
        scheduler.ensureScheduled()
        scheduler.ensureShortScheduled()
        network.onUpdate = { [weak self] update in self?.networkPathChanged(update) }
        rejectedCleanup = RejectedPairingCleanup(
            localPairingId: { pairingStore.load()?.pairingId },
            announce: { [weak self] id in await self?.evaluateNotices(assumeLostPairingId: id) },
            clear: { [weak self] in
                await self?.disconnect()
                // 清理之后落标记，在断开清单中为 KEEP
                do { try self?.pairingRemovedNotice.record() } catch { self?.logger.log("pairing-removed-notice: record failed: \(error)") }
            },
            logger: logger)
        factsCoordinator = FactsCoordinator(
            startMediaWatcher: { [weak self] in self?.mediaWatcher.start() },
            readEngineView: { [engine] in (await engine.pendingKnown, await engine.view) },
            readOrderCounts: { [orders = self.orders, control = self.control, logger] nowMs, refresh in
                do {
                    let base = try OrderCounts.read(from: orders, missingSourceAckAt: control.missingSourceAckAt(), nowMs: nowMs)
                    return .success(try await engine.withSyncCounts(base, refreshMedia: refresh))
                } catch {
                    logger.log("home-facts: order counts unreadable: \(error)")
                    return .failure(error)
                }
            },
            readMergedDuplicates: { [orders = self.orders, media, folders = folderRegistry] in
                let savedScope = try? media.savedScope()
                let effectiveScope = savedScope.map {
                    Self.engineSelectedScope(saved: $0, known: media.knownAlbums(), records: folders.allRecords())
                }
                let savedSince = (try? media.savedSince()) ?? .all
                return AssetDetailProjection.readMergedDuplicateCount(from: orders, selectedScope: effectiveScope, since: savedSince)
            },
            readLastReachableAt: { [sentinel = self.sentinel] in sentinel.load().lastReachableAt },
            syncPairingLost: { [loss, pairingStore, logger] in
                if loss.changeCount > 0, let e = pairingStore.load()?.pairingId, loss.isLost(pairingId: e) {
                    do { try pairingStore.markLost() } catch { logger.log("pairing lost: cannot persist (\(error))") }
                }
            },
            fetchInScopeTotal: { [media, folders = folderRegistry, root = self.root, logger] in
                let folderCount: (Set<String>, BackupSince) async -> Int64? = { selected, since in
                    await Self.folderInScopeCount(selected: selected, since: since, known: media.knownAlbums(),
                                                  registry: folders, directory: root.url, logger: logger)
                }
                return await media.inScopeTotal(folderCount: folderCount)
            },
            readBackgroundRefresh: { await Self.currentBackgroundRefresh() },
            publishFacts: { [model] facts, refresh in await model.publish(facts, refresh) },
            evaluateNotices: { [weak self] useCachedOnly in
                await self?.evaluateNotices(useCachedAlbumsOnly: useCachedOnly)
            }
        )
        media.setOnScopeSaved { [weak self] in
            media.invalidateCaches()
            photoSource.invalidateScopeCache()
            sourceAlbumResolver.invalidateCache()
            Task { await self?.refreshMediaFacts() }
        }
        media.setOnAccessChanged { [weak self] in
            media.invalidateCaches()
            photoSource.invalidateScopeCache()
            sourceAlbumResolver.invalidateCache()
            Task { await self?.refreshMediaFacts() }
        }
        pairingLoss.setOnLost { [weak self] id in
            guard let self else { return }
            Task { await self.rejectedCleanup.handle(rejectedPairingId: id) }
        }
        continuedBackup.setOnStateChange { [weak self] in
            Task { [weak self] in await self?.refreshEngineState() }
        }
        picked.setOnBatchSettled { [weak self] generation, summary in
            guard let self else { return }
            Task {
                await self.notifyPickedIncompleteIfNeeded(generation: generation, summary: summary)
            }
        }
        entitlementStore.onStateEvaluated = { [weak self] newState, storeKitVerified in
            guard let self else { return }
            let previous = Self.applyEntitlementStateUpdate(
                entitlementAccess: self.entitlementAccess,
                window: self.window,
                newState: newState,
                storeKitVerified: storeKitVerified
            )
            self.handleEntitlementEvaluated(
                previousWritable: previous.state.canWriteAndCleanup,
                previousStoreKitVerified: previous.hasCompletedStoreKitCheck,
                newState: newState,
                storeKitVerified: storeKitVerified
            )
        }
    }

    private func clearThumbnailMemoryCache() {
        timelineLock.lock(); let timeline = liveTimeline; timelineLock.unlock()
        timeline?.clearMemoryCache()
        ThumbHashImageCache.shared.clear()
    }

    func networkPathChanged(_ update: NetworkPathTracker.Update) {
        let provider = self.provider, engine = self.engine
        if update.action == .changed {
            heartbeat.onNetworkChanged()
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .ppassNetworkPathChanged, object: nil)
            }
        }
        Task {
            await livePhotoBackfill.handleConditionsChanged()
            await dispatchNetworkPath(update, providerNetworkChange: { provider.ffi.networkChange() },
                                      engineLost: { await engine.onNetworkLost() },
                                      engineChanged: { await engine.onNetworkChanged() })
        }
    }

    func backgroundTarget() -> BackgroundTarget {
        BackgroundTarget(
            engine: engine,
            window: window,
            scheduler: scheduler,
            beforeRun: { [weak self] in
                guard let self else { return }
                await self.entitlementStore.refresh()
            },
            afterRun: { [weak self] in await self?.evaluateNotices() }
        )
    }

    // MARK: 素材文件夹

    /// 注册表仍在的 id 复用原实例（整体重建会放掉供数中大文件的 FolderScopeLease），消失的进 dropped 交调用方释放。
    static func mergedFolderParts(records: [FolderRecord], fresh: (sources: [FolderMediaSource], importers: [FolderImporter]),
                                  prior: [String: (source: FolderMediaSource, importer: FolderImporter)])
        -> (sources: [FolderMediaSource], importers: [FolderImporter], dropped: [FolderImporter]) {
        var sources = fresh.sources
        var importers = fresh.importers
        var kept: [String: (source: FolderMediaSource, importer: FolderImporter)] = [:]
        var dropped: [FolderImporter] = []
        for (index, record) in records.enumerated() {
            if let p = prior[record.id] {
                sources[index] = p.source
                importers[index] = p.importer
                kept[record.id] = p
            }
        }
        for (id, p) in prior where kept[id] == nil {
            dropped.append(p.importer)
        }
        return (sources, importers, dropped)
    }

    func refreshFolderSources() {
        let records = folders.allRecords()
        let parts = Self.folderParts(records: records, registry: folders, directory: root.url, provider: provider, logger: logger,
                                     folderScope: Self.folderScopeProvider(media: media, logger: logger))
        folderPartsLock.lock()
        let prior = folderPartsCache
        folderPartsLock.unlock()
        let merged = Self.mergedFolderParts(records: records, fresh: parts, prior: prior)
        var next: [String: (source: FolderMediaSource, importer: FolderImporter)] = [:]
        for (index, record) in records.enumerated() {
            next[record.id] = (merged.sources[index], merged.importers[index])
        }
        folderPartsLock.lock()
        folderPartsCache = next
        folderPartsLock.unlock()
        compositeMedia.replaceFolderSources(merged.sources)
        compositeImporter.replaceFolderSources(merged.importers)
        for importer in merged.dropped {
            importer.releaseHeld()
        }
    }

    func folderSourceInfos() async -> [FolderSourceInfo] {
        var out: [FolderSourceInfo] = []
        for record in folders.allRecords() {
            let available = await Self.folderSourceAvailable(record: record, registry: folders, logger: logger)
            let count = available ? await Self.folderMediaCount(record: record, registry: folders, logger: logger) : 0
            out.append(FolderSourceInfo(id: record.id, displayName: record.displayName, available: available, count: count))
        }
        return out
    }

    /// 统计可用目录内的图片/视频文件数（跳过 symlink）；不可达或枚举失败返回 0。
    static func folderMediaCount(record: FolderRecord, registry: FolderRegistry, logger: CoreLogger) async -> Int {
        let root: FolderRoot
        do {
            root = try FolderBookmarks.resolve(record, registry: registry, logger: logger)
        } catch {
            return 0
        }
        do {
            return try await FolderBookmarks.withScope(root.url) { url in
                var total = 0
                guard let enumerator = FileManager.default.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                    options: [],
                    errorHandler: { item, error in
                        logger.log("folder \(record.id): count enumeration failed at \(LogRedact.id(item.lastPathComponent)): \(error.localizedDescription)")
                        return false
                    })
                else { return 0 }
                for case let file as URL in enumerator {
                    let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    if values?.isSymbolicLink == true { continue }
                    guard values?.isRegularFile == true else { continue }
                    let uti = UTType(filenameExtension: file.pathExtension)
                    guard let uti, uti.conforms(to: .image) || uti.conforms(to: .movie) || uti.conforms(to: .video) else { continue }
                    total += 1
                }
                return total
            }
        } catch {
            logger.log("folder \(record.id): count failed: \(error.localizedDescription)")
            return 0
        }
    }

    static func folderSourceAvailable(record: FolderRecord, registry: FolderRegistry, logger: CoreLogger) async -> Bool {
        let root: FolderRoot
        do {
            root = try FolderBookmarks.resolve(record, registry: registry, logger: logger)
        } catch {
            return false
        }
        if record.status == FolderMediaSource.pendingScopeStatus, root.record.status != FolderMediaSource.pendingScopeStatus {
            // 书签 stale 重建只更新授权，不能把待保存目录顺带标成已选
            var pending = root.record
            pending.status = FolderMediaSource.pendingScopeStatus
            _ = registry.upsert(pending)
        }
        do {
            return try await FolderBookmarks.withScope(root.url) { url in
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
            }
        } catch {
            return false
        }
    }

    /// 添加目录并标为 pendingScope（显示名不进日志），保存范围时才激活并唤醒。
    func addFolderSource(at url: URL, displayName: String) throws {
        let opened = url.startAccessingSecurityScopedResource()
        defer { if opened { url.stopAccessingSecurityScopedResource() } }
        let resolvedName = FolderDisplayName.resolve(url: url, fallback: displayName)
        let id = try folders.addFolder(at: url, displayName: resolvedName)
        do {
            guard var record = folders.record(id: id) else { throw FolderSourceError(reason: "folder registration missing") }
            record.status = FolderMediaSource.pendingScopeStatus
            guard folders.upsert(record) else { throw FolderSourceError(reason: "pending scope save failed") }
        } catch {
            try? folders.removeFolder(id: id)
            throw error
        }
        logger.log("folder \(id): added via settings")
        refreshFolderSources()
    }

    /// 重新授权后由显式用户动作入口唤醒引擎并顺手挂持续后台任务（SourceUnavailable 等待中桌面心跳不会自醒）。
    func reauthorizeFolderSource(id: String, at url: URL) throws {
        let opened = url.startAccessingSecurityScopedResource()
        defer { if opened { url.stopAccessingSecurityScopedResource() } }
        let resolvedName = FolderDisplayName.resolve(url: url, fallback: url.lastPathComponent)
        try folders.reauthorize(id: id, at: url, displayName: resolvedName)
        logger.log("folder \(id): reauthorized via settings")
        refreshFolderSources()
    }

    /// 移除注册表记录并唤醒一轮以结案（SourceUnavailable 等待不自醒，必须触发一次对账）。
    func removeFolderSource(id: String) throws {
        let store = BackupScopeStore(directory: root.url, daemonNodeId: pairingStore.load()?.daemonNodeId, logger: logger)
        if var selected = try store.selectedBucketIds() {
            let removed = selected.remove(FolderMediaSource.bucketId(sourceId: id)) != nil
            if removed {
                try store.saveScope(selected: selected, allCurrent: store.knownBucketIds() ?? [], since: store.since() ?? .all)
            }
        }
        try folders.removeFolder(id: id)
        logger.log("folder \(id): removed via settings")
        refreshFolderSources()
        Task { _ = await engine.trigger(.manual) }
    }

    /// 按 nodeId 显式读取这台电脑的范围是否非空；读不出来按空处理（宁可多问一次）。
    static func scopeNonEmpty(directory: URL, daemonNodeId: String, logger: CoreLogger) -> Bool {
        do { return try BackupScopeStore(directory: directory, daemonNodeId: daemonNodeId, logger: logger).selectedBucketIds()?.isEmpty == false } catch {
            logger.log("onboarding: scope unreadable for desktop=\(LogRedact.id(daemonNodeId)), treating as new: \(error)")
            return false
        }
    }

    /// 惰性读范围判据：仅在有引导记录时才读范围，避免未记录设备提前触发全局范围认领。
    static func knownDesktopCheck(onboarded: OnboardedDesktopsStore, directory: URL, logger: CoreLogger) -> (String) -> Bool {
        { nodeId in isKnownDesktop(onboarded, daemonNodeId: nodeId) { scopeNonEmpty(directory: directory, daemonNodeId: nodeId, logger: logger) } }
    }

    /// 冷启动首屏只看引导记录，避免单张备份用户（范围为空）每次打开都被拦进决定页。
    static func onboardedForLaunch(_ onboarded: OnboardedDesktopsStore, daemonNodeId: String?) -> Bool {
        guard let id = daemonNodeId else { return false }
        return onboarded.wasOnboarded(id)
    }

    func ports() -> Backend {
        let pairing = LivePairing(transportFor: { [plane] in PeerCtrlTransport(plane: plane, peerToken: $0) }, store: pairingStore,
                                  onboarded: { [onboarded] in onboarded.wasOnboarded($0) },
                                  knownDesktop: Self.knownDesktopCheck(onboarded: onboarded, directory: root.url, logger: logger),
                                  onPaired: { [weak self] record, known in self?.paired(record, knownDesktop: known) ?? false },
                                  onDisconnect: { [weak self] in await self?.disconnect() }, logger: logger,
                                  localNodeId: { [plane] in try plane.nodeId() })
        let localOriginals = self.localLibrary
        let clientProvider: @Sendable () -> ProtoClient? = { [pairingStore, plane] in
            guard let r = pairingStore.load() else { return nil }
            return ProtoClient(transport: PeerCtrlTransport(plane: plane, peerToken: r.peerToken))
        }
        let rangeLoopback = LiveVideoRangeLoopbackProvider(
            opener: FfiVideoRangeStreamOpener(clientProvider: clientProvider, plane: plane),
            cache: threeBucketCache,
            logger: logger
        )
        let fetchBlob: @Sendable (String, URL, @escaping @Sendable (UInt64) -> Void) async throws -> String = { [plane] ticket, dest, progress in
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(OriginalCachePaths.fetchScratchDirName)
            return try await plane.fetchBlob(ticket: ticket, scratch: scratch, dest: dest, progress: progress)
        }
        let timeline = LiveTimeline(client: clientProvider, myNodeId: { [plane] in try? plane.nodeId() },
        fetchBlob: fetchBlob, logger: logger, localOriginals: localOriginals, diskCache: threeBucketCache, offlineIndex: offlineIndex,
        fetchRange: { hash, declaredSize, offset, length in
            try await rangeLoopback.fetchRangeBytes(hash: hash, declaredSize: declaredSize, offset: offset, length: length)
        })
        let remotePort = LiveRemoteBlobPort(client: clientProvider, fetchBlob: fetchBlob)
        let coordinator = OriginalAssetCoordinator(
            localLibrary: localOriginals,
            cache: threeBucketCache,
            remote: remotePort,
            media: media,
            fetchMotionClip: { item in try await timeline.motionClipFile(item) },
            fetchVideoOriginal: { item, progress in try await timeline.originalVideo(item, progress: progress) },
            logger: logger
        )
        timelineLock.lock()
        liveTimeline = timeline
        originalsCoordinator = coordinator
        timelineLock.unlock()
        let cacheStorage = LiveCacheStorage(cache: threeBucketCache, clearMemory: { [weak self] in
            self?.clearThumbnailMemoryCache()
        })
        let albums = LiveAlbumService(
            client: clientProvider,
            timeline: timeline,
            offlineIndex: offlineIndex,
            orders: orders,
            media: media,
            folders: folders,
            logger: logger
        )
        let safeCleanup = LiveSafeCleanupService(
            clientProvider: clientProvider,
            pairingStore: pairingStore,
            pairingLoss: pairingLoss,
            orders: orders,
            savedToGalleryStore: savedToGalleryStore,
            offlineIndex: offlineIndex,
            localLibrary: localOriginals,
            media: media,
            folders: folders,
            logger: logger,
            canWriteAndCleanup: { [entitlementAccess] in entitlementAccess.canWriteAndCleanup },
            onBatchFreedBytes: { [entitlementService] freed in entitlementService.recordFreedBytesAsync(freed) }
        )
        timelineLock.lock()
        safeCleanupService = safeCleanup
        timelineLock.unlock()
        return Backend(isDemo: false, timeline: timeline, live: timelineLive, media: media, pairing: pairing,
                       engine: LiveEngineAdapter(backend: self),
                       pairingRemovedNotice: LivePairingRemovedNotice(store: pairingRemovedNotice),
                       cacheStorage: cacheStorage,
                       albums: albums,
                       reviewPrompt: LiveReviewPromptService(prefs: reviewPromptPrefs, logger: logger),
                       safeCleanup: safeCleanup,
                       rangeLoopback: rangeLoopback,
                       livePhotoViewing: LivePhotoViewBridge(),
                       originals: coordinator,
                       entitlement: entitlementService)
    }

    private func paired(_ record: PairingRecord, knownDesktop: Bool) -> Bool {
        provider.activatePairing(
            pairingId: record.pairingId,
            daemonNodeId: record.daemonNodeId,
            context: "paired",
            logger: logger
        )
        let settingSaveFailed = applyAutoBackupOnPairing(autoPrefs, knownDesktop: knownDesktop, logger: logger)
        let startWatchersAndEngine: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.mediaWatcher.start()
            self.timelineLive.session.pairingChanged()
            Task { _ = await self.engine.trigger(.pairingRepaired) }
        }
        let existingCleanup: LiveSafeCleanupService? = timelineLock.withLock { safeCleanupService }
        existingCleanup?.resetSessionState()
        // 换电脑清旧账；同一台重配不动
        do {
            let switched = try adoptDesktop(orders, daemonNodeId: record.daemonNodeId, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
            if switched {
                let existingCoord: OriginalAssetCoordinator? = timelineLock.withLock { originalsCoordinator }
                let offlineIdx = self.offlineIndex
                let bucketCache = self.threeBucketCache
                let localLib = self.localLibrary
                let clearThumbs: @Sendable () -> Void = { [weak self] in self?.clearThumbnailMemoryCache() }
                let mediaLib = self.media
                if let existingCoord {
                    existingCoord.resetForDesktopSwitch(
                        cleanup: {
                            try? offlineIdx.clearAll()
                            bucketCache.clearAll()
                            LiveTimeline.clearShareDir()
                            localLib.invalidateAll()
                            mediaLib.clearPendingSavedIndices()
                            clearThumbs()
                        },
                        afterReset: startWatchersAndEngine
                    )
                    return settingSaveFailed
                } else {
                    try? offlineIdx.clearAll()
                    bucketCache.clearAll()
                    LiveTimeline.clearShareDir()
                    localLib.invalidateAll()
                    mediaLib.clearPendingSavedIndices()
                }
            }
        }
        catch { logger.log("adoptDesktop failed: \(error)") }
        clearThumbnailMemoryCache()
        startWatchersAndEngine()
        return settingSaveFailed
    }

    /// 本地断开：先互斥封口与排空全部原图在途单图/批量任务，再按断开清单清理（独立兜底清缓存/tmp/内存账本）。
    func disconnect() async {
        await livePhotoBackfill.cancelForUserStop()
        continuedBackup.cancelAll()
        continuedCycleTracker.resetForDisconnect()
        await engine.stopForDisconnect()
        retryLeases.clearAll()
        picked.clearAll()
        clearDeliveredPickedIncompleteNotification()

        let existingCoord: OriginalAssetCoordinator? = timelineLock.withLock { originalsCoordinator }
        let rootURL = root.url
        let provider = self.provider, scheduler = self.scheduler, watcher = mediaWatcher, logger = self.logger
        let clearThumbs: @Sendable () -> Void = { [weak self] in self?.clearThumbnailMemoryCache() }
        let bucketCache = self.threeBucketCache
        let localLib = self.localLibrary
        let mediaLib = self.media

        let isolatedCleanup: @Sendable () async -> Void = {
            let actions = DisconnectActions(
                stopFlow: { provider.teardownForDisconnect(logger: logger) },
                cancelWakes: { scheduler.stop() },
                stopMedia: { watcher.stop() },
                clearThumbs: clearThumbs
            )
            do {
                try applyDisconnectManifest(root: rootURL, runtime: actions, logger: logger, external: .system)
            } catch {
                logger.log("disconnect manifest failed: \(error)")
            }
            // 独立清理四桶缓存、saved_to_gallery.json、临时目录与内存本机索引，绝不因清单某步骤抛错而漏清
            try? FileManager.default.removeItem(at: rootURL.appendingPathComponent(SavedToGalleryStore.fileName))
            bucketCache.clearAll()
            LiveTimeline.clearShareDir()
            localLib.invalidateAll()
            mediaLib.clearPendingSavedIndices()
        }

        if let existingCoord {
            await existingCoord.shutdownAndDrainForDisconnect(cleanup: isolatedCleanup)
        } else {
            await isolatedCleanup()
        }
        let existingCleanup: LiveSafeCleanupService? = timelineLock.withLock { safeCleanupService }
        existingCleanup?.resetSessionState()
        timelineLive.session.pairingChanged()
        invalidateMediaCaches()
        factsCoordinator.clearCachedMedia()
        await refreshEngineState()
        await evaluateNotices(useCachedAlbumsOnly: true)
    }

    static func formatContinuedBackupCopy(_ display: ContinuedBackupDisplay) -> (title: String, subtitle: String) {
        switch display.phase {
        case .inProgress:
            let subtitleKey: String
            switch display.substage {
            case .preparing:
                subtitleKey = "continued_backup_preparing_subtitle"
            case .sending:
                subtitleKey = "continued_backup_subtitle"
            case .verifyingOnDesktop:
                subtitleKey = "continued_backup_verifying_subtitle"
            }
            return (
                title: L.s("continued_backup_title"),
                subtitle: L.f(subtitleKey, display.currentItemIndex, display.totalItems, display.percent)
            )
        case .completed:
            return (
                title: L.s("continued_backup_completed_title"),
                subtitle: L.f("continued_backup_completed_subtitle", display.totalItems, display.totalItems)
            )
        case .paused:
            return (
                title: L.s("continued_backup_paused_title"),
                subtitle: L.s("continued_backup_paused_subtitle")
            )
        case .waiting:
            return (
                title: L.s("continued_backup_paused_title"),
                subtitle: L.s("continued_backup_waiting_subtitle")
            )
        case .waitingRequiresForeground:
            return (
                title: L.s("continued_backup_paused_title"),
                subtitle: L.s("continued_backup_waiting_foreground_subtitle")
            )
        }
    }

    /// 在主线程实时读取系统当前前台激活状态：`.active` 且 `connectedScenes` 含 `.foregroundActive` 才视为真正处于活跃前台；
    /// 空场景集合、`.inactive` 与 `.background` 一律拒绝（不依赖忽略 `.inactive` 的缓存标志位 `window.isAppActive`）。
    @MainActor
    static func isSystemForegroundActive(
        applicationState: UIApplication.State = UIApplication.shared.applicationState,
        sceneStates: [UIScene.ActivationState] = UIApplication.shared.connectedScenes.map(\.activationState)
    ) -> Bool {
        guard applicationState == .active else { return false }
        return sceneStates.contains(.foregroundActive)
    }

    /// 在主线程实际提交边界同步核验真实前台 `.active` 状态后原子提交持续后台任务，消除异步恢复回到非活跃态后的越界提交。
    @discardableResult
    static func requestContinuedBackupAtMainBoundary(
        origin: ContinuedBackupOrigin,
        canWrite: @escaping @Sendable () -> Bool,
        isLiveForegroundActive: @escaping @MainActor @Sendable () -> Bool = { isSystemForegroundActive() },
        isPaired: Bool,
        readWindowPhase: @escaping @MainActor @Sendable () -> LoopPhase,
        readProcessingPicked: @escaping @MainActor @Sendable () -> Bool,
        readLatestView: @escaping @MainActor @Sendable () -> EngineView,
        readPickedSummary: @escaping @MainActor @Sendable () -> PickedBatchSummary?,
        readHasOpenPicked: @escaping @MainActor @Sendable () -> Bool,
        readAutoRuleEnabled: @escaping @MainActor @Sendable () -> Bool = { true },
        pickedBatchReceipt: PickedBatchReceipt? = nil,
        submit: @escaping @MainActor @Sendable (ContinuedBackupOrigin, ContinuedBackupContext, ContinuedBackupDisplay, ContinuedBackupWorkScope) -> Bool
    ) async -> Bool {
        await MainActor.run {
            guard canWrite() else { return false }
            let liveForeground = isLiveForegroundActive()
            guard liveForeground else { return false }
            let view = readLatestView()
            let summary = readPickedSummary()
            let hasOpenPicked = readHasOpenPicked()
            let processingPicked = readProcessingPicked() || view.processingPicked
            let autoRuleEnabled = readAutoRuleEnabled()
            let context = ContinuedBackupContext(
                isForeground: liveForeground,
                isPaired: isPaired,
                phase: readWindowPhase(),
                pending: view.pending,
                processingPicked: processingPicked,
                hasOpenPicked: hasOpenPicked
            )
            let workScope: ContinuedBackupWorkScope
            switch origin {
            case .foregroundPicked:
                workScope = .pickedOnly
            case .foregroundUserAction:
                let pickedFocused = pickedBatchReceipt != nil || hasOpenPicked || processingPicked
                workScope = (!autoRuleEnabled && pickedFocused) ? .pickedOnly : .includesAuto
            case .backgroundSilentWake, .foregroundEnteringBackground:
                workScope = .includesAuto
            }
            let totalItems: Int
            switch origin {
            case .foregroundPicked:
                if let receipt = pickedBatchReceipt {
                    totalItems = max(receipt.total, summary?.total ?? 0, 1)
                } else {
                    totalItems = ContinuedBackupSnapshot.from(
                        view: view,
                        picked: summary,
                        includeSettledPicked: hasOpenPicked || processingPicked,
                        scope: .pickedOnly
                    ).totalItems
                }
            case .foregroundUserAction:
                let hasPicked = pickedBatchReceipt != nil || hasOpenPicked || processingPicked
                let snapTotal = ContinuedBackupSnapshot.from(
                    view: view,
                    picked: summary,
                    includeSettledPicked: hasPicked,
                    scope: workScope
                ).totalItems
                totalItems = max(pickedBatchReceipt?.total ?? 0, snapTotal, 1)
            case .backgroundSilentWake, .foregroundEnteringBackground:
                totalItems = 1
            }
            let initial = ContinuedBackupDisplay(currentItemIndex: 1, totalItems: totalItems, percent: 0)
            return submit(origin, context, initial, workScope)
        }
    }

    /// 严格前台用户显式动作入口申请 iOS 26+ 持续后台任务（自动轮次、`.background` 切后台及纯后台静默唤醒恒被策略拒绝；iOS 16–25 不建请求并沿用 beginBackgroundTask）。
    @discardableResult
    func requestContinuedBackup(
        origin: ContinuedBackupOrigin,
        cycleGeneration: UInt64? = nil,
        pickedBatchGeneration: UInt64? = nil,
        pickedBatchReceipt: PickedBatchReceipt? = nil
    ) async -> Bool {
        guard entitlementAccess.canWriteAndCleanup else { return false }
        let paired = pairingStore.load().map { !$0.lost && !$0.pairingId.isEmpty } ?? false
        let entitlementBox = entitlementAccess
        let viewBox = latestViewBox
        let window = window
        let picked = picked
        let autoRule = autoRule
        let continuedBackup = continuedBackup
        let accepted = await Self.requestContinuedBackupAtMainBoundary(
            origin: origin,
            canWrite: { entitlementBox.canWriteAndCleanup },
            isPaired: paired,
            readWindowPhase: { window.status.phase },
            readProcessingPicked: { window.status.processingPicked },
            readLatestView: { viewBox.get() },
            readPickedSummary: { pickedBatchReceipt.flatMap { picked.summary(forBatchGeneration: $0.batchGeneration) } ?? picked.summary() },
            readHasOpenPicked: { picked.hasOpen() },
            readAutoRuleEnabled: { autoRule.stored() ?? false },
            pickedBatchReceipt: pickedBatchReceipt,
            submit: { origin, context, initial, workScope in
                continuedBackup.request(
                    origin: origin,
                    context: context,
                    initialDisplay: initial,
                    cycleGeneration: cycleGeneration,
                    pickedBatchGeneration: pickedBatchReceipt?.batchGeneration ?? pickedBatchGeneration,
                    pickedBatchReceipt: pickedBatchReceipt,
                    workScope: workScope
                )
            }
        )
        let snap = engine.cycleSnapshot
        let targetCycleGen = cycleGeneration ?? snap.generation
        if targetCycleGen > 0 {
            if accepted {
                continuedCycleTracker.clearRefused(for: snap, fallbackGeneration: targetCycleGen)
            } else if continuedBackup.supportsContinuedProcessing,
                      paired,
                      entitlementAccess.canWriteAndCleanup,
                      snap.isActive,
                      await MainActor.run(body: { Self.isSystemForegroundActive() }) {
                continuedCycleTracker.markRefused(cycleGeneration: targetCycleGen)
            }
        }
        return accepted
    }

    /// 显式用户动作触发传输并顺手提交 `BGContinuedProcessingTask`（纯策略静态接缝，供生产与单测共用）。
    @discardableResult
    static func triggerExplicitUserBackupFlow(
        canWrite: Bool,
        hasRunnableWorkPath: Bool,
        triggerFallbackWithoutSubmit: () async -> Void,
        triggerCapturingCycle: () async -> UInt64?,
        markExplicitCycle: (UInt64) -> Void,
        requestContinued: (UInt64) async -> Bool
    ) async -> Bool {
        guard canWrite else { return false }
        guard hasRunnableWorkPath else {
            await triggerFallbackWithoutSubmit()
            return false
        }
        guard let cycleGeneration = await triggerCapturingCycle() else {
            return false
        }
        markExplicitCycle(cycleGeneration)
        return await requestContinued(cycleGeneration)
    }

    /// 显式前台用户动作统一开传入口：仅在确实具备可运行传输路径且引擎成功捕获轮次时顺手提交 `BGContinuedProcessingTask`（0 待传由引擎退 `.idle` 自动静默撤单）。
    @discardableResult
    func triggerExplicitUserBackup(reason: TriggerReason) async -> Bool {
        let pickedReceipt = LiveEngineAdapter.openPickedReceipt(from: picked.currentState())
        let hasWorkPath = (autoRule.stored() ?? false) || picked.hasOpen()
        let accepted = await Self.triggerExplicitUserBackupFlow(
            canWrite: entitlementAccess.canWriteAndCleanup,
            hasRunnableWorkPath: hasWorkPath,
            triggerFallbackWithoutSubmit: { [engine] in _ = await engine.trigger(reason) },
            triggerCapturingCycle: { [engine] in await engine.triggerCapturingCycle(reason) },
            markExplicitCycle: { [continuedCycleTracker] gen in continuedCycleTracker.markExplicit(cycleGeneration: gen) },
            requestContinued: { [self] cycleGeneration in
                await self.requestContinuedBackup(
                    origin: .foregroundUserAction,
                    cycleGeneration: cycleGeneration,
                    pickedBatchGeneration: pickedReceipt?.batchGeneration,
                    pickedBatchReceipt: pickedReceipt
                )
            }
        )
        let seq = continuedCycleTracker.nextViewSequence()
        let view = latestViewBox.get()
        let hasOpenPicked = picked.hasOpen()
        let isExplicit = continuedCycleTracker.isExplicit(for: engine.cycleSnapshot)
        await MainActor.run {
            self.idleTimerCoordinator.updateEngine(
                view: view,
                hasOpenPicked: hasOpenPicked,
                initiatedByExplicitUserAction: isExplicit,
                sequence: seq
            )
        }
        return accepted
    }

    /// 回前台自动续领 `BGContinuedProcessingTask` 的纯策略接缝：
    /// 仅在上一轮已授权后台任务因系统到期或瞬时断网中断（`needsReacquire == true`）、
    /// 当前确实位于活跃前台且引擎恢复/处于活跃轮次（未暂停、无既有配额）时消费标记并续领一次。
    @discardableResult
    static func reacquireContinuedBackupOnForegroundFlow(
        needsReacquire: Bool,
        canWrite: Bool,
        isPaired: Bool,
        isLiveForegroundActive: () async -> Bool,
        hasRunnableWorkPath: Bool,
        readView: () async -> EngineView,
        hasOpenPicked: Bool,
        cycleSnapshot: FlowEngine.CycleSnapshot,
        hasAcceptedQuota: (UInt64) -> Bool,
        clearReacquire: () -> Void,
        consumeReacquire: () -> Bool,
        markExplicitCycle: (UInt64) -> Void,
        requestContinued: (UInt64) async -> Bool
    ) async -> Bool {
        guard needsReacquire else { return false }
        guard canWrite, isPaired else {
            clearReacquire()
            return false
        }
        guard await isLiveForegroundActive() else {
            return false
        }
        let view = await readView()
        if view.state == .paused {
            clearReacquire()
            return false
        }
        if !hasRunnableWorkPath || (view.state == .idle && view.pending <= 0 && !hasOpenPicked) {
            clearReacquire()
            return false
        }
        guard cycleSnapshot.isActive, cycleSnapshot.generation > 0 else {
            return false
        }
        let cycleGeneration = cycleSnapshot.generation
        if hasAcceptedQuota(cycleGeneration) {
            clearReacquire()
            return false
        }
        guard consumeReacquire() else { return false }
        markExplicitCycle(cycleGeneration)
        return await requestContinued(cycleGeneration)
    }

    /// 当上一轮已授权的持续后台任务因系统配额到期或瞬时断网中断，回到前台活跃态恢复传输时自动续领一条新配额。
    @discardableResult
    func reacquireContinuedBackupOnForegroundIfNeeded() async -> Bool {
        guard continuedBackup.needsAutoReacquireOnForeground else { return false }
        let paired = pairingStore.load().map { !$0.lost && !$0.pairingId.isEmpty } ?? false
        let hasOpenPicked = picked.hasOpen()
        let hasWorkPath = (autoRule.stored() ?? false) || hasOpenPicked
        let pickedReceipt = LiveEngineAdapter.openPickedReceipt(from: picked.currentState())
        let snap = engine.cycleSnapshot
        let accepted = await Self.reacquireContinuedBackupOnForegroundFlow(
            needsReacquire: continuedBackup.needsAutoReacquireOnForeground,
            canWrite: entitlementAccess.canWriteAndCleanup,
            isPaired: paired,
            isLiveForegroundActive: { await MainActor.run { Self.isSystemForegroundActive() } },
            hasRunnableWorkPath: hasWorkPath,
            readView: { [engine] in await engine.view },
            hasOpenPicked: hasOpenPicked,
            cycleSnapshot: snap,
            hasAcceptedQuota: { [continuedBackup] gen in continuedBackup.hasAcceptedQuota(forCycleGeneration: gen) },
            clearReacquire: { [continuedBackup] in continuedBackup.clearAutoReacquireOnForeground() },
            consumeReacquire: { [continuedBackup] in continuedBackup.consumeAutoReacquireOnForeground() },
            markExplicitCycle: { [continuedCycleTracker] gen in continuedCycleTracker.markExplicit(cycleGeneration: gen) },
            requestContinued: { [self] cycleGeneration in
                await self.requestContinuedBackup(
                    origin: .foregroundUserAction,
                    cycleGeneration: cycleGeneration,
                    pickedBatchGeneration: pickedReceipt?.batchGeneration,
                    pickedBatchReceipt: pickedReceipt
                )
            }
        )
        if accepted {
            logger.log("continued task: auto-reacquired on foreground (cycleGen=\(snap.generation))")
        }
        await refreshEngineState()
        return accepted
    }

    /// 首页「后台继续」轻条点击入口：复用同一 `requestContinuedBackup(origin: .foregroundUserAction, ...)` 为当前活跃轮次申请持续后台任务。
    @discardableResult
    func requestContinuedBackupForCurrentRound() async -> Bool {
        guard entitlementAccess.canWriteAndCleanup else { return false }
        let snap = engine.cycleSnapshot
        guard snap.isActive, snap.generation > 0 else { return false }
        let cycleGeneration = snap.generation
        let pickedReceipt = LiveEngineAdapter.openPickedReceipt(from: picked.currentState())
        continuedCycleTracker.markExplicit(cycleGeneration: cycleGeneration)
        let accepted = await requestContinuedBackup(
            origin: .foregroundUserAction,
            cycleGeneration: cycleGeneration,
            pickedBatchGeneration: pickedReceipt?.batchGeneration,
            pickedBatchReceipt: pickedReceipt
        )
        await refreshEngineState()
        return accepted
    }

    /// 计算首页主卡片 `HeroCard` 进度行下方的非阻断持续后台轻条态。
    func currentContinuedBackupBanner(now: Date = Date()) -> ContinuedBackupBannerState {
        let view = latestViewBox.get()
        let snap = engine.cycleSnapshot
        let cycleGen = snap.generation
        let cycleKey = snap.activeCycleKey
        let pickedSummary = picked.summary()
        let hasOpenPicked = picked.hasOpen()
        let paired = pairingStore.load().map { !$0.lost && !$0.pairingId.isEmpty } ?? false
        let hasWork = IdleTimerInput.hasActiveTransferWork(view: view, hasOpenPicked: hasOpenPicked)
        let eta = continuedCycleTracker.updateRate(
            cycleGeneration: cycleKey,
            view: view,
            pickedOpen: pickedSummary?.open ?? 0,
            now: now
        )
        let isExplicit = continuedCycleTracker.isExplicit(for: snap)
        let hasQuota = continuedBackup.hasAcceptedQuota(forCycleGeneration: cycleGen > 0 ? cycleGen : nil)
        let refused = continuedCycleTracker.isRefused(for: snap)
        let remaining = max(0, view.pending) + max(0, pickedSummary?.open ?? 0)
        let currentFileBytes = max(0, view.current?.totalBytes ?? 0)
        let input = ContinuedBackupBannerInput(
            isSupportedOS: continuedBackup.supportsContinuedProcessing,
            isPaired: paired,
            canWrite: entitlementAccess.canWriteAndCleanup,
            engineState: view.state,
            hasActiveTransferWork: hasWork,
            initiatedByExplicitUserAction: isExplicit,
            hasContinuedTaskQuota: hasQuota,
            systemRefusedThisRound: refused,
            remainingItems: remaining,
            currentFileBytes: currentFileBytes,
            estimatedRemainingSeconds: eta
        )
        let state = continuedCycleTracker.evaluateBanner(input, cycleKey: cycleKey, now: now)
        if state == .hidden,
           view.state == .running,
           hasWork,
           !isExplicit,
           let delay = continuedCycleTracker.remainingPromptDebounceSeconds(now: now) {
            continuedCycleTracker.scheduleDebounceRefreshIfNeeded(cycleKey: cycleKey, delay: delay) { [weak self] in
                await self?.refreshEngineState()
            }
        } else if state != .hidden || view.state != .running {
            continuedCycleTracker.cancelDebounceRefresh()
        }
        return state
    }

    /// 仅当引擎本次实际接受并写入暂停态后才按用户主动暂停收口持续任务，防止引擎已先于命令切入 `.waiting(.executionBlocked)` 时误撤接力请求。
    @discardableResult
    static func pauseForUserAction(
        cancelBackfill: () async -> Void,
        pauseEngine: () async -> Bool,
        finishContinuedForUserPause: () -> Void
    ) async -> Bool {
        await cancelBackfill()
        guard await pauseEngine() else { return false }
        finishContinuedForUserPause()
        return true
    }

    func start() {
        let parker = providerParker
        let backfill = livePhotoBackfill
        let leaseCoordinator = providerLeaseCoordinator
        window.observeLease { held in
            parker.setEngineBusy(held)
            if held {
                // 主图 FlowEngine 获取执行租约时立即中止空闲伴随 MOV 回填，避免抢占单租约 NativeProvider。
                Task { await backfill.cancelForPrimaryPreempt() }
            } else {
                leaseCoordinator.releasePrimary()
            }
        }
        Task {
            await engineModel.setRefresh { [weak self] in await self?.refreshEngineState() }
            await engineModel.setRefreshMedia { [weak self] in await self?.handleMediaLibraryChanged() }
            await engine.start()
            photoSource.invalidateScopeCache()
            await refreshMediaFacts()
        }
        Task { @MainActor [entitlementStore] in
            await entitlementStore.start()
        }
    }

    func setActive(_ active: Bool) {
        window.setAppActive(active)
        if !active {
            Task { [engine] in await engine.onAppBackground() }
            Task { [livePhotoBackfill] in await livePhotoBackfill.handleAppDidEnterBackground() }
        }
        providerParker.setForeground(active)
        // 心跳与实时订阅只在前台跑
        if active { heartbeat.start(); timelineLive.session.start() } else { heartbeat.stop(); timelineLive.session.stop() }
        if active {
            invalidateMediaCaches()
            Task {
                await entitlementStore.refresh()
                if self.entitlementAccess.canWriteAndCleanup {
                    self.scheduler.ensureScheduled()
                    self.scheduler.ensureShortScheduled()
                }
                _ = await catchup.appDidBecomeActive()
                _ = await self.reacquireContinuedBackupOnForegroundIfNeeded()
                await refreshMediaFacts()
                if self.entitlementAccess.canWriteAndCleanup {
                    _ = await livePhotoBackfill.runIfAllowed(isForeground: true)
                }
            }
        }
    }

    /// 统计已选目录在当前时间档内的条目数；任一目录不可读返回 nil（宁可未知，不给假数字）。
    static func folderInScopeCount(selected: Set<String>, since: BackupSince, known: Set<String>,
                                   registry: FolderRegistry, directory: URL, logger: CoreLogger) async -> Int64? {
        let records = registry.allRecords()
        let effective = engineSelectedScope(saved: selected, known: known, records: records)
        var total: Int64 = 0
        for record in records where record.status != FolderMediaSource.pendingScopeStatus {
            let bucket = FolderMediaSource.bucketId(sourceId: record.id)
            guard effective.contains(bucket) else { continue }
            let source = FolderMediaSource(registry: registry, sourceId: record.id, directory: directory, logger: logger,
                                           scope: { (effective, known, since) })
            do {
                total += Int64(try await source.inScopeCount())
            } catch {
                logger.log("folder \(record.id): in-scope count unreadable: \(error)")
                return nil
            }
        }
        return total
    }

    func invalidateMediaCaches() {
        media.invalidateCaches()
        photoSource.invalidateScopeCache()
        sourceAlbumResolver.invalidateCache()
    }

    func refreshEngineState() async {
        await factsCoordinator.refreshEngineState()
        let seq = continuedCycleTracker.nextViewSequence()
        let view = latestViewBox.get()
        let hasOpenPicked = picked.hasOpen()
        let isExplicit = continuedCycleTracker.isExplicit(for: engine.cycleSnapshot)
        await MainActor.run {
            self.idleTimerCoordinator.updateEngine(
                view: view,
                hasOpenPicked: hasOpenPicked,
                initiatedByExplicitUserAction: isExplicit,
                sequence: seq
            )
        }
    }

    func refreshMediaFacts() async {
        await factsCoordinator.refreshMediaFacts()
    }

    func handleMediaLibraryChanged() async {
        invalidateMediaCaches()
        await factsCoordinator.refreshMediaFacts()
    }

    @MainActor private static func backgroundRefreshOnMain() -> BackgroundRefreshAvailability {
        switch UIApplication.shared.backgroundRefreshStatus {
        case .available: return .available
        case .denied: return .denied
        default: return .restricted
        }
    }

    static func currentBackgroundRefresh() async -> BackgroundRefreshAvailability {
        await MainActor.run { backgroundRefreshOnMain() }
    }

    /// 评估四类确定性本地通知；`assumeLostPairingId` 供被拒清理在删记录前发提示。
    func evaluateNotices(assumeLostPairingId: String? = nil, useCachedAlbumsOnly: Bool = false) async {
        let record = pairingStore.load()
        let pairingId = record.map(\.pairingId).flatMap { $0.isEmpty ? nil : $0 }
        let level = PhotoKitAuthorization().currentLevel()
        let hasUsableSource = await Self.noticeUsableSource(
            readScope: { try media.savedScope() }, knownAlbums: media.knownAlbums(), folderRecords: folders.allRecords(),
            photoAccess: LiveMediaLibrary.map(level),
            existingAlbumIds: { _ in useCachedAlbumsOnly ? media.cachedExistingAlbumIds() : await media.existingAlbumIds() },
            logger: logger)
        let backgroundRefresh = await Self.currentBackgroundRefresh()
        let (entitlementState, storeKitVerified, noticeVersion) = entitlementAccess.snapshot()
        let facts = DefinitiveFacts(
            pairingId: pairingId,
            pairingLost: record?.lost == true || (assumeLostPairingId != nil && assumeLostPairingId == pairingId),
            mediaAccess: LiveMediaLibrary.tier(level),
            backgroundRequested: autoPrefs.requested(),
            backgroundRefresh: backgroundRefresh,
            autoRuleOn: autoRule.stored() ?? false,
            hasUsableSource: hasUsableSource,
            trialExpiredCycle: storeKitVerified ? entitlementState.trialExpiredNoticeCycle : nil,
            entitlementWritable: entitlementState.canWriteAndCleanup
        )
        await FailureNotifier.evaluate(
            facts: facts,
            notifyEnabled: notifyPrefs.enabled(),
            store: noticeStore,
            logger: logger,
            center: notificationCenter,
            entitlementVersion: noticeVersion,
            currentEntitlementVersion: { [entitlementAccess] in entitlementAccess.noticeVersion }
        )
    }

    func dismissPickedNotice() {
        picked.dismissNotice()
        clearDeliveredPickedIncompleteNotification()
    }

    func clearDeliveredPickedIncompleteNotification() {
        notificationCenter.removeDeliveredAndPending(identifiers: [FailureNotifier.pickedIncompleteIdentifier])
    }

    func notifyPickedIncompleteIfNeeded(generation: UInt64, summary: PickedBatchSummary) async {
        _ = await FailureNotifier.notifyPickedIncompleteIfNeeded(
            generation: generation,
            summary: summary,
            isForegroundActive: { await MainActor.run { Self.isSystemForegroundActive() } },
            notifyEnabled: { [notifyPrefs] in notifyPrefs.enabled() },
            markNotified: { [picked] gen in picked.markNotifiedBySystem(ifBatchGeneration: gen) },
            logger: logger,
            center: notificationCenter
        )
    }

    /// 在 `ExecutionWindow` 同一串行边界内原子更新权限只读状态与窗口写资格，消除 `entitlementAccess` 已转只读但持续任务仍凭旧快照开窗的竞态。
    @discardableResult
    static func applyEntitlementStateUpdate(
        entitlementAccess: EntitlementAccessBox,
        window: ExecutionWindow,
        newState: EntitlementState,
        storeKitVerified: Bool
    ) -> (state: EntitlementState, hasCompletedStoreKitCheck: Bool, noticeVersion: UInt64) {
        window.syncWriteAccess(newState.canWriteAndCleanup) {
            let previous = entitlementAccess.snapshot()
            entitlementAccess.update(state: newState, hasCompletedStoreKitCheck: storeKitVerified)
            return previous
        }
    }

    @MainActor
    private func handleEntitlementEvaluated(
        previousWritable: Bool,
        previousStoreKitVerified: Bool,
        newState: EntitlementState,
        storeKitVerified: Bool
    ) {
        if !newState.canWriteAndCleanup {
            scheduler.cancelPendingRequests()
            continuedBackup.cancelForEntitlementBlocked()
            Task { [weak self] in
                guard let self else { return }
                await self.engine.suspendForReadOnlyEntitlement()
                await self.livePhotoBackfill.cancelForUserStop()
                await self.evaluateNotices(useCachedAlbumsOnly: true)
                await self.refreshEngineState()
            }
        } else if !previousWritable && newState.canWriteAndCleanup {
            scheduler.ensureScheduled()
            scheduler.ensureShortScheduled()
            Task { [weak self] in
                guard let self else { return }
                if self.autoRule.stored() == true && !self.control.paused() {
                    _ = await self.engine.trigger(.appForeground)
                    _ = await self.livePhotoBackfill.runIfAllowed(isForeground: self.window.isAppActive)
                }
                await self.evaluateNotices(useCachedAlbumsOnly: true)
                await self.refreshEngineState()
            }
        } else if !previousStoreKitVerified && storeKitVerified {
            Task { [weak self] in
                await self?.evaluateNotices(useCachedAlbumsOnly: true)
            }
        }
    }
}

final class EngineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: FlowEngine?
    var engine: FlowEngine? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}

final class EngineViewBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = EngineView()
    func get() -> EngineView { lock.lock(); defer { lock.unlock() }; return stored }
    func set(_ view: EngineView) { lock.lock(); stored = view; lock.unlock() }
}

/// 跟踪各传输轮次的显式触发标记、系统拒授记录、实测速率估算、轻条防抖锁稳与防熄屏单调视图序号。
final class ContinuedBackupCycleTracker: @unchecked Sendable {
    private static let maxTrackedGenerations = 16
    private let lock = NSLock()
    private var explicitGenerations: Set<UInt64> = []
    private var explicitOrder: [UInt64] = []
    private var refusedGenerations: Set<UInt64> = []
    private var refusedOrder: [UInt64] = []
    private var rateTracker = RoundTransferRateTracker()
    private var bannerTracker = ContinuedBackupBannerTracker()
    private var debounceTask: Task<Void, Never>?
    private var debounceCycleKey: UInt64 = 0
    private var viewSequence: UInt64 = 0

    func nextViewSequence() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        viewSequence &+= 1
        if viewSequence == 0 { viewSequence = 1 }
        return viewSequence
    }

    func markExplicit(cycleGeneration: UInt64) {
        guard cycleGeneration > 0 else { return }
        lock.lock()
        if explicitGenerations.insert(cycleGeneration).inserted {
            explicitOrder.append(cycleGeneration)
            while explicitOrder.count > Self.maxTrackedGenerations {
                let evicted = explicitOrder.removeFirst()
                explicitGenerations.remove(evicted)
            }
        }
        lock.unlock()
    }

    func isExplicit(cycleGeneration: UInt64) -> Bool {
        guard cycleGeneration > 0 else { return false }
        lock.lock()
        defer { lock.unlock() }
        return explicitGenerations.contains(cycleGeneration)
    }

    /// 判断当前活跃轮次（含回前台等合并触发递增后的 `generation`）是否由显式用户动作发起。
    func isExplicit(for snap: FlowEngine.CycleSnapshot) -> Bool {
        guard snap.generation > 0 else { return false }
        lock.lock()
        defer { lock.unlock() }
        if explicitGenerations.contains(snap.generation) { return true }
        if snap.isActive, snap.activeCycleGeneration > 0, snap.activeCycleGeneration <= snap.generation {
            return explicitGenerations.contains { $0 >= snap.activeCycleGeneration && $0 <= snap.generation }
        }
        return false
    }

    func markRefused(cycleGeneration: UInt64) {
        guard cycleGeneration > 0 else { return }
        lock.lock()
        if refusedGenerations.insert(cycleGeneration).inserted {
            refusedOrder.append(cycleGeneration)
            while refusedOrder.count > Self.maxTrackedGenerations {
                let evicted = refusedOrder.removeFirst()
                refusedGenerations.remove(evicted)
            }
        }
        lock.unlock()
    }

    func clearRefused(cycleGeneration: UInt64) {
        guard cycleGeneration > 0 else { return }
        lock.lock()
        refusedGenerations.remove(cycleGeneration)
        refusedOrder.removeAll { $0 == cycleGeneration }
        lock.unlock()
    }

    func clearRefused(for snap: FlowEngine.CycleSnapshot, fallbackGeneration: UInt64) {
        lock.lock()
        if fallbackGeneration > 0 {
            refusedGenerations.remove(fallbackGeneration)
            refusedOrder.removeAll { $0 == fallbackGeneration }
        }
        if snap.isActive, snap.activeCycleGeneration > 0, snap.activeCycleGeneration <= snap.generation {
            refusedGenerations = refusedGenerations.filter { !($0 >= snap.activeCycleGeneration && $0 <= snap.generation) }
            refusedOrder.removeAll { $0 >= snap.activeCycleGeneration && $0 <= snap.generation }
        } else if snap.generation > 0 {
            refusedGenerations.remove(snap.generation)
            refusedOrder.removeAll { $0 == snap.generation }
        }
        lock.unlock()
    }

    func isRefused(cycleGeneration: UInt64) -> Bool {
        guard cycleGeneration > 0 else { return false }
        lock.lock()
        defer { lock.unlock() }
        return refusedGenerations.contains(cycleGeneration)
    }

    func isRefused(for snap: FlowEngine.CycleSnapshot) -> Bool {
        guard snap.generation > 0 else { return false }
        lock.lock()
        defer { lock.unlock() }
        if refusedGenerations.contains(snap.generation) { return true }
        if snap.isActive, snap.activeCycleGeneration > 0, snap.activeCycleGeneration <= snap.generation {
            return refusedGenerations.contains { $0 >= snap.activeCycleGeneration && $0 <= snap.generation }
        }
        return false
    }

    func updateRate(cycleGeneration: UInt64, view: EngineView, pickedOpen: Int, now: Date) -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return rateTracker.update(cycleGeneration: cycleGeneration, view: view, pickedOpen: pickedOpen, now: now)
    }

    func evaluateBanner(_ input: ContinuedBackupBannerInput, cycleKey: UInt64, now: Date) -> ContinuedBackupBannerState {
        lock.lock()
        defer { lock.unlock() }
        return bannerTracker.evaluate(input, cycleGeneration: cycleKey, now: now)
    }

    func remainingPromptDebounceSeconds(now: Date) -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return bannerTracker.remainingPromptDebounceSeconds(now: now)
    }

    func scheduleDebounceRefreshIfNeeded(cycleKey: UInt64, delay: TimeInterval, onFire: @escaping @Sendable () async -> Void) {
        guard cycleKey > 0, delay > 0 else { return }
        lock.lock()
        if debounceTask != nil, debounceCycleKey == cycleKey {
            lock.unlock()
            return
        }
        let previous = debounceTask
        debounceCycleKey = cycleKey
        let nanos = UInt64(max(0.05, delay + 0.05) * 1_000_000_000)
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            self?.clearDebounceTaskIfCurrent(cycleKey: cycleKey)
            await onFire()
        }
        lock.unlock()
        previous?.cancel()
    }

    func cancelDebounceRefresh() {
        lock.lock()
        let task = debounceTask
        debounceTask = nil
        debounceCycleKey = 0
        lock.unlock()
        task?.cancel()
    }

    private func clearDebounceTaskIfCurrent(cycleKey: UInt64) {
        lock.lock()
        if debounceCycleKey == cycleKey {
            debounceTask = nil
            debounceCycleKey = 0
        }
        lock.unlock()
    }

    func resetBannerState() {
        lock.lock()
        bannerTracker.reset()
        let task = debounceTask
        debounceTask = nil
        debounceCycleKey = 0
        lock.unlock()
        task?.cancel()
    }

    func resetForDisconnect() {
        lock.lock()
        explicitGenerations.removeAll()
        explicitOrder.removeAll()
        refusedGenerations.removeAll()
        refusedOrder.removeAll()
        rateTracker.reset()
        bannerTracker.reset()
        let task = debounceTask
        debounceTask = nil
        debounceCycleKey = 0
        lock.unlock()
        task?.cancel()
    }
}

/// 控制面传输：一轮调用遇配对电脑 401/410 关闭转成 `DesktopRejected`；流与取原图由共享关闭监听处理。
struct CurrentPeerTransport: CtrlTransport {
    let plane: PeerCallPlane
    let store: PairingStore
    struct NotPaired: Error {}

    func call(method: String, paramsJSON: Data, timeoutMs: UInt64?) async throws -> Data {
        guard let r = store.load() else { throw NotPaired() }
        do {
            return try await plane.call(peerToken: r.peerToken, method: method, paramsJSON: paramsJSON, timeoutMs: timeoutMs)
        } catch {
            throw translateDesktopClose(error, recordedDaemonNodeId: r.daemonNodeId, method: method)
        }
    }
}

extension CurrentPeerTransport: CtrlStreamTransport {
    func stream(method: String, paramsJSON: Data, onFrame: @escaping @Sendable (Data) throws -> Void) async throws {
        guard let r = store.load() else { throw NotPaired() }
        try await plane.stream(peerToken: r.peerToken, method: method, paramsJSON: paramsJSON, onFrame: onFrame)
    }
}

/// 引擎视图变化 → 主线程上的事实快照 + 回调。
actor LiveEngineModel {
    private(set) var facts = FlowFacts()
    private(set) var backgroundRefresh: BackgroundRefreshAvailability = .available
    private var listeners: [@Sendable () -> Void] = []
    var refresh: (@Sendable () async -> Void)?
    private var refreshMedia: (@Sendable () async -> Void)?

    func setRefresh(_ r: @escaping @Sendable () async -> Void) { refresh = r }
    func setRefreshMedia(_ r: @escaping @Sendable () async -> Void) { refreshMedia = r }
    func add(_ l: @escaping @Sendable () -> Void) { listeners.append(l) }
    func engineChanged(_ view: EngineView) async { await refresh?() }
    func triggerEngineRefresh() async { await refresh?() }
    func triggerMediaRefresh() async { await refreshMedia?() }

    func publish(_ f: FlowFacts, _ r: BackgroundRefreshAvailability) {
        facts = f
        backgroundRefresh = r
        for l in listeners { DispatchQueue.main.async { l() } }
    }
}

/// 配对后应用后台备份意图（换新电脑清意图；写失败返回 true 提示用户，不拦配对）。
func applyAutoBackupOnPairing(_ prefs: AutoBackupPrefs, knownDesktop: Bool, logger: CoreLogger) -> Bool {
    do {
        try prefs.applyOnPairing(knownDesktop: knownDesktop)
        logger.log("auto-backup prefs: applied on pairing knownDesktop=\(knownDesktop) requested=\(prefs.requested()) enabled=\(prefs.enabled())")
        return false
    } catch {
        logger.log("auto-backup prefs: apply on pairing failed (knownDesktop=\(knownDesktop)): \(error)")
        return !knownDesktop
    }
}

final class LiveEngineAdapter: BackupEngine, @unchecked Sendable {
    private let backend: LiveBackend
    private let lock = NSLock()
    private var latest = FlowFacts()
    private var latestRefresh: BackgroundRefreshAvailability = .available

    init(backend: LiveBackend) {
        self.backend = backend
        Task {
            await backend.engineModel.setRefresh { [weak backend] in await backend?.refreshEngineState() }
            await backend.engineModel.setRefreshMedia { [weak backend] in await backend?.handleMediaLibraryChanged() }
            await backend.engineModel.add { [weak self] in self?.pull() }
        }
        backend.picked.setOnChange { [weak self] in self?.pull() }
    }

    private func pull() {
        Task {
            let f = await backend.engineModel.facts
            let r = await backend.engineModel.backgroundRefresh
            lock.lock(); latest = f; latestRefresh = r; lock.unlock()
            await MainActor.run { self.listeners.forEach { $0() } }
        }
    }

    @MainActor private var listeners: [() -> Void] = []

    func facts() -> FlowFacts { lock.lock(); defer { lock.unlock() }; return latest }
    func backgroundRefresh() -> BackgroundRefreshAvailability { lock.lock(); defer { lock.unlock() }; return latestRefresh }

    func observe(_ onChange: @escaping () -> Void) {
        Task { @MainActor in self.listeners.append(onChange) }
    }

    func pauseOrResume() async {
        let view = await backend.engine.view
        if view.state == .paused {
            guard backend.entitlementAccess.canWriteAndCleanup else { return }
            let pickedReceipt = Self.openPickedReceipt(from: backend.picked.currentState())
            if let cycleGeneration = await backend.engine.resumeCapturingCycle() {
                backend.continuedCycleTracker.markExplicit(cycleGeneration: cycleGeneration)
                await backend.requestContinuedBackup(
                    origin: .foregroundUserAction,
                    cycleGeneration: cycleGeneration,
                    pickedBatchGeneration: pickedReceipt?.batchGeneration,
                    pickedBatchReceipt: pickedReceipt
                )
                Task { _ = await backend.livePhotoBackfill.runIfAllowed(isForeground: backend.window.isAppActive) }
            }
        } else {
            _ = await LiveBackend.pauseForUserAction(
                cancelBackfill: { await backend.livePhotoBackfill.cancelForUserStop() },
                pauseEngine: { await backend.engine.pause() },
                finishContinuedForUserPause: { backend.continuedBackup.finishForUserPause() }
            )
        }
        await backend.refreshEngineState()
    }

    func autoBackup() -> Bool { backend.autoPrefs.enabled() }
    func backgroundCardDismissed() -> Bool { backend.cardPrefs.dismissed() }
    func pendingFullPhotoAccess() -> Bool { backend.pendingAccessPrefs.pending() }
    func setPendingFullPhotoAccess(_ pending: Bool) throws { try backend.pendingAccessPrefs.set(pending) }
    func dismissBackgroundCard() throws {
        do { try backend.cardPrefs.dismiss(); backend.logger.log("background-card: dismissed") } catch {
            backend.logger.log("background-card: write failed: \(error)")
            throw error
        }
    }
    func setAutoBackup(_ on: Bool) throws {
        if on, !backend.entitlementAccess.canWriteAndCleanup {
            throw EntitlementGateError.readOnlyBlocked
        }
        do {
            try backend.autoPrefs.setUserChoice(on)
            backend.logger.log("auto-backup prefs: saved on=\(on)")
        } catch {
            backend.logger.log("auto-backup prefs: write failed (on=\(on)): \(error)")
            throw error
        }
        Task {
            await backend.refreshEngineState()
            await backend.evaluateNotices(useCachedAlbumsOnly: true)
        }
    }

    /// 失败记日志后抛给界面，成功与否都刷新首页事实；nil 表示状态不允许。
    private func command<T>(_ name: String, refreshMedia: Bool = false, _ body: () async throws -> T) async throws -> T {
        do {
            let result = try await body()
            backend.logger.log("command \(name) ok")
            if refreshMedia {
                backend.invalidateMediaCaches()
                await backend.refreshMediaFacts()
            } else {
                await backend.refreshEngineState()
            }
            return result
        } catch {
            backend.logger.log("command \(name) failed: \(error)")
            if refreshMedia {
                await backend.refreshMediaFacts()
            } else {
                await backend.refreshEngineState()
            }
            throw error
        }
    }

    func remainingSnapshot() async throws -> RemainingSnapshot {
        let snapshot = try await command("remainingSnapshot") { try await backend.engine.remainingSnapshot() }
        backend.photoSource.invalidateScopeCache()
        return snapshot
    }

    func cancelRemaining(_ snapshot: RemainingSnapshot) async throws -> Int? {
        try await command("cancelRemaining") { try await backend.engine.cancelRemaining(snapshot) }
    }

    func restoreSkipped() async throws {
        guard backend.entitlementAccess.canWriteAndCleanup else { throw EntitlementGateError.readOnlyBlocked }
        _ = try await command("restoreSkipped") { try await backend.engine.restoreSkipped() }
    }

    func acknowledgeMissingSource() {
        Task { await backend.engine.acknowledgeMissingSource(); await backend.refreshEngineState() }
    }

    func notifyOnFailure() -> Bool { backend.notifyPrefs.enabled() }
    func setNotifyOnFailure(_ on: Bool) throws {
        do { try backend.notifyPrefs.setEnabled(on); backend.logger.log("notify-prefs: saved enabled=\(on)") } catch {
            backend.logger.log("notify-prefs: write failed: \(error)")
            throw error
        }
    }

    private let lastLoggedAuth = NSLock()
    nonisolated(unsafe) private var loggedAuth: NotificationAuthorization?
    func notificationAuthorization() async -> NotificationAuthorization {
        let auth = await SystemNotifications.authorization()
        lastLoggedAuth.lock(); defer { lastLoggedAuth.unlock() }
        if loggedAuth != auth { loggedAuth = auth; backend.logger.log("notifications: system authorization=\(auth)") }
        return auth
    }
    func requestNotificationAuthorization() async -> NotificationAuthorization {
        let granted = await SystemNotifications.request()
        let now = await SystemNotifications.authorization()
        backend.logger.log("notifications: system prompt result granted=\(granted) status=\(now)")
        return now
    }
    @MainActor func openNotificationSettings() { SystemNotifications.openSettings() }

    func onboardedCurrent() -> Bool {
        LiveBackend.onboardedForLaunch(backend.onboarded, daemonNodeId: backend.pairingStore.load()?.daemonNodeId)
    }

    func finishOnboarding() throws {
        guard let record = backend.pairingStore.load() else {
            backend.logger.log("onboarded: finish without a pairing; nothing to mark"); return
        }
        do {
            try backend.onboarded.markOnboarded(record.daemonNodeId)
            backend.logger.log("onboarded: marked desktop=\(LogRedact.id(record.daemonNodeId)) at finish")
        } catch {
            backend.logger.log("onboarded: mark failed: \(error)")
            throw error
        }
    }

    func wifiOnly() -> Bool { backend.settings.wifiOnly() }
    func setWifiOnly(_ on: Bool) throws {
        do { try backend.settings.save(wifiOnly: on); backend.logger.log("backup-settings: saved wifiOnly=\(on)") } catch {
            backend.logger.log("backup-settings: write failed (wifiOnly=\(on)): \(error)")
            throw error
        }
        Task {
            await backend.livePhotoBackfill.handleConditionsChanged()
            let triggeredPrimary: Bool
            if !on, await backend.engine.view.waitReason == .wifi {
                _ = await backend.triggerExplicitUserBackup(reason: .manual)
                triggeredPrimary = true
            } else {
                triggeredPrimary = false
            }
            await backend.refreshEngineState()
            if !on && !triggeredPrimary {
                _ = await backend.livePhotoBackfill.runIfAllowed(isForeground: backend.window.isAppActive)
            }
        }
    }

    func wake() async {
        await wakeForUserAction()
    }

    func wakeForUserAction() async {
        guard backend.entitlementAccess.canWriteAndCleanup else { return }
        _ = await backend.triggerExplicitUserBackup(reason: .scopeAdded)
        backend.invalidateMediaCaches()
        await backend.refreshMediaFacts()
        _ = await backend.livePhotoBackfill.runIfAllowed(isForeground: backend.window.isAppActive)
    }

    func continuedBackupBanner() -> ContinuedBackupBannerState {
        backend.currentContinuedBackupBanner()
    }

    @discardableResult
    func requestContinuedBackupForCurrentRound() async -> Bool {
        await backend.requestContinuedBackupForCurrentRound()
    }

    func autoRule() -> Bool { backend.autoRule.stored() ?? false }
    func setAutoRule(_ on: Bool) throws {
        if on, !backend.entitlementAccess.canWriteAndCleanup {
            throw EntitlementGateError.readOnlyBlocked
        }
        try backend.autoRule.set(on)
        Task { await backend.engine.syncCooldownWake() }
        backend.logger.log("auto-rule: saved enabled=\(on)")
        if !on {
            Task { await backend.livePhotoBackfill.cancelForUserStop() }
        }
    }

    func sendAllowedPhotos() async -> Int {
        guard backend.entitlementAccess.canWriteAndCleanup else { return 0 }
        let items = await Task.detached { PHAssetPayload.allowedImages() }.value
        let receipt = backend.picked.addBatchCapturingReceipt(items)
        guard receipt.added > 0 else { return 0 }
        backend.clearDeliveredPickedIncompleteNotification()
        let n = backend.picked.summary(forBatchGeneration: receipt.batchGeneration)?.total ?? receipt.total
        if let cycleGeneration = await backend.engine.triggerCapturingCycle(.pickedAdded) {
            backend.continuedCycleTracker.markExplicit(cycleGeneration: cycleGeneration)
            await backend.requestContinuedBackup(
                origin: .foregroundPicked,
                cycleGeneration: cycleGeneration,
                pickedBatchGeneration: receipt.batchGeneration,
                pickedBatchReceipt: receipt
            )
        }
        await backend.refreshEngineState()
        return n
    }

    func pickedSummary() -> PickedBatchSummary? { backend.picked.summary() }
    func dismissPickedNotice() { backend.dismissPickedNotice() }

    func addPicked(_ items: [(fileName: String, mimeType: String, payload: PickedPayload)]) async -> Int {
        guard backend.entitlementAccess.canWriteAndCleanup else { return 0 }
        let receipt = backend.picked.addBatchCapturingReceipt(items)
        guard receipt.added > 0 else { return 0 }
        backend.clearDeliveredPickedIncompleteNotification()
        if let cycleGeneration = await backend.engine.triggerCapturingCycle(.pickedAdded) {
            backend.continuedCycleTracker.markExplicit(cycleGeneration: cycleGeneration)
            await backend.requestContinuedBackup(
                origin: .foregroundPicked,
                cycleGeneration: cycleGeneration,
                pickedBatchGeneration: receipt.batchGeneration,
                pickedBatchReceipt: receipt
            )
        }
        await backend.refreshEngineState()
        return receipt.added
    }

    static func openPickedReceipt(from state: PickedQueueState) -> PickedBatchReceipt? {
        guard state.hasOpen else { return nil }
        let batchSummary = state.summary(forBatchGeneration: state.batchGeneration) ?? state.summary
        return PickedBatchReceipt(
            batchGeneration: state.batchGeneration,
            added: 0,
            total: batchSummary?.total ?? 0,
            baselineFailed: batchSummary?.failed ?? 0
        )
    }

    var syncPairingId: String? {
        guard let pair = backend.pairingStore.load(), !pair.lost else { return nil }
        return pair.pairingId
    }

    func syncItems() async throws -> [SyncItem] {
        try await backend.engine.syncItems()
    }

    func retrySyncItem(_ id: SyncItem.ID) async throws -> Bool {
        guard backend.entitlementAccess.canWriteAndCleanup else { throw EntitlementGateError.readOnlyBlocked }
        return try await command("retrySyncItem") {
            let result = try await backend.engine.retrySyncItem(id)
            guard result.accepted else { return false }
            if let generation = result.generation {
                backend.continuedCycleTracker.markExplicit(cycleGeneration: generation)
                await backend.requestContinuedBackup(origin: .foregroundUserAction, cycleGeneration: generation)
            } else if let clip = id.companionId, !backend.control.paused() {
                _ = await backend.livePhotoBackfill.runIfAllowed(isForeground: backend.window.isAppActive, retryOnly: clip, expectedPrimaryId: id.orderId)
            }
            return true
        }
    }

    func retryFailed() async throws {
        guard backend.entitlementAccess.canWriteAndCleanup else { throw EntitlementGateError.readOnlyBlocked }
        _ = try await command("retryFailed") {
            let pickedReceipt = Self.openPickedReceipt(from: backend.picked.currentState())
            let result = try await backend.engine.retryFailedCapturingCycle()
            if result.retried > 0, let cycleGeneration = result.cycleGeneration {
                backend.continuedCycleTracker.markExplicit(cycleGeneration: cycleGeneration)
                await backend.requestContinuedBackup(
                    origin: .foregroundUserAction,
                    cycleGeneration: cycleGeneration,
                    pickedBatchGeneration: pickedReceipt?.batchGeneration,
                    pickedBatchReceipt: pickedReceipt
                )
            }
            return result.retried
        }
    }

    // MARK: 素材文件夹

    func folderSourceCount() -> Int { LiveBackend.activeFolderCount(records: backend.folders.allRecords()) }
    func folderSources() async -> [FolderSourceInfo] { await backend.folderSourceInfos() }
    func addFolderSource(at url: URL, displayName: String) async throws {
        guard backend.entitlementAccess.canWriteAndCleanup else { throw EntitlementGateError.readOnlyBlocked }
        try await command("addFolderSource", refreshMedia: true) { try backend.addFolderSource(at: url, displayName: displayName) }
    }
    func reauthorizeFolderSource(id: String, at url: URL) async throws {
        guard backend.entitlementAccess.canWriteAndCleanup else { throw EntitlementGateError.readOnlyBlocked }
        try await command("reauthorizeFolderSource", refreshMedia: true) {
            try backend.reauthorizeFolderSource(id: id, at: url)
            _ = await backend.triggerExplicitUserBackup(reason: .manual)
        }
    }
    func removeFolderSource(id: String) throws {
        try backend.removeFolderSource(id: id)
        backend.logger.log("command removeFolderSource ok")
        Task {
            backend.invalidateMediaCaches()
            await backend.refreshMediaFacts()
        }
    }
}

struct NetworkPathSnapshot: Equatable, Sendable {
    var satisfied: Bool
    var expensive: Bool
    var constrained: Bool
    var supportsIPv4: Bool
    var supportsIPv6: Bool
    var interfaces: [String]
    var gateways: [String]

    init(
        satisfied: Bool,
        expensive: Bool,
        constrained: Bool = false,
        supportsIPv4: Bool = true,
        supportsIPv6: Bool = false,
        interfaces: [String] = [],
        gateways: [String] = []
    ) {
        self.satisfied = satisfied
        self.expensive = expensive
        self.constrained = constrained
        self.supportsIPv4 = supportsIPv4
        self.supportsIPv6 = supportsIPv6
        self.interfaces = interfaces
        self.gateways = gateways
    }

    init(_ path: NWPath) {
        self.init(
            satisfied: path.status == .satisfied,
            expensive: path.isExpensive,
            constrained: path.isConstrained,
            supportsIPv4: path.supportsIPv4,
            supportsIPv6: path.supportsIPv6,
            interfaces: path.availableInterfaces.map(\.name),
            gateways: path.gateways.map(\.debugDescription).sorted()
        )
    }

    var signature: String {
        let sortedGateways = gateways.sorted().joined(separator: ",")
        return "\(satisfied)|\(expensive)|\(constrained)|\(supportsIPv4)|\(supportsIPv6)|\(interfaces.joined(separator: ","))|\(sortedGateways)"
    }
}

protocol NetworkPathSource: AnyObject {
    func start(_ handler: @escaping @Sendable (NetworkPathSnapshot) -> Void)
}

final class NWPathSource: NetworkPathSource {
    private let monitor = NWPathMonitor()
    func start(_ handler: @escaping @Sendable (NetworkPathSnapshot) -> Void) {
        monitor.pathUpdateHandler = { handler(NetworkPathSnapshot($0)) }
        monitor.start(queue: DispatchQueue(label: "ppass.network"))
    }
}

final class NetworkState: @unchecked Sendable {
    private let source: NetworkPathSource
    private let lock = NSLock()
    private var expensive = false
    private var tracker = NetworkPathTracker()
    var onUpdate: ((NetworkPathTracker.Update) -> Void)?

    init(source: NetworkPathSource = NWPathSource()) {
        self.source = source
        source.start { [weak self] snapshot in
            guard let self else { return }
            self.lock.lock()
            self.expensive = snapshot.expensive
            let update = self.tracker.update(satisfied: snapshot.satisfied, signature: snapshot.signature)
            self.lock.unlock()
            self.onUpdate?(update)
        }
    }

    var isExpensive: Bool { lock.lock(); defer { lock.unlock() }; return expensive }
}

/// UIDevice 只能在主线程读，因此在主线程监听并缓存给引擎线程读。
final class BatteryState: @unchecked Sendable {
    static let shared = BatteryState()
    private let lock = NSLock()
    private var low = false

    static var isLow: Bool { shared.lock.lock(); defer { shared.lock.unlock() }; return shared.low }

    @MainActor func start() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        update()
        for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in BatteryState.shared.update() }
            }
        }
    }

    @MainActor private func update() {
        let value = BatteryPolicy.isLow(level: UIDevice.current.batteryLevel, unplugged: UIDevice.current.batteryState == .unplugged)
        lock.lock(); low = value; lock.unlock()
    }
}

struct DisconnectActions: DisconnectRuntime {
    let stopFlow: () -> Void
    let cancelWakes: () -> Void
    let stopMedia: () -> Void
    let clearThumbs: () -> Void
    func stopFlowRuntime() { stopFlow() }
    func cancelScheduledWakes() { cancelWakes() }
    func stopMediaChangeObserver() { stopMedia() }
    func clearThumbnailMemoryCache() { clearThumbs() }
}

/// 独立于核心路径 LivePairing 的一次性移除提示接口。
struct LivePairingRemovedNotice: PairingRemovedNoticeService {
    let store: PairingRemovedNoticeStore
    func pending() -> Bool { store.pending() }
    func dismiss() { store.clear() }
}

/// 评分提示条终身交互状态落盘端口（#2246）。
final class LiveReviewPromptService: ReviewPromptService, @unchecked Sendable {
    private let prefs: ReviewPromptPrefs
    private let logger: CoreLogger

    init(prefs: ReviewPromptPrefs, logger: CoreLogger) {
        self.prefs = prefs
        self.logger = logger
    }

    func state() -> ReviewPromptState { prefs.state() }

    func recordBannerRated() throws {
        do {
            try prefs.markBannerRated()
            logger.log("review-prompt: banner rate persisted")
        } catch {
            logger.log("review-prompt: write failed (bannerRated): \(error)")
            throw error
        }
    }

    func recordBannerDismissed() throws {
        do {
            try prefs.markBannerDismissed()
            logger.log("review-prompt: banner dismiss persisted")
        } catch {
            logger.log("review-prompt: write failed (bannerDismissed): \(error)")
            throw error
        }
    }

    func recordMoreEntryTapped() throws {
        do {
            try prefs.markMoreEntryTapped()
            logger.log("review-prompt: more entry persisted")
        } catch {
            logger.log("review-prompt: write failed (moreEntryTapped): \(error)")
            throw error
        }
    }

    func recordCleanupReviewRequested() throws {
        do {
            try prefs.markCleanupReviewRequested()
            logger.log("review-prompt: cleanup review persisted")
        } catch {
            logger.log("review-prompt: write failed (cleanupReviewRequested): \(error)")
            throw error
        }
    }
}

/// 设置页四桶缓存只读统计与清理（只清四桶文件与内存缩略图，绝不动离线索引与备份账本）。
final class LiveCacheStorage: CacheStorageService, @unchecked Sendable {
    private let cache: ThreeBucketCache
    private let clearMemory: () -> Void

    init(cache: ThreeBucketCache, clearMemory: @escaping () -> Void) {
        self.cache = cache
        self.clearMemory = clearMemory
    }

    func totalCacheBytes() -> Int64 {
        cache.totalUsedBytes()
    }

    func clearCache() {
        cache.clearAll()
        clearMemory()
        ThumbHashImageCache.shared.clear()
    }
}
