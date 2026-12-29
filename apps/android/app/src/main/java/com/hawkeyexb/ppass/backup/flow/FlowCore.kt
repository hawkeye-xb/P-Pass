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

/** 由 order 行 id 生成的 `lease_token` 与 `queue_sequence` 标识（不改线协议字段形状）。 */
internal fun leaseTokenFor(orderId: Long): String = "lease-$orderId"

/** 长期审计事件类型（与对应 order 事务同库原子提交）。 */
object AuditKinds {
    /** 一轮持有 FGS 的传输段终态；`round_id` 即 `operation_id`，供桌面汇总逐张证据。 */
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
    /** 恢复传输：暂停期间只改了意图（范围/跳过名单），继续后现算待办故须对账。 */
    USER_CONTINUE(userPresent = true, reconcile = true),
    RETRY_FAILED(userPresent = true, reconcile = true),
    /** 用户在系统选择器新挑了几张；人在场（自动备份关着也传），不对账。 */
    PICKED_ADDED(userPresent = true),
    /** 「已跳过的照片 · 点击恢复」：移出跳过名单的照片在 G 以下，须对账扫出。 */
    RESTORE_SKIPPED(userPresent = true, reconcile = true),
    MANUAL(userPresent = true),
    /** 前台 MediaStore 变更：人在场、不查后台开关，保证打开 App 时照常备份。 */
    FOREGROUND_MEDIA_CHANGE(userPresent = true),
    /** 等待桌面不可达期间前台心跳连上桌面；只由前台心跳发出，人在场。 */
    DESKTOP_REACHABLE(userPresent = true),
    /** 额度耗尽后登记的复位点一次性唤醒；后台触发、带对账以续传未完照片。 */
    BUDGET_RESET(reconcile = true),
    /** 续传哨兵到点（进程半途被杀后拉起续传，或在传合并后延后哨兵）。 */
    RESUME_SENTINEL,
}

/** 全局等待原因（枚举名持久化于磁盘，不可改名）。 */
enum class WaitReason {
    NOT_PAIRED,
    DISABLED,
    WIFI,
    BATTERY,
    /** 后台 FGS 被拒或被系统收走：下一次触发照常重试，并按 [fgsBlockedWakePlan] 登记唤醒。 */
    FGS_BLOCKED,
    /** 桌面不可达：挂网络回调并排退避探测（[WakePlan.RetryProbes]）。 */
    DESKTOP_UNREACHABLE,
    /** 桌面磁盘存满（`storage_full`）。 */
    DESKTOP_STORAGE_FULL,
    /** 桌面照片库文件夹不存在或不可写（`library_unavailable`）。 */
    DESKTOP_LIBRARY_UNAVAILABLE,
    /** 桌面索引库等其他写失败（`storage_failed`）。 */
    DESKTOP_STORAGE_ERROR,
    /** 手机侧循环中途抛出未分类异常：按偶发处理、退避探测重试，用完不再加排。 */
    UNEXPECTED_ERROR,
    /** 桌面回 `internal`：对端内部错误，不计次数并周期重探。 */
    DESKTOP_INTERNAL,
    /** 桌面判定手机版本过旧：等待用户更新手机 App，不计失败、不动配对。 */
    PHONE_OUTDATED,
    /** 桌面版本过旧（自报或旧桌面应答缺 `ver`）：不计失败、不动配对并周期重探。 */
    DESKTOP_OUTDATED,
    /** 目录来源 SAF 授权失效（整个来源暂不可用）：不推进 G/S、不写 sourceMissing、不计单张失败，心跳不叫醒。 */
    SOURCE_UNAVAILABLE,
}

/** 版本不兼容转换为等待原因。 */
fun waitReasonOf(side: OutdatedSide): WaitReason = when (side) {
    OutdatedSide.PHONE -> WaitReason.PHONE_OUTDATED
    OutdatedSide.DESKTOP -> WaitReason.DESKTOP_OUTDATED
}

