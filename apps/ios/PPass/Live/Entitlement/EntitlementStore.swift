import Combine
import Foundation
import PPassCore

private final class UpdatesTaskHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    var isRunning: Bool {
        lock.withLock { task != nil }
    }

    func installIfIdle(_ buildTask: () -> Task<Void, Never>) {
        lock.withLock {
            guard task == nil else { return }
            task = buildTask()
        }
    }

    func cancel() {
        let active: Task<Void, Never>? = lock.withLock {
            let current = task
            task = nil
            return current
        }
        active?.cancel()
    }
}

/// 线程安全的权限状态读取盒子：供非 `@MainActor` 后端组件查询实时只读门禁与单调通知评估代次，由 `EntitlementStore` 单向同步写入。
final class EntitlementAccessBox: @unchecked Sendable {
    private struct NoticeProjection: Equatable {
        let writable: Bool
        let expiredCycle: String?

        init(state: EntitlementState, hasCompletedStoreKitCheck: Bool) {
            self.writable = state.canWriteAndCleanup
            self.expiredCycle = hasCompletedStoreKitCheck ? state.trialExpiredNoticeCycle : nil
        }
    }

    private let lock = NSLock()
    private var _state: EntitlementState = .notStarted
    private var _hasCompletedStoreKitCheck = false
    private var _noticeVersion: UInt64 = 0

    var canWriteAndCleanup: Bool {
        lock.withLock { _state.canWriteAndCleanup }
    }

    var noticeVersion: UInt64 {
        lock.withLock { _noticeVersion }
    }

    func snapshot() -> (state: EntitlementState, hasCompletedStoreKitCheck: Bool, noticeVersion: UInt64) {
        lock.withLock { (_state, _hasCompletedStoreKitCheck, _noticeVersion) }
    }

    @discardableResult
    func update(state: EntitlementState, hasCompletedStoreKitCheck: Bool) -> UInt64 {
        lock.withLock {
            let previous = NoticeProjection(state: _state, hasCompletedStoreKitCheck: _hasCompletedStoreKitCheck)
            let updated = NoticeProjection(state: state, hasCompletedStoreKitCheck: hasCompletedStoreKitCheck)
            if previous != updated {
                _noticeVersion &+= 1
            }
            _state = state
            _hasCompletedStoreKitCheck = hasCompletedStoreKitCheck
            return _noticeVersion
        }
    }
}

/// 本机已确认备份兜底统计（存量老用户 Keychain 试用账本初值为 0 时由 `OrderStore` + `OfflineMetadataIndex` 只读汇总）。
struct BuyoutLocalBackupStats: Equatable, Sendable {
    var confirmedCount: Int64
    var confirmedBytes: Int64

    static let zero = BuyoutLocalBackupStats(confirmedCount: 0, confirmedBytes: 0)

    init(confirmedCount: Int64 = 0, confirmedBytes: Int64 = 0) {
        self.confirmedCount = max(0, confirmedCount)
        self.confirmedBytes = max(0, confirmedBytes)
    }
}

