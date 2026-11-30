// 自动备份策略存储（是否允许后台自动唤醒），与 Flow 暂停标志相互独立。
// 以 filesDir JSON（tmp+rename）落盘，损坏回退关闭。
package com.hawkeyexb.ppass.backup

import com.hawkeyexb.ppass.io.atomicReplace
import java.io.File
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

@Serializable
data class AutoBackupPrefsData(
    /** Actual producer state. It may be false while the user still wants it on. */
    val autoEnabled: Boolean = false,
    /** Explicit user intent; old files fall back to their former active value. */
    val userRequested: Boolean? = null,
)

/** Policy store for automatic producer wakes. Distinct from Flow's round gate. */
class AutoBackupPrefs(private val dir: File) {
    private val file = File(dir, "auto_backup_prefs.json")
    private val json = Json { ignoreUnknownKeys = true }

    fun enabled(): Boolean = load().autoEnabled

    fun requested(): Boolean = load().userRequested ?: load().autoEnabled

    fun setEnabled(enabled: Boolean) = synchronized(LOCK) {
        save(load().copy(autoEnabled = enabled))
    }

    fun setRequested(requested: Boolean) = synchronized(LOCK) {
        save(load().copy(userRequested = requested))
    }

    /** 意图与生产者单次落盘，避免两次写入中途失败造成状态撕裂。 */
    fun set(requested: Boolean, enabled: Boolean) = synchronized(LOCK) {
        save(AutoBackupPrefsData(autoEnabled = enabled, userRequested = requested))
    }

    companion object {
        /** 进程启动线程与主线程均可写入，同一 `.tmp` 路径须串行防并发 rename 踩踏。 */
        private val LOCK = Any()

        private val _revision = MutableStateFlow(0L)

        /** 每次落盘递增，供 UI 观察并重读（防止后台线程变更生产者状态后 UI 未同步）。 */
        val revision: StateFlow<Long> = _revision.asStateFlow()
    }

    private fun save(data: AutoBackupPrefsData) {
        dir.mkdirs()
        val tmp = File(dir, "auto_backup_prefs.json.tmp")
        tmp.writeText(json.encodeToString(AutoBackupPrefsData.serializer(), data))
        check(atomicReplace(tmp, file)) { "cannot persist auto_backup_prefs.json" }
        _revision.value = _revision.value + 1
    }

    private fun load(): AutoBackupPrefsData =
        if (file.isFile) {
            runCatching {
                val fields = json.parseToJsonElement(file.readText()).jsonObject
                val enabled = fields["autoEnabled"]?.jsonPrimitive?.booleanOrNull
                    ?: fields["paused"]?.jsonPrimitive?.booleanOrNull?.not()
                    ?: false
                val requested = fields["userRequested"]?.jsonPrimitive?.booleanOrNull
                AutoBackupPrefsData(autoEnabled = enabled, userRequested = requested)
            }.getOrDefault(AutoBackupPrefsData())
        } else {
            AutoBackupPrefsData()
        }
}
