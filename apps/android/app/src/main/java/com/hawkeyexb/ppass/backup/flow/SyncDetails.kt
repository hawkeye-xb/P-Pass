package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.R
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
) {
    fun status(current: CurrentItem?): Int = when {
        current?.orderId == key.id -> current.stageRes()
        else -> failure ?: R.string.sync_waiting
    }
}

internal fun CurrentItem.stageRes() = when {
    preparing -> R.string.sync_preparing
    transferPaceOf(this, null, 0) == TransferPace.FINISHING -> R.string.sync_saving
    else -> R.string.sync_sending
}

private fun Order.syncRow(media: MediaDetails?): SyncRow? {
    if (media != null && (media.snapshot.mediaId != mediaId || media.snapshot.sourceVersion != sourceVersion)) return null
    val failure = if (state != OrderState.FAILED) null else when (lastError) {
        OrderError.READ -> R.string.sync_error_read
        OrderError.CONNECTION -> R.string.sync_error_connection
        OrderError.SAVE -> R.string.sync_error_save
        else -> R.string.sync_error_unknown
    }
    return SyncRow(retryKey(), fileName ?: media?.fileName.displayNameOnly(),
        media?.sizeBytes?.takeIf { it > 0 }, failure, failure != null && media != null)
}

/** 每个首页会话只保留当前开放订单的投影（包括已失效的空结果），不缓存路径或 URI。
 * 账本变更只查新增/变化项；相册、范围、权限变化及回到前台时由 holder 统一失效。 */
internal class SyncRowIndex {
    private var entries = emptyMap<Order, SyncRow?>()

    @Synchronized fun invalidate() { entries = emptyMap() }

    @Synchronized fun project(
        orders: List<Order>,
        pairingId: String,
        inScope: (Long, Long, Long) -> Boolean,
        lookup: (Long) -> MediaDetails?,
    ): List<SyncRow> {
        val next = LinkedHashMap<Order, SyncRow?>()
        for (order in orders) {
            if (order.pairingId != pairingId || !order.state.isOpen) continue
            next[order] = if (order in entries) entries[order] else {
                val media = lookup(order.mediaId)
                val snapshot = media?.snapshot
                if (inScope(snapshot?.bucketId ?: order.bucketId, snapshot?.dateAddedSec ?: order.dateAddedSec, order.mediaId)) {
                    order.syncRow(media)
                } else null
            }
        }
        entries = next
        return next.values.filterNotNull()
    }
}
