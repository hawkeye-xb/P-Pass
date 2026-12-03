import AVFoundation
import Foundation
import PPassCore
import PPassTransport

extension Notification.Name {
    /// 网络路径发生变化且仍可用（如 Wi-Fi ↔ 蜂窝切换或断网恢复）时由 `LiveBackend` 发出。
    static let ppassNetworkPathChanged = Notification.Name("com.ppass.ios.networkPathChanged")
}

/// #847 / #2265: 抽象单次远端 Range 流句柄（生产 = `#2270` Rust `PPassTransport.VideoRangeStream`；单测注入假流）。
protocol RemoteVideoRangeStreamHandle: AnyObject, Sendable {
    var totalSize: UInt64 { get }
    func readRange(offset: UInt64, length: UInt64) throws -> Data
    func cancelInFlight()
    func shutdown()
}

/// #847 / #2265: 打开远端 Range 流的工厂端口。
protocol RemoteVideoRangeStreamOpening: Sendable {
    func openStream(hash: String, declaredSize: Int64) async throws -> any RemoteVideoRangeStreamHandle
}

/// 对 `ControlPlane` 扩展 `#2270` Rust `open_video_range_stream` 入口（复用 `bound()`，不改动核心路径 `LiveTransport.swift`）。
extension ControlPlane {
    func openVideoRangeStream(
        ticket: String,
        scratch: URL,
        declaredSize: UInt64,
        stallMs: UInt64 = 0
    ) async throws -> PPassTransport.VideoRangeStream {
        try await Task.detached(priority: .userInitiated) { [self] in
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            return try bound().openVideoRangeStream(
                ticket: ticket,
                scratchDir: scratch.path,
                declaredSize: declaredSize,
                stallMs: stallMs
            )
        }.value
    }
}

/// `#2270` Rust `VideoRangeStream` 的 Swift 生产封装：跟踪在飞 `FetchCancel` 以支持立即抢占取消，
/// 并在 `shutdown()` 时幂等释放底层 QUIC 连接与临时 scratch store。
final class FfiVideoRangeStreamHandle: RemoteVideoRangeStreamHandle, @unchecked Sendable {
    let totalSize: UInt64
    private let stream: PPassTransport.VideoRangeStream
    private let lock = NSLock()
    private var activeCancel: FetchCancel?
    private var closed = false

    init(stream: PPassTransport.VideoRangeStream) {
        self.stream = stream
        self.totalSize = stream.totalSize()
    }