enum BuyoutLocalBackupStatsReader {
    static func read(orders: OrderStore, offlineIndex: OfflineMetadataIndex? = nil) -> BuyoutLocalBackupStats {
        let confirmedCount: Int64
        do {
            let byState = try orders.countCurrentByState(bucketIds: nil)
            confirmedCount = max(0, byState[.confirmed] ?? 0)
        } catch {
            return .zero
        }
        guard confirmedCount > 0 else {
            return .zero
        }

        let rawBytesByHash = (try? offlineIndex?.allBytesByHash()) ?? [:]
        var normalizedBytesByHash: [String: Int64] = [:]
        normalizedBytesByHash.reserveCapacity(rawBytesByHash.count)
        for (key, bytes) in rawBytesByHash where !key.isEmpty && bytes > 0 {
            normalizedBytesByHash[key.lowercased()] = bytes
        }

        var totalBytes: Int64 = 0
        var afterId: Int64 = 0
        let pageSize = 500
        while true {
            guard let batch = try? orders.currentInStates([.confirmed], afterId: afterId, limit: pageSize),
                  !batch.isEmpty
            else {
                break
            }
            for order in batch {
                let itemBytes: Int64?
                if let hash = order.contentHash,
                   !hash.isEmpty,
                   let knownBytes = normalizedBytesByHash[hash.lowercased()],
                   knownBytes > 0
                {
                    itemBytes = knownBytes
                } else {
                    itemBytes = parseBytesFromSourceVersion(order.sourceVersion)
                }
                if let add = itemBytes, add > 0 {
                    if Int64.max - totalBytes < add {
                        totalBytes = Int64.max
                    } else {
                        totalBytes += add
                    }
                }
            }
            afterId = batch[batch.count - 1].id
            if batch.count < pageSize { break }
        }
        return BuyoutLocalBackupStats(confirmedCount: confirmedCount, confirmedBytes: totalBytes)
    }

    static func parseBytesFromSourceVersion(_ sourceVersion: String) -> Int64? {
        let parts = sourceVersion.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              Int64(parts[0]) != nil,
              let size = Int64(parts[1]),
              size > 0
        else {
            return nil
        }
        return size
    }
}

/// iOS 买断与 30+7 试用状态单一真相源：统一聚合 Keychain 账本、StoreKit 2 与老用户检测。
@MainActor
final class EntitlementStore: ObservableObject {
    @Published private(set) var state: EntitlementState = .notStarted
    @Published private(set) var products: [BuyoutProduct] = []
    @Published private(set) var ledgerSnapshot: TrialLedgerRecord = TrialLedgerRecord()
    @Published private(set) var verifiedTransactionIds: Set<UInt64> = []
    @Published private(set) var lastError: String?
    @Published private(set) var hasCompletedStoreKitCheck = false

    var onStateEvaluated: (@MainActor (EntitlementState, Bool) -> Void)?
    private var changeObservers: [@MainActor () -> Void] = []

    var canWriteAndCleanup: Bool {
        state.canWriteAndCleanup
    }

    private let ledger: TrialKeychainLedger
    private let storeKit: StoreKit2Client
    private let earlyAdopterDetector: EarlyAdopterLocalHistoryDetecting
    private let nowMs: @Sendable () -> Int64
    private let timeZone: @Sendable () -> TimeZone
    private let firstPaidBuildNumber: Int64
    private let logger: CoreLogger

    private let updatesHandle = UpdatesTaskHandle()
    private var latestPurchases = VerifiedPurchaseSnapshot()
    private var hasLoadedLedger = false
    private var purchaseMutationGeneration: UInt64 = 0
    private var inFlightRefreshTask: Task<Void, Never>?
    private var needsAnotherRefresh = false

    init(
        ledger: TrialKeychainLedger = TrialKeychainStore(),
        storeKit: StoreKit2Client = LiveStoreKit2Client(),
        earlyAdopterDetector: EarlyAdopterLocalHistoryDetecting,
        nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        timeZone: @escaping @Sendable () -> TimeZone = { .current },
        firstPaidBuildNumber: Int64 = EntitlementConstants.firstPaidBuildNumber,
        logger: CoreLogger = NoopLogger()
    ) {
        self.ledger = ledger
        self.storeKit = storeKit
        self.earlyAdopterDetector = earlyAdopterDetector
        self.nowMs = nowMs
        self.timeZone = timeZone
        self.firstPaidBuildNumber = firstPaidBuildNumber
        self.logger = logger
    }

