package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.proto.FlowStatusReply
import com.hawkeyexb.ppass.proto.FlowTupleRef
import java.util.UUID
import java.util.concurrent.TimeoutException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeoutOrNull

/** 每次 offer 单独计时。原生 idle 包含挂起时间，不能直接拿它当本次连续观测时长。 */
internal class FlowReconciliation(
    private val firstByteReconcileThresholdMs: Long = LOCAL_IDLE_STALL_THRESHOLD_MS,
    private val transferStallReconcileThresholdMs: Long = BYTE_STALL_THRESHOLD_MS,
) {
    private enum class Observation { Unsupported, NotStarted, Progressing }
    private var observation = Observation.Unsupported
    private var highWater = 0L
    private var previousTick: Long? = null
    private var idle = 0L
    private var awaitingDesktopCommit = false
    var sourceMissing = false
        private set
    var progressGeneration = 0L
        private set

    fun observeSource(local: TransferStatus) {
        if (awaitingDesktopCommit || sourceMissing) return
        if (local is TransferStatus.Completed) {
            awaitingDesktopCommit = true
            progressGeneration++
        } else {
            sourceMissing = (local as? TransferStatus.Aborted)?.source != null ||
                (local as? TransferStatus.InProgress)?.source != null
        }
    }

    fun needsStatus(local: TransferStatus, now: Long): Boolean {
        observeSource(local)
        if (local !is TransferStatus.InProgress) return true
        val step = previousTick?.let { now - it } ?: 0L
        previousTick = now
        // 异常跳变后从恢复时刻重新观察完整窗口，连接事件不刷新高水位。
        idle = if (step in 0..MAX_TICK_MS) idle + step else 0L
        val offset = local.bytesSent
        if (offset != null && offset > highWater) {
            highWater = offset
            progressGeneration++
            observation = Observation.Progressing
            idle = 0
        } else if (observation == Observation.Unsupported && (offset != null || local.byteIdleForMs != null)) {
            observation = Observation.NotStarted
            idle = 0
        }
        return awaitingDesktopCommit || when (observation) {
            Observation.Unsupported -> true
            Observation.NotStarted -> idle >= firstByteReconcileThresholdMs
            Observation.Progressing -> idle >= transferStallReconcileThresholdMs
        }
    }

    private companion object {
        const val MAX_TICK_MS = 15_000L
    }
}

/** 阻塞 FFI 独立于等候者；即使等候者超时/被取消，同一 tuple 仍复用尚未结束的查询。 */
internal class FlowStatusFlights(private val scope: CoroutineScope) {
    private val pending = mutableMapOf<FlowTupleRef, Deferred<Result<FlowStatusReply>>>()

    suspend fun query(client: FlowReceiptClient, tuple: FlowTupleRef): FlowStatusReply {
        val flight = synchronized(pending) {
            pending[tuple] ?: scope.async(start = CoroutineStart.LAZY) { runCatching { client.status(tuple) } }.also { job ->
                pending[tuple] = job
                job.invokeOnCompletion { synchronized(pending) { pending.remove(tuple, job) } }
            }
        }
        return (withTimeoutOrNull(30_000) { flight.await() } ?: throw TimeoutException("flow.status")).getOrThrow()
    }
}

@kotlinx.serialization.Serializable
internal data class FlowAttempt(
    val pairingId: String,
    val token: String,
    val retryAt: Long?,
    val boot: Int?,
    val process: String? = null,
)

// 仅在本机比较单调时钟来源；同进程重建 runtime 不影响退避，进程退出后失效。
private val flowClockProcess = UUID.randomUUID().toString()

/** 与暂停意图一起保存换发的 token；进程重启、恢复、主动丢弃均须找到同一次尝试。 */
internal class FlowAttempts(
    private val control: FlowControlStore? = null,
    private val process: String = flowClockProcess,
    private val boot: () -> Int? = { null },
) {
    private var entries = control?.attempts().orEmpty()
        set(value) {
            control?.saveAttempts(value)
            field = value
        }

    @Synchronized
    fun current(pid: String, id: Long): String = entries[id]?.takeIf { it.pairingId == pid }?.token ?: leaseTokenFor(id)

    suspend fun ready(pid: String, id: Long, clock: () -> Long): String {
        val attempt = synchronized(this) { entries[id] }
        if (attempt != null && attempt.pairingId == pid && attempt.retryAt != null &&
            (attempt.process == process || (attempt.boot != null && attempt.boot == boot()))
        ) {
            delay((attempt.retryAt - clock()).coerceAtLeast(0))
        }
        return current(pid, id)
    }

    @Synchronized
    fun failed(tuple: FlowTupleRef, deadline: Long?) {
        if (current(tuple.pairingId, tuple.queueSequence) != tuple.leaseToken) return
        val next = FlowAttempt(tuple.pairingId, UUID.randomUUID().toString(), deadline, boot(), process)
        entries = entries.filterValues { it.pairingId == tuple.pairingId } + (tuple.queueSequence to next)
    }

    @Synchronized
    fun clear(pid: String, id: Long, token: String) {
        if (token != leaseTokenFor(id) && current(pid, id) == token) entries = entries - id
    }
}
