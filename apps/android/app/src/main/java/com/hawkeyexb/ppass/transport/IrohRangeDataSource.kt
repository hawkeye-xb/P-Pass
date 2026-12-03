package com.hawkeyexb.ppass.transport

import android.net.Uri
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.PlaybackException
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSourceException
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TransferListener
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.log.PLog
import java.io.EOFException
import java.io.File
import java.io.IOException
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption

/** 桶 3 扁平视频分片默认粒度：1 MiB（64 × 16 KiB iroh-blobs 校验块组）。 */
internal const val DEFAULT_VIDEO_SEGMENT_SIZE_BYTES: Int = 1024 * 1024

/** 单次活跃播放保护滑动窗口上限（64 MiB，对齐 iOS `BucketCachedVideoRangeReader.defaultMaxProtectedBytes`）。 */
internal const val DEFAULT_MAX_PROTECTED_BYTES: Long = 64L * 1024L * 1024L

internal fun computeMaxProtectedSegments(bucketLimitBytes: Long, segmentSizeBytes: Int): Int {
    val safeSeg = segmentSizeBytes.coerceAtLeast(1).toLong()
    val effectiveCap = if (bucketLimitBytes >= safeSeg * 8L) {
        minOf(DEFAULT_MAX_PROTECTED_BYTES, bucketLimitBytes / 2L).coerceAtLeast(safeSeg)
    } else {
        maxOf(safeSeg * 4L, bucketLimitBytes)
    }
    return (effectiveCap / safeSeg).toInt().coerceAtLeast(1)
}

internal fun videoSegmentPrefix(videoHash: String): String = "${videoHash}_"

internal fun videoSegmentKey(videoHash: String, segmentIndex: Long): String =
    "${videoSegmentPrefix(videoHash)}${segmentIndex.toString().padStart(6, '0')}.seg"

/**
 * #847: 将 Media3 `ExoPlayer` 的随机 Range 读请求桥接到 [VideoRangeReader]，
 * 并把拉回的固定粒度分片（`<hash>_<seg>.seg`）扁平写入 [ThreeBucketCache] 桶 3。
 *
 * - 任意 `DataSpec.position` / `length`（含 `C.LENGTH_UNSET` 与 MP4 尾部 `moov` 索引 seek）按需只拉命中分片，绝不预拉全片；
 * - 在内部锁 `protectionLock` 下按单向锁序（`protectionLock -> cache.lock`）原子维护有界滑动窗口保护名单，
 *   超出窗口的旧分片即时 `unprotect` 交还 LRU，[close] 时全量清零绝不泄漏；
 * - 若读取过程中外部调用 [close] 或 [cancel]，立即抢占取消在飞 [VideoRangeReader.readRange]。
 */
