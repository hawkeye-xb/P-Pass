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
import java.io.IOException
import java.io.InputStream
import java.nio.ByteBuffer
import java.util.Base64
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.coroutineContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

internal const val ORIGINAL_BASE_MAX_EDGE_PX: Int = 2048
internal const val MAX_DECODED_BITMAP_BYTES: Long = 16L * 1024L * 1024L
internal const val MAX_IMAGE_DECODER_INTERMEDIATE_BYTES: Long = MAX_DECODED_BITMAP_BYTES
internal const val ANDROID_CRABBY_AVIF_IMIR_MIN_SDK: Int = 36
internal const val REGION_ZOOM_THRESHOLD: Float = 1.05f
internal const val DEFAULT_REGION_OVERSCAN_FRACTION: Float = 0.08f
private const val ISOBMFF_MAX_BOX_STEPS: Int = 128
private const val ISOBMFF_SMALL_BOX_CAP: Long = 1024L * 1024L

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
    val m00: Int,
    val m01: Int,
    val m10: Int,
    val m11: Int,
) {
    NORMAL(ExifInterface.ORIENTATION_NORMAL, 0, false, false, false, 1, 0, 0, 1),
    FLIP_HORIZONTAL(ExifInterface.ORIENTATION_FLIP_HORIZONTAL, 0, true, false, false, -1, 0, 0, 1),
    ROTATE_180(ExifInterface.ORIENTATION_ROTATE_180, 180, false, false, false, -1, 0, 0, -1),
    FLIP_VERTICAL(ExifInterface.ORIENTATION_FLIP_VERTICAL, 0, false, true, false, 1, 0, 0, -1),
    TRANSPOSE(ExifInterface.ORIENTATION_TRANSPOSE, 90, true, false, true, 0, 1, 1, 0),
    ROTATE_90(ExifInterface.ORIENTATION_ROTATE_90, 90, false, false, true, 0, -1, 1, 0),
    TRANSVERSE(ExifInterface.ORIENTATION_TRANSVERSE, 270, true, false, true, 0, -1, -1, 0),
    ROTATE_270(ExifInterface.ORIENTATION_ROTATE_270, 270, false, false, true, 0, 1, -1, 0);

    fun then(next: ExifOrientation): ExifOrientation {
        val n00 = next.m00 * m00 + next.m01 * m10
        val n01 = next.m00 * m01 + next.m01 * m11
        val n10 = next.m10 * m00 + next.m11 * m10
        val n11 = next.m10 * m01 + next.m11 * m11
        return fromMatrix(n00, n01, n10, n11)
    }

    fun inverse(): ExifOrientation = fromMatrix(m00, m10, m01, m11)

    fun residualTo(target: ExifOrientation): ExifOrientation = inverse().then(target)

    companion object {
        fun fromExifTag(tag: Int): ExifOrientation =
            entries.firstOrNull { it.exifTagValue == tag } ?: NORMAL

        /** ISO/IEC 23008-12 `irot` angle field (0..3 -> CCW multiples of 90 degrees). */
        fun fromIrotAngle(angle: Int): ExifOrientation = when (angle and 0x03) {
            1 -> ROTATE_270
            2 -> ROTATE_180
            3 -> ROTATE_90
            else -> NORMAL
        }

        /** ISO/IEC 23008-12:2022 `imir` axis field (0 = vertical flip / top-bottom, 1 = horizontal flip / left-right). */
        fun fromImirAxis(axis: Int): ExifOrientation = when (axis and 0x01) {
            0 -> FLIP_VERTICAL
            else -> FLIP_HORIZONTAL
        }

        private fun fromMatrix(m00: Int, m01: Int, m10: Int, m11: Int): ExifOrientation =
            entries.first { it.m00 == m00 && it.m01 == m01 && it.m10 == m10 && it.m11 == m11 }
    }
}

internal enum class IsoBmffImageBrand {
    HEIF,
    AVIF,
}

internal enum class PlatformIsoBmffDecoderCapability {
    IROT_ONLY,
    FULL_CONTAINER_TRANSFORMS,
}

internal data class HeifContainerMeta(
    val isHeifContainer: Boolean = false,
    val containerBrand: IsoBmffImageBrand? = null,
    val rawWidth: Int? = null,
    val rawHeight: Int? = null,
    val encodedWidth: Int? = null,
    val encodedHeight: Int? = null,
    val containerOrientation: ExifOrientation = ExifOrientation.NORMAL,
    val irotOrientation: ExifOrientation = ExifOrientation.NORMAL,
    val imirOrientation: ExifOrientation = ExifOrientation.NORMAL,
    val hasIrot: Boolean = false,
    val hasImir: Boolean = false,
) {
    val hasContainerOrientation: Boolean
        get() = hasIrot || hasImir

    val platformIrotThenImirOrientation: ExifOrientation
        get() = irotOrientation.then(imirOrientation)
}

internal data class OriginalImageMetadata(
    val heifMeta: HeifContainerMeta? = null,
    val exifOrientation: ExifOrientation = ExifOrientation.NORMAL,
)

internal data class OriginalOrientationPlan(
    val targetOrientation: ExifOrientation,
    val decoderAppliedOrientation: ExifOrientation,
    val residualOrientation: ExifOrientation,
)

internal fun isAvifMime(mimeType: String?): Boolean =
    mimeType?.trim()?.lowercase() == "image/avif"

private const val HEIC_IMIR_SELF_PROBE_B64: String =
    "AAAAHGZ0eXBoZWljAAAAAG1pZjFoZWljbWlhZgAAAWBtZXRhAAAAAAAAACFoZGxyAAAAAAAAAABwaWN0AAAAAAAAAAAAAAAAAAAAACJpbG9jAAAAAERAAAEAAQAAAAABhAABAAAAAAAAAC8AAAAjaWluZgAAAAAAAQAAABVpbmZlAgAAAAABAABodmMxAAAAAA5waXRtAAAAAAABAAAA4GlwcnAAAADAaXBjbwAAAHhodmNDAQNwAAAAAAAAAAAAHvAA/P34+AAADwNgAAEAGEABDAH//wNwAAADAJAAAAMAAAMAHroCQGEAAQArQgEBA3AAAAMAkAAAAwAAAwAeoCCBBZbqSSmubgIaDAgAAAMAyAAAAwAIQGIAAQAHRAHBcrAiQAAAABNjb2xybmNseAABAA0ABoAAAAAUaXNwZQAAAAAAAABAAAAAQAAAABBwaXhpAAAAAAMICAgAAAAJaW1pcgEAAAAYaXBtYQAAAAAAAAABAAEFgQIDBIUAAAA3bWRhdAAAACsoAa8FuFZmN13+472///ZbP6H+9g4ZrL/Qfn33/A/9//+gZDy+LtJb930d"

