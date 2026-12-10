import Foundation

/// 终身解锁来源。
public enum EntitlementUnlockSource: String, Codable, Equatable, Hashable, Sendable {
    case family
    case personal
    case earlyAdopter
}

/// 来自 StoreKit 2 的已验签权益快照（已过滤撤销交易）。
public struct VerifiedPurchaseSnapshot: Equatable, Sendable {
    public var activeProductIds: Set<String>
    public var originalAppVersion: Int64?

    public init(activeProductIds: Set<String> = [], originalAppVersion: Int64? = nil) {
        self.activeProductIds = activeProductIds
        self.originalAppVersion = originalAppVersion
    }
}

/// 纯权限门禁错误（4 类写/删入口或后台执行在只读态被阻断时抛出）。
public enum EntitlementGateError: Error, Equatable, Sendable {
    case readOnlyBlocked
}

/// 纯权限投影状态；唯一写入/清理开关经 `canWriteAndCleanup` 对外暴露（遵循 M.3 纯状态投影约束）。
public enum EntitlementState: Equatable, Sendable {
    case unlocked(EntitlementUnlockSource)
    case notStarted
    case trial(daysRemaining: Int)
    case grace(daysRemaining: Int)
    case expiredReadOnly(canExtendGrace: Bool)
    case ledgerUnavailable

    public var canWriteAndCleanup: Bool {
        switch self {
        case .unlocked, .notStarted, .trial, .grace:
            return true
        case .expiredReadOnly, .ledgerUnavailable:
            return false
        }
    }

    /// 试用到期状态通知的周期去重键；仅 `.expiredReadOnly` 返回非空（区分基础 30 天到期与 7 天宽限到期）。
    public var trialExpiredNoticeCycle: String? {
        switch self {
        case let .expiredReadOnly(canExtendGrace):
            return canExtendGrace ? "base" : "grace"
        case .unlocked, .notStarted, .trial, .grace, .ledgerUnavailable:
            return nil
        }
    }
}
