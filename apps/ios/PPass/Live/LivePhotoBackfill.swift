import Foundation
import PPassCore
import PPassMedia

/// Live Photo 配对视频（`.pairedVideo`）回填前置条件快照。
struct LivePhotoBackfillConditions: Equatable, Sendable {
    let paired: Bool
    let pausedByUser: Bool
    let autoRuleEnabled: Bool
    let backgroundBackupEnabled: Bool
    let isForeground: Bool
    let wifiOnly: Bool
    let onUnmetered: Bool
    let batteryLow: Bool
    let hasPhotoAccess: Bool
}

enum LivePhotoBackfillSkipReason: Equatable, Sendable {
    case notPaired
    case pausedByUser
    case autoRuleDisabled
    case backgroundBackupDisabled
    case wifiRequired
    case batteryLow
    case noPhotoAccess
}

/// 门禁级守卫（AGENTS.md「尊重用户停掉的服务」）：
/// 用户手动暂停备份（`pausedByUser`）或关闭自动备份规则（`autoRuleEnabled == false`）时，
/// 任何前台/后台回填调度都必须立即拒绝执行，绝不偷偷拉起。
enum LivePhotoBackfillGate {
    static func evaluate(_ c: LivePhotoBackfillConditions) -> LivePhotoBackfillSkipReason? {
        guard c.paired else { return .notPaired }
        guard !c.pausedByUser else { return .pausedByUser }
        guard c.autoRuleEnabled else { return .autoRuleDisabled }
        if !c.isForeground && !c.backgroundBackupEnabled {
            return .backgroundBackupDisabled
        }
        if c.wifiOnly && !c.onUnmetered {
            return .wifiRequired
        }
        guard !c.batteryLow else { return .batteryLow }
        guard c.hasPhotoAccess else { return .noPhotoAccess }
        return nil
    }
}

/// 提取到真实 `.pairedVideo` 临时文件并算好 BLAKE3 后的上传绑定端口。
enum CompanionUploadOutcome: Equatable, Sendable {
    case uploaded
    case networkUnavailable
    case failed(String)
}

protocol CompanionClipUploading: AnyObject, Sendable {
    func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome
}

final class NoopCompanionClipUploader: CompanionClipUploading, @unchecked Sendable {
    func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome {
        .failed("companion upload bridge not yet wired")
    }
}

enum LivePhotoBackfillRunResult: Equatable, Sendable {
    case skipped(LivePhotoBackfillSkipReason)
    case empty
    case processed(confirmed: Int, skippedEdited: Int, failed: Int, deferred: Int)
    case stoppedMidRun(LivePhotoBackfillSkipReason)
}

