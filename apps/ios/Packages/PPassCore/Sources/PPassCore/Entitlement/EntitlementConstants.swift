import Foundation

/// iOS 买断与 30+7 试用机制的常量定义（#2356，纯常量无定价字面量）。
public enum EntitlementConstants {
    public static let personalProductId = "com.hawkeyexb.ppass.lifetime.personal"
    public static let familyProductId = "com.hawkeyexb.ppass.lifetime.family"
    public static let allProductIds: [String] = [personalProductId, familyProductId]
    public static let allProductIdSet: Set<String> = Set(allProductIds)

    /// 首个上线买断模块的构建号下界（`tools/ios/stamp-version.sh`：`0.13.2` 正式版为 `13_002_999`，`0.13.3-test.1` 为 `13_003_001`）。
    public static let firstPaidBuildNumber: Int64 = 13_003_000

    public static let dayMs: Int64 = 86_400_000
    public static let trialDurationMs: Int64 = 30 * dayMs
    public static let minActiveBackupDays: Int = 3
    public static let graceDurationMs: Int64 = 7 * dayMs
    public static let maxClockRollbackToleranceMs: Int64 = 24 * 3_600_000

    public static let trialLedgerKeychainService = "com.hawkeyexb.ppass.entitlement"
    public static let trialLedgerKeychainAccount = "trial-ledger"
    public static let trialLedgerKeychainIdentifier = "\(trialLedgerKeychainService)/\(trialLedgerKeychainAccount)"
}
