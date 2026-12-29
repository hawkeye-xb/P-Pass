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
internal class AndroidNativeIrohBlobsProvider internal constructor(
    private val provider: Provider,
) : NativeIrohBlobsProvider, AutoCloseable {
    override fun currentRevokeEpoch(): Long = provider.currentRevokeEpoch().toLong()

    override fun beginServeReservation(): Long = provider.beginServeReservation().toLong()

    override fun cancelServeReservation(reservationId: Long) {
        provider.cancelServeReservation(reservationId.toULong())
    }

    override fun importMedia(dataPath: String?, source: Any, expectedEpoch: Long): NativeMediaImport {
        if (source is File) {
            return ffi { provider.importFile(source.absolutePath, expectedEpoch.toULong()) }.toNative()
        }
        val descriptor = source as? ParcelFileDescriptor
            ?: throw IllegalArgumentException("Android provider source must be a ParcelFileDescriptor")
        return ffi { provider.importMedia(dataPath, descriptor.fd, expectedEpoch.toULong(), referenceOnly = false) }.toNative()
    }

    /** 引用原图已删/已变抛 [FileNotFoundException]；代次过期抛 [RevokedEpochException]；预约失效抛 [ServeReservationStaleException]；其余（含 NotImported）抛 [IllegalStateException]。 */
    override fun serveLeased(
        hash: String,
        importId: Long,
        expectedEpoch: Long,
        reservationId: Long,
    ): NativeServedLease {
        val served = ffi {
            provider.serveLeased(
                hash = hash,
                importId = importId.toULong(),
                expectedEpoch = expectedEpoch.toULong(),
                reservationId = reservationId.toULong(),
            )
        }
        return NativeServedLease(ticket = served.ticket, leaseGen = served.leaseGen.toLong())
    }

    override fun releaseImport(hash: String, importId: Long): Boolean =
        ffi { provider.releaseImport(hash, importId.toULong()) }

    override fun stopLease(leaseGen: Long): Boolean =
        provider.stopLease(leaseGen.toULong())

    override fun releaseLeaseRetention(leaseGen: Long): Boolean =
        provider.releaseLeaseRetention(leaseGen.toULong())

    override fun revoke() {
        provider.revoke()
    }

    /** 按精确代次取原子健康快照（Rust 侧在锁外算完状态与源探测并二次短锁复核 `lease_gen && active.is_some()`）。 */
    override fun leaseHealthSnapshot(leaseGen: Long): TransferStatus {
        val snapshot = provider.leaseHealthSnapshot(leaseGen.toULong())
        return mergeTransferStatus(snapshot.status, snapshot.sourceFault)
    }

    override fun heldImportCount(hash: String): Long =
        ffi { provider.heldImportCount(hash) }.toLong()

    override fun totalHeldImports(): Long = provider.totalHeldImports().toLong()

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

/** 将 `SourceFault`/`RevokedEpoch`/`ServeReservationStale`/`Timeout` 精确映射为领域异常；其余（含 `NotImported`）译为 [IllegalStateException]。 */
internal fun providerFailure(error: FfiException): Exception = when (error) {
    is FfiException.SourceFault -> when (error.fault) {
        "missing", "changed" -> FileNotFoundException(error.message).apply { initCause(error) }
        else -> IllegalStateException(error.message, error)
    }
    is FfiException.RevokedEpoch -> RevokedEpochException(error.message, error)
    is FfiException.ServeReservationStale -> ServeReservationStaleException(error.message, error)
    is FfiException.Timeout -> ProviderOfflineException(error.message, error)
    else -> IllegalStateException(error.message, error)
}

/** 将 uniffi 记录转为领域类型并校验 hash 格式。 */
internal fun MediaImport.toNative(): NativeMediaImport {
    require(hash.length == 64) { "native import returned a malformed hash" }
    return NativeMediaImport(
        contentHash = hash,
        sizeBytes = size.toLong(),
        byReference = byReference,
        fallback = fallback,
        detail = detail,
        importId = importId.toLong(),
        revokeEpoch = revokeEpoch.toLong(),
    )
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
