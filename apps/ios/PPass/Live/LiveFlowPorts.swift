import Foundation
import PPassCore
import PPassMedia
import PPassTransport
import UIKit

/// 原生 iroh-blobs provider（单进程实例，store 位于存储根 `blobs/`）。
/// #2476：移除可变单槽，改为 `pairingLock` 统一排序撤配、新配对启用与 `(pairingId, expectedEpoch)` 令牌签发。
final class NativeProvider: @unchecked Sendable {
    let ffi: Provider
    private let pairingLock = NSLock()
    private var activePairing: (pairingId: String, epoch: UInt64)?

    /// 原生侧 node id 非法时 fail-closed 拒绝所有人；此处只写日志不中断启动或配对。
    @discardableResult
    func applyAllowedPeer(_ nodeId: String?, context: String, logger: CoreLogger) -> Bool {
        do { try ffi.setAllowedPeer(nodeId: nodeId); return true } catch {
            logger.log("\(context): setAllowedPeer failed, no desktop can pull originals: \(error)")
            return false
        }
    }

    /// 启用/切换配对：与撤配在 `pairingLock` 上严格全序串行；若原配对代号变化先 `revoke()` 递增代次再签发新令牌。
    @discardableResult
    func activatePairing(pairingId: String, daemonNodeId: String?, context: String, logger: CoreLogger) -> Bool {
        pairingLock.lock(); defer { pairingLock.unlock() }
        if let existing = activePairing, existing.pairingId != pairingId {
            ffi.revoke()
        }
        let ok = applyAllowedPeer(daemonNodeId, context: context, logger: logger)
        if !pairingId.isEmpty {
            let epoch = ffi.currentRevokeEpoch()
            activePairing = (pairingId, epoch)
        } else {
            activePairing = nil
        }
        return ok
    }

    /// 获取原配对不可变 `(pairingId, expectedEpoch)` 令牌（与撤配、新配对启用严格全序串行）。
    func ownershipToken(for expectedPairingId: String) -> ImportOwnershipToken? {
        pairingLock.lock(); defer { pairingLock.unlock() }
        guard let current = activePairing, current.pairingId == expectedPairingId else { return nil }
        return ImportOwnershipToken(pairingId: current.pairingId, expectedEpoch: current.epoch)
    }

