package com.hawkeyexb.ppass.transport

import android.net.Uri
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.PlaybackException
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSourceException
import androidx.media3.datasource.DataSpec
import com.hawkeyexb.ppass.cache.CACHE_LOW_SPACE_THRESHOLD_BYTES
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.cache.ThreeBucketQuota
import io.mockk.mockk
import java.io.ByteArrayOutputStream
import java.io.EOFException
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

@OptIn(UnstableApi::class)
class RangeSliceDataSourceTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private val hashMotion = "c3".repeat(32)
    private val hashLive = "d4".repeat(32)
    private val testUri = mockk<Uri>(relaxed = true)

    private fun deterministicBytes(size: Int, seed: Int = 17): ByteArray =
        ByteArray(size) { i -> ((i * 29 + seed) xor (i ushr 7)).toByte() }

    private fun spec(position: Long, length: Long = C.LENGTH_UNSET.toLong()): DataSpec =
        DataSpec.Builder()
            .setUri(testUri)
            .setPosition(position)
            .setLength(length)
            .build()

    private fun readFully(ds: DataSource, maxBytes: Int = Int.MAX_VALUE): ByteArray {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(512)
        var total = 0
        while (total < maxBytes) {
            val want = minOf(buf.size, maxBytes - total)
            val n = ds.read(buf, 0, want)
            if (n == C.RESULT_END_OF_INPUT) break
            assertTrue("read() must return positive count, got $n", n > 0)
            out.write(buf, 0, n)
            total += n
        }
        return out.toByteArray()
    }

    private class RecordingRangeReader(
        private val payload: ByteArray,
    ) : VideoRangeReader {
        override val totalSize: Long = payload.size.toLong()
        val requests = mutableListOf<Pair<Long, Int>>()
        var closed = false

        override fun readRange(offset: Long, length: Int): ByteArray {
            requests += offset to length
            if (offset < 0 || offset >= payload.size) return ByteArray(0)
            val end = minOf(payload.size.toLong(), offset + length).toInt()
            return payload.copyOfRange(offset.toInt(), end)
        }

        override fun cancel() = Unit

        override fun close() {
            closed = true
        }
    }

    @Test
    fun motionPhotoOffsetSliceReadsOnlyEmbeddedMp4RangeAndSkipsJpegPrefix() {
        // 模拟 Android motion_photo：[0, 5000) 为 JPEG，[5000, 9200) 为内嵌 MP4，[9200, 10000) 为尾随无关字节
        val fullBlob = deterministicBytes(10_000, seed = 41)
        val sliceOffset = 5_000L
        val sliceLength = 4_200L
        val cache = ThreeBucketCache(
            cacheRoot = tmp.newFolder("motion-cache"),
            quota = ThreeBucketQuota(1_000_000L, 400_000L, 300_000L, 300_000L),
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            log = {},
        )
        val reader = RecordingRangeReader(fullBlob)
        val irohFactory = IrohRangeDataSource.Factory(
            videoHash = hashMotion,
            cache = cache,
            readerFactory = { reader },
            segmentSizeBytes = 1024,
            log = {},
        )
        val slicedFactory = RangeSliceDataSource.Factory(
            upstreamFactory = irohFactory,
            spec = RangeSliceSpec(offset = sliceOffset, length = sliceLength),
        )

        // 1) 从位置 0 顺序读完切片，长度必须精确等于 sliceLength，内容等于 fullBlob[5000 until 9200]
        val ds = slicedFactory.createDataSource()
        assertEquals(sliceLength, ds.open(spec(0L)))
        val readSlice = readFully(ds)
        assertArrayEquals(
            fullBlob.copyOfRange(sliceOffset.toInt(), (sliceOffset + sliceLength).toInt()),
            readSlice,
        )
        assertEquals(C.RESULT_END_OF_INPUT, ds.read(ByteArray(16), 0, 16))
        ds.close()
        assertTrue(reader.closed)

        // 绝不拉取落在纯 JPEG 前缀区的分片（seg 0..3: [0, 4096)）或超出结尾的分片（seg 9: [9216, 10000)）
        val fetchedSegments = reader.requests.map { it.first / 1024L }.toSet()
        assertFalse("不得拉取 JPEG 前导分片 0..3", fetchedSegments.any { it < 4L })
        assertFalse("不得拉取切片之后的尾随分片 9", 9L in fetchedSegments)
        assertEquals(setOf(4L, 5L, 6L, 7L, 8L), fetchedSegments)

        // 2) 随机 seek 到 MP4 尾部（相对偏移 3900，读 300 字节）必须映射到 fullBlob[8900..9200)
        val tailDs = slicedFactory.createDataSource()
        assertEquals(300L, tailDs.open(spec(3900L, 300L)))
        assertArrayEquals(fullBlob.copyOfRange(8900, 9200), readFully(tailDs))
        tailDs.close()
    }

    @Test
    fun livePhotoZeroOffsetReadsFullMovSliceAndEnforcesBounds() {
        // 模拟 iPhone 独立 live_photo .MOV（offset == 0, length == 3500）
        val movBlob = deterministicBytes(3_500, seed = 99)
        val cache = ThreeBucketCache(
            cacheRoot = tmp.newFolder("live-cache"),
            quota = ThreeBucketQuota(1_000_000L, 400_000L, 300_000L, 300_000L),
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            log = {},
        )
        val irohFactory = IrohRangeDataSource.Factory(
            videoHash = hashLive,
            cache = cache,
            readerFactory = { RecordingRangeReader(movBlob) },
            segmentSizeBytes = 1024,
            log = {},
        )
        val slicedFactory = RangeSliceDataSource.Factory(
            upstreamFactory = irohFactory,
            sliceOffset = 0L,
            sliceLength = movBlob.size.toLong(),
        )

        val ds = slicedFactory.createDataSource()
        assertEquals(3_500L, ds.open(spec(0L)))
        assertArrayEquals(movBlob, readFully(ds))
        assertEquals(C.RESULT_END_OF_INPUT, ds.read(ByteArray(8), 0, 8))
        ds.close()

        // 恰好位于 slice 结尾应返回 0 并立即 EOF
        val eofDs = slicedFactory.createDataSource()
        assertEquals(0L, eofDs.open(spec(3_500L)))
        assertEquals(C.RESULT_END_OF_INPUT, eofDs.read(ByteArray(8), 0, 8))
        eofDs.close()

        // 越过 sliceLength 打开必须拒绝
        val oobDs = slicedFactory.createDataSource()
        try {
            oobDs.open(spec(3_501L))
            fail("position > sliceLength 应抛 DataSourceException")
        } catch (e: DataSourceException) {
            assertEquals(PlaybackException.ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE, e.reason)
        }
    }

    @Test
    fun truncatedUpstreamBlobRejectsWithEofInsteadOfSilentShortSlice() {
        val truncatedBlob = deterministicBytes(2_000)
        val cache = ThreeBucketCache(
            cacheRoot = tmp.newFolder("truncated-cache"),
            quota = ThreeBucketQuota(1_000_000L, 400_000L, 300_000L, 300_000L),
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            log = {},
        )
        val reader = RecordingRangeReader(truncatedBlob)
        val ds = RangeSliceDataSource(
            upstream = IrohRangeDataSource(hashMotion, cache, { reader }, segmentSizeBytes = 1024, log = {}),
            spec = RangeSliceSpec(offset = 1_500L, length = 1_000L), // 需要到 2500，但 blob 只有 2000
        )
        try {
            ds.open(spec(0L))
            fail("底层 blob 小于 offset+length 时必须在 open 阶段拒绝")
        } catch (_: EOFException) {
        }
        assertTrue("失败后必须关闭底层 reader", reader.closed)
        assertFalse("失败后必须解除桶前缀保护", cache.isProtected("${hashMotion}_000000.seg"))
    }

    @Test
    fun motionClipBucketWritesIntoBucket2Preview1440AndLeavesBucket3VideoSegmentEmpty() {
        val blob = deterministicBytes(4_096, seed = 73)
        val cache = ThreeBucketCache(
            cacheRoot = tmp.newFolder("bucket2-cache"),
            quota = ThreeBucketQuota(1_000_000L, 400_000L, 300_000L, 300_000L),
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            log = {},
        )
        val irohFactory = IrohRangeDataSource.Factory(
            videoHash = hashMotion,
            cache = cache,
            readerFactory = { RecordingRangeReader(blob) },
            segmentSizeBytes = 1024,
            cacheBucket = CacheBucket.PREVIEW_1440,
            log = {},
        )
        val slicedFactory = RangeSliceDataSource.Factory(
            upstreamFactory = irohFactory,
            spec = RangeSliceSpec(offset = 1_500L, length = 2_000L),
        )

        val ds = slicedFactory.createDataSource()
        assertEquals(2_000L, ds.open(spec(0L)))
        assertTrue("播放期间分片前缀必须受活跃保护", cache.isProtected("${hashMotion}_000001.seg"))
        assertArrayEquals(blob.copyOfRange(1_500, 3_500), readFully(ds))
        ds.close()
        assertFalse("关闭后必须解除分片前缀保护", cache.isProtected("${hashMotion}_000001.seg"))

        assertTrue(
            "MotionClip 分片必须写入桶 2（PREVIEW_1440）",
            cache.keys(CacheBucket.PREVIEW_1440).isNotEmpty(),
        )
        assertEquals(
            "MotionClip 绝对不能写入长视频流桶 3（VIDEO_SEGMENT）",
            emptyList<String>(),
            cache.keys(CacheBucket.VIDEO_SEGMENT),
        )
        assertEquals(0L, cache.bucketUsageBytes(CacheBucket.VIDEO_SEGMENT))
    }
}
