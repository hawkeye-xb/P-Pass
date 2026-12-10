// 缓存失效联动与三桶有界缓存守卫（#2174 按 #1732 定案从 MOB-04 纯内存缓存升级为三桶有界 LRU 磁盘缓存）。
package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.cache.CACHE_MAX_TOTAL_BYTES
import com.hawkeyexb.ppass.cache.CACHE_MIN_TOTAL_BYTES
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.cache.computeThreeBucketQuota
import com.hawkeyexb.ppass.proto.ThumbSize
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class CacheRedlineTest {

    // ── 红线①：timeline 结果集缩小 → 逐出对应条目 ──

    @Test
    fun staleThumbKeys_evictsHashesNotInCurrentSet() {
        val keys = listOf("aaa/256", "aaa/1440", "bbb/256", "ccc/256")
        assertEquals(
            listOf("bbb/256", "ccc/256"),
            staleThumbKeys(keys, setOf("aaa")),
        )
    }

    @Test
    fun staleThumbKeys_keepsAllSizesForKnownHashes() {
        assertEquals(
            emptyList<String>(),
            staleThumbKeys(listOf("aaa/256", "aaa/1024", "aaa/1440"), setOf("aaa")),
        )
    }

    @Test
    fun staleThumbKeys_emptyCurrentSetEvictsEverything() {
        val keys = listOf("aaa/256", "bbb/1440")
        assertEquals(keys, staleThumbKeys(keys, emptySet()))
    }

    @Test
    fun staleThumbKeys_emptyKeysNoop() {
        assertEquals(emptyList<String>(), staleThumbKeys(emptyList(), setOf("aaa")))
    }

    // ── 四桶有界与物理隔离守卫（替代旧 MOB-04 禁止落盘规则） ──

    @Test
    fun fourBucketQuotaIsAlwaysBoundedAndIsolated() {
        val buckets = CacheBucket.entries
        assertEquals(4, buckets.size)
        assertEquals(4, buckets.map { it.dirName }.toSet().size)
        assertEquals(100, buckets.sumOf { it.ratioPercent })
        assertEquals(
            listOf(
                CacheBucket.ORIGINALS,
                CacheBucket.VIDEO_SEGMENT,
                CacheBucket.PREVIEW_1440,
                CacheBucket.THUMB_256,
            ),
            CacheBucket.LOW_SPACE_EVICTION_ORDER,
        )

        val low = computeThreeBucketQuota(1L)
        val high = computeThreeBucketQuota(Long.MAX_VALUE / 2)
        assertEquals(CACHE_MIN_TOTAL_BYTES, low.totalBytes)
        assertEquals(CACHE_MAX_TOTAL_BYTES, high.totalBytes)
        assertTrue(high.thumb256Bytes <= CacheBucket.THUMB_256.maxBytes)
        assertTrue(high.preview1440Bytes <= CacheBucket.PREVIEW_1440.maxBytes)
        assertTrue(high.videoSegmentBytes <= CacheBucket.VIDEO_SEGMENT.maxBytes)
        assertTrue(high.originalsBytes <= CacheBucket.ORIGINALS.maxBytes)
    }

    @Test
    fun thumbSizesRouteToIsolatedBuckets() {
        assertEquals(CacheBucket.THUMB_256, cacheBucketForThumb(ThumbSize.S256))
        assertEquals(CacheBucket.PREVIEW_1440, cacheBucketForThumb(ThumbSize.S1024))
        assertEquals(CacheBucket.PREVIEW_1440, cacheBucketForThumb(ThumbSize.S1440))
    }
}
