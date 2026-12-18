package com.hawkeyexb.ppass.ui

import android.content.IntentSender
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
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.BottomSheetDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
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
import com.hawkeyexb.ppass.backup.AppOriginalServices
import com.hawkeyexb.ppass.backup.LocalFirstLoader
import com.hawkeyexb.ppass.backup.cleanup.CleanupFilter
import com.hawkeyexb.ppass.backup.cleanup.CleanupLocalPool
import com.hawkeyexb.ppass.backup.cleanup.CleanupProjection
import com.hawkeyexb.ppass.backup.cleanup.DeviceRemovalController
import com.hawkeyexb.ppass.backup.loadLocalBackupAlbumSnapshots
import com.hawkeyexb.ppass.proto.AlbumItemMeta
import com.hawkeyexb.ppass.proto.AlbumSummary
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.ThumbSize
import com.hawkeyexb.ppass.transport.DaemonClient
import com.hawkeyexb.ppass.transport.Pairing
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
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
    /** #1732 M3：来源相册详情页顶部的内联释放入口；公共相册不传。 */
    onOpenCleanup: ((CleanupFilter) -> Unit)? = null,
    client: DaemonClient? = null,
    pairing: Pairing? = null,
    albumListGridState: LazyGridState = rememberLazyGridState(),
    detailGridStateProvider: ((String) -> LazyGridState)? = null,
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

    val updateOpenedAlbum: (String?) -> Unit = { nextId ->
        openedAlbumId = nextId
        onDetailOpenChange(nextId != null)
    }
    SideEffect {
        if (openedAlbumId != null && openedAlbum == null) {
            updateOpenedAlbum(null)
        }
    }
    DisposableEffect(Unit) {
        onDispose {
            onDetailOpenChange(false)
            onViewerOpenChange(false)
        }
    }

    if (showCreateDialog && openedAlbum == null) {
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

    OverlayPreservingHost(
        overlayVisible = openedAlbum != null,
        contentBottomInset = LocalTwoTabsBarReservedHeight.current,
        overlayTestTag = "album_detail_overlay",
        content = {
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
                state = albumListGridState,
                modifier = Modifier.fillMaxSize().testTag("albums_list_grid"),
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
                            localMedia = localMedia,
                            onClick = { updateOpenedAlbum(album.albumId) },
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
                            localMedia = localMedia,
                            onClick = { updateOpenedAlbum(album.albumId) },
                        )
                    }
                }
            }
        }
    }
        },
        overlay = {
            val activeAlbum = openedAlbum
            if (activeAlbum != null) {
                BackHandler { updateOpenedAlbum(null) }
                val cleanupFilter: (() -> Unit)? = onOpenCleanup?.let { callback ->
                    cleanupFilterForSourceAlbum(activeAlbum, openedLocalMirror)?.let { filter ->
                        { callback(filter) }
                    }
                }
                key(activeAlbum.albumId) {
                    val detailGridState = detailGridStateProvider?.invoke(activeAlbum.albumId)
                        ?: rememberSaveable(activeAlbum.albumId, saver = LazyGridState.Saver) {
                            LazyGridState()
                        }
                    AlbumDetailScreen(
                        album = activeAlbum,
                        localMirror = openedLocalMirror,
                        holder = holder,
                        loader = loader,
                        localMedia = localMedia,
                        localNodeId = localNodeId,
                        isOnline = isOnline,
                        sharedAlbums = sections.shared,
                        onBack = { updateOpenedAlbum(null) },
                        onViewerOpenChange = onViewerOpenChange,
                        onShowNotice = onShowNotice,
                        motionClipResolver = motionClipResolver,
                        onOpenCleanup = cleanupFilter?.takeIf { android.os.Build.VERSION.SDK_INT >= 30 },
                        client = client,
                        pairing = pairing,
                        gridState = detailGridState,
                    )
                }
            }
        },
    )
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

/** 相册封面缩略图加载：优先走 `localMedia`（查本机原图/系统缩略图与本地缓存再回退远端 `loader`），避免离线或刚连上时封面灰块。 */
internal suspend fun loadAlbumCoverThumb(
    coverHash: String,
    localMedia: LocalFirstLoader<Bitmap>?,
    loader: TimelineLoader?,
    cacheGet: (String) -> Bitmap? = { thumbCache.get(it) },
    cachePut: (String, Bitmap) -> Unit = { k, b -> thumbCache.put(k, b) },
): Bitmap? {
    val cacheKey = "$coverHash/${ThumbSize.S256.px}"
    return resolveThumbTile(current = null, cacheKey = cacheKey, cached = cacheGet) {
        val loaded = if (localMedia != null) {
            val stub = AssetMeta(hash = coverHash, mediaType = "image/*")
            runCatching { localMedia.thumb(stub, ThumbSize.S256) }.getOrNull()
        } else {
            runCatching { loader?.thumb(coverHash, ThumbSize.S256) }.getOrNull()
        }
        loaded?.also { cachePut(cacheKey, it) }
    }
}

