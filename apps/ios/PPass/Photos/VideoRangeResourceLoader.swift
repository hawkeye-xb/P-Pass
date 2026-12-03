import AVFoundation
import Foundation

/// #847: 播放错误分类（解码不支持 / 断流网络错误 / 主动取消 / 未知）。
enum VideoPlaybackErrorKind: Equatable, Sendable {
    case unsupportedCodec
    case network
    case cancelled
    case unknown
}

enum VideoPlaybackErrorClassifier {
    private static let avUnsupportedCodecCodes: Set<Int> = [
        AVError.fileFormatNotRecognized.rawValue,
        AVError.decoderNotFound.rawValue,
        AVError.undecodableMediaData.rawValue,
        AVError.decodeFailed.rawValue,
        AVError.formatUnsupported.rawValue,
        AVError.incompatibleAsset.rawValue,
        AVError.fileFailedToParse.rawValue,
    ]

    /// CoreMedia / VideoToolbox / AudioToolbox 常见不支持编码或无法解码 OSStatus。
    private static let osStatusUnsupportedCodecCodes: Set<Int> = [
        -12902, // kVTParameterErr
        -12905, // kVTPropertyNotSupportedErr
        -12909, // kVTFormatDescriptionChangeNotSupportedErr
        -12910, // kVTVideoDecoderNotAvailableNowErr / unsupported
        -12911, // kVTVideoDecoderMalfunctionErr
        -12912, // kVTVideoDecoderBadDataErr
        -12915, // kVTDecoderNeedsMoreData / unsupported profile
        -12780, -12782, -12783, -12784, -12785, // CoreMedia format/sample errors
        1718449215, // 'fmt?' kAudioFormatUnsupportedDataFormatError
    ]

    private static let urlNetworkCodes: Set<Int> = [
        NSURLErrorTimedOut,
        NSURLErrorCannotFindHost,
        NSURLErrorCannotConnectToHost,
        NSURLErrorNetworkConnectionLost,
        NSURLErrorDNSLookupFailed,
        NSURLErrorNotConnectedToInternet,
        NSURLErrorResourceUnavailable,
        NSURLErrorInternationalRoamingOff,
        NSURLErrorCallIsActive,
        NSURLErrorDataNotAllowed,
        NSURLErrorCannotLoadFromNetwork,
    ]

    private static let posixNetworkCodes: Set<Int> = [
        Int(ECONNREFUSED),
        Int(ECONNRESET),
        Int(ETIMEDOUT),
        Int(ENETDOWN),
        Int(ENETUNREACH),
        Int(EHOSTUNREACH),
        Int(EPIPE),
        Int(ENOTCONN),
    ]

    private static let avNetworkCodes: Set<Int> = [
        AVError.serverIncorrectlyConfigured.rawValue,
        AVError.contentIsUnavailable.rawValue,
        AVError.mediaServicesWereReset.rawValue,
    ]

    static func classify(_ error: Error?) -> VideoPlaybackErrorKind {
        guard let error else { return .unknown }
        if error is CancellationError { return .cancelled }

        var queue: [NSError] = [error as NSError]
        var visited = Set<ObjectIdentifier>()

        while !queue.isEmpty {
            let current = queue.removeFirst()
            let oid = ObjectIdentifier(current)
            guard visited.insert(oid).inserted else { continue }

            if current.domain == NSURLErrorDomain && current.code == NSURLErrorCancelled {
                return .cancelled
            }
            if current.domain == AVFoundationErrorDomain && current.code == AVError.operationCancelled.rawValue {
                return .cancelled
            }
            if current.domain == AVFoundationErrorDomain && avUnsupportedCodecCodes.contains(current.code) {
                return .unsupportedCodec
            }
            if current.domain == NSOSStatusErrorDomain && osStatusUnsupportedCodecCodes.contains(current.code) {
                return .unsupportedCodec
            }
            if current.domain == NSURLErrorDomain && urlNetworkCodes.contains(current.code) {
                return .network
            }
            if current.domain == NSPOSIXErrorDomain && posixNetworkCodes.contains(current.code) {
                return .network
            }
            if current.domain == AVFoundationErrorDomain && avNetworkCodes.contains(current.code) {
                return .network
            }

            if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
                queue.append(underlying)
            }
            if let multiple = current.userInfo["NSMultipleUnderlyingErrorsKey"] as? [NSError] {
                queue.append(contentsOf: multiple)
            }
        }
        return .unknown
    }
}

