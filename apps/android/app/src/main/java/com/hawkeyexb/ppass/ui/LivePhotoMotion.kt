// #2265：Android 端 LIVE 动图 / 实况照片 UI 模型、状态机与 Media3 切片播放组件。
package com.hawkeyexb.ppass.ui

import android.net.Uri
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Tracks
import androidx.media3.common.VideoSize
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.LocalFirstLoader
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.transport.DEFAULT_VIDEO_SEGMENT_SIZE_BYTES
import com.hawkeyexb.ppass.transport.IrohRangeDataSource
import com.hawkeyexb.ppass.transport.RangeSliceDataSource
import com.hawkeyexb.ppass.transport.RangeSliceSpec
import com.hawkeyexb.ppass.transport.VideoRangeReader
import com.hawkeyexb.ppass.transport.videoSegmentKey
import java.io.File
import java.io.IOException
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/**
 * #2265：实况照片 / 动态照片的 UI 层切片引用模型。
 * 默认通过 [MotionClipResolver.FromProto] 直接消费 `Proto.kt` 反序列化的 `AssetMeta.motionClip`。
 */
internal data class MotionClipRef(
    val blobHash: String,
    val offset: Long,
    val length: Long,
    val kind: String,
)

/** 纯抽象解析接口：默认 [FromProto] 读取 `AssetMeta.motionClip`；[None] 供单测显式关闭动图解析。 */
internal fun interface MotionClipResolver {
    fun resolve(asset: AssetMeta): MotionClipRef?

    companion object {
        val None = MotionClipResolver { null }
        val FromProto = MotionClipResolver { asset ->
            asset.motionClip?.let { clip ->
                MotionClipRef(
                    blobHash = clip.blobHash,
                    offset = clip.offset,
                    length = clip.length,
                    kind = clip.kind,
                )
            }
        }
    }
}

internal fun normalizeMotionClipRef(raw: MotionClipRef?): MotionClipRef? {
    if (raw == null) return null
    val hash = raw.blobHash.trim()
    val kind = raw.kind.trim()
    if (hash.isEmpty() || kind.isEmpty() || raw.offset < 0L || raw.length <= 0L) return null
    if (raw.offset > Long.MAX_VALUE - raw.length) return null
    return MotionClipRef(blobHash = hash, offset = raw.offset, length = raw.length, kind = kind)
}

internal fun resolveMotionClip(
    asset: AssetMeta?,
    rawMotionClip: MotionClipRef? = null,
    resolver: MotionClipResolver = MotionClipResolver.FromProto,
): MotionClipRef? {
    if (asset == null || asset.mediaType.startsWith("video")) return null
    return normalizeMotionClipRef(rawMotionClip ?: resolver.resolve(asset))
}

internal fun shouldShowLiveBadge(asset: AssetMeta?, motionClip: MotionClipRef?): Boolean =
    resolveMotionClip(asset, rawMotionClip = motionClip) != null

internal fun motionClipSliceSpec(clip: MotionClipRef): RangeSliceSpec =
    RangeSliceSpec(offset = clip.offset, length = clip.length)

/**
 * 计算打开远端 Range 流时须传给 `VideoRangeStream::open` 的底层完整 blob 声明字节数：
 * - Android 单文件 Motion Photo（`clip.blobHash == asset.hash`）：以原文件总长 `asset.bytes` 为准
 *   （兼容 MP4 之后仍有 GainMap / padding 尾部字节的情形，避免 `DeclaredSizeMismatch`）；
 * - iPhone 配对 Live Photo（`clip.blobHash == companion_hash`）：`offset == 0`，总长即 `clip.length`。
 */
internal fun motionClipBlobDeclaredBytes(asset: AssetMeta, clip: MotionClipRef): Long {
    if (clip.offset < 0L || clip.length <= 0L || clip.offset > Long.MAX_VALUE - clip.length) {
        return 0L
    }
    val sliceEnd = clip.offset + clip.length
    return if (clip.blobHash == asset.hash && asset.bytes > 0L) {
        maxOf(asset.bytes, sliceEnd)
    } else {
        sliceEnd
    }
}

internal sealed interface LivePhotoSource {
    val slice: RangeSliceSpec

    data class LocalUri(
        val uri: String,
        override val slice: RangeSliceSpec,
        val bucketProtectPrefix: String? = null,
    ) : LivePhotoSource

