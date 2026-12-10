import Foundation
import Photos
import PPassCore
import PPassMedia

/// 系统相册删除端口的 PhotoKit 生产实现：仅使用 `PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(...) }`，
/// 并严格在每批删除前的最后瞬间硬过滤 `asset.canPerform(.delete)`（`INV-4`、`INV-M3-9`）。
final class PhotoKitSafeCleanupDeleter: SystemPhotoDeleting, @unchecked Sendable {
    private let localLibrary: any LocalLibraryPort

    init(localLibrary: any LocalLibraryPort) {
        self.localLibrary = localLibrary
    }

    func filterDeletableIdentifiers(_ identifiers: [String]) async -> Set<String> {
        guard !identifiers.isEmpty, localLibrary.currentPhotoAccess().canReadPhotos else {
            return []
        }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var allowed: Set<String> = []
        allowed.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in
            if asset.canPerform(.delete) {
                allowed.insert(asset.localIdentifier)
            }
        }
        return allowed
    }

    func deleteAssets(localIdentifiers: [String]) async throws -> SystemDeleteBatchOutcome {
        guard localLibrary.currentPhotoAccess().canReadPhotos else {
            throw SafeCleanupError.photoLibraryPermissionDenied
        }
        guard !localIdentifiers.isEmpty else {
            return .deleted
        }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: localIdentifiers, options: nil)
        var toDelete: [PHAsset] = []
        toDelete.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in
            if asset.canPerform(.delete) {
                toDelete.append(asset)
            }
        }
        guard !toDelete.isEmpty else {
            return .deleted
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(toDelete as NSArray)
            }
            return .deleted
        } catch {
            if Self.isUserCancelledError(error) {
                return .cancelled
            }
            throw SafeCleanupError.deletionFailed(error.localizedDescription)
        }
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

