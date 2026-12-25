import Foundation

/// 系统相册分批删除交接前零新增持久 I/O 同步终检失败原因（`#2478` `INV-2478-2`）。
public enum PreHandoffCheckFailure: Equatable, Sendable {
    case cancelled
    case pairingChanged
    case evidenceExpired
    case permissionDenied
    case assetVersionOrTokenChanged(changedIds: [String])
}

/// 第 2 步完成本机异步版本筛选后冻结的待提交批次载荷。
public struct PreparedDeleteBatch: Equatable, Sendable {
    public let batchAttemptId: String
    public let submittedCandidates: [SafeCleanupCandidate]
    public let skippedCannotDeleteCount: Int
    public let skippedVersionChangedCount: Int
    public let localToken: String

    public var submittedIds: [String] {
        submittedCandidates.map(\.localIdentifier)
    }

    public init(
        batchAttemptId: String,
        submittedCandidates: [SafeCleanupCandidate],
        skippedCannotDeleteCount: Int = 0,
        skippedVersionChangedCount: Int = 0,
        localToken: String = ""
    ) {
        self.batchAttemptId = batchAttemptId
        self.submittedCandidates = submittedCandidates
        self.skippedCannotDeleteCount = skippedCannotDeleteCount
        self.skippedVersionChangedCount = skippedVersionChangedCount
        self.localToken = localToken
    }
}

/// 系统相册删除交接点执行结果：明确区分「交接前中止（系统调用 = 0）」「用户取消」「系统确认提交集合」。
public enum SystemDeleteHandoffOutcome: Equatable, Sendable {
    case abortedBeforeSystemCall(PreHandoffCheckFailure)
    case deleted(deletedIdentifiers: Set<String>)
    case cancelled
}

/// 系统相册删除端口（抽象系统 `PHPhotoLibrary` 2 阶段交接：先异步筛选，写入预登记后再零新增持久 I/O 同步终检并调 `performChanges`）。
public protocol SystemPhotoDeleting: Sendable {
    /// 第 2 步：运行本机异步版本筛选与可删除权限校验，冻结精确 `submittedIds` 与本机状态令牌（不触发系统删除弹窗）。
    func prepareDeleteBatch(
        _ candidates: [SafeCleanupCandidate],
        batchAttemptId: String
    ) async throws -> PreparedDeleteBatch

    /// 第 4 步（交接点）：不插入任何新的持久 I/O，先运行 `preHandoffCheck`（取消、实时 pairingId、证据时效），
    /// 并同步核对本批精确本机媒体版本 / 变更令牌与相册权限；任一项失配返回 `.abortedBeforeSystemCall(...)`（系统提交 = 0），
    /// 全部通过后在同一交接点调用系统回收站删除并返回本批精确提交标识集合。
    func executePreparedDeleteBatch(
        _ prepared: PreparedDeleteBatch,
        preHandoffCheck: @Sendable () -> PreHandoffCheckFailure?
    ) async throws -> SystemDeleteHandoffOutcome

    /// 当第 2 步准备完成但未进入第 4 步（如被取消或第 3 步持久预登记写入失败）时，显式释放内存令牌与图库监听。
    func discardPreparedDeleteBatch(_ prepared: PreparedDeleteBatch)
}

public extension SystemPhotoDeleting {
    func discardPreparedDeleteBatch(_ prepared: PreparedDeleteBatch) {}
}

/// 每批系统删除成功后的立即持久化落账端口（`INV-7` / `INV-2478-4`，须按精确版本幂等落账）。
public protocol SafeCleanupLedgerCommitting: Sendable {
    func commitDeletedBatch(_ batch: [SafeCleanupCandidate]) throws
}

/// 实盘核验通过后可送交系统删除的执行计划（携带初验首块锁定的非空 `VerifyBinding`）。
public struct SafeCleanupVerifiedPlan: Equatable, Sendable {
    public let verifiedCandidates: [SafeCleanupCandidate]
    public let skippedMissingCount: Int
    public let binding: VerifyBinding?

