// 本地授权目录导入器：在安全作用域和文件协调内打开句柄并按引用导入；非预期回退按单张失败处理，不静默复制。
import Foundation
import PPassCore
import PPassTransport

final class FolderImporter: MediaImporter, FolderImportIdentifying, @unchecked Sendable {
    let folderSourceId: String
    private let registry: FolderRegistry
    private let sourceId: String
    private let provider: NativeProvider
    private let logger: CoreLogger
    private var retired = false
    private let acceptedFallbacks: Set<String>
    /// 供数期根授权令牌：按精确 `importId` 索引，隔离同 hash 多持有者。
    private var heldScopes: [UInt64: (hash: String, lease: FolderScopeLease)] = [:]
    private let heldLock = NSLock()

    init(
        registry: FolderRegistry,
        sourceId: String,
        directory _: URL,
        provider: NativeProvider,
        logger: CoreLogger,
        acceptedFallbacks: Set<String> = ["small"]
    ) {
        self.registry = registry
        self.sourceId = sourceId
        self.folderSourceId = sourceId
        self.provider = provider
        self.logger = logger
        self.acceptedFallbacks = acceptedFallbacks
    }

    func importMedia(_ details: MediaDetails, ownership: ImportOwnershipToken, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
        let mediaId = details.snapshot.mediaId
        guard let opaque = FolderMediaSource.opaqueId(of: mediaId, sourceId: sourceId) else {
            return .referenceRejected
        }
        guard let path = registry.relativePath(sourceId: sourceId, opaqueId: opaque) else {
            return .sourceMissing
        }
        guard let record = registry.record(id: sourceId) else {
            throw SourceUnavailable(reason: "folder source \(sourceId) not registered")
        }
        let root: FolderRoot
        do {
            root = try FolderBookmarks.resolve(record, registry: registry, logger: logger)
        } catch let e as FolderSourceError {
            throw SourceUnavailable(reason: e.reason)
        }
        // 同一份根授权从校验覆盖到供数结束，不在协调结束时重新申请。
        let lease = FolderScopeLease(root.url)
        var handedOff = false
        defer { if !handedOff { lease.close() } }
        let target: URL
        do {
            guard let checked = try FolderPaths.checkedFile(root: root.url, relativePath: path) else { return .sourceMissing }
            target = checked
        } catch is FolderSourceError { return .referenceRejected }
        guard let expectedIdentity = details.folderIdentity else { return .referenceRejected }
        try Task.checkCancellation()
        let expectedEpoch = ownership.expectedEpoch
        let rootURL = root.url
        let r: MediaImport
        do {
            r = try await provider.run { ffi in
                // 同步协调区间覆盖打开、引用校验和导入；每次请求独立协调，瞬态错误只交给 Flow 重试。
                var outcome: Result<MediaImport, Error>?
                var coordError: NSError?
                NSFileCoordinator().coordinate(readingItemAt: target, options: [], error: &coordError) { url in
                    outcome = Result {
                        let relative = try FolderPaths.relative(root: rootURL, item: url)
                        guard relative.utf8.elementsEqual(path.utf8),
                              let checked = try FolderPaths.checkedFile(root: rootURL, relativePath: relative) else {
                            throw FolderImportError(reason: "coordinated item changed")
                        }
                        let handle: FileHandle
                        do { handle = try FileHandle(forReadingFrom: checked) }
                        catch let error as CocoaError where error.code == .fileReadNoPermission {
                            throw SourceUnavailable(reason: "folder file access denied")
                        } catch { throw FolderImportError(reason: "open failed") }
                        defer { try? handle.close() }
                        // lookup 后可能发生同名替换；只比较时间和大小会把旧元数据配给新文件。
                        guard try FolderPaths.identity(of: handle) == expectedIdentity else { throw ChangedDuringImport() }
                        let imported = try ffi.importMedia(path: checked.path, fd: handle.fileDescriptor,
                                                           expectedEpoch: expectedEpoch, referenceOnly: true)
                        do {
                            guard try FolderPaths.identity(of: handle) == expectedIdentity else { throw ChangedDuringImport() }
                        } catch {
                            _ = try? ffi.releaseImport(hash: imported.hash, importId: imported.importId)
                            throw error
                        }
                        return imported
                    }
                }
                guard let outcome else { throw FolderImportError(reason: "coordination failed") }
                return try outcome.get()
            }
        } catch is ChangedDuringImport { return .sourceChanged }
        catch is FolderSourceError { return .referenceRejected }
        catch let error as FfiError {
            try Task.checkCancellation()
            switch error {
            case .RevokedEpoch: return .revokedEpoch
            case let .ReferenceRejected(fallback):
                logger.log("folder \(sourceId): reference rejected (\(fallback))")
                if fallback == "changed_during_import" { return .sourceChanged }
                return .referenceRejected
            case .Transport, .Timeout: throw FolderImportError(reason: "native I/O failed")
            default: return .referenceRejected
            }
        }
        let handle = ImportHandle(contentHash: r.hash, importId: r.importId, revokeEpoch: r.revokeEpoch)
        defer {
            if !handedOff { _ = try? provider.ffi.releaseImport(hash: r.hash, importId: r.importId) }
        }
        try Task.checkCancellation()
        guard r.byReference || (r.fallback == "small" && acceptedFallbacks.contains("small")) else {
            return .referenceRejected
        }
        handedOff = heldLock.withLock {
            guard !retired else { return false }
            heldScopes[handle.importId] = (handle.contentHash, lease)
            return true
        }
        guard handedOff else { throw SourceUnavailable(reason: "folder retired") }
        let refState = r.byReference ? "ref=yes" : "copy:small"
        AppLog.log("folder \(sourceId): imported bytes=\(r.size) hash=\(r.hash.prefix(16)) \(refState)")
        return .imported(handle: handle, sizeBytes: Int64(r.size))
    }

