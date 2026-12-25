package com.hawkeyexb.ppass.backup.flow

import org.junit.Assert.assertEquals
import org.junit.Test

class IrohBlobsProviderBridgeTest {
    // importMedia 只导入、不供数；serve 凭预领预约编号让精确句柄成为当前 lease 并出 ticket + leaseGen。
    @Test
    fun `import then serve leases exactly the order's content hash and import handle`() {
        val native = RecordingNativeProvider()
        val bridge = IrohBlobsProviderBridge(native)

        val epoch = bridge.currentRevokeEpoch()
        val imported = bridge.importMedia("/storage/a.jpg", "fd:7", epoch)
        assertEquals(hashFor(7L), imported.contentHash)
        assertEquals(listOf("import:/storage/a.jpg:fd:7:epoch=$epoch"), native.calls)
        val resId = bridge.beginServeReservation()
        val served = bridge.serve(lease(7L, imported.importId, imported.revokeEpoch), resId)
        assertEquals("ticket:${hashFor(7L)}", served.ticket)
        assertEquals(1L, served.leaseGen)
        assertEquals(
            listOf(
                "import:/storage/a.jpg:fd:7:epoch=$epoch",
                "serve:${hashFor(7L)}:id=${imported.importId}:epoch=$epoch:res=$resId",
            ),
            native.calls,
        )
        assertIllegalArgument { bridge.serve(ProviderLease(8L, leaseTokenFor(8L), "not-a-hash"), 99L) }
        assertEquals(2, native.calls.size)
    }

    @Test
    fun `pause calls stopLease by generation without revoking imports`() {
        val native = RecordingNativeProvider()
        val bridge = IrohBlobsProviderBridge(native)
        val served = bridge.serve(lease(7L), bridge.beginServeReservation())

        bridge.pause(served)
        assertEquals(listOf("stop_lease:${served.leaseGen}"), native.events)
        assertEquals(TransferStatus.NoLease, bridge.transferStatus(served))
    }

    @Test
    fun `releaseRetention passes exact leaseGen without revoking`() {
        val native = RecordingNativeProvider()
        val bridge = IrohBlobsProviderBridge(native)
        val served = bridge.serve(lease(7L), bridge.beginServeReservation())

        bridge.releaseRetention(served)
        assertEquals(listOf("release_retention:${served.leaseGen}"), native.events)
    }

    @Test
    fun `next order keeps the native endpoint alive and advances leaseGen`() {
        val native = RecordingNativeProvider()
        val bridge = IrohBlobsProviderBridge(native)
        val s1 = bridge.serve(lease(7L), bridge.beginServeReservation())
        val s2 = bridge.serve(lease(8L), bridge.beginServeReservation())

        assertEquals(emptyList<String>(), native.events)
        assertEquals(1L, s1.leaseGen)
        assertEquals(2L, s2.leaseGen)
    }

    @Test
    fun `network change is forwarded to the native endpoint`() {
        val native = RecordingNativeProvider()
        IrohBlobsProviderBridge(native).networkChange()
        assertEquals(listOf("network_change"), native.events)
    }

    private inline fun assertIllegalArgument(block: () -> Unit) {
        try {
            block()
        } catch (_: IllegalArgumentException) {
            return
        }
        throw AssertionError("expected IllegalArgumentException")
    }

    private companion object {
        fun hashFor(orderId: Long) = orderId.toString(16).padStart(64, '0')
    }

    private fun lease(orderId: Long, importId: Long = 1L, epoch: Long = 0L) =
        ProviderLease(orderId, leaseTokenFor(orderId), hashFor(orderId), importId, epoch)

    private class RecordingNativeProvider : NativeIrohBlobsProvider {
        val calls = mutableListOf<String>()
        val events = mutableListOf<String>()
        private var nextRes = 0L
        private var nextGen = 0L

        override fun beginServeReservation(): Long = ++nextRes

        override fun importMedia(dataPath: String?, source: Any, expectedEpoch: Long): NativeMediaImport {
            calls += "import:$dataPath:$source:epoch=$expectedEpoch"
            return NativeMediaImport(hashFor(7L), 1, byReference = true, importId = 10L, revokeEpoch = expectedEpoch)
        }

        override fun serveLeased(hash: String, importId: Long, expectedEpoch: Long, reservationId: Long): NativeServedLease {
            calls += "serve:$hash:id=$importId:epoch=$expectedEpoch:res=$reservationId"
            return NativeServedLease("ticket:$hash", ++nextGen)
        }

        override fun stopLease(leaseGen: Long): Boolean {
            events += "stop_lease:$leaseGen"
            return true
        }

        override fun releaseLeaseRetention(leaseGen: Long): Boolean {
            events += "release_retention:$leaseGen"
            return true
        }

        override fun revoke() {
            events += "revoke"
        }

        override fun leaseHealthSnapshot(leaseGen: Long): TransferStatus = TransferStatus.NoLease

        override fun networkChange() {
            events += "network_change"
        }
    }
}
