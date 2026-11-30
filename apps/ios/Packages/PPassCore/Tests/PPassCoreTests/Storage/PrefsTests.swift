// 偏好与意图小文件 store 往返与损坏兜底测试。
import Foundation
import XCTest
@testable import PPassCore

final class PrefsTests: XCTestCase {

    // MARK: AutoBackupPrefs

    func testAutoBackupDefaultsOffAndSurvivesRestart() throws {
        let tmp = TempDir()
        XCTAssertFalse(AutoBackupPrefs(directory: tmp.url).enabled(), "Android 代码的默认值是 autoEnabled=false（文件头注释写的「开启」与代码不符，以代码为准）")
        XCTAssertFalse(AutoBackupPrefs(directory: tmp.url).requested())
        try AutoBackupPrefs(directory: tmp.url).setEnabled(true)
        try AutoBackupPrefs(directory: tmp.url).setRequested(true)
        let reopened = AutoBackupPrefs(directory: tmp.url)
        XCTAssertTrue(reopened.enabled())
        XCTAssertTrue(reopened.requested())
    }

    func testAutoBackupCorruptFileFallsBackToDefaultsAndLogs() throws {
        let tmp = TempDir()
        tmp.write(AutoBackupPrefs.fileName, "{not json")
        let logger = RecordingLogger()
        let prefs = AutoBackupPrefs(directory: tmp.url, logger: logger)
        XCTAssertFalse(prefs.enabled())
        XCTAssertFalse(prefs.requested())
        XCTAssertTrue(logger.contains("auto_backup_prefs.json unreadable"), "\(logger.lines)")
        // 损坏之后照常能写回。
        try prefs.setEnabled(true)
        XCTAssertTrue(AutoBackupPrefs(directory: tmp.url).enabled())
    }

