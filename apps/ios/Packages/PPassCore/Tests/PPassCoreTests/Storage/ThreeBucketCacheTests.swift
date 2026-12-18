import Foundation
import XCTest
@testable import PPassCore

final class ThreeBucketCacheTests: XCTestCase {
    private let mb: Int64 = 1024 * 1024
    private let gb: Int64 = 1024 * 1024 * 1024

    func testQuotaClampsToFloorAndCeilingAndSplits35_25_20_20() {
        // 可用空间极小（1 GB * 5% = 51 MB < 150 MiB）→ 夹紧到 150 MiB（52.5 / 37.5 / 30 / 30 MiB）
        let low = ThreeBucketQuota.compute(availableBytes: 1 * gb)
        XCTAssertEqual(low.totalBytes, 150 * mb)
        XCTAssertEqual(low.thumb256Bytes, (150 * mb * 35) / 100)
        XCTAssertEqual(low.large1440Bytes, (150 * mb * 25) / 100)
        XCTAssertEqual(low.videoSegmentsBytes, 30 * mb)
        XCTAssertEqual(low.originalsBytes, 30 * mb)

        // 中间值（10 GB * 5% = 512 MB）→ 35% / 25% / 20% / 20%
        let mid = ThreeBucketQuota.compute(availableBytes: 10 * gb)
        XCTAssertEqual(mid.totalBytes, 512 * mb)
        XCTAssertEqual(mid.thumb256Bytes, (512 * mb * 35) / 100)
        XCTAssertEqual(mid.large1440Bytes, (512 * mb * 25) / 100)
        XCTAssertEqual(mid.videoSegmentsBytes, (512 * mb * 20) / 100)
        XCTAssertEqual(mid.originalsBytes, (512 * mb * 20) / 100)

        // 超大可用空间（200 GB * 5% = 10 GB > 1.5 GB）→ 夹紧到 1.5 GB 且四桶封顶 525 / 375 / 300 / 300 MB
        let high = ThreeBucketQuota.compute(availableBytes: 200 * gb)
        XCTAssertEqual(high.totalBytes, 1_536 * mb)
        XCTAssertEqual(high.thumb256Bytes, 525 * mb)
        XCTAssertEqual(high.large1440Bytes, 375 * mb)
        XCTAssertEqual(high.videoSegmentsBytes, 300 * mb)
        XCTAssertEqual(high.originalsBytes, 300 * mb)

        // 可用空间不可读（nil）→ 兜底下限 150 MiB
        let unknown = ThreeBucketQuota.compute(availableBytes: nil)
        XCTAssertEqual(unknown.totalBytes, 150 * mb)
    }

