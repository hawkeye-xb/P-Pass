// #1732 / #2478：系统回收站 5 步强绑定批处理状态机（纯逻辑，JVM 可直接确定性单测）。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.proto.VerifyBinding
import java.util.UUID
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException

/** Android 11（API 30）起才有系统 30 天回收站语义（`MediaStore.createTrashRequest`）。 */
internal const val TRASH_MIN_API = 30

/** 系统回收站单批 URI 上限（避开 Android 11 MediaProvider 999 绑定变量与弹窗缩略图卡顿）。 */
internal const val TRASH_BATCH_MAX = 500

/** 每批远端强绑定复核证据的最长有效期（单调时钟）；超过即中止或限额折半重验。 */
internal const val MAX_EVIDENCE_AGE_MS = 30_000L

/** 单批证据超龄时最多允许折半重验的次数（与方案 §3(4) 一致）。 */
internal const val MAX_REVERIFY_RETRIES_PER_BATCH = 2

/** Android 8–10 的硬护栏：业务层直接拒绝，永不调用 `contentResolver.delete`（INV-4）。 */
internal class UnsupportedOsVersionException(sdkInt: Int) : CleanupAbort(
    CleanupFailure.UNSUPPORTED_OS,
    "system trash needs API $TRASH_MIN_API+, this device is API $sdkInt",
)

internal fun requireTrashSupported(sdkInt: Int) {
    if (sdkInt < TRASH_MIN_API) throw UnsupportedOsVersionException(sdkInt)
}

/** 交给宿主协调器的单批拉起请求（含步骤 4 零新增持久 I/O 同步终检）。 */
internal data class TrashBatchLaunch<T>(
    val batchAttemptId: String,
    val regKey: String,
    val request: T,
    val finalHandoffCheck: () -> FinalHandoffFailure?,
    val onBeforeLaunchAborted: suspend () -> Unit,
)

internal sealed interface TrashRunResult {
    val released: List<CleanupCandidate>
    val skipped: List<CleanupCandidate>

    /** 确经系统回调 + 不过滤 `IS_TRASHED` 探针核实移入回收站的张数。 */
    val systemDeletedCount: Int get() = released.size

    /** 系统已删除但本地账本提交/翻态失败（需保留 `SYSTEM_CONFIRMED` 供下次幂等补账）。 */
    val ledgerCommitFailed: Boolean

    /** [skipped] 是因本机版本已变化（或在系统确认前失效）而剔除、未送进回收站的条目。 */
    data class Completed(
        override val released: List<CleanupCandidate>,
        override val skipped: List<CleanupCandidate> = emptyList(),
        override val ledgerCommitFailed: Boolean = false,
    ) : TrashRunResult

    /**
     * 用户在第 [cancelledBatch] 批取消：`1..cancelledBatch-1` 批已落账且 [released] 保留，
     * 绝不回滚；后续批次不再发起。
     */
    data class Cancelled(
        override val released: List<CleanupCandidate>,
        val remaining: List<CleanupCandidate>,
        val cancelledBatch: Int,
        val batchCount: Int,
        override val skipped: List<CleanupCandidate> = emptyList(),
        override val ledgerCommitFailed: Boolean = false,
    ) : TrashRunResult

    /**
     * 中途失败：已经专属 `regKey` + 探针确认的 [released] 批次（含当前批次，即使落账还在重试）绝不丢失，
     * 后续批次不再发起；显式分离 [systemDeletedCount] 与 [ledgerCommitFailed]。
     */
    data class Failed(
        override val released: List<CleanupCandidate>,
        val remaining: List<CleanupCandidate>,
        val failedBatch: Int,
        val batchCount: Int,
        val cause: Throwable,
        override val skipped: List<CleanupCandidate> = emptyList(),
        override val ledgerCommitFailed: Boolean = false,
    ) : TrashRunResult
}