/** 对端失败转换为等待原因。 */
fun waitReasonOf(kind: PeerFailureKind): WaitReason = when (kind) {
    PeerFailureKind.STORAGE_FULL -> WaitReason.DESKTOP_STORAGE_FULL
    PeerFailureKind.LIBRARY_UNAVAILABLE -> WaitReason.DESKTOP_LIBRARY_UNAVAILABLE
    PeerFailureKind.STORAGE_ERROR -> WaitReason.DESKTOP_STORAGE_ERROR
    PeerFailureKind.DESKTOP_INTERNAL -> WaitReason.DESKTOP_INTERNAL
}

/** 探测桌面健康状态转换为等待原因；null 表示健康（低空间仅预警，不挡传输）。 */
fun waitReasonOf(health: DesktopHealth?): WaitReason? = when {
    health == null -> null
    // 盘满时 daemon 探针同样返回 libraryWritable=false，需结合 criticallyLow 区分空间不足。
    !health.libraryWritable && health.criticallyLow -> WaitReason.DESKTOP_STORAGE_FULL
    !health.libraryWritable -> WaitReason.DESKTOP_LIBRARY_UNAVAILABLE
    !health.indexOk -> WaitReason.DESKTOP_STORAGE_ERROR
    else -> null
}

/** 单次入口检查所需的条件事实（由 Android 层实时读取）。 */
data class Conditions(
    val paired: Boolean = true,
    val autoBackupEnabled: Boolean = true,
    val wifiOnly: Boolean = false,
    val onUnmetered: Boolean = true,
    val batteryLow: Boolean = false,
)

/** 纯入口条件检查（不含暂停闸与网络探测；FGS 受阻不是持久闸门，下次照常申请）。 */
fun waitReasonOf(conditions: Conditions, userPresent: Boolean): WaitReason? = when {
    !conditions.paired -> WaitReason.NOT_PAIRED
    !userPresent && !conditions.autoBackupEnabled -> WaitReason.DISABLED
    conditions.wifiOnly && !conditions.onUnmetered -> WaitReason.WIFI
    !userPresent && conditions.batteryLow -> WaitReason.BATTERY
    else -> null
}

/** 自动备份开关首次读取哨兵（不可直接参与 `now - cachedAt` 以防 64 位补码溢出）。 */
internal const val RULE_CACHE_NEVER_MS = Long.MIN_VALUE

/** 显式判断哨兵 [RULE_CACHE_NEVER_MS]，避免 `now - Long.MIN_VALUE` 补码溢出恒假。 */
internal fun ruleCacheDue(nowMs: Long, cachedAtMs: Long): Boolean =
    cachedAtMs == RULE_CACHE_NEVER_MS || nowMs - cachedAtMs > 1_000L

/** 单张传输请求（`queue_sequence = orderId`，`lease_token = leaseTokenFor(orderId)`）。 */
data class DeliveryRequest(
    val orderId: Long,
    val pairingId: PairingId,
    val contentHash: String,
    val details: MediaDetails,
    /** 来源标记：[com.hawkeyexb.ppass.proto.FLOW_SOURCE_AUTO] / `FLOW_SOURCE_PICKED`。 */
    val source: String = com.hawkeyexb.ppass.proto.FLOW_SOURCE_AUTO,
    val importId: Long = 0L,
    val revokeEpoch: Long = 0L,
) {
    val leaseToken: String get() = leaseTokenFor(orderId)
    internal val importHandle: ImportHandle get() = ImportHandle(contentHash, importId, revokeEpoch)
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
    data class ItemFailure(val reason: String, val permanent: Boolean = false) : DeliveryOutcome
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
    /** 持 FGS 期间整轮共用一条推送订阅，[block] 返回或取消时关闭。 */
    suspend fun <T> session(block: suspend () -> T): T = block()

    suspend fun deliver(request: DeliveryRequest, onProgress: (bytesSent: Long) -> Unit): DeliveryOutcome

    /** 通知桌面丢掉单张半截（`flow.cancel_tuple`：取消剩余 / 旧版本作废 / 移出范围），须有界等待且不抛出。 */
    suspend fun discardPartial(orderId: Long, pairingId: PairingId)
}

