package com.hawkeyexb.ppass.backup

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapRegionDecoder
import android.graphics.ImageDecoder
import android.graphics.Matrix
import android.graphics.Rect
import android.media.ExifInterface
import android.os.Build
import android.os.ParcelFileDescriptor
import androidx.annotation.RequiresApi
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

internal enum class ExifOrientation(
    val exifTagValue: Int,
    val rotationDegrees: Int,
    val flipHorizontal: Boolean,
    val flipVertical: Boolean,
    val swapsAxes: Boolean,
) {
    NORMAL(ExifInterface.ORIENTATION_NORMAL, 0, false, false, false),
    FLIP_HORIZONTAL(ExifInterface.ORIENTATION_FLIP_HORIZONTAL, 0, true, false, false),
    ROTATE_180(ExifInterface.ORIENTATION_ROTATE_180, 180, false, false, false),
    FLIP_VERTICAL(ExifInterface.ORIENTATION_FLIP_VERTICAL, 0, false, true, false),
    TRANSPOSE(ExifInterface.ORIENTATION_TRANSPOSE, 90, true, false, true),
    ROTATE_90(ExifInterface.ORIENTATION_ROTATE_90, 90, false, false, true),
    TRANSVERSE(ExifInterface.ORIENTATION_TRANSVERSE, 270, true, false, true),
    ROTATE_270(ExifInterface.ORIENTATION_ROTATE_270, 270, false, false, true);

    companion object {
        fun fromExifTag(tag: Int): ExifOrientation =
            entries.firstOrNull { it.exifTagValue == tag } ?: NORMAL
    }
}

internal data class ImageHeaderInfo(
    val rawWidth: Int,
    val rawHeight: Int,
    val orientation: ExifOrientation = ExifOrientation.NORMAL,
    val mimeType: String? = null,
    val orientationApplied: Boolean = false,
) {
    val rotationDegrees: Int
        get() = orientation.rotationDegrees

    val displayWidth: Int
        get() = if (!orientationApplied && orientation.swapsAxes) rawHeight else rawWidth

    val displayHeight: Int
        get() = if (!orientationApplied && orientation.swapsAxes) rawWidth else rawHeight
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
    orientation: ExifOrientation,
): RawSensorRect {
    require(rawWidth > 0 && rawHeight > 0) { "raw dimensions must be positive" }
    val mapped = when (orientation) {
        ExifOrientation.NORMAL -> RawSensorRect(left = left, top = top, right = right, bottom = bottom)
        ExifOrientation.FLIP_HORIZONTAL -> RawSensorRect(
            left = rawWidth - right,
            top = top,
            right = rawWidth - left,
            bottom = bottom,
        )
        ExifOrientation.ROTATE_180 -> RawSensorRect(
            left = rawWidth - right,
            top = rawHeight - bottom,
            right = rawWidth - left,
            bottom = rawHeight - top,
        )
        ExifOrientation.FLIP_VERTICAL -> RawSensorRect(
            left = left,
            top = rawHeight - bottom,
            right = right,
            bottom = rawHeight - top,
        )
        ExifOrientation.TRANSPOSE -> RawSensorRect(
            left = top,
            top = left,
            right = bottom,
            bottom = right,
        )
        ExifOrientation.ROTATE_90 -> RawSensorRect(
            left = top,
            top = rawHeight - right,
            right = bottom,
            bottom = rawHeight - left,
        )
        ExifOrientation.TRANSVERSE -> RawSensorRect(
            left = rawWidth - bottom,
            top = rawHeight - right,
            right = rawWidth - top,
            bottom = rawHeight - left,
        )
        ExifOrientation.ROTATE_270 -> RawSensorRect(
            left = rawWidth - bottom,
            top = left,
            right = rawWidth - top,
            bottom = right,
        )
    }
    val clLeft = mapped.left.coerceIn(0, rawWidth - 1)
    val clTop = mapped.top.coerceIn(0, rawHeight - 1)
    val clRight = mapped.right.coerceIn(clLeft + 1, rawWidth)
    val clBottom = mapped.bottom.coerceIn(clTop + 1, rawHeight)
    return RawSensorRect(left = clLeft, top = clTop, right = clRight, bottom = clBottom)
}

