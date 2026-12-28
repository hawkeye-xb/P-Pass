// NativeFlowDeliveryPort 虚拟时间契约测试：订阅重建与取消清理、3 分钟无新字节对账、15s 询问 active 继续等及取消发 suspend。
package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.backup.order.LEGACY_VOLUME
import com.hawkeyexb.ppass.backup.order.MediaDetails
import com.hawkeyexb.ppass.backup.order.MediaSnapshot
import com.hawkeyexb.ppass.proto.FlowCompletionReceipt
import com.hawkeyexb.ppass.proto.FlowFetchRequest
import com.hawkeyexb.ppass.proto.FlowStatusReply
import com.hawkeyexb.ppass.proto.FlowTupleRef
import com.hawkeyexb.ppass.transport.Pairing
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class ARCH13DeliveryPortTest {
    private val hash = "ab".repeat(32)
    private val orderId = 1_790_000_000_123L
    private val pairing = Pairing(daemonNodeId = "d", daemonAddrToken = "unused", storageDeviceName = "desk", pairingId = "e1")

    private inner class Harness(val test: TestScope) {
        var status: () -> TransferStatus = { TransferStatus.InProgress(connected = false, idleForMs = null) }
        val nativeEvents = mutableListOf<String>()
        var onRegister: () -> Unit = {}
        private var nextGen = 0L
        val native = object : NativeIrohBlobsProvider {
            // 导入在准备阶段已完成，端口仅 serve。
            override fun serveLeased(hash: String, importId: Long, expectedEpoch: Long, reservationId: Long): NativeServedLease {
                onRegister()
                return NativeServedLease("ticket", ++nextGen)
            }
            override fun stopLease(leaseGen: Long): Boolean {
                nativeEvents += "stop_lease:$leaseGen"
                return true
            }
            override fun releaseLeaseRetention(leaseGen: Long): Boolean {
                nativeEvents += "release"
                return true
            }
            override fun revoke() {
                nativeEvents += "revoke"
            }
            override fun leaseHealthSnapshot(leaseGen: Long): TransferStatus = status()
        }
        var offerReply = FlowStatusReply(state = "active", taskRunning = true)
        var statusReply: (Long) -> FlowStatusReply = { FlowStatusReply(state = "active", taskRunning = true) }
        val offers = mutableListOf<FlowFetchRequest>()
        val statusCallsAt = mutableListOf<Long>()
        val suspends = mutableListOf<FlowTupleRef>()
        var push: ((String, JsonObject) -> Unit)? = null
        val progress = mutableListOf<Long>()
        val logLines = mutableListOf<String>()
        var subscribeCalls = 0
        var subscribeImpl: suspend (Int, () -> Unit, (String, JsonObject) -> Unit) -> Unit = { _, onConnected, onEvent ->
            push = onEvent
            onConnected()
            awaitCancellation()
        }
        val desktop = object : FlowReceiptClient {
            override suspend fun currentPairingId(): String = "e1"
            override suspend fun offer(request: FlowFetchRequest): FlowStatusReply {
                offers += request
                return offerReply
            }
            override suspend fun status(tuple: FlowTupleRef): FlowStatusReply {
                statusCallsAt += test.testScheduler.currentTime
                return statusReply(test.testScheduler.currentTime)
            }
            override suspend fun suspendFetch(tuple: FlowTupleRef) {
                suspends += tuple
            }
        }
        val port = NativeFlowDeliveryPort(
            bridge = IrohBlobsProviderBridge(native),
            pairing = { pairing },
            desktopFor = { desktop },
            subscribe = { _, onConnected, onEvent -> subscribeImpl(subscribeCalls++, onConnected, onEvent) },
            log = FlowLogger { logLines += it },
            subscriptionRetryDelaysMs = longArrayOf(1_000),
            cancelTuple = { _, _ -> },
            clock = { test.testScheduler.currentTime },
            sideEffects = CoroutineScope(test.coroutineContext + Job()),
        )
        val request = DeliveryRequest(
            orderId,
            PairingId("e1"),
            hash,
            MediaDetails(MediaSnapshot(9, "1:1", 7, 1, LEGACY_VOLUME), "content://media/external/file/9", "IMG_9.jpg", "image/jpeg", 1_000_000, 0),
        )

        fun start() = test.async { port.deliver(request) { progress += it } }

        fun receipt() = FlowCompletionReceipt(
            queueSequence = orderId,
            receiptId = "r1",
            pairingId = "e1",
            leaseToken = leaseTokenFor(orderId),
            contentHash = hash,
        )

        /** 推给**当前活着的**那条订阅；没有活着的订阅 = 这条推送丢了（与桌面 broadcast 无订阅者时一致）。 */
        fun pushEvent(kind: String, extra: Map<String, kotlinx.serialization.json.JsonElement> = emptyMap()) {
            val live = push ?: return
            if (kind == "flow.delivered") statusReply = { FlowStatusReply("completed", receipt()) }
            live(
                kind,
                buildJsonObject {
                    put("queue_sequence", JsonPrimitive(orderId))
                    put("pairing_id", JsonPrimitive("e1"))
                    put("lease_token", JsonPrimitive(leaseTokenFor(orderId)))
                    extra.forEach { (k, v) -> put(k, v) }
                },
            )
        }
    }

    // queue_sequence 与 lease_token 使用 order 行 id；offer 返回终态即当场结账。
    @Test
    fun `the wire tuple is the order id and a terminal offer reply confirms without waiting`() = runTest {
        val h = Harness(this)
        h.offerReply = FlowStatusReply(state = "completed", receipt = h.receipt())
        val outcome = h.start().await()
        assertTrue(outcome is DeliveryOutcome.Confirmed)
        assertEquals(orderId, h.offers.single().queueSequence)
        assertEquals("lease-$orderId", h.offers.single().leaseToken)
        assertEquals(hash, h.offers.single().contentHash)
        assertEquals(listOf("release"), h.nativeEvents)
    }

    // 订阅流中途断连须重建；不重建会导致推送丢失后只能依赖长超时兜底。
    @Test
    fun `DIAG-B a dropped push subscription is rebuilt and the delivered push still resolves the item`() = runTest {
        val h = Harness(this)
        h.status = {
            val t = testScheduler.currentTime
            TransferStatus.InProgress(connected = true, idleForMs = 0, bytesSent = t / 100, byteIdleForMs = 0)
        }
        h.subscribeImpl = { n, onConnected, onEvent ->
            onConnected()
            if (n > 0) {
                h.push = onEvent
                awaitCancellation()
            }
            // n == 0：订阅流直接结束（对端关流 / 连接断了）。
        }
        val job = h.start()
        advanceTimeBy(5_000)
        runCurrent()
        h.pushEvent("flow.delivered", mapOf("receipt" to com.hawkeyexb.ppass.proto.ProtoJson.encodeToJsonElement(FlowCompletionReceipt.serializer(), h.receipt())))
        advanceTimeBy(60_000)
        runCurrent()
        assertTrue("resolved by the rebuilt subscription's push", job.isCompleted)
        assertTrue(job.await() is DeliveryOutcome.Confirmed)
        assertEquals(1, h.statusCallsAt.size)
        assertTrue(h.logLines.toString(), h.logLines.any { it.startsWith("Flow push subscription closed") && it.contains("reason=stream_ended") })
        assertTrue(h.logLines.toString(), h.logLines.any { it.startsWith("Flow push subscription rebuild") })
        assertTrue(h.logLines.toString(), h.logLines.any { it.startsWith("Flow resolved by=status") })
    }

    // 订阅重建循环随本张结束而停止，不得在后台继续重连。
    @Test
    fun `DIAG-B the subscription loop stops with the item and never reconnects in the background`() = runTest {
        val h = Harness(this)
        h.status = { TransferStatus.InProgress(connected = true, idleForMs = 0, bytesSent = 1, byteIdleForMs = 0) }
        // 每条订阅只活 500ms 就被对端关掉——循环一直在重建。
        h.subscribeImpl = { _, onConnected, onEvent ->
            onConnected()
            h.push = onEvent
            try {
                kotlinx.coroutines.delay(500)
            } finally {
                h.push = null
            }
        }
        val job = h.start()
        advanceTimeBy(1_700) // 第二条订阅（1.5s 建立，活到 2.0s）正活着
        runCurrent()
        h.pushEvent("flow.delivered", mapOf("receipt" to com.hawkeyexb.ppass.proto.ProtoJson.encodeToJsonElement(FlowCompletionReceipt.serializer(), h.receipt())))
        advanceTimeBy(1_000)
        runCurrent()
        assertTrue(job.await() is DeliveryOutcome.Confirmed)
        val callsAtEnd = h.subscribeCalls
        advanceTimeBy(120_000)
        runCurrent()
        assertTrue("rebuilt at least once before the push", callsAtEnd >= 2)
        assertEquals("no reconnect after the item finished", callsAtEnd, h.subscribeCalls)
    }

    // 连接仍在但 3 分钟无新字节进展 → 只对账，不停供。
    @Test
    fun `C-10 connected but no new file bytes for three minutes reconciles without disconnecting`() = runTest {
        val h = Harness(this)
        val startedAt = testScheduler.currentTime
        h.status = {
            val idle = testScheduler.currentTime - startedAt
            TransferStatus.InProgress(connected = true, idleForMs = 0, bytesSent = 4096, byteIdleForMs = idle)
        }
        val job = h.start()
        advanceTimeBy(179_000)
        runCurrent()
        assertFalse("still waiting before three minutes", job.isCompleted)
        advanceTimeBy(2_000)
        runCurrent()
        assertFalse(job.isCompleted)
        assertEquals(180_000L, h.statusCallsAt.first())
        assertTrue(h.nativeEvents.isEmpty())
        job.cancel()
    }

    // relay 限流时只要字节仍在前进就不误杀，进度正常上报。
    @Test
    fun `bytes that keep moving are never mistaken for a stall`() = runTest {
        val h = Harness(this)
        h.status = {
            val t = testScheduler.currentTime
            TransferStatus.InProgress(connected = true, idleForMs = 0, bytesSent = t / 1000, byteIdleForMs = t % 1000)
        }
        val job = h.start()
        advanceTimeBy(10 * 60 * 1000L)
        runCurrent()
        assertFalse(job.isCompleted)
        h.pushEvent("flow.delivered", mapOf("receipt" to com.hawkeyexb.ppass.proto.ProtoJson.encodeToJsonElement(FlowCompletionReceipt.serializer(), h.receipt())))
        advanceTimeBy(1_000)
        runCurrent()
        assertTrue(job.await() is DeliveryOutcome.Confirmed)
        assertTrue("progress reported", h.progress.size > 100 && h.progress == h.progress.sorted())
    }

    // 本地传输完成（Completed 不带字节数）时在回执到达前补发满字节进度（避免卡在 99% 误判停滞）。
    @Test
    fun `a locally completed transfer reports full bytes before the receipt arrives`() = runTest {
        val h = Harness(this)
        h.status = {
            if (testScheduler.currentTime < 5_000) {
                TransferStatus.InProgress(connected = true, idleForMs = 0, bytesSent = 700000, byteIdleForMs = 0)
            } else {
                TransferStatus.Completed(hash)
            }
        }
        h.statusReply = { now -> if (now >= 30_000) FlowStatusReply(state = "completed", receipt = h.receipt()) else FlowStatusReply(state = "active", taskRunning = true) }
        val job = h.start()
        advanceTimeBy(10_000)
        runCurrent()
        assertFalse("回执还没到", job.isCompleted)
        assertEquals(listOf(700_000L, 1_000_000L), h.progress)
        advanceTimeBy(60_000)
        runCurrent()
        assertTrue(job.await() is DeliveryOutcome.Confirmed)
        assertEquals("只报一次满", listOf(700_000L, 1_000_000L), h.progress)
    }

    // 15 秒无首字节去问桌面：回 active 继续等，不判失败。
    @Test
    fun `C-11 no first byte for fifteen seconds asks the desktop and keeps waiting while it says active`() = runTest {
        val h = Harness(this)
        h.status = { TransferStatus.InProgress(true, 0, bytesSent = 0) }
        h.statusReply = { now -> if (now >= 60_000) FlowStatusReply(state = "completed", receipt = h.receipt()) else FlowStatusReply(state = "active", taskRunning = true) }
        val job = h.start()
        advanceTimeBy(14_000)
        runCurrent()
        assertEquals("no status call before 15s", 0, h.statusCallsAt.size)
        advanceTimeBy(3_000)
        runCurrent()
        assertTrue("asked the desktop after 15s", h.statusCallsAt.isNotEmpty())
        assertFalse(job.isCompleted)
        advanceTimeBy(60_000)
        runCurrent()
        assertTrue(job.await() is DeliveryOutcome.Confirmed)
    }

    @Test
    fun `failed push only accelerates status and cannot override a receipt`() = runTest {
        val h = Harness(this)
        h.status = { TransferStatus.InProgress(true, 0, 1) }
        h.statusReply = { FlowStatusReply("completed", h.receipt()) }
        val job = h.start()
        runCurrent()
        h.pushEvent("flow.failed", mapOf("reason" to JsonPrimitive("storage_full")))
        advanceTimeBy(1_000)
        assertTrue(job.isCompleted && job.await() is DeliveryOutcome.Confirmed)
        assertEquals(1, h.statusCallsAt.size)
        assertEquals(listOf("release"), h.nativeEvents)
    }

    @Test
    fun `exceptions are classified - a reachable rejection is not a path failure`() {
        assertEquals(DeliveryOutcome.PairingLost, classifyDeliveryFailure(DesktopRejectedException("not_paired", "flow.offer")))
        assertEquals(DeliveryOutcome.ItemFailure("rejected:err.grant_mismatch"), classifyDeliveryFailure(DesktopRejectedException("err.grant_mismatch", "flow.offer")))
        assertEquals(DeliveryOutcome.PathFailure("network:IOException"), classifyDeliveryFailure(java.io.IOException("reset")))
        assertEquals(DeliveryOutcome.PeerFailure(PeerFailureKind.STORAGE_ERROR, "storage_failed"), classifyDeliveryFailure(FlowPushedFailureException("storage_failed")))
    }

    // 被取消（暂停/FGS 收回）→ 停原生传输、发 suspend、抛出取消。
    @Test
    fun `cancelling a waiting delivery stops the native fetch and tells the desktop`() = runTest {
        val h = Harness(this)
        val job = h.start()
        advanceTimeBy(5_000)
        runCurrent()
        job.cancel()
        runCurrent()
        assertTrue(job.isCancelled)
        assertTrue(h.nativeEvents.contains("stop_lease:1"))
        assertFalse("pause 不得调用 revoke", h.nativeEvents.contains("revoke"))
        assertEquals(1, h.suspends.size)
    }

    // 暂停发生在大文件 serve 期间 → serve 返回后不再 offer。
    // 反证：删掉 serve 之后的 ensureActive 检查 → offers = 1，红。
    @Test
    fun `a pause during a long serve never reaches offer`() = runTest {
        val h = Harness(this)
        lateinit var job: kotlinx.coroutines.Deferred<DeliveryOutcome>
        h.onRegister = { job.cancel() }
        job = h.start()
        runCurrent()
        assertTrue(job.isCancelled)
        assertEquals(0, h.offers.size)
        assertTrue(h.nativeEvents.contains("stop_lease:1"))
        assertFalse("pause 不得调用 revoke", h.nativeEvents.contains("revoke"))
    }

    @Test
    fun `unsupported polls, positive offsets without idle start independent budget and wake resets anchor`() {
        val monitor = FlowReconciliation()
        val old = TransferStatus.InProgress(true, 0)
        assertTrue(monitor.needsStatus(old, 0))
        assertTrue(monitor.needsStatus(old, 200_000))
        val first = old.copy(bytesSent = 0)
        assertFalse(monitor.needsStatus(first, 201_000))
        assertTrue(monitor.needsStatus(first, 216_000))
        val moving = first.copy(bytesSent = 1)
        assertFalse(monitor.needsStatus(moving, 216_500))
        for (i in 1L..20L) assertFalse(monitor.needsStatus(moving.copy(bytesSent = i + 1), 216_500 + i * 10_000))
        val stalled = moving.copy(bytesSent = 21, byteIdleForMs = 300_000)
        assertFalse(monitor.needsStatus(stalled, 716_500))
        for (i in 1L..17L) assertFalse(monitor.needsStatus(stalled, 716_500 + i * 10_000))
        assertTrue(monitor.needsStatus(stalled, 896_500))
        assertTrue(monitor.needsStatus(TransferStatus.Completed(hash), 897_000))
        assertTrue(monitor.needsStatus(moving.copy(bytesSent = 99), 897_500))
    }

    @Test
    fun `same tuple shares a single in flight RPC even when a waiter cancels`() = runTest {
        val h = Harness(this)
        val calls = FlowStatusFlights(this)
        val tuple = FlowTupleRef(orderId, "e1", leaseTokenFor(orderId))
        val reply = kotlinx.coroutines.CompletableDeferred<FlowStatusReply>()
        val desktop = object : FlowReceiptClient by h.desktop {
            override suspend fun status(tuple: FlowTupleRef): FlowStatusReply {
                h.statusCallsAt += testScheduler.currentTime
                return reply.await()
            }
        }
        val jobs = List(5) { async { calls.query(desktop, tuple) } }
        runCurrent()
        jobs.first().cancel()
        reply.complete(FlowStatusReply("completed", h.receipt()))
        jobs.drop(1).forEach { assertEquals(h.receipt(), it.await().receipt) }
        assertEquals(1, h.statusCallsAt.size)
    }
}
