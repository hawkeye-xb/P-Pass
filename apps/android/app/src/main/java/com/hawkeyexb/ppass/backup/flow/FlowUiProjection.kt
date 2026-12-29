// 逐张循环的 UI 纯函数投影（合并引擎视图与账目计数供 HomeScreen 与通知使用）。
package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.BackupTriplet
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.backup.order.OrderStore
import com.hawkeyexb.ppass.backup.order.ScopeTimeOf
import com.hawkeyexb.ppass.backup.tripletOf
import com.hawkeyexb.ppass.ui.BackupUiState

/** 首页所需的全量状态事实（[countsReadable] 为 false 时计数字段均为占位 0，不得据此判完成或失败）。 */
data class FlowProjection(
    val view: EngineView?,
    val confirmed: Long,
    val inScopeTotal: Long?,
    val failed: Long,
    /** 尚未进入终态的在途行计数（PAUSED / QUEUED / TRANSFERRING / FAILED）。 */
    val unfinished: Long = 0L,
    val lastSuccessAt: Long = 0L,
    /** 确认水位之后新出现的「原图已从手机相册删除」张数（供横幅提示）。 */
    val missingSourceUnacknowledged: Long = 0L,
    val missingSourceAcknowledged: Long = 0L,
    val fgsBlock: FgsBlockReason? = null,
    val skippedByUser: Long = 0L,
    val skippedByUserTotal: Long = 0L,
    /** 账本计数是否成功读取；false 表示计数字段为占位 0（不得据此判完成或失败）。 */
    val countsReadable: Boolean = true,
    val details: List<SyncRow>? = null,
) {
    val state: GlobalState get() = view?.state ?: GlobalState.IDLE

    /** 只在 [GlobalState.WAITING] 时非空。 */
    val waitReason: WaitReason? get() = view?.waitReason?.takeIf { state == GlobalState.WAITING }

    /** 当前这一张：只在备份中才有。 */
    val current: CurrentItem? get() = view?.current?.takeIf { state == GlobalState.RUNNING }

    /** 「待备份 K」= 待办大小（唯一来源），null 表示尚未算出。 */
    val remaining: Long? get() = view?.pending?.toLong()

    /** 英雄区已备份数：`n - remaining - skippedByUser`，避免原图删改时 `m > n`；未知时退回 [confirmed]。 */
    val done: Long
        get() {
            val n = inScopeTotal ?: return confirmed
            val k = remaining ?: return confirmed
            return (n - k - skippedByUser).coerceIn(0L, n)
        }

    val paused: Boolean get() = state == GlobalState.PAUSED
    val running: Boolean get() = state == GlobalState.RUNNING

    companion object {
        /** 读库失败时的投影：计数字段置为占位 0 且 [countsReadable] 为 false，保留 n 与引擎视图。 */
        fun unreadable(inScopeTotal: Long?, view: EngineView?): FlowProjection = FlowProjection(
            view = view,
            confirmed = 0L,
            inScopeTotal = inScopeTotal,
            failed = 0L,
            countsReadable = false,
        )

        /** 读取 order 表与 [FlowControl] 组装账目事实；引擎视图单独变化时仅 `copy(view = …)` 即可。 */
        fun facts(
            store: OrderStore,
            control: FlowControl,
            bucketIds: Set<Long>?,
            inScopeTotal: Long?,
            view: EngineView?,
            sinceSec: Long? = null,
            scopeTimeOf: ScopeTimeOf? = null,
            details: List<SyncRow>? = null,
        ): FlowProjection {
            // 已有明细时不再用计数查询重读开放项，避免失权来源破坏其他来源的摘要。
            val scoped = if (details == null) store.countCurrentByState(bucketIds, sinceSec, scopeTimeOf) else emptyMap()
            val skipped = if (details == null) scoped[OrderState.SKIPPED_BY_USER] ?: 0L
                else store.countSkipped(bucketIds, sinceSec, scopeTimeOf)
            val ackAt = control.missingSourceAckAt()
            return FlowProjection(
                view = view,
                confirmed = store.countConfirmedPresent(bucketIds, sinceSec, scopeTimeOf),
                inScopeTotal = inScopeTotal,
                details = details,
                failed = details?.count { it.failure != null }?.toLong() ?: scoped[OrderState.FAILED] ?: 0L,
                unfinished = details?.size?.toLong() ?: OrderState.entries.filter { it.isOpen }.sumOf { scoped[it] ?: 0L },
                lastSuccessAt = store.lastConfirmedAtMs(),
                missingSourceUnacknowledged = store.countSourceMissingSkipped(afterMs = ackAt),
                missingSourceAcknowledged = if (ackAt > 0) store.countSourceMissingSkipped(afterMs = 0L, upToMs = ackAt) else 0L,
                fgsBlock = control.fgsBlock(),
                skippedByUser = skipped,
                skippedByUserTotal = if (bucketIds == null && sinceSec == null) skipped else store.countSkipped(),
            )
        }

        /** 由运行态、持久暂停/等待原因与 [remaining] 合成统一投影（[remaining] 为 null 时视图未知）。 */
        fun of(
            store: OrderStore,
            status: LoopStatus,
            control: FlowControl,
            bucketIds: Set<Long>?,
            inScopeTotal: Long?,
            remaining: Long? = null,
            scopeTimeOf: ScopeTimeOf? = null,
            details: List<SyncRow>? = null,
        ): FlowProjection = facts(
            store, control, bucketIds, inScopeTotal,
            scopeTimeOf = scopeTimeOf,
            details = details,
            view = remaining?.let {
                engineViewOf(status, ViewFacts(paused = control.paused(), waitReason = control.waitReason(), pending = it.toInt()))
            },
        )
    }
}

