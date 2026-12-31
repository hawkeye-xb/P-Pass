@testable import PPassCore
import XCTest
@testable import PPass

/// 首页裁决的契约测试——逐条移植 Android：
/// ui/BackupStatusTest、ui/UI16HeroGreenGateTest、backup/flow/W5EngineViewUiTest、ARCH14UiProjectionTest 的纯函数部分。
final class HomeProjectionTests: XCTestCase {
    typealias P = HomeProjection

    func testNewSnapshotWinsOverLateLoadAndError() {
        let id = SyncItem.ID(orderId: 1, companionId: nil, pairingId: "pair", version: "v1")
        let item = SyncItem(id: id, mediaId: "A", fileName: "A.mov", sizeBytes: 42, failed: true, lastError: .read)
        var state = SyncDetailsLoad()
        let old = state.begin()
        state.receive([])
        state.finish([item], generation: old)
        XCTAssertEqual(state.items, [])
        state.finish(nil, generation: old)
        XCTAssertFalse(state.failed)
        XCTAssertEqual(state.items, [])
        let refresh = state.begin()
        state.finish([item], generation: refresh)
        XCTAssertEqual(state.items, [item])
        state.receive(nil)
        state.finish([], generation: refresh)
        XCTAssertTrue(state.failed)
        XCTAssertNil(state.items)
    }

    func test2508FailureSummary() {
        L.apply(.zh)
        defer { L.reset() }
        XCTAssertEqual(P.backupUiState(FlowFacts(failed: 2), noAlbums: false), .trouble("2 项备份失败"))
    }

    func test2508StageAndDetailsCopy() throws {
        L.apply(.zh)
        defer { L.reset() }
        var view = EngineSnapshot(state: .running, pending: 1)
        view.fetchingFileName = "A.mov"
        XCTAssertEqual(TransferText.stage(view), "准备导入 · A.mov")
        view.fetchingMediaId = "asset"
        let id = SyncItem.ID(orderId: 10, companionId: nil, pairingId: "pair", version: "v1")
        let item = SyncItem(id: id, mediaId: "asset", fileName: "A.mov", sizeBytes: 2, failed: false, lastError: nil)
        let row = SyncRow(item, view: view)
        XCTAssertEqual(row.name, "A.mov")
        XCTAssertEqual(row.status, "准备导入")
        view = EngineSnapshot(state: .running, pending: 1, currentFileName: "A.mov", currentOrderId: 10,
                              currentBytesSent: 1, currentTotalBytes: 2)
        XCTAssertEqual(TransferText.stage(view), "发送中")
        XCTAssertEqual(TransferText.bytes(1, 2), "1 / 2 B")
        view.currentBytesSent = 2
        XCTAssertEqual(TransferText.stage(view), "电脑保存中")
        XCTAssertEqual(TransferText.bytes(2, 2), "2 / 2 B")
        view.currentBytesSent = 0; view.currentTotalBytes = 0
        XCTAssertEqual(TransferText.stage(view), "发送中")
        XCTAssertEqual(L.s("sync_details"), "未完成与失败")
        XCTAssertEqual(L.s("sync_release_note"), "释放空间前仍需检查电脑上的文件。")
        XCTAssertEqual(SyncRow.reason(.read), "无法读取文件")
        XCTAssertEqual(SyncRow.reason(.waitingForStability), "文件仍在变动，请等写入完成后重试。")
        XCTAssertEqual(SyncRow.reason(nil), "备份失败，原因未知")
        XCTAssertEqual(SyncRow.size(nil), "大小未知")
    }

    func test2508UnavailableSourceShowsReasonWithoutRetryButton() {
        L.apply(.zh)
        defer { L.reset() }
        for clip: Int64? in [nil, 7] {
            let id = SyncItem.ID(orderId: 1, companionId: clip, pairingId: "pair", version: "v1")
            let item = SyncItem(id: id, mediaId: "asset", fileName: nil, sizeBytes: nil, failed: false,
                                lastError: nil, sourceUnavailable: true)
            let row = SyncRow(item, view: nil)
            XCTAssertEqual(row.status, "有备份来源暂时访问不了，恢复访问后继续备份。")
            XCTAssertFalse(row.canRetry)
        }
    }

