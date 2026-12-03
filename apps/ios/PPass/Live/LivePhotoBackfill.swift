import Foundation
import Photos
import PPassCore
import PPassMedia
import PPassTransport

/// Live Photo 配对视频（`.pairedVideo`）回填前置条件快照。
struct LivePhotoBackfillConditions: Equatable, Sendable {
    let paired: Bool
    let pausedByUser: Bool
    let autoRuleEnabled: Bool
    let backgroundBackupEnabled: Bool
    let isForeground: Bool
    let wifiOnly: Bool
    let onUnmetered: Bool
    let batteryLow: Bool
    let hasPhotoAccess: Bool
}

enum LivePhotoBackfillSkipReason: Equatable, Sendable {
    case notPaired
    case pausedByUser
    case autoRuleDisabled
    case backgroundBackupDisabled
    case wifiRequired
    case batteryLow
    case noPhotoAccess
}

/// 门禁级守卫（AGENTS.md「尊重用户停掉的服务」）：
/// 用户手动暂停备份（`pausedByUser`）或关闭自动备份规则（`autoRuleEnabled == false`）时，
/// 任何前台/后台回填调度都必须立即拒绝执行，绝不偷偷拉起。
enum LivePhotoBackfillGate {
    static func evaluate(_ c: LivePhotoBackfillConditions) -> LivePhotoBackfillSkipReason? {
        guard c.paired else { return .notPaired }
        guard !c.pausedByUser else { return .pausedByUser }
        guard c.autoRuleEnabled else { return .autoRuleDisabled }
        if !c.isForeground && !c.backgroundBackupEnabled {
            return .backgroundBackupDisabled
        }
        if c.wifiOnly && !c.onUnmetered {
            return .wifiRequired
        }
        guard !c.batteryLow else { return .batteryLow }
        guard c.hasPhotoAccess else { return .noPhotoAccess }
        return nil
    }
}

/// 提取到真实 `.pairedVideo` 临时文件并算好 BLAKE3 后的上传绑定端口。
enum CompanionUploadOutcome: Equatable, Sendable {
    case uploaded
    case networkUnavailable
    case failed(String)
}

/// 单次伴随 MOV 上传元数据（用于构造 `flow.offer` 的文件名、MIME、拍摄时间与来源相册线索）。
struct CompanionUploadMetadata: Equatable, Sendable {
    let fileName: String
    let mimeType: String
    let sizeBytes: Int64
    let captureAtMs: Int64
    let sourceAlbum: String?

    init(
        fileName: String,
        mimeType: String = "video/quicktime",
        sizeBytes: Int64,
        captureAtMs: Int64 = 0,
        sourceAlbum: String? = nil
    ) {
        self.fileName = fileName
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.captureAtMs = captureAtMs
        self.sourceAlbum = sourceAlbum
    }
}

protocol CompanionClipUploading: AnyObject, Sendable {
    func uploadCompanionClip(
        order: CompanionOrder,
        fileURL: URL,
        companionHash: String,
        metadata: CompanionUploadMetadata
    ) async -> CompanionUploadOutcome

    func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome
}

extension CompanionClipUploading {
    func uploadCompanionClip(
        order: CompanionOrder,
        fileURL: URL,
        companionHash: String,
        metadata: CompanionUploadMetadata
    ) async -> CompanionUploadOutcome {
        await uploadCompanionClip(order: order, fileURL: fileURL, companionHash: companionHash)
    }

    func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome {
        let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let name = fileURL.lastPathComponent.isEmpty ? "IMG_LIVE.MOV" : fileURL.lastPathComponent
        return await uploadCompanionClip(
            order: order,
            fileURL: fileURL,
            companionHash: companionHash,
            metadata: CompanionUploadMetadata(fileName: name, mimeType: "video/quicktime", sizeBytes: size)
        )
    }
}

final class NoopCompanionClipUploader: CompanionClipUploading, @unchecked Sendable {
    func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome {
        .failed("companion upload bridge not yet wired")
    }
}

/// #2264: 将 `.MOV` 临时文件导入本机 iroh-blobs provider 的最小端口（生产 = `NativeProvider` FFI；单测可注入假实现）。
protocol CompanionBlobImporting: Sendable {
    func importCompanionFile(at url: URL) async throws -> (hash: String, sizeBytes: Int64)
    func releaseCompanionBlob(hash: String)
}

struct FfiCompanionBlobImporter: CompanionBlobImporting {
    let provider: NativeProvider

    func importCompanionFile(at url: URL) async throws -> (hash: String, sizeBytes: Int64) {
        let path = url.path
        let imported = try await provider.run { try $0.importFile(path: path) }
        return (hash: imported.hash, sizeBytes: Int64(imported.size))
    }

    func releaseCompanionBlob(hash: String) {
        try? provider.ffi.release(hash: hash)
    }
}

