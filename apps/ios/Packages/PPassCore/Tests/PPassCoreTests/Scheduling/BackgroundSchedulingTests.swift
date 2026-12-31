// BGProcessingTask 唤醒计划、执行窗口与后台运行测试。
import Foundation
import XCTest
@testable import PPassCore
#if canImport(BackgroundTasks) && canImport(UIKit)
import BackgroundTasks
@testable import PPassBackgroundTasks
#endif

final class BackgroundSchedulingTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    /// 没有任何等待时挂的是 5 小时周期兜底：要网、不要求插电（理由见 BackgroundWakePlanner 文件头）。
    func testTheDefaultRequestIsTheFiveHourFallbackWithoutPower() {
        let spec = BackgroundWakePlanner.next(BackgroundWakePlan(), now: t0)
        XCTAssertEqual(spec.identifier, "com.hawkeyexb.ppass.backup")
        XCTAssertEqual(spec.reason, .periodic)
        XCTAssertEqual(spec.earliestBeginDate, t0.addingTimeInterval(5 * 3600))
        XCTAssertTrue(spec.requiresNetworkConnectivity)
        XCTAssertFalse(spec.requiresExternalPower)
    }

    /// 约束唤醒优先：Wi‑Fi → 尽快、要网、不要求插电；电量 → 要插电（iOS 能表达的最接近「电量不低」的条件）。
    func testConstraintWakesTakePriority() {
        let wifi = BackgroundWakePlanner.next(BackgroundWakePlan(probeRung: 0, probeAnchor: t0.timeIntervalSince1970, constraint: "WIFI"), now: t0)
        XCTAssertEqual(wifi.reason, .constraintsMet)
        XCTAssertNil(wifi.earliestBeginDate)
        XCTAssertFalse(wifi.requiresExternalPower)
        let battery = BackgroundWakePlanner.next(BackgroundWakePlan(constraint: "BATTERY"), now: t0)
        XCTAssertTrue(battery.requiresExternalPower)
    }

    /// 探测梯：10 / 20 / 40 / 80 分钟（与 Android 同值），每跑一拍走下一拍，4 拍走完回到周期兜底。
    func testTheProbeLadderWalksFourRungsThenFallsBackToPeriodic() {
        var plan = BackgroundWakePlan(probeRung: 0, probeAnchor: t0.timeIntervalSince1970)
        var now = t0
        var delays: [TimeInterval] = []
        for _ in 0..<4 {
            let spec = BackgroundWakePlanner.next(plan, now: now)
            XCTAssertEqual(spec.reason, .unreachableProbe)
            XCTAssertFalse(spec.requiresExternalPower)
            delays.append(spec.earliestBeginDate!.timeIntervalSince(now))
            now = spec.earliestBeginDate!
            plan = BackgroundWakePlanner.afterRun(plan, ran: .unreachableProbe, now: now)
        }
        XCTAssertEqual(delays, [600, 1200, 2400, 4800])
        XCTAssertNil(plan.probeRung)
        XCTAssertEqual(BackgroundWakePlanner.next(plan, now: now).reason, .periodic)
    }

    /// 引擎登记的唤醒合进计划、落盘、重新挂请求；梯子没走完不重排（KEEP）；成功时撤梯子；计划跨「进程重启」读回。
    func testThePlannedSchedulerMergesEngineWakesAndPersists() {
        let dir = TempDir()
        let submitter = RecordingSubmitter()
        let clock = Locked(t0)
        let s = PlannedWakeScheduler(directory: dir.url, submitter: submitter, logger: NoopLogger(), now: { clock.get() })
        s.ensureScheduled()
        XCTAssertEqual(submitter.last?.reason, .periodic)
        s.scheduleUnreachableProbes()
        XCTAssertEqual(submitter.last?.reason, .unreachableProbe)
        XCTAssertEqual(submitter.last?.earliestBeginDate, t0.addingTimeInterval(600))
        clock.set(t0.addingTimeInterval(300))
        s.scheduleUnreachableProbes()
        XCTAssertEqual(submitter.last?.earliestBeginDate, t0.addingTimeInterval(600), "梯子没走完不重排")
        let reborn = PlannedWakeScheduler(directory: dir.url, submitter: submitter, logger: NoopLogger(), now: { clock.get() })
        XCTAssertEqual(reborn.plan.probeRung, 0, "后台启动是新进程：计划要从盘上读回")
        reborn.scheduleWhenConditionsMet(.wifi)
        XCTAssertEqual(submitter.last?.reason, .constraintsMet)
        reborn.didRun(.constraintsMet)
        XCTAssertEqual(submitter.last?.reason, .unreachableProbe, "约束用掉之后回到梯子")
        reborn.cancelUnreachableProbes()
        XCTAssertEqual(submitter.last?.reason, .periodic)
        reborn.scheduleWhenConditionsMet(.desktopUnreachable)
        XCTAssertEqual(submitter.last?.reason, .periodic, "只有 Wi‑Fi / 电量是约束唤醒")
        reborn.stop()
        XCTAssertEqual(submitter.cancels.get(), 1)
        XCTAssertEqual(reborn.plan, BackgroundWakePlan())
    }

    /// 系统拒绝提交（模拟器 / 没开后台 App 刷新）：不抛、说实话（日志），前台补捞照常。
    func testARefusedSubmitIsLoggedNotThrown() {
        let dir = TempDir()
        let submitter = RecordingSubmitter()
        submitter.refuse.set(true)
        let logger = RecordingLogger()
        PlannedWakeScheduler(directory: dir.url, submitter: submitter, logger: logger).ensureScheduled()
        XCTAssertTrue(logger.contains("submit refused"))
    }

    /// 执行窗口：前台 / 收尾时间 / 后台任务任一开着才持有；全部关掉之后 isHeld 立即为 false（C-07 每张前重检会退出）。
    func testTheExecutionWindowIsHeldOnlyWhileSomeTimeIsOpen() async {
        let w = ExecutionWindow()
        let none = await w.acquire()
        XCTAssertFalse(none)
        w.setAppActive(true)
        let fg = await w.acquire()
        XCTAssertTrue(fg)
        XCTAssertTrue(w.isHeld())
        w.setAppActive(false)
        w.setFinishingTime(true)
        XCTAssertTrue(w.isHeld(), "退到后台但还有收尾时间")
        w.setFinishingTime(false)
        XCTAssertFalse(w.isHeld())
    }

    /// 夜间插电通道（#2203）：仅 `hasBacklog == true` 时生成 nightly 请求（requiresExternalPower/Network 恒为 true），
    /// 且白天通道行为完全隔离（仅电量约束要求外部供电）。
    func testNightlySpecTracksBacklogAndStaysIsolatedFromDaytimeChannel() {
        XCTAssertNil(BackgroundWakePlanner.nightlySpec(BackgroundWakePlan(), now: t0))

        let withBacklog = BackgroundWakePlan(probeRung: 0, probeAnchor: t0.timeIntervalSince1970, constraint: "WIFI", hasBacklog: true)
        let nightly = BackgroundWakePlanner.nightlySpec(withBacklog, now: t0)
        XCTAssertEqual(nightly?.identifier, "com.hawkeyexb.ppass.backup.nightly")
        XCTAssertNil(nightly?.earliestBeginDate)
        XCTAssertEqual(nightly?.requiresExternalPower, true)
        XCTAssertEqual(nightly?.requiresNetworkConnectivity, true)
        XCTAssertEqual(nightly?.reason, .periodic)

        let daytimeWifi = BackgroundWakePlanner.next(withBacklog, now: t0)
        XCTAssertEqual(daytimeWifi.identifier, "com.hawkeyexb.ppass.backup")
        XCTAssertEqual(daytimeWifi.reason, .constraintsMet)
        XCTAssertFalse(daytimeWifi.requiresExternalPower, "有积压也不能把白天 Wi-Fi 通道改成必须插电")

        let daytimeProbe = BackgroundWakePlanner.next(BackgroundWakePlan(probeRung: 1, probeAnchor: t0.timeIntervalSince1970, hasBacklog: true), now: t0)
        XCTAssertEqual(daytimeProbe.identifier, "com.hawkeyexb.ppass.backup")
        XCTAssertFalse(daytimeProbe.requiresExternalPower, "白天探测梯保持不要求插电")

        let daytimePeriodic = BackgroundWakePlanner.next(BackgroundWakePlan(hasBacklog: true), now: t0)
        XCTAssertEqual(daytimePeriodic.identifier, "com.hawkeyexb.ppass.backup")
        XCTAssertFalse(daytimePeriodic.requiresExternalPower, "白天 5h 周期兜底保持不要求插电")

        let daytimeBattery = BackgroundWakePlanner.next(BackgroundWakePlan(constraint: "BATTERY", hasBacklog: true), now: t0)
        XCTAssertTrue(daytimeBattery.requiresExternalPower, "白天仅电量约束要求插电")
    }

    /// 兼容旧版 `background-wakes.json`：缺少 `hasBacklog` 字段时解码成功且默认 `false`，不误挂 nightly。
    func testLegacyWakePlanJsonWithoutHasBacklogDecodesAsFalse() throws {
        let dir = TempDir()
        let legacyJSON = #"{"probeRung":2,"probeAnchor":1800000000,"constraint":"WIFI"}"#
        dir.write(PlannedWakeScheduler.fileName, legacyJSON)
        let submitter = RecordingSubmitter()
        let scheduler = PlannedWakeScheduler(directory: dir.url, submitter: submitter, logger: NoopLogger(), now: { self.t0 })

        let plan = scheduler.plan
        XCTAssertEqual(plan.probeRung, 2)
        XCTAssertEqual(plan.probeAnchor, 1_800_000_000)
        XCTAssertEqual(plan.constraint, "WIFI")
        XCTAssertFalse(plan.hasBacklog)

        scheduler.ensureScheduled()
        XCTAssertEqual(submitter.submitted.get().map(\.identifier), [BackgroundWakePlanner.identifier])
    }

    /// 积压驱动 nightly 提交、跨进程持久化、清零即撤销且后续不再重挂；stop() 全量撤单。
    func testSchedulerSubmitsNightlyOnBacklogAndCancelsWhenCleared() {
        let dir = TempDir()
        let submitter = RecordingSubmitter()
        let scheduler = PlannedWakeScheduler(directory: dir.url, submitter: submitter, logger: NoopLogger(), now: { self.t0 })

        scheduler.ensureScheduled()
        XCTAssertEqual(submitter.submitted.get().map(\.identifier), [BackgroundWakePlanner.identifier])

        scheduler.setBacklog(true)
        XCTAssertTrue(scheduler.plan.hasBacklog)
        let nightlySpecs = submitter.submitted.get().filter { $0.identifier == BackgroundWakePlanner.nightlyIdentifier }
        XCTAssertEqual(nightlySpecs.count, 1)
        XCTAssertEqual(nightlySpecs.first?.requiresExternalPower, true)
        XCTAssertEqual(nightlySpecs.first?.requiresNetworkConnectivity, true)

        // 重复 setBacklog(true) 幂等不刷盘不重提
        scheduler.setBacklog(true)
        XCTAssertEqual(submitter.submitted.get().filter { $0.identifier == BackgroundWakePlanner.nightlyIdentifier }.count, 1)

        // 模拟后台新进程读回计划：ensureScheduled 同步重挂白天与 nightly 双通道
        let reborn = PlannedWakeScheduler(directory: dir.url, submitter: submitter, logger: NoopLogger(), now: { self.t0 })
        XCTAssertTrue(reborn.plan.hasBacklog)
        reborn.ensureScheduled()
        XCTAssertEqual(submitter.submitted.get().suffix(2).map(\.identifier), [BackgroundWakePlanner.identifier, BackgroundWakePlanner.nightlyIdentifier])

        // 积压清零：显式取消 nightly，后续 ensureScheduled / didRun 不再重挂 nightly
        reborn.setBacklog(false)
        XCTAssertFalse(reborn.plan.hasBacklog)
        XCTAssertEqual(submitter.cancelledIdentifiers.get(), [BackgroundWakePlanner.nightlyIdentifier])
        let beforeReschedule = submitter.submitted.get().count
        reborn.ensureScheduled()
        reborn.didRun(.periodic)
        let afterSpecs = Array(submitter.submitted.get().dropFirst(beforeReschedule))
        XCTAssertEqual(afterSpecs.map(\.identifier), [BackgroundWakePlanner.identifier, BackgroundWakePlanner.identifier])
        XCTAssertFalse(afterSpecs.contains { $0.identifier == BackgroundWakePlanner.nightlyIdentifier })

        reborn.stop()
        XCTAssertEqual(submitter.cancels.get(), 1)
    }

    /// 路径 A（#2204）：持续后台任务通配符前缀与动态唯一标识格式校验。
    func testContinuedIdentifierPrefixAndUniqueGeneration() {
        XCTAssertEqual(BackgroundWakePlanner.continuedIdentifierPrefix, "com.hawkeyexb.ppass.continued.")
        XCTAssertEqual(BackgroundWakePlanner.continuedIdentifierWildcard, "com.hawkeyexb.ppass.continued.*")
        let id1 = BackgroundWakePlanner.makeContinuedIdentifier()
        let id2 = BackgroundWakePlanner.makeContinuedIdentifier()
        XCTAssertTrue(id1.hasPrefix("com.hawkeyexb.ppass.continued."))
        XCTAssertTrue(id2.hasPrefix("com.hawkeyexb.ppass.continued."))
        XCTAssertNotEqual(id1, id2, "每次提交必须生成唯一 identifier，避免二次注册冲突")
    }

    /// 路径 A（#2204）：ExecutionWindow.continuedTask 并入 open()、放行手选、解除 photosOnly，
    /// 且经 observeLease 通知 ProviderIdleParker 保持 QUIC 端点活跃。
    func testContinuedWindowOpensLeaseNotifiesObserverAndDisablesPhotosOnly() async {
        let w = ExecutionWindow()
        let observed = Locked<[Bool]>([])
        w.observeLease { held in observed.update { $0.append(held) } }

        XCTAssertFalse(w.hasContinuedTask)
        XCTAssertFalse(w.allowsPickedInBackground)
        XCTAssertFalse(w.hasExecutionTime)

        w.setContinuedTask(true)
        XCTAssertTrue(w.hasContinuedTask)
        XCTAssertTrue(w.allowsPickedInBackground)
        XCTAssertTrue(w.hasExecutionTime)
        XCTAssertEqual(w.openSourcesExceptShort, ["continued"])

        w.setShortTask(true)
        XCTAssertFalse(w.photosOnly, "持续后台窗口活跃时允许传大视频，不得降级为 photosOnly")
        w.setShortTask(false)

        let acquired = await w.acquire()
        XCTAssertTrue(acquired)
        XCTAssertTrue(w.isHeld())
        XCTAssertEqual(observed.get(), [true], "observeLease 必须回报 held=true 以阻止 ProviderIdleParker 回收 QUIC 端点")

        w.setContinuedTask(false)
        XCTAssertFalse(w.hasContinuedTask)
        XCTAssertFalse(w.allowsPickedInBackground)
        XCTAssertFalse(w.isHeld())
        w.release()
        XCTAssertEqual(observed.get(), [true, false], "释放后 observeLease 回报 held=false 恢复正常回收")
    }

    /// 路径 A（#2204 / #2423）：严格当前前台明确用户发起门控——`.background` 切后台、自动备份轮次、纯后台静默唤醒与非前台场景恒禁止提交持续后台任务。
    func testContinuedBackupPolicyStrictlyBlocksBackgroundAndSilentWakes() {
        let fgRunning = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 3, processingPicked: false, hasOpenPicked: false)
        let fgPicked = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
        let fgIdle = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .idle, pending: 0, processingPicked: false, hasOpenPicked: false)
        let bgRunning = ContinuedBackupContext(isForeground: false, isPaired: true, phase: .running, pending: 5, processingPicked: true, hasOpenPicked: true)
        let unpairedFg = ContinuedBackupContext(isForeground: true, isPaired: false, phase: .running, pending: 5, processingPicked: true, hasOpenPicked: true)

        // 1. 纯后台静默唤醒与切后台过渡（不复用过期前台标志且不放行自动轮次）：任何上下文均禁止提交。
        for origin in [ContinuedBackupOrigin.backgroundSilentWake, .foregroundEnteringBackground] {
            for ctx in [fgRunning, fgPicked, fgIdle, bgRunning, unpairedFg] {
                XCTAssertFalse(ContinuedBackupPolicy.shouldSubmit(origin: origin, context: ctx), "\(origin) 绝不可提交持续任务")
            }
        }

        // 2. 非前台或未配对：全部路径均禁止提交。
        for origin in [ContinuedBackupOrigin.foregroundPicked, .foregroundUserAction, .foregroundEnteringBackground] {
            XCTAssertFalse(ContinuedBackupPolicy.shouldSubmit(origin: origin, context: bgRunning), "非前台绝不可提交 \(origin)")
            XCTAssertFalse(ContinuedBackupPolicy.shouldSubmit(origin: origin, context: unpairedFg), "未配对绝不可提交 \(origin)")
        }

        // 3. 两条当前前台用户明确发起路径精确放行。
        XCTAssertTrue(ContinuedBackupPolicy.shouldSubmit(origin: .foregroundPicked, context: fgPicked))
        XCTAssertFalse(ContinuedBackupPolicy.shouldSubmit(origin: .foregroundPicked, context: fgIdle), "无待传手选不提交")
        XCTAssertTrue(ContinuedBackupPolicy.shouldSubmit(origin: .foregroundUserAction, context: fgIdle))
        XCTAssertTrue(ContinuedBackupPolicy.shouldSubmit(origin: .foregroundUserAction, context: fgRunning))
    }

    /// 路径 A（#2204）：细粒度进度换算单调递增（单条大视频 iCloud 拉取 + QUIC 分片发送不断推进防 stalled）、节流 updateTitle 且文案严格脱敏。
    func testContinuedProgressTrackerAdvancesMonotonicallyAcrossICloudAndQuicAndHidesSensitiveNames() {
        let tracker = ContinuedBackupProgressTracker(initialTotalItems: 1, titleThrottleInterval: 1.0)
        let sampleFileName = "IMG_PASSPORT_2026.MOV"
        let sampleMediaId = "family-album-01"
        let totalBytes: Int64 = 500 * 1024 * 1024
        var t = t0

        // 阶段 1：iCloud 拉取 0% -> 25% -> 50% -> 100%
        var units: [Int64] = []
        for f in [0.0, 0.25, 0.5, 1.0] {
            let u = tracker.update(
                snapshot: ContinuedBackupSnapshot(
                    completedItems: 0,
                    totalItems: 1,
                    fetching: FetchingItem(mediaId: sampleMediaId, fileName: sampleFileName, fromICloud: true, fraction: f),
                    current: nil
                ),
                now: t
            )
            XCTAssertEqual(u.totalUnitCount, 1_000)
            units.append(u.completedUnitCount)
            let copy = ContinuedBackupCopy.defaultFormat(u.display)
            XCTAssertFalse(copy.title.contains(sampleFileName))
            XCTAssertFalse(copy.subtitle.contains(sampleFileName))
            XCTAssertFalse(copy.subtitle.contains(sampleMediaId))
            t = t.addingTimeInterval(0.2)
        }
        XCTAssertEqual(units, [0, 75, 150, 300], "iCloud 拉取阶段应占 0...300 且严格单调递增")

        // 阶段切换瞬间（fetching 结束、current 尚未就位）：进度绝不倒退。
        let gap = tracker.update(snapshot: ContinuedBackupSnapshot(completedItems: 0, totalItems: 1), now: t)
        XCTAssertEqual(gap.completedUnitCount, 300)

        // 阶段 2：QUIC 分片发送 0 -> 25% -> 50% -> 90% -> 100%（应在 300...920 持续递增，封顶 920 等待电脑回执）
        var sendUnits: [Int64] = []
        var titleUpdates = 0
        for ratio in [0.0, 0.25, 0.5, 0.9, 1.0] {
            let sent = Int64(Double(totalBytes) * ratio)
            let u = tracker.update(
                snapshot: ContinuedBackupSnapshot(
                    completedItems: 0,
                    totalItems: 1,
                    fetching: nil,
                    current: CurrentItem(orderId: 99, fileName: sampleFileName, bytesSent: sent, totalBytes: totalBytes)
                ),
                now: t
            )
            sendUnits.append(u.completedUnitCount)
            if u.shouldUpdateTitle { titleUpdates += 1 }
            t = t.addingTimeInterval(0.3) // 小于 1.0s，验证节流生效
        }
        XCTAssertEqual(sendUnits, [300, 455, 610, 858, 920], "QUIC 发送阶段应在 300...920 单调递增并封顶 920")
        XCTAssertLessThan(titleUpdates, sendUnits.count, "短于节流窗口的连续百分比变化必须节流 updateTitle")

        let done = tracker.completeAll()
        XCTAssertEqual(done.totalUnitCount, 1_000)
        XCTAssertEqual(done.completedUnitCount, 1_000)
    }

    /// 多项混合批次（本地 + iCloud）：总单位 = totalItems * 1000，切项立刻刷新标题且全程单调。
    func testContinuedProgressTrackerMultiItemBatchAndItemSwitch() {
        let tracker = ContinuedBackupProgressTracker(initialTotalItems: 2, titleThrottleInterval: 10.0)
        let u1 = tracker.update(
            snapshot: ContinuedBackupSnapshot(
                completedItems: 0,
                totalItems: 2,
                current: CurrentItem(orderId: 1, fileName: "a.jpg", bytesSent: 500, totalBytes: 1_000)
            ),
            now: t0
        )
        XCTAssertEqual(u1.totalUnitCount, 2_000)
        XCTAssertEqual(u1.completedUnitCount, 460)
        XCTAssertEqual(u1.display, ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 2, percent: 23))
        XCTAssertTrue(u1.shouldUpdateTitle)

        // 0.1s 后切到第 2 项：即便在节流间隔内，项序号变了也立即允许更新标题。
        let u2 = tracker.update(
            snapshot: ContinuedBackupSnapshot(
                completedItems: 1,
                totalItems: 2,
                current: CurrentItem(orderId: 2, fileName: "b.mov", bytesSent: 250, totalBytes: 1_000)
            ),
            now: t0.addingTimeInterval(0.1)
        )
        XCTAssertEqual(u2.completedUnitCount, 1_230)
        XCTAssertEqual(u2.display, ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 2, percent: 61))
        XCTAssertTrue(u2.shouldUpdateTitle, "项序号切换时应立即刷新锁屏副标题")
    }

    /// #2423：终态分类与未启动 `pending` 撤单策略必须穷尽全量 WaitReason，既不误报红叹号也不误撤待接力队列。
    func testContinuedBackupPolicyOutcomeAndShouldCancelPending() {
        let nonFaultWaits: Set<WaitReason> = [.wifi, .battery, .desktopUnreachable, .disabled]
        for reason in WaitReason.allCases {
            let view = EngineView(state: .waiting, waitReason: reason)
            let outcome = ContinuedBackupPolicy.outcome(for: view)
            if nonFaultWaits.contains(reason) {
                XCTAssertEqual(outcome, .waitingNonFault(reason), "\(reason.rawValue) 属于非故障策略或瞬时网络等待，应干净收口")
                XCTAssertTrue(outcome.taskSucceeded)
            } else {
                XCTAssertEqual(outcome, .failed(reason), "\(reason.rawValue) 属于故障或租约受阻，必须报失败")
                XCTAssertFalse(outcome.taskSucceeded)
            }
        }
        // #2554：瞬时网络等待 .desktopUnreachable 按非故障等待安静收口（success: true），避免灵动岛假性黄叹号；
        // iCloud 拉取失败与存储/权限/配对故障仍报 .failed（success: false）
        XCTAssertEqual(ContinuedBackupPolicy.outcome(for: EngineView(state: .waiting, waitReason: .desktopUnreachable)), .waitingNonFault(.desktopUnreachable))
        XCTAssertTrue(ContinuedBackupPolicy.outcome(for: EngineView(state: .waiting, waitReason: .desktopUnreachable)).taskSucceeded)
        XCTAssertEqual(ContinuedBackupPolicy.outcome(for: EngineView(state: .waiting, waitReason: .desktopUnreachable), hasOpenPicked: true), .waitingRequiresForeground(.desktopUnreachable))
        XCTAssertTrue(ContinuedBackupPolicy.outcome(for: EngineView(state: .waiting, waitReason: .desktopUnreachable), hasOpenPicked: true).taskSucceeded)
        XCTAssertEqual(ContinuedBackupPolicy.outcome(for: EngineView(state: .waiting, waitReason: .originalUnavailable)), .failed(.originalUnavailable))
        XCTAssertFalse(ContinuedBackupPolicy.outcome(for: EngineView(state: .waiting, waitReason: .originalUnavailable)).taskSucceeded)
        XCTAssertEqual(ContinuedBackupPolicy.outcome(for: EngineView(state: .waiting, waitReason: .desktopStorageFull)), .failed(.desktopStorageFull))
        XCTAssertFalse(ContinuedBackupPolicy.outcome(for: EngineView(state: .waiting, waitReason: .desktopStorageFull)).taskSucceeded)

        XCTAssertEqual(ContinuedBackupPolicy.outcome(for: EngineView(state: .idle)), .completed)
        XCTAssertTrue(ContinuedBackupPolicy.outcome(for: EngineView(state: .idle)).taskSucceeded)
        XCTAssertEqual(ContinuedBackupPolicy.outcome(for: EngineView(state: .paused)), .pausedByUser)
        XCTAssertTrue(ContinuedBackupPolicy.outcome(for: EngineView(state: .paused)).taskSucceeded)
        XCTAssertEqual(ContinuedBackupPolicy.outcome(for: EngineView(state: .waiting, waitReason: nil)), .failed(nil))
        XCTAssertEqual(ContinuedBackupPolicy.outcome(for: EngineView(state: .running)), .failed(nil))

        // shouldCancelPending 判定
        XCTAssertNil(ContinuedBackupPolicy.shouldCancelPending(view: EngineView(state: .running), hasOpenPicked: false))
        XCTAssertNil(ContinuedBackupPolicy.shouldCancelPending(view: EngineView(state: .running), hasOpenPicked: true))
        XCTAssertEqual(ContinuedBackupPolicy.shouldCancelPending(view: EngineView(state: .idle), hasOpenPicked: false), .completed)
        XCTAssertNil(ContinuedBackupPolicy.shouldCancelPending(view: EngineView(state: .idle), hasOpenPicked: true), "切后台暂时打断手选时必须保留 pending 等待接力")
        XCTAssertEqual(ContinuedBackupPolicy.shouldCancelPending(view: EngineView(state: .paused), hasOpenPicked: false), .pausedByUser)
        XCTAssertEqual(ContinuedBackupPolicy.shouldCancelPending(view: EngineView(state: .paused), hasOpenPicked: true), .pausedByUser)
        XCTAssertNil(ContinuedBackupPolicy.shouldCancelPending(view: EngineView(state: .waiting, waitReason: .executionBlocked), hasOpenPicked: false), "宽限期到期转 executionBlocked 时必须保留 pending 等待 handleLaunch 接力")
        XCTAssertEqual(ContinuedBackupPolicy.shouldCancelPending(view: EngineView(state: .waiting, waitReason: .wifi), hasOpenPicked: false), .waitingNonFault(.wifi))
        XCTAssertEqual(ContinuedBackupPolicy.shouldCancelPending(view: EngineView(state: .waiting, waitReason: .wifi), hasOpenPicked: false, hasOpenPickedForWaiting: true), .waitingRequiresForeground(.wifi))
        XCTAssertEqual(ContinuedBackupPolicy.shouldCancelPending(view: EngineView(state: .waiting, waitReason: .desktopUnreachable), hasOpenPicked: false), .waitingNonFault(.desktopUnreachable))
    }

    /// #2427 R10 (#5)：未显式实现批次代次校验的 `PickedStore` 默认扩展必须 fail-closed（返回 false / nil），绝不放行限定手选接力。
    func testPickedStoreDefaultGenerationQueriesFailClosed() {
        struct LegacyPayload: PickedPayload {}
        struct LegacyUnscopedPickedStore: PickedStore {
            func hasOpen() -> Bool { true }
            func nextOpen() -> PickedItem? { PickedItem(id: 1, fileName: "legacy.jpg", mimeType: "image/jpeg", payload: LegacyPayload()) }
            func mark(_ id: Int64, _ state: PickedState) {}
        }

        let store: PickedStore = LegacyUnscopedPickedStore()
        XCTAssertTrue(store.hasOpen())
        XCTAssertNotNil(store.nextOpen())
        XCTAssertFalse(store.hasOpen(inBatchGeneration: 1))
        XCTAssertNil(store.nextOpen(inBatchGeneration: 1))
        XCTAssertFalse(store.hasOpen(inBatchGenerations: [1, 2]))
        XCTAssertNil(store.nextOpen(inBatchGenerations: [1, 2]))
    }

    /// #2427 R10 (#6)：`ContinuedLeaseToken` 必须绑定窗口实例身份，窗口 A 的令牌传入窗口 B 的 `closeContinuedTaskLease` 一律返回 false 且不影响 B。
    func testExecutionWindowLeaseTokenRejectsClosingLeaseOnAnotherWindow() {
        let windowA = ExecutionWindow()
        let windowB = ExecutionWindow()
        let tokenA = windowA.openContinuedTaskLease()
        let tokenB = windowB.openContinuedTaskLease()

        XCTAssertFalse(windowB.closeContinuedTaskLease(tokenA), "外部窗口 A 的租约令牌绝不得关闭窗口 B 的租约")
        XCTAssertTrue(windowB.hasContinuedTask)
        XCTAssertTrue(windowA.hasContinuedTask)

        XCTAssertTrue(windowB.closeContinuedTaskLease(tokenB))
        XCTAssertFalse(windowB.hasContinuedTask)
        XCTAssertTrue(windowA.hasContinuedTask)

        XCTAssertTrue(windowA.closeContinuedTaskLease(tokenA))
        XCTAssertFalse(windowA.hasContinuedTask)
    }

    func testContinuedInterruptedHistoryDoesNotFailAutoBackup() {
        let idle = EngineView(state: .idle, doneThisRound: 1)
        var batch = PickedBatchSummary(total: 1, delivered: 0, alreadyThere: 0, failed: 0, interrupted: true)
        XCTAssertEqual(batch.open, 1)
        let result = ContinuedBackupPolicy.outcome(for: idle, trackedPicked: batch)
        XCTAssertEqual(result, .completed)
        XCTAssertTrue(result.taskSucceeded)
        XCTAssertEqual(ContinuedBackupPolicy.shouldCancelPending(
            view: idle, hasOpenPicked: false, trackedPicked: batch
        ), .completed)
        XCTAssertEqual(ContinuedBackupSnapshot.from(view: idle, picked: batch, includeSettledPicked: true),
                       ContinuedBackupSnapshot.from(view: idle))
        let wifi = EngineView(state: .waiting, waitReason: .wifi)
        XCTAssertEqual(ContinuedBackupPolicy.outcome(for: wifi, trackedPicked: batch), .waitingNonFault(.wifi))

        batch.interrupted = false
        let unfinished = ContinuedBackupPolicy.outcome(for: idle, trackedPicked: batch)
        XCTAssertEqual(unfinished, .failed(nil))
        XCTAssertFalse(unfinished.taskSucceeded)
        XCTAssertEqual(ContinuedBackupPolicy.shouldCancelPending(
            view: idle, hasOpenPicked: false, trackedPicked: batch
        ), .failed(nil))
        batch.failed = 1
        XCTAssertEqual(ContinuedBackupPolicy.outcome(for: idle, trackedPicked: batch), .failed(nil))
        batch.interrupted = true
        XCTAssertEqual(ContinuedBackupPolicy.outcome(for: idle, trackedPicked: batch), .completed)
    }

    func testContinuedFailureEndsProgressWithoutReportingCompletion() {
        let display = ContinuedBackupDisplay.terminal(for: .failed(nil), totalItems: 2, currentItemIndex: 2, percent: 50)
        XCTAssertEqual(display?.phase, .paused)
        XCTAssertEqual(display?.percent, 50)
    }

    /// #2427 R10 (#8)：手选待传因 Wi-Fi / 电量条件进入等待时必须归类为 `.waitingRequiresForeground`，不承诺普通后台自动继续；仅自动待办时保持 `.waitingNonFault`。
    func testContinuedBackupPolicyDistinguishesWaitingWithOpenPickedFromAutoWait() {
        let pickedSummary = PickedBatchSummary(total: 2, delivered: 1, alreadyThere: 0, failed: 0, interrupted: false)
        let wifiWaitView = EngineView(state: .waiting, waitReason: .wifi, pending: 0, doneThisRound: 0)

        let pickedWifi = ContinuedBackupPolicy.outcome(for: wifiWaitView, trackedPicked: pickedSummary, hasOpenPicked: true)
        XCTAssertEqual(pickedWifi, .waitingRequiresForeground(.wifi))
        XCTAssertTrue(pickedWifi.taskSucceeded)
        let pickedDisplay = ContinuedBackupDisplay.terminal(for: pickedWifi, totalItems: 2, currentItemIndex: 2, percent: 50)
        XCTAssertEqual(pickedDisplay?.phase, .waitingRequiresForeground)
        XCTAssertEqual(pickedDisplay.map(ContinuedBackupCopy.defaultFormat)?.subtitle, "Return to P-Pass to resume")

        let autoOnlyWifi = ContinuedBackupPolicy.outcome(for: EngineView(state: .waiting, waitReason: .wifi, pending: 5), trackedPicked: nil, hasOpenPicked: false)
        XCTAssertEqual(autoOnlyWifi, .waitingNonFault(.wifi))
        let autoDisplay = ContinuedBackupDisplay.terminal(for: autoOnlyWifi, totalItems: 5, currentItemIndex: 1, percent: 20)
        XCTAssertEqual(autoDisplay?.phase, .waiting)
        XCTAssertEqual(autoDisplay.map(ContinuedBackupCopy.defaultFormat)?.subtitle, "Will resume automatically when ready")
    }

    /// #2427 R10 (#9)：纯手选工作范围（`.pickedOnly`）下，进度快照与跟踪器绝不叠加自动待办或完成数。
    func testContinuedBackupProgressTrackerPickedOnlyScopeExcludesAutoBacklog() {
        let picked = PickedBatchSummary(total: 1, delivered: 0, alreadyThere: 0, failed: 0, interrupted: false)
        let view = EngineView(state: .running, pending: 10, doneThisRound: 3, processingPicked: true)

        let snap = ContinuedBackupSnapshot.from(view: view, picked: picked, includeSettledPicked: true, scope: .pickedOnly)
        XCTAssertEqual(snap.totalItems, 1)
        XCTAssertEqual(snap.completedItems, 0)

        let tracker = ContinuedBackupProgressTracker(initialTotalItems: 1, initialSessionHadPicked: true, workScope: .pickedOnly, titleThrottleInterval: 0)
        let u1 = tracker.update(view: view, picked: picked)
        XCTAssertEqual(u1.display.totalItems, 1)
        XCTAssertEqual(u1.totalUnitCount, 1_000)

        let pickedDone = PickedBatchSummary(total: 1, delivered: 1, alreadyThere: 0, failed: 0, interrupted: false)
        _ = tracker.update(view: EngineView(state: .idle, pending: 10, doneThisRound: 3), picked: pickedDone)
        let done = tracker.completeAll()
        XCTAssertEqual(done.display.totalItems, 1)
        XCTAssertEqual(done.display.percent, 100)
        XCTAssertEqual(ContinuedBackupCopy.defaultFormat(done.display).subtitle, "Completed 1 of 1 · 100%")
    }
}

final class BackgroundRunTests: XCTestCase {

