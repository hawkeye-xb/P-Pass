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

struct LocalOriginal: Equatable, Sendable {
    let mediaId: String
    let sourceVersion: String
}

struct LocalSourceIndex: Sendable {
    static let empty = LocalSourceIndex(byHash: [:])

    private let byHash: [String: LocalOriginal]

    var hasEntries: Bool { !byHash.isEmpty }

    func find(_ hash: String) -> LocalOriginal? {
        byHash[hash.lowercased()]
    }

    /// 同一指纹对应多条 mediaId 时按 UTF-8 字节序取最大以保证确定性；读取前仍须核对版本，不符则回退远端。
    static func of(_ orders: [Order]) -> LocalSourceIndex {
        var out: [String: LocalOriginal] = [:]
        for order in orders {
            accumulate(&out, order)
        }
        return out.isEmpty ? .empty : LocalSourceIndex(byHash: out)
    }

    static func read(from store: OrderStore) -> LocalSourceIndex {
        do {
            let cursor = try store.currentOrders().cursor()
            var out: [String: LocalOriginal] = [:]
            while let order = try cursor.next() {
                accumulate(&out, order)
            }
            return out.isEmpty ? .empty : LocalSourceIndex(byHash: out)
        } catch {
            return .empty
        }
    }

    private static func accumulate(_ out: inout [String: LocalOriginal], _ order: Order) {
        guard order.state == .confirmed, !order.sourceMissing, !order.sourceVersion.isEmpty else { return }
        guard let rawHash = order.contentHash?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHash.isEmpty else { return }
        let key = rawHash.lowercased()
        if let seen = out[key], !MediaOrder.precedes(seen.mediaId, order.mediaId) {
            return
        }
        out[key] = LocalOriginal(mediaId: order.mediaId, sourceVersion: order.sourceVersion)
    }
}

let localIndexEmptyRetryMs: Int64 = 5_000
let localIndexRefreshMs: Int64 = 60_000

func localIndexReloadDue(nowMs: Int64, loadedAtMs: Int64?, hasEntries: Bool) -> Bool {
    guard let loadedAtMs else { return true }
    // 时钟回拨时直接判到期，避免窗口差值恒负导致索引卡死不再刷新
    if nowMs < loadedAtMs { return true }
    let window = hasEntries ? localIndexRefreshMs : localIndexEmptyRetryMs
    return nowMs - loadedAtMs >= window
}

protocol LocalOriginalReading: Sendable {
    func thumb(mediaId: String, sourceVersion: String, isVideo: Bool, maxPx: Int) async -> UIImage?
    func copy(mediaId: String, sourceVersion: String, isVideo: Bool, dest: URL, progress: @escaping @Sendable (Double) -> Void) async -> Bool
    func copyPairedVideo(mediaId: String, sourceVersion: String, dest: URL) async -> Bool
}

extension LocalOriginalReading {
    func copyPairedVideo(mediaId: String, sourceVersion: String, dest: URL) async -> Bool { false }
}

final class LocalFirstOriginals: @unchecked Sendable {
    private let reader: LocalOriginalReading
    private let loadIndex: @Sendable () -> LocalSourceIndex
    private let clock: @Sendable () -> Int64
    private let lock = NSLock()
    private var index: LocalSourceIndex = .empty
    private var loadedAtMs: Int64?

    init(reader: LocalOriginalReading,
         loadIndex: @escaping @Sendable () -> LocalSourceIndex,
         clock: @escaping @Sendable () -> Int64 = { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }) {
        self.reader = reader
        self.loadIndex = loadIndex
        self.clock = clock
    }

    func currentIndex() -> LocalSourceIndex {
        lock.lock()
        defer { lock.unlock() }
        let now = clock()
        if localIndexReloadDue(nowMs: now, loadedAtMs: loadedAtMs, hasEntries: index.hasEntries) {
            index = loadIndex()
            loadedAtMs = now
        }
        return index
    }

    /// 断开配对或换电脑时清空内存快照，避免沿用旧账映射。
    func invalidate() {
        lock.lock()
        index = .empty
        loadedAtMs = nil
        lock.unlock()
    }

    func thumb(hash: String, isVideo: Bool, maxPx: Int) async -> UIImage? {
        guard let hit = currentIndex().find(hash) else { return nil }
        return await reader.thumb(mediaId: hit.mediaId, sourceVersion: hit.sourceVersion, isVideo: isVideo, maxPx: maxPx)
    }

    func copy(hash: String, isVideo: Bool, dest: URL, progress: @escaping @Sendable (Double) -> Void) async -> Bool {
        guard let hit = currentIndex().find(hash) else { return false }
        return await reader.copy(mediaId: hit.mediaId, sourceVersion: hit.sourceVersion, isVideo: isVideo, dest: dest, progress: progress)
    }

    func copyPairedVideo(hash: String, dest: URL) async -> Bool {
        guard let hit = currentIndex().find(hash) else { return false }
        return await reader.copyPairedVideo(mediaId: hit.mediaId, sourceVersion: hit.sourceVersion, dest: dest)
    }
}

/// iOS 真实现：支持 PhotoKit `PHAsset`（`isNetworkAccessAllowed = false`，绝不触发 iCloud 下载或权限弹窗）
/// 与已授权目录源 `folder:<sourceId>:<opaque>`（根书签安全作用域 + 文件协调读取）。
final class IOSOriginalReader: LocalOriginalReading, @unchecked Sendable {
    private let folders: FolderRegistry
    private let logger: CoreLogger
    private let auth: PhotoAuthorizationProviding

    init(folders: FolderRegistry, logger: CoreLogger, auth: PhotoAuthorizationProviding = PhotoKitAuthorization()) {
        self.folders = folders
        self.logger = logger
        self.auth = auth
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

    // MARK: - 相册来源（PhotoKit，纯本机离线读取）

    /// 未决定（`.notDetermined`）时绝不触碰 PhotoKit，防止系统自动弹授权框；拒绝/受限也直接放弃。
    private var canReadPhotoLibrary: Bool {
        switch auth.currentLevel() {
        case .full, .limited: return true
        case .notDetermined, .denied, .restricted: return false
        }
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

    private static func readLocalData(of resource: PHAssetResource) async -> Data? {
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
