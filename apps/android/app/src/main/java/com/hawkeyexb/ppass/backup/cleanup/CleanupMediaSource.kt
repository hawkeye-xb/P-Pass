// #1732 / M3 PR-3：按候选 mediaId 定向读取 MediaStore 元数据（不扫全库、不读文件字节）。
package com.hawkeyexb.ppass.backup.cleanup

import android.annotation.SuppressLint
import android.content.ContentResolver
import android.content.ContentUris
import android.content.Context
import android.database.ContentObserver
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import com.hawkeyexb.ppass.backup.flow.sourceVersionOf

/** 监听系统相册变更以触发 L1 本地快照增量刷新（封装在媒体层，UI 层保持 M.2 隔离）。 */
internal fun observeMediaStoreChanges(context: Context, onChanged: () -> Unit): AutoCloseable {
    val resolver = context.applicationContext.contentResolver
    val observer = object : ContentObserver(Handler(Looper.getMainLooper())) {
        override fun onChange(selfChange: Boolean) {
            onChanged()
        }
    }
    runCatching {
        resolver.registerContentObserver(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, true, observer)
        resolver.registerContentObserver(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, true, observer)
    }
    return AutoCloseable {
        runCatching { resolver.unregisterContentObserver(observer) }
    }
}

internal interface CleanupMediaSource {
    /** 只查给定的 `_ID`；已进回收站 / pending / 非图片视频的条目不会返回。读失败返回空表（fail-closed）。 */
    fun queryByIds(ids: Collection<Long>): Map<Long, CleanupMedia>

    /**
     * 专用不过滤 `IS_TRASHED` 核实探针（仅用于收到本批专属 `regKey` 的 `RESULT_OK` 后）：
     * 返回指定 `_ID` 中在 MediaStore 当前明确处于 `IS_TRASHED = 1` 的集合。
     * 缺失行（外部永久删除或查询失败）不列入返回集合（fail-closed）。
     */
    fun queryTrashedIds(ids: Collection<Long>): Set<Long> = emptySet()
}

/** `content://media/...` 才是 MediaStore 行；`file://` 旧存回项无法交给系统回收站。 */
internal fun isMediaStoreUri(uri: String): Boolean = uri.startsWith("content://media/")

/** 从 MediaStore content URI 末段取 `_ID`；解析不了返回 null。 */
internal fun mediaIdOfUri(uri: String): Long? {
    val parsed = runCatching { Uri.parse(uri).lastPathSegment?.toLongOrNull() }.getOrNull()
    // JVM 单测里 android.net.Uri 是桩；字符串口径与 content URI 完全一致，作为等价兜底。
    val raw = parsed ?: uri.substringAfterLast('/').toLongOrNull()
    return raw?.takeIf { it > 0L }
}

