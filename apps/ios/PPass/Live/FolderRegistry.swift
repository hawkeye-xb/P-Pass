// 目录来源注册表：保存目录书签与 opaque itemId ↔ 相对路径映射；书签与路径只留本机私有容器，不写日志或上行协议。
import Foundation
import PPassCore

struct FolderSourceError: Error {
    let reason: String
}

struct FolderRecord: Codable, Equatable {
    /// 稳定 UUID（移除后由 removedIds 防复用）。
    var id: String
    var displayName: String
    var bookmark: Data
    var status: String
    var items: [String: String]

    init(id: String, displayName: String, bookmark: Data, status: String = "registered", items: [String: String] = [:]) {
        self.id = id
        self.displayName = displayName
        self.bookmark = bookmark
        self.status = status
        self.items = items
    }
}

struct FolderRoot {
    let url: URL
    let record: FolderRecord
}

/// 第三方共享容器末段固定为 Documents，需在安全作用域内读系统本地化应用显示名（显示名不进日志）。
enum FolderDisplayName {
    static func resolve(
        url: URL,
        fallback: String,
        localizedNameProvider: (URL) -> String? = { target in
            (try? target.resourceValues(forKeys: [.localizedNameKey]))?.localizedName
        }
    ) -> String {
        let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLast = url.lastPathComponent
        if !trimmedFallback.isEmpty,
           trimmedFallback.caseInsensitiveCompare("Documents") != .orderedSame,
           trimmedFallback != rawLast {
            return trimmedFallback
        }
        if let localized = localizedNameProvider(url)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !localized.isEmpty,
           localized.caseInsensitiveCompare("Documents") != .orderedSame {
            return localized
        }
        if !trimmedFallback.isEmpty {
            return trimmedFallback
        }
        return rawLast.isEmpty ? "Documents" : rawLast
    }
}

enum FolderBookmarks {
    static var freshBookmark: @Sendable (URL) -> Data? = { url in
        try? url.bookmarkData(options: [], includingResourceValuesForKeys: [.localizedNameKey], relativeTo: nil)
    }

    /// 解析书签：stale 时在当前授权内原子重建；失败保留旧书签并标 recoveryUnverified（根可达性由调用方在 scope 内检查）。
    static func resolve(_ record: FolderRecord, registry: FolderRegistry, logger: CoreLogger, forceStale: Bool = false) throws -> FolderRoot {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: record.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            throw FolderSourceError(reason: "bookmark unreadable")
        }
        if forceStale { stale = true }
        var updated = record
        if stale {
            let opened = url.startAccessingSecurityScopedResource()
            defer { if opened { url.stopAccessingSecurityScopedResource() } }
            let accessible = opened || FileManager.default.fileExists(atPath: url.path)
            if accessible, let fresh = Self.freshBookmark(url) {
                updated.bookmark = fresh
                updated.status = "registered"
                if registry.upsert(updated) {
                    logger.log("folder \(record.id): stale bookmark rebuilt and replaced atomically")
                } else {
                    // 落盘失败时内存状态同步回退，避免重启后与盘上不一致
                    updated.status = "recoveryUnverified"
                    registry.upsert(updated)
                    logger.log("folder \(record.id): rebuild ok but persist failed; recovery unverified")
                }
            } else {
                // 替换失败保留旧书签，不能先毁掉旧书签
                updated.status = "recoveryUnverified"
                _ = registry.upsert(updated)
                logger.log("folder \(record.id): stale bookmark rebuild failed; old bookmark kept, recovery unverified")
            }
        }
        return FolderRoot(url: url, record: updated)
    }

    static func withScope<T>(_ url: URL, _ body: (URL) async throws -> T) async throws -> T {
        let opened = url.startAccessingSecurityScopedResource()
        defer { if opened { url.stopAccessingSecurityScopedResource() } }
        return try await body(url)
    }
}

/// 相对路径规范化：拒绝绝对路径与 `..`，按字节判等以与 mediaId 保持一致。
enum FolderPaths {
    static func normalize(_ raw: String) throws -> String {
        guard !raw.hasPrefix("/") else { throw FolderSourceError(reason: "absolute path rejected") }
        var parts: [String] = []
        for part in raw.split(separator: "/", omittingEmptySubsequences: true) {
            let p = String(part)
            if p == "." { continue }
            if p == ".." { throw FolderSourceError(reason: "parent segment rejected") }
            parts.append(p)
        }
        guard !parts.isEmpty else { throw FolderSourceError(reason: "empty path") }
        return parts.joined(separator: "/")
    }

    /// 按 UTF-8 字节判等，避免 Swift String 把组合字符与预组合字符判等。
    static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
}

/// 来源注册表（单文件原子写，一个进程一个实例）。
final class FolderRegistry: @unchecked Sendable {
    private let fileURL: URL
    private let logger: CoreLogger
    private let lock = NSLock()
    private var sources: [String: FolderRecord]
    private var removedIds: Set<String>

