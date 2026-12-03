import Foundation
import Photos
import UniformTypeIdentifiers

/// 一张照片的原图资源（`PHAssetResource` 的值类型投影）。
public struct OriginalResourceInfo: Equatable, Sendable {
    public let assetId: String
    /// 资源自带的原始文件名（如 IMG_0001.HEIC）。
    public let originalFilename: String
    public let uniformTypeIdentifier: String
    public let resourceType: PHAssetResourceType

    public init(assetId: String, originalFilename: String, uniformTypeIdentifier: String, resourceType: PHAssetResourceType) {
        self.assetId = assetId
        self.originalFilename = originalFilename
        self.uniformTypeIdentifier = uniformTypeIdentifier
        self.resourceType = resourceType
    }

    /// 由 UTI 推出 MIME（给 PPassCore `MediaDetails.mimeType`）；推不出时为 application/octet-stream。
    public var mimeType: String {
        UTType(uniformTypeIdentifier)?.preferredMIMEType ?? "application/octet-stream"
    }
}

/// 选要备份的资源（用户相册里看到的原图）：编辑过取 `.fullSizePhoto`/`.fullSizeVideo`，未编辑取 `.photo`/`.video`；
/// 实况只取静态图（不取配对视频），RAW+JPEG 取 JPEG（不取 `.alternatePhoto`）。找不到返回 nil。
public func selectOriginalResource(types: [PHAssetResourceType], mediaType: PHAssetMediaType) -> Int? {
    let edited: PHAssetResourceType
    let unedited: PHAssetResourceType
    switch mediaType {
    case .image: (edited, unedited) = (.fullSizePhoto, .photo)
    case .video: (edited, unedited) = (.fullSizeVideo, .video)
    default: return nil
    }
    return types.firstIndex(of: edited) ?? types.firstIndex(of: unedited)
}

/// 从实况照片（`.photoLive`）中选择配对视频资源：仅当资产仍为图片且包含 `.photoLive` 子类型时有效；
/// 编辑过且仍为实况的优先取 `.fullSizePairedVideo`，未编辑取 `.pairedVideo`。
/// 资产已被编辑成普通静图（不含 `.photoLive`）或找不到配对视频时返回 nil。
public func selectPairedVideoResource(
    types: [PHAssetResourceType],
    mediaType: PHAssetMediaType,
    mediaSubtypes: PHAssetMediaSubtype
) -> Int? {
    guard mediaType == .image, mediaSubtypes.contains(.photoLive) else { return nil }
    return types.firstIndex(of: .fullSizePairedVideo) ?? types.firstIndex(of: .pairedVideo)
}

/// 解析实况照片配对视频（`.fullSizePairedVideo` / `.pairedVideo`）的结果。
public enum PairedVideoResolution: Equatable, Sendable {
    case resource(OriginalResourceInfo)
    /// 资产仍在相册中，但已无可用的配对视频资源（例如被编辑成普通静图）。
    case noPairedVideo
}

/// 原图字节的来源。生产实现是 ``PhotoKitOriginalSource``，单测用 fake。
public protocol OriginalResourceSource: Sendable {
    /// 找到这张照片的原图资源。照片已不存在时抛 ``OriginalFetchFailure/sourceMissing``；
    /// 照片还在、但找不到原图资源时抛 ``OriginalFetchFailure/unavailable(reason:)``。
    func resolveOriginal(assetId: String) throws -> OriginalResourceInfo

    /// 找到实况照片的配对视频资源；照片已不存在时抛 ``OriginalFetchFailure/sourceMissing``，
    /// 照片仍在但已无 `.pairedVideo`（例如已编辑成普通静图）时返回 ``PairedVideoResolution/noPairedVideo``。
    func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution

    /// 流式读出资源的字节，逐块交给 `chunk`。允许走网络（iCloud）。
    /// `chunk` 抛错时必须停止读取，并把这个错误原样抛出。Task 被取消时必须尽快停止（PhotoKit 实现会调 `cancelDataRequest`）。
    func streamData(
        of resource: OriginalResourceInfo,
        progress: @escaping @Sendable (Double) -> Void,
        chunk: @escaping (Data) throws -> Void
    ) async throws

    /// 这份资源此刻在不在本机（不下载）。true = 本机可读；false = 要从 iCloud 下载；nil = 判断不了。
    func isLocal(_ resource: OriginalResourceInfo) async -> Bool?
}

public extension OriginalResourceSource {
    func isLocal(_ resource: OriginalResourceInfo) async -> Bool? { nil }
    func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution { .noPairedVideo }
}

/// ``OriginalResourceSource`` 的 PhotoKit 实现：`PHAssetResourceManager.requestData`（`isNetworkAccessAllowed = true`）。
/// 按块回调边下边写边计数，内存占用与文件大小无关且可在写盘失败时中途取消（仅在受 Wi-Fi/电量约束的备份轮内调用）。
public struct PhotoKitOriginalSource: OriginalResourceSource {
    public init() {}

    /// 构造带 `isNetworkAccessAllowed = true` 的资源读取选项（原图与配对 MOV 共用，确保 iCloud 优化存储也能拉取真文件）。
    public static func makeResourceRequestOptions(
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) -> PHAssetResourceRequestOptions {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        options.progressHandler = { value in progress(value) }
        return options
    }

