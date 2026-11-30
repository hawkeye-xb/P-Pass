// 本地授权目录媒体源：在根目录安全作用域内递归枚举元数据，新素材仅在对账轮经 inScope 发现。
import AVFoundation
import Foundation
import ImageIO
import PPassCore
import UniformTypeIdentifiers

/// nil 仅用于无范围过滤的测试/诊断源；产品装配必须提供实际存值。
typealias FolderScope = (selected: Set<String>, known: Set<String>, since: BackupSince)
typealias FolderScopeProvider = @Sendable () -> FolderScope?

final class FolderMediaSource: MediaSource, FolderSourceIdentifying, @unchecked Sendable {
    let folderSourceId: String
    static let positionPlaceholder = "folder-v1"
    /// 已授权但尚未随范围保存，重启与心跳均不视为已选来源。
    static let pendingScopeStatus = "pendingScope"

    private let registry: FolderRegistry
    private let sourceId: String
    private let directory: URL
    private let logger: CoreLogger
    private let scopeProvider: FolderScopeProvider

    init(registry: FolderRegistry, sourceId: String, directory: URL, logger: CoreLogger, scope: FolderScopeProvider? = nil) {
        self.registry = registry
        self.sourceId = sourceId
        self.folderSourceId = sourceId
        self.directory = directory
        self.logger = logger
        self.scopeProvider = scope ?? { nil }
    }

    // MARK: 枚举

    private struct ScannedFile {
        let relativePath: String
        let modifiedAtMs: Int64?
        let capturedAtMs: Int64?
        let sizeBytes: Int64?
    }

