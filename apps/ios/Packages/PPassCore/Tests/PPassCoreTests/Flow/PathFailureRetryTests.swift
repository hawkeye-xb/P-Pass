// #2308：iOS FlowEngine pathFailure 同轮有限短重试（INV-1..5）契约与灵动岛桥接测试。
import Foundation
import XCTest
@testable import PPassCore
#if canImport(BackgroundTasks) && canImport(UIKit)
@testable import PPassBackgroundTasks
#endif

private struct PathRetryPickedStub: PickedPayload {}

final class PathFailureRetryTests: XCTestCase {

    // INV-1：同轮内 pathFailure 在条件满足、租约有效、未暂停时最多做 2 次短退避原地重试（2s / 4s），
    // 重试成功则同轮无缝继续，不重开租约/会话，不重置 doneThisRound，不排探测梯。
    func testPathFailureRetriesUpToTwiceInRoundAndPreservesDoneThisRound() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        rig.photo(3, generation: 3)
        rig.delivery.script.update { script in
            // #1 直接成功
            script.append { FakeDelivery.confirmed($0) }
            // #2 连续两次 pathFailure 后第 3 次成功
            script.append { _ in .pathFailure("fetch_failed") }
            script.append { _ in .pathFailure("byte_stall") }
            script.append { FakeDelivery.confirmed($0) }
            // #3 1 次 pathFailure 后第 2 次成功
            script.append { _ in .pathFailure("network:URLError") }
            script.append { FakeDelivery.confirmed($0) }
        }
        await rig.start()
        await rig.trigger()

        XCTAssertEqual(rig.lease.acquires.get(), 1, "同轮重试不得释放并重申执行租约")
        XCTAssertEqual(rig.delivery.sessions.get(), 1, "同轮重试不得重开传输会话")
        XCTAssertEqual(rig.sleeps.get(), [2_000, 4_000, 2_000], "同轮按 2s / 4s 短退避原位重试")
        XCTAssertEqual(rig.delivery.deliveredIds, [1, 2, 2, 2, 3, 3])
        for id in 1...3 {
            XCTAssertEqual(try rig.state(id), .confirmed)
            XCTAssertEqual(try rig.current(id)?.attempts, 0, "pathFailure 短重试不计入单张失败次数")
        }

        let finalView = await rig.engine.view
        XCTAssertEqual(finalView.state, .idle)
        XCTAssertEqual(finalView.doneThisRound, 3)
        XCTAssertEqual(finalView.pending, 0)
        XCTAssertEqual(rig.scheduler.unreachableProbes.get(), 0)

        let publishedViews = rig.views.get()
        XCTAssertFalse(publishedViews.contains { $0.state == .waiting }, "同轮吸收瞬断不得掉入 waiting")
        let doneHistory = publishedViews.map(\.doneThisRound)
        XCTAssertTrue(doneHistory.contains(1) && doneHistory.contains(2) && doneHistory.contains(3))
        for i in 1..<doneHistory.count {
            XCTAssertGreaterThanOrEqual(doneHistory[i], doneHistory[i - 1], "同轮内 doneThisRound 不得归零")
        }