/// #847: 纯 Swift 字节范围读取端口，配合 `ByteRangeLoopbackSession` 接入 `AVURLAsset` / `AVPlayer`。
protocol VideoByteRangeReading: AnyObject, Sendable {
    var totalBytes: Int64 { get }
    var contentTypeUTI: String { get }
    func readRange(offset: Int64, length: Int) async throws -> Data
    func cancel()
    func close()
}

/// 将 `VideoByteRangeReading` 适配成 `AVAssetResourceLoaderDelegate` 流式会话：
/// 支持拖拽 seek 时的按需分片拉取，并在 `didCancel`、切图或关闭时立即取消在飞读取任务。
final class ByteRangeLoopbackSession: NSObject, VideoRangeStreamSession, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let chunkSize = 256 * 1024

    let playbackURL: URL
    var resourceLoaderDelegate: (any AVAssetResourceLoaderDelegate)? { self }

    private let reader: any VideoByteRangeReading
    private let lock = NSLock()
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var closed = false

    init(reader: any VideoByteRangeReading, id: String = UUID().uuidString) {
        self.reader = reader
        self.playbackURL = URL(string: "ppass-range://stream/\(id)")!
        super.init()
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        let isClosed = lock.withLock { closed }
        guard !isClosed else {
            loadingRequest.finishLoading(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
            return true
        }

        if let info = loadingRequest.contentInformationRequest {
            info.contentType = reader.contentTypeUTI
            info.contentLength = reader.totalBytes
            info.isByteRangeAccessSupported = true
        }

        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }

        let key = ObjectIdentifier(loadingRequest)
        let reader = self.reader
        let task = Task { [weak self] in
            defer { self?.removeTask(for: key) }
            do {
                let startOffset = dataRequest.currentOffset
                let totalAvailable = max(reader.totalBytes - startOffset, 0)
                let requested = dataRequest.requestsAllDataToEndOfResource
                    ? totalAvailable
                    : min(Int64(dataRequest.requestedLength), totalAvailable)
                var remaining = requested
                var offset = startOffset

                while remaining > 0 {
                    try Task.checkCancellation()
                    let step = Int(min(Int64(Self.chunkSize), remaining))
                    let chunk = try await reader.readRange(offset: offset, length: step)
                    try Task.checkCancellation()
                    if chunk.isEmpty { break }
                    dataRequest.respond(with: chunk)
                    let got = Int64(chunk.count)
                    offset += got
                    remaining -= got
                    if got < Int64(step) { break }
                }
                try Task.checkCancellation()
                if !loadingRequest.isFinished, !loadingRequest.isCancelled {
                    loadingRequest.finishLoading()
                }
            } catch is CancellationError {
                if !loadingRequest.isFinished, !loadingRequest.isCancelled {
                    loadingRequest.finishLoading(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
                }
            } catch {
                if !loadingRequest.isFinished, !loadingRequest.isCancelled {
                    loadingRequest.finishLoading(with: error)
                }
            }
        }
        let shouldCancel = lock.withLock { () -> Bool in
            if closed { return true }
            tasks[key] = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let key = ObjectIdentifier(loadingRequest)
        let (task, remainingEmpty): (Task<Void, Never>?, Bool) = lock.withLock {
            let removed = tasks.removeValue(forKey: key)
            return (removed, tasks.isEmpty)
        }
        task?.cancel()
        // 仅当会话内不再有其他并发加载请求时才广播 reader.cancel()，避免取消单条请求时误杀同会话其余并发分片读取。
        if remainingEmpty {
            reader.cancel()
        }
    }

    func cancelInFlight() {
        let active: [Task<Void, Never>] = lock.withLock {
            let list = Array(tasks.values)
            tasks.removeAll()
            return list
        }
        for task in active { task.cancel() }
        reader.cancel()
    }

    func close() {
        let active: [Task<Void, Never>] = lock.withLock {
            closed = true
            let list = Array(tasks.values)
            tasks.removeAll()
            return list
        }
        for task in active { task.cancel() }
        reader.cancel()
        reader.close()
    }

    private func removeTask(for key: ObjectIdentifier) {
        lock.withLock { _ = tasks.removeValue(forKey: key) }
    }
}