/**
 * 统一 5 步强绑定系统回收站批处理状态机（INV-2478-1..4）：
 * 0. 开启新批前对账持久单槽：若有 `SYSTEM_CONFIRMED` 先幂等补完账本并清槽，若有非活跃 `SUBMITTED_UNKNOWN`
 *    按未知归属清槽计 0（不重发删除、不误记成功）；
 * 1. 首块发出前记单调时钟 `oldestEvidenceAtMs`，按 200/批串行强绑定复核 `planBinding`；
 * 2. 本机异步筛选（强制候选缩减单调性 INV-2478-1）并构造 `createTrashRequest`；
 * 3. **先持久写入 `SUBMITTED_UNKNOWN` 预登记**（含 `batchAttemptId`、`regKey`、`pairingId`、精确版本列表）；
 * 4. 同一交接点做**零新增持久 I/O 的最终同步终检**（未取消、实时 `pairingId == planBinding.pairingId`、
 *    `now - oldestEvidenceAtMs <= maxEvidenceAgeMs`、本机权限、本机精确版本）再调 `launch`；
 *    任一失配或同步抛错仅清本批预登记并中止（系统提交 = 0；仅超龄允许折半重验至多 2 次）；
 * 5. 唯独本批专属 `regKey` 收到 `RESULT_OK` 且不过滤 `IS_TRASHED` 探针核实后，先原子持久翻为
 *    `SYSTEM_CONFIRMED`，再按精确版本幂等写账本并清槽；分离 `systemDeletedCount` 与 `ledgerCommitFailed`。
 */
