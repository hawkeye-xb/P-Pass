package com.hawkeyexb.ppass.backup

import android.content.Context
import android.net.Uri
import com.hawkeyexb.ppass.backup.flow.liveFlowRuntime
import com.hawkeyexb.ppass.cache.AppMediaCache
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.cache.atomicCommitOriginalToBucket
import com.hawkeyexb.ppass.cache.atomicCommitOriginalToDirectory
import com.hawkeyexb.ppass.cache.createInflightPartFile
import com.hawkeyexb.ppass.cache.findCompleteOriginalInBucket
import com.hawkeyexb.ppass.cache.originalBucketPrefix
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.ui.ActiveBatchShareRegistry
import com.hawkeyexb.ppass.ui.OriginalFailureReason
import com.hawkeyexb.ppass.ui.OriginalHandle
import com.hawkeyexb.ppass.ui.OriginalLoadPhase
import com.hawkeyexb.ppass.ui.PageAssetState
import com.hawkeyexb.ppass.ui.TimelineLoader
import com.hawkeyexb.ppass.ui.ViewerDisplaySource
import com.hawkeyexb.ppass.ui.allocatableCacheBytes
import com.hawkeyexb.ppass.ui.mimeExtension
import com.hawkeyexb.ppass.ui.sniffMimeFromHeader
import java.io.File
import java.nio.file.Files
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

internal const val ORIGINAL_STORAGE_MARGIN_BYTES: Long = 32L * 1024L * 1024L

internal fun requiredFreeBytesForViewOrShare(declaredBytes: Long): Long =
    declaredBytes.coerceAtLeast(0L) + ORIGINAL_STORAGE_MARGIN_BYTES

internal fun requiredFreeBytesForSave(declaredBytes: Long): Long {
    val safe = declaredBytes.coerceAtLeast(0L)
    val doubled = if (safe > Long.MAX_VALUE / 2L) Long.MAX_VALUE else safe * 2L
    return if (doubled > Long.MAX_VALUE - ORIGINAL_STORAGE_MARGIN_BYTES) {
        Long.MAX_VALUE
    } else {
        doubled + ORIGINAL_STORAGE_MARGIN_BYTES
    }
}

/**
 * 静态原图流式字节上限熔断器（对齐 iOS `SizeGuard`）：
 * 收到的字节数超过 `declaredBytes` 立即中止传输。
 */
internal class OriginalSizeGuard(
    private val declaredBytes: Long,
    private val onExceed: () -> Unit,
) {
    @Volatile
    var exceededAt: Long = -1L
        private set

    fun onBytes(receivedBytes: Long) {
        if (declaredBytes > 0L && receivedBytes > declaredBytes && exceededAt < 0L) {
            exceededAt = receivedBytes
            onExceed()
        }
    }
}

internal enum class SubscriberPurpose {
    VIEW,
    SAVE,
    SHARE,
}

internal sealed interface OriginalAcquireResult {
    data class Ready(val filePath: String, val isOversizedSlot: Boolean) : OriginalAcquireResult
    data class LocalUriReady(val uri: String) : OriginalAcquireResult
    data class Failed(val reason: OriginalFailureReason) : OriginalAcquireResult
}

internal sealed interface SaveOriginalResult {
    data class Saved(val uri: String, val alreadyExisted: Boolean) : SaveOriginalResult
    data class Failed(val reason: OriginalFailureReason) : SaveOriginalResult
}

internal sealed interface SingleShareResult {
    data class DirectUri(val uri: String) : SingleShareResult
    data class TempFile(val filePath: String, val sessionDirPath: String) : SingleShareResult
    data class Failed(val reason: OriginalFailureReason) : SingleShareResult
}

internal class OriginalFetchFailureException(
    val reason: OriginalFailureReason,
    message: String,
) : RuntimeException(message)

/**
 * 第 2 层 · 统一原图协调器（#1732 0.13.3 单一事实源）：
 * - 统一编排 `L1 本机图库 -> L2 桶 4（及巨图会话槽）-> L3 远端传输` 单行道；
 * - 按 `hash` 维护 `inFlight[hash]` 去重（并发查看/保存/分享合并为 1 条远端下载）；
 * - 支持引用计数取消语义：仅查看订阅归零时取消网络流并删 `.part`；挂有保存订阅时关闭看图器仍后台写完相册；
 * - `.inflight-<UUID>.part` + `OriginalSizeGuard` + 字节数 & BLAKE3 双校验原子入桶；
 * - 写入系统相册且可读后触发「晋升即清桶」；
 * - 极低空间余量预检（`bytes + 32 MiB` / `2 * bytes + 32 MiB`）先按 `4->3->2->1` 回收再拦截报错；
 * - 离线秒报与 `Reason::NotFound` 护栏（严禁抹除桶 1/桶 2 已缓存的 256/1440 底图）。
 */
