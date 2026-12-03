package com.hawkeyexb.ppass.ui

import androidx.media3.common.PlaybackException
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.transport.VideoRangeReader
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.w3c.dom.Element

class LivePhotoMotionTest {

    @Before fun quietLog() { PLog.sink = PLog.Sink { _, _, _ -> } }
    @After fun resetLog() { PLog.resetSink() }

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

    private fun fakeReader(totalSize: Long): Pair<VideoRangeReader, () -> Boolean> {
        var closed = false
        val reader = object : VideoRangeReader {
            override val totalSize: Long = totalSize
            override fun readRange(offset: Long, length: Int): ByteArray = ByteArray(0)
            override fun cancel() = Unit
            override fun close() {
                closed = true
            }
        }
        return reader to { closed }
    }

    @Test
    fun gridLiveBadgeShowsOnlyForNonVideoAssetsWithValidMotionClip() {
        val photo = AssetMeta(hash = "p1".repeat(32), mediaType = "photo")
        val video = AssetMeta(hash = "v1".repeat(32), mediaType = "video", durationMs = 2_000L)
        val motionClip = MotionClipRef(
            blobHash = "p1".repeat(32),
            offset = 4_096L,
            length = 512_000L,
            kind = "motion_photo",
        )
        val liveClip = MotionClipRef(
            blobHash = "m1".repeat(32),
            offset = 0L,
            length = 1_200_000L,
            kind = "live_photo",
        )

        // motionClip == null 时绝不显示角标
        assertFalse(shouldShowLiveBadge(photo, null))
        assertNull(resolveMotionClip(photo, rawMotionClip = null))

        // 视频条目即使携带 motionClip 也不显示 LIVE 角标
        assertFalse(shouldShowLiveBadge(video, motionClip))
        assertNull(resolveMotionClip(video, rawMotionClip = motionClip))

        // 非法参数（空 hash / 负 offset / 非正 length / 空 kind）一律归一为 null，不显示假 LIVE
        assertFalse(shouldShowLiveBadge(photo, motionClip.copy(blobHash = "  ")))
        assertFalse(shouldShowLiveBadge(photo, motionClip.copy(offset = -1L)))
        assertFalse(shouldShowLiveBadge(photo, motionClip.copy(length = 0L)))
        assertFalse(shouldShowLiveBadge(photo, motionClip.copy(kind = "")))

        // Android motion_photo (offset > 0) 与 iPhone live_photo (offset == 0) 均显示角标并构造正确区间
        assertTrue(shouldShowLiveBadge(photo, motionClip))
        assertEquals(4_096L to 516_096L, motionClipSliceSpec(motionClip).let { it.offset to it.endExclusive })

        assertTrue(shouldShowLiveBadge(photo, liveClip))
        assertEquals(0L to 1_200_000L, motionClipSliceSpec(liveClip).let { it.offset to it.endExclusive })
    }

