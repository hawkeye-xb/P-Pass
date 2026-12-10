package com.hawkeyexb.ppass.backup

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapRegionDecoder
import android.graphics.Matrix
import android.graphics.Rect
import android.media.ExifInterface
import android.os.Build
import android.os.ParcelFileDescriptor
import com.hawkeyexb.ppass.ui.OriginalHandle
import java.io.Closeable
import java.io.File
import java.io.InputStream
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.coroutineContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

internal const val ORIGINAL_BASE_MAX_EDGE_PX: Int = 2048
internal const val MAX_DECODED_BITMAP_BYTES: Long = 16L * 1024L * 1024L
internal const val REGION_ZOOM_THRESHOLD: Float = 1.05f
internal const val DEFAULT_REGION_OVERSCAN_FRACTION: Float = 0.08f

internal data class BaseDecodePlan(
    val sampleSize: Int,
    val targetWidth: Int,
    val targetHeight: Int,
)

internal data class VisibleRegionTilePlan(
    val leftPx: Int,
    val topPx: Int,
    val rightPx: Int,
    val bottomPx: Int,
    val sampleSize: Int,
)

internal data class RawSensorRect(
    val left: Int,
    val top: Int,
    val right: Int,
    val bottom: Int,
)

internal data class ImageHeaderInfo(
    val rawWidth: Int,
    val rawHeight: Int,
    val rotationDegrees: Int,
) {
    val displayWidth: Int
        get() = if (rotationDegrees == 90 || rotationDegrees == 270) rawHeight else rawWidth

    val displayHeight: Int
        get() = if (rotationDegrees == 90 || rotationDegrees == 270) rawWidth else rawHeight
}

internal data class DecodedOriginalBase(
    val bitmap: Bitmap,
    val header: ImageHeaderInfo,
)

/**
 * 计算未放大态或底图态的安全 2 的幂次下采样计划：
 * 长边不超过 `minOf(maxEdgePx, max(viewportW, viewportH, 1024))` 且解码像素字节数不超过 16 MiB。
 */
internal fun computeBaseDecodePlan(
    rawWidth: Int,
    rawHeight: Int,
    viewportWidthPx: Int,
    viewportHeightPx: Int,
    maxEdgePx: Int = ORIGINAL_BASE_MAX_EDGE_PX,
    maxBitmapBytes: Long = MAX_DECODED_BITMAP_BYTES,
): BaseDecodePlan {
    if (rawWidth <= 0 || rawHeight <= 0) {
        return BaseDecodePlan(sampleSize = 1, targetWidth = 0, targetHeight = 0)
    }
    val edgeLimit = maxEdgePx.coerceAtMost(maxOf(viewportWidthPx, viewportHeightPx, 1024)).coerceAtLeast(256)
    var sample = 1
    while (true) {
        val w = (rawWidth / sample).coerceAtLeast(1)
        val h = (rawHeight / sample).coerceAtLeast(1)
        val decodedBytes = w.toLong() * h.toLong() * 4L
        if (maxOf(w, h) <= edgeLimit && decodedBytes <= maxBitmapBytes) {
            return BaseDecodePlan(sampleSize = sample, targetWidth = w, targetHeight = h)
        }
        if (sample >= 64) {
            return BaseDecodePlan(sampleSize = sample, targetWidth = w, targetHeight = h)
        }
        sample *= 2
    }
}

/**
 * 仅在放大（`zoom > 1.05x`）时根据 `transformedContentBounds` 计算当前可视区瓦片切片与防 OOM 采样率。
 */