@OptIn(UnstableApi::class)
class IrohRangeDataSource(
    private val videoHash: String,
    private val cache: ThreeBucketCache,
    private val readerFactory: () -> VideoRangeReader,
    private val segmentSizeBytes: Int = DEFAULT_VIDEO_SEGMENT_SIZE_BYTES,
    private val log: (String) -> Unit = { PLog.i("PPassStream", it) },
    private val cacheBucket: CacheBucket = CacheBucket.VIDEO_SEGMENT,
    maxProtectedSegments: Int? = null,
) : BaseDataSource(/* isNetwork = */ true) {

    constructor(
        videoHash: String,
        cache: ThreeBucketCache,
        reader: VideoRangeReader,
        segmentSizeBytes: Int = DEFAULT_VIDEO_SEGMENT_SIZE_BYTES,
        log: (String) -> Unit = { PLog.i("PPassStream", it) },
        cacheBucket: CacheBucket = CacheBucket.VIDEO_SEGMENT,
        maxProtectedSegments: Int? = null,
    ) : this(
        videoHash = videoHash,
        cache = cache,
        readerFactory = { reader },
        segmentSizeBytes = segmentSizeBytes,
        log = log,
        cacheBucket = cacheBucket,
        maxProtectedSegments = maxProtectedSegments,
    )

    private val segmentPrefix = videoSegmentPrefix(videoHash)
    private val effectiveMaxProtectedSegments: Int =
        (maxProtectedSegments ?: computeMaxProtectedSegments(cache.quota.limitFor(cacheBucket), segmentSizeBytes))
            .coerceAtLeast(1)

    init {
        require(segmentSizeBytes > 0) { "segmentSizeBytes must be positive: $segmentSizeBytes" }
        require(ThreeBucketCache.isSafePrefix(segmentPrefix)) { "unsafe video hash for bucket cache: $videoHash" }
        require(ThreeBucketCache.isSafeKey(videoSegmentKey(videoHash, 0L))) {
            "video hash exceeds segment key limits: $videoHash"
        }
    }

    private val protectionLock = Any()
    private val protectedSegmentKeys = ArrayDeque<String>()
    private var protectionClosed = false

    private var currentUri: Uri? = null
    private var activeReader: VideoRangeReader? = null
    private var opened = false
    private var totalSize = 0L
    private var readPosition = 0L
    private var bytesRemaining = 0L

    private var cachedSegmentIndex = -1L
    private var cachedSegmentBytes: ByteArray? = null

    @Volatile
    private var inFlightRead = false

    override fun open(dataSpec: DataSpec): Long {
        if (dataSpec.position < 0L) {
            throw DataSourceException(PlaybackException.ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE)
        }
        currentUri = dataSpec.uri
        transferInitializing(dataSpec)

        try {
            val reader = activeReader ?: readerFactory().also { activeReader = it }
            val size = reader.totalSize
            if (size <= 0L) {
                throw IOException("invalid video stream totalSize=$size for ${videoHash.take(12)}")
            }
            if (dataSpec.position > size) {
                throw DataSourceException(PlaybackException.ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE)
            }
            val initialSeg = if (dataSpec.position == size) {
                ((size - 1L).coerceAtLeast(0L)) / segmentSizeBytes
            } else {
                dataSpec.position / segmentSizeBytes
            }
            synchronized(protectionLock) {
                protectionClosed = false
            }
            protectSegmentKey(videoSegmentKey(videoHash, initialSeg))
            totalSize = size
            readPosition = dataSpec.position
            val available = size - dataSpec.position
            bytesRemaining = if (dataSpec.length != C.LENGTH_UNSET.toLong()) {
                minOf(dataSpec.length.coerceAtLeast(0L), available)
            } else {
                available
            }
            opened = true
            transferStarted(dataSpec)
            return bytesRemaining
        } catch (e: IOException) {
            cleanupOnOpenFailure()
            throw e
        } catch (t: Throwable) {
            cleanupOnOpenFailure()
            throw IOException("failed to open range stream for ${videoHash.take(12)}: ${t.message}", t)
        }
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        if (!opened) throw IOException("IrohRangeDataSource is not open")
        if (bytesRemaining == 0L || readPosition >= totalSize) return C.RESULT_END_OF_INPUT

        val segmentBytes = loadSegmentForPosition(readPosition)
        val segStart = (readPosition / segmentSizeBytes) * segmentSizeBytes
        val inSegOffset = (readPosition - segStart).toInt()
        val availableInSeg = segmentBytes.size - inSegOffset
        if (availableInSeg <= 0) return C.RESULT_END_OF_INPUT

        val toCopy = minOf(length.toLong(), bytesRemaining, availableInSeg.toLong()).toInt()
        System.arraycopy(segmentBytes, inSegOffset, buffer, offset, toCopy)
        readPosition += toCopy
        bytesRemaining -= toCopy
        bytesTransferred(toCopy)
        return toCopy
    }

    override fun getUri(): Uri? = currentUri

    fun cancel() {
        activeReader?.let { reader ->
            runCatching { reader.cancel() }
        }
    }

    override fun close() {
        currentUri = null
        cachedSegmentIndex = -1L
        cachedSegmentBytes = null
        bytesRemaining = 0L
        readPosition = 0L
        totalSize = 0L

        val reader = activeReader
        activeReader = null
        if (reader != null) {
            if (inFlightRead) {
                runCatching { reader.cancel() }
            }
            runCatching { reader.close() }
        }
        releaseAllProtectedSegments(markClosed = true)
        if (opened) {
            opened = false
            transferEnded()
        }
    }

    private fun cleanupOnOpenFailure() {
        currentUri = null
        cachedSegmentIndex = -1L
        cachedSegmentBytes = null
        val reader = activeReader
        activeReader = null
        if (reader != null) {
            runCatching { reader.close() }
        }
        releaseAllProtectedSegments(markClosed = true)
    }

    /** 原子维护活跃播放有界滑动窗口（严格单向锁序 `protectionLock -> cache.lock`），绝不在锁外失衡。 */
    private fun protectSegmentKey(segKey: String) {
        synchronized(protectionLock) {
            if (protectionClosed) return
            protectSegmentKeyLocked(segKey)
        }
    }

    private fun protectSegmentKeyLocked(segKey: String) {
        val existingIdx = protectedSegmentKeys.indexOf(segKey)
        if (existingIdx >= 0) {
            if (existingIdx != protectedSegmentKeys.lastIndex) {
                protectedSegmentKeys.removeAt(existingIdx)
                protectedSegmentKeys.addLast(segKey)
            }
            return
        }
        cache.protect(segKey)
        protectedSegmentKeys.addLast(segKey)
        while (protectedSegmentKeys.size > effectiveMaxProtectedSegments) {
            val evicted = protectedSegmentKeys.removeFirst()
            cache.unprotect(evicted)
        }
    }

    private fun releaseAllProtectedSegments(markClosed: Boolean) {
        synchronized(protectionLock) {
            if (markClosed) {
                protectionClosed = true
            }
            while (protectedSegmentKeys.isNotEmpty()) {
                val key = protectedSegmentKeys.removeFirst()
                cache.unprotect(key)
            }
        }
    }

    private fun loadSegmentForPosition(position: Long): ByteArray {
        val segIndex = position / segmentSizeBytes
        val segKey = videoSegmentKey(videoHash, segIndex)
        protectSegmentKey(segKey)
        val cachedInMem = cachedSegmentBytes
        if (cachedSegmentIndex == segIndex && cachedInMem != null) {
            return cachedInMem
        }

        val segStart = segIndex * segmentSizeBytes
        val expectedLen = minOf(segmentSizeBytes.toLong(), totalSize - segStart).toInt()

        val diskFile = cache.getFileIfPresent(cacheBucket, segKey)
        if (diskFile != null) {
            val diskBytes = readCachedSegmentIfExact(diskFile, expectedLen)
            if (diskBytes != null) {
                cachedSegmentIndex = segIndex
                cachedSegmentBytes = diskBytes
                return diskBytes
            }
        }

        val reader = activeReader ?: throw IOException("IrohRangeDataSource reader unavailable")
        val fetched = fetchExactSegment(reader, segStart, expectedLen)
        log("range segment fetched bucket=${cacheBucket.dirName} key=$segKey offset=$segStart bytes=${fetched.size}")
        writeSegmentToBucket(segKey, fetched)
        cachedSegmentIndex = segIndex
        cachedSegmentBytes = fetched
        return fetched
    }

    private fun readCachedSegmentIfExact(file: File, expectedLen: Int): ByteArray? {
        if (file.length() != expectedLen.toLong()) {
            file.delete()
            return null
        }
        val bytes = runCatching { file.readBytes() }.getOrNull() ?: return null
        if (bytes.size != expectedLen) {
            file.delete()
            return null
        }
        return bytes
    }

    private fun fetchExactSegment(reader: VideoRangeReader, offset: Long, expectedLen: Int): ByteArray {
        inFlightRead = true
        try {
            val first = try {
                reader.readRange(offset, expectedLen)
            } catch (e: IOException) {
                throw e
            } catch (t: Throwable) {
                throw IOException("range read failed at $offset: ${t.message}", t)
            }
            if (first.size == expectedLen) return first
            if (first.isEmpty()) {
                throw EOFException("unexpected EOF reading video segment at $offset (expected $expectedLen bytes)")
            }
            if (first.size > expectedLen) {
                throw IOException("range read overflow at $offset: expected $expectedLen, got ${first.size}")
            }

            val assembled = ByteArray(expectedLen)
            System.arraycopy(first, 0, assembled, 0, first.size)
            var filled = first.size
            while (filled < expectedLen) {
                val next = try {
                    reader.readRange(offset + filled, expectedLen - filled)
                } catch (e: IOException) {
                    throw e
                } catch (t: Throwable) {
                    throw IOException("range read failed at ${offset + filled}: ${t.message}", t)
                }
                if (next.isEmpty()) {
                    throw EOFException("unexpected EOF reading video segment at ${offset + filled}")
                }
                if (filled + next.size > expectedLen) {
                    throw IOException(
                        "range read overflow at ${offset + filled}: expected <= ${expectedLen - filled}, got ${next.size}",
                    )
                }
                System.arraycopy(next, 0, assembled, filled, next.size)
                filled += next.size
            }
            return assembled
        } finally {
            inFlightRead = false
        }
    }

    internal fun writeSegmentToBucket(segKey: String, bytes: ByteArray) {
        val target = cache.fileForExternalWrite(cacheBucket, segKey) ?: return
        val parent = target.parentFile ?: return
        var tmp: File? = null
        try {
            tmp = File.createTempFile("${target.name}.", ".tmp", parent)
            tmp.writeBytes(bytes)
            try {
                Files.move(
                    tmp.toPath(),
                    target.toPath(),
                    StandardCopyOption.REPLACE_EXISTING,
                    StandardCopyOption.ATOMIC_MOVE,
                )
            } catch (_: AtomicMoveNotSupportedException) {
                Files.move(
                    tmp.toPath(),
                    target.toPath(),
                    StandardCopyOption.REPLACE_EXISTING,
                )
            }
            tmp = null
            // 统一单向锁序（protectionLock -> cache.lock）：协调窗口保护与外部写入登记，杜绝并发裁剪竞态。
            synchronized(protectionLock) {
                if (!protectionClosed) {
                    protectSegmentKeyLocked(segKey)
                }
                cache.registerExternalWrite(cacheBucket, segKey)
            }
        } catch (e: IOException) {
            log("${cacheBucket.dirName} segment cache write skipped for $segKey: ${e.message}")
        } finally {
            tmp?.delete()
        }
    }

    @OptIn(UnstableApi::class)
    class Factory(
        private val videoHash: String,
        private val cache: ThreeBucketCache,
        private val readerFactory: () -> VideoRangeReader,
        private val segmentSizeBytes: Int = DEFAULT_VIDEO_SEGMENT_SIZE_BYTES,
        private val log: (String) -> Unit = { PLog.i("PPassStream", it) },
        private val cacheBucket: CacheBucket = CacheBucket.VIDEO_SEGMENT,
        private val maxProtectedSegments: Int? = null,
    ) : DataSource.Factory {
        override fun createDataSource(): DataSource = IrohRangeDataSource(
            videoHash = videoHash,
            cache = cache,
            readerFactory = readerFactory,
            segmentSizeBytes = segmentSizeBytes,
            log = log,
            cacheBucket = cacheBucket,
            maxProtectedSegments = maxProtectedSegments,
        )
    }
}

