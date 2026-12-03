// 视频页的取回与播放：翻到视频页只显示封面和播放按钮（按钮标出文件大小）以及保存/分享入口，
// 不自动发起下载。点播放优先直读本机已有原片，其次命中完整缓存，否则检查空间后下载并播；
// 未点播放前直接点保存/分享也按需准备原片来源，但不切进 Ready 自动开播。
// 下载中收到的字节超过电脑声明的大小立即中止（DaemonClient.downloadAsset 的 DeclaredSizeGuard）。
//
// 状态机放在这个与 Compose 无关的类里：翻页只会创建它、不会调 [play]，所以
// 「翻到 / 滑过视频页不下载」可以在 JVM 上直接断言（VideoPlaybackTest）。
package com.hawkeyexb.ppass.ui

import android.content.Context
import android.os.storage.StorageManager
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.transport.OriginalExceedsDeclaredSizeException
import com.hawkeyexb.ppass.transport.VideoRangeReader
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

internal sealed interface VideoSource {
    data class LocalUri(val uri: String) : VideoOriginalSource
    data class CachedFile(val file: File) : VideoOriginalSource
    data class Stream(
        val hash: String,
        val totalSize: Long,
        val initialReader: VideoRangeReader,
        val reopenReader: suspend () -> VideoRangeReader?,
    ) : VideoSource
}

/** 保存到相册 / 分享只能使用完整原片来源（本机 URI 或完整校验缓存文件），绝不走流式分片。 */
internal sealed interface VideoOriginalSource : VideoSource

internal sealed interface VideoPhase {
    /** 只有封面和播放按钮，没有发起任何下载。 */
    data object Cover : VideoPhase
    data class Fetching(val percent: Int) : VideoPhase
    data class Ready(val source: VideoSource) : VideoPhase {
        val file: File? get() = (source as? VideoSource.CachedFile)?.file
        val localUri: String? get() = (source as? VideoSource.LocalUri)?.uri
    }
    /** 手机剩余空间不够，没有开始下载。 */
    data object NoRoom : VideoPhase
    data object Failed : VideoPhase
}

internal fun videoActionsEnabled(busy: Boolean): Boolean = !busy

/**
 * 下载一段视频要占的空间：取回时临时仓库里一份、导出到缓存文件又一份（iroh-blobs 的
 * export 是复制），所以按声明大小的两倍，再留 [VIDEO_SPACE_MARGIN_BYTES] 余量给系统。
 */
internal const val VIDEO_SPACE_MARGIN_BYTES = 64L * 1024 * 1024

internal fun videoSpaceNeeded(declared: Long): Long = declared * 2 + VIDEO_SPACE_MARGIN_BYTES

internal sealed interface VideoStartCheck {
    data object Go : VideoStartCheck
    /** 电脑没给出大小：无从限定下载量，不下载。 */
    data object UnknownSize : VideoStartCheck
    data class NoRoom(val needed: Long, val free: Long) : VideoStartCheck
}

internal fun videoStartCheck(declared: Long, freeBytes: Long): VideoStartCheck = when {
    declared <= 0 -> VideoStartCheck.UnknownSize
    freeBytes < videoSpaceNeeded(declared) -> VideoStartCheck.NoRoom(videoSpaceNeeded(declared), freeBytes)
    else -> VideoStartCheck.Go
}

