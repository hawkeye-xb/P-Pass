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
 * 四桶物理隔离缓存目录（位于 `context.cacheDir` 下）。
 * 配额比例 35% / 25% / 20% / 20%，封顶 525 / 375 / 300 / 300 MiB（低配 150 MiB 下 52.5 / 37.5 / 30 / 30 MiB）；
 * 正常写入只在当前桶内纯字节 LRU 淘汰，低空间兜底时按 桶 4 → 桶 3 → 桶 2 → 桶 1 优先级跨桶淘汰。
 */
enum class CacheBucket(
    val dirName: String,
    val ratioPercent: Int,
    val maxBytes: Long,
) {
    /** 桶 1 · 256px 缩略图保底桶（35%，封顶 525 MiB，正常写入不被大图/视频/原图挤出）。 */
    THUMB_256("cache-thumb-256", 35, 525L * CACHE_MIB),

    /** 桶 2 · 1440 大图预览与实况/动态伴随短片（25%，封顶 375 MiB）。 */
    PREVIEW_1440("cache-preview-1440", 25, 375L * CACHE_MIB),

    /** 桶 3 · 视频流式分片 / 视频缓存（20%，封顶 300 MiB）。 */
    VIDEO_SEGMENT("cache-video-segments", 20, 300L * CACHE_MIB),

    /** 桶 4 · 按需拉取静态原图（20%，封顶 300 MiB，`<hash>.<ext>`）。 */
    ORIGINALS("cache-originals", 20, 300L * CACHE_MIB),
    ;

    companion object {
        /** 低空间跨桶淘汰优先级：桶 4 → 桶 3 → 桶 2 → 桶 1。 */
        val LOW_SPACE_EVICTION_ORDER: List<CacheBucket> = listOf(
            ORIGINALS,
            VIDEO_SEGMENT,
            PREVIEW_1440,
            THUMB_256,
        )

        /** 隔离操作（批量暂存/分享、超大单图）允许回收的桶范围：仅限桶 4 → 桶 3，绝不触及桶 2 预览与桶 1 缩略图（INV-2）。 */
        val ISOLATED_RECLAIM_ORDER: List<CacheBucket> = listOf(
            ORIGINALS,
            VIDEO_SEGMENT,
        )
    }
}

data class ThreeBucketQuota(
    val totalBytes: Long,
    val thumb256Bytes: Long,
    val preview1440Bytes: Long,
    val videoSegmentBytes: Long,
    val originalsBytes: Long = 0L,
) {
    fun limitFor(bucket: CacheBucket): Long = when (bucket) {
        CacheBucket.THUMB_256 -> thumb256Bytes
        CacheBucket.PREVIEW_1440 -> preview1440Bytes
        CacheBucket.VIDEO_SEGMENT -> videoSegmentBytes
        CacheBucket.ORIGINALS -> originalsBytes
    }
}

/**
 * 冷启动配额公式：`clamp(availableBytes * 5%, 150 MiB, 1500 MiB)`，
 * 再按 35% / 25% / 20% / 20% 分配到四桶（各受 525 / 375 / 300 / 300 MiB 封顶约束）。
 */
internal fun computeThreeBucketQuota(availableBytes: Long): ThreeBucketQuota {
    val safeAvailable = availableBytes.coerceAtLeast(0L)
    val fivePercent = safeAvailable / 20L
    val total = fivePercent.coerceIn(CACHE_MIN_TOTAL_BYTES, CACHE_MAX_TOTAL_BYTES)
    val thumb = (total * CacheBucket.THUMB_256.ratioPercent / 100L)
        .coerceAtMost(CacheBucket.THUMB_256.maxBytes)
    val preview = (total * CacheBucket.PREVIEW_1440.ratioPercent / 100L)
        .coerceAtMost(CacheBucket.PREVIEW_1440.maxBytes)
    val video = (total * CacheBucket.VIDEO_SEGMENT.ratioPercent / 100L)
        .coerceAtMost(CacheBucket.VIDEO_SEGMENT.maxBytes)
    val originals = (total - thumb - preview - video)
        .coerceAtMost(CacheBucket.ORIGINALS.maxBytes)
        .coerceAtLeast(0L)
    return ThreeBucketQuota(
        totalBytes = thumb + preview + video + originals,
        thumb256Bytes = thumb,
        preview1440Bytes = preview,
        videoSegmentBytes = video,
        originalsBytes = originals,
    )
}

