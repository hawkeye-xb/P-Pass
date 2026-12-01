// 区分 `timeline.subscribe` 首帧是订阅确认还是鉴权拒绝（避免撤销后先打印 connected 再立即断开）。
package com.hawkeyexb.ppass.transport

import java.io.IOException
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** 桌面拒绝了这次订阅（第一帧就是 ok=false 的应答）。[code] 例如 `NOT_AUTHORIZED`，[reason] 例如 `revoked`。 */
class SubscribeRejectedException(val code: String, val reason: String) :
    IOException("subscribe rejected by the desktop ($code: $reason)")

/**
 * 第一帧是拒绝就返回对应异常，否则 null（= 订阅确认，真的连上了）。
 * 只认显式的 `ok:false`：带 `event` 的推送帧、`ok:true` 的确认都算连上。
 */
internal fun subscribeRejectionOf(firstFrame: JsonElement): SubscribeRejectedException? {
    val obj = firstFrame as? JsonObject ?: return null
    if (obj.containsKey("event")) return null
    val ok = (obj["ok"] as? JsonPrimitive)?.takeUnless { it.isString }?.content
    if (ok != "false") return null
    val error = obj["error"] as? JsonObject
    val code = (error?.get("code") as? JsonPrimitive)?.content.orEmpty()
    val reason = (error?.get("reason") as? JsonPrimitive)?.content.orEmpty()
    return SubscribeRejectedException(code, reason)
}

/**
 * 订阅流读循环（与传输解耦）：首帧被拒抛 [SubscribeRejectedException]（不调 [onConnected]），确认调一次 [onConnected]，
 * 后续按 `timeline.invalidated` 与 `flow.delivered`/`flow.failed` 分发，无 `event` 键的帧忽略。
 */
internal suspend fun readSubscriptionFrames(
    nextFrame: suspend () -> JsonElement,
    onConnected: suspend () -> Unit,
    onFlowEvent: suspend (String, JsonObject) -> Unit,
    onInvalidated: suspend () -> Unit,
): Nothing {
    var firstFrame = true
    while (true) {
        val payload = nextFrame()
        if (firstFrame) {
            firstFrame = false
            subscribeRejectionOf(payload)?.let { throw it }
            onConnected()
        }
        val event = ((payload as? JsonObject)?.get("event") as? JsonPrimitive)?.content
        when (event) {
            "timeline.invalidated", "albums.changed" -> onInvalidated()
            "flow.delivered", "flow.failed" -> {
                val data = (payload as? JsonObject)?.get("data") as? JsonObject
                if (data != null) onFlowEvent(event, data)
            }
        }
    }
}
