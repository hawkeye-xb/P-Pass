// 查看本机已备份照片/视频时优先读本机相册与授权目录原图。
// 安全约束：`mediaId` / `PHAsset.localIdentifier` / 本地路径仅本层使用，绝不进上行请求或日志。
import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import Photos
import PPassCore
import PPassMedia
import UIKit
import UniformTypeIdentifiers

struct LocalOriginal: Equatable, Sendable {
    let mediaId: String
    let sourceVersion: String
}

struct LocalSourceIndex: Sendable {
    static let empty = LocalSourceIndex(byHash: [:], orderIdsByHash: [:], archivedAtMsByHash: [:])

    private let byHash: [String: LocalOriginal]
    private let orderIdsByHash: [String: Int64]
    private let archivedAtMsByHash: [String: Int64]

    init(byHash: [String: LocalOriginal], orderIdsByHash: [String: Int64] = [:], archivedAtMsByHash: [String: Int64] = [:]) {
        self.byHash = byHash
        self.orderIdsByHash = orderIdsByHash
        self.archivedAtMsByHash = archivedAtMsByHash
    }

    var hasEntries: Bool { !byHash.isEmpty }
    var allHashes: Set<String> { Set(byHash.keys) }

    func find(_ hash: String) -> LocalOriginal? {
        byHash[hash.lowercased()]
    }

    func orderId(_ hash: String) -> Int64? {
        orderIdsByHash[hash.lowercased()]
    }

    func archivedAtMs(_ hash: String) -> Int64? {
        archivedAtMsByHash[hash.lowercased()]
    }

    func inserting(hash: String, original: LocalOriginal, orderId: Int64?, archivedAtMs: Int64? = nil) -> LocalSourceIndex {
        let key = hash.lowercased()
        var next = byHash
        var nextIds = orderIdsByHash
        var nextArchived = archivedAtMsByHash
        if let existing = next[key], !MediaOrder.precedes(existing.mediaId, original.mediaId) && existing.mediaId != original.mediaId {
            return self
        }
        next[key] = original
        if let orderId { nextIds[key] = orderId }
        if let archivedAtMs { nextArchived[key] = archivedAtMs }
        return LocalSourceIndex(byHash: next, orderIdsByHash: nextIds, archivedAtMsByHash: nextArchived)
    }

    func removing(hashes: Set<String>) -> LocalSourceIndex {
        guard !hashes.isEmpty, !byHash.isEmpty else { return self }
        let normalized = Set(hashes.map { $0.lowercased() })
        var next = byHash
        var nextIds = orderIdsByHash
        var nextArchived = archivedAtMsByHash
        for key in normalized {
            next.removeValue(forKey: key)
            nextIds.removeValue(forKey: key)
            nextArchived.removeValue(forKey: key)
        }
        return next.isEmpty ? .empty : LocalSourceIndex(byHash: next, orderIdsByHash: nextIds, archivedAtMsByHash: nextArchived)
    }

    /// 同一指纹对应多条 mediaId 时按 UTF-8 字节序取最大以保证确定性；读取前仍须核对版本，不符则回退远端。
    static func of(_ orders: [Order]) -> LocalSourceIndex {
        var out: [String: LocalOriginal] = [:]
        var outIds: [String: Int64] = [:]
        var outArchived: [String: Int64] = [:]
        for order in orders {
            accumulate(&out, &outIds, &outArchived, order)
        }
        return out.isEmpty ? .empty : LocalSourceIndex(byHash: out, orderIdsByHash: outIds, archivedAtMsByHash: outArchived)
    }

    static func read(from store: OrderStore) -> LocalSourceIndex {
        do {
            let cursor = try store.currentOrders().cursor()
            var out: [String: LocalOriginal] = [:]
            var outIds: [String: Int64] = [:]
            var outArchived: [String: Int64] = [:]
            while let order = try cursor.next() {
                accumulate(&out, &outIds, &outArchived, order)
            }
            return out.isEmpty ? .empty : LocalSourceIndex(byHash: out, orderIdsByHash: outIds, archivedAtMsByHash: outArchived)
        } catch {
            return .empty
        }
    }

    private static func accumulate(_ out: inout [String: LocalOriginal], _ outIds: inout [String: Int64], _ outArchived: inout [String: Int64], _ order: Order) {
        guard order.state == .confirmed, !order.sourceMissing, !order.sourceVersion.isEmpty else { return }
        guard let rawHash = order.contentHash?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHash.isEmpty else { return }
        let key = rawHash.lowercased()
        if let seen = out[key], !MediaOrder.precedes(seen.mediaId, order.mediaId) {
            return
        }
        out[key] = LocalOriginal(mediaId: order.mediaId, sourceVersion: order.sourceVersion)
        outIds[key] = order.id
        let archivedMs = order.updatedAtMs > 0 ? order.updatedAtMs : (order.createdAtMs > 0 ? order.createdAtMs : 0)
        if archivedMs > 0 {
            outArchived[key] = archivedMs
        } else {
            outArchived.removeValue(forKey: key)
        }
    }
}

protocol LocalOriginalReading: Sendable {
    func currentPhotoAccess() -> LocalPhotoLibraryAccess
    func thumb(mediaId: String, sourceVersion: String, isVideo: Bool, maxPx: Int) async -> UIImage?
    func copy(mediaId: String, sourceVersion: String, isVideo: Bool, dest: URL, progress: @escaping @Sendable (Double) -> Void) async -> Bool
    func copyPairedVideo(mediaId: String, sourceVersion: String, dest: URL) async -> Bool
    func verifyBackedUp(mediaId: String, sourceVersion: String, isVideo: Bool) async -> LocalVerifyResult
    func verifySavedGalleryAsset(localIdentifier: String, isVideo: Bool) async -> LocalVerifyResult
    func thumbSavedGalleryAsset(localIdentifier: String, isVideo: Bool, maxPx: Int) async -> UIImage?
    func copySavedGalleryAsset(localIdentifier: String, isVideo: Bool, dest: URL, progress: @escaping @Sendable (Double) -> Void) async -> Bool
    func copySavedGalleryPairedVideo(localIdentifier: String, dest: URL) async -> Bool
    func originalMetadata(mediaId: String) -> (fileName: String?, formatLabel: String?)
}

