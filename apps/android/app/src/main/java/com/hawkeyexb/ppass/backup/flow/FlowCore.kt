// Core Flow types and ports (pure Kotlin, JVM-testable without Android APIs).
package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.backup.order.MediaDetails
import com.hawkeyexb.ppass.proto.OutdatedSide
import kotlinx.serialization.Serializable

/** 配对 id（授权凭证的版本号，不是设备身份）。 */
@Serializable
data class PairingId(val value: String) {
    companion object {
        val INITIAL = PairingId("")
    }
}

/** 使用 `date_modified` 与 `size` 作为版本：不含 `generation_modified`（移动相册会使其自增而内容未变）。 */
internal fun sourceVersionOf(dateModified: Long, size: Long): String = "$dateModified:$size"

/** 桌面返回的完成凭据。 */
data class CompletionReceipt(
    val queueSequence: Long,
    val receiptId: String,
    val pairingId: PairingId = PairingId.INITIAL,
    val contentHash: String? = null,
    val leaseToken: String = "",
)

internal fun leaseTokenFor(orderId: Long): String = "lease-$orderId"

object AuditKinds {
    const val ROUND_FINISHED = "flow.round.finished"
    const val ROUND_CONTROLLED = "flow.round.controlled"
    const val ITEM_CONFIRMED = "flow.item.confirmed"
    const val ITEM_ATTENTION = "flow.item.attention"
    const val ITEM_SOURCE_MISSING = "flow.item.source_missing"
    const val RECONCILIATION_RESOLVED = "flow.reconciliation.resolved"
}

/**
 * 触发原因（仅控制是否在场检查与是否对账；枚举名持久化于 WorkManager input data，不可改名）。
 */
enum class TriggerReason(val userPresent: Boolean = false, val reconcile: Boolean = false) {
    MEDIA_CHANGE,
    PROCESS_START,
    NETWORK_CHANGE,
    UNREACHABLE_PROBE,
    CONSTRAINTS_MET,
    PERIODIC(reconcile = true),
    APP_FOREGROUND(userPresent = true, reconcile = true),
    SCOPE_ADDED(userPresent = true, reconcile = true),
    PAIRING_REPAIRED(userPresent = true, reconcile = true),
    USER_CONTINUE(userPresent = true, reconcile = true),
    RETRY_FAILED(userPresent = true, reconcile = true),
    PICKED_ADDED(userPresent = true),
    RESTORE_SKIPPED(userPresent = true, reconcile = true),
    MANUAL(userPresent = true),
    FOREGROUND_MEDIA_CHANGE(userPresent = true),
    DESKTOP_REACHABLE(userPresent = true),
    BUDGET_RESET(reconcile = true),
    RESUME_SENTINEL,
}

/** 全局等待原因（枚举名持久化于磁盘，不可改名）。 */
enum class WaitReason {
    NOT_PAIRED,
    DISABLED,
    WIFI,
    BATTERY,
    FGS_BLOCKED,
    DESKTOP_UNREACHABLE,
    DESKTOP_STORAGE_FULL,
    DESKTOP_LIBRARY_UNAVAILABLE,
    DESKTOP_STORAGE_ERROR,
    UNEXPECTED_ERROR,
    DESKTOP_INTERNAL,
    PHONE_OUTDATED,
    DESKTOP_OUTDATED,
    SOURCE_UNAVAILABLE,
}

fun waitReasonOf(side: OutdatedSide): WaitReason = when (side) {
    OutdatedSide.PHONE -> WaitReason.PHONE_OUTDATED
    OutdatedSide.DESKTOP -> WaitReason.DESKTOP_OUTDATED
}

fun waitReasonOf(kind: PeerFailureKind): WaitReason = when (kind) {
    PeerFailureKind.STORAGE_FULL -> WaitReason.DESKTOP_STORAGE_FULL
    PeerFailureKind.LIBRARY_UNAVAILABLE -> WaitReason.DESKTOP_LIBRARY_UNAVAILABLE
    PeerFailureKind.STORAGE_ERROR -> WaitReason.DESKTOP_STORAGE_ERROR
    PeerFailureKind.DESKTOP_INTERNAL -> WaitReason.DESKTOP_INTERNAL
}

fun waitReasonOf(health: DesktopHealth?): WaitReason? = when {
    health == null -> null
    // 盘满时 daemon 探针同样返回 libraryWritable=false，需结合 criticallyLow 区分空间不足。
    !health.libraryWritable && health.criticallyLow -> WaitReason.DESKTOP_STORAGE_FULL
    !health.libraryWritable -> WaitReason.DESKTOP_LIBRARY_UNAVAILABLE
    !health.indexOk -> WaitReason.DESKTOP_STORAGE_ERROR
    else -> null
}

