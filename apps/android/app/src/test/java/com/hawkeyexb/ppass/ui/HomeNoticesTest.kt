// 首页提示优先级与标准 M3 动作按钮/目录失效横幅测试。
package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.R
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class HomeNoticesTest {

    private fun notice(kind: HomeNoticeKind) = HomeNotice(kind, body = kind.name)

    @Test
    fun no_notices_means_nothing_to_show() {
        assertNull(topNotice(emptyList()))
    }

    @Test
    fun the_most_urgent_notice_wins() {
        // UI-04 的场景：重启后「后台进程有问题」与「去授权」同时成立。
        val top = topNotice(
            listOf(
                notice(HomeNoticeKind.SOURCE_MISSING),
                notice(HomeNoticeKind.BACKUP_INTERRUPTED),
                notice(HomeNoticeKind.PARTIAL_ACCESS),
            )
        )
        assertEquals(HomeNoticeKind.BACKUP_INTERRUPTED, top?.kind)
    }

    @Test
    fun source_missing_is_the_least_urgent_of_the_ranked_kinds() {
        // 补充信息类位于问题类末位，开启后台备份卡片不是问题排在其后。
        // 排序是提案，但它绝不该盖住「备份停了」这类阻塞态。
        assertEquals(HOME_NOTICE_PRIORITY.size - 2, HOME_NOTICE_PRIORITY.indexOf(HomeNoticeKind.SOURCE_MISSING))
        assertEquals(HOME_NOTICE_PRIORITY.size - 1, HOME_NOTICE_PRIORITY.indexOf(HomeNoticeKind.ENABLE_BACKGROUND_BACKUP))
        val top = topNotice(listOf(notice(HomeNoticeKind.SOURCE_MISSING), notice(HomeNoticeKind.PAIRING_LOST)))
        assertEquals(HomeNoticeKind.PAIRING_LOST, top?.kind)
    }

    @Test
    fun location_redacted_needs_a_grant_so_it_ranks_above_source_missing_and_below_blockers() {
        // 缺少位置权限需用户授权，优先级介于只读告知与备份停止之间。
        val p = HOME_NOTICE_PRIORITY
        assertTrue(p.indexOf(HomeNoticeKind.LOCATION_REDACTED) < p.indexOf(HomeNoticeKind.SOURCE_MISSING))
        assertTrue(p.indexOf(HomeNoticeKind.LOCATION_REDACTED) > p.indexOf(HomeNoticeKind.BACKUP_INTERRUPTED))
        assertEquals(HomeNoticeKind.BACKUP_INTERRUPTED, topNotice(listOf(notice(HomeNoticeKind.LOCATION_REDACTED), notice(HomeNoticeKind.BACKUP_INTERRUPTED)))?.kind)
    }

    @Test
    fun every_kind_is_ranked_exactly_once() {
        // 漏登记一个类别 = 它悄悄排到末位。新增提示时这条立刻红。
        assertEquals(HomeNoticeKind.entries.size, HOME_NOTICE_PRIORITY.size)
        assertEquals(HOME_NOTICE_PRIORITY.size, HOME_NOTICE_PRIORITY.toSet().size)
    }

    @Test
    fun a_single_notice_is_shown_as_is() {
        val only = notice(HomeNoticeKind.SOURCE_MISSING)
        assertEquals(only, topNotice(listOf(only)))
    }

    @Test
    fun priority_selection_is_not_list_order() {
        // 负向证明：候选按「优先级从低到高」排列（SOURCE_MISSING 在最前），
        // 若 topNotice 只是「取第一条」而非按 HOME_NOTICE_PRIORITY 挑，
        // 这条断言会失败——它锁死的是「选择行为」，不是「列表顺序」。
        val candidates = listOf(
            notice(HomeNoticeKind.SOURCE_MISSING),
            notice(HomeNoticeKind.PARTIAL_ACCESS),
            notice(HomeNoticeKind.BACKUP_INTERRUPTED),
        )
        assertEquals(HomeNoticeKind.BACKUP_INTERRUPTED, topNotice(candidates)?.kind)
        // 反证：若实现退化成 firstOrNull，会拿到 SOURCE_MISSING（最低优先级）。
        assertNotEquals(HomeNoticeKind.SOURCE_MISSING, topNotice(candidates)?.kind)
    }

    // UI-12: HomeNotice 新增字段的默认值与语义——不引入运行时依赖，
    // 纯数据类可以直接在 JVM 测试里断言，不需要 stringResource/Compose。
    @Test
    fun a_notice_is_not_critical_and_has_no_dismiss_by_default() {
        val n = notice(HomeNoticeKind.SOURCE_MISSING)
        assertTrue("default critical must be false", !n.critical)
        assertNull("default dismissLabel must be null (no dismiss action)", n.dismissLabel)
    }

    @Test
    fun a_notice_can_carry_a_separate_dismiss_action_from_its_primary_action() {
        var dismissed = false
        var resolved = false
        val n = HomeNotice(
            kind = HomeNoticeKind.BACKUP_INTERRUPTED,
            body = "body",
            actionLabel = "去处理",
            onAction = { resolved = true },
            dismissLabel = "知道了",
            onDismiss = { dismissed = true },
        )
        n.onAction()
        n.onDismiss()
        assertTrue("primary action must fire independently of dismiss", resolved)
        assertTrue("dismiss action must fire independently of primary", dismissed)
    }

    // ── 提示卡动作使用标准 TextButton ─────────────────────────────

    /** 提示卡的「知道了」与「去处理」须由 M3 TextButton 承载。 */
    @Test
    fun notice_actions_are_standard_text_buttons() {
        val src = File("src/main/java/com/hawkeyexb/ppass/ui/HomeNotices.kt").readText()
        val card = src.substringAfter("fun NoticeCard(").substringBefore("fun ClosableNoticeCard")
        val closable = src.substringAfter("fun ClosableNoticeCard(").substringBefore("fun NoticeHost")
        for ((name, block) in listOf("NoticeCard" to card, "ClosableNoticeCard" to closable)) {
            assertTrue("$name 的动作必须用 TextButton", block.contains("TextButton("))
            assertFalse("$name 不许自绘 clickable 文本动作", block.contains(".clickable("))
        }
        assertTrue("两处动作文案来源不变", card.contains("notice.dismissLabel") && card.contains("notice.actionLabel"))
    }

    // ── 首页目录失效横幅（单一失效直接重授 / 多个或兜底直达备份范围） ───────

    @Test
    fun folder_permission_notice_offers_direct_reauthorize_for_single_expired_folder() {
        val spec = folderPermissionNoticeSpec(
            expiredFolderCount = 1,
            expiredFolderName = "Camera",
            sourceUnavailableWaiting = true,
        )
        assertEquals(FolderNoticeSpec.Single("Camera"), spec)
        assertEquals(R.string.folder_reauthorize, spec!!.actionRes)
    }

    @Test
    fun folder_permission_notice_routes_to_backup_range_for_multiple_or_generic_waiting() {
        val multi = folderPermissionNoticeSpec(
            expiredFolderCount = 2,
            expiredFolderName = null,
            sourceUnavailableWaiting = true,
        )
        assertEquals(FolderNoticeSpec.Multiple(2), multi)
        assertEquals(R.string.folder_banner_open_scope, multi!!.actionRes)

        val generic = folderPermissionNoticeSpec(
            expiredFolderCount = 0,
            expiredFolderName = null,
            sourceUnavailableWaiting = true,
        )
        assertEquals(FolderNoticeSpec.GenericWaiting, generic)
        assertEquals(R.string.folder_banner_open_scope, generic!!.actionRes)

        assertNull(
            folderPermissionNoticeSpec(
                expiredFolderCount = 0,
                expiredFolderName = null,
                sourceUnavailableWaiting = false,
            ),
        )
    }

    @Test
    fun folder_permission_notice_ranks_above_background_interrupted_and_below_pairing_lost() {
        val top = topNotice(
            listOf(
                notice(HomeNoticeKind.BACKUP_INTERRUPTED),
                notice(HomeNoticeKind.FOLDER_PERMISSION_NEEDED),
            ),
        )
        assertEquals(HomeNoticeKind.FOLDER_PERMISSION_NEEDED, top?.kind)

        val pairingTop = topNotice(
            listOf(
                notice(HomeNoticeKind.FOLDER_PERMISSION_NEEDED),
                notice(HomeNoticeKind.PAIRING_LOST),
            ),
        )
        assertEquals(HomeNoticeKind.PAIRING_LOST, pairingTop?.kind)
    }
}