    private func walk(root: FolderRoot, readsCapture: Bool) async throws -> [ScannedFile] {
        var scanned: [ScannedFile] = []
        var failed = false
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root.url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey, .totalFileAllocatedSizeKey],
            options: [], errorHandler: { url, error in
                self.logger.log("folder \(self.sourceId): enumeration failed at \(LogRedact.id(url.lastPathComponent)): \(error.localizedDescription)")
                failed = true
                return false
            }) else {
            throw FolderSourceError(reason: "enumeration failed")
        }
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey, .totalFileAllocatedSizeKey])
            // 跳过 symlink 与 alias（iOS 无 isAliasFileKey，按 Finder bookmark "book" 头判别）
            if values?.isSymbolicLink == true { continue }
            if let head = try? FileHandle(forReadingFrom: url) {
                defer { try? head.close() }
                let magic = try? head.read(upToCount: 8)
                if magic?.count == 8, String(decoding: magic!, as: UTF8.self).hasPrefix("book") { continue }
            }
            guard values?.isRegularFile == true else { continue }
            let uti = UTType(filenameExtension: url.pathExtension)
            guard let uti, uti.conforms(to: .image) || uti.conforms(to: .movie) || uti.conforms(to: .video) else { continue }
            let relative = url.path.dropFirst(root.url.path.count + 1)
            let path = try FolderPaths.normalize(String(relative))
            let modifiedMs = values?.contentModificationDate.map { Int64($0.timeIntervalSince1970 * 1000) }
            let size = values?.fileSize.map(Int64.init) ?? values?.totalFileAllocatedSize.map(Int64.init)
            let capturedMs = readsCapture ? await Self.capturedAtMs(url: url, uti: uti) : nil
            scanned.append(ScannedFile(relativePath: path, modifiedAtMs: modifiedMs,
                                       capturedAtMs: Self.effectiveCapturedAtMs(capturedAtMs: capturedMs, modifiedAtMs: modifiedMs), sizeBytes: size))
        }
        // 中途枚举失败不可用于缺席判定
        guard !failed else { throw FolderSourceError(reason: "enumeration failed mid-way") }
        return scanned
    }

    private func enumerate(root: FolderRoot, readsCapture: Bool = true) async throws -> (files: [ScannedFile], missing: Set<String>) {
        var scanned = try await walk(root: root, readsCapture: readsCapture)
        scanned.sort { $0.relativePath.utf8.lexicographicallyPrecedes($1.relativePath.utf8) }
        let missing = try registry.reconcile(sourceId: sourceId, observedPaths: scanned.map(\.relativePath))
        return (scanned, missing)
    }

    private func scan() async throws -> (paths: [String], missing: Set<String>, versions: [String: String], captures: [String: Int64]) {
        guard let record = registry.record(id: sourceId) else {
            throw SourceUnavailable(reason: "folder source \(sourceId) not registered")
        }
        let root: FolderRoot
        do {
            root = try FolderBookmarks.resolve(record, registry: registry, logger: logger)
        } catch let e as FolderSourceError {
            logger.log("folder \(sourceId): source unavailable (\(e.reason))")
            throw SourceUnavailable(reason: e.reason)
        }
        return try await FolderBookmarks.withScope(root.url) { _ in
            let scanned: [ScannedFile]
            let missing: Set<String>
            do {
                (scanned, missing) = try await self.enumerate(root: root)
            } catch let e as FolderSourceError {
                throw SourceUnavailable(reason: e.reason)
            }
            var versions: [String: String] = [:]
            var captures: [String: Int64] = [:]
            for file in scanned {
                let opaque = self.registry.opaqueId(sourceId: self.sourceId, relativePath: file.relativePath)
                // 元数据不全置空串按疑似变化重读，避免伪装成未变化
                versions[opaque] = FolderMediaSource.sourceVersion(modifiedAtMs: file.modifiedAtMs, sizeBytes: file.sizeBytes)
                if let captured = file.capturedAtMs { captures[opaque] = captured }
            }
            let paths = scanned.map(\.relativePath)
            self.logger.log("folder \(sourceId): scan ok items=\(paths.count) missing=\(missing.count)")
            return (paths, missing, versions, captures)
        }
    }

    static func sourceVersion(modifiedAtMs: Int64?, sizeBytes: Int64?) -> String {
        guard let modifiedAtMs, let sizeBytes, modifiedAtMs > 0, sizeBytes >= 0 else { return "" }
        return "\(modifiedAtMs):\(sizeBytes)"
    }

    func mediaId(opaqueId: String) -> String { "folder:\(sourceId):\(opaqueId)" }

    /// 先于枚举检查选中状态，避免读取已取消目录或因授权失效拖住其他来源。
    private func isSourceSelected(_ sourceBucket: String, scope: FolderScope?) -> Bool {
        guard let scope else { return true }
        if scope.selected.contains(sourceBucket) {
            if var record = registry.record(id: sourceId), record.status == Self.pendingScopeStatus {
                record.status = "registered"
                _ = registry.upsert(record)
            }
            return true
        }
        if registry.record(id: sourceId)?.status == Self.pendingScopeStatus { return false }
        return ScopePolicy.initialFolderSelection(saved: scope.selected, known: scope.known, available: [sourceBucket]).contains(sourceBucket)
    }

    // MARK: MediaSource

    /// 必须先按 mediaId 字节序全局排序再分页，避免与游标顺序不一致导致跳过文件。
    func inScope(after: String?, limit: Int) async throws -> [MediaSnapshot] {
        let sourceBucket = Self.bucketId(sourceId: sourceId)
        let scope = scopeProvider()
        guard isSourceSelected(sourceBucket, scope: scope) else { return [] }
        let scan = try await self.scan()
        let all: [(id: String, opaque: String)] = scan.paths.map {
            let opaque = registry.opaqueId(sourceId: sourceId, relativePath: $0)
            return (mediaId(opaqueId: opaque), opaque)
        }.sorted { MediaOrder.precedes($0.id, $1.id) }
        var out: [MediaSnapshot] = []
        for entry in all {
            if let after, !MediaOrder.precedes(after, entry.id) { continue }
            let captured = scan.captures[entry.opaque]
            if let scope, !ScopeKey.inTime(capturedAtMs: captured, since: scope.since) { continue }
            let bucket = ScopeKey.encode(albums: [sourceBucket], capturedAtMs: captured)
            out.append(MediaSnapshot(mediaId: entry.id, sourceVersion: scan.versions[entry.opaque] ?? "", bucketId: bucket))
            if out.count >= limit { break }
        }
        return out
    }

    /// 热路径轻量计数（跳过建映射、写对账与排序；时间档为 `.all` 时跳过 EXIF/AVAsset 解析）。
    func inScopeCount() async throws -> Int {
        let sourceBucket = Self.bucketId(sourceId: sourceId)
        let scope = scopeProvider()
        guard isSourceSelected(sourceBucket, scope: scope) else { return 0 }
        guard let record = registry.record(id: sourceId) else {
            throw SourceUnavailable(reason: "folder source \(sourceId) not registered")
        }
        let root: FolderRoot
        do {
            root = try FolderBookmarks.resolve(record, registry: registry, logger: logger)
        } catch let e as FolderSourceError {
            logger.log("folder \(sourceId): source unavailable (\(e.reason))")
            throw SourceUnavailable(reason: e.reason)
        }
        let since = scope?.since ?? .all
        return try await FolderBookmarks.withScope(root.url) { _ in
            let scanned: [ScannedFile]
            do {
                scanned = try await self.walk(root: root, readsCapture: !since.isAll)
            } catch let e as FolderSourceError {
                throw SourceUnavailable(reason: e.reason)
            }
            let count = scanned.reduce(into: 0) { total, file in
                if ScopeKey.inTime(capturedAtMs: file.capturedAtMs, since: since) { total += 1 }
            }
            self.logger.log("folder \(self.sourceId): count ok items=\(count)")
            return count
        }
    }

    func changes(after position: DiscoveryPosition, limit: Int) async throws -> [MediaSnapshot] { [] }
    func currentPosition() async throws -> DiscoveryPosition { DiscoveryPosition(raw: Data(Self.positionPlaceholder.utf8)) }

    func libraryIdentity() async throws -> String? { nil }

    func lookup(_ mediaId: String) async throws -> MediaDetails? {
        guard let opaque = Self.opaqueId(of: mediaId, sourceId: sourceId) else { return nil }
        guard let path = registry.relativePath(sourceId: sourceId, opaqueId: opaque) else { return nil }
        guard let record = registry.record(id: sourceId) else { throw SourceUnavailable(reason: "folder source not registered") }
        let root: FolderRoot
        do {
            root = try FolderBookmarks.resolve(record, registry: registry, logger: logger)
        } catch let e as FolderSourceError {
            throw SourceUnavailable(reason: e.reason)
        }
        return try await FolderBookmarks.withScope(root.url) { _ in
            // 根不可达 = 授权失效口径（抛 SourceUnavailable）；根在、文件不在 = nil（源缺失）。
            var rootIsDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.url.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
                throw SourceUnavailable(reason: "root not accessible")
            }
            let url = root.url.appendingPathComponent(path)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return nil as MediaDetails? }
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let modifiedMs = values?.contentModificationDate.map { Int64($0.timeIntervalSince1970 * 1000) }
            let size = values?.fileSize.map(Int64.init)
            let uti = UTType(filenameExtension: url.pathExtension)
            let mime = uti?.preferredMIMEType ?? "application/octet-stream"
            let capturedMs = await Self.capturedAtMs(url: url, uti: uti)
            let effective = Self.effectiveCapturedAtMs(capturedAtMs: capturedMs, modifiedAtMs: modifiedMs)
            let bucket = ScopeKey.encode(albums: [Self.bucketId(sourceId: sourceId)], capturedAtMs: effective)
            return MediaDetails(
                snapshot: MediaSnapshot(mediaId: mediaId, sourceVersion: Self.sourceVersion(modifiedAtMs: modifiedMs, sizeBytes: size), bucketId: bucket),
                fileName: (path as NSString).lastPathComponent, mimeType: mime, sizeBytes: size ?? 0, captureAtMs: effective ?? 0)
        }
    }

    /// 枚举失败返回 nil（不把不可用来源当空集）。
    func existingIds(_ mediaIds: [String]) async throws -> Set<String>? {
        let sourceBucket = Self.bucketId(sourceId: sourceId)
        let scope = scopeProvider()
        guard isSourceSelected(sourceBucket, scope: scope) else {
            // 已取消的来源不参与缺席判定，不阻塞其他来源也不误报源缺失
            return Set(mediaIds)
        }
        guard let record = registry.record(id: sourceId) else { return nil }
        let root: FolderRoot
        do {
            root = try FolderBookmarks.resolve(record, registry: registry, logger: logger)
        } catch let e as FolderSourceError {
            logger.log("folder \(sourceId): presence unknown (\(e.reason))")
            return nil
        }
        do {
            return try await FolderBookmarks.withScope(root.url) { _ in
                let (files, _): ([ScannedFile], Set<String>) = try await self.enumerate(root: root, readsCapture: false)
                let presentOpaque = Set(files.map { self.registry.opaqueId(sourceId: self.sourceId, relativePath: $0.relativePath) })
                return Set(mediaIds.filter { id in
                    guard let opaque = Self.opaqueId(of: id, sourceId: self.sourceId) else { return false }
                    return presentOpaque.contains(opaque)
                })
            }
        } catch {
            self.logger.log("folder \(self.sourceId): presence unknown (\(error.localizedDescription))")
            return nil
        }
    }

    var preciseDiscovery: Bool { false }

    static func effectiveCapturedAtMs(capturedAtMs: Int64?, modifiedAtMs: Int64?) -> Int64? {
        capturedAtMs ?? modifiedAtMs
    }

    private static func capturedAtMs(url: URL, uti: UTType?) async -> Int64? {
        if uti?.conforms(to: .image) == true,
           let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
           let ms = imageCapturedAtMs(properties: properties) {
            return ms
        }
        if uti?.conforms(to: .movie) == true || uti?.conforms(to: .video) == true,
           let item = try? await AVAsset(url: url).load(.creationDate),
           let date = item.dateValue {
            return Int64(date.timeIntervalSince1970 * 1000)
        }
        return nil
    }

    /// OffsetTimeOriginal 与 DateTimeOriginal 配套；无偏移时按本机时区解释。
    static func imageCapturedAtMs(properties: [String: Any], calendar: Calendar = .current) -> Int64? {
        let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        let candidates: [(Any?, Any?)] = [
            (exif?[kCGImagePropertyExifDateTimeOriginal as String], exif?["OffsetTimeOriginal"]),
            (exif?[kCGImagePropertyExifDateTimeDigitized as String], exif?["OffsetTimeDigitized"]),
            (tiff?[kCGImagePropertyTIFFDateTime as String], tiff?["OffsetTime"]),
        ]
        for (raw, offset) in candidates {
            guard let text = raw as? String else { continue }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = calendar
            formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
            formatter.timeZone = exifTimeZone(offset as? String) ?? calendar.timeZone
            if let date = formatter.date(from: text) { return Int64(date.timeIntervalSince1970 * 1000) }
        }
        return nil
    }

    private static func exifTimeZone(_ raw: String?) -> TimeZone? {
        guard let raw, raw.count == 6, raw.first == "+" || raw.first == "-" else { return nil }
        let parts = raw.dropFirst().split(separator: ":")
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]), hour <= 23, minute < 60 else { return nil }
        let seconds = (hour * 3600 + minute * 60) * (raw.first == "-" ? -1 : 1)
        return TimeZone(secondsFromGMT: seconds)
    }

    // MARK: 组装

    static func bucketId(sourceId: String) -> String { "folder:\(sourceId)" }

    static func opaqueId(of mediaId: String, sourceId: String) -> String? {
        let prefix = "folder:\(sourceId):"
        let bytes = Array(mediaId.utf8)
        let prefixBytes = Array(prefix.utf8)
        guard bytes.count > prefixBytes.count, Array(bytes.prefix(prefixBytes.count)) == prefixBytes else { return nil }
        return String(decoding: bytes.dropFirst(prefixBytes.count), as: UTF8.self)
    }
}