    func readRange(offset: UInt64, length: UInt64) throws -> Data {
        let cancel = FetchCancel()
        let alreadyClosed: Bool = lock.withLock {
            if closed { return true }
            activeCancel?.cancel()
            activeCancel = cancel
            return false
        }
        if alreadyClosed { throw CancellationError() }
        defer {
            lock.withLock {
                if activeCancel === cancel { activeCancel = nil }
            }
        }
        do {
            return try stream.readRange(offset: offset, len: length, cancel: cancel)
        } catch {
            if lock.withLock({ closed }) || Task.isCancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    func cancelInFlight() {
        let cancel: FetchCancel? = lock.withLock {
            let current = activeCancel
            activeCancel = nil
            return current
        }
        cancel?.cancel()
    }

    func shutdown() {
        let (shouldShutdown, cancel): (Bool, FetchCancel?) = lock.withLock {
            if closed { return (false, nil) }
            closed = true
            let current = activeCancel
            activeCancel = nil
            return (true, current)
        }
        cancel?.cancel()
        guard shouldShutdown else { return }
        let stream = self.stream
        Task.detached(priority: .utility) {
            stream.shutdown()
        }
    }

    deinit {
        shutdown()
    }
}

/// 生产 Range 流打开器：先通过 `asset.blob_ticket` 拿票据，再调 `#2270` Rust `CtrlClient.openVideoRangeStream`。
final class FfiVideoRangeStreamOpener: RemoteVideoRangeStreamOpening, @unchecked Sendable {
    private let clientProvider: @Sendable () -> ProtoClient?
    private let plane: ControlPlane
    private let scratchDir: URL
    private let stallMs: UInt64

    init(
        clientProvider: @escaping @Sendable () -> ProtoClient?,
        plane: ControlPlane,
        scratchDir: URL = FileManager.default.temporaryDirectory.appendingPathComponent(OriginalCachePaths.fetchScratchDirName, isDirectory: true),
        stallMs: UInt64 = 0
    ) {
        self.clientProvider = clientProvider
        self.plane = plane
        self.scratchDir = scratchDir
        self.stallMs = stallMs
    }

    func openStream(hash: String, declaredSize: Int64) async throws -> any RemoteVideoRangeStreamHandle {
        guard LiveTimeline.isContentHash(hash) else { throw LiveTimeline.Failure.invalidContentHash }
        guard declaredSize > 0 else { throw LiveTimeline.Failure.unknownSize }
        guard let client = clientProvider() else { throw LiveTimeline.Failure.notPaired }
        let ticket = try await client.call(Methods.assetBlobTicket, BlobTicketRequest(hash: hash), as: BlobTicketResponse.self).ticket
        try Task.checkCancellation()
        let stream = try await plane.openVideoRangeStream(
            ticket: ticket,
            scratch: scratchDir,
            declaredSize: UInt64(declaredSize),
            stallMs: stallMs
        )
        return FfiVideoRangeStreamHandle(stream: stream)
    }
}

/// 桶 3 分片命名约定（对齐 Android `IrohRangeDataSource.kt` 与 ADR 支柱二）：`<hash>_<06d>.seg`，每片 1 MiB（64 × 16 KiB）。
enum VideoSegmentCacheKey {
    static let defaultSegmentSize = 1024 * 1024
    static let maxSingleReadBytes = 4 * 1024 * 1024

    static func prefix(for hash: String) -> String {
        "\(hash)_"
    }

    static func key(for hash: String, segmentIndex: Int64) -> String {
        let suffix = String(format: "%06lld", segmentIndex)
        return "\(prefix(for: hash))\(suffix).seg"
    }

    /// 桶 2 动态照片短片段键名（决策 D1：归桶 2 `.large1440`，不抢桶 3）。
    static func motionClipKey(hash: String, offset: Int64, length: Int64, ext: String) -> String {
        "motion_\(hash)_\(offset)_\(length).\(ext)"
    }
}

/// #847: 接入 `ThreeBucketCache` 桶 3（`.videoSegments`）的随机 Range 读取器：
/// - 构造即调用 `protect(prefix:)` 保护活跃播放分片，`close()` 时幂等 `unprotect(prefix:)`；
/// - 命中桶 3 已落盘分片时 0 字节远端拉取（切后台 / 切网重建流可直接复用）；
/// - 未命中时通过 `#2270` Rust `VideoRangeStream.readRange` 拉取固定粒度分片，原子写入桶 3 并登记 `registerExternalWrite`。
final class BucketCachedVideoRangeReader: VideoByteRangeReading, @unchecked Sendable {
    let totalBytes: Int64
    let contentTypeUTI: String

    private let videoHash: String
    private let segmentPrefix: String
    private let segmentSize: Int
    private let cache: ThreeBucketCache
    private let handle: any RemoteVideoRangeStreamHandle
    private let logger: CoreLogger

    private let lock = NSLock()
    private var closed = false
    private var protectedActive = false

    init(
        videoHash: String,
        handle: any RemoteVideoRangeStreamHandle,
        cache: ThreeBucketCache,
        contentTypeUTI: String = "public.mpeg-4",
        segmentSize: Int = VideoSegmentCacheKey.defaultSegmentSize,
        logger: CoreLogger = NoopLogger()
    ) {
        self.videoHash = videoHash
        self.segmentPrefix = VideoSegmentCacheKey.prefix(for: videoHash)
        self.segmentSize = max(segmentSize, 16 * 1024)
        self.cache = cache
        self.handle = handle
        self.totalBytes = Int64(clamping: handle.totalSize)
        self.contentTypeUTI = contentTypeUTI
        self.logger = logger
        cache.protect(prefix: segmentPrefix)
        protectedActive = true
    }

    deinit {
        close()
    }

    func readRange(offset: Int64, length: Int) async throws -> Data {
        guard offset >= 0, length > 0 else { return Data() }
        guard offset < totalBytes else { return Data() }
        if lock.withLock({ closed }) { throw CancellationError() }

        let clampedLength = Int(min(Int64(length), totalBytes - offset))
        var out = Data()
        out.reserveCapacity(clampedLength)

        var cursor = offset
        var remaining = clampedLength
        let segSize64 = Int64(segmentSize)

        while remaining > 0 {
            try Task.checkCancellation()
            if lock.withLock({ closed }) { throw CancellationError() }

            let segIndex = cursor / segSize64
            let segStart = segIndex * segSize64
            let expectedSegLen = Int(min(segSize64, totalBytes - segStart))
            let segBytes = try await loadSegment(index: segIndex, start: segStart, expectedLength: expectedSegLen)

            let inSegOffset = Int(cursor - segStart)
            let available = segBytes.count - inSegOffset
            if available <= 0 { break }
            let take = min(remaining, available)
            out.append(segBytes[inSegOffset..<(inSegOffset + take)])
            cursor += Int64(take)
            remaining -= take
        }
        return out
    }

    func cancel() {
        handle.cancelInFlight()
    }

    func close() {
        let shouldRelease: Bool = lock.withLock {
            if closed { return false }
            closed = true
            let wasProtected = protectedActive
            protectedActive = false
            return wasProtected
        }
        handle.cancelInFlight()
        handle.shutdown()
        if shouldRelease {
            cache.unprotect(prefix: segmentPrefix)
        }
    }

    private func loadSegment(index: Int64, start: Int64, expectedLength: Int) async throws -> Data {
        let segKey = VideoSegmentCacheKey.key(for: videoHash, segmentIndex: index)
        if let diskURL = cache.existingFileURL(bucket: .videoSegments, key: segKey),
           let diskData = try? Data(contentsOf: diskURL),
           diskData.count == expectedLength {
            return diskData
        }

        let handle = self.handle
        let fetched: Data = try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                try Self.readExact(from: handle, offset: UInt64(start), length: expectedLength)
            }.value
        } onCancel: {
            handle.cancelInFlight()
        }
        try Task.checkCancellation()
        if lock.withLock({ closed }) { throw CancellationError() }

        writeSegmentAtomically(key: segKey, data: fetched)
        return fetched
    }

