// #1732 / M3 PR-3：释放空间业务编排（能协商 → 候选筛选 → 全量验真 → 系统回收站逐批落账）。
package com.hawkeyexb.ppass.backup.cleanup

import android.annotation.SuppressLint
import android.content.Context
import android.content.IntentSender
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import com.hawkeyexb.ppass.backup.BackupScopeStore
import com.hawkeyexb.ppass.backup.LocalGallerySource
import com.hawkeyexb.ppass.backup.LocalLibraryPort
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
) {
    private val appContext = context.applicationContext

    private val peer: PeerAddrParts? by lazy {
        runCatching { parsePeerAddrToken(pairing.daemonAddrToken) }.getOrNull()
    }

    private fun requirePeer(): PeerAddrParts =
        peer ?: throw CleanupAbort(CleanupFailure.DISCONNECTED, "pairing has no readable address")

    /** 能力前置检查：旧版桌面缺 `asset.verify_present.v1` 时禁用提交并提示升级电脑端（方案 §1.3-1）。 */
    suspend fun checkCapability() {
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
    }

    /**
     * 读取并筛选当前候选：范围相册内已确认且本机未变更的备份项 ∪ 经 LocalLibraryPort 验活仍存活的存回项。
     * 任何读取失败按「没有候选」处理，绝不因为读不到而放宽来源边界。
     */
    suspend fun loadSelection(
        retention: CleanupRetention,
        protectFavorites: Boolean,
    ): CleanupSelection = withContext(Dispatchers.IO) {
        requireTrashSupported(sdkInt)

        val orders = runCatching {
            orderStoreProvider()?.readCurrentOrders { sequence ->
                sequence.filter {
                    it.state == OrderState.CONFIRMED &&
                        !it.sourceMissing &&
                        !it.contentHash.isNullOrBlank()
                }.toList()
            }.orEmpty()
        }.getOrDefault(emptyList())

        val savedEntries = runCatching { savedStore.allEntries() }.getOrDefault(emptyMap())
        val validatedSaved = LinkedHashMap<String, com.hawkeyexb.ppass.backup.SavedGalleryEntry>()
        for ((hash, entry) in savedEntries) {
            if (!isMediaStoreUri(entry.mediaStoreUri)) continue
            val hit = runCatching {
                localLibrary.resolveValidLocalOriginal(AssetMeta(hash = hash, bytes = entry.bytes))
            }.getOrNull() ?: continue
            if (hit.source == LocalGallerySource.SAVED_GALLERY && hit.uri == entry.mediaStoreUri) {
                validatedSaved[entry.mediaStoreUri] = entry
            }
        }

        val ids = ArrayList<Long>(orders.size + validatedSaved.size)
        orders.mapTo(ids) { it.mediaId }
        validatedSaved.values.mapNotNullTo(ids) { mediaIdOfUri(it.mediaStoreUri) }
        val mediaById = runCatching { mediaSource.queryByIds(ids) }.getOrDefault(emptyMap())

        val orderMedia = orders.mapNotNull { mediaById[it.mediaId] }.associateBy { it.mediaId }
        val savedMediaByUri = validatedSaved.entries.mapNotNull { (uri, _) ->
            val id = mediaIdOfUri(uri) ?: return@mapNotNull null
            mediaById[id]?.let { uri to it }
        }.toMap()

        selectCleanupCandidates(
            nowMs = nowMs(),
            retention = retention,
            protectFavorites = protectFavorites,
            scopeBucketIds = runCatching { scopeProvider() }.getOrNull(),
            orders = orders,
            orderMedia = orderMedia,
            savedEntries = validatedSaved,
            savedMediaByUri = savedMediaByUri,
        )
    }

    /** 全量串行验真；任一批失败抛 [CleanupAbort]，此时回收站调用次数必须为 0（INV-3）。 */
    suspend fun verify(
        candidates: List<CleanupCandidate>,
        onProgress: (done: Int, total: Int) -> Unit = { _, _ -> },
    ): VerifyOutcome {
        val verifier = CleanupVerifier(
            verifyBatch = { chunk ->
                try {
                    client.verifyPresent(requirePeer(), chunk)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Throwable) {
                    throw translate(e, "asset.verify_present")
                }
            },
            batchMax = com.hawkeyexb.ppass.proto.VERIFY_PRESENT_BATCH_MAX,
        )
        return verifier.verifyAll(candidates, onProgress)
    }

    /** 逐批系统回收站 + 即时落账。 */
    suspend fun release(
        candidates: List<CleanupCandidate>,
        submit: suspend (List<String>) -> IntentSender,
        launch: suspend (IntentSender) -> Boolean,
        onProgress: (index: Int, batchCount: Int, batchSize: Int, total: Int) -> Unit =
            { _, _, _, _ -> },
    ): TrashRunResult = CleanupTrashExecutor(
        sdkInt = sdkInt,
        submit = submit,
        launch = launch,
        release = { batch -> releaseWithRetry(batch) },
        onProgress = onProgress,
    ).run(candidates)

    /** 拉起系统 30 天回收站确认框（API 30+）。绝不调用 `contentResolver.delete`。 */
    @SuppressLint("NewApi")
    fun createTrashRequest(uris: List<String>): IntentSender {
        requireTrashSupported(sdkInt)
        val parsed: List<Uri> = uris.map(Uri::parse)
        return MediaStore.createTrashRequest(appContext.contentResolver, parsed, true).intentSender
    }

    private suspend fun releaseWithRetry(batch: List<CleanupCandidate>) {
        var last: Throwable? = null
        repeat(RELEASE_ATTEMPTS) { attempt ->
            try {
                when (val result = localLibrary.unbindReleasedAssets(batch.map { it.contentHash })) {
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
