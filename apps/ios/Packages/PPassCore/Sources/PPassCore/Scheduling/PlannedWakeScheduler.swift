// 引擎 [WakeScheduler] 的 iOS 实现：合并唤醒到 [BackgroundWakePlan] 落盘，再由 [BackgroundTaskSubmitter] 提交。
import Foundation

/// 后台任务提交抽象（生产由 PPassBackgroundTasks 实现，测试用假实现）。
public protocol BackgroundTaskSubmitter: Sendable {
    /// 挂一条请求（同 identifier 的旧请求被替换）。系统拒绝时抛（模拟器 / 没开「后台 App 刷新」/ identifier 没登记）。
    func submit(_ spec: BackgroundTaskRequestSpec) throws
    /// 短任务（BGAppRefreshTask）：同 identifier 再提交即替换。
    func submitShort(earliestBeginDate: Date) throws
    /// 取消指定 identifier 的已挂起请求（例如积压清零后撤销夜间长任务）。
    func cancel(identifier: String)
    func cancelAll()
}

public final class PlannedWakeScheduler: WakeScheduler, @unchecked Sendable {
    public static let fileName = "background-wakes.json"
    private let url: URL
    private let submitter: BackgroundTaskSubmitter
    private let logger: CoreLogger
    private let now: @Sendable () -> Date
    private let isPaired: @Sendable () -> Bool
    private let allowsScheduling: @Sendable () -> Bool
    private let lock = NSLock()

    /// [isPaired] 或 [allowsScheduling] 为 false 时不向系统提交任何后台任务，同时保留磁盘唤醒计划以便解锁/宽限后无缝恢复。
    public init(directory: URL, submitter: BackgroundTaskSubmitter, logger: CoreLogger, now: @escaping @Sendable () -> Date = { Date() },
                isPaired: @escaping @Sendable () -> Bool = { true },
                allowsScheduling: @escaping @Sendable () -> Bool = { true }) {
        url = directory.appendingPathComponent(Self.fileName)
        self.submitter = submitter
        self.logger = logger
        self.now = now
        self.isPaired = isPaired
        self.allowsScheduling = allowsScheduling
    }

    public var plan: BackgroundWakePlan {
        lock.lock(); defer { lock.unlock() }
        return JSONFile.read(BackgroundWakePlan.self, url, logger: logger) ?? BackgroundWakePlan()
    }

    /// 改计划 → 落盘 → 重新挂请求。提交失败不抛（尽力而为），但说实话：记日志。
    private func update(_ change: (inout BackgroundWakePlan) -> Void) {
        lock.lock()
        var p = JSONFile.read(BackgroundWakePlan.self, url, logger: logger) ?? BackgroundWakePlan()
        change(&p)
        do { try JSONFile.write(p, url) } catch { logger.log("background wakes: write failed (\(error))") }
        lock.unlock()
        resubmit(p)
    }

    private func resubmit(_ p: BackgroundWakePlan) {
        guard isPaired(), allowsScheduling() else {
            logger.log("background wakes: suppressed (paired=\(isPaired()), schedulingAllowed=\(allowsScheduling()))")
            return
        }
        let at = now()
        let spec = BackgroundWakePlanner.next(p, now: at)
        do {
            try submitter.submit(spec)
            logger.log("background wakes: submitted \(spec.reason.rawValue) earliest=\(spec.earliestBeginDate.map { "\($0.timeIntervalSince1970)" } ?? "now") power=\(spec.requiresExternalPower)")
        } catch {
            logger.log("background wakes: submit refused (\(error)); only foreground catch-up will run")
        }
        resubmitNightly(p, at: at)
    }

    private func resubmitNightly(_ p: BackgroundWakePlan, at: Date) {
        guard isPaired(), allowsScheduling() else {
            logger.log("background wakes: nightly suppressed (paired=\(isPaired()), schedulingAllowed=\(allowsScheduling()))")
            return
        }
        guard let spec = BackgroundWakePlanner.nightlySpec(p, now: at) else {
            return
        }
        do {
            try submitter.submit(spec)
            logger.log("background wakes: submitted nightly earliest=\(spec.earliestBeginDate.map { "\($0.timeIntervalSince1970)" } ?? "now") power=\(spec.requiresExternalPower)")
        } catch {
            logger.log("background wakes: nightly submit refused (\(error))")
        }
    }

    /// 进程启动 / 回前台 / 每轮后台任务结束时调：按当前计划把请求挂上（保证至少挂着周期兜底）。
    public func ensureScheduled() {
        resubmit(plan)
    }

    /// 确保挂着一条短任务请求（earliestBeginDate = `shortTaskEarliest` 之后）。启动、回前台、进后台、被叫醒时都调；未配对或只读门禁时不挂。
    public func ensureShortScheduled() {
        guard isPaired(), allowsScheduling() else {
            logger.log("short task: suppressed (paired=\(isPaired()), schedulingAllowed=\(allowsScheduling()))")
            return
        }
        do { try submitter.submitShort(earliestBeginDate: now().addingTimeInterval(BackgroundWakePlanner.shortTaskEarliest)) } catch {
            logger.log("short task: submit failed: \(error)")
        }
    }

    /// 取消系统待执行的后台任务请求，但保留磁盘唤醒计划，供试用到期开启宽限或买断解锁后原样恢复。
    public func cancelPendingRequests() {
        submitter.cancelAll()
    }

    /// 系统按 [reason] 叫醒、这一轮跑完之后调：计划往前走一步并重新挂。
    public func didRun(_ reason: TriggerReason) {
        let at = now()
        update { $0 = BackgroundWakePlanner.afterRun($0, ran: reason, now: at) }
    }

    /// 断开配对时撤掉全部计划唤醒。
    public func stop() {
        lock.lock()
        try? FileManager.default.removeItem(at: url)
        lock.unlock()
        submitter.cancelAll()
    }

    // MARK: WakeScheduler

    public func scheduleUnreachableProbes() {
        let at = now().timeIntervalSince1970
        update { p in
            // 梯子没走完时不重排。
            if p.probeRung == nil {
                p.probeRung = 0
                p.probeAnchor = at
            }
        }
    }

    public func cancelUnreachableProbes() {
        update { $0.probeRung = nil; $0.probeAnchor = nil }
    }

    public func scheduleWhenConditionsMet(_ reason: WaitReason) {
        guard reason == .wifi || reason == .battery else { return }
        update { $0.constraint = reason.rawValue }
    }

    public func setCooldownWake(_ atMs: Int64?) {
        guard plan.cooldownAtMs != atMs else { return }
        update { $0.cooldownAtMs = atMs }
    }

    public func setBacklog(_ hasBacklog: Bool) {
        lock.lock()
        var p = JSONFile.read(BackgroundWakePlan.self, url, logger: logger) ?? BackgroundWakePlan()
        if p.hasBacklog == hasBacklog {
            lock.unlock()
            return
        }
        p.hasBacklog = hasBacklog
        do { try JSONFile.write(p, url) } catch { logger.log("background wakes: write failed (\(error))") }
        lock.unlock()
        if hasBacklog {
            resubmitNightly(p, at: now())
        } else {
            submitter.cancel(identifier: BackgroundWakePlanner.nightlyIdentifier)
            logger.log("background wakes: backlog cleared; cancelled nightly")
        }
    }
}