private const val AVIF_IMIR_SELF_PROBE_B64: String =
    "AAAAHGZ0eXBhdmlmAAAAAG1pZjFhdmlmbWlhZgAAAPRtZXRhAAAAAAAAACFoZGxyAAAAAAAAAABwaWN0AAAAAAAAAAAAAAAAAAAAACJpbG9jAAAAAERAAAEAAQAAAAABGAABAAAAAAAAADgAAAAjaWluZgAAAAAAAQAAABVpbmZlAgAAAAABAABhdjAxAAAAAA5waXRtAAAAAAABAAAAdGlwcnAAAABUaXBjbwAAAAxhdjFDgQAMAAAAABNjb2xybmNseAABAA0ABoAAAAAUaXNwZQAAAAAAAABAAAAAQAAAABBwaXhpAAAAAAMICAgAAAAJaW1pcgEAAAAYaXBtYQAAAAAAAAABAAEFgQIDBIUAAABAbWRhdBIACgkYFX/9ogIaDQgyKRMHt7ZpAQQQXhAAAADCEMy1mwmCp1DLyIRedYgWecKf/auSSOooupWI"

internal val HEIC_IMIR_SELF_PROBE_BYTES: ByteArray by lazy {
    Base64.getDecoder().decode(HEIC_IMIR_SELF_PROBE_B64)
}

internal val AVIF_IMIR_SELF_PROBE_BYTES: ByteArray by lazy {
    Base64.getDecoder().decode(AVIF_IMIR_SELF_PROBE_B64)
}

internal fun imirSelfProbeBytesFor(brand: IsoBmffImageBrand): ByteArray = when (brand) {
    IsoBmffImageBrand.AVIF -> AVIF_IMIR_SELF_PROBE_BYTES
    IsoBmffImageBrand.HEIF -> HEIC_IMIR_SELF_PROBE_BYTES
}

internal fun classifyImirProbePixels(
    leftArgb: Int,
    rightArgb: Int,
): PlatformIsoBmffDecoderCapability? {
    val leftR = (leftArgb ushr 16) and 0xFF
    val leftG = (leftArgb ushr 8) and 0xFF
    val leftB = leftArgb and 0xFF
    val rightR = (rightArgb ushr 16) and 0xFF
    val rightG = (rightArgb ushr 8) and 0xFF
    val rightB = rightArgb and 0xFF
    val isMirroredBlueLeftRedRight =
        leftB - leftR >= 100 && leftB - leftG >= 100 &&
            rightR - rightB >= 100 && rightR - rightG >= 100
    if (isMirroredBlueLeftRedRight) {
        return PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS
    }
    val isUnmirroredRedLeftBlueRight =
        leftR - leftB >= 100 && leftR - leftG >= 100 &&
            rightB - rightR >= 100 && rightB - rightG >= 100
    if (isUnmirroredRedLeftBlueRight) {
        return PlatformIsoBmffDecoderCapability.IROT_ONLY
    }
    return null
}

internal fun inspectImirProbeBitmap(bitmap: Bitmap): PlatformIsoBmffDecoderCapability? {
    val width = bitmap.width
    val height = bitmap.height
    if (width < 4 || height < 2) return null
    val y = height / 2
    val leftArgb = bitmap.getPixel(width / 4, y)
    val rightArgb = bitmap.getPixel((width * 3) / 4, y)
    return classifyImirProbePixels(leftArgb = leftArgb, rightArgb = rightArgb)
}

@RequiresApi(Build.VERSION_CODES.P)
internal fun probeIsoBmffImirWithImageDecoder(
    brand: IsoBmffImageBrand,
    probeBytes: ByteArray = imirSelfProbeBytesFor(brand),
): PlatformIsoBmffDecoderCapability? = runCatching {
    val source = ImageDecoder.createSource(ByteBuffer.wrap(probeBytes))
    val bitmap = ImageDecoder.decodeBitmap(source) { decoder, _, _ ->
        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
    }
    try {
        inspectImirProbeBitmap(bitmap)
    } finally {
        bitmap.recycle()
    }
}.getOrNull()

internal fun fallbackIsoBmffDecoderCapability(
    brand: IsoBmffImageBrand,
    sdkInt: Int = Build.VERSION.SDK_INT,
): PlatformIsoBmffDecoderCapability =
    if (sdkInt >= ANDROID_CRABBY_AVIF_IMIR_MIN_SDK) {
        PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS
    } else {
        PlatformIsoBmffDecoderCapability.IROT_ONLY
    }

internal class PlatformIsoBmffCapabilityCache(
    private val probeBrand: (IsoBmffImageBrand, ByteArray) -> PlatformIsoBmffDecoderCapability? = { brand, bytes ->
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            probeIsoBmffImirWithImageDecoder(brand = brand, probeBytes = bytes)
        } else {
            null
        }
    },
) {
    private val cache = ConcurrentHashMap<Pair<IsoBmffImageBrand, Int>, PlatformIsoBmffDecoderCapability>()

    fun resolve(
        brand: IsoBmffImageBrand,
        sdkInt: Int = Build.VERSION.SDK_INT,
    ): PlatformIsoBmffDecoderCapability =
        cache.computeIfAbsent(brand to sdkInt) {
            val probed = if (sdkInt >= Build.VERSION_CODES.P) {
                runCatching { probeBrand(brand, imirSelfProbeBytesFor(brand)) }.getOrNull()
            } else {
                null
            }
            probed ?: fallbackIsoBmffDecoderCapability(brand = brand, sdkInt = sdkInt)
        }

    internal fun clearForTest() {
        cache.clear()
    }
}

internal val DefaultPlatformIsoBmffCapabilityCache: PlatformIsoBmffCapabilityCache =
    PlatformIsoBmffCapabilityCache()

internal fun resolveIsoBmffDecoderCapability(
    brand: IsoBmffImageBrand,
    sdkInt: Int = Build.VERSION.SDK_INT,
    capabilityCache: PlatformIsoBmffCapabilityCache = DefaultPlatformIsoBmffCapabilityCache,
): PlatformIsoBmffDecoderCapability = capabilityCache.resolve(brand = brand, sdkInt = sdkInt)

