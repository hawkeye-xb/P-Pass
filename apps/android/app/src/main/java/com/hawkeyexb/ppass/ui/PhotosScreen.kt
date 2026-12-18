package com.hawkeyexb.ppass.ui

import android.content.Context
import android.content.IntentSender
import android.graphics.Bitmap
import android.net.Uri
import android.text.format.Formatter
import android.util.Base64
import android.util.LruCache
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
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
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.ArrowDropDown
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.LocalMinimumInteractiveComponentSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.zIndex
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.AndroidOriginalImageDecoder
import com.hawkeyexb.ppass.backup.AppOriginalServices
import com.hawkeyexb.ppass.backup.ImageHeaderInfo
import com.hawkeyexb.ppass.backup.LocalFirstLoader
import com.hawkeyexb.ppass.backup.MediaAccess
import com.hawkeyexb.ppass.backup.OriginalAcquireResult
import com.hawkeyexb.ppass.backup.OriginalTextureLifecycle
import com.hawkeyexb.ppass.backup.REGION_ZOOM_THRESHOLD
import com.hawkeyexb.ppass.backup.RegionDecodeSession
import com.hawkeyexb.ppass.backup.SaveOriginalResult
import com.hawkeyexb.ppass.backup.SingleShareResult
import com.hawkeyexb.ppass.backup.VisibleRegionTilePlan
import com.hawkeyexb.ppass.backup.cleanup.CleanupLocalPool
import com.hawkeyexb.ppass.backup.cleanup.CleanupProjection
import com.hawkeyexb.ppass.backup.cleanup.DeviceRemovalController
import com.hawkeyexb.ppass.backup.computeVisibleRegionTilePlan
import com.hawkeyexb.ppass.backup.loadAndAttachResourceSafely
import com.hawkeyexb.ppass.cache.AppMediaCache
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.cache.originalBucketPrefix
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.proto.AlbumAddItemsReply
import com.hawkeyexb.ppass.proto.AlbumAddItemsRequest
import com.hawkeyexb.ppass.proto.AlbumCreateReply
import com.hawkeyexb.ppass.proto.AlbumCreateRequest
import com.hawkeyexb.ppass.proto.AlbumDeleteReply
import com.hawkeyexb.ppass.proto.AlbumDeleteRequest
import com.hawkeyexb.ppass.proto.AlbumItemsQuery
import com.hawkeyexb.ppass.proto.AlbumItemsReply
import com.hawkeyexb.ppass.proto.AlbumListQuery
import com.hawkeyexb.ppass.proto.AlbumListReply
import com.hawkeyexb.ppass.proto.AlbumRemoveItemsReply
import com.hawkeyexb.ppass.proto.AlbumRemoveItemsRequest
import com.hawkeyexb.ppass.proto.AlbumRenameReply
import com.hawkeyexb.ppass.proto.AlbumRenameRequest
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.Codes
import com.hawkeyexb.ppass.proto.Methods
import com.hawkeyexb.ppass.proto.ProtoJson
import com.hawkeyexb.ppass.proto.ThumbData
import com.hawkeyexb.ppass.proto.ThumbGet
import com.hawkeyexb.ppass.proto.ThumbSize
import com.hawkeyexb.ppass.proto.TimelinePage
import com.hawkeyexb.ppass.proto.TimelineQuery
import com.hawkeyexb.ppass.transport.DaemonClient
import com.hawkeyexb.ppass.transport.Pairing
import com.hawkeyexb.ppass.transport.PeerAddrParts
import com.hawkeyexb.ppass.transport.VideoRangeReader
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import me.saket.telephoto.zoomable.rememberZoomableState
import me.saket.telephoto.zoomable.zoomable

// 内存缩略图 LruCache（与 ThreeBucketCache 磁盘三桶缓存联动，清理缓存或断开配对时一并清空）
internal val thumbCache = LruCache<String, Bitmap>(32 * 1024 * 1024 / 40_000)

internal fun evictPhotoPreviews() {
    thumbCache.evictAll()
    evictThumbHashBitmaps()
}

internal val SUBSCRIBE_RETRY_DELAYS_MS = longArrayOf(1_000, 2_000, 4_000, 8_000, 15_000, 30_000)
internal const val SUBSCRIBE_WAS_LIVE_MS = 5_000L
internal const val FULL_REFRESH_FALLBACK_MS = 60_000L

// 红线①失效联动：逐出已不在时间线集合中的缩略图
internal fun staleThumbKeys(keys: Collection<String>, currentHashes: Set<String>): List<String> =
    keys.filter { it.substringBefore('/') !in currentHashes }

internal data class SubscribeRetryDecision(
    val nextAttempt: Int,
    val exhausted: Boolean,
    val delayMs: Long?,
)

internal fun nextSubscribeRetry(
    currentAttempt: Int,
    wasLive: Boolean,
    delays: LongArray = SUBSCRIBE_RETRY_DELAYS_MS,
): SubscribeRetryDecision {
    val attempt = if (wasLive) 0 else currentAttempt
    return if (attempt < delays.size) {
        SubscribeRetryDecision(nextAttempt = attempt + 1, exhausted = false, delayMs = delays[attempt])
    } else {
        SubscribeRetryDecision(nextAttempt = attempt, exhausted = true, delayMs = null)
    }
}