internal data class ImageDecoderTileParams(
    val targetWidth: Int,
    val targetHeight: Int,
    val cropLeft: Int,
    val cropTop: Int,
    val cropRight: Int,
    val cropBottom: Int,
)

internal fun computeImageDecoderTileParams(
    displayWidth: Int,
    displayHeight: Int,
    plan: VisibleRegionTilePlan,
): ImageDecoderTileParams? {
    if (displayWidth <= 0 || displayHeight <= 0) return null
    val sample = plan.sampleSize.coerceAtLeast(1)
    val scaledW = (displayWidth / sample).coerceAtLeast(1)
    val scaledH = (displayHeight / sample).coerceAtLeast(1)
    val cropL = (plan.leftPx / sample).coerceIn(0, scaledW - 1)
    val cropT = (plan.topPx / sample).coerceIn(0, scaledH - 1)
    val cropR = ((plan.rightPx + sample - 1) / sample).coerceIn(cropL + 1, scaledW)
    val cropB = ((plan.bottomPx + sample - 1) / sample).coerceIn(cropT + 1, scaledH)
    return ImageDecoderTileParams(
        targetWidth = scaledW,
        targetHeight = scaledH,
        cropLeft = cropL,
        cropTop = cropT,
        cropRight = cropR,
        cropBottom = cropB,
    )
}

internal fun shouldUseImageDecoderForRegion(mimeType: String?): Boolean {
    val normalized = mimeType?.trim()?.lowercase() ?: return true
    return normalized == "image/heic" ||
        normalized == "image/heif" ||
        normalized == "image/heic-sequence" ||
        normalized == "image/heif-sequence" ||
        normalized == "image/avif"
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
            orientation = header.orientation,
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
        return transformBitmapForOrientation(decoded, header.orientation)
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

internal interface PlatformImageDecoderBackend {
    fun decodeBase(
        handle: OriginalHandle,
        viewportWidthPx: Int,
        viewportHeightPx: Int,
    ): DecodedOriginalBase?

    fun openImageDecoderRegionSession(
        handle: OriginalHandle,
        header: ImageHeaderInfo,
    ): RegionDecodeSession?
}

@RequiresApi(Build.VERSION_CODES.P)
internal class ImageDecoderRegionDecodeSession(
    private val source: ImageDecoder.Source,
    override val header: ImageHeaderInfo,
    private val rectFactory: (Int, Int, Int, Int) -> Rect = ::Rect,
) : RegionDecodeSession {
    private val lock = Any()
    @Volatile
    private var closed = false

    override fun decodeTile(plan: VisibleRegionTilePlan): Bitmap? {
        if (closed) return null
        val decoded = synchronized(lock) {
            if (closed) return null
            runCatching {
                ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
                    decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                    val infoW = info.size.width
                    val infoH = info.size.height
                    val params = computeImageDecoderTileParams(
                        displayWidth = infoW,
                        displayHeight = infoH,
                        plan = plan,
                    ) ?: return@decodeBitmap
                    decoder.setTargetSize(params.targetWidth, params.targetHeight)
                    decoder.setCrop(
                        rectFactory(
                            params.cropLeft,
                            params.cropTop,
                            params.cropRight,
                            params.cropBottom,
                        ),
                    )
                }
            }.getOrNull()
        } ?: return null
        if (closed) {
            decoded.recycle()
            return null
        }
        return decoded
    }

    override fun close() {
        synchronized(lock) {
            closed = true
        }
    }
}

