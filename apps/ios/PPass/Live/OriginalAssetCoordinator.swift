import Foundation
import PPassCore
import UIKit

/// 第 1 层 `L3` · 远端原图传输端口（只负责向桌面换票拉流，不感知本地缓存桶与相册账本）。
protocol RemoteBlobPort: Sendable {
    func downloadBlob(
        hash: String,
        declaredBytes: Int64?,
        to partURL: URL,
        progress: @escaping @Sendable (UInt64) -> Void
    ) async throws -> String
}

/// 基于 `ProtoClient` + `ffi.fetchBlob` 的生产实现：
/// 将未配对/离线映射为 `.computerOffline`，将桌面 `Reason::NotFound` 映射为 `.originalUnavailable`，
/// 绝不触发桶 1 / 桶 2 预览缓存清理。
struct LiveRemoteBlobPort: RemoteBlobPort {
    private let client: @Sendable () -> ProtoClient?
    private let fetchBlob: @Sendable (String, URL, @escaping @Sendable (UInt64) -> Void) async throws -> String

    init(
        client: @escaping @Sendable () -> ProtoClient?,
        fetchBlob: @escaping @Sendable (String, URL, @escaping @Sendable (UInt64) -> Void) async throws -> String
    ) {
        self.client = client
        self.fetchBlob = fetchBlob
    }

