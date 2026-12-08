package com.hawkeyexb.ppass.backup

import android.content.Context
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.flow.liveFlowRuntime
import com.hawkeyexb.ppass.backup.folder.FolderAccess
import com.hawkeyexb.ppass.backup.folder.FolderRecord
import com.hawkeyexb.ppass.backup.folder.isFolderId
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState

/**
 * 本机备份范围里一个已选相册/素材文件夹的快照（供「我的相册」在服务端尚无 `kind='source'` 记录时做镜像兜底）。
 */
internal data class LocalBackupAlbumSnapshot(
    val bucketId: Long,
    val name: String,
    val confirmedHashes: List<String>,
    val coverHash: String?,
)

/**
 * 规范化单个相册/文件夹的展示名：去除首尾空白；若为 null 或空白，使用 [unnamedName] 兜底
 * （对齐 `BucketScreen` 的 `R.string.bucket_unnamed` 口径）。
 */
internal fun resolveAlbumDisplayName(rawName: String?, unnamedName: String?): String? =
    rawName?.trim()?.takeIf { it.isNotEmpty() } ?: unnamedName?.trim()?.takeIf { it.isNotEmpty() }

/**
 * 从已登记 SAF 目录与 MediaStore 相册中收集已选 `selectedBucketIds` 的展示名映射。
 * 对系统 `BUCKET_DISPLAY_NAME = NULL` / 空白相册以及空白 SAF 展示名统一用 [unnamedName] 兜底，不再过滤丢弃。
 */
internal fun collectLocalBackupBucketNames(
    selectedBucketIds: Set<Long>,
    folderRecords: Iterable<FolderRecord>,
    mediaBuckets: Iterable<MediaScanner.Bucket>,
    unnamedName: String,
): Map<Long, String> = collectLocalBackupBucketNames(
    selectedBucketIds = selectedBucketIds,
    folderRecords = folderRecords,
    mediaBucketNames = mediaBuckets.associate { it.id to it.name },
    unnamedName = unnamedName,
)

internal fun collectLocalBackupBucketNames(
    selectedBucketIds: Set<Long>,
    folderRecords: Iterable<FolderRecord>,
    mediaBucketNames: Map<Long, String?>,
    unnamedName: String,
): Map<Long, String> {
    val names = HashMap<Long, String>()
    for (record in folderRecords) {
        if (record.bucketId in selectedBucketIds) {
            resolveAlbumDisplayName(record.displayName, unnamedName)?.let { names[record.bucketId] = it }
        }
    }
    for ((bucketId, rawName) in mediaBucketNames) {
        if (bucketId in selectedBucketIds) {
            resolveAlbumDisplayName(rawName, unnamedName)?.let { names[bucketId] = it }
        }
    }
    return names
}

/** 按目标 `bucketId` 缓存 `BUCKET_DISPLAY_NAME`（避免每次打开相册页触发全表扫描）。 */
internal class MediaBucketNameCache(
    private val clockMs: () -> Long = System::currentTimeMillis,
    private val ttlMs: Long = 60_000L,
) {
    private data class Entry(val exists: Boolean, val name: String?, val loadedAtMs: Long)

    private val lock = Any()
    private val cacheEntries = HashMap<Long, Entry>()

    fun resolve(
        bucketIds: Set<Long>,
        fetch: (Set<Long>) -> Map<Long, String?>?,
    ): Map<Long, String?> {
        if (bucketIds.isEmpty()) return emptyMap()
        val now = clockMs()
        val missing = synchronized(lock) {
            bucketIds.filter { id ->
                val e = cacheEntries[id]
                e == null || now - e.loadedAtMs >= ttlMs
            }.toSet()
        }
        val fetched = if (missing.isEmpty()) {
            null
        } else {
            runCatching { fetch(missing) }.getOrNull()
        }
        return synchronized(lock) {
            if (fetched != null) {
                val loadedAt = clockMs()
                for (id in missing) {
                    cacheEntries[id] = Entry(exists = id in fetched, name = fetched[id], loadedAtMs = loadedAt)
                }
            }
            buildMap {
                for (id in bucketIds) {
                    val e = cacheEntries[id]
                    if (e != null && e.exists) put(id, e.name)
                }
            }
        }
    }

    fun clear() = synchronized(lock) { cacheEntries.clear() }
}

