package com.hawkeyexb.ppass.transport

import android.net.Uri
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSpec
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.cache.ThreeBucketQuota
import com.hawkeyexb.ppass.ffi.CtrlClientInterface
import com.hawkeyexb.ppass.ffi.FetchCancel
import com.hawkeyexb.ppass.ffi.LoopbackRangeServer
import com.hawkeyexb.ppass.ffi.VideoRangeStreamInterface
import com.hawkeyexb.ppass.proto.BlobTicketResponse
import com.hawkeyexb.ppass.proto.PROTO_VER
import com.hawkeyexb.ppass.proto.ProtoJson
import com.hawkeyexb.ppass.proto.Resp
import io.mockk.every
import io.mockk.mockk
import java.io.IOException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class FfiVideoRangeReaderTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private class FakeRawCancel : RawRangeCancel {
        val cancelled = AtomicBoolean(false)
        val destroyed = AtomicBoolean(false)
        val cancelLatch = CountDownLatch(1)

        override fun cancel() {
            cancelled.set(true)
            cancelLatch.countDown()
        }

        override fun destroy() {
            destroyed.set(true)
        }
    }

    private class FakeRawHandle(
        private val payload: ByteArray,
        override val contentHash: String = "a".repeat(64),
        private val onRead: (offset: Long, length: Long, cancel: FakeRawCancel) -> Unit = { _, _, _ -> },
    ) : RawVideoRangeStreamHandle {
        override val totalSize: Long = payload.size.toLong()
        val activeConcurrency = AtomicInteger(0)
        val maxConcurrency = AtomicInteger(0)
        val shutdownCalls = AtomicInteger(0)
        val destroyCalls = AtomicInteger(0)
        val destroyWhileActive = AtomicBoolean(false)

        override fun createCancel(): RawRangeCancel = FakeRawCancel()

        override fun readRange(offset: Long, length: Long, cancel: RawRangeCancel): ByteArray {
            val now = activeConcurrency.incrementAndGet()
            maxConcurrency.accumulateAndGet(now, ::maxOf)
            try {
                val fakeCancel = cancel as FakeRawCancel
                onRead(offset, length, fakeCancel)
                if (fakeCancel.cancelled.get()) {
                    throw IOException("raw read cancelled")
                }
                val start = offset.toInt()
                val end = minOf(payload.size, start + length.toInt())
                return payload.copyOfRange(start, end)
            } finally {
                activeConcurrency.decrementAndGet()
            }
        }

        override fun shutdown() {
            shutdownCalls.incrementAndGet()
        }

        override fun destroy() {
            if (activeConcurrency.get() > 0) {
                destroyWhileActive.set(true)
            }
            destroyCalls.incrementAndGet()
        }
    }

    @Test
    fun fifoSerializesConcurrentReadsAndIsolatesQueuedCancellation() {
        val payload = ByteArray(16_384) { i -> (i % 251).toByte() }
        val firstEntered = CountDownLatch(1)
        val releaseFirst = CountDownLatch(1)
        val secondQueued = CountDownLatch(1)

        val handle = FakeRawHandle(payload) { offset, _, _ ->
            if (offset == 0L) {
                firstEntered.countDown()
                assertTrue(releaseFirst.await(5, TimeUnit.SECONDS))
            }
        }
        val reader = FfiVideoRangeReader(
            handle = handle,
            onQueuedForTest = { secondQueued.countDown() },
        )

        val firstOut = AtomicReference<ByteArray?>()
        val firstErr = AtomicReference<Throwable?>()
        val t1 = Thread {
            runCatching { reader.readRange(0L, 4096) }
                .onSuccess { firstOut.set(it) }
                .onFailure { firstErr.set(it) }
        }
        t1.start()
        assertTrue(firstEntered.await(5, TimeUnit.SECONDS))

        // 排队者被中断取消：仅取消排队者自身，绝不误杀正在执行的 t1
        val secondErr = AtomicReference<Throwable?>()
        val t2 = Thread {
            runCatching { reader.readRange(4096L, 4096) }
                .onFailure { secondErr.set(it) }
        }
        t2.start()
        assertTrue(secondQueued.await(5, TimeUnit.SECONDS))
        t2.interrupt()
        t2.join(5_000)
        assertTrue("排队者中断应返回 IOException", secondErr.get() is IOException)

        // 放行 t1 后，t1 正常完成且底层并发度始终 <= 1
        releaseFirst.countDown()
        t1.join(5_000)
        assertEquals(null, firstErr.get())
        assertArrayEquals(payload.copyOfRange(0, 4096), firstOut.get())
        assertEquals(1, handle.maxConcurrency.get())

        // 后续读取仍可正常执行
        assertArrayEquals(payload.copyOfRange(8192, 12288), reader.readRange(8192L, 4096))
        reader.close()
        assertEquals(1, handle.shutdownCalls.get())
        assertEquals(1, handle.destroyCalls.get())
    }

    @Test
    fun closeCancelsActiveReadDefersDestroyUntilReadExitsAndFiresOnCloseOnce() {
        val payload = ByteArray(8_192) { 7 }
        val entered = CountDownLatch(1)
        val allowReturn = CountDownLatch(1)
        val onCloseCount = AtomicInteger(0)

        val handle = FakeRawHandle(payload) { _, _, cancel ->
            entered.countDown()
            assertTrue("close 必须立即触发在飞读取取消", cancel.cancelLatch.await(5, TimeUnit.SECONDS))
            assertTrue(allowReturn.await(5, TimeUnit.SECONDS))
        }
        val reader = FfiVideoRangeReader(
            handle = handle,
            onClose = { onCloseCount.incrementAndGet() },
        )

        val readErr = AtomicReference<Throwable?>()
        val t = Thread {
            runCatching { reader.readRange(0L, 4096) }.onFailure { readErr.set(it) }
        }
        t.start()
        assertTrue(entered.await(5, TimeUnit.SECONDS))

        // 在 readRange 尚未返回时调用 close（多次幂等）：shutdown 立即触发，但 destroy 必须延迟到 readRange 退出后
        reader.close()
        reader.close()
        assertEquals(1, handle.shutdownCalls.get())
        assertEquals(0, handle.destroyCalls.get())
        assertEquals(1, onCloseCount.get())

        allowReturn.countDown()
        t.join(5_000)
        assertTrue(readErr.get() is IOException)
        assertFalse("不得在 readRange 仍在执行时调用 destroy()", handle.destroyWhileActive.get())
        assertEquals(1, handle.destroyCalls.get())
    }

    @OptIn(UnstableApi::class)
    @Test
    fun slidingWindowProtectionBoundsActiveKeysAndReleasesAllOnClose() {
        val segSize = 4096
        val payload = ByteArray(segSize * 6) { i -> (i % 199).toByte() }
        val hash = "c".repeat(64)
        val cache = ThreeBucketCache(
            cacheRoot = tmp.newFolder("sliding-cache"),
            quota = ThreeBucketQuota(
                totalBytes = 64_000L,
                thumb256Bytes = 16_000L,
                preview1440Bytes = 16_000L,
                videoSegmentBytes = segSize * 2L, // 仅容 2 片
            ),
            log = {},
        )
        val handle = FakeRawHandle(payload, contentHash = hash)
        val reader = FfiVideoRangeReader(handle)
        val ds = IrohRangeDataSource(
            videoHash = hash,
            cache = cache,
            reader = reader,
            segmentSizeBytes = segSize,
            log = {},
            maxProtectedSegments = 2,
        )

        val uri = mockk<Uri>(relaxed = true)
        assertEquals(payload.size.toLong(), ds.open(DataSpec.Builder().setUri(uri).setPosition(0L).build()))

        val buf = ByteArray(segSize)
        val out = ByteArray(payload.size)
        var off = 0
        while (off < payload.size) {
            val n = ds.read(buf, 0, segSize)
            assertTrue(n > 0)
            System.arraycopy(buf, 0, out, off, n)
            off += n
        }
        assertArrayEquals(payload, out)

        // 读完 6 片后，仅最近 2 片（4、5）处于滑动保护窗口；旧片 0..3 已自动解除保护并被桶 3 配额淘汰
        assertFalse(cache.isProtected(videoSegmentKey(hash, 0L)))
        assertFalse(cache.isProtected(videoSegmentKey(hash, 3L)))
        assertTrue(cache.isProtected(videoSegmentKey(hash, 4L)))
        assertTrue(cache.isProtected(videoSegmentKey(hash, 5L)))
        assertTrue(
            "有界滑动窗口下桶 3 占盘应受配额约束，实际 ${cache.bucketUsageBytes(CacheBucket.VIDEO_SEGMENT)}",
            cache.bucketUsageBytes(CacheBucket.VIDEO_SEGMENT) <= segSize * 2L,
        )

        // 关闭数据源：全部保护计数清零
        ds.close()
        for (idx in 0L until 6L) {
            assertFalse("close 后分片 $idx 保护必须归零", cache.isProtected(videoSegmentKey(hash, idx)))
        }
    }

    @OptIn(UnstableApi::class)
    @Test
    fun daemonClientOpenVideoRangeStreamWiresBucket3AndReleasesIdleLeaseOnClose() = runBlocking {
        val hash = "d".repeat(64)
        val payload = ByteArray(8_192) { i -> ((i * 7) % 251).toByte() }
        val streamShutdowns = AtomicInteger(0)
        val fakeFfiStream = object : VideoRangeStreamInterface, AutoCloseable {
            override fun totalSize(): ULong = payload.size.toULong()
            override fun contentHash(): String = hash
            override fun localBytes(): ULong = 0UL
            override fun readRange(offset: ULong, len: ULong, cancel: FetchCancel?): ByteArray {
                val start = offset.toInt()
                val end = minOf(payload.size, start + len.toInt())
                return payload.copyOfRange(start, end)
            }
            override fun startLoopbackServer(contentType: String): LoopbackRangeServer =
                error("not used on Android")
            override fun shutdown() {
                streamShutdowns.incrementAndGet()
            }
            override fun close() = Unit
        }

        val ticketReply = ProtoJson.encodeToString(
            Resp.serializer(),
            Resp(
                id = "1",
                ok = true,
                result = ProtoJson.encodeToJsonElement(
                    BlobTicketResponse.serializer(),
                    BlobTicketResponse("blob-ticket-1"),
                ),
                ver = PROTO_VER,
                minVer = PROTO_VER,
            ),
        )
        val mockPlane = mockk<CtrlClientInterface>(relaxed = true)
        every { mockPlane.nodeId() } returns "e".repeat(64)
        every { mockPlane.call(any(), any(), any(), any()) } returns ticketReply
        val mockFfiStream = mockk<com.hawkeyexb.ppass.ffi.VideoRangeStream>(relaxed = true)
        every { mockFfiStream.totalSize() } answers { fakeFfiStream.totalSize() }
        every { mockFfiStream.contentHash() } answers { fakeFfiStream.contentHash() }
        every { mockFfiStream.readRange(any(), any(), any()) } answers {
            val rawOff = invocation.args[0]
            val rawLen = invocation.args[1]
            val off = if (rawOff is ULong) rawOff else (rawOff as Number).toLong().toULong()
            val len = if (rawLen is ULong) rawLen else (rawLen as Number).toLong().toULong()
            fakeFfiStream.readRange(off, len, thirdArg())
        }
        every { mockFfiStream.shutdown() } answers { fakeFfiStream.shutdown() }
        every { mockPlane.openVideoRangeStream("blob-ticket-1", any(), payload.size.toULong(), any()) } returns mockFfiStream

        val client = DaemonClient(
            bindTimeoutMs = 5_000L,
            openPlane = { mockPlane },
            bindLog = {},
            secretKey = { ByteArray(32) { 1 } },
            createRangeCancel = { FakeRawCancel() },
        )
        val peer = PeerAddrParts(
            idHex = "f".repeat(64),
            relayUrl = null,
            directAddresses = emptyList(),
        )
        val cache = ThreeBucketCache(
            cacheRoot = tmp.newFolder("daemon-stream-cache"),
            quota = ThreeBucketQuota(
                totalBytes = 1024 * 1024L,
                thumb256Bytes = 256 * 1024L,
                preview1440Bytes = 256 * 1024L,
                videoSegmentBytes = 512 * 1024L,
            ),
            log = {},
        )
        val scratch = cache.bucketDir(CacheBucket.VIDEO_SEGMENT).resolve(".fetch")

        val reader = client.openVideoRangeStream(peer, hash, scratch, payload.size.toLong())
        assertEquals(payload.size.toLong(), reader.totalSize)
        assertFalse("活跃 Range 流期间 closeIfIdle 不得关闭 endpoint", client.closeIfIdle())

        val ds = IrohRangeDataSource(
            videoHash = hash,
            cache = cache,
            reader = reader,
            segmentSizeBytes = 4096,
            log = {},
        )
        val uri = mockk<Uri>(relaxed = true)
        assertEquals(payload.size.toLong(), ds.open(DataSpec.Builder().setUri(uri).setPosition(0L).build()))
        val got = ByteArray(payload.size)
        var readTotal = 0
        while (readTotal < payload.size) {
            val n = ds.read(got, readTotal, payload.size - readTotal)
            assertTrue(n > 0)
            readTotal += n
        }
        assertArrayEquals(payload, got)

        // 分片已扁平落盘进桶 3 并登记外部写入，桶 2 无污染
        val seg0 = videoSegmentKey(hash, 0L)
        val seg1 = videoSegmentKey(hash, 1L)
        assertNotNull(cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, seg0))
        assertNotNull(cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, seg1))
        assertTrue(cache.keys(CacheBucket.VIDEO_SEGMENT).containsAll(listOf(seg0, seg1)))
        assertTrue(cache.keys(CacheBucket.PREVIEW_1440).isEmpty())

        ds.close()
        assertEquals(1, streamShutdowns.get())
        assertFalse(cache.isProtected(seg0))
        assertFalse(cache.isProtected(seg1))
        assertTrue("关闭 Range 流后 closeIfIdle 必须释放 endpoint", client.closeIfIdle())
    }
}
