import Foundation

/// 时间保护窗口档位（默认保护最近 30 天）。
public enum CleanupProtectionWindow: Int, CaseIterable, Codable, Equatable, Sendable {
    case days7 = 7
    case days30 = 30
    case days90 = 90
    case all = 0

    public var protectionDays: Int? {
        self == .all ? nil : rawValue
    }
}

/// 候选筛选选项。
public struct CleanupFilterOptions: Equatable, Sendable {
    public var protectionWindow: CleanupProtectionWindow
    public var includeFavorites: Bool

    public init(
        protectionWindow: CleanupProtectionWindow = .days30,
        includeFavorites: Bool = false
    ) {
        self.protectionWindow = protectionWindow
        self.includeFavorites = includeFavorites
    }
}

/// 触发清理的作用域（禁止全局无范围以外或共享相册清理）。
public enum SafeCleanupScope: Equatable, Sendable {
    case allInBackupScope
    case month(year: Int, month: Int)
    case album(id: String)
}

/// 候选进入清理池的来源记录分类。
public enum SafeCleanupCandidateSource: String, Codable, Equatable, Sendable {
    case backedUpOrder
    case savedToGallery
    case both
}

/// 由本机数据库（`OrderStore` ∪ `SavedToGalleryStore`）与系统相册属性汇聚的原始候选记录。
public struct SafeCleanupRawCandidate: Equatable, Sendable {
    public let localIdentifier: String
    public let sourceIdentifier: String
    public let albumIdentifiers: [String]
    public let orderId: Int64?
    public let source: SafeCleanupCandidateSource
    public let primaryHash: String?
    public let extraSavedHashes: [String]
    public let orderConfirmed: Bool
    public let sourceMissing: Bool
    public let sourceVersionMatches: Bool
    public let isLivePhoto: Bool
    public let companionConfirmed: Bool
    public let companionHash: String?
    public let creationDateMs: Int64?
    public let savedAtMs: Int64?
    public let hasAdjustmentData: Bool
    public let modificationDateMs: Int64?
    public let isFavorite: Bool
    public let locallyAvailable: Bool
    public let canDelete: Bool
    public let estimatedBytes: Int64
    public let isFolderSource: Bool

    public init(
        localIdentifier: String,
        sourceIdentifier: String? = nil,
        albumIdentifiers: [String] = [],
        orderId: Int64? = nil,
        source: SafeCleanupCandidateSource,
        primaryHash: String?,
        extraSavedHashes: [String] = [],
        orderConfirmed: Bool,
        sourceMissing: Bool = false,
        sourceVersionMatches: Bool = true,
        isLivePhoto: Bool = false,
        companionConfirmed: Bool = false,
        companionHash: String? = nil,
        creationDateMs: Int64?,
        savedAtMs: Int64? = nil,
        hasAdjustmentData: Bool = false,
        modificationDateMs: Int64? = nil,
        isFavorite: Bool = false,
        locallyAvailable: Bool = true,
        canDelete: Bool = true,
        estimatedBytes: Int64 = 0,
        isFolderSource: Bool = false
    ) {
        self.localIdentifier = localIdentifier
        self.sourceIdentifier = sourceIdentifier ?? localIdentifier
        self.albumIdentifiers = albumIdentifiers
        self.orderId = orderId
        self.source = source
        self.primaryHash = primaryHash
        self.extraSavedHashes = extraSavedHashes
        self.orderConfirmed = orderConfirmed
        self.sourceMissing = sourceMissing
        self.sourceVersionMatches = sourceVersionMatches
        self.isLivePhoto = isLivePhoto
        self.companionConfirmed = companionConfirmed
        self.companionHash = companionHash
        self.creationDateMs = creationDateMs
        self.savedAtMs = savedAtMs
        self.hasAdjustmentData = hasAdjustmentData
        self.modificationDateMs = modificationDateMs
        self.isFavorite = isFavorite
        self.locallyAvailable = locallyAvailable
        self.canDelete = canDelete
        self.estimatedBytes = max(0, estimatedBytes)
        self.isFolderSource = isFolderSource
    }
}