internal class OriginalAssetCoordinator(
    private val localLibrary: LocalLibraryPort,
    private val cache: ThreeBucketCache,
    private val remotePort: RemoteBlobPort,
    private val saveFileToGallery: suspend (File, AssetMeta) -> SaveResult,
    private val saveUriToGallery: suspend (String, AssetMeta) -> SaveResult,
    private val freeSpaceBytes: () -> Long,
    private val shareRootDir: () -> File,
    private val coordinatorScope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
    private val verifySavedReadable: suspend (hash: String, uri: String, bytes: Long) -> Boolean = { _, _, _ -> true },
    private val verifyBlake3: (File) -> String = { file -> file.inputStream().buffered().use(::blake3Hex) },
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val resolveDeclaredBytes: suspend (AssetMeta) -> Long? = { null },
    private val log: (String) -> Unit = { runCatching { PLog.i("PPassOriginals", it) } },
) {
    private data class Subscriber(
        val id: Long,
        val purpose: SubscriberPurpose,
    )

    private data class InFlightTask(
        val hashKey: String,
        val deferred: CompletableDeferred<OriginalAcquireResult>,
        val subscribers: MutableList<Subscriber> = mutableListOf(),
        @Volatile var job: Job? = null,
        @Volatile var partFilePath: String? = null,
        @Volatile var slotDirPath: String? = null,
    )

    private data class OversizedSlot(
        val filePath: String,
        val dirPath: String,
        val declaredBytes: Long,
    )

    private val mutex = Mutex()
    @Volatile
    private var closed = false
    private val inFlight = HashMap<String, InFlightTask>()
    private val oversizedSlots = ConcurrentHashMap<String, OversizedSlot>()
    private val leaseCounts = HashMap<String, Int>()
    private val pendingPromoteEvictions = HashSet<String>()
    private val activeSaveJobs = HashMap<String, MutableSet<Job>>()
    private val activeStagingJobs = HashSet<Job>()
    private val activeWriterJobs = ConcurrentHashMap.newKeySet<Job>()
    private val subscriberSeq = AtomicLong(0L)

    private fun trackWriterJob(job: Job) {
        activeWriterJobs.add(job)
        job.invokeOnCompletion { activeWriterJobs.remove(job) }
    }

    fun isOversizedForBucket4(bytes: Long): Boolean {
        val bucket4Limit = cache.quota.limitFor(CacheBucket.ORIGINALS)
        return bucket4Limit <= 0L || bytes > bucket4Limit
    }

    private suspend fun resolveEffectiveAsset(asset: AssetMeta): AssetMeta {
        if (asset.bytes > 0L) return asset
        val resolved = runCatching { resolveDeclaredBytes(asset) }.getOrNull()?.takeIf { it > 0L }
        return if (resolved != null) asset.copy(bytes = resolved) else asset
    }

    /**
     * 探测单张照片当前物理真态并投射 [PageAssetState]。
     * 严格只返回本地文件路径/URI 句柄与状态，不解码位图。
     */
    suspend fun probeAsset(asset: AssetMeta): PageAssetState {
        val effective = resolveEffectiveAsset(asset)
        val hash = effective.hash.trim()
        if (hash.isEmpty()) {
            return PageAssetState(
                assetHash = asset.hash,
                inSystemGallery = false,
                displaySource = ViewerDisplaySource.PREVIEW_1440,
            )
        }
        val localHit = runCatching { localLibrary.resolveValidLocalOriginal(effective) }.getOrNull()
        if (localHit != null) {
            return PageAssetState(
                assetHash = asset.hash,
                inSystemGallery = true,
                displaySource = ViewerDisplaySource.LOCAL_ORIGINAL,
                originalHandle = OriginalHandle.LocalUri(localHit.uri),
                loadPhase = OriginalLoadPhase.READY,
            )
        }
        val cached = findAvailableLocalFile(effective)
        if (cached != null) {
            return PageAssetState(
                assetHash = asset.hash,
                inSystemGallery = false,
                displaySource = ViewerDisplaySource.LOCAL_ORIGINAL,
                originalHandle = OriginalHandle.CachedFile(
                    filePath = cached.first.absolutePath,
                    isOversizedSlot = cached.second,
                ),
                loadPhase = OriginalLoadPhase.READY,
            )
        }
        return PageAssetState(
            assetHash = asset.hash,
            inSystemGallery = false,
            displaySource = ViewerDisplaySource.PREVIEW_1440,
            originalHandle = null,
            loadPhase = OriginalLoadPhase.IDLE,
        )
    }

    /** 只读查找本地已就绪的桶 4 文件或巨图会话槽（供看图器、动图本地切片、批量复用）。 */
    fun findAvailableLocalFile(asset: AssetMeta): Pair<File, Boolean>? {
        if (asset.hash.isBlank()) return null
        if (asset.bytes > 0L) {
            val bucketFile = findCompleteOriginalInBucket(cache, asset.hash, asset.bytes)
            if (bucketFile != null) return bucketFile to false
        }
        val slot = oversizedSlots[normKey(asset.hash)] ?: return null
        val slotFile = File(slot.filePath)
        val expected = if (asset.bytes > 0L) asset.bytes else slot.declaredBytes
        return if (slotFile.isFile && expected > 0L && slotFile.length() == expected) {
            slotFile to true
        } else {
            null
        }
    }

    /** 持有活跃引用保护（桶 4 `protect(prefix)` 或巨图会话槽保活）。 */
    suspend fun acquireLease(hash: String) {
        val key = normKey(hash)
        if (key.isEmpty()) return
        val protectPrefix = originalBucketPrefix(key)
        mutex.withLock {
            val prev = leaseCounts[key] ?: 0
            leaseCounts[key] = prev + 1
            if (prev == 0) {
                cache.protect(protectPrefix)
            }
        }
    }

    /** 供 UI 生命周期在非取消作用域内配对获取保护锁。 */
    fun acquireLeaseAsync(hash: String): Job = coordinatorScope.launch {
        acquireLease(hash)
    }

    /** 释放活跃引用保护；归零时清理巨图会话槽与待晋升淘汰的桶 4 重复副本。 */
    suspend fun releaseLease(hash: String) {
        val key = normKey(hash)
        if (key.isEmpty()) return
        val protectPrefix = originalBucketPrefix(key)
        var shouldUnprotect = false
        var shouldEvictBucket4 = false
        var slotToRemove: OversizedSlot? = null
        mutex.withLock {
            val count = leaseCounts[key] ?: return
            if (count <= 1) {
                leaseCounts.remove(key)
                shouldUnprotect = true
                if (pendingPromoteEvictions.remove(key)) {
                    shouldEvictBucket4 = true
                }
                val stillInFlight = inFlight.containsKey(key) || !activeSaveJobs[key].isNullOrEmpty()
                if (!stillInFlight) {
                    slotToRemove = oversizedSlots.remove(key)
                }
            } else {
                leaseCounts[key] = count - 1
            }
        }
        if (shouldUnprotect) {
            cache.unprotect(protectPrefix)
        }
        if (shouldEvictBucket4) {
            cache.removeByPrefixIfUnprotected(CacheBucket.ORIGINALS, protectPrefix)
        }
        slotToRemove?.let { slot ->
            cleanupSlotDir(File(slot.dirPath))
        }
    }

    private suspend fun finishSaveJobAndCleanupSlot(key: String, job: Job) {
        var slotToRemove: OversizedSlot? = null
        mutex.withLock {
            activeSaveJobs[key]?.let { jobs ->
                jobs.remove(job)
                if (jobs.isEmpty()) {
                    activeSaveJobs.remove(key)
                }
            }
            val leaseCount = leaseCounts[key] ?: 0
            val stillInFlight = inFlight.containsKey(key) || !activeSaveJobs[key].isNullOrEmpty()
            if (leaseCount == 0 && !stillInFlight) {
                slotToRemove = oversizedSlots.remove(key)
            }
        }
        slotToRemove?.let { slot ->
            cleanupSlotDir(File(slot.dirPath))
        }
    }

    /** 供 UI `onDispose` 在独立协程作用域等待对应获取完成后安全释放引用锁。 */
    fun releaseLeaseAfter(acquireJob: Job, hash: String): Job = coordinatorScope.launch {
        runCatching { acquireJob.join() }
        releaseLease(hash)
    }

    /**
     * 查看原图（`L1 -> L2 -> L3` Single-Flight）：
     * 查看协程取消时自动递减 `VIEW` 订阅；无其他 `SAVE`/`SHARE` 订阅时取消网络流并销毁 `.part`。
     */
    suspend fun ensureOriginalForView(asset: AssetMeta): OriginalAcquireResult {
        val effective = resolveEffectiveAsset(asset)
        val probed = probeAsset(effective)
        when (val handle = probed.originalHandle) {
            is OriginalHandle.CachedFile -> {
                return OriginalAcquireResult.Ready(handle.filePath, handle.isOversizedSlot)
            }
            is OriginalHandle.LocalUri -> {
                return OriginalAcquireResult.LocalUriReady(handle.uri)
            }
            null -> Unit
        }
        return fetchSingleFlight(effective, SubscriberPurpose.VIEW)
    }

    /**
     * 保存回系统相册（`L1 -> L2 -> L3` 单行道 + 后台不中断 + 晋升即清桶）：
     * 在 `coordinatorScope` 中独立运行，即使用户关闭看图器仍可完成保存并写入相册与 `SavedToGalleryStore`。
     */
    suspend fun saveOriginalToGallery(asset: AssetMeta): SaveOriginalResult {
        val key = normKey(asset.hash)
        if (key.isEmpty()) return SaveOriginalResult.Failed(OriginalFailureReason.UNAVAILABLE)
        if (closed) return SaveOriginalResult.Failed(OriginalFailureReason.FAILED)

        val bodyEntered = AtomicBoolean(false)
        lateinit var selfRef: Deferred<SaveOriginalResult>
        val saveDeferred = mutex.withLock {
            if (closed) return SaveOriginalResult.Failed(OriginalFailureReason.FAILED)
            val deferred = coordinatorScope.async(start = CoroutineStart.LAZY) {
                bodyEntered.set(true)
                try {
                    executeSaveOriginal(asset, key)
                } finally {
                    withContext(NonCancellable) {
                        finishSaveJobAndCleanupSlot(key, selfRef)
                    }
                }
            }
            selfRef = deferred
            activeSaveJobs.getOrPut(key) { HashSet() }.add(deferred)
            trackWriterJob(deferred)
            deferred.invokeOnCompletion {
                if (!bodyEntered.get()) {
                    coordinatorScope.launch(NonCancellable) {
                        finishSaveJobAndCleanupSlot(key, deferred)
                    }
                }
            }
            deferred
        }
        saveDeferred.start()
        return saveDeferred.await()
    }

    @Suppress("UNUSED_VARIABLE")
    private suspend fun executeSaveOriginal(asset: AssetMeta, key: String): SaveOriginalResult {
        val effective = resolveEffectiveAsset(asset)
        // 1. L1 本机图库命中（原拍未删或已存回且未删改）：幂等轻提示「已在相册」，不重写；并清理残留桶 4 副本。
        val localHit = runCatching { localLibrary.resolveValidLocalOriginal(effective) }.getOrNull()
        if (localHit != null) {
            val bytes = effective.bytes.coerceAtLeast(localHit.bytes)
            promoteAndEvictBucket4IfReadable(key, localHit.uri, bytes)
            return SaveOriginalResult.Saved(localHit.uri, alreadyExisted = true)
        }

        // 2. L2 桶 4 或巨图槽命中：0 网络写入相册并触发「晋升即清桶」。
        val cached = findAvailableLocalFile(effective)
        if (cached != null) {
            acquireLease(effective.hash)
            try {
                val allowedBuckets = if (cached.second) {
                    CacheBucket.ISOLATED_RECLAIM_ORDER
                } else {
                    CacheBucket.LOW_SPACE_EVICTION_ORDER
                }
                val neededBytes = effective.bytes.takeIf { it > 0L } ?: cached.first.length()
                if (!ensureStorageHeadroom(requiredFreeBytesForViewOrShare(neededBytes), allowedBuckets)) {
                    return SaveOriginalResult.Failed(OriginalFailureReason.STORAGE_LOW_FOR_SAVE)
                }
                val saved = runCatching { saveFileToGallery(cached.first, effective) }
                    .getOrElse {
                        return SaveOriginalResult.Failed(OriginalFailureReason.FAILED)
                    }
                val uriStr = saved.uri.toString()
                val savedBytes = effective.bytes.coerceAtLeast(cached.first.length())
                localLibrary.recordSavedToGallery(effective.hash, uriStr, savedBytes)
                promoteAndEvictBucket4IfReadable(key, uriStr, savedBytes)
                return SaveOriginalResult.Saved(uriStr, alreadyExisted = saved.alreadyExisted)
            } finally {
                releaseLease(effective.hash)
            }
        }

        // 3. L3 单行道拉入桶 4（或巨图槽），再写入系统相册与「晋升即清桶」。
        return when (val fetched = fetchSingleFlight(effective, SubscriberPurpose.SAVE)) {
            is OriginalAcquireResult.LocalUriReady -> {
                SaveOriginalResult.Saved(fetched.uri, alreadyExisted = true)
            }
            is OriginalAcquireResult.Failed -> SaveOriginalResult.Failed(
                if (fetched.reason == OriginalFailureReason.STORAGE_LOW_FOR_VIEW) {
                    OriginalFailureReason.STORAGE_LOW_FOR_SAVE
                } else {
                    fetched.reason
                },
            )
            is OriginalAcquireResult.Ready -> {
                acquireLease(effective.hash)
                try {
                    val file = File(fetched.filePath)
                    val saved = runCatching { saveFileToGallery(file, effective) }
                        .getOrElse {
                            return SaveOriginalResult.Failed(OriginalFailureReason.FAILED)
                        }
                    val uriStr = saved.uri.toString()
                    val savedBytes = effective.bytes.coerceAtLeast(file.length())
                    localLibrary.recordSavedToGallery(effective.hash, uriStr, savedBytes)
                    promoteAndEvictBucket4IfReadable(key, uriStr, savedBytes)
                    SaveOriginalResult.Saved(uriStr, alreadyExisted = saved.alreadyExisted)
                } finally {
                    releaseLease(effective.hash)
                }
            }
        }
    }

    /** 单张分享准备（`L1 -> L2 -> L3` 单行道；桶 4 文件经 `Dispatchers.IO` 硬链/拷贝满足 FileProvider 并保持租约至复制结束）。 */
    suspend fun prepareSingleShare(asset: AssetMeta): SingleShareResult {
        val effective = resolveEffectiveAsset(asset)
        val localHit = runCatching { localLibrary.resolveValidLocalOriginal(effective) }.getOrNull()
        if (localHit != null) {
            if (localHit.uri.startsWith("content://")) {
                return SingleShareResult.DirectUri(localHit.uri)
            }
            if (localHit.uri.startsWith("file://")) {
                val path = runCatching { Uri.parse(localHit.uri).path }.getOrNull()
                    ?: localHit.uri.removePrefix("file://")
                val file = File(path)
                if (file.isFile) {
                    return materializeShareTempFile(file, effective)
                }
            }
        }

        val cached = findAvailableLocalFile(effective)
        if (cached != null) {
            acquireLease(effective.hash)
            return try {
                materializeShareTempFile(cached.first, effective)
            } finally {
                releaseLease(effective.hash)
            }
        }

        return when (val fetched = fetchSingleFlight(effective, SubscriberPurpose.SHARE)) {
            is OriginalAcquireResult.LocalUriReady -> {
                val uri = fetched.uri
                if (uri.startsWith("file://")) {
                    materializeShareTempFile(File(java.net.URI(uri)), effective)
                } else {
                    SingleShareResult.DirectUri(uri)
                }
            }
            is OriginalAcquireResult.Failed -> SingleShareResult.Failed(fetched.reason)
            is OriginalAcquireResult.Ready -> {
                acquireLease(effective.hash)
                try {
                    materializeShareTempFile(File(fetched.filePath), effective)
                } finally {
                    releaseLease(effective.hash)
                }
            }
        }
    }

    /**
     * 批量保存/批量分享未命中时使用的隔离下载入口：
     * - 允许未知长度（`bytes == 0`，如镜像相册补齐前）先补齐权威字节数，补齐不到时按未知长度直写且严格校验 `BLAKE3`；
     * - 校验离线与空间余量（**仅允许回收桶 4 / 桶 3**，严禁触及桶 1 缩略图与桶 2 预览图）；
     * - 经同目录 `.inflight-<UUID>.part` + `OriginalSizeGuard` + `BLAKE3` 校验落盘至指定 `dest`。
     */
    suspend fun downloadToIsolatedStaging(
        asset: AssetMeta,
        dest: File,
        requiredFreeBytes: Long = requiredFreeBytesForViewOrShare(asset.bytes),
        isForSave: Boolean = false,
    ): File {
        val hash = asset.hash.trim()
        if (hash.isEmpty()) {
            throw OriginalFetchFailureException(OriginalFailureReason.UNAVAILABLE, "invalid asset metadata")
        }
        val effective = resolveEffectiveAsset(asset)
        val callersJob = currentCoroutineContext()[Job]
        mutex.withLock {
            if (closed) {
                throw CancellationException("coordinator closed")
            }
            if (callersJob != null) {
                activeStagingJobs.add(callersJob)
                activeWriterJobs.add(callersJob)
            }
        }
        val parent = dest.absoluteFile.parentFile ?: shareRootDir()
        val partFile = createInflightPartFile(parent)
        try {
            if (!remotePort.isComputerOnline()) {
                throw OriginalFetchFailureException(OriginalFailureReason.COMPUTER_OFFLINE, "computer offline")
            }
            val effectiveRequired = when {
                isForSave && effective.bytes > 0L -> requiredFreeBytesForSave(effective.bytes)
                asset.bytes <= 0L && effective.bytes > 0L -> maxOf(requiredFreeBytes, requiredFreeBytesForViewOrShare(effective.bytes))
                else -> requiredFreeBytes.coerceAtLeast(ORIGINAL_STORAGE_MARGIN_BYTES)
            }
            if (!ensureStorageHeadroom(effectiveRequired, CacheBucket.ISOLATED_RECLAIM_ORDER)) {
                throw OriginalFetchFailureException(OriginalFailureReason.STORAGE_LOW_FOR_VIEW, "insufficient phone storage")
            }
            val dlJob = java.util.concurrent.atomic.AtomicReference<Job?>(null)
            val guard = OriginalSizeGuard(effective.bytes) {
                dlJob.get()?.cancel()
                runCatching { partFile.delete() }
            }
            kotlinx.coroutines.coroutineScope {
                val job = launch(start = CoroutineStart.LAZY) {
                    remotePort.downloadOriginal(hash, partFile, effective.bytes) { received, _ ->
                        guard.onBytes(received)
                    }
                }
                dlJob.set(job)
                job.start()
                job.join()
            }
            if (guard.exceededAt >= 0L) {
                throw RemoteBlobException.ExceedsDeclaredSize(effective.bytes, guard.exceededAt)
            }
            if (closed) {
                throw CancellationException("coordinator closed")
            }
            val committed = atomicCommitOriginalToDirectory(
                targetDir = parent,
                partFile = partFile,
                hash = hash,
                declaredBytes = effective.bytes,
                isVideo = effective.mediaType.startsWith("video"),
                allowUnknownDeclaredBytes = effective.bytes <= 0L,
                verifyBlake3 = verifyBlake3,
            )
            if (closed) {
                runCatching { committed.delete() }
                throw CancellationException("coordinator closed")
            }
            if (committed != dest) {
                if (!committed.renameTo(dest)) {
                    committed.copyTo(dest, overwrite = true)
                    committed.delete()
                }
            }
            return dest
        } catch (e: CancellationException) {
            runCatching { partFile.delete() }
            runCatching { dest.delete() }
            throw e
        } catch (t: Throwable) {
            runCatching { partFile.delete() }
            runCatching { dest.delete() }
            if (t is OriginalFetchFailureException) throw t
            throw OriginalFetchFailureException(mapRemoteExceptionToReason(t), t.message ?: "staging fetch failed")
        } finally {
            if (callersJob != null) {
                activeWriterJobs.remove(callersJob)
                withContext(NonCancellable) {
                    mutex.withLock {
                        activeStagingJobs.remove(callersJob)
                    }
                }
            }
        }
    }

    /** 公开给批量任务做「晋升即清桶」：若当前无活跃引用则立删桶 4，否则标记释放后删除。 */
    suspend fun evictBucket4OnGalleryPromotion(hash: String, uri: String, bytes: Long) {
        val key = normKey(hash)
        if (key.isEmpty()) return
        promoteAndEvictBucket4IfReadable(key, uri, bytes)
    }

    /** 查询本地桶 4 是否有活跃引用保护（主要供测试诊断）。 */
    suspend fun activeLeaseCount(hash: String): Int = mutex.withLock {
        leaseCounts[normKey(hash)] ?: 0
    }

    /** 断开配对或清理时关闭新任务入口、取消所有在途任务并等待写入协程退出，再清扫全部巨图会话槽。 */
    suspend fun cancelAll() {
        val snapshot = mutex.withLock {
            closed = true
            val tasksCopy = inFlight.values.toList()
            inFlight.clear()
            pendingPromoteEvictions.clear()
            leaseCounts.clear()
            val saveJobsCopy = activeSaveJobs.values.flatten()
            activeSaveJobs.clear()
            val stagingJobsCopy = activeStagingJobs.toList()
            activeStagingJobs.clear()
            val writerJobsCopy = activeWriterJobs.toList()
            val slotsCopy = oversizedSlots.values.toList()
            oversizedSlots.clear()
            CancelSnapshot(tasksCopy, saveJobsCopy, stagingJobsCopy, writerJobsCopy, slotsCopy)
        }
        for (task in snapshot.tasks) {
            task.job?.cancel()
            task.deferred.cancel()
        }
        for (job in snapshot.saveJobs) {
            job.cancel()
        }
        for (job in snapshot.stagingJobs) {
            job.cancel()
        }
        for (job in snapshot.writerJobs) {
            job.cancel()
        }
        val allJobs = (
            snapshot.tasks.mapNotNull { it.job } +
                snapshot.saveJobs +
                snapshot.stagingJobs +
                snapshot.writerJobs
            ).distinct()
        withTimeoutOrNull(3_000L) {
            for (job in allJobs) {
                runCatching { job.join() }
            }
        }
        for (task in snapshot.tasks) {
            task.partFilePath?.let { runCatching { File(it).delete() } }
            task.slotDirPath?.let { cleanupSlotDir(File(it)) }
        }
        val trailingSlots = mutex.withLock {
            val copy = oversizedSlots.values.toList()
            oversizedSlots.clear()
            copy
        }
        for (slot in snapshot.slots + trailingSlots) {
            cleanupSlotDir(File(slot.dirPath))
        }
    }

    private data class CancelSnapshot(
        val tasks: List<InFlightTask>,
        val saveJobs: List<Job>,
        val stagingJobs: List<Job>,
        val writerJobs: List<Job>,
        val slots: List<OversizedSlot>,
    )

    private suspend fun fetchSingleFlight(
        asset: AssetMeta,
        purpose: SubscriberPurpose,
    ): OriginalAcquireResult {
        val effective = resolveEffectiveAsset(asset)
        val key = normKey(effective.hash)
        if (key.isEmpty()) {
            return OriginalAcquireResult.Failed(OriginalFailureReason.UNAVAILABLE)
        }
        if (closed) {
            return OriginalAcquireResult.Failed(OriginalFailureReason.FAILED)
        }
        val subscriber = Subscriber(subscriberSeq.incrementAndGet(), purpose)
        val oversized = effective.bytes <= 0L || isOversizedForBucket4(effective.bytes)
        val allowedBuckets = if (oversized) {
            CacheBucket.ISOLATED_RECLAIM_ORDER
        } else {
            CacheBucket.LOW_SPACE_EVICTION_ORDER
        }

        var jobToStart: Job? = null
        lateinit var task: InFlightTask
        mutex.withLock {
            if (closed) {
                return OriginalAcquireResult.Failed(OriginalFailureReason.FAILED)
            }
            val existing = inFlight[key]
            if (existing != null && !existing.deferred.isCompleted) {
                task = existing
                existing.subscribers.add(subscriber)
            } else {
                // 启动新任务前先复查本地缓存与前置条件。
                val localReady = findAvailableLocalFile(effective)
                if (localReady != null) {
                    return OriginalAcquireResult.Ready(localReady.first.absolutePath, localReady.second)
                }
                if (!remotePort.isComputerOnline()) {
                    return OriginalAcquireResult.Failed(OriginalFailureReason.COMPUTER_OFFLINE)
                }
                val required = if (purpose == SubscriberPurpose.SAVE) {
                    requiredFreeBytesForSave(effective.bytes)
                } else {
                    requiredFreeBytesForViewOrShare(effective.bytes)
                }
                if (!ensureStorageHeadroom(required, allowedBuckets)) {
                    return OriginalAcquireResult.Failed(
                        if (purpose == SubscriberPurpose.SAVE) {
                            OriginalFailureReason.STORAGE_LOW_FOR_SAVE
                        } else {
                            OriginalFailureReason.STORAGE_LOW_FOR_VIEW
                        },
                    )
                }
                task = InFlightTask(
                    hashKey = key,
                    deferred = CompletableDeferred(),
                    subscribers = mutableListOf(subscriber),
                )
                val lazyJob = coordinatorScope.launch(start = CoroutineStart.LAZY) {
                    runSingleFlightDownload(effective, key, task, oversized)
                }
                task.job = lazyJob
                inFlight[key] = task
                trackWriterJob(lazyJob)
                jobToStart = lazyJob
            }
        }

        if (jobToStart == null && purpose == SubscriberPurpose.SAVE) {
            // 已有查看任务在飞时追加保存订阅：预先核对保存空间余量，超大单图严禁回收桶 1 / 桶 2。
            if (!ensureStorageHeadroom(requiredFreeBytesForViewOrShare(effective.bytes), allowedBuckets)) {
                withContext(NonCancellable) {
                    removeSubscriberAndCancelIfEmpty(key, subscriber)
                }
                return OriginalAcquireResult.Failed(OriginalFailureReason.STORAGE_LOW_FOR_SAVE)
            }
        }

        jobToStart?.start()

        return try {
            task.deferred.await()
        } catch (e: CancellationException) {
            withContext(NonCancellable) {
                removeSubscriberAndCancelIfEmpty(key, subscriber)
            }
            throw e
        } finally {
            withContext(NonCancellable) {
                removeSubscriberOnly(key, subscriber)
            }
        }
    }

    private suspend fun runSingleFlightDownload(
        asset: AssetMeta,
        key: String,
        task: InFlightTask,
        oversized: Boolean,
    ) {
        val targetDir = if (oversized) {
            val dir = File(shareRootDir(), "session-oversized-${key.take(16)}-${UUID.randomUUID().toString().take(8)}")
            ActiveBatchShareRegistry.register(dir)
            task.slotDirPath = dir.absolutePath
            dir
        } else {
            cache.bucketDir(CacheBucket.ORIGINALS)
        }
        val partFile = try {
            if (closed) throw CancellationException("coordinator closed")
            createInflightPartFile(targetDir)
        } catch (t: Throwable) {
            if (oversized) cleanupSlotDir(targetDir)
            withContext(NonCancellable) {
                completeTask(key, task, OriginalAcquireResult.Failed(OriginalFailureReason.FAILED))
            }
            return
        }
        task.partFilePath = partFile.absolutePath
        val protectPrefix = originalBucketPrefix(key)
        var bucket4Protected = false
        if (!oversized) {
            cache.protect(protectPrefix)
            bucket4Protected = true
        }
        val guard = OriginalSizeGuard(asset.bytes) {
            task.job?.cancel()
            runCatching { partFile.delete() }
        }
        try {
            remotePort.downloadOriginal(asset.hash, partFile, asset.bytes) { received, _ ->
                guard.onBytes(received)
            }
            if (guard.exceededAt >= 0L) {
                throw RemoteBlobException.ExceedsDeclaredSize(asset.bytes, guard.exceededAt)
            }
            if (closed) {
                throw CancellationException("coordinator closed")
            }
            val committed = if (oversized) {
                val file = atomicCommitOriginalToDirectory(
                    targetDir = targetDir,
                    partFile = partFile,
                    hash = asset.hash,
                    declaredBytes = asset.bytes,
                    isVideo = asset.mediaType.startsWith("video"),
                    allowUnknownDeclaredBytes = asset.bytes <= 0L,
                    verifyBlake3 = verifyBlake3,
                )
                val aborted = mutex.withLock {
                    if (closed) {
                        true
                    } else {
                        oversizedSlots[key] = OversizedSlot(
                            filePath = file.absolutePath,
                            dirPath = targetDir.absolutePath,
                            declaredBytes = file.length(),
                        )
                        false
                    }
                }
                if (aborted) {
                    runCatching { file.delete() }
                    cleanupSlotDir(targetDir)
                    throw CancellationException("coordinator closed")
                }
                file
            } else {
                val file = atomicCommitOriginalToBucket(
                    cache = cache,
                    partFile = partFile,
                    hash = asset.hash,
                    declaredBytes = asset.bytes,
                    isVideo = asset.mediaType.startsWith("video"),
                    verifyBlake3 = verifyBlake3,
                )
                if (closed) {
                    if (bucket4Protected) {
                        bucket4Protected = false
                        cache.unprotect(protectPrefix)
                    }
                    cache.removeByPrefixIfUnprotected(CacheBucket.ORIGINALS, protectPrefix)
                    throw CancellationException("coordinator closed")
                }
                file
            }
            completeTask(key, task, OriginalAcquireResult.Ready(committed.absolutePath, oversized))
        } catch (e: CancellationException) {
            runCatching { partFile.delete() }
            if (oversized) cleanupSlotDir(targetDir)
            withContext(NonCancellable) {
                completeTask(key, task, OriginalAcquireResult.Failed(OriginalFailureReason.FAILED))
            }
        } catch (t: Throwable) {
            runCatching { partFile.delete() }
            if (oversized) cleanupSlotDir(targetDir)
            val reason = mapRemoteExceptionToReason(t)
            runCatching { log("original fetch failed hash=${key.take(12)} reason=$reason msg=${t.message}") }
            // Reason::NotFound 等远端失败绝不删桶 1 / 桶 2 已缓存的 256 / 1440 底图。
            completeTask(key, task, OriginalAcquireResult.Failed(reason))
        } finally {
            if (bucket4Protected) {
                bucket4Protected = false
                cache.unprotect(protectPrefix)
            }
        }
    }

    private suspend fun completeTask(
        key: String,
        task: InFlightTask,
        result: OriginalAcquireResult,
    ) {
        mutex.withLock {
            if (inFlight[key] === task) {
                inFlight.remove(key)
            }
        }
        task.deferred.complete(result)
    }

    private suspend fun removeSubscriberOnly(key: String, subscriber: Subscriber) {
        mutex.withLock {
            val task = inFlight[key] ?: return
            task.subscribers.removeAll { it.id == subscriber.id }
        }
    }

    private suspend fun removeSubscriberAndCancelIfEmpty(key: String, subscriber: Subscriber) {
        var taskToCancel: InFlightTask? = null
        mutex.withLock {
            val task = inFlight[key] ?: return
            task.subscribers.removeAll { it.id == subscriber.id }
            if (task.subscribers.isEmpty()) {
                inFlight.remove(key)
                taskToCancel = task
            }
        }
        taskToCancel?.let { task ->
            task.job?.cancel()
            task.partFilePath?.let { runCatching { File(it).delete() } }
            task.deferred.cancel()
        }
    }

    private suspend fun promoteAndEvictBucket4IfReadable(key: String, uri: String, bytes: Long) {
        val readable = runCatching { verifySavedReadable(key, uri, bytes) }.getOrDefault(false)
        if (!readable) return
        val protectPrefix = originalBucketPrefix(key)
        var evictNow = false
        mutex.withLock {
            if ((leaseCounts[key] ?: 0) > 0) {
                pendingPromoteEvictions.add(key)
            } else {
                pendingPromoteEvictions.remove(key)
                evictNow = true
            }
        }
        if (evictNow) {
            cache.removeByPrefixIfUnprotected(CacheBucket.ORIGINALS, protectPrefix)
        }
    }

    private fun ensureStorageHeadroom(
        requiredFreeBytes: Long,
        allowedBuckets: List<CacheBucket> = CacheBucket.LOW_SPACE_EVICTION_ORDER,
    ): Boolean {
        if (requiredFreeBytes <= 0L) return true
        val initialFree = freeSpaceBytes()
        if (initialFree >= requiredFreeBytes) return true
        val deficit = requiredFreeBytes - initialFree
        cache.reclaimBytes(deficit, allowedBuckets)
        return freeSpaceBytes() >= requiredFreeBytes
    }

    private suspend fun materializeShareTempFile(source: File, asset: AssetMeta): SingleShareResult =
        withContext(ioDispatcher) {
            val writerJob = currentCoroutineContext()[Job]
            val rejected = mutex.withLock {
                if (closed) {
                    true
                } else {
                    if (writerJob != null) {
                        activeWriterJobs.add(writerJob)
                    }
                    false
                }
            }
            if (rejected) {
                return@withContext SingleShareResult.Failed(OriginalFailureReason.FAILED)
            }
            val root = shareRootDir().apply { mkdirs() }
            val sessionDir = File(root, "single-share-${System.nanoTime()}-${UUID.randomUUID().toString().take(8)}")
            sessionDir.mkdirs()
            ActiveBatchShareRegistry.register(sessionDir)
            val isVideo = asset.mediaType.startsWith("video")
            val ext = mimeExtension(sniffMimeFromHeader(source, isVideo))
            val target = File(sessionDir, "share-${asset.hash.take(16)}.$ext")
            try {
                if (closed) {
                    ActiveBatchShareRegistry.unregister(sessionDir)
                    runCatching { sessionDir.deleteRecursively() }
                    return@withContext SingleShareResult.Failed(OriginalFailureReason.FAILED)
                }
                try {
                    Files.createLink(target.toPath(), source.toPath())
                } catch (_: Throwable) {
                    source.copyTo(target, overwrite = true)
                }
                if (closed) {
                    ActiveBatchShareRegistry.unregister(sessionDir)
                    runCatching { sessionDir.deleteRecursively() }
                    return@withContext SingleShareResult.Failed(OriginalFailureReason.FAILED)
                }
                SingleShareResult.TempFile(
                    filePath = target.absolutePath,
                    sessionDirPath = sessionDir.absolutePath,
                )
            } catch (e: CancellationException) {
                ActiveBatchShareRegistry.unregister(sessionDir)
                runCatching { sessionDir.deleteRecursively() }
                throw e
            } catch (_: Throwable) {
                ActiveBatchShareRegistry.unregister(sessionDir)
                runCatching { sessionDir.deleteRecursively() }
                SingleShareResult.Failed(OriginalFailureReason.FAILED)
            } finally {
                if (writerJob != null) {
                    activeWriterJobs.remove(writerJob)
                }
            }
        }

    private fun cleanupSlotDir(dir: File) {
        ActiveBatchShareRegistry.unregister(dir)
        runCatching { dir.deleteRecursively() }
    }

    private fun mapRemoteExceptionToReason(t: Throwable): OriginalFailureReason {
        val mapped = if (t is RemoteBlobException) t else classifyDownloadFailure("", t)
        return when (mapped) {
            is RemoteBlobException.ComputerOffline -> OriginalFailureReason.COMPUTER_OFFLINE
            is RemoteBlobException.NotFound -> OriginalFailureReason.UNAVAILABLE
            is RemoteBlobException.ExceedsDeclaredSize,
            is RemoteBlobException.IntegrityMismatch,
            is RemoteBlobException.TransportFailed,
            -> OriginalFailureReason.FAILED
        }
    }

    private fun normKey(hash: String): String = hash.trim().lowercase()
}

