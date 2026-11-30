// 桌面 QUIC 应用关闭码跨端注册表（对齐 `crates/proto/src/close_codes.rs` 及 `snapshots__close_codes_registry`）。
// TLS 握手后的应用关闭帧经桌面身份认证：仅当关闭方为本地配对记录中的电脑且关闭码属「未配对」时按未配对清理，其余按断连重试。
package com.hawkeyexb.ppass.transport

import com.hawkeyexb.ppass.backup.flow.DesktopRejectedException
import com.hawkeyexb.ppass.backup.flow.FlowDeliveryPairingLoss
import com.hawkeyexb.ppass.backup.flow.PairingId
import com.hawkeyexb.ppass.ffi.PeerCloseListener
import java.io.IOException

object DesktopCloseCodes {
    /** 接受连接时因为「没有配对记录、也不在配对窗口内」被拒。 */
    const val NOT_PAIRED: Long = 401

    /** 已有连接因为这台设备的配对记录被删除而被关。 */
    const val UNPAIRED: Long = 410

    /** 注册表：(关闭码, 线上原因串)，顺序与快照一致。 */
    val registry: List<Pair<Long, String>> = listOf(NOT_PAIRED to "not_paired", UNPAIRED to "unpaired")

    /** 这个关闭码是不是「未配对」。 */
    fun meansNotPaired(code: Long): Boolean = code == NOT_PAIRED || code == UNPAIRED
}

/**
 * 连接被经认证的对端用应用关闭码关掉（FFI `FfiException.PeerClosed` 的 Kotlin 镜像）。本身按「连不上」
 * 处理（IOException）；只有经 [desktopRejectionForClose] 翻译过的才算「未配对」。
 */
class PeerClosedException(val nodeId: String, val code: Long) :
    IOException("connection closed by ${nodeId.take(8)}… with code $code")

/**
 * 关闭帧 → 「未配对」。只有关闭方 == 本地配对记录里的 daemonNodeId、且关闭码属于「未配对」才返回
 * [DesktopRejectedException]（`not_paired`，走与应答同一条被拒路径）；否则 null（按「连不上」处理）。
 */
internal fun desktopRejectionForClose(
    nodeId: String,
    code: Long,
    recordedDaemonNodeId: String?,
    method: String,
): DesktopRejectedException? {
    if (!DesktopCloseCodes.meansNotPaired(code)) return null
    val recorded = recordedDaemonNodeId?.takeIf { it.isNotBlank() } ?: return null
    if (!nodeId.equals(recorded, ignoreCase = true)) return null
    return DesktopRejectedException("not_paired", method)
}

/**
 * [DaemonClient.onPeerClosed] 处理入口：关闭方为配对电脑且关闭码属于「未配对」时记入 [loss] 并返回 true，其余按断连处理。
 */
internal fun recordDesktopClose(
    nodeId: String,
    code: Long,
    pairing: Pairing?,
    loss: FlowDeliveryPairingLoss,
): Boolean {
    val p = pairing ?: return false
    val rejected = desktopRejectionForClose(nodeId, code, p.daemonNodeId, "connection") ?: return false
    loss.record(PairingId(p.pairingId), rejected)
    return true
}

/** FFI [PeerCloseListener] → Kotlin 回调（控制面与上传 provider 共用）；在 Rust 线程触发，用 `runCatching` 防异常穿透。 */
internal fun peerCloseListener(handler: (nodeId: String, code: Long) -> Unit): PeerCloseListener =
    object : PeerCloseListener {
        override fun onPeerClosed(nodeId: String, code: ULong) {
            runCatching { handler(nodeId, code.toLong()) }
        }
    }
