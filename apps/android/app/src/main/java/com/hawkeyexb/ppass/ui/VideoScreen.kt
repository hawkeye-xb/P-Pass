// 视频查看页：初始只展封面、大小与保存/分享入口（不自动下载）；按需直读本机或流式下载后播放，退出即释放播放器。
package com.hawkeyexb.ppass.ui

import android.net.Uri
import android.graphics.Bitmap
import android.text.format.Formatter
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.runtime.collectAsState
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import com.hawkeyexb.ppass.proto.ThumbSize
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
import androidx.compose.foundation.layout.width
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.media3.common.MediaItem
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.LocalFirstLoader
import com.hawkeyexb.ppass.cache.AppMediaCache
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.proto.AssetMeta
import java.io.File
import kotlinx.coroutines.launch

/** 查看页可用动作：保存到相册 / 分享。 */
private enum class VideoOp { Save, Share }

@Composable
internal fun VideoScreen(
    loader: TimelineLoader,
    localMedia: LocalFirstLoader<Bitmap>,
    asset: AssetMeta,
    isMine: Boolean,
    onClose: () -> Unit,
) {
    val context = LocalContext.current
    // 翻到这一页只建状态机、取封面，不下载；点播放走 [VideoPlayback.play]，点保存/分享走 [VideoPlayback.prepareOriginal]。
    // 优先直读本机已有视频（MediaStore 或已授权 SAF 目录），未命中再走缓存/远端下载。
    // 缓存命中要求长度等于 asset.bytes（避免截断残留）。
    val mediaCache = remember(context) { AppMediaCache.get(context) }
    val playback = remember(asset.hash, isMine) {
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
        )
    }
    val state by playback.phase.collectAsState()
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
    // 未点播放前可直接点保存/分享按需准备原片，完成后不自动起播。
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var notice by remember { mutableStateOf<String?>(null) }

    fun runAssetAction(op: VideoOp) {
        if (busy) return
        busy = true
        notice = null
        scope.launch {
            try {
                val source = playback.prepareOriginal()
                if (source == null) {
                    notice = context.getString(
                        if (playback.phase.value == VideoPhase.NoRoom) R.string.video_no_space
                        else R.string.share_download_failed,
                    )
                    return@launch
                }
                when (op) {
                    VideoOp.Save -> {
                        val saved = when (source) {
                            is VideoSource.LocalUri -> saveUriToGallery(context, Uri.parse(source.uri), asset)
                            is VideoSource.CachedFile -> saveToGallery(context, source.file, asset)
                        }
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
    ViewerStageScaffold(
        topChrome = {
            Row(
                Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                // 关闭与分享使用 IconButton 以提供标准触控区、涟漪与无障碍语义。
                IconButton(onClick = onClose) {
                    Icon(
                        imageVector = Icons.AutoMirrored.Filled.ArrowBack,
                        contentDescription = stringResource(R.string.back),
                        tint = PPColor.Paper,
                    )
                }
                // 右上角分享，未点播放前同样可按需拉取原片。
                IconButton(
                    onClick = { runAssetAction(VideoOp.Share) },
                    enabled = videoActionsEnabled(busy),
                ) {
                    Icon(
                        imageVector = Icons.Filled.Share,
                        contentDescription = stringResource(R.string.share),
                        tint = PPColor.Paper,
                    )
                }
            }
            // 归因信息按需出现——网格不标来源，只有大图才显示。
            Text(
                attributionText(isMine, asset.takenAt),
                fontSize = 13.sp, color = PPColor.PaperDim,
                modifier = Modifier.padding(horizontal = 10.dp),
            )
            ViewerDetailMetaRow(asset = asset, isMine = isMine, onLocalDevice = isMine)
        },
        stage = {
            when (val s = state) {
                is VideoPhase.Fetching -> VideoFetchingStatus(s.percent)
                // ExoPlayer 生命周期绑定在 DisposableEffect 上，退出或切换时立即 release。
                is VideoPhase.Ready -> VideoPlayer(s.source)
                else -> VideoCover(
                    cover = cover,
                    sizeLabel = Formatter.formatShortFileSize(context, asset.bytes.coerceAtLeast(0)),
                    notice = when (s) {
                        VideoPhase.NoRoom -> stringResource(R.string.video_no_space)
                        VideoPhase.Failed -> stringResource(R.string.video_failed)
                        else -> null
                    },
                    onPlay = { scope.launch { playback.play() } },
                )
            }
        },
        bottomChrome = {
            notice?.let { ViewerNoticeText(it) }
            Row(
                Modifier.fillMaxWidth().padding(top = 10.dp),
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                ViewerAction(
                    label = stringResource(R.string.save_to_gallery),
                    enabled = videoActionsEnabled(busy),
                    onClick = { runAssetAction(VideoOp.Save) },
                    modifier = Modifier.weight(1f),
                )
                ViewerAction(
                    label = stringResource(R.string.share),
                    enabled = videoActionsEnabled(busy),
                    onClick = { runAssetAction(VideoOp.Share) },
                    modifier = Modifier.weight(1f),
                )
            }
        },
    )
}

/**
 * 媒体查看器公共画幅骨架（视频页与照片页共用）：
 * 顶栏/元信息与底部操作栏各保持 `16.dp` 水平安全边距，中间媒体舞台左右贴边（`0.dp`）撑满全宽。
 */
@Composable
internal fun ViewerStageScaffold(
    topChrome: @Composable ColumnScope.() -> Unit,
    stage: @Composable BoxScope.() -> Unit,
    bottomChrome: @Composable ColumnScope.() -> Unit,
    spec: ViewerStageLayoutSpec = VIEWER_STAGE_LAYOUT,
    stageTopGapDp: Int = 0,
) {
    Box(Modifier.fillMaxSize().background(PPColor.SurfaceDark)) {
        Column(Modifier.fillMaxSize().padding(vertical = spec.chromeVerticalPaddingDp.dp)) {
            Column(
                Modifier
                    .fillMaxWidth()
                    .padding(horizontal = spec.chromeHorizontalPaddingDp.dp)
                    .testTag("viewer_top_chrome"),
                content = topChrome,
            )
            if (stageTopGapDp > 0) {
                Spacer(Modifier.height(stageTopGapDp.dp))
            }
            // Column 里用 weight(1f) 占位，避免 fillMaxSize 把底部操作按钮顶出屏幕；舞台按 spec 贴边撑满可用宽。
            Box(
                Modifier
                    .fillMaxWidth()
                    .weight(1f)
                    .padding(horizontal = spec.stageHorizontalPaddingDp.dp)
                    .testTag("viewer_media_stage"),
                contentAlignment = Alignment.Center,
                content = stage,
            )
            Column(
                Modifier
                    .fillMaxWidth()
                    .padding(horizontal = spec.chromeHorizontalPaddingDp.dp)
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
internal fun VideoCover(cover: Bitmap?, sizeLabel: String, notice: String?, onPlay: () -> Unit) {
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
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

/** Media3 播放器：支持本机 URI 直读与缓存文件，通过 DisposableEffect 绑定组合生命周期立即释放。 */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
@Composable
private fun VideoPlayer(source: VideoSource) {
    val context = LocalContext.current
    val mediaUri = remember(source) {
        when (source) {
            is VideoSource.LocalUri -> Uri.parse(source.uri)
            is VideoSource.CachedFile -> Uri.fromFile(source.file)
        }
    }
    val player = remember(mediaUri) {
        ExoPlayer.Builder(context).build().apply {
            setMediaItem(MediaItem.fromUri(mediaUri))
            prepare()
            playWhenReady = true
        }
    }
    DisposableEffect(player) {
        onDispose { player.release() }
    }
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
}