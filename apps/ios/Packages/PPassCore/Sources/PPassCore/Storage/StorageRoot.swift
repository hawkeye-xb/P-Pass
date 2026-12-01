// 存储根固定放 App 私有容器（Application Support/PPass）。
// 不能放 App Group 共享容器：provider/redb 持有的文件锁若落在共享容器，进程挂起时会被系统以 0xdead10cc 终止。
import Foundation

/// 日志出口。核心不直接碰 OSLog（host 单测要能截获每一行）。
public protocol CoreLogger: Sendable {
    func log(_ message: String)
}

/// 什么都不记（测试里不关心日志的地方用）。
public struct NoopLogger: CoreLogger {
    public init() {}
    public func log(_ message: String) {}
}

public struct StorageRoot: Equatable, Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// 解析存储根：[appPrivateDirectory]（通常是 Application Support）下的 [subdirectory]，不存在就建。
    /// 目录统一设为 `completeUntilFirstUserAuthentication` 且排除备份，保证首次解锁后夜间锁屏后台可写盘。
    public static func resolve(
        appPrivateDirectory: URL,
        subdirectory: String = "PPass",
        fileManager: FileManager = .default,
        logger: CoreLogger
    ) throws -> StorageRoot {
        let url = appPrivateDirectory.appendingPathComponent(subdirectory, isDirectory: true)
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true, attributes: protection)
        applyFileProtection(url, fileManager: fileManager, logger: logger)
        logger.log("storage: using app container \(url.path)")
        excludeFromBackup(url, logger)
        return StorageRoot(url: url)
    }

    private static func applyFileProtection(_ url: URL, fileManager: FileManager, logger: CoreLogger) {
        do {
            try fileManager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        } catch {
            logger.log("storage: could not set file protection on \(url.lastPathComponent): \(error)")
        }
    }

    /// 整个存储根不进 iCloud / Finder 备份、不随换机迁移（设在目录上以免原子写新文件丢失属性；真正兜底靠 [DeviceIdentity]）。
    static func excludeFromBackup(_ url: URL, _ logger: CoreLogger) {
        var dir = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try dir.setResourceValues(values)
            let readBack = try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            logger.log("storage: \(url.lastPathComponent) excluded from backup = \(readBack.map(String.init(describing:)) ?? "unknown")")
        } catch {
            logger.log("storage: could not exclude \(url.lastPathComponent) from backup: \(error)")
        }
    }
}
