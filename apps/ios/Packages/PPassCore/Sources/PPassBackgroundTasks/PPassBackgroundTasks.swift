// BGTaskScheduler 薄层，业务判定在 PPassCore（BackgroundWakePlanner / BackgroundRun / ContinuedBackupPolicy）。
// 系统接线要求：Info.plist 的 BGTaskSchedulerPermittedIdentifiers 必须包含白天长任务
// BackgroundWakePlanner.identifier（com.hawkeyexb.ppass.backup）、夜间插电长任务
// BackgroundWakePlanner.nightlyIdentifier（com.hawkeyexb.ppass.backup.nightly）、短任务
// BackgroundWakePlanner.shortTaskIdentifier（com.hawkeyexb.ppass.refresh）与 iOS 26+ 持续后台任务通配符
// BackgroundWakePlanner.continuedIdentifierWildcard（com.hawkeyexb.ppass.continued.*），
// UIBackgroundModes 需含 processing 与 fetch（不新增 GPU entitlement 或额外模式）；
// 常规 task identifier 必须在启动完成前注册完成；iOS 26+ BGContinuedProcessingTask 按唯一 UUID 动态注册。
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
    public let beforeRun: @Sendable () async -> Void
    public let afterRun: @Sendable () async -> Void

    public init(
        engine: FlowEngine,
        window: ExecutionWindow,
        scheduler: PlannedWakeScheduler,
        beforeRun: @escaping @Sendable () async -> Void = {},
        afterRun: @escaping @Sendable () async -> Void = {}
    ) {
        self.engine = engine
        self.window = window
        self.scheduler = scheduler
        self.beforeRun = beforeRun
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
            fetchPendingIdentifiers: { completion in
                BGTaskScheduler.shared.getPendingTaskRequests { requests in
                    completion(requests.map(\.identifier))
                }
            },
            cancelIdentifier: { id in
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
            },
            isCurrentProcessIdentifier: { id in
                ContinuedTaskProcessLedger.shared.contains(id)
            },
            logger: logger,
            target: target
        )
    }

    @discardableResult
    static func register(
        registerHandler: (String, @escaping (BGTask) -> Void) -> Bool,
        fetchPendingIdentifiers: (@escaping @Sendable ([String]) -> Void) -> Void = { $0([]) },
        cancelIdentifier: @escaping @Sendable (String) -> Void = { _ in },
        isCurrentProcessIdentifier: @escaping @Sendable (String) -> Bool = { _ in false },
        logger: CoreLogger,
        target: @escaping @Sendable () -> BackgroundTarget?
    ) -> Bool {
        let shortOK = registerShortTask(registerHandler: registerHandler, logger: logger, target: target)
        let longOK = registerLongTask(registerHandler: registerHandler, logger: logger, target: target)
        let nightlyOK = registerNightlyTask(registerHandler: registerHandler, logger: logger, target: target)
        purgeStaleContinuedRequests(
            fetchPendingIdentifiers: fetchPendingIdentifiers,
            cancelIdentifier: cancelIdentifier,
            isCurrentProcessIdentifier: isCurrentProcessIdentifier,
            logger: logger
        )
        return shortOK && longOK && nightlyOK
    }

    /// 冷启动清理上一进程崩溃或被杀后遗留的 `com.hawkeyexb.ppass.continued.*` 挂起请求，避免重启后弹出僵尸失败岛。
    static func purgeStaleContinuedRequests(
        fetchPendingIdentifiers: (@escaping @Sendable ([String]) -> Void) -> Void,
        cancelIdentifier: @escaping @Sendable (String) -> Void,
        isCurrentProcessIdentifier: @escaping @Sendable (String) -> Bool,
        logger: CoreLogger
    ) {
        fetchPendingIdentifiers { identifiers in
            let stale = identifiers.filter {
                $0.hasPrefix(BackgroundWakePlanner.continuedIdentifierPrefix) && !isCurrentProcessIdentifier($0)
            }
            guard !stale.isEmpty else { return }
            for id in stale {
                cancelIdentifier(id)
            }
            logger.log("continued task: cancelled \(stale.count) stale pending request(s) from previous launch")
        }
    }

    /// 短任务（BGAppRefreshTask）。每次被叫醒先按缓存权限门禁挂下一次；已有其他窗口开着就直接完成；20 秒自收尾；`setTaskCompleted` 必调一次。
    private static func registerShortTask(
        registerHandler: (String, @escaping (BGTask) -> Void) -> Bool,
        logger: CoreLogger,
        target: @escaping @Sendable () -> BackgroundTarget?
    ) -> Bool {
        registerHandler(BackgroundWakePlanner.shortTaskIdentifier) { task in
            _ = handleShortTask(LiveBGTaskHandle(task), logger: logger, target: target)
        }
    }

    @discardableResult
    static func handleShortTask(
        _ task: ScheduledBackgroundTaskHandle,
        logger: CoreLogger,
        target: () -> BackgroundTarget?
    ) -> Task<Void, Never>? {
        LaunchOriginRecorder.shared.backgroundTaskReached(identifier: BackgroundWakePlanner.shortTaskIdentifier, logger: logger)
        // 未配对不再续挂（门禁在 scheduler）；App 尚未就绪拿不到 scheduler 时先续挂，下次由 scheduler 收口。
        guard let t = target() else {
            ensureShortScheduled(logger: logger)
            logger.log("short task: app not ready (identity locked or unavailable); finishing without a run")
            task.setTaskCompleted(success: false)
            return nil
        }
        let engine = t.engine, window = t.window, scheduler = t.scheduler, beforeRun = t.beforeRun, afterRun = t.afterRun
        // 先依现有缓存权限门禁在异步刷新启动前提交下一条短唤醒，避免等待 beforeRun() 期间系统挂起打断短唤醒链；
        // 若刷新后进入只读态，由只读处理主动撤销系统待执行请求。
        scheduler.ensureShortScheduled()
        let completed = CompletionOnce(task)
        let work = Task {
            await beforeRun()
            guard !Task.isCancelled else { return }
            let ok = await BackgroundRun.runShort(engine: engine, window: window, logger: logger)
            await afterRun() // 先评估再交还系统：完成之后进程随时会被挂起
            completed.complete(success: ok)
        }
        task.setExpirationHandler {
            logger.log("short task: expired by the system (finish=system_expired)")
            work.cancel()
            Task {
                await BackgroundRun.expireShort(engine: engine, window: window)
                completed.complete(success: true)
            }
        }
        return work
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
            _ = handleLongTask(LiveBGTaskHandle(task), logger: logger, target: target)
        }
    }

    @discardableResult
    static func handleLongTask(
        _ task: ScheduledBackgroundTaskHandle,
        logger: CoreLogger,
        target: () -> BackgroundTarget?
    ) -> Task<Void, Never>? {
        LaunchOriginRecorder.shared.backgroundTaskReached(identifier: BackgroundWakePlanner.identifier, logger: logger)
        guard let t = target() else {
            // 唤醒计划在存储根里，此刻读不到；短任务已挂着，App 起来后 scheduler.ensureScheduled() 会补挂长任务。
            logger.log("background task: app not ready (identity locked or unavailable); finishing without a run")
            task.setTaskCompleted(success: false)
            return nil
        }
        let engine = t.engine, window = t.window, scheduler = t.scheduler, beforeRun = t.beforeRun, afterRun = t.afterRun
        let reason = BackgroundWakePlanner.next(scheduler.plan, now: Date()).reason
        logger.log("background task launched (\(reason.rawValue))")
        let completed = CompletionOnce(task)
        let work = Task {
            await beforeRun()
            guard !Task.isCancelled else { return }
            let ok = await BackgroundRun.run(engine: engine, window: window, scheduler: scheduler, reason: reason)
            await afterRun() // 先评估再交还系统：完成之后进程随时会被挂起
            completed.complete(success: ok)
        }
        task.setExpirationHandler {
            logger.log("background task expired")
            work.cancel()
            Task {
                await BackgroundRun.expire(engine: engine, window: window)
                completed.complete(success: false)
            }
        }
        return work
    }

    private static func registerNightlyTask(
        registerHandler: (String, @escaping (BGTask) -> Void) -> Bool,
        logger: CoreLogger,
        target: @escaping @Sendable () -> BackgroundTarget?
    ) -> Bool {
        registerHandler(BackgroundWakePlanner.nightlyIdentifier) { task in
            _ = handleNightlyTask(LiveBGTaskHandle(task), logger: logger, target: target)
        }
    }

    @discardableResult
    static func handleNightlyTask(
        _ task: ScheduledBackgroundTaskHandle,
        logger: CoreLogger,
        target: () -> BackgroundTarget?
    ) -> Task<Void, Never>? {
        LaunchOriginRecorder.shared.backgroundTaskReached(identifier: BackgroundWakePlanner.nightlyIdentifier, logger: logger)
        guard let t = target() else {
            logger.log("nightly background task: app not ready (identity locked or unavailable); finishing without a run")
            task.setTaskCompleted(success: false)
            return nil
        }
        let engine = t.engine, window = t.window, scheduler = t.scheduler, beforeRun = t.beforeRun, afterRun = t.afterRun
        logger.log("nightly background task launched")
        let completed = CompletionOnce(task)
        let work = Task {
            await beforeRun()
            guard !Task.isCancelled else { return }
            let ok = await BackgroundRun.runNightly(engine: engine, window: window, scheduler: scheduler)
            await afterRun()
            completed.complete(success: ok)
        }
        task.setExpirationHandler {
            logger.log("nightly background task expired")
            work.cancel()
            Task {
                await BackgroundRun.expireNightly(engine: engine, window: window)
                scheduler.didRun(.periodic)
                completed.complete(success: false)
            }
        }
        return work
    }
}

