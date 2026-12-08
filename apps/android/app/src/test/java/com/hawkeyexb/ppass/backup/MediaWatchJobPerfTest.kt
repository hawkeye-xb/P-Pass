package com.hawkeyexb.ppass.backup

import android.app.job.JobParameters
import android.content.Context
import androidx.work.Constraints
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequest
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.WorkRequest
import com.google.common.util.concurrent.ListenableFuture
import com.hawkeyexb.ppass.backup.flow.TriggerReason
import com.hawkeyexb.ppass.backup.flow.requestFlowWake
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.transport.Pairing
import com.hawkeyexb.ppass.transport.PairingStore
import io.mockk.every
import io.mockk.just
import io.mockk.mockk
import io.mockk.mockkObject
import io.mockk.mockkStatic
import io.mockk.runs
import io.mockk.unmockkObject
import io.mockk.unmockkStatic
import io.mockk.verify
import java.io.File
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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

    @Test
    fun `reschedule_auto_backup_updates_pending_watch_work_constraints_on_wifi_only_toggle`() {
        AutoBackupPrefs(filesDir).set(requested = true, enabled = true)
        BackupSettings(filesDir).save(wifiOnly = false)

        unmockkStatic("com.hawkeyexb.ppass.backup.MediaWatchJobKt")
        mockkObject(WorkManager.Companion)
        mockkStatic("com.hawkeyexb.ppass.backup.BackupWorkerKt")
        try {
            val specs = mutableListOf<BackupConstraintsSpec>()
            every { constraintsOf(any(), any()) } answers {
                val spec = firstArg<BackupConstraintsSpec>()
                specs += spec
                Constraints.Builder()
                    .setRequiredNetworkType(if (spec.requiresUnmetered) NetworkType.UNMETERED else NetworkType.CONNECTED)
                    .setRequiresBatteryNotLow(spec.requiresBatteryNotLow)
                    .build()
            }

            val enqueuedId = UUID.randomUUID()
            val doneId = UUID.randomUUID()
            val infosFuture = mockk<ListenableFuture<List<WorkInfo>>>(relaxed = true)
            every { infosFuture.get() } returns listOf(
                WorkInfo(enqueuedId, WorkInfo.State.ENQUEUED, emptySet()),
                WorkInfo(doneId, WorkInfo.State.SUCCEEDED, emptySet()),
            )

            val updatedRequests = mutableListOf<WorkRequest>()
            val updateLatch = CountDownLatch(1)
            val updateFuture = mockk<ListenableFuture<WorkManager.UpdateResult>>(relaxed = true)
            every { updateFuture.get() } returns WorkManager.UpdateResult.APPLIED_IMMEDIATELY

            val wm = mockk<WorkManager>(relaxed = true)
            every { wm.getWorkInfosForUniqueWork(MEDIA_WATCH_BACKUP_WORK_NAME) } returns infosFuture
            every { wm.updateWork(any()) } answers {
                updatedRequests += firstArg<WorkRequest>()
                updateLatch.countDown()
                updateFuture
            }
            every { WorkManager.getInstance(any()) } returns wm

            rescheduleAutoBackup(context)

            assertTrue("关闭 wifiOnly 后 rescheduleAutoBackup 必须原地更新 ENQUEUED watch work", updateLatch.await(3, TimeUnit.SECONDS))
            assertEquals(1, updatedRequests.size)
            assertEquals("只应更新仍在等待中的 ENQUEUED work ID，不碰终态 SUCCEEDED", enqueuedId, updatedRequests.single().id)
            assertFalse("更新后的 watch work 约束必须改为允许蜂窝网络（requiresUnmetered=false）", specs.last().requiresUnmetered)
            assertTrue(specs.last().requiresBatteryNotLow)
            verify(exactly = 0) { wm.enqueueUniqueWork(MEDIA_WATCH_BACKUP_WORK_NAME, any(), any<OneTimeWorkRequest>()) }
            verify(exactly = 0) { wm.cancelUniqueWork(MEDIA_WATCH_BACKUP_WORK_NAME) }
        } finally {
            unmockkStatic("com.hawkeyexb.ppass.backup.BackupWorkerKt")
            unmockkObject(WorkManager.Companion)
            mockkStatic("com.hawkeyexb.ppass.backup.MediaWatchJobKt")
        }
    }

    @Test
    fun `refresh_pending_watch_constraints_updates_only_enqueued_and_blocked_and_respects_disabled_auto_backup`() {
        unmockkStatic("com.hawkeyexb.ppass.backup.MediaWatchJobKt")
        try {
            val fixedId = UUID.randomUUID()
            val reqWithFixedId = backupWorkRequest(
                BackupConstraintsSpec(requiresBatteryNotLow = false, requiresUnmetered = false),
                conditionWake = true,
                id = fixedId,
            )
            assertEquals("backupWorkRequest(id = ...) 必须保留传入 WorkRequest ID 以便 updateWork 原地更新", fixedId, reqWithFixedId.id)

            val wm = mockk<WorkManager>(relaxed = true)
            val specs = mutableListOf<BackupConstraintsSpec>()
            val buildTestRequest: (BackupConstraintsSpec, UUID) -> OneTimeWorkRequest = { spec, id ->
                specs += spec
                OneTimeWorkRequestBuilder<BackupWorker>()
                    .setId(id)
                    .setConstraints(
                        Constraints.Builder()
                            .setRequiredNetworkType(if (spec.requiresUnmetered) NetworkType.UNMETERED else NetworkType.CONNECTED)
                            .setRequiresBatteryNotLow(spec.requiresBatteryNotLow)
                            .build(),
                    )
                    .build()
            }

            // 场景 1：wifiOnly = true + [RUNNING, BLOCKED] → 只更新 BLOCKED 且不打断 RUNNING
            AutoBackupPrefs(filesDir).set(requested = true, enabled = true)
            BackupSettings(filesDir).save(wifiOnly = true)
            val runId = UUID.randomUUID()
            val blockedId = UUID.randomUUID()
            val blockedFuture = mockk<ListenableFuture<List<WorkInfo>>>(relaxed = true)
            every { blockedFuture.get() } returns listOf(
                WorkInfo(runId, WorkInfo.State.RUNNING, emptySet()),
                WorkInfo(blockedId, WorkInfo.State.BLOCKED, emptySet()),
            )
            val updatedRequests = mutableListOf<WorkRequest>()
            val appliedFuture = mockk<ListenableFuture<WorkManager.UpdateResult>>(relaxed = true)
            every { appliedFuture.get() } returns WorkManager.UpdateResult.APPLIED_IMMEDIATELY
            every { wm.getWorkInfosForUniqueWork(MEDIA_WATCH_BACKUP_WORK_NAME) } returns blockedFuture
            every { wm.updateWork(any()) } answers {
                updatedRequests += firstArg<WorkRequest>()
                appliedFuture
            }

            val updatedCount = refreshPendingWatchBackupConstraints(context, wm, buildTestRequest)
            assertEquals(1, updatedCount)
            assertEquals(listOf(blockedId), updatedRequests.map { it.id })
            assertEquals(listOf(BackupConstraintsSpec(requiresBatteryNotLow = true, requiresUnmetered = true)), specs)
            verify(exactly = 0) { wm.enqueueUniqueWork(any(), any(), any<OneTimeWorkRequest>()) }
            verify(exactly = 0) { wm.cancelUniqueWork(any()) }

            // 场景 2：无待跑（空列表 或 仅 RUNNING + SUCCEEDED）→ 返回 0 且 0 次 updateWork / 入队
            updatedRequests.clear()
            specs.clear()
            val noPendingFuture = mockk<ListenableFuture<List<WorkInfo>>>(relaxed = true)
            every { noPendingFuture.get() } returns listOf(
                WorkInfo(UUID.randomUUID(), WorkInfo.State.RUNNING, emptySet()),
                WorkInfo(UUID.randomUUID(), WorkInfo.State.SUCCEEDED, emptySet()),
            )
            every { wm.getWorkInfosForUniqueWork(MEDIA_WATCH_BACKUP_WORK_NAME) } returns noPendingFuture
            assertEquals(0, refreshPendingWatchBackupConstraints(context, wm, buildTestRequest))
            assertTrue(updatedRequests.isEmpty())

            val emptyFuture = mockk<ListenableFuture<List<WorkInfo>>>(relaxed = true)
            every { emptyFuture.get() } returns emptyList()
            every { wm.getWorkInfosForUniqueWork(MEDIA_WATCH_BACKUP_WORK_NAME) } returns emptyFuture
            assertEquals(0, refreshPendingWatchBackupConstraints(context, wm, buildTestRequest))
            assertTrue(updatedRequests.isEmpty())

            // 场景 3：AutoBackupPrefs 关闭 → 不查队列也不调用 updateWork
            AutoBackupPrefs(filesDir).set(requested = false, enabled = false)
            val strictWm = mockk<WorkManager>(relaxed = true)
            assertEquals(0, refreshPendingWatchBackupConstraints(context, strictWm, buildTestRequest))
            verify(exactly = 0) { strictWm.getWorkInfosForUniqueWork(any()) }
            verify(exactly = 0) { strictWm.updateWork(any()) }
        } finally {
            mockkStatic("com.hawkeyexb.ppass.backup.MediaWatchJobKt")
        }
    }
}