/** 无框圆角封面图 + 下方标题与张数副标题（空白相册按公共/来源区分展示居中占位小图标）。 */
@Composable
internal fun AlbumCoverTile(
    album: AlbumSummary,
    loader: TimelineLoader?,
    localMedia: LocalFirstLoader<Bitmap>? = null,
    onClick: () -> Unit,
) {
    val coverHash = album.coverHash
    val cacheKey = coverHash?.let { "$it/${ThumbSize.S256.px}" }
    @Suppress("ProduceStateDoesNotAssignValue")
    val coverBmp by produceState<Bitmap?>(
        initialValue = cacheKey?.let { thumbCache.get(it) },
        key1 = coverHash,
    ) {
        if (coverHash.isNullOrBlank()) {
            value = null
            return@produceState
        }
        value = value ?: loadAlbumCoverThumb(
            coverHash = coverHash,
            localMedia = localMedia,
            loader = loader,
        )
    }
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .testTag("album_tile_${album.albumId}"),
    ) {
        val placeholderSpec = albumCoverPlaceholderSpecOf(album)
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .aspectRatio(4f / 3f)
                .clip(RoundedCornerShape(14.dp))
                .background(placeholderSpec.background),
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
            } else {
                AlbumCoverPlaceholderIcon(spec = placeholderSpec)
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

@Composable
internal fun AlbumCoverPlaceholderIcon(spec: AlbumCoverPlaceholderSpec) {
    when (spec.kind) {
        AlbumCoverPlaceholderKind.SHARED -> AlbumsTabIcon(
            tint = spec.iconTint,
            selected = false,
            size = 28.dp,
            modifier = Modifier.testTag("album_cover_placeholder_shared"),
        )
        AlbumCoverPlaceholderKind.SOURCE -> PhotosTabIcon(
            tint = spec.iconTint,
            selected = false,
            size = 28.dp,
            modifier = Modifier.testTag("album_cover_placeholder_source"),
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
internal fun AlbumDetailScreen(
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
    /** #1732 M3：非空时在网格顶部展示「释放已备份照片」内联入口（仅来源相册）。 */
    onOpenCleanup: (() -> Unit)? = null,
    client: DaemonClient? = null,
    pairing: Pairing? = null,
    gridState: LazyGridState = rememberSaveable(album.albumId, saver = LazyGridState.Saver) {
        LazyGridState()
    },
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val perms = remember(album, localNodeId, isOnline) {
        albumPermissionsOf(album, localNodeId, isOnline)
    }

    var albumItems by remember(album.albumId) { mutableStateOf<List<AlbumItemMeta>>(emptyList()) }
    var albumItemsNextCursor by remember(album.albumId) { mutableStateOf<String?>(null) }
    var albumFirstPageRev by remember(album.albumId) { mutableStateOf<Long?>(null) }
    var albumFirstPageLoaded by remember(album.albumId) { mutableStateOf(false) }
    var loading by remember(album.albumId) { mutableStateOf(true) }
    var reloadTick by remember(album.albumId) { mutableIntStateOf(0) }
    var viewer by remember(album.albumId) { mutableStateOf<MediaViewerSession?>(null) }
    var multiSelect by remember(album.albumId) { mutableStateOf(MultiSelectState()) }
    var batchBusy by remember { mutableStateOf(false) }
    var batchStatus by remember { mutableStateOf<BatchBusyStatus?>(null) }
    var batchJob by remember { mutableStateOf<Job?>(null) }
    var showRenameDialog by remember { mutableStateOf(false) }
    var showDeleteConfirm by remember { mutableStateOf(false) }
    var showAddPhotosSheet by remember { mutableStateOf(false) }
    var showTargetAlbumPicker by remember { mutableStateOf(false) }
    val removalController = rememberDeviceRemovalController(
        client = client,
        pairing = pairing,
        onShowNotice = onShowNotice,
        onRemoved = {
            multiSelect = multiSelect.clear()
        },
    )
    val cleanupProjection by removalController?.projection?.collectAsState()
        ?: remember { mutableStateOf(CleanupProjection(CleanupLocalPool.EMPTY, osSupported = false)) }
    val removalBusy by removalController?.busy?.collectAsState()
        ?: remember { mutableStateOf(false) }
    LaunchedEffect(multiSelect.active, viewer != null) {
        if (multiSelect.active || viewer != null) {
            removalController?.refreshPool()
        }
    }

    var activeShareBatchDirPath by rememberSaveable(album.albumId) { mutableStateOf<String?>(null) }
    LaunchedEffect(activeShareBatchDirPath) {
        activeShareBatchDirPath?.let { ActiveBatchShareRegistry.register(File(it)) }
    }

    val shareLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.StartActivityForResult(),
    ) {
        activeShareBatchDirPath?.let { path ->
            val dir = File(path)
            ActiveBatchShareRegistry.unregister(dir)
            deleteBatchDirectoryRecursively(dir)
            activeShareBatchDirPath = null
        }
    }

    LaunchedEffect(album.albumId, album.rev, reloadTick, localMirror, holder.items) {
        if (isLocalMirrorAlbum(album)) {
            albumItems = localMirror?.let {
                resolveLocalMirrorAlbumItems(it, holder.items, localNodeId)
            }.orEmpty()
            albumItemsNextCursor = null
            albumFirstPageRev = null
            albumFirstPageLoaded = true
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
            albumItemsNextCursor = reply.next?.takeIf { it.isNotBlank() }
            albumFirstPageRev = reply.albumsRev
            albumFirstPageLoaded = true
        } else if (album.kind == ALBUM_KIND_SOURCE && localMirror != null) {
            albumItems = resolveLocalMirrorAlbumItems(localMirror, holder.items, localNodeId)
            albumItemsNextCursor = null
            albumFirstPageRev = null
            albumFirstPageLoaded = true
        } else {
            albumItemsNextCursor = null
            albumFirstPageRev = null
            albumFirstPageLoaded = false
        }
        loading = false
    }

    val assets = remember(albumItems) { albumItems.map { it.asset } }
    val updateViewer: (MediaViewerSession?) -> Unit = { next ->
        val resolved = if (loader != null) next else null
        viewer = resolved
        onViewerOpenChange(resolved != null)
    }
    SideEffect {
        if (viewer != null && loader == null) updateViewer(null)
    }
    DisposableEffect(album.albumId) {
        onDispose { onViewerOpenChange(false) }
    }

    val currentViewer = viewer
    val viewerOpen = currentViewer != null && loader != null
    DeviceRemovalDialogs(removalController)

    if (showRenameDialog && !viewerOpen) {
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

    if (showDeleteConfirm && !viewerOpen) {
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

    if (showAddPhotosSheet && !viewerOpen) {
        AddPhotosToAlbumSheet(
            album = album,
            initialAlbumItems = albumItems,
            initialAlbumNextCursor = albumItemsNextCursor,
            initialAlbumAlbumsRev = albumFirstPageRev,
            firstPageLoaded = albumFirstPageLoaded,
            holder = holder,
            loader = loader,
            localMedia = localMedia,
            localNodeId = localNodeId,
            motionClipResolver = motionClipResolver,
            onDismiss = { showAddPhotosSheet = false },
            onConfirm = { pickedHashes ->
                showAddPhotosSheet = false
                if (!perms.canAddItems) {
                    onShowNotice(context.getString(R.string.albums_offline_write_blocked))
                    return@AddPhotosToAlbumSheet
                }
                if (pickedHashes.isEmpty() || batchBusy) return@AddPhotosToAlbumSheet
                batchBusy = true
                batchStatus = BatchBusyStatus.AddingToAlbum
                batchJob = scope.launch {
                    try {
                        val reply = loader?.addAlbumItems(album.albumId, pickedHashes)
                        if (reply != null) {
                            holder.refreshAlbums()
                            reloadTick++
                            onShowNotice(context.getString(R.string.albums_added_notice, reply.added.toInt()))
                        } else {
                            onShowNotice(context.getString(R.string.albums_op_failed))
                        }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Throwable) {
                        onShowNotice(context.getString(R.string.albums_op_failed))
                    } finally {
                        batchBusy = false
                        batchStatus = null
                    }
                }
            },
        )
    }

    if (showTargetAlbumPicker && !viewerOpen) {
        SharedAlbumPickerDialog(
            sharedAlbums = sharedAlbums,
            onDismiss = { showTargetAlbumPicker = false },
            onPick = { target ->
                showTargetAlbumPicker = false
                val hashes = multiSelect.selectedHashes.toList()
                if (hashes.isEmpty() || batchBusy) return@SharedAlbumPickerDialog
                if (!isOnline) {
                    onShowNotice(context.getString(R.string.albums_offline_write_blocked))
                    return@SharedAlbumPickerDialog
                }
                batchBusy = true
                batchStatus = BatchBusyStatus.AddingToAlbum
                batchJob = scope.launch {
                    try {
                        val reply = loader?.addAlbumItems(target.albumId, hashes)
                        if (reply != null) {
                            holder.refreshAlbums()
                            multiSelect = multiSelect.clear()
                            onShowNotice(context.getString(R.string.albums_added_notice, reply.added.toInt()))
                        } else {
                            onShowNotice(context.getString(R.string.albums_op_failed))
                        }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Throwable) {
                        onShowNotice(context.getString(R.string.albums_op_failed))
                    } finally {
                        batchBusy = false
                        batchStatus = null
                    }
                }
            },
        )
    }

    OverlayPreservingHost(
        overlayVisible = viewerOpen,
        overlayTestTag = "album_detail_viewer_overlay",
        content = {
    Scaffold(
        containerColor = PPColor.Paper,
        topBar = {
            AlbumDetailTopBar(
                title = if (multiSelect.active) {
                    stringResource(R.string.batch_selected_count, multiSelect.count)
                } else {
                    album.name
                },
                perms = perms,
                hasItems = assets.isNotEmpty(),
                multiSelectActive = multiSelect.active,
                onBackOrCancel = {
                    if (multiSelect.active) {
                        batchJob?.cancel()
                        removalController?.cancelPendingBeforeSystemSubmit()
                        multiSelect = multiSelect.clear()
                    } else {
                        onBack()
                    }
                },
                onCancelMultiSelect = {
                    batchJob?.cancel()
                    removalController?.cancelPendingBeforeSystemSubmit()
                    multiSelect = multiSelect.clear()
                },
                onEnterMultiSelect = { multiSelect = multiSelect.enterEmpty() },
                onAddPhotos = {
                    if (!batchBusy) {
                        if (!perms.canAddItems) {
                            onShowNotice(context.getString(R.string.albums_offline_write_blocked))
                        } else {
                            showAddPhotosSheet = true
                        }
                    }
                },
                onRename = {
                    if (!perms.canRename) {
                        onShowNotice(context.getString(R.string.albums_offline_write_blocked))
                    } else {
                        showRenameDialog = true
                    }
                },
                onDelete = {
                    if (!perms.canDelete) {
                        onShowNotice(context.getString(R.string.albums_offline_write_blocked))
                    } else {
                        showDeleteConfirm = true
                    }
                },
            )
        },
        bottomBar = {
            if (multiSelect.active) {
                val removableHashes = remember(album, albumItems, multiSelect.selectedHashes, localNodeId, isOnline) {
                    removableHashesInAlbum(album, albumItems, multiSelect.selectedHashes, localNodeId, isOnline)
                }
                val removableOnPhoneCount = remember(multiSelect.selectedHashes, cleanupProjection) {
                    if (multiSelect.selectedHashes.isEmpty()) 0
                    else cleanupProjection.batchEligibilityForHashes(multiSelect.selectedHashes).eligibleCandidates.size
                }
                BatchActionBar(
                    selectedCount = multiSelect.count,
                    busy = batchBusy || removalBusy,
                    busyStatus = if (removalBusy) BatchBusyStatus.RemovingFromPhone else batchStatus,
                    showAddToAlbum = !perms.isShared,
                    addToAlbumEnabled = isOnline && sharedAlbums.isNotEmpty(),
                    showRemoveFromAlbum = perms.isShared,
                    removeEnabled = removableHashes.isNotEmpty(),
                    showRemoveFromPhone = removalController != null,
                    removableOnPhoneCount = removableOnPhoneCount,
                    onSave = {
                        val targets = assets.filter { it.hash in multiSelect.selectedHashes }
                        if (targets.isEmpty() || batchBusy) return@BatchActionBar
                        batchBusy = true
                        batchStatus = BatchBusyStatus.Saving(0, targets.size)
                        batchJob = scope.launch {
                            try {
                                val summary = runBatchSaveToGallery(
                                    context = context,
                                    localMedia = localMedia,
                                    assets = targets,
                                    localNodeId = localNodeId,
                                    coordinator = loader?.let { AppOriginalServices.coordinator(context, it, isOnline) },
                                    localLibrary = AppOriginalServices.localLibrary(context),
                                    onProgress = { done, total ->
                                        batchStatus = BatchBusyStatus.Saving(done, total)
                                    },
                                )
                                onShowNotice(formatBatchSaveNotice(context, summary))
                                multiSelect = multiSelect.clear()
                            } catch (e: CancellationException) {
                                throw e
                            } finally {
                                batchBusy = false
                                batchStatus = null
                            }
                        }
                    },
                    onShare = {
                        val targets = assets.filter { it.hash in multiSelect.selectedHashes }
                        if (targets.isEmpty() || batchBusy) return@BatchActionBar
                        batchBusy = true
                        batchStatus = BatchBusyStatus.Sharing(0, targets.size)
                        batchJob = scope.launch {
                            try {
                                val prepared = prepareBatchShareFiles(
                                    context = context,
                                    localMedia = localMedia,
                                    assets = targets,
                                    localNodeId = localNodeId,
                                    coordinator = loader?.let { AppOriginalServices.coordinator(context, it, isOnline) },
                                    localLibrary = AppOriginalServices.localLibrary(context),
                                    onProgress = { done, total ->
                                        batchStatus = BatchBusyStatus.Sharing(done, total)
                                    },
                                )
                                val intent = try {
                                    shareMultipleIntent(
                                        context,
                                        prepared.items,
                                        context.getString(R.string.share_to),
                                    )
                                } catch (t: Throwable) {
                                    ActiveBatchShareRegistry.unregister(prepared.batchDir)
                                    deleteBatchDirectoryRecursively(prepared.batchDir)
                                    throw t
                                }
                                activeShareBatchDirPath?.let { previousPath ->
                                    val previous = File(previousPath)
                                    if (previous != prepared.batchDir) {
                                        ActiveBatchShareRegistry.unregister(previous)
                                        deleteBatchDirectoryRecursively(previous)
                                    }
                                }
                                activeShareBatchDirPath = prepared.batchDir.absolutePath
                                try {
                                    shareLauncher.launch(intent)
                                } catch (t: Throwable) {
                                    ActiveBatchShareRegistry.unregister(prepared.batchDir)
                                    deleteBatchDirectoryRecursively(prepared.batchDir)
                                    activeShareBatchDirPath = null
                                    throw t
                                }
                                multiSelect = multiSelect.clear()
                            } catch (e: CancellationException) {
                                throw e
                            } catch (_: Throwable) {
                                onShowNotice(context.getString(R.string.batch_share_failed))
                            } finally {
                                batchBusy = false
                                batchStatus = null
                            }
                        }
                    },
                    onAddToAlbum = {
                        if (!batchBusy) showTargetAlbumPicker = true
                    },
                    onRemoveFromAlbum = {
                        if (removableHashes.isEmpty() || batchBusy || removalBusy) return@BatchActionBar
                        batchBusy = true
                        batchStatus = BatchBusyStatus.RemovingFromAlbum
                        batchJob = scope.launch {
                            try {
                                val reply = loader?.removeAlbumItems(album.albumId, removableHashes)
                                if (reply != null) {
                                    holder.refreshAlbums()
                                    reloadTick++
                                    multiSelect = multiSelect.clear()
                                    onShowNotice(context.getString(R.string.albums_removed_notice, reply.removed.toInt()))
                                } else {
                                    onShowNotice(context.getString(R.string.albums_op_failed))
                                }
                            } catch (e: CancellationException) {
                                throw e
                            } catch (_: Throwable) {
                                onShowNotice(context.getString(R.string.albums_op_failed))
                            } finally {
                                batchBusy = false
                                batchStatus = null
                            }
                        }
                    },
                    onRemoveFromPhone = {
                        if (batchBusy || removalBusy) return@BatchActionBar
                        removalController?.requestBatch(
                            selectedHashes = multiSelect.selectedHashes,
                            isOnline = isOnline,
                        )
                    },
                )
            } else if (batchBusy) {
                batchStatus?.let { status ->
                    AlbumDetailBusyBar(busyStatus = status)
                }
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
                        state = gridState,
                        modifier = Modifier.fillMaxSize().padding(horizontal = PPSize.PageGutter).testTag("album_detail_grid"),
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                        contentPadding = PaddingValues(top = 6.dp, bottom = 24.dp),
                    ) {
                        if (onOpenCleanup != null && !multiSelect.active) {
                            item(key = "cleanup-inline", span = { GridItemSpan(3) }) {
                                CleanupInlineEntry(
                                    onClick = onOpenCleanup,
                                    labelRes = R.string.cleanup_album_action,
                                    modifier = Modifier.fillMaxWidth(),
                                )
                            }
                        }
                        items(assets, key = { it.hash }) { asset ->
                            val selected = asset.hash in multiSelect.selectedHashes
                            SelectableThumbCell(
                                localMedia = localMedia,
                                asset = asset,
                                isMine = localNodeId?.let { asset.srcDevice == it } == true,
                                selectionActive = multiSelect.active,
                                selected = selected,
                                showOnDeviceRemovableBadge = shouldShowOnDeviceRemovableBadge(
                                    selectionActive = multiSelect.active,
                                    osSupported = removalController?.isOsSupported == true,
                                    eligibility = cleanupProjection.eligibilityForHash(asset.hash),
                                ),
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
        },
        overlay = {
            val activeViewer = currentViewer
            val activeLoader = loader
            if (activeViewer != null && activeLoader != null) {
                BackHandler(
                    enabled = viewerBackAction(viewerOpen = viewer != null) == ViewerBackAction.CloseViewer,
                ) {
                    updateViewer(null)
                }
                MediaViewer(
                    loader = activeLoader,
                    localMedia = localMedia,
                    session = activeViewer,
                    localNodeId = localNodeId,
                    motionClipResolver = motionClipResolver,
                    isOnline = isOnline,
                    removalController = removalController,
                ) { updateViewer(null) }
            }
        },
    )
}

/** INV-2：相册详情统一顶栏：非多选时只露 `[+ 添加]` 与 `[... 更多]`，多选/重命名/删除统一进更多菜单。 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AlbumDetailTopBar(
    title: String,
    perms: AlbumPermissions,
    hasItems: Boolean,
    multiSelectActive: Boolean,
    onBackOrCancel: () -> Unit,
    onCancelMultiSelect: () -> Unit,
    onEnterMultiSelect: () -> Unit,
    onAddPhotos: () -> Unit,
    onRename: () -> Unit,
    onDelete: () -> Unit,
) {
    val actions = remember(perms, hasItems, multiSelectActive) {
        albumDetailTopBarActionsOf(perms = perms, hasItems = hasItems, multiSelectActive = multiSelectActive)
    }
    var menuExpanded by remember { mutableStateOf(false) }

    TopAppBar(
        colors = TopAppBarDefaults.topAppBarColors(
            containerColor = PPColor.Paper,
            titleContentColor = PPColor.Ink,
        ),
        navigationIcon = {
            IconButton(onClick = onBackOrCancel) {
                Icon(
                    imageVector = Icons.AutoMirrored.Filled.ArrowBack,
                    contentDescription = stringResource(R.string.back),
                    tint = PPColor.Ink,
                )
            }
        },
        title = {
            Text(
                text = title,
                style = MaterialTheme.typography.titleMedium,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        },
        actions = {
            if (multiSelectActive) {
                TextButton(
                    onClick = onCancelMultiSelect,
                    modifier = Modifier.testTag("album_detail_cancel_btn"),
                ) {
                    Text(
                        text = stringResource(R.string.batch_cancel_action),
                        style = MaterialTheme.typography.labelLarge,
                        color = PPColor.Ink,
                    )
                }
            } else {
                if (actions.showAddPhotos) {
                    IconButton(
                        onClick = onAddPhotos,
                        modifier = Modifier.testTag("album_detail_add_btn"),
                    ) {
                        Icon(
                            imageVector = Icons.Filled.Add,
                            contentDescription = stringResource(R.string.albums_add_photos_action),
                            tint = if (perms.canAddItems) PPColor.Ink else PPColor.Ink40,
                        )
                    }
                }
                if (actions.showMoreMenu) {
                    Box {
                        IconButton(
                            onClick = { menuExpanded = true },
                            modifier = Modifier.testTag("album_detail_more_btn"),
                        ) {
                            Icon(
                                imageVector = Icons.Filled.MoreVert,
                                contentDescription = stringResource(R.string.source_more_actions),
                                tint = PPColor.Ink,
                            )
                        }
                        DropdownMenu(
                            expanded = menuExpanded,
                            onDismissRequest = { menuExpanded = false },
                            containerColor = PPColor.Paper,
                        ) {
                            if (actions.menuShowSelect) {
                                DropdownMenuItem(
                                    text = {
                                        Text(
                                            text = stringResource(R.string.batch_select_action),
                                            style = MaterialTheme.typography.bodyLarge,
                                            color = PPColor.Ink,
                                        )
                                    },
                                    onClick = {
                                        menuExpanded = false
                                        onEnterMultiSelect()
                                    },
                                    modifier = Modifier.testTag("album_detail_menu_select"),
                                )
                            }
                            if (actions.menuShowRename) {
                                DropdownMenuItem(
                                    text = {
                                        Text(
                                            text = stringResource(R.string.albums_rename_action),
                                            style = MaterialTheme.typography.bodyLarge,
                                            color = if (perms.canRename) PPColor.Ink else PPColor.Ink40,
                                        )
                                    },
                                    onClick = {
                                        menuExpanded = false
                                        onRename()
                                    },
                                    modifier = Modifier.testTag("album_detail_menu_rename"),
                                )
                            }
                            if (actions.menuShowDelete) {
                                DropdownMenuItem(
                                    text = {
                                        Text(
                                            text = stringResource(R.string.albums_delete_action),
                                            style = MaterialTheme.typography.bodyLarge,
                                            color = if (perms.canDelete) PPColor.Act else PPColor.Ink40,
                                        )
                                    },
                                    onClick = {
                                        menuExpanded = false
                                        onDelete()
                                    },
                                    modifier = Modifier.testTag("album_detail_menu_delete"),
                                )
                            }
                        }
                    }
                }
            }
        },
    )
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

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun AddPhotosToAlbumSheet(
    album: AlbumSummary,
    initialAlbumItems: List<AlbumItemMeta>,
    initialAlbumNextCursor: String?,
    initialAlbumAlbumsRev: Long?,
    firstPageLoaded: Boolean,
    holder: TimelineSubscriptionHolder,
    loader: TimelineLoader?,
    localMedia: LocalFirstLoader<Bitmap>,
    localNodeId: String?,
    motionClipResolver: MotionClipResolver = MotionClipResolver.FromProto,
    onDismiss: () -> Unit,
    onConfirm: (List<String>) -> Unit,
) {
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val initialHashes = remember(album.albumId, initialAlbumItems) {
        initialAlbumItems.mapTo(HashSet(initialAlbumItems.size)) { it.asset.hash }
    }
    val existingSession = remember(album.albumId) {
        AlbumExistingHashesSession(album.albumId)
    }
    var loadingMore by remember { mutableStateOf(false) }
    var existingRetryTick by remember(album.albumId) { mutableIntStateOf(0) }
    val scope = rememberCoroutineScope()

    LaunchedEffect(
        album.albumId,
        album.rev,
        album.itemCount,
        firstPageLoaded,
        initialHashes,
        initialAlbumNextCursor,
        initialAlbumAlbumsRev,
        loader,
        existingRetryTick,
    ) {
        val activeLoader = loader
        existingSession.sync(
            rev = album.rev,
            albumItemCount = album.itemCount,
            initialHashes = initialHashes,
            initialNextCursor = initialAlbumNextCursor,
            firstPageLoaded = firstPageLoaded,
            hasLoader = activeLoader != null,
            initialAlbumsRev = initialAlbumAlbumsRev,
            retryTick = existingRetryTick,
        ) { cursor ->
            requireNotNull(activeLoader).albumItems(album.albumId, cursor = cursor, limit = 200)
        }
    }

    val existingState = existingSession.state
    val existingReadyHashes = (existingState as? ExistingAlbumHashesState.Ready)?.hashes.orEmpty()
    val available = remember(holder.items, existingReadyHashes) {
        filterAvailableAlbumCandidates(holder.items, existingReadyHashes)
    }

    fun triggerLoadMore() {
        val cursor = holder.next ?: return
        if (loadingMore) return
        loadingMore = true
        scope.launch {
            try {
                holder.appendNextPage(cursor)
            } finally {
                loadingMore = false
            }
        }
    }

    // 若当前已拉到的时间线照片全部都在本相册里，且时间线还有下一页，自动续拉直到出现候选或见底（失败时暂停自动续拉）。
    LaunchedEffect(available.size, holder.next, existingState, loadingMore, holder.appendError) {
        if (existingState is ExistingAlbumHashesState.Ready &&
            available.isEmpty() &&
            holder.next != null &&
            !loadingMore &&
            holder.appendError == null
        ) {
            triggerLoadMore()
        }
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = PPColor.Paper,
        contentColor = PPColor.Ink,
        dragHandle = {
            BottomSheetDefaults.DragHandle(color = PPColor.Ink40.copy(alpha = 0.4f))
        },
    ) {
        AddPhotosToAlbumSheetContent(
            candidates = holder.items,
            existingState = existingState,
            loadingMore = loadingMore,
            hasMoreCandidates = holder.next != null,
            loadMoreFailed = holder.appendError != null,
            localMedia = localMedia,
            localNodeId = localNodeId,
            motionClipResolver = motionClipResolver,
            onRetryExisting = { existingRetryTick++ },
            onLoadMore = { triggerLoadMore() },
            onDismiss = onDismiss,
            onConfirm = onConfirm,
        )
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun AddPhotosToAlbumSheetContent(
    candidates: List<AssetMeta>,
    existingState: ExistingAlbumHashesState,
    loadingMore: Boolean,
    hasMoreCandidates: Boolean,
    loadMoreFailed: Boolean = false,
    localMedia: LocalFirstLoader<Bitmap>,
    localNodeId: String?,
    motionClipResolver: MotionClipResolver = MotionClipResolver.FromProto,
    onRetryExisting: () -> Unit = {},
    onLoadMore: () -> Unit,
    onDismiss: () -> Unit,
    onConfirm: (List<String>) -> Unit,
) {
    val existingHashes = (existingState as? ExistingAlbumHashesState.Ready)?.hashes.orEmpty()
    val available = remember(candidates, existingHashes) {
        filterAvailableAlbumCandidates(candidates, existingHashes)
    }
    var picked by remember { mutableStateOf<Set<String>>(emptySet()) }
    LaunchedEffect(existingState) {
        if (existingState is ExistingAlbumHashesState.Ready) {
            val pruned = picked - existingState.hashes
            if (pruned != picked) picked = pruned
        }
    }
    val canConfirm = existingState is ExistingAlbumHashesState.Ready && picked.isNotEmpty()

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .fillMaxHeight(0.92f)
            .background(PPColor.Paper)
            .testTag("add_photos_sheet"),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 8.dp, vertical = 4.dp),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            TextButton(
                onClick = onDismiss,
                modifier = Modifier.testTag("add_photos_cancel_btn"),
            ) {
                Text(
                    text = stringResource(R.string.batch_cancel_action),
                    style = MaterialTheme.typography.labelLarge,
                    color = PPColor.Ink,
                )
            }
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                modifier = Modifier.weight(1f),
            ) {
                Text(
                    text = stringResource(R.string.albums_add_photos_title),
                    style = MaterialTheme.typography.titleMedium,
                    color = PPColor.Ink,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (picked.isNotEmpty()) {
                    Text(
                        text = stringResource(R.string.batch_selected_count, picked.size),
                        style = MaterialTheme.typography.bodySmall,
                        color = PPColor.Ink60,
                    )
                }
            }
            TextButton(
                enabled = canConfirm,
                onClick = { onConfirm(picked.toList()) },
                modifier = Modifier.testTag("add_photos_confirm_btn"),
            ) {
                Text(
                    text = stringResource(R.string.confirm_action),
                    style = MaterialTheme.typography.labelLarge,
                    color = if (canConfirm) PPColor.Ink else PPColor.Ink40,
                )
            }
        }
        HorizontalDivider(color = PPColor.Border)
        Box(
            modifier = Modifier.fillMaxWidth().weight(1f),
            contentAlignment = Alignment.Center,
        ) {
            when {
                existingState is ExistingAlbumHashesState.Loading -> {
                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(24.dp),
                            strokeWidth = 2.dp,
                            color = PPColor.Ink,
                        )
                        Spacer(Modifier.height(10.dp))
                        Text(
                            text = stringResource(R.string.photos_loading),
                            style = MaterialTheme.typography.bodyMedium,
                            color = PPColor.Ink40,
                        )
                    }
                }
                existingState is ExistingAlbumHashesState.Incomplete -> {
                    Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                        modifier = Modifier.padding(horizontal = PPSize.PageGutter),
                    ) {
                        Text(
                            text = stringResource(R.string.albums_op_failed),
                            style = MaterialTheme.typography.bodyMedium,
                            color = PPColor.Ink40,
                        )
                        Spacer(Modifier.height(8.dp))
                        TextButton(
                            onClick = onRetryExisting,
                            modifier = Modifier.testTag("add_photos_retry_existing_btn"),
                        ) {
                            Text(
                                text = stringResource(R.string.photos_live_retry),
                                style = MaterialTheme.typography.labelLarge,
                                color = PPColor.Ink,
                            )
                        }
                    }
                }
                available.isEmpty() && hasMoreCandidates && loadMoreFailed -> {
                    Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                        modifier = Modifier.padding(horizontal = PPSize.PageGutter),
                    ) {
                        Text(
                            text = stringResource(R.string.albums_op_failed),
                            style = MaterialTheme.typography.bodyMedium,
                            color = PPColor.Ink40,
                        )
                        Spacer(Modifier.height(8.dp))
                        TextButton(
                            onClick = onLoadMore,
                            modifier = Modifier.testTag("add_photos_retry_more_btn"),
                        ) {
                            Text(
                                text = stringResource(R.string.photos_live_retry),
                                style = MaterialTheme.typography.labelLarge,
                                color = PPColor.Ink,
                            )
                        }
                    }
                }
                available.isEmpty() && hasMoreCandidates -> {
                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(24.dp),
                            strokeWidth = 2.dp,
                            color = PPColor.Ink,
                        )
                        Spacer(Modifier.height(10.dp))
                        Text(
                            text = stringResource(R.string.photos_loading),
                            style = MaterialTheme.typography.bodyMedium,
                            color = PPColor.Ink40,
                        )
                    }
                }
                available.isEmpty() -> {
                    Text(
                        text = stringResource(
                            if (candidates.isEmpty()) R.string.home_empty_albums
                            else R.string.albums_add_photos_all_added,
                        ),
                        style = MaterialTheme.typography.bodyMedium,
                        color = PPColor.Ink40,
                        modifier = Modifier.padding(horizontal = PPSize.PageGutter),
                    )
                }
                else -> {
                    LazyVerticalGrid(
                        columns = GridCells.Fixed(3),
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(horizontal = PPSize.PageGutter)
                            .testTag("add_photos_grid"),
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                        contentPadding = PaddingValues(top = 8.dp, bottom = 24.dp),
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
                        if (hasMoreCandidates) {
                            item(key = "add-photos-pager", span = { GridItemSpan(3) }) {
                                LaunchedEffect(available.size, hasMoreCandidates, loadingMore, loadMoreFailed) {
                                    if (!loadingMore && !loadMoreFailed) {
                                        onLoadMore()
                                    }
                                }
                                Box(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(vertical = 12.dp)
                                        .testTag("add_photos_pager"),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    if (loadingMore) {
                                        CircularProgressIndicator(
                                            modifier = Modifier.size(20.dp),
                                            strokeWidth = 2.dp,
                                            color = PPColor.Ink,
                                        )
                                    } else if (loadMoreFailed) {
                                        TextButton(
                                            onClick = onLoadMore,
                                            modifier = Modifier.testTag("add_photos_retry_more_btn"),
                                        ) {
                                            Text(
                                                text = stringResource(R.string.photos_live_retry),
                                                style = MaterialTheme.typography.labelLarge,
                                                color = PPColor.Ink,
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun SelectableThumbCell(
    localMedia: LocalFirstLoader<Bitmap>,
    asset: AssetMeta,
    isMine: Boolean,
    selectionActive: Boolean,
    selected: Boolean,
    showOnDeviceRemovableBadge: Boolean = false,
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
            .testTag("selectable_thumb_${asset.hash.take(12)}")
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
        if (selectionActive && showOnDeviceRemovableBadge) {
            OnDeviceRemovableBadge(
                modifier = Modifier
                    .align(Alignment.TopStart)
                    .padding(6.dp),
            )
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