    func downloadBlob(
        hash: String,
        declaredBytes: Int64?,
        to partURL: URL,
        progress: @escaping @Sendable (UInt64) -> Void
    ) async throws -> String {
        _ = declaredBytes
        guard let proto = client() else {
            throw OriginalAssetFailure.computerOffline
        }
        let ticket: String
        do {
            let response = try await proto.call(
                Methods.assetBlobTicket,
                BlobTicketRequest(hash: hash),
                as: BlobTicketResponse.self
            )
            ticket = response.ticket
        } catch let rejection as ProtoRejection {
            switch rejection.error?.reasonKind {
            case .notFound:
                throw OriginalAssetFailure.originalUnavailable
            case .notPaired:
                throw OriginalAssetFailure.computerOffline
            default:
                throw OriginalAssetFailure.networkFailed(rejection.error?.code ?? rejection.method)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as OriginalAssetFailure {
            throw failure
        } catch {
            throw OriginalAssetFailure.networkFailed(String(describing: error))
        }

        do {
            return try await fetchBlob(ticket, partURL, progress)
        } catch let rejection as ProtoRejection {
            if rejection.error?.reasonKind == .notFound {
                throw OriginalAssetFailure.originalUnavailable
            }
            if rejection.error?.reasonKind == .notPaired {
                throw OriginalAssetFailure.computerOffline
            }
            throw OriginalAssetFailure.networkFailed(rejection.error?.code ?? rejection.method)
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as OriginalAssetFailure {
            throw failure
        } catch {
            throw OriginalAssetFailure.networkFailed(String(describing: error))
        }
    }
}

/// 第 2 层 · 统一原图协调器：
/// 唯一编排 `L1（LocalLibraryPort） → L2（桶 4 originals） → L3（RemoteBlobPort）`，
/// 统一承接查看原图 / 保存回本地 / 单张分享 / 批量保存与批量分享，
/// 并负责 Single-Flight 去重、引用计数取消、`.inflight-<UUID>.part` 双校验原子入桶、
/// 「晋升即清桶」、极低空间余量预检、离线感知、`NotFound` 护栏及断连/换电脑互斥排空关停。
final class OriginalAssetCoordinator: OriginalAssetCoordinating, @unchecked Sendable {
    static let storageHeadroomBytes: Int64 = 32 * 1024 * 1024

    private enum SubscriberKind: Sendable {
        case view
        case share
        case persistentSave
    }

    private final class FlightWaiter: @unchecked Sendable {
        let id = UUID()
        let kind: SubscriberKind
        let onProgress: @Sendable (Double) -> Void
        private let lock = NSLock()
        private var continuation: CheckedContinuation<OriginalAssetLease, Error>?
        private var pendingResult: Result<OriginalAssetLease, Error>?
        private var cancelledFlag = false

        var isCancelled: Bool {
            lock.withLock { cancelledFlag }
        }

        init(kind: SubscriberKind, onProgress: @escaping @Sendable (Double) -> Void) {
            self.kind = kind
            self.onProgress = onProgress
        }

        func attach(_ continuation: CheckedContinuation<OriginalAssetLease, Error>) {
            enum Action {
                case wait
                case resumeNow(Result<OriginalAssetLease, Error>)
            }
            let action: Action = lock.withLock {
                if cancelledFlag {
                    return .resumeNow(.failure(CancellationError()))
                }
                if let pending = pendingResult {
                    pendingResult = nil
                    return .resumeNow(pending)
                }
                self.continuation = continuation
                return .wait
            }
            if case let .resumeNow(result) = action {
                continuation.resume(with: result)
            }
        }

        func cancel() {
            let cont: CheckedContinuation<OriginalAssetLease, Error>? = lock.withLock {
                guard !cancelledFlag else { return nil }
                cancelledFlag = true
                let c = continuation
                continuation = nil
                return c
            }
            cont?.resume(throwing: CancellationError())
        }

        func resolve(with result: Result<OriginalAssetLease, Error>) {
            enum Action {
                case dropLeaseIfNeeded
                case resumeNow(CheckedContinuation<OriginalAssetLease, Error>)
                case storedPending
            }
            let action: Action = lock.withLock {
                if cancelledFlag {
                    return .dropLeaseIfNeeded
                }
                if let c = continuation {
                    continuation = nil
                    return .resumeNow(c)
                }
                pendingResult = result
                return .storedPending
            }
            switch action {
            case .dropLeaseIfNeeded:
                if case let .success(lease) = result {
                    lease.release()
                }
            case let .resumeNow(c):
                c.resume(with: result)
            case .storedPending:
                break
            }
        }
    }

    private struct FlightDownloadOutcome: Sendable {
        let mintLease: @Sendable () -> OriginalAssetLease?
        let releaseBuildLock: @Sendable () -> Void
        let commitNotification: (@Sendable () -> Void)?
    }

    private actor FlightHub {
        struct Entry {
            var runId: UUID?
            var task: Task<Void, Never>?
            var waiters: [UUID: FlightWaiter] = [:]
            var latestProgress: Double = 0
        }

        private var flights: [String: Entry] = [:]
        private var runningTasks: [UUID: (hash: String, task: Task<Void, Never>)] = [:]
        private var subscriberWaiters: [String: [(target: Int, cont: CheckedContinuation<Void, Never>)]] = [:]

        func join(
            hash: String,
            waiter: FlightWaiter,
            reuseExisting: @escaping @Sendable () -> OriginalAssetLease?,
            startDownload: @escaping @Sendable () async -> Result<FlightDownloadOutcome, Error>
        ) {
            guard !waiter.isCancelled else {
                waiter.resolve(with: .failure(CancellationError()))
                return
            }
            var entry = flights[hash] ?? Entry()
            if entry.task == nil, let existingLease = reuseExisting() {
                waiter.resolve(with: .success(existingLease))
                return
            }
            entry.waiters[waiter.id] = waiter
            if entry.latestProgress > 0 {
                waiter.onProgress(entry.latestProgress)
            }
            if entry.task == nil {
                let runId = UUID()
                let task = Task { [weak self] in
                    let result = await startDownload()
                    await self?.finish(hash: hash, runId: runId, result: result)
                }
                entry.runId = runId
                entry.task = task
                runningTasks[runId] = (hash: hash, task: task)
            }
            flights[hash] = entry
            notifySubscriberWaiters(hash: hash, count: entry.waiters.count)
        }

        func hasActiveFlight(hash: String) -> Bool {
            flights[hash] != nil || runningTasks.values.contains { $0.hash == hash }
        }

        func waitForSubscribers(hash: String, atLeast target: Int) async {
            let current = flights[hash]?.waiters.count ?? 0
            if current >= target { return }
            await withCheckedContinuation { cont in
                let latest = flights[hash]?.waiters.count ?? 0
                if latest >= target {
                    cont.resume()
                } else {
                    subscriberWaiters[hash, default: []].append((target, cont))
                }
            }
        }

        private func notifySubscriberWaiters(hash: String, count: Int) {
            guard let waiters = subscriberWaiters[hash] else { return }
            var remaining: [(target: Int, cont: CheckedContinuation<Void, Never>)] = []
            for item in waiters {
                if count >= item.target {
                    item.cont.resume()
                } else {
                    remaining.append(item)
                }
            }
            subscriberWaiters[hash] = remaining.isEmpty ? nil : remaining
        }

        func broadcastProgress(hash: String, value: Double) {
            guard var entry = flights[hash] else { return }
            entry.latestProgress = value
            flights[hash] = entry
            let handlers = entry.waiters.values.filter { !$0.isCancelled }.map(\.onProgress)
            for handler in handlers {
                handler(value)
            }
        }

        func detach(hash: String, waiterId: UUID) {
            guard var entry = flights[hash] else { return }
            entry.waiters.removeValue(forKey: waiterId)
            let activeRemaining = entry.waiters.values.contains { !$0.isCancelled }
            if !activeRemaining {
                let task = entry.task
                flights.removeValue(forKey: hash)
                task?.cancel()
            } else {
                flights[hash] = entry
            }
        }

        func cancelAllAndDrain() async {
            let current = flights
            flights.removeAll()
            let pendingWaiters = subscriberWaiters
            subscriberWaiters.removeAll()
            for list in pendingWaiters.values {
                for item in list { item.cont.resume() }
            }
            for (_, entry) in current {
                entry.task?.cancel()
                for waiter in entry.waiters.values {
                    waiter.cancel()
                }
            }
            while !runningTasks.isEmpty {
                let running = Array(runningTasks.values.map(\.task))
                for task in running {
                    task.cancel()
                }
                for task in running {
                    await task.value
                }
            }
        }

        func awaitDrain(hash: String) async {
            while let task = runningTasks.values.first(where: { $0.hash == hash })?.task {
                await task.value
            }
        }

        private func finish(hash: String, runId: UUID, result: Result<FlightDownloadOutcome, Error>) {
            runningTasks.removeValue(forKey: runId)
            guard flights[hash]?.runId == runId,
                  let entry = flights.removeValue(forKey: hash) else {
                if case let .success(outcome) = result {
                    outcome.releaseBuildLock()
                }
                return
            }
            switch result {
            case let .success(outcome):
                var deliveredCount = 0
                for waiter in entry.waiters.values {
                    if waiter.isCancelled {
                        waiter.resolve(with: .failure(CancellationError()))
                    } else if let lease = outcome.mintLease() {
                        deliveredCount += 1
                        waiter.resolve(with: .success(lease))
                    } else {
                        waiter.resolve(with: .failure(CancellationError()))
                    }
                }
                outcome.releaseBuildLock()
                if deliveredCount > 0 {
                    outcome.commitNotification?()
                }
            case let .failure(error):
                for waiter in entry.waiters.values {
                    waiter.resolve(with: .failure(error))
                }
            }
        }
    }

    private final class SessionBypassSlot: @unchecked Sendable {
        let id: UUID
        let hash: String
        let fileURL: URL
        private let onEvicted: @Sendable () -> Void
        private let lock = NSLock()
        private var refCount = 0
        private var retired = false
        private var cleaned = false

        init(id: UUID = UUID(), hash: String, fileURL: URL, onEvicted: @escaping @Sendable () -> Void) {
            self.id = id
            self.hash = hash
            self.fileURL = fileURL
            self.onEvicted = onEvicted
        }

        func makeLease() -> OriginalAssetLease? {
            let acquired: Bool = lock.withLock {
                guard !cleaned, !retired else { return false }
                refCount += 1
                return true
            }
            guard acquired else { return nil }
            return OriginalAssetLease(
                hash: hash,
                fileURL: fileURL,
                origin: .sessionBypass,
                cacheToken: .sessionBypass(slotId: id)
            ) {
                self.releaseOne()
            }
        }

        func hasActiveLeases() -> Bool {
            lock.withLock { refCount > 0 && !cleaned }
        }

        @discardableResult
        func retireForDiscard() -> Bool {
            let (shouldRemoveNow, hasActive): (Bool, Bool) = lock.withLock {
                retired = true
                guard !cleaned else { return (false, false) }
                if refCount == 0 {
                    cleaned = true
                    return (true, false)
                }
                return (false, true)
            }
            if shouldRemoveNow {
                onEvicted()
                try? FileManager.default.removeItem(at: fileURL)
            }
            return hasActive
        }

        private func releaseOne() {
            let shouldRemove: Bool = lock.withLock {
                refCount = max(0, refCount - 1)
                guard refCount == 0, !cleaned else { return false }
                cleaned = true
                return true
            }
            if shouldRemove {
                onEvicted()
                try? FileManager.default.removeItem(at: fileURL)
            }
        }

        func invalidateIfUnused() {
            let shouldRemove: Bool = lock.withLock {
                guard refCount == 0, !cleaned else { return false }
                cleaned = true
                return true
            }
            if shouldRemove {
                onEvicted()
                try? FileManager.default.removeItem(at: fileURL)
            }
        }

        func forceInvalidate() {
            let shouldRemove: Bool = lock.withLock {
                retired = true
                guard !cleaned else { return false }
                cleaned = true
                return true
            }
            if shouldRemove {
                onEvicted()
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    private let localLibrary: any LocalLibraryPort
    private let cache: ThreeBucketCache
    private let remote: any RemoteBlobPort
    private let media: MediaLibrary
    private let fetchMotionClip: @Sendable (TimelineItem) async throws -> URL?
    private let fetchVideoOriginal: @Sendable (TimelineItem, @escaping @Sendable (Double) -> Void) async throws -> FetchedVideoFile
    private let freeBytes: @Sendable () -> Int64?
    private let shareRoot: URL
    private let batchShareRoot: URL
    private let verifyFileHash: @Sendable (URL) throws -> String
    private let logger: CoreLogger

    private let flightHub = FlightHub()
    private let stateLock = NSLock()
    private var generation: UInt64 = 0
    private var shutdownDepth = 0
    private var activeOperations: Set<UUID> = []
    private var operationCancels: [UUID: @Sendable () -> Void] = [:]
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    private var activeSaveTasks: [UUID: (hash: String, task: Task<SaveToGalleryOutcome, Error>)] = [:]
    private var observers: [UUID: @Sendable (Set<String>) -> Void] = [:]
    private var sessionSlots: [String: SessionBypassSlot] = [:]
    private var retiredSessionSlots: [UUID: SessionBypassSlot] = [:]
    private var localObserverToken: UUID?

    init(
        localLibrary: any LocalLibraryPort,
        cache: ThreeBucketCache,
        remote: any RemoteBlobPort,
        media: MediaLibrary,
        fetchMotionClip: @escaping @Sendable (TimelineItem) async throws -> URL?,
        fetchVideoOriginal: @escaping @Sendable (TimelineItem, @escaping @Sendable (Double) -> Void) async throws -> FetchedVideoFile,
        freeBytes: (@Sendable () -> Int64?)? = nil,
        shareRoot: URL = LiveTimeline.shareDir,
        batchShareRoot: URL = LiveTimeline.batchShareDir,
        verifyFileHash: @escaping @Sendable (URL) throws -> String = { try FfiHasher().blake3Hex(ofFileAt: $0) },
        logger: CoreLogger = NoopLogger()
    ) {
        self.localLibrary = localLibrary
        self.cache = cache
        self.remote = remote
        self.media = media
        self.fetchMotionClip = fetchMotionClip
        self.fetchVideoOriginal = fetchVideoOriginal
        self.freeBytes = freeBytes ?? { [cache] in cache.availableBytes() }
        self.shareRoot = shareRoot
        self.batchShareRoot = batchShareRoot
        self.verifyFileHash = verifyFileHash
        self.logger = logger

        self.localObserverToken = localLibrary.observeChanges { [weak self] changed in
            self?.emitStateChanges(changed)
        }
    }

    deinit {
        if let token = localObserverToken {
            localLibrary.removeObserver(token)
        }
    }

    // MARK: - 生命周期代次与互斥排空（Blocking #1）

    private func beginOperation(onCancel: (@Sendable () -> Void)? = nil) throws -> (id: UUID, generation: UInt64) {
        try stateLock.withLock {
            guard shutdownDepth == 0 else { throw CancellationError() }
            let opId = UUID()
            activeOperations.insert(opId)
            if let onCancel {
                operationCancels[opId] = onCancel
            }
            return (opId, generation)
        }
    }

    private func registerOperationCancel(_ opId: UUID, onCancel: @escaping @Sendable () -> Void) {
        let shouldCancelNow: Bool = stateLock.withLock {
            guard shutdownDepth == 0, activeOperations.contains(opId) else { return true }
            operationCancels[opId] = onCancel
            return false
        }
        if shouldCancelNow {
            onCancel()
        }
    }

    private func finishOperation(_ opId: UUID) {
        let waiters: [CheckedContinuation<Void, Never>] = stateLock.withLock {
            activeOperations.remove(opId)
            operationCancels.removeValue(forKey: opId)
            guard activeOperations.isEmpty else { return [] }
            let w = drainWaiters
            drainWaiters.removeAll()
            return w
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func ensureGeneration(_ expected: UInt64) throws {
        try stateLock.withLock {
            guard shutdownDepth == 0, generation == expected else {
                throw CancellationError()
            }
        }
    }

    private func waitForActiveOperationsToDrain() async {
        let alreadyEmpty: Bool = stateLock.withLock { activeOperations.isEmpty }
        if alreadyEmpty { return }
        await withCheckedContinuation { cont in
            let resumeNow: Bool = stateLock.withLock {
                if activeOperations.isEmpty {
                    return true
                }
                drainWaiters.append(cont)
                return false
            }
            if resumeNow {
                cont.resume()
            }
        }
    }

    func shutdownAndDrainForDisconnect(cleanup: @escaping @Sendable () async -> Void) async {
        let (saves, cancels, slots) = stateLock.withLock {
            () -> ([Task<SaveToGalleryOutcome, Error>], [@Sendable () -> Void], [SessionBypassSlot]) in
            shutdownDepth += 1
            generation &+= 1
            let s = activeSaveTasks.values.map(\.task)
            activeSaveTasks.removeAll()
            let c = Array(operationCancels.values)
            operationCancels.removeAll()
            let sl = Array(sessionSlots.values) + Array(retiredSessionSlots.values)
            sessionSlots.removeAll()
            retiredSessionSlots.removeAll()
            return (s, c, sl)
        }

        for save in saves { save.cancel() }
        for cancelOp in cancels { cancelOp() }
        for slot in slots { slot.forceInvalidate() }

        await flightHub.cancelAllAndDrain()
        await waitForActiveOperationsToDrain()

        // 在阻塞新入口锁保持生效的窗口期再扫一次残留会话槽并执行磁盘/账本清理
        let residualSlots = stateLock.withLock { () -> [SessionBypassSlot] in
            let remaining = Array(sessionSlots.values) + Array(retiredSessionSlots.values)
            sessionSlots.removeAll()
            retiredSessionSlots.removeAll()
            return remaining
        }
        for slot in residualSlots { slot.forceInvalidate() }

        await cleanup()

        stateLock.withLock {
            shutdownDepth = max(0, shutdownDepth - 1)
        }
        emitStateChanges([])
    }

    func resetForDesktopSwitch(
        cleanup: @escaping @Sendable () async -> Void,
        afterReset: (@Sendable () -> Void)? = nil
    ) {
        let (saves, cancels, slots) = stateLock.withLock {
            () -> ([Task<SaveToGalleryOutcome, Error>], [@Sendable () -> Void], [SessionBypassSlot]) in
            shutdownDepth += 1
            generation &+= 1
            let s = activeSaveTasks.values.map(\.task)
            activeSaveTasks.removeAll()
            let c = Array(operationCancels.values)
            operationCancels.removeAll()
            let sl = Array(sessionSlots.values) + Array(retiredSessionSlots.values)
            sessionSlots.removeAll()
            retiredSessionSlots.removeAll()
            return (s, c, sl)
        }
        for save in saves { save.cancel() }
        for cancelOp in cancels { cancelOp() }
        for slot in slots { slot.forceInvalidate() }

        Task.detached(priority: .userInitiated) { [self] in
            await flightHub.cancelAllAndDrain()
            await waitForActiveOperationsToDrain()
            let residualSlots = stateLock.withLock { () -> [SessionBypassSlot] in
                let remaining = Array(sessionSlots.values) + Array(retiredSessionSlots.values)
                sessionSlots.removeAll()
                retiredSessionSlots.removeAll()
                return remaining
            }
            for slot in residualSlots { slot.forceInvalidate() }
            await cleanup()
            let shouldFinishReset = stateLock.withLock { () -> Bool in
                shutdownDepth = max(0, shutdownDepth - 1)
                return shutdownDepth == 0
            }
            emitStateChanges([])
            if shouldFinishReset {
                afterReset?()
            }
        }
    }

    func cancelAllForDisconnect() {
        resetForDesktopSwitch {}
    }

    func awaitFlightCleanup(hash: String) async {
        await flightHub.awaitDrain(hash: hash.lowercased())
    }

    func waitForSubscribers(hash: String, atLeast count: Int) async {
        await flightHub.waitForSubscribers(hash: hash.lowercased(), atLeast: count)
    }

    // MARK: - 空间余量预检（§4.3）

    static func requiredFreeBytes(for itemBytes: Int64?, doubleCopyForSave: Bool) -> Int64 {
        let size = max(itemBytes ?? 0, 0)
        return (doubleCopyForSave ? size * 2 : size) + storageHeadroomBytes
    }

    private func isOversizedStaticItem(_ item: TimelineItem) -> Bool {
        !item.isVideo && (item.bytes ?? 0) > cache.quota.limit(for: .originals)
    }

    private func ensureFreeSpace(neededBytes: Int64, forSave: Bool, preservePreviewBuckets: Bool = false) throws {
        guard let currentFree = freeBytes() else { return }
        if currentFree >= neededBytes { return }
        let deficit = neededBytes - currentFree
        let allowedBuckets: Set<CacheBucket>? = preservePreviewBuckets ? [.originals, .videoSegments] : nil
        let reclaimed = cache.evictForLowSpace(targetReclaimBytes: deficit, allowedBuckets: allowedBuckets)
        let afterFree = max(freeBytes() ?? 0, currentFree + reclaimed)
        guard afterFree >= neededBytes else {
            throw forSave ? OriginalAssetFailure.storageLowForSave : OriginalAssetFailure.storageLowForView
        }
    }

    // MARK: - 第 3 层纯状态投影（L1 -> L2）

    func initialState(for item: TimelineItem) -> PageAssetState {
        let isShuttingDown = stateLock.withLock { shutdownDepth > 0 }
        guard !isShuttingDown else {
            return PageAssetState(
                hash: item.id,
                inSystemGallery: false,
                displaySource: .preview1440,
                loadPhase: .idle,
                localFileURL: nil,
                declaredBytes: item.bytes,
                isVideo: item.isVideo
            )
        }
        let hash = item.id.lowercased()
        let inGallery = localLibrary.hasSystemGalleryEntry(hash: hash)
        if !item.isVideo {
            if !inGallery, let (_, url, _) = existingBucket4File(hash: hash, expectedBytes: item.bytes) {
                return PageAssetState(
                    hash: item.id,
                    inSystemGallery: false,
                    displaySource: .original(.cacheBucket4),
                    loadPhase: .ready(.cacheBucket4),
                    localFileURL: url,
                    declaredBytes: item.bytes,
                    isVideo: false
                )
            }
            if !inGallery, let slot = activeSessionSlot(hash: hash) {
                return PageAssetState(
                    hash: item.id,
                    inSystemGallery: false,
                    displaySource: .original(.sessionBypass),
                    loadPhase: .ready(.sessionBypass),
                    localFileURL: slot.fileURL,
                    declaredBytes: item.bytes,
                    isVideo: false
                )
            }
        }
        return PageAssetState(
            hash: item.id,
            inSystemGallery: inGallery,
            displaySource: .preview1440,
            loadPhase: .idle,
            localFileURL: nil,
            declaredBytes: item.bytes,
            isVideo: item.isVideo
        )
    }

    func preparePage(for item: TimelineItem) async -> (PageAssetState, OriginalAssetLease?) {
        func fallbackIdle(inGallery: Bool = false) -> (PageAssetState, OriginalAssetLease?) {
            (
                PageAssetState(
                    hash: item.id,
                    inSystemGallery: inGallery,
                    displaySource: .preview1440,
                    loadPhase: .idle,
                    localFileURL: nil,
                    declaredBytes: item.bytes,
                    isVideo: item.isVideo
                ),
                nil
            )
        }

        let op: (id: UUID, generation: UInt64)
        do {
            op = try beginOperation()
        } catch {
            return fallbackIdle()
        }
        defer { finishOperation(op.id) }

        let hash = item.id.lowercased()
        let liveness = await localLibrary.verifyLocalAsset(hash: hash, isVideo: item.isVideo)
        guard (try? ensureGeneration(op.generation)) != nil else { return fallbackIdle() }

        if item.isVideo {
            let inGallery: Bool = {
                if case let .localReady(entry) = liveness { return entry.isSystemPhotosAsset }
                return false
            }()
            return fallbackIdle(inGallery: inGallery)
        }

        // L1：系统相册原图或授权目录原图已验活就绪（授权目录对应 `.localFolder`，绝不误标 `inSystemGallery`）
        if case let .localReady(entry) = liveness {
            let origin: OriginalFileOrigin = entry.isSystemPhotosAsset ? .localLibrary : .localFolder
            if let lease = await exportL1Lease(item: item, origin: origin, prefix: "local-view") {
                if (try? ensureGeneration(op.generation)) == nil {
                    lease.release()
                    return fallbackIdle()
                }
                return (
                    PageAssetState(
                        hash: item.id,
                        inSystemGallery: entry.isSystemPhotosAsset,
                        displaySource: .original(origin),
                        loadPhase: .ready(origin),
                        localFileURL: lease.fileURL,
                        declaredBytes: item.bytes,
                        isVideo: false
                    ),
                    lease
                )
            }
        }

        guard (try? ensureGeneration(op.generation)) != nil else { return fallbackIdle() }

        // L2：桶 4（originals）受保护命中（inSystemGallery 保持 false）
        if let lease = mintBucket4Lease(hash: hash, expectedBytes: item.bytes) {
            if (try? ensureGeneration(op.generation)) == nil {
                lease.release()
                return fallbackIdle()
            }
            return (
                PageAssetState(
                    hash: item.id,
                    inSystemGallery: false,
                    displaySource: .original(.cacheBucket4),
                    loadPhase: .ready(.cacheBucket4),
                    localFileURL: lease.fileURL,
                    declaredBytes: item.bytes,
                    isVideo: false
                ),
                lease
            )
        }

        // 会话级超桶巨图槽
        if let lease = tryAcquireSessionSlotLease(hash: hash) {
            if (try? ensureGeneration(op.generation)) == nil {
                lease.release()
                return fallbackIdle()
            }
            return (
                PageAssetState(
                    hash: item.id,
                    inSystemGallery: false,
                    displaySource: .original(.sessionBypass),
                    loadPhase: .ready(.sessionBypass),
                    localFileURL: lease.fileURL,
                    declaredBytes: item.bytes,
                    isVideo: false
                ),
                lease
            )
        }

        return fallbackIdle()
    }

    /// 供 `LivePhotoPlaybackModel` 只读复用 L1/L2 已就绪静态原图，严禁触发 L3 远端下载（INV-9）。
    func existingLocalOriginal(for item: TimelineItem) async -> OriginalAssetLease? {
        guard !item.isVideo else { return nil }
        guard let op = try? beginOperation() else { return nil }
        defer { finishOperation(op.id) }

        let hash = item.id.lowercased()
        if case let .localReady(entry) = await localLibrary.verifyLocalAsset(hash: hash, isVideo: false) {
            let origin: OriginalFileOrigin = entry.isSystemPhotosAsset ? .localLibrary : .localFolder
            if (try? ensureGeneration(op.generation)) != nil,
               let lease = await exportL1Lease(item: item, origin: origin, prefix: "live-still") {
                if (try? ensureGeneration(op.generation)) == nil {
                    lease.release()
                    return nil
                }
                return lease
            }
        }
        guard (try? ensureGeneration(op.generation)) != nil else { return nil }
        if let lease = mintBucket4Lease(hash: hash, expectedBytes: item.bytes) {
            if (try? ensureGeneration(op.generation)) == nil {
                lease.release()
                return nil
            }
            return lease
        }
        return tryAcquireSessionSlotLease(hash: hash)
    }

    // MARK: - 查看 / 保存 / 分享（统一 L1 -> L2 -> L3）

    func viewOriginal(
        for item: TimelineItem,
        isOnline: Bool,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> OriginalAssetLease {
        guard LiveTimeline.isContentHash(item.id) else {
            throw OriginalAssetFailure.invalidContent
        }
        let op = try beginOperation()
        defer { finishOperation(op.id) }
        return try await obtainStaticOriginalLease(
            item: item,
            isOnline: isOnline,
            kind: .view,
            doubleCopyForSave: false,
            expectedGeneration: op.generation,
            progress: progress
        )
    }

    func prepareSingleShare(
        item: TimelineItem,
        isOnline: Bool,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> OriginalAssetLease {
        guard LiveTimeline.isContentHash(item.id) else {
            throw OriginalAssetFailure.invalidContent
        }
        let op = try beginOperation()
        defer { finishOperation(op.id) }

        if item.isVideo {
            if case let .localReady(entry) = await localLibrary.verifyLocalAsset(hash: item.id, isVideo: true) {
                try ensureGeneration(op.generation)
                let origin: OriginalFileOrigin = entry.isSystemPhotosAsset ? .localLibrary : .localFolder
                if let lease = await exportL1Lease(item: item, origin: origin, prefix: "share-video") {
                    do {
                        try ensureGeneration(op.generation)
                    } catch {
                        lease.release()
                        throw error
                    }
                    return lease
                }
            }
            try ensureGeneration(op.generation)
            guard isOnline || hasCachedVideoFile(item) else {
                throw OriginalAssetFailure.computerOffline
            }
            let video = try await fetchVideoWithMappedErrors(item, progress: progress)
            do {
                try ensureGeneration(op.generation)
            } catch {
                if video.isTemporary { LiveTimeline.discardShared(video.url) }
                throw error
            }
            let tempURL = video.url
            if video.isTemporary {
                return OriginalAssetLease(
                    hash: item.id.lowercased(),
                    fileURL: tempURL,
                    origin: .sessionBypass,
                    onRelease: { LiveTimeline.discardShared(tempURL) }
                )
            }
            return OriginalAssetLease(
                hash: item.id.lowercased(),
                fileURL: tempURL,
                origin: .cacheBucket4
            )
        }

        return try await obtainStaticOriginalLease(
            item: item,
            isOnline: isOnline,
            kind: .share,
            doubleCopyForSave: false,
            expectedGeneration: op.generation,
            progress: progress
        )
    }

    func saveToGallery(
        item: TimelineItem,
        isOnline: Bool,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> SaveToGalleryOutcome {
        guard LiveTimeline.isContentHash(item.id) else {
            throw OriginalAssetFailure.invalidContent
        }
        let hash = item.id.lowercased()
        let taskId = UUID()
        let detached: Task<SaveToGalleryOutcome, Error> = try stateLock.withLock {
            guard shutdownDepth == 0 else { throw CancellationError() }
            let opId = UUID()
            let currentGen = generation
            activeOperations.insert(opId)
            let task = Task<SaveToGalleryOutcome, Error> { [self] in
                defer { finishOperation(opId) }
                do {
                    let result = try await performSingleSave(
                        item: item,
                        isOnline: isOnline,
                        expectedGeneration: currentGen,
                        progress: progress
                    )
                    removeActiveSaveTask(taskId)
                    await reclaimUnusedSessionSlotIfNeededAsync(hash: hash)
                    return result
                } catch {
                    removeActiveSaveTask(taskId)
                    await reclaimUnusedSessionSlotIfNeededAsync(hash: hash)
                    throw error
                }
            }
            operationCancels[opId] = { task.cancel() }
            activeSaveTasks[taskId] = (hash: hash, task: task)
            return task
        }
        return try await withTaskCancellationHandler {
            try await detached.value
        } onCancel: {
            // 调用方页面销毁仅停止等待 UI 更新，不取消协调器内的保存任务（除非整机断连）
        }
    }

    // MARK: - 批量保存 / 批量分享（§1.2 旁路，零冲刷桶 1–4，纳入关停排空）

    func saveBatch(
        items: [TimelineItem],
        isOnline: Bool,
        maxConcurrency: Int,
        onProgress: @escaping @Sendable (_ completed: Int, _ total: Int) -> Void
    ) async -> CoordinatorBatchSaveResult {
        guard !items.isEmpty else { return CoordinatorBatchSaveResult() }
        let op: (id: UUID, generation: UInt64)
        do {
            op = try beginOperation()
        } catch {
            return CoordinatorBatchSaveResult(saved: 0, alreadyExisted: 0, failed: items.count, firstFailure: .computerOffline)
        }

        let batchTask = Task<CoordinatorBatchSaveResult, Never> { [self] in
            defer { finishOperation(op.id) }
            let total = items.count
            let limit = max(1, min(maxConcurrency, total))
            var result = CoordinatorBatchSaveResult()
            var completed = 0

            await withTaskGroup(of: Result<SaveToGalleryOutcome, Error>.self) { group in
                var nextIndex = 0

                func enqueue(_ item: TimelineItem) {
                    group.addTask { [self] in
                        guard !Task.isCancelled else { return .failure(CancellationError()) }
                        do {
                            try ensureGeneration(op.generation)
                            let outcome = try await performBatchSingleSave(
                                item: item,
                                isOnline: isOnline,
                                expectedGeneration: op.generation
                            )
                            return .success(outcome)
                        } catch {
                            return .failure(error)
                        }
                    }
                }

                while nextIndex < limit {
                    enqueue(items[nextIndex])
                    nextIndex += 1
                }

                while let outcome = await group.next() {
                    if Task.isCancelled || (try? ensureGeneration(op.generation)) == nil {
                        group.cancelAll()
                        while await group.next() != nil {}
                        break
                    }
                    switch outcome {
                    case .success(.saved), .success(.savedPendingIndex):
                        result.saved += 1
                    case .success(.alreadyExists):
                        result.alreadyExisted += 1
                    case let .failure(err):
                        if err is CancellationError { continue }
                        result.failed += 1
                        if result.firstFailure == nil {
                            result.firstFailure = Self.mapFailure(err, forSave: true)
                        }
                    }
                    completed += 1
                    onProgress(completed, total)
                    if nextIndex < total, !Task.isCancelled {
                        enqueue(items[nextIndex])
                        nextIndex += 1
                    }
                }
            }
            return result
        }
        registerOperationCancel(op.id) { batchTask.cancel() }
        return await withTaskCancellationHandler {
            await batchTask.value
        } onCancel: {
            batchTask.cancel()
        }
    }

    func prepareBatchShare(
        items: [TimelineItem],
        isOnline: Bool,
        maxConcurrency: Int,
        onProgress: @escaping @Sendable (_ completed: Int, _ total: Int) -> Void
    ) async throws -> BatchSharePreparedPayload {
        guard !items.isEmpty else {
            return BatchSharePreparedPayload(urls: [], leases: [], sessionDirectory: nil)
        }
        let op = try beginOperation()
        let fm = FileManager.default
        let sessionDir = batchShareRoot.appendingPathComponent("batch-share-\(UUID().uuidString)", isDirectory: true)

        let shareTask = Task<BatchSharePreparedPayload, Error> { [self] in
            defer { finishOperation(op.id) }
            try ensureGeneration(op.generation)
            try fm.createDirectory(at: sessionDir, withIntermediateDirectories: true)

            struct IndexedOutcome: Sendable {
                let index: Int
                let url: URL?
                let lease: OriginalAssetLease?
                let failure: OriginalAssetFailure?
                let cancelled: Bool
            }

            let total = items.count
            let limit = max(1, min(maxConcurrency, total))
            var outcomes: [IndexedOutcome] = []
            outcomes.reserveCapacity(total)
            var completed = 0
            var cancelled = false

            await withTaskGroup(of: IndexedOutcome.self) { group in
                var nextIndex = 0

                func enqueue(index: Int, item: TimelineItem) {
                    group.addTask { [self] in
                        guard !Task.isCancelled else {
                            return IndexedOutcome(index: index, url: nil, lease: nil, failure: nil, cancelled: true)
                        }
                        do {
                            try ensureGeneration(op.generation)
                            let (url, lease) = try await prepareBatchShareItem(
                                index: index,
                                item: item,
                                sessionDir: sessionDir,
                                isOnline: isOnline,
                                expectedGeneration: op.generation
                            )
                            if Task.isCancelled || (try? ensureGeneration(op.generation)) == nil {
                                lease?.release()
                                return IndexedOutcome(index: index, url: nil, lease: nil, failure: nil, cancelled: true)
                            }
                            return IndexedOutcome(index: index, url: url, lease: lease, failure: nil, cancelled: false)
                        } catch is CancellationError {
                            return IndexedOutcome(index: index, url: nil, lease: nil, failure: nil, cancelled: true)
                        } catch {
                            return IndexedOutcome(
                                index: index,
                                url: nil,
                                lease: nil,
                                failure: Self.mapFailure(error, forSave: false),
                                cancelled: false
                            )
                        }
                    }
                }

                while nextIndex < limit {
                    enqueue(index: nextIndex, item: items[nextIndex])
                    nextIndex += 1
                }

                while let outcome = await group.next() {
                    if outcome.cancelled || Task.isCancelled || (try? ensureGeneration(op.generation)) == nil {
                        cancelled = true
                        outcome.lease?.release()
                        group.cancelAll()
                        while let leftover = await group.next() {
                            leftover.lease?.release()
                        }
                        break
                    }
                    outcomes.append(outcome)
                    completed += 1
                    onProgress(completed, total)
                    if nextIndex < total, !Task.isCancelled {
                        enqueue(index: nextIndex, item: items[nextIndex])
                        nextIndex += 1
                    }
                }
            }

            if cancelled || (try? ensureGeneration(op.generation)) == nil {
                for item in outcomes { item.lease?.release() }
                try? fm.removeItem(at: sessionDir)
                throw CancellationError()
            }

            let sorted = outcomes.sorted { $0.index < $1.index }
            let urls = sorted.compactMap(\.url)
            let leases = sorted.compactMap(\.lease)
            if urls.isEmpty {
                for lease in leases { lease.release() }
                try? fm.removeItem(at: sessionDir)
                throw sorted.compactMap(\.failure).first ?? OriginalAssetFailure.originalUnavailable
            }
            return BatchSharePreparedPayload(urls: urls, leases: leases, sessionDirectory: sessionDir)
        }

        registerOperationCancel(op.id) { shareTask.cancel() }
        return try await withTaskCancellationHandler {
            try await shareTask.value
        } onCancel: {
            shareTask.cancel()
        }
    }

    // MARK: - 观察

    @discardableResult
    func observeStateChanges(_ handler: @escaping @Sendable (Set<String>) -> Void) -> UUID {
        let token = UUID()
        stateLock.withLock { observers[token] = handler }
        return token
    }

    func removeStateObserver(_ token: UUID) {
        _ = stateLock.withLock { observers.removeValue(forKey: token) }
    }

    /// 视图端解码失败时按失败租约绑定的精准缓存代次 / 会话槽标识清除对应坏磁盘文件，绝不误伤后续安装的新好副本。
    func discardCachedOriginal(for lease: OriginalAssetLease) {
        guard let token = lease.cacheToken else { return }
        let normalized = lease.hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }
        switch token {
        case let .bucket4(key, expectedGeneration):
            _ = cache.remove(
                bucket: .originals,
                key: key,
                expectedGeneration: expectedGeneration,
                respectProtection: true
            )
        case let .sessionBypass(failedSlotId):
            let slot: SessionBypassSlot? = stateLock.withLock {
                guard let existing = sessionSlots[normalized], existing.id == failedSlotId else {
                    return nil
                }
                sessionSlots.removeValue(forKey: normalized)
                retiredSessionSlots[existing.id] = existing
                return existing
            }
            if let slot, !slot.retireForDiscard() {
                stateLock.withLock { _ = retiredSessionSlots.removeValue(forKey: slot.id) }
            }
        }
    }

    // MARK: - 内部核心流程

    private func obtainStaticOriginalLease(
        item: TimelineItem,
        isOnline: Bool,
        kind: SubscriberKind,
        doubleCopyForSave: Bool,
        expectedGeneration: UInt64,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> OriginalAssetLease {
        let hash = item.id.lowercased()
        try ensureGeneration(expectedGeneration)

        // L1：系统相册或本机授权文件夹直读
        if case let .localReady(entry) = await localLibrary.verifyLocalAsset(hash: hash, isVideo: false) {
            try ensureGeneration(expectedGeneration)
            let origin: OriginalFileOrigin = entry.isSystemPhotosAsset ? .localLibrary : .localFolder
            if let lease = await exportL1Lease(item: item, origin: origin, prefix: "l1-export") {
                do {
                    try ensureGeneration(expectedGeneration)
                } catch {
                    lease.release()
                    throw error
                }
                progress(1.0)
                return lease
            }
        }

        try ensureGeneration(expectedGeneration)

        // L2：桶 4 命中（加保护锁）
        if let lease = mintBucket4Lease(hash: hash, expectedBytes: item.bytes) {
            if (try? ensureGeneration(expectedGeneration)) == nil {
                lease.release()
                throw CancellationError()
            }
            progress(1.0)
            return lease
        }

        // 会话级超桶巨图槽命中
        if let lease = tryAcquireSessionSlotLease(hash: hash) {
            if (try? ensureGeneration(expectedGeneration)) == nil {
                lease.release()
                throw CancellationError()
            }
            progress(1.0)
            return lease
        }

        // L3：远端单行道拉取
        guard isOnline else {
            throw OriginalAssetFailure.computerOffline
        }
        try ensureFreeSpace(
            neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: doubleCopyForSave),
            forSave: doubleCopyForSave,
            preservePreviewBuckets: isOversizedStaticItem(item)
        )

        return try await joinFlight(
            hash: hash,
            item: item,
            kind: kind,
            expectedGeneration: expectedGeneration,
            progress: progress
        )
    }

    private func joinFlight(
        hash: String,
        item: TimelineItem,
        kind: SubscriberKind,
        expectedGeneration: UInt64,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> OriginalAssetLease {
        let waiter = FlightWaiter(kind: kind, onProgress: progress)
        return try await withTaskCancellationHandler {
            await flightHub.join(
                hash: hash,
                waiter: waiter,
                reuseExisting: { [self] in
                    guard (try? ensureGeneration(expectedGeneration)) != nil else { return nil }
                    return mintBucket4Lease(hash: hash, expectedBytes: item.bytes) ?? tryAcquireSessionSlotLease(hash: hash)
                },
                startDownload: { [self] in
                    await downloadVerifiedOriginal(item: item, expectedGeneration: expectedGeneration)
                }
            )
            return try await withCheckedThrowingContinuation { continuation in
                waiter.attach(continuation)
            }
        } onCancel: { [weak self] in
            waiter.cancel()
            guard let self else { return }
            Task { await self.flightHub.detach(hash: hash, waiterId: waiter.id) }
        }
    }

    private func downloadVerifiedOriginal(item: TimelineItem, expectedGeneration: UInt64) async -> Result<FlightDownloadOutcome, Error> {
        let hash = item.id.lowercased()
        let declaredBytes = max(item.bytes ?? 0, 0)
        let bucket4Limit = cache.quota.limit(for: .originals)
        let preknownOversized = (declaredBytes > 0 && declaredBytes > bucket4Limit)

        let fm = FileManager.default
        let stagingDir = preknownOversized ? shareRoot : cache.directory(for: .originals)
        try? fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let partURL = stagingDir.appendingPathComponent(".inflight-\(UUID().uuidString).part")
        try? fm.removeItem(at: partURL)

        let totalForProgress = Double(max(declaredBytes, 1))
        let guardLimit = SizeGuard(declared: declaredBytes)
        let remote = self.remote
        let hub = self.flightHub

        do {
            try ensureGeneration(expectedGeneration)
            let fetchTask = Task {
                try await remote.downloadBlob(
                    hash: hash,
                    declaredBytes: declaredBytes > 0 ? declaredBytes : nil,
                    to: partURL
                ) { bytes in
                    guardLimit.onBytes(Int64(clamping: bytes))
                    let p = min(Double(bytes) / totalForProgress, 1.0)
                    Task { await hub.broadcastProgress(hash: hash, value: p) }
                }
            }
            guardLimit.attach(fetchTask)

            let reportedHash = try await withTaskCancellationHandler {
                try await fetchTask.value
            } onCancel: {
                fetchTask.cancel()
            }

            if guardLimit.exceededAt != nil {
                try? fm.removeItem(at: partURL)
                return .failure(OriginalAssetFailure.invalidContent)
            }
            try Task.checkCancellation()
            try ensureGeneration(expectedGeneration)

            let actualSize = (try? partURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
            guard actualSize > 0 else {
                try? fm.removeItem(at: partURL)
                return .failure(OriginalAssetFailure.invalidContent)
            }
            if declaredBytes > 0, actualSize != declaredBytes {
                try? fm.removeItem(at: partURL)
                return .failure(OriginalAssetFailure.invalidContent)
            }

            guard reportedHash.lowercased() == hash else {
                try? fm.removeItem(at: partURL)
                return .failure(OriginalAssetFailure.invalidContent)
            }
            let verifiedHash = try verifyFileHash(partURL)
            guard verifiedHash.lowercased() == hash else {
                try? fm.removeItem(at: partURL)
                return .failure(OriginalAssetFailure.invalidContent)
            }

            try ensureGeneration(expectedGeneration)
            let ext = LiveTimeline.fileExtension(of: partURL, isVideo: false)
            if actualSize > bucket4Limit || preknownOversized {
                try fm.createDirectory(at: shareRoot, withIntermediateDirectories: true)
                let slotURL = shareRoot.appendingPathComponent("session-\(hash.prefix(12))-\(UUID().uuidString)").appendingPathExtension(ext)
                try? fm.removeItem(at: slotURL)
                try fm.moveItem(at: partURL, to: slotURL)
                guard let (slot, buildLease) = registerSessionSlot(hash: hash, fileURL: slotURL, expectedGeneration: expectedGeneration) else {
                    try? fm.removeItem(at: slotURL)
                    return .failure(CancellationError())
                }
                // 注意：持有 buildLease（refCount == 1）直到 finish 分发所有等待租约后才 release，
                // 若全部订阅者取消（deliveredCount == 0），releaseBuildLock 立即触发回收并删除磁盘巨图（Blocking #3）
                return .success(FlightDownloadOutcome(
                    mintLease: { slot.makeLease() },
                    releaseBuildLock: { buildLease.release() },
                    commitNotification: { [weak self] in self?.emitStateChanges([hash]) }
                ))
            }

            let cacheKey = "\(hash).\(ext)"
            cache.protect(prefix: hash)
            var buildProtectionTransferred = false
            defer {
                if !buildProtectionTransferred {
                    cache.unprotect(prefix: hash)
                }
            }
            try ensureGeneration(expectedGeneration)
            guard let destURL = cache.fileURLForExternalWrite(bucket: .originals, key: cacheKey) else {
                try? fm.removeItem(at: partURL)
                return .failure(OriginalAssetFailure.invalidContent)
            }
            if fm.fileExists(atPath: destURL.path) {
                _ = try fm.replaceItemAt(destURL, withItemAt: partURL)
            } else {
                try fm.moveItem(at: partURL, to: destURL)
            }
            guard let cacheGeneration = cache.registerExternalWriteWithGeneration(bucket: .originals, key: cacheKey) else {
                try? fm.removeItem(at: destURL)
                return .failure(OriginalAssetFailure.storageLowForView)
            }
            let cacheRef = self.cache
            buildProtectionTransferred = true
            return .success(FlightDownloadOutcome(
                mintLease: {
                    cacheRef.protect(prefix: hash)
                    return OriginalAssetLease(
                        hash: hash,
                        fileURL: destURL,
                        origin: .cacheBucket4,
                        cacheToken: .bucket4(key: cacheKey, generation: cacheGeneration)
                    ) {
                        cacheRef.unprotect(prefix: hash)
                    }
                },
                releaseBuildLock: {
                    cacheRef.unprotect(prefix: hash)
                },
                commitNotification: { [weak self] in self?.emitStateChanges([hash]) }
            ))
        } catch is CancellationError {
            try? fm.removeItem(at: partURL)
            return .failure(CancellationError())
        } catch {
            try? fm.removeItem(at: partURL)
            if guardLimit.exceededAt != nil {
                return .failure(OriginalAssetFailure.invalidContent)
            }
            return .failure(Self.mapFailure(error, forSave: false))
        }
    }

    private func performSingleSave(
        item: TimelineItem,
        isOnline: Bool,
        expectedGeneration: UInt64,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> SaveToGalleryOutcome {
        let hash = item.id.lowercased()
        try ensureGeneration(expectedGeneration)

        // L1 幂等检验（系统相册有效持有时 0 网络秒回）
        if case let .localReady(entry) = await localLibrary.verifyLocalAsset(hash: hash, isVideo: item.isVideo),
           entry.isSystemPhotosAsset {
            try ensureGeneration(expectedGeneration)
            promoteAndEvictBucket4(hash: hash)
            emitStateChanges([hash])
            return .alreadyExists
        }

        try ensureGeneration(expectedGeneration)

        // 若上次 PhotoKit 已创建资源但本地索引写盘失败：直接补写索引，绝不重复下载或重复创建相册条目
        if let pendingOutcome = media.retryPendingSavedIndex(hash: hash) {
            try ensureGeneration(expectedGeneration)
            switch pendingOutcome {
            case .saved, .alreadyExists:
                promoteAndEvictBucket4(hash: hash)
                emitStateChanges([hash])
                return pendingOutcome
            case .savedPendingIndex:
                return pendingOutcome
            }
        }

        if item.isVideo {
            guard isOnline || hasCachedVideoFile(item) || localLibrary.hasIndexedEntry(hash: hash) else {
                throw OriginalAssetFailure.computerOffline
            }
            try ensureFreeSpace(
                neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: true),
                forSave: true
            )
            let video = try await fetchVideoWithMappedErrors(item, progress: progress)
            defer {
                if video.isTemporary {
                    LiveTimeline.discardShared(video.url)
                }
            }
            try ensureGeneration(expectedGeneration)
            let outcome = try await media.saveToGallery(fileURL: video.url, isVideo: true, hash: item.id)
            if case .savedPendingIndex = outcome {
                return outcome
            }
            emitStateChanges([hash])
            return outcome
        }

        // L2 / L1 文件夹或桶 4 已有时 0 网络直接存相册；否则先检 2*bytes + 32MiB 再单行道下载
        let lease: OriginalAssetLease
        if let localLease = await existingLocalOriginal(for: item) {
            lease = localLease
            do {
                try ensureGeneration(expectedGeneration)
                try ensureFreeSpace(
                    neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: false),
                    forSave: true,
                    preservePreviewBuckets: isOversizedStaticItem(item)
                )
            } catch {
                lease.release()
                throw error
            }
        } else {
            guard isOnline else {
                throw OriginalAssetFailure.computerOffline
            }
            try ensureFreeSpace(
                neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: true),
                forSave: true,
                preservePreviewBuckets: isOversizedStaticItem(item)
            )
            lease = try await obtainStaticOriginalLeaseForSave(
                item: item,
                isOnline: isOnline,
                expectedGeneration: expectedGeneration,
                progress: progress
            )
        }

        var leaseReleased = false
        func releaseLeaseOnce() {
            guard !leaseReleased else { return }
            leaseReleased = true
            lease.release()
        }
        defer { releaseLeaseOnce() }

        try ensureGeneration(expectedGeneration)

        let outcome = try await saveStaticOrLiveAsset(
            item: item,
            stillURL: lease.fileURL,
            expectedGeneration: expectedGeneration
        )

        // Suggestion #6：必须严格先释放活跃租约（降 protect 计数），再晋升清桶，最后再 emitStateChanges！
        releaseLeaseOnce()
        try ensureGeneration(expectedGeneration)
        if case .savedPendingIndex = outcome {
            return outcome
        }
        promoteAndEvictBucket4(hash: hash)
        emitStateChanges([hash])
        return outcome
    }

    private func obtainStaticOriginalLeaseForSave(
        item: TimelineItem,
        isOnline: Bool,
        expectedGeneration: UInt64,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> OriginalAssetLease {
        guard isOnline else { throw OriginalAssetFailure.computerOffline }
        try ensureGeneration(expectedGeneration)
        return try await joinFlight(
            hash: item.id.lowercased(),
            item: item,
            kind: .persistentSave,
            expectedGeneration: expectedGeneration,
            progress: progress
        )
    }

    private func performBatchSingleSave(
        item: TimelineItem,
        isOnline: Bool,
        expectedGeneration: UInt64
    ) async throws -> SaveToGalleryOutcome {
        let hash = item.id.lowercased()
        try ensureGeneration(expectedGeneration)

        // L1 已存在且属于系统相册 -> 晋升清桶（防旧残留）并跳过
        if case let .localReady(entry) = await localLibrary.verifyLocalAsset(hash: hash, isVideo: item.isVideo),
           entry.isSystemPhotosAsset {
            try ensureGeneration(expectedGeneration)
            promoteAndEvictBucket4(hash: hash)
            emitStateChanges([hash])
            return .alreadyExists
        }

        try ensureGeneration(expectedGeneration)

        if let pendingOutcome = media.retryPendingSavedIndex(hash: hash) {
            try ensureGeneration(expectedGeneration)
            switch pendingOutcome {
            case .saved, .alreadyExists:
                promoteAndEvictBucket4(hash: hash)
                emitStateChanges([hash])
                return pendingOutcome
            case .savedPendingIndex:
                return pendingOutcome
            }
        }

        if item.isVideo {
            guard isOnline || hasCachedVideoFile(item) || localLibrary.hasIndexedEntry(hash: hash) else {
                throw OriginalAssetFailure.computerOffline
            }
            try ensureFreeSpace(
                neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: true),
                forSave: true,
                preservePreviewBuckets: true
            )
            let video = try await fetchVideoWithMappedErrors(item, progress: { _ in })
            defer {
                if video.isTemporary {
                    LiveTimeline.discardShared(video.url)
                }
            }
            try ensureGeneration(expectedGeneration)
            let outcome = try await media.saveToGallery(fileURL: video.url, isVideo: true, hash: item.id)
            if case .savedPendingIndex = outcome {
                return outcome
            }
            emitStateChanges([hash])
            return outcome
        }

        // L2 桶 4 已有或 L1 本机文件夹已有：零网络存回后先释放保护锁，再晋升清桶，再通知观察者
        if let localLease = await existingLocalOriginal(for: item) {
            var released = false
            func releaseOnce() {
                guard !released else { return }
                released = true
                localLease.release()
            }
            defer { releaseOnce() }
            try ensureGeneration(expectedGeneration)
            try ensureFreeSpace(
                neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: false),
                forSave: true,
                preservePreviewBuckets: true
            )
            let outcome = try await saveStaticOrLiveAsset(item: item, stillURL: localLease.fileURL, expectedGeneration: expectedGeneration)
            releaseOnce()
            try ensureGeneration(expectedGeneration)
            if case .savedPendingIndex = outcome {
                return outcome
            }
            promoteAndEvictBucket4(hash: hash)
            emitStateChanges([hash])
            return outcome
        }

        // 批量保存未命中旁路（§1.2）：拉入单张临时 staging，写入相册后立即删除，绝不回灌桶 4
        guard isOnline else { throw OriginalAssetFailure.computerOffline }
        try ensureFreeSpace(
            neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: true),
            forSave: true,
            preservePreviewBuckets: true
        )
        let fm = FileManager.default
        try fm.createDirectory(at: shareRoot, withIntermediateDirectories: true)
        let stagingURL = try await downloadVerifiedStagingFile(
            item: item,
            into: shareRoot,
            finalFilenameStem: "batch-save-\(UUID().uuidString)",
            expectedGeneration: expectedGeneration
        )
        defer { try? fm.removeItem(at: stagingURL) }
        try ensureGeneration(expectedGeneration)
        let outcome = try await saveStaticOrLiveAsset(item: item, stillURL: stagingURL, expectedGeneration: expectedGeneration)
        try ensureGeneration(expectedGeneration)
        if case .savedPendingIndex = outcome {
            return outcome
        }
        promoteAndEvictBucket4(hash: hash)
        emitStateChanges([hash])
        return outcome
    }

    private func prepareBatchShareItem(
        index: Int,
        item: TimelineItem,
        sessionDir: URL,
        isOnline: Bool,
        expectedGeneration: UInt64
    ) async throws -> (URL, OriginalAssetLease?) {
        let hash = item.id.lowercased()
        let stem = String(format: "%04d-%@", index, String(hash.prefix(12)))
        try ensureGeneration(expectedGeneration)

        if item.isVideo {
            if case .localReady = await localLibrary.verifyLocalAsset(hash: hash, isVideo: true) {
                try ensureGeneration(expectedGeneration)
                let dest = sessionDir.appendingPathComponent("\(stem).mp4")
                if await localLibrary.exportOriginal(hash: hash, isVideo: true, expectedBytes: item.bytes, to: dest, progress: { _ in }) {
                    try ensureGeneration(expectedGeneration)
                    return (dest, nil)
                }
            }
            try ensureGeneration(expectedGeneration)
            guard isOnline || hasCachedVideoFile(item) else {
                throw OriginalAssetFailure.computerOffline
            }
            try ensureFreeSpace(
                neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: false),
                forSave: false,
                preservePreviewBuckets: true
            )
            let video = try await fetchVideoWithMappedErrors(item, progress: { _ in })
            do {
                try ensureGeneration(expectedGeneration)
            } catch {
                if video.isTemporary { LiveTimeline.discardShared(video.url) }
                throw error
            }
            if video.isTemporary {
                let lease = OriginalAssetLease(hash: hash, fileURL: video.url, origin: .sessionBypass) {
                    LiveTimeline.discardShared(video.url)
                }
                return (video.url, lease)
            }
            return (video.url, nil)
        }

        // L1
        if case .localReady = await localLibrary.verifyLocalAsset(hash: hash, isVideo: false) {
            try ensureGeneration(expectedGeneration)
            let tmp = sessionDir.appendingPathComponent(".export-\(UUID().uuidString).part")
            if await localLibrary.exportOriginal(hash: hash, isVideo: false, expectedBytes: item.bytes, to: tmp, progress: { _ in }) {
                try ensureGeneration(expectedGeneration)
                let ext = LiveTimeline.fileExtension(of: tmp, isVideo: false)
                let finalURL = sessionDir.appendingPathComponent(stem).appendingPathExtension(ext)
                try? FileManager.default.removeItem(at: finalURL)
                try FileManager.default.moveItem(at: tmp, to: finalURL)
                return (finalURL, nil)
            }
            try? FileManager.default.removeItem(at: tmp)
        }

        try ensureGeneration(expectedGeneration)

        // L2 桶 4：直接持受保护租约共享，无需额外拷贝也不易被逐出
        if let lease = mintBucket4Lease(hash: hash, expectedBytes: item.bytes) {
            if (try? ensureGeneration(expectedGeneration)) == nil {
                lease.release()
                throw CancellationError()
            }
            return (lease.fileURL, lease)
        }

        // 批量分享会话临时目录旁路（§1.2）：拉入 sessionDir，绝不写桶 4
        guard isOnline else {
            throw OriginalAssetFailure.computerOffline
        }
        try ensureFreeSpace(
            neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: false),
            forSave: false,
            preservePreviewBuckets: true
        )
        let url = try await downloadVerifiedStagingFile(
            item: item,
            into: sessionDir,
            finalFilenameStem: stem,
            expectedGeneration: expectedGeneration
        )
        return (url, nil)
    }

    private func saveStaticOrLiveAsset(
        item: TimelineItem,
        stillURL: URL,
        expectedGeneration: UInt64
    ) async throws -> SaveToGalleryOutcome {
        try Task.checkCancellation()
        try ensureGeneration(expectedGeneration)
        if item.isLivePhoto {
            let clipURL: URL?
            do {
                clipURL = try await fetchMotionClip(item)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                try ensureGeneration(expectedGeneration)
                clipURL = nil
            }
            if let clipURL {
                defer { LiveTimeline.discardShared(clipURL) }
                try Task.checkCancellation()
                try ensureGeneration(expectedGeneration)
                return try await media.saveLivePhotoToGallery(
                    stillImageURL: stillURL,
                    pairedVideoURL: clipURL,
                    hash: item.id
                )
            }
        }
        try Task.checkCancellation()
        try ensureGeneration(expectedGeneration)
        return try await media.saveToGallery(fileURL: stillURL, isVideo: false, hash: item.id)
    }

    private func downloadVerifiedStagingFile(
        item: TimelineItem,
        into directory: URL,
        finalFilenameStem: String,
        expectedGeneration: UInt64
    ) async throws -> URL {
        let hash = item.id.lowercased()
        let declaredBytes = max(item.bytes ?? 0, 0)
        let fm = FileManager.default
        try ensureGeneration(expectedGeneration)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let partURL = directory.appendingPathComponent(".inflight-\(UUID().uuidString).part")
        try? fm.removeItem(at: partURL)
        let guardLimit = SizeGuard(declared: declaredBytes)
        let remote = self.remote

        do {
            let fetchTask = Task {
                try await remote.downloadBlob(
                    hash: hash,
                    declaredBytes: declaredBytes > 0 ? declaredBytes : nil,
                    to: partURL
                ) { bytes in
                    guardLimit.onBytes(Int64(clamping: bytes))
                }
            }
            guardLimit.attach(fetchTask)

            let reportedHash = try await withTaskCancellationHandler {
                try await fetchTask.value
            } onCancel: {
                fetchTask.cancel()
            }

            if guardLimit.exceededAt != nil {
                try? fm.removeItem(at: partURL)
                throw OriginalAssetFailure.invalidContent
            }
            try Task.checkCancellation()
            try ensureGeneration(expectedGeneration)

            let actualSize = (try? partURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
            guard actualSize > 0 else {
                try? fm.removeItem(at: partURL)
                throw OriginalAssetFailure.invalidContent
            }
            if declaredBytes > 0, actualSize != declaredBytes {
                try? fm.removeItem(at: partURL)
                throw OriginalAssetFailure.invalidContent
            }
            guard reportedHash.lowercased() == hash,
                  try verifyFileHash(partURL).lowercased() == hash else {
                try? fm.removeItem(at: partURL)
                throw OriginalAssetFailure.invalidContent
            }
            try ensureGeneration(expectedGeneration)
            let ext = LiveTimeline.fileExtension(of: partURL, isVideo: false)
            let finalURL = directory.appendingPathComponent(finalFilenameStem).appendingPathExtension(ext)
            try? fm.removeItem(at: finalURL)
            try fm.moveItem(at: partURL, to: finalURL)
            return finalURL
        } catch {
            try? fm.removeItem(at: partURL)
            if guardLimit.exceededAt != nil {
                throw OriginalAssetFailure.invalidContent
            }
            if error is CancellationError {
                throw CancellationError()
            }
            throw Self.mapFailure(error, forSave: false)
        }
    }

    /// 晋升即清桶（§3.1）：写相册成功且当前相册权限可读（`.full`/`.limited`）时清桶 4 重复副本；
    /// iOS `.addOnly` 不可读回时保留桶 4 副本。
    private func promoteAndEvictBucket4(hash: String) {
        guard localLibrary.canReadBackFromGallery else { return }
        _ = cache.removeEntries(bucket: .originals, matchingPrefix: "\(hash.lowercased()).", respectProtection: true)
    }

    private func exportL1Lease(
        item: TimelineItem,
        origin: OriginalFileOrigin,
        prefix: String
    ) async -> OriginalAssetLease? {
        let hash = item.id.lowercased()
        let fm = FileManager.default
        try? fm.createDirectory(at: shareRoot, withIntermediateDirectories: true)
        let raw = shareRoot.appendingPathComponent("\(prefix)-\(UUID().uuidString).part")
        let expected = (item.bytes ?? 0) > 0 ? item.bytes : nil
        let copied = await localLibrary.exportOriginal(hash: hash, isVideo: item.isVideo, expectedBytes: expected, to: raw) { _ in }
        guard copied, !Task.isCancelled else {
            try? fm.removeItem(at: raw)
            return nil
        }
        let ext = LiveTimeline.fileExtension(of: raw, isVideo: item.isVideo)
        let named = shareRoot.appendingPathComponent("\(prefix)-\(UUID().uuidString)").appendingPathExtension(ext)
        try? fm.removeItem(at: named)
        guard (try? fm.moveItem(at: raw, to: named)) != nil else {
            try? fm.removeItem(at: raw)
            return nil
        }
        return OriginalAssetLease(hash: hash, fileURL: named, origin: origin) {
            try? FileManager.default.removeItem(at: named)
        }
    }

    private func existingBucket4File(hash: String, expectedBytes: Int64?) -> (key: String, url: URL, generation: UInt64)? {
        guard let hit = cache.existingVersionedFileURL(bucket: .originals, matchingPrefix: "\(hash).") else {
            return nil
        }
        if let expected = expectedBytes, expected > 0 {
            let actual = (try? hit.url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
            if actual != expected {
                _ = cache.remove(
                    bucket: .originals,
                    key: hit.key,
                    expectedGeneration: hit.generation,
                    respectProtection: true
                )
                return nil
            }
        }
        return hit
    }

    private func mintBucket4Lease(hash: String, expectedBytes: Int64?) -> OriginalAssetLease? {
        cache.protect(prefix: hash)
        guard let hit = existingBucket4File(hash: hash, expectedBytes: expectedBytes) else {
            cache.unprotect(prefix: hash)
            return nil
        }
        return OriginalAssetLease(
            hash: hash,
            fileURL: hit.url,
            origin: .cacheBucket4,
            cacheToken: .bucket4(key: hit.key, generation: hit.generation)
        ) { [cache] in
            cache.unprotect(prefix: hash)
        }
    }

    private func activeSessionSlot(hash: String) -> SessionBypassSlot? {
        stateLock.withLock { sessionSlots[hash] }
    }

    private func tryAcquireSessionSlotLease(hash: String) -> OriginalAssetLease? {
        let slot = stateLock.withLock { sessionSlots[hash] }
        return slot?.makeLease()
    }

    private func registerSessionSlot(
        hash: String,
        fileURL: URL,
        expectedGeneration: UInt64
    ) -> (slot: SessionBypassSlot, buildLease: OriginalAssetLease)? {
        let slotId = UUID()
        let candidate = SessionBypassSlot(id: slotId, hash: hash, fileURL: fileURL) { [weak self] in
            self?.stateLock.withLock {
                if self?.sessionSlots[hash]?.id == slotId {
                    self?.sessionSlots.removeValue(forKey: hash)
                }
                _ = self?.retiredSessionSlots.removeValue(forKey: slotId)
            }
        }
        enum Decision {
            case rejected
            case reused(slot: SessionBypassSlot, lease: OriginalAssetLease)
            case registered(slot: SessionBypassSlot, lease: OriginalAssetLease, previous: SessionBypassSlot?)
        }
        let fm = FileManager.default
        let decision: Decision = stateLock.withLock {
            guard shutdownDepth == 0, generation == expectedGeneration else {
                return .rejected
            }
            if let existing = sessionSlots[hash],
               existing.hasActiveLeases(),
               fm.fileExists(atPath: existing.fileURL.path),
               let reusedLease = existing.makeLease() {
                return .reused(slot: existing, lease: reusedLease)
            }
            guard let buildLease = candidate.makeLease() else {
                return .rejected
            }
            let old = sessionSlots[hash]
            if let old {
                retiredSessionSlots[old.id] = old
            }
            sessionSlots[hash] = candidate
            return .registered(slot: candidate, lease: buildLease, previous: old)
        }
        switch decision {
        case .rejected:
            candidate.invalidateIfUnused()
            return nil
        case let .reused(slot, lease):
            if slot.fileURL != fileURL {
                try? fm.removeItem(at: fileURL)
            }
            return (slot, lease)
        case let .registered(slot, lease, previous):
            if let previous, !previous.retireForDiscard() {
                stateLock.withLock { _ = retiredSessionSlots.removeValue(forKey: previous.id) }
            }
            return (slot, lease)
        }
    }

    /// 后台保存任务退出时复核超桶巨图槽：若无活跃租约、且无其他在途保存/下载任务，则回收无人引用的巨图文件（Blocking #3）。
    private func reclaimUnusedSessionSlotIfNeededAsync(hash: String) async {
        let normalized = hash.lowercased()
        let hasCandidate: Bool = stateLock.withLock {
            guard let slot = sessionSlots[normalized], !slot.hasActiveLeases() else { return false }
            return !activeSaveTasks.values.contains { $0.hash == normalized }
        }
        guard hasCandidate else { return }
        guard await !flightHub.hasActiveFlight(hash: normalized) else { return }
        let orphan: SessionBypassSlot? = stateLock.withLock {
            guard let slot = sessionSlots[normalized],
                  !slot.hasActiveLeases(),
                  !activeSaveTasks.values.contains(where: { $0.hash == normalized })
            else { return nil }
            sessionSlots.removeValue(forKey: normalized)
            return slot
        }
        orphan?.invalidateIfUnused()
    }

    private func hasCachedVideoFile(_ item: TimelineItem) -> Bool {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: LiveTimeline.videoCacheDir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.contains { url in
            guard url.lastPathComponent.hasPrefix(item.id), url.pathExtension != "part" else { return false }
            guard let want = item.bytes, want > 0 else { return true }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
            return size == want
        }
    }

    private func fetchVideoWithMappedErrors(_ item: TimelineItem, progress: @escaping @Sendable (Double) -> Void) async throws -> FetchedVideoFile {
        do {
            return try await fetchVideoOriginal(item, progress)
        } catch let failure as OriginalAssetFailure {
            throw failure
        } catch let tlFailure as LiveTimeline.Failure {
            switch tlFailure {
            case .notPaired: throw OriginalAssetFailure.computerOffline
            case .noRoom: throw OriginalAssetFailure.storageLowForSave
            default: throw OriginalAssetFailure.invalidContent
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let rejection as ProtoRejection {
            throw rejection.error?.reasonKind == .notFound
                ? OriginalAssetFailure.originalUnavailable
                : OriginalAssetFailure.networkFailed(rejection.error?.code ?? rejection.method)
        } catch {
            throw OriginalAssetFailure.networkFailed(String(describing: error))
        }
    }

    private func removeActiveSaveTask(_ id: UUID) {
        stateLock.withLock { _ = activeSaveTasks.removeValue(forKey: id) }
    }

    private func emitStateChanges(_ hashes: Set<String>) {
        let list = stateLock.withLock { Array(observers.values) }
        for handler in list {
            handler(hashes)
        }
    }

    private static func mapFailure(_ error: Error, forSave: Bool) -> OriginalAssetFailure {
        if let f = error as? OriginalAssetFailure { return f }
        if let tl = error as? LiveTimeline.Failure {
            switch tl {
            case .notPaired: return .computerOffline
            case .noRoom: return forSave ? .storageLowForSave : .storageLowForView
            default: return .invalidContent
            }
        }
        return .networkFailed(String(describing: error))
    }
}
