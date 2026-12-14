package com.hawkeyexb.ppass.ui

import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.BottomSheetDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.AppOriginalServices
import com.hawkeyexb.ppass.backup.LocalFirstLoader
import com.hawkeyexb.ppass.backup.LocalGallerySource
import com.hawkeyexb.ppass.backup.LocalLibraryPort
import com.hawkeyexb.ppass.backup.OriginalAssetCoordinator
import com.hawkeyexb.ppass.backup.SaveResult
import com.hawkeyexb.ppass.backup.requiredFreeBytesForSave
import com.hawkeyexb.ppass.backup.requiredFreeBytesForViewOrShare
import com.hawkeyexb.ppass.cache.AppMediaCache
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.cache.findCompleteOriginalInBucket
import com.hawkeyexb.ppass.cache.originalBucketPrefix
import com.hawkeyexb.ppass.proto.AlbumSummary
import com.hawkeyexb.ppass.proto.AssetMeta
import java.io.File
import java.util.Collections
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext

internal const val BATCH_MAX_CONCURRENCY = 3
internal const val BATCH_BAR_BUTTON_HORIZONTAL_PADDING_DP = 6
internal const val BATCH_BAR_BUTTON_VERTICAL_PADDING_DP = 4
internal const val BATCH_BAR_BUTTON_MIN_WIDTH_DP = 48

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
    showRemoveFromPhone: Boolean = false,
    removableOnPhoneCount: Int = 0,
    busyStatus: BatchBusyStatus? = null,
    onSave: () -> Unit,
    onShare: () -> Unit,
    onAddToAlbum: () -> Unit = {},
    onRemoveFromAlbum: () -> Unit = {},
    onRemoveFromPhone: () -> Unit = {},
    modifier: Modifier = Modifier,
) {
    val enabled = selectedCount > 0 && !busy
    val statusText = if (busy) {
        when (busyStatus) {
            is BatchBusyStatus.Saving -> stringResource(
                R.string.batch_saving_progress,
                busyStatus.completed,
                busyStatus.total,
            )
            is BatchBusyStatus.Sharing -> stringResource(
                R.string.batch_sharing_progress,
                busyStatus.completed,
                busyStatus.total,
            )
            BatchBusyStatus.AddingToAlbum -> stringResource(R.string.batch_adding_to_album)
            BatchBusyStatus.RemovingFromAlbum -> stringResource(R.string.batch_removing_from_album)
            BatchBusyStatus.RemovingFromPhone -> stringResource(R.string.batch_removing_from_phone)
            null -> stringResource(R.string.photos_loading)
        }
    } else {
        null
    }
    Surface(
        color = PPColor.Paper,
        modifier = modifier.fillMaxWidth().testTag("batch_action_bar"),
    ) {
        Column(Modifier.fillMaxWidth()) {
            HorizontalDivider(color = PPColor.Border)
            if (busy && statusText != null) {
                val progressFraction = when (busyStatus) {
                    is BatchBusyStatus.Saving -> if (busyStatus.total > 0) {
                        (busyStatus.completed.toFloat() / busyStatus.total).coerceIn(0f, 1f)
                    } else null
                    is BatchBusyStatus.Sharing -> if (busyStatus.total > 0) {
                        (busyStatus.completed.toFloat() / busyStatus.total).coerceIn(0f, 1f)
                    } else null
                    else -> null
                }
                if (progressFraction != null) {
                    LinearProgressIndicator(
                        progress = { progressFraction },
                        modifier = Modifier.fillMaxWidth().height(2.dp),
                        color = PPColor.Ink,
                        trackColor = PPColor.Hairline,
                        gapSize = 0.dp,
                        drawStopIndicator = {},
                    )
                }
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = PPSize.PageGutter, vertical = 6.dp)
                        .semantics { liveRegion = LiveRegionMode.Polite }
                        .testTag("batch_busy_status"),
                    horizontalArrangement = Arrangement.Center,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(16.dp).testTag("batch_busy_indicator"),
                        strokeWidth = 2.dp,
                        color = PPColor.Ink,
                    )
                    Spacer(Modifier.width(8.dp))
                    Text(
                        text = statusText,
                        style = MaterialTheme.typography.bodySmall,
                        color = PPColor.Ink60,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.testTag("batch_busy_text"),
                    )
                }
            }
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 8.dp, vertical = 8.dp),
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
                if (showRemoveFromPhone) {
                    val removeLabel = if (removableOnPhoneCount > 0) {
                        stringResource(R.string.batch_remove_from_phone_count, removableOnPhoneCount)
                    } else {
                        stringResource(R.string.batch_remove_from_phone)
                    }
                    BatchBarButton(
                        label = removeLabel,
                        enabled = !busy && removableOnPhoneCount > 0,
                        danger = true,
                        onClick = onRemoveFromPhone,
                        modifier = Modifier.testTag("batch_btn_remove_phone"),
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
        contentPadding = PaddingValues(
            horizontal = BATCH_BAR_BUTTON_HORIZONTAL_PADDING_DP.dp,
            vertical = BATCH_BAR_BUTTON_VERTICAL_PADDING_DP.dp,
        ),
        modifier = modifier.widthIn(min = BATCH_BAR_BUTTON_MIN_WIDTH_DP.dp),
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
            softWrap = false,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

/**
 * 选择目标公共相册的 BottomSheet（限高约 58% 屏幕高度、可内部滚动、无多余取消按钮）。
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SharedAlbumPickerDialog(
    sharedAlbums: List<AlbumSummary>,
    onPick: (AlbumSummary) -> Unit,
    onDismiss: () -> Unit,
) {
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val maxHeightDp = sharedAlbumPickerMaxHeightDp(LocalConfiguration.current.screenHeightDp)
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = PPColor.Paper,
        contentColor = PPColor.Ink,
        dragHandle = {
            BottomSheetDefaults.DragHandle(color = PPColor.Ink40.copy(alpha = 0.4f))
        },
    ) {
        SharedAlbumPickerSheetContent(
            sharedAlbums = sharedAlbums,
            maxHeightDp = maxHeightDp,
            onPick = onPick,
        )
    }
}

@Composable
internal fun SharedAlbumPickerSheetContent(
    sharedAlbums: List<AlbumSummary>,
    maxHeightDp: Int,
    onPick: (AlbumSummary) -> Unit,
) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(max = maxHeightDp.dp)
            .padding(bottom = 16.dp)
            .testTag("shared_album_picker_sheet"),
    ) {
        Text(
            text = stringResource(R.string.albums_picker_title),
            style = MaterialTheme.typography.titleMedium,
            color = PPColor.Ink,
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = PPSize.PageGutter, vertical = 12.dp),
        )
        HorizontalDivider(color = PPColor.Border)
        if (sharedAlbums.isEmpty()) {
            Text(
                text = stringResource(R.string.albums_picker_empty),
                style = MaterialTheme.typography.bodyMedium,
                color = PPColor.Ink60,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = PPSize.PageGutter, vertical = 20.dp),
            )
        } else {
            LazyColumn(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f, fill = false)
                    .background(PPColor.Paper)
                    .testTag("shared_album_picker_list"),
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
                        modifier = Modifier
                            .clickable { onPick(album) }
                            .testTag("shared_album_picker_item_${album.albumId}"),
                    )
                    HorizontalDivider(color = PPColor.Border)
                }
            }
        }
    }
}

private enum class BatchSaveItemOutcome {
    SAVED,
    ALREADY_EXISTED,
    FAILED,
}

/** 只读查找本地已完整缓存的原片（视频查桶 3，静态图查桶 4），不回灌、不修改既有缓存。 */
internal fun findCompleteCachedVideoFile(context: Context, asset: AssetMeta): File? {
    if (asset.bytes <= 0L) return null
    val cache = AppMediaCache.get(context)
    if (asset.mediaType.startsWith("video")) {
        val key = "video-${asset.hash.take(16)}.mp4"
        val file = cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, key) ?: return null
        return file.takeIf { it.isFile && it.length() == asset.bytes }
    }
    return findCompleteOriginalInBucket(cache, asset.hash, asset.bytes)
}

private fun SaveResult.toBatchOutcome(): BatchSaveItemOutcome =
    if (alreadyExisted) BatchSaveItemOutcome.ALREADY_EXISTED else BatchSaveItemOutcome.SAVED

private suspend inline fun runPostSaveCallbackSafely(
    asset: AssetMeta,
    result: SaveResult,
    onSavedToGallery: suspend (AssetMeta, SaveResult) -> Unit,
) {
    try {
        onSavedToGallery(asset, result)
    } catch (e: CancellationException) {
        throw e
    } catch (_: Throwable) {
        // 相册已写入成功；后置登记或晋升清桶异常不得触发重复回退保存或误报失败。
    }
}

internal suspend fun executeBatchSave(
    assets: List<AssetMeta>,
    localNodeId: String?,
    stagingDir: File,
    maxConcurrency: Int = BATCH_MAX_CONCURRENCY,
    isAlreadySaved: suspend (AssetMeta) -> Boolean,
    resolveLocalUri: suspend (AssetMeta, Boolean) -> String?,
    saveLocalUri: suspend (String, AssetMeta) -> SaveResult,
    findCachedVideo: (AssetMeta) -> File?,
    fetchToTemp: suspend (AssetMeta, Boolean, File) -> File,
    saveFile: suspend (File, AssetMeta) -> SaveResult,
    onProgress: suspend (completed: Int, total: Int) -> Unit = { _, _ -> },
    onSavedToGallery: suspend (AssetMeta, SaveResult) -> Unit = { _, _ -> },
    releaseCachedHandle: (AssetMeta) -> Unit = {},
): BatchSaveSummary {
    if (assets.isEmpty()) return BatchSaveSummary()
    stagingDir.mkdirs()
    val total = assets.size
    val completed = AtomicInteger(0)
    val semaphore = Semaphore(maxConcurrency.coerceAtLeast(1))
    val outcomes = try {
        coroutineScope {
            assets.mapIndexed { index, asset ->
                async {
                    semaphore.withPermit {
                        val isMine = localNodeId?.let { asset.srcDevice == it } == true
                        val outcome = try {
                            if (isAlreadySaved(asset)) {
                                BatchSaveItemOutcome.ALREADY_EXISTED
                            } else {
                                var directOutcome: BatchSaveItemOutcome? = null
                                // 移除 isMine 硬门控：家人设备照片存回本机后同样走 L1 直读免重下。
                                val localUri = runCatching { resolveLocalUri(asset, isMine) }.getOrNull()
                                if (!localUri.isNullOrBlank()) {
                                    val savedResult = try {
                                        saveLocalUri(localUri, asset)
                                    } catch (e: CancellationException) {
                                        throw e
                                    } catch (_: Throwable) {
                                        // 本机读取失效或权限受限，安全回退到缓存或远端下载。
                                        null
                                    }
                                    if (savedResult != null) {
                                        directOutcome = savedResult.toBatchOutcome()
                                        runPostSaveCallbackSafely(asset, savedResult, onSavedToGallery)
                                    }
                                }
                                if (directOutcome == null) {
                                    val cachedFile = findCachedVideo(asset)
                                    if (cachedFile != null) {
                                        val savedResult = try {
                                            saveFile(cachedFile, asset)
                                        } catch (e: CancellationException) {
                                            throw e
                                        } catch (_: Throwable) {
                                            null
                                        } finally {
                                            releaseCachedHandle(asset)
                                        }
                                        if (savedResult != null) {
                                            directOutcome = savedResult.toBatchOutcome()
                                            runPostSaveCallbackSafely(asset, savedResult, onSavedToGallery)
                                        }
                                    }
                                }
                                directOutcome ?: run {
                                    val tempFile = File(stagingDir, "save-$index-${asset.hash.take(16)}-${System.nanoTime()}")
                                    try {
                                        val fetched = fetchToTemp(asset, isMine, tempFile)
                                        val effectiveAsset = if (asset.bytes > 0L) asset else asset.copy(bytes = fetched.length())
                                        val res = saveFile(fetched, effectiveAsset)
                                        runPostSaveCallbackSafely(effectiveAsset, res, onSavedToGallery)
                                        res.toBatchOutcome()
                                    } finally {
                                        runCatching { tempFile.delete() }
                                    }
                                }
                            }
                        } catch (e: CancellationException) {
                            throw e
                        } catch (_: Throwable) {
                            BatchSaveItemOutcome.FAILED
                        }
                        val doneCount = completed.incrementAndGet()
                        onProgress(doneCount, total)
                        outcome
                    }
                }
            }.awaitAll()
        }
    } finally {
        deleteBatchDirectoryRecursively(stagingDir)
    }
    var saved = 0
    var existing = 0
    var failed = 0
    for (outcome in outcomes) {
        when (outcome) {
            BatchSaveItemOutcome.SAVED -> saved++
            BatchSaveItemOutcome.ALREADY_EXISTED -> existing++
            BatchSaveItemOutcome.FAILED -> failed++
        }
    }
    return BatchSaveSummary(saved = saved, alreadyExisted = existing, failed = failed)
}

private val batchDirSeq = AtomicLong(0L)

internal fun createBatchSaveStagingDir(rootShareDir: File): File =
    File(rootShareDir, "batch-save-${System.nanoTime()}-${batchDirSeq.incrementAndGet()}")

internal fun createBatchShareDir(rootShareDir: File): File =
    File(rootShareDir, "batch-share-${System.nanoTime()}-${batchDirSeq.incrementAndGet()}")

internal fun deleteBatchDirectoryRecursively(dir: File) {
    runCatching { dir.deleteRecursively() }
}

/**
 * 进程内活跃批量分享目录注册表：
 * - 正在分享中的 `batch-share-*` 目录受保护不会被清扫误删；
 * - 进程重建或前次分享异常残留的孤立 `batch-share-*` 目录会在新分享创建或安全时机被清扫，守住 1x 占盘。
 */
internal object ActiveBatchShareRegistry {
    private val transientPrefixes = listOf(
        "batch-share-",
        "batch-save-",
        "single-share-",
        "session-oversized-",
    )
    private val activePaths = Collections.synchronizedSet(HashSet<String>())

    private fun keyOf(dir: File): String = runCatching { dir.canonicalPath }.getOrElse { dir.absolutePath }

    fun register(dir: File) {
        activePaths.add(keyOf(dir))
    }

    fun unregister(dir: File) {
        activePaths.remove(keyOf(dir))
    }

    fun isActive(dir: File): Boolean = keyOf(dir) in activePaths

    fun sweepOrphanedShareDirs(rootShareDir: File): Int {
        val children = rootShareDir.listFiles() ?: return 0
        var removed = 0
        for (child in children) {
            val isTransient = child.isDirectory && transientPrefixes.any { child.name.startsWith(it) }
            if (isTransient && !isActive(child)) {
                deleteBatchDirectoryRecursively(child)
                if (!child.exists()) removed++
            }
        }
        return removed
    }

    internal fun clearForTests() {
        activePaths.clear()
    }
}

internal data class PreparedBatchShare(
    val batchDir: File,
    val items: List<Pair<File, AssetMeta>>,
)

/** 批量存回系统相册的执行器（3 路受限并发、L1 验活预判重、L2 桶 3/桶 4 零网络复用、隔离单张 staging 不回灌桶 4、晋升即清桶）。 */
internal suspend fun runBatchSaveToGallery(
    context: Context,
    localMedia: LocalFirstLoader<Bitmap>,
    assets: List<AssetMeta>,
    localNodeId: String?,
    coordinator: OriginalAssetCoordinator? = null,
    localLibrary: LocalLibraryPort = AppOriginalServices.localLibrary(context),
    onProgress: suspend (completed: Int, total: Int) -> Unit = { _, _ -> },
): BatchSaveSummary {
    val cache = AppMediaCache.get(context)
    val stagingDir = createBatchSaveStagingDir(shareDir(context))
    return executeBatchSave(
        assets = assets,
        localNodeId = localNodeId,
        stagingDir = stagingDir,
        maxConcurrency = BATCH_MAX_CONCURRENCY,
        isAlreadySaved = { asset ->
            val hit = runCatching { localLibrary.resolveValidLocalOriginal(asset) }.getOrNull()
            hit?.source == LocalGallerySource.SAVED_GALLERY
        },
        resolveLocalUri = { asset, isMine ->
            localLibrary.resolveValidLocalOriginal(asset)?.uri ?: localMedia.localOriginalUri(asset, isMine)
        },
        saveLocalUri = { uri, asset -> saveUriToGallery(context, Uri.parse(uri), asset) },
        findCachedVideo = { asset ->
            val file = findCompleteCachedVideoFile(context, asset)
            if (file != null && !asset.mediaType.startsWith("video")) {
                cache.protect(originalBucketPrefix(asset.hash))
            }
            file
        },
        fetchToTemp = { asset, isMine, dest ->
            if (coordinator != null) {
                coordinator.downloadToIsolatedStaging(
                    asset = asset,
                    dest = dest,
                    requiredFreeBytes = requiredFreeBytesForSave(asset.bytes),
                    isForSave = true,
                )
            } else {
                localMedia.fetchOriginal(asset, isMine, dest)
            }
        },
        saveFile = { file, asset -> saveToGallery(context, file, asset) },
        onProgress = onProgress,
        onSavedToGallery = { asset, res ->
            val uriStr = res.uri.toString()
            localLibrary.recordSavedToGallery(asset.hash, uriStr, asset.bytes)
            if (!asset.mediaType.startsWith("video")) {
                if (coordinator != null) {
                    coordinator.evictBucket4OnGalleryPromotion(asset.hash, uriStr, asset.bytes)
                } else {
                    cache.removeByPrefixIfUnprotected(CacheBucket.ORIGINALS, originalBucketPrefix(asset.hash))
                }
            }
        },
        releaseCachedHandle = { asset ->
            if (!asset.mediaType.startsWith("video")) {
                cache.unprotect(originalBucketPrefix(asset.hash))
            }
        },
    )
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

internal suspend fun executeBatchPrepareShare(
    assets: List<AssetMeta>,
    localNodeId: String?,
    shareDirectory: File,
    maxConcurrency: Int = BATCH_MAX_CONCURRENCY,
    findCachedVideo: (AssetMeta) -> File?,
    fetchToTemp: suspend (AssetMeta, Boolean, File) -> File,
    onProgress: suspend (completed: Int, total: Int) -> Unit = { _, _ -> },
    copyLocalHitToTemp: suspend (AssetMeta, File) -> Boolean = { _, _ -> false },
    releaseCachedHandle: (AssetMeta) -> Unit = {},
): PreparedBatchShare {
    shareDirectory.mkdirs()
    if (assets.isEmpty()) {
        deleteBatchDirectoryRecursively(shareDirectory)
        return PreparedBatchShare(batchDir = shareDirectory, items = emptyList())
    }
    val total = assets.size
    val completed = AtomicInteger(0)
    val semaphore = Semaphore(maxConcurrency.coerceAtLeast(1))
    val createdFiles = Collections.synchronizedList(ArrayList<File>(total))
    return try {
        val items = coroutineScope {
            assets.mapIndexed { index, asset ->
                async {
                    semaphore.withPermit {
                        val isMine = localNodeId?.let { asset.srcDevice == it } == true
                        val dest = File(shareDirectory, "share-$index-${asset.hash.take(16)}")
                        createdFiles.add(dest)
                        val preparedFile = if (runCatching { copyLocalHitToTemp(asset, dest) }.getOrDefault(false)) {
                            dest
                        } else {
                            val cachedFile = findCachedVideo(asset)
                            if (cachedFile != null) {
                                try {
                                    runCatching {
                                        withContext(Dispatchers.IO) {
                                            cachedFile.copyTo(dest, overwrite = true)
                                            dest
                                        }
                                    }.getOrElse {
                                        fetchToTemp(asset, isMine, dest)
                                    }
                                } finally {
                                    releaseCachedHandle(asset)
                                }
                            } else {
                                fetchToTemp(asset, isMine, dest)
                            }
                        }
                        if (preparedFile != dest) {
                            createdFiles.add(preparedFile)
                        }
                        val doneCount = completed.incrementAndGet()
                        onProgress(doneCount, total)
                        preparedFile to asset
                    }
                }
            }.awaitAll()
        }
        PreparedBatchShare(batchDir = shareDirectory, items = items)
    } catch (t: Throwable) {
        synchronized(createdFiles) {
            for (file in createdFiles) {
                runCatching { file.delete() }
            }
        }
        deleteBatchDirectoryRecursively(shareDirectory)
        throw t
    }
}

/** 批量分享准备：3 路受限并发，按 `L1 -> L2 桶 3/桶 4 -> 独立会话目录 batch-share-<id>/` 隔离准备（不受桶 4 配额驱逐）。 */
internal suspend fun prepareBatchShareFiles(
    context: Context,
    localMedia: LocalFirstLoader<Bitmap>,
    assets: List<AssetMeta>,
    localNodeId: String?,
    coordinator: OriginalAssetCoordinator? = null,
    localLibrary: LocalLibraryPort = AppOriginalServices.localLibrary(context),
    onProgress: suspend (completed: Int, total: Int) -> Unit = { _, _ -> },
): PreparedBatchShare {
    val cache = AppMediaCache.get(context)
    val rootShareDir = shareDir(context)
    val dir = createBatchShareDir(rootShareDir)
    ActiveBatchShareRegistry.register(dir)
    ActiveBatchShareRegistry.sweepOrphanedShareDirs(rootShareDir)
    return try {
        executeBatchPrepareShare(
            assets = assets,
            localNodeId = localNodeId,
            shareDirectory = dir,
            maxConcurrency = BATCH_MAX_CONCURRENCY,
            findCachedVideo = { asset ->
                val file = findCompleteCachedVideoFile(context, asset)
                if (file != null && !asset.mediaType.startsWith("video")) {
                    cache.protect(originalBucketPrefix(asset.hash))
                }
                file
            },
            fetchToTemp = { asset, isMine, dest ->
                if (coordinator != null) {
                    coordinator.downloadToIsolatedStaging(
                        asset = asset,
                        dest = dest,
                        requiredFreeBytes = requiredFreeBytesForViewOrShare(asset.bytes),
                    )
                } else {
                    localMedia.fetchOriginal(asset, isMine, dest)
                }
            },
            onProgress = onProgress,
            copyLocalHitToTemp = { asset, dest ->
                val hit = runCatching { localLibrary.resolveValidLocalOriginal(asset) }.getOrNull()
                hit != null && localLibrary.copyLocalOriginal(hit, dest)
            },
            releaseCachedHandle = { asset ->
                if (!asset.mediaType.startsWith("video")) {
                    cache.unprotect(originalBucketPrefix(asset.hash))
                }
            },
        ).also { prepared ->
            if (prepared.items.isEmpty()) {
                ActiveBatchShareRegistry.unregister(dir)
            }
        }
    } catch (t: Throwable) {
        ActiveBatchShareRegistry.unregister(dir)
        throw t
    }
}

/** 非多选状态下（如相册详情顶部 `+` 加图确认后）展示忙碌进度条，不阻塞返回导航。 */
@Composable
internal fun AlbumDetailBusyBar(
    busyStatus: BatchBusyStatus,
    modifier: Modifier = Modifier,
) {
    val statusText = when (busyStatus) {
        is BatchBusyStatus.Saving -> stringResource(
            R.string.batch_saving_progress,
            busyStatus.completed,
            busyStatus.total,
        )
        is BatchBusyStatus.Sharing -> stringResource(
            R.string.batch_sharing_progress,
            busyStatus.completed,
            busyStatus.total,
        )
        BatchBusyStatus.AddingToAlbum -> stringResource(R.string.batch_adding_to_album)
        BatchBusyStatus.RemovingFromAlbum -> stringResource(R.string.batch_removing_from_album)
        BatchBusyStatus.RemovingFromPhone -> stringResource(R.string.batch_removing_from_phone)
    }
    Surface(
        color = PPColor.Paper,
        modifier = modifier.fillMaxWidth().testTag("album_detail_busy_bar"),
    ) {
        Column(Modifier.fillMaxWidth()) {
            HorizontalDivider(color = PPColor.Border)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = PPSize.PageGutter, vertical = 10.dp)
                    .semantics { liveRegion = LiveRegionMode.Polite }
                    .testTag("album_detail_busy_status"),
                horizontalArrangement = Arrangement.Center,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                CircularProgressIndicator(
                    modifier = Modifier.size(16.dp).testTag("album_detail_busy_indicator"),
                    strokeWidth = 2.dp,
                    color = PPColor.Ink,
                )
                Spacer(Modifier.width(8.dp))
                Text(
                    text = statusText,
                    style = MaterialTheme.typography.bodySmall,
                    color = PPColor.Ink60,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.testTag("album_detail_busy_text"),
                )
            }
        }
    }
}