    convenience init(
        storageRoot: URL,
        ledger: TrialKeychainLedger = TrialKeychainStore(),
        storeKit: StoreKit2Client = LiveStoreKit2Client(),
        nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        timeZone: @escaping @Sendable () -> TimeZone = { .current },
        firstPaidBuildNumber: Int64 = EntitlementConstants.firstPaidBuildNumber,
        logger: CoreLogger = NoopLogger()
    ) {
        self.init(
            ledger: ledger,
            storeKit: storeKit,
            earlyAdopterDetector: StorageRootEarlyAdopterDetector(root: storageRoot),
            nowMs: nowMs,
            timeZone: timeZone,
            firstPaidBuildNumber: firstPaidBuildNumber,
            logger: logger
        )
    }

    deinit {
        updatesHandle.cancel()
    }

    /// 幂等启动权益监听、首启账本初始化、权益求值与商品元数据加载。
    func start() async {
        updatesHandle.installIfIdle {
            let stream = storeKit.transactionUpdates()
            return Task { [weak self] in
                for await _ in stream {
                    guard let self, !Task.isCancelled else { break }
                    await self.refresh()
                }
            }
        }

        await refresh()

        do {
            let loaded = try await storeKit.loadProducts()
            products = loaded
            notifyObservers()
        } catch {
            logger.log("entitlement: failed to load products: \(error)")
            lastError = String(describing: error)
            notifyObservers()
        }
    }

    func observe(_ onChange: @escaping @MainActor () -> Void) {
        changeObservers.append(onChange)
    }

    /// 启动早期的同步本地 Keychain 预热（仅读本地账本，不标记 StoreKit 已核验；Keychain 失败保持 fail-closed `.ledgerUnavailable`）。
    func primeFromLocalLedgerIfNeeded() {
        let now = max(0, nowMs())
        do {
            try ensureLedgerLoaded(nowMs: now)
            lastError = nil
            let evaluated = EntitlementEvaluator.evaluate(
                ledger: ledgerSnapshot,
                purchases: latestPurchases,
                nowMs: now,
                firstPaidBuildNumber: firstPaidBuildNumber
            )
            applyEvaluatedState(evaluated, storeKitVerified: hasCompletedStoreKitCheck)
        } catch {
            logger.log("entitlement: prime ledger load failed: \(error)")
            lastError = String(describing: error)
            applyEvaluatedState(.ledgerUnavailable, storeKitVerified: hasCompletedStoreKitCheck)
        }
    }

    /// 确定性停止 `Transaction.updates` 监听任务。
    func stop() {
        updatesHandle.cancel()
    }

    /// 手动刷新商品列表（动态读取 `Product.displayPrice`）。
    @discardableResult
    func loadProducts() async throws -> [BuyoutProduct] {
        let loaded = try await storeKit.loadProducts()
        products = loaded
        lastError = nil
        notifyObservers()
        return loaded
    }

