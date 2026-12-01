package com.hawkeyexb.ppass.backup

import android.content.Context
import com.hawkeyexb.ppass.backup.flow.liveFlowRuntime
import com.hawkeyexb.ppass.backup.folder.FolderAccess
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
 * 结合「已选 bucketIds + bucket 名称映射 + 本机已确认 orders」构建各来源相册的镜像快照：
 * - 仅纳入 `bucketIds` 中能解析出非空名称的相册/文件夹；
 * - 同一 bucket 内已确认的 hash 去重并按最近 `updatedAtMs` 倒序排列，取首张作为封面。
 */
internal fun buildLocalBackupAlbumSnapshots(
    selectedBucketIds: Set<Long>,
    bucketNames: Map<Long, String>,
    orders: Sequence<Order>,
    sinceSec: Long? = null,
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
        val name = bucketNames[bucketId]?.trim()?.takeIf { it.isNotEmpty() } ?: return@mapNotNull null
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

    val names = HashMap<Long, String>()
    for (record in FolderAccess.registry(app).allRecords()) {
        if (record.bucketId in selected) {
            record.displayName.trim().takeIf { it.isNotEmpty() }?.let { names[record.bucketId] = it }
        }
    }
    if (selected.any { !isFolderId(it) }) {
        runCatching { MediaScanner(app.contentResolver).listBuckets() }
            .getOrDefault(emptyList())
            .forEach { bucket ->
                if (bucket.id in selected) {
                    bucket.name?.trim()?.takeIf { it.isNotEmpty() }?.let { names[bucket.id] = it }
                }
            }
    }
    if (names.isEmpty()) return emptyList()
    val snapshots = liveFlowRuntime()?.store?.readCurrentOrders { seq ->
        buildLocalBackupAlbumSnapshots(selected, names, seq, sinceSec)
    }
    return snapshots ?: buildLocalBackupAlbumSnapshots(selected, names, emptySequence(), sinceSec)
}
