package com.hawkeyexb.ppass.backup

import android.Manifest
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import androidx.core.content.ContextCompat
import com.hawkeyexb.ppass.proto.AssetMeta
import java.io.File
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

private val legacyTempSeq = AtomicLong(0L)

data class SaveResult(val uri: Uri, val alreadyExisted: Boolean)

internal data class SavedGalleryMatch(
    val uri: String,
    val bytes: Long,
)

internal fun galleryExportDisplayNamePrefix(hash: String): String =
    "P-Pass-${hash.take(12)}."

internal fun galleryMediaSelection(sdkInt: Int, exactDisplayName: Boolean = false): String {
    val nameClause = if (exactDisplayName) {
        "${MediaStore.MediaColumns.DISPLAY_NAME} = ?"
    } else {
        "${MediaStore.MediaColumns.DISPLAY_NAME} LIKE ?"
    }
    return if (sdkInt >= 30) {
        "$nameClause AND ${MediaStore.MediaColumns.IS_PENDING} = 0 AND ${MediaStore.MediaColumns.IS_TRASHED} = 0"
    } else {
        "$nameClause AND ${MediaStore.MediaColumns.IS_PENDING} = 0"
    }
}

/**
 * 批量存回拉取原图前的 MediaStore 预判重：按 `GalleryExport` 命名约定 `P-Pass-<hash前12位>.` 检查是否已入系统相册。
 * API 30+ 严格过滤 `IS_TRASHED = 0`，消除 30 天回收站假阳性；权限缺失或系统查询异常时安全退回 `false`。
 */
suspend fun isAssetSavedInGallery(context: Context, asset: AssetMeta): Boolean =
    isAssetSavedInGallery(
        context = context,
        asset = asset,
        sdkInt = Build.VERSION.SDK_INT,
        collectionUri = null,
    )

internal suspend fun isAssetSavedInGallery(
    context: Context,
    asset: AssetMeta,
    sdkInt: Int,
    collectionUri: Uri? = null,
): Boolean =
    withContext(Dispatchers.IO) {
        val hashPrefix = asset.hash.take(12)
        if (hashPrefix.isBlank()) return@withContext false
        val namePrefix = galleryExportDisplayNamePrefix(asset.hash)
        val isVideo = asset.mediaType.startsWith("video")
        runCatching {
            if (sdkInt >= 29) {
                val collection = collectionUri ?: if (isVideo) {
                    MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                } else {
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI
                }
                context.contentResolver.query(
                    collection,
                    arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME),
                    galleryMediaSelection(sdkInt = sdkInt, exactDisplayName = false),
                    arrayOf("$namePrefix%"),
                    null,
                )?.use { c ->
                    while (c.moveToNext()) {
                        val displayName = c.getString(1)
                        if (displayName != null && displayName.startsWith(namePrefix)) {
                            return@runCatching true
                        }
                    }
                    false
                } ?: false
            } else {
                val canRead = ContextCompat.checkSelfPermission(
                    context,
                    Manifest.permission.READ_EXTERNAL_STORAGE,
                ) == PackageManager.PERMISSION_GRANTED || ContextCompat.checkSelfPermission(
                    context,
                    Manifest.permission.WRITE_EXTERNAL_STORAGE,
                ) == PackageManager.PERMISSION_GRANTED
                if (!canRead) return@runCatching false
                val dir = File(
                    Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES),
                    "P-Pass",
                )
                dir.listFiles()?.any { it.isFile && it.name.startsWith(namePrefix) } == true
            }
        }.getOrDefault(false)
    }

/**
 * 读时单条惰性验活：校验存回相册的精确 URI 仍存在、非 pending、非系统回收站（API 30+）、
 * 字节长度未遭篡改且本 App 实际可读。Android 10+ 写入 `Pictures/P-Pass` 的 owner URI 免全局权限可直读。
 */
