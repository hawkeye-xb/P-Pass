// #1732 / M3 PR-3：手机端安全释放空间的纯逻辑候选筛选（无 Android 依赖，JVM 可直接单测）。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.backup.SavedGalleryEntry
import com.hawkeyexb.ppass.backup.folder.isFolderId
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState

/** 界面上的「保留最近 N 天」档位；[days] 为 null 表示「全部」。 */
internal enum class CleanupRetention(val days: Int?) {
    LAST_7(7),
    LAST_30(30),
    LAST_90(90),
    ALL(null),
    ;

    companion object {
        /** 产品定案：默认保留最近 30 天。 */
        val DEFAULT = LAST_30
    }
}

/** 候选来源：备份账本已确认项，或经 P-Pass 存回系统相册的存回项。 */
internal enum class CleanupOrigin {
    BACKUP_LEDGER,
    SAVED_TO_GALLERY,
}

/**
 * 从 MediaStore 读到的候选元数据（只读元数据，不读文件）。
 *
 * [sourceVersion] 与 `flow.sourceVersionOf(dateModified, size)` 同一口径，用于确认本机资产未被编辑。
 * [dateTakenMs] 是 `DATE_TAKEN`（毫秒，0 = 未知）；[dateAddedMs] 是 `DATE_ADDED`（秒 × 1000）。
 */
internal data class CleanupMedia(
    val mediaId: Long,
    val uri: String,
    val bucketId: Long,
    val sourceVersion: String,
    val bytes: Long,
    val dateTakenMs: Long,
    val dateAddedMs: Long,
    val isFavorite: Boolean,
    val mimeType: String,
)

/** 一张可通过系统回收站释放的照片/视频。 */
internal data class CleanupCandidate(
    val mediaId: Long,
    val bucketId: Long,
    val uri: String,
    val contentHash: String,
    val bytes: Long,
    val sourceVersion: String,
    /** `max(DATE_TAKEN, DATE_ADDED)`；存回项再与 `savedAtEpochMs` 取最大（INV-M3-11）。 */
    val protectAnchorMs: Long,
    /** 原始拍摄时间（`DATE_TAKEN`，0 = 未知）；月分组内联入口按它过滤。 */
    val takenAtMs: Long,
    val isFavorite: Boolean,
    val origin: CleanupOrigin,
    val mimeType: String,
) {
    val hashKey: String get() = contentHash.trim().lowercase()
}

internal enum class CleanupProtection { AGE, FAVORITE }

internal data class ProtectedCleanup(
    val candidate: CleanupCandidate,
    val reason: CleanupProtection,
)

/** 候选筛选结果：默认勾选项与默认受保护项（用于界面如实说明「已自动保留」）。 */
internal data class CleanupSelection(
    val releasable: List<CleanupCandidate>,
    val protected: List<ProtectedCleanup>,
) {
    val protectedByAge: Int get() = protected.count { it.reason == CleanupProtection.AGE }
    val protectedByFavorite: Int get() = protected.count { it.reason == CleanupProtection.FAVORITE }
    val protectedCount: Int get() = protected.size
    val totalEligible: Int get() = releasable.size + protected.size
    val releasableBytes: Long get() = releasable.sumOf { it.bytes }
}

internal const val CLEANUP_DAY_MS = 24L * 60L * 60L * 1000L

/**
 * 默认保护判定：`now - protectAnchorTime < 保留天数` 时保护（INV-M3-11）。
 * 锚点缺失（0）按保护处理——时间不可判定时 fail-closed，绝不误删。
 */
internal fun isProtectedByAge(nowMs: Long, retention: CleanupRetention, protectAnchorMs: Long): Boolean {
    val days = retention.days ?: return false
    if (protectAnchorMs <= 0L) return true
    return nowMs - protectAnchorMs < days * CLEANUP_DAY_MS
}

/**
 * 候选来源并集（严格 1:1 对齐方案 §2.2）：
 * - `OrderStore`：范围相册内 `CONFIRMED && !sourceMissing && contentHash != null`，且系统相册现行
 *   `sourceVersion` 与已确认版本一致（被编辑过的自动排除）；排除素材文件夹。
 * - `SavedToGalleryStore`：只接受已由调用方经 `LocalLibraryPort` 验活（[savedMediaByUri] 为实际读到的
 *   MediaStore 行）且字节未变的存回项。
 *
 * [scopeBucketIds] 为当前已保存的备份范围；null/空集时 OrderStore 侧没有任何候选（严禁扫描未勾选相册）。
 */
internal fun selectCleanupCandidates(
    nowMs: Long,
    retention: CleanupRetention,
    protectFavorites: Boolean,
    scopeBucketIds: Set<Long>?,
    orders: List<Order>,
    orderMedia: Map<Long, CleanupMedia>,
    savedEntries: Map<String, SavedGalleryEntry>,
    savedMediaByUri: Map<String, CleanupMedia>,
    isFolder: (Long) -> Boolean = ::isFolderId,
): CleanupSelection {
    val picked = LinkedHashMap<Long, CleanupCandidate>()
    val scope = scopeBucketIds?.takeIf { it.isNotEmpty() }

    if (scope != null) {
        for (order in orders) {
            if (order.state != OrderState.CONFIRMED || order.sourceMissing) continue
            // 电脑手里可能仍是抹掉拍摄地点的副本（#843/#851），原图替换完成前绝不释放手机原图。
            if (order.locationRedacted) continue
            val hash = order.contentHash?.trim()?.lowercase()?.takeIf { it.isNotEmpty() } ?: continue
            if (isFolder(order.mediaId) || isFolder(order.bucketId)) continue
            if (order.bucketId !in scope) continue
            val media = orderMedia[order.mediaId] ?: continue
            if (isFolder(media.mediaId)) continue
            if (media.bytes <= 0L) continue
            // 本机已被编辑（裁剪/涂改）→ 版本不一致，等待重新备份，绝不进入释放候选。
            if (media.sourceVersion != order.sourceVersion) continue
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
    }

    for ((rawHash, entry) in savedEntries) {
        val hash = rawHash.trim().lowercase().takeIf { it.isNotEmpty() } ?: continue
        val media = savedMediaByUri[entry.uri] ?: continue
        if (isFolder(media.mediaId) || isFolder(media.bucketId)) continue
        if (media.bytes <= 0L) continue
        if (entry.bytes > 0L && media.bytes != entry.bytes) continue
        // 同一张照片已在备份账本候选里：保留备份来源，释放时按 hash 一并解绑存回账本。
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

    val protected = ArrayList<ProtectedCleanup>()
    val releasable = ArrayList<CleanupCandidate>(picked.size)
    for (candidate in picked.values) {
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
