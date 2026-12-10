import Foundation
import XCTest
@testable import PPassCore

final class EntitlementEvaluatorTests: XCTestCase {
    private let dayMs = EntitlementConstants.dayMs
    private let hourMs: Int64 = 3_600_000
    private let baseNowMs: Int64 = 1_796_083_200_000 // 2026-12-01T00:00:00Z

    // MARK: - INV-IAP-2: 老用户双保险终身豁免

    func testOriginalAppVersionParsingAndFirstPaidBuildThreshold() {
        XCTAssertEqual(EntitlementEvaluator.parseOriginalAppVersion("13002999"), 13_002_999)
        XCTAssertEqual(EntitlementEvaluator.parseOriginalAppVersion(" 13003000 \n"), 13_003_000)
        XCTAssertEqual(EntitlementEvaluator.parseOriginalAppVersion("13003001"), 13_003_001)
        XCTAssertNil(EntitlementEvaluator.parseOriginalAppVersion(nil))
        XCTAssertNil(EntitlementEvaluator.parseOriginalAppVersion(""))
        XCTAssertNil(EntitlementEvaluator.parseOriginalAppVersion("0"))
        XCTAssertNil(EntitlementEvaluator.parseOriginalAppVersion("-100"))
        // Sandbox 环境常见的 "1.0" 与营销版本号字符串均不得误判为老用户终身豁免。
        XCTAssertNil(EntitlementEvaluator.parseOriginalAppVersion("1.0"))
        XCTAssertFalse(EntitlementEvaluator.isEarlyAdopterBuild(EntitlementEvaluator.parseOriginalAppVersion("1.0")))
        XCTAssertNil(EntitlementEvaluator.parseOriginalAppVersion("0.13.2"))
        XCTAssertNil(EntitlementEvaluator.parseOriginalAppVersion("0.13.3"))

        XCTAssertTrue(EntitlementEvaluator.isEarlyAdopterBuild(13_002_999))
        XCTAssertTrue(EntitlementEvaluator.isEarlyAdopterBuild(1))
        XCTAssertFalse(EntitlementEvaluator.isEarlyAdopterBuild(EntitlementConstants.firstPaidBuildNumber))
        XCTAssertFalse(EntitlementEvaluator.isEarlyAdopterBuild(13_003_001))
        XCTAssertFalse(EntitlementEvaluator.isEarlyAdopterBuild(0))
        XCTAssertFalse(EntitlementEvaluator.isEarlyAdopterBuild(nil))

        // 即使账本已满 30 天且用尽宽限，只要收据 originalAppVersion < FIRST_PAID_BUILD_NUMBER，仍终身解锁。
        var expiredLedger = TrialLedgerRecord(
            firstBackupAtMs: baseNowMs,
            activeBackupDays: ["2026-12-01", "2026-12-02", "2026-12-03"],
            graceStartAtMs: baseNowMs + 30 * dayMs,
            lastObservedNowMs: baseNowMs + 40 * dayMs
        )
        let exemptState = EntitlementEvaluator.evaluate(
            ledger: expiredLedger,
            purchases: VerifiedPurchaseSnapshot(originalAppVersion: 13_002_999),
            nowMs: baseNowMs + 40 * dayMs
        )
        XCTAssertEqual(exemptState, .unlocked(.earlyAdopter))
        XCTAssertTrue(exemptState.canWriteAndCleanup)

        // 阈值当天及之后版本不享受老用户豁免。
        for paidBuild in [Int64(13_003_000), Int64(13_003_001)] {
            let state = EntitlementEvaluator.evaluate(
                ledger: expiredLedger,
                purchases: VerifiedPurchaseSnapshot(originalAppVersion: paidBuild),
                nowMs: baseNowMs + 40 * dayMs
            )
            XCTAssertEqual(state, .expiredReadOnly(canExtendGrace: false))
            XCTAssertFalse(state.canWriteAndCleanup)
        }

        // 本地账本已标记老用户豁免时，即使无 StoreKit 收据也终身解锁。
        expiredLedger.grandfatheredEarlyAdopter = true
        XCTAssertEqual(
            EntitlementEvaluator.evaluate(
                ledger: expiredLedger,
                purchases: VerifiedPurchaseSnapshot(),
                nowMs: baseNowMs + 40 * dayMs
            ),
            .unlocked(.earlyAdopter)
        )
    }

