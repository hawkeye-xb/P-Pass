// 失败通知的触发集合、去重与落盘测试。
import Foundation
import XCTest
@testable import PPassCore

final class DefinitiveNoticesTests: XCTestCase {
    private func facts(pairingId: String? = "e1", lost: Bool = false, media: MediaAccessTier = .full,
                       requested: Bool = true, refresh: BackgroundRefreshAvailability = .available,
                       hasUsableSource: Bool = false) -> DefinitiveFacts {
        DefinitiveFacts(pairingId: pairingId, pairingLost: lost, mediaAccess: media, backgroundRequested: requested,
                        backgroundRefresh: refresh, hasUsableSource: hasUsableSource)
    }

    private func decide(_ prev: DefinitiveNoticeState, _ f: DefinitiveFacts, deliverable: Bool = true) -> DefinitiveDecision {
        decideDefinitiveNotices(prev: prev, facts: f, deliverable: deliverable)
    }

    // MARK: 触发集合

    func testOnlyTheThreeDefinitiveEventsExist() {
        XCTAssertEqual(Set(NoticeEvent.allCases), [.pairingLost, .mediaAccessRevoked, .backgroundStopped])
    }

    // MARK: 配对失效（去重键 = pairingId）

    func testPairingLostPostsOnceForAnPairingId() {
        let d1 = decide(DefinitiveNoticeState(), facts(lost: true))
        XCTAssertEqual(d1.post, [.pairingLost])
        XCTAssertEqual(d1.next.notifiedLostPairingId, "e1")
        let d2 = decide(d1.next, facts(lost: true))
        XCTAssertEqual(d2.post, [], "同一个配对代号只发一次")
    }

    func testIsLostFalseAfterRestartIsNotARecovery() {
        let posted = decide(DefinitiveNoticeState(), facts(lost: true)).next
        // 进程重启后 lost 标记还在盘上；就算读到 false 也不算恢复，更不复位。
        let d = decide(posted, facts(lost: false))
        XCTAssertEqual(d.next.notifiedLostPairingId, "e1")
        XCTAssertTrue(d.cancel.isEmpty)
        XCTAssertEqual(decide(d.next, facts(lost: true)).post, [], "重启后又读到 lost 也不重发")
    }

    func testNewPairingIdResetsAndNotifiesAgain() {
        let posted = decide(DefinitiveNoticeState(), facts(lost: true)).next
        let rescanned = decide(posted, facts(pairingId: "e2", lost: false))
        XCTAssertEqual(rescanned.cancel, [.pairingLost], "重新扫码：撤掉还挂着的旧通知")
        XCTAssertNil(rescanned.next.notifiedLostPairingId)
        XCTAssertEqual(decide(rescanned.next, facts(pairingId: "e2", lost: true)).post, [.pairingLost])
    }

    /// 被拒即清理删掉配对记录后，已发的「配对已失效」通知保留不撤也不重发。
    func testNoPairingKeepsTheLostNoticeAndNeverPostsAgain() {
        let posted = decide(DefinitiveNoticeState(), facts(lost: true)).next
        for lost in [true, false] {
            let d = decide(posted, facts(pairingId: nil, lost: lost))
            XCTAssertEqual(d.post, [])
            XCTAssertEqual(d.cancel, [], "清理之后没有配对：不撤通知")
            XCTAssertEqual(d.next.notifiedLostPairingId, "e1", "状态保留：之后重新评估也不重发")
        }
    }

    // MARK: 相册权限（变差才发，回到完整复位，无基线只记）

    func testFirstEvaluationOnlyRecordsTheMediaBaseline() {
        let d = decide(DefinitiveNoticeState(), facts(media: .none))
        XCTAssertEqual(d.post, [], "新装 / 升级上来：没有「上次」，只记基线不发")
        XCTAssertEqual(d.next.lastMediaAccess, "none")
    }

    func testMediaAccessGettingWorseNotifies() {
        let full = decide(DefinitiveNoticeState(), facts(media: .full)).next
        let partial = decide(full, facts(media: .partial))
        XCTAssertEqual(partial.post, [.mediaAccessRevoked(now: .partial)])
        let none = decide(partial.next, facts(media: .none))
        XCTAssertEqual(none.post, [.mediaAccessRevoked(now: .none)])
        XCTAssertEqual(decide(none.next, facts(media: .none)).post, [], "没再变差就不重发")
    }

