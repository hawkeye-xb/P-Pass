// iOS 执行租约：合并前台、收尾时间（beginBackgroundTask）、长后台任务（BGProcessingTask）、夜间插电长任务、
// 短任务（BGAppRefreshTask）与 iOS 26+ 持续后台任务（BGContinuedProcessingTask）。
// 任一窗口开着即持有租约；窗口全部关闭时停循环并按需挂起传输。
import Foundation

public final class ExecutionWindow: ExecutionLease, @unchecked Sendable {
    private let lock = NSLock()
    private var appActive = false
    private var finishingTime = false
    private var backgroundTask = false
    private var nightlyTask = false
    private var shortTask = false
    private var continuedTask = false
    private var acquired = false
    private var lastStatus = LoopStatus()
    private var onLease: (@Sendable (Bool) -> Void)?

    public init() {}

    /// 租约持有状态变化回调（接线时设一次；在锁外调用）。
    public func observeLease(_ onChange: @escaping @Sendable (Bool) -> Void) {
        lock.lock(); defer { lock.unlock() }
        onLease = onChange
    }

    private func open() -> Bool { appActive || finishingTime || backgroundTask || nightlyTask || shortTask || continuedTask }

    /// App 的 scenePhase 变化（.active = true；.background / .inactive = false）。
    public func setAppActive(_ active: Bool) {
        lock.lock(); defer { lock.unlock() }
        appActive = active
    }

    /// App 是否处于前台 active，用于限制相册变化仅在前台触发补扫。
    public var isAppActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return appActive
    }

    /// `UIApplication.beginBackgroundTask` 给的收尾时间开始 / 结束。
    public func setFinishingTime(_ open: Bool) {
        lock.lock(); defer { lock.unlock() }
        finishingTime = open
    }

    /// 系统给的白天 BGProcessingTask 窗口开始 / 结束。
    public func setBackgroundTask(_ open: Bool) {
        lock.lock(); defer { lock.unlock() }
        backgroundTask = open
    }

    /// 系统给的夜间插电 BGProcessingTask（nightly）窗口开始 / 结束。
    public func setNightlyTask(_ open: Bool) {
        lock.lock(); defer { lock.unlock() }
        nightlyTask = open
    }

    /// 系统给的 BGAppRefreshTask 窗口（短任务）开始 / 结束。
    public func setShortTask(_ open: Bool) {
        lock.lock(); defer { lock.unlock() }
        shortTask = open
    }

    /// iOS 26+ 持续后台任务（BGContinuedProcessingTask）窗口开始 / 结束。
    public func setContinuedTask(_ open: Bool) {
        lock.lock(); defer { lock.unlock() }
        continuedTask = open
    }

    /// 是否正持有 iOS 26+ 持续后台任务窗口。
    public var hasContinuedTask: Bool {
        lock.lock(); defer { lock.unlock() }
        return continuedTask
    }

    /// 仅在前台或持有持续后台任务窗口时允许非前台手选传输；
    /// 普通 30 秒收尾宽限期（finishingTime）与纯后台静默唤醒（backgroundTask / nightlyTask / shortTask）恒为 false。
    public var allowsPickedInBackground: Bool {
        lock.lock(); defer { lock.unlock() }
        return appActive || continuedTask
    }

    /// 除短任务外还开着哪些窗口（只给日志用，如 `[finishing]`）。
    public var openSourcesExceptShort: [String] {
        lock.lock(); defer { lock.unlock() }
        return [
            appActive ? "foreground" : nil,
            finishingTime ? "finishing" : nil,
            backgroundTask ? "long" : nil,
            nightlyTask ? "nightly" : nil,
            continuedTask ? "continued" : nil,
        ].compactMap { $0 }
    }

    /// 只有短任务窗口开着、其他窗口都没开：引擎不处理视频。
    public var photosOnly: Bool {
        lock.lock(); defer { lock.unlock() }
        return shortTask && !(appActive || finishingTime || backgroundTask || nightlyTask || continuedTask)
    }

    /// 是否有任何执行时间（[ExecutionLease.hasExecutionTime]：引擎收到到期信号时重读）。
    public var hasExecutionTime: Bool {
        lock.lock(); defer { lock.unlock() }
        return open()
    }

    /// 这一轮是否持有租约（循环在跑）。
    public var isAcquired: Bool {
        lock.lock(); defer { lock.unlock() }
        return acquired
    }

    public var status: LoopStatus {
        lock.lock(); defer { lock.unlock() }
        return lastStatus
    }

    public func acquire() async -> Bool { acquireNow() }

    private func acquireNow() -> Bool {
        lock.lock()
        acquired = open()
        let held = acquired, notify = onLease
        lock.unlock()
        notify?(held)
        return held
    }

    public func isHeld() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return acquired && open()
    }

    public func renew() {}

    public func update(_ status: LoopStatus) {
        lock.lock(); defer { lock.unlock() }
        lastStatus = status
    }

    public func release() {
        lock.lock()
        acquired = false
        let notify = onLease
        lock.unlock()
        notify?(false)
    }
}