    /// 后台调度闭环：系统给到窗口 → 打开执行窗口 → 用计划里的原因叫醒引擎 → 跑完一轮 → 关窗口 → 重新挂下一条请求。
    func testABackgroundTaskRunsOneRoundInsideItsWindow() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let submitter = RecordingSubmitter()
        let scheduler = PlannedWakeScheduler(directory: dir.url, submitter: submitter, logger: NoopLogger())
        let rig = try Rig(directory: dir, lease: window, scheduler: scheduler)
        rig.photo(1, generation: 1)
        await rig.start()
        await rig.trigger(.mediaChange)
        XCTAssertEqual(rig.delivery.requests.get().count, 0, "App 在后台、没有执行时间：拿不到租约")
        let view = await rig.engine.view
        XCTAssertEqual(view.waitReason, .executionBlocked)
        let reason = BackgroundWakePlanner.next(scheduler.plan, now: Date()).reason
        let ok = await BackgroundRun.run(engine: rig.engine, window: window, scheduler: scheduler, reason: reason)
        XCTAssertTrue(ok)
        XCTAssertEqual(rig.delivery.deliveredIds, [1])
        XCTAssertFalse(window.hasExecutionTime)
        XCTAssertNotNil(submitter.last, "跑完重新挂下一条")
    }

    /// 系统收回后台时间（expirationHandler）：引擎停下、在飞的那张保持传输中不计次、等待中（EXECUTION_BLOCKED），这一轮报不成功。
    func testAnExpiredBackgroundTaskStopsTheLoopWithoutCounting() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let scheduler = PlannedWakeScheduler(directory: dir.url, submitter: RecordingSubmitter(), logger: NoopLogger())
        let rig = try Rig(directory: dir, lease: window, scheduler: scheduler)
        rig.photo(1, generation: 1)
        await rig.start()
        rig.delivery.hold.set(true)
        let run = Task { await BackgroundRun.run(engine: rig.engine, window: window, scheduler: scheduler, reason: .periodic) }
        await eventually("delivery started") { rig.delivery.requests.get().count == 1 }
        await BackgroundRun.expire(engine: rig.engine, window: window)
        let ok = await run.value
        XCTAssertFalse(ok)
        XCTAssertEqual(try rig.state(1), .transferring)
        XCTAssertEqual(try rig.current(1)?.attempts, 0)
        XCTAssertEqual(rig.delivery.cancelled.get().count, 1)
        let view = await rig.engine.view
        XCTAssertEqual(view.waitReason, .executionBlocked)
    }

    /// 夜间插电任务跑完清积压：引擎待办清零自动撤销 nightly 且不再重挂；中途到期仍有积压时保留并重挂 nightly。
    func testNightlyRunClearsBacklogAndCancelsNightlyWhileExpiryResubmitsNightly() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let submitter = RecordingSubmitter()
        let scheduler = PlannedWakeScheduler(directory: dir.url, submitter: submitter, logger: NoopLogger())
        let rig = try Rig(directory: dir, lease: window, scheduler: scheduler)
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        await rig.start()
        XCTAssertTrue(scheduler.plan.hasBacklog, "有待传积压即持久化 hasBacklog 并挂起 nightly")
        XCTAssertTrue(submitter.submitted.get().contains { $0.identifier == BackgroundWakePlanner.nightlyIdentifier && $0.requiresExternalPower })

        // 第一次夜间唤醒在第一张卡住后到期：积压仍在，重挂 nightly
        rig.delivery.hold.set(true)
        let first = Task { await BackgroundRun.runNightly(engine: rig.engine, window: window, scheduler: scheduler) }
        await eventually("nightly first delivery started") { rig.delivery.requests.get().count == 1 }
        await BackgroundRun.expireNightly(engine: rig.engine, window: window)
        let firstOk = await first.value
        XCTAssertFalse(firstOk)
        XCTAssertTrue(scheduler.plan.hasBacklog)
        XCTAssertEqual(submitter.submitted.get().last?.identifier, BackgroundWakePlanner.nightlyIdentifier)

        // 第二次夜间唤醒清空全部积压：撤销 nightly 且不再重挂
        rig.delivery.hold.set(false)
        let secondOk = await BackgroundRun.runNightly(engine: rig.engine, window: window, scheduler: scheduler)
        XCTAssertTrue(secondOk)
        XCTAssertEqual(Set(rig.delivery.deliveredIds), [1, 2])
        XCTAssertFalse(scheduler.plan.hasBacklog)
        XCTAssertTrue(submitter.cancelledIdentifiers.get().contains(BackgroundWakePlanner.nightlyIdentifier))
        XCTAssertEqual(submitter.last?.identifier, BackgroundWakePlanner.identifier, "清零后 didRun 只重挂白天兜底，不重挂 nightly")
        let countAfterClear = submitter.submitted.get().count
        scheduler.ensureScheduled()
        scheduler.didRun(.periodic)
        let afterClear = Array(submitter.submitted.get().dropFirst(countAfterClear))
        XCTAssertEqual(afterClear.map(\.identifier), [BackgroundWakePlanner.identifier, BackgroundWakePlanner.identifier], "清零后不再重挂 nightly")
    }

    /// 并发唤醒单写者串行：白天与夜间长任务同时被系统唤醒时，FlowEngine actor 保证每张只传一次、不双写账本；
    /// 且白天先到期只关白天窗口位，夜间窗口继续把剩余照片传完。
    func testConcurrentDaytimeAndNightlyWakesSerializeAndIsolateWindows() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let submitter = RecordingSubmitter()
        let scheduler = PlannedWakeScheduler(directory: dir.url, submitter: submitter, logger: NoopLogger())
        let rig = try Rig(directory: dir, lease: window, scheduler: scheduler)
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        await rig.start()
        rig.delivery.hold.set(true)

        let daytime = Task { await BackgroundRun.run(engine: rig.engine, window: window, scheduler: scheduler, reason: .periodic) }
        await eventually("daytime started first delivery") { rig.delivery.requests.get().count == 1 }

        let nightly = Task { await BackgroundRun.runNightly(engine: rig.engine, window: window, scheduler: scheduler) }
        await eventually("nightly window opened") { window.openSourcesExceptShort.contains("nightly") }
        XCTAssertEqual(rig.delivery.requests.get().count, 1, "单写者 actor 合并触发，不并发双开第二张传输")

        // 白天任务先到期：只关白天窗口，夜间窗口仍开着，不打断在飞传输
        await BackgroundRun.expire(engine: rig.engine, window: window)
        XCTAssertTrue(window.hasExecutionTime, "夜间窗口位仍开着")
        XCTAssertEqual(rig.delivery.cancelled.get().count, 0, "在飞传输不被误取消")

        rig.delivery.release()
        let (dayOk, nightOk) = await (daytime.value, nightly.value)
        XCTAssertTrue(dayOk)
        XCTAssertTrue(nightOk)
        XCTAssertEqual(rig.delivery.deliveredIds.sorted(), [1, 2], "每张照片恰好确认一次，无重复传输")
        XCTAssertEqual(rig.delivery.requests.get().count, 2)
        XCTAssertFalse(window.hasExecutionTime)
    }

    /// 尊重用户暂停：暂停后撤销 nightly，恢复后若仍有积压重新挂起。
    func testUserPauseClearsNightlyBacklogAndResumeRestoresIt() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        window.setAppActive(true)
        let submitter = RecordingSubmitter()
        let scheduler = PlannedWakeScheduler(directory: dir.url, submitter: submitter, logger: NoopLogger())
        let rig = try Rig(directory: dir, lease: window, scheduler: scheduler)
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        await rig.start()
        XCTAssertTrue(scheduler.plan.hasBacklog)

        rig.delivery.hold.set(true)
        await rig.engine.trigger(.appForeground)
        await eventually("foreground delivery started") { rig.delivery.requests.get().count == 1 }

        let paused = await rig.engine.pause()
        XCTAssertTrue(paused)
        XCTAssertFalse(scheduler.plan.hasBacklog, "用户主动暂停时不再挂起夜间自动任务")
        XCTAssertTrue(submitter.cancelledIdentifiers.get().contains(BackgroundWakePlanner.nightlyIdentifier))

        let resumed = await rig.engine.resume()
        XCTAssertTrue(resumed)
        XCTAssertTrue(scheduler.plan.hasBacklog, "用户恢复且仍有积压时重新挂起夜间任务")
        rig.delivery.release()
        await rig.engine.awaitIdle()
        XCTAssertFalse(scheduler.plan.hasBacklog, "恢复后全部传完再次清零")
    }

    /// 路径 A 核心不变式（#2204）：`BackgroundRun.expireContinued` 严禁调用 `engine.pause()`，
    /// 必须通过真实 `FlowDeliveryPort` 在独立非取消 Task 中发 `flow.suspend`（绝不发 `flow.cancel_tuple`），
    /// 收口为 `WAITING(EXECUTION_BLOCKED)` 且 `control.paused() == false`，后续 `nightly` 通道可无缝接力传完。
    /// 反证：若 `expireContinued` 误调 `engine.pause()`，则 `control.paused()` 变 true、`view.state` 变 `.paused`、
    /// `nightly` 接力被永久阻断，本测试立红。
    func testExpireContinuedSendsFlowSuspendNeverSetsPausedAndHandsOffToNightly() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let control = FlowControlStore(directory: dir.url)
        let submitter = RecordingSubmitter()
        let scheduler = PlannedWakeScheduler(directory: dir.url, submitter: submitter, logger: NoopLogger())
        let harness = PortHarness()
        let rig = try Rig(control: control, directory: dir, port: harness.port, lease: window, scheduler: scheduler)
        rig.photo(1, generation: 1)
        await rig.start()

        // 在后台仅由 continuedTask 窗口支撑传输
        window.setContinuedTask(true)
        await rig.engine.trigger(.userContinue)
        await eventually("offer reached desktop via real FlowDeliveryPort") { harness.desktop.offers.get().count == 1 }

        // 模拟系统到期或用户在灵动岛/锁屏点停止
        await BackgroundRun.expireContinued(engine: rig.engine, window: window)

        XCTAssertFalse(window.hasContinuedTask, "持续后台窗口位必须关闭")
        XCTAssertFalse(window.hasExecutionTime)
        XCTAssertFalse(control.paused(), "严禁把持续后台任务到期/停止误写为永久暂停")
        XCTAssertFalse(FlowControlStore(directory: dir.url).paused(), "落盘的暂停标志也必须保持 false")
        let view = await rig.engine.view
        XCTAssertEqual(view.state, .waiting)
        XCTAssertEqual(view.waitReason, .executionBlocked)
        XCTAssertEqual(harness.desktop.suspends.get().count, 1, "传输端口必须在独立非取消 Task 发 flow.suspend 保住半截分片")
        XCTAssertEqual(harness.desktop.cancels.get().count, 0, "绝不发 flow.cancel_tuple 丢弃半截")
        XCTAssertEqual(try rig.state(1), .transferring)
        XCTAssertEqual(try rig.current(1)?.attempts, 0)

        // 后续夜间插电通道无缝接力传完同一张照片（反证：若被误置 paused 则此处永远传不出去）
        let order = try XCTUnwrap(try rig.current(1))
        let orderHash = try XCTUnwrap(order.contentHash)
        harness.desktop.offerReply.set(FlowStatusReply(
            state: "completed",
            receipt: FlowCompletionReceipt(
                queueSequence: UInt64(order.id),
                receiptId: "r-nightly-resume",
                pairingId: "e1",
                leaseToken: leaseTokenFor(order.id),
                contentHash: orderHash
            )
        ))
        let nightlyOk = await BackgroundRun.runNightly(engine: rig.engine, window: window, scheduler: scheduler)
        XCTAssertTrue(nightlyOk)
        XCTAssertEqual(try rig.state(1), .confirmed, "未误置 paused 时夜间通道可无损续传确认")
    }
}

#if canImport(BackgroundTasks) && canImport(UIKit)
final class BackgroundTasksBridgeTests: XCTestCase {
    private final class FakeContinuedHandle: ContinuedProcessingTaskHandle, @unchecked Sendable {
        let identifier: String
        let progress = Progress(totalUnitCount: 0)
        let titles = Locked<[(String, String)]>([])
        let expiration = Locked<(@Sendable () -> Void)?>(nil)
        let completions = Locked<[Bool]>([])

        init(identifier: String) { self.identifier = identifier }
        func updateTitle(_ title: String, subtitle: String) { titles.update { $0.append((title, subtitle)) } }
        func setExpirationHandler(_ handler: (@Sendable () -> Void)?) { expiration.set(handler) }
        func setTaskCompleted(success: Bool) { completions.update { $0.append(success) } }
    }

    /// PPassBackgroundTasks.register 必须一次性注册全部三个 identifier（refresh / backup / backup.nightly），不短路。
    func testRegisterRegistersShortDaytimeAndNightlyIdentifiers() {
        var registered: [String] = []
        let ok = PPassBackgroundTasks.register(
            registerHandler: { id, _ in
                registered.append(id)
                return true
            },
            logger: NoopLogger(),
            target: { nil }
        )
        XCTAssertTrue(ok)
        XCTAssertEqual(
            Set(registered),
            Set([
                BackgroundWakePlanner.shortTaskIdentifier,
                BackgroundWakePlanner.identifier,
                BackgroundWakePlanner.nightlyIdentifier,
            ])
        )

        // 其中一个注册返回 false 时仍须把剩余 identifier 全部注册完，且总结果为 false。
        var partial: [String] = []
        let partialOK = PPassBackgroundTasks.register(
            registerHandler: { id, _ in
                partial.append(id)
                return id != BackgroundWakePlanner.shortTaskIdentifier
            },
            logger: NoopLogger(),
            target: { nil }
        )
        XCTAssertFalse(partialOK)
        XCTAssertEqual(partial.count, 3)
    }

    /// BGTaskSubmitter 正确映射 nightly 请求属性并在 cancelAll() 中统一撤销含 nightly 的全部三个 identifier。
    func testBGTaskSubmitterSubmitsNightlySpecAndCancelsAllThreeIdentifiers() throws {
        let requests = Locked<[BGTaskRequest]>([])
        let cancelled = Locked<[String]>([])
        let submitter = BGTaskSubmitter(
            submitRequest: { req in requests.update { $0.append(req) } },
            cancelIdentifier: { id in cancelled.update { $0.append(id) } }
        )

        let nightly = try XCTUnwrap(BackgroundWakePlanner.nightlySpec(BackgroundWakePlan(hasBacklog: true), now: Date()))
        try submitter.submit(nightly)
        let submitted = try XCTUnwrap(requests.get().last as? BGProcessingTaskRequest)
        XCTAssertEqual(submitted.identifier, "com.hawkeyexb.ppass.backup.nightly")
        XCTAssertTrue(submitted.requiresExternalPower)
        XCTAssertTrue(submitted.requiresNetworkConnectivity)
        XCTAssertNil(submitted.earliestBeginDate)

        submitter.cancel(identifier: BackgroundWakePlanner.nightlyIdentifier)
        XCTAssertEqual(cancelled.get(), ["com.hawkeyexb.ppass.backup.nightly"])

        cancelled.set([])
        submitter.cancelAll()
        XCTAssertEqual(
            Set(cancelled.get()),
            Set([
                "com.hawkeyexb.ppass.backup",
                "com.hawkeyexb.ppass.backup.nightly",
                "com.hawkeyexb.ppass.refresh",
            ])
        )
    }

    /// 路径 A（#2204）：`ContinuedBackupController` 端到端桥接测试——
    /// 1) 纯后台静默唤醒绝不提交；
    /// 2) 前台提交生成 `com.hawkeyexb.ppass.continued.*` 标识并去重；
    /// 3) 启动打开 `continuedTask` 窗口、回推细粒度进度与脱敏标题；
    /// 4) 到期走 `expireContinued`（绝不置 `paused`）且 `setTaskCompleted` 经 `CompletionOnce` 仅调用一次；
    /// 5) 正常跑完拉满 100% 并以 `success = true` 单次收口；断开时 `cancelAll` 撤销挂起请求。
    func testContinuedBackupControllerLifecycleCompletionOnceAndExpirationInvariant() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let control = FlowControlStore(directory: dir.url)
        let rig = try Rig(control: control, directory: dir, lease: window)
        rig.photo(1, generation: 1)
        await rig.start()

        let submitted = Locked<[(id: String, title: String, subtitle: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let cancelledIds = Locked<[String]>([])
        let openedCount = Locked(0)
        let afterExpireCount = Locked(0)

        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, title, subtitle, onLaunch in
                submitted.update { $0.append((id, title, subtitle, onLaunch)) }
                return true
            },
            cancelIdentifier: { id in cancelledIds.update { $0.append(id) } },
            onAfterExpireTask: { afterExpireCount.update { $0 += 1 } },
            titleThrottleInterval: 1.0
        )
        controller.setTarget(engine: rig.engine, window: window)
        controller.setOnWindowOpened { openedCount.update { $0 += 1 } }

