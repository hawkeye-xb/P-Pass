// 前台轻心跳测试（使用虚拟睡眠时钟与临时目录 SentinelStore）。
import Foundation
import XCTest
@testable import PPassCore

/// 虚拟时间的睡眠：`sleep` 挂起，`advance` 把时钟拨过去，到点的醒来；被取消的立刻抛。
final class ManualSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var now: Int64 = 0
    private var waiters: [UUID: (ms: Int64, deadline: Int64, cont: CheckedContinuation<Void, Error>)] = [:]

    /// 正在等 [ms] 毫秒的睡眠数。
    func pending(ms: Int64) -> Int { lock.lock(); defer { lock.unlock() }; return waiters.values.filter { $0.ms == ms }.count }
    var totalPending: Int { lock.lock(); defer { lock.unlock() }; return waiters.count }

    func sleep(_ ms: Int64) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled { lock.unlock(); c.resume(throwing: CancellationError()); return }
                waiters[id] = (ms, now + ms, c)
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let w = waiters.removeValue(forKey: id)
            lock.unlock()
            w?.cont.resume(throwing: CancellationError())
        }
    }

    func advance(_ ms: Int64) {
        lock.lock()
        now += ms
        let due = waiters.filter { $0.value.deadline <= now }
        due.keys.forEach { waiters.removeValue(forKey: $0) }
        lock.unlock()
        due.values.forEach { $0.cont.resume() }
    }
}

final class ForegroundHeartbeatTests: XCTestCase {
    private final class Rig: @unchecked Sendable {
        let tmp = TempDir()
        let desktop = FakeDesktop()
        let sleeper = ManualSleeper()
        let clock = ManualClock(5_000_000)
        let pairingId = Locked<String?>("e1")
        let wakes = Locked(0)
        let lost = Locked<[String]>([])
        let logger = RecordingLogger()
        let waitingForDesktop = Locked(false)
        let onReachableHook = Locked<(@Sendable () -> Void)?>(nil)
        lazy var sentinel = SentinelStore(directory: tmp.url, logger: logger)
        lazy var heartbeat = ForegroundHeartbeat(
            desktop: desktop, currentPairingId: { [pairingId] in pairingId.get() }, ledger: sentinel, now: clock.function,
            onReachable: { [wakes, onReachableHook] in
                wakes.update { $0 += 1 }
                onReachableHook.get()?()
            },
            onPairingLost: { [lost] pairingId, _ in lost.update { $0.append(pairingId) } },
            logger: logger,
            isWaitingForDesktop: { [waitingForDesktop] in waitingForDesktop.get() },
            sleep: { [sleeper] in try await sleeper.sleep($0) })
    }

    /// 给「不该发生」的断言留一点真实时间，让错发的那一拍有机会冒出来。
    private func settle() async { try? await Task.sleep(nanoseconds: 80_000_000) }

    func testStartBeatsImmediatelyThenEvery30Seconds() async {
        let r = Rig()
        r.heartbeat.start()
        await eventually("立即一拍") { r.desktop.helloCalls.get() == 1 }
        await eventually("在等下一拍") { r.sleeper.pending(ms: 30_000) == 1 }
        r.sleeper.advance(29_999)
        await settle()
        XCTAssertEqual(r.desktop.helloCalls.get(), 1, "29.999 秒还没到")
        r.sleeper.advance(1)
        await eventually("第 30 秒") { r.desktop.helloCalls.get() == 2 }
        await eventually("再次进入等待") { r.sleeper.pending(ms: 30_000) == 1 }
        r.sleeper.advance(30_000)
        await eventually("第 60 秒") { r.desktop.helloCalls.get() == 3 }
        r.heartbeat.stop()
    }

    func testStartIsIdempotent() async {
        let r = Rig()
        r.heartbeat.start()
        r.heartbeat.start()
        await eventually { r.desktop.helloCalls.get() == 1 }
        await settle()
        XCTAssertEqual(r.desktop.helloCalls.get(), 1)
        r.heartbeat.stop()
    }

    func testStopEndsTheLoopAndAFreshStartBeatsImmediatelyAgain() async {
        let r = Rig()
        r.heartbeat.start()
        await eventually { r.sleeper.pending(ms: 30_000) == 1 }
        r.heartbeat.stop()
        await eventually("挂起的等待被取消") { r.sleeper.pending(ms: 30_000) == 0 }
        r.sleeper.advance(120_000)
        await settle()
        XCTAssertEqual(r.desktop.helloCalls.get(), 1, "退后台后不再拍")
        r.heartbeat.start()
        await eventually("回前台立即拍") { r.desktop.helloCalls.get() == 2 }
        r.heartbeat.stop()
    }

