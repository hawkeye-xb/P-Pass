import Foundation

/// Keychain 试用账本与宽限激活错误；所有失败真实抛出，禁止静默吞错。
public enum TrialLedgerError: Error, Equatable, CustomStringConvertible, Sendable {
    case locked
    case keychainFailed(op: String, status: Int32)
    case corruptData(String)
    case readBackMismatch
    case graceAlreadyUsed
    case graceNotEligible

    public var description: String {
        switch self {
        case .locked:
            return "trial ledger keychain locked until first unlock"
        case let .keychainFailed(op, status):
            return "trial ledger keychain \(op) failed (OSStatus \(status))"
        case let .corruptData(reason):
            return "trial ledger corrupt data: \(reason)"
        case .readBackMismatch:
            return "trial ledger keychain read-back mismatch"
        case .graceAlreadyUsed:
            return "one-time grace period has already been used"
        case .graceNotEligible:
            return "one-time grace period can only be activated after trial expires"
        }
    }
}

/// 持久化于本机 Keychain 的 30+7 试用账本快照。
public struct TrialLedgerRecord: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var firstBackupAtMs: Int64?
    public var activeBackupDays: Set<String>
    public var graceStartAtMs: Int64?
    public var cumulativeBackedUpCount: Int64
    public var cumulativeFreedBytes: Int64
    public var lastObservedNowMs: Int64
    public var grandfatheredEarlyAdopter: Bool

    public init(
        schemaVersion: Int = TrialLedgerRecord.currentSchemaVersion,
        firstBackupAtMs: Int64? = nil,
        activeBackupDays: Set<String> = [],
        graceStartAtMs: Int64? = nil,
        cumulativeBackedUpCount: Int64 = 0,
        cumulativeFreedBytes: Int64 = 0,
        lastObservedNowMs: Int64 = 0,
        grandfatheredEarlyAdopter: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.firstBackupAtMs = firstBackupAtMs
        self.activeBackupDays = activeBackupDays
        self.graceStartAtMs = graceStartAtMs
        self.cumulativeBackedUpCount = cumulativeBackedUpCount
        self.cumulativeFreedBytes = cumulativeFreedBytes
        self.lastObservedNowMs = lastObservedNowMs
        self.grandfatheredEarlyAdopter = grandfatheredEarlyAdopter
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case firstBackupAtMs
        case activeBackupDays
        case graceStartAtMs
        case cumulativeBackedUpCount
        case cumulativeFreedBytes
        case lastObservedNowMs
        case grandfatheredEarlyAdopter
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion >= 1, schemaVersion <= Self.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: c,
                debugDescription: "unsupported trial ledger schemaVersion \(schemaVersion)"
            )
        }
        let firstBackupAtMs = try c.decodeIfPresent(Int64.self, forKey: .firstBackupAtMs)
        let daysArray = try c.decode([String].self, forKey: .activeBackupDays)
        let graceStartAtMs = try c.decodeIfPresent(Int64.self, forKey: .graceStartAtMs)
        let cumulativeBackedUpCount = try c.decode(Int64.self, forKey: .cumulativeBackedUpCount)
        let cumulativeFreedBytes = try c.decode(Int64.self, forKey: .cumulativeFreedBytes)
        let lastObservedNowMs = try c.decode(Int64.self, forKey: .lastObservedNowMs)
        let grandfatheredEarlyAdopter = try c.decode(Bool.self, forKey: .grandfatheredEarlyAdopter)

        guard cumulativeBackedUpCount >= 0, cumulativeFreedBytes >= 0, lastObservedNowMs >= 0 else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: c.codingPath,
                    debugDescription: "trial ledger counters and monotonic timestamp must be non-negative"
                )
            )
        }

        self.schemaVersion = schemaVersion
        self.firstBackupAtMs = firstBackupAtMs
        self.activeBackupDays = Set(daysArray)
        self.graceStartAtMs = graceStartAtMs
        self.cumulativeBackedUpCount = cumulativeBackedUpCount
        self.cumulativeFreedBytes = cumulativeFreedBytes
        self.lastObservedNowMs = lastObservedNowMs
        self.grandfatheredEarlyAdopter = grandfatheredEarlyAdopter
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encodeIfPresent(firstBackupAtMs, forKey: .firstBackupAtMs)
        try c.encode(activeBackupDays.sorted(), forKey: .activeBackupDays)
        try c.encodeIfPresent(graceStartAtMs, forKey: .graceStartAtMs)
        try c.encode(cumulativeBackedUpCount, forKey: .cumulativeBackedUpCount)
        try c.encode(cumulativeFreedBytes, forKey: .cumulativeFreedBytes)
        try c.encode(lastObservedNowMs, forKey: .lastObservedNowMs)
        try c.encode(grandfatheredEarlyAdopter, forKey: .grandfatheredEarlyAdopter)
    }
}

/// 本机 Keychain 试用账本读写端口（失败必须显式抛出，不得静默吞错）。
public protocol TrialKeychainLedger: Sendable {
    func load() throws -> TrialLedgerRecord?
    func save(_ record: TrialLedgerRecord) throws
    func delete() throws
}
