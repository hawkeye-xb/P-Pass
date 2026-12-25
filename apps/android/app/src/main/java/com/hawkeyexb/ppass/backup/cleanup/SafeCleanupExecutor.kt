// #2367 / #2478：L3 唯一提交执行引擎（100% 被批量释放页与图库单张/多选手动移除共同复用）。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.proto.AssetVerifyPresentReply
import com.hawkeyexb.ppass.proto.VERIFY_PRESENT_BATCH_MAX
import com.hawkeyexb.ppass.proto.VerifyBinding

/** 统一 L3 提交入口的分支结果（供批量释放页与图库手动移除共同复用）。 */
internal sealed interface SafeCleanupSubmissionOutcome {
    /** 部分候选未通过电脑实盘核验：0 张进回收站，需二次确认后调用 [SafeCleanupExecutor.executeVerified]。 */
    data class NeedsPartialConfirmation(
        val verified: List<CleanupCandidate>,
        val skipped: Int,
        val binding: VerifyBinding,
    ) : SafeCleanupSubmissionOutcome

    /** 全部候选核验通过并已完成（或中途取消/部分失败）系统回收站分批提交。 */
    data class Finished(val result: TrashRunResult) : SafeCleanupSubmissionOutcome
}

/**
 * L3 唯一提交执行引擎：
 * 1) 强制校验 Android API >= 30（INV-4）与桌面 `"asset.verify_present.bound.v1"` 能力前置检查；
 * 2) 初验严格串行 200/批 `asset.verify_present` 实盘核验，第 1 块锁住 `planBinding` 并全程携带；
 * 3) 执行阶段不对入口做第 3 轮全量重验，直接按批执行 5 步提交顺序（每批强绑定复核 → 本机初筛与
 *    `createTrashRequest` → 先持久写 `SUBMITTED_UNKNOWN` → 交接点零新增持久 I/O 同步终检并拉起 →
 *    专属 `regKey` + 不过滤 `IS_TRASHED` 探针核实 → `SYSTEM_CONFIRMED` → 幂等落账并清槽）。
 */
