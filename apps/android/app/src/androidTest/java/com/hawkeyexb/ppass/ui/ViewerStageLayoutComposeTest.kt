package com.hawkeyexb.ppass.ui

import android.graphics.Bitmap
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.getBoundsInRoot
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.height
import androidx.compose.ui.unit.width
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.proto.AssetMeta
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * #2256：真实 Compose 布局测试，验证查看器公共骨架 `ViewerStageScaffold` 在 390×844 竖屏下：
 * 1. 中间视频/封面舞台（`viewer_media_stage`）左右贴边撑满全宽（left = 0dp, right = 390dp）；
 * 2. 顶部返回/分享栏与底部保存/分享操作栏各自保持 16dp 水平安全边距（left = 16dp, right = 374dp）；
 * 3. 播放、保存、分享与返回控件真实可见。
 *
 * 反证：若将 `ViewerStageScaffold` 退回旧版外层 `Column(Modifier.fillMaxSize().padding(16.dp))`，
 * `viewer_media_stage` 的 left 会变成 16.dp、right 会变成 374.dp（宽 358.dp），下方宽度与贴边断言必红。
 */
@RunWith(AndroidJUnit4::class)
class ViewerStageLayoutComposeTest {

    @get:Rule
    val compose = createComposeRule()

    private val ctx get() = InstrumentationRegistry.getInstrumentation().targetContext

    @Test
    fun videoStageFillsFullWidthWhileTopAndBottomChromeKeep16DpMargin() {
        val portraitCover = Bitmap.createBitmap(90, 160, Bitmap.Config.ARGB_8888)
        val sizeLabel = "12 MB"

        compose.setContent {
            PPTheme {
                Box(Modifier.width(390.dp).height(844.dp)) {
                    ViewerStageScaffold(
                        topChrome = {
                            Row(
                                Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                IconButton(onClick = {}) {
                                    Icon(
                                        imageVector = Icons.AutoMirrored.Filled.ArrowBack,
                                        contentDescription = stringResource(R.string.back),
                                        tint = PPColor.Paper,
                                    )
                                }
                                IconButton(onClick = {}) {
                                    Icon(
                                        imageVector = Icons.Filled.Share,
                                        contentDescription = stringResource(R.string.share),
                                        tint = PPColor.Paper,
                                    )
                                }
                            }
                        },
                        stage = {
                            VideoCover(
                                cover = portraitCover,
                                sizeLabel = sizeLabel,
                                notice = null,
                                onPlay = {},
                            )
                        },
                        bottomChrome = {
                            Row(
                                Modifier.fillMaxWidth().padding(top = 10.dp),
                                horizontalArrangement = Arrangement.spacedBy(12.dp),
                            ) {
                                ViewerAction(
                                    label = stringResource(R.string.save_to_gallery),
                                    enabled = true,
                                    onClick = {},
                                    modifier = Modifier.weight(1f),
                                )
                                ViewerAction(
                                    label = stringResource(R.string.share),
                                    enabled = true,
                                    onClick = {},
                                    modifier = Modifier.weight(1f),
                                )
                            }
                        },
                    )
                }
            }
        }

        val stageBounds = compose.onNodeWithTag("viewer_media_stage").getBoundsInRoot()
        val topBounds = compose.onNodeWithTag("viewer_top_chrome").getBoundsInRoot()
        val bottomBounds = compose.onNodeWithTag("viewer_bottom_chrome").getBoundsInRoot()

        assertEquals("视频/封面舞台左侧必须贴边（0dp）", 0f, stageBounds.left.value, 0.5f)
        assertEquals("视频/封面舞台右侧必须贴边（390dp）", 390f, stageBounds.right.value, 0.5f)
        assertEquals("视频/封面舞台宽度必须撑满 390dp", 390f, stageBounds.width.value, 0.5f)
        assertTrue("竖屏视频舞台高度应大于 600dp，实测 ${stageBounds.height}", stageBounds.height > 600.dp)

        assertEquals("顶栏左侧必须保持 16dp 边距", 16f, topBounds.left.value, 0.5f)
        assertEquals("顶栏右侧必须保持 16dp 边距（374dp）", 374f, topBounds.right.value, 0.5f)
        assertEquals("底栏左侧必须保持 16dp 边距", 16f, bottomBounds.left.value, 0.5f)
        assertEquals("底栏右侧必须保持 16dp 边距（374dp）", 374f, bottomBounds.right.value, 0.5f)

        compose.onNodeWithContentDescription(ctx.getString(R.string.back)).assertIsDisplayed()
        compose.onNodeWithText(ctx.getString(R.string.video_play_size, sizeLabel)).assertIsDisplayed()
        compose.onNodeWithText(ctx.getString(R.string.save_to_gallery)).assertIsDisplayed()
        compose.onNodeWithText(ctx.getString(R.string.share)).assertIsDisplayed()
    }