/** 桌面可达探测（`hello`，有超时），同时返回当前健康状况与能力集。 */
sealed interface ProbeResult {
    /** [capabilities]：hello 中宣告的桌面能力（如是否支持 `flow.supersede`）。 */
    data class Reachable(
        val health: DesktopHealth? = null,
        val capabilities: Set<String> = emptySet(),
    ) : ProbeResult
    data object Unreachable : ProbeResult
    data object PairingLost : ProbeResult
    /** 握手阶段发现版本不兼容——不申请 FGS、不发起传输。 */
    data class NeedsUpdate(val side: OutdatedSide) : ProbeResult
}

fun interface DesktopProbe {
    suspend fun probe(): ProbeResult
}

/** 桌面对「用原图替换旧副本」的响应。 */
sealed interface SupersedeOutcome {
    data object Replaced : SupersedeOutcome
    data class Refused(val reason: String) : SupersedeOutcome
}

/** 请求桌面将抹过地点的旧副本 [oldHash] 原地换为原图 [newHash]；不可达/超时时抛异常以待下轮重试。 */
fun interface SupersedeClient {
    suspend fun supersede(pid: PairingId, oldHash: String, newHash: String, provider: String): SupersedeOutcome
}

/** 对账接口：分页询问桌面缺少哪些 hash；不可达时抛异常。 */
fun interface RemotePresence {
    suspend fun missing(hashes: List<String>): Set<String>
}

/** MediaStore 条目已消失，重试无法恢复。 */
class SourceMissingException(cause: Throwable? = null) : Exception(cause)

/** FGS + PARTIAL_WAKE_LOCK 租约端口；每轮只申请一次，取消或超时仅调用 [release]。 */
interface ForegroundLease {
    suspend fun acquire(): Boolean
    /** 服务是否仍在前台（未被系统 onTimeout 收走）；每张传输前检查。 */
    fun isHeld(): Boolean
    /** 有进度时续期带超时的 wakelock，防止泄漏。 */
    fun renew()
    fun update(status: LoopStatus)
    fun release()
}

/** 「仅 Wi‑Fi」下的进程网络选路端口；绑定失败时必须返回 false，严禁退回计流量的默认网络。 */
interface NetworkRoute {
    /** 首次连桌面之前固定不计流量网络；返回 false 时引擎按等 Wi‑Fi 处理，绝不退回默认网。 */
    suspend fun ensure(): Boolean

    companion object {
        /** 测试与无需选路场景的默认实现：直接走默认网络。 */
        val Default: NetworkRoute = object : NetworkRoute {
            override suspend fun ensure() = true
        }
    }
}

/** 条件不满足时的唤醒调度端口，由 [wakePlanOf] 唯一决定登记类型。 */
interface WakeScheduler {
    /** 登记 4 拍退避探测梯（10/20/40/80 分钟）；梯子未走完时不重复排，成功后经 [cancelUnreachableProbes] 撤销。 */
    fun scheduleUnreachableProbes()
    fun cancelUnreachableProbes()
    /** 条件不满足：登记一个带相应约束（Wi‑Fi / 电量）的一次性任务。 */
    fun scheduleWhenConditionsMet(reason: WaitReason)

    /** 额度确定耗尽后登记 [delayMs] 后的唯一一次性唤醒（新的替换旧的）。 */
    fun scheduleBudgetResetWake(delayMs: Long) = Unit
    /** 回到前台后撤掉额度复位唤醒（下次 startForeground 将重置系统额度）。 */
    fun cancelBudgetResetWake() = Unit
    /** 登记 [delayMs] 后的续传哨兵（唯一名替换），进程半途被杀时由系统拉起续传。 */
    fun armResumeSentinel(delayMs: Long) = Unit
    /** 一轮正常收尾后撤掉续传哨兵。 */
    fun cancelResumeSentinel() = Unit
}