extension LocalOriginalReading {
    func currentPhotoAccess() -> LocalPhotoLibraryAccess { .full }
    func copyPairedVideo(mediaId: String, sourceVersion: String, dest: URL) async -> Bool { false }
    func verifyBackedUp(mediaId: String, sourceVersion: String, isVideo: Bool) async -> LocalVerifyResult { .ready }
    func verifySavedGalleryAsset(localIdentifier: String, isVideo: Bool) async -> LocalVerifyResult { .invalidOrEdited }
    func thumbSavedGalleryAsset(localIdentifier: String, isVideo: Bool, maxPx: Int) async -> UIImage? { nil }
    func copySavedGalleryAsset(localIdentifier: String, isVideo: Bool, dest: URL, progress: @escaping @Sendable (Double) -> Void) async -> Bool { false }
    func copySavedGalleryPairedVideo(localIdentifier: String, dest: URL) async -> Bool { false }
    func originalMetadata(mediaId: String) -> (fileName: String?, formatLabel: String?) { (nil, nil) }
}

final class LocalFirstOriginals: LocalLibraryPort, @unchecked Sendable {
    private let reader: LocalOriginalReading
    private let loadIndex: @Sendable () -> LocalSourceIndex
    private let orderStore: OrderStore?
    private let savedStore: SavedToGalleryStore?
    private let mutationLock = NSLock()
    private let lock = NSLock()
    private var backedUpIndex: LocalSourceIndex = .empty
    private var savedByHash: [String: String] = [:]
    private var hasLoaded = false
    private var observers: [UUID: @Sendable (Set<String>) -> Void] = [:]

    init(reader: LocalOriginalReading,
         loadIndex: @escaping @Sendable () -> LocalSourceIndex,
         orderStore: OrderStore? = nil,
         savedStore: SavedToGalleryStore? = nil) {
        self.reader = reader
        self.loadIndex = loadIndex
        self.orderStore = orderStore
        self.savedStore = savedStore
    }

    static func parseFolderMediaId(_ mediaId: String) -> (sourceId: String, opaqueId: String)? {
        IOSOriginalReader.parseFolderMediaId(mediaId)
    }

    private func ensureLoadedUnlocked() {
        guard !hasLoaded else { return }
        backedUpIndex = loadIndex()
        savedByHash = savedStore?.allEntries().mapValues(\.localIdentifier) ?? [:]
        hasLoaded = true
    }

    func currentIndex() -> LocalSourceIndex {
        lock.withLock {
            ensureLoadedUnlocked()
            return backedUpIndex
        }
    }

    func currentPhotoAccess() -> LocalPhotoLibraryAccess {
        reader.currentPhotoAccess()
    }

    func hasIndexedEntry(hash: String) -> Bool {
        let key = hash.lowercased()
        return lock.withLock {
            ensureLoadedUnlocked()
            return backedUpIndex.find(key) != nil || savedByHash[key] != nil
        }
    }

    func hasSystemGalleryEntry(hash: String) -> Bool {
        let key = hash.lowercased()
        return lock.withLock {
            ensureLoadedUnlocked()
            if let backedUp = backedUpIndex.find(key), Self.parseFolderMediaId(backedUp.mediaId) == nil {
                return true
            }
            return savedByHash[key] != nil
        }
    }

    func localStorageKind(hash: String) -> LocalAssetStorageKind {
        let key = hash.lowercased()
        return lock.withLock {
            ensureLoadedUnlocked()
            if let backedUp = backedUpIndex.find(key), Self.parseFolderMediaId(backedUp.mediaId) == nil {
                return .systemGallery
            }
            if savedByHash[key] != nil {
                return .systemGallery
            }
            if backedUpIndex.find(key) != nil {
                return .authorizedFolder
            }
            return .computerOnly
        }
    }

    func assetMetadata(hash: String) -> LocalAssetMetadata {
        let key = hash.lowercased()
        let (backedUp, indexedArchivedAtMs, savedId) = lock.withLock { () -> (LocalOriginal?, Int64?, String?) in
            ensureLoadedUnlocked()
            return (backedUpIndex.find(key), backedUpIndex.archivedAtMs(key), savedByHash[key])
        }
        let storageKind: LocalAssetStorageKind
        let primaryMediaId: String?
        if let backedUp, Self.parseFolderMediaId(backedUp.mediaId) == nil {
            storageKind = .systemGallery
            primaryMediaId = backedUp.mediaId
        } else if let savedId {
            storageKind = .systemGallery
            primaryMediaId = savedId
        } else if let backedUp {
            storageKind = .authorizedFolder
            primaryMediaId = backedUp.mediaId
        } else {
            storageKind = .computerOnly
            primaryMediaId = nil
        }
        let archivedAtMs = indexedArchivedAtMs ?? savedStore?.entry(for: key)?.savedAtEpochMs
        let archivedAt: Date? = archivedAtMs.flatMap { $0 > 0 ? Date(timeIntervalSince1970: Double($0) / 1000.0) : nil }
        let readerMeta = primaryMediaId.flatMap { !$0.isEmpty ? reader.originalMetadata(mediaId: $0) : nil }
        return LocalAssetMetadata(
            storageKind: storageKind,
            fileName: readerMeta?.fileName,
            formatLabel: readerMeta?.formatLabel,
            archivedAt: archivedAt
        )
    }

