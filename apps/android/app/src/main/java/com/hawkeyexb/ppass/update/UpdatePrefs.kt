// 更新检查节流（lastCheckAt 6h 节流，兼容国产 ROM 常驻）、版本升级回执（lastSeenVersion 清理旧产物）与待办恢复（pending）。
package com.hawkeyexb.ppass.update

import com.hawkeyexb.ppass.io.atomicReplace
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/** 自动检查的最小间隔：6 小时。手动「检查更新」不受此门限制（用户的意思表示）。 */
internal const val AUTO_CHECK_INTERVAL_MS = 6L * 60 * 60 * 1000

/**
 * ON_RESUME 自动检查节流（纯函数，JVM 可测）：
 * 从没查过必查；距上次满 [AUTO_CHECK_INTERVAL_MS] 才查；时钟回拨（now < last）
 * 不查——差值为负，天然落在门槛内。
 */
fun shouldAutoCheck(lastCheckAt: Long, now: Long): Boolean =
    lastCheckAt <= 0L || now - lastCheckAt >= AUTO_CHECK_INTERVAL_MS

/** 用户已确认、正在（或等待）下载安装的那一个版本。 */
@Serializable
data class PendingUpdate(
    val version: String,
    val notes: String = "",
    val url: String,
    val sha256: String = "",
    val signature: String = "",
    /** 承载该更新线的 WorkRequest id（null 表示无关联请求，按孤儿处理）。 */
    val workId: String? = null,
)

/** 待办绑定的请求 id；缺失或读不出 = 没有能驱动这条线的请求。 */
internal fun PendingUpdate.workUuid(): java.util.UUID? =
    workId?.let { runCatching { java.util.UUID.fromString(it) }.getOrNull() }

@Serializable
private data class UpdatePrefsData(
    val lastCheckAt: Long = 0L,
    val lastSeenVersion: String? = null,
    val pending: PendingUpdate? = null,
)

class UpdatePrefs(private val dir: File) {
    private val file = File(dir, "update_prefs.json")
    private val json = Json { ignoreUnknownKeys = true }

    private fun load(): UpdatePrefsData =
        if (file.isFile) {
            runCatching { json.decodeFromString(UpdatePrefsData.serializer(), file.readText()) }
                .getOrDefault(UpdatePrefsData())
        } else {
            UpdatePrefsData()
        }

    private fun save(data: UpdatePrefsData) {
        dir.mkdirs()
        val tmp = File(dir, "update_prefs.json.tmp")
        tmp.writeText(json.encodeToString(UpdatePrefsData.serializer(), data))
        check(atomicReplace(tmp, file)) { "cannot persist update_prefs.json" }
    }

    fun lastCheckAt(): Long = load().lastCheckAt

    fun markChecked(now: Long) = save(load().copy(lastCheckAt = now))

    /** 上次启动看到的版本；null = 这版第一次跑（老用户升级上来也算——只记基线，不报"已更新"）。 */
    fun lastSeenVersion(): String? = load().lastSeenVersion

    fun markSeenVersion(version: String) = save(load().copy(lastSeenVersion = version))

    fun pendingUpdate(): PendingUpdate? = load().pending

    fun markPending(pending: PendingUpdate) = save(load().copy(pending = pending))

    fun clearPending() = save(load().copy(pending = null))
}