    data class Stream(
        val hash: String,
        override val slice: RangeSliceSpec,
        val initialReader: VideoRangeReader,
    ) : LivePhotoSource
}

internal sealed interface LivePhotoOpenResult {
    data class Ready(val source: LivePhotoSource) : LivePhotoOpenResult
    data object Unavailable : LivePhotoOpenResult
    data object Failed : LivePhotoOpenResult
}

internal enum class LivePhotoFallbackReason {
    Unavailable,
    UnsupportedCodec,
    Failed,
}

internal fun livePhotoFallbackMessageRes(reason: LivePhotoFallbackReason): Int = when (reason) {
    LivePhotoFallbackReason.Unavailable -> R.string.live_photo_unavailable
    LivePhotoFallbackReason.UnsupportedCodec -> R.string.video_unsupported_codec
    LivePhotoFallbackReason.Failed -> R.string.live_photo_failed
}

internal sealed interface LivePhotoPhase {
    /** 静止态：展示高清静态照片。 */
    data object Still : LivePhotoPhase

    /** 正在打开动态片段数据源；舞台保持清晰静态照片，不黑屏。 */
    data object Loading : LivePhotoPhase

    /** 正在播放动态片段（#156 默认静音起播），未出首帧前仍由静图兜底遮罩，结束后立即复位 [Still]。 */
    data class Playing(
        val source: LivePhotoSource,
        val muted: Boolean = DEFAULT_VIDEO_MUTED,
        val firstFrameRendered: Boolean = false,
    ) : LivePhotoPhase
}

internal suspend fun openMotionClipSource(
    asset: AssetMeta,
    clip: MotionClipRef,
    isMine: Boolean,
    localVideoUri: suspend (AssetMeta, Boolean) -> String?,
    openRangeReader: suspend (MotionClipRef) -> VideoRangeReader?,
    localCachedOriginal: suspend (AssetMeta) -> Pair<File, String?>? = { null },
): LivePhotoOpenResult {
    val normalized = normalizeMotionClipRef(clip) ?: return LivePhotoOpenResult.Unavailable
    val slice = motionClipSliceSpec(normalized)
    if (normalized.blobHash == asset.hash) {
        val localUri = runCatching { localVideoUri(asset, isMine) }.getOrNull()
        if (!localUri.isNullOrBlank()) {
            return LivePhotoOpenResult.Ready(LivePhotoSource.LocalUri(uri = localUri, slice = slice))
        }
        val cachedHit = runCatching { localCachedOriginal(asset) }.getOrNull()
        if (cachedHit != null) {
            val (file, protectPrefix) = cachedHit
            if (file.isFile && file.length() >= slice.endExclusive) {
                return LivePhotoOpenResult.Ready(
                    LivePhotoSource.LocalUri(
                        uri = file.toURI().toString(),
                        slice = slice,
                        bucketProtectPrefix = protectPrefix,
                    ),
                )
            }
        }
    }
    val reader = try {
        openRangeReader(normalized)
    } catch (e: CancellationException) {
        throw e
    } catch (t: Throwable) {
        PLog.w("PPassLive", "open motion range reader failed for ${normalized.blobHash.take(12)}", t)
        return LivePhotoOpenResult.Failed
    } ?: return LivePhotoOpenResult.Unavailable

    if (reader.totalSize < slice.endExclusive) {
        PLog.w(
            "PPassLive",
            "motion clip range [${slice.offset}, ${slice.endExclusive}) exceeds blob size=${reader.totalSize}",
        )
        runCatching { reader.close() }
        return LivePhotoOpenResult.Unavailable
    }
    return LivePhotoOpenResult.Ready(
        LivePhotoSource.Stream(
            hash = normalized.blobHash,
            slice = slice,
            initialReader = reader,
        ),
    )
}

internal suspend fun openMotionClipSource(
    asset: AssetMeta,
    clip: MotionClipRef,
    isMine: Boolean,
    localMedia: LocalFirstLoader<*>,
    openRangeReader: suspend (MotionClipRef) -> VideoRangeReader?,
    localCachedOriginal: suspend (AssetMeta) -> Pair<File, String?>? = { null },
): LivePhotoOpenResult = openMotionClipSource(
    asset = asset,
    clip = clip,
    isMine = isMine,
    localVideoUri = { a, mine -> localMedia.localVideoUri(a, mine) },
    openRangeReader = openRangeReader,
    localCachedOriginal = localCachedOriginal,
)