    /// 刷新 StoreKit 2 权益、`AppTransaction.shared` 与 Keychain 账本并重算权限态（单飞合并，确保返回时状态已最新）。
    func refresh() async {
        if let existingTask = inFlightRefreshTask {
            needsAnotherRefresh = true
            await existingTask.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.inFlightRefreshTask = nil }
            repeat {
                self.needsAnotherRefresh = false
                await self.performRefreshOnce()
            } while self.needsAnotherRefresh
        }
        inFlightRefreshTask = task
        await task.value
    }

    private func performRefreshOnce() async {
        let startGen = purchaseMutationGeneration
        let now = max(0, nowMs())

        var ledgerErrorMessage: String?
        do {
            try ensureLedgerLoaded(nowMs: now)
        } catch {
            logger.log("entitlement: ledger load failed: \(error)")
            ledgerErrorMessage = String(describing: error)
        }

        let activeProductIds = await storeKit.currentVerifiedEntitlements()
        let activeTransactionIds = await storeKit.currentVerifiedTransactionIds()
        let originalVersion = await storeKit.cachedOriginalAppVersion()

        // 若并发窗口内 restorePurchases/purchase 已原子提交新买断快照，放弃本次过期结果并用最新代次重跑。
        if purchaseMutationGeneration != startGen {
            needsAnotherRefresh = true
            return
        }

        latestPurchases = VerifiedPurchaseSnapshot(
            activeProductIds: activeProductIds,
            originalAppVersion: originalVersion
        )
        verifiedTransactionIds = activeTransactionIds

        let postAwaitNow = max(now, max(0, nowMs()))
        if hasLoadedLedger {
            do {
                try persistLedgerProgressIfNeeded(originalVersion: originalVersion, nowMs: postAwaitNow)
            } catch {
                logger.log("entitlement: failed to persist ledger progress: \(error)")
                ledgerErrorMessage = String(describing: error)
            }

            lastError = ledgerErrorMessage
            let evaluated = EntitlementEvaluator.evaluate(
                ledger: ledgerSnapshot,
                purchases: latestPurchases,
                nowMs: postAwaitNow,
                firstPaidBuildNumber: firstPaidBuildNumber
            )
            applyEvaluatedState(evaluated, storeKitVerified: true)
            return
        }

        // Fail-closed：Keychain/历史检测未加载成功且 StoreKit 无法独立证明终身解锁时，禁止退化为可写 .notStarted。
        let storeKitOnlyState = EntitlementEvaluator.evaluate(
            ledger: TrialLedgerRecord(),
            purchases: latestPurchases,
            nowMs: postAwaitNow,
            firstPaidBuildNumber: firstPaidBuildNumber
        )
        lastError = ledgerErrorMessage
        if case .unlocked = storeKitOnlyState {
            applyEvaluatedState(storeKitOnlyState, storeKitVerified: true)
        } else {
            applyEvaluatedState(.ledgerUnavailable, storeKitVerified: true)
        }
    }

    /// 记录成功备份入库数量；持久化失败时原样抛出且不改写内存生效态。
    func recordBackupSuccess(count: Int64, nowMs explicitNowMs: Int64? = nil, dayKey explicitDayKey: String? = nil) throws {
        let now = max(0, explicitNowMs ?? nowMs())
        try ensureLedgerLoaded(nowMs: now)
        let effectiveNow = EntitlementEvaluator.effectiveNowMs(
            observedNowMs: now,
            lastObservedNowMs: ledgerSnapshot.lastObservedNowMs
        )
        let resolvedDayKey = explicitDayKey ?? EntitlementEvaluator.dayKey(fromMs: effectiveNow, timeZone: timeZone())
        let updated = EntitlementEvaluator.recordBackupSuccess(
            record: ledgerSnapshot,
            count: count,
            nowMs: now,
            dayKey: resolvedDayKey
        )
        try ledger.save(updated)
        commitLedgerMutation(updated, nowMs: now)
    }

    /// 累加本地释放空间字节数；持久化失败时原样抛出且不改写内存生效态。
    func recordFreedBytes(_ bytes: Int64, nowMs explicitNowMs: Int64? = nil) throws {
        let now = max(0, explicitNowMs ?? nowMs())
        try ensureLedgerLoaded(nowMs: now)
        let updated = EntitlementEvaluator.recordFreedBytes(
            record: ledgerSnapshot,
            bytes: bytes,
            nowMs: now
        )
        try ledger.save(updated)
        commitLedgerMutation(updated, nowMs: now)
    }

    /// 激活一次性 7 天宽限；已使用过抛出 `.graceAlreadyUsed`，未到可延长只读期抛出 `.graceNotEligible`，写盘失败不改写内存生效态。
    func activateOneTimeGrace(nowMs explicitNowMs: Int64? = nil) throws {
        let now = max(0, explicitNowMs ?? nowMs())
        try ensureLedgerLoaded(nowMs: now)
        let updated = try EntitlementEvaluator.activateGrace(
            record: ledgerSnapshot,
            nowMs: now,
            purchases: latestPurchases,
            firstPaidBuildNumber: firstPaidBuildNumber
        )
        try ledger.save(updated)
        commitLedgerMutation(updated, nowMs: now)
    }

    /// 发起购买；成功后立即刷新已验签权益并更新权限投影。
    func purchase(productId: String) async throws -> BuyoutPurchaseOutcome {
        let outcome = try await storeKit.purchase(productId: productId)
        if case .purchased = outcome {
            purchaseMutationGeneration &+= 1
            if inFlightRefreshTask != nil {
                needsAnotherRefresh = true
            }
            await refresh()
        }
        return outcome
    }

    /// 用户主动触发恢复购买：先 `AppStore.sync()` 与 `AppTransaction.refresh()`，再先落盘账本并原子提交权益快照。
    func restorePurchases() async throws {
        let snapshot = try await storeKit.restorePurchases()
        let activeTransactionIds = await storeKit.currentVerifiedTransactionIds()
        let now = max(0, nowMs())

        // 先完成全部可能抛错的账本加载与持久化，全部成功后再原子提交 latestPurchases 与 state。
        try ensureLedgerLoaded(nowMs: now)
        try persistLedgerProgressIfNeeded(originalVersion: snapshot.originalAppVersion, nowMs: now)

        purchaseMutationGeneration &+= 1
        if inFlightRefreshTask != nil {
            needsAnotherRefresh = true
        }
        latestPurchases = snapshot
        verifiedTransactionIds = activeTransactionIds
        lastError = nil
        let evaluated = EntitlementEvaluator.evaluate(
            ledger: ledgerSnapshot,
            purchases: latestPurchases,
            nowMs: now,
            firstPaidBuildNumber: firstPaidBuildNumber
        )
        applyEvaluatedState(evaluated, storeKitVerified: true)
    }

    private func persistLedgerProgressIfNeeded(originalVersion: Int64?, nowMs: Int64) throws {
        guard hasLoadedLedger else { return }
        if EntitlementEvaluator.isEarlyAdopterBuild(originalVersion, firstPaidBuildNumber: firstPaidBuildNumber),
           !ledgerSnapshot.grandfatheredEarlyAdopter
        {
            let promoted = EntitlementEvaluator.markEarlyAdopter(record: ledgerSnapshot, nowMs: nowMs)
            try ledger.save(promoted)
            ledgerSnapshot = promoted
        } else if nowMs > ledgerSnapshot.lastObservedNowMs {
            let advanced = EntitlementEvaluator.observeClock(record: ledgerSnapshot, nowMs: nowMs)
            try ledger.save(advanced)
            ledgerSnapshot = advanced
        }
    }

    private func ensureLedgerLoaded(nowMs: Int64) throws {
        if hasLoadedLedger { return }
        if let existing = try ledger.load() {
            ledgerSnapshot = existing
            hasLoadedLedger = true
            return
        }
        // 仅当 Keychain 账本尚未初始化时，按「读现状初始化」检测历史配对或订单记录。
        let hasHistory = try earlyAdopterDetector.hasPreExistingLocalHistory()
        let initial = TrialLedgerRecord(
            lastObservedNowMs: max(0, nowMs),
            grandfatheredEarlyAdopter: hasHistory
        )
        try ledger.save(initial)
        ledgerSnapshot = initial
        hasLoadedLedger = true
    }

    private func commitLedgerMutation(_ updated: TrialLedgerRecord, nowMs: Int64) {
        if inFlightRefreshTask != nil {
            needsAnotherRefresh = true
        }
        ledgerSnapshot = updated
        lastError = nil
        let evaluated = EntitlementEvaluator.evaluate(
            ledger: updated,
            purchases: latestPurchases,
            nowMs: nowMs,
            firstPaidBuildNumber: firstPaidBuildNumber
        )
        applyEvaluatedState(evaluated, storeKitVerified: hasCompletedStoreKitCheck)
    }

    private func applyEvaluatedState(_ newState: EntitlementState, storeKitVerified: Bool) {
        if storeKitVerified {
            hasCompletedStoreKitCheck = true
        }
        state = newState
        onStateEvaluated?(newState, hasCompletedStoreKitCheck)
        notifyObservers()
    }

    private func notifyObservers() {
        for observer in changeObservers {
            observer()
        }
    }
}

