// #1732 / M3 PR-3：释放空间业务编排（能协商 → 候选筛选 → 全量验真 → 系统回收站逐批落账）。
package com.hawkeyexb.ppass.backup.cleanup

import android.annotation.SuppressLint
import android.content.Context
import android.content.IntentSender
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import com.hawkeyexb.ppass.backup.BackupScopeStore
import com.hawkeyexb.ppass.backup.LocalGalleryHit
import com.hawkeyexb.ppass.backup.LocalGallerySource
import com.hawkeyexb.ppass.backup.LocalLibraryPort
import com.hawkeyexb.ppass.backup.ReleasedLocalAsset
import com.hawkeyexb.ppass.backup.SavedGalleryEntry
import com.hawkeyexb.ppass.backup.SavedToGalleryStore
import com.hawkeyexb.ppass.backup.UnbindReleasedResult
import com.hawkeyexb.ppass.backup.flow.liveFlowRuntime
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.backup.order.OrderStore
import com.hawkeyexb.ppass.proto.ASSET_VERIFY_PRESENT_V1
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.Reason
import com.hawkeyexb.ppass.transport.DaemonClient
import com.hawkeyexb.ppass.transport.DaemonUnreachableException
import com.hawkeyexb.ppass.transport.HelloRejectedException
import com.hawkeyexb.ppass.transport.Pairing
import com.hawkeyexb.ppass.transport.PeerAddrParts
import com.hawkeyexb.ppass.transport.VerifyPresentRejectedException
import com.hawkeyexb.ppass.transport.hello
import com.hawkeyexb.ppass.transport.parsePeerAddrToken
import com.hawkeyexb.ppass.transport.verifyPresent
import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerializationException

/**
 * 一次释放会话的 Android 侧编排。所有网络调用都在调用方协程上下文里挂起；
 * 本类不持有 Android View，以便控制器/单测替换媒体源与账本。
 */
