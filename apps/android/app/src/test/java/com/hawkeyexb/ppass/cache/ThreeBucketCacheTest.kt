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
        // 低空间：1 GB 的 5% = 51.2 MiB → 夹紧到 150 MiB（60 / 45 / 45 MiB）
        val low = computeThreeBucketQuota(1024L * CACHE_MIB)
        assertEquals(150L * CACHE_MIB, low.totalBytes)
        assertEquals(60L * CACHE_MIB, low.thumb256Bytes)
        assertEquals(45L * CACHE_MIB, low.preview1440Bytes)
        assertEquals(45L * CACHE_MIB, low.videoSegmentBytes)

        // 零或负数空间：安全夹紧到 150 MiB
        val zero = computeThreeBucketQuota(0L)
        assertEquals(150L * CACHE_MIB, zero.totalBytes)

        // 正常空间：10 GiB 的 5% = 512 MiB → 40/30/30 分配
        val normal = computeThreeBucketQuota(10L * 1024L * CACHE_MIB)
        assertEquals(512L * CACHE_MIB, normal.totalBytes)
        assertEquals((512L * CACHE_MIB * 40) / 100, normal.thumb256Bytes)
        assertEquals((512L * CACHE_MIB * 30) / 100, normal.preview1440Bytes)
        assertEquals(
            normal.totalBytes - normal.thumb256Bytes - normal.preview1440Bytes,
            normal.videoSegmentBytes,
        )

        // 大空间：100 GiB 的 5% = 5 GiB → 封顶 1500 MiB（600 / 450 / 450 MiB）
        val high = computeThreeBucketQuota(100L * 1024L * CACHE_MIB)
        assertEquals(1500L * CACHE_MIB, high.totalBytes)
        assertEquals(600L * CACHE_MIB, high.thumb256Bytes)
        assertEquals(450L * CACHE_MIB, high.preview1440Bytes)
        assertEquals(450L * CACHE_MIB, high.videoSegmentBytes)
    }

    @Test
    fun bucketIsolationPreventsLargePreviewsOrVideosFromEvictingThumb256() {
        val root = tmp.newFolder("cache-iso")
        var now = 1_000L
        val quota = ThreeBucketQuota(
            totalBytes = 300L,
            thumb256Bytes = 120L,
            preview1440Bytes = 90L,
            videoSegmentBytes = 90L,
        )
        val cache = ThreeBucketCache(
            cacheRoot = root,
            quota = quota,
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            clockMs = { now += 100L; now },
        )

        // 桶 1 写入 100 字节（低于 120 限额）
        assertNotNull(cache.putBytes(CacheBucket.THUMB_256, "t1.jpg", ByteArray(50) { 1 }))
        assertNotNull(cache.putBytes(CacheBucket.THUMB_256, "t2.jpg", ByteArray(50) { 2 }))

        // 桶 2 与桶 3 反复写入超出各自 90 字节限额的数据
        assertNotNull(cache.putBytes(CacheBucket.PREVIEW_1440, "p1.jpg", ByteArray(60) { 3 }))
        assertNotNull(cache.putBytes(CacheBucket.PREVIEW_1440, "p2.jpg", ByteArray(60) { 4 }))
        assertNotNull(cache.putBytes(CacheBucket.VIDEO_SEGMENT, "v1.mp4", ByteArray(60) { 5 }))
        assertNotNull(cache.putBytes(CacheBucket.VIDEO_SEGMENT, "v2.mp4", ByteArray(60) { 6 }))

        // 桶 2 与桶 3 各自按 LRU 淘汰了旧文件
        assertNull("桶 2 旧文件应被本桶 LRU 淘汰", cache.getBytes(CacheBucket.PREVIEW_1440, "p1.jpg"))
        assertNotNull(cache.getBytes(CacheBucket.PREVIEW_1440, "p2.jpg"))
        assertNull("桶 3 旧文件应被本桶 LRU 淘汰", cache.getBytes(CacheBucket.VIDEO_SEGMENT, "v1.mp4"))
        assertNotNull(cache.getBytes(CacheBucket.VIDEO_SEGMENT, "v2.mp4"))

        // 桶 1 保底缩略图丝毫未动
        assertNotNull("桶 1 缩略图绝不被桶 2/桶 3 挤出", cache.getBytes(CacheBucket.THUMB_256, "t1.jpg"))
        assertNotNull("桶 1 缩略图绝不被桶 2/桶 3 挤出", cache.getBytes(CacheBucket.THUMB_256, "t2.jpg"))
        assertEquals(100L, cache.bucketUsageBytes(CacheBucket.THUMB_256))
    }

    @Test
    fun lowSpaceEvictsStrictlyInOrderBucket3ThenBucket2ThenBucket1() {
        val root = tmp.newFolder("cache-low")
        var now = 1_000L
        var simulatedFree = 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES
        val quota = ThreeBucketQuota(
            totalBytes = 10_000L,
            thumb256Bytes = 4_000L,
            preview1440Bytes = 3_000L,
            videoSegmentBytes = 3_000L,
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

        // 第一次低空间：只差 80 字节，应只删桶 3
        simulatedFree = CACHE_LOW_SPACE_THRESHOLD_BYTES - 80L
        val freed1 = cache.enforceLowSpacePolicy()
        assertEquals(100L, freed1)
        assertNull("低空间应最先淘汰桶 3", cache.getBytes(CacheBucket.VIDEO_SEGMENT, "v1.mp4"))
        assertNotNull("桶 2 在桶 3 足够释放时应保留", cache.getBytes(CacheBucket.PREVIEW_1440, "p1.jpg"))
        assertNotNull("桶 1 在桶 3 足够释放时应保留", cache.getBytes(CacheBucket.THUMB_256, "t1.jpg"))

        // 第二次低空间：仍差 80 字节，桶 3 已空，应淘汰桶 2、保留桶 1
        simulatedFree = CACHE_LOW_SPACE_THRESHOLD_BYTES - 80L
        val freed2 = cache.enforceLowSpacePolicy()
        assertEquals(100L, freed2)
        assertNull("桶 3 空后应淘汰桶 2", cache.getBytes(CacheBucket.PREVIEW_1440, "p1.jpg"))
        assertNotNull("桶 2 足够释放时桶 1 仍应保留", cache.getBytes(CacheBucket.THUMB_256, "t1.jpg"))

        // 第三次低空间：桶 3、桶 2 均空，最后才淘汰桶 1
        simulatedFree = CACHE_LOW_SPACE_THRESHOLD_BYTES - 80L
        val freed3 = cache.enforceLowSpacePolicy()
        assertEquals(100L, freed3)
        assertNull("桶 3 与桶 2 均空后最后淘汰桶 1", cache.getBytes(CacheBucket.THUMB_256, "t1.jpg"))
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
        assertEquals(150L, cache.totalUsageBytes())

        val freed = cache.clearAll()
        assertEquals(150L, freed)
        assertEquals(0L, cache.totalUsageBytes())
        assertTrue("清理缓存应同步清理内存预览缓存", memoryCleared)

        // 离线元数据索引与备份账本必须完好保留
        assertTrue("清理缓存不得删除离线元数据 SQLite", offlineDb.isFile)
        assertTrue("清理缓存不得删除备份账本 SQLite", orderDb.isFile)
        assertEquals(1, offlineIndex.loadAssets("daemon-1").size)
        assertFalse(File(cache.bucketDir(CacheBucket.THUMB_256), "t1.jpg").exists())
    }
}
