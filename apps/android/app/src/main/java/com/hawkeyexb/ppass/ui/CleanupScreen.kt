// #1732 / #2367：手机端安全释放空间界面（L4 薄 UI 投影，暖纸大数字设计语言；系统确认框经 ActivityResult 拉起）。
package com.hawkeyexb.ppass.ui

import android.app.Activity
import android.content.Context
import android.graphics.Bitmap
import android.text.format.Formatter
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.StringRes
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Favorite
import androidx.compose.material.icons.outlined.Info
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.AppOriginalServices
import com.hawkeyexb.ppass.backup.LocalFirstLoader
import com.hawkeyexb.ppass.backup.LocalFirstOriginals
import com.hawkeyexb.ppass.backup.cleanup.CleanupCandidate
import com.hawkeyexb.ppass.backup.cleanup.CleanupController
import com.hawkeyexb.ppass.backup.cleanup.CleanupFailure
import com.hawkeyexb.ppass.backup.cleanup.CleanupFilter
import com.hawkeyexb.ppass.backup.cleanup.CleanupRetention
import com.hawkeyexb.ppass.backup.cleanup.CleanupService
import com.hawkeyexb.ppass.backup.cleanup.CleanupUiState
import com.hawkeyexb.ppass.backup.cleanup.observeMediaStoreChanges
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.ThumbSize
import com.hawkeyexb.ppass.transport.DaemonClient
import com.hawkeyexb.ppass.transport.Pairing

/** 主按钮统一使用 P-Pass 墨黑主色（PPColor.Ink），绝不使用报错红（PPColor.Act）。 */
internal val CLEANUP_PRIMARY_BUTTON_CONTAINER_COLOR: Color = PPColor.Ink
internal val CLEANUP_PRIMARY_BUTTON_CONTENT_COLOR: Color = PPColor.Paper

/**
 * 释放空间路由：负责构造服务/控制器，监听系统图库变更触发增量刷新，并把系统回收站 `IntentSender`
 * 交给 `StartIntentSenderForResult`；界面本身只做纯状态投影。
 */
