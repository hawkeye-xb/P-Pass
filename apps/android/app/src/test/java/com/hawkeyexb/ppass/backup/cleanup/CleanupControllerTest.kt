// 释放会话状态机反证：受保护项的策略闭环、部分确认取消、部分完成计数与独立收尾作用域。
package com.hawkeyexb.ppass.backup.cleanup

import android.content.IntentSender
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class CleanupControllerTest {

    private fun candidate(id: Long, bytes: Long = 1024L) = CleanupCandidate(
        mediaId = id,
        bucketId = 10L,
        uri = "content://media/external/images/media/$id",
        contentHash = id.toString(16).padStart(64, '0'),
        bytes = bytes,
        sourceVersion = "100:$bytes",
        protectAnchorMs = 1L,
        takenAtMs = 1L,
        isFavorite = false,
        origin = CleanupOrigin.BACKUP_LEDGER,
        mimeType = "image/jpeg",
    )

    private class FakeSession : CleanupSession {
        var selection: CleanupSelection = CleanupSelection(emptyList(), emptyList())
        var verifyOutcome: VerifyOutcome = VerifyOutcome.Ready(emptyList())
        var releaseGate: CompletableDeferred<Unit>? = null
        var releaseAfterGate: (List<CleanupCandidate>) -> TrashRunResult = { TrashRunResult.Completed(it) }
        var releaseCompleted = false
        var lastShouldContinue: (() -> Boolean)? = null

        override suspend fun checkCapability() = Unit

        override suspend fun loadSelection(retention: CleanupRetention, protectFavorites: Boolean): CleanupSelection = selection

        override suspend fun verify(
            candidates: List<CleanupCandidate>,
            onProgress: (done: Int, total: Int) -> Unit,
        ): VerifyOutcome = verifyOutcome

        override fun createTrashRequest(uris: List<String>): IntentSender = error("not used by this fake")

        override suspend fun release(
            candidates: List<CleanupCandidate>,
            submit: suspend (List<String>) -> IntentSender,
            launch: suspend (IntentSender) -> Boolean,
            shouldContinue: () -> Boolean,
            onProgress: (index: Int, batchCount: Int, batchSize: Int, total: Int) -> Unit,
        ): TrashRunResult {
            lastShouldContinue = shouldContinue
            releaseGate?.await()
            releaseCompleted = true
            return releaseAfterGate(candidates)
        }
    }

    @Test
    fun `empty state keeps retention and favorite controls so protected candidates can still be released`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val pageScope = CoroutineScope(SupervisorJob() + dispatcher)
        val settleScope = CoroutineScope(SupervisorJob() + dispatcher)
        val session = FakeSession()
        val photo = candidate(1)
        session.selection = CleanupSelection(
            releasable = emptyList(),
            protected = listOf(ProtectedCleanup(photo, CleanupProtection.AGE)),
        )
        val controller = CleanupController(session, pageScope, settlementScope = settleScope)

        controller.load()
        advanceUntilIdle()
        val empty = controller.state.value as CleanupUiState.Empty
        assertEquals(1, empty.protectedByAge)
        assertEquals(CleanupRetention.DEFAULT, empty.retention)
        assertTrue(empty.protectFavorites)

        // 用户切到「全部」→ 不再是被保护项，进入预览继续释放。
        session.selection = CleanupSelection(listOf(photo), emptyList())
        controller.setRetention(CleanupRetention.ALL)
        advanceUntilIdle()
        val preview = controller.state.value as CleanupUiState.Preview
        assertEquals(CleanupRetention.ALL, preview.retention)
        assertEquals(listOf(1L), preview.all.map { it.mediaId })

        pageScope.cancel()
        settleScope.cancel()
    }

    @Test
    fun `dismissing the partial confirmation restores the preview instead of reporting nothing verified`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val pageScope = CoroutineScope(SupervisorJob() + dispatcher)
        val settleScope = CoroutineScope(SupervisorJob() + dispatcher)
        val session = FakeSession()
        val first = candidate(1)
        val second = candidate(2)
        session.selection = CleanupSelection(listOf(first, second), emptyList())
        val controller = CleanupController(session, pageScope, settlementScope = settleScope)

        controller.load()
        advanceUntilIdle()
        session.verifyOutcome = VerifyOutcome.Partial(listOf(first), skipped = 1)
        controller.startRelease()
        advanceUntilIdle()
        assertTrue(controller.state.value is CleanupUiState.PartialConfirm)

        controller.dismissPartial()
        advanceUntilIdle()
        val preview = controller.state.value as CleanupUiState.Preview
        assertEquals("取消二次确认必须回到完整预览，不得误报 NOTHING_VERIFIED", 2, preview.all.size)
        assertEquals(setOf(1L, 2L), preview.selected)

        pageScope.cancel()
        settleScope.cancel()
    }

    @Test
    fun `partial failure surfaces the already released count instead of zero`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val pageScope = CoroutineScope(SupervisorJob() + dispatcher)
        val settleScope = CoroutineScope(SupervisorJob() + dispatcher)
        val session = FakeSession()
        val first = candidate(1)
        val second = candidate(2)
        session.selection = CleanupSelection(listOf(first, second), emptyList())
        session.verifyOutcome = VerifyOutcome.Ready(listOf(first, second))
        session.releaseAfterGate = {
            TrashRunResult.Failed(
                released = listOf(first),
                remaining = listOf(second),
                failedBatch = 2,
                batchCount = 2,
                cause = CleanupAbort(CleanupFailure.LEDGER_FAILED, "ledger"),
            )
        }
        val controller = CleanupController(session, pageScope, settlementScope = settleScope)

        controller.load()
        advanceUntilIdle()
        controller.startRelease()
        advanceUntilIdle()
        val failed = controller.state.value as CleanupUiState.Failed
        assertEquals(CleanupFailure.LEDGER_FAILED, failed.failure)
        assertEquals(1, failed.releasedCount)
        assertEquals(1024L, failed.releasedBytes)

        pageScope.cancel()
        settleScope.cancel()
    }

    @Test
    fun `leaving the page does not cancel settlement of the confirmed batch`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val pageScope = CoroutineScope(SupervisorJob() + dispatcher)
        val settleScope = CoroutineScope(SupervisorJob() + dispatcher)
        val session = FakeSession()
        val photo = candidate(1)
        session.selection = CleanupSelection(listOf(photo), emptyList())
        session.verifyOutcome = VerifyOutcome.Ready(listOf(photo))
        session.releaseGate = CompletableDeferred()
        val controller = CleanupController(session, pageScope, settlementScope = settleScope)

        controller.load()
        advanceUntilIdle()
        controller.startRelease()
        advanceUntilIdle()
        assertTrue("系统确认中的批次已开始", controller.state.value is CleanupUiState.Releasing)

        // 用户按返回：页面作用域被销毁，并通知停止后续批次；当前已确认批次的落账必须继续。
        controller.cancelWork()
        pageScope.cancel()
        assertTrue("cancelWork 必须阻止发起后续未确认批次", session.lastShouldContinue?.invoke() == false)

        session.releaseGate?.complete(Unit)
        advanceUntilIdle()
        assertTrue("已确认批次的收尾不得被页面取消", session.releaseCompleted)
        val done = controller.state.value as CleanupUiState.Done
        assertEquals(1, done.releasedCount)

        settleScope.cancel()
    }
}