        // 1. 纯后台静默唤醒：绝不提交
        let silentCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 2, processingPicked: false, hasOpenPicked: false)
        XCTAssertFalse(controller.request(origin: .backgroundSilentWake, context: silentCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 2, percent: 0)))
        XCTAssertEqual(submitted.get().count, 0, "纯后台静默唤醒绝不能提交持续后台任务")

        // 2. 前台发起提交 + 去重
        let fgCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
        rig.delivery.hold.set(true)
        window.setAppActive(true)
        await rig.engine.trigger(.userContinue)
        await eventually("delivery in flight") { rig.delivery.requests.get().count == 1 }

        XCTAssertFalse(controller.request(origin: .foregroundEnteringBackground, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)), "切后台过渡不得再提交持续后台任务")
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)), "已有挂起会话时应去重")
        XCTAssertEqual(submitted.get().count, 1)
        let firstReq = try XCTUnwrap(submitted.get().first)
        XCTAssertTrue(firstReq.id.hasPrefix("com.hawkeyexb.ppass.continued."))

        // 3. 系统拉起持续任务 → 切后台 → 推送细粒度进度
        let handle1 = FakeContinuedHandle(identifier: firstReq.id)
        firstReq.launch(handle1)
        XCTAssertTrue(window.hasContinuedTask)
        XCTAssertEqual(openedCount.get(), 1)
        window.setAppActive(false)

        let sampleView = EngineView(
            state: .running,
            pending: 1,
            doneThisRound: 0,
            current: CurrentItem(orderId: 1, fileName: "IMG_ID_CARD.HEIC", bytesSent: 500, totalBytes: 1_000)
        )
        controller.updateProgress(view: sampleView, now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(handle1.progress.totalUnitCount, 1_000)
        XCTAssertEqual(handle1.progress.completedUnitCount, 460)
        XCTAssertTrue(handle1.titles.get().allSatisfy { !$0.0.contains("IMG_ID_CARD") && !$0.1.contains("IMG_ID_CARD") })

        // 4. 触发 expirationHandler：绝不置 paused，以 success: true 安静收口（消灭假性黄叹号），且 CompletionOnce 保证 setTaskCompleted 仅调用 1 次
        handle1.expiration.get()?()
        await eventually("expiration task settled") { afterExpireCount.get() == 1 }
        await rig.engine.awaitIdle()
        XCTAssertEqual(handle1.completions.get(), [true], "自然配额到期必须报 success: true 且仅调一次 setTaskCompleted")
        XCTAssertFalse(window.hasContinuedTask)
        XCTAssertFalse(control.paused(), "expirationHandler 严禁调用 engine.pause()")
        let viewAfterExpire = await rig.engine.view
        XCTAssertEqual(viewAfterExpire.waitReason, .executionBlocked)

        // 5. 第二轮正常完成：进度拉满 100% 且以 success = true 单次收口
        rig.delivery.release()
        rig.delivery.hold.set(true)
        window.setAppActive(true)
        await rig.engine.trigger(.userContinue)
        await eventually("second delivery in flight") { rig.delivery.requests.get().count == 2 }
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        XCTAssertEqual(submitted.get().count, 2)
        let secondReq = try XCTUnwrap(submitted.get().last)
        let handle2 = FakeContinuedHandle(identifier: secondReq.id)
        secondReq.launch(handle2)
        rig.delivery.release()
        await eventually("normal completion finished") { handle2.completions.get().count == 1 }
        XCTAssertEqual(handle2.completions.get(), [true])
        XCTAssertEqual(handle2.progress.completedUnitCount, handle2.progress.totalUnitCount)
        XCTAssertFalse(window.hasContinuedTask)

        // 6. 断开配对 cancelAll 撤销尚未拉起的挂起请求
        rig.photo(2, generation: 2)
        rig.delivery.hold.set(true)
        window.setAppActive(true)
        await rig.engine.trigger(.userContinue)
        await eventually("third delivery in flight") { rig.delivery.requests.get().count == 3 }
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        let thirdReq = try XCTUnwrap(submitted.get().last)
        controller.cancelAll()
        XCTAssertEqual(cancelledIds.get(), [thirdReq.id])
        rig.delivery.release()
        await rig.engine.awaitIdle()
    }

    /// 路径 A 竞态回归（#2204）：真实「发起手选后立刻锁屏」顺序——
    /// 1) 前台手选在飞，提交持续后台任务（pending，系统尚未回调 handleLaunch）；
    /// 2) 立刻切后台触发 `onAppBackground()`，此时 `continuedTask` 尚未置位，引擎先打断在飞项并回到 idle；
    /// 3) 随后系统回调 `handleLaunch` 打开 `continuedTask` 窗口，必须自动补发 `.pickedAdded` 在后台续传完剩余全部手选项，
    ///    而不是见引擎 idle 就空跑直接收口。
    func testContinuedBackupControllerResumesPickedInterruptedByImmediateBackgroundBeforeLaunch() async throws {
        struct StubPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(directory: dir, lease: window)
        rig.autoRule.set(false)
        window.setAppActive(true)
        rig.foreground.set(true)
        rig.delivery.hold.set(true)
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
        controller.setTarget(
            engine: rig.engine,
            window: window,
            hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
            pickedState: { [picked = rig.picked] in picked.currentState() }
        )

        // 1. 前台手选两段视频并开始传输，同时提交持续后台请求（尚未 launch）
        let (_, pickedBatchGen) = rig.picked.addBatchCapturingGeneration([
            (fileName: "big1.mov", mimeType: "video/quicktime", payload: StubPayload()),
            (fileName: "big2.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        await rig.engine.trigger(.pickedAdded)
        await eventually("first picked in flight") { rig.delivery.requests.get().count == 1 }

        let pickedSubmitCtx = ContinuedBackupContext(
            isForeground: true,
            isPaired: true,
            phase: .running,
            pending: 0,
            processingPicked: true,
            hasOpenPicked: true
        )
        XCTAssertTrue(controller.request(
            origin: .foregroundPicked,
            context: pickedSubmitCtx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 2, percent: 0),
            pickedBatchGeneration: pickedBatchGen
        ))
        XCTAssertEqual(submitted.get().count, 1)

        // 2. 立刻切后台/锁屏（早于系统 handleLaunch 回调）：onAppBackground 先打断在飞项，引擎变为 idle
        window.setAppActive(false)
        rig.foreground.set(false)
        await rig.engine.onAppBackground()
        XCTAssertEqual(rig.delivery.cancelled.get().count, 1, "handleLaunch 到达前，onAppBackground 应先优雅打断在飞项")
        let idleBeforeLaunch = await rig.engine.view
        XCTAssertEqual(idleBeforeLaunch.state, .idle)
        XCTAssertTrue(rig.picked.hasOpen(), "两段手选视频均留在待传队列")

        // 3. 系统异步回调 handleLaunch：打开 continuedTask 窗口并自动补发触发，后台续传完两段视频
        rig.delivery.release()
        let req = try XCTUnwrap(submitted.get().first)
        let handle = FakeContinuedHandle(identifier: req.id)
        req.launch(handle)

        await eventually("continued task finished after resuming picked") { handle.completions.get().count == 1 }
        XCTAssertEqual(handle.completions.get(), [true])
        XCTAssertEqual(rig.picked.summary(), PickedBatchSummary(total: 2, delivered: 2, alreadyThere: 0, failed: 0, interrupted: false),
                       "handleLaunch 必须接力把切后台前被打断的手选全部传完（去掉补发触发本例必红）")
        XCTAssertEqual(handle.progress.completedUnitCount, handle.progress.totalUnitCount)
        XCTAssertFalse(window.hasContinuedTask)
    }

    /// #2423 缺陷 1：正常完成必须绕过 1.0s 节流刷新完成态标题与 100% 进度，再调用 `setTaskCompleted(success: true)`。
    func testContinuedBackupControllerCompletesWithFinalTitleBypassingThrottle() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(directory: dir, lease: window)
        rig.photo(1, generation: 1)
        rig.delivery.hold.set(true)
        await rig.start()

        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            titleThrottleInterval: 60.0
        )
        controller.setTarget(engine: rig.engine, window: window)

        window.setAppActive(true)
        await rig.engine.trigger(.userContinue)
        await eventually("delivery in flight") { rig.delivery.requests.get().count == 1 }

        let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: ctx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        let req = try XCTUnwrap(submitted.get().first)
        let handle = FakeContinuedHandle(identifier: req.id)
        req.launch(handle)

        // 在 60s 大节流窗口内刚推过 99% 标题，紧接着立即完成，终态标题仍必须立即刷新为完成态 100%。
        controller.updateProgress(
            view: EngineView(
                state: .running,
                pending: 1,
                doneThisRound: 0,
                current: CurrentItem(orderId: 1, fileName: "IMG_1.HEIC", bytesSent: 999, totalBytes: 1_000)
            ),
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertEqual(handle.titles.get().count, 1)

        rig.delivery.release()
        await eventually("continued task finished with completed title") { handle.completions.get().count == 1 }

        XCTAssertEqual(handle.completions.get(), [true])
        XCTAssertGreaterThan(handle.progress.totalUnitCount, 0)
        XCTAssertEqual(handle.progress.completedUnitCount, handle.progress.totalUnitCount)
        let lastTitle = try XCTUnwrap(handle.titles.get().last)
        XCTAssertEqual(lastTitle.0, "Backup complete")
        XCTAssertEqual(lastTitle.1, "Completed 1 of 1 · 100%")
        XCTAssertFalse(window.hasContinuedTask)
    }

    /// #2423 缺陷 2：未启动 `pending` 请求在完成（无手选 idle）、回前台、主动暂停与非接力等待时必须立即撤销，
    /// 且若撤单与系统 `handleLaunch` 并发竞争也能按对应语义干净收口；但保留手选退后台和 `executionBlocked` 待接力请求。
    func testContinuedBackupControllerCancelsPendingOnIdleForegroundAndPause() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(directory: dir, lease: window)
        await rig.start()

        let openPicked = Locked(false)
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let cancelledIds = Locked<[String]>([])
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            cancelIdentifier: { id in cancelledIds.update { $0.append(id) } },
            titleThrottleInterval: 60.0
        )
        controller.setTarget(engine: rig.engine, window: window, hasOpenPicked: { openPicked.get() })

        let fgCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)

        // A. 传输完成（.idle 且无手选）立即撤单；若系统队列仍迟到拉起，则补全 100% + 完成态标题并报 true
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        let reqA = try XCTUnwrap(submitted.get().last)
        controller.updateProgress(view: EngineView(state: .idle, pending: 0, doneThisRound: 1))
        XCTAssertEqual(cancelledIds.get(), [reqA.id])
        let lateHandleA = FakeContinuedHandle(identifier: reqA.id)
        reqA.launch(lateHandleA)
        XCTAssertEqual(lateHandleA.completions.get(), [true])
        XCTAssertEqual(lateHandleA.progress.completedUnitCount, lateHandleA.progress.totalUnitCount)
        XCTAssertEqual(lateHandleA.titles.get().last?.0, "Backup complete")
        XCTAssertEqual(lateHandleA.titles.get().last?.1, "Completed 1 of 1 · 100%")
        XCTAssertFalse(window.hasContinuedTask)

        // B. 回到前台（cancelPending）立即撤单；迟到拉起安静报 true
        controller.updateProgress(view: EngineView(state: .running, pending: 1, doneThisRound: 0))
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        let reqB = try XCTUnwrap(submitted.get().last)
        controller.cancelPending(reason: "foreground_active")
        XCTAssertEqual(cancelledIds.get().last, reqB.id)
        let lateHandleB = FakeContinuedHandle(identifier: reqB.id)
        reqB.launch(lateHandleB)
        XCTAssertEqual(lateHandleB.completions.get(), [true])
        XCTAssertFalse(window.hasContinuedTask)

        // C. 用户主动暂停（finishForUserPause）立即撤单；迟到拉起静默报 true，不刷新「已暂停」标题
        controller.updateProgress(view: EngineView(state: .running, pending: 1, doneThisRound: 0))
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        let reqC = try XCTUnwrap(submitted.get().last)
        controller.finishForUserPause()
        XCTAssertEqual(cancelledIds.get().last, reqC.id)
        let lateHandleC = FakeContinuedHandle(identifier: reqC.id)
        reqC.launch(lateHandleC)
        XCTAssertEqual(lateHandleC.completions.get(), [true])
        XCTAssertTrue(lateHandleC.titles.get().isEmpty, "用户主动暂停不得刷「备份已暂停」标题")
        XCTAssertFalse(window.hasContinuedTask)

        // D. .waiting(.executionBlocked) 不误撤，.waiting(.wifi) 立即撤单
        controller.updateProgress(view: EngineView(state: .running, pending: 1, doneThisRound: 0))
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        let reqD = try XCTUnwrap(submitted.get().last)
        let cancelsBeforeD = cancelledIds.get().count
        controller.updateProgress(view: EngineView(state: .waiting, waitReason: .executionBlocked, pending: 1))
        XCTAssertEqual(cancelledIds.get().count, cancelsBeforeD, "executionBlocked 必须保留 pending 等待 handleLaunch 接力")
        controller.updateProgress(view: EngineView(state: .waiting, waitReason: .wifi, pending: 1))
        XCTAssertEqual(cancelledIds.get().count, cancelsBeforeD + 1)
        XCTAssertEqual(cancelledIds.get().last, reqD.id)

        // E. .idle 但仍有原绑定批次手选待传（切后台被 onAppBackground 打断）必须保留 pending 不误撤
        do {
            struct StubPickedPayload: PickedPayload {}
            let dirE = TempDir()
            let windowE = ExecutionWindow()
            let rigE = try Rig("\(#function)_E", directory: dirE, lease: windowE)
            rigE.autoRule.set(false)
            windowE.setAppActive(true)
            rigE.foreground.set(true)
            rigE.delivery.hold.set(true)
            await rigE.start()

            let submittedE = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let cancelledE = Locked<[String]>([])
            let controllerE = ContinuedBackupController(
                logger: rigE.logger,
                submitContinued: { id, _, _, onLaunch in
                    submittedE.update { $0.append((id, onLaunch)) }
                    return true
                },
                cancelIdentifier: { id in cancelledE.update { $0.append(id) } },
                titleThrottleInterval: 60.0
            )
            controllerE.setTarget(
                engine: rigE.engine,
                window: windowE,
                hasOpenPicked: { [picked = rigE.picked] in picked.hasOpen() },
                pickedState: { [picked = rigE.picked] in picked.currentState() },
                retainPickedBatch: { [picked = rigE.picked] in picked.retainBatchResult($0) },
                releasePickedBatch: { [picked = rigE.picked] in picked.releaseBatchResult($0) }
            )

            let receiptE = rigE.picked.addBatchCapturingReceipt([
                (fileName: "pendingE.mov", mimeType: "video/quicktime", payload: StubPickedPayload()),
            ])
            let rawGenE = await rigE.engine.triggerCapturingCycle(.pickedAdded)
            let genE = try XCTUnwrap(rawGenE)
            await eventually("E picked in flight") { rigE.delivery.requests.get().count == 1 }

            let pickedCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
            XCTAssertTrue(controllerE.request(
                origin: .foregroundPicked,
                context: pickedCtx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: receiptE.total, percent: 0),
                cycleGeneration: genE,
                pickedBatchReceipt: receiptE
            ))
            let reqE = try XCTUnwrap(submittedE.get().last)

            windowE.setAppActive(false)
            rigE.foreground.set(false)
            await rigE.engine.onAppBackground()
            XCTAssertEqual(rigE.engine.cycleSnapshot.settledReason, .backgroundInterrupted)
            controllerE.updateProgress(view: await rigE.engine.view, picked: rigE.picked.summary())
            XCTAssertTrue(cancelledE.get().isEmpty, "合法手选切后台打断回到 idle 时必须保留 pending 等待接力")

            controllerE.cancelPending(reason: "test_cleanup")
            XCTAssertEqual(cancelledE.get(), [reqE.id])
            rigE.delivery.release()
            await rigE.engine.awaitIdle()
        }
    }

    /// #2423 缺陷 3：主动暂停（无论经 finishForUserPause 或引擎直接 pause）与非故障 `.waiting(.wifi)` 均干净收口不亮红叹号，
    /// 而真实故障 `.waiting(.desktopStorageFull)` 仍报 `success: false`。
    func testContinuedBackupControllerUserPauseAndNonFaultWaitingFinishCleanly() async throws {
        // 1) 活跃会话下调 finishForUserPause()：保留真实进度（不虚报 100%）、刷新暂停文案并传 success = true
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig(directory: dir, lease: window)
            rig.photo(1, generation: 1)
            rig.photo(2, generation: 2)
            rig.delivery.hold.set(true)
            await rig.start()

            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                titleThrottleInterval: 60.0
            )
            controller.setTarget(engine: rig.engine, window: window)

            window.setAppActive(true)
            await rig.engine.trigger(.userContinue)
            await eventually("first delivery held") { rig.delivery.requests.get().count == 1 }

            let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 2, processingPicked: false, hasOpenPicked: false)
            XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: ctx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 2, percent: 0)))
            let req = try XCTUnwrap(submitted.get().first)
            let handle = FakeContinuedHandle(identifier: req.id)
            req.launch(handle)
            controller.updateProgress(
                view: EngineView(
                    state: .running,
                    pending: 2,
                    doneThisRound: 0,
                    current: CurrentItem(orderId: 1, fileName: "IMG_1.HEIC", bytesSent: 500, totalBytes: 1_000)
                ),
                now: Date(timeIntervalSince1970: 1_800_000_000)
            )
            XCTAssertEqual(handle.progress.completedUnitCount, 460)
            XCTAssertEqual(handle.progress.totalUnitCount, 2_000)

            let titlesBeforePause = handle.titles.get().count
            controller.finishForUserPause()
            XCTAssertEqual(handle.completions.get(), [true])
            XCTAssertEqual(handle.progress.completedUnitCount, 460, "主动暂停不得虚报 100% 进度")
            XCTAssertEqual(handle.titles.get().count, titlesBeforePause, "用户主动暂停必须静默收口，不得调用 updateTitle 刷「备份已暂停」")
            XCTAssertNotEqual(handle.titles.get().last?.0, "Backup paused")
            XCTAssertFalse(window.hasContinuedTask)
            rig.delivery.release()
            _ = await rig.engine.pause()
        }

        // 2) 直接调用 rig.engine.pause()：monitor 观察到 finalView.state == .paused 也必须静默收口不刷标题
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig(directory: dir, lease: window)
            rig.photo(1, generation: 1)
            rig.delivery.hold.set(true)
            await rig.start()

            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                titleThrottleInterval: 60.0
            )
            controller.setTarget(engine: rig.engine, window: window)

            window.setAppActive(true)
            await rig.engine.trigger(.userContinue)
            await eventually("delivery held before direct pause") { rig.delivery.requests.get().count == 1 }

            let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
            XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: ctx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
            let req = try XCTUnwrap(submitted.get().first)
            let handle = FakeContinuedHandle(identifier: req.id)
            req.launch(handle)
            window.setAppActive(false)

            let titlesBeforeDirectPause = handle.titles.get().count
            let paused = await rig.engine.pause()
            XCTAssertTrue(paused)
            await eventually("monitor finished paused session cleanly") { handle.completions.get().count == 1 }
            XCTAssertEqual(handle.completions.get(), [true])
            XCTAssertEqual(handle.titles.get().count, titlesBeforeDirectPause, "直接暂停收口同样不得调用 updateTitle 刷「备份已暂停」")
            XCTAssertNotEqual(handle.titles.get().last?.0, "Backup paused")
            XCTAssertFalse(window.hasContinuedTask)
        }

        // 3) 非故障等待态 .waiting(.wifi)：干净收口传 success = true 并刷新等待文案
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig(directory: dir, lease: window)
            rig.photo(1, generation: 1)
            rig.conditions.set(Conditions(wifiOnly: true, onUnmetered: true))
            rig.delivery.hold.set(true)
            await rig.start()

            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                titleThrottleInterval: 60.0
            )
            controller.setTarget(engine: rig.engine, window: window)

            window.setAppActive(true)
            await rig.engine.trigger(.userContinue)
            await eventually("delivery held before wifi switch") { rig.delivery.requests.get().count == 1 }

            let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
            XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: ctx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
            let req = try XCTUnwrap(submitted.get().first)
            let handle = FakeContinuedHandle(identifier: req.id)
            req.launch(handle)
            window.setAppActive(false)

            rig.conditions.set(Conditions(wifiOnly: true, onUnmetered: false))
            await rig.engine.onNetworkChanged()
            await eventually("monitor finished wifi waiting cleanly") { handle.completions.get().count == 1 }
            XCTAssertEqual(handle.completions.get(), [true])
            XCTAssertEqual(handle.titles.get().last?.0, "Backup paused")
            XCTAssertEqual(handle.titles.get().last?.1, "Will resume automatically when ready")
            XCTAssertFalse(window.hasContinuedTask)
        }

        // 4) 真实故障 .waiting(.desktopStorageFull)：仍必须上报 success = false
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig(directory: dir, lease: window)
            rig.photo(1, generation: 1)
            rig.delivery.hold.set(true)
            rig.delivery.script.update { $0.append { _ in .peerFailure(.storageFull, code: "STORAGE_FULL") } }
            await rig.start()

            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                titleThrottleInterval: 60.0
            )
            controller.setTarget(engine: rig.engine, window: window)

            window.setAppActive(true)
            await rig.engine.trigger(.userContinue)
            await eventually("delivery held before desktopStorageFull") { rig.delivery.requests.get().count == 1 }

            let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
            XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: ctx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
            let req = try XCTUnwrap(submitted.get().first)
            let handle = FakeContinuedHandle(identifier: req.id)
            req.launch(handle)
            window.setAppActive(false)
            rig.delivery.release()

            await eventually("monitor reported false on desktopStorageFull") { handle.completions.get().count == 1 }
            XCTAssertEqual(handle.completions.get(), [false])
            XCTAssertFalse(window.hasContinuedTask)
        }
    }

    /// #2423 缺陷 4：冷启动注册阶段只撤销遗留的 `com.hawkeyexb.ppass.continued.*` 请求，绝不误撤常规后台任务与本进程刚提交的新请求。
    func testRegisterPurgesStaleContinuedRequestsOnColdStart() {
        let cancelled = Locked<[String]>([])
        let currentId = "com.hawkeyexb.ppass.continued.CURRENT-1"
        let stale1 = "com.hawkeyexb.ppass.continued.STALE-1"
        let stale2 = "com.hawkeyexb.ppass.continued.STALE-2"
        let ok = PPassBackgroundTasks.register(
            registerHandler: { _, _ in true },
            fetchPendingIdentifiers: { completion in
                completion([
                    BackgroundWakePlanner.identifier,
                    BackgroundWakePlanner.nightlyIdentifier,
                    BackgroundWakePlanner.shortTaskIdentifier,
                    stale1,
                    stale2,
                    currentId,
                ])
            },
            cancelIdentifier: { id in cancelled.update { $0.append(id) } },
            isCurrentProcessIdentifier: { $0 == currentId },
            logger: NoopLogger(),
            target: { nil }
        )
        XCTAssertTrue(ok)
        XCTAssertEqual(Set(cancelled.get()), Set([stale1, stale2]))
    }

    /// #2427 R1 阻断 1 确定性反证：`pending` 处于 `submitContinued` 进行中时发生完成、回前台或主动暂停撤单，
    /// 必须在 `submitContinued` 返回 `true` 后立即追撤该 identifier 并清理进程表与 `pending` 状态，迟到回调也能按对应语义收口。
    func testCancelArrivingBeforeSubmitReturnsTriggersPostSubmitCancel() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(directory: dir, lease: window)
        await rig.start()

        let ledger = ContinuedTaskProcessLedger()
        let submitEntered = Locked<DispatchSemaphore?>(nil)
        let allowSubmitReturn = Locked<DispatchSemaphore?>(nil)
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let cancelledIds = Locked<[String]>([])

        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                submitEntered.get()?.signal()
                allowSubmitReturn.get()?.wait()
                return true
            },
            cancelIdentifier: { id in cancelledIds.update { $0.append(id) } },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            titleThrottleInterval: 60.0
        )
        controller.setTarget(engine: rig.engine, window: window)

        let fgCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)

        func runInterleavedCancel(caseName: String, cancelAction: () -> Void) -> (id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void) {
            let entered = DispatchSemaphore(value: 0)
            let allowReturn = DispatchSemaphore(value: 0)
            let requestDone = DispatchSemaphore(value: 0)
            submitEntered.set(entered)
            allowSubmitReturn.set(allowReturn)

            let result = Locked<Bool?>(nil)
            let cancelsBefore = cancelledIds.get().count
            DispatchQueue.global().async {
                let ok = controller.request(
                    origin: .foregroundUserAction,
                    context: fgCtx,
                    initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)
                )
                result.set(ok)
                requestDone.signal()
            }

            guard entered.wait(timeout: .now() + 5) == .success else {
                XCTFail("\(caseName)：未进入 submitContinued（可能未清理前一次 pending）")
                allowReturn.signal()
                _ = requestDone.wait(timeout: .now() + 2)
                return ("missing", { _ in })
            }
            XCTAssertEqual(cancelledIds.get().count, cancelsBefore, "\(caseName)：submit 返回前不得提前空撤")
            cancelAction()
            XCTAssertEqual(cancelledIds.get().count, cancelsBefore, "\(caseName)：submit 尚未返回前只能登记延迟撤单")

            allowReturn.signal()
            XCTAssertEqual(requestDone.wait(timeout: .now() + 5), .success)

            XCTAssertEqual(result.get(), false, "\(caseName)：submit 返回后应立即追撤并返回 false")
            XCTAssertEqual(cancelledIds.get().count, cancelsBefore + 1, "\(caseName)：submit 返回后必须立即追撤 identifier")
            XCTAssertEqual(ledger.count, 0, "\(caseName)：追撤后必须从进程表移除")
            let entry = submitted.get().last!
            XCTAssertEqual(cancelledIds.get().last, entry.id)
            return entry
        }

        // A. 提交进行中收到传输完成（.idle）
        let entryA = runInterleavedCancel(caseName: "idle") {
            controller.updateProgress(view: EngineView(state: .idle, pending: 0, doneThisRound: 1))
        }
        let lateA = FakeContinuedHandle(identifier: entryA.id)
        entryA.launch(lateA)
        XCTAssertEqual(lateA.completions.get(), [true])
        XCTAssertEqual(lateA.titles.get().last?.0, "Backup complete")
        XCTAssertFalse(window.hasContinuedTask)

        // B. 提交进行中回到前台（cancelPending）
        controller.updateProgress(view: EngineView(state: .running, pending: 1, doneThisRound: 0))
        let entryB = runInterleavedCancel(caseName: "foreground") {
            controller.cancelPending(reason: "foreground_active")
        }
        let lateB = FakeContinuedHandle(identifier: entryB.id)
        entryB.launch(lateB)
        XCTAssertEqual(lateB.completions.get(), [true])
        XCTAssertFalse(window.hasContinuedTask)

        // C. 提交进行中用户主动暂停（finishForUserPause）：静默收口，不刷「备份已暂停」标题
        controller.updateProgress(view: EngineView(state: .running, pending: 1, doneThisRound: 0))
        let entryC = runInterleavedCancel(caseName: "userPause") {
            controller.finishForUserPause()
        }
        let lateC = FakeContinuedHandle(identifier: entryC.id)
        entryC.launch(lateC)
        XCTAssertEqual(lateC.completions.get(), [true])
        XCTAssertTrue(lateC.titles.get().isEmpty, "提交中断遇到用户主动暂停时不得刷新暂停标题")
        XCTAssertFalse(window.hasContinuedTask)

        // D. 后续新请求必须仍可正常提交（pending 未卡死）
        submitEntered.set(nil)
        allowSubmitReturn.set(nil)
        controller.updateProgress(view: EngineView(state: .running, pending: 1, doneThisRound: 0))
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        XCTAssertEqual(ledger.count, 1)
        controller.cancelPending(reason: "cleanup")
        XCTAssertEqual(ledger.count, 0)
    }

    /// #2427 R1 阻断 2 确定性反证：系统 `handleLaunch` 已发布 `active` 但尚未打开 `continuedTask` 租约前穿插用户暂停，
    /// 暂停完成后 `handleLaunch` 恢复执行绝不得打开游离的 `continuedTask` 租约或触发 `onWindowOpened`。
    func testUserPauseInterleavedBeforeLaunchOpensWindowNeverLeaksContinuedTaskLease() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(directory: dir, lease: window)
        rig.photo(1, generation: 1)
        rig.delivery.hold.set(true)
        await rig.start()

        let ledger = ContinuedTaskProcessLedger()
        let beforeWindowEntered = DispatchSemaphore(value: 0)
        let allowOpenWindow = DispatchSemaphore(value: 0)
        let launchFinished = DispatchSemaphore(value: 0)
        let openedCount = Locked(0)
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])

        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            onBeforeOpenWindow: {
                beforeWindowEntered.signal()
                allowOpenWindow.wait()
            },
            titleThrottleInterval: 60.0
        )
        controller.setTarget(engine: rig.engine, window: window)
        controller.setOnWindowOpened { openedCount.update { $0 += 1 } }

        window.setAppActive(true)
        await rig.engine.trigger(.userContinue)
        await eventually("delivery in flight") { rig.delivery.requests.get().count == 1 }

        let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: ctx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        let req = try XCTUnwrap(submitted.get().first)
        let handle = FakeContinuedHandle(identifier: req.id)

        DispatchQueue.global().async {
            req.launch(handle)
            launchFinished.signal()
        }

        // 确定性停在「已发布 active、尚未打开 continuedTask 窗口」的精确竞态点
        XCTAssertEqual(beforeWindowEntered.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(window.hasContinuedTask)

        // 并发执行用户主动暂停收口（静默结束，不刷「备份已暂停」标题）
        controller.finishForUserPause()
        XCTAssertEqual(handle.completions.get(), [true])
        XCTAssertTrue(handle.titles.get().isEmpty, "launching 阶段遇到用户主动暂停不得刷「备份已暂停」标题")
        XCTAssertEqual(ledger.count, 0)
        XCTAssertFalse(window.hasContinuedTask)

        // 放行 handleLaunch 继续往下走：必须立刻感知已关闭，严禁打开 continuedTask 租约
        allowOpenWindow.signal()
        XCTAssertEqual(launchFinished.wait(timeout: .now() + 5), .success)

        XCTAssertFalse(window.hasContinuedTask, "暂停已完成时 handleLaunch 绝不能打开游离的 continuedTask 租约")
        XCTAssertEqual(openedCount.get(), 0, "未打开窗口不得误发 onWindowOpened")
        XCTAssertEqual(handle.completions.get(), [true])
        XCTAssertEqual(ledger.count, 0)

        rig.delivery.release()
        _ = await rig.engine.pause()
    }

    /// #2427 R1 阻断 3 确定性反证：iOS 16–25 不可用时绝不登记 UUID；提交失败、抛错、撤单、正常完成与过期收口后进程表必须归零。
    func testProcessLedgerSkipsUnsupportedOSAndReleasesOnFailureCancelAndCompletion() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(directory: dir, lease: window)
        rig.photo(1, generation: 1)
        await rig.start()

        let ledger = ContinuedTaskProcessLedger()
        let supported = Locked(false)
        let submitBehavior = Locked<Result<Bool, Error>>(.success(true))
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let cancelledIds = Locked<[String]>([])

        let controller = ContinuedBackupController(
            logger: rig.logger,
            isSupported: { supported.get() },
            submitContinued: { id, _, _, onLaunch in
                switch submitBehavior.get() {
                case .success(let accepted):
                    if accepted {
                        submitted.update { $0.append((id, onLaunch)) }
                    }
                    return accepted
                case .failure(let error):
                    throw error
                }
            },
            cancelIdentifier: { id in cancelledIds.update { $0.append(id) } },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            titleThrottleInterval: 0
        )
        controller.setTarget(engine: rig.engine, window: window)
        let fgCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)

        // 1. iOS 16-25（isSupported == false）：完全不触发 submit 也不登记 UUID
        XCTAssertFalse(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        XCTAssertEqual(submitted.get().count, 0)
        XCTAssertEqual(ledger.count, 0, "不可用平台严禁登记进程级 UUID")

        // 2. submit 返回 false 与抛错：必须清理进程表
        supported.set(true)
        submitBehavior.set(.success(false))
        XCTAssertFalse(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        XCTAssertEqual(ledger.count, 0)

        submitBehavior.set(.failure(NSError(domain: "test", code: 42)))
        XCTAssertFalse(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        XCTAssertEqual(ledger.count, 0)

        // 3. pending 期间保护当前 ID 不被冷启动清理误撤，撤单后立即归零
        submitBehavior.set(.success(true))
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        let id1 = try XCTUnwrap(submitted.get().last?.id)
        XCTAssertEqual(ledger.count, 1)
        XCTAssertTrue(ledger.contains(id1))

        let staleId = "com.hawkeyexb.ppass.continued.OLD-STALE"
        let purged = Locked<[String]>([])
        PPassBackgroundTasks.purgeStaleContinuedRequests(
            fetchPendingIdentifiers: { $0([id1, staleId]) },
            cancelIdentifier: { id in purged.update { $0.append(id) } },
            isCurrentProcessIdentifier: { ledger.contains($0) },
            logger: NoopLogger()
        )
        XCTAssertEqual(purged.get(), [staleId])

        controller.cancelPending(reason: "foreground_active")
        XCTAssertEqual(cancelledIds.get(), [id1])
        XCTAssertEqual(ledger.count, 0, "pending 撤单后进程表必须归零")

        // 4. 活跃会话正常完成后归零
        rig.delivery.hold.set(true)
        window.setAppActive(true)
        await rig.engine.trigger(.userContinue)
        await eventually("delivery held for completion cleanup") { rig.delivery.requests.get().count == 1 }
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        let req2 = try XCTUnwrap(submitted.get().last)
        XCTAssertEqual(ledger.count, 1)
        let handle2 = FakeContinuedHandle(identifier: req2.id)
        req2.launch(handle2)
        rig.delivery.release()
        await eventually("normal completion cleaned ledger") { handle2.completions.get().count == 1 }
        XCTAssertEqual(handle2.completions.get(), [true])
        XCTAssertEqual(ledger.count, 0, "正常完成收口后进程表必须归零")

        // 5. 活跃会话过期收口后归零（自然到期报 success: true）
        rig.photo(2, generation: 2)
        rig.delivery.hold.set(true)
        await rig.engine.trigger(.userContinue)
        await eventually("delivery held for expiration cleanup") { rig.delivery.requests.get().count == 2 }
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        let req3 = try XCTUnwrap(submitted.get().last)
        XCTAssertEqual(ledger.count, 1)
        let handle3 = FakeContinuedHandle(identifier: req3.id)
        req3.launch(handle3)
        handle3.expiration.get()?()
        await eventually("expiration cleaned ledger") { handle3.completions.get().count == 1 }
        XCTAssertEqual(handle3.completions.get(), [true])
        XCTAssertEqual(ledger.count, 0, "过期收口后进程表必须归零")
    }

    /// #2427 R1 阻断 4 确定性反证：`.foregroundEnteringBackground`、自动轮次与非前台上下文经控制器绝对不触发提交且不登记 UUID。
    func testContinuedBackupPolicyAndControllerRejectBackgroundTransitionAndAutoRounds() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(directory: dir, lease: window)
        await rig.start()

        let ledger = ContinuedTaskProcessLedger()
        let submitCount = Locked(0)
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { _, _, _, _ in
                submitCount.update { $0 += 1 }
                return true
            },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) }
        )
        controller.setTarget(engine: rig.engine, window: window)

        let autoRunning = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 4, processingPicked: false, hasOpenPicked: false)
        let pickedRunning = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
        let bgRunning = ContinuedBackupContext(isForeground: false, isPaired: true, phase: .running, pending: 4, processingPicked: true, hasOpenPicked: true)

        XCTAssertFalse(controller.request(origin: .foregroundEnteringBackground, context: autoRunning, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 4, percent: 0)))
        XCTAssertFalse(controller.request(origin: .foregroundEnteringBackground, context: pickedRunning, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
        XCTAssertFalse(controller.request(origin: .foregroundEnteringBackground, context: bgRunning, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 4, percent: 0)))
        XCTAssertFalse(controller.request(origin: .foregroundUserAction, context: bgRunning, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 4, percent: 0)))
        XCTAssertFalse(controller.request(origin: .foregroundPicked, context: bgRunning, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 4, percent: 0)))
        XCTAssertFalse(controller.request(origin: .backgroundSilentWake, context: autoRunning, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 4, percent: 0)))

        XCTAssertEqual(submitCount.get(), 0)
        XCTAssertEqual(ledger.count, 0)
    }

    private final class FakeScheduledTaskHandle: ScheduledBackgroundTaskHandle, @unchecked Sendable {
        let expiration = Locked<(@Sendable () -> Void)?>(nil)
        let completions = Locked<[Bool]>([])

        func setExpirationHandler(_ handler: (@Sendable () -> Void)?) {
            expiration.set(handler)
        }

        func setTaskCompleted(success: Bool) {
            completions.update { $0.append(success) }
        }

        func fireExpiration() {
            expiration.get()?()
        }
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

    /// CodeRabbit #2（PRRT_kwDOTiNAK87Cg2jM）：短任务必须在 `beforeRun()` 异步刷新启动前先依据缓存门禁续挂下一次短唤醒；
    /// 若 `beforeRun()` 刷新进入只读态，由 `cancelPendingRequests()` 撤销。
    func testShortTaskSchedulesNextWakeBeforeBeforeRunCompletesAndCancelsWhenReadOnly() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        await rig.start()

        let submitter = RecordingSubmitter()
        let allowed = Locked(true)
        let scheduler = PlannedWakeScheduler(
            directory: dir.url,
            submitter: submitter,
            logger: NoopLogger(),
            isPaired: { true },
            allowsScheduling: { allowed.get() }
        )

        let gate = LockedAsyncGate()
        let handle = FakeScheduledTaskHandle()
        let afterRunCount = Locked(0)
        let target = BackgroundTarget(
            engine: rig.engine,
            window: window,
            scheduler: scheduler,
            beforeRun: {
                await gate.enterAndWait()
                allowed.set(false)
                scheduler.cancelPendingRequests()
            },
            afterRun: {
                afterRunCount.update { $0 += 1 }
            }
        )

        let work = PPassBackgroundTasks.handleShortTask(handle, logger: rig.logger, target: { target })
        await gate.waitUntilEntered()
        XCTAssertEqual(submitter.shorts.get().count, 1, "beforeRun 返回前必须已提交下一次短唤醒，避免挂起断链")
        XCTAssertEqual(submitter.cancels.get(), 0)

        gate.release()
        await work?.value
        XCTAssertEqual(submitter.cancels.get(), 1, "刷新转只读后必须撤销待执行后台请求")
        XCTAssertEqual(afterRunCount.get(), 1)
        XCTAssertEqual(handle.completions.get().count, 1)
    }

    /// CodeRabbit #1（PRRT_kwDOTiNAK87Cg2jD）：short / long / nightly 三类后台任务在 `beforeRun()` 期间被系统取消后，
    /// 绝不启动 `BackgroundRun` 重开执行窗口或触达 `afterRun()`。
    func testBackgroundTasksDoNotStartBackgroundRunWhenCancelledDuringBeforeRun() async throws {
        enum Kind: CaseIterable { case short, long, nightly }

        for kind in Kind.allCases {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig("\(#function)-\(kind)", directory: dir, lease: window)
            rig.photo(1, generation: 1)
            await rig.start()

            let submitter = RecordingSubmitter()
            let scheduler = PlannedWakeScheduler(directory: dir.url, submitter: submitter, logger: NoopLogger(), isPaired: { true })
            let gate = LockedAsyncGate()
            let handle = FakeScheduledTaskHandle()
            let afterRunCount = Locked(0)
            let target = BackgroundTarget(
                engine: rig.engine,
                window: window,
                scheduler: scheduler,
                beforeRun: { await gate.enterAndWait() },
                afterRun: { afterRunCount.update { $0 += 1 } }
            )

            let work: Task<Void, Never>?
            switch kind {
            case .short:
                work = PPassBackgroundTasks.handleShortTask(handle, logger: rig.logger, target: { target })
            case .long:
                work = PPassBackgroundTasks.handleLongTask(handle, logger: rig.logger, target: { target })
            case .nightly:
                work = PPassBackgroundTasks.handleNightlyTask(handle, logger: rig.logger, target: { target })
            }

            await gate.waitUntilEntered()
            handle.fireExpiration()
            await eventually("\(kind) expiration completed") { handle.completions.get().count == 1 }

            gate.release()
            await work?.value

            XCTAssertEqual(rig.delivery.requests.get().count, 0, "\(kind) 在 beforeRun 期间已取消时绝不能启动 BackgroundRun")
            XCTAssertEqual(afterRunCount.get(), 0, "\(kind) 取消后绝不能执行 afterRun")
            XCTAssertFalse(window.hasExecutionTime, "\(kind) 取消后绝不能重开执行窗口")
            XCTAssertEqual(handle.completions.get().count, 1)
        }
    }

    /// #2427 R2 阻断 1 确定性交错反证：极短轮次在登记 `pending` 前已经发布 `.idle` / 收口时，
    /// 不论从 `resumeCapturingCycle`、`retryFailedCapturingCycle` 返回或 `afterCycle()` 尚未退出，
    /// `controller.request` 都必须按轮次/代次原子拒收，绝不提交孤儿后台请求；
    /// 同时不得被 `resume()` 自身先于 `startCycle` 发出的 `.idle` 误拦截。
    func testRequestRejectsOrphanSubmissionWhenShortCyclePublishedIdleBeforeRegistration() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let control = FlowControlStore(directory: dir.url)
        control.setPaused(true)
        let rig = try Rig(#function, control: control, directory: dir, lease: window)

        let controllerBox = Locked<ContinuedBackupController?>(nil)
        let afterCycleGateBox = Locked<LockedAsyncGate?>(nil)
        let ledger = ContinuedTaskProcessLedger()
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let cancelledIds = Locked<[String]>([])

        let engine = FlowEngine(
            store: rig.store,
            media: rig.source,
            importer: rig.importer,
            delivery: rig.delivery,
            probe: rig.probe,
            presence: rig.presence,
            lease: window,
            scheduler: rig.scheduler,
            control: rig.control,
            conditions: { rig.conditions.get() },
            inScope: { rig.media.isInScope($0) },
            pairingId: { rig.pairingId.get() },
            logger: rig.logger,
            clock: rig.clock.function,
            monotonic: { 0 },
            afterCycle: {
                if let gate = afterCycleGateBox.get() {
                    await gate.enterAndWait()
                }
            },
            onPairingIdAdvertised: { _ in },
            onView: { view in
                controllerBox.get()?.updateProgress(view: view)
            },
            picked: rig.picked,
            isForeground: { window.isAppActive },
            autoRuleEnabled: { rig.autoRule.get() }
        )

        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            cancelIdentifier: { id in cancelledIds.update { $0.append(id) } },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            titleThrottleInterval: 0
        )
        controllerBox.set(controller)
        controller.setTarget(engine: engine, window: window)
        await engine.start()

        window.setAppActive(true)
        let fgCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)

        // A. 极短 resume 轮次无可传项，在 `controller.request` 抵达前已结束并发布 `.idle`
        rig.autoRule.set(false)
        let rawGenA = await engine.resumeCapturingCycle()
        let genA = try XCTUnwrap(rawGenA)
        await engine.awaitIdle()
        XCTAssertFalse(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0), cycleGeneration: genA),
                       "已发布的极短 resume 轮次绝不能补建孤儿请求")
        XCTAssertFalse(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)),
                       "无活跃未完成轮次时不得提交孤儿请求")
        XCTAssertEqual(submitted.get().count, 0)
        XCTAssertEqual(ledger.count, 0)

        // B. retryFailed 极短轮次已发布 `.idle`，但 `drain()` 停留在 `afterCycle()` 门闩上（cycleActive 仍为 true）
        rig.autoRule.set(true)
        let p1 = rig.photo(1, generation: 1)
        try rig.advanceG(1)
        _ = try rig.order(p1, .failed)
        rig.delivery.hold.set(false)
        let gateB = LockedAsyncGate()
        afterCycleGateBox.set(gateB)

        let retryResult = try await engine.retryFailedCapturingCycle()
        XCTAssertEqual(retryResult.retried, 1)
        let genB = try XCTUnwrap(retryResult.cycleGeneration)
        await gateB.waitUntilEntered()
        XCTAssertTrue(engine.cycleSnapshot.isActive, "afterCycle 未退出时 cycleActive 仍为 true，但该轮已发布 idle 收口")
        XCTAssertFalse(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0), cycleGeneration: genB),
                       "即使 cycleActive 尚未置 false，只要该轮次已发布 idle 收口就必须拒收")
        XCTAssertFalse(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)),
                       "nil cycleGeneration 在当前代次已发布 idle 后同样必须拒收")
        XCTAssertEqual(submitted.get().count, 0)
        XCTAssertEqual(ledger.count, 0)

        afterCycleGateBox.set(nil)
        gateB.release()
        await engine.awaitIdle()

        // C. 新轮次在飞时：`resume()` 先于 `startCycle` 发布的轮前 `.idle` 不得误拦截真正的活跃轮次
        _ = rig.photo(2, generation: 2)
        rig.delivery.hold.set(true)
        let rawPrePauseGen = await engine.triggerCapturingCycle(.userContinue)
        let prePauseGen = try XCTUnwrap(rawPrePauseGen)
        XCTAssertGreaterThan(prePauseGen, genB)
        await eventually("photo 2 held in flight before pause") { rig.delivery.requests.get().count == 2 }
        let didPause = await engine.pause()
        XCTAssertTrue(didPause)

        let rawGenC = await engine.resumeCapturingCycle()
        let genC = try XCTUnwrap(rawGenC)
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0), cycleGeneration: genC),
                      "resume() 轮前 .idle 不得误拒同轮新启动的活跃代次")
        XCTAssertEqual(submitted.get().count, 1)
        XCTAssertEqual(ledger.count, 1)

        // 放行 p2 完成后，onView(.idle) 自动撤销 pending 且归零进程表
        let reqC = try XCTUnwrap(submitted.get().last)
        rig.delivery.release()
        await engine.awaitIdle()
        XCTAssertEqual(cancelledIds.get(), [reqC.id])
        XCTAssertEqual(ledger.count, 0)

        // D. 已收口旧代次 genC 即使在新轮次 genD 在飞期间迟到请求，也绝不能借用新轮次提交或劫持
        _ = rig.photo(3, generation: 3)
        let requestsBeforeD = rig.delivery.requests.get().count
        rig.delivery.hold.set(true)
        let rawGenD = await engine.triggerCapturingCycle(.userContinue)
        let genD = try XCTUnwrap(rawGenD)
        await eventually("photo 3 held in flight") { rig.delivery.requests.get().count == requestsBeforeD + 1 }
        XCTAssertFalse(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0), cycleGeneration: genC),
                       "旧代次迟到请求绝不能在新轮次在飞时通过准入")
        XCTAssertEqual(submitted.get().count, 1)
        XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0), cycleGeneration: genD))
        XCTAssertEqual(submitted.get().count, 2)

        controller.cancelPending(reason: "cleanup")
        rig.delivery.release()
        await engine.awaitIdle()
        XCTAssertEqual(ledger.count, 0)
    }

    /// #2427 R2 阻断 2 确定性交错反证：
    /// 1) 已正常完成的旧会话迟到 `expirationHandler` 绝不得越权关闭随后新会话的 `continuedTask` 租约；
    /// 2) 已赢得过期的旧会话在其异步过期 Task 延后恢复时，若旧租约已被关闭且新会话已接管独立租约令牌，绝不得越权关闭新会话全局租约；
    /// 3) `ExecutionWindow` 的 `ContinuedLeaseToken` 精确隔离多会话租约所有权。
    func testStaleExpirationCallbackNeverClosesNewSessionContinuedLease() async throws {
        // A & B: 控制器级跨会话过期隔离
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig(#function, directory: dir, lease: window)
            rig.photo(1, generation: 1)
            rig.delivery.hold.set(true)
            await rig.start()

            let ledger = ContinuedTaskProcessLedger()
            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let hookEnabled = Locked(false)
            let beforeExpireEntered = DispatchSemaphore(value: 0)
            let allowExpireRun = DispatchSemaphore(value: 0)
            let afterExpireDone = DispatchSemaphore(value: 0)

            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                onRecordSubmitted: { ledger.record($0) },
                onReleaseSubmitted: { ledger.remove($0) },
                onBeforeExpireTask: {
                    if hookEnabled.get() {
                        beforeExpireEntered.signal()
                        _ = allowExpireRun.wait(timeout: .now() + 5)
                    }
                },
                onAfterExpireTask: {
                    if hookEnabled.get() {
                        afterExpireDone.signal()
                    }
                },
                titleThrottleInterval: 0
            )
            controller.setTarget(engine: rig.engine, window: window)

            let fgCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)

            // A. 会话 1 正常完成后，会话 2 启动并在后台仅靠其自身 continuedTask 租约运行，此时会话 1 迟到触发 expirationHandler
            window.setAppActive(true)
            await rig.engine.trigger(.userContinue)
            await eventually("session 1 delivery in flight") { rig.delivery.requests.get().count == 1 }
            XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
            let req1 = try XCTUnwrap(submitted.get().last)
            let handle1 = FakeContinuedHandle(identifier: req1.id)
            req1.launch(handle1)
            rig.delivery.release()
            await eventually("session 1 completed normally") { handle1.completions.get().count == 1 }
            XCTAssertEqual(handle1.completions.get(), [true])
            XCTAssertFalse(window.hasContinuedTask)

            rig.photo(2, generation: 2)
            rig.delivery.hold.set(true)
            window.setAppActive(true)
            await rig.engine.trigger(.userContinue)
            await eventually("session 2 delivery in flight") { rig.delivery.requests.get().count == 2 }
            XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
            let req2 = try XCTUnwrap(submitted.get().last)
            let handle2 = FakeContinuedHandle(identifier: req2.id)
            req2.launch(handle2)
            window.setAppActive(false)
            XCTAssertTrue(window.hasContinuedTask, "此时仅剩会话 2 持有的 continuedTask 租约")

            handle1.expiration.get()?()
            XCTAssertTrue(window.hasContinuedTask, "已结束会话 1 的迟到过期回调绝不能关闭会话 2 的租约")
            let viewDuringSession2 = await rig.engine.view
            XCTAssertEqual(viewDuringSession2.state, .running)
            XCTAssertTrue(handle2.completions.get().isEmpty)

            rig.delivery.release()
            await eventually("session 2 completed normally after stale expiration") { handle2.completions.get().count == 1 }
            XCTAssertEqual(handle2.completions.get(), [true])
            XCTAssertFalse(window.hasContinuedTask)
            XCTAssertEqual(ledger.count, 0)

            // B. 会话 1 赢得过期后异步 Task 暂停在关闭租约前 -> cancelAll 结束会话 1 -> 会话 2 打开新租约令牌并撤掉前台 ->
            // 放行会话 1 的异步过期 Task 恢复执行，绝不得越权关闭会话 2 的租约或误停引擎
            rig.photo(3, generation: 3)
            rig.delivery.hold.set(true)
            window.setAppActive(true)
            await rig.engine.trigger(.userContinue)
            await eventually("session 3 delivery in flight") { rig.delivery.requests.get().count == 3 }
            XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
            let req3 = try XCTUnwrap(submitted.get().last)
            let handle3 = FakeContinuedHandle(identifier: req3.id)
            req3.launch(handle3)
            window.setAppActive(false)
            XCTAssertTrue(window.hasContinuedTask)

            hookEnabled.set(true)
            handle3.expiration.get()?()
            XCTAssertFalse(window.hasContinuedTask, "GEL4H：到期回调返回前必须同步释放本会话租约令牌")
            XCTAssertEqual(beforeExpireEntered.wait(timeout: .now() + 5), .success)

            controller.cancelAll()
            XCTAssertEqual(handle3.completions.get(), [false])
            XCTAssertFalse(window.hasContinuedTask)

            window.setAppActive(true)
            XCTAssertTrue(controller.request(origin: .foregroundUserAction, context: fgCtx, initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)))
            let req4 = try XCTUnwrap(submitted.get().last)
            let handle4 = FakeContinuedHandle(identifier: req4.id)
            req4.launch(handle4)
            window.setAppActive(false)
            XCTAssertTrue(window.hasContinuedTask, "会话 4 已打开新租约令牌")

            allowExpireRun.signal()
            XCTAssertEqual(afterExpireDone.wait(timeout: .now() + 5), .success)
            hookEnabled.set(false)

            XCTAssertTrue(window.hasContinuedTask, "旧会话 3 异步恢复的过期回调绝不能跨会话关闭新会话 4 的租约")
            let viewDuringSession4 = await rig.engine.view
            XCTAssertEqual(viewDuringSession4.state, .running)
            XCTAssertTrue(handle4.completions.get().isEmpty)

            rig.delivery.release()
            await eventually("session 4 completed cleanly after stale expire task finished") { handle4.completions.get().count == 1 }
            XCTAssertEqual(handle4.completions.get(), [true])
            XCTAssertFalse(window.hasContinuedTask)
            XCTAssertEqual(ledger.count, 0)
        }

        // C. ExecutionWindow 令牌级直接隔离验证
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig(#function, directory: dir, lease: window)
            rig.photo(1, generation: 1)
            rig.delivery.hold.set(true)
            await rig.start()

            let t1 = window.openContinuedTaskLease()
            let t2 = window.openContinuedTaskLease()
            XCTAssertTrue(window.hasContinuedTask)
            await rig.engine.trigger(.userContinue)
            await eventually("direct token delivery held") { rig.delivery.requests.get().count == 1 }

            await BackgroundRun.expireContinued(engine: rig.engine, window: window, leaseToken: t1)
            XCTAssertTrue(window.hasContinuedTask, "关闭 t1 不得影响仍持有的 t2 租约")
            let viewWhileT2Held = await rig.engine.view
            XCTAssertEqual(viewWhileT2Held.state, .running)

            // 重复用失效令牌 t1 过期必须幂等空操作，绝不影响 t2
            await BackgroundRun.expireContinued(engine: rig.engine, window: window, leaseToken: t1)
            XCTAssertTrue(window.hasContinuedTask)

            XCTAssertTrue(window.closeContinuedTaskLease(t2))
            XCTAssertFalse(window.hasContinuedTask)
            XCTAssertFalse(window.closeContinuedTaskLease(t2))
            rig.delivery.release()
            await rig.engine.awaitIdle()
        }
    }

    /// #2427 R3 阻断 1 确定性交错反证：
    /// A) 所属用户轮次已结算且 `onView` 尚未撤单时，`handleLaunch` 抢在 `submitContinued` 返回前到达：
    ///    必须在启动入口处同步核验所属代次并拒绝开启 `active`，让 `:769` 返回 `false`，绝不复活占用后续自动轮次；
    /// B) 显式手选请求在 `submitContinued` 返回前切后台先被 `onAppBackground()` 打断轮次且仍有在队手选项时，
    ///    `handleLaunch` 仍必须保留并接力完成手选传输（`request` 返回 `true`）。
    func testHandleLaunchBeforeSubmitReturnsRejectsSettledCycleWithoutHijackingAutoRoundAndPreservesPickedHandoff() async throws {
        struct StubPayload: PickedPayload {}

        // A. 引擎先结算且未及通过 onView 撤单，随后无关自动轮次开启期间，handleLaunch 抢在 submitContinued 返回前触发
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig(#function, directory: dir, lease: window)
            rig.photo(1, generation: 1)
            rig.delivery.hold.set(true)
            await rig.start()

            let ledger = ContinuedTaskProcessLedger()
            let submitEntered = DispatchSemaphore(value: 0)
            let allowSubmitReturn = DispatchSemaphore(value: 0)
            let requestDone = DispatchSemaphore(value: 0)
            let openedCount = Locked(0)
            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])

            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    submitEntered.signal()
                    _ = allowSubmitReturn.wait(timeout: .now() + 5)
                    return true
                },
                onRecordSubmitted: { ledger.record($0) },
                onReleaseSubmitted: { ledger.remove($0) },
                titleThrottleInterval: 0
            )
            controller.setTarget(engine: rig.engine, window: window)
            controller.setOnWindowOpened { openedCount.update { $0 += 1 } }

            window.setAppActive(true)
            let rawGen1 = await rig.engine.triggerCapturingCycle(.userContinue)
            let gen1 = try XCTUnwrap(rawGen1)
            await eventually("round 1 delivery in flight") { rig.delivery.requests.get().count == 1 }

            let fgCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
            let requestResult = Locked<Bool?>(nil)
            DispatchQueue.global().async {
                let ok = controller.request(
                    origin: .foregroundUserAction,
                    context: fgCtx,
                    initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                    cycleGeneration: gen1
                )
                requestResult.set(ok)
                requestDone.signal()
            }

            XCTAssertEqual(submitEntered.wait(timeout: .now() + 5), .success)
            let entry1 = try XCTUnwrap(submitted.get().first)

            // 轮次 1 先结算至 idle（刻意不通过 onView 调 updateProgress），随后启动无关的自动备份轮次 2
            rig.delivery.release()
            await rig.engine.awaitIdle()
            rig.photo(2, generation: 2)
            rig.delivery.hold.set(true)
            _ = await rig.engine.trigger(.mediaChange)
            await eventually("auto round 2 delivery in flight") { rig.delivery.requests.get().count == 2 }
            let cycleDuringAuto = rig.engine.cycleSnapshot
            XCTAssertTrue(cycleDuringAuto.isActive)
            XCTAssertGreaterThan(cycleDuringAuto.generation, gen1)
            XCTAssertGreaterThanOrEqual(cycleDuringAuto.settledGeneration, gen1)

            // 在 submitContinued 尚未返回前触发 handleLaunch：必须同步核验所属代次已结算并拒绝开启 active
            let handle1 = FakeContinuedHandle(identifier: entry1.id)
            entry1.launch(handle1)
            XCTAssertFalse(window.hasContinuedTask, "已结算旧代次绝不能打开 continuedTask 租约")
            XCTAssertEqual(openedCount.get(), 0, "已结算旧代次绝不能通知窗口打开")
            XCTAssertEqual(handle1.completions.get(), [true])
            XCTAssertEqual(handle1.titles.get().last?.0, "Backup complete")
            XCTAssertEqual(handle1.progress.completedUnitCount, handle1.progress.totalUnitCount)
            XCTAssertEqual(ledger.count, 0)

            // 放行 submitContinued 返回：:769 返回路径必须感知在返回前已被撤单收口，返回 false
            allowSubmitReturn.signal()
            XCTAssertEqual(requestDone.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(requestResult.get(), false, "已被 handleLaunch 按过期代次拒绝时 request 必须返回 false")
            XCTAssertFalse(window.hasContinuedTask)
            XCTAssertEqual(ledger.count, 0)

            // 确认旧句柄绝不会在后续自动轮次 2 期间被 updateProgress 复活更新
            let titleCountBeforeAutoProgress = handle1.titles.get().count
            controller.updateProgress(
                view: EngineView(
                    state: .running,
                    pending: 1,
                    doneThisRound: 0,
                    current: CurrentItem(orderId: 2, fileName: "IMG_AUTO.HEIC", bytesSent: 500, totalBytes: 1_000)
                ),
                now: Date(timeIntervalSince1970: 1_800_000_000)
            )
            XCTAssertEqual(handle1.titles.get().count, titleCountBeforeAutoProgress, "旧句柄绝不能被后续自动轮次的进度更新复用")

            rig.delivery.release()
            await rig.engine.awaitIdle()
        }

        // B. 正向用例：显式手选请求在 submitContinued 返回前切后台先被 onAppBackground() 打断，handleLaunch 仍保留并完成手选接力
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig(#function, directory: dir, lease: window)
            rig.autoRule.set(false)
            window.setAppActive(true)
            rig.foreground.set(true)
            rig.delivery.hold.set(true)
            await rig.start()

            let ledger = ContinuedTaskProcessLedger()
            let submitEntered = DispatchSemaphore(value: 0)
            let allowSubmitReturn = DispatchSemaphore(value: 0)
            let requestDone = DispatchSemaphore(value: 0)
            let openedCount = Locked(0)
            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])

            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    submitEntered.signal()
                    _ = allowSubmitReturn.wait(timeout: .now() + 5)
                    return true
                },
                onRecordSubmitted: { ledger.record($0) },
                onReleaseSubmitted: { ledger.remove($0) },
                titleThrottleInterval: 0
            )
            controller.setTarget(
                engine: rig.engine,
                window: window,
                hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
                pickedState: { [picked = rig.picked] in picked.currentState() }
            )
            controller.setOnWindowOpened { openedCount.update { $0 += 1 } }

            let (_, pickedBatchGen) = rig.picked.addBatchCapturingGeneration([
                (fileName: "pick1.mov", mimeType: "video/quicktime", payload: StubPayload()),
                (fileName: "pick2.mov", mimeType: "video/quicktime", payload: StubPayload()),
            ])
            let rawPickedGen = await rig.engine.triggerCapturingCycle(.pickedAdded)
            let pickedGen = try XCTUnwrap(rawPickedGen)
            await eventually("picked 1 held in flight") { rig.delivery.requests.get().count == 1 }

            let pickedCtx = ContinuedBackupContext(
                isForeground: true,
                isPaired: true,
                phase: .running,
                pending: 0,
                processingPicked: true,
                hasOpenPicked: true
            )
            let requestResult = Locked<Bool?>(nil)
            DispatchQueue.global().async {
                let ok = controller.request(
                    origin: .foregroundPicked,
                    context: pickedCtx,
                    initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 2, percent: 0),
                    cycleGeneration: pickedGen,
                    pickedBatchGeneration: pickedBatchGen
                )
                requestResult.set(ok)
                requestDone.signal()
            }

            XCTAssertEqual(submitEntered.wait(timeout: .now() + 5), .success)
            let pickedReq = try XCTUnwrap(submitted.get().first)

            // 提交未返回前即切后台：onAppBackground 打断当前轮次（cycle 已结算），但手选队列仍有两项待传
            window.setAppActive(false)
            rig.foreground.set(false)
            await rig.engine.onAppBackground()
            XCTAssertFalse(rig.engine.cycleSnapshot.isActive)
            XCTAssertGreaterThanOrEqual(rig.engine.cycleSnapshot.settledGeneration, pickedGen)
            XCTAssertTrue(rig.picked.hasOpen())

            rig.delivery.release()
            let pickedHandle = FakeContinuedHandle(identifier: pickedReq.id)
            pickedReq.launch(pickedHandle)
            XCTAssertEqual(openedCount.get(), 1, "显式手选请求切后台打断后仍必须获准打开 continuedTask 接力窗口")

            allowSubmitReturn.signal()
            XCTAssertEqual(requestDone.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(requestResult.get(), true)

            await eventually("picked handoff completed") { pickedHandle.completions.get().count == 1 }
            XCTAssertEqual(pickedHandle.completions.get(), [true])
            XCTAssertEqual(rig.picked.summary(), PickedBatchSummary(total: 2, delivered: 2, alreadyThere: 0, failed: 0, interrupted: false))
            XCTAssertFalse(window.hasContinuedTask)
            XCTAssertEqual(ledger.count, 0)
        }
    }

    /// #2427 R4（GEL31 + GEL4W）：
    /// 1) 之前已全部完成的旧手选批次（10 张）不得在后续普通自动轮（1 张）里拉高进度总数（11/11）；
    /// 2) 本次显式手选批次存在失败项时，不得在 `.idle` 时虚报 `"Backup complete"` / `100%` / `success: true`，必须以 `false` 收口；
    /// 3) 旧手选批次的失败历史不得污染随后另起的一轮自动备份。
    func testContinuedTaskExcludesOldSettledPickedBatchAndFailsWhenCurrentPickedBatchHasFailures() async throws {
        struct StubPayload: PickedPayload {}

        // A. GEL31：旧的 10 张已结算手选批次不得混入后续 1 张自动轮次总项数
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig(#function, directory: dir, lease: window)
            let controllerBox = Locked<ContinuedBackupController?>(nil)
            let engine = FlowEngine(
                store: rig.store,
                media: rig.source,
                importer: rig.importer,
                delivery: rig.delivery,
                probe: rig.probe,
                presence: rig.presence,
                lease: window,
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
                onView: { view in
                    controllerBox.get()?.updateProgress(view: view, picked: rig.picked.summary())
                },
                picked: rig.picked,
                isForeground: { window.isAppActive },
                autoRuleEnabled: { rig.autoRule.get() }
            )
            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                titleThrottleInterval: 0
            )
            controllerBox.set(controller)
            controller.setTarget(
                engine: engine,
                window: window,
                hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
                pickedState: { [picked = rig.picked] in picked.currentState() }
            )
            await engine.start()

            window.setAppActive(true)
            let settledItems = (1...10).map { idx in (fileName: "old\(idx).jpg", mimeType: "image/jpeg", payload: StubPayload() as PickedPayload) }
            rig.picked.addBatch(settledItems)
            _ = await engine.trigger(.pickedAdded)
            await engine.awaitIdle()
            XCTAssertEqual(rig.picked.summary()?.settled, 10)
            XCTAssertEqual(rig.picked.summary()?.open, 0)

            // 启动 1 张普通自动备份（无手选）
            rig.photo(1, generation: 1)
            rig.delivery.hold.set(true)
            let rawAutoGen = await engine.triggerCapturingCycle(.userContinue)
            let autoGen = try XCTUnwrap(rawAutoGen)
            await eventually("single auto photo held") { rig.delivery.requests.get().count == 11 }

            let autoCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
            XCTAssertTrue(controller.request(
                origin: .foregroundUserAction,
                context: autoCtx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                cycleGeneration: autoGen
            ))
            let req = try XCTUnwrap(submitted.get().last)
            let handle = FakeContinuedHandle(identifier: req.id)
            req.launch(handle)
            XCTAssertEqual(handle.progress.totalUnitCount, 1_000, "GEL31：已结算的旧 10 项手选批次绝不能并入本次 1 项自动备份进度总单位")

            rig.delivery.release()
            await eventually("single auto task completed") { handle.completions.get().count == 1 }
            XCTAssertEqual(handle.completions.get(), [true])
            XCTAssertEqual(handle.titles.get().last?.0, "Backup complete")
            XCTAssertEqual(handle.titles.get().last?.1, "Completed 1 of 1 · 100%")
        }

        // B & C. GEL4W：本次手选失败时必须以 success=false 收口（不报 Backup complete 100%），且后续自动轮不受旧失败影响
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig(#function, directory: dir, lease: window)
            rig.autoRule.set(false)
            let controllerBox = Locked<ContinuedBackupController?>(nil)
            let engine = FlowEngine(
                store: rig.store,
                media: rig.source,
                importer: rig.importer,
                delivery: rig.delivery,
                probe: rig.probe,
                presence: rig.presence,
                lease: window,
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
                onView: { view in
                    controllerBox.get()?.updateProgress(view: view, picked: rig.picked.summary())
                },
                picked: rig.picked,
                isForeground: { window.isAppActive },
                autoRuleEnabled: { rig.autoRule.get() }
            )
            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                titleThrottleInterval: 0
            )
            controllerBox.set(controller)
            controller.setTarget(
                engine: engine,
                window: window,
                hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
                pickedState: { [picked = rig.picked] in picked.currentState() }
            )
            await engine.start()

            window.setAppActive(true)
            rig.delivery.hold.set(true)
            rig.delivery.script.update {
                // `itemFailure` 会立即重试 1 次；两次均失败后标记该手选项为 `.failed`
                $0.append { _ in .itemFailure("corrupt_picked") }
                $0.append { _ in .itemFailure("corrupt_picked") }
            }
            let (_, failBatchGen) = rig.picked.addBatchCapturingGeneration([
                (fileName: "broken.mov", mimeType: "video/quicktime", payload: StubPayload())
            ])
            let rawPickedGen = await engine.triggerCapturingCycle(.pickedAdded)
            let pickedGen = try XCTUnwrap(rawPickedGen)
            await eventually("failing picked held") { rig.delivery.requests.get().count == 1 }

            let pickedCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
            XCTAssertTrue(controller.request(
                origin: .foregroundPicked,
                context: pickedCtx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                cycleGeneration: pickedGen,
                pickedBatchGeneration: failBatchGen
            ))
            let reqFail = try XCTUnwrap(submitted.get().last)
            let handleFail = FakeContinuedHandle(identifier: reqFail.id)
            reqFail.launch(handleFail)
            rig.delivery.release()

            await eventually("failing picked finished") { handleFail.completions.get().count == 1 }
            XCTAssertEqual(rig.picked.summary()?.failed, 1)
            XCTAssertEqual(handleFail.completions.get(), [false], "GEL4W：本批次手选有失败项时绝不能报 success=true")
            XCTAssertFalse(handleFail.titles.get().contains { $0.0 == "Backup complete" }, "GEL4W：失败手选绝不能显示 Backup complete 100%")

            // C. 后续全新自动备份轮次不受先前失败手选批次污染，正常报 true
            rig.autoRule.set(true)
            rig.photo(2, generation: 2)
            rig.delivery.hold.set(true)
            let rawAutoAfter = await engine.triggerCapturingCycle(.userContinue)
            let autoAfter = try XCTUnwrap(rawAutoAfter)
            await eventually("subsequent auto held") { rig.delivery.requests.get().count == 2 }
            let autoCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
            XCTAssertTrue(controller.request(
                origin: .foregroundUserAction,
                context: autoCtx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                cycleGeneration: autoAfter
            ))
            let reqAuto = try XCTUnwrap(submitted.get().last)
            let handleAuto = FakeContinuedHandle(identifier: reqAuto.id)
            reqAuto.launch(handleAuto)
            rig.delivery.release()

            await eventually("subsequent auto finished cleanly") { handleAuto.completions.get().count == 1 }
            XCTAssertEqual(handleAuto.completions.get(), [true], "旧批次手选失败绝不能污染后续自动轮次")
        }
    }

    /// #2427 R4（GEL4B + GEL4O）：
    /// 1) 轮次 A 结算进入非暂停 `.waiting(...)` 时，若已有更新代次轮次 B 在队，绝不得误撤轮次 B 的 pending 请求；而 B 自己进入 `.waiting` 时必须撤单；
    /// 2) `FlowEngine.drain()` 因取消走 `pendingStopReason` 退出前，必须先把已合并但未执行的代次标为已结算再发布最终等待态。
    func testPreviousRoundWaitingDoesNotCancelQueuedGenerationAndCancelExitSettlesCoalescedGeneration() async throws {
        // A. GEL4B：轮次 A 的 .waiting(.desktopUnreachable) 不误撤已排队的轮次 B，轮次 B 自己的 .waiting(.wifi) 才撤销 B
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig(#function, directory: dir, lease: window)
            rig.photo(1, generation: 1)

            let engineRef = Locked<FlowEngine?>(nil)
            let controllerBox = Locked<ContinuedBackupController?>(nil)
            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let cancelledIds = Locked<[String]>([])
            let cancelsAtRoundAWaiting = Locked<[String]?>(nil)
            let cycleAtRoundAWaiting = Locked<FlowEngine.CycleSnapshot?>(nil)

            let engine = FlowEngine(
                store: rig.store,
                media: rig.source,
                importer: rig.importer,
                delivery: rig.delivery,
                probe: rig.probe,
                presence: rig.presence,
                lease: window,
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
                onView: { view in
                    controllerBox.get()?.updateProgress(view: view, picked: rig.picked.summary())
                    if view.state == .waiting, view.waitReason == .desktopUnreachable {
                        cancelsAtRoundAWaiting.set(cancelledIds.get())
                        cycleAtRoundAWaiting.set(engineRef.get()?.cycleSnapshot)
                    }
                },
                picked: rig.picked,
                isForeground: { window.isAppActive },
                autoRuleEnabled: { rig.autoRule.get() }
            )
            engineRef.set(engine)
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                cancelIdentifier: { id in cancelledIds.update { $0.append(id) } },
                titleThrottleInterval: 0
            )
            controllerBox.set(controller)
            controller.setTarget(engine: engine, window: window)
            await engine.start()

            window.setAppActive(true)
            rig.conditions.set(Conditions(wifiOnly: false))
            rig.probe.hold.set(true)
            rig.probe.result.set(.unreachable)
            _ = await engine.triggerCapturingCycle(.mediaChange)
            await eventually("round A parked at probe") { rig.probe.calls.get() == 1 }

            // 轮次 A 仍在 probe 期间，用户主动触发轮次 B 并提交持续任务请求
            let rawGenB = await engine.triggerCapturingCycle(.userContinue)
            let genB = try XCTUnwrap(rawGenB)
            let fgCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
            XCTAssertTrue(controller.request(
                origin: .foregroundUserAction,
                context: fgCtx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                cycleGeneration: genB
            ))
            let reqB = try XCTUnwrap(submitted.get().last)

            // 先切条件为仅 Wi-Fi 但无 Wi-Fi 使得轮次 B 自己进入 .waiting(.wifi)；再放行 A 返回 .unreachable
            rig.conditions.set(Conditions(wifiOnly: true, onUnmetered: false))
            rig.probe.releaseHold()
            await engine.awaitIdle()

            let observedCancelsAtA = try XCTUnwrap(cancelsAtRoundAWaiting.get())
            let observedCycleAtA = try XCTUnwrap(cycleAtRoundAWaiting.get())
            XCTAssertTrue(observedCancelsAtA.isEmpty, "GEL4B：轮次 A 的 .waiting 不得误撤已排队的新代次轮次 B 请求")
            XCTAssertTrue(observedCycleAtA.isActive)
            XCTAssertLessThan(observedCycleAtA.settledGeneration, genB)
            XCTAssertEqual(cancelledIds.get(), [reqB.id], "轮次 B 自身进入非接力等待后必须立刻撤单")
            XCTAssertEqual(rig.probe.calls.get(), 1)
        }

        // B. GEL4O：drain() 因取消走 pendingStopReason 退出时，必须在发布最终等待态前先将已合并代次标为已结算
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig(#function, directory: dir, lease: window)
            rig.photo(1, generation: 1)

            let engineRef = Locked<FlowEngine?>(nil)
            let cycleAtWaitPublish = Locked<FlowEngine.CycleSnapshot?>(nil)
            let engine = FlowEngine(
                store: rig.store,
                media: rig.source,
                importer: rig.importer,
                delivery: rig.delivery,
                probe: rig.probe,
                presence: rig.presence,
                lease: window,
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
                onView: { view in
                    if view.state == .waiting, view.waitReason == .executionBlocked {
                        cycleAtWaitPublish.set(engineRef.get()?.cycleSnapshot)
                    }
                },
                picked: rig.picked,
                isForeground: { window.isAppActive },
                autoRuleEnabled: { rig.autoRule.get() }
            )
            engineRef.set(engine)
            await engine.start()

            window.setFinishingTime(true)
            rig.delivery.hold.set(true)
            _ = await engine.triggerCapturingCycle(.mediaChange)
            await eventually("round A delivery held before cancel-exit") { rig.delivery.requests.get().count == 1 }

            let rawGenB = await engine.triggerCapturingCycle(.userContinue)
            let genB = try XCTUnwrap(rawGenB)
            await BackgroundRun.expireFinishingTime(engine: engine, window: window)

            let snapAtPublish = try XCTUnwrap(cycleAtWaitPublish.get())
            XCTAssertGreaterThanOrEqual(snapAtPublish.settledGeneration, genB, "GEL4O：取消退出发布最终等待态前必须将未执行的已合并代次标为已结算")
        }
    }

    /// #2427 R4（Item 8 + GEL4h）：
    /// 1) 显式手选接力严格绑定原批次代次：若原手选批次已被清掉或开启新批次，旧请求必须在准入与 handleLaunch 被拒；
    /// 2) 共享测试桩 `HoldGate` 在并发 `hold.set(true)` / `release()` 交叉竞争下绝不丢失唤醒。
    func testPickedHandoffBindsToOwningBatchAndHoldGateNeverLosesWakeup() async throws {
        struct StubPayload: PickedPayload {}

        // 1. Item 8：旧手选批次请求绝不得借由后续新手选批次复活接力
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig(#function, directory: dir, lease: window)
            rig.autoRule.set(false)
            window.setAppActive(true)
            rig.foreground.set(true)
            rig.delivery.hold.set(true)
            await rig.start()

            let ledger = ContinuedTaskProcessLedger()
            let submitEntered = DispatchSemaphore(value: 0)
            let allowSubmitReturn = DispatchSemaphore(value: 0)
            let requestDone = DispatchSemaphore(value: 0)
            let openedCount = Locked(0)
            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])

            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    submitEntered.signal()
                    _ = allowSubmitReturn.wait(timeout: .now() + 5)
                    return true
                },
                onRecordSubmitted: { ledger.record($0) },
                onReleaseSubmitted: { ledger.remove($0) },
                titleThrottleInterval: 0
            )
            controller.setTarget(
                engine: rig.engine,
                window: window,
                hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
                pickedState: { [picked = rig.picked] in picked.currentState() }
            )
            controller.setOnWindowOpened { openedCount.update { $0 += 1 } }

            let (_, batch1) = rig.picked.addBatchCapturingGeneration([
                (fileName: "b1.mov", mimeType: "video/quicktime", payload: StubPayload())
            ])
            let rawGen1 = await rig.engine.triggerCapturingCycle(.pickedAdded)
            let gen1 = try XCTUnwrap(rawGen1)
            await eventually("batch 1 in flight") { rig.delivery.requests.get().count == 1 }

            let pickedCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
            let requestResult = Locked<Bool?>(nil)
            DispatchQueue.global().async {
                let ok = controller.request(
                    origin: .foregroundPicked,
                    context: pickedCtx,
                    initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                    cycleGeneration: gen1,
                    pickedBatchGeneration: batch1
                )
                requestResult.set(ok)
                requestDone.signal()
            }

            XCTAssertEqual(submitEntered.wait(timeout: .now() + 5), .success)
            let req1 = try XCTUnwrap(submitted.get().first)

            // 批次 1 完成且被清零后，用户新选了批次 2（此时 rig.picked.hasOpen() 为 true，但属于 batch2 != batch1）
            rig.delivery.release()
            await rig.engine.awaitIdle()
            rig.delivery.hold.set(true)
            let (_, batch2) = rig.picked.addBatchCapturingGeneration([
                (fileName: "b2.mov", mimeType: "video/quicktime", payload: StubPayload())
            ])
            XCTAssertNotEqual(batch2, batch1)

            // 此时带 batch1 的迟到 request 与 handleLaunch 均不得借 batch2 复活
            XCTAssertFalse(controller.request(
                origin: .foregroundPicked,
                context: pickedCtx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                cycleGeneration: gen1,
                pickedBatchGeneration: batch1
            ), "过期的旧批次代次不得通过 request 准入")

            let handle1 = FakeContinuedHandle(identifier: req1.id)
            req1.launch(handle1)
            XCTAssertFalse(window.hasContinuedTask, "原批次已结束且当前活跃的是 batch2 时，batch1 的 handleLaunch 绝不能开启租约")
            XCTAssertEqual(openedCount.get(), 0)
            XCTAssertEqual(handle1.completions.get(), [true])

            allowSubmitReturn.signal()
            XCTAssertEqual(requestDone.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(requestResult.get(), false)
            XCTAssertEqual(ledger.count, 0)

            rig.delivery.release()
            await rig.engine.awaitIdle()
        }

        // 2. GEL4h：HoldGate 在先放行与高并发交叉时绝不丢唤醒挂死
        do {
            let delivery = FakeDelivery()
            let sampleReq = DeliveryRequest(
                orderId: 1,
                pairingId: "e1",
                contentHash: "blake3:c1",
                details: MediaDetails(
                    snapshot: MediaSnapshot(mediaId: "m001", sourceVersion: "v1", bucketId: "B7"),
                    fileName: "a.jpg",
                    mimeType: "image/jpeg",
                    sizeBytes: 10,
                    captureAtMs: 0
                ),
                source: "auto"
            )
            for _ in 0..<25 {
                delivery.hold.set(true)
                let task = Task { try await delivery.deliver(sampleReq, onProgress: { _ in }) }
                delivery.release()
                _ = try await task.value
            }
        }
    }

    /// #2427 R5 阻断 1a：手选首项在 `controller.request` 调用前即快速失败时，入队回执捕获的失败基线必须为 0，
    /// 绝不允许将该首项失败吞进后续基线而误报 `"Backup complete"` / `100%` / `success: true`。
    func testPickedFastFailureBeforeRequestNeverSwallowedIntoBaseline() async throws {
        struct StubPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.autoRule.set(false)
        window.setAppActive(true)
        rig.foreground.set(true)

        let controllerBox = Locked<ContinuedBackupController?>(nil)
        let engine = FlowEngine(
            store: rig.store,
            media: rig.source,
            importer: rig.importer,
            delivery: rig.delivery,
            probe: rig.probe,
            presence: rig.presence,
            lease: window,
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
            onView: { view in
                controllerBox.get()?.updateProgress(view: view, picked: rig.picked.summary())
            },
            picked: rig.picked,
            isForeground: { window.isAppActive },
            autoRuleEnabled: { rig.autoRule.get() }
        )
        let ledger = ContinuedTaskProcessLedger()
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            titleThrottleInterval: 0
        )
        controllerBox.set(controller)
        controller.setTarget(
            engine: engine,
            window: window,
            hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
            pickedState: { [picked = rig.picked] in picked.currentState() },
            retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
            releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) }
        )
        await engine.start()

        // 首项连续两次失败直接落失败终态；第二项开始时再 hold 住传输以便在首项已失败后调用 controller.request
        rig.delivery.script.update {
            $0.append { _ in .itemFailure("fast_fail_item_1") }
            $0.append { _ in .itemFailure("fast_fail_item_1") }
        }
        let secondItemHoldArmed = Locked(false)
        rig.delivery.onStart.set { [delivery = rig.delivery] req in
            if req.details.fileName == "secondOk.mov" {
                delivery.hold.set(true)
                secondItemHoldArmed.set(true)
            }
        }

        // 1. 启动引擎前原子入队并捕获批次回执（此时 baselineFailed == 0）
        let receipt = rig.picked.addBatchCapturingReceipt([
            (fileName: "fastFail.mov", mimeType: "video/quicktime", payload: StubPayload()),
            (fileName: "secondOk.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        XCTAssertEqual(receipt.baselineFailed, 0)
        XCTAssertEqual(receipt.total, 2)

        // 2. 启动引擎，等待首项在 request() 之前就已失败落盘、第二项已确认 hold 挂起在传输中
        let rawGen = await engine.triggerCapturingCycle(.pickedAdded)
        let cycleGen = try XCTUnwrap(rawGen)
        await eventually("item 1 already failed and item 2 hold armed before controller.request") {
            rig.picked.summary()?.failed == 1 && rig.delivery.requests.get().count == 3 && secondItemHoldArmed.get()
        }
        XCTAssertTrue(rig.picked.hasOpen())

        // 3. 此时才调用 controller.request：必须沿用入队时捕获的 baselineFailed == 0
        let pickedCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
        XCTAssertTrue(controller.request(
            origin: .foregroundPicked,
            context: pickedCtx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: receipt.total, percent: 0),
            cycleGeneration: cycleGen,
            pickedBatchGeneration: receipt.batchGeneration,
            pickedBatchReceipt: receipt
        ))
        let req = try XCTUnwrap(submitted.get().last)
        let handle = FakeContinuedHandle(identifier: req.id)
        req.launch(handle)

        rig.delivery.release()
        await eventually("fast-fail picked session completed") { handle.completions.get().count == 1 }
        XCTAssertEqual(rig.picked.summary(), PickedBatchSummary(total: 2, delivered: 1, alreadyThere: 0, failed: 1, interrupted: false, incompleteFileNames: ["fastFail.mov"]))
        XCTAssertEqual(handle.completions.get(), [false], "入队后首项快失败绝不得被当作基线吞掉而报 success=true")
        XCTAssertFalse(handle.titles.get().contains { $0.0 == "Backup complete" }, "存在快失败项时绝不得展示 Backup complete 100%")
        XCTAssertEqual(ledger.count, 0)
    }

    /// #2427 R5 阻断 1b：失败的手选批次 A 即使被新批次 B 替换：
    /// A) 活跃会话 A 结束时仍按被保留的 A 批次结果判定失败（收口后自动释放 A 的保留汇总）；
    /// B) 尚处于 `.submitted` 或 `.submitting` 的挂起请求 A 必须按 A 批次失败语义退役并撤单，绝不跨批重绑到新批次 B。
    func testReplacedFailedPickedBatchNeverReportsCompleteAndNeverRebindsHandoffToNewBatch() async throws {
        struct StubPayload: PickedPayload {}

        // Part A：活跃会话 A 的批次在 afterCycle 收口前被新批次 B 替换，A 仍按失败收口且不滞留旧汇总
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig("\(#function)_A", directory: dir, lease: window)
            rig.autoRule.set(false)
            window.setAppActive(true)
            rig.foreground.set(true)

            let afterCycleCalls = Locked(0)
            let gateA = LockedAsyncGate()
            let controllerBox = Locked<ContinuedBackupController?>(nil)
            let engine = FlowEngine(
                store: rig.store,
                media: rig.source,
                importer: rig.importer,
                delivery: rig.delivery,
                probe: rig.probe,
                presence: rig.presence,
                lease: window,
                scheduler: rig.scheduler,
                control: rig.control,
                conditions: { rig.conditions.get() },
                inScope: { rig.media.isInScope($0) },
                pairingId: { rig.pairingId.get() },
                logger: rig.logger,
                clock: rig.clock.function,
                monotonic: { 0 },
                afterCycle: {
                    let count = afterCycleCalls.update { $0 += 1; return $0 }
                    if count == 1 {
                        await gateA.enterAndWait()
                    }
                },
                onPairingIdAdvertised: { _ in },
                onView: { view in
                    controllerBox.get()?.updateProgress(view: view, picked: rig.picked.summary())
                },
                picked: rig.picked,
                isForeground: { window.isAppActive },
                autoRuleEnabled: { rig.autoRule.get() }
            )
            let ledger = ContinuedTaskProcessLedger()
            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                onRecordSubmitted: { ledger.record($0) },
                onReleaseSubmitted: { ledger.remove($0) },
                titleThrottleInterval: 0
            )
            controllerBox.set(controller)
            controller.setTarget(
                engine: engine,
                window: window,
                hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
                pickedState: { [picked = rig.picked] in picked.currentState() },
                retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
                releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) }
            )
            await engine.start()

            rig.delivery.hold.set(true)
            rig.delivery.script.update {
                $0.append { _ in .itemFailure("fail_A") }
                $0.append { _ in .itemFailure("fail_A") }
            }
            let receiptA = rig.picked.addBatchCapturingReceipt([
                (fileName: "failA.mov", mimeType: "video/quicktime", payload: StubPayload()),
            ])
            let rawGenA = await engine.triggerCapturingCycle(.pickedAdded)
            let genA = try XCTUnwrap(rawGenA)
            await eventually("batch A held") { rig.delivery.requests.get().count == 1 }

            let ctxA = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
            XCTAssertTrue(controller.request(
                origin: .foregroundPicked,
                context: ctxA,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                cycleGeneration: genA,
                pickedBatchReceipt: receiptA
            ))
            let reqA = try XCTUnwrap(submitted.get().last)
            let handleA = FakeContinuedHandle(identifier: reqA.id)
            reqA.launch(handleA)
            XCTAssertTrue(window.hasContinuedTask)

            rig.delivery.release()
            await gateA.waitUntilEntered()
            XCTAssertEqual(rig.picked.summary(forBatchGeneration: receiptA.batchGeneration)?.failed, 1)

            // 在会话 A 的 awaitIdle 返回前，用户入队新批次 B 顶替了当前 picked ledger
            rig.delivery.hold.set(true)
            let receiptB = rig.picked.addBatchCapturingReceipt([
                (fileName: "okB.mov", mimeType: "video/quicktime", payload: StubPayload()),
            ])
            XCTAssertNotEqual(receiptB.batchGeneration, receiptA.batchGeneration)
            XCTAssertEqual(rig.picked.summary()?.failed, 0, "当前活跃汇总已切换为无失败的批次 B")
            XCTAssertEqual(rig.picked.summary(forBatchGeneration: receiptA.batchGeneration)?.failed, 1, "已保留的批次 A 失败结果在会话 A 关闭前必须可读")

            gateA.release()
            await eventually("session A closed") { handleA.completions.get().count == 1 }
            XCTAssertEqual(handleA.completions.get(), [false], "失败批次 A 被 B 替换后绝不能因读到新批或 nil 而报 success=true")
            XCTAssertFalse(handleA.titles.get().contains { $0.0 == "Backup complete" })
            XCTAssertNil(rig.picked.summary(forBatchGeneration: receiptA.batchGeneration), "会话 A 收口后必须释放并清理已失效批次 A 的汇总")
            XCTAssertEqual(ledger.count, 0)

            rig.picked.clearAll()
            rig.delivery.release()
            await engine.awaitIdle()
        }

        // Part B：挂起请求 A（无论已 .submitted 还是仍在 .submitting）在批次 A 失败并迎来新批次 B 时，绝不跨批重绑
        for submittingBlocked in [false, true] {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig("\(#function)_B_\(submittingBlocked)", directory: dir, lease: window)
            rig.autoRule.set(false)
            window.setAppActive(true)
            rig.foreground.set(true)
            await rig.start()

            let ledger = ContinuedTaskProcessLedger()
            let blockFirstSubmit = Locked(submittingBlocked)
            let submitEntered = DispatchSemaphore(value: 0)
            let allowFirstSubmitReturn = DispatchSemaphore(value: 0)
            let firstRequestDone = DispatchSemaphore(value: 0)
            let firstRequestResult = Locked<Bool?>(nil)
            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let cancelledIds = Locked<[String]>([])
            let openedCount = Locked(0)

            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    let isFirst = submitted.update { list -> Bool in
                        let first = list.isEmpty
                        list.append((id, onLaunch))
                        return first
                    }
                    if isFirst && blockFirstSubmit.get() {
                        submitEntered.signal()
                        _ = allowFirstSubmitReturn.wait(timeout: .now() + 5)
                    }
                    return true
                },
                cancelIdentifier: { id in cancelledIds.update { $0.append(id) } },
                onRecordSubmitted: { ledger.record($0) },
                onReleaseSubmitted: { ledger.remove($0) },
                titleThrottleInterval: 0
            )
            // 刻意不接 onView，覆盖「onView 尚未撤单且新批次 B 紧接着调用 request」的竞态窗口
            controller.setTarget(
                engine: rig.engine,
                window: window,
                hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
                pickedState: { [picked = rig.picked] in picked.currentState() },
                retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
                releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) }
            )
            controller.setOnWindowOpened { openedCount.update { $0 += 1 } }

            rig.delivery.hold.set(true)
            rig.delivery.script.update {
                $0.append { _ in .itemFailure("fail_A") }
                $0.append { _ in .itemFailure("fail_A") }
            }
            let receiptA = rig.picked.addBatchCapturingReceipt([
                (fileName: "failA.mov", mimeType: "video/quicktime", payload: StubPayload()),
            ])
            let rawGenA = await rig.engine.triggerCapturingCycle(.pickedAdded)
            let genA = try XCTUnwrap(rawGenA)
            await eventually("batch A in flight") { rig.delivery.requests.get().count == 1 }

            let pickedCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
            if submittingBlocked {
                DispatchQueue.global().async {
                    let ok = controller.request(
                        origin: .foregroundPicked,
                        context: pickedCtx,
                        initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                        cycleGeneration: genA,
                        pickedBatchReceipt: receiptA
                    )
                    firstRequestResult.set(ok)
                    firstRequestDone.signal()
                }
                XCTAssertEqual(submitEntered.wait(timeout: .now() + 5), .success)
            } else {
                XCTAssertTrue(controller.request(
                    origin: .foregroundPicked,
                    context: pickedCtx,
                    initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                    cycleGeneration: genA,
                    pickedBatchReceipt: receiptA
                ))
            }
            let reqA = try XCTUnwrap(submitted.get().first)

            // 批次 A 失败结算后，用户立即选取新批次 B
            rig.delivery.release()
            await rig.engine.awaitIdle()

            rig.delivery.hold.set(true)
            let receiptB = rig.picked.addBatchCapturingReceipt([
                (fileName: "okB.mov", mimeType: "video/quicktime", payload: StubPayload()),
            ])
            XCTAssertNotEqual(receiptB.batchGeneration, receiptA.batchGeneration)
            let rawGenB = await rig.engine.triggerCapturingCycle(.pickedAdded)
            let genB = try XCTUnwrap(rawGenB)
            await eventually("batch B in flight") { rig.delivery.requests.get().count == 3 }

            XCTAssertTrue(controller.request(
                origin: .foregroundPicked,
                context: pickedCtx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                cycleGeneration: genB,
                pickedBatchReceipt: receiptB
            ))
            XCTAssertEqual(submitted.get().count, 2, "新批次 B 必须获得独立请求，绝不能复用/重绑旧批次 A 的请求")
            let reqB = try XCTUnwrap(submitted.get().last)
            XCTAssertNotEqual(reqB.id, reqA.id)

            if submittingBlocked {
                allowFirstSubmitReturn.signal()
                XCTAssertEqual(firstRequestDone.wait(timeout: .now() + 5), .success)
                XCTAssertEqual(firstRequestResult.get(), false)
            }
            XCTAssertTrue(cancelledIds.get().contains(reqA.id), "旧请求 A 必须被退役撤销")

            let openedBeforeLateA = openedCount.get()
            let lateHandleA = FakeContinuedHandle(identifier: reqA.id)
            reqA.launch(lateHandleA)
            XCTAssertEqual(openedCount.get(), openedBeforeLateA)
            XCTAssertFalse(window.hasContinuedTask)
            XCTAssertEqual(lateHandleA.completions.get(), [false], "退役请求 A 的迟到回调绝不能按成功完成报 true")
            XCTAssertFalse(lateHandleA.titles.get().contains { $0.0 == "Backup complete" })

            // 请求 B 独立运行并在当前批次 B 成功后正常收口
            let handleB = FakeContinuedHandle(identifier: reqB.id)
            reqB.launch(handleB)
            rig.delivery.release()
            await eventually("batch B completed cleanly") { handleB.completions.get().count == 1 }
            XCTAssertEqual(handleB.completions.get(), [true])
            XCTAssertEqual(handleB.titles.get().last?.0, "Backup complete")
            XCTAssertEqual(ledger.count, 0)
        }
    }

    /// #2427 R5 阻断 2：`FlowEngine.suspendForReadOnlyEntitlement`（`:455`）因只读权限受限停下并保留手选在队时：
    /// A) 即便仍有开放手选（`hasOpenPicked == true`），必须标为 `.entitlementBlocked` 并立即撤单、绝不开窗、绝不报 100% 完成；
    /// B) 无 `onView` 且在延迟 `handleLaunch` 前恢复可写但未重启新轮次时，仍不得复用旧 `.entitlementBlocked` 轮次开窗或报完成；
    /// C) 真实切后台打断（`.backgroundInterrupted`）后进入只读再触发 `handleLaunch`，必须被实时 `canWrite` 门控拒绝；
    /// D) 活跃 `continuedTask` 运行期间触发只读受限中止时，立即以 `success: false` 收口且不报完成。
    func testReadOnlyEntitlementIdleWithOpenPickedNeverOpensWindowOrReportsComplete() async throws {
        struct StubPayload: PickedPayload {}

        // Subcases A & B & D：read-only entitlement block during pending & active sessions
        for mode in ["pending_with_onView", "pending_without_onView_then_restored", "active_session"] {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig("\(#function)_\(mode)", directory: dir, lease: window)
            rig.autoRule.set(false)
            window.setAppActive(true)
            rig.foreground.set(true)
            rig.delivery.hold.set(true)

            let writeAllowed = Locked(true)
            let controllerBox = Locked<ContinuedBackupController?>(nil)
            let engine = FlowEngine(
                store: rig.store,
                media: rig.source,
                importer: rig.importer,
                delivery: rig.delivery,
                probe: rig.probe,
                presence: rig.presence,
                lease: window,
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
                onView: { view in
                    if mode != "pending_without_onView_then_restored" {
                        controllerBox.get()?.updateProgress(view: view, picked: rig.picked.summary())
                    }
                },
                picked: rig.picked,
                isForeground: { window.isAppActive },
                autoRuleEnabled: { rig.autoRule.get() },
                writeAllowed: { writeAllowed.get() }
            )
            let ledger = ContinuedTaskProcessLedger()
            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let cancelledIds = Locked<[String]>([])
            let openedCount = Locked(0)
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                cancelIdentifier: { id in cancelledIds.update { $0.append(id) } },
                onRecordSubmitted: { ledger.record($0) },
                onReleaseSubmitted: { ledger.remove($0) },
                titleThrottleInterval: 0
            )
            controllerBox.set(controller)
            controller.setTarget(
                engine: engine,
                window: window,
                hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
                pickedState: { [picked = rig.picked] in picked.currentState() },
                retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
                releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) },
                canWrite: { writeAllowed.get() }
            )
            controller.setOnWindowOpened { openedCount.update { $0 += 1 } }
            await engine.start()

            let receipt = rig.picked.addBatchCapturingReceipt([
                (fileName: "picked.mov", mimeType: "video/quicktime", payload: StubPayload()),
            ])
            let rawGen = await engine.triggerCapturingCycle(.pickedAdded)
            let gen = try XCTUnwrap(rawGen)
            await eventually("picked held before read-only") { rig.delivery.requests.get().count == 1 }

            let pickedCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
            XCTAssertTrue(controller.request(
                origin: .foregroundPicked,
                context: pickedCtx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                cycleGeneration: gen,
                pickedBatchReceipt: receipt
            ))
            let req = try XCTUnwrap(submitted.get().last)

            if mode == "active_session" {
                let handle = FakeContinuedHandle(identifier: req.id)
                req.launch(handle)
                XCTAssertTrue(window.hasContinuedTask)

                writeAllowed.set(false)
                await engine.suspendForReadOnlyEntitlement()
                XCTAssertEqual(engine.cycleSnapshot.settledReason, .entitlementBlocked)
                await eventually("active session terminated on entitlement block") { handle.completions.get().count == 1 }
                XCTAssertEqual(handle.completions.get(), [false])
                XCTAssertFalse(handle.titles.get().contains { $0.0 == "Backup complete" })
                XCTAssertFalse(window.hasContinuedTask)
                XCTAssertEqual(ledger.count, 0)
            } else {
                writeAllowed.set(false)
                await engine.suspendForReadOnlyEntitlement()
                let snapAfterBlock = engine.cycleSnapshot
                XCTAssertEqual(snapAfterBlock.settledReason, .entitlementBlocked)
                XCTAssertFalse(snapAfterBlock.isActive)
                XCTAssertTrue(rig.picked.hasOpen(), "只读中止时保留在队手选供恢复可写后重传")
                let viewAfterBlock = await engine.view
                XCTAssertEqual(viewAfterBlock.state, .idle)

                if mode == "pending_with_onView" {
                    XCTAssertEqual(cancelledIds.get(), [req.id], "只读受限进入 idle 时即便有开放手选也必须立即撤单")
                    XCTAssertEqual(ledger.count, 0)
                } else {
                    // 模拟在延迟 handleLaunch 到达前恢复了可写资格但尚未重启新轮次：旧 .entitlementBlocked 轮次仍绝不获准接力
                    writeAllowed.set(true)
                }

                let lateHandle = FakeContinuedHandle(identifier: req.id)
                req.launch(lateHandle)
                XCTAssertEqual(openedCount.get(), 0, "只读受限轮次绝不得打开 continuedTask 窗口")
                XCTAssertFalse(window.hasContinuedTask)
                XCTAssertEqual(lateHandle.completions.get(), [false], "只读受限轮次绝不得报 success=true")
                XCTAssertFalse(lateHandle.titles.get().contains { $0.0 == "Backup complete" }, "只读受限绝不得误报 Backup complete 100%")
                XCTAssertEqual(ledger.count, 0)
            }
            rig.delivery.release()
        }

        // Subcase C：合法切后台打断后才丧失写权限，handleLaunch 时仍必须拒绝开窗与报完成
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig("\(#function)_bg_then_readonly", directory: dir, lease: window)
            rig.autoRule.set(false)
            window.setAppActive(true)
            rig.foreground.set(true)
            rig.delivery.hold.set(true)

            let writeAllowed = Locked(true)
            let engine = FlowEngine(
                store: rig.store,
                media: rig.source,
                importer: rig.importer,
                delivery: rig.delivery,
                probe: rig.probe,
                presence: rig.presence,
                lease: window,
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
                isForeground: { window.isAppActive },
                autoRuleEnabled: { rig.autoRule.get() },
                writeAllowed: { writeAllowed.get() }
            )
            let ledger = ContinuedTaskProcessLedger()
            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let openedCount = Locked(0)
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                onRecordSubmitted: { ledger.record($0) },
                onReleaseSubmitted: { ledger.remove($0) },
                titleThrottleInterval: 0
            )
            controller.setTarget(
                engine: engine,
                window: window,
                hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
                pickedState: { [picked = rig.picked] in picked.currentState() },
                retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
                releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) },
                canWrite: { writeAllowed.get() }
            )
            controller.setOnWindowOpened { openedCount.update { $0 += 1 } }
            await engine.start()

            let receipt = rig.picked.addBatchCapturingReceipt([
                (fileName: "bgReadonly.mov", mimeType: "video/quicktime", payload: StubPayload()),
            ])
            let rawGen = await engine.triggerCapturingCycle(.pickedAdded)
            let gen = try XCTUnwrap(rawGen)
            await eventually("picked held before background") { rig.delivery.requests.get().count == 1 }

            let pickedCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
            XCTAssertTrue(controller.request(
                origin: .foregroundPicked,
                context: pickedCtx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                cycleGeneration: gen,
                pickedBatchReceipt: receipt
            ))
            let req = try XCTUnwrap(submitted.get().last)

            window.setAppActive(false)
            rig.foreground.set(false)
            await engine.onAppBackground()
            XCTAssertEqual(engine.cycleSnapshot.settledReason, .backgroundInterrupted)

            writeAllowed.set(false)
            let lateHandle = FakeContinuedHandle(identifier: req.id)
            req.launch(lateHandle)
            XCTAssertEqual(openedCount.get(), 0)
            XCTAssertFalse(window.hasContinuedTask)
            XCTAssertEqual(lateHandle.completions.get(), [false])
            XCTAssertFalse(lateHandle.titles.get().contains { $0.0 == "Backup complete" })
            XCTAssertEqual(ledger.count, 0)
            rig.delivery.release()
        }
    }

    /// #2427 R6 阻断 1：在同一仍在运行的引擎轮次内，若批次 A 失败结束且队列已替换为批次 B，
    /// 活跃轮次准入快捷路径之前必须先核验绑定批次仍有效：绝不放行 A 的迟到 `handleLaunch` 开窗或阻塞后续 B 的请求。
    func testReplacedPickedBatchDuringSameActiveCycleNeverOpensOldWindowOrBlocksNewBatch() async throws {
        struct StubPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.autoRule.set(true)
        rig.photo(1, generation: 1)
        window.setAppActive(true)
        rig.foreground.set(true)
        await rig.start()

        let ledger = ContinuedTaskProcessLedger()
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let openedCount = Locked(0)
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            titleThrottleInterval: 0
        )
        // 刻意不接 onView，覆盖「批次 A 已在轮次内失败结束、onView 尚未撤单且自动写真仍保活同一轮次」的交错窗口
        controller.setTarget(
            engine: rig.engine,
            window: window,
            hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
            pickedState: { [picked = rig.picked] in picked.currentState() },
            withLockedPickedState: { [picked = rig.picked] body in picked.withLockedState(body) },
            retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
            releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) }
        )
        controller.setOnWindowOpened { openedCount.update { $0 += 1 } }

        rig.delivery.hold.set(true)
        rig.delivery.script.update {
            $0.append { _ in .itemFailure("fail_A_1") }
            $0.append { _ in .itemFailure("fail_A_2") }
        }
        let receiptA = rig.picked.addBatchCapturingReceipt([
            (fileName: "failA.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        // 用 .userContinue（而非纯 .pickedAdded）开启同一轮：FlowEngine 先传手选 failA，失败后不结束轮次而是同一轮续传自动写真 p1
        let rawGen1 = await rig.engine.triggerCapturingCycle(.userContinue)
        let gen1 = try XCTUnwrap(rawGen1)
        await eventually("batch A in flight") { rig.delivery.requests.get().count == 1 }

        let pickedCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
        XCTAssertTrue(controller.request(
            origin: .foregroundPicked,
            context: pickedCtx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            cycleGeneration: gen1,
            pickedBatchReceipt: receiptA
        ))
        let reqA = try XCTUnwrap(submitted.get().first)

        // 当自动写真 p1 进入传输时重新 hold 住，确保批次 A 失败后同一轮次 gen1 仍处于活跃态
        rig.delivery.onStart.set { [delivery = rig.delivery] req in
            if req.details.snapshot.mediaId == "m001" {
                delivery.hold.set(true)
            }
        }
        rig.delivery.release()
        await eventually("batch A failed while auto p1 held in same cycle") {
            rig.picked.summary()?.failed == 1 && rig.delivery.requests.get().count == 3
        }
        let activeCycleSnap = rig.engine.cycleSnapshot
        XCTAssertTrue(activeCycleSnap.isActive)
        XCTAssertEqual(activeCycleSnap.generation, gen1)
        XCTAssertLessThan(activeCycleSnap.settledGeneration, gen1)

        // 用户新增批次 B 替换已失败的批次 A，在同一活跃轮次下 reqA 迟到回调绝不许开窗
        let receiptB = rig.picked.addBatchCapturingReceipt([
            (fileName: "okB.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        XCTAssertNotEqual(receiptB.batchGeneration, receiptA.batchGeneration)

        let lateHandleA = FakeContinuedHandle(identifier: reqA.id)
        reqA.launch(lateHandleA)
        XCTAssertEqual(openedCount.get(), 0, "原批次 A 已被 B 替换时即便引擎仍在同一活跃轮次也不得开窗")
        XCTAssertFalse(window.hasContinuedTask)
        XCTAssertEqual(lateHandleA.completions.get(), [false])
        XCTAssertFalse(lateHandleA.titles.get().contains { $0.0 == "Backup complete" })

        // 新批次 B 申请必须顺利受理、开窗并在完成后以 true 收口
        let rawGenB = await rig.engine.triggerCapturingCycle(.pickedAdded)
        let genB = try XCTUnwrap(rawGenB)
        XCTAssertTrue(controller.request(
            origin: .foregroundPicked,
            context: pickedCtx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            cycleGeneration: genB,
            pickedBatchReceipt: receiptB
        ), "废弃请求 A 绝不得抢占并阻塞新批次 B 的提交")
        XCTAssertEqual(submitted.get().count, 2)
        let reqB = try XCTUnwrap(submitted.get().last)
        XCTAssertNotEqual(reqB.id, reqA.id)

        let handleB = FakeContinuedHandle(identifier: reqB.id)
        reqB.launch(handleB)
        XCTAssertEqual(openedCount.get(), 1)
        rig.delivery.release()
        await eventually("batch B and auto cycle completed") { handleB.completions.get().count == 1 }
        XCTAssertEqual(handleB.completions.get(), [true])
        XCTAssertEqual(handleB.titles.get().last?.0, "Backup complete")
        XCTAssertEqual(ledger.count, 0)
    }

    /// #2427 R6 阻断 2：显式手选请求因宽限期先到期进入 `.waiting(.executionBlocked)` 时，
    /// `handleLaunch` 开窗后监视任务必须按所属原批次与周期补发 `.pickedAdded` 接力触发直到传完收口。
    func testPickedRequestInterruptedByExecutionBlockedRetriggersOwningBatchAndCompletes() async throws {
        struct StubPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.autoRule.set(false)
        window.setAppActive(true)
        window.setFinishingTime(true)
        rig.foreground.set(true)
        rig.delivery.hold.set(true)

        let controllerBox = Locked<ContinuedBackupController?>(nil)
        let engine = FlowEngine(
            store: rig.store,
            media: rig.source,
            importer: rig.importer,
            delivery: rig.delivery,
            probe: rig.probe,
            presence: rig.presence,
            lease: window,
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
            onView: { view in
                controllerBox.get()?.updateProgress(view: view, picked: rig.picked.summary())
            },
            picked: rig.picked,
            isForeground: { window.isAppActive },
            autoRuleEnabled: { rig.autoRule.get() }
        )
        let ledger = ContinuedTaskProcessLedger()
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let cancelledIds = Locked<[String]>([])
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            cancelIdentifier: { id in cancelledIds.update { $0.append(id) } },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            titleThrottleInterval: 0
        )
        controllerBox.set(controller)
        controller.setTarget(
            engine: engine,
            window: window,
            hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
            pickedState: { [picked = rig.picked] in picked.currentState() },
            retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
            releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) }
        )
        await engine.start()

        let receiptA = rig.picked.addBatchCapturingReceipt([
            (fileName: "exec1.mov", mimeType: "video/quicktime", payload: StubPayload()),
            (fileName: "exec2.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        let rawGen1 = await engine.triggerCapturingCycle(.pickedAdded)
        let gen1 = try XCTUnwrap(rawGen1)
        await eventually("picked 1 in flight before grace expiry") { rig.delivery.requests.get().count == 1 }

        let pickedCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
        XCTAssertTrue(controller.request(
            origin: .foregroundPicked,
            context: pickedCtx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 2, percent: 0),
            cycleGeneration: gen1,
            pickedBatchReceipt: receiptA
        ))
        let reqA = try XCTUnwrap(submitted.get().last)

        // 切到非前台后宽限期到期，令手选轮次以 .waiting(.executionBlocked) 收口等待 launch
        window.setAppActive(false)
        rig.foreground.set(false)
        await BackgroundRun.expireFinishingTime(engine: engine, window: window)
        XCTAssertEqual(engine.cycleSnapshot.settledReason, .waiting(.executionBlocked))
        let waitView = await engine.view
        XCTAssertEqual(waitView.waitReason, .executionBlocked)
        XCTAssertTrue(cancelledIds.get().isEmpty, "executionBlocked 期间必须保留显式手选请求等待接力")
        XCTAssertTrue(rig.picked.hasOpen())

        // launch 开窗后必须针对所属批次补发 .pickedAdded 接力触发，将两张手选传完并报 success=true
        rig.delivery.release()
        let handleA = FakeContinuedHandle(identifier: reqA.id)
        reqA.launch(handleA)

        await eventually("executionBlocked picked handoff completed") { handleA.completions.get().count == 1 }
        XCTAssertEqual(handleA.completions.get(), [true], "executionBlocked 等待路径上的手选请求开窗后必须补发触发直到传完")
        XCTAssertEqual(handleA.titles.get().last?.0, "Backup complete")
        XCTAssertEqual(rig.picked.summary(), PickedBatchSummary(total: 2, delivered: 2, alreadyThere: 0, failed: 0, interrupted: false))
        XCTAssertFalse(window.hasContinuedTask)
        XCTAssertEqual(ledger.count, 0)
    }

    /// #2427 R6 阻断 3（Core）：当权限在 `handleLaunch` 开窗前于 `ExecutionWindow` 串行边界切换为只读且异步撤单尚未抵达时，
    /// `openWindowIfActive` 必须原子拒绝开窗并立即以 `.failed(nil)` 收口。
    func testEntitlementTransitionToReadOnlyBeforeOpenWindowAtomicallyDeniesLease() async throws {
        struct StubPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.autoRule.set(false)
        window.setAppActive(true)
        rig.foreground.set(true)
        rig.delivery.hold.set(true)

        let writeAllowed = Locked(true)
        let engine = FlowEngine(
            store: rig.store,
            media: rig.source,
            importer: rig.importer,
            delivery: rig.delivery,
            probe: rig.probe,
            presence: rig.presence,
            lease: window,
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
            isForeground: { window.isAppActive },
            autoRuleEnabled: { rig.autoRule.get() },
            writeAllowed: { writeAllowed.get() }
        )
        let ledger = ContinuedTaskProcessLedger()
        let beforeWindowEntered = DispatchSemaphore(value: 0)
        let allowOpenWindow = DispatchSemaphore(value: 0)
        let launchFinished = DispatchSemaphore(value: 0)
        let openedCount = Locked(0)
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            onBeforeOpenWindow: {
                beforeWindowEntered.signal()
                allowOpenWindow.wait()
            },
            titleThrottleInterval: 0
        )
        controller.setTarget(
            engine: engine,
            window: window,
            hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
            pickedState: { [picked = rig.picked] in picked.currentState() },
            retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
            releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) },
            canWrite: { writeAllowed.get() }
        )
        controller.setOnWindowOpened { openedCount.update { $0 += 1 } }
        await engine.start()

        let receipt = rig.picked.addBatchCapturingReceipt([
            (fileName: "gate.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        let rawGen = await engine.triggerCapturingCycle(.pickedAdded)
        let gen = try XCTUnwrap(rawGen)
        await eventually("picked held") { rig.delivery.requests.get().count == 1 }

        let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
        XCTAssertTrue(controller.request(
            origin: .foregroundPicked,
            context: ctx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            cycleGeneration: gen,
            pickedBatchReceipt: receipt
        ))
        let req = try XCTUnwrap(submitted.get().first)
        let handle = FakeContinuedHandle(identifier: req.id)

        DispatchQueue.global().async {
            req.launch(handle)
            launchFinished.signal()
        }

        XCTAssertEqual(beforeWindowEntered.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(window.hasContinuedTask)

        // 刻意不调 cancelForEntitlementBlocked() 与 onView：仅通过 ExecutionWindow 串行边界将写资格切为只读
        window.syncWriteAccess(false) {
            writeAllowed.set(false)
        }
        allowOpenWindow.signal()
        XCTAssertEqual(launchFinished.wait(timeout: .now() + 5), .success)

        XCTAssertFalse(window.hasContinuedTask, "只读态下绝不能打开 continuedTask 租约")
        XCTAssertEqual(openedCount.get(), 0)
        XCTAssertEqual(handle.completions.get(), [false], "只读拒绝开窗后必须以 false 收口")
        XCTAssertFalse(handle.titles.get().contains { $0.0 == "Backup complete" })
        XCTAssertEqual(ledger.count, 0)

        rig.delivery.release()
        await engine.awaitIdle()
    }

    /// #2427 R6 阻断 4：`retainPickedBatch` 与 `releasePickedBatch` 必须与批次归属登记同在一把锁内执行，
    /// 即使在保留绑定与并发暂停收口穿插时，也绝不会发生先 release 后 retain 的倒序永久泄漏。
    func testBatchRetainAndReleaseAreAtomicUnderControllerLockAndNeverInvertOrLeak() async throws {
        struct StubPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.photo(1, generation: 1)
        rig.delivery.hold.set(true)
        window.setAppActive(true)
        rig.foreground.set(true)
        await rig.start()

        let ledger = ContinuedTaskProcessLedger()
        let events = Locked<[String]>([])
        let targetBatchGen = Locked<UInt64>(0)
        let didSpawnPause = Locked(false)
        let releaseRanEarly = DispatchSemaphore(value: 0)
        let pauseDone = DispatchSemaphore(value: 0)
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        var controllerRef: ContinuedBackupController?

        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            titleThrottleInterval: 0
        )
        controllerRef = controller
        controller.setTarget(
            engine: rig.engine,
            window: window,
            hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
            pickedState: { [picked = rig.picked] in picked.currentState() },
            retainPickedBatch: { [picked = rig.picked] gen in
                if gen == targetBatchGen.get(), didSpawnPause.update({ was -> Bool in
                    if was { return false }
                    was = true
                    return true
                }) {
                    DispatchQueue.global().async {
                        controllerRef?.finishForUserPause()
                        pauseDone.signal()
                    }
                    _ = releaseRanEarly.wait(timeout: .now() + 0.1)
                }
                picked.retainBatchResult(gen)
                events.update { $0.append("retain:\(gen)") }
            },
            releasePickedBatch: { [picked = rig.picked] gen in
                picked.releaseBatchResult(gen)
                events.update { $0.append("release:\(gen)") }
                releaseRanEarly.signal()
            }
        )

        let rawAutoGen = await rig.engine.triggerCapturingCycle(.userContinue)
        let autoGen = try XCTUnwrap(rawAutoGen)
        await eventually("auto delivery held") { rig.delivery.requests.get().count == 1 }

        let autoCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
        XCTAssertTrue(controller.request(
            origin: .foregroundUserAction,
            context: autoCtx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            cycleGeneration: autoGen
        ))
        let req = try XCTUnwrap(submitted.get().first)
        let handle = FakeContinuedHandle(identifier: req.id)
        req.launch(handle)
        XCTAssertTrue(window.hasContinuedTask)

        // 先让当前批次切换为 batch1，再通过 updateProgress 触发活跃会话懒绑定与 retain，与并发 finishForUserPause 交错竞争
        let receipt1 = rig.picked.addBatchCapturingReceipt([
            (fileName: "atomic1.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        targetBatchGen.set(receipt1.batchGeneration)

        controller.updateProgress(
            view: EngineView(state: .running, pending: 0, doneThisRound: 0, processingPicked: true),
            picked: rig.picked.summary()
        )
        XCTAssertEqual(pauseDone.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(events.get(), ["retain:\(receipt1.batchGeneration)", "release:\(receipt1.batchGeneration)"],
                       "retain 与 release 必须在控制器同一把锁内有序执行，绝不允许先 release 后 retain 倒序泄漏")

        // 清空并切入新批次 batch2 后，batch1 的保留汇总必须已归零释放
        rig.delivery.release()
        await rig.engine.awaitIdle()
        rig.picked.clearAll()
        let receipt2 = rig.picked.addBatchCapturingReceipt([
            (fileName: "atomic2.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        XCTAssertNotEqual(receipt2.batchGeneration, receipt1.batchGeneration)
        XCTAssertNil(rig.picked.summary(forBatchGeneration: receipt1.batchGeneration), "batch1 引用计数归零且已被替换后绝不得永久泄漏")
        XCTAssertEqual(ledger.count, 0)
    }

    /// #2427 R7 阻断：批次 A 通过初始校验进入 `beforeOpen` 间隙后，若在间隙内 A 已结算且队列替换为 B，
    /// 恢复开窗时必须在同一锁边界内复验原批次再公布 `active` 与开窗；A 绝不开窗也不得阻塞 `:982` 后续 B 的独立申请。
    func testLaunchBeforeOpenGapReplacedBatchNeverOpensWindowOrBlocksNewBatch() async throws {
        struct StubPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.autoRule.set(true)
        rig.photo(1, generation: 1)
        window.setAppActive(true)
        rig.foreground.set(true)
        await rig.start()

        let ledger = ContinuedTaskProcessLedger()
        let beforeOpenEntered = DispatchSemaphore(value: 0)
        let allowOpenWindow = DispatchSemaphore(value: 0)
        let launchAFinished = DispatchSemaphore(value: 0)
        let shouldGateBeforeOpen = Locked(true)
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let openedCount = Locked(0)

        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            onBeforeOpenWindow: {
                if shouldGateBeforeOpen.update({ was -> Bool in
                    guard was else { return false }
                    was = false
                    return true
                }) {
                    beforeOpenEntered.signal()
                    allowOpenWindow.wait()
                }
            },
            titleThrottleInterval: 0
        )
        controller.setTarget(
            engine: rig.engine,
            window: window,
            hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
            pickedState: { [picked = rig.picked] in picked.currentState() },
            withLockedPickedState: { [picked = rig.picked] body in picked.withLockedState(body) },
            retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
            releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) }
        )
        controller.setOnWindowOpened { openedCount.update { $0 += 1 } }

        rig.delivery.hold.set(true)
        rig.delivery.script.update {
            $0.append { _ in .itemFailure("fail_A_1") }
            $0.append { _ in .itemFailure("fail_A_2") }
        }
        let receiptA = rig.picked.addBatchCapturingReceipt([
            (fileName: "failA.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        let rawGen1 = await rig.engine.triggerCapturingCycle(.userContinue)
        let gen1 = try XCTUnwrap(rawGen1)
        await eventually("batch A in flight") { rig.delivery.requests.get().count == 1 }

        let pickedCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
        XCTAssertTrue(controller.request(
            origin: .foregroundPicked,
            context: pickedCtx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            cycleGeneration: gen1,
            pickedBatchReceipt: receiptA
        ))
        let reqA = try XCTUnwrap(submitted.get().first)
        let handleA = FakeContinuedHandle(identifier: reqA.id)

        // 先让 A 通过初始校验并精准停在 beforeOpen 间隙
        DispatchQueue.global().async {
            reqA.launch(handleA)
            launchAFinished.signal()
        }
        XCTAssertEqual(beforeOpenEntered.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(window.hasContinuedTask)

        // 在 beforeOpen 间隙内让 A 失败结算（同时自动图 m001 保持 gen1 仍活跃），再用新批次 B 替换 A
        rig.delivery.onStart.set { [delivery = rig.delivery] req in
            if req.details.snapshot.mediaId == "m001" {
                delivery.hold.set(true)
            }
        }
        rig.delivery.release()
        await eventually("batch A settled failed while m001 holds gen1") {
            rig.picked.summary()?.failed == 1 && rig.delivery.requests.get().count == 3
        }
        let receiptB = rig.picked.addBatchCapturingReceipt([
            (fileName: "okB.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        XCTAssertNotEqual(receiptB.batchGeneration, receiptA.batchGeneration)

        // 放行 A 的开窗路径：必须在单一边界内发现原批次已失效，既不开窗也不公布 active
        allowOpenWindow.signal()
        XCTAssertEqual(launchAFinished.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(openedCount.get(), 0, "beforeOpen 间隙内已被替换的批次 A 绝不能打开窗口租约")
        XCTAssertFalse(window.hasContinuedTask)
        XCTAssertEqual(handleA.completions.get(), [false])
        XCTAssertFalse(handleA.titles.get().contains { $0.0 == "Backup complete" })

        // 新批次 B 的独立申请不得因 A 误公布 active 在 :982 被拒
        let rawGenB = await rig.engine.triggerCapturingCycle(.pickedAdded)
        let genB = try XCTUnwrap(rawGenB)
        XCTAssertTrue(controller.request(
            origin: .foregroundPicked,
            context: pickedCtx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            cycleGeneration: genB,
            pickedBatchReceipt: receiptB
        ), "已在 beforeOpen 边界被拒绝的旧批次 A 绝不得占坑阻塞后续 B 的独立申请")
        XCTAssertEqual(submitted.get().count, 2)
        let reqB = try XCTUnwrap(submitted.get().last)
        XCTAssertNotEqual(reqB.id, reqA.id)

        let handleB = FakeContinuedHandle(identifier: reqB.id)
        reqB.launch(handleB)
        XCTAssertEqual(openedCount.get(), 1)
        rig.delivery.hold.set(false)
        rig.delivery.release()
        await eventually("batch B completed") { handleB.completions.get().count == 1 }
        XCTAssertEqual(handleB.completions.get(), [true])
        XCTAssertEqual(handleB.titles.get().last?.0, "Backup complete")
        XCTAssertEqual(ledger.count, 0)
    }

    /// #2427 R7：手选接力派发必须携带所属原批次代次，旧批次 A 已被替换为 B 时绝不代跑后续新批次 B。
    func testPickedHandoffDispatchCarriesBoundBatchAndRejectsReplacedBatch() async throws {
        struct StubPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.autoRule.set(false)
        window.setAppActive(true)
        window.setFinishingTime(true)
        rig.foreground.set(true)
        rig.delivery.hold.set(true)
        await rig.start()

        let receiptA = rig.picked.addBatchCapturingReceipt([
            (fileName: "handoffA.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        let startedA = await rig.engine.trigger(.pickedAdded)
        XCTAssertTrue(startedA)
        await eventually("picked A held") { rig.delivery.requests.get().count == 1 }

        window.setAppActive(false)
        rig.foreground.set(false)
        await BackgroundRun.expireFinishingTime(engine: rig.engine, window: window)
        XCTAssertEqual(rig.engine.cycleSnapshot.settledReason, .waiting(.executionBlocked))

        // 清空并替换成批次 B 后，旧批次 A 的接力派发必须被拒绝，绝不得误触发传走批次 B
        rig.picked.clearAll()
        let receiptB = rig.picked.addBatchCapturingReceipt([
            (fileName: "handoffB.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        XCTAssertNotEqual(receiptB.batchGeneration, receiptA.batchGeneration)

        window.setContinuedTask(true)
        rig.delivery.hold.set(false)
        rig.delivery.release()

        let staleAccepted = await rig.engine.triggerPickedHandoff(forBatchGeneration: receiptA.batchGeneration)
        XCTAssertFalse(staleAccepted, "携带原批次 A 的接力派发在队列已换成 B 后必须被拒绝")
        await rig.engine.awaitIdle()
        XCTAssertEqual(rig.picked.summary()?.delivered, 0, "旧批次 A 的接力绝不得代跑新批次 B")
        XCTAssertTrue(rig.picked.hasOpen(inBatchGeneration: receiptB.batchGeneration))

        // 批次 B 自身的接力触发必须正常受理并传完
        let validAccepted = await rig.engine.triggerPickedHandoff(forBatchGeneration: receiptB.batchGeneration)
        XCTAssertTrue(validAccepted)
        await rig.engine.awaitIdle()
        XCTAssertEqual(rig.picked.summary()?.delivered, 1)
        XCTAssertFalse(rig.picked.hasOpen())
        window.setContinuedTask(false)
    }

    /// #2427 R8/R9 阻断 1：开窗临界区必须在 `PickedQueue.lock`（`withLockedPickedState`）内与队列入队/替换严格线性化，
    /// 绝不允许在校验原批次与插租约/公布 `active` 之间插入新批次 B 替换 A，且整条锁链无环绝不死锁。
    func testOpenWindowLinearizesWithConcurrentPickedBatchReplacementWithoutDeadlock() async throws {
        struct StubPayload: PickedPayload {}

        let probePickedLockFromOtherThread: @Sendable (PickedQueue) -> Bool? = { picked in
            let acquired = Locked(true)
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                acquired.set(picked.tryAcquireLockForTesting())
                done.signal()
            }
            guard done.wait(timeout: .now() + 5) == .success else { return nil }
            return acquired.get()
        }

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.autoRule.set(false)
        window.setAppActive(true)
        rig.foreground.set(true)
        rig.delivery.hold.set(true)
        await rig.start()

        let ledger = ContinuedTaskProcessLedger()
        let replaceGroup = DispatchGroup()
        let replaceThreadStarted = DispatchSemaphore(value: 0)
        let replaceThreadDidStart = Locked(false)
        let launchFinished = DispatchSemaphore(value: 0)
        let shouldProbeValidation = Locked(true)
        let shouldProbeCanWrite = Locked(false)
        let canLockAtValidation = Locked<Bool?>(nil)
        let canLockAtLeaseOpen = Locked<Bool?>(nil)
        let replacedReceipt = Locked<PickedBatchReceipt?>(nil)
        let events = Locked<[String]>([])
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let openedCount = Locked(0)

        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            onAfterOpenBoundaryValidation: { [picked = rig.picked] in
                if shouldProbeValidation.update({ was -> Bool in
                    guard was else { return false }
                    was = false
                    return true
                }) {
                    // 在独立工作线程上非阻塞探测 PickedQueue.lock，确定性证实校验后仍持续持锁，零时间推断。
                    canLockAtValidation.set(probePickedLockFromOtherThread(picked))
                    events.update { $0.append("validation_passed") }
                    shouldProbeCanWrite.set(true)

                    replaceGroup.enter()
                    DispatchQueue.global().async {
                        defer { replaceGroup.leave() }
                        replaceThreadStarted.signal()
                        picked.clearAll()
                        let receiptB = picked.addBatchCapturingReceipt([
                            (fileName: "okB.mov", mimeType: "video/quicktime", payload: StubPayload()),
                        ])
                        replacedReceipt.set(receiptB)
                        events.update { $0.append("batch_replaced") }
                    }
                    // 仅握手确认并发换批线程已实际进入竞态起点，不采用固定毫秒超时推断阻塞结果。
                    replaceThreadDidStart.set(replaceThreadStarted.wait(timeout: .now() + 5) == .success)
                }
            },
            titleThrottleInterval: 0
        )
        let engine: FlowEngine = rig.engine
        controller.setTarget(
            engine: engine,
            window: window,
            hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
            pickedState: { [picked = rig.picked] in picked.currentState() },
            withLockedPickedState: { [picked = rig.picked] body in picked.withLockedState(body) },
            retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
            releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) },
            canWrite: { [picked = rig.picked] in
                if shouldProbeCanWrite.update({ armed -> Bool in
                    guard armed else { return false }
                    armed = false
                    return true
                }) {
                    canLockAtLeaseOpen.set(probePickedLockFromOtherThread(picked))
                    events.update { $0.append("lease_can_write_checked") }
                }
                return engine.isWriteAllowed
            }
        )
        controller.setOnWindowOpened { openedCount.update { $0 += 1 } }

        let receiptA = rig.picked.addBatchCapturingReceipt([
            (fileName: "openA.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        let rawGen = await rig.engine.triggerCapturingCycle(.pickedAdded)
        let gen = try XCTUnwrap(rawGen)
        await eventually("picked A held") { rig.delivery.requests.get().count == 1 }

        XCTAssertEqual(probePickedLockFromOtherThread(rig.picked), true, "开窗前无持锁者时跨线程探锁必须成功")

        let pickedCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
        XCTAssertTrue(controller.request(
            origin: .foregroundPicked,
            context: pickedCtx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            cycleGeneration: gen,
            pickedBatchReceipt: receiptA
        ))
        let reqA = try XCTUnwrap(submitted.get().first)
        let handleA = FakeContinuedHandle(identifier: reqA.id)

        DispatchQueue.global().async {
            reqA.launch(handleA)
            launchFinished.signal()
        }
        XCTAssertEqual(launchFinished.wait(timeout: .now() + 5), .success, "开窗线性化锁链不得发生死锁")
        XCTAssertEqual(replaceGroup.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(replaceThreadDidStart.get())
        XCTAssertEqual(canLockAtValidation.get(), false, "校验原批次后 PickedQueue.lock 必须仍由开窗临界区持有")
        XCTAssertEqual(canLockAtLeaseOpen.get(), false, "插租约 canWrite 边界内 PickedQueue.lock 必须持续被持有")
        XCTAssertEqual(probePickedLockFromOtherThread(rig.picked), true, "开窗临界区退出后 PickedQueue.lock 必须已释放")
        XCTAssertEqual(
            events.get(),
            ["validation_passed", "lease_can_write_checked", "batch_replaced"],
            "并发换批必须在校验与插租约临界区完成后才能获取 PickedQueue.lock"
        )
        let receiptB = try XCTUnwrap(replacedReceipt.get())
        XCTAssertEqual(receiptB.added, 1)
        XCTAssertNotEqual(receiptB.batchGeneration, receiptA.batchGeneration)
        XCTAssertEqual(rig.picked.currentState().batchGeneration, receiptB.batchGeneration)
        XCTAssertTrue(rig.picked.currentState().hasOpen)
        XCTAssertEqual(openedCount.get(), 1)
        XCTAssertTrue(window.hasContinuedTask)

        rig.delivery.hold.set(false)
        rig.delivery.release()
        await eventually("handleA finished") { handleA.completions.get().count == 1 }
        XCTAssertEqual(ledger.count, 0)
        XCTAssertFalse(window.hasContinuedTask)
    }

    /// #2427 R8 阻断 2：开启自动备份且有自动待办时，若限定手选接力在进入 `drain()` 前所属批次已结算或替换，
    /// `runCycle` 必须立即退出，绝不回退 `prepareAuto`/`hasWork` 扫描或执行自动备份待办。
    func testRestrictedPickedHandoffNeverFallsBackToAutoScanWhenBatchSettledOrReplaced() async throws {
        struct StubPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.autoRule.set(true)
        rig.photo(1, generation: 1)
        window.setAppActive(true)
        window.setContinuedTask(true)
        rig.foreground.set(true)
        rig.delivery.hold.set(true)
        await rig.start()

        let receiptA = rig.picked.addBatchCapturingReceipt([
            (fileName: "handoffA.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        let startedA = await rig.engine.triggerPickedHandoff(forBatchGeneration: receiptA.batchGeneration)
        XCTAssertTrue(startedA)
        await eventually("picked A held") { rig.delivery.requests.get().count == 1 }

        // 先为 A 登记下一轮限定手选接力，随后在进入该次 drain 前把队列替换为 B
        let queuedA = await rig.engine.triggerPickedHandoff(forBatchGeneration: receiptA.batchGeneration)
        XCTAssertTrue(queuedA)
        let sessionsBefore = rig.delivery.sessions.get()
        rig.picked.clearAll()
        let receiptB = rig.picked.addBatchCapturingReceipt([
            (fileName: "okB.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        XCTAssertNotEqual(receiptB.batchGeneration, receiptA.batchGeneration)

        rig.delivery.hold.set(false)
        rig.delivery.release()
        await rig.engine.awaitIdle()

        XCTAssertEqual(rig.delivery.sessions.get(), sessionsBefore, "限定手选接力所属批次失效时绝不得新开自动传输会话")
        XCTAssertTrue(rig.importer.imported.get().isEmpty, "限定手选接力失效时绝不得回退导入自动备份照片")
        XCTAssertFalse(rig.delivery.requests.get().contains { $0.details.snapshot.mediaId == "m001" })
        XCTAssertEqual(rig.picked.summary()?.delivered, 0)
        XCTAssertTrue(rig.picked.hasOpen(inBatchGeneration: receiptB.batchGeneration))
        window.setContinuedTask(false)
    }

    /// #2427 R8 阻断 2：两笔不同限定批次的 `triggerPickedHandoff` 合并时必须保留批次集合约束，
    /// 绝不退化为无约束触发而误传第三批手选 C 或自动备份待办。
    func testCoalescedRestrictedPickedHandoffsForTwoBatchesKeepBatchConstraintAndSkipThirdBatchAndAuto() async throws {
        struct StubPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.autoRule.set(true)
        rig.photo(1, generation: 1)
        window.setAppActive(true)
        window.setContinuedTask(true)
        rig.foreground.set(true)
        rig.delivery.hold.set(true)
        await rig.start()

        let receiptA = rig.picked.addBatchCapturingReceipt([
            (fileName: "handoffA.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        let startedA = await rig.engine.triggerPickedHandoff(forBatchGeneration: receiptA.batchGeneration)
        XCTAssertTrue(startedA)
        await eventually("picked A held") { rig.delivery.requests.get().count == 1 }

        // 先合并 A 与 B 两批不同代次的限定手选接力，再在进入 drain 前替换成第三批 C
        let queuedA = await rig.engine.triggerPickedHandoff(forBatchGeneration: receiptA.batchGeneration)
        XCTAssertTrue(queuedA)
        rig.picked.clearAll()
        let receiptB = rig.picked.addBatchCapturingReceipt([
            (fileName: "handoffB.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        let queuedB = await rig.engine.triggerPickedHandoff(forBatchGeneration: receiptB.batchGeneration)
        XCTAssertTrue(queuedB)
        let sessionsBefore = rig.delivery.sessions.get()

        rig.picked.clearAll()
        let receiptC = rig.picked.addBatchCapturingReceipt([
            (fileName: "okC.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        XCTAssertNotEqual(receiptC.batchGeneration, receiptB.batchGeneration)

        rig.delivery.hold.set(false)
        rig.delivery.release()
        await rig.engine.awaitIdle()

        XCTAssertEqual(rig.delivery.sessions.get(), sessionsBefore, "A+B 合并接力仍受限于批次集合，绝不得在替换为 C 后新开会话")
        XCTAssertTrue(rig.importer.imported.get().isEmpty, "A+B 合并接力绝不得回退自动备份")
        XCTAssertFalse(rig.delivery.requests.get().contains { $0.details.snapshot.mediaId == "m001" })
        XCTAssertEqual(rig.picked.summary()?.delivered, 0, "A+B 合并接力绝不得误传第三批 C")
        XCTAssertTrue(rig.picked.hasOpen(inBatchGeneration: receiptC.batchGeneration))
        window.setContinuedTask(false)
    }

    /// #2427 R10 (#1)：用户暂停手选后点击「继续」通过 `.foregroundUserAction` 携带开放批次回执提交，
    /// 控制器必须登记 `handoffPickedBatchGeneration`；即使在 launch 前锁屏切后台中断，也不得撤单导致手选滞留，同时拒绝已被替换的旧批次。
    func testResumedForegroundUserActionWithOpenPickedReceiptBindsBatchHandoffAcrossBackgroundInterrupt() async throws {
        struct StubPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.autoRule.set(false)
        window.setAppActive(true)
        rig.foreground.set(true)
        rig.delivery.hold.set(true)

        let ledger = ContinuedTaskProcessLedger()
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let cancelled = Locked<[String]>([])
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            cancelIdentifier: { id in cancelled.update { $0.append(id) } },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            titleThrottleInterval: 0
        )
        let engine = FlowEngine(
            store: rig.store,
            media: rig.media,
            importer: rig.importer,
            delivery: rig.delivery,
            probe: rig.probe,
            presence: rig.presence,
            lease: window,
            scheduler: rig.scheduler,
            control: rig.control,
            conditions: { Conditions(paired: true, autoBackupEnabled: false, wifiOnly: false, onUnmetered: false, batteryLow: false) },
            inScope: { _ in true },
            pairingId: { "e1" },
            logger: rig.logger,
            afterCycle: {},
            onPairingIdAdvertised: { _ in },
            onView: { view in
                controller.updateProgress(view: view, picked: rig.picked.summary())
            },
            picked: rig.picked,
            isForeground: { rig.foreground.get() },
            autoRuleEnabled: { rig.autoRule.get() },
            writeAllowed: { true }
        )
        controller.setTarget(
            engine: engine,
            window: window,
            hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
            pickedState: { [picked = rig.picked] in picked.currentState() },
            withLockedPickedState: { [picked = rig.picked] body in picked.withLockedState(body) },
            retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
            releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) }
        )
        await engine.start()

        let receiptA = rig.picked.addBatchCapturingReceipt([
            (fileName: "resumeA.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        _ = await engine.triggerCapturingCycle(.pickedAdded)
        await eventually("picked held") { rig.delivery.requests.get().count == 1 }
        let paused = await engine.pause()
        XCTAssertTrue(paused)
        await engine.awaitIdle()

        // 点击继续：携带仍开放的 A 批次回执从 .foregroundUserAction 提交
        let resumeGen = await engine.resumeCapturingCycle()
        let gen = try XCTUnwrap(resumeGen)
        await eventually("resumed request active") { rig.delivery.requests.get().count == 2 }

        let resumeCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
        XCTAssertTrue(controller.request(
            origin: .foregroundUserAction,
            context: resumeCtx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            cycleGeneration: gen,
            pickedBatchGeneration: receiptA.batchGeneration,
            pickedBatchReceipt: receiptA,
            workScope: .pickedOnly
        ))
        let req = try XCTUnwrap(submitted.get().first)

        // 在 launch 前用户锁屏退后台：onAppBackground 打断手选，控制器必须保留该 pending 请求以供后台接力
        window.setAppActive(false)
        rig.foreground.set(false)
        await engine.onAppBackground()
        await engine.awaitIdle()
        XCTAssertTrue(cancelled.get().isEmpty, "携带开放批次回执的继续请求在后台中断时绝不得撤单")
        XCTAssertTrue(rig.picked.hasOpen(inBatchGeneration: receiptA.batchGeneration))

        // 系统拉起持续任务后必须成功接力传完 A
        rig.delivery.hold.set(false)
        rig.delivery.release()
        let handle = FakeContinuedHandle(identifier: req.id)
        req.launch(handle)
        await eventually("resumed picked finished via handoff") { handle.completions.get().count == 1 }
        XCTAssertEqual(handle.completions.get(), [true])
        XCTAssertFalse(rig.picked.hasOpen())
        XCTAssertEqual(ledger.count, 0)

        // 队列换成 B 后，用旧 A 回执走 .foregroundUserAction 必须拒绝
        let receiptB = rig.picked.addBatchCapturingReceipt([
            (fileName: "newB.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        XCTAssertNotEqual(receiptB.batchGeneration, receiptA.batchGeneration)
        let staleRejected = controller.request(
            origin: .foregroundUserAction,
            context: resumeCtx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            pickedBatchGeneration: receiptA.batchGeneration,
            pickedBatchReceipt: receiptA,
            workScope: .pickedOnly
        )
        XCTAssertFalse(staleRejected, "已被新批次 B 替换后，旧批次 A 回执不得再发起持续任务")
    }

    /// #2427 R10 (#2)：轮次 A 因 `.entitlementBlocked` 结算后权限恢复并开启轮次 B（`beginCycle()` 沿用旧 `settledReason`），
    /// B 在运行中上报进度时，控制器绝不得拿 A 的 `.entitlementBlocked` 撤销或失败收口 B。
    func testEntitlementRecoveryNewCycleIsNotCancelledByPriorCycleEntitlementBlockedReason() async throws {
        struct StubPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let writeAllowed = Locked(false)
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.autoRule.set(false)
        window.setAppActive(true)
        rig.foreground.set(true)
        await rig.start()

        let ledger = ContinuedTaskProcessLedger()
        let cancelled = Locked<[String]>([])
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            cancelIdentifier: { id in cancelled.update { $0.append(id) } },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            titleThrottleInterval: 0
        )
        let engine = FlowEngine(
            store: rig.store,
            media: rig.media,
            importer: rig.importer,
            delivery: rig.delivery,
            probe: rig.probe,
            presence: rig.presence,
            lease: window,
            scheduler: rig.scheduler,
            control: rig.control,
            conditions: { Conditions(paired: true, autoBackupEnabled: false, wifiOnly: false, onUnmetered: false, batteryLow: false) },
            inScope: { _ in true },
            pairingId: { "e1" },
            logger: rig.logger,
            afterCycle: {},
            onPairingIdAdvertised: { _ in },
            onView: { view in
                controller.updateProgress(view: view, picked: rig.picked.summary())
            },
            picked: rig.picked,
            isForeground: { rig.foreground.get() },
            autoRuleEnabled: { rig.autoRule.get() },
            writeAllowed: { writeAllowed.get() }
        )
        controller.setTarget(
            engine: engine,
            window: window,
            hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
            pickedState: { [picked = rig.picked] in picked.currentState() },
            withLockedPickedState: { [picked = rig.picked] body in picked.withLockedState(body) },
            retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
            releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) },
            canWrite: { writeAllowed.get() }
        )
        await engine.start()

        // 1. 轮次 A 在只读态触发并结算为 .entitlementBlocked
        let receiptA = rig.picked.addBatchCapturingReceipt([
            (fileName: "blockedA.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        _ = await engine.triggerCapturingCycle(.pickedAdded)
        await engine.awaitIdle()
        XCTAssertEqual(engine.cycleSnapshot.settledReason, .entitlementBlocked)
        let settledGenA = engine.cycleSnapshot.settledGeneration

        // 2. 权限恢复：保持引擎正在跑轮次 B（cycleSnapshot.settledReason 仍残留 A 的 .entitlementBlocked）
        writeAllowed.set(true)
        rig.delivery.hold.set(true)
        let rawGenB = await engine.triggerCapturingCycle(.pickedAdded)
        let genB = try XCTUnwrap(rawGenB)
        XCTAssertGreaterThan(genB, settledGenA)
        XCTAssertEqual(engine.cycleSnapshot.settledReason, .entitlementBlocked, "验证前置条件：beginCycle 仍保留上一轮次结算原因")
        await eventually("cycle B holding on delivery") { rig.delivery.requests.get().count == 1 }

        // 提交属于 B 的持续请求，并在 launch 前触发 updateProgress(running)：绝不得被 A 的旧原因撤销
        let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
        XCTAssertTrue(controller.request(
            origin: .foregroundPicked,
            context: ctx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            cycleGeneration: genB,
            pickedBatchReceipt: receiptA,
            workScope: .pickedOnly
        ))
        let reqB = try XCTUnwrap(submitted.get().last)
        controller.updateProgress(view: EngineView(state: .running, pending: 0, doneThisRound: 0, processingPicked: true), picked: rig.picked.summary())
        XCTAssertTrue(cancelled.get().isEmpty, "轮次 A 的 .entitlementBlocked 绝不得撤销权限恢复后的待启动请求 B")

        // 拉起会话 B 后再触发一次 running 进度更新：active B 也绝不得被 A 的旧原因报失败结束
        let handleB = FakeContinuedHandle(identifier: reqB.id)
        reqB.launch(handleB)
        controller.updateProgress(view: EngineView(state: .running, pending: 0, doneThisRound: 0, processingPicked: true), picked: rig.picked.summary())
        XCTAssertTrue(handleB.completions.get().isEmpty, "轮次 A 的旧 .entitlementBlocked 绝不得终止新活跃会话 B")

        // 放行完成必须以 success: true 收口
        rig.delivery.hold.set(false)
        rig.delivery.release()
        await eventually("cycle B finished") { handleB.completions.get().count == 1 }
        XCTAssertEqual(handleB.completions.get(), [true])
        XCTAssertEqual(ledger.count, 0)
    }

    /// #2427 R10 (#3)：当 `handleLaunch` 抢在 `submitContinued` 返回之前到达并在开窗边界落入 `.deniedReadOnly` 或 `.alreadyClosed` 时，
    /// 必须登记 `cancelledBeforeSubmitReturn`，确保随后 `submitContinued` 返回后 `controller.request(...)` 返回 `false`。
    func testHandleLaunchDeniedReadOnlyOrAlreadyClosedBeforeSubmitReturnCausesRequestToReturnFalse() async throws {
        struct StubPayload: PickedPayload {}

        for mode in ["deniedReadOnly", "alreadyClosed"] {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig("\(#function)_\(mode)", directory: dir, lease: window)
            rig.autoRule.set(false)
            window.setAppActive(true)
            rig.foreground.set(true)
            rig.delivery.hold.set(true)
            await rig.start()

            let canWriteFlag = Locked(true)
            let beforeOpenEntered = DispatchSemaphore(value: 0)
            let allowOpen = DispatchSemaphore(value: 0)
            let launchDone = DispatchSemaphore(value: 0)
            let capturedHandle = Locked<FakeContinuedHandle?>(nil)
            var controllerRef: ContinuedBackupController?

            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    let handle = FakeContinuedHandle(identifier: id)
                    capturedHandle.set(handle)
                    DispatchQueue.global().async {
                        onLaunch(handle)
                        launchDone.signal()
                    }
                    XCTAssertEqual(beforeOpenEntered.wait(timeout: .now() + 5), .success)
                    if mode == "deniedReadOnly" {
                        canWriteFlag.set(false)
                    } else {
                        controllerRef?.cancelAll()
                    }
                    allowOpen.signal()
                    XCTAssertEqual(launchDone.wait(timeout: .now() + 5), .success)
                    return true
                },
                onBeforeOpenWindow: {
                    beforeOpenEntered.signal()
                    _ = allowOpen.wait(timeout: .now() + 5)
                },
                titleThrottleInterval: 0
            )
            controllerRef = controller
            controller.setTarget(
                engine: rig.engine,
                window: window,
                hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
                pickedState: { [picked = rig.picked] in picked.currentState() },
                withLockedPickedState: { [picked = rig.picked] body in picked.withLockedState(body) },
                retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
                releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) },
                canWrite: { canWriteFlag.get() }
            )

            let receipt = rig.picked.addBatchCapturingReceipt([
                (fileName: "syncRace.mov", mimeType: "video/quicktime", payload: StubPayload()),
            ])
            let rawGen = await rig.engine.triggerCapturingCycle(.pickedAdded)
            let gen = try XCTUnwrap(rawGen)
            await eventually("picked held") { rig.delivery.requests.get().count == 1 }

            let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
            let accepted = controller.request(
                origin: .foregroundPicked,
                context: ctx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                cycleGeneration: gen,
                pickedBatchReceipt: receipt
            )
            XCTAssertFalse(accepted, "handleLaunch 在 submit 返回前按 \(mode) 拒绝时，request 必须返回 false")
            let handle = try XCTUnwrap(capturedHandle.get())
            XCTAssertEqual(handle.completions.get(), [false])
            XCTAssertFalse(window.hasContinuedTask)

            rig.delivery.hold.set(false)
            rig.delivery.release()
            await rig.engine.awaitIdle()
        }
    }

    /// #2427 R10 (#4)：`FlowEngine.triggerPickedHandoff` / `triggerContinuedHandoff` 必须在 actor 入口同步复核 `!Task.isCancelled` 与有效执行窗口，
    /// 已取消的接力任务或已关闭的执行窗绝不得登记空轮次清除原 `.waiting(.executionBlocked)`。
    func testCancelledHandoffTaskDoesNotClearExecutionBlockedWaitReasonInFlowEngine() async throws {
        struct StubPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.autoRule.set(true)
        rig.photo(1, generation: 1)
        window.setAppActive(true)
        window.setFinishingTime(true)
        rig.foreground.set(true)
        rig.delivery.hold.set(true)
        await rig.start()

        let receipt = rig.picked.addBatchCapturingReceipt([
            (fileName: "cancelRace.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        let triggered = await rig.engine.trigger(.pickedAdded)
        XCTAssertTrue(triggered)
        await eventually("picked held") { rig.delivery.requests.get().count == 1 }

        window.setAppActive(false)
        rig.foreground.set(false)
        await BackgroundRun.expireFinishingTime(engine: rig.engine, window: window)
        let blockedWaitReason = await rig.engine.view.waitReason
        XCTAssertEqual(blockedWaitReason, .executionBlocked)
        let cycleGenBefore = rig.engine.cycleSnapshot.generation

        // 1. 打开窗口后构造已取消的接力 Task 调用 triggerPickedHandoff 与 triggerContinuedHandoff：必须全部拒绝且保留 .executionBlocked
        let leaseToken = window.openContinuedTaskLease()
        let cancelledTask = Task { () -> (Bool, Bool) in
            withUnsafeCurrentTask { $0?.cancel() }
            let pickedAccepted = await rig.engine.triggerPickedHandoff(
                forBatchGeneration: receipt.batchGeneration,
                expectedSettledCycleGeneration: cycleGenBefore,
                isHandoffStillValid: { true }
            )
            let continuedAccepted = await rig.engine.triggerContinuedHandoff(
                expectedSettledCycleGeneration: cycleGenBefore,
                isHandoffStillValid: { true }
            )
            return (pickedAccepted, continuedAccepted)
        }
        let (pickedResult, continuedResult) = await cancelledTask.value
        XCTAssertFalse(pickedResult, "已取消 Task 发起的手选接力必须在 actor 入口被拒绝")
        XCTAssertFalse(continuedResult, "已取消 Task 发起的继续接力必须在 actor 入口被拒绝")

        // 2. isHandoffStillValid == false 时同样拒绝
        let closedSessionAccepted = await rig.engine.triggerPickedHandoff(
            forBatchGeneration: receipt.batchGeneration,
            expectedSettledCycleGeneration: cycleGenBefore,
            isHandoffStillValid: { false }
        )
        XCTAssertFalse(closedSessionAccepted)
        let afterClosedWaitReason = await rig.engine.view.waitReason
        XCTAssertEqual(afterClosedWaitReason, .executionBlocked, "被拒绝的过期接力绝不得清除原有 .executionBlocked 等待原因")
        XCTAssertTrue(rig.picked.hasOpen(inBatchGeneration: receipt.batchGeneration))

        // 3. 关闭窗口后也必须拒绝；重新持有效窗口则可正常接力传完
        XCTAssertTrue(window.closeContinuedTaskLease(leaseToken))
        let noWindowAccepted = await rig.engine.triggerPickedHandoff(
            forBatchGeneration: receipt.batchGeneration,
            expectedSettledCycleGeneration: cycleGenBefore,
            isHandoffStillValid: { true }
        )
        XCTAssertFalse(noWindowAccepted)
        let afterNoWindowWaitReason = await rig.engine.view.waitReason
        XCTAssertEqual(afterNoWindowWaitReason, .executionBlocked)

        let liveToken = window.openContinuedTaskLease()
        rig.delivery.hold.set(false)
        rig.delivery.release()
        let liveAccepted = await rig.engine.triggerPickedHandoff(
            forBatchGeneration: receipt.batchGeneration,
            expectedSettledCycleGeneration: cycleGenBefore,
            isHandoffStillValid: { true }
        )
        XCTAssertTrue(liveAccepted)
        await rig.engine.awaitIdle()
        XCTAssertFalse(rig.picked.hasOpen())
        XCTAssertTrue(window.closeContinuedTaskLease(liveToken))
    }

    /// #2427 R10 (#8)：手选等待 Wi-Fi 时终态副标题必须提示回到 App 继续；纯自动备份等待 Wi-Fi 时保持条件满足自动继续。
    func testWaitingWifiWithOpenPickedCompletesWithWaitingRequiresForegroundSubtitle() async throws {
        struct StubPayload: PickedPayload {}

        for isPickedScenario in [true, false] {
            let dir = TempDir()
            let window = ExecutionWindow()
            let onWifi = Locked(false)
            let rig = try Rig("\(#function)_\(isPickedScenario)", directory: dir, lease: window)
            rig.autoRule.set(!isPickedScenario)
            window.setAppActive(true)
            rig.foreground.set(true)
            if isPickedScenario {
                _ = rig.picked.addBatchCapturingReceipt([
                    (fileName: "wifiPicked.mov", mimeType: "video/quicktime", payload: StubPayload()),
                ])
            } else {
                rig.photo(1, generation: 1)
            }

            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                titleThrottleInterval: 0
            )
            let engine = FlowEngine(
                store: rig.store,
                media: rig.media,
                importer: rig.importer,
                delivery: rig.delivery,
                probe: rig.probe,
                presence: rig.presence,
                lease: window,
                scheduler: rig.scheduler,
                control: rig.control,
                conditions: { Conditions(paired: true, autoBackupEnabled: true, wifiOnly: true, onUnmetered: onWifi.get(), batteryLow: false) },
                inScope: { _ in true },
                pairingId: { "e1" },
                logger: rig.logger,
                afterCycle: {},
                onPairingIdAdvertised: { _ in },
                onView: { view in
                    controller.updateProgress(view: view, picked: rig.picked.summary())
                },
                picked: rig.picked,
                isForeground: { rig.foreground.get() },
                autoRuleEnabled: { rig.autoRule.get() },
                writeAllowed: { true }
            )
            controller.setTarget(
                engine: engine,
                window: window,
                hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
                pickedState: { [picked = rig.picked] in picked.currentState() },
                withLockedPickedState: { [picked = rig.picked] body in picked.withLockedState(body) },
                retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
                releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) }
            )
            await engine.start()

            // 先由前台触发在 run -> idle 切等待场景，验证控制器在终态按是否含未完手选选择副标题
            onWifi.set(true)
            rig.delivery.hold.set(true)
            let rawGen = await engine.triggerCapturingCycle(isPickedScenario ? .pickedAdded : .manual)
            let gen = try XCTUnwrap(rawGen)
            await eventually("delivery held") { rig.delivery.requests.get().count == 1 }

            let ctx = ContinuedBackupContext(
                isForeground: true,
                isPaired: true,
                phase: .running,
                pending: isPickedScenario ? 0 : 1,
                processingPicked: isPickedScenario,
                hasOpenPicked: isPickedScenario
            )
            XCTAssertTrue(controller.request(
                origin: isPickedScenario ? .foregroundPicked : .foregroundUserAction,
                context: ctx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                cycleGeneration: gen,
                workScope: isPickedScenario ? .pickedOnly : .includesAuto
            ))
            let req = try XCTUnwrap(submitted.get().last)
            let handle = FakeContinuedHandle(identifier: req.id)
            req.launch(handle)

            onWifi.set(false)
            await engine.onNetworkChanged()
            rig.delivery.hold.set(false)
            rig.delivery.release()
            await eventually("waiting session finished") { handle.completions.get().count == 1 }

            XCTAssertEqual(handle.completions.get(), [true])
            let expectedSubtitle = isPickedScenario ? "Return to P-Pass to resume" : "Will resume automatically when ready"
            XCTAssertEqual(handle.titles.get().last?.1, expectedSubtitle)
            XCTAssertFalse(window.hasContinuedTask)
        }
    }

    /// #2427 R10 (#9)：自动备份规则开启且存在自动待办时，纯 `.pickedAdded` 轮次（`workScope == .pickedOnly`）只计入所属手选批次数量，
    /// 绝不把自动待办算进灵动岛总数与完成文案。
    func testPurePickedSessionWithAutoBacklogNeverCountsAutoItemsInCompletionCopy() async throws {
        struct StubPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.autoRule.set(true)
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        rig.photo(3, generation: 3)
        window.setAppActive(true)
        rig.foreground.set(true)
        rig.delivery.hold.set(true)

        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            titleThrottleInterval: 0
        )
        let engine = FlowEngine(
            store: rig.store,
            media: rig.media,
            importer: rig.importer,
            delivery: rig.delivery,
            probe: rig.probe,
            presence: rig.presence,
            lease: window,
            scheduler: rig.scheduler,
            control: rig.control,
            conditions: { Conditions(paired: true, autoBackupEnabled: true, wifiOnly: false, onUnmetered: false, batteryLow: false) },
            inScope: { _ in true },
            pairingId: { "e1" },
            logger: rig.logger,
            afterCycle: {},
            onPairingIdAdvertised: { _ in },
            onView: { view in
                controller.updateProgress(view: view, picked: rig.picked.summary())
            },
            picked: rig.picked,
            isForeground: { rig.foreground.get() },
            autoRuleEnabled: { rig.autoRule.get() },
            writeAllowed: { true }
        )
        controller.setTarget(
            engine: engine,
            window: window,
            hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
            pickedState: { [picked = rig.picked] in picked.currentState() },
            withLockedPickedState: { [picked = rig.picked] body in picked.withLockedState(body) },
            retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
            releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) }
        )
        await engine.start()
        _ = try await engine.remainingSnapshot()
        let baselinePending = await engine.view.pending
        XCTAssertEqual(baselinePending, 3, "先建立 3 张自动待办基线")

        let receipt = rig.picked.addBatchCapturingReceipt([
            (fileName: "onlyPicked.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        let rawGen = await engine.triggerCapturingCycle(.pickedAdded)
        let gen = try XCTUnwrap(rawGen)
        await eventually("picked held") { rig.delivery.requests.get().count == 1 }

        let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 3, processingPicked: true, hasOpenPicked: true)
        XCTAssertTrue(controller.request(
            origin: .foregroundPicked,
            context: ctx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: receipt.total, percent: 0),
            cycleGeneration: gen,
            pickedBatchReceipt: receipt,
            workScope: .pickedOnly
        ))
        let req = try XCTUnwrap(submitted.get().first)
        let handle = FakeContinuedHandle(identifier: req.id)
        req.launch(handle)

        rig.delivery.hold.set(false)
        rig.delivery.release()
        await eventually("pure picked finished") { handle.completions.get().count == 1 }

        XCTAssertEqual(handle.completions.get(), [true])
        XCTAssertEqual(handle.titles.get().last?.1, "Completed 1 of 1 · 100%", "纯手选轮次完成文案绝不得混入 3 张自动待办")
        XCTAssertFalse(handle.titles.get().contains { $0.1.contains("of 3") || $0.1.contains("of 4") })
        XCTAssertEqual(rig.delivery.requests.get().map(\.source), ["picked"])
    }

    /// #2427 R11 阻断 1：开启自动备份且有自动积压时，混合继续请求（`.includesAuto`，初始总数 4）切后台经 `:2067` 走 `triggerPickedHandoff`
    /// 缩窄为纯手选接力后，必须立即收窄工作范围并按手选批次重算进度与总数（1 of 1），绝不得把未传输的 3 张自动待办标成 `100%`；
    /// 而经 `:2086` 普通 `triggerContinuedHandoff` 接力的纯自动恢复仍维持自动范围并完成自动传输。
    func testMixedContinueRequestNarrowedToPickedHandoffCountsOnlyPickedBatchAtCompletion() async throws {
        struct StubPayload: PickedPayload {}

        // Part A：混合继续请求切后台缩窄为限定手选接力
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig("\(#function)_narrow", directory: dir, lease: window)
            rig.autoRule.set(true)
            rig.photo(1, generation: 1)
            rig.photo(2, generation: 2)
            rig.photo(3, generation: 3)
            window.setAppActive(true)
            rig.foreground.set(true)
            rig.delivery.hold.set(true)

            let ledger = ContinuedTaskProcessLedger()
            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                onRecordSubmitted: { ledger.record($0) },
                onReleaseSubmitted: { ledger.remove($0) },
                titleThrottleInterval: 0
            )
            let engine = FlowEngine(
                store: rig.store,
                media: rig.media,
                importer: rig.importer,
                delivery: rig.delivery,
                probe: rig.probe,
                presence: rig.presence,
                lease: window,
                scheduler: rig.scheduler,
                control: rig.control,
                conditions: { Conditions(paired: true, autoBackupEnabled: true, wifiOnly: false, onUnmetered: false, batteryLow: false) },
                inScope: { _ in true },
                pairingId: { "e1" },
                logger: rig.logger,
                afterCycle: {},
                onPairingIdAdvertised: { _ in },
                onView: { view in
                    controller.updateProgress(view: view, picked: rig.picked.summary())
                },
                picked: rig.picked,
                isForeground: { rig.foreground.get() },
                autoRuleEnabled: { rig.autoRule.get() },
                writeAllowed: { true }
            )
            controller.setTarget(
                engine: engine,
                window: window,
                hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
                pickedState: { [picked = rig.picked] in picked.currentState() },
                withLockedPickedState: { [picked = rig.picked] body in picked.withLockedState(body) },
                retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
                releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) }
            )
            await engine.start()
            _ = try await engine.remainingSnapshot()
            let pendingCount = await engine.view.pending
            XCTAssertEqual(pendingCount, 3)

            // 入队 1 张手选 → 暂停 → 点击继续（携带 3 自动 + 1 手选 = 初始总数 4 的 .includesAuto 混合请求）
            let receipt = rig.picked.addBatchCapturingReceipt([
                (fileName: "pickedNarrow.mov", mimeType: "video/quicktime", payload: StubPayload()),
            ])
            _ = await engine.triggerCapturingCycle(.pickedAdded)
            await eventually("initial picked held") { rig.delivery.requests.get().count == 1 }
            let paused = await engine.pause()
            XCTAssertTrue(paused)
            await engine.awaitIdle()

            let rawResumeGen = await engine.resumeCapturingCycle()
            let resumeGen = try XCTUnwrap(rawResumeGen)
            await eventually("resumed picked held") { rig.delivery.requests.get().count == 2 }

            let resumeCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 3, processingPicked: true, hasOpenPicked: true)
            XCTAssertTrue(controller.request(
                origin: .foregroundUserAction,
                context: resumeCtx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 4, percent: 0),
                cycleGeneration: resumeGen,
                pickedBatchGeneration: receipt.batchGeneration,
                pickedBatchReceipt: receipt,
                workScope: .includesAuto
            ))
            let req = try XCTUnwrap(submitted.get().last)

            // 切后台打断，并在 launch 后通过 `:2067` 走限定手选接力
            window.setAppActive(false)
            rig.foreground.set(false)
            await engine.onAppBackground()
            await engine.awaitIdle()

            let handle = FakeContinuedHandle(identifier: req.id)
            req.launch(handle)
            await eventually("handoff triggered picked retry") { rig.delivery.requests.get().count == 3 }

            rig.delivery.hold.set(false)
            rig.delivery.release()
            await eventually("narrowed handoff completed") { handle.completions.get().count == 1 }

            XCTAssertEqual(handle.completions.get(), [true])
            XCTAssertEqual(handle.titles.get().last?.0, "Backup complete")
            XCTAssertEqual(handle.titles.get().last?.1, "Completed 1 of 1 · 100%", "缩窄为纯手选接力后绝不得把未传输的 3 张自动待办算成 100%")
            XCTAssertEqual(handle.progress.totalUnitCount, 1_000)
            XCTAssertEqual(handle.progress.completedUnitCount, 1_000)
            XCTAssertEqual(rig.delivery.requests.get().map(\.source), ["picked", "picked", "picked"])
            XCTAssertEqual(try rig.store.currentInStates([.confirmed]).count, 0, "纯手选接力不得顺带传走自动待办")
            XCTAssertEqual(ledger.count, 0)
        }

        // Part B：纯自动恢复经 `:2086` `triggerContinuedHandoff` 接力时，保持 `.includesAuto` 范围并传完自动待办
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig("\(#function)_auto", directory: dir, lease: window)
            rig.autoRule.set(true)
            rig.photo(1, generation: 1)
            rig.photo(2, generation: 2)
            window.setAppActive(true)
            window.setFinishingTime(true)
            rig.foreground.set(true)
            rig.delivery.hold.set(true)

            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                titleThrottleInterval: 0
            )
            let engine = FlowEngine(
                store: rig.store,
                media: rig.media,
                importer: rig.importer,
                delivery: rig.delivery,
                probe: rig.probe,
                presence: rig.presence,
                lease: window,
                scheduler: rig.scheduler,
                control: rig.control,
                conditions: { Conditions(paired: true, autoBackupEnabled: true, wifiOnly: false, onUnmetered: false, batteryLow: false) },
                inScope: { _ in true },
                pairingId: { "e1" },
                logger: rig.logger,
                afterCycle: {},
                onPairingIdAdvertised: { _ in },
                onView: { view in
                    controller.updateProgress(view: view, picked: rig.picked.summary())
                },
                picked: rig.picked,
                isForeground: { rig.foreground.get() },
                autoRuleEnabled: { rig.autoRule.get() },
                writeAllowed: { true }
            )
            controller.setTarget(
                engine: engine,
                window: window,
                hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
                pickedState: { [picked = rig.picked] in picked.currentState() },
                withLockedPickedState: { [picked = rig.picked] body in picked.withLockedState(body) },
                retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
                releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) }
            )
            await engine.start()
            let rawAutoGen = await engine.triggerCapturingCycle(.manual)
            let autoGen = try XCTUnwrap(rawAutoGen)
            await eventually("auto item held") { rig.delivery.requests.get().count == 1 }

            let autoCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 2, processingPicked: false, hasOpenPicked: false)
            XCTAssertTrue(controller.request(
                origin: .foregroundUserAction,
                context: autoCtx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 2, percent: 0),
                cycleGeneration: autoGen,
                workScope: .includesAuto
            ))
            let req = try XCTUnwrap(submitted.get().last)

            window.setAppActive(false)
            rig.foreground.set(false)
            await BackgroundRun.expireFinishingTime(engine: engine, window: window)
            let waitBefore = await engine.view.waitReason
            XCTAssertEqual(waitBefore, .executionBlocked)

            rig.delivery.hold.set(false)
            rig.delivery.release()
            let handle = FakeContinuedHandle(identifier: req.id)
            req.launch(handle)
            await eventually("auto handoff completed") { handle.completions.get().count == 1 }

            XCTAssertEqual(handle.completions.get(), [true])
            XCTAssertEqual(handle.titles.get().last?.1, "Completed 2 of 2 · 100%")
        }
    }

    /// #2427 R11 阻断 2：当 `handleLaunch` 在 `submitContinued` 返回前已取走 `pending` 放入 `launching` 并停在 `beforeOpen`，
    /// 此时并发调用 `cancelAll()` 移除 `launching` 后若 `submitContinued` 先于 `handleLaunch` 恢复执行并返回，
    /// 同锁记账必须令 `controller.request(...)` 返回 `false`（绝不能等 `launchDone` 后才掩盖该顺序竞态）。
    func testCancelAllRemovingLaunchingSessionBeforeSubmitReturnsCausesRequestToReturnFalseEvenBeforeLaunchResumes() async throws {
        struct StubPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.autoRule.set(false)
        window.setAppActive(true)
        rig.foreground.set(true)
        rig.delivery.hold.set(true)
        await rig.start()

        let ledger = ContinuedTaskProcessLedger()
        let beforeOpenEntered = DispatchSemaphore(value: 0)
        let allowLaunchResume = DispatchSemaphore(value: 0)
        let launchDone = DispatchSemaphore(value: 0)
        let capturedHandle = Locked<FakeContinuedHandle?>(nil)
        let beforeOpenWaitResult = Locked<DispatchTimeoutResult?>(nil)
        var controllerRef: ContinuedBackupController?

        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                let handle = FakeContinuedHandle(identifier: id)
                capturedHandle.set(handle)
                DispatchQueue.global().async {
                    onLaunch(handle)
                    launchDone.signal()
                }
                // 先确认 handleLaunch 已将 pending 移入 launching 并停在 beforeOpen
                XCTAssertEqual(beforeOpenEntered.wait(timeout: .now() + 5), .success)
                // 在 handleLaunch 尚未恢复执行到 :1878 前并发调用 cancelAll() 移除 launching
                controllerRef?.cancelAll()
                // 关键顺序：不等待 allowLaunchResume / launchDone，直接让 submitContinued 先于 handleLaunch 返回
                return true
            },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            onBeforeOpenWindow: {
                beforeOpenEntered.signal()
                let waitResult = allowLaunchResume.wait(timeout: .now() + 5)
                beforeOpenWaitResult.set(waitResult)
                XCTAssertEqual(waitResult, .success, "beforeOpen 等待必须由显式放行信号唤醒，不得超时自行恢复")
            },
            titleThrottleInterval: 0
        )
        controllerRef = controller
        controller.setTarget(
            engine: rig.engine,
            window: window,
            hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
            pickedState: { [picked = rig.picked] in picked.currentState() },
            withLockedPickedState: { [picked = rig.picked] body in picked.withLockedState(body) },
            retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
            releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) }
        )

        let receipt = rig.picked.addBatchCapturingReceipt([
            (fileName: "abortLaunching.mov", mimeType: "video/quicktime", payload: StubPayload()),
        ])
        let rawGen = await rig.engine.triggerCapturingCycle(.pickedAdded)
        let gen = try XCTUnwrap(rawGen)
        await eventually("picked held") { rig.delivery.requests.get().count == 1 }

        let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
        let accepted = controller.request(
            origin: .foregroundPicked,
            context: ctx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            cycleGeneration: gen,
            pickedBatchReceipt: receipt
        )
        // 在放行 handleLaunch 之前就必须已经返回 false
        XCTAssertFalse(accepted, "cancelAll 在 submitContinued 返回前移除 launching 会话后，request 必须立即返回 false")
        XCTAssertNil(beforeOpenWaitResult.get(), "request 返回前 handleLaunch 必须仍阻塞在 beforeOpen，不得提前恢复")

        let handle = try XCTUnwrap(capturedHandle.get())
        XCTAssertEqual(handle.completions.get(), [false])
        XCTAssertFalse(window.hasContinuedTask)

        // 再放行停在 beforeOpen 的 handleLaunch 收尾
        allowLaunchResume.signal()
        XCTAssertEqual(launchDone.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(beforeOpenWaitResult.get(), .success)
        XCTAssertEqual(ledger.count, 0)

        rig.delivery.hold.set(false)
        rig.delivery.release()
        await rig.engine.awaitIdle()
    }

    /// TC-CORE-024（R2 阻断回归反证）：同引擎轮次但不同 `pickedBatchGeneration` 到达已活跃会话时，
    /// 必须先检查轮次准入与批次归属，拒绝跨批绑定且绝不顺手升级旧活跃会话的 `workScope`。
    func testActiveSessionRejectsCrossBatchWithoutMutatingWorkScopeAndRejectsOrphanCycle() async throws {
        struct DummyPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(directory: dir, lease: window)
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        await rig.start()

        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            }
        )
        controller.setTarget(
            engine: rig.engine,
            window: window,
            pickedState: { rig.picked.currentState() },
            withLockedPickedState: { rig.picked.withLockedState($0) },
            retainPickedBatch: { rig.picked.retainBatchResult($0) },
            releasePickedBatch: { rig.picked.releaseBatchResult($0) }
        )

        rig.delivery.hold.set(true)
        window.setAppActive(true)
        let batch1 = rig.picked.addBatchCapturingReceipt([("a.jpg", "image/jpeg", DummyPayload())])
        let gen1Opt = await rig.engine.triggerCapturingCycle(.pickedAdded)
        let gen1 = try XCTUnwrap(gen1Opt)
        await eventually("picked batch 1 in flight") { rig.delivery.requests.get().count == 1 }

        let ctx1 = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 2, processingPicked: true, hasOpenPicked: true)
        XCTAssertTrue(controller.request(
            origin: .foregroundPicked,
            context: ctx1,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            cycleGeneration: gen1,
            pickedBatchGeneration: batch1.batchGeneration,
            pickedBatchReceipt: batch1,
            workScope: .pickedOnly
        ))
        let req1 = try XCTUnwrap(submitted.get().first)
        let handle1 = FakeContinuedHandle(identifier: req1.id)
        req1.launch(handle1)
        XCTAssertTrue(controller.hasAcceptedQuota(forCycleGeneration: gen1))

        // 1. 伪造过时/孤儿代次请求打向活跃会话：必须因 isCycleAdmissibleLocked 拒绝，且不升级 pickedOnly 的 workScope
        XCTAssertFalse(controller.request(
            origin: .foregroundUserAction,
            context: ctx1,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 3, percent: 0),
            cycleGeneration: 0,
            workScope: .includesAuto
        ), "孤儿代次必须被 isCycleAdmissibleLocked 拒绝，不得跳过校验直接命中 active 分支")

        // 2. 跨批冲突请求（同活跃轮次 gen1，但携带不同手选批次代次）携带 workScope = .includesAuto：
        // 必须拒绝绑定且绝不把 active 会话从 .pickedOnly 误升级为 .includesAuto（totalUnitCount 必须维持 1_000 而非叠加 2 个自动待办成 3_000）
        let fakeNewBatch = PickedBatchReceipt(batchGeneration: batch1.batchGeneration + 1, added: 1, total: 1, baselineFailed: 0)
        XCTAssertFalse(controller.request(
            origin: .foregroundUserAction,
            context: ctx1,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 3, percent: 0),
            cycleGeneration: gen1,
            pickedBatchGeneration: fakeNewBatch.batchGeneration,
            pickedBatchReceipt: fakeNewBatch,
            workScope: .includesAuto
        ))
        controller.updateProgress(
            view: EngineView(state: .running, pending: 2, doneThisRound: 0, processingPicked: true),
            picked: PickedBatchSummary(total: 1, delivered: 0, alreadyThere: 0, failed: 0, interrupted: false),
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertEqual(handle1.progress.totalUnitCount, 1_000, "跨批拒绝时绝不得提前把 active 会话 workScope 升级为 includesAuto")

        rig.delivery.release()
        await eventually("batch 1 session settled") { handle1.completions.get().count == 1 }
    }

    /// #2552：`handleAppWillTerminate()` 在 `active` 会话下必须同步刷中性暂停文案（绝不推到 100% 或伪造完成）、
    /// 以 `success: true` 恰好调用 1 次 `setTaskCompleted`、关闭租约与进程台账，且绝不置 `paused = true` 或篡改 `OrderStore` 未完成项。
    func testContinuedBackupControllerHandleAppWillTerminateActiveSession() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let control = FlowControlStore(directory: dir.url)
        let rig = try Rig(control: control, directory: dir, lease: window)
        let p1 = rig.photo(1, generation: 1)
        let p2 = rig.photo(2, generation: 2)
        try rig.order(p1, .pending)
        try rig.order(p2, .pending)
        rig.delivery.hold.set(true)
        await rig.start()

        let ledger = ContinuedTaskProcessLedger()
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let cancelledIds = Locked<[String]>([])
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            cancelIdentifier: { id in cancelledIds.update { $0.append(id) } },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            titleThrottleInterval: 60.0
        )
        controller.setTarget(engine: rig.engine, window: window)

        window.setAppActive(true)
        await rig.engine.trigger(.userContinue)
        await eventually("first delivery held") { rig.delivery.requests.get().count == 1 }

        let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 2, processingPicked: false, hasOpenPicked: false)
        XCTAssertTrue(controller.request(
            origin: .foregroundUserAction,
            context: ctx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 2, percent: 0)
        ))
        let req = try XCTUnwrap(submitted.get().first)
        XCTAssertTrue(ledger.contains(req.id))

        let handle = FakeContinuedHandle(identifier: req.id)
        req.launch(handle)
        XCTAssertTrue(window.hasContinuedTask)
        controller.updateProgress(
            view: EngineView(
                state: .running,
                pending: 2,
                doneThisRound: 0,
                current: CurrentItem(orderId: 1, fileName: "IMG_1.HEIC", bytesSent: 500, totalBytes: 1_000)
            ),
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertEqual(handle.progress.completedUnitCount, 460)
        XCTAssertEqual(handle.progress.totalUnitCount, 2_000)

        let state1Before = try rig.state(1)
        let state2Before = try rig.state(2)
        XCTAssertEqual(Set([state1Before, state2Before]), Set([.transferring, .pending]), "应同时存在传输中与待传记录")

        // 同步终止收口：不经任何 await，返回瞬间必须已完成全部收口。
        controller.handleAppWillTerminate()

        XCTAssertEqual(handle.completions.get(), [true], "willTerminate 必须同步以 success: true 收口且恰好 1 次")
        XCTAssertEqual(handle.progress.completedUnitCount, 460, "绝不得把进度伪造推进到 100%")
        XCTAssertEqual(handle.progress.totalUnitCount, 2_000)
        let lastTitle = try XCTUnwrap(handle.titles.get().last)
        XCTAssertEqual(lastTitle.0, "Backup paused", "应更新为中性暂停标题，而非完成标题")
        XCTAssertEqual(lastTitle.1, "Resume anytime in P-Pass")
        XCTAssertNotEqual(lastTitle.0, "Backup complete")
        XCTAssertFalse(window.hasContinuedTask, "持续后台租约必须同步释放")
        XCTAssertFalse(ledger.contains(req.id), "进程台账必须同步移除该 identifier")
        XCTAssertFalse(control.paused(), "绝不得调用 engine.pause() 或持久化 paused = true")
        XCTAssertEqual(try rig.state(1), state1Before, "绝不得篡改 OrderStore 中记录 1 的未完成状态")
        XCTAssertEqual(try rig.state(2), state2Before, "绝不得篡改 OrderStore 中记录 2 的未完成状态")
        XCTAssertTrue(rig.logger.contains("app_will_terminate"), "日志应明确区分 app_will_terminate")
        XCTAssertTrue(cancelledIds.get().isEmpty)

        // 幂等校验：重复调用不再二次调 setTaskCompleted
        controller.handleAppWillTerminate()
        XCTAssertEqual(handle.completions.get(), [true])

        rig.delivery.release()
        await rig.engine.awaitIdle()
        XCTAssertFalse(control.paused())
    }

    /// #2552：`handleAppWillTerminate()` 在 `launching` 会话（尚未打开执行窗口）下必须同步排干并收口，
    /// 随后 `handleLaunch` 恢复时不得再打开执行窗口，也不得修改 `PickedQueue` 中未完成项或写 `paused = true`。
    func testContinuedBackupControllerHandleAppWillTerminateLaunchingSession() async throws {
        struct StubPickedPayload: PickedPayload {}

        let dir = TempDir()
        let window = ExecutionWindow()
        let control = FlowControlStore(directory: dir.url)
        let rig = try Rig(control: control, directory: dir, lease: window)
        rig.autoRule.set(false)
        window.setAppActive(true)
        rig.foreground.set(true)
        rig.delivery.hold.set(true)
        await rig.start()

        let ledger = ContinuedTaskProcessLedger()
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let openedCount = Locked(0)
        let beforeOpenEntered = DispatchSemaphore(value: 0)
        let allowOpenContinue = DispatchSemaphore(value: 0)
        let launchReturned = DispatchSemaphore(value: 0)

        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            onBeforeOpenWindow: {
                beforeOpenEntered.signal()
                allowOpenContinue.wait()
            },
            titleThrottleInterval: 60.0
        )
        controller.setTarget(
            engine: rig.engine,
            window: window,
            hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
            pickedState: { [picked = rig.picked] in picked.currentState() },
            withLockedPickedState: { [picked = rig.picked] in picked.withLockedState($0) },
            retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
            releasePickedBatch: { [picked = rig.picked] in picked.releaseBatchResult($0) }
        )
        controller.setOnWindowOpened { openedCount.update { $0 += 1 } }

        let receipt = rig.picked.addBatchCapturingReceipt([
            (fileName: "launching.mov", mimeType: "video/quicktime", payload: StubPickedPayload()),
        ])
        let rawGen = await rig.engine.triggerCapturingCycle(.pickedAdded)
        let gen = try XCTUnwrap(rawGen)
        await eventually("picked delivery held") { rig.delivery.requests.get().count == 1 }

        let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
        XCTAssertTrue(controller.request(
            origin: .foregroundPicked,
            context: ctx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            cycleGeneration: gen,
            pickedBatchReceipt: receipt
        ))
        let req = try XCTUnwrap(submitted.get().first)
        XCTAssertTrue(ledger.contains(req.id))

        let handle = FakeContinuedHandle(identifier: req.id)
        DispatchQueue.global().async {
            req.launch(handle)
            launchReturned.signal()
        }
        XCTAssertEqual(beforeOpenEntered.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(window.hasContinuedTask, "应精确停在 launching（开窗前）阶段")

        // 同步收口 launching 会话
        controller.handleAppWillTerminate()

        XCTAssertEqual(handle.completions.get(), [true], "launching 会话必须同步以 success: true 收口")
        XCTAssertEqual(handle.progress.completedUnitCount, 0, "launching 收口不得伪造 100% 进度")
        let lastTitle = try XCTUnwrap(handle.titles.get().last)
        XCTAssertEqual(lastTitle.0, "Backup paused")
        XCTAssertEqual(lastTitle.1, "Resume anytime in P-Pass")
        XCTAssertFalse(ledger.contains(req.id))
        XCTAssertFalse(control.paused())
        XCTAssertTrue(rig.picked.hasOpen(), "绝不得篡改 PickedQueue 中未完成项状态")
        XCTAssertTrue(rig.logger.contains("app_will_terminate"))

        // 放行被阻塞的 handleLaunch：必须直接跳过开窗且不得二次完成
        allowOpenContinue.signal()
        XCTAssertEqual(launchReturned.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(window.hasContinuedTask)
        XCTAssertEqual(openedCount.get(), 0)
        XCTAssertEqual(handle.completions.get(), [true])
        XCTAssertTrue(rig.picked.hasOpen())

        rig.delivery.release()
        await rig.engine.awaitIdle()
    }

    /// #2552：`handleAppWillTerminate()` 在 `pending(.submitted)` 与 `pending(.submitting)` 下的撤单、进程台账移除与迟到拉起收口，
    /// 且绝不写 `paused = true` 或改动 `PickedQueue`。
    func testContinuedBackupControllerHandleAppWillTerminatePendingSubmittedAndSubmitting() async throws {
        struct StubPickedPayload: PickedPayload {}

        // 1) pending(.submitted)
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let control = FlowControlStore(directory: dir.url)
            let rig = try Rig(control: control, directory: dir, lease: window)
            rig.autoRule.set(false)
            window.setAppActive(true)
            rig.foreground.set(true)
            rig.delivery.hold.set(true)
            await rig.start()

            let ledger = ContinuedTaskProcessLedger()
            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let cancelledIds = Locked<[String]>([])
            let releasedBatches = Locked<[UInt64]>([])
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                cancelIdentifier: { id in cancelledIds.update { $0.append(id) } },
                onRecordSubmitted: { ledger.record($0) },
                onReleaseSubmitted: { ledger.remove($0) },
                titleThrottleInterval: 60.0
            )
            controller.setTarget(
                engine: rig.engine,
                window: window,
                hasOpenPicked: { [picked = rig.picked] in picked.hasOpen() },
                pickedState: { [picked = rig.picked] in picked.currentState() },
                retainPickedBatch: { [picked = rig.picked] in picked.retainBatchResult($0) },
                releasePickedBatch: { [picked = rig.picked] gen in
                    releasedBatches.update { $0.append(gen) }
                    picked.releaseBatchResult(gen)
                }
            )

            let receipt = rig.picked.addBatchCapturingReceipt([
                (fileName: "pending-submitted.mov", mimeType: "video/quicktime", payload: StubPickedPayload()),
            ])
            let rawGen = await rig.engine.triggerCapturingCycle(.pickedAdded)
            let gen = try XCTUnwrap(rawGen)
            await eventually("picked submitted held") { rig.delivery.requests.get().count == 1 }

            let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true)
            XCTAssertTrue(controller.request(
                origin: .foregroundPicked,
                context: ctx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                cycleGeneration: gen,
                pickedBatchReceipt: receipt
            ))
            let req = try XCTUnwrap(submitted.get().first)
            XCTAssertTrue(ledger.contains(req.id))
            XCTAssertTrue(controller.hasAcceptedQuota(forCycleGeneration: gen))

            controller.handleAppWillTerminate()

            XCTAssertEqual(cancelledIds.get(), [req.id], "pending(.submitted) 必须同步撤销系统请求")
            XCTAssertFalse(ledger.contains(req.id), "进程台账必须同步移除")
            XCTAssertFalse(controller.hasAcceptedQuota(forCycleGeneration: gen))
            XCTAssertEqual(releasedBatches.get(), [receipt.batchGeneration], "tracked batch 引用应同步释放")
            XCTAssertTrue(rig.picked.hasOpen(), "不得篡改 PickedQueue 中未完成项状态")
            XCTAssertFalse(control.paused())
            XCTAssertTrue(rig.logger.contains("app_will_terminate"))

            // 若系统仍迟到拉起，按 .returnedToForeground 安静收口（success: true，不打开窗口，不伪造完成文案）
            let lateHandle = FakeContinuedHandle(identifier: req.id)
            req.launch(lateHandle)
            XCTAssertEqual(lateHandle.completions.get(), [true])
            XCTAssertTrue(lateHandle.titles.get().isEmpty)
            XCTAssertEqual(lateHandle.progress.completedUnitCount, 0)
            XCTAssertFalse(window.hasContinuedTask)

            rig.delivery.release()
            await rig.engine.awaitIdle()
        }

        // 2) pending(.submitting)
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let control = FlowControlStore(directory: dir.url)
            let rig = try Rig(control: control, directory: dir, lease: window)
            rig.photo(1, generation: 1)
            rig.delivery.hold.set(true)
            await rig.start()

            let ledger = ContinuedTaskProcessLedger()
            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let cancelledIds = Locked<[String]>([])
            let submitEntered = DispatchSemaphore(value: 0)
            let allowSubmitReturn = DispatchSemaphore(value: 0)
            let requestFinished = DispatchSemaphore(value: 0)
            let requestResult = Locked<Bool?>(nil)

            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    submitEntered.signal()
                    allowSubmitReturn.wait()
                    return true
                },
                cancelIdentifier: { id in cancelledIds.update { $0.append(id) } },
                onRecordSubmitted: { ledger.record($0) },
                onReleaseSubmitted: { ledger.remove($0) },
                titleThrottleInterval: 60.0
            )
            controller.setTarget(engine: rig.engine, window: window)

            window.setAppActive(true)
            await rig.engine.trigger(.userContinue)
            await eventually("submitting delivery held") { rig.delivery.requests.get().count == 1 }

            let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
            DispatchQueue.global().async {
                let ok = controller.request(
                    origin: .foregroundUserAction,
                    context: ctx,
                    initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)
                )
                requestResult.set(ok)
                requestFinished.signal()
            }
            XCTAssertEqual(submitEntered.wait(timeout: .now() + 5), .success)
            let req = try XCTUnwrap(submitted.get().first)
            XCTAssertTrue(ledger.contains(req.id))

            // 提交进行中触发终止：记录延迟撤单；submit 返回后立刻追撤并移出台账。
            controller.handleAppWillTerminate()
            XCTAssertTrue(cancelledIds.get().isEmpty, "submitting 尚未返回前延后追撤")
            XCTAssertTrue(rig.logger.contains("app_will_terminate"))
            XCTAssertFalse(control.paused())

            allowSubmitReturn.signal()
            XCTAssertEqual(requestFinished.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(requestResult.get(), false, "submitting 期间触发终止后 request 必须返回 false")
            XCTAssertEqual(cancelledIds.get(), [req.id], "submit 返回后必须立即追撤")
            XCTAssertFalse(ledger.contains(req.id), "追撤后必须从进程台账移除")
            XCTAssertTrue(rig.logger.contains("reason=app_will_terminate"))

            // 若系统仍迟到拉起，按 .returnedToForeground 安静报 true
            let lateHandle = FakeContinuedHandle(identifier: req.id)
            req.launch(lateHandle)
            XCTAssertEqual(lateHandle.completions.get(), [true])
            XCTAssertFalse(window.hasContinuedTask)
            XCTAssertFalse(control.paused())

            rig.delivery.release()
            await rig.engine.awaitIdle()
        }
    }

    /// #2552：`handleAppWillTerminate()` 与 `expirationHandler` 并发竞态（双方向）：
    /// `setTaskCompleted` 最多调用一次且绝不写 `paused = true`。
    func testContinuedBackupControllerHandleAppWillTerminateRacesWithExpirationHandler() async throws {
        // 方向 A：expirationHandler 先 claimExpiration()（异步收口尚未调 setTaskCompleted），
        // 紧接着 handleAppWillTerminate() 同步执行并凭借 allowWhenExpired: true 赢得唯一一次 setTaskCompleted(success: true)。
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let control = FlowControlStore(directory: dir.url)
            let rig = try Rig(control: control, directory: dir, lease: window)
            rig.photo(1, generation: 1)
            rig.delivery.hold.set(true)
            await rig.start()

            let ledger = ContinuedTaskProcessLedger()
            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let expireTaskEntered = DispatchSemaphore(value: 0)
            let allowExpireTaskContinue = DispatchSemaphore(value: 0)
            let afterExpireCount = Locked(0)

            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                onRecordSubmitted: { ledger.record($0) },
                onReleaseSubmitted: { ledger.remove($0) },
                onBeforeExpireTask: {
                    expireTaskEntered.signal()
                    allowExpireTaskContinue.wait()
                },
                onAfterExpireTask: { afterExpireCount.update { $0 += 1 } },
                titleThrottleInterval: 60.0
            )
            controller.setTarget(engine: rig.engine, window: window)

            window.setAppActive(true)
            await rig.engine.trigger(.userContinue)
            await eventually("race A delivery held") { rig.delivery.requests.get().count == 1 }

            let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
            XCTAssertTrue(controller.request(
                origin: .foregroundUserAction,
                context: ctx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)
            ))
            let req = try XCTUnwrap(submitted.get().first)
            let handle = FakeContinuedHandle(identifier: req.id)
            req.launch(handle)
            window.setAppActive(false)

            // 1. expirationHandler 先触发并卡在异步 Task 完成前
            handle.expiration.get()?()
            XCTAssertEqual(expireTaskEntered.wait(timeout: .now() + 5), .success)
            XCTAssertTrue(handle.completions.get().isEmpty)

            // 2. handleAppWillTerminate() 同步介入：必须赢得唯一一次 setTaskCompleted(success: true)
            controller.handleAppWillTerminate()
            XCTAssertEqual(handle.completions.get(), [true])
            XCTAssertEqual(handle.titles.get().last?.0, "Backup paused")
            XCTAssertEqual(handle.titles.get().last?.1, "Resume anytime in P-Pass")
            XCTAssertFalse(ledger.contains(req.id))
            XCTAssertFalse(window.hasContinuedTask)

            // 3. 放行 expirationHandler 异步 Task：不得二次调用 setTaskCompleted
            allowExpireTaskContinue.signal()
            await eventually("race A expire task finished") { afterExpireCount.get() == 1 }
            XCTAssertEqual(handle.completions.get(), [true], "与 expirationHandler 竞态时 setTaskCompleted 最多调用一次")
            XCTAssertFalse(control.paused())

            rig.delivery.release()
            await rig.engine.awaitIdle()
        }

        // 方向 B：handleAppWillTerminate() 先同步完成，随后系统迟到触发 expirationHandler：
        // claimExpiration() 返回 nil，绝不二次调用 setTaskCompleted。
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let control = FlowControlStore(directory: dir.url)
            let rig = try Rig(control: control, directory: dir, lease: window)
            rig.photo(1, generation: 1)
            rig.delivery.hold.set(true)
            await rig.start()

            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let expireTaskCount = Locked(0)
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                onBeforeExpireTask: { expireTaskCount.update { $0 += 1 } },
                titleThrottleInterval: 60.0
            )
            controller.setTarget(engine: rig.engine, window: window)

            window.setAppActive(true)
            await rig.engine.trigger(.userContinue)
            await eventually("race B delivery held") { rig.delivery.requests.get().count == 1 }

            let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
            XCTAssertTrue(controller.request(
                origin: .foregroundUserAction,
                context: ctx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0)
            ))
            let req = try XCTUnwrap(submitted.get().first)
            let handle = FakeContinuedHandle(identifier: req.id)
            req.launch(handle)
            window.setAppActive(false)

            controller.handleAppWillTerminate()
            XCTAssertEqual(handle.completions.get(), [true])

            handle.expiration.get()?()
            XCTAssertEqual(handle.completions.get(), [true], "终态后迟到的 expirationHandler 绝不得二次调 setTaskCompleted")
            XCTAssertEqual(expireTaskCount.get(), 0)
            XCTAssertFalse(control.paused())

            rig.delivery.release()
            await rig.engine.awaitIdle()
        }
    }

    /// #2554：活跃轮次合并 `.appForeground` 触发递增 `generation` 后，
    /// 已有 `pending` / `active` 持续后台配额与 `activeCycleKey` 仍归属该活跃轮次，不失配退回 `.prompt`。
    func testActiveCycleCoalescedAppForegroundRetainsQuotaAndActiveCycleKey() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.photo(1, generation: 1)
        rig.delivery.hold.set(true)
        defer { rig.delivery.release() }
        await rig.start()

        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            titleThrottleInterval: 60.0
        )
        controller.setTarget(engine: rig.engine, window: window)

        window.setAppActive(true)
        let rawGen1 = await rig.engine.triggerCapturingCycle(.userContinue)
        let gen1 = try XCTUnwrap(rawGen1)
        await eventually("delivery held in active cycle", timeout: 3) { rig.delivery.requests.get().count == 1 }

        let snapBefore = rig.engine.cycleSnapshot
        XCTAssertTrue(snapBefore.isActive)
        XCTAssertEqual(snapBefore.generation, gen1)
        XCTAssertEqual(snapBefore.activeCycleGeneration, gen1)
        XCTAssertEqual(snapBefore.activeCycleKey, gen1)

        let fgCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
        XCTAssertTrue(controller.request(
            origin: .foregroundUserAction,
            context: fgCtx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            cycleGeneration: gen1
        ))
        XCTAssertTrue(controller.hasAcceptedQuota(forCycleGeneration: gen1))

        // 回前台触发 `.appForeground` 合并进仍在运行的活跃轮次，内部 generation 递增但 activeCycleKey 保持不变
        let startedNew = await rig.engine.trigger(.appForeground)
        XCTAssertFalse(startedNew)
        let snapCoalesced = rig.engine.cycleSnapshot
        XCTAssertTrue(snapCoalesced.isActive)
        XCTAssertGreaterThan(snapCoalesced.generation, gen1)
        XCTAssertEqual(snapCoalesced.activeCycleGeneration, gen1)
        XCTAssertEqual(snapCoalesced.activeCycleKey, gen1)
        XCTAssertTrue(controller.hasAcceptedQuota(forCycleGeneration: snapCoalesced.generation),
                      "pending 配额在同活跃轮次合并 .appForeground 后不得因 generation 递增失配")

        // 系统拉起为 active 会话后，再次合并触发也必须持续命中 hasAcceptedQuota
        let req = try XCTUnwrap(submitted.get().first)
        let handle = FakeContinuedHandle(identifier: req.id)
        req.launch(handle)
        XCTAssertTrue(controller.hasAcceptedQuota(forCycleGeneration: snapCoalesced.generation),
                      "active 会话在同活跃轮次合并 .appForeground 后必须继续保持 .granted 配额")

        _ = await rig.engine.trigger(.mediaChange)
        let snapCoalesced2 = rig.engine.cycleSnapshot
        XCTAssertGreaterThan(snapCoalesced2.generation, snapCoalesced.generation)
        XCTAssertEqual(snapCoalesced2.activeCycleKey, gen1)
        XCTAssertTrue(controller.hasAcceptedQuota(forCycleGeneration: snapCoalesced2.generation))

        // 放行完成整轮后，活跃轮次收口，新轮次不再误继承旧配额
        rig.delivery.release()
        await eventually("continued task finished after round completion", timeout: 3) { handle.completions.get().count == 1 }
        await rig.engine.awaitIdle()
        XCTAssertFalse(controller.hasAcceptedQuota(forCycleGeneration: snapCoalesced2.generation + 1))
    }

    /// #2554：回前台 `.active` 调用 `cancelStalePendingOnForeground` 时，
    /// 活跃传输轮次归属的 `pending` 必须保留；空闲、暂停、等待或只读态的陈旧 `pending` 仍正常撤销。
    func testCancelStalePendingOnForegroundPreservesActiveRoundAndCancelsInactive() async throws {
        let dir = TempDir()
        let window = ExecutionWindow()
        let rig = try Rig(#function, directory: dir, lease: window)
        rig.photo(1, generation: 1)
        rig.delivery.hold.set(true)
        defer { rig.delivery.release() }
        await rig.start()

        let canWrite = Locked(true)
        let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
        let cancelledIds = Locked<[String]>([])
        let controller = ContinuedBackupController(
            logger: rig.logger,
            submitContinued: { id, _, _, onLaunch in
                submitted.update { $0.append((id, onLaunch)) }
                return true
            },
            cancelIdentifier: { id in cancelledIds.update { $0.append(id) } },
            titleThrottleInterval: 60.0
        )
        controller.setTarget(engine: rig.engine, window: window, canWrite: { canWrite.get() })

        window.setAppActive(true)
        let rawGen1 = await rig.engine.triggerCapturingCycle(.userContinue)
        let gen1 = try XCTUnwrap(rawGen1)
        await eventually("active round delivery held", timeout: 3) { rig.delivery.requests.get().count == 1 }

        let activeView = await rig.engine.view
        XCTAssertEqual(activeView.state, .running)
        controller.updateProgress(view: activeView)

        let fgCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
        XCTAssertTrue(controller.request(
            origin: .foregroundUserAction,
            context: fgCtx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            cycleGeneration: gen1
        ))
        let req1 = try XCTUnwrap(submitted.get().last)

        // 1. 活跃传输中回前台：保留归属本轮的 pending，绝不撤销
        controller.cancelStalePendingOnForeground(reason: "foreground_active")
        XCTAssertTrue(cancelledIds.get().isEmpty, "活跃传输轮次中回前台不得误撤本轮 pending 配额")
        XCTAssertTrue(controller.hasAcceptedQuota(forCycleGeneration: gen1))

        // 2. 即便已先合并 .appForeground 触发，活跃轮次中回前台同样保留本轮 pending
        _ = await rig.engine.trigger(.appForeground)
        controller.cancelStalePendingOnForeground(reason: "foreground_active")
        XCTAssertTrue(cancelledIds.get().isEmpty)
        XCTAssertTrue(controller.hasAcceptedQuota(forCycleGeneration: rig.engine.cycleSnapshot.generation))

        // 3. 引擎已暂停后回前台：陈旧 pending 必须正常撤销
        let didPause = await rig.engine.pause()
        XCTAssertTrue(didPause)
        controller.cancelStalePendingOnForeground(reason: "foreground_active")
        XCTAssertEqual(cancelledIds.get(), [req1.id])
        XCTAssertFalse(controller.hasAcceptedQuota(forCycleGeneration: gen1))

        // 4. 恢复后放行进入空闲态（无活跃轮次）时若有陈旧 pending，回前台必须撤销
        let rawGen2 = await rig.engine.resumeCapturingCycle()
        let gen2 = try XCTUnwrap(rawGen2)
        await eventually("resumed round delivery held", timeout: 3) { rig.delivery.requests.get().count == 2 }
        controller.updateProgress(view: await rig.engine.view)
        XCTAssertTrue(controller.request(
            origin: .foregroundUserAction,
            context: fgCtx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            cycleGeneration: gen2
        ))
        let req2 = try XCTUnwrap(submitted.get().last)
        rig.delivery.release()
        await rig.engine.awaitIdle()
        controller.cancelStalePendingOnForeground(reason: "foreground_active")
        XCTAssertEqual(cancelledIds.get().last, req2.id, "空闲态回前台必须撤销陈旧 pending")
    }

    /// #2554：后台 5 分钟配额到期与瞬时断网（`.desktopUnreachable` / `.wifi`）均报 `success: true` 安静收口，
    /// 置起 `needsAutoReacquireOnForeground` 供回前台恢复时自动续领一次；
    /// 用户主动暂停、断开配对、整轮传完或从未申请过后台任务时绝不置起或残留该标记。
    func testExpirationAndTransientNetworkInterruptFinishTrueAndDriveForegroundAutoReacquire() async throws {
        // 1. 系统配额到期：释放租约、不置 paused、报 success: true、不刷标题、置起自动续领并在回前台恢复时消费一次
        do {
            let dir = TempDir()
            let control = FlowControlStore(directory: dir.url)
            let window = ExecutionWindow()
            let rig = try Rig("\(#function)_expire", control: control, directory: dir, lease: window)
            rig.photo(1, generation: 1)
            rig.photo(2, generation: 2)
            rig.delivery.hold.set(true)
            defer { rig.delivery.release() }
            await rig.start()

            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                titleThrottleInterval: 60.0
            )
            controller.setTarget(engine: rig.engine, window: window)
            XCTAssertFalse(controller.needsAutoReacquireOnForeground, "从未请求过后台任务时绝不得置起自动续领")

            window.setAppActive(true)
            let rawGen1 = await rig.engine.triggerCapturingCycle(.userContinue)
            let gen1 = try XCTUnwrap(rawGen1)
            await eventually("photo 1 held in flight", timeout: 3) { rig.delivery.requests.get().count == 1 }

            let fgCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 2, processingPicked: false, hasOpenPicked: false)
            XCTAssertTrue(controller.request(
                origin: .foregroundUserAction,
                context: fgCtx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 2, percent: 0),
                cycleGeneration: gen1
            ))
            let req1 = try XCTUnwrap(submitted.get().last)
            let handle1 = FakeContinuedHandle(identifier: req1.id)
            req1.launch(handle1)
            window.setAppActive(false)

            let titlesBeforeExpire = handle1.titles.get().count
            handle1.expiration.get()?()
            await eventually("expiration completed with success true", timeout: 3) { handle1.completions.get().count == 1 }
            await rig.engine.awaitIdle()

            XCTAssertEqual(handle1.completions.get(), [true], "配额到期必须报 success: true 消灭假性黄叹号")
            XCTAssertEqual(handle1.titles.get().count, titlesBeforeExpire, "配额到期直接安静收口，不额外刷屏改标题")
            XCTAssertFalse(window.hasContinuedTask)
            XCTAssertFalse(control.paused(), "配额到期绝不置 paused=true")
            let viewAfterExpire = await rig.engine.view
            XCTAssertEqual(viewAfterExpire.waitReason, .executionBlocked)
            XCTAssertTrue(controller.needsAutoReacquireOnForeground, "已授权后台任务到期后必须置起回前台自动续领标记")

            // 回前台恢复传输：消费一次标记并续领新配额
            window.setAppActive(true)
            await rig.engine.onAppForeground()
            await eventually("resumed foreground delivery held", timeout: 3) { rig.delivery.requests.get().count >= 2 }
            let resumedGen = rig.engine.cycleSnapshot.generation
            XCTAssertTrue(rig.engine.cycleSnapshot.isActive)
            XCTAssertTrue(controller.consumeAutoReacquireOnForeground(), "回前台首次必须消费自动续领标记")
            XCTAssertFalse(controller.consumeAutoReacquireOnForeground(), "二次消费必须返回 false 防重复提交")
            XCTAssertTrue(controller.request(
                origin: .foregroundUserAction,
                context: fgCtx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 2, percent: 0),
                cycleGeneration: resumedGen
            ))
            let req2 = try XCTUnwrap(submitted.get().last)
            let handle2 = FakeContinuedHandle(identifier: req2.id)
            req2.launch(handle2)
            rig.delivery.release()
            await eventually("second continued task completed cleanly", timeout: 3) { handle2.completions.get().count == 1 }
            await rig.engine.awaitIdle()
            XCTAssertEqual(handle2.completions.get(), [true])
            XCTAssertFalse(controller.needsAutoReacquireOnForeground, "整轮传完后自动续领标记必须清零")
        }

        // 2. 瞬时断网（.waiting(.desktopUnreachable)）报 success: true 并置起自动续领；随后用户主动暂停或断连必须清零
        do {
            let dir = TempDir()
            let window = ExecutionWindow()
            let rig = try Rig("\(#function)_unreachable", directory: dir, lease: window)
            rig.photo(1, generation: 1)
            rig.delivery.hold.set(true)
            rig.delivery.script.update { script in
                for _ in 0..<3 { script.append { _ in .pathFailure("wifi_off") } }
            }
            defer { rig.delivery.release() }
            await rig.start()

            let submitted = Locked<[(id: String, launch: @Sendable (any ContinuedProcessingTaskHandle) -> Void)]>([])
            let controller = ContinuedBackupController(
                logger: rig.logger,
                submitContinued: { id, _, _, onLaunch in
                    submitted.update { $0.append((id, onLaunch)) }
                    return true
                },
                titleThrottleInterval: 60.0
            )
            controller.setTarget(engine: rig.engine, window: window)

            window.setAppActive(true)
            let rawGen = await rig.engine.triggerCapturingCycle(.userContinue)
            let gen = try XCTUnwrap(rawGen)
            await eventually("unreachable test delivery held", timeout: 3) { rig.delivery.requests.get().count == 1 }

            let fgCtx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 1, processingPicked: false, hasOpenPicked: false)
            XCTAssertTrue(controller.request(
                origin: .foregroundUserAction,
                context: fgCtx,
                initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
                cycleGeneration: gen
            ))
            let req = try XCTUnwrap(submitted.get().last)
            let handle = FakeContinuedHandle(identifier: req.id)
            req.launch(handle)
            window.setAppActive(false)

            rig.delivery.release()
            await eventually("desktopUnreachable finished continued session cleanly", timeout: 3) { handle.completions.get().count == 1 }
            XCTAssertEqual(handle.completions.get(), [true], ".waiting(.desktopUnreachable) 必须报 success: true")
            XCTAssertTrue(controller.needsAutoReacquireOnForeground, "瞬时断网中断已授权后台任务后必须置起自动续领标记")

            // 用户主动暂停后必须清除自动续领标记
            controller.finishForUserPause()
            XCTAssertFalse(controller.needsAutoReacquireOnForeground, "用户主动暂停后绝不得保留自动续领标记")
        }
    }
}
#endif

