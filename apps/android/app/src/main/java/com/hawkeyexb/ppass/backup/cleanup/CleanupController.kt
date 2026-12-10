// #1732 / M3 PR-3：释放空间会话状态机（Compose 无关，UI 只做纯状态投影）。
package com.hawkeyexb.ppass.backup.cleanup

import android.content.IntentSender
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** 入口范围：全局（空）/ 图库某个月（hash 集）/ 我的相册某来源相册（bucketId 集合）。 */
internal data class CleanupFilter(
    val bucketIds: Set<Long>? = null,
    val hashes: Set<String>? = null,
) {
    private val bucketKeys: Set<Long>? = bucketIds?.takeIf { it.isNotEmpty() }
    private val hashKeys: Set<String>? = hashes?.mapTo(HashSet()) { it.trim().lowercase() }?.takeIf { it.isNotEmpty() }

    fun matches(candidate: CleanupCandidate): Boolean {
        if (bucketKeys != null && candidate.bucketId !in bucketKeys) return false
        if (hashKeys != null && candidate.hashKey !in hashKeys) return false
        return true
    }
}

internal sealed interface CleanupUiState {
    data object Loading : CleanupUiState

    data class Failed(
        val failure: CleanupFailure,
        val releasedCount: Int = 0,
        val releasedBytes: Long = 0,
    ) : CleanupUiState

    /**
     * 没有任何可立即释放的候选；[protectedByAge]/[protectedByFavorite] 说明「已自动保留」。
     * 仍保留 [retention]/[protectFavorites] 及回调，避免把「被策略全部保留」做成只能退出的死胡同
     * （INV-6 / INV-M3-11：用户必须能切到「全部」或关闭收藏保护继续清理）。
     */
    data class Empty(
        val protectedByAge: Int = 0,
        val protectedByFavorite: Int = 0,
        val retention: CleanupRetention = CleanupRetention.DEFAULT,
        val protectFavorites: Boolean = true,
    ) : CleanupUiState

    data class Preview(
        val all: List<CleanupCandidate>,
        val selected: Set<Long>,
        val protectedByAge: Int,
        val protectedByFavorite: Int,
        val retention: CleanupRetention,
        val protectFavorites: Boolean,
        val verifying: Boolean = false,
        val verifyDone: Int = 0,
        val verifyTotal: Int = 0,
    ) : CleanupUiState {
        val selectedCandidates: List<CleanupCandidate> get() = all.filter { it.mediaId in selected }
        val selectedBytes: Long get() = selectedCandidates.sumOf { it.bytes }
    }

    data class PartialConfirm(
        val verified: List<CleanupCandidate>,
        val skipped: Int,
    ) : CleanupUiState

    data class Releasing(
        val releasedCount: Int,
        val total: Int,
        val batchIndex: Int,
        val batchCount: Int,
        val awaitingSystemConfirm: Boolean,
    ) : CleanupUiState

    data class Done(
        val releasedCount: Int,
        val releasedBytes: Long,
        val cancelledRemaining: Int = 0,
        /** 系统确认前发现本机已被原位编辑而剔除、需重新备份后再释放的张数。 */
        val skippedChanged: Int = 0,
    ) : CleanupUiState
}

internal data class PendingTrashLaunch(
    val sender: IntentSender,
    val result: CompletableDeferred<Boolean>,
)

/**
 * 会话控制器：
 * - [load] 做能力前置检查并读取候选；
 * - 策略切换只重读候选（不再发 hello）；
 * - [startRelease] 先全量验真，部分缺失时进入 [CleanupUiState.PartialConfirm] 等二次确认；
 * - 系统确认框经 [pendingLaunch] 交给 Compose 的 ActivityResult 启动，结果经 [onTrashResult] 回来；
 * - 已确认批次的落账与重试跑在 [settlementScope]（独立于页面生命周期），用户退出页面只停止后续
 *   未确认批次，绝不取消当前批次的收尾。
 */
