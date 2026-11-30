import Foundation

/// 进程启动来源：init 时 `applicationState` 不可靠，由首个真实入口（前台 active 或后台任务回调）记录一次。
public final class LaunchOriginRecorder: @unchecked Sendable {
    public static let shared = LaunchOriginRecorder()

    private let lock = NSLock()
    private var recorded = false

    public init() {}

    /// 场景第一次变成 active。
    public func foregroundReached(logger: CoreLogger) {
        record("foreground", logger: logger)
    }

    /// 后台任务回调先到（短任务 / 长任务），[identifier] 为任务标识。
    public func backgroundTaskReached(identifier: String, logger: CoreLogger) {
        record("background (\(identifier))", logger: logger)
    }

    private func record(_ origin: String, logger: CoreLogger) {
        lock.lock()
        let first = !recorded
        recorded = true
        lock.unlock()
        if first { logger.log("launch origin: \(origin)") }
    }
}