/// 短任务窗口（第 4 种执行窗口）：20 秒自收尾、只传照片。
final class ShortTaskWindowTests: XCTestCase {
    func testPhotosOnlyHoldsOnlyWhileTheShortTaskIsTheSoleWindow() {
        let w = ExecutionWindow()
        XCTAssertFalse(w.photosOnly)
        w.setShortTask(true)
        XCTAssertTrue(w.photosOnly)
        XCTAssertTrue(w.hasExecutionTime)
        for set in [{ w.setAppActive(true) }, { w.setFinishingTime(true) }, { w.setBackgroundTask(true) }, { w.setNightlyTask(true) }, { w.setContinuedTask(true) }] {
            set()
            XCTAssertFalse(w.photosOnly, "任一其他窗口开着就不是只传照片")
            w.setAppActive(false); w.setFinishingTime(false); w.setBackgroundTask(false); w.setNightlyTask(false); w.setContinuedTask(false)
            XCTAssertTrue(w.photosOnly)
        }
        w.setShortTask(false)
        XCTAssertFalse(w.photosOnly)
    }

    private func makeRig(_ name: String = #function) throws -> (Rig, ExecutionWindow) {
        let window = ExecutionWindow()
        let rig = try Rig(name, lease: window)
        return (rig, window)
    }

