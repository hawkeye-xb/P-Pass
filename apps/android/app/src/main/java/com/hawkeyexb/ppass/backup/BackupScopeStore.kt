package com.hawkeyexb.ppass.backup

import android.content.Context
import android.content.SharedPreferences
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.transport.PairingStore

/** 备份范围读取结果，区分从未保存、已保存与解析失败。 */
sealed interface ScopeRead {
    data object NeverSaved : ScopeRead

    data class Saved(val ids: Set<Long>) : ScopeRead

    data class Unreadable(val cause: Throwable) : ScopeRead
}

/** 按桌面隔离的备份范围存储（未配对时回落到全局旧文件名）。 */
class BackupScopeStore(context: Context, daemonNodeId: String? = null) {
    private val appContext = context.applicationContext
    private val nodeId: String? =
        daemonNodeId ?: PairingStore(appContext.filesDir).load()?.daemonNodeId

    private val prefs: SharedPreferences by lazy {
        val id = nodeId
        if (!id.isNullOrBlank()) adoptLegacyScopeOnce(appContext, id)
        appContext.getSharedPreferences(scopePrefsName(id), Context.MODE_PRIVATE)
    }

    /** 选中的相册 id；null 表示从未保存或读取失败（引擎按空范围处理，需区分两者时读 [readScope]）。 */
    fun selectedBucketIds(): Set<Long>? = when (val read = readScope()) {
        ScopeRead.NeverSaved -> null
        is ScopeRead.Saved -> read.ids
        is ScopeRead.Unreadable -> {
            PLog.w(TAG, "backup-scope: unreadable, treating as no album selected", read.cause)
            null
        }
    }

    fun readScope(): ScopeRead = try {
        parseScope(prefs.getString(KEY_BUCKETS, null))
    } catch (e: Exception) {
        ScopeRead.Unreadable(e)
    }

    fun knownBucketIds(): Set<Long>? {
        val raw = prefs.getString(KEY_KNOWN, null) ?: return null
        return raw.split(",").mapNotNull { it.toLongOrNull() }.toSet()
    }

    /** 范围起始时间（epoch 秒）；缺失或解析失败返回 null（按「全部」处理，不悄悄缩窄范围）。 */
    fun sinceSec(): Long? = runCatching { prefs.getString(KEY_SINCE, null)?.toLongOrNull() }.getOrNull()

    fun scope(): BackupScope? = selectedBucketIds()?.let { BackupScope(it, sinceSec()) }

    fun saveScope(selected: Set<Long>, allCurrent: Set<Long>, sinceSec: Long?) {
        // 用 commit 同步校验写盘结果，避免 apply 静默吞掉存储失败。
        val edit = prefs.edit()
            .putString(KEY_BUCKETS, selected.sorted().joinToString(","))
            .putString(KEY_KNOWN, allCurrent.sorted().joinToString(","))
        if (sinceSec == null) edit.remove(KEY_SINCE) else edit.putString(KEY_SINCE, sinceSec.toString())
        check(edit.commit()) { "cannot persist backup scope" }
        PLog.i(TAG, "backup-scope: saved ${selected.size} albums since=${sinceSec ?: "all"}")
    }

    companion object {
        internal const val LEGACY_PREFS = "backup_scope"
        private const val KEY_BUCKETS = "bucket_ids"
        private const val KEY_KNOWN = "known_bucket_ids"
        private const val KEY_SINCE = "since_sec"
        private const val TAG = "PPassScope"

        /** 空串代表已保存空集；任意片段非数字均返回 Unreadable，避免静默丢弃导致范围缩窄。 */
        internal fun parseScope(raw: String?): ScopeRead {
            if (raw == null) return ScopeRead.NeverSaved
            if (raw.isEmpty()) return ScopeRead.Saved(emptySet())
            val ids = raw.split(",").map { token ->
                token.toLongOrNull() ?: return ScopeRead.Unreadable(IllegalStateException("bad album id in saved scope: '$token'"))
            }
            return ScopeRead.Saved(ids.toSet())
        }

        internal const val KEY_ADOPTED_BY = "adopted_by"

        internal fun scopePrefsName(nodeId: String?): String =
            if (nodeId.isNullOrBlank()) LEGACY_PREFS else "$LEGACY_PREFS-$nodeId"

        internal enum class Adoption {
            ALREADY_CLAIMED,
            COPY_THEN_STAMP,
            STAMP_ONLY,
        }

        internal fun decideAdoption(alreadyAdoptedBy: String?, legacyBuckets: String?): Adoption =
            when {
                !alreadyAdoptedBy.isNullOrBlank() -> Adoption.ALREADY_CLAIMED
                legacyBuckets.isNullOrBlank() -> Adoption.STAMP_ONLY
                else -> Adoption.COPY_THEN_STAMP
            }

        /** 将旧全局范围一次性复制认领给首台桌面并盖章，防止后续新桌面重复继承。 */
        private fun adoptLegacyScopeOnce(context: Context, nodeId: String) {
            val legacy = context.getSharedPreferences(LEGACY_PREFS, Context.MODE_PRIVATE)
            val buckets = legacy.getString("bucket_ids", null)
            when (decideAdoption(legacy.getString(KEY_ADOPTED_BY, null), buckets)) {
                Adoption.ALREADY_CLAIMED -> return
                Adoption.STAMP_ONLY -> Unit
                Adoption.COPY_THEN_STAMP ->
                    context.getSharedPreferences(scopePrefsName(nodeId), Context.MODE_PRIVATE)
                        .edit()
                        .putString("bucket_ids", buckets)
                        .putString("known_bucket_ids", legacy.getString("known_bucket_ids", null))
                        .apply()
            }
            legacy.edit().putString(KEY_ADOPTED_BY, nodeId).apply()
        }
    }
}
