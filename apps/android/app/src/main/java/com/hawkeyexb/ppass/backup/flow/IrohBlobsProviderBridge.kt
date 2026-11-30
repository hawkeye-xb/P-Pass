// Lease-gated adapter over the Android-native iroh-blobs provider.
package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.ffi.PeerCloseListener
import java.io.FileNotFoundException

/**
 * Local ground truth for one lease's transfer returned by [NativeIrohBlobsProvider.transferStatus],
 * observing connection/event state from the phone sender side.
 */
internal sealed interface TransferStatus {
    object NoLease : TransferStatus
    data class Completed(val hash: String) : TransferStatus

    /**
     * [source] 标记此次 lease 引用的原图是否已删/已变，用于区分「源已删」与路径失败（iroh 中止事件不带原因）。
     */
    data class Aborted(val hash: String, val source: SourceFault? = null) : TransferStatus

    /**
     * [bytesSent] 为对端已拉走的字节数，[byteIdleForMs] 为距上次字节前进的时长（连接事件不刷新；旧库无字段时为 null）。
     */
    data class InProgress(
        val connected: Boolean,
        val idleForMs: Long?,
        val bytesSent: Long? = null,
        val byteIdleForMs: Long? = null,
        /** 同 [Aborted.source]：中止事件可能晚于桌面的失败推送，所以进行中也带。 */
        val source: SourceFault? = null,
    ) : TransferStatus
}

/** 引用导入的原图在供数期间出错（每次查询状态时现场 stat 得出）。 */
internal enum class SourceFault { MISSING, CHANGED }

/** 原生导入一张原图的结果；[fallback] 非空表示未能引用而走了复制回退。 */
internal data class NativeMediaImport(
    val contentHash: String,
    val sizeBytes: Long,
    val byReference: Boolean,
    val fallback: String? = null,
    val detail: String? = null,
)

/**
 * The native provider imports an original (by reference when it can, else by copy), then serves it through
 * iroh-blobs. Implementations must complete [importMedia] synchronously: the caller closes the source
 * descriptor on return.
 */
internal interface NativeIrohBlobsProvider {
    fun stopActiveFetch(queueSequence: Long)
    fun releaseRetention(hash: String)
    fun revoke(hash: String)

    /** Current lease's local transfer status with source fault merged in. */
    fun transferStatus(): TransferStatus

    /** 将 Android 网络变化通知到底层 provider 端点。 */
    fun networkChange() = Unit

    // 导入与供数分两步；默认实现供测试替身兼容。

    /** 引用优先导入 [source]（[dataPath] 可为 null → 复制）。返回后可关闭 [source]。 */
    fun importMedia(dataPath: String?, source: Any): NativeMediaImport = throw UnsupportedOperationException("importMedia")

    /** 让已导入的 [hash] 成为当前 lease 并返回 ticket；引用的原图已删 / 已变抛 [FileNotFoundException]。 */
    fun serve(hash: String): String = throw UnsupportedOperationException("serve")

    /** 放掉 [hash] 的导入（不停在飞的拉取）。幂等。 */
    fun release(hash: String) = Unit

    /**
     * 只允许已配对桌面（[daemonNodeId]）拉取；null 表示禁止全部。原生侧默认禁止全部。
     */
    fun setAllowedPeer(daemonNodeId: String?) = Unit

    /**
     * 登记/撤销 provider 入站连接的应用关闭监听，与控制面 [DaemonClient] 共用同一「配对失效」判据。
     */
    fun setPeerCloseListener(listener: PeerCloseListener?) = Unit
}

/** 一次注册占用 provider 的凭据：queue_sequence = order 行 id，lease_token = [leaseTokenFor]。 */
internal data class ProviderLease(val orderId: Long, val leaseToken: String, val contentHash: String)

/**
 * Admits exactly the current order's lease to the native provider. The loop owns the order and lease;
 * this adapter deliberately has no fallback to an old item, old pairing id, raw upload, or chunk map.
 */
internal class IrohBlobsProviderBridge(
    private val native: NativeIrohBlobsProvider,
) {
    @Volatile
    private var active: ProviderLease? = null

    /**
     * Pause closes the native iroh-blobs connection before revoking the provider. It never deletes a
     * receiver-side partial; a later native fetch resumes missing ranges.
     */
    fun pause(lease: ProviderLease) {
        val current = active ?: return
        if (current.orderId != lease.orderId || current.leaseToken != lease.leaseToken) return
        native.stopActiveFetch(current.orderId)
        native.revoke(current.contentHash)
        active = null
    }

    /** Release provider retention after a validated receipt; the endpoint stays for reuse. */
    fun releaseRetention(lease: ProviderLease) {
        val current = active ?: return
        require(current.orderId == lease.orderId) { "lease does not own the active provider" }
        require(current.leaseToken == lease.leaseToken) { "lease token does not own the active provider" }
        native.releaseRetention(current.contentHash)
    }

    /** Local ground truth for the current lease's transfer, or [TransferStatus.NoLease]. */
    fun transferStatus(): TransferStatus {
        if (active == null) return TransferStatus.NoLease
        return native.transferStatus()
    }

    fun networkChange() = native.networkChange()

    /** 导入一张原图（调用方负责打开与关闭 [source]）。 */
    fun importMedia(dataPath: String?, source: Any): NativeMediaImport = native.importMedia(dataPath, source)

    /** 以 [lease] 对外供数已导入内容；原图已删/已变抛 [SourceMissingException]，未导入抛 IllegalStateException。 */
    fun serve(lease: ProviderLease): String {
        requireContentHash(lease.contentHash)
        val ticket = try {
            native.serve(lease.contentHash)
        } catch (gone: FileNotFoundException) {
            throw SourceMissingException(gone)
        }
        active = lease
        return ticket
    }

    /** 释放该内容的导入占用；不停当前连接（要停连接用 [pause]）。 */
    fun release(contentHash: String) = native.release(contentHash)

    private fun requireContentHash(hash: String) =
        require(hash.length == HASH_HEX_LENGTH && hash.all { it.isDigit() || it.lowercaseChar() in 'a'..'f' }) {
            "provider requires a 32-byte lowercase-hex content hash"
        }

    private companion object {
        const val HASH_HEX_LENGTH = 64
    }
}
