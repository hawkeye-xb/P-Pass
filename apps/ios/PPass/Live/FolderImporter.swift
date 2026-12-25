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
    private let acceptedFallbacks: Set<String>
    /// 供数期根授权令牌：按精确 `importId` 索引，隔离同 hash 多持有者。
    private var heldScopes: [UInt64: (hash: String, lease: FolderScopeLease)] = [:]
    private let heldLock = NSLock()

    init(
        registry: FolderRegistry,
        sourceId: String,
        directory: URL,
        provider: NativeProvider,
        logger: CoreLogger,
        acceptedFallbacks: Set<String> = ["small", "shared_reference"]
    ) {
        self.registry = registry
        self.sourceId = sourceId
        self.folderSourceId = sourceId
        self.directory = directory
        self.provider = provider
        self.logger = logger
        self.acceptedFallbacks = acceptedFallbacks
    }

    private enum CoordinatedOutcome {
        case imported(handle: ImportHandle, size: UInt64, byReference: Bool, fallback: String?)
        case revokedEpoch
    }

    func importMedia(_ details: MediaDetails, ownership: ImportOwnershipToken, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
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
        let expectedEpoch = ownership.expectedEpoch
        // 在文件协调回调内用 newURL 打开句柄；安全作用域统一由根目录持有
        let outcome: CoordinatedOutcome = try await FolderBookmarks.withScope(root.url) { _ in
            var lastError: Error?
            for _ in 0..<2 {
                do {
                    // 同步协调回调内打开句柄；FFI 会先校验 expected_epoch 再 dup fd，句柄在函数返回后安全关闭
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
                    let r = try await self.provider.run {
                        try $0.importMedia(path: usedURL.path, fd: handle.fileDescriptor, expectedEpoch: expectedEpoch)
                    }
                    // #2476：原生返回同一执行段先建立精确释放兜底，闭合回退拒收抛错 / 取消 / 登记失败泄漏空窗。
                    let importHandle = ImportHandle(contentHash: r.hash, importId: r.importId, revokeEpoch: r.revokeEpoch)
                    var handedOff = false
                    defer {
                        if !handedOff {
                            _ = try? self.provider.ffi.releaseImport(hash: importHandle.contentHash, importId: importHandle.importId)
                        }
                    }
                    // 仅接受 small/shared_reference 回退；其余视为引用失败（不静默复制）。只记录枚举词，禁止将含绝对路径的 r.detail 写入日志。
                    if !r.byReference, let fallback = r.fallback, !self.acceptedFallbacks.contains(fallback) {
                        throw FolderImportError(reason: "reference import failed: \(fallback)")
                    }
                    try Task.checkCancellation()
                    // 为 provider 供数期保住根授权直至精确 release
                    let scopeLease = FolderScopeLease(root.url)
                    self.heldLock.lock()
                    self.heldScopes[importHandle.importId] = (importHandle.contentHash, scopeLease)
                    self.heldLock.unlock()
                    handedOff = true
                    return .imported(handle: importHandle, size: r.size, byReference: r.byReference, fallback: r.fallback)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let e as SourceUnavailable {
                    throw e
                } catch let e as FfiError {
                    // 代次过期立即退出，绝不重试、绝不重领代次。
                    if case .RevokedEpoch = e { return .revokedEpoch }
                    if Task.isCancelled { throw CancellationError() }
                    lastError = e
                    self.logger.log("folder \(self.sourceId): coordinated import failed (\(e.localizedDescription)); retrying once")
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    lastError = error
                    self.logger.log("folder \(self.sourceId): coordinated import failed (\(error.localizedDescription)); retrying once")
                }
            }
            throw lastError ?? FolderImportError(reason: "import failed")
        }
        guard case let .imported(importHandle, size, byReference, fallback) = outcome else {
            return .revokedEpoch
        }
        let refState = byReference
            ? (fallback.map { " ref=fallback:\($0)" } ?? " ref=yes")
            : (fallback.map { " copy:\($0)" } ?? " copy")
        AppLog.log("folder \(sourceId): imported bytes=\(size) hash=\(importHandle.contentHash.prefix(16))\(refState)")
        return .imported(handle: importHandle, sizeBytes: Int64(size))
    }

    func importPicked(_ item: PickedItem, ownership: ImportOwnershipToken) async throws -> ImportResult {
        throw PickedImportUnsupported()
    }

    /// 按精确 `importId` 释放 provider 引用与供数期根授权（幂等、不抛错）。
    func release(_ handle: ImportHandle) {
        _ = try? provider.ffi.releaseImport(hash: handle.contentHash, importId: handle.importId)
        heldLock.lock()
        let entry = heldScopes.removeValue(forKey: handle.importId)
        heldLock.unlock()
        entry?.lease.close()
    }

    /// 来源移除或实例退役时释放全部持有的引用与根授权（deinit 兜底）。
    func releaseHeld() {
        heldLock.lock()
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
