import Foundation

/// 系统相册分批删除结果（返回实际提交进系统回收站的标识集合，防止消失未删项误落账）。
public enum SystemDeleteBatchOutcome: Equatable, Sendable {
    case deleted(deletedIdentifiers: Set<String>)
    case cancelled
}

/// 删除前实时复核（权限 + 版本/编辑未变）筛选结果。
public struct PreDeleteValidationResult: Equatable, Sendable {
    public let deletableIdentifiers: Set<String>
    public let skippedCannotDeleteCount: Int
    public let skippedVersionChangedCount: Int

    public init(
        deletableIdentifiers: Set<String>,
        skippedCannotDeleteCount: Int = 0,
        skippedVersionChangedCount: Int = 0
    ) {
        self.deletableIdentifiers = deletableIdentifiers
        self.skippedCannotDeleteCount = skippedCannotDeleteCount
        self.skippedVersionChangedCount = skippedVersionChangedCount
    }
}

/// 系统相册删除端口（抽象系统 `PHPhotoLibrary` 交互与删除前置权限及版本实时复核）。
public protocol SystemPhotoDeleting: Sendable {
    /// 删除每批前的最后瞬间硬过滤 `asset.canPerform(.delete) == true` 且版本/未编辑状态未变的候选子集。
    func validateDeletableCandidates(_ candidates: [SafeCleanupCandidate]) async -> PreDeleteValidationResult
    /// 调用系统回收站删除接口（严禁绕过系统「最近删除」），并返回本次实际提交删除的本机标识集合。
    func deleteAssets(candidates: [SafeCleanupCandidate]) async throws -> SystemDeleteBatchOutcome
}

/// 每批系统删除成功后的立即持久化落账端口（`INV-7`）。
public protocol SafeCleanupLedgerCommitting: Sendable {
    func commitDeletedBatch(_ batch: [SafeCleanupCandidate]) throws
}

/// 实盘核验通过后可送交系统删除的执行计划。
public struct SafeCleanupVerifiedPlan: Equatable, Sendable {
    public let verifiedCandidates: [SafeCleanupCandidate]
    public let skippedMissingCount: Int

    public init(verifiedCandidates: [SafeCleanupCandidate], skippedMissingCount: Int) {
        self.verifiedCandidates = verifiedCandidates
        self.skippedMissingCount = skippedMissingCount
    }

    public var totalEstimatedBytes: Int64 {
        verifiedCandidates.reduce(0) { $0 + $1.estimatedBytes }
    }

    public var hasCloudOptimizedItems: Bool {
        verifiedCandidates.contains { !$0.locallyAvailable }
    }
}

/// `asset.verify_present` 实盘校验后的分支结论。
public enum SafeCleanupVerificationOutcome: Equatable, Sendable {
    case nothingToDelete(skippedMissingCount: Int)
    case readyToDelete(SafeCleanupVerifiedPlan)
    case needsPartialConfirmation(SafeCleanupVerifiedPlan)
}

/// 统一 L3 提交入口结果（供 `#2367` 批量释放页与 `#2370` 图库单张/多选手动移除共同复用）。
public enum SafeCleanupSubmissionOutcome: Equatable, Sendable {
    case nothingToDelete(skippedMissingCount: Int)
    case needsPartialConfirmation(SafeCleanupVerifiedPlan)
    case completed(SafeCleanupExecutionResult)
}

/// 分批系统删除实时进度（`第 k/N 批`）。
public struct SafeCleanupBatchProgress: Equatable, Sendable {
    public let currentBatch: Int
    public let totalBatches: Int

    public init(currentBatch: Int, totalBatches: Int) {
        self.currentBatch = currentBatch
        self.totalBatches = totalBatches
    }
}

