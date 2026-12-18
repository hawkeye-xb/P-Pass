import Foundation
import PPassCore
import UIKit

/// 时间线（接入三桶有界磁盘缓存 + 离线元数据索引；src_device 为空只出现在「全部」里）。
final class LiveTimeline: TimelineSource, @unchecked Sendable {
    private let client: () -> ProtoClient?
    private let myNodeId: () -> String?
    private let fetchBlob: (String, URL, @escaping @Sendable (UInt64) -> Void) async throws -> String
    private let fetchRange: ((_ hash: String, _ declaredSize: Int64, _ offset: Int64, _ length: Int64) async throws -> Data)?
    private let cache = NSCache<NSString, UIImage>()
    /// 代次隔离：`clearMemoryCache()` 递增代次，读取途中返回的结果不再塞回已清空的缓存。
    private let cacheLock = NSLock()
    private var cacheGeneration: UInt64 = 0
    private let logger: CoreLogger
    private let freeBytes: () -> Int64?
    private let localOriginals: LocalFirstOriginals?
    private let diskCache: ThreeBucketCache?
    private let offlineIndex: OfflineMetadataIndex?
    private let verifyFileHash: @Sendable (URL) throws -> String

    init(client: @escaping () -> ProtoClient?, myNodeId: @escaping () -> String?,
         fetchBlob: @escaping (String, URL, @escaping @Sendable (UInt64) -> Void) async throws -> String,
         logger: CoreLogger, freeBytes: @escaping () -> Int64? = LiveTimeline.systemFreeBytes,
         localOriginals: LocalFirstOriginals? = nil,
         diskCache: ThreeBucketCache? = nil,
         offlineIndex: OfflineMetadataIndex? = nil,
         verifyFileHash: @escaping @Sendable (URL) throws -> String = { try FfiHasher().blake3Hex(ofFileAt: $0) },
         fetchRange: ((_ hash: String, _ declaredSize: Int64, _ offset: Int64, _ length: Int64) async throws -> Data)? = nil) {
        self.client = client
        self.myNodeId = myNodeId
        self.fetchBlob = fetchBlob
        self.fetchRange = fetchRange
        self.logger = logger
        self.freeBytes = freeBytes
        self.localOriginals = localOriginals
        self.diskCache = diskCache
        self.offlineIndex = offlineIndex
        self.verifyFileHash = verifyFileHash
    }

    /// 仅记录方法、结果类别与耗时，不记录哈希、文件名或照片内容。
    private func logged<T>(_ head: String, _ ok: (T) -> String, _ body: () async throws -> T) async throws -> T {
        let start = ContinuousClock.now
        func ms() -> Int64 { let d = ContinuousClock.now - start; return d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000 }
        do {
            let value = try await body()
            let detail = ok(value)
            logger.log("\(head) ok\(detail.isEmpty ? "" : " " + detail) in \(ms())ms")
            return value
        } catch {
            logger.log("\(head) failed (\(Self.category(error))) in \(ms())ms")
            throw error
        }
    }

    static func category(_ error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let failure = error as? Failure { return "\(failure)" }
        if let rejection = error as? DesktopThumb.Rejection { return "rejected: \(rejection)" }
        return String(describing: type(of: error))
    }

    enum Failure: Error, CustomStringConvertible {
        case notPaired, placeholder, originalUnsupported, hashMismatch, invalidContentHash
        case unknownSize
        case noRoom(needed: Int64, free: Int64)
        case exceedsDeclaredSize(declared: Int64, got: Int64)
        case sizeMismatch(declared: Int64, got: Int64)
        var description: String {
            switch self {
            case .notPaired: return "not paired"
            case .placeholder: return "thumbnail not ready"
            case .originalUnsupported: return "original download is not available on iOS yet"
            case .hashMismatch: return "fetched content does not match its BLAKE3 id"
            case .invalidContentHash: return "content id is not a 64-hex BLAKE3 hash"
            case .unknownSize: return "video size unknown"
            case let .noRoom(needed, free): return "not enough free storage: needs \(needed) bytes, \(free) free"
            case let .exceedsDeclaredSize(declared, got): return "more data than declared: \(got) > \(declared) bytes; fetch stopped"
            case let .sizeMismatch(declared, got): return "fetched size \(got) does not match declared \(declared) bytes"
            }
        }
    }

    func cachedOfflineItems() -> [TimelineItem] {
        guard let offlineIndex else { return [] }
        let me = myNodeId()
        do {
            let records = try offlineIndex.listAssets(limit: 500, offset: 0)
            return records.map { r in
                TimelineItem(
                    id: r.hash,
                    takenAt: Date(timeIntervalSince1970: Double(r.takenAt)),
                    isVideo: r.mediaType == "video" || r.mediaType.hasPrefix("video/"),
                    width: r.width > 0 ? r.width : nil,
                    height: r.height > 0 ? r.height : nil,
                    bytes: r.bytes > 0 ? r.bytes : nil,
                    isMine: (r.srcDevice?.isEmpty == false) ? (r.srcDevice == me) : nil,
                    durationMs: r.durationMs,
                    thumbhash: r.thumbhash,
                    srcDevice: r.srcDevice,
                    mediaType: r.mediaType
                )
            }
        } catch {
            logger.log("offline-index: read failed: \(error)")
            return []
        }
    }

