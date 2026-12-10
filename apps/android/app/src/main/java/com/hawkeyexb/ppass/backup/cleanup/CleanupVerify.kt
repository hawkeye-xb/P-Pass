// #1732 / M3 PR-3：严格 Fail-Closed 的分批验真状态机（纯逻辑，jvm 单测）。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.proto.AssetVerifyPresentReply
import com.hawkeyexb.ppass.proto.VERIFY_PRESENT_BATCH_MAX

/** 释放空间流程里可被界面明确展示的失败种类。 */
internal enum class CleanupFailure {
    /** Android 8–10：无系统回收站语义，UI 与业务层都禁止一键释放（INV-4）。 */
    UNSUPPORTED_OS,

    /** 旧版桌面未广播 `asset.verify_present.v1`：提示升级电脑端并禁用提交。 */
    CAPABILITY_MISSING,
    DISCONNECTED,
    TIMEOUT,
    LIBRARY_UNAVAILABLE,
    NOT_PAIRED,
    ROLE_FORBIDDEN,
    PROTOCOL_ERROR,

    /** 全部候选都未通过验真：一张也不能删。 */
    NOTHING_VERIFIED,

    /** 系统回收站已确认但账本落账多次重试仍失败。 */
    LEDGER_FAILED,

    /** 拉起系统确认框失败（IntentSender 被系统拒绝等）。 */
    LAUNCH_FAILED,
}

/** 终止整次释放的失败；出现时此前未发生任何回收站调用。 */
internal open class CleanupAbort(
    val failure: CleanupFailure,
    message: String,
    cause: Throwable? = null,
) : Exception(message, cause)

internal sealed interface VerifyOutcome {
    /** 全部候选验真通过。 */
    data class Ready(val verified: List<CleanupCandidate>) : VerifyOutcome

    /** 部分缺失：只允许释放 [verified]，必须先向用户二次确认并说明跳过 [skipped] 张。 */
    data class Partial(val verified: List<CleanupCandidate>, val skipped: Int) : VerifyOutcome
}

/**
 * 全量分批验真：按 ≤ [batchMax]（服务端常量 [VERIFY_PRESENT_BATCH_MAX]）串行请求。
 * 任何一批失败直接抛出 [CleanupAbort]，**绝不在全部批次返回前放行系统回收站**（INV-3）。
 */
internal class CleanupVerifier(
    private val verifyBatch: suspend (List<String>) -> AssetVerifyPresentReply,
    private val batchMax: Int = VERIFY_PRESENT_BATCH_MAX,
) {
    init {
        require(batchMax > 0) { "batchMax must be positive: $batchMax" }
    }

    suspend fun verifyAll(
        candidates: List<CleanupCandidate>,
        onProgress: (done: Int, total: Int) -> Unit = { _, _ -> },
    ): VerifyOutcome {
        if (candidates.isEmpty()) {
            throw CleanupAbort(CleanupFailure.NOTHING_VERIFIED, "no cleanup candidates to verify")
        }
        val uniqueHashes = candidates.map { it.hashKey }.distinct()
        val verified = LinkedHashSet<String>(uniqueHashes.size)
        var done = 0
        for (chunk in uniqueHashes.chunked(batchMax)) {
            val reply = verifyBatch(chunk)
            validateReply(chunk, reply)
            for (hash in reply.verified) verified += hash.trim().lowercase()
            done += chunk.size
            onProgress(done, uniqueHashes.size)
        }
        val remaining = candidates.filter { it.hashKey in verified }
        val skipped = candidates.size - remaining.size
        if (remaining.isEmpty()) {
            throw CleanupAbort(
                CleanupFailure.NOTHING_VERIFIED,
                "the computer did not verify any of the ${candidates.size} candidates",
            )
        }
        return if (skipped == 0) VerifyOutcome.Ready(remaining) else VerifyOutcome.Partial(remaining, skipped)
    }

    /** 服务端契约：去重输入上 verified / missing 严格互斥且并集完备；否则按协议错误整批中止。 */
    private fun validateReply(input: List<String>, reply: AssetVerifyPresentReply) {
        val expected = input.mapTo(HashSet(input.size)) { it.trim().lowercase() }
        val verified = reply.verified.map { it.trim().lowercase() }
        val missing = reply.missing.map { it.trim().lowercase() }
        val verifiedSet = verified.toSet()
        val missingSet = missing.toSet()
        if (verifiedSet.size != verified.size || missingSet.size != missing.size ||
            verifiedSet.intersect(missingSet).isNotEmpty() ||
            verifiedSet.union(missingSet) != expected
        ) {
            throw CleanupAbort(
                CleanupFailure.PROTOCOL_ERROR,
                "asset.verify_present reply is not exclusive/complete: verified=${verified.size} " +
                    "missing=${missing.size} input=${expected.size}",
            )
        }
    }
}