    func testStabilityWarningReplacesGenericFailureOnlyForChangingFiles() {
        let counts = OrderCounts(byState: [.failed: 1], confirmed: 0, lastSuccessAt: 0,
                                 missingSourceUnacknowledged: 0, missingSourceAcknowledged: 0, waitingForStability: 1)
        let facts = FlowFacts().applying(counts: .success(counts))
        XCTAssertEqual(facts.troubleTextKey, "state_waiting_for_stability")
        XCTAssertEqual(FlowFacts(failed: 1).troubleTextKey, "state_trouble")
    }

    func testMixedFailuresKeepGenericTroubleMessage() {
        L.apply(.zh)
        defer { L.reset() }
        let changing = FlowFacts(failed: 2, waitingForStability: 2)
        let mixed = FlowFacts(failed: 2, waitingForStability: 1)
        XCTAssertEqual(P.backupUiState(changing, noAlbums: false), .trouble("文件仍在变动，请等写入完成后重试。"))
        XCTAssertEqual(P.backupUiState(mixed, noAlbums: false), .trouble("2 项备份失败"))
        let counts = OrderCounts(byState: [.failed: 2], confirmed: 0, lastSuccessAt: 0,
                                 missingSourceUnacknowledged: 0, missingSourceAcknowledged: 0, waitingForStability: 1)
        XCTAssertEqual(FlowFacts().applying(counts: .success(counts)).troubleTextKey, "state_trouble")
        XCTAssertEqual(FlowFacts(failed: 2, waitingForStability: 2).troubleTextKey, "state_waiting_for_stability")
        XCTAssertEqual(FlowFacts().troubleTextKey, "state_trouble")
    }

    // MARK: BackupStatusTest

    func test_pending_over_zero_never_yields_all_safe() {
        XCTAssertEqual(P.statusLine(.allSafe(ingested: 3), pendingK: 54), .pending(54))
        XCTAssertEqual(P.statusLine(.idle, pendingK: 1), .pending(1))
        XCTAssertEqual(P.statusLine(.allSafe(ingested: 3), pendingK: 0), .allSafe)
    }

    func test_working_and_trouble_outrank_pending() {
        XCTAssertEqual(P.statusLine(.sending(done: 2, total: 9, currentFile: "a"), pendingK: 54), .working)
        XCTAssertEqual(P.statusLine(.trouble("x"), pendingK: 54), .trouble)
    }

    func test_epoch_zero_yields_never_not_a_date() {
        XCTAssertEqual(P.lastSuccess(ts: 0, now: 1_000_000), .never)
        XCTAssertEqual(P.lastSuccess(ts: -1, now: 1_000_000), .never)
    }

    func test_recent_timestamps_humanize() {
        let now: Int64 = 10_000_000_000
        XCTAssertEqual(P.lastSuccess(ts: now - 30_000, now: now), .justNow)
        XCTAssertEqual(P.lastSuccess(ts: now - 5 * 60_000, now: now), .minutesAgo(5))
        XCTAssertEqual(P.lastSuccess(ts: now - 3 * 3_600_000, now: now), .hoursAgo(3))
        XCTAssertEqual(P.lastSuccess(ts: now - 2 * 86_400_000, now: now), .at(now - 2 * 86_400_000))
    }

    // MARK: UI16HeroGreenGateTest（基线 n=10, confirmed=10）

    private let healthy = P.tripletOf(n: 10, confirmed: 10, lastSuccessAt: 1)

    func test_g1_partial_or_no_access_is_never_green() {
        XCTAssertFalse(P.heroNumberIsSafe(.partial, healthy, pairingLost: false))
        XCTAssertFalse(P.heroNumberIsSafe(.none, healthy, pairingLost: false))
    }

