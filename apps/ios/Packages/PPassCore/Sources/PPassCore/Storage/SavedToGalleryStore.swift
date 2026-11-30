// 「保存到相册」去重记录（内容哈希 → 相册 localIdentifier）。
// 放在不进备份的存储根内、断开时清除，避免 localIdentifier 跨机迁移及残留记录。
import Foundation

public struct SavedToGalleryStore: Sendable {
    public static let fileName = "saved_to_gallery.json"
    /// 旧版本 UserDefaults 键：启动时清理。
    public static let legacyDefaultsKey = "ppass.saved_to_gallery"

    private let url: URL
    private let logger: CoreLogger

    public init(directory: URL, logger: CoreLogger = NoopLogger()) {
        self.url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
    }

    public func localIdentifier(for hash: String) -> String? {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        return JSONFile.read([String: String].self, url, logger: logger)?[hash]
    }

    public func remember(hash: String, localIdentifier: String) throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        var map = JSONFile.read([String: String].self, url, logger: logger) ?? [:]
        map[hash] = localIdentifier
        try JSONFile.write(map, url)
    }

    /// 删旧版本留在 UserDefaults 里的那份。
    public static func removeLegacyDefaults(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: legacyDefaultsKey)
    }
}