/// 安全释放执行完成结果（含分批中途取消时的已落账保留统计）。
public struct SafeCleanupExecutionResult: Equatable, Sendable {
    public let deletedCount: Int
    public let freedBytes: Int64
    public let committedBatches: Int
    public let totalBatches: Int
    public let skippedMissingCount: Int
    public let skippedCannotDeleteCount: Int
    public let skippedVersionChangedCount: Int
    public let cancelledMidWay: Bool
    public let includesCloudOptimizedItems: Bool

    public init(
        deletedCount: Int,
        freedBytes: Int64,
        committedBatches: Int,
        totalBatches: Int,
        skippedMissingCount: Int,
        skippedCannotDeleteCount: Int,
        skippedVersionChangedCount: Int = 0,
        cancelledMidWay: Bool,
        includesCloudOptimizedItems: Bool
    ) {
        self.deletedCount = deletedCount
        self.freedBytes = freedBytes
        self.committedBatches = committedBatches
        self.totalBatches = totalBatches
        self.skippedMissingCount = skippedMissingCount
        self.skippedCannotDeleteCount = skippedCannotDeleteCount
        self.skippedVersionChangedCount = skippedVersionChangedCount
        self.cancelledMidWay = cancelledMidWay
        self.includesCloudOptimizedItems = includesCloudOptimizedItems
    }
}

/// 串行实盘校验（`<= 200 hashes/批`）+ Fail-Closed + 系统回收站分批删除（`<= 5000 张/批`）编排器。
public final class SafeCleanupExecutor: @unchecked Sendable {
    private let verifier: SafeCleanupCapabilityVerifying
    private let deleter: SystemPhotoDeleting
    private let ledgerCommitter: SafeCleanupLedgerCommitting
    private let verifyBatchMax: Int
    private let deleteBatchMax: Int
    private let onBatchCommitted: (@Sendable (Int64) -> Void)?

    public init(
        verifier: SafeCleanupCapabilityVerifying,
        deleter: SystemPhotoDeleting,
        ledgerCommitter: SafeCleanupLedgerCommitting,
        verifyBatchMax: Int = SafeCleanupProto.verifyBatchMax,
        deleteBatchMax: Int = SafeCleanupProto.deleteBatchMax,
        onBatchCommitted: (@Sendable (Int64) -> Void)? = nil
    ) {
        self.verifier = verifier
        self.deleter = deleter
        self.ledgerCommitter = ledgerCommitter
        self.verifyBatchMax = max(1, min(SafeCleanupProto.verifyBatchMax, verifyBatchMax))
        self.deleteBatchMax = max(1, min(SafeCleanupProto.deleteBatchMax, deleteBatchMax))
        self.onBatchCommitted = onBatchCommitted
    }

    /// 统一 L3 提交入口（100% 可被 `#2367` 批量释放页与 `#2370` 图库单张/多选手动移除直接复用）：
    /// 1) 电脑端 `asset.verify_present` 实盘核验（200/批，Fail-Closed）；
    /// 2) 全量通过则直接进入删前本机复核 + 系统 30 天回收站 + 逐批即时落账；
    /// 3) 部分缺失时绝不静默删除，返回 `.needsPartialConfirmation(plan)` 交由调用方二次确认。
    public func submit(
        candidates: [SafeCleanupCandidate],
        onProgress: (@Sendable (SafeCleanupBatchProgress) -> Void)? = nil
    ) async throws -> SafeCleanupSubmissionOutcome {
        let outcome = try await verify(candidates: candidates)
        switch outcome {
        case .nothingToDelete(let skipped):
            return .nothingToDelete(skippedMissingCount: skipped)
        case .needsPartialConfirmation(let plan):
            return .needsPartialConfirmation(plan)
        case .readyToDelete(let plan):
            let result = try await executeDeletion(plan: plan, onProgress: onProgress)
            return .completed(result)
        }
    }