        let audits = try rig.store.pendingAuditAfter(0, limit: 20).map(\.record)
        let itemConfirmed = audits.filter { $0.kind == AuditKinds.itemConfirmed }
        let roundFinished = audits.filter { $0.kind == AuditKinds.roundFinished }
        XCTAssertEqual(itemConfirmed.count, 3)
        XCTAssertEqual(roundFinished.count, 1)
        let roundId = try XCTUnwrap(roundFinished.first?.roundId)
        XCTAssertTrue(itemConfirmed.allSatisfy { $0.roundId == roundId })
        XCTAssertEqual(roundFinished.first?.payload, ["confirmed": "3"])
    }

    // INV-1：手选队列走统一传输链时同样适用同轮有限短重试，不退轮不重开会话。
    func testPickedPathFailureRetriesInRoundWithoutResettingSession() async throws {
        let rig = try Rig()
        rig.picked.addBatch([
            (fileName: "a.jpg", mimeType: "image/jpeg", payload: PathRetryPickedStub()),
            (fileName: "b.jpg", mimeType: "image/jpeg", payload: PathRetryPickedStub()),
        ])
        rig.delivery.script.update { script in
            script.append { _ in .pathFailure("fetch_failed") }
            script.append { FakeDelivery.confirmed($0) }
            script.append { FakeDelivery.confirmed($0) }
        }
        await rig.start()
        await rig.trigger(.pickedAdded)

        XCTAssertEqual(rig.lease.acquires.get(), 1)
        XCTAssertEqual(rig.delivery.sessions.get(), 1)
        XCTAssertEqual(rig.sleeps.get(), [2_000])
        XCTAssertEqual(rig.delivery.requests.get().count, 3)
        let summary = try XCTUnwrap(rig.picked.summary())
        XCTAssertEqual(summary.delivered, 2)
        XCTAssertEqual(summary.failed, 0)
        XCTAssertEqual(summary.open, 0)
        let finalView = await rig.engine.view
        XCTAssertEqual(finalView.state, .idle)
    }

    // INV-2：短重试耗尽（初试 + 2 次短重试仍失败）如实退出本轮进入 .waiting(.desktopUnreachable) 走探测梯，不无限自旋。
    func testExhaustedPathFailureRetriesExitToDesktopUnreachableWithProbeLadder() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.delivery.script.update { script in
            for _ in 0..<4 { script.append { _ in .pathFailure("fetch_failed") } }
        }
        await rig.start()
        await rig.trigger()

        XCTAssertEqual(rig.delivery.requests.get().count, 3, "最多初试 1 次 + 同轮短重试 2 次")
        XCTAssertEqual(rig.sleeps.get(), [2_000, 4_000], "总额外退避封顶 6s")
        XCTAssertEqual(try rig.state(1), .transferring)
        XCTAssertEqual(try rig.current(1)?.attempts, 0)
        let view = await rig.engine.view
        XCTAssertEqual(view.state, .waiting)
        XCTAssertEqual(view.waitReason, .desktopUnreachable)
        XCTAssertEqual(rig.scheduler.unreachableProbes.get(), 1)
        XCTAssertEqual(rig.lease.releases.get(), 1)
    }

    // INV-2：无网或仅 Wi-Fi 条件不满足（deliver 返回前条件已变、退避期间 onNetworkLost、退避期间切蜂窝）立即退出，不等待重试。
    func testNetworkConditionUnmetAbortsPathFailureRetryImmediately() async throws {
        // 子场景 A：仅 Wi-Fi 在第 1 次失败时已不满足 → 0 次退避、0 次重试、立即等待 .wifi
        do {
            let rig = try Rig()
            rig.photo(1, generation: 1)
            rig.conditions.set(Conditions(wifiOnly: true, onUnmetered: true))
            rig.delivery.script.update { script in
                script.append { _ in
                    rig.conditions.set(Conditions(wifiOnly: true, onUnmetered: false))
                    return .pathFailure("network:reset")
                }
            }
            await rig.start()
            await rig.trigger()

            XCTAssertEqual(rig.delivery.requests.get().count, 1)
            XCTAssertTrue(rig.sleeps.get().isEmpty, "条件已不满足时严禁进入退避等待")
            let view = await rig.engine.view
            XCTAssertEqual(view.state, .waiting)
            XCTAssertEqual(view.waitReason, .wifi)
            XCTAssertEqual(rig.scheduler.constraintWakes.get(), [.wifi])
        }

        // 子场景 B：退避等待期间收到 onNetworkLost() → 立即打断等待、退回 .waiting(.desktopUnreachable)
        do {
            let rig = try Rig()
            let p = rig.photo(1, generation: 1)
            let gate = Gate()
            defer { gate.open() }
            rig.sleepHook.set { _ in try await gate.wait() }
            rig.delivery.script.update { $0.append { _ in .pathFailure("fetch_failed") } }
            await rig.start()
            await rig.engine.trigger(.mediaChange)
            await eventually("entered backoff wait before network lost") { rig.sleeps.get() == [2_000] }

            await rig.engine.onNetworkLost()

            XCTAssertEqual(rig.delivery.requests.get().count, 1)
            XCTAssertEqual(try rig.state(1), .transferring)
            let view = await rig.engine.view
            XCTAssertEqual(view.state, .waiting)
            XCTAssertEqual(view.waitReason, .desktopUnreachable)
            XCTAssertEqual(rig.scheduler.unreachableProbes.get(), 1)
            XCTAssertEqual(rig.lease.releases.get(), 1)
            XCTAssertEqual(rig.importer.released.get(), [p.hash])
        }

        // 子场景 C：退避等待期间切到蜂窝网触发 onNetworkChanged() → 立即打断等待、退回 .waiting(.wifi)
        do {
            let rig = try Rig()
            let p = rig.photo(1, generation: 1)
            rig.conditions.set(Conditions(wifiOnly: true, onUnmetered: true))
            let gate = Gate()
            defer { gate.open() }
            rig.sleepHook.set { _ in try await gate.wait() }
            rig.delivery.script.update { $0.append { _ in .pathFailure("fetch_failed") } }
            await rig.start()
            await rig.engine.trigger(.mediaChange)
            await eventually("entered backoff wait before cellular switch") { rig.sleeps.get() == [2_000] }

            rig.conditions.set(Conditions(wifiOnly: true, onUnmetered: false))
            await rig.engine.onNetworkChanged()

            XCTAssertEqual(rig.delivery.requests.get().count, 1)
            let view = await rig.engine.view
            XCTAssertEqual(view.state, .waiting)
            XCTAssertEqual(view.waitReason, .wifi)
            XCTAssertEqual(rig.scheduler.constraintWakes.get(), [.wifi])
            XCTAssertEqual(rig.importer.released.get(), [p.hash])
        }
    }

    // INV-3：短退避等待期间收到用户手动 pause() → 立即打断等待，写 paused=true，后续任何后台触发绝不静默重连。
    func testPauseDuringPathFailureBackoffInterruptsImmediatelyAndNeverReconnects() async throws {
        let rig = try Rig()
        let p = rig.photo(1, generation: 1)
        let gate = Gate()
        defer { gate.open() }
        rig.sleepHook.set { _ in try await gate.wait() }
        rig.delivery.script.update { $0.append { _ in .pathFailure("fetch_failed") } }
        await rig.start()
        await rig.engine.trigger(.mediaChange)
        await eventually("entered backoff wait before pause") { rig.sleeps.get() == [2_000] }

        let paused = await rig.engine.pause()
        XCTAssertTrue(paused)
        XCTAssertTrue(rig.control.paused())
        let pausedView = await rig.engine.view
        XCTAssertEqual(pausedView.state, .paused)
        XCTAssertEqual(rig.delivery.requests.get().count, 1)
        XCTAssertEqual(try rig.state(1), .transferring)
        XCTAssertEqual(rig.importer.released.get(), [p.hash])

        // 后续网络恢复/探测/媒体变化等后台触发均不得静默重连
        for trigger in [TriggerReason.networkChange, .mediaChange, .periodic, .unreachableProbe] {
            await rig.trigger(trigger)
        }
        XCTAssertEqual(rig.delivery.requests.get().count, 1)
        XCTAssertEqual(rig.lease.acquires.get(), 1)
    }

    // INV-3：短退避等待期间系统收回后台租约（含 BGContinuedProcessingTask expirationHandler 走的 expireContinued）→
    // 立即打断等待、退回 .waiting(.executionBlocked)、绝不写 paused=true。
    func testLeaseExpiryDuringPathFailureBackoffStopsImmediatelyWithoutPausing() async throws {
        let dir = TempDir()
        let control = FlowControlStore(directory: dir.url)
        let window = ExecutionWindow()
        let rig = try Rig(control: control, directory: dir, lease: window)
        let p = rig.photo(1, generation: 1)
        let gate = Gate()
        defer { gate.open() }
        rig.sleepHook.set { _ in try await gate.wait() }
        rig.delivery.script.update { $0.append { _ in .pathFailure("fetch_failed") } }
        await rig.start()

        window.setContinuedTask(true)
        await rig.engine.trigger(.userContinue)
        await eventually("entered backoff wait before lease expiry") { rig.sleeps.get() == [2_000] }

        await BackgroundRun.expireContinued(engine: rig.engine, window: window)

        XCTAssertFalse(window.hasContinuedTask)
        XCTAssertFalse(control.paused(), "系统收回后台租约严禁写入 paused=true")
        XCTAssertFalse(FlowControlStore(directory: dir.url).paused())
        let view = await rig.engine.view
        XCTAssertEqual(view.state, .waiting)
        XCTAssertEqual(view.waitReason, .executionBlocked)
        XCTAssertEqual(control.leaseBlock(), .expired)
        XCTAssertEqual(rig.delivery.requests.get().count, 1)
        XCTAssertEqual(rig.importer.released.get(), [p.hash])
    }

    // INV-4：短重试耗尽退轮后，下一轮重新开跑必须保持 doneThisRound = 0 既有设计不变。
    func testNewRoundAfterExhaustedPathFailureResetsDoneThisRoundToZero() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        rig.delivery.script.update { script in
            script.append { FakeDelivery.confirmed($0) }
            script.append { _ in .pathFailure("fetch_failed") }
            script.append { _ in .pathFailure("fetch_failed") }
            script.append { _ in .pathFailure("fetch_failed") }
            script.append { FakeDelivery.confirmed($0) }
        }
        await rig.start()
        await rig.trigger()
        let afterRound1 = await rig.engine.view
        XCTAssertEqual(afterRound1.waitReason, .desktopUnreachable)
        XCTAssertEqual(afterRound1.doneThisRound, 1)

        await rig.trigger(.desktopReachable)
        let afterRound2 = await rig.engine.view
        XCTAssertEqual(rig.lease.acquires.get(), 2)
        XCTAssertEqual(afterRound2.state, .idle)
        XCTAssertEqual(afterRound2.doneThisRound, 1, "新开轮次必须从 0 重新计数")
        XCTAssertEqual(try rig.state(1), .confirmed)
        XCTAssertEqual(try rig.state(2), .confirmed)
    }

    // INV-5：每次同轮 pathFailure 短重试必须写出结构化可观测日志（orderId、尝试序号、原因、退避时长）且不泄露文件名。
    func testPathFailureRetryEmitsStructuredObservabilityLogs() async throws {
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.delivery.script.update { script in
            script.append { _ in .pathFailure("fetch_failed") }
            script.append { _ in .pathFailure("byte_stall") }
            script.append { FakeDelivery.confirmed($0) }
        }
        await rig.start()
        await rig.trigger()

        let orderId = try XCTUnwrap(try rig.current(1)?.id)
        let retryLogs = rig.logger.lines.filter { $0.contains("flow path_failure retry:") }
        XCTAssertEqual(retryLogs.count, 2)
        guard retryLogs.count == 2 else { return }
        XCTAssertTrue(retryLogs[0].contains("orderId=\(orderId)"))
        XCTAssertTrue(retryLogs[0].contains("attempt=1/2"))
        XCTAssertTrue(retryLogs[0].contains("reason=fetch_failed"))
        XCTAssertTrue(retryLogs[0].contains("backoffMs=2000"))

        XCTAssertTrue(retryLogs[1].contains("orderId=\(orderId)"))
        XCTAssertTrue(retryLogs[1].contains("attempt=2/2"))
        XCTAssertTrue(retryLogs[1].contains("reason=byte_stall"))
        XCTAssertTrue(retryLogs[1].contains("backoffMs=4000"))
        XCTAssertTrue(retryLogs.allSatisfy { !$0.contains("IMG_1.HEIC") }, "日志不得泄露敏感文件名")
    }

    // 边界守护：pairing_changed 与进入退避前租约已失均不做同轮短重试。
    func testPairingChangedAndLostLeaseBeforeBackoffDoNotRetry() async throws {
        do {
            let rig = try Rig()
            rig.photo(1, generation: 1)
            rig.delivery.script.update { $0.append { _ in .pathFailure("pairing_changed") } }
            await rig.start()
            await rig.trigger()
            XCTAssertEqual(rig.delivery.requests.get().count, 1)
            XCTAssertTrue(rig.sleeps.get().isEmpty)
        }

        do {
            let rig = try Rig()
            rig.photo(1, generation: 1)
            rig.delivery.script.update { script in
                script.append { _ in
                    rig.lease.held.set(false)
                    return .pathFailure("fetch_failed")
                }
            }
            await rig.start()
            await rig.trigger()
            XCTAssertEqual(rig.delivery.requests.get().count, 1)
            XCTAssertTrue(rig.sleeps.get().isEmpty)
            let view = await rig.engine.view
            XCTAssertEqual(view.waitReason, .executionBlocked)
        }
    }
}