protocol ScheduledBackgroundTaskHandle: AnyObject, Sendable {
    func setExpirationHandler(_ handler: (@Sendable () -> Void)?)
    func setTaskCompleted(success: Bool)
}

private final class LiveBGTaskHandle: ScheduledBackgroundTaskHandle, @unchecked Sendable {
    private let task: BGTask
    init(_ task: BGTask) { self.task = task }
    func setExpirationHandler(_ handler: (@Sendable () -> Void)?) { task.expirationHandler = handler }
    func setTaskCompleted(success: Bool) { task.setTaskCompleted(success: success) }
}

/// `setTaskCompleted` 只能调一次（到期收尾与正常完成会竞争）。
private final class CompletionOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let task: ScheduledBackgroundTaskHandle

    init(_ task: ScheduledBackgroundTaskHandle) { self.task = task }

    func complete(success: Bool) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { task.setTaskCompleted(success: success) }
    }
}

// MARK: - iOS 26+ BGContinuedProcessingTask（路径 A）

/// 抽象持续后台任务句柄（生产实现隔离在 `@available(iOS 26.0, *)` 桥接 `BGContinuedProcessingTask`；单测注入假句柄）。
protocol ContinuedProcessingTaskHandle: AnyObject, Sendable {
    var identifier: String { get }
    var progress: Progress { get }
    func updateTitle(_ title: String, subtitle: String)
    func setExpirationHandler(_ handler: (@Sendable () -> Void)?)
    func setTaskCompleted(success: Bool)
}

