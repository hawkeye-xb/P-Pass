// #1732 / M3 PR-3：500/批系统回收站与逐批即时落账反证（INV-4 / INV-M3-10）。
package com.hawkeyexb.ppass.backup.cleanup

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class CleanupTrashExecutorTest {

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

    @Test
    fun `api 29 is rejected and the trash submit callback is never called`() = runBlocking {
        var submitted = 0
        var released = 0
        val executor = CleanupTrashExecutor<String>(
            sdkInt = 29,
            submit = { submitted++; "sender" },
            launch = { true },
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
            submit = { uris ->
                submitted += uris
                "sender-${submitted.size}"
            },
            launch = {
                launchCalls++
                launchCalls == 1
            },
            release = { batch -> releasedBatches += batch.map { it.mediaId } },
        )

        val result = executor.run(candidates)

        assertEquals(listOf(500, 500), submitted.map { it.size })
        assertEquals("第 3 批不得发起", 2, submitted.size)
        assertEquals(listOf((1L..500L).toList()), releasedBatches)
        assertTrue(result is TrashRunResult.Cancelled)
        val cancelled = result as TrashRunResult.Cancelled
        assertEquals(500, cancelled.released.size)
        assertEquals(700, cancelled.remaining.size)
        assertEquals(2, cancelled.cancelledBatch)
        assertEquals(3, cancelled.batchCount)
        assertEquals((501L..1200L).toList(), cancelled.remaining.map { it.mediaId })
    }

    @Test
    fun `all confirmed batches are released immediately in order`() = runBlocking {
        val released = mutableListOf<List<Long>>()
        val order = mutableListOf<String>()
        val executor = CleanupTrashExecutor(
            sdkInt = 30,
            submit = { uris ->
                order += "submit-${uris.size}"
                "sender"
            },
            launch = {
                order += "launch"
                true
            },
            release = { batch ->
                order += "release-${batch.size}"
                released += batch.map { it.mediaId }
            },
        )
        val result = executor.run(candidates)

        assertTrue(result is TrashRunResult.Completed)
        assertEquals(1200, (result as TrashRunResult.Completed).released.size)
        assertEquals(listOf(500, 500, 200), released.map { it.size })
        assertEquals(
            listOf(
                "submit-500", "launch", "release-500",
                "submit-500", "launch", "release-500",
                "submit-200", "launch", "release-200",
            ),
            order,
        )
    }

    @Test
    fun `ledger failure after a confirmed trash keeps the completed system action in the result`() = runBlocking {
        var submitted = 0
        var released = 0
        val executor = CleanupTrashExecutor(
            sdkInt = 30,
            submit = { submitted++; "sender" },
            launch = { true },
            release = { batch ->
                if (submitted == 2) error("ledger write failed")
                released += batch.size
            },
        )
        val result = executor.run(candidates)

        assertTrue("账本失败必须如实返回失败结果", result is TrashRunResult.Failed)
        val failed = result as TrashRunResult.Failed
        assertEquals("ledger write failed", failed.cause.message)
        assertEquals(2, submitted)
        assertEquals("第 1 批已确认并落账，不得回滚", 500, released)
        assertEquals("第 2 批已确认进回收站，界面必须显示部分完成", 1000, failed.released.size)
        assertEquals(200, failed.remaining.size)
        assertEquals(2, failed.failedBatch)
    }

    @Test
    fun `revalidation runs immediately before every submit and drops changed candidates`() = runBlocking {
        val submitted = mutableListOf<List<String>>()
        var revalidated = 0
        val executor = CleanupTrashExecutor(
            sdkInt = 30,
            submit = { uris -> submitted += uris; "sender-${submitted.size}" },
            launch = { true },
            release = { },
            revalidate = { batch ->
                revalidated++
                if (revalidated == 1) {
                    // 第一批里 #1 在本机被原位编辑：必须剔除，只提交其余 499 张。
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
        assertEquals(1199, result.released.size)
    }

    @Test
    fun `stop signal between batches keeps the confirmed batch and never submits later batches`() = runBlocking {
        var continueBatches = true
        var releaseCalls = 0
        val executor = CleanupTrashExecutor(
            sdkInt = 30,
            submit = { uris -> "sender-${uris.size}" },
            launch = {
                // 第一批确认后用户退出页面。
                continueBatches = false
                true
            },
            release = { releaseCalls++ },
            shouldContinue = { continueBatches },
        )

        val result = executor.run(candidates)

        assertTrue(result is TrashRunResult.Cancelled)
        val cancelled = result as TrashRunResult.Cancelled
        assertEquals(1, releaseCalls)
        assertEquals("已确认的第一批仍完成落账", 500, cancelled.released.size)
        assertEquals(700, cancelled.remaining.size)
        assertEquals(2, cancelled.cancelledBatch)
    }

    @Test
    fun `progress reports every batch with size and total`() = runBlocking {
        val progress = mutableListOf<List<Int>>()
        val executor = CleanupTrashExecutor(
            sdkInt = 30,
            submit = { "sender" },
            launch = { true },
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
