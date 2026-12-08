// Direct JobScheduler watch bypassing WorkManager: JobScheduler only propagates in-flight
// MediaStore changes across reschedules using the same job ID, and keeping this job unconstrained
// prevents dropping notifications while off-Wi-Fi or low on battery.
package com.hawkeyexb.ppass.backup

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.net.Uri
import android.provider.MediaStore
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequest
import androidx.work.WorkInfo
import androidx.work.WorkManager
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.transport.PairingStore
import java.util.UUID
import java.util.concurrent.Executor
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import kotlin.concurrent.thread

/** 必须保持稳定常量：系统按 job ID 转交运行期间的变更，改值会清空旧队列。 */
const val MEDIA_WATCH_JOB_ID = 20260819

/** 看门 Job 派活的目标通道。 */
const val MEDIA_WATCH_BACKUP_WORK_NAME = "ppass-media-watch-backup"

private const val TAG = "PPassWatch"
private val watchWorkLock = Any()
private val watchConstraintUpdateExecutor: ExecutorService =
    Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "ppass-watch-constraints").apply { isDaemon = true }
    }

/**
 * 看门 Job 的 JobInfo（刻意不设网络/电量约束，约束由派出的备份 work 承担）。
 * 必须带 `FLAG_NOTIFY_FOR_DESCENDANTS`：MediaProvider 插入后发的是带行 id 的 item URI，精确匹配收不到通知。
 * [triggerUris] 可注入以绕开测试环境下 mockable android.jar 静态字段为 null 的限制。
 */
fun buildMediaWatchJobInfo(
    context: Context,
    triggerUris: List<Uri> = listOf(
        MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
        MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
    ),
): JobInfo {
    val builder = JobInfo.Builder(
        MEDIA_WATCH_JOB_ID,
        ComponentName(context, MediaWatchJob::class.java),
    )
    triggerUris.forEach {
        builder.addTriggerContentUri(
            JobInfo.TriggerContentUri(it, JobInfo.TriggerContentUri.FLAG_NOTIFY_FOR_DESCENDANTS)
        )
    }
    // update delay 负责连拍尾沿防抖，max delay 防止持续写入导致永远不触发。
    return builder
        .setTriggerContentUpdateDelay(CONTENT_UPDATE_DELAY_MS)
        .setTriggerContentMaxDelay(CONTENT_MAX_DELAY_MS)
        .build()
}

private fun jobScheduler(context: Context): JobScheduler =
    context.getSystemService(JobScheduler::class.java)

/** 监听已挂着吗？（重启后必为 false：trigger URI 与 setPersisted 互斥。） */
fun isMediaWatchScheduled(context: Context): Boolean =
    runCatching { jobScheduler(context).getPendingJob(MEDIA_WATCH_JOB_ID) != null }
        .getOrDefault(false)

/**
 * 幂等地确保监听挂着。覆盖正在 pending 的 trigger job 会丢失已攒变更并重置防抖计时，
 * 且 trigger URI 不可持久化，重启后需靠进程启动/开机路径重挂。
 */
fun ensureMediaWatch(context: Context) {
    if (isMediaWatchScheduled(context)) return
    scheduleMediaWatchNow(context)
}

/** 无条件重挂，仅用于 [MediaWatchJob] 释放自身时以同 ID 接力。 */
internal fun scheduleMediaWatchNow(context: Context) {
    val result = runCatching { jobScheduler(context).schedule(buildMediaWatchJobInfo(context)) }
        .getOrElse {
            PLog.w(TAG, "media watch schedule threw", it)
            return
        }
    // OEM 上 schedule 受配额/限制会静默返回失败而不抛异常，必须留痕。
    if (result != JobScheduler.RESULT_SUCCESS) {
        PLog.w(TAG, "media watch schedule refused by system, result=$result")
    }
}

/** 关闭自动备份时取消监听；不影响当前 Flow 轮次。 */
fun cancelMediaWatch(context: Context) {
    runCatching { jobScheduler(context).cancel(MEDIA_WATCH_JOB_ID) }
}

/** 清理旧版残留的 WorkManager content trigger，避免升级覆盖安装后新旧监听并行重复触发。 */
internal fun cancelLegacyContentTriggerWork(context: Context) {
    val wm = WorkManager.getInstance(context)
    wm.cancelUniqueWork("ppass-content-trigger")
    wm.cancelUniqueWork("ppass-content-trigger-rearm")
}

/** 已有 ENQUEUED 或 BLOCKED 的备份任务时不再重复入队；RUNNING 不算（可能已扫过当前水位）。 */
internal fun shouldDispatchWatchBackup(states: List<WorkInfo.State>): Boolean =
    states.none { it == WorkInfo.State.ENQUEUED || it == WorkInfo.State.BLOCKED }

