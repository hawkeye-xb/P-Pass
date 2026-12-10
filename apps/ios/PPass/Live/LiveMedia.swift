import Foundation
import Photos
import PPassCore
import PPassMedia
import UIKit
import UniformTypeIdentifiers

final class LiveMediaLibrary: MediaLibrary, @unchecked Sendable {
    typealias CoverImageCompletion = @Sendable (UIImage?, [AnyHashable: Any]?) -> Void
    typealias CoverImageRequester = @Sendable (
        _ assetId: String,
        _ targetSize: CGSize,
        _ contentMode: PHImageContentMode,
        _ options: PHImageRequestOptions,
        _ resultHandler: @escaping CoverImageCompletion
    ) -> PHImageRequestID?

    typealias PhotoAssetSaver = @Sendable (_ fileURL: URL, _ isVideo: Bool) async throws -> String?
    typealias LivePhotoAssetSaver = @Sendable (_ stillImageURL: URL, _ pairedVideoURL: URL) async throws -> String?
    typealias AssetExistsChecker = @Sendable (_ localIdentifier: String) -> Bool

    private let auth: PhotoAuthorizationProviding
    private let library: any PhotoLibraryReading
    private let catalog: AlbumCatalog
    private let albumListing: (() -> [AlbumBucket])?
    private let scopeStore: () -> BackupScopeStore
    private let requestCoverImage: CoverImageRequester
    private let cancelCoverImage: @Sendable (PHImageRequestID) -> Void
    private let resolveSavedStore: @Sendable () -> SavedToGalleryStore?
    private let photoSaver: PhotoAssetSaver
    private let livePhotoSaver: LivePhotoAssetSaver
    private let assetExists: AssetExistsChecker
    private let hasCustomAssetExists: Bool
    private let inTimeFilter: @Sendable (Set<String>, BackupSince) -> Set<String>

    private let cacheLock = NSLock()
    private var localLibraryStorage: (any LocalLibraryPort)?
    private var pendingSavedIdentifiers: [String: String] = [:]
    private var cacheGeneration: UInt64 = 0
    private var albumsCache: (level: PhotoAccessLevel, buckets: [AlbumBucket])?
    private var lightweightCache: (level: PhotoAccessLevel, collections: [LibraryCollection])?
    private var onScopeSaved: (@Sendable () -> Void)?
    private var onAccessChanged: (@Sendable () -> Void)?