    func verifyLocalAsset(hash: String, isVideo: Bool) async -> LocalAssetLiveness {
        let key = hash.lowercased()
        let (backedUp, backedUpOrderId, savedId) = lock.withLock { () -> (LocalOriginal?, Int64?, String?) in
            ensureLoadedUnlocked()
            return (backedUpIndex.find(key), backedUpIndex.orderId(key), savedByHash[key])
        }

        let canReadPhotos = reader.currentPhotoAccess().canReadPhotos
        var blocked = false
        var offloaded = false
        var sawInvalid = false

        let isFolderBackedUp = backedUp.map { Self.parseFolderMediaId($0.mediaId) != nil } ?? false

        // 1. 先检查系统相册候选（系统相册备份 + 已存回系统相册），避免同哈希目录副本掩盖已保存的系统相册条目
        if let backedUp, !isFolderBackedUp {
            if canReadPhotos {
                switch await reader.verifyBackedUp(mediaId: backedUp.mediaId, sourceVersion: backedUp.sourceVersion, isVideo: isVideo) {
                case .ready:
                    return .localReady(.backedUp(mediaId: backedUp.mediaId, sourceVersion: backedUp.sourceVersion, orderId: backedUpOrderId))
                case .permissionBlocked:
                    blocked = true
                case .offloadedToICloud:
                    offloaded = true
                case .invalidOrEdited:
                    sawInvalid = true
                }
            } else {
                blocked = true
            }
        }

        if let savedId {
            if canReadPhotos {
                switch await reader.verifySavedGalleryAsset(localIdentifier: savedId, isVideo: isVideo) {
                case .ready:
                    return .localReady(.savedToGallery(localIdentifier: savedId))
                case .permissionBlocked:
                    blocked = true
                case .offloadedToICloud:
                    offloaded = true
                case .invalidOrEdited:
                    healInvalidSavedRecord(hash: key, expectedLocalIdentifier: savedId)
                    sawInvalid = true
                }
            } else {
                blocked = true
            }
        }

        // 2. 系统相册未命中时，再将已验证的授权目录副本作为离线回退来源
        if let backedUp, isFolderBackedUp {
            switch await reader.verifyBackedUp(mediaId: backedUp.mediaId, sourceVersion: backedUp.sourceVersion, isVideo: isVideo) {
            case .ready:
                return .localReady(.backedUp(mediaId: backedUp.mediaId, sourceVersion: backedUp.sourceVersion, orderId: backedUpOrderId))
            case .permissionBlocked:
                blocked = true
            case .offloadedToICloud:
                offloaded = true
            case .invalidOrEdited:
                sawInvalid = true
            }
        }

        if blocked { return .permissionBlocked }
        if offloaded { return .offloadedToICloud }
        if sawInvalid { return .invalidOrEdited }
        return .notIndexed
    }

