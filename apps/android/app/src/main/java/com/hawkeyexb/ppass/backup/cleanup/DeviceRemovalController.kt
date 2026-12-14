// #2370：图库/相册单张与多选手动「仅从手机移除」统一编排控制器（100% 复用 L2 CleanupProjection 与 L3 SafeCleanupExecutor）。
package com.hawkeyexb.ppass.backup.cleanup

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

internal data class DeviceRemovalConfirm(
    val isSingle: Boolean,
    val requestedCount: Int,
    val candidates: List<CleanupCandidate>,
    val totalBytes: Long,
    val skippedCount: Int,
)

internal data class DeviceRemovalPartialConfirm(
    val isSingle: Boolean,
    val verified: List<CleanupCandidate>,
    val skipped: Int,
    val totalBytes: Long,
)

internal enum class DeviceRemovalNoticeKind {
    OFFLINE,
    NONE_ELIGIBLE,
    CANCELLED,
    FAILED,
    NOTHING_VERIFIED,
    CAPABILITY_MISSING,
    ROLE_FORBIDDEN,
    NOT_PAIRED,
    LIBRARY_UNAVAILABLE,
}

internal sealed interface DeviceRemovalEvent {
    data class Removed(
        val isSingle: Boolean,
        val removedCount: Int,
        val freedBytes: Long,
        val removedMediaIds: Set<Long>,
        val removedHashes: Set<String>,
        val ledgerFailed: Boolean = false,
    ) : DeviceRemovalEvent

    data class Notice(val kind: DeviceRemovalNoticeKind) : DeviceRemovalEvent
}

internal data class PendingDeviceRemovalLaunch<T>(
    val sender: T,
    val result: CompletableDeferred<Boolean>,
)

/**
 * 图库/相册多选与单张大图「仅从手机移除」控制器（与 Compose 解耦，JVM 可直接单测）：
 * - 资格查询 100% 走 L2 [CleanupProjection]（O(1)，Android API < 30 严格返回不可移除）；
 * - 提交流程 100% 走 L3 [SafeCleanupExecutor]（实盘 `asset.verify_present` Fail-Closed → 系统 30 天回收站 → 逐批落账解绑）；
 * - 系统回收站弹窗点取消且实际移除 0 张时发出 [DeviceRemovalNoticeKind.CANCELLED] 留在原页，绝不误报成功。
 */
