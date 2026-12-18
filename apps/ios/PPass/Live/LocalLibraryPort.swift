import Foundation
import Photos
import PPassCore
import PPassMedia
import UIKit

/// 系统相册访问权限细分（严格区分 `.addOnly` 与 `.full`/`.limited`/`.notDetermined`）。
/// `.notDetermined` 下严禁触发任何 PhotoKit 查询，防止抢弹系统权限框；`.addOnly`/`.denied`/`.restricted` 仅跳过 `L1` 本机读取。
enum LocalPhotoLibraryAccess: String, Equatable, Sendable {
    case full
    case limited
    case addOnly
    case denied
    case restricted
    case notDetermined

    var canReadPhotos: Bool {
        switch self {
        case .full, .limited: return true
        case .addOnly, .denied, .restricted, .notDetermined: return false
        }
    }
}

protocol LocalPhotoAccessProviding: Sendable {
    func currentAccess() -> LocalPhotoLibraryAccess
}

struct PhotoKitLocalAccessProvider: LocalPhotoAccessProviding {
    func currentAccess() -> LocalPhotoLibraryAccess {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized:
            return .full
        case .limited:
            return .limited
        case .restricted:
            return .restricted
        case .notDetermined:
            let addOnly = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            if addOnly == .authorized || addOnly == .limited {
                return .addOnly
            }
            return .notDetermined
        case .denied:
            let addOnly = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            if addOnly == .authorized || addOnly == .limited {
                return .addOnly
            }
            return .denied
        @unknown default:
            return .denied
        }
    }
}

struct PhotoAuthorizationBridge: LocalPhotoAccessProviding {
    private let inner: PhotoAuthorizationProviding

    init(_ inner: PhotoAuthorizationProviding) {
        self.inner = inner
    }

    func currentAccess() -> LocalPhotoLibraryAccess {
        switch inner.currentLevel() {
        case .full: return .full
        case .limited: return .limited
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        }
    }
}

/// `L1` 命中的本机原图条目来源（备份账本或存回系统相册账本）。
enum LocalLibraryEntry: Equatable, Sendable {
    case backedUp(mediaId: String, sourceVersion: String, orderId: Int64?)
    case savedToGallery(localIdentifier: String)

    var isSystemPhotosAsset: Bool {
        switch self {
        case .savedToGallery:
            return true
        case let .backedUp(mediaId, _, _):
            return LocalFirstOriginals.parseFolderMediaId(mediaId) == nil
        }
    }
}

enum LocalVerifyResult: Equatable, Sendable {
    case ready
    case offloadedToICloud
    case invalidOrEdited
    case permissionBlocked
}

enum LocalAssetLiveness: Equatable, Sendable {
    case localReady(LocalLibraryEntry)
    case permissionBlocked
    case offloadedToICloud
    case invalidOrEdited
    case notIndexed
}

struct LocalLibraryUnbindResult: Equatable, Sendable {
    let removedFromSavedStore: Int
    let markedOrdersMissing: Int
    let invalidatedHashes: Set<String>
}

/// 第 1 层 `L1` 本机图库端口抽象：
/// 合并只读聚合 `OrderStore` 与 `SavedToGalleryStore`，以事件驱动刷新取代 60 秒轮询，
/// 并提供读时惰性验活、自愈剔除与 M3 释放空间批量解绑入口。
protocol LocalLibraryPort: AnyObject, Sendable {
    func currentPhotoAccess() -> LocalPhotoLibraryAccess
    var canReadBackFromGallery: Bool { get }
    func hasIndexedEntry(hash: String) -> Bool
    func hasSystemGalleryEntry(hash: String) -> Bool
    func verifyLocalAsset(hash: String, isVideo: Bool) async -> LocalAssetLiveness
    func exportOriginal(
        hash: String,
        isVideo: Bool,
        expectedBytes: Int64?,
        to dest: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async -> Bool
    func exportPairedVideo(hash: String, to dest: URL) async -> Bool
    func thumbnail(hash: String, isVideo: Bool, maxPx: Int) async -> UIImage?
    func recordSavedToGallery(hash: String, localIdentifier: String) throws
    func recordOrderConfirmed(hash: String, mediaId: String, sourceVersion: String, orderId: Int64?, archivedAtMs: Int64?)
    @discardableResult
    func unbindDeletedAssets(hashes: Set<String>, markOrdersSourceMissing: Bool) throws -> LocalLibraryUnbindResult
    func invalidate(hashes: Set<String>) throws
    func invalidateDeletedAssets(_ deleted: [(hash: String, localIdentifier: String)]) throws
    func notifyLibraryChanged()
    func invalidateAll()
    @discardableResult
    func observeChanges(_ handler: @escaping @Sendable (Set<String>) -> Void) -> UUID
    func removeObserver(_ token: UUID)
}

extension LocalLibraryPort {
    var canReadBackFromGallery: Bool {
        currentPhotoAccess().canReadPhotos
    }

    func recordOrderConfirmed(hash: String, mediaId: String, sourceVersion: String, orderId: Int64?) {
        recordOrderConfirmed(
            hash: hash,
            mediaId: mediaId,
            sourceVersion: sourceVersion,
            orderId: orderId,
            archivedAtMs: nil
        )
    }

    func invalidateDeletedAssets(_ deleted: [(hash: String, localIdentifier: String)]) throws {
        let hashes = Set(deleted.map { $0.hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        try invalidate(hashes: hashes)
    }
}