internal class CleanupService(
    context: Context,
    private val client: DaemonClient,
    private val pairing: Pairing,
    private val localLibrary: LocalLibraryPort,
    private val savedStore: SavedToGalleryStore,
    private val sdkInt: Int = Build.VERSION.SDK_INT,
    private val orderStoreProvider: () -> OrderStore? = { liveFlowRuntime()?.store },
    private val scopeProvider: () -> Set<Long>? = {
        BackupScopeStore(context).selectedBucketIds()
    },
    private val mediaSource: CleanupMediaSource = AndroidCleanupMediaSource(context, sdkInt),
    private val nowMs: () -> Long = System::currentTimeMillis,
) : CleanupSession {
    private val appContext = context.applicationContext

    @Volatile
    private var capabilityVerified: Boolean = false

    private val peer: PeerAddrParts? by lazy {
        runCatching { parsePeerAddrToken(pairing.daemonAddrToken) }.getOrNull()
    }

    private fun requirePeer(): PeerAddrParts =
        peer ?: throw CleanupAbort(CleanupFailure.DISCONNECTED, "pairing has no readable address")

    /** 能力前置检查：旧版桌面缺 `asset.verify_present.v1` 时禁用提交并提示升级电脑端（方案 §1.3-1）。 */
    override suspend fun checkCapability() {
        requireTrashSupported(sdkInt)
        val hello = try {
            client.hello(requirePeer())
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            throw translate(e, "hello")
        }
        if (ASSET_VERIFY_PRESENT_V1 !in hello.capabilities) {
            throw CleanupAbort(
                CleanupFailure.CAPABILITY_MISSING,
                "desktop does not advertise $ASSET_VERIFY_PRESENT_V1",
            )
        }
        capabilityVerified = true
    }

    private suspend fun ensureCapabilityChecked() {
        if (!capabilityVerified) {
            checkCapability()
        }
    }

    /**
     * L0 + L1 进页单次批读：读取本地账本 + 1 次 MediaStore 批量元属性查询，构建全量候选池。
     * 严禁发网络 `hello`；任何读取失败按「没有候选」处理，绝不放宽来源边界。
     */
    override suspend fun loadPool(): CleanupLocalPool = withContext(Dispatchers.IO) {
        requireTrashSupported(sdkInt)

        val orders = try {
            orderStoreProvider()?.readCurrentOrders { sequence ->
                sequence.filter {
                    it.state == OrderState.CONFIRMED &&
                        !it.sourceMissing &&
                        !it.locationRedacted &&
                        !it.contentHash.isNullOrBlank()
                }.toList()
            }.orEmpty()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            emptyList()
        }

        val savedEntries = runCatching { savedStore.allEntries() }.getOrDefault(emptyMap())
        // 键必须是真实 BLAKE3 hash：存回项单独进入候选时，contentHash 会被原样送进
        // asset.verify_present，写 content:// URI 会被电脑端直接拒绝。
        val validatedSaved = validatedSavedEntries(savedEntries) { hash, entry ->
            val hit = try {
                localLibrary.resolveValidLocalOriginal(AssetMeta(hash = hash, bytes = entry.bytes))
            } catch (e: CancellationException) {
                throw e
            } catch (_: Throwable) {
                null
            }
            isSavedEntryStillValid(entry, hit)
        }

        val ids = ArrayList<Long>(orders.size + validatedSaved.size)
        orders.mapTo(ids) { it.mediaId }
        validatedSaved.values.mapNotNullTo(ids) { mediaIdOfUri(it.mediaStoreUri) }
        val mediaById = runCatching { mediaSource.queryByIds(ids) }.getOrDefault(emptyMap())

        val orderMedia = orders.mapNotNull { mediaById[it.mediaId] }.associateBy { it.mediaId }
        // URI 索引从 entry.mediaStoreUri 构建，绝不从 validatedSaved 的键（hash）取 URI。
        val savedMediaByUri = buildSavedMediaByUri(validatedSaved, mediaById)

        buildCleanupLocalPool(
            nowMs = nowMs(),
            scopeBucketIds = runCatching { scopeProvider() }.getOrNull(),
            orders = orders,
            orderMedia = orderMedia,
            savedEntries = validatedSaved,
            savedMediaByUri = savedMediaByUri,
        )
    }

    /** 构造供 `#2367` 与 `#2370` 共用的 L3 唯一提交执行引擎。 */
    fun createExecutor(
        submit: suspend (List<String>) -> IntentSender = { uris -> createTrashRequest(uris) },
        launch: suspend (IntentSender) -> Boolean,
    ): SafeCleanupExecutor<IntentSender> = SafeCleanupExecutor(
        sdkInt = sdkInt,
        checkCapability = ::ensureCapabilityChecked,
        verifyBatch = { chunk ->
            try {
                client.verifyPresent(requirePeer(), chunk)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                throw translate(e, "asset.verify_present")
            }
        },
        submit = submit,
        launch = launch,
        release = { batch -> releaseWithRetry(batch) },
        revalidate = { batch -> revalidateBeforeSubmit(batch) },
        verifyBatchMax = com.hawkeyexb.ppass.proto.VERIFY_PRESENT_BATCH_MAX,
        trashBatchMax = TRASH_BATCH_MAX,
    )

    /** 全量串行验真（含提交时能力前置校验）；任一批失败抛 [CleanupAbort]，此时回收站调用次数必须为 0（INV-3）。 */
    override suspend fun verify(
        candidates: List<CleanupCandidate>,
        onProgress: (done: Int, total: Int) -> Unit,
    ): VerifyOutcome = createExecutor(launch = { false }).verify(candidates, onProgress)

    /** 逐批系统回收站 + 即时落账。 */
    override suspend fun release(
        candidates: List<CleanupCandidate>,
        submit: suspend (List<String>) -> IntentSender,
        launch: suspend (IntentSender) -> Boolean,
        shouldContinue: () -> Boolean,
        onProgress: (index: Int, batchCount: Int, batchSize: Int, total: Int) -> Unit,
    ): TrashRunResult = createExecutor(submit = submit, launch = launch).executeVerified(
        candidates = candidates,
        shouldContinue = shouldContinue,
        onProgress = onProgress,
    )

    /** 拉起系统 30 天回收站确认框（API 30+）。绝不调用 `contentResolver.delete`。 */
    @SuppressLint("NewApi")
    override fun createTrashRequest(uris: List<String>): IntentSender {
        requireTrashSupported(sdkInt)
        val parsed: List<Uri> = uris.map(Uri::parse)
        return MediaStore.createTrashRequest(appContext.contentResolver, parsed, true).intentSender
    }

    /**
     * 每批提交系统回收站前重新读取本机元数据：版本被原位编辑（sourceVersion 变化）或存回项已失效的
     * 条目必须剔除。电脑对旧哈希的验真不能证明手机侧仍是同一份内容。
     */
    private suspend fun revalidateBeforeSubmit(batch: List<CleanupCandidate>): List<CleanupCandidate> =
        withContext(Dispatchers.IO) {
            if (batch.isEmpty()) return@withContext emptyList()
            val rows = runCatching { mediaSource.queryByIds(batch.map { it.mediaId }) }
                .getOrDefault(emptyMap())
            batch.filter { candidate ->
                val current = rows[candidate.mediaId]
                if (!isSameLocalVersion(candidate, current)) return@filter false
                if (candidate.origin != CleanupOrigin.SAVED_TO_GALLERY) return@filter true
                val hit = try {
                    localLibrary.resolveValidLocalOriginal(
                        AssetMeta(hash = candidate.contentHash, bytes = candidate.bytes),
                    )
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Throwable) {
                    null
                }
                hit?.source == LocalGallerySource.SAVED_GALLERY && hit.uri == candidate.uri
            }
        }

    private suspend fun releaseWithRetry(batch: List<CleanupCandidate>) {
        var last: Throwable? = null
        repeat(RELEASE_ATTEMPTS) { attempt ->
            try {
                // 按实际移入回收站的 mediaId/版本/URI 精确落账：同一 hash 下的其他存活副本不受影响。
                val released = batch.map {
                    ReleasedLocalAsset(
                        mediaId = it.mediaId,
                        sourceVersion = it.sourceVersion,
                        mediaStoreUri = it.uri,
                        contentHash = it.contentHash,
                    )
                }
                when (val result = localLibrary.unbindReleasedAssets(released)) {
                    UnbindReleasedResult.Completed -> return
                    is UnbindReleasedResult.RetryRequired -> {
                        last = result.cause ?: IllegalStateException(result.reason)
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (t: Throwable) {
                last = t
            }
            if (attempt < RELEASE_ATTEMPTS - 1) delay(RELEASE_RETRY_DELAY_MS * (attempt + 1))
        }
        throw CleanupAbort(
            CleanupFailure.LEDGER_FAILED,
            "cleanup ledger update failed: ${last?.message ?: "unknown"}",
            last,
        )
    }

    private fun translate(error: Throwable, what: String): CleanupAbort = when (error) {
        is CleanupAbort -> error
        is HelloRejectedException -> CleanupAbort(
            when (error.reason) {
                Reason.LIBRARY_UNAVAILABLE -> CleanupFailure.LIBRARY_UNAVAILABLE
                Reason.NOT_PAIRED -> CleanupFailure.NOT_PAIRED
                Reason.ROLE_FORBIDDEN -> CleanupFailure.ROLE_FORBIDDEN
                else -> CleanupFailure.PROTOCOL_ERROR
            },
            "$what rejected: ${error.reason.wire}",
            error,
        )
        is VerifyPresentRejectedException -> CleanupAbort(
            when (error.reason) {
                Reason.LIBRARY_UNAVAILABLE -> CleanupFailure.LIBRARY_UNAVAILABLE
                Reason.NOT_PAIRED -> CleanupFailure.NOT_PAIRED
                Reason.ROLE_FORBIDDEN -> CleanupFailure.ROLE_FORBIDDEN
                else -> CleanupFailure.PROTOCOL_ERROR
            },
            "$what rejected: ${error.reason.wire}",
            error,
        )
        is DaemonUnreachableException -> CleanupAbort(CleanupFailure.TIMEOUT, "$what timed out", error)
        is SerializationException -> CleanupAbort(CleanupFailure.PROTOCOL_ERROR, "$what: bad reply", error)
        is IOException -> CleanupAbort(CleanupFailure.DISCONNECTED, "$what: ${error.message}", error)
        else -> CleanupAbort(CleanupFailure.DISCONNECTED, "$what: ${error.message}", error)
    }

    private companion object {
        const val RELEASE_ATTEMPTS = 3
        const val RELEASE_RETRY_DELAY_MS = 200L
    }
}

/**
 * 存回项验活结果 → 以**真实 hash 为键**的合法映射。
 * 调用方后续把键写进候选的 contentHash 并送去 `asset.verify_present`，因此键绝不能是 URI。
 */
internal suspend fun validatedSavedEntries(
    savedEntries: Map<String, SavedGalleryEntry>,
    isValid: suspend (String, SavedGalleryEntry) -> Boolean,
): LinkedHashMap<String, SavedGalleryEntry> {
    val out = LinkedHashMap<String, SavedGalleryEntry>(savedEntries.size)
    for ((hash, entry) in savedEntries) {
        if (!isMediaStoreUri(entry.mediaStoreUri)) continue
        if (isValid(hash, entry)) out[hash] = entry
    }
    return out
}

internal fun isSavedEntryStillValid(entry: SavedGalleryEntry, hit: LocalGalleryHit?): Boolean =
    hit != null && hit.source == LocalGallerySource.SAVED_GALLERY && hit.uri == entry.mediaStoreUri

/** URI → MediaStore 行；键必须来自 `entry.mediaStoreUri`（不是 hash 映射的键）。 */
internal fun buildSavedMediaByUri(
    entries: Map<String, SavedGalleryEntry>,
    mediaById: Map<Long, CleanupMedia>,
): Map<String, CleanupMedia> = entries.values.mapNotNull { entry ->
    val uri = entry.mediaStoreUri
    val id = mediaIdOfUri(uri) ?: return@mapNotNull null
    mediaById[id]?.let { uri to it }
}.toMap()

/** 提交回收站前的最低口径：同一 mediaId、同一 sourceVersion、同一字节数。 */
internal fun isSameLocalVersion(candidate: CleanupCandidate, current: CleanupMedia?): Boolean =
    current != null &&
        current.mediaId == candidate.mediaId &&
        current.sourceVersion == candidate.sourceVersion &&
        current.bytes == candidate.bytes

/**
 * 首页入口的轻量估算：只读账本元数据 + MediaStore，不联网、不重算 BLAKE3。
 * 用于「有候选时展示估算可释放大小」；真正释放前仍会全量实盘验真。
 */
internal suspend fun estimateCleanupBytes(
    context: Context,
    sdkInt: Int = Build.VERSION.SDK_INT,
    nowMs: Long = System.currentTimeMillis(),
    retention: CleanupRetention = CleanupRetention.DEFAULT,
    protectFavorites: Boolean = true,
): Long = withContext(Dispatchers.IO) {
    if (sdkInt < TRASH_MIN_API) return@withContext 0L
    runCatching {
        val orders = liveFlowRuntime()?.store?.readCurrentOrders { sequence ->
            sequence.filter {
                it.state == OrderState.CONFIRMED && !it.sourceMissing && !it.contentHash.isNullOrBlank()
            }.toList()
        }.orEmpty()
        val saved = SavedToGalleryStore(context.filesDir).allEntries()
        val scope = BackupScopeStore(context).selectedBucketIds()
        val mediaSource = AndroidCleanupMediaSource(context, sdkInt)
        val validatedUris = saved.values.mapNotNull { it.mediaStoreUri.takeIf(::isMediaStoreUri) }
        val ids = orders.map { it.mediaId } + validatedUris.mapNotNull(::mediaIdOfUri)
        val mediaById = mediaSource.queryByIds(ids)
        val selection = selectCleanupCandidates(
            nowMs = nowMs,
            retention = retention,
            protectFavorites = protectFavorites,
            scopeBucketIds = scope,
            orders = orders,
            orderMedia = orders.mapNotNull { mediaById[it.mediaId] }.associateBy { it.mediaId },
            savedEntries = saved.filterValues { isMediaStoreUri(it.mediaStoreUri) },
            savedMediaByUri = saved.values.mapNotNull { entry ->
                val row = mediaIdOfUri(entry.mediaStoreUri)?.let { mediaById[it] } ?: return@mapNotNull null
                entry.mediaStoreUri to row
            }.toMap(),
        )
        selection.releasableBytes
    }.getOrDefault(0L)
}