    /// 只开短任务窗口：照片照常处理；新视频建一行待传输（不带 hash、不计次数、不进跳过名单），游标越过它；不空转；
    /// 之后长任务窗口来了照常把视频传完。
    func testOnlyTheShortWindowSendsPhotosAndLeavesNewVideosPending() async throws {
        let (rig, window) = try makeRig()
        rig.photo(1, generation: 1, video: true)
        rig.photo(2, generation: 2)
        rig.photo(3, generation: 3, video: true)
        rig.photo(4, generation: 4)
        await rig.start()
        let ok = await BackgroundRun.runShort(engine: rig.engine, window: window, logger: rig.logger)
        XCTAssertTrue(ok)
        XCTAssertEqual(rig.delivery.deliveredIds, [2, 4])
        for n in [1, 3] {
            XCTAssertEqual(try rig.state(n), .pending)
            XCTAssertEqual(try rig.current(n)?.attempts, 0)
            XCTAssertNil(try rig.current(n)?.contentHash)
            XCTAssertFalse(try rig.store.isSkipped(mid(n)))
        }
        XCTAssertEqual(rig.importer.imported.get().count, 2, "视频一次都没读")
        XCTAssertEqual(try rig.generation(), 4, "游标越过了视频，不挡后面的照片")
        XCTAssertFalse(window.hasExecutionTime)

        // 再来一次短任务：没有新东西，视频仍原样，不空转。
        _ = await BackgroundRun.runShort(engine: rig.engine, window: window, logger: rig.logger)
        XCTAssertEqual(rig.importer.imported.get().count, 2)

        // 长任务窗口来了：视频照常处理。
        window.setBackgroundTask(true)
        await rig.trigger(.periodic)
        window.setBackgroundTask(false)
        XCTAssertEqual(Set(rig.delivery.deliveredIds), [1, 2, 3, 4])
    }