@available(iOS 26.0, *)
private final class LiveContinuedTaskHandle: ContinuedProcessingTaskHandle, @unchecked Sendable {
    private let task: BGContinuedProcessingTask
    init(_ task: BGContinuedProcessingTask) { self.task = task }
    var identifier: String { task.identifier }
    var progress: Progress { task.progress }
    func updateTitle(_ title: String, subtitle: String) {
        task.updateTitle(title, subtitle: subtitle)
    }
    func setExpirationHandler(_ handler: (@Sendable () -> Void)?) {
        task.expirationHandler = handler
    }
    func setTaskCompleted(success: Bool) {
        task.setTaskCompleted(success: success)
    }
}

/// 记录当前进程生命周期内提交过的持续后台任务 identifier，防止冷启动异步清理误撤本进程刚提交的请求。
private final class ContinuedTaskProcessLedger: @unchecked Sendable {
    static let shared = ContinuedTaskProcessLedger()
    private let lock = NSLock()
    private var submitted: Set<String> = []

    func record(_ identifier: String) {
        lock.lock()
        submitted.insert(identifier)
        lock.unlock()
    }

    func contains(_ identifier: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return submitted.contains(identifier)
    }
}

/// 保证持续后台任务的 `setTaskCompleted(success:)` 与关闭 `continuedTask` 窗口位仅执行一次，
/// 并在过期发生时同步阻断并发监视 Task 抢跑或误报 `success: true`，同时串行化进度/标题更新与终态收口。
private final class ContinuedCompletionOnce: @unchecked Sendable {
    private let lock = NSLock()
    private let handleLock = NSLock()
    private var done = false
    private var expired = false
    private var handleClosed = false
    private var monitorTask: Task<Void, Never>?
    private let handle: any ContinuedProcessingTaskHandle
    private let window: ExecutionWindow
    private let onClose: @Sendable (String) -> Void

