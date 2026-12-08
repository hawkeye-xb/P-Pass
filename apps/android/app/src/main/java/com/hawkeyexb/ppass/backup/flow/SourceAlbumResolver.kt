package com.hawkeyexb.ppass.backup.flow

import android.content.Context
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.MediaScanner
import com.hawkeyexb.ppass.backup.folder.FolderRecord
import com.hawkeyexb.ppass.backup.folder.FolderRegistry
import com.hawkeyexb.ppass.backup.folder.isFolderId
import com.hawkeyexb.ppass.backup.resolveAlbumDisplayName
import com.hawkeyexb.ppass.proto.FLOW_SOURCE_PICKED

/**
 * 解析一条待上传条目的来源相册名（`FlowFetchRequest.source_album`）：
 * - 手选单次传输（`FLOW_SOURCE_PICKED`）无来源相册，返回 null；
 * - SAF 素材文件夹按 [FolderRegistry] 的展示名返回（已登记但展示名为空时用 `unnamedAlbumName` 兜底）；
 * - 系统相册按目标 `bucketId` 定向查询 `BUCKET_DISPLAY_NAME` 并复用缓存（0 全机扫描，空名相册与备份范围页一致用 `unnamedAlbumName` 兜底）。
 */
internal class SourceAlbumResolver private constructor(
    private val lookupFolderName: (Long) -> String?,
    private val lookupMediaBuckets: (Long) -> Map<Long, String?>?,
    private val unnamedAlbumName: () -> String? = { null },
    private val clockMs: () -> Long = System::currentTimeMillis,
    private val cacheTtlMs: Long = 60_000L,
) {
    internal constructor(
        lookupFolderName: (Long) -> String?,
        listMediaBuckets: () -> Map<Long, String?>,
        unnamedAlbumName: () -> String? = { null },
        clockMs: () -> Long = System::currentTimeMillis,
        cacheTtlMs: Long = 60_000L,
    ) : this(
        lookupFolderName = lookupFolderName,
        lookupMediaBuckets = { listMediaBuckets() },
        unnamedAlbumName = unnamedAlbumName,
        clockMs = clockMs,
        cacheTtlMs = cacheTtlMs,
    )

    private data class CacheEntry(
        val exists: Boolean,
        val name: String?,
        val loadedAtMs: Long,
    )

    private val lock = Any()
    private val cache = HashMap<Long, CacheEntry>()

    fun resolve(request: DeliveryRequest): String? {
        if (request.source == FLOW_SOURCE_PICKED) return null
        val bucketId = request.details.snapshot.bucketId
        if (isFolderId(bucketId)) {
            val raw = lookupFolderName(bucketId) ?: return null
            return resolveAlbumDisplayName(raw, unnamedAlbumName())
        }
        return lookupMediaBucketName(bucketId)
    }

    private fun lookupMediaBucketName(bucketId: Long): String? {
        val now = clockMs()
        val cached = synchronized(lock) {
            cache[bucketId]?.takeIf { now - it.loadedAtMs < cacheTtlMs }
        }
        if (cached != null) {
            return if (cached.exists) resolveAlbumDisplayName(cached.name, unnamedAlbumName()) else null
        }
        val fetched = runCatching { lookupMediaBuckets(bucketId) }.getOrNull()
        val entry = synchronized(lock) {
            if (fetched != null) {
                val loadedAt = clockMs()
                for ((id, name) in fetched) {
                    cache[id] = CacheEntry(exists = true, name = name, loadedAtMs = loadedAt)
                }
                if (bucketId !in fetched) {
                    cache[bucketId] = CacheEntry(exists = false, name = null, loadedAtMs = loadedAt)
                }
            }
            cache[bucketId]
        } ?: return null
        return if (entry.exists) resolveAlbumDisplayName(entry.name, unnamedAlbumName()) else null
    }

    companion object {
        internal fun forSources(
            listFolders: () -> Iterable<FolderRecord>,
            listMediaBuckets: () -> Iterable<MediaScanner.Bucket>,
            unnamedAlbumName: () -> String,
            clockMs: () -> Long = System::currentTimeMillis,
            cacheTtlMs: Long = 60_000L,
        ): SourceAlbumResolver =
            SourceAlbumResolver(
                lookupFolderName = { bucketId ->
                    listFolders().firstOrNull { it.bucketId == bucketId }?.displayName
                },
                listMediaBuckets = {
                    listMediaBuckets().associate { b -> b.id to b.name }
                },
                unnamedAlbumName = unnamedAlbumName,
                clockMs = clockMs,
                cacheTtlMs = cacheTtlMs,
            )

        fun forAndroid(context: Context, folderRegistry: FolderRegistry): SourceAlbumResolver {
            val app = context.applicationContext
            return SourceAlbumResolver(
                lookupFolderName = { bucketId ->
                    folderRegistry.allRecords().firstOrNull { it.bucketId == bucketId }?.displayName
                },
                lookupMediaBuckets = { bucketId ->
                    MediaScanner(app.contentResolver).bucketDisplayNames(setOf(bucketId))
                },
                unnamedAlbumName = { app.getString(R.string.bucket_unnamed) },
            )
        }
    }
}