internal fun computeVisibleRegionTilePlan(
    displayWidth: Int,
    displayHeight: Int,
    viewportWidthPx: Int,
    viewportHeightPx: Int,
    boundsLeft: Float,
    boundsTop: Float,
    boundsRight: Float,
    boundsBottom: Float,
    overscanFraction: Float = DEFAULT_REGION_OVERSCAN_FRACTION,
    maxBitmapBytes: Long = MAX_DECODED_BITMAP_BYTES,
): VisibleRegionTilePlan? {
    if (displayWidth <= 0 || displayHeight <= 0 || viewportWidthPx <= 0 || viewportHeightPx <= 0) {
        return null
    }
    val boundsW = boundsRight - boundsLeft
    val boundsH = boundsBottom - boundsTop
    if (boundsW <= 1f || boundsH <= 1f) return null

    val rawLeftNorm = ((0f - boundsLeft) / boundsW).coerceIn(0f, 1f)
    val rawTopNorm = ((0f - boundsTop) / boundsH).coerceIn(0f, 1f)
    val rawRightNorm = ((viewportWidthPx.toFloat() - boundsLeft) / boundsW).coerceIn(0f, 1f)
    val rawBottomNorm = ((viewportHeightPx.toFloat() - boundsTop) / boundsH).coerceIn(0f, 1f)
    if (rawRightNorm <= rawLeftNorm || rawBottomNorm <= rawTopNorm) return null

    val padX = (rawRightNorm - rawLeftNorm) * overscanFraction.coerceAtLeast(0f)
    val padY = (rawBottomNorm - rawTopNorm) * overscanFraction.coerceAtLeast(0f)
    val leftNorm = (rawLeftNorm - padX).coerceIn(0f, 1f)
    val topNorm = (rawTopNorm - padY).coerceIn(0f, 1f)
    val rightNorm = (rawRightNorm + padX).coerceIn(0f, 1f)
    val bottomNorm = (rawBottomNorm + padY).coerceIn(0f, 1f)

    val leftPx = kotlin.math.floor(leftNorm * displayWidth).toInt().coerceIn(0, displayWidth - 1)
    val topPx = kotlin.math.floor(topNorm * displayHeight).toInt().coerceIn(0, displayHeight - 1)
    val rightPx = kotlin.math.ceil(rightNorm * displayWidth).toInt().coerceIn(leftPx + 1, displayWidth)
    val bottomPx = kotlin.math.ceil(bottomNorm * displayHeight).toInt().coerceIn(topPx + 1, displayHeight)

    val regionW = (rightPx - leftPx).coerceAtLeast(1)
    val regionH = (bottomPx - topPx).coerceAtLeast(1)
    var sample = 1
    while (sample < 64) {
        val sw = (regionW / sample).coerceAtLeast(1)
        val sh = (regionH / sample).coerceAtLeast(1)
        if (sw.toLong() * sh.toLong() * 4L <= maxBitmapBytes) break
        sample *= 2
    }
    return VisibleRegionTilePlan(
        leftPx = leftPx,
        topPx = topPx,
        rightPx = rightPx,
        bottomPx = bottomPx,
        sampleSize = sample,
    )
}

/**
 * 将 EXIF 旋转校正后的显示坐标系矩形精确映射回 `BitmapRegionDecoder` 所需的原始传感器坐标系矩形。
 */
internal fun mapDisplayRectToRawSensorRect(
    left: Int,
    top: Int,
    right: Int,
    bottom: Int,
    rawWidth: Int,
    rawHeight: Int,
    rotationDegrees: Int,
): RawSensorRect {
    require(rawWidth > 0 && rawHeight > 0) { "raw dimensions must be positive" }
    val normRot = ((rotationDegrees % 360) + 360) % 360
    val mapped = when (normRot) {
        90 -> RawSensorRect(
            left = top,
            top = rawHeight - right,
            right = bottom,
            bottom = rawHeight - left,
        )
        180 -> RawSensorRect(
            left = rawWidth - right,
            top = rawHeight - bottom,
            right = rawWidth - left,
            bottom = rawHeight - top,
        )
        270 -> RawSensorRect(
            left = rawWidth - bottom,
            top = left,
            right = rawWidth - top,
            bottom = right,
        )
        else -> RawSensorRect(left = left, top = top, right = right, bottom = bottom)
    }
    val clLeft = mapped.left.coerceIn(0, rawWidth - 1)
    val clTop = mapped.top.coerceIn(0, rawHeight - 1)
    val clRight = mapped.right.coerceIn(clLeft + 1, rawWidth)
    val clBottom = mapped.bottom.coerceIn(clTop + 1, rawHeight)
    return RawSensorRect(left = clLeft, top = clTop, right = clRight, bottom = clBottom)
}

/**
 * 抽象区域解码会话与多页高分辨率纹理生命周期守卫（JVM 100% 可测，守住 INV-7 防 OOM）。
 */
internal interface RegionDecodeSession : Closeable {
    val header: ImageHeaderInfo
    fun decodeTile(plan: VisibleRegionTilePlan): Bitmap?
}

