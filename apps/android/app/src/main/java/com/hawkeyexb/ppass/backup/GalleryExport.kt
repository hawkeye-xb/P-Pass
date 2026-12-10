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
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext

private val legacyTempSeq = AtomicLong(0L)

data class SaveResult(val uri: Uri, val alreadyExisted: Boolean)

internal data class SavedGalleryMatch(
    val uri: String,
    val bytes: Long,
)

internal data class GalleryFileVersionKey(
    val uriString: String,
    val sizeBytes: Long,
    val versionToken: String,
)

/**
 * 线程安全的有界版本化 BLAKE3 校验缓存：
 * 以 `(uri, size, dateModified/generationModified)` 为键，文件元数据与版本未变时复用既有哈希，避免翻页重复全文件哈希；
 * 一旦系统相册内修改元数据/内容导致大小、修改时间或代次变化即自动失配重算。
 */
internal class VerifiedGalleryHashCache(
    private val maxEntries: Int = 512,
) {
    private val map = object : LinkedHashMap<GalleryFileVersionKey, String>(64, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<GalleryFileVersionKey, String>?): Boolean =
            size > maxEntries
    }

    @Synchronized
    fun get(key: GalleryFileVersionKey): String? = map[key]

    @Synchronized
    fun put(key: GalleryFileVersionKey, blake3Hex: String) {
        if (blake3Hex.isBlank()) return
        map[key] = blake3Hex.lowercase()
    }

    @Synchronized
    fun clear() {
        map.clear()
    }
}

internal val DefaultVerifiedGalleryHashCache = VerifiedGalleryHashCache()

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

private data class GalleryRowProbe(
    val size: Long,
    val versionKey: GalleryFileVersionKey?,
)

private fun verifyCandidateContentHash(
    expectedHash: String?,
    versionKey: GalleryFileVersionKey?,
    hashCache: VerifiedGalleryHashCache,
    computeBlake3: () -> String?,
): Boolean {
    val wanted = expectedHash?.trim()?.takeIf { it.isNotEmpty() } ?: return true
    val cached = versionKey?.let { hashCache.get(it) }
    if (cached != null) {
        return cached.equals(wanted, ignoreCase = true)
    }
    val actual = runCatching { computeBlake3() }
        .getOrNull()
        ?.trim()
        ?.takeIf { it.isNotEmpty() }
        ?: return false
    if (versionKey != null) {
        hashCache.put(versionKey, actual)
    }
    return actual.equals(wanted, ignoreCase = true)
}

/**
 * 读时单条惰性验活：校验存回相册的精确 URI 仍存在、非 pending、非系统回收站（API 30+）、
 * 字节长度未遭篡改、本 App 实际可读，且内容 BLAKE3 与请求哈希一致（带版本化缓存防重复计算）。
 */
@android.annotation.SuppressLint("InlinedApi")
internal fun verifySavedGalleryUri(
    context: Context,
    uriString: String,
    expectedBytes: Long,
    expectedHash: String? = null,
    sdkInt: Int = Build.VERSION.SDK_INT,
    hashCache: VerifiedGalleryHashCache = DefaultVerifiedGalleryHashCache,
    parseUri: (String) -> Uri = Uri::parse,
    canOpen: (Uri) -> Boolean = { u ->
        context.contentResolver.openAssetFileDescriptor(u, "r")?.use { true } ?: false
    },
    computeUriBlake3: (Uri) -> String? = { u ->
        context.contentResolver.openInputStream(u)?.buffered()?.use(::blake3Hex)
    },
    computeFileBlake3: (File) -> String? = { f ->
        f.inputStream().buffered().use(::blake3Hex)
    },
): Boolean = runCatching {
    if (uriString.isBlank()) return@runCatching false
    if (uriString.startsWith("file://")) {
        val path = parseUri(uriString).path ?: uriString.removePrefix("file://")
        val f = File(path)
        if (!f.isFile) return@runCatching false
        val len = f.length()
        if (expectedBytes > 0L && len != expectedBytes) return@runCatching false
        val modified = f.lastModified()
        val versionKey = if (modified > 0L) {
            GalleryFileVersionKey(uriString, len, "file:$modified")
        } else {
            null
        }
        return@runCatching verifyCandidateContentHash(expectedHash, versionKey, hashCache) {
            computeFileBlake3(f)
        }
    }
    val uri = parseUri(uriString)
    val projection = when {
        sdkInt >= 30 -> arrayOf(
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.IS_PENDING,
            MediaStore.MediaColumns.IS_TRASHED,
            MediaStore.MediaColumns.DATE_MODIFIED,
            MediaStore.MediaColumns.GENERATION_MODIFIED,
        )
        sdkInt >= 29 -> arrayOf(
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.IS_PENDING,
            MediaStore.MediaColumns.DATE_MODIFIED,
        )
        else -> arrayOf(
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.DATE_MODIFIED,
        )
    }
    val rowProbe = context.contentResolver.query(uri, projection, null, null, null)?.use { c ->
        if (!c.moveToFirst()) return@use null
        val size = c.getLong(0)
        if (expectedBytes > 0L && size != expectedBytes) return@use null
        if (sdkInt >= 29 && c.getInt(1) != 0) return@use null
        if (sdkInt >= 30 && c.getInt(2) != 0) return@use null
        val dateMod = when {
            sdkInt >= 30 && c.columnCount > 3 -> c.getLong(3)
            sdkInt == 29 && c.columnCount > 2 -> c.getLong(2)
            sdkInt < 29 && c.columnCount > 1 -> c.getLong(1)
            else -> 0L
        }
        val genMod = if (sdkInt >= 30 && c.columnCount > 4) c.getLong(4) else 0L
        val versionKey = if (dateMod > 0L || genMod > 0L) {
            GalleryFileVersionKey(
                uriString = uriString,
                sizeBytes = size,
                versionToken = if (sdkInt >= 30) "dm=$dateMod;gm=$genMod" else "dm=$dateMod",
            )
        } else {
            null
        }
        GalleryRowProbe(size = size, versionKey = versionKey)
    } ?: return@runCatching false
    if (!canOpen(uri)) return@runCatching false
    verifyCandidateContentHash(expectedHash, rowProbe.versionKey, hashCache) {
        computeUriBlake3(uri)
    }
}.getOrDefault(false)

