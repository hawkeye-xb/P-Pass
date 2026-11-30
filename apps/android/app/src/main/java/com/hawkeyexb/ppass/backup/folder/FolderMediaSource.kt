// 本地目录来源 → [MediaSnapshotSource] 适配（经 FolderRegistry 映射 bit 62 ID）。
// 不参与 G 游标与卷口径；授权失效抛 [SourceUnavailableException] 而非返回空集。
package com.hawkeyexb.ppass.backup.folder

import android.content.Context
import android.media.ExifInterface
import android.media.MediaMetadataRetriever
import android.net.Uri
import com.hawkeyexb.ppass.backup.BackupScope
import com.hawkeyexb.ppass.backup.flow.sourceVersionOf
import com.hawkeyexb.ppass.backup.order.MediaDetails
import com.hawkeyexb.ppass.backup.order.MediaSnapshot
import com.hawkeyexb.ppass.backup.order.MediaSnapshotSource
import com.hawkeyexb.ppass.backup.scopeTimeSecOf
import java.text.ParsePosition
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/** folder 快照的 volumeName 占位（不进 volumeNames/volumeVersions，只进快照字段）。 */
const val FOLDER_VOLUME = "folder"

/** 只照片和视频：mimeType 前缀判（生产 SAF 直接给 MIME，测试侧 File 实现按扩展名给同口径 MIME）。 */
fun isMediaMime(mimeType: String): Boolean =
    mimeType.startsWith("image/") || mimeType.startsWith("video/")

/**
 * 目录来源。[treeFor] 把已登记来源映射到一个已授权的树访问（生产给 [SafFolderTree]，测试给 [FileFolderTree]）。
 * 线程模型：与引擎一致——对账/计数/lookup 全在引擎的 io 线程串行；registry 自带锁。
 */
private data class FolderScanEntry(
    val record: FolderRecord,
    val tree: FolderTree,
    val filesByPath: Map<String, FolderFile>,
    val item: FolderItem,
)

class FolderMediaSnapshotSource(
    private val registry: FolderRegistry,
    private val scopeProvider: (() -> BackupScope?)? = null,
    private val captureAtMs: (FolderTree, FolderFile) -> Long? = { _, _ -> null },
    private val treeFor: (FolderRecord) -> FolderTree,
) : MediaSnapshotSource {

    /**
     * 对账扫描：每个现存来源完整枚举一次（授权失效抛 [SourceUnavailableException]，整轮等待）。
     * 枚举成功 → reconcile（新项分配 Long ID、缺席项删除并按源缺失走 existingIds 流程）。
     * 输出按 mediaId 严格升序（ID 全局分配不重复，直接排序）。
     */
    override fun <R> readInScope(afterId: Long, block: (Sequence<MediaSnapshot>) -> R): R {
        val scope = scopeProvider?.invoke()
        val scans = registry.allRecords().mapNotNull { record ->
            if (scope != null && record.bucketId !in scope.buckets) return@mapNotNull null
            if (scopeProvider != null && scope == null) return@mapNotNull null
            val tree = treeFor(record)
            // 枚举与对账必须先完成：授权失效在交给 block 前抛出，不能因消费方不遍历而吞掉。
            val files = tree.enumerate().filter { isMediaMime(it.mimeType) }
            registry.reconcile(record.id, files.map { it.relativePath })
            val byPath = files.associateBy { it.relativePath }
            Triple(record, tree, byPath)
        }
        // 先按全局 mediaId 归并目录项，再惰性读取拍摄时间；不能按来源分段产出，否则分页游标会越过较小 ID。
        val entries = scans.flatMap { (record, tree, byPath) ->
            val current = registry.record(record.id)
            current?.items?.values.orEmpty().map { item -> FolderScanEntry(record, tree, byPath, item) }
        }.sortedBy { it.item.mediaId }
        val snapshots = sequence {
            for ((record, tree, byPath, item) in entries) {
                if (item.mediaId <= afterId) continue
                val file = byPath[item.relativePath] ?: continue
                val captured = captureAtMs(tree, file)
                if (scope?.contains(record.bucketId, scopeTimeSecOf(captured ?: 0L, file.modifiedAtMs / 1000)) == false) continue
                yield(folderSnapshot(item, record.bucketId, file, captured))
            }
        }
        return block(snapshots)
    }

    /** changes 恒返回空批；目录新项只在 reconcile（readInScope）轮发现。 */
    override fun <R> readChangedSince(volumeName: String, afterGeneration: Long, afterMediaId: Long, block: (Sequence<MediaSnapshot>) -> R): R =
        block(emptySequence())

    /** 目录来源不参与 G 游标。 */
    override fun maxGeneration(volumeName: String): Long = 0L

    override val preciseGeneration: Boolean get() = true

    /** 不报卷：FlowEngine 的「按卷推 G」只遍历 MediaStore 卷。 */
    override fun volumeNames(): List<String> = emptyList()

    /** 游标过滤用：afterId ≥ 当前最大 mediaId 时目录段不可能还有未扫项（见 [FolderRegistry.maxMediaId]）。 */
    internal fun maxMediaId(): Long = registry.maxMediaId()

    override fun volumeVersions(): Map<String, String> = emptyMap()

    /** 单文件现状：文件没了 → null；授权失效抛 [SourceUnavailableException]。目录外 ID 返回 null。 */
    override fun lookup(mediaId: Long): MediaDetails? {
        if (!isFolderId(mediaId)) return null
        val opaque = registry.opaqueIdOfMedia(mediaId) ?: return null
        val record = registry.record(registry.sourceIdOfMedia(mediaId) ?: return null) ?: return null
        val relativePath = registry.relativePath(record.id, opaque) ?: return null
        val tree = treeFor(record)
        val uri = tree.uriOf(relativePath) ?: return null // 文件没了：源缺失（调用方按单张处理）
        val file = tree.stat(relativePath) ?: return null // 元数据取不全：该项目按不可得处理（ADR §3）
        val captured = captureAtMs(tree, file)
        return MediaDetails(
            snapshot = MediaSnapshot(
                mediaId = mediaId,
                sourceVersion = sourceVersionOf(file.modifiedAtMs / 1000, file.sizeBytes),
                bucketId = record.bucketId,
                generation = 0L,
                volumeName = FOLDER_VOLUME,
                dateAddedSec = scopeTimeSecOf(captured ?: 0L, file.modifiedAtMs / 1000),
            ),
            uri = uri,
            fileName = relativePath.substringAfterLast('/'),
            mimeType = file.mimeType,
            sizeBytes = file.sizeBytes,
            captureAtMs = captured ?: file.modifiedAtMs,
            // externalstorage 的 documentId 可推导真实路径则走引用导入，否则 null 回退复制（原生侧会再核路径与描述符一致性）。
            dataPath = tree.filePath(relativePath),
        )
    }

    /**
     * presence 对账的 folder 一侧（前提：本轮已先跑 [readInScope]）：授权失效抛 [SourceUnavailableException]。
     */
    override fun existingIds(mediaIds: Collection<Long>): Set<Long>? {
        val folderIds = mediaIds.filter { isFolderId(it) }
        if (folderIds.isEmpty()) return emptySet()
        val wanted = folderIds.toHashSet()
        // 涉及的来源先各做一次可用性确认（一次完整枚举；对账轮本来就要做）：
        // 授权失效 → 抛 → Composite 整体返回「不知道」。
        for (record in registry.allRecords()) {
            if (record.items.values.none { it.mediaId in wanted }) continue
            treeFor(record).enumerate()
        }
        val known = HashSet<Long>()
        for (record in registry.allRecords()) {
            for (item in record.items.values) known += item.mediaId
        }
        // 在映射里 = 还在；不在 = 最近一次可信扫描里缺席（含来源已移除清掉的映射）→ 按「不在」回答，
        // order 行经 mark 流程记源缺失（ADR §3「旧 ID 按可信扫描结果记源缺失」）。
        return folderIds.filterTo(HashSet()) { it in known }
    }
}