    init(
        scopeStore: @escaping () -> BackupScopeStore,
        auth: PhotoAuthorizationProviding = PhotoKitAuthorization(),
        library: any PhotoLibraryReading = PhotoKitLibrary(),
        albumListing: (() -> [AlbumBucket])? = nil,
        requestCoverImage: CoverImageRequester? = nil,
        cancelCoverImage: (@Sendable (PHImageRequestID) -> Void)? = nil,
        savedStore: (@Sendable () -> SavedToGalleryStore?)? = nil,
        photoSaver: PhotoAssetSaver? = nil,
        livePhotoSaver: LivePhotoAssetSaver? = nil,
        assetExists: AssetExistsChecker? = nil,
        localLibrary: (any LocalLibraryPort)? = nil,
        inTimeFilter: @escaping @Sendable (Set<String>, BackupSince) -> Set<String> = PhotoMediaSource.inTime
    ) {
        self.scopeStore = scopeStore
        self.auth = auth
        self.library = library
        self.catalog = AlbumCatalog(library: library)
        self.albumListing = albumListing
        self.inTimeFilter = inTimeFilter
        self.localLibraryStorage = localLibrary
        self.hasCustomAssetExists = (assetExists != nil)
        self.resolveSavedStore = savedStore ?? {
            guard let root = try? LiveBackend.resolveRoot(logger: NoopLogger()) else { return nil }
            return SavedToGalleryStore(directory: root.url)
        }
        self.photoSaver = photoSaver ?? { fileURL, isVideo in
            var placeholder: String?
            try await PHPhotoLibrary.shared().performChanges {
                let request = isVideo
                    ? PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
                    : PHAssetCreationRequest.creationRequestForAssetFromImage(atFileURL: fileURL)
                placeholder = request?.placeholderForCreatedAsset?.localIdentifier
            }
            return placeholder
        }
        self.livePhotoSaver = livePhotoSaver ?? { stillImageURL, pairedVideoURL in
            var placeholder: String?
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let photoOptions = PHAssetResourceCreationOptions()
                photoOptions.shouldMoveFile = false
                request.addResource(with: .photo, fileURL: stillImageURL, options: photoOptions)
                let videoOptions = PHAssetResourceCreationOptions()
                videoOptions.shouldMoveFile = false
                request.addResource(with: .pairedVideo, fileURL: pairedVideoURL, options: videoOptions)
                placeholder = request.placeholderForCreatedAsset?.localIdentifier
            }
            return placeholder
        }
        self.assetExists = assetExists ?? { id in
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard status == .authorized || status == .limited else { return false }
            return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).count > 0
        }
        self.requestCoverImage = requestCoverImage ?? { assetId, targetSize, contentMode, options, resultHandler in
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil).firstObject else {
                resultHandler(nil, nil)
                return nil
            }
            return PHImageManager.default().requestImage(
                for: asset,
                targetSize: targetSize,
                contentMode: contentMode,
                options: options
            ) { image, info in
                resultHandler(image, info)
            }
        }
        self.cancelCoverImage = cancelCoverImage ?? { requestId in
            PHImageManager.default().cancelImageRequest(requestId)
        }
    }

    private static let albumCatalogQueue = DispatchQueue(label: "com.ppass.ios.album-catalog", qos: .userInitiated)

    /// 封面请求仅读取本地快速缩略图，不联网拉取 iCloud 原图。
    static func coverRequestOptions() -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .fastFormat
        options.resizeMode = .fast
        return options
    }

    /// 只有完整授权才展示计数与完成态。
    func access() -> MediaAccess { Self.map(auth.currentLevel()) }

    static func map(_ level: PhotoAccessLevel) -> MediaAccess {
        let p = PhotoAccessPresentation.of(level)
        if p.showsBackupCounts { return .full }
        return level == .limited ? .partial : .none
    }

    static func tier(_ level: PhotoAccessLevel) -> MediaAccessTier {
        switch map(level) {
        case .full: return .full
        case .partial: return .partial
        case .none: return .none
        }
    }

    func setOnScopeSaved(_ handler: @escaping @Sendable () -> Void) {
        cacheLock.withLock { onScopeSaved = handler }
    }

    func setOnAccessChanged(_ handler: @escaping @Sendable () -> Void) {
        cacheLock.withLock { onAccessChanged = handler }
    }

    func invalidateCaches() {
        cacheLock.withLock {
            cacheGeneration &+= 1
            albumsCache = nil
            lightweightCache = nil
        }
    }

    private func cachedLightweightCollections(for level: PhotoAccessLevel) -> [LibraryCollection]? {
        cacheLock.withLock {
            guard let cached = lightweightCache, cached.level == level else { return nil }
            return cached.collections
        }
    }

    private func storeLightweightCollections(_ collections: [LibraryCollection], level: PhotoAccessLevel, generation: UInt64) {
        guard auth.currentLevel() == level else { return }
        cacheLock.withLock {
            guard cacheGeneration == generation else { return }
            lightweightCache = (level, collections)
        }
    }

    private func lightweightCollectionsSync() -> [LibraryCollection] {
        let level = auth.currentLevel()
        switch level {
        case .full, .limited: break
        case .notDetermined, .denied, .restricted: return []
        }
        if let cached = cachedLightweightCollections(for: level) {
            return cached
        }
        let generation = cacheLock.withLock { cacheGeneration }
        let collections = catalog.selectableCollections()
        storeLightweightCollections(collections, level: level, generation: generation)
        return collections
    }

    private func lightweightCollectionsAsync(requireFullAccess: Bool) async -> [LibraryCollection]? {
        guard !Task.isCancelled else { return nil }
        let level = auth.currentLevel()
        if requireFullAccess {
            guard level == .full else { return nil }
        } else {
            switch level {
            case .full, .limited: break
            case .notDetermined, .denied, .restricted: return nil
            }
        }
        if let cached = cachedLightweightCollections(for: level) {
            return cached
        }
        let generation = cacheLock.withLock { cacheGeneration }
        let box = AsyncCatalogBox<[LibraryCollection]?>(cancelledValue: nil)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<[LibraryCollection]?, Never>) in
                guard box.install(continuation) else { return }
                Self.albumCatalogQueue.async { [self] in
                    guard !box.isCancelled else {
                        box.complete(with: nil)
                        return
                    }
                    let cols = self.catalog.selectableCollections()
                    if !box.isCancelled {
                        self.storeLightweightCollections(cols, level: level, generation: generation)
                    }
                    box.complete(with: cols)
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    func cachedExistingAlbumIds() -> Set<String>? {
        guard auth.currentLevel() == .full,
              let cached = cachedLightweightCollections(for: .full) else { return nil }
        return Set(cached.map(\.id))
    }

    func sourceAlbumEntries() -> [(id: String, name: String, isCameraAlbum: Bool)] {
        lightweightCollectionsSync().compactMap { col in
            guard let name = albumTitleOrNil(col.title) else { return nil }
            let isCameraAlbum = col.type == .smartAlbum && col.subtype == .smartAlbumUserLibrary
            return (id: col.id, name: name, isCameraAlbum: isCameraAlbum)
        }
    }

    func requestAccess() async -> MediaAccess {
        let before = auth.currentLevel()
        let after = await auth.requestFullAccess()
        if after != before {
            invalidateCaches()
            let handler = cacheLock.withLock { onAccessChanged }
            handler?()
        }
        return Self.map(after)
    }

    func albums() async throws -> [AlbumBucket] {
        guard !Task.isCancelled else { return [] }
        let level = auth.currentLevel()
        switch level {
        case .full, .limited: break
        case .notDetermined, .denied, .restricted: return []
        }
        if let albumListing { return albumListing() }
        if let cached = cacheLock.withLock({ albumsCache?.level == level ? albumsCache?.buckets : nil }) {
            return cached
        }
        let generation = cacheLock.withLock { cacheGeneration }
        let box = AsyncCatalogBox<[AlbumBucket]>(cancelledValue: [])
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<[AlbumBucket], Never>) in
                guard box.install(continuation) else { return }
                Self.albumCatalogQueue.async { [self] in
                    guard !box.isCancelled else {
                        box.complete(with: [])
                        return
                    }
                    let result = self.catalog.listAlbums().map {
                        AlbumBucket(
                            id: $0.id,
                            name: $0.title,
                            count: $0.count,
                            isCameraAlbum: $0.kind == .library,
                            coverAssetId: $0.coverAssetId
                        )
                    }
                    if !box.isCancelled, self.auth.currentLevel() == level {
                        self.cacheLock.withLock {
                            guard self.cacheGeneration == generation else { return }
                            self.albumsCache = (level, result)
                        }
                    }
                    box.complete(with: result)
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    func cover(_ album: AlbumBucket, side: CGFloat) async -> UIImage? {
        guard let id = album.coverAssetId, !Task.isCancelled else { return nil }
        let options = Self.coverRequestOptions()
        let scale = await UIScreen.main.scale
        guard !Task.isCancelled else { return nil }
        let targetSize = CGSize(width: side * 1.6 * scale, height: side * scale)
        let box = CoverRequestBox(cancelRequest: cancelCoverImage)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
                guard box.install(continuation) else { return }
                let reqId = requestCoverImage(id, targetSize, .aspectFill, options) { image, info in
                    let cancelled = (info?[PHImageCancelledKey] as? Bool) == true
                    let hasError = info?[PHImageErrorKey] != nil
                    let valid = (!cancelled && !hasError) ? image : nil
                    box.complete(with: valid)
                }
                box.setRequestId(reqId)
            }
        } onCancel: {
            box.cancel()
        }
    }

    func savedScope() throws -> Set<String>? { try scopeStore().selectedBucketIds() }
    func savedSince() throws -> BackupSince? { try scopeStore().since() }
    func knownAlbums() -> Set<String> {
        do { return try scopeStore().knownBucketIds() ?? [] } catch {
            AppLog.log("backup-scope: known albums unreadable: \(error)")
            return []
        }
    }

    func existingAlbumIds() async -> Set<String>? {
        guard let cols = await lightweightCollectionsAsync(requireFullAccess: true) else { return nil }
        return Set(cols.map(\.id))
    }

    func albumNames() async -> [String: String] {
        guard let cols = await lightweightCollectionsAsync(requireFullAccess: false) else { return [:] }
        var out: [String: String] = [:]
        for col in cols {
            guard let title = albumTitleOrNil(col.title) else { continue }
            out[col.id] = title
        }
        return out
    }

    func saveScope(_ selected: Set<String>, known: Set<String>, since: BackupSince) async throws {
        do {
            let previous = try scopeStore().selectedBucketIds() ?? []
            // 权限不可见不等于用户取消；只有当前仍可见却未勾选的相册才允许从旧范围移除。
            let invisibleSavedAlbums = previous.filter { !$0.hasPrefix("folder:") && !known.contains($0) }
            try scopeStore().saveScope(selected: selected.union(invisibleSavedAlbums), allCurrent: known.union(invisibleSavedAlbums), since: since)
            invalidateCaches()
            let handler = cacheLock.withLock { onScopeSaved }
            handler?()
        } catch {
            AppLog.log("backup-scope: save failed: \(error)")
            throw error
        }
    }

    /// 范围内总数 = 所选相册去重并集 + 已选文件夹（各自按时间档过滤）。
    /// 仅选文件夹时不依赖照片权限；包含相册且未完整授权时返回 nil。
    func inScopeTotal(folderCount: ((Set<String>, BackupSince) async -> Int64?)? = nil) async -> Int64? {
        let selected: Set<String>
        let since: BackupSince
        do {
            guard let saved = try savedScope() else { return nil }
            selected = saved
            since = try savedSince() ?? .all
        } catch {
            AppLog.log("backup-scope: unreadable, in-scope total unknown: \(error)")
            return nil
        }
        let selectedAlbums = selected.filter { !$0.hasPrefix("folder:") }
        let hasSelectedAlbum = !selectedAlbums.isEmpty
        let hasSelectedFolder = selected.contains { $0.hasPrefix("folder:") }
        if hasSelectedAlbum {
            guard access() == .full else { return nil }
            let ids = AlbumScope(library: library).assetIdentifiers(inAlbums: selectedAlbums)
            let albumTotal = Int64(inTimeFilter(ids, since).count)
            guard let folderCount else { return albumTotal }
            guard let folderTotal = await folderCount(selected, since) else { return nil }
            return albumTotal + folderTotal
        }
        if hasSelectedFolder {
            return await folderCount?(selected, since)
        }
        guard access() == .full else { return nil }
        return 0
    }

    func setLocalLibrary(_ port: (any LocalLibraryPort)?) {
        cacheLock.withLock {
            localLibraryStorage = port
        }
    }

    private func currentLocalLibrary() -> (any LocalLibraryPort)? {
        cacheLock.withLock { localLibraryStorage }
    }

    func clearPendingSavedIndices() {
        cacheLock.withLock { pendingSavedIdentifiers.removeAll() }
    }

    private func canVerifyGalleryAssetExistence() -> Bool {
        if hasCustomAssetExists { return true }
        if let local = currentLocalLibrary() {
            return local.canReadBackFromGallery
        }
        let level = auth.currentLevel()
        return level == .full || level == .limited
    }

    private func persistSavedRecord(hash: String, localIdentifier: String) throws {
        if let local = currentLocalLibrary() {
            try local.recordSavedToGallery(hash: hash, localIdentifier: localIdentifier)
        } else {
            try resolveSavedStore()?.remember(hash: hash, localIdentifier: localIdentifier)
        }
    }

    func retryPendingSavedIndex(hash: String) -> SaveToGalleryOutcome? {
        let key = hash.lowercased()
        guard let pendingId = cacheLock.withLock({ pendingSavedIdentifiers[key] }) else {
            return nil
        }
        if canVerifyGalleryAssetExistence(), !assetExists(pendingId) {
            cacheLock.withLock {
                if pendingSavedIdentifiers[key] == pendingId {
                    pendingSavedIdentifiers.removeValue(forKey: key)
                }
            }
            return nil
        }
        do {
            try persistSavedRecord(hash: key, localIdentifier: pendingId)
            cacheLock.withLock {
                if pendingSavedIdentifiers[key] == pendingId {
                    pendingSavedIdentifiers.removeValue(forKey: key)
                }
            }
            return .alreadyExists
        } catch {
            AppLog.log("save retry index persist failed: \(error)")
            return .savedPendingIndex(localIdentifier: pendingId)
        }
    }

    private func commitCreatedPlaceholder(_ placeholder: String?, for hash: String) -> SaveToGalleryOutcome {
        let key = hash.lowercased()
        guard let placeholder else { return .saved }
        do {
            try persistSavedRecord(hash: key, localIdentifier: placeholder)
            cacheLock.withLock {
                if pendingSavedIdentifiers[key] == placeholder {
                    pendingSavedIdentifiers.removeValue(forKey: key)
                }
            }
            return .saved
        } catch {
            AppLog.log("save created PhotoKit asset but failed to persist index: \(error)")
            cacheLock.withLock { pendingSavedIdentifiers[key] = placeholder }
            return .savedPendingIndex(localIdentifier: placeholder)
        }
    }

    func saveToGallery(fileURL: URL, isVideo: Bool, hash: String) async throws -> SaveToGalleryOutcome {
        if let pendingOutcome = retryPendingSavedIndex(hash: hash) {
            return pendingOutcome
        }
        if await stillExistsInGallery(hash: hash, isVideo: isVideo) {
            return .alreadyExists
        }
        let placeholder = try await photoSaver(fileURL, isVideo)
        return commitCreatedPlaceholder(placeholder, for: hash)
    }

    func saveLivePhotoToGallery(stillImageURL: URL, pairedVideoURL: URL, hash: String) async throws -> SaveToGalleryOutcome {
        if let pendingOutcome = retryPendingSavedIndex(hash: hash) {
            return pendingOutcome
        }
        if await stillExistsInGallery(hash: hash, isVideo: false) {
            return .alreadyExists
        }
        let placeholder = try await livePhotoSaver(stillImageURL, pairedVideoURL)
        return commitCreatedPlaceholder(placeholder, for: hash)
    }

    private func stillExistsInGallery(hash: String, isVideo: Bool) async -> Bool {
        if !hasCustomAssetExists, let local = currentLocalLibrary() {
            switch await local.verifyLocalAsset(hash: hash, isVideo: isVideo) {
            case let .localReady(entry):
                return entry.isSystemPhotosAsset
            case .permissionBlocked, .offloadedToICloud, .invalidOrEdited, .notIndexed:
                return false
            }
        }
        guard let id = resolveSavedStore()?.localIdentifier(for: hash) else { return false }
        if assetExists(id) {
            return true
        }
        _ = try? resolveSavedStore()?.remove(hash: hash)
        return false
    }
}

