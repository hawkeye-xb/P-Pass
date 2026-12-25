import Foundation
import Photos
import PPassCore
import PPassMedia
import UIKit

/// 本机 `PHAssetResource` 同步元数据指纹（零持久 I/O、零 `requestData` 流读）。
struct PhotoKitResourceSyncDescriptor: Equatable, Sendable {
    let typeRaw: Int
    let originalFilename: String
    let uniformTypeIdentifier: String
    let fileSizeBytes: Int64
}

/// 交接前零新增持久 I/O 同步核对的 `PHAsset` 精确状态快照。
struct PhotoKitAssetSyncFingerprint: Equatable, Sendable {
    let localIdentifier: String
    let canDelete: Bool
    let modificationDateMs: Int64?
    let creationDateMs: Int64?
    let mediaTypeRaw: Int
    let mediaSubtypesRaw: UInt
    let pixelWidth: Int
    let pixelHeight: Int
    let resources: [PhotoKitResourceSyncDescriptor]
    let syncVersionMatches: Bool
    let uneditedMatches: Bool
}

/// 本机 PhotoKit 资产版本、未编辑核查与实况组合体积计算辅助（与 `IOSOriginalReader` 规则一致，纯离线读取）。
enum PhotoKitAssetVersionChecker {
    static func captureSyncFingerprint(
        asset: PHAsset,
        candidate: SafeCleanupCandidate
    ) -> PhotoKitAssetSyncFingerprint {
        let resources = PHAssetResource.assetResources(for: asset)
        let descriptors = resources.map { resource in
            PhotoKitResourceSyncDescriptor(
                typeRaw: resource.type.rawValue,
                originalFilename: resource.originalFilename,
                uniformTypeIdentifier: resource.uniformTypeIdentifier,
                fileSizeBytes: localResourceBytes(resource)
            )
        }
        let uneditedOK = !candidate.requiresUneditedAsset
            || isUneditedSavedAsset(asset: asset, resources: resources)
        let syncVersionOK: Bool
        if let expectedVersion = candidate.expectedSourceVersion, !expectedVersion.isEmpty {
            syncVersionOK = matchesSourceVersionSynchronously(
                orderVersion: expectedVersion,
                asset: asset,
                resources: resources
            )
        } else {
            syncVersionOK = true
        }
        return PhotoKitAssetSyncFingerprint(
            localIdentifier: asset.localIdentifier,
            canDelete: asset.canPerform(.delete),
            modificationDateMs: asset.modificationDate.map { Int64($0.timeIntervalSince1970 * 1000) },
            creationDateMs: asset.creationDate.map { Int64($0.timeIntervalSince1970 * 1000) },
            mediaTypeRaw: asset.mediaType.rawValue,
            mediaSubtypesRaw: asset.mediaSubtypes.rawValue,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight,
            resources: descriptors,
            syncVersionMatches: syncVersionOK,
            uneditedMatches: uneditedOK
        )
    }

    static func isUneditedSavedAsset(asset: PHAsset, resources: [PHAssetResource]) -> Bool {
        let hasEdits = resources.contains {
            $0.type == .adjustmentData || $0.type == .fullSizePhoto || $0.type == .fullSizeVideo || $0.type == .fullSizePairedVideo
        }
        guard !hasEdits else { return false }
        let wantedType: PHAssetResourceType = (asset.mediaType == .video) ? .video : .photo
        return resources.contains { $0.type == wantedType }
    }

    /// L1 纯同步元属性版本粗检（严禁调用 `requestData` 读文件流）：
    /// - 未编辑原图精确比对 `"\(type):original"`；
    /// - 已编辑原图校验所选渲染类型与 `"\(type):adj:"` 前缀匹配，精确摘要复核推迟至 L3 删前实时复核。
    static func matchesSourceVersionSynchronously(
        orderVersion: String,
        asset: PHAsset,
        resources: [PHAssetResource]
    ) -> Bool {
        guard !orderVersion.isEmpty else { return false }
        let types = resources.map(\.type)
        guard let selectedIndex = selectOriginalResource(types: types, mediaType: asset.mediaType) else {
            return false
        }
        let selectedType = types[selectedIndex]
        if selectedType == .fullSizePhoto || selectedType == .fullSizeVideo {
            return orderVersion.hasPrefix("\(selectedType.rawValue):adj:")
        }
        let modMs = Int64((asset.modificationDate ?? asset.creationDate ?? .distantPast).timeIntervalSince1970 * 1000)
        let content = originalContent(types: types, mediaType: asset.mediaType, adjustmentDigest: nil, modifiedAtMs: modMs)
        return !content.degraded && content.version == orderVersion
    }

    static func currentSourceVersion(asset: PHAsset, resources: [PHAssetResource]) async -> String? {
        let types = resources.map(\.type)
        guard let selectedIndex = selectOriginalResource(types: types, mediaType: asset.mediaType) else {
            return nil
        }
        let selectedResource = resources[selectedIndex]
        var digest: String?
        if selectedResource.type == .fullSizePhoto || selectedResource.type == .fullSizeVideo {
            guard let adjustment = resources.first(where: { $0.type == .adjustmentData }) else {
                return nil
            }
            let bounded = try? await ProtoSafeCleanupVerifier.runBounded(
                timeoutMs: 2_000,
                operation: { await IOSOriginalReader.readLocalData(of: adjustment) }
            )
            guard let resolvedData = bounded ?? nil else {
                return nil
            }
            digest = IOSOriginalReader.adjustmentDigestHex(of: resolvedData)
        }
        let modMs = Int64((asset.modificationDate ?? asset.creationDate ?? .distantPast).timeIntervalSince1970 * 1000)
        let content = originalContent(types: types, mediaType: asset.mediaType, adjustmentDigest: digest, modifiedAtMs: modMs)
        return content.degraded ? nil : content.version
    }

    static func localResourceBytes(_ resource: PHAssetResource?) -> Int64 {
        guard let resource else { return 0 }
        if let number = resource.value(forKey: "fileSize") as? NSNumber {
            return max(0, number.int64Value)
        }
        return max(0, (resource.value(forKey: "fileSize") as? Int64) ?? 0)
    }

    /// 实况照片需合并计算主静图 + 配对 MOV 视频的本机占用体积（`docs/decisions/2026-12-10-013-m3-safe-cleanup.md:89`）。
    static func combinedEstimatedBytes(
        primaryIndexedBytes: Int64,
        primaryResourceBytes: Int64,
        isLivePhoto: Bool,
        companionIndexedBytes: Int64,
        pairedVideoResourceBytes: Int64
    ) -> Int64 {
        let primary = max(0, max(primaryIndexedBytes, primaryResourceBytes))
        guard isLivePhoto else { return primary }
        let paired = max(0, max(companionIndexedBytes, pairedVideoResourceBytes))
        return primary + paired
    }
}