/** 将投影映射为首页状态；NOT_PAIRED 不走 Waiting（由配对失效红卡承接）。 */
fun backupUiStateOf(p: FlowProjection, noAlbums: Boolean = false): BackupUiState {
    val v = p.view
    return when (p.state) {
        GlobalState.PAUSED -> BackupUiState.Paused
        GlobalState.RUNNING -> {
            val current = p.current ?: return BackupUiState.Preparing
            val (done, total) = roundOrdinalOf(v?.doneThisRound ?: 0, v?.pending ?: 0)
            BackupUiState.Sending(done = done, total = total, currentFile = current.fileName)
        }
        GlobalState.WAITING -> p.waitReason?.takeIf { it != WaitReason.NOT_PAIRED }?.let { BackupUiState.Waiting(it) }
            ?: idleUiStateOf(p, noAlbums)
        GlobalState.IDLE -> idleUiStateOf(p, noAlbums)
    }
}

private fun idleUiStateOf(p: FlowProjection, noAlbums: Boolean): BackupUiState = when {
    noAlbums -> BackupUiState.NoAlbums
    !p.countsReadable -> BackupUiState.Idle
    p.failed > 0 -> BackupUiState.Trouble(p.failed)
    flowAllDone(p) -> BackupUiState.AllSafe(ingested = p.done.toInt(), duplicates = 0)
    else -> BackupUiState.Idle
}

/** 本轮序号「第 x / y 张」，确保分母不小于分子以防并发改待办导致倒挂。 */
internal fun roundOrdinalOf(doneThisRound: Int, pending: Int): Pair<Int, Int> {
    val done = doneThisRound.coerceAtLeast(0) + 1
    return done to (doneThisRound.coerceAtLeast(0) + pending.coerceAtLeast(0)).coerceAtLeast(done)
}

/** 范围内每一张都已有结局（有待办时以待办为 0 为准，且需至少确认过 1 张且无未完成行）。 */
internal fun flowAllDone(p: FlowProjection): Boolean {
    if (!p.countsReadable) return false
    p.remaining?.let { k -> if (p.inScopeTotal != null) return k == 0L && p.done > 0 }
    if (p.confirmed <= 0 || p.unfinished != 0L) return false
    return p.remaining?.let { it == 0L } ?: (p.inScopeTotal == null || p.confirmed >= p.inScopeTotal)
}