/**
 * 进程级原图服务持有器：共享同一套 [SavedToGalleryStore]、[LocalLibraryPort] 与按连接态复用的 [OriginalAssetCoordinator]，
 * 保证关看图器后保存订阅不中断、网格/相册/查看器实时同步，并在断开配对时一次性撤停清理。
 */
internal object AppOriginalServices {
    private val lock = Any()
    private var savedStore: SavedToGalleryStore? = null
    private var localLibrary: DefaultLocalLibraryPort? = null
    private var localOriginals: LocalFirstOriginals<android.graphics.Bitmap>? = null
    private var coordinator: OriginalAssetCoordinator? = null
    private var coordinatorLoader: TimelineLoader? = null
    @Volatile
    private var onlineFlag: Boolean = false

    fun savedStore(context: Context): SavedToGalleryStore {
        savedStore?.let { return it }
        return synchronized(lock) {
            savedStore?.let { return it }
            val app = context.applicationContext
            SavedToGalleryStore(app.filesDir).also { savedStore = it }
        }
    }

    fun localOriginals(context: Context): LocalFirstOriginals<android.graphics.Bitmap> {
        localOriginals?.let { return it }
        return synchronized(lock) {
            localOriginals?.let { return it }
            val app = context.applicationContext
            LocalFirstOriginals(
                reader = AndroidOriginalReader(app),
                loadIndex = { withContext(Dispatchers.IO) { readLocalSourceIndex() } },
                resolveUri = { mediaType, mediaId -> resolveLocalMediaUri(app, mediaType, mediaId) },
            ).also { localOriginals = it }
        }
    }