    /// 旧文件只有 `paused`：autoEnabled = !paused；没有 userRequested 时意图退回生产者状态。
    func testAutoBackupLegacyPausedKey() {
        let tmp = TempDir()
        tmp.write(AutoBackupPrefs.fileName, #"{"paused":false}"#)
        XCTAssertTrue(AutoBackupPrefs(directory: tmp.url).enabled())
        XCTAssertTrue(AutoBackupPrefs(directory: tmp.url).requested())
        tmp.write(AutoBackupPrefs.fileName, #"{"paused":true}"#)
        XCTAssertFalse(AutoBackupPrefs(directory: tmp.url).enabled())
        tmp.write(AutoBackupPrefs.fileName, #"{"autoEnabled":"yes"}"#)
        XCTAssertFalse(AutoBackupPrefs(directory: tmp.url).enabled(), "类型不对按缺键处理")
    }

    /// 断开停生产者、留意图。
    func testSuspendForPairingChangeStopsProducerKeepsIntent() throws {
        let tmp = TempDir()
        let prefs = AutoBackupPrefs(directory: tmp.url)
        try prefs.setEnabled(true)
        try prefs.suspendForPairingChange()
        let reopened = AutoBackupPrefs(directory: tmp.url)
        XCTAssertFalse(reopened.enabled())
        XCTAssertTrue(reopened.requested())
    }

    /// 连回已知电脑按留下的意图恢复；换新电脑清意图。
    func testPairingKnownDesktopRestoresRequestedIntent() throws {
        let tmp = TempDir()
        let prefs = AutoBackupPrefs(directory: tmp.url)
        try prefs.setRequested(true)
        try prefs.applyOnPairing(knownDesktop: true)
        XCTAssertTrue(AutoBackupPrefs(directory: tmp.url).enabled(), "老电脑、用户要过后台备份 → 恢复生产者")
        XCTAssertTrue(AutoBackupPrefs(directory: tmp.url).requested())
    }

    func testPairingKnownDesktopWithoutIntentStaysOff() throws {
        let tmp = TempDir()
        let prefs = AutoBackupPrefs(directory: tmp.url)
        try prefs.setRequested(false)
        try prefs.applyOnPairing(knownDesktop: true)
        XCTAssertFalse(AutoBackupPrefs(directory: tmp.url).enabled())
    }

    func testPairingNewDesktopClearsIntentAndDoesNotInheritIt() throws {
        let tmp = TempDir()
        let prefs = AutoBackupPrefs(directory: tmp.url)
        try prefs.setRequested(true)   // 上一台电脑留下的意图（断开只停生产者、留意图）
        try prefs.setEnabled(false)
        try prefs.applyOnPairing(knownDesktop: false)
        XCTAssertFalse(AutoBackupPrefs(directory: tmp.url).requested(), "新电脑 = 新的信任关系：意图清掉，等完成页让用户选")
        XCTAssertFalse(AutoBackupPrefs(directory: tmp.url).enabled(), "新电脑不沿用上一台的后台意图")
    }

    func testPairingWriteFailureThrows() throws {
        let tmp = TempDir()
        tmp.write(AutoBackupPrefs.fileName, "{}")
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: tmp.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp.url.path) }
        XCTAssertThrowsError(try AutoBackupPrefs(directory: tmp.url).applyOnPairing(knownDesktop: false), "写盘失败要抛给调用方，不吞")
    }

    /// 用户选择（意图 + 生产者）原子落盘：目录只读时抛出并保持原状，恢复可写后成功写入。
    func testUserChoiceIsOneWriteAndRecoversAfterTheDirectoryIsWritableAgain() throws {
        let tmp = TempDir()
        let prefs = AutoBackupPrefs(directory: tmp.url)
        try prefs.set(requested: true, enabled: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: tmp.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp.url.path) }
        XCTAssertTrue(prefs.requested(), "前提：只读目录下读仍然有效")

        XCTAssertThrowsError(try prefs.setUserChoice(false), "写盘失败要抛给调用方，不吞")
        XCTAssertTrue(prefs.requested(), "没写下来：盘上仍是旧意图")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp.url.path)
        try prefs.setUserChoice(false)
        XCTAssertFalse(AutoBackupPrefs(directory: tmp.url).requested())
        XCTAssertFalse(AutoBackupPrefs(directory: tmp.url).enabled())
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: tmp.file(AutoBackupPrefs.fileName))) as? [String: Any]
        XCTAssertEqual(saved?["userRequested"] as? Bool, false)
        XCTAssertEqual(saved?["autoEnabled"] as? Bool, false)
    }

    func testAutoBackupResumeDecision() {
        XCTAssertEqual(AutoBackupResume.decide(userRequested: false, backgroundAuthorized: true), .leaveOff)
        XCTAssertEqual(AutoBackupResume.decide(userRequested: true, backgroundAuthorized: true), .enable)
        XCTAssertEqual(AutoBackupResume.decide(userRequested: true, backgroundAuthorized: false), .suspend)
    }

    // MARK: BackupSettings

    func testBackupSettingsDefaultWifiOnlyAndIgnoresRetiredChargeOnly() throws {
        let tmp = TempDir()
        XCTAssertTrue(BackupSettings(directory: tmp.url).wifiOnly())
        tmp.write(BackupSettings.fileName, #"{"wifiOnly":false,"chargeOnly":true}"#)
        XCTAssertFalse(BackupSettings(directory: tmp.url).wifiOnly())
        try BackupSettings(directory: tmp.url).save(wifiOnly: true)
        XCTAssertTrue(BackupSettings(directory: tmp.url).wifiOnly())
        tmp.write(BackupSettings.fileName, "garbage")
        XCTAssertTrue(BackupSettings(directory: tmp.url).wifiOnly(), "损坏回默认（仅 Wi‑Fi）")
    }

    // MARK: NotifyOnFailurePrefs

    /// 缺失或损坏按「关」处理。
    func testNotifyOnFailureDefaultsOffAndRoundTrips() throws {
        let tmp = TempDir()
        XCTAssertFalse(NotifyOnFailurePrefs(directory: tmp.url).enabled())
        try NotifyOnFailurePrefs(directory: tmp.url).setEnabled(true)
        XCTAssertTrue(NotifyOnFailurePrefs(directory: tmp.url).enabled())
        tmp.write(NotifyOnFailurePrefs.fileName, "[]")
        XCTAssertFalse(NotifyOnFailurePrefs(directory: tmp.url).enabled())
    }

    // MARK: OnboardedDesktopsStore

    func testOnboardedDesktopsOnlyGrowAndSurviveRestart() throws {
        let tmp = TempDir()
        let store = OnboardedDesktopsStore(directory: tmp.url)
        XCTAssertFalse(store.anyOnboarded())
        try store.markOnboarded("node-mac")
        try store.markOnboarded("node-win")
        try store.markOnboarded("node-mac")
        try store.markOnboarded("  ")
        let reopened = OnboardedDesktopsStore(directory: tmp.url)
        XCTAssertTrue(reopened.wasOnboarded("node-mac"))
        XCTAssertTrue(reopened.wasOnboarded("node-win"))
        XCTAssertFalse(reopened.wasOnboarded(""))
        XCTAssertFalse(reopened.wasOnboarded("node-new"))
    }

    /// 损坏视为空集，按新电脑走 onboarding（fail-closed）。
    func testOnboardedDesktopsCorruptMeansNewDesktop() {
        let tmp = TempDir()
        tmp.write(OnboardedDesktopsStore.fileName, #"{"nodeIds": "#)
        let store = OnboardedDesktopsStore(directory: tmp.url)
        XCTAssertFalse(store.wasOnboarded("node-mac"))
        XCTAssertFalse(store.anyOnboarded())
    }

    // MARK: 升级后首次启动一次性补记

    func testInitBackfillsTheDesktopPairedAtUpgradeOnce() throws {
        let tmp = TempDir()
        tmp.write(OnboardedDesktopsStore.fileName, #"{"nodeIds": ["node-old"]}"#)
        let store = OnboardedDesktopsStore(directory: tmp.url)
        XCTAssertTrue(try store.initIfAbsent(daemonNodeId: "node-mac") { true })
        XCTAssertTrue(store.wasOnboarded("node-mac"))
        XCTAssertTrue(store.wasOnboarded("node-old"), "老记录原样保留")
        XCTAssertFalse(try store.initIfAbsent(daemonNodeId: "node-mac") { true }, "只补一次")
    }

    func testInitWithoutScopeDoesNotBackfill() throws {
        let tmp = TempDir()
        let store = OnboardedDesktopsStore(directory: tmp.url)
        XCTAssertFalse(try store.initIfAbsent(daemonNodeId: "node-mac") { false })
        XCTAssertFalse(store.wasOnboarded("node-mac"))
    }

    /// 已初始化后，认领老范围的新电脑不被补记为已知桌面。
    func testNewDesktopThatInheritedTheLegacyScopeIsNotBackfilledAfterInit() throws {
        let tmp = TempDir()
        let store = OnboardedDesktopsStore(directory: tmp.url)
        XCTAssertFalse(try store.initIfAbsent(daemonNodeId: nil) { XCTFail("没有配对不读范围"); return true })
        XCTAssertFalse(try store.initIfAbsent(daemonNodeId: "node-win") { true })
        XCTAssertFalse(store.wasOnboarded("node-win"))
        XCTAssertFalse(isKnownDesktop(store, daemonNodeId: "node-win") { true })
    }

    func testInitDoesNotReadScopeOnceInitialized() throws {
        let tmp = TempDir()
        let store = OnboardedDesktopsStore(directory: tmp.url)
        try store.markOnboarded("node-mac")
        var reads = 0
        XCTAssertFalse(try store.initIfAbsent(daemonNodeId: "node-win") { reads += 1; return true })
        XCTAssertEqual(reads, 0, "新版本写下的文件已带「已初始化」，不读范围（读范围会触发认领）")
    }

    /// App 里的闭包是真的读这台电脑的范围（`BackupScopeStore` 也拿 `JSONFile.lock`）：持锁求值不能死锁，且按 nodeId 读到的是这台的范围。
    /// 放到后台队列 + 超时，回归成不可重入的锁时本条超时变红而不是挂住整个测试进程。
    func testInitWithARealScopeReadDoesNotDeadlock() throws {
        let tmp = TempDir()
        tmp.write(OnboardedDesktopsStore.fileName, #"{"nodeIds": []}"#)
        try BackupScopeStore(directory: tmp.url, daemonNodeId: "node-mac").saveScope(selected: ["a"], allCurrent: ["a"])
        let store = OnboardedDesktopsStore(directory: tmp.url)
        let done = expectation(description: "init returns")
        var backfilled = false
        DispatchQueue.global().async {
            backfilled = (try? store.initIfAbsent(daemonNodeId: "node-mac") {
                (try? BackupScopeStore(directory: tmp.url, daemonNodeId: "node-mac").selectedBucketIds())?.isEmpty == false
            }) ?? false
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertTrue(backfilled)
        XCTAssertTrue(store.wasOnboarded("node-mac"))
    }

    func testInitLeavesACorruptFileAlone() throws {
        let tmp = TempDir()
        tmp.write(OnboardedDesktopsStore.fileName, #"{"nodeIds": "#)
        let store = OnboardedDesktopsStore(directory: tmp.url)
        XCTAssertFalse(try store.initIfAbsent(daemonNodeId: "node-mac") { true })
        XCTAssertFalse(store.wasOnboarded("node-mac"), "损坏 = 多问一次")
    }

    /// 标记不在就不读范围（读范围会触发一次性认领）。
    func testKnownDesktopDoesNotTouchScopeWhenNotOnboarded() throws {
        let tmp = TempDir()
        let store = OnboardedDesktopsStore(directory: tmp.url)
        var asked = false
        XCTAssertFalse(isKnownDesktop(store, daemonNodeId: "n", scopeNonEmpty: { asked = true; return true }))
        XCTAssertFalse(asked)
        try store.markOnboarded("n")
        XCTAssertTrue(isKnownDesktop(store, daemonNodeId: "n", scopeNonEmpty: { true }))
        XCTAssertFalse(isKnownDesktop(store, daemonNodeId: "n", scopeNonEmpty: { false }))
    }

    // MARK: Sentinel

    func testSentinelDecisionTable() {
        let h: Int64 = 60 * 60 * 1000
        let now: Int64 = 1_000 * h
        XCTAssertFalse(Sentinel.shouldNotify(SentinelState(lastReachableAt: 0, failedAttempts: 5), now: now), "从未可达 = 无结论")
        XCTAssertFalse(Sentinel.shouldNotify(SentinelState(lastReachableAt: now - 71 * h, failedAttempts: 5), now: now))
        XCTAssertFalse(Sentinel.shouldNotify(SentinelState(lastReachableAt: now - 73 * h, failedAttempts: 0), now: now), "手机自己没触发")
        XCTAssertTrue(Sentinel.shouldNotify(SentinelState(lastReachableAt: now - 73 * h, failedAttempts: 1), now: now))
        XCTAssertFalse(Sentinel.shouldNotify(SentinelState(lastReachableAt: now - 73 * h, failedAttempts: 1, lastNotifiedAt: now - 10 * h), now: now), "去重窗口")
    }

    func testSentinelStoreRoundTripAndReset() throws {
        let tmp = TempDir()
        try SentinelStore(directory: tmp.url).recordUnreachable()
        try SentinelStore(directory: tmp.url).recordUnreachable()
        XCTAssertEqual(SentinelStore(directory: tmp.url).load().failedAttempts, 2)
        try SentinelStore(directory: tmp.url).recordReachable(now: 42)
        XCTAssertEqual(SentinelStore(directory: tmp.url).load(), SentinelState(lastReachableAt: 42, failedAttempts: 0))
        try SentinelStore(directory: tmp.url).markNotified(now: 50)
        XCTAssertEqual(SentinelStore(directory: tmp.url).load().lastNotifiedAt, 50)
        tmp.write(SentinelStore.fileName, "x")
        XCTAssertEqual(SentinelStore(directory: tmp.url).load(), SentinelState())
    }

    // MARK: BackupScopeStore

    /// macOS 选 3 个 → 断开 → 连 Windows 选 1 个 → 连回 macOS：拿到的还是 macOS 那 3 个。
    func testScopeIsPerDesktop() throws {
        let tmp = TempDir()
        try BackupScopeStore(directory: tmp.url, daemonNodeId: "mac").saveScope(selected: ["a", "b", "c"], allCurrent: ["a", "b", "c", "d"])
        try BackupScopeStore(directory: tmp.url, daemonNodeId: "win").saveScope(selected: ["d"], allCurrent: ["a", "b", "c", "d"])
        XCTAssertEqual(try BackupScopeStore(directory: tmp.url, daemonNodeId: "mac").selectedBucketIds(), ["a", "b", "c"])
        XCTAssertEqual(try BackupScopeStore(directory: tmp.url, daemonNodeId: "win").selectedBucketIds(), ["d"])
        XCTAssertEqual(try BackupScopeStore(directory: tmp.url, daemonNodeId: "mac").knownBucketIds(), ["a", "b", "c", "d"])
    }

    /// nil = 从未保存过（不是「全部」）；空集是保存过的空范围。
    func testNeverSavedIsNilNotAll() throws {
        let tmp = TempDir()
        XCTAssertNil(try BackupScopeStore(directory: tmp.url, daemonNodeId: "mac").selectedBucketIds())
        try BackupScopeStore(directory: tmp.url, daemonNodeId: "mac").saveScope(selected: [], allCurrent: ["a"])
        XCTAssertEqual(try BackupScopeStore(directory: tmp.url, daemonNodeId: "mac").selectedBucketIds(), [])
    }

    /// 未配对时存的全局范围仅由首台配对桌面复制认领并盖章，第二台不继承。
    func testUnpairedScopeIsAdoptedOnceByTheFirstDesktop() throws {
        let tmp = TempDir()
        try BackupScopeStore(directory: tmp.url, daemonNodeId: nil).saveScope(selected: ["x"], allCurrent: ["x", "y"])
        XCTAssertEqual(try BackupScopeStore(directory: tmp.url, daemonNodeId: "first").selectedBucketIds(), ["x"])
        XCTAssertNil(try BackupScopeStore(directory: tmp.url, daemonNodeId: "second").selectedBucketIds())
        // 复制不是移动：全局那份原样留着。
        XCTAssertEqual(try BackupScopeStore(directory: tmp.url, daemonNodeId: nil).selectedBucketIds(), ["x"])
        XCTAssertTrue(tmp.read("backup_scope.json")?.contains(#""adopted_by":"first""#) ?? false)
    }

    func testAdoptionDecisionTable() {
        XCTAssertEqual(BackupScopeStore.decideAdoption(alreadyAdoptedBy: "a", legacyBuckets: ["x"]), .alreadyClaimed)
        XCTAssertEqual(BackupScopeStore.decideAdoption(alreadyAdoptedBy: nil, legacyBuckets: nil), .stampOnly)
        XCTAssertEqual(BackupScopeStore.decideAdoption(alreadyAdoptedBy: " ", legacyBuckets: []), .stampOnly)
        XCTAssertEqual(BackupScopeStore.decideAdoption(alreadyAdoptedBy: nil, legacyBuckets: ["x"]), .copyThenStamp)
    }

    func testCorruptScopeReadsAsNeverSaved() throws {
        let tmp = TempDir()
        tmp.write(BackupScopeStore.fileName(nodeId: "mac"), "{")
        XCTAssertNil(try BackupScopeStore(directory: tmp.url, daemonNodeId: "mac").selectedBucketIds())
    }

    /// 跨重启保留「待续完整照片权限」标记；缺失或损坏视作 false。
    func testPendingFullPhotoAccessSurvivesRestartAndCorruptMeansNone() throws {
        let tmp = TempDir()
        XCTAssertFalse(PendingFullPhotoAccessPrefs(directory: tmp.url).pending())
        try PendingFullPhotoAccessPrefs(directory: tmp.url).set(true)
        XCTAssertTrue(PendingFullPhotoAccessPrefs(directory: tmp.url).pending(), "新实例（= 冷启动）读得到")
        try PendingFullPhotoAccessPrefs(directory: tmp.url).set(false)
        XCTAssertFalse(PendingFullPhotoAccessPrefs(directory: tmp.url).pending())
        tmp.write(PendingFullPhotoAccessPrefs.fileName, "{")
        XCTAssertFalse(PendingFullPhotoAccessPrefs(directory: tmp.url).pending())
    }
}