internal fun verifySavedGalleryUri(
    context: Context,
    uriString: String,
    expectedBytes: Long,
    sdkInt: Int = Build.VERSION.SDK_INT,
    parseUri: (String) -> Uri = Uri::parse,
    canOpen: (Uri) -> Boolean = { u ->
        context.contentResolver.openAssetFileDescriptor(u, "r")?.use { true } ?: false
    },
): Boolean = runCatching {
    if (uriString.isBlank()) return@runCatching false
    if (uriString.startsWith("file://")) {
        val path = parseUri(uriString).path ?: uriString.removePrefix("file://")
        val f = File(path)
        return@runCatching f.isFile && (expectedBytes <= 0L || f.length() == expectedBytes)
    }
    val uri = parseUri(uriString)
    val projection = when {
        sdkInt >= 30 -> arrayOf(
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.IS_PENDING,
            MediaStore.MediaColumns.IS_TRASHED,
        )
        sdkInt >= 29 -> arrayOf(
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.IS_PENDING,
        )
        else -> arrayOf(MediaStore.MediaColumns.SIZE)
    }
    val rowOk = context.contentResolver.query(uri, projection, null, null, null)?.use { c ->
        if (!c.moveToFirst()) return@use false
        val size = c.getLong(0)
        if (expectedBytes > 0L && size != expectedBytes) return@use false
        if (sdkInt >= 29 && c.getInt(1) != 0) return@use false
        if (sdkInt >= 30 && c.getInt(2) != 0) return@use false
        true
    } ?: false
    rowOk && canOpen(uri)
}.getOrDefault(false)

/**
 * 未命中 `SavedToGalleryStore` 时的 `P-Pass-<hash前12位>.` 兜底查询，满足有效条件时返回可回填的匹配结果。
 */
internal fun findSavedGalleryUriByDisplayName(
    context: Context,
    asset: AssetMeta,
    sdkInt: Int = Build.VERSION.SDK_INT,
    collectionUri: Uri? = null,
    buildContentUri: (Uri, Long) -> String = { collection, id ->
        ContentUris.withAppendedId(collection, id).toString()
    },
    buildFileUri: (File) -> String = { file -> file.toURI().toString() },
    canOpen: (String) -> Boolean = { uriStr ->
        context.contentResolver.openAssetFileDescriptor(Uri.parse(uriStr), "r")?.use { true } ?: false
    },
): SavedGalleryMatch? = runCatching {
    val hashPrefix = asset.hash.take(12)
    if (hashPrefix.isBlank()) return@runCatching null
    val namePrefix = galleryExportDisplayNamePrefix(asset.hash)
    val isVideo = asset.mediaType.startsWith("video")
    if (sdkInt >= 29) {
        val collection = collectionUri ?: if (isVideo) {
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        } else {
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        }
        context.contentResolver.query(
            collection,
            arrayOf(
                MediaStore.MediaColumns._ID,
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.SIZE,
            ),
            galleryMediaSelection(sdkInt = sdkInt, exactDisplayName = false),
            arrayOf("$namePrefix%"),
            null,
        )?.use { c ->
            while (c.moveToNext()) {
                val id = c.getLong(0)
                val displayName = c.getString(1) ?: continue
                val rowSize = c.getLong(2)
                if (!displayName.startsWith(namePrefix)) continue
                if (asset.bytes > 0L && rowSize != asset.bytes) continue
                val uriStr = buildContentUri(collection, id)
                if (canOpen(uriStr)) {
                    return@runCatching SavedGalleryMatch(
                        uri = uriStr,
                        bytes = if (rowSize > 0L) rowSize else asset.bytes,
                    )
                }
            }
            null
        }
    } else {
        val canRead = ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.READ_EXTERNAL_STORAGE,
        ) == PackageManager.PERMISSION_GRANTED || ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.WRITE_EXTERNAL_STORAGE,
        ) == PackageManager.PERMISSION_GRANTED
        if (!canRead) return@runCatching null
        val dir = File(
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES),
            "P-Pass",
        )
        val match = dir.listFiles()?.firstOrNull { file ->
            file.isFile &&
                file.name.startsWith(namePrefix) &&
                (asset.bytes <= 0L || file.length() == asset.bytes)
        } ?: return@runCatching null
        SavedGalleryMatch(
            uri = buildFileUri(match),
            bytes = match.length(),
        )
    }
}.getOrNull()