/// PhotoKit 媒体源：范围键编码所属可选相册集合，发现走收件箱（seq 游标），取件时按范围过滤。
final class PhotoMediaSource: MediaSource, @unchecked Sendable {
    typealias PhotoKitAuthorizing = PhotoAuthorizationProviding
    private let selected: @Sendable () -> Set<String>
    private let since: @Sendable () -> BackupSince
    private let accessDecided: @Sendable () -> Bool
    private let absenceTrusted: @Sendable () -> Bool
    private let library: any PhotoLibraryReading
    private let contents = OriginalContentReader()
    private let inbox: Inbox
    private let inTimeFilter: @Sendable (Set<String>, BackupSince) -> Set<String>

    private let cacheLock = NSLock()
    private var cacheGeneration: UInt64 = 0
    private var albumsCache: (level: PhotoAccessLevel, buckets: [AlbumBucket])?
    private var lightweightCache: (level: PhotoAccessLevel, collections: [LibraryCollection])?
    private var onScopeSaved: (@Sendable () -> Void)?
    private var onAccessChanged: (@Sendable () -> Void)?
    private let snapshotLoader: (@Sendable ([String], [String: [String]], [DiscoveryPosition?]?) async -> [MediaSnapshot])?
    private let log: @Sendable (String) -> Void

