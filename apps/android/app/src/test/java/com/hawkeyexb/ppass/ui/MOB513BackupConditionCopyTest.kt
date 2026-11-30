// 自动备份条件文案与 TriggerPolicy.constraintsFor 一致性测试：
// 默认含 Wi-Fi 与电量描述，不含「插电」要求；关闭「仅 Wi-Fi」时空闲提示不得承诺 Wi-Fi。
package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.BackupConstraintsSpec
import com.hawkeyexb.ppass.backup.BackupSettingsState
import com.hawkeyexb.ppass.backup.BackupTier
import com.hawkeyexb.ppass.backup.BackgroundBackupState
import com.hawkeyexb.ppass.backup.constraintsFor
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MOB513BackupConditionCopyTest {
    /** 描述后台自动备份默认条件的文案（HomeScreen 空闲行）。 */
    private val conditionKeys = listOf("idle_auto_hint")

    private val res = File("src/main/res")
    private val zh = File(res, "values-zh/strings.xml").readText()
    private val en = File(res, "values/strings.xml").readText()

    private fun line(xml: String, key: String) =
        xml.lines().single { it.contains("name=\"$key\"") }.substringAfter(">").substringBefore("</string>")

    private val chargingWords = listOf("插电", "充电", "电源", "charg", "power", "plug")

    @Test
    fun `the copy describes exactly the background constraints TriggerPolicy applies by default`() {
        val spec = constraintsFor(BackupTier.BACKGROUND, BackupSettingsState())
        // 前提：默认设置下后台档确实是「Wi-Fi + 电量不低」。前提变了，文案要跟着重写，这里先红。
        assertTrue("默认后台档要求 Wi-Fi", spec.requiresUnmetered)
        assertTrue("后台档要求电量不低", spec.requiresBatteryNotLow)

        for (key in conditionKeys) {
            val z = line(zh, key)
            val e = line(en, key)
            if (spec.requiresUnmetered) {
                assertTrue("zh $key 要说 Wi-Fi：$z", z.contains("Wi-Fi"))
                assertTrue("en $key 要说 Wi-Fi：$e", e.contains("Wi-Fi"))
            }
            if (spec.requiresBatteryNotLow) {
                assertTrue("zh $key 要说电量不低：$z", z.contains("电量不低"))
                assertTrue("en $key 要说电量：$e", e.contains("battery", ignoreCase = true))
            }
            for (w in chargingWords) {
                assertFalse("zh $key 不许再写充电条件「$w」：$z", z.contains(w, ignoreCase = true))
                assertFalse("en $key 不许再写充电条件「$w」：$e", e.contains(w, ignoreCase = true))
            }
            assertFalse("zh $key 统一写 Wi-Fi：$z", z.contains("WiFi"))
            assertFalse("en $key 统一写 Wi-Fi：$e", e.contains("WiFi"))
        }
    }

    @Test
    fun `the constraint spec has no charging dimension to describe`() {
        // 文案不提充电的依据：约束描述里根本没有这一维。有人把 requiresCharging 加回来，这里红，
        // 提醒同时回头改上面那组文案。
        val fields = BackupConstraintsSpec::class.java.declaredFields.map { it.name.lowercase() }
        assertTrue("约束字段：$fields", fields.none { it.contains("charg") })
    }

    @Test
    fun `the local recount copy does not imply charging is a normal condition`() {
        // hero_unreconciled_body 原先写「不用等插电或 Wi-Fi」，暗示平时备份要等插电。
        assertFalse(line(zh, "hero_unreconciled_body").contains("插电"))
        assertFalse(line(en, "hero_unreconciled_body").contains("power", ignoreCase = true))
    }

    @Test
    fun `idle hint with wifi-only off does not promise Wi-Fi`() {
        // 关掉「仅 Wi-Fi 时备份」后空闲行切换至不提 Wi-Fi 的文案。
        val spec = constraintsFor(BackupTier.BACKGROUND, BackupSettingsState(wifiOnly = false))
        assertFalse("关掉仅 Wi-Fi 后后台档不再要求 unmetered", spec.requiresUnmetered)

        assertEquals(R.string.idle_auto_hint, idleHintRes(BackgroundBackupState.Armed, wifiOnly = true))
        assertEquals(R.string.idle_auto_hint_any_network, idleHintRes(BackgroundBackupState.Armed, wifiOnly = false))

        val z = line(zh, "idle_auto_hint_any_network")
        val e = line(en, "idle_auto_hint_any_network")
        assertFalse("zh 关掉仅 Wi-Fi 后不提 Wi-Fi：$z", z.contains("Wi-Fi"))
        assertFalse("en 关掉仅 Wi-Fi 后不提 Wi-Fi：$e", e.contains("Wi-Fi"))
        assertTrue("zh 仍说电量不低：$z", z.contains("电量不低"))
        assertTrue("en 仍说电量：$e", e.contains("battery", ignoreCase = true))
        for (w in chargingWords) {
            assertFalse("zh idle_auto_hint_any_network 不许写充电条件「$w」：$z", z.contains(w, ignoreCase = true))
            assertFalse("en idle_auto_hint_any_network 不许写充电条件「$w」：$e", e.contains(w, ignoreCase = true))
        }
    }
}
