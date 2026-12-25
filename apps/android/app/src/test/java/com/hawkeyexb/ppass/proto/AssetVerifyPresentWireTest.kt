// #1732 / #2478：`asset.verify_present` 与 `VerifyBinding` 的 Kotlin 线格式必须与 Rust serde 字段名一致。
package com.hawkeyexb.ppass.proto

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AssetVerifyPresentWireTest {

    private val hash = "ab".repeat(32)
    private val sampleBinding = VerifyBinding(
        pairingId = "pair-1",
        libraryId = "0123456789abcdef0123456789abcdef",
        daemonInstanceId = "fedcba9876543210fedcba9876543210",
        rootFingerprint = "aa".repeat(32),
    )

    @Test
    fun `request omits expected_binding when null and round-trips bound payload`() {
        val legacyEncoded = ProtoJson.encodeToJsonElement(
            AssetVerifyPresentRequest.serializer(),
            AssetVerifyPresentRequest(listOf(hash)),
        ) as JsonObject
        assertEquals(setOf("hashes"), legacyEncoded.keys)
        assertFalse(legacyEncoded.containsKey("expected_binding"))
        val hashes = legacyEncoded["hashes"] as JsonArray
        assertEquals(hash, (hashes.single() as JsonPrimitive).content)

        val empty = ProtoJson.decodeFromString(AssetVerifyPresentRequest.serializer(), "{}")
        assertEquals(emptyList<String>(), empty.hashes)
        assertNull(empty.expectedBinding)

        val boundReq = AssetVerifyPresentRequest(listOf(hash), expectedBinding = sampleBinding)
        val boundEncoded = ProtoJson.encodeToJsonElement(
            AssetVerifyPresentRequest.serializer(),
            boundReq,
        ) as JsonObject
        assertEquals(setOf("hashes", "expected_binding"), boundEncoded.keys)
        val bindingObj = boundEncoded["expected_binding"] as JsonObject
        assertEquals("pair-1", bindingObj["pairing_id"]?.jsonPrimitive?.content)
        assertEquals("0123456789abcdef0123456789abcdef", bindingObj["library_id"]?.jsonPrimitive?.content)
        assertEquals("fedcba9876543210fedcba9876543210", bindingObj["daemon_instance_id"]?.jsonPrimitive?.content)
        assertEquals("aa".repeat(32), bindingObj["root_fingerprint"]?.jsonPrimitive?.content)
        val decoded = ProtoJson.decodeFromJsonElement(AssetVerifyPresentRequest.serializer(), boundEncoded)
        assertEquals(boundReq, decoded)
    }

    @Test
    fun `reply decodes legacy and bound responses with Rust field names`() {
        val legacyReply = ProtoJson.decodeFromString(
            AssetVerifyPresentReply.serializer(),
            """{"verified":["$hash"],"missing":[]}""",
        )
        assertEquals(listOf(hash), legacyReply.verified)
        assertTrue(legacyReply.missing.isEmpty())
        assertNull(legacyReply.binding)

        val boundReply = ProtoJson.decodeFromString(
            AssetVerifyPresentReply.serializer(),
            """{"verified":["$hash"],"missing":[],"binding":{"pairing_id":"pair-1","library_id":"0123456789abcdef0123456789abcdef","daemon_instance_id":"fedcba9876543210fedcba9876543210","root_fingerprint":"${"aa".repeat(32)}","future_field":1}}""",
        )
        assertEquals(sampleBinding, boundReply.binding)
        assertTrue(boundReply.binding!!.isComplete())

        val partialBinding = ProtoJson.decodeFromString(
            VerifyBinding.serializer(),
            """{"pairing_id":"pair-1"}""",
        )
        assertFalse(partialBinding.isComplete())

        val encoded = ProtoJson.encodeToJsonElement(AssetVerifyPresentReply.serializer(), boundReply) as JsonObject
        assertEquals(hash, (encoded["verified"] as JsonArray).single().jsonPrimitive.content)
        assertEquals(emptyList<kotlinx.serialization.json.JsonElement>(), (encoded["missing"] as JsonArray).toList())
        assertTrue(encoded.containsKey("binding"))
    }

    @Test
    fun `constants match the adopted protocol`() {
        assertEquals("asset.verify_present.v1", ASSET_VERIFY_PRESENT_V1)
        assertEquals("asset.verify_present.bound.v1", ASSET_VERIFY_PRESENT_BOUND_V1)
        assertEquals("asset.verify_present", Methods.ASSET_VERIFY_PRESENT)
        assertEquals(200, VERIFY_PRESENT_BATCH_MAX)
    }
}