internal fun isHeifOrAvifMime(mimeType: String?): Boolean {
    val normalized = mimeType?.trim()?.lowercase() ?: return false
    return normalized == "image/heic" ||
        normalized == "image/heif" ||
        normalized == "image/heic-sequence" ||
        normalized == "image/heif-sequence" ||
        normalized == "image/avif"
}

/**
 * Resolves the canonical target orientation (container `irot`/`imir` first, EXIF fallback only when
 * container has neither), determines whether the active platform decoder applied `imir` (via the
 * per-process runtime self-probe cache or SDK fallback), and computes the single residual transform
 * so rotation/mirroring are never doubled or dropped.
 */
internal fun resolveOriginalOrientationPlan(
    mimeType: String?,
    heifMeta: HeifContainerMeta?,
    exifOrientation: ExifOrientation,
    decoderIsImageDecoder: Boolean,
    decoderReportedWidth: Int? = null,
    decoderReportedHeight: Int? = null,
    sdkInt: Int = Build.VERSION.SDK_INT,
    isoBmffCapability: PlatformIsoBmffDecoderCapability? = null,
): OriginalOrientationPlan {
    val isHeif = (heifMeta?.isHeifContainer == true) || isHeifOrAvifMime(mimeType)
    val target = if (isHeif && heifMeta?.hasContainerOrientation == true) {
        heifMeta.containerOrientation
    } else {
        exifOrientation
    }
    if (!decoderIsImageDecoder) {
        return OriginalOrientationPlan(
            targetOrientation = target,
            decoderAppliedOrientation = ExifOrientation.NORMAL,
            residualOrientation = target,
        )
    }
    if (!isHeif) {
        return OriginalOrientationPlan(
            targetOrientation = target,
            decoderAppliedOrientation = target,
            residualOrientation = ExifOrientation.NORMAL,
        )
    }
    val rawW = heifMeta?.rawWidth
    val rawH = heifMeta?.rawHeight
    val brand = heifMeta?.containerBrand
        ?: if (isAvifMime(mimeType)) IsoBmffImageBrand.AVIF else IsoBmffImageBrand.HEIF
    val capability = isoBmffCapability
        ?: fallbackIsoBmffDecoderCapability(brand = brand, sdkInt = sdkInt)
    val applied = if (heifMeta != null && heifMeta.hasContainerOrientation) {
        val platformCandidate = when (capability) {
            PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS ->
                heifMeta.platformIrotThenImirOrientation
            PlatformIsoBmffDecoderCapability.IROT_ONLY ->
                heifMeta.irotOrientation
        }
        val unrotatedByDecoder = platformCandidate.swapsAxes &&
            rawW != null && rawH != null && rawW != rawH &&
            decoderReportedWidth == rawW && decoderReportedHeight == rawH
        if (unrotatedByDecoder) ExifOrientation.NORMAL else platformCandidate
    } else {
        val axisSwappedByDecoder = target.swapsAxes &&
            rawW != null && rawH != null && rawW != rawH &&
            decoderReportedWidth == rawH && decoderReportedHeight == rawW
        if (axisSwappedByDecoder) target else ExifOrientation.NORMAL
    }
    return OriginalOrientationPlan(
        targetOrientation = target,
        decoderAppliedOrientation = applied,
        residualOrientation = applied.residualTo(target),
    )
}

private val AVIF_BRANDS = setOf("avif", "avis")
private val HEIC_BRANDS = setOf("heic", "heix", "hevc", "hevx", "heim", "heis", "hevm", "hevs")
private val GENERIC_HEIF_BRANDS = setOf("mif1", "msf1", "miaf")

private sealed interface HeifProp {
    data class Ispe(val width: Int, val height: Int) : HeifProp
    data class Clap(val width: Int, val height: Int) : HeifProp
    data class Irot(val angle: Int) : HeifProp
    data class Imir(val axis: Int) : HeifProp
    data object Other : HeifProp
}

internal fun parseHeifContainerMeta(input: InputStream): HeifContainerMeta? {
    val firstHeader = readExactOrNull(input, 8) ?: return null
    val firstBox = parseBoxHeaderFromPrefix(firstHeader, input) ?: return null
    if (firstBox.type != "ftyp") return null
    val ftypPayloadLen = firstBox.payloadLength ?: return null
    if (ftypPayloadLen !in 4L..ISOBMFF_SMALL_BOX_CAP) return null
    val ftypPayload = readExactOrNull(input, ftypPayloadLen.toInt()) ?: return null
    val containerBrand = classifyFtypBrand(ftypPayload) ?: return null

    var metaPayload: ByteArray? = null
    for (step in 0 until ISOBMFF_MAX_BOX_STEPS) {
        val hdr = readExactOrNull(input, 8) ?: break
        val box = parseBoxHeaderFromPrefix(hdr, input) ?: break
        if (box.type == "meta") {
            val len = box.payloadLength ?: break
            if (len in 4L..ISOBMFF_SMALL_BOX_CAP) {
                metaPayload = readExactOrNull(input, len.toInt())
            }
            break
        }
        val toSkip = box.payloadLength ?: break
        if (!skipExact(input, toSkip)) break
    }

    val meta = metaPayload ?: return HeifContainerMeta(isHeifContainer = true, containerBrand = containerBrand)
    if (meta.size <= 4) return HeifContainerMeta(isHeifContainer = true, containerBrand = containerBrand)
    return parseHeifMetaBody(meta, startOffset = 4, containerBrand = containerBrand)
}

private data class ParsedBoxHeader(
    val type: String,
    val payloadLength: Long?,
)

private fun parseBoxHeaderFromPrefix(prefix8: ByteArray, input: InputStream): ParsedBoxHeader? {
    val size32 = readU32BE(prefix8, 0)
    val type = asciiFourCC(prefix8, 4)
    val payloadLength = when (size32) {
        0L -> null
        1L -> {
            val ext = readExactOrNull(input, 8) ?: return null
            val size64 = readI64BE(ext, 0)
            if (size64 < 16L) return null
            size64 - 16L
        }
        else -> {
            if (size32 < 8L) return null
            size32 - 8L
        }
    }
    return ParsedBoxHeader(type = type, payloadLength = payloadLength)
}

private fun classifyFtypBrand(payload: ByteArray): IsoBmffImageBrand? {
    if (payload.size < 4) return null
    val brands = ArrayList<String>(4)
    brands += asciiFourCC(payload, 0)
    var off = 8
    while (off + 4 <= payload.size) {
        brands += asciiFourCC(payload, off)
        off += 4
    }
    if (brands.any { it in AVIF_BRANDS }) return IsoBmffImageBrand.AVIF
    if (brands.any { it in HEIC_BRANDS || it in GENERIC_HEIF_BRANDS }) return IsoBmffImageBrand.HEIF
    return null
}