#if canImport(BackgroundTasks) && canImport(UIKit)
final class ContinuedTaskPathFailureRetryTests: XCTestCase {
    private final class FakeContinuedHandle: ContinuedProcessingTaskHandle, @unchecked Sendable {
        let identifier: String
        let progress = Progress(totalUnitCount: 0)
        let expiration = Locked<(@Sendable () -> Void)?>(nil)
        let completions = Locked<[Bool]>([])

        init(identifier: String) { self.identifier = identifier }
        func updateTitle(_ title: String, subtitle: String) {}
        func setExpirationHandler(_ handler: (@Sendable () -> Void)?) { expiration.set(handler) }
        func setTaskCompleted(success: Bool) { completions.update { $0.append(success) } }
    }

    // INV-1 + INV-4：BGContinuedProcessingTask 运行期间遇到瞬时 pathFailure，同轮短重试恢复后灵动岛不退出不亮叹号并正常以 true 收口。
    func testContinuedTaskSurvivesTransientPathFailureAndCompletesTrue() async throws {
        let dir = TempDir()
        let control = FlowControlStore(directory: dir.url)
        let window = ExecutionWindow()
        let rig = try Rig(control: control, directory: dir, lease: window)
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        rig.delivery.hold.set(true)
        rig.delivery.script.update { script in
            script.append { FakeDelivery.confirmed($0) }
            script.append { _ in .pathFailure("fetch_failed") }
            script.append { FakeDelivery.confirmed($0) }
        }
        await rig.start()

        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            titleThrottleInterval: 0
        )
        controller.setTarget(engine: rig.engine, window: window)