/**
 * #2265：动态照片切片的只读字节区间 `[offset, offset + length)`。
 * - `offset > 0`：Android 嵌入式 `motion_photo`（JPEG 尾部的 MP4 段）；
 * - `offset == 0`：iPhone 独立配对的 `live_photo` `.MOV` 文件。
 */
data class RangeSliceSpec(
    val offset: Long,
    val length: Long,
) {
    init {
        require(offset >= 0L) { "slice offset must be non-negative: $offset" }
        require(length > 0L) { "slice length must be positive: $length" }
        require(offset <= Long.MAX_VALUE - length) { "slice range overflows Long: offset=$offset, length=$length" }
    }

    val endExclusive: Long get() = offset + length
}

/**
 * #2265：将任意底层 [DataSource]（如 [IrohRangeDataSource] 或本机内容源）映射到字节区间 `[sliceOffset, sliceOffset + sliceLength)`。
 * Media3 的 `ClippingMediaSource` 按播放时间戳裁剪，无法跳过 JPEG 前导字节；此处在 `DataSource` 层做字节切片，
 * 确保 `Mp4Extractor` 从偏移 0 起读到的始终是完整独立的动态片段流，同时复用桶 3 分片缓存。
 */
@OptIn(UnstableApi::class)
class RangeSliceDataSource(
    private val upstream: DataSource,
    private val sliceOffset: Long,
    private val sliceLength: Long,
) : DataSource {

    constructor(upstream: DataSource, spec: RangeSliceSpec) : this(
        upstream = upstream,
        sliceOffset = spec.offset,
        sliceLength = spec.length,
    )

    init {
        require(sliceOffset >= 0L) { "sliceOffset must be non-negative: $sliceOffset" }
        require(sliceLength > 0L) { "sliceLength must be positive: $sliceLength" }
        require(sliceOffset <= Long.MAX_VALUE - sliceLength) {
            "slice range overflows Long: offset=$sliceOffset, length=$sliceLength"
        }
    }

    private var opened = false
    private var bytesRemaining = 0L

    override fun addTransferListener(transferListener: TransferListener) {
        upstream.addTransferListener(transferListener)
    }

    override fun open(dataSpec: DataSpec): Long {
        if (dataSpec.position < 0L || dataSpec.position > sliceLength) {
            throw DataSourceException(PlaybackException.ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE)
        }
        val remainingInSlice = sliceLength - dataSpec.position
        val requestedLen = if (dataSpec.length != C.LENGTH_UNSET.toLong()) {
            minOf(dataSpec.length.coerceAtLeast(0L), remainingInSlice)
        } else {
            remainingInSlice
        }
        val upstreamPosition = sliceOffset + dataSpec.position
        // Media3 DataSpec 要求 length > 0 或 C.LENGTH_UNSET；当恰好位于切片末尾（requestedLen == 0）时
        // 用 C.LENGTH_UNSET 探活底层位置并把对外 bytesRemaining 钳为 0。
        val upstreamSpecLength = if (requestedLen > 0L) requestedLen else C.LENGTH_UNSET.toLong()
        val upstreamSpec = dataSpec.buildUpon()
            .setPosition(upstreamPosition)
            .setLength(upstreamSpecLength)
            .build()

        val openedBytes = try {
            upstream.open(upstreamSpec)
        } catch (t: Throwable) {
            runCatching { upstream.close() }
            throw t
        }

        if (openedBytes != C.LENGTH_UNSET.toLong() && openedBytes < requestedLen) {
            runCatching { upstream.close() }
            throw EOFException(
                "motion clip slice [$sliceOffset, ${sliceOffset + sliceLength}) truncated at $upstreamPosition: " +
                    "expected $requestedLen, available $openedBytes",
            )
        }

        bytesRemaining = if (openedBytes == C.LENGTH_UNSET.toLong()) {
            requestedLen
        } else {
            minOf(openedBytes, requestedLen)
        }
        opened = true
        return bytesRemaining
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        if (!opened) throw IOException("RangeSliceDataSource is not open")
        if (bytesRemaining <= 0L) return C.RESULT_END_OF_INPUT
        val want = minOf(length.toLong(), bytesRemaining).toInt()
        val n = upstream.read(buffer, offset, want)
        if (n == C.RESULT_END_OF_INPUT) return C.RESULT_END_OF_INPUT
        if (n > 0) bytesRemaining -= n
        return n
    }

    override fun getUri(): Uri? = upstream.uri

    override fun close() {
        opened = false
        bytesRemaining = 0L
        upstream.close()
    }

    @OptIn(UnstableApi::class)
    class Factory(
        private val upstreamFactory: DataSource.Factory,
        private val sliceOffset: Long,
        private val sliceLength: Long,
    ) : DataSource.Factory {

        constructor(upstreamFactory: DataSource.Factory, spec: RangeSliceSpec) : this(
            upstreamFactory = upstreamFactory,
            sliceOffset = spec.offset,
            sliceLength = spec.length,
        )

        init {
            require(sliceOffset >= 0L) { "sliceOffset must be non-negative: $sliceOffset" }
            require(sliceLength > 0L) { "sliceLength must be positive: $sliceLength" }
            require(sliceOffset <= Long.MAX_VALUE - sliceLength) {
                "slice range overflows Long: offset=$sliceOffset, length=$sliceLength"
            }
        }

        override fun createDataSource(): DataSource = RangeSliceDataSource(
            upstream = upstreamFactory.createDataSource(),
            sliceOffset = sliceOffset,
            sliceLength = sliceLength,
        )
    }
}