/// 经过本地安全规则筛选后、准备送交 `asset.verify_present` 的候选项。
public struct SafeCleanupCandidate: Equatable, Sendable {
    public let localIdentifier: String
    public let orderIds: [Int64]
    public let source: SafeCleanupCandidateSource
    public let primaryHash: String
    public let hashesToUnbind: Set<String>
    public let isLivePhoto: Bool
    public let companionHash: String?
    public let protectAnchorTimeMs: Int64
    public let isFavorite: Bool
    public let locallyAvailable: Bool
    public let estimatedBytes: Int64

    public init(
        localIdentifier: String,
        orderIds: [Int64] = [],
        source: SafeCleanupCandidateSource,
        primaryHash: String,
        hashesToUnbind: Set<String>? = nil,
        isLivePhoto: Bool = false,
        companionHash: String? = nil,
        protectAnchorTimeMs: Int64 = 0,
        isFavorite: Bool = false,
        locallyAvailable: Bool = true,
        estimatedBytes: Int64 = 0
    ) {
        self.localIdentifier = localIdentifier
        self.orderIds = orderIds
        self.source = source
        self.primaryHash = primaryHash
        var unbind = hashesToUnbind ?? [primaryHash]
        unbind.insert(primaryHash)
        if let companionHash {
            unbind.insert(companionHash)
        }
        self.hashesToUnbind = unbind
        self.isLivePhoto = isLivePhoto
        self.companionHash = companionHash
        self.protectAnchorTimeMs = protectAnchorTimeMs
        self.isFavorite = isFavorite
        self.locallyAvailable = locallyAvailable
        self.estimatedBytes = max(0, estimatedBytes)
    }

    public var hashesToVerify: [String] {
        if isLivePhoto, let companionHash {
            return [primaryHash, companionHash]
        }
        return [primaryHash]
    }
}

/// `folder:*` 授权目录只读摘要（不参与安全释放删除，仅做状态展示）。
public struct FolderCleanupSummary: Equatable, Sendable {
    public let folderCount: Int
    public let localPhotoCount: Int
    public let backedUpCount: Int

    public init(folderCount: Int = 0, localPhotoCount: Int = 0, backedUpCount: Int = 0) {
        self.folderCount = folderCount
        self.localPhotoCount = localPhotoCount
        self.backedUpCount = backedUpCount
    }
}

/// 本地过滤结果及被保护/被排除项统计摘要。
public struct SafeCleanupFilterResult: Equatable, Sendable {
    public let eligible: [SafeCleanupCandidate]
    public let totalEstimatedBytes: Int64
    public let cloudOptimizedCount: Int
    public let favoriteIncludedCount: Int
    public let excludedByTimeWindowCount: Int
    public let excludedByFavoriteCount: Int
    public let excludedByCannotDeleteCount: Int
    public let excludedByIncompleteLivePhotoCount: Int
    public let excludedByUnconfirmedOrMissingCount: Int
    public let excludedByFolderSourceCount: Int

    public init(
        eligible: [SafeCleanupCandidate],
        totalEstimatedBytes: Int64,
        cloudOptimizedCount: Int,
        favoriteIncludedCount: Int,
        excludedByTimeWindowCount: Int,
        excludedByFavoriteCount: Int,
        excludedByCannotDeleteCount: Int,
        excludedByIncompleteLivePhotoCount: Int,
        excludedByUnconfirmedOrMissingCount: Int,
        excludedByFolderSourceCount: Int
    ) {
        self.eligible = eligible
        self.totalEstimatedBytes = totalEstimatedBytes
        self.cloudOptimizedCount = cloudOptimizedCount
        self.favoriteIncludedCount = favoriteIncludedCount
        self.excludedByTimeWindowCount = excludedByTimeWindowCount
        self.excludedByFavoriteCount = excludedByFavoriteCount
        self.excludedByCannotDeleteCount = excludedByCannotDeleteCount
        self.excludedByIncompleteLivePhotoCount = excludedByIncompleteLivePhotoCount
        self.excludedByUnconfirmedOrMissingCount = excludedByUnconfirmedOrMissingCount
        self.excludedByFolderSourceCount = excludedByFolderSourceCount
    }