/** 往备份通道按队列语义（`APPEND_OR_REPLACE`）排一轮，避免并行扫同水位或打断正在传的轮次。 */
internal fun dispatchWatchBackup(context: Context) {
    synchronized(watchWorkLock) {
        val wm = WorkManager.getInstance(context)
        val states = wm.getWorkInfosForUniqueWork(MEDIA_WATCH_BACKUP_WORK_NAME).get().map { it.state }
        if (!shouldDispatchWatchBackup(states)) return
        val settings = BackupSettings(context.filesDir).load()
        val spec = constraintsFor(BackupTier.BACKGROUND, settings)
        // .result.get() 确保落盘后才重挂：onStartJob 返回后进程随时可能被回收。
        wm.enqueueUniqueWork(
            MEDIA_WATCH_BACKUP_WORK_NAME,
            ExistingWorkPolicy.APPEND_OR_REPLACE,
            backupWorkRequest(spec),
        ).result.get()
    }
}

/** 在单线程后台执行器上原地刷新待跑 watch work 的网络约束，避免在主线程阻塞 WorkManager SQLite。 */
internal fun refreshPendingWatchBackupConstraintsAsync(
    context: Context,
    executor: Executor = watchConstraintUpdateExecutor,
) {
    val app = context.applicationContext ?: context
    if (!AutoBackupPrefs(app.filesDir).enabled()) return
    executor.execute {
        runCatching { refreshPendingWatchBackupConstraints(app) }
            .onFailure { PLog.w(TAG, "refresh pending watch constraints failed", it) }
    }
}

/**
 * 设置变更（如切换「仅 Wi-Fi」）时原地刷新已入队/阻塞中的 watch work 约束：
 * - 仅更新 `ENQUEUED` / `BLOCKED` 项，不打断 `RUNNING`，无待跑项时不凭空入队；
 * - 再次检查 `AutoBackupPrefs.enabled()`，用户关闭自动备份时不触碰调度队列。
 */
internal fun refreshPendingWatchBackupConstraints(
    context: Context,
    workManager: WorkManager = WorkManager.getInstance(context),
    buildRequest: (BackupConstraintsSpec, UUID) -> OneTimeWorkRequest = { spec, id ->
        backupWorkRequest(spec, id = id)
    },
): Int = synchronized(watchWorkLock) {
    if (!AutoBackupPrefs(context.filesDir).enabled()) return@synchronized 0
    val infos = workManager.getWorkInfosForUniqueWork(MEDIA_WATCH_BACKUP_WORK_NAME).get()
    val pending = infos.filter { it.state == WorkInfo.State.ENQUEUED || it.state == WorkInfo.State.BLOCKED }
    if (pending.isEmpty()) return@synchronized 0
    val settings = BackupSettings(context.filesDir).load()
    val spec = constraintsFor(BackupTier.BACKGROUND, settings)
    var updated = 0
    for (info in pending) {
        runCatching { workManager.updateWork(buildRequest(spec, info.id)).get() }
            .onSuccess { result ->
                if (result != WorkManager.UpdateResult.NOT_APPLIED) updated++
            }
            .onFailure { PLog.w(TAG, "updateWork failed for ${info.id}", it) }
    }
    updated
}

/**
 * 看门 Job：只派活与重挂。必须先派活、后用同 job ID 重挂（AOSP 要求在运行期最后重挂，否则当前 job 会被立即停止）。
 */
class MediaWatchJob : JobService() {

    override fun onStartJob(params: JobParameters?): Boolean {
        val ctx = applicationContext
        thread(name = "ppass-media-watch") {
            try {
                val autoEnabled = AutoBackupPrefs(ctx.filesDir).enabled()
                val paired = PairingStore(ctx.filesDir).load() != null
                if (paired && autoEnabled) {
                    dispatchWatchBackup(ctx)
                }
            } catch (t: Throwable) {
                PLog.w(TAG, "dispatch failed", t)
            } finally {
                // 无论派活成败都要重挂，避免监听永久丢失；释放前重读开关以防与关闭操作竞态，关闭时补齐 jobFinished。
                if (AutoBackupPrefs(ctx.filesDir).enabled()) {
                    scheduleMediaWatchNow(ctx)
                } else {
                    jobFinished(params, false)
                }
            }
        }
        return true
    }

    /** 若系统在重挂完成前强停 job，返回 true 让系统按退避重排以防监听丢失。 */
    override fun onStopJob(params: JobParameters?): Boolean = true
}