data class Conditions(
    val paired: Boolean = true,
    val autoBackupEnabled: Boolean = true,
    val wifiOnly: Boolean = false,
    val onUnmetered: Boolean = true,
    val batteryLow: Boolean = false,
)

fun waitReasonOf(conditions: Conditions, userPresent: Boolean): WaitReason? = when {
    !conditions.paired -> WaitReason.NOT_PAIRED
    !userPresent && !conditions.autoBackupEnabled -> WaitReason.DISABLED
    conditions.wifiOnly && !conditions.onUnmetered -> WaitReason.WIFI
    !userPresent && conditions.batteryLow -> WaitReason.BATTERY
    else -> null
}

internal const val RULE_CACHE_NEVER_MS = Long.MIN_VALUE

/** 显式判断哨兵 [RULE_CACHE_NEVER_MS]，避免 `now - Long.MIN_VALUE` 补码溢出恒假。 */
internal fun ruleCacheDue(nowMs: Long, cachedAtMs: Long): Boolean =
    cachedAtMs == RULE_CACHE_NEVER_MS || nowMs - cachedAtMs > 1_000L

data class DeliveryRequest(
    val orderId: Long,
    val pairingId: PairingId,
    val contentHash: String,
    val details: MediaDetails,
    val source: String = com.hawkeyexb.ppass.proto.FLOW_SOURCE_AUTO,
) {
    val leaseToken: String get() = leaseTokenFor(orderId)
}

/**
 * 一次传输的结局分类（契约 §5）：
 * - [SourceMissing]：原图消失或中断期间被编辑（hash 变化）——记「源已删」，不计失败。
 * - [ItemFailure]：单张读取失败或桌面拒收——立即重试 1 次，仍失败记 FAILED 并计次数。
 * - [PathFailure]：路走不通（不可达、握手失败、断网、无新字节超时等）——order 保持「传输中」可续传，退出循环，不计次数。
 * - [PeerFailure]：桌面自身问题（`storage_full` / `library_unavailable` / `storage_failed`）——退出循环，不计次数。
 */
sealed interface DeliveryOutcome {
    data class Confirmed(val receipt: CompletionReceipt) : DeliveryOutcome
    data object SourceMissing : DeliveryOutcome
    data class ItemFailure(val reason: String) : DeliveryOutcome
    data class PathFailure(val reason: String) : DeliveryOutcome
    data class PeerFailure(val kind: PeerFailureKind, val code: String) : DeliveryOutcome
    data object PairingLost : DeliveryOutcome
    /** 版本不兼容——退出循环，不计次数，不动配对。 */
    data class NeedsUpdate(val side: OutdatedSide) : DeliveryOutcome
}

/**
 * 传输端口：取消时必须停掉原生传输并有限等待发送 `flow.suspend` 保留半截；仅 [discardPartial] 发 `flow.cancel_tuple`。
 */
interface ItemDelivery {
    suspend fun <T> session(block: suspend () -> T): T = block()

    suspend fun deliver(request: DeliveryRequest, onProgress: (bytesSent: Long) -> Unit): DeliveryOutcome

    suspend fun discardPartial(orderId: Long, pairingId: PairingId)
}

sealed interface ProbeResult {
    data class Reachable(
        val health: DesktopHealth? = null,
        val capabilities: Set<String> = emptySet(),
    ) : ProbeResult
    data object Unreachable : ProbeResult
    data object PairingLost : ProbeResult
    data class NeedsUpdate(val side: OutdatedSide) : ProbeResult
}

fun interface DesktopProbe {
    suspend fun probe(): ProbeResult
}

sealed interface SupersedeOutcome {
    data object Replaced : SupersedeOutcome
    data class Refused(val reason: String) : SupersedeOutcome
}

fun interface SupersedeClient {
    suspend fun supersede(pid: PairingId, oldHash: String, newHash: String, provider: String): SupersedeOutcome
}

fun interface RemotePresence {
    suspend fun missing(hashes: List<String>): Set<String>
}

class SourceMissingException(cause: Throwable? = null) : Exception(cause)

/** FGS + PARTIAL_WAKE_LOCK 租约端口；每轮只申请一次，取消或超时仅调用 [release]。 */
interface ForegroundLease {
    suspend fun acquire(): Boolean
    fun isHeld(): Boolean
    fun renew()
    fun update(status: LoopStatus)
    fun release()
}

/** 「仅 Wi‑Fi」下的进程网络选路端口；绑定失败时必须返回 false，严禁退回计流量的默认网络。 */
interface NetworkRoute {
    suspend fun ensure(): Boolean