@RequiresApi(Build.VERSION_CODES.P)
internal class Api28ImageDecoderBackend(
    private val localLibrary: LocalLibraryPort,
    private val rectFactory: (Int, Int, Int, Int) -> Rect = ::Rect,
) : PlatformImageDecoderBackend {
    private fun createSource(handle: OriginalHandle): ImageDecoder.Source? = runCatching {
        when (handle) {
            is OriginalHandle.CachedFile -> {
                val file = File(handle.filePath)
                if (file.isFile) ImageDecoder.createSource(file) else null
            }
            is OriginalHandle.LocalUri -> localLibrary.createImageDecoderSource(handle.uri)
        }
    }.getOrNull()

    override fun decodeBase(
        handle: OriginalHandle,
        viewportWidthPx: Int,
        viewportHeightPx: Int,
    ): DecodedOriginalBase? = runCatching {
        val source = createSource(handle) ?: return@runCatching null
        var decodedHeader: ImageHeaderInfo? = null
        val bitmap = ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            val displayW = info.size.width
            val displayH = info.size.height
            decodedHeader = ImageHeaderInfo(
                rawWidth = displayW,
                rawHeight = displayH,
                orientation = ExifOrientation.NORMAL,
                mimeType = info.mimeType,
                orientationApplied = true,
            )
            val plan = computeBaseDecodePlan(
                rawWidth = displayW,
                rawHeight = displayH,
                viewportWidthPx = viewportWidthPx,
                viewportHeightPx = viewportHeightPx,
            )
            if (plan.targetWidth > 0 && plan.targetHeight > 0) {
                decoder.setTargetSize(plan.targetWidth, plan.targetHeight)
            }
        }
        val header = decodedHeader
        if (header == null || header.displayWidth <= 0 || header.displayHeight <= 0) {
            bitmap.recycle()
            return@runCatching null
        }
        DecodedOriginalBase(bitmap = bitmap, header = header)
    }.getOrNull()

    override fun openImageDecoderRegionSession(
        handle: OriginalHandle,
        header: ImageHeaderInfo,
    ): RegionDecodeSession? = runCatching {
        val source = createSource(handle) ?: return@runCatching null
        ImageDecoderRegionDecodeSession(source = source, header = header, rectFactory = rectFactory)
    }.getOrNull()
}

/**
 * Android 原生高清原图采样 & 区域瓦片解码器（放 `backup` 包守住 M.2，0 新增三方依赖）：
 * - 不直接加载全尺寸 48MP 位图进内存；
 * - API 28+ 底图统一切到 `ImageDecoder`，HEIC 等区域瓦片支持 `ImageDecoder.setCrop`，同步保留完整 8 态 EXIF 区域映射与 API 26-27 兜底；
 * - 支持 `OriginalHandle.CachedFile` 与 `OriginalHandle.LocalUri`（via `LocalLibraryPort`）。
 */
