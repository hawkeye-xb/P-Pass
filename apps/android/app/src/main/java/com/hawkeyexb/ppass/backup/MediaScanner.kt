// MediaStore incremental enumeration: uses GENERATION_MODIFIED on API 30+, falling back to DATE_ADDED below API 30.
package com.hawkeyexb.ppass.backup

import android.content.ContentResolver
import android.content.ContentUris
import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.MediaStore
import android.util.Size
import com.hawkeyexb.ppass.io.atomicReplace
import com.hawkeyexb.ppass.backup.order.mediaStoreScopeTimeSelection
import java.io.File

data class MediaItem(
    val uri: Uri,
    val displayName: String,
    val mimeType: String,
    val bytes: Long,
    /** Volume generation (API 30+) or DATE_ADDED seconds (fallback). */
    val generation: Long,
    /** MediaStore DATE_MODIFIED (seconds, all API levels). */
    val dateModified: Long,
    /** 所属 MediaStore 相册 ID（随记录带入确认缓存以支持按范围计数）。 */
    val bucketId: Long?,
)

data class ScanResult(
    val items: List<MediaItem>,
    /** 仅在对应条目提交完成后方可持久化的新水位。 */
    val nextWatermark: Long,
)

/** MediaStore may omit or blank an album name; preserve that missing metadata. */
internal fun bucketNameOrNull(name: String?): String? = name?.takeIf { it.isNotBlank() }

fun decodeBucketCover(
    context: Context,
    uri: Uri,
    size: Size,
): Bitmap? = runCatching {
    if (Build.VERSION.SDK_INT >= 29) {
        context.contentResolver.loadThumbnail(uri, size, null)
    } else {
        null
    }
}.getOrNull()