    func cachedOfflineAlbums() -> [OfflineAlbumSnapshot] {
        guard let offlineIndex else { return [] }
        do {
            return try offlineIndex.listAlbums()
        } catch {
            logger.log("offline-index: read albums failed: \(error)")
            return []
        }
    }

    func hasLocalOriginal(hash: String) -> Bool {
        localOriginals?.hasIndexedEntry(hash: hash) ?? false
    }

    func localStorageKind(hash: String) -> LocalAssetStorageKind {
        localOriginals?.localStorageKind(hash: hash) ?? .computerOnly
    }

    func localAssetMetadata(hash: String) -> LocalAssetMetadata {
        localOriginals?.assetMetadata(hash: hash) ?? .none
    }

    func localNodeId() -> String? {
        myNodeId()
    }

    /// 首页同步时顺带拉取 `album.list` 快照落盘；老服务端不支持时静默跳过，不阻断照片页加载。
    func syncAlbumSnapshotsIfNeeded() async {
        guard let offlineIndex, let client = client() else { return }
        do {
            let reply = try await client.call(AlbumMethodsV2.list, AlbumListQueryV2(), as: AlbumListReplyV2.self)
            let localRev = try? offlineIndex.albumsRev()
            if localRev == reply.albumsRev, let existing = try? offlineIndex.listAlbums(), existing.count == reply.albums.count {
                return
            }
            let snapshots = reply.albums.map { Self.snapshot(from: $0) }
            try offlineIndex.replaceAlbums(snapshots, rev: reply.albumsRev)
        } catch {
            logger.log("offline-index: album.list sync skipped (\(Self.category(error)))")
        }
    }

    static func snapshot(from summary: AlbumSummaryV2) -> OfflineAlbumSnapshot {
        OfflineAlbumSnapshot(
            albumId: summary.albumId,
            kind: summary.kind,
            ownerDevice: summary.ownerDevice,
            sourceKey: summary.sourceKey,
            name: summary.name,
            rev: summary.rev,
            coverHash: summary.coverHash,
            itemCount: Int(clamping: summary.itemCount),
            createdAt: summary.createdAt,
            updatedAt: summary.updatedAt
        )
    }

    static func summary(from snapshot: OfflineAlbumSnapshot) -> AlbumSummaryV2 {
        AlbumSummaryV2(
            albumId: snapshot.albumId,
            kind: snapshot.kind,
            ownerDevice: snapshot.ownerDevice,
            sourceKey: snapshot.sourceKey,
            name: snapshot.name,
            coverHash: snapshot.coverHash,
            itemCount: UInt64(max(snapshot.itemCount, 0)),
            rev: snapshot.rev,
            createdAt: snapshot.createdAt,
            updatedAt: snapshot.updatedAt
        )
    }

    func item(from meta: AssetMetaV2) -> TimelineItem {
        let me = myNodeId()
        let isVideo = meta.mediaType == "video" || meta.mediaType.hasPrefix("video/")
        let motionClip: LivePhotoMotionClipRef? = isVideo ? nil : meta.motionClip.flatMap {
            LivePhotoMotionClipRef(blobHash: $0.blobHash, offset: $0.offset, length: $0.length, kind: $0.kind)
        }
        return TimelineItem(
            id: meta.hash,
            takenAt: Date(timeIntervalSince1970: Double(meta.takenAt)),
            isVideo: isVideo,
            width: meta.width > 0 ? Int(meta.width) : nil,
            height: meta.height > 0 ? Int(meta.height) : nil,
            bytes: meta.bytes > 0 ? Int64(meta.bytes) : nil,
            isMine: (meta.srcDevice?.isEmpty == false) ? (meta.srcDevice == me) : nil,
            durationMs: meta.durationMs.flatMap { Int64(exactly: $0) },
            thumbhash: meta.thumbhash,
            srcDevice: meta.srcDevice,
            sourceCount: meta.sourceCount.map(Int.init),
            motionClip: motionClip,
            mediaType: meta.mediaType
        )
    }