    func testSuccessRecordsReachableAndWakesTheEngine() async throws {
        let r = Rig()
        try r.sentinel.recordUnreachable()
        r.heartbeat.start()
        await eventually { r.wakes.get() == 1 }
        XCTAssertEqual(r.sentinel.load(), SentinelState(lastReachableAt: 5_000_000, failedAttempts: 0, lastNotifiedAt: 0), "可达时间写入、失败计数清零")
        XCTAssertTrue(r.lost.get().isEmpty)
        r.heartbeat.stop()
    }

    func testRejectedAsNotPairedOrNotAuthorizedReportsPairingLostForThatPairingId() async throws {
        for key in ["not_paired", "pairing_mismatch"] {
            let r = Rig()
            r.desktop.helloResult.set(.failure(DesktopRejected(reason: DesktopReason(wire: key), method: "hello")))
            r.heartbeat.start()
            await eventually(key) { r.lost.get() == ["e1"] }
            await settle()
            XCTAssertEqual(r.wakes.get(), 0, "配对失效不叫醒引擎")
            XCTAssertEqual(r.sentinel.load(), SentinelState(), "既不记可达也不记不可达")
            r.heartbeat.stop()
        }
    }

    func testAnyOtherFailureCountsAsUnreachableAndNeverWakesTheEngine() async throws {
        let r = Rig()
        try r.sentinel.recordReachable(now: 42)
        r.desktop.helloResult.set(.failure(URLError(.cannotConnectToHost)))
        r.heartbeat.start()
        await eventually { r.sentinel.load().failedAttempts == 1 }
        XCTAssertEqual(r.sentinel.load().lastReachableAt, 42, "失败不动可达时间")
        XCTAssertEqual(r.wakes.get(), 0)
        XCTAssertTrue(r.lost.get().isEmpty)
        XCTAssertTrue(r.logger.contains("Heartbeat hello failed"), "失败要留日志，不静默")
        XCTAssertTrue(r.logger.contains("Heartbeat desktop unreachable (was unknown)"))

        // 桌面恢复：下一拍接上并叫醒。
        r.desktop.helloResult.set(.success(Hello(pairingId: "e1")))
        await eventually { r.sleeper.pending(ms: 30_000) == 1 }
        r.clock.now = 6_000_000
        r.sleeper.advance(30_000)
        await eventually("恢复后叫醒") { r.wakes.get() == 1 }
        XCTAssertTrue(r.logger.contains("Heartbeat desktop reachable (was unreachable)"), "状态变化留一行日志")
        XCTAssertEqual(r.sentinel.load(), SentinelState(lastReachableAt: 6_000_000, failedAttempts: 0, lastNotifiedAt: 0))
        r.heartbeat.stop()
    }

    func testAHelloThatNeverAnswersIsBoundedAndCountsAsUnreachable() async {
        let r = Rig()
        r.desktop.helloHang.set(true)
        r.heartbeat.start()
        await eventually("挂起的 hello") { r.desktop.helloCalls.get() == 1 && r.sleeper.pending(ms: 20_000) == 1 }
        r.sleeper.advance(20_000)
        await eventually("超时记不可达") { r.sentinel.load().failedAttempts == 1 }
        XCTAssertEqual(r.wakes.get(), 0)
        XCTAssertTrue(r.logger.contains("timed out"))
        r.heartbeat.stop()
    }

    func testARejectionOtherThanPairingLostStillMeansTheDesktopAnswered() async {
        let r = Rig()
        r.desktop.helloResult.set(.failure(DesktopRejected(reason: DesktopReason(wire: "bad_request"), method: "hello")))
        r.heartbeat.start()
        await eventually { r.wakes.get() == 1 }
        XCTAssertEqual(r.sentinel.load().lastReachableAt, 5_000_000)
        XCTAssertTrue(r.lost.get().isEmpty)
        r.heartbeat.stop()
    }