/// 第 2 步完成异步筛选后在内存中保留的待提交载荷与同步终检指纹（零额外持久 I/O）。
struct PreparedPhotoKitBatchToken: Sendable {
    let prepared: PreparedDeleteBatch
    let fingerprintsById: [String: PhotoKitAssetSyncFingerprint]
    let observedBaselineGeneration: UInt64
}

/// PhotoKit 2 阶段删除驱动边界（生产直连 `PHPhotoLibrary.shared()` + `PHChangeObserver`，单测可无真机确定性验证零新增持久 I/O 终检交接）。
protocol PhotoKitDeleteDriver: Sendable {
    func prepareBatch(
        _ candidates: [SafeCleanupCandidate],
        batchAttemptId: String
    ) async throws -> PreparedPhotoKitBatchToken

    /// 零新增持久 I/O 同步复核：权限、变更观察令牌与本机资产同步指纹。
    func validatePreparedSynchronously(_ token: PreparedPhotoKitBatchToken) -> PreHandoffCheckFailure?

    /// 真正向系统回收站提交 `performChanges`。
    func performSystemDelete(_ token: PreparedPhotoKitBatchToken) async throws -> SystemDeleteHandoffOutcome

    /// 批次结束后释放内存中的观察与资产引用。
    func releasePreparedBatch(batchAttemptId: String)
}

/// 监听活跃待提交批次的 `PHPhotoLibraryChangeObserver`：在 Step 2→Step 4 窗口内捕捉任一待删资产变更。
private final class ActiveDeleteBatchChangeMonitor: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var registered = false
    private var trackedAssetsByAttempt: [String: [String: PHAsset]] = [:]
    private var mutatedIdsByAttempt: [String: Set<String>] = [:]
    private var globalGeneration: UInt64 = 0

    deinit {
        stop()
    }

    func beginTracking(attemptId: String, assetsById: [String: PHAsset]) -> UInt64 {
        let needsRegister: Bool = lock.withLock {
            trackedAssetsByAttempt[attemptId] = assetsById
            mutatedIdsByAttempt[attemptId] = []
            if !registered {
                registered = true
                return true
            }
            return false
        }
        if needsRegister {
            PHPhotoLibrary.shared().register(self)
        }
        return lock.withLock { globalGeneration }
    }

    func mutatedAssetIds(forAttemptId attemptId: String) -> Set<String> {
        lock.withLock { mutatedIdsByAttempt[attemptId] ?? [] }
    }

    func endTracking(attemptId: String) {
        let shouldUnregister: Bool = lock.withLock {
            trackedAssetsByAttempt.removeValue(forKey: attemptId)
            mutatedIdsByAttempt.removeValue(forKey: attemptId)
            if registered && trackedAssetsByAttempt.isEmpty {
                registered = false
                return true
            }
            return false
        }
        if shouldUnregister {
            PHPhotoLibrary.shared().unregisterChangeObserver(self)
        }
    }

    func stop() {
        let shouldUnregister: Bool = lock.withLock {
            trackedAssetsByAttempt.removeAll()
            mutatedIdsByAttempt.removeAll()
            guard registered else { return false }
            registered = false
            return true
        }
        if shouldUnregister {
            PHPhotoLibrary.shared().unregisterChangeObserver(self)
        }
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        lock.withLock {
            globalGeneration &+= 1
            for (attemptId, assets) in trackedAssetsByAttempt {
                for (assetId, asset) in assets {
                    if let details = changeInstance.changeDetails(for: asset),
                       details.objectWasDeleted || details.assetContentChanged || details.objectAfterChanges == nil {
                        mutatedIdsByAttempt[attemptId, default: []].insert(assetId)
                    }
                }
            }
        }
    }
}

/// PhotoKit 生产驱动：仅使用 `PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(...) }`，
/// 并在第 2 步异步版本核查完成后，于第 4 步交接点做零新增持久 I/O 的权限 + `PHChange` + 同步资源指纹终检。
final class LivePhotoKitDeleteDriver: PhotoKitDeleteDriver, @unchecked Sendable {
    private let localLibrary: any LocalLibraryPort
    private let changeMonitor = ActiveDeleteBatchChangeMonitor()
    private let lock = NSLock()
    private var preparedAssetsByAttempt: [String: [PHAsset]] = [:]

    init(localLibrary: any LocalLibraryPort) {
        self.localLibrary = localLibrary
    }

    func prepareBatch(
        _ candidates: [SafeCleanupCandidate],
        batchAttemptId: String
    ) async throws -> PreparedPhotoKitBatchToken {
        guard localLibrary.currentPhotoAccess().canReadPhotos else {
            throw SafeCleanupError.photoLibraryPermissionDenied
        }
        guard !candidates.isEmpty else {
            let empty = PreparedDeleteBatch(batchAttemptId: batchAttemptId, submittedCandidates: [])
            return PreparedPhotoKitBatchToken(prepared: empty, fingerprintsById: [:], observedBaselineGeneration: 0)
        }

        let assetsById = Self.fetchAssetsById(candidates.map(\.localIdentifier))
        let baselineGen = changeMonitor.beginTracking(attemptId: batchAttemptId, assetsById: assetsById)

        var submittedCandidates: [SafeCleanupCandidate] = []
        var submittedAssets: [PHAsset] = []
        var fingerprints: [String: PhotoKitAssetSyncFingerprint] = [:]
        var cannotDeleteCount = 0
        var versionChangedCount = 0

        submittedCandidates.reserveCapacity(candidates.count)
        submittedAssets.reserveCapacity(candidates.count)
        fingerprints.reserveCapacity(candidates.count)

        for candidate in candidates {
            guard let asset = assetsById[candidate.localIdentifier], asset.canPerform(.delete) else {
                cannotDeleteCount += 1
                continue
            }
            if await Self.matchesExpectedVersion(asset: asset, candidate: candidate) {
                let fp = PhotoKitAssetVersionChecker.captureSyncFingerprint(asset: asset, candidate: candidate)
                guard fp.canDelete, fp.syncVersionMatches, fp.uneditedMatches else {
                    versionChangedCount += 1
                    continue
                }
                submittedCandidates.append(candidate)
                submittedAssets.append(asset)
                fingerprints[candidate.localIdentifier] = fp
            } else {
                versionChangedCount += 1
            }
        }

        if submittedCandidates.isEmpty {
            changeMonitor.endTracking(attemptId: batchAttemptId)
        } else {
            lock.withLock {
                preparedAssetsByAttempt[batchAttemptId] = submittedAssets
            }
        }

        let prepared = PreparedDeleteBatch(
            batchAttemptId: batchAttemptId,
            submittedCandidates: submittedCandidates,
            skippedCannotDeleteCount: cannotDeleteCount,
            skippedVersionChangedCount: versionChangedCount,
            localToken: "\(baselineGen):\(submittedCandidates.count)"
        )
        return PreparedPhotoKitBatchToken(
            prepared: prepared,
            fingerprintsById: fingerprints,
            observedBaselineGeneration: baselineGen
        )
    }

