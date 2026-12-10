// 原片长期缓存命中判据（桶 3 视频 & 桶 4 静态原图）：写入时已完成长度 + BLAKE3 双校验，
// 打开时仅做 O(1) 文件长度 == 元数据 bytes 核对；不符或期望长度未知则删除残留文件重下。
package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.cache.findCompleteOriginalInBucket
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

/** 桶 4（`ORIGINALS`）静态原图 O(1) 命中入口。 */
internal fun findCompleteBucketOriginal(
    cache: ThreeBucketCache,
    hash: String,
    expectedBytes: Long,
): File? = findCompleteOriginalInBucket(cache, hash, expectedBytes)
