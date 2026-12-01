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
 * - 系统相册按 `bucketId` 查缓存映射（按需刷新 MediaStore 相册列表，空名相册与备份范围页一致用 `unnamedAlbumName` 兜底）。
 */
internal class SourceAlbumResolver(
    private val lookupFolderName: (Long) -> String?,
    private val listMediaBuckets: () -> Map<Long, String?>,
    private val unnamedAlbumName: () -> String? = { null },
    private val clockMs: () -> Long = System::currentTimeMillis,
    private val cacheTtlMs: Long = 60_000L,
) {
    private val lock = Any()
    private var bucketNames: Map<Long, String?> = emptyMap()
    private var loadedAtMs: Long = Long.MIN_VALUE

    fun resolve(request: DeliveryRequest): String? {
        if (request.source == FLOW_SOURCE_PICKED) return null
        val bucketId = request.details.snapshot.bucketId
        if (isFolderId(bucketId)) {
            val raw = lookupFolderName(bucketId) ?: return null
            return resolveAlbumDisplayName(raw, unnamedAlbumName())
        }
        return lookupMediaBucketName(bucketId)
    }

    private fun lookupMediaBucketName(bucketId: Long): String? = synchronized(lock) {
        val now = clockMs()
        val stale = loadedAtMs == Long.MIN_VALUE || now - loadedAtMs >= cacheTtlMs
        if (stale || bucketId !in bucketNames) {
            runCatching { listMediaBuckets() }.getOrNull()?.let { refreshed ->
                bucketNames = refreshed
                loadedAtMs = now
            }
        }
        if (bucketId !in bucketNames) return@synchronized null
        resolveAlbumDisplayName(bucketNames[bucketId], unnamedAlbumName())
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

        fun forAndroid(context: Context, folderRegistry: FolderRegistry): SourceAlbumResolver =
            forSources(
                listFolders = { folderRegistry.allRecords() },
                listMediaBuckets = { MediaScanner(context.contentResolver).listBuckets() },
                unnamedAlbumName = { context.getString(R.string.bucket_unnamed) },
            )
    }
}
