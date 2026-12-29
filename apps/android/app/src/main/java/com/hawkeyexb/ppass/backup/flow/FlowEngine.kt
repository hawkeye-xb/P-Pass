// 逐张备份主循环：以单写者（[scope]）驱动状态变更，IO 操作（导入、MediaStore、网络）切到 io 调度避免阻塞控制命令。
package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.backup.order.AuditRecord
import com.hawkeyexb.ppass.backup.order.GenerationAdvance
import com.hawkeyexb.ppass.backup.order.LocationVerdict
import com.hawkeyexb.ppass.backup.order.MediaDetails
import com.hawkeyexb.ppass.backup.order.MediaSnapshot
import com.hawkeyexb.ppass.backup.order.MediaSnapshotSource
import com.hawkeyexb.ppass.backup.order.NewOrder
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderError
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.backup.order.OrderStore
import com.hawkeyexb.ppass.backup.order.SkipTarget
import com.hawkeyexb.ppass.backup.order.VolumeState
import com.hawkeyexb.ppass.backup.picked.PickedItem
import com.hawkeyexb.ppass.backup.picked.PickedState
import com.hawkeyexb.ppass.backup.picked.PickedStore
import com.hawkeyexb.ppass.proto.FLOW_SOURCE_PICKED
import java.util.UUID
import java.util.concurrent.atomic.AtomicReference
import com.hawkeyexb.ppass.proto.FLOW_SUPERSEDE_CAPABILITY
import com.hawkeyexb.ppass.proto.SupersedeRefusal
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal class FlowEngine(
    private val store: OrderStore,
    private val media: MediaSnapshotSource,
    /** 原图 → 手机侧 iroh store（W3）。准备这一步唯一读文件的地方。 */
    private val importer: MediaImporter,
    private val delivery: ItemDelivery,
    private val probe: DesktopProbe,
    private val presence: RemotePresence,
    private val foreground: ForegroundLease,
    private val scheduler: WakeScheduler,
    private val control: FlowControl,
    private val conditions: () -> Conditions,
    /** 备份范围 = 相册 + 开始时间。 */
    private val inScope: (bucketId: Long, dateAddedSec: Long, mediaId: Long) -> Boolean,
    /** 不查询单项素材的当前选择快照，供摘要与明细先过滤未选来源。 */
    private val syncScope: () -> com.hawkeyexb.ppass.backup.BackupScope?,
    /** 当前配对 id；null = 未配对。 */
    private val pairingId: () -> PairingId?,
    /** 单写者 scope。 */
    private val scope: CoroutineScope,
    private val io: CoroutineDispatcher,
    /** #2476：由配对状态与撤配/重配统一排序处签发的原配对不可变 `(pairingId, expectedEpoch)` 令牌。 */
    private val importOwnership: (PairingId) -> ImportOwnershipToken? = { pid -> ImportOwnershipToken(pid, 0L) },
    private val log: FlowLogger = FlowLogger { },
    private val clock: () -> Long = System::currentTimeMillis,
    /** 每轮结束后冲刷审计 outbox；仅在连上过桌面时搭车上报，不为审计单独建连。 */
    private val afterCycle: () -> Unit = {},
    /** 单调时钟（ms），只给刷新节流用；[clock] 是墙钟（审计时间戳）。 */
    private val monotonicClock: () -> Long = { System.nanoTime() / 1_000_000 },
    /** 系统 FGS 额度时钟（开机序号 + elapsedRealtime），null 时从不跳过申请。 */
    private val bootClock: () -> BootInstant? = { null },
    /** App 最近一次进入前台的时刻（进程内事实，不依赖引擎当时是否已起来）。 */
    private val appForegroundAt: () -> BootInstant? = { null },
    /** 当前是否具备读取原样字节权限（`ACCESS_MEDIA_LOCATION`）。 */
    private val locationReadable: () -> Boolean = { false },
    /** 请求桌面用原图原地替换抹过地点的旧副本；null 表示禁用。 */
    private val supersede: SupersedeClient? = null,
    /** 「仅 Wi‑Fi」时将流量固定到不计流量网络；条件通过后、首次连桌面前调用。 */
    private val route: NetworkRoute = NetworkRoute.Default,
    /** 手选订单队列（测试可为 null）；取件优先级高于自动备份，不计入对账与待办计数。 */
    private val picked: PickedStore? = null,
    /** 手选照片结束时释放持久 URI 授权。 */
    private val onPickedSettled: (PickedItem) -> Unit = {},
    /**
     * 目录来源（SAF 文件夹无 watcher）的对账入口，仅在带 reconcile 的轮次显式枚举；
     * 授权失效时抛 [SourceUnavailableException] 使整轮进入等待。
     */
    private val folderDiscovery: (() -> Sequence<MediaSnapshot>)? = null,
    /** 检查已登记目录来源是否均可读，用于前台恢复时清除 [WaitReason.SOURCE_UNAVAILABLE]。 */
    private val sourcesReadable: () -> Boolean = { true },
    /** 可注入退避等待（单测用虚拟时间驱动）。 */
    private val delayMs: suspend (Long) -> Unit = { delay(it) },
) {
    // 写 `_status` 就是写原始运行态；要不要刷新通知 / 首页由 [LoopStatusCell] 按「值变了 + 节流」决定。
    private val _status = LoopStatusCell(scope, publish = { foreground.update(it) }, now = monotonicClock)

    /** 原始运行态：每次写入都是最新值（引擎判断、测试断言用）。 */
    val status: StateFlow<LoopStatus> = _status.raw

    /** 对外展示的运行态：值变了才发，字节进度每秒最多一次。FGS 通知读它。 */
    val display: StateFlow<LoopStatus> = _status.display

    /** 视图里除运行态之外的事实（暂停标志、等待原因、待办、本轮已完成、桌面健康）。 */
    private val facts = MutableStateFlow(ViewFacts(paused = control.paused(), waitReason = control.waitReason()))

    /**
     * UI 与 FGS 通知读取的统一视图（暂停 > RUNNING > WAITING > IDLE）。
     * 在 [pendingKnown] 为 true 之前，[EngineView.pending] 保持 0。
     */
    val view: StateFlow<EngineView> = combine(_status.display, facts) { status, f -> engineViewOf(status, f) }
        .stateIn(scope, SharingStarted.Eagerly, engineViewOf(LoopStatus(), facts.value))

    private val known = MutableStateFlow(false)

    /** 第一次精确计数已经出来了（在这之前别让 UI 说「照片都存好了」）。 */
    val pendingKnown: StateFlow<Boolean> = known.asStateFlow()

    /** 每次 order / 意图写入后 +1：UI 投影据此重读账目。 */
    private val _revision = MutableStateFlow(0L)
    val revision: StateFlow<Long> = _revision.asStateFlow()

    // ---- 以下字段只在写者 scope 上读写 ----
    private var cycleJob: Job? = null

    /** 本轮 drain 是否探测连上过桌面（用于决定 [afterCycle] 是否冲刷审计）。 */
    private var reachedDesktop = false
    private val pending = LinkedHashSet<TriggerReason>()
    private var started = false

    /** 本轮是否已登记续传哨兵（在跑时哨兵到点才再排）。 */
    private var sentinelArmed = false

    /** 本轮手机自报的逐张事实计数，随轮终态上报；桌面展示以已落库证据重算为准。 */
    private val roundOutcomes = LinkedHashMap<String, Int>()

    /** 最近探测时桌面是否支持 `flow.supersede.v1`（不支持时跳过原地替换以免出现副本）。 */
    private var desktopCanSupersede = false

    private fun msSince(startedNanos: Long): Long = (System.nanoTime() - startedNanos) / 1_000_000

    private fun bump() {
        _revision.update { it + 1 }
    }

    /**
     * 写审计事实：`round_id` 直接取 order store 当前未闭合轮标记（不在任何轮内时为 null），
     * 避免内存副本与落库状态漂移。
     */
    private fun audit(
        kind: String,
        payload: Map<String, String>,
        roundId: String? = store.openRoundId(),
    ): AuditRecord = AuditRecord(UUID.randomUUID().toString(), kind, roundId, clock(), payload)

    /** 仅将已实际落库的事实计入本轮自报计数（转换失败未落库时不计，以免与桌面计数漂移）。 */
    private fun countPersisted(record: AuditRecord) {
        evidenceOutcomeOf(record.kind, record.payload)?.let { roundOutcomes[it] = (roundOutcomes[it] ?: 0) + 1 }
    }

    /**
     * 这条事实会以哪个 outcome 落到桌面的逐张证据表上（`audit_item_evidence.outcome`，口径见
     * crates/daemon/src/audit_route.rs）。不会挂到本轮证据上的返回 null：决策类事实，以及只落
     * tombstone 的 `UNRECOVERABLE`——它们不进这一轮的最终计数。
     */
    private fun evidenceOutcomeOf(kind: String, payload: Map<String, String>): String? = when (kind) {
        AuditKinds.ITEM_CONFIRMED -> "confirmed"
        AuditKinds.ITEM_SOURCE_MISSING -> "source_missing"
        AuditKinds.ITEM_ATTENTION -> "failed"
        AuditKinds.RECONCILIATION_RESOLVED -> if (payload["disposition"] == "UNRECOVERABLE") null else "remote_missing"
        else -> null
    }

    /**
     * 逐张审计 payload 须带 `itemRef`（`media:<_ID>`），两端契约见根仓 `tests/flow-audit-item-events.json`。
     */
    private fun itemAudit(kind: String, mediaId: Long, payload: Map<String, String>) =
        audit(kind, mapOf("itemRef" to "media:$mediaId") + payload)

    /** 等待原因：持久化（进程重启后还在）、进视图。 */
    private fun setWait(reason: WaitReason?) {
        control.setWaitReason(reason)
        facts.update { it.copy(waitReason = reason, paused = control.paused()) }
    }

    private fun setPausedFlag(paused: Boolean) {
        control.setPaused(paused)
        facts.update { it.copy(paused = paused) }
    }

    private fun setPending(n: Int) {
        facts.update { it.copy(pending = n.coerceAtLeast(0)) }
        known.value = true
    }

    // ---------------------------------------------------------------- 命令

    /** 进程启动：中断的那张保持「传输中」（下一轮遗留续传），这里只算一次待办。只跑一次。 */
    fun start(): Job = scope.launch {
        if (started) return@launch
        started = true
        // 补齐上次进程被杀遗留的未闭合轮次（不带计数，由桌面按逐张证据重算）。
        store.openRoundId()?.let { abandoned ->
            log.log("round $abandoned: closing the round a killed process left open")
            store.closeRound(finishedAudit(abandoned, emptyMap()))
        }
        try {
            refreshPending()
        } catch (unavailable: SourceUnavailableException) {
            // 目录来源撤权且扫描脏时与 drain 保持同一口径：进 WAITING/sourceUnavailable，不从 start 抛异常。
            log.log("start: folder source unavailable while counting: ${unavailable.message}")
            enterWait(WaitReason.SOURCE_UNAVAILABLE, FgsStall.NOT_GRANTED)
        }
        bump()
    }

    /**
     * 任何触发的唯一入口：只叫醒循环（在跑就合并，D-02），不带「做什么」。
     * 暂停中只记意图（新增相册置脏、重算待办），不跑。
     */
    fun trigger(reason: TriggerReason): Job = scope.launch { onTrigger(reason) }

    /** 写者上执行。返回 true = 这次触发起了一轮新的循环。 */
    private suspend fun onTrigger(reason: TriggerReason): Boolean {
        try {
            // 新增相册的历史照片在 G 以下：扫描置脏。暂停中也要记下（暂停期间的变化只改意图，继续后待办现算）。
            if (reason == TriggerReason.SCOPE_ADDED) store.markScanDirty()
            if (control.paused()) {
                log.log("trigger $reason: paused by user, only intent recorded")
                refreshPending()
                return false
            }
            if (reason == TriggerReason.RESUME_SENTINEL && cycleJob?.isActive == true) {
                // 哨兵到点时若本轮仍在运行，只推迟哨兵而不记 pending（避免本轮结束多空转一轮）。
                if (sentinelArmed) registerWake(WakePlan.ResumeSentinel(RESUME_SENTINEL_DELAY_MS), "round still running")
                return false
            }
            pending += reason
            if (cycleJob?.isActive == true) {
                log.log("trigger $reason coalesced into the running cycle")
                if (reason in RECOUNT_WHILE_RUNNING) refreshPending()
                return false
            }
            cycleJob = scope.launch { drain() }
            return true
        } catch (unavailable: SourceUnavailableException) {
            // 暂停刷新与运行中合并也会重算旧订单时间；失权与 start/drain 同口径进入等待，不让异常逃出触发协程。
            // 有活动循环时先停掉它再进等待：只 enterWait 的话界面已显示等待，在飞的传输却还在跑，
            // 跑完还会把等待原因清掉。暂停（没有活动循环）时直接进等待。
            log.log("trigger $reason: folder source unavailable while counting: ${unavailable.message}")
            if (cycleJob?.isActive == true) {
                stopCycle(WaitReason.SOURCE_UNAVAILABLE)
            } else {
                enterWait(WaitReason.SOURCE_UNAVAILABLE, FgsStall.NOT_GRANTED)
            }
            return false
        }
    }

    /**
     * worker 用：触发之后，等到这一轮的「检查」阶段结束（已申请到 FGS 开始传，或已判定不用跑 / 要等）。
     * worker 自己的 10 分钟执行上限因此只覆盖检查阶段；传输跑在进程级 scope + 自己的 FGS 下。
     */
    suspend fun triggerAndAwaitChecks(reason: TriggerReason) {
        val before = scope.async { checksDone.value.takeIf { onTrigger(reason) } }.await() ?: return
        checksDone.first { it > before }
    }

    /** 每轮「检查阶段结束」+1（进入 RUNNING 或判定不跑）。 */
    private val checksDone = MutableStateFlow(0L)

    /** 全局状态（写者上读）。 */
    private fun globalState(): GlobalState = when {
        control.paused() -> GlobalState.PAUSED
        cycleJob?.isActive == true -> GlobalState.RUNNING
        control.waitReason() != null -> GlobalState.WAITING
        else -> GlobalState.IDLE
    }

    /**
     * 暂停只在「备份中」有效：写暂停标志 → 退出循环（端口取消时发 `flow.suspend`）→ 释放 FGS。
     * 本路径不会额外申请 FGS。
     */
    fun pause(): Deferred<Boolean> = scope.async {
        if (globalState() != GlobalState.RUNNING) {
            log.log("pause ignored: not running (${globalState()})")
            return@async false
        }
        // 先记录被打断的轮次：需等 cancelAndJoin 完成后补发终态，且暂停决策要挂到它身上。
        val interrupted = store.openRoundId()
        setPausedFlag(true)
        pending.clear()
        cycleJob?.cancelAndJoin()
        store.appendAudit(audit(AuditKinds.ROUND_CONTROLLED, mapOf("action" to "pause"), roundId = interrupted))
        _status.value = LoopStatus(phase = LoopPhase.IDLE)
        bump()
        true
    }

    /** 继续只在「已暂停」有效，回到入口重新计算待办并续传/对账。 */
    fun resume(): Deferred<Boolean> = scope.async {
        if (!control.paused()) {
            log.log("resume ignored: not paused")
            return@async false
        }
        setPausedFlag(false)
        setWait(null)
        store.appendAudit(audit(AuditKinds.ROUND_CONTROLLED, mapOf("action" to "continue")))
        bump()
        onTrigger(TriggerReason.USER_CONTINUE)
        true
    }

    /**
     * 计算「取消剩余 N 张」弹窗的快照边界（范围内照片 − 跳过名单 − 已有结局），避免弹窗后新拍入内。
     */
    suspend fun remainingSnapshot(): RemainingSnapshot {
        val targets = withContext(io) { todoTargets() }
        scope.launch { setPending(targets.size) }
        return RemainingSnapshot(targets.size, clock(), targets)
    }

    /** 旧入口：弹窗上的 N。 */
    suspend fun countRemaining(): Int = remainingSnapshot().count

    /**
     * 取消剩余（仅「已暂停」与「等待中」有效）：写入跳过名单、将对应在途 order 标为跳过、通知桌面丢弃在飞半截。
     */
    fun cancelRemaining(snapshot: RemainingSnapshot): Deferred<Int?> = scope.async {
        val state = globalState()
        if (state != GlobalState.PAUSED && state != GlobalState.WAITING) {
            log.log("cancel ignored: state is $state")
            return@async null
        }
        pending.clear()
        cycleJob?.cancelAndJoin()
        val boundary = snapshot.targets.mapTo(HashSet()) { it.mediaId }
        val inFlight = store.currentInStates(setOf(OrderState.TRANSFERRING)).filter { it.mediaId in boundary }
        val result = store.cancelRemaining(
            snapshot.targets,
            audit = audit(AuditKinds.ROUND_CONTROLLED, mapOf("action" to "cancel", "skipped" to snapshot.count.toString())),
        )
        inFlight.forEach { order -> delivery.discardPartial(order.id, PairingId(order.pairingId)) }
        log.log("cancel: ${result.written} photos skipped (${result.ordersSkipped} orders, ${result.untouched} settled since the dialog)")
        setPausedFlag(false)
        setWait(null)
        _status.value = LoopStatus(phase = LoopPhase.IDLE)
        refreshPending()
        bump()
        afterCycle()
        result.written
    }

    /** 恢复已跳过照片：单事务清空跳过名单并置脏扫描，暂停中只改意图。 */
    fun restoreSkipped(): Deferred<Int> = scope.async {
        val restored = store.restoreSkipped(audit(AuditKinds.ROUND_CONTROLLED, mapOf("action" to "restore")))
        log.log("restore: $restored photos removed from the skip list; the reconcile scan will pick them up")
        bump()
        if (restored > 0 && !control.paused()) onTrigger(TriggerReason.RESTORE_SKIPPED) else refreshPending()
        restored
    }

    /** 首页和明细共用同一批有效订单，由 IO 线程增量读取元数据；查库期间换配对则丢弃快照。 */
    fun syncDetails(index: SyncRowIndex = SyncRowIndex()): List<SyncRow> {
        val pid = pairingId() ?: return emptyList()
        val selected = syncScope() ?: return emptyList()
        val rows = index.project(store.currentInStates(OPEN), pid.value, selected, media::lookup)
        return if (pid == pairingId()) rows else emptyList()
    }

    /** IO 返回后在同一写者上复核；不以文件名或列表位置认领订单。 */
    fun retryOne(key: RetryKey): Deferred<Boolean> = scope.async {
        if (pairingId()?.value != key.pairingId) return@async false
        val candidate = store.currentForMedia(key.mediaId) ?: return@async false
        if (candidate.retryKey() != key || candidate.state != OrderState.FAILED) return@async false
        if (syncScope()?.buckets?.contains(candidate.bucketId) != true) return@async false
        val snapshot = withContext(io) { media.lookup(key.mediaId)?.snapshot } ?: return@async false
        if (snapshot.mediaId != key.mediaId || snapshot.sourceVersion != key.sourceVersion || !inScope(snapshot.bucketId, snapshot.dateAddedSec, key.mediaId)) return@async false
        val row = store.currentForMedia(key.mediaId) ?: return@async false
        if (row.retryKey() != key || pairingId()?.value != key.pairingId) return@async false
        val changed = store.transition(key.id, setOf(OrderState.FAILED), OrderState.PENDING,
            audit = audit(AuditKinds.ROUND_CONTROLLED, mapOf("action" to "retry", "queueSequence" to key.id.toString())))
        if (changed) {
            bump()
            // 单条受理只唤醒待传队列，不触发全量对账重试其他失败项。
            onTrigger(TriggerReason.MANUAL)
        }
        changed
    }

    /** 首页批量重试沿用原有入口，明细单条重试不走这里。 */
    fun retryFailed(): Deferred<Int> = scope.async {
        val n = store.retryFailed(audit(AuditKinds.ROUND_CONTROLLED, mapOf("action" to "retry")))
        bump()
        onTrigger(TriggerReason.RETRY_FAILED)
        n
    }

    /**
     * FGS 被系统收回（onTimeout）：记等待并退出循环（端口发 flow.suspend），同时在额度复位后登记一次性保底唤醒。
     * 不记确定被拒，不挡更早的新触发。
     */
    fun onForegroundLost(reason: FgsBlockReason = FgsBlockReason.BUDGET_EXHAUSTED): Job = scope.launch {
        control.recordFgsBlock(reason)
        log.log("foreground lost ($reason): stopping the loop; the next trigger may request it again")
        stopCycle(WaitReason.FGS_BLOCKED, FgsStall.LOST)
    }

    /** App 回到前台：触发对账、复位 FGS 额度状态，并按需自愈目录等待。 */
    fun onAppForeground(): Job = scope.launch {
        resetBudgetRefusal("app came to the foreground")
        if (control.waitReason() == WaitReason.SOURCE_UNAVAILABLE) {
            val readable = withContext(io) { runCatching { sourcesReadable() }.getOrDefault(false) }
            if (shouldHealSourceUnavailable(control.waitReason(), readable)) {
                clearSourceUnavailableWait("app came to the foreground and folder is readable")
            }
        }
        onTrigger(TriggerReason.APP_FOREGROUND)
    }

    /** 若已登记目录来源全部恢复可读，清除 [WaitReason.SOURCE_UNAVAILABLE] 并唤醒对账。 */
    fun onSourcesReadable(): Job = scope.launch {
        if (control.waitReason() != WaitReason.SOURCE_UNAVAILABLE) return@launch
        val readable = withContext(io) { runCatching { sourcesReadable() }.getOrDefault(false) }
        if (!shouldHealSourceUnavailable(control.waitReason(), readable)) return@launch
        clearSourceUnavailableWait("directory became readable again")
        onTrigger(TriggerReason.APP_FOREGROUND)
    }

    private fun clearSourceUnavailableWait(why: String) {
        log.log("source_unavailable self-healed ($why): clearing waitReason")
        setWait(null)
        _status.update { if (it.waitReason == WaitReason.SOURCE_UNAVAILABLE) it.copy(waitReason = null) else it }
        bump()
    }

    private fun resetBudgetRefusal(why: String) {
        if (!control.clearBudgetRefusal()) return
        scheduler.cancelBudgetResetWake()
        log.log("foreground budget: $why; background triggers request the foreground service again; reset wake cancelled")
    }

    /**
     * 所有进入「等待中」的路径统一经此按 [wakePlanOf] 登记唤醒（[stall] 仅用于 [WaitReason.FGS_BLOCKED]）。
     */
    private fun registerWake(reason: WaitReason, stall: FgsStall) {
        val plan = wakePlanOf(reason) {
            fgsBlockedWakePlan(stall, control.fgsBudgetFacts(), bootClock(), appForegroundAt())
        }
        registerWake(plan, "waiting for $reason", stall)
    }

    /** 唤醒的唯一登记口（等待中与在传都经过这里），[context] 只用于日志。 */
    private fun registerWake(plan: WakePlan, context: String, stall: FgsStall = FgsStall.NOT_GRANTED) {
        when (plan) {
            WakePlan.AwaitsUser -> log.log("$context: needs the user, no wake registered")
            is WakePlan.WhenConditionsMet -> scheduler.scheduleWhenConditionsMet(plan.reason)
            WakePlan.RetryProbes -> if (control.retryLadderSpent()) {
                // 同一次故障只排一组退避探测，避免「开始后才出错」导致无限重排。
                log.log("$context: retry probes already used for this outage; the 5h fallback and events carry on until a success")
            } else {
                scheduler.scheduleUnreachableProbes()
                control.setRetryLadderSpent(true)
                log.log("$context: retry probes registered ($RETRY_PROBES_LOG)")
            }
            is WakePlan.BudgetReset -> {
                // 唯一名、REPLACE：同一次耗尽算出的是同一个绝对时刻（最近一次授予 + 24h + 余量），重登记不会把它往后推。
                scheduler.scheduleBudgetResetWake(plan.delayMs)
                val why = when (stall) {
                    FgsStall.LOST -> "foreground lost; fallback wake past the system reset (last grant + 24h + margin)"
                    FgsStall.NOT_GRANTED -> "foreground budget exhausted (system reset + margin)"
                }
                log.log("$context: one-off wake registered in ${plan.delayMs / 60_000}min; $why")
            }
            is WakePlan.ResumeSentinel -> {
                scheduler.armResumeSentinel(plan.delayMs)
                sentinelArmed = true
                log.log("$context: resume sentinel registered in ${plan.delayMs / 60_000}min; cancelled when the round ends")
            }
        }
    }

    /** 登记有界续传哨兵：进程中途被杀时拉起续传，连续半路死亡超限后停排。 */
    private fun armResumeSentinel(roundId: String) {
        val strikes = control.resumeStrikes()
        if (strikes >= RESUME_SENTINEL_MAX_STRIKES) {
            log.log("round $roundId: $strikes rounds in a row died before finishing a photo; no resume sentinel, the 5h fallback and events carry on")
            return
        }
        control.setResumeStrikes(strikes + 1)
        registerWake(WakePlan.ResumeSentinel(RESUME_SENTINEL_DELAY_MS), "round $roundId")
    }

    /** 轮次正常收尾时撤掉续传哨兵并清零半路失败计数。 */
    private fun disarmResumeSentinel() {
        sentinelArmed = false
        scheduler.cancelResumeSentinel()
        control.setResumeStrikes(0)
    }

    /**
     * 前台心跳确认桌面可达时，仅在因「桌面不可达」或「上次探测即报不健康」而等待时唤醒循环
     * （传输阶段才暴露的对端错误、目录授权失效及本机意外错误交由退避探测或用户恢复处理）。
     */
    fun onDesktopReachable(): Job = scope.launch {
        val waiting = control.waitReason() ?: return@launch
        val wake = when (waiting) {
            WaitReason.DESKTOP_UNREACHABLE -> true
            // 走到这里说明版本已兼容。
            WaitReason.PHONE_OUTDATED,
            WaitReason.DESKTOP_OUTDATED,
            -> true
            WaitReason.DESKTOP_STORAGE_FULL,
            WaitReason.DESKTOP_LIBRARY_UNAVAILABLE,
            WaitReason.DESKTOP_STORAGE_ERROR,
            -> waitReasonOf(facts.value.desktopHealth) != null
            // 健康探针无法预判 `internal`，交给退避探测。
            WaitReason.DESKTOP_INTERNAL -> false
            WaitReason.NOT_PAIRED,
            WaitReason.DISABLED,
            WaitReason.WIFI,
            WaitReason.BATTERY,
            WaitReason.FGS_BLOCKED,
            WaitReason.UNEXPECTED_ERROR,
            // 目录授权失效与桌面连通性无关，心跳不叫醒。
            WaitReason.SOURCE_UNAVAILABLE,
            -> false
        }
        if (!wake) return@launch
        log.log("desktop reachable (foreground heartbeat) while waiting for $waiting: waking the loop")
        onTrigger(TriggerReason.DESKTOP_REACHABLE)
    }

    /**
     * 网络变化回调：正在跑且条件已不满足（例如仅 Wi‑Fi 却切到了移动网络）→ 停掉循环、释放 FGS、
     * 登记约束唤醒；否则当作一次触发（路径失败之后网络回来，就是这一次触发把循环叫醒）。
     */
    fun onNetworkChanged(): Job = scope.launch {
        val running = cycleJob?.isActive == true
        val reason = waitReasonOf(conditions(), userPresent = false)
        if (running && reason == WaitReason.WIFI) {
            log.log("network changed: $reason no longer satisfied, stopping the loop")
            stopCycle(reason)
            return@launch
        }
        onTrigger(TriggerReason.NETWORK_CHANGE)
    }

    /** onLost（无可用网络）：立即判在飞传输路径失败、停循环（尽量发 flow.suspend），等待网络恢复唤醒。 */
    fun onNetworkLost(): Job = scope.launch {
        if (cycleJob?.isActive != true) return@launch
        log.log("network lost: path failure for the in-flight item; waiting for the network to come back")
        stopCycle(WaitReason.DESKTOP_UNREACHABLE)
    }

    /**
     * 写者上执行：停掉这一轮，进「等待中」并登记唤醒。必须在 cancelAndJoin **之后**登记：被取消的那一轮在 finally 里
     * 先 settle(null)，这里再把等待原因与唤醒落下。
     */
    private suspend fun stopCycle(reason: WaitReason, stall: FgsStall = FgsStall.NOT_GRANTED) {
        pending.clear()
        cycleJob?.cancelAndJoin()
        enterWait(reason, stall)
    }

    /** 本次故障结束（成功或无待办），清除退避标记并撤掉未跑的探测梯。 */
    private fun recovered(why: String) {
        if (!control.retryLadderSpent()) return
        control.setRetryLadderSpent(false)
        scheduler.cancelUnreachableProbes()
        log.log("recovered ($why): retry probes reset and the remaining ones cancelled")
    }

    /** 进「等待中」：运行态、持久化的等待原因、唤醒——三件事一起，唤醒只经 [registerWake]。 */
    private fun enterWait(reason: WaitReason, stall: FgsStall) {
        _status.value = LoopStatus(phase = LoopPhase.IDLE, waitReason = reason)
        setWait(reason)
        registerWake(reason, stall)
    }

    fun acknowledgeAudit(eventIds: Set<String>): Job = scope.launch {
        store.acknowledgeAudit(eventIds)
    }

    fun acknowledgeMissingSource(): Job = scope.launch {
        control.setMissingSourceAckAt(clock())
        bump()
    }

    /** 测试与关停用：等当前这一轮跑完。 */
    suspend fun awaitIdle() {
        scope.async { cycleJob }.await()?.join()
    }

    // ---------------------------------------------------------------- 一轮

    private suspend fun drain() {
        while (true) {
            reachedDesktop = false
            try {
                while (pending.isNotEmpty()) {
                    val reasons = pending.toSet()
                    pending.clear()
                    try {
                        runCycle(reasons)
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (unavailable: SourceUnavailableException) {
                        // 目录来源授权失效导致整个来源不可用，统一进 WAITING/sourceUnavailable，不记单张失败或推进游标。
                        log.log("cycle $reasons: source unavailable: ${unavailable.message}")
                        settle(WaitReason.SOURCE_UNAVAILABLE)
                    } catch (failure: Exception) {
                        // 一轮异常（如本地写库失败）须进可见等待并按退避登记唤醒，避免静默卡死。
                        log.log("cycle $reasons failed: ${failure.javaClass.simpleName}: ${failure.message}")
                        settle(WaitReason.UNEXPECTED_ERROR)
                    }
                }
            } finally {
                if (_status.value.phase != LoopPhase.IDLE) _status.update { it.copy(phase = LoopPhase.IDLE, current = null) }
                checksDone.update { it + 1 }
                withContext(NonCancellable) {
                    runCatching { refreshPending() }
                    if (reachedDesktop) afterCycle()
                }
            }
            // 收尾期间若因让出写者而合并了新触发，立刻再看一眼，避免漏掉待办变更。
            if (pending.isEmpty() || !currentCoroutineContext().isActive) break
            log.log("triggers $pending arrived while the cycle was finishing; running again")
        }
    }

    /**
     * 一轮的检查 / 传输结束。[wait] 非 null = 进「等待中」（唤醒经 [enterWait] 登记，先于 checksDone：唤醒它的那个
     * worker 此刻还在跑，探测梯的 KEEP 不会把它当成「已完成」重排）。[stall] 只对 [WaitReason.FGS_BLOCKED] 有意义。
     */
    private fun settle(wait: WaitReason?, stall: FgsStall = FgsStall.NOT_GRANTED) {
        if (wait != null) {
            enterWait(wait, stall)
        } else {
            _status.value = LoopStatus(phase = LoopPhase.IDLE)
            setWait(null)
        }
        checksDone.update { it + 1 }
    }

    private suspend fun runCycle(reasons: Set<TriggerReason>) {
        val userPresent = reasons.any { it.userPresent }
        val reconcile = reasons.any { it.reconcile }
        // 人在场触发由可见 App 发起，系统按 TOP 复位额度，清掉确定被拒标记。
        if (userPresent) resetBudgetRefusal("user present ($reasons)")
        _status.value = LoopStatus(phase = LoopPhase.CHECKING)
        if (control.paused()) return settle(null)
        val pid = pairingId() ?: return settle(WaitReason.NOT_PAIRED)

        // ---- 入口：不持有 FGS，只读元数据 ----
        val cycleStarted = System.nanoTime()
        if (reconcile && control.waitReason() == WaitReason.SOURCE_UNAVAILABLE) {
            val readable = withContext(io) { runCatching { sourcesReadable() }.getOrDefault(false) }
            if (shouldHealSourceUnavailable(control.waitReason(), readable)) {
                clearSourceUnavailableWait("reconcile cycle detected readable sources")
            }
        }
        prepareCursors(reconcile)
        // 各来源独立判断缺席是否可信（MediaStore 完整权限 / 目录根授权），可信才允许桌面缺失触发补传。
        val sourcePresenceTrusted = if (reconcile) reconcileSourcePresence() else false
        // 目录段全集对账（见 [folderDiscovery]），新素材建 PENDING 行交由 retry 取件。
        if (reconcile) folderEnroll(pid)
        val todo = withContext(io) { countTodo(reconcile) }
        setPending(todo)
        if (todo == 0 && store.scanState().dirty) {
            // 扫描脏时 countTodo 就是全量差集：一张待办都没有 = 扫描也取不到东西，在入口就收掉，不为它申请 FGS。
            store.finishScan()
            log.log("cycle $reasons: reconcile scan has nothing to do (full diff is empty); cleared before the foreground service")
        }
        log.log("cycle $reasons: check count took ${msSince(cycleStarted)}ms pending=$todo")
        waitReasonOf(conditions(), userPresent)?.let { reason ->
            log.log("cycle $reasons: waiting for $reason (no foreground service requested)")
            return settle(reason)
        }
        // 之后的网络操作均连桌面，先固定到不计流量的网络；固定失败不退回移动数据。
        if (!route.ensure()) {
            log.log("cycle $reasons: wifi-only but the traffic cannot be pinned to an unmetered network; waiting for ${WaitReason.WIFI}")
            return settle(WaitReason.WIFI)
        }
        val transferWork = hasWork(reconcile, askPresence = sourcePresenceTrusted && TriggerReason.PERIODIC in reasons)
        // 只有「用原图替换旧副本」可做时也须探测，以确认桌面是否支持。
        val upgradeWork = !transferWork && upgradeEnabled() && hasUpgradeCandidate()
        if (!transferWork && !upgradeWork) {
            log.log("cycle $reasons: nothing to transfer")
            recovered("nothing left to transfer")
            return settle(null)
        }
        val probeStarted = System.nanoTime()
        val reach = withContext(io) { probe.probe() }
        log.log("cycle $reasons: check probe took ${msSince(probeStarted)}ms result=${reach.javaClass.simpleName} sinceCycleStartMs=${msSince(cycleStarted)}")
        when (reach) {
            ProbeResult.Unreachable -> {
                log.log("cycle $reasons: desktop unreachable, scheduling probes; no foreground service, no attempt counted")
                return settle(WaitReason.DESKTOP_UNREACHABLE)
            }
            ProbeResult.PairingLost -> return settle(WaitReason.NOT_PAIRED)
            is ProbeResult.NeedsUpdate -> {
                log.log("cycle $reasons: version mismatch at hello (${reach.side} outdated); no foreground service, no transfer, nothing counted")
                return settle(waitReasonOf(reach.side))
            }
            is ProbeResult.Reachable -> {
                reachedDesktop = true
                // 桌面可能可达但不健康，探测梯留到拿到 FGS 再撤。
                facts.update { it.copy(desktopHealth = reach.health) }
                desktopCanSupersede = FLOW_SUPERSEDE_CAPABILITY in reach.capabilities
                if (!transferWork && !desktopCanSupersede) {
                    log.log("cycle $reasons: only location upgrades pending, but the desktop cannot supersede; no foreground service")
                    recovered("nothing the desktop can take")
                    return settle(null)
                }
                // 桌面不健康时不申请 FGS，直接进入对应等待原因。
                waitReasonOf(reach.health)?.let { unhealthy ->
                    log.log("cycle $reasons: desktop unhealthy (${reach.health}); waiting for $unhealthy")
                    return settle(unhealthy)
                }
            }
        }

        // ---- 申请 FGS + wakelock：整轮仅申请一次 ----
        // 系统已报告额度耗尽且未回前台/未过复位点时，后台触发直接跳过（详见 [fgsBudgetSkipReason]）。
        if (!userPresent) {
            fgsBudgetDecision(control.fgsBudgetFacts(), bootClock(), appForegroundAt())?.let { decision ->
                if (decision.skip) {
                    log.log("cycle $reasons: skipping startForegroundService: ${decision.why}")
                    return settle(WaitReason.FGS_BLOCKED, FgsStall.NOT_GRANTED)
                }
                log.log("cycle $reasons: the system refused for budget earlier, requesting anyway: ${decision.why}")
            }
        }
        if (!foreground.acquire()) {
            control.recordFgsBlock(FgsBlockReason.START_REFUSED)
            log.log("cycle $reasons: foreground service refused: waiting; the next trigger requests it again")
            return settle(WaitReason.FGS_BLOCKED, FgsStall.NOT_GRANTED)
        }
        // 拿到 FGS 后仍不撤退避探测（传输阶段仍可能失败），成功传成或正常完轮才撤。
        _status.value = LoopStatus(phase = LoopPhase.RUNNING)
        setWait(null)
        facts.update { it.copy(doneThisRound = 0) }
        checksDone.update { it + 1 }
        // 先落库本轮操作标识再开跑：进程若中途被杀，下次启动可补齐终态事实。
        val roundId = UUID.randomUUID().toString()
        store.openRound(roundId)
        roundOutcomes.clear()
        log.log("cycle $reasons: round $roundId open")
        var exit: WaitReason? = null
        try {
            armResumeSentinel(roundId)
            // 一轮共用一条推送订阅，随 FGS 一起释放。
            exit = delivery.session { loop(Round(reconcile, userPresent, sourcePresenceTrusted)) }
            if (exit == null && !control.paused()) recovered("round finished")
        } finally {
            withContext(NonCancellable) {
                foreground.release()
                disarmResumeSentinel()
                closeRound(roundId)
                bump()
                // 循环里以 FGS_BLOCKED 退出只有一种可能：每张开始前发现服务已不在前台（被系统收走）。
                if (!control.paused()) settle(exit, FgsStall.LOST) else _status.value = LoopStatus(phase = LoopPhase.IDLE)
            }
        }
    }

    /**
     * 闭合本轮并发送终态审计（未触碰任何照片时不发，不构成有效备份操作）。
     */
    private fun closeRound(roundId: String) {
        val counts = roundOutcomes.mapValues { it.value.toString() }
        roundOutcomes.clear()
        store.closeRound(if (counts.isEmpty()) null else finishedAudit(roundId, counts))
    }

    /** 一轮的终态事实。`counts` 是手机自报的最终计数（键 == 桌面的 evidence outcome 名）。 */
    private fun finishedAudit(roundId: String, counts: Map<String, String>) =
        AuditRecord(UUID.randomUUID().toString(), AuditKinds.ROUND_FINISHED, roundId, clock(), counts)

    /**
     * 入口：游标就位。G 缺失（新装、新卷、换桌面清库）或 getVersion 变了（MediaStore 重建）→ G 从当前最大
     * generation 起步、扫描置脏：已有的照片交给扫描（按 `_id`），新照片仍然按 G。generation 不精确（API < 30）
     * 时对账轮每次都扫。只读元数据。
     */
    private suspend fun prepareCursors(reconcile: Boolean) {
        val (volumes, versions) = withContext(io) { media.volumeNames() to media.volumeVersions() }
        for (volume in volumes) {
            val state = store.volumeState(volume)
            val version = versions[volume]
            if (state == null || (version != null && state.mediaStoreVersion != version)) {
                val max = withContext(io) { media.maxGeneration(volume) }
                store.saveVolumeState(VolumeState(volume, max, Long.MAX_VALUE, version))
                store.markScanDirty()
                log.log("volume $volume: ${if (state == null) "no cursor yet" else "MediaStore version changed"}; G=$max, reconcile scan marked dirty")
            }
        }
        if (reconcile && !media.preciseGeneration) store.markScanDirty()
    }

    /**
     * 入口：这一轮有没有可能取到东西（不读文件、不走网络）。没有就不申请 FGS。
     * 只为「问桌面还在吗」而申请 FGS 只在 5h 兜底轮（[askPresence]）：待办为 0 的用户在场触发（配对、回前台）不起 FGS；
     * 有别的活时，对账轮照样顺带问一次。
     */
    private suspend fun hasWork(reconcile: Boolean, askPresence: Boolean): Boolean {
        if (picked?.hasOpen() == true) return true
        // 传输中不看范围（在飞时相册被移出范围的那一行还要改待传输 + 丢弃半截）；待传输只算范围内的——
        // 否则一行范围外的待传输会让每次触发都空转一次 FGS。
        if (store.currentInStates(setOf(OrderState.TRANSFERRING), limit = 1).isNotEmpty()) return true
        if (store.currentInStates(setOf(OrderState.PENDING)).any { inScope(it.bucketId, it.dateAddedSec, it.mediaId) }) return true
        if (store.scanState().dirty) return true
        if (discoveryStep() != null) return true
        if (!reconcile) return false
        if (store.currentInStates(setOf(OrderState.FAILED)).any { it.attempts < OrderStore.MAX_FAILURES && inScope(it.bucketId, it.dateAddedSec, it.mediaId) }) return true
        return askPresence && store.confirmedWithHashAfter(0L, 1).isNotEmpty()
    }

    /** 一轮之内的取件状态。 */
    private class Round(val reconcile: Boolean, val userPresent: Boolean, sourcePresenceTrusted: Boolean) {
        var legacyAfter = 0L
        var retryAfter = 0L
        var upgradeAfter = 0L
        // 缺席不可信时不让桌面缺失触发 REUPLOAD / UNRECOVERABLE。
        var presenceDone = !reconcile || !sourcePresenceTrusted
        val handled = HashSet<Long>()
    }

    /** 逐张循环本体。返回退出原因（null = 取不到下一张，正常结束）。 */
    private suspend fun loop(round: Round): WaitReason? {
        while (true) {
            // 每张开始前重检条件，并确认 FGS 仍然有效。
            if (control.paused()) return null
            waitReasonOf(conditions(), round.userPresent)?.let { return it }
            if (!foreground.isHeld()) return WaitReason.FGS_BLOCKED
            val pid = pairingId() ?: return WaitReason.NOT_PAIRED
            val item = pickNext(round) ?: return null
            if (item is WorkItem.Existing && !round.handled.add(item.order.id)) {
                log.log("order ${item.order.id} picked twice in one round; stopping to avoid a spin")
                return null
            }
            val step = try {
                process(item, round, pid)
            } finally {
                _status.update { it.copy(current = null) }
            }
            when (step) {
                StepResult.Next -> Unit
                is StepResult.Exit -> return step.reason
            }
            // 本张处理完毕，清零连续半路死亡计数。
            control.setResumeStrikes(0)
            foreground.renew()
        }
    }

    // ---------------------------------------------------------------- 取件

    /** 这一张从哪个来源取的：决定提交时推进哪个游标。 */
    private enum class Origin { LEGACY, SCAN, DISCOVERY, RETRY }

    private sealed interface WorkItem {
        data class Existing(val order: Order, val origin: Origin) : WorkItem
        data class Fresh(val snapshot: MediaSnapshot, val origin: Origin) : WorkItem

        /** 已确认且原被抹地点的照片：重读原样字节并请求桌面原地替换。 */
        data class Upgrade(val order: Order) : WorkItem

        /** 用户手选订单（系统选择器，不计入备份范围）。 */
        data class Picked(val item: PickedItem) : WorkItem
    }

    private sealed interface StepResult {
        data object Next : StepResult
        data class Exit(val reason: WaitReason?) : StepResult
    }

    private sealed interface DeliveryAttemptResult {
        data class Outcome(val outcome: DeliveryOutcome) : DeliveryAttemptResult
        data class Stop(val reason: WaitReason?) : DeliveryAttemptResult
    }

    private sealed interface RetryDecision {
        data object Retry : RetryDecision
        data object AbortRetry : RetryDecision
        data class Stop(val reason: WaitReason?) : RetryDecision
    }

    /** 取件固定优先级：遗留续传 → 对账扫描 → 新照片 → 对账补传（待传输 / 失败重试 / 桌面缺失）。 */
    private suspend fun pickNext(round: Round): WorkItem? {
        // 手选优先于自动备份（仅在两张之间切换时生效，不打断正在传的张）。
        picked?.nextOpen()?.let { return WorkItem.Picked(it) }
        while (true) {
            store.currentInStates(setOf(OrderState.TRANSFERRING), afterId = round.legacyAfter, limit = 1).firstOrNull()?.let {
                round.legacyAfter = it.id
                return WorkItem.Existing(it, Origin.LEGACY)
            }
            scanStep()?.let { return it }
            discoveryStep()?.let { return it }
            val states = if (round.reconcile) setOf(OrderState.PENDING, OrderState.FAILED) else setOf(OrderState.PENDING)
            val batch = store.currentInStates(states, afterId = round.retryAfter, limit = RETRY_BATCH)
            for (order in batch) {
                round.retryAfter = order.id
                if (order.state == OrderState.FAILED && order.attempts >= OrderStore.MAX_FAILURES) continue
                // 范围是查询条件：相册被移出范围的待传输 / 失败行不取（相册加回来再取）。
                if (!inScope(order.bucketId, order.dateAddedSec, order.mediaId)) continue
                return WorkItem.Existing(order, Origin.RETRY)
            }
            if (batch.isNotEmpty()) continue
            if (!round.presenceDone) {
                round.presenceDone = true
                if (runRemotePresence() > 0) continue
            }
            // 最低优先级：常规待传全部处理完再补地点。
            if (desktopCanSupersede && upgradeEnabled()) upgradeStep(round)?.let { return it }
            return null
        }
    }

    private fun upgradeEnabled(): Boolean = supersede != null && locationReadable()

    private fun hasUpgradeCandidate(): Boolean {
        var after = 0L
        while (true) {
            val page = store.locationRedactedAfter(after, RETRY_BATCH)
            if (page.isEmpty()) return false
            if (page.any { inScope(it.bucketId, it.dateAddedSec, it.mediaId) }) return true
            after = page.last().id
        }
    }

    private fun upgradeStep(round: Round): WorkItem? {
        while (true) {
            val page = store.locationRedactedAfter(round.upgradeAfter, RETRY_BATCH)
            if (page.isEmpty()) return null
            for (order in page) {
                round.upgradeAfter = order.id
                if (inScope(order.bucketId, order.dateAddedSec, order.mediaId)) return WorkItem.Upgrade(order)
            }
        }
    }

    /**
     * 这张照片要不要由扫描 / 发现来源建一行新 order：不在跳过名单里，且当前行不是同版本的「已有结局」
     * 或「还在路上」（后者由遗留续传 / 对账补传来源负责）。恢复过的（当前行是用户跳过、名单里已经没有）要。
     */
    private fun needsNewOrder(snapshot: MediaSnapshot): Boolean {
        if (store.isSkipped(snapshot.mediaId)) return false
        val current = store.currentForMedia(snapshot.mediaId) ?: return true
        if (current.sourceVersion != snapshot.sourceVersion) return true
        return current.state == OrderState.SKIPPED_BY_USER
    }

    /** 对账扫描（脏时才是来源）：按 `_id` 从 S 往后，跳过的照片批量推进 S；扫到末尾清脏。 */
    private suspend fun scanStep(): WorkItem? {
        while (true) {
            val scan = store.scanState()
            if (!scan.dirty) return null
            val batch = withContext(io) { media.readInScope(scan.cursor) { it.take(SOURCE_BATCH).toList() } }
            if (batch.isEmpty()) {
                store.finishScan()
                log.log("reconcile scan finished")
                return null
            }
            var skippedTo: Long? = null
            for (snapshot in batch) {
                if (needsNewOrder(snapshot)) {
                    skippedTo?.let(store::advanceScan)
                    return WorkItem.Fresh(snapshot, Origin.SCAN)
                }
                skippedTo = snapshot.mediaId
            }
            skippedTo?.let(store::advanceScan)
        }
    }

    /** 发现：每个卷按 G 取新照片（D-01：按 (generation, `_id`) 升序、不插队），不需要动作的批量推进 G。 */
    private suspend fun discoveryStep(): WorkItem? {
        for (volume in withContext(io) { media.volumeNames() }) {
            while (true) {
                val g = store.volumeState(volume) ?: break
                val batch = withContext(io) { media.readChangedSince(volume, g.generation, g.generationMediaId) { it.take(SOURCE_BATCH).toList() } }
                if (batch.isEmpty()) break
                var skippedTo: GenerationAdvance? = null
                for (snapshot in batch) {
                    if (needsNewOrder(snapshot)) {
                        skippedTo?.let(store::advanceGeneration)
                        return WorkItem.Fresh(snapshot.copy(volumeName = volume), Origin.DISCOVERY)
                    }
                    skippedTo = GenerationAdvance(volume, snapshot.generation, snapshot.mediaId)
                }
                skippedTo?.let(store::advanceGeneration)
            }
        }
        return null
    }

    // ---------------------------------------------------------------- 准备 → 传输 → 提交

    /** 提交时推进哪个游标：只有新照片推进 G，扫描只推进 S，已有 order 什么都不推进。 */
    private data class Progress(val advance: GenerationAdvance? = null, val scanTo: Long? = null)

    private fun progressOf(snapshot: MediaSnapshot, origin: Origin) = when (origin) {
        Origin.DISCOVERY -> Progress(advance = GenerationAdvance(snapshot.volumeName, snapshot.generation, snapshot.mediaId))
        Origin.SCAN -> Progress(scanTo = snapshot.mediaId)
        else -> Progress()
    }

    private fun Progress.write() {
        advance?.let(store::advanceGeneration)
        scanTo?.let(store::advanceScan)
    }

    private suspend fun process(item: WorkItem, round: Round, pid: PairingId): StepResult = when (item) {
        is WorkItem.Existing -> processExisting(item.order, round, pid)
        is WorkItem.Fresh -> processFresh(item.snapshot, item.origin, round, pid)
        is WorkItem.Upgrade -> processUpgrade(item.order, pid)
        is WorkItem.Picked -> processPicked(item.item, round, pid)
    }

    /**
     * 传输一张手选照片（复用导入 → provider → offer 链路），不查 MediaStore、不建 order、不推进游标。
     * 桌面哈希命中时直接记「已有」。
     */
    private suspend fun processPicked(item: PickedItem, round: Round, pid: PairingId): StepResult {
        val store = checkNotNull(picked)
        fun settle(state: PickedState): StepResult {
            store.mark(item.id, state)
            onPickedSettled(item)
            bump()
            return StepResult.Next
        }
        val ownership = ownershipForImport(pid)
            ?: return StepResult.Exit(if (pairingId() == null) WaitReason.NOT_PAIRED else WaitReason.DESKTOP_UNREACHABLE)
        store.mark(item.id, PickedState.TRANSFERRING)
        _status.value = LoopStatus(LoopPhase.RUNNING, CurrentItem(item.queueSequence, item.fileName, 0, 0, preparing = true))
        val imported = try {
            runImportWithHandoff { importer.importPicked(item.uri, ownership) }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: RevokedEpochException) {
            return StepResult.Exit(if (pairingId() == null) WaitReason.NOT_PAIRED else WaitReason.DESKTOP_UNREACHABLE)
        } catch (failure: Exception) {
            log.log("picked ${item.id}: import failed (${failure.javaClass.simpleName}: ${failure.message})")
            return settle(PickedState.FAILED)
        }
        if (imported is ImportResult.RevokedEpoch) {
            return StepResult.Exit(if (pairingId() == null) WaitReason.NOT_PAIRED else WaitReason.DESKTOP_UNREACHABLE)
        }
        if (imported !is ImportResult.Imported) return settle(PickedState.FAILED)
        val handle = imported.handle
        val hash = handle.contentHash
        val details = MediaDetails(
            snapshot = MediaSnapshot(mediaId = 0L, sourceVersion = "", bucketId = 0L, generation = 0L),
            uri = item.uri,
            fileName = item.fileName,
            mimeType = item.mimeType,
            sizeBytes = imported.sizeBytes,
            captureAtMs = item.captureAtMs,
        )
        val request = DeliveryRequest(
            orderId = item.queueSequence,
            pairingId = pid,
            contentHash = hash,
            details = details,
            source = FLOW_SOURCE_PICKED,
            importId = handle.importId,
            revokeEpoch = handle.revokeEpoch,
        )
        return withHeldImport(handle) {
            _status.value = LoopStatus(LoopPhase.RUNNING, CurrentItem(item.queueSequence, item.fileName, 0L, imported.sizeBytes, preparing = false))
            val outcome = when (val attempt = deliverWithRetries(request, round, logItemRetry = false)) {
                is DeliveryAttemptResult.Outcome -> attempt.outcome
                is DeliveryAttemptResult.Stop -> return@withHeldImport StepResult.Exit(attempt.reason)
            }
            when (outcome) {
                is DeliveryOutcome.Confirmed -> {
                    val receipt = outcome.receipt
                    val valid = receipt.queueSequence == item.queueSequence && receipt.pairingId == pid &&
                        (receipt.contentHash == null || receipt.contentHash == hash)
                    if (!valid) {
                        settle(PickedState.FAILED)
                    } else {
                        val sent = _status.value.current?.bytesSent ?: 0L
                        settle(if (sent == 0L) PickedState.ALREADY_THERE else PickedState.DELIVERED)
                    }
                }
                DeliveryOutcome.SourceMissing -> {
                    delivery.discardPartial(item.queueSequence, pid)
                    settle(PickedState.FAILED)
                }
                is DeliveryOutcome.ItemFailure -> settle(PickedState.FAILED)
                // 路径 / 对端 / 配对 / 版本：这张还没结，留在「传输中」，退出循环，下一次用户在场时续传（句柄由外层 withHeldImport 释放）。
                is DeliveryOutcome.PathFailure -> StepResult.Exit(WaitReason.DESKTOP_UNREACHABLE)
                is DeliveryOutcome.PeerFailure -> StepResult.Exit(waitReasonOf(outcome.kind))
                DeliveryOutcome.PairingLost -> StepResult.Exit(WaitReason.NOT_PAIRED)
                is DeliveryOutcome.NeedsUpdate -> StepResult.Exit(waitReasonOf(outcome.side))
            }
        }
    }

    /**
     * 重读已确认照片原样字节；若确含地点则请桌面原地替换抹过地点的旧副本。
     * 不建传输中行以免中断重放出现副本；无法补成时必须落 [LocationVerdict] 结论以退出待办。
     */
    private suspend fun processUpgrade(order: Order, pid: PairingId): StepResult {
        val client = supersede ?: return StepResult.Next
        val old = order.contentHash ?: return StepResult.Next
        val ownership = ownershipForImport(pid)
            ?: return StepResult.Exit(if (pairingId() == null) WaitReason.NOT_PAIRED else WaitReason.DESKTOP_UNREACHABLE)
        val details = withContext(io) { media.lookup(order.mediaId) }
            ?: return endUpgrade(order, LocationVerdict.SOURCE_GONE)
        if (details.snapshot.sourceVersion != order.sourceVersion) return endUpgrade(order, LocationVerdict.VERSION_CHANGED)
        // 范围是查询条件：移出范围的不是待办（[hasUpgradeCandidate] 不数它），相册加回来再补。
        if (!inScope(details.snapshot.bucketId, details.snapshot.dateAddedSec, details.snapshot.mediaId)) return StepResult.Next
        val (result, failure) = importWithRetry(details, ownership)
        val imported = when (result) {
            is ImportResult.Imported -> result
            ImportResult.RevokedEpoch -> return StepResult.Exit(if (pairingId() == null) WaitReason.NOT_PAIRED else WaitReason.DESKTOP_UNREACHABLE)
            ImportResult.SourceMissing -> return endUpgrade(order, LocationVerdict.SOURCE_GONE)
            null -> return endUpgrade(order, LocationVerdict.UNREADABLE, failure)
        }
        val handle = imported.handle
        val hash = handle.contentHash
        return withHeldImport(handle) {
            when {
                imported.locationRedacted -> Unit
                hash == old -> {
                    store.resolveLocationRedaction(order.id, LocationVerdict.NO_LOCATION)
                    bump()
                }
                else -> {
                    val lease = ProviderLease(order.id, "supersede-${order.id}", hash, handle.importId, handle.revokeEpoch)
                    val reservationId = importer.beginServeReservation()
                    val servedRef = AtomicReference<ServedProviderLease?>(null)
                    val outcome = try {
                        val s = withContext(io) {
                            importer.serve(lease, reservationId).also { servedRef.set(it) }
                        }
                        currentCoroutineContext().ensureActive()
                        client.supersede(pid, old, hash, s.ticket)
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (failure: Exception) {
                        log.log("media ${order.mediaId}: supersede ${old.take(8)} → ${hash.take(8)} not reached (${failure.javaClass.simpleName}: ${failure.message}); next round")
                        null
                    } finally {
                        withContext(NonCancellable) {
                            runCatching { importer.cancelServeReservation(reservationId) }
                            servedRef.getAndSet(null)?.let { runCatching { importer.pause(it) } }
                        }
                    }
                    when (outcome) {
                        null -> Unit
                        SupersedeOutcome.Replaced -> {
                            store.insert(
                                NewOrder(order.mediaId, order.sourceVersion, order.bucketId, hash, OrderState.CONFIRMED, pid.value, locationRedacted = false, dateAddedSec = order.dateAddedSec, fileName = details.fileName, receipt = true),
                            )
                            bump()
                            log.log("media ${order.mediaId}: desktop copy ${old.take(8)} replaced by the original ${hash.take(8)}")
                        }
                        is SupersedeOutcome.Refused -> {
                            log.log("media ${order.mediaId}: desktop refused to supersede ${old.take(8)} → ${hash.take(8)}: ${outcome.reason}")
                            if (SupersedeRefusal.fromWire(outcome.reason) !in TRANSIENT_SUPERSEDE_REFUSALS) {
                                store.resolveLocationRedaction(order.id, LocationVerdict.REFUSED)
                                bump()
                            }
                        }
                    }
                }
            }
            StepResult.Next
        }
    }

    /** 标记该照片已无法补地点并退出对应待办。 */
    private fun endUpgrade(order: Order, verdict: LocationVerdict, detail: String? = null): StepResult {
        store.resolveLocationRedaction(order.id, verdict)
        bump()
        log.log("media ${order.mediaId}: location upgrade ended: $verdict${detail?.let { " ($it)" }.orEmpty()}")
        return StepResult.Next
    }

    /** #2476：进入 I/O 或导入层前先取得原配对不可变 `(pairingId, expectedEpoch)`。 */
    private fun ownershipForImport(pid: PairingId): ImportOwnershipToken? =
        importOwnership(pid)?.takeIf { it.pairingId == pid }

    /**
     * #2476：原生返回即建立精确释放兜底（闭合 `withContext(io)` 切回外层 dispatcher 前协程取消丢弃句柄空窗）。
     * 在 `io` 线程拿到原生返回的 `ImportResult.Imported` 同一执行段即登记进 `handoff`；
     * 若切回外层前或 `ensureActive()` 抛出任何异常/取消，立即在 `NonCancellable` 中释放该句柄。
     */
    private suspend fun runImportWithHandoff(doImport: () -> ImportResult): ImportResult {
        val handoff = AtomicReference<ImportHandle?>(null)
        return try {
            val result = withContext(io) {
                val res = doImport()
                if (res is ImportResult.Imported) {
                    handoff.set(res.handle)
                }
                res
            }
            currentCoroutineContext().ensureActive()
            handoff.set(null)
            result
        } catch (aborted: Throwable) {
            handoff.getAndSet(null)?.let { leaked ->
                withContext(NonCancellable) { runCatching { importer.release(leaked) } }
            }
            throw aborted
        }
    }

    /** 导入（准备这一步唯一读文件的地方），单张失败当场重试 1 次。代次过期立即返回，绝不重试、绝不重领代次。 */
    private suspend fun importWithRetry(details: MediaDetails, ownership: ImportOwnershipToken): Pair<ImportResult?, String> {
        var reason = "import"
        repeat(2) { attempt ->
            try {
                val result = runImportWithHandoff {
                    importer.import(details.snapshot.mediaId, details.uri, details.dataPath, ownership)
                }
                return result to reason
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: RevokedEpochException) {
                return ImportResult.RevokedEpoch to reason
            } catch (unavailable: SourceUnavailableException) {
                // 目录来源授权失效须抛到轮次级处理（WAITING/sourceUnavailable），不可被单张重试吞掉。
                throw unavailable
            } catch (failure: Exception) {
                reason = "import:${failure.javaClass.simpleName}"
                log.log("media ${details.snapshot.mediaId}: import failed (${failure.message})${if (attempt == 0) "; retrying once" else ""}")
            }
        }
        return null to reason
    }

    private suspend fun processFresh(snapshot: MediaSnapshot, origin: Origin, round: Round, pid: PairingId): StepResult {
        // 进入 I/O 或导入层前先绑定原配对不可变 `(pairingId, expectedEpoch)`。
        val ownership = ownershipForImport(pid)
            ?: return StepResult.Exit(if (pairingId() == null) WaitReason.NOT_PAIRED else WaitReason.DESKTOP_UNREACHABLE)
        val progress = progressOf(snapshot, origin)
        val details = withContext(io) { media.lookup(snapshot.mediaId) }
        if (details == null || !inScope(details.snapshot.bucketId, details.snapshot.dateAddedSec, details.snapshot.mediaId)) {
            progress.write()
            return StepResult.Next
        }
        val version = details.snapshot.sourceVersion
        val bucket = details.snapshot.bucketId
        val added = details.snapshot.dateAddedSec
        _status.value = LoopStatus(LoopPhase.RUNNING, CurrentItem(-snapshot.mediaId, details.fileName, 0, details.sizeBytes, preparing = true))
        val (imported, failure) = importWithRetry(details, ownership)
        when (imported) {
            null -> {
                // 读不出来（两次）：记一次失败（有上限），游标照常推进，不在这张上打转。
                val row = store.insert(NewOrder(snapshot.mediaId, version, bucket, null, OrderState.TRANSFERRING, pid.value, dateAddedSec = added, fileName = details.fileName))
                fail(row, progress, failure)
                return StepResult.Next
            }
            ImportResult.RevokedEpoch -> {
                // 原配对撤配代次过期：不建行、不推进游标、不计失败，退出本轮。
                return StepResult.Exit(if (pairingId() == null) WaitReason.NOT_PAIRED else WaitReason.DESKTOP_UNREACHABLE)
            }
            ImportResult.SourceMissing -> {
                // MediaStore 还列着、文件读不到：记「源已删」（同版本即结局，不再算待办），游标推进。
                val fact = itemAudit(AuditKinds.ITEM_SOURCE_MISSING, snapshot.mediaId, mapOf("mediaId" to snapshot.mediaId.toString()))
                store.insert(
                    NewOrder(snapshot.mediaId, version, bucket, null, OrderState.SKIPPED_SOURCE_MISSING, pid.value, dateAddedSec = added, fileName = details.fileName),
                    advance = progress.advance,
                    scanTo = progress.scanTo,
                    audit = fact,
                )
                countPersisted(fact)
                onSettled()
                bump()
                return StepResult.Next
            }
            is ImportResult.Imported -> {
                // 导入后立即纳入全退出作用域守卫：正常/失败/退轮/取消/异常全出口均精确释放。
                val handle = imported.handle
                return withHeldImport(handle) {
                    val row = store.insert(
                        NewOrder(snapshot.mediaId, version, bucket, handle.contentHash, OrderState.TRANSFERRING, pid.value, imported.locationRedacted, added, details.fileName),
                    )
                    bump()
                    deliverAndCommit(row, handle, details, progress, round, pid)
                }
            }
        }
    }

    /**
     * 已有 order（遗留续传 / 对账补传）：开始前按原图、版本、范围重检；重新导入
     * 拿 hash 与行里记的比对，通过后置为传输中。已有 order 提交时**不推进任何游标**。
     */
    private suspend fun processExisting(order: Order, round: Round, pid: PairingId): StepResult {
        // 进入 I/O 或导入层前先绑定原配对不可变 `(pairingId, expectedEpoch)`。
        val ownership = ownershipForImport(pid)
            ?: return StepResult.Exit(if (pairingId() == null) WaitReason.NOT_PAIRED else WaitReason.DESKTOP_UNREACHABLE)
        val transferring = order.state == OrderState.TRANSFERRING
        val details = withContext(io) { media.lookup(order.mediaId) }
        if (details == null || details.snapshot.sourceVersion != order.sourceVersion) {
            // 原图没了；或中断期间被编辑成了新版本——这一行描述的版本已不存在，新版本由扫描 / 发现另起一行。
            settleSourceMissing(order, if (details == null) "gone" else "version_changed", discard = transferring)
            return StepResult.Next
        }
        if (!inScope(details.snapshot.bucketId, details.snapshot.dateAddedSec, details.snapshot.mediaId)) {
            // 相册移出范围后不再续传：丢弃半截；它已不在范围条件内，自动退出待办。
            if (transferring && store.transition(order.id, setOf(OrderState.TRANSFERRING), OrderState.PENDING)) {
                delivery.discardPartial(order.id, pid)
                bump()
            }
            return StepResult.Next
        }
        _status.value = LoopStatus(LoopPhase.RUNNING, CurrentItem(order.id, details.fileName, 0, details.sizeBytes, preparing = true))
        val (imported, failure) = importWithRetry(details, ownership)
        val current = when (imported) {
            null -> {
                if (store.transition(order.id, OPEN, OrderState.TRANSFERRING)) fail(order, Progress(), failure)
                return StepResult.Next
            }
            ImportResult.RevokedEpoch -> {
                return StepResult.Exit(if (pairingId() == null) WaitReason.NOT_PAIRED else WaitReason.DESKTOP_UNREACHABLE)
            }
            ImportResult.SourceMissing -> {
                settleSourceMissing(order, "gone", discard = transferring)
                return StepResult.Next
            }
            is ImportResult.Imported -> imported
        }
        val handle = current.handle
        val hash = handle.contentHash
        // 从拿到导入起即纳入全退出作用域守卫，确保所有正常/失败/退轮/取消/异常出口均精确释放。
        return withHeldImport(handle) {
            if (order.contentHash != null && order.contentHash != hash) {
                // 同一版本读出不同字节（原地改写或新获位置权限）：作废旧 lease 并以新字节另起一行，否则扫描不会重建。
                if (!settleSourceMissing(order, "content_changed", discard = true)) {
                    // 这一行已被别处结掉（例如用户取消剩余）：不另起。
                    return@withHeldImport StepResult.Next
                }
                val row = store.insert(
                    NewOrder(order.mediaId, order.sourceVersion, order.bucketId, hash, OrderState.TRANSFERRING, pid.value, current.locationRedacted, details.snapshot.dateAddedSec, details.fileName),
                )
                bump()
                return@withHeldImport deliverAndCommit(row, handle, details, Progress(), round, pid)
            }
            if (!store.transition(order.id, OPEN, OrderState.TRANSFERRING, contentHash = hash)) {
                return@withHeldImport StepResult.Next
            }
            val row = store.get(order.id)!!.copy(contentHash = hash)
            deliverAndCommit(row, handle, details, Progress(), round, pid)
        }
    }

    /**
     * #2476：单件导入句柄全退出作用域守卫——无论正常返回任一业务分支或异常/取消退出，
     * 离开作用域时一律在 [NonCancellable] 中按精确句柄释放（幂等，绝不误伤同 hash 其他持有者）。
     */
    private suspend fun <T> withHeldImport(handle: ImportHandle, block: suspend () -> T): T =
        try {
            block()
        } finally {
            withContext(NonCancellable) { runCatching { importer.release(handle) } }
        }

    /** 返回这一行是否由本次结掉（不在 OPEN 状态里的行不动）。 */
    private suspend fun settleSourceMissing(order: Order, reason: String, discard: Boolean): Boolean {
        val fact = itemAudit(AuditKinds.ITEM_SOURCE_MISSING, order.mediaId, mapOf("queueSequence" to order.id.toString(), "reason" to reason))
        val settled = store.transition(order.id, OPEN, OrderState.SKIPPED_SOURCE_MISSING, audit = fact)
        if (settled) {
            countPersisted(fact)
            if (discard) delivery.discardPartial(order.id, PairingId(order.pairingId))
            bump()
        }
        return settled
    }

    private suspend fun deliverAndCommit(order: Order, handle: ImportHandle, details: MediaDetails, progress: Progress, round: Round, pid: PairingId): StepResult {
        val hash = handle.contentHash
        val request = DeliveryRequest(
            orderId = order.id,
            pairingId = pid,
            contentHash = hash,
            details = details,
            importId = handle.importId,
            revokeEpoch = handle.revokeEpoch,
        )
        _status.value = LoopStatus(LoopPhase.RUNNING, CurrentItem(order.id, details.fileName, 0L, details.sizeBytes, preparing = false))
        val outcome = when (val attempt = deliverWithRetries(request, round)) {
            is DeliveryAttemptResult.Outcome -> attempt.outcome
            is DeliveryAttemptResult.Stop -> return StepResult.Exit(attempt.reason)
        }
        return when (outcome) {
            is DeliveryOutcome.Confirmed -> {
                val receipt = outcome.receipt
                val valid = receipt.queueSequence == order.id &&
                    receipt.pairingId == pid &&
                    (receipt.contentHash == null || receipt.contentHash == hash)
                val fact = itemAudit(
                    AuditKinds.ITEM_CONFIRMED,
                    order.mediaId,
                    mapOf(
                        "queueSequence" to order.id.toString(),
                        "sourceVersion" to order.sourceVersion,
                        "contentHash" to hash,
                        "receiptRef" to receipt.receiptId,
                    ),
                )
                if (!valid) {
                    log.log("order ${order.id}: receipt does not match the request; treating as item failure")
                    fail(order, progress, "receipt_mismatch")
                } else if (store.transition(
                        order.id,
                        setOf(OrderState.TRANSFERRING),
                        OrderState.CONFIRMED,
                        receipt = true,
                        advance = progress.advance,
                        scanTo = progress.scanTo,
                        // 同一次事务落库：CONFIRMED、hash 映射、游标推进与确认审计。
                        audit = fact,
                    )
                ) {
                    countPersisted(fact)
                    facts.update { it.copy(doneThisRound = it.doneThisRound + 1) }
                    onSettled()
                    recovered("a photo was confirmed")
                }
                bump()
                StepResult.Next
            }
            DeliveryOutcome.SourceMissing -> {
                // 原图在供数期间被删 / 被改：源已删，不计失败；丢弃桌面半截（句柄由外层 withHeldImport 释放）。
                val fact = itemAudit(AuditKinds.ITEM_SOURCE_MISSING, order.mediaId, mapOf("queueSequence" to order.id.toString()))
                if (store.transition(
                        order.id,
                        setOf(OrderState.TRANSFERRING),
                        OrderState.SKIPPED_SOURCE_MISSING,
                        advance = progress.advance,
                        scanTo = progress.scanTo,
                        audit = fact,
                    )
                ) {
                    countPersisted(fact)
                    delivery.discardPartial(order.id, pid)
                    onSettled()
                }
                bump()
                StepResult.Next
            }
            is DeliveryOutcome.ItemFailure -> {
                fail(order, progress, outcome.reason)
                StepResult.Next
            }
            is DeliveryOutcome.PathFailure -> {
                // 路径失败：order 保持「传输中」可续传，不计失败次数，退出循环并登记探测（句柄由外层 withHeldImport 释放）。
                log.log("order ${order.id}: path failure (${outcome.reason}); leaving it resumable")
                StepResult.Exit(WaitReason.DESKTOP_UNREACHABLE)
            }
            is DeliveryOutcome.PeerFailure -> {
                // 契约 §5：对端失败——退出循环，不计次数，原因带回手机显示，等下一次唤醒。
                log.log("order ${order.id}: desktop cannot store it (${outcome.kind}/${outcome.code}); waiting for the next wake")
                StepResult.Exit(waitReasonOf(outcome.kind))
            }
            DeliveryOutcome.PairingLost -> StepResult.Exit(WaitReason.NOT_PAIRED)
            is DeliveryOutcome.NeedsUpdate -> {
                // 版本不兼容兜底（握手时兼容但途中对端变更）：不计次数，order 保持可续传。
                log.log("order ${order.id}: version mismatch (${outcome.side} outdated); leaving it resumable")
                StepResult.Exit(waitReasonOf(outcome.side))
            }
        }
    }

    private fun retryDecision(round: Round, requestPairingId: PairingId): RetryDecision {
        if (control.paused()) return RetryDecision.Stop(null)
        waitReasonOf(conditions(), round.userPresent)?.let { return RetryDecision.Stop(it) }
        if (!foreground.isHeld()) return RetryDecision.Stop(WaitReason.FGS_BLOCKED)
        val currentPid = pairingId() ?: return RetryDecision.Stop(WaitReason.NOT_PAIRED)
        if (currentPid != requestPairingId) return RetryDecision.AbortRetry
        return RetryDecision.Retry
    }

    /**
     * 传输单张并根据结果执行有限重试：
     * - [DeliveryOutcome.ItemFailure]：维持既有语义，立即重试 1 次（独立计数，不占 `PathFailure` 预算）；
     * - [DeliveryOutcome.PathFailure]（非 `pairing_changed`）：仅在网络条件、FGS 租约与未暂停均满足时，
     *   同轮最多短退避原地重试 2 次（2s / 4s）。
     */
    private suspend fun deliverWithRetries(
        request: DeliveryRequest,
        round: Round,
        logItemRetry: Boolean = true,
    ): DeliveryAttemptResult {
        var itemRetries = 0
        var pathRetries = 0
        while (true) {
            if (itemRetries + pathRetries > 0) _status.update { it.copy(current = it.current?.copy(bytesSent = 0)) }
            val outcome = deliverOnce(request)
            when {
                outcome is DeliveryOutcome.ItemFailure && !outcome.permanent && itemRetries == 0 -> {
                    itemRetries++
                    if (logItemRetry) {
                        log.log("order ${request.orderId}: item failure (${outcome.reason}); retrying once")
                    }
                }
                outcome is DeliveryOutcome.PathFailure &&
                    outcome.reason != "pairing_changed" &&
                    pathRetries < PATH_FAILURE_RETRY_DELAYS_MS.size -> {
                    currentCoroutineContext().ensureActive()
                    when (val pre = retryDecision(round, request.pairingId)) {
                        RetryDecision.Retry -> Unit
                        RetryDecision.AbortRetry -> return DeliveryAttemptResult.Outcome(outcome)
                        is RetryDecision.Stop -> return DeliveryAttemptResult.Stop(pre.reason)
                    }
                    val backoffMs = PATH_FAILURE_RETRY_DELAYS_MS[pathRetries]
                    pathRetries++
                    log.log(
                        "flow path_failure retry: orderId=${request.orderId} " +
                            "attempt=$pathRetries/${PATH_FAILURE_RETRY_DELAYS_MS.size} " +
                            "reason=${outcome.reason} backoffMs=$backoffMs",
                    )
                    delayMs(backoffMs)
                    currentCoroutineContext().ensureActive()
                    when (val post = retryDecision(round, request.pairingId)) {
                        RetryDecision.Retry -> Unit
                        RetryDecision.AbortRetry -> return DeliveryAttemptResult.Outcome(outcome)
                        is RetryDecision.Stop -> return DeliveryAttemptResult.Stop(post.reason)
                    }
                }
                else -> return DeliveryAttemptResult.Outcome(outcome)
            }
        }
    }

    private suspend fun deliverOnce(request: DeliveryRequest): DeliveryOutcome =
        try {
            withContext(io) {
                delivery.deliver(request) { bytes ->
                    _status.update { s -> s.current?.let { s.copy(current = it.copy(bytesSent = bytes)) } ?: s }
                    foreground.renew()
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            // 端口没分类的异常：保守地当作这一张的问题（计次数、有上限），不当路径失败（那会无限续）。
            DeliveryOutcome.ItemFailure("unclassified: ${failure.javaClass.simpleName}")
        }

    private fun fail(order: Order, progress: Progress, reason: String) {
        // 故意不在这里调用失败通知（FailureNotifier 代码保留供后续按分类启用）：当前兜底对账可自愈多数单张失败；
        // 结构测试 ARCH14UiWiringTest 锁定 main 中无 postFailure 调用点。
        val code = when (reason.substringBefore(':')) {
            "import", "provider" -> OrderError.READ
            "rejected", "pushed", "receipt_mismatch" -> OrderError.SAVE
            "connection" -> OrderError.CONNECTION
            else -> OrderError.UNKNOWN
        }
        val fact = itemAudit(AuditKinds.ITEM_ATTENTION, order.mediaId, mapOf("reason" to code.name, "queueSequence" to order.id.toString()))
        if (store.transition(
                order.id,
                setOf(OrderState.TRANSFERRING),
                OrderState.FAILED,
                countAttempt = true,
                error = code,
                advance = progress.advance,
                scanTo = progress.scanTo,
                audit = fact,
            )
        ) {
            countPersisted(fact)
        }
        bump()
    }

    /** 这张照片有了结局、离开待办。 */
    private fun onSettled() {
        facts.update { it.copy(pending = (it.pending - 1).coerceAtLeast(0)) }
    }

    // ---------------------------------------------------------------- 对账补传：桌面缺失

    /**
     * 分页向桌面确认已确认照片是否仍在：缺失且原图仍在时新建 order 待传，原图也没了只记审计 `unrecoverable`。
     */
    private suspend fun runRemotePresence(): Int {
        var after = 0L
        var requeued = 0
        while (true) {
            val page = store.confirmedWithHashAfter(after, REMOTE_PRESENCE_PAGE_SIZE)
            if (page.isEmpty()) break
            val missing = try {
                withContext(io) { presence.missing(page.mapNotNull { it.contentHash }.distinct()) }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (unreachable: Exception) {
                log.log("presence probe failed (${unreachable.javaClass.simpleName}); retrying next reconcile round")
                break
            }
            for (order in page) {
                val hash = order.contentHash ?: continue
                if (hash !in missing || !inScope(order.bucketId, order.dateAddedSec, order.mediaId)) continue
                if (order.sourceMissing) {
                    // 桌面缺且手机原图也已删：仅落 unrecoverable 审计，不建行、不弹横幅。
                    val pairingKey = pairingId()?.value ?: order.pairingId
                    store.appendAuditOnce(
                        "unrecoverable:${order.id}:$pairingKey",
                        audit(AuditKinds.RECONCILIATION_RESOLVED, mapOf("disposition" to "UNRECOVERABLE", "contentHash" to hash)),
                    )
                    continue
                }
                val fact = audit(AuditKinds.RECONCILIATION_RESOLVED, mapOf("disposition" to "REUPLOAD", "contentHash" to hash))
                store.insert(
                    NewOrder(order.mediaId, order.sourceVersion, order.bucketId, hash, OrderState.PENDING, order.pairingId, order.locationRedacted, order.dateAddedSec, order.fileName),
                    audit = fact,
                )
                countPersisted(fact)
                requeued++
            }
            after = page.last().id
        }
        if (requeued > 0) {
            log.log("presence: desktop is missing $requeued confirmed photos; re-uploading")
            facts.update { it.copy(pending = it.pending + requeued) }
        }
        bump()
        return requeued
    }

    // ---------------------------------------------------------------- 对账：目录来源

    /**
     * 目录来源的全集对账（只在带 reconcile 的轮跑）：[folderDiscovery] 完整枚举 + registry 对账
     * （新项分配 ID、缺席项删除），把「当前目录里、还没有当前版本行」的项建 **PENDING** 行——
     * 交给现有 retry 取件路径（范围判定 inScope 对目录 bucket 恒真，见装配）。已确认同版本的行不动。
     * 授权失效时 [folderDiscovery] 抛 [SourceUnavailableException]：整轮进 WAITING，什么都不建。
     */
    private suspend fun folderEnroll(pid: PairingId) {
        val discovery = folderDiscovery ?: return
        // 枚举（SAF 递归读）放 io；**建行留在写者线程**（order store 单写者，off-writer 直接 IllegalStateException）。
        val snapshots = withContext(io) { discovery.invoke().toList() }
        for (snapshot in snapshots) {
            if (!inScope(snapshot.bucketId, snapshot.dateAddedSec, snapshot.mediaId)) continue
            if (!needsNewOrder(snapshot)) continue
            // 与脏扫描建行同一判定（needsNewOrder 幂等：同轮扫到也不重复）；PENDING = 还没导入，交给 retry 取件。
            val name = withContext(io) { media.lookup(snapshot.mediaId) }?.takeIf { it.snapshot.sourceVersion == snapshot.sourceVersion }?.fileName
            store.insert(NewOrder(snapshot.mediaId, snapshot.sourceVersion, snapshot.bucketId, null, OrderState.PENDING, pid.value, dateAddedSec = snapshot.dateAddedSec, fileName = name))
            log.log("folder ${snapshot.mediaId}: enrolled ${snapshot.sourceVersion}")
        }
        bump()
    }

    // ---------------------------------------------------------------- 对账：原图还在吗

    /** [sourcePresencePlan] 的结果：要打 / 要清 `source_missing` 的 order id。 */
    private class SourcePresencePlan(val mark: List<Long>, val clear: List<Long>)

    /**
     * 对账轮入口（不持有 FGS）：按各来源差集更新 `source_missing`（不碰跳过/在途行、不改 updated_at，
     * 不在范围不等于删除，且所有相关来源均可信才写入）。返回值表示本轮缺席结果是否可信。
     */
    private suspend fun reconcileSourcePresence(): Boolean {
        if (control.waitReason() == WaitReason.SOURCE_UNAVAILABLE) {
            // 来源不可用等待中时缺席结论不可信，暂不写源缺失。
            log.log("source_missing: a source is unavailable; absence proves nothing, skipped")
            return false
        }
        val started = System.nanoTime()
        val plan = try {
            withContext(io) { sourcePresencePlan() }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (unavailable: SourceUnavailableException) {
            // 目录来源撤权需交由 runCycle 外层进 SOURCE_UNAVAILABLE，不可作为普通读失败吞掉。
            throw unavailable
        } catch (failure: Exception) {
            log.log("source_missing: source read failed (${failure.javaClass.simpleName}: ${failure.message}); nothing written")
            return false
        }
        if (plan == null) {
            log.log("source_missing: a source could not confirm which items are gone; nothing written")
            return false
        }
        // 写在写者上（读在 io 上）。读完到写之间行可能变了：setSourceMissing 只改仍是 CONFIRMED 的行，改不到就算了。
        val marked = plan.mark.count { store.setSourceMissing(it, true) }
        val cleared = plan.clear.count { store.setSourceMissing(it, false) }
        log.log("source_missing: marked $marked cleared $cleared (${msSince(started)}ms)")
        if (marked + cleared > 0) bump()
        return true
    }

    /** 两路归并：范围内照片（按 `_id`）× 当前行（按 media_id）；列表里没有的再按 id 回查一次。null = 读不出来。 */
    private fun sourcePresencePlan(): SourcePresencePlan? {
        val clear = ArrayList<Long>()
        val unlisted = ArrayList<Order>()
        media.readInScope(0L) { snapshots ->
            store.readCurrentOrders { orders ->
                val s = snapshots.iterator()
                var snap = if (s.hasNext()) s.next() else null
                for (order in orders) {
                    if (order.state != OrderState.CONFIRMED) continue
                    while (snap != null && snap.mediaId < order.mediaId) snap = if (s.hasNext()) s.next() else null
                    if (snap?.mediaId == order.mediaId) {
                        if (order.sourceMissing) clear += order.id
                        continue
                    }
                    if (!inScope(order.bucketId, order.dateAddedSec, order.mediaId)) continue
                    unlisted += order
                }
            }
        }
        if (unlisted.isEmpty()) return SourcePresencePlan(emptyList(), clear)
        val existing = media.existingIds(unlisted.map { it.mediaId }) ?: return null
        val mark = ArrayList<Long>()
        for (order in unlisted) {
            val present = order.mediaId in existing
            if (!present && !order.sourceMissing) mark += order.id
            if (present && order.sourceMissing) clear += order.id
        }
        return SourcePresencePlan(mark, clear)
    }

    // ---------------------------------------------------------------- 待办（现算）

    /** 在写者上重算待办并发进视图。非对账语境（收尾 / UI 刷新）：目录段不重枚举，在途行由 order 表覆盖。 */
    private suspend fun refreshPending() {
        setPending(withContext(io) { countTodo(reconcile = false) })
    }

    /** 这张（这个版本）是不是待办：不在跳过名单里，且当前行不是同版本的结局。 */
    private fun isTodo(snapshot: MediaSnapshot, current: Order?, skipped: Boolean): Boolean =
        !skipped && !(current != null && current.sourceVersion == snapshot.sourceVersion && current.state.isSettled)

    /**
     * 精确待办计数（只读元数据）：扫描脏时跑全量差集；不脏时仅计 G 之后新照 + 范围内在途行；
     * reconcile 为 true 且存在目录来源时额外查目录全集以发现新素材。
     */
    private fun countTodo(reconcile: Boolean): Int {
        if (store.scanState().dirty) return todoTargets().size
        val todo = HashSet<Long>()
        for (volume in media.volumeNames()) {
            val g = store.volumeState(volume) ?: continue
            media.readChangedSince(volume, g.generation, g.generationMediaId) { snapshots ->
                snapshots.forEach { s -> if (isTodo(s, store.currentForMedia(s.mediaId), store.isSkipped(s.mediaId))) todo += s.mediaId }
            }
        }
        for (order in store.currentInStates(OPEN)) {
            if (order.mediaId in todo || !inScope(order.bucketId, order.dateAddedSec, order.mediaId) || store.isSkipped(order.mediaId)) continue
            todo += order.mediaId
        }
        return todo.size
    }

    /** 全量差集：范围内照片（按 `_id`）× 当前行（按 media_id）× 跳过名单（按 media_id），三路归并，只读元数据。 */
    private fun todoTargets(): List<SkipTarget> {
        val out = ArrayList<SkipTarget>()
        media.readInScope(0L) { snapshots ->
            store.readCurrentOrders { orders ->
                store.readSkipList { skips ->
                    val o = orders.iterator()
                    val k = skips.iterator()
                    var order = if (o.hasNext()) o.next() else null
                    var skip = if (k.hasNext()) k.next() else null
                    var last = Long.MIN_VALUE
                    for (s in snapshots) {
                        // 按 `_id` 升序；万一 MediaProvider 给出重复 / 回退的行，跳过而不是抛（旧 DiffPlanner 在这里崩过）。
                        if (s.mediaId <= last) continue
                        last = s.mediaId
                        while (order != null && order.mediaId < s.mediaId) order = if (o.hasNext()) o.next() else null
                        while (skip != null && skip < s.mediaId) skip = if (k.hasNext()) k.next() else null
                        val current = order?.takeIf { it.mediaId == s.mediaId }
                        if (isTodo(s, current, skip == s.mediaId)) out += SkipTarget(s.mediaId, s.sourceVersion, s.bucketId, s.dateAddedSec)
                    }
                }
            }
        }
        return out
    }

    companion object {
        private const val SOURCE_BATCH = 64
        private const val RETRY_BATCH = 32
        /** 同轮 `pathFailure` 短退避等待序列（2s / 4s，总额外退避封顶 6s）。 */
        internal val PATH_FAILURE_RETRY_DELAYS_MS = listOf(2_000L, 4_000L)

        /**
         * `fetch_failed` 与 `pairing_mismatch` 属于暂时性拒绝，下轮再试；其余拒绝对该照片持久记下不再尝试。
         */
        private val TRANSIENT_SUPERSEDE_REFUSALS = setOf(SupersedeRefusal.FETCH_FAILED, SupersedeRefusal.PAIRING_MISMATCH)
        private val OPEN = OrderState.entries.filter { it.isOpen }.toSet()

        /** 在跑时合并进来的这些触发意味着待办可能变了：当场重算（只读元数据），不等这一轮结束。 */
        private const val RETRY_PROBES_LOG = "4 probes after 10/20/40/80 min"

        private val RECOUNT_WHILE_RUNNING = setOf(
            TriggerReason.MEDIA_CHANGE,
            TriggerReason.FOREGROUND_MEDIA_CHANGE,
            TriggerReason.SCOPE_ADDED,
            TriggerReason.APP_FOREGROUND,
        )
    }
}

/** [FlowEngine.view] 里运行态之外的事实。 */
internal data class ViewFacts(
    val paused: Boolean = false,
    val waitReason: WaitReason? = null,
    val pending: Int = 0,
    val doneThisRound: Int = 0,
    val desktopHealth: DesktopHealth? = null,
)

/** 暂停压过一切；在跑（含检查阶段）是 RUNNING；有等待原因是 WAITING；否则 IDLE。 */
internal fun engineViewOf(status: LoopStatus, facts: ViewFacts): EngineView {
    val state = when {
        facts.paused -> GlobalState.PAUSED
        status.phase != LoopPhase.IDLE -> GlobalState.RUNNING
        facts.waitReason != null -> GlobalState.WAITING
        else -> GlobalState.IDLE
    }
    return EngineView(
        state = state,
        waitReason = facts.waitReason.takeIf { state == GlobalState.WAITING },
        pending = facts.pending,
        doneThisRound = facts.doneThisRound,
        current = status.current.takeIf { state == GlobalState.RUNNING && status.running },
        desktopHealth = facts.desktopHealth,
    )
}