    public func resolveOriginal(assetId: String) throws -> OriginalResourceInfo {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil).firstObject else {
            throw OriginalFetchFailure.sourceMissing
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let index = selectOriginalResource(types: resources.map { r in r.type }, mediaType: asset.mediaType) else {
            let types = resources.map { r in String(r.type.rawValue) }.joined(separator: ",")
            throw OriginalFetchFailure.unavailable(reason: "no original resource (mediaType=\(asset.mediaType.rawValue), resourceTypes=[\(types)])")
        }
        let r = resources[index]
        return OriginalResourceInfo(assetId: assetId, originalFilename: r.originalFilename, uniformTypeIdentifier: r.uniformTypeIdentifier, resourceType: r.type)
    }

    public func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil).firstObject else {
            throw OriginalFetchFailure.sourceMissing
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let index = selectPairedVideoResource(
            types: resources.map { r in r.type },
            mediaType: asset.mediaType,
            mediaSubtypes: asset.mediaSubtypes
        ) else {
            return .noPairedVideo
        }
        let r = resources[index]
        return .resource(OriginalResourceInfo(assetId: assetId, originalFilename: r.originalFilename, uniformTypeIdentifier: r.uniformTypeIdentifier, resourceType: r.type))
    }

    public func streamData(
        of resource: OriginalResourceInfo,
        progress: @escaping @Sendable (Double) -> Void,
        chunk: @escaping (Data) throws -> Void
    ) async throws {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [resource.assetId], options: nil).firstObject else {
            throw OriginalFetchFailure.sourceMissing
        }
        guard let target = PHAssetResource.assetResources(for: asset).first(where: { r in
            r.type == resource.resourceType && r.originalFilename == resource.originalFilename
        }) else {
            throw OriginalFetchFailure.sourceMissing
        }
        let manager = PHAssetResourceManager.default()
        let options = Self.makeResourceRequestOptions(progress: progress)
        let request = RequestBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let id = manager.requestData(for: target, options: options, dataReceivedHandler: { data in
                    guard request.chunkError == nil else { return }
                    do {
                        try chunk(data)
                    } catch {
                        request.chunkError = error
                        if let id = request.id { manager.cancelDataRequest(id) }
                    }
                }, completionHandler: { error in
                    if let failure = request.chunkError ?? error {
                        continuation.resume(throwing: failure)
                    } else {
                        continuation.resume()
                    }
                })
                request.id = id
                // 回调可能在拿到请求号之前就来了：那时没法取消，这里补一次。
                if request.cancelled || request.chunkError != nil { manager.cancelDataRequest(id) }
            }
        } onCancel: {
            request.cancelled = true
            if let id = request.id { manager.cancelDataRequest(id) }
        }
    }
}

extension PhotoKitOriginalSource {
    /// 不走网络读一次以探测原图是否在本地（仅公开 API，不触发 iCloud 下载）。
    public func isLocal(_ resource: OriginalResourceInfo) async -> Bool? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [resource.assetId], options: nil).firstObject,
              let target = PHAssetResource.assetResources(for: asset).first(where: { r in
                  r.type == resource.resourceType && r.originalFilename == resource.originalFilename
              }) else { return nil }
        return await Self.isLocal(target)
    }

    /// 同上，直接给 `PHAssetResource`。
    public static func isLocal(_ resource: PHAssetResource) async -> Bool? {
        let manager = PHAssetResourceManager.default()
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        let state = LocalityProbeState()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool?, Never>) in
            let id = manager.requestData(for: resource, options: options, dataReceivedHandler: { _ in
                if state.markGotData(), let id = state.id { manager.cancelDataRequest(id) }
            }, completionHandler: { error in
                if state.gotData { continuation.resume(returning: true); return }
                guard let error = error as NSError? else { continuation.resume(returning: true); return } // 空文件
                let networkRequired = error.domain == PHPhotosErrorDomain && error.code == PHPhotosError.networkAccessRequired.rawValue
                continuation.resume(returning: networkRequired ? false : nil)
            })
            state.id = id
            if state.gotData { manager.cancelDataRequest(id) }
        }
    }
}

private final class LocalityProbeState: @unchecked Sendable {
    private let lock = NSLock()
    private var _id: PHAssetResourceDataRequestID?
    private var _gotData = false

    var id: PHAssetResourceDataRequestID? {
        get { lock.lock(); defer { lock.unlock() }; return _id }
        set { lock.lock(); _id = newValue; lock.unlock() }
    }
    var gotData: Bool { lock.lock(); defer { lock.unlock() }; return _gotData }

    /// 第一次收到数据时返回 true（只取消一次）。
    func markGotData() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !_gotData else { return false }
        _gotData = true
        return true
    }
}

/// requestData 的请求号与中途错误，跨回调线程共享。
private final class RequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _id: PHAssetResourceDataRequestID?
    private var _chunkError: Error?
    private var _cancelled = false

    var id: PHAssetResourceDataRequestID? {
        get { lock.lock(); defer { lock.unlock() }; return _id }
        set { lock.lock(); _id = newValue; lock.unlock() }
    }
    var chunkError: Error? {
        get { lock.lock(); defer { lock.unlock() }; return _chunkError }
        set { lock.lock(); _chunkError = newValue; lock.unlock() }
    }
    var cancelled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _cancelled }
        set { lock.lock(); _cancelled = newValue; lock.unlock() }
    }
}
