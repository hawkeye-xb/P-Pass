// 前台轻心跳：仅在 ON_RESUME ~ ON_STOP 之间每 ~30s 发一次 hello（daemon 已借 hello 刷新 last_seen）；
// 退后台/锁屏即停，失败静默跳过。
package com.hawkeyexb.ppass.transport

import com.hawkeyexb.ppass.backup.flow.DesktopRejectedException
import com.hawkeyexb.ppass.proto.Hello
import com.hawkeyexb.ppass.proto.Methods
import com.hawkeyexb.ppass.proto.ProtoJson
import com.hawkeyexb.ppass.proto.Reason
import com.hawkeyexb.ppass.proto.Resp
import com.hawkeyexb.ppass.proto.outdatedSideOf
import com.hawkeyexb.ppass.proto.reasonKind
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.json.buildJsonObject

class ForegroundHeartbeat(
    private val client: DaemonClient,
    private val pairings: PairingStore,
    private val scope: CoroutineScope,
    // 以心跳结果刷新 SentinelStore 连通性状态（「失联 N 天」）。
    private val sentinel: com.hawkeyexb.ppass.backup.SentinelStore? = null,
    // 桌面可达时通知备份引擎（仅在等待桌面不可达/不健康时按需唤醒）。
    private val onReachable: (() -> Unit)? = null,
    // 桌面拒绝（not_paired/not_authorized）时记录本次配对失效，触发红卡。
    private val onPairingLost: ((pid: String, failure: Throwable) -> Unit)? = null,
) {
    private var job: Job? = null
    private var active = false

    /** 前台开始：立即拍一拍（进入 App 马上在线），然后每 30s 一拍。 */
    fun start() {
        if (active) return
        active = true
        job = scope.launch {
            beat()
            while (isActive && active) {
                delay(HEARTBEAT_MS)
                beat()
            }
        }
    }

    /** 退后台/锁屏：停循环，取消挂起中的 delay。 */
    fun stop() {
        active = false
        job?.cancel()
        job = null
    }

    private suspend fun beat() {
        val pairing = pairings.load() ?: return // 未配对：无存储端可拍
        val peer = try {
            parsePeerAddrToken(pairing.daemonAddrToken)
        } catch (_: Exception) {
            return // token 损坏：静默跳过，配对流程会重建
        }
        // 将连通性结果写回 SentinelStore。
        applyHeartbeatOutcome(
            sentinel,
            runCatching { client.call(peer, Methods.HELLO, buildJsonObject {}) },
            onPairingLost = onPairingLost?.let { cb -> { failure: Throwable -> cb(pairing.pairingId, failure) } },
            localPairingId = pairing.pairingId,
            onReachable = onReachable,
        )
    }

    companion object {
        /** 30s 轻心跳——daemon 侧 2 分钟窗口能容 4 拍，锁屏瞬间不误判离线。 */
        const val HEARTBEAT_MS = 30_000L
    }
}

/** Pure outcome → SentinelStore mapping extracted from [ForegroundHeartbeat.beat] for JVM testing. */
internal fun applyHeartbeatOutcome(
    sentinel: com.hawkeyexb.ppass.backup.SentinelStore?,
    outcome: Result<*>,
    // 放在 onReachable 前面：既有调用方用尾随 lambda 传 onReachable，不能被新参数截走。
    onPairingLost: ((Throwable) -> Unit)? = null,
    // 本机保存的 pairing id；hello 成功却缺失或不匹配视为桌面不认当前配对。
    localPairingId: String? = null,
    onReachable: (() -> Unit)? = null,
) {
    outcome
        .onSuccess { value ->
            // `DaemonClient.call` 被拒时不抛，返回 ok=false；避免把「已被移除」误判为可达。
            val rejected = (value as? Resp)?.takeIf { !it.ok }?.error
            if (rejected != null) {
                // 版本不兼容不算可达（DaemonClient 已写入 [ProtocolVersionGate]）。
                if (outdatedSideOf(rejected.reasonKind) != null) return
                if (isPairingLost(rejected.reasonKind)) {
                    onPairingLost?.invoke(DesktopRejectedException(rejected.reason, "hello"))
                    return
                }
            }
            if (localPairingId != null && (value as? Resp)?.takeIf { it.ok } != null) {
                // 解不出来的 hello 不是「未配对」信号，照旧按可达处理。
                val hello = runCatching {
                    ProtoJson.decodeFromJsonElement(Hello.serializer(), checkNotNull((value as Resp).result))
                }.getOrNull()
                if (hello != null && helloDeniesPairing(hello.pairingId, localPairingId)) {
                    onPairingLost?.invoke(DesktopRejectedException(Reason.NOT_PAIRED.wire, "hello"))
                    return
                }
            }
            sentinel?.recordReachable()
            onReachable?.invoke()
        }
}