/// #2264: 元数据级 Live Photo 探测（只读 PHAsset 元数据，绝不触发 iCloud 下载或读文件字节）。
protocol LivePhotoAssetChecking: Sendable {
    func livePhotoMediaIds(among mediaIds: [String]) -> Set<String>
    func captureAtMs(for mediaId: String) -> Int64
}

struct PhotoKitLivePhotoChecker: LivePhotoAssetChecking {
    func livePhotoMediaIds(among mediaIds: [String]) -> Set<String> {
        guard !mediaIds.isEmpty else { return [] }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: mediaIds, options: nil)
        var result = Set<String>()
        fetched.enumerateObjects { asset, _, _ in
            if asset.mediaType == .image, asset.mediaSubtypes.contains(.photoLive) {
                result.insert(asset.localIdentifier)
            }
        }
        return result
    }

    func captureAtMs(for mediaId: String) -> Int64 {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [mediaId], options: nil).firstObject else {
            return 0
        }
        return PhotoMediaSource.capturedAtMs(asset) ?? 0
    }
}

/// 主图 `FlowEngine` 与 Live Photo 伴随回填共用单租约 `NativeProvider` 的交接互斥门控：
/// - 伴随回填进入 `serve` / `setActive` / `pause` 前必须非阻塞取得回填槽位；
/// - 主引擎进入 `serve` 时若回填正持有槽位，立即触发回填取消并等待回填完成 `pause` 释放槽位后主引擎才进入 `serve`；
/// - 回填永不阻塞等待主引擎，主引擎仅等待回填的本地同步 `pause` 收尾，不存在环形等待或死锁风险。
final class ProviderLeaseCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private let isEngineBusy: @Sendable () -> Bool
    private var primaryActive = false
    private var primaryWaiters = 0
    private var nextBackfillToken: UInt64 = 0
    private var activeBackfillToken: UInt64?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var onPrimaryPreempt: (@Sendable () -> Void)?

    init(isEngineBusy: @escaping @Sendable () -> Bool = { false }) {
        self.isEngineBusy = isEngineBusy
    }

    func setOnPrimaryPreempt(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { onPrimaryPreempt = handler }
    }

    var isPrimaryPreempting: Bool {
        lock.withLock { primaryActive || primaryWaiters > 0 || isEngineBusy() }
    }

    var hasActiveBackfillHolder: Bool {
        lock.withLock { activeBackfillToken != nil }
    }

    /// 原子获取唯一单调递增值作为本次回填租约标识；仅匹配该标识的持有者可以释放，防止旧任务 `defer` 误清后续持有者。
    func tryAcquireForBackfill() -> UInt64? {
        lock.withLock {
            if primaryActive || primaryWaiters > 0 || activeBackfillToken != nil || isEngineBusy() {
                return nil
            }
            nextBackfillToken &+= 1
            let token = nextBackfillToken
            activeBackfillToken = token
            return token
        }
    }

    func releaseBackfill(_ token: UInt64) {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard activeBackfillToken == token else { return [] }
            activeBackfillToken = nil
            let current = waiters
            waiters.removeAll()
            return current
        }
        for cont in toResume {
            cont.resume()
        }
    }

    func acquireForPrimary() async {
        let (needWait, preempt): (Bool, (@Sendable () -> Void)?) = lock.withLock {
            if activeBackfillToken == nil {
                primaryActive = true
                return (false, nil)
            }
            primaryWaiters += 1
            return (true, onPrimaryPreempt)
        }
        guard needWait else { return }
        preempt?()
        while true {
            let acquired: Bool = lock.withLock {
                if activeBackfillToken == nil {
                    primaryWaiters = max(primaryWaiters - 1, 0)
                    primaryActive = true
                    return true
                }
                return false
            }
            if acquired { return }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let resumeImmediately: Bool = lock.withLock {
                    if activeBackfillToken == nil { return true }
                    waiters.append(cont)
                    return false
                }
                if resumeImmediately {
                    cont.resume()
                }
            }
        }
    }

    func releasePrimary() {
        lock.withLock { primaryActive = false }
    }
}

/// 主图 `FlowEngine` 使用的 `BlobProvider` 协调包装：进入 `serve` 前经 `ProviderLeaseCoordinator`
/// 触发并等待在途伴随回填完成 `pause` 收尾，保证单租约 `NativeProvider` 零并发 `serve` 重叠。
struct PrimaryCoordinatedBlobProvider: BlobProvider {
    let inner: any BlobProvider
    let coordinator: ProviderLeaseCoordinator

    func serve(_ lease: ProviderLease) async throws -> String {
        await coordinator.acquireForPrimary()
        do {
            // 等待回填释放期间若主图任务已被取消，立刻释放 primaryActive 并中止，绝不调用原生 serve。
            try Task.checkCancellation()
            return try await inner.serve(lease)
        } catch {
            coordinator.releasePrimary()
            throw error
        }
    }

