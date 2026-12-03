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
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.log.PLog
import java.io.EOFException
import java.io.File
import java.io.IOException

/** 桶 3 扁平视频分片默认粒度：1 MiB（64 × 16 KiB iroh-blobs 校验块组）。 */
internal const val DEFAULT_VIDEO_SEGMENT_SIZE_BYTES: Int = 1024 * 1024

internal fun videoSegmentPrefix(videoHash: String): String = "${videoHash}_"

internal fun videoSegmentKey(videoHash: String, segmentIndex: Long): String =
    "${videoSegmentPrefix(videoHash)}${segmentIndex.toString().padStart(6, '0')}.seg"

/**
 * #847: 将 Media3 `ExoPlayer` 的随机 Range 读请求桥接到 [VideoRangeReader]，
 * 并把拉回的固定粒度分片（`<hash>_<seg>.seg`）扁平写入 [ThreeBucketCache] 桶 3。
 *
 * - 任意 `DataSpec.position` / `length`（含 `C.LENGTH_UNSET` 与 MP4 尾部 `moov` 索引 seek）按需只拉命中分片，绝不预拉全片；
 * - [open] 时登记活跃播放前缀保护，[close] 时解除保护并触发桶 3 配额裁剪；
 * - 若读取过程中外部调用 [close] 或 [cancel]，立即抢占取消在飞 [VideoRangeReader.readRange]。
 */
@OptIn(UnstableApi::class)
class IrohRangeDataSource(
    private val videoHash: String,
    private val cache: ThreeBucketCache,
    private val readerFactory: () -> VideoRangeReader,
    private val segmentSizeBytes: Int = DEFAULT_VIDEO_SEGMENT_SIZE_BYTES,
    private val log: (String) -> Unit = { PLog.i("PPassStream", it) },
) : BaseDataSource(/* isNetwork = */ true) {

    constructor(
        videoHash: String,
        cache: ThreeBucketCache,
        reader: VideoRangeReader,
        segmentSizeBytes: Int = DEFAULT_VIDEO_SEGMENT_SIZE_BYTES,
        log: (String) -> Unit = { PLog.i("PPassStream", it) },
    ) : this(
        videoHash = videoHash,
        cache = cache,
        readerFactory = { reader },
        segmentSizeBytes = segmentSizeBytes,
        log = log,
    )

    private val segmentPrefix = videoSegmentPrefix(videoHash)

    init {
        require(segmentSizeBytes > 0) { "segmentSizeBytes must be positive: $segmentSizeBytes" }
        require(ThreeBucketCache.isSafePrefix(segmentPrefix)) { "unsafe video hash for bucket cache: $videoHash" }
        require(ThreeBucketCache.isSafeKey(videoSegmentKey(videoHash, 0L))) {
            "video hash exceeds segment key limits: $videoHash"
        }
    }

    private var currentUri: Uri? = null
    private var activeReader: VideoRangeReader? = null
    private var opened = false
    private var prefixProtected = false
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
            if (!prefixProtected) {
                cache.protect(segmentPrefix)
                prefixProtected = true
            }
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
        if (prefixProtected) {
            cache.unprotect(segmentPrefix)
            prefixProtected = false
        }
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
        if (prefixProtected) {
            cache.unprotect(segmentPrefix)
            prefixProtected = false
        }
    }

    private fun loadSegmentForPosition(position: Long): ByteArray {
        val segIndex = position / segmentSizeBytes
        val cachedInMem = cachedSegmentBytes
        if (cachedSegmentIndex == segIndex && cachedInMem != null) {
            return cachedInMem
        }

        val segStart = segIndex * segmentSizeBytes
        val expectedLen = minOf(segmentSizeBytes.toLong(), totalSize - segStart).toInt()
        val segKey = videoSegmentKey(videoHash, segIndex)

        val diskFile = cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, segKey)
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
        writeSegmentToBucket3(segKey, fetched)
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

    private fun writeSegmentToBucket3(segKey: String, bytes: ByteArray) {
        val target = cache.fileForExternalWrite(CacheBucket.VIDEO_SEGMENT, segKey) ?: return
        val tmp = File(target.parentFile, "${target.name}.tmp")
        try {
            tmp.writeBytes(bytes)
            if (target.exists() && !target.delete()) {
                tmp.delete()
                return
            }
            if (!tmp.renameTo(target)) {
                tmp.delete()
                return
            }
            cache.registerExternalWrite(CacheBucket.VIDEO_SEGMENT, segKey)
        } catch (e: IOException) {
            tmp.delete()
            log("bucket3 segment cache write skipped for $segKey: ${e.message}")
        }
    }

    @OptIn(UnstableApi::class)
    class Factory(
        private val videoHash: String,
        private val cache: ThreeBucketCache,
        private val readerFactory: () -> VideoRangeReader,
        private val segmentSizeBytes: Int = DEFAULT_VIDEO_SEGMENT_SIZE_BYTES,
        private val log: (String) -> Unit = { PLog.i("PPassStream", it) },
    ) : DataSource.Factory {
        override fun createDataSource(): DataSource = IrohRangeDataSource(
            videoHash = videoHash,
            cache = cache,
            readerFactory = readerFactory,
            segmentSizeBytes = segmentSizeBytes,
            log = log,
        )
    }
}
