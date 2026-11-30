// 本地授权目录导入器：在安全作用域和文件协调内打开句柄并按引用导入；非预期回退按单张失败处理，不静默复制。
import Foundation
import PPassCore
import PPassTransport

final class FolderImporter: MediaImporter, FolderImportIdentifying, @unchecked Sendable {
    let folderSourceId: String
    private let registry: FolderRegistry
    private let sourceId: String
    private let directory: URL
    private let provider: NativeProvider
    private let logger: CoreLogger
    private let coordinator = NSFileCoordinator()
    /// 供数期根授权令牌：provider 按引用 serve 时仍需读源文件，release 时释放。
    private var heldScopes: [String: FolderScopeLease] = [:]
    private let heldLock = NSLock()

    init(registry: FolderRegistry, sourceId: String, directory: URL, provider: NativeProvider, logger: CoreLogger) {
        self.registry = registry
        self.sourceId = sourceId
        self.folderSourceId = sourceId
        self.directory = directory
        self.provider = provider
        self.logger = logger
    }

    func importMedia(_ details: MediaDetails, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
        let mediaId = details.snapshot.mediaId
        guard let opaque = FolderMediaSource.opaqueId(of: mediaId, sourceId: sourceId) else {
            throw FolderImportError(reason: "mediaId not a folder id of source \(sourceId)")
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
        let target = root.url.appendingPathComponent(path)
        // 在文件协调回调内用 newURL 打开句柄；安全作用域统一由根目录持有
        let imported: (hash: String, size: UInt64, byReference: Bool, fallback: String?) = try await FolderBookmarks.withScope(root.url) { _ in
            var lastError: Error?
            for _ in 0..<2 {
                do {
                    // 同步协调回调内打开句柄；FFI 会先 dup fd，句柄在函数返回后安全关闭
                    var handle: FileHandle?
                    var usedURL: URL?
                    var coordError: NSError?
                    self.coordinator.coordinate(readingItemAt: target, options: [], error: &coordError) { newURL in
                        usedURL = newURL
                        handle = try? FileHandle(forReadingFrom: newURL)
                    }
                    if let coordError { throw FolderImportError(reason: "coordination failed: \(coordError.localizedDescription)") }
                    guard let handle, let usedURL else { throw FolderImportError(reason: "open failed after coordination") }
                    defer { try? handle.close() }
                    let r = try await self.provider.run { try $0.importMedia(path: usedURL.path, fd: handle.fileDescriptor) }
                    // 仅接受 small/shared_reference 回退；其余视为引用失败（不静默复制）。只记录枚举词，禁止将含绝对路径的 r.detail 写入日志。
                    let acceptedFallbacks: Set<String> = ["small", "shared_reference"]
                    if !r.byReference, let fallback = r.fallback, !acceptedFallbacks.contains(fallback) {
                        throw FolderImportError(reason: "reference import failed: \(fallback)")
                    }
                    return (r.hash, r.size, r.byReference, r.fallback)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let e as SourceUnavailable {
                    throw e
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    lastError = error
                    self.logger.log("folder \(self.sourceId): coordinated import failed (\(error.localizedDescription)); retrying once")
                }
            }
            throw lastError ?? FolderImportError(reason: "import failed")
        }
        // 为 provider 供数期保住根授权直至 release
        heldLock.lock()
        if heldScopes[imported.hash] == nil {
            heldScopes[imported.hash] = FolderScopeLease(root.url)
        }
        heldLock.unlock()
        let refState = imported.byReference
            ? (imported.fallback.map { " ref=fallback:\($0)" } ?? " ref=yes")
            : (imported.fallback.map { " copy:\($0)" } ?? " copy")
        AppLog.log("folder \(sourceId): imported bytes=\(imported.size) hash=\(imported.hash.prefix(16))\(refState)")
        return .imported(contentHash: imported.hash, sizeBytes: Int64(imported.size))
    }

    func importPicked(_ item: PickedItem) async throws -> ImportResult {
        throw PickedImportUnsupported()
    }

    /// 释放 provider 引用与供数期根授权（幂等、不抛错）。
    func release(_ contentHash: String) {
        try? provider.ffi.release(hash: contentHash)
        heldLock.lock()
        let lease = heldScopes.removeValue(forKey: contentHash)
        heldLock.unlock()
        if let lease { lease.close() }
    }

    /// 来源移除或实例退役时释放全部持有的引用与根授权（deinit 兜底）。
    func releaseHeld() {
        heldLock.lock()
        let leases = heldScopes
        heldScopes = [:]
        heldLock.unlock()
        for (hash, lease) in leases {
            try? provider.ffi.release(hash: hash)
            lease.close()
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
