// 播放器守卫：VideoScreen 使用 Media3 ExoPlayer/PlayerView（不再引用 VideoView），并在 DisposableEffect onDispose 释放；
// 并验证 #156 默认静音与切换、不支持编码错误引导（不误报网络失败）、切后台/切网恢复重连与 seek。
package com.hawkeyexb.ppass.ui

import androidx.media3.common.C
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Tracks
import com.google.common.collect.ImmutableList
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.transport.DaemonUnreachableException
import io.mockk.every
import io.mockk.mockk
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element

class VideoScreenTest {

    private fun videoScreenSource(): String {
        // gradle Test workingDir = :app 模块目录（apps/android/app），
        // 与 CacheRedlineTest 同一约定。
        val f = File("src/main/java/com/hawkeyexb/ppass/ui/VideoScreen.kt")
        assertTrue("找不到 VideoScreen.kt：${File(".").absolutePath}", f.isFile)
        return f.readText()
    }

    private fun androidOnlyStringValue(localeDir: String, name: String): String {
        val f = File("src/main/res/$localeDir/strings_android_only.xml")
        assertTrue("找不到 $f", f.isFile)
        val nodes = DocumentBuilderFactory.newInstance().newDocumentBuilder()
            .parse(f)
            .getElementsByTagName("string")
        for (i in 0 until nodes.length) {
            val element = nodes.item(i) as Element
            if (element.getAttribute("name") == name) return element.textContent.trim()
        }
        error("string/$name missing from $localeDir/strings_android_only.xml")
    }

    @Test
    fun videoViewMvpIsGone() {
        // 反证：改回 android.widget.VideoView 本测试立刻红——MVP 已撤。
        assertFalse(
            "VideoScreen 仍引用系统 VideoView（MVP 应已被 Media3 替换）",
            videoScreenSource().contains("android.widget.VideoView"),
        )
    }

    @Test
    fun playsThroughMedia3ExoPlayer() {
        val src = videoScreenSource()
        assertTrue("缺少 ExoPlayer 构造", src.contains("ExoPlayer.Builder"))
        assertTrue("缺少 MediaItem 绑定", src.contains("MediaItem.fromUri"))
        assertTrue("缺少 PlayerView 呈现", src.contains("PlayerView"))
    }

    @Test
    fun playerIsReleasedOnDispose() {
        val src = videoScreenSource()
        // 反证：把 release() 从 DisposableEffect onDispose 挪走（或删掉），
        // 本测试红——退出查看器必须释放播放器，杜绝 MediaCodec/ExoPlayer 泄漏。
        assertTrue("缺少 DisposableEffect", src.contains("DisposableEffect"))
        assertTrue("缺少 player.release() 释放", src.contains("player.release()"))
    }

    @Test
    fun defaultMutedAndUnmuteToggleTransitions() {
        // #156：进入播放器默认静音（player.volume = 0f），切换静音开关在 0f 与 1f 间正确转换。
        assertTrue("视频预览必须默认静音", DEFAULT_VIDEO_MUTED)
        assertEquals(0f, videoVolumeForMuteState(DEFAULT_VIDEO_MUTED), 0f)
        assertEquals(R.string.video_unmute, videoMuteToggleLabelRes(true))

        val unmuted = toggleVideoMuted(DEFAULT_VIDEO_MUTED)
        assertFalse(unmuted)
        assertEquals(1f, videoVolumeForMuteState(unmuted), 0f)
        assertEquals(R.string.video_mute, videoMuteToggleLabelRes(unmuted))

        val remuted = toggleVideoMuted(unmuted)
        assertTrue(remuted)
        assertEquals(0f, videoVolumeForMuteState(remuted), 0f)

        val src = videoScreenSource()
        assertTrue("VideoPlayer 必须通过 videoVolumeForMuteState 设置音量", src.contains("volume = videoVolumeForMuteState(muted)"))
        assertTrue("顶部操作栏必须接入静音切换按钮", src.contains("toggleVideoMuted(muted)"))
    }