/**
 * 全屏照片查看器的 LIVE 播放状态机（JVM 可测，与 Compose 解耦）：
 * - 任何播放结束、解码/网络错误、不可用或翻页失活都立即复位为 [LivePhotoPhase.Still]；
 * - [LivePhotoPhase.Playing] 始终以 `DEFAULT_VIDEO_MUTED`（`true`）静音起播。
 */
internal class LivePhotoPlaybackController(
    private val clip: MotionClipRef?,
    private val openSource: suspend (MotionClipRef) -> LivePhotoOpenResult,
) {
    private val _phase = MutableStateFlow<LivePhotoPhase>(LivePhotoPhase.Still)
    val phase: StateFlow<LivePhotoPhase> = _phase.asStateFlow()

    private val _noticeRes = MutableStateFlow<Int?>(null)
    val noticeRes: StateFlow<Int?> = _noticeRes.asStateFlow()

    private var requestGen: Int = 0
    private var loadJob: Job? = null

    fun start(scope: CoroutineScope) {
        if (clip == null || _phase.value != LivePhotoPhase.Still) return
        loadJob?.cancel()
        loadJob = scope.launch { play() }
    }

    fun toggle(scope: CoroutineScope) {
        if (clip == null) return
        if (_phase.value == LivePhotoPhase.Still) {
            start(scope)
        } else {
            stop()
        }
    }

    suspend fun play() {
        val target = normalizeMotionClipRef(clip) ?: return
        if (_phase.value != LivePhotoPhase.Still) return
        val myGen = ++requestGen
        _noticeRes.value = null
        _phase.value = LivePhotoPhase.Loading

        val result = try {
            openSource(target)
        } catch (e: CancellationException) {
            if (myGen == requestGen && _phase.value == LivePhotoPhase.Loading) {
                _phase.value = LivePhotoPhase.Still
            }
            throw e
        } catch (t: Throwable) {
            PLog.w("PPassLive", "motion clip open threw", t)
            if (myGen == requestGen) {
                _phase.value = LivePhotoPhase.Still
                _noticeRes.value = livePhotoFallbackMessageRes(LivePhotoFallbackReason.Failed)
            }
            return
        }

        if (myGen != requestGen) {
            closeIfStream(result)
            return
        }

        when (result) {
            is LivePhotoOpenResult.Ready -> {
                _phase.value = LivePhotoPhase.Playing(
                    source = result.source,
                    muted = DEFAULT_VIDEO_MUTED,
                    firstFrameRendered = false,
                )
            }
            LivePhotoOpenResult.Unavailable -> {
                _phase.value = LivePhotoPhase.Still
                _noticeRes.value = livePhotoFallbackMessageRes(LivePhotoFallbackReason.Unavailable)
            }
            LivePhotoOpenResult.Failed -> {
                _phase.value = LivePhotoPhase.Still
                _noticeRes.value = livePhotoFallbackMessageRes(LivePhotoFallbackReason.Failed)
            }
        }
    }

    fun stop() {
        requestGen++
        loadJob?.cancel()
        loadJob = null
        _phase.value = LivePhotoPhase.Still
    }

    fun onFirstFrameRendered(videoWidth: Int, videoHeight: Int) {
        if (videoWidth <= 0 || videoHeight <= 0) {
            onPlaybackError(VideoPlaybackErrorKind.UnsupportedCodec)
            return
        }
        val curr = _phase.value as? LivePhotoPhase.Playing ?: return
        if (!curr.firstFrameRendered) {
            _phase.value = curr.copy(firstFrameRendered = true)
        }
    }

    fun onPlaybackEnded() {
        requestGen++
        _phase.value = LivePhotoPhase.Still
    }

    fun onPlaybackError(kind: VideoPlaybackErrorKind) {
        requestGen++
        _phase.value = LivePhotoPhase.Still
        val reason = when (kind) {
            VideoPlaybackErrorKind.UnsupportedCodec -> LivePhotoFallbackReason.UnsupportedCodec
            VideoPlaybackErrorKind.NetworkOrStream, VideoPlaybackErrorKind.Other -> LivePhotoFallbackReason.Failed
        }
        _noticeRes.value = livePhotoFallbackMessageRes(reason)
    }

    fun onPageInactive() {
        stop()
        _noticeRes.value = null
    }

    fun dispose() {
        stop()
    }

    private fun closeIfStream(result: LivePhotoOpenResult) {
        val stream = (result as? LivePhotoOpenResult.Ready)?.source as? LivePhotoSource.Stream ?: return
        runCatching { stream.initialReader.cancel() }
        runCatching { stream.initialReader.close() }
    }
}

