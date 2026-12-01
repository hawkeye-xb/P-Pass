// 前台补捞与后台唤醒调度逻辑测试。
import Foundation
import XCTest
@testable import PPassCore

final class RecordingSubmitter: BackgroundTaskSubmitter, @unchecked Sendable {
    let submitted = Locked<[BackgroundTaskRequestSpec]>([])
    let shorts = Locked<[Date]>([])
    let cancelledIdentifiers = Locked<[String]>([])
    let cancels = Locked(0)
    let refuse = Locked(false)
    struct Refused: Error {}

    func submit(_ spec: BackgroundTaskRequestSpec) throws {
        if refuse.get() { throw Refused() }
        submitted.update { $0.append(spec) }
    }

    func submitShort(earliestBeginDate: Date) throws {
        if refuse.get() { throw Refused() }
        shorts.update { $0.append(earliestBeginDate) }
    }

    func cancel(identifier: String) {
        cancelledIdentifiers.update { $0.append(identifier) }
    }

    func cancelAll() { cancels.update { $0 += 1 } }
    var last: BackgroundTaskRequestSpec? { submitted.get().last }
}

final class ForegroundCatchupTests: XCTestCase {

    /// 回到前台发起一轮补捞并传完新照片。
    func testComingBackToTheForegroundCatchesUp() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        await rig.start()
        let catchup = ForegroundCatchup(engine: rig.engine)
        let issued = await catchup.appDidBecomeActive()
        XCTAssertTrue(issued)
        await catchup.awaitSettled()
        XCTAssertEqual(rig.delivery.deliveredIds, [1])
    }

    /// 连续多次回前台合并成一轮补捞。
    func testRepeatedResumesCoalesceIntoOneRound() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        await rig.start()
        rig.delivery.hold.set(true)
        let catchup = ForegroundCatchup(engine: rig.engine)
        await catchup.appDidBecomeActive()
        await eventually("delivery started") { rig.delivery.requests.get().count == 1 }
        for _ in 0..<5 {
            let issued = await catchup.appDidBecomeActive()
            XCTAssertFalse(issued)
        }
        rig.delivery.release()
        await catchup.awaitSettled()
        let issuedCount = await catchup.issued
        XCTAssertEqual(issuedCount, 1)
        XCTAssertEqual(rig.lease.acquires.get(), 1)
        // 跑完之后的下一次回前台照常补捞。
        let again = await catchup.appDidBecomeActive()
        XCTAssertTrue(again)
        await catchup.awaitSettled()
    }

    /// 暂停期间回前台不恢复消费（只重算待办）。
    func testAResumeWhilePausedDoesNotConsume() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.fakeControl?.pausedFlag = true
        await rig.start()
        let catchup = ForegroundCatchup(engine: rig.engine)
        await catchup.appDidBecomeActive()
        await catchup.awaitSettled()
        XCTAssertEqual(rig.delivery.requests.get().count, 0)
        XCTAssertEqual(rig.lease.acquires.get(), 0)
        XCTAssertEqual(rig.fakeControl?.pausedFlag, true, "回前台不解除暂停")
        let pending = await rig.pending()
        XCTAssertEqual(pending, 1)
    }

    /// Wi‑Fi 条件不满足时回前台 → 等待中（WIFI），不计失败、不申请租约。
    func testAResumeOnCellularWithWifiOnlyWaitsWithoutCounting() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.conditions.set(Conditions(wifiOnly: true, onUnmetered: false))
        await rig.start()
        let catchup = ForegroundCatchup(engine: rig.engine)
        await catchup.appDidBecomeActive()
        await catchup.awaitSettled()
        let view = await rig.engine.view
        XCTAssertEqual(view.waitReason, .wifi)
        XCTAssertNil(try rig.current(1))
        XCTAssertEqual(rig.lease.acquires.get(), 0)
    }
}