private data class SliceBox(
    val type: String,
    val payloadStart: Int,
    val payloadEnd: Int,
    val nextOffset: Int,
)

private fun sliceBox(buf: ByteArray, off: Int, limit: Int = buf.size): SliceBox? {
    if (off + 8 > limit) return null
    val size32 = readU32BE(buf, off)
    val type = asciiFourCC(buf, off + 4)
    val headerLen: Int
    val boxSize: Long
    when (size32) {
        0L -> {
            headerLen = 8
            boxSize = (limit - off).toLong()
        }
        1L -> {
            if (off + 16 > limit) return null
            headerLen = 16
            boxSize = readI64BE(buf, off + 8)
            if (boxSize < 16L) return null
        }
        else -> {
            headerLen = 8
            if (size32 < 8L) return null
            boxSize = size32
        }
    }
    val boxEnd = off.toLong() + boxSize
    if (boxEnd > limit.toLong() || boxEnd > Int.MAX_VALUE.toLong()) return null
    return SliceBox(
        type = type,
        payloadStart = off + headerLen,
        payloadEnd = boxEnd.toInt(),
        nextOffset = boxEnd.toInt(),
    )
}

private fun parseHeifMetaBody(
    buf: ByteArray,
    startOffset: Int,
    containerBrand: IsoBmffImageBrand,
): HeifContainerMeta {
    var primaryItemId: Long? = null
    var ipcoBox: SliceBox? = null
    val ipmaBoxes = mutableListOf<SliceBox>()

    var off = startOffset
    while (true) {
        val box = sliceBox(buf, off) ?: break
        when (box.type) {
            "pitm" -> {
                val pLen = box.payloadEnd - box.payloadStart
                if (pLen >= 6) {
                    val ver = buf[box.payloadStart].toInt() and 0xFF
                    primaryItemId = if (ver == 0) {
                        readU16BE(buf, box.payloadStart + 4).toLong()
                    } else if (pLen >= 8) {
                        readU32BE(buf, box.payloadStart + 4)
                    } else {
                        null
                    }
                }
            }
            "iprp" -> {
                var ioff = box.payloadStart
                while (true) {
                    val ibox = sliceBox(buf, ioff, box.payloadEnd) ?: break
                    when (ibox.type) {
                        "ipco" -> ipcoBox = ibox
                        "ipma" -> ipmaBoxes += ibox
                    }
                    ioff = ibox.nextOffset
                }
            }
        }
        off = box.nextOffset
    }

    val ipco = ipcoBox ?: return HeifContainerMeta(isHeifContainer = true, containerBrand = containerBrand)
    val props = mutableListOf<HeifProp>()
    var poff = ipco.payloadStart
    while (true) {
        val pbox = sliceBox(buf, poff, ipco.payloadEnd) ?: break
        val ps = pbox.payloadStart
        val pLen = pbox.payloadEnd - ps
        val prop = when (pbox.type) {
            "ispe" -> {
                if (pLen >= 12) {
                    val w = readU32BE(buf, ps + 4)
                    val h = readU32BE(buf, ps + 8)
                    if (w in 1L..Int.MAX_VALUE.toLong() && h in 1L..Int.MAX_VALUE.toLong()) {
                        HeifProp.Ispe(w.toInt(), h.toInt())
                    } else {
                        HeifProp.Other
                    }
                } else {
                    HeifProp.Other
                }
            }
            "clap" -> {
                if (pLen >= 16) {
                    val wn = readU32BE(buf, ps)
                    val wd = readU32BE(buf, ps + 4)
                    val hn = readU32BE(buf, ps + 8)
                    val hd = readU32BE(buf, ps + 12)
                    val w = if (wd > 0L) wn / wd else 0L
                    val h = if (hd > 0L) hn / hd else 0L
                    if (w in 1L..Int.MAX_VALUE.toLong() && h in 1L..Int.MAX_VALUE.toLong()) {
                        HeifProp.Clap(w.toInt(), h.toInt())
                    } else {
                        HeifProp.Other
                    }
                } else {
                    HeifProp.Other
                }
            }
            "irot" -> {
                if (pLen >= 1) HeifProp.Irot(buf[ps].toInt() and 0x03) else HeifProp.Other
            }
            "imir" -> {
                if (pLen >= 1) HeifProp.Imir(buf[ps].toInt() and 0x01) else HeifProp.Other
            }
            else -> HeifProp.Other
        }
        props += prop
        poff = pbox.nextOffset
    }

    var primaryIspe: Pair<Int, Int>? = null
    var primaryClap: Pair<Int, Int>? = null
    var containerOrientation = ExifOrientation.NORMAL
    var irotOrientation = ExifOrientation.NORMAL
    var imirOrientation = ExifOrientation.NORMAL
    var hasIrot = false
    var hasImir = false

    val targetItem = primaryItemId
    if (targetItem != null && ipmaBoxes.isNotEmpty()) {
        for (ipma in ipmaBoxes) {
            val indices = parseIpmaForItem(buf, ipma.payloadStart, ipma.payloadEnd, targetItem) ?: continue
            for (idx in indices) {
                val prop = props.getOrNull(idx - 1) ?: continue
                when (prop) {
                    is HeifProp.Ispe -> primaryIspe = prop.width to prop.height
                    is HeifProp.Clap -> primaryClap = prop.width to prop.height
                    is HeifProp.Irot -> {
                        hasIrot = true
                        val t = ExifOrientation.fromIrotAngle(prop.angle)
                        irotOrientation = irotOrientation.then(t)
                        containerOrientation = containerOrientation.then(t)
                    }
                    is HeifProp.Imir -> {
                        hasImir = true
                        val t = ExifOrientation.fromImirAxis(prop.axis)
                        imirOrientation = imirOrientation.then(t)
                        containerOrientation = containerOrientation.then(t)
                    }
                    HeifProp.Other -> Unit
                }
            }
            break
        }
    }

    val resolvedDims = primaryClap ?: primaryIspe ?: run {
        var best: Pair<Int, Int>? = null
        var bestArea = -1L
        for (prop in props) {
            if (prop is HeifProp.Ispe) {
                val area = prop.width.toLong() * prop.height.toLong()
                if (area > bestArea) {
                    bestArea = area
                    best = prop.width to prop.height
                }
            }
        }
        best
    }

    return HeifContainerMeta(
        isHeifContainer = true,
        containerBrand = containerBrand,
        rawWidth = resolvedDims?.first,
        rawHeight = resolvedDims?.second,
        encodedWidth = primaryIspe?.first,
        encodedHeight = primaryIspe?.second,
        containerOrientation = containerOrientation,
        irotOrientation = irotOrientation,
        imirOrientation = imirOrientation,
        hasIrot = hasIrot,
        hasImir = hasImir,
    )
}