    fun localLibrary(context: Context): LocalLibraryPort {
        localLibrary?.let { return it }
        return synchronized(lock) {
            localLibrary?.let { return it }
            val app = context.applicationContext
            createAndroidLocalLibraryPort(
                context = app,
                savedStore = savedStore(app),
                localOriginals = localOriginals(app),
            ).also { localLibrary = it }
        }
    }

    fun coordinator(
        context: Context,
        loader: TimelineLoader,
        isOnline: Boolean,
    ): OriginalAssetCoordinator {
        onlineFlag = isOnline
        synchronized(lock) {
            val existing = coordinator
            if (existing != null && coordinatorLoader === loader) {
                return existing
            }
            val app = context.applicationContext
            val lib = localLibrary(app)
            val cache = AppMediaCache.get(app)
            val created = OriginalAssetCoordinator(
                localLibrary = lib,
                cache = cache,
                remotePort = DaemonRemoteBlobPort(
                    online = { onlineFlag },
                    download = { hash, dest, declaredBytes, onProgress ->
                        loader.download(hash, dest, declaredBytes, onProgress)
                    },
                ),
                saveFileToGallery = { file, asset -> saveToGallery(app, file, asset) },
                saveUriToGallery = { uri, asset -> saveUriToGallery(app, Uri.parse(uri), asset) },
                freeSpaceBytes = { allocatableCacheBytes(app) },
                shareRootDir = { File(app.cacheDir, "share") },
                verifySavedReadable = { hash, uri, bytes ->
                    withContext(Dispatchers.IO) {
                        verifySavedGalleryUri(app, uri, bytes, expectedHash = hash)
                    }
                },
                resolveDeclaredBytes = { target ->
                    withContext(Dispatchers.IO) {
                        resolveConfirmedOrderBytesForHash(target.hash)
                    }
                },
            )
            coordinator = created
            coordinatorLoader = loader
            return created
        }
    }

    private fun resolveConfirmedOrderBytesForHash(hash: String): Long? {
        val target = hash.trim()
        if (target.isEmpty()) return null
        val store = liveFlowRuntime()?.store ?: return null
        return store.readCurrentOrders { orders ->
            orders.firstOrNull { order ->
                order.state == com.hawkeyexb.ppass.backup.order.OrderState.CONFIRMED &&
                    order.contentHash.equals(target, ignoreCase = true)
            }?.sourceVersion?.substringAfterLast(':')?.toLongOrNull()?.takeIf { it > 0L }
        }
    }

    suspend fun onDisconnect() {
        val (coord, lib) = synchronized(lock) {
            val c = coordinator
            val l = localLibrary
            coordinator = null
            coordinatorLoader = null
            onlineFlag = false
            c to l
        }
        runCatching { DefaultVerifiedGalleryHashCache.clear() }
        runCatching { coord?.cancelAll() }
        runCatching { lib?.onDisconnect() }
    }

    internal fun resetForTest() {
        synchronized(lock) {
            savedStore = null
            localLibrary = null
            localOriginals = null
            coordinator = null
            coordinatorLoader = null
            onlineFlag = false
        }
    }
}