    func testNoValidPairingSkipsTheBeatWithoutTouchingTheNetwork() async {
        let r = Rig()
        r.pairingId.set(nil)
        r.heartbeat.start()
        await eventually("进入等待") { r.sleeper.pending(ms: 30_000) == 1 }
        await settle()
        XCTAssertEqual(r.desktop.helloCalls.get(), 0)
        XCTAssertEqual(r.sentinel.load(), SentinelState())
        r.heartbeat.stop()
    }

    func testAnAnswerThatArrivesAfterStopIsDiscarded() async {
        let r = Rig()
        r.desktop.helloHang.set(true)
        r.heartbeat.start()
        await eventually { r.desktop.helloCalls.get() == 1 }
        r.heartbeat.stop()
        r.desktop.releaseHello() // 应答在退后台之后才到
        await settle()
        XCTAssertEqual(r.wakes.get(), 0, "退后台后不叫醒引擎")
        XCTAssertEqual(r.sentinel.load(), SentinelState())
    }

    // MARK: #2553：切网打断旧死连接补拍 & 不可达等待期 5s 加密

    func test2553OnNetworkChangedInterruptsHangingHelloAndProbesWithShortDelays() async {
        let r = Rig()
        defer {
            r.desktop.releaseHello()
            r.heartbeat.stop()
            r.sleeper.advance(120_000)
        }
        r.desktop.helloHang.set(true)
        r.heartbeat.start()
        await eventually("旧 hello 挂起并挂 20s 超时", timeout: 1.5) {
            r.desktop.helloCalls.get() == 1 && r.sleeper.pending(ms: 20_000) == 1
        }
        guard r.desktop.helloCalls.get() == 1 && r.sleeper.pending(ms: 20_000) == 1 else { return }

        // 切网：立刻取消卡在旧死连接上的 20s hello，进入 1.5s 短补拍，不记旧超时失败。
        r.desktop.helloHang.set(false)
        r.desktop.helloResult.set(.failure(URLError(.cannotConnectToHost)))
        r.heartbeat.onNetworkChanged()
        await eventually("旧 20s 等待取消并进入 1.5s 补拍", timeout: 1.5) {
            r.sleeper.pending(ms: 20_000) == 0 && r.sleeper.pending(ms: 1_500) == 1
        }
        guard r.sleeper.pending(ms: 20_000) == 0 && r.sleeper.pending(ms: 1_500) == 1 else { return }
        XCTAssertEqual(r.sentinel.load().failedAttempts, 0, "被切网打断的旧 hello 不计失败")

        // 第 1 拍（1.5s）仍不可达 → 自动进入第 2 拍（4s）。
        r.sleeper.advance(1_500)
        await eventually("第 1 次短补拍执行并进入 4s 第 2 拍", timeout: 1.5) {
            r.desktop.helloCalls.get() == 2 && r.sleeper.pending(ms: 4_000) == 1
        }
        guard r.desktop.helloCalls.get() == 2 && r.sleeper.pending(ms: 4_000) == 1 else { return }
        XCTAssertEqual(r.wakes.get(), 0)

        // 第 2 拍（4s）连上桌面 → 立刻唤醒引擎并回落 30s 正常周期。
        r.desktop.helloResult.set(.success(Hello(pairingId: "e1")))
        r.sleeper.advance(4_000)
        await eventually("第 2 次短补拍可达唤醒引擎并回到 30s 周期", timeout: 1.5) {
            r.desktop.helloCalls.get() == 3 && r.wakes.get() == 1 && r.sleeper.pending(ms: 30_000) == 1
        }
        guard r.desktop.helloCalls.get() == 3 && r.wakes.get() == 1 && r.sleeper.pending(ms: 30_000) == 1 else { return }
        XCTAssertEqual(r.sentinel.load().lastReachableAt, 5_000_000)
        XCTAssertEqual(r.sleeper.pending(ms: 4_000), 0)

        r.heartbeat.stop()
        await eventually("stop 后无残留睡眠或任务泄漏", timeout: 1.5) { r.sleeper.totalPending == 0 }
    }