    private struct ChangedDuringImport: Error {}

    func scope(for handle: ImportHandle) -> FolderScopeLease? {
        heldLock.withLock { heldScopes[handle.importId]?.lease }
    }

    func importPicked(_ item: PickedItem, ownership: ImportOwnershipToken) async throws -> ImportResult {
        throw PickedImportUnsupported()
    }

    /// 按精确 `importId` 释放 provider 引用与供数期根授权（幂等、不抛错）。
    func release(_ handle: ImportHandle) {
        _ = try? provider.ffi.releaseImport(hash: handle.contentHash, importId: handle.importId)
        heldLock.lock()
        let entry = heldScopes[handle.importId]?.hash == handle.contentHash
            ? heldScopes.removeValue(forKey: handle.importId) : nil
        heldLock.unlock()
        entry?.lease.close()
    }

    /// 来源移除或实例退役时释放全部持有的引用与根授权（deinit 兜底）。
    func releaseHeld() {
        heldLock.lock()
        retired = true
        let leases = heldScopes
        heldScopes = [:]
        heldLock.unlock()
        for (importId, entry) in leases {
            _ = try? provider.ffi.releaseImport(hash: entry.hash, importId: importId)
            entry.lease.close()
        }
    }

    deinit { releaseHeld() }
}

/// `startAccessingSecurityScopedResource` 配对令牌（构造时 start，close/deinit 时 stop）。
final class FolderScopeLease: @unchecked Sendable {
    private let started: Bool
    private let url: URL
    private let lock = NSLock()
    private var closed = false
    var isClosed: Bool { lock.withLock { closed } }

    init(_ url: URL) {
        self.url = url
        self.started = url.startAccessingSecurityScopedResource()
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        if started { url.stopAccessingSecurityScopedResource() }
    }

    deinit { close() }
}

struct FolderImportError: Error {
    let reason: String
}