    func transferStatus() -> PPassCore.TransferStatus {
        inner.transferStatus()
    }

    func pause(_ lease: ProviderLease) {
        inner.pause(lease)
        coordinator.releasePrimary()
    }

    func releaseRetention(_ lease: ProviderLease) {
        inner.releaseRetention(lease)
        coordinator.releasePrimary()
    }
}

/// #2264: Live Photo 配对 `.MOV` 生产上传器（复用原生 `Provider` + `flow.offer` 通道）：
/// - 握手校验桌面支持 `livephoto.v1`（老桌面不传且不误标完成/失败）；
/// - 使用独立 `queue_sequence` 命名空间（`1 << 46 + order.id`）与 `companion-<id>` 租约，绝不与主图或手选序列冲突；
/// - 携带 `pair_role = "companion"`、`pair_kind = "live_photo"`、`pair_primary_hash = order.primaryHash`；
/// - 桌面去重命中时单次往返即收四字段回执完成并幂等登记 `asset_pair`，零重复落盘；
/// - 取消（用户暂停 / 关自动备份 / 退后台）立即停本地传输并发有界 `flow.suspend`。
final class FlowCompanionClipUploader: CompanionClipUploading, @unchecked Sendable {
    /// 与普通 `orders`（含 `adoptDesktop` `nowMs`）及 `PickedQueue`（`1 << 40`）完全隔离的 `queue_sequence` 基址。
    static let queueSequenceBase: Int64 = 1 << 46
    /// 连续无发送字节进展的最大等待时长（只要 `bytesSent` 增长即重置截止时间，不再因固定轮询次数中断大文件慢速传输）。
    static let defaultNoProgressTimeoutMs: Int64 = 30_000
    static let defaultPollIntervalMs: Int64 = 250

    private struct FlowTupleKey: Hashable, Sendable {
        let queueSequence: UInt64
        let pairingId: String
        let leaseToken: String
    }

    private let importer: any CompanionBlobImporting
    private let blobProvider: any BlobProvider
    private let desktop: any FlowDesktop
    private let currentPairingId: @Sendable () -> String?
    private let leaseCoordinator: ProviderLeaseCoordinator
    private let pairingLoss: PairingLoss
    private let logger: CoreLogger
    private let sleepMs: @Sendable (Int64) async throws -> Void
    private let clockMs: @Sendable () -> Int64
    private let onAwaitingPendingSuspend: (@Sendable () -> Void)?
    private let pollIntervalMs: Int64
    private let noProgressTimeoutMs: Int64
    private let capabilityLock = NSLock()
    private var verifiedLivePhotoPairingId: String?
    private let suspendLock = NSLock()
    private var nextSuspendId: UInt64 = 0
    private var pendingSuspends: [FlowTupleKey: (id: UInt64, task: Task<Void, Never>)] = [:]

    init(
        importer: any CompanionBlobImporting,
        blobProvider: any BlobProvider,
        desktop: any FlowDesktop,
        currentPairingId: @escaping @Sendable () -> String?,
        isEngineBusy: @escaping @Sendable () -> Bool = { false },
        leaseCoordinator: ProviderLeaseCoordinator? = nil,
        pairingLoss: PairingLoss = PairingLoss(),
        logger: CoreLogger = NoopLogger(),
        pollIntervalMs: Int64 = FlowCompanionClipUploader.defaultPollIntervalMs,
        noProgressTimeoutMs: Int64 = FlowCompanionClipUploader.defaultNoProgressTimeoutMs,
        clockMs: @escaping @Sendable () -> Int64 = { Int64(ProcessInfo.processInfo.systemUptime * 1000) },
        sleepMs: (@Sendable (Int64) async throws -> Void)? = nil,
        onAwaitingPendingSuspend: (@Sendable () -> Void)? = nil
    ) {
        self.importer = importer
        self.blobProvider = blobProvider
        self.desktop = desktop
        self.currentPairingId = currentPairingId
        self.leaseCoordinator = leaseCoordinator ?? ProviderLeaseCoordinator(isEngineBusy: isEngineBusy)
        self.pairingLoss = pairingLoss
        self.logger = logger
        self.pollIntervalMs = max(pollIntervalMs, 1)
        self.noProgressTimeoutMs = max(noProgressTimeoutMs, 1)
        self.clockMs = clockMs
        self.sleepMs = sleepMs ?? { ms in
            try await Task.sleep(nanoseconds: UInt64(max(0, ms)) * 1_000_000)
        }
        self.onAwaitingPendingSuspend = onAwaitingPendingSuspend
    }

    static func queueSequence(for companionOrderId: Int64) -> Int64 {
        queueSequenceBase + companionOrderId
    }

