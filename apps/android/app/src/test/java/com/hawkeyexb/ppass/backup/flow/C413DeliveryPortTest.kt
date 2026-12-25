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
            override fun revoke() {
                nativeEvents += "revoke"
            }
            override fun leaseHealthSnapshot(leaseGen: Long): TransferStatus = localStatus()
        }
        var localStatus: () -> TransferStatus = { TransferStatus.InProgress(connected = true, idleForMs = 0, bytesSent = 1, byteIdleForMs = 0) }
        var statusImpl: suspend (FlowTupleRef) -> FlowStatusReply = { FlowStatusReply(state = "active") }
        val statusCalls = mutableListOf<Long>()
        var subscribeImpl: (suspend (Int, () -> Unit) -> Unit)? = null
        var offerReply: (FlowFetchRequest) -> FlowStatusReply = { FlowStatusReply(state = "active") }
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
            cancelTuple = { _, _ -> },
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

    // 真机（S9210）：传大视频时桌面后台服务被停。本地 Aborted（非源文件问题）→ 立即短超时问一次桌面；
    // 问不到就判路径失败（引擎：保持传输中、退出循环、释放 FGS、WAITING(DESKTOP_UNREACHABLE)、挂探测），
    // 不再沿着 1→8 秒退避一直等回执。
    // 反证：去掉 suspect 分支 → 走旧的 CheckStatusNow 退避，3.1 秒时还没结果，红。
    @Test
    fun `a local abort with a silent desktop is a path failure within the short timeout`() = runTest {
        val h = Harness(this)
        h.localStatus = { TransferStatus.Aborted(hash) }
        h.statusImpl = { kotlinx.coroutines.awaitCancellation() }
        val job = async { h.port.deliver(h.request(1)) {} }
        advanceTimeBy(STALL_STATUS_TIMEOUT_MS + 100)
        runCurrent()
        assertTrue("resolved within the short timeout", job.isCompleted)
        assertEquals(DeliveryOutcome.PathFailure("desktop_unreachable:local_aborted"), job.await())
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

    // 推送订阅断了、一次重建也没连上 → 同样立即短超时问一次桌面，问不到判路径失败。
    // 反证：keepSubscribed 不置 subscriptionLost → 连着的本地信号下循环只等推送，10 秒时还没结果，红。
    @Test
    fun `a lost push subscription whose rebuild fails triggers the same check`() = runTest {
        val h = Harness(this)
        h.subscribeImpl = { n, onConnected ->
            if (n == 0) {
                onConnected()
                kotlinx.coroutines.delay(2_000)
                error("stream reset")
            } else {
                error("connect failed")
            }
        }
        h.statusImpl = { kotlinx.coroutines.awaitCancellation() }
        val job = async { h.port.deliver(h.request(1)) {} }
        advanceTimeBy(10_000)
        runCurrent()
        assertTrue(job.isCompleted)
        assertEquals(DeliveryOutcome.PathFailure("desktop_unreachable:subscription_lost"), job.await())
    }

    // 常量对账：CRITICALLY_LOW_BYTES 与 daemon 的 SPACE_RESERVE_BYTES 同值，
    // 改一边另一边必须跟上（FlowContract.kt 上的注释互相指认）。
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
