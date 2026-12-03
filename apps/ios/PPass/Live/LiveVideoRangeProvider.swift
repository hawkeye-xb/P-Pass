import AVFoundation
import Foundation
import PPassCore
import PPassTransport

extension Notification.Name {
    /// 网络路径发生变化且仍可用（如 Wi-Fi ↔ 蜂窝切换或断网恢复）时由 `LiveBackend` 发出。
    static let ppassNetworkPathChanged = Notification.Name("com.ppass.ios.networkPathChanged")
}

/// 单次范围读取的可取消令牌：在进入 `Task.detached` 之前预创建并传给 `onCancel`，
/// 消除 `withTaskCancellationHandler` 与 FFI `FetchCancel` 注册之间的竞态窗口；
/// 同时也使同会话内多条并发分片读取拥有各自独立取消句柄，互不抢占。
final class RangeReadToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var onCancelHandler: (@Sendable () -> Void)?

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            if cancelled { return nil }
            cancelled = true
            let current = onCancelHandler
            onCancelHandler = nil
            return current
        }
        handler?()
    }

    /// 绑定底层取消回调（如 FFI `FetchCancel.cancel`）；若此时令牌已取消则立即同步触发并返回 `false`。
    @discardableResult
    func bind(_ handler: @escaping @Sendable () -> Void) -> Bool {
        let alreadyCancelled: Bool = lock.withLock {
            if cancelled { return true }
            onCancelHandler = handler
            return false
        }
        if alreadyCancelled {
            handler()
            return false
        }
        return true
    }

    func unbind() {
        lock.withLock { onCancelHandler = nil }
    }
}

/// #847 / #2265: 抽象单次远端 Range 流句柄（生产 = `#2270` Rust `PPassTransport.VideoRangeStream`；单测注入假流）。
protocol RemoteVideoRangeStreamHandle: AnyObject, Sendable {
    var totalSize: UInt64 { get }
    func readRange(offset: UInt64, length: UInt64) throws -> Data
    func readRange(offset: UInt64, length: UInt64, token: RangeReadToken) throws -> Data
    func readRangeAsync(offset: UInt64, length: UInt64, token: RangeReadToken) async throws -> Data
    func cancelInFlight()
    func shutdown()
}

extension RemoteVideoRangeStreamHandle {
    func readRange(offset: UInt64, length: UInt64, token: RangeReadToken) throws -> Data {
        if token.isCancelled { throw CancellationError() }
        return try readRange(offset: offset, length: length)
    }

    func readRangeAsync(offset: UInt64, length: UInt64, token: RangeReadToken) async throws -> Data {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await Task.detached(priority: .userInitiated) {
                try self.readRange(offset: offset, length: length, token: token)
            }.value
        } onCancel: {
            token.cancel()
        }
    }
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

/// 抽象底层 FFI `VideoRangeStream`（生产 = `PPassTransport.VideoRangeStream`；
/// 单测可注入忠实复刻 Rust 抢占式 `read_range` 语义的替身直接验证 `FfiVideoRangeStreamHandle` FIFO 串行调度）。
protocol RawVideoRangeStream: AnyObject, Sendable {
    func totalSize() -> UInt64
    func readRange(offset: UInt64, len: UInt64, token: RangeReadToken) throws -> Data
    func shutdown()
}

private final class LiveRawVideoRangeStream: RawVideoRangeStream, @unchecked Sendable {
    private let stream: PPassTransport.VideoRangeStream

    init(stream: PPassTransport.VideoRangeStream) {
        self.stream = stream
    }

    func totalSize() -> UInt64 {
        stream.totalSize()
    }

    func readRange(offset: UInt64, len: UInt64, token: RangeReadToken) throws -> Data {
        let cancel = FetchCancel()
        defer { token.unbind() }
        guard token.bind({ cancel.cancel() }) else {
            throw CancellationError()
        }
        return try stream.readRange(offset: offset, len: len, cancel: cancel)
    }

    func shutdown() {
        stream.shutdown()
    }
}

