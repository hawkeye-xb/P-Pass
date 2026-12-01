package com.hawkeyexb.ppass.ui

import android.graphics.Bitmap
import android.util.Base64
import android.util.LruCache
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * 标准 ThumbHash 解码结果（纯 JVM 可测，不依赖 Android Bitmap）。
 */
internal data class DecodedThumbHash(
    val width: Int,
    val height: Int,
    /** 非预乘 RGBA8 字节数组，长度 = `width * height * 4`。 */
    val rgba: ByteArray,
)

private val thumbHashBitmapCache = LruCache<String, Bitmap>(256)

internal fun evictThumbHashBitmaps() = thumbHashBitmapCache.evictAll()

/**
 * 按 Evan Wallace ThumbHash 规范把字节数组解码为 RGBA8 像素。
 * 非法或长度不足的输入返回 `null`。
 */
internal fun decodeThumbHashToRgba(hash: ByteArray): DecodedThumbHash? {
    if (hash.size < 5) return null

    val header24 = (hash[0].toInt() and 0xFF) or
        ((hash[1].toInt() and 0xFF) shl 8) or
        ((hash[2].toInt() and 0xFF) shl 16)
    val header16 = (hash[3].toInt() and 0xFF) or
        ((hash[4].toInt() and 0xFF) shl 8)

    val lDc = (header24 and 63) / 63.0f
    val pDc = ((header24 shr 6) and 63) / 31.5f - 1.0f
    val qDc = ((header24 shr 12) and 63) / 31.5f - 1.0f
    val lScale = ((header24 shr 18) and 31) / 31.0f
    val hasAlpha = (header24 shr 23) != 0
    val pScale = ((header16 shr 3) and 63) / 63.0f
    val qScale = ((header16 shr 9) and 63) / 63.0f
    val isLandscape = (header16 shr 15) != 0
    val lx = max(3, if (isLandscape) if (hasAlpha) 5 else 7 else header16 and 7)
    val ly = max(3, if (isLandscape) header16 and 7 else if (hasAlpha) 5 else 7)

    var aDc = 1.0f
    var aScale = 1.0f
    if (hasAlpha) {
        if (hash.size < 6) return null
        aDc = (hash[5].toInt() and 15) / 15.0f
        aScale = ((hash[5].toInt() shr 4) and 15) / 15.0f
    }

    val acStart = if (hasAlpha) 6 else 5
    var acIndex = 0

    fun decodeChannel(nx: Int, ny: Int, scale: Float): FloatArray {
        val ac = ArrayList<Float>()
        for (cy in 0 until ny) {
            var cx = if (cy > 0) 0 else 1
            while (cx * ny < nx * (ny - cy)) {
                val byteIdx = acStart + (acIndex shr 1)
                if (byteIdx >= hash.size) return FloatArray(0)
                val nibble = ((hash[byteIdx].toInt() and 0xFF) shr ((acIndex and 1) * 4)) and 15
                ac.add((nibble / 7.5f - 1.0f) * scale)
                acIndex++
                cx++
            }
        }
        return FloatArray(ac.size) { ac[it] }
    }

    val lAc = decodeChannel(lx, ly, lScale)
    val pAc = decodeChannel(3, 3, pScale * 1.25f)
    val qAc = decodeChannel(3, 3, qScale * 1.25f)
    val aAc = if (hasAlpha) decodeChannel(5, 5, aScale) else FloatArray(0)
    if (lAc.isEmpty() || pAc.isEmpty() || qAc.isEmpty() || (hasAlpha && aAc.isEmpty())) {
        return null
    }

    val ratio = thumbHashAspectRatio(hash) ?: return null
    val w = (if (ratio > 1.0f) 32.0f else 32.0f * ratio).roundToInt().coerceAtLeast(1)
    val h = (if (ratio > 1.0f) 32.0f / ratio else 32.0f).roundToInt().coerceAtLeast(1)
    val rgba = ByteArray(w * h * 4)

    val fx = FloatArray(max(lx, 5))
    val fy = FloatArray(max(ly, 5))

    var offset = 0
    for (y in 0 until h) {
        val py = (y + 0.5f) / h * PI
        for (cy in fy.indices) {
            fy[cy] = cos(py * cy).toFloat()
        }
        for (x in 0 until w) {
            val px = (x + 0.5f) / w * PI
            for (cx in fx.indices) {
                fx[cx] = cos(px * cx).toFloat()
            }

            var l = lDc
            var p = pDc
            var q = qDc
            var a = aDc

            var j = 0
            for (cy in 0 until ly) {
                val fy2 = fy[cy] * 2.0f
                var cx = if (cy > 0) 0 else 1
                while (cx * ly < lx * (ly - cy)) {
                    l += lAc[j++] * fx[cx] * fy2
                    cx++
                }
            }

            j = 0
            for (cy in 0 until 3) {
                val fy2 = fy[cy] * 2.0f
                var cx = if (cy > 0) 0 else 1
                while (cx * 3 < 3 * (3 - cy)) {
                    val f = fx[cx] * fy2
                    p += pAc[j] * f
                    q += qAc[j] * f
                    j++
                    cx++
                }
            }

            if (hasAlpha) {
                j = 0
                for (cy in 0 until 5) {
                    val fy2 = fy[cy] * 2.0f
                    var cx = if (cy > 0) 0 else 1
                    while (cx * 5 < 5 * (5 - cy)) {
                        a += aAc[j++] * fx[cx] * fy2
                        cx++
                    }
                }
            }

            val b = l - 2.0f / 3.0f * p
            val r = (3.0f * l - b + q) / 2.0f
            val g = r - q

            rgba[offset++] = (min(max(r, 0.0f), 1.0f) * 255.0f).roundToInt().toByte()
            rgba[offset++] = (min(max(g, 0.0f), 1.0f) * 255.0f).roundToInt().toByte()
            rgba[offset++] = (min(max(b, 0.0f), 1.0f) * 255.0f).roundToInt().toByte()
            rgba[offset++] = (min(max(a, 0.0f), 1.0f) * 255.0f).roundToInt().toByte()
        }
    }

    return DecodedThumbHash(width = w, height = h, rgba = rgba)
}

