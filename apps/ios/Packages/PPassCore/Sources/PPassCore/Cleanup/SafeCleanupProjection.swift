import Foundation

/// L0 + L1 汇聚后的全量本地快照池（进页一次批读，系统图库变更时增量刷新）。
/// 严禁在筛选切换时重读 PhotoKit 或发起网络请求，全部筛选投影基于本快照在内存完成（0ms）。
public struct SafeCleanupSnapshotPool: Equatable, Sendable {
    public let rawCandidates: [SafeCleanupRawCandidate]
    public let photoAccessDenied: Bool
    public let folderSummary: FolderCleanupSummary?
    public let capturedAtMs: Int64

    public init(
        rawCandidates: [SafeCleanupRawCandidate],
        photoAccessDenied: Bool = false,
        folderSummary: FolderCleanupSummary? = nil,
        capturedAtMs: Int64 = 0
    ) {
        self.rawCandidates = rawCandidates
        self.photoAccessDenied = photoAccessDenied
        self.folderSummary = folderSummary
        self.capturedAtMs = capturedAtMs
    }

    public static let empty = SafeCleanupSnapshotPool(
        rawCandidates: [],
        photoAccessDenied: false,
        folderSummary: nil,
        capturedAtMs: 0
    )
}

/// 单张资产不具备「安全从手机移除」资格时的结构化原因（供 `#2370` 与诊断单测复用）。
public enum SafeCleanupIneligibleReason: String, Equatable, Sendable {
    /// 照片仅在电脑端，手机系统相册已无副本（或已移除）。
    case notPresentOnDevice
    /// 授权素材文件夹（`folder:*`）无系统回收站语义，永不纳入移除。
    case folderSource
    /// 尚未确认备份、本机已被编辑（版本不匹配）或主图 hash 无效。
    case unconfirmedOrEdited
    /// 系统相册只读资产（`canPerform(.delete) == false`）。
    case cannotDelete
    /// 实况照片配对视频尚未完成备份确认。
    case incompleteLivePhoto
}

/// `#2370` 单张图 O(1) 移除资格查询结果。
public struct SafeCleanupAssetEligibility: Equatable, Sendable {
    public let hash: String
    public let isEligible: Bool
    public let candidate: SafeCleanupCandidate?
    public let releasableBytes: Int64
    public let ineligibleReason: SafeCleanupIneligibleReason?

    public init(
        hash: String,
        isEligible: Bool,
        candidate: SafeCleanupCandidate?,
        releasableBytes: Int64,
        ineligibleReason: SafeCleanupIneligibleReason?
    ) {
        self.hash = hash
        self.isEligible = isEligible
        self.candidate = candidate
        self.releasableBytes = max(0, releasableBytes)
        self.ineligibleReason = ineligibleReason
    }
}

/// `#2370` 多选批量移除资格查询结果（自动剔除纯远端、素材文件夹与不可删项）。
public struct SafeCleanupBatchEligibility: Equatable, Sendable {
    public let requestedCount: Int
    public let eligibleCandidates: [SafeCleanupCandidate]
    public let totalReleasableBytes: Int64
    public let skippedCount: Int

    public init(
        requestedCount: Int,
        eligibleCandidates: [SafeCleanupCandidate],
        totalReleasableBytes: Int64,
        skippedCount: Int
    ) {
        self.requestedCount = requestedCount
        self.eligibleCandidates = eligibleCandidates
        self.totalReleasableBytes = max(0, totalReleasableBytes)
        self.skippedCount = max(0, skippedCount)
    }
}

/// L2 纯内存策略与资格投影层（0ms、无副作用、双入口共享）：
/// - 服务 `#2367` 批量释放页：`projectBatch(scope:options:nowMs:)` 纯内存实时切换释放范围与保护收藏开关；
/// - 服务 `#2370` 图库单张/多选手动移除：`eligibility(forHash:)` / `batchEligibility(forHashes:)` O(1) 资格查询。
public struct SafeCleanupProjection: Equatable, Sendable {
    public let pool: SafeCleanupSnapshotPool

    private let candidatesByHash: [String: SafeCleanupCandidate]
    private let candidatesByLocalId: [String: SafeCleanupCandidate]
    private let ineligibleReasonByHash: [String: SafeCleanupIneligibleReason]

