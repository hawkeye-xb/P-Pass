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

/// 记录当前进程生命周期内有效进入提交流程、尚未收口移除的持续后台任务 identifier，
/// 防止冷启动异步清理误撤本进程刚提交的请求，并在提交失败、撤单或终态收口时及时释放。
final class ContinuedTaskProcessLedger: @unchecked Sendable {
    static let shared = ContinuedTaskProcessLedger()
    private let lock = NSLock()
    private var submitted: Set<String> = []

    init() {}

    func record(_ identifier: String) {
        lock.lock()
        submitted.insert(identifier)
        lock.unlock()
    }

    func remove(_ identifier: String) {
        lock.lock()
        submitted.remove(identifier)
        lock.unlock()
    }

    func contains(_ identifier: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return submitted.contains(identifier)
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return submitted.count
    }
}

/// 保证持续后台任务的 `setTaskCompleted(success:)` 与 `continuedTask` 独立令牌租约成对且原子闭合，
/// 并在过期或提前收口发生时同步阻断并发监视 Task 与延迟启动回调打开或越权关闭租约。
private final class ContinuedCompletionOnce: @unchecked Sendable {
    struct ExpirationWin: Sendable {
        let closedOwnLease: Bool
    }

    private let lock = NSLock()
    private let handleLock = NSLock()
    private var done = false
    private var expired = false
    private var leaseToken: ContinuedLeaseToken?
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

    var isDone: Bool {
        lock.lock(); defer { lock.unlock() }
        return done
    }

