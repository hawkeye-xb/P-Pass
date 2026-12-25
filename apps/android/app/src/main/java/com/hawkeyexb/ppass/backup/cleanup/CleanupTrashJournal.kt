// #2478：手机安全释放空间持久单槽日志（SUBMITTED_UNKNOWN 预登记 → SYSTEM_CONFIRMED 归属确认 → 幂等落账清槽）。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.io.atomicReplace
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

@Serializable
internal enum class TrashJournalPhase {
    /** 已落盘预登记但尚未拿到确属本批专属 `regKey` 的系统确认与探针核实；崩溃重启一律清槽计 0。 */
    SUBMITTED_UNKNOWN,

    /** 已收到专属 `regKey` 的 `RESULT_OK` 并经不过滤 `IS_TRASHED` 探针核实；重启或新批前必须先幂等补账再清槽。 */
    SYSTEM_CONFIRMED,
}

@Serializable
internal data class TrashJournalItem(
    val mediaId: Long,
    val bucketId: Long,
    val uri: String,
    val contentHash: String,
    val companionHash: String? = null,
    val bytes: Long,
    val sourceVersion: String,
    val origin: CleanupOrigin,
    val mimeType: String = "image/*",
) {
    fun toCandidate(): CleanupCandidate = CleanupCandidate(
        mediaId = mediaId,
        bucketId = bucketId,
        uri = uri,
        contentHash = contentHash,
        bytes = bytes,
        sourceVersion = sourceVersion,
        protectAnchorMs = 0L,
        takenAtMs = 0L,
        isFavorite = false,
        origin = origin,
        mimeType = mimeType,
        companionHash = companionHash,
    )
}

internal fun CleanupCandidate.toJournalItem(): TrashJournalItem = TrashJournalItem(
    mediaId = mediaId,
    bucketId = bucketId,
    uri = uri,
    contentHash = contentHash,
    companionHash = companionHash,
    bytes = bytes,
    sourceVersion = sourceVersion,
    origin = origin,
    mimeType = mimeType,
)

@Serializable
internal data class TrashJournalEntry(
    val phase: TrashJournalPhase,
    val batchAttemptId: String,
    val regKey: String,
    val pairingId: String,
    val items: List<TrashJournalItem>,
    val updatedAtMs: Long,
)

/**
 * 持久单槽存储接口：所有写/翻态/清理都按 `batchAttemptId` 做 CAS 归属隔离，
 * 确保迟到的旧批次回调绝不可能清除或篡改新批次预登记记录。
 */
internal interface CleanupTrashJournalStore {
    fun load(): TrashJournalEntry?

    /**
     * 原子写入新预登记；若磁盘当前仍存在尚未补账清槽的 [TrashJournalPhase.SYSTEM_CONFIRMED]，
     * 必须拒绝覆盖并抛出 [IllegalStateException]。
     */
    fun write(entry: TrashJournalEntry)

    /** 仅当当前槽位精确属于 [batchAttemptId] 时翻为 [TrashJournalPhase.SYSTEM_CONFIRMED]。 */
    fun promoteToSystemConfirmed(
        batchAttemptId: String,
        confirmedItems: List<TrashJournalItem>,
        updatedAtMs: Long,
    ): TrashJournalEntry?

    /** 仅当当前槽位精确属于 [batchAttemptId] 时删除槽位；不匹配返回 false 且不触碰新槽位。 */
    fun clearIfMatches(batchAttemptId: String): Boolean
}