    func testStorageRootEarlyAdopterDetectorWithPairingAndOrderStore() throws {
        // 1. 全新空目录：返回 false，且不得顺手建出空的 backup-orders.db。
        let freshDir = TempDir()
        let freshDetector = StorageRootEarlyAdopterDetector(root: freshDir.url)
        XCTAssertFalse(try freshDetector.hasPreExistingLocalHistory())
        XCTAssertFalse(FileManager.default.fileExists(atPath: freshDir.file(SQLiteOrderStore.fileName).path))

        // 2. 存在历史 pairing.json：判定为老用户。
        let pairedDir = TempDir()
        pairedDir.write("pairing.json", "{}")
        XCTAssertTrue(try StorageRootEarlyAdopterDetector(root: pairedDir.url).hasPreExistingLocalHistory())

        // 3. 无 pairing.json（已断开）但 OrderStore 中有历史订单：判定为老用户。
        let orderedDir = TempDir()
        let orders = try SQLiteOrderStore(directory: orderedDir.url)
        try orders.insert(
            NewOrder(
                mediaId: "asset-1",
                sourceVersion: "v1",
                bucketId: "camera",
                contentHash: "hash-1",
                state: .confirmed,
                pairingId: "pair-1"
            )
        )
        orders.close()
        XCTAssertTrue(try StorageRootEarlyAdopterDetector(root: orderedDir.url).hasPreExistingLocalHistory())

        // 4. 仅存在空 OrderStore（无历史订单且无 pairing.json）：不误判为老用户。
        let emptyOrderDir = TempDir()
        let emptyOrders = try SQLiteOrderStore(directory: emptyOrderDir.url)
        emptyOrders.close()
        XCTAssertFalse(try StorageRootEarlyAdopterDetector(root: emptyOrderDir.url).hasPreExistingLocalHistory())

        // 5. 存储根不可读时真实抛错，不静默返回 false。
        let unreadableDir = TempDir()
        let lockedRoot = unreadableDir.file("locked")
        try FileManager.default.createDirectory(at: lockedRoot, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedRoot.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedRoot.path) }
        XCTAssertThrowsError(try StorageRootEarlyAdopterDetector(root: lockedRoot).hasPreExistingLocalHistory())
    }

    func testStorageRootEarlyAdopterDetectorHistoricalVersionsAndCorruptionSafety() throws {
        // 1. 同一 mediaId 在 v1 confirmed、v2 变为 SKIPPED_BY_USER（当前有效视图为 0）时，仍必须检出全历史订单并返回 true。
        let historicalDir = TempDir()
        let historicalOrders = try SQLiteOrderStore(directory: historicalDir.url)
        try historicalOrders.insert(
            NewOrder(
                mediaId: "asset-v1-v2",
                sourceVersion: "v1",
                bucketId: "camera",
                contentHash: "hash-v1",
                state: .confirmed,
                pairingId: "pair-1"
            )
        )
        try historicalOrders.insert(
            NewOrder(
                mediaId: "asset-v1-v2",
                sourceVersion: "v2",
                bucketId: "camera",
                contentHash: nil,
                state: .skippedByUser,
                pairingId: "pair-1"
            )
        )
        XCTAssertTrue(try historicalOrders.countCurrentByState(bucketIds: nil).isEmpty)
        historicalOrders.close()
        XCTAssertTrue(try StorageRootEarlyAdopterDetector(root: historicalDir.url).hasPreExistingLocalHistory())

        // 2. 合法 SQLite 占位库尚无 orders 表时返回 false，不误报。
        let schemaLessDir = TempDir()
        let schemaLessDB = try SQLiteDatabase(path: schemaLessDir.file(SQLiteOrderStore.fileName).path)
        try schemaLessDB.exec("CREATE TABLE unrelated (id INTEGER PRIMARY KEY);")
        schemaLessDB.close()
        XCTAssertFalse(try StorageRootEarlyAdopterDetector(root: schemaLessDir.url).hasPreExistingLocalHistory())

        // 3. 损坏字节的 backup-orders.db 必须真实抛出 SQLiteError，且原文件字节与长度保持完好（绝不删库重建）。
        let corruptDir = TempDir()
        let corruptURL = corruptDir.file(SQLiteOrderStore.fileName)
        let corruptBytes = Data("not-a-valid-sqlite-database-file-0123456789".utf8)
        try corruptBytes.write(to: corruptURL)
        XCTAssertThrowsError(try StorageRootEarlyAdopterDetector(root: corruptDir.url).hasPreExistingLocalHistory()) { error in
            XCTAssertTrue(error is SQLiteError, "期望抛出 SQLiteError，实际为：\(error)")
        }
        XCTAssertEqual(try Data(contentsOf: corruptURL), corruptBytes)
        XCTAssertEqual(
            (try FileManager.default.attributesOfItem(atPath: corruptURL.path)[.size] as? NSNumber)?.intValue,
            corruptBytes.count
        )
    }

    // MARK: - INV-IAP-3: 真实备份起算、30 天 + 3 活跃日与时钟防回拨

    func testTrialDoesNotStartBeforeFirstSuccessfulBackup() {
        var ledger = TrialLedgerRecord()
        XCTAssertEqual(
            EntitlementEvaluator.evaluate(ledger: ledger, purchases: VerifiedPurchaseSnapshot(), nowMs: baseNowMs),
            .notStarted
        )

        // count == 0 或仅释放空间都不启动 30 天试用倒计时。
        ledger = EntitlementEvaluator.recordBackupSuccess(
            record: ledger,
            count: 0,
            nowMs: baseNowMs + 5 * dayMs,
            dayKey: "2026-12-06"
        )
        ledger = EntitlementEvaluator.recordFreedBytes(
            record: ledger,
            bytes: 512_000_000,
            nowMs: baseNowMs + 10 * dayMs
        )
        XCTAssertNil(ledger.firstBackupAtMs)
        XCTAssertTrue(ledger.activeBackupDays.isEmpty)
        XCTAssertEqual(ledger.cumulativeFreedBytes, 512_000_000)

        let after90Days = EntitlementEvaluator.evaluate(
            ledger: ledger,
            purchases: VerifiedPurchaseSnapshot(),
            nowMs: baseNowMs + 90 * dayMs
        )
        XCTAssertEqual(after90Days, .notStarted)
        XCTAssertTrue(after90Days.canWriteAndCleanup)
    }

    func testTrialExpiresOnlyWhenBoth30DaysAnd3ActiveBackupDaysAreSatisfied() {
        var ledger = TrialLedgerRecord()
        // 第 1 天备份 5 项
        ledger = EntitlementEvaluator.recordBackupSuccess(
            record: ledger,
            count: 5,
            nowMs: baseNowMs,
            dayKey: "2026-12-01"
        )
        XCTAssertEqual(ledger.firstBackupAtMs, baseNowMs)
        XCTAssertEqual(ledger.activeBackupDays, ["2026-12-01"])
        XCTAssertEqual(
            EntitlementEvaluator.evaluate(ledger: ledger, purchases: VerifiedPurchaseSnapshot(), nowMs: baseNowMs),
            .trial(daysRemaining: 30)
        )

        // 第 2 天备份 3 项（累计仅 2 个活跃日）
        ledger = EntitlementEvaluator.recordBackupSuccess(
            record: ledger,
            count: 3,
            nowMs: baseNowMs + dayMs,
            dayKey: "2026-12-02"
        )
        XCTAssertEqual(ledger.activeBackupDays.count, 2)

        // 满 30 天但仅有 2 个活跃备份日：基础试用不得过期。
        let day30WithTwoDays = EntitlementEvaluator.evaluate(
            ledger: ledger,
            purchases: VerifiedPurchaseSnapshot(),
            nowMs: baseNowMs + 30 * dayMs
        )
        XCTAssertEqual(day30WithTwoDays, .trial(daysRemaining: 1))
        XCTAssertTrue(day30WithTwoDays.canWriteAndCleanup)

        // 第 3 个活跃日备份完成
        ledger = EntitlementEvaluator.recordBackupSuccess(
            record: ledger,
            count: 2,
            nowMs: baseNowMs + 2 * dayMs,
            dayKey: "2026-12-03"
        )
        XCTAssertEqual(ledger.activeBackupDays.count, 3)

        // 第 4 个活跃日不再追加 activeBackupDays，但继续累加总备份数
        ledger = EntitlementEvaluator.recordBackupSuccess(
            record: ledger,
            count: 4,
            nowMs: baseNowMs + 3 * dayMs,
            dayKey: "2026-12-04"
        )
        XCTAssertEqual(ledger.activeBackupDays.count, EntitlementConstants.minActiveBackupDays)
        XCTAssertEqual(ledger.cumulativeBackedUpCount, 14)

        // 差 1 小时满 30 天：仍剩余 1 天试用
        let almostExpired = EntitlementEvaluator.evaluate(
            ledger: ledger,
            purchases: VerifiedPurchaseSnapshot(),
            nowMs: baseNowMs + 29 * dayMs + 23 * hourMs
        )
        XCTAssertEqual(almostExpired, .trial(daysRemaining: 1))
        XCTAssertTrue(almostExpired.canWriteAndCleanup)

        // 满 30 天且满足 >= 3 个活跃日：正式到期进入只读态（可延长一次宽限）
        let expired = EntitlementEvaluator.evaluate(
            ledger: ledger,
            purchases: VerifiedPurchaseSnapshot(),
            nowMs: baseNowMs + 30 * dayMs
        )
        XCTAssertEqual(expired, .expiredReadOnly(canExtendGrace: true))
        XCTAssertFalse(expired.canWriteAndCleanup)
    }

    func testMonotonicClockTolerates24hShiftAndBlocksLargeRollback() {
        var ledger = TrialLedgerRecord()
        ledger = EntitlementEvaluator.recordBackupSuccess(record: ledger, count: 1, nowMs: baseNowMs, dayKey: "2026-12-01")
        ledger = EntitlementEvaluator.recordBackupSuccess(record: ledger, count: 1, nowMs: baseNowMs + dayMs, dayKey: "2026-12-02")
        ledger = EntitlementEvaluator.recordBackupSuccess(record: ledger, count: 1, nowMs: baseNowMs + 2 * dayMs, dayKey: "2026-12-03")

        let observed30d1h = baseNowMs + 30 * dayMs + hourMs
        ledger = EntitlementEvaluator.observeClock(record: ledger, nowMs: observed30d1h)
        XCTAssertEqual(ledger.lastObservedNowMs, observed30d1h)

        // 跨时区回退 23 小时（<= 24h 容差）：允许使用观测时间。
        let timezoneBack23h = observed30d1h - 23 * hourMs
        XCTAssertEqual(
            EntitlementEvaluator.effectiveNowMs(observedNowMs: timezoneBack23h, lastObservedNowMs: ledger.lastObservedNowMs),
            timezoneBack23h
        )
        XCTAssertEqual(
            EntitlementEvaluator.evaluate(ledger: ledger, purchases: VerifiedPurchaseSnapshot(), nowMs: timezoneBack23h),
            .trial(daysRemaining: 1)
        )

        // 时钟锚点永不倒退，连续再回拨 23h（累计偏离锚点 46h > 24h）将被单调锚点拦截。
        ledger = EntitlementEvaluator.observeClock(record: ledger, nowMs: timezoneBack23h)
        XCTAssertEqual(ledger.lastObservedNowMs, observed30d1h)
        let secondStepBack = timezoneBack23h - 23 * hourMs
        XCTAssertEqual(
            EntitlementEvaluator.effectiveNowMs(observedNowMs: secondStepBack, lastObservedNowMs: ledger.lastObservedNowMs),
            observed30d1h
        )
        XCTAssertEqual(
            EntitlementEvaluator.evaluate(ledger: ledger, purchases: VerifiedPurchaseSnapshot(), nowMs: secondStepBack),
            .expiredReadOnly(canExtendGrace: true)
        )

        // 单次大幅回拨 25 小时或 15 天：直接拦截并维持到期只读。
        let rollback25h = observed30d1h - 25 * hourMs
        let rollback15d = baseNowMs + 15 * dayMs
        for rollback in [rollback25h, rollback15d] {
            let state = EntitlementEvaluator.evaluate(
                ledger: ledger,
                purchases: VerifiedPurchaseSnapshot(),
                nowMs: rollback
            )
            XCTAssertEqual(state, .expiredReadOnly(canExtendGrace: true))
            XCTAssertFalse(state.canWriteAndCleanup)
        }
    }

    // MARK: - INV-IAP-6: 一次性 7 天宽限不可重入

    func testOneTimeGraceCannotBeActivatedBeforeTrialExpires() throws {
        // .notStarted 状态调用 activateGrace 必须抛 .graceNotEligible 且不改写账本。
        XCTAssertThrowsError(try EntitlementEvaluator.activateGrace(record: TrialLedgerRecord(), nowMs: baseNowMs)) { error in
            XCTAssertEqual(error as? TrialLedgerError, .graceNotEligible)
        }

        // 活跃试用期（未满 30 天或不足 3 活跃日）调用 activateGrace 同样抛 .graceNotEligible。
        var activeTrial = TrialLedgerRecord()
        activeTrial = EntitlementEvaluator.recordBackupSuccess(record: activeTrial, count: 1, nowMs: baseNowMs, dayKey: "2026-12-01")
        activeTrial = EntitlementEvaluator.recordBackupSuccess(record: activeTrial, count: 1, nowMs: baseNowMs + dayMs, dayKey: "2026-12-02")
        XCTAssertThrowsError(
            try EntitlementEvaluator.activateGrace(record: activeTrial, nowMs: baseNowMs + 30 * dayMs)
        ) { error in
            XCTAssertEqual(error as? TrialLedgerError, .graceNotEligible)
        }

        activeTrial = EntitlementEvaluator.recordBackupSuccess(record: activeTrial, count: 1, nowMs: baseNowMs + 2 * dayMs, dayKey: "2026-12-03")
        XCTAssertThrowsError(
            try EntitlementEvaluator.activateGrace(record: activeTrial, nowMs: baseNowMs + 10 * dayMs)
        ) { error in
            XCTAssertEqual(error as? TrialLedgerError, .graceNotEligible)
        }

        // 已永久解锁状态（已购或老用户）同样不可误消耗宽限。
        let unlockedLedger = TrialLedgerRecord(
            firstBackupAtMs: baseNowMs,
            activeBackupDays: ["2026-12-01", "2026-12-02", "2026-12-03"],
            lastObservedNowMs: baseNowMs + 30 * dayMs
        )
        XCTAssertThrowsError(
            try EntitlementEvaluator.activateGrace(
                record: unlockedLedger,
                nowMs: baseNowMs + 30 * dayMs,
                purchases: VerifiedPurchaseSnapshot(activeProductIds: [EntitlementConstants.personalProductId])
            )
        ) { error in
            XCTAssertEqual(error as? TrialLedgerError, .graceNotEligible)
        }

        // 满 30 天且满足 3 活跃日到期后方可正常激活，且 ledgerUnavailable 始终不可写。
        XCTAssertFalse(EntitlementState.ledgerUnavailable.canWriteAndCleanup)
        let graced = try EntitlementEvaluator.activateGrace(record: unlockedLedger, nowMs: baseNowMs + 30 * dayMs)
        XCTAssertEqual(graced.graceStartAtMs, baseNowMs + 30 * dayMs)
    }

    func testOneTimeGraceCannotBeReenteredAndExpiresToPermanentReadOnly() throws {
        var ledger = TrialLedgerRecord()
        ledger = EntitlementEvaluator.recordBackupSuccess(record: ledger, count: 1, nowMs: baseNowMs, dayKey: "2026-12-01")
        ledger = EntitlementEvaluator.recordBackupSuccess(record: ledger, count: 1, nowMs: baseNowMs + dayMs, dayKey: "2026-12-02")
        ledger = EntitlementEvaluator.recordBackupSuccess(record: ledger, count: 1, nowMs: baseNowMs + 2 * dayMs, dayKey: "2026-12-03")

        let expireTime = baseNowMs + 30 * dayMs
        ledger = EntitlementEvaluator.observeClock(record: ledger, nowMs: expireTime)
        XCTAssertEqual(
            EntitlementEvaluator.evaluate(ledger: ledger, purchases: VerifiedPurchaseSnapshot(), nowMs: expireTime),
            .expiredReadOnly(canExtendGrace: true)
        )

        // 首次启用宽限
        ledger = try EntitlementEvaluator.activateGrace(record: ledger, nowMs: expireTime)
        XCTAssertEqual(ledger.graceStartAtMs, expireTime)
        XCTAssertEqual(
            EntitlementEvaluator.evaluate(ledger: ledger, purchases: VerifiedPurchaseSnapshot(), nowMs: expireTime),
            .grace(daysRemaining: 7)
        )
        XCTAssertEqual(
            EntitlementEvaluator.evaluate(ledger: ledger, purchases: VerifiedPurchaseSnapshot(), nowMs: expireTime + 3 * dayMs + hourMs),
            .grace(daysRemaining: 4)
        )

        // 宽限期内再次尝试激活必须被拒绝且无副作用
        XCTAssertThrowsError(try EntitlementEvaluator.activateGrace(record: ledger, nowMs: expireTime + dayMs)) { error in
            XCTAssertEqual(error as? TrialLedgerError, .graceAlreadyUsed)
        }
        XCTAssertEqual(ledger.graceStartAtMs, expireTime)

        // 7 天宽限期满后彻底进入只读且不可再延长
        let postGrace = expireTime + 7 * dayMs
        ledger = EntitlementEvaluator.observeClock(record: ledger, nowMs: postGrace)
        let finalReadOnly = EntitlementEvaluator.evaluate(
            ledger: ledger,
            purchases: VerifiedPurchaseSnapshot(),
            nowMs: postGrace
        )
        XCTAssertEqual(finalReadOnly, .expiredReadOnly(canExtendGrace: false))
        XCTAssertFalse(finalReadOnly.canWriteAndCleanup)

        // 宽限结束后同样不可重入
        XCTAssertThrowsError(try EntitlementEvaluator.activateGrace(record: ledger, nowMs: postGrace)) { error in
            XCTAssertEqual(error as? TrialLedgerError, .graceAlreadyUsed)
        }
    }

    // MARK: - 展示优先级与 Codable 严苛校验

    func testUnlockPriorityFamilyOverPersonalOverEarlyAdopterAndIgnoresUnknownProducts() {
        var ledger = TrialLedgerRecord(grandfatheredEarlyAdopter: true)
        ledger = EntitlementEvaluator.recordBackupSuccess(record: ledger, count: 1, nowMs: baseNowMs, dayKey: "2026-12-01")

        // 无关 Product ID 不解锁
        XCTAssertEqual(
            EntitlementEvaluator.evaluate(
                ledger: TrialLedgerRecord(),
                purchases: VerifiedPurchaseSnapshot(activeProductIds: ["com.example.other"]),
                nowMs: baseNowMs
            ),
            .notStarted
        )

        // 个人版 + 家庭版同时有效时，家庭版展示优先
        XCTAssertEqual(
            EntitlementEvaluator.evaluate(
                ledger: ledger,
                purchases: VerifiedPurchaseSnapshot(
                    activeProductIds: [EntitlementConstants.personalProductId, EntitlementConstants.familyProductId],
                    originalAppVersion: 13_002_999
                ),
                nowMs: baseNowMs
            ),
            .unlocked(.family)
        )

        // 仅个人版 + 早期用户时，个人版展示优先
        XCTAssertEqual(
            EntitlementEvaluator.evaluate(
                ledger: ledger,
                purchases: VerifiedPurchaseSnapshot(
                    activeProductIds: [EntitlementConstants.personalProductId],
                    originalAppVersion: 13_002_999
                ),
                nowMs: baseNowMs
            ),
            .unlocked(.personal)
        )
    }

    func testTrialLedgerRecordCodableRoundTripAndCorruptionRejection() throws {
        let original = TrialLedgerRecord(
            firstBackupAtMs: baseNowMs,
            activeBackupDays: ["2026-12-03", "2026-12-01", "2026-12-02"],
            graceStartAtMs: baseNowMs + 30 * dayMs,
            cumulativeBackedUpCount: 42,
            cumulativeFreedBytes: 1_048_576,
            lastObservedNowMs: baseNowMs + 31 * dayMs,
            grandfatheredEarlyAdopter: false
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(original)
        let decoded = try JSONDecoder().decode(TrialLedgerRecord.self, from: encoded)
        XCTAssertEqual(decoded, original)

        // 拒绝缺失必需字段、负数统计或未知 schemaVersion
        for badJSON in [
            "{}",
            #"{"schemaVersion":99,"activeBackupDays":[],"cumulativeBackedUpCount":0,"cumulativeFreedBytes":0,"lastObservedNowMs":0,"grandfatheredEarlyAdopter":false}"#,
            #"{"schemaVersion":1,"activeBackupDays":[],"cumulativeBackedUpCount":-1,"cumulativeFreedBytes":0,"lastObservedNowMs":0,"grandfatheredEarlyAdopter":false}"#,
        ] {
            XCTAssertThrowsError(try JSONDecoder().decode(TrialLedgerRecord.self, from: Data(badJSON.utf8)))
        }
    }
}
