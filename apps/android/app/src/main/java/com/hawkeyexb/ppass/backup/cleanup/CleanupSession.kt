// #1732 / #2478：释放会话对控制器暴露的最小操作面（便于在 JVM 单测里注入确定性实现）。
package com.hawkeyexb.ppass.backup.cleanup

import android.content.IntentSender
import com.hawkeyexb.ppass.proto.VerifyBinding

internal interface CleanupSession {
    /** L3 能力前置检查：仅在最终提交前调用，严禁在进页扫描或切换筛选条件时发 `hello` 握手。 */
    suspend fun checkCapability()

    /** L0 + L1 进页单次批读全量本地候选池（严禁发网络 `hello`）。 */
    suspend fun loadPool(): CleanupLocalPool

    suspend fun loadSelection(retention: CleanupRetention, protectFavorites: Boolean): CleanupSelection =
        CleanupProjection(loadPool()).projectBatch(
            retention = retention,
            protectFavorites = protectFavorites,
        )

    suspend fun verify(
        candidates: List<CleanupCandidate>,
        onProgress: (done: Int, total: Int) -> Unit = { _, _ -> },
    ): VerifyOutcome

    fun createTrashRequest(uris: List<String>): IntentSender

    /**
     * 对已通过初验的候选子集与锁定的 [planBinding]，经宿主级协调器按 5 步顺序逐批复核、
     * 预登记、交接点同步终检、拉起系统回收站与归属落账。
     */
    suspend fun release(
        candidates: List<CleanupCandidate>,
        planBinding: VerifyBinding,
        shouldContinue: () -> Boolean = { true },
        onProgress: (index: Int, batchCount: Int, batchSize: Int, total: Int) -> Unit =
            { _, _, _, _ -> },
    ): TrashRunResult
}
