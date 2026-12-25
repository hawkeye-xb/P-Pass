// 断开清单门禁测试：验证按清单执行，以及存储根/外部缓存目录下所有持久化状态均已登记。
import Foundation
import XCTest
@testable import PPassCore

private struct NullSubmitter: BackgroundTaskSubmitter {
    func submit(_ spec: BackgroundTaskRequestSpec) throws {}
    func submitShort(earliestBeginDate: Date) throws {}
    func cancel(identifier: String) {}
    func cancelAll() {}
}

private final class RecordingRuntime: DisconnectRuntime {
    var calls: [String] = []
    func stopFlowRuntime() { calls.append("flow") }
    func cancelScheduledWakes() { calls.append("wakes") }
    func stopMediaChangeObserver() { calls.append("media") }
    func clearThumbnailMemoryCache() { calls.append("thumbs") }
}

final class DisconnectManifestTests: XCTestCase {

    /// 真跑全部 store 的写入，再加上 App 层（配对 / 身份 / 原生仓库）放的东西，模拟一个「用过一阵」的存储根。
    private func populate(_ root: URL) throws {
        try AutoBackupPrefs(directory: root).setEnabled(true)
        try AutoBackupPrefs(directory: root).setRequested(true)
        try BackupSettings(directory: root).save(wifiOnly: false)
        try NotifyOnFailurePrefs(directory: root).setEnabled(false)
        try OnboardedDesktopsStore(directory: root).markOnboarded("node-a")
        try Data(#"{"asked":true}"#.utf8).write(to: root.appendingPathComponent("onboarding_notification_ask.json")) // 老版本留下的（#1262 退役）
        try BackgroundBackupOfferPrefs(directory: root).dismiss()
        try DefinitiveNoticeStore(directory: root).save(DefinitiveNoticeState(notifiedLostPairingId: "e"))
        try SentinelStore(directory: root).recordReachable(now: 1)
        try SavedToGalleryStore(directory: root).remember(hash: "h", localIdentifier: "L")
        try FileSafeCleanupBatchJournalStore(directory: root).claimSubmittedUnknown(
            SafeCleanupPendingBatchRecord(
                phase: .submittedUnknown,
                batchAttemptId: "attempt-1",
                pairingId: "pair-1",
                submittedIds: ["L"],
                items: [],
                createdAtMs: 1
            )
        )
        try PairingRemovedNoticeStore(directory: root).record()
        try ReviewPromptPrefs(directory: root).markBannerDismissed()
        try BackupScopeStore(directory: root, daemonNodeId: nil).saveScope(selected: ["x"], allCurrent: ["x"])
        try BackupScopeStore(directory: root, daemonNodeId: "node-a").saveScope(selected: ["a"], allCurrent: ["a"])
        let flow = FlowControlStore(directory: root)
        flow.setPaused(true)
        flow.setWaitReason(.wifi)
        let orders = try SQLiteOrderStore(directory: root)
        try orders.claimOwner("node-a", idFloor: 0)
        try orders.insert(NewOrder(mediaId: "m1", sourceVersion: "v", bucketId: "a", contentHash: "h", state: .confirmed, pairingId: "e"))
        try Data("{}".utf8).write(to: root.appendingPathComponent("pairing.json"))
        PlannedWakeScheduler(directory: root, submitter: NullSubmitter(), logger: NoopLogger()).scheduleUnreachableProbes()
        try Data([1, 2, 3]).write(to: root.appendingPathComponent(DeviceIdentity.legacyPlaintextFileName))
        try Data().write(to: root.appendingPathComponent(DeviceIdentity.markerFileName))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("iroh-blobs-provider/data"), withIntermediateDirectories: true)
        try Data([0]).write(to: root.appendingPathComponent("iroh-blobs-provider/data/blob"))
    }

