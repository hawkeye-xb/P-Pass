import Foundation
import ImageIO
import PPassCore
import PPassMedia
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import PPass

final class OriginalAssetCoordinatorTests: XCTestCase {
    private static func makeTempDir(_ label: String = #function) throws -> URL {
        let sanitized = label.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppass-orig-coord-\(sanitized)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func hashHex(_ seed: UInt8) -> String {
        let byteHex = String(format: "%02x", seed)
        return String(repeating: byteHex, count: 32)
    }

    private static func hashHex(index: Int) -> String {
        let prefix = String(format: "%08x", index)
        return prefix + String(repeating: "a", count: 56)
    }

    private static func makeJpegData(width: Int = 32, height: Int = 24, payloadPad: Int = 0) throws -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height))
        let img = renderer.image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        guard var data = img.jpegData(compressionQuality: 0.9) else {
            throw XCTSkip("无法编码 JPEG 测试字节")
        }
        if payloadPad > data.count {
            data.append(Data(repeating: 0x00, count: payloadPad - data.count))
        }
        return data
    }

    private static func makeLargeJpegFile(width: Int, height: Int, to url: URL) throws {
        try autoreleasepool {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: nil,
                width: 64,
                height: 48,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                XCTFail("无法创建离屏 CGContext")
                return
            }
            ctx.setFillColor(red: 0.2, green: 0.45, blue: 0.8, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
            guard let tile = ctx.makeImage(),
                  let fullCtx = CGContext(
                      data: nil,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: 0,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  )
            else {
                XCTFail("无法创建全尺寸 CGContext")
                return
            }
            fullCtx.draw(tile, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let cgImage = fullCtx.makeImage(),
                  let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            else {
                XCTFail("无法创建 CGImageDestination")
                return
            }
            CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.35] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
        }
    }

    private func makeOrderStore(at dir: URL) throws -> SQLiteOrderStore {
        try SQLiteOrderStore(directory: dir, logger: NoopLogger())
    }

    // MARK: - Test Doubles (无 sleep / 无 Task.yield 门闩)

    private actor AsyncBarrier {
        private var entered = false
        private var released = false
        private var enterWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func hitAndWait() async throws {
            entered = true
            let ew = enterWaiters
            enterWaiters.removeAll()
            ew.forEach { $0.resume() }
            if !released {
                try await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        if released {
                            cont.resume()
                        } else {
                            releaseWaiters.append(cont)
                        }
                    }
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                } onCancel: { [weak self] in
                    guard let self else { return }
                    Task { await self.forceReleaseWaiters() }
                }
            }
        }

        func waitEntered() async {
            if entered { return }
            await withCheckedContinuation { cont in
                if entered { cont.resume() } else { enterWaiters.append(cont) }
            }
        }

        func release() {
            released = true
            let rw = releaseWaiters
            releaseWaiters.removeAll()
            rw.forEach { $0.resume() }
        }

        private func forceReleaseWaiters() {
            let rw = releaseWaiters
            releaseWaiters.removeAll()
            rw.forEach { $0.resume() }
        }
    }

    private final class MockRemoteBlobPort: RemoteBlobPort, @unchecked Sendable {
        struct Behavior {
            let data: Data
            let overrideReportedHash: String?
            let overrideError: Error?
            let barrier: AsyncBarrier?
            let onStarted: (@Sendable () -> Void)?
            let onCancel: (@Sendable () -> Void)?
            let postCancelExitBarrier: AsyncBarrier?
            let finishIgnoringCancel: Bool

            init(
                data: Data = Data(),
                overrideReportedHash: String? = nil,
                overrideError: Error? = nil,
                barrier: AsyncBarrier? = nil,
                onStarted: (@Sendable () -> Void)? = nil,
                onCancel: (@Sendable () -> Void)? = nil,
                postCancelExitBarrier: AsyncBarrier? = nil,
                finishIgnoringCancel: Bool = false
            ) {
                self.data = data
                self.overrideReportedHash = overrideReportedHash
                self.overrideError = overrideError
                self.barrier = barrier
                self.onStarted = onStarted
                self.onCancel = onCancel
                self.postCancelExitBarrier = postCancelExitBarrier
                self.finishIgnoringCancel = finishIgnoringCancel
            }
        }

        private let lock = NSLock()
        private var behaviors: [String: Behavior] = [:]
        private var defaultBehavior: ((String) -> Behavior)?
        private var counts: [String: Int] = [:]
        private var cancelledHashes: [String] = []

        func setBehavior(hash: String, _ behavior: Behavior) {
            lock.withLock { behaviors[hash.lowercased()] = behavior }
        }

        func setDefault(_ handler: @escaping (String) -> Behavior) {
            lock.withLock { defaultBehavior = handler }
        }

        func downloadCount(for hash: String) -> Int {
            lock.withLock { counts[hash.lowercased()] ?? 0 }
        }

        func totalDownloads() -> Int {
            lock.withLock { counts.values.reduce(0, +) }
        }

        func cancelledCount(for hash: String) -> Int {
            lock.withLock { cancelledHashes.filter { $0 == hash.lowercased() }.count }
        }

        func downloadBlob(
            hash: String,
            declaredBytes: Int64?,
            to partURL: URL,
            progress: @escaping @Sendable (UInt64) -> Void
        ) async throws -> String {
            _ = declaredBytes
            let key = hash.lowercased()
            let behavior: Behavior = lock.withLock {
                counts[key, default: 0] += 1
                if let specific = behaviors[key] { return specific }
                if let def = defaultBehavior { return def(key) }
                return Behavior(overrideError: OriginalAssetFailure.originalUnavailable)
            }
            if let err = behavior.overrideError {
                throw err
            }
            behavior.onStarted?()
            if !behavior.data.isEmpty {
                let half = max(1, behavior.data.count / 2)
                try behavior.data.prefix(half).write(to: partURL, options: .atomic)
                progress(UInt64(half))
            }
            if let barrier = behavior.barrier {
                do {
                    try await barrier.hitAndWait()
                } catch is CancellationError {
                    lock.withLock { cancelledHashes.append(key) }
                    behavior.onCancel?()
                    if let postExit = behavior.postCancelExitBarrier {
                        try? await Task.detached {
                            try await postExit.hitAndWait()
                        }.value
                    }
                    if !behavior.finishIgnoringCancel {
                        throw CancellationError()
                    }
                }
            }
            if Task.isCancelled && !behavior.finishIgnoringCancel {
                lock.withLock { cancelledHashes.append(key) }
                behavior.onCancel?()
                if let postExit = behavior.postCancelExitBarrier {
                    try? await Task.detached {
                        try await postExit.hitAndWait()
                    }.value
                }
                throw CancellationError()
            }
            try behavior.data.write(to: partURL, options: .atomic)
            progress(UInt64(behavior.data.count))
            return behavior.overrideReportedHash ?? key
        }
    }

    private final class MockLocalReader: LocalOriginalReading, @unchecked Sendable {
        private let lock = NSLock()
        var access: LocalPhotoLibraryAccess = .full
        var savedVerifyStates: [String: LocalVerifyResult] = [:]
        var savedFileData: [String: Data] = [:]
        var pairedVideoData: [String: Data] = [:]
        var backedUpVerifyStates: [String: LocalVerifyResult] = [:]
        var backedUpData: [String: Data] = [:]
        var photoKitTouchCount = 0

        func currentPhotoAccess() -> LocalPhotoLibraryAccess {
            lock.withLock { access }
        }

        func setVerifySaved(_ id: String, _ result: LocalVerifyResult) {
            lock.withLock { savedVerifyStates[id] = result }
        }

        func setSavedData(_ id: String, _ data: Data) {
            lock.withLock { savedFileData[id] = data }
        }

        func setPairedVideo(_ id: String, _ data: Data) {
            lock.withLock { pairedVideoData[id] = data }
        }

        func thumb(mediaId: String, sourceVersion: String, isVideo: Bool, maxPx: Int) async -> UIImage? {
            lock.withLock { photoKitTouchCount += 1 }
            return nil
        }

        func copy(mediaId: String, sourceVersion: String, isVideo: Bool, dest: URL, progress: @escaping @Sendable (Double) -> Void) async -> Bool {
            let data = lock.withLock { () -> Data? in
                photoKitTouchCount += 1
                return backedUpData[mediaId]
            }
            guard let data else { return false }
            try? data.write(to: dest)
            progress(1)
            return true
        }

        func copyPairedVideo(mediaId: String, sourceVersion: String, dest: URL) async -> Bool {
            let data = lock.withLock { () -> Data? in
                photoKitTouchCount += 1
                return pairedVideoData[mediaId]
            }
            guard let data else { return false }
            try? data.write(to: dest)
            return true
        }

        func verifyBackedUp(mediaId: String, sourceVersion: String, isVideo: Bool) async -> LocalVerifyResult {
            lock.withLock {
                photoKitTouchCount += 1
                return backedUpVerifyStates[mediaId] ?? .invalidOrEdited
            }
        }

        func verifySavedGalleryAsset(localIdentifier: String, isVideo: Bool) async -> LocalVerifyResult {
            lock.withLock {
                photoKitTouchCount += 1
                return savedVerifyStates[localIdentifier] ?? .invalidOrEdited
            }
        }

        func copySavedGalleryAsset(localIdentifier: String, isVideo: Bool, dest: URL, progress: @escaping @Sendable (Double) -> Void) async -> Bool {
            let (status, data) = lock.withLock { () -> (LocalVerifyResult, Data?) in
                photoKitTouchCount += 1
                return (savedVerifyStates[localIdentifier] ?? .invalidOrEdited, savedFileData[localIdentifier])
            }
            guard status == .ready, let data else { return false }
            try? data.write(to: dest)
            progress(1)
            return true
        }

        func copySavedGalleryPairedVideo(localIdentifier: String, dest: URL) async -> Bool {
            let (status, data) = lock.withLock { () -> (LocalVerifyResult, Data?) in
                photoKitTouchCount += 1
                return (savedVerifyStates[localIdentifier] ?? .invalidOrEdited, pairedVideoData[localIdentifier])
            }
            guard status == .ready, let data else { return false }
            try? data.write(to: dest)
            return true
        }
    }

    private final class MockMediaLibrary: MediaLibrary, @unchecked Sendable {
        private let reader: MockLocalReader
        private let localLibrary: LocalFirstOriginals
        private let lock = NSLock()
        private var savedCounter = 0
        private var savedHashes: Set<String> = []
        private var savedIdsByHash: [String: String] = [:]
        var saveCalls = 0
        var liveSaveCalls = 0
        var saveBarrier: AsyncBarrier?

        init(reader: MockLocalReader, localLibrary: LocalFirstOriginals) {
            self.reader = reader
            self.localLibrary = localLibrary
        }

        func access() -> MediaAccess {
            reader.currentPhotoAccess().canReadPhotos ? .full : .none
        }
        func requestAccess() async -> MediaAccess { access() }
        func albums() async throws -> [AlbumBucket] { [] }
        func cover(_ album: AlbumBucket, side: CGFloat) async -> UIImage? { nil }
        func savedScope() throws -> Set<String>? { nil }
        func savedSince() throws -> BackupSince? { nil }
        func knownAlbums() -> Set<String> { [] }
        func existingAlbumIds() async -> Set<String>? { nil }
        func saveScope(_ selected: Set<String>, known: Set<String>, since: BackupSince) async throws {}

        func saveToGallery(fileURL: URL, isVideo: Bool, hash: String) async throws -> SaveToGalleryOutcome {
            if let barrier = lock.withLock({ saveBarrier }) {
                try await barrier.hitAndWait()
            }
            let data = try Data(contentsOf: fileURL)
            let key = hash.lowercased()
            let (existingId, nextId) = lock.withLock { () -> (String?, String) in
                saveCalls += 1
                savedCounter += 1
                return (savedIdsByHash[key], "saved-ph-\(savedCounter)")
            }
            let isReadyNow: Bool
            if let existingId {
                let liveness = await localLibrary.verifyLocalAsset(hash: key, isVideo: isVideo)
                isReadyNow = (liveness == .localReady(.savedToGallery(localIdentifier: existingId)))
            } else {
                isReadyNow = false
            }
            if let existingId, isReadyNow, savedHashes.contains(key) {
                return .alreadyExists
            }
            let finalId = (existingId == nil || !isReadyNow) ? nextId : existingId!
            reader.setVerifySaved(finalId, .ready)
            reader.setSavedData(finalId, data)
            lock.withLock {
                savedHashes.insert(key)
                savedIdsByHash[key] = finalId
            }
            try localLibrary.recordSavedToGallery(hash: key, localIdentifier: finalId)
            return .saved
        }

        func saveLivePhotoToGallery(stillImageURL: URL, pairedVideoURL: URL, hash: String) async throws -> SaveToGalleryOutcome {
            lock.withLock { liveSaveCalls += 1 }
            let clipData = (try? Data(contentsOf: pairedVideoURL)) ?? Data()
            let res = try await saveToGallery(fileURL: stillImageURL, isVideo: false, hash: hash)
            if let id = lock.withLock({ savedIdsByHash[hash.lowercased()] }) {
                reader.setPairedVideo(id, clipData)
            }
            return res
        }
    }

    private final class MockTimeline: TimelineSource, @unchecked Sendable {
        private let lock = NSLock()
        var originalCalls = 0
        var motionClipCalls = 0
        var nextClipURL: URL?
        var nextOriginalURL: URL?
        var thumbnailError: Error?
        var onThumbnailCalled: (@Sendable () -> Void)?

        func page(cursor: String?, reason: TimelinePageReason) async throws -> PPass.TimelinePage {
            PPass.TimelinePage(items: [], nextCursor: nil)
        }
        func thumbnail(_ item: TimelineItem, large: Bool) async throws -> UIImage {
            let (err, cb) = lock.withLock { (thumbnailError, onThumbnailCalled) }
            cb?()
            if let err { throw err }
            return UIImage()
        }
        func cachedOriginal(_ item: TimelineItem) -> URL? { nil }
        func original(_ item: TimelineItem, progress: @escaping (Double) -> Void) async throws -> URL {
            lock.withLock { originalCalls += 1 }
            if let nextOriginalURL { return nextOriginalURL }
            throw LiveTimeline.Failure.originalUnsupported
        }
        func motionClipFile(_ item: TimelineItem) async throws -> URL? {
            lock.withLock { motionClipCalls += 1 }
            return nextClipURL
        }
    }

    private final class MockLivePhotoViewing: LivePhotoViewing, @unchecked Sendable {
        var synthesizeCalls = 0
        var synthesizedURLs: [(URL, URL)] = []

        @MainActor
        func synthesizeLivePhoto(stillImageURL: URL, pairedVideoURL: URL, placeholderImage: UIImage?) async -> AnyObject? {
            synthesizeCalls += 1
            synthesizedURLs.append((stillImageURL, pairedVideoURL))
            return NSObject()
        }

        @MainActor
        func makeLivePhotoView(livePhoto: AnyObject, muted: Bool, onEnded: @escaping () -> Void) -> AnyView {
            AnyView(Color.clear)
        }
    }

    private final class FakeCtrlTransport: CtrlTransport, @unchecked Sendable {
        private let handler: @Sendable (String, Data) async throws -> Data
        init(_ handler: @escaping @Sendable (String, Data) async throws -> Data) { self.handler = handler }
        func call(method: String, paramsJSON: Data, timeoutMs: UInt64?) async throws -> Data {
            try await handler(method, paramsJSON)
        }
    }

    private final class FakeLongPressRecognizer: UILongPressGestureRecognizer {
        private var overriddenState: UIGestureRecognizer.State = .possible
        override var state: UIGestureRecognizer.State {
            get { overriddenState }
            set { overriddenState = newValue }
        }
    }

    private func makeHarness(
        at dir: URL,
        quota: ThreeBucketQuota? = nil,
        freeBytes: (@Sendable () -> Int64?)? = nil,
        verifyHash: (@Sendable (URL) throws -> String)? = nil
    ) throws -> (
        coordinator: OriginalAssetCoordinator,
        cache: ThreeBucketCache,
        remote: MockRemoteBlobPort,
        reader: MockLocalReader,
        localLibrary: LocalFirstOriginals,
        media: MockMediaLibrary,
        savedStore: SavedToGalleryStore,
        orderStore: SQLiteOrderStore,
        shareDir: URL,
        batchShareDir: URL
    ) {
        let cachesRoot = dir.appendingPathComponent("caches", isDirectory: true)
        let storageRoot = dir.appendingPathComponent("storage", isDirectory: true)
        let shareDir = dir.appendingPathComponent("share", isDirectory: true)
        let batchShareDir = dir.appendingPathComponent("batch-share", isDirectory: true)
        try FileManager.default.createDirectory(at: cachesRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)

        let effectiveFree: @Sendable () -> Int64? = freeBytes ?? { 10 * 1024 * 1024 * 1024 }
        let cache = ThreeBucketCache(cachesRoot: cachesRoot, quota: quota, availableBytes: effectiveFree)
        let orderStore = try makeOrderStore(at: storageRoot)
        let savedStore = SavedToGalleryStore(directory: storageRoot)
        let reader = MockLocalReader()
        let localLibrary = LocalFirstOriginals(
            reader: reader,
            loadIndex: { LocalSourceIndex.read(from: orderStore) },
            orderStore: orderStore,
            savedStore: savedStore
        )
        let media = MockMediaLibrary(reader: reader, localLibrary: localLibrary)
        let remote = MockRemoteBlobPort()
        let coord = OriginalAssetCoordinator(
            localLibrary: localLibrary,
            cache: cache,
            remote: remote,
            media: media,
            fetchMotionClip: { _ in nil },
            fetchVideoOriginal: { item, _ in
                let url = shareDir.appendingPathComponent("\(item.id).mp4")
                try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
                try Data("video".utf8).write(to: url)
                return FetchedVideoFile(url: url, isTemporary: true)
            },
            freeBytes: effectiveFree,
            shareRoot: shareDir,
            batchShareRoot: batchShareDir,
            verifyFileHash: verifyHash ?? { url in
                // 允许常规 Mock 测试直接以真实字节内容 BLAKE3 或外部注入覆写校验
                try FfiHasher().blake3Hex(ofFileAt: url)
            }
        )
        return (coord, cache, remote, reader, localLibrary, media, savedStore, orderStore, shareDir, batchShareDir)
    }

    // MARK: - INV-1 & 冷启动扫清 `.inflight-*.part` / `batchShareDir`

    func test_inv1_four_bucket_quotas_eviction_order_and_cold_start_sweep() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let lowSpec = ThreeBucketQuota.compute(availableBytes: 1_000_000_000)
        XCTAssertEqual(lowSpec.totalBytes, 150 * 1024 * 1024)
        XCTAssertEqual(lowSpec.thumb256Bytes, (lowSpec.totalBytes * 35) / 100)
        XCTAssertEqual(lowSpec.large1440Bytes, (lowSpec.totalBytes * 25) / 100)
        XCTAssertEqual(lowSpec.videoSegmentsBytes, (lowSpec.totalBytes * 20) / 100)
        XCTAssertEqual(lowSpec.originalsBytes, (lowSpec.totalBytes * 20) / 100)

        let cachesRoot = dir.appendingPathComponent("caches", isDirectory: true)
        let quota = ThreeBucketQuota(totalBytes: 1_000, thumb256Bytes: 350, large1440Bytes: 250, videoSegmentsBytes: 200, originalsBytes: 200)
        let tenGb: Int64 = 10 * 1024 * 1024 * 1024
        let cache = ThreeBucketCache(cachesRoot: cachesRoot, quota: quota, availableBytes: { tenGb })

        XCTAssertTrue(cache.write(bucket: .thumb256, key: "t1", data: Data(repeating: 1, count: 100)))
        XCTAssertTrue(cache.write(bucket: .large1440, key: "l1", data: Data(repeating: 2, count: 100)))
        XCTAssertTrue(cache.write(bucket: .videoSegments, key: "v1", data: Data(repeating: 3, count: 100)))
        XCTAssertTrue(cache.write(bucket: .originals, key: "o1.jpg", data: Data(repeating: 4, count: 100)))

        // protect 锁定期间，低空间淘汰也绝不能删掉受保护的桶 4 原图
        cache.protect(prefix: "o1")
        let reclaimedWithLock = cache.evictForLowSpace(targetReclaimBytes: 150)
        XCTAssertEqual(reclaimedWithLock, 200) // 先删桶 3(100) + 桶 2(100)，跳过受保护的 o1.jpg
        XCTAssertTrue(cache.contains(bucket: .originals, key: "o1.jpg"))
        XCTAssertFalse(cache.contains(bucket: .videoSegments, key: "v1"))
        XCTAssertFalse(cache.contains(bucket: .large1440, key: "l1"))
        XCTAssertTrue(cache.contains(bucket: .thumb256, key: "t1"))
        cache.unprotect(prefix: "o1")

        // 解除保护后再淘汰：严格优先删桶 4，再删桶 1
        let reclaimedAfter = cache.evictForLowSpace(targetReclaimBytes: 100)
        XCTAssertEqual(reclaimedAfter, 100)
        XCTAssertFalse(cache.contains(bucket: .originals, key: "o1.jpg"))
        XCTAssertTrue(cache.contains(bucket: .thumb256, key: "t1"))

        // 验证 clearShareDir(cachesRoot:) 清理 batchShareDir 与桶 4 残留 .inflight-*.part
        let origDir = cache.directory(for: .originals)
        let inflightPart = origDir.appendingPathComponent(".inflight-stale.part")
        let formal = origDir.appendingPathComponent("formal.jpg")
        try Data("p".utf8).write(to: inflightPart)
        try Data("f".utf8).write(to: formal)
        try FileManager.default.createDirectory(at: LiveTimeline.batchShareDir, withIntermediateDirectories: true)
        try Data("s".utf8).write(to: LiveTimeline.batchShareDir.appendingPathComponent("old.jpg"))

        LiveTimeline.clearShareDir(cachesRoot: cachesRoot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: inflightPart.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: formal.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: LiveTimeline.batchShareDir.path))
    }

    // MARK: - INV-2: 批量与巨图零冲刷

    func test_inv2_batch_save_and_share_30_items_and_oversized_bypass_zero_bucket_eviction() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 小配额：桶 1=30KB、桶 2=30KB、桶 4=150KB；模拟 30 张各 20KB (共 600KB >> 150KB 桶4配额)
        let quota = ThreeBucketQuota(
            totalBytes: 300_000,
            thumb256Bytes: 100_000,
            large1440Bytes: 100_000,
            videoSegmentsBytes: 50_000,
            originalsBytes: 150_000
        )
        let coordDir = dir.appendingPathComponent("coord2", isDirectory: true)
        let cachesRoot = coordDir.appendingPathComponent("caches", isDirectory: true)
        let storageRoot = coordDir.appendingPathComponent("storage", isDirectory: true)
        let shareDir = coordDir.appendingPathComponent("share", isDirectory: true)
        let batchShareDir = coordDir.appendingPathComponent("batch-share", isDirectory: true)
        try FileManager.default.createDirectory(at: cachesRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)

        let cache = ThreeBucketCache(cachesRoot: cachesRoot, quota: quota, availableBytes: { 10 * 1024 * 1024 * 1024 })
        let orderStore = try makeOrderStore(at: storageRoot)
        let savedStore = SavedToGalleryStore(directory: storageRoot)
        let reader = MockLocalReader()
        let localLibrary = LocalFirstOriginals(reader: reader, loadIndex: { LocalSourceIndex.read(from: orderStore) }, orderStore: orderStore, savedStore: savedStore)
        let media = MockMediaLibrary(reader: reader, localLibrary: localLibrary)
        let remote = MockRemoteBlobPort()
        let coord = OriginalAssetCoordinator(
            localLibrary: localLibrary,
            cache: cache,
            remote: remote,
            media: media,
            fetchMotionClip: { _ in nil },
            fetchVideoOriginal: { _, _ in FetchedVideoFile(url: shareDir, isTemporary: false) },
            freeBytes: { 10 * 1024 * 1024 * 1024 },
            shareRoot: shareDir,
            batchShareRoot: batchShareDir
        )

        // 预填桶 1 与桶 2
        let thumbData = try Self.makeJpegData(width: 64, height: 64, payloadPad: 8_000)
        let previewData = try Self.makeJpegData(width: 128, height: 128, payloadPad: 12_000)
        for idx in 0..<5 {
            XCTAssertTrue(cache.write(bucket: .thumb256, key: "thumb_\(idx)", data: thumbData))
            XCTAssertTrue(cache.write(bucket: .large1440, key: "prev_\(idx)", data: previewData))
        }
        let initialThumbKeys = Set(cache.keys(in: .thumb256))
        let initialPreviewKeys = Set(cache.keys(in: .large1440))

        // 构造 30 张 batch share 照片 (各约 20KB)
        var shareItems: [TimelineItem] = []
        for idx in 0..<30 {
            let payload = try Self.makeJpegData(width: 40 + idx, height: 40, payloadPad: 20_000)
            let hash = try FfiHasher().blake3Hex(of: payload)
            remote.setBehavior(hash: hash, .init(data: payload))
            shareItems.append(TimelineItem(id: hash, takenAt: Date(), isVideo: false, width: 400, height: 400, bytes: Int64(payload.count), isMine: false))
        }
        let sharePayload = try await coord.prepareBatchShare(items: shareItems, isOnline: true, maxConcurrency: 3) { _, _ in }
        XCTAssertEqual(sharePayload.urls.count, 30)
        for url in sharePayload.urls {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "30 张批量分享不得在完成前被驱逐（0 ENOENT）")
        }
        XCTAssertEqual(Set(cache.keys(in: .thumb256)), initialThumbKeys, "批量分享不得冲刷桶 1")
        XCTAssertEqual(Set(cache.keys(in: .large1440)), initialPreviewKeys, "批量分享不得冲刷桶 2")
        XCTAssertTrue(cache.keys(in: .originals).isEmpty, "批量分享不得回灌桶 4")
        sharePayload.cleanup()
        if let sdir = sharePayload.sessionDirectory {
            XCTAssertFalse(FileManager.default.fileExists(atPath: sdir.path), "关闭分享面板后必须清除会话目录")
        }

        // 再构造 30 张 batch save 照片：写进相册并清 staging，绝不回灌桶 4
        var saveItems: [TimelineItem] = []
        for idx in 30..<60 {
            let payload = try Self.makeJpegData(width: 40 + idx, height: 50, payloadPad: 20_000)
            let hash = try FfiHasher().blake3Hex(of: payload)
            remote.setBehavior(hash: hash, .init(data: payload))
            saveItems.append(TimelineItem(id: hash, takenAt: Date(), isVideo: false, width: 400, height: 500, bytes: Int64(payload.count), isMine: false))
        }
        let saveRes = await coord.saveBatch(items: saveItems, isOnline: true, maxConcurrency: 3) { _, _ in }
        XCTAssertEqual(saveRes.saved, 30)
        XCTAssertEqual(saveRes.failed, 0)
        XCTAssertEqual(Set(cache.keys(in: .thumb256)), initialThumbKeys, "批量保存不得冲刷桶 1")
        XCTAssertEqual(Set(cache.keys(in: .large1440)), initialPreviewKeys, "批量保存不得冲刷桶 2")
        XCTAssertTrue(cache.keys(in: .originals).isEmpty, "批量保存 staging 即用即删，绝不回灌桶 4")

        // 单张超桶上限巨图（220KB > 150KB 桶 4 上限）走会话级临时槽旁路
        let rawPayload = try Self.makeJpegData(width: 120, height: 120, payloadPad: 220_000)
        let rawHash = try FfiHasher().blake3Hex(of: rawPayload)
        remote.setBehavior(hash: rawHash, .init(data: rawPayload))
        let rawItem = TimelineItem(id: rawHash, takenAt: Date(), isVideo: false, width: 4000, height: 3000, bytes: Int64(rawPayload.count), isMine: false)
        let viewLease = try await coord.viewOriginal(for: rawItem, isOnline: true) { _ in }
        XCTAssertEqual(viewLease.origin, .sessionBypass)
        XCTAssertTrue(FileManager.default.fileExists(atPath: viewLease.fileURL.path))
        XCTAssertTrue(cache.keys(in: .originals).isEmpty, "超桶巨图不得写入桶 4")
        // 停留详情页期间准备分享：0 网络复用该会话槽
        let shareLease = try await coord.prepareSingleShare(item: rawItem, isOnline: true) { _ in }
        XCTAssertEqual(shareLease.origin, .sessionBypass)
        XCTAssertEqual(remote.downloadCount(for: rawHash), 1, "详情页停留期间分享超桶巨图不得重复拉网")
        viewLease.release()
        XCTAssertTrue(FileManager.default.fileExists(atPath: shareLease.fileURL.path), "分享租约仍持有时暂不删除")
        shareLease.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: shareLease.fileURL.path), "最后一份租约释放后立即清零巨图临时槽")
    }

    // MARK: - INV-3: Single-Flight 去重、引用计数取消、SizeGuard + BLAKE3 拒收

    func test_inv3_single_flight_refcounted_cancel_and_corruption_guards() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = try makeHarness(at: dir)

        let payload = try Self.makeJpegData(width: 64, height: 64, payloadPad: 8_192)
        let hash = try FfiHasher().blake3Hex(of: payload)
        let item = TimelineItem(id: hash, takenAt: Date(), isVideo: false, width: 64, height: 64, bytes: Int64(payload.count), isMine: false)

        // 1. 并发查看 + 分享 + 保存：远端请求恒为 1
        let barrier1 = AsyncBarrier()
        h.remote.setBehavior(hash: hash, .init(data: payload, barrier: barrier1))
        async let viewTask = h.coordinator.viewOriginal(for: item, isOnline: true) { _ in }
        async let shareTask = h.coordinator.prepareSingleShare(item: item, isOnline: true) { _ in }
        async let saveTask = h.coordinator.saveToGallery(item: item, isOnline: true) { _ in }
        await h.coordinator.waitForSubscribers(hash: hash, atLeast: 3)
        await barrier1.waitEntered()
        await barrier1.release()

        let (vLease, shLease, saveOutcome) = try await (viewTask, shareTask, saveTask)
        XCTAssertEqual(h.remote.downloadCount(for: hash), 1, "同 hash 并发查看/分享/保存必须合并为 1 条远端流")
        XCTAssertEqual(saveOutcome, .saved)
        // 查看和分享租约还在，桶 4 文件被延迟清理列表保护着
        XCTAssertTrue(FileManager.default.fileExists(atPath: vLease.fileURL.path))
        vLease.release()
        shLease.release()
        // 租约全部释放后，晋升即清桶立即删除桶 4 重复副本
        XCTAssertTrue(h.cache.keys(in: .originals).isEmpty)

        // 2. 仅查看取消：立即中止底层下载并清空 `.inflight-*.part`
        let hash2 = Self.hashHex(0x22)
        let data2 = try Self.makeJpegData(width: 48, height: 48, payloadPad: 4_096)
        let trueHash2 = try FfiHasher().blake3Hex(of: data2)
        let item2 = TimelineItem(id: trueHash2, takenAt: Date(), isVideo: false, width: 48, height: 48, bytes: Int64(data2.count), isMine: false)
        let barrier2 = AsyncBarrier()
        h.remote.setBehavior(hash: trueHash2, .init(data: data2, barrier: barrier2))
        let onlyView = Task { try await h.coordinator.viewOriginal(for: item2, isOnline: true) { _ in } }
        await barrier2.waitEntered()
        onlyView.cancel()
        do {
            _ = try await onlyView.value
            XCTFail("仅查看取消必须抛 CancellationError")
        } catch is CancellationError {}
        await h.coordinator.awaitFlightCleanup(hash: trueHash2)
        let leftovers2 = try FileManager.default.contentsOfDirectory(at: h.cache.directory(for: .originals), includingPropertiesForKeys: nil)
        XCTAssertTrue(leftovers2.isEmpty, "取消后不得残留 .inflight-*.part 或半截正式文件")
        _ = hash2

        // 3. 查看取消但挂着「保存回本地」：底层下载不得被取消，保存必须顺利完成
        let data3 = try Self.makeJpegData(width: 50, height: 50, payloadPad: 5_000)
        let hash3 = try FfiHasher().blake3Hex(of: data3)
        let item3 = TimelineItem(id: hash3, takenAt: Date(), isVideo: false, width: 50, height: 50, bytes: Int64(data3.count), isMine: false)
        let barrier3 = AsyncBarrier()
        h.remote.setBehavior(hash: hash3, .init(data: data3, barrier: barrier3))
        let savingCall = Task { try await h.coordinator.saveToGallery(item: item3, isOnline: true) { _ in } }
        let viewingCall = Task { try await h.coordinator.viewOriginal(for: item3, isOnline: true) { _ in } }
        await h.coordinator.waitForSubscribers(hash: hash3, atLeast: 2)
        await barrier3.waitEntered()
        viewingCall.cancel()
        do { _ = try await viewingCall.value } catch is CancellationError {}
        await barrier3.release()
        let saved3 = try await savingCall.value
        XCTAssertEqual(saved3, .saved)
        XCTAssertEqual(h.remote.downloadCount(for: hash3), 1)
        XCTAssertEqual(h.remote.cancelledCount(for: hash3), 0, "保存订阅仍在，不得中断远端流")

        // 4. SizeGuard 超长 / 截断 / BLAKE3 不符均拒收，桶 4 零脏文件
        let truncatedItem = TimelineItem(id: hash3, takenAt: Date(), isVideo: false, width: 50, height: 50, bytes: 99_999, isMine: false)
        let mismatchHash = Self.hashHex(0x99)
        let mismatchItem = TimelineItem(id: mismatchHash, takenAt: Date(), isVideo: false, width: 50, height: 50, bytes: Int64(data3.count), isMine: false)
        h.remote.setBehavior(hash: mismatchHash, .init(data: data3, overrideReportedHash: mismatchHash))

        // 先构造另一个未保存的截断用例
        let data4 = try Self.makeJpegData(width: 40, height: 40, payloadPad: 2_000)
        let hash4 = try FfiHasher().blake3Hex(of: data4)
        h.remote.setBehavior(hash: hash4, .init(data: data4))
        let badTruncated = TimelineItem(id: hash4, takenAt: Date(), isVideo: false, width: 40, height: 40, bytes: Int64(data4.count + 500), isMine: false)
        let badOversized = TimelineItem(id: hash4, takenAt: Date(), isVideo: false, width: 40, height: 40, bytes: Int64(data4.count - 500), isMine: false)

        for bad in [badTruncated, badOversized, mismatchItem] {
            do {
                _ = try await h.coordinator.viewOriginal(for: bad, isOnline: true) { _ in }
                XCTFail("坏文件（截断/超长/Hash不符）必须拒收")
            } catch let fail as OriginalAssetFailure {
                XCTAssertEqual(fail, .invalidContent)
            }
        }
        _ = truncatedItem
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(at: h.cache.directory(for: .originals), includingPropertiesForKeys: nil).isEmpty)
    }

    // MARK: - INV-4 & INV-5: 存回即直读 (isMine == false)、晋升清桶 (.full vs .addOnly) 与误删自愈

    func test_inv4_and_inv5_saved_direct_read_promote_evict_addonly_and_self_heal() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = try makeHarness(at: dir)

        let imgData = try Self.makeJpegData(width: 60, height: 60, payloadPad: 6_000)
        let hash = try FfiHasher().blake3Hex(of: imgData)
        h.remote.setBehavior(hash: hash, .init(data: imgData))
        let item = TimelineItem(id: hash, takenAt: Date(), isVideo: false, width: 60, height: 60, bytes: Int64(imgData.count), isMine: false)

        // Row 3 -> Row 2：查看原图入桶 4
        let lease1 = try await h.coordinator.viewOriginal(for: item, isOnline: true) { _ in }
        XCTAssertEqual(lease1.origin, .cacheBucket4)
        lease1.release()
        let (stateRow2, row2Lease) = await h.coordinator.preparePage(for: item)
        row2Lease?.release()
        XCTAssertFalse(stateRow2.inSystemGallery)
        XCTAssertEqual(stateRow2.displaySource, .original(.cacheBucket4))
        XCTAssertFalse(stateRow2.showsViewOriginalButton)

        // 0 网络从桶 4 存回本地 -> 升 Row 1 + 晋升清桶（删除桶 4 副本）
        let beforeNet = h.remote.downloadCount(for: hash)
        let outcome = try await h.coordinator.saveToGallery(item: item, isOnline: false) { _ in }
        XCTAssertEqual(outcome, .saved)
        XCTAssertEqual(h.remote.downloadCount(for: hash), beforeNet, "桶 4 命中后保存必须 0 网络")
        XCTAssertTrue(h.cache.keys(in: .originals).isEmpty, ".full 权限存回后必须立即晋升清桶删除桶 4 副本")

        // 断网重进详情页（含 isMine == false）依然 0 网络本机直出且徽章为本机与电脑
        let (stateRow1, row1Lease) = await h.coordinator.preparePage(for: item)
        row1Lease?.release()
        XCTAssertTrue(stateRow1.inSystemGallery)
        XCTAssertEqual(stateRow1.displaySource, .original(.localLibrary))
        XCTAssertFalse(stateRow1.showsViewOriginalButton)

        let offlineShare = try await h.coordinator.prepareSingleShare(item: item, isOnline: false) { _ in }
        XCTAssertEqual(offlineShare.origin, .localLibrary)
        offlineShare.release()

        // 模拟用户在系统相册删除 / 裁剪编辑 -> 触发 Row 4 自愈
        let savedId = try XCTUnwrap(h.savedStore.localIdentifier(for: hash))
        h.reader.setVerifySaved(savedId, .invalidOrEdited)
        let (healedState, healedLease) = await h.coordinator.preparePage(for: item)
        XCTAssertNil(healedLease)
        XCTAssertFalse(healedState.inSystemGallery, "删改自愈后徽章必须刷回仅在电脑")
        XCTAssertEqual(healedState.displaySource, .preview1440, "删改自愈后必须退回 1440")
        XCTAssertTrue(healedState.showsViewOriginalButton, "必须重新露出查看原图按钮")
        XCTAssertNil(h.savedStore.entry(for: hash), "SavedToGalleryStore 脏记录必须已静默抹除")

        // 再次保存可正常重存
        let reSave = try await h.coordinator.saveToGallery(item: item, isOnline: true) { _ in }
        XCTAssertEqual(reSave, .saved)

        // 验证 .addOnly 例外：写入成功但不可读回时，保留桶 4 副本不误删
        let addOnlyData = try Self.makeJpegData(width: 72, height: 72, payloadPad: 5_000)
        let addOnlyHash = try FfiHasher().blake3Hex(of: addOnlyData)
        h.remote.setBehavior(hash: addOnlyHash, .init(data: addOnlyData))
        let addOnlyItem = TimelineItem(id: addOnlyHash, takenAt: Date(), isVideo: false, width: 72, height: 72, bytes: Int64(addOnlyData.count), isMine: false)
        h.reader.access = .addOnly
        _ = try await h.coordinator.saveToGallery(item: addOnlyItem, isOnline: true) { _ in }
        XCTAssertTrue(h.cache.keys(in: .originals).contains(where: { $0.hasPrefix(addOnlyHash) }), ".addOnly 权限下必须保留桶 4 副本")
    }

    // MARK: - INV-6: .notDetermined 0 PhotoKit + iCloud offload

    func test_inv6_not_determined_zero_photokit_and_icloud_offloaded_fallback() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = try makeHarness(at: dir)

        let data = try Self.makeJpegData(width: 48, height: 48, payloadPad: 3_000)
        let hash = try FfiHasher().blake3Hex(of: data)
        try h.savedStore.remember(hash: hash, localIdentifier: "id-nd")
        h.reader.setVerifySaved("id-nd", .ready)
        h.reader.setSavedData("id-nd", data)

        h.reader.access = .notDetermined
        let livenessND = await h.localLibrary.verifyLocalAsset(hash: hash, isVideo: false)
        XCTAssertEqual(livenessND, .permissionBlocked)
        let exportedND = await h.localLibrary.exportOriginal(hash: hash, isVideo: false, expectedBytes: nil, to: dir.appendingPathComponent("out.jpg")) { _ in }
        XCTAssertFalse(exportedND)
        XCTAssertEqual(h.reader.photoKitTouchCount, 0, ".notDetermined 时严禁触发任何 PhotoKit 查询")

        // iCloud 优化存储卸载（isNetworkAccessAllowed = false 判未命中）时回退远端，绝不擦除记录
        h.reader.access = .full
        h.reader.setVerifySaved("id-nd", .offloadedToICloud)
        let livenessCloud = await h.localLibrary.verifyLocalAsset(hash: hash, isVideo: false)
        XCTAssertEqual(livenessCloud, .offloadedToICloud)
        XCTAssertNotNil(h.savedStore.entry(for: hash), "iCloud 仅云端未卸载不算删改，应保留登记并回退电脑")

        h.remote.setBehavior(hash: hash, .init(data: data))
        let item = TimelineItem(id: hash, takenAt: Date(), isVideo: false, width: 48, height: 48, bytes: Int64(data.count), isMine: false)
        let lease = try await h.coordinator.viewOriginal(for: item, isOnline: true) { _ in }
        XCTAssertEqual(lease.origin, .cacheBucket4)
        XCTAssertEqual(h.remote.downloadCount(for: hash), 1)
        lease.release()
    }

    // MARK: - INV-7: 48MP 防 OOM 解码与滑离释放高清纹理

    @MainActor
    func test_inv7_48mp_bounded_decode_and_offscreen_hd_texture_release() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("huge48mp.jpg")
        try Self.makeLargeJpegFile(width: 8064, height: 6048, to: url)
        let dims = try XCTUnwrap(OriginalImageDecoder.inspectDimensions(at: url))
        XCTAssertEqual(dims.pixelWidth, 8064)
        XCTAssertEqual(dims.pixelHeight, 6048)

        let displayImg = try XCTUnwrap(OriginalImageDecoder.decodeForDisplay(url: url, maxPixelSize: 1600))
        let displayMaxPx = max(Int(displayImg.size.width * displayImg.scale), Int(displayImg.size.height * displayImg.scale))
        XCTAssertLessThanOrEqual(displayMaxPx, 1600)

        let regionImg = try XCTUnwrap(
            OriginalImageDecoder.decodeVisibleRegion(
                url: url,
                normalizedRect: CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.25),
                targetViewportPixelSize: CGSize(width: 800, height: 600)
            )
        )
        let regionW = Int(regionImg.size.width * regionImg.scale)
        let regionH = Int(regionImg.size.height * regionImg.scale)
        XCTAssertLessThanOrEqual(max(regionW, regionH), OriginalImageDecoder.maxDecodeEdgeCap)

        // ViewerPageAssetModel 激活解码，离页即刻释放高清纹理与 Bucket 4 protect 锁
        let h = try makeHarness(at: dir)
        let bytes = try Data(contentsOf: url)
        let hash = try FfiHasher().blake3Hex(of: bytes)
        let key = "\(hash).jpg"
        XCTAssertTrue(h.cache.write(bucket: .originals, key: key, data: bytes))
        let item = TimelineItem(id: hash, takenAt: Date(), isVideo: false, width: 8064, height: 6048, bytes: Int64(bytes.count), isMine: false)

        let pageModel = ViewerPageAssetModel(item: item, originals: h.coordinator)
        await pageModel.activate(maxDisplayPixelSize: 1200)
        XCTAssertNotNil(pageModel.hdImage)
        XCTAssertEqual(pageModel.state.displaySource, .original(.cacheBucket4))
        XCTAssertTrue(h.cache.isProtected(key: key))

        pageModel.deactivate()
        XCTAssertNil(pageModel.hdImage, "滑离当前页必须立即释放高清纹理")
        XCTAssertFalse(h.cache.isProtected(key: key), "滑离当前页必须释放 Bucket 4 protect 引用锁")
    }

    // MARK: - INV-9: 实况零偷拉静图 & ZoomableImage 0.2s 轻震长按手感

    @MainActor
    func test_inv9_live_photo_zero_remote_still_download_and_zoomable_long_press() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = try makeHarness(at: dir)

        let clipURL = dir.appendingPathComponent("clip.mov")
        try Data("mov".utf8).write(to: clipURL)
        let stillHash = Self.hashHex(0x61)
        let clipHash = Self.hashHex(0x62)
        let clipRef = LivePhotoMotionClipRef(blobHash: clipHash, offset: 0, length: 3, kind: "live_photo")!
        let liveItem = TimelineItem(id: stillHash, takenAt: Date(), isVideo: false, width: 1200, height: 1600, bytes: 2048, isMine: false, motionClip: clipRef)

        let mockTimeline = MockTimeline()
        mockTimeline.nextClipURL = clipURL
        let mockViewing = MockLivePhotoViewing()

        // 1. 仅电脑态实况（无 L1/L2 静图）：播放实况严禁调用 timeline.original，直接叠 1440 + MOV 秒播
        let playbackRemoteOnly = LivePhotoPlaybackModel(
            item: liveItem,
            timeline: mockTimeline,
            livePhotoViewing: mockViewing,
            existingLocalOriginal: { target in await h.coordinator.existingLocalOriginal(for: target) }
        )
        await playbackRemoteOnly.playAndWait(stillImage: UIImage())
        XCTAssertEqual(mockTimeline.originalCalls, 0, "INV-9：仅电脑态播放实况绝不可偷拉静态原图")
        XCTAssertEqual(mockTimeline.motionClipCalls, 1)
        XCTAssertEqual(mockViewing.synthesizeCalls, 0)
        XCTAssertEqual(playbackRemoteOnly.phase, .playingClip(clipURL))
        playbackRemoteOnly.stop()

        // 2. 已落入桶 4 的实况：只读复用桶 4 静图合成 PHLivePhoto，同样 0 远端静图下载
        let jpegData = try Self.makeJpegData(width: 48, height: 64)
        let realStillHash = try FfiHasher().blake3Hex(of: jpegData)
        XCTAssertTrue(h.cache.write(bucket: .originals, key: "\(realStillHash).jpg", data: jpegData))
        let cachedLiveItem = TimelineItem(id: realStillHash, takenAt: Date(), isVideo: false, width: 48, height: 64, bytes: Int64(jpegData.count), isMine: false, motionClip: clipRef)
        let playbackCached = LivePhotoPlaybackModel(
            item: cachedLiveItem,
            timeline: mockTimeline,
            livePhotoViewing: mockViewing,
            existingLocalOriginal: { target in await h.coordinator.existingLocalOriginal(for: target) }
        )
        await playbackCached.playAndWait(stillImage: UIImage())
        XCTAssertEqual(mockTimeline.originalCalls, 0)
        XCTAssertEqual(mockViewing.synthesizeCalls, 1)
        XCTAssertEqual(playbackCached.phase, .playingSynthesized)
        playbackCached.stop()

        // 3. ZoomableImage 内置 0.2s 长按 + 轻震 + 仅 zoomScale == 1 生效（MediaViewer.swift 不得存在外层 0.25s 长按）
        var hapticCount = 0
        var beganCount = 0
        var endedCount = 0
        let zoomable = ZoomableImage(
            image: UIImage(systemName: "photo") ?? UIImage(),
            onZoom: { _ in },
            supportsLongPressPlayback: true,
            onLongPressBegan: { beganCount += 1 },
            onLongPressEnded: { endedCount += 1 },
            onLongPressHaptic: { hapticCount += 1 }
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIHostingController(rootView: zoomable.frame(width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let scroll = host.view.findFirstSubview(of: UIScrollView.self)
        let unwrappedScroll = try XCTUnwrap(scroll)
        let coordinator = try XCTUnwrap(unwrappedScroll.delegate as? ZoomableImage.Coordinator)
        let longPress = try XCTUnwrap(
            unwrappedScroll.gestureRecognizers?
                .compactMap { $0 as? UILongPressGestureRecognizer }
                .first { $0.name == ZoomableImage.livePhotoLongPressGestureName }
        )
        XCTAssertEqual(longPress.minimumPressDuration, 0.2, accuracy: 0.001)
        XCTAssertTrue(coordinator.gestureRecognizerShouldBegin(longPress))

        let fakeRecognizer = FakeLongPressRecognizer()
        fakeRecognizer.state = .began
        coordinator.handleLongPress(fakeRecognizer)
        XCTAssertEqual(hapticCount, 1)
        XCTAssertEqual(beganCount, 1)
        fakeRecognizer.state = .ended
        coordinator.handleLongPress(fakeRecognizer)
        XCTAssertEqual(endedCount, 1)

        // 放大后拒绝触发长按（与双指缩放零冲突）
        unwrappedScroll.zoomScale = 2.0
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(longPress))
    }

    // MARK: - 余量预检 / 离线与 Reason::NotFound 护栏 / 7 条冻结文案

    func test_preflight_storage_offline_and_reason_not_found_preserves_buckets() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let data = try Self.makeJpegData(width: 64, height: 64, payloadPad: 10_000)
        let hash = try FfiHasher().blake3Hex(of: data)
        let item = TimelineItem(id: hash, takenAt: Date(), isVideo: false, width: 64, height: 64, bytes: Int64(data.count), isMine: false)

        // 1. 余量不足以查看 (bytes + 32 MiB) 与不足以保存 (2*bytes + 32 MiB)
        let headroom = OriginalAssetCoordinator.storageHeadroomBytes
        let mockFreeLock = NSLock()
        var currentFree: Int64 = headroom + Int64(data.count) - 1
        let h = try makeHarness(at: dir, freeBytes: { mockFreeLock.withLock { currentFree } })
        h.remote.setBehavior(hash: hash, .init(data: data))

        do {
            _ = try await h.coordinator.viewOriginal(for: item, isOnline: true) { _ in }
            XCTFail("不足 bytes + 32 MiB 时查看必须拦下")
        } catch let err as OriginalAssetFailure {
            XCTAssertEqual(err, .storageLowForView)
            XCTAssertEqual(err.userMessage(forSave: false), L.s("viewer_original_storage_low"))
        }

        // 刚好满足查看/分享，但不足 2*bytes + 32 MiB -> 查看放行、未落地时保存拦下
        mockFreeLock.withLock { currentFree = headroom + Int64(data.count) }
        do {
            _ = try await h.coordinator.saveToGallery(item: item, isOnline: true) { _ in }
            XCTFail("不足 2*bytes + 32 MiB 时下载保存必须拦下")
        } catch let err as OriginalAssetFailure {
            XCTAssertEqual(err, .storageLowForSave)
            XCTAssertEqual(err.userMessage(forSave: true), L.s("save_storage_low"))
        }

        // 离线前置失败
        mockFreeLock.withLock { currentFree = 10 * 1024 * 1024 * 1024 }
        do {
            _ = try await h.coordinator.viewOriginal(for: item, isOnline: false) { _ in }
            XCTFail("电脑离线且 L1/L2 未命中时必须秒败")
        } catch let err as OriginalAssetFailure {
            XCTAssertEqual(err, .computerOffline)
            XCTAssertEqual(err.userMessage(forSave: false), L.s("viewer_original_computer_offline"))
            XCTAssertEqual(h.remote.totalDownloads(), 0)
        }

        // 2. Reason::NotFound 绝不清空桶 1 / 桶 2 预览缓存
        XCTAssertTrue(h.cache.write(bucket: .thumb256, key: "keep_thumb", data: Data(repeating: 1, count: 200)))
        XCTAssertTrue(h.cache.write(bucket: .large1440, key: "keep_1440", data: Data(repeating: 2, count: 400)))
        let notFoundClient = ProtoClient(transport: FakeCtrlTransport { _, _ in
            try ProtoJSON.encode(Resp(ok: false, error: RespError(code: "NOT_FOUND", reason: "not_found")))
        })
        let liveRemote = LiveRemoteBlobPort(client: { notFoundClient }, fetchBlob: { _, _, _ in "" })
        let nfCoordinator = OriginalAssetCoordinator(
            localLibrary: h.localLibrary,
            cache: h.cache,
            remote: liveRemote,
            media: h.media,
            fetchMotionClip: { _ in nil },
            fetchVideoOriginal: { _, _ in FetchedVideoFile(url: dir, isTemporary: false) }
        )
        do {
            _ = try await nfCoordinator.viewOriginal(for: item, isOnline: true) { _ in }
            XCTFail("Reason::NotFound 必须抛出 .originalUnavailable")
        } catch let err as OriginalAssetFailure {
            XCTAssertEqual(err, .originalUnavailable)
            XCTAssertEqual(err.userMessage(forSave: false), L.s("viewer_original_unavailable"))
        }
        XCTAssertTrue(h.cache.contains(bucket: .thumb256, key: "keep_thumb"), "NotFound 绝不可清空桶 1")
        XCTAssertTrue(h.cache.contains(bucket: .large1440, key: "keep_1440"), "NotFound 绝不可清空桶 2")

        // 3. 验证 PageAssetState 文案与 7 条共享 key 非空
        let sizedState = PageAssetState(hash: hash, inSystemGallery: false, displaySource: .preview1440, loadPhase: .idle, localFileURL: nil, declaredBytes: 4_200_000, isVideo: false)
        let plainState = PageAssetState(hash: hash, inSystemGallery: false, displaySource: .preview1440, loadPhase: .idle, localFileURL: nil, declaredBytes: nil, isVideo: false)
        let loadingState = PageAssetState(hash: hash, inSystemGallery: false, displaySource: .preview1440, loadPhase: .loading(progress: 0.4), localFileURL: nil, declaredBytes: 4_200_000, isVideo: false)
        XCTAssertFalse(sizedState.viewOriginalButtonLabel.isEmpty)
        XCTAssertEqual(plainState.viewOriginalButtonLabel, L.s("viewer_view_original_plain"))
        XCTAssertEqual(loadingState.viewOriginalButtonLabel, L.s("viewer_loading_original"))
    }

    // MARK: - 独立评审回归测试（4 项阻断 + 3 项建议）

    private final class LockBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value
        init(_ initial: Value) { self.storage = initial }
        func get() -> Value { lock.withLock { storage } }
        func set(_ value: Value) { lock.withLock { storage = value } }
        func withLock<R>(_ body: (inout Value) -> R) -> R { lock.withLock { body(&storage) } }
    }

    @MainActor
    private static func pumpMainRunLoopUntil(timeoutSeconds: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private static func viewTreeContainsText(_ value: Any, _ target: String) -> Bool {
        if let s = value as? String, s == target { return true }
        if let key = value as? LocalizedStringKey {
            let mirror = Mirror(reflecting: key)
            if let k = mirror.children.first(where: { $0.label == "key" })?.value as? String, k == target {
                return true
            }
        }
        for child in Mirror(reflecting: value).children {
            if viewTreeContainsText(child.value, target) { return true }
        }
        return false
    }

    private static func findButtonAction(in root: Any, labeled expectedLabel: String) -> (() -> Void)? {
        let typeName = String(describing: type(of: root))
        let mirror = Mirror(reflecting: root)
        if typeName.hasPrefix("Button<"),
           viewTreeContainsText(root, expectedLabel),
           let actionObj = mirror.children.first(where: { $0.label == "action" })?.value {
            let closureVal = Mirror(reflecting: actionObj).children.first(where: { $0.label == "closure" })?.value
            if let fn = closureVal as? (@MainActor () -> Void) {
                return { MainActor.assumeIsolated { fn() } }
            }
            if let fn = closureVal as? (() -> Void) {
                return fn
            }
        }
        for child in mirror.children {
            if let found = findButtonAction(in: child.value, labeled: expectedLabel) {
                return found
            }
        }
        return nil
    }

    func test_block1_disconnect_blocks_new_tasks_drains_single_and_batch_before_disk_cleanup() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = try makeHarness(at: dir)

        let singleData = try Self.makeJpegData(width: 40, height: 40, payloadPad: 3_000)
        let singleHash = try FfiHasher().blake3Hex(of: singleData)
        let singleItem = TimelineItem(id: singleHash, takenAt: Date(), isVideo: false, width: 40, height: 40, bytes: Int64(singleData.count), isMine: false)

        let batchData = try Self.makeJpegData(width: 44, height: 44, payloadPad: 3_200)
        let batchHash = try FfiHasher().blake3Hex(of: batchData)
        let batchItem = TimelineItem(id: batchHash, takenAt: Date(), isVideo: false, width: 44, height: 44, bytes: Int64(batchData.count), isMine: false)

        let blockedData = try Self.makeJpegData(width: 48, height: 48, payloadPad: 3_400)
        let blockedHash = try FfiHasher().blake3Hex(of: blockedData)
        let blockedItem = TimelineItem(id: blockedHash, takenAt: Date(), isVideo: false, width: 48, height: 48, bytes: Int64(blockedData.count), isMine: false)

        let singleBarrier = AsyncBarrier()
        let singlePostCancel = AsyncBarrier()
        let batchBarrier = AsyncBarrier()
        let batchPostCancel = AsyncBarrier()

        // 即使被取消后的单图下载仍继续吐出字节（finishIgnoringCancel: true），generation 锁也必须拦截写入桶 4
        h.remote.setBehavior(
            hash: singleHash,
            .init(data: singleData, barrier: singleBarrier, postCancelExitBarrier: singlePostCancel, finishIgnoringCancel: true)
        )
        h.remote.setBehavior(
            hash: batchHash,
            .init(data: batchData, barrier: batchBarrier, postCancelExitBarrier: batchPostCancel)
        )
        h.remote.setBehavior(hash: blockedHash, .init(data: blockedData))

        try h.savedStore.remember(hash: "0000old", localIdentifier: "old-gallery-id")
        XCTAssertTrue(h.cache.write(bucket: .originals, key: "stale_old.jpg", data: Data(repeating: 0x22, count: 128)))

        let singleTask = Task {
            try await h.coordinator.viewOriginal(for: singleItem, isOnline: true) { _ in }
        }
        let batchTask = Task {
            await h.coordinator.saveBatch(items: [batchItem], isOnline: true, maxConcurrency: 1) { _, _ in }
        }

        await singleBarrier.waitEntered()
        await batchBarrier.waitEntered()

        let cleanupRan = LockBox(false)
        let savedFileURL = dir.appendingPathComponent("storage", isDirectory: true).appendingPathComponent(SavedToGalleryStore.fileName)
        let disconnectTask = Task {
            await h.coordinator.shutdownAndDrainForDisconnect {
                cleanupRan.set(true)
                h.cache.clearAll()
                try? FileManager.default.removeItem(at: savedFileURL)
                h.localLibrary.invalidateAll()
            }
        }

        // 等待两条在途任务真正收到取消并进入收尾退出门闩
        await singlePostCancel.waitEntered()
        await batchPostCancel.waitEntered()

        XCTAssertFalse(cleanupRan.get(), "在途单图与批量任务未完全退出前，绝不可提前执行磁盘删除与账本清理")

        // 关停窗口内新提交的单图与批量请求必须被互斥拦截且 0 远端请求
        do {
            _ = try await h.coordinator.viewOriginal(for: blockedItem, isOnline: true) { _ in }
            XCTFail("关停窗口内新单图请求必须立即失败")
        } catch is CancellationError {
            // 预期路径
        }
        let blockedBatch = await h.coordinator.saveBatch(items: [blockedItem], isOnline: true, maxConcurrency: 1) { _, _ in }
        XCTAssertEqual(blockedBatch.saved, 0)
        XCTAssertEqual(blockedBatch.failed, 1)
        XCTAssertEqual(h.remote.downloadCount(for: blockedHash), 0, "关停窗口内绝不可放行新的远端拉取")

        await singlePostCancel.release()
        await batchPostCancel.release()

        await disconnectTask.value
        _ = await singleTask.result
        _ = await batchTask.value

        XCTAssertTrue(cleanupRan.get(), "在途任务排空退出后必须执行独立清理闭包")
        XCTAssertTrue(h.cache.keys(in: .originals).isEmpty, "断连后旧电脑收尾写回绝不可回灌桶 4")
        XCTAssertTrue(h.savedStore.allEntries().isEmpty, "断连清理必须清空 saved_to_gallery.json")

        // 关停完成后重置可用，下一轮可正常拉新电脑原图
        let freshLease = try await h.coordinator.viewOriginal(for: blockedItem, isOnline: true) { _ in }
        XCTAssertEqual(freshLease.origin, .cacheBucket4)
        freshLease.release()
    }

    func test_block2_local_library_persist_failure_does_not_diverge_memory_from_disk() async throws {
        guard geteuid() != 0 else {
            throw XCTSkip("root 进程忽略 POSIX 0o555 目录只读权限限制")
        }
        let dir = try Self.makeTempDir()
        let savedDir = dir.appendingPathComponent("saved-readonly", isDirectory: true)
        let storageDir = dir.appendingPathComponent("storage", isDirectory: true)
        try FileManager.default.createDirectory(at: savedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        defer {
            _ = try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: savedDir.path)
            try? FileManager.default.removeItem(at: dir)
        }

        let orderStore = try makeOrderStore(at: storageDir)
        let savedStore = SavedToGalleryStore(directory: savedDir)
        let reader = MockLocalReader()
        reader.access = .full
        let localLibrary = LocalFirstOriginals(
            reader: reader,
            loadIndex: { LocalSourceIndex.read(from: orderStore) },
            orderStore: orderStore,
            savedStore: savedStore
        )

        let hashA = Self.hashHex(0xB1)
        let hashB = Self.hashHex(0xB2)

        // 1. 写盘失败时 recordSavedToGallery 必须抛错，且内存索引保持未污染
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: savedDir.path)
        XCTAssertThrowsError(try localLibrary.recordSavedToGallery(hash: hashA, localIdentifier: "id-fail"))
        XCTAssertNil(savedStore.entry(for: hashA))
        XCTAssertFalse(localLibrary.hasIndexedEntry(hash: hashA))
        let livenessFail = await localLibrary.verifyLocalAsset(hash: hashA, isVideo: false)
        XCTAssertEqual(livenessFail, .notIndexed)

        // 2. 恢复写权限并成功落盘一条有效记录
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: savedDir.path)
        try localLibrary.recordSavedToGallery(hash: hashB, localIdentifier: "id-ok")
        reader.setVerifySaved("id-ok", .ready)
        XCTAssertEqual(savedStore.localIdentifier(for: hashB), "id-ok")
        let livenessReady = await localLibrary.verifyLocalAsset(hash: hashB, isVideo: false)
        XCTAssertEqual(livenessReady, .localReady(.savedToGallery(localIdentifier: "id-ok")))

        // 3. 再次锁只读：invalidate / unbindDeletedAssets / healInvalidSavedRecord 写盘失败都不可先改内存造成分叉
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: savedDir.path)
        XCTAssertThrowsError(try localLibrary.invalidate(hashes: [hashB]))
        XCTAssertEqual(savedStore.localIdentifier(for: hashB), "id-ok")
        XCTAssertTrue(localLibrary.hasIndexedEntry(hash: hashB))
        let stillReadyAfterInvalidateFail = await localLibrary.verifyLocalAsset(hash: hashB, isVideo: false)
        XCTAssertEqual(stillReadyAfterInvalidateFail, .localReady(.savedToGallery(localIdentifier: "id-ok")))

        XCTAssertThrowsError(try localLibrary.unbindDeletedAssets(hashes: [hashB], markOrdersSourceMissing: true))
        XCTAssertEqual(savedStore.localIdentifier(for: hashB), "id-ok")
        XCTAssertTrue(localLibrary.hasIndexedEntry(hash: hashB))

        // 自愈写盘失败时同样保留内存记录，等待后续恢复写权限后重试抹除
        reader.setVerifySaved("id-ok", .invalidOrEdited)
        let firstVerify = await localLibrary.verifyLocalAsset(hash: hashB, isVideo: false)
        XCTAssertEqual(firstVerify, .invalidOrEdited)
        XCTAssertEqual(savedStore.localIdentifier(for: hashB), "id-ok")
        XCTAssertTrue(localLibrary.hasIndexedEntry(hash: hashB), "磁盘抹除失败时绝不可提前丢失内存去重索引")

        // 4. 恢复写权限后再次验证/解绑 -> 磁盘与内存同步一致性清除
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: savedDir.path)
        let retryHeal = await localLibrary.verifyLocalAsset(hash: hashB, isVideo: false)
        XCTAssertEqual(retryHeal, .invalidOrEdited)
        XCTAssertNil(savedStore.entry(for: hashB))
        XCTAssertFalse(localLibrary.hasIndexedEntry(hash: hashB))
    }

    func test_block3_oversized_all_subscribers_cancelled_and_save_exit_reclaim_session_slot() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let tinyQuota = ThreeBucketQuota(
            totalBytes: 1_000,
            thumb256Bytes: 350,
            large1440Bytes: 250,
            videoSegmentsBytes: 200,
            originalsBytes: 200
        )
        let h = try makeHarness(at: dir, quota: tinyQuota)

        // Part A: 超桶巨图全订阅者取消（即使流本身完成并写出超大文件）必须由 buildLease 立即回收 sessionSlot 与 shareRoot 文件
        let bigA = try Self.makeJpegData(width: 48, height: 48, payloadPad: 500)
        XCTAssertGreaterThan(Int64(bigA.count), tinyQuota.originalsBytes)
        let hashA = try FfiHasher().blake3Hex(of: bigA)
        let itemA = TimelineItem(id: hashA, takenAt: Date(), isVideo: false, width: 48, height: 48, bytes: Int64(bigA.count), isMine: false)

        let dlBarrier = AsyncBarrier()
        let postCancel = AsyncBarrier()
        h.remote.setBehavior(
            hash: hashA,
            .init(data: bigA, barrier: dlBarrier, postCancelExitBarrier: postCancel, finishIgnoringCancel: true)
        )

        let cancelledViewer = Task {
            try await h.coordinator.viewOriginal(for: itemA, isOnline: true) { _ in }
        }
        await dlBarrier.waitEntered()
        cancelledViewer.cancel()
        await postCancel.waitEntered()
        await postCancel.release()

        do {
            let lease = try await cancelledViewer.value
            lease.release()
            XCTFail("取消的订阅者不应拿到可用租约")
        } catch is CancellationError {
            // 预期路径
        }
        await h.coordinator.awaitFlightCleanup(hash: hashA)

        let shareFilesAfterCancel = (try? FileManager.default.contentsOfDirectory(at: h.shareDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(shareFilesAfterCancel.isEmpty, "全订阅者取消后超桶巨图 buildLease 释放必须立即清理 shareRoot 文件，实际残留: \(shareFilesAfterCancel)")
        XCTAssertNil(h.coordinator.initialState(for: itemA).localFileURL)

        // Part B: 巨图被 viewer 与后台保存共享；当 viewer 提前退场且保存最终结束退出后，必须立刻核对并回收无人引用巨图槽
        let bigB = try Self.makeJpegData(width: 52, height: 52, payloadPad: 540)
        let hashB = try FfiHasher().blake3Hex(of: bigB)
        let itemB = TimelineItem(id: hashB, takenAt: Date(), isVideo: false, width: 52, height: 52, bytes: Int64(bigB.count), isMine: false)
        h.remote.setBehavior(hash: hashB, .init(data: bigB))

        var viewerLease: OriginalAssetLease? = try await h.coordinator.viewOriginal(for: itemB, isOnline: true) { _ in }
        XCTAssertEqual(viewerLease?.origin, .sessionBypass)

        let saveBarrier = AsyncBarrier()
        h.media.saveBarrier = saveBarrier
        h.reader.access = .addOnly
        let saveTask = Task {
            try await h.coordinator.saveToGallery(item: itemB, isOnline: true) { _ in }
        }
        await saveBarrier.waitEntered()

        // 在后台保存仍在进行时释放 viewer 租约：此时 saveTask 仍持有巨图，不可提前误删磁盘文件
        viewerLease?.release()
        viewerLease = nil
        let duringSaveFiles = (try? FileManager.default.contentsOfDirectory(at: h.shareDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertEqual(duringSaveFiles.count, 1, "保存仍在使用巨图槽时绝不可提前删除文件")

        await saveBarrier.release()
        let saveOutcome = try await saveTask.value
        XCTAssertEqual(saveOutcome, .saved)

        let afterSaveFiles = (try? FileManager.default.contentsOfDirectory(at: h.shareDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(afterSaveFiles.isEmpty, "保存任务退出后必须立即回收无人引用的超桶巨图文件，实际残留: \(afterSaveFiles)")
        XCTAssertNil(h.coordinator.initialState(for: itemB).localFileURL)

        // Part C: 通过 `verifyFileHash` 在 `Task.checkCancellation()` 之后停住窗口，精确复现全部订阅者取消但流已完成落位 `registerSessionSlot` 的竞态：
        // 若缺少构建期 `buildLease`，`deliveredCount == 0` 后 `sessionSlot` 与磁盘文件将永久泄漏
        let dirC = dir.appendingPathComponent("race-c", isDirectory: true)
        try FileManager.default.createDirectory(at: dirC, withIntermediateDirectories: true)
        let bigC = try Self.makeJpegData(width: 56, height: 56, payloadPad: 560)
        let hashC = try FfiHasher().blake3Hex(of: bigC)
        let itemC = TimelineItem(id: hashC, takenAt: Date(), isVideo: false, width: 56, height: 56, bytes: Int64(bigC.count), isMine: false)
        let enteredVerifySem = DispatchSemaphore(value: 0)
        let proceedVerifySem = DispatchSemaphore(value: 0)
        let hC = try makeHarness(at: dirC, quota: tinyQuota, verifyHash: { url in
            let digest = try FfiHasher().blake3Hex(ofFileAt: url)
            if digest.lowercased() == hashC.lowercased() {
                enteredVerifySem.signal()
                _ = proceedVerifySem.wait(timeout: .now() + 5)
            }
            return digest
        })
        defer { hC.orderStore.close() }
        hC.remote.setBehavior(hash: hashC, .init(data: bigC))

        let raceViewer = Task {
            try await hC.coordinator.viewOriginal(for: itemC, isOnline: true) { _ in }
        }
        await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                enteredVerifySem.wait()
                cont.resume()
            }
        }
        raceViewer.cancel()
        _ = await raceViewer.result
        proceedVerifySem.signal()
        await hC.coordinator.awaitFlightCleanup(hash: hashC)

        let shareFilesAfterRace = (try? FileManager.default.contentsOfDirectory(at: hC.shareDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(shareFilesAfterRace.isEmpty, "流完成瞬间全订阅者已取消时，buildLease 必须立即回收超桶巨图，实际残留: \(shareFilesAfterRace)")
        XCTAssertNil(hC.coordinator.initialState(for: itemC).localFileURL)
    }

    @MainActor
    func test_block4_preview_failure_still_mounts_view_original_button_and_loads_original() async throws {
        let dir = try Self.makeTempDir()
        let h = try makeHarness(at: dir)
        defer {
            h.orderStore.close()
            try? FileManager.default.removeItem(at: dir)
        }

        let jpegData = try Self.makeJpegData(width: 96, height: 72, payloadPad: 4_000)
        let hash = try FfiHasher().blake3Hex(of: jpegData)
        h.remote.setBehavior(hash: hash, .init(data: jpegData))
        let item = TimelineItem(id: hash, takenAt: Date(), isVideo: false, width: 96, height: 72, bytes: Int64(jpegData.count), isMine: false)

        let timeline = MockTimeline()
        timeline.thumbnailError = NSError(domain: "test", code: 500)
        let thumbFailedExp = expectation(description: "缩略图/预览加载触发并失败")
        thumbFailedExp.assertForOverFulfill = false
        timeline.onThumbnailCalled = { thumbFailedExp.fulfill() }

        let viewer = MediaViewer(
            session: ViewerSession(items: [item], start: 0),
            timeline: timeline,
            media: h.media,
            originals: h.coordinator,
            isOnline: true
        )

        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: AnyView(viewer))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        defer {
            host.willMove(toParent: nil)
            window.rootViewController = nil
            window.isHidden = true
        }

        await fulfillment(of: [thumbFailedExp], timeout: 5.0)
        XCTAssertNil(host.view.findFirstSubview(of: ZoomableImage.FitScrollView.self), "缩略图失败且未加载原图前不应挂载 ZoomableImage 舞台")

        let assetModel = ViewerPageAssetModel(item: item, originals: h.coordinator)
        await assetModel.activate(maxDisplayPixelSize: 2560)
        XCTAssertEqual(assetModel.state.displaySource, .preview1440)
        XCTAssertTrue(assetModel.state.showsViewOriginalButton)

        let expectedErrorText = L.s("photos_unreachable")
        let expectedCompactOriginalText = ViewerPresentationProjection.dockOriginalLabel(for: assetModel.state)
        let loadedExp = expectation(description: "点击查看原图并加载完成")

        let stageWhenPreviewFailed = ViewerPhotoStageView(
            item: item,
            active: true,
            isOnline: true,
            hasOriginalsCoordinator: true,
            previewImage: nil,
            hdImage: assetModel.hdImage,
            photoError: "preview failed",
            photoRejected: false,
            pageState: assetModel.state
        )

        let bottomBarBeforeLoad = ViewerBottomInfoBar(
            item: item,
            onLocalDevice: false,
            releasableBytes: 0,
            hasOriginalsCoordinator: true,
            pageState: assetModel.state,
            isOnline: true,
            onRequestOriginal: {
                Task { @MainActor in
                    await assetModel.requestViewOriginal(isOnline: true, maxDisplayPixelSize: 2560)
                    loadedExp.fulfill()
                }
            }
        )

        XCTAssertTrue(Self.viewTreeContainsText(stageWhenPreviewFailed.body, expectedErrorText), "缩略图失败时仍必须渲染错误占位文案")
        let tapViewOriginal = try XCTUnwrap(
            Self.findButtonAction(in: bottomBarBeforeLoad.body, labeled: expectedCompactOriginalText),
            "缩略图/预览加载失败时底部轻信息条必须依然挂载并激活紧凑原图入口"
        )
        tapViewOriginal()

        await fulfillment(of: [loadedExp], timeout: 5.0)
        XCTAssertEqual(assetModel.state.displaySource, .original(.cacheBucket4))
        XCTAssertNotNil(assetModel.hdImage)
        XCTAssertEqual(h.remote.downloadCount(for: hash), 1)

        let stageAfterLoaded = ViewerPhotoStageView(
            item: item,
            active: true,
            isOnline: true,
            hasOriginalsCoordinator: true,
            previewImage: nil,
            hdImage: assetModel.hdImage,
            photoError: "preview failed",
            photoRejected: false,
            pageState: assetModel.state
        )
        let bottomBarAfterLoad = ViewerBottomInfoBar(
            item: item,
            onLocalDevice: false,
            releasableBytes: 0,
            hasOriginalsCoordinator: true,
            pageState: assetModel.state,
            isOnline: true,
            onRequestOriginal: {}
        )
        XCTAssertFalse(Self.viewTreeContainsText(stageAfterLoaded.body, expectedErrorText), "原图就绪后必须撤下错误占位")
        XCTAssertNil(Self.findButtonAction(in: bottomBarAfterLoad.body, labeled: expectedCompactOriginalText), "原图已展示后底部轻信息条必须隐藏紧凑原图入口")

        host.rootView = AnyView(stageAfterLoaded.frame(width: 390, height: 844))
        XCTAssertTrue(Self.pumpMainRunLoopUntil(timeoutSeconds: 3.0) {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            return host.view.findFirstSubview(of: ZoomableImage.FitScrollView.self)?.findFirstSubview(of: UIImageView.self)?.image != nil
        }, "即使缩略图失败，加载原图后也必须在 ZoomableImage 舞台真实渲染高清原图")
    }

    func test_suggestion5_authorized_folder_origin_does_not_mark_in_system_gallery() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = try makeHarness(at: dir)

        let data = try Self.makeJpegData(width: 64, height: 64, payloadPad: 3_600)
        let hash = try FfiHasher().blake3Hex(of: data)
        let folderMediaId = "folder:folder-src-1:opaque-item-9"
        let row = try h.orderStore.insert(NewOrder(
            mediaId: folderMediaId,
            sourceVersion: "v1",
            bucketId: "folder",
            contentHash: hash,
            state: .transferring,
            pairingId: "pair-1"
        ))
        XCTAssertTrue(try h.orderStore.transition(row.id, expected: [.transferring], to: .confirmed))

        h.reader.backedUpVerifyStates[folderMediaId] = .ready
        h.reader.backedUpData[folderMediaId] = data
        // 即使系统相册权限为 .notDetermined，已授权目录原图也应直读且标记为 .localFolder（非系统相册）
        h.reader.access = .notDetermined
        h.localLibrary.notifyLibraryChanged()

        XCTAssertTrue(h.localLibrary.hasIndexedEntry(hash: hash))
        XCTAssertFalse(h.localLibrary.hasSystemGalleryEntry(hash: hash), "授权目录来源绝不可误标 hasSystemGalleryEntry")

        let item = TimelineItem(id: hash, takenAt: Date(), isVideo: false, width: 64, height: 64, bytes: Int64(data.count), isMine: true)
        let initState = h.coordinator.initialState(for: item)
        XCTAssertFalse(initState.inSystemGallery)

        let (preparedState, lease) = await h.coordinator.preparePage(for: item)
        XCTAssertFalse(preparedState.inSystemGallery, "授权目录原图展示时 inSystemGallery 必须为 false")
        XCTAssertEqual(preparedState.displaySource, .original(.localFolder))
        XCTAssertEqual(preparedState.loadPhase, .ready(.localFolder))
        XCTAssertFalse(preparedState.showsViewOriginalButton)
        XCTAssertEqual(lease?.origin, .localFolder)
        lease?.release()

        let reuseLease = await h.coordinator.existingLocalOriginal(for: item)
        XCTAssertEqual(reuseLease?.origin, .localFolder)
        reuseLease?.release()

        let shareLease = try await h.coordinator.prepareSingleShare(item: item, isOnline: false) { _ in }
        XCTAssertEqual(shareLease.origin, .localFolder)
        shareLease.release()

        XCTAssertEqual(h.remote.totalDownloads(), 0)
    }

    func test_suggestion6_emit_state_changes_fires_after_lease_release_and_bucket4_eviction() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = try makeHarness(at: dir)

        let data = try Self.makeJpegData(width: 56, height: 56, payloadPad: 4_500)
        let hash = try FfiHasher().blake3Hex(of: data)
        let item = TimelineItem(id: hash, takenAt: Date(), isVideo: false, width: 56, height: 56, bytes: Int64(data.count), isMine: false)
        h.remote.setBehavior(hash: hash, .init(data: data))

        let viewLease = try await h.coordinator.viewOriginal(for: item, isOnline: true) { _ in }
        XCTAssertEqual(viewLease.origin, .cacheBucket4)
        viewLease.release()
        XCTAssertFalse(h.cache.keys(in: .originals).isEmpty)

        let snapshots = LockBox<[[String]]>([])
        let token = h.coordinator.observeStateChanges { [cache = h.cache] changed in
            if changed.contains(hash) {
                snapshots.withLock { $0.append(cache.keys(in: .originals)) }
            }
        }
        defer { h.coordinator.removeStateObserver(token) }

        let outcome = try await h.coordinator.saveToGallery(item: item, isOnline: false) { _ in }
        XCTAssertEqual(outcome, .saved)

        let observed = snapshots.get()
        XCTAssertFalse(observed.isEmpty, "保存完成后必须触发状态变更通知")
        XCTAssertEqual(observed.last, [], "INV-3：emitStateChanges 必须在 lease.release + promoteAndEvictBucket4 之后触发，确保观察者触发瞬间桶 4 已清")
        XCTAssertTrue(h.cache.keys(in: .originals).isEmpty)
    }

    @MainActor
    func test_suggestion7_zoomable_image_resets_zoom_and_long_press_on_inactive() throws {
        var beganCount = 0
        var endedCount = 0
        var zoomCallbacks: [Bool] = []
        let img = UIImage(systemName: "photo") ?? UIImage()

        let activeView = ZoomableImage(
            image: img,
            onZoom: { zoomCallbacks.append($0) },
            active: true,
            supportsLongPressPlayback: true,
            onLongPressBegan: { beganCount += 1 },
            onLongPressEnded: { endedCount += 1 },
            onLongPressHaptic: {}
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIHostingController(rootView: activeView.frame(width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let scroll = try XCTUnwrap(host.view.findFirstSubview(of: UIScrollView.self))
        let coordinator = try XCTUnwrap(scroll.delegate as? ZoomableImage.Coordinator)
        let longPress = try XCTUnwrap(
            scroll.gestureRecognizers?
                .compactMap { $0 as? UILongPressGestureRecognizer }
                .first { $0.name == ZoomableImage.livePhotoLongPressGestureName }
        )

        // 1. 激活状态起播长按并切换到放大偏移
        let fakeRecognizer = FakeLongPressRecognizer()
        fakeRecognizer.state = .began
        coordinator.handleLongPress(fakeRecognizer)
        XCTAssertEqual(beganCount, 1)

        // 直接离开当前页（active: false）须清理正在进行的缩放与长按状态
        scroll.setZoomScale(2.5, animated: false)
        scroll.contentOffset = CGPoint(x: 36, y: 48)
        scroll.isScrollEnabled = true
        zoomCallbacks.removeAll()

        let inactiveView = ZoomableImage(
            image: img,
            onZoom: { zoomCallbacks.append($0) },
            active: false,
            supportsLongPressPlayback: true,
            onLongPressBegan: { beganCount += 1 },
            onLongPressEnded: { endedCount += 1 },
            onLongPressHaptic: {}
        )
        host.rootView = inactiveView.frame(width: 390, height: 844)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        XCTAssertTrue(Self.pumpMainRunLoopUntil(timeoutSeconds: 2.0) {
            zoomCallbacks.contains(false)
        }, "切离当前页必须派发一次 onZoom(false) 重置信号")

        XCTAssertEqual(scroll.zoomScale, 1.0, accuracy: 0.001, "切离当前页必须归零 zoomScale")
        XCTAssertEqual(scroll.contentOffset, .zero, "切离当前页必须归零 contentOffset")
        XCTAssertFalse(scroll.isScrollEnabled, "切离当前页后须关闭 UIScrollView 内部滚动")
        XCTAssertEqual(zoomCallbacks, [false], "重设过程中不可重复触发多余的 onZoom 回调")

        // 重新切回放大前的激活页，确认长按播放重置后无残留锁死可再次起播
        endedCount = 0
        host.rootView = ZoomableImage(
            image: img,
            onZoom: { zoomCallbacks.append($0) },
            active: true,
            supportsLongPressPlayback: true,
            onLongPressBegan: { beganCount += 1 },
            onLongPressEnded: { endedCount += 1 },
            onLongPressHaptic: {}
        ).frame(width: 390, height: 844)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        fakeRecognizer.state = .began
        coordinator.handleLongPress(fakeRecognizer)
        XCTAssertEqual(beganCount, 2, "重新切回激活页后长按实况必须可正常重新起播")
        // 再次置为 inactive 验证在未放大仅长按中切页同样能触发 onLongPressEnded
        host.rootView = inactiveView.frame(width: 390, height: 844)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        XCTAssertTrue(Self.pumpMainRunLoopUntil(timeoutSeconds: 2.0) {
            endedCount == 1
        }, "实况长按播放中途切离当前页必须触发一次 onLongPressEnded 收起播片")
    }

    // MARK: - PR #2353 12 条 CodeRabbit 意见回归测试

    private struct StubPhotoAuth: PhotoAuthorizationProviding {
        let level: PhotoAccessLevel
        func currentLevel() -> PhotoAccessLevel { level }
        func requestFullAccess() async -> PhotoAccessLevel { level }
    }

    private struct EmptyPhotoLibraryReader: PhotoLibraryReading {
        func collections() -> [LibraryCollection] { [] }
        func summary(ofCollection id: String) -> CollectionSummary? { nil }
        func assetIdentifiers(inCollection id: String) -> [String]? { [] }
        func assetIdentifiers(inCollection id: String, among assetIds: [String]) -> [String]? { [] }
        func userAlbumIdentifiers(containing assetIds: [String]) -> [String: [String]] { [:] }
    }

    func test_thread1_live_media_separates_photokit_failure_from_index_failure_without_duplicate_creation() async throws {
        guard geteuid() != 0 else {
            throw XCTSkip("root 进程忽略 POSIX 0o555 目录只读权限限制")
        }
        let dir = try Self.makeTempDir()
        let savedDir = dir.appendingPathComponent("saved-readonly", isDirectory: true)
        let storageDir = dir.appendingPathComponent("storage", isDirectory: true)
        let cachesRoot = dir.appendingPathComponent("caches", isDirectory: true)
        let shareDir = dir.appendingPathComponent("share", isDirectory: true)
        let batchShareDir = dir.appendingPathComponent("batch", isDirectory: true)
        try FileManager.default.createDirectory(at: savedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cachesRoot, withIntermediateDirectories: true)
        let orderStore = try makeOrderStore(at: storageDir)
        defer {
            _ = try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: savedDir.path)
            orderStore.close()
            try? FileManager.default.removeItem(at: dir)
        }

        let cache = ThreeBucketCache(cachesRoot: cachesRoot, availableBytes: { 10 * 1024 * 1024 * 1024 })
        let savedStore = SavedToGalleryStore(directory: savedDir)
        let reader = MockLocalReader()
        reader.access = .full
        let localLibrary = LocalFirstOriginals(
            reader: reader,
            loadIndex: { LocalSourceIndex.read(from: orderStore) },
            orderStore: orderStore,
            savedStore: savedStore
        )

        let photoCalls = LockBox(0)
        let liveCalls = LockBox(0)
        let failPhotoKit = LockBox(false)
        let existingIds = LockBox<Set<String>>([])
        let nextCounter = LockBox(0)

        let media = LiveMediaLibrary(
            scopeStore: { BackupScopeStore(directory: storageDir, daemonNodeId: nil, logger: NoopLogger()) },
            auth: StubPhotoAuth(level: .full),
            library: EmptyPhotoLibraryReader(),
            savedStore: { savedStore },
            photoSaver: { url, _ in
                if failPhotoKit.get() {
                    throw NSError(domain: "PhotoKit", code: 42)
                }
                let data = try Data(contentsOf: url)
                let newIndex = nextCounter.withLock { c -> Int in c += 1; return c }
                let newId = photoCalls.withLock { count -> String in
                    count += 1
                    return "ph-\(newIndex)"
                }
                reader.setVerifySaved(newId, .ready)
                reader.setSavedData(newId, data)
                _ = existingIds.withLock { $0.insert(newId) }
                return newId
            },
            livePhotoSaver: { stillURL, _ in
                if failPhotoKit.get() {
                    throw NSError(domain: "PhotoKit", code: 43)
                }
                let data = try Data(contentsOf: stillURL)
                let newIndex = nextCounter.withLock { c -> Int in c += 1; return c }
                let newId = liveCalls.withLock { count -> String in
                    count += 1
                    return "ph-live-\(newIndex)"
                }
                reader.setVerifySaved(newId, .ready)
                reader.setSavedData(newId, data)
                _ = existingIds.withLock { $0.insert(newId) }
                return newId
            },
            assetExists: { id in existingIds.get().contains(id) },
            localLibrary: localLibrary
        )

        let remote = MockRemoteBlobPort()
        let coord = OriginalAssetCoordinator(
            localLibrary: localLibrary,
            cache: cache,
            remote: remote,
            media: media,
            fetchMotionClip: { _ in nil },
            fetchVideoOriginal: { _, _ in FetchedVideoFile(url: dir, isTemporary: false) },
            freeBytes: { 10 * 1024 * 1024 * 1024 },
            shareRoot: shareDir,
            batchShareRoot: batchShareDir
        )

        let imgA = try Self.makeJpegData(width: 48, height: 48, payloadPad: 4_000)
        let hashA = try FfiHasher().blake3Hex(of: imgA)
        let itemA = TimelineItem(id: hashA, takenAt: Date(), isVideo: false, width: 48, height: 48, bytes: Int64(imgA.count), isMine: false)
        remote.setBehavior(hash: hashA, .init(data: imgA))

        // 1. PhotoKit 本身失败 -> 向上抛错，不留 pending 标识
        failPhotoKit.set(true)
        do {
            _ = try await coord.saveToGallery(item: itemA, isOnline: true) { _ in }
            XCTFail("PhotoKit 写入失败时必须上报保存失败")
        } catch {
            // 预期抛出错误
        }
        failPhotoKit.set(false)

        // 2. PhotoKit 成功但 saved_to_gallery.json 目录只读 -> 返回 .savedPendingIndex 且不淘汰桶 4
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: savedDir.path)
        let firstOutcome = try await coord.saveToGallery(item: itemA, isOnline: true) { _ in }
        XCTAssertEqual(firstOutcome, .savedPendingIndex(localIdentifier: "ph-1"))
        XCTAssertEqual(photoCalls.get(), 1)
        XCTAssertTrue(cache.contains(bucket: .originals, key: "\(hashA).jpg"), "索引未落盘前绝不能提前删除桶 4 原图")

        // 再次点击保存（索引仍只读）-> 严禁再调用 photoSaver 建重复资产
        let secondRetry = try await coord.saveToGallery(item: itemA, isOnline: true) { _ in }
        XCTAssertEqual(secondRetry, .savedPendingIndex(localIdentifier: "ph-1"))
        XCTAssertEqual(photoCalls.get(), 1, "补写索引阶段绝不能再次创建 PhotoKit 资源")

        // 3. 恢复可写并重试保存 -> 补写索引、0 次 PhotoKit 创建、完成晋升清桶
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: savedDir.path)
        let committedOutcome = try await coord.saveToGallery(item: itemA, isOnline: true) { _ in }
        XCTAssertEqual(committedOutcome, .alreadyExists)
        XCTAssertEqual(photoCalls.get(), 1, "重试只应补写本地索引，不得再次调用 PhotoKit")
        XCTAssertEqual(savedStore.localIdentifier(for: hashA), "ph-1")
        XCTAssertFalse(cache.contains(bucket: .originals, key: "\(hashA).jpg"))

        // 4. 若用户从系统相册删掉了 pending 资源 -> 重试会检测到不再存在并重建一次
        let imgB = try Self.makeJpegData(width: 52, height: 52, payloadPad: 4_200)
        let hashB = try FfiHasher().blake3Hex(of: imgB)
        let itemB = TimelineItem(id: hashB, takenAt: Date(), isVideo: false, width: 52, height: 52, bytes: Int64(imgB.count), isMine: false)
        let fileB = dir.appendingPathComponent("b.jpg")
        try imgB.write(to: fileB)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: savedDir.path)
        let livePending = try await media.saveLivePhotoToGallery(stillImageURL: fileB, pairedVideoURL: fileB, hash: itemB.id)
        XCTAssertEqual(livePending, .savedPendingIndex(localIdentifier: "ph-live-2"))
        XCTAssertEqual(liveCalls.get(), 1)

        _ = existingIds.withLock { $0.remove("ph-live-2") }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: savedDir.path)
        let recreated = try await media.saveLivePhotoToGallery(stillImageURL: fileB, pairedVideoURL: fileB, hash: itemB.id)
        XCTAssertEqual(recreated, .saved)
        XCTAssertEqual(liveCalls.get(), 2)
        XCTAssertEqual(savedStore.localIdentifier(for: hashB), "ph-live-3")
    }

    func test_thread2_live_timeline_motion_clip_verifies_paired_video_size_and_blake3_before_offline_hit() async throws {
        LiveTimeline.clearShareDir()
        let dir = try Self.makeTempDir()
        defer {
            LiveTimeline.clearShareDir()
            try? FileManager.default.removeItem(at: dir)
        }
        let storageDir = dir.appendingPathComponent("storage", isDirectory: true)
        let cachesRoot = dir.appendingPathComponent("caches", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cachesRoot, withIntermediateDirectories: true)
        let orderStore = try makeOrderStore(at: storageDir)
        defer { orderStore.close() }

        let movHeader = Data([0x00, 0x00, 0x00, 0x18] + Array("ftypqt  ".utf8))
        let movA = movHeader + Data(repeating: 0xAA, count: 600)
        let movWrong = movHeader + Data(repeating: 0xBB, count: 600) // 等长但内容哈希不同
        let hashStill = Self.hashHex(0xC1)
        let hashMovA = try FfiHasher().blake3Hex(of: movA)

        let row = try orderStore.insert(NewOrder(
            mediaId: "PH-LIVE-HOST",
            sourceVersion: "v1",
            bucketId: "camera",
            contentHash: hashStill,
            state: .transferring,
            pairingId: "pair-1"
        ))
        XCTAssertTrue(try orderStore.transition(row.id, expected: [.transferring], to: .confirmed))

        let reader = MockLocalReader()
        reader.access = .full
        reader.setPairedVideo("PH-LIVE-HOST", movWrong)
        let localOriginals = LocalFirstOriginals(
            reader: reader,
            loadIndex: { LocalSourceIndex.read(from: orderStore) },
            orderStore: orderStore,
            savedStore: SavedToGalleryStore(directory: storageDir)
        )
        let diskCache = ThreeBucketCache(cachesRoot: cachesRoot, availableBytes: { 10 * 1024 * 1024 * 1024 })

        let onlineBox = LockBox(false)
        let remoteFetchCount = LockBox(0)
        let timeline = LiveTimeline(
            client: {
                onlineBox.get() ? ProtoClient(transport: FakeCtrlTransport { _, _ in
                    try ProtoJSON.encode(Resp(id: "1", ok: true, result: try JSONValue.parse(Data(#"{"ticket":"clip-a"}"#.utf8))))
                }) : nil
            },
            myNodeId: { "me" },
            fetchBlob: { _, dest, progress in
                remoteFetchCount.withLock { $0 += 1 }
                try movA.write(to: dest)
                progress(UInt64(movA.count))
                return hashMovA
            },
            logger: NoopLogger(),
            localOriginals: localOriginals,
            diskCache: diskCache
        )

        let item = TimelineItem(
            id: hashStill,
            takenAt: Date(),
            isVideo: false,
            width: 1200,
            height: 900,
            bytes: 10_000,
            isMine: false,
            motionClip: LivePhotoMotionClipRef(blobHash: hashMovA, offset: 0, length: Int64(movA.count), kind: "live_photo")
        )

        // 1. 本机 MOV B 哈希不符时，离线状态下必须拒绝并返回 notPaired，且不残留暂存 .part
        do {
            _ = try await timeline.motionClipFile(item)
            XCTFail("本机配对视频与 clip.blobHash 不一致时绝不可误返回错误视频")
        } catch let failure as LiveTimeline.Failure {
            if case .notPaired = failure {
                // 预期行为
            } else {
                XCTFail("期望 .notPaired，实际为 \(failure)")
            }
        }
        let shareResidue = (try? FileManager.default.contentsOfDirectory(at: LiveTimeline.shareDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(shareResidue.isEmpty, "哈希不匹配的本地 .part 必须立即清理")

        // 2. 连线时回退远端拉取指定的 MOV A
        onlineBox.set(true)
        let fetchedURLRaw = try await timeline.motionClipFile(item)
        let fetchedURL = try XCTUnwrap(fetchedURLRaw)
        XCTAssertEqual(try Data(contentsOf: fetchedURL), movA)
        XCTAssertEqual(remoteFetchCount.get(), 1)
        LiveTimeline.discardShared(fetchedURL)

        // 3. 清空桶 2 缓存并将本机 MOV 替换为正确的 MOV A -> 再次断网依然 0 网络离线直读
        diskCache.clearAll()
        reader.setPairedVideo("PH-LIVE-HOST", movA)
        onlineBox.set(false)
        let localMatchedURLRaw = try await timeline.motionClipFile(item)
        let localMatchedURL = try XCTUnwrap(localMatchedURLRaw)
        XCTAssertEqual(try Data(contentsOf: localMatchedURL), movA)
        XCTAssertEqual(remoteFetchCount.get(), 1, "哈希与长度一致时应 0 网络走本机")
        LiveTimeline.discardShared(localMatchedURL)
    }

    func test_thread3_folder_backup_does_not_mask_saved_system_gallery_entry() async throws {
        let dir = try Self.makeTempDir()
        let h = try makeHarness(at: dir)
        defer {
            h.orderStore.close()
            try? FileManager.default.removeItem(at: dir)
        }

        let imgData = try Self.makeJpegData(width: 48, height: 48, payloadPad: 3_600)
        let hash = try FfiHasher().blake3Hex(of: imgData)
        let folderId = "folder:src-main:img-9"
        let row = try h.orderStore.insert(NewOrder(
            mediaId: folderId,
            sourceVersion: "v1",
            bucketId: "folder",
            contentHash: hash,
            state: .transferring,
            pairingId: "pair-1"
        ))
        XCTAssertTrue(try h.orderStore.transition(row.id, expected: [.transferring], to: .confirmed))
        h.reader.backedUpVerifyStates[folderId] = .ready
        h.reader.backedUpData[folderId] = imgData
        h.reader.access = .full
        h.localLibrary.notifyLibraryChanged()

        // 同时登记系统相册已保存映射：验证时不得被 folder 掩盖
        try h.localLibrary.recordSavedToGallery(hash: hash, localIdentifier: "ph-saved-9")
        h.reader.setVerifySaved("ph-saved-9", .ready)
        h.reader.setSavedData("ph-saved-9", imgData)

        let liveness = await h.localLibrary.verifyLocalAsset(hash: hash, isVideo: false)
        XCTAssertEqual(liveness, .localReady(.savedToGallery(localIdentifier: "ph-saved-9")))

        let item = TimelineItem(id: hash, takenAt: Date(), isVideo: false, width: 48, height: 48, bytes: Int64(imgData.count), isMine: true)
        let (state, lease) = await h.coordinator.preparePage(for: item)
        lease?.release()
        XCTAssertTrue(state.inSystemGallery, "同时存在目录备份与系统相册已存记录时，必须识别为已在系统相册")
        XCTAssertEqual(state.displaySource, .original(.localLibrary))

        let duplicateSaveOutcome = try await h.coordinator.saveToGallery(item: item, isOnline: false) { _ in }
        XCTAssertEqual(duplicateSaveOutcome, .alreadyExists)
        XCTAssertEqual(h.media.saveCalls, 0, "已存在系统相册副本时不可重复保存")

        // 系统相册记录被移除后，依然可以回退到离线授权目录直读
        try h.localLibrary.invalidate(hashes: [hash])
        h.localLibrary.notifyLibraryChanged()
        let fallbackLiveness = await h.localLibrary.verifyLocalAsset(hash: hash, isVideo: false)
        XCTAssertEqual(fallbackLiveness, .localReady(.backedUp(mediaId: folderId, sourceVersion: "v1", orderId: row.id)))
    }

    func test_thread4_and_5_concurrent_saved_store_and_atomic_conditional_heal() async throws {
        let dir = try Self.makeTempDir()
        let h = try makeHarness(at: dir)
        defer {
            h.orderStore.close()
            try? FileManager.default.removeItem(at: dir)
        }

        let hash = Self.hashHex(0xD4)
        h.reader.access = .full

        // 1. 并发提交同一 hash 的两个相册标识，磁盘与内存最终必须收敛到同一标识（绝不磁盘 B / 内存 A）
        await withTaskGroup(of: Void.self) { group in
            for idx in 1...12 {
                group.addTask {
                    try? h.localLibrary.recordSavedToGallery(hash: hash, localIdentifier: "id-\(idx)")
                }
            }
        }
        let diskId = try XCTUnwrap(h.savedStore.localIdentifier(for: hash))
        h.reader.setVerifySaved(diskId, .ready)
        let verified = await h.localLibrary.verifyLocalAsset(hash: hash, isVideo: false)
        XCTAssertEqual(verified, .localReady(.savedToGallery(localIdentifier: diskId)), "并发提交后内存与磁盘映射必须严格一致")

        // 2. 原子条件自愈：内存滞后持有 id-old 触发自愈删除时，若磁盘已并发现行更新为 id-new，绝不删掉 id-new
        let hashRace = Self.hashHex(0xD5)
        try h.localLibrary.recordSavedToGallery(hash: hashRace, localIdentifier: "id-old")
        h.reader.setVerifySaved("id-old", .invalidOrEdited)
        h.reader.setVerifySaved("id-new", .ready)
        // 模拟另一并发路径已完成对磁盘 saved_to_gallery.json 的更新
        try h.savedStore.remember(hash: hashRace, localIdentifier: "id-new")

        _ = await h.localLibrary.verifyLocalAsset(hash: hashRace, isVideo: false)
        XCTAssertEqual(h.savedStore.localIdentifier(for: hashRace), "id-new", "旧预期标识的自愈绝不可抹除磁盘上的新记录")
        let resynced = await h.localLibrary.verifyLocalAsset(hash: hashRace, isVideo: false)
        XCTAssertEqual(resynced, .localReady(.savedToGallery(localIdentifier: "id-new")))
    }

    func test_thread6_and_8_flight_waiter_concurrent_cancel_and_bucket4_unprotect_on_replace_failure() async throws {
        guard geteuid() != 0 else {
            throw XCTSkip("root 进程忽略 POSIX 0o555 目录只读权限限制")
        }
        let dir = try Self.makeTempDir()
        var originalsDirToRestore: URL?
        let storageDir = dir.appendingPathComponent("storage", isDirectory: true)
        let cachesRoot = dir.appendingPathComponent("caches", isDirectory: true)
        let shareDir = dir.appendingPathComponent("share", isDirectory: true)
        let batchShareDir = dir.appendingPathComponent("batch", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cachesRoot, withIntermediateDirectories: true)
        let orderStore = try makeOrderStore(at: storageDir)
        defer {
            if let origDir = originalsDirToRestore {
                _ = try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: origDir.path)
            }
            orderStore.close()
            try? FileManager.default.removeItem(at: dir)
        }

        let cache = ThreeBucketCache(cachesRoot: cachesRoot, availableBytes: { 10 * 1024 * 1024 * 1024 })
        let savedStore = SavedToGalleryStore(directory: storageDir)
        let reader = MockLocalReader()
        let localLibrary = LocalFirstOriginals(
            reader: reader,
            loadIndex: { LocalSourceIndex.read(from: orderStore) },
            orderStore: orderStore,
            savedStore: savedStore
        )
        let media = MockMediaLibrary(reader: reader, localLibrary: localLibrary)
        let remote = MockRemoteBlobPort()

        let imgData = try Self.makeJpegData(width: 48, height: 48, payloadPad: 3_000)
        let hash = try FfiHasher().blake3Hex(of: imgData)
        let item = TimelineItem(id: hash, takenAt: Date(), isVideo: false, width: 48, height: 48, bytes: Int64(imgData.count), isMine: false)
        remote.setBehavior(hash: hash, .init(data: imgData))

        let shouldLockBucket4Dir = LockBox(true)
        originalsDirToRestore = cache.directory(for: .originals)
        let coord = OriginalAssetCoordinator(
            localLibrary: localLibrary,
            cache: cache,
            remote: remote,
            media: media,
            fetchMotionClip: { _ in nil },
            fetchVideoOriginal: { _, _ in FetchedVideoFile(url: dir, isTemporary: false) },
            freeBytes: { 10 * 1024 * 1024 * 1024 },
            shareRoot: shareDir,
            batchShareRoot: batchShareDir,
            verifyFileHash: { url in
                let digest = try FfiHasher().blake3Hex(ofFileAt: url)
                if shouldLockBucket4Dir.get() {
                    // 在 .part 已落盘后锁死桶 4 目录，精确制造 moveItem / replaceItemAt 失败（Thread #8）
                    try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: cache.directory(for: .originals).path)
                }
                return digest
            }
        )

        do {
            _ = try await coord.viewOriginal(for: item, isOnline: true) { _ in }
            XCTFail("只读桶 4 目录写入必须失败")
        } catch {
            // 预期因权限错误抛错
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cache.directory(for: .originals).path)
        XCTAssertFalse(cache.isProtected(key: "\(hash).jpg"), "入桶失败必须通过 defer 释放保护计数，否则后续配额/低空间回收永久卡死")

        // 恢复后再次拉取应正常入桶并可被低空间清理（且同步压测 Thread #6 并发取消与订阅读锁）
        shouldLockBucket4Dir.set(false)
        let okLease = try await coord.viewOriginal(for: item, isOnline: true) { _ in }
        okLease.release()
        XCTAssertFalse(cache.isProtected(key: "\(hash).jpg"))
        XCTAssertGreaterThan(cache.evictForLowSpace(targetReclaimBytes: 1_000), 0)

        let raceImg = try Self.makeJpegData(width: 40, height: 40, payloadPad: 2_000)
        let raceHash = try FfiHasher().blake3Hex(of: raceImg)
        let raceItem = TimelineItem(id: raceHash, takenAt: Date(), isVideo: false, width: 40, height: 40, bytes: Int64(raceImg.count), isMine: false)
        let barrier = AsyncBarrier()
        remote.setBehavior(hash: raceHash, .init(data: raceImg, barrier: barrier))
        let concurrentTasks = (0..<6).map { _ in
            Task { try await coord.viewOriginal(for: raceItem, isOnline: true) { _ in } }
        }
        await coord.waitForSubscribers(hash: raceHash, atLeast: 6)
        await barrier.waitEntered()
        for idx in 0..<4 {
            concurrentTasks[idx].cancel()
        }
        await barrier.release()
        for idx in 4..<6 {
            let lease = try await concurrentTasks[idx].value
            lease.release()
        }
        for idx in 0..<4 {
            if let lease = try? await concurrentTasks[idx].value {
                lease.release()
            }
        }
    }

    func test_thread7_batch_and_oversized_preflight_never_evict_preview_buckets() async throws {
        let dir = try Self.makeTempDir()
        let quota = ThreeBucketQuota(
            totalBytes: 1_600,
            thumb256Bytes: 500,
            large1440Bytes: 500,
            videoSegmentsBytes: 300,
            originalsBytes: 300
        )
        let currentFree = LockBox<Int64>(10 * 1024 * 1024 * 1024)
        let h = try makeHarness(at: dir, quota: quota, freeBytes: { currentFree.get() })
        defer {
            h.orderStore.close()
            try? FileManager.default.removeItem(at: dir)
        }

        XCTAssertTrue(h.cache.write(bucket: .thumb256, key: "keep_thumb_1", data: Data(repeating: 1, count: 300)))
        XCTAssertTrue(h.cache.write(bucket: .large1440, key: "keep_1440_1", data: Data(repeating: 2, count: 300)))
        XCTAssertTrue(h.cache.write(bucket: .videoSegments, key: "evict_vid_1", data: Data(repeating: 3, count: 150)))
        XCTAssertTrue(h.cache.write(bucket: .originals, key: "old1.jpg", data: Data(repeating: 4, count: 150)))

        let headroom = OriginalAssetCoordinator.storageHeadroomBytes
        let smallImg = try Self.makeJpegData(width: 32, height: 32, payloadPad: 200)
        let smallHash = try FfiHasher().blake3Hex(of: smallImg)
        let smallItem = TimelineItem(id: smallHash, takenAt: Date(), isVideo: false, width: 32, height: 32, bytes: Int64(smallImg.count), isMine: false)
        h.remote.setBehavior(hash: smallHash, .init(data: smallImg))

        // 可用空间极度吃紧（缺口超过桶4+桶3总量 300B），批量保存/分享与巨图查看绝对不允许淘汰桶1与桶2
        let batchNeeded = OriginalAssetCoordinator.requiredFreeBytes(for: smallItem.bytes, doubleCopyForSave: true)
        currentFree.set(batchNeeded - 500)

        let batchSaveRes = await h.coordinator.saveBatch(items: [smallItem], isOnline: true, maxConcurrency: 1) { _, _ in }
        XCTAssertEqual(batchSaveRes.failed, 1)
        XCTAssertEqual(batchSaveRes.firstFailure, .storageLowForSave)
        XCTAssertFalse(h.cache.contains(bucket: .videoSegments, key: "evict_vid_1"))
        XCTAssertFalse(h.cache.contains(bucket: .originals, key: "old1.jpg"))
        XCTAssertTrue(h.cache.contains(bucket: .thumb256, key: "keep_thumb_1"), "批量保存预检绝不能删桶 1")
        XCTAssertTrue(h.cache.contains(bucket: .large1440, key: "keep_1440_1"), "批量保存预检绝不能删桶 2")

        let shareNeeded = OriginalAssetCoordinator.requiredFreeBytes(for: smallItem.bytes, doubleCopyForSave: false)
        currentFree.set(shareNeeded - 500)
        do {
            _ = try await h.coordinator.prepareBatchShare(items: [smallItem], isOnline: true, maxConcurrency: 1) { _, _ in }
            XCTFail("仅桶 4 + 桶 3 回收仍不足时批量分享必须失败并保护预览")
        } catch let err as OriginalAssetFailure {
            XCTAssertEqual(err, .storageLowForView)
        }
        XCTAssertTrue(h.cache.contains(bucket: .thumb256, key: "keep_thumb_1"))
        XCTAssertTrue(h.cache.contains(bucket: .large1440, key: "keep_1440_1"))

        let oversizedImg = try Self.makeJpegData(width: 48, height: 48, payloadPad: 450)
        let oversizedHash = try FfiHasher().blake3Hex(of: oversizedImg)
        let oversizedItem = TimelineItem(id: oversizedHash, takenAt: Date(), isVideo: false, width: 48, height: 48, bytes: Int64(oversizedImg.count), isMine: false)
        h.remote.setBehavior(hash: oversizedHash, .init(data: oversizedImg))
        currentFree.set(headroom + Int64(oversizedImg.count) - 500)

        do {
            _ = try await h.coordinator.viewOriginal(for: oversizedItem, isOnline: true) { _ in }
            XCTFail("超桶巨图预检绝不能靠删桶 1/2 预览腾空间")
        } catch let err as OriginalAssetFailure {
            XCTAssertEqual(err, .storageLowForView)
        }
        XCTAssertTrue(h.cache.contains(bucket: .thumb256, key: "keep_thumb_1"), "巨图预检绝不能删桶 1")
        XCTAssertTrue(h.cache.contains(bucket: .large1440, key: "keep_1440_1"), "巨图预检绝不能删桶 2")
    }

    func test_thread9_temporary_video_export_cleaned_up_while_reusable_cache_preserved() async throws {
        let dir = try Self.makeTempDir()
        let cachesRoot = dir.appendingPathComponent("caches", isDirectory: true)
        let storageDir = dir.appendingPathComponent("storage", isDirectory: true)
        let shareDir = dir.appendingPathComponent("share", isDirectory: true)
        let batchShareDir = dir.appendingPathComponent("batch", isDirectory: true)
        let videoCacheDir = dir.appendingPathComponent("video-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cachesRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: videoCacheDir, withIntermediateDirectories: true)
        let orderStore = try makeOrderStore(at: storageDir)
        defer {
            orderStore.close()
            try? FileManager.default.removeItem(at: dir)
        }

        let cache = ThreeBucketCache(cachesRoot: cachesRoot, availableBytes: { 10 * 1024 * 1024 * 1024 })
        let savedStore = SavedToGalleryStore(directory: storageDir)
        let reader = MockLocalReader()
        let localLibrary = LocalFirstOriginals(
            reader: reader,
            loadIndex: { LocalSourceIndex.read(from: orderStore) },
            orderStore: orderStore,
            savedStore: savedStore
        )

        let failPhotoKit = LockBox(false)
        let media = LiveMediaLibrary(
            scopeStore: { BackupScopeStore(directory: storageDir, daemonNodeId: nil, logger: NoopLogger()) },
            auth: StubPhotoAuth(level: .full),
            library: EmptyPhotoLibraryReader(),
            savedStore: { savedStore },
            photoSaver: { url, _ in
                if failPhotoKit.get() {
                    throw NSError(domain: "PhotoKit", code: 99)
                }
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
                return "ph-vid-\(UUID().uuidString)"
            },
            assetExists: { _ in false },
            localLibrary: localLibrary
        )

        let tempFileBox = LockBox<URL?>(nil)
        let cachedVideoURL = videoCacheDir.appendingPathComponent("\(Self.hashHex(0xF1)).mp4")
        try Data("cached-video".utf8).write(to: cachedVideoURL)

        let coord = OriginalAssetCoordinator(
            localLibrary: localLibrary,
            cache: cache,
            remote: MockRemoteBlobPort(),
            media: media,
            fetchMotionClip: { _ in nil },
            fetchVideoOriginal: { item, _ in
                if item.bytes == nil {
                    let tempURL = shareDir.appendingPathComponent("\(item.id)-unknown-\(UUID().uuidString).mp4")
                    try Data("temp-video".utf8).write(to: tempURL)
                    tempFileBox.set(tempURL)
                    return FetchedVideoFile(url: tempURL, isTemporary: true)
                }
                return FetchedVideoFile(url: cachedVideoURL, isTemporary: false)
            },
            freeBytes: { 10 * 1024 * 1024 * 1024 },
            shareRoot: shareDir,
            batchShareRoot: batchShareDir
        )

        // 1. 未知大小临时导出：保存成功、保存抛错、以及单张分享租约释放后均必须删除临时文件
        let tempHash1 = Self.hashHex(0xF2)
        let tempItem1 = TimelineItem(id: tempHash1, takenAt: Date(), isVideo: true, width: 1080, height: 1920, bytes: nil, isMine: true)
        _ = try await coord.saveToGallery(item: tempItem1, isOnline: true) { _ in }
        let tempPathAfterSuccess = try XCTUnwrap(tempFileBox.get())
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempPathAfterSuccess.path), "临时视频保存成功后必须立即删文件")

        let tempHash2 = Self.hashHex(0xF3)
        let tempItem2 = TimelineItem(id: tempHash2, takenAt: Date(), isVideo: true, width: 1080, height: 1920, bytes: nil, isMine: true)
        failPhotoKit.set(true)
        do {
            _ = try await coord.saveToGallery(item: tempItem2, isOnline: true) { _ in }
            XCTFail("PhotoKit 抛错应上抛")
        } catch {}
        let tempPathAfterFailure = try XCTUnwrap(tempFileBox.get())
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempPathAfterFailure.path), "PhotoKit 抛错路径同样必须清掉临时视频")
        failPhotoKit.set(false)

        let tempHash3 = Self.hashHex(0xF4)
        let tempItem3 = TimelineItem(id: tempHash3, takenAt: Date(), isVideo: true, width: 1080, height: 1920, bytes: nil, isMine: true)
        let shareLease = try await coord.prepareSingleShare(item: tempItem3, isOnline: true) { _ in }
        XCTAssertTrue(FileManager.default.fileExists(atPath: shareLease.fileURL.path))
        shareLease.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: shareLease.fileURL.path), "临时视频分享租约释放后必须立即清除")

        // 2. 可复用的正式视频缓存：保存完成后必须保留
        let cachedHash = Self.hashHex(0xF1)
        let cachedItem = TimelineItem(id: cachedHash, takenAt: Date(), isVideo: true, width: 1080, height: 1920, bytes: 12, isMine: false)
        _ = try await coord.saveToGallery(item: cachedItem, isOnline: true) { _ in }
        XCTAssertTrue(FileManager.default.fileExists(atPath: cachedVideoURL.path), "正式视频缓存绝不可随单次保存误删")
    }

    func test_thread10_disconnect_while_fetching_paired_video_does_not_downgrade_to_still_save() async throws {
        let dir = try Self.makeTempDir()
        let cachesRoot = dir.appendingPathComponent("caches", isDirectory: true)
        let storageDir = dir.appendingPathComponent("storage", isDirectory: true)
        let shareDir = dir.appendingPathComponent("share", isDirectory: true)
        let batchShareDir = dir.appendingPathComponent("batch", isDirectory: true)
        try FileManager.default.createDirectory(at: cachesRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        let orderStore = try makeOrderStore(at: storageDir)
        defer {
            orderStore.close()
            try? FileManager.default.removeItem(at: dir)
        }

        let cache = ThreeBucketCache(cachesRoot: cachesRoot, availableBytes: { 10 * 1024 * 1024 * 1024 })
        let savedStore = SavedToGalleryStore(directory: storageDir)
        let reader = MockLocalReader()
        let localLibrary = LocalFirstOriginals(
            reader: reader,
            loadIndex: { LocalSourceIndex.read(from: orderStore) },
            orderStore: orderStore,
            savedStore: savedStore
        )
        let media = MockMediaLibrary(reader: reader, localLibrary: localLibrary)
        let remote = MockRemoteBlobPort()

        let stillData = try Self.makeJpegData(width: 48, height: 48, payloadPad: 3_500)
        let stillHash = try FfiHasher().blake3Hex(of: stillData)
        let clipHash = Self.hashHex(0xE8)
        let liveItem = TimelineItem(
            id: stillHash,
            takenAt: Date(),
            isVideo: false,
            width: 48,
            height: 48,
            bytes: Int64(stillData.count),
            isMine: false,
            motionClip: LivePhotoMotionClipRef(blobHash: clipHash, offset: 0, length: 512, kind: "live_photo")
        )
        remote.setBehavior(hash: stillHash, .init(data: stillData))

        let clipBarrier = AsyncBarrier()
        let shouldThrowNonCancel = LockBox(false)
        let coord = OriginalAssetCoordinator(
            localLibrary: localLibrary,
            cache: cache,
            remote: remote,
            media: media,
            fetchMotionClip: { _ in
                if shouldThrowNonCancel.get() {
                    throw LiveTimeline.Failure.originalUnsupported
                }
                try await clipBarrier.hitAndWait()
                return nil
            },
            fetchVideoOriginal: { _, _ in FetchedVideoFile(url: dir, isTemporary: false) },
            freeBytes: { 10 * 1024 * 1024 * 1024 },
            shareRoot: shareDir,
            batchShareRoot: batchShareDir
        )

        let saveTask = Task {
            try await coord.saveToGallery(item: liveItem, isOnline: true) { _ in }
        }
        await clipBarrier.waitEntered()

        await coord.shutdownAndDrainForDisconnect {}
        do {
            _ = try await saveTask.value
            XCTFail("断连取消配对视频获取后绝不能降级成静图继续写系统相册")
        } catch is CancellationError {
            // 预期行为
        }
        XCTAssertEqual(media.saveCalls, 0)
        XCTAssertEqual(media.liveSaveCalls, 0)

        // 非取消且确无配对视频时仍保留静图回退
        shouldThrowNonCancel.set(true)
        let stillFallbackOutcome = try await coord.saveToGallery(item: liveItem, isOnline: true) { _ in }
        XCTAssertEqual(stillFallbackOutcome, .saved)
        XCTAssertEqual(media.saveCalls, 1)
    }

    func test_thread11_oversized_slot_handoff_reuse_and_active_lease_preservation() async throws {
        let dir = try Self.makeTempDir()
        let tinyQuota = ThreeBucketQuota(
            totalBytes: 1_000,
            thumb256Bytes: 350,
            large1440Bytes: 250,
            videoSegmentsBytes: 200,
            originalsBytes: 200
        )
        let bigData = try Self.makeJpegData(width: 48, height: 48, payloadPad: 500)
        let bigHash = try FfiHasher().blake3Hex(of: bigData)
        let bigItem = TimelineItem(id: bigHash, takenAt: Date(), isVideo: false, width: 48, height: 48, bytes: Int64(bigData.count), isMine: false)

        let enteredVerify = DispatchSemaphore(value: 0)
        let proceedVerify = DispatchSemaphore(value: 0)
        let verifyRuns = LockBox(0)
        let h = try makeHarness(at: dir, quota: tinyQuota, verifyHash: { url in
            let count = verifyRuns.withLock { c -> Int in c += 1; return c }
            let digest = try FfiHasher().blake3Hex(ofFileAt: url)
            if count == 1 {
                enteredVerify.signal()
                _ = proceedVerify.wait(timeout: .now() + 5)
            }
            return digest
        })
        defer {
            h.orderStore.close()
            try? FileManager.default.removeItem(at: dir)
        }
        h.remote.setBehavior(hash: bigHash, .init(data: bigData))

        // 1. 第一次查看进入校验并准备收尾
        let viewTask = Task {
            try await h.coordinator.viewOriginal(for: bigItem, isOnline: true) { _ in }
        }
        await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                enteredVerify.wait()
                cont.resume()
            }
        }
        proceedVerify.signal()
        let lease1 = try await viewTask.value
        XCTAssertEqual(lease1.origin, .sessionBypass)
        XCTAssertTrue(FileManager.default.fileExists(atPath: lease1.fileURL.path))

        // 2. 请求 2 随后发起分享（经 FlightHub.join 入口复用已就绪巨图槽，不启动第二次下载、也不删旧租约文件）
        let shareLease = try await h.coordinator.prepareSingleShare(item: bigItem, isOnline: true) { _ in }
        XCTAssertEqual(h.remote.downloadCount(for: bigHash), 1, "交接入口复用应避免第二次下载")
        XCTAssertEqual(shareLease.fileURL, lease1.fileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: lease1.fileURL.path))

        // 释放 shareLease 时，因为 lease1 仍有效，文件依然留在盘上；直到 lease1 也释放后才删
        shareLease.release()
        XCTAssertTrue(FileManager.default.fileExists(atPath: lease1.fileURL.path), "仍有活跃租约时文件绝不可被删")
        lease1.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: lease1.fileURL.path), "最后一个活跃租约释放后应立即清除巨图")
    }

    @MainActor
    func test_thread12_media_viewer_updates_is_online_on_cached_page_without_recreating_host() throws {
        let dir = try Self.makeTempDir()
        let h = try makeHarness(at: dir)
        defer {
            h.orderStore.close()
            try? FileManager.default.removeItem(at: dir)
        }

        let jpegData = try Self.makeJpegData(width: 64, height: 64, payloadPad: 3_000)
        let hash = try FfiHasher().blake3Hex(of: jpegData)
        h.remote.setBehavior(hash: hash, .init(data: jpegData))
        let item = TimelineItem(id: hash, takenAt: Date(), isVideo: false, width: 64, height: 64, bytes: Int64(jpegData.count), isMine: false)

        let timeline = MockTimeline()
        let viewerState = ViewerState(index: 0, isOnline: false)
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )
        let offlineViewer = MediaViewer(
            session: ViewerSession(items: [item], start: 0),
            timeline: timeline,
            media: h.media,
            originals: h.coordinator,
            isOnline: false,
            state: viewerState
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: offlineViewer)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        defer {
            host.willMove(toParent: nil)
            window.rootViewController = nil
            window.isHidden = true
        }

        var pageVC: UIPageViewController?
        func findPageVC(in vc: UIViewController) -> UIPageViewController? {
            if let pvc = vc as? UIPageViewController { return pvc }
            for child in vc.children {
                if let hit = findPageVC(in: child) { return hit }
            }
            return nil
        }

        XCTAssertTrue(Self.pumpMainRunLoopUntil(timeoutSeconds: 3.0) {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            pageVC = findPageVC(in: host)
            return pageVC?.viewControllers?.first != nil
        }, "MediaViewer 必须挂载 UIPageViewController 宿主页")
        let initialHostedPageVC = try XCTUnwrap(pageVC?.viewControllers?.first)
        XCTAssertFalse(viewerState.isOnline)

        // 重连恢复在线：更新 rootView 的 isOnline = true，已缓存宿主页必须同步接收 true 且保持实例身份不变
        host.rootView = MediaViewer(
            session: ViewerSession(items: [item], start: 0),
            timeline: timeline,
            media: h.media,
            originals: h.coordinator,
            isOnline: true,
            state: viewerState
        )
        XCTAssertTrue(Self.pumpMainRunLoopUntil(timeoutSeconds: 3.0) {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            return viewerState.isOnline
        }, "外层 isOnline 变化后，ViewerState 必须实时同步到已缓存页面")

        XCTAssertTrue(pageVC?.viewControllers?.first === initialHostedPageVC, "重连更新连接状态时不得销毁并重建已缓存的宿主页实例")
    }

    @MainActor
    func test_corrupt_bucket4_cache_evicted_on_decode_failure_and_retry_fetches_clean_original() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = try makeHarness(at: dir)

        let validBytes = try Self.makeJpegData(width: 64, height: 48)
        let hash = try FfiHasher().blake3Hex(of: validBytes)
        let corruptBytes = Data(repeating: 0x00, count: validBytes.count)
        let key = "\(hash).jpg"
        let item = TimelineItem(
            id: hash,
            takenAt: Date(),
            isVideo: false,
            width: 64,
            height: 48,
            bytes: Int64(validBytes.count),
            isMine: false
        )
        h.remote.setBehavior(hash: hash, MockRemoteBlobPort.Behavior(data: validBytes))

        // 1) 冷打开页时遇到磁盘同尺寸坏缓存：解码失败必须释租约并清除磁盘坏文件
        XCTAssertTrue(h.cache.write(bucket: .originals, key: key, data: corruptBytes))
        let pageModel = ViewerPageAssetModel(item: item, originals: h.coordinator)
        await pageModel.activate(maxDisplayPixelSize: 1200)
        XCTAssertNil(pageModel.hdImage)
        XCTAssertEqual(pageModel.state.displaySource, .preview1440)
        XCTAssertEqual(pageModel.state.loadPhase, .failed(.invalidContent))
        XCTAssertFalse(h.cache.contains(bucket: .originals, key: key), "冷打开遇坏缓存解码失败时必须清除磁盘坏文件")
        XCTAssertFalse(h.cache.isProtected(key: key))

        // 2) 主动加载遇到磁盘同尺寸坏缓存：解码失败必须释放保护并删除坏文件，重试才能真正走远端重拉
        XCTAssertTrue(h.cache.write(bucket: .originals, key: key, data: corruptBytes))
        let failedAttempt = await pageModel.requestViewOriginal(isOnline: true, maxDisplayPixelSize: 1200)
        XCTAssertTrue(failedAttempt)
        XCTAssertEqual(h.remote.downloadCount(for: hash), 0, "首次请求命中了磁盘同尺寸坏缓存")
        XCTAssertNil(pageModel.hdImage)
        XCTAssertEqual(pageModel.state.displaySource, .preview1440)
        XCTAssertEqual(pageModel.state.loadPhase, .failed(.invalidContent))
        XCTAssertTrue(pageModel.state.showsViewOriginalButton)
        XCTAssertFalse(h.cache.contains(bucket: .originals, key: key), "解码失败后必须立即删除桶 4 坏文件，绝不能仅放租约留在磁盘")
        XCTAssertFalse(h.cache.isProtected(key: key))

        // 3) 再次点按重试：必须绕过已清除的坏缓存并向远端重新拉取完整原图，最终解码成功
        let retryAttempt = await pageModel.requestViewOriginal(isOnline: true, maxDisplayPixelSize: 1200)
        XCTAssertTrue(retryAttempt)
        XCTAssertEqual(h.remote.downloadCount(for: hash), 1, "重试必须向远端重新拉取，而不能复用磁盘坏文件")
        XCTAssertEqual(pageModel.state.displaySource, .original(.cacheBucket4))
        XCTAssertEqual(pageModel.state.loadPhase, .ready(.cacheBucket4))
        XCTAssertNotNil(pageModel.hdImage)
        XCTAssertNil(pageModel.lastError)
    }

    @MainActor
    func test_bucket4_and_session_bypass_corrupt_discard_while_other_lease_active_retries_cleanly_and_deletes_old_file_on_last_release() async throws {
        // Subcase A：桶 4 仍有另一份活跃租约保护时标坏 → 立即隐藏坏缓存，支持重试覆盖，且纯待删条目在最后租约释放后才删除物理文件
        let dirA = try Self.makeTempDir("r3-b4")
        defer { try? FileManager.default.removeItem(at: dirA) }
        let hA = try makeHarness(at: dirA)

        let validA = try Self.makeJpegData(width: 64, height: 48)
        let hashA = try FfiHasher().blake3Hex(of: validA)
        let corruptA = Data(repeating: 0x00, count: validA.count)
        let keyA = "\(hashA).jpg"
        let itemA = TimelineItem(id: hashA, takenAt: Date(), isVideo: false, width: 64, height: 48, bytes: Int64(validA.count), isMine: false)
        XCTAssertTrue(hA.cache.write(bucket: .originals, key: keyA, data: corruptA))

        let oldLeaseA = try await hA.coordinator.viewOriginal(for: itemA, isOnline: true) { _ in }
        XCTAssertEqual(oldLeaseA.origin, .cacheBucket4)
        XCTAssertTrue(hA.cache.isProtected(key: keyA))

        // 另一租约仍保护着桶 4 时丢弃坏缓存
        hA.coordinator.discardCachedOriginal(for: oldLeaseA)
        XCTAssertTrue(hA.cache.contains(bucket: .originals, key: keyA), "旧活跃租约未释放前不得提前删掉底层文件")
        XCTAssertEqual(hA.coordinator.initialState(for: itemA).displaySource, .preview1440, "已标待删的坏文件绝不能再被 initialState 命中")
        let (preparedA, preparedLeaseA) = await hA.coordinator.preparePage(for: itemA)
        preparedLeaseA?.release()
        XCTAssertEqual(preparedA.displaySource, .preview1440, "已标待删的坏文件绝不能再被 preparePage 命中")

        // 旧租约仍在持有时重试下载：不能再命中待删坏缓存，而是直接走远端重拉干净原图覆盖并成功解码
        hA.remote.setBehavior(hash: hashA, MockRemoteBlobPort.Behavior(data: validA))
        let retryLeaseA = try await hA.coordinator.viewOriginal(for: itemA, isOnline: true) { _ in }
        XCTAssertEqual(hA.remote.downloadCount(for: hashA), 1, "旧租约仍保护时重试也绝不可再命中待删坏条目")
        XCTAssertNotNil(OriginalImageDecoder.decodeForDisplay(url: retryLeaseA.fileURL, maxPixelSize: 1200))
        oldLeaseA.release()
        retryLeaseA.release()

        // 验证纯延迟删除链路：租约持有 → 标坏隐藏查找 → 最后租约释放即刻删盘
        let hashA2 = try FfiHasher().blake3Hex(of: try Self.makeJpegData(width: 48, height: 32))
        let corruptA2 = Data(repeating: 0x01, count: validA.count)
        let keyA2 = "\(hashA2).jpg"
        let itemA2 = TimelineItem(id: hashA2, takenAt: Date(), isVideo: false, width: 48, height: 32, bytes: Int64(corruptA2.count), isMine: false)
        XCTAssertTrue(hA.cache.write(bucket: .originals, key: keyA2, data: corruptA2))
        let heldLeaseA2 = try await hA.coordinator.viewOriginal(for: itemA2, isOnline: true) { _ in }
        hA.coordinator.discardCachedOriginal(for: heldLeaseA2)
        XCTAssertTrue(hA.cache.contains(bucket: .originals, key: keyA2))
        XCTAssertEqual(hA.coordinator.initialState(for: itemA2).displaySource, .preview1440)
        heldLeaseA2.release()
        XCTAssertFalse(hA.cache.contains(bucket: .originals, key: keyA2), "最后一把租约释放后延迟删除坏文件必须立即从磁盘清除")

        // Subcase B：超桶 sessionBypass 巨图槽在另一份活跃租约未释放时标坏 → 立即重试重拉新槽 → 最后旧租约释放即刻删盘
        let dirB = try Self.makeTempDir("r3-session")
        defer { try? FileManager.default.removeItem(at: dirB) }
        let validB = try Self.makeJpegData(width: 80, height: 60)
        let hashB = try FfiHasher().blake3Hex(of: validB)
        let corruptB = Data(repeating: 0x00, count: validB.count)
        let quotaB = ThreeBucketQuota(
            totalBytes: 2_000,
            thumb256Bytes: 500,
            large1440Bytes: 500,
            videoSegmentsBytes: 500,
            originalsBytes: 128
        )
        let hB = try makeHarness(at: dirB, quota: quotaB, verifyHash: { _ in hashB })
        let itemB = TimelineItem(id: hashB, takenAt: Date(), isVideo: false, width: 80, height: 60, bytes: Int64(validB.count), isMine: false)

        hB.remote.setBehavior(hash: hashB, MockRemoteBlobPort.Behavior(data: corruptB))
        let oldSessionLease = try await hB.coordinator.viewOriginal(for: itemB, isOnline: true) { _ in }
        XCTAssertEqual(oldSessionLease.origin, .sessionBypass)
        let oldSessionURL = oldSessionLease.fileURL
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldSessionURL.path))

        // 在 oldSessionLease 仍存活的情况下标坏丢弃该会话大图槽
        hB.coordinator.discardCachedOriginal(for: oldSessionLease)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldSessionURL.path), "活跃租约释放前不得提前删除仍在读的大图槽文件")
        XCTAssertEqual(hB.coordinator.initialState(for: itemB).displaySource, .preview1440, "已淘汰的大图槽绝不能再对新请求暴露")

        // 立即重试下载：必须重拉得到全新会话文件并可正确解码
        hB.remote.setBehavior(hash: hashB, MockRemoteBlobPort.Behavior(data: validB))
        let freshSessionLease = try await hB.coordinator.viewOriginal(for: itemB, isOnline: true) { _ in }
        XCTAssertEqual(hB.remote.downloadCount(for: hashB), 2, "标坏丢弃后重试必须重新走远端拉取")
        XCTAssertEqual(freshSessionLease.origin, .sessionBypass)
        XCTAssertNotEqual(freshSessionLease.fileURL, oldSessionURL)
        XCTAssertNotNil(OriginalImageDecoder.decodeForDisplay(url: freshSessionLease.fileURL, maxPixelSize: 1200))

        // 最后一份旧租约释放那一刻：旧坏大图槽文件必须被真正从磁盘删除，同时新槽完好保留
        oldSessionLease.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldSessionURL.path), "最后一份活跃租约释放后，已丢弃的旧会话大图槽必须立刻从磁盘删除")
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshSessionLease.fileURL.path))

        freshSessionLease.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: freshSessionLease.fileURL.path))
    }

    @MainActor
    func test_late_failure_from_second_stale_lease_does_not_evict_newly_installed_good_copy_for_bucket4_and_session_bypass() async throws {
        // 1) 桶 4：A、B 两份旧租约共享同一坏文件 → A 先报错并重试安装新好副本 → B 迟到失败 → 新好副本绝不可被误标待删或删除
        let dir4 = try Self.makeTempDir("r4-b4-late")
        defer { try? FileManager.default.removeItem(at: dir4) }
        let h4 = try makeHarness(at: dir4)

        let valid4 = try Self.makeJpegData(width: 64, height: 48)
        let hash4 = try FfiHasher().blake3Hex(of: valid4)
        let corrupt4 = Data(repeating: 0x00, count: valid4.count)
        let key4 = "\(hash4).jpg"
        let item4 = TimelineItem(id: hash4, takenAt: Date(), isVideo: false, width: 64, height: 48, bytes: Int64(valid4.count), isMine: false)
        XCTAssertTrue(h4.cache.write(bucket: .originals, key: key4, data: corrupt4))

        let leaseA4 = try await h4.coordinator.viewOriginal(for: item4, isOnline: true) { _ in }
        let leaseB4 = try await h4.coordinator.viewOriginal(for: item4, isOnline: true) { _ in }
        XCTAssertEqual(leaseA4.origin, .cacheBucket4)
        XCTAssertEqual(leaseB4.origin, .cacheBucket4)

        // A 先失败并丢弃旧代次，然后走远端安装新好副本
        leaseA4.release()
        h4.coordinator.discardCachedOriginal(for: leaseA4)
        h4.remote.setBehavior(hash: hash4, MockRemoteBlobPort.Behavior(data: valid4))
        let goodLease4 = try await h4.coordinator.viewOriginal(for: item4, isOnline: true) { _ in }
        XCTAssertEqual(h4.remote.downloadCount(for: hash4), 1)
        XCTAssertNotNil(OriginalImageDecoder.decodeForDisplay(url: goodLease4.fileURL, maxPixelSize: 1200))

        // B 迟到失败：携带旧代次的失效请求绝不能伤及 goodLease4（既不能标待删，也不能直接删盘）
        leaseB4.release()
        h4.coordinator.discardCachedOriginal(for: leaseB4)
        XCTAssertEqual(h4.coordinator.initialState(for: item4).displaySource, .original(.cacheBucket4), "B 迟到失败绝不可将新好副本重新标待删")

        goodLease4.release()
        XCTAssertTrue(h4.cache.contains(bucket: .originals, key: key4), "新好副本释放后绝不能被延迟清理误删")
        XCTAssertEqual(h4.coordinator.initialState(for: item4).displaySource, .original(.cacheBucket4))

        let cacheHitLease4 = try await h4.coordinator.viewOriginal(for: item4, isOnline: true) { _ in }
        XCTAssertEqual(h4.remote.downloadCount(for: hash4), 1, "B 迟到失败后再次查看仍应直接命中新好副本，不重拉远端")
        XCTAssertNotNil(OriginalImageDecoder.decodeForDisplay(url: cacheHitLease4.fileURL, maxPixelSize: 1200))
        cacheHitLease4.release()

        // 再覆盖一种时序：goodLease 已先释放，B 更晚才调用 discardCachedOriginal，也必须无事放行
        h4.coordinator.discardCachedOriginal(for: leaseB4)
        XCTAssertTrue(h4.cache.contains(bucket: .originals, key: key4))
        XCTAssertEqual(h4.coordinator.initialState(for: item4).displaySource, .original(.cacheBucket4))

        // 2) 会话大图槽：A、B 两份旧租约共享同一 sessionBypass 坏槽 → A 先报错并重试安装新好槽 → B 迟到失败 → 新好槽绝不可被退役或影响命中
        let dirS = try Self.makeTempDir("r4-session-late")
        defer { try? FileManager.default.removeItem(at: dirS) }
        let validS = try Self.makeJpegData(width: 80, height: 60)
        let hashS = try FfiHasher().blake3Hex(of: validS)
        let corruptS = Data(repeating: 0x00, count: validS.count)
        let quotaS = ThreeBucketQuota(
            totalBytes: 2_000,
            thumb256Bytes: 500,
            large1440Bytes: 500,
            videoSegmentsBytes: 500,
            originalsBytes: 128
        )
        let hS = try makeHarness(at: dirS, quota: quotaS, verifyHash: { _ in hashS })
        let itemS = TimelineItem(id: hashS, takenAt: Date(), isVideo: false, width: 80, height: 60, bytes: Int64(validS.count), isMine: false)

        hS.remote.setBehavior(hash: hashS, MockRemoteBlobPort.Behavior(data: corruptS))
        let leaseAS = try await hS.coordinator.viewOriginal(for: itemS, isOnline: true) { _ in }
        let leaseBS = try await hS.coordinator.viewOriginal(for: itemS, isOnline: true) { _ in }
        XCTAssertEqual(leaseAS.origin, .sessionBypass)
        XCTAssertEqual(leaseBS.origin, .sessionBypass)
        XCTAssertEqual(leaseAS.fileURL, leaseBS.fileURL)
        let oldSessionURL = leaseAS.fileURL

        // A 先失败退役旧槽，然后重试安装全新会话好槽
        leaseAS.release()
        hS.coordinator.discardCachedOriginal(for: leaseAS)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldSessionURL.path), "B 仍持有旧租约时旧坏槽文件必须保留")

        hS.remote.setBehavior(hash: hashS, MockRemoteBlobPort.Behavior(data: validS))
        let goodLeaseS = try await hS.coordinator.viewOriginal(for: itemS, isOnline: true) { _ in }
        XCTAssertEqual(hS.remote.downloadCount(for: hashS), 2)
        XCTAssertEqual(goodLeaseS.origin, .sessionBypass)
        XCTAssertNotEqual(goodLeaseS.fileURL, oldSessionURL)
        XCTAssertNotNil(OriginalImageDecoder.decodeForDisplay(url: goodLeaseS.fileURL, maxPixelSize: 1200))

        // B 迟到失败：最后一个旧租约释放立刻清掉旧坏槽，但绝不得把当前新的 goodLeaseS 槽移入退役表
        leaseBS.release()
        hS.coordinator.discardCachedOriginal(for: leaseBS)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldSessionURL.path), "最后一个旧租约释放后旧坏槽仍应正常删盘")
        XCTAssertTrue(FileManager.default.fileExists(atPath: goodLeaseS.fileURL.path), "新好会话槽文件绝不可受 B 迟到失败影响")
        XCTAssertEqual(hS.coordinator.initialState(for: itemS).displaySource, .original(.sessionBypass), "当前活跃会话好槽绝不可被误移入退役表")

        let cacheHitLeaseS = try await hS.coordinator.viewOriginal(for: itemS, isOnline: true) { _ in }
        XCTAssertEqual(hS.remote.downloadCount(for: hashS), 2, "B 迟到失败后新好会话槽仍可直接复用，不重拉远端")
        XCTAssertEqual(cacheHitLeaseS.fileURL, goodLeaseS.fileURL)
        XCTAssertNotNil(OriginalImageDecoder.decodeForDisplay(url: cacheHitLeaseS.fileURL, maxPixelSize: 1200))

        goodLeaseS.release()
        cacheHitLeaseS.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: goodLeaseS.fileURL.path))
    }
}

private extension UIView {
    func findFirstSubview<T: UIView>(of type: T.Type) -> T? {
        if let match = self as? T { return match }
        for sub in subviews {
            if let hit = sub.findFirstSubview(of: type) { return hit }
        }
        return nil
    }
}