/// `#2270` Rust `VideoRangeStream` 的 Swift 生产封装：
/// - Rust `VideoRangeStream::read_range` 对重叠调用采用抢占式取消；因此本句柄对底层 FFI 读取按 FIFO 严格串行化
///   （保证底层原始并发度严格 `<= 1`），防止同会话内并发未缓存分片读取互相抢占导致播放中断；
/// - 异步等待路径使用 `CheckedContinuation` 挂起（零 Swift 协作线程池占用），仅当轮到队首时把单次阻塞 FFI 读取
///   派发到专用 GCD 工作队列执行；保持严格单向锁序 `handle.lock -> token.lock`；
/// - 每条请求持有独立 `RangeReadToken`：取消排队中请求仅立即中止该排队请求，绝不误杀正在执行的读取；
///   取消正在执行的请求仅取消当次 FFI 读取（Rust 侧流保持健康可继续服务后续排队读取）；
/// - `cancelInFlight()`（seek / 切后台 / 停止）与 `shutdown()` 统一取消当前与排队中的所有读取并幂等释放底层连接。
final class FfiVideoRangeStreamHandle: RemoteVideoRangeStreamHandle, @unchecked Sendable {
    private final class AsyncWaiter: @unchecked Sendable {
        let token: RangeReadToken
        var continuation: CheckedContinuation<Bool, Never>?
        var isRunning = false
        var removed = false

        init(token: RangeReadToken) {
            self.token = token
        }
    }

    let totalSize: UInt64
    private let rawStream: any RawVideoRangeStream
    private let onEnqueued: (@Sendable () -> Void)?
    private let ioQueue = DispatchQueue(label: "com.ppass.ios.video-range-ffi", qos: .userInitiated)
    private let lock = NSLock()
    private var runningWaiter: AsyncWaiter?
    private var waitQueue: [AsyncWaiter] = []
    private var closed = false

    convenience init(stream: PPassTransport.VideoRangeStream) {
        self.init(rawStream: LiveRawVideoRangeStream(stream: stream))
    }

    init(rawStream: any RawVideoRangeStream, onEnqueued: (@Sendable () -> Void)? = nil) {
        self.rawStream = rawStream
        self.onEnqueued = onEnqueued
        self.totalSize = rawStream.totalSize()
    }

    func readRange(offset: UInt64, length: UInt64) throws -> Data {
        try readRange(offset: offset, length: length, token: RangeReadToken())
    }

    func readRange(offset: UInt64, length: UInt64, token: RangeReadToken) throws -> Data {
        if token.isCancelled || lock.withLock({ closed }) || Task.isCancelled {
            throw CancellationError()
        }
        return try ioQueue.sync {
            if token.isCancelled || lock.withLock({ closed }) {
                throw CancellationError()
            }
            do {
                return try rawStream.readRange(offset: offset, len: length, token: token)
            } catch {
                if token.isCancelled || lock.withLock({ closed }) {
                    throw CancellationError()
                }
                throw error
            }
        }
    }