@SuppressLint("InlinedApi")
internal class AndroidCleanupMediaSource(
    context: Context,
    private val sdkInt: Int = Build.VERSION.SDK_INT,
) : CleanupMediaSource {
    private val resolver = context.applicationContext.contentResolver

    override fun queryByIds(ids: Collection<Long>): Map<Long, CleanupMedia> {
        val unique = ids.filter { it > 0L }.distinct()
        if (unique.isEmpty()) return emptyMap()
        val out = LinkedHashMap<Long, CleanupMedia>(unique.size)
        for (chunk in unique.chunked(BIND_CHUNK)) {
            val cursor = runCatching { resolver.query(collection(), projection(), selection(chunk), null, null) }
                .getOrNull() ?: continue
            cursor.use { c ->
                val idIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                val typeIdx = c.getColumnIndexOrThrow(MediaStore.Files.FileColumns.MEDIA_TYPE)
                val bucketIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns.BUCKET_ID)
                val sizeIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns.SIZE)
                val takenIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_TAKEN)
                val addedIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_ADDED)
                val modifiedIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_MODIFIED)
                val mimeIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns.MIME_TYPE)
                val favoriteIdx = if (sdkInt >= Build.VERSION_CODES.R) {
                    c.getColumnIndexOrThrow(MediaStore.MediaColumns.IS_FAVORITE)
                } else {
                    -1
                }
                while (c.moveToNext()) {
                    val id = c.getLong(idIdx)
                    val mediaType = c.getInt(typeIdx)
                    val isVideo = mediaType == MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO
                    val size = c.getLong(sizeIdx)
                    val dateModified = c.getLong(modifiedIdx)
                    out[id] = CleanupMedia(
                        mediaId = id,
                        uri = contentUriOf(id, isVideo).toString(),
                        bucketId = c.getLong(bucketIdx),
                        sourceVersion = sourceVersionOf(dateModified, size),
                        bytes = size,
                        dateTakenMs = c.getLong(takenIdx).coerceAtLeast(0L),
                        dateAddedMs = c.getLong(addedIdx).coerceAtLeast(0L) * 1000L,
                        isFavorite = favoriteIdx >= 0 && c.getInt(favoriteIdx) == 1,
                        mimeType = c.getString(mimeIdx) ?: if (isVideo) "video/*" else "image/*",
                    )
                }
            }
        }
        return out
    }

    override fun queryTrashedIds(ids: Collection<Long>): Set<Long> {
        if (sdkInt < Build.VERSION_CODES.R) return emptySet()
        val unique = ids.filter { it > 0L }.distinct()
        if (unique.isEmpty()) return emptySet()
        val trashed = LinkedHashSet<Long>(unique.size)
        val cols = arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.IS_TRASHED)
        for (chunk in unique.chunked(BIND_CHUNK)) {
            val args = Bundle().apply {
                putString(ContentResolver.QUERY_ARG_SQL_SELECTION, selectionIncludingTrashed(chunk))
                putInt(MediaStore.QUERY_ARG_MATCH_TRASHED, MediaStore.MATCH_INCLUDE)
                putInt(MediaStore.QUERY_ARG_MATCH_PENDING, MediaStore.MATCH_INCLUDE)
            }
            val cursor = runCatching { resolver.query(collection(), cols, args, null) }
                .getOrNull() ?: continue
            cursor.use { c ->
                val idIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                val trashedIdx = c.getColumnIndexOrThrow(MediaStore.MediaColumns.IS_TRASHED)
                while (c.moveToNext()) {
                    if (c.getInt(trashedIdx) == 1) {
                        trashed += c.getLong(idIdx)
                    }
                }
            }
        }
        return trashed
    }

    private fun collection(): Uri = MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL)

    private fun contentUriOf(id: Long, isVideo: Boolean): Uri =
        ContentUris.withAppendedId(
            if (isVideo) MediaStore.Video.Media.EXTERNAL_CONTENT_URI else MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            id,
        )

    private fun projection(): Array<String> = buildList {
        add(MediaStore.MediaColumns._ID)
        add(MediaStore.Files.FileColumns.MEDIA_TYPE)
        add(MediaStore.MediaColumns.BUCKET_ID)
        add(MediaStore.MediaColumns.SIZE)
        add(MediaStore.MediaColumns.DATE_TAKEN)
        add(MediaStore.MediaColumns.DATE_ADDED)
        add(MediaStore.MediaColumns.DATE_MODIFIED)
        add(MediaStore.MediaColumns.MIME_TYPE)
        if (sdkInt >= Build.VERSION_CODES.R) {
            add(MediaStore.MediaColumns.IS_FAVORITE)
            add(MediaStore.MediaColumns.GENERATION_MODIFIED)
        }
    }.toTypedArray()

    private fun selection(ids: List<Long>): String = buildString {
        // ids 全部来自 Long / longPathSegment，无注入面。
        append("${MediaStore.MediaColumns._ID} IN (${ids.joinToString(",")})")
        append(
            " AND ${MediaStore.Files.FileColumns.MEDIA_TYPE} IN (" +
                "${MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE}," +
                "${MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO})",
        )
        if (sdkInt >= Build.VERSION_CODES.R) {
            append(" AND ${MediaStore.MediaColumns.IS_TRASHED} = 0")
            append(" AND ${MediaStore.MediaColumns.IS_PENDING} = 0")
        }
    }

    /** 专用核实探针的 SQL 条件：显式不过滤 `IS_TRASHED`，仅限定 `_ID` 与图片/视频类型。 */
    private fun selectionIncludingTrashed(ids: List<Long>): String = buildString {
        append("${MediaStore.MediaColumns._ID} IN (${ids.joinToString(",")})")
        append(
            " AND ${MediaStore.Files.FileColumns.MEDIA_TYPE} IN (" +
                "${MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE}," +
                "${MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO})",
        )
    }

    private companion object {
        /** 避开 SQLite 999 绑定变量上限（这里直接拼 Long，仅控制语句长度）。 */
        const val BIND_CHUNK = 400
    }
}
