// 「保存到相册」去重记录（内容哈希 → 相册 localIdentifier）。
// 放在不进备份的存储根内、断开时清除，避免 localIdentifier 跨机迁移及残留记录。
import Foundation

public struct SavedToGalleryEntry: Codable, Equatable, Sendable {
    public let localIdentifier: String
    public let savedAtEpochMs: Int64?

    public init(localIdentifier: String, savedAtEpochMs: Int64? = nil) {
        self.localIdentifier = localIdentifier
        self.savedAtEpochMs = savedAtEpochMs
    }

    private enum CodingKeys: String, CodingKey {
        case localIdentifier
        case savedAtEpochMs
    }

    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let legacyId = try? single.decode(String.self) {
            self.localIdentifier = legacyId
            self.savedAtEpochMs = nil
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.localIdentifier = try container.decode(String.self, forKey: .localIdentifier)
        self.savedAtEpochMs = try container.decodeIfPresent(Int64.self, forKey: .savedAtEpochMs)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(localIdentifier, forKey: .localIdentifier)
        try container.encodeIfPresent(savedAtEpochMs, forKey: .savedAtEpochMs)
    }
}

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

    /// 所在存储根目录（供同目录单槽预登记等非核心状态复用，不引入额外路径依赖）。
    public var storageDirectory: URL {
        url.deletingLastPathComponent()
    }

    public func allEntries() -> [String: SavedToGalleryEntry] {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        guard let raw = JSONFile.read([String: SavedToGalleryEntry].self, url, logger: logger) else { return [:] }
        var normalized: [String: SavedToGalleryEntry] = [:]
        normalized.reserveCapacity(raw.count)
        for (hash, entry) in raw {
            normalized[hash.lowercased()] = entry
        }
        return normalized
    }

    public func entry(for hash: String) -> SavedToGalleryEntry? {
        let lower = hash.lowercased()
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        guard let map = JSONFile.read([String: SavedToGalleryEntry].self, url, logger: logger) else { return nil }
        return map[lower] ?? map[hash] ?? map.first(where: { $0.key.lowercased() == lower })?.value
    }

    public func localIdentifier(for hash: String) -> String? {
        entry(for: hash)?.localIdentifier
    }

    public func remember(hash: String, localIdentifier: String, savedAtEpochMs: Int64? = nil) throws {
        let epochMs = savedAtEpochMs ?? Int64(Date().timeIntervalSince1970 * 1000)
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        var map = JSONFile.read([String: SavedToGalleryEntry].self, url, logger: logger) ?? [:]
        let key = hash.lowercased()
        for existing in map.keys where existing.lowercased() == key && existing != key {
            map.removeValue(forKey: existing)
        }
        map[key] = SavedToGalleryEntry(localIdentifier: localIdentifier, savedAtEpochMs: epochMs)
        try JSONFile.write(map, url)
    }

    /// 读时自愈 / M3 释放空间：按单个内容 hash 抹除去重记录（大小写不敏感）。
    @discardableResult
    public func remove(hash: String) throws -> Bool {
        try remove(hashes: [hash]) > 0
    }

    /// 批量解绑（M3 移入回收站后调用）：一次事务抹除多个内容 hash 的去重记录并返回删除条数。
    @discardableResult
    public func remove(hashes: Set<String>) throws -> Int {
        guard !hashes.isEmpty else { return 0 }
        let normalizedTargets = Set(hashes.map { $0.lowercased() })
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        guard var map = JSONFile.read([String: SavedToGalleryEntry].self, url, logger: logger), !map.isEmpty else { return 0 }
        var removed = 0
        for existing in Array(map.keys) where normalizedTargets.contains(existing.lowercased()) {
            map.removeValue(forKey: existing)
            removed += 1
        }
        guard removed > 0 else { return 0 }
        try JSONFile.write(map, url)
        return removed
    }

    /// 精准解绑（`INV-7` / Item 11）：仅删除 `(hash, localIdentifier)` 同时匹配的存回记录；
    /// 若磁盘映射指向同哈希的另一存活系统相册副本，完整保留该映射。
    @discardableResult
    public func removeMatching(entries: [(hash: String, localIdentifier: String)]) throws -> Int {
        guard !entries.isEmpty else { return 0 }
        var idsByHash: [String: Set<String>] = [:]
        for item in entries {
            let h = item.hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let id = item.localIdentifier
            guard !h.isEmpty, !id.isEmpty else { continue }
            idsByHash[h, default: []].insert(id)
        }
        guard !idsByHash.isEmpty else { return 0 }

        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        guard var map = JSONFile.read([String: SavedToGalleryEntry].self, url, logger: logger), !map.isEmpty else {
            return 0
        }
        var removed = 0
        for existing in Array(map.keys) {
            let lower = existing.lowercased()
            guard let targetIds = idsByHash[lower],
                  let entry = map[existing],
                  targetIds.contains(entry.localIdentifier) else {
                continue
            }
            map.removeValue(forKey: existing)
            removed += 1
        }
        guard removed > 0 else { return 0 }
        try JSONFile.write(map, url)
        return removed
    }

    /// 原子条件删除：仅当磁盘记录仍存在且全部匹配预期 `localIdentifier` 时才执行抹除，避免并发重存竞态覆盖新映射。
    @discardableResult
    public func removeIfMatching(hash: String, expectedLocalIdentifier: String) throws -> Bool {
        let normalizedTarget = hash.lowercased()
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        guard var map = JSONFile.read([String: SavedToGalleryEntry].self, url, logger: logger), !map.isEmpty else {
            return false
        }
        let matchingKeys = map.keys.filter { $0.lowercased() == normalizedTarget }
        guard !matchingKeys.isEmpty else { return false }
        guard matchingKeys.allSatisfy({ map[$0]?.localIdentifier == expectedLocalIdentifier }) else {
            return false
        }
        for key in matchingKeys {
            map.removeValue(forKey: key)
        }
        try JSONFile.write(map, url)
        return true
    }

    /// 删旧版本留在 UserDefaults 里的那份。
    public static func removeLegacyDefaults(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: legacyDefaultsKey)
    }
}