    func testMediaAccessImprovingDoesNotNotifyAndFullCancels() {
        let none = DefinitiveNoticeState(lastMediaAccess: "none")
        XCTAssertEqual(decide(none, facts(media: .partial)).post, [])
        let back = decide(DefinitiveNoticeState(lastMediaAccess: "partial"), facts(media: .full))
        XCTAssertEqual(back.post, [])
        XCTAssertEqual(back.cancel, [.mediaAccessRevoked])
    }

    func testMediaAccessWorseWhileUnpairedOnlyRecords() {
        let d = decide(DefinitiveNoticeState(lastMediaAccess: "full"), facts(pairingId: nil, media: .none))
        XCTAssertEqual(d.post, [], "没配对：没有要备份的东西")
        XCTAssertEqual(d.next.lastMediaAccess, "none")
    }

    /// 仍有可用来源时备份可继续，照片权限下降不发「自动备份已停止」但仍推进基线。
    func testUsableSourceScopeDoesNotNotifyOnPhotoAccessDrop() {
        let full = decide(DefinitiveNoticeState(), facts(media: .full, hasUsableSource: true)).next
        let partial = decide(full, facts(media: .partial, hasUsableSource: true))
        XCTAssertEqual(partial.post, [], "目录备份仍在继续")
        let none = decide(partial.next, facts(media: .none, hasUsableSource: true))
        XCTAssertEqual(none.post, [])
        XCTAssertEqual(none.next.lastMediaAccess, "none", "状态照常推进")
        XCTAssertEqual(decide(none.next, facts(media: .none, hasUsableSource: true)).post, [], "同一档位不补发")
    }

    /// 纯相册范围、没有可用目录来源：相册侧真的停了，照旧通知。
    func testMixedScopeStillNotifiesOnPhotoAccessDrop() {
        let full = decide(DefinitiveNoticeState(), facts(media: .full, hasUsableSource: false)).next
        let d = decide(full, facts(media: .none, hasUsableSource: false))
        XCTAssertEqual(d.post, [.mediaAccessRevoked(now: .none)])
    }

    // MARK: 后台刷新被停

    func testFirstEvaluationOnlyRecordsTheRefreshBaseline() {
        let d = decide(DefinitiveNoticeState(), facts(refresh: .denied))
        XCTAssertEqual(d.post, [])
        XCTAssertEqual(d.next.lastBackgroundRefreshAvailable, false)
    }

    func testBackgroundRefreshTurnedOffNotifiesWhenTheUserWantsBackgroundBackup() {
        let on = decide(DefinitiveNoticeState(), facts()).next
        let off = decide(on, facts(refresh: .denied))
        XCTAssertEqual(off.post, [.backgroundRefreshOff(restricted: false)])
        XCTAssertEqual(decide(off.next, facts(refresh: .denied)).post, [], "已经是关的：不重发")
        let restricted = decide(on, facts(refresh: .restricted))
        XCTAssertEqual(restricted.post, [.backgroundRefreshOff(restricted: true)], "被屏幕使用时间 / 设备管理限制：用户自己改不了，文案不同")
    }

    func testBackgroundRefreshOffIsSilentWhenTheUserNeverAskedForBackgroundBackup() {
        let on = decide(DefinitiveNoticeState(), facts(requested: false)).next
        XCTAssertEqual(decide(on, facts(requested: false, refresh: .denied)).post, [])
    }

    func testBackgroundRefreshBackOnCancelsAndRearms() {
        let off = DefinitiveNoticeState(lastBackgroundRefreshAvailable: false)
        let back = decide(off, facts())
        XCTAssertEqual(back.cancel, [.backgroundStopped])
        XCTAssertEqual(decide(back.next, facts(refresh: .denied)).post, [.backgroundRefreshOff(restricted: false)], "恢复后再关：再发")
    }

    func testBackgroundRefreshOffWhileUnpairedOnlyRecords() {
        let d = decide(DefinitiveNoticeState(lastBackgroundRefreshAvailable: true), facts(pairingId: nil, refresh: .denied))
        XCTAssertEqual(d.post, [])
        XCTAssertEqual(d.next.lastBackgroundRefreshAvailable, false)
    }

    // MARK: 开关 / 系统授权：只挡发送，状态照常推进且不补发

