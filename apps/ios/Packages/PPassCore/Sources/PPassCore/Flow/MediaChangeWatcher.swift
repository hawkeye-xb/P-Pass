// 前台相册变化监听（iOS 后台无相册变化唤醒，后台新增靠回前台补捞与周期任务兜底）。
import Foundation

/// 相册变化的来源。生产是 `PHPhotoLibraryChangeObserver`，测试里换成假的。`onChange` 可能在任意线程上被调用。
public protocol MediaChangeSource: AnyObject {
    func start(_ onChange: @escaping @Sendable () -> Void)
    func stop()
}

public final class MediaChangeWatcher: @unchecked Sendable {
    private let source: MediaChangeSource
    private let unavailableReason: @Sendable () -> String?
    private let onChange: @Sendable () -> Void
    private let logger: CoreLogger
    private let lock = NSLock()
    private var registration: Int?
    private var generation = 0
    private var lastLoggedReason: String?

    /// - Parameters:
    ///   - unavailableReason: 现在为什么不该监听（未配对 / 相册没授权……）；nil = 可以监听。
    ///   - onChange: 一次变化通知（已排除旧注册的在途回调）。
    public init(source: MediaChangeSource, unavailableReason: @escaping @Sendable () -> String?,
                onChange: @escaping @Sendable () -> Void, logger: CoreLogger) {
        self.source = source
        self.unavailableReason = unavailableReason
        self.onChange = onChange
        self.logger = logger
    }

    public var isRegistered: Bool { lock.lock(); defer { lock.unlock() }; return registration != nil }

    /// 注册（幂等：已注册直接返回 true）。条件不满足不注册、返回 false，并把原因记进日志（同一原因只记一次）。
    @discardableResult
    public func start() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if registration != nil { return true }
        if let reason = unavailableReason() {
            if lastLoggedReason != reason { logger.log("media-change: observer not registered: \(reason)") }
            lastLoggedReason = reason
            return false
        }
        lastLoggedReason = nil
        generation += 1
        let mine = generation
        registration = mine
        source.start { [weak self] in self?.fire(registration: mine) }
        logger.log("media-change: observer registered")
        return true
    }

    /// 注销（断开清单的 `stopMediaChangeObserver`）。没注册时不动 source。
    public func stop() {
        lock.lock(); defer { lock.unlock() }
        guard registration != nil else { return }
        registration = nil
        source.stop()
        logger.log("media-change: observer unregistered")
    }

    private func fire(registration mine: Int) {
        lock.lock()
        let live = registration == mine
        lock.unlock()
        if live { onChange() }
    }
}

/// 一次相册变化处理：先重算首页计数（不依赖前后台），若在前台再触发 FOREGROUND_MEDIA_CHANGE。
public struct ForegroundMediaChange: Sendable {
    private let isForeground: @Sendable () -> Bool
    private let recount: @Sendable () async -> Void
    private let trigger: @Sendable (TriggerReason) async -> Void
    private let logger: CoreLogger

    public init(isForeground: @escaping @Sendable () -> Bool, recount: @escaping @Sendable () async -> Void,
                trigger: @escaping @Sendable (TriggerReason) async -> Void, logger: CoreLogger = NoopLogger()) {
        self.isForeground = isForeground
        self.recount = recount
        self.trigger = trigger
        self.logger = logger
    }

    public func handle() async {
        await recount()
        guard isForeground() else {
            logger.log("media-change: not foreground, recount only")
            return
        }
        logger.log("media-change: trigger \(TriggerReason.foregroundMediaChange.rawValue)")
        await trigger(.foregroundMediaChange)
    }
}
