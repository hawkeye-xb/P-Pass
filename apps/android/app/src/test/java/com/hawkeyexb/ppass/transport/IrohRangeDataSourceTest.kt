package com.hawkeyexb.ppass.transport

import android.net.Uri
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.PlaybackException
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSourceException
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TransferListener
import com.hawkeyexb.ppass.cache.CACHE_LOW_SPACE_THRESHOLD_BYTES
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.cache.ThreeBucketQuota
import io.mockk.mockk
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.IOException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

@OptIn(UnstableApi::class)
class IrohRangeDataSourceTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private val hashA = "a1".repeat(32)
    private val hashB = "b2".repeat(32)
    private val testUri = mockk<Uri>(relaxed = true)

    private fun deterministicBytes(size: Int): ByteArray =
        ByteArray(size) { i -> ((i * 31 + 7) xor (i ushr 8)).toByte() }

    private fun readFully(ds: DataSource, maxBytes: Int = Int.MAX_VALUE): ByteArray {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(1024)
        var total = 0
        while (total < maxBytes) {
            val want = minOf(buf.size, maxBytes - total)
            val n = ds.read(buf, 0, want)
            if (n == C.RESULT_END_OF_INPUT) break
            assertTrue("read() must return positive byte count when want=$want, got $n", n > 0)
            out.write(buf, 0, n)
            total += n
        }
        return out.toByteArray()
    }

    private fun spec(position: Long, length: Long = C.LENGTH_UNSET.toLong()): DataSpec =
        DataSpec.Builder()
            .setUri(testUri)
            .setPosition(position)
            .setLength(length)
            .build()

    private class FakeRangeReader(
        private val payload: ByteArray,
        private val maxChunkBytes: Int = Int.MAX_VALUE,
    ) : VideoRangeReader {
        override val totalSize: Long = payload.size.toLong()
        val requests = mutableListOf<Pair<Long, Int>>()
        var cancelled = false
        var closed = false

        override fun readRange(offset: Long, length: Int): ByteArray {
            requests += offset to length
            if (offset < 0 || offset >= payload.size) return ByteArray(0)
            val end = minOf(payload.size.toLong(), offset + minOf(length, maxChunkBytes)).toInt()
            return payload.copyOfRange(offset.toInt(), end)
        }

        override fun cancel() {
            cancelled = true
        }

        override fun close() {
            closed = true
        }
    }

    @Test
    fun randomRangeReadsAndTailMoovSeekFetchOnlyNeededSegments() {
        val payload = deterministicBytes(40_000)
        val cache = ThreeBucketCache(
            cacheRoot = tmp.newFolder("cache-seek"),
            quota = ThreeBucketQuota(1_000_000L, 400_000L, 300_000L, 300_000L),
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            log = {},
        )
        val reader = FakeRangeReader(payload)
        val ds = IrohRangeDataSource(
            videoHash = hashA,
            cache = cache,
            readerFactory = { reader },
            segmentSizeBytes = 4096,
            log = {},
        )

        // 1) 打开偏移 0，只读文件头 128 字节（模拟 MP4 ftyp 探测）
        assertEquals(40_000L, ds.open(spec(0L)))
        val head = readFully(ds, maxBytes = 128)
        assertArrayEquals(payload.copyOfRange(0, 128), head)
        ds.close()
        assertTrue(reader.closed)

        // 2) 直接跳到文件尾部读最后 2000 字节（模拟 MP4 尾部 moov 索引寻址）
        assertEquals(2_000L, ds.open(spec(38_000L)))
        val tail = readFully(ds)
        assertArrayEquals(payload.copyOfRange(38_000, 40_000), tail)
        assertEquals(C.RESULT_END_OF_INPUT, ds.read(ByteArray(16), 0, 16))
        ds.close()

        // 仅按需拉取了首片(seg 0)与尾片(seg 9)，中间 1..8 分片绝未预下载
        assertEquals(listOf(0L to 4096, 36_864L to 3136), reader.requests)
        assertEquals(
            setOf("${hashA}_000000.seg", "${hashA}_000009.seg"),
            cache.keys(CacheBucket.VIDEO_SEGMENT).toSet(),
        )

        // 3) 再次读取已缓存分片内的任意偏移，必须直接命中桶 3 缓存且零网络请求
        val beforeCalls = reader.requests.size
        assertEquals(200L, ds.open(spec(100L, 200L)))
        assertArrayEquals(payload.copyOfRange(100, 300), readFully(ds))
        ds.close()

        assertEquals(500L, ds.open(spec(38_500L, 500L)))
        assertArrayEquals(payload.copyOfRange(38_500, 39_000), readFully(ds))
        ds.close()
        assertEquals("已缓存分片不得重复拉取", beforeCalls, reader.requests.size)
    }

    @Test
    fun crossSegmentBoundaryReadBoundedLengthOutOfRangeAndTransferListener() {
        val payload = deterministicBytes(10_000)
        val cache = ThreeBucketCache(
            cacheRoot = tmp.newFolder("cache-bounds"),
            quota = ThreeBucketQuota(1_000_000L, 400_000L, 300_000L, 300_000L),
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            log = {},
        )
        var initCount = 0
        var startCount = 0
        var endCount = 0
        val transferred = AtomicInteger(0)

        val ds = IrohRangeDataSource(
            videoHash = hashA,
            cache = cache,
            readerFactory = { FakeRangeReader(payload) },
            segmentSizeBytes = 4096,
            log = {},
        )
        ds.addTransferListener(
            object : TransferListener {
                override fun onTransferInitializing(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean) {
                    assertTrue(isNetwork)
                    initCount++
                }

                override fun onTransferStart(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean) {
                    startCount++
                }

                override fun onBytesTransferred(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean, bytesTransferred: Int) {
                    transferred.addAndGet(bytesTransferred)
                }

                override fun onTransferEnd(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean) {
                    endCount++
                }
            },
        )

        // 跨 seg 0 与 seg 1 读取 [3900, 4400)
        assertEquals(500L, ds.open(spec(3900L, 500L)))
        assertEquals(0, ds.read(ByteArray(16), 0, 0))
        val slice = readFully(ds)
        assertArrayEquals(payload.copyOfRange(3900, 4400), slice)
        assertEquals(C.RESULT_END_OF_INPUT, ds.read(ByteArray(16), 0, 16))
        ds.close()

        assertEquals(1, initCount)
        assertEquals(1, startCount)
        assertEquals(500, transferred.get())
        assertEquals(1, endCount)

        // position == totalSize 返回 0 并在 read() 时回 EOF
        assertEquals(0L, ds.open(spec(10_000L)))
        assertEquals(C.RESULT_END_OF_INPUT, ds.read(ByteArray(8), 0, 8))
        ds.close()

        // position > totalSize 必须抛 ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE
        try {
            ds.open(spec(10_001L))
            fail("position > totalSize 应抛 DataSourceException")
        } catch (e: DataSourceException) {
            assertEquals(PlaybackException.ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE, e.reason)
        }

        // totalSize <= 0 时 open() 必须拒绝并释放保护
        val invalidReader = FakeRangeReader(ByteArray(0))
        val dsInvalid = IrohRangeDataSource(hashA, cache, { invalidReader }, segmentSizeBytes = 4096, log = {})
        try {
            dsInvalid.open(spec(0L))
            fail("totalSize <= 0 应抛 IOException")
        } catch (_: IOException) {
        }
        assertFalse(cache.isProtected("${hashA}_000000.seg"))
        assertTrue(invalidReader.closed)
    }

    @Test
    fun bucket3ProtectSurvivesEvictionDuringPlaybackAndUnprotectReclaimsOnClose() {
        val payload = deterministicBytes(12_288) // 3 个 4096B 分片
        var now = 1_000L
        var simulatedFree = 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES
        val cache = ThreeBucketCache(
            cacheRoot = tmp.newFolder("cache-protect"),
            quota = ThreeBucketQuota(
                totalBytes = 20_000L,
                thumb256Bytes = 8_000L,
                preview1440Bytes = 4_000L,
                videoSegmentBytes = 8_192L, // 仅容 2 片（8192B）
            ),
            freeSpaceBytes = { simulatedFree },
            clockMs = { now += 100L; now },
            log = {},
        )
        // 先写入另一部未受保护的视频分片（4096B）
        val staleFile = cache.fileForExternalWrite(CacheBucket.VIDEO_SEGMENT, "${hashB}_000000.seg")!!
        staleFile.writeBytes(ByteArray(4096) { 9 })
        assertTrue(cache.registerExternalWrite(CacheBucket.VIDEO_SEGMENT, "${hashB}_000000.seg"))

        val reader = FakeRangeReader(payload)
        val ds = IrohRangeDataSource(
            videoHash = hashA,
            cache = cache,
            readerFactory = { reader },
            segmentSizeBytes = 4096,
            log = {},
        )

        assertEquals(12_288L, ds.open(spec(0L)))
        assertTrue("播放期间活跃视频前缀必须受保护", cache.isProtected("${hashA}_000000.seg"))
        assertFalse(cache.isProtected("${hashB}_000000.seg"))

        val all = readFully(ds)
        assertArrayEquals(payload, all)

        // 模拟低空间（< 1 GB），触发跨桶清理：未保护的 hashB 被淘汰，活跃播放的 hashA 全部分片仍保留
        simulatedFree = CACHE_LOW_SPACE_THRESHOLD_BYTES - 4096L
        cache.enforceLowSpacePolicy()
        assertNull("未保护旧视频分片应被淘汰", cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "${hashB}_000000.seg"))
        assertNotNull(cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "${hashA}_000000.seg"))
        assertNotNull(cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "${hashA}_000001.seg"))
        assertNotNull(cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "${hashA}_000002.seg"))
        assertEquals(12_288L, cache.bucketUsageBytes(CacheBucket.VIDEO_SEGMENT))

        // 关闭数据源：释放前缀保护，并立即将超配额的桶 3 回收至 8192B 上限内
        ds.close()
        assertTrue(reader.closed)
        assertFalse(cache.isProtected("${hashA}_000000.seg"))
        assertTrue(
            "close 解除保护后桶 3 应回收到配额 8192B 内，实际 ${cache.bucketUsageBytes(CacheBucket.VIDEO_SEGMENT)}",
            cache.bucketUsageBytes(CacheBucket.VIDEO_SEGMENT) <= 8_192L,
        )
    }

    @Test
    fun errorPropagationLeavesNoCorruptSegmentAndCloseCancelsInFlightRead() {
        val cache = ThreeBucketCache(
            cacheRoot = tmp.newFolder("cache-err"),
            quota = ThreeBucketQuota(1_000_000L, 400_000L, 300_000L, 300_000L),
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            log = {},
        )

        // 1) 网络异常透传且不落坏分片
        val failingReader = object : VideoRangeReader {
            override val totalSize: Long = 8192L
            override fun readRange(offset: Long, length: Int): ByteArray {
                throw DaemonUnreachableException("desktop unreachable")
            }
            override fun cancel() = Unit
            override fun close() = Unit
        }
        val dsFail = IrohRangeDataSource(hashA, cache, { failingReader }, segmentSizeBytes = 4096, log = {})
        dsFail.open(spec(0L))
        try {
            dsFail.read(ByteArray(128), 0, 128)
            fail("readRange 异常应向 ExoPlayer 透传")
        } catch (e: DaemonUnreachableException) {
            assertTrue(e.message!!.contains("unreachable"))
        } finally {
            dsFail.close()
        }
        assertTrue("失败不得留下任何分片文件", cache.keys(CacheBucket.VIDEO_SEGMENT).isEmpty())

        // 2) 提前 EOF 同样抛 EOFException 且不落坏分片
        val eofReader = object : VideoRangeReader {
            override val totalSize: Long = 8192L
            override fun readRange(offset: Long, length: Int): ByteArray = ByteArray(0)
            override fun cancel() = Unit
            override fun close() = Unit
        }
        val dsEof = IrohRangeDataSource(hashA, cache, { eofReader }, segmentSizeBytes = 4096, log = {})
        dsEof.open(spec(0L))
        try {
            dsEof.read(ByteArray(128), 0, 128)
            fail("空读取应抛 EOFException")
        } catch (_: EOFException) {
        } finally {
            dsEof.close()
        }
        assertTrue(cache.keys(CacheBucket.VIDEO_SEGMENT).isEmpty())

        // 3) 在飞读取被阻塞时，close() 立即调用 reader.cancel() 抢占中止
        val readEntered = CountDownLatch(1)
        val unblocked = CountDownLatch(1)
        val cancelledFlag = AtomicBoolean(false)
        val blockingReader = object : VideoRangeReader {
            override val totalSize: Long = 8192L
            override fun readRange(offset: Long, length: Int): ByteArray {
                readEntered.countDown()
                unblocked.await(2, TimeUnit.SECONDS)
                throw IOException("cancelled")
            }
            override fun cancel() {
                cancelledFlag.set(true)
                unblocked.countDown()
            }
            override fun close() = Unit
        }
        val dsBlock = IrohRangeDataSource(hashA, cache, { blockingReader }, segmentSizeBytes = 4096, log = {})
        dsBlock.open(spec(0L))
        val readFailure = AtomicReference<Throwable?>()
        val worker = Thread {
            try {
                dsBlock.read(ByteArray(64), 0, 64)
            } catch (t: Throwable) {
                readFailure.set(t)
            }
        }
        worker.start()
        assertTrue(readEntered.await(2, TimeUnit.SECONDS))
        dsBlock.close()
        worker.join(2000)
        assertTrue("close 阻塞中读请求时必须调用 reader.cancel()", cancelledFlag.get())
        assertTrue(readFailure.get() is IOException)
    }

    @Test
    fun chunkedPartialReaderAssemblesDefault1MiBSegmentsWithStandardKeyFormat() {
        val total = DEFAULT_VIDEO_SEGMENT_SIZE_BYTES + 151_424 // 1 MiB + 151,424 B = 1,200,000 B
        val payload = deterministicBytes(total)
        val cache = ThreeBucketCache(
            cacheRoot = tmp.newFolder("cache-1mib"),
            quota = ThreeBucketQuota(20_000_000L, 8_000_000L, 6_000_000L, 6_000_000L),
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            log = {},
        )
        // 每次 readRange 最多返回 256 KiB，验证分片组装完整后再写入 <hash>_000000.seg
        val reader = FakeRangeReader(payload, maxChunkBytes = 256 * 1024)
        val factory = IrohRangeDataSource.Factory(
            videoHash = hashA,
            cache = cache,
            readerFactory = { reader },
            log = {},
        )
        val ds = factory.createDataSource()
        assertEquals(total.toLong(), ds.open(spec(0L)))
        val got = readFully(ds)
        ds.close()

        assertArrayEquals(payload, got)
        val seg0 = cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "${hashA}_000000.seg")
        val seg1 = cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "${hashA}_000001.seg")
        assertNotNull(seg0)
        assertNotNull(seg1)
        assertEquals(DEFAULT_VIDEO_SEGMENT_SIZE_BYTES.toLong(), seg0!!.length())
        assertEquals(151_424L, seg1!!.length())
    }
}