internal class AndroidOriginalImageDecoder(
    private val localLibrary: LocalLibraryPort,
    private val platformBackend: PlatformImageDecoderBackend? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) Api28ImageDecoderBackend(localLibrary) else null,
) {
    fun readHeader(handle: OriginalHandle): ImageHeaderInfo? = runCatching {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        openStream(handle)?.use { BitmapFactory.decodeStream(it, null, bounds) }
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return@runCatching null
        val orientation = openStream(handle)?.use { readExifOrientation(it) } ?: ExifOrientation.NORMAL
        ImageHeaderInfo(
            rawWidth = bounds.outWidth,
            rawHeight = bounds.outHeight,
            orientation = orientation,
            mimeType = bounds.outMimeType,
            orientationApplied = false,
        )
    }.getOrNull()

    fun decodeScreenSizedBitmap(
        handle: OriginalHandle,
        viewportWidthPx: Int,
        viewportHeightPx: Int,
    ): DecodedOriginalBase? {
        if (platformBackend != null) {
            platformBackend.decodeBase(handle, viewportWidthPx, viewportHeightPx)?.let { return it }
        }
        return runCatching {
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
            val oriented = transformBitmapForOrientation(rawBmp, header.orientation)
            DecodedOriginalBase(bitmap = oriented, header = header)
        }.getOrNull()
    }

    fun openRegionSession(
        handle: OriginalHandle,
        knownHeader: ImageHeaderInfo? = null,
    ): RegionDecodeSession? = runCatching {
        val preferImageDecoder = platformBackend != null && shouldUseImageDecoderForRegion(knownHeader?.mimeType)
        if (preferImageDecoder) {
            val resolvedHeader = knownHeader ?: readHeader(handle) ?: return@runCatching null
            platformBackend!!.openImageDecoderRegionSession(handle, resolvedHeader)?.let { return@runCatching it }
        }
        val rawHeader = if (knownHeader != null && !knownHeader.orientationApplied) {
            knownHeader
        } else {
            readHeader(handle)
        }
        val dimensionsConsistent = rawHeader != null && (
            knownHeader == null ||
                (rawHeader.displayWidth == knownHeader.displayWidth &&
                    rawHeader.displayHeight == knownHeader.displayHeight)
            )
        if (rawHeader != null && dimensionsConsistent && !shouldUseImageDecoderForRegion(rawHeader.mimeType)) {
            openBitmapRegionDecoderSession(handle, rawHeader)?.let { return@runCatching it }
        }
        val fallbackHeader = knownHeader ?: rawHeader ?: return@runCatching null
        platformBackend?.openImageDecoderRegionSession(handle, fallbackHeader)
    }.getOrNull()

    private fun openBitmapRegionDecoderSession(
        handle: OriginalHandle,
        header: ImageHeaderInfo,
    ): RegionDecodeSession? {
        return when (handle) {
            is OriginalHandle.CachedFile -> {
                val file = File(handle.filePath)
                if (!file.isFile) null
                else newRegionDecoder(file.absolutePath)?.let { decoder ->
                    AndroidRegionDecodeSession(decoder = decoder, header = header)
                }
            }
            is OriginalHandle.LocalUri -> {
                val pfd = localLibrary.openFileDescriptor(handle.uri)
                if (pfd != null) {
                    val decoder = runCatching { newRegionDecoder(pfd) }.getOrNull()
                    if (decoder != null) {
                        return AndroidRegionDecodeSession(
                            decoder = decoder,
                            header = header,
                            ownedPfd = pfd,
                        )
                    }
                    runCatching { pfd.close() }
                }
                val decoder = localLibrary.openInputStream(handle.uri)?.use { stream ->
                    newRegionDecoder(stream)
                } ?: return null
                AndroidRegionDecodeSession(decoder = decoder, header = header)
            }
        }
    }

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

    private fun readExifOrientation(stream: InputStream): ExifOrientation = runCatching {
        val exif = ExifInterface(stream)
        val tag = exif.getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)
        ExifOrientation.fromExifTag(tag)
    }.getOrDefault(ExifOrientation.NORMAL)
}

internal fun configureOrientationMatrix(
    orientation: ExifOrientation,
    matrix: Matrix,
): Boolean {
    if (orientation == ExifOrientation.NORMAL) return false
    if (orientation.rotationDegrees != 0) {
        matrix.postRotate(orientation.rotationDegrees.toFloat())
    }
    if (orientation.flipHorizontal || orientation.flipVertical) {
        matrix.postScale(
            if (orientation.flipHorizontal) -1f else 1f,
            if (orientation.flipVertical) -1f else 1f,
        )
    }
    return true
}

internal fun transformBitmapForOrientation(
    bitmap: Bitmap,
    orientation: ExifOrientation,
): Bitmap {
    if (orientation == ExifOrientation.NORMAL) return bitmap
    val matrix = Matrix()
    if (!configureOrientationMatrix(orientation, matrix)) return bitmap
    val transformed = Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
    if (transformed !== bitmap) {
        bitmap.recycle()
    }
    return transformed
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