fun sniffMimeFromHeader(file: File, isVideo: Boolean): String {
    val head = ByteArray(12)
    val n = runCatching {
        file.inputStream().use { it.read(head) }
    }.getOrDefault(0)
    return sniffMimeFromBytes(head, n, isVideo)
}

fun sniffMimeFromUri(context: Context, uri: Uri, isVideo: Boolean): String {
    val head = ByteArray(12)
    val n = runCatching {
        context.contentResolver.openInputStream(uri)?.use { it.read(head) } ?: 0
    }.getOrDefault(0)
    if (n > 0) return sniffMimeFromBytes(head, n, isVideo)
    return runCatching { context.contentResolver.getType(uri) }
        .getOrNull()
        ?.takeIf { it.isNotBlank() }
        ?: if (isVideo) "video/mp4" else "image/jpeg"
}

private fun sniffMimeFromBytes(head: ByteArray, n: Int, isVideo: Boolean): String {
    if (n >= 3 && head[0] == 0xFF.toByte() && head[1] == 0xD8.toByte() &&
        head[2] == 0xFF.toByte()
    ) return "image/jpeg"
    if (n >= 8 && head[0] == 0x89.toByte() && head[1] == 0x50.toByte() &&
        head[2] == 0x4E.toByte() && head[3] == 0x47.toByte()
    ) return "image/png"
    if (n >= 12 && head[0] == 0x52.toByte() && head[1] == 0x49.toByte() &&
        head[2] == 0x46.toByte() && head[3] == 0x46.toByte() &&
        head[8] == 0x57.toByte() && head[9] == 0x45.toByte() &&
        head[10] == 0x42.toByte() && head[11] == 0x50.toByte()
    ) return "image/webp"
    if (n >= 6 && head[0] == 'G'.code.toByte() && head[1] == 'I'.code.toByte() &&
        head[2] == 'F'.code.toByte() && head[3] == '8'.code.toByte() &&
        (head[4] == '7'.code.toByte() || head[4] == '9'.code.toByte()) && head[5] == 'a'.code.toByte()
    ) return "image/gif"
    if (n >= 12 && head[4] == 0x66.toByte() && head[5] == 0x74.toByte() &&
        head[6] == 0x79.toByte() && head[7] == 0x70.toByte()
    ) {
        val brand = String(head, 8, 4)
        if (brand in listOf("heic", "heix", "hevc", "mif1", "msf1")) return "image/heic"
        if (brand in listOf("avif", "avis")) return "image/avif"
        return "video/mp4"
    }
    return if (isVideo) "video/mp4" else "image/jpeg"
}

fun mimeExtension(mime: String): String = when (mime) {
    "image/jpeg" -> "jpg"
    "image/png" -> "png"
    "image/webp" -> "webp"
    "image/gif" -> "gif"
    "image/avif" -> "avif"
    "image/heic", "image/heif" -> "heic"
    "video/mp4" -> "mp4"
    "video/webm" -> "webm"
    "video/quicktime" -> "mov"
    else -> "bin"
}

suspend fun saveToGallery(context: Context, file: File, asset: AssetMeta): SaveResult {
    val isVideo = asset.mediaType.startsWith("video")
    val mime = sniffMimeFromHeader(file, isVideo)
    return saveStreamToGallery(context, asset, isVideo, mime) { file.inputStream() }
}

