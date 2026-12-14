// #2367：L1 本地快照池与 L2 纯内存策略/资格投影层（0ms、无副作用、#2367 批量释放与 #2370 图库手动移除共享）。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.backup.SavedGalleryEntry
import com.hawkeyexb.ppass.backup.folder.isFolderId
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState

/** 资产不具备「安全从手机移除」资格时的结构化原因（供 #2370 与诊断单测复用）。 */
internal enum class CleanupIneligibleReason {
    /** 照片仅在电脑端，手机系统相册已无副本。 */
    NOT_PRESENT_ON_DEVICE,

    /** 授权素材文件夹（SAF 目录）无系统回收站语义，永不纳入移除。 */
    FOLDER_SOURCE,

    /** 尚未确认备份、包含去位置临时副本、本机已被编辑（版本/字节变更）或不在备份范围内。 */
    UNCONFIRMED_OR_EDITED,

    /** Android 8–10（API < 30）无系统 30 天回收站语义，严格屏蔽。 */
    UNSUPPORTED_OS,
}

/** L0 + L1 一次批读产出的全量本地候选池（进页只读 1 次，系统图库变更时增量刷新）。 */
internal data class CleanupLocalPool(
    val eligibleCandidates: List<CleanupCandidate>,
    val ineligibleReasonsByHash: Map<String, CleanupIneligibleReason> = emptyMap(),
    val capturedAtMs: Long,
) {
    companion object {
        val EMPTY = CleanupLocalPool(
            eligibleCandidates = emptyList(),
            ineligibleReasonsByHash = emptyMap(),
            capturedAtMs = 0L,
        )
    }
}

/** `#2370` 单张照片 O(1) 移除资格查询结果。 */
internal data class CleanupAssetEligibility(
    val hash: String,
    val isEligible: Boolean,
    val candidate: CleanupCandidate?,
    val releasableBytes: Long,
    val ineligibleReason: CleanupIneligibleReason?,
)

/** `#2370` 多选批量移除资格查询结果（自动剔除纯远端、素材文件夹与不可删项并按 mediaId 去重）。 */
internal data class CleanupBatchEligibility(
    val requestedCount: Int,
    val eligibleCandidates: List<CleanupCandidate>,
    val totalReleasableBytes: Long,
    val skippedCount: Int,
)

/**
 * L2 纯内存策略与资格投影层（0ms、无副作用、双入口共享）：
 * - 服务 `#2367` 批量释放页：[projectBatch] 切换释放范围（30 天前 / 7 天前 / 90 天前 / 全部已备份）与
 *   保护个人收藏开关时仅在内存过滤，零 MediaStore IO、零网络请求；
 * - 服务 `#2370` 图库单张/多选手动移除：[eligibilityForHash] / [batchEligibilityForHashes] 提供 O(1) 资格判定。
 */