    /// 仅获得可读照片权限（full / limited）才可触碰 PhotoKit：notDetermined 会抢先弹权限框，denied/restricted 调变更历史会抛错并拖垮目录来源。
    static func canReadPhotoKit(_ level: PhotoAccessLevel) -> Bool {
        switch level {
        case .full, .limited: return true
        case .notDetermined, .denied, .restricted: return false
        }
    }

    init(selected: @escaping @Sendable () -> Set<String>, since: @escaping @Sendable () -> BackupSince, inbox: Inbox,
         auth: PhotoKitAuthorizing = PhotoKitAuthorization(),
         library: any PhotoLibraryReading = PhotoKitLibrary(),
         accessDecided: (@Sendable () -> Bool)? = nil,
         absenceTrusted: (@Sendable () -> Bool)? = nil,
         inTimeFilter: @escaping @Sendable (Set<String>, BackupSince) -> Set<String> = PhotoMediaSource.inTime,
         snapshotLoader: (@Sendable ([String], [String: [String]], [DiscoveryPosition?]?) async -> [MediaSnapshot])? = nil,
         log: @escaping @Sendable (String) -> Void) {
        self.selected = selected
        self.since = since
        self.library = library
        self.accessDecided = accessDecided ?? { PhotoMediaSource.canReadPhotoKit(auth.currentLevel()) }
        self.absenceTrusted = absenceTrusted ?? { auth.currentLevel() == .full }
        self.inTimeFilter = inTimeFilter
        self.snapshotLoader = snapshotLoader
        self.inbox = inbox
        self.log = log
    }

