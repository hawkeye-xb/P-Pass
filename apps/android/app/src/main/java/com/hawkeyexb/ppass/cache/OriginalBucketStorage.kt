package com.hawkeyexb.ppass.cache

import com.hawkeyexb.ppass.backup.blake3Hex
import com.hawkeyexb.ppass.backup.mimeExtension
import com.hawkeyexb.ppass.backup.sniffMimeFromHeader
import com.hawkeyexb.ppass.transport.OriginalExceedsDeclaredSizeException
import com.hawkeyexb.ppass.transport.OriginalHashMismatchException
import java.io.File
import java.io.IOException
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.UUID

internal const val INFLIGHT_PART_PREFIX = ".inflight-"
internal const val INFLIGHT_PART_SUFFIX = ".part"

internal fun originalBucketPrefix(hash: String): String = "${hash.lowercase()}."

internal fun originalBucketKey(hash: String, ext: String): String {
    val safeExt = ext.lowercase().filter { it in 'a'..'z' || it in '0'..'9' }.ifEmpty { "bin" }
    val key = "${hash.lowercase()}.$safeExt"
    require(ThreeBucketCache.isSafeKey(key)) { "unsafe original cache key: $key" }
    return key
}

internal fun createInflightPartFile(dir: File): File {
    if (!dir.exists() && !dir.mkdirs() && !dir.isDirectory) {
        throw IOException("cannot create cache directory: $dir")
    }
    return File(dir, "$INFLIGHT_PART_PREFIX${UUID.randomUUID()}$INFLIGHT_PART_SUFFIX")
}

/**
 * 桶 4 静态原图命中检查（写入时已过双校验，读取只做 O(1) 文件长度核对）。
 * 发现长度不符的坏文件且未受保护时立即删除并返回 `null`。
 */
internal fun findCompleteOriginalInBucket(
    cache: ThreeBucketCache,
    hash: String,
    expectedBytes: Long,
): File? {
    if (expectedBytes <= 0L) return null
    val prefix = originalBucketPrefix(hash)
    if (!ThreeBucketCache.isSafePrefix(prefix)) return null
    val hit = cache.findByPrefix(CacheBucket.ORIGINALS, prefix) ?: return null
    if (hit.isFile && hit.length() == expectedBytes) return hit
    cache.removeIfUnprotected(CacheBucket.ORIGINALS, hit.name)
    return null
}

/**
 * 双校验原子提交：
 * 1. 核对 `partFile.length() == declaredBytes`（`declaredBytes > 0`）；
 * 2. 核对流式 `BLAKE3 == hash`；
 * 3. 按魔数补全真实扩展名并同目录原子替换到 `<hash>.<ext>`；
 * 任意失败立即销毁 `partFile`，确保正式目录 0 半截/坏文件。
 */
internal fun atomicCommitOriginalToDirectory(
    targetDir: File,
    partFile: File,
    hash: String,
    declaredBytes: Long,
    isVideo: Boolean = false,
    allowUnknownDeclaredBytes: Boolean = false,
    verifyBlake3: (File) -> String = { file -> file.inputStream().buffered().use(::blake3Hex) },
): File {
    if (declaredBytes <= 0L && !allowUnknownDeclaredBytes) {
        runCatching { partFile.delete() }
        throw IOException("cannot commit original $hash with non-positive declaredBytes=$declaredBytes")
    }
    if (!partFile.isFile) {
        throw IOException("missing inflight part file for $hash: ${partFile.name}")
    }
    val actualSize = partFile.length()
    if (declaredBytes > 0L) {
        if (actualSize != declaredBytes) {
            runCatching { partFile.delete() }
            if (actualSize > declaredBytes) {
                throw OriginalExceedsDeclaredSizeException(declaredBytes, actualSize)
            }
            throw IOException("original $hash size mismatch: expected=$declaredBytes actual=$actualSize")
        }
    } else if (actualSize <= 0L) {
        runCatching { partFile.delete() }
        throw IOException("original $hash empty downloaded file")
    }
    val actualHash = try {
        verifyBlake3(partFile)
    } catch (t: Throwable) {
        runCatching { partFile.delete() }
        throw t
    }
    if (!actualHash.equals(hash, ignoreCase = true)) {
        runCatching { partFile.delete() }
        throw OriginalHashMismatchException(hash, actualHash)
    }
    if (!targetDir.exists() && !targetDir.mkdirs() && !targetDir.isDirectory) {
        runCatching { partFile.delete() }
        throw IOException("cannot create target dir $targetDir")
    }
    val mime = sniffMimeFromHeader(partFile, isVideo)
    val ext = mimeExtension(mime)
    val target = File(targetDir, originalBucketKey(hash, ext))
    try {
        try {
            Files.move(
                partFile.toPath(),
                target.toPath(),
                StandardCopyOption.REPLACE_EXISTING,
                StandardCopyOption.ATOMIC_MOVE,
            )
        } catch (_: AtomicMoveNotSupportedException) {
            Files.move(
                partFile.toPath(),
                target.toPath(),
                StandardCopyOption.REPLACE_EXISTING,
            )
        }
    } catch (t: Throwable) {
        runCatching { partFile.delete() }
        throw t
    }
    return target
}

/** 原子落入桶 4（`ORIGINALS`）并登记字节 LRU。 */
internal fun atomicCommitOriginalToBucket(
    cache: ThreeBucketCache,
    partFile: File,
    hash: String,
    declaredBytes: Long,
    isVideo: Boolean = false,
    verifyBlake3: (File) -> String = { file -> file.inputStream().buffered().use(::blake3Hex) },
): File {
    val bucketDir = cache.bucketDir(CacheBucket.ORIGINALS)
    val committed = atomicCommitOriginalToDirectory(
        targetDir = bucketDir,
        partFile = partFile,
        hash = hash,
        declaredBytes = declaredBytes,
        isVideo = isVideo,
        verifyBlake3 = verifyBlake3,
    )
    cache.registerExternalWrite(CacheBucket.ORIGINALS, committed.name)
    return committed
}