/// 实装权益端口适配：衔接 `@MainActor EntitlementStore` 与跨层端口/统计记账，记账失败只记日志不拖垮已成功的备份或删除。
@MainActor
final class LiveEntitlementService: EntitlementService {
    private let store: EntitlementStore
    private let localBackupStatsProvider: (@Sendable () -> BuyoutLocalBackupStats)?
    private let logger: CoreLogger
    private(set) var fallbackBackupStats: BuyoutLocalBackupStats = .zero
    private var extraObservers: [@MainActor () -> Void] = []

    init(
        store: EntitlementStore,
        localBackupStatsProvider: (@Sendable () -> BuyoutLocalBackupStats)? = nil,
        logger: CoreLogger = NoopLogger()
    ) {
        self.store = store
        self.localBackupStatsProvider = localBackupStatsProvider
        self.logger = logger
    }

    var state: EntitlementState { store.state }
    var products: [BuyoutProduct] { store.products }
    var ledgerSnapshot: TrialLedgerRecord { store.ledgerSnapshot }
    var verifiedTransactionIds: Set<UInt64> { store.verifiedTransactionIds }
    var lastError: String? { store.lastError }
    var hasCompletedStoreKitCheck: Bool { store.hasCompletedStoreKitCheck }

    func observe(_ onChange: @escaping @MainActor () -> Void) {
        extraObservers.append(onChange)
        store.observe(onChange)
    }

