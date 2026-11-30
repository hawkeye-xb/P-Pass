// Live-daemon hello round trip (`just android-hello`, skipped when PPF_DAEMON_QR is unset),
// rebuilding peer address from relay URL just like PairFlow.kt.
package com.hawkeyexb.ppass.transport

import com.hawkeyexb.ppass.proto.Hello
import com.hawkeyexb.ppass.proto.Methods
import com.hawkeyexb.ppass.proto.ProtoJson
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.buildJsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test

class DaemonHelloTest {

    @Test
    fun helloRoundTripAgainstLiveDaemon() {
        val qr = System.getenv("PPF_DAEMON_QR")
        assumeTrue("PPF_DAEMON_QR not set — skipping live-daemon test", !qr.isNullOrBlank())

        runBlocking {
            // 与 PairFlow.pairWithQr 共用同一核心解析器（见 PairingQrAddr.kt）。
            val addr: PeerAddrParts = addrOf(qr!!)

            val client = DaemonClient()
            client.bind()
            try {
                val resp = client.call(addr, Methods.HELLO, buildJsonObject {})
                assertTrue("hello must succeed: ${resp.error}", resp.ok)
                val hello: Hello =
                    ProtoJson.decodeFromJsonElement(Hello.serializer(), resp.result!!)
                assertEquals(com.hawkeyexb.ppass.proto.PROTO_VER, hello.protoVer)
                assertTrue(
                    "daemon must announce thumbnail.v1: ${hello.capabilities}",
                    hello.capabilities.contains("thumbnail.v1"),
                )
                println("HELLO OK: ${hello.deviceName} caps=${hello.capabilities}")
            } finally {
                client.close()
            }
        }
    }
}