    init(directory: URL, logger: CoreLogger) {
        fileURL = directory.appendingPathComponent("folder-sources.json")
        self.logger = logger
        let json = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(Persisted.self, from: $0) }
        sources = json?.sources ?? [:]
        removedIds = Set(json?.removedIds ?? [])
    }

    private struct Persisted: Codable {
        var sources: [String: FolderRecord]
        var removedIds: [String]
        init(sources: [String: FolderRecord], removedIds: Set<String>) {
            self.sources = sources
            self.removedIds = removedIds.sorted()
        }
    }

    @discardableResult
    private func persistLocked() -> Bool {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(Persisted(sources: sources, removedIds: removedIds)).write(to: fileURL, options: .atomic)
            return true
        } catch {
            logger.log("folder registry: persist failed (\(error.localizedDescription))")
            return false
        }
    }

    @discardableResult
    func upsert(_ record: FolderRecord) -> Bool {
        lock.lock(); defer { lock.unlock() }
        sources[record.id] = record
        return persistLocked()
    }

    func record(id: String) -> FolderRecord? {
        lock.lock(); defer { lock.unlock() }
        return sources[id]
    }

    func allRecords() -> [FolderRecord] {
        lock.lock(); defer { lock.unlock() }
        return sources.values.sorted { $0.id < $1.id }
    }

    @discardableResult
    func addFolder(at url: URL, displayName: String) throws -> String {
        let bookmark: Data
        do {
            bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: [.localizedNameKey], relativeTo: nil)
        } catch {
            // 用户目录名不进日志
            logger.log("folder registry: bookmark creation failed: \(error.localizedDescription)")
            throw FolderSourceError(reason: "bookmark creation failed")
        }
        lock.lock()
        let id = UUID().uuidString.lowercased()
        sources[id] = FolderRecord(id: id, displayName: displayName, bookmark: bookmark)
        let persisted = persistLocked()
        if !persisted {
            sources.removeValue(forKey: id)
            lock.unlock()
            throw FolderSourceError(reason: "bookmark save failed")
        }
        lock.unlock()
        return id
    }

    func removeFolder(id: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard let record = sources.removeValue(forKey: id) else { return }
        removedIds.insert(id)
        guard persistLocked() else {
            sources[id] = record
            removedIds.remove(id)
            throw FolderSourceError(reason: "remove save failed")
        }
    }

    /// 原子换书签（保留 sourceId 与映射；历史存成 Documents 时可恢复真实名称）。失败保留旧书签。
    func reauthorize(id: String, at url: URL, displayName: String? = nil) throws {
        let bookmark: Data
        do {
            bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: [.localizedNameKey], relativeTo: nil)
        } catch {
            logger.log("folder registry: reauth \(LogRedact.id(id)): bookmark creation failed")
            throw FolderSourceError(reason: "bookmark creation failed")
        }
        lock.lock(); defer { lock.unlock() }
        guard var record = sources[id] else {
            throw FolderSourceError(reason: "unknown source")
        }
        let previous = record
        record.bookmark = bookmark
        record.status = "registered"
        if let candidate = displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !candidate.isEmpty,
           candidate.caseInsensitiveCompare("Documents") != .orderedSame {
            let current = record.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if current.isEmpty || current.caseInsensitiveCompare("Documents") == .orderedSame {
                record.displayName = candidate
            }
        }
        sources[id] = record
        guard persistLocked() else {
            sources[id] = previous
            throw FolderSourceError(reason: "bookmark save failed")
        }
    }

    func isKnownOrRemoved(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return sources[id] != nil || removedIds.contains(id)
    }

    func opaqueId(sourceId: String, relativePath: String) -> String {
        lock.lock(); defer { lock.unlock() }
        if let record = sources[sourceId] {
            for (opaque, path) in record.items where FolderPaths.same(path, relativePath) {
                return opaque
            }
        }
        let opaque = UUID().uuidString.lowercased()
        if var record = sources[sourceId] {
            record.items[opaque] = relativePath
            sources[sourceId] = record
            persistLocked()
        }
        return opaque
    }

    /// 拒绝持久化文件中带越界段的损坏路径。
    func relativePath(sourceId: String, opaqueId: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let raw = sources[sourceId]?.items[opaqueId] else { return nil }
        guard let safe = try? FolderPaths.normalize(raw), FolderPaths.same(safe, raw) else {
            logger.log("folder \(sourceId): refusing unsafe stored path (\(LogRedact.id(opaqueId)))")
            return nil
        }
        return safe
    }

    /// 仅在完整枚举成功后调用对账，返回缺席 opaqueId 集合。
    func reconcile(sourceId: String, observedPaths: [String]) throws -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        guard var record = sources[sourceId] else { return [] }
        var seen: Set<String> = []
        let normalized = try observedPaths.map { try FolderPaths.normalize($0) }
        for path in normalized {
            if let (opaque, _) = record.items.first(where: { FolderPaths.same($0.value, path) }) {
                seen.insert(opaque)
                continue
            }
            let opaque = UUID().uuidString.lowercased()
            record.items[opaque] = path
            seen.insert(opaque)
        }
        let missing = Set(record.items.keys).subtracting(seen)
        sources[sourceId] = record
        persistLocked()
        return missing
    }
}



