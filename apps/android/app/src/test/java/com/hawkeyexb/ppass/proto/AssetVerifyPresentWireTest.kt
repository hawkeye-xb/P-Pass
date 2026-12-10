// #1732 / M3 PR-3：`asset.verify_present` 的 Kotlin 线格式必须与 Rust serde 字段名一致。
package com.hawkeyexb.ppass.proto

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class AssetVerifyPresentWireTest {

    private val hash = "ab".repeat(32)

    @Test
    fun `request encodes hashes and defaults to an empty list`() {
        val encoded = ProtoJson.encodeToJsonElement(
            AssetVerifyPresentRequest.serializer(),
            AssetVerifyPresentRequest(listOf(hash)),
        ) as JsonObject
        assertEquals(setOf("hashes"), encoded.keys)
        val hashes = encoded["hashes"] as JsonArray
        assertEquals(hash, (hashes.single() as JsonPrimitive).content)

        val empty = ProtoJson.decodeFromString(AssetVerifyPresentRequest.serializer(), "{}")
        assertEquals(emptyList<String>(), empty.hashes)
    }

    @Test
    fun `reply decodes verified and missing with Rust field names`() {
        val reply = ProtoJson.decodeFromString(
            AssetVerifyPresentReply.serializer(),
            """{"verified":["$hash"],"missing":[]}""",
        )
        assertEquals(listOf(hash), reply.verified)
        assertTrue(reply.missing.isEmpty())

        val encoded = ProtoJson.encodeToJsonElement(AssetVerifyPresentReply.serializer(), reply) as JsonObject
        assertEquals(hash, (encoded["verified"] as JsonArray).single().jsonPrimitive.content)
        assertEquals(emptyList<kotlinx.serialization.json.JsonElement>(), (encoded["missing"] as JsonArray).toList())
    }

    @Test
    fun `constants match the adopted protocol`() {
        assertEquals("asset.verify_present.v1", ASSET_VERIFY_PRESENT_V1)
        assertEquals("asset.verify_present", Methods.ASSET_VERIFY_PRESENT)
        assertEquals(200, VERIFY_PRESENT_BATCH_MAX)
    }
}