private fun folderSnapshot(item: FolderItem, bucketId: Long, file: FolderFile, capturedAtMs: Long?): MediaSnapshot = MediaSnapshot(
    mediaId = item.mediaId,
    sourceVersion = sourceVersionOf(file.modifiedAtMs / 1000, file.sizeBytes),
    bucketId = bucketId,
    generation = 0L,
    volumeName = FOLDER_VOLUME,
    dateAddedSec = scopeTimeSecOf(capturedAtMs ?: 0L, file.modifiedAtMs / 1000),
)

/** SAF 的媒体元数据读取：图片读 EXIF，视频读容器创建时间；失败只表示时间未知，不影响文件是否存在。 */
class SafFolderCaptureTimeReader(private val context: Context) {
    fun read(tree: FolderTree, file: FolderFile): Long? {
        val uri = tree.uriOf(file.relativePath)?.let(Uri::parse) ?: return null
        return runCatching {
            when {
                file.mimeType.startsWith("image/") -> readImageCapture(uri)
                file.mimeType.startsWith("video/") -> readVideoCapture(uri)
                else -> null
            }
        }.getOrNull()
    }

    private fun readImageCapture(uri: Uri): Long? {
        context.contentResolver.openInputStream(uri)?.use { input ->
            @Suppress("DEPRECATION")
            val exif = ExifInterface(input)
            for (tag in listOf("DateTimeOriginal", "DateTimeDigitized", "DateTime")) {
                val raw = exif.getAttribute(tag) ?: continue
                val offset = exif.getAttribute("OffsetTime${tag.removePrefix("DateTime")}")
                parseExifDateTime(raw, offset, TimeZone.getDefault())?.let { return it }
            }
        }
        return null
    }

    private fun readVideoCapture(uri: Uri): Long? {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(context, uri)
            val raw = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DATE) ?: return null
            parseDate(raw, "yyyyMMdd'T'HHmmss.SSS'Z'", utc = true)
                ?: parseDate(raw, "yyyyMMdd'T'HHmmss'Z'", utc = true)
        } finally {
            retriever.release()
        }
    }

    private fun parseDate(raw: String, pattern: String, utc: Boolean): Long? {
        val format = SimpleDateFormat(pattern, Locale.US)
        format.isLenient = false
        if (utc) format.timeZone = TimeZone.getTimeZone("UTC")
        val position = ParsePosition(0)
        val parsed: Date = format.parse(raw, position) ?: return null
        return if (position.index == raw.length) parsed.time else null
    }
}

internal fun parseExifDateTime(raw: String, offset: String?, defaultZone: TimeZone): Long? {
    val format = SimpleDateFormat("yyyy:MM:dd HH:mm:ss", Locale.US)
    format.isLenient = false
    format.timeZone = offset?.let { runCatching { java.time.ZoneId.of(it) }.getOrNull() }
        ?.let(TimeZone::getTimeZone) ?: defaultZone
    val position = ParsePosition(0)
    val parsed: Date = format.parse(raw, position) ?: return null
    return if (position.index == raw.length) parsed.time else null
}
