// 来源整体不可用（SourceUnavailable）的引擎处理与全出口导入释放测试。
import Foundation
import XCTest
@testable import PPassCore

final class SourceUnavailableEngineTests: XCTestCase {

    func test2508DeselectedRevokedFolderDoesNotHideOrBlockSelectedRetry() async throws {
        let folder = FakeMedia()
        let rig = try Rig(source: { CompositeMediaSource(library: $0, others: [FakeFolderSource("old", media: folder)]) })
        for n in [1, 2] {
            let asset = FakePhoto(n: n, modified: 1, size: 2, content: "old-\(n)", generation: 1,
                                  bucket: "folder:old", idOverride: "folder:old:\(n)")
            folder.put(asset)
            try rig.order(asset, n == 1 ? .failed : .confirmed)
            if n == 2 {
                _ = try rig.store.upsertCompanionOrder(NewCompanionOrder(mediaId: asset.mediaId, primaryHash: asset.hash,
                    state: .failed, pairingId: "e1"))
            }
        }
        let good = try rig.order(rig.photo(3, generation: 3), .failed)
        try rig.advanceG(3)
        await rig.start()
        rig.media.scope = ["B7", "folder:old"]
        let original = try await rig.engine.syncItems()
        XCTAssertEqual(original.count, 3)
        folder.lookupThrows.set(SourceUnavailable(reason: "revoked"))
        let unavailable = try await rig.engine.syncItems()
        XCTAssertEqual(unavailable.filter(\.sourceUnavailable).map(\.id), original.filter { $0.id.orderId != good.id }.map(\.id))
        folder.lookups.set([])
        rig.media.scope = ["B7"]
        let base = try OrderCounts.read(from: rig.store, missingSourceAckAt: 0, nowMs: 10)
        let summary = try await rig.engine.withSyncCounts(base, refreshMedia: true)
        XCTAssertEqual(summary.byState[.failed], 1)
        XCTAssertEqual(summary.syncSnapshot?.map(\.id.orderId), [good.id])
        for old in original where old.id.orderId != good.id {
            let rejected = try await rig.engine.retrySyncItem(old.id)
            XCTAssertFalse(rejected.accepted)
        }
        XCTAssertTrue(folder.lookups.get().isEmpty)
        let result = try await rig.engine.retrySyncItem(XCTUnwrap(summary.syncSnapshot?.first?.id))
        XCTAssertTrue(result.accepted)
        await rig.engine.awaitIdle()
        XCTAssertEqual(rig.delivery.deliveredIds, [3])
        XCTAssertEqual(try rig.store.get(good.id)?.state, .confirmed)
    }

    func test2508SelectedUnavailableSourceIsIsolatedWithoutHidingOtherErrors() async throws {
        let folder = FakeMedia()
        let rig = try Rig(source: { CompositeMediaSource(library: $0, others: [FakeFolderSource("old", media: folder)]) })
        let asset = FakePhoto(n: 1, modified: 1, size: 2, content: "old", generation: 1,
                              bucket: "folder:old", idOverride: "folder:old:opaque")
        folder.put(asset)
        rig.media.scope = ["B7", "folder:old"]
        let old = try rig.order(asset, .failed)
        let good = try rig.order(rig.photo(2, generation: 2), .failed)
        folder.lookupThrows.set(SourceUnavailable(reason: "revoked"))
        let items = try await rig.engine.syncItems()
        XCTAssertEqual(items.map(\.id.orderId), [old.id, good.id])
        XCTAssertTrue(items[0].sourceUnavailable)
        XCTAssertFalse(items[0].failed)
        XCTAssertTrue(items[1].failed)
        XCTAssertNil(items[0].sizeBytes)
        folder.lookupThrows.set(CancellationError())
        do { _ = try await rig.engine.syncItems(); XCTFail("取消必须透传") } catch is CancellationError {}
        folder.lookupThrows.set(SQLiteError(code: 1, message: "lookup failed"))
        do { _ = try await rig.engine.syncItems(); XCTFail("数据库错误必须透传") } catch is SQLiteError {}
        folder.lookupThrows.set(nil)
        var moved = asset
        moved.bucket = "notSelected"
        folder.put(moved)
        let visible = try await rig.engine.syncItems()
        XCTAssertEqual(visible.map(\.id.orderId), [good.id])
        let rejected = try await rig.engine.retrySyncItem(items[0].id)
        XCTAssertFalse(rejected.accepted)
    }

    // 导入抛 SourceUnavailable：进 WAITING/sourceUnavailable，G 不推进、不建行、不计失败、不排探测。
    func testImportThrowingSourceUnavailableWaitsTheWholeFlowWithoutCountingAnything() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.importer.failures.set([SourceUnavailable(reason: "bookmark revoked")])
        await rig.start()

        await rig.trigger()

