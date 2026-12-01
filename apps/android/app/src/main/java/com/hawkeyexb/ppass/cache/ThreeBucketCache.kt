package com.hawkeyexb.ppass.cache

import android.content.Context
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.ui.allocatableCacheBytes
import com.hawkeyexb.ppass.ui.evictPhotoPreviews
import java.io.File
import java.io.IOException

internal const val CACHE_MIB: Long = 1024L * 1024L
internal const val CACHE_MIN_TOTAL_BYTES: Long = 150L * CACHE_MIB
internal const val CACHE_MAX_TOTAL_BYTES: Long = 1500L * CACHE_MIB
internal const val CACHE_LOW_SPACE_THRESHOLD_BYTES: Long = 1024L * CACHE_MIB

/**
 * 三桶物理隔离缓存目录（位于 `context.cacheDir` 下）。
 * 配额比例 40% / 30% / 30%，封顶 600 MiB / 450 MiB / 450 MiB；
 * 正常写入只在当前桶内 LRU 淘汰，低空间兜底时按 桶 3 → 桶 2 → 桶 1 优先级跨桶淘汰。
 */
enum class CacheBucket(
    val dirName: String,
    val ratioPercent: Int,
    val maxBytes: Long,
) {
    /** 桶 1 · 256px 缩略图保底桶（40%，封顶 600 MiB，正常写入不被大图/视频挤出）。 */
    THUMB_256("cache-thumb-256", 40, 600L * CACHE_MIB),

    /** 桶 2 · 1440 大图预览与临时原图（30%，封顶 450 MiB）。 */
    PREVIEW_1440("cache-preview-1440", 30, 450L * CACHE_MIB),

    /** 桶 3 · 视频分片 / 视频缓存（30%，封顶 450 MiB，预留给 M2.5）。 */
    VIDEO_SEGMENT("cache-video-segments", 30, 450L * CACHE_MIB),
    ;

    companion object {
        /** 低空间跨桶淘汰优先级：桶 3 → 桶 2 → 桶 1。 */
        val LOW_SPACE_EVICTION_ORDER: List<CacheBucket> = listOf(
            VIDEO_SEGMENT,
            PREVIEW_1440,
            THUMB_256,
        )
    }
}

data class ThreeBucketQuota(
    val totalBytes: Long,
    val thumb256Bytes: Long,
    val preview1440Bytes: Long,
    val videoSegmentBytes: Long,
) {
    fun limitFor(bucket: CacheBucket): Long = when (bucket) {
        CacheBucket.THUMB_256 -> thumb256Bytes
        CacheBucket.PREVIEW_1440 -> preview1440Bytes
        CacheBucket.VIDEO_SEGMENT -> videoSegmentBytes
    }
}

/**
 * 冷启动配额公式：`clamp(availableBytes * 5%, 150 MiB, 1500 MiB)`，
 * 再按 40% / 30% / 30% 分配到三桶（各受 600 / 450 / 450 MiB 封顶约束）。
 */
internal fun computeThreeBucketQuota(availableBytes: Long): ThreeBucketQuota {
    val safeAvailable = availableBytes.coerceAtLeast(0L)
    val fivePercent = safeAvailable / 20L
    val total = fivePercent.coerceIn(CACHE_MIN_TOTAL_BYTES, CACHE_MAX_TOTAL_BYTES)
    val thumb = (total * CacheBucket.THUMB_256.ratioPercent / 100L)
        .coerceAtMost(CacheBucket.THUMB_256.maxBytes)
    val preview = (total * CacheBucket.PREVIEW_1440.ratioPercent / 100L)
        .coerceAtMost(CacheBucket.PREVIEW_1440.maxBytes)
    val video = (total - thumb - preview)
        .coerceAtMost(CacheBucket.VIDEO_SEGMENT.maxBytes)
        .coerceAtLeast(0L)
    return ThreeBucketQuota(
        totalBytes = thumb + preview + video,
        thumb256Bytes = thumb,
        preview1440Bytes = preview,
        videoSegmentBytes = video,
    )
}