    func start() async {
        await store.start()
        await refreshFallbackBackupStats()
    }

    func refresh() async {
        await store.refresh()
        await refreshFallbackBackupStats()
    }

    func refreshFallbackBackupStats() async {
        guard let provider = localBackupStatsProvider else { return }
        let stats = await Task.detached(priority: .utility) {
            provider()
        }.value
        if stats != fallbackBackupStats {
            fallbackBackupStats = stats
            for observer in extraObservers {
                observer()
            }
        }
    }

    func reloadProducts() async throws -> [BuyoutProduct] {
        try await store.loadProducts()
    }

    func purchase(productId: String) async throws -> BuyoutPurchaseOutcome {
        try await store.purchase(productId: productId)
    }

    func restorePurchases() async throws {
        try await store.restorePurchases()
    }

    func activateOneTimeGrace() throws {
        try store.activateOneTimeGrace()
    }

    func recordBackupSuccessSafely(count: Int64) {
        guard count > 0 else { return }
        do {
            try store.recordBackupSuccess(count: count)
        } catch {
            logger.log("entitlement: recordBackupSuccess failed (\(error))")
        }
    }

    nonisolated func recordConfirmedOrder(_ item: ConfirmedPrimaryItem) async {
        guard !item.alreadyOnDesktop else { return }
        await recordBackupSuccessSafely(count: 1)
    }

    nonisolated func recordPickedConfirmed(newlyTransferred: Bool) async {
        guard newlyTransferred else { return }
        await recordBackupSuccessSafely(count: 1)
    }

    nonisolated func recordBackupSuccessAsync(count: Int64) {
        guard count > 0 else { return }
        Task { @MainActor [weak self] in
            self?.recordBackupSuccessSafely(count: count)
        }
    }

    nonisolated func recordFreedBytesAsync(_ bytes: Int64) {
        guard bytes > 0 else { return }
        Task { @MainActor [store, logger] in
            do {
                try store.recordFreedBytes(bytes)
            } catch {
                logger.log("entitlement: recordFreedBytes failed (\(error))")
            }
        }
    }
}
