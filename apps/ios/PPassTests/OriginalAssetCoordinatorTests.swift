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
            let onCancel: (@Sendable () -> Void)?

            init(
                data: Data = Data(),
                overrideReportedHash: String? = nil,
                overrideError: Error? = nil,
                barrier: AsyncBarrier? = nil,
                onCancel: (@Sendable () -> Void)? = nil
            ) {
                self.data = data
                self.overrideReportedHash = overrideReportedHash
                self.overrideError = overrideError
                self.barrier = barrier
                self.onCancel = onCancel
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
                    throw CancellationError()
                }
            }
            if Task.isCancelled {
                lock.withLock { cancelledHashes.append(key) }
                behavior.onCancel?()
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
            localLibrary.recordSavedToGallery(hash: key, localIdentifier: finalId)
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

        func page(cursor: String?, reason: TimelinePageReason) async throws -> PPass.TimelinePage {
            PPass.TimelinePage(items: [], nextCursor: nil)
        }
        func thumbnail(_ item: TimelineItem, large: Bool) async throws -> UIImage { UIImage() }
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
                return url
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
            fetchVideoOriginal: { _, _ in shareDir },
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
            fetchVideoOriginal: { _, _ in dir }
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