suspend fun saveUriToGallery(context: Context, sourceUri: Uri, asset: AssetMeta): SaveResult =
    withContext(Dispatchers.IO) {
        val isVideo = asset.mediaType.startsWith("video")
        val mime = sniffMimeFromUri(context, sourceUri, isVideo)
        saveStreamToGallery(context, asset, isVideo, mime) {
            context.contentResolver.openInputStream(sourceUri) ?: error("openInputStream returned null")
        }
    }

private suspend fun saveStreamToGallery(
    context: Context,
    asset: AssetMeta,
    isVideo: Boolean,
    mime: String,
    openSource: () -> java.io.InputStream,
): SaveResult {
    val displayName = "P-Pass-${asset.hash.take(12)}.${mimeExtension(mime)}"
    return withContext(Dispatchers.IO) {
        val resolver = context.contentResolver
        if (Build.VERSION.SDK_INT >= 29) {
            val collection = if (isVideo) {
                MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            } else {
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI
            }
            resolver.query(
                collection,
                arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.SIZE),
                galleryMediaSelection(sdkInt = Build.VERSION.SDK_INT, exactDisplayName = true),
                arrayOf(displayName),
                null,
            )?.use { c ->
                while (c.moveToNext()) {
                    val rowSize = c.getLong(1)
                    if (asset.bytes <= 0L || rowSize == asset.bytes) {
                        return@withContext SaveResult(
                            ContentUris.withAppendedId(collection, c.getLong(0)),
                            alreadyExisted = true,
                        )
                    }
                }
            }
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, displayName)
                put(MediaStore.MediaColumns.MIME_TYPE, mime)
                put(
                    MediaStore.MediaColumns.RELATIVE_PATH,
                    Environment.DIRECTORY_PICTURES + "/P-Pass",
                )
                if (asset.takenAt > 0) {
                    put(MediaStore.Images.Media.DATE_TAKEN, asset.takenAt * 1000)
                }
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = resolver.insert(collection, values)
                ?: error("MediaStore insert returned null")
            try {
                resolver.openOutputStream(uri)?.use { out ->
                    openSource().use { it.copyTo(out) }
                } ?: error("openOutputStream returned null")
                values.clear()
                values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
                SaveResult(uri, alreadyExisted = false)
            } catch (t: Throwable) {
                runCatching { resolver.delete(uri, null, null) }
                throw t
            }
        } else {
            val granted = ContextCompat.checkSelfPermission(
                context, Manifest.permission.WRITE_EXTERNAL_STORAGE
            ) == PackageManager.PERMISSION_GRANTED
            check(granted) { "no WRITE_EXTERNAL_STORAGE permission" }
            val dir = File(
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES),
                "P-Pass",
            )
            val (target, existed) = writeLegacyGalleryFileAtomically(dir, displayName, openSource)
            if (existed) {
                return@withContext SaveResult(Uri.fromFile(target), alreadyExisted = true)
            }
            MediaScannerConnection.scanFile(
                context,
                arrayOf(target.absolutePath),
                arrayOf(mime),
                null,
            )
            SaveResult(Uri.fromFile(target), alreadyExisted = false)
        }
    }
}

internal fun writeLegacyGalleryFileAtomically(
    dir: File,
    displayName: String,
    openSource: () -> java.io.InputStream,
): Pair<File, Boolean> {
    if (!dir.exists() && !dir.mkdirs() && !dir.isDirectory) error("cannot create $dir")
    val target = File(dir, displayName)
    if (target.isFile) {
        return target to true
    }
    val temp = File(dir, ".tmp-$displayName-${System.nanoTime()}-${legacyTempSeq.incrementAndGet()}")
    var published = false
    try {
        openSource().use { i ->
            temp.outputStream().use { o ->
                i.copyTo(o)
                o.fd.sync()
            }
        }
        if (target.isFile) {
            return target to true
        }
        if (!temp.renameTo(target)) {
            if (target.isFile) {
                return target to true
            }
            error("failed to publish gallery file $target")
        }
        published = true
        return target to false
    } finally {
        if (!published) {
            runCatching { temp.delete() }
        }
    }
}
