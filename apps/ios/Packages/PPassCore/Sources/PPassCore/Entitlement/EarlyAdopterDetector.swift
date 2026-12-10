import Foundation

/// 升级首启时检测本地历史使用痕迹（用于判定老用户豁免，读失败必须抛出，不得吞错）。
public protocol EarlyAdopterLocalHistoryDetecting: Sendable {
    func hasPreExistingLocalHistory() throws -> Bool
}

/// 基于存储根 `pairing.json` 与 `OrderStore` 历史订单检测老用户留存痕迹。
public struct StorageRootEarlyAdopterDetector: EarlyAdopterLocalHistoryDetecting {
    private let root: URL
    private let orderStore: OrderStore?
    private let logger: CoreLogger

    public init(root: URL, orderStore: OrderStore? = nil, logger: CoreLogger = NoopLogger()) {
        self.root = root
        self.orderStore = orderStore
        self.logger = logger
    }

    public func hasPreExistingLocalHistory() throws -> Bool {
        if let pairingName = DisconnectState.pairing.path {
            let pairingURL = root.appendingPathComponent(pairingName)
            if try DeviceIdentity.exists(pairingURL) {
                return true
            }
        }

        if let orderStore {
            let counts = try orderStore.countCurrentByState(bucketIds: nil)
            return counts.values.contains { $0 > 0 }
        }

        let orderDBURL = root.appendingPathComponent(SQLiteOrderStore.fileName)
        guard try DeviceIdentity.exists(orderDBURL) else {
            return false
        }
        let db = try SQLiteOrderStore(path: orderDBURL.path, logger: logger)
        defer { db.close() }
        let counts = try db.countCurrentByState(bucketIds: nil)
        return counts.values.contains { $0 > 0 }
    }
}

/// 测试用固定返回值检测器。
public struct StaticEarlyAdopterDetector: EarlyAdopterLocalHistoryDetecting {
    public var result: Result<Bool, Error>

    public init(hasHistory: Bool) {
        self.result = .success(hasHistory)
    }

    public init(error: Error) {
        self.result = .failure(error)
    }

    public func hasPreExistingLocalHistory() throws -> Bool {
        try result.get()
    }
}
