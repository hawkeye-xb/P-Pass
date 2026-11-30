// 「自动备份」规则开关：未存过值时按当前真实状态初始化一次，之后以存盘值为准（权限被收回时不改写偏好）。
import Foundation

public final class AutoBackupRulePrefs: @unchecked Sendable {
    public static let fileName = "auto_backup_rule.json"
    private let url: URL
    private let logger: CoreLogger

    public init(directory: URL, logger: CoreLogger = NoopLogger()) {
        url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
    }

    /// 存下的值；从未存过（或文件损坏）= nil。
    public func stored() -> Bool? {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        return JSONFile.readObject(url, logger: logger)?.bool("enabled")
    }

    /// 没存过值才用 [current] 初始化并落盘；已有值不被覆盖。返回生效的值。
    @discardableResult
    public func initIfAbsent(current: Bool) -> Bool {
        if let v = stored() { return v }
        try? set(current)
        return current
    }

    public func set(_ enabled: Bool) throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        try JSONFile.write(["enabled": enabled], url)
    }
}