    public var hasCloudOptimizedItems: Bool {
        cloudOptimizedCount > 0
    }

    public var totalExcludedCount: Int {
        excludedByTimeWindowCount
            + excludedByFavoriteCount
            + excludedByCannotDeleteCount
            + excludedByIncompleteLivePhotoCount
            + excludedByUnconfirmedOrMissingCount
            + excludedByFolderSourceCount
    }
}

/// 纯函数安全清理候选池合并与过滤器（`INV-5`、`INV-6`、`INV-M3-9`、`INV-M3-11`）。
public enum SafeCleanupFilter {
    private static let dayMs: Int64 = 86_400_000

    /// `INV-M3-11` 时间保护锚点：`max(creationDate, savedAt ?? 0, hasAdjustmentData ? modificationDate : 0)`。
    public static func protectAnchorTimeMs(
        creationDateMs: Int64?,
        savedAtMs: Int64?,
        hasAdjustmentData: Bool,
        modificationDateMs: Int64?
    ) -> Int64 {
        let creation = max(0, creationDateMs ?? 0)
        let saved = max(0, savedAtMs ?? 0)
        let modified = hasAdjustmentData ? max(0, modificationDateMs ?? 0) : 0
        return max(creation, saved, modified)
    }

    /// 评估候选集合：合并同一 `localIdentifier` 的多来源记录并执行全部硬门禁与保护策略。
    public static func evaluate(
        rawCandidates: [SafeCleanupRawCandidate],
        scope: SafeCleanupScope,
        options: CleanupFilterOptions,
        nowMs: Int64,
        calendar: Calendar = .current
    ) -> SafeCleanupFilterResult {
        var folderExcluded = 0
        var inScopeNonFolder: [SafeCleanupRawCandidate] = []

        for raw in rawCandidates {
            if raw.isFolderSource || raw.sourceIdentifier.hasPrefix("folder:") || raw.localIdentifier.hasPrefix("folder:") {
                if matchesScope(raw, scope: scope, calendar: calendar) {
                    folderExcluded += 1
                }
                continue
            }
            guard !raw.localIdentifier.isEmpty else { continue }
            guard matchesScope(raw, scope: scope, calendar: calendar) else { continue }
            inScopeNonFolder.append(raw)
        }

        let merged = mergeByLocalIdentifier(inScopeNonFolder)

        var eligible: [SafeCleanupCandidate] = []
        var totalBytes: Int64 = 0
        var cloudCount = 0
        var favoriteCount = 0
        var timeExcluded = 0
        var favoriteExcluded = 0
        var cannotDeleteExcluded = 0
        var incompleteLiveExcluded = 0
        var unconfirmedExcluded = 0

        let cutoffMs: Int64? = options.protectionWindow.protectionDays.map { days in
            nowMs - Int64(days) * dayMs
        }

        for item in merged {
            // 1. 来源至少存在一条已确认且未标失、源版本匹配、hash 有效的记录
            guard let primaryHash = item.primaryHash,
                  SafeCleanupProto.isValidLowerHex64(primaryHash),
                  item.hasEligibleSource else {
                unconfirmedExcluded += 1
                continue
            }

            // 2. INV-M3-9 可删除权限硬门禁（注意：从不跳过 locallyAvailable == false 的 iCloud 优化照片）
            guard item.canDelete else {
                cannotDeleteExcluded += 1
                continue
            }

            // 3. INV-5 实况照片必须主图 + 配对视频均已 CONFIRMED 且配对 hash 有效
            let validatedCompanionHash: String?
            if item.isLivePhoto {
                guard item.companionConfirmed,
                      let companionHash = item.companionHash,
                      SafeCleanupProto.isValidLowerHex64(companionHash) else {
                    incompleteLiveExcluded += 1
                    continue
                }
                validatedCompanionHash = companionHash
            } else {
                validatedCompanionHash = nil
            }

            // 4. INV-6 收藏默认保护
            if item.isFavorite && !options.includeFavorites {
                favoriteExcluded += 1
                continue
            }

            // 5. INV-M3-11 时间保护窗口
            let anchorMs = protectAnchorTimeMs(
                creationDateMs: item.creationDateMs,
                savedAtMs: item.savedAtMs,
                hasAdjustmentData: item.hasAdjustmentData,
                modificationDateMs: item.modificationDateMs
            )
            if let cutoffMs {
                if anchorMs <= 0 || anchorMs >= cutoffMs {
                    timeExcluded += 1
                    continue
                }
            }

            var unbind = Set(item.extraSavedHashes.filter(SafeCleanupProto.isValidLowerHex64))
            unbind.insert(primaryHash)
            if let validatedCompanionHash {
                unbind.insert(validatedCompanionHash)
            }

            let candidate = SafeCleanupCandidate(
                localIdentifier: item.localIdentifier,
                orderIds: item.orderIds,
                source: combinedSource(hasOrder: item.hasOrderSource, hasSaved: item.hasSavedSource),
                primaryHash: primaryHash,
                hashesToUnbind: unbind,
                isLivePhoto: item.isLivePhoto,
                companionHash: validatedCompanionHash,
                protectAnchorTimeMs: anchorMs,
                isFavorite: item.isFavorite,
                locallyAvailable: item.locallyAvailable,
                estimatedBytes: item.estimatedBytes
            )
            eligible.append(candidate)
            totalBytes += candidate.estimatedBytes
            if !candidate.locallyAvailable {
                cloudCount += 1
            }
            if candidate.isFavorite {
                favoriteCount += 1
            }
        }

        // 优先释放较老条目，保持结果确定性
        eligible.sort { lhs, rhs in
            if lhs.protectAnchorTimeMs != rhs.protectAnchorTimeMs {
                return lhs.protectAnchorTimeMs < rhs.protectAnchorTimeMs
            }
            return lhs.localIdentifier < rhs.localIdentifier
        }

        return SafeCleanupFilterResult(
            eligible: eligible,
            totalEstimatedBytes: totalBytes,
            cloudOptimizedCount: cloudCount,
            favoriteIncludedCount: favoriteCount,
            excludedByTimeWindowCount: timeExcluded,
            excludedByFavoriteCount: favoriteExcluded,
            excludedByCannotDeleteCount: cannotDeleteExcluded,
            excludedByIncompleteLivePhotoCount: incompleteLiveExcluded,
            excludedByUnconfirmedOrMissingCount: unconfirmedExcluded,
            excludedByFolderSourceCount: folderExcluded
        )
    }

