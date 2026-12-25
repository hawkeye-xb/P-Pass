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
    val importId: Long = 0L,
    val revokeEpoch: Long = 0L,
) {
    val handle: ImportHandle get() = ImportHandle(contentHash, importId, revokeEpoch)
}

/** 原生 `serve_leased` 返回的 ticket 与单调租约代次。 */
internal data class NativeServedLease(
    val ticket: String,
    val leaseGen: Long,
)

/**
 * The native provider imports an original (by reference when it can, else by copy), then serves it through
 * iroh-blobs. Implementations must complete [importMedia] synchronously: the caller closes the source
 * descriptor on return.
 */
internal interface NativeIrohBlobsProvider {
    /** 当前单调撤配代次（每次显式 [revoke] 递增）。 */
    fun currentRevokeEpoch(): Long = 0L

    /** 认领本次 `serve`、派发之前预领原生单调预约编号。 */
    fun beginServeReservation(): Long = 1L

    /** 取消尚未生效的供数预约（仅当该预约仍为当前有效时清零）。 */
    fun cancelServeReservation(reservationId: Long) = Unit

    /** 按精确代次停止单次供数尝试（不触碰 `imports` 表，保留同轮导入内容）。 */
    fun stopLease(leaseGen: Long): Boolean

    /** 按精确代次放掉供数占用与本次对应导入引用（不关闭端点）。 */
    fun releaseLeaseRetention(leaseGen: Long): Boolean

    /** 显式断连/解绑全量清空：递增 `revoke_epoch` 与 `lease_gen`、作废预约、停在飞连接并清全部导入。 */
    fun revoke()

    /** 按精确代次读取原子健康快照（代次失配或已清槽返回 [TransferStatus.NoLease]）。 */
    fun leaseHealthSnapshot(leaseGen: Long): TransferStatus

    /** 将 Android 网络变化通知到底层 provider 端点。 */
    fun networkChange() = Unit

    /** 引用优先导入 [source]（[dataPath] 可为 null → 复制），以 [expectedEpoch] 校验三关守卫。返回后可关闭 [source]。 */
    fun importMedia(dataPath: String?, source: Any, expectedEpoch: Long): NativeMediaImport =
        throw UnsupportedOperationException("importMedia")

    /** 以精确导入句柄和预领预约对外供数；引用的原图已删 / 已变抛 [FileNotFoundException]。 */
    fun serveLeased(hash: String, importId: Long, expectedEpoch: Long, reservationId: Long): NativeServedLease =
        throw UnsupportedOperationException("serveLeased")

    /** 精确放掉 `(hash, importId)` 单次导入持有（绝不误伤同 hash 其他持有者，不停在飞拉取）。幂等。 */
    fun releaseImport(hash: String, importId: Long): Boolean = true

    /** 只读查询某 hash 当前活跃持有句柄数（测试取证）。 */
    fun heldImportCount(hash: String): Long = 0L

    /** 只读查询全表活跃持有句柄总数（测试取证）。 */
    fun totalHeldImports(): Long = 0L

    /**
     * 只允许已配对桌面（[daemonNodeId]）拉取；null 表示禁止全部。原生侧默认禁止全部。
     */
    fun setAllowedPeer(daemonNodeId: String?) = Unit

    /**
     * 登记/撤销 provider 入站连接的应用关闭监听，与控制面 [DaemonClient] 共用同一「配对失效」判据。
     */
    fun setPeerCloseListener(listener: PeerCloseListener?) = Unit
}

/** 一次供数占用 provider 的凭据：queue_sequence = order 行 id，lease_token = [leaseTokenFor]。 */
internal data class ProviderLease(
    val orderId: Long,
    val leaseToken: String,
    val contentHash: String,
    val importId: Long = 0L,
    val revokeEpoch: Long = 0L,
) {
    val handle: ImportHandle get() = ImportHandle(contentHash, importId, revokeEpoch)
}

/**
 * #2476：无状态租约桥接层（移除旧可变 `@Volatile var active` 单槽）。
 * 所有暂停、释放保留与健康快照均携带精确 `served.leaseGen` 下沉至 Rust 生效点原子核验，
 * 所有供数发布均携带预领单调 `reservationId` 防止同配对旧尝试抢槽。
 */
internal class IrohBlobsProviderBridge(
    private val native: NativeIrohBlobsProvider,
) {
    fun currentRevokeEpoch(): Long = native.currentRevokeEpoch()

    fun beginServeReservation(): Long = native.beginServeReservation()

    fun cancelServeReservation(reservationId: Long) = native.cancelServeReservation(reservationId)

    /** 暂停仅按精确代次调用 `stop_lease`，绝不调用 `revoke()`，保留同轮导入内容以支撑 `2s + 4s` 短重试。 */
    fun pause(served: ServedProviderLease) {
        native.stopLease(served.leaseGen)
    }

    /** 核对完成回执后按精确代次释放供数保留与本次对应导入引用；端点保持活跃供后续复用。 */
    fun releaseRetention(served: ServedProviderLease) {
        native.releaseLeaseRetention(served.leaseGen)
    }

    /** 按精确代次读取本地传输状态快照（代次失配或已清槽返 [TransferStatus.NoLease]）。 */
    fun transferStatus(served: ServedProviderLease): TransferStatus =
        native.leaseHealthSnapshot(served.leaseGen)

    fun networkChange() = native.networkChange()

    /** 导入一张原图（调用方须在进入导入前绑定不可变 [expectedEpoch]，并负责关闭 [source]）。 */
    fun importMedia(dataPath: String?, source: Any, expectedEpoch: Long): NativeMediaImport =
        native.importMedia(dataPath, source, expectedEpoch)

    /** 以预领 [reservationId] 与 [lease] 对外供数已导入句柄；原图已删/已变抛 [SourceMissingException]。 */
    fun serve(lease: ProviderLease, reservationId: Long): ServedProviderLease {
        requireContentHash(lease.contentHash)
        val served = try {
            native.serveLeased(lease.contentHash, lease.importId, lease.revokeEpoch, reservationId)
        } catch (gone: FileNotFoundException) {
            throw SourceMissingException(gone)
        }
        return ServedProviderLease(lease = lease, ticket = served.ticket, leaseGen = served.leaseGen)
    }

    /** 按精确 `(contentHash, importId)` 释放本次导入持有；不停当前连接、不误清同 hash 其他持有者。 */
    fun release(handle: ImportHandle) {
        native.releaseImport(handle.contentHash, handle.importId)
    }

    fun heldImportCount(hash: String): Long = native.heldImportCount(hash)

    fun totalHeldImports(): Long = native.totalHeldImports()

    private fun requireContentHash(hash: String) =
        require(hash.length == HASH_HEX_LENGTH && hash.all { it.isDigit() || it.lowercaseChar() in 'a'..'f' }) {
            "provider requires a 32-byte lowercase-hex content hash"
        }

    private companion object {
        const val HASH_HEX_LENGTH = 64
    }
}
