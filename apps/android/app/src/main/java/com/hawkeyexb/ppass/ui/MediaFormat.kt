package com.hawkeyexb.ppass.ui

import java.util.Locale

/**
 * 规范格式化视频时长：`m:ss`（不足 1 小时）或 `h:mm:ss`（≥ 1 小时）。
 * 缺失或非正数返回 `null`。
 */
internal fun formatVideoDuration(durationMs: Long?): String? {
    if (durationMs == null || durationMs <= 0L) return null
    val totalSeconds = (durationMs / 1000L).coerceAtLeast(1L)
    val hours = totalSeconds / 3600L
    val minutes = (totalSeconds % 3600L) / 60L
    val seconds = totalSeconds % 60L
    return if (hours > 0L) {
        String.format(Locale.US, "%d:%02d:%02d", hours, minutes, seconds)
    } else {
        String.format(Locale.US, "%d:%02d", minutes, seconds)
    }
}

/**
 * 将缓存占用字节数格式化为可读文本（B / KB / MB / GB），用于设置页只读展示（JVM 可测）。
 */
internal fun formatCacheSizeBytes(bytes: Long): String {
    val safe = bytes.coerceAtLeast(0L)
    val kib = 1024.0
    val mib = kib * 1024.0
    val gib = mib * 1024.0
    return when {
        safe == 0L -> "0 B"
        safe < 1024L -> "$safe B"
        safe < 1024L * 1024L -> String.format(Locale.US, "%.1f KB", safe / kib)
        safe < 1024L * 1024L * 1024L -> String.format(Locale.US, "%.1f MB", safe / mib)
        else -> String.format(Locale.US, "%.2f GB", safe / gib)
    }
}