class TimelineLoader(
    private val client: DaemonClient,
    private val daemon: PeerAddrParts,
    private val diskCache: ThreeBucketCache? = null,
    private val ensureBound: suspend () -> Unit,
) {
    private val knownHashes = java.util.Collections.synchronizedSet(mutableSetOf<String>())
    @Volatile
    private var supports1440: Boolean = true

    fun onTimelineRefreshed(hashes: Set<String>) {
        knownHashes.clear()
        knownHashes.addAll(hashes)
        for (key in staleThumbKeys(thumbCache.snapshot().keys, knownHashes)) {
            thumbCache.remove(key)
        }
    }

    fun onTimelineAppended(hashes: Set<String>) {
        knownHashes.addAll(hashes)
    }

    suspend fun subscribe(onConnected: suspend () -> Unit = {}, onInvalidated: suspend () -> Unit) {
        ensureBound()
        client.subscribeTimeline(daemon, onConnected = onConnected, onInvalidated = onInvalidated)
    }

    suspend fun page(cursor: String?): TimelinePage {
        ensureBound()
        val resp = client.call(
            daemon, Methods.TIMELINE_PAGE,
            ProtoJson.encodeToJsonElement(
                TimelineQuery.serializer(),
                TimelineQuery(cursor = cursor, limit = 60),
            ),
        )
        check(resp.ok) { "timeline rejected: ${resp.error?.reason}" }
        return ProtoJson.decodeFromJsonElement(TimelinePage.serializer(), resp.result!!)
    }

    suspend fun albums(): AlbumListReply {
        ensureBound()
        val resp = client.call(
            daemon, Methods.ALBUM_LIST,
            ProtoJson.encodeToJsonElement(AlbumListQuery.serializer(), AlbumListQuery),
        )
        check(resp.ok) { "album.list rejected: ${resp.error?.reason}" }
        return ProtoJson.decodeFromJsonElement(AlbumListReply.serializer(), resp.result!!)
    }

    suspend fun albumItems(albumId: String, cursor: String? = null, limit: Int = 60): AlbumItemsReply {
        ensureBound()
        val resp = client.call(
            daemon, Methods.ALBUM_ITEMS,
            ProtoJson.encodeToJsonElement(
                AlbumItemsQuery.serializer(),
                AlbumItemsQuery(albumId = albumId, cursor = cursor, limit = limit),
            ),
        )
        check(resp.ok) { "album.items rejected: ${resp.error?.reason}" }
        return ProtoJson.decodeFromJsonElement(AlbumItemsReply.serializer(), resp.result!!)
    }

    suspend fun createSharedAlbum(name: String): AlbumCreateReply {
        ensureBound()
        val resp = client.call(
            daemon, Methods.ALBUM_CREATE,
            ProtoJson.encodeToJsonElement(AlbumCreateRequest.serializer(), AlbumCreateRequest(name = name)),
        )
        check(resp.ok) { "album.create rejected: ${resp.error?.reason}" }
        return ProtoJson.decodeFromJsonElement(AlbumCreateReply.serializer(), resp.result!!)
    }

    suspend fun renameSharedAlbum(albumId: String, name: String): AlbumRenameReply {
        ensureBound()
        val resp = client.call(
            daemon, Methods.ALBUM_RENAME,
            ProtoJson.encodeToJsonElement(
                AlbumRenameRequest.serializer(),
                AlbumRenameRequest(albumId = albumId, name = name),
            ),
        )
        check(resp.ok) { "album.rename rejected: ${resp.error?.reason}" }
        return ProtoJson.decodeFromJsonElement(AlbumRenameReply.serializer(), resp.result!!)
    }

    suspend fun deleteSharedAlbum(albumId: String): AlbumDeleteReply {
        ensureBound()
        val resp = client.call(
            daemon, Methods.ALBUM_DELETE,
            ProtoJson.encodeToJsonElement(AlbumDeleteRequest.serializer(), AlbumDeleteRequest(albumId = albumId)),
        )
        check(resp.ok) { "album.delete rejected: ${resp.error?.reason}" }
        return ProtoJson.decodeFromJsonElement(AlbumDeleteReply.serializer(), resp.result!!)
    }

    suspend fun addAlbumItems(albumId: String, hashes: List<String>): AlbumAddItemsReply {
        ensureBound()
        val resp = client.call(
            daemon, Methods.ALBUM_ADD_ITEMS,
            ProtoJson.encodeToJsonElement(
                AlbumAddItemsRequest.serializer(),
                AlbumAddItemsRequest(albumId = albumId, hashes = hashes),
            ),
        )
        check(resp.ok) { "album.add_items rejected: ${resp.error?.reason}" }
        return ProtoJson.decodeFromJsonElement(AlbumAddItemsReply.serializer(), resp.result!!)
    }

    suspend fun removeAlbumItems(albumId: String, hashes: List<String>): AlbumRemoveItemsReply {
        ensureBound()
        val resp = client.call(
            daemon, Methods.ALBUM_REMOVE_ITEMS,
            ProtoJson.encodeToJsonElement(
                AlbumRemoveItemsRequest.serializer(),
                AlbumRemoveItemsRequest(albumId = albumId, hashes = hashes),
            ),
        )
        check(resp.ok) { "album.remove_items rejected: ${resp.error?.reason}" }
        return ProtoJson.decodeFromJsonElement(AlbumRemoveItemsReply.serializer(), resp.result!!)
    }

    suspend fun download(
        hash: String,
        dest: java.io.File,
        expectedBytes: Long = 0,
        onProgress: (Long, Long) -> Unit,
    ): Long {
        ensureBound()
        return client.downloadAsset(daemon, hash, dest, expectedBytes, onProgress)
    }

    /**
     * #847 / #2265: 通过 `asset.blob_ticket` + Rust UniFFI `CtrlClient::open_video_range_stream`
     * 打开按字节范围拉取会话；供长视频边下边播（桶 3）与仅电脑态动图片段（桶 2）复用。
     */
    internal suspend fun openVideoRangeReader(
        hash: String,
        declaredBytes: Long,
    ): com.hawkeyexb.ppass.transport.VideoRangeReader? {
        if (declaredBytes <= 0L) return null
        val cache = diskCache ?: return null
        ensureBound()
        val scratch = File(cache.bucketDir(CacheBucket.VIDEO_SEGMENT), ".fetch")
        return client.openVideoRangeStream(daemon, hash, scratch, declaredBytes)
    }

    suspend fun thumb(hash: String, size: ThumbSize): Bitmap? {
        val effectiveSize = if (size == ThumbSize.S1440 && !supports1440) ThumbSize.S1024 else size
        val key = "$hash/${effectiveSize.px}"
        thumbCache.get(key)?.let { return it }

        val bucket = cacheBucketForThumb(effectiveSize)
        val diskKey = "${hash}_${effectiveSize.px}.jpg"
        diskCache?.getBytes(bucket, diskKey)?.let { cachedBytes ->
            val bmp = decodeDesktopThumb(cachedBytes, hash, effectiveSize.px)
            if (bmp != null) {
                thumbCache.put(key, bmp)
                return bmp
            }
        }
        // 请求 S1440 但本地已有旧 S1024 缓存时，若远端不可达则回退本地 S1024。
        val fallbackDiskBytes = if (effectiveSize == ThumbSize.S1440) {
            diskCache?.getBytes(CacheBucket.PREVIEW_1440, "${hash}_${ThumbSize.S1024.px}.jpg")
        } else {
            null
        }

        val fetched = runCatching { fetchThumbRemote(hash, effectiveSize) }.getOrNull()
        if (fetched != null) {
            val (actualSize, bytes) = fetched
            val bmp = decodeDesktopThumb(bytes, hash, actualSize.px) ?: return null
            val actualKey = "$hash/${actualSize.px}"
            thumbCache.put(actualKey, bmp)
            if (actualKey != key) thumbCache.put(key, bmp)
            diskCache?.putBytes(cacheBucketForThumb(actualSize), "${hash}_${actualSize.px}.jpg", bytes)
            return bmp
        }

        if (fallbackDiskBytes != null) {
            val bmp = decodeDesktopThumb(fallbackDiskBytes, hash, ThumbSize.S1024.px)
            if (bmp != null) {
                thumbCache.put("$hash/${ThumbSize.S1024.px}", bmp)
                return bmp
            }
        }
        return null
    }

    private suspend fun fetchThumbRemote(hash: String, size: ThumbSize): Pair<ThumbSize, ByteArray>? {
        ensureBound()
        val resp = client.call(
            daemon, Methods.THUMB_GET,
            ProtoJson.encodeToJsonElement(ThumbGet.serializer(), ThumbGet(hash, size)),
        )
        if (!resp.ok) {
            // 老服务端不支持 1440 时返回 INVALID_REQUEST，自动降级到 1024。
            if (size == ThumbSize.S1440 && resp.error?.code == Codes.INVALID_REQUEST) {
                supports1440 = false
                return fetchThumbRemote(hash, ThumbSize.S1024)
            }
            return null
        }
        val result = resp.result ?: return null
        val data = ProtoJson.decodeFromJsonElement(ThumbData.serializer(), result)
        if (data.placeholder) return null
        val bytes = Base64.decode(data.jpegBase64, Base64.DEFAULT)
        return size to bytes
    }

    fun localNodeIdHex(): String? = client.nodeIdHex()
}

internal fun cacheBucketForThumb(size: ThumbSize): CacheBucket = when (size) {
    ThumbSize.S256 -> CacheBucket.THUMB_256
    ThumbSize.S1024, ThumbSize.S1440 -> CacheBucket.PREVIEW_1440
}

internal fun filterAssetsBySource(
    assets: List<AssetMeta>,
    filter: TimelineFilter,
    localNodeId: String?,
    localGalleryHashes: Set<String> = emptySet(),
): List<AssetMeta> = when (filter) {
    TimelineFilter.All -> assets
    TimelineFilter.LocalOnly -> if (localNodeId == null && localGalleryHashes.isEmpty()) {
        emptyList()
    } else {
        assets.filter {
            (localNodeId != null && it.sourceDeviceOrNull() == localNodeId) ||
                it.hash.lowercase() in localGalleryHashes
        }
    }
    TimelineFilter.Family -> localNodeId?.let { local ->
        assets.filter { it.sourceDeviceOrNull()?.let { source -> source != local } == true }
    } ?: emptyList()
}

private fun AssetMeta.sourceDeviceOrNull(): String? = srcDevice?.takeIf { it.isNotBlank() }

internal data class PhotosTimelineChrome(
    val showReconnecting: Boolean,
    val showExhaustedRetry: Boolean,
    val showTimelineError: Boolean,
)

