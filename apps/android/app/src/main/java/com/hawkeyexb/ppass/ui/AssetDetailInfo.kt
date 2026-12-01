package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.proto.AssetMeta

/**
 * 单图详情的落脚点三态（#1732）：
 * - [LocalOnly]：仅在本机，尚未在电脑库中落盘
 * - [LocalAndDesktop]：本机与电脑均有副本
 * - [DesktopOnly]：仅保存在电脑，本机原图已不存在
 */
internal enum class AssetPresenceState {
    LocalOnly,
    LocalAndDesktop,
    DesktopOnly,
}

internal fun assetPresenceOf(
    onDesktop: Boolean,
    onLocalDevice: Boolean,
): AssetPresenceState = when {
    onDesktop && onLocalDevice -> AssetPresenceState.LocalAndDesktop
    onDesktop -> AssetPresenceState.DesktopOnly
    else -> AssetPresenceState.LocalOnly
}

/**
 * 单图详情信息投影（#1732 / #248）：
 * 网格保持干净不打三态角标，落脚点与备份来源统一收口在大图详情区。
 */
internal data class AssetDetailInfo(
    val presence: AssetPresenceState,
    val backupSources: List<String>,
    val extraSourceCount: Int,
)

internal fun assetDetailInfoOf(
    asset: AssetMeta,
    isMine: Boolean,
    onLocalDevice: Boolean,
    thisDeviceLabel: String,
    otherDeviceLabel: String,
    onDesktop: Boolean = true,
): AssetDetailInfo {
    val presence = assetPresenceOf(onDesktop = onDesktop, onLocalDevice = onLocalDevice)
    val totalSources = (asset.sourceCount ?: 1).coerceAtLeast(1)
    val primary = when {
        isMine -> thisDeviceLabel
        !asset.srcDevice.isNullOrBlank() -> otherDeviceLabel
        else -> null
    }
    val sources = buildList {
        if (primary != null) add(primary)
        if (totalSources > 1) {
            if (isMine) add(otherDeviceLabel)
            else if (onLocalDevice) add(thisDeviceLabel)
        }
    }.distinct()
    val extra = (totalSources - sources.size).coerceAtLeast(0)
    return AssetDetailInfo(
        presence = presence,
        backupSources = sources,
        extraSourceCount = extra,
    )
}

/**
 * #248 备份页对账重复合并数计算：
 * 统计当前备份范围内已确认（`CONFIRMED` 且本机仍在）的订单中，多张本机照片指向同一内容 hash 的合并条数
 * （`confirmedRows - distinctHashes`，即重复合并数 K）。日常图库不显示，仅在备份页对账状态中按需说明。
 */
internal fun mergedDuplicateCountOf(
    orders: Sequence<Order>,
    bucketIds: Set<Long>?,
    sinceSec: Long? = null,
): Int {
    if (bucketIds != null && bucketIds.isEmpty()) return 0
    var confirmedRows = 0
    val distinctHashes = HashSet<String>()
    for (order in orders) {
        if (order.state != OrderState.CONFIRMED || order.sourceMissing) continue
        if (bucketIds != null && order.bucketId !in bucketIds) continue
        if (sinceSec != null && order.dateAddedSec < sinceSec) continue
        val hash = order.contentHash?.takeIf { it.isNotBlank() } ?: continue
        confirmedRows++
        distinctHashes.add(hash)
    }
    return (confirmedRows - distinctHashes.size).coerceAtLeast(0)
}
