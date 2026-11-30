// 契机式电池白名单提醒存储：近 2 天存在未恢复的自动备份失败、当前未加白且距上次提醒 >72h 时触发提醒。
package com.hawkeyexb.ppass.backup

import com.hawkeyexb.ppass.io.atomicReplace
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/** 判定窗口：近 2 天内有失败尝试才可能提醒（卡面建议值，已定稿）。 */
const val WHITELIST_NUDGE_WINDOW_MS = 2L * 24 * 60 * 60 * 1000
/** 通知去重窗口：发过之后 72h 内不重复。 */
const val WHITELIST_NUDGE_COOLDOWN_MS = 72L * 60 * 60 * 1000

@Serializable
data class WhitelistNudgeState(
    /** 最近一次自动备份失败的时间戳（ms；0 = 无失败记录）。 */
    val lastFailedAt: Long = 0,
    /** 最近一次自动备份成功的时间戳（ms；0 = 从未成功过）。 */
    val lastSuccessAt: Long = 0,
    /** 最近一次白名单提醒通知的时间戳（ms；0 = 从未发过）。 */
    val lastNudgedAt: Long = 0,
)

/** 纯判定是否发送白名单提醒（未加白、近 2 天内有失败且未恢复、距上次提醒 > 72h）。 */
fun shouldNudgeWhitelist(
    state: WhitelistNudgeState,
    now: Long = System.currentTimeMillis(),
    isWhitelisted: Boolean,
    windowMs: Long = WHITELIST_NUDGE_WINDOW_MS,
    cooldownMs: Long = WHITELIST_NUDGE_COOLDOWN_MS,
): Boolean {
    if (isWhitelisted) return false
    if (state.lastFailedAt <= 0) return false
    if (now - state.lastFailedAt > windowMs) return false
    if (state.lastSuccessAt >= state.lastFailedAt) return false
    return now - state.lastNudgedAt > cooldownMs
}

class WhitelistNudgeStore(private val dir: File) {
    private val file = File(dir, "whitelist-nudge.json")
    private val json = Json { ignoreUnknownKeys = true }

    fun load(): WhitelistNudgeState =
        if (file.isFile) {
            runCatching { json.decodeFromString<WhitelistNudgeState>(file.readText()) }
                .getOrDefault(WhitelistNudgeState())
        } else {
            WhitelistNudgeState()
        }

    private fun save(state: WhitelistNudgeState) {
        dir.mkdirs()
        val tmp = File(dir, "whitelist-nudge.json.tmp")
        tmp.writeText(json.encodeToString(WhitelistNudgeState.serializer(), state))
        check(atomicReplace(tmp, file)) { "cannot persist whitelist nudge state" }
    }

    /** 自动备份成功一轮：记成功时间戳（判定条件 4 的「已恢复」证据）。 */
    fun recordSuccess(now: Long = System.currentTimeMillis()) {
        save(load().copy(lastSuccessAt = now))
    }

    /** 自动备份失败一次：记失败时间戳。 */
    fun recordFailure(now: Long = System.currentTimeMillis()) {
        save(load().copy(lastFailedAt = now))
    }

    /** 提醒发出后记一笔（去重窗口从此算）。 */
    fun markNudged(now: Long = System.currentTimeMillis()) {
        save(load().copy(lastNudgedAt = now))
    }
}
