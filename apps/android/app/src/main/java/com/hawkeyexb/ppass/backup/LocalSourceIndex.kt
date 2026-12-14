package com.hawkeyexb.ppass.backup

import android.content.ContentResolver
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.os.CancellationSignal
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.util.Size
import com.hawkeyexb.ppass.backup.flow.liveFlowRuntime
import com.hawkeyexb.ppass.backup.flow.sourceVersionOf
import com.hawkeyexb.ppass.backup.folder.FolderAccess
import com.hawkeyexb.ppass.backup.folder.SafFolderTree
import com.hawkeyexb.ppass.backup.folder.isFolderId
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.ThumbSize
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

internal data class LocalOriginal(val mediaId: Long, val sourceVersion: String)

internal class LocalSourceIndex private constructor(private val byHash: Map<String, LocalOriginal>) {
    fun find(hash: String): LocalOriginal? = byHash[hash] ?: byHash[hash.lowercase()]

    fun hashes(): Set<String> = byHash.keys

    fun without(hashes: Collection<String>): LocalSourceIndex {
        if (hashes.isEmpty() || byHash.isEmpty()) return this
        val drop = HashSet<String>(hashes.size * 2)
        for (h in hashes) {
            drop.add(h)
            drop.add(h.lowercase())
        }
        val filtered = byHash.filterKeys { k -> k !in drop && k.lowercase() !in drop }
        return if (filtered.size == byHash.size) this
        else if (filtered.isEmpty()) EMPTY
        else LocalSourceIndex(filtered)
    }

    val hasEntries: Boolean get() = byHash.isNotEmpty()

    companion object {
        val EMPTY = LocalSourceIndex(emptyMap())

        fun of(orders: Sequence<Order>): LocalSourceIndex {
            val out = HashMap<String, LocalOriginal>()
            for (order in orders) {
                val hash = order.contentHash?.takeIf { it.isNotBlank() } ?: continue
                if (order.state != OrderState.CONFIRMED || order.sourceMissing) continue
                val seen = out[hash]
                if (seen == null || order.mediaId > seen.mediaId) {
                    out[hash] = LocalOriginal(order.mediaId, order.sourceVersion)
                }
            }
            return if (out.isEmpty()) EMPTY else LocalSourceIndex(out)
        }
    }
}

internal fun localMediaUri(mediaType: String, mediaId: Long): String =
    if (mediaType.startsWith("video")) "content://media/external/video/media/$mediaId"
    else "content://media/external/images/media/$mediaId"

internal const val LOCAL_INDEX_EMPTY_RETRY_MS = 5_000L

internal const val LOCAL_INDEX_REFRESH_MS = 60_000L

internal fun localIndexReloadDue(nowMs: Long, loadedAtMs: Long?, hasEntries: Boolean): Boolean =
    loadedAtMs == null ||
        nowMs - loadedAtMs >= (if (hasEntries) LOCAL_INDEX_REFRESH_MS else LOCAL_INDEX_EMPTY_RETRY_MS)

internal interface OriginalReader<T> {
    suspend fun thumb(uri: String, sourceVersion: String, maxPx: Int): T?
    suspend fun copy(uri: String, sourceVersion: String, dest: File): Boolean
    suspend fun playableUri(uri: String, sourceVersion: String): String? = null
    suspend fun thumbUnchecked(uri: String, maxPx: Int): T? = null
}