internal fun photosTimelineChrome(
    connection: ConnectionState,
    error: String?,
): PhotosTimelineChrome =
    if (connection.needsRepair) {
        PhotosTimelineChrome(showReconnecting = false, showExhaustedRetry = false, showTimelineError = false)
    } else {
        PhotosTimelineChrome(
            showReconnecting = connection.status == ConnectionState.Status.Reconnecting,
            showExhaustedRetry = connection.status == ConnectionState.Status.Offline,
            showTimelineError = error != null,
        )
    }

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun PhotosScreen(
    holder: TimelineSubscriptionHolder,
    onViewerOpenChange: (Boolean) -> Unit = {},
    connection: ConnectionState = ConnectionState(ConnectionState.Status.Unknown),
    onReconnect: () -> Unit = {},
    guide: PhotosGuide = PhotosGuide.None,
    computerName: String = "",
    onGuideAction: (PhotosGuide) -> Unit = {},
    guideActionGoesToSettings: Boolean = false,
    onGuideDismiss: () -> Unit = {},
    scopeEmptyHint: String? = null,
    onShowNotice: (String) -> Unit = {},
    motionClipResolver: MotionClipResolver = MotionClipResolver.FromProto,
    client: DaemonClient? = null,
    pairing: Pairing? = null,
    gridState: LazyGridState = rememberLazyGridState(),
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val loader = holder.loader
    val localLibrary = remember(context) { AppOriginalServices.localLibrary(context) }
    val localRevision by localLibrary.revisions.collectAsState()
    val localMedia = rememberLocalSourceLoader(loader, context)
    val items = holder.items
    val next = holder.next
    val loading = holder.loading
    val refreshGeneration = holder.refreshGeneration
    val error = holder.error
    LaunchedEffect(error) { error?.let { PLog.w("PPassTimeline", "photos tab load failed: $it") } }
    val chrome = photosTimelineChrome(connection, error)

    var viewer by remember { mutableStateOf<MediaViewerSession?>(null) }
    var filter by remember { mutableStateOf(TimelineFilter.All) }
    val filterScrollTracker = remember { FilterScrollResetTracker(filter) }
    LaunchedEffect(filter) {
        if (filterScrollTracker.shouldResetOnFilter(filter)) {
            gridState.requestScrollToItem(0)
        }
    }
    var filterMenuExpanded by remember { mutableStateOf(false) }
    var multiSelect by remember { mutableStateOf(MultiSelectState()) }
    var batchBusy by remember { mutableStateOf(false) }
    var batchStatus by remember { mutableStateOf<BatchBusyStatus?>(null) }
    var batchJob by remember { mutableStateOf<kotlinx.coroutines.Job?>(null) }
    var showAlbumPicker by remember { mutableStateOf(false) }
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
    val localNodeId = loader?.localNodeIdHex()
    val localGalleryHashes = remember(localRevision, items.size) { localLibrary.knownLocalHashesSnapshot() }
    val shown = filterAssetsBySource(items, filter, localNodeId, localGalleryHashes = localGalleryHashes)
    val removableSelectedCount = remember(multiSelect.active, multiSelect.selectedHashes, cleanupProjection) {
        if (!multiSelect.active || multiSelect.selectedHashes.isEmpty()) 0
        else cleanupProjection.batchEligibilityForHashes(multiSelect.selectedHashes).eligibleCandidates.size
    }
    val sharedAlbums = remember(holder.albums, localNodeId) {
        partitionAlbums(holder.albums.albums, localNodeId).shared
    }
    var activeShareBatchDirPath by rememberSaveable { mutableStateOf<String?>(null) }
    LaunchedEffect(activeShareBatchDirPath) {
        activeShareBatchDirPath?.let { ActiveBatchShareRegistry.register(java.io.File(it)) }
    }
    val batchShareLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.StartActivityForResult(),
    ) {
        activeShareBatchDirPath?.let { path ->
            val dir = java.io.File(path)
            ActiveBatchShareRegistry.unregister(dir)
            deleteBatchDirectoryRecursively(dir)
            activeShareBatchDirPath = null
        }
    }
    val updateViewer: (MediaViewerSession?) -> Unit = { next ->
        val resolved = if (loader != null) next else null
        viewer = resolved
        onViewerOpenChange(resolved != null)
    }
    SideEffect {
        if (viewer != null && loader == null) updateViewer(null)
    }
    androidx.compose.runtime.DisposableEffect(Unit) {
        onDispose { onViewerOpenChange(false) }
    }
    val currentViewer = viewer
    val viewerOpen = currentViewer != null && loader != null
    DeviceRemovalDialogs(removalController)
    if (multiSelect.active && !viewerOpen) {
        BackHandler {
            batchJob?.cancel()
            removalController?.cancelPendingBeforeSystemSubmit()
            multiSelect = multiSelect.clear()
        }
    }
    if (showAlbumPicker && !viewerOpen) {
        SharedAlbumPickerDialog(
            sharedAlbums = sharedAlbums,
            onDismiss = { showAlbumPicker = false },
            onPick = { target ->
                showAlbumPicker = false
                val hashes = multiSelect.selectedHashes.toList()
                if (hashes.isEmpty() || batchBusy) return@SharedAlbumPickerDialog
                if (!connection.isConnected) {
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
                    } catch (e: kotlinx.coroutines.CancellationException) {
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
        contentBottomInset = LocalTwoTabsBarReservedHeight.current,
        overlayTestTag = "photos_viewer_overlay",
        content = {
            Column(Modifier.fillMaxSize().background(PPColor.Paper)) {
        androidx.compose.material3.ProvideTextStyle(
            androidx.compose.material3.LocalTextStyle.current.copy(fontFamily = PPFont.Sans),
        ) {
        Spacer(Modifier.height(8.dp))

        if (connection.needsRepair) {
            Surface(
                color = PPColor.ActBg,
                shape = RoundedCornerShape(PPSize.RadiusCard),
                border = androidx.compose.foundation.BorderStroke(1.dp, PPColor.Act.copy(alpha = 0.3f)),
                modifier = Modifier.fillMaxWidth().padding(PPSize.PageGutter, 0.dp, PPSize.PageGutter, 12.dp),
            ) {
                Column(Modifier.padding(18.dp)) {
                    Text(
                        stringResource(R.string.photos_lost_title),
                        fontSize = 16.sp, fontWeight = FontWeight.Bold, color = PPColor.Act,
                        modifier = Modifier.semantics {
                            heading()
                            liveRegion = LiveRegionMode.Polite
                        },
                    )
                    Spacer(Modifier.height(6.dp))
                    Text(
                        if (connection.daysUnreachable != null) {
                            pluralStringResource(R.plurals.photos_lost_body_days, connection.daysUnreachable, connection.daysUnreachable)
                        } else {
                            stringResource(R.string.photos_lost_body_unknown)
                        },
                        fontSize = 14.sp, lineHeight = 21.sp, color = PPColor.Ink60,
                    )
                    Spacer(Modifier.height(12.dp))
                    androidx.compose.material3.Button(
                        onClick = onReconnect,
                        modifier = Modifier.fillMaxWidth().height(PPSize.TapMin),
                        shape = RoundedCornerShape(PPSize.RadiusControl),
                        colors = androidx.compose.material3.ButtonDefaults.buttonColors(
                            containerColor = PPColor.Ink, contentColor = PPColor.Paper,
                        ),
                    ) {
                        Text(
                            stringResource(R.string.photos_lost_action),
                            fontSize = 17.sp, fontWeight = FontWeight.Bold,
                        )
                    }
                }
            }
        }

        if (guide != PhotosGuide.None) {
            LaunchedEffect(guide) { PLog.i("PPassGuide", "photos-guide: shown ${guide.logName}") }
            PhotosGuideCard(
                guide, computerName,
                goesToSettings = guideActionGoesToSettings,
                onAction = { onGuideAction(guide) },
                onDismiss = onGuideDismiss,
                modifier = Modifier.fillMaxWidth().padding(PPSize.PageGutter, 0.dp, PPSize.PageGutter, 12.dp),
            )
        }

        Row(
            Modifier.fillMaxWidth().padding(PPSize.PageGutter, 0.dp, PPSize.PageGutter, 12.dp).zIndex(1f),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (multiSelect.active) {
                Text(
                    stringResource(R.string.batch_selected_count, multiSelect.count),
                    style = androidx.compose.material3.MaterialTheme.typography.titleMedium,
                    color = PPColor.Ink,
                )
                androidx.compose.material3.TextButton(onClick = {
                    batchJob?.cancel()
                    removalController?.cancelPendingBeforeSystemSubmit()
                    multiSelect = multiSelect.clear()
                }) {
                    Text(
                        stringResource(R.string.batch_cancel_action),
                        style = androidx.compose.material3.MaterialTheme.typography.labelLarge,
                        color = PPColor.Ink,
                    )
                }
            } else {
                val filters = listOf(
                    TimelineFilter.All to R.string.chip_all,
                    TimelineFilter.LocalOnly to R.string.chip_local,
                    TimelineFilter.Family to R.string.chip_family,
                )
                val activeLabelRes = filters.first { it.first == filter }.second
                Box(modifier = Modifier.zIndex(1f)) {
                    TextButton(
                        onClick = { filterMenuExpanded = true },
                        contentPadding = PaddingValues(horizontal = 4.dp, vertical = 6.dp),
                        modifier = Modifier
                            .heightIn(min = 40.dp)
                            .zIndex(1f)
                            .testTag("photos_filter_dropdown"),
                    ) {
                        Text(
                            text = stringResource(activeLabelRes),
                            style = MaterialTheme.typography.titleMedium,
                            fontWeight = FontWeight.SemiBold,
                            color = PPColor.Ink,
                            maxLines = 1,
                            softWrap = false,
                            overflow = TextOverflow.Ellipsis,
                        )
                        Icon(
                            imageVector = Icons.Filled.ArrowDropDown,
                            contentDescription = stringResource(R.string.photos_filter_menu_a11y),
                            tint = PPColor.Ink60,
                            modifier = Modifier.size(20.dp),
                        )
                    }
                    DropdownMenu(
                        expanded = filterMenuExpanded,
                        onDismissRequest = { filterMenuExpanded = false },
                        containerColor = PPColor.Paper,
                    ) {
                        filters.forEach { (item, labelRes) ->
                            DropdownMenuItem(
                                text = {
                                    Text(
                                        text = stringResource(labelRes),
                                        style = MaterialTheme.typography.bodyLarge,
                                        color = PPColor.Ink,
                                    )
                                },
                                trailingIcon = if (filter == item) {
                                    {
                                        Icon(
                                            imageVector = Icons.Filled.Check,
                                            contentDescription = null,
                                            tint = PPColor.Ink,
                                            modifier = Modifier.size(18.dp),
                                        )
                                    }
                                } else null,
                                onClick = {
                                    filter = item
                                    filterMenuExpanded = false
                                },
                                modifier = Modifier.testTag("photos_filter_${item.name.lowercase()}"),
                            )
                        }
                    }
                }
                if (shown.isNotEmpty()) {
                    androidx.compose.material3.TextButton(onClick = { multiSelect = multiSelect.enterEmpty() }) {
                        Text(
                            stringResource(R.string.batch_select_action),
                            style = androidx.compose.material3.MaterialTheme.typography.labelLarge,
                            color = PPColor.Ink,
                        )
                    }
                }
            }
        }

        if (chrome.showReconnecting) {
            Text(
                stringResource(R.string.photos_live_reconnecting),
                fontSize = 13.sp, color = PPColor.Ink40,
                modifier = Modifier.fillMaxWidth().padding(PPSize.PageGutter, 0.dp, PPSize.PageGutter, 12.dp)
                    .semantics { liveRegion = LiveRegionMode.Polite },
            )
        }

        if (chrome.showExhaustedRetry) {
            Row(
                Modifier.fillMaxWidth().padding(PPSize.PageGutter, 0.dp, PPSize.PageGutter, 12.dp),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    stringResource(R.string.photos_live_disconnected),
                    fontSize = 13.sp, color = PPColor.Ink40,
                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                )
                Text(
                    stringResource(R.string.photos_live_retry),
                    fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = PPColor.Ink,
                    modifier = Modifier.clickable { holder.retry() }.padding(6.dp),
                )
            }
        }

        if (holder.showingOfflineIndex && items.isNotEmpty() && !connection.needsRepair && !chrome.showReconnecting && !chrome.showExhaustedRetry) {
            Text(
                stringResource(R.string.photos_offline_cached_hint),
                style = androidx.compose.material3.MaterialTheme.typography.bodySmall,
                color = PPColor.Ink40,
                modifier = Modifier.fillMaxWidth().padding(PPSize.PageGutter, 0.dp, PPSize.PageGutter, 12.dp)
                    .semantics { liveRegion = LiveRegionMode.Polite },
            )
        }

        if (scopeEmptyHint != null) {
            LaunchedEffect(Unit) { PLog.i("PPassGuide", "photos-guide: scope empty hint") }
            Text(
                scopeEmptyHint,
                fontSize = 13.sp, color = PPColor.Ink40,
                modifier = Modifier.fillMaxWidth().padding(PPSize.PageGutter, 0.dp, PPSize.PageGutter, 12.dp),
            )
        }

        PullToRefreshBox(
            isRefreshing = holder.refreshing,
            onRefresh = { holder.refresh() },
            modifier = Modifier.fillMaxWidth().weight(1f),
        ) {
        when {
            items.isEmpty() && loader == null -> Center(stringResource(R.string.photos_loading))
            items.isEmpty() && loading -> Center(stringResource(R.string.photos_loading))
            items.isEmpty() && error != null && chrome.showTimelineError -> Center(stringResource(R.string.photos_unreachable), live = true)
            error != null && items.isEmpty() -> Unit
            items.isEmpty() -> Center(stringResource(R.string.home_empty_albums))
            shown.isEmpty() -> Center(stringResource(R.string.photos_filter_empty))
            else -> LazyVerticalGrid(
                columns = GridCells.Fixed(3),
                state = gridState,
                modifier = Modifier.fillMaxSize().padding(horizontal = PPSize.PageGutter).testTag("photos_grid"),
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                for ((month, group) in groupByMonth(shown)) {
                    item(key = "hdr-$month", span = { GridItemSpan(3) }) {
                        Text(
                            month,
                            fontSize = 18.sp, fontFamily = PPFont.Serif,
                            color = PPColor.Ink,
                            modifier = Modifier.fillMaxWidth().padding(0.dp, 16.dp, 0.dp, 6.dp),
                        )
                    }
                    items(group, key = { it.hash }) { asset ->
                        SelectableThumbCell(
                            localMedia = localMedia,
                            asset = asset,
                            isMine = localNodeId?.let { asset.sourceDeviceOrNull() == it } == true,
                            selectionActive = multiSelect.active,
                            selected = asset.hash in multiSelect.selectedHashes,
                            showOnDeviceRemovableBadge = shouldShowOnDeviceRemovableBadge(
                                selectionActive = multiSelect.active,
                                osSupported = removalController?.isOsSupported == true,
                                eligibility = cleanupProjection.eligibilityForHash(asset.hash),
                            ),
                            refreshGeneration = refreshGeneration,
                            motionClip = resolveMotionClip(asset, resolver = motionClipResolver),
                            onClick = {
                                if (multiSelect.active) {
                                    multiSelect = multiSelect.toggle(asset.hash)
                                } else {
                                    updateViewer(MediaViewerSession.open(shown, asset.hash))
                                }
                            },
                            onLongClick = {
                                multiSelect = multiSelect.enterWith(asset.hash)
                            },
                        )
                    }
                }
                if (next != null) {
                    item(key = "pager", span = { GridItemSpan(maxLineSpan) }) {
                        LaunchedEffect(next, holder.appendError) {
                            if (holder.appendError == null) {
                                next?.let { holder.appendNextPage(it) }
                            }
                        }
                        PhotosPagerFooter(
                            appendFailed = holder.appendError != null,
                            onRetry = {
                                scope.launch {
                                    next?.let { holder.appendNextPage(it) }
                                }
                            },
                        )
                    }
                }
            }
        }
        }
        if (multiSelect.active) {
            BatchActionBar(
                selectedCount = multiSelect.count,
                busy = batchBusy || removalBusy,
                busyStatus = if (removalBusy) BatchBusyStatus.RemovingFromPhone else batchStatus,
                showAddToAlbum = true,
                addToAlbumEnabled = connection.isConnected,
                showRemoveFromPhone = removalController != null,
                removableOnPhoneCount = removableSelectedCount,
                onSave = {
                    val targets = shown.filter { it.hash in multiSelect.selectedHashes }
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
                                coordinator = loader?.let { AppOriginalServices.coordinator(context, it, connection.isConnected) },
                                localLibrary = localLibrary,
                                onProgress = { done, total ->
                                    batchStatus = BatchBusyStatus.Saving(done, total)
                                },
                            )
                            onShowNotice(formatBatchSaveNotice(context, summary))
                            multiSelect = multiSelect.clear()
                        } catch (e: kotlinx.coroutines.CancellationException) {
                            throw e
                        } finally {
                            batchBusy = false
                            batchStatus = null
                        }
                    }
                },
                onShare = {
                    val targets = shown.filter { it.hash in multiSelect.selectedHashes }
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
                                coordinator = loader?.let { AppOriginalServices.coordinator(context, it, connection.isConnected) },
                                localLibrary = localLibrary,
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
                                val previous = java.io.File(previousPath)
                                if (previous != prepared.batchDir) {
                                    ActiveBatchShareRegistry.unregister(previous)
                                    deleteBatchDirectoryRecursively(previous)
                                }
                            }
                            activeShareBatchDirPath = prepared.batchDir.absolutePath
                            try {
                                batchShareLauncher.launch(intent)
                            } catch (t: Throwable) {
                                ActiveBatchShareRegistry.unregister(prepared.batchDir)
                                deleteBatchDirectoryRecursively(prepared.batchDir)
                                activeShareBatchDirPath = null
                                throw t
                            }
                            multiSelect = multiSelect.clear()
                        } catch (e: kotlinx.coroutines.CancellationException) {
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
                    if (batchBusy || removalBusy) return@BatchActionBar
                    if (!connection.isConnected) {
                        onShowNotice(context.getString(R.string.albums_offline_write_blocked))
                    } else {
                        showAlbumPicker = true
                    }
                },
                onRemoveFromPhone = {
                    if (batchBusy || removalBusy) return@BatchActionBar
                    removalController?.requestBatch(
                        selectedHashes = multiSelect.selectedHashes,
                        isOnline = connection.isConnected,
                    )
                },
            )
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
                    isOnline = connection.isConnected,
                    removalController = removalController,
                ) { updateViewer(null) }
            }
        },
    )
}

