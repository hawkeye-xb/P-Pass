import Foundation
import PPassCore
import PPassMedia
import PPassTransport
import UIKit

/// 原生 iroh-blobs provider（单进程实例，store 位于存储根 `blobs/`）。
final class NativeProvider: @unchecked Sendable {
    let ffi: Provider
    private let activeLock = NSLock()
    private var activeLease: ProviderLease?

    func setActive(_ lease: ProviderLease?) {
        activeLock.lock(); defer { activeLock.unlock() }
        activeLease = lease
    }

    /// 取出并清空 active；与传入 lease 不匹配时返回 nil 且不动。
    func takeActive(matching lease: ProviderLease) -> ProviderLease? {
        activeLock.lock(); defer { activeLock.unlock() }
        guard let current = activeLease, current.orderId == lease.orderId, current.leaseToken == lease.leaseToken else { return nil }
        activeLease = nil
        return current
    }

    /// 原生侧 node id 非法时 fail-closed 拒绝所有人；此处只写日志不中断启动或配对。
    @discardableResult
    func applyAllowedPeer(_ nodeId: String?, context: String, logger: CoreLogger) -> Bool {
        do { try ffi.setAllowedPeer(nodeId: nodeId); return true } catch {
            logger.log("\(context): setAllowedPeer failed, no desktop can pull originals: \(error)")
            return false
        }
    }

    /// 断开清理：清允许对端、停在飞传输并 revoke（仅 stop 不 revoke 会导致同进程重配后取原图持续被拒）。
    /// iOS 账本与引擎活过断开（同一台重连仍有效），故此处不关库。
    func teardownForDisconnect(logger: CoreLogger) {
        setActive(nil)
        do { try ffi.setAllowedPeer(nodeId: nil) } catch { logger.log("disconnect: clearing allowed peer failed: \(error)") }
        ffi.stopActiveFetch()
        ffi.revoke()
        logger.log("disconnect: provider revoked, allowed peer cleared")
    }

    /// 入站连接被已配对电脑以关闭码（如 410）关闭时的监听；本地 revoke/关闭不触发。
    let peerCloseListener: PeerCloseListener?

    init(root: URL, loopback: Bool = false, gcIntervalMs: UInt64? = nil, onPeerClosed: (@Sendable (String, UInt64) -> Void)? = nil) throws {
        let dir = root.appendingPathComponent("blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let gcIntervalMs {
            ffi = try loopback
                ? Provider.newLoopbackWithGcInterval(root: dir.path, gcIntervalMs: gcIntervalMs)
                : Provider.withGcInterval(root: dir.path, gcIntervalMs: gcIntervalMs)
        } else {
            ffi = try loopback ? Provider.newLoopback(root: dir.path) : Provider(root: dir.path)
        }
        if let onPeerClosed {
            let listener = PeerCloseBridge(onPeerClosed)
            ffi.setPeerCloseListener(listener: listener)
            peerCloseListener = listener
        } else {
            peerCloseListener = nil
        }
    }

    func run<T>(_ body: @escaping @Sendable (Provider) throws -> T) async throws -> T {
        let ffi = self.ffi
        return try await Task.detached(priority: .userInitiated) { try body(ffi) }.value
    }
}

/// provider 按引用导入，临时文件与手选拷贝须保留到 `release` 为止。
final class PhotoImporter: MediaImporter, @unchecked Sendable {
    private let provider: NativeProvider
    private let fetcher: OriginalFetcher
    private let lock = NSLock()
    private var held: [String: FetchedOriginal] = [:]
    private var heldPicked: [String: URL] = [:]
    private let pickedRoot: URL

    init(provider: NativeProvider, tempRoot: URL, pickedRoot: URL) {
        self.provider = provider
        self.pickedRoot = pickedRoot
        fetcher = OriginalFetcher(tempRoot: tempRoot)
        fetcher.purgeLeftovers()
        try? FileManager.default.removeItem(at: pickedRoot)
    }

    func importPicked(_ item: PickedItem) async throws -> ImportResult {
        try await importPicked(item, onFetch: { _ in })
    }

