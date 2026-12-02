package com.hawkeyexb.ppass.ui

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.getBoundsInRoot
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.height
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.BackupTriplet
import com.hawkeyexb.ppass.backup.MediaAccess
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * #2188：真 Compose 渲染验证「清理缓存」已从主设置列表移除、位于「更多」子页，
 * 且行高与「更多」内其他标准 `CellRow` 一致。
 */
@RunWith(AndroidJUnit4::class)
class MoreCacheRowComposeTest {

    @get:Rule
    val compose = createComposeRule()

    private val ctx get() = InstrumentationRegistry.getInstrumentation().targetContext

    @Test
    fun cache_clear_row_is_absent_on_home_and_uniform_height_in_more_page() {
        var cleared = false
        compose.setContent {
            PPTheme {
                HomeScreen(
                    storageName = "My Mac",
                    state = BackupUiState.AllSafe(ingested = 2, duplicates = 0),
                    onBackupNow = {},
                    triplet = BackupTriplet(n = 2L, m = 2L, lastSuccessAt = 1L, confirmedRaw = 2L),
                    wifiOnly = true,
                    onWifiOnlyChange = {},
                    notifyOnFailure = false,
                    onNotifyOnFailureChange = {},
                    pairedAt = 1L,
                    autoBackupEnabled = true,
                    onToggleAutoBackup = {},
                    onDisconnect = {},
                    connection = ConnectionState(ConnectionState.Status.Connected),
                    autoBackupRuleOn = true,
                    mediaAccess = MediaAccess.FULL,
                    onOpenAppSettings = {},
                    hasUsableSource = true,
                    hasSelectedAlbum = true,
                    cacheUsageLabel = "12.4 MB",
                    onClearCache = { cleared = true },
                    onCheckUpdate = {},
                )
            }
        }

        val clearLabel = ctx.getString(R.string.settings_cache_clear_action)
        val moreLabel = ctx.getString(R.string.more_label)
        val storageLabel = ctx.getString(R.string.storage_computer)
        val aboutLabel = ctx.getString(R.string.about_label)

        // 主列表不得出现「清理缓存」行，必须出现「更多」入口。
        compose.onNodeWithText(clearLabel).assertDoesNotExist()
        compose.onNodeWithText(moreLabel).assertIsDisplayed().performClick()

        // 进入「更多」子页后，「清理缓存」可见且行高与标准 CellRow 一致。
        val cacheBounds = compose.onNodeWithText(clearLabel).assertIsDisplayed().getBoundsInRoot()
        val storageBounds = compose.onNodeWithText(storageLabel).assertIsDisplayed().getBoundsInRoot()
        val aboutBounds = compose.onNodeWithText(aboutLabel).assertIsDisplayed().getBoundsInRoot()
        assertTrue(
            "清理缓存行高(${cacheBounds.height})应与标准 CellRow(${storageBounds.height}/${aboutBounds.height})一致",
            kotlin.math.abs(cacheBounds.height.value - storageBounds.height.value) <= 2f &&
                kotlin.math.abs(cacheBounds.height.value - aboutBounds.height.value) <= 2f,
        )

        compose.onNodeWithText(clearLabel).performClick()
        assertTrue("点击清理缓存应触发 onClearCache 回调", cleared)
    }

    @Test
    fun language_row_renders_in_more_page_and_opens_single_choice_dialog() {
        var selected: com.hawkeyexb.ppass.i18n.AppLanguage? = null
        compose.setContent {
            PPTheme {
                HomeScreen(
                    storageName = "My Mac",
                    state = BackupUiState.AllSafe(ingested = 2, duplicates = 0),
                    onBackupNow = {},
                    connection = ConnectionState(ConnectionState.Status.Connected),
                    currentLanguage = com.hawkeyexb.ppass.i18n.AppLanguage.SYSTEM,
                    onSelectLanguage = { selected = it },
                )
            }
        }

        val moreLabel = ctx.getString(R.string.more_label)
        val languageLabel = ctx.getString(R.string.setting_language)
        val systemLabel = ctx.getString(R.string.language_system)
        val zhLabel = ctx.getString(R.string.language_zh)
        val enLabel = ctx.getString(R.string.language_en)

        compose.onNodeWithText(languageLabel).assertDoesNotExist()
        compose.onNodeWithText(moreLabel).assertIsDisplayed().performClick()

        compose.onNodeWithText(languageLabel).assertIsDisplayed()
        compose.onNodeWithText(systemLabel).assertIsDisplayed()
        compose.onNodeWithText(languageLabel).performClick()

        compose.onNodeWithText(zhLabel).assertIsDisplayed()
        compose.onNodeWithText(enLabel).assertIsDisplayed().performClick()
        assertEquals(com.hawkeyexb.ppass.i18n.AppLanguage.EN, selected)
    }
}
