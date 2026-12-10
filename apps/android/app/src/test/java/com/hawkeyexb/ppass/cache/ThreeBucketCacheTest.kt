package com.hawkeyexb.ppass.cache

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class ThreeBucketCacheTest {

    @get:Rule
    val tmp = TemporaryFolder()

    @Test
    fun coldStartQuotaClampsLowNormalAndHighAvailableSpace() {
        // 低空间：1 GB 的 5% = 51.2 MiB → 夹紧到 150 MiB（35/25/20/20 → 52.5 / 37.5 / 30 / 30 MiB）
        val low = computeThreeBucketQuota(1024L * CACHE_MIB)
        assertEquals(150L * CACHE_MIB, low.totalBytes)
        assertEquals(150L * CACHE_MIB * 35L / 100L, low.thumb256Bytes)
        assertEquals(150L * CACHE_MIB * 25L / 100L, low.preview1440Bytes)
        assertEquals(30L * CACHE_MIB, low.videoSegmentBytes)
        assertEquals(30L * CACHE_MIB, low.originalsBytes)

        // 零或负数空间：安全夹紧到 150 MiB
        val zero = computeThreeBucketQuota(0L)
        assertEquals(150L * CACHE_MIB, zero.totalBytes)

        // 正常空间：10 GiB 的 5% = 512 MiB → 35/25/20/20 分配
        val normal = computeThreeBucketQuota(10L * 1024L * CACHE_MIB)
        assertEquals(512L * CACHE_MIB, normal.totalBytes)
        assertEquals((512L * CACHE_MIB * 35) / 100, normal.thumb256Bytes)
        assertEquals((512L * CACHE_MIB * 25) / 100, normal.preview1440Bytes)
        assertEquals((512L * CACHE_MIB * 20) / 100, normal.videoSegmentBytes)
        assertEquals(
            normal.totalBytes - normal.thumb256Bytes - normal.preview1440Bytes - normal.videoSegmentBytes,
            normal.originalsBytes,
        )

        // 大空间：100 GiB 的 5% = 5 GiB → 封顶 1500 MiB（525 / 375 / 300 / 300 MiB）
        val high = computeThreeBucketQuota(100L * 1024L * CACHE_MIB)
        assertEquals(1500L * CACHE_MIB, high.totalBytes)
        assertEquals(525L * CACHE_MIB, high.thumb256Bytes)
        assertEquals(375L * CACHE_MIB, high.preview1440Bytes)
        assertEquals(300L * CACHE_MIB, high.videoSegmentBytes)
        assertEquals(300L * CACHE_MIB, high.originalsBytes)
    }

    @Test
    fun bucketIsolationPreventsLargePreviewsVideosOrOriginalsFromEvictingThumb256() {
        val root = tmp.newFolder("cache-iso")
        var now = 1_000L
        val quota = ThreeBucketQuota(
            totalBytes = 400L,
            thumb256Bytes = 140L,
            preview1440Bytes = 100L,
            videoSegmentBytes = 80L,
            originalsBytes = 80L,
        )
        val cache = ThreeBucketCache(
            cacheRoot = root,
            quota = quota,
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            clockMs = { now += 100L; now },
        )

        // 桶 1 写入 100 字节（低于 140 限额）
        assertNotNull(cache.putBytes(CacheBucket.THUMB_256, "t1.jpg", ByteArray(50) { 1 }))
        assertNotNull(cache.putBytes(CacheBucket.THUMB_256, "t2.jpg", ByteArray(50) { 2 }))

        // 桶 2、桶 3 与桶 4 反复写入超出各自限额的数据
        assertNotNull(cache.putBytes(CacheBucket.PREVIEW_1440, "p1.jpg", ByteArray(60) { 3 }))
        assertNotNull(cache.putBytes(CacheBucket.PREVIEW_1440, "p2.jpg", ByteArray(60) { 4 }))
        assertNotNull(cache.putBytes(CacheBucket.VIDEO_SEGMENT, "v1.mp4", ByteArray(50) { 5 }))
        assertNotNull(cache.putBytes(CacheBucket.VIDEO_SEGMENT, "v2.mp4", ByteArray(50) { 6 }))
        assertNotNull(cache.putBytes(CacheBucket.ORIGINALS, "o1.jpg", ByteArray(50) { 7 }))
        assertNotNull(cache.putBytes(CacheBucket.ORIGINALS, "o2.jpg", ByteArray(50) { 8 }))

        // 桶 2 / 桶 3 / 桶 4 各自按纯字节 LRU 淘汰了旧文件
        assertNull("桶 2 旧文件应被本桶 LRU 淘汰", cache.getBytes(CacheBucket.PREVIEW_1440, "p1.jpg"))
        assertNotNull(cache.getBytes(CacheBucket.PREVIEW_1440, "p2.jpg"))
        assertNull("桶 3 旧文件应被本桶 LRU 淘汰", cache.getBytes(CacheBucket.VIDEO_SEGMENT, "v1.mp4"))
        assertNotNull(cache.getBytes(CacheBucket.VIDEO_SEGMENT, "v2.mp4"))
        assertNull("桶 4 旧文件应被本桶 LRU 淘汰", cache.getBytes(CacheBucket.ORIGINALS, "o1.jpg"))
        assertNotNull(cache.getBytes(CacheBucket.ORIGINALS, "o2.jpg"))

        // 桶 1 保底缩略图丝毫未动
        assertNotNull("桶 1 缩略图绝不被桶 2/3/4 挤出", cache.getBytes(CacheBucket.THUMB_256, "t1.jpg"))
        assertNotNull("桶 1 缩略图绝不被桶 2/3/4 挤出", cache.getBytes(CacheBucket.THUMB_256, "t2.jpg"))
        assertEquals(100L, cache.bucketUsageBytes(CacheBucket.THUMB_256))
    }

    @Test
    fun lowSpaceEvictsStrictlyInOrderBucket4ThenBucket3ThenBucket2ThenBucket1() {
        val root = tmp.newFolder("cache-low")
        var now = 1_000L
        var simulatedFree = 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES
        val quota = ThreeBucketQuota(
            totalBytes = 10_000L,
            thumb256Bytes = 3_500L,
            preview1440Bytes = 2_500L,
            videoSegmentBytes = 2_000L,
            originalsBytes = 2_000L,
        )
        val cache = ThreeBucketCache(
            cacheRoot = root,
            quota = quota,
            freeSpaceBytes = { simulatedFree },
            clockMs = { now += 100L; now },
        )

        cache.putBytes(CacheBucket.THUMB_256, "t1.jpg", ByteArray(100) { 1 })
        cache.putBytes(CacheBucket.PREVIEW_1440, "p1.jpg", ByteArray(100) { 2 })
        cache.putBytes(CacheBucket.VIDEO_SEGMENT, "v1.mp4", ByteArray(100) { 3 })
        cache.putBytes(CacheBucket.ORIGINALS, "o1.jpg", ByteArray(100) { 4 })

        // 第一次低空间：只差 80 字节，应只删桶 4
        simulatedFree = CACHE_LOW_SPACE_THRESHOLD_BYTES - 80L
        val freed1 = cache.enforceLowSpacePolicy()
        assertEquals(100L, freed1)
        assertNull("低空间应最先淘汰桶 4", cache.getBytes(CacheBucket.ORIGINALS, "o1.jpg"))
        assertNotNull("桶 3 在桶 4 足够释放时应保留", cache.getBytes(CacheBucket.VIDEO_SEGMENT, "v1.mp4"))
        assertNotNull("桶 2 在桶 4 足够释放时应保留", cache.getBytes(CacheBucket.PREVIEW_1440, "p1.jpg"))
        assertNotNull("桶 1 在桶 4 足够释放时应保留", cache.getBytes(CacheBucket.THUMB_256, "t1.jpg"))

        // 第二次低空间：仍差 80 字节，桶 4 已空，应淘汰桶 3、保留桶 2/桶 1
        simulatedFree = CACHE_LOW_SPACE_THRESHOLD_BYTES - 80L
        val freed2 = cache.enforceLowSpacePolicy()
        assertEquals(100L, freed2)
        assertNull("桶 4 空后应淘汰桶 3", cache.getBytes(CacheBucket.VIDEO_SEGMENT, "v1.mp4"))
        assertNotNull("桶 3 足够释放时桶 2 应保留", cache.getBytes(CacheBucket.PREVIEW_1440, "p1.jpg"))
        assertNotNull("桶 3 足够释放时桶 1 应保留", cache.getBytes(CacheBucket.THUMB_256, "t1.jpg"))

        // 第三次低空间：仍差 80 字节，桶 4/桶 3 均空，应淘汰桶 2、保留桶 1
        simulatedFree = CACHE_LOW_SPACE_THRESHOLD_BYTES - 80L
        val freed3 = cache.enforceLowSpacePolicy()
        assertEquals(100L, freed3)
        assertNull("桶 4/桶 3 空后应淘汰桶 2", cache.getBytes(CacheBucket.PREVIEW_1440, "p1.jpg"))
        assertNotNull("桶 2 足够释放时桶 1 仍应保留", cache.getBytes(CacheBucket.THUMB_256, "t1.jpg"))

        // 第四次低空间：桶 4/3/2 均空，最后才淘汰桶 1
        simulatedFree = CACHE_LOW_SPACE_THRESHOLD_BYTES - 80L
        val freed4 = cache.enforceLowSpacePolicy()
        assertEquals(100L, freed4)
        assertNull("桶 4/3/2 均空后最后淘汰桶 1", cache.getBytes(CacheBucket.THUMB_256, "t1.jpg"))
    }

    @Test
    fun clearAllRemovesThreeBucketsOnlyAndPreservesOfflineIndexAndLedger() {
        val dataDir = tmp.newFolder("app-data")
        val cacheDir = File(dataDir, "cache").apply { mkdirs() }
        val dbDir = File(dataDir, "databases").apply { mkdirs() }
        val offlineDb = File(dbDir, SqliteOfflineIndexStore.DB_NAME).apply { writeText("sqlite-offline-index") }
        val orderDb = File(dbDir, "backup-orders.db").apply { writeText("sqlite-backup-ledger") }
        val offlineIndex = InMemoryOfflineIndexStore()
        offlineIndex.replaceAssets(
            "daemon-1",
            listOf(com.hawkeyexb.ppass.proto.AssetMeta(hash = "h1", takenAt = 100L, mediaType = "photo")),
        )

        var memoryCleared = false
        val cache = ThreeBucketCache(
            cacheRoot = cacheDir,
            quota = computeThreeBucketQuota(10L * 1024L * CACHE_MIB),
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            onMemoryClear = { memoryCleared = true },
            log = {},
        )

        cache.putBytes(CacheBucket.THUMB_256, "t1.jpg", ByteArray(40) { 1 })
        cache.putBytes(CacheBucket.PREVIEW_1440, "p1.jpg", ByteArray(50) { 2 })
        cache.putBytes(CacheBucket.VIDEO_SEGMENT, "v1.mp4", ByteArray(60) { 3 })
        cache.putBytes(CacheBucket.ORIGINALS, "o1.jpg", ByteArray(70) { 4 })
        assertEquals(220L, cache.totalUsageBytes())

        val freed = cache.clearAll()
        assertEquals(220L, freed)
        assertEquals(0L, cache.totalUsageBytes())
        assertTrue("清理缓存应同步清理内存预览缓存", memoryCleared)

        // 离线元数据索引与备份账本必须完好保留
        assertTrue("清理缓存不得删除离线元数据 SQLite", offlineDb.isFile)
        assertTrue("清理缓存不得删除备份账本 SQLite", orderDb.isFile)
        assertEquals(1, offlineIndex.loadAssets("daemon-1").size)
        assertFalse(File(cache.bucketDir(CacheBucket.THUMB_256), "t1.jpg").exists())
    }

    @Test
    fun safeKeyValidationAndSanitizeBlockPathTraversal() {
        val hash = "a1".repeat(32)
        assertTrue(ThreeBucketCache.isSafeKey("${hash}_000001.seg"))
        assertFalse(ThreeBucketCache.isSafeKey(""))
        assertFalse(ThreeBucketCache.isSafeKey(".."))
        assertFalse(ThreeBucketCache.isSafeKey("../evil.seg"))
        assertFalse(ThreeBucketCache.isSafeKey("a/b.seg"))
        assertFalse(ThreeBucketCache.isSafeKey(".hidden.seg"))
        assertFalse(ThreeBucketCache.isSafeKey("part.tmp"))
        assertFalse(ThreeBucketCache.isSafeKey("x".repeat(129)))

        val root = tmp.newFolder("cache-safe")
        val cache = ThreeBucketCache(
            cacheRoot = root,
            quota = computeThreeBucketQuota(10L * 1024L * CACHE_MIB),
        )
        val bucketCanonical = cache.bucketDir(CacheBucket.VIDEO_SEGMENT).apply { mkdirs() }.canonicalFile
        assertEquals(bucketCanonical, cache.fileFor(CacheBucket.VIDEO_SEGMENT, "..").canonicalFile.parentFile)
        assertEquals(bucketCanonical, cache.fileFor(CacheBucket.VIDEO_SEGMENT, "../evil").canonicalFile.parentFile)
        assertNull(cache.fileForExternalWrite(CacheBucket.VIDEO_SEGMENT, "../evil.seg"))
        assertFalse(cache.registerExternalWrite(CacheBucket.VIDEO_SEGMENT, "../evil.seg"))
    }

    @Test
    fun externalSegmentWriteAccountingAndDeterministicSameMsLru() {
        val root = tmp.newFolder("cache-ext-lru")
        val fixedClock = 1_700_000_000_000L
        val quota = ThreeBucketQuota(
            totalBytes = 400L,
            thumb256Bytes = 160L,
            preview1440Bytes = 120L,
            videoSegmentBytes = 120L,
        )
        val cache = ThreeBucketCache(
            cacheRoot = root,
            quota = quota,
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            clockMs = { fixedClock },
        )

        val hash = "ab".repeat(32)
        assertFalse(cache.registerExternalWrite(CacheBucket.VIDEO_SEGMENT, "${hash}_missing.seg"))

        // 外部写入两片各 50B（共 100B <= 120B）
        val seg0 = cache.fileForExternalWrite(CacheBucket.VIDEO_SEGMENT, "${hash}_0.seg")!!
        val seg1 = cache.fileForExternalWrite(CacheBucket.VIDEO_SEGMENT, "${hash}_1.seg")!!
        seg0.writeBytes(ByteArray(50) { 1 })
        assertTrue(cache.registerExternalWrite(CacheBucket.VIDEO_SEGMENT, "${hash}_0.seg"))
        seg1.writeBytes(ByteArray(50) { 2 })
        cache.onFileWritten(CacheBucket.VIDEO_SEGMENT, seg1)

        assertEquals(100L, cache.bucketUsageBytes(CacheBucket.VIDEO_SEGMENT))
        assertEquals(100L, cache.totalUsageBytes())
        assertEquals(setOf("${hash}_0.seg", "${hash}_1.seg"), cache.keys(CacheBucket.VIDEO_SEGMENT).toSet())

        // 同一毫秒内读取 seg0 刷新访问序，再外部写入 seg2（50B）触发单桶 LRU：最旧未访问的 seg1 应被淘汰
        assertNotNull(cache.getBytes(CacheBucket.VIDEO_SEGMENT, "${hash}_0.seg"))
        val seg2 = cache.fileForExternalWrite(CacheBucket.VIDEO_SEGMENT, "${hash}_2.seg")!!
        seg2.writeBytes(ByteArray(50) { 3 })
        assertTrue(cache.registerExternalWrite(CacheBucket.VIDEO_SEGMENT, "${hash}_2.seg"))

        assertTrue(seg0.exists())
        assertFalse("同毫秒内未访问的旧分片应被确定性 LRU 淘汰", seg1.exists())
        assertTrue(seg2.exists())
        assertEquals(100L, cache.bucketUsageBytes(CacheBucket.VIDEO_SEGMENT))
    }

    @Test
    fun protectPreventsSingleBucketLruAndUnprotectReclaimsOverQuotaSegments() {
        val root = tmp.newFolder("cache-protect-lru")
        var now = 1_000L
        val quota = ThreeBucketQuota(
            totalBytes = 300L,
            thumb256Bytes = 120L,
            preview1440Bytes = 80L,
            videoSegmentBytes = 100L,
        )
        val cache = ThreeBucketCache(
            cacheRoot = root,
            quota = quota,
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            clockMs = { now += 100L; now },
        )

        // 空前缀与非法前缀不得误保护缓存
        cache.protect("")
        cache.protect("..")

        // 可重入 protect
        cache.protect("vidA_")
        cache.protect("vidA_")
        assertTrue(cache.isProtected("vidA_0.seg"))
        assertFalse(cache.isProtected("vidB_0.seg"))

        assertNotNull(cache.putBytes(CacheBucket.VIDEO_SEGMENT, "vidA_0.seg", ByteArray(40) { 1 }))
        assertNotNull(cache.putBytes(CacheBucket.VIDEO_SEGMENT, "vidA_1.seg", ByteArray(40) { 2 }))
        assertNotNull(cache.putBytes(CacheBucket.VIDEO_SEGMENT, "vidB_0.seg", ByteArray(20) { 3 }))

        // 外部写入未保护的 vidB_1（40B）并调用 onFileWritten：应淘汰 vidB_0 而保留受保护的 vidA_0 / vidA_1
        val b1 = cache.fileForExternalWrite(CacheBucket.VIDEO_SEGMENT, "vidB_1.seg")!!
        b1.writeBytes(ByteArray(40) { 4 })
        cache.onFileWritten(CacheBucket.VIDEO_SEGMENT, b1)
        assertNotNull(cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "vidA_0.seg"))
        assertNotNull(cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "vidA_1.seg"))
        assertNull(cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "vidB_0.seg"))

        // 仅解除一次保护时仍受保护
        cache.unprotect("vidA_")
        assertTrue(cache.isProtected("vidA_0.seg"))

        // 写入受保护分片 vidA_2（40B）使桶 3 暂达 120B（> 100B 配额）
        assertNotNull(cache.putBytes(CacheBucket.VIDEO_SEGMENT, "vidA_2.seg", ByteArray(40) { 5 }))
        assertEquals(120L, cache.bucketUsageBytes(CacheBucket.VIDEO_SEGMENT))

        // 彻底解除保护后立即回收至 100B 配额内，最旧的 vidA_0 被淘汰，后续写入继续按 LRU 淘汰剩余分片
        cache.unprotect("vidA_")
        assertFalse(cache.isProtected("vidA_0.seg"))
        assertNull(cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "vidA_0.seg"))
        assertEquals(80L, cache.bucketUsageBytes(CacheBucket.VIDEO_SEGMENT))

        assertNotNull(cache.putBytes(CacheBucket.VIDEO_SEGMENT, "vidD_0.seg", ByteArray(50) { 6 }))
        assertNull(cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "vidA_1.seg"))
        assertNotNull(cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "vidA_2.seg"))
        assertNotNull(cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "vidD_0.seg"))
        assertEquals(90L, cache.bucketUsageBytes(CacheBucket.VIDEO_SEGMENT))
    }

    @Test
    fun protectSurvivesLowSpaceCrossBucketEvictionAndReclaimsAfterUnprotect() {
        val root = tmp.newFolder("cache-protect-low")
        var now = 1_000L
        var simulatedFree = 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES
        val quota = ThreeBucketQuota(
            totalBytes = 1_000L,
            thumb256Bytes = 400L,
            preview1440Bytes = 300L,
            videoSegmentBytes = 300L,
        )
        val cache = ThreeBucketCache(
            cacheRoot = root,
            quota = quota,
            freeSpaceBytes = { simulatedFree },
            clockMs = { now += 100L; now },
        )

        cache.protect("active_")
        assertNotNull(cache.putBytes(CacheBucket.THUMB_256, "t1.jpg", ByteArray(100) { 1 }))
        assertNotNull(cache.putBytes(CacheBucket.PREVIEW_1440, "p1.jpg", ByteArray(100) { 2 }))
        assertNotNull(cache.putBytes(CacheBucket.VIDEO_SEGMENT, "active_0.seg", ByteArray(100) { 3 }))
        assertNotNull(cache.putBytes(CacheBucket.VIDEO_SEGMENT, "stale_0.seg", ByteArray(100) { 4 }))

        // 模拟可用空间低于 1 GB（差 150B），经 onFileWritten 登记 active_1.seg 触发低空间清理：
        // 桶 3 仅能清理未受保护的 stale_0（100B），随后跨到桶 2 清理 p1（100B），active_0 与 active_1 均保留。
        simulatedFree = CACHE_LOW_SPACE_THRESHOLD_BYTES - 150L
        val active1 = cache.fileForExternalWrite(CacheBucket.VIDEO_SEGMENT, "active_1.seg")!!
        active1.writeBytes(ByteArray(80) { 5 })
        cache.onFileWritten(CacheBucket.VIDEO_SEGMENT, active1)

        assertNull("未保护的桶 3 分片应最先被低空间淘汰", cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "stale_0.seg"))
        assertNull("桶 3 仅剩受保护分片时低空间应跨到桶 2 淘汰", cache.getFileIfPresent(CacheBucket.PREVIEW_1440, "p1.jpg"))
        assertNotNull("受保护的活跃视频分片绝不能被低空间淘汰", cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "active_0.seg"))
        assertNotNull("刚登记且受保护的分片必须保留", cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "active_1.seg"))
        assertNotNull("桶 1 在缺口已补足时必须保留", cache.getFileIfPresent(CacheBucket.THUMB_256, "t1.jpg"))

        // 解除保护后再次触发低空间策略：桶 3 的 active_0 / active_1 按「桶 3 → 桶 2 → 桶 1」优先回收，t1 仍保留
        cache.unprotect("active_")
        val freed = cache.enforceLowSpacePolicy()
        assertEquals(180L, freed)
        assertNull(cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "active_0.seg"))
        assertNull(cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "active_1.seg"))
        assertNotNull(cache.getFileIfPresent(CacheBucket.THUMB_256, "t1.jpg"))
    }

    @Test
    fun bucket4PrefixHelpersReclaimAndSweepInflightTempFilesRespectProtection() {
        val root = tmp.newFolder("cache-b4-ops")
        val quota = ThreeBucketQuota(
            totalBytes = 1_000L,
            thumb256Bytes = 350L,
            preview1440Bytes = 250L,
            videoSegmentBytes = 200L,
            originalsBytes = 200L,
        )
        val cache = ThreeBucketCache(
            cacheRoot = root,
            quota = quota,
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
        )

        val hashA = "a1".repeat(32)
        val hashB = "b2".repeat(32)
        val fileA = cache.putBytes(CacheBucket.ORIGINALS, "${hashA}.jpg", ByteArray(60) { 1 })!!
        val fileB = cache.putBytes(CacheBucket.ORIGINALS, "${hashB}.heic", ByteArray(80) { 2 })!!
        val part = File(cache.bucketDir(CacheBucket.ORIGINALS), ".inflight-dead.part").apply { writeText("partial") }
        val nativeFetchDir = File(cache.bucketDir(CacheBucket.ORIGINALS), ".fetch/fetch-1").apply {
            mkdirs()
            File(this, "chunk.tmp").writeText("native-fetch")
        }

        assertEquals(fileA.absolutePath, cache.findByPrefix(CacheBucket.ORIGINALS, "$hashA.")?.absolutePath)
        assertEquals(2, cache.sweepInflightTempFiles(CacheBucket.ORIGINALS))
        assertFalse(part.exists())
        assertFalse("冷启动 sweepInflightTempFiles 必须清扫桶 4 遗留 .fetch 目录", nativeFetchDir.parentFile.exists())
        assertEquals(140L, cache.bucketUsageBytes(CacheBucket.ORIGINALS))

        // 受保护期间 removeByPrefixIfUnprotected 不得删；解除保护后立即清除
        cache.protect("$hashA.")
        assertEquals(0L, cache.removeByPrefixIfUnprotected(CacheBucket.ORIGINALS, "$hashA."))
        assertTrue(fileA.isFile)
        cache.unprotect("$hashA.")
        assertEquals(60L, cache.removeByPrefixIfUnprotected(CacheBucket.ORIGINALS, "$hashA."))
        assertFalse(fileA.exists())

        // reclaimBytes 按 4->3->2->1 回收
        assertEquals(80L, cache.reclaimBytes(50L))
        assertFalse(fileB.exists())
    }

    @Test
    fun reclaimBytesWithIsolatedOrderNeverTouchesThumb256OrPreview1440() {
        val root = tmp.newFolder("cache-isolated-reclaim")
        val quota = ThreeBucketQuota(
            totalBytes = 10_000L,
            thumb256Bytes = 3_500L,
            preview1440Bytes = 2_500L,
            videoSegmentBytes = 2_000L,
            originalsBytes = 2_000L,
        )
        val cache = ThreeBucketCache(
            cacheRoot = root,
            quota = quota,
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
        )
        cache.putBytes(CacheBucket.THUMB_256, "t.jpg", ByteArray(200) { 1 })
        cache.putBytes(CacheBucket.PREVIEW_1440, "p.jpg", ByteArray(200) { 2 })
        cache.putBytes(CacheBucket.VIDEO_SEGMENT, "v.mp4", ByteArray(150) { 3 })
        cache.putBytes(CacheBucket.ORIGINALS, "${"11".repeat(32)}.jpg", ByteArray(100) { 4 })

        val freed = cache.reclaimBytes(500L, CacheBucket.ISOLATED_RECLAIM_ORDER)
        assertEquals(250L, freed)
        assertNull(cache.getFileIfPresent(CacheBucket.ORIGINALS, "${"11".repeat(32)}.jpg"))
        assertNull(cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "v.mp4"))
        assertNotNull("隔离回收绝不可删除桶 2 预览", cache.getFileIfPresent(CacheBucket.PREVIEW_1440, "p.jpg"))
        assertNotNull("隔离回收绝不可删除桶 1 缩略图", cache.getFileIfPresent(CacheBucket.THUMB_256, "t.jpg"))
    }
}
