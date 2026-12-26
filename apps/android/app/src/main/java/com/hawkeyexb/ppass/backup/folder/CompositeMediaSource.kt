// 组合层：将 MediaStore 来源与本地目录来源合并为统一的 [MediaSnapshotSource] / [MediaImporter]。
package com.hawkeyexb.ppass.backup.folder

import com.hawkeyexb.ppass.backup.flow.MediaImporter
import com.hawkeyexb.ppass.backup.flow.SourceUnavailableException
import com.hawkeyexb.ppass.backup.order.MediaDetails
import com.hawkeyexb.ppass.backup.order.MediaSnapshot
import com.hawkeyexb.ppass.backup.order.MediaSnapshotSource

/**
 * MediaStore × 目录的组合快照源：
 * - [readInScope] 先枚举 folder（授权失效在产出任何行前抛出）再读 MediaStore，按 mediaId 严格升序输出（bit 62 保证）。
 * - G 游标 / 卷口径 / [maxGeneration] 仅来自 MediaStore 段；[lookup] 按 bit 62 分发。
 * - [existingIds] 按来源子集分别询问，任一被询来源不可信时整体返回 null，绝不返回部分并集。
 */
class CompositeMediaSnapshotSource(
    private val primary: MediaSnapshotSource,
    private val folder: MediaSnapshotSource,
) : MediaSnapshotSource {

    override fun <R> readInScope(afterId: Long, block: (Sequence<MediaSnapshot>) -> R): R {
        // 目录段没有游标：完整枚举只在「afterId 还没扫进目录命名空间」时做一次。对账扫描每 64 张
        // 调一次 [readInScope]，游标推进过目录段后再枚举是纯浪费（O(n²)），且 [needsNewOrder] 幂等。
        val folderMax = (folder as? FolderMediaSnapshotSource)?.maxMediaId() ?: Long.MAX_VALUE
        if (afterId >= folderMax) return primary.readInScope(afterId, block)
        // folder 的完整枚举与授权检查仍在进入 block 前完成；只把快照序列惰性拼接，不再物化整个目录。
        return folder.readInScope(afterId) { folderRows ->
            primary.readInScope(afterId) { rows ->
                block(rows + folderRows)
            }
        }
    }

    override fun <R> readChangedSince(volumeName: String, afterGeneration: Long, afterMediaId: Long, block: (Sequence<MediaSnapshot>) -> R): R =
        primary.readChangedSince(volumeName, afterGeneration, afterMediaId, block)

    override fun maxGeneration(volumeName: String): Long = primary.maxGeneration(volumeName)

    override val preciseGeneration: Boolean get() = primary.preciseGeneration

    override fun volumeNames(): List<String> = primary.volumeNames()

    override fun volumeVersions(): Map<String, String> = primary.volumeVersions()

    override fun lookup(mediaId: Long): MediaDetails? =
        if (isFolderId(mediaId)) folder.lookup(mediaId) else primary.lookup(mediaId)

    override fun existingIds(mediaIds: Collection<Long>): Set<Long>? = try {
        // 按来源子集分别询问（空子集跳过），任一不可信或授权失效均返回整体 null。
        val (folderIds, primaryIds) = mediaIds.partition { isFolderId(it) }
        val folderPart = if (folderIds.isEmpty()) emptySet() else (folder.existingIds(folderIds) ?: return null)
        val primaryPart = if (primaryIds.isEmpty()) emptySet() else (primary.existingIds(primaryIds) ?: return null)
        // 任一被询来源不可信 → 整体 null，绝不写部分并集。
        primaryPart + folderPart
    } catch (failure: SourceUnavailableException) {
        // 任何相关来源不可信 → 整体「不知道」。
        null
    }

    /**
     * 目录段独立对账入口（供 reconcile 轮发现 SAF 目录新素材），不含 MediaStore 段；授权失效抛 [SourceUnavailableException]。
     */
    internal fun readFolderInScope(afterId: Long = 0L): Sequence<MediaSnapshot> =
        folder.readInScope(afterId) { it }
}

/**
 * 组合导入器：按来源分发 import 并把 folder 侧 [SecurityException] 转为 [SourceUnavailableException]（防止误记单张失败）。
 */
internal class CompositeMediaImporter(private val primary: MediaImporter) : MediaImporter by primary {
    override fun import(
        mediaId: Long,
        contentUri: String,
        dataPath: String?,
        ownership: com.hawkeyexb.ppass.backup.flow.ImportOwnershipToken,
    ): com.hawkeyexb.ppass.backup.flow.ImportResult = try {
        primary.import(mediaId, contentUri, dataPath, ownership)
    } catch (failure: SecurityException) {
        if (isFolderId(mediaId)) {
            throw SourceUnavailableException("folder permission revoked (mediaId bit62): ${failure.javaClass.simpleName}", failure)
        } else {
            throw failure
        }
    }

    override fun import(mediaId: Long, contentUri: String, dataPath: String?): com.hawkeyexb.ppass.backup.flow.ImportResult = try {
        primary.import(mediaId, contentUri, dataPath)
    } catch (failure: SecurityException) {
        if (isFolderId(mediaId)) {
            throw SourceUnavailableException("folder permission revoked (mediaId bit62): ${failure.javaClass.simpleName}", failure)
        } else {
            throw failure
        }
    }
}