/**
 * 三桶有界磁盘 LRU 缓存。
 * 离线元数据 SQLite 与备份账本不在此类管理范围内，[clearAll] 仅删除三桶缓存文件与内存缩略图缓存。
 */
class ThreeBucketCache(
    private val cacheRoot: File,
    val quota: ThreeBucketQuota,
    private val freeSpaceBytes: () -> Long = { cacheRoot.usableSpace },
    private val clockMs: () -> Long = System::currentTimeMillis,
    private val onMemoryClear: () -> Unit = {},
    private val log: (String) -> Unit = { PLog.i("PPassCache", it) },
) {
    private val lock = Any()

    fun bucketDir(bucket: CacheBucket): File = File(cacheRoot, bucket.dirName)

    fun fileFor(bucket: CacheBucket, key: String): File = File(bucketDir(bucket), sanitizeKey(key))

    fun getBytes(bucket: CacheBucket, key: String): ByteArray? = synchronized(lock) {
        val file = fileFor(bucket, key)
        if (!file.isFile) return null
        file.setLastModified(clockMs())
        runCatching { file.readBytes() }.getOrNull()
    }

    fun getFileIfPresent(bucket: CacheBucket, key: String): File? = synchronized(lock) {
        val file = fileFor(bucket, key)
        if (!file.isFile) return null
        file.setLastModified(clockMs())
        file
    }

    fun putBytes(bucket: CacheBucket, key: String, data: ByteArray): File? = synchronized(lock) {
        val dir = bucketDir(bucket).apply { mkdirs() }
        val target = File(dir, sanitizeKey(key))
        val temp = File(dir, "${target.name}.tmp")
        val neededBytes = data.size.toLong()
        evictForLowSpaceIfNeeded(neededBytes)

        var written = false
        for (attempt in 0..1) {
            try {
                temp.writeBytes(data)
                written = true
                break
            } catch (e: IOException) {
                temp.delete()
                if (attempt == 0) {
                    val freed = evictAcrossBuckets(neededBytes.coerceAtLeast(1L))
                    log("cache write retry after IOException in ${bucket.dirName}, freed=$freed")
                    if (freed <= 0L) return null
                } else {
                    log("cache write failed in ${bucket.dirName}: ${e.message}")
                    return null
                }
            }
        }
        if (!written) return null

        if (target.exists() && !target.delete()) {
            temp.delete()
            return null
        }
        if (!temp.renameTo(target)) {
            temp.delete()
            return null
        }
        target.setLastModified(clockMs())
        trimBucketToQuota(bucket, protectedFile = target)
        target
    }

    /**
     * 在已有文件落盘（例如视频下载完成到 [fileFor]）后登记并执行该桶 LRU 裁剪与低空间检查。
     */
    fun onFileWritten(bucket: CacheBucket, file: File) = synchronized(lock) {
        if (!file.isFile) return
        file.setLastModified(clockMs())
        evictForLowSpaceIfNeeded(0L, protectedFile = file)
        trimBucketToQuota(bucket, protectedFile = file)
    }

    /** 主动触发一次低空间检查与按「桶 3 → 桶 2 → 桶 1」优先级淘汰。 */
    fun enforceLowSpacePolicy(extraNeededBytes: Long = 0L): Long = synchronized(lock) {
        evictForLowSpaceIfNeeded(extraNeededBytes)
    }

    fun bucketUsageBytes(bucket: CacheBucket): Long = synchronized(lock) {
        bucketFiles(bucket).sumOf { it.length() }
    }

    fun totalUsageBytes(): Long = synchronized(lock) {
        CacheBucket.entries.sumOf { bucket -> bucketFiles(bucket).sumOf { it.length() } }
    }

    /** 清空三桶缓存文件与内存预览缓存，不动离线元数据 SQLite 与备份账本。 */
    fun clearAll(): Long = synchronized(lock) {
        var freed = 0L
        for (bucket in CacheBucket.entries) {
            val dir = bucketDir(bucket)
            if (!dir.isDirectory) continue
            for (child in dir.listFiles().orEmpty()) {
                val len = if (child.isFile) child.length() else 0L
                if (child.deleteRecursively()) {
                    freed += len
                }
            }
        }
        onMemoryClear()
        log("cache cleared: freed=$freed bytes")
        freed
    }

    private fun evictForLowSpaceIfNeeded(
        neededBytes: Long,
        protectedFile: File? = null,
    ): Long {
        val free = freeSpaceBytes()
        if (free >= CACHE_LOW_SPACE_THRESHOLD_BYTES && free >= neededBytes) return 0L
        val deficit = (CACHE_LOW_SPACE_THRESHOLD_BYTES - free).coerceAtLeast(neededBytes)
        return evictAcrossBuckets(deficit, protectedFile)
    }

    private fun evictAcrossBuckets(targetFreeBytes: Long, protectedFile: File? = null): Long {
        if (targetFreeBytes <= 0L) return 0L
        var freed = 0L
        for (bucket in CacheBucket.LOW_SPACE_EVICTION_ORDER) {
            if (freed >= targetFreeBytes) break
            val files = bucketFiles(bucket).sortedBy { it.lastModified() }
            for (file in files) {
                if (freed >= targetFreeBytes) break
                if (protectedFile != null && file.canonicalPath == protectedFile.canonicalPath) continue
                val size = file.length()
                if (file.delete()) {
                    freed += size
                }
            }
        }
        return freed
    }

    private fun trimBucketToQuota(bucket: CacheBucket, protectedFile: File? = null) {
        val limit = quota.limitFor(bucket)
        val files = bucketFiles(bucket).sortedBy { it.lastModified() }
        var total = files.sumOf { it.length() }
        if (total <= limit) return
        for (file in files) {
            if (total <= limit) break
            if (protectedFile != null && file.canonicalPath == protectedFile.canonicalPath) continue
            val size = file.length()
            if (file.delete()) {
                total -= size
            }
        }
    }

    private fun bucketFiles(bucket: CacheBucket): List<File> {
        val dir = bucketDir(bucket)
        if (!dir.isDirectory) return emptyList()
        return dir.listFiles().orEmpty().filter { it.isFile && !it.name.endsWith(".tmp") }
    }

    private fun sanitizeKey(key: String): String =
        key.replace(Regex("[^A-Za-z0-9._-]"), "_")
}

