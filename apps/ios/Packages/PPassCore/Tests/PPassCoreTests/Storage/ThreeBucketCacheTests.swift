import Foundation
import XCTest
@testable import PPassCore

final class ThreeBucketCacheTests: XCTestCase {
    private let mb: Int64 = 1024 * 1024
    private let gb: Int64 = 1024 * 1024 * 1024

    func testQuotaClampsToFloorAndCeilingAndSplits40_30_30() {
        // 可用空间极小（1 GB * 5% = 51 MB < 150 MB）→ 夹紧到 150 MB
        let low = ThreeBucketQuota.compute(availableBytes: 1 * gb)
        XCTAssertEqual(low.totalBytes, 150 * mb)
        XCTAssertEqual(low.thumb256Bytes, 60 * mb)
        XCTAssertEqual(low.large1440Bytes, 45 * mb)
        XCTAssertEqual(low.videoSegmentsBytes, 45 * mb)

        // 中间值（10 GB * 5% = 512 MB）→ 40% / 30% / 30%
        let mid = ThreeBucketQuota.compute(availableBytes: 10 * gb)
        XCTAssertEqual(mid.totalBytes, 512 * mb)
        XCTAssertEqual(mid.thumb256Bytes, (512 * mb * 40) / 100)
        XCTAssertEqual(mid.large1440Bytes, (512 * mb * 30) / 100)
        XCTAssertEqual(mid.videoSegmentsBytes, (512 * mb * 30) / 100)

        // 超大可用空间（200 GB * 5% = 10 GB > 1.5 GB）→ 夹紧到 1.5 GB 且单桶封顶 600 / 450 / 450 MB
        let high = ThreeBucketQuota.compute(availableBytes: 200 * gb)
        XCTAssertEqual(high.totalBytes, 1_536 * mb)
        XCTAssertEqual(high.thumb256Bytes, 600 * mb)
        XCTAssertEqual(high.large1440Bytes, 450 * mb)
        XCTAssertEqual(high.videoSegmentsBytes, 450 * mb)

        // 可用空间不可读（nil）→ 兜底下限 150 MB
        let unknown = ThreeBucketQuota.compute(availableBytes: nil)
        XCTAssertEqual(unknown.totalBytes, 150 * mb)
    }

    func testBucketsArePhysicallyIsolatedAndLargeBucketNeverEvictsThumbBucket() {
        let tmp = TempDir()
        let quota = ThreeBucketQuota(totalBytes: 300, thumb256Bytes: 120, large1440Bytes: 90, videoSegmentsBytes: 90)
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let cache = ThreeBucketCache(
            cachesRoot: tmp.url,
            quota: quota,
            availableBytes: { 10 * 1024 * 1024 * 1024 },
            now: {
                clock = clock.addingTimeInterval(1)
                return clock
            }
        )

        // 桶 1 写入 2 条共 100B
        XCTAssertTrue(cache.write(bucket: .thumb256, key: "t1.jpg", data: Data(repeating: 1, count: 50)))
        XCTAssertTrue(cache.write(bucket: .thumb256, key: "t2.jpg", data: Data(repeating: 2, count: 50)))

        // 桶 2 持续写入触发桶 2 自身 LRU 淘汰（上限 90B）
        XCTAssertTrue(cache.write(bucket: .large1440, key: "l1.jpg", data: Data(repeating: 3, count: 50)))
        XCTAssertTrue(cache.write(bucket: .large1440, key: "l2.jpg", data: Data(repeating: 4, count: 50)))
        XCTAssertFalse(cache.contains(bucket: .large1440, key: "l1.jpg"), "桶 2 超额应淘汰最旧的 l1")
        XCTAssertTrue(cache.contains(bucket: .large1440, key: "l2.jpg"))

        // 桶 1 完好无损，绝不被桶 2 挤出
        XCTAssertTrue(cache.contains(bucket: .thumb256, key: "t1.jpg"))
        XCTAssertTrue(cache.contains(bucket: .thumb256, key: "t2.jpg"))
        XCTAssertEqual(cache.usedBytes(for: .thumb256), 100)
    }