    func readRangeAsync(offset: UInt64, length: UInt64, token: RangeReadToken) async throws -> Data {
        try await withTaskCancellationHandler {
            let waiter = AsyncWaiter(token: token)
            let enteredRunning: Bool? = lock.withLock {
                if closed || token.isCancelled || Task.isCancelled { return nil }
                if runningWaiter == nil {
                    waiter.isRunning = true
                    runningWaiter = waiter
                    return true
                }
                waitQueue.append(waiter)
                return false
            }
            guard let startedImmediately = enteredRunning else {
                throw CancellationError()
            }

            if !startedImmediately {
                let bound = token.bind { [weak self] in
                    guard let self else { return }
                    let contToResume: CheckedContinuation<Bool, Never>? = self.lock.withLock {
                        guard !waiter.isRunning, !waiter.removed else { return nil }
                        waiter.removed = true
                        self.waitQueue.removeAll { $0 === waiter }
                        let cont = waiter.continuation
                        waiter.continuation = nil
                        return cont
                    }
                    contToResume?.resume(returning: false)
                }
                if !bound {
                    let needsAdvance: Bool = lock.withLock {
                        if waiter.isRunning { return true }
                        if !waiter.removed {
                            waiter.removed = true
                            waitQueue.removeAll { $0 === waiter }
                        }
                        return false
                    }
                    if needsAdvance {
                        advanceQueue(finishing: waiter)
                    }
                    throw CancellationError()
                }

                let promoted: Bool = await withCheckedContinuation { cont in
                    let immediateResult: Bool? = lock.withLock {
                        if waiter.isRunning { return true }
                        if waiter.removed || closed || token.isCancelled {
                            waiter.removed = true
                            waitQueue.removeAll { $0 === waiter }
                            return false
                        }
                        waiter.continuation = cont
                        return nil
                    }
                    if let immediateResult {
                        cont.resume(returning: immediateResult)
                    } else {
                        onEnqueued?()
                    }
                }
                token.unbind()
                guard promoted else {
                    throw CancellationError()
                }
            }

            defer { advanceQueue(finishing: waiter) }
            if token.isCancelled || lock.withLock({ closed }) || Task.isCancelled {
                throw CancellationError()
            }

            return try await withCheckedThrowingContinuation { cont in
                ioQueue.async { [weak self, rawStream] in
                    guard let self else {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    if token.isCancelled || self.lock.withLock({ self.closed }) {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        let data = try rawStream.readRange(offset: offset, len: length, token: token)
                        cont.resume(returning: data)
                    } catch {
                        if token.isCancelled || self.lock.withLock({ self.closed }) {
                            cont.resume(throwing: CancellationError())
                        } else {
                            cont.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            token.cancel()
        }
    }

    private func advanceQueue(finishing waiter: AsyncWaiter) {
        let (promoted, cancelledContinuations): (CheckedContinuation<Bool, Never>?, [CheckedContinuation<Bool, Never>]) = lock.withLock {
            guard runningWaiter === waiter else { return (nil, []) }
            waiter.isRunning = false
            var cancelled: [CheckedContinuation<Bool, Never>] = []
            while !waitQueue.isEmpty {
                let candidate = waitQueue.removeFirst()
                if candidate.removed || closed || candidate.token.isCancelled {
                    candidate.removed = true
                    if let c = candidate.continuation {
                        candidate.continuation = nil
                        cancelled.append(c)
                    }
                    continue
                }
                candidate.isRunning = true
                runningWaiter = candidate
                let c = candidate.continuation
                candidate.continuation = nil
                return (c, cancelled)
            }
            runningWaiter = nil
            return (nil, cancelled)
        }
        for c in cancelledContinuations {
            c.resume(returning: false)
        }
        promoted?.resume(returning: true)
    }

    func cancelInFlight() {
        let (tokens, cancelledContinuations): ([RangeReadToken], [CheckedContinuation<Bool, Never>]) = lock.withLock {
            var allTokens: [RangeReadToken] = []
            var allConts: [CheckedContinuation<Bool, Never>] = []
            if let runningWaiter { allTokens.append(runningWaiter.token) }
            for waiter in waitQueue {
                allTokens.append(waiter.token)
                waiter.removed = true
                if let c = waiter.continuation {
                    waiter.continuation = nil
                    allConts.append(c)
                }
            }
            waitQueue.removeAll()
            return (allTokens, allConts)
        }
        for c in cancelledContinuations {
            c.resume(returning: false)
        }
        for token in tokens {
            token.cancel()
        }
    }

    func shutdown() {
        let (shouldShutdown, tokens, cancelledContinuations): (Bool, [RangeReadToken], [CheckedContinuation<Bool, Never>]) = lock.withLock {
            if closed { return (false, [], []) }
            closed = true
            var allTokens: [RangeReadToken] = []
            var allConts: [CheckedContinuation<Bool, Never>] = []
            if let runningWaiter { allTokens.append(runningWaiter.token) }
            for waiter in waitQueue {
                allTokens.append(waiter.token)
                waiter.removed = true
                if let c = waiter.continuation {
                    waiter.continuation = nil
                    allConts.append(c)
                }
            }
            waitQueue.removeAll()
            return (true, allTokens, allConts)
        }
        for c in cancelledContinuations {
            c.resume(returning: false)
        }
        for token in tokens {
            token.cancel()
        }
        guard shouldShutdown else { return }
        let rawStream = self.rawStream
        ioQueue.async {
            rawStream.shutdown()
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
/// - 仅对有界滑动窗口内的活跃分片键调用 `protect(prefix:)`（默认上限 64 MiB 且不超过桶 3 配额的一半），
///   超出窗口的旧分片立即解除保护交由桶 3 LRU 回收，避免播放 >450 MiB 视频时永久锁满桶 3 或写爆磁盘；
/// - 命中桶 3 已落盘分片时 0 字节远端拉取（切后台 / 切网重建流可直接复用）；
/// - 未命中时通过 `#2270` Rust `VideoRangeStream.readRange` 拉取固定粒度分片，并预注册 `RangeReadToken` 消除取消竞态窗口。
final class BucketCachedVideoRangeReader: VideoByteRangeReading, @unchecked Sendable {
    static let defaultMaxProtectedBytes: Int64 = 64 * 1024 * 1024

    let totalBytes: Int64
    let contentTypeUTI: String

    private let videoHash: String
    private let segmentSize: Int
    private let maxProtectedSegments: Int
    private let cache: ThreeBucketCache
    private let handle: any RemoteVideoRangeStreamHandle
    private let logger: CoreLogger

    private let lock = NSLock()
    private var closed = false
    /// 有界滑动保护窗口（按最近访问升序排列，队尾最新、队头最旧），确保单视频永不锁死整桶 3。
    private var protectedSegmentKeys: [String] = []

    init(
        videoHash: String,
        handle: any RemoteVideoRangeStreamHandle,
        cache: ThreeBucketCache,
        contentTypeUTI: String = "public.mpeg-4",
        segmentSize: Int = VideoSegmentCacheKey.defaultSegmentSize,
        maxProtectedBytes: Int64? = nil,
        logger: CoreLogger = NoopLogger()
    ) {
        self.videoHash = videoHash
        let effectiveSegmentSize = max(segmentSize, 16 * 1024)
        self.segmentSize = effectiveSegmentSize
        let bucketHalf = max(Int64(effectiveSegmentSize), cache.quota.limit(for: .videoSegments) / 2)
        let requestedCap = maxProtectedBytes ?? Self.defaultMaxProtectedBytes
        let effectiveCap = max(Int64(effectiveSegmentSize), min(requestedCap, bucketHalf))
        self.maxProtectedSegments = max(1, Int(effectiveCap / Int64(effectiveSegmentSize)))
        self.cache = cache
        self.handle = handle
        self.totalBytes = Int64(clamping: handle.totalSize)
        self.contentTypeUTI = contentTypeUTI
        self.logger = logger
        // 起播/切流恢复时默认保护分片 0（头信息 / moov 所在分片），避免切流过渡期出现无保护窗口。
        protectSegmentKey(VideoSegmentCacheKey.key(for: videoHash, segmentIndex: 0))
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
        // 统一单向锁序（reader.lock -> cache.lock；ThreeBucketCache 内部无回调重入 reader），
        // 杜绝 protect/unprotect 与 close 交错导致桶 3 保护计数永久泄漏。
        let didClose: Bool = lock.withLock {
            if closed { return false }
            closed = true
            let current = protectedSegmentKeys
            protectedSegmentKeys.removeAll()
            for key in current {
                cache.unprotect(prefix: key)
            }
            return true
        }
        guard didClose else { return }
        handle.cancelInFlight()
        handle.shutdown()
    }

    private func protectSegmentKey(_ segKey: String) {
        lock.withLock {
            if closed { return }
            if let existing = protectedSegmentKeys.firstIndex(of: segKey) {
                protectedSegmentKeys.remove(at: existing)
                protectedSegmentKeys.append(segKey)
                return
            }
            protectedSegmentKeys.append(segKey)
            cache.protect(prefix: segKey)
            while protectedSegmentKeys.count > maxProtectedSegments {
                let evicted = protectedSegmentKeys.removeFirst()
                cache.unprotect(prefix: evicted)
            }
        }
    }

    private func loadSegment(index: Int64, start: Int64, expectedLength: Int) async throws -> Data {
        let segKey = VideoSegmentCacheKey.key(for: videoHash, segmentIndex: index)
        protectSegmentKey(segKey)

        if let diskURL = cache.existingFileURL(bucket: .videoSegments, key: segKey),
           let diskData = try? Data(contentsOf: diskURL),
           diskData.count == expectedLength {
            return diskData
        }

        let handle = self.handle
        let token = RangeReadToken()
        let fetched: Data = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await Self.readExactAsync(from: handle, offset: UInt64(start), length: expectedLength, token: token)
        } onCancel: {
            token.cancel()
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
                _ = try fm.replaceItemAt(dest, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: dest)
            }
            _ = cache.registerExternalWrite(bucket: .videoSegments, key: key)
        } catch {
            try? fm.removeItem(at: tmp)
            logger.log("video-range: bucket 3 segment write skipped (\(error))")
        }
    }

    static func readExactAsync(
        from handle: any RemoteVideoRangeStreamHandle,
        offset: UInt64,
        length: Int,
        token: RangeReadToken = RangeReadToken()
    ) async throws -> Data {
        var result = Data()
        result.reserveCapacity(length)
        var cursor = offset
        var remaining = length
        while remaining > 0 {
            if token.isCancelled || Task.isCancelled { throw CancellationError() }
            let step = min(remaining, VideoSegmentCacheKey.maxSingleReadBytes)
            let chunk = try await handle.readRangeAsync(offset: cursor, length: UInt64(step), token: token)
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

    static func readExact(
        from handle: any RemoteVideoRangeStreamHandle,
        offset: UInt64,
        length: Int,
        token: RangeReadToken = RangeReadToken()
    ) throws -> Data {
        var result = Data()
        result.reserveCapacity(length)
        var cursor = offset
        var remaining = length
        while remaining > 0 {
            if token.isCancelled || Task.isCancelled { throw CancellationError() }
            let step = min(remaining, VideoSegmentCacheKey.maxSingleReadBytes)
            let chunk = try handle.readRange(offset: cursor, length: UInt64(step), token: token)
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
    private let maxProtectedBytes: Int64?
    private let logger: CoreLogger

    init(
        opener: any RemoteVideoRangeStreamOpening,
        cache: ThreeBucketCache,
        segmentSize: Int = VideoSegmentCacheKey.defaultSegmentSize,
        maxProtectedBytes: Int64? = nil,
        logger: CoreLogger = NoopLogger()
    ) {
        self.opener = opener
        self.cache = cache
        self.segmentSize = segmentSize
        self.maxProtectedBytes = maxProtectedBytes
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
                    maxProtectedBytes: maxProtectedBytes,
                    logger: logger
                )
                return ByteRangeLoopbackSession(reader: reader)
            } catch {
                handle.shutdown()
                throw error
            }

        case let .motionClip(hash, offset, length, totalBytes, _):
            guard LiveTimeline.isContentHash(hash),
                  LiveTimeline.isValidByteRange(offset: offset, length: length, totalSize: totalBytes),
                  length <= Int64(Int.max)
            else { return nil }
            for ext in ["mp4", "mov"] {
                let key = VideoSegmentCacheKey.motionClipKey(hash: hash, offset: offset, length: length, ext: ext)
                if let url = cache.existingFileURL(bucket: .large1440, key: key),
                   let data = try? Data(contentsOf: url),
                   Int64(data.count) == length {
                    let reader = InMemoryByteRangeReader(data: data, contentTypeUTI: BucketCachedVideoRangeReader.sniffContentTypeUTI(header: data))
                    return ByteRangeLoopbackSession(reader: reader)
                }
            }
            // 使用宿主原文件真实总大小（totalBytes）而非 offset + length，兼容 MP4 后含尾随元数据字节的 Android 动态照片。
            let data = try await fetchRangeBytes(hash: hash, declaredSize: totalBytes, offset: offset, length: length)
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
        guard LiveTimeline.isValidByteRange(offset: offset, length: length, totalSize: declaredSize),
              let exactLen = Int(exactly: length)
        else {
            throw LiveTimeline.Failure.placeholder
        }
        let handle = try await opener.openStream(hash: hash, declaredSize: declaredSize)
        defer { handle.shutdown() }
        try Task.checkCancellation()
        let token = RangeReadToken()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await BucketCachedVideoRangeReader.readExactAsync(
                from: handle,
                offset: UInt64(offset),
                length: exactLen,
                token: token
            )
        } onCancel: {
            token.cancel()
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
        let token = RangeReadToken()
        let head: Data? = await withTaskCancellationHandler {
            if Task.isCancelled { return nil }
            return try? await handle.readRangeAsync(offset: 0, length: peekLen, token: token)
        } onCancel: {
            token.cancel()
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
