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

/** 第 2 层协调器向第 3 层 UI 交付的原图句柄（绝不跨层传递全尺寸解码位图）。 */
internal sealed interface OriginalHandle {
    data class LocalUri(val uri: String) : OriginalHandle
    data class CachedFile(val filePath: String, val isOversizedSlot: Boolean = false) : OriginalHandle
}

internal enum class ViewerDisplaySource {
    PREVIEW_1440,
    LOCAL_ORIGINAL,
}

internal enum class OriginalLoadPhase {
    IDLE,
    LOADING,
    READY,
}

internal enum class OriginalFailureReason {
    COMPUTER_OFFLINE,
    UNAVAILABLE,
    STORAGE_LOW_FOR_VIEW,
    STORAGE_LOW_FOR_SAVE,
    FAILED,
}

internal data class PageAssetState(
    val assetHash: String,
    val inSystemGallery: Boolean,
    val displaySource: ViewerDisplaySource,
    val originalHandle: OriginalHandle? = null,
    val loadPhase: OriginalLoadPhase = OriginalLoadPhase.IDLE,
    val lastFailure: OriginalFailureReason? = null,
)

internal data class ViewerOriginalUiProjection(
    val inSystemGallery: Boolean,
    val displaySource: ViewerDisplaySource,
    val showViewOriginalButton: Boolean,
    val isLoadingOriginal: Boolean,
    val viewOriginalEnabled: Boolean,
    val statusNoticeRes: Int?,
)

internal fun originalFailureMessageRes(reason: OriginalFailureReason): Int = when (reason) {
    OriginalFailureReason.COMPUTER_OFFLINE -> R.string.viewer_original_computer_offline
    OriginalFailureReason.UNAVAILABLE -> R.string.viewer_original_unavailable
    OriginalFailureReason.STORAGE_LOW_FOR_VIEW -> R.string.viewer_original_storage_low
    OriginalFailureReason.STORAGE_LOW_FOR_SAVE -> R.string.save_storage_low
    OriginalFailureReason.FAILED -> R.string.share_download_failed
}

internal fun viewOriginalButtonTextRes(hasKnownBytes: Boolean): Int =
    if (hasKnownBytes) R.string.viewer_view_original else R.string.viewer_view_original_plain

/**
 * 双状态正交四态纯投影：
 * 1. 相册有效持有 (`inSystemGallery=true`, `LOCAL_ORIGINAL`) -> 徽章「本机与电脑」、自动高清、隐藏「查看原图」；
 * 2. 相册无但桶 4 命中 (`inSystemGallery=false`, `LOCAL_ORIGINAL`) -> 徽章「仅在电脑」、自动高清、隐藏「查看原图」；
 * 3. 相册与桶 4 均未命中 (`inSystemGallery=false`, `PREVIEW_1440`) -> 徽章「仅在电脑」、1440 底图、显示「查看原图」；
 * 4. 曾存回后被删/进回收站/涂改 -> `inSystemGallery` 自动回落 `false`，命中桶 4 走态 2、未命中走态 3。
 */
internal fun projectViewerOriginalState(
    state: PageAssetState,
    actionBusy: Boolean = false,
): ViewerOriginalUiProjection {
    val isLoading = state.loadPhase == OriginalLoadPhase.LOADING
    val showViewButton = !state.inSystemGallery && state.displaySource == ViewerDisplaySource.PREVIEW_1440
    return ViewerOriginalUiProjection(
        inSystemGallery = state.inSystemGallery,
        displaySource = state.displaySource,
        showViewOriginalButton = showViewButton,
        isLoadingOriginal = isLoading,
        viewOriginalEnabled = !actionBusy && !isLoading,
        statusNoticeRes = when {
            isLoading -> R.string.viewer_loading_original
            state.lastFailure != null -> originalFailureMessageRes(state.lastFailure)
            else -> null
        },
    )
}

internal fun mergeProbedPageAssetState(
    current: PageAssetState,
    probed: PageAssetState,
): PageAssetState = if (current.loadPhase == OriginalLoadPhase.LOADING) {
    current.copy(inSystemGallery = probed.inSystemGallery)
} else {
    probed.copy(
        lastFailure = current.lastFailure.takeIf { !probed.inSystemGallery && probed.originalHandle == null },
    )
}

internal fun shouldDecodeOriginalBase(
    isActivePage: Boolean,
    originalHandle: OriginalHandle?,
    stageWidthPx: Int,
    stageHeightPx: Int,
): Boolean = isActivePage && originalHandle != null && stageWidthPx > 0 && stageHeightPx > 0