private fun parseIpmaForItem(
    buf: ByteArray,
    start: Int,
    end: Int,
    targetItem: Long,
): List<Int>? {
    if (end - start < 8) return null
    val version = buf[start].toInt() and 0xFF
    val flags = ((buf[start + 1].toInt() and 0xFF) shl 16) or
        ((buf[start + 2].toInt() and 0xFF) shl 8) or
        (buf[start + 3].toInt() and 0xFF)
    val entryCount = readU32BE(buf, start + 4).coerceAtMost(1024L).toInt()
    var off = start + 8
    for (entryIdx in 0 until entryCount) {
        val itemId = if (version < 1) {
            if (off + 2 > end) return null
            val v = readU16BE(buf, off).toLong()
            off += 2
            v
        } else {
            if (off + 4 > end) return null
            val v = readU32BE(buf, off)
            off += 4
            v
        }
        if (off >= end) return null
        val assocCount = buf[off].toInt() and 0xFF
        off += 1
        val indices = ArrayList<Int>(assocCount)
        for (a in 0 until assocCount) {
            val idx = if ((flags and 1) != 0) {
                if (off + 2 > end) return null
                val v = readU16BE(buf, off) and 0x7FFF
                off += 2
                v
            } else {
                if (off >= end) return null
                val v = buf[off].toInt() and 0x7F
                off += 1
                v
            }
            indices += idx
        }
        if (itemId == targetItem) return indices
    }
    return null
}

private fun readExactOrNull(input: InputStream, count: Int): ByteArray? {
    if (count < 0) return null
    val out = ByteArray(count)
    var read = 0
    while (read < count) {
        val n = input.read(out, read, count - read)
        if (n < 0) return null
        read += n
    }
    return out
}

private fun skipExact(input: InputStream, count: Long): Boolean {
    var remaining = count
    while (remaining > 0L) {
        val skipped = input.skip(remaining)
        if (skipped > 0L) {
            remaining -= skipped
        } else {
            if (input.read() < 0) return false
            remaining -= 1L
        }
    }
    return true
}

private fun asciiFourCC(buf: ByteArray, offset: Int): String =
    String(
        charArrayOf(
            (buf[offset].toInt() and 0xFF).toChar(),
            (buf[offset + 1].toInt() and 0xFF).toChar(),
            (buf[offset + 2].toInt() and 0xFF).toChar(),
            (buf[offset + 3].toInt() and 0xFF).toChar(),
        ),
    )

private fun readU16BE(buf: ByteArray, offset: Int): Int =
    ((buf[offset].toInt() and 0xFF) shl 8) or (buf[offset + 1].toInt() and 0xFF)

private fun readU32BE(buf: ByteArray, offset: Int): Long =
    ((buf[offset].toLong() and 0xFFL) shl 24) or
        ((buf[offset + 1].toLong() and 0xFFL) shl 16) or
        ((buf[offset + 2].toLong() and 0xFFL) shl 8) or
        (buf[offset + 3].toLong() and 0xFFL)

private fun readI64BE(buf: ByteArray, offset: Int): Long =
    ((buf[offset].toLong() and 0xFFL) shl 56) or
        ((buf[offset + 1].toLong() and 0xFFL) shl 48) or
        ((buf[offset + 2].toLong() and 0xFFL) shl 40) or
        ((buf[offset + 3].toLong() and 0xFFL) shl 32) or
        ((buf[offset + 4].toLong() and 0xFFL) shl 24) or
        ((buf[offset + 5].toLong() and 0xFFL) shl 16) or
        ((buf[offset + 6].toLong() and 0xFFL) shl 8) or
        (buf[offset + 7].toLong() and 0xFFL)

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
internal fun exceedsRgbaByteBudget(
    width: Int,
    height: Int,
    maxBytes: Long = MAX_IMAGE_DECODER_INTERMEDIATE_BYTES,
): Boolean {
    if (width <= 0 || height <= 0 || maxBytes <= 0L) return true
    val maxPixels = maxBytes / 4L
    if (maxPixels <= 0L) return true
    return width.toLong() > maxPixels / height.toLong()
}

internal fun computeFullFrameRgbaBytes(
    width: Int,
    height: Int,
): Long {
    if (width <= 0 || height <= 0) return 0L
    val pixels = width.toLong() * height.toLong()
    return if (pixels > Long.MAX_VALUE / 4L) Long.MAX_VALUE else pixels * 4L
}

internal fun exceedsImageDecoderFullFrameBudget(
    width: Int,
    height: Int,
    maxIntermediateBytes: Long = MAX_IMAGE_DECODER_INTERMEDIATE_BYTES,
): Boolean = exceedsRgbaByteBudget(
    width = width,
    height = height,
    maxBytes = maxIntermediateBytes,
)

internal fun exceedsImageDecoderFullFrameBudgetForHeif(
    displayWidth: Int,
    displayHeight: Int,
    encodedWidth: Int?,
    encodedHeight: Int?,
    maxIntermediateBytes: Long = MAX_IMAGE_DECODER_INTERMEDIATE_BYTES,
): Boolean {
    if (encodedWidth == null || encodedHeight == null) return true
    return exceedsRgbaByteBudget(width = encodedWidth, height = encodedHeight, maxBytes = maxIntermediateBytes) ||
        exceedsRgbaByteBudget(width = displayWidth, height = displayHeight, maxBytes = maxIntermediateBytes)
}

internal fun computeAospDecodeSizeBytes(
    rawWidth: Int,
    rawHeight: Int,
    sampleSize: Int,
): Long {
    if (rawWidth <= 0 || rawHeight <= 0) return 0L
    val s = sampleSize.coerceAtLeast(1).toLong()
    val decodeW = (rawWidth.toLong() + s - 1L) / s
    val decodeH = (rawHeight.toLong() + s - 1L) / s
    val pixels = decodeW * decodeH
    return if (pixels > Long.MAX_VALUE / 4L) Long.MAX_VALUE else pixels * 4L
}

