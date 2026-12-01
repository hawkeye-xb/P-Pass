// BGTaskScheduler 薄层，业务判定在 PPassCore（BackgroundWakePlanner / BackgroundRun）。
// 系统接线要求：Info.plist 的 BGTaskSchedulerPermittedIdentifiers 必须包含白天长任务
// BackgroundWakePlanner.identifier（com.hawkeyexb.ppass.backup）、夜间插电长任务
// BackgroundWakePlanner.nightlyIdentifier（com.hawkeyexb.ppass.backup.nightly）与短任务
// BackgroundWakePlanner.shortTaskIdentifier（com.hawkeyexb.ppass.refresh），
// UIBackgroundModes 需含 processing 与 fetch；
// 且所有 task identifier 必须在启动完成前注册完成，否则 submit 会被系统拒绝。
#if canImport(BackgroundTasks) && canImport(UIKit)
import BackgroundTasks
import Foundation
import PPassCore

/// [BackgroundTaskSubmitter] 的 BGTaskScheduler 实现。
public struct BGTaskSubmitter: BackgroundTaskSubmitter {
    private let submitRequest: @Sendable (BGTaskRequest) throws -> Void
    private let cancelIdentifier: @Sendable (String) -> Void

    public init() {
        self.init(
            submitRequest: { try BGTaskScheduler.shared.submit($0) },
            cancelIdentifier: { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: $0) }
        )
    }

    init(
        submitRequest: @escaping @Sendable (BGTaskRequest) throws -> Void,
        cancelIdentifier: @escaping @Sendable (String) -> Void
    ) {
        self.submitRequest = submitRequest
        self.cancelIdentifier = cancelIdentifier
    }

    public func submit(_ spec: BackgroundTaskRequestSpec) throws {
        let request = BGProcessingTaskRequest(identifier: spec.identifier)
        request.earliestBeginDate = spec.earliestBeginDate
        request.requiresNetworkConnectivity = spec.requiresNetworkConnectivity
        request.requiresExternalPower = spec.requiresExternalPower
        try submitRequest(request)
    }

    public func submitShort(earliestBeginDate: Date) throws {
        let request = BGAppRefreshTaskRequest(identifier: BackgroundWakePlanner.shortTaskIdentifier)
        request.earliestBeginDate = earliestBeginDate
        try submitRequest(request)
    }

    public func cancel(identifier: String) {
        cancelIdentifier(identifier)
    }

    public func cancelAll() {
        for identifier in BackgroundWakePlanner.allIdentifiers {
            cancelIdentifier(identifier)
        }
    }
}

/// 后台任务被叫醒时要用到的那一套（引擎、执行窗口、唤醒计划）。App 起不来时没有。
public struct BackgroundTarget: Sendable {
    public let engine: FlowEngine
    public let window: ExecutionWindow
    public let scheduler: PlannedWakeScheduler
    public let afterRun: @Sendable () async -> Void

    public init(engine: FlowEngine, window: ExecutionWindow, scheduler: PlannedWakeScheduler, afterRun: @escaping @Sendable () async -> Void = {}) {
        self.engine = engine
        self.window = window
        self.scheduler = scheduler
        self.afterRun = afterRun
    }
}