    static func leaseToken(for companionOrderId: Int64) -> String {
        "companion-\(companionOrderId)"
    }

    func uploadCompanionClip(
        order: CompanionOrder,
        fileURL: URL,
        companionHash: String,
        metadata: CompanionUploadMetadata
    ) async -> CompanionUploadOutcome {
        // 与 FlowEngine 对齐：同台电脑重配后 adoptDesktop 会保留存量订单（含旧 pairingId），
        // 统一使用当前活跃 pairingId 发起 companion offer，避免存量 Live Photo 永久卡在 pending。
        guard let pairingId = currentPairingId(), !pairingId.isEmpty else {
            return .networkUnavailable
        }
        if leaseCoordinator.isPrimaryPreempting {
            return .networkUnavailable
        }
        guard LiveTimeline.isContentHash(companionHash), LiveTimeline.isContentHash(order.primaryHash) else {
            return .failed("invalid companion or primary content hash")
        }
        guard metadata.sizeBytes > 0 else {
            return .failed("companion mov has zero bytes")
        }

        // 1. 核对桌面声明 livephoto.v1 能力（老桌面跳过不消耗重试次数、不标完成）。
        switch await ensureLivePhotoCapability(pairingId: pairingId) {
        case .supported:
            break
        case .unsupported, .unreachable:
            return .networkUnavailable
        }

        if Task.isCancelled || leaseCoordinator.isPrimaryPreempting { return .networkUnavailable }

        // 2. 通过 Rust Provider FFI 导入临时 MOV 并核对 BLAKE3 哈希与字节数。
        let imported: (hash: String, sizeBytes: Int64)
        do {
            imported = try await importer.importCompanionFile(at: fileURL)
        } catch is CancellationError {
            return .networkUnavailable
        } catch {
            logger.log("live-backfill: import companion failed: \(error)")
            return .failed("import failed: \(error)")
        }
        defer { importer.releaseCompanionBlob(hash: imported.hash) }

        guard imported.sizeBytes > 0, imported.hash.lowercased() == companionHash.lowercased() else {
            logger.log("live-backfill: imported companion hash/size mismatch")
            return .failed("imported companion hash mismatch")
        }

        let seq = Self.queueSequence(for: order.id)
        let leaseToken = Self.leaseToken(for: order.id)
        let tupleKey = FlowTupleKey(queueSequence: UInt64(seq), pairingId: pairingId, leaseToken: leaseToken)

        // 若同一 tuple 前一次取消的远端 suspendFetch 仍在途，必须等待其结束再重发 offer，
        // 防止迟到的 suspendFetch 把新一次重试上传在桌面端误暂停（不同订单与主引擎不受阻塞）。
        await waitForPendingSuspend(for: tupleKey)
        if Task.isCancelled || leaseCoordinator.isPrimaryPreempting {
            return .networkUnavailable
        }

        // 3. 在进入单租约 NativeProvider serve 前原子取得带唯一标识的交接门控，彻底消除与主 FlowEngine 的 TOCTOU 竞态。
        guard let backfillToken = leaseCoordinator.tryAcquireForBackfill() else {
            return .networkUnavailable
        }

        let lease = ProviderLease(orderId: seq, leaseToken: leaseToken, contentHash: imported.hash)
        var leaseStarted = false
        var leaseSettled = false
        defer {
            if leaseStarted && !leaseSettled {
                blobProvider.pause(lease)
            }
            leaseCoordinator.releaseBackfill(backfillToken)
        }

        let ticket: String
        do {
            ticket = try await blobProvider.serve(lease)
            leaseStarted = true
        } catch is CancellationError {
            return .networkUnavailable
        } catch let failure as ProviderFailure {
            switch failure {
            case .offline:
                return .networkUnavailable
            case .sourceMissing, .sourceChanged:
                return .failed("companion temp source unavailable")
            }
        } catch {
            logger.log("live-backfill: serve companion failed: \(error)")
            return .networkUnavailable
        }

        if Task.isCancelled || leaseCoordinator.isPrimaryPreempting {
            blobProvider.pause(lease)
            leaseSettled = true
            return .networkUnavailable
        }

        let fileName = metadata.fileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "IMG_\(order.primaryHash.prefix(8)).MOV"
            : metadata.fileName
        let mimeType = metadata.mimeType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "video/quicktime"
            : metadata.mimeType
        let fetch = FlowFetchRequest(
            queueSequence: UInt64(seq),
            pairingId: pairingId,
            leaseToken: leaseToken,
            contentHash: imported.hash,
            fileName: fileName,
            mediaType: mimeType,
            provider: ticket,
            captureAtMs: metadata.captureAtMs,
            sizeBytes: imported.sizeBytes,
            source: nil,
            sourceAlbum: metadata.sourceAlbum,
            sourceKind: "library",
            pairGroupId: nil,
            pairRole: "companion",
            pairKind: "live_photo",
            pairPrimaryHash: order.primaryHash
        )
        let tuple = FlowTupleRef(queueSequence: fetch.queueSequence, pairingId: fetch.pairingId, leaseToken: fetch.leaseToken)

        do {
            let reply = try await desktop.offer(fetch)
            if let done = try acceptIfCompleted(reply, fetch: fetch, lease: lease) {
                leaseSettled = true
                return done
            }
            let polled = try await pollUntilSettled(fetch: fetch, tuple: tuple, lease: lease, pairingId: pairingId)
            leaseSettled = true
            return polled
        } catch is CancellationError {
            leaseSettled = true
            await suspendAfterCancel(tuple: tuple, tupleKey: tupleKey, lease: lease, backfillToken: backfillToken)
            return .networkUnavailable
        } catch let rejected as DesktopRejected {
            blobProvider.pause(lease)
            leaseSettled = true
            pairingLoss.record(pairingId: pairingId, failure: rejected)
            if rejected.reasonClass == .itemFailure {
                return .failed("desktop rejected companion: \(rejected.reason)")
            }
            return .networkUnavailable
        } catch {
            if Task.isCancelled {
                leaseSettled = true
                await suspendAfterCancel(tuple: tuple, tupleKey: tupleKey, lease: lease, backfillToken: backfillToken)
                return .networkUnavailable
            }
            blobProvider.pause(lease)
            leaseSettled = true
            logger.log("live-backfill: companion offer/poll error: \(error)")
            return .networkUnavailable
        }
    }