/** 首次精确待办算出前返回 null，避免英雄区误报「照片都存好了」或闪现 `confirmed > n`。 */
fun visibleEngineView(view: EngineView, pendingKnown: Boolean): EngineView? = view.takeIf { pendingKnown }

/**
 * 英雄区三元组：m = [FlowProjection.done]（`n - remaining - skippedByUser`）、n = 范围内总数、K = 待办。
 * 未选/读不到范围、账本不可读或 n 未知时返回 null。
 */
fun flowTripletOf(p: FlowProjection, bucketIds: Set<Long>?): BackupTriplet? {
    if (bucketIds == null || !p.countsReadable) return null
    val n = p.inScopeTotal ?: return null
    return tripletOf(
        n = n,
        confirmedCount = p.done,
        lastSuccessAt = p.lastSuccessAt,
        hasFailedNeedsUser = p.failed > 0L,
        pausedByUser = p.paused,
        remaining = p.remaining,
        skippedByUser = p.skippedByUser,
    )
}

/** 英雄区主按钮背后的持久命令（与当前投影同源路由）。 */
enum class FlowCommand { Pause, Continue, Retry, Wake }

/** 按当前投影决定按钮指令：暂停→继续，运行→暂停，其余有失败则重试否则唤醒。 */
fun flowCommandOf(p: FlowProjection): FlowCommand = when (p.state) {
    GlobalState.PAUSED -> FlowCommand.Continue
    GlobalState.RUNNING -> FlowCommand.Pause
    GlobalState.IDLE, GlobalState.WAITING -> if (p.failed > 0) FlowCommand.Retry else FlowCommand.Wake
}

/** 手机侧已删除原图的只读跳过提示（永不重试）。 */
data class MissingSourceNotice(val count: Int)

fun flowMissingSourceNotice(p: FlowProjection): MissingSourceNotice? =
    p.missingSourceUnacknowledged.takeIf { it > 0 }?.let { MissingSourceNotice(it.toInt()) }

/** 当前项字节进度千分比（首页进度条与 FGS 通知共用）；总字节未知或未传时返回 null。 */
fun transferPermilleOf(current: CurrentItem?): Int? {
    val item = current ?: return null
    if (item.totalBytes <= 0) return null
    return ((item.bytesSent.coerceIn(0, item.totalBytes) * 1000) / item.totalBytes).toInt()
}

/**
 * 设置页「取消剩余 N 张」行的 N（仅已暂停/等待中展示；配对失效时返回 null 因出路是重连而非取消）。
 * 确认弹窗不读此值，改用点击瞬间的 [RemainingSnapshot] 快照。
 */
fun cancelRemainingRowCount(p: FlowProjection?, pairingLost: Boolean): Long? {
    if (p == null || pairingLost) return null
    if (p.state != GlobalState.PAUSED && p.state != GlobalState.WAITING) return null
    return p.remaining?.takeIf { it > 0 }
}

/** 「已跳过的照片 N 张 · 点击恢复」的 N；配对失效时仍展示（恢复只改本机账目）。 */
fun skippedRowCount(p: FlowProjection?): Long? = p?.skippedByUserTotal?.takeIf { it > 0 }

/** 等待原因对应的状态栏提示文案；NOT_PAIRED 由红卡承接故返回 null，FGS 受阻按 [FlowProjection.fgsBlock] 细分。 */
fun waitReasonTextRes(p: FlowProjection): Int? {
    if (p.state != GlobalState.WAITING) return null
    val reason = p.waitReason ?: return null
    return waitReasonTextRes(reason, p.fgsBlock)
}

