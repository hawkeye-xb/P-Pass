import Foundation
import PPassCore
import SwiftUI
import UIKit
import XCTest
@testable import PPass

/// #2175：离线索引秒开不阻塞 loading、S1440 优先 + 老服务端回退 1024、三桶落盘与设置页清理缓存保留离线索引/账本。
@MainActor
final class OfflineCacheAnd1440Tests: XCTestCase {
    private func makeJpeg(_ w: Int, _ h: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { ctx in
            UIColor.gray.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }.jpegData(compressionQuality: 0.8)!
    }

    private final class OfflineCapableSource: TimelineSource, @unchecked Sendable {
        var offlineItems: [TimelineItem]
        var remoteResult: Result<PPass.TimelinePage, Error>
        var holdRemote = false
        var thumbImage: UIImage = UIImage()
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        private var requested = false
        private var requestWaiters: [CheckedContinuation<Void, Never>] = []

        init(offlineItems: [TimelineItem], remoteResult: Result<PPass.TimelinePage, Error>) {
            self.offlineItems = offlineItems
            self.remoteResult = remoteResult
        }

        func cachedOfflineItems() -> [TimelineItem] { offlineItems }

        func page(cursor: String?, reason: PPass.TimelinePageReason) async throws -> PPass.TimelinePage {
            let (waiters, shouldHold): ([CheckedContinuation<Void, Never>], Bool) = lock.withLock {
                requested = true
                let pending = requestWaiters
                requestWaiters.removeAll()
                return (pending, holdRemote && !released)
            }
            for waiter in waiters {
                waiter.resume()
            }
            if shouldHold {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    let resumeNow: Bool = lock.withLock {
                        if released {
                            return true
                        }
                        continuation = c
                        return false
                    }
                    if resumeNow {
                        c.resume()
                    }
                }
            }
            return try remoteResult.get()
        }

