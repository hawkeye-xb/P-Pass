// LEGACY BATCH STATE — frozen by REBUILD-00; Flow reconciliation never reuses this queue.
package com.hawkeyexb.ppass.backup

import com.hawkeyexb.ppass.io.atomicReplace
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * 从缺失 hash 反查本地 MediaStore fileKey；必须在 [ConfirmedStore.removeMissing] 之前调用，
 * 并同时回查 [HashCache] 以覆盖没有文件级确认记录的存量条目。
 */
internal fun reuploadTargetsOf(
    state: ConfirmedState,
    lost: Set<String>,
    hashCache: HashCache? = null,
): Set<String> =
    state.files.filterValues { it.hash in lost }.keys.toSet() +
        (hashCache?.fileKeysOf(lost) ?: emptySet())

/** 校准路径共用的补偿登记入口；返回实际登记的 fileKey。 */
internal fun enqueueReuploads(
    state: ConfirmedState,
    queue: ReuploadQueue,
    lost: Set<String>,
    hashCache: HashCache? = null,
): Set<String> {
    val targets = reuploadTargetsOf(state, lost, hashCache)
    if (targets.isNotEmpty()) queue.add(targets)
    return targets
}

/** 待定向补偿的 fileKey 队列状态（与 [ConfirmedState.files] 同 key）。 */
@Serializable
internal data class ReuploadState(val keys: Set<String> = emptySet())

/** 待定向补偿的 fileKey 队列，存于 per-remote 目录（断开配对时随目录清理）。 */
internal class ReuploadQueue(private val dir: File) {
    private val file = File(dir, "reupload-queue.json")
    private val json = Json { ignoreUnknownKeys = true }

    fun load(): Set<String> =
        if (file.isFile) {
            runCatching {
                json.decodeFromString(ReuploadState.serializer(), file.readText()).keys
            }.getOrDefault(emptySet())
        } else emptySet()

    /** 幂等加入待补偿的 fileKey。 */
    fun add(keys: Set<String>) {
        if (keys.isEmpty()) return
        persist(load() + keys)
    }

    /** 丢弃已完成、源失效或不在范围内的队列条目。 */
    fun remove(keys: Set<String>) {
        if (keys.isEmpty()) return
        val cur = load()
        val next = cur - keys
        if (next.size != cur.size) persist(next)
    }

    private fun persist(keys: Set<String>) {
        dir.mkdirs()
        val tmp = File(dir, "reupload-queue.json.tmp")
        tmp.writeText(json.encodeToString(ReuploadState.serializer(), ReuploadState(keys)))
        check(atomicReplace(tmp, file)) { "cannot persist reupload queue" }
    }
}

/** 本轮定向补偿的待传条目与须从队列丢弃的失效 key。 */
internal data class ReuploadPlan<T>(val items: List<T>, val drop: Set<String>)

/** 合并增量扫描与定向补偿条目（去重以保证候选列表 1:1 对齐），并标出已删/越界待丢弃的 key。 */
internal fun <T> planReuploads(
    pending: Set<String>,
    found: List<T>,
    scanned: List<T>,
    keyOf: (T) -> String,
    inScope: (T) -> Boolean,
): ReuploadPlan<T> {
    if (pending.isEmpty()) return ReuploadPlan(scanned, emptySet())
    val scannedKeys = scanned.mapTo(mutableSetOf()) { keyOf(it) }
    val usable = found.filter { inScope(it) }
    val extra = usable.filterNot { keyOf(it) in scannedKeys }
    val drop = pending - usable.mapTo(mutableSetOf()) { keyOf(it) }
    return ReuploadPlan(scanned + extra, drop)
}

/** 按 collection 前缀从 fileKey 解析纯数字 MediaStore `_ID`，防止跨集合或格式漂移误查。 */
internal fun mediaIdsOf(keys: Set<String>, collectionPrefix: String): Set<Long> {
    val prefix = "$collectionPrefix/"
    return keys.mapNotNullTo(mutableSetOf()) { key ->
        if (!key.startsWith(prefix)) return@mapNotNullTo null
        key.removePrefix(prefix).takeIf { it.isNotEmpty() && it.all(Char::isDigit) }?.toLongOrNull()
    }
}