@Composable
internal fun PhotosPagerFooter(
    appendFailed: Boolean,
    onRetry: () -> Unit,
    modifier: Modifier = Modifier,
) {
    if (!appendFailed) return
    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(vertical = 12.dp)
            .testTag("photos_pager_retry_row"),
        horizontalArrangement = Arrangement.Center,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = stringResource(R.string.albums_op_failed),
            style = MaterialTheme.typography.bodySmall,
            color = PPColor.Ink40,
        )
        TextButton(
            onClick = onRetry,
            modifier = Modifier.testTag("photos_pager_retry_btn"),
        ) {
            Text(
                text = stringResource(R.string.photos_live_retry),
                style = MaterialTheme.typography.labelLarge,
                color = PPColor.Ink,
            )
        }
    }
}

@Composable
internal fun rememberLocalSourceLoader(
    loader: TimelineLoader?,
    context: Context,
): LocalFirstLoader<Bitmap> {
    val app = context.applicationContext
    val originals = remember(app) { AppOriginalServices.localOriginals(app) }
    val localLibrary = remember(app) { AppOriginalServices.localLibrary(app) }
    return remember(loader, originals, localLibrary) {
        LocalFirstLoader(
            local = originals,
            remoteThumb = { hash, size -> loader?.thumb(hash, size) },
            remoteDownload = { hash, dest -> loader?.download(hash, dest) { _, _ -> } },
            localLibrary = localLibrary,
        )
    }
}

private fun groupByMonth(items: List<AssetMeta>): List<Pair<String, List<AssetMeta>>> {
    val fmt = java.text.SimpleDateFormat("yyyy.MM", java.util.Locale.getDefault())
    return items.groupBy { fmt.format(java.util.Date(it.takenAt * 1000)) }
        .entries.map { it.key to it.value }
}

internal suspend fun resolveThumbTile(
    current: Bitmap?,
    cacheKey: String,
    cached: (String) -> Bitmap? = { thumbCache.get(it) },
    fetch: suspend () -> Bitmap?,
): Bitmap? {
    if (current != null) return current
    return cached(cacheKey) ?: fetch()
}

@Composable
private fun ThumbCell(
    localMedia: LocalFirstLoader<Bitmap>,
    asset: AssetMeta,
    isMine: Boolean,
    refreshGeneration: Int = 0,
    onOpen: () -> Unit,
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
        Modifier.aspectRatio(1f).clip(RoundedCornerShape(10.dp))
            .background(PPColor.Linen).clickable(onClick = onOpen),
        contentAlignment = Alignment.Center,
    ) {
        val displayBmp = bmp ?: placeholderBmp
        if (displayBmp != null) {
            Image(
                bitmap = displayBmp.asImageBitmap(), contentDescription = asset.hash.take(8),
                modifier = Modifier.fillMaxSize(), contentScale = ContentScale.Crop,
            )
        }
        if (asset.mediaType.startsWith("video")) {
            if (durationLabel != null) {
                VideoDurationBadge(durationLabel, Modifier.align(Alignment.BottomEnd).padding(6.dp))
            } else {
                VideoBadge(Modifier.align(Alignment.BottomEnd).padding(6.dp))
            }
        }
    }
}