    @Test
    fun unsupportedCodecShowsFormatGuidanceInsteadOfNetworkError() {
        val codecCodes = listOf(
            PlaybackException.ERROR_CODE_DECODER_INIT_FAILED,
            PlaybackException.ERROR_CODE_DECODER_QUERY_FAILED,
            PlaybackException.ERROR_CODE_DECODING_FAILED,
            PlaybackException.ERROR_CODE_DECODING_FORMAT_EXCEEDS_CAPABILITIES,
            PlaybackException.ERROR_CODE_DECODING_FORMAT_UNSUPPORTED,
            PlaybackException.ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED,
        )
        for (code in codecCodes) {
            val ex = PlaybackException("codec unsupported", null, code)
            val kind = classifyPlaybackError(ex)
            assertEquals("编码错误码 $code 不得误报网络失败", VideoPlaybackErrorKind.UnsupportedCodec, kind)
            assertEquals(R.string.video_unsupported_codec, videoErrorMessageRes(kind))
        }

        val networkErrors = listOf(
            PlaybackException("conn failed", null, PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED),
            PlaybackException("timeout", null, PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT),
            PlaybackException("iroh unreachable", DaemonUnreachableException("timeout"), PlaybackException.ERROR_CODE_IO_UNSPECIFIED),
        )
        for (ex in networkErrors) {
            val kind = classifyPlaybackError(ex)
            assertEquals(VideoPlaybackErrorKind.NetworkOrStream, kind)
            assertEquals(R.string.video_stream_interrupted, videoErrorMessageRes(kind))
        }

        assertEquals(
            "当前设备不支持直接播放该视频格式，可保存原文件后用系统播放器打开",
            androidOnlyStringValue("values-zh", "video_unsupported_codec"),
        )
    }

    @Test
    fun backgroundResumeAndNetworkSwitchTriggerStreamRecoveryWithSeekPosition() {
        var state = StreamRecoveryState()

        // 未曾进后台或断网时回到前台，不触发无意义重建
        val (noOpState, noOpPlan) = state.onResume(currentPositionMs = 1_500L)
        assertNull(noOpPlan)
        assertEquals(0, noOpState.recoveryGeneration)

        // 1) 切后台暂停记录播放位置 -> 回前台触发重建并 seek 回 42,500ms
        state = state.onStop(currentPositionMs = 42_500L, playWhenReady = true)
        val (resumedState, resumePlan) = state.onResume(currentPositionMs = 0L)
        assertNotNull("切后台回前台必须触发流恢复计划", resumePlan)
        assertEquals(42_500L, resumePlan!!.seekPositionMs)
        assertTrue(resumePlan.playWhenReady)
        assertEquals(1, resumedState.recoveryGeneration)
        state = resumedState

        // 2) 前台首次注册默认网络回调仅登记当前网络 ID，不误重建健康流
        val (initNetState, initNetPlan) = state.onNetworkAvailable("wifi-home", currentPositionMs = 43_000L, playWhenReady = true)
        assertNull(initNetPlan)
        state = initNetState

        // 3) 切换网络（Wi-Fi -> 蜂窝/另一网络）时触发重建流会话并 seek 回当前位置
        val (switchedState, switchPlan) = state.onNetworkAvailable("cell-5g", currentPositionMs = 58_000L, playWhenReady = true)
        assertNotNull("切网必须重建流会话", switchPlan)
        assertEquals(58_000L, switchPlan!!.seekPositionMs)
        assertTrue(switchPlan.playWhenReady)
        assertEquals(2, switchedState.recoveryGeneration)
        state = switchedState

        // 4) 断网丢连接并暂停后重新联网，按暂停前状态恢复
        state = state.onNetworkLost("cell-5g", currentPositionMs = 61_000L, playWhenReady = false)
        val (reconnectedState, reconnectPlan) = state.onNetworkAvailable("cell-5g", currentPositionMs = 61_000L, playWhenReady = true)
        assertNotNull(reconnectPlan)
        assertEquals(61_000L, reconnectPlan!!.seekPositionMs)
        assertFalse(reconnectPlan.playWhenReady)
        assertEquals(3, reconnectedState.recoveryGeneration)

        // 5) 编码不支持错误后，切后台/切网不得自动死循环重连
        val codecBlocked = reconnectedState
            .onPlaybackError(VideoPlaybackErrorKind.UnsupportedCodec, currentPositionMs = 61_000L)
            .onStop(currentPositionMs = 61_000L, playWhenReady = true)
        val (_, blockedPlan) = codecBlocked.onResume(currentPositionMs = 61_000L)
        assertNull("不支持的编码错误不应在回前台时死循环重试", blockedPlan)

        val src = videoScreenSource()
        assertTrue("VideoScreen 必须监听生命周期恢复流会话", src.contains("Lifecycle.Event.ON_RESUME"))
        assertTrue("VideoScreen 必须在恢复后 seekTo 原位置", src.contains("player.seekTo(plan.seekPositionMs)"))
        assertTrue("VideoScreen 必须接入 IrohRangeDataSource.Factory", src.contains("IrohRangeDataSource.Factory"))
    }