        window.setAppActive(true)
        await rig.engine.trigger(.userContinue)
        await eventually("continued first photo in flight") { rig.delivery.requests.get().count == 1 }

        let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 2, processingPicked: false, hasOpenPicked: false)
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: ctx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 2, percent: 0)))
        let req = try XCTUnwrap(submitted.get().first)
        let handle = FakeContinuedHandle(identifier: req.id)
        req.launch(handle)
        window.setAppActive(false)

        rig.delivery.release()
        await eventually("continued task finished after in-round recovery") { handle.completions.get().count == 1 }

        XCTAssertEqual(handle.completions.get(), [true])
        XCTAssertEqual(rig.sleeps.get(), [2_000])
        XCTAssertEqual(rig.delivery.deliveredIds, [1, 2, 2])
        XCTAssertEqual(try rig.state(1), .confirmed)
        XCTAssertEqual(try rig.state(2), .confirmed)
        let finalView = await rig.engine.view
        XCTAssertEqual(finalView.doneThisRound, 2)
        XCTAssertEqual(finalView.state, .idle)
    }

    // INV-2 + #2554：短重试耗尽仍失败时，如实退出到 .waiting(.desktopUnreachable)，
    // 并按瞬时网络等待报 success=true 安静收口（避免灵动岛假性黄叹号）且置起回前台自动续领标记。
    func testContinuedTaskNeverFakesSuccessWhenPathFailureRetriesExhaust() async throws {
        let dir = TempDir()
        let control = FlowControlStore(directory: dir.url)
        let window = ExecutionWindow()
        let rig = try Rig(control: control, directory: dir, lease: window)
        rig.photo(1, generation: 1)
        rig.delivery.hold.set(true)
        rig.delivery.script.update { script in
            for _ in 0..<3 { script.append { _ in .pathFailure("fetch_failed") } }
        }
        await rig.start()

        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            titleThrottleInterval: 0
        )
        controller.setTarget(engine: rig.engine, window: window)

        window.setAppActive(true)
        await rig.engine.trigger(.userContinue)
        await eventually("continued delivery in flight") { rig.delivery.requests.get().count == 1 }

        let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: ctx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        let req = try XCTUnwrap(submitted.get().first)
        let handle = FakeContinuedHandle(identifier: req.id)
        req.launch(handle)
        window.setAppActive(false)

        rig.delivery.release()
        await eventually("continued task exhausted retries") { handle.completions.get().count == 1 }

        XCTAssertEqual(handle.completions.get(), [true], "瞬时网络等待 .desktopUnreachable 应报 success: true 安静收口，避免假性黄叹号")
        XCTAssertTrue(controller.needsAutoReacquireOnForeground)
        XCTAssertEqual(rig.sleeps.get(), [2_000, 4_000])
        XCTAssertEqual(rig.delivery.requests.get().count, 3)
        let view = await rig.engine.view
        XCTAssertEqual(view.state, .waiting)
        XCTAssertEqual(view.waitReason, .desktopUnreachable)
    }

    // INV-3 + #2554：BGContinuedProcessingTask 的 expirationHandler 在短退避期间触发时立即打断等待、
    // 以 true 安静收口（消灭假性黄叹号）、绝不写入 paused=true，并置起回前台自动续领标记。
    func testContinuedTaskExpirationHandlerInterruptsPathFailureBackoffWithoutPausing() async throws {
        let dir = TempDir()
        let control = FlowControlStore(directory: dir.url)
        let window = ExecutionWindow()
        let rig = try Rig(control: control, directory: dir, lease: window)
        rig.photo(1, generation: 1)
        let gate = Gate()
        defer { gate.open() }
        rig.sleepHook.set { _ in try await gate.wait() }
        rig.delivery.script.update { $0.append { _ in .pathFailure("fetch_failed") } }
        await rig.start()

        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            titleThrottleInterval: 0
        )
        controller.setTarget(engine: rig.engine, window: window)

        window.setAppActive(true)
        await rig.engine.trigger(.userContinue)
        await eventually("continued task entered backoff") { rig.sleeps.get() == [2_000] }

        let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: ctx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        let req = try XCTUnwrap(submitted.get().first)
        let handle = FakeContinuedHandle(identifier: req.id)
        req.launch(handle)
        window.setAppActive(false)

        let expire = try XCTUnwrap(handle.expiration.get())
        expire()
        await eventually("expiration completed handle") { handle.completions.get().count == 1 }

        XCTAssertEqual(handle.completions.get(), [true])
        XCTAssertTrue(controller.needsAutoReacquireOnForeground)
        XCTAssertFalse(window.hasContinuedTask, "expirationHandler 收口后必须关闭 continuedTask 窗口位")
        XCTAssertFalse(control.paused(), "expirationHandler 严禁将 paused 置为 true")
        XCTAssertFalse(FlowControlStore(directory: dir.url).paused())
        await eventually("engine settled to executionBlocked") { await rig.engine.view.waitReason == .executionBlocked }
        let view = await rig.engine.view
        XCTAssertEqual(view.state, .waiting)
        XCTAssertEqual(view.waitReason, .executionBlocked)
        XCTAssertEqual(rig.delivery.requests.get().count, 1)
        XCTAssertEqual(rig.probe.calls.get(), 1, "expirationHandler 触发后不得再触发多余的后台探测")
    }

    // 回归护栏：`stopCycle(.executionBlocked)` 收敛期间 `FlowEngine` 不得发布瞬时 `.idle` 视图，且并发 `awaitIdle()` 返回时必须已见 `.waiting(.executionBlocked)`。
    func testStopCycleNeverPublishesPhantomIdleAndAwaitIdleSeesExecutionBlocked() async throws {
        let dir = TempDir()
        let control = FlowControlStore(directory: dir.url)
        let window = ExecutionWindow()
        let rig = try Rig(control: control, directory: dir, lease: window)
        rig.photo(1, generation: 1)
        let gate = Gate()
        defer { gate.open() }
        rig.sleepHook.set { _ in try await gate.wait() }
        rig.delivery.script.update { $0.append { _ in .pathFailure("fetch_failed") } }
        await rig.start()

        window.setContinuedTask(true)
        await rig.engine.trigger(.userContinue)
        await eventually("entered backoff") { rig.sleeps.get() == [2_000] }
        XCTAssertTrue(window.isAcquired)

        rig.views.set([])
        rig.afterCycleHold.set(true)
        defer { rig.afterCycleGate.open() }

        let expireTask = Task {
            await BackgroundRun.expireContinued(engine: rig.engine, window: window)
        }
        await eventually("cycle released lease before afterCycle") { !window.isAcquired }

        let idleStarted = Locked(false)
        let idleViewTask = Task<EngineView, Never> {
            idleStarted.set(true)
            await rig.engine.awaitIdle()
            return await rig.engine.view
        }
        await eventually("idleViewTask started") { idleStarted.get() }
        _ = await rig.engine.view
        XCTAssertEqual(rig.afterCycles.get(), 0)
        rig.afterCycleGate.open()

        await expireTask.value
        let viewAtIdle = await idleViewTask.value

        XCTAssertFalse(
            rig.views.get().contains(where: { $0.state == .idle }),
            "stopCycle 收敛期间严禁发布瞬时 .idle 视图"
        )
        XCTAssertEqual(rig.views.get().last?.state, .waiting)
        XCTAssertEqual(rig.views.get().last?.waitReason, .executionBlocked)
        XCTAssertEqual(
            viewAtIdle.state,
            .waiting,
            "并发 awaitIdle 返回时必须已经看到 .waiting(.executionBlocked)，绝不能读到瞬时 .idle"
        )
        XCTAssertEqual(viewAtIdle.waitReason, .executionBlocked)
    }
}
#endif
