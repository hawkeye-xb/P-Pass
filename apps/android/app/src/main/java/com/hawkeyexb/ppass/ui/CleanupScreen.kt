// #1732 / M3 PR-3：手机端安全释放空间界面（纯状态投影；系统确认框经 ActivityResult 拉起）。
package com.hawkeyexb.ppass.ui

import android.app.Activity
import android.content.Context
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
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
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
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Favorite
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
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
import androidx.compose.ui.unit.dp
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.AppOriginalServices
import com.hawkeyexb.ppass.backup.cleanup.CleanupCandidate
import com.hawkeyexb.ppass.backup.cleanup.CleanupController
import com.hawkeyexb.ppass.backup.cleanup.CleanupFailure
import com.hawkeyexb.ppass.backup.cleanup.CleanupFilter
import com.hawkeyexb.ppass.backup.cleanup.CleanupRetention
import com.hawkeyexb.ppass.backup.cleanup.CleanupService
import com.hawkeyexb.ppass.backup.cleanup.CleanupUiState
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.ThumbSize
import com.hawkeyexb.ppass.transport.DaemonClient
import com.hawkeyexb.ppass.transport.Pairing
import kotlinx.coroutines.launch

/**
 * 释放空间路由：负责构造服务/控制器，并把系统回收站 `IntentSender` 交给
 * `StartIntentSenderForResult`；界面本身只读 [CleanupUiState]。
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

    BackHandler {
        controller.cancelWork()
        onClose()
    }
    CleanupScreen(
        state = state,
        loader = loader,
        onClose = {
            controller.cancelWork()
            onClose()
        },
        onRetry = controller::load,
        onRetention = controller::setRetention,
        onToggleFavorites = controller::setProtectFavorites,
        onToggleCandidate = controller::toggleSelection,
        onStartRelease = controller::startRelease,
        onConfirmPartial = controller::confirmPartial,
        onDismissPartial = controller::dismissPartial,
    )
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
internal fun CleanupScreen(
    state: CleanupUiState,
    loader: TimelineLoader?,
    onClose: () -> Unit,
    onRetry: () -> Unit,
    onRetention: (CleanupRetention) -> Unit,
    onToggleFavorites: (Boolean) -> Unit,
    onToggleCandidate: (Long) -> Unit,
    onStartRelease: () -> Unit,
    onConfirmPartial: () -> Unit,
    onDismissPartial: () -> Unit,
) {
    Scaffold(
        containerColor = PPColor.Paper,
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

                is CleanupUiState.Empty -> CleanupEmpty(
                    state = state,
                    onRetention = onRetention,
                    onToggleFavorites = onToggleFavorites,
                )

                is CleanupUiState.Preview -> CleanupPreview(
                    state = state,
                    loader = loader,
                    onRetention = onRetention,
                    onToggleFavorites = onToggleFavorites,
                    onToggleCandidate = onToggleCandidate,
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
                            Text(stringResource(R.string.cleanup_partial_confirm), color = PPColor.Act)
                        }
                    },
                    dismissButton = {
                        TextButton(onClick = onDismissPartial) {
                            Text(stringResource(R.string.cancel), color = PPColor.Ink)
                        }
                    },
                )

                is CleanupUiState.Releasing -> CleanupReleasing(state)

                is CleanupUiState.Done -> CleanupDone(state, onClose)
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

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun CleanupEmpty(
    state: CleanupUiState.Empty,
    onRetention: (CleanupRetention) -> Unit,
    onToggleFavorites: (Boolean) -> Unit,
) {
    val protected = state.protectedByAge + state.protectedByFavorite
    Column(
        Modifier.fillMaxSize().padding(PPSize.PageGutter),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text(
            text = stringResource(R.string.cleanup_empty_title),
            style = MaterialTheme.typography.titleMedium,
            color = PPColor.Ink,
        )
        Spacer(Modifier.height(8.dp))
        Text(
            text = stringResource(R.string.cleanup_empty_body),
            style = MaterialTheme.typography.bodyMedium,
            color = PPColor.Ink60,
            textAlign = TextAlign.Center,
        )
        if (protected > 0) {
            Spacer(Modifier.height(12.dp))
            Text(
                text = pluralStringResource(R.plurals.cleanup_protected_n, protected, protected),
                style = MaterialTheme.typography.bodySmall,
                color = PPColor.Ink40,
                textAlign = TextAlign.Center,
            )
            Spacer(Modifier.height(8.dp))
            Text(
                text = stringResource(R.string.cleanup_empty_policy_hint),
                style = MaterialTheme.typography.bodySmall,
                color = PPColor.Ink40,
                textAlign = TextAlign.Center,
            )
            Spacer(Modifier.height(16.dp))
            // 被保护期 / 收藏规则全部过滤掉时仍保留策略控件，用户可直接放行后继续（INV-6 / INV-M3-11）。
            CleanupPolicyControls(
                retention = state.retention,
                protectFavorites = state.protectFavorites,
                protectedCount = protected,
                onRetention = onRetention,
                onToggleFavorites = onToggleFavorites,
            )
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun CleanupPolicyControls(
    retention: CleanupRetention,
    protectFavorites: Boolean,
    protectedCount: Int,
    onRetention: (CleanupRetention) -> Unit,
    onToggleFavorites: (Boolean) -> Unit,
) {
    Column(Modifier.fillMaxWidth()) {
        Text(
            text = stringResource(R.string.cleanup_retention_title),
            style = MaterialTheme.typography.titleSmall,
            color = PPColor.Ink,
        )
        Spacer(Modifier.height(2.dp))
        Text(
            text = stringResource(R.string.cleanup_retention_hint),
            style = MaterialTheme.typography.bodySmall,
            color = PPColor.Ink40,
        )
        Spacer(Modifier.height(8.dp))
        FlowRow(
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            CleanupRetention.entries.forEach { option ->
                PhotoFilterChip(
                    label = stringResource(cleanupRetentionLabelRes(option)),
                    selected = retention == option,
                    onClick = { onRetention(option) },
                )
            }
        }
        Spacer(Modifier.height(12.dp))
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
        if (protectedCount > 0) {
            Text(
                text = pluralStringResource(R.plurals.cleanup_protected_n, protectedCount, protectedCount),
                style = MaterialTheme.typography.bodySmall,
                color = PPColor.Ink40,
            )
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun CleanupPreview(
    state: CleanupUiState.Preview,
    loader: TimelineLoader?,
    onRetention: (CleanupRetention) -> Unit,
    onToggleFavorites: (Boolean) -> Unit,
    onToggleCandidate: (Long) -> Unit,
    onStartRelease: () -> Unit,
) {
    val context = LocalContext.current
    val localMedia = rememberLocalSourceLoader(loader, context)
    val scope = rememberCoroutineScope()
    val selectedCount = state.selected.size
    val protectedCount = state.protectedByAge + state.protectedByFavorite
    Column(Modifier.fillMaxSize()) {
        Column(Modifier.fillMaxWidth().padding(horizontal = PPSize.PageGutter)) {
            CleanupPolicyControls(
                retention = state.retention,
                protectFavorites = state.protectFavorites,
                protectedCount = protectedCount,
                onRetention = onRetention,
                onToggleFavorites = onToggleFavorites,
            )
            Spacer(Modifier.height(8.dp))
            Text(
                text = pluralStringResource(
                    R.plurals.cleanup_summary_n,
                    selectedCount,
                    selectedCount,
                    Formatter.formatShortFileSize(context, state.selectedBytes),
                ),
                style = MaterialTheme.typography.titleSmall,
                color = PPColor.Ink,
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
            )
            Text(
                text = stringResource(R.string.cleanup_select_hint),
                style = MaterialTheme.typography.bodySmall,
                color = PPColor.Ink40,
            )
            Text(
                text = stringResource(R.string.cleanup_scope_hint),
                style = MaterialTheme.typography.bodySmall,
                color = PPColor.Ink40,
            )
        }

        if (state.verifying) {
            Row(
                Modifier.fillMaxWidth().padding(PPSize.PageGutter),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                CircularProgressIndicator(
                    modifier = Modifier.size(18.dp),
                    color = PPColor.Ink,
                    strokeWidth = 2.dp,
                )
                Spacer(Modifier.width(10.dp))
                Text(
                    text = stringResource(R.string.cleanup_verifying, state.verifyDone, state.verifyTotal),
                    style = MaterialTheme.typography.bodyMedium,
                    color = PPColor.Ink60,
                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                )
            }
        }

        LazyVerticalGrid(
            columns = GridCells.Fixed(3),
            modifier = Modifier.fillMaxWidth().weight(1f).padding(horizontal = PPSize.PageGutter),
            horizontalArrangement = Arrangement.spacedBy(4.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp),
            contentPadding = PaddingValues(vertical = 10.dp),
        ) {
            items(state.all, key = { it.mediaId }) { candidate ->
                val selected = candidate.mediaId in state.selected
                CleanupThumbCell(
                    candidate = candidate,
                    selected = selected,
                    localMedia = localMedia,
                    onToggle = {
                        if (!state.verifying) {
                            scope.launch { onToggleCandidate(candidate.mediaId) }
                        }
                    },
                )
            }
        }

        Column(Modifier.fillMaxWidth().padding(PPSize.PageGutter)) {
            Text(
                text = stringResource(R.string.cleanup_recycle_notice),
                style = MaterialTheme.typography.bodySmall,
                color = PPColor.Ink60,
            )
            Spacer(Modifier.height(10.dp))
            Button(
                onClick = onStartRelease,
                enabled = selectedCount > 0 && !state.verifying,
                modifier = Modifier.fillMaxWidth().height(PPSize.TapMin).testTag("cleanup_release_btn"),
                shape = RoundedCornerShape(PPSize.RadiusControl),
                colors = ButtonDefaults.buttonColors(
                    containerColor = PPColor.Act,
                    contentColor = PPColor.Paper,
                    disabledContainerColor = PPColor.Border,
                    disabledContentColor = PPColor.Ink40,
                ),
            ) {
                Text(
                    text = stringResource(R.string.cleanup_action_release),
                    style = MaterialTheme.typography.labelLarge,
                )
            }
            Spacer(Modifier.height(8.dp))
        }
    }
}

@Composable
private fun CleanupThumbCell(
    candidate: CleanupCandidate,
    selected: Boolean,
    localMedia: com.hawkeyexb.ppass.backup.LocalFirstLoader<android.graphics.Bitmap>,
    onToggle: () -> Unit,
) {
    val cacheKey = "${candidate.contentHash}/256"
    var bitmap by remember(candidate.contentHash) { mutableStateOf(thumbCache.get(cacheKey)) }
    LaunchedEffect(candidate.contentHash) {
        if (bitmap == null) {
            val asset = AssetMeta(
                hash = candidate.contentHash,
                mediaType = candidate.mimeType,
                bytes = candidate.bytes,
                takenAt = candidate.takenAtMs / 1000L,
            )
            bitmap = runCatching { localMedia.thumb(asset, ThumbSize.S256) }.getOrNull()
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
                tint = PPColor.Act,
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
    Column(
        Modifier.fillMaxSize().padding(PPSize.PageGutter),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text(
            text = stringResource(
                R.string.cleanup_done_title,
                Formatter.formatShortFileSize(LocalContext.current, state.releasedBytes),
            ),
            style = MaterialTheme.typography.headlineSmall,
            color = PPColor.Ink,
            textAlign = TextAlign.Center,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
        )
        Spacer(Modifier.height(10.dp))
        Text(
            text = pluralStringResource(
                R.plurals.cleanup_done_body_n,
                state.releasedCount,
                state.releasedCount,
            ),
            style = MaterialTheme.typography.bodyMedium,
            color = PPColor.Ink60,
            textAlign = TextAlign.Center,
        )
        if (state.cancelledRemaining > 0) {
            Spacer(Modifier.height(8.dp))
            Text(
                text = pluralStringResource(
                    R.plurals.cleanup_done_remaining_n,
                    state.cancelledRemaining,
                    state.cancelledRemaining,
                ),
                style = MaterialTheme.typography.bodySmall,
                color = PPColor.Ink40,
                textAlign = TextAlign.Center,
            )
        }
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
            text = stringResource(R.string.cleanup_recycle_notice),
            style = MaterialTheme.typography.bodySmall,
            color = PPColor.Ink60,
            textAlign = TextAlign.Center,
        )
        Spacer(Modifier.height(22.dp))
        Button(
            onClick = onClose,
            modifier = Modifier.fillMaxWidth().height(PPSize.TapMin),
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
private fun cleanupRetentionLabelRes(retention: CleanupRetention): Int = when (retention) {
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