    private func writeSegmentAtomically(key: String, data: Data) {
        guard let dest = cache.fileURLForExternalWrite(bucket: .videoSegments, key: key) else { return }
        let dir = dest.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".tmp-\(UUID().uuidString)")
        let fm = FileManager.default
        do {
            try data.write(to: tmp, options: .atomic)
            if fm.fileExists(atPath: dest.path) {
                try? fm.removeItem(at: dest)
            }
            try fm.moveItem(at: tmp, to: dest)
            _ = cache.registerExternalWrite(bucket: .videoSegments, key: key)
        } catch {
            try? fm.removeItem(at: tmp)
            logger.log("video-range: bucket 3 segment write skipped (\(error))")
        }
    }

    static func readExact(from handle: any RemoteVideoRangeStreamHandle, offset: UInt64, length: Int) throws -> Data {
        var result = Data()
        result.reserveCapacity(length)
        var cursor = offset
        var remaining = length
        while remaining > 0 {
            try Task.checkCancellation()
            let step = min(remaining, VideoSegmentCacheKey.maxSingleReadBytes)
            let chunk = try handle.readRange(offset: cursor, length: UInt64(step))
            if chunk.isEmpty {
                throw NSError(
                    domain: NSURLErrorDomain,
                    code: NSURLErrorNetworkConnectionLost,
                    userInfo: [NSLocalizedDescriptionKey: "unexpected EOF reading range at \(cursor)"]
                )
            }
            let take = min(chunk.count, remaining)
            result.append(chunk.prefix(take))
            cursor += UInt64(take)
            remaining -= take
        }
        return result
    }

    static func sniffContentTypeUTI(header: Data) -> String {
        let b = [UInt8](header)
        if b.count >= 12, Array(b[4..<8]) == Array("ftyp".utf8) {
            let brand = String(decoding: b[8..<12], as: UTF8.self)
            if brand == "qt  " {
                return "com.apple.quicktime-movie"
            }
        }
        return "public.mpeg-4"
    }
}

/// #847 / #2265: iOS 生产 `VideoRangeLoopbackProviding` 实现（替换 `NoopVideoRangeLoopbackProvider`）。
final class LiveVideoRangeLoopbackProvider: VideoRangeLoopbackProviding, @unchecked Sendable {
    private let opener: any RemoteVideoRangeStreamOpening
    private let cache: ThreeBucketCache
    private let segmentSize: Int
    private let logger: CoreLogger

    init(
        opener: any RemoteVideoRangeStreamOpening,
        cache: ThreeBucketCache,
        segmentSize: Int = VideoSegmentCacheKey.defaultSegmentSize,
        logger: CoreLogger = NoopLogger()
    ) {
        self.opener = opener
        self.cache = cache
        self.segmentSize = segmentSize
        self.logger = logger
    }