/// Live Photo 配对 MOV 低扰回填调度器（复用 PR #2268 的 `companion_orders` 与 `OriginalFetcher.fetchPairedVideoAndHash`）。
actor LivePhotoBackfillCoordinator {
    static let batchSize = 8

    private let store: OrderStore
    private let fetcher: OriginalFetcher
    private let hasher: ContentHasher
    private let uploader: CompanionClipUploading
    private let conditionsProvider: @Sendable (_ isForeground: Bool) -> LivePhotoBackfillConditions
    private let logger: CoreLogger
    private var activeTask: Task<LivePhotoBackfillRunResult, Never>?

    init(
        store: OrderStore,
        fetcher: OriginalFetcher,
        hasher: ContentHasher,
        uploader: CompanionClipUploading,
        conditions: @escaping @Sendable (_ isForeground: Bool) -> LivePhotoBackfillConditions,
        logger: CoreLogger
    ) {
        self.store = store
        self.fetcher = fetcher
        self.hasher = hasher
        self.uploader = uploader
        self.conditionsProvider = conditions
        self.logger = logger
    }

    func canStart(isForeground: Bool) -> Bool {
        LivePhotoBackfillGate.evaluate(conditionsProvider(isForeground)) == nil
    }

    /// 若用户已暂停备份 / 关掉自动备份 / 条件不满足则立即跳过，绝不触碰 PhotoKit 或网络。
    @discardableResult
    func runIfAllowed(isForeground: Bool) async -> LivePhotoBackfillRunResult {
        if let skip = LivePhotoBackfillGate.evaluate(conditionsProvider(isForeground)) {
            return .skipped(skip)
        }
        if let activeTask {
            return await activeTask.value
        }
        let task = Task { [weak self] () -> LivePhotoBackfillRunResult in
            guard let self else { return .empty }
            return await self.executeBatch(isForeground: isForeground)
        }
        activeTask = task
        let result = await task.value
        activeTask = nil
        return result
    }

    /// 用户手动暂停或关掉自动备份时调用，立即中止在途回填。
    func cancelForUserStop() {
        activeTask?.cancel()
        activeTask = nil
    }

    private func executeBatch(isForeground: Bool) async -> LivePhotoBackfillRunResult {
        if let skip = LivePhotoBackfillGate.evaluate(conditionsProvider(isForeground)) {
            return .skipped(skip)
        }
        do {
            _ = try store.requeueUploadingCompanionOrders()
            _ = try store.retryFailedCompanionOrders(maxAttempts: OrderStoreLimits.maxFailures)
        } catch {
            logger.log("live-backfill: queue recovery failed: \(error)")
            return .empty
        }

        let batch: [CompanionOrder]
        do {
            batch = try store.pendingCompanionOrders(limit: Self.batchSize)
        } catch {
            logger.log("live-backfill: fetch pending failed: \(error)")
            return .empty
        }
        guard !batch.isEmpty else { return .empty }

        var confirmed = 0
        var skippedEdited = 0
        var failed = 0
        var deferred = 0

        for order in batch {
            if Task.isCancelled { break }
            // 每处理一条前都重检用户停服务/条件门禁，确保中途暂停立刻收手。
            if let skip = LivePhotoBackfillGate.evaluate(conditionsProvider(isForeground)) {
                return .stoppedMidRun(skip)
            }
            guard (try? store.transitionCompanionOrder(order.id, expected: [.pending], to: .uploading)) == true else {
                continue
            }
            do {
                let result = try await fetcher.fetchPairedVideoAndHash(assetId: order.mediaId) { url in
                    try self.hasher.blake3Hex(ofFileAt: url)
                }
                switch result {
                case .noPairedVideo:
                    _ = try? store.transitionCompanionOrder(order.id, expected: [.uploading], to: .skippedEdited)
                    skippedEdited += 1
                case let .fetched(original, companionHash):
                    defer { original.discard() }
                    try Task.checkCancellation()
                    if let skip = LivePhotoBackfillGate.evaluate(conditionsProvider(isForeground)) {
                        _ = try? store.transitionCompanionOrder(order.id, expected: [.uploading], to: .pending)
                        return .stoppedMidRun(skip)
                    }
                    switch await uploader.uploadCompanionClip(order: order, fileURL: original.fileURL, companionHash: companionHash) {
                    case .uploaded:
                        _ = try? store.transitionCompanionOrder(order.id, expected: [.uploading], to: .confirmed, companionHash: companionHash)
                        confirmed += 1
                    case .networkUnavailable:
                        _ = try? store.transitionCompanionOrder(order.id, expected: [.uploading], to: .pending)
                        deferred += 1
                    case .failed:
                        _ = try? store.transitionCompanionOrder(order.id, expected: [.uploading], to: .failed, countAttempt: true)
                        failed += 1
                    }
                }
            } catch is CancellationError {
                _ = try? store.transitionCompanionOrder(order.id, expected: [.uploading], to: .pending)
                break
            } catch let failure as OriginalFetchFailure {
                switch failure {
                case .sourceMissing:
                    _ = try? store.transitionCompanionOrder(order.id, expected: [.uploading], to: .skippedEdited)
                    skippedEdited += 1
                case .network, .localStorageFull:
                    _ = try? store.transitionCompanionOrder(order.id, expected: [.uploading], to: .pending)
                    deferred += 1
                case .unavailable:
                    _ = try? store.transitionCompanionOrder(order.id, expected: [.uploading], to: .failed, countAttempt: true)
                    failed += 1
                }
            } catch {
                _ = try? store.transitionCompanionOrder(order.id, expected: [.uploading], to: .failed, countAttempt: true)
                failed += 1
            }
        }
        return .processed(confirmed: confirmed, skippedEdited: skippedEdited, failed: failed, deferred: deferred)
    }
}