/**
 * 未命中 `SavedToGalleryStore` 时的 `P-Pass-<hash前12位>.` 兜底查询，满足有效条件且 BLAKE3 一致时返回可回填的匹配结果。
 */
@android.annotation.SuppressLint("InlinedApi")
internal fun findSavedGalleryUriByDisplayName(
    context: Context,
    asset: AssetMeta,
    sdkInt: Int = Build.VERSION.SDK_INT,
    collectionUri: Uri? = null,
    hashCache: VerifiedGalleryHashCache = DefaultVerifiedGalleryHashCache,
    buildContentUri: (Uri, Long) -> String = { collection, id ->
        ContentUris.withAppendedId(collection, id).toString()
    },
    buildFileUri: (File) -> String = { file -> file.toURI().toString() },
    canOpen: (String) -> Boolean = { uriStr ->
        context.contentResolver.openAssetFileDescriptor(Uri.parse(uriStr), "r")?.use { true } ?: false
    },
    computeUriBlake3: (String) -> String? = { uriStr ->
        context.contentResolver.openInputStream(Uri.parse(uriStr))?.buffered()?.use(::blake3Hex)
    },
    computeFileBlake3: (File) -> String? = { f ->
        f.inputStream().buffered().use(::blake3Hex)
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
        val projection = if (sdkInt >= 30) {
            arrayOf(
                MediaStore.MediaColumns._ID,
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.SIZE,
                MediaStore.MediaColumns.DATE_MODIFIED,
                MediaStore.MediaColumns.GENERATION_MODIFIED,
            )
        } else {
            arrayOf(
                MediaStore.MediaColumns._ID,
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.SIZE,
                MediaStore.MediaColumns.DATE_MODIFIED,
            )
        }
        context.contentResolver.query(
            collection,
            projection,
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
                if (!canOpen(uriStr)) continue
                val dateMod = if (c.columnCount > 3) c.getLong(3) else 0L
                val genMod = if (sdkInt >= 30 && c.columnCount > 4) c.getLong(4) else 0L
                val versionKey = if (dateMod > 0L || genMod > 0L) {
                    GalleryFileVersionKey(
                        uriString = uriStr,
                        sizeBytes = rowSize,
                        versionToken = if (sdkInt >= 30) "dm=$dateMod;gm=$genMod" else "dm=$dateMod",
                    )
                } else {
                    null
                }
                if (
                    verifyCandidateContentHash(asset.hash, versionKey, hashCache) {
                        computeUriBlake3(uriStr)
                    }
                ) {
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
        for (file in dir.listFiles().orEmpty()) {
            if (!file.isFile || !file.name.startsWith(namePrefix)) continue
            val len = file.length()
            if (asset.bytes > 0L && len != asset.bytes) continue
            val uriStr = buildFileUri(file)
            val modified = file.lastModified()
            val versionKey = if (modified > 0L) {
                GalleryFileVersionKey(uriStr, len, "file:$modified")
            } else {
                null
            }
            if (verifyCandidateContentHash(asset.hash, versionKey, hashCache) { computeFileBlake3(file) }) {
                return@runCatching SavedGalleryMatch(
                    uri = uriStr,
                    bytes = len,
                )
            }
        }
        null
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
        .also { recordSavedHashForResult(context, asset.hash, it) }
}

suspend fun saveUriToGallery(context: Context, sourceUri: Uri, asset: AssetMeta): SaveResult =
    withContext(Dispatchers.IO) {
        val isVideo = asset.mediaType.startsWith("video")
        val mime = sniffMimeFromUri(context, sourceUri, isVideo)
        saveStreamToGallery(context, asset, isVideo, mime) {
            context.contentResolver.openInputStream(sourceUri) ?: error("openInputStream returned null")
        }.also { recordSavedHashForResult(context, asset.hash, it) }
    }

/**
 * 存回新 `uri` 后把 `uri → 已知 hash` 回写 [HashCache]（#1732 M3 INV-7）：
 * 下次扫描命中已知内容 hash，经 `flow.offer` 内容去重秒确认，0 字节重传。
 */
internal suspend fun recordSavedHashForResult(context: Context, hash: String, result: SaveResult) {
    // 整个「读缓存快照 → 合并新映射 → 落盘」必须在同一把进程级锁内完成，否则并发存回会互相覆盖。
    // 照片已经落盘成功；缓存写回不能因为调用方随后取消而把一次成功的存回报成失败。
    withContext(NonCancellable) {
        HashCache.withProcessWriteLock {
            runCatching {
                val uri = result.uri.toString()
                if (uri.startsWith("file://")) {
                    val path = Uri.parse(uri).path ?: uri.removePrefix("file://")
                    val file = File(path)
                    if (!file.isFile) return@runCatching
                    recordSavedHashForResult(
                        cacheFile = hashCacheFile(context),
                        hash = hash,
                        uri = uri,
                        sdkInt = Build.VERSION.SDK_INT,
                        generationModified = 0L,
                        dateModified = file.lastModified() / 1000L,
                        size = file.length(),
                    )
                } else {
                    val projection = if (Build.VERSION.SDK_INT >= 30) {
                        arrayOf(
                            MediaStore.MediaColumns.SIZE,
                            MediaStore.MediaColumns.DATE_MODIFIED,
                            MediaStore.MediaColumns.GENERATION_MODIFIED,
                        )
                    } else {
                        arrayOf(MediaStore.MediaColumns.SIZE, MediaStore.MediaColumns.DATE_MODIFIED)
                    }
                    context.contentResolver.query(result.uri, projection, null, null, null)?.use { row ->
                        if (!row.moveToFirst()) return@use
                        val size = row.getLong(0)
                        val dateModified = row.getLong(1)
                        val generationModified =
                            if (Build.VERSION.SDK_INT >= 30 && row.columnCount > 2) row.getLong(2) else 0L
                        recordSavedHashForResult(
                            cacheFile = hashCacheFile(context),
                            hash = hash,
                            uri = uri,
                            sdkInt = Build.VERSION.SDK_INT,
                            generationModified = generationModified,
                            dateModified = dateModified,
                            size = size,
                        )
                    }
                }
            }
        }
    }
}

/**
 * 生产写回的可测入口：从磁盘重新加载缓存、写入映射并立即 flush。
 * 调用方必须已持有 [HashCache.withProcessWriteLock]（或本身就是唯一写者）。
 */
internal fun recordSavedHashForResult(
    cacheFile: File,
    hash: String,
    uri: String,
    sdkInt: Int,
    generationModified: Long,
    dateModified: Long,
    size: Long,
) {
    val cache = HashCache(cacheFile)
    recordSavedHashInCache(
        cache = cache,
        hash = hash,
        uri = uri,
        sdkInt = sdkInt,
        generationModified = generationModified,
        dateModified = dateModified,
        size = size,
    )
    cache.flush()
}

/** 纯函数形式：与扫描侧 `hashCacheKey` 使用同一 key 口径，供单测反证「不再重算哈希」。 */
internal fun recordSavedHashInCache(
    cache: HashCache,
    hash: String,
    uri: String,
    sdkInt: Int,
    generationModified: Long,
    dateModified: Long,
    size: Long,
) {
    val clean = hash.trim().lowercase().takeIf { it.isNotEmpty() } ?: return
    if (uri.isBlank()) return
    cache.put(
        hashCacheKey(
            uri = uri,
            generation = generationModified,
            dateModified = dateModified,
            bytes = size,
            api30Plus = sdkInt >= 30,
        ),
        clean,
    )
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