    private enum CapabilityCheck {
        case supported, unsupported, unreachable
    }

    private func ensureLivePhotoCapability(pairingId: String) async -> CapabilityCheck {
        if capabilityLock.withLock({ verifiedLivePhotoPairingId == pairingId }) {
            return .supported
        }
        do {
            let hello = try await desktop.hello()
            if hello.capabilities.contains(Capabilities.livephoto) {
                capabilityLock.withLock { verifiedLivePhotoPairingId = pairingId }
                return .supported
            }
            logger.log("live-backfill: desktop does not advertise \(Capabilities.livephoto); deferring")
            return .unsupported
        } catch let rejected as DesktopRejected {
            pairingLoss.record(pairingId: pairingId, failure: rejected)
            return .unreachable
        } catch {
            return .unreachable
        }
    }

    private func acceptIfCompleted(
        _ reply: FlowStatusReply,
        fetch: FlowFetchRequest,
        lease: ProviderLease
    ) throws -> CompanionUploadOutcome? {
        switch try flowStatusPollOutcome(reply) {
        case let .completed(receipt):
            _ = try relayFlowCompletion(receipt, fetch)
            blobProvider.releaseRetention(lease)
            return .uploaded
        case .cancelled:
            blobProvider.pause(lease)
            return .networkUnavailable
        case .keepPolling:
            return nil
        }
    }

    private func pollUntilSettled(
        fetch: FlowFetchRequest,
        tuple: FlowTupleRef,
        lease: ProviderLease,
        pairingId: String
    ) async throws -> CompanionUploadOutcome {
        var lastSentBytes: Int64 = 0
        var lastProgressAtMs = clockMs()

        while true {
            try Task.checkCancellation()
            if currentPairingId() != pairingId || leaseCoordinator.isPrimaryPreempting {
                blobProvider.pause(lease)
                return .networkUnavailable
            }
            let local = blobProvider.transferStatus()
            switch local {
            case let .aborted(_, source):
                if source != nil {
                    blobProvider.pause(lease)
                    return .failed("companion source fault while serving")
                }
                let reply = try await desktop.status(tuple)
                if let done = try acceptIfCompleted(reply, fetch: fetch, lease: lease) {
                    return done
                }
                blobProvider.pause(lease)
                return .networkUnavailable
            case let .inProgress(_, _, bytesSent, _, _):
                if let sent = bytesSent, sent > lastSentBytes {
                    lastSentBytes = sent
                    lastProgressAtMs = clockMs()
                }
            case .completed, .noLease:
                break
            }

            if clockMs() - lastProgressAtMs >= noProgressTimeoutMs {
                blobProvider.pause(lease)
                return .networkUnavailable
            }

            try await sleepMs(pollIntervalMs)
            try Task.checkCancellation()
            if currentPairingId() != pairingId || leaseCoordinator.isPrimaryPreempting {
                blobProvider.pause(lease)
                return .networkUnavailable
            }
            let reply = try await desktop.status(tuple)
            if let done = try acceptIfCompleted(reply, fetch: fetch, lease: lease) {
                return done
            }
        }
    }