    var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return done || expired
    }

    enum OpenWindowResult {
        case opened
        case alreadyClosed
        case deniedReadOnly
    }

    /// 仅在会话尚未完成/过期且 `ExecutionWindow` 串行边界确认当前仍具备写权限时原子打开本会话专属租约。
    func openWindowIfActive(canWrite: () -> Bool) -> OpenWindowResult {
        lock.lock()
        defer { lock.unlock() }
        guard !done, !expired else { return .alreadyClosed }
        if leaseToken == nil {
            guard let token = window.openContinuedTaskLeaseIfAllowed(canWrite) else {
                return .deniedReadOnly
            }
            leaseToken = token
        }
        return .opened
    }

    func attachMonitor(_ task: Task<Void, Never>) {
        lock.lock()
        let shouldCancel = expired || done
        if !shouldCancel { monitorTask = task }
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    /// 首次赢得本会话终态转换时即同步释放自有租约令牌（不再延后至异步 Task），防止到期回调返回前引擎再起下一轮。
    func claimExpiration() -> ExpirationWin? {
        lock.lock()
        guard !done, !expired else {
            lock.unlock()
            return nil
        }
        expired = true
        let token = leaseToken
        leaseToken = nil
        let task = monitorTask
        monitorTask = nil
        lock.unlock()
        task?.cancel()
        let closedOwnLease = token.map { window.closeContinuedTaskLease($0) } ?? false
        return ExpirationWin(closedOwnLease: closedOwnLease)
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
        let tokenToClose = leaseToken
        leaseToken = nil
        let task = monitorTask
        monitorTask = nil
        lock.unlock()
        task?.cancel()
        if let tokenToClose {
            window.closeContinuedTaskLease(tokenToClose)
        }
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
/// - 仅响应经 `ContinuedBackupPolicy.shouldSubmit` 放行的当前前台用户显式发起请求；
/// - 显式跟踪 `submitting -> submitted / cancelRequested` 状态机与进程级 UUID 登记/释放；
/// - 持续回推细粒度进度（防大视频 stalled）并节流更新脱敏标题/副标题；
/// - 在完成、回前台或主动暂停时撤销未启动的 `pending` 请求（含提交进行中到达的撤单在返回后追撤）；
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
        let readPickedState: @Sendable () -> PickedQueueState
        let withLockedPickedState: @Sendable ((PickedQueueState) -> Void) -> Void
        let retainPickedBatch: @Sendable (UInt64) -> Void
        let releasePickedBatch: @Sendable (UInt64) -> Void
        let canWrite: @Sendable () -> Bool
        let hasRealPickedState: Bool
    }

    private struct PendingRequest {
        enum State {
            case submitting
            case submitted
            case cancelRequested(PendingCancelDisposition, reason: String)
        }

        let identifier: String
        var cycleGeneration: UInt64?
        var baselineSettledGeneration: UInt64
        var handoffPickedBatchGeneration: UInt64?
        var trackedPickedBatchGeneration: UInt64?
        var baselinePickedFailed: Int
        var workScope: ContinuedBackupWorkScope
        let initialTotalItems: Int
        var maxTotalItems: Int
        var state: State
    }

    private enum PendingCancelDisposition {
        case outcome(ContinuedBackupOutcome, totalItems: Int, currentItemIndex: Int, percent: Int)
        case returnedToForeground
    }

    private final class ActiveSession {
        let identifier: String
        let handle: any ContinuedProcessingTaskHandle
        let tracker: ContinuedBackupProgressTracker
        let completion: ContinuedCompletionOnce
        let cycleGeneration: UInt64?
        let baselineSettledGeneration: UInt64
        var trackedPickedBatchGeneration: UInt64?
        var baselinePickedFailed: Int
        var launchedWhileSubmitting: Bool

        init(
            identifier: String,
            handle: any ContinuedProcessingTaskHandle,
            tracker: ContinuedBackupProgressTracker,
            completion: ContinuedCompletionOnce,
            cycleGeneration: UInt64?,
            baselineSettledGeneration: UInt64,
            trackedPickedBatchGeneration: UInt64?,
            baselinePickedFailed: Int,
            launchedWhileSubmitting: Bool
        ) {
            self.identifier = identifier
            self.handle = handle
            self.tracker = tracker
            self.completion = completion
            self.cycleGeneration = cycleGeneration
            self.baselineSettledGeneration = baselineSettledGeneration
            self.trackedPickedBatchGeneration = trackedPickedBatchGeneration
            self.baselinePickedFailed = baselinePickedFailed
            self.launchedWhileSubmitting = launchedWhileSubmitting
        }
    }

    private static let maxCancelledPendingHistory = 16

    private let lock = NSLock()
    private let logger: CoreLogger
    private let formatCopy: @Sendable (ContinuedBackupDisplay) -> (title: String, subtitle: String)
    private let isSupported: @Sendable () -> Bool
    private let submitContinued: Submitter
    private let cancelIdentifier: @Sendable (String) -> Void
    private let makeIdentifier: @Sendable () -> String
    private let onRecordSubmitted: @Sendable (String) -> Void
    private let onReleaseSubmitted: @Sendable (String) -> Void
    private let onBeforeOpenWindow: @Sendable () -> Void
    private let onAfterOpenBoundaryValidation: @Sendable () -> Void
    private let onBeforeExpireTask: @Sendable () -> Void
    private let onAfterExpireTask: @Sendable () -> Void
    private let titleThrottleInterval: TimeInterval

    private var target: Target?
    private var pending: PendingRequest?
    private var launching: [String: ActiveSession] = [:]
    private var active: ActiveSession?
    private var latestView: EngineView?
    private var latestPicked: PickedBatchSummary?
    private var settledCycleGeneration: UInt64 = 0
    private var latestViewTerminal = false
    /// 上一轮用户已授权的 `BGContinuedProcessingTask` 因系统配额到期或瞬时网络等待（`DESKTOP_UNREACHABLE`/`WIFI`）
    /// 中断时置 `true`，供回前台活跃态自动续领一次新配额；用户暂停、断连、只读受限或整轮传完时清零。
    private var autoReacquireOnForeground = false
    private var cleanlyCancelledPending: [String: PendingCancelDisposition] = [:]
    private var cleanlyCancelledOrder: [String] = []
    private var cancelledBeforeSubmitReturn: [String] = []
    private var retainedBatchBySessionId: [String: UInt64] = [:]
    private var lastKnownPickedSummaryByBatch: [UInt64: PickedBatchSummary] = [:]
    private var supersededSubmittingCancels: [String: String] = [:]
    private var onWindowOpened: (@Sendable () -> Void)?
    private var onStateChange: (@Sendable () -> Void)?

    public convenience init(
        logger: CoreLogger,
        formatCopy: @escaping @Sendable (ContinuedBackupDisplay) -> (title: String, subtitle: String) = ContinuedBackupCopy.defaultFormat
    ) {
        self.init(
            logger: logger,
            formatCopy: formatCopy,
            isSupported: {
                if #available(iOS 26.0, *) {
                    return true
                }
                return false
            },
            submitContinued: { id, title, subtitle, onLaunch in
                if #available(iOS 26.0, *) {
                    return try Self.submitSystemContinued(identifier: id, title: title, subtitle: subtitle, onLaunch: onLaunch)
                }
                return false
            },
            cancelIdentifier: { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: $0) },
            makeIdentifier: { BackgroundWakePlanner.makeContinuedIdentifier() },
            onRecordSubmitted: { ContinuedTaskProcessLedger.shared.record($0) },
            onReleaseSubmitted: { ContinuedTaskProcessLedger.shared.remove($0) },
            titleThrottleInterval: ContinuedBackupProgressTracker.defaultTitleThrottleInterval
        )
    }

    init(
        logger: CoreLogger,
        formatCopy: @escaping @Sendable (ContinuedBackupDisplay) -> (title: String, subtitle: String) = ContinuedBackupCopy.defaultFormat,
        isSupported: @escaping @Sendable () -> Bool = { true },
        submitContinued: @escaping Submitter,
        cancelIdentifier: @escaping @Sendable (String) -> Void = { _ in },
        makeIdentifier: @escaping @Sendable () -> String = { BackgroundWakePlanner.makeContinuedIdentifier() },
        onRecordSubmitted: @escaping @Sendable (String) -> Void = { _ in },
        onReleaseSubmitted: @escaping @Sendable (String) -> Void = { _ in },
        onBeforeOpenWindow: @escaping @Sendable () -> Void = {},
        onAfterOpenBoundaryValidation: @escaping @Sendable () -> Void = {},
        onBeforeExpireTask: @escaping @Sendable () -> Void = {},
        onAfterExpireTask: @escaping @Sendable () -> Void = {},
        titleThrottleInterval: TimeInterval = ContinuedBackupProgressTracker.defaultTitleThrottleInterval
    ) {
        self.logger = logger
        self.formatCopy = formatCopy
        self.isSupported = isSupported
        self.submitContinued = submitContinued
        self.cancelIdentifier = cancelIdentifier
        self.makeIdentifier = makeIdentifier
        self.onRecordSubmitted = onRecordSubmitted
        self.onReleaseSubmitted = onReleaseSubmitted
        self.onBeforeOpenWindow = onBeforeOpenWindow
        self.onAfterOpenBoundaryValidation = onAfterOpenBoundaryValidation
        self.onBeforeExpireTask = onBeforeExpireTask
        self.onAfterExpireTask = onAfterExpireTask
        self.titleThrottleInterval = titleThrottleInterval
    }

    /// 绑定引擎、执行窗口与手选待传/批次状态查询（装配完成后设一次）。
    public func setTarget(
        engine: FlowEngine,
        window: ExecutionWindow,
        hasOpenPicked: @escaping @Sendable () -> Bool = { false },
        pickedState: (@Sendable () -> PickedQueueState)? = nil,
        withLockedPickedState: (@Sendable ((PickedQueueState) -> Void) -> Void)? = nil,
        retainPickedBatch: (@Sendable (UInt64) -> Void)? = nil,
        releasePickedBatch: (@Sendable (UInt64) -> Void)? = nil,
        canWrite: (@Sendable () -> Bool)? = nil
    ) {
        let effectiveCanWrite = canWrite ?? { engine.isWriteAllowed }
        let effectiveRetain = retainPickedBatch ?? { _ in }
        let effectiveRelease = releasePickedBatch ?? { _ in }
        lock.lock()
        if let pickedState {
            target = Target(
                engine: engine,
                window: window,
                hasOpenPicked: { pickedState().hasOpen },
                readPickedState: pickedState,
                withLockedPickedState: withLockedPickedState ?? { body in body(pickedState()) },
                retainPickedBatch: effectiveRetain,
                releasePickedBatch: effectiveRelease,
                canWrite: effectiveCanWrite,
                hasRealPickedState: true
            )
        } else {
            target = Target(
                engine: engine,
                window: window,
                hasOpenPicked: hasOpenPicked,
                readPickedState: { PickedQueueState(batchGeneration: 0, hasOpen: hasOpenPicked(), summary: nil) },
                withLockedPickedState: withLockedPickedState ?? { body in
                    body(PickedQueueState(batchGeneration: 0, hasOpen: hasOpenPicked(), summary: nil))
                },
                retainPickedBatch: effectiveRetain,
                releasePickedBatch: effectiveRelease,
                canWrite: effectiveCanWrite,
                hasRealPickedState: false
            )
        }
        lock.unlock()
    }

    private func snapshotPickedState() -> (state: PickedQueueState, hasReal: Bool) {
        let reader: (@Sendable () -> PickedQueueState)?
        let hasReal: Bool
        lock.lock()
        reader = target?.readPickedState
        hasReal = target?.hasRealPickedState ?? false
        lock.unlock()
        return (reader?() ?? PickedQueueState(), hasReal)
    }

    private func snapshotCanWrite() -> Bool {
        let reader: (@Sendable () -> Bool)?
        lock.lock()
        reader = target?.canWrite
        lock.unlock()
        return reader?() ?? false
    }

    private func retainTrackedBatchLocked(identifier: String, batchGeneration: UInt64?) {
        guard let batchGeneration, batchGeneration > 0, let t = target else {
            return
        }
        if retainedBatchBySessionId[identifier] == batchGeneration {
            return
        }
        let previous = retainedBatchBySessionId.updateValue(batchGeneration, forKey: identifier)
        if let previous, previous != batchGeneration {
            if !retainedBatchBySessionId.values.contains(previous) {
                lastKnownPickedSummaryByBatch.removeValue(forKey: previous)
            }
            t.releasePickedBatch(previous)
        }
        t.retainPickedBatch(batchGeneration)
    }

    private func releaseTrackedBatchLocked(identifier: String) {
        guard let generation = retainedBatchBySessionId.removeValue(forKey: identifier) else {
            return
        }
        if !retainedBatchBySessionId.values.contains(generation) {
            lastKnownPickedSummaryByBatch.removeValue(forKey: generation)
        }
        target?.releasePickedBatch(generation)
    }

    private func cleanupFailedSubmit(identifier: String) {
        lock.lock()
        if pending?.identifier == identifier {
            pending = nil
        }
        supersededSubmittingCancels.removeValue(forKey: identifier)
        cleanlyCancelledPending.removeValue(forKey: identifier)
        cleanlyCancelledOrder.removeAll { $0 == identifier }
        releaseTrackedBatchLocked(identifier: identifier)
        lock.unlock()
    }

    private func relevantPickedSummaryLocked(
        trackedBatchGeneration: UInt64?,
        pickedState: PickedQueueState,
        fallbackPicked: PickedBatchSummary?,
        hasRealPickedState: Bool
    ) -> PickedBatchSummary? {
        guard let trackedBatchGeneration else { return nil }
        if hasRealPickedState {
            if let summary = pickedState.summary(forBatchGeneration: trackedBatchGeneration) {
                if trackedBatchGeneration > 0 && retainedBatchBySessionId.values.contains(trackedBatchGeneration) {
                    lastKnownPickedSummaryByBatch[trackedBatchGeneration] = summary
                }
                return summary
            }
            return lastKnownPickedSummaryByBatch[trackedBatchGeneration]
        }
        return fallbackPicked
    }

    /// 持续后台窗口真正打开时的通知（供生命周期层结束冗余的 30 秒 beginBackgroundTask）。
    public func setOnWindowOpened(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        onWindowOpened = handler
        lock.unlock()
    }

    /// 持续后台请求/会话状态变更通知（供 UI 及时同步「后台继续」轻条的已生效/未持有态）。
    public func setOnStateChange(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        onStateChange = handler
        lock.unlock()
    }

    /// 当前运行环境是否支持 iOS 26+ `BGContinuedProcessingTask`。
    public var supportsContinuedProcessing: Bool {
        isSupported()
    }

    /// 是否存在因系统到期或瞬时断网中断、待回前台自动续领的已授权后台任务标记。
    public var needsAutoReacquireOnForeground: Bool {
        lock.lock()
        defer { lock.unlock() }
        return autoReacquireOnForeground
    }

    /// 原子消费一次回前台自动续领标记，防止并发或重复触发多次提单。
    public func consumeAutoReacquireOnForeground() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard autoReacquireOnForeground else { return false }
        autoReacquireOnForeground = false
        return true
    }

    /// 显式清除回前台自动续领标记（如暂停、断连或确认无可传待办）。
    public func clearAutoReacquireOnForeground() {
        lock.lock()
        autoReacquireOnForeground = false
        lock.unlock()
    }

    private static func isTransientNetworkInterrupt(_ outcome: ContinuedBackupOutcome) -> Bool {
        switch outcome {
        case .waitingNonFault(let reason), .waitingRequiresForeground(let reason):
            return reason == .desktopUnreachable || reason == .wifi
        case .completed, .pausedByUser, .failed:
            return false
        }
    }

    private func markNeedsAutoReacquireForSystemInterrupt(reason: String) {
        let canWrite = snapshotCanWrite()
        lock.lock()
        if canWrite {
            autoReacquireOnForeground = true
        }
        lock.unlock()
        if canWrite {
            logger.log("continued task: armed foreground auto-reacquire (reason=\(reason))")
        }
    }

    /// 当前轮次是否已持有系统接受的持续后台任务配额（含已提交等待启动、正在打开窗口与已活跃会话）。
    public func hasAcceptedQuota(forCycleGeneration cycleGeneration: UInt64?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let engineCycle = target?.engine.cycleSnapshot
        func matches(_ sessionGeneration: UInt64?) -> Bool {
            guard let requested = cycleGeneration, requested > 0,
                  let owned = sessionGeneration, owned > 0 else {
                return true
            }
            if owned == requested {
                return true
            }
            // 同一次活跃循环（drain）内合并触发（如回前台 .appForeground）会递增 generation，
            // 只要 owned 与 requested 同属当前未退出的活跃循环，已有配额仍然有效。
            if let snap = engineCycle,
               snap.isActive,
               snap.activeCycleGeneration > 0,
               owned >= snap.activeCycleGeneration,
               owned <= snap.generation,
               requested >= snap.activeCycleGeneration,
               requested <= snap.generation {
                return true
            }
            return false
        }
        if let activeSession = active, !activeSession.completion.isClosed, matches(activeSession.cycleGeneration) {
            return true
        }
        if launching.values.contains(where: { !$0.completion.isClosed && matches($0.cycleGeneration) }) {
            return true
        }
        if let p = pending, case .submitted = p.state, matches(p.cycleGeneration) {
            return true
        }
        return false
    }

    private func notifyStateChange() {
        lock.lock()
        let handler = onStateChange
        lock.unlock()
        handler?()
    }

    private func isCycleAdmissibleLocked(
        requestedGeneration: UInt64?,
        engineCycle: FlowEngine.CycleSnapshot
    ) -> Bool {
        if let requested = requestedGeneration {
            return requested > 0
                && engineCycle.isActive
                && engineCycle.generation >= requested
                && engineCycle.settledGeneration < requested
                && settledCycleGeneration < requested
        }
        if engineCycle.generation > 0 {
            return engineCycle.isActive
                && engineCycle.settledGeneration < engineCycle.generation
                && settledCycleGeneration < engineCycle.generation
        }
        return !latestViewTerminal
    }

    private func isBoundPickedBatchValidLocked(
        _ pendingRequest: PendingRequest,
        pickedState: PickedQueueState,
        hasRealPickedState: Bool
    ) -> Bool {
        guard hasRealPickedState else { return true }
        if let boundBatch = pendingRequest.handoffPickedBatchGeneration {
            guard pickedState.batchGeneration == boundBatch else { return false }
            switch pendingRequest.workScope {
            case .pickedOnly:
                return pickedState.hasOpen
            case .includesAuto:
                return true
            }
        }
        if let trackedBatch = pendingRequest.trackedPickedBatchGeneration, trackedBatch > 0 {
            return pickedState.batchGeneration == trackedBatch
        }
        return true
    }

    /// 仅采信已落定到当前会话所属轮次之后（或自身所在代次之后）的 `settledReason`，防止上一轮只读结束原因误伤权限恢复后的新轮次。
    private static func effectiveSettleReason(
        cycleGeneration: UInt64?,
        baselineSettledGeneration: UInt64,
        engineCycle: FlowEngine.CycleSnapshot?
    ) -> FlowEngine.CycleSettleReason {
        guard let snap = engineCycle else { return .none }
        if let ownGen = cycleGeneration, ownGen > 0 {
            return snap.settledGeneration >= ownGen ? snap.settledReason : .none
        }
        return snap.settledGeneration > baselineSettledGeneration ? snap.settledReason : .none
    }

    private func isPendingStillValidLocked(
        _ pendingRequest: PendingRequest,
        engineCycle: FlowEngine.CycleSnapshot,
        pickedState: PickedQueueState,
        hasRealPickedState: Bool,
        canWrite: Bool
    ) -> Bool {
        guard canWrite else { return false }
        // 在任何活跃轮次快捷放行前，先校验绑定的原手选批次尚未结束或被新批次替换。
        guard isBoundPickedBatchValidLocked(pendingRequest, pickedState: pickedState, hasRealPickedState: hasRealPickedState) else {
            return false
        }
        if isCycleAdmissibleLocked(requestedGeneration: pendingRequest.cycleGeneration, engineCycle: engineCycle) {
            return true
        }
        let matchesOwningGeneration: Bool
        if let requested = pendingRequest.cycleGeneration {
            matchesOwningGeneration = engineCycle.generation == requested && engineCycle.settledGeneration == requested
        } else {
            matchesOwningGeneration = engineCycle.generation > 0 && engineCycle.settledGeneration == engineCycle.generation
        }
        guard matchesOwningGeneration, latestView?.state != .paused else {
            return false
        }
        // 仅当原手选批次仍开放、未启动后续新轮次、引擎明确记录因前台切后台或执行窗阻塞中断，且当前具备可写资格时，
        // 允许接力启动；只读受限态（.entitlementBlocked）、用户暂停与正常结束一律禁止接力。
        if let boundBatch = pendingRequest.handoffPickedBatchGeneration,
           (!hasRealPickedState || (pickedState.batchGeneration == boundBatch && pickedState.hasOpen)),
           engineCycle.settledReason == .backgroundInterrupted || engineCycle.settledReason == .waiting(.executionBlocked) {
            return true
        }
        // 宽限期先到期转 .waiting(.executionBlocked) 且所属轮次尚未被后续新轮次替代时，保留等待 handleLaunch 接力。
        if engineCycle.settledReason == .waiting(.executionBlocked) {
            return true
        }
        return false
    }

    private func settledOutcomeLocked(
        pending: PendingRequest,
        relevantPicked: PickedBatchSummary?,
        engineCycle: FlowEngine.CycleSnapshot,
        canWrite: Bool,
        hasOpenPicked: Bool = false
    ) -> ContinuedBackupOutcome {
        guard canWrite else { return .failed(nil) }
        let effectiveReason = Self.effectiveSettleReason(
            cycleGeneration: pending.cycleGeneration,
            baselineSettledGeneration: pending.baselineSettledGeneration,
            engineCycle: engineCycle
        )
        switch effectiveReason {
        case .entitlementBlocked, .disconnected, .backgroundInterrupted:
            return .failed(nil)
        case .userPaused:
            return .pausedByUser
        case .waiting(let reason):
            return ContinuedBackupPolicy.outcome(
                for: EngineView(state: .waiting, waitReason: reason, pending: 0, doneThisRound: pending.maxTotalItems),
                trackedPicked: relevantPicked,
                baselinePickedFailed: pending.baselinePickedFailed,
                settleReason: effectiveReason,
                canWrite: canWrite,
                hasOpenPicked: hasOpenPicked
            )
        case .completed, .none:
            let baseView: EngineView
            if let lv = latestView, lv.state != .running {
                baseView = lv
            } else {
                baseView = EngineView(state: .idle, pending: 0, doneThisRound: pending.maxTotalItems)
            }
            return ContinuedBackupPolicy.outcome(
                for: baseView,
                trackedPicked: relevantPicked,
                baselinePickedFailed: pending.baselinePickedFailed,
                settleReason: effectiveReason,
                canWrite: canWrite,
                hasOpenPicked: hasOpenPicked
            )
        }
    }

    /// 申请持续后台任务。返回 true 表示已提交（或已有活跃/挂起会话覆盖）。
    @discardableResult
    public func request(
        origin: ContinuedBackupOrigin,
        context: ContinuedBackupContext,
        initialDisplay: ContinuedBackupDisplay,
        cycleGeneration: UInt64? = nil,
        pickedBatchGeneration: UInt64? = nil,
        pickedBatchReceipt: PickedBatchReceipt? = nil,
        workScope: ContinuedBackupWorkScope? = nil
    ) -> Bool {
        guard ContinuedBackupPolicy.shouldSubmit(origin: origin, context: context) else {
            return false
        }
        guard isSupported() else {
            return false
        }
        let canWrite = snapshotCanWrite()
        guard canWrite else {
            return false
        }
        let effectiveWorkScope: ContinuedBackupWorkScope = workScope ?? (origin == .foregroundPicked ? .pickedOnly : .includesAuto)
        let explicitPickedBatchGen = pickedBatchReceipt?.batchGeneration ?? pickedBatchGeneration
        let initialPickedSnapshot = snapshotPickedState()
        let initialPickedState = initialPickedSnapshot.state
        let boundPickedBatchGen: UInt64?
        switch origin {
        case .foregroundPicked:
            if let explicit = explicitPickedBatchGen {
                let batchSummary = initialPickedState.summary(forBatchGeneration: explicit)
                let stillActiveBatch = initialPickedState.batchGeneration == explicit
                    && (initialPickedState.hasOpen || (batchSummary?.continuedBatch?.open ?? 0) > 0 || context.hasOpenPicked || context.processingPicked)
                guard stillActiveBatch else {
                    logger.log("continued task: rejected stale picked submission (requestedBatch=\(explicit) liveBatch=\(initialPickedState.batchGeneration) hasOpen=\(initialPickedState.hasOpen))")
                    return false
                }
                boundPickedBatchGen = explicit
            } else {
                boundPickedBatchGen = (initialPickedState.hasOpen || context.hasOpenPicked || context.processingPicked) ? initialPickedState.batchGeneration : nil
            }
        case .foregroundUserAction:
            if let explicit = explicitPickedBatchGen, explicit > 0 {
                let batchSummary = initialPickedState.summary(forBatchGeneration: explicit)
                let isCurrentBatch = initialPickedState.batchGeneration == explicit
                let batchStillOpen = initialPickedState.hasOpen || (batchSummary?.continuedBatch?.open ?? 0) > 0
                if isCurrentBatch && batchStillOpen {
                    boundPickedBatchGen = explicit
                } else if !isCurrentBatch {
                    logger.log("continued task: rejected stale resumed picked submission (requestedBatch=\(explicit) liveBatch=\(initialPickedState.batchGeneration) hasOpen=\(initialPickedState.hasOpen))")
                    return false
                } else if context.pending > 0 && effectiveWorkScope == .includesAuto {
                    boundPickedBatchGen = nil
                } else {
                    logger.log("continued task: rejected closed resumed picked submission (requestedBatch=\(explicit) hasOpen=\(initialPickedState.hasOpen))")
                    return false
                }
            } else {
                boundPickedBatchGen = nil
            }
        case .backgroundSilentWake, .foregroundEnteringBackground:
            boundPickedBatchGen = nil
        }
        let receiptTracksCurrentBatch = pickedBatchReceipt.map {
            $0.batchGeneration > 0 && $0.batchGeneration == initialPickedState.batchGeneration && (initialPickedState.hasOpen || context.hasOpenPicked || context.processingPicked)
        } ?? false
        let initialTrackedPickedGen: UInt64?
        if let boundPickedBatchGen {
            initialTrackedPickedGen = boundPickedBatchGen
        } else if origin == .foregroundUserAction, explicitPickedBatchGen != nil {
            initialTrackedPickedGen = nil
        } else if receiptTracksCurrentBatch {
            initialTrackedPickedGen = pickedBatchReceipt?.batchGeneration
        } else {
            initialTrackedPickedGen = (initialPickedState.hasOpen || context.hasOpenPicked || context.processingPicked) ? initialPickedState.batchGeneration : nil
        }
        let initialBaselinePickedFailed: Int
        if let receipt = pickedBatchReceipt,
           let trackedGen = initialTrackedPickedGen,
           receipt.batchGeneration == trackedGen {
            initialBaselinePickedFailed = receipt.baselineFailed
        } else if origin == .foregroundPicked, initialTrackedPickedGen != nil {
            initialBaselinePickedFailed = 0
        } else if let trackedGen = initialTrackedPickedGen,
                  let summary = initialPickedState.summary(forBatchGeneration: trackedGen) {
            initialBaselinePickedFailed = summary.failed
        } else {
            initialBaselinePickedFailed = 0
        }

        let identifier: String
        var retiredSubmittedIdToCancel: String?
        lock.lock()
        guard let t = target else {
            lock.unlock()
            return false
        }
        let engineCycle = t.engine.cycleSnapshot
        if engineCycle.settledGeneration > settledCycleGeneration {
            settledCycleGeneration = engineCycle.settledGeneration
        }
        guard isCycleAdmissibleLocked(requestedGeneration: cycleGeneration, engineCycle: engineCycle) else {
            lock.unlock()
            logger.log("continued task: rejected orphan submission (requestedGen=\(cycleGeneration.map(String.init) ?? "none") engineGen=\(engineCycle.generation) settled=\(engineCycle.settledGeneration) active=\(engineCycle.isActive))")
            return false
        }
        if let activeSession = active {
            let activeBatch = activeSession.trackedPickedBatchGeneration
            let incomingBatch = boundPickedBatchGen ?? initialTrackedPickedGen
            let batchConflict =
                (activeBatch != nil && incomingBatch != nil && activeBatch != incomingBatch)
                || (activeBatch != nil && origin == .foregroundPicked && boundPickedBatchGen != activeBatch)
            if batchConflict {
                let activeBatchDesc = activeBatch.map(String.init) ?? "none"
                let requestedBatchDesc = incomingBatch.map(String.init) ?? "none"
                lock.unlock()
                logger.log("continued task: rejected cross-batch rebind onto active session (activeBatch=\(activeBatchDesc) requestedBatch=\(requestedBatchDesc))")
                return false
            }
            if effectiveWorkScope == .includesAuto {
                activeSession.tracker.upgradeToIncludesAuto()
            }
            if let boundPickedBatchGen {
                if activeSession.trackedPickedBatchGeneration == nil {
                    activeSession.trackedPickedBatchGeneration = boundPickedBatchGen
                    activeSession.baselinePickedFailed = initialBaselinePickedFailed
                    retainTrackedBatchLocked(identifier: activeSession.identifier, batchGeneration: boundPickedBatchGen)
                } else if activeSession.trackedPickedBatchGeneration == boundPickedBatchGen {
                    activeSession.baselinePickedFailed = min(activeSession.baselinePickedFailed, initialBaselinePickedFailed)
                }
            }
            lock.unlock()
            return true
        }
        if let boundPickedBatchGen,
           let sameBatchLaunching = launching.values.first(where: { !$0.completion.isClosed && $0.trackedPickedBatchGeneration == boundPickedBatchGen }) {
            if effectiveWorkScope == .includesAuto {
                sameBatchLaunching.tracker.upgradeToIncludesAuto()
            }
            sameBatchLaunching.baselinePickedFailed = min(sameBatchLaunching.baselinePickedFailed, initialBaselinePickedFailed)
            lock.unlock()
            return true
        }
        if boundPickedBatchGen == nil,
           let compatibleLaunching = launching.values.first(where: {
               !$0.completion.isClosed
                   && ($0.trackedPickedBatchGeneration == nil || $0.trackedPickedBatchGeneration == initialTrackedPickedGen)
           }) {
            if effectiveWorkScope == .includesAuto {
                compatibleLaunching.tracker.upgradeToIncludesAuto()
            }
            lock.unlock()
            return true
        }
        if var existing = pending {
            let existingValid = isCycleAdmissibleLocked(requestedGeneration: existing.cycleGeneration, engineCycle: engineCycle)
                && isBoundPickedBatchValidLocked(existing, pickedState: initialPickedState, hasRealPickedState: initialPickedSnapshot.hasReal)
            let existingBatch = existing.trackedPickedBatchGeneration ?? existing.handoffPickedBatchGeneration
            let incomingBatch = boundPickedBatchGen ?? initialTrackedPickedGen
            let batchConflict =
                (existingBatch != nil && incomingBatch != nil && existingBatch != incomingBatch)
                || (existingBatch != nil && origin == .foregroundPicked && boundPickedBatchGen != existingBatch)
            let canCoalesce = existingValid && !batchConflict

            switch existing.state {
            case .submitting, .submitted:
                if canCoalesce {
                    if let requested = cycleGeneration {
                        existing.cycleGeneration = max(existing.cycleGeneration ?? 0, requested)
                    } else if engineCycle.generation > 0 {
                        existing.cycleGeneration = max(existing.cycleGeneration ?? 0, engineCycle.generation)
                    }
                    if effectiveWorkScope == .includesAuto {
                        existing.workScope = .includesAuto
                    }
                    if let boundPickedBatchGen {
                        if existing.trackedPickedBatchGeneration == nil {
                            existing.handoffPickedBatchGeneration = boundPickedBatchGen
                            existing.trackedPickedBatchGeneration = boundPickedBatchGen
                            existing.baselinePickedFailed = initialBaselinePickedFailed
                            retainTrackedBatchLocked(identifier: existing.identifier, batchGeneration: boundPickedBatchGen)
                        } else if existing.trackedPickedBatchGeneration == boundPickedBatchGen {
                            existing.handoffPickedBatchGeneration = boundPickedBatchGen
                            existing.baselinePickedFailed = min(existing.baselinePickedFailed, initialBaselinePickedFailed)
                        }
                    } else if existing.trackedPickedBatchGeneration == nil, let initialTrackedPickedGen {
                        existing.trackedPickedBatchGeneration = initialTrackedPickedGen
                        existing.baselinePickedFailed = initialBaselinePickedFailed
                        retainTrackedBatchLocked(identifier: existing.identifier, batchGeneration: initialTrackedPickedGen)
                    }
                    existing.maxTotalItems = max(existing.maxTotalItems, initialDisplay.totalItems, effectiveWorkScope == .pickedOnly ? (pickedBatchReceipt?.total ?? 0) : 0)
                    pending = existing
                    lock.unlock()
                    return true
                }
                let relevantOldPicked = relevantPickedSummaryLocked(
                    trackedBatchGeneration: existing.trackedPickedBatchGeneration,
                    pickedState: initialPickedState,
                    fallbackPicked: latestPicked,
                    hasRealPickedState: initialPickedSnapshot.hasReal
                )
                let effectiveOldCycle: FlowEngine.CycleSnapshot
                if existingBatch != nil && existingBatch != incomingBatch {
                    effectiveOldCycle = FlowEngine.CycleSnapshot(
                        generation: engineCycle.generation,
                        settledGeneration: engineCycle.settledGeneration,
                        isActive: false,
                        settledReason: .completed
                    )
                } else {
                    effectiveOldCycle = engineCycle
                }
                let outcomeOld = settledOutcomeLocked(
                    pending: existing,
                    relevantPicked: relevantOldPicked,
                    engineCycle: effectiveOldCycle,
                    canWrite: canWrite,
                    hasOpenPicked: initialPickedState.hasOpen
                )
                let dispositionOld = makeDispositionLocked(for: outcomeOld, pending: existing, relevantPicked: relevantOldPicked)
                recordCancelledPendingLocked(existing.identifier, disposition: dispositionOld)
                releaseTrackedBatchLocked(identifier: existing.identifier)
                if case .submitted = existing.state {
                    retiredSubmittedIdToCancel = existing.identifier
                } else {
                    supersededSubmittingCancels[existing.identifier] = "superseded_by_new_batch"
                }
                pending = nil
            case .cancelRequested(let disposition, let reason):
                if batchConflict || !existingValid {
                    recordCancelledPendingLocked(existing.identifier, disposition: disposition)
                    supersededSubmittingCancels[existing.identifier] = reason
                    releaseTrackedBatchLocked(identifier: existing.identifier)
                    pending = nil
                } else {
                    lock.unlock()
                    return false
                }
            }
        }
        identifier = makeIdentifier()
        let safeTotal = max(initialDisplay.totalItems, effectiveWorkScope == .pickedOnly ? (pickedBatchReceipt?.total ?? 0) : 0, 1)
        let trackedGen = cycleGeneration ?? (engineCycle.generation > 0 ? engineCycle.generation : nil)
        pending = PendingRequest(
            identifier: identifier,
            cycleGeneration: trackedGen,
            baselineSettledGeneration: engineCycle.settledGeneration,
            handoffPickedBatchGeneration: boundPickedBatchGen,
            trackedPickedBatchGeneration: initialTrackedPickedGen,
            baselinePickedFailed: initialBaselinePickedFailed,
            workScope: effectiveWorkScope,
            initialTotalItems: safeTotal,
            maxTotalItems: safeTotal,
            state: .submitting
        )
        retainTrackedBatchLocked(identifier: identifier, batchGeneration: initialTrackedPickedGen)
        lock.unlock()

        if let retiredId = retiredSubmittedIdToCancel {
            cancelIdentifier(retiredId)
            onReleaseSubmitted(retiredId)
            logger.log("continued task: cancelled superseded pending (\(retiredId))")
        }

        onRecordSubmitted(identifier)
        let copy = formatCopy(initialDisplay)
        let accepted: Bool
        do {
            accepted = try submitContinued(identifier, copy.title, copy.subtitle) { [weak self] handle in
                self?.handleLaunch(handle)
            }
        } catch {
            cleanupFailedSubmit(identifier: identifier)
            onReleaseSubmitted(identifier)
            logger.log("continued task: submit refused (\(error)); keeping grace fallback")
            return false
        }
        guard accepted else {
            cleanupFailedSubmit(identifier: identifier)
            onReleaseSubmitted(identifier)
            logger.log("continued task: unavailable or registration refused (\(identifier)); keeping grace fallback")
            return false
        }

        enum PostSubmitAction {
            case active
            case cancelNow(String)
            case alreadyHandled(launchedNormally: Bool)
        }
        let postCanWrite = snapshotCanWrite()
        let postPickedSnapshot = snapshotPickedState()
        let postPickedState = postPickedSnapshot.state
        let postAction: PostSubmitAction
        lock.lock()
        if let supersededReason = supersededSubmittingCancels.removeValue(forKey: identifier) {
            releaseTrackedBatchLocked(identifier: identifier)
            postAction = .cancelNow(supersededReason)
        } else if var p = pending, p.identifier == identifier {
            switch p.state {
            case .submitting:
                let currentCycle = target?.engine.cycleSnapshot ?? FlowEngine.CycleSnapshot(generation: 0, settledGeneration: 0, isActive: false)
                if currentCycle.settledGeneration > settledCycleGeneration {
                    settledCycleGeneration = currentCycle.settledGeneration
                }
                if !isPendingStillValidLocked(
                    p,
                    engineCycle: currentCycle,
                    pickedState: postPickedState,
                    hasRealPickedState: postPickedSnapshot.hasReal,
                    canWrite: postCanWrite
                ) {
                    pending = nil
                    let relevantPicked = relevantPickedSummaryLocked(
                        trackedBatchGeneration: p.trackedPickedBatchGeneration,
                        pickedState: postPickedState,
                        fallbackPicked: latestPicked,
                        hasRealPickedState: postPickedSnapshot.hasReal
                    )
                    let outcome = settledOutcomeLocked(
                        pending: p,
                        relevantPicked: relevantPicked,
                        engineCycle: currentCycle,
                        canWrite: postCanWrite,
                        hasOpenPicked: postPickedState.hasOpen
                    )
                    recordCancelledPendingLocked(
                        identifier,
                        disposition: makeDispositionLocked(for: outcome, pending: p, relevantPicked: relevantPicked)
                    )
                    releaseTrackedBatchLocked(identifier: identifier)
                    postAction = .cancelNow(postCanWrite ? "cycle_settled_during_submit" : "entitlement_blocked")
                } else {
                    p.state = .submitted
                    pending = p
                    autoReacquireOnForeground = false
                    postAction = .active
                }
            case .cancelRequested(let disposition, let reason):
                pending = nil
                recordCancelledPendingLocked(identifier, disposition: disposition)
                releaseTrackedBatchLocked(identifier: identifier)
                postAction = .cancelNow(reason)
            case .submitted:
                autoReacquireOnForeground = false
                postAction = .active
            }
        } else {
            if let liveLaunching = launching[identifier] {
                liveLaunching.launchedWhileSubmitting = false
            }
            if active?.identifier == identifier {
                active?.launchedWhileSubmitting = false
            }
            let wasCancelledBeforeReturn = cancelledBeforeSubmitReturn.contains(identifier)
            cancelledBeforeSubmitReturn.removeAll { $0 == identifier }
            let isLiveSession = (active?.identifier == identifier) || (launching[identifier] != nil)
            if isLiveSession {
                autoReacquireOnForeground = false
            } else {
                releaseTrackedBatchLocked(identifier: identifier)
            }
            postAction = .alreadyHandled(launchedNormally: !wasCancelledBeforeReturn)
        }
        lock.unlock()

        switch postAction {
        case .active:
            logger.log("continued task: submitted (\(identifier))")
            notifyStateChange()
            return true
        case .cancelNow(let reason):
            cancelIdentifier(identifier)
            onReleaseSubmitted(identifier)
            logger.log("continued task: post-submit cancelled (\(identifier) reason=\(reason))")
            notifyStateChange()
            return false
        case .alreadyHandled(let launchedNormally):
            if launchedNormally {
                logger.log("continued task: submitted and launched (\(identifier))")
            }
            notifyStateChange()
            return launchedNormally
        }
    }

    /// 引擎状态流回推细粒度进度至活跃持续后台任务句柄；若请求尚在 `pending` 阶段且引擎已结束/暂停/进入非接力等待态，立即撤单。
    public func updateProgress(view: EngineView, picked: PickedBatchSummary? = nil, now: Date = Date()) {
        let canWrite = snapshotCanWrite()
        let pickedSnapshot = snapshotPickedState()
        let livePickedState = pickedSnapshot.state
        let hasRealPicked = pickedSnapshot.hasReal
        let picked = picked?.continuedBatch
        let cancelReason = canWrite ? "engine_\(view.state.rawValue)" : "entitlement_blocked"

        let submittedIdToCancel: String?
        let deferredIdToLog: String?
        let activeSession: ActiveSession?
        let terminalActiveSession: ActiveSession?
        let terminalLaunchingSessions: [ActiveSession]
        let terminalActiveOutcome: ContinuedBackupOutcome?
        let terminalActiveReason: String?
        let activePickedSummary: PickedBatchSummary?
        lock.lock()
        latestView = view
        latestPicked = picked
        let engineSnap = target?.engine.cycleSnapshot
        if let snap = engineSnap, snap.settledGeneration > settledCycleGeneration {
            settledCycleGeneration = snap.settledGeneration
        }
        if !canWrite || view.state == .paused {
            autoReacquireOnForeground = false
        } else if view.state == .idle,
                  view.pending <= 0,
                  !livePickedState.hasOpen,
                  (picked?.open ?? 0) <= 0 {
            autoReacquireOnForeground = false
        }

        if var p = pending {
            if p.trackedPickedBatchGeneration == nil,
               (picked?.open ?? 0) > 0 || view.processingPicked || livePickedState.hasOpen {
                p.trackedPickedBatchGeneration = livePickedState.batchGeneration
                p.baselinePickedFailed = picked?.failed ?? livePickedState.summary?.continuedBatch?.failed ?? 0
                retainTrackedBatchLocked(identifier: p.identifier, batchGeneration: p.trackedPickedBatchGeneration)
            }
            let relevantPickedForPending = relevantPickedSummaryLocked(
                trackedBatchGeneration: p.trackedPickedBatchGeneration,
                pickedState: livePickedState,
                fallbackPicked: picked,
                hasRealPickedState: hasRealPicked
            )
            let snap = ContinuedBackupSnapshot.from(
                view: view,
                picked: relevantPickedForPending,
                includeSettledPicked: relevantPickedForPending != nil,
                scope: p.workScope
            )
            p.maxTotalItems = max(p.maxTotalItems, snap.totalItems)
            pending = p

            let pendingSettleReason = Self.effectiveSettleReason(
                cycleGeneration: p.cycleGeneration,
                baselineSettledGeneration: p.baselineSettledGeneration,
                engineCycle: engineSnap
            )
            let allowsPickedHandoff: Bool
            if canWrite,
               let boundBatch = p.handoffPickedBatchGeneration,
               !hasRealPicked || (livePickedState.batchGeneration == boundBatch && livePickedState.hasOpen),
               let engineSnap,
               engineSnap.generation > 0,
               engineSnap.settledGeneration == engineSnap.generation,
               p.cycleGeneration == nil || engineSnap.generation == p.cycleGeneration,
               pendingSettleReason == .backgroundInterrupted || pendingSettleReason == .waiting(.executionBlocked) {
                allowsPickedHandoff = true
            } else {
                allowsPickedHandoff = false
            }

            let cancelOutcome = ContinuedBackupPolicy.shouldCancelPending(
                view: view,
                hasOpenPicked: allowsPickedHandoff,
                trackedPicked: relevantPickedForPending,
                baselinePickedFailed: p.baselinePickedFailed,
                settleReason: pendingSettleReason,
                canWrite: canWrite,
                allowsPickedBackgroundHandoff: allowsPickedHandoff,
                hasOpenPickedForWaiting: livePickedState.hasOpen
            )
            latestViewTerminal = (cancelOutcome != nil)

            if active == nil, let outcome = cancelOutcome {
                let keepForQueuedNextGeneration: Bool
                if canWrite,
                   pendingSettleReason != .entitlementBlocked,
                   view.state != .paused,
                   isBoundPickedBatchValidLocked(p, pickedState: livePickedState, hasRealPickedState: hasRealPicked),
                   let pendingGen = p.cycleGeneration,
                   let engineSnap,
                   engineSnap.isActive,
                   engineSnap.settledGeneration < pendingGen {
                    keepForQueuedNextGeneration = true
                } else {
                    keepForQueuedNextGeneration = false
                }
                if !keepForQueuedNextGeneration {
                    if Self.isTransientNetworkInterrupt(outcome) {
                        autoReacquireOnForeground = true
                    } else if outcome == .completed || outcome == .pausedByUser {
                        autoReacquireOnForeground = false
                    }
                    let disposition = makeDispositionLocked(for: outcome, pending: p, relevantPicked: relevantPickedForPending)
                    switch p.state {
                    case .submitting:
                        p.state = .cancelRequested(disposition, reason: cancelReason)
                        pending = p
                        submittedIdToCancel = nil
                        deferredIdToLog = p.identifier
                    case .cancelRequested:
                        submittedIdToCancel = nil
                        deferredIdToLog = nil
                    case .submitted:
                        pending = nil
                        recordCancelledPendingLocked(p.identifier, disposition: disposition)
                        submittedIdToCancel = p.identifier
                        deferredIdToLog = nil
                        releaseTrackedBatchLocked(identifier: p.identifier)
                    }
                } else {
                    submittedIdToCancel = nil
                    deferredIdToLog = nil
                }
            } else {
                submittedIdToCancel = nil
                deferredIdToLog = nil
            }
        } else {
            let currentCycleSettleReason: FlowEngine.CycleSettleReason
            if let engineSnap, engineSnap.generation > 0, engineSnap.settledGeneration >= engineSnap.generation {
                currentCycleSettleReason = engineSnap.settledReason
            } else {
                currentCycleSettleReason = .none
            }
            latestViewTerminal = (ContinuedBackupPolicy.shouldCancelPending(
                view: view,
                hasOpenPicked: false,
                settleReason: currentCycleSettleReason,
                canWrite: canWrite,
                allowsPickedBackgroundHandoff: false,
                hasOpenPickedForWaiting: livePickedState.hasOpen
            ) != nil)
            submittedIdToCancel = nil
            deferredIdToLog = nil
        }

        let blockedLaunchingIds = launching.values.compactMap { s -> String? in
            if !canWrite { return s.identifier }
            let reason = Self.effectiveSettleReason(
                cycleGeneration: s.cycleGeneration,
                baselineSettledGeneration: s.baselineSettledGeneration,
                engineCycle: engineSnap
            )
            return reason == .entitlementBlocked ? s.identifier : nil
        }
        if let session = active {
            if session.trackedPickedBatchGeneration == nil,
               (picked?.open ?? 0) > 0 || view.processingPicked || livePickedState.hasOpen {
                session.trackedPickedBatchGeneration = livePickedState.batchGeneration
                session.baselinePickedFailed = picked?.failed ?? livePickedState.summary?.continuedBatch?.failed ?? 0
                retainTrackedBatchLocked(identifier: session.identifier, batchGeneration: session.trackedPickedBatchGeneration)
            }
            let activeSettleReason = Self.effectiveSettleReason(
                cycleGeneration: session.cycleGeneration,
                baselineSettledGeneration: session.baselineSettledGeneration,
                engineCycle: engineSnap
            )
            if !canWrite || activeSettleReason == .entitlementBlocked {
                activeSession = nil
                terminalActiveSession = session
                terminalLaunchingSessions = blockedLaunchingIds.compactMap { removeLaunchingSessionForAbortLocked($0) }
                terminalActiveOutcome = .failed(nil)
                terminalActiveReason = "entitlement_blocked"
                activePickedSummary = nil
            } else if view.state == .paused {
                activeSession = nil
                terminalActiveSession = session
                terminalLaunchingSessions = drainAllLaunchingSessionsForAbortLocked()
                terminalActiveOutcome = .pausedByUser
                terminalActiveReason = "user_pause"
                activePickedSummary = nil
            } else {
                activeSession = session
                terminalActiveSession = nil
                terminalLaunchingSessions = blockedLaunchingIds.compactMap { removeLaunchingSessionForAbortLocked($0) }
                terminalActiveOutcome = terminalLaunchingSessions.isEmpty ? nil : .failed(nil)
                terminalActiveReason = terminalLaunchingSessions.isEmpty ? nil : "entitlement_blocked"
                activePickedSummary = relevantPickedSummaryLocked(
                    trackedBatchGeneration: session.trackedPickedBatchGeneration,
                    pickedState: livePickedState,
                    fallbackPicked: picked,
                    hasRealPickedState: hasRealPicked
                )
            }
        } else if !blockedLaunchingIds.isEmpty {
            activeSession = nil
            terminalActiveSession = nil
            terminalLaunchingSessions = blockedLaunchingIds.compactMap { removeLaunchingSessionForAbortLocked($0) }
            terminalActiveOutcome = .failed(nil)
            terminalActiveReason = "entitlement_blocked"
            activePickedSummary = nil
        } else if view.state == .paused {
            activeSession = nil
            terminalActiveSession = nil
            terminalLaunchingSessions = drainAllLaunchingSessionsForAbortLocked()
            terminalActiveOutcome = terminalLaunchingSessions.isEmpty ? nil : .pausedByUser
            terminalActiveReason = terminalLaunchingSessions.isEmpty ? nil : "user_pause"
            activePickedSummary = nil
        } else {
            activeSession = nil
            terminalActiveSession = nil
            terminalLaunchingSessions = []
            terminalActiveOutcome = nil
            terminalActiveReason = nil
            activePickedSummary = nil
        }
        lock.unlock()

        if let id = submittedIdToCancel {
            cancelIdentifier(id)
            onReleaseSubmitted(id)
            logger.log("continued task: cancelled pending (\(id) reason=\(cancelReason))")
            notifyStateChange()
        } else if let id = deferredIdToLog {
            logger.log("continued task: deferred cancel until submit returns (\(id) reason=\(cancelReason))")
        }
        if let terminalActiveOutcome, let terminalActiveReason,
           terminalActiveSession != nil || !terminalLaunchingSessions.isEmpty {
            if let terminalActiveSession {
                finishSession(terminalActiveSession, outcome: terminalActiveOutcome, reason: terminalActiveReason)
            }
            for launchingSession in terminalLaunchingSessions {
                finishSession(launchingSession, outcome: terminalActiveOutcome, reason: terminalActiveReason)
            }
            if terminalActiveSession != nil {
                return
            }
        }
        if let activeSession {
            applyProgress(session: activeSession, view: view, picked: activePickedSummary, now: now)
        }
    }

    /// 回到前台 `.active` 时仅撤销陈旧的 `pending` 持续任务请求；
    /// 若当前轮次仍在活跃传输且 `pending` 明确归属于本轮，保留其配额以免回前台误撤。
    public func cancelStalePendingOnForeground(reason: String = "foreground_active") {
        let canWrite = snapshotCanWrite()
        let pickedSnapshot = snapshotPickedState()
        let livePickedState = pickedSnapshot.state
        let hasRealPicked = pickedSnapshot.hasReal
        let submittedId: String?
        let deferredId: String?
        let preservedId: String?
        lock.lock()
        guard var p = pending else {
            lock.unlock()
            return
        }
        let shouldPreserve: Bool
        if canWrite, let t = target {
            let engineCycle = t.engine.cycleSnapshot
            if engineCycle.settledGeneration > settledCycleGeneration {
                settledCycleGeneration = engineCycle.settledGeneration
            }
            let windowStatus = t.window.status
            let isRunning: Bool
            let hasActiveWork: Bool
            if let view = latestView {
                isRunning = view.state == .running
                hasActiveWork = IdleTimerInput.hasActiveTransferWork(view: view, hasOpenPicked: livePickedState.hasOpen)
            } else {
                isRunning = windowStatus.phase == .running
                hasActiveWork = windowStatus.current != nil
                    || windowStatus.fetching != nil
                    || windowStatus.processingPicked
                    || livePickedState.hasOpen
            }
            shouldPreserve = isRunning
                && hasActiveWork
                && isCycleAdmissibleLocked(requestedGeneration: p.cycleGeneration, engineCycle: engineCycle)
                && isBoundPickedBatchValidLocked(p, pickedState: livePickedState, hasRealPickedState: hasRealPicked)
        } else {
            shouldPreserve = false
        }
        if shouldPreserve {
            preservedId = p.identifier
            submittedId = nil
            deferredId = nil
        } else {
            preservedId = nil
            switch p.state {
            case .submitting:
                p.state = .cancelRequested(.returnedToForeground, reason: reason)
                pending = p
                submittedId = nil
                deferredId = p.identifier
            case .cancelRequested:
                submittedId = nil
                deferredId = nil
            case .submitted:
                pending = nil
                recordCancelledPendingLocked(p.identifier, disposition: .returnedToForeground)
                submittedId = p.identifier
                deferredId = nil
                releaseTrackedBatchLocked(identifier: p.identifier)
            }
        }
        lock.unlock()
        if let id = preservedId {
            logger.log("continued task: preserved active-round pending on foreground (\(id) reason=\(reason))")
        } else if let id = submittedId {
            cancelIdentifier(id)
            onReleaseSubmitted(id)
            logger.log("continued task: cancelled pending (\(id) reason=\(reason))")
            notifyStateChange()
        } else if let id = deferredId {
            logger.log("continued task: deferred cancel until submit returns (\(id) reason=\(reason))")
        }
    }

    /// 回到前台等场景撤销尚未启动的 `pending` 持续任务请求（不影响已拉起的活跃会话）。
    public func cancelPending(reason: String = "foreground") {
        let submittedId: String?
        lock.lock()
        guard var p = pending else {
            lock.unlock()
            return
        }
        switch p.state {
        case .submitting:
            p.state = .cancelRequested(.returnedToForeground, reason: reason)
            pending = p
            submittedId = nil
        case .cancelRequested:
            submittedId = nil
        case .submitted:
            pending = nil
            recordCancelledPendingLocked(p.identifier, disposition: .returnedToForeground)
            submittedId = p.identifier
            releaseTrackedBatchLocked(identifier: p.identifier)
        }
        lock.unlock()
        if let id = submittedId {
            cancelIdentifier(id)
            onReleaseSubmitted(id)
            logger.log("continued task: cancelled pending (\(id) reason=\(reason))")
            notifyStateChange()
        } else {
            logger.log("continued task: deferred cancel until submit returns (\(p.identifier) reason=\(reason))")
        }
    }

    /// 权限进入只读受限态时立即撤销挂起请求并收口活跃持续后台任务（严禁报 100% 完成）。
    public func cancelForEntitlementBlocked() {
        let pickedSnapshot = snapshotPickedState()
        let submittedId: String?
        let deferredId: String?
        let activeSession: ActiveSession?
        let launchingSessions: [ActiveSession]
        lock.lock()
        autoReacquireOnForeground = false
        if var p = pending {
            let relevantPicked = relevantPickedSummaryLocked(
                trackedBatchGeneration: p.trackedPickedBatchGeneration,
                pickedState: pickedSnapshot.state,
                fallbackPicked: latestPicked,
                hasRealPickedState: pickedSnapshot.hasReal
            )
            let disposition = makeDispositionLocked(for: .failed(nil), pending: p, relevantPicked: relevantPicked)
            switch p.state {
            case .submitting, .cancelRequested:
                p.state = .cancelRequested(disposition, reason: "entitlement_blocked")
                pending = p
                submittedId = nil
                deferredId = p.identifier
            case .submitted:
                pending = nil
                recordCancelledPendingLocked(p.identifier, disposition: disposition)
                submittedId = p.identifier
                deferredId = nil
                releaseTrackedBatchLocked(identifier: p.identifier)
            }
        } else {
            submittedId = nil
            deferredId = nil
        }
        activeSession = active
        launchingSessions = drainAllLaunchingSessionsForAbortLocked()
        lock.unlock()
        if let id = submittedId {
            cancelIdentifier(id)
            onReleaseSubmitted(id)
            logger.log("continued task: cancelled pending on entitlement read-only (\(id))")
            notifyStateChange()
        } else if let id = deferredId {
            logger.log("continued task: deferred entitlement read-only cancel until submit returns (\(id))")
        }
        if let activeSession {
            finishSession(activeSession, outcome: .failed(nil), reason: "entitlement_blocked")
        }
        for launchingSession in launchingSessions {
            finishSession(launchingSession, outcome: .failed(nil), reason: "entitlement_blocked")
        }
    }

    /// 用户主动暂停时撤销挂起请求，并将活跃持续后台任务干净收口（不报 `success: false` 红叹号）。
    public func finishForUserPause() {
        let pickedSnapshot = snapshotPickedState()
        let submittedId: String?
        let deferredId: String?
        let activeSession: ActiveSession?
        let launchingSessions: [ActiveSession]
        lock.lock()
        autoReacquireOnForeground = false
        if var p = pending {
            let relevantPicked = relevantPickedSummaryLocked(
                trackedBatchGeneration: p.trackedPickedBatchGeneration,
                pickedState: pickedSnapshot.state,
                fallbackPicked: latestPicked,
                hasRealPickedState: pickedSnapshot.hasReal
            )
            let disposition = makeDispositionLocked(for: .pausedByUser, pending: p, relevantPicked: relevantPicked)
            switch p.state {
            case .submitting, .cancelRequested:
                p.state = .cancelRequested(disposition, reason: "user_pause")
                pending = p
                submittedId = nil
                deferredId = p.identifier
            case .submitted:
                pending = nil
                recordCancelledPendingLocked(p.identifier, disposition: disposition)
                submittedId = p.identifier
                deferredId = nil
                releaseTrackedBatchLocked(identifier: p.identifier)
            }
        } else {
            submittedId = nil
            deferredId = nil
        }
        activeSession = active
        launchingSessions = drainAllLaunchingSessionsForAbortLocked()
        lock.unlock()
        if let id = submittedId {
            cancelIdentifier(id)
            onReleaseSubmitted(id)
            logger.log("continued task: cancelled pending on user pause (\(id))")
            notifyStateChange()
        } else if let id = deferredId {
            logger.log("continued task: deferred user pause cancel until submit returns (\(id))")
        }
        if let activeSession {
            finishSession(activeSession, outcome: .pausedByUser, reason: "user_pause")
        }
        for launchingSession in launchingSessions {
            finishSession(launchingSession, outcome: .pausedByUser, reason: "user_pause")
        }
    }

    /// 断开配对时撤掉挂起的持续后台请求并收口活跃会话。
    public func cancelAll() {
        let pickedSnapshot = snapshotPickedState()
        let submittedId: String?
        let activeSession: ActiveSession?
        let launchingSessions: [ActiveSession]
        lock.lock()
        autoReacquireOnForeground = false
        if var p = pending {
            let relevantPicked = relevantPickedSummaryLocked(
                trackedBatchGeneration: p.trackedPickedBatchGeneration,
                pickedState: pickedSnapshot.state,
                fallbackPicked: latestPicked,
                hasRealPickedState: pickedSnapshot.hasReal
            )
            let disposition = makeDispositionLocked(for: .failed(nil), pending: p, relevantPicked: relevantPicked)
            switch p.state {
            case .submitting, .cancelRequested:
                p.state = .cancelRequested(disposition, reason: "disconnect")
                pending = p
                submittedId = nil
            case .submitted:
                pending = nil
                recordCancelledPendingLocked(p.identifier, disposition: disposition)
                submittedId = p.identifier
                releaseTrackedBatchLocked(identifier: p.identifier)
            }
        } else {
            submittedId = nil
        }
        activeSession = active
        active = nil
        launchingSessions = drainAllLaunchingSessionsForAbortLocked()
        lock.unlock()
        if let id = submittedId {
            cancelIdentifier(id)
            onReleaseSubmitted(id)
            logger.log("continued task: cancelled pending (\(id))")
            notifyStateChange()
        }
        if let activeSession {
            activeSession.completion.complete(success: false, allowWhenExpired: true)
            logger.log("continued task: completed active as cancelled (\(activeSession.identifier))")
        }
        for launchingSession in launchingSessions {
            launchingSession.completion.complete(success: false, allowWhenExpired: true)
            logger.log("continued task: completed launching as cancelled (\(launchingSession.identifier))")
        }
    }

    /// 进程即将终止（如用户在活跃传输期间上滑关闭 App）：
    /// 必须全程同步执行（不经异步 `Task {}`），撤销未启动的 `pending` 请求、
    /// 对 `active` 与全部 `launching` 会话更新中性暂停文案（绝不推到 100% 或伪造完成）
    /// 并以 `success: true` 原子关闭租约与台账，避免系统在灵动岛残留黄色叹号；
    /// 严禁调用 `engine.pause()`、写 `paused = true` 或篡改 `OrderStore`/`PickedQueue` 未完成项。
    public func handleAppWillTerminate() {
        let submittedId: String?
        let deferredId: String?
        let activeSession: ActiveSession?
        let launchingSessions: [ActiveSession]
        lock.lock()
        if var p = pending {
            switch p.state {
            case .submitting, .cancelRequested:
                p.state = .cancelRequested(.returnedToForeground, reason: "app_will_terminate")
                pending = p
                submittedId = nil
                deferredId = p.identifier
            case .submitted:
                pending = nil
                recordCancelledPendingLocked(p.identifier, disposition: .returnedToForeground)
                releaseTrackedBatchLocked(identifier: p.identifier)
                submittedId = p.identifier
                deferredId = nil
            }
        } else {
            submittedId = nil
            deferredId = nil
        }
        activeSession = active
        active = nil
        launchingSessions = drainAllLaunchingSessionsForAbortLocked()
        lock.unlock()

        if let id = submittedId {
            cancelIdentifier(id)
            onReleaseSubmitted(id)
            logger.log("continued task: cancelled pending on app will terminate (\(id) reason=app_will_terminate)")
            notifyStateChange()
        } else if let id = deferredId {
            logger.log("continued task: deferred cancel until submit returns (\(id) reason=app_will_terminate)")
        }
        if let activeSession {
            finishSessionForAppWillTerminate(activeSession, phaseLabel: "active")
        }
        for launchingSession in launchingSessions {
            finishSessionForAppWillTerminate(launchingSession, phaseLabel: "launching")
        }
    }

    private func finishSessionForAppWillTerminate(_ session: ActiveSession, phaseLabel: String) {
        session.completion.complete(success: true, allowWhenExpired: true) { [formatCopy, logger] in
            if let display = session.tracker.terminalDisplay(for: .pausedByUser) {
                let copy = formatCopy(display)
                session.handle.updateTitle(copy.title, subtitle: copy.subtitle)
            }
            logger.log("continued task: terminated \(phaseLabel) cleanly (\(session.identifier) reason=app_will_terminate ok=true)")
        }
    }

    private func makeDispositionLocked(
        for outcome: ContinuedBackupOutcome,
        pending: PendingRequest,
        relevantPicked: PickedBatchSummary?
    ) -> PendingCancelDisposition {
        let snapshot: ContinuedBackupSnapshot
        if let view = latestView {
            snapshot = ContinuedBackupSnapshot.from(
                view: view,
                picked: relevantPicked,
                includeSettledPicked: relevantPicked != nil,
                scope: pending.workScope
            )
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

    private func recordCancelledBeforeSubmitReturnLocked(_ identifier: String) {
        if !cancelledBeforeSubmitReturn.contains(identifier) {
            cancelledBeforeSubmitReturn.append(identifier)
        }
        while cancelledBeforeSubmitReturn.count > Self.maxCancelledPendingHistory {
            cancelledBeforeSubmitReturn.removeFirst()
        }
    }

    private func removeLaunchingSessionForAbortLocked(_ identifier: String) -> ActiveSession? {
        guard let removed = launching.removeValue(forKey: identifier) else { return nil }
        if removed.launchedWhileSubmitting {
            recordCancelledBeforeSubmitReturnLocked(removed.identifier)
        }
        return removed
    }

    private func drainAllLaunchingSessionsForAbortLocked() -> [ActiveSession] {
        guard !launching.isEmpty else { return [] }
        let removed = Array(launching.values)
        launching.removeAll()
        for session in removed where session.launchedWhileSubmitting {
            recordCancelledBeforeSubmitReturnLocked(session.identifier)
        }
        return removed
    }

    private func sessionClosed(_ identifier: String) {
        lock.lock()
        if active?.identifier == identifier {
            active = nil
        }
        _ = removeLaunchingSessionForAbortLocked(identifier)
        releaseTrackedBatchLocked(identifier: identifier)
        lock.unlock()
        onReleaseSubmitted(identifier)
        notifyStateChange()
    }

    private func handleLaunch(_ handle: any ContinuedProcessingTaskHandle) {
        let canWrite = snapshotCanWrite()
        let pickedSnapshot = snapshotPickedState()
        let livePickedState = pickedSnapshot.state
        let hasRealPicked = pickedSnapshot.hasReal

        lock.lock()
        if let cancelledDisposition = cleanlyCancelledPending.removeValue(forKey: handle.identifier) {
            cleanlyCancelledOrder.removeAll { $0 == handle.identifier }
            if supersededSubmittingCancels.removeValue(forKey: handle.identifier) != nil {
                recordCancelledBeforeSubmitReturnLocked(handle.identifier)
            }
            releaseTrackedBatchLocked(identifier: handle.identifier)
            lock.unlock()
            finishCancelledPendingLaunch(handle, disposition: cancelledDisposition)
            return
        }
        guard let t = target, let p = pending, p.identifier == handle.identifier else {
            releaseTrackedBatchLocked(identifier: handle.identifier)
            lock.unlock()
            onReleaseSubmitted(handle.identifier)
            logger.log("continued task: launched without matching pending request (\(handle.identifier)); finishing")
            handle.setTaskCompleted(success: false)
            return
        }
        pending = nil
        if case .cancelRequested(let disposition, _) = p.state {
            recordCancelledBeforeSubmitReturnLocked(handle.identifier)
            releaseTrackedBatchLocked(identifier: handle.identifier)
            lock.unlock()
            finishCancelledPendingLaunch(handle, disposition: disposition)
            return
        }
        let engineCycle = t.engine.cycleSnapshot
        if engineCycle.settledGeneration > settledCycleGeneration {
            settledCycleGeneration = engineCycle.settledGeneration
        }
        if !isPendingStillValidLocked(
            p,
            engineCycle: engineCycle,
            pickedState: livePickedState,
            hasRealPickedState: hasRealPicked,
            canWrite: canWrite
        ) {
            if case .submitting = p.state {
                recordCancelledBeforeSubmitReturnLocked(handle.identifier)
            }
            let relevantPicked = relevantPickedSummaryLocked(
                trackedBatchGeneration: p.trackedPickedBatchGeneration,
                pickedState: livePickedState,
                fallbackPicked: latestPicked,
                hasRealPickedState: hasRealPicked
            )
            let outcome = settledOutcomeLocked(
                pending: p,
                relevantPicked: relevantPicked,
                engineCycle: engineCycle,
                canWrite: canWrite,
                hasOpenPicked: livePickedState.hasOpen
            )
            let disposition = makeDispositionLocked(for: outcome, pending: p, relevantPicked: relevantPicked)
            releaseTrackedBatchLocked(identifier: handle.identifier)
            lock.unlock()
            logger.log("continued task: rejected stale launch for settled cycle (\(handle.identifier) pendingGen=\(p.cycleGeneration.map(String.init) ?? "none") engineGen=\(engineCycle.generation) settled=\(engineCycle.settledGeneration) reason=\(engineCycle.settledReason) canWrite=\(canWrite))")
            finishCancelledPendingLaunch(handle, disposition: disposition)
            return
        }
        let tracker = ContinuedBackupProgressTracker(
            initialTotalItems: p.maxTotalItems,
            initialSessionHadPicked: p.trackedPickedBatchGeneration != nil,
            workScope: p.workScope,
            titleThrottleInterval: titleThrottleInterval
        )
        let completion = ContinuedCompletionOnce(handle: handle, window: t.window) { [weak self] id in
            self?.sessionClosed(id)
        }
        let launchedWhileSubmitting: Bool
        if case .submitting = p.state {
            launchedWhileSubmitting = true
        } else {
            launchedWhileSubmitting = false
        }
        let session = ActiveSession(
            identifier: handle.identifier,
            handle: handle,
            tracker: tracker,
            completion: completion,
            cycleGeneration: p.cycleGeneration,
            baselineSettledGeneration: p.baselineSettledGeneration,
            trackedPickedBatchGeneration: p.trackedPickedBatchGeneration,
            baselinePickedFailed: p.baselinePickedFailed,
            launchedWhileSubmitting: launchedWhileSubmitting
        )
        // 先挂在 launching 下直到 beforeOpen 回来并在 PickedQueue.lock + Controller.lock 同一线性化临界区内复验原批次 + 写资格 + 开窗 + 公布 active。
        launching[handle.identifier] = session
        let notifyOpened = onWindowOpened
        let beforeOpen = onBeforeOpenWindow
        let afterOpenValidation = onAfterOpenBoundaryValidation
        let beforeExpire = onBeforeExpireTask
        let afterExpire = onAfterExpireTask
        lock.unlock()

        beforeOpen()

        enum LaunchOpenDecision {
            case opened(EngineView?, PickedBatchSummary?)
            case alreadyClosed
            case deniedReadOnly
            case rejected(PendingCancelDisposition, String)
        }
        enum LockedOpenResult {
            case opened(EngineView?, PickedBatchSummary?)
            case alreadyClosed
            case deniedReadOnly
            case stale(FlowEngine.CycleSnapshot, PickedQueueState)
        }

        let decision: LaunchOpenDecision
        lock.lock()
        if session.completion.isClosed || launching[handle.identifier] !== session {
            _ = removeLaunchingSessionForAbortLocked(handle.identifier)
            if session.launchedWhileSubmitting {
                recordCancelledBeforeSubmitReturnLocked(handle.identifier)
            }
            releaseTrackedBatchLocked(identifier: handle.identifier)
            decision = .alreadyClosed
        } else if active != nil {
            _ = removeLaunchingSessionForAbortLocked(handle.identifier)
            let rejCanWrite = t.canWrite()
            let rejCycle = t.engine.cycleSnapshot
            if rejCycle.settledGeneration > settledCycleGeneration {
                settledCycleGeneration = rejCycle.settledGeneration
            }
            let rejPicked = t.readPickedState()
            let relevantPicked = relevantPickedSummaryLocked(
                trackedBatchGeneration: p.trackedPickedBatchGeneration,
                pickedState: rejPicked,
                fallbackPicked: latestPicked,
                hasRealPickedState: t.hasRealPickedState
            )
            let outcome = settledOutcomeLocked(
                pending: p,
                relevantPicked: relevantPicked,
                engineCycle: rejCycle,
                canWrite: rejCanWrite,
                hasOpenPicked: rejPicked.hasOpen
            )
            let disposition = makeDispositionLocked(for: outcome, pending: p, relevantPicked: relevantPicked)
            if session.launchedWhileSubmitting {
                recordCancelledBeforeSubmitReturnLocked(handle.identifier)
            }
            releaseTrackedBatchLocked(identifier: handle.identifier)
            decision = .rejected(disposition, "active=\(active?.identifier ?? "unknown")")
        } else {
            // 严禁在 withLockedPickedState 回调内调用 releaseTrackedBatchLocked（避免 PickedQueue.lock 非重入互锁）。
            var lockedResult: LockedOpenResult = .alreadyClosed
            t.withLockedPickedState { currentPicked in
                let liveCycle = t.engine.cycleSnapshot
                if liveCycle.settledGeneration > settledCycleGeneration {
                    settledCycleGeneration = liveCycle.settledGeneration
                }
                guard isPendingStillValidLocked(
                    p,
                    engineCycle: liveCycle,
                    pickedState: currentPicked,
                    hasRealPickedState: t.hasRealPickedState,
                    canWrite: true
                ) else {
                    lockedResult = .stale(liveCycle, currentPicked)
                    return
                }
                afterOpenValidation()
                switch completion.openWindowIfActive(canWrite: t.canWrite) {
                case .opened:
                    launching.removeValue(forKey: handle.identifier)
                    active = session
                    let snapshotView = latestView
                    let snapshotPicked = relevantPickedSummaryLocked(
                        trackedBatchGeneration: p.trackedPickedBatchGeneration,
                        pickedState: currentPicked,
                        fallbackPicked: latestPicked,
                        hasRealPickedState: t.hasRealPickedState
                    )
                    lockedResult = .opened(snapshotView, snapshotPicked)
                case .alreadyClosed:
                    launching.removeValue(forKey: handle.identifier)
                    lockedResult = .alreadyClosed
                case .deniedReadOnly:
                    launching.removeValue(forKey: handle.identifier)
                    lockedResult = .deniedReadOnly
                }
            }
            switch lockedResult {
            case .opened(let view, let pickedSummary):
                decision = .opened(view, pickedSummary)
            case .alreadyClosed:
                if session.launchedWhileSubmitting {
                    recordCancelledBeforeSubmitReturnLocked(handle.identifier)
                }
                releaseTrackedBatchLocked(identifier: handle.identifier)
                decision = .alreadyClosed
            case .deniedReadOnly:
                if session.launchedWhileSubmitting {
                    recordCancelledBeforeSubmitReturnLocked(handle.identifier)
                }
                releaseTrackedBatchLocked(identifier: handle.identifier)
                decision = .deniedReadOnly
            case .stale(let staleCycle, let stalePicked):
                _ = removeLaunchingSessionForAbortLocked(handle.identifier)
                let relevantPicked = relevantPickedSummaryLocked(
                    trackedBatchGeneration: p.trackedPickedBatchGeneration,
                    pickedState: stalePicked,
                    fallbackPicked: latestPicked,
                    hasRealPickedState: t.hasRealPickedState
                )
                let outcome = settledOutcomeLocked(
                    pending: p,
                    relevantPicked: relevantPicked,
                    engineCycle: staleCycle,
                    canWrite: true,
                    hasOpenPicked: stalePicked.hasOpen
                )
                let disposition = makeDispositionLocked(for: outcome, pending: p, relevantPicked: relevantPicked)
                if session.launchedWhileSubmitting {
                    recordCancelledBeforeSubmitReturnLocked(handle.identifier)
                }
                releaseTrackedBatchLocked(identifier: handle.identifier)
                decision = .rejected(disposition, "pendingGen=\(p.cycleGeneration.map(String.init) ?? "none") engineGen=\(staleCycle.generation) settled=\(staleCycle.settledGeneration) reason=\(staleCycle.settledReason) pickedBatch=\(stalePicked.batchGeneration)")
            }
        }
        lock.unlock()

        let snapshotView: EngineView?
        let snapshotPicked: PickedBatchSummary?
        switch decision {
        case .opened(let view, let picked):
            snapshotView = view
            snapshotPicked = picked
        case .alreadyClosed:
            logger.log("continued task: closed before execution window opened (\(handle.identifier))")
            return
        case .deniedReadOnly:
            logger.log("continued task: denied opening window in read-only state (\(handle.identifier))")
            finishSession(session, outcome: .failed(nil), reason: "entitlement_blocked")
            return
        case .rejected(let disposition, let detail):
            logger.log("continued task: rejected stale launch at open boundary (\(handle.identifier) \(detail))")
            finishCancelledLaunchingSession(session, disposition: disposition)
            return
        }

        let initialTotalUnits = Int64(max(p.maxTotalItems, 1)) * ContinuedBackupProgressTracker.unitsPerItem
        completion.performHandleUpdate {
            handle.progress.totalUnitCount = initialTotalUnits
            handle.progress.completedUnitCount = 0
            handle.setExpirationHandler { [weak self] in
                guard let win = completion.claimExpiration() else { return }
                self?.markNeedsAutoReacquireForSystemInterrupt(reason: "expired")
                self?.logger.log("continued task: expired (\(handle.identifier)); suspending without pausing")
                Task {
                    beforeExpire()
                    // 严禁调用 engine.pause()：claimExpiration() 已在到期回调返回前同步关闭本会话租约令牌，
                    // 此处仅通知引擎按最新租约并集收敛（若 cancelAll 已提前完成则不重复通知）。
                    if win.closedOwnLease && !completion.isDone {
                        await t.engine.onLeaseExpired()
                    }
                    // 后台 5 分钟配额自然到期属于系统正常时间片收口，报 success: true 避免灵动岛残留假性黄色叹号。
                    completion.complete(success: true, allowWhenExpired: true)
                    afterExpire()
                }
            }
        }

        if !completion.isClosed {
            notifyOpened?()
            notifyStateChange()
        }
        logger.log("continued task: launched (\(handle.identifier))")

        if let snapshotView, !completion.isClosed {
            applyProgress(session: session, view: snapshotView, picked: snapshotPicked, now: Date())
        }

        guard !completion.isClosed else { return }
        let monitor = Task { [weak self] in
            guard !completion.isExpired, !Task.isCancelled else { return }
            // 若原轮次此刻仍在收尾退出（如正在切向 .backgroundInterrupted 或 .waiting(.executionBlocked)），
            // 先等其完全落定到空闲并刷新 cycleSnapshot，再决定是否补发接力触发。
            await t.engine.awaitIdle()
            guard !completion.isExpired, !Task.isCancelled else { return }
            var triggeredHandoff = false
            // 若用户发起传输后立刻锁屏/切后台，`onAppBackground()` 可能早于 `handleLaunch` 打断在飞手选，
            // 或宽限期先到期转 `EXECUTION_BLOCKED`。此刻 `continuedTask` 窗口已打开（`allowsPickedInBackground == true`），
            // 补发触发无缝接力；若原轮次仍在跑，`FlowEngine.trigger` 会幂等合并，且若用户已主动暂停则不重启。
            if let boundBatch = p.handoffPickedBatchGeneration {
                let handoffPicked = t.readPickedState()
                let cycleNow = t.engine.cycleSnapshot
                let matchesOwningCycle: Bool
                if let requestedGen = p.cycleGeneration {
                    matchesOwningCycle = cycleNow.generation == requestedGen && cycleNow.settledGeneration == requestedGen
                } else {
                    matchesOwningCycle = cycleNow.generation > 0 && cycleNow.settledGeneration == cycleNow.generation
                }
                let canHandoffReason =
                    cycleNow.settledReason == .backgroundInterrupted
                    || cycleNow.settledReason == .waiting(.executionBlocked)
                if t.canWrite(),
                   matchesOwningCycle,
                   canHandoffReason,
                   handoffPicked.hasOpen,
                   handoffPicked.batchGeneration == boundBatch {
                    triggeredHandoff = await t.engine.triggerPickedHandoff(
                        forBatchGeneration: boundBatch,
                        expectedSettledCycleGeneration: cycleNow.generation,
                        isHandoffStillValid: { !completion.isClosed }
                    )
                    if triggeredHandoff, let controller = self {
                        let narrowedState = t.readPickedState()
                        let (isCurrentSession, narrowedPicked): (Bool, PickedBatchSummary?) = {
                            controller.lock.lock(); defer { controller.lock.unlock() }
                            guard controller.active?.identifier == session.identifier, !completion.isClosed else {
                                return (false, nil)
                            }
                            let targetGen = session.trackedPickedBatchGeneration ?? boundBatch
                            let summary = controller.relevantPickedSummaryLocked(
                                trackedBatchGeneration: targetGen,
                                pickedState: narrowedState,
                                fallbackPicked: controller.latestPicked,
                                hasRealPickedState: t.hasRealPickedState
                            ) ?? narrowedState.summary(forBatchGeneration: boundBatch) ?? handoffPicked.summary(forBatchGeneration: boundBatch)
                            return (true, summary)
                        }()
                        if isCurrentSession {
                            controller.applyNarrowedPickedOnly(session: session, picked: narrowedPicked, now: Date())
                        }
                    }
                }
            }
            if !triggeredHandoff,
               p.handoffPickedBatchGeneration == nil || p.workScope == .includesAuto,
               await t.engine.view.waitReason == .executionBlocked {
                guard !completion.isExpired, !Task.isCancelled else { return }
                let cycleNow = t.engine.cycleSnapshot
                let matchesOwningCycle: Bool
                if let requestedGen = p.cycleGeneration {
                    matchesOwningCycle = cycleNow.generation == requestedGen && cycleNow.settledGeneration == requestedGen
                } else {
                    matchesOwningCycle = cycleNow.generation > 0 && cycleNow.settledGeneration == cycleNow.generation
                }
                if t.canWrite(), matchesOwningCycle, cycleNow.settledReason == .waiting(.executionBlocked) {
                    triggeredHandoff = await t.engine.triggerContinuedHandoff(
                        expectedSettledCycleGeneration: cycleNow.generation,
                        isHandoffStillValid: { !completion.isClosed }
                    )
                }
            }
            if triggeredHandoff {
                guard !completion.isExpired, !Task.isCancelled else { return }
                await t.engine.awaitIdle()
            }
            guard !completion.isExpired, !Task.isCancelled else { return }
            let finalView = await t.engine.view
            guard !completion.isExpired, !Task.isCancelled else { return }
            let finalCycle = t.engine.cycleSnapshot
            let finalCanWrite = t.canWrite()
            let finalPickedState = t.readPickedState()
            let (baselineFailed, trackedSummary): (Int, PickedBatchSummary?) = {
                guard let self else {
                    let summary = session.trackedPickedBatchGeneration.flatMap {
                        t.hasRealPickedState ? finalPickedState.summary(forBatchGeneration: $0) : nil
                    }
                    return (session.baselinePickedFailed, summary)
                }
                self.lock.lock(); defer { self.lock.unlock() }
                let activeMatches = self.active?.identifier == session.identifier
                let gen = activeMatches ? self.active?.trackedPickedBatchGeneration : session.trackedPickedBatchGeneration
                let base = activeMatches ? (self.active?.baselinePickedFailed ?? session.baselinePickedFailed) : session.baselinePickedFailed
                let summary = self.relevantPickedSummaryLocked(
                    trackedBatchGeneration: gen,
                    pickedState: finalPickedState,
                    fallbackPicked: self.latestPicked,
                    hasRealPickedState: t.hasRealPickedState
                )
                return (base, summary)
            }()
            let finalSettleReason = Self.effectiveSettleReason(
                cycleGeneration: session.cycleGeneration,
                baselineSettledGeneration: session.baselineSettledGeneration,
                engineCycle: finalCycle
            )
            let outcome = ContinuedBackupPolicy.outcome(
                for: finalView,
                trackedPicked: trackedSummary,
                baselinePickedFailed: baselineFailed,
                settleReason: finalSettleReason,
                canWrite: finalCanWrite,
                hasOpenPicked: finalPickedState.hasOpen
            )
            self?.finishSession(session, outcome: outcome, reason: "engine_\(finalView.state.rawValue)")
        }
        completion.attachMonitor(monitor)
    }

    private func finishCancelledPendingLaunch(
        _ handle: any ContinuedProcessingTaskHandle,
        disposition: PendingCancelDisposition
    ) {
        onReleaseSubmitted(handle.identifier)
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
            if outcome != .pausedByUser,
               let display = ContinuedBackupDisplay.terminal(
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

    private func finishCancelledLaunchingSession(
        _ session: ActiveSession,
        disposition: PendingCancelDisposition
    ) {
        let success: Bool
        switch disposition {
        case .returnedToForeground:
            success = true
        case .outcome(let outcome, _, _, _):
            success = outcome.taskSucceeded
        }
        session.completion.complete(success: success, allowWhenExpired: false) { [formatCopy, logger] in
            if case .outcome(let outcome, let totalItems, let currentItemIndex, let percent) = disposition {
                if outcome == .completed {
                    let units = Int64(max(totalItems, 1)) * ContinuedBackupProgressTracker.unitsPerItem
                    session.handle.progress.totalUnitCount = units
                    session.handle.progress.completedUnitCount = units
                }
                if outcome != .pausedByUser,
                   let display = ContinuedBackupDisplay.terminal(
                    for: outcome,
                    totalItems: totalItems,
                    currentItemIndex: currentItemIndex,
                    percent: percent
                ) {
                    let copy = formatCopy(display)
                    session.handle.updateTitle(copy.title, subtitle: copy.subtitle)
                }
            }
            logger.log("continued task: rejected at open boundary (\(session.identifier) ok=\(success))")
        }
    }

    private func finishSession(_ session: ActiveSession, outcome: ContinuedBackupOutcome, reason: String) {
        let success = outcome.taskSucceeded
        lock.lock()
        if Self.isTransientNetworkInterrupt(outcome) {
            autoReacquireOnForeground = true
        } else if outcome == .completed || outcome == .pausedByUser {
            autoReacquireOnForeground = false
        }
        lock.unlock()
        session.completion.complete(success: success, allowWhenExpired: false) { [formatCopy, logger] in
            if outcome != .pausedByUser {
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
            }
            logger.log("continued task: finished (\(session.identifier) reason=\(reason) ok=\(success))")
        }
    }

    private func applyNarrowedPickedOnly(session: ActiveSession, picked: PickedBatchSummary?, now: Date) {
        session.completion.performHandleUpdate {
            let update = session.tracker.narrowToPickedOnly(picked: picked, now: now)
            session.handle.progress.totalUnitCount = update.totalUnitCount
            session.handle.progress.completedUnitCount = update.completedUnitCount
            if update.shouldUpdateTitle {
                let copy = formatCopy(update.display)
                session.handle.updateTitle(copy.title, subtitle: copy.subtitle)
            }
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
