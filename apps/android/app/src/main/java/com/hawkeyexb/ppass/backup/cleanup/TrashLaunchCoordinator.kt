// #2478：进程级系统回收站启动协调器与 MainActivity 宿主级独立注册键绑定。
//
// 核心不变量（INV-2478-4）：
// 1) 批次身份、待结算状态与迟到丢弃策略完全解耦于 Activity 与页面 Composable 生命周期；
// 2) 每次在途批次分配全局唯一真实注册键 `"ppass_trash_$batchAttemptId"`，未排空前绝不复用；
// 3) 同一时刻最多 1 个活跃等待批次；等待超时标为 TIMED_OUT_DRAINING 并保留旧键隔离迟到结果；
// 4) Activity 配置变更重建后，新宿主在恢复现有 ActivityResultRegistry 后对未排空旧键执行
//    重挂恢复归属（IN_FLIGHT）或仅丢弃（TIMED_OUT_DRAINING / 终结策略），两路均严禁重发系统删除、
//    严禁旧回调清除或修改新批次预登记；
// 5) 调起 `perAttemptLauncher.launch` 前的同一同步交接点执行零新增持久 I/O 的最终终检。
package com.hawkeyexb.ppass.backup.cleanup

import android.app.Activity
import androidx.activity.result.ActivityResultRegistry
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.contract.ActivityResultContracts
import java.util.UUID
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** 系统回收站单批等待结果的默认超时时间（超时后转入 TIMED_OUT_DRAINING 隔离迟到回调）。 */
internal const val DEFAULT_TRASH_RESULT_TIMEOUT_MS: Long = 120_000L

/** 注册键统一前缀（与决策文档一致：`"ppass_trash_$batchAttemptId"`）。 */
internal const val TRASH_REG_KEY_PREFIX: String = "ppass_trash_"

internal fun trashRegKeyFor(batchAttemptId: String): String = "$TRASH_REG_KEY_PREFIX$batchAttemptId"

/** 交接点零新增持久 I/O 同步终检失败原因。 */
internal enum class FinalHandoffFailure {
    CANCELLED,
    PAIRING_CHANGED,
    EVIDENCE_EXPIRED,
    PERMISSION_LOST,
    LOCAL_VERSION_CHANGED,
}

/** 一次系统回收站批次拉起的结果。 */
internal sealed interface TrashLaunchOutcome {
    /** 确属本批专属 `regKey` 收到 `Activity.RESULT_OK`。 */
    data object Approved : TrashLaunchOutcome

    /** 确属本批专属 `regKey` 收到非 `RESULT_OK`（用户点取消等）。 */
    data object Cancelled : TrashLaunchOutcome

    /** 等待超时：已标为 `TIMED_OUT_DRAINING` 并保留旧 `regKey` 隔离迟到结果。 */
    data object TimedOutDraining : TrashLaunchOutcome

    /** 交接点同步终检不通过：系统 `launch` 调用次数严格为 0，已清理本批预登记。 */
    data class AbortedBeforeLaunch(val reason: FinalHandoffFailure) : TrashLaunchOutcome

    /** 宿主缺失或系统 `launch` 同步抛错：系统提交未送达，已清理本批预登记。 */
    data class LaunchFailed(val cause: Throwable) : TrashLaunchOutcome
}

/** 一次按批独立注册的系统 launcher 句柄。 */
internal interface RegisteredTrashHandle<T> {
    fun launch(request: T)
    fun unregister()
}

/**
 * 挂在 `MainActivity` 上的宿主抽象：包装 `ActivityResultRegistry.register(key, StartIntentSenderForResult, ...)`。
 * 泛型参数 [T] 在生产环境为 [IntentSenderRequest]，JVM 单测可用轻量替身避免依赖系统弹窗。
 */
internal interface TrashActivityResultHost<T> {
    fun register(
        key: String,
        onResult: (resultCode: Int) -> Unit,
    ): RegisteredTrashHandle<T>
}