    public static func combinedSource(hasOrder: Bool, hasSaved: Bool) -> SafeCleanupCandidateSource {
        if hasOrder && hasSaved { return .both }
        return hasSaved ? .savedToGallery : .backedUpOrder
    }

    private static func matchesScope(
        _ raw: SafeCleanupRawCandidate,
        scope: SafeCleanupScope,
        calendar: Calendar
    ) -> Bool {
        switch scope {
        case .allInBackupScope:
            return true
        case .album(let albumId):
            return raw.albumIdentifiers.contains(albumId)
        case .month(let year, let month):
            guard let creationDateMs = raw.creationDateMs, creationDateMs > 0 else {
                return false
            }
            let date = Date(timeIntervalSince1970: Double(creationDateMs) / 1000.0)
            let comps = calendar.dateComponents([.year, .month], from: date)
            return comps.year == year && comps.month == month
        }
    }

    private struct MergedRaw {
        let localIdentifier: String
        var orderIds: [Int64]
        var hasOrderSource: Bool
        var hasSavedSource: Bool
        var primaryHash: String?
        var extraSavedHashes: [String]
        var hasEligibleSource: Bool
        var isLivePhoto: Bool
        var companionConfirmed: Bool
        var companionHash: String?
        var creationDateMs: Int64?
        var savedAtMs: Int64?
        var hasAdjustmentData: Bool
        var modificationDateMs: Int64?
        var isFavorite: Bool
        var locallyAvailable: Bool
        var canDelete: Bool
        var estimatedBytes: Int64
    }