    /// 短任务默认用 MEDIA_CHANGE：只做增量发现，不做全量对账（不查源文件、不置脏扫描、不调 reconcileSourcePresence），
    /// 新照片仍经 G 游标被处理；对账留给 PERIODIC 等长任务 / 前台。
    func testTheShortTaskDiscoversIncrementallyAndSkipsReconcile() async throws {
        let (rig, window) = try makeRig()
        let old = rig.photo(1, generation: 1)
        let o1 = try rig.order(old, .confirmed)
        try rig.advanceG(1)
        await rig.start()
        rig.media.remove(1) // 对账轮才会把它打成 source_missing
        rig.photo(2, generation: 2)
        let callsBefore = rig.media.existingIdsCalls.get()

        let ok = await BackgroundRun.runShort(engine: rig.engine, window: window, logger: rig.logger)
        XCTAssertTrue(ok)
        XCTAssertEqual(rig.delivery.deliveredIds, [2], "新照片经增量发现被处理")
        XCTAssertEqual(rig.media.existingIdsCalls.get(), callsBefore, "没有源文件存在性查询")
        XCTAssertEqual(try rig.store.get(o1.id)?.sourceMissing, false, "没有对账：没打 source_missing")
        XCTAssertFalse(try rig.store.scanState().dirty, "没有置脏扫描")
        XCTAssertFalse(rig.logger.lines.contains { $0.contains("source_missing:") })

        // 对照：同一个库里 PERIODIC 确实会对账，说明上面的断言能抓到对账。
        await rig.trigger(.periodic)
        XCTAssertEqual(try rig.store.get(o1.id)?.sourceMissing, true)
    }

