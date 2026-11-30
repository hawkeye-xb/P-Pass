package com.hawkeyexb.ppass.backup

import android.content.Context
import com.hawkeyexb.ppass.io.atomicReplace
import java.io.File
import java.io.InputStream
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

@Serializable
data class HashCacheState(
    val entries: Map<String, String> = emptyMap(),
)

/** 全局哈希缓存文件路径（内容身份跨配对通用，断开配对不清）。 */
fun hashCacheFile(context: Context): File = File(context.filesDir, "hash-cache.json")

/** 构造缓存 key：API 30+ 用 GENERATION_MODIFIED，更早退回 DATE_MODIFIED + SIZE。 */
fun hashCacheKey(
    uri: String,
    generation: Long,
    dateModified: Long,
    bytes: Long,
    api30Plus: Boolean,
): String = if (api30Plus) "$uri|g$generation" else "$uri|m$dateModified|s$bytes"

/** 缓存优先计算内容哈希：命中直接返回，未命中才调用 [open] 重算并回写。 */
fun hashWithCache(cache: HashCache, key: String, open: () -> InputStream): String {
    cache.get(key)?.let { return it }
    return open().use { blake3Hex(it) }.also { cache.put(key, it) }
}

/** 清理 MediaStore 已删除条目的孤儿缓存；查询失败静默跳过，不影响备份。 */
internal fun pruneHashCache(context: Context) {
    try {
        val cache = HashCache(hashCacheFile(context))
        val valid = MediaScanner(context.contentResolver).allItemUris()
        cache.prune(valid)
    } catch (_: Throwable) {
    }
}

/** 哈希缓存：key → blake3 hex。 */
class HashCache(private val file: File) {
    private val json = Json { ignoreUnknownKeys = true }
    private var memory: MutableMap<String, String> = load()

    private fun load(): MutableMap<String, String> =
        if (file.isFile) {
            try {
                json.decodeFromString(HashCacheState.serializer(), file.readText())
                    .entries.toMutableMap()
            } catch (_: Exception) {
                mutableMapOf()
            }
        } else mutableMapOf()

    fun get(key: String): String? = memory[key]

    fun put(key: String, hash: String) {
        memory[key] = hash
    }

    /** 缓存条目数（供清理阈值判断）。 */
    fun size(): Int = memory.size

    /** 按内容 hash 反查 fileKey（uri 部分）；可能命中旧 key，调用方需按当前 key 重算确认。 */
    fun fileKeysOf(hashes: Set<String>): Set<String> =
        if (hashes.isEmpty()) emptySet()
        else memory.asSequence()
            .filter { it.value in hashes }
            .mapTo(mutableSetOf()) { it.key.substringBefore('|') }

    /** 通过 tmp+rename 落盘（通常在哈希阶段末调用一次以持久化命中）。 */
    fun flush() {
        file.parentFile?.mkdirs()
        val tmp = File(file.parentFile, "${file.name}.tmp")
        tmp.writeText(json.encodeToString(HashCacheState.serializer(), HashCacheState(memory)))
        check(atomicReplace(tmp, file)) { "cannot persist hash cache" }
    }

    /** 仅保留 uri 前缀位于 [validUris] 内的条目；集合未变化时不写盘。 */
    fun prune(validUris: Set<String>) {
        val kept = memory.filterKeys { it.substringBefore('|') in validUris }.toMutableMap()
        if (kept.size != memory.size) {
            memory = kept
            flush()
        }
    }
}