/**
 * 四桶有界磁盘 LRU 缓存。
 * 离线元数据 SQLite 与备份账本不在此类管理范围内，[clearAll] 仅删除四桶缓存文件与内存缩略图缓存。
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
    /** 同毫秒/粗粒度文件系统时间戳下递增序号，保证 LRU 顺序确定性。 */
    private var accessCounter: Long = 0L
    private val accessOrder = HashMap<String, Long>()
    /** 活跃播放保护前缀计数（支持同一前缀多次 protect/unprotect 配对不提前失效）。 */
    private val protectedPrefixCounts = HashMap<String, Int>()

    companion object {
        private const val MAX_KEY_BYTES = 128

        /** 校验文件名：只允许安全字符（拒绝 `../` 逃逸、隐藏文件与 `.tmp` 临时文件冲突）。 */
        fun isSafeKey(key: String): Boolean {
            if (key.isEmpty() || key.startsWith('.') || key.endsWith(".tmp") || key.contains("..")) return false
            if (key.toByteArray(Charsets.UTF_8).size > MAX_KEY_BYTES) return false
            return key.all { ch ->
                ch in '0'..'9' || ch in 'A'..'Z' || ch in 'a'..'z' || ch == '-' || ch == '_' || ch == '.'
            }
        }

        /** 校验保护前缀：只允许安全字符且不能为空，避免空串或 `..` 误伤。 */
        fun isSafePrefix(prefix: String): Boolean {
            if (prefix.isEmpty() || prefix.startsWith('.') || prefix.contains("..")) return false
            if (prefix.toByteArray(Charsets.UTF_8).size > MAX_KEY_BYTES) return false
            return prefix.all { ch ->
                ch in '0'..'9' || ch in 'A'..'Z' || ch in 'a'..'z' || ch == '-' || ch == '_' || ch == '.'
            }
        }
    }

    fun bucketDir(bucket: CacheBucket): File = File(cacheRoot, bucket.dirName)

    fun fileFor(bucket: CacheBucket, key: String): File = File(bucketDir(bucket), sanitizeKey(key))

    /** 为外部写入方（如 Rust 分片写盘）分配安全的目标路径并确保桶目录存在。 */
    fun fileForExternalWrite(bucket: CacheBucket, key: String): File? {
        if (!isSafeKey(key)) return null
        val dir = bucketDir(bucket).apply { mkdirs() }
        return File(dir, key)
    }

    fun getBytes(bucket: CacheBucket, key: String): ByteArray? = synchronized(lock) {
        val file = fileFor(bucket, key)
        if (!file.isFile) return null
        touchLocked(bucket, file)
        runCatching { file.readBytes() }.getOrNull()
    }

    fun getFileIfPresent(bucket: CacheBucket, key: String): File? = synchronized(lock) {
        val file = fileFor(bucket, key)
        if (!file.isFile) return null
        touchLocked(bucket, file)
        file
    }

    /** 按安全前缀查找桶内最新文件（0 业务前缀语义感知，命中即更新 LRU 访问序）。 */
    fun findByPrefix(bucket: CacheBucket, prefix: String): File? = synchronized(lock) {
        if (!isSafePrefix(prefix)) return null
        val hit = bucketFiles(bucket)
            .filter { it.name.startsWith(prefix) }
            .maxByOrNull { it.lastModified() }
            ?: return null
        touchLocked(bucket, hit)
        hit
    }

    /** 未受活跃引用保护时删除匹配前缀的全部条目（用于晋升即清桶或损坏清理），返回释放字节数。 */
    fun removeByPrefixIfUnprotected(bucket: CacheBucket, prefix: String): Long = synchronized(lock) {
        if (!isSafePrefix(prefix)) return 0L
        var freed = 0L
        for (file in bucketFiles(bucket)) {
            if (!file.name.startsWith(prefix)) continue
            if (isProtectedLocked(file.name)) continue
            val len = file.length()
            if (file.delete()) {
                freed += len
                accessOrder.remove(orderKey(bucket, file.name))
            }
        }
        freed
    }

    /** 未受保护时删除单个缓存条目（如长度不匹配清理），返回是否已删除。 */
    fun removeIfUnprotected(bucket: CacheBucket, key: String): Boolean = synchronized(lock) {
        if (!isSafeKey(key)) return false
        val file = File(bucketDir(bucket), key)
        if (!file.isFile || isProtectedLocked(file.name)) return false
        val deleted = file.delete()
        if (deleted) {
            accessOrder.remove(orderKey(bucket, file.name))
        }
        deleted
    }

    fun putBytes(bucket: CacheBucket, key: String, data: ByteArray): File? = synchronized(lock) {
        val neededBytes = data.size.toLong()
        val limit = quota.limitFor(bucket)
        if (neededBytes <= 0L || neededBytes > limit) return null
        val dir = bucketDir(bucket).apply { mkdirs() }
        val target = File(dir, sanitizeKey(key))
        val temp = File(dir, "${target.name}.tmp")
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
        touchLocked(bucket, target)
        trimBucketToQuota(bucket)
        target
    }

    /**
     * 在已有文件落盘（例如视频下载或外部写盘完成到 [fileFor]）后登记并执行该桶确定性 LRU 裁剪与低空间检查。
     */
    fun onFileWritten(bucket: CacheBucket, file: File) = synchronized(lock) {
        if (!file.isFile || file.name.endsWith(".tmp")) return
        val expectedDir = runCatching { bucketDir(bucket).canonicalFile }.getOrNull() ?: return
        val actualParent = runCatching { file.canonicalFile.parentFile }.getOrNull() ?: return
        if (actualParent != expectedDir) return
        onFileWrittenLocked(bucket, file, allowOversized = true)
    }

    /**
     * 与 iOS `registerExternalWrite` 对称：校验安全 key 后登记外部写盘文件，更新确定性 LRU、检查低空间并按配额裁剪。
     */
    fun registerExternalWrite(bucket: CacheBucket, key: String): Boolean = synchronized(lock) {
        if (!isSafeKey(key)) return false
        val file = File(bucketDir(bucket), key)
        if (!file.isFile) return false
        onFileWrittenLocked(bucket, file, allowOversized = false)
        true
    }

    /** 将指定前缀加入活跃播放保护名单；期间单桶 LRU 与 `< 1 GB` 低空间淘汰均不得删除匹配条目。 */
    fun protect(prefix: String) = synchronized(lock) {
        if (!isSafePrefix(prefix)) return
        protectedPrefixCounts[prefix] = (protectedPrefixCounts[prefix] ?: 0) + 1
    }

    /** 解除对指定前缀的活跃播放保护；若对应桶当前超过配额，立即按 LRU 回收至配额上限。 */
    fun unprotect(prefix: String) = synchronized(lock) {
        if (!isSafePrefix(prefix)) return
        val count = protectedPrefixCounts[prefix] ?: return
        if (count <= 1) {
            protectedPrefixCounts.remove(prefix)
            for (bucket in CacheBucket.entries) {
                trimBucketToQuota(bucket)
            }
        } else {
            protectedPrefixCounts[prefix] = count - 1
        }
    }

    /** 查询指定 key 当前是否受活跃播放保护（测试/诊断用）。 */
    fun isProtected(key: String): Boolean = synchronized(lock) {
        isProtectedLocked(key)
    }

    /** 列出指定桶当前存活的 key（测试/诊断用）。 */
    fun keys(bucket: CacheBucket): List<String> = synchronized(lock) {
        bucketFiles(bucket).map { it.name }
    }

    /** 主动触发一次低空间检查与按「桶 4 → 桶 3 → 桶 2 → 桶 1」优先级淘汰。 */
    fun enforceLowSpacePolicy(extraNeededBytes: Long = 0L): Long = synchronized(lock) {
        evictForLowSpaceIfNeeded(extraNeededBytes)
    }

    /** 按指定桶优先级回收至少 [targetFreeBytes] 空间（跳过受保护条目）；默认按全四桶 `4 → 3 → 2 → 1`。 */
    fun reclaimBytes(
        targetFreeBytes: Long,
        allowedBuckets: List<CacheBucket> = CacheBucket.LOW_SPACE_EVICTION_ORDER,
    ): Long = synchronized(lock) {
        if (targetFreeBytes <= 0L) return 0L
        evictAcrossBuckets(targetFreeBytes, allowedBuckets = allowedBuckets)
    }

    /** 清扫指定桶内残余的 `.inflight-*.part` / `.part` / `.tmp` 暂存文件以及 `.fetch` 原生下载暂存目录。 */
    fun sweepInflightTempFiles(bucket: CacheBucket): Int = synchronized(lock) {
        val dir = bucketDir(bucket)
        if (!dir.isDirectory) return 0
        var removed = 0
        for (child in dir.listFiles().orEmpty()) {
            val name = child.name
            if (child.isFile && (name.endsWith(".part") || name.endsWith(".tmp"))) {
                if (child.delete()) removed++
            } else if (child.isDirectory && name == ".fetch") {
                if (child.deleteRecursively()) removed++
            }
        }
        removed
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
        accessOrder.clear()
        onMemoryClear()
        log("cache cleared: freed=$freed bytes")
        freed
    }

    private data class Entry(
        val file: File,
        val name: String,
        val size: Long,
        val mtimeMs: Long,
        val order: Long,
    )

    private fun orderKey(bucket: CacheBucket, name: String): String = "${bucket.dirName}/$name"

    private fun isProtectedLocked(name: String): Boolean =
        protectedPrefixCounts.keys.any { name.startsWith(it) }

    private fun touchLocked(bucket: CacheBucket, file: File) {
        accessCounter += 1L
        accessOrder[orderKey(bucket, file.name)] = accessCounter
        file.setLastModified(clockMs())
    }

    private fun onFileWrittenLocked(bucket: CacheBucket, file: File, allowOversized: Boolean) {
        touchLocked(bucket, file)
        evictForLowSpaceIfNeeded(0L, protectedFile = file)
        val protectOversized = if (allowOversized && file.length() > quota.limitFor(bucket)) file else null
        trimBucketToQuota(bucket, protectedFile = protectOversized)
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

    private fun evictAcrossBuckets(
        targetFreeBytes: Long,
        protectedFile: File? = null,
        allowedBuckets: List<CacheBucket> = CacheBucket.LOW_SPACE_EVICTION_ORDER,
    ): Long {
        if (targetFreeBytes <= 0L) return 0L
        var freed = 0L
        val protectedPath = protectedFile?.let { runCatching { it.canonicalPath }.getOrNull() }
        for (bucket in allowedBuckets) {
            if (freed >= targetFreeBytes) break
            for (entry in sortedOldestFirst(bucket)) {
                if (freed >= targetFreeBytes) break
                if (protectedPath != null && runCatching { entry.file.canonicalPath }.getOrNull() == protectedPath) continue
                if (isProtectedLocked(entry.name)) continue
                if (entry.file.delete()) {
                    freed += entry.size
                    accessOrder.remove(orderKey(bucket, entry.name))
                }
            }
        }
        return freed
    }

    private fun trimBucketToQuota(bucket: CacheBucket, protectedFile: File? = null) {
        val limit = quota.limitFor(bucket)
        val entries = sortedOldestFirst(bucket)
        var total = entries.sumOf { it.size }
        if (total <= limit) return
        val protectedPath = protectedFile?.let { runCatching { it.canonicalPath }.getOrNull() }
        for (entry in entries) {
            if (total <= limit) break
            if (protectedPath != null && runCatching { entry.file.canonicalPath }.getOrNull() == protectedPath) continue
            if (isProtectedLocked(entry.name)) continue
            if (entry.file.delete()) {
                total -= entry.size
                accessOrder.remove(orderKey(bucket, entry.name))
            }
        }
    }

    private fun sortedOldestFirst(bucket: CacheBucket): List<Entry> =
        bucketFiles(bucket)
            .map { file ->
                Entry(
                    file = file,
                    name = file.name,
                    size = file.length(),
                    mtimeMs = file.lastModified(),
                    order = accessOrder[orderKey(bucket, file.name)] ?: 0L,
                )
            }
            .sortedWith(
                compareBy<Entry> { it.mtimeMs }
                    .thenBy { it.order }
                    .thenBy { it.name },
            )

    private fun bucketFiles(bucket: CacheBucket): List<File> {
        val dir = bucketDir(bucket)
        if (!dir.isDirectory) return emptyList()
        return dir.listFiles().orEmpty().filter { it.isFile && !it.name.endsWith(".tmp") && !it.name.startsWith(".") }
    }

    private fun sanitizeKey(key: String): String {
        var cleaned = key.replace(Regex("[^A-Za-z0-9._-]"), "_")
        while (cleaned.contains("..")) {
            cleaned = cleaned.replace("..", "_")
        }
        while (cleaned.startsWith('.')) {
            cleaned = "_" + cleaned.substring(1)
        }
        if (cleaned.length > MAX_KEY_BYTES) {
            cleaned = cleaned.substring(0, MAX_KEY_BYTES)
        }
        if (cleaned.endsWith(".tmp")) {
            cleaned = cleaned.dropLast(4) + "_tmp"
        }
        if (cleaned.isEmpty()) {
            cleaned = "_"
        }
        return cleaned
    }
}

internal object AppMediaCache {
    @Volatile
    private var instance: ThreeBucketCache? = null

    /** App 冷启动调用一次，按当时可用空间冻结本次运行的四桶定额并清扫孤立暂存。 */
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
            runCatching { created.sweepInflightTempFiles(CacheBucket.ORIGINALS) }
            runCatching { com.hawkeyexb.ppass.ui.ActiveBatchShareRegistry.sweepOrphanedShareDirs(File(appContext.cacheDir, "share")) }
            instance = created
            PLog.i(
                "PPassCache",
                "cold-start quota: avail=${available / CACHE_MIB}MiB total=${quota.totalBytes / CACHE_MIB}MiB " +
                    "(t256=${quota.thumb256Bytes / CACHE_MIB}MiB p1440=${quota.preview1440Bytes / CACHE_MIB}MiB " +
                    "vid=${quota.videoSegmentBytes / CACHE_MIB}MiB orig=${quota.originalsBytes / CACHE_MIB}MiB)",
            )
            return created
        }
    }

    fun get(context: Context): ThreeBucketCache = instance ?: initOnColdStart(context)

    internal fun resetForTest() {
        synchronized(this) {
            instance = null
        }
    }
}