/** 生产 `MainActivity` 宿主实现：直接对接 `ComponentActivity.activityResultRegistry`。 */
internal class ActivityResultRegistryTrashHost(
    private val registry: ActivityResultRegistry,
) : TrashActivityResultHost<android.content.IntentSender> {
    override fun register(
        key: String,
        onResult: (resultCode: Int) -> Unit,
    ): RegisteredTrashHandle<android.content.IntentSender> {
        val launcher = registry.register(
            key,
            ActivityResultContracts.StartIntentSenderForResult(),
        ) { result ->
            onResult(result.resultCode)
        }
        return object : RegisteredTrashHandle<android.content.IntentSender> {
            override fun launch(request: android.content.IntentSender) {
                launcher.launch(IntentSenderRequest.Builder(request).build())
            }

            override fun unregister() {
                launcher.unregister()
            }
        }
    }
}

/** 配置变更导致 `Activity` 重建时对仍在途批次（`IN_FLIGHT`）的收口策略。 */
internal enum class RecreateRecoveryPolicy {
    /** 策略 1（默认）：新宿主在恢复 registry 后按原键重挂并恢复该批归属结算，严禁重发系统删除。 */
    REATTACH_IN_FLIGHT,

    /** 策略 2：显式将该批终结为未知、释放等待锁，但仍按原键注册仅用于丢弃迟到结果的空处理者。 */
    TERMINATE_AND_DRAIN,
}

/**
 * 进程级回收站启动协调器（生命周期独立于任何 Activity / Composable 实例）。
 */
