// #1732 / M3 PR-3：系统回收站分批评处理（纯逻辑，jvm 单测；Android 侧只注入 IntentSender 回调）。
package com.hawkeyexb.ppass.backup.cleanup

import kotlinx.coroutines.CancellationException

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
    /** [skipped] 是因本机版本已变化（或在系统确认前失效）而剔除、未送进回收站的条目。 */
    data class Completed(
        val released: List<CleanupCandidate>,
        val skipped: List<CleanupCandidate> = emptyList(),
    ) : TrashRunResult

    /**
     * 用户在第 [cancelledBatch] 批取消：`1..cancelledBatch-1` 批已落账且 [released] 保留，
     * 绝不回滚；后续批次不再发起。
     */
    data class Cancelled(
        val released: List<CleanupCandidate>,
        val remaining: List<CleanupCandidate>,
        val cancelledBatch: Int,
        val batchCount: Int,
        val skipped: List<CleanupCandidate> = emptyList(),
    ) : TrashRunResult

    /**
     * 中途失败：已经 `RESULT_OK` 的 [released] 批次（含当前批次，即使落账还在重试）绝不丢失，
     * 后续批次不再发起。界面必须显示已完成数量，禁止误报「什么都没删」。
     */
    data class Failed(
        val released: List<CleanupCandidate>,
        val remaining: List<CleanupCandidate>,
        val failedBatch: Int,
        val batchCount: Int,
        val cause: Throwable,
        val skipped: List<CleanupCandidate> = emptyList(),
    ) : TrashRunResult
}

/**
 * 逐批状态机：每批 `RESULT_OK` 后**立即**调用 [release] 落账（OrderStore.sourceMissing、
 * SavedToGalleryStore 剔除与 LocalLibraryPort 失效刷新），再发下一批。参数 [T] 是 Android
 * `IntentSender` 的泛型替身，使 JVM 单测不触碰平台类。
 *
 * [revalidate] 在**每次 submit 之前**重新读取本机元数据：版本已被相册原位编辑的条目必须剔除，
 * 绝不能拿电脑对旧哈希的验真结果当成手机版本未变的证明。[shouldContinue] 让页面退出时停止
 * 后续未确认批次，但不会打断当前已确认批次的落账与重试。
 */
internal class CleanupTrashExecutor<T>(
    private val sdkInt: Int,
    private val submit: suspend (uris: List<String>) -> T,
    private val launch: suspend (sender: T) -> Boolean,
    private val release: suspend (batch: List<CleanupCandidate>) -> Unit,
    private val revalidate: suspend (batch: List<CleanupCandidate>) -> List<CleanupCandidate> = { it },
    private val shouldContinue: () -> Boolean = { true },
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
        val skipped = ArrayList<CleanupCandidate>()
        for ((index, batch) in batches.withIndex()) {
            if (!shouldContinue()) {
                return TrashRunResult.Cancelled(
                    released = released.toList(),
                    remaining = candidates.drop(index * batchMax),
                    cancelledBatch = index + 1,
                    batchCount = batches.size,
                    skipped = skipped.toList(),
                )
            }
            onProgress(index + 1, batches.size, batch.size, candidates.size)
            val current = try {
                revalidate(batch)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Throwable) {
                return TrashRunResult.Failed(
                    released = released.toList(),
                    remaining = candidates.drop(index * batchMax),
                    failedBatch = index + 1,
                    batchCount = batches.size,
                    cause = failure,
                    skipped = skipped.toList(),
                )
            }
            val currentIds = current.mapTo(HashSet(current.size)) { it.mediaId }
            skipped += batch.filter { it.mediaId !in currentIds }
            if (current.isEmpty()) continue
            // 页面退出可能发生在验真/读取元数据期间：未确认批次绝不继续拉起系统确认框。
            if (!shouldContinue()) {
                return TrashRunResult.Cancelled(
                    released = released.toList(),
                    remaining = candidates.drop(index * batchMax),
                    cancelledBatch = index + 1,
                    batchCount = batches.size,
                    skipped = skipped.toList(),
                )
            }
            val sender = try {
                submit(current.map { it.uri })
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Throwable) {
                return TrashRunResult.Failed(
                    released = released.toList(),
                    remaining = candidates.drop(index * batchMax),
                    failedBatch = index + 1,
                    batchCount = batches.size,
                    cause = failure,
                    skipped = skipped.toList(),
                )
            }
            if (!shouldContinue()) {
                return TrashRunResult.Cancelled(
                    released = released.toList(),
                    remaining = candidates.drop(index * batchMax),
                    cancelledBatch = index + 1,
                    batchCount = batches.size,
                    skipped = skipped.toList(),
                )
            }
            val approved = try {
                launch(sender)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Throwable) {
                return TrashRunResult.Failed(
                    released = released.toList(),
                    remaining = candidates.drop(index * batchMax),
                    failedBatch = index + 1,
                    batchCount = batches.size,
                    cause = failure,
                    skipped = skipped.toList(),
                )
            }
            if (!approved) {
                return TrashRunResult.Cancelled(
                    released = released.toList(),
                    remaining = candidates.drop(index * batchMax),
                    cancelledBatch = index + 1,
                    batchCount = batches.size,
                    skipped = skipped.toList(),
                )
            }
            // 系统已确认这一批移入回收站：先计入已释放（账本失败也不得回滚系统动作）。
            released += current
            try {
                release(current)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Throwable) {
                return TrashRunResult.Failed(
                    released = released.toList(),
                    remaining = candidates.drop((index + 1) * batchMax),
                    failedBatch = index + 1,
                    batchCount = batches.size,
                    cause = failure,
                    skipped = skipped.toList(),
                )
            }
        }
        return TrashRunResult.Completed(released.toList(), skipped.toList())
    }
}
