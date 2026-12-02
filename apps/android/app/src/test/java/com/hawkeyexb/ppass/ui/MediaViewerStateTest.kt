package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.proto.AssetMeta
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class MediaViewerStateTest {
    private val assets = listOf(
        AssetMeta(hash = "photo-a", mediaType = "photo"),
        AssetMeta(hash = "video-b", mediaType = "video"),
        AssetMeta(hash = "photo-c", mediaType = "photo"),
    )

    @Test
    fun opensAtTheTappedAssetAndKeepsTheVisibleSequence() {
        val session = MediaViewerSession.open(assets, "video-b")

        assertNotNull(session)
        assertEquals(1, session!!.initialPage)
        assertEquals("video-b", session.assets[session.initialPage].hash)
        assertEquals(listOf("photo-a", "video-b", "photo-c"), session.assets.map { it.hash })
    }

    @Test
    fun missingTappedAssetDoesNotOpenAStaleViewer() {
        assertEquals(null, MediaViewerSession.open(assets, "no-longer-in-timeline"))
    }

    @Test
    fun systemBackClosesAnOpenViewerButDelegatesAtTheRoot() {
        assertEquals(ViewerBackAction.CloseViewer, viewerBackAction(viewerOpen = true))
        assertEquals(ViewerBackAction.DelegateToSystem, viewerBackAction(viewerOpen = false))
    }

    @Test
    fun pullToDismissOnlyActivatesAtMinimumZoom() {
        assertTrue("未缩放且超过阈值应关闭", canDismissFromPull(zoomFraction = 0f, dragPx = 96f, thresholdPx = 96f))
        assertFalse("缩放后下拉只能平移图片，不得关闭查看器", canDismissFromPull(zoomFraction = 0.01f, dragPx = 200f, thresholdPx = 96f))
        assertFalse("下拉未到阈值不得误关闭", canDismissFromPull(zoomFraction = 0f, dragPx = 95f, thresholdPx = 96f))
    }

    /**
     * #2256：查看器视频/大图舞台左右贴边（0dp）撑满全宽、不做圆角裁切，顶底操作栏保留 16dp 水平安全边距。
     * 反证：若把外层 Column 退回 `.padding(16.dp)`（等价于 stageHorizontalPaddingDp = 16），
     * 390dp 屏宽下舞台可用宽会被压回 358dp，本测试必红。
     */
    @Test
    fun viewerStageIsEdgeToEdgeWhileChromeKeeps16DpInset() {
        val spec = VIEWER_STAGE_LAYOUT
        assertEquals("媒体舞台左右必须贴边（0dp）", 0, spec.stageHorizontalPaddingDp)
        assertEquals("全幅媒体舞台不得裁切圆角", 0, spec.stageCornerRadiusDp)
        assertEquals("顶底操作与元信息栏必须保留 16dp 水平边距", 16, spec.chromeHorizontalPaddingDp)
        assertEquals("查看器上下外边距保持 16dp", 16, spec.chromeVerticalPaddingDp)
        assertEquals("390dp 竖屏下视频与照片舞台必须撑满 390dp", 390, spec.stageWidthDp(390))
        assertEquals("390dp 竖屏下顶底操作栏宽必须为 358dp", 358, spec.chromeWidthDp(390))

        val legacyPaddedStage = spec.copy(stageHorizontalPaddingDp = 16)
        assertEquals("对照组：旧版外层 padding(16.dp) 会把 390dp 舞台压窄到 358dp", 358, legacyPaddedStage.stageWidthDp(390))
        assertTrue("修复后舞台必须比旧版更宽", spec.stageWidthDp(390) > legacyPaddedStage.stageWidthDp(390))
    }

    @Test
    fun photosScreenWiresSystemBackBeforeThePager() {
        val source = File("src/main/java/com/hawkeyexb/ppass/ui/PhotosScreen.kt").readText()

        assertTrue("查看器必须接管 Android 系统返回", source.contains("BackHandler"))
        assertTrue("查看器必须使用官方 HorizontalPager 翻页", source.contains("HorizontalPager"))
        assertTrue("点击网格项必须以当前过滤后的页序打开", source.contains("MediaViewerSession.open(shown, asset.hash)"))
        assertTrue("图片页必须使用成熟缩放手势层", source.contains(".zoomable("))
        assertTrue("下拉关闭必须由专门的纵向手势处理", source.contains("detectVerticalDragGestures"))
        assertTrue("缩放后下拉不得误关闭", source.contains("canDismissFromPull("))

        val build = File("build.gradle.kts").readText()
        assertTrue("图片手势库必须显式声明版本", build.contains("me.saket.telephoto:zoomable:0.19.0"))
    }
}
