// #1732 / #2478：严格 Fail-Closed 强绑定分批验真反证（INV-2478-1..3 / 0-199-200-201 批界 / Live Photo 双件）。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.proto.AssetVerifyPresentReply
import com.hawkeyexb.ppass.proto.VerifyBinding
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class CleanupVerifyTest {

    private val bindingA = VerifyBinding(
        pairingId = "pair-1",
        libraryId = "0123456789abcdef0123456789abcdef",
        daemonInstanceId = "fedcba9876543210fedcba9876543210",
        rootFingerprint = "aa".repeat(32),
    )

    private val bindingB = bindingA.copy(rootFingerprint = "bb".repeat(32))

    private fun hash(i: Int): String = i.toString(16).padStart(64, '0')

    private fun candidate(i: Int, companionHash: String? = null) = CleanupCandidate(
        mediaId = i.toLong(),
        bucketId = 10L,
        uri = "content://media/external/images/media/$i",
        contentHash = hash(i),
        bytes = 4096L,
        sourceVersion = "100:4096",
        protectAnchorMs = 1L,
        takenAtMs = 1L,
        isFavorite = false,
        origin = CleanupOrigin.BACKUP_LEDGER,
        mimeType = "image/jpeg",
        companionHash = companionHash,
    )

    @Test
    fun `250 candidates lock binding on first chunk and send expected_binding on remaining chunks`() = runBlocking {
        val chunks = mutableListOf<List<String>>()
        val expectedBindings = mutableListOf<VerifyBinding?>()
        val serial = mutableListOf<String>()
        val verifier = CleanupVerifier({ chunk, expected ->
            serial += "start"
            chunks += chunk
            expectedBindings += expected
            serial += "end"
            AssetVerifyPresentReply(verified = chunk, missing = emptyList(), binding = bindingA)
        })
        val candidates = (1..250).map { candidate(it) }
        val outcome = verifier.verifyAll(candidates, expectedPairingId = bindingA.pairingId)

        assertEquals(listOf(200, 50), chunks.map { it.size })
        assertEquals(250, chunks.flatten().toSet().size)
        assertNull("第 1 块尚未锁绑定，不携带 expected_binding", expectedBindings[0])
        assertEquals("后续分块必须携带第 1 块锁定的 planBinding", bindingA, expectedBindings[1])
        assertEquals(listOf("start", "end", "start", "end"), serial)
        assertTrue(outcome is VerifyOutcome.Ready)
        assertEquals(250, (outcome as VerifyOutcome.Ready).verified.size)
        assertEquals(bindingA, outcome.binding)
    }

    @Test
    fun `batch boundaries 0 199 200 201 enforce exact chunking and binding propagation`() = runBlocking {
        // 0
        var zeroCalls = 0
        val verifier0 = CleanupVerifier({ _, _ ->
            zeroCalls++
            AssetVerifyPresentReply(emptyList(), emptyList(), bindingA)
        })
        val err0 = runCatching { verifier0.verifyAll(emptyList()) }.exceptionOrNull() as? CleanupAbort
        assertEquals(CleanupFailure.NOTHING_VERIFIED, err0?.failure)
        assertEquals(0, zeroCalls)

        // 199 -> [199]
        val chunks199 = mutableListOf<Int>()
        val v199 = CleanupVerifier({ chunk, _ ->
            chunks199 += chunk.size
            AssetVerifyPresentReply(verified = chunk, missing = emptyList(), binding = bindingA)
        })
        assertEquals(199, (v199.verifyAll((1..199).map { candidate(it) }) as VerifyOutcome.Ready).verified.size)
        assertEquals(listOf(199), chunks199)

        // 200 -> [200]
        val chunks200 = mutableListOf<Int>()
        val v200 = CleanupVerifier({ chunk, _ ->
            chunks200 += chunk.size
            AssetVerifyPresentReply(verified = chunk, missing = emptyList(), binding = bindingA)
        })
        assertEquals(200, (v200.verifyAll((1..200).map { candidate(it) }) as VerifyOutcome.Ready).verified.size)
        assertEquals(listOf(200), chunks200)

        // 201 -> [200, 1] with binding carried on chunk 2
        val chunks201 = mutableListOf<Pair<Int, VerifyBinding?>>()
        val v201 = CleanupVerifier({ chunk, expected ->
            chunks201 += chunk.size to expected
            AssetVerifyPresentReply(verified = chunk, missing = emptyList(), binding = bindingA)
        })
        assertEquals(201, (v201.verifyAll((1..201).map { candidate(it) }) as VerifyOutcome.Ready).verified.size)
        assertEquals(listOf(200 to null, 1 to bindingA), chunks201)
    }

    @Test
    fun `binding drift or missing binding aborts immediately`() = runBlocking {
        // 缺失 binding
        val missingBinding = CleanupVerifier({ chunk, _ ->
            AssetVerifyPresentReply(verified = chunk, missing = emptyList(), binding = null)
        })
        val missingErr = runCatching { missingBinding.verifyAll(listOf(candidate(1))) }.exceptionOrNull() as? CleanupAbort
        assertEquals(CleanupFailure.PROTOCOL_ERROR, missingErr?.failure)

        // 第 2 块 binding 变化（如中途换盘或挪库）
        var calls = 0
        val drifted = CleanupVerifier({ chunk, _ ->
            calls++
            AssetVerifyPresentReply(
                verified = chunk,
                missing = emptyList(),
                binding = if (calls == 1) bindingA else bindingB,
            )
        })
        val driftErr = runCatching { drifted.verifyAll((1..205).map { candidate(it) }) }.exceptionOrNull() as? CleanupAbort
        assertEquals(CleanupFailure.PROTOCOL_ERROR, driftErr?.failure)
        assertEquals(2, calls)
    }

    @Test
    fun `live photo with missing companion video is never eligible in initial or per-batch verify`() = runBlocking {
        val primary = hash(1)
        val companion = hash(1001)
        val livePhoto = candidate(1, companionHash = companion)

        // 初验：主图在场但伴随视频缺失 → 整组不可释放（NOTHING_VERIFIED）
        val initialMissingCompanion = CleanupVerifier({ chunk, _ ->
            AssetVerifyPresentReply(
                verified = chunk.filter { it != companion },
                missing = chunk.filter { it == companion },
                binding = bindingA,
            )
        })
        val initErr = runCatching { initialMissingCompanion.verifyAll(listOf(livePhoto)) }.exceptionOrNull() as? CleanupAbort
        assertEquals(CleanupFailure.NOTHING_VERIFIED, initErr?.failure)

        // 每批强绑定复核：伴随视频缺失 → 立即中止
        val batchMissingCompanion = CleanupVerifier({ chunk, expected ->
            assertEquals(bindingA, expected)
            AssetVerifyPresentReply(
                verified = chunk.filter { it != companion },
                missing = chunk.filter { it == companion },
                binding = bindingA,
            )
        })
        val batchErr = runCatching { batchMissingCompanion.verifyBoundBatch(listOf(livePhoto), bindingA) }.exceptionOrNull() as? CleanupAbort
        assertEquals(CleanupFailure.NOTHING_VERIFIED, batchErr?.failure)

        // 正例：主图 + 伴随视频双件同时显式命中 verified → 放行
        val bothPresent = CleanupVerifier({ chunk, _ ->
            assertTrue(primary in chunk && companion in chunk)
            AssetVerifyPresentReply(verified = chunk, missing = emptyList(), binding = bindingA)
        })
        val ok = bothPresent.verifyAll(listOf(livePhoto)) as VerifyOutcome.Ready
        assertEquals(listOf(1L), ok.verified.map { it.mediaId })
        bothPresent.verifyBoundBatch(listOf(livePhoto), bindingA)
    }

    @Test
    fun `second batch failure aborts the whole run and never returns a releasable outcome`() = runBlocking {
        var calls = 0
        val verifier = CleanupVerifier({ chunk, _ ->
            calls++
            if (calls == 2) throw CleanupAbort(CleanupFailure.TIMEOUT, "second batch timed out")
            AssetVerifyPresentReply(verified = chunk, missing = emptyList(), binding = bindingA)
        })
        try {
            verifier.verifyAll((1..250).map { candidate(it) })
            fail("second batch failure must abort")
        } catch (abort: CleanupAbort) {
            assertEquals(CleanupFailure.TIMEOUT, abort.failure)
        }
        assertEquals(2, calls)
    }

    @Test
    fun `partial missing returns only verified candidates plus skipped count and binding`() = runBlocking {
        val verifier = CleanupVerifier({ chunk, _ ->
            AssetVerifyPresentReply(
                verified = chunk.filter { it != hash(2) },
                missing = chunk.filter { it == hash(2) },
                binding = bindingA,
            )
        })
        val outcome = verifier.verifyAll(listOf(candidate(1), candidate(2), candidate(3)))
        assertTrue(outcome is VerifyOutcome.Partial)
        val partial = outcome as VerifyOutcome.Partial
        assertEquals(listOf(1L, 3L), partial.verified.map { it.mediaId })
        assertEquals(1, partial.skipped)
        assertEquals(bindingA, partial.binding)
    }

    @Test
    fun `all missing aborts with nothing verified so zero photos can be trashed`() = runBlocking {
        val verifier = CleanupVerifier({ chunk, _ ->
            AssetVerifyPresentReply(verified = emptyList(), missing = chunk, binding = bindingA)
        })
        try {
            verifier.verifyAll(listOf(candidate(1), candidate(2)))
            fail("all-missing must abort")
        } catch (abort: CleanupAbort) {
            assertEquals(CleanupFailure.NOTHING_VERIFIED, abort.failure)
        }
    }

    @Test
    fun `overlapping or incomplete reply fails closed as a protocol error`() = runBlocking {
        val overlapping = CleanupVerifier({ chunk, _ ->
            AssetVerifyPresentReply(verified = chunk, missing = chunk, binding = bindingA)
        })
        try {
            overlapping.verifyAll(listOf(candidate(1)))
            fail("overlap must abort")
        } catch (abort: CleanupAbort) {
            assertEquals(CleanupFailure.PROTOCOL_ERROR, abort.failure)
        }

        val incomplete = CleanupVerifier({ chunk, _ ->
            AssetVerifyPresentReply(verified = emptyList(), missing = chunk.dropLast(1), binding = bindingA)
        })
        try {
            incomplete.verifyAll(listOf(candidate(1), candidate(2)))
            fail("incomplete union must abort")
        } catch (abort: CleanupAbort) {
            assertEquals(CleanupFailure.PROTOCOL_ERROR, abort.failure)
        }
    }

    @Test
    fun `duplicate hashes collapse to one wire hash`() = runBlocking {
        val seen = mutableListOf<List<String>>()
        val verifier = CleanupVerifier({ chunk, _ ->
            seen += chunk
            AssetVerifyPresentReply(verified = chunk, missing = emptyList(), binding = bindingA)
        })
        val a = candidate(1)
        val dup = a.copy(mediaId = 999L)
        val outcome = verifier.verifyAll(listOf(a, dup))
        assertEquals(1, seen.single().size)
        assertTrue(outcome is VerifyOutcome.Ready)
    }
}
