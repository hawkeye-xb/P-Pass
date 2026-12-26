// 桌面 QUIC 应用关闭码判定与接线测试：仅关闭方为当前配对电脑且码为 401/410 时记为配对失效，
// 其余按断连处理；控制面 DaemonClient 与上传 provider 共用同一监听回调与判据。
package com.hawkeyexb.ppass.transport

import com.hawkeyexb.ppass.backup.flow.DeliveryOutcome
import com.hawkeyexb.ppass.backup.flow.FlowDeliveryPairingLoss
import com.hawkeyexb.ppass.backup.flow.PairingId
import com.hawkeyexb.ppass.backup.flow.classifyDeliveryFailure
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class C1124DesktopCloseTest {
    private val desk = "ab".repeat(32)
    private val stranger = "cd".repeat(32)

    private fun pairing(daemon: String = desk) = Pairing(
        daemonNodeId = daemon,
        daemonAddrToken = "t",
        storageDeviceName = "Mac",
        pairingId = "pid-1",
    )

    @Test
    fun `the recorded desktop closing with 401 or 410 is pairing lost`() {
        for ((code, _) in DesktopCloseCodes.registry) {
            val rejected = desktopRejectionForClose(desk, code, desk, "hello")
            assertNotNull("$code", rejected)
            // 与应答 not_paired 同一条归类。
            assertEquals(DeliveryOutcome.PairingLost, classifyDeliveryFailure(rejected!!))
            val loss = FlowDeliveryPairingLoss()
            assertTrue(recordDesktopClose(desk, code, pairing(), loss))
            assertTrue("$code", loss.isLost(PairingId("pid-1")))
        }
        // NodeId 大小写不敏感（hex）。
        assertNotNull(desktopRejectionForClose(desk.uppercase(), 410, desk, "hello"))
    }

    @Test
    fun `another closer is not the desktop - treated as unreachable`() {
        val loss = FlowDeliveryPairingLoss()
        assertNull(desktopRejectionForClose(stranger, 401, desk, "hello"))
        assertFalse(recordDesktopClose(stranger, 410, pairing(), loss))
        assertFalse(loss.isLost(PairingId("pid-1")))
    }

    @Test
    fun `other close codes are not pairing lost`() {
        val loss = FlowDeliveryPairingLoss()
        for (code in listOf(0L, 1L, 400L, 402L, 403L, 409L, 411L, 500L)) {
            assertNull("$code", desktopRejectionForClose(desk, code, desk, "hello"))
            assertFalse("$code", recordDesktopClose(desk, code, pairing(), loss))
        }
        assertFalse(loss.isLost(PairingId("pid-1")))
    }

    @Test
    fun `without a recorded desktop nothing is cleaned`() {
        val loss = FlowDeliveryPairingLoss()
        assertFalse(recordDesktopClose(desk, 401, null, loss))
        assertNull(desktopRejectionForClose(desk, 401, null, "hello"))
        assertNull(desktopRejectionForClose(desk, 401, "  ", "hello"))
    }

    @Test
    fun `an untranslated peer close is a path failure, never pairing lost`() {
        assertEquals(
            DeliveryOutcome.PathFailure("network:PeerClosedException"),
            classifyDeliveryFailure(PeerClosedException(desk, 401)),
        )
    }

    /** DaemonClient 关闭监听接至 recordDesktopClose 与配对失效清理入口。 */
    @Test
    fun `the process client routes peer closes into the pairing-loss entry`() {
        val app = File("src/main/java/com/hawkeyexb/ppass/PPassApplication.kt").readText()
        assertTrue(app.contains("client.onPeerClosed = { nodeId, code -> onDesktopClosedConnection(nodeId, code) }"))
        assertTrue(app.contains("recordDesktopClose(nodeId, code, PairingStore(filesDir).load(), flowDeliveryPairingLoss)"))
        // FFI 回调到 Kotlin 的唯一口子在 DaemonClient：每次 bind 都挂上监听。
        val client = File("src/main/java/com/hawkeyexb/ppass/transport/DaemonClient.kt").readText()
        assertTrue(client.contains("it.setPeerCloseListener(closeListener)"))
    }

    // ---------------------------------------------------------------- provider 关闭监听

    /** 假 provider：登记监听后，由测试像 Rust 那样回调 (NodeId, code)。 */
    private class FakeProvider : com.hawkeyexb.ppass.backup.flow.NativeIrohBlobsProvider {
        var listener: com.hawkeyexb.ppass.ffi.PeerCloseListener? = null
        override fun serveLeased(hash: String, importId: Long, expectedEpoch: Long, reservationId: Long) = error("unused")
        override fun stopLease(leaseGen: Long) = true
        override fun releaseLeaseRetention(leaseGen: Long) = true
        override fun revoke() = Unit
        override fun leaseHealthSnapshot(leaseGen: Long) = com.hawkeyexb.ppass.backup.flow.TransferStatus.NoLease
        override fun setPeerCloseListener(listener: com.hawkeyexb.ppass.ffi.PeerCloseListener?) {
            this.listener = listener
        }
    }

    /** 与 PPassApplication.providerCloseListener 同构：回调 → 同一个 recordDesktopClose 判据。 */
    private fun installed(loss: FlowDeliveryPairingLoss): FakeProvider {
        val provider = FakeProvider()
        provider.setPeerCloseListener(peerCloseListener { nodeId, code -> recordDesktopClose(nodeId, code, pairing(), loss) })
        return provider
    }

    @Test
    fun `the recorded desktop closing the provider connection with 410 invalidates the pairing`() {
        val loss = FlowDeliveryPairingLoss()
        installed(loss).listener!!.onPeerClosed(desk, 410UL)
        assertTrue(loss.isLost(PairingId("pid-1")))
    }

    @Test
    fun `another node closing with 410, or the recorded desktop with 0, leaves the pairing alone`() {
        val loss = FlowDeliveryPairingLoss()
        val listener = installed(loss).listener!!
        listener.onPeerClosed(stranger, 410UL)
        listener.onPeerClosed(desk, 0UL)
        assertFalse(loss.isLost(PairingId("pid-1")))
    }

    // 回调在 Rust 线程上：处理里抛出的异常不能穿回去。
    @Test
    fun `an exception in the handler never escapes the callback`() {
        peerCloseListener { _, _ -> error("boom") }.onPeerClosed(desk, 410UL)
    }

    @Test
    fun `the code is passed through as a long`() {
        var seen: Pair<String, Long>? = null
        peerCloseListener { nodeId, code -> seen = nodeId to code }.onPeerClosed(desk, 410UL)
        assertEquals(desk to 410L, seen)
    }

    /** 接线：provider 打开时登记的是应用级监听，它与 daemonClient 走同一个 onDesktopClosedConnection。 */
    @Test
    fun `the provider is opened with the application's close listener`() {
        val app = File("src/main/java/com/hawkeyexb/ppass/PPassApplication.kt").readText()
        assertTrue(app.contains("peerCloseListener { nodeId, code -> onDesktopClosedConnection(nodeId, code) }"))
        val runtime = File("src/main/java/com/hawkeyexb/ppass/backup/flow/AndroidFlowRuntime.kt").readText()
        assertTrue(runtime.contains("(context.applicationContext as PPassApplication).providerCloseListener"))
        val provider = File("src/main/java/com/hawkeyexb/ppass/backup/flow/AndroidNativeIrohBlobsProvider.kt").readText()
        assertTrue(provider.contains("provider.setPeerCloseListener(peerClose)"))
    }

    /** PeerAddrParts → token → PeerAddrParts 往返无损。 */
    @Test
    fun `peer token round trips`() {
        val parts = PeerAddrParts(desk, "https://relay.example/", listOf("192.168.1.2:41145", "[fe80::1]:41145"))
        assertEquals(parts, parsePeerAddrToken(parts.toToken()))
        val bare = PeerAddrParts(desk, null, emptyList())
        assertEquals(bare, parsePeerAddrToken(bare.toToken()))
    }
}