internal fun waitReasonTextRes(reason: WaitReason, fgsBlock: FgsBlockReason?): Int? = when (reason) {
    WaitReason.NOT_PAIRED -> null
    WaitReason.DISABLED -> R.string.state_waiting_disabled
    WaitReason.WIFI -> R.string.wifi_deferred_hint
    WaitReason.BATTERY -> R.string.state_waiting_battery
    WaitReason.FGS_BLOCKED -> fgsBlockNoticeRes(fgsBlock) ?: R.string.state_background_protection_unknown
    WaitReason.DESKTOP_UNREACHABLE -> R.string.state_waiting_desktop_unreachable
    WaitReason.DESKTOP_STORAGE_FULL -> R.string.state_waiting_desktop_full
    WaitReason.DESKTOP_LIBRARY_UNAVAILABLE -> R.string.state_waiting_desktop_library
    WaitReason.DESKTOP_STORAGE_ERROR -> R.string.state_waiting_desktop_error
    WaitReason.UNEXPECTED_ERROR -> R.string.state_waiting_unexpected_error
    WaitReason.DESKTOP_INTERNAL -> R.string.state_waiting_desktop_internal
    WaitReason.PHONE_OUTDATED -> R.string.state_waiting_phone_outdated
    WaitReason.DESKTOP_OUTDATED -> R.string.state_waiting_desktop_outdated
    WaitReason.SOURCE_UNAVAILABLE -> R.string.state_waiting_source_unavailable
}

/** 桌面剩余空间不足 5 GiB 预警（已因桌面存满而等待时不重复展示）。 */
fun desktopLowSpaceWarning(p: FlowProjection?): Boolean {
    val v = p?.view ?: return false
    if (v.desktopHealth?.lowSpace != true) return false
    return p.waitReason != WaitReason.DESKTOP_STORAGE_FULL
}

/** 字节停滞判定门槛（与等待循环桌面询问门槛一致，远低于 3 分钟断开阈值）。 */
internal const val TRANSFER_SLOW_AFTER_MS = LOCAL_IDLE_STALL_THRESHOLD_MS

/** 单行文件名的最大宽度单位（ASCII=1，CJK/全角/emoji=2）。 */
internal const val TRANSFER_FILE_NAME_MAX_UNITS = 26

/** 单张停滞判据标记（记录 [orderId] 字节数变为 [bytesSent] 的单调时刻 [atMs]）。 */
data class TransferMark(val orderId: Long, val bytesSent: Long, val atMs: Long)

/** 换张、首次见到或字节数推进时以 [nowMs] 重新打点；字节未动则保留原标记累积静默时长。 */
fun advanceTransferMark(previous: TransferMark?, current: CurrentItem?, nowMs: Long): TransferMark? {
    val item = current ?: return null
    if (previous == null || previous.orderId != item.orderId || previous.bytesSent != item.bytesSent) {
        return TransferMark(item.orderId, item.bytesSent, nowMs)
    }
    return previous
}

/** 传输节奏（[FINISHING] 表示字节已发完在等桌面落库，字节不动属于正常阶段）。 */
enum class TransferPace { MOVING, SLOW, FINISHING }

fun transferPaceOf(
    current: CurrentItem,
    mark: TransferMark?,
    nowMs: Long,
    slowAfterMs: Long = TRANSFER_SLOW_AFTER_MS,
): TransferPace {
    if (current.totalBytes > 0 && current.bytesSent >= current.totalBytes) return TransferPace.FINISHING
    val m = mark?.takeIf { it.orderId == current.orderId && it.bytesSent == current.bytesSent }
        ?: return TransferPace.MOVING
    return if (nowMs - m.atMs >= slowAfterMs) TransferPace.SLOW else TransferPace.MOVING
}

/**
 * 首页「当前这一张」那一块显示的全部东西。
 * - [fileName]：已做中间截断（保住扩展名），单行；
 * - [bytesText]：「12.3 / 189 MB」；总字节未知 → null；
 * - [pace] / [quietSeconds]：节奏，以及字节已经多少秒没动（只在 [TransferPace.SLOW] 时显示）。
 */