/// 每批系统删除成功后的立即持久化落账器（`INV-7`）：
/// 1) `OrderStore.setSourceMissing(true)`；
/// 2) `SavedToGalleryStore.remove(hashes:)`；
/// 3) `LocalLibraryPort.invalidate(hashes:)`（防旧原图句柄回退与零重新上传）。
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
        var hashesToUnbind: Set<String> = []
        for item in batch {
            for orderId in item.orderIds where seenOrderIds.insert(orderId).inserted {
                _ = try orders.setSourceMissing(orderId, missing: true, audit: nil)
            }
            for hash in item.hashesToUnbind {
                let normalized = hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !normalized.isEmpty {
                    hashesToUnbind.insert(normalized)
                }
            }
        }
        if !hashesToUnbind.isEmpty {
            _ = try savedToGalleryStore.remove(hashes: hashesToUnbind)
            try localLibrary.invalidate(hashes: hashesToUnbind)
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

    private let deleter: PhotoKitSafeCleanupDeleter
    private let ledgerCommitter: LiveSafeCleanupLedgerCommitter

    private let lock = NSLock()
    private var cachedCapabilities: [String]?
    private var cachedRoleForbidden = false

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
        nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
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
        self.deleter = PhotoKitSafeCleanupDeleter(localLibrary: localLibrary)
        self.ledgerCommitter = LiveSafeCleanupLedgerCommitter(
            orders: orders,
            savedToGalleryStore: savedToGalleryStore,
            localLibrary: localLibrary
        )
    }

    var peerRole: CleanupPeerRole {
        guard let record = pairingStore.load(), !record.lost, !record.pairingId.isEmpty else {
            return .unknown
        }
        return lock.withLock { cachedRoleForbidden ? .guest : .member }
    }

    var desktopCapability: CleanupDesktopCapability {
        guard let caps = lock.withLock({ cachedCapabilities }) else {
            return .unknown
        }
        return caps.contains(SafeCleanupProto.capability) ? .supported : .unsupported
    }

    func resetSessionState() {
        lock.withLock {
            cachedCapabilities = nil
            cachedRoleForbidden = false
        }
    }

    func refreshDesktopCapability() async {
        guard let record = pairingStore.load(), !record.lost, !record.pairingId.isEmpty,
              let client = clientProvider() else {
            return
        }
        do {
            let hello = try await client.call(Methods.hello, EmptyParams(), as: Hello.self)
            if helloUnpairedRejection(advertised: hello.pairingId, local: record.pairingId) != nil {
                pairingLoss.markLost(pairingId: record.pairingId)
                lock.withLock { cachedCapabilities = nil }
                return
            }
            lock.withLock {
                cachedCapabilities = hello.capabilities
            }
        } catch let rejection as ProtoRejection {
            if let error = rejection.error {
                switch error.reasonKind {
                case .roleForbidden:
                    lock.withLock { cachedRoleForbidden = true }
                case .notPaired:
                    pairingLoss.markLost(pairingId: record.pairingId)
                    lock.withLock { cachedCapabilities = nil }
                default:
                    break
                }
            }
        } catch {
            logger.log("safe-cleanup: hello refresh failed (\(error.localizedDescription))")
        }
    }

    func scan(scope: SafeCleanupScope, options: CleanupFilterOptions) async -> SafeCleanupScanSnapshot {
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

        guard localLibrary.currentPhotoAccess().canReadPhotos else {
            return SafeCleanupScanSnapshot(
                filterResult: SafeCleanupFilter.evaluate(
                    rawCandidates: [],
                    scope: scope,
                    options: options,
                    nowMs: nowMs()
                ),
                photoAccessDenied: true,
                folderSummary: folderSummary
            )
        }

        let savedScope = (try? media.savedScope()) ?? nil
        let effectiveScope = LiveBackend.engineSelectedScope(
            saved: savedScope,
            known: media.knownAlbums(),
            records: folderRecords
        )
        let savedSince = (try? media.savedSince()) ?? .all
        let savedEntries = savedToGalleryStore.allEntries()
        let bytesByHash = (try? offlineIndex.allBytesByHash()) ?? [:]

        var photoIds: Set<String> = []
        for order in confirmedPhotoOrders where !order.mediaId.isEmpty {
            photoIds.insert(order.mediaId)
        }
        for (_, entry) in savedEntries where !entry.localIdentifier.isEmpty {
            photoIds.insert(entry.localIdentifier)
        }

        guard !photoIds.isEmpty else {
            return SafeCleanupScanSnapshot(
                filterResult: SafeCleanupFilter.evaluate(
                    rawCandidates: confirmedFolderRaw,
                    scope: scope,
                    options: options,
                    nowMs: nowMs()
                ),
                photoAccessDenied: false,
                folderSummary: folderSummary
            )
        }

        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: Array(photoIds), options: nil)
        var assetsById: [String: PHAsset] = [:]
        assetsById.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in
            assetsById[asset.localIdentifier] = asset
        }

        let existingIds = Array(assetsById.keys)
        let membershipByAsset = AlbumMembership(library: PhotoKitLibrary()).of(existingIds)

        // 预先查出每张 PhotoKit 资源是否本地可得、当前 sourceVersion 与调整信息
        struct AssetFacts {
            let creationDateMs: Int64?
            let modificationDateMs: Int64?
            let hasAdjustmentData: Bool
            let isFavorite: Bool
            let canDelete: Bool
            let isLivePhoto: Bool
            let locallyAvailable: Bool
            let currentSourceVersion: String?
            let estimatedBytes: Int64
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
            let isLocal: Bool
            if let selectedResource {
                isLocal = await PhotoKitOriginalSource.isLocal(selectedResource) == true
            } else {
                isLocal = false
            }

            var currentVersion: String?
            if selectedResource != nil {
                var digest: String?
                if selectedResource?.type == .fullSizePhoto || selectedResource?.type == .fullSizeVideo {
                    if let adj = resources.first(where: { $0.type == .adjustmentData }),
                       let data = await IOSOriginalReader.readLocalData(of: adj) {
                        digest = IOSOriginalReader.adjustmentDigestHex(of: data)
                    } else {
                        currentVersion = nil
                    }
                }
                if selectedResource?.type != .fullSizePhoto && selectedResource?.type != .fullSizeVideo || digest != nil {
                    let modMs = Int64((asset.modificationDate ?? asset.creationDate ?? .distantPast).timeIntervalSince1970 * 1000)
                    let content = originalContent(types: types, mediaType: asset.mediaType, adjustmentDigest: digest, modifiedAtMs: modMs)
                    if !content.degraded {
                        currentVersion = content.version
                    }
                }
            }

            let fileBytes = (selectedResource?.value(forKey: "fileSize") as? Int64) ?? 0
            let creationMs = PhotoMediaSource.capturedAtMs(asset)
            let modificationMs = asset.modificationDate.map { Int64($0.timeIntervalSince1970 * 1000) }
            let albums = membershipByAsset[assetId] ?? []

            factsById[assetId] = AssetFacts(
                creationDateMs: creationMs,
                modificationDateMs: modificationMs,
                hasAdjustmentData: hasAdjustment,
                isFavorite: asset.isFavorite,
                canDelete: asset.canPerform(.delete),
                isLivePhoto: asset.mediaSubtypes.contains(.photoLive),
                locallyAvailable: isLocal,
                currentSourceVersion: currentVersion,
                estimatedBytes: max(0, fileBytes),
                albumIds: albums
            )
        }

        var rawCandidates: [SafeCleanupRawCandidate] = confirmedFolderRaw

        for order in confirmedPhotoOrders {
            guard let facts = factsById[order.mediaId],
                  let hash = order.contentHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                continue
            }
            // 当前选定备份范围内的 OrderStore 检查
            let orderBucketAlbums = Set(ScopeKey.decode(order.bucketId).albums)
            let assetAlbums = Set(facts.albumIds)
            let matchesBackupAlbums = effectiveScope.isEmpty || !orderBucketAlbums.isDisjoint(with: effectiveScope) || !assetAlbums.isDisjoint(with: effectiveScope)
            let matchesBackupSince = ScopeKey.inTime(capturedAtMs: facts.creationDateMs, since: savedSince)
            if scope == .allInBackupScope && (!matchesBackupAlbums || !matchesBackupSince) {
                continue
            }

            let versionMatches = (!order.sourceVersion.isEmpty && facts.currentSourceVersion == order.sourceVersion)
            var companionConfirmed = false
            var companionHash: String?
            if facts.isLivePhoto, let companion = try? orders.companionOrder(mediaId: order.mediaId, primaryHash: hash) {
                companionConfirmed = (companion.state == .confirmed)
                companionHash = companion.companionHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }

            let estimatedBytes = max(bytesByHash[hash] ?? 0, facts.estimatedBytes)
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
                    locallyAvailable: facts.locallyAvailable,
                    canDelete: facts.canDelete,
                    estimatedBytes: estimatedBytes,
                    isFolderSource: false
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
            let estimatedBytes = max(bytesByHash[hash] ?? 0, facts.estimatedBytes)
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
                    sourceVersionMatches: true,
                    isLivePhoto: facts.isLivePhoto,
                    companionConfirmed: companionConfirmed,
                    companionHash: companionHash,
                    creationDateMs: facts.creationDateMs,
                    savedAtMs: entry.savedAtEpochMs,
                    hasAdjustmentData: facts.hasAdjustmentData,
                    modificationDateMs: facts.modificationDateMs,
                    isFavorite: facts.isFavorite,
                    locallyAvailable: facts.locallyAvailable,
                    canDelete: facts.canDelete,
                    estimatedBytes: estimatedBytes,
                    isFolderSource: false
                )
            )
        }

        let filtered = SafeCleanupFilter.evaluate(
            rawCandidates: rawCandidates,
            scope: scope,
            options: options,
            nowMs: nowMs()
        )
        return SafeCleanupScanSnapshot(
            filterResult: filtered,
            photoAccessDenied: false,
            folderSummary: folderSummary
        )
    }

    func verify(candidates: [SafeCleanupCandidate]) async throws -> SafeCleanupVerificationOutcome {
        if lock.withLock({ cachedCapabilities == nil }) {
            await refreshDesktopCapability()
        }
        guard clientProvider() != nil else {
            throw SafeCleanupError.disconnected
        }
        let executor = makeExecutor()
        do {
            return try await executor.verify(candidates: candidates)
        } catch let error as SafeCleanupError {
            if error == .roleForbidden {
                lock.withLock { cachedRoleForbidden = true }
            }
            throw error
        }
    }

    func executeDeletion(
        plan: SafeCleanupVerifiedPlan,
        onProgress: @escaping @Sendable (SafeCleanupBatchProgress) -> Void
    ) async throws -> SafeCleanupExecutionResult {
        let executor = makeExecutor()
        return try await executor.executeDeletion(plan: plan, onProgress: onProgress)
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
            onPairingRejected: { error in
                if error == .notPaired, let record = pairingStore.load(), !record.pairingId.isEmpty {
                    pairingLoss.markLost(pairingId: record.pairingId)
                }
            }
        )
        return SafeCleanupExecutor(
            verifier: verifier,
            deleter: deleter,
            ledgerCommitter: ledgerCommitter
        )
    }
}