    func validatePreparedSynchronously(_ token: PreparedPhotoKitBatchToken) -> PreHandoffCheckFailure? {
        guard localLibrary.currentPhotoAccess().canReadPhotos else {
            return .permissionDenied
        }
        let mutated = changeMonitor.mutatedAssetIds(forAttemptId: token.prepared.batchAttemptId)
        if !mutated.isEmpty {
            return .assetVersionOrTokenChanged(changedIds: mutated.sorted())
        }
        let submitted = token.prepared.submittedCandidates
        guard !submitted.isEmpty else { return nil }

        // 零新增持久 I/O 同步复核：重查当前 PHAsset 元数据与资源描述，确认未在持久预登记期间被原地编辑/撤回/撤权
        let freshAssets = Self.fetchAssetsById(submitted.map(\.localIdentifier))
        var changedIds: [String] = []
        var refreshedDeleteList: [PHAsset] = []
        refreshedDeleteList.reserveCapacity(submitted.count)

        for candidate in submitted {
            guard let expectedFp = token.fingerprintsById[candidate.localIdentifier],
                  let asset = freshAssets[candidate.localIdentifier] else {
                changedIds.append(candidate.localIdentifier)
                continue
            }
            let currentFp = PhotoKitAssetVersionChecker.captureSyncFingerprint(asset: asset, candidate: candidate)
            if currentFp != expectedFp || !currentFp.canDelete || !currentFp.syncVersionMatches || !currentFp.uneditedMatches {
                changedIds.append(candidate.localIdentifier)
                continue
            }
            refreshedDeleteList.append(asset)
        }

        if !changedIds.isEmpty {
            return .assetVersionOrTokenChanged(changedIds: changedIds)
        }
        lock.withLock {
            preparedAssetsByAttempt[token.prepared.batchAttemptId] = refreshedDeleteList
        }
        return nil
    }

    func performSystemDelete(_ token: PreparedPhotoKitBatchToken) async throws -> SystemDeleteHandoffOutcome {
        let toDelete: [PHAsset] = lock.withLock {
            preparedAssetsByAttempt[token.prepared.batchAttemptId] ?? []
        }
        guard !toDelete.isEmpty else {
            return .abortedBeforeSystemCall(.assetVersionOrTokenChanged(changedIds: token.prepared.submittedIds))
        }
        let submittedIds = Set(toDelete.map(\.localIdentifier))
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(toDelete as NSArray)
            }
            return .deleted(deletedIdentifiers: submittedIds)
        } catch {
            if Self.isUserCancelledError(error) {
                return .cancelled
            }
            throw SafeCleanupError.deletionFailed(error.localizedDescription)
        }
    }

    func releasePreparedBatch(batchAttemptId: String) {
        lock.withLock {
            _ = preparedAssetsByAttempt.removeValue(forKey: batchAttemptId)
        }
        changeMonitor.endTracking(attemptId: batchAttemptId)
    }

    private static func fetchAssetsById(_ identifiers: [String]) -> [String: PHAsset] {
        guard !identifiers.isEmpty else { return [:] }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var map: [String: PHAsset] = [:]
        map.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in
            map[asset.localIdentifier] = asset
        }
        return map
    }

    private static func matchesExpectedVersion(asset: PHAsset, candidate: SafeCleanupCandidate) async -> Bool {
        let resources = PHAssetResource.assetResources(for: asset)
        if candidate.requiresUneditedAsset {
            guard PhotoKitAssetVersionChecker.isUneditedSavedAsset(asset: asset, resources: resources) else {
                return false
            }
        }
        if let expectedVersion = candidate.expectedSourceVersion, !expectedVersion.isEmpty {
            let current = await PhotoKitAssetVersionChecker.currentSourceVersion(asset: asset, resources: resources)
            return current == expectedVersion
        }
        return true
    }

    private static func isUserCancelledError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let photosError = error as? PHPhotosError, photosError.code == .userCancelled {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == PHPhotosError.errorDomain, nsError.code == PHPhotosError.userCancelled.rawValue {
            return true
        }
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSUserCancelledError {
            return true
        }
        return false
    }
}

/// 系统相册删除端口的 PhotoKit 生产实现：严格按 2 阶段交接执行（先异步筛选，写入 `SUBMITTED_UNKNOWN` 后零新增持久 I/O 终检并调用 `performChanges`）。
final class PhotoKitSafeCleanupDeleter: SystemPhotoDeleting, @unchecked Sendable {
    private let driver: any PhotoKitDeleteDriver
    private let lock = NSLock()
    private var preparedTokens: [String: PreparedPhotoKitBatchToken] = [:]

    convenience init(localLibrary: any LocalLibraryPort) {
        self.init(driver: LivePhotoKitDeleteDriver(localLibrary: localLibrary))
    }

    init(driver: any PhotoKitDeleteDriver) {
        self.driver = driver
    }

    func prepareDeleteBatch(
        _ candidates: [SafeCleanupCandidate],
        batchAttemptId: String
    ) async throws -> PreparedDeleteBatch {
        let token = try await driver.prepareBatch(candidates, batchAttemptId: batchAttemptId)
        if !token.prepared.submittedCandidates.isEmpty {
            lock.withLock {
                preparedTokens[batchAttemptId] = token
            }
        }
        return token.prepared
    }

    func executePreparedDeleteBatch(
        _ prepared: PreparedDeleteBatch,
        preHandoffCheck: @Sendable () -> PreHandoffCheckFailure?
    ) async throws -> SystemDeleteHandoffOutcome {
        defer {
            lock.withLock {
                _ = preparedTokens.removeValue(forKey: prepared.batchAttemptId)
            }
            driver.releasePreparedBatch(batchAttemptId: prepared.batchAttemptId)
        }
        guard let token: PreparedPhotoKitBatchToken = lock.withLock({ preparedTokens[prepared.batchAttemptId] }) else {
            return .abortedBeforeSystemCall(.assetVersionOrTokenChanged(changedIds: prepared.submittedIds))
        }
        // 交接点零新增持久 I/O 同步终检：取消 / 实时 pairingId / 证据时效 / 本机权限与精确版本变更令牌
        if let failure = preHandoffCheck() {
            return .abortedBeforeSystemCall(failure)
        }
        if let localFailure = driver.validatePreparedSynchronously(token) {
            return .abortedBeforeSystemCall(localFailure)
        }
        if let failure = preHandoffCheck() {
            return .abortedBeforeSystemCall(failure)
        }
        return try await driver.performSystemDelete(token)
    }