    /// 已有的待传输 / 传输中视频：只开短任务窗口时状态原样（不改状态、不加次数），照片照常；本轮不重复取同一张。
    func testExistingVideoOrdersStayAsTheyAreUnderTheShortWindow() async throws {
        let (rig, window) = try makeRig()
        let v1 = rig.photo(1, generation: 1, video: true)
        let v2 = rig.photo(2, generation: 2, video: true)
        let p3 = rig.photo(3, generation: 3)
        try rig.order(v1, .pending)
        try rig.order(v2, .transferring)
        try rig.order(p3, .pending)
        try rig.advanceG(3)
        await rig.start()
        _ = await BackgroundRun.runShort(engine: rig.engine, window: window, logger: rig.logger)
        XCTAssertEqual(rig.delivery.deliveredIds, [3])
        XCTAssertEqual(try rig.state(1), .pending)
        XCTAssertEqual(try rig.state(2), .transferring)
        XCTAssertEqual(try rig.current(1)?.attempts, 0)
        XCTAssertEqual(try rig.current(2)?.attempts, 0)
        XCTAssertTrue(rig.importer.imported.get().allSatisfy { $0 == p3.mediaId })
        XCTAssertFalse(try rig.store.isSkipped(v1.mediaId))
    }

    /// 前台窗口同时开着：视频照常处理（不是只传照片）。
    func testVideosAreProcessedWhenAnotherWindowIsOpen() async throws {
        let (rig, window) = try makeRig()
        rig.photo(1, generation: 1, video: true)
        rig.photo(2, generation: 2)
        await rig.start()
        window.setAppActive(true)
        window.setShortTask(true)
        XCTAssertFalse(window.photosOnly)
        await rig.trigger(.periodic)
        XCTAssertEqual(Set(rig.delivery.deliveredIds), [1, 2])
        window.setShortTask(false)
    }

