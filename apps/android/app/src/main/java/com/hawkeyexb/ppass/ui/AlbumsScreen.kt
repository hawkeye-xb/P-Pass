package com.hawkeyexb.ppass.ui

import android.graphics.Bitmap
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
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
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.LocalFirstLoader
import com.hawkeyexb.ppass.backup.loadLocalBackupAlbumSnapshots
import com.hawkeyexb.ppass.proto.AlbumItemMeta
import com.hawkeyexb.ppass.proto.AlbumSummary
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.ThumbSize
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * 独立「相册」一级页：
 * - 分为「公共相册」与「我的相册（来源相册）」两个区块；
 * - 无框圆角封面图 + 下方标题与张数副标题（不套粗边框大盒子）；
 * - 读走离线快照，写操作（新建/改名/删相册/加图/移出）要求电脑在线并在离线时给清晰提示。
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AlbumsScreen(
    holder: TimelineSubscriptionHolder,
    connection: ConnectionState,
    onViewerOpenChange: (Boolean) -> Unit = {},
    onDetailOpenChange: (Boolean) -> Unit = {},
    onOpenBackupScope: () -> Unit = {},
    onShowNotice: (String) -> Unit = {},
    motionClipResolver: MotionClipResolver = MotionClipResolver.FromProto,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val loader = holder.loader
    val localMedia = rememberLocalSourceLoader(loader, context)
    val localNodeId = loader?.localNodeIdHex()
    val isOnline = connection.isConnected

    var localMirrors by remember { mutableStateOf<List<LocalSourceAlbumMirror>>(emptyList()) }
    LaunchedEffect(holder.refreshGeneration, holder.items.size, holder.albums.albumsRev) {
        localMirrors = withContext(Dispatchers.IO) {
            runCatching { loadLocalBackupAlbumSnapshots(context) }
                .getOrDefault(emptyList())
                .map { snap ->
                    LocalSourceAlbumMirror(
                        bucketId = snap.bucketId,
                        name = snap.name,
                        confirmedHashes = snap.confirmedHashes,
                        coverHash = snap.coverHash,
                    )
                }
        }
    }

    val sections = remember(holder.albums, localNodeId, localMirrors) {
        partitionAlbums(holder.albums.albums, localNodeId, localMirrors)
    }
    var openedAlbumId by remember { mutableStateOf<String?>(null) }
    val openedAlbum = remember(openedAlbumId, sections) {
        openedAlbumId?.let { id ->
            sections.shared.firstOrNull { it.albumId == id }
                ?: sections.mine.firstOrNull { it.albumId == id }
        }
    }
    val openedLocalMirror = remember(openedAlbum, localMirrors) {
        openedAlbum?.let { findMatchingLocalMirror(it, localMirrors) }
    }
    var showCreateDialog by remember { mutableStateOf(false) }

    LaunchedEffect(openedAlbum != null) {
        onDetailOpenChange(openedAlbum != null)
    }
    DisposableEffect(Unit) {
        onDispose {
            onDetailOpenChange(false)
            onViewerOpenChange(false)
        }
    }

    if (openedAlbum != null) {
        BackHandler { openedAlbumId = null }
        AlbumDetailScreen(
            album = openedAlbum,
            localMirror = openedLocalMirror,
            holder = holder,
            loader = loader,
            localMedia = localMedia,
            localNodeId = localNodeId,
            isOnline = isOnline,
            sharedAlbums = sections.shared,
            onBack = { openedAlbumId = null },
            onViewerOpenChange = onViewerOpenChange,
            onShowNotice = onShowNotice,
            motionClipResolver = motionClipResolver,
        )
        return
    }

    if (showCreateDialog) {
        AlbumNameDialog(
            title = stringResource(R.string.albums_create_title),
            initialName = "",
            onDismiss = { showCreateDialog = false },
            onConfirm = { name ->
                showCreateDialog = false
                if (!canCreateSharedAlbum(isOnline)) {
                    onShowNotice(context.getString(R.string.albums_offline_write_blocked))
                    return@AlbumNameDialog
                }
                scope.launch {
                    val created = runCatching { loader?.createSharedAlbum(name) }.getOrNull()
                    if (created != null) {
                        holder.refreshAlbums()
                    } else {
                        onShowNotice(context.getString(R.string.albums_op_failed))
                    }
                }
            },
        )
    }

    Column(Modifier.fillMaxSize().background(PPColor.Paper)) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = PPSize.PageGutter, vertical = 12.dp),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = stringResource(R.string.tab_albums),
                style = MaterialTheme.typography.headlineSmall,
                color = PPColor.Ink,
                modifier = Modifier.semantics { heading() },
            )
            TextButton(
                onClick = {
                    if (!canCreateSharedAlbum(isOnline)) {
                        onShowNotice(context.getString(R.string.albums_offline_write_blocked))
                    } else {
                        showCreateDialog = true
                    }
                },
                modifier = Modifier.testTag("albums_create_btn"),
            ) {
                Icon(
                    imageVector = Icons.Filled.Add,
                    contentDescription = null,
                    tint = if (isOnline) PPColor.Ink else PPColor.Ink40,
                    modifier = Modifier.size(18.dp),
                )
                Spacer(Modifier.width(4.dp))
                Text(
                    text = stringResource(R.string.albums_create_action),
                    style = MaterialTheme.typography.labelLarge,
                    color = if (isOnline) PPColor.Ink else PPColor.Ink40,
                )
            }
        }

        if (!isOnline) {
            Text(
                text = stringResource(R.string.albums_offline_readonly_hint),
                style = MaterialTheme.typography.bodySmall,
                color = PPColor.Ink40,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = PPSize.PageGutter, vertical = 4.dp)
                    .semantics { liveRegion = LiveRegionMode.Polite },
            )
        }

        PullToRefreshBox(
            isRefreshing = holder.refreshing,
            onRefresh = { holder.refresh() },
            modifier = Modifier.fillMaxWidth().weight(1f),
        ) {
            LazyVerticalGrid(
                columns = GridCells.Fixed(2),
                modifier = Modifier.fillMaxSize(),
                contentPadding = PaddingValues(
                    start = PPSize.PageGutter,
                    end = PPSize.PageGutter,
                    top = 8.dp,
                    bottom = 24.dp,
                ),
                horizontalArrangement = Arrangement.spacedBy(14.dp),
                verticalArrangement = Arrangement.spacedBy(18.dp),
            ) {
                item(key = "hdr-shared", span = { GridItemSpan(2) }) {
                    Text(
                        text = stringResource(R.string.albums_section_shared),
                        style = MaterialTheme.typography.titleMedium,
                        color = PPColor.Ink,
                        modifier = Modifier.padding(top = 4.dp).semantics { heading() },
                    )
                }
                if (sections.shared.isEmpty()) {
                    item(key = "empty-shared", span = { GridItemSpan(2) }) {
                        Text(
                            text = stringResource(R.string.albums_shared_empty),
                            style = MaterialTheme.typography.bodyMedium,
                            color = PPColor.Ink40,
                            modifier = Modifier.padding(vertical = 8.dp),
                        )
                    }
                } else {
                    items(sections.shared, key = { "shared-${it.albumId}" }) { album ->
                        AlbumCoverTile(
                            album = album,
                            loader = loader,
                            onClick = { openedAlbumId = album.albumId },
                        )
                    }
                }

                item(key = "hdr-mine", span = { GridItemSpan(2) }) {
                    MyAlbumsSectionHeader(onOpenBackupScope = onOpenBackupScope)
                }
                if (sections.mine.isEmpty()) {
                    item(key = "empty-mine", span = { GridItemSpan(2) }) {
                        Text(
                            text = stringResource(R.string.albums_mine_empty),
                            style = MaterialTheme.typography.bodyMedium,
                            color = PPColor.Ink40,
                            modifier = Modifier.padding(vertical = 8.dp),
                        )
                    }
                } else {
                    items(sections.mine, key = { "mine-${it.albumId}" }) { album ->
                        AlbumCoverTile(
                            album = album,
                            loader = loader,
                            onClick = { openedAlbumId = album.albumId },
                        )
                    }
                }
            }
        }
    }
}

