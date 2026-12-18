package com.hawkeyexb.ppass.backup

import android.content.Context
import android.graphics.ImageDecoder
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import androidx.annotation.RequiresApi
import com.hawkeyexb.ppass.backup.flow.liveFlowRuntime
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.proto.AssetMeta
import java.io.File
import java.io.InputStream
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

internal enum class LocalGallerySource {
    BACKUP_LEDGER,
    SAVED_GALLERY,
}

internal data class LocalGalleryHit(
    val uri: String,
    val bytes: Long,
    val source: LocalGallerySource,
)

/** 实际被移入系统回收站的一条本机资产（按 mediaId + 版本 + URI 精确落账，禁止只按 hash 连坐）。 */
internal data class ReleasedLocalAsset(
    val mediaId: Long,
    val sourceVersion: String,
    val mediaStoreUri: String,
    val contentHash: String,
)

internal sealed interface UnbindReleasedResult {
    data object Completed : UnbindReleasedResult
    data class RetryRequired(val reason: String, val cause: Throwable? = null) : UnbindReleasedResult
}

/**
 * 第 1 层 L1 本机图库端口（#1732 0.13.3）：
 * - 统一聚合备份账本（`OrderStore` / `LocalFirstOriginals`）与存回账本（`SavedToGalleryStore`）；
 * - 移除 `isMine` 硬门控，跨设备照片存回本机后同享 O(1) 直读；
 * - 事件驱动即时刷新替代 60 秒索引盲区，提供 M3 PR-3 直接复用的 [unbindReleasedAssets] 批量解绑接口；
 * - 读时单条惰性验活：系统相册删除/进回收站/裁剪涂改时静默自愈剔除脏记录并解除防重锁。
 */
internal fun interface LocalUriImageDecoderSourceFactory {
    @RequiresApi(Build.VERSION_CODES.P)
    fun create(uri: String): ImageDecoder.Source?
}

private object NullImageDecoderSourceFactory : LocalUriImageDecoderSourceFactory {
    @RequiresApi(Build.VERSION_CODES.P)
    override fun create(uri: String): ImageDecoder.Source? = null
}

private class Api28ImageDecoderSourceFactory(
    private val app: Context,
) : LocalUriImageDecoderSourceFactory {
    @RequiresApi(Build.VERSION_CODES.P)
    override fun create(uri: String): ImageDecoder.Source? = runCatching {
        if (uri.startsWith("file://")) {
            val path = Uri.parse(uri).path ?: uri.removePrefix("file://")
            val file = File(path)
            if (file.isFile) ImageDecoder.createSource(file) else null
        } else {
            ImageDecoder.createSource(app.contentResolver, Uri.parse(uri))
        }
    }.getOrNull()
}

internal interface LocalLibraryPort {
    val revisions: StateFlow<Long>

    suspend fun resolveValidLocalOriginal(asset: AssetMeta): LocalGalleryHit?

    fun peekKnownInGallery(hash: String): Boolean

    fun knownLocalHashesSnapshot(): Set<String>

    suspend fun copyLocalOriginal(hit: LocalGalleryHit, dest: File): Boolean

    fun openInputStream(uri: String): InputStream?

    fun openFileDescriptor(uri: String): ParcelFileDescriptor?

    @RequiresApi(Build.VERSION_CODES.P)
    fun createImageDecoderSource(uri: String): ImageDecoder.Source? = null

    suspend fun recordSavedToGallery(hash: String, uri: String, bytes: Long)

    /**
     * 供 M3（释放手机空间）移入系统回收站成功后直接调用：
     * 仅当 OrderStore `sourceMissing` 与 `SavedToGalleryStore` 持久更新完成后才确认解绑；
     * 若订单写入失败或备份运行时未就绪，保留待解绑集合并返回 [UnbindReleasedResult.RetryRequired] 以便重试。
     */
    suspend fun unbindReleasedAssets(released: Collection<ReleasedLocalAsset>): UnbindReleasedResult

    fun pendingUnbindAssetsSnapshot(): Set<ReleasedLocalAsset> = emptySet()