    /// 断开清理：在 `pairingLock` 内清空活跃配对归属、清允许对端并全量 `revoke()`（递增 `revoke_epoch` 与 `lease_gen`、停在飞连接并清全部导入）。
    /// iOS 账本与引擎活过断开（同一台重连仍有效），故此处不关库。
    func teardownForDisconnect(logger: CoreLogger) {
        pairingLock.lock(); defer { pairingLock.unlock() }
        activePairing = nil
        do { try ffi.setAllowedPeer(nodeId: nil) } catch { logger.log("disconnect: clearing allowed peer failed: \(error)") }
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

/// provider 按引用导入，临时文件与手选拷贝须保留到精确 `release(_ handle:)` 为止；按 `importId` 索引，隔离同 hash 多持有者。
final class PhotoImporter: MediaImporter, @unchecked Sendable {
    private let provider: NativeProvider
    private let fetcher: OriginalFetcher
    private let lock = NSLock()
    private var held: [UInt64: FetchedOriginal] = [:]
    private var heldPicked: [UInt64: URL] = [:]
    private let pickedRoot: URL

    init(provider: NativeProvider, tempRoot: URL, pickedRoot: URL) {
        self.provider = provider
        self.pickedRoot = pickedRoot
        fetcher = OriginalFetcher(tempRoot: tempRoot)
        fetcher.purgeLeftovers()
        try? FileManager.default.removeItem(at: pickedRoot)
    }

    func importPicked(_ item: PickedItem, ownership: ImportOwnershipToken) async throws -> ImportResult {
        try await importPicked(item, ownership: ownership, onFetch: { _ in })
    }

    func importPicked(_ item: PickedItem, ownership: ImportOwnershipToken, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
        if let asset = item.payload as? PHAssetPayload { return try await importAsset(asset, item: item, ownership: ownership, onFetch: onFetch) }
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
        let expectedEpoch = ownership.expectedEpoch
        let r: MediaImport
        do {
            r = try await provider.run { try $0.importFile(path: path, expectedEpoch: expectedEpoch) }
        } catch let error as FfiError {
            try? FileManager.default.removeItem(at: copy.deletingLastPathComponent())
            if case .RevokedEpoch = error { return .revokedEpoch }
            throw error
        } catch {
            try? FileManager.default.removeItem(at: copy.deletingLastPathComponent())
            throw error
        }
        // 原生返回同一执行段先建立精确释放兜底，防止取消或登记失败泄漏句柄与拷贝目录。
        let handle = ImportHandle(contentHash: r.hash, importId: r.importId, revokeEpoch: r.revokeEpoch)
        var handedOff = false
        defer {
            if !handedOff {
                _ = try? provider.ffi.releaseImport(hash: handle.contentHash, importId: handle.importId)
                try? FileManager.default.removeItem(at: copy.deletingLastPathComponent())
            }
        }
        try Task.checkCancellation()
        lock.lock()
        heldPicked[handle.importId] = copy
        lock.unlock()
        handedOff = true
        AppLog.log("picked \(item.id) imported bytes=\(r.size) hash=\(r.hash.prefix(16))")
        return .imported(handle: handle, sizeBytes: Int64(r.size))
    }

    private func importAsset(_ asset: PHAssetPayload, item: PickedItem, ownership: ImportOwnershipToken, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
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
        if Task.isCancelled {
            original.discard()
            throw CancellationError()
        }
        let path = original.fileURL.path
        let expectedEpoch = ownership.expectedEpoch
        let r: MediaImport
        do {
            r = try await provider.run { try $0.importFile(path: path, expectedEpoch: expectedEpoch) }
        } catch let error as FfiError {
            original.discard()
            if case .RevokedEpoch = error { return .revokedEpoch }
            throw error
        } catch {
            original.discard()
            throw error
        }
        let handle = ImportHandle(contentHash: r.hash, importId: r.importId, revokeEpoch: r.revokeEpoch)
        var handedOff = false
        defer {
            if !handedOff {
                _ = try? provider.ffi.releaseImport(hash: handle.contentHash, importId: handle.importId)
                original.discard()
            }
        }
        try Task.checkCancellation()
        lock.lock()
        held[handle.importId] = original
        lock.unlock()
        handedOff = true
        return .imported(handle: handle, sizeBytes: Int64(r.size))
    }

    func importMedia(_ details: MediaDetails, ownership: ImportOwnershipToken, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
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
        if Task.isCancelled {
            original.discard()
            throw CancellationError()
        }
        let path = original.fileURL.path
        let expectedEpoch = ownership.expectedEpoch
        let r: MediaImport
        do {
            r = try await provider.run { try $0.importFile(path: path, expectedEpoch: expectedEpoch) }
        } catch let error as FfiError {
            original.discard()
            if case .RevokedEpoch = error { return .revokedEpoch }
            throw error
        } catch {
            original.discard()
            throw error
        }
        let handle = ImportHandle(contentHash: r.hash, importId: r.importId, revokeEpoch: r.revokeEpoch)
        var handedOff = false
        defer {
            if !handedOff {
                _ = try? provider.ffi.releaseImport(hash: handle.contentHash, importId: handle.importId)
                original.discard()
            }
        }
        try Task.checkCancellation()
        lock.lock()
        held[handle.importId] = original
        lock.unlock()
        handedOff = true
        // 真机实测本机原图也会触发系统进度回调，是否在本地以 local= 为准
        let (callbacks, last) = progress.snapshot()
        let locality = progress.fromICloud.map { $0 ? " local=no" : " local=yes" } ?? " local=unknown"
        AppLog.log("original fetched \(LogRedact.id(assetId)) type=\(original.info.resourceType.rawValue) bytes=\(original.sizeBytes) "
            + "progress_callbacks=\(callbacks) last_progress=\(String(format: "%.2f", last)) "
            + "ms=\(Int(Date().timeIntervalSince(started) * 1000)) hash=\(r.hash.prefix(16))\(locality)")
        return .imported(handle: handle, sizeBytes: Int64(r.size))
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

    func release(_ handle: ImportHandle) {
        _ = try? provider.ffi.releaseImport(hash: handle.contentHash, importId: handle.importId)
        lock.lock()
        let fetched = held.removeValue(forKey: handle.importId)
        let pickedCopy = heldPicked.removeValue(forKey: handle.importId)
        lock.unlock()
        fetched?.discard()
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

/// PPassCore `BlobProvider` 端口：无可变单槽，全操作按 `reservationId` 与 `served.leaseGen` 下沉原生原子核验。
struct FfiBlobProvider: BlobProvider {
    static func sourceFailure(_ fault: String) -> ProviderFailure {
        switch SourceFault(rawValue: fault) {
        case .missing: return .sourceMissing
        case .changed: return .sourceChanged
        case .unavailable, nil: return .sourceUnavailable
        }
    }

    let provider: NativeProvider

    func beginServeReservation() -> UInt64 {
        provider.ffi.beginServeReservation()
    }

    func cancelServeReservation(_ reservationId: UInt64) {
        provider.ffi.cancelServeReservation(reservationId: reservationId)
    }

    func serve(_ lease: ProviderLease, reservationId: UInt64) async throws -> ServedProviderLease {
        let handle = lease.handle
        let ffi = provider.ffi
        do {
            let served = try await withTaskCancellationHandler {
                try await provider.run {
                    try $0.serveLeased(
                        hash: handle.contentHash,
                        importId: handle.importId,
                        expectedEpoch: handle.revokeEpoch,
                        reservationId: reservationId
                    )
                }
            } onCancel: {
                ffi.cancelServeReservation(reservationId: reservationId)
            }
            if Task.isCancelled {
                // 返回迟到且任务已取消：按本次精确 `served.leaseGen` 条件停止，绝不触碰同配对新尝试。
                _ = ffi.stopLease(leaseGen: served.leaseGen)
                throw CancellationError()
            }
            return ServedProviderLease(lease: lease, ticket: served.ticket, leaseGen: served.leaseGen)
        } catch let error as FfiError {
            switch error {
            case .SourceFault(let fault): throw Self.sourceFailure(fault)
            case .Timeout(let msg): throw ProviderFailure.offline(msg)
            case .RevokedEpoch: throw ProviderFailure.revokedEpoch
            case .ServeReservationStale: throw ProviderFailure.reservationStale
            default: throw error
            }
        }
    }

    func transferStatus(for served: ServedProviderLease) -> PPassCore.TransferStatus {
        let snapshot = provider.ffi.leaseHealthSnapshot(leaseGen: served.leaseGen)
        let source = snapshot.sourceFault.map { SourceFault(rawValue: $0) ?? .unavailable }
        switch snapshot.status {
        case .noLease: return .noLease
        case .completed(let hash): return .completed(hash: hash)
        case .aborted(let hash): return .aborted(hash: hash, source: source)
        case .inProgress(let connected, let idle, let sent, let byteIdle):
            return .inProgress(connected: connected, idleForMs: idle.map(Int64.init(clamping:)),
                               bytesSent: sent.map(Int64.init(clamping:)),
                               byteIdleForMs: byteIdle.map(Int64.init(clamping:)), source: source)
        }
    }

    /// #2476：暂停仅按代次调用 `stop_lease(lease_gen)`，绝不调用 `revoke()`，保留同轮导入句柄以支撑 `2s + 4s` 短重试。
    func pause(_ served: ServedProviderLease) {
        _ = provider.ffi.stopLease(leaseGen: served.leaseGen)
    }

    func releaseRetention(_ served: ServedProviderLease) {
        _ = provider.ffi.releaseLeaseRetention(leaseGen: served.leaseGen)
    }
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
        if Task.isCancelled { return .unreachable }
        let started = Date()
        do {
            try await provider.run { try $0.prewarm() }
            logger.log("provider prewarm: endpoint bound in \(Int(Date().timeIntervalSince(started) * 1000))ms")
        } catch {
            logger.log("provider prewarm failed; serve binds instead: \(error)")
        }
        if Task.isCancelled { return .unreachable }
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
