// #2478 (2478-B)：真实 AndroidX ComponentActivity.activityResultRegistry 与配置变更 Activity 重建宿主所有权测试。
// 验证 TC-CORE-049：
// 1) Activity 重建后旧批次 RESULT_OK 迟到送达 → 准确归属结算且严禁重发系统删除 → 下一批正常完成；
// 2) A 超时(TIMED_OUT_DRAINING) → B 启动(写 B 预登记) → Activity 重建 → A 迟到 RESULT_OK 仅丢弃且
//    绝不清除 B 预登记、绝不重发删除 → B 正常完成；
// 3) 策略 2 (TERMINATE_AND_DRAIN) 配置变更重建终结未知并保留丢弃键隔离迟到回调。
package com.hawkeyexb.ppass.backup.cleanup

import android.app.Activity
import android.content.Intent
import android.content.IntentSender
import android.os.Bundle
import androidx.activity.ComponentActivity
import com.hawkeyexb.ppass.proto.VerifyBinding
import io.mockk.mockk
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * 复用与 `MainActivity` 完全一致的 `ActivityResultRegistryTrashHost(activityResultRegistry)` 挂载/解绑契约，
 * 使用 `ComponentActivity` 自身原生的 `activityResultRegistry` 及原生 `onSaveInstanceState` / `onRestoreInstanceState`，
 * 仅拦截 `startIntentSenderForResult` 记录系统分配的真实 `requestCode` 与发起次数。
 */
internal class TestTrashHostActivity : ComponentActivity() {
    var trashHost: TrashActivityResultHost<IntentSender>? = null
        private set

