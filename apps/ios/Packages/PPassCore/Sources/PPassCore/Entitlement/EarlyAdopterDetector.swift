import Foundation
import SQLite3

/// 升级首启时检测本地历史使用痕迹（用于判定老用户豁免，读失败必须抛出，不得吞错）。
public protocol EarlyAdopterLocalHistoryDetecting: Sendable {
    func hasPreExistingLocalHistory() throws -> Bool
}

/// 基于存储根 `pairing.json` 与只读 `backup-orders.db` 全历史订单检测老用户留存痕迹。
public struct StorageRootEarlyAdopterDetector: EarlyAdopterLocalHistoryDetecting {
    private let root: URL

    public init(root: URL) {
        self.root = root
    }

    public func hasPreExistingLocalHistory() throws -> Bool {
        if let pairingName = DisconnectState.pairing.path {
            let pairingURL = root.appendingPathComponent(pairingName)
            if try DeviceIdentity.exists(pairingURL) {
                return true
            }
        }

        let orderDBURL = root.appendingPathComponent(SQLiteOrderStore.fileName)
        guard try DeviceIdentity.exists(orderDBURL) else {
            return false
        }

        return try Self.hasAnyHistoricalOrderRow(at: orderDBURL)
    }

    private static func hasAnyHistoricalOrderRow(at dbURL: URL) throws -> Bool {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        let openRC = sqlite3_open_v2(dbURL.path, &db, flags, nil)
        guard openRC == SQLITE_OK, let db else {
            let err = sqliteError(code: openRC, db: db, fallback: "open failed")
            sqlite3_close(db)
            throw err
        }
        defer { sqlite3_close_v2(db) }
        sqlite3_busy_timeout(db, 5_000)

        let hasOrdersTable = try queryExists(
            db: db,
            sql: "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'orders' LIMIT 1;"
        )
        guard hasOrdersTable else {
            return false
        }

        return try queryExists(
            db: db,
            sql: "SELECT 1 FROM orders LIMIT 1;"
        )
    }

    private static func queryExists(db: OpaquePointer, sql: String) throws -> Bool {
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            throw sqliteError(code: prepRC, db: db, fallback: "prepare failed")
        }
        defer { sqlite3_finalize(stmt) }

        let stepRC = sqlite3_step(stmt)
        switch stepRC {
        case SQLITE_ROW:
            return true
        case SQLITE_DONE:
            return false
        default:
            throw sqliteError(code: stepRC, db: db, fallback: "step failed")
        }
    }

    private static func sqliteError(code: Int32, db: OpaquePointer?, fallback: String) -> SQLiteError {
        let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? fallback
        return SQLiteError(code: code & 0xFF, message: message)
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
