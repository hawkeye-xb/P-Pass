package com.hawkeyexb.ppass.backup

/** 返回「已确认且库中缺失」的 hash；显式与 [confirmed] 求交集以防未确认/失败项误报。 */
internal fun lostFromLibrary(confirmed: Set<String>, missing: Collection<String>): Set<String> =
    missing.filterTo(mutableSetOf()) { it in confirmed }

/**
 * 校准内核：必须先算 `lost` 并回调 [onLost]，再调 `removeMissing`（反序则交集恒空）。
 * 异常时保留缓存并返回 false，避免不可达时清空已备份计数。
 */
internal suspend fun calibrateConfirmed(
    store: ConfirmedStore,
    existCheck: suspend (Set<String>) -> Set<String>,
    onLost: (Set<String>) -> Unit,
): Boolean {
    val cached = store.load().confirmed
    if (cached.isEmpty()) return false
    return try {
        val missing = existCheck(cached)
        val lost = lostFromLibrary(cached, missing)
        if (lost.isNotEmpty()) onLost(lost)
        if (missing.isNotEmpty()) store.removeMissing(missing)
        true
    } catch (_: Throwable) {
        false
    }
}
