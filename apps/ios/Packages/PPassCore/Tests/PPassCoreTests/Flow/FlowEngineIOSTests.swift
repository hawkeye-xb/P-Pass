// iOS 特有引擎语义测试（iCloud 原图、游标失效 3105、执行租约收回等）。
import Foundation
import XCTest
@testable import PPassCore

final class FlowEngineIOSTests: XCTestCase {

    // MARK: 字节数以导入为准

    /// lookup 给不出字节数时，交付请求与视图均以导入实测字节数为准。
    func testDeliveryUsesTheImportedSizeWhenLookupCannotTell() async throws {
        let rig = try Rig()
        let p = rig.photo(1, generation: 1)
        rig.media.sizeUnknownBeforeImport.set(true)
        await rig.start()
        await rig.trigger()

        let requests = rig.delivery.requests.get()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.details.sizeBytes, p.size)
        XCTAssertGreaterThan(p.size, 0)
    }

    // MARK: 取原图阶段单独显示

    /// 从 iCloud 下载期间视图展示 fetching、清掉上一张 current，交付开始后收起 fetching。
    func testWhileFetchingFromICloudTheViewShowsTheFetchNotThePreviousItem() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        rig.importer.iCloudProgress.set([mid(2): [0.5]])
        rig.importer.holdIds.set([mid(2)])
        await rig.start()
        await rig.engine.trigger(.mediaChange)
        await eventually("fetching photo 2 from iCloud") { await rig.engine.view.fetching?.fraction == 0.5 }

        let v = await rig.engine.view
        XCTAssertEqual(rig.delivery.deliveredIds, [1], "第 1 张已传完")
        XCTAssertNil(v.current, "上一张不再挂在 current 上")
        XCTAssertEqual(v.fetching?.mediaId, mid(2))
        XCTAssertEqual(v.fetching?.fromICloud, true)
        XCTAssertEqual(v.state, .running)

        rig.importer.releaseHold()
        await eventually("photo 2 delivered") { rig.delivery.deliveredIds == [1, 2] }
        let after = await rig.engine.view
        XCTAssertNil(after.fetching)
    }

    /// 本机原图（导入端不回报 iCloud）：取原图这一段 fromICloud 保持 false，首页按普通「传输中」显示。
    func testLocalFetchIsNotReportedAsICloud() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.importer.holdIds.set([mid(1)])
        await rig.start()
        await rig.engine.trigger(.mediaChange)
        await eventually("fetching photo 1") { await rig.engine.view.fetching?.mediaId == mid(1) }
        let fromICloud = await rig.engine.view.fetching?.fromICloud
        XCTAssertEqual(fromICloud, false)
        rig.importer.releaseHold()
        await eventually("delivered") { rig.delivery.deliveredIds == [1] }
    }

    // MARK: iCloud 原图

    /// 新照片 iCloud 原图因网络拉取失败：不建行、不推进 G、不计失败，等待并排探测梯；恢复后照常传完。
    func testANewPhotoWhoseICloudOriginalCannotBeFetchedWaitsWithoutCountingAFailure() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        rig.importer.iCloudOffline.set([mid(1)])
        await rig.start()
        await rig.trigger()

        XCTAssertNil(try rig.current(1), "不建行")
        XCTAssertEqual(try rig.generation(), 0, "G 不越过它")
        XCTAssertEqual(rig.delivery.requests.get().count, 0, "队头那张拿不到原图，这一轮停下，不跳过它去传后面的")
        var view = await rig.engine.view
        XCTAssertEqual(view.state, .waiting)
        XCTAssertEqual(view.waitReason, .originalUnavailable)
        XCTAssertEqual(view.pending, 2)
        XCTAssertEqual(rig.scheduler.unreachableProbes.get(), 1)
        XCTAssertEqual(rig.lease.releases.get(), 1, "退出循环、释放租约")

        rig.importer.iCloudOffline.set([])
        await rig.trigger(.networkChange)
        XCTAssertEqual(rig.delivery.deliveredIds, [1, 2])
        XCTAssertEqual(try rig.current(1)?.attempts, 0)
        view = await rig.engine.view
        XCTAssertEqual(view.state, .idle)
        XCTAssertEqual(rig.scheduler.probesCancelled.get(), 1, "#762：成功了，撤掉这组探测")
    }

    /// 遗留续传的那张原图被清出本地、又拉不下来：行原样不动（传输中、0 次），等待中。
    func testALegacyOrderWhoseICloudOriginalCannotBeFetchedIsLeftAsItIs() async throws {
        let rig = try Rig()
        let p = rig.photo(1, generation: 1)
        let o = try rig.order(p, .transferring)
        try rig.advanceG(1)
        rig.importer.iCloudOffline.set([mid(1)])
        await rig.start()
        await rig.trigger()
        let row = try XCTUnwrap(rig.store.get(o.id))
        XCTAssertEqual(row.state, .transferring)
        XCTAssertEqual(row.attempts, 0)
        XCTAssertEqual(rig.delivery.discarded.get(), [], "不丢桌面半截")
        let view = await rig.engine.view
        XCTAssertEqual(view.waitReason, .originalUnavailable)
    }

    /// 资源确实不可得（不是网络问题，导入抛错）：才计入失败预算。
    func testAnOriginalThatIsGenuinelyUnavailableCountsAsAFailure() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.importer.failures.set([FakeImportError(), FakeImportError()])
        await rig.start()
        await rig.trigger()
        XCTAssertEqual(try rig.state(1), .failed)
        XCTAssertEqual(try rig.current(1)?.attempts, 1)
    }

    /// D-08 + D4：入口计数只读元数据——条件不满足 / 桌面不可达 / 租约被拒时，一次导入（= 一次 iCloud 下载）都没有。
    func testTheEntryNeverTriggersAnICloudDownload() async throws {
        let rig = try Rig()
        for n in 1...3 { rig.photo(n, generation: Int64(n)) }
        await rig.start()
        rig.conditions.set(Conditions(wifiOnly: true, onUnmetered: false))
        await rig.trigger(.foregroundMediaChange)
        rig.conditions.set(Conditions())
        rig.probe.result.set(.unreachable)
        await rig.trigger(.foregroundMediaChange)
        rig.probe.result.set(.reachable(advertisedPairingId: "e1", health: nil, capabilities: []))
        rig.lease.grant.set(false)
        await rig.trigger(.foregroundMediaChange)
        XCTAssertEqual(rig.importer.imported.get(), [])
        let pending = await rig.pending()
        XCTAssertEqual(pending, 3)
    }

    /// 网络在 iCloud 下载途中断掉（onNetworkLost）：导入被取消，什么都不建、什么都不计。
    func testLosingTheNetworkDuringAnICloudDownloadCountsNothing() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.importer.hold.set(true)
        await rig.start()
        await rig.engine.trigger(.mediaChange)
        await eventually("import started") { rig.importer.imported.get().count == 1 }
        await rig.engine.onNetworkLost()
        XCTAssertNil(try rig.current(1))
        XCTAssertEqual(rig.fakeControl!.wait, .desktopUnreachable)
        rig.importer.releaseHold()
    }

    // MARK: 手机本地空间不足

    /// 取原图时手机空间不足：不建行、不推进 G、不计失败，整体等待（LOCAL_STORAGE_FULL）并排探测梯；空间释放后传完。
    func testPhoneStorageFullWaitsWithoutCountingAnyFailure() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        rig.importer.phoneStorageFull.set(true)
        await rig.start()
        await rig.trigger()
        XCTAssertNil(try rig.current(1))
        XCTAssertNil(try rig.current(2))
        XCTAssertEqual(rig.importer.imported.get(), [mid(1)], "队头写不下就停，不逐张去试")
        XCTAssertEqual(try rig.generation(), 0)
        var view = await rig.engine.view
        XCTAssertEqual(view.state, .waiting)
        XCTAssertEqual(view.waitReason, .localStorageFull)
        XCTAssertEqual(view.pending, 2)
        XCTAssertEqual(rig.scheduler.unreachableProbes.get(), 1)

        rig.importer.phoneStorageFull.set(false)
        await rig.trigger(.unreachableProbe)
        XCTAssertEqual(rig.delivery.deliveredIds, [1, 2])
        XCTAssertEqual(try rig.current(1)?.attempts, 0)
        view = await rig.engine.view
        XCTAssertEqual(view.state, .idle)
    }

    /// I-09（遗留续传）：在途的那张行原样不动（传输中、0 次）。
    func testPhoneStorageFullLeavesALegacyOrderAsItIs() async throws {
        let rig = try Rig()
        let p = rig.photo(1, generation: 1)
        let o = try rig.order(p, .transferring)
        try rig.advanceG(1)
        rig.importer.phoneStorageFull.set(true)
        await rig.start()
        await rig.trigger()
        XCTAssertEqual(try rig.store.get(o.id)?.state, .transferring)
        XCTAssertEqual(try rig.store.get(o.id)?.attempts, 0)
        XCTAssertEqual(rig.fakeControl?.wait, .localStorageFull)
    }

    // MARK: 发现游标失效（3105）

    /// token 过期：G 重置并置脏扫描，已确认同版本不重传，只传新照片。
    func testAnExpiredDiscoveryCursorRescansAndConvergesWithoutDuplicates() async throws {
        let rig = try Rig()
        let one = rig.photo(1, generation: 1)
        let two = rig.photo(2, generation: 2)
        try rig.order(one, .confirmed)
        try rig.order(two, .confirmed)
        try rig.advanceG(2)
        await rig.start()
        rig.photo(3, generation: 3) // 过期期间新拍的
        rig.media.expireTokens()

        await rig.trigger()

        XCTAssertEqual(rig.delivery.deliveredIds, [3], "只传真正没备份的那张")
        XCTAssertEqual(try rig.state(3), .confirmed)
        XCTAssertFalse(try rig.store.scanState().dirty, "扫描收敛")
        XCTAssertEqual(FakePosition.decode(try rig.store.discoveryState()!.position).pairingId, 2, "G 换成新 token 代")
        XCTAssertTrue(rig.logger.contains("discovery cursor expired (3105)"))
        // 之后照常按新 G 发现新照片。
        rig.photo(4, generation: 4)
        await rig.trigger()
        XCTAssertEqual(rig.delivery.deliveredIds, [3, 4])
    }

    /// 计数阶段撞上过期：用全量差集精确计数且不写 G，重置交由下一轮。
    func testAnExpiredCursorWhileCountingGivesAnExactCountWithoutTouchingG() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        rig.fakeControl!.pausedFlag = true
        await rig.start()
        rig.media.expireTokens()
        await rig.trigger(.foregroundMediaChange)
        let pending = await rig.pending()
        XCTAssertEqual(pending, 2)
        XCTAssertFalse(try rig.store.scanState().dirty)
        XCTAssertEqual(FakePosition.decode(try rig.store.discoveryState()!.position).pairingId, 1)
        rig.fakeControl!.pausedFlag = false
        await rig.trigger()
        XCTAssertEqual(rig.delivery.deliveredIds, [1, 2], "这一轮自己发现失效、重置、扫描")
        XCTAssertEqual(FakePosition.decode(try rig.store.discoveryState()!.position).pairingId, 2)
    }

    /// 收尾期间到达的触发不丢，收尾后继续跑下一轮。
    func testATriggerArrivingWhileTheCycleIsFinishingIsNotLost() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        await rig.start()
        rig.afterCycleHold.set(true)
        await rig.engine.trigger(.mediaChange)
        await eventually("first photo confirmed") { (try? rig.state(1)) == .confirmed }
        rig.photo(2, generation: 2)
        let started = await rig.engine.trigger(.mediaChange)
        XCTAssertFalse(started, "收尾期间到达：被合并")
        rig.afterCycleHold.set(false)
        rig.afterCycleGate.open()
        await rig.engine.awaitIdle()
        XCTAssertEqual(rig.delivery.deliveredIds, [1, 2])
    }

    /// 照片库身份变了（换库 / 重建）：G 重置、扫描置脏。
    func testAChangedLibraryIdentityResetsTheCursor() async throws {
        let rig = try Rig()
        let one = rig.photo(1, generation: 1)
        try rig.order(one, .confirmed)
        try rig.advanceG(1)
        rig.photo(2, generation: 1) // 同一代、id 更大：旧 G（整代已过）之下，只有扫描取得到
        try rig.advanceG(1)
        await rig.start()
        rig.media.identity = "lib-2"
        await rig.trigger()
        XCTAssertEqual(rig.delivery.deliveredIds, [2])
        XCTAssertEqual(try rig.store.discoveryState()?.libraryIdentity, "lib-2")
    }

    /// iOS 变体（G 不透明、覆盖写）：一轮之后 G 恰好停在最后一张新照片的位置；遗留 / 补传 / 扫描的提交从不写 G。
    func testDiscoveryOnlyMovesForwardAlongTheSourceOrder() async throws {
        let rig = try Rig()
        let legacy = rig.photo(1, generation: 50)
        try rig.order(legacy, .transferring)
        rig.photo(2, generation: 5)
        rig.photo(3, generation: 7)
        rig.photo(4, generation: 7)
        let seen = Locked<[Int64]>([])
        rig.delivery.onStart.set { _ in seen.update { $0.append(try! rig.generation()) } }
        await rig.start()
        await rig.trigger()
        XCTAssertEqual(rig.delivery.deliveredIds, [1, 2, 3, 4])
        XCTAssertEqual(seen.get(), [0, 0, 5, 7], "每张开始时 G 停在上一张新照片处；遗留 #1（第 50 代）没有把 G 推过去")
        let end = FakePosition.decode(try rig.store.discoveryState()!.position)
        XCTAssertEqual(end.generation, 50, "最后发现链走过了 #1 所在的第 50 代（它已有行，被跳过推进）")
    }

    // MARK: G 跨图库静默错位

    /// G 不精确时，下一个对账轮扫描找回漏项（非对账触发不扫，已确认不重传）。
    func testAMisplacedCursorIsCaughtByTheNextReconcileRound() async throws {
        let rig = try Rig()
        rig.media.precise.set(false)
        let one = rig.photo(1, generation: 1)
        try rig.order(one, .confirmed)
        rig.photo(3, generation: 3) // 错位：G 已经在它后面，系统也不报 3105
        try rig.advanceG(5)
        await rig.start()
        await rig.trigger(.mediaChange)
        XCTAssertEqual(rig.delivery.requests.get().count, 0, "非对账轮不扫")
        await rig.trigger(.appForeground)
        XCTAssertEqual(rig.delivery.deliveredIds, [3], "对账轮把漏掉的找回来，已确认的 #1 不重传")
        XCTAssertFalse(try rig.store.scanState().dirty)
        await rig.trigger(.periodic)
        XCTAssertEqual(rig.delivery.deliveredIds, [3], "再扫一遍也不重复传")
    }

    /// 对照：G 精确时对账轮不额外扫（错位的那张不会被找回——这正是 PPassMedia 必须报不精确的理由）。
    func testAPreciseCursorIsNotRescannedOnReconcileRounds() async throws {
        let rig = try Rig()
        rig.photo(3, generation: 3)
        try rig.advanceG(5)
        await rig.start()
        await rig.trigger(.appForeground)
        XCTAssertEqual(rig.delivery.requests.get().count, 0)
        XCTAssertEqual(rig.lease.acquires.get(), 0)
    }

    /// 不精确 + 没有漏网的：对账轮的全量差集为 0，入口当场收掉扫描，不申请租约、不探测。
    func testAnImpreciseCursorWithNothingMissingCostsNoLease() async throws {
        let rig = try Rig()
        rig.media.precise.set(false)
        let one = rig.photo(1, generation: 1)
        try rig.order(one, .confirmed)
        try rig.advanceG(1)
        await rig.start()
        await rig.trigger(.appForeground)
        XCTAssertEqual(rig.lease.acquires.get(), 0)
        XCTAssertEqual(rig.probe.calls.get(), 0)
        XCTAssertFalse(try rig.store.scanState().dirty)
    }

    // MARK: 执行租约

    /// 后台时间到期（onLeaseExpired）：停循环、在飞的保持传输中、等待中（EXECUTION_BLOCKED）、受阻原因记「到期」。
    func testAnExpiredLeaseStopsTheLoopAndWaits() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        await rig.start()
        rig.delivery.hold.set(true)
        await rig.engine.trigger(.mediaChange)
        await eventually("delivery started") { rig.delivery.requests.get().count == 1 }
        rig.lease.held.set(false) // 系统收回了执行时间
        await rig.engine.onLeaseExpired()
        XCTAssertEqual(try rig.state(1), .transferring)
        XCTAssertEqual(try rig.current(1)?.attempts, 0)
        XCTAssertEqual(rig.fakeControl!.wait, .executionBlocked)
        XCTAssertEqual(rig.fakeControl!.block, .expired)
        XCTAssertEqual(rig.delivery.cancelled.get().count, 1)
        XCTAssertEqual(rig.scheduler.unreachableProbes.get(), 1)
    }

    /// C-07：每张开始前重检租约——在两张之间租约被收回，不开始下一张。
    func testTheLeaseIsRecheckedBeforeEveryItem() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        rig.delivery.onStart.set { _ in rig.lease.held.set(false) }
        await rig.start()
        await rig.trigger()
        XCTAssertEqual(rig.delivery.deliveredIds, [1])
        XCTAssertEqual(try rig.state(1), .confirmed)
        XCTAssertNil(try rig.current(2))
        XCTAssertEqual(rig.fakeControl!.wait, .executionBlocked)
    }

    // MARK: 重启类（C-02 / C-16，真实 FlowControlStore）

    /// C-02：已暂停 → 杀进程重启（新引擎、新 store 实例，同一个目录）→ 仍暂停；触发只记意图，不计数之外的任何事。
    func testPauseSurvivesARestartAndTriggersDoNothing() async throws {
        let dir = TempDir()
        let control = FlowControlStore(directory: dir.url)
        let rig = try Rig(control: control, directory: dir)
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        await rig.start()
        rig.delivery.hold.set(true)
        await rig.engine.trigger(.mediaChange)
        await eventually("delivery started") { rig.delivery.requests.get().count == 1 }
        await rig.engine.pause()
        rig.delivery.release()

        let rebooted = try Rig(control: FlowControlStore(directory: dir.url), directory: dir)
        rebooted.media.put(rig.media.photos[0])
        rebooted.media.put(rig.media.photos[1])
        await rebooted.start()
        for reason in [TriggerReason.processStart, .appForeground, .networkChange, .periodic] { await rebooted.trigger(reason) }
        let view = await rebooted.engine.view
        XCTAssertEqual(view.state, .paused)
        XCTAssertEqual(view.pending, 2)
        XCTAssertEqual(rebooted.lease.acquires.get(), 0)
        XCTAssertEqual(rebooted.probe.calls.get(), 0)
        XCTAssertEqual(rebooted.importer.imported.get(), [])
        XCTAssertEqual(try rebooted.state(1), .transferring, "中断的那张跨重启仍是传输中")
    }

    /// C-16：等待原因跨重启还在，界面显示同一原因。
    func testTheWaitReasonSurvivesARestart() async throws {
        let dir = TempDir()
        let rig = try Rig(control: FlowControlStore(directory: dir.url), directory: dir)
        rig.photo(1, generation: 1)
        rig.conditions.set(Conditions(wifiOnly: true, onUnmetered: false))
        await rig.start()
        await rig.trigger()
        let rebooted = try Rig(control: FlowControlStore(directory: dir.url), directory: dir)
        let view = await rebooted.engine.view
        XCTAssertEqual(view.state, .waiting)
        XCTAssertEqual(view.waitReason, .wifi)
    }

    // MARK: 唤醒

    /// 每种等待原因登记的唤醒：要用户动手的不登记；Wi‑Fi / 电量登记约束唤醒；其余走探测梯。
    func testEveryWaitReasonRegistersTheRightWake() {
        for reason in WaitReason.allCases {
            switch wakePlanOf(reason) {
            // 手机上的 P-Pass 太旧只能等用户更新；来源不可用要用户回到 App 重新授权。
            case .awaitsUser: XCTAssertTrue([.notPaired, .disabled, .phoneOutdated, .sourceUnavailable].contains(reason), "\(reason)")
            case let .whenConditionsMet(r): XCTAssertEqual(r, reason); XCTAssertTrue([.wifi, .battery].contains(reason))
            case .retryProbes: XCTAssertFalse([.notPaired, .disabled, .wifi, .battery, .phoneOutdated].contains(reason))
            }
        }
    }

    /// 一次故障只排一组探测，成功一张后清标记并撤剩余探测。
    func testOneOutageSchedulesOneLadderAndASuccessResetsIt() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.probe.result.set(.unreachable)
        await rig.start()
        await rig.trigger()
        await rig.trigger(.unreachableProbe)
        await rig.trigger(.unreachableProbe)
        XCTAssertEqual(rig.scheduler.unreachableProbes.get(), 1)
        rig.probe.result.set(.reachable(advertisedPairingId: "e1", health: nil, capabilities: []))
        await rig.trigger(.unreachableProbe)
        XCTAssertEqual(try rig.state(1), .confirmed)
        XCTAssertEqual(rig.scheduler.probesCancelled.get(), 1)
        XCTAssertFalse(rig.fakeControl!.ladderSpent)
        rig.photo(2, generation: 2)
        rig.probe.result.set(.unreachable)
        await rig.trigger()
        XCTAssertEqual(rig.scheduler.unreachableProbes.get(), 2, "新的一次故障")
    }

    /// C-04：仅 Wi‑Fi 却在蜂窝上 → 不申请租约、等待中、登记带约束的唤醒。
    func testWifiOnlyOnCellularWaitsWithAConstraintWake() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.conditions.set(Conditions(wifiOnly: true, onUnmetered: false))
        await rig.start()
        await rig.trigger(.foregroundMediaChange)
        XCTAssertEqual(rig.lease.acquires.get(), 0)
        XCTAssertEqual(rig.scheduler.constraintWakes.get(), [.wifi])
        let view = await rig.engine.view
        XCTAssertEqual(view.waitReason, .wifi)
    }

    /// 网络变化时仅 Wi‑Fi 已不满足 → 停掉在跑的循环（在飞的保持传输中）。
    func testANetworkChangeToCellularStopsTheRunningLoop() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.conditions.set(Conditions(wifiOnly: true))
        await rig.start()
        rig.delivery.hold.set(true)
        await rig.engine.trigger(.mediaChange)
        await eventually("delivery started") { rig.delivery.requests.get().count == 1 }
        rig.conditions.set(Conditions(wifiOnly: true, onUnmetered: false))
        await rig.engine.onNetworkChanged()
        XCTAssertEqual(try rig.state(1), .transferring)
        XCTAssertEqual(rig.fakeControl!.wait, .wifi)
        XCTAssertEqual(rig.scheduler.constraintWakes.get(), [.wifi])
    }

    /// 空闲时网络变化触发一轮补跑待办。
    func testANetworkChangeWhileIdleTriggersARound() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        await rig.start()
        await rig.engine.onNetworkChanged()
        await rig.engine.awaitIdle()
        XCTAssertEqual(rig.delivery.deliveredIds, [1])
        XCTAssertEqual(try rig.state(1), .confirmed)
    }

    /// 仅 Wi‑Fi 停轮后，网络换回 Wi‑Fi：条件满足，onNetworkChanged 把循环叫醒、续传同一张。
    func testComingBackToWifiAfterAWifiStopResumesTheSameItem() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.conditions.set(Conditions(wifiOnly: true))
        await rig.start()
        rig.delivery.hold.set(true)
        await rig.engine.trigger(.mediaChange)
        await eventually("delivery started") { rig.delivery.requests.get().count == 1 }
        rig.conditions.set(Conditions(wifiOnly: true, onUnmetered: false))
        await rig.engine.onNetworkChanged()
        XCTAssertEqual(rig.fakeControl!.wait, .wifi)
        rig.delivery.hold.set(false)
        rig.conditions.set(Conditions(wifiOnly: true))
        await rig.engine.onNetworkChanged()
        await rig.engine.awaitIdle()
        XCTAssertEqual(try rig.state(1), .confirmed)
        XCTAssertEqual(try rig.current(1)?.attempts, 0, "停轮不算失败")
    }

    /// 断网后网络回来：order 仍可续传，onNetworkChanged 触发的一轮把它传完。
    func testTheItemStoppedByNetworkLossResumesWhenTheNetworkReturns() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        await rig.start()
        rig.delivery.hold.set(true)
        await rig.engine.trigger(.mediaChange)
        await eventually("delivery started") { rig.delivery.requests.get().count == 1 }
        await rig.engine.onNetworkLost()
        XCTAssertEqual(try rig.state(1), .transferring)
        rig.delivery.hold.set(false)
        await rig.engine.onNetworkChanged()
        await rig.engine.awaitIdle()
        XCTAssertEqual(try rig.state(1), .confirmed)
        XCTAssertEqual(try rig.current(1)?.attempts, 0)
    }

    /// 没有在跑的循环时断网：什么都不做。
    func testLosingTheNetworkWhileIdleIsANoOp() async throws {
        let rig = try Rig()
        await rig.start()
        await rig.engine.onNetworkLost()
        XCTAssertNil(rig.fakeControl!.wait)
        XCTAssertEqual(rig.scheduler.unreachableProbes.get(), 0)
    }

    /// 前台心跳只在「桌面不可达」或「探测本身报不健康」的等待里叫醒循环；iCloud 原图的等待不叫醒。
    func testTheForegroundHeartbeatWakesOnlyDesktopWaits() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.probe.result.set(.unreachable)
        await rig.start()
        await rig.trigger()
        rig.probe.result.set(.reachable(advertisedPairingId: "e1", health: nil, capabilities: []))
        await rig.engine.onDesktopReachable()
        await rig.engine.awaitIdle()
        XCTAssertEqual(try rig.state(1), .confirmed)

        rig.photo(2, generation: 2)
        rig.importer.iCloudOffline.set([mid(2)])
        await rig.trigger()
        let probes = rig.probe.calls.get()
        await rig.engine.onDesktopReachable()
        await rig.engine.awaitIdle()
        XCTAssertEqual(rig.probe.calls.get(), probes, "iCloud 等的是互联网，不是桌面")
    }

    // MARK: AUDIT-07：轮的身份

    /// 进程被杀留下的未闭合轮：启动时补终态（不带计数）；新一轮的逐张事实都挂同一个 round_id，终态在后；暂停决策挂被打断的那一轮。
    func testRoundIdentityIsDurableAndEveryItemFactCarriesIt() async throws {
        let rig = try Rig(openRound: "killed-round")
        rig.photo(1, generation: 1)
        await rig.start()
        XCTAssertNil(try rig.store.openRoundId())
        var outbox = try rig.store.pendingAuditAfter(0, limit: 50).map(\.record)
        XCTAssertEqual(outbox.map(\.kind), [AuditKinds.roundFinished])
        XCTAssertEqual(outbox[0].roundId, "killed-round")
        XCTAssertEqual(outbox[0].payload, [:])

        await rig.trigger()
        outbox = try rig.store.pendingAuditAfter(0, limit: 50).map(\.record)
        XCTAssertEqual(outbox.map(\.kind), [AuditKinds.roundFinished, AuditKinds.itemConfirmed, AuditKinds.roundFinished])
        let roundId = try XCTUnwrap(outbox[1].roundId)
        XCTAssertEqual(outbox[2].roundId, roundId)
        XCTAssertEqual(outbox[2].payload, ["confirmed": "1"])
        XCTAssertEqual(outbox[1].payload["itemRef"], "media:\(mid(1))")
        XCTAssertEqual(outbox[1].payload["receiptRef"], "receipt-\(try rig.current(1)!.id)")

        rig.photo(2, generation: 2)
        rig.delivery.hold.set(true)
        await rig.engine.trigger(.mediaChange)
        await eventually("delivery started") { rig.delivery.requests.get().count == 2 }
        let interrupted = try XCTUnwrap(rig.store.openRoundId())
        await rig.engine.pause()
        outbox = try rig.store.pendingAuditAfter(0, limit: 50).map(\.record)
        let pause = try XCTUnwrap(outbox.last)
        XCTAssertEqual(pause.kind, AuditKinds.roundControlled)
        XCTAssertEqual(pause.payload, ["action": "pause"])
        XCTAssertEqual(pause.roundId, interrupted)
        XCTAssertFalse(outbox.contains { $0.kind == AuditKinds.roundFinished && $0.roundId == interrupted }, "一张都没结掉的轮不发终态")
    }

    // MARK: 原图还在吗

    /// 完整相册权限下，已确认照片的原图被删 → 打 source_missing（不改状态、不动 updated_at）；恢复 → 清掉。部分授权 → 整步跳过。
    func testSourcePresenceIsReconciledOnlyWithFullAccess() async throws {
        let rig = try Rig()
        let one = rig.photo(1, generation: 1)
        let two = rig.photo(2, generation: 2)
        let o1 = try rig.order(one, .confirmed)
        try rig.order(two, .confirmed)
        try rig.advanceG(2)
        await rig.start()
        rig.media.remove(1)

        rig.media.absenceTrusted.set(false)
        await rig.trigger(.appForeground)
        XCTAssertEqual(try rig.store.get(o1.id)?.sourceMissing, false, "部分授权：看不见 ≠ 被删")

        rig.media.absenceTrusted.set(true)
        rig.media.existingIdsUnreadable = true
        await rig.trigger(.appForeground)
        XCTAssertEqual(try rig.store.get(o1.id)?.sourceMissing, false, "读不出来：什么都不写")

        rig.media.existingIdsUnreadable = false
        await rig.trigger(.appForeground)
        let marked = try XCTUnwrap(rig.store.get(o1.id))
        XCTAssertTrue(marked.sourceMissing)
        XCTAssertEqual(marked.state, .confirmed, "已确认不可否定")
        XCTAssertEqual(marked.updatedAtMs, o1.updatedAtMs)

        rig.media.put(one)
        await rig.trigger(.appForeground)
        XCTAssertEqual(try rig.store.get(o1.id)?.sourceMissing, false)
    }

    /// 目录-only：相册权限与目录缺席无关；旧 ID 消失覆盖删除与改名，恢复同一路径后清标。
    /// 反证：恢复 FlowEngine 的全局相册 full 门控，第一项断言回红。
    func testFolderAbsenceIsReconciledWithoutFullPhotoAccess() async throws {
        let folderMedia = FakeMedia()
        let folder = FakeFolderSource("s1", media: folderMedia)
        let item = FakePhoto(n: 1, modified: 101, size: 11, content: "folder", generation: 1, bucket: "B7", idOverride: "folder:s1:item")
        folderMedia.put(item)
        let rig = try Rig(source: { photo in CompositeMediaSource(library: photo, others: [folder]) })
        let order = try rig.order(item, .confirmed)
        try rig.advanceG(1)
        await rig.start()
        folderMedia.remove(1)
        rig.media.absenceTrusted.set(false)

        await rig.trigger(.appForeground)
        let marked = try XCTUnwrap(rig.store.get(order.id))
        XCTAssertTrue(marked.sourceMissing, "目录完整枚举已证实旧 ID 消失，不能被相册权限门控")
        XCTAssertEqual(marked.state, .confirmed)
        XCTAssertEqual(marked.updatedAtMs, order.updatedAtMs)
        XCTAssertEqual(rig.delivery.requests.get().count, 0, "源缺失不重传、不删除桌面已确认副本")

        folderMedia.put(item)
        await rig.trigger(.appForeground)
        XCTAssertEqual(try rig.store.get(order.id)?.sourceMissing, false)
    }

    /// 混合来源：PhotoKit 不可信时不写 Folder 的部分结果，全部可信后才打标。
    func testMixedSourcePresenceDoesNotWritePartialFolderResult() async throws {
        let folderMedia = FakeMedia()
        let folder = FakeFolderSource("s1", media: folderMedia)
        let item = FakePhoto(n: 1, modified: 101, size: 11, content: "folder", generation: 1, bucket: "B7", idOverride: "folder:s1:item")
        folderMedia.put(item)
        let rig = try Rig(source: { photo in CompositeMediaSource(library: photo, others: [folder]) })
        let photo = rig.photo(2, generation: 2)
        let folderOrder = try rig.order(item, .confirmed)
        let photoOrder = try rig.order(photo, .confirmed)
        try rig.advanceG(2)
        await rig.start()
        folderMedia.remove(1)
        rig.media.remove(2)
        rig.media.absenceTrusted.set(false)

        await rig.trigger(.appForeground)
        XCTAssertEqual(try rig.store.get(folderOrder.id)?.sourceMissing, false)
        XCTAssertEqual(try rig.store.get(photoOrder.id)?.sourceMissing, false)

        rig.media.absenceTrusted.set(true)
        await rig.trigger(.appForeground)
        XCTAssertEqual(try rig.store.get(folderOrder.id)?.sourceMissing, true)
        XCTAssertEqual(try rig.store.get(photoOrder.id)?.sourceMissing, true)
    }

    /// 目录枚举不可信且桌面缺失时，既不标源缺失也不记 UNRECOVERABLE 或补传。
    func testUnreadableFolderCannotMarkSourceMissingOrUnrecoverable() async throws {
        let folderMedia = FakeMedia()
        let folder = FakeFolderSource("s1", media: folderMedia)
        let item = FakePhoto(n: 1, modified: 101, size: 11, content: "folder", generation: 1, bucket: "B7", idOverride: "folder:s1:item")
        folderMedia.put(item)
        let rig = try Rig(source: { photo in CompositeMediaSource(library: photo, others: [folder]) })
        let order = try rig.order(item, .confirmed)
        try rig.advanceG(1)
        await rig.start()
        folderMedia.remove(1)
        folderMedia.absenceTrusted.set(false)
        rig.presence.missingOnDesktop.set([item.hash])

        await rig.trigger(.periodic)
        await rig.trigger(.periodic)
        let current = try XCTUnwrap(rig.store.get(order.id))
        XCTAssertFalse(current.sourceMissing)
        XCTAssertEqual(current.state, .confirmed)
        XCTAssertEqual(current.updatedAtMs, order.updatedAtMs)
        XCTAssertEqual(try rig.store.currentForMedia(item.mediaId)?.id, order.id, "同媒体仍指向原订单，不得新增 REUPLOAD 订单")
        XCTAssertEqual(rig.delivery.requests.get().count, 0)
        let audits = try rig.store.pendingAuditAfter(0, limit: 50).map(\.record)
        XCTAssertEqual(audits.filter { $0.payload["disposition"] == "UNRECOVERABLE" }.count, 0)
        XCTAssertEqual(audits.filter { $0.payload["disposition"] == "REUPLOAD" }.count, 0)
    }

    /// O-11：桌面缺、原图也没了 → 原行保持已确认，只记一次 UNRECOVERABLE 审计，不补传。
    func testADesktopMissingPhotoWhoseOriginalIsGoneIsRecordedOnceAndNotReuploaded() async throws {
        let rig = try Rig()
        let p = rig.photo(1, generation: 1)
        let o = try rig.order(p, .confirmed)
        try rig.advanceG(1)
        await rig.start()
        rig.media.remove(1)
        rig.presence.missingOnDesktop.set([p.hash])
        await rig.trigger(.periodic) // 这一轮先打 source_missing，再问桌面
        await rig.trigger(.periodic)
        XCTAssertEqual(try rig.current(1)?.id, o.id)
        XCTAssertEqual(try rig.current(1)?.state, .confirmed)
        XCTAssertEqual(rig.delivery.requests.get().count, 0)
        let unrecoverable = try rig.store.pendingAuditAfter(0, limit: 50).map(\.record).filter { $0.payload["disposition"] == "UNRECOVERABLE" }
        XCTAssertEqual(unrecoverable.count, 1)
    }

    /// 桌面宣布了新的配对代号（同一台桌面重新配对）：交给上层持久化。
    func testAnAdvertisedPairingIdIsHandedUp() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.probe.result.set(.reachable(advertisedPairingId: "e2", health: nil, capabilities: []))
        await rig.start()
        await rig.trigger()
        XCTAssertEqual(rig.advertised.get(), ["e2"])
    }

    /// 媒体 id 按 UTF-8 字节序归并和判等（预组合与分解重音字视为不同照片）。
    func testMediaIdsAreComparedByBytesNotByUnicodeEquivalence() async throws {
        let rig = try Rig()
        let composed = FakePhoto(n: 1, modified: 1, size: 1, content: "composed", generation: 1, idOverride: "\u{00E9}")
        let decomposed = FakePhoto(n: 2, modified: 1, size: 1, content: "decomposed", generation: 2, idOverride: "e\u{0301}")
        XCTAssertTrue(composed.mediaId == decomposed.mediaId, "前提：Swift 认为两个 id 相等")
        XCTAssertEqual(composed.sourceVersion, decomposed.sourceVersion)
        rig.media.put(composed)
        rig.media.put(decomposed)
        try rig.order(composed, .confirmed)
        try rig.store.markScanDirty()
        rig.fakeControl!.pausedFlag = true
        await rig.start()
        let pending = await rig.pending()
        XCTAssertEqual(pending, 1, "只有分解写法那张是待办")
        rig.fakeControl!.pausedFlag = false
        await rig.trigger()
        XCTAssertEqual(rig.delivery.requests.get().map(\.contentHash), ["blake3:decomposed"])
        XCTAssertEqual(try rig.store.currentOrders().collect().filter { $0.state == .confirmed }.count, 2)
    }

    private struct PickedNoopPayload: PickedPayload {}

    /// 权限门禁（writeAllowed=false）拦截自动与手选触发、保留用户 paused 偏好、拒收 resume，且恢复可写后能回调真实手选落库数。
    func testEntitlementReadOnlySuspendsTriggersPreservingPrefsAndReportsPickedDelivery() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        let writeAllowed = Locked(false)
        let pickedCallbacks = Locked<[Bool]>([])
        let engine = FlowEngine(
            store: rig.store,
            media: rig.source,
            importer: rig.importer,
            delivery: rig.delivery,
            probe: rig.probe,
            presence: rig.presence,
            lease: rig.lease,
            scheduler: rig.scheduler,
            control: rig.control,
            conditions: { rig.conditions.get() },
            inScope: { rig.media.isInScope($0) },
            pairingId: { rig.pairingId.get() },
            logger: rig.logger,
            clock: rig.clock.function,
            monotonic: { 0 },
            afterCycle: {},
            onPairingIdAdvertised: { _ in },
            picked: rig.picked,
            isForeground: { true },
            autoRuleEnabled: { rig.autoRule.get() },
            writeAllowed: { writeAllowed.get() },
            onPickedConfirmed: { newlyTransferred in
                pickedCallbacks.update { $0.append(newlyTransferred) }
            }
        )
        await engine.start()

        // 1. 只读状态下触发自动/恢复均被拦截，且用户原有 paused=false 偏好不被覆写
        let triggered = await engine.trigger(.appForeground)
        XCTAssertFalse(triggered)
        XCTAssertEqual(rig.delivery.requests.get().count, 0)
        XCTAssertFalse(rig.control.paused(), "只读暂停绝不改写用户的暂停开关偏好")

        rig.fakeControl!.pausedFlag = true
        let resumedBlocked = await engine.resume()
        XCTAssertFalse(resumedBlocked)
        XCTAssertTrue(rig.control.paused(), "只读期间拒绝 resume，保留已有 paused 状态")

        // 2. 恢复可写状态并解锁后，原有队列与手选正常恢复并准确回调 newlyTransferred=true
        rig.fakeControl!.pausedFlag = false
        writeAllowed.set(true)
        rig.picked.addBatch([(fileName: "picked-live.jpg", mimeType: "image/jpeg", payload: PickedNoopPayload())])
        let triggeredAfterUnlock = await engine.trigger(.pickedAdded)
        XCTAssertTrue(triggeredAfterUnlock)
        await engine.awaitIdle()
        XCTAssertEqual(pickedCallbacks.get(), [true])
        XCTAssertEqual(rig.delivery.requests.get().count, 1)
    }

    private final class LockedAsyncGate: @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        private var released = false
        private var enterWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func enterAndWait() async {
            let shouldWait: Bool = lock.withLock {
                entered = true
                let waiters = enterWaiters
                enterWaiters.removeAll()
                waiters.forEach { $0.resume() }
                return !released
            }
            guard shouldWait else { return }
            await withCheckedContinuation { cont in
                let resumeNow: Bool = lock.withLock {
                    if released { return true }
                    releaseWaiters.append(cont)
                    return false
                }
                if resumeNow { cont.resume() }
            }
        }

        func waitUntilEntered() async {
            let alreadyEntered: Bool = lock.withLock { entered }
            if alreadyEntered { return }
            await withCheckedContinuation { cont in
                let resumeNow: Bool = lock.withLock {
                    if entered { return true }
                    enterWaiters.append(cont)
                    return false
                }
                if resumeNow { cont.resume() }
            }
        }

        func release() {
            let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
                released = true
                let w = releaseWaiters
                releaseWaiters.removeAll()
                return w
            }
            waiters.forEach { $0.resume() }
        }
    }

    /// CodeRabbit #3（PRRT_kwDOTiNAK87Cg2jQ）：只读暂停绝不把 `background-wakes.json` 中的真实 `hasBacklog` 篡改为 `false`；
    /// 自动规则关闭时解锁/宽限恢复可写后，无需重算待办即可按原有积压重新提交夜间长任务。
    func testSuspendForReadOnlyEntitlementPreservesPersistedBacklogForNightlyResumeWhenAutoRuleOff() async throws {
        let dir = TempDir()
        let rig = try Rig(directory: dir)
        rig.photo(1, generation: 1)

        let submitter = RecordingSubmitter()
        let allowed = Locked(true)
        let scheduler = PlannedWakeScheduler(
            directory: dir.url,
            submitter: submitter,
            logger: rig.logger,
            isPaired: { true },
            allowsScheduling: { allowed.get() }
        )

        let engine = FlowEngine(
            store: rig.store,
            media: rig.source,
            importer: rig.importer,
            delivery: rig.delivery,
            probe: rig.probe,
            presence: rig.presence,
            lease: rig.lease,
            scheduler: scheduler,
            control: rig.control,
            conditions: { rig.conditions.get() },
            inScope: { rig.media.isInScope($0) },
            pairingId: { rig.pairingId.get() },
            logger: rig.logger,
            clock: rig.clock.function,
            monotonic: { 0 },
            afterCycle: {},
            onPairingIdAdvertised: { _ in },
            picked: rig.picked,
            isForeground: { true },
            autoRuleEnabled: { false },
            writeAllowed: { allowed.get() }
        )
        await engine.start()

        XCTAssertTrue(scheduler.plan.hasBacklog, "存在未传输照片且未暂停时 hasBacklog 应为 true")
        XCTAssertTrue(submitter.submitted.get().contains { $0.identifier == BackgroundWakePlanner.nightlyIdentifier })

        allowed.set(false)
        await engine.suspendForReadOnlyEntitlement()
        scheduler.cancelPendingRequests()

        XCTAssertTrue(scheduler.plan.hasBacklog, "权益到期绝不改写 background-wakes.json 的真实 hasBacklog")

        submitter.submitted.set([])
        allowed.set(true)
        scheduler.ensureScheduled()
        XCTAssertTrue(
            submitter.submitted.get().contains { $0.identifier == BackgroundWakePlanner.nightlyIdentifier },
            "自动规则关闭时恢复可写，应直接按保留的 hasBacklog 续挂夜间长任务"
        )
    }

    /// CodeRabbit #4（PRRT_kwDOTiNAK87Cg2jV）：在 `suspendForReadOnlyEntitlement()` join 旧循环期间，
    /// 若用户激活宽限恢复可写并投入 `.appForeground`（因 `cycleActive == true` 先入 `pendingTriggers`），
    /// join 完成后必须立即启动新循环消费触发，绝不卡在空闲态。
    func testSuspendForReadOnlyEntitlementResumesPendingTriggerArrivedDuringCycleJoin() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        let writeAllowed = Locked(true)
        let afterCycleGate = LockedAsyncGate()
        let cycleCount = Locked(0)

        let engine = FlowEngine(
            store: rig.store,
            media: rig.source,
            importer: rig.importer,
            delivery: rig.delivery,
            probe: rig.probe,
            presence: rig.presence,
            lease: rig.lease,
            scheduler: rig.scheduler,
            control: rig.control,
            conditions: { rig.conditions.get() },
            inScope: { rig.media.isInScope($0) },
            pairingId: { rig.pairingId.get() },
            logger: rig.logger,
            clock: rig.clock.function,
            monotonic: { 0 },
            afterCycle: {
                let round = cycleCount.update { $0 += 1; return $0 }
                if round == 1 {
                    await afterCycleGate.enterAndWait()
                }
            },
            onPairingIdAdvertised: { _ in },
            picked: rig.picked,
            isForeground: { true },
            autoRuleEnabled: { rig.autoRule.get() },
            writeAllowed: { writeAllowed.get() }
        )
        await engine.start()

        // 阻塞第 1 轮传完主图后的 afterCycle，确保 suspendTask 调用 cancelAndJoinCycle() 且 cycleActive 仍为 true。
        rig.delivery.hold.set(true)
        let startedRound1 = await engine.trigger(.appForeground)
        XCTAssertTrue(startedRound1)
        await eventually("cycle 1 delivery started") { rig.delivery.requests.get().count == 1 }

        // 先放行第 1 轮在飞交付还是先 suspend？让第 1 轮进入 afterCycle 再由 suspendTask join。
        // 注意第 1 轮 delivery 在取消时会保持 transferring 并直接进入 afterCycleGate。
        writeAllowed.set(false)
        let suspendTask = Task { await engine.suspendForReadOnlyEntitlement() }
        await afterCycleGate.waitUntilEntered()

        // 此时旧循环已收到 cancel 且正在 afterCycle 阻塞等待 join，期间用户开启 7 天宽限并触发 .appForeground：
        // 因为旧循环 cycleActive 仍为 true，trigger 返回 false 并合并进 pendingTriggers。
        rig.delivery.hold.set(false)
        writeAllowed.set(true)
        let startedImmediately = await engine.trigger(.appForeground)
        XCTAssertFalse(startedImmediately, "旧循环未退出前新触发应先合并进 pendingTriggers")

        afterCycleGate.release()
        await suspendTask.value
        await engine.awaitIdle()

        XCTAssertGreaterThanOrEqual(cycleCount.get(), 2, "join 结束后检测到已恢复可写与 pendingTriggers，必须重启新循环消费")
        XCTAssertEqual(try rig.state(1), .confirmed, "新循环必须把照片真正传完确认")
    }

    // MARK: #2553：前后台分清的切网放行 & 切网打断挂在旧连接上的探活

    /// 前台（或持有持续后台窗口）收到 onNetworkChanged() 时，即使后台自动备份关闭或低电量，只要满足仅 Wi-Fi 就必须放行续传；
    /// 同时仅 Wi-Fi 条件依然强制生效；纯后台（非前台且无持续后台窗口）仍严格拦截后台关闭与低电量。
    func test2553NetworkChangeRespectsForegroundVsBackgroundConditions() async throws {
        // 1. 前台 + autoBackupEnabled=false + batteryLow=true + onUnmetered=true → 放行
        do {
            let rig = try Rig(#function + "_fg_allowed")
            rig.photo(1, generation: 1)
            rig.foreground.set(true)
            rig.conditions.set(Conditions(paired: true, autoBackupEnabled: false, wifiOnly: true, onUnmetered: true, batteryLow: true))
            await rig.start()
            await rig.engine.onNetworkChanged()
            await rig.engine.awaitIdle()
            XCTAssertEqual(try rig.state(1), .confirmed, "前台切网恢复必须忽略后台开关与低电量限制")
            XCTAssertNil(rig.fakeControl!.wait)
        }

        // 2. 前台 + wifiOnly=true + onUnmetered=false → 依然受仅 Wi-Fi 拦截
        do {
            let rig = try Rig(#function + "_fg_wifi_blocked")
            rig.photo(1, generation: 1)
            rig.foreground.set(true)
            rig.conditions.set(Conditions(paired: true, autoBackupEnabled: false, wifiOnly: true, onUnmetered: false, batteryLow: true))
            await rig.start()
            await rig.engine.onNetworkChanged()
            await rig.engine.awaitIdle()
            XCTAssertEqual(rig.fakeControl!.wait, .wifi, "前台切网仍须遵守仅 Wi-Fi")
            XCTAssertEqual(rig.delivery.requests.get().count, 0)
        }

        // 3. 后台但持有持续后台窗口（allowsPickedInBackground == true）→ 同样按人在场放行
        do {
            let rig = try Rig(#function + "_continued_bg_allowed")
            rig.photo(1, generation: 1)
            rig.foreground.set(false)
            rig.lease.allowsPickedInBackgroundFlag.set(true)
            rig.conditions.set(Conditions(paired: true, autoBackupEnabled: false, wifiOnly: true, onUnmetered: true, batteryLow: true))
            await rig.start()
            await rig.engine.onNetworkChanged()
            await rig.engine.awaitIdle()
            XCTAssertEqual(try rig.state(1), .confirmed, "持续后台窗口内切网恢复应按人在场放行")
        }

        // 4. 纯后台 + autoBackupEnabled=false → 必须拦截（.disabled）
        do {
            let rig = try Rig(#function + "_pure_bg_disabled")
            rig.photo(1, generation: 1)
            rig.foreground.set(false)
            rig.lease.allowsPickedInBackgroundFlag.set(false)
            rig.conditions.set(Conditions(paired: true, autoBackupEnabled: false, wifiOnly: true, onUnmetered: true, batteryLow: false))
            await rig.start()
            await rig.engine.onNetworkChanged()
            await rig.engine.awaitIdle()
            XCTAssertEqual(rig.fakeControl!.wait, .disabled, "纯后台切网必须继续遵守 autoBackupEnabled")
            XCTAssertEqual(rig.delivery.requests.get().count, 0)
        }

        // 5. 纯后台 + batteryLow=true → 必须拦截（.battery）
        do {
            let rig = try Rig(#function + "_pure_bg_battery")
            rig.photo(1, generation: 1)
            rig.foreground.set(false)
            rig.lease.allowsPickedInBackgroundFlag.set(false)
            rig.conditions.set(Conditions(paired: true, autoBackupEnabled: true, wifiOnly: true, onUnmetered: true, batteryLow: true))
            await rig.start()
            await rig.engine.onNetworkChanged()
            await rig.engine.awaitIdle()
            XCTAssertEqual(rig.fakeControl!.wait, .battery, "纯后台切网必须继续遵守低电量拦截")
            XCTAssertEqual(rig.delivery.requests.get().count, 0)
        }
    }

    /// 阻塞在 20 秒 ControlPlaneProbe.probe() 旧死连接上时，onNetworkChanged() 立即打断旧探活并用新网络重探成功，
    /// 不等待 20s 超时、不误置 paused、不计失败次数，也不打断已经进入传输循环的在飞传输。
    func test2553NetworkChangeCancelsInFlightProbeAndReprobesImmediately() async throws {
        let sleeper = ManualSleeper()
        let desktop = FakeDesktop()
        desktop.helloHang.set(true)
        let probe = ControlPlaneProbe(
            currentPairingId: { "e1" },
            desktop: desktop,
            logger: RecordingLogger(),
            pairingLoss: PairingLoss(),
            timeoutMs: 20_000,
            sleep: { try await sleeper.sleep($0) }
        )
        let rig = try Rig(#function, probe: probe)
        rig.photo(1, generation: 1)
        rig.foreground.set(true)
        rig.conditions.set(Conditions(paired: true, autoBackupEnabled: false, wifiOnly: true, onUnmetered: true, batteryLow: false))
        await rig.start()

        await rig.engine.trigger(.userContinue)
        await eventually("旧探活已卡在 20s hello", timeout: 2.0) {
            desktop.helloCalls.get() == 1 && sleeper.pending(ms: 20_000) == 1
        }
        guard desktop.helloCalls.get() == 1 && sleeper.pending(ms: 20_000) == 1 else {
            desktop.releaseHello()
            sleeper.advance(20_000)
            return
        }

        // 新网络已通：后续 hello 立即成功；此时绝不拨动 20s 虚拟时钟，直接切网触发 onNetworkChanged()。
        desktop.helloHang.set(false)
        defer {
            desktop.releaseHello()
            sleeper.advance(20_000)
        }
        await rig.engine.onNetworkChanged()
        await eventually("旧 20s 探活必须被打断并立刻用新网络重探第 2 次", timeout: 2.0) {
            desktop.helloCalls.get() == 2 && sleeper.pending(ms: 20_000) == 0
        }
        guard desktop.helloCalls.get() == 2 && sleeper.pending(ms: 20_000) == 0 else {
            return
        }
        await eventually("新网络重探后引擎回到空闲", timeout: 2.0) {
            await rig.engine.view.state != .running
        }
        guard await rig.engine.view.state != .running else {
            return
        }
        await rig.engine.awaitIdle()

        XCTAssertEqual(desktop.helloCalls.get(), 2, "旧 20s 探活必须被打断并立刻用新网络重探第 2 次")
        XCTAssertEqual(sleeper.pending(ms: 20_000), 0, "旧探活的 20s 超时等待不得泄漏")
        XCTAssertEqual(try rig.state(1), .confirmed, "新探活成功后立即完成传输")
        XCTAssertEqual(try rig.current(1)?.attempts, 0, "打断探活绝不计单张失败次数")
        XCTAssertFalse(rig.fakeControl!.pausedFlag, "打断探活绝不误置 paused")
        XCTAssertNil(rig.fakeControl!.wait, "恢复成功后不滞留等待态")
        XCTAssertEqual(rig.scheduler.unreachableProbes.get(), 0, "被打断的旧探活不得误消费退避探测梯")
    }

    /// 一旦离开 probe 阶段进入传输循环，wifi 仍满足时的 onNetworkChanged() 不得取消在飞传输。
    func test2553NetworkChangeDuringActiveTransferDoesNotCancelDelivery() async throws {
        let rig = try Rig(#function)
        rig.photo(1, generation: 1)
        rig.conditions.set(Conditions(wifiOnly: true, onUnmetered: true))
        await rig.start()
        rig.delivery.hold.set(true)
        defer { rig.delivery.hold.set(false) }
        await rig.engine.trigger(.appForeground)
        await eventually("已进入传输循环", timeout: 2.0) { rig.delivery.requests.get().count == 1 }
        guard rig.delivery.requests.get().count == 1 else { return }

        await rig.engine.onNetworkChanged()
        XCTAssertTrue(rig.delivery.cancelled.get().isEmpty, "传输阶段切网（仍满足 Wi-Fi）不得取消在飞交付")

        rig.delivery.hold.set(false)
        await eventually("传输完成后引擎回到空闲", timeout: 2.0) { await rig.engine.view.state != .running }
        guard await rig.engine.view.state != .running else { return }
        await rig.engine.awaitIdle()
        XCTAssertEqual(try rig.state(1), .confirmed)
        XCTAssertTrue(rig.delivery.cancelled.get().isEmpty)
    }

    /// #2554：同一轮连续处理多张纯哈希去重（秒回 0 字节进度）照片期间，
    /// 首个 item 进入 fetching 后到整轮收口前，绝不得在项与项之间发出 `(fetching: nil, current: nil)` 闪回 `.preparing`；
    /// 整轮收口进入 `.idle` 后才清空 `fetching` 与 `current`。
    func testContinuousFastHashDedupItemsNeverEmitInterItemPreparingFrame() async throws {
        let rig = try Rig()
        for i in 1...8 {
            rig.photo(i, generation: Int64(i))
        }
        // 纯哈希去重秒回：deliver 直接返回 .confirmed，不发字节进度（模拟桌面已有同哈希文件）
        rig.delivery.script.update { scripts in
            for _ in 1...8 {
                scripts.append { req in
                    .confirmed(CompletionReceipt(
                        queueSequence: req.orderId,
                        receiptId: "dedup-\(req.orderId)",
                        pairingId: req.pairingId,
                        contentHash: req.importHandle.contentHash,
                        leaseToken: req.leaseToken
                    ))
                }
            }
        }

        let observedViews = Locked<[EngineView]>([])
        let engine = FlowEngine(
            store: rig.store,
            media: rig.source,
            importer: rig.importer,
            delivery: rig.delivery,
            probe: rig.probe,
            presence: rig.presence,
            lease: rig.lease,
            scheduler: rig.scheduler,
            control: rig.control,
            conditions: { rig.conditions.get() },
            inScope: { rig.media.isInScope($0) },
            pairingId: { rig.pairingId.get() },
            logger: rig.logger,
            clock: rig.clock.function,
            monotonic: { 0 },
            afterCycle: {},
            onPairingIdAdvertised: { _ in },
            onView: { view in observedViews.update { $0.append(view) } },
            picked: rig.picked,
            isForeground: { true },
            autoRuleEnabled: { rig.autoRule.get() }
        )
        await engine.start()
        _ = await engine.trigger(.appForeground)
        await eventually("all 8 hash-dedup items confirmed", timeout: 3) {
            await engine.view.state == .idle && rig.delivery.requests.get().count == 8
        }
        await engine.awaitIdle()

        let views = observedViews.get()
        let firstItemIndex = try XCTUnwrap(
            views.firstIndex(where: { $0.state == .running && ($0.fetching != nil || $0.current != nil) }),
            "应至少观察到一次携带 fetching 或 current 的 running 帧"
        )
        let lastActiveIndex = try XCTUnwrap(
            views.lastIndex(where: { $0.state == .running && ($0.fetching != nil || $0.current != nil) })
        )
        XCTAssertGreaterThan(lastActiveIndex, firstItemIndex, "多张连续处理应产生多帧活跃进度")

        let interItemBlanks = views[firstItemIndex...lastActiveIndex].filter {
            $0.state == .running && $0.fetching == nil && $0.current == nil
        }
        XCTAssertTrue(interItemBlanks.isEmpty,
                      "项与项之间绝不得出现 (fetching: nil, current: nil) 闪回 .preparing，实际发现 \(interItemBlanks.count) 帧")

        let finalView = await engine.view
        XCTAssertEqual(finalView.state, .idle)
        XCTAssertNil(finalView.fetching)
        XCTAssertNil(finalView.current)
    }
}
