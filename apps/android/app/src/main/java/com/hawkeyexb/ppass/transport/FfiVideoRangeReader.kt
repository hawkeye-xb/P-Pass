// #847 / #2265: Rust UniFFI `VideoRangeStream` 的 Android 生产封装与 FIFO 串行调度适配器。
//
// 设计要点（对齐 iOS `FfiVideoRangeStreamHandle` 与 M2.5 技术方案 §1）：
// - Rust `VideoRangeStream::read_range` 对同句柄上的重叠调用采用抢占式取消；因此本适配器通过显式
//   FIFO 队列把底层原始 FFI 读取并发度严格控制在 <= 1，避免同会话内并发读取互相抢占导致播放中断；
// - 每条请求持有独立 `RawRangeCancel`：取消排队中请求仅将其从等待队列移出，绝不误杀当前在飞读取；
// - `cancel()` 抢占取消在飞与排队请求，供拖动 Seek / 切网恢复 / 退出播放立即打断阻塞 I/O；
// - `close()` 幂等触发 `shutdown()`，并确保底层 UniFFI `destroy()` 仅在最后一条在飞 `readRange`
//   返回后执行一次（杜绝释放后使用或句柄泄漏），同时精确回调一次 `onClose` 释放 `DaemonClient` 租约。
package com.hawkeyexb.ppass.transport

import com.hawkeyexb.ppass.ffi.FetchCancel
import com.hawkeyexb.ppass.ffi.FfiException
import com.hawkeyexb.ppass.ffi.VideoRangeStreamInterface
import java.io.IOException
import java.util.ArrayDeque
import java.util.concurrent.locks.Condition
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

internal interface RawRangeCancel {
    fun cancel()
    fun destroy()
}

internal interface RawVideoRangeStreamHandle {
    val totalSize: Long
    val contentHash: String
    fun createCancel(): RawRangeCancel
    fun readRange(offset: Long, length: Long, cancel: RawRangeCancel): ByteArray
    fun shutdown()
    fun destroy()
}

private class LiveRawRangeCancel(
    val ffiCancel: FetchCancel = FetchCancel(),
) : RawRangeCancel {
    override fun cancel() {
        runCatching { ffiCancel.cancel() }
    }

    override fun destroy() {
        runCatching { ffiCancel.destroy() }
    }
}

internal class LiveFfiVideoRangeStreamHandle(
    private val stream: VideoRangeStreamInterface,
    private val cancelFactory: () -> RawRangeCancel = { LiveRawRangeCancel() },
) : RawVideoRangeStreamHandle {
    override val totalSize: Long = stream.totalSize().toLong()
    override val contentHash: String = stream.contentHash()

    override fun createCancel(): RawRangeCancel = cancelFactory()

    override fun readRange(offset: Long, length: Long, cancel: RawRangeCancel): ByteArray {
        val ffiCancel = (cancel as? LiveRawRangeCancel)?.ffiCancel
        return try {
            stream.readRange(offset.toULong(), length.toULong(), ffiCancel)
        } catch (e: FfiException) {
            throw mapFfi(e, "video range read [$offset, ${offset + length})")
        }
    }

    override fun shutdown() {
        runCatching { stream.shutdown() }
    }

    override fun destroy() {
        (stream as? AutoCloseable)?.let { closeable ->
            runCatching { closeable.close() }
        }
    }
}