@Composable
private fun VideoDurationBadge(duration: String, modifier: Modifier = Modifier) {
    Box(
        modifier = modifier
            .clip(RoundedCornerShape(6.dp))
            .background(androidx.compose.ui.graphics.Color.Black.copy(alpha = 0.55f))
            .padding(horizontal = 6.dp, vertical = 2.dp),
    ) {
        Text(
            text = duration,
            style = androidx.compose.material3.MaterialTheme.typography.labelSmall,
            color = androidx.compose.ui.graphics.Color.White,
        )
    }
}

@Composable
private fun VideoBadge(modifier: Modifier = Modifier) {
    androidx.compose.foundation.Canvas(modifier.size(22.dp)) {
        val r = size.minDimension / 2f
        drawCircle(color = androidx.compose.ui.graphics.Color.Black.copy(alpha = 0.45f), radius = r)
        val triSize = r * 0.9f
        val cx = center.x + r * 0.08f
        val path = androidx.compose.ui.graphics.Path().apply {
            moveTo(cx - triSize * 0.45f, center.y - triSize * 0.55f)
            lineTo(cx - triSize * 0.45f, center.y + triSize * 0.55f)
            lineTo(cx + triSize * 0.55f, center.y)
            close()
        }
        drawPath(path, color = androidx.compose.ui.graphics.Color.White)
    }
}

private enum class ViewerOp { Save, Share }

// 协议层 AssetMeta.width/height 用 0 表示数据库 NULL，<= 0 即未知尺寸
internal fun dimensionsText(width: Int, height: Int): String? =
    if (width > 0 && height > 0) "$width×$height" else null

@Composable
internal fun MediaViewer(
    loader: TimelineLoader,
    localMedia: LocalFirstLoader<Bitmap>,
    session: MediaViewerSession,
    localNodeId: String?,
    motionClipResolver: MotionClipResolver = MotionClipResolver.FromProto,
    openMotionClipReader: (suspend (MotionClipRef) -> VideoRangeReader?)? = null,
    isOnline: Boolean = true,
    removalController: DeviceRemovalController<IntentSender>? = null,
    onClose: () -> Unit,
) {
    val pagerState = rememberPagerState(
        initialPage = session.initialPage,
        pageCount = { session.assets.size },
    )
    var chromeVisible by rememberSaveable { mutableStateOf(true) }
    val cleanupProjection by removalController?.projection?.collectAsState()
        ?: remember { mutableStateOf(CleanupProjection(CleanupLocalPool.EMPTY, osSupported = false)) }
    val removalBusy by removalController?.busy?.collectAsState()
        ?: remember { mutableStateOf(false) }

    HorizontalPager(
        state = pagerState,
        modifier = Modifier.fillMaxSize(),
        beyondViewportPageCount = 1,
    ) { page ->
        val asset = session.assets[page]
        val isMine = localNodeId?.let { asset.sourceDeviceOrNull() == it } == true
        val isActivePage = pagerState.currentPage == page
        if (asset.mediaType.startsWith("video")) {
            VideoScreen(
                loader = loader,
                localMedia = localMedia,
                asset = asset,
                isMine = isMine,
                onClose = onClose,
                isActivePage = isActivePage,
                chromeVisible = chromeVisible,
                onToggleChrome = { chromeVisible = toggleViewerChrome(chromeVisible) },
                onEnsureChromeVisible = { chromeVisible = true },
                cleanupProjection = cleanupProjection,
                osTrashSupported = removalController?.isOsSupported == true,
                removalBusy = removalBusy,
                onRequestRemoveFromPhone = removalController?.let { ctrl ->
                    { ctrl.requestSingle(asset.hash, isOnline) }
                },
            )
        } else {
            val pageMotionClipReader: suspend (MotionClipRef) -> VideoRangeReader? = remember(loader, asset.hash, asset.bytes, openMotionClipReader) {
                openMotionClipReader ?: { clip ->
                    val declared = motionClipBlobDeclaredBytes(asset, clip)
                    loader.openVideoRangeReader(clip.blobHash, declared)
                }
            }
            PhotoViewer(
                localMedia = localMedia,
                asset = asset,
                isMine = isMine,
                motionClip = resolveMotionClip(asset, resolver = motionClipResolver),
                isActivePage = isActivePage,
                openMotionClipReader = pageMotionClipReader,
                loader = loader,
                isOnline = isOnline,
                chromeVisible = chromeVisible,
                onToggleChrome = { chromeVisible = toggleViewerChrome(chromeVisible) },
                cleanupProjection = cleanupProjection,
                osTrashSupported = removalController?.isOsSupported == true,
                removalBusy = removalBusy,
                onRequestRemoveFromPhone = removalController?.let { ctrl ->
                    { ctrl.requestSingle(asset.hash, isOnline) }
                },
                onClose = onClose,
            )
        }
    }
}

private data class DecodedTileOverlay(
    val bitmap: Bitmap,
    val plan: VisibleRegionTilePlan,
    val displayWidth: Int,
    val displayHeight: Int,
)