class MediaScanner(
    private val resolver: ContentResolver?,
    private val mediaCollections: () -> List<Uri> = DEFAULT_MEDIA_COLLECTIONS,
) {
    // resolver 可空以便空集分支在不触碰 ContentResolver 的 JVM 单测下早退；真实查询先 checkNotNull。

    private fun requireResolver(): ContentResolver =
        checkNotNull(resolver) { "MediaScanner requires a ContentResolver" }

    /** 查询单个 [bucketId] 的至多一行记录（优先用系统 LIMIT 1 减少游标与 Binder 开销）。 */
    private fun queryOneBucketRow(
        collection: Uri,
        projection: Array<String>,
        bucketId: Long,
    ): android.database.Cursor? {
        val selection = "${MediaStore.MediaColumns.BUCKET_ID} = ?"
        val selectionArgs = arrayOf(bucketId.toString())
        val currentResolver = requireResolver()
        return when {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.R -> {
                val queryArgs = Bundle().apply {
                    putString(ContentResolver.QUERY_ARG_SQL_SELECTION, selection)
                    putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, selectionArgs)
                    putInt(ContentResolver.QUERY_ARG_LIMIT, 1)
                }
                currentResolver.query(collection, projection, queryArgs, null)
            }
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.O -> {
                val limited = collection.buildUpon().appendQueryParameter("limit", "1").build()
                currentResolver.query(limited, projection, selection, selectionArgs, null)
            }
            else -> currentResolver.query(collection, projection, selection, selectionArgs, null)
        }
    }

    /**
     * 仅校验 [bucketIds] 中哪些相册在 MediaStore 仍存在（不扫描全机照片、不取封面/相机标记）。
     * 空集直接返回 `emptySet()`；若存在未命中项且对应查询返回 null 游标，返回 null 表示当前不可判定。
     */
    fun existingBucketIds(bucketIds: Set<Long>): Set<Long>? {
        if (bucketIds.isEmpty()) return emptySet()
        val collections = mediaCollections()
        val projection = arrayOf(MediaStore.MediaColumns._ID)
        val existing = HashSet<Long>(bucketIds.size)
        for (bucketId in bucketIds) {
            var found = false
            var sawNullCursor = false
            for (collection in collections) {
                val cursor = queryOneBucketRow(collection, projection, bucketId)
                if (cursor == null) {
                    sawNullCursor = true
                    continue
                }
                found = cursor.use { it.moveToFirst() }
                if (found) break
            }
            if (found) {
                existing += bucketId
            } else if (sawNullCursor) {
                return null
            }
        }
        return existing
    }

    /**
     * 按目标 [bucketIds] 定向查询 `BUCKET_DISPLAY_NAME`（0 全表扫）。
     * 返回映射中仅包含实际存在于 MediaStore 的 bucketId；空白/缺失名称保留为 null。
     * 若存在未命中项且对应查询返回 null 游标（临时失败），返回 null 表示当前不可判定，防止调用方误写入负缓存。
     */
    fun bucketDisplayNames(bucketIds: Set<Long>): Map<Long, String?>? {
        if (bucketIds.isEmpty()) return emptyMap()
        val collections = mediaCollections()
        val projection = arrayOf(MediaStore.MediaColumns.BUCKET_DISPLAY_NAME)
        val result = LinkedHashMap<Long, String?>(bucketIds.size)
        for (bucketId in bucketIds) {
            var matched = false
            var resolvedName: String? = null
            var sawNullCursor = false
            for (collection in collections) {
                val cursor = queryOneBucketRow(collection, projection, bucketId)
                if (cursor == null) {
                    sawNullCursor = true
                    continue
                }
                cursor.use { cur ->
                    if (cur.moveToFirst()) {
                        matched = true
                        val idx = cur.getColumnIndex(MediaStore.MediaColumns.BUCKET_DISPLAY_NAME)
                        resolvedName = idx.takeIf { it >= 0 && !cur.isNull(it) }?.let { bucketNameOrNull(cur.getString(it)) }
                    }
                }
                if (matched) break
            }
            if (matched) {
                result[bucketId] = resolvedName
            } else if (sawNullCursor) {
                return null
            }
        }
        return result
    }

    /** A photo/video album (MediaStore bucket) with its item count and latest cover URI. */
    data class Bucket(
        val id: Long,
        val name: String?,
        val count: Int,
        val coverUri: Uri? = null,
        /** 是否系统相机相册（首次选范围默认勾选，首页空态据此提示）。 */
        val isCamera: Boolean = false,
    )

    /** All albums, each with a total item count (photos+videos); empty bucket names remain null. */
    fun listBuckets(): List<Bucket> {
        val byId = LinkedHashMap<Long, MutableList<String?>>()
        val coverUri = mutableMapOf<Long, Uri>()
        val coverDate = mutableMapOf<Long, Long>()
        val camera = mutableSetOf<Long>()
        // RELATIVE_PATH 自 API 29 引入（minSdk 26），更早系统回退读 `_data`。
        @Suppress("DEPRECATION")
        val pathColumn = if (Build.VERSION.SDK_INT >= 29) MediaStore.MediaColumns.RELATIVE_PATH else MediaStore.MediaColumns.DATA
        for (collection in mediaCollections()) {
            val projection = arrayOf(
                MediaStore.MediaColumns._ID,
                MediaStore.MediaColumns.BUCKET_ID,
                MediaStore.MediaColumns.BUCKET_DISPLAY_NAME,
                MediaStore.MediaColumns.DATE_ADDED,
                pathColumn,
            )
            requireResolver().query(collection, projection, null, null, null)?.use { cur ->
                val pathIdx = cur.getColumnIndex(pathColumn)
                val idIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                val bucketIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.BUCKET_ID)
                val nameIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.BUCKET_DISPLAY_NAME)
                val dateIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_ADDED)
                while (cur.moveToNext()) {
                    val id = cur.getLong(bucketIdx)
                    val name = bucketNameOrNull(cur.getString(nameIdx))
                    byId.getOrPut(id) { mutableListOf() }.add(name)
                    if (id !in camera && pathIdx >= 0) {
                        val path = cur.getString(pathIdx)
                        val cameraRow = if (Build.VERSION.SDK_INT >= 29) isCameraPath(path, null) else isCameraPath(null, path)
                        if (cameraRow) camera += id
                    }
                    val date = cur.getLong(dateIdx)
                    if (date > (coverDate[id] ?: -1L)) {
                        coverDate[id] = date
                        coverUri[id] = ContentUris.withAppendedId(collection, cur.getLong(idIdx))
                    }
                }
            }
        }
        return byId.map { (id, names) -> Bucket(id, names.first(), names.size, coverUri[id], isCamera = id in camera) }
            .sortedBy { it.name?.lowercase().orEmpty() }
    }

    /** All photos+videos newer than [watermark] within [bucketIds] (null = everything), oldest-first. */
    fun scanSince(watermark: Long, bucketIds: Set<Long>? = null): ScanResult {
        // 空集直接返回且不推进水位，同时避开空 `IN ()` SQL 语法错误。
        if (bucketIds != null && bucketIds.isEmpty()) {
            return ScanResult(emptyList(), watermark)
        }
        val items = mutableListOf<MediaItem>()
        var maxGen = watermark
        for ((collection, isVideo) in listOf(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI to false,
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI to true,
        )) {
            val genCol = if (Build.VERSION.SDK_INT >= 30) {
                MediaStore.MediaColumns.GENERATION_MODIFIED
            } else {
                MediaStore.MediaColumns.DATE_ADDED
            }
            val projection = arrayOf(
                MediaStore.MediaColumns._ID,
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.MIME_TYPE,
                MediaStore.MediaColumns.SIZE,
                genCol,
                MediaStore.MediaColumns.DATE_MODIFIED,
                MediaStore.MediaColumns.BUCKET_ID,
            )
            val where = buildString {
                append("$genCol > ?")
                if (!bucketIds.isNullOrEmpty()) {
                    append(" AND ${MediaStore.MediaColumns.BUCKET_ID} IN (")
                    append(bucketIds.joinToString(","))
                    append(")")
                }
            }
            requireResolver().query(
                collection, projection, where, arrayOf(watermark.toString()),
                "$genCol ASC",
            )?.use { cur ->
                val idIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                val nameIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.DISPLAY_NAME)
                val mimeIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.MIME_TYPE)
                val sizeIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.SIZE)
                val genIdx = cur.getColumnIndexOrThrow(genCol)
                val modifiedIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_MODIFIED)
                val bucketIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.BUCKET_ID)
                while (cur.moveToNext()) {
                    val gen = cur.getLong(genIdx)
                    if (gen > maxGen) maxGen = gen
                    items.add(
                        MediaItem(
                            uri = ContentUris.withAppendedId(collection, cur.getLong(idIdx)),
                            displayName = cur.getString(nameIdx) ?: "unnamed",
                            mimeType = cur.getString(mimeIdx)
                                ?: if (isVideo) "video/*" else "image/*",
                            bytes = cur.getLong(sizeIdx),
                            generation = gen,
                            dateModified = cur.getLong(modifiedIdx),
                            bucketId = if (cur.isNull(bucketIdx)) null else cur.getLong(bucketIdx),
                        )
                    )
                }
            }
        }
        items.sortBy { it.generation }
        return ScanResult(items, maxGen)
    }

    /**
     * 查询已选相册内水位以下的条目元数据（捕获移入相册但 generation 未更新的老照片），不返回或推进水位。
     * 仅投影元数据交由 [planScopeBackfill] 按 `files` / 哈希缓存筛出未备份条目（返回集不许全量哈希）。
     */
    fun scanScopeBelow(watermark: Long, bucketIds: Set<Long>?): List<MediaItem> {
        if (bucketIds.isNullOrEmpty() || watermark <= 0L) return emptyList()
        val items = mutableListOf<MediaItem>()
        for ((collection, isVideo) in listOf(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI to false,
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI to true,
        )) {
            val genCol = if (Build.VERSION.SDK_INT >= 30) {
                MediaStore.MediaColumns.GENERATION_MODIFIED
            } else {
                MediaStore.MediaColumns.DATE_ADDED
            }
            val projection = arrayOf(
                MediaStore.MediaColumns._ID,
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.MIME_TYPE,
                MediaStore.MediaColumns.SIZE,
                genCol,
                MediaStore.MediaColumns.DATE_MODIFIED,
                MediaStore.MediaColumns.BUCKET_ID,
            )
            // bucketIds 是由 BackupScopeStore.toLongOrNull 解析出的 Long，拼进 IN () 无 SQL 注入面。
            val where = "$genCol <= ? AND " +
                "${MediaStore.MediaColumns.BUCKET_ID} IN (${bucketIds.joinToString(",")})"
            requireResolver().query(
                collection, projection, where, arrayOf(watermark.toString()), "$genCol ASC",
            )?.use { cur ->
                val idIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                val nameIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.DISPLAY_NAME)
                val mimeIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.MIME_TYPE)
                val sizeIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.SIZE)
                val genIdx = cur.getColumnIndexOrThrow(genCol)
                val modifiedIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_MODIFIED)
                val bucketIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.BUCKET_ID)
                while (cur.moveToNext()) {
                    items.add(
                        MediaItem(
                            uri = ContentUris.withAppendedId(collection, cur.getLong(idIdx)),
                            displayName = cur.getString(nameIdx) ?: "unnamed",
                            mimeType = cur.getString(mimeIdx)
                                ?: if (isVideo) "video/*" else "image/*",
                            bytes = cur.getLong(sizeIdx),
                            generation = cur.getLong(genIdx),
                            dateModified = cur.getLong(modifiedIdx),
                            bucketId = if (cur.isNull(bucketIdx)) null else cur.getLong(bucketIdx),
                        )
                    )
                }
            }
        }
        return items
    }

    /**
     * 当前扫描范围的全量 count。projection 只取 `_ID` 读 `cursor.count`：三星等 scoped storage
     * provider 拒绝 projection 里的 SQL `count(*)` 并直接抛异常崩溃。
     */
    fun countAll(bucketIds: Set<Long>? = null, sinceSec: Long? = null): Long {
        if (bucketIds != null && bucketIds.isEmpty()) return 0L
        var total = 0L
        for (collection in mediaCollections()) {
            // 与引擎同一条范围时间：拍摄时间优先，缺失才回退 DATE_MODIFIED。
            val where = listOfNotNull(
                bucketIds?.takeIf { it.isNotEmpty() }?.let { "${MediaStore.MediaColumns.BUCKET_ID} IN (${it.joinToString(",")})" },
                sinceSec?.let(::mediaStoreScopeTimeSelection),
            ).takeIf { it.isNotEmpty() }?.joinToString(" AND ")
            requireResolver().query(
                collection,
                arrayOf(MediaStore.MediaColumns._ID),
                where,
                null,
                null,
            )?.use { cur -> total += cur.count.toLong() }
        }
        return total
    }

    /** 返回 MediaStore 现存所有图片/视频 content URI（仅投影 `_ID`，供哈希缓存清理孤儿）。 */
    fun allItemUris(): Set<String> {
        val uris = mutableSetOf<String>()
        for (collection in listOf(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
        )) {
            requireResolver().query(
                collection,
                arrayOf(MediaStore.MediaColumns._ID),
                null,
                null,
                null,
            )?.use { cur ->
                val idIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                while (cur.moveToNext()) {
                    uris.add(ContentUris.withAppendedId(collection, cur.getLong(idIdx)).toString())
                }
            }
        }
        return uris
    }

    /**
     * 按 fileKey 定向取回 MediaStore 记录（只查指定 `_ID`）；重建的 URI 必须与原 key 字符串全等，
     * 避免 images/video 两个集合 `_ID` 撞车。
     */
    fun itemsByKeys(keys: Set<String>): List<MediaItem> {
        if (keys.isEmpty()) return emptyList()
        val items = mutableListOf<MediaItem>()
        for ((collection, isVideo) in listOf(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI to false,
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI to true,
        )) {
            val ids = mediaIdsOf(keys, collection.toString())
            if (ids.isEmpty()) continue
            val genCol = if (Build.VERSION.SDK_INT >= 30) {
                MediaStore.MediaColumns.GENERATION_MODIFIED
            } else {
                MediaStore.MediaColumns.DATE_ADDED
            }
            val projection = arrayOf(
                MediaStore.MediaColumns._ID,
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.MIME_TYPE,
                MediaStore.MediaColumns.SIZE,
                genCol,
                MediaStore.MediaColumns.DATE_MODIFIED,
                MediaStore.MediaColumns.BUCKET_ID,
            )
            // ids 来自纯数字校验的 mediaIdsOf，无注入风险。
            val where = "${MediaStore.MediaColumns._ID} IN (${ids.joinToString(",")})"
            requireResolver().query(collection, projection, where, null, null)?.use { cur ->
                val idIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                val nameIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.DISPLAY_NAME)
                val mimeIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.MIME_TYPE)
                val sizeIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.SIZE)
                val genIdx = cur.getColumnIndexOrThrow(genCol)
                val modifiedIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_MODIFIED)
                val bucketIdx = cur.getColumnIndexOrThrow(MediaStore.MediaColumns.BUCKET_ID)
                while (cur.moveToNext()) {
                    val uri = ContentUris.withAppendedId(collection, cur.getLong(idIdx))
                    if (uri.toString() !in keys) continue
                    items.add(
                        MediaItem(
                            uri = uri,
                            displayName = cur.getString(nameIdx) ?: "unnamed",
                            mimeType = cur.getString(mimeIdx)
                                ?: if (isVideo) "video/*" else "image/*",
                            bytes = cur.getLong(sizeIdx),
                            generation = cur.getLong(genIdx),
                            dateModified = cur.getLong(modifiedIdx),
                            bucketId = if (cur.isNull(bucketIdx)) null else cur.getLong(bucketIdx),
                        )
                    )
                }
            }
        }
        return items
    }

    private companion object {
        val DEFAULT_MEDIA_COLLECTIONS: () -> List<Uri> = {
            listOf(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
            )
        }
    }
}

/** The committed watermark, one long, crash-safe on disk. */
class WatermarkStore(private val dir: File) {
    private val file = File(dir, "backup.watermark")

    fun load(): Long =
        if (file.isFile) file.readText().trim().toLongOrNull() ?: 0L else 0L

    fun save(value: Long) {
        dir.mkdirs()
        val tmp = File(dir, "backup.watermark.tmp")
        tmp.writeText(value.toString())
        check(atomicReplace(tmp, file)) { "cannot persist watermark" }
    }
}
