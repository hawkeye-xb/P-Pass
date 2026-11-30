package com.hawkeyexb.ppass.backup

import com.hawkeyexb.ppass.io.atomicReplace
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/** 重传告知的落盘状态（使用 hash 并集以保证并发校准幂等）。 */
@Serializable
data class ReuploadNoticeState(
    /** 已确认但桌面库缺失的 hash 并集（UI 张数直接由其导出，不重复累加）。 */
    val lost: Set<String> = emptySet(),
    /** 最近一次登记缺失的时刻（unix ms；0 表示无记录）。 */
    val detectedAt: Long = 0L,
)

/** App 内重传告知条数（判据仅依赖落盘状态，与系统通知是否送达无关）。 */
internal fun reuploadNoticeCountOf(state: ReuploadNoticeState): Int = state.lost.size

/** 重传告知落盘（存于 per-remote 目录以随断开配对清理，与 [BackupHealthPrefs] 隔离）。 */
class ReuploadNoticePrefs(private val dir: File) {
    private val file = File(dir, "reupload_notice.json")
    private val json = Json { ignoreUnknownKeys = true }

    fun load(): ReuploadNoticeState =
        if (file.isFile) {
            runCatching {
                json.decodeFromString(ReuploadNoticeState.serializer(), file.readText())
            }.getOrDefault(ReuploadNoticeState())
        } else ReuploadNoticeState()

    /** 登记会被重传的 hash；仅在从无到有跃变时返回 true（避免重复发通知）。 */
    fun record(lost: Set<String>, now: Long): Boolean {
        if (lost.isEmpty()) return false
        val before = load()
        save(ReuploadNoticeState(lost = before.lost + lost, detectedAt = now))
        return before.lost.isEmpty()
    }

    /** 标记用户已确认告知（新一批缺失出现后会重新显示）。 */
    fun acknowledge() {
        save(ReuploadNoticeState(lost = emptySet(), detectedAt = load().detectedAt))
    }

    private fun save(state: ReuploadNoticeState) {
        dir.mkdirs()
        val tmp = File(dir, "reupload_notice.json.tmp")
        tmp.writeText(json.encodeToString(ReuploadNoticeState.serializer(), state))
        check(atomicReplace(tmp, file)) { "cannot persist reupload_notice.json" }
    }
}

/**
 * 先落盘再发通知且吞掉通知异常：保证通知失败时 App 内状态仍在，且不阻断后续
 * `removeMissing`（否则同一批 hash 下轮会重复触发通知）。落盘失败则正常上抛。
 */
internal fun noteReuploadNotice(
    prefs: ReuploadNoticePrefs,
    lost: Set<String>,
    now: Long,
    notify: () -> Unit,
) {
    if (lost.isEmpty()) return
    val fresh = prefs.record(lost, now)
    if (fresh) runCatching { notify() }
}