    func exportOriginal(
        hash: String,
        isVideo: Bool,
        expectedBytes: Int64?,
        to dest: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async -> Bool {
        let key = hash.lowercased()
        let (backedUp, savedId) = lock.withLock { () -> (LocalOriginal?, String?) in
            ensureLoadedUnlocked()
            return (backedUpIndex.find(key), savedByHash[key])
        }

        let canReadPhotos = reader.currentPhotoAccess().canReadPhotos
        let isFolderBackedUp = backedUp.map { Self.parseFolderMediaId($0.mediaId) != nil } ?? false

        if let backedUp, !isFolderBackedUp, canReadPhotos {
            let copied = await reader.copy(
                mediaId: backedUp.mediaId,
                sourceVersion: backedUp.sourceVersion,
                isVideo: isVideo,
                dest: dest,
                progress: progress
            )
            if copied, !Task.isCancelled, Self.matchesExpectedBytes(dest: dest, expectedBytes: expectedBytes) {
                return true
            }
            try? FileManager.default.removeItem(at: dest)
            if Task.isCancelled { return false }
        }

        if let savedId, canReadPhotos {
            let copied = await reader.copySavedGalleryAsset(
                localIdentifier: savedId,
                isVideo: isVideo,
                dest: dest,
                progress: progress
            )
            if copied, !Task.isCancelled, Self.matchesExpectedBytes(dest: dest, expectedBytes: expectedBytes) {
                return true
            }
            try? FileManager.default.removeItem(at: dest)
            if !Task.isCancelled {
                let status = await reader.verifySavedGalleryAsset(localIdentifier: savedId, isVideo: isVideo)
                if status == .invalidOrEdited {
                    healInvalidSavedRecord(hash: key, expectedLocalIdentifier: savedId)
                }
            } else {
                return false
            }
        }

        if let backedUp, isFolderBackedUp {
            let copied = await reader.copy(
                mediaId: backedUp.mediaId,
                sourceVersion: backedUp.sourceVersion,
                isVideo: isVideo,
                dest: dest,
                progress: progress
            )
            if copied, !Task.isCancelled, Self.matchesExpectedBytes(dest: dest, expectedBytes: expectedBytes) {
                return true
            }
            try? FileManager.default.removeItem(at: dest)
        }
        return false
    }

    func exportPairedVideo(hash: String, to dest: URL) async -> Bool {
        let key = hash.lowercased()
        let (backedUp, savedId) = lock.withLock { () -> (LocalOriginal?, String?) in
            ensureLoadedUnlocked()
            return (backedUpIndex.find(key), savedByHash[key])
        }

        let canReadPhotos = reader.currentPhotoAccess().canReadPhotos

        if let backedUp, canReadPhotos, await reader.copyPairedVideo(mediaId: backedUp.mediaId, sourceVersion: backedUp.sourceVersion, dest: dest) {
            return true
        }
        try? FileManager.default.removeItem(at: dest)
        if Task.isCancelled { return false }

        if let savedId, canReadPhotos {
            if await reader.copySavedGalleryPairedVideo(localIdentifier: savedId, dest: dest) {
                return true
            }
            try? FileManager.default.removeItem(at: dest)
            if !Task.isCancelled {
                let status = await reader.verifySavedGalleryAsset(localIdentifier: savedId, isVideo: false)
                if status == .invalidOrEdited {
                    healInvalidSavedRecord(hash: key, expectedLocalIdentifier: savedId)
                }
            }
        }
        return false
    }

    /// 断开配对或换电脑时清空内存快照，避免沿用旧账映射。
    func invalidate() {
        invalidateAll()
    }

    func invalidateAll() {
        let handlers = mutationLock.withLock { () -> [@Sendable (Set<String>) -> Void] in
            lock.withLock {
                backedUpIndex = .empty
                savedByHash = [:]
                hasLoaded = false
                return Array(observers.values)
            }
        }
        for handler in handlers {
            handler([])
        }
    }

    func notifyLibraryChanged() {
        let (changedHashes, handlers) = mutationLock.withLock { () -> (Set<String>, [@Sendable (Set<String>) -> Void]) in
            let nextBackedUp = loadIndex()
            let nextSaved = savedStore?.allEntries().mapValues(\.localIdentifier) ?? [:]
            return lock.withLock {
                backedUpIndex = nextBackedUp
                savedByHash = nextSaved
                hasLoaded = true
                let all = backedUpIndex.allHashes.union(savedByHash.keys)
                return (all, Array(observers.values))
            }
        }
        for handler in handlers {
            handler(changedHashes)
        }
    }

    func invalidate(hashes: Set<String>) throws {
        let targets = Set(hashes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        guard !targets.isEmpty else {
            notifyLibraryChanged()
            return
        }
        let handlers = try mutationLock.withLock { () -> [@Sendable (Set<String>) -> Void] in
            _ = try savedStore?.remove(hashes: targets)
            let nextBackedUp = loadIndex().removing(hashes: targets)
            var refreshedSaved = savedStore?.allEntries().mapValues(\.localIdentifier) ?? [:]
            for key in targets {
                refreshedSaved.removeValue(forKey: key)
            }
            return lock.withLock {
                backedUpIndex = nextBackedUp
                savedByHash = refreshedSaved
                hasLoaded = true
                return Array(observers.values)
            }
        }
        for handler in handlers {
            handler(targets)
        }
    }

    /// 精准解绑已删除本机资产（Item 11）：按 `(hash, localIdentifier)` 核对，仅删除指向已删照片的映射，
    /// 保留同哈希在其他相册或另一本机 `localIdentifier` 的存活记录与索引。
    func invalidateDeletedAssets(_ deleted: [(hash: String, localIdentifier: String)]) throws {
        guard !deleted.isEmpty else {
            notifyLibraryChanged()
            return
        }
        var deletedIdsByHash: [String: Set<String>] = [:]
        for item in deleted {
            let hash = item.hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let id = item.localIdentifier
            guard !hash.isEmpty, !id.isEmpty else { continue }
            deletedIdsByHash[hash, default: []].insert(id)
        }
        guard !deletedIdsByHash.isEmpty else {
            notifyLibraryChanged()
            return
        }

        let affectedHashes = Set(deletedIdsByHash.keys)
        let handlers = try mutationLock.withLock { () -> [@Sendable (Set<String>) -> Void] in
            _ = try savedStore?.removeMatching(entries: deleted)
            var nextBackedUp = loadIndex()
            var hashesToStripFromOrderIndex: Set<String> = []
            for (hash, deletedIds) in deletedIdsByHash {
                if let existing = nextBackedUp.find(hash), deletedIds.contains(existing.mediaId) {
                    hashesToStripFromOrderIndex.insert(hash)
                }
            }
            if !hashesToStripFromOrderIndex.isEmpty {
                nextBackedUp = nextBackedUp.removing(hashes: hashesToStripFromOrderIndex)
            }

            var refreshedSaved = savedStore?.allEntries().mapValues(\.localIdentifier) ?? [:]
            for (hash, deletedIds) in deletedIdsByHash {
                if let survivingId = refreshedSaved[hash], deletedIds.contains(survivingId) {
                    refreshedSaved.removeValue(forKey: hash)
                }
            }
            return lock.withLock {
                backedUpIndex = nextBackedUp
                savedByHash = refreshedSaved
                hasLoaded = true
                return Array(observers.values)
            }
        }
        for handler in handlers {
            handler(affectedHashes)
        }
    }

    func recordSavedToGallery(hash: String, localIdentifier: String) throws {
        let key = hash.lowercased()
        let handlers = try mutationLock.withLock { () -> [@Sendable (Set<String>) -> Void] in
            try savedStore?.remember(hash: key, localIdentifier: localIdentifier)
            return lock.withLock {
                ensureLoadedUnlocked()
                savedByHash[key] = localIdentifier
                return Array(observers.values)
            }
        }
        for handler in handlers {
            handler([key])
        }
    }

    func recordOrderConfirmed(hash: String, mediaId: String, sourceVersion: String, orderId: Int64?, archivedAtMs: Int64? = nil) {
        let key = hash.lowercased()
        guard !key.isEmpty, !mediaId.isEmpty, !sourceVersion.isEmpty else { return }
        let effectiveArchivedAtMs: Int64? = {
            if let archivedAtMs, archivedAtMs > 0 { return archivedAtMs }
            if let orderId, let order = try? orderStore?.get(orderId) {
                let ms = order.updatedAtMs > 0 ? order.updatedAtMs : order.createdAtMs
                if ms > 0 { return ms }
            }
            return nil
        }()
        let handlers = mutationLock.withLock { () -> [@Sendable (Set<String>) -> Void] in
            lock.withLock {
                ensureLoadedUnlocked()
                backedUpIndex = backedUpIndex.inserting(
                    hash: key,
                    original: LocalOriginal(mediaId: mediaId, sourceVersion: sourceVersion),
                    orderId: orderId,
                    archivedAtMs: effectiveArchivedAtMs
                )
                return Array(observers.values)
            }
        }
        for handler in handlers {
            handler([key])
        }
    }

    @discardableResult
    func unbindDeletedAssets(hashes: Set<String>, markOrdersSourceMissing: Bool = true) throws -> LocalLibraryUnbindResult {
        let targets = Set(hashes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        guard !targets.isEmpty else {
            return LocalLibraryUnbindResult(removedFromSavedStore: 0, markedOrdersMissing: 0, invalidatedHashes: [])
        }
        let (removedFromSaved, markedMissing, handlers) = try mutationLock.withLock {
            () -> (Int, Int, [@Sendable (Set<String>) -> Void]) in
            let savedBackup = savedStore?.allEntries()
            let removed = (try savedStore?.remove(hashes: targets)) ?? 0
            var marked = 0
            do {
                if markOrdersSourceMissing, let orderStore {
                    let cursor = try orderStore.currentOrders().cursor()
                    while let order = try cursor.next() {
                        guard order.state == .confirmed, !order.sourceMissing,
                              let h = order.contentHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                              targets.contains(h)
                        else { continue }
                        if try orderStore.setSourceMissing(order.id, missing: true, audit: nil) {
                            marked += 1
                        }
                    }
                }
            } catch {
                if let savedBackup, removed > 0 {
                    for (k, v) in savedBackup where targets.contains(k.lowercased()) {
                        try? savedStore?.remember(hash: k, localIdentifier: v.localIdentifier, savedAtEpochMs: v.savedAtEpochMs)
                    }
                }
                let nextBackedUp = loadIndex()
                let nextSaved = savedStore?.allEntries().mapValues(\.localIdentifier) ?? [:]
                lock.withLock {
                    backedUpIndex = nextBackedUp
                    savedByHash = nextSaved
                    hasLoaded = true
                }
                throw error
            }
            let obs = lock.withLock { () -> [@Sendable (Set<String>) -> Void] in
                ensureLoadedUnlocked()
                for key in targets {
                    savedByHash.removeValue(forKey: key)
                }
                backedUpIndex = backedUpIndex.removing(hashes: targets)
                return Array(observers.values)
            }
            return (removed, marked, obs)
        }
        for handler in handlers {
            handler(targets)
        }
        return LocalLibraryUnbindResult(
            removedFromSavedStore: removedFromSaved,
            markedOrdersMissing: markedMissing,
            invalidatedHashes: targets
        )
    }

    @discardableResult
    func observeChanges(_ handler: @escaping @Sendable (Set<String>) -> Void) -> UUID {
        let token = UUID()
        lock.withLock {
            observers[token] = handler
        }
        return token
    }

    func removeObserver(_ token: UUID) {
        lock.withLock {
            observers.removeValue(forKey: token)
        }
    }

    func thumb(hash: String, isVideo: Bool, maxPx: Int) async -> UIImage? {
        await thumbnail(hash: hash, isVideo: isVideo, maxPx: maxPx)
    }

    func thumbnail(hash: String, isVideo: Bool, maxPx: Int) async -> UIImage? {
        let key = hash.lowercased()
        let (backedUp, savedId) = lock.withLock { () -> (LocalOriginal?, String?) in
            ensureLoadedUnlocked()
            return (backedUpIndex.find(key), savedByHash[key])
        }
        let canReadPhotos = reader.currentPhotoAccess().canReadPhotos
        if let backedUp, (Self.parseFolderMediaId(backedUp.mediaId) != nil || canReadPhotos),
           let img = await reader.thumb(mediaId: backedUp.mediaId, sourceVersion: backedUp.sourceVersion, isVideo: isVideo, maxPx: maxPx) {
            return img
        }
        if !Task.isCancelled, let savedId, canReadPhotos {
            if let img = await reader.thumbSavedGalleryAsset(localIdentifier: savedId, isVideo: isVideo, maxPx: maxPx) {
                return img
            }
            if !Task.isCancelled {
                let status = await reader.verifySavedGalleryAsset(localIdentifier: savedId, isVideo: isVideo)
                if status == .invalidOrEdited {
                    healInvalidSavedRecord(hash: key, expectedLocalIdentifier: savedId)
                }
            }
        }
        return nil
    }

    func copy(hash: String, isVideo: Bool, dest: URL, progress: @escaping @Sendable (Double) -> Void) async -> Bool {
        await exportOriginal(hash: hash, isVideo: isVideo, expectedBytes: nil, to: dest, progress: progress)
    }

    func copyPairedVideo(hash: String, dest: URL) async -> Bool {
        await exportPairedVideo(hash: hash, to: dest)
    }

    private func healInvalidSavedRecord(hash: String, expectedLocalIdentifier: String) {
        let handlers = mutationLock.withLock { () -> [@Sendable (Set<String>) -> Void]? in
            let shouldHeal: Bool = lock.withLock {
                ensureLoadedUnlocked()
                return savedByHash[hash] == expectedLocalIdentifier
            }
            guard shouldHeal else { return nil }
            let removedOnDisk: Bool
            do {
                removedOnDisk = try savedStore?.removeIfMatching(hash: hash, expectedLocalIdentifier: expectedLocalIdentifier) ?? true
            } catch {
                return nil
            }
            if removedOnDisk {
                return lock.withLock { () -> [@Sendable (Set<String>) -> Void]? in
                    guard savedByHash[hash] == expectedLocalIdentifier else { return nil }
                    savedByHash.removeValue(forKey: hash)
                    return Array(observers.values)
                }
            }
            // 磁盘已变更为新记录（或已被其他并发流程清除）：用磁盘最新快照重同步内存，绝不覆盖新映射
            let refreshedSaved = savedStore?.allEntries().mapValues(\.localIdentifier) ?? [:]
            return lock.withLock { () -> [@Sendable (Set<String>) -> Void]? in
                guard savedByHash[hash] != refreshedSaved[hash] else { return nil }
                savedByHash = refreshedSaved
                hasLoaded = true
                return Array(observers.values)
            }
        }
        if let handlers {
            for handler in handlers {
                handler([hash])
            }
        }
    }

    private static func matchesExpectedBytes(dest: URL, expectedBytes: Int64?) -> Bool {
        guard let expectedBytes, expectedBytes > 0 else { return true }
        let actual = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        return actual == expectedBytes
    }
}

/// iOS 真实现：支持 PhotoKit `PHAsset`（`isNetworkAccessAllowed = false`，绝不触发 iCloud 下载或权限弹窗）
/// 与已授权目录源 `folder:<sourceId>:<opaque>`（根书签安全作用域 + 文件协调读取）。
final class IOSOriginalReader: LocalOriginalReading, @unchecked Sendable {
    private let folders: FolderRegistry
    private let logger: CoreLogger
    private let localAccess: LocalPhotoAccessProviding

    init(
        folders: FolderRegistry,
        logger: CoreLogger,
        auth: PhotoAuthorizationProviding = PhotoKitAuthorization(),
        localAccess: (any LocalPhotoAccessProviding)? = nil
    ) {
        self.folders = folders
        self.logger = logger
        if let localAccess {
            self.localAccess = localAccess
        } else if auth is PhotoKitAuthorization {
            self.localAccess = PhotoKitLocalAccessProvider()
        } else {
            self.localAccess = PhotoAuthorizationBridge(auth)
        }
    }

    func currentPhotoAccess() -> LocalPhotoLibraryAccess {
        localAccess.currentAccess()
    }

    func thumb(mediaId: String, sourceVersion: String, isVideo: Bool, maxPx: Int) async -> UIImage? {
        guard maxPx > 0, !sourceVersion.isEmpty else { return nil }
        if let folder = Self.parseFolderMediaId(mediaId) {
            return await folderThumb(sourceId: folder.sourceId, opaqueId: folder.opaqueId,
                                     expectedVersion: sourceVersion, isVideo: isVideo, maxPx: maxPx)
        }
        return await photoThumb(mediaId: mediaId, expectedVersion: sourceVersion, maxPx: maxPx)
    }

    func copy(mediaId: String, sourceVersion: String, isVideo: Bool, dest: URL,
              progress: @escaping @Sendable (Double) -> Void) async -> Bool {
        guard !sourceVersion.isEmpty else { return false }
        let ok: Bool
        if let folder = Self.parseFolderMediaId(mediaId) {
            ok = await folderCopy(sourceId: folder.sourceId, opaqueId: folder.opaqueId,
                                  expectedVersion: sourceVersion, dest: dest, progress: progress)
        } else {
            ok = await photoCopy(mediaId: mediaId, expectedVersion: sourceVersion, dest: dest, progress: progress)
        }
        if !ok {
            try? FileManager.default.removeItem(at: dest)
        }
        return ok
    }

    func copyPairedVideo(mediaId: String, sourceVersion: String, dest: URL) async -> Bool {
        guard !sourceVersion.isEmpty, Self.parseFolderMediaId(mediaId) == nil, !Task.isCancelled else { return false }
        guard let (asset, _) = await verifiedPhotoAsset(mediaId: mediaId, expectedVersion: sourceVersion) else { return false }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let index = selectPairedVideoResource(
            types: resources.map(\.type),
            mediaType: asset.mediaType,
            mediaSubtypes: asset.mediaSubtypes
        ) else {
            return false
        }
        let paired = resources[index]
        guard await PhotoKitOriginalSource.isLocal(paired) == true, !Task.isCancelled else { return false }
        return await streamLocalResource(paired, to: dest, progress: { _ in })
    }

    func verifyBackedUp(mediaId: String, sourceVersion: String, isVideo: Bool) async -> LocalVerifyResult {
        guard !sourceVersion.isEmpty else { return .invalidOrEdited }
        if let folder = Self.parseFolderMediaId(mediaId) {
            let valid = await withVerifiedFolderFile(sourceId: folder.sourceId, opaqueId: folder.opaqueId, expectedVersion: sourceVersion) { _, _ in true }
            return valid == true ? .ready : .invalidOrEdited
        }
        guard canReadPhotoLibrary else { return .permissionBlocked }
        guard let (_, selected) = await verifiedPhotoAsset(mediaId: mediaId, expectedVersion: sourceVersion) else {
            return .invalidOrEdited
        }
        guard await PhotoKitOriginalSource.isLocal(selected) == true else {
            return .offloadedToICloud
        }
        return .ready
    }

    private enum SavedGalleryResourceState {
        case ready(PHAsset, PHAssetResource, [PHAssetResource])
        case permissionBlocked
        case offloaded
        case invalid
    }

    func verifySavedGalleryAsset(localIdentifier: String, isVideo: Bool) async -> LocalVerifyResult {
        switch await verifiedSavedPhotoResource(localIdentifier: localIdentifier, isVideo: isVideo) {
        case .ready: return .ready
        case .permissionBlocked: return .permissionBlocked
        case .offloaded: return .offloadedToICloud
        case .invalid: return .invalidOrEdited
        }
    }

    func thumbSavedGalleryAsset(localIdentifier: String, isVideo: Bool, maxPx: Int) async -> UIImage? {
        guard maxPx > 0, !Task.isCancelled else { return nil }
        guard case let .ready(asset, _, _) = await verifiedSavedPhotoResource(localIdentifier: localIdentifier, isVideo: isVideo) else {
            return nil
        }
        return await requestLocalThumbnail(for: asset, maxPx: maxPx)
    }

    func copySavedGalleryAsset(localIdentifier: String, isVideo: Bool, dest: URL, progress: @escaping @Sendable (Double) -> Void) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard case let .ready(_, resource, _) = await verifiedSavedPhotoResource(localIdentifier: localIdentifier, isVideo: isVideo) else {
            return false
        }
        return await streamLocalResource(resource, to: dest, progress: progress)
    }

    func copySavedGalleryPairedVideo(localIdentifier: String, dest: URL) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard case let .ready(asset, _, resources) = await verifiedSavedPhotoResource(localIdentifier: localIdentifier, isVideo: false) else {
            return false
        }
        guard let index = selectPairedVideoResource(
            types: resources.map(\.type),
            mediaType: asset.mediaType,
            mediaSubtypes: asset.mediaSubtypes
        ) else {
            return false
        }
        let paired = resources[index]
        guard await PhotoKitOriginalSource.isLocal(paired) == true, !Task.isCancelled else { return false }
        return await streamLocalResource(paired, to: dest, progress: { _ in })
    }

    static func normalizedFormatLabel(uniformTypeIdentifier: String?, fileName: String?) -> String? {
        if let uti = uniformTypeIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !uti.isEmpty,
           let ext = UTType(uti)?.preferredFilenameExtension,
           let normalized = ViewerPresentationProjection.normalizedFormatLabel(fromRawExtension: ext) {
            return normalized
        }
        if let fileName, !fileName.isEmpty {
            let ext = (fileName as NSString).pathExtension
            return ViewerPresentationProjection.normalizedFormatLabel(fromRawExtension: ext)
        }
        return nil
    }

    func originalMetadata(mediaId: String) -> (fileName: String?, formatLabel: String?) {
        if let folder = Self.parseFolderMediaId(mediaId) {
            guard let relPath = folders.relativePath(sourceId: folder.sourceId, opaqueId: folder.opaqueId) else {
                return (nil, nil)
            }
            let name = (relPath as NSString).lastPathComponent
            let resolvedName = name.isEmpty ? nil : name
            return (resolvedName, Self.normalizedFormatLabel(uniformTypeIdentifier: nil, fileName: resolvedName))
        }
        guard canReadPhotoLibrary else { return (nil, nil) }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [mediaId], options: nil).firstObject else {
            return (nil, nil)
        }
        let resources = PHAssetResource.assetResources(for: asset)
        let preferredType: PHAssetResourceType = asset.mediaType == .video ? .video : .photo
        let chosen = resources.first(where: { $0.type == preferredType && !$0.originalFilename.isEmpty })
            ?? resources.first(where: { !$0.originalFilename.isEmpty })
            ?? resources.first(where: { $0.type == preferredType })
            ?? resources.first
        let rawName = chosen?.originalFilename.trimmingCharacters(in: .whitespacesAndNewlines)
        let fileName = (rawName?.isEmpty == false) ? rawName : nil
        let formatLabel = Self.normalizedFormatLabel(
            uniformTypeIdentifier: chosen?.uniformTypeIdentifier,
            fileName: fileName
        )
        return (fileName, formatLabel)
    }

