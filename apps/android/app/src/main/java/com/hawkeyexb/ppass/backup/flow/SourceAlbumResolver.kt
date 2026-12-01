package com.hawkeyexb.ppass.backup.flow

import android.content.Context
import com.hawkeyexb.ppass.backup.MediaScanner
import com.hawkeyexb.ppass.backup.folder.FolderRegistry
import com.hawkeyexb.ppass.backup.folder.isFolderId
import com.hawkeyexb.ppass.proto.FLOW_SOURCE_PICKED

/**
 * 解析一条待上传条目的来源相册名（`FlowFetchRequest.source_album`）：
 * - 手选单次传输（`FLOW_SOURCE_PICKED`）无来源相册，返回 null；
 * - SAF 素材文件夹按 [FolderRegistry] 的展示名返回；
 * - 系统相册按 `bucketId` 查缓存映射（按需刷新 MediaStore 相册列表）。
 */
internal class SourceAlbumResolver(
    private val lookupFolderName: (Long) -> String?,
    private val listMediaBuckets: () -> Map<Long, String>,
    private val clockMs: () -> Long = System::currentTimeMillis,
    private val cacheTtlMs: Long = 60_000L,
) {
    private val lock = Any()
    private var bucketNames: Map<Long, String> = emptyMap()
    private var loadedAtMs: Long = Long.MIN_VALUE

    fun resolve(request: DeliveryRequest): String? {
        if (request.source == FLOW_SOURCE_PICKED) return null
        val bucketId = request.details.snapshot.bucketId
        if (isFolderId(bucketId)) {
            return lookupFolderName(bucketId)?.trim()?.takeIf { it.isNotEmpty() }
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
        bucketNames[bucketId]?.trim()?.takeIf { it.isNotEmpty() }
    }

    companion object {
        fun forAndroid(context: Context, folderRegistry: FolderRegistry): SourceAlbumResolver =
            SourceAlbumResolver(
                lookupFolderName = { bucketId ->
                    folderRegistry.allRecords().firstOrNull { it.bucketId == bucketId }?.displayName
                },
                listMediaBuckets = {
                    MediaScanner(context.contentResolver)
                        .listBuckets()
                        .mapNotNull { b -> b.name?.trim()?.takeIf { it.isNotEmpty() }?.let { b.id to it } }
                        .toMap()
                },
            )
    }
}
