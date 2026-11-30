// Thin Android binding over the shared uniffi `Provider` (`crates/transport/src/mobile_ffi.rs`).
package com.hawkeyexb.ppass.backup.flow

import android.os.ParcelFileDescriptor
import com.hawkeyexb.ppass.ffi.FfiException
import com.hawkeyexb.ppass.ffi.MediaImport
import com.hawkeyexb.ppass.ffi.PeerCloseListener
import com.hawkeyexb.ppass.ffi.Provider
import com.hawkeyexb.ppass.ffi.initLogcatLogging
import java.io.File
import java.io.FileNotFoundException
import com.hawkeyexb.ppass.ffi.TransferStatus as FfiTransferStatus

/**
 * Native provider owner. Imports a duplicated [ParcelFileDescriptor] synchronously; callers manage descriptor lifetime.
 * Must stay a process-wide singleton (opening a second instance blocks, see `AndroidFlowRuntime.sharedNativeProvider`).
 */
internal class AndroidNativeIrohBlobsProvider private constructor(
    private val provider: Provider,
) : NativeIrohBlobsProvider, AutoCloseable {
    override fun importMedia(dataPath: String?, source: Any): NativeMediaImport {
        val descriptor = source as? ParcelFileDescriptor
            ?: throw IllegalArgumentException("Android provider source must be a ParcelFileDescriptor")
        return ffi { provider.importMedia(dataPath, descriptor.fd) }.toNative()
    }

    /** 引用原图已删/已变抛 [FileNotFoundException]（供桥层转为 [SourceMissingException]）；其余抛 [IllegalStateException]。 */
    override fun serve(hash: String): String = ffi { provider.serve(hash) }

    override fun release(hash: String) {
        ffi { provider.release(hash) }
    }

    override fun stopActiveFetch(queueSequence: Long) {
        provider.stopActiveFetch()
    }

    override fun releaseRetention(hash: String) {
        provider.releaseRetention()
    }

    override fun revoke(hash: String) {
        provider.revoke()
    }

    /** 状态与原图故障分两次调用取；合并规则（`Completed` 不附带故障）见 [mergeTransferStatus]。 */
    override fun transferStatus(): TransferStatus = mergeTransferStatus(provider.transferStatus(), provider.sourceFault())

    override fun networkChange() = provider.networkChange()

    /** 空闲时关闭 provider endpoint；返回 false 表示桌面仍连着，稍后再试。 */
    fun park(): Boolean = provider.park()

    /** 提前绑定 endpoint（不等上线），与探测桌面并行连接 relay。 */
    fun prewarm() {
        ffi { provider.prewarm() }
    }

    /** [daemonNodeId] 为 null 或空表示禁止全部拉取；格式错误抛异常并同样禁止全部。 */
    override fun setAllowedPeer(daemonNodeId: String?) {
        ffi { provider.setAllowedPeer(daemonNodeId) }
    }

    override fun setPeerCloseListener(listener: PeerCloseListener?) = provider.setPeerCloseListener(listener)

    /** 先 revoke（停在飞传输、放掉 temp tag），再释放 Rust 对象。 */
    override fun close() {
        provider.shutdown()
        provider.close()
    }

    companion object {
        init {
            // 将 Rust/iroh tracing 日志接入 logcat（tag=PPassRust，默认 INFO，可通过 log.tag.PPassRust 调整，鸿蒙同样支持 log.tag.*）；
            // Rust 侧将 net_report 压到 ERROR 以避免暴露本机公网地址。每进程只注册一次。
            runCatching { initLogcatLogging(rustLogLevel()) }
        }

        private fun rustLogLevel(): String =
            runCatching {
                Class.forName("android.os.SystemProperties")
                    .getMethod("get", String::class.java, String::class.java)
                    .invoke(null, "log.tag.PPassRust", "INFO") as String
            }.getOrDefault("INFO")

        /** 打开并在返回前登记 provider 入站连接关闭监听（与控制面共用配对失效判据）。 */
        fun open(filesDir: File, peerClose: PeerCloseListener): AndroidNativeIrohBlobsProvider {
            val provider = ffi { Provider(filesDir.absolutePath) }
            provider.setPeerCloseListener(peerClose)
            return AndroidNativeIrohBlobsProvider(provider)
        }
    }
}

/** 原生异常经 [providerFailure] 译成 JVM 异常；原始 [FfiException] 留作 cause。 */
private inline fun <T> ffi(block: () -> T): T =
    try {
        block()
    } catch (error: FfiException) {
        throw providerFailure(error)
    }

/** 将 `SourceFault` 译为 [FileNotFoundException]（供桥层转 [SourceMissingException]），其余译为 [IllegalStateException]。 */
internal fun providerFailure(error: FfiException): Exception =
    if (error is FfiException.SourceFault) {
        FileNotFoundException(error.message).apply { initCause(error) }
    } else {
        IllegalStateException(error.message, error)
    }

/** 将 uniffi 记录转为领域类型并校验 hash 格式。 */
internal fun MediaImport.toNative(): NativeMediaImport {
    require(hash.length == 64) { "native import returned a malformed hash" }
    return NativeMediaImport(hash, size.toLong(), byReference, fallback, detail)
}

/** uniffi 状态与原图故障合并：`Completed` 不附带故障，`Aborted`/`InProgress` 识别 `"missing"`/`"changed"`。 */
internal fun mergeTransferStatus(status: FfiTransferStatus, fault: String?): TransferStatus {
    val source = when (fault) {
        "missing" -> SourceFault.MISSING
        "changed" -> SourceFault.CHANGED
        else -> null
    }
    return when (status) {
        is FfiTransferStatus.NoLease -> TransferStatus.NoLease
        is FfiTransferStatus.Completed -> TransferStatus.Completed(status.hash)
        is FfiTransferStatus.Aborted -> TransferStatus.Aborted(status.hash, source)
        is FfiTransferStatus.InProgress -> TransferStatus.InProgress(
            connected = status.connected,
            idleForMs = status.idleForMs?.toLong(),
            bytesSent = status.bytesSent?.toLong(),
            byteIdleForMs = status.byteIdleForMs?.toLong(),
            source = source,
        )
    }
}
