package com.hawkeyexb.ppass.backup

import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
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
internal interface LocalLibraryPort {
    val revisions: StateFlow<Long>

    suspend fun resolveValidLocalOriginal(asset: AssetMeta): LocalGalleryHit?

    fun peekKnownInGallery(hash: String): Boolean

    fun knownLocalHashesSnapshot(): Set<String>

    suspend fun copyLocalOriginal(hit: LocalGalleryHit, dest: File): Boolean

    fun openInputStream(uri: String): InputStream?

    fun openFileDescriptor(uri: String): ParcelFileDescriptor?

    suspend fun recordSavedToGallery(hash: String, uri: String, bytes: Long)

    /**
     * 供 M3（释放手机空间）移入系统回收站成功后直接调用：
     * 仅当 OrderStore `sourceMissing` 与 `SavedToGalleryStore` 持久更新完成后才确认解绑；
     * 若订单写入失败或备份运行时未就绪，保留待解绑集合并返回 [UnbindReleasedResult.RetryRequired] 以便重试。
     */
    suspend fun unbindReleasedAssets(hashes: Collection<String>): UnbindReleasedResult

    fun pendingUnbindHashesSnapshot(): Set<String> = emptySet()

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
    private val markOrdersSourceMissing: suspend (Set<String>) -> Unit = ::markConfirmedOrdersSourceMissing,
) : LocalLibraryPort {
    private val mutex = Mutex()
    private val pendingUnbindHashes = HashSet<String>()
    @Volatile
    private var pendingUnbindSnapshot: Set<String> = emptySet()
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
            val valid = !bytesMismatch && runCatching {
                verifySavedUri(savedEntry.uri, expectedBytes, hash)
            }.getOrDefault(false)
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

        val backupUri = runCatching { localOriginals.playableUri(asset) }.getOrNull()
        if (!backupUri.isNullOrBlank()) {
            return LocalGalleryHit(
                uri = backupUri,
                bytes = asset.bytes.coerceAtLeast(0L),
                source = LocalGallerySource.BACKUP_LEDGER,
            )
        }

        val matched = runCatching { findSavedByDisplayName(asset) }.getOrNull()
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
        val copied = runCatching { copyUriToFile(hit.uri, dest) }.getOrDefault(false)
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

    override suspend fun recordSavedToGallery(hash: String, uri: String, bytes: Long) {
        if (hash.isBlank() || uri.isBlank()) return
        mutex.withLock {
            savedStore.put(hash, uri, bytes)
        }
        localOriginals.invalidate()
        bumpRevision()
    }

    override suspend fun unbindReleasedAssets(hashes: Collection<String>): UnbindReleasedResult {
        val normalized = hashes.mapNotNull { h -> h.trim().takeIf { it.isNotEmpty() } }
        val normalizedLower = normalized.map { it.lowercase() }
        val allPending = mutex.withLock {
            pendingUnbindHashes.addAll(normalizedLower)
            pendingUnbindSnapshot = pendingUnbindHashes.toSet()
            pendingUnbindHashes.toList()
        }
        if (allPending.isEmpty()) return UnbindReleasedResult.Completed
        val targetSet = allPending.flatMapTo(HashSet(allPending.size * 2)) { listOf(it, it.uppercase()) }
        try {
            markOrdersSourceMissing(targetSet)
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
                savedStore.remove(targetSet)
                pendingUnbindHashes.removeAll(allPending.toSet())
                pendingUnbindSnapshot = pendingUnbindHashes.toSet()
            }
        } catch (e: CancellationException) {
            throw e
        } catch (t: Throwable) {
            return UnbindReleasedResult.RetryRequired(
                reason = t.message ?: t.javaClass.simpleName,
                cause = t,
            )
        }
        localOriginals.markSourceMissing(targetSet)
        bumpRevision()
        return UnbindReleasedResult.Completed
    }

    override fun pendingUnbindHashesSnapshot(): Set<String> = pendingUnbindSnapshot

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
            pendingUnbindHashes.clear()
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

internal fun markConfirmedOrdersSourceMissing(hashes: Set<String>) {
    if (hashes.isEmpty()) return
    val store = liveFlowRuntime()?.store
        ?: error("backup flow runtime unavailable for order unbind")
    val orderIds = store.readCurrentOrders { orders ->
        orders.filter { order ->
            order.state == OrderState.CONFIRMED &&
                !order.sourceMissing &&
                order.contentHash?.let { h -> h in hashes || h.lowercase() in hashes } == true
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
