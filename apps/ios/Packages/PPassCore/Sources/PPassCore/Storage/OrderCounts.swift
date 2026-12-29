// 首页事实账本读口：任何子查询失败都整体抛出，绝不回退为 0（以免首页误判为全部存好）。
import Foundation

public protocol OrderCountReading: AnyObject, Sendable {
    func countCurrentByState(bucketIds: Set<String>?) throws -> [OrderState: Int64]
    func countConfirmedPresent(bucketIds: Set<String>?) throws -> Int64
    func countWaitingForStability() throws -> Int64
    func lastConfirmedAtMs() throws -> Int64
    func countSourceMissingSkipped(afterMs: Int64, upToMs: Int64) throws -> Int64
}

public struct OrderCounts: Equatable, Sendable {
    public let byState: [OrderState: Int64]
    public var syncSnapshot: [SyncItem]?
    public let waitingForStability: Int64
    public let confirmed: Int64
    public let lastSuccessAt: Int64
    public let missingSourceUnacknowledged: Int64
    public let missingSourceAcknowledged: Int64

    public init(byState: [OrderState: Int64], confirmed: Int64, lastSuccessAt: Int64,
                missingSourceUnacknowledged: Int64, missingSourceAcknowledged: Int64, waitingForStability: Int64 = 0) {
        self.waitingForStability = waitingForStability
        self.byState = byState
        self.confirmed = confirmed
        self.lastSuccessAt = lastSuccessAt
        self.missingSourceUnacknowledged = missingSourceUnacknowledged
        self.missingSourceAcknowledged = missingSourceAcknowledged
    }

    /// 一次读齐；任何一个读口失败都整体抛出，不给「一部分真值一部分 0」的拼盘。
    public static func read(from store: OrderCountReading, missingSourceAckAt ackAt: Int64, nowMs: Int64) throws -> OrderCounts {
        OrderCounts(
            byState: try store.countCurrentByState(bucketIds: nil),
            confirmed: try store.countConfirmedPresent(bucketIds: nil),
            lastSuccessAt: try store.lastConfirmedAtMs(),
            missingSourceUnacknowledged: try store.countSourceMissingSkipped(afterMs: ackAt, upToMs: nowMs),
            missingSourceAcknowledged: ackAt > 0 ? try store.countSourceMissingSkipped(afterMs: 0, upToMs: ackAt) : 0,
            waitingForStability: try store.countWaitingForStability())
    }
}