    private func waitForPendingSuspend(for tupleKey: FlowTupleKey) async {
        while true {
            let pending = suspendLock.withLock { pendingSuspends[tupleKey]?.task }
            guard let pending else { return }
            onAwaitingPendingSuspend?()
            await pending.value
            if Task.isCancelled { return }
        }
    }

    private func suspendAfterCancel(
        tuple: FlowTupleRef,
        tupleKey: FlowTupleKey,
        lease: ProviderLease,
        backfillToken: UInt64
    ) async {
        // 先同步 pause 释放本机 NativeProvider 租约，并登记该 tuple 的在途 suspendTask 后立刻交还自己的槽位标识，
        // 保证主引擎与其它订单零等待，同时同一 tuple 的重试在发新 offer 前会等待本次 suspendFetch 完成。
        blobProvider.pause(lease)
        let desktop = self.desktop
        let suspendTask: Task<Void, Never> = suspendLock.withLock {
            nextSuspendId &+= 1
            let myId = nextSuspendId
            let previous = pendingSuspends[tupleKey]?.task
            let task = Task.detached(priority: .utility) { [weak self] in
                defer {
                    if let self {
                        self.suspendLock.withLock {
                            if self.pendingSuspends[tupleKey]?.id == myId {
                                self.pendingSuspends.removeValue(forKey: tupleKey)
                            }
                        }
                    }
                }
                if let previous { await previous.value }
                try? await desktop.suspendFetch(tuple)
            }
            pendingSuspends[tupleKey] = (id: myId, task: task)
            return task
        }
        leaseCoordinator.releaseBackfill(backfillToken)
        await suspendTask.value
    }
}

enum LivePhotoBackfillRunResult: Equatable, Sendable {
    case skipped(LivePhotoBackfillSkipReason)
    case empty
    case processed(confirmed: Int, skippedEdited: Int, failed: Int, deferred: Int)
    case stoppedMidRun(LivePhotoBackfillSkipReason)
}