data class TransferRow(
    val fileName: String,
    val bytesText: String?,
    val pace: TransferPace,
    val quietSeconds: Int,
    val stage: Int = if (pace == TransferPace.FINISHING) R.string.sync_saving else R.string.sync_sending,
)

fun transferRowOf(current: CurrentItem?, mark: TransferMark?, nowMs: Long): TransferRow? {
    val item = current ?: return null
    val quiet = mark?.takeIf { it.orderId == item.orderId && it.bytesSent == item.bytesSent }
        ?.let { ((nowMs - it.atMs).coerceAtLeast(0) / 1000).toInt() } ?: 0
    return TransferRow(
        fileName = middleEllipsize(item.fileName),
        stage = item.stageRes(),
        bytesText = bytesProgressText(item.bytesSent, item.totalBytes)
            ?: item.bytesSent.takeIf { it > 0 }?.let { "$it B" },
        pace = transferPaceOf(item, mark, nowMs),
        quietSeconds = quiet,
    )
}

private const val ELLIPSIS = "…"

/** 一个码点占几个宽度单位：中日韩 / 谚文 / 全角 / emoji 算 2，其余算 1。 */
internal fun displayUnits(codePoint: Int): Int = when (codePoint) {
    in 0x1100..0x115F, in 0x2E80..0xA4CF, in 0xAC00..0xD7A3, in 0xF900..0xFAFF, in 0xFE30..0xFE4F,
    in 0xFF00..0xFF60, in 0xFFE0..0xFFE6, in 0x1F300..0x1FAFF, in 0x20000..0x3FFFD -> 2
    else -> 1
}

internal fun displayUnits(s: String): Int = s.codePoints().toArray().sumOf { displayUnits(it) }

/** 按码点做文件名中间截断（Compose 1.7 TextOverflow 只有尾部省略），保留扩展名且不切开代理对/emoji。 */
fun middleEllipsize(name: String, maxUnits: Int = TRANSFER_FILE_NAME_MAX_UNITS): String {
    if (displayUnits(name) <= maxUnits) return name
    val cps = name.codePoints().toArray()
    val budget = (maxUnits - 1).coerceAtLeast(2) // 预留一个单位给「…」
    val dot = name.lastIndexOf('.')
    val extUnits = if (dot > 0 && name.length - dot - 1 in 1..8) displayUnits(name.substring(dot)) else 0
    var tailBudget = budget - budget / 2
    if (extUnits > tailBudget && extUnits <= budget - 1) tailBudget = extUnits
    val headBudget = budget - tailBudget

    val head = StringBuilder()
    var used = 0
    for (cp in cps) {
        val w = displayUnits(cp)
        if (used + w > headBudget) break
        head.appendCodePoint(cp)
        used += w
    }
    val tail = ArrayDeque<Int>()
    used = 0
    for (k in cps.indices.reversed()) {
        val w = displayUnits(cps[k])
        if (used + w > tailBudget) break
        tail.addFirst(cps[k])
        used += w
    }
    val tailText = StringBuilder().also { sb -> tail.forEach { sb.appendCodePoint(it) } }
    return "$head$ELLIPSIS$tailText"
}

/** 十进制 SI 单位格式化进度（1 MB = 1000×1000，与 Android API 26+ Formatter 一致）。 */
fun bytesProgressText(bytesSent: Long, totalBytes: Long): String? {
    if (totalBytes <= 0) return null
    if (totalBytes < 1000) return "${bytesSent.coerceIn(0, totalBytes)} / $totalBytes B"
    val (divisor, unit) = when {
        totalBytes >= 1_000_000_000L -> 1e9 to "GB"
        totalBytes >= 1_000_000L -> 1e6 to "MB"
        else -> 1e3 to "KB"
    }
    fun fmt(v: Long): String {
        if (v <= 0) return "0"
        val x = v / divisor
        return String.format(java.util.Locale.ROOT, if (x >= 100) "%.0f" else "%.1f", x)
    }
    return "${fmt(bytesSent.coerceIn(0, totalBytes))} / ${fmt(totalBytes)} $unit"
}