    public init(pool: SafeCleanupSnapshotPool) {
        self.pool = pool

        let unfiltered = SafeCleanupFilter.evaluate(
            rawCandidates: pool.rawCandidates,
            scope: .allInBackupScope,
            options: CleanupFilterOptions(protectionWindow: .all, includeFavorites: true),
            nowMs: pool.capturedAtMs
        )

        var byHash: [String: SafeCleanupCandidate] = [:]
        byHash.reserveCapacity(unfiltered.eligible.count)
        var byLocalId: [String: SafeCleanupCandidate] = [:]
        byLocalId.reserveCapacity(unfiltered.eligible.count)

        for candidate in unfiltered.eligible {
            byLocalId[candidate.localIdentifier] = candidate
            let normalizedPrimary = Self.normalizeHash(candidate.primaryHash)
            if byHash[normalizedPrimary] == nil {
                byHash[normalizedPrimary] = candidate
            }
            for hash in candidate.hashesToUnbind {
                let normalized = Self.normalizeHash(hash)
                if !normalized.isEmpty, byHash[normalized] == nil {
                    byHash[normalized] = candidate
                }
            }
        }

        // 记录硬门禁未通过资产的精确原因，便于 O(1) 解释为何不可从手机移除
        var reasons: [String: SafeCleanupIneligibleReason] = [:]
        for raw in pool.rawCandidates {
            guard let rawPrimary = raw.primaryHash else { continue }
            let key = Self.normalizeHash(rawPrimary)
            guard !key.isEmpty, byHash[key] == nil else { continue }

            let reason: SafeCleanupIneligibleReason
            if raw.isFolderSource || raw.sourceIdentifier.hasPrefix("folder:") || raw.localIdentifier.hasPrefix("folder:") {
                reason = .folderSource
            } else if !raw.orderConfirmed || raw.sourceMissing || !raw.sourceVersionMatches
                        || (raw.source == .savedToGallery && raw.hasAdjustmentData)
                        || !SafeCleanupProto.isValidLowerHex64(key) {
                reason = .unconfirmedOrEdited
            } else if !raw.canDelete {
                reason = .cannotDelete
            } else if raw.isLivePhoto && (!raw.companionConfirmed || raw.companionHash.map(SafeCleanupProto.isValidLowerHex64) != true) {
                reason = .incompleteLivePhoto
            } else {
                reason = .unconfirmedOrEdited
            }
            if reasons[key] == nil {
                reasons[key] = reason
            }
        }

        self.candidatesByHash = byHash
        self.candidatesByLocalId = byLocalId
        self.ineligibleReasonByHash = reasons
    }

    public var photoAccessDenied: Bool { pool.photoAccessDenied }
    public var folderSummary: FolderCleanupSummary? { pool.folderSummary }

    /// `#2367` 批量释放页纯内存投影（0ms）：切换「释放范围」或「保护个人收藏」时调用，零 IO、零网络。
    public func projectBatch(
        scope: SafeCleanupScope,
        options: CleanupFilterOptions,
        nowMs: Int64? = nil,
        calendar: Calendar = .current
    ) -> SafeCleanupFilterResult {
        SafeCleanupFilter.evaluate(
            rawCandidates: pool.rawCandidates,
            scope: scope,
            options: options,
            nowMs: nowMs ?? pool.capturedAtMs,
            calendar: calendar
        )
    }

    /// `#2370` O(1) 单张资产移除资格判定（不应用批量释放的时间窗与收藏保护，只校验硬安全门禁）。
    public func eligibility(forHash hash: String) -> SafeCleanupAssetEligibility {
        let key = Self.normalizeHash(hash)
        guard !key.isEmpty else {
            return SafeCleanupAssetEligibility(
                hash: key,
                isEligible: false,
                candidate: nil,
                releasableBytes: 0,
                ineligibleReason: .notPresentOnDevice
            )
        }
        if let candidate = candidatesByHash[key] {
            return SafeCleanupAssetEligibility(
                hash: key,
                isEligible: true,
                candidate: candidate,
                releasableBytes: candidate.estimatedBytes,
                ineligibleReason: nil
            )
        }
        return SafeCleanupAssetEligibility(
            hash: key,
            isEligible: false,
            candidate: nil,
            releasableBytes: 0,
            ineligibleReason: ineligibleReasonByHash[key] ?? .notPresentOnDevice
        )
    }

    /// `#2370` 多选资产移除资格批量判定（自动剔除纯远端/素材文件夹/不可删项并按 `localIdentifier` 去重）。
    public func batchEligibility(forHashes hashes: [String]) -> SafeCleanupBatchEligibility {
        var uniqueCandidates: [SafeCleanupCandidate] = []
        var seenLocalIds: Set<String> = []
        var totalBytes: Int64 = 0
        var skipped = 0

        for hash in hashes {
            let item = eligibility(forHash: hash)
            guard let candidate = item.candidate else {
                skipped += 1
                continue
            }
            if seenLocalIds.insert(candidate.localIdentifier).inserted {
                uniqueCandidates.append(candidate)
                totalBytes += candidate.estimatedBytes
            }
        }

        return SafeCleanupBatchEligibility(
            requestedCount: hashes.count,
            eligibleCandidates: uniqueCandidates,
            totalReleasableBytes: totalBytes,
            skippedCount: skipped
        )
    }

    /// O(1) 按系统相册 `localIdentifier` 查询可移除候选。
    public func candidate(forLocalIdentifier localIdentifier: String) -> SafeCleanupCandidate? {
        candidatesByLocalId[localIdentifier]
    }

    /// 移除已成功移入回收站的本机资产，零延迟产出更新后的内存投影（无需等待二次全量扫描）。
    public func removing(localIdentifiers: Set<String>) -> SafeCleanupProjection {
        guard !localIdentifiers.isEmpty else { return self }
        let remaining = pool.rawCandidates.filter { !localIdentifiers.contains($0.localIdentifier) }
        return SafeCleanupProjection(
            pool: SafeCleanupSnapshotPool(
                rawCandidates: remaining,
                photoAccessDenied: pool.photoAccessDenied,
                folderSummary: pool.folderSummary,
                capturedAtMs: pool.capturedAtMs
            )
        )
    }

    private static func normalizeHash(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