    func importPicked(_ item: PickedItem, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
        if let asset = item.payload as? PHAssetPayload { return try await importAsset(asset, item: item, onFetch: onFetch) }
        guard let payload = item.payload as? PickedFilePayload else { throw PickedImportUnsupported() }
        let copy: URL
        do {
            copy = try await payload.copy(into: pickedRoot, fileName: item.fileName)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError {
            return .localStorageFull(reason: "NSCocoaErrorDomain#\(error.code)")
        } catch {
            if Task.isCancelled { throw CancellationError() }
            AppLog.log("picked \(item.id): load failed (\(type(of: error)))")
            return .sourceMissing
        }
        let path = copy.path
        let imported: (hash: String, size: UInt64)
        do {
            let r = try await provider.run { try $0.importFile(path: path) }
            imported = (r.hash, r.size)
        } catch {
            try? FileManager.default.removeItem(at: copy.deletingLastPathComponent())
            throw error
        }
        lock.lock()
        if let old = heldPicked[imported.hash] { try? FileManager.default.removeItem(at: old.deletingLastPathComponent()) }
        heldPicked[imported.hash] = copy
        lock.unlock()
        AppLog.log("picked \(item.id) imported bytes=\(imported.size) hash=\(imported.hash.prefix(16))")
        return .imported(contentHash: imported.hash, sizeBytes: Int64(imported.size))
    }

    private func importAsset(_ asset: PHAssetPayload, item: PickedItem, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
        let progress = OriginalProgress()
        let original: FetchedOriginal
        do {
            original = try await fetcher.fetch(assetId: asset.localIdentifier, progress: { p in
                progress.record(p)
                if progress.fromICloud == true { onFetch(OriginalFetchUpdate(fromICloud: true, fraction: p)) }
            }, onLocality: { local in
                progress.setFromICloud(!local)
                if !local { onFetch(OriginalFetchUpdate(fromICloud: true, fraction: nil)) }
            })
        } catch let failure as OriginalFetchFailure {
            return Self.result(for: failure) ?? .sourceMissing
        }
        try Task.checkCancellation()
        let path = original.fileURL.path
        let imported = try await provider.run { try $0.importFile(path: path) }
        lock.lock()
        held[imported.hash]?.discard()
        held[imported.hash] = original
        lock.unlock()
        return .imported(contentHash: imported.hash, sizeBytes: Int64(imported.size))
    }

    func importMedia(_ details: MediaDetails, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
        let assetId = details.snapshot.mediaId
        let progress = OriginalProgress()
        let started = Date()
        let original: FetchedOriginal
        do {
            // 读取前判定原图是否在本地（不触发下载），需从 iCloud 拉取时向引擎上报下载进度
            original = try await fetcher.fetch(assetId: assetId, progress: { p in
                progress.record(p)
                if progress.fromICloud == true { onFetch(OriginalFetchUpdate(fromICloud: true, fraction: p)) }
            }, onLocality: { local in
                progress.setFromICloud(!local)
                if !local { onFetch(OriginalFetchUpdate(fromICloud: true, fraction: nil)) }
            })
        } catch let failure as OriginalFetchFailure {
            guard let result = Self.result(for: failure) else { throw failure }
            return result
        }
        try Task.checkCancellation()
        let path = original.fileURL.path
        let imported = try await provider.run { try $0.importFile(path: path) }
        lock.lock()
        held[imported.hash]?.discard()
        held[imported.hash] = original
        lock.unlock()
        // 真机实测本机原图也会触发系统进度回调，是否在本地以 local= 为准
        let (callbacks, last) = progress.snapshot()
        let locality = progress.fromICloud.map { $0 ? " local=no" : " local=yes" } ?? " local=unknown"
        AppLog.log("original fetched \(LogRedact.id(assetId)) type=\(original.info.resourceType.rawValue) bytes=\(original.sizeBytes) "
            + "progress_callbacks=\(callbacks) last_progress=\(String(format: "%.2f", last)) "
            + "ms=\(Int(Date().timeIntervalSince(started) * 1000)) hash=\(imported.hash.prefix(16))\(locality)")
        return .imported(contentHash: imported.hash, sizeBytes: Int64(imported.size))
    }

    /// nil 表示资源确实不可得，由调用方按单张失败计次；其余不计失败预算。
    static func result(for failure: OriginalFetchFailure) -> ImportResult? {
        switch failure {
        case .sourceMissing: return .sourceMissing
        case .network(let reason): return .originalUnavailable(reason: reason)
        case .localStorageFull(let reason): return .localStorageFull(reason: reason)
        case .unavailable: return nil
        }
    }

    func release(_ contentHash: String) {
        try? provider.ffi.release(hash: contentHash)
        lock.lock()
        held.removeValue(forKey: contentHash)?.discard()
        let pickedCopy = heldPicked.removeValue(forKey: contentHash)
        lock.unlock()
        if let pickedCopy { try? FileManager.default.removeItem(at: pickedCopy.deletingLastPathComponent()) }
    }
}

/// 取原图时系统回调的进度（跨线程）。真机实测本机原图也会回调，只作参考。
final class OriginalProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var last = 0.0
    private var _fromICloud: Bool?

    /// 读之前判定的结果：true = 要从 iCloud 下载；nil = 没判定出来。
    var fromICloud: Bool? { lock.lock(); defer { lock.unlock() }; return _fromICloud }
    func setFromICloud(_ value: Bool) { lock.lock(); _fromICloud = value; lock.unlock() }

    func record(_ value: Double) {
        lock.lock(); count += 1; last = value; lock.unlock()
    }

    func snapshot() -> (count: Int, last: Double) {
        lock.lock(); defer { lock.unlock() }
        return (count, last)
    }
}

