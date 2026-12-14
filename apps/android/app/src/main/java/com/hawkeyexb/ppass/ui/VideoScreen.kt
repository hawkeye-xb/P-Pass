// 视频查看页：初始只展封面、大小与保存/分享入口（不自动下载）；按需直读本机、Range 流式分片播放或下载后播放，退出即释放播放器。
package com.hawkeyexb.ppass.ui

import android.graphics.Bitmap
import android.net.ConnectivityManager
import android.net.Network
import android.net.Uri
import android.text.format.Formatter
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Fill
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Tracks
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.AppOriginalServices
import com.hawkeyexb.ppass.backup.LocalFirstLoader
import com.hawkeyexb.ppass.backup.cleanup.CleanupAssetEligibility
import com.hawkeyexb.ppass.backup.cleanup.CleanupIneligibleReason
import com.hawkeyexb.ppass.backup.cleanup.CleanupProjection
import com.hawkeyexb.ppass.backup.cleanup.CleanupLocalPool
import com.hawkeyexb.ppass.cache.AppMediaCache
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.ThumbSize
import com.hawkeyexb.ppass.transport.IrohRangeDataSource
import com.hawkeyexb.ppass.transport.VideoRangeReader
import com.hawkeyexb.ppass.transport.videoSegmentKey
import java.io.File
import java.io.IOException
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asExecutor
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** #156：视频预览默认静音（音量 0f）。 */
internal const val DEFAULT_VIDEO_MUTED: Boolean = true

internal fun videoVolumeForMuteState(muted: Boolean): Float = if (muted) 0f else 1f

internal fun toggleVideoMuted(muted: Boolean): Boolean = !muted

internal fun videoMuteToggleLabelRes(muted: Boolean): Int =
    if (muted) R.string.video_unmute else R.string.video_mute

internal enum class VideoPlaybackErrorKind {
    UnsupportedCodec,
    NetworkOrStream,
    Other,
}

internal fun classifyPlaybackError(error: PlaybackException): VideoPlaybackErrorKind =
    classifyPlaybackError(error.errorCode, error.cause)

internal fun classifyPlaybackError(errorCode: Int, cause: Throwable? = null): VideoPlaybackErrorKind = when (errorCode) {
    PlaybackException.ERROR_CODE_DECODER_INIT_FAILED,
    PlaybackException.ERROR_CODE_DECODER_QUERY_FAILED,
    PlaybackException.ERROR_CODE_DECODING_FAILED,
    PlaybackException.ERROR_CODE_DECODING_FORMAT_EXCEEDS_CAPABILITIES,
    PlaybackException.ERROR_CODE_DECODING_FORMAT_UNSUPPORTED,
    PlaybackException.ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED,
    PlaybackException.ERROR_CODE_PARSING_MANIFEST_UNSUPPORTED,
    PlaybackException.ERROR_CODE_AUDIO_TRACK_INIT_FAILED,
    -> VideoPlaybackErrorKind.UnsupportedCodec
    PlaybackException.ERROR_CODE_IO_UNSPECIFIED,
    PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED,
    PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT,
    PlaybackException.ERROR_CODE_IO_INVALID_HTTP_CONTENT_TYPE,
    PlaybackException.ERROR_CODE_IO_BAD_HTTP_STATUS,
    PlaybackException.ERROR_CODE_IO_FILE_NOT_FOUND,
    PlaybackException.ERROR_CODE_IO_NO_PERMISSION,
    PlaybackException.ERROR_CODE_IO_CLEARTEXT_NOT_PERMITTED,
    PlaybackException.ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE,
    -> VideoPlaybackErrorKind.NetworkOrStream
    else -> if (hasIoCause(cause)) VideoPlaybackErrorKind.NetworkOrStream else VideoPlaybackErrorKind.Other
}

private fun hasIoCause(cause: Throwable?): Boolean {
    var curr = cause
    var depth = 0
    while (curr != null && depth < 16) {
        if (curr is IOException) return true
        curr = curr.cause
        depth++
    }
    return false
}

internal fun videoErrorMessageRes(kind: VideoPlaybackErrorKind): Int = when (kind) {
    VideoPlaybackErrorKind.UnsupportedCodec -> R.string.video_unsupported_codec
    VideoPlaybackErrorKind.NetworkOrStream, VideoPlaybackErrorKind.Other -> R.string.video_stream_interrupted
}

/**
 * 判断视频轨是否可由本机解码器播放：
 * - Media3 `isTypeSupported(type)` 默认 `allowExceedsCapabilities = false`，对 4K60 / 10-bit HEVC / HDR
 *   等标为 `FORMAT_EXCEEDS_CAPABILITIES` 但本机实际可硬解播放的视频会误返 `false`；
 * - 因此显式传 `allowExceedsCapabilities = true` 并兼容已选中的视频轨，确保仅对无可用视频解码器或
 *   解封装器丢弃视频轨的场景切入不支持引导，绝不误伤 4K / HDR 视频。
 */
