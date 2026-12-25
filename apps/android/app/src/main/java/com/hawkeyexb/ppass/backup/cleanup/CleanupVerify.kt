// #1732 / #2478：严格 Fail-Closed 的强绑定分批验真状态机（纯逻辑，JVM 单测）。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.proto.AssetVerifyPresentReply
import com.hawkeyexb.ppass.proto.VERIFY_PRESENT_BATCH_MAX
import com.hawkeyexb.ppass.proto.VerifyBinding

/** 释放空间流程里可被界面明确展示的失败种类。 */
internal enum class CleanupFailure {
    /** Android 8–10：无系统回收站语义，UI 与业务层都禁止一键释放（INV-4）。 */
    UNSUPPORTED_OS,

    /** 旧版桌面未广播 `asset.verify_present.bound.v1`：提示升级电脑端并禁用提交。 */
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
    /** 初验第 1 块锁定的强绑定四元组；后续分块与每批重验必须原样携带并核对一致。 */
    val binding: VerifyBinding

    /** 全部候选验真通过。 */
    data class Ready(
        val verified: List<CleanupCandidate>,
        override val binding: VerifyBinding,
    ) : VerifyOutcome

    /** 部分缺失：只允许释放 [verified]，必须先向用户二次确认并说明跳过 [skipped] 张。 */
    data class Partial(
        val verified: List<CleanupCandidate>,
        val skipped: Int,
        override val binding: VerifyBinding,
    ) : VerifyOutcome
}

/**
 * 强绑定串行分批验真：
 * - 初验 [verifyAll]：按 ≤ [batchMax]（服务端常量 [VERIFY_PRESENT_BATCH_MAX]）串行请求；
 *   第 1 个分块锁住非空 [VerifyBinding]，后续分块全部携带 `expected_binding = planBinding`；
 *   任一块返回 `binding != planBinding`、`verified ∩ missing != ∅` 或不完备即刻中止；
 *   候选只有当其全部必需哈希（含 Live Photo 主图 + 伴随视频双件）显式命中 `verified` 才保留。
 * - 每批强绑定复核 [verifyBoundBatch]：对单批全部必需哈希携带 `expected_binding = planBinding`
 *   按 ≤ [batchMax] 串行核验，任一块绑定失配或任一必需哈希未显式命中 `verified` 立即中止（0 提交）。
 */
