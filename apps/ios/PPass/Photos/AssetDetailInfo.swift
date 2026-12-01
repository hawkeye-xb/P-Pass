import Foundation
import PPassCore

/// 单图详情的落脚点三态（#1732）：
/// - `localOnly`：仅在本机，尚未在电脑库中落盘
/// - `localAndDesktop`：本机与电脑均有副本
/// - `desktopOnly`：仅保存在电脑，本机原图已不存在
enum AssetPresenceState: Equatable {
    case localOnly
    case localAndDesktop
    case desktopOnly
}

/// 单图详情信息投影（#1732 / #248）：
/// 网格保持干净不打三态角标，落脚点与备份来源统一收口在大图详情区。
struct AssetDetailInfo: Equatable {
    let presence: AssetPresenceState
    let backupSources: [String]
    let extraSourceCount: Int
}

enum AssetDetailProjection {
    static func presence(onDesktop: Bool, onLocalDevice: Bool) -> AssetPresenceState {
        if onDesktop && onLocalDevice { return .localAndDesktop }
        if onDesktop { return .desktopOnly }
        return .localOnly
    }

    static func detailInfo(
        item: TimelineItem,
        onLocalDevice: Bool,
        thisDeviceLabel: String,
        otherDeviceLabel: String,
        onDesktop: Bool = true
    ) -> AssetDetailInfo {
        let presence = presence(onDesktop: onDesktop, onLocalDevice: onLocalDevice)
        let totalSources = max(item.sourceCount ?? 1, 1)
        let isMine = item.isMine == true
        let primary: String?
        if isMine {
            primary = thisDeviceLabel
        } else if let src = item.srcDevice, !src.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            primary = otherDeviceLabel
        } else {
            primary = nil
        }
        var sources: [String] = []
        if let primary { sources.append(primary) }
        if totalSources > 1 {
            if isMine {
                if !sources.contains(otherDeviceLabel) { sources.append(otherDeviceLabel) }
            } else if onLocalDevice {
                if !sources.contains(thisDeviceLabel) { sources.append(thisDeviceLabel) }
            }
        }
        let extra = max(totalSources - sources.count, 0)
        return AssetDetailInfo(presence: presence, backupSources: sources, extraSourceCount: extra)
    }

    /// #248 备份页对账重复合并数计算：
    /// 统计当前备份范围内已确认（`confirmed` 且本机仍在）的订单中，多张本机照片指向同一内容 hash 的合并条数
    /// （`confirmedRows - distinctHashes`，即重复合并数 K）。日常图库不显示，仅在备份页对账状态中按需说明。
    static func mergedDuplicateCount(
        orders: [Order],
        selectedScope: Set<String>?,
        since: BackupSince = .all
    ) -> Int {
        if let selectedScope, selectedScope.isEmpty { return 0 }
        var confirmedRows = 0
        var distinctHashes: Set<String> = []
        for order in orders {
            guard order.state == .confirmed, !order.sourceMissing else { continue }
            if let selectedScope, !ScopeKey.inScope(order.bucketId, selected: selectedScope, since: since) {
                continue
            }
            guard let rawHash = order.contentHash?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHash.isEmpty else {
                continue
            }
            confirmedRows += 1
            distinctHashes.insert(rawHash.lowercased())
        }
        return max(confirmedRows - distinctHashes.count, 0)
    }

    static func readMergedDuplicateCount(
        from store: OrderStore,
        selectedScope: Set<String>?,
        since: BackupSince = .all
    ) -> Int {
        if let selectedScope, selectedScope.isEmpty { return 0 }
        do {
            let cursor = try store.currentOrders().cursor()
            var confirmedRows = 0
            var distinctHashes: Set<String> = []
            while let order = try cursor.next() {
                guard order.state == .confirmed, !order.sourceMissing else { continue }
                if let selectedScope, !ScopeKey.inScope(order.bucketId, selected: selectedScope, since: since) {
                    continue
                }
                guard let rawHash = order.contentHash?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHash.isEmpty else {
                    continue
                }
                confirmedRows += 1
                distinctHashes.insert(rawHash.lowercased())
            }
            return max(confirmedRows - distinctHashes.count, 0)
        } catch {
            return 0
        }
    }
}