    private struct ScopeScanCache {
        let chosen: Set<String>
        let since: BackupSince
        let sortedIds: [String]
        let members: [String: [String]]
    }

    private let scopeCacheLock = NSLock()
    private var scopeCache: ScopeScanCache?
    private var scopeCacheGeneration: UInt64 = 0

    var hasScopeCache: Bool { scopeCacheLock.withLock { scopeCache != nil } }

    func invalidateScopeCache() {
        scopeCacheLock.withLock {
            scopeCacheGeneration &+= 1
            scopeCache = nil
        }
    }

    private static func sliceSortedIds(_ sortedIds: [String], after: String?, limit: Int) -> [String] {
        guard limit > 0, !sortedIds.isEmpty else { return [] }
        let startIndex: Int
        if let after {
            var lo = 0
            var hi = sortedIds.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if !MediaOrder.precedes(after, sortedIds[mid]) {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            startIndex = lo
        } else {
            startIndex = 0
        }
        guard startIndex < sortedIds.count else { return [] }
        let endIndex = min(startIndex + limit, sortedIds.count)
        return Array(sortedIds[startIndex..<endIndex])
    }

    static func inScope(bucketId: String, selected: Set<String>, since: BackupSince) -> Bool {
        ScopeKey.inScope(bucketId, selected: selected, since: since)
    }

    /// 预查询必须保留 `creationDate == nil` 的回退候选，避免漏掉缺失拍摄时间的资源。
    static func inTime(_ ids: Set<String>, since: BackupSince) -> Set<String> {
        guard case .since(let ms) = since, !ids.isEmpty else { return ids }
        let options = PHFetchOptions()
        let start = Date(timeIntervalSince1970: Double(ms) / 1000) as NSDate
        options.predicate = NSPredicate(format: "creationDate >= %@ OR (creationDate == nil AND modificationDate >= %@)", start, start)
        var out = Set<String>()
        PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: options).enumerateObjects { a, _, _ in out.insert(a.localIdentifier) }
        return out
    }