/** FGS 受阻原因。 */
enum class FgsBlockReason { BUDGET_EXHAUSTED, START_REFUSED }

/** [WaitReason.FGS_BLOCKED] 的来由（由调用点显式给出，不从给 UI 看的 [FlowControl.fgsBlock] 反推）。 */
enum class FgsStall {
    /** 运行途中被系统收走（onTimeout 或每张开始前发现不在前台）。 */
    LOST,
    /** 本轮申请前门未拿到（被系统拒绝或处于确定额度耗尽跳过窗口内）。 */
    NOT_GRANTED,
}

/**
 * 登记哪种唤醒的不变式：队列未传完 ⇒ 至少登记一个会触发的唤醒，例外只有需用户动作的 [AwaitsUser]。
 * 等待中由 [wakePlanOf] 按等待原因穷举；在传时为 [ResumeSentinel]（防进程半途被杀后失去后续触发）。
 */
sealed interface WakePlan {
    /** 例外：未配对 / 后台备份关着 / 手机过旧 / 来源失权——等用户动作，不登记。 */
    data object AwaitsUser : WakePlan
    /** 按条件约束（Wi‑Fi / 电量）登记的一次性唤醒。 */
    data class WhenConditionsMet(val reason: WaitReason) : WakePlan
    /** 4 拍退避探测梯（10/20/40/80 分钟）；由持久标记 [FlowControl.retryLadderSpent] 保证单次故障只排一组。 */
    data object RetryProbes : WakePlan
    /** 额度复位点之后的一次性唤醒（延迟 [delayMs]）。 */
    data class BudgetReset(val delayMs: Long) : WakePlan
    /** 在传期间的续传哨兵（延迟 [delayMs]）；连续 [RESUME_SENTINEL_MAX_STRIKES] 轮未完成任一张后停止登记防无限重启。 */
    data class ResumeSentinel(val delayMs: Long) : WakePlan
}

/** 续传哨兵延迟（长于单张常见耗时，仍在跑则合并推迟）。 */
const val RESUME_SENTINEL_DELAY_MS = 10 * 60 * 1000L
/** 连续开跑但未完成任一张的最大容忍次数，超出后停排哨兵。 */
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

/** 处于 SOURCE_UNAVAILABLE 时确认目录恢复可读则清除等待并唤醒，防止与 UI 隐藏重授入口形成死锁。 */
internal fun shouldHealSourceUnavailable(
    waitReason: WaitReason?,
    sourcesReadable: Boolean,
): Boolean = waitReason == WaitReason.SOURCE_UNAVAILABLE && sourcesReadable

/** 计算 FGS 受阻时的保底唤醒策略（LOST 与确定耗尽走复位点；其余走探测梯）。 */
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

/** 持久化的 dataSync FGS 额度事实（最近一次成功授予与明确额度耗尽拒绝时刻）。 */
data class FgsBudgetFacts(
    val lastGrantAt: BootInstant? = null,
    val exhaustedRefusalAt: BootInstant? = null,
)

/** AOSP `ActiveServices` 24h dataSync 额度复位窗口。 */
internal const val FGS_BUDGET_RESET_WINDOW_MS = 24 * 60 * 60 * 1000L
/** 授予时刻记录略晚于系统，加 1 分钟安全余量使偏差落在多试一次一侧。 */
internal const val FGS_BUDGET_RESET_MARGIN_MS = 60_000L

/** 存在「确定被拒」记录时的后台申请跳过判定与复位点唤醒时刻。 */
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