@Composable
internal fun CleanupRoute(
    context: Context,
    client: DaemonClient,
    pairing: Pairing,
    filter: CleanupFilter,
    loader: TimelineLoader?,
    onClose: () -> Unit,
    onReleased: () -> Unit,
) {
    val appContext = context.applicationContext
    val scope = rememberCoroutineScope()
    val service = remember(client, pairing.pairingId) {
        CleanupService(
            context = appContext,
            client = client,
            pairing = pairing,
            localLibrary = AppOriginalServices.localLibrary(appContext),
            savedStore = AppOriginalServices.savedStore(appContext),
        )
    }
    val controller = remember(service, filter) { CleanupController(service, scope, filter) }
    LaunchedEffect(controller) { controller.load() }
    DisposableEffect(appContext, controller) {
        val observer = observeMediaStoreChanges(appContext) {
            controller.refreshPoolSilently()
        }
        onDispose { observer.close() }
    }

    val state by controller.state.collectAsState()
    val pending by controller.pendingLaunch.collectAsState()
    val launcher = rememberLauncherForActivityResult(
        ActivityResultContracts.StartIntentSenderForResult(),
    ) { result ->
        controller.onTrashResult(result.resultCode == Activity.RESULT_OK)
    }
    LaunchedEffect(pending) {
        val next = pending ?: return@LaunchedEffect
        runCatching {
            launcher.launch(IntentSenderRequest.Builder(next.sender).build())
        }.onFailure { controller.onTrashLaunchFailed(it) }
    }
    LaunchedEffect(state) {
        if (state is CleanupUiState.Done) onReleased()
    }

    var showingReviewList by remember { mutableStateOf(false) }
    LaunchedEffect(state) {
        if (state !is CleanupUiState.Preview) {
            showingReviewList = false
        }
    }

    BackHandler {
        if (showingReviewList) {
            showingReviewList = false
        } else {
            controller.cancelWork()
            onClose()
        }
    }

    val preview = state as? CleanupUiState.Preview
    if (showingReviewList && preview != null) {
        CleanupReviewListScreen(
            state = preview,
            loader = loader,
            onBack = { showingReviewList = false },
            onToggleCandidate = controller::toggleSelection,
            onSelectAll = controller::selectAll,
            onDeselectAll = controller::deselectAll,
        )
    } else {
        CleanupScreen(
            state = state,
            onClose = {
                controller.cancelWork()
                onClose()
            },
            onRetry = controller::load,
            onRetention = controller::setRetention,
            onToggleFavorites = controller::setProtectFavorites,
            onOpenReviewList = { showingReviewList = true },
            onStartRelease = controller::startRelease,
            onConfirmPartial = controller::confirmPartial,
            onDismissPartial = controller::dismissPartial,
            onDismissCancelledNotice = controller::dismissCancelledNotice,
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun CleanupScreen(
    state: CleanupUiState,
    onClose: () -> Unit,
    onRetry: () -> Unit,
    onRetention: (CleanupRetention) -> Unit,
    onToggleFavorites: (Boolean) -> Unit,
    onOpenReviewList: () -> Unit,
    onStartRelease: () -> Unit,
    onConfirmPartial: () -> Unit,
    onDismissPartial: () -> Unit,
    onDismissCancelledNotice: () -> Unit = {},
) {
    val snackbarHostState = remember { SnackbarHostState() }
    val cancelledMessage = stringResource(R.string.cleanup_cancelled_notice)
    val showCancelledNotice = (state as? CleanupUiState.Preview)?.cancelledNotice == true
    LaunchedEffect(showCancelledNotice) {
        if (showCancelledNotice) {
            onDismissCancelledNotice()
            snackbarHostState.showSnackbar(cancelledMessage)
        }
    }

    Scaffold(
        containerColor = PPColor.Paper,
        snackbarHost = { SnackbarHost(hostState = snackbarHostState) },
        topBar = {
            TopAppBar(
                title = {
                    Text(
                        text = stringResource(R.string.cleanup_title),
                        style = MaterialTheme.typography.titleMedium,
                        modifier = Modifier.semantics { heading() },
                    )
                },
                navigationIcon = {
                    IconButton(onClick = onClose, modifier = Modifier.testTag("cleanup_back")) {
                        Icon(
                            imageVector = Icons.AutoMirrored.Filled.ArrowBack,
                            contentDescription = stringResource(R.string.back),
                            tint = PPColor.Ink,
                        )
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = PPColor.Paper,
                    titleContentColor = PPColor.Ink,
                    navigationIconContentColor = PPColor.Ink,
                ),
            )
        },
    ) { innerPadding ->
        Column(Modifier.fillMaxSize().padding(innerPadding)) {
            when (state) {
                CleanupUiState.Loading -> CleanupCentered {
                    CircularProgressIndicator(color = PPColor.Ink)
                    Spacer(Modifier.height(14.dp))
                    Text(
                        text = stringResource(R.string.cleanup_loading),
                        style = MaterialTheme.typography.bodyMedium,
                        color = PPColor.Ink60,
                    )
                }

                is CleanupUiState.Failed -> CleanupFailed(state, onRetry, onClose)

                is CleanupUiState.Empty -> CleanupOverview(
                    retention = state.retention,
                    protectFavorites = state.protectFavorites,
                    eligibleCount = 0,
                    selectedCount = 0,
                    selectedBytes = 0L,
                    protectedCount = state.protectedByAge + state.protectedByFavorite,
                    verifying = false,
                    verifyDone = 0,
                    verifyTotal = 0,
                    onRetention = onRetention,
                    onToggleFavorites = onToggleFavorites,
                    onOpenReviewList = onOpenReviewList,
                    onStartRelease = onStartRelease,
                )

                is CleanupUiState.Preview -> CleanupOverview(
                    retention = state.retention,
                    protectFavorites = state.protectFavorites,
                    eligibleCount = state.all.size,
                    selectedCount = state.selected.size,
                    selectedBytes = state.selectedBytes,
                    protectedCount = state.protectedByAge + state.protectedByFavorite,
                    verifying = state.verifying,
                    verifyDone = state.verifyDone,
                    verifyTotal = state.verifyTotal,
                    onRetention = onRetention,
                    onToggleFavorites = onToggleFavorites,
                    onOpenReviewList = onOpenReviewList,
                    onStartRelease = onStartRelease,
                )

                is CleanupUiState.PartialConfirm -> AlertDialog(
                    onDismissRequest = onDismissPartial,
                    title = { Text(stringResource(R.string.cleanup_partial_title)) },
                    text = {
                        Text(
                            pluralStringResource(
                                R.plurals.cleanup_partial_body,
                                state.skipped,
                                state.skipped,
                                state.verified.size,
                                Formatter.formatShortFileSize(LocalContext.current, state.verified.sumOf { it.bytes }),
                            ),
                        )
                    },
                    confirmButton = {
                        TextButton(onClick = onConfirmPartial, modifier = Modifier.testTag("cleanup_partial_confirm")) {
                            Text(stringResource(R.string.cleanup_partial_confirm), color = PPColor.Ink)
                        }
                    },
                    dismissButton = {
                        TextButton(onClick = onDismissPartial) {
                            Text(stringResource(R.string.cancel), color = PPColor.Ink60)
                        }
                    },
                )

                is CleanupUiState.Releasing -> CleanupReleasing(state)

                is CleanupUiState.Done -> CleanupDone(state, onClose)
            }
        }
    }
}

/** 二级可点入待释放照片清单（保留逐张取消勾选与全选/全不选，返回主页后大数字与底部按钮 0ms 更新）。 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun CleanupReviewListScreen(
    state: CleanupUiState.Preview,
    loader: TimelineLoader?,
    onBack: () -> Unit,
    onToggleCandidate: (Long) -> Unit,
    onSelectAll: () -> Unit,
    onDeselectAll: () -> Unit,
) {
    val context = LocalContext.current
    val localOriginals = remember(context) { AppOriginalServices.localOriginals(context.applicationContext) }
    val localMedia = rememberLocalSourceLoader(loader, context)
    val allSelected = state.all.isNotEmpty() && state.selected.size == state.all.size
    Scaffold(
        containerColor = PPColor.Paper,
        topBar = {
            TopAppBar(
                title = {
                    Text(
                        text = stringResource(R.string.cleanup_review_list_title),
                        style = MaterialTheme.typography.titleMedium,
                        modifier = Modifier.semantics { heading() },
                    )
                },
                navigationIcon = {
                    IconButton(onClick = onBack, modifier = Modifier.testTag("cleanup_review_back")) {
                        Icon(
                            imageVector = Icons.AutoMirrored.Filled.ArrowBack,
                            contentDescription = stringResource(R.string.back),
                            tint = PPColor.Ink,
                        )
                    }
                },
                actions = {
                    TextButton(
                        onClick = { if (allSelected) onDeselectAll() else onSelectAll() },
                        enabled = !state.verifying,
                        modifier = Modifier.testTag("cleanup_review_toggle_all"),
                    ) {
                        Text(
                            text = stringResource(
                                if (allSelected) R.string.cleanup_deselect_all else R.string.cleanup_select_all,
                            ),
                            style = MaterialTheme.typography.labelLarge,
                            color = PPColor.Ink,
                        )
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = PPColor.Paper,
                    titleContentColor = PPColor.Ink,
                    navigationIconContentColor = PPColor.Ink,
                ),
            )
        },
    ) { innerPadding ->
        Column(Modifier.fillMaxSize().padding(innerPadding)) {
            Text(
                text = pluralStringResource(
                    R.plurals.cleanup_summary_n,
                    state.selected.size,
                    state.selected.size,
                    state.all.size,
                    Formatter.formatShortFileSize(context, state.selectedBytes),
                ),
                style = MaterialTheme.typography.bodyMedium,
                color = PPColor.Ink60,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = PPSize.PageGutter, vertical = 6.dp)
                    .semantics { liveRegion = LiveRegionMode.Polite },
            )
            LazyVerticalGrid(
                columns = GridCells.Fixed(3),
                modifier = Modifier.fillMaxWidth().weight(1f).padding(horizontal = PPSize.PageGutter),
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp),
                contentPadding = PaddingValues(vertical = 8.dp),
            ) {
                items(state.all, key = { it.mediaId }) { candidate ->
                    val selected = candidate.mediaId in state.selected
                    CleanupThumbCell(
                        candidate = candidate,
                        selected = selected,
                        localOriginals = localOriginals,
                        localMedia = localMedia,
                        onToggle = {
                            if (!state.verifying) {
                                onToggleCandidate(candidate.mediaId)
                            }
                        },
                    )
                }
            }
        }
    }
}

/**
 * 释放页主页（Preview 与 Empty 共用同一暖纸结论布局，切换释放范围 0ms 原地刷新不闪屏）：
 * 1) 顶部结论卡（1 个收敛容量数字 + 1 行精简副文，绝不重复念容量）；
 * 2) 正向「释放范围」筛选卡（Material 3 原生分段控件 7天前 / 30天前 / 90天前 / 全部 + 保护个人收藏开关）；
 * 3) 二级可点入清单行（「查看将释放的 X 张照片 ›」）；
 * 4) 克制脚注；
 * 5) 吸底固定墨黑主按钮（「释放 X MB」）。
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun CleanupOverview(
    retention: CleanupRetention,
    protectFavorites: Boolean,
    eligibleCount: Int,
    selectedCount: Int,
    selectedBytes: Long,
    protectedCount: Int,
    verifying: Boolean,
    verifyDone: Int,
    verifyTotal: Int,
    onRetention: (CleanupRetention) -> Unit,
    onToggleFavorites: (Boolean) -> Unit,
    onOpenReviewList: () -> Unit,
    onStartRelease: () -> Unit,
) {
    val context = LocalContext.current
    val formattedSize = Formatter.formatShortFileSize(context, selectedBytes)

    Column(Modifier.fillMaxSize()) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = PPSize.PageGutter, vertical = 14.dp),
            verticalArrangement = Arrangement.spacedBy(18.dp),
        ) {
            // 1. 顶部结论卡（单数字 + 1 行精简副文，不重复报容量）
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(PPSize.RadiusCard))
                    .background(PPColor.Linen)
                    .padding(20.dp)
                    .testTag("cleanup_hero_card"),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                when {
                    eligibleCount == 0 -> {
                        Text(
                            text = stringResource(R.string.cleanup_empty_title),
                            style = MaterialTheme.typography.headlineSmall,
                            color = PPColor.Ink,
                            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                        )
                        Text(
                            text = if (protectedCount > 0) {
                                pluralStringResource(R.plurals.cleanup_protected_n, protectedCount, protectedCount)
                            } else {
                                stringResource(R.string.cleanup_empty_hint)
                            },
                            style = MaterialTheme.typography.bodyMedium,
                            color = PPColor.Ink60,
                        )
                    }

                    selectedCount == 0 -> {
                        Text(
                            text = stringResource(R.string.cleanup_none_selected_title),
                            style = MaterialTheme.typography.headlineSmall,
                            color = PPColor.Ink,
                            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                        )
                        Text(
                            text = stringResource(R.string.cleanup_none_selected_hint),
                            style = MaterialTheme.typography.bodyMedium,
                            color = PPColor.Ink60,
                        )
                    }

                    else -> {
                        Text(
                            text = formattedSize,
                            style = MaterialTheme.typography.headlineLarge.copy(fontFamily = PPFont.Serif),
                            color = PPColor.Ink,
                            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                        )
                        Text(
                            text = pluralStringResource(
                                R.plurals.cleanup_hero_subtitle_n,
                                selectedCount,
                                selectedCount,
                            ),
                            style = MaterialTheme.typography.bodyMedium,
                            color = PPColor.Ink60,
                        )
                    }
                }
            }

            // 2. 正向「释放范围」筛选卡（Material 3 原生分段控件，0ms 纯内存切换，空态亦保持可切换）
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(PPSize.RadiusCard))
                    .background(PPColor.Linen)
                    .padding(20.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Text(
                    text = stringResource(R.string.cleanup_retention_title),
                    style = MaterialTheme.typography.labelMedium,
                    color = PPColor.Ink60,
                )
                SingleChoiceSegmentedButtonRow(
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(IntrinsicSize.Min)
                        .testTag("cleanup_retention_segmented"),
                ) {
                    val segmentColors = SegmentedButtonDefaults.colors(
                        activeContainerColor = PPColor.Ink,
                        activeContentColor = PPColor.Paper,
                        activeBorderColor = PPColor.BorderStrong,
                        inactiveContainerColor = PPColor.Paper,
                        inactiveContentColor = PPColor.Ink,
                        inactiveBorderColor = PPColor.BorderStrong,
                    )
                    val options = CleanupRetention.DISPLAY_ORDER
                    options.forEachIndexed { index, option ->
                        SegmentedButton(
                            selected = retention == option,
                            onClick = { onRetention(option) },
                            shape = SegmentedButtonDefaults.itemShape(index = index, count = options.size),
                            modifier = Modifier
                                .fillMaxHeight()
                                .heightIn(min = 44.dp)
                                .testTag("cleanup_retention_${option.name.lowercase()}"),
                            colors = segmentColors,
                            icon = {},
                            label = {
                                Text(
                                    text = stringResource(cleanupRetentionLabelRes(option)),
                                    style = MaterialTheme.typography.labelMedium,
                                    textAlign = TextAlign.Center,
                                    maxLines = 1,
                                    softWrap = false,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            },
                        )
                    }
                }
                HorizontalDivider(color = PPColor.Divider)
                Row(
                    Modifier.fillMaxWidth().heightIn(min = PPSize.TapMin),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        text = stringResource(R.string.cleanup_protect_favorites),
                        style = MaterialTheme.typography.bodyLarge,
                        color = PPColor.Ink,
                        modifier = Modifier.weight(1f),
                    )
                    Switch(
                        checked = protectFavorites,
                        onCheckedChange = onToggleFavorites,
                        modifier = Modifier.testTag("cleanup_favorites_switch"),
                    )
                }
            }

            // 3. 二级可点入清单入口行
            if (eligibleCount > 0) {
                val entryLabel = if (selectedCount == eligibleCount) {
                    pluralStringResource(R.plurals.cleanup_review_entry_n, selectedCount, selectedCount)
                } else {
                    pluralStringResource(
                        R.plurals.cleanup_review_entry_partial_n,
                        selectedCount,
                        selectedCount,
                        eligibleCount,
                    )
                }
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 52.dp)
                        .clip(RoundedCornerShape(PPSize.RadiusCard))
                        .background(PPColor.Linen)
                        .clickable(enabled = !verifying, onClick = onOpenReviewList)
                        .padding(horizontal = 20.dp, vertical = 14.dp)
                        .testTag("cleanup_review_list_entry"),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        text = entryLabel,
                        style = MaterialTheme.typography.bodyLarge,
                        color = PPColor.Ink,
                        modifier = Modifier.weight(1f),
                    )
                    Icon(
                        imageVector = Icons.AutoMirrored.Filled.KeyboardArrowRight,
                        contentDescription = null,
                        tint = PPColor.Ink40,
                    )
                }
            }

            if (verifying) {
                Row(
                    Modifier.fillMaxWidth().padding(horizontal = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(18.dp),
                        color = PPColor.Ink,
                        strokeWidth = 2.dp,
                    )
                    Spacer(Modifier.width(10.dp))
                    Text(
                        text = stringResource(R.string.cleanup_verifying, verifyDone, verifyTotal),
                        style = MaterialTheme.typography.bodyMedium,
                        color = PPColor.Ink60,
                        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                    )
                }
            }

            // 4. 克制脚注
            Text(
                text = stringResource(R.string.cleanup_recycle_notice),
                style = MaterialTheme.typography.bodySmall,
                color = PPColor.Ink40,
                modifier = Modifier.padding(horizontal = 4.dp).testTag("cleanup_footnote"),
            )
        }

        // 5. 底部吸底固定墨黑主按钮（直接标明可释放容量）
        Column(Modifier.fillMaxWidth().background(PPColor.Paper)) {
            HorizontalDivider(color = PPColor.Divider)
            val buttonLabel = if (selectedCount > 0) {
                stringResource(R.string.cleanup_action_release, formattedSize)
            } else {
                stringResource(R.string.cleanup_empty_title)
            }
            Button(
                onClick = onStartRelease,
                enabled = selectedCount > 0 && !verifying,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = PPSize.PageGutter, vertical = 12.dp)
                    .height(PPSize.TapMin)
                    .testTag("cleanup_release_btn"),
                shape = RoundedCornerShape(PPSize.RadiusControl),
                colors = ButtonDefaults.buttonColors(
                    containerColor = CLEANUP_PRIMARY_BUTTON_CONTAINER_COLOR,
                    contentColor = CLEANUP_PRIMARY_BUTTON_CONTENT_COLOR,
                    disabledContainerColor = PPColor.Border,
                    disabledContentColor = PPColor.Ink40,
                ),
            ) {
                Text(
                    text = buttonLabel,
                    style = MaterialTheme.typography.labelLarge,
                )
            }
        }
    }
}

@Composable
private fun CleanupCentered(content: @Composable () -> Unit) {
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        Column(horizontalAlignment = Alignment.CenterHorizontally) { content() }
    }
}

@Composable
private fun CleanupFailed(
    state: CleanupUiState.Failed,
    onRetry: () -> Unit,
    onClose: () -> Unit,
) {
    val retryable = state.failure != CleanupFailure.UNSUPPORTED_OS &&
        state.failure != CleanupFailure.CAPABILITY_MISSING &&
        state.failure != CleanupFailure.NOT_PAIRED &&
        state.failure != CleanupFailure.ROLE_FORBIDDEN &&
        state.failure != CleanupFailure.LEDGER_FAILED
    val hadPartial = state.releasedCount > 0
    val context = LocalContext.current
    Column(
        Modifier.fillMaxSize().padding(PPSize.PageGutter),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text(
            text = stringResource(R.string.cleanup_failed_title),
            style = MaterialTheme.typography.titleMedium,
            color = PPColor.Ink,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
        )
        Spacer(Modifier.height(8.dp))
        if (hadPartial) {
            // 已确认进回收站的批次绝不误报成 0；先如实展示部分完成，再说明失败原因。
            Text(
                text = pluralStringResource(
                    R.plurals.cleanup_failed_partial_n,
                    state.releasedCount,
                    state.releasedCount,
                    Formatter.formatShortFileSize(context, state.releasedBytes),
                ),
                style = MaterialTheme.typography.bodyMedium,
                color = PPColor.Ink60,
                textAlign = TextAlign.Center,
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
            )
            Spacer(Modifier.height(8.dp))
        }
        Text(
            text = stringResource(cleanupFailureTextRes(state.failure)),
            style = MaterialTheme.typography.bodyMedium,
            color = PPColor.Ink60,
            textAlign = TextAlign.Center,
        )
        Spacer(Modifier.height(20.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            if (retryable) {
                Button(
                    onClick = onRetry,
                    shape = RoundedCornerShape(PPSize.RadiusControl),
                    colors = ButtonDefaults.buttonColors(containerColor = PPColor.Ink, contentColor = PPColor.Paper),
                ) { Text(stringResource(R.string.cleanup_retry)) }
            }
            TextButton(onClick = onClose) { Text(stringResource(R.string.cleanup_close), color = PPColor.Ink) }
        }
    }
}

/**
 * 释放清单缩略图加载：优先直读本机 `candidate.uri` 256px 系统缩略图（含照片与视频，0 网络）并写入 `thumbCache`，
 * 仅在失败时兜底回退 `localMedia.thumb(...)`。
 */
internal suspend fun loadCleanupCandidateThumb(
    candidate: CleanupCandidate,
    localOriginals: LocalFirstOriginals<Bitmap>,
    localMedia: LocalFirstLoader<Bitmap>,
    cacheGet: (String) -> Bitmap? = { thumbCache.get(it) },
    cachePut: (String, Bitmap) -> Unit = { k, b -> thumbCache.put(k, b) },
): Bitmap? {
    val cacheKey = "${candidate.contentHash}/${ThumbSize.S256.px}"
    cacheGet(cacheKey)?.let { return it }
    val direct = runCatching {
        localOriginals.thumbFromUri(candidate.uri, ThumbSize.S256.px)
    }.getOrNull()
    if (direct != null) {
        cachePut(cacheKey, direct)
        return direct
    }
    val asset = AssetMeta(
        hash = candidate.contentHash,
        mediaType = candidate.mimeType,
        bytes = candidate.bytes,
        takenAt = candidate.takenAtMs / 1000L,
    )
    return runCatching { localMedia.thumb(asset, ThumbSize.S256) }.getOrNull()?.also {
        cachePut(cacheKey, it)
    }
}

@Composable
private fun CleanupThumbCell(
    candidate: CleanupCandidate,
    selected: Boolean,
    localOriginals: LocalFirstOriginals<Bitmap>,
    localMedia: LocalFirstLoader<Bitmap>,
    onToggle: () -> Unit,
) {
    val cacheKey = "${candidate.contentHash}/${ThumbSize.S256.px}"
    var bitmap by remember(candidate.contentHash, candidate.uri) { mutableStateOf(thumbCache.get(cacheKey)) }
    LaunchedEffect(candidate.contentHash, candidate.uri) {
        if (bitmap == null) {
            bitmap = loadCleanupCandidateThumb(
                candidate = candidate,
                localOriginals = localOriginals,
                localMedia = localMedia,
            )
        }
    }
    Box(
        Modifier
            .aspectRatio(1f)
            .clip(RoundedCornerShape(6.dp))
            .background(PPColor.Border)
            .clickable(onClick = onToggle)
            .testTag("cleanup_cell_${candidate.mediaId}"),
        contentAlignment = Alignment.Center,
    ) {
        bitmap?.let {
            androidx.compose.foundation.Image(
                bitmap = it.asImageBitmap(),
                contentDescription = null,
                modifier = Modifier.fillMaxSize(),
                contentScale = ContentScale.Crop,
            )
        }
        if (!selected) {
            Box(Modifier.fillMaxSize().background(PPColor.Paper.copy(alpha = 0.62f)))
        }
        if (selected) {
            Icon(
                imageVector = Icons.Filled.Check,
                contentDescription = stringResource(R.string.source_selected),
                tint = PPColor.Paper,
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(3.dp)
                    .size(20.dp)
                    .background(PPColor.Ink, RoundedCornerShape(10.dp))
                    .padding(2.dp),
            )
        }
        if (candidate.isFavorite) {
            Icon(
                imageVector = Icons.Filled.Favorite,
                contentDescription = stringResource(R.string.cleanup_favorite_badge),
                tint = PPColor.Waiting,
                modifier = Modifier.align(Alignment.BottomStart).padding(3.dp).size(16.dp),
            )
        }
    }
}

@Composable
private fun CleanupReleasing(state: CleanupUiState.Releasing) {
    Column(
        Modifier.fillMaxSize().padding(PPSize.PageGutter),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        CircularProgressIndicator(color = PPColor.Ink)
        Spacer(Modifier.height(16.dp))
        Text(
            text = stringResource(R.string.cleanup_releasing_title),
            style = MaterialTheme.typography.titleMedium,
            color = PPColor.Ink,
        )
        Spacer(Modifier.height(8.dp))
        Text(
            text = if (state.batchCount > 1) {
                stringResource(
                    R.string.cleanup_releasing_progress,
                    state.total,
                    state.batchCount,
                    state.batchIndex,
                    state.batchCount,
                )
            } else {
                stringResource(R.string.cleanup_releasing_simple)
            },
            style = MaterialTheme.typography.bodyMedium,
            color = PPColor.Ink60,
            textAlign = TextAlign.Center,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
        )
    }
}

@Composable
private fun CleanupDone(state: CleanupUiState.Done, onClose: () -> Unit) {
    val context = LocalContext.current
    val formattedBytes = Formatter.formatShortFileSize(context, state.releasedBytes)
    val isPartialCancel = state.cancelledMidWay || state.cancelledRemaining > 0
    Column(
        Modifier.fillMaxSize().padding(PPSize.PageGutter),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Icon(
            imageVector = if (isPartialCancel) Icons.Outlined.Info else Icons.Filled.CheckCircle,
            contentDescription = null,
            tint = if (isPartialCancel) PPColor.Ink60 else PPColor.Safe,
            modifier = Modifier
                .size(44.dp)
                .testTag(if (isPartialCancel) "cleanup_done_icon_partial" else "cleanup_done_icon_success"),
        )
        Spacer(Modifier.height(14.dp))
        Text(
            text = if (isPartialCancel) {
                pluralStringResource(
                    R.plurals.cleanup_done_partial_cancelled_title_n,
                    state.releasedCount,
                    state.releasedCount,
                )
            } else {
                stringResource(R.string.cleanup_done_title, formattedBytes)
            },
            style = MaterialTheme.typography.headlineSmall,
            color = PPColor.Ink,
            textAlign = TextAlign.Center,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
        )
        Spacer(Modifier.height(8.dp))
        Text(
            text = if (isPartialCancel) {
                stringResource(R.string.cleanup_done_partial_cancelled_body, formattedBytes)
            } else {
                pluralStringResource(
                    R.plurals.cleanup_done_body_n,
                    state.releasedCount,
                    state.releasedCount,
                )
            },
            style = MaterialTheme.typography.bodyMedium,
            color = PPColor.Ink60,
            textAlign = TextAlign.Center,
        )
        if (state.skippedChanged > 0) {
            Spacer(Modifier.height(8.dp))
            Text(
                text = pluralStringResource(
                    R.plurals.cleanup_done_skipped_n,
                    state.skippedChanged,
                    state.skippedChanged,
                ),
                style = MaterialTheme.typography.bodySmall,
                color = PPColor.Ink40,
                textAlign = TextAlign.Center,
            )
        }
        Spacer(Modifier.height(12.dp))
        Text(
            text = stringResource(R.string.cleanup_done_recycle_tip),
            style = MaterialTheme.typography.bodySmall,
            color = PPColor.Ink40,
            textAlign = TextAlign.Center,
        )
        Spacer(Modifier.height(24.dp))
        Button(
            onClick = onClose,
            modifier = Modifier.fillMaxWidth().height(PPSize.TapMin).testTag("cleanup_done_btn"),
            shape = RoundedCornerShape(PPSize.RadiusControl),
            colors = ButtonDefaults.buttonColors(containerColor = PPColor.Ink, contentColor = PPColor.Paper),
        ) {
            Text(stringResource(R.string.cleanup_close), style = MaterialTheme.typography.labelLarge)
        }
    }
}

/** 图库月份分组头 / 来源相册详情顶部共用的内联入口。 */
@Composable
internal fun CleanupInlineEntry(
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    @StringRes labelRes: Int = R.string.cleanup_month_action,
) {
    TextButton(
        onClick = onClick,
        modifier = modifier.testTag("cleanup_inline_entry"),
        contentPadding = PaddingValues(horizontal = 6.dp, vertical = 2.dp),
    ) {
        Text(
            text = stringResource(labelRes),
            style = MaterialTheme.typography.labelLarge,
            color = PPColor.Ink,
        )
    }
}

@StringRes
internal fun cleanupRetentionLabelRes(retention: CleanupRetention): Int = when (retention) {
    CleanupRetention.LAST_7 -> R.string.cleanup_retention_7
    CleanupRetention.LAST_30 -> R.string.cleanup_retention_30
    CleanupRetention.LAST_90 -> R.string.cleanup_retention_90
    CleanupRetention.ALL -> R.string.cleanup_retention_all
}

@StringRes
private fun cleanupFailureTextRes(failure: CleanupFailure): Int = when (failure) {
    CleanupFailure.UNSUPPORTED_OS -> R.string.cleanup_failure_unsupported
    CleanupFailure.CAPABILITY_MISSING -> R.string.cleanup_failure_capability
    CleanupFailure.DISCONNECTED -> R.string.cleanup_failure_disconnected
    CleanupFailure.TIMEOUT -> R.string.cleanup_failure_timeout
    CleanupFailure.LIBRARY_UNAVAILABLE -> R.string.cleanup_failure_library
    CleanupFailure.NOT_PAIRED -> R.string.cleanup_failure_not_paired
    CleanupFailure.ROLE_FORBIDDEN -> R.string.cleanup_failure_role
    CleanupFailure.PROTOCOL_ERROR -> R.string.cleanup_failure_protocol
    CleanupFailure.NOTHING_VERIFIED -> R.string.cleanup_failure_nothing_verified
    CleanupFailure.LEDGER_FAILED -> R.string.cleanup_failure_ledger
    CleanupFailure.LAUNCH_FAILED -> R.string.cleanup_failure_launch
}