    static func capturedAtMs(_ asset: PHAsset) -> Int64? {
        (asset.creationDate ?? asset.modificationDate).map { Int64($0.timeIntervalSince1970 * 1000) }
    }

    /// 全量对账用 `all()` 一次拼全表，取件与 lookup 用 `of(ids)` 按张反查，两边保持键一致。
    private var membership: AlbumMembership { AlbumMembership(library: library) }

    private func snapshots(_ ids: [String], members: [String: [String]], positions: [DiscoveryPosition?]? = nil) async -> [MediaSnapshot] {
        guard !ids.isEmpty else { return [] }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var byId: [String: PHAsset] = [:]
        assets.enumerateObjects { a, _, _ in byId[a.localIdentifier] = a }
        var out: [MediaSnapshot] = []
        for i in ids.indices {
            let id = ids[i]
            guard let a = byId[id] else { continue }
            let content = await contents.read(a, resources: PHAssetResource.assetResources(for: a))
            if content.degraded { log("media: source version degraded for \(LogRedact.id(id)) (edit record unreadable or no original resource); falls back to modification time") }
            out.append(MediaSnapshot(mediaId: id, sourceVersion: content.version,
                                     bucketId: ScopeKey.encode(albums: members[id] ?? [], capturedAtMs: Self.capturedAtMs(a)),
                                     position: positions?[i] ?? nil))
        }
        return out
    }