    @Test
    fun onTracksChangedClassifiesUnsupportedVideoTrackWithoutFalsePositives() {
        fun fakeTracks(
            hasVideo: Boolean,
            supportedWithinCaps: Boolean = false,
            supportedExceedingCaps: Boolean = supportedWithinCaps,
            selected: Boolean = false,
            empty: Boolean = false,
        ): Tracks {
            val mockGroups = if (empty) {
                ImmutableList.of()
            } else {
                ImmutableList.of(mockk<Tracks.Group>(relaxed = true))
            }
            return mockk {
                every { groups } returns mockGroups
                every { isEmpty } returns empty
                every { containsType(C.TRACK_TYPE_VIDEO) } returns hasVideo
                every { isTypeSupported(C.TRACK_TYPE_VIDEO) } returns supportedWithinCaps
                every { isTypeSupported(C.TRACK_TYPE_VIDEO, true) } returns supportedExceedingCaps
                every { isTypeSupported(C.TRACK_TYPE_VIDEO, false) } returns supportedWithinCaps
                every { isTypeSelected(C.TRACK_TYPE_VIDEO) } returns selected
            }
        }

        // 1) 视频轨存在但无本机解码器（FORMAT_UNSUPPORTED_TYPE）：切入 UnsupportedCodec 引导态
        val unsupportedVideoTracks = fakeTracks(
            hasVideo = true,
            supportedWithinCaps = false,
            supportedExceedingCaps = false,
            selected = false,
        )
        assertEquals(
            VideoPlaybackErrorKind.UnsupportedCodec,
            classifyTracksChangeError(unsupportedVideoTracks, Player.STATE_BUFFERING),
        )
        assertEquals(
            VideoPlaybackErrorKind.UnsupportedCodec,
            classifyTracksChangeError(unsupportedVideoTracks, Player.STATE_READY),
        )
        assertFalse(
            "STATE_READY 绝不能擦除已判定的 UnsupportedCodec 引导",
            shouldClearPlaybackErrorOnReady(
                currentError = VideoPlaybackErrorKind.UnsupportedCodec,
                tracksError = VideoPlaybackErrorKind.UnsupportedCodec,
            ),
        )

        // 2) 非空纯音轨（模拟 ProRes+PCM，Mp4Extractor 丢弃视频轨后 containsType(VIDEO) == false）：
        //    VideoScreen 仅播视频，必须在 onTracksChanged 即切入 UnsupportedCodec，避免音频播完视频黑屏
        val audioOnlyDroppedProResTracks = fakeTracks(
            hasVideo = false,
            supportedWithinCaps = false,
            supportedExceedingCaps = false,
            selected = false,
            empty = false,
        )
        assertEquals(
            "ProRes+PCM 视频轨被丢弃仅剩音轨时必须判 UnsupportedCodec",
            VideoPlaybackErrorKind.UnsupportedCodec,
            classifyTracksChangeError(audioOnlyDroppedProResTracks, Player.STATE_BUFFERING),
        )
        assertEquals(
            VideoPlaybackErrorKind.UnsupportedCodec,
            classifyTracksChangeError(audioOnlyDroppedProResTracks, Player.STATE_READY),
        )
        assertEquals(
            VideoPlaybackErrorKind.UnsupportedCodec,
            classifyTracksChangeError(audioOnlyDroppedProResTracks, Player.STATE_ENDED),
        )

        // 3) 纯视频 ProRes 轨被解封装器丢弃（Tracks.EMPTY）：
        //    加载过渡期（STATE_IDLE / STATE_BUFFERING）绝不误报；进入 STATE_READY / STATE_ENDED 必须判 UnsupportedCodec
        assertNull(
            "STATE_IDLE + Tracks.EMPTY 不得误报",
            classifyTracksChangeError(Tracks.EMPTY, Player.STATE_IDLE),
        )
        assertNull(
            "STATE_BUFFERING + Tracks.EMPTY 不得误报",
            classifyTracksChangeError(Tracks.EMPTY, Player.STATE_BUFFERING),
        )
        assertNull(
            "默认加载态 + Tracks.EMPTY 不得误报",
            classifyTracksChangeError(Tracks.EMPTY),
        )
        assertEquals(
            "STATE_READY + Tracks.EMPTY（纯视频 ProRes 轨被丢弃）必须判 UnsupportedCodec",
            VideoPlaybackErrorKind.UnsupportedCodec,
            classifyTracksChangeError(Tracks.EMPTY, Player.STATE_READY),
        )
        assertEquals(
            "STATE_ENDED + Tracks.EMPTY（纯视频 ProRes 轨被丢弃）必须判 UnsupportedCodec",
            VideoPlaybackErrorKind.UnsupportedCodec,
            classifyTracksChangeError(Tracks.EMPTY, Player.STATE_ENDED),
        )

        // 4) 4K60 / 10-bit HEVC / HDR（FORMAT_EXCEEDS_CAPABILITIES）与 isTypeSelected(VIDEO)：绝不误报
        val exceedsCaps4kHdrTracks = fakeTracks(
            hasVideo = true,
            supportedWithinCaps = false,
            supportedExceedingCaps = true,
            selected = false,
        )
        assertTrue(isVideoTrackPlayable(exceedsCaps4kHdrTracks))
        assertNull(
            "4K/HDR FORMAT_EXCEEDS_CAPABILITIES 不得误报 UnsupportedCodec",
            classifyTracksChangeError(exceedsCaps4kHdrTracks, Player.STATE_READY),
        )

        val selectedOnlyTracks = fakeTracks(
            hasVideo = true,
            supportedWithinCaps = false,
            supportedExceedingCaps = false,
            selected = true,
        )
        assertTrue(isVideoTrackPlayable(selectedOnlyTracks))
        assertNull(
            "已被 TrackSelector 选中的视频轨不得误报 UnsupportedCodec",
            classifyTracksChangeError(selectedOnlyTracks, Player.STATE_READY),
        )

        // 5) 正常可播 H.264 / HEVC 视频轨：任意状态下均不得误报 UnsupportedCodec
        val supportedVideoTracks = fakeTracks(hasVideo = true, supportedWithinCaps = true)
        assertNull("正常可播视频轨在 BUFFERING 不得误报", classifyTracksChangeError(supportedVideoTracks, Player.STATE_BUFFERING))
        assertNull("正常可播视频轨在 READY 不得误报", classifyTracksChangeError(supportedVideoTracks, Player.STATE_READY))
        assertNull("正常可播视频轨在 ENDED 不得误报", classifyTracksChangeError(supportedVideoTracks, Player.STATE_ENDED))
        assertTrue(
            "网络抖动恢复到 STATE_READY 且视频轨正常时应清除错误卡片",
            shouldClearPlaybackErrorOnReady(
                currentError = VideoPlaybackErrorKind.NetworkOrStream,
                tracksError = null,
            ),
        )
    }
}