internal class CleanupProjection(
    val pool: CleanupLocalPool,
    private val osSupported: Boolean = true,
) {
    private val candidatesByHash: Map<String, CleanupCandidate>
    private val candidatesByMediaId: Map<Long, CleanupCandidate>

    init {
        val byHash = LinkedHashMap<String, CleanupCandidate>(pool.eligibleCandidates.size)
        val byId = LinkedHashMap<Long, CleanupCandidate>(pool.eligibleCandidates.size)
        for (candidate in pool.eligibleCandidates) {
            byId[candidate.mediaId] = candidate
            if (!byHash.containsKey(candidate.hashKey)) {
                byHash[candidate.hashKey] = candidate
            }
        }
        candidatesByHash = byHash
        candidatesByMediaId = byId
    }

    /** `#2367` 批量释放页纯内存投影（0ms）：切换时间窗或收藏开关绝不回 Loading、绝不重扫。 */
    fun projectBatch(
        filter: CleanupFilter = CleanupFilter(),
        retention: CleanupRetention,
        protectFavorites: Boolean,
        nowMs: Long = pool.capturedAtMs,
    ): CleanupSelection {
        if (!osSupported) {
            return CleanupSelection(releasable = emptyList(), protected = emptyList())
        }
        val scoped = pool.eligibleCandidates.filter(filter::matches)
        return partitionCandidatesByPolicy(
            candidates = scoped,
            nowMs = nowMs,
            retention = retention,
            protectFavorites = protectFavorites,
        )
    }

    /** `#2370` O(1) 单张照片移除资格查询（仅校验硬安全门禁，不施加批量时间窗/收藏保护）。 */
    fun eligibilityForHash(hash: String): CleanupAssetEligibility {
        val key = hash.trim().lowercase()
        if (!osSupported) {
            return CleanupAssetEligibility(
                hash = key,
                isEligible = false,
                candidate = null,
                releasableBytes = 0L,
                ineligibleReason = CleanupIneligibleReason.UNSUPPORTED_OS,
            )
        }
        if (key.isEmpty()) {
            return CleanupAssetEligibility(
                hash = key,
                isEligible = false,
                candidate = null,
                releasableBytes = 0L,
                ineligibleReason = CleanupIneligibleReason.NOT_PRESENT_ON_DEVICE,
            )
        }
        val hit = candidatesByHash[key]
        if (hit != null) {
            return CleanupAssetEligibility(
                hash = key,
                isEligible = true,
                candidate = hit,
                releasableBytes = hit.bytes,
                ineligibleReason = null,
            )
        }
        return CleanupAssetEligibility(
            hash = key,
            isEligible = false,
            candidate = null,
            releasableBytes = 0L,
            ineligibleReason = pool.ineligibleReasonsByHash[key] ?: CleanupIneligibleReason.NOT_PRESENT_ON_DEVICE,
        )
    }

    /** `#2370` 多选照片移除资格批量判定（自动剔除纯远端/素材文件夹/不可删项并按 mediaId 去重）。 */
    fun batchEligibilityForHashes(hashes: Collection<String>): CleanupBatchEligibility {
        val chosen = ArrayList<CleanupCandidate>()
        val seenIds = HashSet<Long>()
        var totalBytes = 0L
        var skipped = 0
        for (raw in hashes) {
            val item = eligibilityForHash(raw)
            val candidate = item.candidate
            if (candidate == null) {
                skipped += 1
                continue
            }
            if (seenIds.add(candidate.mediaId)) {
                chosen += candidate
                totalBytes += candidate.bytes
            }
        }
        return CleanupBatchEligibility(
            requestedCount = hashes.size,
            eligibleCandidates = chosen,
            totalReleasableBytes = totalBytes,
            skippedCount = skipped,
        )
    }

    /** O(1) 按 MediaStore `_ID` 查询可移除候选。 */
    fun candidateForMediaId(mediaId: Long): CleanupCandidate? =
        if (osSupported) candidatesByMediaId[mediaId] else null

    /** 移除已成功移入回收站的条目，零延迟产出更新后的内存投影。 */
    fun withoutMediaIds(removedIds: Set<Long>): CleanupProjection {
        if (removedIds.isEmpty()) return this
        val remaining = pool.eligibleCandidates.filter { it.mediaId !in removedIds }
        return CleanupProjection(
            pool = pool.copy(eligibleCandidates = remaining),
            osSupported = osSupported,
        )
    }
}

/**
 * 纯函数构建 L1 全量候选池：严格执行全部硬安全门禁（备份范围、已确认且非去位置副本、排除素材文件夹、
 * 本机版本/字节未变更），同时记录不合规条目的结构化原因供 L2 O(1) 资格查询。
 */