internal class FfiVideoRangeReader(
    private val handle: RawVideoRangeStreamHandle,
    private val onClose: () -> Unit = {},
    private val onQueuedForTest: (() -> Unit)? = null,
) : VideoRangeReader {

    private class ReadWaiter(
        val cancelHandle: RawRangeCancel,
        val ready: Condition,
    ) {
        var running: Boolean = false
        var cancelled: Boolean = false
    }

    override val totalSize: Long = handle.totalSize

    private val lock = ReentrantLock()
    private val waitQueue = ArrayDeque<ReadWaiter>()
    private var activeWaiter: ReadWaiter? = null
    private var closed: Boolean = false
    private var shutdownStarted: Boolean = false
    private var destroyed: Boolean = false
    private var onCloseFired: Boolean = false

    override fun readRange(offset: Long, length: Int): ByteArray {
        if (offset < 0L || length <= 0) return ByteArray(0)
        val waiter = ReadWaiter(handle.createCancel(), lock.newCondition())
        try {
            acquireTurn(waiter)
            try {
                if (waiter.cancelled || lock.withLock { closed }) {
                    throw IOException("video range read cancelled")
                }
                return handle.readRange(offset, length.toLong(), waiter.cancelHandle)
            } finally {
                releaseTurnAndMaybeDestroy(waiter)
            }
        } finally {
            waiter.cancelHandle.destroy()
        }
    }

    override fun cancel() {
        val activeToCancel: RawRangeCancel? = lock.withLock {
            while (waitQueue.isNotEmpty()) {
                val queued = waitQueue.removeFirst()
                queued.cancelled = true
                queued.ready.signal()
            }
            activeWaiter?.let { active ->
                active.cancelled = true
                active.cancelHandle
            }
        }
        activeToCancel?.cancel()
    }

    override fun close() {
        var activeToCancel: RawRangeCancel? = null
        var shouldShutdown = false
        var shouldDestroyNow = false
        var shouldFireOnClose = false

        lock.withLock {
            if (!closed) {
                closed = true
                shouldShutdown = !shutdownStarted
                shutdownStarted = true
            }
            while (waitQueue.isNotEmpty()) {
                val queued = waitQueue.removeFirst()
                queued.cancelled = true
                queued.ready.signal()
            }
            activeToCancel = activeWaiter?.let { active ->
                active.cancelled = true
                active.cancelHandle
            }
            if (activeWaiter == null && !destroyed) {
                destroyed = true
                shouldDestroyNow = true
            }
            if (!onCloseFired) {
                onCloseFired = true
                shouldFireOnClose = true
            }
        }

        activeToCancel?.cancel()
        if (shouldShutdown) {
            handle.shutdown()
        }
        if (shouldDestroyNow) {
            handle.destroy()
        }
        if (shouldFireOnClose) {
            runCatching { onClose() }
        }
    }

    private fun acquireTurn(waiter: ReadWaiter) {
        var notifyQueued = false
        lock.withLock {
            if (closed || waiter.cancelled) {
                throw IOException("video range stream is closed")
            }
            if (activeWaiter == null) {
                waiter.running = true
                activeWaiter = waiter
                return
            }
            waitQueue.addLast(waiter)
            notifyQueued = true
        }
        if (notifyQueued) {
            onQueuedForTest?.invoke()
        }
        lock.withLock {
            while (!waiter.running) {
                if (closed || waiter.cancelled) {
                    waitQueue.remove(waiter)
                    throw IOException("video range read cancelled")
                }
                try {
                    waiter.ready.await()
                } catch (ie: InterruptedException) {
                    // 仅取消当前排队者，绝不触碰或误杀当前正在执行的 activeWaiter。
                    waitQueue.remove(waiter)
                    waiter.cancelled = true
                    Thread.currentThread().interrupt()
                    throw IOException("video range read interrupted while queued", ie)
                }
            }
            if (closed || waiter.cancelled) {
                // 极罕见竞态：刚被提升为队首的同时收到 close/cancel，释放队首并推进下一位。
                releaseTurnLocked(waiter)
                throw IOException("video range read cancelled")
            }
        }
    }

    private fun releaseTurnAndMaybeDestroy(waiter: ReadWaiter) {
        val shouldDestroy = lock.withLock {
            releaseTurnLocked(waiter)
            if (closed && activeWaiter == null && !destroyed) {
                destroyed = true
                true
            } else {
                false
            }
        }
        if (shouldDestroy) {
            handle.destroy()
        }
    }

    private fun releaseTurnLocked(waiter: ReadWaiter) {
        if (activeWaiter !== waiter) return
        waiter.running = false
        activeWaiter = null
        while (waitQueue.isNotEmpty()) {
            val next = waitQueue.removeFirst()
            if (closed || next.cancelled) {
                next.cancelled = true
                next.ready.signal()
                continue
            }
            next.running = true
            activeWaiter = next
            next.ready.signal()
            return
        }
    }
}