internal class VideoPlayback(
    private val tag: String,
    private val declared: Long,
    private val cache: File,
    private val freeBytes: () -> Long,
    /** 把原片取到 dest；进度回调 (已收字节, 声明字节)。失败时不留 dest。 */
    private val download: suspend (dest: File, onProgress: (Long, Long) -> Unit) -> Unit,
    /** 优先解析本机已验证可读的原片 URI（MediaStore 或已授权 SAF 目录）；命中则免下载直读。 */
    private val resolveLocalUri: suspend () -> String? = { null },
    private val log: (String) -> Unit = { PLog.i("PPassVideo", it) },
    /** #847: 完整内容哈希与按 Range 流式会话工厂；返回 null 表示当前回退到既有下载路径。 */
    private val streamHash: String = tag,
    private val openStreamReader: (suspend () -> VideoRangeReader?)? = null,
) {
    private val _phase = MutableStateFlow<VideoPhase>(VideoPhase.Cover)
    val phase: StateFlow<VideoPhase> = _phase.asStateFlow()
    private val fetchMutex = Mutex()
    @Volatile
    internal var lastActionNoRoom: Boolean = false
        private set

    /** 用户点了播放。已在下载或已就绪时复用结果，不重复下载。 */
    suspend fun play() {
        prepare(forPlayback = true)
    }

    /**
     * 未点播放前点「保存到相册 / 分享」按需准备原片来源（对位 iOS timeline.original）：
     * 若尚未进 [VideoPhase.Ready]，准备完成后回到 [VideoPhase.Cover]（不切 Ready 自动开播）；
     * 若已处于 [VideoPhase.Ready] 且为完整原片则直接复用，流式播放中则后台拉取完整原片而不打断播放。
     */
    suspend fun prepareOriginal(): VideoOriginalSource? =
        prepare(forPlayback = false) as? VideoOriginalSource

    private suspend fun prepare(forPlayback: Boolean): VideoSource? = fetchMutex.withLock {
        val currentPhase = _phase.value
        val existingReady = currentPhase as? VideoPhase.Ready
        if (forPlayback && existingReady != null) return existingReady.source
        if (!forPlayback && existingReady?.source is VideoOriginalSource) return existingReady.source
        val keepStreamingPhase = !forPlayback && existingReady?.source is VideoSource.Stream
        if (!forPlayback) lastActionNoRoom = false

        log("video $tag ${if (forPlayback) "play" else "action"} tapped, declared=$declared")
        val localUri = runCatching { resolveLocalUri() }.getOrNull()
        if (!localUri.isNullOrBlank()) {
            val source = VideoSource.LocalUri(localUri)
            log("video $tag local hit, ${if (forPlayback) "playing direct uri" else "using direct uri"}")
            if (!keepStreamingPhase) {
                _phase.value = if (forPlayback) VideoPhase.Ready(source) else VideoPhase.Cover
            }
            return source
        }
        if (isCompleteOriginal(cache, declared)) {
            val source = VideoSource.CachedFile(cache)
            log("video $tag cached, ${if (forPlayback) "playing" else "using cache"}")
            if (!keepStreamingPhase) {
                _phase.value = if (forPlayback) VideoPhase.Ready(source) else VideoPhase.Cover
            }
            return source
        }
        if (forPlayback && openStreamReader != null) {
            var openedReader: VideoRangeReader? = null
            try {
                openedReader = openStreamReader.invoke()
                if (openedReader != null) {
                    if (openedReader.totalSize <= 0L) {
                        log("video $tag stream rejected: totalSize=${openedReader.totalSize}")
                        runCatching { openedReader.close() }
                        _phase.value = VideoPhase.Failed
                        return null
                    }
                    val stream = VideoSource.Stream(
                        hash = streamHash,
                        totalSize = openedReader.totalSize,
                        initialReader = openedReader,
                        reopenReader = openStreamReader,
                    )
                    log("video $tag range stream ready, totalSize=${openedReader.totalSize}")
                    _phase.value = VideoPhase.Ready(stream)
                    return stream
                }
            } catch (e: CancellationException) {
                runCatching { openedReader?.close() }
                _phase.value = VideoPhase.Cover
                throw e
            } catch (e: Throwable) {
                runCatching { openedReader?.close() }
                PLog.w("PPassVideo", "video $tag stream open failed", e)
                _phase.value = VideoPhase.Failed
                return null
            }
        }
        when (val check = videoStartCheck(declared, freeBytes())) {
            VideoStartCheck.UnknownSize -> {
                log("video $tag not fetched: size unknown")
                if (!keepStreamingPhase) _phase.value = VideoPhase.Failed
                return null
            }
            is VideoStartCheck.NoRoom -> {
                log("video $tag not fetched: needs ${check.needed} bytes, ${check.free} free")
                if (!forPlayback) lastActionNoRoom = true
                if (!keepStreamingPhase) _phase.value = VideoPhase.NoRoom
                return null
            }
            VideoStartCheck.Go -> log("video $tag space ok, fetching")
        }
        if (!keepStreamingPhase) _phase.value = VideoPhase.Fetching(0)
        val started = System.currentTimeMillis()
        try {
            download(cache) { got, total ->
                if (!keepStreamingPhase && total > 0) {
                    _phase.value = VideoPhase.Fetching((got * 100 / total).toInt().coerceIn(0, 100))
                }
            }
        } catch (e: CancellationException) {
            cache.delete()
            if (!keepStreamingPhase) _phase.value = VideoPhase.Cover
            throw e
        } catch (e: OriginalExceedsDeclaredSizeException) {
            PLog.w("PPassVideo", "video $tag fetch stopped: more data than declared", e)
            cache.delete()
            if (!keepStreamingPhase) _phase.value = VideoPhase.Failed
            return null
        } catch (e: Throwable) {
            PLog.w("PPassVideo", "video $tag fetch failed", e)
            cache.delete()
            if (!keepStreamingPhase) _phase.value = VideoPhase.Failed
            return null
        }
        val source = VideoSource.CachedFile(cache)
        log("video $tag fetched in ${System.currentTimeMillis() - started}ms, ${if (forPlayback) "playing" else "ready for action"}")
        if (!keepStreamingPhase) {
            _phase.value = if (forPlayback) VideoPhase.Ready(source) else VideoPhase.Cover
        }
        return source
    }
}

/** 缓存目录所在卷还能给 App 分配多少字节（系统可清理的缓存也算在内）。 */
internal fun allocatableCacheBytes(context: Context): Long {
    val storage = context.getSystemService(StorageManager::class.java)
    return runCatching { storage.getAllocatableBytes(storage.getUuidForPath(context.cacheDir)) }
        .getOrElse { context.cacheDir.usableSpace }
}