    /// 计时到点走与系统到期相同的收尾：在飞的那张保持传输中、不计次数、等待中（EXECUTION_BLOCKED）。
    func testTheBudgetExpiresTheShortTaskLikeASystemExpiry() async throws {
        let (rig, window) = try makeRig()
        rig.photo(1, generation: 1)
        await rig.start()
        rig.delivery.hold.set(true)
        let ok = await BackgroundRun.runShort(engine: rig.engine, window: window, logger: rig.logger, budget: 0.1)
        XCTAssertTrue(ok)
        XCTAssertEqual(try rig.state(1), .transferring)
        XCTAssertEqual(try rig.current(1)?.attempts, 0)
        XCTAssertEqual(rig.delivery.cancelled.get().count, 1)
        let view = await rig.engine.view
        XCTAssertEqual(view.waitReason, .executionBlocked)
        XCTAssertFalse(window.hasExecutionTime)
    }

    /// 短任务跑着、用户打开 App——计时到点只关短任务自己的窗口，前台还开着，这一轮不能被停；
    /// 之后的照片和视频（此时不再只传照片）继续处理（确定性预算门闩，零固定 sleep）。
    func testTheShortBudgetDoesNotStopARoundThatTheForegroundKeepsOpen() async throws {
        let (rig, window) = try makeRig()
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2, video: true)
        rig.photo(3, generation: 3)
        await rig.start()
        rig.delivery.hold.set(true)
        let (budgetStream, budgetContinuation) = AsyncStream.makeStream(of: Void.self)
        let run = Task {
            await BackgroundRun.runShort(
                engine: rig.engine,
                window: window,
                logger: rig.logger,
                budget: 0.3,
                waitBudget: { _ in
                    for await _ in budgetStream { break }
                }
            )
        }
        await eventually("first delivery started") { rig.delivery.requests.get().count == 1 }
        window.setAppActive(true)
        budgetContinuation.yield()
        budgetContinuation.finish() // 确定性触发预算到期
        let ok = await run.value // 到点立即返回，不等这一轮
        XCTAssertTrue(ok)
        XCTAssertTrue(window.hasExecutionTime, "前台窗口仍开着")
        XCTAssertEqual(rig.delivery.cancelled.get().count, 0, "在飞的那张没被取消")
        rig.delivery.release()
        await rig.engine.awaitIdle()
        XCTAssertEqual(Set(rig.delivery.deliveredIds), [1, 2, 3])
        let view = await rig.engine.view
        XCTAssertNotEqual(view.waitReason, .executionBlocked)
    }

    /// 长任务到期、前台还开着：只关长任务自己，这一轮不停。
    func testALongTaskExpiryDoesNotStopARoundThatTheForegroundKeepsOpen() async throws {
        let (rig, window) = try makeRig()
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        await rig.start()
        window.setAppActive(true)
        window.setBackgroundTask(true)
        rig.delivery.hold.set(true)
        await rig.engine.trigger(.periodic)
        await eventually("delivery started") { rig.delivery.requests.get().count == 1 }
        await BackgroundRun.expire(engine: rig.engine, window: window)
        XCTAssertTrue(window.hasExecutionTime)
        XCTAssertEqual(rig.delivery.cancelled.get().count, 0)
        rig.delivery.release()
        await rig.engine.awaitIdle()
        XCTAssertEqual(Set(rig.delivery.deliveredIds), [1, 2])
        let view = await rig.engine.view
        XCTAssertNotEqual(view.waitReason, .executionBlocked)
    }

    /// 叠加：宽限期开着时启动短任务 → 宽限期先到期 → 只剩短任务窗口，photosOnly 变 true：视频保持原状、照片照常；
    /// 计时到点收尾，在飞的那张保持传输中。
    func testAGraceWindowExpiringLeavesTheShortWindowPhotosOnly() async throws {
        let (rig, window) = try makeRig()
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2, video: true)
        rig.photo(3, generation: 3)
        await rig.start()
        let delivery = rig.delivery
        delivery.onStart.set { r in if r.details.snapshot.mediaId == mid(3) { delivery.hold.set(true) } }
        window.setFinishingTime(true)
        delivery.hold.set(true)
        let run = Task { await BackgroundRun.runShort(engine: rig.engine, window: window, logger: rig.logger, budget: 0.8) }
        await eventually("first delivery started") { delivery.requests.get().count == 1 }
        XCTAssertEqual(window.openSourcesExceptShort, ["finishing"])
        await BackgroundRun.expireFinishingTime(engine: rig.engine, window: window)
        XCTAssertTrue(window.photosOnly)
        XCTAssertEqual(delivery.cancelled.get().count, 0, "短任务窗口还开着，这一轮不停")
        delivery.release()
        await eventually("photo 3 started") { delivery.requests.get().count == 2 }
        XCTAssertEqual(delivery.deliveredIds, [1, 3])
        XCTAssertEqual(try rig.state(2), .pending, "视频保持原状")
        XCTAssertFalse(rig.importer.imported.get().contains(mid(2)))
        let ok = await run.value
        XCTAssertTrue(ok)
        XCTAssertEqual(try rig.state(3), .transferring)
        XCTAssertEqual(try rig.current(3)?.attempts, 0)
        XCTAssertEqual(delivery.cancelled.get().count, 1)
    }

    /// 叠加：前台开着时启动短任务 → 计时到点 → runShort 返回（不等前台那一轮），这一轮没被停，前台继续跑。
    func testTheShortTaskReturnsAtTheBudgetWhileTheForegroundRoundKeepsRunning() async throws {
        let (rig, window) = try makeRig()
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        await rig.start()
        window.setAppActive(true)
        rig.delivery.hold.set(true)
        await rig.engine.trigger(.appForeground)
        await eventually("foreground round in flight") { rig.delivery.requests.get().count == 1 }
        let ok = await BackgroundRun.runShort(engine: rig.engine, window: window, logger: rig.logger, budget: 0.2)
        XCTAssertTrue(ok, "到点就返回，不等前台那一轮")
        XCTAssertTrue(rig.logger.lines.contains { $0.contains("others=[\"foreground\"]") }, "叠加运行，日志记下其他窗口")
        XCTAssertTrue(rig.logger.lines.contains { $0.contains("finish=budget") })
        XCTAssertFalse(window.photosOnly)
        XCTAssertTrue(window.hasExecutionTime)
        XCTAssertEqual(rig.delivery.cancelled.get().count, 0)
        rig.delivery.release()
        await rig.engine.awaitIdle()
        XCTAssertEqual(Set(rig.delivery.deliveredIds), [1, 2])
        let view = await rig.engine.view
        XCTAssertNotEqual(view.waitReason, .executionBlocked)
    }

    // MARK: 到期以引擎重读租约为准

    /// 过时的到期：宽限期关掉、到期信号还在路上时用户回了前台、前台一轮已开跑——信号送到时还有执行时间，这一轮不停。
    func testAStaleExpiryDoesNotStopTheForegroundRound() async throws {
        let (rig, window) = try makeRig()
        rig.photo(1, generation: 1)
        rig.photo(2, generation: 2)
        await rig.start()
        window.setFinishingTime(true)
        window.setFinishingTime(false) // 宽限期到期：只关自己；到期信号异步送往引擎
        window.setAppActive(true) // 信号送到之前：回前台
        rig.delivery.hold.set(true)
        await rig.engine.onAppForeground()
        await eventually("foreground round in flight") { rig.delivery.requests.get().count == 1 }
        await rig.engine.onLeaseExpired() // 过时的信号现在才送到
        XCTAssertEqual(rig.delivery.cancelled.get().count, 0, "前台持有执行时间，在飞的那张不取消")
        rig.delivery.release()
        await rig.engine.awaitIdle()
        XCTAssertEqual(Set(rig.delivery.deliveredIds), [1, 2])
        let view = await rig.engine.view
        XCTAssertNotEqual(view.waitReason, .executionBlocked)
    }

    /// 停的过程中回前台：确实没有执行时间、引擎开始停；等在飞那张退出时用户回前台并触发 APP_FOREGROUND——
    /// 停完之后还有执行时间、有触发，接着跑，不卡在 EXECUTION_BLOCKED。
    func testAForegroundArrivingWhileStoppingRunsAgain() async throws {
        let (rig, window) = try makeRig()
        rig.photo(1, generation: 1)
        await rig.start()
        window.setFinishingTime(true)
        rig.delivery.hold.set(true)
        let engine: FlowEngine = rig.engine, delivery = rig.delivery
        delivery.onCancel.set { _ in
            delivery.onCancel.set { _ in }
            delivery.hold.set(false)
            window.setAppActive(true)
            await engine.onAppForeground()
        }
        await engine.trigger(.networkChange)
        await eventually("grace round in flight") { delivery.requests.get().count == 1 }
        await BackgroundRun.expireFinishingTime(engine: engine, window: window)
        XCTAssertEqual(delivery.cancelled.get().count, 1, "确实没有执行时间：停了")
        await eventually("ran again after the stop") { delivery.requests.get().count == 2 }
        await engine.awaitIdle()
        XCTAssertEqual(try rig.state(1), .confirmed)
        let view = await engine.view
        XCTAssertNotEqual(view.waitReason, .executionBlocked)
    }

    /// 反证对照：真到期（没有任何窗口开着）仍然停、在飞的保持传输中、等待中。
    func testAGenuineExpiryStillStops() async throws {
        let (rig, window) = try makeRig()
        rig.photo(1, generation: 1)
        await rig.start()
        window.setFinishingTime(true)
        rig.delivery.hold.set(true)
        await rig.engine.trigger(.networkChange)
        await eventually("grace round in flight") { rig.delivery.requests.get().count == 1 }
        await BackgroundRun.expireFinishingTime(engine: rig.engine, window: window)
        XCTAssertFalse(window.hasExecutionTime)
        XCTAssertEqual(try rig.state(1), .transferring)
        XCTAssertEqual(rig.delivery.cancelled.get().count, 1)
        let view = await rig.engine.view
        XCTAssertEqual(view.waitReason, .executionBlocked)
    }

    // MARK: - #2477 确定性核心行为与反证单测（TC-CORE-018 / 020 / 021 / 024 + 方案 1 轻条）

    /// TC-CORE-018（纯归约）：低电量模式在选项 A 与 B 均统一优先退出常亮；任一非活跃/空闲/暂停/等待/空队列退出边立即归约 false。
    func testIdleTimerReducerPoliciesAndExitEdges() {
        let activeBase = IdleTimerInput(
            isSystemForegroundActive: true,
            engineState: .running,
            hasActiveTransferWork: true,
            isLowPowerMode: false,
            isPluggedIn: false,
            initiatedByExplicitUserAction: false,
            policy: .activeTransferExceptLowPower
        )
        XCTAssertTrue(IdleTimerReducer.shouldDisableIdleTimer(activeBase), "方案 A 前台活跃传输应防熄屏")

        // 方案 A 每一条退出边均须同次归约为 false
        var lowPower = activeBase; lowPower.isLowPowerMode = true
        XCTAssertFalse(IdleTimerReducer.shouldDisableIdleTimer(lowPower), "方案 A 低电量模式必须立即恢复锁屏")

        var inactive = activeBase; inactive.isSystemForegroundActive = false
        XCTAssertFalse(IdleTimerReducer.shouldDisableIdleTimer(inactive), "非活跃前台必须恢复锁屏")

        for nonRunning in [GlobalState.idle, .paused, .waiting] {
            var exitState = activeBase; exitState.engineState = nonRunning
            XCTAssertFalse(IdleTimerReducer.shouldDisableIdleTimer(exitState), "引擎进入 \(nonRunning) 必须恢复锁屏")
        }

        var emptyQueue = activeBase; emptyQueue.hasActiveTransferWork = false
        XCTAssertFalse(IdleTimerReducer.shouldDisableIdleTimer(emptyQueue), "空队列扫库不得阻止自动锁屏")
        XCTAssertFalse(IdleTimerInput.hasActiveTransferWork(view: EngineView(state: .running, pending: 0), hasOpenPicked: false))
        XCTAssertTrue(IdleTimerInput.hasActiveTransferWork(view: EngineView(state: .running, pending: 1), hasOpenPicked: false))
        XCTAssertTrue(IdleTimerInput.hasActiveTransferWork(view: EngineView(state: .running, pending: 0), hasOpenPicked: true))

        // 方案 B：电池自动轮次不常亮；插电或显式动作常亮；低电量即使插电+显式动作也统一优先退回 false
        var policyB = activeBase; policyB.policy = .pluggedInOrExplicitUserTransferOnly
        XCTAssertFalse(IdleTimerReducer.shouldDisableIdleTimer(policyB))
        var policyBPlugged = policyB; policyBPlugged.isPluggedIn = true
        XCTAssertTrue(IdleTimerReducer.shouldDisableIdleTimer(policyBPlugged))
        var policyBExplicit = policyB; policyBExplicit.initiatedByExplicitUserAction = true
        XCTAssertTrue(IdleTimerReducer.shouldDisableIdleTimer(policyBExplicit))
        var policyBLowPower = policyBPlugged; policyBLowPower.initiatedByExplicitUserAction = true; policyBLowPower.isLowPowerMode = true
        XCTAssertFalse(IdleTimerReducer.shouldDisableIdleTimer(policyBLowPower), "方案 B 插电+显式动作下低电量模式也必须恢复锁屏")
    }

    /// TC-CORE-020 / INV-2477-3：发送段封顶 920 且桌面卡死 active 不虚涨；最后一条手选失败无回执绝不展示 100% 成功。
    func testProgressTrackerCapsSendAt920AndNeverShows100PercentOnLastPickedFailure() {
        let tracker = ContinuedBackupProgressTracker(initialTotalItems: 1, titleThrottleInterval: 0)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        // 本地准备段封顶 150
        let prep = tracker.update(
            snapshot: ContinuedBackupSnapshot(
                completedItems: 0,
                totalItems: 1,
                fetching: FetchingItem(mediaId: "local-1", fileName: "VID_SECRET.MOV", fromICloud: false, fraction: 1.0)
            ),
            now: t0
        )
        XCTAssertEqual(prep.completedUnitCount, 150)
        XCTAssertEqual(prep.display.substage, .preparing)
        let prepCopy = ContinuedBackupCopy.defaultFormat(prep.display)
        XCTAssertFalse(prepCopy.title.contains("VID_SECRET"))
        XCTAssertFalse(prepCopy.subtitle.contains("VID_SECRET"))

        // 本地发送 100% 字节：封顶 920 并进入等待电脑确认子阶段，重复观测（模拟桌面一直回 active）绝不虚涨
        let sentFull1 = tracker.update(
            snapshot: ContinuedBackupSnapshot(
                completedItems: 0,
                totalItems: 1,
                current: CurrentItem(orderId: 1, fileName: "VID_SECRET.MOV", bytesSent: 100_000_000, totalBytes: 100_000_000)
            ),
            now: t0.addingTimeInterval(2)
        )
        XCTAssertEqual(sentFull1.completedUnitCount, 920)
        XCTAssertEqual(sentFull1.display.percent, 92)
        XCTAssertEqual(sentFull1.display.substage, .verifyingOnDesktop)
        let sentFull2 = tracker.update(
            snapshot: ContinuedBackupSnapshot(
                completedItems: 0,
                totalItems: 1,
                current: CurrentItem(orderId: 1, fileName: "VID_SECRET.MOV", bytesSent: 100_000_000, totalBytes: 100_000_000)
            ),
            now: t0.addingTimeInterval(120)
        )
        XCTAssertEqual(sentFull2.completedUnitCount, 920, "桌面一直回 active 且未收持久回执时不得按时间虚涨")

        // 仅在账本确认（completedItems 增 1）后推进至 1000
        let confirmed = tracker.update(
            snapshot: ContinuedBackupSnapshot(completedItems: 1, totalItems: 1),
            now: t0.addingTimeInterval(125)
        )
        XCTAssertEqual(confirmed.completedUnitCount, 1_000)
        XCTAssertEqual(confirmed.display.percent, 100)

        // 反证：2 项手选，第 1 项成功、最后一条失败无回执（settled == 2 但 confirmedCount == 1）→ 绝不展示 100% 成功
        let lastFailedPicked = PickedBatchSummary(total: 2, delivered: 1, alreadyThere: 0, failed: 1, interrupted: false)
        XCTAssertEqual(lastFailedPicked.settled, 2)
        XCTAssertEqual(lastFailedPicked.confirmedCount, 1)
        let snap = ContinuedBackupSnapshot.from(
            view: EngineView(state: .idle, pending: 0, doneThisRound: 0),
            picked: lastFailedPicked,
            includeSettledPicked: true,
            scope: .pickedOnly
        )
        XCTAssertEqual(snap.completedItems, 1, "completedItems 仅计持久确认数，不得把 failed 计入")
        XCTAssertEqual(snap.failedItems, 1)
        XCTAssertEqual(snap.totalItems, 2)

        let pickedTracker = ContinuedBackupProgressTracker(initialTotalItems: 2, initialSessionHadPicked: true, workScope: .pickedOnly)
        let failedEnd = pickedTracker.update(snapshot: snap, now: t0)
        XCTAssertEqual(failedEnd.completedUnitCount, 1_000)
        XCTAssertEqual(failedEnd.totalUnitCount, 2_000)
        XCTAssertLessThan(failedEnd.display.percent, 100, "最后一条手选失败无回执时绝不得展示 100% 成功")

        let narrowed = pickedTracker.narrowToPickedOnly(picked: lastFailedPicked, now: t0)
        XCTAssertEqual(narrowed.completedUnitCount, 1_000)
        XCTAssertLessThan(narrowed.display.percent, 100)

        // 单条手选直接失败：0% 而非 100%
        let singleFailed = PickedBatchSummary(total: 1, delivered: 0, alreadyThere: 0, failed: 1, interrupted: false)
        let singleSnap = ContinuedBackupSnapshot.from(
            view: EngineView(state: .idle),
            picked: singleFailed,
            includeSettledPicked: true,
            scope: .pickedOnly
        )
        XCTAssertEqual(singleSnap.completedItems, 0)
        XCTAssertEqual(singleSnap.totalItems, 1)
        let singleTracker = ContinuedBackupProgressTracker(initialTotalItems: 1, initialSessionHadPicked: true, workScope: .pickedOnly)
        XCTAssertEqual(singleTracker.update(snapshot: singleSnap, now: t0).display.percent, 0)
        XCTAssertEqual(
            ContinuedBackupPolicy.outcome(for: EngineView(state: .idle), trackedPicked: singleFailed, baselinePickedFailed: 0),
            .failed(nil)
        )
    }

    /// 方案 1 首页「后台继续」轻条纯投影：严格校验 iOS 26+ 门禁、三大阈值精确边界、显式开传抑制、已生效态与拒授态。
    func testContinuedBackupBannerProjectionThresholdsAndStates() {
        let baseAuto = ContinuedBackupBannerInput(
            isSupportedOS: true,
            isPaired: true,
            canWrite: true,
            engineState: .running,
            hasActiveTransferWork: true,
            initiatedByExplicitUserAction: false,
            hasContinuedTaskQuota: false,
            systemRefusedThisRound: false,
            remainingItems: 49,
            currentFileBytes: 50 * 1024 * 1024 - 1,
            estimatedRemainingSeconds: 20.0
        )
        // 刚好低于全部三个阈值：不显示
        XCTAssertEqual(ContinuedBackupBannerProjection.evaluate(baseAuto), .hidden)

        // 1. 剩余 >= 50 项触发
        var byCount = baseAuto; byCount.remainingItems = 50
        XCTAssertEqual(ContinuedBackupBannerProjection.evaluate(byCount), .prompt)

        // 2. 当前单文件 >= 50 MiB (50 * 1024 * 1024) 触发
        var byFileSize = baseAuto; byFileSize.currentFileBytes = 50 * 1024 * 1024
        XCTAssertEqual(ContinuedBackupBannerProjection.evaluate(byFileSize), .prompt)

        // 3. 实测预计剩余 > 20 秒触发
        var byEta = baseAuto; byEta.estimatedRemainingSeconds = 20.1
        XCTAssertEqual(ContinuedBackupBannerProjection.evaluate(byEta), .prompt)

        // 4. iOS < 26 一律不显示（即使达标或已授权）
        var oldOS = byCount; oldOS.isSupportedOS = false
        XCTAssertEqual(ContinuedBackupBannerProjection.evaluate(oldOS), .hidden)
        oldOS.hasContinuedTaskQuota = true
        XCTAssertEqual(ContinuedBackupBannerProjection.evaluate(oldOS), .hidden)

        // 5. 显式用户动作发起的轮次：未拿到配额前不弹引导按钮；拿到配额立即显示安静已生效态
        var explicit = byCount; explicit.initiatedByExplicitUserAction = true
        XCTAssertEqual(ContinuedBackupBannerProjection.evaluate(explicit), .hidden)
        explicit.hasContinuedTaskQuota = true
        XCTAssertEqual(ContinuedBackupBannerProjection.evaluate(explicit), .granted)

        // 6. 自动轮次点击 CTA 拿到系统配额后立即收成安静已生效态（即使剩余项已降到阈值以下）
        var autoGranted = baseAuto; autoGranted.hasContinuedTaskQuota = true
        XCTAssertEqual(ContinuedBackupBannerProjection.evaluate(autoGranted), .granted)

        // 7. 系统拒授后原地温和提示保持当前页面
        var refused = byCount; refused.systemRefusedThisRound = true
        XCTAssertEqual(ContinuedBackupBannerProjection.evaluate(refused), .refused)
        // 若后续重试拿到配额，已生效态优先覆盖拒授态
        refused.hasContinuedTaskQuota = true
        XCTAssertEqual(ContinuedBackupBannerProjection.evaluate(refused), .granted)

        // 8. 非运行态、空队列、未配对或只读态一律隐藏
        for nonRunning in [GlobalState.idle, .paused, .waiting] {
            var s = byCount; s.engineState = nonRunning
            XCTAssertEqual(ContinuedBackupBannerProjection.evaluate(s), .hidden)
        }
        var emptyWork = byCount; emptyWork.hasActiveTransferWork = false
        XCTAssertEqual(ContinuedBackupBannerProjection.evaluate(emptyWork), .hidden)
        var unpaired = byCount; unpaired.isPaired = false
        XCTAssertEqual(ContinuedBackupBannerProjection.evaluate(unpaired), .hidden)
        var readOnly = byCount; readOnly.canWrite = false
        XCTAssertEqual(ContinuedBackupBannerProjection.evaluate(readOnly), .hidden)
    }

    /// 方案 1 本轮实测速率估算器：无样本不误触，单文件字节速率与整轮项速率均可准确算出 ETA 并在换轮/结束时清零。
    func testRoundTransferRateTrackerMeasuresByteAndItemEtaDeterministically() {
        var tracker = RoundTransferRateTracker()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        // 初始无实测增量 -> nil
        let v0 = EngineView(
            state: .running,
            pending: 10,
            doneThisRound: 0,
            current: CurrentItem(orderId: 1, fileName: "clip.mov", bytesSent: 0, totalBytes: 30_000_000)
        )
        XCTAssertNil(tracker.update(cycleGeneration: 1, view: v0, now: t0))

        // 2 秒发出 2 MB -> 速率 1 MB/s，剩余 28 MB -> ETA 28s (> 20s)
        let v1 = EngineView(
            state: .running,
            pending: 10,
            doneThisRound: 0,
            current: CurrentItem(orderId: 1, fileName: "clip.mov", bytesSent: 2_000_000, totalBytes: 30_000_000)
        )
        let eta1 = tracker.update(cycleGeneration: 1, view: v1, now: t0.addingTimeInterval(2.0))
        XCTAssertEqual(eta1 ?? -1, 28.0, accuracy: 0.01)

        // 切到小图整轮速率：5 秒完成 2 张（0.4 张/秒），剩余 12 张 -> ETA 30s
        let v2 = EngineView(
            state: .running,
            pending: 12,
            doneThisRound: 2,
            current: CurrentItem(orderId: 2, fileName: "photo.heic", bytesSent: 0, totalBytes: 1_000_000)
        )
        let eta2 = tracker.update(cycleGeneration: 1, view: v2, now: t0.addingTimeInterval(5.0))
        XCTAssertEqual(eta2 ?? -1, 30.0, accuracy: 0.01)

        // 结束进入 .idle 自动清零，新轮次重算
        XCTAssertNil(tracker.update(cycleGeneration: 1, view: EngineView(state: .idle), now: t0.addingTimeInterval(6.0)))
        XCTAssertNil(tracker.update(cycleGeneration: 2, view: v0, now: t0.addingTimeInterval(7.0)))
    }

    /// #2554：首页「后台继续」轻条 3 秒持续防抖 + 本轮单调锁稳（纯注入时钟、零 sleep）：
    /// - 短于 3 秒的自动纯哈希脉冲或中断脉冲绝不弹 `.prompt`；
    /// - 持续活跃满 3 秒且达标后弹出 `.prompt`，跨过 50 张 / 50 MiB / 20 秒 ETA 边界仍锁稳不闪灭；
    /// - 同轮仅允许单向升级（`.prompt` -> `.refused` / `.granted`），离开 `.running` 后重置。
    func testContinuedBackupBannerTrackerDebouncesAndLatchesPerRound() {
        var tracker = ContinuedBackupBannerTracker()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        let autoHeavy = ContinuedBackupBannerInput(
            isSupportedOS: true,
            isPaired: true,
            canWrite: true,
            engineState: .running,
            hasActiveTransferWork: true,
            initiatedByExplicitUserAction: false,
            hasContinuedTaskQuota: false,
            systemRefusedThisRound: false,
            remainingItems: 500,
            currentFileBytes: 60 * 1024 * 1024,
            estimatedRemainingSeconds: 45.0
        )

        // 1. 0.0s ~ 2.9s 持续防抖期内始终保持 .hidden（过滤 500 张秒过哈希去重脉冲）
        XCTAssertEqual(tracker.evaluate(autoHeavy, cycleGeneration: 1, now: t0), .hidden)
        XCTAssertEqual(tracker.evaluate(autoHeavy, cycleGeneration: 1, now: t0.addingTimeInterval(1.5)), .hidden)
        XCTAssertEqual(tracker.evaluate(autoHeavy, cycleGeneration: 1, now: t0.addingTimeInterval(2.99)), .hidden)

        // 中途若活跃工作归零，防抖计时重置
        var noWork = autoHeavy; noWork.hasActiveTransferWork = false
        XCTAssertEqual(tracker.evaluate(noWork, cycleGeneration: 1, now: t0.addingTimeInterval(3.0)), .hidden)
        XCTAssertEqual(tracker.evaluate(autoHeavy, cycleGeneration: 1, now: t0.addingTimeInterval(4.0)), .hidden)
        XCTAssertEqual(tracker.evaluate(autoHeavy, cycleGeneration: 1, now: t0.addingTimeInterval(6.9)), .hidden)

        // 2. 连续活跃传输满 3.0s（4.0s -> 7.0s）后发出 .prompt
        XCTAssertEqual(tracker.evaluate(autoHeavy, cycleGeneration: 1, now: t0.addingTimeInterval(7.0)), .prompt)

        // 3. 锁稳：剩余项降到 49（<50）、当前文件降到 1 MiB（<50 MiB）、ETA 降到 10s（<=20s）仍稳在 .prompt 不闪灭
        let belowAllThresholds = ContinuedBackupBannerInput(
            isSupportedOS: true,
            isPaired: true,
            canWrite: true,
            engineState: .running,
            hasActiveTransferWork: true,
            initiatedByExplicitUserAction: false,
            hasContinuedTaskQuota: false,
            systemRefusedThisRound: false,
            remainingItems: 49,
            currentFileBytes: 1 * 1024 * 1024,
            estimatedRemainingSeconds: 10.0
        )
        XCTAssertEqual(tracker.evaluate(belowAllThresholds, cycleGeneration: 1, now: t0.addingTimeInterval(8.0)), .prompt)

        // 4. 同轮单向升级：.prompt -> .refused -> .granted，绝不倒退
        var refused = belowAllThresholds; refused.systemRefusedThisRound = true
        XCTAssertEqual(tracker.evaluate(refused, cycleGeneration: 1, now: t0.addingTimeInterval(9.0)), .refused)
        XCTAssertEqual(tracker.evaluate(belowAllThresholds, cycleGeneration: 1, now: t0.addingTimeInterval(10.0)), .refused)

        var granted = belowAllThresholds; granted.hasContinuedTaskQuota = true
        XCTAssertEqual(tracker.evaluate(granted, cycleGeneration: 1, now: t0.addingTimeInterval(11.0)), .granted)
        XCTAssertEqual(tracker.evaluate(autoHeavy, cycleGeneration: 1, now: t0.addingTimeInterval(12.0)), .granted)

        // 5. 离开 .running（.idle / .paused / .waiting / 只读 / 未配对）立刻重置
        var idle = autoHeavy; idle.engineState = .idle
        XCTAssertEqual(tracker.evaluate(idle, cycleGeneration: 1, now: t0.addingTimeInterval(13.0)), .hidden)

        // 新一轮重新走 3 秒防抖
        XCTAssertEqual(tracker.evaluate(autoHeavy, cycleGeneration: 2, now: t0.addingTimeInterval(14.0)), .hidden)
        XCTAssertEqual(tracker.evaluate(autoHeavy, cycleGeneration: 2, now: t0.addingTimeInterval(17.0)), .prompt)

        var paused = autoHeavy; paused.engineState = .paused
        XCTAssertEqual(tracker.evaluate(paused, cycleGeneration: 2, now: t0.addingTimeInterval(18.0)), .hidden)
        var waiting = autoHeavy; waiting.engineState = .waiting
        XCTAssertEqual(tracker.evaluate(autoHeavy, cycleGeneration: 3, now: t0.addingTimeInterval(19.0)), .hidden)
        XCTAssertEqual(tracker.evaluate(autoHeavy, cycleGeneration: 3, now: t0.addingTimeInterval(22.0)), .prompt)
        XCTAssertEqual(tracker.evaluate(waiting, cycleGeneration: 3, now: t0.addingTimeInterval(23.0)), .hidden)
    }
}

extension BackgroundSchedulingTests {
    func testCooldownWakeMergesWithEarlierProbesConstraintsAndRestoresPlan() {
        let dir = TempDir()
        let submitter = RecordingSubmitter()
        let s = PlannedWakeScheduler(directory: dir.url, submitter: submitter, logger: NoopLogger(), now: { self.t0 })
        s.scheduleUnreachableProbes()
        let deadline = Int64(t0.timeIntervalSince1970 * 1000) + 5000
        s.setCooldownWake(deadline)
        XCTAssertEqual(submitter.last?.earliestBeginDate, t0.addingTimeInterval(5))
        let restored = PlannedWakeScheduler(directory: dir.url, submitter: submitter, logger: NoopLogger(), now: { self.t0 })
        XCTAssertEqual(restored.plan.cooldownAtMs, deadline)
        restored.scheduleWhenConditionsMet(.battery)
        XCTAssertEqual(submitter.last?.reason, .constraintsMet)
        restored.didRun(.constraintsMet)
        XCTAssertEqual(submitter.last?.earliestBeginDate, t0.addingTimeInterval(5))
        restored.setCooldownWake(deadline + 600000)
        XCTAssertEqual(submitter.last?.reason, .unreachableProbe)
        restored.setCooldownWake(nil)
        XCTAssertEqual(restored.plan.probeRung, 0)
        XCTAssertEqual(submitter.last?.earliestBeginDate, t0.addingTimeInterval(600))
    }
}
