// #1732 / 0.13 M3 PR-3：`asset.verify_present` 与 `hello` 能力协商的 Android 客户端。
//
// 放在独立文件而不是 DaemonClient.kt：`transport/DaemonClient.kt` 在
// `.github/core-paths.txt` 的核心名单里（通信协议），而本卡要求
// `tools/ci-paths.sh core origin/main` 必须为 false。实现只复用 DaemonClient 的
// 公开 `call`（同一连接、同一 #1072 版本校验、同一 15s 连接预算），语义与原计划一致。
package com.hawkeyexb.ppass.transport

import com.hawkeyexb.ppass.proto.AssetVerifyPresentReply
import com.hawkeyexb.ppass.proto.AssetVerifyPresentRequest
import com.hawkeyexb.ppass.proto.Hello
import com.hawkeyexb.ppass.proto.Methods
import com.hawkeyexb.ppass.proto.ProtoJson
import com.hawkeyexb.ppass.proto.Reason
import com.hawkeyexb.ppass.proto.VERIFY_PRESENT_BATCH_MAX
import com.hawkeyexb.ppass.proto.VerifyBinding
import com.hawkeyexb.ppass.proto.reasonKind
import java.io.IOException
import kotlinx.serialization.json.buildJsonObject

/** #1732 M3：单批 `asset.verify_present` 的控制面超时（200 个 hash 约 14 KiB）。 */
internal const val VERIFY_PRESENT_TIMEOUT_MS = 15_000L

/**
 * `asset.verify_present` 被桌面端按协议 [reason] 拒绝。释放流程必须按 fail-closed
 * 处理（0 张进回收站），并按 [reason] 给用户明确原因。
 */
class VerifyPresentRejectedException(val reason: Reason, message: String) : IOException(message)

/** `hello` 被桌面端拒绝（如配对已被移除）；携带线上 reason。 */
class HelloRejectedException(val reason: Reason, message: String) : IOException(message)

/**
 * 握手读取桌面能力表（`asset.verify_present.v1` 等）。被拒时抛 [HelloRejectedException]。
 */
suspend fun DaemonClient.hello(peer: PeerAddrParts): Hello {
    val resp = call(peer, Methods.HELLO, buildJsonObject {})
    if (!resp.ok) {
        throw HelloRejectedException(
            resp.error?.reasonKind ?: Reason.UNKNOWN,
            "hello rejected: ${resp.error?.reason}",
        )
    }
    return ProtoJson.decodeFromJsonElement(
        Hello.serializer(),
        checkNotNull(resp.result) { "hello: empty result" },
    )
}

/**
 * 单批 `asset.verify_present`（≤ [VERIFY_PRESENT_BATCH_MAX] 个 64 位小写 hex）。
 * 单批控制面超时 [VERIFY_PRESENT_TIMEOUT_MS]；任何拒绝抛 [VerifyPresentRejectedException]。
 * 调用方必须先做能力协商，并在首块后全程携带 [expectedBinding]。
 */
suspend fun DaemonClient.verifyPresent(
    peer: PeerAddrParts,
    hashes: List<String>,
    expectedBinding: VerifyBinding? = null,
    timeoutMs: Long = VERIFY_PRESENT_TIMEOUT_MS,
): AssetVerifyPresentReply {
    require(hashes.size <= VERIFY_PRESENT_BATCH_MAX) {
        "asset.verify_present batch ${hashes.size} exceeds $VERIFY_PRESENT_BATCH_MAX"
    }
    val resp = call(
        peer,
        Methods.ASSET_VERIFY_PRESENT,
        ProtoJson.encodeToJsonElement(
            AssetVerifyPresentRequest.serializer(),
            AssetVerifyPresentRequest(hashes = hashes, expectedBinding = expectedBinding),
        ),
        timeoutMs,
    )
    if (!resp.ok) {
        throw VerifyPresentRejectedException(
            resp.error?.reasonKind ?: Reason.UNKNOWN,
            "asset.verify_present rejected: ${resp.error?.reason}",
        )
    }
    return ProtoJson.decodeFromJsonElement(
        AssetVerifyPresentReply.serializer(),
        checkNotNull(resp.result) { "asset.verify_present: empty result" },
    )
}
