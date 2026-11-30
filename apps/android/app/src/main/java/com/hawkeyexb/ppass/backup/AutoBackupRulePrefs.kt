// 「自动备份」规则开关（区别于 [AutoBackupPrefs] 后台唤醒开关）；未存值时按当前权限与范围状态初始化一次并落盘。
package com.hawkeyexb.ppass.backup

import android.content.Context
import com.hawkeyexb.ppass.io.atomicReplace
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

@Serializable
private data class AutoBackupRuleData(val enabled: Boolean = false)

class AutoBackupRulePrefs(private val dir: File, private val initial: () -> Boolean = { false }) {
    private val file = File(dir, FILE_NAME)
    private val json = Json { ignoreUnknownKeys = true }

    fun enabled(): Boolean = synchronized(LOCK) {
        if (file.isFile) {
            runCatching { json.decodeFromString(AutoBackupRuleData.serializer(), file.readText()).enabled }.getOrDefault(false)
        } else {
            initial().also { save(it) }
        }
    }

    fun set(enabled: Boolean) = synchronized(LOCK) { save(enabled) }

    private fun save(enabled: Boolean) {
        dir.mkdirs()
        val tmp = File(dir, "$FILE_NAME.tmp")
        tmp.writeText(json.encodeToString(AutoBackupRuleData.serializer(), AutoBackupRuleData(enabled)))
        check(atomicReplace(tmp, file)) { "cannot persist $FILE_NAME" }
    }

    companion object {
        const val FILE_NAME = "auto_backup_rule.json"
        private val LOCK = Any()
    }
}

/** 没存过值时的初值：全部照片权限 + 已选过备份范围。 */
fun autoBackupRulePrefs(context: Context): AutoBackupRulePrefs {
    val app = context.applicationContext
    return AutoBackupRulePrefs(
        app.filesDir,
        initial = { currentMediaAccess(app) == MediaAccess.FULL && BackupScopeStore(app).selectedBucketIds() != null },
    )
}