    // MARK: - 相册来源（PhotoKit，纯本机离线读取）

    /// 未决定（`.notDetermined`）与仅写入（`.addOnly`）时绝不触碰 PhotoKit，防止系统自动弹授权框或误判；拒绝/受限也直接放弃。
    private var canReadPhotoLibrary: Bool {
        localAccess.currentAccess().canReadPhotos
    }

    private func verifiedSavedPhotoResource(localIdentifier: String, isVideo: Bool) async -> SavedGalleryResourceState {
        guard canReadPhotoLibrary else { return .permissionBlocked }
        guard !localIdentifier.isEmpty,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject
        else { return .invalid }
        let resources = PHAssetResource.assetResources(for: asset)
        // 存回系统的照片若被用户裁剪/调色/涂改，会出现 adjustmentData 或 fullSize* 派生物 → 判失效触发自愈。
        let hasEdits = resources.contains {
            $0.type == .adjustmentData || $0.type == .fullSizePhoto || $0.type == .fullSizeVideo || $0.type == .fullSizePairedVideo
        }
        guard !hasEdits else { return .invalid }
        let wantedType: PHAssetResourceType = isVideo ? .video : .photo
        guard let resource = resources.first(where: { $0.type == wantedType }) else { return .invalid }
        guard await PhotoKitOriginalSource.isLocal(resource) == true else { return .offloaded }
        return .ready(asset, resource, resources)
    }