    func test2553OnNetworkChangedStopsRecoverySequenceOnceFirstProbeSucceeds() async {
        let r = Rig()
        defer {
            r.heartbeat.stop()
            r.sleeper.advance(120_000)
        }
        r.heartbeat.start()
        await eventually("首拍完成并进入 30s 睡眠", timeout: 1.5) {
            r.wakes.get() == 1 && r.sleeper.pending(ms: 30_000) == 1
        }
        guard r.wakes.get() == 1 && r.sleeper.pending(ms: 30_000) == 1 else { return }

        r.heartbeat.onNetworkChanged()
        await eventually("30s 睡眠被打断并切到 1.5s 补拍", timeout: 1.5) {
            r.sleeper.pending(ms: 30_000) == 0 && r.sleeper.pending(ms: 1_500) == 1
        }
        guard r.sleeper.pending(ms: 30_000) == 0 && r.sleeper.pending(ms: 1_500) == 1 else { return }

        r.sleeper.advance(1_500)
        await eventually("1.5s 首拍即成功，直接回到 30s 周期而不跑 4s 补拍", timeout: 1.5) {
            r.wakes.get() == 2 && r.sleeper.pending(ms: 30_000) == 1
        }
        XCTAssertEqual(r.sleeper.pending(ms: 4_000), 0)

        r.heartbeat.stop()
        await eventually("stop 后无残留睡眠", timeout: 1.5) { r.sleeper.totalPending == 0 }
    }

    func test2553OnNetworkChangedWhenStoppedIsNoOp() async {
        let r = Rig()
        defer {
            r.heartbeat.stop()
            r.sleeper.advance(120_000)
        }
        r.heartbeat.onNetworkChanged()
        await settle()
        XCTAssertEqual(r.desktop.helloCalls.get(), 0)
        XCTAssertEqual(r.sleeper.totalPending, 0)

        r.heartbeat.start()
        await eventually(timeout: 1.5) { r.sleeper.pending(ms: 30_000) == 1 }
        r.heartbeat.stop()
        await eventually(timeout: 1.5) { r.sleeper.totalPending == 0 }

        r.heartbeat.onNetworkChanged()
        await settle()
        XCTAssertEqual(r.desktop.helloCalls.get(), 1, "已 stop 时切网不得偷偷重启心跳")
        XCTAssertEqual(r.sleeper.totalPending, 0)
    }

    func test2553WaitingForDesktopUses5sIntervalAndFallsBackTo30sAfterRecovery() async {
        let r = Rig()
        defer {
            r.heartbeat.stop()
            r.sleeper.advance(120_000)
        }
        r.waitingForDesktop.set(true)
        r.desktop.helloResult.set(.failure(URLError(.cannotConnectToHost)))
        r.onReachableHook.set { r.waitingForDesktop.set(false) }

        r.heartbeat.start()
        await eventually("不可达等待期使用 5s 加密周期", timeout: 1.5) {
            r.desktop.helloCalls.get() == 1 && r.sleeper.pending(ms: 5_000) == 1
        }
        guard r.desktop.helloCalls.get() == 1 && r.sleeper.pending(ms: 5_000) == 1 else { return }
        XCTAssertEqual(r.sleeper.pending(ms: 30_000), 0)

        // 切网走完 [1.5s, 4s] 仍不可达 → 继续按 5s 等待期加密周期探活。
        r.heartbeat.onNetworkChanged()
        await eventually(timeout: 1.5) { r.sleeper.pending(ms: 1_500) == 1 }
        guard r.sleeper.pending(ms: 1_500) == 1 else { return }
        r.sleeper.advance(1_500)
        await eventually(timeout: 1.5) { r.desktop.helloCalls.get() == 2 && r.sleeper.pending(ms: 4_000) == 1 }
        guard r.desktop.helloCalls.get() == 2 && r.sleeper.pending(ms: 4_000) == 1 else { return }
        r.sleeper.advance(4_000)
        await eventually("短补拍走完仍不可达时衔接 5s 周期", timeout: 1.5) {
            r.desktop.helloCalls.get() == 3 && r.sleeper.pending(ms: 5_000) == 1
        }
        guard r.desktop.helloCalls.get() == 3 && r.sleeper.pending(ms: 5_000) == 1 else { return }

        // 下一拍桌面恢复，onReachable 清掉等待态 → 自动回落 30s 周期。
        r.desktop.helloResult.set(.success(Hello(pairingId: "e1")))
        r.sleeper.advance(5_000)
        await eventually("恢复后回落 30s 周期", timeout: 1.5) {
            r.wakes.get() == 1 && r.sleeper.pending(ms: 30_000) == 1
        }
        XCTAssertEqual(r.sleeper.pending(ms: 5_000), 0)

        r.heartbeat.stop()
        await eventually("stop 后无任务或睡眠泄漏", timeout: 1.5) { r.sleeper.totalPending == 0 }
    }
}