    func testUndeliverableSuppressesPostButAdvancesState() {
        let prev = DefinitiveNoticeState(lastMediaAccess: "full", lastBackgroundRefreshAvailable: true)
        let all = facts(lost: true, media: .none, refresh: .denied)
        let blocked = decide(prev, all, deliverable: false)
        XCTAssertEqual(blocked.post, [])
        XCTAssertEqual(Set(blocked.undeliverable), [.pairingLost, .mediaAccessRevoked, .backgroundStopped])
        XCTAssertEqual(blocked.next, DefinitiveNoticeState(notifiedLostPairingId: "e1", lastMediaAccess: "none", lastBackgroundRefreshAvailable: false))
        // 打开开关 / 授权之后：同一状况不补发。
        let open = decide(blocked.next, all, deliverable: true)
        XCTAssertEqual(open.post, [])
        XCTAssertTrue(open.undeliverable.isEmpty)
    }

    func testUndeliverableStillAdvancesRecoveryAndBaselines() {
        let d = decide(DefinitiveNoticeState(notifiedLostPairingId: "e1", lastMediaAccess: "partial"), facts(pairingId: "e2", media: .full), deliverable: false)
        XCTAssertEqual(d.cancel, [.pairingLost, .mediaAccessRevoked])
        XCTAssertNil(d.next.notifiedLostPairingId)
        XCTAssertEqual(d.next.lastMediaAccess, "full")
    }

    // MARK: 落盘

    func testStatePersistsAcrossProcessRestarts() throws {
        let tmp = TempDir()
        let first = try DefinitiveEventMonitor.evaluate(store: DefinitiveNoticeStore(directory: tmp.url), facts: facts(lost: true), deliverable: true)
        XCTAssertEqual(first.post, [.pairingLost])
        // 重启后同一目录读取应不重发。
        let restarted = try DefinitiveEventMonitor.evaluate(store: DefinitiveNoticeStore(directory: tmp.url), facts: facts(lost: true), deliverable: true)
        XCTAssertEqual(restarted.post, [])
        let inMemoryOnly = try DefinitiveEventMonitor.evaluate(store: DefinitiveNoticeStore(directory: TempDir().url), facts: facts(lost: true), deliverable: true)
        XCTAssertEqual(inMemoryOnly.post, [.pairingLost])
    }

    func testStoreUsesAndroidFileNameAndFieldNames() throws {
        let tmp = TempDir()
        let store = DefinitiveNoticeStore(directory: tmp.url)
        try store.save(DefinitiveNoticeState(notifiedLostPairingId: "e1", lastMediaAccess: "partial", lastBackgroundRefreshAvailable: false))
        XCTAssertEqual(DefinitiveNoticeStore.fileName, "definitive_notices.json")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: tmp.url.appendingPathComponent("definitive_notices.json"))) as? [String: Any]
        XCTAssertEqual(json?["notifiedLostPairingId"] as? String, "e1")
        XCTAssertEqual(json?["lastMediaAccess"] as? String, "partial")
        XCTAssertEqual(json?["lastBackgroundRefreshAvailable"] as? Bool, false)
    }

    func testMissingFileIsAFreshBaselineSilently() {
        let logger = RecordingLogger()
        XCTAssertEqual(DefinitiveNoticeStore(directory: TempDir().url, logger: logger).load(), DefinitiveNoticeState())
        XCTAssertTrue(logger.lines.isEmpty)
    }

    func testCorruptFileFallsBackToBaselineAndSaysSo() {
        let tmp = TempDir()
        tmp.write(DefinitiveNoticeStore.fileName, "{not json")
        let logger = RecordingLogger()
        XCTAssertEqual(DefinitiveNoticeStore(directory: tmp.url, logger: logger).load(), DefinitiveNoticeState())
        XCTAssertFalse(logger.lines.isEmpty, "损坏不许静默")
    }

    func testSaveFailureSurfaces() {
        // 去重状态写不下去就必须抛：吞掉会让下一轮重发。目录位置被一个文件占着，写必败。
        let tmp = TempDir()
        let blocker = tmp.url.appendingPathComponent("blocked")
        try! Data().write(to: blocker)
        XCTAssertThrowsError(try DefinitiveNoticeStore(directory: blocker).save(DefinitiveNoticeState()))
    }
}