internal fun buildCleanupLocalPool(
    nowMs: Long,
    scopeBucketIds: Set<Long>?,
    orders: List<Order>,
    orderMedia: Map<Long, CleanupMedia>,
    savedEntries: Map<String, SavedGalleryEntry>,
    savedMediaByUri: Map<String, CleanupMedia>,
    isFolder: (Long) -> Boolean = ::isFolderId,
): CleanupLocalPool {
    val picked = LinkedHashMap<Long, CleanupCandidate>()
    val reasons = LinkedHashMap<String, CleanupIneligibleReason>()
    val scope = scopeBucketIds?.takeIf { it.isNotEmpty() }

    fun recordReason(hash: String?, reason: CleanupIneligibleReason) {
        val key = hash?.trim()?.lowercase()?.takeIf { it.isNotEmpty() } ?: return
        reasons.putIfAbsent(key, reason)
    }

    for (order in orders) {
        val hash = order.contentHash?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
        if (isFolder(order.mediaId) || isFolder(order.bucketId)) {
            recordReason(hash, CleanupIneligibleReason.FOLDER_SOURCE)
            continue
        }
        if (scope == null || order.bucketId !in scope) {
            recordReason(hash, CleanupIneligibleReason.UNCONFIRMED_OR_EDITED)
            continue
        }
        if (order.state != OrderState.CONFIRMED || order.sourceMissing || order.locationRedacted || hash == null) {
            recordReason(hash, CleanupIneligibleReason.UNCONFIRMED_OR_EDITED)
            continue
        }
        val media = orderMedia[order.mediaId]
        if (media == null) {
            recordReason(hash, CleanupIneligibleReason.NOT_PRESENT_ON_DEVICE)
            continue
        }
        if (isFolder(media.mediaId)) {
            recordReason(hash, CleanupIneligibleReason.FOLDER_SOURCE)
            continue
        }
        if (media.bytes <= 0L || media.sourceVersion != order.sourceVersion) {
            recordReason(hash, CleanupIneligibleReason.UNCONFIRMED_OR_EDITED)
            continue
        }
        picked[media.mediaId] = CleanupCandidate(
            mediaId = media.mediaId,
            bucketId = media.bucketId,
            uri = media.uri,
            contentHash = hash,
            bytes = media.bytes,
            sourceVersion = media.sourceVersion,
            protectAnchorMs = maxOf(media.dateTakenMs, media.dateAddedMs),
            takenAtMs = media.dateTakenMs,
            isFavorite = media.isFavorite,
            origin = CleanupOrigin.BACKUP_LEDGER,
            mimeType = media.mimeType,
        )
    }

    for ((rawHash, entry) in savedEntries) {
        val hash = rawHash.trim().lowercase().takeIf { it.isNotEmpty() } ?: continue
        val media = savedMediaByUri[entry.uri]
        if (media == null) {
            recordReason(hash, CleanupIneligibleReason.NOT_PRESENT_ON_DEVICE)
            continue
        }
        if (isFolder(media.mediaId) || isFolder(media.bucketId)) {
            recordReason(hash, CleanupIneligibleReason.FOLDER_SOURCE)
            continue
        }
        if (media.bytes <= 0L || (entry.bytes > 0L && media.bytes != entry.bytes)) {
            recordReason(hash, CleanupIneligibleReason.UNCONFIRMED_OR_EDITED)
            continue
        }
        if (picked.containsKey(media.mediaId)) continue
        picked[media.mediaId] = CleanupCandidate(
            mediaId = media.mediaId,
            bucketId = media.bucketId,
            uri = entry.mediaStoreUri,
            contentHash = hash,
            bytes = media.bytes,
            sourceVersion = media.sourceVersion,
            protectAnchorMs = maxOf(media.dateTakenMs, media.dateAddedMs, entry.savedAtEpochMs),
            takenAtMs = media.dateTakenMs,
            isFavorite = media.isFavorite,
            origin = CleanupOrigin.SAVED_TO_GALLERY,
            mimeType = media.mimeType,
        )
    }

    val eligible = picked.values.sortedWith(compareBy({ it.protectAnchorMs }, { it.mediaId }))
    val eligibleHashes = eligible.mapTo(HashSet(eligible.size)) { it.hashKey }
    val filteredReasons = reasons.filterKeys { it !in eligibleHashes }
    return CleanupLocalPool(
        eligibleCandidates = eligible,
        ineligibleReasonsByHash = filteredReasons,
        capturedAtMs = nowMs,
    )
}

internal fun partitionCandidatesByPolicy(
    candidates: List<CleanupCandidate>,
    nowMs: Long,
    retention: CleanupRetention,
    protectFavorites: Boolean,
): CleanupSelection {
    val protected = ArrayList<ProtectedCleanup>()
    val releasable = ArrayList<CleanupCandidate>(candidates.size)
    for (candidate in candidates) {
        when {
            protectFavorites && candidate.isFavorite ->
                protected += ProtectedCleanup(candidate, CleanupProtection.FAVORITE)
            isProtectedByAge(nowMs, retention, candidate.protectAnchorMs) ->
                protected += ProtectedCleanup(candidate, CleanupProtection.AGE)
            else -> releasable += candidate
        }
    }
    releasable.sortWith(compareBy({ it.protectAnchorMs }, { it.mediaId }))
    protected.sortWith(compareBy({ it.candidate.protectAnchorMs }, { it.candidate.mediaId }))
    return CleanupSelection(releasable = releasable, protected = protected)
}