internal class CleanupController(
    private val service: CleanupSession,
    private val scope: CoroutineScope,
    private val filter: CleanupFilter = CleanupFilter(),
    private val settlementScope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
) {
    private val _state = MutableStateFlow<CleanupUiState>(CleanupUiState.Loading)
    val state: StateFlow<CleanupUiState> = _state.asStateFlow()

    private val _pendingLaunch = MutableStateFlow<PendingTrashLaunch?>(null)
    val pendingLaunch: StateFlow<PendingTrashLaunch?> = _pendingLaunch.asStateFlow()

    private var retention: CleanupRetention = CleanupRetention.DEFAULT
    private var protectFavorites: Boolean = true
    private var verifyJob: Job? = null
    private var partialVerified: List<CleanupCandidate> = emptyList()
    private var previewBeforeVerify: CleanupUiState.Preview? = null

    /** 页面退出信号：只阻止发起后续未确认批次；不取消已在收尾的已确认批次。 */
    @Volatile
    private var stopRequested: Boolean = false

    fun load() {
        stopRequested = false
        scope.launch { loadInternal(checkCapability = true) }
    }

    fun setRetention(next: CleanupRetention) {
        if (retention == next || isVerifying()) return
        retention = next
        stopRequested = false
        scope.launch { loadInternal(checkCapability = false) }
    }

    fun setProtectFavorites(next: Boolean) {
        if (protectFavorites == next || isVerifying()) return
        protectFavorites = next
        stopRequested = false
        scope.launch { loadInternal(checkCapability = false) }
    }

    private fun isVerifying(): Boolean = (_state.value as? CleanupUiState.Preview)?.verifying == true

    fun toggleSelection(mediaId: Long) {
        val preview = _state.value as? CleanupUiState.Preview ?: return
        if (preview.verifying) return
        val next = if (mediaId in preview.selected) preview.selected - mediaId else preview.selected + mediaId
        _state.value = preview.copy(selected = next)
    }

    fun startRelease() {
        val preview = _state.value as? CleanupUiState.Preview ?: return
        if (preview.verifying) return
        val chosen = preview.selectedCandidates
        if (chosen.isEmpty()) return
        stopRequested = false
        previewBeforeVerify = preview
        verifyJob?.cancel()
        verifyJob = scope.launch {
            _state.value = preview.copy(
                verifying = true,
                verifyDone = 0,
                verifyTotal = chosen.size,
            )
            try {
                val outcome = service.verify(chosen) { done, total ->
                    val current = _state.value as? CleanupUiState.Preview
                    if (current != null) {
                        _state.value = current.copy(verifyDone = done, verifyTotal = total)
                    }
                }
                when (outcome) {
                    is VerifyOutcome.Ready -> releaseNow(outcome.verified)
                    is VerifyOutcome.Partial -> {
                        partialVerified = outcome.verified
                        _state.value = CleanupUiState.PartialConfirm(outcome.verified, outcome.skipped)
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: CleanupAbort) {
                _state.value = CleanupUiState.Failed(e.failure)
            } catch (t: Throwable) {
                _state.value = CleanupUiState.Failed(CleanupFailure.DISCONNECTED)
            }
        }
    }

    /** 部分缺失的二次确认：仅释放验真通过的其余项（INV-3）。 */
    fun confirmPartial() {
        val pending = _state.value as? CleanupUiState.PartialConfirm ?: return
        stopRequested = false
        releaseNow(partialVerified.ifEmpty { pending.verified })
    }

    /**
     * 用户在二次确认弹窗点「取消」：回到验真前的预览继续调整，绝不误报 NOTHING_VERIFIED。
     */
    fun dismissPartial() {
        val restore = previewBeforeVerify
        partialVerified = emptyList()
        if (restore != null) {
            _state.value = restore.copy(verifying = false, verifyDone = 0, verifyTotal = 0)
        } else {
            scope.launch { loadInternal(checkCapability = false) }
        }
    }

    /** Compose 的 `StartIntentSenderForResult` 回调。 */
    fun onTrashResult(ok: Boolean) {
        _pendingLaunch.value?.result?.complete(ok)
    }

    fun onTrashLaunchFailed(error: Throwable) {
        _pendingLaunch.value?.result?.completeExceptionally(error)
    }

    /**
     * 页面退出：取消尚未开始的后续批次与验真，但已确认批次的落账/重试在 [settlementScope] 里继续。
     */
    fun cancelWork() {
        stopRequested = true
        verifyJob?.cancel()
        _pendingLaunch.value?.result?.complete(false)
    }

    private suspend fun loadInternal(checkCapability: Boolean) {
        _state.value = CleanupUiState.Loading
        try {
            if (checkCapability) service.checkCapability()
            val selection = service.loadSelection(retention, protectFavorites)
            val releasable = selection.releasable.filter(filter::matches)
            val kept = selection.protected.filter { filter.matches(it.candidate) }
            val protectedByAge = kept.count { it.reason == CleanupProtection.AGE }
            val protectedByFavorite = kept.count { it.reason == CleanupProtection.FAVORITE }
            _state.value = if (releasable.isEmpty()) {
                // 即使全是受保护项，也保留策略切换控件，用户可直接放行后继续（INV-M3-11）。
                CleanupUiState.Empty(
                    protectedByAge = protectedByAge,
                    protectedByFavorite = protectedByFavorite,
                    retention = retention,
                    protectFavorites = protectFavorites,
                )
            } else {
                CleanupUiState.Preview(
                    all = releasable,
                    selected = releasable.mapTo(LinkedHashSet()) { it.mediaId },
                    protectedByAge = protectedByAge,
                    protectedByFavorite = protectedByFavorite,
                    retention = retention,
                    protectFavorites = protectFavorites,
                )
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: CleanupAbort) {
            _state.value = CleanupUiState.Failed(e.failure)
        } catch (t: Throwable) {
            _state.value = CleanupUiState.Failed(CleanupFailure.DISCONNECTED)
        }
    }

    private fun releaseNow(candidates: List<CleanupCandidate>) {
        if (candidates.isEmpty()) {
            _state.value = CleanupUiState.Failed(CleanupFailure.NOTHING_VERIFIED)
            return
        }
        // 不在这里清 stopRequested：用户可能在 startRelease 之后、收尾协程真正开始前退出页面。
        settlementScope.launch {
            val total = candidates.size
            _state.value = CleanupUiState.Releasing(
                releasedCount = 0,
                total = total,
                batchIndex = 1,
                batchCount = (total + TRASH_BATCH_MAX - 1) / TRASH_BATCH_MAX,
                awaitingSystemConfirm = true,
            )
            try {
                val result = service.release(
                    candidates = candidates,
                    submit = { uris -> service.createTrashRequest(uris) },
                    launch = { sender -> awaitSystemConfirm(sender) },
                    shouldContinue = { !stopRequested },
                    onProgress = { index, batchCount, _, _ ->
                        val releasedBefore = ((index - 1) * TRASH_BATCH_MAX).coerceAtMost(total)
                        _state.value = CleanupUiState.Releasing(
                            releasedCount = releasedBefore,
                            total = total,
                            batchIndex = index,
                            batchCount = batchCount,
                            awaitingSystemConfirm = true,
                        )
                    },
                )
                when (result) {
                    is TrashRunResult.Completed -> _state.value = CleanupUiState.Done(
                        releasedCount = result.released.size,
                        releasedBytes = result.released.sumOf { it.bytes },
                        skippedChanged = result.skipped.size,
                    )
                    is TrashRunResult.Cancelled -> _state.value = CleanupUiState.Done(
                        releasedCount = result.released.size,
                        releasedBytes = result.released.sumOf { it.bytes },
                        cancelledRemaining = result.remaining.size,
                        skippedChanged = result.skipped.size,
                    )
                    is TrashRunResult.Failed -> _state.value = CleanupUiState.Failed(
                        failure = failureOf(result.cause),
                        releasedCount = result.released.size,
                        releasedBytes = result.released.sumOf { it.bytes },
                    )
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: CleanupAbort) {
                _state.value = CleanupUiState.Failed(e.failure)
            } catch (t: Throwable) {
                _state.value = CleanupUiState.Failed(CleanupFailure.LAUNCH_FAILED)
            }
        }
    }

    private fun failureOf(cause: Throwable): CleanupFailure = when (cause) {
        is CleanupAbort -> cause.failure
        else -> CleanupFailure.LAUNCH_FAILED
    }

    private suspend fun awaitSystemConfirm(sender: IntentSender): Boolean {
        val deferred = CompletableDeferred<Boolean>()
        _pendingLaunch.value = PendingTrashLaunch(sender, deferred)
        return try {
            deferred.await()
        } finally {
            _pendingLaunch.value = null
        }
    }
}