    /// 第一阶段：严格串行调用 `asset.verify_present` 实盘核验。任一失败或协议/配对/实况缺组件立即 Fail-Closed。
    public func verify(candidates: [SafeCleanupCandidate]) async throws -> SafeCleanupVerificationOutcome {
        try Task.checkCancellation()
        try await verifier.checkDesktopCapability()

        var structurallyValid: [SafeCleanupCandidate] = []
        var skippedCount = 0
        var orderedHashes: [String] = []
        var seenHashes: Set<String> = []

        for candidate in candidates {
            guard SafeCleanupProto.isValidLowerHex64(candidate.primaryHash) else {
                skippedCount += 1
                continue
            }
            if candidate.isLivePhoto {
                guard let compHash = candidate.companionHash,
                      SafeCleanupProto.isValidLowerHex64(compHash) else {
                    skippedCount += 1
                    continue
                }
            }
            structurallyValid.append(candidate)
            for hash in candidate.hashesToVerify where seenHashes.insert(hash).inserted {
                orderedHashes.append(hash)
            }
        }

        guard !orderedHashes.isEmpty else {
            return .nothingToDelete(skippedMissingCount: skippedCount)
        }

        var verifiedSet: Set<String> = []
        var missingSet: Set<String> = []

        // 严格按 verifyBatchMax 串行发批，不并发打爆桌面盘。
        for start in stride(from: 0, to: orderedHashes.count, by: verifyBatchMax) {
            try Task.checkCancellation()
            let end = min(start + verifyBatchMax, orderedHashes.count)
            let chunk = Array(orderedHashes[start..<end])
            let reply = try await verifier.verifyPresent(hashes: chunk)
            verifiedSet.formUnion(reply.verified)
            missingSet.formUnion(reply.missing)
        }

        try Task.checkCancellation()

        var verifiedCandidates: [SafeCleanupCandidate] = []
        for candidate in structurallyValid {
            let primaryPresent = verifiedSet.contains(candidate.primaryHash) && !missingSet.contains(candidate.primaryHash)
            guard primaryPresent else {
                skippedCount += 1
                continue
            }
            if candidate.isLivePhoto {
                guard let compHash = candidate.companionHash,
                      verifiedSet.contains(compHash) && !missingSet.contains(compHash) else {
                    // INV-5: 实况照片任一成分在 missing 中或未被 verified，整张剔除
                    skippedCount += 1
                    continue
                }
            }
            verifiedCandidates.append(candidate)
        }

        if verifiedCandidates.isEmpty {
            return .nothingToDelete(skippedMissingCount: skippedCount)
        }

        let plan = SafeCleanupVerifiedPlan(
            verifiedCandidates: verifiedCandidates,
            skippedMissingCount: skippedCount
        )
        if skippedCount > 0 {
            return .needsPartialConfirmation(plan)
        }
        return .readyToDelete(plan)
    }