/** 生产文件持久单槽：tmp + `fd.sync()` + `atomicReplace`，崩溃不留半写文件。 */
internal class FileCleanupTrashJournalStore(
    private val dir: File,
) : CleanupTrashJournalStore {
    private val lock = Any()
    private val file = File(dir, FILE_NAME)
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
    }

    override fun load(): TrashJournalEntry? = synchronized(lock) {
        if (!file.isFile) return null
        runCatching {
            json.decodeFromString(TrashJournalEntry.serializer(), file.readText())
        }.getOrNull()
    }

    override fun write(entry: TrashJournalEntry) {
        synchronized(lock) {
            val existing = loadLocked()
            if (existing != null &&
                existing.phase == TrashJournalPhase.SYSTEM_CONFIRMED &&
                (entry.phase != TrashJournalPhase.SYSTEM_CONFIRMED || existing.batchAttemptId != entry.batchAttemptId)
            ) {
                throw IllegalStateException(
                    "refusing to overwrite pending SYSTEM_CONFIRMED journal (${existing.batchAttemptId}) with ${entry.phase} (${entry.batchAttemptId})",
                )
            }
            writeLocked(entry)
        }
    }

    override fun promoteToSystemConfirmed(
        batchAttemptId: String,
        confirmedItems: List<TrashJournalItem>,
        updatedAtMs: Long,
    ): TrashJournalEntry? = synchronized(lock) {
        val current = loadLocked() ?: return null
        if (current.batchAttemptId != batchAttemptId) return null
        val updated = current.copy(
            phase = TrashJournalPhase.SYSTEM_CONFIRMED,
            items = confirmedItems,
            updatedAtMs = updatedAtMs,
        )
        writeLocked(updated)
        updated
    }

    override fun clearIfMatches(batchAttemptId: String): Boolean = synchronized(lock) {
        val current = loadLocked() ?: return false
        if (current.batchAttemptId != batchAttemptId) return false
        if (file.exists() && !file.delete()) {
            throw IOException("failed to delete $FILE_NAME for batch $batchAttemptId")
        }
        true
    }

    private fun loadLocked(): TrashJournalEntry? {
        if (!file.isFile) return null
        return runCatching {
            json.decodeFromString(TrashJournalEntry.serializer(), file.readText())
        }.getOrNull()
    }

    private fun writeLocked(entry: TrashJournalEntry) {
        dir.mkdirs()
        val tmp = File(dir, "$FILE_NAME.tmp")
        val bytes = json.encodeToString(TrashJournalEntry.serializer(), entry).toByteArray(Charsets.UTF_8)
        FileOutputStream(tmp).use { out ->
            out.write(bytes)
            out.flush()
            out.fd.sync()
        }
        if (!atomicReplace(tmp, file)) {
            tmp.delete()
            throw IOException("cannot atomically replace $FILE_NAME")
        }
    }

    companion object {
        const val FILE_NAME = "cleanup-trash-journal.json"
    }
}

/** 纯内存实现，供 JVM 行为单测精确控制持久化时序与故障注入。 */
internal class InMemoryCleanupTrashJournalStore(
    initial: TrashJournalEntry? = null,
    private val onBeforeWrite: (TrashJournalEntry) -> Unit = {},
) : CleanupTrashJournalStore {
    private val lock = Any()
    private var slot: TrashJournalEntry? = initial
    val writeHistory: MutableList<TrashJournalEntry> = mutableListOf()

    override fun load(): TrashJournalEntry? = synchronized(lock) { slot }

    override fun write(entry: TrashJournalEntry) {
        synchronized(lock) {
            val existing = slot
            if (existing != null &&
                existing.phase == TrashJournalPhase.SYSTEM_CONFIRMED &&
                (entry.phase != TrashJournalPhase.SYSTEM_CONFIRMED || existing.batchAttemptId != entry.batchAttemptId)
            ) {
                throw IllegalStateException(
                    "refusing to overwrite pending SYSTEM_CONFIRMED journal (${existing.batchAttemptId}) with ${entry.phase} (${entry.batchAttemptId})",
                )
            }
        }
        onBeforeWrite(entry)
        synchronized(lock) {
            val existing = slot
            if (existing != null &&
                existing.phase == TrashJournalPhase.SYSTEM_CONFIRMED &&
                (entry.phase != TrashJournalPhase.SYSTEM_CONFIRMED || existing.batchAttemptId != entry.batchAttemptId)
            ) {
                throw IllegalStateException(
                    "refusing to overwrite pending SYSTEM_CONFIRMED journal (${existing.batchAttemptId}) with ${entry.phase} (${entry.batchAttemptId})",
                )
            }
            slot = entry
            writeHistory += entry
        }
    }

    override fun promoteToSystemConfirmed(
        batchAttemptId: String,
        confirmedItems: List<TrashJournalItem>,
        updatedAtMs: Long,
    ): TrashJournalEntry? {
        val updated = synchronized(lock) {
            val current = slot ?: return null
            if (current.batchAttemptId != batchAttemptId) return null
            current.copy(
                phase = TrashJournalPhase.SYSTEM_CONFIRMED,
                items = confirmedItems,
                updatedAtMs = updatedAtMs,
            )
        }
        onBeforeWrite(updated)
        synchronized(lock) {
            val current = slot ?: return null
            if (current.batchAttemptId != batchAttemptId) return null
            slot = updated
            writeHistory += updated
            return updated
        }
    }

    override fun clearIfMatches(batchAttemptId: String): Boolean = synchronized(lock) {
        val current = slot ?: return false
        if (current.batchAttemptId != batchAttemptId) return false
        slot = null
        true
    }
}
