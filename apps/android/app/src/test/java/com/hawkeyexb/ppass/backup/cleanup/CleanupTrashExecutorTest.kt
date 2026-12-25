// #1732 / #2478：500/批系统回收站 5 步强绑定提交、探针归属与分离结果反证。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.proto.VerifyBinding
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class CleanupTrashExecutorTest {

    private val binding = VerifyBinding(
        pairingId = "pair-1",
        libraryId = "0123456789abcdef0123456789abcdef",
        daemonInstanceId = "fedcba9876543210fedcba9876543210",
        rootFingerprint = "aa".repeat(32),
    )

    private fun candidate(i: Int) = CleanupCandidate(
        mediaId = i.toLong(),
        bucketId = 10L,
        uri = "content://media/external/images/media/$i",
        contentHash = i.toString(16).padStart(64, '0'),
        bytes = 1024L,
        sourceVersion = "100:1024",
        protectAnchorMs = 1L,
        takenAtMs = 1L,
        isFavorite = false,
        origin = CleanupOrigin.BACKUP_LEDGER,
        mimeType = "image/jpeg",
    )

    private val candidates = (1..1200).map(::candidate)

    private suspend fun approveLaunch(batchLaunch: TrashBatchLaunch<String>): TrashLaunchOutcome {
        val failure = batchLaunch.finalHandoffCheck()
        if (failure != null) {
            batchLaunch.onBeforeLaunchAborted()
            return TrashLaunchOutcome.AbortedBeforeLaunch(failure)
        }
        return TrashLaunchOutcome.Approved
    }

    @Test
    fun `api 29 is rejected and the trash submit callback is never called`() = runBlocking {
        var submitted = 0
        var released = 0
        val executor = CleanupTrashExecutor<String>(
            sdkInt = 29,
            planBinding = binding,
            verifyBoundBatch = { _, _ -> },
            submit = { submitted++; "sender" },
            launch = { approveLaunch(it) },
            probeTrashedIds = { it.toSet() },
            release = { released += it.size },
        )
        try {
            executor.run(candidates.take(5))
            fail("API 29 must be rejected")
        } catch (abort: CleanupAbort) {
            assertTrue("业务层必须返回 UnsupportedOsVersion", abort is UnsupportedOsVersionException)
            assertEquals(CleanupFailure.UNSUPPORTED_OS, abort.failure)
        }
        assertEquals(0, submitted)
        assertEquals(0, released)
    }

    @Test
    fun `1200 candidates split 500 500 200 and cancelling batch two keeps batch one`() = runBlocking {
        val submitted = mutableListOf<List<String>>()
        val releasedBatches = mutableListOf<List<Long>>()
        var launchCalls = 0
        val executor = CleanupTrashExecutor(
            sdkInt = 30,
            planBinding = binding,
            verifyBoundBatch = { _, _ -> },
            submit = { uris ->
                submitted += uris
                "sender-${submitted.size}"
            },
            launch = { batchLaunch ->
                launchCalls++
                if (launchCalls == 1) approveLaunch(batchLaunch) else TrashLaunchOutcome.Cancelled
            },
            probeTrashedIds = { it.toSet() },
            release = { batch -> releasedBatches += batch.map { it.mediaId } },
        )

        val result = executor.run(candidates)

        assertEquals(listOf(500, 500), submitted.map { it.size })
        assertEquals("第 3 批不得发起", 2, submitted.size)
        assertEquals(listOf((1L..500L).toList()), releasedBatches)
        assertTrue(result is TrashRunResult.Cancelled)
        val cancelled = result as TrashRunResult.Cancelled
        assertEquals(500, cancelled.systemDeletedCount)
        assertFalse(cancelled.ledgerCommitFailed)
        assertEquals(500, cancelled.released.size)
        assertEquals(700, cancelled.remaining.size)
        assertEquals(2, cancelled.cancelledBatch)
        assertEquals(3, cancelled.batchCount)
        assertEquals((501L..1200L).toList(), cancelled.remaining.map { it.mediaId })
    }

    @Test
    fun `all confirmed batches follow strict 5-step order`() = runBlocking {
        val released = mutableListOf<List<Long>>()
        val order = mutableListOf<String>()
        val journal = InMemoryCleanupTrashJournalStore(
            onBeforeWrite = { entry -> order += "journal-${entry.phase.name}-${entry.items.size}" },
        )
        val executor = CleanupTrashExecutor(
            sdkInt = 30,
            planBinding = binding,
            verifyBoundBatch = { batch, b ->
                assertEquals(binding, b)
                order += "verify-${batch.size}"
            },
            submit = { uris ->
                order += "submit-${uris.size}"
                "sender"
            },
            launch = { batchLaunch ->
                assertEquals(null, batchLaunch.finalHandoffCheck())
                order += "launch"
                TrashLaunchOutcome.Approved
            },
            probeTrashedIds = { ids ->
                order += "probe-${ids.size}"
                ids.toSet()
            },
            release = { batch ->
                order += "release-${batch.size}"
                released += batch.map { it.mediaId }
            },
            journal = journal,
        )
        val result = executor.run(candidates)

        assertTrue(result is TrashRunResult.Completed)
        val completed = result as TrashRunResult.Completed
        assertEquals(1200, completed.systemDeletedCount)
        assertFalse(completed.ledgerCommitFailed)
        assertEquals(listOf(500, 500, 200), released.map { it.size })
        assertEquals(null, journal.load())
        assertEquals(
            listOf(
                "verify-500", "submit-500", "journal-SUBMITTED_UNKNOWN-500", "launch", "probe-500", "journal-SYSTEM_CONFIRMED-500", "release-500",
                "verify-500", "submit-500", "journal-SUBMITTED_UNKNOWN-500", "launch", "probe-500", "journal-SYSTEM_CONFIRMED-500", "release-500",
                "verify-200", "submit-200", "journal-SUBMITTED_UNKNOWN-200", "launch", "probe-200", "journal-SYSTEM_CONFIRMED-200", "release-200",
            ),
            order,
        )
    }

    @Test
    fun `ledger failure after confirmed trash keeps systemDeletedCount sets ledgerCommitFailed and preserves SYSTEM_CONFIRMED`() = runBlocking {
        var submitted = 0
        var released = 0
        val journal = InMemoryCleanupTrashJournalStore()
        val executor = CleanupTrashExecutor(
            sdkInt = 30,
            planBinding = binding,
            verifyBoundBatch = { _, _ -> },
            submit = { submitted++; "sender" },
            launch = { approveLaunch(it) },
            probeTrashedIds = { it.toSet() },
            release = { batch ->
                if (submitted == 2) error("ledger write failed")
                released += batch.size
            },
            journal = journal,
        )
        val result = executor.run(candidates)

        assertTrue("账本失败必须如实返回失败结果", result is TrashRunResult.Failed)
        val failed = result as TrashRunResult.Failed
        assertEquals("ledger write failed", failed.cause.message)
        assertEquals(2, submitted)
        assertEquals("第 1 批已确认并落账，不得回滚", 500, released)
        assertEquals("第 2 批已由系统+探针确认进回收站，systemDeletedCount 必须准确分离保留", 1000, failed.systemDeletedCount)
        assertTrue("必须显式标记 ledgerCommitFailed=true", failed.ledgerCommitFailed)
        assertEquals(200, failed.remaining.size)
        assertEquals(2, failed.failedBatch)
        assertEquals(
            "落账失败时必须保留 SYSTEM_CONFIRMED 槽位以便下次先幂等补账",
            TrashJournalPhase.SYSTEM_CONFIRMED,
            journal.load()?.phase,
        )
    }

    @Test
    fun `revalidation runs before submit and drops changed candidates`() = runBlocking {
        val submitted = mutableListOf<List<String>>()
        var revalidated = 0
        val executor = CleanupTrashExecutor(
            sdkInt = 30,
            planBinding = binding,
            verifyBoundBatch = { _, _ -> },
            submit = { uris -> submitted += uris; "sender-${submitted.size}" },
            launch = { approveLaunch(it) },
            probeTrashedIds = { it.toSet() },
            release = { },
            revalidate = { batch ->
                revalidated++
                if (revalidated == 1) {
                    batch.filter { it.mediaId != 1L }
                } else {
                    batch
                }
            },
        )

        val result = executor.run(candidates) as TrashRunResult.Completed

        assertEquals(3, revalidated)
        assertEquals(499, submitted.first().size)
        assertTrue(submitted.first().none { it.endsWith("/1") })
        assertEquals(1, result.skipped.size)
        assertEquals(1L, result.skipped.single().mediaId)
        assertEquals(1199, result.systemDeletedCount)
    }

    @Test
    fun `stop signal between batches keeps confirmed batch and never submits later batches`() = runBlocking {
        var continueBatches = true
        var releaseCalls = 0
        val executor = CleanupTrashExecutor(
            sdkInt = 30,
            planBinding = binding,
            verifyBoundBatch = { _, _ -> },
            submit = { uris -> "sender-${uris.size}" },
            launch = { batchLaunch ->
                val out = approveLaunch(batchLaunch)
                continueBatches = false
                out
            },
            probeTrashedIds = { it.toSet() },
            release = { releaseCalls++ },
            shouldContinue = { continueBatches },
        )

        val result = executor.run(candidates)

        assertTrue(result is TrashRunResult.Cancelled)
        val cancelled = result as TrashRunResult.Cancelled
        assertEquals(1, releaseCalls)
        assertEquals("已确认的第一批仍完成落账", 500, cancelled.systemDeletedCount)
        assertEquals(700, cancelled.remaining.size)
        assertEquals(2, cancelled.cancelledBatch)
    }

    @Test
    fun `progress reports every batch with size and total`() = runBlocking {
        val progress = mutableListOf<List<Int>>()
        val executor = CleanupTrashExecutor(
            sdkInt = 30,
            planBinding = binding,
            verifyBoundBatch = { _, _ -> },
            submit = { "sender" },
            launch = { approveLaunch(it) },
            probeTrashedIds = { it.toSet() },
            release = { },
            onProgress = { index, count, size, total -> progress += listOf(index, count, size, total) },
        )
        executor.run(candidates)
        assertEquals(
            listOf(
                listOf(1, 3, 500, 1200),
                listOf(2, 3, 500, 1200),
                listOf(3, 3, 200, 1200),
            ),
            progress,
        )
    }
}