    func discardPreparedDeleteBatch(_ prepared: PreparedDeleteBatch) {
        lock.withLock {
            _ = preparedTokens.removeValue(forKey: prepared.batchAttemptId)
        }
        driver.releasePreparedBatch(batchAttemptId: prepared.batchAttemptId)
    }
}

/// 每批系统删除成功后的立即持久化落账器（`INV-7` / `INV-2478-4`）：
/// 1) 校验 `OrderStore` 行仍匹配精确 `mediaId` 与 `expectedSourceVersion` 后幂等写 `setSourceMissing(true)`；
/// 2) 按实际被删 `(hash, localIdentifier)` 精准移除 `SavedToGalleryStore` 映射；
/// 3) 按实际被删 `(hash, localIdentifier)` 精准失效 `LocalLibraryPort`（保留同哈希另一存活副本）。
final class LiveSafeCleanupLedgerCommitter: SafeCleanupLedgerCommitting, @unchecked Sendable {
    private let orders: OrderStore
    private let savedToGalleryStore: SavedToGalleryStore
    private let localLibrary: any LocalLibraryPort

    init(
        orders: OrderStore,
        savedToGalleryStore: SavedToGalleryStore,
        localLibrary: any LocalLibraryPort
    ) {
        self.orders = orders
        self.savedToGalleryStore = savedToGalleryStore
        self.localLibrary = localLibrary
    }

    func commitDeletedBatch(_ batch: [SafeCleanupCandidate]) throws {
        guard !batch.isEmpty else { return }
        var seenOrderIds: Set<Int64> = []
        var deletedEntries: [(hash: String, localIdentifier: String)] = []
        for item in batch {
            for orderId in item.orderIds where seenOrderIds.insert(orderId).inserted {
                if let order = try orders.get(orderId) {
                    guard order.mediaId == item.localIdentifier, order.state == .confirmed else {
                        continue
                    }
                    if let expectedVersion = item.expectedSourceVersion,
                       !expectedVersion.isEmpty,
                       order.sourceVersion != expectedVersion {
                        continue
                    }
                    _ = try orders.setSourceMissing(orderId, missing: true, audit: nil)
                }
            }
            for hash in item.hashesToUnbind {
                let normalized = hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !normalized.isEmpty {
                    deletedEntries.append((hash: normalized, localIdentifier: item.localIdentifier))
                }
            }
        }
        if !deletedEntries.isEmpty {
            _ = try savedToGalleryStore.removeMatching(entries: deletedEntries)
            try localLibrary.invalidateDeletedAssets(deletedEntries)
        }
    }
}

/// 手机端安全释放空间实时服务（`#2355`）。
final class LiveSafeCleanupService: SafeCleanupService, @unchecked Sendable {
    private let clientProvider: @Sendable () -> ProtoClient?
    private let pairingStore: PairingStore
    private let pairingLoss: PairingLoss
    private let orders: OrderStore
    private let savedToGalleryStore: SavedToGalleryStore
    private let offlineIndex: OfflineMetadataIndex
    private let localLibrary: any LocalLibraryPort
    private let media: LiveMediaLibrary
    private let folders: FolderRegistry
    private let logger: CoreLogger
    private let nowMs: @Sendable () -> Int64
    private let canWriteAndCleanup: @Sendable () -> Bool
    private let onBatchFreedBytes: (@Sendable (Int64) -> Void)?

    private let deleter: any SystemPhotoDeleting
    private let ledgerCommitter: LiveSafeCleanupLedgerCommitter
    private let journalStore: any SafeCleanupBatchJournalStoring
    private let executionGate = SafeCleanupExecutionGate()

    private let lock = NSLock()
    private var cachedCapabilities: [String]?
    private var cachedRole: CleanupPeerRole?
    private var cachedPool: SafeCleanupSnapshotPool?
    private var activePairingId: String?
    private var poolGeneration: UInt64 = 0
    private var libraryObserver: SafeCleanupPhotoLibraryObserver?

    init(
        clientProvider: @escaping @Sendable () -> ProtoClient?,
        pairingStore: PairingStore,
        pairingLoss: PairingLoss,
        orders: OrderStore,
        savedToGalleryStore: SavedToGalleryStore,
        offlineIndex: OfflineMetadataIndex,
        localLibrary: any LocalLibraryPort,
        media: LiveMediaLibrary,
        folders: FolderRegistry,
        logger: CoreLogger,
        nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        canWriteAndCleanup: @escaping @Sendable () -> Bool = { true },
        onBatchFreedBytes: (@Sendable (Int64) -> Void)? = nil,
        deleter: (any SystemPhotoDeleting)? = nil,
        journalStore: (any SafeCleanupBatchJournalStoring)? = nil
    ) {
        self.clientProvider = clientProvider
        self.pairingStore = pairingStore
        self.pairingLoss = pairingLoss
        self.orders = orders
        self.savedToGalleryStore = savedToGalleryStore
        self.offlineIndex = offlineIndex
        self.localLibrary = localLibrary
        self.media = media
        self.folders = folders
        self.logger = logger
        self.nowMs = nowMs
        self.canWriteAndCleanup = canWriteAndCleanup
        self.onBatchFreedBytes = onBatchFreedBytes
        self.deleter = deleter ?? PhotoKitSafeCleanupDeleter(localLibrary: localLibrary)
        self.ledgerCommitter = LiveSafeCleanupLedgerCommitter(
            orders: orders,
            savedToGalleryStore: savedToGalleryStore,
            localLibrary: localLibrary
        )
        self.journalStore = journalStore ?? FileSafeCleanupBatchJournalStore(
            directory: savedToGalleryStore.storageDirectory,
            logger: logger
        )
        self.activePairingId = Self.resolveActivePairingId(pairingStore: pairingStore, pairingLoss: pairingLoss)
        reconcilePendingJournalOnStartup()
    }

    deinit {
        if let observer = lock.withLock({ libraryObserver }) {
            observer.stop()
        }
    }

    var peerRole: CleanupPeerRole {
        guard let record = pairingStore.load(),
              !record.lost,
              !record.pairingId.isEmpty,
              !pairingLoss.isLost(pairingId: record.pairingId) else {
            return .unknown
        }
        return lock.withLock { cachedRole ?? .member }
    }

