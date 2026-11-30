package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.backup.MediaAccess
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * 权限被收回后「自动备份已停止」状态卡「去设置」出口（含空范围/folder-only 排除）及 M3 标准组件/语义接线测试。
 */
class BlockedHeroSettingsTest {

    /** 反证：去掉 `access != FULL` 或 `ruleOn` 任一条件，对应断言红。 */
    @Test
    fun settings_button_shows_only_when_rule_on_and_access_not_full() {
        assertTrue("部分", blockedHeroOffersSettings(ruleOn = true, access = MediaAccess.PARTIAL, hasSelectedAlbum = true))
        assertTrue("全拒", blockedHeroOffersSettings(ruleOn = true, access = MediaAccess.NONE, hasSelectedAlbum = true))
        assertFalse("全部：不出", blockedHeroOffersSettings(ruleOn = true, access = MediaAccess.FULL, hasSelectedAlbum = true))
        assertFalse("开关关：不出", blockedHeroOffersSettings(ruleOn = false, access = MediaAccess.PARTIAL, hasSelectedAlbum = true))
        assertFalse("开关关：不出", blockedHeroOffersSettings(ruleOn = false, access = MediaAccess.NONE, hasSelectedAlbum = true))
    }

    /** 仅真的选了相册的范围在缺失相册权限时才给「去设置」（空范围缺的是来源，folder-only 不出此卡）。 */
    @Test
    fun empty_scope_does_not_offer_the_settings_exit() {
        assertFalse("空范围 + 部分授权：缺的是来源，不出「去设置」",
            blockedHeroOffersSettings(ruleOn = true, access = MediaAccess.PARTIAL, hasSelectedAlbum = false))
        assertFalse("空范围 + 全拒：同上",
            blockedHeroOffersSettings(ruleOn = true, access = MediaAccess.NONE, hasSelectedAlbum = false))
    }

    /** 状态卡「去设置」按钮接至系统设置页，传入 `hasSelectedAlbum` 现算并在回到前台时重读权限。 */
    @Test
    fun blocked_hero_button_is_wired_to_app_settings_and_resume_rereads_access() {
        val home = File("src/main/java/com/hawkeyexb/ppass/ui/HomeScreen.kt").readText()
        val blocked = home.substringAfter("R.string.auto_backup_blocked_hero), color").substringBefore("} else {")
        assertTrue(blocked.contains("blockedHeroOffersSettings(autoBackupRuleOn, mediaAccess, hasSelectedAlbum)"))
        assertTrue(blocked.contains("onClick = onOpenAppSettings"))
        assertTrue(blocked.contains("R.string.auto_backup_blocked_action"))
        val main = File("src/main/java/com/hawkeyexb/ppass/MainActivity.kt").readText()
        val opener = main.substringAfter("onOpenAppSettings = {").substringBefore("},")
        assertTrue(opener.contains("openAppDetailsSettings(context)"))
        assertTrue(opener.contains("opening app settings"))
        assertTrue(main.contains("photo access on resume: \$accessBefore -> \$mediaAccess"))
    }

    // ── 设置与英雄区使用 M3 标准组件与语义 ──────────────

    /** 开关行使用整行 M3 toggleable 语义（Role.Switch 挂整行，Switch 仅作展示）。 */
    @Test
    fun switch_rows_carry_standard_toggleable_semantics() {
        val plain = ruleSwitchRowSpec(hasHintAction = false)
        assertEquals("开关行的角色必须是 Role.Switch", androidx.compose.ui.semantics.Role.Switch, plain.rowRole)
        assertFalse("行内 Switch 只画状态，动作归整行", plain.switchInteractive)
        assertEquals(null, plain.hintRole)

        val withHintAction = ruleSwitchRowSpec(hasHintAction = true)
        assertEquals(androidx.compose.ui.semantics.Role.Switch, withHintAction.rowRole)
        assertFalse(withHintAction.switchInteractive)
        assertEquals(
            "后台状态 hint 的点击出口保留，且带 Role.Button",
            androidx.compose.ui.semantics.Role.Button,
            withHintAction.hintRole,
        )
    }

    /** 二级页返回使用标准 IconButton + ArrowBack。 */
    @Test
    fun secondary_pages_use_the_standard_back_button() {
        val home = File("src/main/java/com/hawkeyexb/ppass/ui/HomeScreen.kt").readText()
        assertFalse("自绘「‹」返回不许回来", home.contains("\"‹\""))
        assertEquals(
            "两个二级页各一个 ArrowBack IconButton",
            2,
            Regex("Icons.AutoMirrored.Filled.ArrowBack").findAll(home).count(),
        )
        assertEquals(
            "返回图标的无障碍描述用既有 back 词条",
            2,
            Regex("contentDescription = stringResource\\(R.string.back\\)").findAll(home).count(),
        )
    }

    /** 失败卡的「查看技术详情」使用标准 TextButton。 */
    @Test
    fun the_trouble_details_toggle_is_a_standard_button() {
        val home = File("src/main/java/com/hawkeyexb/ppass/ui/HomeScreen.kt").readText()
        val block = home.substringAfter("if (copy.detail.isNotEmpty()) {").substringBefore("Spacer(Modifier.height(12.dp))")
        assertTrue("技术详情开合必须用 TextButton", block.contains("TextButton("))
        assertFalse("不许自绘 clickable 文本开合", block.contains(".clickable("))
        assertTrue("开合文案不变", block.contains("R.string.trouble_details_hide") && block.contains("R.string.trouble_details_show"))
    }
}
