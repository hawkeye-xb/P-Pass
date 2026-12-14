// #2367：L3 唯一提交执行引擎（100% 可被 #2367 批量释放页与 #2370 图库单张/多选手动移除共同复用）。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.proto.AssetVerifyPresentReply
import com.hawkeyexb.ppass.proto.VERIFY_PRESENT_BATCH_MAX

/** 统一 L3 提交入口的分支结果（供 #2367 与 #2370 共同复用）。 */
internal sealed interface SafeCleanupSubmissionOutcome {
    /** 部分候选未通过电脑实盘核验：0 张进回收站，需二次确认后调用 [SafeCleanupExecutor.executeVerified]。 */
    data class NeedsPartialConfirmation(
        val verified: List<CleanupCandidate>,
        val skipped: Int,
    ) : SafeCleanupSubmissionOutcome

    /** 全部候选核验通过并已完成（或中途取消/部分失败）系统回收站分批提交。 */
    data class Finished(val result: TrashRunResult) : SafeCleanupSubmissionOutcome
}

/**
 * L3 唯一提交执行引擎：
 * 1) 强制校验 Android API >= 30（INV-4）与桌面 `"asset.verify_present.v1"` 能力前置检查；
 * 2) 严格串行 200/批 `asset.verify_present` 实盘核验（Fail-Closed，电脑离线/验真失败 0 张进回收站）；
 * 3) 删前本机版本/存回有效性实时复核；
 * 4) 500 条 URI/批唤起系统 30 天回收站（`MediaStore.createTrashRequest`）；
 * 5) 每批确认成功立即落账（`OrderStore.setSourceMissing(true)` + `SavedToGalleryStore` 移除 + `LocalLibraryPort` 零延迟解绑）。
 *
 * 参数 [T] 为 `IntentSender` 的泛型替身，使 JVM 单测无需依赖 Android 框架类。
 */
internal class SafeCleanupExecutor<T>(
    private val sdkInt: Int,
    private val checkCapability: suspend () -> Unit,
    private val verifyBatch: suspend (List<String>) -> AssetVerifyPresentReply,
    private val submit: suspend (uris: List<String>) -> T,
    private val launch: suspend (sender: T) -> Boolean,
    private val release: suspend (batch: List<CleanupCandidate>) -> Unit,
    private val revalidate: suspend (batch: List<CleanupCandidate>) -> List<CleanupCandidate> = { it },
    private val verifyBatchMax: Int = VERIFY_PRESENT_BATCH_MAX,
    private val trashBatchMax: Int = TRASH_BATCH_MAX,
) {
    /** 第一阶段：能力前置校验 + 200/批实盘核验（Fail-Closed）。 */
    suspend fun verify(
        candidates: List<CleanupCandidate>,
        onProgress: (done: Int, total: Int) -> Unit = { _, _ -> },
    ): VerifyOutcome {
        requireTrashSupported(sdkInt)
        checkCapability()
        return CleanupVerifier(
            verifyBatch = verifyBatch,
            batchMax = verifyBatchMax,
        ).verifyAll(candidates, onProgress)
    }

    /** 第二阶段：仅对已通过实盘核验的候选子集执行本机复核 + 500/批系统回收站 + 逐批即时落账。 */
    suspend fun executeVerified(
        candidates: List<CleanupCandidate>,
        shouldContinue: () -> Boolean = { true },
        onProgress: (index: Int, batchCount: Int, batchSize: Int, total: Int) -> Unit = { _, _, _, _ -> },
    ): TrashRunResult = CleanupTrashExecutor(
        sdkInt = sdkInt,
        submit = submit,
        launch = launch,
        release = release,
        revalidate = revalidate,
        shouldContinue = shouldContinue,
        batchMax = trashBatchMax,
        onProgress = onProgress,
    ).run(candidates)

    /**
     * 统一提交入口（供 `#2367` 批量释放页与 `#2370` 单张/多选手动移除直接调用）：
     * - 全部验真通过 → 直接执行系统回收站分批提交与落账；
     * - 部分缺失 → 严禁静默删，返回 [SafeCleanupSubmissionOutcome.NeedsPartialConfirmation] 等二次确认。
     */
    suspend fun submit(
        candidates: List<CleanupCandidate>,
        shouldContinue: () -> Boolean = { true },
        onVerifyProgress: (done: Int, total: Int) -> Unit = { _, _ -> },
        onTrashProgress: (index: Int, batchCount: Int, batchSize: Int, total: Int) -> Unit = { _, _, _, _ -> },
    ): SafeCleanupSubmissionOutcome = when (val outcome = verify(candidates, onVerifyProgress)) {
        is VerifyOutcome.Partial -> SafeCleanupSubmissionOutcome.NeedsPartialConfirmation(
            verified = outcome.verified,
            skipped = outcome.skipped,
        )
        is VerifyOutcome.Ready -> SafeCleanupSubmissionOutcome.Finished(
            executeVerified(
                candidates = outcome.verified,
                shouldContinue = shouldContinue,
                onProgress = onTrashProgress,
            ),
        )
    }
}
