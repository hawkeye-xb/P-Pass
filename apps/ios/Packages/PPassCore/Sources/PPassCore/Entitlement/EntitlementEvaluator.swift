import Foundation

/// 30+7 试用账本与老用户双保险豁免的纯逻辑求值器。
public enum EntitlementEvaluator {
    private static let gregorianCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.locale = Locale(identifier: "en_US_POSIX")
        return cal
    }()

    /// 解析 Apple 签名 `AppTransaction.originalAppVersion` 为构建号整数；非纯正整数（如空串或异常格式）返回 `nil`。
    public static func parseOriginalAppVersion(_ raw: String?) -> Int64? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) else {
            return nil
        }
        guard let value = Int64(trimmed), value > 0 else {
            return nil
        }
        return value
    }

    /// 判定构建号是否属于买断上线前的存量早期用户版本（`INV-IAP-2`）。
    public static func isEarlyAdopterBuild(
        _ originalAppVersion: Int64?,
        firstPaidBuildNumber: Int64 = EntitlementConstants.firstPaidBuildNumber
    ) -> Bool {
        guard let version = originalAppVersion else { return false }
        return version > 0 && version < firstPaidBuildNumber
    }

    /// 单调时钟求值：容忍 `<= 24h` 的正常跨时区/校时回退，拦截更大幅度的系统时间回拨（`INV-IAP-3`）。
    public static func effectiveNowMs(
        observedNowMs: Int64,
        lastObservedNowMs: Int64,
        maxRollbackToleranceMs: Int64 = EntitlementConstants.maxClockRollbackToleranceMs
    ) -> Int64 {
        let clampedObserved = max(0, observedNowMs)
        guard lastObservedNowMs > 0 else { return clampedObserved }
        if clampedObserved >= lastObservedNowMs {
            return clampedObserved
        }
        if lastObservedNowMs - clampedObserved <= maxRollbackToleranceMs {
            return clampedObserved
        }
        return lastObservedNowMs
    }

    /// 将毫秒时间戳格式化为 `YYYY-MM-DD` 自然日键。
    public static func dayKey(fromMs ms: Int64, timeZone: TimeZone = .current) -> String {
        var cal = gregorianCalendar
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(ms) / 1000.0))
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    /// 校验 `YYYY-MM-DD` 自然日键格式合法性。
    public static func isValidDayKey(_ value: String) -> Bool {
        let utf8 = Array(value.utf8)
        guard utf8.count == 10, utf8[4] == 45, utf8[7] == 45 else { return false }
        for (index, byte) in utf8.enumerated() where index != 4 && index != 7 {
            if byte < 48 || byte > 57 { return false }
        }
        let month = Int(value.dropFirst(5).prefix(2)) ?? 0
        let day = Int(value.suffix(2)) ?? 0
        return (1...12).contains(month) && (1...31).contains(day)
    }

    /// 根据本地账本、已验签 StoreKit 快照与当前时间投影最终权限态。
    public static func evaluate(
        ledger: TrialLedgerRecord,
        purchases: VerifiedPurchaseSnapshot,
        nowMs: Int64,
        firstPaidBuildNumber: Int64 = EntitlementConstants.firstPaidBuildNumber
    ) -> EntitlementState {
        // 家庭共享版展示优先级高于个人版，两者均优先于早期用户豁免。
        if purchases.activeProductIds.contains(EntitlementConstants.familyProductId) {
            return .unlocked(.family)
        }
        if purchases.activeProductIds.contains(EntitlementConstants.personalProductId) {
            return .unlocked(.personal)
        }
        if ledger.grandfatheredEarlyAdopter
            || isEarlyAdopterBuild(purchases.originalAppVersion, firstPaidBuildNumber: firstPaidBuildNumber)
        {
            return .unlocked(.earlyAdopter)
        }

        guard let firstBackupAtMs = ledger.firstBackupAtMs else {
            return .notStarted
        }

        let effectiveNow = effectiveNowMs(observedNowMs: nowMs, lastObservedNowMs: ledger.lastObservedNowMs)
        let elapsedTrialMs = max(0, effectiveNow - firstBackupAtMs)
        let hasReachedMinActiveDays = ledger.activeBackupDays.count >= EntitlementConstants.minActiveBackupDays

        if elapsedTrialMs < EntitlementConstants.trialDurationMs || !hasReachedMinActiveDays {
            let remainingMs = max(0, EntitlementConstants.trialDurationMs - elapsedTrialMs)
            let days = max(1, Int((remainingMs + EntitlementConstants.dayMs - 1) / EntitlementConstants.dayMs))
            return .trial(daysRemaining: days)
        }

        if let graceStartAtMs = ledger.graceStartAtMs {
            let graceElapsedMs = max(0, effectiveNow - graceStartAtMs)
            if graceElapsedMs < EntitlementConstants.graceDurationMs {
                let remainingMs = EntitlementConstants.graceDurationMs - graceElapsedMs
                let days = max(1, Int((remainingMs + EntitlementConstants.dayMs - 1) / EntitlementConstants.dayMs))
                return .grace(daysRemaining: days)
            }
            return .expiredReadOnly(canExtendGrace: false)
        }

        return .expiredReadOnly(canExtendGrace: true)
    }

    /// 单调推进时钟高水位（仅向前推进，不因系统时间回拨倒退）。
    public static func observeClock(record: TrialLedgerRecord, nowMs: Int64) -> TrialLedgerRecord {
        var updated = record
        updated.lastObservedNowMs = max(record.lastObservedNowMs, max(0, nowMs))
        return updated
    }

    /// 记录成功备份入库：`count < 1` 时仅刷新时钟锚点，不启动 30 天倒计时。
    public static func recordBackupSuccess(
        record: TrialLedgerRecord,
        count: Int64,
        nowMs: Int64,
        dayKey: String
    ) -> TrialLedgerRecord {
        var updated = observeClock(record: record, nowMs: nowMs)
        guard count >= 1 else { return updated }

        let effectiveNow = effectiveNowMs(observedNowMs: nowMs, lastObservedNowMs: record.lastObservedNowMs)
        if updated.firstBackupAtMs == nil {
            updated.firstBackupAtMs = effectiveNow
        }
        if updated.activeBackupDays.count < EntitlementConstants.minActiveBackupDays, isValidDayKey(dayKey) {
            updated.activeBackupDays.insert(dayKey)
        }
        updated.cumulativeBackedUpCount += count
        return updated
    }

    /// 累加本地释放手机空间字节数（仅统计，不触发试用起算）。
    public static func recordFreedBytes(
        record: TrialLedgerRecord,
        bytes: Int64,
        nowMs: Int64
    ) -> TrialLedgerRecord {
        var updated = observeClock(record: record, nowMs: nowMs)
        if bytes > 0 {
            updated.cumulativeFreedBytes += bytes
        }
        return updated
    }

    /// 持久化老用户豁免标记。
    public static func markEarlyAdopter(record: TrialLedgerRecord, nowMs: Int64) -> TrialLedgerRecord {
        var updated = observeClock(record: record, nowMs: nowMs)
        updated.grandfatheredEarlyAdopter = true
        return updated
    }

    /// 激活一次性 7 天宽限；已激活过时抛出 `TrialLedgerError.graceAlreadyUsed`，未到可延长只读期时抛出 `TrialLedgerError.graceNotEligible`（`INV-IAP-6`）。
    public static func activateGrace(
        record: TrialLedgerRecord,
        nowMs: Int64,
        purchases: VerifiedPurchaseSnapshot = VerifiedPurchaseSnapshot(),
        firstPaidBuildNumber: Int64 = EntitlementConstants.firstPaidBuildNumber
    ) throws -> TrialLedgerRecord {
        guard record.graceStartAtMs == nil else {
            throw TrialLedgerError.graceAlreadyUsed
        }
        let current = evaluate(
            ledger: record,
            purchases: purchases,
            nowMs: nowMs,
            firstPaidBuildNumber: firstPaidBuildNumber
        )
        guard current == .expiredReadOnly(canExtendGrace: true) else {
            throw TrialLedgerError.graceNotEligible
        }
        var updated = observeClock(record: record, nowMs: nowMs)
        updated.graceStartAtMs = effectiveNowMs(observedNowMs: nowMs, lastObservedNowMs: record.lastObservedNowMs)
        return updated
    }
}
