package com.hawkeyexb.ppass.backup.picked

import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.MediaStore
import android.provider.OpenableColumns

/**
 * 挑几张传 App 侧入口：将选择器 URI 登记为手选订单，不申请照片权限也不写入备份范围。
 */
object PickedUploads {
    /** 一次最多挑几张：Android 系统选择器的上限（AOSP `PICK_IMAGES_MAX_LIMIT`），iOS 的 selectionLimit 与之一致。 */
    const val MAX_PICK = 100

    @Volatile private var store: SqlitePickedStore? = null

    fun store(context: Context): PickedStore =
        store ?: synchronized(this) { store ?: SqlitePickedStore.open(context).also { store = it } }

    /**
     * 登记一批。选完不复制原图：对每个 URI 申请持久读授权（重启后仍能读；失败不致命，选择器本身的授权在进程存活期内有效），
     * 元数据读一次存下来。返回批里的张数。
     */
    fun enqueue(context: Context, uris: List<Uri>): Int {
        val app = context.applicationContext
        val resolver = app.contentResolver
        return enqueueValues(
            values = uris,
            grant = { uri -> runCatching { resolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) } },
            describe = { uri -> describe(app, uri) },
            store = store(app),
        )
    }

    internal fun <T> enqueueValues(
        values: List<T>,
        grant: (T) -> Unit,
        describe: (T) -> NewPicked,
        store: PickedStore,
    ): Int {
        if (values.isEmpty()) return 0
        val items = values.map { value ->
            grant(value)
            describe(value)
        }
        store.addBatch(items)
        return items.size
    }

    private val ALLOWED_IMAGES_PROJECTION = arrayOf(
        MediaStore.Images.Media._ID,
        MediaStore.MediaColumns.DISPLAY_NAME,
        MediaStore.MediaColumns.SIZE,
        MediaStore.MediaColumns.DATE_TAKEN,
        MediaStore.MediaColumns.MIME_TYPE,
    )

    /** 有限访问下将系统当前可见照片按手选链路单次批量投影入队（不进备份范围，不逐张二次查库）。 */
    fun enqueueAllowedImages(context: Context): Int {
        val app = context.applicationContext
        val collection = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val items = runCatching {
            app.contentResolver.query(
                collection,
                ALLOWED_IMAGES_PROJECTION,
                null,
                null,
                "${MediaStore.Images.Media._ID} ASC",
            )?.use { c ->
                val idIdx = c.getColumnIndex(MediaStore.Images.Media._ID)
                if (idIdx < 0) return@use emptyList()
                val nameIdx = c.getColumnIndex(MediaStore.MediaColumns.DISPLAY_NAME)
                val sizeIdx = c.getColumnIndex(MediaStore.MediaColumns.SIZE)
                val takenIdx = c.getColumnIndex(MediaStore.MediaColumns.DATE_TAKEN)
                val mimeIdx = c.getColumnIndex(MediaStore.MediaColumns.MIME_TYPE)
                buildList {
                    while (c.moveToNext()) {
                        val id = c.getLong(idIdx)
                        val rawName = if (nameIdx >= 0 && !c.isNull(nameIdx)) c.getString(nameIdx).orEmpty() else ""
                        val size = if (sizeIdx >= 0 && !c.isNull(sizeIdx)) c.getLong(sizeIdx) else 0L
                        val taken = if (takenIdx >= 0 && !c.isNull(takenIdx)) c.getLong(takenIdx) else 0L
                        val rawMime = if (mimeIdx >= 0 && !c.isNull(mimeIdx)) c.getString(mimeIdx).orEmpty() else ""
                        add(
                            NewPicked(
                                uri = ContentUris.withAppendedId(collection, id).toString(),
                                fileName = rawName.ifBlank { id.toString() },
                                mimeType = rawMime.ifBlank { "image/*" },
                                sizeBytes = size,
                                captureAtMs = taken,
                            )
                        )
                    }
                }
            }
        }.getOrNull().orEmpty()
        if (items.isEmpty()) return 0
        store(app).addBatch(items)
        return items.size
    }

    /** 这张传完（不论结局）：放掉持久授权。系统对每个 App 最多保留 5000 个，不放会越攒越多。 */
    fun release(context: Context, uri: String) {
        runCatching {
            context.applicationContext.contentResolver.releasePersistableUriPermission(Uri.parse(uri), Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
    }

    /** 断开配对：清空手选表并放掉所有 URI 授权。 */
    fun discardAll(context: Context) {
        runCatching { store(context).clearAll().forEach { release(context, it) } }
    }

    private fun describe(context: Context, uri: Uri): NewPicked {
        val resolver = context.contentResolver
        var name = ""
        var size = 0L
        var taken = 0L
        runCatching {
            resolver.query(uri, null, null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    c.getColumnIndex(OpenableColumns.DISPLAY_NAME).takeIf { it >= 0 }?.let { name = c.getString(it).orEmpty() }
                    c.getColumnIndex(OpenableColumns.SIZE).takeIf { it >= 0 }?.let { size = c.getLong(it) }
                    c.getColumnIndex(MediaStore.MediaColumns.DATE_TAKEN).takeIf { it >= 0 }?.let { taken = c.getLong(it) }
                }
            }
        }
        val mime = runCatching { resolver.getType(uri) }.getOrNull().orEmpty().ifBlank { "image/*" }
        return NewPicked(
            uri = uri.toString(),
            fileName = name.ifBlank { uri.lastPathSegment.orEmpty() },
            mimeType = mime,
            sizeBytes = size,
            captureAtMs = taken,
        )
    }
}