internal fun isVideoTrackPlayable(tracks: Tracks): Boolean =
    tracks.isTypeSupported(C.TRACK_TYPE_VIDEO, /* allowExceedsCapabilities = */ true) ||
        tracks.isTypeSelected(C.TRACK_TYPE_VIDEO)

/**
 * 识别 Media3 未抛 [PlaybackException] 但无法渲染视频画面的静默黑屏场景（#847）：
 * 1. 视频轨存在但无本机解码器（`FORMAT_UNSUPPORTED_TYPE`）；
 * 2. Media3 `Mp4Extractor` 遇到未知 FourCC（如 Apple ProRes `apcn`/`apch`/`apcs`/`ap4h`）直接丢弃视频轨：
 *    - ProRes+PCM 仅剩音轨：`!tracks.groups.isEmpty() && !isVideoTrackPlayable(tracks)`；
 *    - 纯视频 ProRes 轨全丢：`tracks.groups.isEmpty()` 且播放器已进入 `STATE_READY` / `STATE_ENDED`。
 * 在 `STATE_IDLE` / `STATE_BUFFERING` 且 `tracks` 为空时返回 `null`，绝不在加载过渡期误报。
 */
internal fun classifyTracksChangeError(
    tracks: Tracks,
    playbackState: Int = Player.STATE_BUFFERING,
): VideoPlaybackErrorKind? {
    if (isVideoTrackPlayable(tracks)) return null
    val hasNonEmptyTracks = tracks.groups.isNotEmpty()
    val isReadyOrEnded = playbackState == Player.STATE_READY || playbackState == Player.STATE_ENDED
    return if (hasNonEmptyTracks || isReadyOrEnded) {
        VideoPlaybackErrorKind.UnsupportedCodec
    } else {
        null
    }
}

/** 在后台 IO 线程池关闭远端 Range 流，确保 Compose `onDispose` 在主线程零阻塞。 */
internal fun closeRangeReaderOffMainThread(reader: VideoRangeReader) {
    Dispatchers.IO.asExecutor().execute {
        runCatching { reader.close() }
    }
}

/** `STATE_READY` 仅清除可恢复的网络/流中断错误，绝不擦除已确认的 [VideoPlaybackErrorKind.UnsupportedCodec] 引导。 */
internal fun shouldClearPlaybackErrorOnReady(
    currentError: VideoPlaybackErrorKind?,
    tracksError: VideoPlaybackErrorKind?,
): Boolean = currentError != null &&
    currentError != VideoPlaybackErrorKind.UnsupportedCodec &&
    tracksError == null

internal data class StreamRecoveryPlan(
    val seekPositionMs: Long,
    val playWhenReady: Boolean,
)

/**
 * 切后台或切网恢复状态机：
 * 记录暂停前位置与播放意图；仅在确实经历过后台挂起、断流或网络切换时触发会话重建并 seek 回当前位置。
 */
internal data class StreamRecoveryState(
    val positionMs: Long = 0L,
    val playWhenReady: Boolean = true,
    val stoppedInBackground: Boolean = false,
    val hasNetworkDrop: Boolean = false,
    val autoRecoveryBlocked: Boolean = false,
    val activeNetworkId: String? = null,
    val recoveryGeneration: Int = 0,
) {
    fun onStop(currentPositionMs: Long, playWhenReady: Boolean): StreamRecoveryState = copy(
        positionMs = maxOf(positionMs, currentPositionMs.coerceAtLeast(0L)),
        playWhenReady = playWhenReady,
        stoppedInBackground = true,
    )

    fun onPlaybackError(
        kind: VideoPlaybackErrorKind,
        currentPositionMs: Long,
        playWhenReady: Boolean = this.playWhenReady,
    ): StreamRecoveryState {
        val savedPos = maxOf(positionMs, currentPositionMs.coerceAtLeast(0L))
        return when (kind) {
            VideoPlaybackErrorKind.UnsupportedCodec -> copy(
                positionMs = savedPos,
                playWhenReady = playWhenReady,
                hasNetworkDrop = false,
                autoRecoveryBlocked = true,
            )
            VideoPlaybackErrorKind.NetworkOrStream -> copy(
                positionMs = savedPos,
                playWhenReady = playWhenReady,
                hasNetworkDrop = true,
            )
            VideoPlaybackErrorKind.Other -> copy(
                positionMs = savedPos,
                playWhenReady = playWhenReady,
            )
        }
    }

    fun onNetworkLost(
        networkId: String,
        currentPositionMs: Long,
        playWhenReady: Boolean = this.playWhenReady,
    ): StreamRecoveryState = copy(
        positionMs = maxOf(positionMs, currentPositionMs.coerceAtLeast(0L)),
        playWhenReady = playWhenReady,
        hasNetworkDrop = true,
        activeNetworkId = if (activeNetworkId == networkId) null else activeNetworkId,
    )

    fun onResume(currentPositionMs: Long): Pair<StreamRecoveryState, StreamRecoveryPlan?> {
        if (autoRecoveryBlocked) {
            return copy(stoppedInBackground = false) to null
        }
        if (!stoppedInBackground && !hasNetworkDrop) {
            return this to null
        }
        val targetPos = maxOf(positionMs, currentPositionMs.coerceAtLeast(0L))
        val next = copy(
            positionMs = targetPos,
            stoppedInBackground = false,
            hasNetworkDrop = false,
            recoveryGeneration = recoveryGeneration + 1,
        )
        return next to StreamRecoveryPlan(seekPositionMs = targetPos, playWhenReady = playWhenReady)
    }

    fun onNetworkAvailable(
        networkId: String,
        currentPositionMs: Long,
        playWhenReady: Boolean,
    ): Pair<StreamRecoveryState, StreamRecoveryPlan?> {
        if (autoRecoveryBlocked) {
            return copy(activeNetworkId = networkId) to null
        }
        val prevId = activeNetworkId
        if (prevId == null && !hasNetworkDrop) {
            return copy(activeNetworkId = networkId) to null
        }
        if (prevId == networkId && !hasNetworkDrop) {
            return this to null
        }
        val targetPos = maxOf(positionMs, currentPositionMs.coerceAtLeast(0L))
        val effectivePlayWhenReady = if (hasNetworkDrop) this.playWhenReady else playWhenReady
        val next = copy(
            positionMs = targetPos,
            playWhenReady = effectivePlayWhenReady,
            hasNetworkDrop = false,
            activeNetworkId = networkId,
            recoveryGeneration = recoveryGeneration + 1,
        )
        return next to StreamRecoveryPlan(seekPositionMs = targetPos, playWhenReady = effectivePlayWhenReady)
    }
}