internal fun computeAospImageDecoderEffectiveSampleSize(
    rawWidth: Int,
    rawHeight: Int,
    targetWidth: Int,
    targetHeight: Int,
): Int {
    if (rawWidth <= 0 || rawHeight <= 0 || targetWidth <= 0 || targetHeight <= 0) return 1
    return minOf(rawWidth / targetWidth, rawHeight / targetHeight).coerceAtLeast(1)
}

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
        val decodeBytes = computeAospDecodeSizeBytes(rawWidth, rawHeight, sample)
        if (maxOf(w, h) <= edgeLimit && decodeBytes <= maxBitmapBytes) {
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
        if (!exceedsRgbaByteBudget(width = sw, height = sh, maxBytes = maxBitmapBytes)) break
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
    val effectiveSampleSize: Int = 1,
)

private const val MAX_IMAGE_DECODER_TILE_SAMPLE: Int = 64

internal fun computeImageDecoderTileParams(
    decoderWidth: Int,
    decoderHeight: Int,
    decoderSpaceRect: RawSensorRect,
    sampleSize: Int,
    maxIntermediateBytes: Long = MAX_IMAGE_DECODER_INTERMEDIATE_BYTES,
    encodedWidth: Int? = null,
    encodedHeight: Int? = null,
    requireEncodedBounds: Boolean = false,
): ImageDecoderTileParams? {
    if (requireEncodedBounds) {
        if (exceedsImageDecoderFullFrameBudgetForHeif(
                displayWidth = decoderWidth,
                displayHeight = decoderHeight,
                encodedWidth = encodedWidth,
                encodedHeight = encodedHeight,
                maxIntermediateBytes = maxIntermediateBytes,
            )
        ) {
            return null
        }
    } else {
        if (exceedsImageDecoderFullFrameBudget(decoderWidth, decoderHeight, maxIntermediateBytes)) {
            return null
        }
        if (encodedWidth != null &&
            encodedHeight != null &&
            exceedsImageDecoderFullFrameBudgetForHeif(
                displayWidth = decoderWidth,
                displayHeight = decoderHeight,
                encodedWidth = encodedWidth,
                encodedHeight = encodedHeight,
                maxIntermediateBytes = maxIntermediateBytes,
            )
        ) {
            return null
        }
    }
    var effectiveSample = sampleSize.coerceAtLeast(1)
    while (effectiveSample <= MAX_IMAGE_DECODER_TILE_SAMPLE &&
        computeAospDecodeSizeBytes(decoderWidth, decoderHeight, effectiveSample) > maxIntermediateBytes
    ) {
        effectiveSample++
    }
    if (effectiveSample > MAX_IMAGE_DECODER_TILE_SAMPLE ||
        computeAospDecodeSizeBytes(decoderWidth, decoderHeight, effectiveSample) > maxIntermediateBytes
    ) {
        return null
    }
    val targetW = (decoderWidth / effectiveSample).coerceAtLeast(1)
    val targetH = (decoderHeight / effectiveSample).coerceAtLeast(1)
    val aospSample = computeAospImageDecoderEffectiveSampleSize(
        rawWidth = decoderWidth,
        rawHeight = decoderHeight,
        targetWidth = targetW,
        targetHeight = targetH,
    )
    if (computeAospDecodeSizeBytes(decoderWidth, decoderHeight, aospSample) > maxIntermediateBytes) {
        return null
    }
    val scaleX = targetW.toDouble() / decoderWidth.toDouble()
    val scaleY = targetH.toDouble() / decoderHeight.toDouble()
    val cropL = kotlin.math.floor(decoderSpaceRect.left * scaleX).toInt().coerceIn(0, targetW - 1)
    val cropT = kotlin.math.floor(decoderSpaceRect.top * scaleY).toInt().coerceIn(0, targetH - 1)
    val cropR = kotlin.math.ceil(decoderSpaceRect.right * scaleX).toInt().coerceIn(cropL + 1, targetW)
    val cropB = kotlin.math.ceil(decoderSpaceRect.bottom * scaleY).toInt().coerceIn(cropT + 1, targetH)
    return ImageDecoderTileParams(
        targetWidth = targetW,
        targetHeight = targetH,
        cropLeft = cropL,
        cropTop = cropT,
        cropRight = cropR,
        cropBottom = cropB,
        effectiveSampleSize = aospSample,
    )
}

internal fun computeImageDecoderTileParams(
    displayWidth: Int,
    displayHeight: Int,
    plan: VisibleRegionTilePlan,
    maxIntermediateBytes: Long = MAX_IMAGE_DECODER_INTERMEDIATE_BYTES,
): ImageDecoderTileParams? = computeImageDecoderTileParams(
    decoderWidth = displayWidth,
    decoderHeight = displayHeight,
    decoderSpaceRect = RawSensorRect(
        left = plan.leftPx,
        top = plan.topPx,
        right = plan.rightPx,
        bottom = plan.bottomPx,
    ),
    sampleSize = plan.sampleSize,
    maxIntermediateBytes = maxIntermediateBytes,
)

