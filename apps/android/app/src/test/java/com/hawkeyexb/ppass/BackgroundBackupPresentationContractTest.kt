package com.hawkeyexb.ppass

import com.hawkeyexb.ppass.backup.BackgroundBackupState
import com.hawkeyexb.ppass.ui.backgroundBackupNoticeRes
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class BackgroundBackupPresentationContractTest {
    private fun source(path: String): String {
        var dir = File(System.getProperty("user.dir"))
        while (!File(dir, "apps/android").isDirectory) dir = dir.parentFile ?: error("apps/android not found")
        return File(dir, "apps/android/app/src/main/java/com/hawkeyexb/ppass/$path").readText()
    }

    @Test
    fun onboarding_asks_for_neither_background_authorization_nor_notifications() {
        // onboarding 不询问后台备份授权或通知权限；首次选范围取消回决定页，切片以 onCancel 为界。
        val main = source("MainActivity.kt")
        val buckets = main.substringAfter("\n        is Screen.Buckets -> {").substringBefore("onCancel = {")
        assertTrue(buckets.contains("if (s.firstTime) {"))
        assertFalse("onboarding 不许申请后台授权", buckets.contains("requestIntent()"))
        assertFalse("onboarding 不许申请通知权限", buckets.contains("POST_NOTIFICATIONS"))
        assertFalse("完成页已删除", main.contains("Screen.Started"))
        // 后台开关由设置页与照片页引导位承接，首页与照片页不再展示独立卡片。
        assertTrue(main.contains("onToggleAutoBackup = onToggleAutoBackup,"))
        assertFalse("卡片已删", main.contains("offerBackgroundBackup"))
        assertFalse("卡片已删", source("ui/HomeScreen.kt").contains("ENABLE_BACKGROUND_BACKUP"))
        val host = source("ui/HomeNotices.kt").substringAfter("fun NoticeHost(")
        assertFalse(host.contains("background_backup_offer"))
        assertFalse(source("ui/PhotosScreen.kt").contains("background_backup_offer"))
        // 照片页引导位第二步走卡片自己的白名单申请（弹框前不写意图）。
        assertTrue(main.contains("PhotosGuide.EnableBackground -> onEnableFromOffer()"))
    }

    @Test
    fun background_interruption_is_not_a_global_notice_and_notice_host_lives_on_settings_tab() {
        val notices = source("ui/HomeNotices.kt")
        val main = source("MainActivity.kt")
        val tabsCall = main.substringAfter("TwoTabs(").substringBefore("photos = {")
        val photosBranch = main.substringAfter("photos = {").substringBefore("backup = {")
        val backupBranch = main.substringAfter("backup = {")
        // 系统告示条仅挂载在设置页 HomeScreen(notice = …)，不挂在 TwoTabs 顶层或照片页分支。
        assertFalse(notices.substringAfter("fun NoticeHost(").contains("backupInterrupted"))
        assertFalse("TwoTabs 不再持有 notice 槽", tabsCall.contains("NoticeHost("))
        assertFalse("照片页不再挂载 NoticeHost", photosBranch.contains("NoticeHost("))
        assertTrue("设置页 HomeScreen 必须挂载 NoticeHost", backupBranch.contains("notice = {"))
        assertTrue("设置页 HomeScreen 必须挂载 NoticeHost", backupBranch.contains("NoticeHost("))
    }

    @Test
    fun settings_tab_alert_is_not_raised_by_a_healthy_running_background_backup() {
        // settingsAlert 仅在 NeedsSystemAuthorization / SystemStoppedWatcher 亮红点，不误报正常运行中的 Armed。
        val tabsCall = source("MainActivity.kt").substringAfter("TwoTabs(")
            .substringBefore("photos = {")

        assertFalse(
            "settingsAlert must not treat every non-OffByUser state as an alert",
            tabsCall.contains("!= BackgroundBackupState.OffByUser"),
        )
        assertTrue(tabsCall.contains("BackgroundBackupState.NeedsSystemAuthorization"))
        assertTrue(tabsCall.contains("BackgroundBackupState.SystemStoppedWatcher"))
    }

    @Test
    fun ui12_background_backup_states_are_wired_into_the_global_notice_host() {
        // NoticeHost 须消费 BackgroundBackupState 并生成 BACKUP_INTERRUPTED 候选，MainActivity 调用点须传入该状态。
        val notices = source("ui/HomeNotices.kt")
        val noticeHostBody = notices.substringAfter("fun NoticeHost(")

        assertTrue(
            "NoticeHost must consume BackgroundBackupState, not just reupload count",
            noticeHostBody.contains("backgroundBackupState"),
        )
        assertTrue(noticeHostBody.contains("BackgroundBackupState.NeedsSystemAuthorization"))
        assertTrue(noticeHostBody.contains("BackgroundBackupState.SystemStoppedWatcher"))
        assertTrue(
            "the background-backup candidate must join BACKUP_INTERRUPTED, the kind already ranked in HOME_NOTICE_PRIORITY",
            noticeHostBody.contains("HomeNoticeKind.BACKUP_INTERRUPTED"),
        )

        // 按 NoticeHost 参数列表自身的锚点切片。
        val mainActivityNoticeCall = source("MainActivity.kt")
            .substringAfter("NoticeHost(")
            .substringBefore("locationRedacted")
        assertTrue(
            "MainActivity's NoticeHost call site must pass the resolved background-backup state through",
            mainActivityNoticeCall.contains("backgroundBackupState = backgroundBackupState"),
        )
    }

    @Test
    fun ui12_backup_interrupted_notice_has_no_dismiss_action() {
        // BACKUP_INTERRUPTED 横幅与设置页 hint 描述同一事实，不维护独立的 dismissLabel 或忽略状态。
        val notices = source("ui/HomeNotices.kt")
        val noticeHostBody = notices.substringAfter("fun NoticeHost(")
        val backupInterruptedBlock = noticeHostBody
            .substringAfter("kind = HomeNoticeKind.BACKUP_INTERRUPTED,")
            .substringBefore(")\n        )")

        assertFalse(
            "BACKUP_INTERRUPTED must not carry an independent dismiss action",
            backupInterruptedBlock.contains("dismissLabel"),
        )
        assertFalse(
            "NoticeHost must not carry a separate dismissed-state parameter",
            noticeHostBody.contains("backgroundBackupNoticeDismissed"),
        )
    }

    @Test
    fun b11_banner_button_says_what_tapping_it_does_per_state() {
        // 按后台中断状态拆分具体按钮文案（反证：共用笼统按钮文案 → 红）。
        assertEquals(
            R.string.background_backup_needs_authorization to R.string.background_backup_action_allow,
            backgroundBackupNoticeRes(BackgroundBackupState.NeedsSystemAuthorization),
        )
        assertEquals(
            R.string.background_backup_system_stopped to R.string.background_backup_action_turn_on,
            backgroundBackupNoticeRes(BackgroundBackupState.SystemStoppedWatcher),
        )
        assertNull(backgroundBackupNoticeRes(BackgroundBackupState.OffByUser))
        assertNull(backgroundBackupNoticeRes(BackgroundBackupState.Armed))
        assertFalse(source("ui/HomeNotices.kt").contains("background_backup_notice_action"))
    }
}