    public init(
        verifiedCandidates: [SafeCleanupCandidate],
        skippedMissingCount: Int,
        binding: VerifyBinding? = nil
    ) {
        self.verifiedCandidates = verifiedCandidates
        self.skippedMissingCount = skippedMissingCount
        self.binding = binding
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

/// 安全释放执行完成结果（显式分离 `systemDeletedCount` 与 `ledgerCommitFailed`，保留中途取消成果统计）。
public struct SafeCleanupExecutionResult: Equatable, Sendable {
    public let deletedCount: Int
    public let systemDeletedCount: Int
    public let ledgerCommitFailed: Bool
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
        systemDeletedCount: Int? = nil,
        ledgerCommitFailed: Bool = false,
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
        self.systemDeletedCount = systemDeletedCount ?? deletedCount
        self.ledgerCommitFailed = ledgerCommitFailed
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

/// 串行强绑定实盘校验（`<= 200 hashes/批`）+ 统一 5 步提交（先预登记 `SUBMITTED_UNKNOWN` 后零新增持久 I/O 终检交接）编排器。
public final class SafeCleanupExecutor: @unchecked Sendable {
    private let verifier: SafeCleanupCapabilityVerifying
    private let deleter: SystemPhotoDeleting
    private let ledgerCommitter: SafeCleanupLedgerCommitting
    private let journalStore: any SafeCleanupBatchJournalStoring
    private let livePairingIdProvider: @Sendable () -> String?
    private let monotonicNowMs: @Sendable () -> UInt64
    private let wallNowMs: @Sendable () -> Int64
    private let verifyBatchMax: Int
    private let deleteBatchMax: Int
    private let maxEvidenceAgeMs: UInt64
    private let maxReverifyRetriesPerBatch: Int
    private let attemptIdGenerator: @Sendable () -> String
    private let onBatchCommitted: (@Sendable (Int64) -> Void)?

    public init(
        verifier: SafeCleanupCapabilityVerifying,
        deleter: SystemPhotoDeleting,
        ledgerCommitter: SafeCleanupLedgerCommitting,
        journalStore: any SafeCleanupBatchJournalStoring = InMemorySafeCleanupBatchJournalStore(),
        livePairingIdProvider: @escaping @Sendable () -> String? = { nil },
        monotonicNowMs: @escaping @Sendable () -> UInt64 = SafeCleanupProto.defaultMonotonicNowMs,
        wallNowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        verifyBatchMax: Int = SafeCleanupProto.verifyBatchMax,
        deleteBatchMax: Int = SafeCleanupProto.deleteBatchMax,
        maxEvidenceAgeMs: UInt64 = SafeCleanupProto.maxEvidenceAgeMs,
        maxReverifyRetriesPerBatch: Int = SafeCleanupProto.maxReverifyRetriesPerBatch,
        attemptIdGenerator: @escaping @Sendable () -> String = { UUID().uuidString },
        onBatchCommitted: (@Sendable (Int64) -> Void)? = nil
    ) {
        self.verifier = verifier
        self.deleter = deleter
        self.ledgerCommitter = ledgerCommitter
        self.journalStore = journalStore
        self.livePairingIdProvider = livePairingIdProvider
        self.monotonicNowMs = monotonicNowMs
        self.wallNowMs = wallNowMs
        self.verifyBatchMax = max(1, min(SafeCleanupProto.verifyBatchMax, verifyBatchMax))
        self.deleteBatchMax = max(1, min(SafeCleanupProto.deleteBatchMax, deleteBatchMax))
        self.maxEvidenceAgeMs = maxEvidenceAgeMs
        self.maxReverifyRetriesPerBatch = max(0, maxReverifyRetriesPerBatch)
        self.attemptIdGenerator = attemptIdGenerator
        self.onBatchCommitted = onBatchCommitted
    }

    /// 统一 L3 提交入口（供 `#2367` 批量释放页与 `#2370` 图库单张/多选手动移除共同复用）。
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

    /// 启动或开启新批前的单槽对账：
    /// - 见 `SUBMITTED_UNKNOWN`：直接清槽计 `0` 成功、不重发系统删除、不凭 `PHAsset` 消失推断本批成功；
    /// - 见 `SYSTEM_CONFIRMED`：必须先核验 `pending.pairingId == expectedPairingId`（默认取当前活跃配对 ID）；
    ///   配对失配或当前无有效配对时严禁写入当前账本，按断开/重配隔离清槽返回 `.clearedStalePairing`；
    ///   仅配对匹配时才幂等补写账本并在成功后清槽（补写失败保留 `SYSTEM_CONFIRMED` 并抛错阻止新批）。
    @discardableResult
    public func reconcilePendingJournal(expectedPairingId: String? = nil) throws -> SafeCleanupJournalRecoverySummary {
        guard let pending = try journalStore.load() else {
            return .none
        }
        switch pending.phase {
        case .submittedUnknown:
            try journalStore.clear(matchingAttemptId: pending.batchAttemptId)
            return .clearedUnknown(attemptId: pending.batchAttemptId, itemCount: pending.items.count)
        case .systemConfirmed:
            let activePairing = expectedPairingId ?? livePairingIdProvider()
            guard let activePairing, !activePairing.isEmpty, pending.pairingId == activePairing else {
                try journalStore.clear(matchingAttemptId: pending.batchAttemptId)
                return .clearedStalePairing(
                    attemptId: pending.batchAttemptId,
                    pairingId: pending.pairingId,
                    itemCount: pending.items.count
                )
            }
            let candidates = pending.items.map { $0.toCandidate() }
            if !candidates.isEmpty {
                try ledgerCommitter.commitDeletedBatch(candidates)
            }
            try journalStore.clear(matchingAttemptId: pending.batchAttemptId)
            return .reconciledSystemConfirmed(attemptId: pending.batchAttemptId, itemCount: candidates.count)
        }
    }

    /// 第一阶段：严格串行调用 `asset.verify_present` 实盘核验。
    /// 首块锁定非空 `planBinding`，后续所有分块携带 `expected_binding = planBinding`；任一失配、重迭或实况缺伴随件 Fail-Closed。
    public func verify(candidates: [SafeCleanupCandidate]) async throws -> SafeCleanupVerificationOutcome {
        try Task.checkCancellation()
        try await verifier.checkDesktopCapability()

        var structurallyValid: [SafeCleanupCandidate] = []
        var skippedCount = 0
        var orderedHashes: [String] = []
        var seenHashes: Set<String> = []

        for candidate in candidates {
            // 防御纵深：授权素材目录永不进入清理计划（TC-CORE-053）
            guard !candidate.localIdentifier.isEmpty, !candidate.localIdentifier.hasPrefix("folder:") else {
                skippedCount += 1
                continue
            }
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

        var planBinding: VerifyBinding?
        var verifiedSet: Set<String> = []
        var missingSet: Set<String> = []

        // 严格按 verifyBatchMax (<= 200) 串行发批：首块锁 planBinding，后续分块携带 expected_binding = planBinding。
        for start in stride(from: 0, to: orderedHashes.count, by: verifyBatchMax) {
            try Task.checkCancellation()
            let end = min(start + verifyBatchMax, orderedHashes.count)
            let chunk = Array(orderedHashes[start..<end])
            let reply = try await verifier.verifyPresent(hashes: chunk, expectedBinding: planBinding)
            let validated = try ProtoSafeCleanupVerifier.validateReply(
                reply,
                expectedHashes: chunk,
                expectedBinding: planBinding
            )
            guard let chunkBinding = validated.binding, chunkBinding.isValid else {
                throw SafeCleanupError.invalidReply("missing or invalid verify binding")
            }
            if let existing = planBinding {
                guard chunkBinding == existing else {
                    throw SafeCleanupError.bindingMismatch("verify binding changed across initial chunks")
                }
            } else {
                if let livePairingId = livePairingIdProvider(), chunkBinding.pairingId != livePairingId {
                    throw SafeCleanupError.bindingMismatch("verify binding pairing_id does not match active pairing")
                }
                planBinding = chunkBinding
            }
            verifiedSet.formUnion(validated.verified)
            missingSet.formUnion(validated.missing)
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
                    // INV-5 / TC-CORE-050: 实况照片任一成分未显式命中 verified 或在 missing 中，整张剔除
                    skippedCount += 1
                    continue
                }
            }
            verifiedCandidates.append(candidate)
        }

        guard !verifiedCandidates.isEmpty, let lockedBinding = planBinding else {
            return .nothingToDelete(skippedMissingCount: skippedCount)
        }

        let plan = SafeCleanupVerifiedPlan(
            verifiedCandidates: verifiedCandidates,
            skippedMissingCount: skippedCount,
            binding: lockedBinding
        )
        if skippedCount > 0 {
            return .needsPartialConfirmation(plan)
        }
        return .readyToDelete(plan)
    }

    /// 第二阶段：不加入口第 3 轮全量重验；逐批严格执行统一 5 步提交顺序与系统确认归属落账（`INV-2478-1..4`）。
    public func executeDeletion(
        plan: SafeCleanupVerifiedPlan,
        onProgress: (@Sendable (SafeCleanupBatchProgress) -> Void)? = nil
    ) async throws -> SafeCleanupExecutionResult {
        let items = plan.verifiedCandidates
        guard !items.isEmpty else {
            return SafeCleanupExecutionResult(
                deletedCount: 0,
                systemDeletedCount: 0,
                ledgerCommitFailed: false,
                freedBytes: 0,
                committedBatches: 0,
                totalBatches: 0,
                skippedMissingCount: plan.skippedMissingCount,
                skippedCannotDeleteCount: 0,
                cancelledMidWay: false,
                includesCloudOptimizedItems: false
            )
        }

        guard let planBinding = plan.binding, planBinding.isValid else {
            throw SafeCleanupError.bindingMismatch("verified plan is missing a valid VerifyBinding")
        }

        // 先校验计划绑定配对仍为当前活跃配对，防止旧配对计划误触发对账清除当前配对的 SYSTEM_CONFIRMED 记录
        guard livePairingIdProvider() == planBinding.pairingId else {
            throw SafeCleanupError.bindingMismatch("verified plan pairing does not match active pairing")
        }

        // 先对账单槽持久日志：仅当归属当前有效配对的 SYSTEM_CONFIRMED 补完账并清槽后才允许开启新批；
        // 若属旧配对残留则隔离清槽不写新账本；若属崩溃遗留 SUBMITTED_UNKNOWN 则清槽计 0 成功。
        try reconcilePendingJournal()

        struct PendingBatchSlice {
            let candidates: [SafeCleanupCandidate]
            let retryCount: Int
            let advancesProgressIndex: Bool
        }

        var queue: [PendingBatchSlice] = stride(from: 0, to: items.count, by: deleteBatchMax).map { start in
            let end = min(start + deleteBatchMax, items.count)
            return PendingBatchSlice(candidates: Array(items[start..<end]), retryCount: 0, advancesProgressIndex: true)
        }

        var systemDeletedCount = 0
        var ledgerCommitFailed = false
        var freedBytes: Int64 = 0
        var committedBatches = 0
        var skippedCannotDelete = 0
        var skippedVersionChanged = 0
        var includesCloudOptimized = false
        var batchIndex = 0
        var totalBatchesEstimate = queue.count

        func snapshotResult(cancelledMidWay: Bool) -> SafeCleanupExecutionResult {
            SafeCleanupExecutionResult(
                deletedCount: systemDeletedCount,
                systemDeletedCount: systemDeletedCount,
                ledgerCommitFailed: ledgerCommitFailed,
                freedBytes: freedBytes,
                committedBatches: committedBatches,
                totalBatches: totalBatchesEstimate,
                skippedMissingCount: plan.skippedMissingCount,
                skippedCannotDeleteCount: skippedCannotDelete,
                skippedVersionChangedCount: skippedVersionChanged,
                cancelledMidWay: cancelledMidWay,
                includesCloudOptimizedItems: includesCloudOptimized
            )
        }

        func wrapIfPartial(_ error: Error) -> Error {
            if systemDeletedCount > 0 {
                let reason = (error as? SafeCleanupError).map { "\($0)" } ?? error.localizedDescription
                return SafeCleanupError.partialDeletionFailed(
                    completed: snapshotResult(cancelledMidWay: false),
                    reason: reason
                )
            }
            if let cleanupError = error as? SafeCleanupError {
                return cleanupError
            }
            return SafeCleanupError.deletionFailed(error.localizedDescription)
        }

        while !queue.isEmpty {
            if Task.isCancelled {
                return snapshotResult(cancelledMidWay: true)
            }

            let slice = queue.removeFirst()
            let currentBatch = slice.candidates
            let retryCount = slice.retryCount

            // MARK: 第 1 步前守卫 — 先核验当前活跃配对未变，再复核单槽已清空，绝不拿旧计划配对误清当前配对确认记录
            guard livePairingIdProvider() == planBinding.pairingId else {
                throw wrapIfPartial(SafeCleanupError.bindingMismatch("active pairing changed before batch verification"))
            }
            do {
                try reconcilePendingJournal()
            } catch {
                throw wrapIfPartial(error)
            }

            if slice.advancesProgressIndex {
                batchIndex += 1
                totalBatchesEstimate = max(totalBatchesEstimate, batchIndex + queue.count)
                onProgress?(SafeCleanupBatchProgress(currentBatch: batchIndex, totalBatches: totalBatchesEstimate))
            }

            // MARK: 第 1 步 — 记录单调时钟 oldestEvidenceAtMs，串行强绑定复核本批全部必需哈希（<= 200/块）

            let requiredHashes: [String]
            do {
                requiredHashes = try Self.extractRequiredHashes(for: currentBatch)
            } catch {
                throw wrapIfPartial(error)
            }

            let oldestEvidenceAtMs = monotonicNowMs()
            var verifiedSet: Set<String> = []
            var missingSet: Set<String> = []

            for start in stride(from: 0, to: requiredHashes.count, by: verifyBatchMax) {
                if Task.isCancelled {
                    return snapshotResult(cancelledMidWay: true)
                }
                let end = min(start + verifyBatchMax, requiredHashes.count)
                let chunk = Array(requiredHashes[start..<end])
                let validated: AssetVerifyPresentReply
                do {
                    let reply = try await verifier.verifyPresent(hashes: chunk, expectedBinding: planBinding)
                    validated = try ProtoSafeCleanupVerifier.validateReply(
                        reply,
                        expectedHashes: chunk,
                        expectedBinding: planBinding
                    )
                } catch is CancellationError {
                    return snapshotResult(cancelledMidWay: true)
                } catch {
                    throw wrapIfPartial(error)
                }
                verifiedSet.formUnion(validated.verified)
                missingSet.formUnion(validated.missing)
            }

            // 任一必需哈希（含 Live Photo primaryHash + companionHash）未显式命中 verified 或落在 missing，立即中止（0 系统提交）
            guard missingSet.isEmpty,
                  requiredHashes.allSatisfy({ verifiedSet.contains($0) && !missingSet.contains($0) }) else {
                let missingCount = requiredHashes.filter { !verifiedSet.contains($0) || missingSet.contains($0) }.count
                throw wrapIfPartial(SafeCleanupError.reverificationFailed(missingCount: max(1, missingCount)))
            }

            // MARK: 第 2 步 — 本机异步版本筛选（得出精确 submittedIds 与本机状态令牌）
            let attemptId = attemptIdGenerator()
            let prepared: PreparedDeleteBatch
            do {
                prepared = try await deleter.prepareDeleteBatch(currentBatch, batchAttemptId: attemptId)
            } catch is CancellationError {
                return snapshotResult(cancelledMidWay: true)
            } catch {
                throw wrapIfPartial(error)
            }

            if prepared.submittedCandidates.isEmpty {
                skippedCannotDelete += prepared.skippedCannotDeleteCount
                skippedVersionChanged += prepared.skippedVersionChangedCount
                continue
            }

            if Task.isCancelled {
                deleter.discardPreparedDeleteBatch(prepared)
                return snapshotResult(cancelledMidWay: true)
            }

            // MARK: 第 3 步 — 先经原子 CAS 抢占单槽写入 SUBMITTED_UNKNOWN 预登记（将写盘延迟完整纳入后续时效门）
            guard livePairingIdProvider() == planBinding.pairingId else {
                deleter.discardPreparedDeleteBatch(prepared)
                throw wrapIfPartial(SafeCleanupError.bindingMismatch("active pairing changed before journal claim"))
            }
            let pendingRecord = SafeCleanupPendingBatchRecord(
                phase: .submittedUnknown,
                batchAttemptId: attemptId,
                pairingId: planBinding.pairingId,
                submittedIds: prepared.submittedIds,
                items: prepared.submittedCandidates.map(SafeCleanupJournalItem.init),
                createdAtMs: wallNowMs()
            )
            do {
                try journalStore.claimSubmittedUnknown(pendingRecord)
            } catch {
                deleter.discardPreparedDeleteBatch(prepared)
                throw wrapIfPartial(SafeCleanupError.journalWriteFailed(error.localizedDescription))
            }

            // MARK: 第 4 步 — 同一交接点零新增持久 I/O 同步终检并调用系统删除
            let preHandoffCheck: @Sendable () -> PreHandoffCheckFailure? = {
                [monotonicNowMs, livePairingIdProvider, maxEvidenceAgeMs, planBinding] in
                if Task.isCancelled {
                    return .cancelled
                }
                guard livePairingIdProvider() == planBinding.pairingId else {
                    return .pairingChanged
                }
                let nowMono = monotonicNowMs()
                let ageMs = nowMono >= oldestEvidenceAtMs ? (nowMono - oldestEvidenceAtMs) : UInt64.max
                if ageMs > maxEvidenceAgeMs {
                    return .evidenceExpired
                }
                return nil
            }

            let handoffOutcome: SystemDeleteHandoffOutcome
            do {
                handoffOutcome = try await deleter.executePreparedDeleteBatch(
                    prepared,
                    preHandoffCheck: preHandoffCheck
                )
            } catch {
                // 同步/执行抛错且未获得系统确认：仅清理本批预登记并中止
                try? journalStore.clear(matchingAttemptId: attemptId)
                throw wrapIfPartial(error)
            }

            switch handoffOutcome {
            case .abortedBeforeSystemCall(let failure):
                // 交接前任一失配（超龄、PHAsset 换版本、权限/配对变更、取消）：仅清理本批预登记，系统提交 = 0
                try? journalStore.clear(matchingAttemptId: attemptId)
                switch failure {
                case .cancelled:
                    return snapshotResult(cancelledMidWay: true)
                case .pairingChanged:
                    throw wrapIfPartial(SafeCleanupError.bindingMismatch("active pairing changed at handoff"))
                case .permissionDenied:
                    throw wrapIfPartial(SafeCleanupError.photoLibraryPermissionDenied)
                case .assetVersionOrTokenChanged:
                    throw wrapIfPartial(SafeCleanupError.localStateChanged)
                case .evidenceExpired:
                    if retryCount < maxReverifyRetriesPerBatch {
                        let nextRetry = retryCount + 1
                        if currentBatch.count > 1 {
                            // 折半后的前后两半均继承 retryCount + 1，严格封顶原批次总重试次数为 maxReverifyRetriesPerBatch；
                            // 后半作为新增子批次递增进度与总批数，前半沿用当前批次序号。
                            let mid = currentBatch.count / 2
                            let firstHalf = Array(currentBatch[0..<mid])
                            let secondHalf = Array(currentBatch[mid..<currentBatch.count])
                            totalBatchesEstimate += 1
                            queue.insert(PendingBatchSlice(candidates: secondHalf, retryCount: nextRetry, advancesProgressIndex: true), at: 0)
                            queue.insert(PendingBatchSlice(candidates: firstHalf, retryCount: nextRetry, advancesProgressIndex: false), at: 0)
                        } else {
                            queue.insert(PendingBatchSlice(candidates: currentBatch, retryCount: nextRetry, advancesProgressIndex: false), at: 0)
                        }
                        continue
                    }
                    throw wrapIfPartial(SafeCleanupError.evidenceExpired)
                }

            case .cancelled:
                try? journalStore.clear(matchingAttemptId: attemptId)
                skippedCannotDelete += prepared.skippedCannotDeleteCount
                skippedVersionChanged += prepared.skippedVersionChangedCount
                return snapshotResult(cancelledMidWay: true)

            case .deleted(let deletedIdentifiers):
                // MARK: 第 5 步 — 唯独收到确属本批系统确认后，先原子 CAS 翻为 SYSTEM_CONFIRMED，再按精确版本幂等落账并清槽
                skippedCannotDelete += prepared.skippedCannotDeleteCount
                skippedVersionChanged += prepared.skippedVersionChangedCount

                let actuallyDeleted = prepared.submittedCandidates.filter { deletedIdentifiers.contains($0.localIdentifier) }
                let unsubmittedCount = prepared.submittedCandidates.count - actuallyDeleted.count
                if unsubmittedCount > 0 {
                    skippedCannotDelete += unsubmittedCount
                }

                guard !actuallyDeleted.isEmpty else {
                    try? journalStore.clear(matchingAttemptId: attemptId)
                    continue
                }

                let confirmedRecord = pendingRecord.markedSystemConfirmed(
                    submittedIds: actuallyDeleted.map(\.localIdentifier),
                    items: actuallyDeleted.map(SafeCleanupJournalItem.init)
                )
                let batchFreedBytes = actuallyDeleted.reduce(0) { $0 + $1.estimatedBytes }
                systemDeletedCount += actuallyDeleted.count
                freedBytes += batchFreedBytes
                if actuallyDeleted.contains(where: { !$0.locallyAvailable }) {
                    includesCloudOptimized = true
                }

                // 若弹窗期间配对已断开或切换，禁止旧执行器回写日志槽或写入新配对账本，保留 systemDeletedCount 并以 ledgerCommitFailed 退出
                guard livePairingIdProvider() == planBinding.pairingId else {
                    ledgerCommitFailed = true
                    return snapshotResult(cancelledMidWay: false)
                }

                // 5a: 显式 CAS 翻态为 SYSTEM_CONFIRMED；任一失配或写盘 I/O 失败即 Fail-Closed，绝不越过确认态直接写账
                do {
                    try journalStore.promoteToSystemConfirmed(confirmedRecord)
                } catch {
                    ledgerCommitFailed = true
                    return snapshotResult(cancelledMidWay: false)
                }

                // 5b: 按精确版本幂等写账本并清槽；写账失败则保留已持久的 SYSTEM_CONFIRMED 停止后续批次，显式返回 ledgerCommitFailed = true
                do {
                    try ledgerCommitter.commitDeletedBatch(actuallyDeleted)
                    committedBatches += 1
                    try? journalStore.clear(matchingAttemptId: attemptId)
                    if batchFreedBytes > 0 {
                        onBatchCommitted?(batchFreedBytes)
                    }
                } catch {
                    ledgerCommitFailed = true
                    return snapshotResult(cancelledMidWay: false)
                }

                if Task.isCancelled {
                    return snapshotResult(cancelledMidWay: true)
                }
            }
        }

        return snapshotResult(cancelledMidWay: false)
    }

    private static func extractRequiredHashes(for batch: [SafeCleanupCandidate]) throws -> [String] {
        var ordered: [String] = []
        var seen: Set<String> = []
        for candidate in batch {
            guard !candidate.localIdentifier.isEmpty, !candidate.localIdentifier.hasPrefix("folder:") else {
                throw SafeCleanupError.invalidRequest("folder source candidate cannot enter cleanup")
            }
            guard SafeCleanupProto.isValidLowerHex64(candidate.primaryHash) else {
                throw SafeCleanupError.invalidRequest("invalid primary hash in cleanup batch")
            }
            if candidate.isLivePhoto {
                guard let companion = candidate.companionHash,
                      SafeCleanupProto.isValidLowerHex64(companion) else {
                    throw SafeCleanupError.reverificationFailed(missingCount: 1)
                }
            }
            for hash in candidate.hashesToVerify where seen.insert(hash).inserted {
                ordered.append(hash)
            }
        }
        guard !ordered.isEmpty else {
            throw SafeCleanupError.invalidRequest("empty hash list in cleanup batch")
        }
        return ordered
    }
}