internal class CleanupVerifier(
    private val verifyBatch: suspend (List<String>, VerifyBinding?) -> AssetVerifyPresentReply,
    private val batchMax: Int = VERIFY_PRESENT_BATCH_MAX,
) {
    init {
        require(batchMax > 0) { "batchMax must be positive: $batchMax" }
    }

    suspend fun verifyAll(
        candidates: List<CleanupCandidate>,
        expectedPairingId: String? = null,
        onProgress: (done: Int, total: Int) -> Unit = { _, _ -> },
    ): VerifyOutcome {
        if (candidates.isEmpty()) {
            throw CleanupAbort(CleanupFailure.NOTHING_VERIFIED, "no cleanup candidates to verify")
        }
        val uniqueHashes = candidates
            .flatMap { it.requiredHashKeys }
            .filter { it.isNotEmpty() }
            .distinct()
        if (uniqueHashes.isEmpty()) {
            throw CleanupAbort(CleanupFailure.NOTHING_VERIFIED, "no valid hashes to verify")
        }
        val verified = LinkedHashSet<String>(uniqueHashes.size)
        var planBinding: VerifyBinding? = null
        var done = 0
        for (chunk in uniqueHashes.chunked(batchMax)) {
            val reply = verifyBatch(chunk, planBinding)
            val replyBinding = validateBinding(
                reply = reply,
                expectedBinding = planBinding,
                expectedPairingId = expectedPairingId,
            )
            if (planBinding == null) {
                planBinding = replyBinding
            }
            validateReply(chunk, reply)
            for (hash in reply.verified) verified += hash.trim().lowercase()
            done += chunk.size
            onProgress(done, uniqueHashes.size)
        }
        val lockedBinding = planBinding
            ?: throw CleanupAbort(CleanupFailure.PROTOCOL_ERROR, "asset.verify_present returned no binding")
        val remaining = candidates.filter { candidate ->
            candidate.requiredHashKeys.all { it in verified }
        }
        val skipped = candidates.size - remaining.size
        if (remaining.isEmpty()) {
            throw CleanupAbort(
                CleanupFailure.NOTHING_VERIFIED,
                "the computer did not verify any of the ${candidates.size} candidates",
            )
        }
        return if (skipped == 0) {
            VerifyOutcome.Ready(remaining, lockedBinding)
        } else {
            VerifyOutcome.Partial(remaining, skipped, lockedBinding)
        }
    }

    /**
     * 每批提交前的强绑定复核：
     * 全部必需哈希（含 Live Photo 主图 + 伴随视频双件）按 `200`/批串行核验，
     * 每一块都携带 `expected_binding = planBinding` 且必须全部显式命中 `verified`，
     * 任一绑定失配、协议违规或任一必需哈希缺失立刻抛出 [CleanupAbort] 中止。
     */
    suspend fun verifyBoundBatch(
        batch: List<CleanupCandidate>,
        planBinding: VerifyBinding,
    ) {
        if (!planBinding.isComplete()) {
            throw CleanupAbort(CleanupFailure.PROTOCOL_ERROR, "planBinding is incomplete")
        }
        if (batch.isEmpty()) {
            throw CleanupAbort(CleanupFailure.NOTHING_VERIFIED, "empty batch cannot be verified")
        }
        val uniqueHashes = batch
            .flatMap { it.requiredHashKeys }
            .filter { it.isNotEmpty() }
            .distinct()
        if (uniqueHashes.isEmpty()) {
            throw CleanupAbort(CleanupFailure.NOTHING_VERIFIED, "batch has no valid hashes")
        }
        val verified = LinkedHashSet<String>(uniqueHashes.size)
        for (chunk in uniqueHashes.chunked(batchMax)) {
            val reply = verifyBatch(chunk, planBinding)
            validateBinding(
                reply = reply,
                expectedBinding = planBinding,
                expectedPairingId = planBinding.pairingId,
            )
            validateReply(chunk, reply)
            if (reply.missing.isNotEmpty()) {
                throw CleanupAbort(
                    CleanupFailure.NOTHING_VERIFIED,
                    "per-batch bound verify found ${reply.missing.size} missing required hash(es)",
                )
            }
            for (hash in reply.verified) verified += hash.trim().lowercase()
        }
        val allPresent = batch.all { candidate ->
            candidate.requiredHashKeys.all { it in verified }
        }
        if (!allPresent) {
            throw CleanupAbort(
                CleanupFailure.NOTHING_VERIFIED,
                "per-batch bound verify did not explicitly confirm every required hash",
            )
        }
    }

    private fun validateBinding(
        reply: AssetVerifyPresentReply,
        expectedBinding: VerifyBinding?,
        expectedPairingId: String?,
    ): VerifyBinding {
        val actual = reply.binding
        if (actual == null || !actual.isComplete()) {
            throw CleanupAbort(
                CleanupFailure.PROTOCOL_ERROR,
                "asset.verify_present reply missing complete VerifyBinding",
            )
        }
        if (expectedPairingId != null && actual.pairingId != expectedPairingId) {
            throw CleanupAbort(
                CleanupFailure.NOT_PAIRED,
                "asset.verify_present binding pairing_id mismatch",
            )
        }
        if (expectedBinding != null && actual != expectedBinding) {
            throw CleanupAbort(
                CleanupFailure.PROTOCOL_ERROR,
                "asset.verify_present binding changed mid-session",
            )
        }
        return actual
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