    var desktopCapability: CleanupDesktopCapability {
        guard let caps = lock.withLock({ cachedCapabilities }) else {
            return .unknown
        }
        return caps.contains(SafeCleanupProto.capability) ? .supported : .unsupported
    }

    func resetSessionState() {
        let refreshedPairing = Self.resolveActivePairingId(pairingStore: pairingStore, pairingLoss: pairingLoss)
        lock.withLock {
            cachedCapabilities = nil
            cachedRole = nil
            cachedPool = nil
            activePairingId = refreshedPairing
            poolGeneration &+= 1
        }
    }

    private func refreshCachedActivePairingId() {
        let refreshed = Self.resolveActivePairingId(pairingStore: pairingStore, pairingLoss: pairingLoss)
        lock.withLock {
            activePairingId = refreshed
        }
    }

    /// 零磁盘 I/O 实时配对 ID 读数（供 Step 4 交接点同步终检调用）。
    private func liveActivePairingIdZeroIO() -> String? {
        guard let cached = lock.withLock({ activePairingId }), !cached.isEmpty else {
            return nil
        }
        guard !pairingLoss.isLost(pairingId: cached) else {
            return nil
        }
        return cached
    }

    private static func resolveActivePairingId(pairingStore: PairingStore, pairingLoss: PairingLoss) -> String? {
        guard let record = pairingStore.load(),
              !record.lost,
              !record.pairingId.isEmpty,
              !pairingLoss.isLost(pairingId: record.pairingId) else {
            return nil
        }
        return record.pairingId
    }

    /// 冷启动单槽对账：仅当 `SYSTEM_CONFIRMED` 归属当前活跃配对时幂等补账清槽；异配对残留隔离清槽不写账；`SUBMITTED_UNKNOWN` 清槽计 0 成功。
    private func reconcilePendingJournalOnStartup() {
        do {
            let summary = try makeExecutor().reconcilePendingJournal(expectedPairingId: liveActivePairingIdZeroIO())
            switch summary {
            case .none:
                break
            case .clearedUnknown(let attemptId, let itemCount):
                logger.log("safe-cleanup: startup cleared unconfirmed batch \(attemptId) (\(itemCount) items, 0 credited)")
            case .clearedStalePairing(let attemptId, _, let itemCount):
                logger.log("safe-cleanup: startup cleared stale-pairing batch \(attemptId) (\(itemCount) items, not committed)")
            case .reconciledSystemConfirmed(let attemptId, let itemCount):
                logger.log("safe-cleanup: startup reconciled confirmed batch \(attemptId) (\(itemCount) items)")
            }
        } catch {
            logger.log("safe-cleanup: startup pending journal reconciliation deferred: \(error.localizedDescription)")
        }
    }

    func invalidatePool() {
        lock.withLock {
            cachedPool = nil
            poolGeneration &+= 1
        }
    }

    private func ensureLibraryObserverRegistered() {
        let needsStart: SafeCleanupPhotoLibraryObserver? = lock.withLock {
            guard libraryObserver == nil else { return nil }
            let observer = SafeCleanupPhotoLibraryObserver { [weak self] in
                self?.invalidatePool()
            }
            libraryObserver = observer
            return observer
        }
        needsStart?.start()
    }

    /// 备份范围红线校验（Items 12 & 13）：
    /// 空范围 `[]` 与读取范围失败 `nil` 均匹配 0 个 OrderStore 候选；且对 `.allInBackupScope`、`.month`、`.album` 全部强制适用。
    static func isOrderInActiveBackupScope(
        orderBucketAlbums: Set<String>,
        assetAlbums: Set<String>,
        creationDateMs: Int64?,
        activePhotoScope: Set<String>?,
        activeSince: BackupSince
    ) -> Bool {
        guard let activePhotoScope, !activePhotoScope.isEmpty else {
            return false
        }
        let matchesAlbums = !orderBucketAlbums.isDisjoint(with: activePhotoScope) || !assetAlbums.isDisjoint(with: activePhotoScope)
        guard matchesAlbums else {
            return false
        }
        return ScopeKey.inTime(capturedAtMs: creationDateMs, since: activeSince)
    }

    private struct SafeCleanupHelloWire: Decodable, Sendable {
        let capabilities: [String]
        let pairingId: String?
        let role: String?

        enum CodingKeys: String, CodingKey {
            case capabilities
            case pairingId = "pairing_id"
            case role
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.capabilities = (try? container.decodeIfPresent([String].self, forKey: .capabilities)) ?? []
            self.pairingId = try? container.decodeIfPresent(String.self, forKey: .pairingId)
            self.role = try? container.decodeIfPresent(String.self, forKey: .role)
        }
    }

    func refreshDesktopCapability() async {
        guard let record = pairingStore.load(),
              !record.lost,
              !record.pairingId.isEmpty,
              !pairingLoss.isLost(pairingId: record.pairingId),
              let client = clientProvider() else {
            lock.withLock { activePairingId = nil }
            return
        }
        lock.withLock { activePairingId = record.pairingId }
        do {
            let hello = try await ProtoSafeCleanupVerifier.runBounded(
                timeoutMs: SafeCleanupProto.verifyTimeoutMs,
                sleep: nil
            ) {
                try await client.call(Methods.hello, EmptyParams(), as: SafeCleanupHelloWire.self)
            }
            if helloUnpairedRejection(advertised: hello.pairingId, local: record.pairingId) != nil {
                pairingLoss.markLost(pairingId: record.pairingId)
                lock.withLock {
                    cachedCapabilities = nil
                    cachedRole = .unknown
                    activePairingId = nil
                }
                return
            }
            lock.withLock {
                cachedCapabilities = hello.capabilities
                if let rawRole = hello.role {
                    cachedRole = CleanupPeerRole.fromWireRole(rawRole)
                }
            }
        } catch let rejection as ProtoRejection {
            if let error = rejection.error {
                switch error.reasonKind {
                case .roleForbidden:
                    lock.withLock { cachedRole = .viewer }
                case .notPaired:
                    pairingLoss.markLost(pairingId: record.pairingId)
                    lock.withLock {
                        cachedCapabilities = nil
                        cachedRole = .unknown
                        activePairingId = nil
                    }
                default:
                    break
                }
            }
        } catch {
            logger.log("safe-cleanup: hello refresh failed (\(error.localizedDescription))")
        }
    }