/// 一次后台任务（BGProcessingTask）怎么跑。薄层在 launch handler 里调 [run]，在 expirationHandler 里调 [expire]。
public enum BackgroundRun {
    /// 打开执行窗口 → 用请求里记的原因叫醒引擎 → 等这一轮跑完 → 关窗口 → 计划往前走并重新挂。返回给系统的 success。
    public static func run(engine: FlowEngine, window: ExecutionWindow, scheduler: PlannedWakeScheduler, reason: TriggerReason) async -> Bool {
        window.setBackgroundTask(true)
        await engine.trigger(reason)
        await engine.awaitIdle()
        window.setBackgroundTask(false)
        scheduler.didRun(reason)
        let view = await engine.view
        // 「成功」= 这一轮没被系统打断：跑完了、或者在等一个我们自己判定的条件（都不需要系统立刻重试）。
        return view.waitReason != .executionBlocked
    }

    /// 短任务跑法：开短任务窗口并触发增量发现（不做全量对账以控制 20 秒预算），到达预算或引擎空闲即先退出并返回 true。
    public static func runShort(
        engine: FlowEngine, window: ExecutionWindow, logger: CoreLogger = NoopLogger(),
        budget: TimeInterval = 20, reason: TriggerReason = .mediaChange
    ) async -> Bool {
        let started = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(started) * 1000) }
        logger.log("short task: woken (budget \(Int(budget))s, others=\(window.openSourcesExceptShort))")
        window.setShortTask(true)
        let budgetReached = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let once = ResumeOnce(cont)
            let timer = Task {
                do { try await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000)) } catch { return }
                logger.log("short task: budget reached; finishing")
                await expireShort(engine: engine, window: window)
                once.resume(true)
            }
            Task {
                await engine.trigger(reason)
                await engine.awaitIdle()
                timer.cancel()
                once.resume(false)
            }
        }
        window.setShortTask(false)
        logger.log("short task: finished (finish=\(budgetReached ? "budget" : "done") elapsedMs=\(ms()))")
        return true
    }

    /// 夜间插电长任务跑法：独立窗口位 `nightlyTask`，即使与白天长任务临近/并发唤醒也不互相误关；
    /// 单写者 `actor FlowEngine` 保证轮次串行执行、不双写账本或双开传输会话。
    public static func runNightly(engine: FlowEngine, window: ExecutionWindow, scheduler: PlannedWakeScheduler) async -> Bool {
        window.setNightlyTask(true)
        await engine.trigger(.periodic)
        await engine.awaitIdle()
        window.setNightlyTask(false)
        scheduler.didRun(.periodic)
        let view = await engine.view
        return view.waitReason != .executionBlocked
    }

    /// 长任务到期：只关长任务自己并通知引擎；仅在所有窗口均已关闭时引擎才停（不在通知前预判以免竞态）。
    public static func expire(engine: FlowEngine, window: ExecutionWindow) async {
        window.setBackgroundTask(false)
        await engine.onLeaseExpired()
    }

    /// 夜间插电长任务到期：只关夜间长任务自己并通知引擎；其他窗口仍开着时本轮不停。
    public static func expireNightly(engine: FlowEngine, window: ExecutionWindow) async {
        window.setNightlyTask(false)
        await engine.onLeaseExpired()
    }

    /// 短任务（BGAppRefreshTask）到期 / 20 秒到点：规则同 [expire]，只关短任务自己。
    public static func expireShort(engine: FlowEngine, window: ExecutionWindow) async {
        window.setShortTask(false)
        await engine.onLeaseExpired()
    }

    /// 宽限期（beginBackgroundTask）到期：规则同 [expire]，只关宽限期自己。
    public static func expireFinishingTime(engine: FlowEngine, window: ExecutionWindow) async {
        window.setFinishingTime(false)
        await engine.onLeaseExpired()
    }

    /// iOS 26+ 持续后台任务（BGContinuedProcessingTask）到期或用户在灵动岛/锁屏点停止：
    /// 严禁调用 `engine.pause()`（避免把系统回收或单次停止误写为永久暂停，阻断后续夜间后台备份）；
    /// 只关 `continuedTask` 窗口位 → `engine.onLeaseExpired()` → 传输端口在独立非取消 Task 发 `flow.suspend`
    /// → 收口 `WAITING(EXECUTION_BLOCKED)` 交棒给后续 `BGProcessingTask`（含 `nightly`）。
    public static func expireContinued(engine: FlowEngine, window: ExecutionWindow) async {
        window.setContinuedTask(false)
        await engine.onLeaseExpired()
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Bool, Never>?

    init(_ cont: CheckedContinuation<Bool, Never>) { self.cont = cont }

    func resume(_ value: Bool) {
        lock.lock()
        let c = cont
        cont = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}