internal class OriginalTextureLifecycle<B : Any, S : Closeable>(
    private val recycleBitmap: (B) -> Unit = {},
    private val closeSession: (S) -> Unit = { runCatching { it.close() } },
) {
    var active: Boolean = false
        private set
    var baseBitmap: B? = null
        private set
    var tileBitmap: B? = null
        private set
    var session: S? = null
        private set

    fun setActive(isActive: Boolean) {
        active = isActive
        if (!isActive) {
            releaseAll()
        }
    }

    fun attachBase(bitmap: B?) {
        if (!active) {
            bitmap?.let(recycleBitmap)
            return
        }
        val old = baseBitmap
        baseBitmap = bitmap
        if (old != null && old !== bitmap) recycleBitmap(old)
    }

    fun attachSession(newSession: S?) {
        if (!active) {
            newSession?.let(closeSession)
            return
        }
        val old = session
        session = newSession
        if (old != null && old !== newSession) closeSession(old)
    }

    fun attachTile(bitmap: B?) {
        if (!active) {
            bitmap?.let(recycleBitmap)
            return
        }
        val old = tileBitmap
        tileBitmap = bitmap
        if (old != null && old !== bitmap) recycleBitmap(old)
    }

    fun clearTile() {
        val old = tileBitmap
        tileBitmap = null
        old?.let(recycleBitmap)
    }

    fun releaseAll() {
        clearTile()
        val oldBase = baseBitmap
        baseBitmap = null
        oldBase?.let(recycleBitmap)
        val oldSession = session
        session = null
        oldSession?.let(closeSession)
    }
}