    @Test
    fun motionClipSourceResolvesMotionPhotoOffsetAndLivePhotoZeroOffsetAndRejectsTruncatedBlobs() = runBlocking {
        val photo = AssetMeta(hash = "a1".repeat(32), mediaType = "photo")
        val motionClip = MotionClipRef(
            blobHash = photo.hash,
            offset = 2_000_000L,
            length = 800_000L,
            kind = "motion_photo",
        )
        val liveClip = MotionClipRef(
            blobHash = "b2".repeat(32),
            offset = 0L,
            length = 1_500_000L,
            kind = "live_photo",
        )

        // 1) Android motion_photo (offset > 0) 优先直读本机匹配原图 URI（带完整 offset/length）
        val localRes = openMotionClipSource(
            asset = photo,
            clip = motionClip,
            isMine = true,
            localVideoUri = { _, _ -> "content://media/external/images/media/77" },
            openRangeReader = { error("命中本机原图时不应开远端流") },
        )
        assertTrue(localRes is LivePhotoOpenResult.Ready)
        val localSrc = (localRes as LivePhotoOpenResult.Ready).source as LivePhotoSource.LocalUri
        assertEquals(2_000_000L, localSrc.slice.offset)
        assertEquals(800_000L, localSrc.slice.length)

        // 2) iPhone live_photo (offset == 0) blobHash != asset.hash，走远端独立流，不得误用静图本机 URI
        val (liveReader, _) = fakeReader(1_500_000L)
        val liveRes = openMotionClipSource(
            asset = photo,
            clip = liveClip,
            isMine = true,
            localVideoUri = { _, _ -> "content://media/external/images/media/77" },
            openRangeReader = { liveReader },
        )
        assertTrue(liveRes is LivePhotoOpenResult.Ready)
        val liveSrc = (liveRes as LivePhotoOpenResult.Ready).source as LivePhotoSource.Stream
        assertEquals(liveClip.blobHash, liveSrc.hash)
        assertEquals(0L, liveSrc.slice.offset)
        assertEquals(1_500_000L, liveSrc.slice.length)

        // 3) 远端 blob 长度小于 offset + length 时，关闭 reader 并回 Unavailable（防假 LIVE 黑屏）
        val (shortReader, isShortClosed) = fakeReader(2_500_000L) // 需要 >= 2_800_000
        val truncatedRes = openMotionClipSource(
            asset = photo,
            clip = motionClip,
            isMine = false,
            localVideoUri = { _, _ -> null },
            openRangeReader = { shortReader },
        )
        assertEquals(LivePhotoOpenResult.Unavailable, truncatedRes)
        assertTrue("截断流必须立即关闭 reader", isShortClosed())
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun controllerStartsMutedAndResetsImmediatelyOnEndErrorUnavailableOrPageSwitch() = runTest {
        val clip = MotionClipRef(
            blobHash = "c3".repeat(32),
            offset = 1024L,
            length = 64_000L,
            kind = "motion_photo",
        )
        val (reader, _) = fakeReader(100_000L)
        val source = LivePhotoSource.Stream(
            hash = clip.blobHash,
            slice = motionClipSliceSpec(clip),
            initialReader = reader,
        )

        // 1) 默认静音起播 + 首帧未到前保持 firstFrameRendered=false（静图遮罩不黑屏）+ 播放结束立即复位 Still
        val controller = LivePhotoPlaybackController(clip = clip) {
            LivePhotoOpenResult.Ready(source)
        }
        assertEquals(LivePhotoPhase.Still, controller.phase.value)
        controller.play()
        val playing = controller.phase.value as LivePhotoPhase.Playing
        assertTrue("#156: LIVE 动态片段必须默认静音起播", playing.muted)
        assertEquals(0f, videoVolumeForMuteState(playing.muted), 0f)
        assertFalse(playing.firstFrameRendered)

        controller.onFirstFrameRendered(videoWidth = 1080, videoHeight = 1440)
        assertTrue((controller.phase.value as LivePhotoPhase.Playing).firstFrameRendered)

        controller.onPlaybackEnded()
        assertEquals("播放结束必须立即复位为静图", LivePhotoPhase.Still, controller.phase.value)
        assertNull("正常播完不弹错误提示", controller.noticeRes.value)

        // 2) 0x0 无效首帧（缺少解码器假黑框）与编码错误必须立即复位 Still 并提示不可直接解码
        controller.play()
        controller.onFirstFrameRendered(videoWidth = 0, videoHeight = 0)
        assertEquals(LivePhotoPhase.Still, controller.phase.value)
        assertEquals(R.string.video_unsupported_codec, controller.noticeRes.value)

        controller.play()
        controller.onPlaybackError(VideoPlaybackErrorKind.NetworkOrStream)
        assertEquals(LivePhotoPhase.Still, controller.phase.value)
        assertEquals(R.string.live_photo_failed, controller.noticeRes.value)

        // 3) 不可用（例如 range reader 暂未就绪或离线）立即复位 Still 并展示友好双语提示
        val unavailCtrl = LivePhotoPlaybackController(clip = clip) { LivePhotoOpenResult.Unavailable }
        unavailCtrl.play()
        assertEquals(LivePhotoPhase.Still, unavailCtrl.phase.value)
        assertEquals(R.string.live_photo_unavailable, unavailCtrl.noticeRes.value)

        // 4) 加载过程中用户左右滑切换条目：必须立即复位 Still，且迟到返回的 reader 被立即关闭不泄漏
        val gate = CompletableDeferred<LivePhotoOpenResult>()
        val (lateReader, isLateClosed) = fakeReader(100_000L)
        val lateCtrl = LivePhotoPlaybackController(clip = clip) { gate.await() }
        val job = launch(UnconfinedTestDispatcher(testScheduler)) { lateCtrl.play() }
        assertEquals(LivePhotoPhase.Loading, lateCtrl.phase.value)

        lateCtrl.onPageInactive()
        assertEquals("切页必须立即复位为静图", LivePhotoPhase.Still, lateCtrl.phase.value)

        gate.complete(
            LivePhotoOpenResult.Ready(
                LivePhotoSource.Stream(clip.blobHash, motionClipSliceSpec(clip), lateReader),
            ),
        )
        job.join()
        assertEquals("切页后迟到的结果不得重新进入 Playing", LivePhotoPhase.Still, lateCtrl.phase.value)
        assertTrue("切页后迟到的 reader 必须立即关闭释放", isLateClosed())
    }

    @Test
    fun uiWiringAndBilingualStringsFollowM25AndArchRules() {
        val photosSrc = File("src/main/java/com/hawkeyexb/ppass/ui/PhotosScreen.kt").readText()
        val albumsSrc = File("src/main/java/com/hawkeyexb/ppass/ui/AlbumsScreen.kt").readText()
        val liveSrc = File("src/main/java/com/hawkeyexb/ppass/ui/LivePhotoMotion.kt").readText()

        assertTrue("网格单元必须在左下角渲染 LIVE 角标", albumsSrc.contains("LivePhotoGridBadge(Modifier.align(Alignment.BottomStart)"))
        assertTrue("全屏照片页必须接入顶部 LIVE 开关", photosSrc.contains("LivePhotoViewerToggle("))
        assertTrue("全屏照片页必须接入长按静音回放", photosSrc.contains("onLongClick = if (resolvedClip != null)"))
        assertTrue("Pager 切页必须重置非当前页 LIVE 状态", photosSrc.contains("liveController.onPageInactive()"))
        assertTrue("LivePhotoPlayer 必须绑定 DisposableEffect 释放", liveSrc.contains("player.release()"))
        assertTrue("LivePhotoPlayer 必须设置默认静音音量", liveSrc.contains("volume = videoVolumeForMuteState(muted)"))

        // 双语 strings_android_only.xml 同步校验
        for (key in listOf("live_photo_badge", "live_photo_play", "live_photo_stop", "live_photo_unavailable", "live_photo_failed")) {
            assertTrue("en missing $key", androidOnlyStringValue("values", key).isNotEmpty())
            assertTrue("zh missing $key", androidOnlyStringValue("values-zh", key).isNotEmpty())
        }
        assertEquals("LIVE", androidOnlyStringValue("values", "live_photo_badge"))
        assertEquals("LIVE", androidOnlyStringValue("values-zh", "live_photo_badge"))
    }
}