    init(handle: any ContinuedProcessingTaskHandle, window: ExecutionWindow, onClose: @escaping @Sendable (String) -> Void) {
        self.handle = handle
        self.window = window
        self.onClose = onClose
    }

    var isExpired: Bool {
        lock.lock(); defer { lock.unlock() }
        return expired
    }

    func attachMonitor(_ task: Task<Void, Never>) {
        lock.lock()
        let shouldCancel = expired || done
        if !shouldCancel { monitorTask = task }
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func markExpired() {
        lock.lock()
        expired = true
        let task = monitorTask
        monitorTask = nil
        lock.unlock()
        task?.cancel()
    }

    func performHandleUpdate(_ body: () -> Void) {
        handleLock.lock()
        defer { handleLock.unlock() }
        guard !handleClosed else { return }
        body()
    }

    func complete(success: Bool, allowWhenExpired: Bool = false, beforeComplete: (() -> Void)? = nil) {
        lock.lock()
        guard !done, allowWhenExpired || !expired else {
            lock.unlock()
            return
        }
        done = true
        let task = monitorTask
        monitorTask = nil
        lock.unlock()
        task?.cancel()
        window.setContinuedTask(false)
        onClose(handle.identifier)
        handleLock.lock()
        handleClosed = true
        beforeComplete?()
        handle.setTaskCompleted(success: success)
        handleLock.unlock()
    }
}

/// iOS 26+ 持续后台任务控制器：
/// - 所有 `BGContinuedProcessingTask` / `BGContinuedProcessingTaskRequest` 调用严格隔离在 `@available(iOS 26.0, *)` 内；
/// - 仅响应经 `ContinuedBackupPolicy.shouldSubmit` 放行的前台用户发起或前台传输切后台请求；
/// - 持续回推细粒度进度（防大视频 stalled）并节流更新脱敏标题/副标题；
/// - 在完成、回前台或主动暂停时撤销未启动的 `pending` 请求；终态与主动暂停干净收口并显式刷新标题；
/// - `expirationHandler` 仅调 `BackgroundRun.expireContinued`（严禁调用 `engine.pause()`）。
public final class ContinuedBackupController: @unchecked Sendable {
    typealias Submitter = @Sendable (
        _ identifier: String,
        _ title: String,
        _ subtitle: String,
        _ onLaunch: @escaping @Sendable (any ContinuedProcessingTaskHandle) -> Void
    ) throws -> Bool

    private struct Target {
        let engine: FlowEngine
        let window: ExecutionWindow
        let hasOpenPicked: @Sendable () -> Bool
    }

    private struct PendingRequest {
        let identifier: String
        let initialTotalItems: Int
        var maxTotalItems: Int
    }

    private enum PendingCancelDisposition {
        case outcome(ContinuedBackupOutcome, totalItems: Int, currentItemIndex: Int, percent: Int)
        case returnedToForeground
    }

    private struct ActiveSession {
        let identifier: String
        let handle: any ContinuedProcessingTaskHandle
        let tracker: ContinuedBackupProgressTracker
        let completion: ContinuedCompletionOnce
    }

    private static let maxCancelledPendingHistory = 16

    private let lock = NSLock()
    private let logger: CoreLogger
    private let formatCopy: @Sendable (ContinuedBackupDisplay) -> (title: String, subtitle: String)
    private let submitContinued: Submitter
    private let cancelIdentifier: @Sendable (String) -> Void
    private let makeIdentifier: @Sendable () -> String
    private let onRecordSubmitted: @Sendable (String) -> Void
    private let titleThrottleInterval: TimeInterval