    val launchedRequestCodes = mutableListOf<Int>()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val host = ActivityResultRegistryTrashHost(activityResultRegistry)
        trashHost = host
        activeCoordinator?.attachHost(host)
    }

    override fun onDestroy() {
        trashHost?.let { host -> activeCoordinator?.detachHost(host) }
        trashHost = null
        super.onDestroy()
    }

    @Deprecated("Deprecated in Java")
    override fun startIntentSenderForResult(
        intent: IntentSender,
        requestCode: Int,
        fillInIntent: Intent?,
        flagsMask: Int,
        flagsValues: Int,
        extraFlags: Int,
    ) {
        launchedRequestCodes += requestCode
    }

    @Deprecated("Deprecated in Java")
    override fun startIntentSenderForResult(
        intent: IntentSender,
        requestCode: Int,
        fillInIntent: Intent?,
        flagsMask: Int,
        flagsValues: Int,
        extraFlags: Int,
        options: Bundle?,
    ) {
        launchedRequestCodes += requestCode
    }

    companion object {
        @Volatile
        var activeCoordinator: TrashLaunchCoordinator<IntentSender>? = null
    }
}

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class MainActivityTrashHostRecreateTest {

    private val binding = VerifyBinding(
        pairingId = "pair-1",
        libraryId = "0123456789abcdef0123456789abcdef",
        daemonInstanceId = "fedcba9876543210fedcba9876543210",
        rootFingerprint = "aa".repeat(32),
    )

    private fun candidate(id: Long) = CleanupCandidate(
        mediaId = id,
        bucketId = 10L,
        uri = "content://media/external/images/media/$id",
        contentHash = id.toString(16).padStart(64, '0'),
        bytes = 4096L,
        sourceVersion = "100:4096",
        protectAnchorMs = 1L,
        takenAtMs = 1L,
        isFavorite = false,
        origin = CleanupOrigin.BACKUP_LEDGER,
        mimeType = "image/jpeg",
    )

    @Test
    fun `recreating activity reattaches in-flight key without relaunching delivers late RESULT_OK and completes next batch`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val seq = AtomicInteger(0)
        val coordinator = TrashLaunchCoordinator<IntentSender>(
            mainDispatcher = dispatcher,
            recreatePolicy = RecreateRecoveryPolicy.REATTACH_IN_FLIGHT,
            idGenerator = { "recreate-${seq.incrementAndGet()}" },
        )
        TestTrashHostActivity.activeCoordinator = coordinator
        try {
            val controller1 = Robolectric.buildActivity(TestTrashHostActivity::class.java).setup()
            val activity1 = controller1.get()

            val journal = InMemoryCleanupTrashJournalStore()
            val released = mutableListOf<List<Long>>()
            val fakeSender = mockk<IntentSender>(relaxed = true)

            fun newExecutor() = CleanupTrashExecutor<IntentSender>(
                sdkInt = 34,
                planBinding = binding,
                verifyBoundBatch = { _, _ -> },
                submit = { fakeSender },
                launch = { batchLaunch ->
                    coordinator.launchAndAwait(
                        batchAttemptId = batchLaunch.batchAttemptId,
                        request = batchLaunch.request,
                        finalHandoffCheck = batchLaunch.finalHandoffCheck,
                        onBeforeLaunchAborted = batchLaunch.onBeforeLaunchAborted,
                    )
                },
                probeTrashedIds = { it.toSet() },
                release = { batch -> released += batch.map { it.mediaId } },
                journal = journal,
                isAttemptActiveInProcess = coordinator::isAttemptInFlight,
                onAttemptSettled = coordinator::finishSettlement,
                nextAttemptId = coordinator::nextBatchAttemptId,
            )

            // 1) 在旧 Activity#1 发起批次 A
            val jobA = async(dispatcher) { newExecutor().run(listOf(candidate(1))) }
            runCurrent()
            assertEquals("批次 A 应向系统恰好发起 1 次删除弹窗", 1, activity1.launchedRequestCodes.size)
            val requestCodeA = activity1.launchedRequestCodes.single()
            assertEquals("recreate-1", journal.load()?.batchAttemptId)

            // 2) 真实配置变更重建：保存 Activity#1 状态 → 销毁 Activity#1 → 用 savedState 创建 Activity#2
            val savedState = Bundle()
            controller1.saveInstanceState(savedState).pause().stop().destroy()

            val controller2 = Robolectric.buildActivity(TestTrashHostActivity::class.java)
                .create(savedState)
                .start()
                .resume()
            val activity2 = controller2.get()
            runCurrent()

            // 重建期间严禁重发系统删除请求！
            assertEquals("配置变更重建严禁重发系统删除", 0, activity2.launchedRequestCodes.size)
            assertFalse("A 尚未收到系统回调，应继续挂起等待", jobA.isCompleted)

            // 3) 旧批次 A 的迟到 RESULT_OK 送达新 Activity#2 原生恢复的 ActivityResultRegistry
            assertTrue(
                "恢复后的 ActivityResultRegistry 必须能按原 requestCodeA 精准派发",
                activity2.activityResultRegistry.dispatchResult(requestCodeA, Activity.RESULT_OK, Intent()),
            )
            runCurrent()

            val resultA = jobA.await() as TrashRunResult.Completed
            assertEquals(1, resultA.systemDeletedCount)
            assertEquals(listOf(listOf(1L)), released)
            assertNull("批次 A 落账后槽位清零", journal.load())

            // 4) 随后在新 Activity#2 启动下一批 B：独立新注册键正常发起并完成结算
            val jobB = async(dispatcher) { newExecutor().run(listOf(candidate(2))) }
            runCurrent()
            assertEquals(1, activity2.launchedRequestCodes.size)
            val requestCodeB = activity2.launchedRequestCodes.single()
            assertTrue(activity2.activityResultRegistry.dispatchResult(requestCodeB, Activity.RESULT_OK, Intent()))
            runCurrent()

            val resultB = jobB.await() as TrashRunResult.Completed
            assertEquals(1, resultB.systemDeletedCount)
            assertEquals(listOf(listOf(1L), listOf(2L)), released)
            assertNull(journal.load())

            controller2.pause().stop().destroy()
        } finally {
            TestTrashHostActivity.activeCoordinator = null
        }
    }

    @Test
    fun `recreating activity preserves draining key so late A RESULT_OK never clears B journal or settles B`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val seq = AtomicInteger(0)
        val drained = mutableListOf<String>()
        val coordinator = TrashLaunchCoordinator<IntentSender>(
            mainDispatcher = dispatcher,
            recreatePolicy = RecreateRecoveryPolicy.REATTACH_IN_FLIGHT,
            idGenerator = { "drain-rec-${seq.incrementAndGet()}" },
            onDrainedLateResult = { regKey, _ -> drained += regKey },
        )
        TestTrashHostActivity.activeCoordinator = coordinator
        try {
            val controller1 = Robolectric.buildActivity(TestTrashHostActivity::class.java).setup()
            val activity1 = controller1.get()
            val journal = InMemoryCleanupTrashJournalStore()
            val released = mutableListOf<List<Long>>()
            val fakeSender = mockk<IntentSender>(relaxed = true)

            fun newExecutor(timeoutMs: Long) = CleanupTrashExecutor<IntentSender>(
                sdkInt = 34,
                planBinding = binding,
                verifyBoundBatch = { _, _ -> },
                submit = { fakeSender },
                launch = { batchLaunch ->
                    coordinator.launchAndAwait(
                        batchAttemptId = batchLaunch.batchAttemptId,
                        request = batchLaunch.request,
                        finalHandoffCheck = batchLaunch.finalHandoffCheck,
                        onBeforeLaunchAborted = batchLaunch.onBeforeLaunchAborted,
                        awaitTimeoutMs = timeoutMs,
                    )
                },
                probeTrashedIds = { it.toSet() },
                release = { batch -> released += batch.map { it.mediaId } },
                journal = journal,
                isAttemptActiveInProcess = coordinator::isAttemptInFlight,
                onAttemptSettled = coordinator::finishSettlement,
                nextAttemptId = coordinator::nextBatchAttemptId,
            )

            // 1) A 超时进入 TIMED_OUT_DRAINING
            val jobA = async(dispatcher) { newExecutor(timeoutMs = 100L).run(listOf(candidate(11))) }
            advanceTimeBy(50L)
            val requestCodeA = activity1.launchedRequestCodes.single()
            advanceTimeBy(100L)
            val resA = jobA.await() as TrashRunResult.Failed
            assertEquals(CleanupFailure.TIMEOUT, (resA.cause as CleanupAbort).failure)

            // 2) 启动 B（写下 B 的 SUBMITTED_UNKNOWN 预登记）
            val jobB = async(dispatcher) { newExecutor(timeoutMs = 5_000L).run(listOf(candidate(22))) }
            runCurrent()
            assertEquals(2, activity1.launchedRequestCodes.size)
            val requestCodeB = activity1.launchedRequestCodes[1]
            assertEquals("drain-rec-2", journal.load()?.batchAttemptId)

            // 3) 触发配置变更重建：新 Activity#2 恢复原生 registry 并同时重挂 draining A 与 in-flight B（0 次重发）
            val savedState = Bundle()
            controller1.saveInstanceState(savedState).pause().stop().destroy()
            val controller2 = Robolectric.buildActivity(TestTrashHostActivity::class.java)
                .create(savedState)
                .start()
                .resume()
            val activity2 = controller2.get()
            runCurrent()
            assertEquals("重建期间严禁重发系统删除", 0, activity2.launchedRequestCodes.size)

            // 4) A 的迟到 RESULT_OK 送达新 Activity#2：仅丢弃注销，绝不清除 B 的预登记、绝不结算 B
            assertTrue(activity2.activityResultRegistry.dispatchResult(requestCodeA, Activity.RESULT_OK, Intent()))
            runCurrent()
            assertEquals(listOf(trashRegKeyFor("drain-rec-1")), drained)
            assertFalse("A 的迟到 RESULT_OK 绝不能完成 B", jobB.isCompleted)
            assertEquals("A 迟到回调绝不能清除 B 的预登记", "drain-rec-2", journal.load()?.batchAttemptId)
            assertTrue(released.isEmpty())

            // 5) B 收到自己 requestCodeB 的 RESULT_OK → 正常落账并清槽
            assertTrue(activity2.activityResultRegistry.dispatchResult(requestCodeB, Activity.RESULT_OK, Intent()))
            runCurrent()
            val resB = jobB.await() as TrashRunResult.Completed
            assertEquals(1, resB.systemDeletedCount)
            assertEquals(listOf(listOf(22L)), released)
            assertNull(journal.load())

            controller2.pause().stop().destroy()
        } finally {
            TestTrashHostActivity.activeCoordinator = null
        }
    }

    @Test
    fun `terminate-and-drain policy ends in-flight A on recreate while keeping key to discard late RESULT_OK`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val seq = AtomicInteger(0)
        val drained = mutableListOf<String>()
        val coordinator = TrashLaunchCoordinator<IntentSender>(
            mainDispatcher = dispatcher,
            recreatePolicy = RecreateRecoveryPolicy.TERMINATE_AND_DRAIN,
            idGenerator = { "term-${seq.incrementAndGet()}" },
            onDrainedLateResult = { regKey, _ -> drained += regKey },
        )
        TestTrashHostActivity.activeCoordinator = coordinator
        try {
            val controller1 = Robolectric.buildActivity(TestTrashHostActivity::class.java).setup()
            val activity1 = controller1.get()
            val journal = InMemoryCleanupTrashJournalStore()
            val released = mutableListOf<List<Long>>()
            val fakeSender = mockk<IntentSender>(relaxed = true)

            fun newExecutor() = CleanupTrashExecutor<IntentSender>(
                sdkInt = 34,
                planBinding = binding,
                verifyBoundBatch = { _, _ -> },
                submit = { fakeSender },
                launch = { batchLaunch ->
                    coordinator.launchAndAwait(
                        batchAttemptId = batchLaunch.batchAttemptId,
                        request = batchLaunch.request,
                        finalHandoffCheck = batchLaunch.finalHandoffCheck,
                        onBeforeLaunchAborted = batchLaunch.onBeforeLaunchAborted,
                    )
                },
                probeTrashedIds = { it.toSet() },
                release = { batch -> released += batch.map { it.mediaId } },
                journal = journal,
                isAttemptActiveInProcess = coordinator::isAttemptInFlight,
                onAttemptSettled = coordinator::finishSettlement,
                nextAttemptId = coordinator::nextBatchAttemptId,
            )

            // 1) Activity#1 发起 A
            val jobA = async(dispatcher) { newExecutor().run(listOf(candidate(31))) }
            runCurrent()
            val requestCodeA = activity1.launchedRequestCodes.single()

            // 2) 配置变更重建：策略 2 立即终结 A 为未知、释放等待锁、保留原键仅丢弃迟到结果且 0 重发
            val savedState = Bundle()
            controller1.saveInstanceState(savedState).pause().stop().destroy()
            val controller2 = Robolectric.buildActivity(TestTrashHostActivity::class.java)
                .create(savedState)
                .start()
                .resume()
            val activity2 = controller2.get()
            runCurrent()

            val resA = jobA.await() as TrashRunResult.Failed
            assertEquals(CleanupFailure.TIMEOUT, (resA.cause as CleanupAbort).failure)
            assertEquals(0, resA.systemDeletedCount)
            assertEquals(0, activity2.launchedRequestCodes.size)

            // 3) 启动 B（写入 B 预登记），再让 A 的迟到 RESULT_OK 送达：仅丢弃，不清 B 预登记
            val jobB = async(dispatcher) { newExecutor().run(listOf(candidate(32))) }
            runCurrent()
            val requestCodeB = activity2.launchedRequestCodes.single()
            assertEquals("term-2", journal.load()?.batchAttemptId)

            assertTrue(activity2.activityResultRegistry.dispatchResult(requestCodeA, Activity.RESULT_OK, Intent()))
            runCurrent()
            assertEquals(listOf(trashRegKeyFor("term-1")), drained)
            assertEquals("term-2", journal.load()?.batchAttemptId)
            assertFalse(jobB.isCompleted)

            // 4) B 收到自身 RESULT_OK 正常落账
            assertTrue(activity2.activityResultRegistry.dispatchResult(requestCodeB, Activity.RESULT_OK, Intent()))
            runCurrent()
            val resB = jobB.await() as TrashRunResult.Completed
            assertEquals(1, resB.systemDeletedCount)
            assertEquals(listOf(listOf(32L)), released)
            assertNull(journal.load())

            controller2.pause().stop().destroy()
        } finally {
            TestTrashHostActivity.activeCoordinator = null
        }
    }
}