    /** 批量移除 `SavedToGalleryStore` 并立即刷新内存索引与修订版本号。 */
    suspend fun invalidate(hashes: Collection<String>)

    suspend fun invalidate()

    suspend fun onDisconnect()
}

internal class DefaultLocalLibraryPort(
    private val savedStore: SavedToGalleryStore,
    private val localOriginals: LocalFirstOriginals<*>,
    private val verifySavedUri: suspend (uri: String, expectedBytes: Long, expectedHash: String) -> Boolean,
    private val findSavedByDisplayName: suspend (AssetMeta) -> SavedGalleryMatch?,
    private val copyUriToFile: suspend (uri: String, dest: File) -> Boolean,
    private val openInputStreamFn: (uri: String) -> InputStream?,
    private val openFileDescriptorFn: (uri: String) -> ParcelFileDescriptor?,
    private val markOrdersSourceMissing: suspend (Collection<ReleasedLocalAsset>) -> Unit =
        ::markReleasedOrdersSourceMissing,
    private val imageDecoderSourceFactory: LocalUriImageDecoderSourceFactory = NullImageDecoderSourceFactory,
) : LocalLibraryPort {
    private val mutex = Mutex()
    private val pendingUnbindAssets = LinkedHashSet<ReleasedLocalAsset>()
    @Volatile
    private var pendingUnbindSnapshot: Set<ReleasedLocalAsset> = emptySet()
    private val _revisions = MutableStateFlow(0L)
    override val revisions: StateFlow<Long> = _revisions.asStateFlow()

    init {
        localOriginals.onMutation = { bumpRevision() }
    }

    override suspend fun resolveValidLocalOriginal(asset: AssetMeta): LocalGalleryHit? {
        val hash = asset.hash.trim()
        if (hash.isEmpty()) return null

        val savedEntry = savedStore.get(hash)
        if (savedEntry != null) {
            val bytesMismatch = asset.bytes > 0L && savedEntry.bytes > 0L && savedEntry.bytes != asset.bytes
            val expectedBytes = if (asset.bytes > 0L) asset.bytes else savedEntry.bytes
            // 验活是挂起调用：取消必须向上传播，绝不能把 CancellationException 当成「文件无效」
            // 而把仍然有效的 SavedToGalleryStore 记录删掉。
            val valid = !bytesMismatch && try {
                verifySavedUri(savedEntry.uri, expectedBytes, hash)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Throwable) {
                false
            }
            if (valid) {
                return LocalGalleryHit(
                    uri = savedEntry.uri,
                    bytes = expectedBytes.coerceAtLeast(savedEntry.bytes),
                    source = LocalGallerySource.SAVED_GALLERY,
                )
            }
            // 自愈闭环：系统相册已被删除、移入回收站或被涂改，立即静默剔除脏记录并解除防重锁。
            mutex.withLock {
                if (savedStore.remove(hash)) {
                    bumpRevision()
                }
            }
        }

        val backupUri = try {
            localOriginals.playableUri(asset)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            null
        }
        if (!backupUri.isNullOrBlank()) {
            return LocalGalleryHit(
                uri = backupUri,
                bytes = asset.bytes.coerceAtLeast(0L),
                source = LocalGallerySource.BACKUP_LEDGER,
            )
        }

        val matched = try {
            findSavedByDisplayName(asset)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            null
        }
        if (matched != null) {
            mutex.withLock {
                savedStore.put(hash, matched.uri, matched.bytes)
                bumpRevision()
            }
            return LocalGalleryHit(
                uri = matched.uri,
                bytes = matched.bytes,
                source = LocalGallerySource.SAVED_GALLERY,
            )
        }
        return null
    }

    override fun peekKnownInGallery(hash: String): Boolean {
        if (hash.isBlank()) return false
        return savedStore.get(hash) != null || localOriginals.peekFind(hash) != null
    }

    override fun knownLocalHashesSnapshot(): Set<String> {
        val out = HashSet<String>(savedStore.savedHashes())
        for (h in localOriginals.knownHashesSnapshot()) {
            out.add(h.lowercase())
        }
        return out
    }

    override suspend fun copyLocalOriginal(hit: LocalGalleryHit, dest: File): Boolean {
        val copied = try {
            copyUriToFile(hit.uri, dest)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            false
        }
        if (!copied) {
            runCatching { dest.delete() }
            return false
        }
        if (hit.bytes > 0L && dest.length() != hit.bytes) {
            runCatching { dest.delete() }
            return false
        }
        return true
    }

    override fun openInputStream(uri: String): InputStream? = openInputStreamFn(uri)

    override fun openFileDescriptor(uri: String): ParcelFileDescriptor? = openFileDescriptorFn(uri)

    @RequiresApi(Build.VERSION_CODES.P)
    override fun createImageDecoderSource(uri: String): ImageDecoder.Source? =
        imageDecoderSourceFactory.create(uri)

    override suspend fun recordSavedToGallery(hash: String, uri: String, bytes: Long) {
        if (hash.isBlank() || uri.isBlank()) return
        mutex.withLock {
            savedStore.put(hash, uri, bytes)
        }
        localOriginals.invalidate()
        bumpRevision()
    }

    override suspend fun unbindReleasedAssets(released: Collection<ReleasedLocalAsset>): UnbindReleasedResult {
        val normalized = released
            .filter { it.mediaId > 0L && it.contentHash.isNotBlank() }
            .map { it.copy(contentHash = it.contentHash.trim().lowercase()) }
        val allPending = mutex.withLock {
            pendingUnbindAssets.addAll(normalized)
            pendingUnbindSnapshot = pendingUnbindAssets.toSet()
            pendingUnbindAssets.toList()
        }
        if (allPending.isEmpty()) return UnbindReleasedResult.Completed
        try {
            // 只标记/删除本批实际移入回收站的条目；同 hash 的其他存活副本保持不动。
            markOrdersSourceMissing(allPending)
        } catch (e: CancellationException) {
            throw e
        } catch (t: Throwable) {
            return UnbindReleasedResult.RetryRequired(
                reason = t.message ?: t.javaClass.simpleName,
                cause = t,
            )
        }
        try {
            mutex.withLock {
                removeSavedEntriesFor(allPending)
                pendingUnbindAssets.removeAll(allPending.toSet())
                pendingUnbindSnapshot = pendingUnbindAssets.toSet()
            }
        } catch (e: CancellationException) {
            throw e
        } catch (t: Throwable) {
            return UnbindReleasedResult.RetryRequired(
                reason = t.message ?: t.javaClass.simpleName,
                cause = t,
            )
        }
        // 重新从 OrderStore 构建索引（而不是按 hash 整段删除）：同 hash 下仍有存活副本时
        // B 会立即回到 LocalSourceIndex，不会被 A 的释放连坐。
        localOriginals.invalidate()
        localOriginals.currentIndex()
        bumpRevision()
        return UnbindReleasedResult.Completed
    }

    /** 只移除 URI 与本次实际释放条目重合的存回记录；hash 相同但 URI 不同的存活副本必须保留。 */
    private fun removeSavedEntriesFor(released: Collection<ReleasedLocalAsset>) {
        val releasedUris = released.mapNotNull { it.mediaStoreUri.takeIf(String::isNotBlank) }.toSet()
        if (releasedUris.isEmpty()) return
        val targets = savedStore.allEntries()
            .filterValues { it.mediaStoreUri in releasedUris }
            .keys
        if (targets.isNotEmpty()) savedStore.remove(targets)
    }

    override fun pendingUnbindAssetsSnapshot(): Set<ReleasedLocalAsset> = pendingUnbindSnapshot

    override suspend fun invalidate(hashes: Collection<String>) {
        if (hashes.isEmpty()) return
        val normalized = hashes.mapNotNull { h -> h.trim().takeIf { it.isNotEmpty() } }
        if (normalized.isEmpty()) return
        val targetSet = normalized.flatMapTo(HashSet(normalized.size * 2)) { listOf(it, it.lowercase()) }
        mutex.withLock {
            savedStore.remove(targetSet)
        }
        localOriginals.markSourceMissing(targetSet)
        bumpRevision()
    }

    override suspend fun invalidate() {
        localOriginals.invalidate()
        bumpRevision()
    }

    override suspend fun onDisconnect() {
        mutex.withLock {
            pendingUnbindAssets.clear()
            pendingUnbindSnapshot = emptySet()
            savedStore.clear()
        }
        localOriginals.invalidate()
        bumpRevision()
    }

    private fun bumpRevision() {
        _revisions.value += 1L
    }
}