    func loadPool() async -> SafeCleanupSnapshotPool {
        let (cached, loadGen): (SafeCleanupSnapshotPool?, UInt64) = lock.withLock {
            (cachedPool, poolGeneration)
        }
        if let cached {
            return cached
        }
        let folderRecords = folders.allRecords().filter { $0.status != FolderMediaSource.pendingScopeStatus }
        var folderBackedUpCount = 0
        var confirmedFolderRaw: [SafeCleanupRawCandidate] = []

        var confirmedPhotoOrders: [Order] = []
        if let cursor = try? orders.currentOrders().cursor() {
            while let order = try? cursor.next() {
                guard order.state == .confirmed, !order.sourceMissing,
                      let hash = order.contentHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      SafeCleanupProto.isValidLowerHex64(hash) else {
                    continue
                }
                if LocalFirstOriginals.parseFolderMediaId(order.mediaId) != nil || order.mediaId.hasPrefix("folder:") {
                    folderBackedUpCount += 1
                    confirmedFolderRaw.append(
                        SafeCleanupRawCandidate(
                            localIdentifier: order.mediaId,
                            sourceIdentifier: order.mediaId,
                            orderId: order.id,
                            source: .backedUpOrder,
                            primaryHash: hash,
                            orderConfirmed: true,
                            creationDateMs: order.createdAtMs,
                            isFolderSource: true
                        )
                    )
                } else {
                    confirmedPhotoOrders.append(order)
                }
            }
        }

        let folderSummary: FolderCleanupSummary?
        if folderRecords.isEmpty && folderBackedUpCount == 0 {
            folderSummary = nil
        } else {
            let localCount = folderRecords.reduce(0) { $0 + $1.items.count }
            folderSummary = FolderCleanupSummary(
                folderCount: folderRecords.count,
                localPhotoCount: localCount,
                backedUpCount: folderBackedUpCount
            )
        }

        let capturedAtMs = nowMs()
        guard localLibrary.currentPhotoAccess().canReadPhotos else {
            return SafeCleanupSnapshotPool(
                rawCandidates: [],
                photoAccessDenied: true,
                folderSummary: folderSummary,
                capturedAtMs: capturedAtMs
            )
        }

        ensureLibraryObserverRegistered()

        // Item 12：读取范围失败或空范围 [] 严格关闭 OrderStore 扫描，绝不放宽为全部相册
        let (activePhotoScope, savedSince): (Set<String>?, BackupSince) = {
            do {
                let savedScope = try media.savedScope()
                let since = (try media.savedSince()) ?? .all
                let savedPhotoIds = Set((savedScope ?? []).filter { !$0.hasPrefix("folder:") && !$0.isEmpty })
                return (savedPhotoIds, since)
            } catch {
                logger.log("safe-cleanup: backup scope unreadable, skipping OrderStore scan: \(error)")
                return (nil, .all)
            }
        }()

        let savedEntries = savedToGalleryStore.allEntries()
        let bytesByHash = (try? offlineIndex.allBytesByHash()) ?? [:]

        var photoIds: Set<String> = []
        if let activePhotoScope, !activePhotoScope.isEmpty {
            for order in confirmedPhotoOrders where !order.mediaId.isEmpty {
                photoIds.insert(order.mediaId)
            }
        }
        for (_, entry) in savedEntries where !entry.localIdentifier.isEmpty {
            photoIds.insert(entry.localIdentifier)
        }

        guard !photoIds.isEmpty else {
            let pool = SafeCleanupSnapshotPool(
                rawCandidates: confirmedFolderRaw,
                photoAccessDenied: false,
                folderSummary: folderSummary,
                capturedAtMs: capturedAtMs
            )
            lock.withLock {
                if poolGeneration == loadGen { cachedPool = pool }
            }
            return pool
        }

        // L1 一次批量元属性读取：严禁在此处调用 PHAssetResourceManager.requestData 读流或发网络 hello！
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: Array(photoIds), options: nil)
        var assetsById: [String: PHAsset] = [:]
        assetsById.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in
            assetsById[asset.localIdentifier] = asset
        }

        let existingIds = Array(assetsById.keys)
        let membershipByAsset = AlbumMembership(library: PhotoKitLibrary()).of(existingIds)

        struct AssetFacts {
            let asset: PHAsset
            let resources: [PHAssetResource]
            let creationDateMs: Int64?
            let modificationDateMs: Int64?
            let hasAdjustmentData: Bool
            let isUneditedSavedAsset: Bool
            let isFavorite: Bool
            let canDelete: Bool
            let isLivePhoto: Bool
            let primaryResourceBytes: Int64
            let pairedVideoResourceBytes: Int64
            let albumIds: [String]
        }

        var factsById: [String: AssetFacts] = [:]
        factsById.reserveCapacity(existingIds.count)

        for assetId in existingIds {
            guard let asset = assetsById[assetId] else { continue }
            let resources = PHAssetResource.assetResources(for: asset)
            let types = resources.map(\.type)
            let hasAdjustment = resources.contains {
                $0.type == .adjustmentData || $0.type == .fullSizePhoto || $0.type == .fullSizeVideo
            }
            let selectedResource = selectOriginalResource(types: types, mediaType: asset.mediaType).map { resources[$0] }
            let isLivePhoto = asset.mediaSubtypes.contains(.photoLive)
            let pairedVideoResource = selectPairedVideoResource(
                types: types,
                mediaType: asset.mediaType,
                mediaSubtypes: asset.mediaSubtypes
            ).map { resources[$0] }
            let isUneditedSaved = PhotoKitAssetVersionChecker.isUneditedSavedAsset(asset: asset, resources: resources)

            factsById[assetId] = AssetFacts(
                asset: asset,
                resources: resources,
                creationDateMs: PhotoMediaSource.capturedAtMs(asset),
                modificationDateMs: asset.modificationDate.map { Int64($0.timeIntervalSince1970 * 1000) },
                hasAdjustmentData: hasAdjustment,
                isUneditedSavedAsset: isUneditedSaved,
                isFavorite: asset.isFavorite,
                canDelete: asset.canPerform(.delete),
                isLivePhoto: isLivePhoto,
                primaryResourceBytes: PhotoKitAssetVersionChecker.localResourceBytes(selectedResource),
                pairedVideoResourceBytes: PhotoKitAssetVersionChecker.localResourceBytes(pairedVideoResource),
                albumIds: membershipByAsset[assetId] ?? []
            )
        }

        var rawCandidates: [SafeCleanupRawCandidate] = confirmedFolderRaw

        for order in confirmedPhotoOrders {
            guard let facts = factsById[order.mediaId],
                  let hash = order.contentHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                continue
            }
            // Items 12 & 13：对所有入口（全局 / 月份 / 相册）强制先按当前备份范围过滤 OrderStore 候选
            let orderBucketAlbums = Set(ScopeKey.decode(order.bucketId).albums)
            let assetAlbums = Set(facts.albumIds)
            guard Self.isOrderInActiveBackupScope(
                orderBucketAlbums: orderBucketAlbums,
                assetAlbums: assetAlbums,
                creationDateMs: facts.creationDateMs,
                activePhotoScope: activePhotoScope,
                activeSince: savedSince
            ) else {
                continue
            }

            let versionMatches = PhotoKitAssetVersionChecker.matchesSourceVersionSynchronously(
                orderVersion: order.sourceVersion,
                asset: facts.asset,
                resources: facts.resources
            )
            var companionConfirmed = false
            var companionHash: String?
            if facts.isLivePhoto, let companion = try? orders.companionOrder(mediaId: order.mediaId, primaryHash: hash) {
                companionConfirmed = (companion.state == .confirmed)
                companionHash = companion.companionHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }

            let estimatedBytes = PhotoKitAssetVersionChecker.combinedEstimatedBytes(
                primaryIndexedBytes: bytesByHash[hash] ?? 0,
                primaryResourceBytes: facts.primaryResourceBytes,
                isLivePhoto: facts.isLivePhoto,
                companionIndexedBytes: companionHash.flatMap { bytesByHash[$0] } ?? 0,
                pairedVideoResourceBytes: facts.pairedVideoResourceBytes
            )
            rawCandidates.append(
                SafeCleanupRawCandidate(
                    localIdentifier: order.mediaId,
                    sourceIdentifier: order.mediaId,
                    albumIdentifiers: facts.albumIds,
                    orderId: order.id,
                    source: .backedUpOrder,
                    primaryHash: hash,
                    orderConfirmed: order.state == .confirmed,
                    sourceMissing: order.sourceMissing,
                    sourceVersionMatches: versionMatches,
                    isLivePhoto: facts.isLivePhoto,
                    companionConfirmed: companionConfirmed,
                    companionHash: companionHash,
                    creationDateMs: facts.creationDateMs,
                    savedAtMs: nil,
                    hasAdjustmentData: facts.hasAdjustmentData,
                    modificationDateMs: facts.modificationDateMs,
                    isFavorite: facts.isFavorite,
                    locallyAvailable: true,
                    canDelete: facts.canDelete,
                    estimatedBytes: estimatedBytes,
                    isFolderSource: false,
                    expectedSourceVersion: order.sourceVersion,
                    requiresUneditedAsset: false
                )
            )
        }

        for (rawHash, entry) in savedEntries {
            let hash = rawHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard SafeCleanupProto.isValidLowerHex64(hash),
                  let facts = factsById[entry.localIdentifier] else {
                continue
            }
            var companionConfirmed = false
            var companionHash: String?
            if facts.isLivePhoto, let companion = try? orders.companionOrder(mediaId: entry.localIdentifier, primaryHash: hash) {
                companionConfirmed = (companion.state == .confirmed)
                companionHash = companion.companionHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            let estimatedBytes = PhotoKitAssetVersionChecker.combinedEstimatedBytes(
                primaryIndexedBytes: bytesByHash[hash] ?? 0,
                primaryResourceBytes: facts.primaryResourceBytes,
                isLivePhoto: facts.isLivePhoto,
                companionIndexedBytes: companionHash.flatMap { bytesByHash[$0] } ?? 0,
                pairedVideoResourceBytes: facts.pairedVideoResourceBytes
            )
            // Item 15：绝不硬编码 sourceVersionMatches: true；必须通过本机未编辑/来源版本核查
            rawCandidates.append(
                SafeCleanupRawCandidate(
                    localIdentifier: entry.localIdentifier,
                    sourceIdentifier: entry.localIdentifier,
                    albumIdentifiers: facts.albumIds,
                    orderId: nil,
                    source: .savedToGallery,
                    primaryHash: hash,
                    orderConfirmed: true,
                    sourceMissing: false,
                    sourceVersionMatches: facts.isUneditedSavedAsset,
                    isLivePhoto: facts.isLivePhoto,
                    companionConfirmed: companionConfirmed,
                    companionHash: companionHash,
                    creationDateMs: facts.creationDateMs,
                    savedAtMs: entry.savedAtEpochMs,
                    hasAdjustmentData: facts.hasAdjustmentData,
                    modificationDateMs: facts.modificationDateMs,
                    isFavorite: facts.isFavorite,
                    locallyAvailable: true,
                    canDelete: facts.canDelete,
                    estimatedBytes: estimatedBytes,
                    isFolderSource: false,
                    expectedSourceVersion: nil,
                    requiresUneditedAsset: true
                )
            )
        }

        let pool = SafeCleanupSnapshotPool(
            rawCandidates: rawCandidates,
            photoAccessDenied: false,
            folderSummary: folderSummary,
            capturedAtMs: capturedAtMs
        )
        lock.withLock {
            if poolGeneration == loadGen { cachedPool = pool }
        }
        return pool
    }

    func scan(scope: SafeCleanupScope, options: CleanupFilterOptions) async -> SafeCleanupScanSnapshot {
        let pool = await loadPool()
        return SafeCleanupScanSnapshot.project(
            from: SafeCleanupProjection(pool: pool),
            scope: scope,
            options: options,
            nowMs: nowMs()
        )
    }

    /// 仅在用户点击最终提交前，对选定子集做有界并发、带单次超时与总预算的 iCloud 优化存储探测（绝不在扫描阶段调用）。
    func detectCloudOptimizedCount(for candidates: [SafeCleanupCandidate]) async -> Int {
        guard !candidates.isEmpty else { return 0 }
        let alreadyFlagged = candidates.filter { !$0.locallyAvailable }.count
        let toProbe = candidates.filter(\.locallyAvailable)
        guard !toProbe.isEmpty, localLibrary.currentPhotoAccess().canReadPhotos else {
            return alreadyFlagged
        }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: toProbe.map(\.localIdentifier), options: nil)
        var resourcesToProbe: [PHAssetResource] = []
        resourcesToProbe.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in
            let resources = PHAssetResource.assetResources(for: asset)
            let types = resources.map(\.type)
            if let idx = selectOriginalResource(types: types, mediaType: asset.mediaType) {
                resourcesToProbe.append(resources[idx])
            }
        }
        guard !resourcesToProbe.isEmpty else { return alreadyFlagged }
        let probedCloudCount: Int = (try? await ProtoSafeCleanupVerifier.runBounded(timeoutMs: 2_500) {
            await withTaskGroup(of: Bool?.self) { group in
                let maxConcurrent = 6
                var nextIndex = 0
                var cloudCount = 0

                func enqueueNext() {
                    guard nextIndex < resourcesToProbe.count, !Task.isCancelled else { return }
                    let resource = resourcesToProbe[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await PhotoKitOriginalSource.isLocal(
                            resource,
                            timeoutNs: PhotoKitOriginalSource.defaultLocalityProbeTimeoutNs
                        )
                    }
                }

                for _ in 0..<min(maxConcurrent, resourcesToProbe.count) {
                    enqueueNext()
                }
                for await result in group {
                    if result == false {
                        cloudCount += 1
                    }
                    enqueueNext()
                }
                return cloudCount
            }
        }) ?? 0
        return alreadyFlagged + probedCloudCount
    }

    func thumbnail(for candidate: SafeCleanupCandidate, targetPx: Int) async -> UIImage? {
        if let local = await localLibrary.thumbnail(hash: candidate.primaryHash, isVideo: false, maxPx: targetPx) {
            return local
        }
        guard targetPx > 0,
              localLibrary.currentPhotoAccess().canReadPhotos,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [candidate.localIdentifier], options: nil).firstObject else {
            return nil
        }
        return await Self.requestFastLocalThumbnail(for: asset, maxPx: targetPx)
    }

    func verify(candidates: [SafeCleanupCandidate]) async throws -> SafeCleanupVerificationOutcome {
        try Task.checkCancellation()
        guard canWriteAndCleanup() else {
            throw EntitlementGateError.readOnlyBlocked
        }
        refreshCachedActivePairingId()
        if lock.withLock({ cachedCapabilities == nil }) {
            await refreshDesktopCapability()
        }
        try Task.checkCancellation()
        guard clientProvider() != nil else {
            throw SafeCleanupError.disconnected
        }
        let executor = makeExecutor()
        do {
            return try await executor.verify(candidates: candidates)
        } catch let error as SafeCleanupError {
            if error == .roleForbidden {
                lock.withLock { cachedRole = .viewer }
            }
            throw error
        }
    }

    func executeDeletion(
        plan: SafeCleanupVerifiedPlan,
        onProgress: @escaping @Sendable (SafeCleanupBatchProgress) -> Void
    ) async throws -> SafeCleanupExecutionResult {
        try await executionGate.withExclusiveAccess {
            guard self.canWriteAndCleanup() else {
                throw EntitlementGateError.readOnlyBlocked
            }
            self.refreshCachedActivePairingId()
            let executor = self.makeExecutor()
            defer { self.invalidatePool() }
            return try await executor.executeDeletion(plan: plan, onProgress: onProgress)
        }
    }

    func submit(
        candidates: [SafeCleanupCandidate],
        onProgress: @escaping @Sendable (SafeCleanupBatchProgress) -> Void
    ) async throws -> SafeCleanupSubmissionOutcome {
        let outcome = try await verify(candidates: candidates)
        switch outcome {
        case .nothingToDelete(let skipped):
            return .nothingToDelete(skippedMissingCount: skipped)
        case .needsPartialConfirmation(let plan):
            return .needsPartialConfirmation(plan)
        case .readyToDelete(let plan):
            let result = try await executeDeletion(plan: plan, onProgress: onProgress)
            return .completed(result)
        }
    }

    private func makeExecutor() -> SafeCleanupExecutor {
        let clientProvider = self.clientProvider
        let pairingStore = self.pairingStore
        let pairingLoss = self.pairingLoss
        let verifier = ProtoSafeCleanupVerifier(
            invokeRPC: { request, requestTimeoutMs in
                guard let client = clientProvider() else {
                    throw SafeCleanupError.disconnected
                }
                return try await client.call(
                    SafeCleanupProto.method,
                    request,
                    as: AssetVerifyPresentReply.self,
                    timeoutMs: requestTimeoutMs
                )
            },
            capabilitiesProvider: { [weak self] in
                self?.lock.withLock { self?.cachedCapabilities }
            },
            onPairingRejected: { [weak self] error in
                if error == .notPaired, let record = pairingStore.load(), !record.pairingId.isEmpty {
                    pairingLoss.markLost(pairingId: record.pairingId)
                    self?.lock.withLock {
                        self?.cachedCapabilities = nil
                        self?.cachedRole = .unknown
                        self?.activePairingId = nil
                    }
                }
            }
        )
        return SafeCleanupExecutor(
            verifier: verifier,
            deleter: deleter,
            ledgerCommitter: ledgerCommitter,
            journalStore: journalStore,
            livePairingIdProvider: { [weak self] in
                self?.liveActivePairingIdZeroIO()
            },
            wallNowMs: nowMs,
            onBatchCommitted: onBatchFreedBytes
        )
    }

    private static func requestFastLocalThumbnail(for asset: PHAsset, maxPx: Int) async -> UIImage? {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        let size = CGSize(width: maxPx, height: maxPx)
        let box = PreviewThumbBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
                let reqId = PHImageManager.default().requestImage(
                    for: asset,
                    targetSize: size,
                    contentMode: .aspectFill,
                    options: options
                ) { image, info in
                    let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
                    let cancelled = (info?[PHImageCancelledKey] as? Bool) == true
                    let hasError = info?[PHImageErrorKey] != nil
                    if degraded && !cancelled && !hasError {
                        return
                    }
                    let valid = (!cancelled && !hasError) ? image : nil
                    if box.finish() {
                        continuation.resume(returning: valid)
                    }
                }
                box.setId(reqId)
            }
        } onCancel: {
            if let reqId = box.cancel() {
                PHImageManager.default().cancelImageRequest(reqId)
            }
        }
    }
}

private final class PreviewThumbBox: @unchecked Sendable {
    private let lock = NSLock()
    private var requestId: PHImageRequestID?
    private var cancelled = false
    private var finished = false

    func setId(_ id: PHImageRequestID) {
        let shouldCancel: Bool = lock.withLock {
            requestId = id
            return cancelled && !finished
        }
        if shouldCancel { PHImageManager.default().cancelImageRequest(id) }
    }

    func cancel() -> PHImageRequestID? {
        lock.withLock {
            cancelled = true
            return finished ? nil : requestId
        }
    }

    func finish() -> Bool {
        lock.withLock {
            guard !finished else { return false }
            finished = true
            return true
        }
    }
}

/// 监听系统图库变更并在发生变更时失效 L1 本地元数据快照（确保进页只批读一次，变更时增量刷新）。
private final class SafeCleanupPhotoLibraryObserver: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    private let onChange: @Sendable () -> Void

    init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
    }

    func start() {
        PHPhotoLibrary.shared().register(self)
    }

    func stop() {
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
    }

    func photoLibraryDidChange(_: PHChange) {
        onChange()
    }
}