internal class TrashLaunchCoordinator<T>(
    private val mainDispatcher: CoroutineDispatcher = Dispatchers.Main.immediate,
    private val recreatePolicy: RecreateRecoveryPolicy = RecreateRecoveryPolicy.REATTACH_IN_FLIGHT,
    private val idGenerator: () -> String = defaultAttemptIdGenerator(),
    private val onDrainedLateResult: (regKey: String, resultCode: Int) -> Unit = { _, _ -> },
    /** 仅单测用于确定性注入 `onKeyResult` 出锁后、完成 `deferred` 前的竞态窗口；生产默认空操作。 */
    private val beforeCompleteDeferredForTest: () -> Unit = {},
) {
    private enum class AttemptState {
        IN_FLIGHT,
        /** 已收到 RESULT_OK 并注销系统注册键，正在执行步骤 5 探针 + SYSTEM_CONFIRMED 翻态 + 账本落账；结案前绝不允许并发覆盖槽位。 */
        SETTLING,
        TIMED_OUT_DRAINING,
    }

    private data class TrackedAttempt<T>(
        val batchAttemptId: String,
        val regKey: String,
        var state: AttemptState,
        var deferred: CompletableDeferred<TrashLaunchOutcome>?,
        var handle: RegisteredTrashHandle<T>?,
    )

    private val lock = Any()
    private var currentHost: TrashActivityResultHost<T>? = null
    private val trackedByKey = LinkedHashMap<String, TrackedAttempt<T>>()

    fun nextBatchAttemptId(): String = idGenerator()

    fun activeInFlightAttemptId(): String? = synchronized(lock) {
        trackedByKey.values.firstOrNull {
            it.state == AttemptState.IN_FLIGHT || it.state == AttemptState.SETTLING
        }?.batchAttemptId
    }

    fun drainingRegKeysSnapshot(): Set<String> = synchronized(lock) {
        trackedByKey.values
            .filter { it.state == AttemptState.TIMED_OUT_DRAINING }
            .mapTo(LinkedHashSet()) { it.regKey }
    }

    fun isAttemptInFlight(batchAttemptId: String): Boolean = synchronized(lock) {
        trackedByKey.values.any {
            it.batchAttemptId == batchAttemptId &&
                (it.state == AttemptState.IN_FLIGHT || it.state == AttemptState.SETTLING)
        }
    }

    /**
     * 步骤 5（探针 + `SYSTEM_CONFIRMED` 翻态 + 账本落账或失败收口）结束后由执行器在 `finally` 调用，
     * 释放 `SETTLING` 跟踪槽，允许下一批次启动。
     */
    fun finishSettlement(batchAttemptId: String) {
        val regKey = trashRegKeyFor(batchAttemptId)
        val removedHandle = synchronized(lock) {
            val current = trackedByKey[regKey]
            if (current != null &&
                current.batchAttemptId == batchAttemptId &&
                current.state == AttemptState.SETTLING
            ) {
                trackedByKey.remove(regKey)
                current.handle.also { current.handle = null }
            } else {
                null
            }
        }
        removedHandle?.let { runCatching { it.unregister() } }
    }

    /**
     * 在 `MainActivity.onCreate`（`super.onCreate` 恢复 `activityResultRegistry` 之后）调用：
     * - 对 `TIMED_OUT_DRAINING` 旧键一律按原键注册仅用于丢弃迟到结果的空处理者；
     * - 对 `IN_FLIGHT` 旧键按 [recreatePolicy] 重挂恢复归属或显式终结为未知并保留丢弃键；
     * - 两条路径均**严禁重发任何 `launch`**。
     */
    fun attachHost(host: TrashActivityResultHost<T>) {
        val toRegister: List<Pair<String, CompletableDeferred<TrashLaunchOutcome>?>> = synchronized(lock) {
            currentHost = host
            val list = ArrayList<Pair<String, CompletableDeferred<TrashLaunchOutcome>?>>(trackedByKey.size)
            for (attempt in trackedByKey.values) {
                if (attempt.state == AttemptState.SETTLING) {
                    // 已收到 RESULT_OK 正在步骤 5 落账收尾：无需也不得再注册系统 launcher。
                    continue
                }
                attempt.handle = null
                var toTerminate: CompletableDeferred<TrashLaunchOutcome>? = null
                if (attempt.state == AttemptState.IN_FLIGHT &&
                    recreatePolicy == RecreateRecoveryPolicy.TERMINATE_AND_DRAIN
                ) {
                    attempt.state = AttemptState.TIMED_OUT_DRAINING
                    toTerminate = attempt.deferred
                    attempt.deferred = null
                }
                list += attempt.regKey to toTerminate
            }
            list
        }
        // 先解除策略 2 下的等待锁，再按原键注册监听（注意 register 可能同步派发 pendingResults）。
        for ((_, deferred) in toRegister) {
            deferred?.complete(TrashLaunchOutcome.TimedOutDraining)
        }
        for ((regKey, _) in toRegister) {
            val handle = host.register(regKey) { resultCode ->
                onKeyResult(regKey, resultCode)
            }
            val stillTracked = synchronized(lock) {
                val entry = trackedByKey[regKey]
                if (entry != null && currentHost === host) {
                    entry.handle = handle
                    true
                } else {
                    false
                }
            }
            if (!stillTracked) {
                runCatching { handle.unregister() }
            }
        }
    }

    /**
     * 在 `MainActivity.onDestroy` 调用：解绑旧宿主本地回调句柄，绝不取消正在途中的批次等待，
     * 也绝不伪造结果或重发系统请求。
     */
    fun detachHost(host: TrashActivityResultHost<T>) {
        val handlesToUnregister: List<RegisteredTrashHandle<T>> = synchronized(lock) {
            if (currentHost !== host) return
            currentHost = null
            val handles = ArrayList<RegisteredTrashHandle<T>>(trackedByKey.size)
            for (attempt in trackedByKey.values) {
                attempt.handle?.let { handles += it }
                attempt.handle = null
            }
            handles
        }
        for (h in handlesToUnregister) {
            runCatching { h.unregister() }
        }
    }

    /**
     * 步骤 4 统一交接门：
     * 1. 分配/验证独立 `regKey = "ppass_trash_$batchAttemptId"`，未排空前绝不复用；
     * 2. 在主线程同一同步交接点执行零新增持久 I/O 的 [finalHandoffCheck]；
     * 3. 通过后立即注册 `regKey` 并同步调用 `handle.launch(request)`；
     * 4. 若终检失败或 `launch` 同步抛错，调用 [onBeforeLaunchAborted] 仅清理本批预登记，系统提交 = 0；
     * 5. 等待确属本 `regKey` 的系统结果；超时则转 `TIMED_OUT_DRAINING` 保留旧键隔离迟到结果。
     */
    suspend fun launchAndAwait(
        batchAttemptId: String,
        request: T,
        finalHandoffCheck: () -> FinalHandoffFailure?,
        onBeforeLaunchAborted: suspend () -> Unit,
        awaitTimeoutMs: Long = DEFAULT_TRASH_RESULT_TIMEOUT_MS,
    ): TrashLaunchOutcome {
        val regKey = trashRegKeyFor(batchAttemptId)
        val deferred = CompletableDeferred<TrashLaunchOutcome>()

        val launchAbort: TrashLaunchOutcome? = try {
            withContext(mainDispatcher) {
                val host = synchronized(lock) {
                    if (trackedByKey.containsKey(regKey)) {
                        return@synchronized LaunchSetup.Error(
                            IllegalStateException("duplicate regKey $regKey is still active or draining"),
                        )
                    }
                    if (trackedByKey.values.any {
                            it.state == AttemptState.IN_FLIGHT || it.state == AttemptState.SETTLING
                        }
                    ) {
                        return@synchronized LaunchSetup.Error(
                            IllegalStateException("another trash batch is already in flight or settling"),
                        )
                    }
                    val h = currentHost
                        ?: return@synchronized LaunchSetup.Error(
                            IllegalStateException("no active MainActivity host attached for trash launch"),
                        )
                    LaunchSetup.Ready(h)
                }

                when (host) {
                    is LaunchSetup.Error -> TrashLaunchOutcome.LaunchFailed(host.cause)
                    is LaunchSetup.Ready -> {
                        // 同一交接点、零新增持久 I/O 同步终检：任一失配立刻拦截，系统提交 = 0。
                        val handoffFailure = try {
                            finalHandoffCheck()
                        } catch (t: Throwable) {
                            return@withContext TrashLaunchOutcome.LaunchFailed(t)
                        }
                        if (handoffFailure != null) {
                            return@withContext TrashLaunchOutcome.AbortedBeforeLaunch(handoffFailure)
                        }

                        val attempt = TrackedAttempt<T>(
                            batchAttemptId = batchAttemptId,
                            regKey = regKey,
                            state = AttemptState.IN_FLIGHT,
                            deferred = deferred,
                            handle = null,
                        )
                        synchronized(lock) {
                            trackedByKey[regKey] = attempt
                        }

                        val handle = try {
                            host.host.register(regKey) { resultCode ->
                                onKeyResult(regKey, resultCode)
                            }
                        } catch (t: Throwable) {
                            synchronized(lock) { trackedByKey.remove(regKey) }
                            return@withContext TrashLaunchOutcome.LaunchFailed(t)
                        }

                        val stillPresent = synchronized(lock) {
                            val current = trackedByKey[regKey]
                            if (current === attempt) {
                                current.handle = handle
                                true
                            } else {
                                false
                            }
                        }
                        if (!stillPresent) {
                            runCatching { handle.unregister() }
                            return@withContext null
                        }

                        try {
                            handle.launch(request)
                            null
                        } catch (t: Throwable) {
                            synchronized(lock) {
                                if (trackedByKey[regKey] === attempt) {
                                    trackedByKey.remove(regKey)
                                }
                            }
                            runCatching { handle.unregister() }
                            TrashLaunchOutcome.LaunchFailed(t)
                        }
                    }
                }
            }
        } catch (cancelled: CancellationException) {
            cleanupOnCallerCancellation(regKey, batchAttemptId)
            throw cancelled
        }

        if (launchAbort != null) {
            withContext(NonCancellable) {
                runCatching { onBeforeLaunchAborted() }
            }
            return launchAbort
        }

        val outcome = try {
            withTimeoutOrNull(awaitTimeoutMs) {
                deferred.await()
            }
        } catch (cancelled: CancellationException) {
            // 外层调用方协程取消（TimeoutCancellationException 已被 withTimeoutOrNull 吞掉返 null）：
            // IN_FLIGHT 转为 TIMED_OUT_DRAINING 防止后续 RESULT_OK 造出孤儿 SETTLING；
            // 已转 SETTLING 则直接移出 trackedByKey，防止无人执行 finishSettlement 造成永久死锁。
            cleanupOnCallerCancellation(regKey, batchAttemptId)
            throw cancelled
        }
        if (outcome != null) {
            return outcome
        }

        // 等待超时：在锁内与 onKeyResult 原子仲裁，严禁遗留无人结算的 SETTLING 死锁。
        return synchronized(lock) {
            val current = trackedByKey[regKey]
            when {
                current != null && current.batchAttemptId == batchAttemptId -> when (current.state) {
                    AttemptState.SETTLING -> {
                        // onKeyResult 已先将本批翻为 SETTLING（仅尚未完成 deferred）：返回 Approved，
                        // 让 CleanupTrash 正常执行步骤 5 并在 finally 调 finishSettlement。
                        TrashLaunchOutcome.Approved
                    }
                    AttemptState.IN_FLIGHT -> {
                        // 真正超时：标为 TIMED_OUT_DRAINING，保留 regKey 隔离迟到回调（绝不注销、绝不复用该键）。
                        current.state = AttemptState.TIMED_OUT_DRAINING
                        current.deferred = null
                        TrashLaunchOutcome.TimedOutDraining
                    }
                    AttemptState.TIMED_OUT_DRAINING -> {
                        current.deferred = null
                        TrashLaunchOutcome.TimedOutDraining
                    }
                }
                deferred.isCompleted && !deferred.isCancelled -> {
                    @OptIn(ExperimentalCoroutinesApi::class)
                    deferred.getCompleted()
                }
                else -> TrashLaunchOutcome.TimedOutDraining
            }
        }
    }

    private fun cleanupOnCallerCancellation(regKey: String, batchAttemptId: String) {
        synchronized(lock) {
            val current = trackedByKey[regKey] ?: return
            if (current.batchAttemptId != batchAttemptId) return
            when (current.state) {
                AttemptState.IN_FLIGHT -> {
                    current.state = AttemptState.TIMED_OUT_DRAINING
                    current.deferred = null
                }
                AttemptState.SETTLING -> {
                    trackedByKey.remove(regKey)
                    current.deferred = null
                }
                AttemptState.TIMED_OUT_DRAINING -> {
                    current.deferred = null
                }
            }
        }
    }

    private fun onKeyResult(regKey: String, resultCode: Int) {
        var handleToUnregister: RegisteredTrashHandle<T>? = null
        var deferredToComplete: CompletableDeferred<TrashLaunchOutcome>? = null
        var outcomeToComplete: TrashLaunchOutcome? = null
        var drainedLate = false

        synchronized(lock) {
            val current = trackedByKey[regKey] ?: return
            handleToUnregister = current.handle
            current.handle = null
            when (current.state) {
                AttemptState.IN_FLIGHT -> {
                    deferredToComplete = current.deferred
                    current.deferred = null
                    if (resultCode == Activity.RESULT_OK) {
                        // 保持 SETTLING 跟踪直到步骤 5（探针 + SYSTEM_CONFIRMED + 落账）结案调用 finishSettlement，
                        // 杜绝结果回调与账本提交之间的窗口被新批次并发覆盖槽位。
                        current.state = AttemptState.SETTLING
                        outcomeToComplete = TrashLaunchOutcome.Approved
                    } else {
                        trackedByKey.remove(regKey)
                        outcomeToComplete = TrashLaunchOutcome.Cancelled
                    }
                }
                AttemptState.TIMED_OUT_DRAINING -> {
                    trackedByKey.remove(regKey)
                    drainedLate = true
                }
                AttemptState.SETTLING -> {
                    // 已经排空并处于落账阶段，忽略任何重复回调。
                    return
                }
            }
        }

        handleToUnregister?.let { runCatching { it.unregister() } }
        if (drainedLate) {
            // 迟到旧回调：仅排空注销旧键，绝不结算到任何新批次、绝不碰任何新批次预登记。
            onDrainedLateResult(regKey, resultCode)
        } else {
            val out = outcomeToComplete
            if (out != null) {
                beforeCompleteDeferredForTest()
                deferredToComplete?.complete(out)
            }
        }
    }

    private sealed interface LaunchSetup<T> {
        data class Ready<T>(val host: TrashActivityResultHost<T>) : LaunchSetup<T>
        data class Error<T>(val cause: Throwable) : LaunchSetup<T>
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
