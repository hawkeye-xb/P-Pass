package com.hawkeyexb.ppass.ui

import android.content.Context
import android.graphics.Bitmap
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.LocalFirstLoader
import com.hawkeyexb.ppass.proto.AlbumSummary
import com.hawkeyexb.ppass.proto.AssetMeta
import java.io.File

/**
 * 网格多选底部批量操作栏（图库与相册详情共用）：
 * 一键批量存回系统相册、系统分享、加入公共相册（以及可选的从当前公共相册移出）。
 */
@Composable
internal fun BatchActionBar(
    selectedCount: Int,
    busy: Boolean,
    showAddToAlbum: Boolean,
    addToAlbumEnabled: Boolean,
    showRemoveFromAlbum: Boolean = false,
    removeEnabled: Boolean = false,
    onSave: () -> Unit,
    onShare: () -> Unit,
    onAddToAlbum: () -> Unit = {},
    onRemoveFromAlbum: () -> Unit = {},
    modifier: Modifier = Modifier,
) {
    val enabled = selectedCount > 0 && !busy
    Surface(
        color = PPColor.Paper,
        modifier = modifier.fillMaxWidth().testTag("batch_action_bar"),
    ) {
        Column(Modifier.fillMaxWidth()) {
            HorizontalDivider(color = PPColor.Border)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                horizontalArrangement = Arrangement.SpaceEvenly,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                BatchBarButton(
                    label = stringResource(R.string.batch_save_action),
                    enabled = enabled,
                    onClick = onSave,
                    modifier = Modifier.testTag("batch_btn_save"),
                )
                BatchBarButton(
                    label = stringResource(R.string.batch_share_action),
                    enabled = enabled,
                    onClick = onShare,
                    modifier = Modifier.testTag("batch_btn_share"),
                )
                if (showAddToAlbum) {
                    BatchBarButton(
                        label = stringResource(R.string.albums_add_to_shared_action),
                        enabled = enabled && addToAlbumEnabled,
                        onClick = onAddToAlbum,
                        modifier = Modifier.testTag("batch_btn_add_album"),
                    )
                }
                if (showRemoveFromAlbum) {
                    BatchBarButton(
                        label = stringResource(R.string.albums_remove_from_album_action),
                        enabled = enabled && removeEnabled,
                        danger = true,
                        onClick = onRemoveFromAlbum,
                        modifier = Modifier.testTag("batch_btn_remove_album"),
                    )
                }
            }
        }
    }
}

@Composable
private fun BatchBarButton(
    label: String,
    enabled: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    danger: Boolean = false,
) {
    TextButton(
        onClick = onClick,
        enabled = enabled,
        modifier = modifier.widthIn(min = 64.dp),
    ) {
        Text(
            text = label,
            style = MaterialTheme.typography.labelLarge,
            fontWeight = FontWeight.SemiBold,
            color = when {
                !enabled -> PPColor.Ink40
                danger -> PPColor.Act
                else -> PPColor.Ink
            },
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

/**
 * 选择目标公共相册的弹窗（将选中照片加入某个公共相册）。
 */
@Composable
internal fun SharedAlbumPickerDialog(
    sharedAlbums: List<AlbumSummary>,
    onPick: (AlbumSummary) -> Unit,
    onDismiss: () -> Unit,
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Text(
                text = stringResource(R.string.albums_picker_title),
                style = MaterialTheme.typography.titleMedium,
            )
        },
        text = {
            if (sharedAlbums.isEmpty()) {
                Text(
                    text = stringResource(R.string.albums_picker_empty),
                    style = MaterialTheme.typography.bodyMedium,
                    color = PPColor.Ink60,
                )
            } else {
                LazyColumn(
                    modifier = Modifier.fillMaxWidth().background(PPColor.Paper),
                ) {
                    items(sharedAlbums, key = { it.albumId }) { album ->
                        ListItem(
                            headlineContent = {
                                Text(
                                    text = album.name,
                                    style = MaterialTheme.typography.bodyLarge,
                                    color = PPColor.Ink,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            },
                            supportingContent = {
                                Text(
                                    text = stringResource(R.string.albums_item_count, album.itemCount.toInt()),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = PPColor.Ink40,
                                )
                            },
                            colors = ListItemDefaults.colors(containerColor = PPColor.Paper),
                            modifier = Modifier.clickable { onPick(album) },
                        )
                        HorizontalDivider(color = PPColor.Border)
                    }
                }
            }
        },
        confirmButton = {},
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text(
                    text = stringResource(R.string.batch_cancel_action),
                    style = MaterialTheme.typography.labelLarge,
                    color = PPColor.Ink,
                )
            }
        },
    )
}

/** 批量存回系统相册的执行器（逐张拉取原图并写入系统相册，汇总结果）。 */
internal suspend fun runBatchSaveToGallery(
    context: Context,
    localMedia: LocalFirstLoader<Bitmap>,
    assets: List<AssetMeta>,
    localNodeId: String?,
): BatchSaveSummary {
    val stagingDir = File(shareDir(context), "batch-save").apply { mkdirs() }
    var saved = 0
    var existing = 0
    var failed = 0
    try {
        for (asset in assets) {
            val isMine = localNodeId?.let { asset.srcDevice == it } == true
            val tempFile = File(stagingDir, "save-${asset.hash.take(16)}")
            try {
                val file = localMedia.fetchOriginal(asset, isMine, tempFile)
                val result = saveToGallery(context, file, asset)
                if (result.alreadyExisted) existing++ else saved++
            } catch (_: Throwable) {
                failed++
            } finally {
                runCatching { tempFile.delete() }
            }
        }
    } finally {
        runCatching { stagingDir.listFiles()?.forEach { it.delete() } }
    }
    return BatchSaveSummary(saved = saved, alreadyExisted = existing, failed = failed)
}

/** 批量存回的提示文案格式化。 */
internal fun formatBatchSaveNotice(context: Context, summary: BatchSaveSummary): String = when {
    summary.failed > 0 ->
        context.getString(R.string.batch_save_partial_failed, summary.saved + summary.alreadyExisted, summary.failed)
    summary.saved == 0 && summary.alreadyExisted > 0 ->
        context.getString(R.string.batch_save_all_existing)
    summary.alreadyExisted > 0 ->
        context.getString(R.string.batch_save_done_with_existing, summary.saved, summary.alreadyExisted)
    else ->
        context.getString(R.string.batch_save_done, summary.saved)
}

/** 批量分享准备：逐张准备本地文件后打包为 `ACTION_SEND_MULTIPLE`（单张退化为 `ACTION_SEND`）。 */
internal suspend fun prepareBatchShareFiles(
    context: Context,
    localMedia: LocalFirstLoader<Bitmap>,
    assets: List<AssetMeta>,
    localNodeId: String?,
): List<Pair<File, AssetMeta>> {
    val dir = shareDir(context)
    dir.listFiles()?.forEach { if (it.isFile) it.delete() }
    val out = ArrayList<Pair<File, AssetMeta>>(assets.size)
    for ((index, asset) in assets.withIndex()) {
        val isMine = localNodeId?.let { asset.srcDevice == it } == true
        val dest = File(dir, "share-$index-${asset.hash.take(16)}")
        val fetched = localMedia.fetchOriginal(asset, isMine, dest)
        out.add(fetched to asset)
    }
    return out
}
