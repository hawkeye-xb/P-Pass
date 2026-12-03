package com.hawkeyexb.ppass.ui

import android.graphics.Bitmap
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertContentDescriptionEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.LocalFirstLoader
import com.hawkeyexb.ppass.backup.LocalFirstOriginals
import com.hawkeyexb.ppass.backup.LocalSourceIndex
import com.hawkeyexb.ppass.backup.OriginalReader
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.transport.VideoRangeReader
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * #2265：Compose UI 测试，验证网格 `LIVE` 角标与全屏查看器 `LIVE` 开关、点击回调及播完/失败/不可用退回静图状态。
 */
@RunWith(AndroidJUnit4::class)
class LivePhotoComposeTest {

    @get:Rule
    val compose = createComposeRule()

    private val ctx get() = InstrumentationRegistry.getInstrumentation().targetContext

    private fun stubLocalMedia(): LocalFirstLoader<Bitmap> {
        val reader = object : OriginalReader<Bitmap> {
            override suspend fun thumb(uri: String, sourceVersion: String, maxPx: Int): Bitmap? = null
            override suspend fun copy(uri: String, sourceVersion: String, dest: File): Boolean = false
        }
        return LocalFirstLoader(
            local = LocalFirstOriginals(reader = reader, loadIndex = { LocalSourceIndex.EMPTY }),
            remoteThumb = { _, _ -> null },
            remoteDownload = { _, _ -> },
        )
    }

    @Test
    fun gridCellRendersLiveBadgeOnlyForNonVideoPhotoWithMotionClip() {
        val localMedia = stubLocalMedia()
        val livePhoto = AssetMeta(hash = "a1".repeat(32), mediaType = "photo")
        val stillPhoto = AssetMeta(hash = "b2".repeat(32), mediaType = "photo")
        val videoAsset = AssetMeta(hash = "c3".repeat(32), mediaType = "video", durationMs = 1_500L)
        val clip = MotionClipRef(
            blobHash = "a1".repeat(32),
            offset = 4_096L,
            length = 512_000L,
            kind = "motion_photo",
        )

        compose.setContent {
            PPTheme {
                Row(Modifier.width(360.dp)) {
                    Box(Modifier.size(110.dp)) {
                        SelectableThumbCell(
                            localMedia = localMedia,
                            asset = livePhoto,
                            isMine = false,
                            selectionActive = false,
                            selected = false,
                            motionClip = clip,
                            onClick = {},
                            onLongClick = {},
                        )
                    }
                }
            }
        }
        compose.onNodeWithTag("live_photo_badge").assertIsDisplayed()
        compose.onNodeWithText(ctx.getString(R.string.live_photo_badge)).assertIsDisplayed()

        compose.setContent {
            PPTheme {
                Row(Modifier.width(360.dp)) {
                    Box(Modifier.size(110.dp)) {
                        SelectableThumbCell(
                            localMedia = localMedia,
                            asset = stillPhoto,
                            isMine = false,
                            selectionActive = false,
                            selected = false,
                            motionClip = null,
                            onClick = {},
                            onLongClick = {},
                        )
                    }
                    Box(Modifier.size(110.dp)) {
                        SelectableThumbCell(
                            localMedia = localMedia,
                            asset = videoAsset,
                            isMine = false,
                            selectionActive = false,
                            selected = false,
                            motionClip = clip,
                            onClick = {},
                            onLongClick = {},
                        )
                    }
                }
            }
        }
        compose.onNodeWithTag("live_photo_badge").assertDoesNotExist()
    }

    @Test
    fun viewerToggleTriggersPlaybackAndResetsToStillOnEndErrorAndUnavailable() {
        val clip = MotionClipRef(
            blobHash = "d4".repeat(32),
            offset = 0L,
            length = 256_000L,
            kind = "live_photo",
        )
        val fakeReader = object : VideoRangeReader {
            override val totalSize: Long = 256_000L
            override fun readRange(offset: Long, length: Int): ByteArray = ByteArray(0)
            override fun cancel() = Unit
            override fun close() = Unit
        }
        var nextResult: LivePhotoOpenResult = LivePhotoOpenResult.Ready(
            LivePhotoSource.Stream(
                hash = clip.blobHash,
                slice = motionClipSliceSpec(clip),
                initialReader = fakeReader,
            ),
        )
        var openCalls = 0
        lateinit var controllerRef: LivePhotoPlaybackController

        compose.setContent {
            PPTheme {
                val scope = rememberCoroutineScope()
                val controller = remember {
                    LivePhotoPlaybackController(clip = clip) {
                        openCalls++
                        nextResult
                    }.also { controllerRef = it }
                }
                val phase by controller.phase.collectAsState()
                val noticeRes by controller.noticeRes.collectAsState()
                ViewerStageScaffold(
                    topChrome = {
                        Row(Modifier.fillMaxWidth()) {
                            LivePhotoViewerToggle(
                                phase = phase,
                                onToggle = { controller.toggle(scope) },
                            )
                        }
                    },
                    stage = {},
                    bottomChrome = {
                        noticeRes?.let { ViewerNoticeText(ctx.getString(it)) }
                    },
                )
            }
        }

        // 1) 初始处于静图态，按钮语义为「播放实况」
        compose.onNodeWithTag("photo_viewer_live_toggle")
            .assertIsDisplayed()
            .assertContentDescriptionEquals(ctx.getString(R.string.live_photo_play))

        // 2) 点击开关触发播放回调并切换为「停止实况」
        compose.onNodeWithTag("photo_viewer_live_toggle").performClick()
        compose.waitForIdle()
        assertEquals(1, openCalls)
        compose.onNodeWithTag("photo_viewer_live_toggle")
            .assertContentDescriptionEquals(ctx.getString(R.string.live_photo_stop))

        // 3) 播放结束立即回到静图态（不显示错误）
        compose.runOnUiThread { controllerRef.onPlaybackEnded() }
        compose.waitForIdle()
        compose.onNodeWithTag("photo_viewer_live_toggle")
            .assertContentDescriptionEquals(ctx.getString(R.string.live_photo_play))

        // 4) 不可用退回静图并渲染友好双语提示
        nextResult = LivePhotoOpenResult.Unavailable
        compose.onNodeWithTag("photo_viewer_live_toggle").performClick()
        compose.waitForIdle()
        compose.onNodeWithTag("photo_viewer_live_toggle")
            .assertContentDescriptionEquals(ctx.getString(R.string.live_photo_play))
        compose.onNodeWithText(ctx.getString(R.string.live_photo_unavailable)).assertIsDisplayed()

        // 5) 解码失败退回静图并渲染格式引导文案
        compose.runOnUiThread { controllerRef.onPlaybackError(VideoPlaybackErrorKind.UnsupportedCodec) }
        compose.waitForIdle()
        compose.onNodeWithTag("photo_viewer_live_toggle")
            .assertContentDescriptionEquals(ctx.getString(R.string.live_photo_play))
        compose.onNodeWithText(ctx.getString(R.string.video_unsupported_codec)).assertIsDisplayed()
    }
}
