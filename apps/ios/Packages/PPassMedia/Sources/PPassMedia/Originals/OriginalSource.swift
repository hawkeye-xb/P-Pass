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
    /// 单次本机可用性探测的默认超时上限（1.5 秒，避免新拍/实况/iCloud 回调挂起导致卡死）。
    public static let defaultLocalityProbeTimeoutNs: UInt64 = 1_500_000_000

    /// 不走网络读一次以探测原图是否在本地（仅公开 API，不触发 iCloud 下载，带取消与单次超时兜底）。
    public func isLocal(_ resource: OriginalResourceInfo) async -> Bool? {
        guard !Task.isCancelled else { return nil }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [resource.assetId], options: nil).firstObject,
              let target = PHAssetResource.assetResources(for: asset).first(where: { r in
                  r.type == resource.resourceType && r.originalFilename == resource.originalFilename
              }) else { return nil }
        return await Self.isLocal(target)
    }

    /// 同上，直接给 `PHAssetResource`；具备 `withTaskCancellationHandler` 与单次超时上限，绝不永久挂起。
    public static func isLocal(
        _ resource: PHAssetResource,
        timeoutNs: UInt64 = defaultLocalityProbeTimeoutNs
    ) async -> Bool? {
        let manager = PHAssetResourceManager.default()
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        return await probeLocality(
            timeoutNs: timeoutNs,
            startRequest: { onData, onComplete in
                manager.requestData(
                    for: resource,
                    options: options,
                    dataReceivedHandler: { _ in onData() },
                    completionHandler: { error in onComplete(error) }
                )
            },
            cancelRequest: { reqId in
                manager.cancelDataRequest(reqId)
            }
        )
    }

    /// 可注入时钟与底层回调的本机可用性探测原语：
    /// - 收到首块数据立即返回 `true` 并取消底层请求；
    /// - 收到 `PHPhotosError.networkAccessRequired` 返回 `false`；
    /// - 任务取消或超出 `timeoutNs` 立即取消底层请求并返回 `nil`，迟到回调安全丢弃。
    public static func probeLocality(
        timeoutNs: UInt64 = defaultLocalityProbeTimeoutNs,
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        startRequest: @escaping @Sendable (
            _ onData: @escaping @Sendable () -> Void,
            _ onComplete: @escaping @Sendable (Error?) -> Void
        ) -> PHAssetResourceDataRequestID,
        cancelRequest: @escaping @Sendable (PHAssetResourceDataRequestID) -> Void
    ) async -> Bool? {
        guard !Task.isCancelled else { return nil }
        let state = LocalityProbeState(cancelRequest: cancelRequest)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool?, Never>) in
                guard state.attach(continuation: continuation) else {
                    return
                }
                let timeoutTask = Task {
                    do {
                        try await sleep(timeoutNs)
                        state.finish(result: nil, cancelUnderlying: true)
                    } catch {
                        // 被正常完成或外层取消时静默退出
                    }
                }
                state.setTimeoutTask(timeoutTask)

                let id = startRequest(
                    {
                        state.finish(result: true, cancelUnderlying: true)
                    },
                    { error in
                        if let nsError = error as NSError? {
                            let networkRequired = nsError.domain == PHPhotosErrorDomain
                                && nsError.code == PHPhotosError.networkAccessRequired.rawValue
                            state.finish(result: networkRequired ? false : nil, cancelUnderlying: false)
                        } else {
                            // 空文件且无错误：视为本机可读
                            state.finish(result: true, cancelUnderlying: false)
                        }
                    }
                )
                state.setRequestId(id)
            }
        } onCancel: {
            state.finish(result: nil, cancelUnderlying: true)
        }
    }
}

private final class LocalityProbeState: @unchecked Sendable {
    private let lock = NSLock()
    private let cancelRequest: @Sendable (PHAssetResourceDataRequestID) -> Void
    private var continuation: CheckedContinuation<Bool?, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var requestId: PHAssetResourceDataRequestID?
    private var finished = false
    private var pendingResult: Bool??
    private var cancelRequested = false
    private var cancelDispatched = false

    init(cancelRequest: @escaping @Sendable (PHAssetResourceDataRequestID) -> Void) {
        self.cancelRequest = cancelRequest
    }

    /// 绑定 continuation；若在此之前已被取消/完成则立刻恢复并返回 false，避免继续发起底层请求。
    func attach(continuation: CheckedContinuation<Bool?, Never>) -> Bool {
        lock.lock()
        if finished {
            let result = pendingResult ?? nil
            pendingResult = nil
            lock.unlock()
            continuation.resume(returning: result)
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func setTimeoutTask(_ task: Task<Void, Never>) {
        lock.lock()
        if finished {
            lock.unlock()
            task.cancel()
            return
        }
        timeoutTask = task
        lock.unlock()
    }

    func setRequestId(_ id: PHAssetResourceDataRequestID) {
        var toCancel: PHAssetResourceDataRequestID?
        lock.lock()
        requestId = id
        if cancelRequested && !cancelDispatched {
            cancelDispatched = true
            toCancel = id
        }
        lock.unlock()
        if let toCancel {
            cancelRequest(toCancel)
        }
    }

    func finish(result: Bool?, cancelUnderlying: Bool) {
        var cont: CheckedContinuation<Bool?, Never>?
        var timer: Task<Void, Never>?
        var toCancel: PHAssetResourceDataRequestID?

        lock.lock()
        if cancelUnderlying {
            cancelRequested = true
            if let id = requestId, !cancelDispatched {
                cancelDispatched = true
                toCancel = id
            }
        }
        if !finished {
            finished = true
            cont = continuation
            continuation = nil
            if cont == nil {
                pendingResult = .some(result)
            }
            timer = timeoutTask
            timeoutTask = nil
        }
        lock.unlock()

        timer?.cancel()
        if let toCancel {
            cancelRequest(toCancel)
        }
        if let cont {
            cont.resume(returning: result)
        }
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
