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

internal fun syncRows(orders: List<Order>, pairingId: String, lookup: (Long) -> MediaDetails?): List<SyncRow> =
    orders.mapNotNull { order ->
        if (!order.state.isOpen || order.pairingId != pairingId) return@mapNotNull null
        val media = lookup(order.mediaId)
        if (media != null && (media.snapshot.mediaId != order.mediaId || media.snapshot.sourceVersion != order.sourceVersion)) return@mapNotNull null
        val failure = if (order.state != OrderState.FAILED) null else when (order.lastError) {
            OrderError.READ -> R.string.sync_error_read
            OrderError.CONNECTION -> R.string.sync_error_connection
            OrderError.SAVE -> R.string.sync_error_save
            else -> R.string.sync_error_unknown
        }
        SyncRow(order.retryKey(), order.fileName ?: media?.fileName.displayNameOnly(),
            media?.sizeBytes?.takeIf { it > 0 }, failure, failure != null && media != null)
    }