internal fun markReleasedOrdersSourceMissing(released: Collection<ReleasedLocalAsset>) {
    if (released.isEmpty()) return
    val store = liveFlowRuntime()?.store
        ?: error("backup flow runtime unavailable for order unbind")
    val refs = released.map {
        Triple(it.mediaId, it.sourceVersion, it.contentHash.trim().lowercase())
    }
    val orderIds = store.readCurrentOrders { orders ->
        orders.filter { order ->
            if (order.state != OrderState.CONFIRMED || order.sourceMissing) return@filter false
            val hash = order.contentHash?.trim()?.lowercase() ?: return@filter false
            refs.any { (mediaId, version, releasedHash) ->
                order.mediaId == mediaId &&
                    order.sourceVersion == version &&
                    hash == releasedHash
            }
        }.map { it.id }.toList()
    }
    for (id in orderIds) {
        store.setSourceMissing(id, true)
    }
}

internal fun createAndroidLocalLibraryPort(
    context: Context,
    savedStore: SavedToGalleryStore,
    localOriginals: LocalFirstOriginals<*>,
    sdkInt: Int = Build.VERSION.SDK_INT,
): DefaultLocalLibraryPort {
    val app = context.applicationContext
    return DefaultLocalLibraryPort(
        savedStore = savedStore,
        localOriginals = localOriginals,
        verifySavedUri = { uri, expectedBytes, expectedHash ->
            withContext(Dispatchers.IO) {
                verifySavedGalleryUri(app, uri, expectedBytes, expectedHash = expectedHash, sdkInt = sdkInt)
            }
        },
        findSavedByDisplayName = { asset ->
            withContext(Dispatchers.IO) {
                findSavedGalleryUriByDisplayName(app, asset, sdkInt = sdkInt)
            }
        },
        copyUriToFile = { uri, dest ->
            withContext(Dispatchers.IO) {
                copyLocalUriToFile(app, uri, dest)
            }
        },
        openInputStreamFn = { uri ->
            runCatching {
                if (uri.startsWith("file://")) {
                    val path = Uri.parse(uri).path ?: uri.removePrefix("file://")
                    File(path).inputStream()
                } else {
                    app.contentResolver.openInputStream(Uri.parse(uri))
                }
            }.getOrNull()
        },
        openFileDescriptorFn = { uri ->
            runCatching {
                if (uri.startsWith("file://")) {
                    val path = Uri.parse(uri).path ?: uri.removePrefix("file://")
                    ParcelFileDescriptor.open(File(path), ParcelFileDescriptor.MODE_READ_ONLY)
                } else {
                    app.contentResolver.openFileDescriptor(Uri.parse(uri), "r")
                }
            }.getOrNull()
        },
        imageDecoderSourceFactory = Api28ImageDecoderSourceFactory(app),
    )
}

internal fun copyLocalUriToFile(context: Context, uriString: String, dest: File): Boolean {
    dest.parentFile?.mkdirs()
    val copied = runCatching {
        if (uriString.startsWith("file://")) {
            val path = Uri.parse(uriString).path ?: uriString.removePrefix("file://")
            File(path).inputStream().use { input ->
                dest.outputStream().use { output -> input.copyTo(output) }
            }
            true
        } else {
            context.contentResolver.openInputStream(Uri.parse(uriString))?.use { input ->
                dest.outputStream().use { output -> input.copyTo(output) }
            } ?: return false
            true
        }
    }.getOrDefault(false)
    if (!copied) {
        runCatching { dest.delete() }
    }
    return copied
}
