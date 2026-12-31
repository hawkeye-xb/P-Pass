// 手选几张传测试：走统一传输链路但不进 order/范围/对账，仅在前台且不要求照片权限。
import Foundation
import XCTest
@testable import PPassCore

private struct Stub: PickedPayload {}

private struct UnlimitedFileStub: PickedFilePayload {
    let selectionLimit: Int? = nil
    func copy(into directory: URL, fileName: String) async throws -> URL { fatalError() }
}

/// 没有照片权限：照片库这一侧每个读取都抛错。
private struct DeniedMedia: MediaSource {
    struct Denied: Error {}
    func inScope(after: String?, limit: Int) async throws -> [MediaSnapshot] { throw Denied() }
    func changes(after position: DiscoveryPosition, limit: Int) async throws -> [MediaSnapshot] { throw Denied() }
    func currentPosition() async throws -> DiscoveryPosition { throw Denied() }
    func libraryIdentity() async throws -> String? { throw Denied() }
    func lookup(_ mediaId: String) async throws -> MediaDetails? { throw Denied() }
    func existingIds(_ mediaIds: [String]) async throws -> Set<String>? { throw Denied() }
}

/// 单次粘性门闩：open() 早于 wait() 调用时记住已放行状态，后续 wait() 立即返回，不丢失信号。
private final class StickyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    func wait() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.lock()
                if isOpen {
                    lock.unlock()
                    c.resume()
                    return
                }
                if Task.isCancelled {
                    lock.unlock()
                    c.resume(throwing: CancellationError())
                    return
                }
                waiters[id] = c
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let c = waiters.removeValue(forKey: id)
            lock.unlock()
            c?.resume(throwing: CancellationError())
        }
    }

    func open() {
        lock.lock()
        isOpen = true
        let list = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for c in list { c.resume() }
    }
}

final class PickedUploadTests: XCTestCase {
    private func pick(_ rig: Rig, _ names: [String]) {
        rig.picked.addBatch(names.map { (fileName: $0, mimeType: "image/jpeg", payload: Stub()) })
    }

    /// 无照片权限且自动备份关时手选仍传完，不建 order。
    func testPickedTransfersWithoutPhotoAccessAndAutoBackupOff() async throws {
        let rig = try Rig(source: { _ in DeniedMedia() })
        rig.conditions.set(Conditions(autoBackupEnabled: false))
        await rig.start()
        pick(rig, ["a.jpg", "b.jpg"])
        await rig.trigger(.pickedAdded)

        let requests = rig.delivery.requests.get()
        XCTAssertEqual(requests.map(\.source), ["picked", "picked"])
        XCTAssertTrue(requests.allSatisfy { $0.orderId >= PickedQueue.sequenceBase })
        XCTAssertEqual(rig.picked.summary(), PickedBatchSummary(total: 2, delivered: 2, alreadyThere: 0, failed: 0, interrupted: false))
        XCTAssertEqual(try rig.store.currentInStates(OrderState.open).count, 0)
        XCTAssertEqual(rig.importer.released.get(), ["picked-hash-a.jpg", "picked-hash-b.jpg"], "传完放掉导入")
    }

    /// 手选缺少拍摄时间时 captureAtMs 固定为 0，不用当前时间冒充。
    func testPickedRequestCarriesNoCaptureTime() async throws {
        let rig = try Rig(source: { _ in DeniedMedia() })
        rig.conditions.set(Conditions(autoBackupEnabled: false))
        await rig.start()
        pick(rig, ["a.jpg", "b.jpg"])
        await rig.trigger(.pickedAdded)
        XCTAssertEqual(rig.delivery.requests.get().map(\.details.captureAtMs), [0, 0],
                       "手选缺拍摄时间：captureAtMs 必须固定为 0（0=不知道），改成当前时间本例必红")
    }

    /// 手选优先于自动备份：同时有范围内的新照片时，手选先传；自动备份的请求不带 source。
    func testPickedGoesBeforeAutoBackup() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        await rig.start()
        pick(rig, ["a.jpg"])
        await rig.trigger(.appForeground)