    companion object {
        val Default: NetworkRoute = object : NetworkRoute {
            override suspend fun ensure() = true
        }
    }
}

interface WakeScheduler {
    fun scheduleUnreachableProbes()
    fun cancelUnreachableProbes()
    fun scheduleWhenConditionsMet(reason: WaitReason)

    fun scheduleBudgetResetWake(delayMs: Long) = Unit
    fun cancelBudgetResetWake() = Unit
    fun armResumeSentinel(delayMs: Long) = Unit
    fun cancelResumeSentinel() = Unit
}

enum class FgsBlockReason { BUDGET_EXHAUSTED, START_REFUSED }

enum class FgsStall {
    LOST,
    NOT_GRANTED,
}

/**
 * 登记哪种唤醒的不变式：队列未传完 ⇒ 至少登记一个会触发的唤醒，例外只有需用户动作的 [AwaitsUser]。
 * 等待中由 [wakePlanOf] 按等待原因穷举；在传时为 [ResumeSentinel]（防进程半途被杀后失去后续触发）。
 */
sealed interface WakePlan {
    data object AwaitsUser : WakePlan
    data class WhenConditionsMet(val reason: WaitReason) : WakePlan
    data object RetryProbes : WakePlan
    data class BudgetReset(val delayMs: Long) : WakePlan
    data class ResumeSentinel(val delayMs: Long) : WakePlan
}

const val RESUME_SENTINEL_DELAY_MS = 10 * 60 * 1000L
const val RESUME_SENTINEL_MAX_STRIKES = 3

/** 等待原因到唤醒策略的穷举映射。 */
internal fun wakePlanOf(reason: WaitReason, fgsBlocked: () -> WakePlan): WakePlan = when (reason) {
    WaitReason.NOT_PAIRED, WaitReason.DISABLED -> WakePlan.AwaitsUser
    WaitReason.WIFI, WaitReason.BATTERY -> WakePlan.WhenConditionsMet(reason)
    WaitReason.FGS_BLOCKED -> fgsBlocked()
    WaitReason.DESKTOP_UNREACHABLE -> WakePlan.RetryProbes
    WaitReason.DESKTOP_STORAGE_FULL,
    WaitReason.DESKTOP_LIBRARY_UNAVAILABLE,
    WaitReason.DESKTOP_STORAGE_ERROR,
    WaitReason.DESKTOP_INTERNAL,
    -> WakePlan.RetryProbes
    WaitReason.UNEXPECTED_ERROR -> WakePlan.RetryProbes
    WaitReason.PHONE_OUTDATED -> WakePlan.AwaitsUser
    WaitReason.DESKTOP_OUTDATED -> WakePlan.RetryProbes
    WaitReason.SOURCE_UNAVAILABLE -> WakePlan.AwaitsUser
}

internal fun shouldHealSourceUnavailable(
    waitReason: WaitReason?,
    sourcesReadable: Boolean,
): Boolean = waitReason == WaitReason.SOURCE_UNAVAILABLE && sourcesReadable

internal fun fgsBlockedWakePlan(
    stall: FgsStall,
    facts: FgsBudgetFacts,
    now: BootInstant?,
    lastForegroundAt: BootInstant? = null,
): WakePlan = when (stall) {
    FgsStall.LOST -> WakePlan.BudgetReset(foregroundLostWakeDelayMs(facts.lastGrantAt, now))
    FgsStall.NOT_GRANTED -> {
        val wakeAt = fgsBudgetDecision(facts, now, lastForegroundAt)?.takeIf { it.skip }?.wakeAtElapsedMs
        if (wakeAt != null && now != null) WakePlan.BudgetReset((wakeAt - now.elapsedMs).coerceAtLeast(0L)) else WakePlan.RetryProbes
    }
}

/** 系统时钟时刻：同一次开机内 (`bootCount` 一致) 的 `elapsedMs` 才可相减比较。 */
data class BootInstant(val bootCount: Int, val elapsedMs: Long)

data class FgsBudgetFacts(
    val lastGrantAt: BootInstant? = null,
    val exhaustedRefusalAt: BootInstant? = null,
)

/** AOSP `ActiveServices` 24h dataSync 额度复位窗口与安全余量。 */
internal const val FGS_BUDGET_RESET_WINDOW_MS = 24 * 60 * 60 * 1000L
internal const val FGS_BUDGET_RESET_MARGIN_MS = 60_000L

internal data class FgsBudgetDecision(val skip: Boolean, val why: String, val wakeAtElapsedMs: Long? = null)

