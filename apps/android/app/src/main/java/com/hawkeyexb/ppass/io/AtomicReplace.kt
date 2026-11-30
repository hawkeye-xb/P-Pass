package com.hawkeyexb.ppass.io

import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.nio.file.StandardCopyOption

/**
 * 原子替换 [target] 为 [tmp]（强制覆盖已存在目标：`File.renameTo` 在 Windows JVM 上对已存在目标返回 false）。
 */
fun atomicReplace(tmp: File, target: File): Boolean =
    try {
        Files.move(
            tmp.toPath(),
            target.toPath(),
            StandardCopyOption.ATOMIC_MOVE,
            StandardCopyOption.REPLACE_EXISTING,
        )
        true
    } catch (e: IOException) {
        false
    }