    private static func mergeByLocalIdentifier(_ items: [SafeCleanupRawCandidate]) -> [MergedRaw] {
        var orderKeys: [String] = []
        var map: [String: MergedRaw] = [:]

        for raw in items {
            let rawValidHash = raw.primaryHash.flatMap { SafeCleanupProto.isValidLowerHex64($0) ? $0 : nil }
            let rawEligible = raw.orderConfirmed && !raw.sourceMissing && raw.sourceVersionMatches && rawValidHash != nil
            let hasOrder = raw.source == .backedUpOrder || raw.source == .both
            let hasSaved = raw.source == .savedToGallery || raw.source == .both

            if var existing = map[raw.localIdentifier] {
                if let oid = raw.orderId, !existing.orderIds.contains(oid) {
                    existing.orderIds.append(oid)
                }
                existing.hasOrderSource = existing.hasOrderSource || hasOrder
                existing.hasSavedSource = existing.hasSavedSource || hasSaved

                if let validHash = rawValidHash, rawEligible {
                    if existing.primaryHash == nil {
                        existing.primaryHash = validHash
                    } else if existing.primaryHash != validHash {
                        existing.extraSavedHashes.append(validHash)
                    }
                } else if existing.primaryHash == nil, let rawPrimary = raw.primaryHash {
                    existing.primaryHash = rawPrimary
                }
                existing.extraSavedHashes.append(contentsOf: raw.extraSavedHashes)
                existing.hasEligibleSource = existing.hasEligibleSource || rawEligible
                existing.isLivePhoto = existing.isLivePhoto || raw.isLivePhoto
                existing.companionConfirmed = existing.companionConfirmed || raw.companionConfirmed
                if existing.companionHash == nil, let comp = raw.companionHash, SafeCleanupProto.isValidLowerHex64(comp) {
                    existing.companionHash = comp
                }
                existing.creationDateMs = maxOptional(existing.creationDateMs, raw.creationDateMs)
                existing.savedAtMs = maxOptional(existing.savedAtMs, raw.savedAtMs)
                existing.hasAdjustmentData = existing.hasAdjustmentData || raw.hasAdjustmentData
                existing.modificationDateMs = maxOptional(existing.modificationDateMs, raw.modificationDateMs)
                existing.isFavorite = existing.isFavorite || raw.isFavorite
                existing.locallyAvailable = existing.locallyAvailable && raw.locallyAvailable
                existing.canDelete = existing.canDelete && raw.canDelete
                existing.estimatedBytes = max(existing.estimatedBytes, raw.estimatedBytes)
                map[raw.localIdentifier] = existing
            } else {
                orderKeys.append(raw.localIdentifier)
                var extras = raw.extraSavedHashes
                if let validHash = rawValidHash {
                    extras.append(validHash)
                }
                map[raw.localIdentifier] = MergedRaw(
                    localIdentifier: raw.localIdentifier,
                    orderIds: raw.orderId.map { [$0] } ?? [],
                    hasOrderSource: hasOrder,
                    hasSavedSource: hasSaved,
                    primaryHash: rawValidHash ?? raw.primaryHash,
                    extraSavedHashes: extras,
                    hasEligibleSource: rawEligible,
                    isLivePhoto: raw.isLivePhoto,
                    companionConfirmed: raw.companionConfirmed,
                    companionHash: raw.companionHash,
                    creationDateMs: raw.creationDateMs,
                    savedAtMs: raw.savedAtMs,
                    hasAdjustmentData: raw.hasAdjustmentData,
                    modificationDateMs: raw.modificationDateMs,
                    isFavorite: raw.isFavorite,
                    locallyAvailable: raw.locallyAvailable,
                    canDelete: raw.canDelete,
                    estimatedBytes: raw.estimatedBytes
                )
            }
        }

        return orderKeys.compactMap { map[$0] }
    }

    private static func maxOptional(_ lhs: Int64?, _ rhs: Int64?) -> Int64? {
        switch (lhs, rhs) {
        case (.none, .none): return nil
        case (.some(let a), .none): return a
        case (.none, .some(let b)): return b
        case (.some(let a), .some(let b)): return max(a, b)
        }
    }
}