        func waitUntilRemoteRequested() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let alreadyRequested: Bool = lock.withLock {
                    if requested {
                        return true
                    }
                    requestWaiters.append(c)
                    return false
                }
                if alreadyRequested {
                    c.resume()
                }
            }
        }

        func releaseRemote() {
            let pending: CheckedContinuation<Void, Never>? = lock.withLock {
                released = true
                let c = continuation
                continuation = nil
                return c
            }
            pending?.resume()
        }

        func thumbnail(_ item: TimelineItem, large: Bool) async throws -> UIImage { thumbImage }
        func cachedOriginal(_ item: TimelineItem) -> URL? { nil }
        func original(_ item: TimelineItem, progress: @escaping (Double) -> Void) async throws -> URL {
            throw NSError(domain: "test", code: 1)
        }
    }

    func testOfflineIndexShowsImmediatelyWithoutBlockingLoadingAndRecoversOnline() async {
        let offlineItem = TimelineItem(
            id: String(repeating: "aa", count: 32),
            takenAt: Date(timeIntervalSince1970: 1_700_000_000),
            isVideo: false, width: 1200, height: 900, bytes: 500_000, isMine: true,
            thumbhash: "1QcSHQRnh493V4dIh4eXh1h4kJUI"
        )
        let onlineItem = TimelineItem(
            id: String(repeating: "bb", count: 32),
            takenAt: Date(timeIntervalSince1970: 1_700_000_100),
            isVideo: true, width: 1920, height: 1080, bytes: 3_000_000, isMine: false,
            durationMs: 125_000
        )
        let source = OfflineCapableSource(
            offlineItems: [offlineItem],
            remoteResult: .failure(NSError(domain: "net", code: -1))
        )
        source.holdRemote = true

        let model = TimelineModel()
        model.bind(source)
        let loadTask = Task { await model.loadFirst() }
        await source.waitUntilRemoteRequested()

        // 远端尚未返回时，离线索引已立即可见，绝不卡死在空列表 loading
        XCTAssertEqual(model.items, [offlineItem])
        XCTAssertTrue(model.showingOfflineCache)
        XCTAssertNil(model.error)

        // 远端失败后仍保留离线索引与轻量离线提示，不弹出全屏错误
        source.releaseRemote()
        await loadTask.value
        XCTAssertEqual(model.items, [offlineItem])
        XCTAssertTrue(model.showingOfflineCache)
        XCTAssertNil(model.error)

        // 恢复在线刷新后切回远端数据并清掉离线提示
        source.holdRemote = false
        source.remoteResult = .success(PPass.TimelinePage(items: [onlineItem, offlineItem], nextCursor: nil))
        await model.refreshFromSignal()
        XCTAssertEqual(model.items, [onlineItem, offlineItem])
        XCTAssertFalse(model.showingOfflineCache)
    }

    private final class SizeRecordingTransport: CtrlTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var sizes: [UInt32] = []
        let reject1440: Bool
        let jpeg1440: Data
        let jpeg1024: Data
        let jpeg256: Data

        init(reject1440: Bool, jpeg1440: Data, jpeg1024: Data, jpeg256: Data) {
            self.reject1440 = reject1440
            self.jpeg1440 = jpeg1440
            self.jpeg1024 = jpeg1024
            self.jpeg256 = jpeg256
        }

        var requestedSizes: [UInt32] { lock.withLock { sizes } }

        func call(method: String, paramsJSON: Data, timeoutMs: UInt64?) async throws -> Data {
            let obj = (try? JSONSerialization.jsonObject(with: paramsJSON) as? [String: Any]) ?? [:]
            let size = (obj["size"] as? NSNumber)?.uint32Value ?? 256
            lock.withLock { sizes.append(size) }
            if size == 1440 && reject1440 {
                let err = RespError(code: "INVALID_PARAMS", reason: "unknown ThumbSize: 1440")
                return try ProtoJSON.encode(Resp(id: "1", ok: false, error: err))
            }
            let payload: Data = size == 1440 ? jpeg1440 : (size == 1024 ? jpeg1024 : jpeg256)
            let body = try ProtoJSON.encode(ThumbData(jpegBase64: payload.base64EncodedString()))
            return try ProtoJSON.encode(Resp(id: "1", ok: true, result: try JSONValue.parse(body)))
        }
    }

    func testLargeThumbPrefers1440FallsBackTo1024AndCachesInBucket2() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ppass-1440-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ThreeBucketCache(cachesRoot: dir, availableBytes: { 10 * 1024 * 1024 * 1024 })
        let hash = String(repeating: "ab", count: 32)
        let item = TimelineItem(id: hash, takenAt: Date(), isVideo: false, width: 1440, height: 960, bytes: 1000, isMine: false)

        // 1) 支持 1440 的服务端：直接拉 1440 并落盘到桶 2
        let modern = SizeRecordingTransport(reject1440: false, jpeg1440: makeJpeg(1440, 960), jpeg1024: makeJpeg(1024, 680), jpeg256: makeJpeg(256, 170))
        let tl1 = LiveTimeline(client: { ProtoClient(transport: modern) }, myNodeId: { nil },
                               fetchBlob: { _, _, _ in "" }, logger: NoopLogger(), diskCache: cache)
        let img1440 = try await tl1.thumbnail(item, large: true)
        XCTAssertEqual(img1440.cgImage?.width, 1440)
        XCTAssertEqual(modern.requestedSizes, [1440])
        XCTAssertTrue(cache.contains(bucket: .large1440, key: "\(hash).jpg"))

        // 2) 断连后直接命中桶 2 磁盘缓存（清内存缓存后仍可读）
        tl1.clearMemoryCache()
        let offlineTl = LiveTimeline(client: { nil }, myNodeId: { nil },
                                     fetchBlob: { _, _, _ in "" }, logger: NoopLogger(), diskCache: cache)
        let cachedImg = try await offlineTl.thumbnail(item, large: true)
        XCTAssertEqual(cachedImg.cgImage?.width, 1440)

        // 3) 老服务端拒绝 1440：自动回退 1024
        cache.clearAll()
        let legacy = SizeRecordingTransport(reject1440: true, jpeg1440: makeJpeg(1440, 960), jpeg1024: makeJpeg(1024, 680), jpeg256: makeJpeg(256, 170))
        let tl2 = LiveTimeline(client: { ProtoClient(transport: legacy) }, myNodeId: { nil },
                               fetchBlob: { _, _, _ in "" }, logger: NoopLogger(), diskCache: cache)
        let fallbackImg = try await tl2.thumbnail(item, large: true)
        XCTAssertEqual(fallbackImg.cgImage?.width, 1024)
        XCTAssertEqual(legacy.requestedSizes, [1440, 1024])
    }

    func testSettingsClearCacheClearsThreeBucketsButPreservesOfflineIndex() throws {
        let storageDir = FileManager.default.temporaryDirectory.appendingPathComponent("ppass-settings-storage-\(UUID().uuidString)", isDirectory: true)
        let cachesDir = FileManager.default.temporaryDirectory.appendingPathComponent("ppass-settings-caches-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: storageDir)
            try? FileManager.default.removeItem(at: cachesDir)
        }
        let cache = ThreeBucketCache(cachesRoot: cachesDir, availableBytes: { 10 * 1024 * 1024 * 1024 })
        let index = try OfflineMetadataIndex(directory: storageDir)
        XCTAssertTrue(cache.write(bucket: .thumb256, key: "t.jpg", data: Data(repeating: 1, count: 1024)))
        try index.upsertAssets([
            OfflineAssetRecord(hash: String(repeating: "cc", count: 32), takenAt: 1_700_000_000, mediaType: "photo", width: 100, height: 100, bytes: 100),
        ])

        var fake = FakeBackend.make(.normal)
        fake.cacheStorage = LiveCacheStorage(cache: cache, clearMemory: {})
        let app = AppModel(backend: fake)
        XCTAssertEqual(app.cacheBytes, 1024)

        app.clearCache()
        XCTAssertEqual(app.cacheBytes, 0)
        XCTAssertEqual(cache.totalUsedBytes(), 0)
        XCTAssertEqual(try index.assetCount(), 1, "清理缓存不得删离线索引")
    }

    private final class PageAndAlbumTransport: CtrlTransport, @unchecked Sendable {
        func call(method: String, paramsJSON: Data, timeoutMs: UInt64?) async throws -> Data {
            if method == Methods.timelinePage {
                let body = Data(#"{"items":[{"hash":"\#(String(repeating: "aa", count: 32))","taken_at":1700000000,"media_type":"photo","width":4000,"height":3000,"bytes":1000,"thumbhash":"1QcSHQRnh493V4dIh4eXh1h4kJUI"}],"next":null}"#.utf8)
                return try ProtoJSON.encode(Resp(id: "1", ok: true, result: try JSONValue.parse(body)))
            }
            if method == AlbumMethodsV2.list {
                let body = Data(#"{"albums_rev":7,"albums":[{"album_id":"alb-1","kind":"shared","name":"Family","cover_hash":"\#(String(repeating: "aa", count: 32))","item_count":5,"rev":7,"created_at":100,"updated_at":200}]}"#.utf8)
                return try ProtoJSON.encode(Resp(id: "2", ok: true, result: try JSONValue.parse(body)))
            }
            throw NSError(domain: "unexpected", code: -1)
        }
    }

    func testFirstPageSyncsAlbumSnapshotsToOfflineIndexAndReadsOffline() async throws {
        let storageDir = FileManager.default.temporaryDirectory.appendingPathComponent("ppass-album-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storageDir) }
        let index = try OfflineMetadataIndex(directory: storageDir)
        let transport = PageAndAlbumTransport()
        let tl = LiveTimeline(client: { ProtoClient(transport: transport) }, myNodeId: { nil },
                              fetchBlob: { _, _, _ in "" }, logger: NoopLogger(), offlineIndex: index)

        _ = try await tl.page(cursor: nil, reason: .open)

        // 断连后直接从离线索引读取相册快照与 rev
        let offlineTl = LiveTimeline(client: { nil }, myNodeId: { nil },
                                     fetchBlob: { _, _, _ in "" }, logger: NoopLogger(), offlineIndex: index)
        let albums = offlineTl.cachedOfflineAlbums()
        XCTAssertEqual(albums.count, 1)
        XCTAssertEqual(albums[0].albumId, "alb-1")
        XCTAssertEqual(albums[0].name, "Family")
        XCTAssertEqual(albums[0].rev, 7)
        XCTAssertEqual(albums[0].itemCount, 5)
        XCTAssertEqual(try index.albumsRev(), 7)
    }

    func testThumbTileAspectRatioIsAlwaysSquareForAnyDimensions() async throws {
        XCTAssertEqual(Thumb.tileAspectRatio(width: 4000, height: 2000), 1.0, accuracy: 0.001, "横图在固定三列网格中仍保持 1:1 正方形")
        XCTAssertEqual(Thumb.tileAspectRatio(width: 2000, height: 4000), 1.0, accuracy: 0.001, "竖图在固定三列网格中仍保持 1:1 正方形")
        XCTAssertEqual(Thumb.tileAspectRatio(width: 4000, height: 3000), 1.0, accuracy: 0.001)
        XCTAssertEqual(Thumb.tileAspectRatio(width: 3000, height: 4000), 1.0, accuracy: 0.001)
        XCTAssertEqual(Thumb.tileAspectRatio(width: 4000, height: 1000), 1.0, accuracy: 0.001)
        XCTAssertEqual(Thumb.tileAspectRatio(width: 1000, height: 4000), 1.0, accuracy: 0.001)
        XCTAssertEqual(Thumb.tileAspectRatio(width: nil, height: nil), 1.0, accuracy: 0.001)

        func makeSolidImage(width: Int, height: Int, color: UIColor) -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
                color.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
        }

        func pixelRGBA(in image: UIImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
            let cg = image.cgImage!
            let bytesPerRow = cg.width * 4
            var buf = [UInt8](repeating: 0, count: cg.height * bytesPerRow)
            return buf.withUnsafeMutableBytes { raw in
                let ctx = CGContext(
                    data: raw.baseAddress,
                    width: cg.width,
                    height: cg.height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )!
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
                let offset = y * bytesPerRow + x * 4
                return (raw[offset], raw[offset + 1], raw[offset + 2])
            }
        }

        let cases: [(TimelineItem, UIImage)] = [
            (
                TimelineItem(
                    id: String(repeating: "cc", count: 32),
                    takenAt: Date(timeIntervalSince1970: 1_700_000_000),
                    isVideo: false, width: 4000, height: 1000, bytes: 1000, isMine: true,
                    thumbhash: "1QcSHQRnh493V4dIh4eXh1h4kJUI"
                ),
                makeSolidImage(width: 400, height: 100, color: .red)
            ),
            (
                TimelineItem(
                    id: String(repeating: "dd", count: 32),
                    takenAt: Date(timeIntervalSince1970: 1_700_000_010),
                    isVideo: true, width: 1000, height: 4000, bytes: 2000, isMine: false,
                    durationMs: 65_000, thumbhash: "1QcSHQRnh493V4dIh4eXh1h4kJUI"
                ),
                makeSolidImage(width: 100, height: 400, color: .red)
            ),
        ]

        for (item, img) in cases {
            let source = OfflineCapableSource(offlineItems: [], remoteResult: .success(TimelinePage(items: [], nextCursor: nil)))
            source.thumbImage = img

            let sizeHost = UIHostingController(rootView: Thumb(item: item, timeline: source))
            let size = sizeHost.sizeThatFits(in: CGSize(width: 120, height: UIView.layoutFittingExpandedSize.height))
            XCTAssertEqual(size.width, 120, accuracy: 1.0)
            XCTAssertEqual(size.height, 120, accuracy: 1.0, "Thumb 单元格实际布局高度应等于列宽（1:1 正方形）")

            // 在 240×240 纯白画布中央放置 120 宽的 Thumb，验证 4:1 / 1:4 图片按 1:1 裁切不溢出到四周留白区
            let canvas = ZStack {
                Color.white
                Thumb(item: item, timeline: source).frame(width: 120)
            }.frame(width: 240, height: 240)
            let renderHost = UIHostingController(rootView: canvas)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 240, height: 240))
            window.rootViewController = renderHost
            window.makeKeyAndVisible()
            renderHost.view.frame = window.bounds
            renderHost.view.setNeedsLayout()
            renderHost.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 150_000_000)
            renderHost.view.layoutIfNeeded()

            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1
            let snap = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 240), format: fmt).image { _ in
                renderHost.view.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            window.isHidden = true

            let center = pixelRGBA(in: snap, x: 120, y: 120)
            XCTAssertGreaterThan(center.r, 200, "1:1 单元格内部应渲染缩略图内容")
            XCTAssertLessThan(center.g, 80)
            for (px, py) in [(20, 120), (220, 120), (120, 20), (120, 220)] {
                let outer = pixelRGBA(in: snap, x: px, y: py)
                XCTAssertGreaterThan(outer.r, 240, "scaledToFill 内容不得溢出 1:1 正方形边界（(\(px),\(py))）")
                XCTAssertGreaterThan(outer.g, 240, "scaledToFill 内容不得溢出 1:1 正方形边界（(\(px),\(py))）")
                XCTAssertGreaterThan(outer.b, 240, "scaledToFill 内容不得溢出 1:1 正方形边界（(\(px),\(py))）")
            }
        }
    }

    func testThreeBucketQuotaAndLowSpaceEvictionOrderInAppTarget() {
        let mb: Int64 = 1024 * 1024
        let gb: Int64 = 1024 * 1024 * 1024
        let low = ThreeBucketQuota.compute(availableBytes: 1 * gb)
        XCTAssertEqual(low.totalBytes, 150 * mb)
        let high = ThreeBucketQuota.compute(availableBytes: 200 * gb)
        XCTAssertEqual(high.thumb256Bytes, 525 * mb)
        XCTAssertEqual(high.large1440Bytes, 375 * mb)
        XCTAssertEqual(high.videoSegmentsBytes, 300 * mb)
        XCTAssertEqual(high.originalsBytes, 300 * mb)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ppass-evict-app-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let quota = ThreeBucketQuota(totalBytes: 1_000, thumb256Bytes: 350, large1440Bytes: 250, videoSegmentsBytes: 200, originalsBytes: 200)
        let cache = ThreeBucketCache(cachesRoot: dir, quota: quota, availableBytes: { 10 * gb })
        XCTAssertTrue(cache.write(bucket: .thumb256, key: "b1.jpg", data: Data(repeating: 1, count: 100)))
        XCTAssertTrue(cache.write(bucket: .large1440, key: "b2.jpg", data: Data(repeating: 2, count: 100)))
        XCTAssertTrue(cache.write(bucket: .videoSegments, key: "b3.seg", data: Data(repeating: 3, count: 100)))
        XCTAssertTrue(cache.write(bucket: .originals, key: "b4.jpg", data: Data(repeating: 4, count: 100)))

        XCTAssertEqual(cache.evictForLowSpace(targetReclaimBytes: 100), 100)
        XCTAssertFalse(cache.contains(bucket: .originals, key: "b4.jpg"))
        XCTAssertTrue(cache.contains(bucket: .videoSegments, key: "b3.seg"))
        XCTAssertTrue(cache.contains(bucket: .large1440, key: "b2.jpg"))
        XCTAssertTrue(cache.contains(bucket: .thumb256, key: "b1.jpg"))

        XCTAssertEqual(cache.evictForLowSpace(targetReclaimBytes: 100), 100)
        XCTAssertFalse(cache.contains(bucket: .videoSegments, key: "b3.seg"))
        XCTAssertTrue(cache.contains(bucket: .large1440, key: "b2.jpg"))
        XCTAssertTrue(cache.contains(bucket: .thumb256, key: "b1.jpg"))

        XCTAssertEqual(cache.evictForLowSpace(targetReclaimBytes: 100), 100)
        XCTAssertFalse(cache.contains(bucket: .large1440, key: "b2.jpg"))
        XCTAssertTrue(cache.contains(bucket: .thumb256, key: "b1.jpg"))
    }
}