    func test_g2_to_g5_each_veto_green() {
        XCTAssertFalse(P.heroNumberIsSafe(.full, nil, pairingLost: false))
        XCTAssertFalse(P.heroNumberIsSafe(.full, healthy, pairingLost: true))
        XCTAssertFalse(P.heroNumberIsSafe(.full, P.tripletOf(n: 10, confirmed: 10, lastSuccessAt: 1, hasFailedNeedsUser: true), pairingLost: false))
        XCTAssertFalse(P.heroNumberIsSafe(.full, P.tripletOf(n: 10, confirmed: 10, lastSuccessAt: 1, pausedByUser: true), pairingLost: false))
    }

    func test_healthy_is_green_triplet_and_all_safe() {
        XCTAssertTrue(P.heroNumberIsSafe(.full, healthy, pairingLost: false))
        XCTAssertEqual(P.heroRender(.full, healthy), .triplet)
        XCTAssertEqual(healthy.m, 10)
        XCTAssertTrue(P.allSafeTextAllowed(.full, healthy, pairingLost: false, missingSource: 0))
    }

    func test_h_c_more_confirmed_than_n_is_unreconciled_and_clamped() {
        let t = P.tripletOf(n: 10, confirmed: 51, lastSuccessAt: 1)
        XCTAssertEqual(P.heroRender(.full, t), .unreconciled)
        XCTAssertEqual(t.m, 10)
        XCTAssertEqual(t.confirmedRaw, 51)
        XCTAssertFalse(P.allSafeTextAllowed(.full, t, pairingLost: false, missingSource: 0))
    }

    /// 权限不全 → 引导卡顶替数字（不渲染任何数，所以不可能盖「都存好了」的章）。
    func test_h_a_h_b_access_blocked_and_unreadable() {
        XCTAssertEqual(P.heroRender(.none, healthy), .accessBlocked)
        XCTAssertEqual(P.heroRender(.partial, healthy), .accessBlocked)
        XCTAssertEqual(P.heroRender(.full, nil), .unreadable)
        // 范围从未保存（没选相册）≠ 相册数量读不到：前者说「未选相册」，后者才说读取失败。
        XCTAssertEqual(P.heroRender(.full, nil, scopeSaved: false), .noAlbums)
        XCTAssertEqual(P.heroRender(.full, nil, scopeSaved: true), .unreadable)
        XCTAssertEqual(P.heroRender(.none, nil, scopeSaved: false), .accessBlocked, "权限不全仍压过一切")
        XCTAssertEqual(P.heroRender(.full, nil, countsReadable: false, scopeSaved: false), .countsUnreadable)
        XCTAssertFalse(P.allSafeTextAllowed(.partial, healthy, pairingLost: false, missingSource: 0))
    }

    /// 还有可用来源时权限不全不再压成「自动备份已停止」——纯目录按普通进度渲染；
    /// 目录 + 相册混合单独出「相册未完整授权」，只给「调整范围」出口。
    /// 反证：`heroRender` 去掉 `hasUsableSource` / `mixedAlbumIncomplete` 分支，本条红。
    func test_i_usable_source_keeps_progress_and_mixed_album_incomplete() {
        XCTAssertEqual(P.heroRender(.partial, healthy, hasUsableSource: true), .triplet, "纯目录：备份照常")
        XCTAssertEqual(P.heroRender(.none, healthy, hasUsableSource: true), .triplet)
        XCTAssertEqual(P.heroRender(.none, nil, scopeSaved: false, hasUsableSource: true), .noAlbums)
        XCTAssertEqual(P.heroRender(.partial, healthy, hasUsableSource: true, mixedAlbumIncomplete: true), .mixedAlbumIncomplete)
        XCTAssertEqual(P.heroRender(.none, healthy, hasUsableSource: false), .accessBlocked, "纯相册：仍然是已停止")
    }

