// #1732 / M3 PR-3：释放空间会话状态机（Compose 无关，UI 只做纯状态投影）。
package com.hawkeyexb.ppass.backup.cleanup

import android.content.IntentSender
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** 入口范围：全局（空）/ 图库某个月（hash 集）/ 我的相册某来源相册（bucketId）。 */
internal data class CleanupFilter(
    val bucketId: Long? = null,
    val hashes: Set<String>? = null,
) {
    private val hashKeys: Set<String>? = hashes?.mapTo(HashSet()) { it.trim().lowercase() }?.takeIf { it.isNotEmpty() }

    fun matches(candidate: CleanupCandidate): Boolean {
        if (bucketId != null && candidate.bucketId != bucketId) return false
        if (hashKeys != null && candidate.hashKey !in hashKeys) return false
        return true
    }
}

internal sealed interface CleanupUiState {
    data object Loading : CleanupUiState

    data class Failed(
        val failure: CleanupFailure,
        val detail: String? = null,
    ) : CleanupUiState

    /** 没有任何可释放候选；[protectedByAge]/[protectedByFavorite] 用于说明「已自动保留」。 */
    data class Empty(
        val protectedByAge: Int = 0,
        val protectedByFavorite: Int = 0,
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
 * - 系统确认框经 [pendingLaunch] 交给 Compose 的 ActivityResult 启动，结果经 [onTrashResult] 回来。
 */
internal class CleanupController(
    private val service: CleanupService,
    private val scope: CoroutineScope,
    private val filter: CleanupFilter = CleanupFilter(),
) {
    private val _state = MutableStateFlow<CleanupUiState>(CleanupUiState.Loading)
    val state: StateFlow<CleanupUiState> = _state.asStateFlow()

    private val _pendingLaunch = MutableStateFlow<PendingTrashLaunch?>(null)
    val pendingLaunch: StateFlow<PendingTrashLaunch?> = _pendingLaunch.asStateFlow()

    private var retention: CleanupRetention = CleanupRetention.DEFAULT
    private var protectFavorites: Boolean = true
    private var verifyJob: Job? = null
    private var partialVerified: List<CleanupCandidate> = emptyList()

    fun load() {
        scope.launch { loadInternal(checkCapability = true) }
    }

    fun setRetention(next: CleanupRetention) {
        if (retention == next || isVerifying()) return
        retention = next
        scope.launch { loadInternal(checkCapability = false) }
    }

    fun setProtectFavorites(next: Boolean) {
        if (protectFavorites == next || isVerifying()) return
        protectFavorites = next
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
                _state.value = CleanupUiState.Failed(e.failure, e.message)
            } catch (t: Throwable) {
                _state.value = CleanupUiState.Failed(CleanupFailure.DISCONNECTED, t.message)
            }
        }
    }

    /** 部分缺失的二次确认：仅释放验真通过的其余项（INV-3）。 */
    fun confirmPartial() {
        val pending = _state.value as? CleanupUiState.PartialConfirm ?: return
        releaseNow(partialVerified.ifEmpty { pending.verified })
    }

    fun dismissPartial() {
        val verified = partialVerified
        _state.value = CleanupUiState.Failed(
            CleanupFailure.NOTHING_VERIFIED,
            "user dismissed the partial-verification confirmation (verified=${verified.size})",
        )
    }

    /** Compose 的 `StartIntentSenderForResult` 回调。 */
    fun onTrashResult(ok: Boolean) {
        _pendingLaunch.value?.result?.complete(ok)
    }

    fun onTrashLaunchFailed(error: Throwable) {
        _pendingLaunch.value?.result?.completeExceptionally(error)
    }

    fun cancelWork() {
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
            _state.value = if (releasable.isEmpty() && kept.isEmpty()) {
                CleanupUiState.Empty()
            } else if (releasable.isEmpty()) {
                CleanupUiState.Empty(protectedByAge, protectedByFavorite)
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
            _state.value = CleanupUiState.Failed(e.failure, e.message)
        } catch (t: Throwable) {
            _state.value = CleanupUiState.Failed(CleanupFailure.DISCONNECTED, t.message)
        }
    }

    private fun releaseNow(candidates: List<CleanupCandidate>) {
        if (candidates.isEmpty()) {
            _state.value = CleanupUiState.Failed(CleanupFailure.NOTHING_VERIFIED, "nothing verified")
            return
        }
        scope.launch {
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
                    )
                    is TrashRunResult.Cancelled -> _state.value = CleanupUiState.Done(
                        releasedCount = result.released.size,
                        releasedBytes = result.released.sumOf { it.bytes },
                        cancelledRemaining = result.remaining.size,
                    )
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: CleanupAbort) {
                _state.value = CleanupUiState.Failed(e.failure, e.message)
            } catch (t: Throwable) {
                _state.value = CleanupUiState.Failed(CleanupFailure.LAUNCH_FAILED, t.message)
            }
        }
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
