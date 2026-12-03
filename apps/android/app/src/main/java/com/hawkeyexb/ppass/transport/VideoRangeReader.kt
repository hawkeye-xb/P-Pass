package com.hawkeyexb.ppass.transport

import java.io.Closeable
import java.io.IOException

/**
 * #847: 视频按字节范围拉取会话抽象（对齐 M2.5 技术方案中的 `VideoRangeStream`）。
 * 调用方在后台线程/协程 IO 上按段同步拉取；发生 seek 或退出播放器时通过 [cancel] 抢占取消在飞请求，
 * 并在会话结束或重建时调用 [close] 释放底层传输资源。
 */
interface VideoRangeReader : Closeable {
    val totalSize: Long

    @Throws(IOException::class)
    fun readRange(offset: Long, length: Int): ByteArray

    fun cancel()

    override fun close()
}