    func testLowSpaceEvictsStrictlyInBucket3Then2Then1Order() {
        let tmp = TempDir()
        let quota = ThreeBucketQuota(totalBytes: 1_000, thumb256Bytes: 400, large1440Bytes: 300, videoSegmentsBytes: 300)
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let cache = ThreeBucketCache(
            cachesRoot: tmp.url,
            quota: quota,
            availableBytes: { 10 * 1024 * 1024 * 1024 },
            now: {
                clock = clock.addingTimeInterval(1)
                return clock
            }
        )

        XCTAssertTrue(cache.write(bucket: .thumb256, key: "b1.jpg", data: Data(repeating: 1, count: 100)))
        XCTAssertTrue(cache.write(bucket: .large1440, key: "b2.jpg", data: Data(repeating: 2, count: 100)))
        XCTAssertTrue(cache.write(bucket: .videoSegments, key: "b3.seg", data: Data(repeating: 3, count: 100)))
        XCTAssertEqual(cache.totalUsedBytes(), 300)

        // 第 1 次低空间腾出 100B：只淘汰桶 3
        let r1 = cache.evictForLowSpace(targetReclaimBytes: 100)
        XCTAssertEqual(r1, 100)
        XCTAssertFalse(cache.contains(bucket: .videoSegments, key: "b3.seg"))
        XCTAssertTrue(cache.contains(bucket: .large1440, key: "b2.jpg"))
        XCTAssertTrue(cache.contains(bucket: .thumb256, key: "b1.jpg"))

        // 第 2 次低空间腾出 100B：桶 3 已空，淘汰桶 2，保留桶 1
        let r2 = cache.evictForLowSpace(targetReclaimBytes: 100)
        XCTAssertEqual(r2, 100)
        XCTAssertFalse(cache.contains(bucket: .large1440, key: "b2.jpg"))
        XCTAssertTrue(cache.contains(bucket: .thumb256, key: "b1.jpg"))

        // 第 3 次低空间腾出 100B：最后才淘汰桶 1
        let r3 = cache.evictForLowSpace(targetReclaimBytes: 100)
        XCTAssertEqual(r3, 100)
        XCTAssertFalse(cache.contains(bucket: .thumb256, key: "b1.jpg"))
        XCTAssertEqual(cache.totalUsedBytes(), 0)
    }

    func testClearAllWipesThreeBucketsOnlyAndPreservesIndexAndOrders() throws {
        let storageRoot = TempDir()
        let cachesRoot = TempDir()
        let cache = ThreeBucketCache(cachesRoot: cachesRoot.url, availableBytes: { 10 * 1024 * 1024 * 1024 })
        let index = try OfflineMetadataIndex(directory: storageRoot.url)
        let orders = try SQLiteOrderStore(directory: storageRoot.url)
        defer { orders.close() }

        XCTAssertTrue(cache.write(bucket: .thumb256, key: "a.jpg", data: Data(repeating: 1, count: 64)))
        XCTAssertTrue(cache.write(bucket: .large1440, key: "b.jpg", data: Data(repeating: 2, count: 128)))
        XCTAssertTrue(cache.write(bucket: .videoSegments, key: "c.seg", data: Data(repeating: 3, count: 256)))
        XCTAssertEqual(cache.totalUsedBytes(), 448)

        let hash = String(repeating: "aa", count: 32)
        try index.upsertAssets([
            OfflineAssetRecord(hash: hash, takenAt: 1_700_000_000, mediaType: "photo", width: 4000, height: 3000, bytes: 2_000_000, thumbhash: "IQgSHQA="),
        ])
        try orders.claimOwner("node-1", idFloor: 0)
        try orders.insert(NewOrder(mediaId: "m1", sourceVersion: "v1", bucketId: "cam", contentHash: hash, state: .confirmed, pairingId: "p1"))

        cache.clearAll()
        XCTAssertEqual(cache.totalUsedBytes(), 0)
        XCTAssertEqual(try index.assetCount(), 1, "清理缓存绝不动离线索引")
        XCTAssertEqual(try orders.currentOrders().collect().count, 1, "清理缓存绝不动备份账本")
    }
}
