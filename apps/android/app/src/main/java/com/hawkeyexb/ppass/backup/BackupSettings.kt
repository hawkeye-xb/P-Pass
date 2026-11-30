// 自动备份约束设置（「仅 Wi‑Fi」开关），变更时重建 WorkManager 周期任务；tmp+rename 落盘，损坏回退默认。
package com.hawkeyexb.ppass.backup

import com.hawkeyexb.ppass.io.atomicReplace
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/** 设置快照（产品默认仅 Wi‑Fi；`ignoreUnknownKeys` 兼容旧版遗留 `chargeOnly` 字段）。 */
@Serializable
data class BackupSettingsState(
    val wifiOnly: Boolean = true,
)

class BackupSettings(private val dir: File) {
    private val file = File(dir, "backup-settings.json")
    private val json = Json { ignoreUnknownKeys = true }

    fun load(): BackupSettingsState =
        if (file.isFile) {
            try {
                json.decodeFromString(BackupSettingsState.serializer(), file.readText())
            } catch (_: Exception) {
                BackupSettingsState() // 损坏则回默认（不崩）
            }
        } else BackupSettingsState()

    /** 幂等保存：tmp + rename 崩溃安全。 */
    fun save(wifiOnly: Boolean) {
        dir.mkdirs()
        val tmp = File(dir, "backup-settings.json.tmp")
        tmp.writeText(
            json.encodeToString(
                BackupSettingsState.serializer(),
                BackupSettingsState(wifiOnly = wifiOnly),
            )
        )
        check(atomicReplace(tmp, file)) { "cannot persist backup settings" }
    }
}