/** [fgsBudgetDecision] 简写：跳过时返回原因，否则返回 null。 */
internal fun fgsBudgetSkipReason(facts: FgsBudgetFacts, now: BootInstant?, lastForegroundAt: BootInstant? = null): String? =
    fgsBudgetDecision(facts, now, lastForegroundAt)?.takeIf { it.skip }?.why

/** 拿不到授予起点时的保底唤醒延迟：完整 24h 窗口 + 安全余量。 */
internal const val FGS_LOST_FALLBACK_WAKE_MS = FGS_BUDGET_RESET_WINDOW_MS + FGS_BUDGET_RESET_MARGIN_MS

/** 计算 onTimeout 后的保底唤醒延迟（同次开机自最近授予起算 +24h+余量）。 */
internal fun foregroundLostWakeDelayMs(lastGrantAt: BootInstant?, now: BootInstant?): Long {
    if (now == null || lastGrantAt == null) return FGS_LOST_FALLBACK_WAKE_MS
    if (lastGrantAt.bootCount != now.bootCount || lastGrantAt.elapsedMs > now.elapsedMs) return FGS_LOST_FALLBACK_WAKE_MS
    return (lastGrantAt.elapsedMs + FGS_BUDGET_RESET_WINDOW_MS + FGS_BUDGET_RESET_MARGIN_MS - now.elapsedMs).coerceAtLeast(0L)
}

/** 暂停标志、等待原因及调度保护状态的持久化端口。 */
interface FlowControl {
    fun paused(): Boolean
    fun setPaused(paused: Boolean)
    /** 持久化的等待原因（[GlobalState.WAITING]），null 表示未在等待；跨进程保留。 */
    fun waitReason(): WaitReason? = null
    fun setWaitReason(reason: WaitReason?) = Unit
    /** 最近一次 FGS 受阻原因（仅供 UI 展示人话，不是阻断闸门；拿到 FGS 时清除）。 */
    fun fgsBlock(): FgsBlockReason?
    fun recordFgsBlock(reason: FgsBlockReason)
    fun clearFgsBlock()
    /** 持久化的 dataSync 额度事实（系统账跨进程保留，靠 bootCount 识别重启清零）。 */
    fun fgsBudgetFacts(): FgsBudgetFacts = FgsBudgetFacts()
    /** 服务 `startForeground` 成功：记录系统 24h 窗口起点，并清除「确定被拒」标记。 */
    fun recordFgsGrant(at: BootInstant?) = Unit
    /** 记录系统明确返回的额度耗尽拒绝（"Time limit already exhausted"）。 */
    fun recordBudgetRefusal(at: BootInstant?) = Unit
    /** App 回过前台（下次 startForeground 将复位额度）：清除跳过标记，返回此前是否有记录。 */
    fun clearBudgetRefusal(): Boolean = false
    /** 持久化的退避探测梯已排标记（独立于 waitReason，仅成功时清零防无限重排）。 */
    fun retryLadderSpent(): Boolean
    fun setRetryLadderSpent(spent: Boolean)
    /** 持久化的连续开跑却未完成任一张轮数（防进程半途必崩时无限重启）。 */
    fun resumeStrikes(): Int
    fun setResumeStrikes(strikes: Int)
    /** 「源已删」跳过横幅的用户确认水位（unix ms）。 */
    fun missingSourceAckAt(): Long
    fun setMissingSourceAckAt(atMs: Long)
}

/** 日志端口（核心逻辑不直接依赖 android.util.Log 以支持 JVM 单测）。 */
fun interface FlowLogger {
    fun log(message: String)
}

/** 正在传输的当前照片快照。 */
data class CurrentItem(
    val orderId: Long,
    val fileName: String,
    val bytesSent: Long,
    val totalBytes: Long,
    val preparing: Boolean = false,
)

enum class LoopPhase { IDLE, CHECKING, RUNNING }

/** 循环的运行态（内存，不持久化）——供 UI 投影与 FGS 通知读取。 */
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