internal class CleanupTrashExecutor<T>(
    private val sdkInt: Int,
    private val planBinding: VerifyBinding,
    private val verifyBoundBatch: suspend (List<CleanupCandidate>, VerifyBinding) -> Unit,
    private val submit: suspend (uris: List<String>) -> T,
    private val launch: suspend (TrashBatchLaunch<T>) -> TrashLaunchOutcome,
    private val probeTrashedIds: suspend (mediaIds: List<Long>) -> Set<Long>,
    private val release: suspend (batch: List<CleanupCandidate>) -> Unit,
    private val journal: CleanupTrashJournalStore = InMemoryCleanupTrashJournalStore(),
    private val revalidate: suspend (batch: List<CleanupCandidate>) -> List<CleanupCandidate> = { it },
    private val livePairingId: () -> String? = { planBinding.pairingId },
    private val hasMediaPermission: () -> Boolean = { true },
    private val verifyLocalVersionsSync: (batch: List<CleanupCandidate>) -> Boolean = { true },
    private val isAttemptActiveInProcess: (batchAttemptId: String) -> Boolean = { false },
    private val onAttemptSettled: (batchAttemptId: String) -> Unit = {},
    private val nextAttemptId: () -> String = defaultAttemptIdGenerator(),
    private val shouldContinue: () -> Boolean = { true },
    private val monotonicNowMs: () -> Long = { System.nanoTime() / 1_000_000L },
    private val wallNowMs: () -> Long = System::currentTimeMillis,
    private val maxEvidenceAgeMs: Long = MAX_EVIDENCE_AGE_MS,
    private val maxReverifyRetriesPerBatch: Int = MAX_REVERIFY_RETRIES_PER_BATCH,
    private val batchMax: Int = TRASH_BATCH_MAX,
    private val onProgress: (index: Int, batchCount: Int, batchSize: Int, total: Int) -> Unit =
        { _, _, _, _ -> },
) {
    init {
        require(batchMax > 0) { "batchMax must be positive: $batchMax" }
        require(maxEvidenceAgeMs > 0L) { "maxEvidenceAgeMs must be positive: $maxEvidenceAgeMs" }
    }

    private data class QueuedBatch(
        val items: List<CleanupCandidate>,
        val reverifyRetries: Int = 0,
    )

    suspend fun run(candidates: List<CleanupCandidate>): TrashRunResult {
        requireTrashSupported(sdkInt)
        if (!planBinding.isComplete()) {
            throw CleanupAbort(CleanupFailure.PROTOCOL_ERROR, "planBinding is incomplete")
        }
        if (candidates.isEmpty()) return TrashRunResult.Completed(emptyList())

        // 0. 开启新批前对账持久单槽：SYSTEM_CONFIRMED 必须先幂等补账清槽；遗留 SUBMITTED_UNKNOWN 清槽计 0。
        reconcileJournalBeforeNewBatch(candidates)?.let { return it }

        // 冻结初始允许集合（INV-2478-1 候选缩减单调性）。
        val allowedByMediaId = candidates.associateBy { it.mediaId }

        val queue = ArrayDeque<QueuedBatch>()
        for (chunk in candidates.chunked(batchMax)) {
            queue.addLast(QueuedBatch(chunk))
        }
        val released = ArrayList<CleanupCandidate>(candidates.size)
        val skipped = ArrayList<CleanupCandidate>()
        var processedBatchIndex = 0

        while (queue.isNotEmpty()) {
            val work = queue.removeFirst()
            val remainingIncludingCurrent = collectRemaining(work.items, queue)
            val totalBatchCount = processedBatchIndex + 1 + queue.size

            if (!shouldContinue()) {
                return TrashRunResult.Cancelled(
                    released = released.toList(),
                    remaining = remainingIncludingCurrent,
                    cancelledBatch = processedBatchIndex + 1,
                    batchCount = totalBatchCount,
                    skipped = skipped.toList(),
                )
            }

            if (work.reverifyRetries == 0) {
                processedBatchIndex += 1
                onProgress(processedBatchIndex, processedBatchIndex + queue.size, work.items.size, candidates.size)
            }
            val currentBatchIndex = processedBatchIndex.coerceAtLeast(1)
            val currentBatchCount = currentBatchIndex + queue.size

            // 1. 首块发出前记单调时钟 oldestEvidenceAtMs，按 200/批串行强绑定复核。
            val oldestEvidenceAtMs = monotonicNowMs()
            try {
                assertSubsetOfFrozenPlan(work.items, allowedByMediaId)
                verifyBoundBatch(work.items, planBinding)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Throwable) {
                return TrashRunResult.Failed(
                    released = released.toList(),
                    remaining = remainingIncludingCurrent,
                    failedBatch = currentBatchIndex,
                    batchCount = currentBatchCount,
                    cause = failure,
                    skipped = skipped.toList(),
                )
            }

            // 2. 本机异步筛选与 createTrashRequest 构造。
            val current = try {
                revalidate(work.items).also { filtered ->
                    assertSubsetOfFrozenPlan(filtered, allowedByMediaId)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Throwable) {
                return TrashRunResult.Failed(
                    released = released.toList(),
                    remaining = remainingIncludingCurrent,
                    failedBatch = currentBatchIndex,
                    batchCount = currentBatchCount,
                    cause = failure,
                    skipped = skipped.toList(),
                )
            }
            val currentIds = current.mapTo(HashSet(current.size)) { it.mediaId }
            skipped += work.items.filter { it.mediaId !in currentIds }
            if (current.isEmpty()) continue

            if (!shouldContinue()) {
                return TrashRunResult.Cancelled(
                    released = released.toList(),
                    remaining = collectRemaining(current, queue),
                    cancelledBatch = currentBatchIndex,
                    batchCount = currentBatchCount,
                    skipped = skipped.toList(),
                )
            }

            val request = try {
                submit(current.map { it.uri })
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Throwable) {
                return TrashRunResult.Failed(
                    released = released.toList(),
                    remaining = collectRemaining(current, queue),
                    failedBatch = currentBatchIndex,
                    batchCount = currentBatchCount,
                    cause = failure,
                    skipped = skipped.toList(),
                )
            }

            if (!shouldContinue()) {
                return TrashRunResult.Cancelled(
                    released = released.toList(),
                    remaining = collectRemaining(current, queue),
                    cancelledBatch = currentBatchIndex,
                    batchCount = currentBatchCount,
                    skipped = skipped.toList(),
                )
            }

            // 3. 先持久写入 SUBMITTED_UNKNOWN 预登记（把持久写耗时纳入步骤 4 的时效与版本终检）。
            val batchAttemptId = nextAttemptId()
            val regKey = trashRegKeyFor(batchAttemptId)
            try {
                journal.write(
                    TrashJournalEntry(
                        phase = TrashJournalPhase.SUBMITTED_UNKNOWN,
                        batchAttemptId = batchAttemptId,
                        regKey = regKey,
                        pairingId = planBinding.pairingId,
                        items = current.map { it.toJournalItem() },
                        updatedAtMs = wallNowMs(),
                    ),
                )
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Throwable) {
                return TrashRunResult.Failed(
                    released = released.toList(),
                    remaining = collectRemaining(current, queue),
                    failedBatch = currentBatchIndex,
                    batchCount = currentBatchCount,
                    cause = CleanupAbort(
                        CleanupFailure.LEDGER_FAILED,
                        "failed to persist pre-launch trash journal: ${failure.message}",
                        failure,
                    ),
                    skipped = skipped.toList(),
                )
            }

            // 4. 同一交接点零新增持久 I/O 同步终检 + 拉起系统删除。
            val finalHandoffCheck: () -> FinalHandoffFailure? = {
                when {
                    !shouldContinue() -> FinalHandoffFailure.CANCELLED
                    livePairingId() != planBinding.pairingId -> FinalHandoffFailure.PAIRING_CHANGED
                    monotonicNowMs() - oldestEvidenceAtMs > maxEvidenceAgeMs -> FinalHandoffFailure.EVIDENCE_EXPIRED
                    !hasMediaPermission() -> FinalHandoffFailure.PERMISSION_LOST
                    !verifyLocalVersionsSync(current) -> FinalHandoffFailure.LOCAL_VERSION_CHANGED
                    else -> null
                }
            }

            val outcome = try {
                launch(
                    TrashBatchLaunch(
                        batchAttemptId = batchAttemptId,
                        regKey = regKey,
                        request = request,
                        finalHandoffCheck = finalHandoffCheck,
                        onBeforeLaunchAborted = {
                            runCatching { journal.clearIfMatches(batchAttemptId) }
                        },
                    ),
                )
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Throwable) {
                runCatching { journal.clearIfMatches(batchAttemptId) }
                return TrashRunResult.Failed(
                    released = released.toList(),
                    remaining = collectRemaining(current, queue),
                    failedBatch = currentBatchIndex,
                    batchCount = currentBatchCount,
                    cause = failure,
                    skipped = skipped.toList(),
                )
            }

            when (outcome) {
                is TrashLaunchOutcome.AbortedBeforeLaunch -> {
                    // onBeforeLaunchAborted 已清理本批预登记，系统提交次数严格为 0。
                    when (outcome.reason) {
                        FinalHandoffFailure.CANCELLED -> {
                            return TrashRunResult.Cancelled(
                                released = released.toList(),
                                remaining = collectRemaining(current, queue),
                                cancelledBatch = currentBatchIndex,
                                batchCount = currentBatchCount,
                                skipped = skipped.toList(),
                            )
                        }
                        FinalHandoffFailure.EVIDENCE_EXPIRED -> {
                            if (work.reverifyRetries < maxReverifyRetriesPerBatch) {
                                val nextRetries = work.reverifyRetries + 1
                                if (current.size > 1) {
                                    val mid = (current.size + 1) / 2
                                    val firstHalf = current.subList(0, mid)
                                    val secondHalf = current.subList(mid, current.size)
                                    queue.addFirst(QueuedBatch(secondHalf, reverifyRetries = nextRetries))
                                    queue.addFirst(QueuedBatch(firstHalf, reverifyRetries = nextRetries))
                                } else {
                                    queue.addFirst(QueuedBatch(current, reverifyRetries = nextRetries))
                                }
                                continue
                            }
                            return TrashRunResult.Failed(
                                released = released.toList(),
                                remaining = collectRemaining(current, queue),
                                failedBatch = currentBatchIndex,
                                batchCount = currentBatchCount,
                                cause = CleanupAbort(
                                    CleanupFailure.TIMEOUT,
                                    "verify evidence expired before system handoff after ${work.reverifyRetries} retries",
                                ),
                                skipped = skipped.toList(),
                            )
                        }
                        FinalHandoffFailure.LOCAL_VERSION_CHANGED -> {
                            return TrashRunResult.Failed(
                                released = released.toList(),
                                remaining = collectRemaining(current, queue),
                                failedBatch = currentBatchIndex,
                                batchCount = currentBatchCount,
                                cause = CleanupAbort(
                                    CleanupFailure.NOTHING_VERIFIED,
                                    "local media version changed after pre-launch journal write",
                                ),
                                skipped = skipped.toList(),
                            )
                        }
                        FinalHandoffFailure.PAIRING_CHANGED -> {
                            return TrashRunResult.Failed(
                                released = released.toList(),
                                remaining = collectRemaining(current, queue),
                                failedBatch = currentBatchIndex,
                                batchCount = currentBatchCount,
                                cause = CleanupAbort(
                                    CleanupFailure.NOT_PAIRED,
                                    "pairing changed before system trash handoff",
                                ),
                                skipped = skipped.toList(),
                            )
                        }
                        FinalHandoffFailure.PERMISSION_LOST -> {
                            return TrashRunResult.Failed(
                                released = released.toList(),
                                remaining = collectRemaining(current, queue),
                                failedBatch = currentBatchIndex,
                                batchCount = currentBatchCount,
                                cause = CleanupAbort(
                                    CleanupFailure.LAUNCH_FAILED,
                                    "media permission lost before system trash handoff",
                                ),
                                skipped = skipped.toList(),
                            )
                        }
                    }
                }
                is TrashLaunchOutcome.LaunchFailed -> {
                    return TrashRunResult.Failed(
                        released = released.toList(),
                        remaining = collectRemaining(current, queue),
                        failedBatch = currentBatchIndex,
                        batchCount = currentBatchCount,
                        cause = CleanupAbort(
                            CleanupFailure.LAUNCH_FAILED,
                            "system trash launch failed: ${outcome.cause.message}",
                            outcome.cause,
                        ),
                        skipped = skipped.toList(),
                    )
                }
                TrashLaunchOutcome.Cancelled -> {
                    runCatching { journal.clearIfMatches(batchAttemptId) }
                    return TrashRunResult.Cancelled(
                        released = released.toList(),
                        remaining = collectRemaining(current, queue),
                        cancelledBatch = currentBatchIndex,
                        batchCount = currentBatchCount,
                        skipped = skipped.toList(),
                    )
                }
                TrashLaunchOutcome.TimedOutDraining -> {
                    // CAS 清掉本批未知预登记；旧 regKey 仍保留在协调器中隔离迟到结果，绝不影响新批。
                    runCatching { journal.clearIfMatches(batchAttemptId) }
                    return TrashRunResult.Failed(
                        released = released.toList(),
                        remaining = collectRemaining(current, queue),
                        failedBatch = currentBatchIndex,
                        batchCount = currentBatchCount,
                        cause = CleanupAbort(
                            CleanupFailure.TIMEOUT,
                            "system trash confirmation timed out (regKey=$regKey draining)",
                        ),
                        skipped = skipped.toList(),
                    )
                }
                TrashLaunchOutcome.Approved -> {
                    // 5. 专属 regKey 收到 RESULT_OK → 专用不过滤 IS_TRASHED 探针核实 →
                    //    原子持久翻为 SYSTEM_CONFIRMED → 按精确版本幂等写账本 → 清槽；
                    //    整个收尾阶段用 finally 释放协调器 SETTLING 占位，防止并发批次覆盖未结案槽位。
                    try {
                        val trashedIds = try {
                            probeTrashedIds(current.map { it.mediaId })
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (_: Throwable) {
                            emptySet()
                        }
                        val confirmed = current.filter { it.mediaId in trashedIds }
                        if (confirmed.isEmpty()) {
                            // 探针未核实任何条目进回收站（无归属缺席绝不补成本批成功）。
                            runCatching { journal.clearIfMatches(batchAttemptId) }
                            return TrashRunResult.Failed(
                                released = released.toList(),
                                remaining = collectRemaining(current, queue),
                                failedBatch = currentBatchIndex,
                                batchCount = currentBatchCount,
                                cause = CleanupAbort(
                                    CleanupFailure.LAUNCH_FAILED,
                                    "system trash probe confirmed 0 trashed items",
                                ),
                                skipped = skipped.toList(),
                            )
                        }

                        // 先原子持久翻为 SYSTEM_CONFIRMED，再落账；CAS 返回 null（槽位归属已变）必须 fail-closed！
                        val promoted = try {
                            journal.promoteToSystemConfirmed(
                                batchAttemptId = batchAttemptId,
                                confirmedItems = confirmed.map { it.toJournalItem() },
                                updatedAtMs = wallNowMs(),
                            )
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (failure: Throwable) {
                            released += confirmed
                            return TrashRunResult.Failed(
                                released = released.toList(),
                                remaining = collectRemaining(emptyList(), queue),
                                failedBatch = currentBatchIndex,
                                batchCount = currentBatchCount,
                                cause = CleanupAbort(
                                    CleanupFailure.LEDGER_FAILED,
                                    "failed to persist SYSTEM_CONFIRMED: ${failure.message}",
                                    failure,
                                ),
                                skipped = skipped.toList(),
                                ledgerCommitFailed = true,
                            )
                        }
                        if (promoted == null) {
                            released += confirmed
                            return TrashRunResult.Failed(
                                released = released.toList(),
                                remaining = collectRemaining(emptyList(), queue),
                                failedBatch = currentBatchIndex,
                                batchCount = currentBatchCount,
                                cause = CleanupAbort(
                                    CleanupFailure.LEDGER_FAILED,
                                    "trash journal CAS mismatch when promoting SYSTEM_CONFIRMED for $batchAttemptId",
                                ),
                                skipped = skipped.toList(),
                                ledgerCommitFailed = true,
                            )
                        }

                        // 系统与探针均已确凿确认且已原子落盘 SYSTEM_CONFIRMED：计入 systemDeletedCount / released。
                        released += confirmed
                        try {
                            release(confirmed)
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (failure: Throwable) {
                            // 写账失败：保留 SYSTEM_CONFIRMED 槽位供下次启动/执行先幂等补账，显式报 ledgerCommitFailed = true。
                            return TrashRunResult.Failed(
                                released = released.toList(),
                                remaining = collectRemaining(emptyList(), queue),
                                failedBatch = currentBatchIndex,
                                batchCount = currentBatchCount,
                                cause = failure,
                                skipped = skipped.toList(),
                                ledgerCommitFailed = true,
                            )
                        }

                        // 账本落盘完成，CAS 清槽。
                        try {
                            journal.clearIfMatches(batchAttemptId)
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (failure: Throwable) {
                            return TrashRunResult.Failed(
                                released = released.toList(),
                                remaining = collectRemaining(emptyList(), queue),
                                failedBatch = currentBatchIndex,
                                batchCount = currentBatchCount,
                                cause = CleanupAbort(
                                    CleanupFailure.LEDGER_FAILED,
                                    "failed to clear confirmed trash journal: ${failure.message}",
                                    failure,
                                ),
                                skipped = skipped.toList(),
                                ledgerCommitFailed = true,
                            )
                        }
                    } finally {
                        onAttemptSettled(batchAttemptId)
                    }
                }
            }
        }
        return TrashRunResult.Completed(released.toList(), skipped.toList())
    }

    private suspend fun reconcileJournalBeforeNewBatch(
        candidates: List<CleanupCandidate>,
    ): TrashRunResult.Failed? {
        val existing = journal.load() ?: return null
        return when (existing.phase) {
            TrashJournalPhase.SYSTEM_CONFIRMED -> {
                if (isAttemptActiveInProcess(existing.batchAttemptId)) {
                    return TrashRunResult.Failed(
                        released = emptyList(),
                        remaining = candidates,
                        failedBatch = 0,
                        batchCount = (candidates.size + batchMax - 1) / batchMax,
                        cause = CleanupAbort(
                            CleanupFailure.LAUNCH_FAILED,
                            "another cleanup batch (${existing.batchAttemptId}) is still settling",
                        ),
                    )
                }
                if (existing.pairingId != planBinding.pairingId) {
                    // 跨配对残留的 SYSTEM_CONFIRMED 槽位绝不套用到当前新配对账本：
                    // CAS 清掉陈旧跨配对槽位并 fail-closed 暴露 NOT_PAIRED（重试即可在新配对上干净开启）。
                    runCatching { journal.clearIfMatches(existing.batchAttemptId) }
                    return TrashRunResult.Failed(
                        released = emptyList(),
                        remaining = candidates,
                        failedBatch = 0,
                        batchCount = (candidates.size + batchMax - 1) / batchMax,
                        cause = CleanupAbort(
                            CleanupFailure.NOT_PAIRED,
                            "stale SYSTEM_CONFIRMED journal belongs to different pairing (${existing.pairingId} != ${planBinding.pairingId})",
                        ),
                        ledgerCommitFailed = false,
                    )
                }
                val pendingCandidates = existing.items.map { it.toCandidate() }
                try {
                    if (pendingCandidates.isNotEmpty()) {
                        release(pendingCandidates)
                    }
                    journal.clearIfMatches(existing.batchAttemptId)
                    null
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (failure: Throwable) {
                    TrashRunResult.Failed(
                        released = emptyList(),
                        remaining = candidates,
                        failedBatch = 0,
                        batchCount = (candidates.size + batchMax - 1) / batchMax,
                        cause = CleanupAbort(
                            CleanupFailure.LEDGER_FAILED,
                            "pending SYSTEM_CONFIRMED ledger recovery failed: ${failure.message}",
                            failure,
                        ),
                        ledgerCommitFailed = true,
                    )
                }
            }
            TrashJournalPhase.SUBMITTED_UNKNOWN -> {
                if (isAttemptActiveInProcess(existing.batchAttemptId)) {
                    TrashRunResult.Failed(
                        released = emptyList(),
                        remaining = candidates,
                        failedBatch = 0,
                        batchCount = (candidates.size + batchMax - 1) / batchMax,
                        cause = CleanupAbort(
                            CleanupFailure.LAUNCH_FAILED,
                            "another cleanup batch (${existing.batchAttemptId}) is still awaiting system result",
                        ),
                    )
                } else {
                    // 冷启动或前批已终结为未知：清槽计 0 成功，绝不重发系统删除、绝不误补成功。
                    runCatching { journal.clearIfMatches(existing.batchAttemptId) }
                    null
                }
            }
        }
    }

    private fun assertSubsetOfFrozenPlan(
        batch: List<CleanupCandidate>,
        allowedByMediaId: Map<Long, CleanupCandidate>,
    ) {
        for (item in batch) {
            val frozen = allowedByMediaId[item.mediaId]
                ?: throw CleanupAbort(
                    CleanupFailure.PROTOCOL_ERROR,
                    "candidate mediaId=${item.mediaId} is outside frozen initial plan",
                )
            if (frozen.sourceVersion != item.sourceVersion ||
                frozen.bytes != item.bytes ||
                frozen.hashKey != item.hashKey ||
                frozen.companionHashKey != item.companionHashKey
            ) {
                throw CleanupAbort(
                    CleanupFailure.PROTOCOL_ERROR,
                    "candidate mediaId=${item.mediaId} drifted from frozen initial plan",
                )
            }
        }
    }

    private fun collectRemaining(
        current: List<CleanupCandidate>,
        queue: ArrayDeque<QueuedBatch>,
    ): List<CleanupCandidate> {
        val out = ArrayList<CleanupCandidate>(current.size + queue.sumOf { it.items.size })
        out += current
        for (q in queue) {
            out += q.items
        }
        return out
    }

    companion object {
        private fun defaultAttemptIdGenerator(): () -> String {
            val seq = AtomicLong(0L)
            return {
                val n = seq.incrementAndGet()
                val suffix = UUID.randomUUID().toString().replace("-", "").take(12)
                "${n}_$suffix"
            }
        }
    }
}