public enum PPassBackgroundTasks {
    /// 注册后台任务的 launch handler。返回 false = 系统不接受（identifier 没写进 Info.plist）。
    /// 注册不依赖 App 起没起来：系统按 identifier 拉起进程而 handler 没注册会直接崩。[target] 在被叫醒时才取——
    /// 开机后还没解锁过（读不到钥匙串里的身份）或起不来时为 nil，这一次直接交还系统（失败），短任务照常挂下一次。
    /// 被叫醒时的触发原因按 `BackgroundWakePlanner.next(target.scheduler.plan, now:).reason` 取。
    @discardableResult
    public static func register(logger: CoreLogger, target: @escaping @Sendable () -> BackgroundTarget?) -> Bool {
        register(
            registerHandler: { id, handler in
                BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil, launchHandler: handler)
            },
            logger: logger,
            target: target
        )
    }

    @discardableResult
    static func register(
        registerHandler: (String, @escaping (BGTask) -> Void) -> Bool,
        logger: CoreLogger,
        target: @escaping @Sendable () -> BackgroundTarget?
    ) -> Bool {
        let shortOK = registerShortTask(registerHandler: registerHandler, logger: logger, target: target)
        let longOK = registerLongTask(registerHandler: registerHandler, logger: logger, target: target)
        let nightlyOK = registerNightlyTask(registerHandler: registerHandler, logger: logger, target: target)
        return shortOK && longOK && nightlyOK
    }

    /// 短任务（BGAppRefreshTask）。每次被叫醒先挂下一次；已有其他窗口开着就直接完成；20 秒自收尾；`setTaskCompleted` 必调一次。
    private static func registerShortTask(
        registerHandler: (String, @escaping (BGTask) -> Void) -> Bool,
        logger: CoreLogger,
        target: @escaping @Sendable () -> BackgroundTarget?
    ) -> Bool {
        registerHandler(BackgroundWakePlanner.shortTaskIdentifier) { task in
            LaunchOriginRecorder.shared.backgroundTaskReached(identifier: BackgroundWakePlanner.shortTaskIdentifier, logger: logger)
            // 未配对不再续挂（门禁在 scheduler）；App 尚未就绪拿不到 scheduler 时先续挂，下次由 scheduler 收口。
            guard let t = target() else {
                ensureShortScheduled(logger: logger)
                logger.log("short task: app not ready (identity locked or unavailable); finishing without a run")
                task.setTaskCompleted(success: false)
                return
            }
            t.scheduler.ensureShortScheduled()
            let engine = t.engine, window = t.window, afterRun = t.afterRun
            let completed = CompletionOnce(task)
            let work = Task {
                let ok = await BackgroundRun.runShort(engine: engine, window: window, logger: logger)
                await afterRun() // 先评估再交还系统：完成之后进程随时会被挂起
                completed.complete(success: ok)
            }
            task.expirationHandler = {
                logger.log("short task: expired by the system (finish=system_expired)")
                work.cancel()
                Task {
                    await BackgroundRun.expireShort(engine: engine, window: window)
                    completed.complete(success: true)
                }
            }
        }
    }

    /// 只给「App 起不来、拿不到 scheduler」的那一次唤醒用；其余地方一律走 `PlannedWakeScheduler.ensureShortScheduled()`（带未配对门禁）。
    private static func ensureShortScheduled(logger: CoreLogger? = nil) {
        do { try BGTaskSubmitter().submitShort(earliestBeginDate: Date().addingTimeInterval(BackgroundWakePlanner.shortTaskEarliest)) } catch {
            logger?.log("short task: submit failed: \(error)")
        }
    }

    private static func registerLongTask(
        registerHandler: (String, @escaping (BGTask) -> Void) -> Bool,
        logger: CoreLogger,
        target: @escaping @Sendable () -> BackgroundTarget?
    ) -> Bool {
        registerHandler(BackgroundWakePlanner.identifier) { task in
            LaunchOriginRecorder.shared.backgroundTaskReached(identifier: BackgroundWakePlanner.identifier, logger: logger)
            guard let t = target() else {
                // 唤醒计划在存储根里，此刻读不到；短任务已挂着，App 起来后 scheduler.ensureScheduled() 会补挂长任务。
                logger.log("background task: app not ready (identity locked or unavailable); finishing without a run")
                task.setTaskCompleted(success: false)
                return
            }
            let engine = t.engine, window = t.window, scheduler = t.scheduler, afterRun = t.afterRun
            let reason = BackgroundWakePlanner.next(scheduler.plan, now: Date()).reason
            logger.log("background task launched (\(reason.rawValue))")
            let completed = CompletionOnce(task)
            let work = Task {
                let ok = await BackgroundRun.run(engine: engine, window: window, scheduler: scheduler, reason: reason)
                await afterRun() // 先评估再交还系统：完成之后进程随时会被挂起
                completed.complete(success: ok)
            }
            task.expirationHandler = {
                logger.log("background task expired")
                work.cancel()
                Task {
                    await BackgroundRun.expire(engine: engine, window: window)
                    completed.complete(success: false)
                }
            }
        }
    }

    private static func registerNightlyTask(
        registerHandler: (String, @escaping (BGTask) -> Void) -> Bool,
        logger: CoreLogger,
        target: @escaping @Sendable () -> BackgroundTarget?
    ) -> Bool {
        registerHandler(BackgroundWakePlanner.nightlyIdentifier) { task in
            LaunchOriginRecorder.shared.backgroundTaskReached(identifier: BackgroundWakePlanner.nightlyIdentifier, logger: logger)
            guard let t = target() else {
                logger.log("nightly background task: app not ready (identity locked or unavailable); finishing without a run")
                task.setTaskCompleted(success: false)
                return
            }
            let engine = t.engine, window = t.window, scheduler = t.scheduler, afterRun = t.afterRun
            logger.log("nightly background task launched")
            let completed = CompletionOnce(task)
            let work = Task {
                let ok = await BackgroundRun.runNightly(engine: engine, window: window, scheduler: scheduler)
                await afterRun()
                completed.complete(success: ok)
            }
            task.expirationHandler = {
                logger.log("nightly background task expired")
                work.cancel()
                Task {
                    await BackgroundRun.expireNightly(engine: engine, window: window)
                    scheduler.didRun(.periodic)
                    completed.complete(success: false)
                }
            }
        }
    }
}

/// `setTaskCompleted` 只能调一次（到期收尾与正常完成会竞争）。
private final class CompletionOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let task: BGTask

    init(_ task: BGTask) { self.task = task }

    func complete(success: Bool) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { task.setTaskCompleted(success: success) }
    }
}
#endif