    private var target: Target?
    private var pending: PendingRequest?
    private var active: ActiveSession?
    private var latestView: EngineView?
    private var latestPicked: PickedBatchSummary?
    private var cleanlyCancelledPending: [String: PendingCancelDisposition] = [:]
    private var cleanlyCancelledOrder: [String] = []
    private var onWindowOpened: (@Sendable () -> Void)?

    public convenience init(
        logger: CoreLogger,
        formatCopy: @escaping @Sendable (ContinuedBackupDisplay) -> (title: String, subtitle: String) = ContinuedBackupCopy.defaultFormat
    ) {
        self.init(
            logger: logger,
            formatCopy: formatCopy,
            submitContinued: { id, title, subtitle, onLaunch in
                if #available(iOS 26.0, *) {
                    return try Self.submitSystemContinued(identifier: id, title: title, subtitle: subtitle, onLaunch: onLaunch)
                }
                return false
            },
            cancelIdentifier: { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: $0) },
            makeIdentifier: { BackgroundWakePlanner.makeContinuedIdentifier() },
            onRecordSubmitted: { ContinuedTaskProcessLedger.shared.record($0) },
            titleThrottleInterval: ContinuedBackupProgressTracker.defaultTitleThrottleInterval
        )
    }

    init(
        logger: CoreLogger,
        formatCopy: @escaping @Sendable (ContinuedBackupDisplay) -> (title: String, subtitle: String) = ContinuedBackupCopy.defaultFormat,
        submitContinued: @escaping Submitter,
        cancelIdentifier: @escaping @Sendable (String) -> Void = { _ in },
        makeIdentifier: @escaping @Sendable () -> String = { BackgroundWakePlanner.makeContinuedIdentifier() },
        onRecordSubmitted: @escaping @Sendable (String) -> Void = { _ in },
        titleThrottleInterval: TimeInterval = ContinuedBackupProgressTracker.defaultTitleThrottleInterval
    ) {
        self.logger = logger
        self.formatCopy = formatCopy
        self.submitContinued = submitContinued
        self.cancelIdentifier = cancelIdentifier
        self.makeIdentifier = makeIdentifier
        self.onRecordSubmitted = onRecordSubmitted
        self.titleThrottleInterval = titleThrottleInterval
    }

    /// 绑定引擎、执行窗口与手选待传查询（装配完成后设一次）。
    public func setTarget(
        engine: FlowEngine,
        window: ExecutionWindow,
        hasOpenPicked: @escaping @Sendable () -> Bool = { false }
    ) {
        lock.lock()
        target = Target(engine: engine, window: window, hasOpenPicked: hasOpenPicked)
        lock.unlock()
    }

    /// 持续后台窗口真正打开时的通知（供生命周期层结束冗余的 30 秒 beginBackgroundTask）。
    public func setOnWindowOpened(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        onWindowOpened = handler
        lock.unlock()
    }

    /// 申请持续后台任务。返回 true 表示已提交（或已有活跃/挂起会话覆盖）。
    @discardableResult
    public func request(
        origin: ContinuedBackupOrigin,
        context: ContinuedBackupContext,
        initialDisplay: ContinuedBackupDisplay
    ) -> Bool {
        guard ContinuedBackupPolicy.shouldSubmit(origin: origin, context: context) else {
            return false
        }
        let identifier: String
        lock.lock()
        guard target != nil else {
            lock.unlock()
            return false
        }
        if active != nil || pending != nil {
            lock.unlock()
            return true
        }
        identifier = makeIdentifier()
        let safeTotal = max(initialDisplay.totalItems, 1)
        pending = PendingRequest(identifier: identifier, initialTotalItems: safeTotal, maxTotalItems: safeTotal)
        lock.unlock()

        onRecordSubmitted(identifier)
        let copy = formatCopy(initialDisplay)
        do {
            let accepted = try submitContinued(identifier, copy.title, copy.subtitle) { [weak self] handle in
                self?.handleLaunch(handle)
            }
            if !accepted {
                clearPendingIfMatches(identifier)
                logger.log("continued task: unavailable or registration refused (\(identifier)); keeping grace fallback")
                return false
            }
            logger.log("continued task: submitted (\(identifier))")
            return true
        } catch {
            clearPendingIfMatches(identifier)
            logger.log("continued task: submit refused (\(error)); keeping grace fallback")
            return false
        }
    }

    /// 引擎状态流回推细粒度进度至活跃持续后台任务句柄；若请求尚在 `pending` 阶段且引擎已结束/暂停/进入非接力等待态，立即撤单。
    public func updateProgress(view: EngineView, picked: PickedBatchSummary? = nil, now: Date = Date()) {
        let pendingCheck: (id: String, hasOpenPicked: @Sendable () -> Bool)?
        lock.lock()
        latestView = view
        latestPicked = picked
        if var p = pending {
            let snap = ContinuedBackupSnapshot.from(view: view, picked: picked, includeSettledPicked: true)
            p.maxTotalItems = max(p.maxTotalItems, snap.totalItems)
            pending = p
            if active == nil {
                pendingCheck = (p.identifier, target?.hasOpenPicked ?? { false })
            } else {
                pendingCheck = nil
            }
        } else {
            pendingCheck = nil
        }
        let session = active
        lock.unlock()

        if let session {
            applyProgress(session: session, view: view, picked: picked, now: now)
            return
        }
        guard let pendingCheck else { return }
        let openPicked = pendingCheck.hasOpenPicked()
        guard let outcome = ContinuedBackupPolicy.shouldCancelPending(view: view, hasOpenPicked: openPicked) else {
            return
        }
        cancelPending(matchingIdentifier: pendingCheck.id, outcome: outcome, reason: "engine_\(view.state.rawValue)")
    }

    /// 回到前台等场景撤销尚未启动的 `pending` 持续任务请求（不影响已拉起的活跃会话）。
    public func cancelPending(reason: String = "foreground") {
        lock.lock()
        guard let p = pending else {
            lock.unlock()
            return
        }
        pending = nil
        recordCancelledPendingLocked(p.identifier, disposition: .returnedToForeground)
        lock.unlock()
        cancelIdentifier(p.identifier)
        logger.log("continued task: cancelled pending (\(p.identifier) reason=\(reason))")
    }

    /// 用户主动暂停时撤销挂起请求，并将活跃持续后台任务干净收口（不报 `success: false` 红叹号）。
    public func finishForUserPause() {
        lock.lock()
        let p = pending
        let a = active
        pending = nil
        if let p {
            let disposition = makeDispositionLocked(for: .pausedByUser, pending: p)
            recordCancelledPendingLocked(p.identifier, disposition: disposition)
        }
        lock.unlock()
        if let p {
            cancelIdentifier(p.identifier)
            logger.log("continued task: cancelled pending on user pause (\(p.identifier))")
        }
        if let a {
            finishSession(a, outcome: .pausedByUser, reason: "user_pause")
        }
    }

    /// 断开配对时撤掉挂起的持续后台请求并收口活跃会话。
    public func cancelAll() {
        lock.lock()
        let p = pending
        let a = active
        pending = nil
        active = nil
        if let p {
            let disposition = makeDispositionLocked(for: .failed(nil), pending: p)
            recordCancelledPendingLocked(p.identifier, disposition: disposition)
        }
        lock.unlock()
        if let p {
            cancelIdentifier(p.identifier)
            logger.log("continued task: cancelled pending (\(p.identifier))")
        }
        if let a {
            a.completion.complete(success: false, allowWhenExpired: true)
            logger.log("continued task: completed active as cancelled (\(a.identifier))")
        }
    }

    private func cancelPending(matchingIdentifier identifier: String, outcome: ContinuedBackupOutcome, reason: String) {
        lock.lock()
        guard let p = pending, p.identifier == identifier else {
            lock.unlock()
            return
        }
        pending = nil
        let disposition = makeDispositionLocked(for: outcome, pending: p)
        recordCancelledPendingLocked(p.identifier, disposition: disposition)
        lock.unlock()
        cancelIdentifier(p.identifier)
        logger.log("continued task: cancelled pending (\(p.identifier) reason=\(reason))")
    }

    private func makeDispositionLocked(for outcome: ContinuedBackupOutcome, pending: PendingRequest) -> PendingCancelDisposition {
        let snapshot: ContinuedBackupSnapshot
        if let view = latestView {
            snapshot = ContinuedBackupSnapshot.from(view: view, picked: latestPicked, includeSettledPicked: true)
        } else {
            snapshot = ContinuedBackupSnapshot(completedItems: 0, totalItems: max(pending.maxTotalItems, 1))
        }
        let total = max(pending.maxTotalItems, snapshot.totalItems, 1)
        let itemIndex = min(snapshot.completedItems + 1, total)
        let percent = min(max(Int((Double(snapshot.completedItems) * 100.0 / Double(total)).rounded(.down)), 0), 100)
        return .outcome(outcome, totalItems: total, currentItemIndex: itemIndex, percent: percent)
    }

    private func recordCancelledPendingLocked(_ identifier: String, disposition: PendingCancelDisposition) {
        if cleanlyCancelledPending[identifier] == nil {
            cleanlyCancelledOrder.append(identifier)
        }
        cleanlyCancelledPending[identifier] = disposition
        while cleanlyCancelledOrder.count > Self.maxCancelledPendingHistory {
            let evicted = cleanlyCancelledOrder.removeFirst()
            cleanlyCancelledPending.removeValue(forKey: evicted)
        }
    }

    private func clearPendingIfMatches(_ identifier: String) {
        lock.lock()
        if pending?.identifier == identifier {
            pending = nil
        }
        lock.unlock()
    }

    private func sessionClosed(_ identifier: String) {
        lock.lock()
        if active?.identifier == identifier {
            active = nil
        }
        lock.unlock()
    }

    private func handleLaunch(_ handle: any ContinuedProcessingTaskHandle) {
        lock.lock()
        if let cancelledDisposition = cleanlyCancelledPending.removeValue(forKey: handle.identifier) {
            cleanlyCancelledOrder.removeAll { $0 == handle.identifier }
            lock.unlock()
            finishCancelledPendingLaunch(handle, disposition: cancelledDisposition)
            return
        }
        guard let t = target, let p = pending, p.identifier == handle.identifier else {
            lock.unlock()
            logger.log("continued task: launched without matching pending request (\(handle.identifier)); finishing")
            handle.setTaskCompleted(success: false)
            return
        }
        pending = nil
        let tracker = ContinuedBackupProgressTracker(
            initialTotalItems: p.maxTotalItems,
            titleThrottleInterval: titleThrottleInterval
        )
        let completion = ContinuedCompletionOnce(handle: handle, window: t.window) { [weak self] id in
            self?.sessionClosed(id)
        }
        let session = ActiveSession(identifier: handle.identifier, handle: handle, tracker: tracker, completion: completion)
        active = session
        let snapshotView = latestView
        let snapshotPicked = latestPicked
        let notifyOpened = onWindowOpened
        lock.unlock()

        let initialTotalUnits = Int64(max(p.maxTotalItems, 1)) * ContinuedBackupProgressTracker.unitsPerItem
        handle.progress.totalUnitCount = initialTotalUnits
        handle.progress.completedUnitCount = 0

        t.window.setContinuedTask(true)
        notifyOpened?()
        logger.log("continued task: launched (\(handle.identifier))")

        handle.setExpirationHandler { [weak self] in
            completion.markExpired()
            t.window.setContinuedTask(false)
            self?.logger.log("continued task: expired (\(handle.identifier)); suspending without pausing")
            Task {
                // 严禁调用 engine.pause()：只关闭 continuedTask 窗口位并交由 onLeaseExpired 发 flow.suspend → EXECUTION_BLOCKED。
                await BackgroundRun.expireContinued(engine: t.engine, window: t.window)
                completion.complete(success: false, allowWhenExpired: true)
            }
        }

        if let snapshotView {
            applyProgress(session: session, view: snapshotView, picked: snapshotPicked, now: Date())
        }

        let monitor = Task { [weak self] in
            guard !completion.isExpired, !Task.isCancelled else { return }
            // 若用户发起传输后立刻锁屏/切后台，`onAppBackground()` 可能早于 `handleLaunch` 打断在飞手选，
            // 或宽限期先到期转 `EXECUTION_BLOCKED`。此刻 `continuedTask` 窗口已打开（`allowsPickedInBackground == true`），
            // 补发触发无缝接力；若原轮次仍在跑，`FlowEngine.trigger` 会幂等合并，且若用户已主动暂停则不重启。
            if t.hasOpenPicked() {
                _ = await t.engine.trigger(.pickedAdded)
            } else if await t.engine.view.waitReason == .executionBlocked {
                guard !completion.isExpired, !Task.isCancelled else { return }
                _ = await t.engine.trigger(.userContinue)
            }
            guard !completion.isExpired, !Task.isCancelled else { return }
            await t.engine.awaitIdle()
            guard !completion.isExpired, !Task.isCancelled else { return }
            let finalView = await t.engine.view
            guard !completion.isExpired, !Task.isCancelled else { return }
            let outcome = ContinuedBackupPolicy.outcome(for: finalView)
            self?.finishSession(session, outcome: outcome, reason: "engine_\(finalView.state.rawValue)")
        }
        completion.attachMonitor(monitor)
    }

    private func finishCancelledPendingLaunch(
        _ handle: any ContinuedProcessingTaskHandle,
        disposition: PendingCancelDisposition
    ) {
        let success: Bool
        switch disposition {
        case .returnedToForeground:
            success = true
        case .outcome(let outcome, let totalItems, let currentItemIndex, let percent):
            success = outcome.taskSucceeded
            if outcome == .completed {
                let units = Int64(max(totalItems, 1)) * ContinuedBackupProgressTracker.unitsPerItem
                handle.progress.totalUnitCount = units
                handle.progress.completedUnitCount = units
            }
            if let display = ContinuedBackupDisplay.terminal(
                for: outcome,
                totalItems: totalItems,
                currentItemIndex: currentItemIndex,
                percent: percent
            ) {
                let copy = formatCopy(display)
                handle.updateTitle(copy.title, subtitle: copy.subtitle)
            }
        }
        logger.log("continued task: late launch after cancel (\(handle.identifier) ok=\(success))")
        handle.setTaskCompleted(success: success)
    }

    private func finishSession(_ session: ActiveSession, outcome: ContinuedBackupOutcome, reason: String) {
        let success = outcome.taskSucceeded
        session.completion.complete(success: success, allowWhenExpired: false) { [formatCopy, logger] in
            let display: ContinuedBackupDisplay?
            if outcome == .completed {
                let done = session.tracker.completeAll()
                session.handle.progress.totalUnitCount = done.totalUnitCount
                session.handle.progress.completedUnitCount = done.completedUnitCount
                display = done.display
            } else {
                display = session.tracker.terminalDisplay(for: outcome)
            }
            if let display {
                let copy = formatCopy(display)
                session.handle.updateTitle(copy.title, subtitle: copy.subtitle)
            }
            logger.log("continued task: finished (\(session.identifier) reason=\(reason) ok=\(success))")
        }
    }

    private func applyProgress(session: ActiveSession, view: EngineView, picked: PickedBatchSummary?, now: Date) {
        session.completion.performHandleUpdate {
            let update = session.tracker.update(view: view, picked: picked, now: now)
            session.handle.progress.totalUnitCount = update.totalUnitCount
            session.handle.progress.completedUnitCount = update.completedUnitCount
            if update.shouldUpdateTitle {
                let copy = formatCopy(update.display)
                session.handle.updateTitle(copy.title, subtitle: copy.subtitle)
            }
        }
    }

    @available(iOS 26.0, *)
    private static func submitSystemContinued(
        identifier: String,
        title: String,
        subtitle: String,
        onLaunch: @escaping @Sendable (any ContinuedProcessingTaskHandle) -> Void
    ) throws -> Bool {
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let continued = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            onLaunch(LiveContinuedTaskHandle(continued))
        }
        guard registered else { return false }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle)
        request.strategy = .queue
        // 明确不请求 GPU entitlement，沿用默认 CPU + 网络资源。
        request.requiredResources = []
        try BGTaskScheduler.shared.submit(request)
        return true
    }
}
#endif