/** #2265 (D1)：动图短片段统一落桶 2（`PREVIEW_1440`），不占用长视频流桶 3（`VIDEO_SEGMENT`）。 */
internal val MOTION_CLIP_CACHE_BUCKET: CacheBucket = CacheBucket.PREVIEW_1440

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal fun buildLivePhotoDataSourceFactory(
    source: LivePhotoSource,
    mediaCache: ThreeBucketCache,
    localUpstreamFactory: DataSource.Factory,
    activeReaderRef: AtomicReference<VideoRangeReader?>,
): DataSource.Factory {
    val upstream = when (source) {
        is LivePhotoSource.LocalUri -> localUpstreamFactory
        is LivePhotoSource.Stream -> IrohRangeDataSource.Factory(
            videoHash = source.hash,
            cache = mediaCache,
            readerFactory = {
                val reader = activeReaderRef.get() ?: throw IOException("motion clip range stream is closed")
                NonClosingSessionRangeReader(reader)
            },
            cacheBucket = MOTION_CLIP_CACHE_BUCKET,
        )
    }
    return RangeSliceDataSource.Factory(
        upstreamFactory = upstream,
        spec = source.slice,
    )
}

internal fun livePhotoMediaUri(source: LivePhotoSource): Uri = when (source) {
    is LivePhotoSource.LocalUri -> Uri.parse(source.uri)
    is LivePhotoSource.Stream -> Uri.parse(streamMediaUri(source.hash))
}

@Composable
internal fun LivePhotoGridBadge(modifier: Modifier = Modifier) {
    Surface(
        modifier = modifier.testTag("live_photo_badge"),
        shape = RoundedCornerShape(6.dp),
        color = Color.Black.copy(alpha = 0.55f),
        contentColor = Color.White,
    ) {
        Text(
            text = stringResource(R.string.live_photo_badge),
            style = MaterialTheme.typography.labelSmall,
            color = Color.White,
            modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
        )
    }
}

