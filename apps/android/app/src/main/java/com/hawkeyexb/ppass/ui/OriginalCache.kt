// 原片（视频）长期缓存命中判据：仅检查文件长度 == 元数据 bytes（写入时已校验 BLAKE3，避免打开时重算全文件哈希）。
// 不符或期望长度未知则删除残留文件重下。
package com.hawkeyexb.ppass.ui

import java.io.File

/** [file] 是否是一份完整的缓存；不是则删掉（含同名 `.part` 残留）并返回 false。 */
internal fun isCompleteOriginal(file: File, expectedBytes: Long): Boolean {
    if (expectedBytes > 0 && file.isFile && file.length() == expectedBytes) return true
    file.delete()
    File(file.absoluteFile.parentFile, file.name + ".part").delete()
    return false
}

/**
 * 命中完整缓存直接返回；否则删掉坏文件，经 [download] 重新取到 [file]。
 * [download] 失败时异常原样上抛（下载层保证失败不留下 [file]）。
 */
internal suspend fun fetchOriginalCached(
    file: File,
    expectedBytes: Long,
    download: suspend (File) -> Unit,
): File {
    if (isCompleteOriginal(file, expectedBytes)) return file
    download(file)
    return file
}