/// PPassCore `BlobProvider` 端口。
struct FfiBlobProvider: BlobProvider {
    let provider: NativeProvider

    func serve(_ lease: ProviderLease) async throws -> String {
        do {
            let ticket = try await provider.run { try $0.serve(hash: lease.contentHash) }
            provider.setActive(lease)
            return ticket
        } catch let error as FfiError {
            switch error {
            case .SourceFault(let fault): throw fault == "changed" ? ProviderFailure.sourceChanged : ProviderFailure.sourceMissing
            case .Timeout(let msg): throw ProviderFailure.offline(msg)
            default: throw error
            }
        }
    }

    func transferStatus() -> PPassCore.TransferStatus {
        let source = provider.ffi.sourceFault().flatMap(SourceFault.init(rawValue:))
        switch provider.ffi.transferStatus() {
        case .noLease: return .noLease
        case .completed(let hash): return .completed(hash: hash)
        case .aborted(let hash): return .aborted(hash: hash, source: source)
        case .inProgress(let connected, let idle, let sent, let byteIdle):
            return .inProgress(connected: connected, idleForMs: idle.map(Int64.init(clamping:)),
                               bytesSent: sent.map(Int64.init(clamping:)),
                               byteIdleForMs: byteIdle.map(Int64.init(clamping:)), source: source)
        }
    }

    /// 暂停/中止时先停在飞连接再 revoke（仅 stop 不 revoke 会导致同进程后续连接全部被立即拒绝）。
    func pause(_ lease: ProviderLease) {
        guard provider.takeActive(matching: lease) != nil else { return }
        provider.ffi.stopActiveFetch()
        provider.ffi.revoke()
    }
    func releaseRetention(_ lease: ProviderLease) { provider.ffi.releaseRetention() }
}

struct OSLogger: CoreLogger {
    func log(_ message: String) { AppLog.log(message) }
}

/// 探测前预热绑定 provider endpoint，与 hello 并行连中继（短任务窗口内避免首张 serve 冷绑定开销）；失败不挡探测。
struct PrewarmingProbe: DesktopProbe {
    let provider: NativeProvider
    let inner: DesktopProbe
    let logger: CoreLogger

    func probe() async -> ProbeResult {
        let started = Date()
        do {
            try await provider.run { try $0.prewarm() }
            logger.log("provider prewarm: endpoint bound in \(Int(Date().timeIntervalSince(started) * 1000))ms")
        } catch {
            logger.log("provider prewarm failed; serve binds instead: \(error)")
        }
        return await inner.probe()
    }
}

/// 非前台且引擎空闲时立即释放 provider endpoint（iOS 退后台很快被挂起，不设宽限期）；store 不关。
final class ProviderIdleParker: @unchecked Sendable {
    static let retryMs: UInt64 = 2_000

    private let provider: NativeProvider
    private let logger: CoreLogger
    private let lock = NSLock()
    /// 后台任务拉起的进程收不到 scenePhase 变化，初始按非前台；前台启动时 `.active` 会立即置 true。
    private var foreground = false
    private var engineBusy = false
    /// 每次「空闲 ↔ 不空闲」变化加一；回收任务只在自己那一代仍然空闲时动手。
    private var generation = 0
    private var reaping = false

    init(provider: NativeProvider, logger: CoreLogger) {
        self.provider = provider
        self.logger = logger
    }

    func setForeground(_ visible: Bool) { update { $0.foreground = visible } }
    func setEngineBusy(_ busy: Bool) { update { $0.engineBusy = busy } }

    private var idle: Bool { !foreground && !engineBusy }

    private func update(_ change: (ProviderIdleParker) -> Void) {
        lock.lock()
        let wasIdle = idle
        change(self)
        let nowIdle = idle
        if wasIdle != nowIdle { generation += 1 }
        let start = nowIdle && !reaping
        if start { reaping = true }
        let gen = generation
        lock.unlock()
        if start { Task.detached(priority: .utility) { [weak self] in await self?.reap(from: gen) } }
    }

    private func stillIdle(_ gen: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return idle && generation == gen
    }

    private func reap(from gen: Int) async {
        var gen = gen
        while true {
            if stillIdle(gen) {
                if provider.ffi.park() {
                    logger.log("provider: park ok (background, engine idle; endpoint closed if it was bound)")
                    break
                }
                logger.log("provider: idle but desktop still connected; retrying in \(Self.retryMs)ms")
                try? await Task.sleep(nanoseconds: Self.retryMs * 1_000_000)
                continue
            }
            // 这一代已经不空闲；若中途又回到空闲（新的一代），接着按新的一代回收，否则收工。
            lock.lock()
            let again = idle
            if again { gen = generation } else { reaping = false }
            lock.unlock()
            if !again { return }
        }
        lock.lock(); reaping = false; lock.unlock()
    }
}