    private func loadSnapshots(_ ids: [String], members: [String: [String]], positions: [DiscoveryPosition?]? = nil) async -> [MediaSnapshot] {
        if let snapshotLoader {
            return await snapshotLoader(ids, members, positions)
        }
        return await snapshots(ids, members: members, positions: positions)
    }

    func inScope(after: String?, limit: Int) async throws -> [MediaSnapshot] {
        let chosen = selected().filter { !$0.hasPrefix("folder:") }
        guard !chosen.isEmpty, accessDecided(), limit > 0 else {
            invalidateScopeCache()
            return []
        }
        let window = since()
        let cached: ScopeScanCache? = after == nil ? nil : scopeCacheLock.withLock {
            guard let existing = scopeCache, existing.chosen == chosen, existing.since == window else { return nil }
            return existing
        }
        let scanCache: ScopeScanCache
        let generation: UInt64
        if let cached {
            scanCache = cached
            generation = scopeCacheLock.withLock { scopeCacheGeneration }
        } else {
            let startGeneration = scopeCacheLock.withLock { () -> UInt64 in
                scopeCache = nil
                scopeCacheGeneration &+= 1
                return scopeCacheGeneration
            }
            let members = membership.all()
            // 时间档须在截取 limit 前过滤，防止整页被筛空导致 ScopeCursor 误判到底
            let candidates = Set(members.filter { !chosen.isDisjoint(with: $0.value) }.keys)
            let sortedIds = inTimeFilter(candidates, window)
                .sorted { MediaOrder.precedes($0, $1) }
            let built = ScopeScanCache(chosen: chosen, since: window, sortedIds: sortedIds, members: members)
            generation = scopeCacheLock.withLock {
                if scopeCacheGeneration == startGeneration, !sortedIds.isEmpty {
                    scopeCache = built
                }
                return scopeCacheGeneration
            }
            scanCache = built
        }

        let pageIds = Self.sliceSortedIds(scanCache.sortedIds, after: after, limit: limit)
        if pageIds.isEmpty {
            scopeCacheLock.withLock {
                if scopeCacheGeneration == generation {
                    scopeCache = nil
                }
            }
            return []
        }
        return await loadSnapshots(pageIds, members: scanCache.members)
    }

    /// 发现不够 limit 张时须向后翻页，防止前一页全在范围外导致后续新照片卡死。
    func changes(after position: DiscoveryPosition, limit: Int) async throws -> [MediaSnapshot] {
        var after = Inbox.seq(fromPosition: position.raw)
        var out: [MediaSnapshot] = []
        let chosen = selected().filter { !$0.hasPrefix("folder:") }
        guard !chosen.isEmpty, accessDecided() else { return [] }
        let window = since()
        while out.count < limit {
            try Task.checkCancellation()
            let rows = try inbox.entries(after: after, limit: limit)
            guard let last = rows.last else { break }
            after = last.seq
            let m = membership.of(rows.map(\.assetId))
            let kept = rows.filter { !chosen.isDisjoint(with: m[$0.assetId] ?? []) }
            out += await snapshots(kept.map(\.assetId), members: m, positions: kept.map { DiscoveryPosition(raw: Inbox.position(of: $0.seq)) })
                .filter { ScopeKey.inTime(capturedAtMs: ScopeKey.decode($0.bucketId).capturedAtMs, since: window) }
        }
        return Array(out.prefix(limit))
    }

    /// 未授权时不读变更令牌以防抢弹授权框，返回 0 留待首次取件时初始化。
    func currentPosition() async throws -> DiscoveryPosition {
        guard accessDecided() else { return DiscoveryPosition(raw: Inbox.position(of: 0)) }
        return DiscoveryPosition(raw: Inbox.position(of: try inbox.currentPosition()))
    }

    /// PhotoKit 无对外图库身份（token 内 store UUID 在重置后也不变），换库兜底靠 `preciseDiscovery = false`。
    func libraryIdentity() async throws -> String? { nil }