    func openSession(target: VideoRangeStreamTarget) async throws -> (any VideoRangeStreamSession)? {
        switch target {
        case let .video(hash, totalBytes):
            guard LiveTimeline.isContentHash(hash), totalBytes > 0 else { return nil }
            let handle = try await opener.openStream(hash: hash, declaredSize: totalBytes)
            do {
                try Task.checkCancellation()
                let uti = await sniffUTI(hash: hash, handle: handle)
                try Task.checkCancellation()
                let reader = BucketCachedVideoRangeReader(
                    videoHash: hash,
                    handle: handle,
                    cache: cache,
                    contentTypeUTI: uti,
                    segmentSize: segmentSize,
                    logger: logger
                )
                return ByteRangeLoopbackSession(reader: reader)
            } catch {
                handle.shutdown()
                throw error
            }

        case let .motionClip(hash, offset, length, _):
            guard LiveTimeline.isContentHash(hash), offset >= 0, length > 0 else { return nil }
            for ext in ["mp4", "mov"] {
                let key = VideoSegmentCacheKey.motionClipKey(hash: hash, offset: offset, length: length, ext: ext)
                if let url = cache.existingFileURL(bucket: .large1440, key: key),
                   let data = try? Data(contentsOf: url),
                   Int64(data.count) == length {
                    let reader = InMemoryByteRangeReader(data: data, contentTypeUTI: BucketCachedVideoRangeReader.sniffContentTypeUTI(header: data))
                    return ByteRangeLoopbackSession(reader: reader)
                }
            }
            let declaredSize = offset + length
            let data = try await fetchRangeBytes(hash: hash, declaredSize: declaredSize, offset: offset, length: length)
            let uti = BucketCachedVideoRangeReader.sniffContentTypeUTI(header: data)
            let ext = uti == "com.apple.quicktime-movie" ? "mov" : "mp4"
            let key = VideoSegmentCacheKey.motionClipKey(hash: hash, offset: offset, length: length, ext: ext)
            _ = cache.write(bucket: .large1440, key: key, data: data)
            let reader = InMemoryByteRangeReader(data: data, contentTypeUTI: uti)
            return ByteRangeLoopbackSession(reader: reader)
        }
    }

    /// #2265（决策 D1）：按 `[offset, offset + length)` 经 `#2270` Rust Range FFI 仅拉取动图片段字节，不触发整份原图下载。
    func fetchRangeBytes(hash: String, declaredSize: Int64, offset: Int64, length: Int64) async throws -> Data {
        guard LiveTimeline.isContentHash(hash) else { throw LiveTimeline.Failure.invalidContentHash }
        guard offset >= 0, length > 0, declaredSize >= offset + length else {
            throw LiveTimeline.Failure.placeholder
        }
        let handle = try await opener.openStream(hash: hash, declaredSize: declaredSize)
        defer { handle.shutdown() }
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                try BucketCachedVideoRangeReader.readExact(from: handle, offset: UInt64(offset), length: Int(length))
            }.value
        } onCancel: {
            handle.cancelInFlight()
        }
    }

    private func sniffUTI(hash: String, handle: any RemoteVideoRangeStreamHandle) async -> String {
        let seg0Key = VideoSegmentCacheKey.key(for: hash, segmentIndex: 0)
        if let url = cache.existingFileURL(bucket: .videoSegments, key: seg0Key),
           let fh = try? FileHandle(forReadingFrom: url),
           let head = try? fh.read(upToCount: 16) {
            try? fh.close()
            return BucketCachedVideoRangeReader.sniffContentTypeUTI(header: head)
        }
        let peekLen = min(UInt64(16), handle.totalSize)
        guard peekLen >= 12 else { return "public.mpeg-4" }
        let head: Data? = await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                try? handle.readRange(offset: 0, length: peekLen)
            }.value
        } onCancel: {
            handle.cancelInFlight()
        }
        if let head {
            return BucketCachedVideoRangeReader.sniffContentTypeUTI(header: head)
        }
        return "public.mpeg-4"
    }
}

private final class InMemoryByteRangeReader: VideoByteRangeReading, @unchecked Sendable {
    let totalBytes: Int64
    let contentTypeUTI: String
    private let data: Data

    init(data: Data, contentTypeUTI: String) {
        self.data = data
        self.totalBytes = Int64(data.count)
        self.contentTypeUTI = contentTypeUTI
    }

    func readRange(offset: Int64, length: Int) async throws -> Data {
        guard offset >= 0, offset < totalBytes, length > 0 else { return Data() }
        let start = Int(offset)
        let end = min(start + length, data.count)
        return data.subdata(in: start..<end)
    }

    func cancel() {}
    func close() {}
}