    func test_rule_s_each_open_fact_vetoes_all_safe_text() {
        XCTAssertFalse(P.allSafeTextAllowed(.full, healthy, pairingLost: true, missingSource: 0))
        XCTAssertFalse(P.allSafeTextAllowed(.full, healthy, pairingLost: false, missingSource: 1))
        let skipped = P.tripletOf(n: 10, confirmed: 10, lastSuccessAt: 1, skippedByUser: 3)
        XCTAssertFalse(P.allSafeTextAllowed(.full, skipped, pairingLost: false, missingSource: 0))
    }

    func test_device_combos_lost_with_failures_and_paused() {
        let failed = P.tripletOf(n: 10, confirmed: 10, lastSuccessAt: 1, hasFailedNeedsUser: true)
        XCTAssertFalse(P.heroNumberIsSafe(.full, failed, pairingLost: true))
        XCTAssertFalse(P.allSafeTextAllowed(.full, failed, pairingLost: true, missingSource: 0))
        let paused = P.tripletOf(n: 23, confirmed: 23, lastSuccessAt: 1, pausedByUser: true)
        XCTAssertFalse(P.heroNumberIsSafe(.full, paused, pairingLost: false))
        XCTAssertFalse(P.allSafeTextAllowed(.full, paused, pairingLost: false, missingSource: 0))
    }

    // MARK: W5EngineViewUiTest

    private func facts(_ v: EngineSnapshot?, n: Int64 = 10, confirmed: Int64 = 3, failed: Int64 = 0) -> FlowFacts {
        FlowFacts(view: v, confirmed: confirmed, inScopeTotal: n, failed: failed)
    }

    func test_global_states_map_to_ui_states() {
        XCTAssertEqual(P.backupUiState(facts(EngineSnapshot(state: .paused)), noAlbums: false), .paused)
        XCTAssertEqual(P.backupUiState(facts(EngineSnapshot(state: .running)), noAlbums: false), .preparing)
        XCTAssertEqual(P.backupUiState(facts(EngineSnapshot(state: .running, pending: 4, doneThisRound: 2, currentFileName: "IMG_7.jpg")), noAlbums: false),
                       .sending(done: 3, total: 6, currentFile: "IMG_7.jpg"))
        XCTAssertEqual(P.backupUiState(facts(EngineSnapshot(state: .waiting, waitReason: .desktopUnreachable)), noAlbums: false),
                       .waiting(.desktopUnreachable))
        XCTAssertEqual(P.backupUiState(facts(EngineSnapshot(state: .idle, pending: 5)), noAlbums: false), .idle)
    }

    /// 取原图这一段。从 iCloud 下载 → 专门的状态（带进度、仍算进行中、可暂停）；本机读取 → 照常「传输中」。
    /// 反证：下载期间沿用上一张的 current（字节不动）→ 15 秒后「没有新数据」。
    func test_fetching_original_from_icloud_has_its_own_state() {
        var v = EngineSnapshot(state: .running, pending: 4, doneThisRound: 2)
        v.fetchingFileName = "IMG_8.HEIC"
        v.fetchingFromICloud = true
        v.fetchingFraction = 0.4
        let s = P.backupUiState(facts(v), noAlbums: false)
        XCTAssertEqual(s, .fetchingFromICloud(done: 3, total: 6, currentFile: "IMG_8.HEIC", fraction: 0.4))
        XCTAssertEqual(P.statusLine(s, pendingK: 4), .working)
        XCTAssertEqual(P.heroAction(s, pairingLost: false), .pause)

        v.fetchingFromICloud = false
        v.fetchingFraction = nil
        XCTAssertEqual(P.backupUiState(facts(v), noAlbums: false), .sending(done: 3, total: 6, currentFile: "IMG_8.HEIC"))
    }