    func testBucketsArePhysicallyIsolatedAndLargeBucketNeverEvictsThumbBucket() {
        let tmp = TempDir()
        let quota = ThreeBucketQuota(totalBytes: 360, thumb256Bytes: 120, large1440Bytes: 90, videoSegmentsBytes: 75, originalsBytes: 75)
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

    func testLowSpaceEvictsStrictlyInBucket4Then3Then2Then1Order() {
        let tmp = TempDir()
        let quota = ThreeBucketQuota(totalBytes: 1_000, thumb256Bytes: 350, large1440Bytes: 250, videoSegmentsBytes: 200, originalsBytes: 200)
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
        XCTAssertTrue(cache.write(bucket: .originals, key: "b4.heic", data: Data(repeating: 4, count: 100)))
        XCTAssertEqual(cache.totalUsedBytes(), 400)

        // 第 1 次低空间腾出 100B：最先淘汰桶 4
        let r0 = cache.evictForLowSpace(targetReclaimBytes: 100)
        XCTAssertEqual(r0, 100)
        XCTAssertFalse(cache.contains(bucket: .originals, key: "b4.heic"))
        XCTAssertTrue(cache.contains(bucket: .videoSegments, key: "b3.seg"))
        XCTAssertTrue(cache.contains(bucket: .large1440, key: "b2.jpg"))
        XCTAssertTrue(cache.contains(bucket: .thumb256, key: "b1.jpg"))

        // 第 2 次低空间腾出 100B：桶 4 已空，淘汰桶 3
        let r1 = cache.evictForLowSpace(targetReclaimBytes: 100)
        XCTAssertEqual(r1, 100)
        XCTAssertFalse(cache.contains(bucket: .videoSegments, key: "b3.seg"))
        XCTAssertTrue(cache.contains(bucket: .large1440, key: "b2.jpg"))
        XCTAssertTrue(cache.contains(bucket: .thumb256, key: "b1.jpg"))

        // 第 3 次低空间腾出 100B：桶 3 已空，淘汰桶 2，保留桶 1
        let r2 = cache.evictForLowSpace(targetReclaimBytes: 100)
        XCTAssertEqual(r2, 100)
        XCTAssertFalse(cache.contains(bucket: .large1440, key: "b2.jpg"))
        XCTAssertTrue(cache.contains(bucket: .thumb256, key: "b1.jpg"))

        // 第 4 次低空间腾出 100B：最后才淘汰桶 1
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
        XCTAssertTrue(cache.write(bucket: .originals, key: "d.heic", data: Data(repeating: 4, count: 512)))
        XCTAssertEqual(cache.totalUsedBytes(), 960)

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

    func testSafeKeyValidationRejectsTraversalHiddenAndTmpKeys() {
        let hash = String(repeating: "a1", count: 32)
        XCTAssertTrue(ThreeBucketCache.isSafeKey("\(hash)_000001.seg"))
        XCTAssertFalse(ThreeBucketCache.isSafeKey(""))
        XCTAssertFalse(ThreeBucketCache.isSafeKey(".."))
        XCTAssertFalse(ThreeBucketCache.isSafeKey("../evil.seg"))
        XCTAssertFalse(ThreeBucketCache.isSafeKey("a/b.seg"))
        XCTAssertFalse(ThreeBucketCache.isSafeKey(".hidden.seg"))
        XCTAssertFalse(ThreeBucketCache.isSafeKey("part.tmp"))
        XCTAssertFalse(ThreeBucketCache.isSafeKey(String(repeating: "x", count: 129)))
    }

    func testExternalSegmentWriteAccountingAndDeterministicSameSecondLRU() throws {
        let tmp = TempDir()
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let quota = ThreeBucketQuota(totalBytes: 400, thumb256Bytes: 160, large1440Bytes: 120, videoSegmentsBytes: 120)
        let cache = ThreeBucketCache(
            cachesRoot: tmp.url,
            quota: quota,
            availableBytes: { 10 * 1024 * 1024 * 1024 },
            now: { fixedNow }
        )

        let hash = String(repeating: "ab", count: 32)
        // 未落盘或非法 key 登记必须返回 false
        XCTAssertFalse(cache.registerExternalWrite(bucket: .videoSegments, key: "../escape.seg"))
        XCTAssertFalse(cache.registerExternalWrite(bucket: .videoSegments, key: "\(hash)_missing.seg"))
        XCTAssertNil(cache.fileURLForExternalWrite(bucket: .videoSegments, key: "../escape.seg"))

        // 外部写入两片各 50B（共 100B <= 120B）
        let url0 = try XCTUnwrap(cache.fileURLForExternalWrite(bucket: .videoSegments, key: "\(hash)_0.seg"))
        let url1 = try XCTUnwrap(cache.fileURLForExternalWrite(bucket: .videoSegments, key: "\(hash)_1.seg"))
        try Data(repeating: 1, count: 50).write(to: url0)
        XCTAssertTrue(cache.registerExternalWrite(bucket: .videoSegments, key: "\(hash)_0.seg"))
        try Data(repeating: 2, count: 50).write(to: url1)
        XCTAssertTrue(cache.registerExternalWrite(bucket: .videoSegments, key: "\(hash)_1.seg"))
        XCTAssertEqual(cache.usedBytes(for: .videoSegments), 100)
        XCTAssertEqual(cache.totalUsedBytes(), 100)

        // 同秒内读取分片 0，使其访问序最新；再外部写入分片 2（50B，总计 150B > 120B）应淘汰最旧的分片 1
        XCTAssertNotNil(cache.read(bucket: .videoSegments, key: "\(hash)_0.seg"))
        let url2 = try XCTUnwrap(cache.fileURLForExternalWrite(bucket: .videoSegments, key: "\(hash)_2.seg"))
        try Data(repeating: 3, count: 50).write(to: url2)
        XCTAssertTrue(cache.registerExternalWrite(bucket: .videoSegments, key: "\(hash)_2.seg"))

        XCTAssertTrue(cache.contains(bucket: .videoSegments, key: "\(hash)_0.seg"))
        XCTAssertFalse(cache.contains(bucket: .videoSegments, key: "\(hash)_1.seg"), "同秒内未访问的旧分片应被确定性 LRU 淘汰")
        XCTAssertTrue(cache.contains(bucket: .videoSegments, key: "\(hash)_2.seg"))
        XCTAssertEqual(cache.usedBytes(for: .videoSegments), 100)
    }

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value

        init(_ value: Value) {
            self.value = value
        }

        func get() -> Value {
            lock.withLock { value }
        }

        func set(_ newValue: Value) {
            lock.withLock { value = newValue }
        }

        func update(_ transform: (inout Value) -> Value) -> Value {
            lock.withLock { transform(&value) }
        }
    }

    func testProtectPreventsSingleBucketLRUAndUnprotectReclaimsOverQuotaSegments() throws {
        let tmp = TempDir()
        let clock = LockedBox(Date(timeIntervalSince1970: 1_700_000_000))
        let quota = ThreeBucketQuota(totalBytes: 300, thumb256Bytes: 120, large1440Bytes: 80, videoSegmentsBytes: 100)
        let cache = ThreeBucketCache(
            cachesRoot: tmp.url,
            quota: quota,
            availableBytes: { 10 * 1024 * 1024 * 1024 },
            now: {
                clock.update { c in
                    c = c.addingTimeInterval(1)
                    return c
                }
            }
        )

        // 空前缀 / 非法前缀不能误保护全部缓存
        cache.protect(prefix: "")
        cache.protect(prefix: "..")

        // 保护活跃视频前缀（含可重入两次 protect 验证）
        cache.protect(prefix: "vidA_")
        cache.protect(prefix: "vidA_")
        XCTAssertTrue(cache.isProtected(key: "vidA_0.seg"))
        XCTAssertFalse(cache.isProtected(key: "vidB_0.seg"))

        XCTAssertTrue(cache.write(bucket: .videoSegments, key: "vidA_0.seg", data: Data(repeating: 1, count: 40)))
        XCTAssertTrue(cache.write(bucket: .videoSegments, key: "vidA_1.seg", data: Data(repeating: 2, count: 40)))
        XCTAssertTrue(cache.write(bucket: .videoSegments, key: "vidB_0.seg", data: Data(repeating: 3, count: 20)))

        // 外部再写入未保护的 vidB_1（40B）：总计 140B > 100B，应淘汰 vidB_0 而保留受保护的 vidA_0 / vidA_1
        let b1URL = try XCTUnwrap(cache.fileURLForExternalWrite(bucket: .videoSegments, key: "vidB_1.seg"))
        try Data(repeating: 4, count: 40).write(to: b1URL)
        XCTAssertTrue(cache.registerExternalWrite(bucket: .videoSegments, key: "vidB_1.seg"))
        XCTAssertTrue(cache.contains(bucket: .videoSegments, key: "vidA_0.seg"))
        XCTAssertTrue(cache.contains(bucket: .videoSegments, key: "vidA_1.seg"))
        XCTAssertFalse(cache.contains(bucket: .videoSegments, key: "vidB_0.seg"))

        // 第一次 unprotect 后仍受第二次 protect 保护
        cache.unprotect(prefix: "vidA_")
        XCTAssertTrue(cache.isProtected(key: "vidA_0.seg"))
        XCTAssertEqual(cache.usedBytes(for: .videoSegments), 80)

        // 再写一个未保护的 vidC_0（40B）并注册外部写入：由于 vidA 仍受保护，vidC_0 会因超额被优先回收而不是删 vidA
        let c0URL = try XCTUnwrap(cache.fileURLForExternalWrite(bucket: .videoSegments, key: "vidC_0.seg"))
        try Data(repeating: 5, count: 40).write(to: c0URL)
        XCTAssertTrue(cache.registerExternalWrite(bucket: .videoSegments, key: "vidC_0.seg"))
        XCTAssertTrue(cache.contains(bucket: .videoSegments, key: "vidA_0.seg"))
        XCTAssertTrue(cache.contains(bucket: .videoSegments, key: "vidA_1.seg"))
        XCTAssertFalse(cache.contains(bucket: .videoSegments, key: "vidC_0.seg"))

        // 写入受保护的新分片 vidA_2（40B）使受保护总量达 120B（> 100B 上限）
        XCTAssertTrue(cache.write(bucket: .videoSegments, key: "vidA_2.seg", data: Data(repeating: 6, count: 40)))
        XCTAssertEqual(cache.usedBytes(for: .videoSegments), 120)

        // 彻底解除保护后立即回收至 100B 配额内，最旧的 vidA_0 被淘汰，后续写入也能正常淘汰剩余分片
        cache.unprotect(prefix: "vidA_")
        XCTAssertFalse(cache.isProtected(key: "vidA_0.seg"))
        XCTAssertFalse(cache.contains(bucket: .videoSegments, key: "vidA_0.seg"))
        XCTAssertEqual(cache.usedBytes(for: .videoSegments), 80)

        XCTAssertTrue(cache.write(bucket: .videoSegments, key: "vidD_0.seg", data: Data(repeating: 7, count: 50)))
        XCTAssertFalse(cache.contains(bucket: .videoSegments, key: "vidA_1.seg"))
        XCTAssertTrue(cache.contains(bucket: .videoSegments, key: "vidA_2.seg"))
        XCTAssertTrue(cache.contains(bucket: .videoSegments, key: "vidD_0.seg"))
        XCTAssertEqual(cache.usedBytes(for: .videoSegments), 90)
    }

    func testProtectSurvivesLowSpaceCrossBucketEvictionAndReclaimsAfterUnprotect() throws {
        let tmp = TempDir()
        let clock = LockedBox(Date(timeIntervalSince1970: 1_700_000_000))
        let simulatedFree = LockedBox<Int64>(10 * gb)
        let quota = ThreeBucketQuota(totalBytes: 1_000, thumb256Bytes: 400, large1440Bytes: 300, videoSegmentsBytes: 300)
        let cache = ThreeBucketCache(
            cachesRoot: tmp.url,
            quota: quota,
            availableBytes: { simulatedFree.get() },
            now: {
                clock.update { c in
                    c = c.addingTimeInterval(1)
                    return c
                }
            }
        )

        cache.protect(prefix: "active_")
        XCTAssertTrue(cache.write(bucket: .thumb256, key: "t1.jpg", data: Data(repeating: 1, count: 100)))
        XCTAssertTrue(cache.write(bucket: .large1440, key: "p1.jpg", data: Data(repeating: 2, count: 100)))
        XCTAssertTrue(cache.write(bucket: .videoSegments, key: "active_0.seg", data: Data(repeating: 3, count: 100)))
        XCTAssertTrue(cache.write(bucket: .videoSegments, key: "stale_0.seg", data: Data(repeating: 4, count: 100)))

        // 模拟可用空间低于 1 GB（差 150B），注册新外部写入 active_1.seg 触发低空间清理：
        // 桶 3 仅能清理未受保护的 stale_0（100B），随后跨到桶 2 清理 p1（100B），active_0 与 active_1 均不得被删。
        simulatedFree.set(ThreeBucketQuota.lowSpaceThresholdBytes - 150)
        let active1URL = try XCTUnwrap(cache.fileURLForExternalWrite(bucket: .videoSegments, key: "active_1.seg"))
        try Data(repeating: 5, count: 80).write(to: active1URL)
        XCTAssertTrue(cache.registerExternalWrite(bucket: .videoSegments, key: "active_1.seg"))

        XCTAssertFalse(cache.contains(bucket: .videoSegments, key: "stale_0.seg"), "未保护的桶 3 分片应最先被低空间淘汰")
        XCTAssertFalse(cache.contains(bucket: .large1440, key: "p1.jpg"), "桶 3 仅剩受保护分片时低空间应跨到桶 2 淘汰")
        XCTAssertTrue(cache.contains(bucket: .videoSegments, key: "active_0.seg"), "受保护的活跃视频分片绝不能被低空间淘汰")
        XCTAssertTrue(cache.contains(bucket: .videoSegments, key: "active_1.seg"), "刚登记且受保护的分片必须保留")
        XCTAssertTrue(cache.contains(bucket: .thumb256, key: "t1.jpg"), "桶 1 在缺口已补足时必须保留")

        // 解除保护后再次触发低空间淘汰：桶 3 的 active_0 / active_1 按「桶 3 → 桶 2 → 桶 1」最先被回收，t1 仍保留
        cache.unprotect(prefix: "active_")
        let reclaimed = cache.evictForLowSpace(targetReclaimBytes: 180)
        XCTAssertEqual(reclaimed, 180)
        XCTAssertFalse(cache.contains(bucket: .videoSegments, key: "active_0.seg"))
        XCTAssertFalse(cache.contains(bucket: .videoSegments, key: "active_1.seg"))
        XCTAssertTrue(cache.contains(bucket: .thumb256, key: "t1.jpg"))
    }

    func testExistingFileURLTouchesLRUAndManagedCacheFileDetection() throws {
        let tmp = TempDir()
        let clock = LockedBox(Date(timeIntervalSince1970: 1_700_000_000))
        let quota = ThreeBucketQuota(totalBytes: 300, thumb256Bytes: 100, large1440Bytes: 100, videoSegmentsBytes: 100)
        let cache = ThreeBucketCache(
            cachesRoot: tmp.url,
            quota: quota,
            availableBytes: { 10 * 1024 * 1024 * 1024 },
            now: {
                clock.update { c in
                    c = c.addingTimeInterval(1)
                    return c
                }
            }
        )

        XCTAssertNil(cache.existingFileURL(bucket: .large1440, key: "missing.mp4"))
        XCTAssertTrue(cache.write(bucket: .large1440, key: "a.mp4", data: Data(repeating: 1, count: 50)))
        XCTAssertTrue(cache.write(bucket: .large1440, key: "b.mp4", data: Data(repeating: 2, count: 50)))

        // 命中 existingFileURL 必须刷新 a.mp4 的 LRU 访问序，使随后超配额时淘汰 b.mp4 而保留 a.mp4。
        let urlA = try XCTUnwrap(cache.existingFileURL(bucket: .large1440, key: "a.mp4"))
        XCTAssertTrue(ThreeBucketCache.isManagedCacheFile(urlA))
        XCTAssertFalse(ThreeBucketCache.isManagedCacheFile(tmp.url.appendingPathComponent("ppass-share/temp.mp4")))

        XCTAssertTrue(cache.write(bucket: .large1440, key: "c.mp4", data: Data(repeating: 3, count: 50)))
        XCTAssertTrue(cache.contains(bucket: .large1440, key: "a.mp4"))
        XCTAssertFalse(cache.contains(bucket: .large1440, key: "b.mp4"))
        XCTAssertTrue(cache.contains(bucket: .large1440, key: "c.mp4"))
    }

    func testBucket4PrefixLookupDeferredRemovalAndInflightSweep() throws {
        let tmp = TempDir()
        let quota = ThreeBucketQuota(totalBytes: 1_000, thumb256Bytes: 350, large1440Bytes: 250, videoSegmentsBytes: 200, originalsBytes: 200)
        let tenGb: Int64 = 10 * 1024 * 1024 * 1024
        let cache = ThreeBucketCache(cachesRoot: tmp.url, quota: quota, availableBytes: { tenGb })

        let h1 = String(repeating: "aa", count: 32)
        let h2 = String(repeating: "bb", count: 32)
        XCTAssertTrue(cache.write(bucket: .originals, key: "\(h1).heic", data: Data(repeating: 1, count: 80)))
        XCTAssertTrue(cache.write(bucket: .originals, key: "\(h2).jpg", data: Data(repeating: 2, count: 80)))
        XCTAssertEqual(cache.existingFileURL(bucket: .originals, matchingPrefix: "\(h1).")?.key, "\(h1).heic")

        // 活跃保护期间调用 respectProtection: true 删除 → 推迟到最后一个 unprotect 立即删除
        cache.protect(prefix: "\(h1).")
        cache.protect(prefix: "\(h1).")
        XCTAssertEqual(cache.removeEntries(bucket: .originals, matchingPrefix: "\(h1).", respectProtection: true), 0)
        XCTAssertTrue(cache.contains(bucket: .originals, key: "\(h1).heic"))
        cache.unprotect(prefix: "\(h1).")
        XCTAssertTrue(cache.contains(bucket: .originals, key: "\(h1).heic"))
        cache.unprotect(prefix: "\(h1).")
        XCTAssertFalse(cache.contains(bucket: .originals, key: "\(h1).heic"), "最后一个 protect 释放后必须立即清理延迟删除条目")

        // 冷启动清扫残留 .inflight-*.part，不影响正式文件
        let dir4 = cache.directory(for: .originals)
        let leftoverPart = dir4.appendingPathComponent(".inflight-\(UUID().uuidString).part")
        try Data(repeating: 9, count: 32).write(to: leftoverPart)
        cache.sweepInflightParts(in: .originals)
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftoverPart.path))
        XCTAssertTrue(cache.contains(bucket: .originals, key: "\(h2).jpg"))
    }

    func testEvictForLowSpaceAllowedBucketsPreservesPreviewAndThumbBuckets() throws {
        let tmp = TempDir()
        let quota = ThreeBucketQuota(
            totalBytes: 1_000,
            thumb256Bytes: 350,
            large1440Bytes: 250,
            videoSegmentsBytes: 200,
            originalsBytes: 200
        )
        let cache = ThreeBucketCache(cachesRoot: tmp.url, quota: quota, availableBytes: { 10 * 1024 * 1024 * 1024 })
        XCTAssertTrue(cache.write(bucket: .thumb256, key: "t1", data: Data(repeating: 1, count: 100)))
        XCTAssertTrue(cache.write(bucket: .large1440, key: "p1", data: Data(repeating: 2, count: 100)))
        XCTAssertTrue(cache.write(bucket: .videoSegments, key: "v1", data: Data(repeating: 3, count: 100)))
        XCTAssertTrue(cache.write(bucket: .originals, key: "o1.jpg", data: Data(repeating: 4, count: 100)))

        let reclaimed = cache.evictForLowSpace(
            targetReclaimBytes: 350,
            allowedBuckets: [.originals, .videoSegments]
        )
        XCTAssertEqual(reclaimed, 200, "限制回收桶时只能回收桶 4 与桶 3")
        XCTAssertFalse(cache.contains(bucket: .originals, key: "o1.jpg"))
        XCTAssertFalse(cache.contains(bucket: .videoSegments, key: "v1"))
        XCTAssertTrue(cache.contains(bucket: .large1440, key: "p1"), "桶 2 预览绝不可被跨桶淘汰")
        XCTAssertTrue(cache.contains(bucket: .thumb256, key: "t1"), "桶 1 缩略图绝不可被跨桶淘汰")
    }

    func testDeferredRemovalExcludedFromLookupsUntilLastUnprotectDeletesFile() throws {
        let tmp = TempDir()
        let cache = ThreeBucketCache(cachesRoot: tmp.url, availableBytes: { 10 * 1024 * 1024 * 1024 })
        let h1 = String(repeating: "cc", count: 32)
        let key = "\(h1).jpg"
        let payload = Data(repeating: 7, count: 120)
        XCTAssertTrue(cache.write(bucket: .originals, key: key, data: payload))

        cache.protect(prefix: h1)
        XCTAssertEqual(cache.removeEntries(bucket: .originals, matchingPrefix: "\(h1).", respectProtection: true), 0)

        // 旧保护租约释放前，文件仍留在磁盘供旧租约读取，但查找入口绝不再命中已标待删的坏条目
        XCTAssertTrue(cache.contains(bucket: .originals, key: key))
        XCTAssertNil(cache.existingFileURL(bucket: .originals, matchingPrefix: "\(h1)."))
        XCTAssertNil(cache.existingFileURL(bucket: .originals, key: key))
        XCTAssertNil(cache.read(bucket: .originals, key: key))

        // 最后一把保护锁解除后立即删除物理文件
        cache.unprotect(prefix: h1)
        XCTAssertFalse(cache.contains(bucket: .originals, key: key))
    }

    func testVersionedRemoveIgnoresStaleGenerationAfterReplacement() throws {
        let tmp = TempDir()
        let cache = ThreeBucketCache(cachesRoot: tmp.url, availableBytes: { 10 * 1024 * 1024 * 1024 })
        let h1 = String(repeating: "dd", count: 32)
        let key = "\(h1).jpg"
        XCTAssertTrue(cache.write(bucket: .originals, key: key, data: Data(repeating: 1, count: 80)))
        let hit1 = try XCTUnwrap(cache.existingVersionedFileURL(bucket: .originals, matchingPrefix: "\(h1)."))

        // 模拟被新好副本替换写入（产生新代次 gen2）
        let freshData = Data(repeating: 2, count: 96)
        guard let url = cache.fileURLForExternalWrite(bucket: .originals, key: key) else {
            return XCTFail("missing write url")
        }
        try freshData.write(to: url, options: .atomic)
        let gen2 = try XCTUnwrap(cache.registerExternalWriteWithGeneration(bucket: .originals, key: key))
        XCTAssertNotEqual(hit1.generation, gen2)

        // 旧代次 gen1 在无保护或有保护下调用 remove，均不得删除/隐藏新好副本 gen2
        cache.protect(prefix: h1)
        XCTAssertFalse(cache.remove(bucket: .originals, key: key, expectedGeneration: hit1.generation, respectProtection: true))
        XCTAssertNotNil(cache.existingFileURL(bucket: .originals, matchingPrefix: "\(h1)."))
        cache.unprotect(prefix: h1)
        XCTAssertFalse(cache.remove(bucket: .originals, key: key, expectedGeneration: hit1.generation, respectProtection: false))
        XCTAssertEqual(cache.read(bucket: .originals, key: key), freshData)

        // 只有代次与当前 gen2 完全一致时才允许移除
        XCTAssertTrue(cache.remove(bucket: .originals, key: key, expectedGeneration: gen2, respectProtection: true))
        XCTAssertFalse(cache.contains(bucket: .originals, key: key))
    }
}
