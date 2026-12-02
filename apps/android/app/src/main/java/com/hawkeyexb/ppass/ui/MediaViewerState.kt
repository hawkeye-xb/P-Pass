package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.proto.AssetMeta

internal data class MediaViewerSession(
    val assets: List<AssetMeta>,
    val initialPage: Int,
) {
    init {
        require(assets.isNotEmpty()) { "media viewer requires at least one asset" }
        require(initialPage in assets.indices) { "initial page must point at an asset" }
    }

    companion object {
        fun open(assets: List<AssetMeta>, tappedHash: String): MediaViewerSession? {
            val initialPage = assets.indexOfFirst { it.hash == tappedHash }
            return initialPage.takeIf { it >= 0 }?.let { MediaViewerSession(assets, it) }
        }
    }
}

internal enum class ViewerBackAction { CloseViewer, DelegateToSystem }

internal fun viewerBackAction(viewerOpen: Boolean): ViewerBackAction =
    if (viewerOpen) ViewerBackAction.CloseViewer else ViewerBackAction.DelegateToSystem

internal fun canDismissFromPull(zoomFraction: Float, dragPx: Float, thresholdPx: Float): Boolean =
    zoomFraction <= 0f && dragPx >= thresholdPx

internal const val VIEWER_PREFETCH_NEIGHBOUR_PAGES = 1

internal data class ViewerChromeSpec(
    val closeDescriptionRes: Int = R.string.back,
    val actionsEnabled: Boolean,
    val minActionHeightDp: Int = 44,
)

internal fun viewerChromeSpecOf(busy: Boolean): ViewerChromeSpec =
    ViewerChromeSpec(actionsEnabled = !busy)

/**
 * 查看器画幅布局规格（#2256）：顶栏、归因/元信息与底部操作栏保留 16dp 水平边距，
 * 中间视频播放器 / 封面 / 大图舞台左右贴边（0dp）撑满可用宽度，不对全幅画面做圆角裁切。
 */
internal data class ViewerStageLayoutSpec(
    val chromeHorizontalPaddingDp: Int = 16,
    val chromeVerticalPaddingDp: Int = 16,
    val stageHorizontalPaddingDp: Int = 0,
    val stageCornerRadiusDp: Int = 0,
) {
    fun stageWidthDp(containerWidthDp: Int): Int =
        (containerWidthDp - stageHorizontalPaddingDp * 2).coerceAtLeast(0)

    fun chromeWidthDp(containerWidthDp: Int): Int =
        (containerWidthDp - chromeHorizontalPaddingDp * 2).coerceAtLeast(0)
}

internal val VIEWER_STAGE_LAYOUT = ViewerStageLayoutSpec()
