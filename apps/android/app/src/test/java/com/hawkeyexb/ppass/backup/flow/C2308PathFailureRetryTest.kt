// #2308：Android FlowEngine PathFailure 同轮有限短重试（INV-1..5）契约测试（全部在协程虚拟时间中确定性运行）。
package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.backup.picked.NewPicked
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class C2308PathFailureRetryTest {

    // INV-1：同轮内 PathFailure 在条件满足、FGS 有效、未暂停时最多做 2 次短退避原地重试（2s / 4s），
    // 重试成功则同轮无缝继续，不重申 FGS、不重置 doneThisRound、不排探测梯。
    @Test
    fun `path failure retries up to twice in same round and preserves doneThisRound`() = runTest {
        val rig = Rig(this)
        rig.settle()
        val observedViews = mutableListOf<EngineView>()
        val viewJob = rig.scope.launch(start = CoroutineStart.UNDISPATCHED) {
            rig.engine.view.collect { observedViews += it }
        }
        rig.photo(1, generation = 1)
        rig.photo(2, generation = 2)
        rig.photo(3, generation = 3)
        rig.delivery.script += { FakeDelivery.confirmed(it) }
        rig.delivery.script += { DeliveryOutcome.PathFailure("fetch_failed") }
        rig.delivery.script += { DeliveryOutcome.PathFailure("byte_stall") }
        rig.delivery.script += { FakeDelivery.confirmed(it) }
        rig.delivery.script += { DeliveryOutcome.PathFailure("network:IOException") }
        rig.delivery.script += { FakeDelivery.confirmed(it) }

        rig.trigger()

        assertEquals(1, rig.foreground.acquires)
        assertEquals(listOf(2_000L, 4_000L, 2_000L), rig.sleeps)
        assertEquals(listOf(1L, 2L, 2L, 2L, 3L, 3L), rig.delivery.deliveredMediaIds)
        for (id in 1L..3L) {
            assertEquals(OrderState.CONFIRMED, rig.state(id))
            assertEquals(0, rig.store.currentForMedia(id)!!.attempts)
        }
        val finalView = rig.engine.view.value
        assertEquals(GlobalState.IDLE, finalView.state)
        assertEquals(3, finalView.doneThisRound)
        assertEquals(0, finalView.pending)
        assertEquals(0, rig.scheduler.unreachableProbes)
        assertFalse("同轮吸收瞬断不得掉入 WAITING", observedViews.any { it.state == GlobalState.WAITING })
        val doneHistory = observedViews.map { it.doneThisRound }
        assertTrue(1 in doneHistory && 2 in doneHistory && 3 in doneHistory)
        for (i in 1 until doneHistory.size) {
            assertTrue("同轮内 doneThisRound 不得归零", doneHistory[i] >= doneHistory[i - 1])
        }

        val audits = rig.store.pendingAudit(50)
        val itemConfirmed = audits.filter { it.kind == AuditKinds.ITEM_CONFIRMED }
        val roundFinished = audits.filter { it.kind == AuditKinds.ROUND_FINISHED }
        assertEquals(3, itemConfirmed.size)
        assertEquals(1, roundFinished.size)
        val roundId = roundFinished.single().roundId
        assertTrue(itemConfirmed.all { it.roundId == roundId })
        assertEquals(mapOf("confirmed" to "3"), roundFinished.single().payload)

        viewJob.cancel()
        rig.close()
    }

    // INV-1：手选队列走统一传输链时同样适用同轮有限短重试，不退轮不重申 FGS。
    @Test
    fun `picked path failure retries in round without resetting session`() = runTest {
        val rig = Rig(this)
        rig.picked.addBatch(
            listOf(
                NewPicked("content://picker/1", "a.jpg", "image/jpeg", 10L, 1_700_000_000_000L),
                NewPicked("content://picker/2", "b.jpg", "image/jpeg", 10L, 1_700_000_000_000L),
            ),
        )
        rig.delivery.script += { DeliveryOutcome.PathFailure("fetch_failed") }
        rig.delivery.script += { FakeDelivery.confirmed(it) }
        rig.delivery.script += { FakeDelivery.confirmed(it) }

        rig.trigger(TriggerReason.PICKED_ADDED)

        assertEquals(1, rig.foreground.acquires)
        assertEquals(listOf(2_000L), rig.sleeps)
        assertEquals(3, rig.delivery.requests.size)
        val summary = rig.picked.summary()!!
        assertEquals(2, summary.delivered)
        assertEquals(0, summary.failed)
        assertEquals(0, summary.open)
        assertEquals(GlobalState.IDLE, rig.engine.view.value.state)
        rig.close()
    }

    // INV-2：短重试耗尽（初试 + 2 次短重试仍失败）如实退轮进入 WAITING/DESKTOP_UNREACHABLE 并排探测梯，不无限自旋。
    @Test
    fun `exhausted path failure retries exit to desktop unreachable with probe ladder`() = runTest {
        val rig = Rig(this)
        rig.photo(1, generation = 1)
        repeat(4) { rig.delivery.script += { DeliveryOutcome.PathFailure("fetch_failed") } }

        rig.trigger()

        assertEquals(3, rig.delivery.requests.size)
        assertEquals(listOf(2_000L, 4_000L), rig.sleeps)
        assertEquals(OrderState.TRANSFERRING, rig.state(1))
        assertEquals(0, rig.store.currentForMedia(1)!!.attempts)
        assertEquals(GlobalState.WAITING, rig.engine.view.value.state)
        assertEquals(WaitReason.DESKTOP_UNREACHABLE, rig.engine.view.value.waitReason)
        assertEquals(1, rig.scheduler.unreachableProbes)
        assertEquals(1, rig.foreground.releases)
        rig.close()
    }

    // INV-2：无网或仅 Wi-Fi 条件不满足（返回前已失满足、退避期间 onNetworkLost、退避期间切蜂窝）立即退出，不等待退避。
    @Test
    fun `unmet network condition aborts path failure retry immediately without spinning`() = runTest {
        // 子场景 A：仅 Wi-Fi 在第 1 次失败时已不满足 → 0 次退避、0 次重试、立即等待 WIFI
        run {
            val rig = Rig(this)
            rig.photo(1, generation = 1)
            rig.conditions = Conditions(wifiOnly = true, onUnmetered = true)
            rig.delivery.script += {
                rig.conditions = Conditions(wifiOnly = true, onUnmetered = false)
                DeliveryOutcome.PathFailure("network:IOException")
            }

            rig.trigger()

            assertEquals(1, rig.delivery.requests.size)
            assertTrue(rig.sleeps.isEmpty())
            assertEquals(WaitReason.WIFI, rig.engine.view.value.waitReason)
            assertEquals(listOf(WaitReason.WIFI), rig.scheduler.constraintWakes)
            rig.close()
        }

        // 子场景 B：退避等待期间收到 onNetworkLost() → 在虚拟时间到 2s 前立即打断、退回 DESKTOP_UNREACHABLE
        run {
            val rig = Rig(this)
            rig.settle()
            val t0 = testScheduler.currentTime
            val p = rig.photo(1, generation = 1)
            rig.delivery.script += { DeliveryOutcome.PathFailure("fetch_failed") }

            rig.engine.trigger(TriggerReason.MEDIA_CHANGE)
            testScheduler.runCurrent()
            assertEquals(listOf(2_000L), rig.sleeps)

            rig.engine.onNetworkLost()
            rig.settle()

            assertTrue("onNetworkLost 必须在 2s 退避到期前秒断", testScheduler.currentTime - t0 < 2_000L)
            assertEquals(1, rig.delivery.requests.size)
            assertEquals(OrderState.TRANSFERRING, rig.state(1))
            assertEquals(WaitReason.DESKTOP_UNREACHABLE, rig.engine.view.value.waitReason)
            assertEquals(1, rig.scheduler.unreachableProbes)
            assertEquals(1, rig.foreground.releases)
            assertTrue(p.hash in rig.importer.released)
            rig.close()
        }

        // 子场景 C：退避等待期间切蜂窝触发 onNetworkChanged() → 在虚拟时间到 2s 前立即打断、退回 WIFI
        run {
            val rig = Rig(this)
            rig.settle()
            val t0 = testScheduler.currentTime
            val p = rig.photo(1, generation = 1)
            rig.conditions = Conditions(wifiOnly = true, onUnmetered = true)
            rig.delivery.script += { DeliveryOutcome.PathFailure("fetch_failed") }

            rig.engine.trigger(TriggerReason.MEDIA_CHANGE)
            testScheduler.runCurrent()
            assertEquals(listOf(2_000L), rig.sleeps)

            rig.conditions = Conditions(wifiOnly = true, onUnmetered = false)
            rig.engine.onNetworkChanged()
            rig.settle()

            assertTrue("仅 Wi-Fi 断失必须在 2s 退避到期前秒断", testScheduler.currentTime - t0 < 2_000L)
            assertEquals(1, rig.delivery.requests.size)
            assertEquals(WaitReason.WIFI, rig.engine.view.value.waitReason)
            assertEquals(listOf(WaitReason.WIFI), rig.scheduler.constraintWakes)
            assertTrue(p.hash in rig.importer.released)
            rig.close()
        }
    }

    // INV-3：短退避等待期间用户手动 pause() → 立即打断等待，写 paused=true，后续任何后台触发绝不静默重连。
    @Test
    fun `pause during path failure backoff interrupts immediately and blocks silent background reconnect`() = runTest {
        val rig = Rig(this)
        rig.settle()
        val t0 = testScheduler.currentTime
        val p = rig.photo(1, generation = 1)
        rig.delivery.script += { DeliveryOutcome.PathFailure("fetch_failed") }

        rig.engine.trigger(TriggerReason.MEDIA_CHANGE)
        testScheduler.runCurrent()
        assertEquals(listOf(2_000L), rig.sleeps)

        val pauseJob = rig.engine.pause()
        rig.settle()
        assertTrue(pauseJob.await())
        assertTrue("pause 必须在 2s 退避到期前秒断", testScheduler.currentTime - t0 < 2_000L)
        assertTrue(rig.control.paused())
        assertEquals(GlobalState.PAUSED, rig.engine.view.value.state)
        assertEquals(1, rig.delivery.requests.size)
        assertEquals(OrderState.TRANSFERRING, rig.state(1))
        assertTrue(p.hash in rig.importer.released)

        for (trigger in listOf(TriggerReason.NETWORK_CHANGE, TriggerReason.MEDIA_CHANGE, TriggerReason.PERIODIC, TriggerReason.UNREACHABLE_PROBE)) {
            rig.trigger(trigger)
        }
        assertEquals(1, rig.delivery.requests.size)
        assertEquals(1, rig.foreground.acquires)
        rig.close()
    }

    // INV-3：短退避等待期间 FGS 被系统收走（onForegroundLost）→ 立即打断等待、退回 FGS_BLOCKED、绝不写 paused=true。
    @Test
    fun `foreground lease lost during path failure backoff stops immediately without pausing`() = runTest {
        val rig = Rig(this)
        rig.settle()
        val t0 = testScheduler.currentTime
        val p = rig.photo(1, generation = 1)
        rig.delivery.script += { DeliveryOutcome.PathFailure("fetch_failed") }

        rig.engine.trigger(TriggerReason.MEDIA_CHANGE)
        testScheduler.runCurrent()
        assertEquals(listOf(2_000L), rig.sleeps)

        rig.engine.onForegroundLost(FgsBlockReason.BUDGET_EXHAUSTED)
        rig.settle()

        assertTrue("租约收回必须在 2s 退避到期前秒断", testScheduler.currentTime - t0 < 2_000L)
        assertFalse("系统收走 FGS 严禁写入 paused=true", rig.control.paused())
        assertEquals(GlobalState.WAITING, rig.engine.view.value.state)
        assertEquals(WaitReason.FGS_BLOCKED, rig.engine.view.value.waitReason)
        assertEquals(1, rig.delivery.requests.size)
        assertTrue(p.hash in rig.importer.released)
        rig.close()
    }

    // INV-3：短退避等待期间协程作用域被取消 → 立即中止并释放导入与 FGS。
    @Test
    fun `coroutine cancellation during path failure backoff aborts immediately and releases import`() = runTest {
        val rig = Rig(this)
        rig.settle()
        val t0 = testScheduler.currentTime
        val p = rig.photo(1, generation = 1)
        rig.delivery.script += { DeliveryOutcome.PathFailure("fetch_failed") }

        rig.engine.trigger(TriggerReason.MEDIA_CHANGE)
        testScheduler.runCurrent()
        assertEquals(listOf(2_000L), rig.sleeps)

        rig.scope.cancel()
        rig.settle()

        assertTrue("取消必须在 2s 退避到期前秒断", testScheduler.currentTime - t0 < 2_000L)
        assertEquals(1, rig.delivery.requests.size)
        assertTrue(p.hash in rig.importer.released)
        assertEquals(1, rig.foreground.releases)
    }

    // INV-4：短重试耗尽退轮后，下一轮重新开跑必须保持 doneThisRound = 0 既有设计不变。
    @Test
    fun `new round after exhausted path failure resets doneThisRound to zero`() = runTest {
        val rig = Rig(this)
        rig.photo(1, generation = 1)
        rig.photo(2, generation = 2)
        rig.delivery.script += { FakeDelivery.confirmed(it) }
        rig.delivery.script += { DeliveryOutcome.PathFailure("fetch_failed") }
        rig.delivery.script += { DeliveryOutcome.PathFailure("fetch_failed") }
        rig.delivery.script += { DeliveryOutcome.PathFailure("fetch_failed") }
        rig.delivery.script += { FakeDelivery.confirmed(it) }

        rig.trigger()
        assertEquals(WaitReason.DESKTOP_UNREACHABLE, rig.engine.view.value.waitReason)
        assertEquals(1, rig.engine.view.value.doneThisRound)

        rig.trigger(TriggerReason.DESKTOP_REACHABLE)
        assertEquals(2, rig.foreground.acquires)
        assertEquals(GlobalState.IDLE, rig.engine.view.value.state)
        assertEquals("新开轮次必须从 0 重新计数", 1, rig.engine.view.value.doneThisRound)
        assertEquals(OrderState.CONFIRMED, rig.state(1))
        assertEquals(OrderState.CONFIRMED, rig.state(2))
        rig.close()
    }

    // INV-5：每次同轮 PathFailure 短重试必须写出结构化可观测日志（orderId、尝试序号、原因、退避时长）且不泄露文件名。
    @Test
    fun `path failure retry emits structured observability logs`() = runTest {
        val rig = Rig(this)
        rig.photo(1, generation = 1)
        rig.delivery.script += { DeliveryOutcome.PathFailure("fetch_failed") }
        rig.delivery.script += { DeliveryOutcome.PathFailure("byte_stall") }
        rig.delivery.script += { FakeDelivery.confirmed(it) }

        rig.trigger()

        val orderId = rig.store.currentForMedia(1)!!.id
        val retryLogs = rig.logs.filter { it.contains("flow path_failure retry:") }
        assertEquals(2, retryLogs.size)
        assertTrue(retryLogs[0].contains("orderId=$orderId"))
        assertTrue(retryLogs[0].contains("attempt=1/2"))
        assertTrue(retryLogs[0].contains("reason=fetch_failed"))
        assertTrue(retryLogs[0].contains("backoffMs=2000"))

        assertTrue(retryLogs[1].contains("orderId=$orderId"))
        assertTrue(retryLogs[1].contains("attempt=2/2"))
        assertTrue(retryLogs[1].contains("reason=byte_stall"))
        assertTrue(retryLogs[1].contains("backoffMs=4000"))
        assertTrue(retryLogs.all { "photo-1" !in it && "IMG" !in it })
        rig.close()
    }

    // 边界守护：pairing_changed 与进入退避前租约已失均不做同轮短重试。
    @Test
    fun `pairing changed path failure or lost foreground lease before backoff does not retry`() = runTest {
        run {
            val rig = Rig(this)
            rig.photo(1, generation = 1)
            rig.delivery.script += { DeliveryOutcome.PathFailure("pairing_changed") }

            rig.trigger()

            assertEquals(1, rig.delivery.requests.size)
            assertTrue(rig.sleeps.isEmpty())
            rig.close()
        }

        run {
            val rig = Rig(this)
            rig.photo(1, generation = 1)
            rig.delivery.script += {
                rig.foreground.held = false
                DeliveryOutcome.PathFailure("fetch_failed")
            }

            rig.trigger()

            assertEquals(1, rig.delivery.requests.size)
            assertTrue(rig.sleeps.isEmpty())
            assertEquals(WaitReason.FGS_BLOCKED, rig.engine.view.value.waitReason)
            rig.close()
        }
    }
}
