// #1732 / M3 PR-3：严格 Fail-Closed 分批验真反证（INV-3）。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.proto.AssetVerifyPresentReply
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class CleanupVerifyTest {

    private fun hash(i: Int): String = i.toString(16).padStart(64, '0')

    private fun candidate(i: Int) = CleanupCandidate(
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
    )

    @Test
    fun `250 candidates split into 200 and 50 serial batches and all verified`() = runBlocking {
        val chunks = mutableListOf<List<String>>()
        val serial = mutableListOf<String>()
        val verifier = CleanupVerifier({ chunk ->
            serial += "start"
            chunks += chunk
            serial += "end"
            AssetVerifyPresentReply(verified = chunk, missing = emptyList())
        })
        val candidates = (1..250).map(::candidate)
        val outcome = verifier.verifyAll(candidates)

        assertEquals(listOf(200, 50), chunks.map { it.size })
        assertEquals(250, chunks.flatten().toSet().size)
        // 第一批完整结束后才开始第二批（严禁并发边验边删）。
        assertEquals(listOf("start", "end", "start", "end"), serial)
        assertTrue(outcome is VerifyOutcome.Ready)
        assertEquals(250, (outcome as VerifyOutcome.Ready).verified.size)
    }

    @Test
    fun `second batch failure aborts the whole run and never returns a releasable outcome`() = runBlocking {
        var calls = 0
        val verifier = CleanupVerifier({ chunk ->
            calls++
            if (calls == 2) throw CleanupAbort(CleanupFailure.TIMEOUT, "second batch timed out")
            AssetVerifyPresentReply(verified = chunk, missing = emptyList())
        })
        try {
            verifier.verifyAll((1..250).map(::candidate))
            fail("second batch failure must abort")
        } catch (abort: CleanupAbort) {
            assertEquals(CleanupFailure.TIMEOUT, abort.failure)
        }
        assertEquals(2, calls)
    }

    @Test
    fun `partial missing returns only verified candidates plus skipped count`() = runBlocking {
        val verifier = CleanupVerifier({ chunk ->
            AssetVerifyPresentReply(
                verified = chunk.filter { it != hash(2) },
                missing = chunk.filter { it == hash(2) },
            )
        })
        val outcome = verifier.verifyAll(listOf(candidate(1), candidate(2), candidate(3)))
        assertTrue(outcome is VerifyOutcome.Partial)
        val partial = outcome as VerifyOutcome.Partial
        assertEquals(listOf(1L, 3L), partial.verified.map { it.mediaId })
        assertEquals(1, partial.skipped)
    }

    @Test
    fun `all missing aborts with nothing verified so zero photos can be trashed`() = runBlocking {
        val verifier = CleanupVerifier({ chunk ->
            AssetVerifyPresentReply(verified = emptyList(), missing = chunk)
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
        val overlapping = CleanupVerifier({ chunk ->
            AssetVerifyPresentReply(verified = chunk, missing = chunk)
        })
        try {
            overlapping.verifyAll(listOf(candidate(1)))
            fail("overlap must abort")
        } catch (abort: CleanupAbort) {
            assertEquals(CleanupFailure.PROTOCOL_ERROR, abort.failure)
        }

        val incomplete = CleanupVerifier({ chunk ->
            AssetVerifyPresentReply(verified = emptyList(), missing = chunk.dropLast(1))
        })
        try {
            incomplete.verifyAll(listOf(candidate(1), candidate(2)))
            fail("incomplete union must abort")
        } catch (abort: CleanupAbort) {
            assertEquals(CleanupFailure.PROTOCOL_ERROR, abort.failure)
        }
    }

    @Test
    fun `empty candidate set never verifies and never releases`() = runBlocking {
        val verifier = CleanupVerifier({ error("must not call the desktop") })
        try {
            verifier.verifyAll(emptyList())
            fail("empty candidate set must abort")
        } catch (abort: CleanupAbort) {
            assertEquals(CleanupFailure.NOTHING_VERIFIED, abort.failure)
        }
    }

    @Test
    fun `duplicate hashes collapse to one wire hash`() = runBlocking {
        val seen = mutableListOf<List<String>>()
        val verifier = CleanupVerifier({ chunk ->
            seen += chunk
            AssetVerifyPresentReply(verified = chunk, missing = emptyList())
        })
        val a = candidate(1)
        val dup = a.copy(mediaId = 999L)
        val outcome = verifier.verifyAll(listOf(a, dup))
        assertEquals(1, seen.single().size)
        assertTrue(outcome is VerifyOutcome.Ready)
    }
}