    /// 打开 `PHAsset` 并离线核对 `sourceVersion`（与 `OriginalContentReader` 同一版本规则，但禁止任何网络请求）。
    private func verifiedPhotoAsset(mediaId: String, expectedVersion: String) async -> (asset: PHAsset, resource: PHAssetResource)? {
        guard canReadPhotoLibrary else { return nil }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [mediaId], options: nil).firstObject else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        let types = resources.map(\.type)
        guard let index = selectOriginalResource(types: types, mediaType: asset.mediaType) else { return nil }
        let selected = resources[index]

        var digest: String?
        if selected.type == .fullSizePhoto || selected.type == .fullSizeVideo {
            guard let adjustment = resources.first(where: { $0.type == .adjustmentData }),
                  let data = await Self.readLocalData(of: adjustment) else {
                return nil
            }
            digest = Self.adjustmentDigestHex(of: data)
        }
        let modifiedMs = Int64((asset.modificationDate ?? asset.creationDate ?? .distantPast).timeIntervalSince1970 * 1000)
        let content = originalContent(types: types, mediaType: asset.mediaType, adjustmentDigest: digest, modifiedAtMs: modifiedMs)
        guard !content.degraded, content.version == expectedVersion else { return nil }
        return (asset, selected)
    }

    /// 与 `PPassMedia.adjustmentDigest` 完全一致：SHA-256 前 16 位小写 hex。
    static func adjustmentDigestHex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    private func photoThumb(mediaId: String, expectedVersion: String, maxPx: Int) async -> UIImage? {
        guard !Task.isCancelled, let (asset, selected) = await verifiedPhotoAsset(mediaId: mediaId, expectedVersion: expectedVersion) else {
            return nil
        }
        // 原图仅在 iCloud 时回退远端，避免把低清云端占位缩略图当成 1024 大图塞进缓存。
        guard await PhotoKitOriginalSource.isLocal(selected) == true, !Task.isCancelled else {
            return nil
        }
        return await requestLocalThumbnail(for: asset, maxPx: maxPx)
    }

    private func requestLocalThumbnail(for asset: PHAsset, maxPx: Int) async -> UIImage? {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        let size = CGSize(width: maxPx, height: maxPx)
        let box = ImageRequestBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
                let reqId = PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: .aspectFit, options: options) { image, info in
                    let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) == true
                    let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
                    let cancelled = (info?[PHImageCancelledKey] as? Bool) == true
                    let hasError = info?[PHImageErrorKey] != nil
                    let valid = (!inCloud && !degraded && !cancelled && !hasError) ? image : nil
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

    private func photoCopy(mediaId: String, expectedVersion: String, dest: URL,
                           progress: @escaping @Sendable (Double) -> Void) async -> Bool {
        guard !Task.isCancelled, let (_, resource) = await verifiedPhotoAsset(mediaId: mediaId, expectedVersion: expectedVersion) else {
            return false
        }
        return await streamLocalResource(resource, to: dest, progress: progress)
    }

    private func streamLocalResource(_ resource: PHAssetResource, to dest: URL,
                                     progress: @escaping @Sendable (Double) -> Void) async -> Bool {
        let fm = FileManager.default
        try? fm.removeItem(at: dest)
        guard fm.createFile(atPath: dest.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: dest) else {
            return false
        }
        let manager = PHAssetResourceManager.default()
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        options.progressHandler = { value in progress(min(max(value, 0), 1)) }
        let state = DataStreamBox()
        let ok: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let reqId = manager.requestData(for: resource, options: options, dataReceivedHandler: { chunk in
                    guard state.canWrite else { return }
                    do {
                        try handle.write(contentsOf: chunk)
                    } catch {
                        state.markFailed()
                        if let id = state.requestId { manager.cancelDataRequest(id) }
                    }
                }, completionHandler: { error in
                    try? handle.close()
                    let succeeded = !state.failed && !state.cancelled && error == nil
                    if state.finish() {
                        continuation.resume(returning: succeeded)
                    }
                })
                state.setRequestId(reqId)
            }
        } onCancel: {
            if let reqId = state.cancel() {
                manager.cancelDataRequest(reqId)
            }
        }
        try? handle.close()
        if ok, !Task.isCancelled {
            progress(1.0)
            return true
        }
        try? fm.removeItem(at: dest)
        return false
    }

    static func readLocalData(of resource: PHAssetResource) async -> Data? {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            let buf = LocalDataBuffer()
            PHAssetResourceManager.default().requestData(for: resource, options: options, dataReceivedHandler: { chunk in
                buf.append(chunk)
            }, completionHandler: { error in
                if buf.finish() {
                    continuation.resume(returning: error == nil ? buf.data : nil)
                }
            })
        }
    }

    // MARK: - 目录来源（`folder:<sourceId>:<opaque>`）

    static func parseFolderMediaId(_ mediaId: String) -> (sourceId: String, opaqueId: String)? {
        let prefix = "folder:"
        guard mediaId.hasPrefix(prefix) else { return nil }
        let rest = mediaId.dropFirst(prefix.count)
        guard let colon = rest.firstIndex(of: ":") else { return nil }
        let sourceId = String(rest[..<colon])
        let opaqueId = String(rest[rest.index(after: colon)...])
        guard !sourceId.isEmpty, !opaqueId.isEmpty else { return nil }
        return (sourceId, opaqueId)
    }

    private func withVerifiedFolderFile<T>(sourceId: String, opaqueId: String, expectedVersion: String,
                                           body: (URL, Int64) throws -> T?) async -> T? {
        guard !Task.isCancelled,
              let relPath = folders.relativePath(sourceId: sourceId, opaqueId: opaqueId),
              let record = folders.record(id: sourceId),
              record.status != FolderMediaSource.pendingScopeStatus,
              let root = try? FolderBookmarks.resolve(record, registry: folders, logger: logger) else {
            return nil
        }
        return try? await FolderBookmarks.withScope(root.url) { rootURL in
            let target = rootURL.appendingPathComponent(relPath)
            var coordError: NSError?
            var output: T?
            NSFileCoordinator().coordinate(readingItemAt: target, options: [], error: &coordError) { coordinatedURL in
                guard let (version, size) = Self.folderFileVersion(at: coordinatedURL),
                      version == expectedVersion else {
                    return
                }
                output = try? body(coordinatedURL, size)
            }
            guard coordError == nil else { return nil }
            return output
        }
    }

    private static func folderFileVersion(at url: URL) -> (version: String, sizeBytes: Int64)? {
        // `URL.resourceValues` 按实例缓存；`folderCopy` 先验再复核同一 URL，须先清空缓存再读磁盘属性
        var fresh = url
        fresh.removeAllCachedResourceValues()
        guard let values = try? fresh.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey, .totalFileAllocatedSizeKey
        ]) else {
            return nil
        }
        guard values.isSymbolicLink != true, values.isRegularFile == true else { return nil }
        if let head = try? FileHandle(forReadingFrom: url) {
            defer { try? head.close() }
            if let magic = try? head.read(upToCount: 8), magic.count == 8,
               String(decoding: magic, as: UTF8.self).hasPrefix("book") {
                return nil
            }
        }
        let modifiedMs = values.contentModificationDate.map { Int64($0.timeIntervalSince1970 * 1000) }
        let size = values.fileSize.map(Int64.init) ?? values.totalFileAllocatedSize.map(Int64.init)
        let version = FolderMediaSource.sourceVersion(modifiedAtMs: modifiedMs, sizeBytes: size)
        guard !version.isEmpty, let size else { return nil }
        return (version, size)
    }

    private func folderThumb(sourceId: String, opaqueId: String, expectedVersion: String,
                             isVideo: Bool, maxPx: Int) async -> UIImage? {
        await withVerifiedFolderFile(sourceId: sourceId, opaqueId: opaqueId, expectedVersion: expectedVersion) { url, _ in
            if isVideo {
                let asset = AVURLAsset(url: url)
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: maxPx, height: maxPx)
                let cgImage = try generator.copyCGImage(at: .zero, actualTime: nil)
                return UIImage(cgImage: cgImage)
            }
            let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, srcOpts) else { return nil }
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPx,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else { return nil }
            return UIImage(cgImage: cgImage)
        }
    }

    private func folderCopy(sourceId: String, opaqueId: String, expectedVersion: String,
                            dest: URL, progress: @escaping @Sendable (Double) -> Void) async -> Bool {
        let copied = await withVerifiedFolderFile(sourceId: sourceId, opaqueId: opaqueId, expectedVersion: expectedVersion) { url, expectedSize -> Bool? in
            let fm = FileManager.default
            try? fm.removeItem(at: dest)
            guard fm.createFile(atPath: dest.path, contents: nil) else { return nil }
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: dest)
            defer { try? output.close() }
            var written: Int64 = 0
            let total = Double(max(expectedSize, 1))
            while !Task.isCancelled {
                let chunk = try input.read(upToCount: 64 * 1024) ?? Data()
                if chunk.isEmpty { break }
                try output.write(contentsOf: chunk)
                written += Int64(chunk.count)
                progress(min(Double(written) / total, 1.0))
            }
            guard !Task.isCancelled, written == expectedSize,
                  let after = Self.folderFileVersion(at: url), after.version == expectedVersion else {
                return nil
            }
            try output.close()
            progress(1.0)
            return true
        }
        return copied == true
    }
}

