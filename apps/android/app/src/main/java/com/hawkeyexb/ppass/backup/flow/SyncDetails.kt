package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.BackupScope
import com.hawkeyexb.ppass.backup.order.MediaDetails
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderError
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.backup.order.displayNameOnly

data class RetryKey(val id: Long, val pairingId: String, val mediaId: Long, val sourceVersion: String)
internal fun Order.retryKey() = RetryKey(id, pairingId, mediaId, sourceVersion)

data class SyncRow(
    val key: RetryKey,
    val name: String?,
    val size: Long?,
    val failure: Int?,
    val canRetry: Boolean,
    val sourceUnavailable: Boolean = false,
) {
    fun status(current: CurrentItem?): Int = when {
        sourceUnavailable -> R.string.state_waiting_source_unavailable
        current?.orderId == key.id -> current.stageRes(preparingLabel = R.string.sync_preparing_label)
        else -> failure ?: R.string.sync_waiting
    }
}

internal fun CurrentItem.stageRes(preparingLabel: Int = R.string.sync_preparing) = when {
    preparing -> preparingLabel
    transferPaceOf(this, null, 0) == TransferPace.FINISHING -> R.string.sync_saving
    else -> R.string.sync_sending
}

private fun Order.syncRow(scope: BackupScope, lookup: (Long) -> MediaDetails?): SyncRow? {
    val media = try {
        lookup(mediaId) ?: return null // 已删除，与暂时读不到不同。
    } catch (e: SourceUnavailableException) {
        // 仅处理来源明确报告的不可用；取消和账本异常不是单项失败。
        val reason = R.string.state_waiting_source_unavailable.takeIf { state == OrderState.FAILED }
        return SyncRow(retryKey(), fileName, null, reason, canRetry = false, sourceUnavailable = true)
    }
    val snapshot = media.snapshot
    if (snapshot.mediaId != mediaId || snapshot.sourceVersion != sourceVersion) return null
    if (!scope.contains(snapshot.bucketId, snapshot.dateAddedSec)) return null
    val failure = if (state != OrderState.FAILED) null else when (lastError) {
        OrderError.READ -> R.string.sync_error_read
        OrderError.CONNECTION -> R.string.sync_error_connection
        OrderError.SAVE -> R.string.sync_error_save
        else -> R.string.sync_error_unknown
    }
    return SyncRow(retryKey(), fileName ?: media.fileName.displayNameOnly(),
        media.sizeBytes.takeIf { it > 0 }, failure, failure != null)
}

/** 每个首页会话只保留当前开放订单的投影（包括已失效的空结果），不缓存路径或 URI。
 * 账本变更只查新增/变化项；相册、范围、权限变化及回到前台时由 holder 统一失效。 */
internal class SyncRowIndex {
    private var previousScope: BackupScope? = null
    private var entries = emptyMap<Order, SyncRow?>()

    @Synchronized fun invalidate() { entries = emptyMap() }

    @Synchronized fun project(
        orders: List<Order>,
        pairingId: String,
        scope: BackupScope,
        lookup: (Long) -> MediaDetails?,
    ): List<SyncRow> {
        if (scope != previousScope) invalidate()
        previousScope = scope
        val next = LinkedHashMap<Order, SyncRow?>()
        for (order in orders) {
            if (order.pairingId != pairingId || !order.state.isOpen || order.bucketId !in scope.buckets) continue
            // 旧行日期可能缺失，起始时间须按查到的实际素材判定。
            next[order] = if (order in entries) entries[order] else order.syncRow(scope, lookup)
        }
        entries = next
        return next.values.filterNotNull()
    }
}
