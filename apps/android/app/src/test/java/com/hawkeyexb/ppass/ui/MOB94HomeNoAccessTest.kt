// 无相册权限时首页英雄区判据与渲染分支门禁：非 FULL 且无可用来源时拦截绿卡与虚假进度，不误压目录-only/手选状态。
package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.backup.MediaAccess
import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MOB94HomeNoAccessTest {

    private fun homeScreen() =
        File("src/main/java/com/hawkeyexb/ppass/ui/HomeScreen.kt").readText()

    @Test
    fun the_waiting_hint_is_suppressed_whenever_the_library_is_not_fully_readable() {
        // 非 FULL 时禁止展示基于虚假 N/M 的等待原因，闸门在 visibleWaitReasonRes。
        val wifi = BackupUiState.Waiting(com.hawkeyexb.ppass.backup.flow.WaitReason.WIFI)
        val res = com.hawkeyexb.ppass.R.string.wifi_deferred_hint
        assertTrue(visibleWaitReasonRes(wifi, MediaAccess.FULL, pairingLost = false, reasonRes = res) == res)
        for (blocked in listOf(MediaAccess.PARTIAL, MediaAccess.NONE)) {
            assertTrue(
                "拿不到完整相册（$blocked）时不许显示排队提示",
                visibleWaitReasonRes(wifi, blocked, pairingLost = false, reasonRes = res) == null,
            )
            assertFalse(
                "拿不到完整相册（$blocked）时也不许显示桌面低空间预警",
                desktopLowSpaceHintVisible(lowSpace = true, mediaAccess = blocked, pairingLost = false),
            )
        }
    }

    @Test
    fun the_hero_card_is_gated_on_full_access_not_on_partial_alone() {
        val source = homeScreen()

        // blocked 分支必须同时要求「非 FULL」与「无可用来源」（folder-only 不得被全局权限卡顶替）。
        val blockedLine = source.lineSequence().firstOrNull { it.contains("val heroBlocked =") }
        assertTrue("英雄卡要有一处 blocked 汇总判据（heroBlocked）", blockedLine != null)
        assertTrue(
            "blocked 汇总判据必须是「开关开 且 不是 FULL 且没有可用来源 且 已选相册」",
            blockedLine!!.contains("autoBackupRuleOn && mediaAccess != MediaAccess.FULL && !hasUsableSource && hasSelectedAlbum"),
        )
        val blockedBranch = source.lineSequence().firstOrNull { it.trimStart().startsWith("} else if (mediaAccess != MediaAccess.FULL") }
        assertTrue(
            "渲染分支判据必须带 hasSelectedAlbum——空范围缺的是来源不是权限",
            blockedBranch?.contains("&& hasSelectedAlbum") == true,
        )
        assertFalse(
            "不许再留布尔 partialAccess 参数——两档互斥，布尔并列表示不了",
            source.contains("partialAccess: Boolean"),
        )
    }

    /** 空范围缺的是来源而非权限：不显示权限阻断卡；选了相册且无可用目录时才报权限阻断。 */
    @Test
    fun empty_scope_does_not_render_the_access_blocked_hero() {
        val t = com.hawkeyexb.ppass.backup.tripletOf(n = 10, confirmedCount = 3, lastSuccessAt = 1)
        for (blocked in listOf(MediaAccess.PARTIAL, MediaAccess.NONE)) {
            org.junit.Assert.assertNotEquals(
                "空范围 + $blocked：缺的是来源，不出权限引导卡",
                HeroRender.AccessBlocked,
                heroRenderOf(blocked, t, hasUsableSource = false, hasSelectedAlbum = false),
            )
            org.junit.Assert.assertEquals(
                "已选相册 + $blocked + 没有可用目录：照旧出权限引导卡",
                HeroRender.AccessBlocked,
                heroRenderOf(blocked, t, hasUsableSource = false, hasSelectedAlbum = true),
            )
        }
    }

    /** 手选传输不依赖相册权限：存在未结束手选项时，等待原因不被 ACCESS 压制。 */
    @Test
    fun picked_transfer_wait_reason_is_not_suppressed_by_album_access() {
        val wifi = BackupUiState.Waiting(com.hawkeyexb.ppass.backup.flow.WaitReason.WIFI)
        val res = com.hawkeyexb.ppass.R.string.wifi_deferred_hint
        org.junit.Assert.assertEquals(
            "自动备份开着 + 权限不全 + 没有可用来源：没有单次在途时照旧压制",
            null,
            visibleWaitReasonRes(wifi, MediaAccess.PARTIAL, pairingLost = false, reasonRes = res, hasUsableSource = false, pickedOpen = false),
        )
        org.junit.Assert.assertEquals(
            "有未结束的单次项：等待原因照常说（文件传输不需要相册权限）",
            res,
            visibleWaitReasonRes(wifi, MediaAccess.PARTIAL, pairingLost = false, reasonRes = res, hasUsableSource = false, pickedOpen = true),
        )
    }

    /** folder-only 且照片权限非完整时，英雄区仍正常展示进度与等待原因，不被全局权限卡顶替。 */
    @Test
    fun folder_only_keeps_the_real_progress_and_wait_reason_when_photo_access_is_not_full() {
        val t = com.hawkeyexb.ppass.backup.tripletOf(n = 10, confirmedCount = 3, lastSuccessAt = 1)
        for (blocked in listOf(MediaAccess.PARTIAL, MediaAccess.NONE)) {
            org.junit.Assert.assertEquals(
                "folder-only：$blocked 照常渲染三元组，不出权限引导卡",
                HeroRender.Triplet,
                heroRenderOf(blocked, t, hasUsableSource = true),
            )
            org.junit.Assert.assertEquals(
                "纯相册：$blocked 仍然出权限引导卡（不显示假 0/0）",
                HeroRender.AccessBlocked,
                heroRenderOf(blocked, t, hasUsableSource = false),
            )
        }
        val wifi = BackupUiState.Waiting(com.hawkeyexb.ppass.backup.flow.WaitReason.WIFI)
        val res = com.hawkeyexb.ppass.R.string.wifi_deferred_hint
        org.junit.Assert.assertEquals(
            "folder-only 等 Wi-Fi：等待原因照常说",
            res,
            visibleWaitReasonRes(wifi, MediaAccess.PARTIAL, pairingLost = false, reasonRes = res, hasUsableSource = true),
        )
    }

    // 两档权限提示文案（部分 / 无访问）相互独立。
    @Test
    fun the_two_blocked_tiers_do_not_share_one_string() {
        for (loc in listOf("values", "values-zh")) {
            val strings = File("src/main/res/$loc/strings.xml").readText()
            assertTrue("$loc 缺部分授权小字", strings.contains("\"auto_backup_rule_partial_hint\""))
            assertTrue("$loc 缺无权限小字", strings.contains("\"auto_backup_rule_none_hint\""))
            assertTrue("$loc 缺 no_media_access_title（通知标题仍用）", strings.contains("\"no_media_access_title\""))
            assertFalse("$loc 长正文已删", strings.contains("\"no_media_access_body\""))
        }
    }
}