internal class SafeCleanupExecutor<T>(
    private val sdkInt: Int,
    private val checkCapability: suspend () -> Unit,
    private val verifyBatch: suspend (List<String>, VerifyBinding?) -> AssetVerifyPresentReply,
    private val submit: suspend (uris: List<String>) -> T,
    private val launch: suspend (TrashBatchLaunch<T>) -> TrashLaunchOutcome,
    private val probeTrashedIds: suspend (mediaIds: List<Long>) -> Set<Long>,
    private val release: suspend (batch: List<CleanupCandidate>) -> Unit,
    private val journal: CleanupTrashJournalStore = InMemoryCleanupTrashJournalStore(),
    private val revalidate: suspend (batch: List<CleanupCandidate>) -> List<CleanupCandidate> = { it },
    private val livePairingId: (() -> String?)? = null,
    private val hasMediaPermission: () -> Boolean = { true },
    private val verifyLocalVersionsSync: (batch: List<CleanupCandidate>) -> Boolean = { true },
    private val isAttemptActiveInProcess: (batchAttemptId: String) -> Boolean = { false },
    private val onAttemptSettled: (batchAttemptId: String) -> Unit = {},
    private val nextAttemptId: (() -> String)? = null,
    private val monotonicNowMs: () -> Long = { System.nanoTime() / 1_000_000L },
    private val wallNowMs: () -> Long = System::currentTimeMillis,
    private val maxEvidenceAgeMs: Long = MAX_EVIDENCE_AGE_MS,
    private val maxReverifyRetriesPerBatch: Int = MAX_REVERIFY_RETRIES_PER_BATCH,
    private val verifyBatchMax: Int = VERIFY_PRESENT_BATCH_MAX,
    private val trashBatchMax: Int = TRASH_BATCH_MAX,
) {
    private val verifier = CleanupVerifier(
        verifyBatch = verifyBatch,
        batchMax = verifyBatchMax,
    )

    /** 第一阶段：能力前置校验 + 200/批强绑定实盘核验（Fail-Closed，锁住 `planBinding`）。 */
    suspend fun verify(
        candidates: List<CleanupCandidate>,
        onProgress: (done: Int, total: Int) -> Unit = { _, _ -> },
    ): VerifyOutcome {
        requireTrashSupported(sdkInt)
        checkCapability()
        return verifier.verifyAll(
            candidates = candidates,
            expectedPairingId = livePairingId?.invoke(),
            onProgress = onProgress,
        )
    }

    /**
     * 第二阶段：对已通过初验的候选子集与锁定的 [planBinding]，按 5 步顺序逐批强绑定复核、
     * 预登记、交接点同步终检、系统回收站拉起与归属落账（不加执行入口第 3 轮全量重验）。
     */
    suspend fun executeVerified(
        candidates: List<CleanupCandidate>,
        planBinding: VerifyBinding,
        shouldContinue: () -> Boolean = { true },
        onProgress: (index: Int, batchCount: Int, batchSize: Int, total: Int) -> Unit = { _, _, _, _ -> },
    ): TrashRunResult {
        val resolvedLivePairingId: () -> String? = livePairingId ?: { planBinding.pairingId }
        val executor = if (nextAttemptId != null) {
            CleanupTrashExecutor(
                sdkInt = sdkInt,
                planBinding = planBinding,
                verifyBoundBatch = { batch, binding -> verifier.verifyBoundBatch(batch, binding) },
                submit = submit,
                launch = launch,
                probeTrashedIds = probeTrashedIds,
                release = release,
                journal = journal,
                revalidate = revalidate,
                livePairingId = resolvedLivePairingId,
                hasMediaPermission = hasMediaPermission,
                verifyLocalVersionsSync = verifyLocalVersionsSync,
                isAttemptActiveInProcess = isAttemptActiveInProcess,
                onAttemptSettled = onAttemptSettled,
                nextAttemptId = nextAttemptId,
                shouldContinue = shouldContinue,
                monotonicNowMs = monotonicNowMs,
                wallNowMs = wallNowMs,
                maxEvidenceAgeMs = maxEvidenceAgeMs,
                maxReverifyRetriesPerBatch = maxReverifyRetriesPerBatch,
                batchMax = trashBatchMax,
                onProgress = onProgress,
            )
        } else {
            CleanupTrashExecutor(
                sdkInt = sdkInt,
                planBinding = planBinding,
                verifyBoundBatch = { batch, binding -> verifier.verifyBoundBatch(batch, binding) },
                submit = submit,
                launch = launch,
                probeTrashedIds = probeTrashedIds,
                release = release,
                journal = journal,
                revalidate = revalidate,
                livePairingId = resolvedLivePairingId,
                hasMediaPermission = hasMediaPermission,
                verifyLocalVersionsSync = verifyLocalVersionsSync,
                isAttemptActiveInProcess = isAttemptActiveInProcess,
                onAttemptSettled = onAttemptSettled,
                shouldContinue = shouldContinue,
                monotonicNowMs = monotonicNowMs,
                wallNowMs = wallNowMs,
                maxEvidenceAgeMs = maxEvidenceAgeMs,
                maxReverifyRetriesPerBatch = maxReverifyRetriesPerBatch,
                batchMax = trashBatchMax,
                onProgress = onProgress,
            )
        }
        return executor.run(candidates)
    }

    /**
     * 统一提交入口（供批量释放页与图库单张/多选手动移除直接调用）：
     * - 全部验真通过 → 直接把 `(verified, binding)` 送入逐批 5 步执行引擎；
     * - 部分缺失 → 严禁静默删，返回 [SafeCleanupSubmissionOutcome.NeedsPartialConfirmation]（携带 `binding`）等二次确认。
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
            binding = outcome.binding,
        )
        is VerifyOutcome.Ready -> SafeCleanupSubmissionOutcome.Finished(
            executeVerified(
                candidates = outcome.verified,
                planBinding = outcome.binding,
                shouldContinue = shouldContinue,
                onProgress = onTrashProgress,
            ),
        )
    }
}
