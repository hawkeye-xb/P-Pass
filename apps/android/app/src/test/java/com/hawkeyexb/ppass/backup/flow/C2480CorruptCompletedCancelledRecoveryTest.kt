// #2480（INV-2480-4 / TC-CORE-038）：验证生产旧端 Android 解析桌面针对已证坏件 completed 元组返回的
// `cancelled` 状态时，将其归类为可无损路径重试的 `PathFailure("cancelled")` 并触发携带新 provider 票据的
// 重新 `flow.offer`、单件失败计数不增（attempts == 0）；反证：`not_found` 会抛出 `IllegalStateException`
// 并被 `classifyDeliveryFailure` 归类为 `ItemFailure` 消耗失败计数。
package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.backup.order.LEGACY_VOLUME
import com.hawkeyexb.ppass.backup.order.MediaDetails
import com.hawkeyexb.ppass.backup.order.MediaSnapshot
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.proto.FlowFetchRequest
import com.hawkeyexb.ppass.proto.FlowStatusReply
import com.hawkeyexb.ppass.proto.FlowTupleRef
import com.hawkeyexb.ppass.transport.Pairing
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class C2480CorruptCompletedCancelledRecoveryTest {

    @Test
    fun `production parser classifies cancelled as lossless path retry and not_found as item failure`() {
        // 1) 正证：生产 `flowStatusPollOutcome` 收到桌面坏件返回的 "cancelled" → Cancelled（不抛错）。
        assertEquals(
            FlowStatusPollOutcome.Cancelled,
            flowStatusPollOutcome(FlowStatusReply(state = "cancelled", receipt = null, taskRunning = false)),
        )

        // 2) 反证：若桌面错误返回 "not_found" → 生产解析抛 IllegalStateException → 归类为 ItemFailure 消耗失败预算。
        val failure = runCatching {
            flowStatusPollOutcome(FlowStatusReply(state = "not_found", receipt = null, taskRunning = false))
        }.exceptionOrNull()
        assertTrue("not_found 必须抛 IllegalStateException，实得 $failure", failure is IllegalStateException)
        val outcome = classifyDeliveryFailure(failure!!)
        assertTrue("not_found 必须归类为 ItemFailure，实得 $outcome", outcome is DeliveryOutcome.ItemFailure)
    }

    @Test
    fun `native delivery port and engine reoffer on cancelled without incrementing item failure count`() = runTest {
        val hash = "ab".repeat(32)
        val orderId = 1_790_000_000_248L
        val pairing = Pairing(
            daemonNodeId = "d",
            daemonAddrToken = "unused",
            storageDeviceName = "desk",
            pairingId = "e1",
        )
        val nativeEvents = mutableListOf<String>()
        var nextLeaseGen = 0L
        val native = object : NativeIrohBlobsProvider {
            override fun serveLeased(
                hash: String,
                importId: Long,
                expectedEpoch: Long,
                reservationId: Long,
            ): NativeServedLease = NativeServedLease("ticket-$orderId", ++nextLeaseGen)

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

            override fun leaseHealthSnapshot(leaseGen: Long): TransferStatus =
                TransferStatus.InProgress(connected = false, idleForMs = null)
        }

        val offers = mutableListOf<FlowFetchRequest>()
        var statusCalls = 0
        val desktop = object : FlowReceiptClient {
            override suspend fun currentPairingId(): String = "e1"
            override suspend fun offer(request: FlowFetchRequest): FlowStatusReply {
                offers += request
                return FlowStatusReply(state = "active", taskRunning = true)
            }
            override suspend fun status(tuple: FlowTupleRef): FlowStatusReply {
                statusCalls += 1
                // 桌面已证坏件无票据 status 返 cancelled（不返 not_found）。
                return FlowStatusReply(state = "cancelled", receipt = null, taskRunning = false)
            }
            override suspend fun suspendFetch(tuple: FlowTupleRef) {}
        }

        val sideEffects = CoroutineScope(coroutineContext + Job())
        val port = NativeFlowDeliveryPort(
            bridge = IrohBlobsProviderBridge(native),
            pairing = { pairing },
            desktopFor = { desktop },
            subscribe = { _, onConnected, _ ->
                onConnected()
                awaitCancellation()
            },
            log = FlowLogger { },
            subscriptionRetryDelaysMs = longArrayOf(1_000),
            cancelTuple = { _, _ -> },
            clock = { testScheduler.currentTime },
            sideEffects = sideEffects,
        )

        // 1) 真实生产 NativeFlowDeliveryPort 收到 status="cancelled" → PathFailure("cancelled") 并停供数。
        val request = DeliveryRequest(
            orderId = orderId,
            pairingId = PairingId("e1"),
            contentHash = hash,
            details = MediaDetails(
                snapshot = MediaSnapshot(9, "1:1", 7, 1, LEGACY_VOLUME),
                uri = "content://media/external/file/9",
                fileName = "IMG_2480.JPG",
                mimeType = "image/jpeg",
                sizeBytes = 128L,
                captureAtMs = 1_700_000_000_000L,
            ),
        )
        val firstOutcome = port.deliver(request) { }
        sideEffects.cancel()
        assertEquals(DeliveryOutcome.PathFailure("cancelled"), firstOutcome)
        assertEquals(1, offers.size)
        assertTrue("status 必须被实际轮询一次", statusCalls >= 1)
        assertTrue("收到 cancelled 须按精确 leaseGen 暂停本地供数", nativeEvents.contains("stop_lease:1"))

        // 2) 接入生产 FlowEngine：首轮收到 PathFailure("cancelled") 触发重新 offer，
        //    补传成功后确认入账且单件失败计数 attempts == 0。
        val rig = Rig(this)
        rig.settle()
        rig.photo(1, generation = 1)
        var offerAttempts = 0
        rig.delivery.script += {
            offerAttempts += 1
            firstOutcome
        }
        rig.delivery.script += {
            offerAttempts += 1
            FakeDelivery.confirmed(it)
        }

        rig.trigger()

        assertEquals("收到 cancelled 后必须重新触发 offer", 2, offerAttempts)
        assertEquals(OrderState.CONFIRMED, rig.state(1))
        assertEquals("cancelled 触发的无损重提不得增加单件失败计数", 0, rig.store.currentForMedia(1)!!.attempts)
        rig.close()
    }
}
