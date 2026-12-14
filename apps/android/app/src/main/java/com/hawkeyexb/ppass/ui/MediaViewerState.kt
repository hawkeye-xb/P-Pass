package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.cleanup.CleanupAssetEligibility
import com.hawkeyexb.ppass.proto.AssetMeta
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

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

/** `#2369` 精简日期（单行顶栏仅展示如 `12-09`，不再重复写「来自家人的手机」）。 */
internal fun viewerCompactDateText(takenAtSeconds: Long, locale: Locale = Locale.getDefault()): String =
    SimpleDateFormat("MM-dd", locale).format(Date(takenAtSeconds * 1000L))

/** `#2369` 单击照片一键切换沉浸显隐状态。 */
internal fun toggleViewerChrome(chromeVisible: Boolean): Boolean = !chromeVisible

/** 顶栏单行 48dp IconButton + 上下各 6dp 内边距 = 60dp，活跃视频播放态为播放器顶部留出等高安全内边距，避免与原生播控重叠。 */
internal const val VIEWER_TOP_CHROME_HEIGHT_DP = 60

/** 视频查看页在不同播放阶段下的顶栏/底栏可见性与播放器顶部安全内边距投影。 */
internal data class VideoViewerChromeState(
    val topChromeVisible: Boolean,
    val bottomChromeVisible: Boolean,
    val stageTopPaddingDp: Int,
)

/**
 * 活跃视频播放态（`VideoPhase.Ready`）规则：
 * 1. 自动隐藏底栏信息条（`bottomChromeVisible = false`），把底部空间 100% 让给原生 `PlayerView` 播控与进度条；
 * 2. 强制保持顶栏可见（`topChromeVisible = true`），防止从沉浸隐藏态进入播放后因播放器吞掉点击而丢失返回键与静音/`···` 菜单；
 * 3. 舞台顶部留出与顶栏等高的 `VIEWER_TOP_CHROME_HEIGHT_DP` 安全内边距，确保顶栏与播放器画面/控件零重叠。
 * 封面态/加载态保持原有单击切换沉浸态与底部信息条展示。
 */
internal fun projectVideoViewerChrome(
    chromeVisible: Boolean,
    isVideoReady: Boolean,
): VideoViewerChromeState = if (isVideoReady) {
    VideoViewerChromeState(
        topChromeVisible = true,
        bottomChromeVisible = false,
        stageTopPaddingDp = VIEWER_TOP_CHROME_HEIGHT_DP,
    )
} else {
    VideoViewerChromeState(
        topChromeVisible = chromeVisible,
        bottomChromeVisible = chromeVisible,
        stageTopPaddingDp = 0,
    )
}

/** `#2369` / `#2370` 全屏看图页「···」菜单互斥主动作投影。 */
internal sealed interface ViewerPrimaryMenuAction {
    data object SaveToGallery : ViewerPrimaryMenuAction
    data class RemoveFromPhone(val releasableBytes: Long) : ViewerPrimaryMenuAction
    data object None : ViewerPrimaryMenuAction
}

internal fun projectViewerPrimaryMenuAction(
    onLocalDevice: Boolean,
    eligibility: CleanupAssetEligibility,
    osSupported: Boolean = true,
): ViewerPrimaryMenuAction = when {
    !onLocalDevice -> ViewerPrimaryMenuAction.SaveToGallery
    osSupported && eligibility.isEligible -> ViewerPrimaryMenuAction.RemoveFromPhone(eligibility.releasableBytes)
    else -> ViewerPrimaryMenuAction.None
}

/** `#2370` 网格多选期极简「手机小图标」可见性投影：仅多选期 + 支持回收站 + L2 判定可安全移除时显示。 */
internal fun shouldShowOnDeviceRemovableBadge(
    selectionActive: Boolean,
    osSupported: Boolean,
    eligibility: CleanupAssetEligibility,
): Boolean = selectionActive && osSupported && eligibility.isEligible

/** `#2369` / `#2370` 底部 1 行极轻半透明信息条文案投影（去重占用状态 + 单一备份来源 + 轻小分辨率）。 */
internal fun buildViewerBottomInfoText(
    asset: AssetMeta,
    isMine: Boolean,
    onLocalDevice: Boolean,
    releasableBytes: Long,
    thisDeviceLabel: String,
    otherDeviceLabel: String,
    formatBytes: (Long) -> String,
    formatOnPhone: (String) -> String,
    onPhonePlain: String,
    notOnPhone: String,
    formatMoreSources: (Int) -> String,
): String {
    val statusPart = if (onLocalDevice) {
        val effectiveBytes = if (releasableBytes > 0L) releasableBytes else asset.bytes.coerceAtLeast(0L)
        if (effectiveBytes > 0L) formatOnPhone(formatBytes(effectiveBytes)) else onPhonePlain
    } else {
        notOnPhone
    }
    val detail = assetDetailInfoOf(
        asset = asset,
        isMine = isMine,
        onLocalDevice = onLocalDevice,
        thisDeviceLabel = thisDeviceLabel,
        otherDeviceLabel = otherDeviceLabel,
    )
    val parts = ArrayList<String>(3)
    parts += statusPart
    if (detail.backupSources.isNotEmpty()) {
        val joined = detail.backupSources.joinToString(" / ")
        parts += if (detail.extraSourceCount > 0) {
            "$joined ${formatMoreSources(detail.backupSources.size + detail.extraSourceCount)}"
        } else {
            joined
        }
    }
    dimensionsText(asset.width, asset.height)?.let { parts += it }
    return parts.joinToString(" · ")
}