    func lookup(_ mediaId: String) async throws -> MediaDetails? {
        guard accessDecided() else { return nil }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [mediaId], options: nil).firstObject else { return nil }
        guard let snap = await snapshots([mediaId], members: membership.of([mediaId])).first else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        let index = selectOriginalResource(types: resources.map(\.type), mediaType: asset.mediaType)
        let res = index.map { resources[$0] }
        // 取原图前大小不可知（公开 API 不提供），以导入后实际字节数为准
        let size: Int64 = 0
        let mime = res.flatMap { UTType($0.uniformTypeIdentifier)?.preferredMIMEType } ?? "application/octet-stream"
        let captured = Int64((asset.creationDate ?? asset.modificationDate ?? .distantPast).timeIntervalSince1970 * 1000)
        return MediaDetails(snapshot: snap, fileName: res?.originalFilename ?? mediaId, mimeType: mime,
                            sizeBytes: size, captureAtMs: max(captured, 0))
    }

    func existingIds(_ mediaIds: [String]) async throws -> Set<String>? {
        guard absenceTrusted() else { return nil }
        var out = Set<String>()
        PHAsset.fetchAssets(withLocalIdentifiers: mediaIds, options: nil).enumerateObjects { a, _, _ in out.insert(a.localIdentifier) }
        return out
    }
}

// MARK: - 选范围相册目录与封面并发取消盒

private final class AsyncCatalogBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let cancelledValue: Value
    private var continuation: CheckedContinuation<Value, Never>?
    private var cancelled = false
    private var finished = false

    init(cancelledValue: Value) {
        self.cancelledValue = cancelledValue
    }

    var isCancelled: Bool { lock.withLock { cancelled } }

    func install(_ c: CheckedContinuation<Value, Never>) -> Bool {
        let alreadyCancelled: Bool = lock.withLock {
            if cancelled {
                finished = true
                return true
            }
            continuation = c
            return false
        }
        if alreadyCancelled {
            c.resume(returning: cancelledValue)
            return false
        }
        return true
    }

    func complete(with value: Value) {
        let c: CheckedContinuation<Value, Never>? = lock.withLock {
            guard !finished, let cont = continuation else { return nil }
            finished = true
            continuation = nil
            return cont
        }
        c?.resume(returning: value)
    }

    func cancel() {
        let c: CheckedContinuation<Value, Never>? = lock.withLock {
            cancelled = true
            guard !finished, let cont = continuation else { return nil }
            finished = true
            continuation = nil
            return cont
        }
        c?.resume(returning: cancelledValue)
    }
}

private final class CoverRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UIImage?, Never>?
    private var requestId: PHImageRequestID?
    private var cancelled = false
    private var finished = false
    private let cancelRequest: @Sendable (PHImageRequestID) -> Void

    init(cancelRequest: @escaping @Sendable (PHImageRequestID) -> Void) {
        self.cancelRequest = cancelRequest
    }

    func install(_ c: CheckedContinuation<UIImage?, Never>) -> Bool {
        let alreadyCancelled: Bool = lock.withLock {
            if cancelled {
                finished = true
                return true
            }
            continuation = c
            return false
        }
        if alreadyCancelled {
            c.resume(returning: nil)
            return false
        }
        return true
    }

    func setRequestId(_ id: PHImageRequestID?) {
        guard let id else { return }
        let shouldCancel: Bool = lock.withLock {
            if cancelled {
                return true
            }
            if !finished {
                requestId = id
            }
            return false
        }
        if shouldCancel {
            cancelRequest(id)
        }
    }

    func complete(with image: UIImage?) {
        let c: CheckedContinuation<UIImage?, Never>? = lock.withLock {
            guard !finished, let cont = continuation else { return nil }
            finished = true
            continuation = nil
            requestId = nil
            return cont
        }
        c?.resume(returning: image)
    }

    func cancel() {
        let (c, id): (CheckedContinuation<UIImage?, Never>?, PHImageRequestID?) = lock.withLock {
            cancelled = true
            let reqId = requestId
            requestId = nil
            guard !finished, let cont = continuation else { return (nil, reqId) }
            finished = true
            continuation = nil
            return (cont, reqId)
        }
        if let id {
            cancelRequest(id)
        }
        c?.resume(returning: nil)
    }
}

