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
/// 「晋升即清桶」、极低空间余量预检、离线感知与 `NotFound` 护栏。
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
        private(set) var isCancelled = false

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
                if isCancelled {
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
                guard !isCancelled else { return nil }
                isCancelled = true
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
                if isCancelled {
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
        let mintLease: @Sendable () -> OriginalAssetLease
        let releaseBuildLock: @Sendable () -> Void
    }

    private actor FlightHub {
        struct Entry {
            var task: Task<Void, Never>?
            var waiters: [UUID: FlightWaiter] = [:]
            var latestProgress: Double = 0
        }

        private var flights: [String: Entry] = [:]
        private var runningTasks: [String: Task<Void, Never>] = [:]
        private var subscriberWaiters: [String: [(target: Int, cont: CheckedContinuation<Void, Never>)]] = [:]

        func join(
            hash: String,
            waiter: FlightWaiter,
            startDownload: @escaping @Sendable () async -> Result<FlightDownloadOutcome, Error>
        ) {
            guard !waiter.isCancelled else {
                waiter.resolve(with: .failure(CancellationError()))
                return
            }
            var entry = flights[hash] ?? Entry()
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
                entry.task = task
                runningTasks[hash] = task
            }
            flights[hash] = entry
            notifySubscriberWaiters(hash: hash, count: entry.waiters.count)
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

        func cancelAll() {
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
        }

        func awaitDrain(hash: String) async {
            while let task = runningTasks[hash] {
                await task.value
            }
        }

        private func finish(hash: String, runId: UUID, result: Result<FlightDownloadOutcome, Error>) {
            _ = runId
            runningTasks.removeValue(forKey: hash)
            guard let entry = flights.removeValue(forKey: hash) else {
                if case let .success(outcome) = result {
                    outcome.releaseBuildLock()
                }
                return
            }
            switch result {
            case let .success(outcome):
                for waiter in entry.waiters.values {
                    if waiter.isCancelled {
                        waiter.resolve(with: .failure(CancellationError()))
                    } else {
                        waiter.resolve(with: .success(outcome.mintLease()))
                    }
                }
                outcome.releaseBuildLock()
            case let .failure(error):
                for waiter in entry.waiters.values {
                    waiter.resolve(with: .failure(error))
                }
            }
        }
    }

    private final class SessionBypassSlot: @unchecked Sendable {
        let hash: String
        let fileURL: URL
        private let onEvicted: @Sendable () -> Void
        private let lock = NSLock()
        private var refCount = 0
        private var cleaned = false

        init(hash: String, fileURL: URL, onEvicted: @escaping @Sendable () -> Void) {
            self.hash = hash
            self.fileURL = fileURL
            self.onEvicted = onEvicted
        }

        func makeLease() -> OriginalAssetLease {
            lock.withLock { refCount += 1 }
            return OriginalAssetLease(hash: hash, fileURL: fileURL, origin: .sessionBypass) { [weak self] in
                self?.releaseOne()
            }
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

        func forceInvalidate() {
            let shouldRemove: Bool = lock.withLock {
                guard !cleaned else { return false }
                cleaned = true
                return true
            }
            if shouldRemove {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    private let localLibrary: any LocalLibraryPort
    private let cache: ThreeBucketCache
    private let remote: any RemoteBlobPort
    private let media: MediaLibrary
    private let fetchMotionClip: @Sendable (TimelineItem) async throws -> URL?
    private let fetchVideoOriginal: @Sendable (TimelineItem, @escaping @Sendable (Double) -> Void) async throws -> URL
    private let freeBytes: @Sendable () -> Int64?
    private let shareRoot: URL
    private let batchShareRoot: URL
    private let verifyFileHash: @Sendable (URL) throws -> String
    private let logger: CoreLogger

    private let flightHub = FlightHub()
    private let stateLock = NSLock()
    private var observers: [UUID: @Sendable (Set<String>) -> Void] = [:]
    private var sessionSlots: [String: SessionBypassSlot] = [:]
    private var activeSaveTasks: [UUID: Task<SaveToGalleryOutcome, Error>] = [:]
    private var localObserverToken: UUID?

    init(
        localLibrary: any LocalLibraryPort,
        cache: ThreeBucketCache,
        remote: any RemoteBlobPort,
        media: MediaLibrary,
        fetchMotionClip: @escaping @Sendable (TimelineItem) async throws -> URL?,
        fetchVideoOriginal: @escaping @Sendable (TimelineItem, @escaping @Sendable (Double) -> Void) async throws -> URL,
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

    // MARK: - 空间余量预检（§4.3）

    static func requiredFreeBytes(for itemBytes: Int64?, doubleCopyForSave: Bool) -> Int64 {
        let size = max(itemBytes ?? 0, 0)
        return (doubleCopyForSave ? size * 2 : size) + storageHeadroomBytes
    }

    private func ensureFreeSpace(neededBytes: Int64, forSave: Bool) throws {
        guard let currentFree = freeBytes() else { return }
        if currentFree >= neededBytes { return }
        let deficit = neededBytes - currentFree
        let reclaimed = cache.evictForLowSpace(targetReclaimBytes: deficit)
        let afterFree = max(freeBytes() ?? 0, currentFree + reclaimed)
        guard afterFree >= neededBytes else {
            throw forSave ? OriginalAssetFailure.storageLowForSave : OriginalAssetFailure.storageLowForView
        }
    }

    // MARK: - 第 3 层纯状态投影（L1 -> L2）

    func initialState(for item: TimelineItem) -> PageAssetState {
        let hash = item.id.lowercased()
        let inGallery = localLibrary.hasSystemGalleryEntry(hash: hash)
        if !item.isVideo {
            if !inGallery, let (_, url) = existingBucket4File(hash: hash, expectedBytes: item.bytes) {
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
        let hash = item.id.lowercased()
        let liveness = await localLibrary.verifyLocalAsset(hash: hash, isVideo: item.isVideo)

        if item.isVideo {
            let inGallery: Bool = {
                if case let .localReady(entry) = liveness { return entry.isSystemPhotosAsset }
                return false
            }()
            return (
                PageAssetState(
                    hash: item.id,
                    inSystemGallery: inGallery,
                    displaySource: .preview1440,
                    loadPhase: .idle,
                    localFileURL: nil,
                    declaredBytes: item.bytes,
                    isVideo: true
                ),
                nil
            )
        }

        // L1：本机相册或本机文件夹原图已验活就绪（含 isMine == false 存回项）
        if case let .localReady(entry) = liveness {
            if let lease = await exportL1Lease(item: item, prefix: "local-view") {
                return (
                    PageAssetState(
                        hash: item.id,
                        inSystemGallery: entry.isSystemPhotosAsset,
                        displaySource: .original(.localLibrary),
                        loadPhase: .ready(.localLibrary),
                        localFileURL: lease.fileURL,
                        declaredBytes: item.bytes,
                        isVideo: false
                    ),
                    lease
                )
            }
        }

        // L2：桶 4（originals）受保护命中（inSystemGallery 保持 false，以精确反映「相册无但缓存有」）
        if let lease = mintBucket4Lease(hash: hash, expectedBytes: item.bytes) {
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
        if let lease = activeSessionSlot(hash: hash)?.makeLease() {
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

        // Row 3 / 4：退回 1440 预览底图并露出「查看原图」
        return (
            PageAssetState(
                hash: item.id,
                inSystemGallery: false,
                displaySource: .preview1440,
                loadPhase: .idle,
                localFileURL: nil,
                declaredBytes: item.bytes,
                isVideo: false
            ),
            nil
        )
    }

    /// 供 `LivePhotoPlaybackModel` 只读复用 L1/L2 已就绪静态原图，严禁触发 L3 远端下载（INV-9）。
    func existingLocalOriginal(for item: TimelineItem) async -> OriginalAssetLease? {
        guard !item.isVideo else { return nil }
        let hash = item.id.lowercased()
        if case .localReady = await localLibrary.verifyLocalAsset(hash: hash, isVideo: false),
           let lease = await exportL1Lease(item: item, prefix: "live-still") {
            return lease
        }
        if let lease = mintBucket4Lease(hash: hash, expectedBytes: item.bytes) {
            return lease
        }
        if let lease = activeSessionSlot(hash: hash)?.makeLease() {
            return lease
        }
        return nil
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
        return try await obtainStaticOriginalLease(
            item: item,
            isOnline: isOnline,
            kind: .view,
            doubleCopyForSave: false,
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
        if item.isVideo {
            if case .localReady = await localLibrary.verifyLocalAsset(hash: item.id, isVideo: true),
               let lease = await exportL1Lease(item: item, prefix: "share-video") {
                return lease
            }
            guard isOnline || hasCachedVideoFile(item) else {
                throw OriginalAssetFailure.computerOffline
            }
            let url = try await fetchVideoWithMappedErrors(item, progress: progress)
            return OriginalAssetLease(hash: item.id.lowercased(), fileURL: url, origin: .cacheBucket4)
        }

        return try await obtainStaticOriginalLease(
            item: item,
            isOnline: isOnline,
            kind: .share,
            doubleCopyForSave: false,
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
        // 单张「保存回本地」挂载于协调器生命周期，切出详情页后仍继续完成写相册与晋升清桶（§3.1）。
        let taskId = UUID()
        let detached = Task<SaveToGalleryOutcome, Error> { [self] in
            defer { removeActiveSaveTask(taskId) }
            return try await performSingleSave(item: item, isOnline: isOnline, progress: progress)
        }
        recordActiveSaveTask(taskId, task: detached)
        return try await withTaskCancellationHandler {
            try await detached.value
        } onCancel: {
            // 调用方页面销毁仅停止等待 UI 更新，不取消协调器内的保存任务
        }
    }

    // MARK: - 批量保存 / 批量分享（§1.2 旁路，零冲刷桶 1–4）

    func saveBatch(
        items: [TimelineItem],
        isOnline: Bool,
        maxConcurrency: Int,
        onProgress: @escaping @Sendable (_ completed: Int, _ total: Int) -> Void
    ) async -> CoordinatorBatchSaveResult {
        guard !items.isEmpty else { return CoordinatorBatchSaveResult() }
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
                        let outcome = try await performBatchSingleSave(item: item, isOnline: isOnline)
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
                if Task.isCancelled {
                    group.cancelAll()
                    while await group.next() != nil {}
                    return
                }
                switch outcome {
                case .success(.saved):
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

    func prepareBatchShare(
        items: [TimelineItem],
        isOnline: Bool,
        maxConcurrency: Int,
        onProgress: @escaping @Sendable (_ completed: Int, _ total: Int) -> Void
    ) async throws -> BatchSharePreparedPayload {
        guard !items.isEmpty else {
            return BatchSharePreparedPayload(urls: [], leases: [], sessionDirectory: nil)
        }
        let fm = FileManager.default
        let sessionDir = batchShareRoot.appendingPathComponent("batch-share-\(UUID().uuidString)", isDirectory: true)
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
                        let (url, lease) = try await prepareBatchShareItem(
                            index: index,
                            item: item,
                            sessionDir: sessionDir,
                            isOnline: isOnline
                        )
                        if Task.isCancelled {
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
                if outcome.cancelled || Task.isCancelled {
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

        if cancelled {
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

    // MARK: - 观察与断开

    @discardableResult
    func observeStateChanges(_ handler: @escaping @Sendable (Set<String>) -> Void) -> UUID {
        let token = UUID()
        stateLock.withLock { observers[token] = handler }
        return token
    }

    func removeStateObserver(_ token: UUID) {
        stateLock.withLock { observers.removeValue(forKey: token) }
    }

    func cancelAllForDisconnect() {
        let (saves, slots) = stateLock.withLock { () -> ([Task<SaveToGalleryOutcome, Error>], [SessionBypassSlot]) in
            let s = Array(activeSaveTasks.values)
            activeSaveTasks.removeAll()
            let sl = Array(sessionSlots.values)
            sessionSlots.removeAll()
            return (s, sl)
        }
        for save in saves { save.cancel() }
        for slot in slots { slot.forceInvalidate() }
        Task { await flightHub.cancelAll() }
        emitStateChanges([])
    }

    func awaitFlightCleanup(hash: String) async {
        await flightHub.awaitDrain(hash: hash.lowercased())
    }

    func waitForSubscribers(hash: String, atLeast count: Int) async {
        await flightHub.waitForSubscribers(hash: hash.lowercased(), atLeast: count)
    }

    // MARK: - 内部核心流程

    private func obtainStaticOriginalLease(
        item: TimelineItem,
        isOnline: Bool,
        kind: SubscriberKind,
        doubleCopyForSave: Bool,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> OriginalAssetLease {
        let hash = item.id.lowercased()

        // L1：本机相册或本机文件夹直读
        if case .localReady = await localLibrary.verifyLocalAsset(hash: hash, isVideo: false),
           let lease = await exportL1Lease(item: item, prefix: "l1-export") {
            progress(1.0)
            return lease
        }

        // L2：桶 4 命中（加保护锁）
        if let lease = mintBucket4Lease(hash: hash, expectedBytes: item.bytes) {
            progress(1.0)
            return lease
        }

        // 会话级超桶巨图槽命中
        if let lease = activeSessionSlot(hash: hash)?.makeLease() {
            progress(1.0)
            return lease
        }

        // L3：远端单行道拉取
        guard isOnline else {
            throw OriginalAssetFailure.computerOffline
        }
        try ensureFreeSpace(
            neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: doubleCopyForSave),
            forSave: doubleCopyForSave
        )

        return try await joinFlight(hash: hash, item: item, kind: kind, progress: progress)
    }

    private func joinFlight(
        hash: String,
        item: TimelineItem,
        kind: SubscriberKind,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> OriginalAssetLease {
        let waiter = FlightWaiter(kind: kind, onProgress: progress)
        return try await withTaskCancellationHandler {
            await flightHub.join(hash: hash, waiter: waiter) { [self] in
                await downloadVerifiedOriginal(item: item)
            }
            return try await withCheckedThrowingContinuation { continuation in
                waiter.attach(continuation)
            }
        } onCancel: { [weak self] in
            waiter.cancel()
            guard let self else { return }
            Task { await self.flightHub.detach(hash: hash, waiterId: waiter.id) }
        }
    }

    private func downloadVerifiedOriginal(item: TimelineItem) async -> Result<FlightDownloadOutcome, Error> {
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

            let ext = LiveTimeline.fileExtension(of: partURL, isVideo: false)
            if actualSize > bucket4Limit || preknownOversized {
                try fm.createDirectory(at: shareRoot, withIntermediateDirectories: true)
                let slotURL = shareRoot.appendingPathComponent("session-\(hash.prefix(12))-\(UUID().uuidString)").appendingPathExtension(ext)
                try? fm.removeItem(at: slotURL)
                try fm.moveItem(at: partURL, to: slotURL)
                let slot = registerSessionSlot(hash: hash, fileURL: slotURL)
                emitStateChanges([hash])
                return .success(FlightDownloadOutcome(
                    mintLease: { slot.makeLease() },
                    releaseBuildLock: {}
                ))
            }

            let cacheKey = "\(hash).\(ext)"
            cache.protect(prefix: hash)
            guard let destURL = cache.fileURLForExternalWrite(bucket: .originals, key: cacheKey) else {
                cache.unprotect(prefix: hash)
                try? fm.removeItem(at: partURL)
                return .failure(OriginalAssetFailure.invalidContent)
            }
            if fm.fileExists(atPath: destURL.path) {
                _ = try fm.replaceItemAt(destURL, withItemAt: partURL)
            } else {
                try fm.moveItem(at: partURL, to: destURL)
            }
            guard cache.registerExternalWrite(bucket: .originals, key: cacheKey) else {
                cache.unprotect(prefix: hash)
                try? fm.removeItem(at: destURL)
                return .failure(OriginalAssetFailure.storageLowForView)
            }
            emitStateChanges([hash])
            let cacheRef = self.cache
            return .success(FlightDownloadOutcome(
                mintLease: {
                    cacheRef.protect(prefix: hash)
                    return OriginalAssetLease(hash: hash, fileURL: destURL, origin: .cacheBucket4) {
                        cacheRef.unprotect(prefix: hash)
                    }
                },
                releaseBuildLock: {
                    cacheRef.unprotect(prefix: hash)
                }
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
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> SaveToGalleryOutcome {
        let hash = item.id.lowercased()

        // L1 幂等检验（系统相册有效持有时 0 网络秒回）
        if case let .localReady(entry) = await localLibrary.verifyLocalAsset(hash: hash, isVideo: item.isVideo),
           entry.isSystemPhotosAsset {
            promoteAndEvictBucket4(hash: hash)
            return .alreadyExists
        }

        if item.isVideo {
            guard isOnline || hasCachedVideoFile(item) || localLibrary.hasIndexedEntry(hash: hash) else {
                throw OriginalAssetFailure.computerOffline
            }
            try ensureFreeSpace(
                neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: true),
                forSave: true
            )
            let url = try await fetchVideoWithMappedErrors(item, progress: progress)
            let outcome = try await media.saveToGallery(fileURL: url, isVideo: true, hash: item.id)
            emitStateChanges([hash])
            return outcome
        }

        // L2 / L1 文件夹或桶 4 已有时 0 网络直接存相册；否则先检 2*bytes + 32MiB 再单行道下载
        let lease: OriginalAssetLease
        if let localLease = await existingLocalOriginal(for: item) {
            lease = localLease
            try ensureFreeSpace(
                neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: false),
                forSave: true
            )
        } else {
            guard isOnline else {
                throw OriginalAssetFailure.computerOffline
            }
            try ensureFreeSpace(
                neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: true),
                forSave: true
            )
            // 使用 persistentSave，保证查看取消时单张保存仍完成；注意 mint 出来的保护锁随 lease 释放
            lease = try await obtainStaticOriginalLeaseForSave(item: item, isOnline: isOnline, progress: progress)
        }

        // 上文 downloadVerifiedOriginal 对首个成功桶 4 入口持有一把构建保护锁：由于上面 obtainStaticOriginalLease* 已分发租约，
        // 若由桶 4 下载刚完成（在 releaseFlightConstructionLockIfNeeded 前），我们在 Bucket4 下只在 download 完成后由 wrap 处理。
        defer { lease.release() }

        let outcome: SaveToGalleryOutcome
        if item.isLivePhoto, let clipURL = try? await fetchMotionClip(item) {
            defer { LiveTimeline.discardShared(clipURL) }
            outcome = try await media.saveLivePhotoToGallery(
                stillImageURL: lease.fileURL,
                pairedVideoURL: clipURL,
                hash: item.id
            )
        } else {
            outcome = try await media.saveToGallery(fileURL: lease.fileURL, isVideo: false, hash: item.id)
        }

        promoteAndEvictBucket4(hash: hash)
        emitStateChanges([hash])
        return outcome
    }

    private func obtainStaticOriginalLeaseForSave(
        item: TimelineItem,
        isOnline: Bool,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> OriginalAssetLease {
        guard isOnline else { throw OriginalAssetFailure.computerOffline }
        return try await joinFlight(
            hash: item.id.lowercased(),
            item: item,
            kind: .persistentSave,
            progress: progress
        )
    }

    private func performBatchSingleSave(item: TimelineItem, isOnline: Bool) async throws -> SaveToGalleryOutcome {
        let hash = item.id.lowercased()

        // L1 已存在且属于系统相册 -> 晋升清桶（防旧残留）并跳过
        if case let .localReady(entry) = await localLibrary.verifyLocalAsset(hash: hash, isVideo: item.isVideo),
           entry.isSystemPhotosAsset {
            promoteAndEvictBucket4(hash: hash)
            return .alreadyExists
        }

        if item.isVideo {
            guard isOnline || hasCachedVideoFile(item) || localLibrary.hasIndexedEntry(hash: hash) else {
                throw OriginalAssetFailure.computerOffline
            }
            try ensureFreeSpace(
                neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: true),
                forSave: true
            )
            let url = try await fetchVideoWithMappedErrors(item, progress: { _ in })
            let outcome = try await media.saveToGallery(fileURL: url, isVideo: true, hash: item.id)
            emitStateChanges([hash])
            return outcome
        }

        // L2 桶 4 已有或 L1 本机文件夹已有：零网络存回后释放保护锁并晋升清桶
        if let localLease = await existingLocalOriginal(for: item) {
            defer { localLease.release() }
            try ensureFreeSpace(
                neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: false),
                forSave: true
            )
            let outcome = try await saveStaticOrLiveAsset(item: item, stillURL: localLease.fileURL)
            promoteAndEvictBucket4(hash: hash)
            emitStateChanges([hash])
            return outcome
        }

        // 批量保存未命中旁路（§1.2）：拉入单张临时 staging，写入相册后立即删除，绝不回灌桶 4
        guard isOnline else { throw OriginalAssetFailure.computerOffline }
        try ensureFreeSpace(
            neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: true),
            forSave: true
        )
        let fm = FileManager.default
        try fm.createDirectory(at: shareRoot, withIntermediateDirectories: true)
        let stagingURL = try await downloadVerifiedStagingFile(
            item: item,
            into: shareRoot,
            finalFilenameStem: "batch-save-\(UUID().uuidString)"
        )
        defer { try? fm.removeItem(at: stagingURL) }
        let outcome = try await saveStaticOrLiveAsset(item: item, stillURL: stagingURL)
        promoteAndEvictBucket4(hash: hash)
        emitStateChanges([hash])
        return outcome
    }

    private func prepareBatchShareItem(
        index: Int,
        item: TimelineItem,
        sessionDir: URL,
        isOnline: Bool
    ) async throws -> (URL, OriginalAssetLease?) {
        let hash = item.id.lowercased()
        let stem = String(format: "%04d-%@", index, String(hash.prefix(12)))

        if item.isVideo {
            if case .localReady = await localLibrary.verifyLocalAsset(hash: hash, isVideo: true) {
                let dest = sessionDir.appendingPathComponent("\(stem).mp4")
                if await localLibrary.exportOriginal(hash: hash, isVideo: true, expectedBytes: item.bytes, to: dest, progress: { _ in }) {
                    return (dest, nil)
                }
            }
            guard isOnline || hasCachedVideoFile(item) else {
                throw OriginalAssetFailure.computerOffline
            }
            try ensureFreeSpace(
                neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: false),
                forSave: false
            )
            let url = try await fetchVideoWithMappedErrors(item, progress: { _ in })
            return (url, nil)
        }

        // L1
        if case .localReady = await localLibrary.verifyLocalAsset(hash: hash, isVideo: false) {
            let tmp = sessionDir.appendingPathComponent(".export-\(UUID().uuidString).part")
            if await localLibrary.exportOriginal(hash: hash, isVideo: false, expectedBytes: item.bytes, to: tmp, progress: { _ in }) {
                let ext = LiveTimeline.fileExtension(of: tmp, isVideo: false)
                let finalURL = sessionDir.appendingPathComponent(stem).appendingPathExtension(ext)
                try? FileManager.default.removeItem(at: finalURL)
                try FileManager.default.moveItem(at: tmp, to: finalURL)
                return (finalURL, nil)
            }
            try? FileManager.default.removeItem(at: tmp)
        }

        // L2 桶 4：直接持受保护租约共享，无需额外拷贝也不易被逐出
        if let lease = mintBucket4Lease(hash: hash, expectedBytes: item.bytes) {
            return (lease.fileURL, lease)
        }

        // 批量分享会话临时目录旁路（§1.2）：拉入 sessionDir，绝不写桶 4
        guard isOnline else {
            throw OriginalAssetFailure.computerOffline
        }
        try ensureFreeSpace(
            neededBytes: Self.requiredFreeBytes(for: item.bytes, doubleCopyForSave: false),
            forSave: false
        )
        let url = try await downloadVerifiedStagingFile(
            item: item,
            into: sessionDir,
            finalFilenameStem: stem
        )
        return (url, nil)
    }

    private func saveStaticOrLiveAsset(item: TimelineItem, stillURL: URL) async throws -> SaveToGalleryOutcome {
        if item.isLivePhoto, let clipURL = try? await fetchMotionClip(item) {
            defer { LiveTimeline.discardShared(clipURL) }
            return try await media.saveLivePhotoToGallery(
                stillImageURL: stillURL,
                pairedVideoURL: clipURL,
                hash: item.id
            )
        }
        return try await media.saveToGallery(fileURL: stillURL, isVideo: false, hash: item.id)
    }

    private func downloadVerifiedStagingFile(
        item: TimelineItem,
        into directory: URL,
        finalFilenameStem: String
    ) async throws -> URL {
        let hash = item.id.lowercased()
        let declaredBytes = max(item.bytes ?? 0, 0)
        let fm = FileManager.default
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
            throw Self.mapFailure(error, forSave: false)
        }
    }

    /// 晋升即清桶（§3.1）：写相册成功且当前相册权限可读（`.full`/`.limited`）时清桶 4 重复副本；
    /// iOS `.addOnly` 不可读回时保留桶 4 副本。
    private func promoteAndEvictBucket4(hash: String) {
        guard localLibrary.canReadBackFromGallery else { return }
        _ = cache.removeEntries(bucket: .originals, matchingPrefix: "\(hash.lowercased()).", respectProtection: true)
    }

    private func exportL1Lease(item: TimelineItem, prefix: String) async -> OriginalAssetLease? {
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
        return OriginalAssetLease(hash: hash, fileURL: named, origin: .localLibrary) {
            try? FileManager.default.removeItem(at: named)
        }
    }

    private func existingBucket4File(hash: String, expectedBytes: Int64?) -> (key: String, url: URL)? {
        guard let hit = cache.existingFileURL(bucket: .originals, matchingPrefix: "\(hash).") else {
            return nil
        }
        if let expected = expectedBytes, expected > 0 {
            let actual = (try? hit.url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
            if actual != expected {
                _ = cache.remove(bucket: .originals, key: hit.key, respectProtection: true)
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
        return OriginalAssetLease(hash: hash, fileURL: hit.url, origin: .cacheBucket4) { [cache] in
            cache.unprotect(prefix: hash)
        }
    }

    private func activeSessionSlot(hash: String) -> SessionBypassSlot? {
        stateLock.withLock { sessionSlots[hash] }
    }

    private func registerSessionSlot(hash: String, fileURL: URL) -> SessionBypassSlot {
        let slot = SessionBypassSlot(hash: hash, fileURL: fileURL) { [weak self] in
            self?.stateLock.withLock {
                if self?.sessionSlots[hash]?.fileURL == fileURL {
                    self?.sessionSlots.removeValue(forKey: hash)
                }
            }
        }
        let previous: SessionBypassSlot? = stateLock.withLock {
            let old = sessionSlots[hash]
            sessionSlots[hash] = slot
            return old
        }
        previous?.forceInvalidate()
        return slot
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

    private func fetchVideoWithMappedErrors(_ item: TimelineItem, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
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

    private func recordActiveSaveTask(_ id: UUID, task: Task<SaveToGalleryOutcome, Error>) {
        stateLock.withLock { activeSaveTasks[id] = task }
    }

    private func removeActiveSaveTask(_ id: UUID) {
        stateLock.withLock { activeSaveTasks.removeValue(forKey: id) }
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