    func page(cursor: String?, reason: TimelinePageReason) async throws -> TimelinePage {
        let page = try await logged("timeline.page reason=\(reason.rawValue) cursor=\(cursor == nil ? "first" : "next")",
                                    { (p: TimelinePageV2) in "items=\(p.items.count) more=\(p.next != nil)" }) {
            guard let client = client() else { throw Failure.notPaired }
            return try await client.call(Methods.timelinePage, TimelineQuery(cursor: cursor, limit: 60), as: TimelinePageV2.self)
        }
        let items = page.items.map { self.item(from: $0) }
        if let offlineIndex, !page.items.isEmpty {
            let records = page.items.map { m in
                OfflineAssetRecord(
                    hash: m.hash,
                    takenAt: m.takenAt,
                    mediaType: m.mediaType,
                    width: Int(m.width),
                    height: Int(m.height),
                    bytes: Int64(clamping: m.bytes),
                    durationMs: m.durationMs.flatMap { Int64(exactly: $0) },
                    thumbhash: m.thumbhash,
                    srcDevice: m.srcDevice
                )
            }
            do { try offlineIndex.upsertAssets(records) } catch {
                logger.log("offline-index: upsert failed: \(error)")
            }
        }
        if cursor == nil, offlineIndex != nil {
            await syncAlbumSnapshotsIfNeeded()
        }
        return TimelinePage(items: items, nextCursor: page.next)
    }

    func thumbnail(_ item: TimelineItem, large: Bool) async throws -> UIImage {
        let targetPx: UInt32 = large ? 1440 : 256
        let key = "\(item.id)-\(targetPx)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        // 读取代次快照：清空缓存期间在途读出的结果仍返给调用方，但不再写回缓存
        let generation = cacheLock.withLock { cacheGeneration }
        let bucket: CacheBucket = large ? .large1440 : .thumb256
        let diskKey = "\(item.id).jpg"
        if Self.isContentHash(item.id), let diskBytes = diskCache?.read(bucket: bucket, key: diskKey) {
            if let decoded = try? DesktopThumb.decode(diskBytes) {
                storeIfCurrentGeneration(decoded, forKey: key, generation: generation)
                return decoded
            }
        }
        if let local = await localOriginals?.thumb(hash: item.id, isVideo: item.isVideo, maxPx: Int(targetPx)) {
            storeIfCurrentGeneration(local, forKey: key, generation: generation)
            return local
        }
        // 本机读取因任务取消返回 nil 时不再发远端请求
        try Task.checkCancellation()
        let (image, jpegBytes): (UIImage, Data)
        if large {
            do {
                (image, jpegBytes) = try await fetchRemoteThumb(hash: item.id, size: 1440)
            } catch let error as ProtoRejection {
                logger.log("thumb.get size=1440 rejected (\(error.error?.code ?? "unknown")), falling back to 1024")
                (image, jpegBytes) = try await fetchRemoteThumb(hash: item.id, size: 1024)
            } catch let error as ProtoMalformed {
                logger.log("thumb.get size=1440 malformed (\(error.detail)), falling back to 1024")
                (image, jpegBytes) = try await fetchRemoteThumb(hash: item.id, size: 1024)
            }
        } else {
            (image, jpegBytes) = try await fetchRemoteThumb(hash: item.id, size: 256)
        }
        storeIfCurrentGeneration(image, forKey: key, generation: generation)
        if Self.isContentHash(item.id), isCurrentGeneration(generation) {
            _ = diskCache?.write(bucket: bucket, key: diskKey, data: jpegBytes)
        }
        return image
    }

    private func fetchRemoteThumb(hash: String, size: UInt32) async throws -> (UIImage, Data) {
        try await logged("thumb.get size=\(size)", { (_: (UIImage, Data)) in "" }) {
            guard let client = client() else { throw Failure.notPaired }
            let data = try await client.call(Methods.thumbGet, ThumbGetV2(hash: hash, size: size), as: ThumbData.self)
            guard !data.placeholder, let bytes = Data(base64Encoded: data.jpegBase64) else { throw Failure.placeholder }
            let decoded = try DesktopThumb.decode(bytes)
            return (decoded, bytes)
        }
    }

    private func isCurrentGeneration(_ generation: UInt64) -> Bool {
        cacheLock.withLock { cacheGeneration == generation }
    }

    private func storeIfCurrentGeneration(_ image: UIImage, forKey key: NSString, generation: UInt64) {
        cacheLock.withLock {
            if cacheGeneration == generation { cache.setObject(image, forKey: key) }
        }
    }