/// Live Photo 配对 MOV 低扰回填调度器（复用 PR #2268 的 `companion_orders` 与 `OriginalFetcher.fetchPairedVideoAndHash`）。
actor LivePhotoBackfillCoordinator {
    static let batchSize = 8
    static let seedScanPageSize = 128

    private let store: OrderStore
    private let fetcher: OriginalFetcher
    private let hasher: ContentHasher
    private let uploader: CompanionClipUploading
    private let conditionsProvider: @Sendable (_ isForeground: Bool) -> LivePhotoBackfillConditions
    private let isForegroundProvider: (@Sendable () -> Bool)?
    private let currentPairingId: (@Sendable () -> String?)?
    private let livePhotoChecker: (any LivePhotoAssetChecking)?
    private let sourceAlbumResolver: (@Sendable (Order) -> String?)?
    private let isEngineBusy: @Sendable () -> Bool
    private let logger: CoreLogger
    private var activeTask: Task<LivePhotoBackfillRunResult, Never>?
    private var activeTaskGeneration: UInt64 = 0
    /// 上一个已取消但尚未完成退出清理的批次屏障：新批次在重领订单前先等待其完成订单退回，避免跨批次争抢同一订单。
    private var drainingTask: Task<LivePhotoBackfillRunResult, Never>?
    /// 每个 `.uploading` 订单当前归属的批次代次（防止旧取消批次把新批次重新认领的订单退回 `.pending`）。
    private var claimedOrderOwners: [Int64: UInt64] = [:]

    var hasActiveTask: Bool { activeTask != nil }

    init(
        store: OrderStore,
        fetcher: OriginalFetcher,
        hasher: ContentHasher,
        uploader: CompanionClipUploading,
        conditions: @escaping @Sendable (_ isForeground: Bool) -> LivePhotoBackfillConditions,
        isForegroundProvider: (@Sendable () -> Bool)? = nil,
        currentPairingId: (@Sendable () -> String?)? = nil,
        livePhotoChecker: (any LivePhotoAssetChecking)? = nil,
        sourceAlbumResolver: (@Sendable (Order) -> String?)? = nil,
        isEngineBusy: @escaping @Sendable () -> Bool = { false },
        logger: CoreLogger
    ) {
        self.store = store
        self.fetcher = fetcher
        self.hasher = hasher
        self.uploader = uploader
        self.conditionsProvider = conditions
        self.isForegroundProvider = isForegroundProvider
        self.currentPairingId = currentPairingId
        self.livePhotoChecker = livePhotoChecker
        self.sourceAlbumResolver = sourceAlbumResolver
        self.isEngineBusy = isEngineBusy
        self.logger = logger
    }

    private func currentConditions(fallbackForeground: Bool) -> LivePhotoBackfillConditions {
        conditionsProvider(isForegroundProvider?() ?? fallbackForeground)
    }

    func canStart(isForeground: Bool) -> Bool {
        LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: isForeground)) == nil
    }

    /// 若用户已暂停备份 / 关掉自动备份 / 条件不满足则立即跳过，绝不触碰 PhotoKit 或网络。
    @discardableResult
    func runIfAllowed(isForeground: Bool) async -> LivePhotoBackfillRunResult {
        if let skip = LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: isForeground)) {
            return .skipped(skip)
        }
        if let activeTask {
            return await activeTask.value
        }
        activeTaskGeneration &+= 1
        let myGeneration = activeTaskGeneration
        let previousDraining = drainingTask
        drainingTask = nil
        let task = Task { [weak self] () -> LivePhotoBackfillRunResult in
            guard let self else { return .empty }
            if let previousDraining {
                _ = await previousDraining.value
            }
            if Task.isCancelled { return .empty }
            return await self.executeBatch(isForeground: isForeground, batchGeneration: myGeneration)
        }
        activeTask = task
        let result = await task.value
        if activeTaskGeneration == myGeneration {
            activeTask = nil
        }
        return result
    }

    /// 用户手动暂停或关掉自动备份时调用，立即中止在途回填，并保留退出屏障供下一批次串行接手。
    func cancelForUserStop() {
        activeTaskGeneration &+= 1
        if let running = activeTask {
            running.cancel()
            drainingTask = running
            activeTask = nil
        }
    }

    /// App 退入后台时重检实时前后台门禁：若后台备份关闭则立即中止在途回填，开启时保持运行。
    func handleAppDidEnterBackground() {
        if LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: false)) != nil {
            cancelForUserStop()
        }
    }

    /// 扫描已确认（先静图后配对 MOV）的 PhotoKit 订单，将尚未登记的 `.photoLive` 资产幂等写入 `companion_orders`。
    private func seedConfirmedLivePhotoOrders(isForeground: Bool) -> LivePhotoBackfillSkipReason? {
        guard let checker = livePhotoChecker else { return nil }
        var afterId: Int64 = 0
        while true {
            if Task.isCancelled { return nil }
            if let skip = LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: isForeground)) {
                return skip
            }
            let page: [Order]
            do {
                page = try store.confirmedWithHashAfter(afterId, limit: Self.seedScanPageSize)
            } catch {
                logger.log("live-backfill: seed scan failed: \(error)")
                return nil
            }
            guard !page.isEmpty else { return nil }
            afterId = page.last?.id ?? afterId

            var unrecorded: [(order: Order, primaryHash: String)] = []
            for order in page {
                guard !order.mediaId.hasPrefix("folder:"),
                      let hash = order.contentHash,
                      !hash.isEmpty
                else { continue }
                if (try? store.companionOrder(mediaId: order.mediaId, primaryHash: hash)) != nil {
                    continue
                }
                unrecorded.append((order: order, primaryHash: hash))
            }
            guard !unrecorded.isEmpty else { continue }
            let liveIds = checker.livePhotoMediaIds(among: unrecorded.map(\.order.mediaId))
            let activePairingId = currentPairingId?()
            for item in unrecorded where liveIds.contains(item.order.mediaId) {
                let effectivePairingId = (activePairingId?.isEmpty == false ? activePairingId : nil) ?? item.order.pairingId
                do {
                    _ = try store.upsertCompanionOrder(
                        NewCompanionOrder(
                            mediaId: item.order.mediaId,
                            primaryHash: item.primaryHash,
                            pairingId: effectivePairingId
                        )
                    )
                } catch {
                    logger.log("live-backfill: seed upsert failed: \(error)")
                }
            }
        }
    }

    /// 仅当订单仍归属当前批次 `batchGeneration` 时才迁移状态并释放归属，
    /// 彻底防止已取消旧批次退出时把新批次重新认领并正在 `.uploading` 的同一订单抹回 `.pending`。
    @discardableResult
    private func releaseClaimAndTransition(
        orderId: Int64,
        batchGeneration: UInt64,
        to nextState: CompanionOrderState,
        companionHash: String? = nil,
        countAttempt: Bool = false
    ) -> Bool {
        guard claimedOrderOwners[orderId] == batchGeneration else {
            return false
        }
        claimedOrderOwners.removeValue(forKey: orderId)
        return (try? store.transitionCompanionOrder(
            orderId,
            expected: [.uploading],
            to: nextState,
            countAttempt: countAttempt,
            companionHash: companionHash
        )) == true
    }

    private func executeBatch(isForeground: Bool, batchGeneration: UInt64) async -> LivePhotoBackfillRunResult {
        if let skip = LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: isForeground)) {
            return .skipped(skip)
        }
        // 不与主图 FlowEngine 抢单租约 NativeProvider；主图轮结束后由 afterCycle 自动续跑。
        if isEngineBusy() {
            return .empty
        }
        if let skip = seedConfirmedLivePhotoOrders(isForeground: isForeground) {
            return .stoppedMidRun(skip)
        }
        do {
            // 仅在进程内无任何存活批次认领订单时才回收崩溃遗留的 .uploading 订单，
            // 避免正在取消收尾的旧批次被强行回收后被新批次重复认领。
            if claimedOrderOwners.isEmpty {
                _ = try store.requeueUploadingCompanionOrders()
            }
            _ = try store.retryFailedCompanionOrders(maxAttempts: OrderStoreLimits.maxFailures)
        } catch {
            logger.log("live-backfill: queue recovery failed: \(error)")
            return .empty
        }

        let batch: [CompanionOrder]
        do {
            batch = try store.pendingCompanionOrders(limit: Self.batchSize)
        } catch {
            logger.log("live-backfill: fetch pending failed: \(error)")
            return .empty
        }
        guard !batch.isEmpty else { return .empty }

        var confirmed = 0
        var skippedEdited = 0
        var failed = 0
        var deferred = 0

        batchLoop: for order in batch {
            if Task.isCancelled { break }
            // 每处理一条前都重检用户停服务/实时前后台门禁与主引擎忙态，确保中途暂停或退后台立刻收手且不抢租约。
            if let skip = LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: isForeground)) {
                return .stoppedMidRun(skip)
            }
            if isEngineBusy() {
                deferred += 1
                break
            }
            // 若旧取消批次仍持有该订单归属，绝不并发抢领。
            if let existingOwner = claimedOrderOwners[order.id], existingOwner != batchGeneration {
                continue
            }
            guard (try? store.transitionCompanionOrder(order.id, expected: [.pending], to: .uploading)) == true else {
                continue
            }
            claimedOrderOwners[order.id] = batchGeneration
            do {
                let result = try await fetcher.fetchPairedVideoAndHash(assetId: order.mediaId) { url in
                    try self.hasher.blake3Hex(ofFileAt: url)
                }
                switch result {
                case .noPairedVideo:
                    if releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .skippedEdited) {
                        skippedEdited += 1
                    }
                case let .fetched(original, companionHash):
                    defer { original.discard() }
                    try Task.checkCancellation()
                    if let skip = LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: isForeground)) {
                        _ = releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .pending)
                        return .stoppedMidRun(skip)
                    }
                    if isEngineBusy() {
                        _ = releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .pending)
                        deferred += 1
                        break batchLoop
                    }
                    let primaryOrder = try? store.currentForMedia(order.mediaId)
                    let sourceAlbum = primaryOrder.flatMap { sourceAlbumResolver?($0) }
                    let captureAtMs = livePhotoChecker?.captureAtMs(for: order.mediaId) ?? 0
                    let metadata = CompanionUploadMetadata(
                        fileName: original.info.originalFilename,
                        mimeType: original.info.mimeType,
                        sizeBytes: original.sizeBytes,
                        captureAtMs: captureAtMs,
                        sourceAlbum: sourceAlbum
                    )
                    switch await uploader.uploadCompanionClip(
                        order: order,
                        fileURL: original.fileURL,
                        companionHash: companionHash,
                        metadata: metadata
                    ) {
                    case .uploaded:
                        if releaseClaimAndTransition(
                            orderId: order.id,
                            batchGeneration: batchGeneration,
                            to: .confirmed,
                            companionHash: companionHash
                        ) {
                            confirmed += 1
                        }
                    case .networkUnavailable:
                        _ = releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .pending)
                        deferred += 1
                        // 桌面离线 / 未声明 livephoto.v1 / 主引擎已抢占：立即终止本批，不再无意义拉取并哈希剩余 MOV。
                        break batchLoop
                    case .failed:
                        if releaseClaimAndTransition(
                            orderId: order.id,
                            batchGeneration: batchGeneration,
                            to: .failed,
                            countAttempt: true
                        ) {
                            failed += 1
                        }
                    }
                }
            } catch is CancellationError {
                _ = releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .pending)
                break
            } catch let failure as OriginalFetchFailure {
                switch failure {
                case .sourceMissing:
                    if releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .skippedEdited) {
                        skippedEdited += 1
                    }
                case .network, .localStorageFull:
                    _ = releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .pending)
                    deferred += 1
                case .unavailable:
                    if releaseClaimAndTransition(
                        orderId: order.id,
                        batchGeneration: batchGeneration,
                        to: .failed,
                        countAttempt: true
                    ) {
                        failed += 1
                    }
                }
            } catch {
                if releaseClaimAndTransition(
                    orderId: order.id,
                    batchGeneration: batchGeneration,
                    to: .failed,
                    countAttempt: true
                ) {
                    failed += 1
                }
            }
        }
        return .processed(confirmed: confirmed, skippedEdited: skippedEdited, failed: failed, deferred: deferred)
    }
}