private val localSourceBucketNameCache = MediaBucketNameCache()

internal fun clearLocalSourceBucketNameCache() = localSourceBucketNameCache.clear()

/**
 * 结合「已选 bucketIds + bucket 名称映射 + 本机已确认 orders」构建各来源相册的镜像快照：
 * - 纳入 `bucketIds` 中存在于 `bucketNames` 的相册/文件夹；名称为 null/空白时用 `unnamedName` 兜底，无有效兜底名时忽略；
 * - 同一 bucket 内已确认的 hash 去重并按最近 `updatedAtMs` 倒序排列，取首张作为封面。
 */
internal fun buildLocalBackupAlbumSnapshots(
    selectedBucketIds: Set<Long>,
    bucketNames: Map<Long, String?>,
    orders: Sequence<Order>,
    sinceSec: Long? = null,
    unnamedName: String? = null,
): List<LocalBackupAlbumSnapshot> {
    if (selectedBucketIds.isEmpty()) return emptyList()
    val byBucket = LinkedHashMap<Long, MutableList<Pair<Long, String>>>()
    for (order in orders) {
        if (order.state != OrderState.CONFIRMED) continue
        if (order.bucketId !in selectedBucketIds) continue
        if (sinceSec != null && order.dateAddedSec < sinceSec) continue
        val hash = order.contentHash?.takeIf { it.isNotBlank() } ?: continue
        byBucket.getOrPut(order.bucketId) { mutableListOf() }.add(order.updatedAtMs to hash)
    }
    return selectedBucketIds.mapNotNull { bucketId ->
        if (bucketId !in bucketNames) return@mapNotNull null
        val name = resolveAlbumDisplayName(bucketNames[bucketId], unnamedName) ?: return@mapNotNull null
        val orderedHashes = byBucket[bucketId]
            ?.sortedByDescending { it.first }
            ?.map { it.second }
            ?.distinct()
            .orEmpty()
        LocalBackupAlbumSnapshot(
            bucketId = bucketId,
            name = name,
            confirmedHashes = orderedHashes,
            coverHash = orderedHashes.firstOrNull(),
        )
    }.sortedWith(compareBy<LocalBackupAlbumSnapshot> { it.name.lowercase() }.thenBy { it.bucketId })
}

/**
 * 从当前 Android 上下文读取备份范围与已确认记录，构造本机来源相册镜像列表。
 * 运行在 IO 线程，UI 层只消费纯数据，不直接接触 MediaStore / ContentResolver（守 M.2）。
 */
internal fun loadLocalBackupAlbumSnapshots(context: Context): List<LocalBackupAlbumSnapshot> {
    val app = context.applicationContext
    val store = BackupScopeStore(app)
    val selected = (store.readScope() as? ScopeRead.Saved)?.ids ?: return emptyList()
    if (selected.isEmpty()) return emptyList()
    val sinceSec = store.sinceSec()
    val unnamedName = app.getString(R.string.bucket_unnamed)

    val folderRecords = FolderAccess.registry(app).allRecords()
    val selectedMediaIds = selected.filterNot(::isFolderId).toSet()
    val mediaBucketNames = if (selectedMediaIds.isNotEmpty()) {
        localSourceBucketNameCache.resolve(selectedMediaIds) { missing ->
            MediaScanner(app.contentResolver).bucketDisplayNames(missing)
        }
    } else {
        emptyMap()
    }
    val names = collectLocalBackupBucketNames(selected, folderRecords, mediaBucketNames, unnamedName)
    if (names.isEmpty()) return emptyList()
    val snapshots = liveFlowRuntime()?.store?.readCurrentOrders { seq ->
        buildLocalBackupAlbumSnapshots(selected, names, seq, sinceSec, unnamedName = unnamedName)
    }
    return snapshots ?: buildLocalBackupAlbumSnapshots(selected, names, emptySequence(), sinceSec, unnamedName = unnamedName)
}