    @Test
    fun bottomInfoBarKeepsIdenticalHeightAndTextBoundsWhenOriginalButtonToggles() {
        var showOriginal by mutableStateOf(true)
        val asset = AssetMeta(
            hash = "a".repeat(64),
            mediaType = "image/jpeg",
            width = 4032,
            height = 3024,
            bytes = 4_200_000L,
            srcDevice = "dev-family",
            sourceCount = 1,
        )

        compose.setContent {
            PPTheme {
                Box(Modifier.width(390.dp).height(120.dp)) {
                    ViewerCompactBottomInfoBar(
                        asset = asset,
                        isMine = false,
                        onLocalDevice = false,
                        showCompactOriginal = showOriginal,
                    )
                }
            }
        }

        compose.onNodeWithTag("viewer_btn_view_original").assertIsDisplayed()
        compose.onNodeWithTag("viewer_bottom_info_text").assertIsDisplayed()
        val barWithButton = compose.onNodeWithTag("viewer_bottom_info_bar").getBoundsInRoot()
        val textWithButton = compose.onNodeWithTag("viewer_bottom_info_text").getBoundsInRoot()

        showOriginal = false
        compose.waitForIdle()

        compose.onNodeWithTag("viewer_btn_view_original").assertDoesNotExist()
        compose.onNodeWithTag("viewer_bottom_info_text").assertIsDisplayed()
        val barWithoutButton = compose.onNodeWithTag("viewer_bottom_info_bar").getBoundsInRoot()
        val textWithoutButton = compose.onNodeWithTag("viewer_bottom_info_text").getBoundsInRoot()

        assertEquals(
            "有原图按钮时底栏必须锁死在 ${VIEWER_BOTTOM_INFO_BAR_HEIGHT_DP}dp",
            VIEWER_BOTTOM_INFO_BAR_HEIGHT_DP.toFloat(),
            barWithButton.height.value,
            0.5f,
        )
        assertEquals(
            "无原图按钮时底栏高度必须与有按钮时严格一致",
            barWithButton.height.value,
            barWithoutButton.height.value,
            0.5f,
        )
        assertEquals(
            "原图按钮消失后左侧信息文字顶边不得上下抖动",
            textWithButton.top.value,
            textWithoutButton.top.value,
            0.5f,
        )
        assertEquals(
            "原图按钮消失后左侧信息文字左边不得左右跳动",
            textWithButton.left.value,
            textWithoutButton.left.value,
            0.5f,
        )
    }

    @Test
    fun activeVideoPlaybackHidesBottomChromeAndKeepsTopChromeVisibleWithoutOverlap() {
        val videoChrome = projectVideoViewerChrome(chromeVisible = false, isVideoReady = true)

        compose.setContent {
            PPTheme {
                Box(Modifier.width(390.dp).height(844.dp)) {
                    ViewerStageScaffold(
                        chromeVisible = false,
                        topChromeVisible = videoChrome.topChromeVisible,
                        bottomChromeVisible = videoChrome.bottomChromeVisible,
                        stageTopPadding = videoChrome.stageTopPaddingDp.dp,
                        topChrome = {
                            Row(
                                Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                IconButton(onClick = {}) {
                                    Icon(
                                        imageVector = Icons.AutoMirrored.Filled.ArrowBack,
                                        contentDescription = stringResource(R.string.back),
                                        tint = PPColor.Paper,
                                    )
                                }
                            }
                        },
                        stage = {
                            Box(Modifier.fillMaxWidth().height(600.dp))
                        },
                        bottomChrome = {},
                    )
                }
            }
        }

        compose.onNodeWithContentDescription(ctx.getString(R.string.back)).assertIsDisplayed()
        compose.onNodeWithTag("viewer_top_chrome").assertIsDisplayed()
        compose.onNodeWithTag("viewer_bottom_chrome").assertDoesNotExist()

        val topBounds = compose.onNodeWithTag("viewer_top_chrome").getBoundsInRoot()
        val stageBounds = compose.onNodeWithTag("viewer_media_stage").getBoundsInRoot()
        assertTrue(
            "视频舞台顶边 (${stageBounds.top}) 必须位于顶栏底边 (${topBounds.bottom}) 之下，零重叠",
            stageBounds.top.value >= topBounds.bottom.value - 0.5f,
        )
    }

    @Test
    fun batchActionBarFitsFourButtonsWithin360DpWithoutOverflow() {
        compose.setContent {
            PPTheme {
                Box(Modifier.width(360.dp)) {
                    BatchActionBar(
                        selectedCount = 12,
                        busy = false,
                        showAddToAlbum = true,
                        addToAlbumEnabled = true,
                        showRemoveFromPhone = true,
                        removableOnPhoneCount = 12,
                        onSave = {},
                        onShare = {},
                        onAddToAlbum = {},
                        onRemoveFromPhone = {},
                    )
                }
            }
        }

        val saveBounds = compose.onNodeWithTag("batch_btn_save").assertIsDisplayed().getBoundsInRoot()
        val shareBounds = compose.onNodeWithTag("batch_btn_share").assertIsDisplayed().getBoundsInRoot()
        val addBounds = compose.onNodeWithTag("batch_btn_add_album").assertIsDisplayed().getBoundsInRoot()
        val removeBounds = compose.onNodeWithTag("batch_btn_remove_phone").assertIsDisplayed().getBoundsInRoot()

        assertTrue("存回按钮必须在 360dp 内", saveBounds.left.value >= 0f && saveBounds.right.value <= 360.5f)
        assertTrue("分享按钮必须在 360dp 内", shareBounds.left.value >= saveBounds.right.value - 0.5f)
        assertTrue("加入相册按钮必须在 360dp 内", addBounds.left.value >= shareBounds.right.value - 0.5f)
        assertTrue("从手机移除按钮必须在 360dp 内且无越界", removeBounds.left.value >= addBounds.right.value - 0.5f && removeBounds.right.value <= 360.5f)
    }
}