@Composable
private fun PhotoViewer(
    localMedia: LocalFirstLoader<Bitmap>,
    asset: AssetMeta,
    isMine: Boolean,
    motionClip: MotionClipRef? = null,
    isActivePage: Boolean = true,
    openMotionClipReader: (suspend (MotionClipRef) -> VideoRangeReader?)? = null,
    loader: TimelineLoader? = null,
    isOnline: Boolean = true,
    chromeVisible: Boolean = true,
    onToggleChrome: () -> Unit = {},
    cleanupProjection: CleanupProjection = CleanupProjection(CleanupLocalPool.EMPTY, osSupported = false),
    osTrashSupported: Boolean = false,
    removalBusy: Boolean = false,
    onRequestRemoveFromPhone: (() -> Unit)? = null,
    onClose: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val lifecycleOwner = LocalLifecycleOwner.current
    val mediaCache = remember(context) { AppMediaCache.get(context) }
    val localLibrary = remember(context) { AppOriginalServices.localLibrary(context) }
    val localRevision by localLibrary.revisions.collectAsState()
    val coordinator = remember(context, loader, isOnline) {
        loader?.let { AppOriginalServices.coordinator(context, it, isOnline) }
    }
    val imageDecoder = remember(localLibrary) { AndroidOriginalImageDecoder(localLibrary) }

    var pageState by remember(asset.hash) {
        mutableStateOf(
            PageAssetState(
                assetHash = asset.hash,
                inSystemGallery = localLibrary.peekKnownInGallery(asset.hash),
                displaySource = ViewerDisplaySource.PREVIEW_1440,
            ),
        )
    }

    var lastLeaseReleaseJob by remember(asset.hash) { mutableStateOf<Job?>(null) }
    LaunchedEffect(asset.hash, asset.bytes, localRevision, coordinator, isActivePage) {
        val c = coordinator ?: return@LaunchedEffect
        if (isActivePage) {
            // 等待失活时排队的 lease 释放 + 巨图槽清理完成，避免滑回时读到已删文件或过期句柄。
            lastLeaseReleaseJob?.join()
        }
        val probed = c.probeAsset(asset)
        pageState = mergeProbedPageAssetState(pageState, probed)
    }

    DisposableEffect(lifecycleOwner, localLibrary) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                scope.launch { localLibrary.invalidate() }
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    val hasCachedHandle = pageState.originalHandle is OriginalHandle.CachedFile
    DisposableEffect(coordinator, asset.hash, hasCachedHandle, isActivePage) {
        val c = coordinator
        val leaseJob = if (c != null && hasCachedHandle && isActivePage) {
            c.acquireLeaseAsync(asset.hash)
        } else {
            null
        }
        onDispose {
            if (c != null && leaseJob != null) {
                lastLeaseReleaseJob = c.releaseLeaseAfter(leaseJob, asset.hash)
            }
        }
    }

    // 大图查看优先请求 S1440（老服务端自动降级 S1024）并缓存进桶 2，未加载前先展示 256 缓存或 thumbhash 占位。
    var previewMissing by remember(asset.hash) { mutableStateOf(false) }
    val initialPreview = remember(asset.hash, asset.thumbhash) {
        thumbCache.get("${asset.hash}/1440")
            ?: thumbCache.get("${asset.hash}/1024")
            ?: thumbCache.get("${asset.hash}/256")
            ?: decodeThumbHashBitmap(asset.thumbhash)
    }
    @Suppress("ProduceStateDoesNotAssignValue")
    val bmp by produceState<Bitmap?>(initialValue = initialPreview, asset.hash) {
        val loaded = runCatching { localMedia.thumb(asset, ThumbSize.S1440, isMine) }.getOrNull()
        if (loaded != null) {
            value = loaded
        } else if (value == null) {
            value = thumbCache.get("${asset.hash}/256") ?: decodeThumbHashBitmap(asset.thumbhash)
        }
        previewMissing = value == null
    }
    val zoomableState = rememberZoomableState()
    var stageSizePx by remember(asset.hash) { mutableStateOf(IntSize.Zero) }
    val textureLifecycle = remember(asset.hash) { OriginalTextureLifecycle<Bitmap, RegionDecodeSession>() }
    var baseOriginalBmp by remember(asset.hash) { mutableStateOf<Bitmap?>(null) }
    var headerInfo by remember(asset.hash) { mutableStateOf<ImageHeaderInfo?>(null) }
    var regionSession by remember(asset.hash) { mutableStateOf<RegionDecodeSession?>(null) }
    var tileOverlay by remember(asset.hash) { mutableStateOf<DecodedTileOverlay?>(null) }

    DisposableEffect(textureLifecycle) {
        onDispose {
            tileOverlay = null
            baseOriginalBmp = null
            headerInfo = null
            regionSession = null
            textureLifecycle.releaseAll()
        }
    }

    LaunchedEffect(isActivePage, pageState.originalHandle, stageSizePx) {
        if (!isActivePage || pageState.originalHandle == null) {
            tileOverlay = null
            baseOriginalBmp = null
            headerInfo = null
            regionSession?.close()
            regionSession = null
            textureLifecycle.setActive(false)
            return@LaunchedEffect
        }
        if (!shouldDecodeOriginalBase(isActivePage, pageState.originalHandle, stageSizePx.width, stageSizePx.height)) {
            return@LaunchedEffect
        }
        textureLifecycle.setActive(true)
        val handle = pageState.originalHandle ?: return@LaunchedEffect
        val decoded = loadAndAttachResourceSafely(
            create = { imageDecoder.decodeScreenSizedBitmap(handle, stageSizePx.width, stageSizePx.height) },
            onAttach = { res ->
                textureLifecycle.attachBase(res.bitmap)
                baseOriginalBmp = res.bitmap
                headerInfo = res.header
            },
            onDispose = { res -> res.bitmap.recycle() },
        )
        if (decoded == null) {
            if (handle is OriginalHandle.CachedFile && coordinator != null) {
                val reProbed = coordinator.probeAsset(asset)
                if (reProbed.originalHandle == null) {
                    pageState = reProbed
                }
            }
            return@LaunchedEffect
        }
        loadAndAttachResourceSafely(
            create = { imageDecoder.openRegionSession(handle, decoded.header) },
            onAttach = { session ->
                textureLifecycle.attachSession(session)
                regionSession = session
            },
            onDispose = { session -> session.close() },
        )
    }

    val userZoom = zoomableState.contentTransformation.scaleMetadata.userZoom
    val transformedBounds = zoomableState.transformedContentBounds
    val currentTilePlan = remember(
        isActivePage,
        userZoom,
        headerInfo,
        stageSizePx,
        transformedBounds.left,
        transformedBounds.top,
        transformedBounds.right,
        transformedBounds.bottom,
    ) {
        val h = headerInfo
        if (!isActivePage || h == null || userZoom <= REGION_ZOOM_THRESHOLD) {
            null
        } else {
            computeVisibleRegionTilePlan(
                displayWidth = h.displayWidth,
                displayHeight = h.displayHeight,
                viewportWidthPx = stageSizePx.width,
                viewportHeightPx = stageSizePx.height,
                boundsLeft = transformedBounds.left,
                boundsTop = transformedBounds.top,
                boundsRight = transformedBounds.right,
                boundsBottom = transformedBounds.bottom,
            )
        }
    }

    LaunchedEffect(isActivePage, regionSession, currentTilePlan) {
        val session = regionSession
        val plan = currentTilePlan
        if (!isActivePage || session == null || plan == null) {
            tileOverlay = null
            textureLifecycle.clearTile()
            return@LaunchedEffect
        }
        kotlinx.coroutines.delay(50L)
        loadAndAttachResourceSafely(
            create = { session.decodeTile(plan) },
            onAttach = { tile ->
                textureLifecycle.attachTile(tile)
                tileOverlay = DecodedTileOverlay(
                    bitmap = tile,
                    plan = plan,
                    displayWidth = session.header.displayWidth,
                    displayHeight = session.header.displayHeight,
                )
            },
            onDispose = { tile -> tile.recycle() },
        )
    }

    var pullDownPx by remember(asset.hash) { mutableStateOf(0f) }
    val pullThresholdPx = with(LocalDensity.current) { 96.dp.toPx() }
    val atMinimumZoom = (zoomableState.zoomFraction ?: 0f) <= 0f
    LaunchedEffect(atMinimumZoom) {
        if (!atMinimumZoom) pullDownPx = 0f
    }
    val pullToDismissModifier = Modifier.pointerInput(asset.hash, atMinimumZoom) {
        if (atMinimumZoom) {
            detectVerticalDragGestures(
                onDragStart = { pullDownPx = 0f },
                onVerticalDrag = { change, dragAmount ->
                    pullDownPx = (pullDownPx + dragAmount).coerceAtLeast(0f)
                    change.consume()
                },
                onDragCancel = { pullDownPx = 0f },
                onDragEnd = {
                    if (canDismissFromPull(
                        zoomFraction = zoomableState.zoomFraction ?: 0f,
                        dragPx = pullDownPx,
                        thresholdPx = pullThresholdPx,
                    )) {
                        onClose()
                    }
                    pullDownPx = 0f
                },
            )
        }
    }
    val resolvedClip = remember(asset.hash, asset.mediaType, motionClip) {
        resolveMotionClip(asset, rawMotionClip = motionClip)
    }
    val currentOpenMotionClipReader by rememberUpdatedState(openMotionClipReader)
    val currentIsMine by rememberUpdatedState(isMine)
    val currentLocalMedia by rememberUpdatedState(localMedia)
    val currentCoordinator by rememberUpdatedState(coordinator)
    val liveController = remember(asset.hash, resolvedClip) {
        LivePhotoPlaybackController(
            clip = resolvedClip,
            openSource = { clip ->
                val readerOpener = currentOpenMotionClipReader ?: { null }
                openMotionClipSource(
                    asset = asset,
                    clip = clip,
                    isMine = currentIsMine,
                    localMedia = currentLocalMedia,
                    openRangeReader = readerOpener,
                    localCachedOriginal = { targetAsset ->
                        val hit = currentCoordinator?.findAvailableLocalFile(targetAsset)
                        if (hit != null) {
                            val protectPrefix = if (!hit.second) originalBucketPrefix(targetAsset.hash) else null
                            hit.first to protectPrefix
                        } else {
                            null
                        }
                    },
                )
            },
        )
    }
    val livePhase by liveController.phase.collectAsState()
    val liveNoticeRes by liveController.noticeRes.collectAsState()
    DisposableEffect(liveController) {
        onDispose { liveController.dispose() }
    }
    LaunchedEffect(isActivePage) {
        if (!isActivePage) {
            liveController.onPageInactive()
        }
    }
    var busy by remember { mutableStateOf(false) }
    var notice by remember { mutableStateOf<String?>(null) }
    val share = remember { shareDir(context) }
    var activeSingleShareDirPath by rememberSaveable(asset.hash) { mutableStateOf<String?>(null) }

    val openLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.StartActivityForResult()
    ) {
        activeSingleShareDirPath?.let { path ->
            val dir = File(path)
            ActiveBatchShareRegistry.unregister(dir)
            deleteBatchDirectoryRecursively(dir)
            activeSingleShareDirPath = null
        }
        share.listFiles()?.filter { it.isFile }?.forEach { it.delete() }
    }

    fun runViewOriginal() {
        val c = coordinator ?: return
        if (busy || pageState.loadPhase == OriginalLoadPhase.LOADING) return
        notice = null
        pageState = pageState.copy(loadPhase = OriginalLoadPhase.LOADING, lastFailure = null)
        scope.launch {
            when (val res = c.ensureOriginalForView(asset)) {
                is OriginalAcquireResult.Ready -> {
                    pageState = pageState.copy(
                        displaySource = ViewerDisplaySource.LOCAL_ORIGINAL,
                        originalHandle = OriginalHandle.CachedFile(res.filePath, res.isOversizedSlot),
                        loadPhase = OriginalLoadPhase.READY,
                        lastFailure = null,
                    )
                }
                is OriginalAcquireResult.LocalUriReady -> {
                    pageState = pageState.copy(
                        inSystemGallery = true,
                        displaySource = ViewerDisplaySource.LOCAL_ORIGINAL,
                        originalHandle = OriginalHandle.LocalUri(res.uri),
                        loadPhase = OriginalLoadPhase.READY,
                        lastFailure = null,
                    )
                }
                is OriginalAcquireResult.Failed -> {
                    pageState = pageState.copy(
                        loadPhase = OriginalLoadPhase.IDLE,
                        lastFailure = res.reason,
                    )
                }
            }
        }
    }

    fun runAssetAction(op: ViewerOp) {
        if (busy) return
        busy = true
        notice = null
        scope.launch {
            try {
                val c = coordinator
                if (c != null) {
                    when (op) {
                        ViewerOp.Save -> {
                            when (val res = c.saveOriginalToGallery(asset)) {
                                is SaveOriginalResult.Saved -> {
                                    pageState = c.probeAsset(asset).copy(lastFailure = null)
                                    notice = context.getString(
                                        if (res.alreadyExisted) R.string.already_in_gallery
                                        else R.string.saved_to_gallery,
                                    )
                                }
                                is SaveOriginalResult.Failed -> {
                                    notice = context.getString(originalFailureMessageRes(res.reason))
                                }
                            }
                        }
                        ViewerOp.Share -> {
                            when (val res = c.prepareSingleShare(asset)) {
                                is SingleShareResult.DirectUri -> {
                                    openLauncher.launch(
                                        shareUriIntent(
                                            context,
                                            Uri.parse(res.uri),
                                            asset,
                                            context.getString(R.string.share_to),
                                        ),
                                    )
                                }
                                is SingleShareResult.TempFile -> {
                                    activeSingleShareDirPath?.let { prevPath ->
                                        val prevDir = File(prevPath)
                                        if (prevDir.absolutePath != res.sessionDirPath) {
                                            ActiveBatchShareRegistry.unregister(prevDir)
                                            deleteBatchDirectoryRecursively(prevDir)
                                        }
                                    }
                                    activeSingleShareDirPath = res.sessionDirPath
                                    val shareFile = File(res.filePath)
                                    try {
                                        openLauncher.launch(
                                            shareIntent(
                                                context,
                                                shareFile,
                                                asset,
                                                context.getString(R.string.share_to),
                                            ),
                                        )
                                    } catch (t: Throwable) {
                                        val dir = File(res.sessionDirPath)
                                        ActiveBatchShareRegistry.unregister(dir)
                                        deleteBatchDirectoryRecursively(dir)
                                        activeSingleShareDirPath = null
                                        throw t
                                    }
                                }
                                is SingleShareResult.Failed -> {
                                    notice = context.getString(originalFailureMessageRes(res.reason))
                                }
                            }
                        }
                    }
                } else {
                    share.listFiles()?.filter { it.isFile }?.forEach { it.delete() }
                    val file = localMedia.fetchOriginal(asset, isMine, File(share, "asset-${asset.hash.take(16)}"))
                    when (op) {
                        ViewerOp.Save -> {
                            val saved = saveToGallery(context, file, asset)
                            file.delete()
                            notice = context.getString(
                                if (saved.alreadyExisted) R.string.already_in_gallery
                                else R.string.saved_to_gallery
                            )
                        }
                        ViewerOp.Share -> {
                            openLauncher.launch(
                                shareIntent(
                                    context, file, asset,
                                    context.getString(R.string.share_to),
                                ),
                            )
                        }
                    }
                }
            } catch (_: android.content.ActivityNotFoundException) {
                notice = context.getString(R.string.no_app_for_file)
            } catch (_: Throwable) {
                notice = context.getString(R.string.share_download_failed)
            } finally {
                busy = false
            }
        }
    }

    androidx.compose.material3.ProvideTextStyle(
        androidx.compose.material3.LocalTextStyle.current.copy(fontFamily = PPFont.Sans),
    ) {
        val actionsDisabled = busy || removalBusy
        val chromeSpec = viewerChromeSpecOf(busy = actionsDisabled)
        val projection = projectViewerOriginalState(pageState, actionBusy = actionsDisabled)
        val eligibility = remember(cleanupProjection, asset.hash) {
            cleanupProjection.eligibilityForHash(asset.hash)
        }
        val onLocalDevice = projection.inSystemGallery || eligibility.isEligible
        val primaryMenuAction = projectViewerPrimaryMenuAction(
            onLocalDevice = onLocalDevice,
            eligibility = eligibility,
            osSupported = osTrashSupported && onRequestRemoveFromPhone != null,
        )
        var menuExpanded by remember { mutableStateOf(false) }

        ViewerStageScaffold(
            chromeVisible = chromeVisible,
            topChrome = {
                Row(
                    Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        IconButton(onClick = onClose) {
                            Icon(
                                imageVector = Icons.AutoMirrored.Filled.ArrowBack,
                                contentDescription = stringResource(chromeSpec.closeDescriptionRes),
                                tint = PPColor.Paper,
                            )
                        }
                        Text(
                            text = viewerCompactDateText(asset.takenAt),
                            style = MaterialTheme.typography.titleSmall,
                            color = PPColor.Paper,
                            maxLines = 1,
                            modifier = Modifier.testTag("viewer_compact_date"),
                        )
                    }
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        if (resolvedClip != null) {
                            LivePhotoViewerToggle(
                                phase = livePhase,
                                onToggle = {
                                    notice = null
                                    liveController.toggle(scope)
                                },
                                modifier = Modifier.padding(end = 2.dp),
                            )
                        }
                        if (actionsDisabled) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(18.dp).padding(end = 4.dp),
                                strokeWidth = 2.dp,
                                color = PPColor.Paper,
                            )
                        }
                        Box {
                            IconButton(
                                onClick = { menuExpanded = true },
                                enabled = chromeSpec.actionsEnabled,
                                modifier = Modifier.testTag("viewer_more_menu_btn"),
                            ) {
                                Icon(
                                    imageVector = Icons.Filled.MoreVert,
                                    contentDescription = stringResource(R.string.source_more_actions),
                                    tint = PPColor.Paper,
                                )
                            }
                            DropdownMenu(
                                expanded = menuExpanded,
                                onDismissRequest = { menuExpanded = false },
                                containerColor = PPColor.Paper,
                            ) {
                                DropdownMenuItem(
                                    text = {
                                        Text(
                                            text = stringResource(R.string.share),
                                            style = MaterialTheme.typography.bodyLarge,
                                            color = PPColor.Ink,
                                        )
                                    },
                                    enabled = chromeSpec.actionsEnabled,
                                    onClick = {
                                        menuExpanded = false
                                        runAssetAction(ViewerOp.Share)
                                    },
                                    modifier = Modifier.testTag("viewer_menu_share"),
                                )
                                when (primaryMenuAction) {
                                    ViewerPrimaryMenuAction.SaveToGallery -> {
                                        DropdownMenuItem(
                                            text = {
                                                Text(
                                                    text = stringResource(R.string.save_to_gallery),
                                                    style = MaterialTheme.typography.bodyLarge,
                                                    color = PPColor.Ink,
                                                )
                                            },
                                            enabled = chromeSpec.actionsEnabled,
                                            onClick = {
                                                menuExpanded = false
                                                runAssetAction(ViewerOp.Save)
                                            },
                                            modifier = Modifier.testTag("viewer_menu_save"),
                                        )
                                    }
                                    is ViewerPrimaryMenuAction.RemoveFromPhone -> {
                                        val removeLabel = if (primaryMenuAction.releasableBytes > 0L) {
                                            stringResource(
                                                R.string.viewer_remove_from_phone_size,
                                                Formatter.formatShortFileSize(context, primaryMenuAction.releasableBytes),
                                            )
                                        } else {
                                            stringResource(R.string.viewer_remove_from_phone_plain)
                                        }
                                        DropdownMenuItem(
                                            text = {
                                                Text(
                                                    text = removeLabel,
                                                    style = MaterialTheme.typography.bodyLarge,
                                                    color = PPColor.Act,
                                                )
                                            },
                                            enabled = chromeSpec.actionsEnabled,
                                            onClick = {
                                                menuExpanded = false
                                                onRequestRemoveFromPhone?.invoke()
                                            },
                                            modifier = Modifier.testTag("viewer_menu_remove_phone"),
                                        )
                                    }
                                    ViewerPrimaryMenuAction.None -> Unit
                                }
                            }
                        }
                    }
                }
            },
            stage = {
                val b = if (isActivePage) (baseOriginalBmp ?: bmp) else bmp
                Box(
                    Modifier
                        .fillMaxSize()
                        .clipToBounds()
                        .onSizeChanged { stageSizePx = it },
                    contentAlignment = Alignment.Center,
                ) {
                    if (b != null) {
                        Image(
                            bitmap = b.asImageBitmap(), contentDescription = null,
                            modifier = Modifier
                                .fillMaxSize()
                                .graphicsLayer { translationY = pullDownPx }
                                .then(pullToDismissModifier)
                                .zoomable(
                                    state = zoomableState,
                                    onClick = {
                                        if (livePhase != LivePhotoPhase.Still) {
                                            liveController.stop()
                                        } else {
                                            onToggleChrome()
                                        }
                                    },
                                    onLongClick = if (resolvedClip != null) {
                                        {
                                            notice = null
                                            liveController.start(scope)
                                        }
                                    } else {
                                        null
                                    },
                                ),
                            contentScale = ContentScale.Fit,
                        )
                        val activeTile = tileOverlay
                        if (isActivePage && activeTile != null && userZoom > REGION_ZOOM_THRESHOLD &&
                            transformedBounds.width > 1f && transformedBounds.height > 1f
                        ) {
                            Canvas(Modifier.fillMaxSize().clipToBounds()) {
                                val dstLeft = kotlin.math.round(
                                    transformedBounds.left +
                                        (activeTile.plan.leftPx.toFloat() / activeTile.displayWidth) * transformedBounds.width,
                                ).toInt()
                                val dstTop = kotlin.math.round(
                                    transformedBounds.top +
                                        (activeTile.plan.topPx.toFloat() / activeTile.displayHeight) * transformedBounds.height,
                                ).toInt()
                                val dstW = kotlin.math.round(
                                    ((activeTile.plan.rightPx - activeTile.plan.leftPx).toFloat() / activeTile.displayWidth) *
                                        transformedBounds.width,
                                ).toInt().coerceAtLeast(1)
                                val dstH = kotlin.math.round(
                                    ((activeTile.plan.bottomPx - activeTile.plan.topPx).toFloat() / activeTile.displayHeight) *
                                        transformedBounds.height,
                                ).toInt().coerceAtLeast(1)
                                drawImage(
                                    image = activeTile.bitmap.asImageBitmap(),
                                    dstOffset = IntOffset(dstLeft, dstTop),
                                    dstSize = IntSize(dstW, dstH),
                                    filterQuality = FilterQuality.Medium,
                                )
                            }
                        }
                        val activePlay = livePhase as? LivePhotoPhase.Playing
                        if (activePlay != null) {
                            LivePhotoPlayer(
                                source = activePlay.source,
                                muted = activePlay.muted,
                                mediaCache = mediaCache,
                                firstFrameRendered = activePlay.firstFrameRendered,
                                onFirstFrameRendered = { w, h -> liveController.onFirstFrameRendered(w, h) },
                                onEnded = { liveController.onPlaybackEnded() },
                                onError = { kind -> liveController.onPlaybackError(kind) },
                                onStopTap = { liveController.stop() },
                            )
                        }
                    } else {
                        Text(
                            stringResource(if (previewMissing) R.string.preview_unavailable else R.string.photos_loading),
                            style = MaterialTheme.typography.bodyLarge,
                            color = PPColor.PaperDim,
                            modifier = Modifier.clickable(onClick = onToggleChrome),
                        )
                    }
                }
            },
            bottomChrome = {
                val showCompactOriginal = coordinator != null && projection.showViewOriginalButton
                val statusNotice = projection.statusNoticeRes
                    ?.takeUnless { showCompactOriginal && projection.isLoadingOriginal }
                    ?.let { stringResource(it) }
                val activeNotice = notice
                    ?: liveNoticeRes?.let { stringResource(it) }
                    ?: statusNotice
                activeNotice?.let { ViewerNoticeText(it) }
                ViewerCompactBottomInfoBar(
                    asset = asset,
                    isMine = isMine,
                    onLocalDevice = onLocalDevice,
                    releasableBytes = eligibility.releasableBytes,
                    showCompactOriginal = showCompactOriginal,
                    isLoadingOriginal = projection.isLoadingOriginal,
                    originalEnabled = projection.viewOriginalEnabled,
                    isOnline = isOnline,
                    onViewOriginal = {
                        if (!isOnline && !projection.isLoadingOriginal) {
                            notice = context.getString(R.string.viewer_original_computer_offline)
                        } else {
                            runViewOriginal()
                        }
                    },
                )
            },
        )
    }
}

