package com.hawkeyexb.ppass.backup

import android.app.job.JobParameters
import android.content.Context
import com.hawkeyexb.ppass.backup.flow.TriggerReason
import com.hawkeyexb.ppass.backup.flow.requestFlowWake
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.transport.Pairing
import com.hawkeyexb.ppass.transport.PairingStore
import io.mockk.every
import io.mockk.just
import io.mockk.mockk
import io.mockk.mockkStatic
import io.mockk.runs
import io.mockk.unmockkStatic
import io.mockk.verify
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class MediaWatchJobPerfTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private lateinit var filesDir: File
    private lateinit var context: Context

    @Before
    fun setUp() {
        PLog.sink = PLog.Sink { _, _, _ -> }
        filesDir = tmp.newFolder("app-files")
        context = mockk(relaxed = true)
        every { context.applicationContext } returns context
        every { context.filesDir } returns filesDir

        mockkStatic("com.hawkeyexb.ppass.backup.MediaWatchJobKt")
        mockkStatic("com.hawkeyexb.ppass.backup.flow.AndroidFlowRuntimeKt")
    }

    @After
    fun tearDown() {
        unmockkStatic("com.hawkeyexb.ppass.backup.flow.AndroidFlowRuntimeKt")
        unmockkStatic("com.hawkeyexb.ppass.backup.MediaWatchJobKt")
        PLog.resetSink()
    }

    @Test
    fun `content_update_delay_is_5s_and_max_delay_is_30s`() {
        assertEquals(5_000L, CONTENT_UPDATE_DELAY_MS)
        assertEquals(30_000L, CONTENT_MAX_DELAY_MS)
    }

    @Test
    fun `media_watch_job_dispatches_single_workmanager_path_without_request_flow_wake`() {
        PairingStore(filesDir).save(
            Pairing(
                daemonNodeId = "node-1",
                daemonAddrToken = "tok",
                storageDeviceName = "Mac",
                pairedAt = 1L,
                pairingId = "pair-1",
            ),
        )
        AutoBackupPrefs(filesDir).set(requested = true, enabled = true)

        val dispatchCount = AtomicInteger(0)
        val wakeCount = AtomicInteger(0)
        val rescheduleCount = AtomicInteger(0)
        val finishedCount = AtomicInteger(0)
        val rescheduleLatch = CountDownLatch(1)

        every { dispatchWatchBackup(any()) } answers {
            dispatchCount.incrementAndGet()
        }
        every { requestFlowWake(any(), any()) } answers {
            wakeCount.incrementAndGet()
        }
        every { scheduleMediaWatchNow(any()) } answers {
            rescheduleCount.incrementAndGet()
            rescheduleLatch.countDown()
        }

        val job = mockk<MediaWatchJob>(relaxed = true)
        val params = mockk<JobParameters>(relaxed = true)
        every { job.applicationContext } returns context
        every { job.onStartJob(any()) } answers { callOriginal() }
        every { job.jobFinished(any(), any()) } answers {
            finishedCount.incrementAndGet()
        }

        assertTrue(job.onStartJob(params))
        assertTrue("MediaWatchJob 应在完成后以同 ID 重挂", rescheduleLatch.await(3, TimeUnit.SECONDS))
        assertEquals("仅走 dispatchWatchBackup 单路 WorkManager", 1, dispatchCount.get())
        assertEquals("禁止再调 requestFlowWake 造成双路重复唤醒", 0, wakeCount.get())
        assertEquals(1, rescheduleCount.get())
        assertEquals("同 ID schedule 接力重挂时不应同时调 jobFinished", 0, finishedCount.get())
    }

    @Test
    fun `media_watch_job_calls_job_finished_when_auto_backup_disabled`() {
        PairingStore(filesDir).save(
            Pairing(
                daemonNodeId = "node-1",
                daemonAddrToken = "tok",
                storageDeviceName = "Mac",
                pairedAt = 1L,
                pairingId = "pair-1",
            ),
        )
        AutoBackupPrefs(filesDir).set(requested = false, enabled = false)

        val dispatchCount = AtomicInteger(0)
        val wakeCount = AtomicInteger(0)
        val rescheduleCount = AtomicInteger(0)
        val finishedLatch = CountDownLatch(1)

        every { dispatchWatchBackup(any()) } answers {
            dispatchCount.incrementAndGet()
        }
        every { requestFlowWake(any(), any()) } answers {
            wakeCount.incrementAndGet()
        }
        every { scheduleMediaWatchNow(any()) } answers {
            rescheduleCount.incrementAndGet()
        }

        val job = mockk<MediaWatchJob>(relaxed = true)
        val params = mockk<JobParameters>(relaxed = true)
        every { job.applicationContext } returns context
        every { job.onStartJob(any()) } answers { callOriginal() }
        every { job.jobFinished(any(), any()) } answers {
            finishedLatch.countDown()
        }

        assertTrue(job.onStartJob(params))
        assertTrue("autoEnabled == false 不重挂分支必须调用 jobFinished(params, false)", finishedLatch.await(1500, TimeUnit.MILLISECONDS))
        assertEquals(0, dispatchCount.get())
        assertEquals(0, wakeCount.get())
        assertEquals(0, rescheduleCount.get())
        verify(exactly = 1) { job.jobFinished(params, false) }
    }

    @Test
    fun `media_watch_job_reschedules_same_id_even_when_dispatch_throws`() {
        PairingStore(filesDir).save(
            Pairing(
                daemonNodeId = "node-1",
                daemonAddrToken = "tok",
                storageDeviceName = "Mac",
                pairedAt = 1L,
                pairingId = "pair-1",
            ),
        )
        AutoBackupPrefs(filesDir).set(requested = true, enabled = true)

        val wakeCount = AtomicInteger(0)
        val rescheduleCount = AtomicInteger(0)
        val finishedCount = AtomicInteger(0)
        val rescheduleLatch = CountDownLatch(1)

        every { dispatchWatchBackup(any()) } throws RuntimeException("boom")
        every { requestFlowWake(any(), any()) } answers {
            wakeCount.incrementAndGet()
        }
        every { scheduleMediaWatchNow(any()) } answers {
            rescheduleCount.incrementAndGet()
            rescheduleLatch.countDown()
        }

        val job = mockk<MediaWatchJob>(relaxed = true)
        val params = mockk<JobParameters>(relaxed = true)
        every { job.applicationContext } returns context
        every { job.onStartJob(any()) } answers { callOriginal() }
        every { job.jobFinished(any(), any()) } answers {
            finishedCount.incrementAndGet()
        }

        assertTrue(job.onStartJob(params))
        assertTrue("即使派活异常也必须以同 ID 重挂", rescheduleLatch.await(3, TimeUnit.SECONDS))
        assertEquals(1, rescheduleCount.get())
        assertEquals(0, wakeCount.get())
        assertEquals(0, finishedCount.get())
    }
}