    static var videoCacheDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(OriginalCachePaths.videosDirName, isDirectory: true)
    }

    func clearMemoryCache() {
        cacheLock.withLock {
            cacheGeneration &+= 1
            cache.removeAllObjects()
        }
        localOriginals?.invalidate()
    }

    /// 拼本地路径前先验正好 64 位 hex（BLAKE3），防止 `../` 或空串破坏缓存目录。
    static func isContentHash(_ s: String) -> Bool {
        s.utf8.count == 64 && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) || ($0 >= 0x41 && $0 <= 0x46) }
    }

    func cachedOriginal(_ item: TimelineItem) -> URL? {
        guard item.isVideo, Self.isContentHash(item.id) else { return nil }
        return Self.completeCached(item, in: Self.videoCacheDir)
    }

    /// 照片即用即清（`tmp/ppass-share/`，每次导出独立文件名避免并发播放/保存/分享互删）；视频进 `Caches/ppass-videos/` 按字节数校验复用。
    func original(_ item: TimelineItem, progress: @escaping (Double) -> Void) async throws -> URL {
        let stem = item.isVideo ? item.id : "\(item.id)-\(UUID().uuidString)"
        return try await fetchOriginal(item, filenameStem: stem, progress: progress).url
    }

    /// 供协调器区分可复用视频缓存与需用后清理的临时视频导出（`shareDir` 内的未知大小导出）。
    func originalVideo(_ item: TimelineItem, progress: @escaping (Double) -> Void) async throws -> FetchedVideoFile {
        let stem = item.isVideo ? item.id : "\(item.id)-\(UUID().uuidString)"
        return try await fetchOriginal(item, filenameStem: stem, progress: progress)
    }

    private func fetchOriginal(
        _ item: TimelineItem,
        filenameStem: String,
        progress: @escaping (Double) -> Void
    ) async throws -> FetchedVideoFile {
        guard Self.isContentHash(item.id) else { throw Failure.invalidContentHash }
        let fm = FileManager.default
        let dir = item.isVideo ? Self.videoCacheDir : Self.shareDir
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if item.isVideo, let hit = Self.completeCached(item, in: dir) {
            return FetchedVideoFile(url: hit, isTemporary: false)
        }

        // 本机来源先查统一 L1 本机图库端口（含自拍备份与已存回本机的共享原图），命中则直接导出，失败回退远端
        if let localOriginals {
            // 无正数 bytes 的本机视频无从校字节复用，落 shareDir 即用即清（1x 占盘）
            let useShareTemp = item.isVideo && (item.bytes ?? 0) <= 0
            let localDir = useShareTemp ? Self.shareDir : dir
            let effectiveStem = useShareTemp ? "\(filenameStem)-\(UUID().uuidString)" : filenameStem
            try fm.createDirectory(at: localDir, withIntermediateDirectories: true)
            // 暂存名不以 item.id 开头，避免并发取回时被 completeCached 误删
            let localRaw = localDir.appendingPathComponent("inflight-\(UUID().uuidString).part")
            let expectedBytes = (item.bytes ?? 0) > 0 ? item.bytes : nil
            let copied = await localOriginals.exportOriginal(hash: item.id, isVideo: item.isVideo, expectedBytes: expectedBytes, to: localRaw) { p in progress(p) }
            if copied, !Task.isCancelled {
                let actualSize = (try? localRaw.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                let sizeMatches = (item.bytes == nil || (item.bytes ?? 0) <= 0 || actualSize == item.bytes)
                if sizeMatches {
                    let named = localDir.appendingPathComponent(effectiveStem).appendingPathExtension(Self.fileExtension(of: localRaw, isVideo: item.isVideo))
                    try? fm.removeItem(at: named)
                    if (try? fm.moveItem(at: localRaw, to: named)) != nil {
                        return FetchedVideoFile(url: named, isTemporary: !item.isVideo || useShareTemp)
                    }
                }
            }
            try? fm.removeItem(at: localRaw)
            try Task.checkCancellation()
        }

        if item.isVideo { try checkVideoStart(item) }
        guard let client = client() else { throw Failure.notPaired }
        let ticket = try await client.call(Methods.assetBlobTicket, BlobTicketRequest(hash: item.id), as: BlobTicketResponse.self).ticket
        let raw = dir.appendingPathComponent("inflight-\(UUID().uuidString).part")
        try? fm.removeItem(at: raw)
        let declaredBytes = (item.bytes ?? 0) > 0 ? (item.bytes ?? 0) : 0
        let total = Double(max(declaredBytes, 1))
        let limit = SizeGuard(declared: declaredBytes)
        let fetchBlob = self.fetchBlob
        do {
            let fetch = Task {
                try await fetchBlob(ticket, raw) { bytes in
                    limit.onBytes(Int64(clamping: bytes))
                    progress(min(Double(bytes) / total, 1))
                }
            }
            limit.attach(fetch)
            let got = try await withTaskCancellationHandler { try await fetch.value } onCancel: { fetch.cancel() }
            if let over = limit.exceededAt { throw Failure.exceedsDeclaredSize(declared: declaredBytes, got: over) }
            if declaredBytes > 0 {
                let actualSize = (try? raw.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
                if actualSize != declaredBytes {
                    throw Failure.sizeMismatch(declared: declaredBytes, got: actualSize)
                }
            }
            guard got.lowercased() == item.id.lowercased() else { throw Failure.hashMismatch }
            try Task.checkCancellation()
        } catch {
            try? fm.removeItem(at: raw)
            if let over = limit.exceededAt, !(error is Failure) {
                // 自发中止按超声明大小上报，不误报为用户取消
                logger.log("original fetch stopped: more data than declared (\(over) > \(declaredBytes) bytes)")
                throw Failure.exceedsDeclaredSize(declared: declaredBytes, got: over)
            }
            throw error
        }
        // 线上仅传内容哈希无文件名，按文件头补全扩展名供分享与存相册识别
        let named = dir.appendingPathComponent(filenameStem).appendingPathExtension(Self.fileExtension(of: raw, isVideo: item.isVideo))
        try? fm.removeItem(at: named)
        try fm.moveItem(at: raw, to: named)
        return FetchedVideoFile(url: named, isTemporary: !item.isVideo)
    }

    /// 防溢出字节范围校验：`offset >= 0 && length > 0 && offset + length <= totalSize`。
    static func isValidByteRange(offset: Int64, length: Int64, totalSize: Int64) -> Bool {
        guard offset >= 0, length > 0, totalSize >= 0 else { return false }
        let (end, overflow) = offset.addingReportingOverflow(length)
        return !overflow && end <= totalSize
    }

    /// 提取实况/动态照片的伴随视频文件：
    /// - 优先命中三桶缓存**桶 2**（`.large1440`，决策 D1：动图短片段归桶 2，不抢桶 3），命中即 0 网络返回；
    /// - 向调用方交付位于 `shareDir` 的独立隔离副本（`clip-<UUID>.<ext>`），播放或保存期间不受桶 2 LRU / 低空间淘汰影响，
    ///   且调用方结束后由 `discardShared` 清理临时副本，不删桶 2 缓存、不破坏 PR #2278 保存隔离且 0 泄漏；
    /// - `offset == 0`：先查本机 Live Photo 配对视频，否则拉取独立配对 `.MOV` blob 并写入桶 2；
    /// - `offset > 0`：先用防溢出算术校验 `[offset, offset + length)`，通过 Range 能力仅拉取片段字节并写入桶 2，绝不整份下载宿主原图；
    ///   若未注入 Range 能力（如旧调用方/降级场景），回退到隔离 UUID 宿主路径切片提取，不误删静图且清零 `shareDir`。
    func motionClipFile(_ item: TimelineItem) async throws -> URL? {
        guard !item.isVideo, let clip = item.motionClip else { return nil }
        guard Self.isContentHash(clip.blobHash) else { throw Failure.invalidContentHash }
        guard clip.offset >= 0, clip.length > 0 else { throw Failure.placeholder }
        let (_, endOverflow) = clip.offset.addingReportingOverflow(clip.length)
        guard !endOverflow else { throw Failure.placeholder }
        if let declaredSize = item.bytes, declaredSize > 0, clip.offset > 0 {
            guard Self.isValidByteRange(offset: clip.offset, length: clip.length, totalSize: declaredSize) else {
                throw Failure.placeholder
            }
        }
        let fm = FileManager.default
        try fm.createDirectory(at: Self.shareDir, withIntermediateDirectories: true)

        // 0. 重复回放 / 保存优先命中桶 2（.large1440），加短暂键保护拷贝到独立隔离副本后交付。
        if let isolatedCopy = copyCachedMotionClipFromBucket2(clip) {
            return isolatedCopy
        }

        if clip.offset == 0 {
            let clipItem = TimelineItem(
                id: clip.blobHash,
                takenAt: item.takenAt,
                isVideo: false,
                width: item.width,
                height: item.height,
                bytes: clip.length,
                isMine: item.isMine
            )
            // 先查 L1 本机图库（无论是否本人拍摄，含已存回本机的共享实况照片），并严格核对配对视频长度与 BLAKE3 哈希；不符则清暂存回退远端。
            if let localOriginals {
                let raw = Self.shareDir.appendingPathComponent("clip-\(UUID().uuidString).part")
                if await localOriginals.exportPairedVideo(hash: item.id, to: raw) {
                    let actualSize = (try? raw.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
                    let verifiedHash = try? verifyFileHash(raw)
                    if !Task.isCancelled,
                       actualSize == clip.length,
                       verifiedHash?.lowercased() == clip.blobHash.lowercased() {
                        let ext = Self.fileExtension(of: raw, isVideo: true)
                        let named = Self.shareDir.appendingPathComponent("clip-\(UUID().uuidString)").appendingPathExtension(ext)
                        try? fm.removeItem(at: named)
                        try fm.moveItem(at: raw, to: named)
                        return named
                    }
                }
                try? fm.removeItem(at: raw)
                try Task.checkCancellation()
            }
            guard let client = client() else { throw Failure.notPaired }
            let ticket = try await client.call(Methods.assetBlobTicket, BlobTicketRequest(hash: clipItem.id), as: BlobTicketResponse.self).ticket
            let raw = Self.shareDir.appendingPathComponent("clip-\(UUID().uuidString).part")
            try? fm.removeItem(at: raw)
            do {
                let got = try await fetchBlob(ticket, raw) { _ in }
                guard got.lowercased() == clip.blobHash.lowercased() else { throw Failure.hashMismatch }
                try Task.checkCancellation()
            } catch {
                try? fm.removeItem(at: raw)
                throw error
            }
            let ext = Self.fileExtension(of: raw, isVideo: true)
            _ = storeMotionClipFileCopyInBucket2(from: raw, clip: clip, ext: ext)
            let named = Self.shareDir.appendingPathComponent("clip-\(UUID().uuidString)").appendingPathExtension(ext)
            try? fm.removeItem(at: named)
            try fm.moveItem(at: raw, to: named)
            return named
        }

        // 内嵌动态照片（offset > 0，#2265 决策 D1）：
        // 1) 先查 L1 本机原图（含已存回本机的共享照片），就地切片并写桶 2，桌面离线时仍可播放与保存；
        if let localOriginals {
            let localHost = Self.shareDir.appendingPathComponent("motion-local-\(UUID().uuidString).part")
            let expectedBytes = (item.bytes ?? 0) > 0 ? item.bytes : nil
            let copied = await localOriginals.exportOriginal(hash: clip.blobHash, isVideo: false, expectedBytes: expectedBytes, to: localHost) { _ in }
            defer { try? fm.removeItem(at: localHost) }
            if copied, !Task.isCancelled {
                let actualSize = (try? localHost.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                let sizeMatches = (item.bytes == nil || (item.bytes ?? 0) <= 0 || actualSize == item.bytes)
                if sizeMatches,
                   let slicedURL = try? Self.extractMotionClipSlice(
                       from: localHost,
                       offset: clip.offset,
                       length: clip.length,
                       into: Self.shareDir
                   ) {
                    _ = storeMotionClipFileCopyInBucket2(from: slicedURL, clip: clip, ext: slicedURL.pathExtension)
                    return slicedURL
                }
            }
            try Task.checkCancellation()
        }

        // 1.5) 若静态原图已落在桶 4（originals），在短保护期内直接本地切片写入桶 2（0 网络）。
        if let diskCache {
            let prefix = "\(clip.blobHash.lowercased())."
            diskCache.protect(prefix: clip.blobHash.lowercased())
            defer { diskCache.unprotect(prefix: clip.blobHash.lowercased()) }
            if let (_, hostURL) = diskCache.existingFileURL(bucket: .originals, matchingPrefix: prefix),
               let slicedURL = try? Self.extractMotionClipSlice(
                   from: hostURL,
                   offset: clip.offset,
                   length: clip.length,
                   into: Self.shareDir
               ) {
                _ = storeMotionClipFileCopyInBucket2(from: slicedURL, clip: clip, ext: slicedURL.pathExtension)
                return slicedURL
            }
        }

        // 2) 本机未命中时走远端 Range 直拉 [offset, offset + length) 写入桶 2，不拉宿主整图。
        if let fetchRange, let declaredSize = item.bytes,
           Self.isValidByteRange(offset: clip.offset, length: clip.length, totalSize: declaredSize) {
            let sliceData = try await fetchRange(clip.blobHash, declaredSize, clip.offset, clip.length)
            try Task.checkCancellation()
            guard Int64(sliceData.count) == clip.length else { throw Failure.placeholder }
            let ext = Self.fileExtension(ofHeader: sliceData, isVideo: true)
            _ = storeMotionClipDataInBucket2(sliceData, clip: clip, ext: ext)
            let named = Self.shareDir.appendingPathComponent("clip-\(UUID().uuidString)").appendingPathExtension(ext)
            try? fm.removeItem(at: named)
            try sliceData.write(to: named, options: .atomic)
            return named
        }

        // 兜底（无 Range 注入或宿主大小未知）：取回宿主原图到独立 UUID 临时路径并在本地按字节范围切片提取，
        // 不复用也不清理调用方持有的 shareDir/<item.id>.<ext>，用完立即清宿主临时文件。
        let containerItem = TimelineItem(
            id: clip.blobHash,
            takenAt: item.takenAt,
            isVideo: false,
            width: item.width,
            height: item.height,
            bytes: item.bytes,
            isMine: item.isMine
        )
        let containerURL = try await fetchOriginal(
            containerItem,
            filenameStem: "motion-container-\(UUID().uuidString)",
            progress: { _ in }
        ).url
        defer { Self.discardShared(containerURL) }
        return try Self.extractMotionClipSlice(from: containerURL, offset: clip.offset, length: clip.length, into: Self.shareDir)
    }

    /// 命中桶 2 时在短保护期内拷贝为调用方自持的 `shareDir` 独立副本，防止后续 LRU / 低空间淘汰删除在播或在存文件。
    private func copyCachedMotionClipFromBucket2(_ clip: LivePhotoMotionClipRef) -> URL? {
        guard let diskCache else { return nil }
        let fm = FileManager.default
        for ext in ["mp4", "mov"] {
            let key = VideoSegmentCacheKey.motionClipKey(hash: clip.blobHash, offset: clip.offset, length: clip.length, ext: ext)
            diskCache.protect(prefix: key)
            defer { diskCache.unprotect(prefix: key) }
            guard let url = diskCache.existingFileURL(bucket: .large1440, key: key) else { continue }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            guard size == clip.length else { continue }
            let copyURL = Self.shareDir.appendingPathComponent("clip-\(UUID().uuidString)").appendingPathExtension(ext)
            try? fm.removeItem(at: copyURL)
            do {
                try fm.copyItem(at: url, to: copyURL)
                return copyURL
            } catch {
                try? fm.removeItem(at: copyURL)
            }
        }
        return nil
    }

    @discardableResult
    private func storeMotionClipDataInBucket2(_ data: Data, clip: LivePhotoMotionClipRef, ext: String) -> Bool {
        guard let diskCache else { return false }
        let size = Int64(data.count)
        guard size > 0, size <= diskCache.quota.limit(for: .large1440) else { return false }
        let key = VideoSegmentCacheKey.motionClipKey(hash: clip.blobHash, offset: clip.offset, length: clip.length, ext: ext)
        return writeBucket2Atomically(key: key) { staging in
            try data.write(to: staging, options: .atomic)
        }
    }

    @discardableResult
    private func storeMotionClipFileCopyInBucket2(from tempURL: URL, clip: LivePhotoMotionClipRef, ext: String) -> Bool {
        guard let diskCache else { return false }
        let size = (try? tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard size > 0, size <= diskCache.quota.limit(for: .large1440) else { return false }
        let key = VideoSegmentCacheKey.motionClipKey(hash: clip.blobHash, offset: clip.offset, length: clip.length, ext: ext)
        return writeBucket2Atomically(key: key) { staging in
            try FileManager.default.copyItem(at: tempURL, to: staging)
        }
    }

    /// 桶 2 统一原子写入/替换：目标已存在时使用同目录 `replaceItemAt` 原子替换（绝不先 `removeItem` 造成并发读者短暂找不到文件），
    /// 首次写入直接 `moveItem`。
    private func writeBucket2Atomically(key: String, populateStaging: (URL) throws -> Void) -> Bool {
        guard let diskCache,
              let dest = diskCache.fileURLForExternalWrite(bucket: .large1440, key: key)
        else { return false }
        let fm = FileManager.default
        let staging = dest.deletingLastPathComponent().appendingPathComponent(".tmp-\(UUID().uuidString)")
        do {
            try populateStaging(staging)
            if fm.fileExists(atPath: dest.path) {
                _ = try fm.replaceItemAt(dest, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: dest)
            }
            return diskCache.registerExternalWrite(bucket: .large1440, key: key)
        } catch {
            try? fm.removeItem(at: staging)
            return false
        }
    }

    static func extractMotionClipSlice(from sourceURL: URL, offset: Int64, length: Int64, into dir: URL) throws -> URL? {
        guard offset >= 0, length > 0 else { return nil }
        let values = try sourceURL.resourceValues(forKeys: [.fileSizeKey])
        guard let fileSize = values.fileSize.map(Int64.init),
              isValidByteRange(offset: offset, length: length, totalSize: fileSize) else {
            return nil
        }
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let raw = dir.appendingPathComponent("clip-\(UUID().uuidString).part")
        guard fm.createFile(atPath: raw.path, contents: nil) else { return nil }
        do {
            let reader = try FileHandle(forReadingFrom: sourceURL)
            defer { try? reader.close() }
            let writer = try FileHandle(forWritingTo: raw)
            defer { try? writer.close() }
            try reader.seek(toOffset: UInt64(offset))
            var remaining = length
            let chunkSize = 64 * 1024
            while remaining > 0 {
                let toRead = Int(min(Int64(chunkSize), remaining))
                guard let data = try reader.read(upToCount: toRead), !data.isEmpty else {
                    throw Failure.placeholder
                }
                try writer.write(contentsOf: data)
                remaining -= Int64(data.count)
            }
            let ext = fileExtension(of: raw, isVideo: true)
            let named = dir.appendingPathComponent("clip-\(UUID().uuidString)").appendingPathExtension(ext)
            try? fm.removeItem(at: named)
            try fm.moveItem(at: raw, to: named)
            return named
        } catch {
            try? fm.removeItem(at: raw)
            throw error
        }
    }

    /// 取回临时仓库 + 导出缓存各占一份，按声明大小 2 倍 + 64 MiB 余量校验。
    static func videoSpaceNeeded(_ declared: Int64) -> Int64 { declared * 2 + 64 * 1024 * 1024 }

    private func checkVideoStart(_ item: TimelineItem) throws {
        guard let declared = item.bytes, declared > 0 else {
            logger.log("original video not fetched: size unknown")
            throw Failure.unknownSize
        }
        let needed = Self.videoSpaceNeeded(declared)
        let free = freeBytes() ?? 0
        guard free >= needed else {
            logger.log("original video not fetched: needs \(needed) bytes, \(free) free")
            throw Failure.noRoom(needed: needed, free: free)
        }
        logger.log("original video space ok: needs \(needed) bytes, \(free) free")
    }

    static func systemFreeBytes() -> Int64? {
        try? FileManager.default.temporaryDirectory
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    }

    static var shareDir: URL { FileManager.default.temporaryDirectory.appendingPathComponent(OriginalCachePaths.shareDirName, isDirectory: true) }
    static var batchShareDir: URL { FileManager.default.temporaryDirectory.appendingPathComponent(OriginalCachePaths.batchShareDirName, isDirectory: true) }

    static func discardShared(_ url: URL) {
        // 四桶缓存目录内的文件归 LRU 缓存管理，绝不随单次播放/保存结束误删。
        guard !ThreeBucketCache.isManagedCacheFile(url) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// 启动时清理上次崩溃残留：整删 shareDir 与 batchShareDir，并清除视频缓存目录与桶 4 原图缓存的 `.inflight-*.part`/`.tmp-*` 暂存。
    static func clearShareDir(cachesRoot: URL? = nil) {
        let fm = FileManager.default
        try? fm.removeItem(at: shareDir)
        try? fm.removeItem(at: batchShareDir)
        let leftovers = (try? fm.contentsOfDirectory(at: videoCacheDir, includingPropertiesForKeys: nil)) ?? []
        for f in leftovers where f.pathExtension == "part" {
            try? fm.removeItem(at: f)
        }
        let resolvedCaches = cachesRoot ?? fm.urls(for: .cachesDirectory, in: .userDomainMask).first
        if let resolvedCaches {
            let originalsDir = resolvedCaches.appendingPathComponent(OriginalCachePaths.originalsBucketDirName, isDirectory: true)
            ThreeBucketCache.sweepInflightParts(inDirectory: originalsDir)
        }
    }

    private static func completeCached(_ item: TimelineItem, in dir: URL) -> URL? {
        guard isContentHash(item.id) else { return nil } // 防止空串 hasPrefix 恒真误删整目录
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        for f in files where f.lastPathComponent.hasPrefix(item.id) {
            let size = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
            if f.pathExtension != "part", let want = item.bytes, want > 0, size == want { return f }
            try? fm.removeItem(at: f)
        }
        return nil
    }

    static func fileExtension(of url: URL, isVideo: Bool) -> String {
        guard let h = try? FileHandle(forReadingFrom: url), let head = try? h.read(upToCount: 16) else { return isVideo ? "mov" : "jpg" }
        try? h.close()
        return fileExtension(ofHeader: head, isVideo: isVideo)
    }

    static func fileExtension(ofHeader head: Data, isVideo: Bool) -> String {
        let b = [UInt8](head.prefix(16))
        if b.starts(with: [0xFF, 0xD8]) { return "jpg" }
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if b.starts(with: [0x47, 0x49, 0x46]) { return "gif" }
        if b.count >= 12, Array(b[4..<8]) == Array("ftyp".utf8) {
            switch String(decoding: b[8..<12], as: UTF8.self) {
            case "heic", "heix", "hevc", "mif1", "msf1", "heif": return "heic"
            case "qt  ": return "mov"
            default: return isVideo ? "mp4" : "heic"
            }
        }
        return isVideo ? "mov" : "jpg"
    }
}

/// 取回过程中收到的字节一超过 [declared] 就取消取回任务（只取消一次）；`declared <= 0` 表示不限。
/// 进度回调在 FFI 线程上来，任务句柄可能晚于第一次回调才挂上，所以两边都检查。
final class SizeGuard: @unchecked Sendable {
    private let declared: Int64
    private let lock = NSLock()
    private var task: Task<String, Error>?
    private var exceeded: Int64?

    init(declared: Int64) { self.declared = declared }

    var exceededAt: Int64? { lock.withLock { exceeded } }

    func attach(_ task: Task<String, Error>) {
        let cancelNow: Bool = lock.withLock { self.task = task; return exceeded != nil }
        if cancelNow { task.cancel() }
    }

    func onBytes(_ got: Int64) {
        let toCancel: Task<String, Error>? = lock.withLock {
            guard declared > 0, got > declared, exceeded == nil else { return nil }
            exceeded = got
            return task
        }
        toCancel?.cancel()
    }
}
