package com.hawkeyexb.ppass.backup

import com.hawkeyexb.ppass.io.atomicReplace
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/** 用户按下「暂停」的时刻（unix ms；0 表示无待续传暂停）。 */
@Serializable
data class PauseState(val pausedAt: Long = 0L)

/** 落盘用户暂停时刻；放在 per-remote 目录以随断开配对清理，重启后仍可恢复暂停态。 */
class PausePrefs(private val dir: File) {
    private val file = File(dir, "pause_state.json")
    private val json = Json { ignoreUnknownKeys = true }

    /** 读盘失败或文件不存在一律返回 0，防止单个偏好文件异常崩溃。 */
    fun pausedAt(): Long =
        if (file.isFile) {
            runCatching {
                json.decodeFromString(PauseState.serializer(), file.readText()).pausedAt
            }.getOrDefault(0L)
        } else 0L

    fun setPausedAt(ts: Long) {
        dir.mkdirs()
        val tmp = File(dir, "pause_state.json.tmp")
        tmp.writeText(json.encodeToString(PauseState.serializer(), PauseState(ts)))
        check(atomicReplace(tmp, file)) { "cannot persist pause_state.json" }
    }
}

/** 一轮备份开跑的时刻（unix ms；0 表示从未运行）。 */
@Serializable
data class RunStartState(val startedAt: Long = 0L)

/** 落盘最近一轮备份开跑时刻：WorkManager `Result.retry()` 不带 `outputData`，需按开跑时刻而非完成时刻覆盖暂停。 */
class RunStartPrefs(private val dir: File) {
    private val file = File(dir, "run_start.json")
    private val json = Json { ignoreUnknownKeys = true }

    /** 读盘失败或文件不存在一律返回 0，防止单个偏好文件异常崩溃。 */
    fun startedAt(): Long =
        if (file.isFile) {
            runCatching {
                json.decodeFromString(RunStartState.serializer(), file.readText()).startedAt
            }.getOrDefault(0L)
        } else 0L

    fun setStartedAt(ts: Long) {
        dir.mkdirs()
        val tmp = File(dir, "run_start.json.tmp")
        tmp.writeText(json.encodeToString(RunStartState.serializer(), RunStartState(ts)))
        check(atomicReplace(tmp, file)) { "cannot persist run_start.json" }
    }
}

/**
 * 判断是否处于用户暂停态：无运行中任务、已记录暂停时刻、且其后无更新的开跑或完成记录
 * （[newestFinishedAt] 与 [lastStartedAt] 均应排除空转轮）。
 */
internal fun pausedAfterOf(
    pausedAt: Long,
    newestFinishedAt: Long,
    anyRunning: Boolean,
    lastStartedAt: Long = 0L,
): Boolean = !anyRunning && pausedAt > 0L &&
    newestFinishedAt < pausedAt && lastStartedAt < pausedAt
