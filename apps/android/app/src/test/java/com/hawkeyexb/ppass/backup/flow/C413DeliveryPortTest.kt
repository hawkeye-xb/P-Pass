// NativeFlowDeliveryPort 契约测试：取消发 flow.suspend（有界）、每轮一条推送订阅、offer 带 size_bytes、错误分类与 hello 健康解析。
package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.backup.order.LEGACY_VOLUME
import com.hawkeyexb.ppass.backup.order.MediaDetails
import com.hawkeyexb.ppass.backup.order.MediaSnapshot
import com.hawkeyexb.ppass.proto.FlowCompletionReceipt
import com.hawkeyexb.ppass.proto.FlowFetchRequest
import com.hawkeyexb.ppass.proto.FlowStatusReply
import com.hawkeyexb.ppass.proto.FlowTupleRef
import com.hawkeyexb.ppass.proto.Hello
import com.hawkeyexb.ppass.proto.ProtoJson
import com.hawkeyexb.ppass.transport.Pairing
import java.io.File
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
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class C413DeliveryPortTest {
    private val hash = "cd".repeat(32)
    private val pairing = Pairing(daemonNodeId = "d", daemonAddrToken = "unused", storageDeviceName = "desk", pairingId = "e1")

    private inner class Harness(val test: TestScope) {
        val nativeEvents = mutableListOf<String>()
        private var nextGen = 0L
        var imported = true
        val cancels = mutableListOf<FlowTupleRef>()
        private val source = ByteArray(4_321) { it.toByte() }
        fun readMissingRange(ticket: String, offset: Int): ByteArray {
            check(ticket == "ticket" && imported && nativeEvents.isEmpty()) { "NotImported" }
            return source.copyOfRange(offset, source.size)
        }
        val native = object : NativeIrohBlobsProvider {
            override fun serveLeased(hash: String, importId: Long, expectedEpoch: Long, reservationId: Long): NativeServedLease =
                NativeServedLease("ticket", ++nextGen)
            override fun stopLease(leaseGen: Long): Boolean {
                nativeEvents += "stop_lease:$leaseGen"
                return true
            }
            override fun releaseLeaseRetention(leaseGen: Long): Boolean {
                nativeEvents += "release"
                return true
            }
            override fun releaseImport(hash: String, importId: Long): Boolean {
                imported = false
                return true
            }
            override fun revoke() {
                nativeEvents += "revoke"
            }
            override fun leaseHealthSnapshot(leaseGen: Long): TransferStatus = localStatus()
        }
        var localStatus: () -> TransferStatus = { TransferStatus.InProgress(connected = true, idleForMs = 0, bytesSent = 1, byteIdleForMs = 0) }
        var statusImpl: suspend (FlowTupleRef) -> FlowStatusReply = { FlowStatusReply(state = "active", taskRunning = true) }
        val statusCalls = mutableListOf<Long>()
        var subscribeImpl: (suspend (Int, () -> Unit) -> Unit)? = null
        var offerReply: (FlowFetchRequest) -> FlowStatusReply = { FlowStatusReply(state = "active", taskRunning = true) }
        var offerFailure: Throwable? = null
        val offers = mutableListOf<FlowFetchRequest>()
        val suspends = mutableListOf<FlowTupleRef>()
        var suspendImpl: suspend (FlowTupleRef) -> Unit = { suspends += it }
        var push: ((String, JsonObject) -> Unit)? = null
        var subscribeCalls = 0
        var connectDelayMs = 0L
        val desktop = object : FlowReceiptClient {
            override suspend fun currentPairingId(): String = "e1"
            override suspend fun offer(request: FlowFetchRequest): FlowStatusReply {
                offers += request
                offerFailure?.let { throw it }
                return offerReply(request)
            }
            override suspend fun status(tuple: FlowTupleRef): FlowStatusReply {
                statusCalls += test.testScheduler.currentTime
                return statusImpl(tuple)
            }
            override suspend fun suspendFetch(tuple: FlowTupleRef) = suspendImpl(tuple)
        }
        val port = NativeFlowDeliveryPort(
            bridge = IrohBlobsProviderBridge(native),
            pairing = { pairing },
            desktopFor = { desktop },
            subscribe = { _, onConnected, onEvent ->
                val n = subscribeCalls++
                push = onEvent
                val impl = subscribeImpl
                if (impl != null) {
                    impl(n, onConnected)
                } else {
                    kotlinx.coroutines.delay(connectDelayMs)
                    onConnected()
                    awaitCancellation()
                }
            },
            cancelTuple = { _, tuple -> cancels += tuple },
            clock = { test.testScheduler.currentTime },
            sideEffects = CoroutineScope(test.coroutineContext + Job()),
            subscriptionRetryDelaysMs = longArrayOf(1_000),
        )

        fun request(orderId: Long) = DeliveryRequest(
            orderId,
            PairingId("e1"),
            hash,
            MediaDetails(MediaSnapshot(9, "1:1", 7, 1, LEGACY_VOLUME), "content://media/external/file/9", "IMG_9.jpg", "image/jpeg", 4_321, 0),
        )

        fun receipt(orderId: Long) = FlowCompletionReceipt(orderId, "r$orderId", "e1", leaseTokenFor(orderId), hash)

        fun pushDelivered(orderId: Long) {
            statusImpl = { FlowStatusReply("completed", receipt(orderId)) }
            push!!(
                "flow.delivered",
                buildJsonObject {
                    put("queue_sequence", JsonPrimitive(orderId))
                    put("pairing_id", JsonPrimitive("e1"))
                    put("lease_token", JsonPrimitive(leaseTokenFor(orderId)))
                    put("receipt", ProtoJson.encodeToJsonElement(FlowCompletionReceipt.serializer(), receipt(orderId)))
                },
            )
        }
    }

    // 暂停 / FGS 被收 / 断网 = 协程取消 → flow.suspend，绝不 flow.cancel。
    // 反证：取消分支不调 suspendFetch（或改回发 flow.cancel）→ suspends 为空，红。
    @Test
    fun `cancelling a delivery suspends the desktop fetch instead of cancelling it`() = runTest {
        val h = Harness(this)
        val job = async { h.port.deliver(h.request(1)) {} }
        advanceTimeBy(3_000)
        runCurrent()
        job.cancel()
        runCurrent()
        assertTrue(job.isCancelled)
        assertEquals(listOf(FlowTupleRef(1, "e1", leaseTokenFor(1))), h.suspends)
        assertTrue(h.nativeEvents.contains("stop_lease:1"))
        assertTrue("pause 不得调用 revoke", !h.nativeEvents.contains("revoke"))
    }

    // flow.suspend 有界：桌面不回（DaemonClient 的阻塞 FFI 可能卡 15 秒），暂停也要在约 3 秒内完成。
    // 反证：把 boundedControlCall 换成直接 await 调用 → 取消永远完成不了，job 不结束，红。
    @Test
    fun `a desktop that never answers flow suspend cannot hold the pause longer than the bound`() = runTest {
        val h = Harness(this)
        h.suspendImpl = { awaitCancellation() }
        val job = async { h.port.deliver(h.request(1)) {} }
        advanceTimeBy(3_000)
        runCurrent()
        job.cancel()
        runCurrent()
        assertTrue("still waiting for the bounded suspend", !job.isCompleted)
        advanceTimeBy(CONTROL_CALL_TIMEOUT_MS + 1)
        runCurrent()
        assertTrue(job.isCancelled)
    }

    // 一轮一条订阅：同一个 session 里传两张，只订阅一次；首张 offer 前等订阅就绪。
    // 反证：deliver 每张自己开订阅（原先的 waitForCompletion 里 launch keepSubscribed）→ subscribeCalls = 2，红。
    @Test
    fun `one push subscription serves a whole round and the first offer waits for it`() = runTest {
        val h = Harness(this)
        h.connectDelayMs = 1_500
        val outcomes = mutableListOf<DeliveryOutcome>()
        val round = async {
            h.port.session {
                outcomes += h.port.deliver(h.request(1)) {}
                outcomes += h.port.deliver(h.request(2)) {}
            }
        }
        advanceTimeBy(1_000)
        runCurrent()
        assertEquals("first offer waits for the subscription", 0, h.offers.size)
        advanceTimeBy(1_000)
        runCurrent()
        assertEquals(1, h.offers.size)
        h.pushDelivered(1)
        advanceTimeBy(1_000)
        runCurrent()
        assertEquals("second offer does not wait again", 2, h.offers.size)
        h.pushDelivered(1) // 上一张的迟到推送：按 tuple 过滤掉
        advanceTimeBy(1_000)
        runCurrent()
        assertEquals(1, outcomes.size)
        h.pushDelivered(2)
        advanceTimeBy(1_000)
        runCurrent()
        round.await()
        assertEquals(listOf(1L, 2L), outcomes.map { (it as DeliveryOutcome.Confirmed).receipt.queueSequence })
        assertEquals(1, h.subscribeCalls)
    }

    // 桌面按 size_bytes 预检剩余空间（契约 §5）。
    @Test
    fun `the offer carries the item size`() = runTest {
        val h = Harness(this)
        h.offerReply = { FlowStatusReply(state = "completed", receipt = h.receipt(it.queueSequence)) }
        assertTrue(h.port.deliver(h.request(1)) {} is DeliveryOutcome.Confirmed)
        assertEquals(4_321L, h.offers.single().sizeBytes)
        assertEquals(4_321L, ProtoJson.encodeToJsonElement(FlowFetchRequest.serializer(), h.offers.single()).let { (it as JsonObject)["size_bytes"].toString().toLong() })
    }

    // offer 被拒的 msgKey 按契约分类：放不下 → 对端失败（不计次数），不是单张失败。
    // 反证：DesktopRejectedException 一律 ItemFailure → 计次数，红。
    @Test
    fun `an offer refused for space is a peer failure`() = runTest {
        val h = Harness(this)
        h.offerFailure = DesktopRejectedException("storage_full", "flow.offer")
        assertEquals(DeliveryOutcome.PeerFailure(PeerFailureKind.STORAGE_FULL, "storage_full"), h.port.deliver(h.request(1)) {})
    }

    @Test
    fun `desktop codes map to the contract`() {
        assertEquals(DeliveryOutcome.PeerFailure(PeerFailureKind.STORAGE_FULL, "storage_full"), classifyPushedFailure("storage_full"))
        assertEquals(DeliveryOutcome.PeerFailure(PeerFailureKind.LIBRARY_UNAVAILABLE, "library_unavailable"), classifyPushedFailure("library_unavailable"))
        assertEquals(DeliveryOutcome.PeerFailure(PeerFailureKind.STORAGE_ERROR, "storage_failed"), classifyPushedFailure("storage_failed"))
        assertEquals(DeliveryOutcome.PathFailure("fetch_failed"), classifyPushedFailure("fetch_failed"))
        assertEquals(DeliveryOutcome.ItemFailure("pushed:materialize_ingest_failed"), classifyPushedFailure("materialize_ingest_failed"))
        assertEquals(DeliveryOutcome.PathFailure("fetch_failed"), classifyDeliveryFailure(DesktopRejectedException("fetch_failed", "flow.offer")))
        assertEquals(DeliveryOutcome.ItemFailure("rejected:err.other"), classifyDeliveryFailure(DesktopRejectedException("err.other", "flow.offer")))
        assertEquals(WaitReason.DESKTOP_STORAGE_FULL, waitReasonOf(PeerFailureKind.STORAGE_FULL))
        assertEquals(WaitReason.DESKTOP_LIBRARY_UNAVAILABLE, waitReasonOf(PeerFailureKind.LIBRARY_UNAVAILABLE))
        assertEquals(WaitReason.DESKTOP_STORAGE_ERROR, waitReasonOf(PeerFailureKind.STORAGE_ERROR))
    }

    // 供数失败：hash 对不上 / 源没了 → 源已删（不计失败）；provider 上线超时 → 路径失败；其余单张失败。
    @Test
    fun `provider failures are classified - a changed source is not a failure and an offline provider is a path failure`() {
        assertEquals(DeliveryOutcome.SourceMissing, classifyProviderFailure(SourceMissingException()))
        assertEquals(DeliveryOutcome.SourceMissing, classifyProviderFailure(SourceChangedException()))
        assertEquals(
            DeliveryOutcome.SourceMissing,
            classifyProviderFailure(IllegalStateException("Io(\"Android provider source does not match its declared content hash\")")),
        )
        assertEquals(DeliveryOutcome.PathFailure("provider_offline"), classifyProviderFailure(ProviderOfflineException()))
        assertEquals(
            DeliveryOutcome.PathFailure("provider_offline"),
            classifyProviderFailure(IllegalStateException("Android provider endpoint did not become online before ticket registration")),
        )
        assertEquals(DeliveryOutcome.ItemFailure("provider:IllegalStateException"), classifyProviderFailure(IllegalStateException("disk full")))
    }

    // 契约 §5 的 JSON 字段名；旧桌面没有 health → 视为健康。
    @Test
    fun `hello health is parsed with the contract field names and absent means healthy`() {
        val hello = ProtoJson.decodeFromString(
            Hello.serializer(),
            """{"proto_ver":1,"pairing_id":"e1","health":{"free_bytes":123,"library_writable":false,"index_ok":true}}""",
        )
        val health = desktopHealthOf(hello.health)!!
        assertEquals(DesktopHealth(123L, libraryWritable = false, indexOk = true), health)
        assertTrue(health.lowSpace)
        // 不可写且低于保留余量归类为盘满（空间不足），而非文件夹打不开。
        assertEquals(WaitReason.DESKTOP_STORAGE_FULL, waitReasonOf(health))
        assertEquals(WaitReason.DESKTOP_STORAGE_ERROR, waitReasonOf(DesktopHealth(null, indexOk = false)))
        assertNull(waitReasonOf(DesktopHealth(1L)))
        val old = ProtoJson.decodeFromString(Hello.serializer(), """{"proto_ver":1,"pairing_id":"e1"}""")
        assertNull(desktopHealthOf(old.health))
        assertNull(waitReasonOf(desktopHealthOf(old.health)))
    }

    // 不可写 + 盘满证据归空间不足；不可写 + 空间充足/未知仍归文件夹不可用。
    @Test
    fun `an unwritable library on a full disk reads as storage full, not library unavailable`() {
        val full = DesktopHealth.CRITICALLY_LOW_BYTES - 1
        assertEquals(
            WaitReason.DESKTOP_STORAGE_FULL,
            waitReasonOf(DesktopHealth(full, libraryWritable = false)),
        )
        assertEquals(
            WaitReason.DESKTOP_LIBRARY_UNAVAILABLE,
            waitReasonOf(DesktopHealth(100L * 1024 * 1024 * 1024, libraryWritable = false)),
        )
        // 空间答不上来（旧桌面/平台不支持）时不得编造成「盘满」。
        assertEquals(
            WaitReason.DESKTOP_LIBRARY_UNAVAILABLE,
            waitReasonOf(DesktopHealth(null, libraryWritable = false)),
        )
        // 可写但只剩一丁点：预警语义不变（不挡），不写等待原因。
        assertNull(waitReasonOf(DesktopHealth(full, libraryWritable = true)))
    }

    @Test
    fun `review2479 legacy repeated failure hints coalesce and cannot stop the lease`() = runTest {
        val h = Harness(this)
        fun failed() = h.push!!("flow.failed", buildJsonObject {
            put("queue_sequence", JsonPrimitive(1))
            put("pairing_id", JsonPrimitive("e1"))
            put("lease_token", JsonPrimitive(leaseTokenFor(1)))
            put("reason", JsonPrimitive("storage_full"))
        })
        h.statusImpl = {
            if (h.statusCalls.size < 9) repeat(3) { failed() }
            FlowStatusReply("active", taskRunning = true)
        }
        val job = async { h.port.deliver(h.request(1)) {} }
        runCurrent()
        failed()
        advanceTimeBy(20_000)
        assertEquals(listOf(500L, 1_500L, 3_500L, 6_500L, 11_500L, 19_500L), h.statusCalls)
        assertTrue(!job.isCompleted && h.nativeEvents.isEmpty())
        h.pushDelivered(1)
        advanceTimeBy(1_000)
        assertTrue(job.isCompleted && job.await() is DeliveryOutcome.Confirmed)
    }

    @Test
    fun `review2479 bytes resuming during first or final failed status cancel path failure`() = runTest {
        for (resumeAt in listOf(1, 5)) {
            val h = Harness(this)
            var resumed = false
            h.localStatus = { TransferStatus.InProgress(true, 0, if (resumed) testScheduler.currentTime else 0L) }
            h.statusImpl = {
                if (h.statusCalls.size == resumeAt) resumed = true
                error("control unavailable")
            }
            val job = async { h.port.deliver(h.request(1)) {} }
            advanceTimeBy(45_000)
            assertTrue(!job.isCompleted && h.nativeEvents.isEmpty())
            assertEquals(resumeAt, h.statusCalls.size)
            h.pushDelivered(1)
            advanceTimeBy(1_000)
            assertTrue(job.isCompleted && job.await() is DeliveryOutcome.Confirmed)
        }
    }

    @Test
    fun `review2479 source loss before offer or reoffer or status beats failure without rotating token`() = runTest {
        for (stage in listOf("offer", "status", "reoffer", "invalid", "rejected")) {
            val h = Harness(this)
            val failed = FlowStatusReply("cancelled", failureReason = "fetch_failed", failureClass = "transient")
            h.localStatus = { TransferStatus.Aborted(hash) }
            fun missing(): FlowStatusReply {
                h.localStatus = { TransferStatus.Aborted(hash, SourceFault.CHANGED) }
                return when (stage) {
                    "invalid" -> FlowStatusReply("completed", h.receipt(1).copy(contentHash = "wrong"))
                    "rejected" -> throw DesktopRejectedException("storage_full", "flow.offer")
                    else -> failed
                }
            }
            h.offerReply = {
                if (stage in listOf("offer", "invalid", "rejected") || h.offers.size > 1) missing()
                else FlowStatusReply("active", taskRunning = true)
            }
            h.statusImpl = { if (stage == "reoffer") FlowStatusReply("active") else missing() }
            assertEquals(stage, DeliveryOutcome.SourceMissing, h.port.deliver(h.request(1)) {})
            h.port.discardPartial(1, PairingId("e1"))
            assertEquals(stage, leaseTokenFor(1), h.cancels.single().leaseToken)
        }
    }

    @Test
    fun `review2479 valid receipt wins and source disappearing after local completion cannot stop commit`() = runTest {
        for (completed in listOf(false, true)) {
            val h = Harness(this)
            h.localStatus = { if (completed) TransferStatus.Completed(hash) else TransferStatus.Aborted(hash) }
            h.statusImpl = {
                h.localStatus = { TransferStatus.InProgress(true, 0, source = SourceFault.MISSING) }
                if (completed && h.statusCalls.size < 3) FlowStatusReply("active", taskRunning = true)
                else FlowStatusReply("completed", h.receipt(1))
            }
            assertTrue(h.port.deliver(h.request(1)) {} is DeliveryOutcome.Confirmed)
            assertEquals(listOf("release"), h.nativeEvents)
        }
    }

    @Test
    fun `review2479 rebuilding runtime in same process retains unknown boot backoff`() = runTest {
        val dir = java.nio.file.Files.createTempDirectory("flow-runtime").toFile()
        try {
            val attempts = FlowAttempts(FlowControlStore(dir))
            attempts.failed(FlowTupleRef(1, "e1", leaseTokenFor(1)), 8_000)
            val runtime = FlowAttempts(FlowControlStore(dir))
            assertEquals(attempts.current("e1", 1), runtime.ready("e1", 1) { 5_000L })
            assertEquals(3_000L, testScheduler.currentTime)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `review2479 unknown boot keeps in memory delay but never restores old clock deadline`() = runTest {
        val dir = java.nio.file.Files.createTempDirectory("flow-boot").toFile()
        try {
            val attempts = FlowAttempts(FlowControlStore(dir))
            attempts.failed(FlowTupleRef(1, "e1", leaseTokenFor(1)), 8_000)
            val token = attempts.current("e1", 1)
            assertTrue(token != leaseTokenFor(1))
            assertEquals(token, FlowAttempts(FlowControlStore(dir), process = "restarted").ready("e1", 1) { 0L })
            assertEquals(0L, testScheduler.currentTime)
            assertEquals(token, attempts.ready("e1", 1) { 0L })
            assertEquals(8_000L, testScheduler.currentTime)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `a local abort only becomes a path failure after consecutive status failures`() = runTest {
        val h = Harness(this)
        h.localStatus = { TransferStatus.Aborted(hash) }
        h.statusImpl = { error("RPC failed") }
        val job = async { h.port.deliver(h.request(1)) {} }
        advanceTimeBy(3_100)
        runCurrent()
        assertTrue(!job.isCompleted && h.nativeEvents.isEmpty())
        advanceTimeBy(15_000)
        runCurrent()
        assertTrue(job.isCompleted)
        assertEquals(5, h.statusCalls.size)
        assertEquals(DeliveryOutcome.PathFailure("desktop_unreachable:status"), job.await())
        assertTrue(h.nativeEvents.contains("stop_lease:1"))
        assertTrue("pause 不得调用 revoke", !h.nativeEvents.contains("revoke"))
    }

    // 桌面还在：本地 Aborted 之后那一次状态回 completed → 当场结账；回 active → 维持现有逻辑继续等。
    @Test
    fun `a local abort with a live desktop keeps the existing outcomes`() = runTest {
        val h = Harness(this)
        h.localStatus = { TransferStatus.Aborted(hash) }
        h.statusImpl = { FlowStatusReply(state = "completed", receipt = h.receipt(1)) }
        assertTrue(h.port.deliver(h.request(1)) {} is DeliveryOutcome.Confirmed)

        val h2 = Harness(this)
        h2.localStatus = { TransferStatus.Aborted(hash) }
        val job = async { h2.port.deliver(h2.request(2)) {} }
        advanceTimeBy(10_000)
        runCurrent()
        assertTrue("active → keep waiting", !job.isCompleted)
        assertTrue(h2.statusCalls.size >= 2)
        job.cancel()
    }

    @Test
    fun `TC2479 lost subscription cannot stop moving bytes during a four second status call`() = runTest {
        val h = Harness(this)
        h.subscribeImpl = { n, connected ->
            if (n == 0) connected() else error("offline")
        }
        h.localStatus = {
            if (testScheduler.currentTime < 10_000) TransferStatus.InProgress(true, 0, testScheduler.currentTime + 1)
            else TransferStatus.Completed(hash)
        }
        h.statusImpl = {
            kotlinx.coroutines.delay(4_000)
            FlowStatusReply("completed", h.receipt(1))
        }
        assertTrue(h.port.deliver(h.request(1)) {} is DeliveryOutcome.Confirmed)
        assertEquals(listOf(10_000L), h.statusCalls)
        assertTrue(h.subscribeCalls > 3)
        assertEquals(listOf("release"), h.nativeEvents)
    }

    @Test
    fun `TC2479 old and new cancelled fixtures terminate on both offer and status`() = runTest {
        val plain = """{"state":"cancelled","task_running":false}"""
        val permanent = """{"state":"cancelled","task_running":false,"failure_reason":"storage_full","failure_class":"permanent"}"""
        for (wire in listOf(plain, permanent)) {
            val old = ProtoJson.decodeFromString(LegacyReply.serializer(), wire)
            assertEquals("cancelled", old.state)
            assertNull(old.receipt)
            assertTrue(!old.taskRunning)
            val reply = ProtoJson.decodeFromString(FlowStatusReply.serializer(), wire)
            for (offer in listOf(true, false)) {
                val h = Harness(this)
                h.localStatus = { TransferStatus.Completed(hash) }
                if (offer) h.offerReply = { reply } else h.statusImpl = { reply }
                val outcome = h.port.deliver(h.request(1)) {}
                if (wire == plain) assertTrue(outcome is DeliveryOutcome.PathFailure)
                else assertEquals(DeliveryOutcome.PeerFailure(PeerFailureKind.STORAGE_FULL, "storage_full"), outcome)
                assertEquals(1, h.offers.size)
                assertEquals(if (offer) 0 else 1, h.statusCalls.size)
            }
        }
    }

    @Test
    fun `TC2479 transient wire fixture gates actual reoffer and rotates only the failed attempt`() = runTest {
        val wire = """{"state":"cancelled","task_running":false,"failure_reason":"fetch_failed","failure_class":"transient","retry_after_ms":2000}"""
        assertEquals("cancelled", ProtoJson.decodeFromString(LegacyReply.serializer(), wire).state)
        val reply = ProtoJson.decodeFromString(FlowStatusReply.serializer(), wire)
        for (offer in listOf(true, false)) {
            val h = Harness(this)
            h.localStatus = { TransferStatus.Completed(hash) }
            if (offer) h.offerReply = { reply } else h.statusImpl = { reply }
            assertEquals(DeliveryOutcome.PathFailure("fetch_failed"), h.port.deliver(h.request(1)) {})
            h.offerReply = { FlowStatusReply("completed", h.receipt(1).copy(leaseToken = it.leaseToken)) }
            val retry = async { h.port.deliver(h.request(1)) {} }
            advanceTimeBy(1_999)
            assertEquals(1, h.offers.size)
            advanceTimeBy(1)
            runCurrent()
            assertTrue(retry.isCompleted && retry.await() is DeliveryOutcome.Confirmed)
            assertEquals(2, h.offers.map { it.leaseToken }.distinct().size)
        }
    }

    @Test
    fun `TC2479 old active without running task reoffers with backoff on the live lease`() = runTest {
        val h = Harness(this)
        h.statusImpl = { FlowStatusReply("active", taskRunning = false) }
        h.offerReply = { if (h.offers.size == 1) FlowStatusReply("active", taskRunning = false) else FlowStatusReply("completed", h.receipt(1)) }
        val job = async { h.port.deliver(h.request(1)) {} }
        advanceTimeBy(999)
        assertEquals(1, h.offers.size)
        advanceTimeBy(5_000)
        assertTrue(job.isCompleted && job.await() is DeliveryOutcome.Confirmed)
        assertEquals(2, h.offers.size)
        assertEquals(h.offers.first(), h.offers.last())
        assertEquals(listOf("release"), h.nativeEvents)
    }

    @Test
    fun `TC2479 permanent failure permits a fresh user retry and suspend and discard follow its token`() = runTest {
        val h = Harness(this)
        h.offerReply = { ProtoJson.decodeFromString(FlowStatusReply.serializer(),
            """{"state":"cancelled","failure_reason":"bad_request","failure_class":"permanent"}""") }
        val outcome = h.port.deliver(h.request(1)) {}
        assertTrue(outcome is DeliveryOutcome.ItemFailure && outcome.permanent)
        h.offerReply = { FlowStatusReply("active", taskRunning = true) }
        val job = async { h.port.deliver(h.request(1)) {} }
        runCurrent()
        val token = h.offers.last().leaseToken
        assertTrue(token != leaseTokenFor(1))
        job.cancel()
        runCurrent()
        assertEquals(token, h.suspends.single().leaseToken)
        h.port.discardPartial(1, PairingId("e1"))
        assertEquals(token, h.cancels.single().leaseToken)
    }

    @Test
    fun `TC2479 process restart preserves rotated lease and remaining delay`() = runTest {
        val dir = java.nio.file.Files.createTempDirectory("flow-reconciliation").toFile()
        try {
            val tuple = FlowTupleRef(1, "e1", leaseTokenFor(1))
            val attempts = FlowAttempts(FlowControlStore(dir)) { 7 }
            attempts.failed(tuple, 7_000)
            val token = attempts.current("e1", 1)
            val restored = FlowAttempts(FlowControlStore(dir), process = "restarted") { 7 }
            assertEquals(token, restored.ready("e1", 1) { testScheduler.currentTime })
            assertEquals(7_000L, testScheduler.currentTime)
            assertEquals(leaseTokenFor(1), restored.current("e2", 1))
            restored.clear("e1", 1, token)
            assertTrue(FlowControlStore(dir).attempts().isEmpty())
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `TC2479 unsupported old provider polls beyond three minutes then offset alone counts as progress`() = runTest {
        val h = Harness(this)
        h.localStatus = {
            val now = testScheduler.currentTime
            TransferStatus.InProgress(true, 0, if (now < 200_000) null else now)
        }
        val job = async { h.port.deliver(h.request(1)) {} }
        advanceTimeBy(200_000)
        val polls = h.statusCalls.size
        assertTrue(polls in 20..35)
        advanceTimeBy(300_000)
        assertEquals(polls, h.statusCalls.size)
        assertTrue(h.nativeEvents.isEmpty())
        h.pushDelivered(1)
        advanceTimeBy(1_000)
        assertTrue(job.isCompleted && job.await() is DeliveryOutcome.Confirmed)
    }

    @kotlinx.serialization.Serializable
    private data class LegacyReply(
        val state: String,
        val receipt: FlowCompletionReceipt? = null,
        @kotlinx.serialization.SerialName("task_running") val taskRunning: Boolean = false,
    )

    @Test
    fun `TC2479 local completion retains the lease for a ten minute desktop commit and refetch`() = runTest {
        val h = Harness(this)
        h.localStatus = { TransferStatus.Completed(hash) }
        h.statusImpl = {
            if (testScheduler.currentTime >= 600_000) FlowStatusReply("completed", h.receipt(1))
            else FlowStatusReply("active", taskRunning = true)
        }
        val job = async { h.port.deliver(h.request(1)) {} }
        advanceTimeBy(590_000)
        assertTrue(!job.isCompleted && h.nativeEvents.isEmpty())
        assertTrue(h.statusCalls.size in 70..90)
        val missing = h.readMissingRange(h.offers.single().provider, 225)
        assertTrue(missing.contentEquals(ByteArray(4_096) { (it + 225).toByte() }))
        assertTrue(job.await() is DeliveryOutcome.Confirmed)
        assertTrue(!h.imported)
        assertEquals(listOf("release"), h.nativeEvents)
    }

    @Test
    fun `TC2479 unchanged offset asks status after three minutes without stopping`() = runTest {
        val h = Harness(this)
        h.localStatus = { TransferStatus.InProgress(true, 0, 1, testScheduler.currentTime) }
        h.statusImpl = { FlowStatusReply("completed", h.receipt(1)) }
        assertTrue(h.port.deliver(h.request(1)) {} is DeliveryOutcome.Confirmed)
        assertEquals(listOf(180_000L), h.statusCalls)
        assertEquals(listOf("release"), h.nativeEvents)
    }

    @Test
    fun `the critically-low line matches the daemon space reserve`() {
        val src = File(repoRoot(), "crates/daemon/src/flow_delivery.rs").readText()
        val m = Regex("SPACE_RESERVE_BYTES: u64 = (\\d+) \\* 1024 \\* 1024").find(src)
        assertNotNull("daemon 的 SPACE_RESERVE_BYTES 没找到（形状变了就更新本断言）", m)
        assertEquals(DesktopHealth.CRITICALLY_LOW_BYTES, m!!.groupValues[1].toLong() * 1024 * 1024)
    }

    private fun repoRoot(): File {
        var dir = File(System.getProperty("user.dir"))
        while (!File(dir, "apps/android").isDirectory) {
            dir = dir.parentFile ?: error("apps/android not found")
        }
        return dir
    }
}
