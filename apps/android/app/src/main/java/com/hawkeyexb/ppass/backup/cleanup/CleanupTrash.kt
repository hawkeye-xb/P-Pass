// #1732 / M3 PR-3：系统回收站分批评处理（纯逻辑，jvm 单测；Android 侧只注入 IntentSender 回调）。
package com.hawkeyexb.ppass.backup.cleanup

/** Android 11（API 30）起才有系统 30 天回收站语义（`MediaStore.createTrashRequest`）。 */
internal const val TRASH_MIN_API = 30

/** 系统回收站单批 URI 上限（方案 §3；避开 Android 11 MediaProvider 999 绑定变量与弹窗缩略图卡顿）。 */
internal const val TRASH_BATCH_MAX = 500

/** Android 8–10 的硬护栏：业务层直接拒绝，永不调用 `contentResolver.delete`（INV-4）。 */
internal class UnsupportedOsVersionException(sdkInt: Int) : CleanupAbort(
    CleanupFailure.UNSUPPORTED_OS,
    "system trash needs API $TRASH_MIN_API+, this device is API $sdkInt",
)

internal fun requireTrashSupported(sdkInt: Int) {
    if (sdkInt < TRASH_MIN_API) throw UnsupportedOsVersionException(sdkInt)
}

internal sealed interface TrashRunResult {
    data class Completed(val released: List<CleanupCandidate>) : TrashRunResult

    /**
     * 用户在第 [cancelledBatch] 批取消：`1..cancelledBatch-1` 批已落账且 [released] 保留，
     * 绝不回滚；后续批次不再发起。
     */
    data class Cancelled(
        val released: List<CleanupCandidate>,
        val remaining: List<CleanupCandidate>,
        val cancelledBatch: Int,
        val batchCount: Int,
    ) : TrashRunResult
}

/**
 * 逐批状态机：每批 `RESULT_OK` 后**立即**调用 [release] 落账（OrderStore.sourceMissing、
 * SavedToGalleryStore 剔除与 LocalLibraryPort 失效刷新），再发下一批。参数 [T] 是 Android
 * `IntentSender` 的泛型替身，使 JVM 单测不触碰平台类。
 */
internal class CleanupTrashExecutor<T>(
    private val sdkInt: Int,
    private val submit: suspend (uris: List<String>) -> T,
    private val launch: suspend (sender: T) -> Boolean,
    private val release: suspend (batch: List<CleanupCandidate>) -> Unit,
    private val batchMax: Int = TRASH_BATCH_MAX,
    private val onProgress: (index: Int, batchCount: Int, batchSize: Int, total: Int) -> Unit =
        { _, _, _, _ -> },
) {
    init {
        require(batchMax > 0) { "batchMax must be positive: $batchMax" }
    }

    suspend fun run(candidates: List<CleanupCandidate>): TrashRunResult {
        requireTrashSupported(sdkInt)
        if (candidates.isEmpty()) return TrashRunResult.Completed(emptyList())
        val batches = candidates.chunked(batchMax)
        val released = ArrayList<CleanupCandidate>(candidates.size)
        for ((index, batch) in batches.withIndex()) {
            onProgress(index + 1, batches.size, batch.size, candidates.size)
            val sender = submit(batch.map { it.uri })
            if (!launch(sender)) {
                return TrashRunResult.Cancelled(
                    released = released.toList(),
                    remaining = candidates.drop(released.size),
                    cancelledBatch = index + 1,
                    batchCount = batches.size,
                )
            }
            // 系统已确认这一批移入回收站；账本必须当场落下，失败不得回滚系统动作。
            release(batch)
            released += batch
        }
        return TrashRunResult.Completed(released.toList())
    }
}