/** 仅同次开机、明确收到系统 "Time limit" 拒绝、未回过前台且仍在 24h 窗口内时跳过后台申请。 */
internal fun fgsBudgetDecision(facts: FgsBudgetFacts, now: BootInstant?, lastForegroundAt: BootInstant? = null): FgsBudgetDecision? {
    val refusal = facts.exhaustedRefusalAt ?: return null
    fun request(why: String) = FgsBudgetDecision(skip = false, why = why)
    if (now == null) return request("system clock (BOOT_COUNT) unavailable")
    val grant = facts.lastGrantAt ?: return request("start of the system window unknown (no successful start on record)")
    if (refusal.bootCount != now.bootCount || grant.bootCount != now.bootCount) return request("device rebooted since")
    if (refusal.elapsedMs < grant.elapsedMs || now.elapsedMs < refusal.elapsedMs) return request("inconsistent timestamps")
    if (lastForegroundAt != null && lastForegroundAt.bootCount == now.bootCount && lastForegroundAt.elapsedMs >= refusal.elapsedMs) {
        return request("app came to the foreground since")
    }
    val resetAt = grant.elapsedMs + FGS_BUDGET_RESET_WINDOW_MS - FGS_BUDGET_RESET_MARGIN_MS
    if (now.elapsedMs >= resetAt) return request("past the system reset point (last successful start + 24h)")
    return FgsBudgetDecision(
        wakeAtElapsedMs = grant.elapsedMs + FGS_BUDGET_RESET_WINDOW_MS + FGS_BUDGET_RESET_MARGIN_MS,
        skip = true,
        why = "dataSync budget exhausted (system refused with 'Time limit' ${(now.elapsedMs - refusal.elapsedMs) / 1000}s ago), " +
            "app not in the foreground since; system resets in ${(resetAt - now.elapsedMs) / 60_000}min",
    )
}

internal fun fgsBudgetSkipReason(facts: FgsBudgetFacts, now: BootInstant?, lastForegroundAt: BootInstant? = null): String? =
    fgsBudgetDecision(facts, now, lastForegroundAt)?.takeIf { it.skip }?.why

internal const val FGS_LOST_FALLBACK_WAKE_MS = FGS_BUDGET_RESET_WINDOW_MS + FGS_BUDGET_RESET_MARGIN_MS

internal fun foregroundLostWakeDelayMs(lastGrantAt: BootInstant?, now: BootInstant?): Long {
    if (now == null || lastGrantAt == null) return FGS_LOST_FALLBACK_WAKE_MS
    if (lastGrantAt.bootCount != now.bootCount || lastGrantAt.elapsedMs > now.elapsedMs) return FGS_LOST_FALLBACK_WAKE_MS
    return (lastGrantAt.elapsedMs + FGS_BUDGET_RESET_WINDOW_MS + FGS_BUDGET_RESET_MARGIN_MS - now.elapsedMs).coerceAtLeast(0L)
}

/** 暂停标志、等待原因及调度保护状态的持久化端口。 */
interface FlowControl {
    fun paused(): Boolean
    fun setPaused(paused: Boolean)
    fun waitReason(): WaitReason? = null
    fun setWaitReason(reason: WaitReason?) = Unit
    fun fgsBlock(): FgsBlockReason?
    fun recordFgsBlock(reason: FgsBlockReason)
    fun clearFgsBlock()
    fun fgsBudgetFacts(): FgsBudgetFacts = FgsBudgetFacts()
    fun recordFgsGrant(at: BootInstant?) = Unit
    fun recordBudgetRefusal(at: BootInstant?) = Unit
    fun clearBudgetRefusal(): Boolean = false
    fun retryLadderSpent(): Boolean
    fun setRetryLadderSpent(spent: Boolean)
    fun resumeStrikes(): Int
    fun setResumeStrikes(strikes: Int)
    fun missingSourceAckAt(): Long
    fun setMissingSourceAckAt(atMs: Long)
}

/** 日志端口（核心逻辑不直接依赖 android.util.Log 以支持 JVM 单测）。 */
fun interface FlowLogger {
    fun log(message: String)
}

data class CurrentItem(
    val orderId: Long,
    val fileName: String,
    val bytesSent: Long,
    val totalBytes: Long,
)

enum class LoopPhase { IDLE, CHECKING, RUNNING }

data class LoopStatus(
    val phase: LoopPhase = LoopPhase.IDLE,
    val current: CurrentItem? = null,
    val waitReason: WaitReason? = null,
) {
    val running: Boolean get() = phase == LoopPhase.RUNNING
}

/** 「取消剩余 N 张」确认框弹出那一刻的待跳过目标快照。 */
class RemainingSnapshot internal constructor(
    val count: Int,
    val takenAtMs: Long,
    internal val targets: List<com.hawkeyexb.ppass.backup.order.SkipTarget>,
)
