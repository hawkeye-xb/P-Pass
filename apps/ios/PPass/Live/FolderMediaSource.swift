// 本地授权目录媒体源：在根目录安全作用域内递归枚举元数据，新素材仅在对账轮经 inScope 发现。
import AVFoundation
import Foundation
import ImageIO
import PPassCore
import UniformTypeIdentifiers

/// nil 仅用于无范围过滤的测试/诊断源；产品装配必须提供实际存值。
typealias FolderScope = (selected: Set<String>, known: Set<String>, since: BackupSince)
typealias FolderScopeProvider = @Sendable () -> FolderScope?

final class FolderMediaSource: MediaSource, FolderSourceIdentifying, FolderScanInvalidating, @unchecked Sendable {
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
        try Task.checkCancellation()
        var scanned: [ScannedFile] = []
        var failed = false
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root.url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey, .totalFileAllocatedSizeKey],
            options: [], errorHandler: { _, _ in
                self.logger.log("folder \(self.sourceId): enumeration failed")
                failed = true
                return false
            }) else {
            throw FolderSourceError(reason: "enumeration failed")
        }
        for entry in enumerator {
            guard let url = entry as? URL else { throw FolderSourceError(reason: "invalid folder entry") }
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey, .totalFileAllocatedSizeKey])
            // URL 枚举器本身不下降到符号链接；在非目录上 skipDescendants 会误跳下一棵子树。
            guard values.isSymbolicLink != true else { continue }
            guard let regular = values.isRegularFile else { throw FolderSourceError(reason: "unknown file type") }
            guard regular, let uti = UTType(filenameExtension: url.pathExtension),
                  uti.conforms(to: .image) || uti.conforms(to: .movie) || uti.conforms(to: .video) else { continue }
            let path = try FolderPaths.relative(root: root.url, item: url)
            if try FolderPaths.isAlias(url) { continue }
            let modifiedMs = values.contentModificationDate.map { Int64($0.timeIntervalSince1970 * 1000) }
            let size = values.fileSize.map(Int64.init) ?? values.totalFileAllocatedSize.map(Int64.init)
            let capturedMs = readsCapture ? await Self.capturedAtMs(url: url, uti: uti) : nil
            scanned.append(ScannedFile(relativePath: path, modifiedAtMs: modifiedMs,
                                       capturedAtMs: Self.effectiveCapturedAtMs(capturedAtMs: capturedMs, modifiedAtMs: modifiedMs), sizeBytes: size))
        }
        // 中途枚举失败不可用于缺席判定
        guard !failed else { throw FolderSourceError(reason: "enumeration failed mid-way") }
        try Task.checkCancellation()
        return scanned
    }

    /// 只有走完枚举、持久化成功且未取消的批次，才有资格用于分页或缺席判断。
    private struct SealedEnumeration {
        let files: [ScannedFile]
        let ids: [String]
    }

    private func enumerate(readsCapture: Bool) async throws -> SealedEnumeration {
        guard let record = registry.record(id: sourceId) else { throw SourceUnavailable(reason: "folder not registered") }
        do {
            let root = try FolderBookmarks.resolve(record, registry: registry, logger: logger)
            return try await FolderBookmarks.withScope(root.url) { _ in
                let files = try await self.walk(root: root, readsCapture: readsCapture)
                let mapping = try self.registry.mapEnumeration(sourceId: self.sourceId, observedPaths: files.map(\.relativePath))
                try Task.checkCancellation()
                self.logger.log("folder \(sourceId): scan ok items=\(files.count) missing=\(mapping.missing.count)")
                return SealedEnumeration(files: files, ids: mapping.ids)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw SourceUnavailable(reason: (error as? FolderSourceError)?.reason ?? "folder read failed") }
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

    private struct RoundSnapshot {
        let rows: [MediaSnapshot]

        func page(after: String?, limit: Int) -> [MediaSnapshot] {
            var low = 0, high = rows.count
            if let after {
                while low < high {
                    let mid = low + (high - low) / 2
                    if MediaOrder.precedes(after, rows[mid].mediaId) { high = mid } else { low = mid + 1 }
                }
            }
            return Array(rows[low...].prefix(limit))
        }
    }

    private let roundLock = NSLock()
    private var generation = UUID()
    private var snapshot: RoundSnapshot?

    func discardFolderScan() {
        roundLock.withLock { generation = UUID(); snapshot = nil }
    }

    /// 合并时上层可能只消费一条甚至零条；不能因某个子页不足 limit 就提前释放。
    func inScope(after: String?, limit: Int) async throws -> [MediaSnapshot] {
        let bucket = Self.bucketId(sourceId: sourceId)
        let scope = scopeProvider()
        guard isSourceSelected(bucket, scope: scope) else { discardFolderScan(); return [] }
        let (token, prior) = roundLock.withLock {
            if after == nil { generation = UUID(); snapshot = nil }
            return (generation, snapshot)
        }
        do {
            try Task.checkCancellation()
            if let prior { return prior.page(after: after, limit: limit) }
            let sealed = try await enumerate(readsCapture: true)
            var rows: [MediaSnapshot] = []
            for (file, opaque) in zip(sealed.files, sealed.ids) {
                let captured = file.capturedAtMs
                if let scope, !ScopeKey.inTime(capturedAtMs: captured, since: scope.since) { continue }
                rows.append(MediaSnapshot(mediaId: mediaId(opaqueId: opaque),
                                          sourceVersion: Self.sourceVersion(modifiedAtMs: file.modifiedAtMs, sizeBytes: file.sizeBytes),
                                          bucketId: ScopeKey.encode(albums: [bucket], capturedAtMs: captured)))
            }
            rows.sort { MediaOrder.precedes($0.mediaId, $1.mediaId) }
            try Task.checkCancellation()
            let round = try roundLock.withLock {
                guard generation == token else { throw CancellationError() }
                if let snapshot { return snapshot }
                let sealed = RoundSnapshot(rows: rows)
                snapshot = sealed
                return sealed
            }
            return round.page(after: after, limit: limit)
        } catch {
            roundLock.withLock { if generation == token { generation = UUID(); snapshot = nil } }
            throw error
        }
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
            guard let url = try FolderPaths.checkedFile(root: root.url, relativePath: path) else { return nil as MediaDetails? }
            let handle: FileHandle
            do { handle = try FileHandle(forReadingFrom: url) }
            catch { throw SourceUnavailable(reason: "folder file open failed") }
            defer { try? handle.close() }
            let identity = try FolderPaths.identity(of: handle)
            // 与枚举时 URLResourceValues 的 Date 精度一致，不把浮点舍入当成新版本。
            let modified = Date(timeIntervalSince1970: Double(identity.mtimeSeconds) + Double(identity.mtimeNanoseconds) / 1e9)
            let modifiedMs = Int64(modified.timeIntervalSince1970 * 1000)
            let size = identity.size
            let uti = UTType(filenameExtension: url.pathExtension)
            let mime = uti?.preferredMIMEType ?? "application/octet-stream"
            let capturedMs = await Self.capturedAtMs(url: url, uti: uti)
            let effective = Self.effectiveCapturedAtMs(capturedAtMs: capturedMs, modifiedAtMs: modifiedMs)
            let bucket = ScopeKey.encode(albums: [Self.bucketId(sourceId: sourceId)], capturedAtMs: effective)
            return MediaDetails(
                snapshot: MediaSnapshot(mediaId: mediaId, sourceVersion: Self.sourceVersion(modifiedAtMs: modifiedMs, sizeBytes: size), bucketId: bucket),
                fileName: (path as NSString).lastPathComponent, mimeType: mime, sizeBytes: size, captureAtMs: effective ?? 0, folderIdentity: identity)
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
        let token = roundLock.withLock { generation }
        do {
            let sealed = try await enumerate(readsCapture: false)
            let present = Set(sealed.ids.map { mediaId(opaqueId: $0) })
            try Task.checkCancellation()
            guard roundLock.withLock({ generation == token }) else { return nil }
            return present.intersection(mediaIds)
        } catch {
            discardFolderScan()
            logger.log("folder \(sourceId): presence unknown")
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
