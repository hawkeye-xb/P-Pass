// Live Photo 配对视频补传账本（companion_orders）契约测试，对着真实 SQLite 文件跑。
import Foundation
import SQLite3
import XCTest
@testable import PPassCore

final class CompanionOrderStoreTests: XCTestCase {
    private var tmp: TempDir!
    private var clock: ManualClock!

    override func setUp() {
        tmp = TempDir(name)
        clock = ManualClock(1_000)
    }

    private func newStore(logger: CoreLogger = NoopLogger()) throws -> SQLiteOrderStore {
        try SQLiteOrderStore(directory: tmp.url, logger: logger, clock: clock.function)
    }

    func testUpsertIsIdempotentAndPreservesConfirmedOrSkippedStatus() throws {
        let store = try newStore()
        let inserted = try store.upsertCompanionOrder(
            NewCompanionOrder(mediaId: "m1", primaryHash: "ph-1", pairingId: "pair-1")
        )
        XCTAssertEqual(inserted.mediaId, "m1")
        XCTAssertEqual(inserted.primaryHash, "ph-1")
        XCTAssertNil(inserted.companionHash)
        XCTAssertEqual(inserted.state, .pending)
        XCTAssertEqual(inserted.attempts, 0)
        XCTAssertEqual(inserted.pairingId, "pair-1")
        XCTAssertEqual(inserted.createdAtMs, 1_000)
        XCTAssertEqual(inserted.updatedAtMs, 1_000)

        clock.now = 2_000
        XCTAssertTrue(try store.transitionCompanionOrder(inserted.id, expected: [.pending], to: .uploading))
        clock.now = 3_000
        XCTAssertTrue(try store.transitionCompanionOrder(inserted.id, expected: [.uploading], to: .confirmed, companionHash: "mov-blake3-1"))

        // 再次扫描到同一 (mediaId, primaryHash) 时，不得把已确认重置回 pending，也不得清掉 companionHash。
        clock.now = 4_000
        let reupserted = try store.upsertCompanionOrder(
            NewCompanionOrder(mediaId: "m1", primaryHash: "ph-1", pairingId: "pair-1")
        )
        XCTAssertEqual(reupserted.id, inserted.id)
        XCTAssertEqual(reupserted.state, .confirmed)
        XCTAssertEqual(reupserted.companionHash, "mov-blake3-1")
        XCTAssertEqual(reupserted.createdAtMs, 1_000)
        XCTAssertEqual(reupserted.updatedAtMs, 3_000)

        // 同理：skipped_edited 也必须幂等保留。
        let edited = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "m2", primaryHash: "ph-2", pairingId: "pair-1"))
        XCTAssertTrue(try store.transitionCompanionOrder(edited.id, expected: [.pending], to: .skippedEdited))
        let reupsertedEdited = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "m2", primaryHash: "ph-2", pairingId: "pair-1"))
        XCTAssertEqual(reupsertedEdited.state, .skippedEdited)

        // 同一 mediaId 编辑出新版本（primaryHash 变化）应建新行，不与旧版本混用。
        let editedLive = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "m1", primaryHash: "ph-1-v2", pairingId: "pair-1"))
        XCTAssertGreaterThan(editedLive.id, edited.id)
        XCTAssertEqual(editedLive.state, .pending)
        XCTAssertEqual(try store.companionOrders(forMedia: "m1").map(\.primaryHash), ["ph-1", "ph-1-v2"])
    }

    /// 没拿到真 MOV 字节算哈希绝不允许标 confirmed（包含插入态与状态转换两条路）。
    func testCannotMarkConfirmedWithoutCompanionHash() throws {
        let store = try newStore()

        XCTAssertThrowsError(
            try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "m-bad", primaryHash: "ph-bad", companionHash: nil, state: .confirmed, pairingId: "p1"))
        ) { err in
            XCTAssertEqual((err as? SQLiteError)?.code, SQLITE_CONSTRAINT)
        }
        XCTAssertNil(try store.companionOrder(mediaId: "m-bad", primaryHash: "ph-bad"))

        let row = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "m1", primaryHash: "ph-1", pairingId: "p1"))
        XCTAssertTrue(try store.transitionCompanionOrder(row.id, expected: [.pending], to: .uploading))

        clock.now = 5_000
        XCTAssertThrowsError(
            try store.transitionCompanionOrder(row.id, expected: [.uploading], to: .confirmed, companionHash: nil)
        ) { err in
            XCTAssertEqual((err as? SQLiteError)?.code, SQLITE_CONSTRAINT)
        }
        XCTAssertThrowsError(
            try store.transitionCompanionOrder(row.id, expected: [.uploading], to: .confirmed, companionHash: "   ")
        ) { err in
            XCTAssertEqual((err as? SQLiteError)?.code, SQLITE_CONSTRAINT)
        }
        let stillUploading = try XCTUnwrap(store.companionOrder(row.id))
        XCTAssertEqual(stillUploading.state, .uploading)
        XCTAssertNil(stillUploading.companionHash)
        XCTAssertEqual(stillUploading.updatedAtMs, 1_000)

        // 若已在 uploading 时记录了真实 companionHash，不传新哈希也可转到 confirmed。
        XCTAssertTrue(try store.transitionCompanionOrder(row.id, expected: [.uploading], to: .uploading, companionHash: "mov-blake3-real"))
        XCTAssertTrue(try store.transitionCompanionOrder(row.id, expected: [.uploading], to: .confirmed, companionHash: nil))
        XCTAssertEqual(try store.companionOrder(row.id)?.companionHash, "mov-blake3-real")
        XCTAssertEqual(try store.companionOrder(row.id)?.state, .confirmed)
    }

    func testTransitionCompareAndSetRetryAndRequeueAndCounts() throws {
        let store = try newStore()
        let a = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "m1", primaryHash: "ph-1", pairingId: "p1"))
        let b = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "m2", primaryHash: "ph-2", pairingId: "p1"))
        let c = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "m3", primaryHash: "ph-3", pairingId: "p1"))

        // CAS 不匹配时不得写任何列。
        clock.now = 2_000
        XCTAssertFalse(try store.transitionCompanionOrder(a.id, expected: [.uploading], to: .failed, countAttempt: true, companionHash: nil))
        XCTAssertEqual(try store.companionOrder(a.id)?.state, .pending)
        XCTAssertEqual(try store.companionOrder(a.id)?.attempts, 0)
        XCTAssertEqual(try store.companionOrder(a.id)?.updatedAtMs, 1_000)

        // 分页读取待补传队列：默认按 live 优先、同组按策略顺序（backfill 为新→旧 DESC）。
        XCTAssertEqual(try store.pendingCompanionOrders(limit: 2).map(\.id), [c.id, b.id])
        XCTAssertEqual(try store.companionOrders(inStates: [.pending], afterId: a.id, limit: 2).map(\.id), [b.id, c.id])

        // a 进入 uploading 后留在中断态；b 失败 1 次；c 失败 2 次。
        XCTAssertTrue(try store.transitionCompanionOrder(a.id, expected: [.pending], to: .uploading))
        XCTAssertEqual(try store.pendingCompanionOrders().map(\.id), [c.id, b.id])

        XCTAssertTrue(try store.transitionCompanionOrder(b.id, expected: [.pending], to: .failed, countAttempt: true))
        XCTAssertTrue(try store.transitionCompanionOrder(c.id, expected: [.pending], to: .failed, countAttempt: true))
        XCTAssertTrue(try store.transitionCompanionOrder(c.id, expected: [.failed], to: .failed, countAttempt: true))

        XCTAssertEqual(
            try store.countCompanionOrdersByState(),
            [.uploading: 1, .failed: 2]
        )

        // 进程中断恢复：uploading 回退到 pending；失败重试按上限只恢复 b；默认 backfill 按新→旧取。
        XCTAssertEqual(try store.requeueUploadingCompanionOrders(), 1)
        XCTAssertEqual(try store.retryFailedCompanionOrders(maxAttempts: 2), 1)
        XCTAssertEqual(try store.pendingCompanionOrders().map(\.id), [b.id, a.id])
        XCTAssertEqual(try store.companionOrder(b.id)?.attempts, 1, "重试保留已有失败次数")
        XCTAssertEqual(try store.companionOrder(c.id)?.state, .failed, "达上限的失败项不再自动回到 pending")
    }

    /// 已被编辑成静图的资产标为 skipped_edited 后离开待补传队列，不阻塞后续补传。
    func testSkippedEditedLeavesPendingQueueAndDoesNotWedgeBackfill() throws {
        let store = try newStore()
        let edited = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "m1", primaryHash: "ph-1", pairingId: "p1"))
        let intact = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "m2", primaryHash: "ph-2", pairingId: "p1"))

        XCTAssertTrue(try store.transitionCompanionOrder(edited.id, expected: [.pending], to: .skippedEdited))
        let pending = try store.pendingCompanionOrders()
        XCTAssertEqual(pending.map(\.id), [intact.id])
        let reloaded = try XCTUnwrap(store.companionOrder(edited.id))
        XCTAssertTrue(reloaded.state.isSettled)
        XCTAssertFalse(reloaded.state.isOpen)
        XCTAssertNil(reloaded.companionHash)
    }

    /// 换桌面清空 companion_orders 并抬高 idFloor；重连同一台桌面完整保留。
    func testClaimOwnerClearsCompanionOrdersOnNewDesktopAndPreservesOnSameDesktop() throws {
        let store = try newStore()
        XCTAssertFalse(try store.claimOwner("desk-a", idFloor: 100))
        let rowA = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "m1", primaryHash: "ph-1", pairingId: "p-a"))
        XCTAssertGreaterThan(rowA.id, 100)
        XCTAssertTrue(try store.transitionCompanionOrder(rowA.id, expected: [.pending], to: .confirmed, companionHash: "mov-a"))

        // 重配同一台电脑不动 companion_orders。
        XCTAssertFalse(try store.claimOwner("desk-a", idFloor: 5_000))
        XCTAssertEqual(try store.companionOrder(rowA.id)?.state, .confirmed)

        // 换到新电脑必须清空旧电脑的伴随订单并抬高 id 起点。
        XCTAssertTrue(try store.claimOwner("desk-b", idFloor: 5_000))
        XCTAssertNil(try store.companionOrder(rowA.id))
        XCTAssertEqual(try store.countCompanionOrdersByState(), [:])
        let rowB = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "m1", primaryHash: "ph-1", pairingId: "p-b"))
        XCTAssertGreaterThan(rowB.id, 5_000)
        XCTAssertEqual(rowB.state, .pending)
    }

    func testCompanionOrdersSurviveReopenAndSchemaUpgradeRebuildsCleanly() throws {
        var store: SQLiteOrderStore? = try newStore()
        try store!.claimOwner("desk-a", idFloor: 10)
        let row = try store!.upsertCompanionOrder(NewCompanionOrder(mediaId: "m1", primaryHash: "ph-1", pairingId: "p1", origin: .live))
        XCTAssertEqual(row.origin, .live)
        XCTAssertTrue(try store!.transitionCompanionOrder(row.id, expected: [.pending], to: .confirmed, companionHash: "mov-1"))
        store!.close()
        store = nil

        let reopened = try newStore()
        let loaded = try XCTUnwrap(reopened.companionOrder(row.id))
        XCTAssertEqual(loaded.state, .confirmed)
        XCTAssertEqual(loaded.companionHash, "mov-1")
        XCTAssertEqual(loaded.origin, .live)
        reopened.close()

        // 模拟旧版 schema（user_version = 3，无 origin 列）：无对外用户，打开即整库干净重建到最新 schemaVersion = 4。
        let legacyDir = TempDir("legacy-v3")
        let legacyPath = legacyDir.file(SQLiteOrderStore.fileName).path
        var rawDb: OpaquePointer?
        XCTAssertEqual(sqlite3_open(legacyPath, &rawDb), SQLITE_OK)
        XCTAssertEqual(
            sqlite3_exec(
                rawDb,
                "CREATE TABLE orders (id INTEGER PRIMARY KEY); CREATE TABLE companion_orders (id INTEGER PRIMARY KEY, media_id TEXT NOT NULL, primary_hash TEXT NOT NULL); PRAGMA user_version = 3;",
                nil, nil, nil
            ),
            SQLITE_OK
        )
        sqlite3_close(rawDb)

        let upgraded = try SQLiteOrderStore(directory: legacyDir.url, clock: clock.function)
        let fresh = try upgraded.upsertCompanionOrder(NewCompanionOrder(mediaId: "m2", primaryHash: "ph-2", pairingId: "p2", origin: .live))
        XCTAssertEqual(fresh.state, .pending)
        XCTAssertEqual(fresh.origin, .live)
    }

    func testLiveOriginPreemptsBackfillAndBackfillConsumesNewestFirst() throws {
        let store = try newStore()
        for idx in 1...25 {
            let row = try store.upsertCompanionOrder(
                NewCompanionOrder(
                    mediaId: String(format: "old-%02d", idx),
                    primaryHash: String(format: "%064d", idx),
                    pairingId: "p1",
                    origin: .backfill
                )
            )
            XCTAssertEqual(row.origin, .backfill)
        }
        for idx in 1...3 {
            let row = try store.upsertCompanionOrder(
                NewCompanionOrder(
                    mediaId: "live-\(idx)",
                    primaryHash: String(format: "f%063d", idx),
                    pairingId: "p1",
                    origin: .live
                )
            )
            XCTAssertEqual(row.origin, .live)
        }

        // 总队列优先全部 live（FIFO），随后按新→旧消费 backfill。
        XCTAssertEqual(
            try store.pendingCompanionOrders(limit: 5).map(\.mediaId),
            ["live-1", "live-2", "live-3", "old-25", "old-24"]
        )
        XCTAssertEqual(
            try store.pendingCompanionOrders(origin: .live).map(\.mediaId),
            ["live-1", "live-2", "live-3"]
        )
        XCTAssertEqual(
            try store.pendingCompanionOrders(origin: .backfill, limit: 8).map(\.mediaId),
            (18...25).reversed().map { String(format: "old-%02d", $0) }
        )

        // 已存在的 pending backfill 行在收到 live 信号时幂等提权为 live；live 不会被 backfill 降级；已确认行保持不变。
        let promoted = try store.upsertCompanionOrder(
            NewCompanionOrder(
                mediaId: "old-10",
                primaryHash: String(format: "%064d", 10),
                pairingId: "p1",
                origin: .live
            )
        )
        XCTAssertEqual(promoted.origin, .live)
        let notDowngraded = try store.upsertCompanionOrder(
            NewCompanionOrder(
                mediaId: "live-1",
                primaryHash: String(format: "f%063d", 1),
                pairingId: "p1",
                origin: .backfill
            )
        )
        XCTAssertEqual(notDowngraded.origin, .live)

        let confirmedBackfill = try XCTUnwrap(store.companionOrder(mediaId: "old-25", primaryHash: String(format: "%064d", 25)))
        XCTAssertTrue(try store.transitionCompanionOrder(confirmedBackfill.id, expected: [.pending], to: .uploading))
        clock.now = 9_999
        XCTAssertTrue(try store.transitionCompanionOrder(confirmedBackfill.id, expected: [.uploading], to: .confirmed, companionHash: "mov-25"))
        clock.now = 12_000
        let untouchedConfirmed = try store.upsertCompanionOrder(
            NewCompanionOrder(
                mediaId: "old-25",
                primaryHash: String(format: "%064d", 25),
                pairingId: "p1",
                origin: .live
            )
        )
        XCTAssertEqual(untouchedConfirmed.origin, .backfill)
        XCTAssertEqual(untouchedConfirmed.state, .confirmed)
        XCTAssertEqual(untouchedConfirmed.updatedAtMs, 9_999)
    }
}