// MARK: - 并发回调安全盒

private final class ImageRequestBox: @unchecked Sendable {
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

private final class DataStreamBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _requestId: PHAssetResourceDataRequestID?
    private var _failed = false
    private var _cancelled = false
    private var _finished = false

    var requestId: PHAssetResourceDataRequestID? { lock.withLock { _requestId } }
    var failed: Bool { lock.withLock { _failed } }
    var cancelled: Bool { lock.withLock { _cancelled } }
    var canWrite: Bool { lock.withLock { !_failed && !_cancelled && !_finished } }

    func setRequestId(_ id: PHAssetResourceDataRequestID) {
        let shouldCancel: Bool = lock.withLock {
            _requestId = id
            return (_cancelled || _failed) && !_finished
        }
        if shouldCancel { PHAssetResourceManager.default().cancelDataRequest(id) }
    }

    func markFailed() { lock.withLock { _failed = true } }

    func cancel() -> PHAssetResourceDataRequestID? {
        lock.withLock {
            _cancelled = true
            return _finished ? nil : _requestId
        }
    }

    func finish() -> Bool {
        lock.withLock {
            guard !_finished else { return false }
            _finished = true
            return true
        }
    }
}

private final class LocalDataBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var _data = Data()
    private var _finished = false

    func append(_ chunk: Data) { lock.withLock { _data.append(chunk) } }
    var data: Data { lock.withLock { _data } }

    func finish() -> Bool {
        lock.withLock {
            guard !_finished else { return false }
            _finished = true
            return true
        }
    }
}
