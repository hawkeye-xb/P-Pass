package com.hawkeyexb.ppass.ui

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.hawkeyexb.ppass.R
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * #2253 (D#2243)：真 Compose 渲染验证「我的相册」分组副标题文案与标题右侧「备份范围 ›」直达入口。
 * 反证：若删掉副标题、`albums_mine_scope_btn` 按钮或断开 `onOpenBackupScope` 回调，以下断言必红。
 */
@RunWith(AndroidJUnit4::class)
class AlbumsScreenComposeTest {

    @get:Rule
    val compose = createComposeRule()

    private val ctx get() = InstrumentationRegistry.getInstrumentation().targetContext

    @Test
    fun my_albums_section_header_renders_subtitle_and_triggers_backup_scope_callback() {
        var openScopeCalls = 0
        compose.setContent {
            PPTheme {
                MyAlbumsSectionHeader(onOpenBackupScope = { openScopeCalls++ })
            }
        }

        compose.onNodeWithText(ctx.getString(R.string.albums_section_mine)).assertIsDisplayed()
        compose.onNodeWithTag("albums_mine_subtitle").assertIsDisplayed()
        compose.onNodeWithText(ctx.getString(R.string.albums_mine_readonly_hint)).assertIsDisplayed()
        compose.onNodeWithText(ctx.getString(R.string.backup_scope)).assertIsDisplayed()
        compose.onNodeWithText("›").assertIsDisplayed()

        compose.onNodeWithTag("albums_mine_scope_btn").assertIsDisplayed().performClick()
        assertEquals("点击「备份范围 ›」必须触发 onOpenBackupScope 回调", 1, openScopeCalls)
    }
}