internal class LocalFirstOriginals<T>(
    private val reader: OriginalReader<T>,
    private val loadIndex: suspend () -> LocalSourceIndex,
    private val clock: () -> Long = System::currentTimeMillis,
    private val resolveUri: suspend (mediaType: String, mediaId: Long) -> String? = { mediaType, mediaId ->
        if (isFolderId(mediaId)) null else localMediaUri(mediaType, mediaId)
    },
) {
    private val mutex = Mutex()
    private var index: LocalSourceIndex = LocalSourceIndex.EMPTY
    @Volatile
    private var indexSnapshot: LocalSourceIndex = LocalSourceIndex.EMPTY
    private var loadedAtMs: Long? = null
    private val _revisions = MutableStateFlow(0L)
    val revisions: StateFlow<Long> = _revisions.asStateFlow()
    @Volatile
    internal var onMutation: (() -> Unit)? = null

    suspend fun currentIndex(): LocalSourceIndex = mutex.withLock {
        val now = clock()
        if (localIndexReloadDue(now, loadedAtMs, index.hasEntries)) {
            index = runCatching { loadIndex() }.getOrDefault(LocalSourceIndex.EMPTY)
            indexSnapshot = index
            loadedAtMs = now
        }
        index
    }

    fun peekFind(hash: String): LocalOriginal? = indexSnapshot.find(hash)

    fun knownHashesSnapshot(): Set<String> = indexSnapshot.hashes()

    suspend fun invalidate() {
        mutex.withLock {
            loadedAtMs = null
        }
        _revisions.value += 1L
        onMutation?.invoke()
    }

    suspend fun markSourceMissing(hashes: Collection<String>) {
        if (hashes.isEmpty()) return
        mutex.withLock {
            index = index.without(hashes)
            indexSnapshot = index
            loadedAtMs = null
        }
        _revisions.value += 1L
        onMutation?.invoke()
    }

    suspend fun thumb(asset: AssetMeta, maxPx: Int): T? =
        withLocal(asset) { uri, version -> reader.thumb(uri, version, maxPx) }

    suspend fun thumbFromUri(uri: String, maxPx: Int): T? =
        reader.thumbUnchecked(uri, maxPx)

    suspend fun copy(asset: AssetMeta, dest: File): Boolean =
        withLocal(asset) { uri, version -> reader.copy(uri, version, dest) } ?: false

    suspend fun playableUri(asset: AssetMeta): String? =
        withLocal(asset) { uri, version -> reader.playableUri(uri, version) }

    private suspend fun <R : Any> withLocal(asset: AssetMeta, block: suspend (String, String) -> R?): R? {
        val hit = currentIndex().find(asset.hash) ?: return null
        val uri = runCatching { resolveUri(asset.mediaType, hit.mediaId) }.getOrNull() ?: return null
        return block(uri, hit.sourceVersion)
    }
}

/**
 * 本机优先加载器：彻底移除 `isMine` 硬门控，跨设备存回本机或本机原拍照片均享 O(1) 直读。
 */
internal class LocalFirstLoader<T>(
    private val local: LocalFirstOriginals<T>,
    private val remoteThumb: suspend (hash: String, size: ThumbSize) -> T?,
    private val remoteDownload: suspend (hash: String, dest: File) -> Unit,
    private val localLibrary: LocalLibraryPort? = null,
) {
    @Suppress("UNUSED_PARAMETER")
    suspend fun thumb(asset: AssetMeta, size: ThumbSize, isMine: Boolean = false): T? {
        runCatching { local.thumb(asset, size.px) }.getOrNull()?.let { return it }
        val lib = localLibrary
        if (lib != null) {
            val hit = runCatching { lib.resolveValidLocalOriginal(asset) }.getOrNull()
            if (hit != null) {
                runCatching { local.thumbFromUri(hit.uri, size.px) }.getOrNull()?.let { return it }
            }
        }
        return remoteThumb(asset.hash, size)
    }

    @Suppress("UNUSED_PARAMETER")
    suspend fun fetchOriginal(asset: AssetMeta, isMine: Boolean = false, dest: File): File {
        val lib = localLibrary
        if (lib != null) {
            val hit = runCatching { lib.resolveValidLocalOriginal(asset) }.getOrNull()
            if (hit != null && runCatching { lib.copyLocalOriginal(hit, dest) }.getOrDefault(false)) {
                return dest
            }
        } else if (runCatching { local.copy(asset, dest) }.getOrDefault(false)) {
            return dest
        }
        remoteDownload(asset.hash, dest)
        return dest
    }

    @Suppress("UNUSED_PARAMETER")
    suspend fun localOriginalUri(asset: AssetMeta, isMine: Boolean = false): String? {
        val lib = localLibrary
        if (lib != null) {
            return runCatching { lib.resolveValidLocalOriginal(asset)?.uri }.getOrNull()
        }
        return runCatching { local.playableUri(asset) }.getOrNull()
    }

    suspend fun localVideoUri(asset: AssetMeta, isMine: Boolean = false): String? =
        localOriginalUri(asset, isMine)
}

