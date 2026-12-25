// #1732 / M3 PR-3：手机端安全释放空间的纯逻辑候选筛选（无 Android 依赖，JVM 可直接单测）。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.backup.SavedGalleryEntry
import com.hawkeyexb.ppass.backup.folder.isFolderId
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState

/** 界面上的正向「释放范围」档位（90天前 / 30天前 / 7天前 / 全部，可释放容量严格单调递增）；[days] 为 null 表示「全部」。 */
internal enum class CleanupRetention(val days: Int?) {
    LAST_7(7),
    LAST_30(30),
    LAST_90(90),
    ALL(null),
    ;

    companion object {
        /** 产品定案：默认释放 30 天前已备份照片（保护最近 30 天）。 */
        val DEFAULT = LAST_30

        /** 界面分段控件展示顺序：90天前 / 30天前 / 7天前 / 全部（由远及近严格单调递增，默认选中 30天前）。 */
        val DISPLAY_ORDER: List<CleanupRetention> = listOf(LAST_90, LAST_30, LAST_7, ALL)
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
    /** Live Photo 伴随视频哈希（非空时主图与伴随视频必须双件显式通过实盘核验）。 */
    val companionHash: String? = null,
) {
    val hashKey: String get() = contentHash.trim().lowercase()

    val companionHashKey: String?
        get() = companionHash?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }

    /** 允许释放前必须在电脑实盘核验中全部显式命中 `verified` 的必需哈希列表。 */
    val requiredHashKeys: List<String>
        get() {
            val companion = companionHashKey
            return if (companion == null || companion == hashKey) {
                listOf(hashKey)
            } else {
                listOf(hashKey, companion)
            }
        }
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
    val pool = buildCleanupLocalPool(
        nowMs = nowMs,
        scopeBucketIds = scopeBucketIds,
        orders = orders,
        orderMedia = orderMedia,
        savedEntries = savedEntries,
        savedMediaByUri = savedMediaByUri,
        isFolder = isFolder,
    )
    return CleanupProjection(pool).projectBatch(
        retention = retention,
        protectFavorites = protectFavorites,
        nowMs = nowMs,
    )
}