internal fun shouldUseImageDecoderForRegion(mimeType: String?): Boolean =
    mimeType == null || isHeifOrAvifMime(mimeType)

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
    private val releaseDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val bitmapTransformer: (Bitmap, ExifOrientation) -> Bitmap = ::transformBitmapForOrientation,
) : RegionDecodeSession {
    private val state = AtomicInteger(0)
    private val resourcesReleased = AtomicBoolean(false)
    private val decodeLock = Any()

    private fun isClosed(): Boolean = (state.get() and CLOSE_FLAG) != 0

    private fun releaseNativeResourcesOnce() {
        if (resourcesReleased.compareAndSet(false, true)) {
            runCatching { decoder.recycle() }
            runCatching { ownedPfd?.close() }
        }
    }

    override fun decodeTile(plan: VisibleRegionTilePlan): Bitmap? {
        while (true) {
            val cur = state.get()
            if ((cur and CLOSE_FLAG) != 0) return null
            if ((cur and ACTIVE_COUNT_MASK) >= ACTIVE_COUNT_MASK) return null
            if (state.compareAndSet(cur, cur + 1)) break
        }
        var decoded: Bitmap? = null
        try {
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
            decoded = synchronized(decodeLock) {
                if (isClosed()) {
                    null
                } else {
                    runCatching {
                        decoder.decodeRegion(
                            Rect(rawRect.left, rawRect.top, rawRect.right, rawRect.bottom),
                            opts,
                        )
                    }.getOrNull()
                }
            }
        } finally {
            val after = state.decrementAndGet()
            if ((after and CLOSE_FLAG) != 0 && (after and ACTIVE_COUNT_MASK) == 0) {
                releaseNativeResourcesOnce()
            }
        }
        val rawBitmap = decoded ?: return null
        if (isClosed()) {
            rawBitmap.recycle()
            return null
        }
        val oriented = bitmapTransformer(rawBitmap, header.orientation)
        if (isClosed()) {
            oriented.recycle()
            return null
        }
        return oriented
    }

    override fun close() {
        while (true) {
            val cur = state.get()
            if ((cur and CLOSE_FLAG) != 0) return
            val next = cur or CLOSE_FLAG
            if (state.compareAndSet(cur, next)) {
                if ((cur and ACTIVE_COUNT_MASK) == 0) {
                    try {
                        releaseDispatcher.dispatch(EmptyCoroutineContext) {
                            releaseNativeResourcesOnce()
                        }
                    } catch (_: Throwable) {
                        Thread(::releaseNativeResourcesOnce, "region-decoder-close").start()
                    }
                }
                return
            }
        }
    }

    private companion object {
        const val CLOSE_FLAG: Int = 1 shl 30
        const val ACTIVE_COUNT_MASK: Int = CLOSE_FLAG - 1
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
    private val heifMeta: HeifContainerMeta? = null,
    private val exifOrientation: ExifOrientation = header.orientation,
    private val rectFactory: (Int, Int, Int, Int) -> Rect = ::Rect,
    private val bitmapTransformer: (Bitmap, ExifOrientation) -> Bitmap = ::transformBitmapForOrientation,
    private val sdkInt: Int = Build.VERSION.SDK_INT,
    private val maxIntermediateBytes: Long = MAX_IMAGE_DECODER_INTERMEDIATE_BYTES,
    private val capabilityResolver: (IsoBmffImageBrand, Int) -> PlatformIsoBmffDecoderCapability =
        DefaultPlatformIsoBmffCapabilityCache::resolve,
) : RegionDecodeSession {
    private val closed = AtomicBoolean(false)

    private class SessionClosedAbortException : RuntimeException()
    private class TileDecodeSkippedException : RuntimeException()

    override fun decodeTile(plan: VisibleRegionTilePlan): Bitmap? {
        if (closed.get()) return null
        val encodedW = heifMeta?.encodedWidth
        val encodedH = heifMeta?.encodedHeight
        val requiresIspe = (heifMeta?.isHeifContainer == true) || shouldUseImageDecoderForRegion(header.mimeType)
        if (requiresIspe) {
            if (exceedsImageDecoderFullFrameBudgetForHeif(
                    displayWidth = header.displayWidth,
                    displayHeight = header.displayHeight,
                    encodedWidth = encodedW,
                    encodedHeight = encodedH,
                    maxIntermediateBytes = maxIntermediateBytes,
                ) ||
                exceedsImageDecoderFullFrameBudgetForHeif(
                    displayWidth = header.rawWidth,
                    displayHeight = header.rawHeight,
                    encodedWidth = encodedW,
                    encodedHeight = encodedH,
                    maxIntermediateBytes = maxIntermediateBytes,
                )
            ) {
                return null
            }
        } else if (exceedsImageDecoderFullFrameBudget(header.rawWidth, header.rawHeight, maxIntermediateBytes)) {
            return null
        }
        val preResolvedCapability = if (heifMeta?.hasImir == true) {
            val brand = heifMeta.containerBrand ?: IsoBmffImageBrand.HEIF
            capabilityResolver(brand, sdkInt)
        } else {
            null
        }
        var residual = header.orientation
        val decoded = runCatching {
            ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
                if (closed.get()) throw SessionClosedAbortException()
                val orientationPlan = resolveOriginalOrientationPlan(
                    mimeType = info.mimeType,
                    heifMeta = heifMeta,
                    exifOrientation = exifOrientation,
                    decoderIsImageDecoder = true,
                    decoderReportedWidth = info.size.width,
                    decoderReportedHeight = info.size.height,
                    sdkInt = sdkInt,
                    isoBmffCapability = preResolvedCapability,
                )
                residual = orientationPlan.residualOrientation
                val decoderSpaceRect = mapDisplayRectToRawSensorRect(
                    left = plan.leftPx,
                    top = plan.topPx,
                    right = plan.rightPx,
                    bottom = plan.bottomPx,
                    rawWidth = info.size.width,
                    rawHeight = info.size.height,
                    orientation = residual,
                )
                val infoRequiresIspe = requiresIspe || shouldUseImageDecoderForRegion(info.mimeType)
                val params = computeImageDecoderTileParams(
                    decoderWidth = info.size.width,
                    decoderHeight = info.size.height,
                    decoderSpaceRect = decoderSpaceRect,
                    sampleSize = plan.sampleSize,
                    maxIntermediateBytes = maxIntermediateBytes,
                    encodedWidth = encodedW,
                    encodedHeight = encodedH,
                    requireEncodedBounds = infoRequiresIspe,
                ) ?: throw TileDecodeSkippedException()
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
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
        }.getOrNull() ?: return null
        if (closed.get()) {
            decoded.recycle()
            return null
        }
        val oriented = bitmapTransformer(decoded, residual)
        if (closed.get()) {
            oriented.recycle()
            return null
        }
        return oriented
    }

    override fun close() {
        closed.set(true)
    }
}

@RequiresApi(Build.VERSION_CODES.P)
internal class Api28ImageDecoderBackend(
    private val localLibrary: LocalLibraryPort,
    private val rectFactory: (Int, Int, Int, Int) -> Rect = ::Rect,
    private val metadataReader: (OriginalHandle) -> OriginalImageMetadata = { handle ->
        readOriginalImageMetadata(handle, localLibrary)
    },
    private val bitmapTransformer: (Bitmap, ExifOrientation) -> Bitmap = ::transformBitmapForOrientation,
    private val sdkInt: Int = Build.VERSION.SDK_INT,
    private val maxTileIntermediateBytes: Long = MAX_IMAGE_DECODER_INTERMEDIATE_BYTES,
    private val capabilityResolver: (IsoBmffImageBrand, Int) -> PlatformIsoBmffDecoderCapability =
        DefaultPlatformIsoBmffCapabilityCache::resolve,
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
        val metadata = metadataReader(handle)
        val preResolvedCapability = if (metadata.heifMeta?.hasImir == true) {
            val brand = metadata.heifMeta.containerBrand ?: IsoBmffImageBrand.HEIF
            capabilityResolver(brand, sdkInt)
        } else {
            null
        }
        var decodedHeader: ImageHeaderInfo? = null
        val rawBitmap = ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            val decoderW = info.size.width
            val decoderH = info.size.height
            val orientationPlan = resolveOriginalOrientationPlan(
                mimeType = info.mimeType,
                heifMeta = metadata.heifMeta,
                exifOrientation = metadata.exifOrientation,
                decoderIsImageDecoder = true,
                decoderReportedWidth = decoderW,
                decoderReportedHeight = decoderH,
                sdkInt = sdkInt,
                isoBmffCapability = preResolvedCapability,
            )
            val residual = orientationPlan.residualOrientation
            decodedHeader = ImageHeaderInfo(
                rawWidth = decoderW,
                rawHeight = decoderH,
                orientation = residual,
                mimeType = info.mimeType,
                orientationApplied = residual == ExifOrientation.NORMAL,
            )
            val plan = computeBaseDecodePlan(
                rawWidth = decoderW,
                rawHeight = decoderH,
                viewportWidthPx = viewportWidthPx,
                viewportHeightPx = viewportHeightPx,
            )
            if (plan.targetWidth > 0 && plan.targetHeight > 0) {
                decoder.setTargetSize(plan.targetWidth, plan.targetHeight)
            }
        }
        val header = decodedHeader
        if (header == null || header.displayWidth <= 0 || header.displayHeight <= 0) {
            rawBitmap.recycle()
            return@runCatching null
        }
        val oriented = bitmapTransformer(rawBitmap, header.orientation)
        DecodedOriginalBase(bitmap = oriented, header = header)
    }.getOrNull()

    override fun openImageDecoderRegionSession(
        handle: OriginalHandle,
        header: ImageHeaderInfo,
    ): RegionDecodeSession? = runCatching {
        val metadata = metadataReader(handle)
        val encodedW = metadata.heifMeta?.encodedWidth
        val encodedH = metadata.heifMeta?.encodedHeight
        val requiresIspe = (metadata.heifMeta?.isHeifContainer == true) || shouldUseImageDecoderForRegion(header.mimeType)
        if (requiresIspe) {
            if (exceedsImageDecoderFullFrameBudgetForHeif(
                    displayWidth = header.displayWidth,
                    displayHeight = header.displayHeight,
                    encodedWidth = encodedW,
                    encodedHeight = encodedH,
                    maxIntermediateBytes = maxTileIntermediateBytes,
                ) ||
                exceedsImageDecoderFullFrameBudgetForHeif(
                    displayWidth = header.rawWidth,
                    displayHeight = header.rawHeight,
                    encodedWidth = encodedW,
                    encodedHeight = encodedH,
                    maxIntermediateBytes = maxTileIntermediateBytes,
                )
            ) {
                return@runCatching null
            }
        } else if (exceedsImageDecoderFullFrameBudget(header.rawWidth, header.rawHeight, maxTileIntermediateBytes)) {
            return@runCatching null
        }
        val source = createSource(handle) ?: return@runCatching null
        ImageDecoderRegionDecodeSession(
            source = source,
            header = header,
            heifMeta = metadata.heifMeta,
            exifOrientation = metadata.exifOrientation,
            rectFactory = rectFactory,
            bitmapTransformer = bitmapTransformer,
            sdkInt = sdkInt,
            maxIntermediateBytes = maxTileIntermediateBytes,
            capabilityResolver = capabilityResolver,
        )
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
    private val exifReader: (InputStream) -> ExifOrientation = ::readStreamExifOrientation,
    private val bitmapTransformer: (Bitmap, ExifOrientation) -> Bitmap = ::transformBitmapForOrientation,
) {
    fun readHeader(handle: OriginalHandle): ImageHeaderInfo? = runCatching {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        openOriginalStream(handle, localLibrary)?.use { BitmapFactory.decodeStream(it, null, bounds) }
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return@runCatching null
        val metadata = readOriginalImageMetadata(handle, localLibrary, exifReader = exifReader)
        val plan = resolveOriginalOrientationPlan(
            mimeType = bounds.outMimeType,
            heifMeta = metadata.heifMeta,
            exifOrientation = metadata.exifOrientation,
            decoderIsImageDecoder = false,
        )
        ImageHeaderInfo(
            rawWidth = bounds.outWidth,
            rawHeight = bounds.outHeight,
            orientation = plan.residualOrientation,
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
            val oriented = bitmapTransformer(rawBmp, header.orientation)
            DecodedOriginalBase(bitmap = oriented, header = header)
        }.getOrNull()
    }

    fun openRegionSession(
        handle: OriginalHandle,
        knownHeader: ImageHeaderInfo? = null,
    ): RegionDecodeSession? = runCatching {
        val resolvedKnownHeader = knownHeader ?: readHeader(handle)
        if (platformBackend != null &&
            resolvedKnownHeader?.mimeType != null &&
            shouldUseImageDecoderForRegion(resolvedKnownHeader.mimeType)
        ) {
            return@runCatching platformBackend.openImageDecoderRegionSession(handle, resolvedKnownHeader)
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

    private fun openStream(handle: OriginalHandle): InputStream? =
        openOriginalStream(handle, localLibrary)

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

    private fun readExifOrientation(stream: InputStream): ExifOrientation =
        readStreamExifOrientation(stream)
}

private fun openOriginalStream(handle: OriginalHandle, localLibrary: LocalLibraryPort): InputStream? = when (handle) {
    is OriginalHandle.CachedFile -> runCatching { File(handle.filePath).inputStream().buffered() }.getOrNull()
    is OriginalHandle.LocalUri -> localLibrary.openInputStream(handle.uri)?.buffered()
}

private fun readStreamExifOrientation(stream: InputStream): ExifOrientation = runCatching {
    val exif = ExifInterface(stream)
    val tag = exif.getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)
    ExifOrientation.fromExifTag(tag)
}.getOrDefault(ExifOrientation.NORMAL)

internal fun readOriginalImageMetadata(
    handle: OriginalHandle,
    localLibrary: LocalLibraryPort,
    exifReader: (InputStream) -> ExifOrientation = ::readStreamExifOrientation,
): OriginalImageMetadata {
    val heifMeta = try {
        openOriginalStream(handle, localLibrary)?.use(::parseHeifContainerMeta)
    } catch (_: IOException) {
        null
    }
    val exifOrientation = if (heifMeta != null && heifMeta.hasContainerOrientation) {
        ExifOrientation.NORMAL
    } else {
        try {
            openOriginalStream(handle, localLibrary)?.use(exifReader) ?: ExifOrientation.NORMAL
        } catch (_: IOException) {
            ExifOrientation.NORMAL
        }
    }
    return OriginalImageMetadata(heifMeta = heifMeta, exifOrientation = exifOrientation)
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
