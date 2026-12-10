package com.hawkeyexb.ppass.backup

import android.content.Context
import android.net.Uri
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
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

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
    private val verifySavedReadable: suspend (uri: String, bytes: Long) -> Boolean = { _, _ -> true },
    private val verifyBlake3: (File) -> String = { file -> file.inputStream().buffered().use(::blake3Hex) },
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
    )

    private data class OversizedSlot(
        val filePath: String,
        val dirPath: String,
        val declaredBytes: Long,
    )

    private val mutex = Mutex()
    private val inFlight = HashMap<String, InFlightTask>()
    private val oversizedSlots = ConcurrentHashMap<String, OversizedSlot>()
    private val leaseCounts = HashMap<String, Int>()
    private val pendingPromoteEvictions = HashSet<String>()
    private val activeSaveJobs = ConcurrentHashMap<String, Job>()
    private val subscriberSeq = AtomicLong(0L)

    fun isOversizedForBucket4(bytes: Long): Boolean {
        val bucket4Limit = cache.quota.limitFor(CacheBucket.ORIGINALS)
        return bucket4Limit <= 0L || bytes > bucket4Limit
    }

    /**
     * 探测单张照片当前物理真态并投射 [PageAssetState]。
     * 严格只返回本地文件路径/URI 句柄与状态，不解码位图。
     */
    suspend fun probeAsset(asset: AssetMeta): PageAssetState {
        val hash = asset.hash.trim()
        if (hash.isEmpty()) {
            return PageAssetState(
                assetHash = asset.hash,
                inSystemGallery = false,
                displaySource = ViewerDisplaySource.PREVIEW_1440,
            )
        }
        val localHit = runCatching { localLibrary.resolveValidLocalOriginal(asset) }.getOrNull()
        if (localHit != null) {
            return PageAssetState(
                assetHash = asset.hash,
                inSystemGallery = true,
                displaySource = ViewerDisplaySource.LOCAL_ORIGINAL,
                originalHandle = OriginalHandle.LocalUri(localHit.uri),
                loadPhase = OriginalLoadPhase.READY,
            )
        }
        val cached = findAvailableLocalFile(asset)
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
        if (asset.bytes <= 0L || asset.hash.isBlank()) return null
        val bucketFile = findCompleteOriginalInBucket(cache, asset.hash, asset.bytes)
        if (bucketFile != null) return bucketFile to false
        val slot = oversizedSlots[normKey(asset.hash)] ?: return null
        val slotFile = File(slot.filePath)
        return if (slotFile.isFile && slotFile.length() == asset.bytes) {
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
                val stillInFlight = inFlight.containsKey(key) || activeSaveJobs.containsKey(key)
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
        val probed = probeAsset(asset)
        when (val handle = probed.originalHandle) {
            is OriginalHandle.CachedFile -> {
                return OriginalAcquireResult.Ready(handle.filePath, handle.isOversizedSlot)
            }
            is OriginalHandle.LocalUri -> {
                return OriginalAcquireResult.LocalUriReady(handle.uri)
            }
            null -> Unit
        }
        return fetchSingleFlight(asset, SubscriberPurpose.VIEW)
    }

    /**
     * 保存回系统相册（`L1 -> L2 -> L3` 单行道 + 后台不中断 + 晋升即清桶）：
     * 在 `coordinatorScope` 中独立运行，即使用户关闭看图器仍可完成保存并写入相册与 `SavedToGalleryStore`。
     */
    suspend fun saveOriginalToGallery(asset: AssetMeta): SaveOriginalResult {
        val key = normKey(asset.hash)
        if (key.isEmpty()) return SaveOriginalResult.Failed(OriginalFailureReason.UNAVAILABLE)

        val saveDeferred = coordinatorScope.async {
            executeSaveOriginal(asset, key)
        }
        val job = saveDeferred
        activeSaveJobs[key] = job
        saveDeferred.invokeOnCompletion {
            activeSaveJobs.remove(key, job)
        }
        return saveDeferred.await()
    }

    @Suppress("UNUSED_VARIABLE")
    private suspend fun executeSaveOriginal(asset: AssetMeta, key: String): SaveOriginalResult {
        // 1. L1 本机图库命中（原拍未删或已存回且未删改）：幂等轻提示「已在相册」，不重写；并清理残留桶 4 副本。
        val localHit = runCatching { localLibrary.resolveValidLocalOriginal(asset) }.getOrNull()
        if (localHit != null) {
            val bytes = asset.bytes.coerceAtLeast(localHit.bytes)
            promoteAndEvictBucket4IfReadable(key, localHit.uri, bytes)
            return SaveOriginalResult.Saved(localHit.uri, alreadyExisted = true)
        }

        // 2. L2 桶 4 或巨图槽命中：0 网络写入相册并触发「晋升即清桶」。
        val cached = findAvailableLocalFile(asset)
        if (cached != null) {
            acquireLease(asset.hash)
            try {
                if (!ensureStorageHeadroom(requiredFreeBytesForViewOrShare(asset.bytes))) {
                    return SaveOriginalResult.Failed(OriginalFailureReason.STORAGE_LOW_FOR_SAVE)
                }
                val saved = runCatching { saveFileToGallery(cached.first, asset) }
                    .getOrElse {
                        return SaveOriginalResult.Failed(OriginalFailureReason.FAILED)
                    }
                val uriStr = saved.uri.toString()
                val savedBytes = asset.bytes.coerceAtLeast(cached.first.length())
                localLibrary.recordSavedToGallery(asset.hash, uriStr, savedBytes)
                promoteAndEvictBucket4IfReadable(key, uriStr, savedBytes)
                return SaveOriginalResult.Saved(uriStr, alreadyExisted = saved.alreadyExisted)
            } finally {
                releaseLease(asset.hash)
            }
        }

        // 3. L3 单行道拉入桶 4（或巨图槽），再写入系统相册与「晋升即清桶」。
        return when (val fetched = fetchSingleFlight(asset, SubscriberPurpose.SAVE)) {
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
                acquireLease(asset.hash)
                try {
                    val file = File(fetched.filePath)
                    val saved = runCatching { saveFileToGallery(file, asset) }
                        .getOrElse {
                            return SaveOriginalResult.Failed(OriginalFailureReason.FAILED)
                        }
                    val uriStr = saved.uri.toString()
                    val savedBytes = asset.bytes.coerceAtLeast(file.length())
                    localLibrary.recordSavedToGallery(asset.hash, uriStr, savedBytes)
                    promoteAndEvictBucket4IfReadable(key, uriStr, savedBytes)
                    SaveOriginalResult.Saved(uriStr, alreadyExisted = saved.alreadyExisted)
                } finally {
                    releaseLease(asset.hash)
                }
            }
        }
    }

    /** 单张分享准备（`L1 -> L2 -> L3` 单行道；桶 4 文件经 `cacheDir/share/single-share-*` 硬链/拷贝满足 FileProvider）。 */
    suspend fun prepareSingleShare(asset: AssetMeta): SingleShareResult {
        val localHit = runCatching { localLibrary.resolveValidLocalOriginal(asset) }.getOrNull()
        if (localHit != null) {
            if (localHit.uri.startsWith("content://")) {
                return SingleShareResult.DirectUri(localHit.uri)
            }
            if (localHit.uri.startsWith("file://")) {
                val path = runCatching { Uri.parse(localHit.uri).path }.getOrNull()
                    ?: localHit.uri.removePrefix("file://")
                val file = File(path)
                if (file.isFile) {
                    return materializeShareTempFile(file, asset)
                }
            }
        }

        val cached = findAvailableLocalFile(asset)
        if (cached != null) {
            acquireLease(asset.hash)
            return try {
                materializeShareTempFile(cached.first, asset)
            } finally {
                releaseLease(asset.hash)
            }
        }

        return when (val fetched = fetchSingleFlight(asset, SubscriberPurpose.SHARE)) {
            is OriginalAcquireResult.LocalUriReady -> {
                val uri = fetched.uri
                if (uri.startsWith("file://")) {
                    materializeShareTempFile(File(java.net.URI(uri)), asset)
                } else {
                    SingleShareResult.DirectUri(uri)
                }
            }
            is OriginalAcquireResult.Failed -> SingleShareResult.Failed(fetched.reason)
            is OriginalAcquireResult.Ready -> {
                acquireLease(asset.hash)
                try {
                    materializeShareTempFile(File(fetched.filePath), asset)
                } finally {
                    releaseLease(asset.hash)
                }
            }
        }
    }

    /**
     * 批量保存/批量分享未命中时使用的隔离下载入口：
     * - 校验离线与空间余量；
     * - 经同目录 `.inflight-<UUID>.part` + `OriginalSizeGuard` + `BLAKE3` 双校验落盘至指定 `dest`；
     * - **绝不写入桶 4**，严防批量/巨图冲刷日常缓存。
     */
    suspend fun downloadToIsolatedStaging(
        asset: AssetMeta,
        dest: File,
        requiredFreeBytes: Long = requiredFreeBytesForViewOrShare(asset.bytes),
    ): File {
        val hash = asset.hash.trim()
        if (hash.isEmpty() || asset.bytes <= 0L) {
            throw OriginalFetchFailureException(OriginalFailureReason.UNAVAILABLE, "invalid asset metadata")
        }
        if (!remotePort.isComputerOnline()) {
            throw OriginalFetchFailureException(OriginalFailureReason.COMPUTER_OFFLINE, "computer offline")
        }
        if (!ensureStorageHeadroom(requiredFreeBytes)) {
            throw OriginalFetchFailureException(OriginalFailureReason.STORAGE_LOW_FOR_VIEW, "insufficient phone storage")
        }
        val parent = dest.absoluteFile.parentFile ?: shareRootDir()
        val partFile = createInflightPartFile(parent)
        val dlJob = java.util.concurrent.atomic.AtomicReference<Job?>(null)
        val guard = OriginalSizeGuard(asset.bytes) {
            dlJob.get()?.cancel()
            runCatching { partFile.delete() }
        }
        try {
            kotlinx.coroutines.coroutineScope {
                val job = launch {
                    remotePort.downloadOriginal(hash, partFile, asset.bytes) { received, _ ->
                        guard.onBytes(received)
                    }
                }
                dlJob.set(job)
                job.join()
            }
            if (guard.exceededAt >= 0L) {
                throw RemoteBlobException.ExceedsDeclaredSize(asset.bytes, guard.exceededAt)
            }
            val committed = atomicCommitOriginalToDirectory(
                targetDir = parent,
                partFile = partFile,
                hash = hash,
                declaredBytes = asset.bytes,
                isVideo = asset.mediaType.startsWith("video"),
                verifyBlake3 = verifyBlake3,
            )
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

    /** 断开配对或清理时取消所有在途任务与后台保存，清扫全部巨图会话槽。 */
    suspend fun cancelAll() {
        val tasks = mutex.withLock {
            val copy = inFlight.values.toList()
            inFlight.clear()
            pendingPromoteEvictions.clear()
            leaseCounts.clear()
            copy
        }
        for (task in tasks) {
            task.job?.cancel()
            task.partFilePath?.let { runCatching { File(it).delete() } }
            task.deferred.cancel()
        }
        for (job in activeSaveJobs.values.toList()) {
            job.cancel()
        }
        activeSaveJobs.clear()
        for ((_, slot) in oversizedSlots.entries.toList()) {
            cleanupSlotDir(File(slot.dirPath))
        }
        oversizedSlots.clear()
    }

    private suspend fun fetchSingleFlight(
        asset: AssetMeta,
        purpose: SubscriberPurpose,
    ): OriginalAcquireResult {
        val key = normKey(asset.hash)
        if (key.isEmpty() || asset.bytes <= 0L) {
            return OriginalAcquireResult.Failed(OriginalFailureReason.UNAVAILABLE)
        }
        val subscriber = Subscriber(subscriberSeq.incrementAndGet(), purpose)

        var createdNewTask = false
        lateinit var task: InFlightTask
        mutex.withLock {
            val existing = inFlight[key]
            if (existing != null && !existing.deferred.isCompleted) {
                task = existing
                existing.subscribers.add(subscriber)
            } else {
                // 启动新任务前先复查本地缓存与前置条件。
                val localReady = findAvailableLocalFile(asset)
                if (localReady != null) {
                    return OriginalAcquireResult.Ready(localReady.first.absolutePath, localReady.second)
                }
                if (!remotePort.isComputerOnline()) {
                    return OriginalAcquireResult.Failed(OriginalFailureReason.COMPUTER_OFFLINE)
                }
                val required = if (purpose == SubscriberPurpose.SAVE) {
                    requiredFreeBytesForSave(asset.bytes)
                } else {
                    requiredFreeBytesForViewOrShare(asset.bytes)
                }
                if (!ensureStorageHeadroom(required)) {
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
                inFlight[key] = task
                createdNewTask = true
            }
        }

        if (!createdNewTask && purpose == SubscriberPurpose.SAVE) {
            // 已有查看任务在飞时追加保存订阅：预先核对保存空间余量。
            if (!ensureStorageHeadroom(requiredFreeBytesForViewOrShare(asset.bytes))) {
                withContext(NonCancellable) {
                    removeSubscriberAndCancelIfEmpty(key, subscriber)
                }
                return OriginalAcquireResult.Failed(OriginalFailureReason.STORAGE_LOW_FOR_SAVE)
            }
        }

        if (createdNewTask) {
            task.job = coordinatorScope.launch {
                runSingleFlightDownload(asset, key, task)
            }
        }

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
    ) {
        val oversized = isOversizedForBucket4(asset.bytes)
        val targetDir = if (oversized) {
            val dir = File(shareRootDir(), "session-oversized-${key.take(16)}-${UUID.randomUUID().toString().take(8)}")
            ActiveBatchShareRegistry.register(dir)
            dir
        } else {
            cache.bucketDir(CacheBucket.ORIGINALS)
        }
        val partFile = try {
            createInflightPartFile(targetDir)
        } catch (t: Throwable) {
            if (oversized) cleanupSlotDir(targetDir)
            completeTask(key, task, OriginalAcquireResult.Failed(OriginalFailureReason.FAILED))
            return
        }
        task.partFilePath = partFile.absolutePath
        val protectPrefix = originalBucketPrefix(key)
        if (!oversized) {
            cache.protect(protectPrefix)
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
            val committed = if (oversized) {
                val file = atomicCommitOriginalToDirectory(
                    targetDir = targetDir,
                    partFile = partFile,
                    hash = asset.hash,
                    declaredBytes = asset.bytes,
                    isVideo = asset.mediaType.startsWith("video"),
                    verifyBlake3 = verifyBlake3,
                )
                oversizedSlots[key] = OversizedSlot(
                    filePath = file.absolutePath,
                    dirPath = targetDir.absolutePath,
                    declaredBytes = asset.bytes,
                )
                file
            } else {
                atomicCommitOriginalToBucket(
                    cache = cache,
                    partFile = partFile,
                    hash = asset.hash,
                    declaredBytes = asset.bytes,
                    isVideo = asset.mediaType.startsWith("video"),
                    verifyBlake3 = verifyBlake3,
                )
            }
            completeTask(key, task, OriginalAcquireResult.Ready(committed.absolutePath, oversized))
        } catch (e: CancellationException) {
            runCatching { partFile.delete() }
            if (oversized) cleanupSlotDir(targetDir)
            completeTask(key, task, OriginalAcquireResult.Failed(OriginalFailureReason.FAILED))
        } catch (t: Throwable) {
            runCatching { partFile.delete() }
            if (oversized) cleanupSlotDir(targetDir)
            val reason = mapRemoteExceptionToReason(t)
            runCatching { log("original fetch failed hash=${key.take(12)} reason=$reason msg=${t.message}") }
            // Reason::NotFound 等远端失败绝不删桶 1 / 桶 2 已缓存的 256 / 1440 底图。
            completeTask(key, task, OriginalAcquireResult.Failed(reason))
        } finally {
            if (!oversized) {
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
        val readable = runCatching { verifySavedReadable(uri, bytes) }.getOrDefault(false)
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

    private fun ensureStorageHeadroom(requiredFreeBytes: Long): Boolean {
        if (requiredFreeBytes <= 0L) return true
        val initialFree = freeSpaceBytes()
        if (initialFree >= requiredFreeBytes) return true
        val deficit = requiredFreeBytes - initialFree
        cache.reclaimBytes(deficit)
        return freeSpaceBytes() >= requiredFreeBytes
    }

    private fun materializeShareTempFile(source: File, asset: AssetMeta): SingleShareResult {
        val root = shareRootDir().apply { mkdirs() }
        val sessionDir = File(root, "single-share-${System.nanoTime()}-${UUID.randomUUID().toString().take(8)}")
        sessionDir.mkdirs()
        ActiveBatchShareRegistry.register(sessionDir)
        val isVideo = asset.mediaType.startsWith("video")
        val ext = mimeExtension(sniffMimeFromHeader(source, isVideo))
        val target = File(sessionDir, "share-${asset.hash.take(16)}.$ext")
        return try {
            try {
                Files.createLink(target.toPath(), source.toPath())
            } catch (_: Throwable) {
                source.copyTo(target, overwrite = true)
            }
            SingleShareResult.TempFile(
                filePath = target.absolutePath,
                sessionDirPath = sessionDir.absolutePath,
            )
        } catch (t: Throwable) {
            ActiveBatchShareRegistry.unregister(sessionDir)
            runCatching { sessionDir.deleteRecursively() }
            SingleShareResult.Failed(OriginalFailureReason.FAILED)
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
                verifySavedReadable = { uri, bytes ->
                    withContext(Dispatchers.IO) { verifySavedGalleryUri(app, uri, bytes) }
                },
            )
            coordinator = created
            coordinatorLoader = loader
            return created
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
        runCatching { coord?.cancelAll() }
        runCatching { lib?.onDisconnect() }
    }
}
