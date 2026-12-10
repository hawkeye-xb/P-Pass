package com.hawkeyexb.ppass.backup

import com.hawkeyexb.ppass.io.atomicReplace
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

@Serializable
data class SavedGalleryEntry(
    val mediaStoreUri: String,
    val bytes: Long,
    val savedAtEpochMs: Long = 0L,
) {
    val uri: String get() = mediaStoreUri
}

@Serializable
private data class SavedToGalleryData(
    val entries: Map<String, SavedGalleryEntry> = emptyMap(),
)

/**
 * 轻量存回系统相册映射账本（`filesDir/saved_to_gallery.json`）：
 * - 存储 `hash -> (mediaStoreUri, bytes, savedAtEpochMs)`；
 * - 属于本机加速状态（不跨端同步），随 [DisconnectStateManifest] 断开配对即清；
 * - 读时结合 MediaStore 行验活，发现系统相册已删/进回收站/被编辑即静默自愈剔除。
 */
class SavedToGalleryStore(private val dir: File) {
    private val file = File(dir, FILE_NAME)
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    private val lock = Any()
    private var cache: MutableMap<String, SavedGalleryEntry>? = null

    fun entry(hash: String): SavedGalleryEntry? = synchronized(lock) {
        val key = normalizeHash(hash) ?: return null
        ensureLoadedLocked()[key]
    }

    fun get(hash: String): SavedGalleryEntry? = entry(hash)

    fun allEntries(): Map<String, SavedGalleryEntry> = synchronized(lock) {
        ensureLoadedLocked().toMap()
    }

    fun snapshot(): Map<String, SavedGalleryEntry> = allEntries()

    fun savedHashes(): Set<String> = synchronized(lock) {
        ensureLoadedLocked().keys.toSet()
    }

    fun put(
        hash: String,
        mediaStoreUri: String,
        bytes: Long,
        savedAtEpochMs: Long = System.currentTimeMillis(),
    ) = synchronized(lock) {
        val key = normalizeHash(hash) ?: return
        if (mediaStoreUri.isBlank()) return
        val map = ensureLoadedLocked()
        val next = SavedGalleryEntry(
            mediaStoreUri = mediaStoreUri,
            bytes = bytes,
            savedAtEpochMs = savedAtEpochMs,
        )
        val existing = map[key]
        if (existing != null && existing.mediaStoreUri == next.mediaStoreUri && existing.bytes == next.bytes && existing.savedAtEpochMs == next.savedAtEpochMs) {
            return
        }
        val updated = HashMap(map)
        updated[key] = next
        persistLocked(updated)
        cache = updated
    }

    fun remove(hash: String): Boolean = synchronized(lock) {
        val key = normalizeHash(hash) ?: return false
        val map = ensureLoadedLocked()
        if (!map.containsKey(key)) return false
        val updated = HashMap(map)
        updated.remove(key)
        persistLocked(updated)
        cache = updated
        true
    }

    fun remove(hashes: Collection<String>): Int = synchronized(lock) {
        if (hashes.isEmpty()) return 0
        val map = ensureLoadedLocked()
        val updated = HashMap(map)
        var removed = 0
        for (h in hashes) {
            val key = normalizeHash(h) ?: continue
            if (updated.remove(key) != null) removed++
        }
        if (removed > 0) {
            persistLocked(updated)
            cache = updated
        }
        removed
    }

    fun removeAll(hashes: Collection<String>): Int = remove(hashes)

    fun clear() = synchronized(lock) {
        cache = HashMap()
        runCatching { file.delete() }
        runCatching { File(dir, "$FILE_NAME.tmp").delete() }
    }

    fun reload() = synchronized(lock) {
        cache = null
        ensureLoadedLocked()
    }

    private fun normalizeHash(hash: String): String? =
        hash.trim().lowercase().takeIf { it.isNotEmpty() }

    private fun ensureLoadedLocked(): MutableMap<String, SavedGalleryEntry> {
        cache?.let { return it }
        val loaded = if (file.isFile) {
            runCatching {
                json.decodeFromString(SavedToGalleryData.serializer(), file.readText())
                    .entries
                    .entries
                    .mapNotNull { (k, v) -> normalizeHash(k)?.let { it to v } }
                    .toMap(HashMap())
            }.getOrElse { HashMap() }
        } else {
            HashMap()
        }
        cache = loaded
        return loaded
    }

    private fun persistLocked(map: Map<String, SavedGalleryEntry>) {
        dir.mkdirs()
        val tmp = File(dir, "$FILE_NAME.tmp")
        try {
            tmp.writeText(json.encodeToString(SavedToGalleryData.serializer(), SavedToGalleryData(map)))
            check(atomicReplace(tmp, file)) { "cannot persist $FILE_NAME" }
        } catch (t: Throwable) {
            if (tmp.isFile) runCatching { tmp.delete() }
            throw t
        }
    }

    companion object {
        const val FILE_NAME = "saved_to_gallery.json"
    }
}