        let requests = rig.delivery.requests.get()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.source, "picked")
        XCTAssertNil(requests.last?.source)
    }

    /// 电脑上已有：offer 直接给完成、一个字节没发 → 记「已有」。
    func testZeroBytesSentIsRecordedAsAlreadyThere() async throws {
        let rig = try Rig(source: { _ in DeniedMedia() })
        rig.delivery.reportsBytes.set(false)
        await rig.start()
        pick(rig, ["a.jpg", "b.jpg"])
        await rig.trigger(.pickedAdded)
        let s = try XCTUnwrap(rig.picked.summary())
        XCTAssertEqual(s.alreadyThere, 2)
        XCTAssertEqual(s.delivered, 0)
    }

    /// 读不到（临时文件没了）：这一张记没传成，后面的照常传。
    func testUnreadableOneFailsAndTheRestContinue() async throws {
        let rig = try Rig(source: { _ in DeniedMedia() })
        rig.importer.pickedUnreadable.set(["a.jpg"])
        await rig.start()
        pick(rig, ["a.jpg", "b.jpg"])
        await rig.trigger(.pickedAdded)
        let s = try XCTUnwrap(rig.picked.summary())
        XCTAssertEqual(s.failed, 1)
        XCTAssertEqual(s.delivered, 1)
        XCTAssertEqual(s.open, 0)
    }

    /// 离开 P-Pass 不传；回前台接着传。反证：不看 isForeground ⇒ 后台也传，红。
    func testNothingIsTransferredWhileInBackground() async throws {
        let rig = try Rig(source: { _ in DeniedMedia() })
        rig.foreground.set(false)
        await rig.start()
        pick(rig, ["a.jpg"])
        await rig.trigger(.pickedAdded)
        XCTAssertTrue(rig.delivery.requests.get().isEmpty)
        XCTAssertTrue(rig.picked.hasOpen())

        rig.foreground.set(true)
        await rig.trigger(.appForeground)
        XCTAssertEqual(rig.delivery.requests.get().count, 1)
        XCTAssertEqual(rig.picked.summary()?.delivered, 1)
    }

    /// 在传的这张遇到退后台：打断这一轮（传输端口收到取消），这张留在队列里；回前台续传，不丢、不重复计数。
    func testLeavingTheAppInterruptsTheInFlightPickedAndResumesOnForeground() async throws {
        let rig = try Rig(source: { _ in DeniedMedia() })
        rig.delivery.hold.set(true)
        await rig.start()
        pick(rig, ["a.jpg", "b.jpg"])
        await rig.engine.trigger(.pickedAdded)
        await eventually("first picked in flight") { rig.delivery.requests.get().count == 1 }

        rig.foreground.set(false)
        await rig.engine.onAppBackground()
        XCTAssertEqual(rig.delivery.cancelled.get().count, 1, "在飞的这张被取消")
        XCTAssertEqual(rig.picked.summary()?.delivered, 0)
        XCTAssertTrue(rig.picked.hasOpen())

        rig.delivery.release()
        rig.delivery.hold.set(false)
        rig.foreground.set(true)
        await rig.trigger(.appForeground)
        XCTAssertEqual(rig.picked.summary(), PickedBatchSummary(total: 2, delivered: 2, alreadyThere: 0, failed: 0, interrupted: false))
    }

    /// 路径 A（#2204）：持有持续后台任务窗口（continuedTask == true）时，手选退后台不打断在飞项且继续取队列下一项；
    /// 对照反证：仅持有 30 秒收尾宽限期（finishingTime）或纯后台任务（backgroundTask / nightly / shortTask）时仍严格拦截手选。
    func testContinuedWindowAllowsPickedToFinishInBackgroundWhileGraceAndSilentWindowsStillBlock() async throws {
        let window = ExecutionWindow()
        let rig = try Rig(lease: window, source: { _ in DeniedMedia() })
        window.setAppActive(true)
        rig.foreground.set(true)
        rig.delivery.hold.set(true)
        await rig.start()

        pick(rig, ["clip1.mov", "clip2.mov"])
        await rig.engine.trigger(.pickedAdded)
        await eventually("first picked video in flight") { rig.delivery.requests.get().count == 1 }

        // 持续后台窗口打开后退后台：不打断在飞项，继续把队列里的第二项也传完。
        window.setContinuedTask(true)
        XCTAssertTrue(window.hasContinuedTask)
        XCTAssertTrue(window.allowsPickedInBackground)
        window.setAppActive(false)
        rig.foreground.set(false)
        await rig.engine.onAppBackground()
        XCTAssertEqual(rig.delivery.cancelled.get().count, 0, "持有持续后台窗口时退后台不得打断在飞手选")

        rig.delivery.release()
        await rig.engine.awaitIdle()
        XCTAssertEqual(rig.delivery.requests.get().count, 2, "后台持续窗口内 pickNext 必须放行第二项手选")
        XCTAssertEqual(rig.picked.summary(), PickedBatchSummary(total: 2, delivered: 2, alreadyThere: 0, failed: 0, interrupted: false))
        window.setContinuedTask(false)

        // 对照：普通 30 秒收尾宽限期（finishingTime）与纯后台静默窗口绝不允许后台手选。
        for (name, openWindow, closeWindow) in [
            ("finishingTime", { window.setFinishingTime(true) }, { window.setFinishingTime(false) }),
            ("backgroundTask", { window.setBackgroundTask(true) }, { window.setBackgroundTask(false) }),
            ("nightlyTask", { window.setNightlyTask(true) }, { window.setNightlyTask(false) }),
            ("shortTask", { window.setShortTask(true) }, { window.setShortTask(false) }),
        ] {
            openWindow()
            XCTAssertFalse(window.allowsPickedInBackground, "\(name) 不得放行后台手选")
            pick(rig, ["blocked-\(name).mov"])
            await rig.trigger(.pickedAdded)
            XCTAssertEqual(rig.delivery.requests.get().count, 2, "\(name) 窗口下不得在后台启动手选传输")
            XCTAssertTrue(rig.picked.hasOpen())
            closeWindow()
        }

        // 在飞手选遇到退后台且仅有 30 秒宽限期（无 continuedTask）时，仍须立即打断在飞项。
        window.setAppActive(true)
        rig.foreground.set(true)
        rig.delivery.hold.set(true)
        await rig.engine.trigger(.appForeground)
        await eventually("grace-only picked in flight") { rig.delivery.requests.get().count == 3 }
        window.setFinishingTime(true)
        window.setAppActive(false)
        rig.foreground.set(false)
        await rig.engine.onAppBackground()
        XCTAssertEqual(rig.delivery.cancelled.get().count, 1, "仅 30 秒宽限期退后台仍须打断在飞手选")
        window.setFinishingTime(false)
        rig.delivery.release()
    }

    /// 路径 A（#2204）：手选 iCloud 大视频经真实 FlowEngine.processPicked -> onFetch -> status.fetching -> onView
    /// 推进 ContinuedBackupProgressTracker 的 0...300（iCloud 拉取）与 300...999（QUIC 发送）全链路进度，防锁屏假死。
    func testPickedICloudFetchProgressFlowsThroughEngineToContinuedProgressTracker() async throws {
        let rig = try Rig(source: { _ in DeniedMedia() })
        rig.importer.pickedICloudProgress.set(["icloud-clip.mov": [0.5, 1.0]])
        rig.importer.pickedHoldNames.set(["icloud-clip.mov"])
        rig.delivery.progress.set { _, onProgress in
            onProgress(500)
        }
        await rig.start()

        let tracker = ContinuedBackupProgressTracker(initialTotalItems: 1, titleThrottleInterval: 0)
        pick(rig, ["icloud-clip.mov"])
        await rig.engine.trigger(.pickedAdded)
        await eventually("picked iCloud fetching fraction reached 1.0") {
            let v = await rig.engine.view
            return v.fetching?.fromICloud == true && v.fetching?.fraction == 1.0
        }

        let fetchingView = await rig.engine.view
        XCTAssertTrue(fetchingView.processingPicked)
        let fetchUpdate = tracker.update(view: fetchingView, picked: rig.picked.summary(), now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(fetchUpdate.totalUnitCount, 1_000)
        XCTAssertEqual(fetchUpdate.completedUnitCount, 300, "手选 iCloud 拉取必须推进 0...300 阶段")

        rig.importer.pickedHoldNames.set([])
        rig.importer.releaseHold()
        await rig.engine.awaitIdle()

        // 回放引擎产出的全部真实视图，核实从 iCloud 阶段平滑过渡到 QUIC 发送阶段且严格单调递增
        let observedUnits = rig.views.get().map { view in
            tracker.update(view: view, picked: rig.picked.summary(), now: Date(timeIntervalSince1970: 1_800_000_001)).completedUnitCount
        }
        XCTAssertTrue(observedUnits.contains { $0 >= 650 }, "QUIC 发送阶段应在 300...999 继续递增，实际序列：\(observedUnits)")
        for i in 1..<observedUnits.count {
            XCTAssertGreaterThanOrEqual(observedUnits[i], observedUnits[i - 1], "细粒度进度必须单调不倒退")
        }
        XCTAssertEqual(rig.picked.summary()?.delivered, 1)
    }

    /// 回归（#2212）：iCloud 拉取回调乱序到达（1.0 先到、0.5 后到）以及越界/NaN/nil 值时，
    /// FlowEngine.fetchUpdated 必须 clamp 到 0...1 且保持严格单调不回退，tracker 进度保持 300 不回落到 150。
    func testPickedICloudFetchProgressOutOfOrderNeverRegresses() async throws {
        let rig = try Rig(source: { _ in DeniedMedia() })
        let stage1Gate = StickyGate()
        let stage2Gate = StickyGate()
        let stage3Gate = StickyGate()
        let finishGate = StickyGate()
        defer {
            stage1Gate.open()
            stage2Gate.open()
            stage3Gate.open()
            finishGate.open()
        }
        rig.importer.onPickedImport.set { item, onFetch in
            onFetch(OriginalFetchUpdate(fromICloud: true, fraction: -0.2))
            try await stage1Gate.wait()
            onFetch(OriginalFetchUpdate(fromICloud: true, fraction: 1.5))
            try await stage2Gate.wait()
            onFetch(OriginalFetchUpdate(fromICloud: true, fraction: 0.5))
            try await stage3Gate.wait()
            onFetch(OriginalFetchUpdate(fromICloud: true, fraction: .nan))
            onFetch(OriginalFetchUpdate(fromICloud: true, fraction: nil))
            try await finishGate.wait()
            return .imported(contentHash: "picked-hash-\(item.fileName)", sizeBytes: 1_000)
        }
        await rig.start()

        let tracker = ContinuedBackupProgressTracker(initialTotalItems: 1, titleThrottleInterval: 0)
        pick(rig, ["icloud-out-of-order.mov"])
        await rig.engine.trigger(.pickedAdded)

        await eventually("initial clamped fetch fraction arrived") {
            await rig.engine.fetchUpdatesProcessed >= 1
        }
        let lowerClamped = await rig.engine.view
        XCTAssertEqual(lowerClamped.fetching?.fromICloud, true)
        XCTAssertEqual(lowerClamped.fetching?.fraction, 0.0, "负值进度必须 clamp 到 0.0")
        let countAfterStage1 = await rig.engine.fetchUpdatesProcessed
        stage1Gate.open()

        await eventually("upper clamped fetch fraction arrived") {
            await rig.engine.fetchUpdatesProcessed >= countAfterStage1 + 1
        }
        let peakView = await rig.engine.view
        XCTAssertEqual(peakView.fetching?.fraction, 1.0, "超过 1.0 的进度必须 clamp 到 1.0")
        let peakUpdate = tracker.update(view: peakView, picked: rig.picked.summary(), now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(peakUpdate.completedUnitCount, 300)
        let countAfterStage2 = await rig.engine.fetchUpdatesProcessed
        stage2Gate.open()

        // 确定性等待乱序落后的 0.5 回调 Task 在 actor 上处理完毕，核实 fetching.fraction 与 tracker（含新实例采样）均不回退。
        await eventually("stale lower fetch update processed") {
            await rig.engine.fetchUpdatesProcessed >= countAfterStage2 + 1
        }
        let afterStaleLower = await rig.engine.view
        XCTAssertEqual(afterStaleLower.fetching?.fraction, 1.0, "乱序落后的 0.5 不得让 fetching.fraction 从 1.0 倒退")
        let afterStaleUpdate = tracker.update(view: afterStaleLower, picked: rig.picked.summary(), now: Date(timeIntervalSince1970: 1_800_000_001))
        XCTAssertEqual(afterStaleUpdate.completedUnitCount, 300, "乱序回调到达后 tracker completedUnitCount 必须保持 300，不得倒退到 150")
        let freshTracker = ContinuedBackupProgressTracker(initialTotalItems: 1, titleThrottleInterval: 0)
        let freshSample = freshTracker.update(view: afterStaleLower, picked: rig.picked.summary(), now: Date(timeIntervalSince1970: 1_800_000_001))
        XCTAssertEqual(freshSample.completedUnitCount, 300, "乱序回调到达后新 tracker 采样也必须为 300，不得为 150")
        let countAfterStage3 = await rig.engine.fetchUpdatesProcessed
        stage3Gate.open()

        await eventually("NaN and nil fetch updates processed") {
            await rig.engine.fetchUpdatesProcessed >= countAfterStage3 + 2
        }
        let afterNanAndNil = await rig.engine.view
        XCTAssertEqual(afterNanAndNil.fetching?.fraction, 1.0, "NaN 或 nil 回调不得污染或倒退 fetching.fraction")
        finishGate.open()

        await rig.engine.awaitIdle()
        XCTAssertEqual(rig.picked.summary()?.delivered, 1)
        let idleView = await rig.engine.view
        XCTAssertNil(idleView.fetching)
    }

    /// 回归（#2212）：importWithRetry 第 1 次失败进入第 2 次重试时，必须重置 status.fetching（fraction = nil, fromICloud = false），
    /// 避免上一轮残留进度阻塞重试上报，同时拦截上一轮迟到的 onFetch 回调。
    func testImportWithRetryResetsFetchingStateBeforeSecondAttempt() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        let attempt0Gate = StickyGate()
        let attempt1StartGate = StickyGate()
        let attempt1FinishGate = StickyGate()
        let attempt1Entered = Locked(false)
        let attempt0OnFetch = Locked<(@Sendable (OriginalFetchUpdate) -> Void)?>(nil)
        defer {
            attempt0Gate.open()
            attempt1StartGate.open()
            attempt1FinishGate.open()
        }
        rig.importer.onMediaImport.set { _, attempt, onFetch in
            if attempt == 0 {
                attempt0OnFetch.set(onFetch)
                onFetch(OriginalFetchUpdate(fromICloud: true, fraction: 0.8))
                try await attempt0Gate.wait()
                throw URLError(.timedOut)
            }
            attempt1Entered.set(true)
            try await attempt1StartGate.wait()
            onFetch(OriginalFetchUpdate(fromICloud: true, fraction: 0.25))
            try await attempt1FinishGate.wait()
            return nil
        }
        await rig.start()
        await rig.engine.trigger(.mediaChange)

        await eventually("attempt 0 reached 0.8") {
            await rig.engine.fetchUpdatesProcessed >= 1
        }
        let attempt0View = await rig.engine.view
        XCTAssertEqual(attempt0View.fetching?.fromICloud, true)
        XCTAssertEqual(attempt0View.fetching?.fraction, 0.8)
        attempt0Gate.open()

        await eventually("attempt 1 entered importMedia") {
            attempt1Entered.get()
        }
        let retryStartView = await rig.engine.view
        XCTAssertEqual(retryStartView.fetching?.mediaId, mid(1))
        XCTAssertEqual(retryStartView.fetching?.fromICloud, false, "第 2 次重试开始前必须重置 fromICloud")
        XCTAssertNil(retryStartView.fetching?.fraction, "第 2 次重试开始前必须重置 fraction，不得残留上一轮的 0.8")
        let countBeforeAttempt1Update = await rig.engine.fetchUpdatesProcessed
        attempt1StartGate.open()

        await eventually("attempt 1 reported 0.25") {
            await rig.engine.fetchUpdatesProcessed >= countBeforeAttempt1Update + 1
        }
        let attempt1View = await rig.engine.view
        XCTAssertEqual(attempt1View.fetching?.fromICloud, true)
        XCTAssertEqual(attempt1View.fetching?.fraction, 0.25, "重置后第 2 次重试的 0.25 必须正常上报")

        // 模拟第 1 次失败尝试迟到的 onFetch 回调：确定性等待其被 actor 处理后，核实不得覆盖第 2 次重试的进度。
        let countBeforeStaleAttempt0 = await rig.engine.fetchUpdatesProcessed
        attempt0OnFetch.get()?(OriginalFetchUpdate(fromICloud: true, fraction: 0.9))
        await eventually("stale attempt 0 callback processed") {
            await rig.engine.fetchUpdatesProcessed >= countBeforeStaleAttempt0 + 1
        }
        let afterStaleAttempt0 = await rig.engine.view
        XCTAssertEqual(afterStaleAttempt0.fetching?.fraction, 0.25, "上一轮尝试迟到的 onFetch 不得污染当前重试进度")
        attempt1FinishGate.open()

        await rig.engine.awaitIdle()
        XCTAssertEqual(rig.delivery.deliveredIds, [1])
        let idleView = await rig.engine.view
        XCTAssertNil(idleView.fetching)
    }

    /// 进程被杀：新进程读到上一批没传完的汇总，标成被打断，张数 = 没送达的。
    func testKilledProcessLeavesAnInterruptedSummary() throws {
        let dir = TempDir()
        let first = PickedQueue(directory: dir.url)
        first.addBatch((0..<12).map { (fileName: "p\($0).jpg", mimeType: "image/jpeg", payload: Stub()) })
        for _ in 0..<9 { first.mark(try XCTUnwrap(first.nextOpen()).id, .delivered) }
        XCTAssertEqual(first.summary()?.open, 3)

        let relaunched = PickedQueue(directory: dir.url)
        let s = try XCTUnwrap(relaunched.summary())
        XCTAssertTrue(s.interrupted)
        XCTAssertEqual(s.total, 12)
        XCTAssertEqual(s.notReached, 3)
        XCTAssertFalse(relaunched.hasOpen(), "句柄随进程没了，不假装还能传")
        // 新挑一批：旧汇总被替换，序号接着往后不回头。
        relaunched.addBatch([(fileName: "n.jpg", mimeType: "image/jpeg", payload: Stub())])
        XCTAssertFalse(try XCTUnwrap(relaunched.summary()).interrupted)
        XCTAssertGreaterThan(try XCTUnwrap(relaunched.nextOpen()).id, 12)
    }

    /// 上一批还在传时再挑新一批，summary 必须并成两批的汇总——上一批的未结束项不能从英雄区消失
    ///（addBatch 并回同一批，改成「清了再开新批」本条就红）。
    func testNewSelectionAppendsWithoutReplacingOpenItems() throws {
        let q = PickedQueue(directory: TempDir().url)
        q.addBatch(["a.jpg", "b.jpg"].map { (fileName: $0, mimeType: "image/jpeg", payload: Stub()) })
        // 上一批：1 送达、1 还在传。
        q.mark(try XCTUnwrap(q.nextOpen()).id, .delivered)
        q.addBatch(["c.mov", "d.mov", "e.mov"].map { (fileName: $0, mimeType: "video/quicktime", payload: Stub()) })

        let s = try XCTUnwrap(q.summary())
        XCTAssertEqual(s.total, 5, "两批并成一份汇总：上一批 2 + 新批 3，旧批未结束项不消失")
        XCTAssertEqual(s.open, 4, "未结束 = 上一批 1 + 新批 3")
        XCTAssertEqual(s.delivered, 1, "已送达的 1 张仍是已结算，不丢")
        XCTAssertEqual(s.settled, 1)
        var names: [String] = []
        while let next = q.nextOpen() {
            names.append(next.fileName)
            q.mark(next.id, .delivered)
        }
        XCTAssertEqual(names, ["b.jpg", "c.mov", "d.mov", "e.mov"], "引擎按挑选顺序续传两批的全部未结束项")
        XCTAssertEqual(try XCTUnwrap(q.summary()).settled, 5)
    }

    func testSelectionAfterEverythingSettledStartsANewBatch() throws {
        let q = PickedQueue(directory: TempDir().url)
        q.addBatch(["a.jpg"].map { (fileName: $0, mimeType: "image/jpeg", payload: Stub()) })
        q.mark(try XCTUnwrap(q.nextOpen()).id, .delivered)
        q.addBatch(["b.jpg"].map { (fileName: $0, mimeType: "image/jpeg", payload: Stub()) })

        XCTAssertEqual(q.summary(), PickedBatchSummary(total: 1, delivered: 0, alreadyThere: 0, failed: 0, interrupted: false))
        XCTAssertEqual(q.nextOpen()?.fileName, "b.jpg")
    }

    func testFileSelectionOverOneHundredIsNotTruncated() {
        let q = PickedQueue(directory: TempDir().url)
        let added = q.addBatch((0..<130).map { (fileName: "clip\($0).mp4", mimeType: "video/mp4", payload: UnlimitedFileStub()) })

        XCTAssertEqual(added, 130)
        XCTAssertEqual(q.summary()?.total, 130)
    }

    func testBatchIsCappedAt100() {
        let q = PickedQueue(directory: TempDir().url)
        XCTAssertEqual(q.addBatch((0..<130).map { (fileName: "p\($0)", mimeType: "image/jpeg", payload: Stub()) }), 100)
    }

    /// 规则关着：范围内的新照片不传（自动备份那一支不跑）；手选照传。反证：不看规则 ⇒ 照片 1 被传，红。
    func testAutoRuleOffSendsOnlyPicked() async throws {
        let rig = try Rig()
        rig.autoRule.set(false)
        rig.photo(1, generation: 1)
        await rig.start()
        await rig.trigger(.appForeground)
        XCTAssertTrue(rig.delivery.requests.get().isEmpty, "规则关着：没有手选就什么都不传")

        pick(rig, ["a.jpg"])
        await rig.trigger(.pickedAdded)
        XCTAssertEqual(rig.delivery.requests.get().map(\.source), ["picked"])
        await rig.trigger(.appForeground)
        XCTAssertEqual(rig.delivery.requests.get().count, 1, "之后的前台触发也不带出自动备份")
    }

    func testRulePrefsInitializeOnceFromCurrentStateAndKeepStoredValue() throws {
        let dir = TempDir()
        let prefs = AutoBackupRulePrefs(directory: dir.url)
        XCTAssertNil(prefs.stored())
        XCTAssertTrue(prefs.initIfAbsent(current: true))
        XCTAssertTrue(AutoBackupRulePrefs(directory: dir.url).initIfAbsent(current: false), "已存的值不被覆盖")
        XCTAssertFalse(AutoBackupRulePrefs(directory: TempDir().url).initIfAbsent(current: false))
    }

    /// 线上形状：自动备份不带 source（老电脑原样认得），手选带 "picked"；缺省解码为 nil。
    func testSourceFieldWireShape() throws {
        let auto = try JSONEncoder().encode(FlowFetchRequest(queueSequence: 1))
        XCTAssertFalse(String(decoding: auto, as: UTF8.self).contains("source"))
        let picked = try JSONEncoder().encode(FlowFetchRequest(queueSequence: 1, source: "picked"))
        XCTAssertTrue(String(decoding: picked, as: UTF8.self).contains("\"source\":\"picked\""))
        XCTAssertNil(try JSONDecoder().decode(FlowFetchRequest.self, from: auto).source)
        XCTAssertEqual(try JSONDecoder().decode(FlowFetchRequest.self, from: picked).source, "picked")
    }

    /// INV-4: PickedPayload 懒解析元信息——入队 0 次解析，轮到传输该张时才解析真实文件名与 MIME。
    func testLazyPickedPayloadDefersMetadataResolutionUntilTransfer() async throws {
        final class CountingLazyPayload: PickedPayload, @unchecked Sendable {
            let assetId: String
            let tracker: Locked<[String]>

            init(assetId: String, tracker: Locked<[String]>) {
                self.assetId = assetId
                self.tracker = tracker
            }

            func resolveMetadata(fallbackFileName: String, fallbackMimeType: String) async -> (fileName: String, mimeType: String) {
                tracker.update { $0.append(assetId) }
                return ("IMG_\(assetId).HEIC", "image/heic")
            }
        }

        let rig = try Rig(source: { _ in DeniedMedia() })
        rig.conditions.set(Conditions(autoBackupEnabled: false))
        await rig.start()

        let resolvedIds = Locked<[String]>([])
        let batch = (1...120).map { index in
            let id = String(format: "%04d", index)
            return (
                fileName: "IMG_\(index).jpg",
                mimeType: "image/jpeg",
                payload: CountingLazyPayload(assetId: id, tracker: resolvedIds) as PickedPayload
            )
        }
        let added = rig.picked.addBatch(batch)
        XCTAssertEqual(added, PickedQueue.maxPick, "addBatch 应按 maxPick=100 截断")
        XCTAssertEqual(resolvedIds.get(), [], "入队前必须 0 次解析元信息")

        let secondStarted = StickyGate()
        rig.delivery.onStart.set { _ in
            if rig.delivery.requests.get().count == 2 {
                rig.delivery.hold.set(true)
                secondStarted.open()
            }
        }

        await rig.engine.trigger(.pickedAdded)
        try await secondStarted.wait()

        let startedRequests = rig.delivery.requests.get()
        XCTAssertEqual(startedRequests.count, 2)
        XCTAssertEqual(startedRequests[0].details.fileName, "IMG_0001.HEIC")
        XCTAssertEqual(startedRequests[0].details.mimeType, "image/heic")
        XCTAssertEqual(startedRequests[1].details.fileName, "IMG_0002.HEIC")
        XCTAssertEqual(startedRequests[1].details.mimeType, "image/heic")
        XCTAssertEqual(resolvedIds.get(), ["0001", "0002"], "轮到传输第 1、2 张时才逐张解析，未轮到的 98 张不得提前解析")

        rig.foreground.set(false)
        await rig.engine.onAppBackground()
        rig.delivery.release()
        await rig.engine.awaitIdle()

        XCTAssertEqual(resolvedIds.get(), ["0001", "0002"], "中止后其余待传项仍保持未解析")
    }

    // MARK: - #2555 文件名脱敏摘要、兼容解码与通知/已读持久化

    func testSanitizeFileNameStripsPathsRejectsIdentifiersAndTruncatesLongNames() {
        XCTAssertEqual(
            PickedBatchSummary.sanitizeFileName("/var/mobile/Containers/Data/Application/1234/tmp/IMG_1024.HEIC"),
            "IMG_1024.HEIC"
        )
        XCTAssertEqual(
            PickedBatchSummary.sanitizeFileName(#"C:\Users\Alice\Photos\clip_01.mov"#),
            "clip_01.mov"
        )
        XCTAssertNil(PickedBatchSummary.sanitizeFileName("A1B2C3D4-E5F6-7890-ABCD-EF1234567890/L0/001"))
        XCTAssertNil(PickedBatchSummary.sanitizeFileName("A1B2C3D4-E5F6-7890-ABCD-EF1234567890"))
        XCTAssertNil(PickedBatchSummary.sanitizeFileName("A1B2C3D4-E5F6-7890-ABCD-EF1234567890.JPG"))
        XCTAssertNil(PickedBatchSummary.sanitizeFileName("/tmp/A1B2C3D4-E5F6-7890-ABCD-EF1234567890.heic"))
        XCTAssertNil(PickedBatchSummary.sanitizeFileName("   \n\t  "))
        XCTAssertNil(PickedBatchSummary.sanitizeFileName(".."))

        let longName = "2026_summer_vacation_switzerland_alps_panorama_final_export.heic"
        let truncated = PickedBatchSummary.sanitizeFileName(longName)
        XCTAssertNotNil(truncated)
        XCTAssertLessThanOrEqual(truncated?.count ?? 999, PickedBatchSummary.maxSampleFileNameLength)
        XCTAssertTrue(truncated?.hasSuffix(".heic") == true, "截断应保留扩展名")
        XCTAssertTrue(truncated?.contains("…") == true)
    }

    func testFailedBatchRecordsAtMostThreeSanitizedFileNamesAndFiresSettledCallback() throws {
        let dir = TempDir()
        let q = PickedQueue(directory: dir.url)
        let settledEvents = Locked<[(UInt64, PickedBatchSummary)]>([])
        q.setOnBatchSettled { gen, summary in
            settledEvents.update { $0.append((gen, summary)) }
        }

        let receipt = q.addBatchCapturingReceipt([
            (fileName: "/private/var/tmp/A1B2C3D4-E5F6-7890-ABCD-EF1234567890/L0/001", mimeType: "image/jpeg", payload: Stub()),
            (fileName: "/private/var/tmp/photo1.heic", mimeType: "image/heic", payload: Stub()),
            (fileName: "photo2.jpg", mimeType: "image/jpeg", payload: Stub()),
            (fileName: "photo2.jpg", mimeType: "image/jpeg", payload: Stub()),
            (fileName: "video3.mov", mimeType: "video/quicktime", payload: Stub()),
            (fileName: "photo4.jpg", mimeType: "image/jpeg", payload: Stub()),
        ])

        while let next = q.nextOpen() {
            q.mark(next.id, .failed)
        }

        let summary = try XCTUnwrap(q.summary())
        XCTAssertEqual(summary.failed, 6)
        XCTAssertTrue(summary.isSettled)
        XCTAssertTrue(summary.hasIncompleteNotice)
        XCTAssertTrue(summary.needsUserAlert)
        XCTAssertEqual(summary.incompleteFileNames, ["photo1.heic", "photo2.jpg", "video3.mov"], "去重、过滤 localIdentifier 且最多保留 3 个短文件名")
        XCTAssertEqual(settledEvents.get().count, 1)
        XCTAssertEqual(settledEvents.get().first?.0, receipt.batchGeneration)
        XCTAssertEqual(settledEvents.get().first?.1, summary)

        // 重启后摘要保留且仍未关闭
        let reloaded = PickedQueue(directory: dir.url)
        XCTAssertEqual(reloaded.summary(), summary)
    }

    func testLegacyPickedBatchJsonDecodesWithBackwardCompatibleDefaults() throws {
        let dir = TempDir()
        let legacyJSON = """
        {
          "nextId": 13,
          "batch": {
            "total": 12,
            "delivered": 9,
            "alreadyThere": 0,
            "failed": 0,
            "interrupted": false
          }
        }
        """
        let fileURL = dir.url.appendingPathComponent(PickedQueue.fileName)
        try Data(legacyJSON.utf8).write(to: fileURL)

        let q = PickedQueue(directory: dir.url)
        let summary = try XCTUnwrap(q.summary())
        XCTAssertTrue(summary.interrupted)
        XCTAssertEqual(summary.total, 12)
        XCTAssertEqual(summary.notReached, 3)
        XCTAssertEqual(summary.incompleteFileNames, [])
        XCTAssertFalse(summary.notifiedBySystem)
        XCTAssertFalse(summary.noticeDismissed)
        XCTAssertTrue(summary.needsUserAlert)
    }

    func testMarkNotifiedBySystemAndDismissNoticePersistAndResetOnNewBatch() throws {
        let dir = TempDir()
        let q = PickedQueue(directory: dir.url)
        let receipt = q.addBatchCapturingReceipt([
            (fileName: "fail1.jpg", mimeType: "image/jpeg", payload: Stub()),
        ])
        q.mark(try XCTUnwrap(q.nextOpen()).id, .failed)

        XCTAssertTrue(try XCTUnwrap(q.summary()).needsUserAlert)
        XCTAssertFalse(q.markNotifiedBySystem(ifBatchGeneration: receipt.batchGeneration + 1), "错代次不得误标")
        XCTAssertTrue(q.markNotifiedBySystem(ifBatchGeneration: receipt.batchGeneration))
        XCTAssertFalse(q.markNotifiedBySystem(ifBatchGeneration: receipt.batchGeneration), "已标过不重复返回 true")

        let afterNotify = try XCTUnwrap(PickedQueue(directory: dir.url).summary())
        XCTAssertTrue(afterNotify.notifiedBySystem)
        XCTAssertFalse(afterNotify.noticeDismissed)
        XCTAssertFalse(afterNotify.needsUserAlert, "已通过系统通知送达后不再弹出重复弹窗")

        q.dismissNotice()
        let afterDismiss = try XCTUnwrap(PickedQueue(directory: dir.url).summary())
        XCTAssertTrue(afterDismiss.noticeDismissed)
        XCTAssertFalse(afterDismiss.needsUserAlert)

        // 新开批次自然重置通知与关闭标记
        q.addBatch([(fileName: "fresh.jpg", mimeType: "image/jpeg", payload: Stub())])
        let fresh = try XCTUnwrap(q.summary())
        XCTAssertFalse(fresh.notifiedBySystem)
        XCTAssertFalse(fresh.noticeDismissed)
        XCTAssertEqual(fresh.incompleteFileNames, [])
    }

    func testKilledProcessPreservesFailedAndRemainingFileNamesAcrossRestart() throws {
        let dir = TempDir()
        let first = PickedQueue(directory: dir.url)
        first.addBatch([
            (fileName: "done.jpg", mimeType: "image/jpeg", payload: Stub()),
            (fileName: "broken.heic", mimeType: "image/heic", payload: Stub()),
            (fileName: "/tmp/secret/pending1.mov", mimeType: "video/quicktime", payload: Stub()),
            (fileName: "pending2.jpg", mimeType: "image/jpeg", payload: Stub()),
            (fileName: "pending3.jpg", mimeType: "image/jpeg", payload: Stub()),
        ])
        first.mark(try XCTUnwrap(first.nextOpen()).id, .delivered)
        first.mark(try XCTUnwrap(first.nextOpen()).id, .failed)
        // 剩余 3 项未传完时进程被杀
        let relaunched = PickedQueue(directory: dir.url)
        let s = try XCTUnwrap(relaunched.summary())
        XCTAssertTrue(s.interrupted)
        XCTAssertEqual(s.notReached, 4)
        XCTAssertEqual(s.incompleteFileNames, ["broken.heic", "pending1.mov", "pending2.jpg"])
        XCTAssertTrue(s.needsUserAlert)

        // 用户点「知道了」关闭后，再次重启不再弹
        relaunched.dismissNotice()
        let relaunchedAgain = PickedQueue(directory: dir.url)
        let s2 = try XCTUnwrap(relaunchedAgain.summary())
        XCTAssertTrue(s2.interrupted)
        XCTAssertTrue(s2.noticeDismissed)
        XCTAssertFalse(s2.needsUserAlert)
        XCTAssertEqual(s2.incompleteFileNames, ["broken.heic", "pending1.mov", "pending2.jpg"])
    }
}