    /// 某行清理文件失败时不短路后续运行时停止行，全部执行完后抛出首个错误。
    func testARowThatFailsDoesNotSkipTheRuntimeStopsAfterIt() throws {
        let tmp = TempDir()
        let stuck = tmp.file("pairing.json")
        try FileManager.default.createDirectory(at: stuck, withIntermediateDirectories: true)
        try Data([1]).write(to: stuck.appendingPathComponent("inner"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: stuck.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stuck.path) }
        let runtime = RecordingRuntime()
        XCTAssertThrowsError(try applyDisconnectManifest(root: tmp.url, runtime: runtime))
        XCTAssertEqual(Set(runtime.calls), ["flow", "wakes", "media", "thumbs"], "前面的行失败，运行时停止行照常执行")
    }

    /// 门禁：每一样落盘的状态都在清单里（含 SQLite 伴生文件）。
    func testEveryPersistedFileIsRegistered() throws {
        let tmp = TempDir()
        try populate(tmp.url)
        XCTAssertEqual(unregisteredStatePaths(root: tmp.url), [])
        tmp.write("stray-new-store.json", "{}")
        XCTAssertEqual(unregisteredStatePaths(root: tmp.url), ["stray-new-store.json"])
    }

    /// 断开：配对作废、停生产者（三个运行时）、自动备份停生产者留意图；其余（范围、账本、身份、连过的桌面……）原样留着。
    func testDisconnectAppliesEveryRow() throws {
        let tmp = TempDir()
        try populate(tmp.url)
        let runtime = RecordingRuntime()
        try applyDisconnectManifest(root: tmp.url, runtime: runtime)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.file("pairing.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.file(PlannedWakeScheduler.fileName).path), "唤醒计划随断开清掉")
        XCTAssertEqual(runtime.calls, ["flow", "wakes", "media", "thumbs"], "清单顺序就是执行顺序")
        XCTAssertFalse(AutoBackupPrefs(directory: tmp.url).enabled())
        XCTAssertTrue(AutoBackupPrefs(directory: tmp.url).requested())
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmp.file(DeviceIdentity.markerFileName).path), "本次安装的标记留着：断开后再配对还是同一台手机")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.file(DeviceIdentity.legacyPlaintextFileName).path), "旧明文私钥随断开清掉")
        XCTAssertNil(SavedToGalleryStore(directory: tmp.url).localIdentifier(for: "h"), "保存到相册的记录随断开清掉")
        XCTAssertNil(try FileSafeCleanupBatchJournalStore(directory: tmp.url).load(), "安全释放单槽预登记随断开清掉")
        XCTAssertTrue(PairingRemovedNoticeStore(directory: tmp.url).pending(), "被移除说明的标记活过断开")
        XCTAssertTrue(ReviewPromptPrefs(directory: tmp.url).state().bannerDismissed, "评分提示条终身仅一次记录活过断开")
        XCTAssertTrue(OnboardedDesktopsStore(directory: tmp.url).wasOnboarded("node-a"))
        XCTAssertEqual(try BackupScopeStore(directory: tmp.url, daemonNodeId: "node-a").selectedBucketIds(), ["a"])
        XCTAssertFalse(BackupSettings(directory: tmp.url).wifiOnly())
        XCTAssertTrue(FlowControlStore(directory: tmp.url).paused(), "待拍板行：现状保留")
        XCTAssertEqual(try SQLiteOrderStore(directory: tmp.url).currentOrders().collect().count, 1, "连回同一台桌面 CONFIRMED 仍有效")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmp.file("iroh-blobs-provider/data/blob").path))
    }

    // MARK: 原图缓存（存储根外 Caches / tmp）

    private struct Roots {
        let root = TempDir(), caches = TempDir(), tmp = TempDir()
        var external: DisconnectExternalRoots { DisconnectExternalRoots(caches: caches.url, tmp: tmp.url) }
        func exists(_ dir: TempDir, _ rel: String) -> Bool { FileManager.default.fileExists(atPath: dir.file(rel).path) }
    }

    private func populateOriginalCaches(_ r: Roots) throws {
        let fm = FileManager.default
        for rel in [
            "ppass-videos/abc.mov",
            "ppass-videos/def.mov.part",
            "ppass-cache-thumb256/t.jpg",
            "ppass-cache-large1440/l.jpg",
            "ppass-cache-video-segments/v.seg",
            "ppass-cache-originals/o.heic",
        ] {
            try fm.createDirectory(at: r.caches.file(rel).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: r.caches.file(rel))
        }
        for rel in [
            "ppass-share/p.jpg",
            "ppass-batch-share/batch-share-1/b.jpg",
            "ppass-blobstore/data/blob",
            "ppass-originals/mine.heic",
        ] {
            try fm.createDirectory(at: r.tmp.file(rel).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: r.tmp.file(rel))
        }
        try Data([1]).write(to: r.caches.file("system-owned.db"))
        try Data([1]).write(to: r.tmp.file("system-owned.tmp"))
    }

    /// 断开清理外部原图缓存与临时仓库，不触碰系统文件及导入器目录。
    func testDisconnectClearsTheOriginalCachesOutsideTheStorageRoot() throws {
        let r = Roots()
        try populateOriginalCaches(r)
        try applyDisconnectManifest(root: r.root.url, runtime: RecordingRuntime(), external: r.external)
        XCTAssertFalse(r.exists(r.caches, "ppass-videos"), "视频原图缓存整目录清掉（含 .part）")
        XCTAssertFalse(r.exists(r.caches, "ppass-cache-thumb256"))
        XCTAssertFalse(r.exists(r.caches, "ppass-cache-large1440"))
        XCTAssertFalse(r.exists(r.caches, "ppass-cache-video-segments"))
        XCTAssertFalse(r.exists(r.caches, "ppass-cache-originals"), "桶 4 原图缓存断开必清")
        XCTAssertFalse(r.exists(r.tmp, "ppass-share"))
        XCTAssertFalse(r.exists(r.tmp, "ppass-batch-share"), "批量分享会话目录断开必清")
        XCTAssertFalse(r.exists(r.tmp, "ppass-blobstore"))
        XCTAssertTrue(r.exists(r.tmp, "ppass-originals/mine.heic"), "导入器临时目录是手机自己的照片，不碰")
        XCTAssertTrue(r.exists(r.caches, "system-owned.db"))
        XCTAssertTrue(r.exists(r.tmp, "system-owned.tmp"))
    }

    /// 不给外部根就不碰（包测试跑在开发机上，不许误删真缓存）。
    func testWithoutExternalRootsTheCachesAreNotTouched() throws {
        let r = Roots()
        try populateOriginalCaches(r)
        try applyDisconnectManifest(root: r.root.url, runtime: RecordingRuntime())
        XCTAssertTrue(r.exists(r.caches, "ppass-videos/abc.mov"))
        XCTAssertTrue(r.exists(r.tmp, "ppass-share/p.jpg"))
    }

    /// 门禁同步覆盖 Caches / tmp 中 `ppass-` 前缀目录。
    func testTheGateCoversTheOriginalCacheDirectories() throws {
        let r = Roots()
        try populateOriginalCaches(r)
        XCTAssertEqual(unregisteredStatePaths(root: r.root.url, external: r.external), [])
        try FileManager.default.createDirectory(at: r.caches.file("ppass-new-cache"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: r.tmp.file("ppass-new-temp"), withIntermediateDirectories: true)
        XCTAssertEqual(unregisteredStatePaths(root: r.root.url, external: r.external), ["caches:ppass-new-cache", "tmp:ppass-new-temp"])
        let without = DisconnectState.allCases.filter { $0 != .originalVideoCache }
        XCTAssertTrue(unregisteredStatePaths(root: r.root.url, manifest: without, external: r.external).contains("caches:ppass-videos"))
        let withoutBucket4 = DisconnectState.allCases.filter { $0 != .originalsBucketCache }
        XCTAssertTrue(unregisteredStatePaths(root: r.root.url, manifest: withoutBucket4, external: r.external).contains("caches:ppass-cache-originals"))
    }

    func testRowMatchingCoversCompanionsButNotLookalikes() {
        XCTAssertTrue(DisconnectState.orderDB.matches("backup-orders.db-wal"))
        XCTAssertTrue(DisconnectState.orderDB.matches("backup-orders.db"))
        XCTAssertFalse(DisconnectState.orderDB.matches("backup-orders.dbx"))
        XCTAssertTrue(DisconnectState.backupScope.matches("backup_scope-node123.json"))
        XCTAssertFalse(DisconnectState.backupScope.matches("backup_scope.json"))
        XCTAssertTrue(DisconnectState.backupScopeUnpaired.matches("backup_scope.json"))
        XCTAssertTrue(DisconnectState.nativeBlobStore.matches("iroh-blobs-provider/data/blob"))
        XCTAssertFalse(DisconnectState.flowRuntime.matches("anything"))
    }

    /// 被拒移除一次性说明标记的往返读写及 KEEP 语义验证。
    func testPairingRemovedNoticeRoundTripsAndSurvivesTheManifest() throws {
        let tmp = TempDir()
        let store = PairingRemovedNoticeStore(directory: tmp.url)
        XCTAssertFalse(store.pending())
        try store.record()
        XCTAssertTrue(PairingRemovedNoticeStore(directory: tmp.url).pending(), "落盘后新实例读得到")
        store.clear()
        XCTAssertFalse(store.pending(), "用户看到后清掉")
        XCTAssertEqual(DisconnectState.pairingRemovedNotice.disposition, .keep)
    }

    /// Keychain 试用账本必须在断开清单登记为 `.keep`（`.keychain` 域），且不污染文件系统门禁检查。
    func testTrialLedgerIsRegisteredAsKeychainKeepAndSurvivesDisconnect() throws {
        XCTAssertEqual(DisconnectState.trialLedger.base, .keychain)
        XCTAssertEqual(DisconnectState.trialLedger.disposition, .keep)
        XCTAssertEqual(DisconnectState.trialLedger.path, EntitlementConstants.trialLedgerKeychainIdentifier)

        let tmp = TempDir()
        try populate(tmp.url)
        try applyDisconnectManifest(root: tmp.url, runtime: RecordingRuntime())
        XCTAssertEqual(unregisteredStatePaths(root: tmp.url), [])

        // 负向门禁：.keychain 行绝不能误匹配存储根下同名的文件系统路径。
        let keychainLookalikePath = tmp.file(EntitlementConstants.trialLedgerKeychainIdentifier)
        try FileManager.default.createDirectory(
            at: keychainLookalikePath.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{}".utf8).write(to: keychainLookalikePath)
        XCTAssertEqual(
            unregisteredStatePaths(root: tmp.url),
            [EntitlementConstants.trialLedgerKeychainIdentifier]
        )

        tmp.write("unregistered-entitlement-cache.json", "{}")
        XCTAssertEqual(
            unregisteredStatePaths(root: tmp.url),
            [EntitlementConstants.trialLedgerKeychainIdentifier, "unregistered-entitlement-cache.json"]
        )
    }

    /// 每一行都有依据，CLEAR / RESET / STOP 只出现在定过语义的行上。
    func testEveryRowHasABasis() {
        for row in DisconnectState.allCases {
            XCTAssertFalse(row.basis.isEmpty, "\(row)")
            if row.basis.hasPrefix(undecidedBasis) { XCTAssertEqual(row.disposition, .keep, "\(row)：待拍板的行只能是现状（不碰）") }
            XCTAssertEqual(row.path == nil, row.disposition == .stop, "\(row)：运行时行没有路径，落盘行一定有")
        }
    }
}
