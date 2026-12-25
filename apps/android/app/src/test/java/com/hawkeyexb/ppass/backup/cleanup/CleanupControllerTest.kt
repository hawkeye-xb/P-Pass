// 释放会话状态机反证（INV-1 / INV-3 / INV-4 / INV-M3-1..11）：
// 进页单次批读、0ms 纯内存切换筛选不回 Loading 不发 hello、二级清单勾选联动、部分确认取消、部分完成计数与独立收尾作用域。
package com.hawkeyexb.ppass.backup.cleanup

import android.content.IntentSender
import com.hawkeyexb.ppass.proto.VerifyBinding
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CleanupControllerTest {

    private val now = 1_800_000_000_000L
    private val day = CLEANUP_DAY_MS
    private val testBinding = VerifyBinding(
        pairingId = "pair-1",
        libraryId = "0123456789abcdef0123456789abcdef",
        daemonInstanceId = "fedcba9876543210fedcba9876543210",
        rootFingerprint = "aa".repeat(32),
    )

    private fun candidate(
        id: Long,
        bytes: Long = 1024L,
        ageDays: Long = 40L,
        isFavorite: Boolean = false,
    ) = CleanupCandidate(
        mediaId = id,
        bucketId = 10L,
        uri = "content://media/external/images/media/$id",
        contentHash = id.toString(16).padStart(64, '0'),
        bytes = bytes,
        sourceVersion = "100:$bytes",
        protectAnchorMs = now - ageDays * day,
        takenAtMs = now - ageDays * day,
        isFavorite = isFavorite,
        origin = CleanupOrigin.BACKUP_LEDGER,
        mimeType = "image/jpeg",
    )

    private class FakeSession(
        private val capturedAtMs: Long,
        private val binding: VerifyBinding,
    ) : CleanupSession {
        var pool: CleanupLocalPool = CleanupLocalPool(emptyList(), emptyMap(), capturedAtMs)
        var verifyOutcome: VerifyOutcome = VerifyOutcome.Ready(emptyList(), binding)
        var releaseGate: CompletableDeferred<Unit>? = null
        var releaseAfterGate: (List<CleanupCandidate>) -> TrashRunResult = { TrashRunResult.Completed(it) }
        var releaseCompleted = false
        var lastShouldContinue: (() -> Boolean)? = null
        var lastPlanBinding: VerifyBinding? = null

        var checkCapabilityCalls = 0
        var loadPoolCalls = 0
        var verifyCalls = 0

        override suspend fun checkCapability() {
            checkCapabilityCalls += 1
        }

        override suspend fun loadPool(): CleanupLocalPool {
            loadPoolCalls += 1
            return pool
        }

        override suspend fun verify(
            candidates: List<CleanupCandidate>,
            onProgress: (done: Int, total: Int) -> Unit,
        ): VerifyOutcome {
            verifyCalls += 1
            return verifyOutcome
        }

        override fun createTrashRequest(uris: List<String>): IntentSender = error("not used by this fake")

        override suspend fun release(
            candidates: List<CleanupCandidate>,
            planBinding: VerifyBinding,
            shouldContinue: () -> Boolean,
            onProgress: (index: Int, batchCount: Int, batchSize: Int, total: Int) -> Unit,
        ): TrashRunResult {
            lastPlanBinding = planBinding
            lastShouldContinue = shouldContinue
            releaseGate?.await()
            releaseCompleted = true
            return releaseAfterGate(candidates)
        }
    }

    @Test
    fun `inv1 switches retention and favorites in memory with zero rescan zero hello and never returns to loading`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val pageScope = CoroutineScope(SupervisorJob() + dispatcher)
        val settleScope = CoroutineScope(SupervisorJob() + dispatcher)
        val session = FakeSession(now, testBinding)
        session.pool = CleanupLocalPool(
            eligibleCandidates = listOf(
                candidate(id = 1, bytes = 1_000L, ageDays = 3L, isFavorite = false),
                candidate(id = 2, bytes = 2_000L, ageDays = 15L, isFavorite = false),
                candidate(id = 3, bytes = 4_000L, ageDays = 45L, isFavorite = true),
                candidate(id = 4, bytes = 8_000L, ageDays = 120L, isFavorite = false),
            ),
            capturedAtMs = now,
        )
        val controller = CleanupController(session, pageScope, settlementScope = settleScope)

        controller.load()
        advanceUntilIdle()

        assertEquals("进页必须仅执行 1 次 L1 批读", 1, session.loadPoolCalls)
        assertEquals("进页扫描严禁发 hello 握手", 0, session.checkCapabilityCalls)

        val initial = controller.state.value as CleanupUiState.Preview
        assertEquals(CleanupRetention.LAST_30, initial.retention)
        assertTrue(initial.protectFavorites)
        assertEquals(listOf(4L), initial.all.map { it.mediaId })
        assertEquals(8_000L, initial.selectedBytes)

        // 记录首次加载后的每一次状态跃迁：切换任何筛选条件绝不可退回 Loading
        val observedAfterLoad = ArrayList<CleanupUiState>()
        val collector = pageScope.launch {
            controller.state.collect { observedAfterLoad += it }
        }
        advanceUntilIdle()
        observedAfterLoad.clear()

        // 0ms 同步切换（不调用 advanceUntilIdle，直接断言 state 已瞬时更新）
        controller.setRetention(CleanupRetention.LAST_7)
        val d7 = controller.state.value as CleanupUiState.Preview
        assertEquals(setOf(2L, 4L), d7.all.map { it.mediaId }.toSet())
        assertEquals(10_000L, d7.selectedBytes)

        controller.setRetention(CleanupRetention.LAST_90)
        val d90 = controller.state.value as CleanupUiState.Preview
        assertEquals(listOf(4L), d90.all.map { it.mediaId })
        assertEquals(8_000L, d90.selectedBytes)

        controller.setRetention(CleanupRetention.ALL)
        val allProtectedFav = controller.state.value as CleanupUiState.Preview
        assertEquals(setOf(1L, 2L, 4L), allProtectedFav.all.map { it.mediaId }.toSet())
        assertEquals(11_000L, allProtectedFav.selectedBytes)

        controller.setProtectFavorites(false)
        val allIncludingFav = controller.state.value as CleanupUiState.Preview
        assertEquals(setOf(1L, 2L, 3L, 4L), allIncludingFav.all.map { it.mediaId }.toSet())
        assertEquals(15_000L, allIncludingFav.selectedBytes)

        advanceUntilIdle()
        assertFalse("切换筛选条件绝不能退回 Loading 状态", observedAfterLoad.any { it is CleanupUiState.Loading })
        assertEquals("切换筛选条件后 L1 批读次数必须恒为 1", 1, session.loadPoolCalls)
        assertEquals("切换筛选条件绝不可发 hello 握手", 0, session.checkCapabilityCalls)
        assertEquals("未点击释放前不得发 verify_present", 0, session.verifyCalls)

        collector.cancel()
        pageScope.cancel()
        settleScope.cancel()
    }

    @Test
    fun `inv1 silent pool refresh updates preview in place without flashing loading`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val pageScope = CoroutineScope(SupervisorJob() + dispatcher)
        val settleScope = CoroutineScope(SupervisorJob() + dispatcher)
        val session = FakeSession(now, testBinding)
        session.pool = CleanupLocalPool(listOf(candidate(1, bytes = 2_000L)), capturedAtMs = now)
        val controller = CleanupController(session, pageScope, settlementScope = settleScope)

        controller.load()
        advanceUntilIdle()
        assertEquals(1, (controller.state.value as CleanupUiState.Preview).all.size)

        val transitions = ArrayList<CleanupUiState>()
        val collector = pageScope.launch { controller.state.collect { transitions += it } }
        advanceUntilIdle()
        transitions.clear()

        // 模拟系统相册新增一张旧已备份图
        session.pool = CleanupLocalPool(
            listOf(candidate(1, bytes = 2_000L), candidate(2, bytes = 3_000L)),
            capturedAtMs = now,
        )
        controller.refreshPoolSilently()
        advanceUntilIdle()

        assertFalse("后台增量刷新不得闪回 Loading", transitions.any { it is CleanupUiState.Loading })
        val updated = controller.state.value as CleanupUiState.Preview
        assertEquals(2, updated.all.size)
        assertEquals(5_000L, updated.selectedBytes)

        collector.cancel()
        pageScope.cancel()
        settleScope.cancel()
    }

    @Test
    fun `inv4 review list toggle selectAll and deselectAll immediately update hero bytes and selection`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val pageScope = CoroutineScope(SupervisorJob() + dispatcher)
        val settleScope = CoroutineScope(SupervisorJob() + dispatcher)
        val session = FakeSession(now, testBinding)
        session.pool = CleanupLocalPool(
            listOf(candidate(1, bytes = 4_000L), candidate(2, bytes = 6_000L)),
            capturedAtMs = now,
        )
        val controller = CleanupController(session, pageScope, settlementScope = settleScope)

        controller.load()
        advanceUntilIdle()
        assertEquals(10_000L, (controller.state.value as CleanupUiState.Preview).selectedBytes)

        controller.toggleSelection(1L)
        val afterToggle = controller.state.value as CleanupUiState.Preview
        assertEquals(setOf(2L), afterToggle.selected)
        assertEquals(6_000L, afterToggle.selectedBytes)

        controller.deselectAll()
        val afterDeselectAll = controller.state.value as CleanupUiState.Preview
        assertTrue(afterDeselectAll.selected.isEmpty())
        assertEquals(0L, afterDeselectAll.selectedBytes)

        controller.selectAll()
        val afterSelectAll = controller.state.value as CleanupUiState.Preview
        assertEquals(setOf(1L, 2L), afterSelectAll.selected)
        assertEquals(10_000L, afterSelectAll.selectedBytes)

        pageScope.cancel()
        settleScope.cancel()
    }

    @Test
    fun `empty state keeps retention and favorite controls so protected candidates can still be released`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val pageScope = CoroutineScope(SupervisorJob() + dispatcher)
        val settleScope = CoroutineScope(SupervisorJob() + dispatcher)
        val session = FakeSession(now, testBinding)
        // 5 天前拍的照片：默认「30 天前」全部被保留 → 空态；切「全部已备份」→ 0ms 瞬时进入预览
        val recentPhoto = candidate(1, ageDays = 5L)
        session.pool = CleanupLocalPool(listOf(recentPhoto), capturedAtMs = now)
        val controller = CleanupController(session, pageScope, settlementScope = settleScope)

        controller.load()
        advanceUntilIdle()
        val empty = controller.state.value as CleanupUiState.Empty
        assertEquals(1, empty.protectedByAge)
        assertEquals(CleanupRetention.DEFAULT, empty.retention)
        assertTrue(empty.protectFavorites)

        // 用户切到「全部已备份」→ 0ms 纯内存投影，不再是被保护项，进入预览继续释放。
        controller.setRetention(CleanupRetention.ALL)
        val preview = controller.state.value as CleanupUiState.Preview
        assertEquals(CleanupRetention.ALL, preview.retention)
        assertEquals(listOf(1L), preview.all.map { it.mediaId })
        assertEquals(1, session.loadPoolCalls)

        pageScope.cancel()
        settleScope.cancel()
    }

    @Test
    fun `dismissing the partial confirmation restores the preview instead of reporting nothing verified`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val pageScope = CoroutineScope(SupervisorJob() + dispatcher)
        val settleScope = CoroutineScope(SupervisorJob() + dispatcher)
        val session = FakeSession(now, testBinding)
        val first = candidate(1)
        val second = candidate(2)
        session.pool = CleanupLocalPool(listOf(first, second), capturedAtMs = now)
        val controller = CleanupController(session, pageScope, settlementScope = settleScope)

        controller.load()
        advanceUntilIdle()
        session.verifyOutcome = VerifyOutcome.Partial(listOf(first), skipped = 1, binding = testBinding)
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
        val session = FakeSession(now, testBinding)
        val first = candidate(1)
        val second = candidate(2)
        session.pool = CleanupLocalPool(listOf(first, second), capturedAtMs = now)
        session.verifyOutcome = VerifyOutcome.Ready(listOf(first, second), binding = testBinding)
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
        val session = FakeSession(now, testBinding)
        val photo = candidate(1)
        session.pool = CleanupLocalPool(listOf(photo), capturedAtMs = now)
        session.verifyOutcome = VerifyOutcome.Ready(listOf(photo), binding = testBinding)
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

    @Test
    fun `inv4 first batch system cancel with zero released stays in preview with cancelled notice and never enters done`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val pageScope = CoroutineScope(SupervisorJob() + dispatcher)
        val settleScope = CoroutineScope(SupervisorJob() + dispatcher)
        val session = FakeSession(now, testBinding)
        val first = candidate(1, bytes = 4_000L)
        val second = candidate(2, bytes = 6_000L)
        session.pool = CleanupLocalPool(listOf(first, second), capturedAtMs = now)
        session.verifyOutcome = VerifyOutcome.Ready(listOf(first), binding = testBinding)
        session.releaseAfterGate = { chosen ->
            TrashRunResult.Cancelled(
                released = emptyList(),
                remaining = chosen,
                cancelledBatch = 1,
                batchCount = 1,
            )
        }
        val controller = CleanupController(session, pageScope, settlementScope = settleScope)

        controller.load()
        advanceUntilIdle()
        controller.toggleSelection(second.mediaId)

        val observed = ArrayList<CleanupUiState>()
        val collector = pageScope.launch { controller.state.collect { observed += it } }
        advanceUntilIdle()
        observed.clear()

        controller.startRelease()
        advanceUntilIdle()

        assertFalse("0 张被移入回收站时绝不可进入 Done 状态", observed.any { it is CleanupUiState.Done })
        val restored = controller.state.value as CleanupUiState.Preview
        assertTrue("应给出轻量已取消提示", restored.cancelledNotice)
        assertFalse(restored.verifying)
        assertEquals("取消后必须保留用户的勾选状态", setOf(first.mediaId), restored.selected)

        controller.dismissCancelledNotice()
        assertFalse((controller.state.value as CleanupUiState.Preview).cancelledNotice)

        collector.cancel()
        pageScope.cancel()
        settleScope.cancel()
    }

    @Test
    fun `inv4 mid-way cancel after partial release enters done with cancelledMidWay flag and zero completed fails`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val pageScope = CoroutineScope(SupervisorJob() + dispatcher)
        val settleScope = CoroutineScope(SupervisorJob() + dispatcher)
        val session = FakeSession(now, testBinding)
        val first = candidate(1, bytes = 4_000L)
        val second = candidate(2, bytes = 6_000L)
        session.pool = CleanupLocalPool(listOf(first, second), capturedAtMs = now)
        session.verifyOutcome = VerifyOutcome.Ready(listOf(first, second), binding = testBinding)
        session.releaseAfterGate = {
            TrashRunResult.Cancelled(
                released = listOf(first),
                remaining = listOf(second),
                cancelledBatch = 2,
                batchCount = 2,
            )
        }
        val controller = CleanupController(session, pageScope, settlementScope = settleScope)

        controller.load()
        advanceUntilIdle()
        controller.startRelease()
        advanceUntilIdle()

        val done = controller.state.value as CleanupUiState.Done
        assertEquals(1, done.releasedCount)
        assertEquals(4_000L, done.releasedBytes)
        assertEquals(1, done.cancelledRemaining)
        assertTrue("多批中途取消必须标记 cancelledMidWay=true", done.cancelledMidWay)

        // 反证：全部被删前跳过（Completed 但 released 为空）绝不进 Done(0 KB)
        session.releaseAfterGate = { TrashRunResult.Completed(released = emptyList(), skipped = listOf(second)) }
        controller.load()
        advanceUntilIdle()
        controller.startRelease()
        advanceUntilIdle()
        val failed = controller.state.value as CleanupUiState.Failed
        assertEquals(CleanupFailure.NOTHING_VERIFIED, failed.failure)

        pageScope.cancel()
        settleScope.cancel()
    }
}