/** 「我的相册」分组头部：标题 + 右侧「备份范围 ›」直达入口 + 来源只读副标题。 */
@Composable
internal fun MyAlbumsSectionHeader(
    onOpenBackupScope: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val spec = remember { myAlbumsHeaderSpec() }
    Column(modifier.fillMaxWidth().padding(top = 8.dp)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = stringResource(spec.titleRes),
                style = MaterialTheme.typography.titleMedium,
                color = PPColor.Ink,
                modifier = Modifier.weight(1f).semantics { heading() },
            )
            TextButton(
                onClick = onOpenBackupScope,
                contentPadding = PaddingValues(horizontal = 6.dp, vertical = 4.dp),
                modifier = Modifier.testTag("albums_mine_scope_btn"),
            ) {
                Text(
                    text = stringResource(spec.scopeActionRes),
                    style = MaterialTheme.typography.labelLarge,
                    color = PPColor.Ink60,
                )
                Spacer(Modifier.width(2.dp))
                Text(
                    text = spec.scopeChevron,
                    style = MaterialTheme.typography.labelLarge,
                    color = PPColor.Ink40,
                )
            }
        }
        Spacer(Modifier.height(2.dp))
        Text(
            text = stringResource(spec.subtitleRes),
            style = MaterialTheme.typography.bodySmall,
            color = PPColor.Ink40,
            modifier = Modifier.testTag("albums_mine_subtitle"),
        )
    }
}

