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
    /// 不折叠文件名的卷需按实际拼写打开文件；正常 NFC 路径不重复存储。
    var diskSpellings: [String: String]?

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
        guard !raw.utf8.contains(0) else { throw FolderSourceError(reason: "invalid path") }
        let parts = raw.components(separatedBy: "/").filter { $0 != "." }
        guard !parts.isEmpty, !parts.contains(""), !parts.contains("..") else {
            throw FolderSourceError(reason: "unsafe path segment")
        }
        return parts.joined(separator: "/").precomposedStringWithCanonicalMapping
    }

    /// 保留枚举时的原始拼写，供完整枚举后检测同名冲突；未经边界校验不打开文件。
    static func relative(root: URL, item: URL) throws -> String {
        let base = canonicalComponents(root)
        let path = canonicalComponents(item)
        guard path.count > base.count, path.starts(with: base, by: same) else {
            throw FolderSourceError(reason: "outside folder")
        }
        let raw = path[base.count...].joined(separator: "/")
        _ = try normalize(raw)
        return raw
    }

    // Foundation 仅对存在的完整路径消去 /private 前缀。子项刚被移走时，
    // 两种拼写都以同一个已存在的系统目录为锚点，不能简单删除任意 /private 段。
    private static let varAnchor = URL(fileURLWithPath: "/private/var").resolvingSymlinksInPath().standardizedFileURL.pathComponents

    private static func canonicalComponents(_ url: URL) -> [String] {
        let parts = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        if parts.starts(with: ["/", "private", "var"]) { return varAnchor + parts[3...] }
        return parts
    }

    /// 对每段做不跟随链接的检查。只有可读根下确实不存在的文件才是 Missing。
    static func checkedFile(root: URL, relativePath: String) throws -> URL? {
        guard try normalize(relativePath) == relativePath else { throw FolderSourceError(reason: "invalid stored path") }
        let fm = FileManager.default
        func checkRoot() throws {
            guard try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true,
                  fm.isReadableFile(atPath: root.path) else { throw SourceUnavailable(reason: "root unavailable") }
        }
        do {
            try checkRoot()
            var url = root
            for part in relativePath.components(separatedBy: "/") {
                url.appendPathComponent(part)
                let attrs: [FileAttributeKey: Any]
                do { attrs = try fm.attributesOfItem(atPath: url.path) }
                catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                    try checkRoot()
                    return nil
                }
                guard attrs[.type] as? FileAttributeType != .typeSymbolicLink else {
                    throw FolderSourceError(reason: "symbolic link rejected")
                }
            }
            _ = try relative(root: root, item: url)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return nil }
            guard try !isAlias(url) else { throw FolderSourceError(reason: "alias rejected") }
            return url
        } catch let error as FolderSourceError { throw error }
        catch { throw SourceUnavailable(reason: "folder file unavailable") }
    }

    static func identity(of handle: FileHandle) throws -> FolderFileIdentity {
        var metadata = stat()
        guard fstat(handle.fileDescriptor, &metadata) == 0 else { throw SourceUnavailable(reason: "folder file stat failed") }
        return FolderFileIdentity(device: metadata.st_dev, inode: metadata.st_ino,
                                  mtimeSeconds: Int64(metadata.st_mtimespec.tv_sec),
                                  mtimeNanoseconds: Int64(metadata.st_mtimespec.tv_nsec), size: metadata.st_size)
    }

    static func isAlias(_ url: URL) throws -> Bool {
        let head = try FileHandle(forReadingFrom: url)
        defer { try? head.close() }
        return try head.read(upToCount: 4) == Data("book".utf8)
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
            if let exact = record.items.keys.first(where: { key in
                FolderPaths.same(record.diskSpellings?[key] ?? record.items[key]!, relativePath)
            }) { return exact }
            if let equivalent = record.items.first(where: { $0.value == relativePath }) { return equivalent.key }
        }
        let opaque = UUID().uuidString.lowercased()
        if var record = sources[sourceId], let normalized = try? FolderPaths.normalize(relativePath) {
            record.items[opaque] = normalized
            if !FolderPaths.same(normalized, relativePath) {
                if record.diskSpellings == nil { record.diskSpellings = [:] }
                record.diskSpellings?[opaque] = relativePath
            }
            sources[sourceId] = record
            persistLocked()
        }
        return opaque
    }

    func relativePath(sourceId: String, opaqueId: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let record = sources[sourceId], let raw = record.items[opaqueId] else { return nil }
        let disk = record.diskSpellings?[opaqueId] ?? raw
        guard let safe = try? FolderPaths.normalize(disk), safe == raw, safe == disk else {
            logger.log("folder \(sourceId): refusing unsafe stored path (\(LogRedact.id(opaqueId)))")
            return nil
        }
        return disk
    }

    func reconcile(sourceId: String, observedPaths: [String]) throws -> Set<String> {
        try mapEnumeration(sourceId: sourceId, observedPaths: observedPaths).missing
    }

    /// 同一把锁内先认领全部精确匹配，再回退到唯一等价项，避免遍历顺序抢走旧 ID。
    func mapEnumeration(sourceId: String, observedPaths: [String]) throws -> (ids: [String], missing: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        guard let old = sources[sourceId] else { throw FolderSourceError(reason: "source removed") }
        var record = old
        var spellings = old.diskSpellings ?? [:]
        var exact: [Data: String] = [:]
        for (key, path) in old.items { exact[Data((spellings[key] ?? path).utf8)] = key }
        let previous = Dictionary(grouping: old.items.keys, by: { old.items[$0]! })
        let normalized = try observedPaths.map(FolderPaths.normalize)
        let groups = Dictionary(grouping: observedPaths.indices, by: { normalized[$0] })
        var ids = Array(repeating: "", count: observedPaths.count)
        var changed = false
        for (name, indices) in groups {
            let candidates = previous[name] ?? []
            let collision = indices.count > 1 || candidates.count > 1
            if indices.count > 1 { logger.log("folder: canonically equivalent filenames; retaining distinct spellings") }
            for i in indices {
                let raw = observedPaths[i]
                let key = exact[Data(raw.utf8)] ?? (collision ? nil : candidates.first) ?? UUID().uuidString.lowercased()
                ids[i] = key
                let stored = collision ? raw : name
                if let prior = old.items[key], FolderPaths.same(prior, stored), FolderPaths.same(spellings[key] ?? prior, raw) { continue }
                changed = true
                record.items[key] = stored
                spellings[key] = FolderPaths.same(stored, raw) ? nil : raw
            }
        }
        try Task.checkCancellation()
        if changed {
            record.diskSpellings = spellings.isEmpty ? nil : spellings
            sources[sourceId] = record
            guard persistLocked() else {
                sources[sourceId] = old
                throw FolderSourceError(reason: "item mapping save failed")
            }
        }
        return (ids, Set(old.items.keys).subtracting(ids))
    }
}