internal class AndroidRegionDecodeSession(
    private val decoder: BitmapRegionDecoder,
    override val header: ImageHeaderInfo,
    private val ownedPfd: ParcelFileDescriptor? = null,
) : RegionDecodeSession {
    private val lock = Any()
    @Volatile
    private var closed = false

    override fun decodeTile(plan: VisibleRegionTilePlan): Bitmap? {
        if (closed) return null
        val rawRect = mapDisplayRectToRawSensorRect(
            left = plan.leftPx,
            top = plan.topPx,
            right = plan.rightPx,
            bottom = plan.bottomPx,
            rawWidth = header.rawWidth,
            rawHeight = header.rawHeight,
            rotationDegrees = header.rotationDegrees,
        )
        val opts = BitmapFactory.Options().apply {
            inSampleSize = plan.sampleSize
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        val decoded = synchronized(lock) {
            if (closed) return null
            runCatching {
                decoder.decodeRegion(
                    Rect(rawRect.left, rawRect.top, rawRect.right, rawRect.bottom),
                    opts,
                )
            }.getOrNull()
        } ?: return null
        return rotateBitmapIfNeeded(decoded, header.rotationDegrees)
    }

    override fun close() {
        synchronized(lock) {
            if (closed) return
            closed = true
            runCatching { decoder.recycle() }
            runCatching { ownedPfd?.close() }
        }
    }
}

/**
 * Android 原生高清原图采样 & 区域瓦片解码器（放 `backup` 包守住 M.2，0 新增三方依赖）：
 * - 不直接加载全尺寸 48MP 位图进内存；
 * - 支持 `OriginalHandle.CachedFile` 与 `OriginalHandle.LocalUri`（via `LocalLibraryPort`）。
 */
internal class AndroidOriginalImageDecoder(
    private val localLibrary: LocalLibraryPort,
) {
    fun readHeader(handle: OriginalHandle): ImageHeaderInfo? = runCatching {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        openStream(handle)?.use { BitmapFactory.decodeStream(it, null, bounds) }
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return@runCatching null
        val rotation = openStream(handle)?.use { readExifRotationDegrees(it) } ?: 0
        ImageHeaderInfo(
            rawWidth = bounds.outWidth,
            rawHeight = bounds.outHeight,
            rotationDegrees = rotation,
        )
    }.getOrNull()

    fun decodeScreenSizedBitmap(
        handle: OriginalHandle,
        viewportWidthPx: Int,
        viewportHeightPx: Int,
    ): DecodedOriginalBase? = runCatching {
        val header = readHeader(handle) ?: return@runCatching null
        val plan = computeBaseDecodePlan(
            rawWidth = header.rawWidth,
            rawHeight = header.rawHeight,
            viewportWidthPx = viewportWidthPx,
            viewportHeightPx = viewportHeightPx,
        )
        val opts = BitmapFactory.Options().apply {
            inSampleSize = plan.sampleSize
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        val rawBmp = openStream(handle)?.use { BitmapFactory.decodeStream(it, null, opts) }
            ?: return@runCatching null
        val oriented = rotateBitmapIfNeeded(rawBmp, header.rotationDegrees)
        DecodedOriginalBase(bitmap = oriented, header = header)
    }.getOrNull()

    fun openRegionSession(
        handle: OriginalHandle,
        knownHeader: ImageHeaderInfo? = null,
    ): RegionDecodeSession? = runCatching {
        val header = knownHeader ?: readHeader(handle) ?: return@runCatching null
        when (handle) {
            is OriginalHandle.CachedFile -> {
                val file = File(handle.filePath)
                if (!file.isFile) return@runCatching null
                val decoder = newRegionDecoder(file.absolutePath) ?: return@runCatching null
                AndroidRegionDecodeSession(decoder = decoder, header = header)
            }
            is OriginalHandle.LocalUri -> {
                val pfd = localLibrary.openFileDescriptor(handle.uri)
                if (pfd != null) {
                    val decoder = runCatching { newRegionDecoder(pfd) }.getOrNull()
                    if (decoder != null) {
                        return@runCatching AndroidRegionDecodeSession(
                            decoder = decoder,
                            header = header,
                            ownedPfd = pfd,
                        )
                    }
                    runCatching { pfd.close() }
                }
                val decoder = localLibrary.openInputStream(handle.uri)?.use { stream ->
                    newRegionDecoder(stream)
                } ?: return@runCatching null
                AndroidRegionDecodeSession(decoder = decoder, header = header)
            }
        }
    }.getOrNull()

    private fun openStream(handle: OriginalHandle): InputStream? = when (handle) {
        is OriginalHandle.CachedFile -> runCatching { File(handle.filePath).inputStream().buffered() }.getOrNull()
        is OriginalHandle.LocalUri -> localLibrary.openInputStream(handle.uri)?.buffered()
    }

    private fun newRegionDecoder(path: String): BitmapRegionDecoder? =
        if (Build.VERSION.SDK_INT >= 31) {
            BitmapRegionDecoder.newInstance(path)
        } else {
            @Suppress("DEPRECATION")
            BitmapRegionDecoder.newInstance(path, false)
        }

    private fun newRegionDecoder(pfd: ParcelFileDescriptor): BitmapRegionDecoder? =
        if (Build.VERSION.SDK_INT >= 31) {
            BitmapRegionDecoder.newInstance(pfd)
        } else {
            @Suppress("DEPRECATION")
            BitmapRegionDecoder.newInstance(pfd.fileDescriptor, false)
        }

    private fun newRegionDecoder(stream: InputStream): BitmapRegionDecoder? =
        if (Build.VERSION.SDK_INT >= 31) {
            BitmapRegionDecoder.newInstance(stream)
        } else {
            @Suppress("DEPRECATION")
            BitmapRegionDecoder.newInstance(stream, false)
        }

    private fun readExifRotationDegrees(stream: InputStream): Int = runCatching {
        val exif = ExifInterface(stream)
        when (exif.getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)) {
            ExifInterface.ORIENTATION_ROTATE_90, ExifInterface.ORIENTATION_TRANSPOSE -> 90
            ExifInterface.ORIENTATION_ROTATE_180 -> 180
            ExifInterface.ORIENTATION_ROTATE_270, ExifInterface.ORIENTATION_TRANSVERSE -> 270
            else -> 0
        }
    }.getOrDefault(0)
}

internal fun rotateBitmapIfNeeded(bitmap: Bitmap, rotationDegrees: Int): Bitmap {
    val norm = ((rotationDegrees % 360) + 360) % 360
    if (norm == 0) return bitmap
    val matrix = Matrix().apply { postRotate(norm.toFloat()) }
    val rotated = Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
    if (rotated !== bitmap) {
        bitmap.recycle()
    }
    return rotated
}

/**
 * 取消安全的所有权交接加载器：
 * 创建方在 `withContext(ioDispatcher)` 内先把资源写入原子引用；即便在切换回调用方调度器的窗口期被取消，
 * `finally` 也会在 `NonCancellable` 下回收未交接资源，消除 Bitmap / FileDescriptor 泄漏窗口。
 */
internal suspend fun <R : Any> loadAndAttachResourceSafely(
    ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    create: suspend () -> R?,
    onAttach: (R) -> Unit,
    onDispose: (R) -> Unit,
): R? {
    val unowned = AtomicReference<R?>(null)
    try {
        withContext(ioDispatcher) {
            val resource = create()
            if (resource != null) {
                unowned.set(resource)
            }
        }
        coroutineContext.ensureActive()
        val resource = unowned.getAndSet(null) ?: return null
        onAttach(resource)
        return resource
    } finally {
        val orphan = unowned.getAndSet(null)
        if (orphan != null) {
            withContext(NonCancellable + ioDispatcher) {
                runCatching { onDispose(orphan) }
            }
        }
    }
}