        let view = await rig.engine.view
        XCTAssertEqual(view.state, .waiting)
        XCTAssertEqual(view.waitReason, .sourceUnavailable)
        let gen1 = try rig.generation()
        XCTAssertEqual(gen1, 0, "G 不推进")
        let s1 = try rig.state(1)
        XCTAssertNil(s1, "不建行（没有失败次数可计）")
        XCTAssertEqual(rig.importer.imported.get().count, 1, "不按单张失败重试第二次")
        XCTAssertFalse(rig.fakeControl!.ladderSpent, "等用户重新授权，不排退避探测")
        XCTAssertEqual(rig.scheduler.unreachableProbes.get(), 0)
    }

    // lookup 抛 SourceUnavailable（新项）：整条 Flow 等待，不写游标或行。
    func testLookupThrowingSourceUnavailableOnAFreshItemWaitsWithoutWritingAnything() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.media.lookupThrows.set(SourceUnavailable(reason: "root not accessible"))
        await rig.start()

        await rig.trigger()

        let view = await rig.engine.view
        XCTAssertEqual(view.state, .waiting)
        XCTAssertEqual(view.waitReason, .sourceUnavailable)
        let gen2 = try rig.generation()
        XCTAssertEqual(gen2, 0, "G 不推进")
        let s2 = try rig.state(1)
        XCTAssertNil(s2, "不建行")
        XCTAssertEqual(rig.importer.imported.get(), [], "没走到导入")
    }

    // lookup 抛 SourceUnavailable（在途 order）：行原样不动，不加失败次数。
    func testLookupThrowingSourceUnavailableOnAnInFlightOrderLeavesTheRowUntouched() async throws {
        let rig = try Rig()
        let p = rig.photo(1, generation: 1)
        let order = try rig.order(p, .transferring)
        rig.media.lookupThrows.set(SourceUnavailable(reason: "bookmark revoked"))
        await rig.start()

        await rig.trigger()

        let view = await rig.engine.view
        XCTAssertEqual(view.state, .waiting)
        XCTAssertEqual(view.waitReason, .sourceUnavailable)
        let row = try rig.store.get(order.id)
        XCTAssertEqual(row?.state, .transferring, "在途 order 原样不动")
        XCTAssertEqual(row?.attempts, 0, "不计失败")
    }

    // 等待中下一轮恢复后照常传完并清除 WAITING。
    func testTheNextRoundAfterRecoveryTransfersNormallyAndClearsTheWait() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.importer.failures.set([SourceUnavailable(reason: "bookmark revoked")])
        await rig.start()
        await rig.trigger()
        let waiting = await rig.engine.view
        XCTAssertEqual(waiting.waitReason, .sourceUnavailable)

        await rig.trigger(.appForeground)

        let view = await rig.engine.view
        let st = try rig.state(1)
        XCTAssertEqual(st, .confirmed)
        XCTAssertEqual(view.state, .idle)
        XCTAssertNil(view.waitReason)
    }

    // 等待 sourceUnavailable 期间的对账轮不写 source_missing。
    func testPresenceReconciliationDoesNotWriteSourceMissingWhileWaitingForASource() async throws {
        let rig = try Rig()
        let p = rig.photo(1, generation: 1)
        await rig.start()
        await rig.trigger(.periodic)
        let st = try rig.state(1)
        XCTAssertEqual(st, .confirmed)

        // 第二轮：photo 2 的导入抛 SourceUnavailable → 整条 Flow 进等待（此时对账跑过一轮，photo 1 还在库、无事发生）。
        rig.importer.failures.set([SourceUnavailable(reason: "bookmark revoked")])
        rig.photo(2, generation: 2)
        await rig.trigger(.periodic)

        let view = await rig.engine.view
        XCTAssertEqual(view.waitReason, .sourceUnavailable, "photo 2 的导入抛出来，整条 Flow 等待")

        // 轮 3 入口仍在 sourceUnavailable 等待：缺席不可信，不得标源缺失。
        rig.media.remove(1)
        await rig.trigger(.periodic)

        let row1 = try rig.store.currentForMedia(mid(1))
        XCTAssertEqual(row1?.state, .confirmed, "缺席不再可信，已确认的不动")
        XCTAssertEqual(row1?.sourceMissing, false, "等待中（轮入口）缺席不写源缺失")

        // 恢复后：缺席重新可信，下一轮对账把 photo 1 标上 source_missing（状态仍 confirmed，副本不动）。
        rig.importer.failures.set([])
        await rig.trigger(.periodic)
        let st2 = try rig.store.currentForMedia(mid(1))
        XCTAssertEqual(st2?.sourceMissing, true, "恢复后缺席可信，照常判定")
        XCTAssertEqual(st2?.state, .confirmed, "presence 对账只标标志，不改状态")
    }

    // 扫描/发现阶段抛 SourceUnavailable：整条 Flow 等待，扫描保持脏。
    func testScanThrowingSourceUnavailableWaitsAndKeepsTheScanDirty() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        try rig.store.markScanDirty()
        rig.media.scanThrows.set(SourceUnavailable(reason: "enumeration failed mid-way"))
        await rig.start()

        await rig.trigger(.periodic)

        let view = await rig.engine.view
        XCTAssertEqual(view.state, .waiting)
        XCTAssertEqual(view.waitReason, .sourceUnavailable)
        let dirty = try rig.store.scanState().dirty
        XCTAssertTrue(dirty, "本轮报错，扫描保持脏，下轮从头")
        let gen3 = try rig.generation()
        XCTAssertEqual(gen3, 0, "G 不推进")
    }

    func testWakePlanForSourceUnavailableAwaitsTheUser() {
        XCTAssertEqual(wakePlanOf(.sourceUnavailable), .awaitsUser)
    }

    // rawValue 持久化于 flow-control.json，不可改名。
    func testRawValueIsStableForPersistence() {
        XCTAssertEqual(WaitReason.sourceUnavailable.rawValue, "SOURCE_UNAVAILABLE")
    }

    // MARK: 全出口清理

    // 确认出口调用 importer.release(hash)。
    func testConfirmedPathReleasesTheImport() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        await rig.start()
        await rig.trigger()

        XCTAssertEqual(try rig.state(1), .confirmed)
        XCTAssertEqual(rig.importer.released.get().count, 1, "确认后释放导入")
        XCTAssertEqual(rig.importer.released.get(), ["blake3:c1"], "释放的是这张的 hash")
    }

    // offer 判重零字节完成也应释放导入引用。
    func testAlreadyOnDesktopReleasesTheImport() async throws {
        let rig = try Rig()
        let p = rig.photo(1, generation: 1)
        rig.delivery.reportsBytes.set(false)
        await rig.start()
        await rig.trigger(.periodic)

        XCTAssertEqual(try rig.state(1), .confirmed)
        XCTAssertTrue(rig.importer.released.get().contains("blake3:c1"), "桌面已有也释放")
    }

    // #2476：上一轮因路径失败退出时 `withHeldImport` 已精确释放旧句柄；下一轮发现源已删仅结案为 skippedSourceMissing，
    // 不按持久化行里的裸 hash 再次调用 release（避免跨轮次/同 hash 误清）。而在本轮导入后供数期间遇源缺失时，精确释放本次句柄。
    func testSourceMissingReleasesTheRecordedHash() async throws {
        // 场景 A：本轮导入后供数期间触发 sourceMissing → 离开 withHeldImport 作用域时精确释放本次句柄。
        do {
            let rig = try Rig()
            _ = rig.photo(1, generation: 1)
            rig.delivery.script.update { $0.append { _ in .sourceMissing } }
            await rig.start()
            await rig.trigger(.periodic)

            XCTAssertEqual(try rig.state(1), .skippedSourceMissing)
            XCTAssertEqual(rig.importer.released.get(), ["blake3:c1"], "本轮导入后源缺失结案必须精确释放本次句柄")
        }

        // 场景 B：未导入前（lookup 即消失）结案为 skippedSourceMissing，本轮未导入则零额外 release（绝不按裸 hash 误清他人）。
        do {
            let rig = try Rig()
            let p = rig.photo(1, generation: 1)
            try rig.order(p, .pending)
            rig.media.remove(1)
            await rig.start()
            await rig.trigger(.periodic)

            XCTAssertEqual(try rig.state(1), .skippedSourceMissing)
            XCTAssertEqual(rig.importer.released.get(), [], "未导入即源缺失时不按持久化裸 hash 误清")
        }
    }

    // release 幂等（引擎不重复释放同一张）：确认后下一轮不再次释放。
    func testReleaseIsCalledOncePerItem() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        await rig.start()
        await rig.trigger()
        await rig.trigger(.periodic)

        XCTAssertEqual(try rig.state(1), .confirmed)
        XCTAssertEqual(rig.importer.released.get().filter { $0 == "blake3:c1" }.count, 1, "同一张只释放一次（引擎各出口互斥）")
    }
}

extension SourceUnavailableEngineTests {
    func testUnavailableWhileServingKeepsOrderForRecovery() async throws {
        let rig = try Rig()
        let photo = rig.photo(1, generation: 1)
        rig.delivery.script.set([{ _ in .sourceUnavailable }])
        await rig.start()
        await rig.trigger()
        let view = await rig.engine.view
        XCTAssertEqual(view.waitReason, .sourceUnavailable)
        let row = try XCTUnwrap(rig.current(1))
        XCTAssertEqual(row.state, .transferring)
        XCTAssertEqual(row.attempts, 0)
        XCTAssertEqual(rig.importer.released.get(), [photo.hash])
        XCTAssertTrue(rig.delivery.discarded.get().isEmpty)
        await rig.trigger(.appForeground)
        XCTAssertEqual(try rig.current(1)?.id, row.id)
        XCTAssertEqual(try rig.state(1), .confirmed)
    }
}
