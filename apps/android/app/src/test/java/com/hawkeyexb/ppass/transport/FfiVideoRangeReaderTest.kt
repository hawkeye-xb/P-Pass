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
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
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

    /**
     * 忠实复刻 Rust `VideoRangeStream::read_range` 抢占语义的测试替身：
     * 若有并发重叠进入 `readRange`，主动触发前一条在飞 `FakeRawCancel.cancel()` 并记录抢占冲突。
     */
    private class FakeRawHandle(
        private val payload: ByteArray,
        override val contentHash: String = "a".repeat(64),
        private val onRead: (offset: Long, length: Long, cancel: FakeRawCancel) -> Unit = { _, _, _ -> },
        private val onShutdown: () -> Unit = {},
    ) : RawVideoRangeStreamHandle {
        override val totalSize: Long = payload.size.toLong()
        val activeConcurrency = AtomicInteger(0)
        val maxConcurrency = AtomicInteger(0)
        val preemptedOverlaps = AtomicInteger(0)
        val shutdownCalls = AtomicInteger(0)
        val destroyCalls = AtomicInteger(0)
        val destroyWhileActive = AtomicBoolean(false)
        val lifecycleEvents = CopyOnWriteArrayList<String>()
        private val inFlightCancel = AtomicReference<FakeRawCancel?>(null)

        override fun createCancel(): RawRangeCancel = FakeRawCancel()

        override fun readRange(offset: Long, length: Long, cancel: RawRangeCancel): ByteArray {
            val fakeCancel = cancel as FakeRawCancel
            val prev = inFlightCancel.getAndSet(fakeCancel)
            if (prev != null) {
                preemptedOverlaps.incrementAndGet()
                prev.cancel()
            }
            val now = activeConcurrency.incrementAndGet()
            maxConcurrency.accumulateAndGet(now, ::maxOf)
            try {
                onRead(offset, length, fakeCancel)
                if (fakeCancel.cancelled.get()) {
                    throw IOException("raw read cancelled")
                }
                val start = offset.toInt()
                val end = minOf(payload.size, start + length.toInt())
                return payload.copyOfRange(start, end)
            } finally {
                activeConcurrency.decrementAndGet()
                inFlightCancel.compareAndSet(fakeCancel, null)
            }
        }

        override fun shutdown() {
            lifecycleEvents.add("shutdown_enter")
            shutdownCalls.incrementAndGet()
            onShutdown()
            lifecycleEvents.add("shutdown_exit")
        }

        override fun destroy() {
            if (activeConcurrency.get() > 0) {
                destroyWhileActive.set(true)
            }
            lifecycleEvents.add("destroy")
            destroyCalls.incrementAndGet()
        }
    }

    @Test
    fun fifoSerializesConcurrentReadsAndIsolatesQueuedCancellation() {
        val payload = ByteArray(16_384) { i -> (i % 251).toByte() }
        val firstEntered = CountDownLatch(1)
        val releaseFirst = CountDownLatch(1)
        val secondQueued = CountDownLatch(1)

        val handle = FakeRawHandle(
            payload = payload,
            onRead = { offset, _, _ ->
                if (offset == 0L) {
                    firstEntered.countDown()
                    assertTrue(releaseFirst.await(5, TimeUnit.SECONDS))
                }
            },
        )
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

        // 放行 t1 后，t1 正常完成且底层并发度始终 <= 1、零抢占重叠
        releaseFirst.countDown()
        t1.join(5_000)
        assertNull(firstErr.get())
        assertArrayEquals(payload.copyOfRange(0, 4096), firstOut.get())
        assertEquals(1, handle.maxConcurrency.get())
        assertEquals(0, handle.preemptedOverlaps.get())

        // 后续读取仍可正常执行
        assertArrayEquals(payload.copyOfRange(8192, 12288), reader.readRange(8192L, 4096))
        reader.close()
        assertEquals(1, handle.shutdownCalls.get())
        assertEquals(1, handle.destroyCalls.get())
    }

    @Test
    fun promotedWaiterInterruptedNeverDeadlocksAndStillDestroysOnClose() {
        val payload = ByteArray(16_384) { i -> (i % 241).toByte() }
        val firstEntered = CountDownLatch(1)
        val releaseFirst = CountDownLatch(1)
        val secondQueued = CountDownLatch(1)
        val t2Ref = AtomicReference<Thread?>()

        val secondEnteredRawRead = AtomicBoolean(false)
        val handle = FakeRawHandle(
            payload = payload,
            onRead = { offset, _, _ ->
                if (offset == 0L) {
                    firstEntered.countDown()
                    assertTrue(releaseFirst.await(5, TimeUnit.SECONDS))
                } else if (offset == 4096L) {
                    secondEnteredRawRead.set(true)
                }
            },
        )
        val reader = FfiVideoRangeReader(
            handle = handle,
            onQueuedForTest = { secondQueued.countDown() },
            onPromotedForTest = {
                // 在 t1 持有锁把 t2 提升为 activeWaiter 后、signal 前立刻中断 t2，
                // 覆盖「提升后撞 InterruptedException / AQS REINTERRUPT」两条路径。
                t2Ref.get()?.interrupt()
            },
        )

        val t1 = Thread { reader.readRange(0L, 4096) }
        t1.start()
        assertTrue(firstEntered.await(5, TimeUnit.SECONDS))

        val t2Err = AtomicReference<Throwable?>()
        val t2InterruptedAfterThrow = AtomicBoolean(false)
        val t2 = Thread {
            runCatching { reader.readRange(4096L, 4096) }.onFailure {
                t2Err.set(it)
                t2InterruptedAfterThrow.set(Thread.currentThread().isInterrupted)
            }
        }
        t2Ref.set(t2)
        t2.start()
        assertTrue(secondQueued.await(5, TimeUnit.SECONDS))

        releaseFirst.countDown()
        t1.join(5_000)
        t2.join(5_000)
        assertFalse("t1 不得挂死", t1.isAlive)
        assertFalse("t2 不得挂死", t2.isAlive)
        assertTrue("被提升同时被中断的 t2 应抛出 IOException", t2Err.get() is IOException)
        assertTrue("t2 抛 IOException 后应保留中断标志", t2InterruptedAfterThrow.get())
        assertFalse("被中断取消的 t2 不得进入底层 FFI readRange", secondEnteredRawRead.get())

        // 若未释放 activeWaiter，下一条读取会永久死锁；此处必须成功返回
        val t3Out = AtomicReference<ByteArray?>()
        val t3 = Thread { t3Out.set(reader.readRange(8192L, 4096)) }
        t3.start()
        t3.join(5_000)
        assertFalse("后续读取不得死锁", t3.isAlive)
        assertArrayEquals(payload.copyOfRange(8192, 12288), t3Out.get())

        reader.close()
        assertEquals(1, handle.shutdownCalls.get())
        assertEquals(1, handle.destroyCalls.get())
    }

    @Test
    fun promotedWaiterCollidingWithCloseStillDestroysHandleAfterShutdown() {
        val payload = ByteArray(12_288) { i -> (i % 233).toByte() }
        val firstEntered = CountDownLatch(1)
        val releaseFirst = CountDownLatch(1)
        val secondQueued = CountDownLatch(1)
        val closeThreadRef = AtomicReference<Thread?>()
        val readerRef = AtomicReference<FfiVideoRangeReader?>()

        val handle = FakeRawHandle(
            payload = payload,
            onRead = { offset, _, _ ->
                if (offset == 0L) {
                    firstEntered.countDown()
                    assertTrue(releaseFirst.await(5, TimeUnit.SECONDS))
                }
            },
        )
        val reader = FfiVideoRangeReader(
            handle = handle,
            onQueuedForTest = { secondQueued.countDown() },
            onPromotedForTest = {
                // 在公平锁保护下，t1 已将 t2 提升为 activeWaiter 且尚未 signal；
                // 此时让 close() 先进入 lock 队列，确保 close() 在 t2 唤醒前抢先执行。
                val r = readerRef.get()!!
                val closer = Thread { r.close() }
                closeThreadRef.set(closer)
                closer.start()
                while (!r.hasQueuedLockWaitersForTest()) {
                    Thread.onSpinWait()
                }
            },
        )
        readerRef.set(reader)

        val t1 = Thread { reader.readRange(0L, 4096) }
        t1.start()
        assertTrue(firstEntered.await(5, TimeUnit.SECONDS))

        val t2Err = AtomicReference<Throwable?>()
        val t2 = Thread {
            runCatching { reader.readRange(4096L, 4096) }.onFailure { t2Err.set(it) }
        }
        t2.start()
        assertTrue(secondQueued.await(5, TimeUnit.SECONDS))

        releaseFirst.countDown()
        t1.join(5_000)
        closeThreadRef.get()!!.join(5_000)
        t2.join(5_000)

        assertTrue("提升撞 close() 的 t2 应抛 IOException", t2Err.get() is IOException)
        assertEquals(1, handle.shutdownCalls.get())
        assertEquals("提升撞 close() 后必须延迟调用一次 destroy()", 1, handle.destroyCalls.get())
        assertEquals(listOf("shutdown_enter", "shutdown_exit", "destroy"), handle.lifecycleEvents)
    }

    @Test
    fun closeAlwaysCompletesShutdownBeforeDestroyEvenWhenActiveReadExitsImmediately() {
        val payload = ByteArray(8_192) { 7 }
        val enteredRead = CountDownLatch(1)
        val enteredShutdown = CountDownLatch(1)
        val releaseShutdown = CountDownLatch(1)
        val onCloseCount = AtomicInteger(0)

        val handle = FakeRawHandle(
            payload = payload,
            onRead = { _, _, cancel ->
                enteredRead.countDown()
                // 收到 cancel 后立即退出，刻意抢在 shutdown() 完成之前释放 activeWaiter
                assertTrue(cancel.cancelLatch.await(5, TimeUnit.SECONDS))
            },
            onShutdown = {
                enteredShutdown.countDown()
                assertTrue(releaseShutdown.await(5, TimeUnit.SECONDS))
            },
        )
        val reader = FfiVideoRangeReader(
            handle = handle,
            onClose = { onCloseCount.incrementAndGet() },
        )

        val readErr = AtomicReference<Throwable?>()
        val readThread = Thread {
            runCatching { reader.readRange(0L, 4096) }.onFailure { readErr.set(it) }
        }
        readThread.start()
        assertTrue(enteredRead.await(5, TimeUnit.SECONDS))

        val closeThread = Thread { reader.close() }
        closeThread.start()
        assertTrue(enteredShutdown.await(5, TimeUnit.SECONDS))

        // 即使 readThread 已彻底退出，在 shutdown() 未完成前绝不能提前 destroy()
        readThread.join(5_000)
        assertTrue(readErr.get() is IOException)
        assertEquals("shutdown() 完成前不得调用 destroy()", 0, handle.destroyCalls.get())

        // 放行 shutdown() 后才触发唯一一次 destroy()
        releaseShutdown.countDown()
        closeThread.join(5_000)
        reader.close() // 再次调用保持幂等

        assertFalse("不得在 readRange 仍在执行时调用 destroy()", handle.destroyWhileActive.get())
        assertEquals(1, handle.shutdownCalls.get())
        assertEquals(1, handle.destroyCalls.get())
        assertEquals(1, onCloseCount.get())
        assertEquals(listOf("shutdown_enter", "shutdown_exit", "destroy"), handle.lifecycleEvents)
    }

    @Test
    fun cancelAbortsInFlightReadWithoutClosingStreamSoSubsequentReadsReuseIt() {
        val payload = ByteArray(8_192) { i -> (i % 173).toByte() }
        val entered = CountDownLatch(1)
        val handle = FakeRawHandle(
            payload = payload,
            onRead = { offset, _, cancel ->
                if (offset == 0L) {
                    entered.countDown()
                    assertTrue(cancel.cancelLatch.await(5, TimeUnit.SECONDS))
                }
            },
        )
        val reader = FfiVideoRangeReader(handle)

        val err = AtomicReference<Throwable?>()
        val t = Thread {
            runCatching { reader.readRange(0L, 4096) }.onFailure { err.set(it) }
        }
        t.start()
        assertTrue(entered.await(5, TimeUnit.SECONDS))

        reader.cancel()
        t.join(5_000)
        assertTrue("cancel() 应中止在飞读取", err.get() is IOException)
        assertEquals(0, handle.shutdownCalls.get())
        assertEquals(0, handle.destroyCalls.get())

        // 同一流未被关闭，Seek 后的下一次读取应继续复用成功
        assertArrayEquals(payload.copyOfRange(4096, 8192), reader.readRange(4096L, 4096))
        reader.close()
        assertEquals(1, handle.shutdownCalls.get())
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
                videoSegmentBytes = segSize * 2L,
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

        assertFalse(cache.isProtected(videoSegmentKey(hash, 0L)))
        assertFalse(cache.isProtected(videoSegmentKey(hash, 3L)))
        assertTrue(cache.isProtected(videoSegmentKey(hash, 4L)))
        assertTrue(cache.isProtected(videoSegmentKey(hash, 5L)))
        assertTrue(
            "有界滑动窗口下桶 3 占盘应受配额约束，实际 ${cache.bucketUsageBytes(CacheBucket.VIDEO_SEGMENT)}",
            cache.bucketUsageBytes(CacheBucket.VIDEO_SEGMENT) <= segSize * 2L,
        )

        ds.close()
        for (idx in 0L until 6L) {
            assertFalse("close 后分片 $idx 保护必须归零", cache.isProtected(videoSegmentKey(hash, idx)))
        }
    }

    @OptIn(UnstableApi::class)
    @Test
    fun concurrentSameSegmentWritesAreAtomicAndNeverExposeMissingOrPartialFiles() {
        val segSize = 4096
        val payload = ByteArray(segSize) { i -> ((i * 11 + 3) % 251).toByte() }
        val hash = "b".repeat(64)
        val segKey = videoSegmentKey(hash, 0L)
        val cache = ThreeBucketCache(
            cacheRoot = tmp.newFolder("atomic-segment-cache"),
            quota = ThreeBucketQuota(
                totalBytes = 256_000L,
                thumb256Bytes = 64_000L,
                preview1440Bytes = 64_000L,
                videoSegmentBytes = 128_000L,
            ),
            log = {},
        )
        val uri = mockk<Uri>(relaxed = true)

        // 先落盘初版，随后两条写入线程并发覆盖同一分片、读取线程并发持续读该文件，
        // 若先删再移或共用固定 .tmp，读线程会遇到文件短暂消失或截断损坏。
        val seedDs = IrohRangeDataSource(
            videoHash = hash,
            cache = cache,
            reader = FfiVideoRangeReader(FakeRawHandle(payload, contentHash = hash)),
            segmentSizeBytes = segSize,
            log = {},
        )
        seedDs.open(DataSpec.Builder().setUri(uri).setPosition(0L).build())
        val seedOut = ByteArray(segSize)
        assertEquals(segSize, seedDs.read(seedOut, 0, segSize))
        seedDs.close()

        val targetFile = cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, segKey)!!
        val startGate = CountDownLatch(1)
        val writersDone = CountDownLatch(2)
        val failure = AtomicReference<Throwable?>()

        val writerThreads = (0 until 2).map {
            Thread {
                try {
                    assertTrue(startGate.await(5, TimeUnit.SECONDS))
                    repeat(25) {
                        val ds = IrohRangeDataSource(
                            videoHash = hash,
                            cache = cache,
                            reader = FfiVideoRangeReader(FakeRawHandle(payload, contentHash = hash)),
                            segmentSizeBytes = segSize,
                            log = {},
                        )
                        ds.writeSegmentToBucket(segKey, payload)
                        ds.close()
                    }
                } catch (t: Throwable) {
                    failure.compareAndSet(null, t)
                } finally {
                    writersDone.countDown()
                }
            }
        }
        val successfulReads = AtomicInteger(0)
        val readerThread = Thread {
            try {
                assertTrue(startGate.await(5, TimeUnit.SECONDS))
                while (writersDone.count > 0) {
                    // Windows：读取方打开目标文件的瞬间可能正好撞上 ATOMIC_MOVE 替换，
                    // 系统可能报可识别的共享冲突（“另一个程序正在使用此文件”）。这不是分片损坏：
                    // 替换要么保留旧的完整文件，要么发布新的完整文件；仅这类共享冲突允许重试。
                    // FileNotFoundException（目标短暂消失）与其余 IOException 必须让测试失败。
                    val bytes = try {
                        targetFile.readBytes()
                    } catch (missing: java.io.FileNotFoundException) {
                        if (isWindowsSharingConflict(missing)) continue
                        throw AssertionError("原子替换期间目标文件不得短暂消失", missing)
                    } catch (missing: java.nio.file.NoSuchFileException) {
                        throw AssertionError("原子替换期间目标文件不得短暂消失", missing)
                    } catch (io: IOException) {
                        if (isWindowsSharingConflict(io)) continue
                        throw io
                    }
                    successfulReads.incrementAndGet()
                    if (!bytes.contentEquals(payload)) {
                        throw AssertionError("并发原子替换期间读到损坏分片：size=${bytes.size}")
                    }
                }
            } catch (t: Throwable) {
                failure.compareAndSet(null, t)
            }
        }

        writerThreads.forEach { it.start() }
        readerThread.start()
        startGate.countDown()
        writerThreads.forEach { it.join(10_000) }
        readerThread.join(10_000)

        assertNull("并发覆写与读取不得出现文件短暂消失或损坏", failure.get())
        assertTrue("并发读取必须至少成功执行一次，不能全部被异常跳过", successfulReads.get() > 0)
        assertArrayEquals(payload, targetFile.readBytes())
        val leftoverTmp = cache.bucketDir(CacheBucket.VIDEO_SEGMENT).listFiles()
            ?.filter { it.name.endsWith(".tmp") }
            .orEmpty()
        assertTrue("不得残留 .tmp 临时文件：$leftoverTmp", leftoverTmp.isEmpty())
        assertFalse("结束后保护计数必须归零", cache.isProtected(segKey))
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

    @Test
    fun openVideoRangeStreamCancellationDuringBlockingOpenClosesStreamAndReleasesLease() = runBlocking {
        val hash = "9".repeat(64)
        val enteredOpen = CountDownLatch(1)
        val releaseOpen = CountDownLatch(1)
        val streamShutdowns = AtomicInteger(0)
        val streamCloses = AtomicInteger(0)

        val ticketReply = ProtoJson.encodeToString(
            Resp.serializer(),
            Resp(
                id = "2",
                ok = true,
                result = ProtoJson.encodeToJsonElement(
                    BlobTicketResponse.serializer(),
                    BlobTicketResponse("blob-ticket-cancel"),
                ),
                ver = PROTO_VER,
                minVer = PROTO_VER,
            ),
        )
        val mockFfiStream = mockk<com.hawkeyexb.ppass.ffi.VideoRangeStream>(relaxed = true)
        every { mockFfiStream.totalSize() } returns 8192UL
        every { mockFfiStream.contentHash() } returns hash
        every { mockFfiStream.shutdown() } answers { streamShutdowns.incrementAndGet() }
        every { mockFfiStream.close() } answers { streamCloses.incrementAndGet() }

        val mockPlane = mockk<CtrlClientInterface>(relaxed = true)
        every { mockPlane.nodeId() } returns "e".repeat(64)
        every { mockPlane.call(any(), any(), any(), any()) } returns ticketReply
        every { mockPlane.openVideoRangeStream("blob-ticket-cancel", any(), 8192UL, any()) } answers {
            enteredOpen.countDown()
            assertTrue(releaseOpen.await(5, TimeUnit.SECONDS))
            mockFfiStream
        }

        val client = DaemonClient(
            bindTimeoutMs = 5_000L,
            openPlane = { mockPlane },
            bindLog = {},
            secretKey = { ByteArray(32) { 2 } },
            createRangeCancel = { FakeRawCancel() },
        )
        val peer = PeerAddrParts(idHex = "8".repeat(64), relayUrl = null, directAddresses = emptyList())
        val scratch = tmp.newFolder("cancel-open-scratch")

        val job = launch(Dispatchers.Default) {
            client.openVideoRangeStream(peer, hash, scratch, 8192L)
        }
        assertTrue(enteredOpen.await(5, TimeUnit.SECONDS))
        // 在阻塞 FFI openVideoRangeStream 尚未返回时取消调用协程，再放行底层打开
        job.cancel()
        releaseOpen.countDown()
        job.join()

        assertTrue(job.isCancelled)
        assertEquals("协程取消时必须关闭已打开的 Rust VideoRangeStream", 1, streamShutdowns.get())
        assertEquals("协程取消时必须销毁已打开的 Rust VideoRangeStream 句柄", 1, streamCloses.get())
        assertTrue("协程取消后 #434 inFlight 租约必须归零", client.closeIfIdle())
    }

    /** 只识别 Windows 的“文件正被另一进程使用”共享冲突；其余 IOException 一律不吞。 */
    private fun isWindowsSharingConflict(error: IOException): Boolean {
        val messages = mutableListOf<String>()
        var current: Throwable? = error
        while (current != null) {
            current.message?.let { messages += it }
            current = current.cause
        }
        val text = messages.joinToString(" ").lowercase()
        return text.contains("being used by another process") ||
            text.contains("另一个程序正在使用此文件") ||
            text.contains("sharing violation") ||
            text.contains("sharing conflict")
    }
}
