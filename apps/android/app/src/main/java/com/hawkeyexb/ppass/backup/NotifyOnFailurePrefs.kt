// 设置页「需要处理时通知我」本地开关（闸控确定事件通知，与系统通知权限正交）；
// 默认关，首次启动对已有用户（含旧版无字段 `{}` 视为开）显式落盘，新用户落盘 false。
package com.hawkeyexb.ppass.backup

import com.hawkeyexb.ppass.io.atomicReplace
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

@Serializable
data class NotifyOnFailurePrefsData(
    /** 磁盘上缺字段（0.10.2 默认值开、不落盘）读成 null，由 [NotifyOnFailurePrefs] 解释成开。 */
    val enabled: Boolean? = null,
    /** 是否从设置开关发起过系统通知权限申请（用于区分需跳系统设置页的情况）。 */
    val systemAsked: Boolean = false,
)

class NotifyOnFailurePrefs(private val dir: File) {
    private val file = File(dir, FILE_NAME)
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
    }

    fun enabled(): Boolean = load().enabled == true

    fun systemAsked(): Boolean = load().systemAsked

    fun setEnabled(enabled: Boolean) = save(load().copy(enabled = enabled))

    /** 发起系统申请之前调用。 */
    fun markSystemAsked() = save(load().copy(systemAsked = true))

    /**
     * 首次运行初始化开关值（幂等）：已有文件保留原值；文件不存在时老用户写 true，新装写 false 并立即落盘。
     */
    fun initIfAbsent(existingUser: Boolean) {
        if (file.isFile) return
        save(NotifyOnFailurePrefsData(enabled = existingUser))
    }

    private fun save(data: NotifyOnFailurePrefsData) {
        dir.mkdirs()
        val tmp = File(dir, "$FILE_NAME.tmp")
        tmp.writeText(json.encodeToString(NotifyOnFailurePrefsData.serializer(), data))
        check(atomicReplace(tmp, file)) { "cannot persist $FILE_NAME" }
    }

    private fun load(): NotifyOnFailurePrefsData =
        if (file.isFile) {
            runCatching {
                val data = json.decodeFromString(NotifyOnFailurePrefsData.serializer(), file.readText())
                // 缺字段 = 0.10.2 写的 `{}`：旧版默认开。resolve 后再回写，不会把它存成关。
                data.copy(enabled = data.enabled ?: true)
            }.getOrDefault(OFF)
        } else {
            OFF
        }

    companion object {
        const val FILE_NAME = "notify_on_failure_prefs.json"
        private val OFF = NotifyOnFailurePrefsData(enabled = false)
    }
}

/** 设置里打开「通知」开关时的纯决策：已授权直接开；可弹则请求系统权限；问过且被永久拒绝则跳系统设置。 */
enum class NotifyEnableAction { ENABLE, REQUEST, OPEN_SETTINGS }

fun notifyEnableAction(granted: Boolean, askedBefore: Boolean, systemWillShowRationale: Boolean): NotifyEnableAction = when {
    granted -> NotifyEnableAction.ENABLE
    !askedBefore || systemWillShowRationale -> NotifyEnableAction.REQUEST
    else -> NotifyEnableAction.OPEN_SETTINGS
}