internal object AppMediaCache {
    @Volatile
    private var instance: ThreeBucketCache? = null

    /** App 冷启动调用一次，按当时可用空间冻结本次运行的三桶定额。 */
    fun initOnColdStart(context: Context): ThreeBucketCache {
        instance?.let { return it }
        synchronized(this) {
            instance?.let { return it }
            val appContext = context.applicationContext
            val available = allocatableCacheBytes(appContext)
            val quota = computeThreeBucketQuota(available)
            val created = ThreeBucketCache(
                cacheRoot = appContext.cacheDir,
                quota = quota,
                freeSpaceBytes = { allocatableCacheBytes(appContext) },
                onMemoryClear = { evictPhotoPreviews() },
            )
            instance = created
            PLog.i(
                "PPassCache",
                "cold-start quota: avail=${available / CACHE_MIB}MiB total=${quota.totalBytes / CACHE_MIB}MiB " +
                    "(t256=${quota.thumb256Bytes / CACHE_MIB}MiB p1440=${quota.preview1440Bytes / CACHE_MIB}MiB " +
                    "vid=${quota.videoSegmentBytes / CACHE_MIB}MiB)",
            )
            return created
        }
    }

    fun get(context: Context): ThreeBucketCache = instance ?: initOnColdStart(context)
}