@Composable
internal fun ViewerAction(
    label: String,
    enabled: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    leadingIcon: androidx.compose.ui.graphics.vector.ImageVector? = null,
    height: androidx.compose.ui.unit.Dp = 44.dp,
) {
    Button(
        onClick = onClick,
        enabled = enabled,
        modifier = modifier.heightIn(min = height),
        shape = RoundedCornerShape(999.dp),
        colors = ButtonDefaults.buttonColors(
            containerColor = PPColor.Paper,
            contentColor = PPColor.Ink,
            disabledContainerColor = PPColor.PaperDim.copy(alpha = 0.35f),
            disabledContentColor = PPColor.PaperDim,
        ),
        contentPadding = PaddingValues(horizontal = 20.dp),
    ) {
        if (leadingIcon != null) {
            Icon(leadingIcon, contentDescription = null)
            Spacer(Modifier.size(6.dp))
        }
        Text(
            label,
            fontSize = 15.sp,
            fontWeight = FontWeight.SemiBold,
            color = LocalContentColor.current,
        )
    }
}

internal enum class PhotosGuide(val logName: String) {
    EnableScope("scope"),
    EnableBackground("background"),
    None("none"),
}

internal data class GuideFacts(
    val scopeOn: Boolean,
    val firstUploaded: Boolean,
    val backgroundOn: Boolean,
    val finished: Boolean,
)