    /// 对齐 Android FINISHING：字节已全部发出、在等确认，不算「没有新数据」。
    func testSavingNeverUsesSlowTextOrWaitingTint() {
        let now = Date(timeIntervalSince1970: 100)
        func slow(_ sent: Int64, _ seconds: Int) -> Int? {
            let view = EngineSnapshot(state: .running, currentOrderId: 1, currentBytesSent: sent, currentTotalBytes: 100)
            return TransferText.slowSeconds(view, mark: (1, sent, now.addingTimeInterval(-Double(seconds))), now: now)
        }
        XCTAssertNil(slow(99, 14))
        XCTAssertEqual(slow(99, 15), 15)
        XCTAssertNil(slow(100, 15))
        XCTAssertNil(slow(100, 60))
        XCTAssertNil(slow(101, 60))
    }

    func test_all_bytes_sent_is_finishing_not_slow() {
        XCTAssertTrue(TransferText.isFinishing(sent: 100, total: 100))
        XCTAssertFalse(TransferText.isFinishing(sent: 99, total: 100))
        XCTAssertFalse(TransferText.isFinishing(sent: 0, total: 0), "总数未知不算发完")
    }

    func test_status_lines_for_new_states() {
        XCTAssertEqual(P.statusLine(.preparing, pendingK: 3), .working)
        XCTAssertEqual(P.statusLine(.paused, pendingK: 3), .paused)
        XCTAssertEqual(P.statusLine(.waiting(.wifi), pendingK: 3), .waiting)
    }

    func test_waiting_outranks_failures_but_not_paired_does_not() {
        XCTAssertEqual(P.backupUiState(facts(EngineSnapshot(state: .waiting, waitReason: .battery), failed: 2), noAlbums: false), .waiting(.battery))
        XCTAssertEqual(P.backupUiState(facts(EngineSnapshot(state: .waiting, waitReason: .notPaired), failed: 2), noAlbums: false), .trouble(L.f("sync_failed_count", 2)))
    }

    func test_hero_action_pause_resume_and_hidden() {
        XCTAssertEqual(P.heroAction(.sending(done: 1, total: 2, currentFile: "a"), pairingLost: false), .pause)
        XCTAssertEqual(P.heroAction(.preparing, pairingLost: false), .pause)
        XCTAssertEqual(P.heroAction(.paused, pairingLost: false), .resume)
        XCTAssertNil(P.heroAction(.idle, pairingLost: false))
        XCTAssertNil(P.heroAction(.paused, pairingLost: true))
    }

    func test_null_view_falls_back_to_n_minus_m_and_is_not_all_done() {
        let f = facts(nil, n: 10, confirmed: 3)
        XCTAssertEqual(P.triplet(f, scopeSaved: true)?.k, 7)
        XCTAssertFalse(P.allDone(f))
        XCTAssertEqual(P.backupUiState(f, noAlbums: false), .idle)
    }

    func test_all_done_needs_zero_pending_and_something_done() {
        XCTAssertEqual(P.backupUiState(facts(EngineSnapshot(state: .idle, pending: 0)), noAlbums: false), .allSafe(ingested: 10))
        XCTAssertEqual(P.backupUiState(facts(EngineSnapshot(state: .idle, pending: 0), n: 0, confirmed: 0), noAlbums: false), .idle)
    }

    func test_no_albums_is_its_own_state_not_all_safe() {
        XCTAssertEqual(P.backupUiState(facts(EngineSnapshot(state: .idle, pending: 0)), noAlbums: true), .noAlbums)
        XCTAssertNil(P.triplet(facts(EngineSnapshot()), scopeSaved: false))
    }

    // MARK: ARCH14UiProjectionTest

    func test_round_ordinal() {
        XCTAssertTrue(P.roundOrdinal(doneThisRound: 0, pending: 0) == (1, 1))
        XCTAssertTrue(P.roundOrdinal(doneThisRound: 2, pending: 0) == (3, 3))
        XCTAssertTrue(P.roundOrdinal(doneThisRound: 2, pending: 5) == (3, 7))
        XCTAssertEqual(P.backupUiState(facts(EngineSnapshot(state: .running, pending: 0, doneThisRound: 10, currentFileName: "x")), noAlbums: false),
                       .sending(done: 11, total: 11, currentFile: "x"))
    }