internal fun streamMediaUri(hash: String): String = "ppass-stream://$hash"

internal class NonClosingSessionRangeReader(
    private val delegate: VideoRangeReader,
) : VideoRangeReader {
    override val totalSize: Long get() = delegate.totalSize
    override fun readRange(offset: Long, length: Int): ByteArray = delegate.readRange(offset, length)
    override fun cancel() = delegate.cancel()
    override fun close() {
        // 底层 VideoRangeReader 会话归 VideoPlayer 生命周期统一管理，ExoPlayer seek 期间的 close/open 复用同一会话。
    }
}

/** 查看页可用动作：保存到相册 / 分享。 */
private enum class VideoOp { Save, Share }

@Composable
internal fun VideoScreen(
    loader: TimelineLoader,
    localMedia: LocalFirstLoader<Bitmap>,
    asset: AssetMeta,
    isMine: Boolean,
    onClose: () -> Unit,
    openStreamReader: (suspend () -> VideoRangeReader?)? = null,
    isActivePage: Boolean = true,
    chromeVisible: Boolean = true,
    onToggleChrome: () -> Unit = {},
    onEnsureChromeVisible: () -> Unit = {},
    cleanupProjection: CleanupProjection = CleanupProjection(CleanupLocalPool.EMPTY, osSupported = false),
    osTrashSupported: Boolean = false,
    removalBusy: Boolean = false,
    onRequestRemoveFromPhone: (() -> Unit)? = null,
) {
    val context = LocalContext.current
    // 翻到这一页只建状态机、取封面，不下载；点播放走 [VideoPlayback.play]，点保存/分享走 [VideoPlayback.prepareOriginal]。
    // 优先直读本机已有视频（MediaStore 或已授权 SAF 目录），未命中再走 Range 流式分片或远端下载回退。
    // 缓存命中要求长度等于 asset.bytes（避免截断残留）。
    val mediaCache = remember(context) { AppMediaCache.get(context) }
    val localLibrary = remember(context) { AppOriginalServices.localLibrary(context) }
    val localRevision by localLibrary.revisions.collectAsState()
    val playback = remember(asset.hash, isMine, openStreamReader) {
        val videoFile = mediaCache.fileFor(CacheBucket.VIDEO_SEGMENT, "video-${asset.hash.take(16)}.mp4")
        VideoPlayback(
            tag = asset.hash.take(16),
            declared = asset.bytes,
            cache = videoFile,
            freeBytes = { allocatableCacheBytes(context) },
            download = { dest, onProgress ->
                dest.parentFile?.mkdirs()
                loader.download(asset.hash, dest, asset.bytes, onProgress)
                mediaCache.onFileWritten(CacheBucket.VIDEO_SEGMENT, dest)
            },
            resolveLocalUri = { localMedia.localVideoUri(asset, isMine) },
            streamHash = asset.hash,
            openStreamReader = openStreamReader ?: { loader.openVideoRangeReader(asset.hash, asset.bytes) },
        )
    }
    val state by playback.phase.collectAsState()
    // #156：每个视频进入默认静音，允许用户在顶部操作区随时切换声音。
    var muted by remember(asset.hash) { mutableStateOf(DEFAULT_VIDEO_MUTED) }
    // 封面优先取 S1440（老服务端自动降级 S1024），未加载前先展示 256 缓存或 thumbhash 占位。
    val initialCover = remember(asset.hash, asset.thumbhash) {
        thumbCache.get("${asset.hash}/1440")
            ?: thumbCache.get("${asset.hash}/1024")
            ?: thumbCache.get("${asset.hash}/256")
            ?: decodeThumbHashBitmap(asset.thumbhash)
    }
    @Suppress("ProduceStateDoesNotAssignValue")
    val cover by produceState<Bitmap?>(initialValue = initialCover, asset.hash) {
        runCatching { loader.thumb(asset.hash, ThumbSize.S1440) }.getOrNull()?.let { value = it }
    }
    @Suppress("ProduceStateDoesNotAssignValue")
    val onLocalLibrary by produceState(
        initialValue = localLibrary.peekKnownInGallery(asset.hash),
        asset.hash,
        localRevision,
    ) {
        value = localLibrary.resolveValidLocalOriginal(asset) != null
    }
    val eligibility: CleanupAssetEligibility = remember(cleanupProjection, asset.hash) {
        cleanupProjection.eligibilityForHash(asset.hash)
    }
    val onLocalDevice = onLocalLibrary || eligibility.isEligible
    // 未点播放前可直接点保存/分享按需准备原片，完成后不自动起播。
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var notice by remember { mutableStateOf<String?>(null) }
    var menuExpanded by remember { mutableStateOf(false) }
    val actionsDisabled = busy || removalBusy

    fun runAssetAction(op: VideoOp) {
        if (busy) return
        busy = true
        notice = null
        scope.launch {
            try {
                val source = playback.prepareOriginal()
                if (source == null) {
                    notice = context.getString(
                        if (playback.lastActionNoRoom || playback.phase.value == VideoPhase.NoRoom) {
                            R.string.video_no_space
                        } else {
                            R.string.share_download_failed
                        },
                    )
                    return@launch
                }
                when (op) {
                    VideoOp.Save -> {
                        val saved = when (source) {
                            is VideoSource.LocalUri -> saveUriToGallery(context, Uri.parse(source.uri), asset)
                            is VideoSource.CachedFile -> saveToGallery(context, source.file, asset)
                        }
                        AppOriginalServices.localLibrary(context)
                            .recordSavedToGallery(asset.hash, saved.uri.toString(), asset.bytes)
                        // 存过直接提示，避免重复点击。
                        notice = context.getString(
                            if (saved.alreadyExisted) R.string.already_in_gallery
                            else R.string.saved_to_gallery,
                        )
                    }
                    VideoOp.Share -> {
                        var tmp: File? = null
                        val intent = when (source) {
                            is VideoSource.LocalUri -> shareUriIntent(
                                context, Uri.parse(source.uri), asset,
                                context.getString(R.string.share_to),
                            )
                            is VideoSource.CachedFile -> {
                                val share = shareDir(context)
                                share.listFiles()?.forEach { it.delete() }
                                val copied = File(share, "video-${asset.hash.take(16)}.mp4")
                                source.file.copyTo(copied, overwrite = true)
                                tmp = copied
                                shareIntent(
                                    context, copied, asset,
                                    context.getString(R.string.share_to),
                                )
                            }
                        }
                        try {
                            context.startActivity(intent)
                        } catch (_: android.content.ActivityNotFoundException) {
                            tmp?.delete()
                            notice = context.getString(R.string.no_app_for_file)
                        }
                    }
                }
            } catch (_: Throwable) {
                notice = context.getString(R.string.share_download_failed)
            } finally {
                busy = false
            }
        }
    }

    // 整屏底色与系统栏 appearance 由外层 TwoTabs 唯一顶层 PPScreen 控制，不再嵌套 PPScreen。
    val isVideoReady = state is VideoPhase.Ready
    val videoChrome = projectVideoViewerChrome(
        chromeVisible = chromeVisible,
        isVideoReady = isVideoReady,
    )
    LaunchedEffect(isActivePage, isVideoReady) {
        if (isActivePage && isVideoReady && !chromeVisible) {
            onEnsureChromeVisible()
        }
    }
    val primaryMenuAction = projectViewerPrimaryMenuAction(
        onLocalDevice = onLocalDevice,
        eligibility = eligibility,
        osSupported = osTrashSupported && onRequestRemoveFromPhone != null,
    )
    ViewerStageScaffold(
        chromeVisible = chromeVisible,
        topChromeVisible = videoChrome.topChromeVisible,
        bottomChromeVisible = videoChrome.bottomChromeVisible,
        stageTopPadding = videoChrome.stageTopPaddingDp.dp,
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
                            contentDescription = stringResource(R.string.back),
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
                    if (state is VideoPhase.Ready) {
                        IconButton(
                            onClick = { muted = toggleVideoMuted(muted) },
                            modifier = Modifier.testTag("video_mute_toggle"),
                        ) {
                            VolumeIcon(
                                muted = muted,
                                tint = PPColor.Paper,
                                contentDescription = stringResource(videoMuteToggleLabelRes(muted)),
                            )
                        }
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
                            enabled = videoActionsEnabled(actionsDisabled),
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
                                enabled = videoActionsEnabled(actionsDisabled),
                                onClick = {
                                    menuExpanded = false
                                    runAssetAction(VideoOp.Share)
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
                                        enabled = videoActionsEnabled(actionsDisabled),
                                        onClick = {
                                            menuExpanded = false
                                            runAssetAction(VideoOp.Save)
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
                                        enabled = videoActionsEnabled(actionsDisabled),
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
            when (val s = state) {
                is VideoPhase.Fetching -> VideoFetchingStatus(s.percent)
                // ExoPlayer 生命周期绑定在 DisposableEffect 上，退出或切换时立即 release。
                is VideoPhase.Ready -> {
                    VideoPlayer(
                        source = s.source,
                        mediaCache = mediaCache,
                        muted = muted,
                    )
                    notice?.let { msg ->
                        Box(
                            modifier = Modifier
                                .align(Alignment.TopCenter)
                                .padding(top = 8.dp, start = 24.dp, end = 24.dp)
                                .clip(RoundedCornerShape(10.dp))
                                .background(PPColor.SurfaceDark.copy(alpha = 0.82f))
                                .padding(horizontal = 10.dp, vertical = 2.dp),
                        ) {
                            ViewerNoticeText(msg)
                        }
                    }
                }
                else -> VideoCover(
                    cover = cover,
                    sizeLabel = Formatter.formatShortFileSize(context, asset.bytes.coerceAtLeast(0)),
                    notice = when (s) {
                        VideoPhase.NoRoom -> stringResource(R.string.video_no_space)
                        VideoPhase.Failed -> stringResource(R.string.video_failed)
                        else -> null
                    },
                    onPlay = {
                        onEnsureChromeVisible()
                        scope.launch { playback.play() }
                    },
                    onBackgroundTap = onToggleChrome,
                )
            }
        },
        bottomChrome = {
            if (!isVideoReady) {
                notice?.let { ViewerNoticeText(it) }
                ViewerCompactBottomInfoBar(
                    asset = asset,
                    isMine = isMine,
                    onLocalDevice = onLocalDevice,
                    releasableBytes = eligibility.releasableBytes,
                )
            }
        },
    )
}

/**
 * 媒体查看器公共画幅骨架（视频页与照片页共用）：
 * 舞台全幅铺满 100% 屏幕（0dp 水平边距），顶栏与 1 行底部轻信息条以半透明浮层叠在上下两沿，
 * 单击照片一键沉浸隐藏时平滑淡出，进入 100% 纯图无遮挡视角；
 * 活跃视频播放态可单独隐藏底栏（100% 让给原生播控条）并锁定顶栏可见、舞台顶部留出与顶栏等高的安全内边距。
 */
@Composable
internal fun ViewerStageScaffold(
    topChrome: @Composable ColumnScope.() -> Unit,
    stage: @Composable BoxScope.() -> Unit,
    bottomChrome: @Composable ColumnScope.() -> Unit,
    spec: ViewerStageLayoutSpec = VIEWER_STAGE_LAYOUT,
    chromeVisible: Boolean = true,
    topChromeVisible: Boolean = chromeVisible,
    bottomChromeVisible: Boolean = chromeVisible,
    stageTopPadding: Dp = 0.dp,
) {
    Box(Modifier.fillMaxSize().background(PPColor.SurfaceDark)) {
        Box(
            Modifier
                .fillMaxSize()
                .padding(
                    start = spec.stageHorizontalPaddingDp.dp,
                    top = stageTopPadding,
                    end = spec.stageHorizontalPaddingDp.dp,
                )
                .testTag("viewer_media_stage"),
            contentAlignment = Alignment.Center,
            content = stage,
        )
        AnimatedVisibility(
            visible = topChromeVisible,
            enter = fadeIn(),
            exit = fadeOut(),
            modifier = Modifier.align(Alignment.TopCenter),
        ) {
            Column(
                Modifier
                    .fillMaxWidth()
                    .background(PPColor.SurfaceDark.copy(alpha = 0.68f))
                    .padding(horizontal = spec.chromeHorizontalPaddingDp.dp, vertical = 6.dp)
                    .testTag("viewer_top_chrome"),
                content = topChrome,
            )
        }
        AnimatedVisibility(
            visible = bottomChromeVisible,
            enter = fadeIn(),
            exit = fadeOut(),
            modifier = Modifier.align(Alignment.BottomCenter),
        ) {
            Column(
                Modifier
                    .fillMaxWidth()
                    .background(PPColor.SurfaceDark.copy(alpha = 0.68f))
                    .padding(horizontal = spec.chromeHorizontalPaddingDp.dp, vertical = 6.dp)
                    .testTag("viewer_bottom_chrome"),
                content = bottomChrome,
            )
        }
    }
}

@Composable
internal fun VideoFetchingStatus(percent: Int) {
    Column(horizontalAlignment = Alignment.CenterHorizontally) {
        // Material3 1.3 LinearProgressIndicator 默认带 gapSize 与停靠圆点，清零呈连续直条
        LinearProgressIndicator(
            progress = { percent / 100f },
            modifier = Modifier.width(220.dp),
            color = PPColor.Paper,
            trackColor = PPColor.PaperDim.copy(alpha = 0.3f),
            gapSize = 0.dp,
            drawStopIndicator = {},
        )
        Spacer(Modifier.height(12.dp))
        Text(
            stringResource(R.string.video_loading, percent),
            color = PPColor.PaperDim,
            fontSize = 16.sp,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
        )
    }
}

/** 视频页的初始样子：封面 + 居中的播放按钮（按钮上是原片大小）。没下载前只有这些。 */
@Composable
internal fun VideoCover(
    cover: Bitmap?,
    sizeLabel: String,
    notice: String?,
    onPlay: () -> Unit,
    onBackgroundTap: () -> Unit = {},
) {
    Box(
        Modifier
            .fillMaxSize()
            .pointerInput(Unit) {
                detectTapGestures(onTap = { onBackgroundTap() })
            },
        contentAlignment = Alignment.Center,
    ) {
        if (cover != null) {
            Image(
                bitmap = cover.asImageBitmap(), contentDescription = null,
                modifier = Modifier.fillMaxSize(), contentScale = ContentScale.Fit,
            )
        }
        Column(horizontalAlignment = Alignment.CenterHorizontally) {
            ViewerAction(
                label = stringResource(R.string.video_play_size, sizeLabel),
                enabled = true,
                onClick = onPlay,
                leadingIcon = Icons.Filled.PlayArrow,
                height = PPSize.TapMin,
            )
            notice?.let {
                Text(
                    it, fontSize = 15.sp, color = PPColor.Paper,
                    textAlign = androidx.compose.ui.text.style.TextAlign.Center,
                    modifier = Modifier
                        .padding(top = 12.dp, start = 24.dp, end = 24.dp)
                        .clip(RoundedCornerShape(10.dp))
                        .background(PPColor.SurfaceDark.copy(alpha = 0.8f))
                        .padding(horizontal = 12.dp, vertical = 8.dp)
                        .semantics { liveRegion = LiveRegionMode.Polite },
                )
            }
        }
    }
}

/** 静音 / 取消静音扬声器图标（Canvas 自绘，零 material-icons-extended 体积增量）。 */
@Composable
private fun VolumeIcon(
    muted: Boolean,
    tint: Color,
    contentDescription: String,
    modifier: Modifier = Modifier,
) {
    Canvas(
        modifier
            .size(22.dp)
            .semantics { this.contentDescription = contentDescription },
    ) {
        val s = size.width / 24f
        val speaker = Path().apply {
            moveTo(3f * s, 9.2f * s)
            lineTo(7.2f * s, 9.2f * s)
            lineTo(12.4f * s, 5f * s)
            lineTo(12.4f * s, 19f * s)
            lineTo(7.2f * s, 14.8f * s)
            lineTo(3f * s, 14.8f * s)
            close()
        }
        drawPath(speaker, color = tint, style = Fill)

        val stroke = Stroke(width = 1.9f * s, cap = StrokeCap.Round, join = StrokeJoin.Round)
        if (muted) {
            drawLine(
                color = tint,
                start = Offset(15.6f * s, 9.4f * s),
                end = Offset(20.6f * s, 14.6f * s),
                strokeWidth = 1.9f * s,
                cap = StrokeCap.Round,
            )
            drawLine(
                color = tint,
                start = Offset(20.6f * s, 9.4f * s),
                end = Offset(15.6f * s, 14.6f * s),
                strokeWidth = 1.9f * s,
                cap = StrokeCap.Round,
            )
        } else {
            drawArc(
                color = tint,
                startAngle = -55f,
                sweepAngle = 110f,
                useCenter = false,
                topLeft = Offset(12.2f * s, 8.2f * s),
                size = androidx.compose.ui.geometry.Size(5.2f * s, 7.6f * s),
                style = stroke,
            )
            drawArc(
                color = tint,
                startAngle = -60f,
                sweepAngle = 120f,
                useCenter = false,
                topLeft = Offset(13.2f * s, 5.4f * s),
                size = androidx.compose.ui.geometry.Size(7.6f * s, 13.2f * s),
                style = stroke,
            )
        }
    }
}

/** Media3 播放器：支持本机 URI 直读、完整缓存与 Range 流式播放，默认静音，并在后台恢复/切网时重建流会话并 seek 回原进度。 */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
@Composable
private fun VideoPlayer(
    source: VideoSource,
    mediaCache: ThreeBucketCache,
    muted: Boolean,
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val scope = rememberCoroutineScope()
    val mediaUri = remember(source) {
        when (source) {
            is VideoSource.LocalUri -> Uri.parse(source.uri)
            is VideoSource.CachedFile -> Uri.fromFile(source.file)
            is VideoSource.Stream -> Uri.parse(streamMediaUri(source.hash))
        }
    }
    val activeReaderRef = remember(source) {
        AtomicReference((source as? VideoSource.Stream)?.initialReader)
    }
    val streamDataSourceFactory = remember(source, mediaCache) {
        if (source is VideoSource.Stream) {
            IrohRangeDataSource.Factory(
                videoHash = source.hash,
                cache = mediaCache,
                readerFactory = {
                    val reader = activeReaderRef.get() ?: throw IOException("video range stream is closed")
                    NonClosingSessionRangeReader(reader)
                },
            )
        } else {
            null
        }
    }
    val player = remember(mediaUri, streamDataSourceFactory) {
        val renderersFactory = DefaultRenderersFactory(context).setEnableDecoderFallback(true)
        val builder = ExoPlayer.Builder(context, renderersFactory)
        if (streamDataSourceFactory != null) {
            builder.setMediaSourceFactory(
                DefaultMediaSourceFactory(context).setDataSourceFactory(streamDataSourceFactory),
            )
        }
        builder.build().apply {
            volume = videoVolumeForMuteState(muted)
            setMediaItem(MediaItem.fromUri(mediaUri))
            prepare()
            playWhenReady = true
        }
    }

    var playbackError by remember(source) { mutableStateOf<VideoPlaybackErrorKind?>(null) }
    var recoveryState by remember(source) { mutableStateOf(StreamRecoveryState()) }
    var recovering by remember(source) { mutableStateOf(false) }

    LaunchedEffect(player, muted) {
        player.volume = videoVolumeForMuteState(muted)
    }

    fun launchStreamRecovery(plan: StreamRecoveryPlan) {
        val stream = source as? VideoSource.Stream ?: return
        if (recovering) return
        recovering = true
        scope.launch {
            try {
                // 先抢占取消在飞 range 读取，避免 player.stop() 等候阻塞中的加载线程。
                val oldReader = activeReaderRef.getAndSet(null)
                runCatching { oldReader?.cancel() }
                player.stop()
                withContext(Dispatchers.IO) {
                    runCatching { oldReader?.close() }
                }
                val newReader = try {
                    withContext(Dispatchers.IO) { stream.reopenReader() }
                } catch (e: CancellationException) {
                    throw e
                } catch (t: Throwable) {
                    PLog.w("PPassVideo", "stream recovery reopen failed", t)
                    null
                }
                if (newReader != null && newReader.totalSize > 0L) {
                    activeReaderRef.set(newReader)
                    playbackError = null
                    player.setMediaItem(MediaItem.fromUri(mediaUri))
                    if (plan.seekPositionMs > 0L) {
                        player.seekTo(plan.seekPositionMs)
                    }
                    player.prepare()
                    player.playWhenReady = plan.playWhenReady
                } else {
                    runCatching { newReader?.close() }
                    playbackError = VideoPlaybackErrorKind.NetworkOrStream
                }
            } finally {
                recovering = false
            }
        }
    }

    DisposableEffect(player, source) {
        val headerSegKey = (source as? VideoSource.Stream)?.let { videoSegmentKey(it.hash, 0L) }
        if (headerSegKey != null) {
            mediaCache.protect(headerSegKey)
        }
        val listener = object : Player.Listener {
            override fun onPlayerError(error: PlaybackException) {
                val kind = classifyPlaybackError(error)
                PLog.w("PPassVideo", "player error code=${error.errorCode} kind=$kind", error)
                val pos = player.currentPosition.coerceAtLeast(0L)
                recoveryState = recoveryState.onPlaybackError(kind, pos, player.playWhenReady)
                playbackError = kind
            }

            fun markUnsupportedCodec(reason: String) {
                if (playbackError == VideoPlaybackErrorKind.UnsupportedCodec) {
                    player.pause()
                    return
                }
                PLog.w("PPassVideo", reason)
                val pos = player.currentPosition.coerceAtLeast(0L)
                recoveryState = recoveryState.onPlaybackError(
                    VideoPlaybackErrorKind.UnsupportedCodec,
                    pos,
                    player.playWhenReady,
                )
                playbackError = VideoPlaybackErrorKind.UnsupportedCodec
                player.pause()
            }

            override fun onTracksChanged(tracks: Tracks) {
                val trackError = classifyTracksChangeError(tracks, player.playbackState)
                if (trackError == VideoPlaybackErrorKind.UnsupportedCodec) {
                    markUnsupportedCodec("video track unsupported or dropped by extractor; showing codec guidance")
                } else if (isVideoTrackPlayable(tracks) && playbackError == VideoPlaybackErrorKind.UnsupportedCodec) {
                    playbackError = null
                }
            }

            override fun onPlaybackStateChanged(playbackState: Int) {
                val trackError = classifyTracksChangeError(player.currentTracks, playbackState)
                if (trackError == VideoPlaybackErrorKind.UnsupportedCodec) {
                    markUnsupportedCodec("no playable video track in state=$playbackState; showing codec guidance")
                } else if (playbackState == Player.STATE_READY &&
                    shouldClearPlaybackErrorOnReady(playbackError, trackError)
                ) {
                    playbackError = null
                }
            }
        }
        player.addListener(listener)

        val lifecycleObserver = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_STOP -> {
                    val pos = player.currentPosition.coerceAtLeast(0L)
                    val shouldPlay = player.playWhenReady
                    player.pause()
                    recoveryState = recoveryState.onStop(pos, shouldPlay)
                }
                Lifecycle.Event.ON_RESUME -> {
                    if (source is VideoSource.Stream) {
                        val (nextState, plan) = recoveryState.onResume(player.currentPosition.coerceAtLeast(0L))
                        recoveryState = nextState
                        if (plan != null) {
                            launchStreamRecovery(plan)
                        }
                    }
                }
                else -> Unit
            }
        }
        lifecycleOwner.lifecycle.addObserver(lifecycleObserver)

        var cm: ConnectivityManager? = null
        var networkCallback: ConnectivityManager.NetworkCallback? = null
        if (source is VideoSource.Stream) {
            cm = runCatching { context.getSystemService(ConnectivityManager::class.java) }.getOrNull()
            if (cm != null) {
                val cb = object : ConnectivityManager.NetworkCallback() {
                    override fun onAvailable(network: Network) {
                        scope.launch(Dispatchers.Main.immediate) {
                            val (nextState, plan) = recoveryState.onNetworkAvailable(
                                networkId = network.toString(),
                                currentPositionMs = player.currentPosition.coerceAtLeast(0L),
                                playWhenReady = player.playWhenReady,
                            )
                            recoveryState = nextState
                            if (plan != null) {
                                launchStreamRecovery(plan)
                            }
                        }
                    }

                    override fun onLost(network: Network) {
                        scope.launch(Dispatchers.Main.immediate) {
                            recoveryState = recoveryState.onNetworkLost(
                                networkId = network.toString(),
                                currentPositionMs = player.currentPosition.coerceAtLeast(0L),
                                playWhenReady = player.playWhenReady,
                            )
                        }
                    }
                }
                if (runCatching { cm.registerDefaultNetworkCallback(cb) }.isSuccess) {
                    networkCallback = cb
                }
            }
        }

        onDispose {
            networkCallback?.let { cb -> runCatching { cm?.unregisterNetworkCallback(cb) } }
            lifecycleOwner.lifecycle.removeObserver(lifecycleObserver)
            player.removeListener(listener)
            val reader = activeReaderRef.getAndSet(null)
            if (reader != null) {
                runCatching { reader.cancel() }
            }
            player.release()
            if (reader != null) {
                closeRangeReaderOffMainThread(reader)
            }
            if (headerSegKey != null) {
                mediaCache.unprotect(headerSegKey)
            }
        }
    }

    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        AndroidView(
            modifier = Modifier.fillMaxSize(),
            factory = { ctx ->
                PlayerView(ctx).apply {
                    useController = true // 播放/暂停/进度条/seek/错误态
                    resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT
                    this.player = player
                }
            },
            update = {
                it.resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT
                it.player = player
            },
        )
        val errKind = playbackError
        if (errKind != null) {
            Column(
                modifier = Modifier
                    .padding(horizontal = 24.dp)
                    .clip(RoundedCornerShape(14.dp))
                    .background(PPColor.SurfaceDark.copy(alpha = 0.88f))
                    .padding(horizontal = 16.dp, vertical = 14.dp)
                    .testTag("video_playback_error_card"),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Text(
                    text = stringResource(videoErrorMessageRes(errKind)),
                    style = MaterialTheme.typography.bodyMedium,
                    color = PPColor.Paper,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                )
                if (errKind != VideoPlaybackErrorKind.UnsupportedCodec && source is VideoSource.Stream) {
                    Spacer(Modifier.height(10.dp))
                    Button(
                        onClick = {
                            val pos = maxOf(recoveryState.positionMs, player.currentPosition.coerceAtLeast(0L))
                            launchStreamRecovery(StreamRecoveryPlan(seekPositionMs = pos, playWhenReady = true))
                        },
                        enabled = !recovering,
                        shape = RoundedCornerShape(999.dp),
                        colors = ButtonDefaults.buttonColors(
                            containerColor = PPColor.Paper,
                            contentColor = PPColor.Ink,
                        ),
                    ) {
                        Text(
                            text = stringResource(R.string.try_again),
                            style = MaterialTheme.typography.labelLarge,
                        )
                    }
                }
            }
        }
    }
}