internal fun thumbHashAspectRatio(hash: ByteArray): Float? {
    if (hash.size < 5) return null
    val header = hash[3].toInt() and 0xFF
    val hasAlpha = (hash[2].toInt() and 0x80) != 0
    val isLandscape = (hash[4].toInt() and 0x80) != 0
    val lx = if (isLandscape) if (hasAlpha) 5 else 7 else header and 7
    val ly = if (isLandscape) header and 7 else if (hasAlpha) 5 else 7
    if (lx <= 0 || ly <= 0) return null
    return lx.toFloat() / ly.toFloat()
}

/**
 * 将 base64 编码的 thumbhash 解码为带内存缓存的 Android [Bitmap]；无效数据返回 `null`。
 */
internal fun decodeThumbHashBitmap(base64: String?): Bitmap? {
    val key = base64?.trim()?.takeIf { it.isNotEmpty() } ?: return null
    thumbHashBitmapCache.get(key)?.let { return it }
    val raw = runCatching { Base64.decode(key, Base64.DEFAULT) }.getOrNull() ?: return null
    val decoded = decodeThumbHashToRgba(raw) ?: return null
    val pixels = IntArray(decoded.width * decoded.height)
    var src = 0
    for (i in pixels.indices) {
        val r = decoded.rgba[src++].toInt() and 0xFF
        val g = decoded.rgba[src++].toInt() and 0xFF
        val b = decoded.rgba[src++].toInt() and 0xFF
        val a = decoded.rgba[src++].toInt() and 0xFF
        pixels[i] = (a shl 24) or (r shl 16) or (g shl 8) or b
    }
    val bmp = Bitmap.createBitmap(pixels, decoded.width, decoded.height, Bitmap.Config.ARGB_8888)
    thumbHashBitmapCache.put(key, bmp)
    return bmp
}
