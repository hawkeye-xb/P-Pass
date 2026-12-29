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
    let allowsVideo: Bool

    init(
        paired: Bool,
        pausedByUser: Bool,
        autoRuleEnabled: Bool,
        backgroundBackupEnabled: Bool,
        isForeground: Bool,
        wifiOnly: Bool,
        onUnmetered: Bool,
        batteryLow: Bool,
        hasPhotoAccess: Bool,
        allowsVideo: Bool = true
    ) {
        self.paired = paired
        self.pausedByUser = pausedByUser
        self.autoRuleEnabled = autoRuleEnabled
        self.backgroundBackupEnabled = backgroundBackupEnabled
        self.isForeground = isForeground
        self.wifiOnly = wifiOnly
        self.onUnmetered = onUnmetered
        self.batteryLow = batteryLow
        self.hasPhotoAccess = hasPhotoAccess
        self.allowsVideo = allowsVideo
    }
}

enum LivePhotoBackfillSkipReason: Equatable, Sendable {
    case notPaired
    case pausedByUser
    case autoRuleDisabled
    case backgroundBackupDisabled
    case photosOnlyWindow
    case wifiRequired
    case batteryLow
    case noPhotoAccess
}

/// 门禁级守卫（AGENTS.md「尊重用户停掉的服务」）：
/// 用户手动暂停备份（`pausedByUser`）或关闭自动备份规则（`autoRuleEnabled == false`）时，
/// 任何前台/后台回填调度都必须立即拒绝执行，绝不偷偷拉起。
/// `#2307`：
/// - `origin = .live`（新拍增量）：跟随主流程的 `wifiOnly` 设置（关闭仅 Wi-Fi 时允许蜂窝直传）；
/// - `origin = .backfill`（存量老图回填）：强制要求 `onUnmetered == true`（仅 Wi-Fi），绝不在蜂窝网络下偷跑老图 `.MOV` 流量。
enum LivePhotoBackfillGate {
    static func evaluate(
        _ c: LivePhotoBackfillConditions,
        origin: CompanionOrderOrigin = .backfill
    ) -> LivePhotoBackfillSkipReason? {
        guard c.paired else { return .notPaired }
        guard !c.pausedByUser else { return .pausedByUser }
        guard c.autoRuleEnabled else { return .autoRuleDisabled }
        if !c.isForeground && !c.backgroundBackupEnabled {
            return .backgroundBackupDisabled
        }
        guard c.allowsVideo else { return .photosOnlyWindow }
        switch origin {
        case .live:
            if c.wifiOnly && !c.onUnmetered {
                return .wifiRequired
            }
        case .backfill:
            if !c.onUnmetered {
                return .wifiRequired
            }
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

/// 伴随 `.MOV` 上传所处的调度通道（#2307）。
enum CompanionUploadLane: Equatable, Sendable {
    /// 随主流程当轮紧跟直传（主图已 confirm 并 releaseRetention，经 `acquireForPrimary` 独占 NativeProvider）。
    case inlineWithPrimary
    /// 主流程空闲时的调度队列（受 `isPrimaryPreempting` 抢占让步与 `tryAcquireForBackfill` 约束）。
    case idleCoordinator
}

protocol CompanionClipUploading: AnyObject, Sendable {
    func uploadCompanionClip(
        order: CompanionOrder,
        fileURL: URL,
        companionHash: String,
        metadata: CompanionUploadMetadata,
        lane: CompanionUploadLane
    ) async -> CompanionUploadOutcome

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
        metadata: CompanionUploadMetadata,
        lane: CompanionUploadLane
    ) async -> CompanionUploadOutcome {
        await uploadCompanionClip(
            order: order,
            fileURL: fileURL,
            companionHash: companionHash,
            metadata: metadata
        )
    }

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

/// #2264 / #2476: 将 `.MOV` 临时文件导入本机 iroh-blobs provider 的最小端口（生产 = `NativeProvider` FFI；单测可注入假实现）。
protocol CompanionBlobImporting: Sendable {
    func importCompanionFile(at url: URL, ownership: ImportOwnershipToken) async throws -> (handle: ImportHandle, sizeBytes: Int64)
    func releaseCompanionBlob(_ handle: ImportHandle)
}

struct FfiCompanionBlobImporter: CompanionBlobImporting {
    let provider: NativeProvider

    func importCompanionFile(at url: URL, ownership: ImportOwnershipToken) async throws -> (handle: ImportHandle, sizeBytes: Int64) {
        let path = url.path
        let expectedEpoch = ownership.expectedEpoch
        let imported = try await provider.run { try $0.importFile(path: path, expectedEpoch: expectedEpoch) }
        let handle = ImportHandle(contentHash: imported.hash, importId: imported.importId, revokeEpoch: imported.revokeEpoch)
        var handedOff = false
        defer {
            if !handedOff {
                _ = try? provider.ffi.releaseImport(hash: handle.contentHash, importId: handle.importId)
            }
        }
        try Task.checkCancellation()
        handedOff = true
        return (handle: handle, sizeBytes: Int64(imported.size))
    }

    func releaseCompanionBlob(_ handle: ImportHandle) {
        _ = try? provider.ffi.releaseImport(hash: handle.contentHash, importId: handle.importId)
    }
}

/// 提取配对 `.MOV` 前后对 `PHAsset` 最新内容版本与主图订单 `sourceVersion` 的一致性判定结果。
enum LivePhotoVersionCheckResult: Equatable, Sendable {
    case matches
    case mismatched
    case assetMissing
    case unreadable
}

/// #2264: 元数据级 Live Photo 探测（只读 PHAsset 元数据，绝不触发 iCloud 下载或读文件字节）。
protocol LivePhotoAssetChecking: Sendable {
    func livePhotoMediaIds(among mediaIds: [String]) -> Set<String>
    func captureAtMs(for mediaId: String) -> Int64
    func verifySourceVersion(for mediaId: String, expectedVersion: String) async -> LivePhotoVersionCheckResult
}

extension LivePhotoAssetChecking {
    func verifySourceVersion(for mediaId: String, expectedVersion: String) async -> LivePhotoVersionCheckResult {
        .matches
    }
}

struct PhotoKitLivePhotoChecker: LivePhotoAssetChecking {
    private let contents = OriginalContentReader()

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

    func verifySourceVersion(for mediaId: String, expectedVersion: String) async -> LivePhotoVersionCheckResult {
        guard !expectedVersion.isEmpty else { return .matches }
        guard PhotoMediaSource.canReadPhotoKit(PhotoKitAuthorization().currentLevel()) else {
            return .unreadable
        }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [mediaId], options: nil).firstObject else {
            return .assetMissing
        }
        let resources = PHAssetResource.assetResources(for: asset)
        let content = await contents.read(asset, resources: resources)
        if content.version == expectedVersion {
            return .matches
        }
        if content.degraded {
            return .unreadable
        }
        return .mismatched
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

    func beginServeReservation() -> UInt64 {
        inner.beginServeReservation()
    }

    func cancelServeReservation(_ reservationId: UInt64) {
        inner.cancelServeReservation(reservationId)
    }

    func serve(_ lease: ProviderLease, reservationId: UInt64) async throws -> ServedProviderLease {
        await coordinator.acquireForPrimary()
        do {
            // 等待回填释放期间若主图任务已被取消，立刻释放 primaryActive 并中止，绝不调用原生 serve。
            try Task.checkCancellation()
            return try await inner.serve(lease, reservationId: reservationId)
        } catch {
            inner.cancelServeReservation(reservationId)
            coordinator.releasePrimary()
            throw error
        }
    }

    func transferStatus(for served: ServedProviderLease) -> PPassCore.TransferStatus {
        inner.transferStatus(for: served)
    }

    func pause(_ served: ServedProviderLease) {
        inner.pause(served)
        coordinator.releasePrimary()
    }

    func releaseRetention(_ served: ServedProviderLease) {
        inner.releaseRetention(served)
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
    private let retries: FlowRetryLeases
    private let blobProvider: any BlobProvider
    private let desktop: any FlowDesktop
    private let currentPairingId: @Sendable () -> String?
    private let importOwnership: @Sendable (String) -> ImportOwnershipToken?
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
        retries: FlowRetryLeases = FlowRetryLeases(),
        blobProvider: any BlobProvider,
        desktop: any FlowDesktop,
        currentPairingId: @escaping @Sendable () -> String?,
        importOwnership: (@Sendable (String) -> ImportOwnershipToken?)? = nil,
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
        self.retries = retries
        self.blobProvider = blobProvider
        self.desktop = desktop
        self.currentPairingId = currentPairingId
        self.importOwnership = importOwnership ?? { pid in ImportOwnershipToken(pairingId: pid, expectedEpoch: 0) }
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
        await uploadCompanionClip(
            order: order,
            fileURL: fileURL,
            companionHash: companionHash,
            metadata: metadata,
            lane: .idleCoordinator
        )
    }

    func uploadCompanionClip(
        order: CompanionOrder,
        fileURL: URL,
        companionHash: String,
        metadata: CompanionUploadMetadata,
        lane: CompanionUploadLane
    ) async -> CompanionUploadOutcome {
        // 与 FlowEngine 对齐：同台电脑重配后 adoptDesktop 会保留存量订单（含旧 pairingId），
        // 统一使用当前活跃 pairingId 发起 companion offer，避免存量 Live Photo 永久卡在 pending。
        guard let pairingId = currentPairingId(), !pairingId.isEmpty else {
            return .networkUnavailable
        }
        if lane == .idleCoordinator && leaseCoordinator.isPrimaryPreempting {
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

        if Task.isCancelled || (lane == .idleCoordinator && leaseCoordinator.isPrimaryPreempting) {
            return .networkUnavailable
        }

        // 2. 先绑定原配对不可变 `(pairingId, expectedEpoch)`，再通过 Rust Provider FFI 导入临时 MOV 并核对 BLAKE3 哈希与字节数。
        guard let ownership = importOwnership(pairingId), ownership.pairingId == pairingId else {
            return .networkUnavailable
        }
        let imported: (handle: ImportHandle, sizeBytes: Int64)
        do {
            imported = try await importer.importCompanionFile(at: fileURL, ownership: ownership)
        } catch is CancellationError {
            return .networkUnavailable
        } catch let error as FfiError {
            if case .RevokedEpoch = error { return .networkUnavailable }
            logger.log("live-backfill: import companion failed: \(error)")
            return .failed("import failed: \(error)")
        } catch {
            logger.log("live-backfill: import companion failed: \(error)")
            return .failed("import failed: \(error)")
        }
        defer { importer.releaseCompanionBlob(imported.handle) }

        guard imported.sizeBytes > 0, imported.handle.contentHash.lowercased() == companionHash.lowercased() else {
            logger.log("live-backfill: imported companion hash/size mismatch")
            return .failed("imported companion hash mismatch")
        }

        let seq = Self.queueSequence(for: order.id)
        let attempt = retries.current(pairingId: pairingId, sequence: UInt64(seq), original: Self.leaseToken(for: order.id))
        if attempt.delayMs > 0 { return .networkUnavailable }
        let leaseToken = attempt.token
        let tupleKey = FlowTupleKey(queueSequence: UInt64(seq), pairingId: pairingId, leaseToken: leaseToken)

        // 若同一 tuple 前一次取消的远端 suspendFetch 仍在途，必须等待其结束再重发 offer，
        // 防止迟到的 suspendFetch 把新一次重试上传在桌面端误暂停（不同订单与主引擎不受阻塞）。
        await waitForPendingSuspend(for: tupleKey)
        if Task.isCancelled || (lane == .idleCoordinator && leaseCoordinator.isPrimaryPreempting) {
            return .networkUnavailable
        }

        // 3. 在进入单租约 NativeProvider serve 前取得交接门控：
        // - 空闲调度通道用非阻塞 tryAcquireForBackfill，主引擎一来就退让；
        // - 随主流程直传通道用 acquireForPrimary，等待任何正在收尾 pause 的旧回填释放后独占 NativeProvider。
        let coordinator = self.leaseCoordinator
        let releaseCoordinatorSlot: () -> Void
        switch lane {
        case .idleCoordinator:
            guard let backfillToken = coordinator.tryAcquireForBackfill() else {
                return .networkUnavailable
            }
            releaseCoordinatorSlot = {
                coordinator.releaseBackfill(backfillToken)
            }
        case .inlineWithPrimary:
            await coordinator.acquireForPrimary()
            if Task.isCancelled {
                coordinator.releasePrimary()
                return .networkUnavailable
            }
            releaseCoordinatorSlot = {
                coordinator.releasePrimary()
            }
        }

        let lease = ProviderLease(orderId: seq, leaseToken: leaseToken, handle: imported.handle)
        var servedLease: ServedProviderLease?
        var leaseSettled = false
        var slotReleased = false
        let releaseSlotOnce: () -> Void = {
            guard !slotReleased else { return }
            slotReleased = true
            releaseCoordinatorSlot()
        }
        defer {
            if let served = servedLease, !leaseSettled {
                blobProvider.pause(served)
            }
            releaseSlotOnce()
        }

        let reservationId = blobProvider.beginServeReservation()
        let served: ServedProviderLease
        do {
            served = try await withTaskCancellationHandler {
                try await blobProvider.serve(lease, reservationId: reservationId)
            } onCancel: { [blobProvider] in
                blobProvider.cancelServeReservation(reservationId)
            }
            servedLease = served
        } catch is CancellationError {
            blobProvider.cancelServeReservation(reservationId)
            return .networkUnavailable
        } catch let failure as ProviderFailure {
            blobProvider.cancelServeReservation(reservationId)
            switch failure {
            case .offline, .revokedEpoch, .reservationStale:
                return .networkUnavailable
            case .sourceMissing, .sourceChanged, .sourceUnavailable:
                return .failed("companion temp source unavailable")
            }
        } catch {
            blobProvider.cancelServeReservation(reservationId)
            logger.log("live-backfill: serve companion failed: \(error)")
            return .networkUnavailable
        }

        if Task.isCancelled || (lane == .idleCoordinator && leaseCoordinator.isPrimaryPreempting) {
            blobProvider.pause(served)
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
            contentHash: imported.handle.contentHash,
            fileName: fileName,
            mediaType: mimeType,
            provider: served.ticket,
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
            if let done = try acceptIfCompleted(reply, fetch: fetch, served: served) {
                leaseSettled = true
                return done
            }
            let polled = try await pollUntilSettled(fetch: fetch, tuple: tuple, served: served, pairingId: pairingId, lane: lane)
            leaseSettled = true
            return polled
        } catch is CancellationError {
            leaseSettled = true
            await suspendAfterCancel(tuple: tuple, tupleKey: tupleKey, served: served, releaseSlot: releaseSlotOnce)
            return .networkUnavailable
        } catch let rejected as DesktopRejected {
            blobProvider.pause(served)
            leaseSettled = true
            pairingLoss.record(pairingId: pairingId, failure: rejected)
            if rejected.reasonClass == .itemFailure {
                return .failed("desktop rejected companion: \(rejected.reason)")
            }
            return .networkUnavailable
        } catch {
            if Task.isCancelled {
                leaseSettled = true
                await suspendAfterCancel(tuple: tuple, tupleKey: tupleKey, served: served, releaseSlot: releaseSlotOnce)
                return .networkUnavailable
            }
            blobProvider.pause(served)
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
        served: ServedProviderLease
    ) throws -> CompanionUploadOutcome? {
        switch try flowStatusPollOutcome(reply) {
        case let .completed(receipt):
            _ = try relayFlowCompletion(receipt, fetch)
            blobProvider.releaseRetention(served)
            retries.clear(pairingId: fetch.pairingId, sequence: fetch.queueSequence, token: fetch.leaseToken)
            return .uploaded
        case let .failed(reason, delay):
            retries.failed(fetch, retryAfterMs: delay)
            throw DesktopRejected(reason: reason, method: "companion flow")
        case .cancelled:
            blobProvider.pause(served)
            return .networkUnavailable
        case .keepPolling:
            return nil
        }
    }

    private func pollUntilSettled(
        fetch: FlowFetchRequest,
        tuple: FlowTupleRef,
        served: ServedProviderLease,
        pairingId: String,
        lane: CompanionUploadLane
    ) async throws -> CompanionUploadOutcome {
        var lastSentBytes: Int64 = 0
        var lastProgressAtMs = clockMs()

        while true {
            try Task.checkCancellation()
            if currentPairingId() != pairingId || (lane == .idleCoordinator && leaseCoordinator.isPrimaryPreempting) {
                blobProvider.pause(served)
                return .networkUnavailable
            }
            let local = blobProvider.transferStatus(for: served)
            switch local {
            case let .aborted(_, source):
                if source != nil {
                    blobProvider.pause(served)
                    return .failed("companion source fault while serving")
                }
                let reply = try await desktop.status(tuple)
                if let done = try acceptIfCompleted(reply, fetch: fetch, served: served) {
                    return done
                }
                blobProvider.pause(served)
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
                blobProvider.pause(served)
                return .networkUnavailable
            }

            try await sleepMs(pollIntervalMs)
            try Task.checkCancellation()
            if currentPairingId() != pairingId || (lane == .idleCoordinator && leaseCoordinator.isPrimaryPreempting) {
                blobProvider.pause(served)
                return .networkUnavailable
            }
            let reply = try await desktop.status(tuple)
            if let done = try acceptIfCompleted(reply, fetch: fetch, served: served) {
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
        served: ServedProviderLease,
        releaseSlot: () -> Void
    ) async {
        // 先同步 pause 释放本机 NativeProvider 租约，并登记该 tuple 的在途 suspendTask，
        // 交还槽位后再放行 suspendFetch，保证并发订单不会被先启动的 suspendFetch 抢跑阻塞。
        blobProvider.pause(served)
        let desktop = self.desktop
        var startSuspendCont: AsyncStream<Void>.Continuation!
        let startSuspend = AsyncStream<Void> { startSuspendCont = $0 }
        let startSuspendContinuation = startSuspendCont!
        let suspendTask: Task<Void, Never> = suspendLock.withLock {
            nextSuspendId &+= 1
            let myId = nextSuspendId
            let previous = pendingSuspends[tupleKey]?.task
            let task = Task.detached { [weak self] in
                defer {
                    if let self {
                        self.suspendLock.withLock {
                            if self.pendingSuspends[tupleKey]?.id == myId {
                                self.pendingSuspends.removeValue(forKey: tupleKey)
                            }
                        }
                    }
                }
                for await _ in startSuspend { break }
                if let previous { await previous.value }
                try? await desktop.suspendFetch(tuple)
            }
            pendingSuspends[tupleKey] = (id: myId, task: task)
            return task
        }
        releaseSlot()
        startSuspendContinuation.yield()
        startSuspendContinuation.finish()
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
    private let onOrdersChanged: @Sendable () async -> Void
    private struct RetryIntent {
        let clip: CompanionOrder
        let primaryId: Int64
    }
    private var reservedRetries = Set<Int64>()
    private let logger: CoreLogger
    private var activeTask: Task<LivePhotoBackfillRunResult, Never>?
    /// 仅追踪空闲批次 `activeTask` 自身生命周期，绝不被直传 `inlineLiveTask` 递增。
    private var activeTaskId: UInt64 = 0
    /// 当前后台协调器正在执行的队列阶段（`.live` 或 `.backfill`），供网络/开关实时重检门禁使用。
    private var activeOrigin: CompanionOrderOrigin?
    /// 主流程 `onOrderConfirmed` 触发的同轮直传子任务（与空闲协调器 `activeTask` 分开追踪，不被主引擎抢占信号误杀）。
    private var inlineLiveTask: Task<LivePhotoBackfillRunResult, Never>?
    private var inlineLiveId: UInt64 = 0
    /// 跨空闲批次与同轮直传共享的全局单调认领代次，用于 `claimedOrderOwners` 归属隔离。
    private var nextClaimGeneration: UInt64 = 0
    /// 仅在用户/停备显式停止（`cancelForUserStop`）时递增；`cancelForPrimaryPreempt` 不递增。
    private var userStopGeneration: UInt64 = 0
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
        onOrdersChanged: @escaping @Sendable () async -> Void = {},
        logger: CoreLogger
    ) {
        self.onOrdersChanged = onOrdersChanged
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

    func canStart(isForeground: Bool, origin: CompanionOrderOrigin = .backfill) -> Bool {
        LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: isForeground), origin: origin) == nil
    }

    /// 主图落库 `CONFIRMED` 后立即登记为 `origin = .live` 并在当轮紧跟直传其配对 `.MOV`（#2307）：
    /// - 跟随主流程 `wifiOnly` / 电量 / 暂停 / 后台门禁，**不受 `batchSize = 8` 与存量回填强制仅 Wi-Fi 约束**；
    /// - 仅在 `.photoLive` 资产确认后触发；若 `.MOV` 拉取或上传临时失败，绝不回滚已确认静图，保留为 `origin = .live` 高优等待下次重连优先补传。
    @discardableResult
    func handlePrimaryConfirmed(_ item: ConfirmedPrimaryItem) async -> LivePhotoBackfillRunResult {
        guard !item.mediaId.hasPrefix("folder:"),
              !item.primaryHash.isEmpty,
              let checker = livePhotoChecker
        else { return .empty }
        guard checker.livePhotoMediaIds(among: [item.mediaId]).contains(item.mediaId) else {
            return .empty
        }
        let activePairingId = currentPairingId?()
        let effectivePairingId = (activePairingId?.isEmpty == false ? activePairingId : nil) ?? item.pairingId
        if item.alreadyOnDesktop {
            // 桌面按哈希判重直接秒回（如重扫历史已备份静图）：仅幂等记为 `.backfill` 并遵守仅 Wi-Fi 与 8 张批次上限，
            // 绝不误标为 `.live` 绕过蜂窝与批次门禁，也不在主流程确认轮抢占提取/上传 MOV。
            do {
                _ = try store.upsertCompanionOrder(
                    NewCompanionOrder(
                        mediaId: item.mediaId,
                        primaryHash: item.primaryHash,
                        pairingId: effectivePairingId,
                        origin: .backfill
                    )
                )
            } catch {
                logger.log("live-backfill: dedup backfill upsert failed: \(error)")
            }
            return .empty
        }
        let companion: CompanionOrder
        do {
            companion = try store.upsertCompanionOrder(
                NewCompanionOrder(
                    mediaId: item.mediaId,
                    primaryHash: item.primaryHash,
                    pairingId: effectivePairingId,
                    origin: .live
                )
            )
        } catch {
            logger.log("live-backfill: inline live upsert failed: \(error)")
            return .empty
        }
        if companion.state.isSettled {
            return .empty
        }
        guard item.allowsVideo else {
            return .skipped(.photosOnlyWindow)
        }
        let isForeground = isForegroundProvider?() ?? true
        if let skip = LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: isForeground), origin: .live) {
            return .skipped(skip)
        }
        if Task.isCancelled { return .empty }

        let stopGenAtEntry = userStopGeneration
        while activeTask != nil || drainingTask != nil {
            if activeTask != nil {
                cancelForPrimaryPreempt()
            }
            if let previousDraining = drainingTask {
                drainingTask = nil
                _ = await previousDraining.value
            }
            if Task.isCancelled || userStopGeneration != stopGenAtEntry {
                return .empty
            }
        }
        guard item.allowsVideo else {
            return .skipped(.photosOnlyWindow)
        }
        if let skip = LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: isForeground), origin: .live) {
            return .skipped(skip)
        }

        if companion.state == .failed && companion.attempts < OrderStoreLimits.maxFailures {
            _ = try? store.transitionCompanionOrder(companion.id, expected: [.failed], to: .pending)
        } else if companion.state == .uploading && claimedOrderOwners[companion.id] == nil {
            _ = try? store.transitionCompanionOrder(companion.id, expected: [.uploading], to: .pending)
        }
        guard let latest = (try? store.companionOrder(companion.id)) ?? Optional(companion),
              latest.state == .pending
        else {
            return .empty
        }

        inlineLiveId &+= 1
        let myInlineId = inlineLiveId
        nextClaimGeneration &+= 1
        let myClaimGeneration = nextClaimGeneration
        let task = Task { [weak self] () -> LivePhotoBackfillRunResult in
            guard let self else { return .empty }
            return await self.runInlineLiveOrder(
                latest,
                isForeground: isForeground,
                batchGeneration: myClaimGeneration,
                captureAtMsHint: item.captureAtMs,
                expectedSourceVersionHint: item.sourceVersion
            )
        }
        inlineLiveTask = task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if inlineLiveId == myInlineId {
            inlineLiveTask = nil
        }
        return result
    }

    private func runInlineLiveOrder(
        _ order: CompanionOrder,
        isForeground: Bool,
        batchGeneration: UInt64,
        captureAtMsHint: Int64,
        expectedSourceVersionHint: String = ""
    ) async -> LivePhotoBackfillRunResult {
        switch await processOrderStep(
            order,
            origin: .live,
            lane: .inlineWithPrimary,
            isForeground: isForeground,
            batchGeneration: batchGeneration,
            captureAtMsHint: captureAtMsHint,
            expectedSourceVersionHint: expectedSourceVersionHint
        ) {
        case .confirmed:
            return .processed(confirmed: 1, skippedEdited: 0, failed: 0, deferred: 0)
        case .skippedEdited:
            return .processed(confirmed: 0, skippedEdited: 1, failed: 0, deferred: 0)
        case .failed:
            return .processed(confirmed: 0, skippedEdited: 0, failed: 1, deferred: 0)
        case .deferredItem, .deferredBatch, .deferredByBusy, .cancelled:
            return .processed(confirmed: 0, skippedEdited: 0, failed: 0, deferred: 1)
        case let .stoppedMidRun(skip):
            return .stoppedMidRun(skip)
        case .skippedClaim:
            return .empty
        }
    }

    /// 若用户已暂停备份 / 关掉自动备份 / 条件不满足则立即跳过，绝不触碰 PhotoKit 或网络。
    @discardableResult
    func runIfAllowed(isForeground: Bool, retryOnly: Int64? = nil, expectedPrimaryId: Int64? = nil) async -> LivePhotoBackfillRunResult {
        if let skip = LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: isForeground), origin: .live) {
            return .skipped(skip)
        }
        // 普通唤醒可合并到现有批次。单项重试必须保留原主图身份，排在当前批次之后；
        // 同一意图只允许一个等待者，且不取消其他调用者正在使用的批次。
        let intent: RetryIntent?
        if let retryOnly {
            do {
                guard !Task.isCancelled, let clip = try store.companionOrder(retryOnly), clip.state == .pending,
                      clip.pairingId == currentPairingId?(), let primary = try store.currentForMedia(clip.mediaId),
                      expectedPrimaryId == nil || expectedPrimaryId == primary.id,
                      primary.state == .confirmed, primary.pairingId == clip.pairingId, primary.contentHash == clip.primaryHash,
                      reservedRetries.insert(retryOnly).inserted else { return .empty }
                intent = RetryIntent(clip: clip, primaryId: primary.id)
            } catch {
                logger.log("live-backfill: retry lookup failed: \(error)")
                return .empty
            }
        } else {
            if let activeTask { return await activeTask.value }
            intent = nil
        }
        defer { if let retryOnly { reservedRetries.remove(retryOnly) } }
        let stopGeneration = userStopGeneration
        while let running = activeTask {
            let runningId = activeTaskId
            _ = await running.value
            guard !Task.isCancelled, stopGeneration == userStopGeneration else { return .empty }
            if activeTaskId == runningId { activeTask = nil }
        }
        activeTaskId &+= 1
        let myTaskId = activeTaskId
        nextClaimGeneration &+= 1
        let myClaimGeneration = nextClaimGeneration
        let previousDraining = drainingTask
        drainingTask = nil
        let task = Task { [weak self] () -> LivePhotoBackfillRunResult in
            guard let self else { return .empty }
            if let previousDraining {
                _ = await previousDraining.value
            }
            if Task.isCancelled { return .empty }
            return await self.executeBatch(isForeground: isForeground, batchGeneration: myClaimGeneration, retryOnly: intent)
        }
        activeTask = task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            if retryOnly != nil { task.cancel() }
        }
        if activeTaskId == myTaskId {
            activeTask = nil
        }
        return result
    }

    /// 主引擎获取租约或抢占单租约 `NativeProvider` 时调用：只取消空闲调度批次，绝不误杀当轮随主流程直传的 `inlineLiveTask`。
    func cancelForPrimaryPreempt() {
        activeTaskId &+= 1
        if let running = activeTask {
            running.cancel()
            drainingTask = running
            activeTask = nil
        }
    }

    /// 用户手动暂停、断开或关掉自动备份时调用，立即中止空闲回填与当轮直传，并保留退出屏障供下一批次串行接手。
    func cancelForUserStop() {
        userStopGeneration &+= 1
        cancelForPrimaryPreempt()
        inlineLiveTask?.cancel()
    }

    /// App 退入后台时重检实时前后台门禁：若后台备份关闭则立即中止在途回填，开启时保持运行。
    func handleAppDidEnterBackground() {
        let c = currentConditions(fallbackForeground: false)
        if LivePhotoBackfillGate.evaluate(c, origin: activeOrigin ?? .live) != nil {
            cancelForPrimaryPreempt()
        }
        if LivePhotoBackfillGate.evaluate(c, origin: .live) != nil {
            userStopGeneration &+= 1
            inlineLiveTask?.cancel()
        }
    }

    /// 网络状态或 `wifiOnly` 设置变化时重检在途阶段门禁（如 Wi-Fi 掉回蜂窝时立刻中止在途老图回填）。
    func handleConditionsChanged() {
        let c = currentConditions(fallbackForeground: isForegroundProvider?() ?? true)
        if LivePhotoBackfillGate.evaluate(c, origin: activeOrigin ?? .live) != nil {
            cancelForPrimaryPreempt()
        }
        if LivePhotoBackfillGate.evaluate(c, origin: .live) != nil {
            userStopGeneration &+= 1
            inlineLiveTask?.cancel()
        }
    }

    /// 扫描已确认（先静图后配对 MOV）的 PhotoKit 订单，将尚未登记的 `.photoLive` 资产按 `origin = .backfill` 幂等写入 `companion_orders`。
    private func seedConfirmedLivePhotoOrders(isForeground: Bool) -> LivePhotoBackfillSkipReason? {
        guard let checker = livePhotoChecker else { return nil }
        var afterId: Int64 = 0
        while true {
            if Task.isCancelled { return nil }
            if let skip = LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: isForeground), origin: .backfill) {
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
                            pairingId: effectivePairingId,
                            origin: .backfill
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
        countAttempt: Bool = false,
        failure: SyncFailure? = nil
    ) async -> Bool {
        guard claimedOrderOwners[orderId] == batchGeneration else {
            return false
        }
        claimedOrderOwners.removeValue(forKey: orderId)
        do {
            let changed = try store.transitionCompanionOrder(orderId, expected: [.uploading], to: nextState,
                countAttempt: countAttempt, companionHash: companionHash, failure: failure)
            if changed { await onOrdersChanged() }
            return changed
        } catch {
            logger.log("live-backfill: transition failed: \(error)")
            return false
        }
    }

    private enum OrderStepOutcome {
        case confirmed
        case skippedEdited
        case failed
        /// 单张可继续的瞬态失败（如 iCloud MOV `.network` / `.localStorageFull` 或版本临时不可读）：保留本单 `.pending`，继续本批后续订单。
        case deferredItem
        /// 整批不可继续的失败（如桌面不可达/超限 `.networkUnavailable`）：保留 `.pending`，结束本批。
        case deferredBatch
        case deferredByBusy
        case skippedClaim
        case cancelled
        case stoppedMidRun(LivePhotoBackfillSkipReason)
    }

    private func processOrderStep(
        _ order: CompanionOrder,
        origin: CompanionOrderOrigin,
        lane: CompanionUploadLane,
        isForeground: Bool,
        batchGeneration: UInt64,
        captureAtMsHint: Int64 = 0,
        expectedSourceVersionHint: String = ""
    ) async -> OrderStepOutcome {
        if Task.isCancelled { return .cancelled }
        if let skip = LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: isForeground), origin: origin) {
            return .stoppedMidRun(skip)
        }
        if lane == .idleCoordinator && (isEngineBusy() || inlineLiveTask != nil) {
            return .deferredByBusy
        }
        // 若旧取消批次仍持有该订单归属，绝不并发抢领。
        if let existingOwner = claimedOrderOwners[order.id], existingOwner != batchGeneration {
            return .skippedClaim
        }
        guard (try? store.transitionCompanionOrder(order.id, expected: [.pending], to: .uploading)) == true else {
            return .skippedClaim
        }
        claimedOrderOwners[order.id] = batchGeneration
        await onOrdersChanged()
        if Task.isCancelled {
            _ = await releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .pending)
            return .cancelled
        }

        let confirmedPrimary = try? store.confirmedOrder(mediaId: order.mediaId, contentHash: order.primaryHash)
        let primaryOrder = confirmedPrimary ?? (try? store.currentForMedia(order.mediaId))
        let expectedSourceVersion: String? = !expectedSourceVersionHint.isEmpty
            ? expectedSourceVersionHint
            : confirmedPrimary?.sourceVersion

        func verifyCurrentAssetVersionMatches() async -> OrderStepOutcome? {
            guard let expectedSourceVersion,
                  !expectedSourceVersion.isEmpty,
                  let checker = livePhotoChecker
            else { return nil }
            let check = await checker.verifySourceVersion(for: order.mediaId, expectedVersion: expectedSourceVersion)
            if Task.isCancelled {
                _ = await releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .pending)
                return .cancelled
            }
            switch check {
            case .matches:
                return nil
            case .mismatched, .assetMissing:
                // 静图确认后照片被编辑：禁止把新版 MOV 配到旧 primaryHash 之下。
                if await releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .skippedEdited) {
                    return .skippedEdited
                }
                return .skippedClaim
            case .unreadable:
                _ = await releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .pending)
                return .deferredItem
            }
        }

        if let mismatchOutcome = await verifyCurrentAssetVersionMatches() {
            return mismatchOutcome
        }

        do {
            let result = try await fetcher.fetchPairedVideoAndHash(assetId: order.mediaId) { url in
                try self.hasher.blake3Hex(ofFileAt: url)
            }
            switch result {
            case .noPairedVideo:
                if await releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .skippedEdited) {
                    return .skippedEdited
                }
                return .skippedClaim
            case let .fetched(original, companionHash):
                defer { original.discard() }
                try Task.checkCancellation()
                if let skip = LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: isForeground), origin: origin) {
                    _ = await releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .pending)
                    return .stoppedMidRun(skip)
                }
                if lane == .idleCoordinator && (isEngineBusy() || inlineLiveTask != nil) {
                    _ = await releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .pending)
                    return .deferredByBusy
                }
                if let mismatchOutcome = await verifyCurrentAssetVersionMatches() {
                    return mismatchOutcome
                }
                let sourceAlbum = primaryOrder.flatMap { sourceAlbumResolver?($0) }
                let captureAtMs = captureAtMsHint > 0
                    ? captureAtMsHint
                    : (livePhotoChecker?.captureAtMs(for: order.mediaId) ?? 0)
                try store.recordCompanionName(order.id, fileName: original.info.originalFilename)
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
                    metadata: metadata,
                    lane: lane
                ) {
                case .uploaded:
                    if await releaseClaimAndTransition(
                        orderId: order.id,
                        batchGeneration: batchGeneration,
                        to: .confirmed,
                        companionHash: companionHash
                    ) {
                        return .confirmed
                    }
                    return .skippedClaim
                case .networkUnavailable:
                    _ = await releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .pending)
                    return .deferredBatch
                case .failed:
                    if await releaseClaimAndTransition(
                        orderId: order.id,
                        batchGeneration: batchGeneration,
                        to: .failed,
                        countAttempt: true
                    ) {
                        return .failed
                    }
                    return .skippedClaim
                }
            }
        } catch is CancellationError {
            _ = await releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .pending)
            return .cancelled
        } catch let failure as OriginalFetchFailure {
            switch failure {
            case .sourceMissing:
                if await releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .skippedEdited) {
                    return .skippedEdited
                }
                return .skippedClaim
            case .network, .localStorageFull:
                _ = await releaseClaimAndTransition(orderId: order.id, batchGeneration: batchGeneration, to: .pending)
                return .deferredItem
            case .unavailable:
                if await releaseClaimAndTransition(
                    orderId: order.id,
                    batchGeneration: batchGeneration,
                    to: .failed,
                    countAttempt: true,
                    failure: .read
                ) {
                    return .failed
                }
                return .skippedClaim
            }
        } catch {
            if await releaseClaimAndTransition(
                orderId: order.id,
                batchGeneration: batchGeneration,
                to: .failed,
                countAttempt: true
            ) {
                return .failed
            }
            return .skippedClaim
        }
    }

    private func executeBatch(isForeground: Bool, batchGeneration: UInt64, retryOnly: RetryIntent?) async -> LivePhotoBackfillRunResult {
        if let skip = LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: isForeground), origin: .live) {
            return .skipped(skip)
        }
        // 不与主图 FlowEngine 或同轮直传抢单租约 NativeProvider；主图轮结束后由 afterCycle 自动续跑。
        if isEngineBusy() || inlineLiveTask != nil {
            return .empty
        }
        do {
            if let retryOnly {
                // 显式单项意图不运行整批恢复，也不改变其他失败订单的重试次数。
                guard let clip = try store.companionOrder(retryOnly.clip.id), clip == retryOnly.clip,
                      clip.pairingId == currentPairingId?(),
                      let primary = try store.currentForMedia(clip.mediaId), primary.id == retryOnly.primaryId, primary.state == .confirmed,
                      primary.pairingId == clip.pairingId, primary.contentHash == clip.primaryHash else { return .empty }
                activeOrigin = clip.origin
                defer { activeOrigin = nil }
                switch await processOrderStep(clip, origin: clip.origin, lane: .idleCoordinator,
                                              isForeground: isForeground, batchGeneration: batchGeneration) {
                case .confirmed: return .processed(confirmed: 1, skippedEdited: 0, failed: 0, deferred: 0)
                case .failed: return .processed(confirmed: 0, skippedEdited: 0, failed: 1, deferred: 0)
                case .skippedEdited: return .processed(confirmed: 0, skippedEdited: 1, failed: 0, deferred: 0)
                case .stoppedMidRun(let reason): return .stoppedMidRun(reason)
                case .cancelled, .skippedClaim: return .empty
                case .deferredItem, .deferredBatch, .deferredByBusy:
                    return .processed(confirmed: 0, skippedEdited: 0, failed: 0, deferred: 1)
                }
            }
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

        var confirmed = 0
        var skippedEdited = 0
        var failed = 0
        var deferred = 0
        defer { activeOrigin = nil }

        // 阶段一：优先排空全部 `origin = .live` 新拍增量订单（不受 batchSize = 8 与老图强制仅 Wi-Fi 限制）。
        activeOrigin = .live
        var attemptedLiveIds = Set<Int64>()
        var liveStoppedByNetworkOrBusy = false
        liveDrainLoop: while !Task.isCancelled {
            if isEngineBusy() || inlineLiveTask != nil {
                liveStoppedByNetworkOrBusy = true
                break liveDrainLoop
            }
            let liveBatch: [CompanionOrder]
            do {
                liveBatch = try store.pendingCompanionOrders(origin: .live).filter { !attemptedLiveIds.contains($0.id) }
            } catch {
                logger.log("live-backfill: fetch live pending failed: \(error)")
                break liveDrainLoop
            }
            guard !liveBatch.isEmpty else { break liveDrainLoop }

            for order in liveBatch {
                attemptedLiveIds.insert(order.id)
                if reservedRetries.contains(order.id) { continue }
                switch await processOrderStep(
                    order,
                    origin: .live,
                    lane: .idleCoordinator,
                    isForeground: isForeground,
                    batchGeneration: batchGeneration
                ) {
                case .confirmed:
                    confirmed += 1
                case .skippedEdited:
                    skippedEdited += 1
                case .failed:
                    failed += 1
                case .deferredItem:
                    deferred += 1
                case .deferredBatch, .deferredByBusy:
                    deferred += 1
                    liveStoppedByNetworkOrBusy = true
                    break liveDrainLoop
                case .skippedClaim:
                    continue
                case .cancelled:
                    liveStoppedByNetworkOrBusy = true
                    break liveDrainLoop
                case let .stoppedMidRun(skip):
                    return .stoppedMidRun(skip)
                }
            }
        }

        func settlePhaseResult(fallback: LivePhotoBackfillRunResult) -> LivePhotoBackfillRunResult {
            let total = confirmed + skippedEdited + failed + deferred
            return total > 0
                ? .processed(confirmed: confirmed, skippedEdited: skippedEdited, failed: failed, deferred: deferred)
                : fallback
        }

        let hasLivePending = (try? !store.pendingCompanionOrders(origin: .live, limit: 1).isEmpty) ?? false
        if Task.isCancelled || liveStoppedByNetworkOrBusy || hasLivePending {
            return settlePhaseResult(fallback: .empty)
        }

        // 阶段二：主流程与 `live` 队列均空闲时，再执行存量老图低扰回填（强制仅 Wi-Fi + 新→旧 + 每批 8 张）。
        activeOrigin = .backfill
        if let skip = LivePhotoBackfillGate.evaluate(currentConditions(fallbackForeground: isForeground), origin: .backfill) {
            return settlePhaseResult(fallback: .skipped(skip))
        }
        if isEngineBusy() || inlineLiveTask != nil {
            return settlePhaseResult(fallback: .empty)
        }
        if let skip = seedConfirmedLivePhotoOrders(isForeground: isForeground) {
            return .stoppedMidRun(skip)
        }

        let batch: [CompanionOrder]
        do {
            batch = try store.pendingCompanionOrders(origin: .backfill, limit: Self.batchSize)
        } catch {
            logger.log("live-backfill: fetch backfill pending failed: \(error)")
            return settlePhaseResult(fallback: .empty)
        }
        guard !batch.isEmpty else {
            return settlePhaseResult(fallback: .empty)
        }

        backfillLoop: for order in batch {
            if reservedRetries.contains(order.id) { continue }
            if Task.isCancelled { break backfillLoop }
            // 若期间新拍入队了 `live` 订单，立即让出回填通道先服务新拍。
            if (try? !store.pendingCompanionOrders(origin: .live, limit: 1).isEmpty) == true {
                break backfillLoop
            }
            switch await processOrderStep(
                order,
                origin: .backfill,
                lane: .idleCoordinator,
                isForeground: isForeground,
                batchGeneration: batchGeneration
            ) {
            case .confirmed:
                confirmed += 1
            case .skippedEdited:
                skippedEdited += 1
            case .failed:
                failed += 1
            case .deferredItem:
                deferred += 1
            case .deferredBatch, .deferredByBusy:
                deferred += 1
                break backfillLoop
            case .skippedClaim:
                continue
            case .cancelled:
                break backfillLoop
            case let .stoppedMidRun(skip):
                return .stoppedMidRun(skip)
            }
        }
        return .processed(confirmed: confirmed, skippedEdited: skippedEdited, failed: failed, deferred: deferred)
    }
}