/** 无框圆角封面图 + 下方标题与张数副标题。 */
@Composable
private fun AlbumCoverTile(
    album: AlbumSummary,
    loader: TimelineLoader?,
    onClick: () -> Unit,
) {
    val coverHash = album.coverHash
    val cacheKey = coverHash?.let { "$it/256" }
    @Suppress("ProduceStateDoesNotAssignValue")
    val coverBmp by produceState<Bitmap?>(
        initialValue = cacheKey?.let { thumbCache.get(it) },
        key1 = coverHash,
    ) {
        if (coverHash.isNullOrBlank()) {
            value = null
            return@produceState
        }
        value = resolveThumbTile(current = value, cacheKey = "$coverHash/256") {
            runCatching { loader?.thumb(coverHash, ThumbSize.S256) }.getOrNull()
        }
    }
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .testTag("album_tile_${album.albumId}"),
    ) {
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .aspectRatio(4f / 3f)
                .clip(RoundedCornerShape(14.dp))
                .background(PPColor.Linen),
            contentAlignment = Alignment.Center,
        ) {
            val bmp = coverBmp
            if (bmp != null) {
                Image(
                    bitmap = bmp.asImageBitmap(),
                    contentDescription = album.name,
                    modifier = Modifier.fillMaxSize(),
                    contentScale = ContentScale.Crop,
                )
            }
        }
        Spacer(Modifier.height(6.dp))
        Text(
            text = album.name,
            style = MaterialTheme.typography.titleSmall,
            color = PPColor.Ink,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
        Text(
            text = stringResource(R.string.albums_item_count, album.itemCount.toInt()),
            style = MaterialTheme.typography.bodySmall,
            color = PPColor.Ink40,
            maxLines = 1,
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
private fun AlbumDetailScreen(
    album: AlbumSummary,
    localMirror: LocalSourceAlbumMirror?,
    holder: TimelineSubscriptionHolder,
    loader: TimelineLoader?,
    localMedia: LocalFirstLoader<Bitmap>,
    localNodeId: String?,
    isOnline: Boolean,
    sharedAlbums: List<AlbumSummary>,
    onBack: () -> Unit,
    onViewerOpenChange: (Boolean) -> Unit,
    onShowNotice: (String) -> Unit,
    motionClipResolver: MotionClipResolver = MotionClipResolver.FromProto,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val perms = remember(album, localNodeId, isOnline) {
        albumPermissionsOf(album, localNodeId, isOnline)
    }

    var albumItems by remember(album.albumId) { mutableStateOf<List<AlbumItemMeta>>(emptyList()) }
    var loading by remember(album.albumId) { mutableStateOf(true) }
    var reloadTick by remember(album.albumId) { mutableIntStateOf(0) }
    var viewer by remember(album.albumId) { mutableStateOf<MediaViewerSession?>(null) }
    var multiSelect by remember(album.albumId) { mutableStateOf(MultiSelectState()) }
    var batchBusy by remember { mutableStateOf(false) }
    var showRenameDialog by remember { mutableStateOf(false) }
    var showDeleteConfirm by remember { mutableStateOf(false) }
    var showAddPhotosDialog by remember { mutableStateOf(false) }
    var showTargetAlbumPicker by remember { mutableStateOf(false) }

    val shareLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.StartActivityForResult(),
    ) {
        shareDir(context).listFiles()?.forEach { if (it.isFile) it.delete() }
    }

    LaunchedEffect(album.albumId, album.rev, reloadTick, localMirror, holder.items) {
        if (isLocalMirrorAlbum(album)) {
            albumItems = localMirror?.let {
                resolveLocalMirrorAlbumItems(it, holder.items, localNodeId)
            }.orEmpty()
            loading = false
            return@LaunchedEffect
        }
        loading = true
        val reply = runCatching { loader?.albumItems(album.albumId, cursor = null, limit = 200) }.getOrNull()
        if (reply != null) {
            albumItems = if (album.kind == ALBUM_KIND_SOURCE) {
                mergeSourceAlbumItems(reply.items, localMirror, holder.items, localNodeId)
            } else {
                reply.items
            }
        } else if (album.kind == ALBUM_KIND_SOURCE && localMirror != null) {
            albumItems = resolveLocalMirrorAlbumItems(localMirror, holder.items, localNodeId)
        }
        loading = false
    }

    val assets = remember(albumItems) { albumItems.map { it.asset } }
    val updateViewer: (MediaViewerSession?) -> Unit = { next ->
        val resolved = if (loader != null) next else null
        viewer = resolved
        onViewerOpenChange(resolved != null)
    }

    val currentViewer = viewer
    if (currentViewer != null && loader != null) {
        BackHandler { updateViewer(null) }
        MediaViewer(
            loader = loader,
            localMedia = localMedia,
            session = currentViewer,
            localNodeId = localNodeId,
            motionClipResolver = motionClipResolver,
        ) { updateViewer(null) }
        return
    }

    if (showRenameDialog) {
        AlbumNameDialog(
            title = stringResource(R.string.albums_rename_title),
            initialName = album.name,
            onDismiss = { showRenameDialog = false },
            onConfirm = { newName ->
                showRenameDialog = false
                if (!perms.canRename) {
                    onShowNotice(context.getString(R.string.albums_offline_write_blocked))
                    return@AlbumNameDialog
                }
                scope.launch {
                    val renamed = runCatching { loader?.renameSharedAlbum(album.albumId, newName) }.getOrNull()
                    if (renamed != null) {
                        holder.refreshAlbums()
                    } else {
                        onShowNotice(context.getString(R.string.albums_op_failed))
                    }
                }
            },
        )
    }

    if (showDeleteConfirm) {
        AlertDialog(
            onDismissRequest = { showDeleteConfirm = false },
            title = {
                Text(
                    text = stringResource(R.string.albums_delete_confirm_title, album.name),
                    style = MaterialTheme.typography.titleMedium,
                )
            },
            text = {
                Text(
                    text = stringResource(R.string.albums_delete_confirm_body),
                    style = MaterialTheme.typography.bodyMedium,
                    color = PPColor.Ink60,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showDeleteConfirm = false
                        if (!perms.canDelete) {
                            onShowNotice(context.getString(R.string.albums_offline_write_blocked))
                            return@TextButton
                        }
                        scope.launch {
                            val deleted = runCatching { loader?.deleteSharedAlbum(album.albumId) }.getOrNull()
                            if (deleted?.deleted == true) {
                                holder.refreshAlbums()
                                onShowNotice(context.getString(R.string.albums_deleted_notice))
                                onBack()
                            } else {
                                onShowNotice(context.getString(R.string.albums_op_failed))
                            }
                        }
                    },
                ) {
                    Text(
                        text = stringResource(R.string.albums_delete_action),
                        style = MaterialTheme.typography.labelLarge,
                        color = PPColor.Act,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { showDeleteConfirm = false }) {
                    Text(
                        text = stringResource(R.string.batch_cancel_action),
                        style = MaterialTheme.typography.labelLarge,
                        color = PPColor.Ink,
                    )
                }
            },
        )
    }

    if (showAddPhotosDialog) {
        AddPhotosToAlbumDialog(
            candidates = holder.items,
            existingHashes = remember(albumItems) { albumItems.map { it.asset.hash }.toSet() },
            localMedia = localMedia,
            localNodeId = localNodeId,
            motionClipResolver = motionClipResolver,
            onDismiss = { showAddPhotosDialog = false },
            onConfirm = { pickedHashes ->
                showAddPhotosDialog = false
                if (!perms.canAddItems) {
                    onShowNotice(context.getString(R.string.albums_offline_write_blocked))
                    return@AddPhotosToAlbumDialog
                }
                if (pickedHashes.isEmpty()) return@AddPhotosToAlbumDialog
                scope.launch {
                    val reply = runCatching { loader?.addAlbumItems(album.albumId, pickedHashes) }.getOrNull()
                    if (reply != null) {
                        holder.refreshAlbums()
                        reloadTick++
                        onShowNotice(context.getString(R.string.albums_added_notice, reply.added.toInt()))
                    } else {
                        onShowNotice(context.getString(R.string.albums_op_failed))
                    }
                }
            },
        )
    }

    if (showTargetAlbumPicker) {
        SharedAlbumPickerDialog(
            sharedAlbums = sharedAlbums,
            onDismiss = { showTargetAlbumPicker = false },
            onPick = { target ->
                showTargetAlbumPicker = false
                val hashes = multiSelect.selectedHashes.toList()
                if (!isOnline) {
                    onShowNotice(context.getString(R.string.albums_offline_write_blocked))
                    return@SharedAlbumPickerDialog
                }
                scope.launch {
                    val reply = runCatching { loader?.addAlbumItems(target.albumId, hashes) }.getOrNull()
                    if (reply != null) {
                        holder.refreshAlbums()
                        multiSelect = multiSelect.clear()
                        onShowNotice(context.getString(R.string.albums_added_notice, reply.added.toInt()))
                    } else {
                        onShowNotice(context.getString(R.string.albums_op_failed))
                    }
                }
            },
        )
    }

    Scaffold(
        containerColor = PPColor.Paper,
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = PPColor.Paper,
                    titleContentColor = PPColor.Ink,
                ),
                navigationIcon = {
                    IconButton(
                        onClick = {
                            if (multiSelect.active) multiSelect = multiSelect.clear() else onBack()
                        },
                    ) {
                        Icon(
                            imageVector = Icons.AutoMirrored.Filled.ArrowBack,
                            contentDescription = stringResource(R.string.back),
                            tint = PPColor.Ink,
                        )
                    }
                },
                title = {
                    Text(
                        text = if (multiSelect.active) {
                            stringResource(R.string.batch_selected_count, multiSelect.count)
                        } else {
                            album.name
                        },
                        style = MaterialTheme.typography.titleMedium,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                },
                actions = {
                    if (multiSelect.active) {
                        TextButton(onClick = { multiSelect = multiSelect.clear() }) {
                            Text(
                                text = stringResource(R.string.batch_cancel_action),
                                style = MaterialTheme.typography.labelLarge,
                                color = PPColor.Ink,
                            )
                        }
                    } else {
                        if (assets.isNotEmpty()) {
                            TextButton(onClick = { multiSelect = multiSelect.enterEmpty() }) {
                                Text(
                                    text = stringResource(R.string.batch_select_action),
                                    style = MaterialTheme.typography.labelLarge,
                                    color = PPColor.Ink,
                                )
                            }
                        }
                        if (perms.isShared) {
                            IconButton(
                                onClick = {
                                    if (!perms.canAddItems) {
                                        onShowNotice(context.getString(R.string.albums_offline_write_blocked))
                                    } else {
                                        showAddPhotosDialog = true
                                    }
                                },
                            ) {
                                Icon(
                                    imageVector = Icons.Filled.Add,
                                    contentDescription = stringResource(R.string.albums_add_photos_action),
                                    tint = if (perms.canAddItems) PPColor.Ink else PPColor.Ink40,
                                )
                            }
                        }
                        if (perms.isCreator) {
                            IconButton(
                                onClick = {
                                    if (!perms.canRename) {
                                        onShowNotice(context.getString(R.string.albums_offline_write_blocked))
                                    } else {
                                        showRenameDialog = true
                                    }
                                },
                            ) {
                                Icon(
                                    imageVector = Icons.Filled.Edit,
                                    contentDescription = stringResource(R.string.albums_rename_action),
                                    tint = if (perms.canRename) PPColor.Ink else PPColor.Ink40,
                                )
                            }
                            IconButton(
                                onClick = {
                                    if (!perms.canDelete) {
                                        onShowNotice(context.getString(R.string.albums_offline_write_blocked))
                                    } else {
                                        showDeleteConfirm = true
                                    }
                                },
                            ) {
                                Icon(
                                    imageVector = Icons.Filled.Delete,
                                    contentDescription = stringResource(R.string.albums_delete_action),
                                    tint = if (perms.canDelete) PPColor.Act else PPColor.Ink40,
                                )
                            }
                        }
                    }
                },
            )
        },
        bottomBar = {
            if (multiSelect.active) {
                val removableHashes = remember(album, albumItems, multiSelect.selectedHashes, localNodeId, isOnline) {
                    removableHashesInAlbum(album, albumItems, multiSelect.selectedHashes, localNodeId, isOnline)
                }
                BatchActionBar(
                    selectedCount = multiSelect.count,
                    busy = batchBusy,
                    showAddToAlbum = !perms.isShared,
                    addToAlbumEnabled = isOnline && sharedAlbums.isNotEmpty(),
                    showRemoveFromAlbum = perms.isShared,
                    removeEnabled = removableHashes.isNotEmpty(),
                    onSave = {
                        val targets = assets.filter { it.hash in multiSelect.selectedHashes }
                        if (targets.isEmpty() || batchBusy) return@BatchActionBar
                        batchBusy = true
                        scope.launch {
                            try {
                                val summary = runBatchSaveToGallery(context, localMedia, targets, localNodeId)
                                onShowNotice(formatBatchSaveNotice(context, summary))
                                multiSelect = multiSelect.clear()
                            } finally {
                                batchBusy = false
                            }
                        }
                    },
                    onShare = {
                        val targets = assets.filter { it.hash in multiSelect.selectedHashes }
                        if (targets.isEmpty() || batchBusy) return@BatchActionBar
                        batchBusy = true
                        scope.launch {
                            try {
                                val prepared = prepareBatchShareFiles(context, localMedia, targets, localNodeId)
                                shareLauncher.launch(
                                    shareMultipleIntent(
                                        context,
                                        prepared,
                                        context.getString(R.string.share_to),
                                    ),
                                )
                                multiSelect = multiSelect.clear()
                            } catch (_: Throwable) {
                                onShowNotice(context.getString(R.string.batch_share_failed))
                            } finally {
                                batchBusy = false
                            }
                        }
                    },
                    onAddToAlbum = { showTargetAlbumPicker = true },
                    onRemoveFromAlbum = {
                        if (removableHashes.isEmpty() || batchBusy) return@BatchActionBar
                        batchBusy = true
                        scope.launch {
                            try {
                                val reply = runCatching { loader?.removeAlbumItems(album.albumId, removableHashes) }.getOrNull()
                                if (reply != null) {
                                    holder.refreshAlbums()
                                    reloadTick++
                                    multiSelect = multiSelect.clear()
                                    onShowNotice(context.getString(R.string.albums_removed_notice, reply.removed.toInt()))
                                } else {
                                    onShowNotice(context.getString(R.string.albums_op_failed))
                                }
                            } finally {
                                batchBusy = false
                            }
                        }
                    },
                )
            }
        },
    ) { innerPadding ->
        Column(
            Modifier
                .fillMaxSize()
                .padding(innerPadding)
                .background(PPColor.Paper),
        ) {
            if (!isOnline) {
                Text(
                    text = stringResource(R.string.albums_offline_readonly_hint),
                    style = MaterialTheme.typography.bodySmall,
                    color = PPColor.Ink40,
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = PPSize.PageGutter, vertical = 6.dp),
                )
            }
            when {
                loading && assets.isEmpty() -> {
                    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        Text(
                            text = stringResource(R.string.photos_loading),
                            style = MaterialTheme.typography.bodyMedium,
                            color = PPColor.Ink40,
                        )
                    }
                }
                assets.isEmpty() -> {
                    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        Text(
                            text = stringResource(
                                if (isOnline) R.string.albums_detail_empty else R.string.albums_detail_offline_empty,
                            ),
                            style = MaterialTheme.typography.bodyMedium,
                            color = PPColor.Ink40,
                        )
                    }
                }
                else -> {
                    LazyVerticalGrid(
                        columns = GridCells.Fixed(3),
                        modifier = Modifier.fillMaxSize().padding(horizontal = PPSize.PageGutter),
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                        contentPadding = PaddingValues(top = 6.dp, bottom = 24.dp),
                    ) {
                        items(assets, key = { it.hash }) { asset ->
                            val selected = asset.hash in multiSelect.selectedHashes
                            SelectableThumbCell(
                                localMedia = localMedia,
                                asset = asset,
                                isMine = localNodeId?.let { asset.srcDevice == it } == true,
                                selectionActive = multiSelect.active,
                                selected = selected,
                                motionClip = resolveMotionClip(asset, resolver = motionClipResolver),
                                onClick = {
                                    if (multiSelect.active) {
                                        multiSelect = multiSelect.toggle(asset.hash)
                                    } else {
                                        updateViewer(MediaViewerSession.open(assets, asset.hash))
                                    }
                                },
                                onLongClick = {
                                    multiSelect = multiSelect.enterWith(asset.hash)
                                },
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun AlbumNameDialog(
    title: String,
    initialName: String,
    onDismiss: () -> Unit,
    onConfirm: (String) -> Unit,
) {
    var text by remember(initialName) { mutableStateOf(initialName) }
    val trimmed = text.trim()
    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Text(text = title, style = MaterialTheme.typography.titleMedium)
        },
        text = {
            OutlinedTextField(
                value = text,
                onValueChange = { text = it },
                singleLine = true,
                placeholder = {
                    Text(
                        text = stringResource(R.string.albums_name_placeholder),
                        style = MaterialTheme.typography.bodyMedium,
                    )
                },
                modifier = Modifier.fillMaxWidth(),
            )
        },
        confirmButton = {
            TextButton(
                enabled = trimmed.isNotEmpty(),
                onClick = { onConfirm(trimmed) },
            ) {
                Text(
                    text = stringResource(R.string.confirm_action),
                    style = MaterialTheme.typography.labelLarge,
                    color = if (trimmed.isNotEmpty()) PPColor.Ink else PPColor.Ink40,
                )
            }
        },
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

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun AddPhotosToAlbumDialog(
    candidates: List<AssetMeta>,
    existingHashes: Set<String>,
    localMedia: LocalFirstLoader<Bitmap>,
    localNodeId: String?,
    motionClipResolver: MotionClipResolver = MotionClipResolver.FromProto,
    onDismiss: () -> Unit,
    onConfirm: (List<String>) -> Unit,
) {
    val available = remember(candidates, existingHashes) {
        candidates.filter { it.hash !in existingHashes }
    }
    var picked by remember { mutableStateOf<Set<String>>(emptySet()) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Text(
                text = stringResource(R.string.albums_add_photos_title),
                style = MaterialTheme.typography.titleMedium,
            )
        },
        text = {
            if (available.isEmpty()) {
                Text(
                    text = stringResource(R.string.albums_detail_empty),
                    style = MaterialTheme.typography.bodyMedium,
                    color = PPColor.Ink40,
                )
            } else {
                LazyVerticalGrid(
                    columns = GridCells.Fixed(3),
                    modifier = Modifier.fillMaxWidth().height(320.dp),
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    items(available, key = { it.hash }) { asset ->
                        val isSelected = asset.hash in picked
                        SelectableThumbCell(
                            localMedia = localMedia,
                            asset = asset,
                            isMine = localNodeId?.let { asset.srcDevice == it } == true,
                            selectionActive = true,
                            selected = isSelected,
                            motionClip = resolveMotionClip(asset, resolver = motionClipResolver),
                            onClick = {
                                picked = if (isSelected) picked - asset.hash else picked + asset.hash
                            },
                            onLongClick = {
                                picked = if (isSelected) picked - asset.hash else picked + asset.hash
                            },
                        )
                    }
                }
            }
        },
        confirmButton = {
            TextButton(
                enabled = picked.isNotEmpty(),
                onClick = { onConfirm(picked.toList()) },
            ) {
                Text(
                    text = stringResource(R.string.confirm_action),
                    style = MaterialTheme.typography.labelLarge,
                    color = if (picked.isNotEmpty()) PPColor.Ink else PPColor.Ink40,
                )
            }
        },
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

@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun SelectableThumbCell(
    localMedia: LocalFirstLoader<Bitmap>,
    asset: AssetMeta,
    isMine: Boolean,
    selectionActive: Boolean,
    selected: Boolean,
    refreshGeneration: Int = 0,
    motionClip: MotionClipRef? = null,
    onClick: () -> Unit,
    onLongClick: () -> Unit,
) {
    val cacheKey = "${asset.hash}/256"
    @Suppress("ProduceStateDoesNotAssignValue")
    val bmp by produceState<Bitmap?>(
        initialValue = thumbCache.get(cacheKey),
        key1 = asset.hash,
        key2 = refreshGeneration,
    ) {
        value = resolveThumbTile(current = value, cacheKey = cacheKey) {
            runCatching { localMedia.thumb(asset, ThumbSize.S256, isMine) }.getOrNull()
        }
    }
    val placeholderBmp = remember(asset.thumbhash) { decodeThumbHashBitmap(asset.thumbhash) }
    val durationLabel = remember(asset.durationMs) { formatVideoDuration(asset.durationMs) }
    Box(
        Modifier
            .aspectRatio(1f)
            .clip(RoundedCornerShape(10.dp))
            .background(PPColor.Linen)
            .combinedClickable(onClick = onClick, onLongClick = onLongClick),
        contentAlignment = Alignment.Center,
    ) {
        val displayBmp = bmp ?: placeholderBmp
        if (displayBmp != null) {
            Image(
                bitmap = displayBmp.asImageBitmap(),
                contentDescription = asset.hash.take(8),
                modifier = Modifier.fillMaxSize(),
                contentScale = ContentScale.Crop,
            )
        }
        if (asset.mediaType.startsWith("video")) {
            if (durationLabel != null) {
                Box(
                    modifier = Modifier
                        .align(Alignment.BottomEnd)
                        .padding(6.dp)
                        .clip(RoundedCornerShape(6.dp))
                        .background(androidx.compose.ui.graphics.Color.Black.copy(alpha = 0.55f))
                        .padding(horizontal = 6.dp, vertical = 2.dp),
                ) {
                    Text(
                        text = durationLabel,
                        style = MaterialTheme.typography.labelSmall,
                        color = androidx.compose.ui.graphics.Color.White,
                    )
                }
            }
        } else if (shouldShowLiveBadge(asset, motionClip)) {
            LivePhotoGridBadge(Modifier.align(Alignment.BottomStart).padding(6.dp))
        }
        if (selectionActive) {
            Box(
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(6.dp)
                    .size(22.dp)
                    .clip(CircleShape)
                    .background(if (selected) PPColor.Ink else PPColor.Paper.copy(alpha = 0.78f))
                    .border(1.5.dp, if (selected) PPColor.Paper else PPColor.Ink60, CircleShape),
                contentAlignment = Alignment.Center,
            ) {
                if (selected) {
                    Icon(
                        imageVector = Icons.Filled.Check,
                        contentDescription = null,
                        tint = PPColor.Paper,
                        modifier = Modifier.size(14.dp),
                    )
                }
            }
        }
    }
}