    /// 第二阶段：分批进入系统回收站，每批成功立即持久化落账，用户中途取消保留前 k 批成果。
    public func executeDeletion(
        plan: SafeCleanupVerifiedPlan,
        onProgress: (@Sendable (SafeCleanupBatchProgress) -> Void)? = nil
    ) async throws -> SafeCleanupExecutionResult {
        let items = plan.verifiedCandidates
        guard !items.isEmpty else {
            return SafeCleanupExecutionResult(
                deletedCount: 0,
                freedBytes: 0,
                committedBatches: 0,
                totalBatches: 0,
                skippedMissingCount: plan.skippedMissingCount,
                skippedCannotDeleteCount: 0,
                cancelledMidWay: false,
                includesCloudOptimizedItems: false
            )
        }

        var batches: [[SafeCleanupCandidate]] = []
        for start in stride(from: 0, to: items.count, by: deleteBatchMax) {
            let end = min(start + deleteBatchMax, items.count)
            batches.append(Array(items[start..<end]))
        }

        var deletedCount = 0
        var freedBytes: Int64 = 0
        var committedBatches = 0
        var skippedCannotDelete = 0
        var skippedVersionChanged = 0
        var includesCloudOptimized = false

        func snapshotResult(cancelledMidWay: Bool) -> SafeCleanupExecutionResult {
            SafeCleanupExecutionResult(
                deletedCount: deletedCount,
                freedBytes: freedBytes,
                committedBatches: committedBatches,
                totalBatches: batches.count,
                skippedMissingCount: plan.skippedMissingCount,
                skippedCannotDeleteCount: skippedCannotDelete,
                skippedVersionChangedCount: skippedVersionChanged,
                cancelledMidWay: cancelledMidWay,
                includesCloudOptimizedItems: includesCloudOptimized
            )
        }

        for (index, batch) in batches.enumerated() {
            if Task.isCancelled {
                return snapshotResult(cancelledMidWay: true)
            }
            onProgress?(SafeCleanupBatchProgress(currentBatch: index + 1, totalBatches: batches.count))

            // INV-M3-9 + Item 2：每批发起系统删除前的最后瞬间复核 canPerform(.delete) 与来源版本/编辑未变
            let validation = await deleter.validateDeletableCandidates(batch)
            skippedCannotDelete += validation.skippedCannotDeleteCount
            skippedVersionChanged += validation.skippedVersionChangedCount
            let deletableBatch = batch.filter { validation.deletableIdentifiers.contains($0.localIdentifier) }

            guard !deletableBatch.isEmpty else {
                continue
            }
            if Task.isCancelled {
                return snapshotResult(cancelledMidWay: true)
            }

            let outcome: SystemDeleteBatchOutcome
            do {
                outcome = try await deleter.deleteAssets(candidates: deletableBatch)
            } catch {
                let reason = (error as? SafeCleanupError).map { "\($0)" } ?? error.localizedDescription
                if deletedCount > 0 {
                    throw SafeCleanupError.partialDeletionFailed(
                        completed: snapshotResult(cancelledMidWay: false),
                        reason: reason
                    )
                }
                if let cleanupError = error as? SafeCleanupError {
                    throw cleanupError
                }
                throw SafeCleanupError.deletionFailed(reason)
            }

            switch outcome {
            case .cancelled:
                // 第 k+1 批取消：保留前 1..k 批落账成果，立刻停止剩余批次
                return snapshotResult(cancelledMidWay: true)
            case .deleted(let deletedIdentifiers):
                // Item 4：仅对本次系统删除实际提交的本机标识落账，未出现在 deletedIdentifiers 中的资产计入跳过
                let actuallyDeleted = deletableBatch.filter { deletedIdentifiers.contains($0.localIdentifier) }
                let unsubmittedCount = deletableBatch.count - actuallyDeleted.count
                if unsubmittedCount > 0 {
                    skippedCannotDelete += unsubmittedCount
                }
                if !actuallyDeleted.isEmpty {
                    // INV-7 / Item 17：即使在系统弹窗期间用户关闭面板，本批已完成删除仍必须无条件完成落账
                    do {
                        try ledgerCommitter.commitDeletedBatch(actuallyDeleted)
                    } catch {
                        if deletedCount > 0 {
                            throw SafeCleanupError.partialDeletionFailed(
                                completed: snapshotResult(cancelledMidWay: false),
                                reason: error.localizedDescription
                            )
                        }
                        throw error
                    }
                    committedBatches += 1
                    deletedCount += actuallyDeleted.count
                    let batchFreedBytes = actuallyDeleted.reduce(0) { $0 + $1.estimatedBytes }
                    freedBytes += batchFreedBytes
                    if batchFreedBytes > 0 {
                        onBatchCommitted?(batchFreedBytes)
                    }
                    if actuallyDeleted.contains(where: { !$0.locallyAvailable }) {
                        includesCloudOptimized = true
                    }
                }
                if Task.isCancelled {
                    return snapshotResult(cancelledMidWay: true)
                }
            }
        }

        return snapshotResult(cancelledMidWay: false)
    }
}