    func test_every_wait_reason_has_copy_in_both_languages() {
        for r in WaitReason.allCases {
            let key = P.waitTextKey(r)
            for lang in ["en", "zh-Hans"] {
                let b = try! XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj").flatMap(Bundle.init(path:)))
                let s = b.localizedString(forKey: key, value: "\u{1}", table: "IOS")
                let t = b.localizedString(forKey: key, value: "\u{1}", table: nil)
                XCTAssertTrue(s != "\u{1}" || t != "\u{1}", "\(lang) 缺 \(key)（\(r.rawValue)）")
            }
        }
    }

    // MARK: heroSurfaceTone 状态矩阵

    func test_hero_surface_tone_matrix() {
        let done = P.tripletOf(n: 10, confirmed: 10, lastSuccessAt: 1)
        let pending = P.tripletOf(n: 10, confirmed: 4, lastSuccessAt: 1)
        let zero = P.tripletOf(n: 0, confirmed: 0, lastSuccessAt: 0)

        // 1. !autoRule 一律 neutral（即使权限阻断 / 等待 / allSafeAllowed）
        XCTAssertEqual(P.heroSurfaceTone(autoRule: false, render: .accessBlocked, uiState: .idle, triplet: done, fromTodayEmpty: false, allSafeAllowed: false), .neutral)
        XCTAssertEqual(P.heroSurfaceTone(autoRule: false, render: .triplet, uiState: .waiting(.wifi), triplet: pending, fromTodayEmpty: false, allSafeAllowed: false), .neutral)
        XCTAssertEqual(P.heroSurfaceTone(autoRule: false, render: .triplet, uiState: .allSafe(ingested: 10), triplet: done, fromTodayEmpty: false, allSafeAllowed: true), .neutral)

        // 2. act：autoRule 且 accessBlocked / mixedAlbumIncomplete
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .accessBlocked, uiState: .idle, triplet: done, fromTodayEmpty: false, allSafeAllowed: false), .act)
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .mixedAlbumIncomplete, uiState: .sending(done: 1, total: 2, currentFile: "a.jpg"), triplet: pending, fromTodayEmpty: false, allSafeAllowed: false), .act)

        // 3. waiting：unreconciled / waiting / paused / sending / fetching / preparing / k > 0
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .unreconciled, uiState: .idle, triplet: P.tripletOf(n: 10, confirmed: 20, lastSuccessAt: 1), fromTodayEmpty: false, allSafeAllowed: false), .waiting)
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .triplet, uiState: .waiting(.wifi), triplet: done, fromTodayEmpty: false, allSafeAllowed: true), .waiting)
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .triplet, uiState: .paused, triplet: done, fromTodayEmpty: false, allSafeAllowed: false), .waiting)
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .triplet, uiState: .sending(done: 1, total: 2, currentFile: "a.jpg"), triplet: done, fromTodayEmpty: false, allSafeAllowed: true), .waiting)
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .triplet, uiState: .fetchingFromICloud(done: 1, total: 2, currentFile: "a.heic", fraction: 0.5), triplet: done, fromTodayEmpty: false, allSafeAllowed: true), .waiting)
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .triplet, uiState: .preparing, triplet: done, fromTodayEmpty: false, allSafeAllowed: true), .waiting)
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .triplet, uiState: .idle, triplet: pending, fromTodayEmpty: false, allSafeAllowed: true), .waiting)

        // 4. neutral：noAlbums / countsUnreadable / unreadable / fromTodayEmpty / trouble / allSafeAllowed == false
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .noAlbums, uiState: .noAlbums, triplet: nil, fromTodayEmpty: false, allSafeAllowed: false), .neutral)
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .countsUnreadable, uiState: .idle, triplet: nil, fromTodayEmpty: false, allSafeAllowed: false), .neutral)
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .unreadable, uiState: .idle, triplet: nil, fromTodayEmpty: false, allSafeAllowed: false), .neutral)
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .triplet, uiState: .idle, triplet: zero, fromTodayEmpty: true, allSafeAllowed: true), .neutral)
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .triplet, uiState: .trouble("err"), triplet: done, fromTodayEmpty: false, allSafeAllowed: true), .neutral)
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .triplet, uiState: .allSafe(ingested: 10), triplet: done, fromTodayEmpty: false, allSafeAllowed: false), .neutral)

        // 5. safe：仅 allSafeAllowed 且无等待/进行中/异常
        XCTAssertEqual(P.heroSurfaceTone(autoRule: true, render: .triplet, uiState: .allSafe(ingested: 10), triplet: done, fromTodayEmpty: false, allSafeAllowed: true), .safe)
    }

    /// #2554：手选批次进行中（`open > 0 && !interrupted`）直接把真实序号投进 `backupUiState`，
    /// 不再回落为误导性的 `1 / 1`；暂停或无活跃手选时恢复常规状态与自动轮次序号。
    func test_picked_batch_replaces_transfer_ordinal_while_open_and_not_interrupted() {
        let running = EngineSnapshot(
            state: .running,
            pending: 0,
            doneThisRound: 0,
            currentFileName: "PICK_1.HEIC",
            currentOrderId: 1,
            currentBytesSent: 500,
            currentTotalBytes: 1_000
        )
        let batchStart = PickedBatchSummary(total: 2, delivered: 0, alreadyThere: 0, failed: 0, interrupted: false)
        XCTAssertEqual(
            P.backupUiState(facts(running), noAlbums: false, pickedBatch: batchStart),
            .sending(done: 1, total: 2, currentFile: "PICK_1.HEIC")
        )

        let batchSecond = PickedBatchSummary(total: 2, delivered: 1, alreadyThere: 0, failed: 0, interrupted: false)
        XCTAssertEqual(
            P.backupUiState(facts(running), noAlbums: false, pickedBatch: batchSecond),
            .sending(done: 2, total: 2, currentFile: "PICK_1.HEIC")
        )

        var icloudView = EngineSnapshot(state: .running, pending: 0, doneThisRound: 0)
        icloudView.fetchingFileName = "PICK_2.MOV"
        icloudView.fetchingFromICloud = true
        icloudView.fetchingFraction = 0.6
        XCTAssertEqual(
            P.backupUiState(facts(icloudView), noAlbums: false, pickedBatch: batchSecond),
            .fetchingFromICloud(done: 2, total: 2, currentFile: "PICK_2.MOV", fraction: 0.6)
        )

        // 暂停态保持 .paused，不额外衍生手选行
        let paused = EngineSnapshot(state: .paused, pending: 0, doneThisRound: 0)
        XCTAssertEqual(P.backupUiState(facts(paused), noAlbums: false, pickedBatch: batchStart), .paused)

        // 已中断或已结项批次不再覆盖自动轮次序号
        let autoRunning = EngineSnapshot(state: .running, pending: 4, doneThisRound: 1, currentFileName: "AUTO.HEIC", currentOrderId: 9)
        let interruptedBatch = PickedBatchSummary(total: 5, delivered: 1, alreadyThere: 0, failed: 0, interrupted: true)
        XCTAssertEqual(
            P.backupUiState(facts(autoRunning), noAlbums: false, pickedBatch: interruptedBatch),
            .sending(done: 2, total: 5, currentFile: "AUTO.HEIC")
        )
        let settledBatch = PickedBatchSummary(total: 2, delivered: 2, alreadyThere: 0, failed: 0, interrupted: false)
        XCTAssertEqual(
            P.backupUiState(facts(autoRunning), noAlbums: false, pickedBatch: settledBatch),
            .sending(done: 2, total: 5, currentFile: "AUTO.HEIC")
        )
    }
}