internal fun photosGuideOf(f: GuideFacts): PhotosGuide = when {
    f.finished -> PhotosGuide.None
    !f.scopeOn -> PhotosGuide.EnableScope
    f.firstUploaded && !f.backgroundOn -> PhotosGuide.EnableBackground
    else -> PhotosGuide.None
}

internal fun scopeEmptyHintShown(f: GuideFacts, inScope: Long?): Boolean = f.scopeOn && inScope == 0L

@Composable
private fun PhotosGuideCard(
    guide: PhotosGuide,
    computerName: String,
    goesToSettings: Boolean,
    onAction: () -> Unit,
    onDismiss: () -> Unit,
    modifier: Modifier,
) {
    val label = if (guide == PhotosGuide.EnableScope && goesToSettings) R.string.auto_backup_blocked_action else R.string.photos_guide_enable
    val text = when (guide) {
        PhotosGuide.EnableScope -> stringResource(R.string.photos_guide_scope)
        PhotosGuide.EnableBackground -> stringResource(R.string.photos_guide_background)
        PhotosGuide.None -> return
    }
    Box(modifier) {
        ClosableNoticeCard(
            body = text,
            actionLabel = stringResource(label),
            onAction = onAction,
            closeLabel = stringResource(R.string.photos_guide_close),
            onClose = onDismiss,
        )
    }
}

internal const val VIEWER_BOTTOM_INFO_BAR_HEIGHT_DP = 40
internal const val VIEWER_COMPACT_ORIGINAL_BUTTON_HEIGHT_DP = 28

@Composable
internal fun ViewerCompactBottomInfoBar(
    asset: AssetMeta,
    isMine: Boolean,
    onLocalDevice: Boolean,
    releasableBytes: Long = 0L,
    showCompactOriginal: Boolean = false,
    isLoadingOriginal: Boolean = false,
    originalEnabled: Boolean = true,
    isOnline: Boolean = true,
    onViewOriginal: () -> Unit = {},
) {
    val context = LocalContext.current
    val thisDeviceLabel = stringResource(R.string.detail_source_this_device)
    val otherDeviceLabel = stringResource(R.string.detail_source_other_device)
    val onPhonePlain = stringResource(R.string.viewer_status_saved_on_phone_plain)
    val notOnPhone = stringResource(R.string.viewer_status_saved_not_on_phone)
    val infoLine = remember(
        asset,
        isMine,
        onLocalDevice,
        releasableBytes,
        thisDeviceLabel,
        otherDeviceLabel,
        onPhonePlain,
        notOnPhone,
    ) {
        buildViewerBottomInfoText(
            asset = asset,
            isMine = isMine,
            onLocalDevice = onLocalDevice,
            releasableBytes = releasableBytes,
            thisDeviceLabel = thisDeviceLabel,
            otherDeviceLabel = otherDeviceLabel,
            formatBytes = { bytes -> Formatter.formatShortFileSize(context, bytes) },
            formatOnPhone = { size -> context.getString(R.string.viewer_status_saved_on_phone, size) },
            onPhonePlain = onPhonePlain,
            notOnPhone = notOnPhone,
            formatMoreSources = { count -> context.getString(R.string.detail_sources_more, count) },
        )
    }
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .height(VIEWER_BOTTOM_INFO_BAR_HEIGHT_DP.dp)
            .testTag("viewer_bottom_info_bar"),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = infoLine,
            style = MaterialTheme.typography.bodySmall,
            color = PPColor.PaperDim,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier
                .weight(1f)
                .testTag("viewer_bottom_info_text"),
        )
        AnimatedVisibility(
            visible = showCompactOriginal,
            enter = fadeIn(),
            exit = fadeOut(),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Spacer(Modifier.width(10.dp))
                val a11yLabel = when {
                    isLoadingOriginal -> stringResource(R.string.viewer_loading_original)
                    asset.bytes > 0L -> stringResource(
                        viewOriginalButtonTextRes(hasKnownBytes = true),
                        Formatter.formatShortFileSize(context, asset.bytes),
                    )
                    else -> stringResource(viewOriginalButtonTextRes(hasKnownBytes = false))
                }
                CompositionLocalProvider(LocalMinimumInteractiveComponentSize provides Dp.Unspecified) {
                    Surface(
                        onClick = onViewOriginal,
                        enabled = originalEnabled,
                        shape = RoundedCornerShape(999.dp),
                        color = PPColor.Paper.copy(alpha = if (isOnline || isLoadingOriginal) 0.18f else 0.10f),
                        border = BorderStroke(1.dp, PPColor.Paper.copy(alpha = 0.28f)),
                        modifier = Modifier
                            .height(VIEWER_COMPACT_ORIGINAL_BUTTON_HEIGHT_DP.dp)
                            .testTag("viewer_btn_view_original")
                            .semantics { contentDescription = a11yLabel },
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            if (isLoadingOriginal) {
                                CircularProgressIndicator(
                                    modifier = Modifier.size(11.dp),
                                    strokeWidth = 1.5.dp,
                                    color = PPColor.Paper,
                                )
                            }
                            Text(
                                text = stringResource(R.string.viewer_original_compact),
                                style = MaterialTheme.typography.labelSmall,
                                fontWeight = FontWeight.SemiBold,
                                color = if (isOnline || isLoadingOriginal) PPColor.Paper else PPColor.PaperDim,
                                maxLines = 1,
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun ViewerNoticeText(text: String) {
    Text(
        text,
        fontSize = 13.sp,
        color = PPColor.PaperDim,
        modifier = Modifier.padding(4.dp, 8.dp).semantics { liveRegion = LiveRegionMode.Polite },
        textAlign = androidx.compose.ui.text.style.TextAlign.Center,
    )
}

@Composable
private fun Center(text: String, live: Boolean = false) {
    // Material3 PullToRefreshBox 依赖子项嵌套滚动；加载/不可达/空/筛选空也必须可纵向滚动才能下拉刷新。
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val viewportHeight = maxHeight
        Box(
            Modifier
                .fillMaxSize()
                .verticalScroll(rememberScrollState()),
        ) {
            Box(
                Modifier
                    .fillMaxWidth()
                    .heightIn(min = viewportHeight)
                    .padding(34.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text, fontSize = PPSize.BodyMin, lineHeight = 26.sp,
                    color = PPColor.Ink40,
                    textAlign = androidx.compose.ui.text.style.TextAlign.Center,
                    modifier = if (live) Modifier.semantics { liveRegion = LiveRegionMode.Polite } else Modifier,
                )
            }
        }
    }
}