internal class DeviceRemovalController<T>(
    private val sdkInt: Int,
    private val scope: CoroutineScope,
    private val loadPool: suspend () -> CleanupLocalPool,
    private val executorFactory: (launch: suspend (T) -> Boolean) -> SafeCleanupExecutor<T>,
    private val settlementScope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
) {
    val isOsSupported: Boolean = sdkInt >= TRASH_MIN_API

    private val _projection = MutableStateFlow(
        CleanupProjection(pool = CleanupLocalPool.EMPTY, osSupported = isOsSupported),
    )
    val projection: StateFlow<CleanupProjection> = _projection.asStateFlow()

    private val _busy = MutableStateFlow(false)
    val busy: StateFlow<Boolean> = _busy.asStateFlow()

    private val _pendingConfirm = MutableStateFlow<DeviceRemovalConfirm?>(null)
    val pendingConfirm: StateFlow<DeviceRemovalConfirm?> = _pendingConfirm.asStateFlow()

    private val _pendingPartial = MutableStateFlow<DeviceRemovalPartialConfirm?>(null)
    val pendingPartial: StateFlow<DeviceRemovalPartialConfirm?> = _pendingPartial.asStateFlow()

    private val _pendingLaunch = MutableStateFlow<PendingDeviceRemovalLaunch<T>?>(null)
    val pendingLaunch: StateFlow<PendingDeviceRemovalLaunch<T>?> = _pendingLaunch.asStateFlow()

    private val _event = MutableStateFlow<DeviceRemovalEvent?>(null)
    val event: StateFlow<DeviceRemovalEvent?> = _event.asStateFlow()

    private val projectionLock = Any()
    private var poolGeneration: Long = 0L
    private var refreshJob: Job? = null
    private var activeJob: Job? = null

    @Volatile
    private var stopRequested: Boolean = false

    @Volatile
    private var systemApproved: Boolean = false

    fun refreshPool() {
        if (!isOsSupported) {
            synchronized(projectionLock) {
                poolGeneration++
                _projection.value = CleanupProjection(pool = CleanupLocalPool.EMPTY, osSupported = false)
            }
            return
        }
        val gen = synchronized(projectionLock) { ++poolGeneration }
        refreshJob?.cancel()
        refreshJob = scope.launch {
            runCatching { loadPool() }.onSuccess { pool ->
                synchronized(projectionLock) {
                    if (poolGeneration == gen) {
                        _projection.value = CleanupProjection(pool = pool, osSupported = true)
                    }
                }
            }
        }
    }

    suspend fun refreshPoolAndAwait() {
        if (!isOsSupported) {
            synchronized(projectionLock) {
                poolGeneration++
                _projection.value = CleanupProjection(pool = CleanupLocalPool.EMPTY, osSupported = false)
            }
            return
        }
        val gen = synchronized(projectionLock) { ++poolGeneration }
        refreshJob?.cancel()
        runCatching { loadPool() }.onSuccess { pool ->
            synchronized(projectionLock) {
                if (poolGeneration == gen) {
                    _projection.value = CleanupProjection(pool = pool, osSupported = true)
                }
            }
        }
    }

    fun requestSingle(hash: String, isOnline: Boolean): Boolean {
        if (!isOsSupported || _busy.value) return false
        if (!isOnline) {
            _event.value = DeviceRemovalEvent.Notice(DeviceRemovalNoticeKind.OFFLINE)
            return false
        }
        val item = _projection.value.eligibilityForHash(hash)
        val candidate = item.candidate
        if (!item.isEligible || candidate == null) {
            _event.value = DeviceRemovalEvent.Notice(DeviceRemovalNoticeKind.NONE_ELIGIBLE)
            return false
        }
        _pendingConfirm.value = DeviceRemovalConfirm(
            isSingle = true,
            requestedCount = 1,
            candidates = listOf(candidate),
            totalBytes = candidate.bytes,
            skippedCount = 0,
        )
        return true
    }

    fun requestBatch(selectedHashes: Collection<String>, isOnline: Boolean): Boolean {
        if (!isOsSupported || _busy.value || selectedHashes.isEmpty()) return false
        if (!isOnline) {
            _event.value = DeviceRemovalEvent.Notice(DeviceRemovalNoticeKind.OFFLINE)
            return false
        }
        val batch = _projection.value.batchEligibilityForHashes(selectedHashes)
        if (batch.eligibleCandidates.isEmpty()) {
            _event.value = DeviceRemovalEvent.Notice(DeviceRemovalNoticeKind.NONE_ELIGIBLE)
            return false
        }
        _pendingConfirm.value = DeviceRemovalConfirm(
            isSingle = false,
            requestedCount = batch.requestedCount,
            candidates = batch.eligibleCandidates,
            totalBytes = batch.totalReleasableBytes,
            skippedCount = batch.skippedCount,
        )
        return true
    }

    fun dismissConfirm() {
        _pendingConfirm.value = null
    }

    fun dismissPartial() {
        _pendingPartial.value = null
    }

    fun consumeEvent() {
        _event.value = null
    }

    fun confirmRemoval() {
        val pending = _pendingConfirm.value ?: return
        _pendingConfirm.value = null
        stopRequested = false
        systemApproved = false
        activeJob?.cancel()
        activeJob = settlementScope.launch {
            _busy.value = true
            try {
                val executor = executorFactory { sender -> awaitSystemConfirm(sender) }
                when (val outcome = executor.submit(
                    candidates = pending.candidates,
                    shouldContinue = { !stopRequested },
                )) {
                    is SafeCleanupSubmissionOutcome.NeedsPartialConfirmation -> {
                        _pendingPartial.value = DeviceRemovalPartialConfirm(
                            isSingle = pending.isSingle,
                            verified = outcome.verified,
                            skipped = outcome.skipped,
                            totalBytes = outcome.verified.sumOf { it.bytes },
                        )
                    }
                    is SafeCleanupSubmissionOutcome.Finished -> {
                        handleTrashRunResult(pending.isSingle, outcome.result)
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: CleanupAbort) {
                _event.value = DeviceRemovalEvent.Notice(mapFailure(e.failure))
            } catch (_: Throwable) {
                _event.value = DeviceRemovalEvent.Notice(DeviceRemovalNoticeKind.FAILED)
            } finally {
                systemApproved = false
                _busy.value = false
            }
        }
    }

    fun confirmPartialRemoval() {
        val pending = _pendingPartial.value ?: return
        _pendingPartial.value = null
        stopRequested = false
        systemApproved = false
        activeJob?.cancel()
        activeJob = settlementScope.launch {
            _busy.value = true
            try {
                val executor = executorFactory { sender -> awaitSystemConfirm(sender) }
                val result = executor.executeVerified(
                    candidates = pending.verified,
                    shouldContinue = { !stopRequested },
                )
                handleTrashRunResult(pending.isSingle, result)
            } catch (e: CancellationException) {
                throw e
            } catch (e: CleanupAbort) {
                _event.value = DeviceRemovalEvent.Notice(mapFailure(e.failure))
            } catch (_: Throwable) {
                _event.value = DeviceRemovalEvent.Notice(DeviceRemovalNoticeKind.FAILED)
            } finally {
                systemApproved = false
                _busy.value = false
            }
        }
    }

    fun onTrashResult(ok: Boolean) {
        val pending = _pendingLaunch.value ?: return
        if (ok) {
            systemApproved = true
        }
        pending.result.complete(ok)
    }

    fun onTrashLaunchFailed(error: Throwable) {
        _pendingLaunch.value?.result?.completeExceptionally(error)
    }

    /** 退出多选或点取消时中止尚未交给系统回收站的确认弹窗与核验任务；已交给系统或已获用户批准进入落账阶段的批次继续完成结算。 */
    fun cancelPendingBeforeSystemSubmit() {
        stopRequested = true
        _pendingConfirm.value = null
        _pendingPartial.value = null
        if (_pendingLaunch.value == null && !systemApproved) {
            activeJob?.cancel()
        }
    }

    fun cancelWork() {
        stopRequested = true
        refreshJob?.cancel()
        _pendingConfirm.value = null
        _pendingPartial.value = null
        _pendingLaunch.value?.result?.complete(false)
    }

    /** 供 JVM 单测确定性等待当前提交协程完成。 */
    suspend fun joinActiveWork() {
        activeJob?.join()
    }

    private fun handleTrashRunResult(isSingle: Boolean, result: TrashRunResult) {
        when (result) {
            is TrashRunResult.Completed -> {
                if (result.released.isEmpty()) {
                    _event.value = DeviceRemovalEvent.Notice(DeviceRemovalNoticeKind.NOTHING_VERIFIED)
                } else {
                    emitRemoved(isSingle, result.released)
                }
            }
            is TrashRunResult.Cancelled -> {
                if (result.released.isEmpty()) {
                    _event.value = DeviceRemovalEvent.Notice(DeviceRemovalNoticeKind.CANCELLED)
                } else {
                    emitRemoved(isSingle, result.released)
                }
            }
            is TrashRunResult.Failed -> {
                val failure = (result.cause as? CleanupAbort)?.failure
                if (result.released.isNotEmpty()) {
                    emitRemoved(
                        isSingle = isSingle,
                        released = result.released,
                        ledgerFailed = (failure == CleanupFailure.LEDGER_FAILED),
                    )
                } else {
                    _event.value = DeviceRemovalEvent.Notice(
                        failure?.let(::mapFailure) ?: DeviceRemovalNoticeKind.FAILED,
                    )
                }
            }
        }
    }

    private fun emitRemoved(
        isSingle: Boolean,
        released: List<CleanupCandidate>,
        ledgerFailed: Boolean = false,
    ) {
        val removedIds = released.mapTo(HashSet(released.size)) { it.mediaId }
        val removedHashes = released.mapTo(HashSet(released.size)) { it.hashKey }
        refreshJob?.cancel()
        synchronized(projectionLock) {
            poolGeneration++
            _projection.value = _projection.value.withoutMediaIds(removedIds)
        }
        _event.value = DeviceRemovalEvent.Removed(
            isSingle = isSingle,
            removedCount = released.size,
            freedBytes = released.sumOf { it.bytes },
            removedMediaIds = removedIds,
            removedHashes = removedHashes,
            ledgerFailed = ledgerFailed,
        )
    }

    private fun mapFailure(failure: CleanupFailure): DeviceRemovalNoticeKind = when (failure) {
        CleanupFailure.DISCONNECTED, CleanupFailure.TIMEOUT -> DeviceRemovalNoticeKind.OFFLINE
        CleanupFailure.NOTHING_VERIFIED -> DeviceRemovalNoticeKind.NOTHING_VERIFIED
        CleanupFailure.CAPABILITY_MISSING -> DeviceRemovalNoticeKind.CAPABILITY_MISSING
        CleanupFailure.ROLE_FORBIDDEN -> DeviceRemovalNoticeKind.ROLE_FORBIDDEN
        CleanupFailure.NOT_PAIRED -> DeviceRemovalNoticeKind.NOT_PAIRED
        CleanupFailure.LIBRARY_UNAVAILABLE -> DeviceRemovalNoticeKind.LIBRARY_UNAVAILABLE
        CleanupFailure.UNSUPPORTED_OS,
        CleanupFailure.PROTOCOL_ERROR,
        CleanupFailure.LEDGER_FAILED,
        CleanupFailure.LAUNCH_FAILED,
        -> DeviceRemovalNoticeKind.FAILED
    }

    private suspend fun awaitSystemConfirm(sender: T): Boolean {
        val deferred = CompletableDeferred<Boolean>()
        _pendingLaunch.value = PendingDeviceRemovalLaunch(sender, deferred)
        return try {
            val approved = deferred.await()
            if (approved) {
                systemApproved = true
            }
            approved
        } finally {
            _pendingLaunch.value = null
        }
    }
}
