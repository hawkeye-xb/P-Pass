package com.hawkeyexb.ppass.backup

/**
 * 查询文件已知 hash（不打开文件流）：先查 per-remote 的确认记录，再兜底全局哈希缓存（含修改信号，文件改动必 miss）。
 */
internal fun knownHashOfFile(
    state: ConfirmedState,
    cache: HashCache?,
    fileKey: String,
    cacheKey: String,
): String? = state.files[fileKey]?.hash ?: cache?.get(cacheKey)

/**
 * 从已选相册的水位以下行中筛出需补传的条目：跳过已在本轮列表或已确认的条目，
 * 对未知 hash 或未确认条目才进候选（不依赖全量重哈希）。
 */
internal fun <T> planScopeBackfill(
    below: List<T>,
    already: List<T>,
    keyOf: (T) -> String,
    knownHashOf: (T) -> String?,
    isConfirmed: (String) -> Boolean,
): List<T> {
    if (below.isEmpty()) return emptyList()
    val seen = already.mapTo(mutableSetOf(), keyOf)
    return below.filter { item ->
        if (!seen.add(keyOf(item))) return@filter false
        val known = knownHashOf(item) ?: return@filter true
        !isConfirmed(known)
    }
}