@Composable
internal fun LivePhotoViewerToggle(
    phase: LivePhotoPhase,
    onToggle: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val active = phase != LivePhotoPhase.Still
    val isPlaying = phase is LivePhotoPhase.Playing
    val isLoading = phase is LivePhotoPhase.Loading
    val pulseScale by animateFloatAsState(
        targetValue = if (isPlaying) 1.05f else 1f,
        label = "live_badge_scale",
    )
    val actionLabel = stringResource(if (active) R.string.live_photo_stop else R.string.live_photo_play)
    val stateLabel = stringResource(if (active) R.string.live_photo_stop else R.string.live_photo_play)
    val contentTint = if (active) PPColor.Ink else PPColor.Paper
    Surface(
        onClick = onToggle,
        modifier = modifier
            .minimumInteractiveComponentSize()
            .scale(pulseScale)
            .testTag("photo_viewer_live_toggle")
            .semantics {
                role = Role.Button
                contentDescription = actionLabel
                stateDescription = stateLabel
            },
        shape = RoundedCornerShape(999.dp),
        color = if (active) PPColor.Paper else PPColor.Paper.copy(alpha = 0.16f),
        contentColor = contentTint,
        border = BorderStroke(1.dp, PPColor.Paper.copy(alpha = if (active) 0.9f else 0.28f)),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 9.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            if (isLoading) {
                CircularProgressIndicator(
                    modifier = Modifier.size(11.dp),
                    strokeWidth = 1.5.dp,
                    color = contentTint,
                )
            } else {
                Canvas(modifier = Modifier.size(12.dp)) {
                    val outerRadius = size.minDimension * 0.44f
                    drawCircle(
                        color = contentTint,
                        radius = outerRadius,
                        style = Stroke(
                            width = 1.2.dp.toPx(),
                            pathEffect = PathEffect.dashPathEffect(floatArrayOf(4f, 3f), 0f),
                        ),
                    )
                    drawCircle(
                        color = contentTint,
                        radius = size.minDimension * 0.22f,
                        style = Stroke(width = 1.1.dp.toPx()),
                    )
                }
            }
            Text(
                text = stringResource(R.string.live_photo_badge),
                style = MaterialTheme.typography.labelSmall,
                fontWeight = FontWeight.SemiBold,
                color = contentTint,
            )
        }
    }
}

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
@Composable
internal fun LivePhotoPlayer(
    source: LivePhotoSource,
    muted: Boolean,
    mediaCache: ThreeBucketCache,
    firstFrameRendered: Boolean,
    onFirstFrameRendered: (width: Int, height: Int) -> Unit,
    onEnded: () -> Unit,
    onError: (VideoPlaybackErrorKind) -> Unit,
    onStopTap: () -> Unit = {},
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val mediaUri = remember(source) { livePhotoMediaUri(source) }
    val activeReaderRef = remember(source) {
        AtomicReference((source as? LivePhotoSource.Stream)?.initialReader)
    }
    val dataSourceFactory = remember(source, mediaCache) {
        buildLivePhotoDataSourceFactory(
            source = source,
            mediaCache = mediaCache,
            localUpstreamFactory = DefaultDataSource.Factory(context),
            activeReaderRef = activeReaderRef,
        )
    }
    val player = remember(mediaUri, dataSourceFactory) {
        val renderersFactory = DefaultRenderersFactory(context).setEnableDecoderFallback(true)
        ExoPlayer.Builder(context, renderersFactory)
            .setMediaSourceFactory(
                DefaultMediaSourceFactory(context).setDataSourceFactory(dataSourceFactory),
            )
            .build()
            .apply {
                volume = videoVolumeForMuteState(muted)
                repeatMode = Player.REPEAT_MODE_OFF
                setMediaItem(MediaItem.fromUri(mediaUri))
                prepare()
                playWhenReady = true
            }
    }

    LaunchedEffect(player, muted) {
        player.volume = videoVolumeForMuteState(muted)
    }

    DisposableEffect(player, source) {
        val headerSegKey = (source as? LivePhotoSource.Stream)?.let {
            videoSegmentKey(it.hash, it.slice.offset / DEFAULT_VIDEO_SEGMENT_SIZE_BYTES)
        }
        val localProtectPrefix = (source as? LivePhotoSource.LocalUri)?.bucketProtectPrefix
        if (headerSegKey != null) {
            mediaCache.protect(headerSegKey)
        }
        if (localProtectPrefix != null) {
            mediaCache.protect(localProtectPrefix)
        }
        val listener = object : Player.Listener {
            override fun onRenderedFirstFrame() {
                val size: VideoSize = player.videoSize
                onFirstFrameRendered(size.width, size.height)
            }

            override fun onTracksChanged(tracks: Tracks) {
                if (classifyTracksChangeError(tracks) == VideoPlaybackErrorKind.UnsupportedCodec) {
                    PLog.w("PPassLive", "motion clip video track unsupported by device decoders")
                    onError(VideoPlaybackErrorKind.UnsupportedCodec)
                }
            }

            override fun onPlaybackStateChanged(playbackState: Int) {
                when (playbackState) {
                    Player.STATE_READY -> {
                        val size = player.videoSize
                        if (size.width <= 0 || size.height <= 0) {
                            onError(VideoPlaybackErrorKind.UnsupportedCodec)
                        }
                    }
                    Player.STATE_ENDED -> onEnded()
                    else -> Unit
                }
            }

            override fun onPlayerError(error: PlaybackException) {
                val kind = classifyPlaybackError(error)
                PLog.w("PPassLive", "motion clip error code=${error.errorCode} kind=$kind", error)
                onError(kind)
            }
        }
        player.addListener(listener)

        val lifecycleObserver = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP) {
                onEnded()
            }
        }
        lifecycleOwner.lifecycle.addObserver(lifecycleObserver)

        onDispose {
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
            if (localProtectPrefix != null) {
                mediaCache.unprotect(localProtectPrefix)
            }
        }
    }

    AndroidView(
        modifier = Modifier
            .fillMaxSize()
            .graphicsLayer { alpha = if (firstFrameRendered) 1f else 0f }
            .testTag("photo_viewer_motion_player"),
        factory = { ctx ->
            PlayerView(ctx).apply {
                useController = false
                resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT
                setShutterBackgroundColor(android.graphics.Color.TRANSPARENT)
                setOnClickListener { onStopTap() }
                this.player = player
            }
        },
        update = {
            it.useController = false
            it.resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT
            it.setOnClickListener { onStopTap() }
            it.player = player
        },
    )
}