internal const val SYSTEM_THUMBNAIL_MAX_PX = 512

internal fun shouldUseSystemThumbnail(
    sdkInt: Int,
    maxPx: Int,
    isDocumentUri: Boolean,
): Boolean = sdkInt >= 29 && maxPx in 1..SYSTEM_THUMBNAIL_MAX_PX && !isDocumentUri

internal class AndroidOriginalReader(
    private val context: Context,
    private val sdkInt: Int = Build.VERSION.SDK_INT,
    private val isDocumentUri: (Uri) -> Boolean = { DocumentsContract.isDocumentUri(context, it) },
    private val cancellationSignalFactory: () -> CancellationSignal = ::CancellationSignal,
    private val systemThumbnailLoader: (Uri, Size, CancellationSignal) -> Bitmap? = { target, size, signal ->
        @Suppress("NewApi")
        context.contentResolver.loadThumbnail(target, size, signal)
    },
    private val downscaledDecoder: ((Uri, Int) -> Bitmap?)? = null,
) : OriginalReader<Bitmap> {
    private val resolver: ContentResolver get() = context.contentResolver

    override suspend fun thumb(uri: String, sourceVersion: String, maxPx: Int): Bitmap? =
        withContext(Dispatchers.IO) {
            val target = runCatching { Uri.parse(uri) }.getOrNull() ?: return@withContext null
            if (!versionMatches(target, sourceVersion)) return@withContext null
            loadThumbnailOrDecode(target, maxPx)
        }

    override suspend fun thumbUnchecked(uri: String, maxPx: Int): Bitmap? =
        withContext(Dispatchers.IO) {
            val target = runCatching { Uri.parse(uri) }.getOrNull() ?: return@withContext null
            loadThumbnailOrDecode(target, maxPx)
        }

    private suspend fun loadThumbnailOrDecode(target: Uri, maxPx: Int): Bitmap? {
        val docUri = runCatching { isDocumentUri(target) }.getOrDefault(false)
        if (shouldUseSystemThumbnail(sdkInt = sdkInt, maxPx = maxPx, isDocumentUri = docUri)) {
            val signal = cancellationSignalFactory()
            val sysBmp = runCatching {
                runWithCancellationSignal(signal) {
                    systemThumbnailLoader(target, Size(maxPx, maxPx), signal)
                }
            }.getOrNull()
            if (sysBmp != null) return sysBmp
            kotlin.coroutines.coroutineContext.ensureActive()
        }
        return runCatching {
            downscaledDecoder?.invoke(target, maxPx) ?: decodeDownscaled(target, maxPx)
        }.getOrNull()
    }

    private suspend fun <R> runWithCancellationSignal(
        signal: CancellationSignal,
        block: () -> R,
    ): R = coroutineScope {
        val finished = AtomicBoolean(false)
        val watcher = launch(start = CoroutineStart.UNDISPATCHED) {
            suspendCancellableCoroutine<Nothing> { cont ->
                cont.invokeOnCancellation {
                    if (!finished.get()) {
                        signal.cancel()
                    }
                }
            }
        }
        try {
            block()
        } finally {
            finished.set(true)
            watcher.cancel()
        }
    }

    override suspend fun copy(uri: String, sourceVersion: String, dest: File): Boolean =
        withContext(Dispatchers.IO) {
            val copied = runCatching {
                val target = Uri.parse(uri)
                if (!versionMatches(target, sourceVersion)) return@runCatching false
                resolver.openInputStream(target)?.use { input ->
                    dest.outputStream().use { output -> input.copyTo(output) }
                } ?: return@runCatching false
                true
            }.getOrDefault(false)
            if (!copied) runCatching { dest.delete() }
            copied
        }

    override suspend fun playableUri(uri: String, sourceVersion: String): String? =
        withContext(Dispatchers.IO) {
            runCatching {
                val target = Uri.parse(uri)
                if (!versionMatches(target, sourceVersion)) return@runCatching null
                resolver.openAssetFileDescriptor(target, "r")?.use { uri }
            }.getOrNull()
        }

    private fun versionMatches(uri: Uri, expected: String): Boolean = runCatching {
        if (DocumentsContract.isDocumentUri(context, uri)) {
            resolver.query(
                uri,
                arrayOf(
                    DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                    DocumentsContract.Document.COLUMN_SIZE,
                ),
                null,
                null,
                null,
            )?.use { row ->
                row.moveToFirst() && sourceVersionOf(row.getLong(0) / 1000L, row.getLong(1)) == expected
            } ?: false
        } else {
            val projection = when {
                sdkInt >= 30 -> arrayOf(
                    MediaStore.MediaColumns.DATE_MODIFIED,
                    MediaStore.MediaColumns.SIZE,
                    MediaStore.MediaColumns.IS_PENDING,
                    MediaStore.MediaColumns.IS_TRASHED,
                )
                sdkInt >= 29 -> arrayOf(
                    MediaStore.MediaColumns.DATE_MODIFIED,
                    MediaStore.MediaColumns.SIZE,
                    MediaStore.MediaColumns.IS_PENDING,
                )
                else -> arrayOf(MediaStore.MediaColumns.DATE_MODIFIED, MediaStore.MediaColumns.SIZE)
            }
            resolver.query(
                uri,
                projection,
                null,
                null,
                null,
            )?.use { row ->
                if (!row.moveToFirst()) return@use false
                if (sourceVersionOf(row.getLong(0), row.getLong(1)) != expected) return@use false
                if (sdkInt >= 29 && row.getInt(2) != 0) return@use false
                if (sdkInt >= 30 && row.getInt(3) != 0) return@use false
                true
            } ?: false
        }
    }.getOrDefault(false)

    private fun decodeDownscaled(uri: Uri, maxPx: Int): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        resolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, bounds) }
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        val options = BitmapFactory.Options().apply {
            inSampleSize = sampleSizeFor(bounds.outWidth, bounds.outHeight, maxPx)
        }
        return resolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, options) }
    }
}

internal fun sampleSizeFor(width: Int, height: Int, maxPx: Int): Int {
    if (width <= 0 || height <= 0 || maxPx <= 0) return 1
    var sample = 1
    while (maxOf(width, height) / sample > maxPx) sample *= 2
    return sample
}

internal fun readLocalSourceIndex(): LocalSourceIndex =
    liveFlowRuntime()?.store?.readCurrentOrders { LocalSourceIndex.of(it) } ?: LocalSourceIndex.EMPTY

internal suspend fun resolveLocalMediaUri(context: Context, mediaType: String, mediaId: Long): String? {
    if (!isFolderId(mediaId)) return localMediaUri(mediaType, mediaId)
    return withContext(Dispatchers.IO) {
        runCatching {
            val registry = FolderAccess.registry(context)
            val sourceId = registry.sourceIdOfMedia(mediaId) ?: return@runCatching null
            val opaqueId = registry.opaqueIdOfMedia(mediaId) ?: return@runCatching null
            val relativePath = registry.relativePath(sourceId, opaqueId) ?: return@runCatching null
            val record = registry.record(sourceId) ?: return@runCatching null
            SafFolderTree(context, Uri.parse(record.treeUri)).uriOf(relativePath)
        }.getOrNull()
    }
}
