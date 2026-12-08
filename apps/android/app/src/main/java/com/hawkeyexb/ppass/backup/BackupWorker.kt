package com.hawkeyexb.ppass.backup

import android.content.Context
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequest
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import com.hawkeyexb.ppass.backup.flow.TriggerReason
import com.hawkeyexb.ppass.backup.flow.WaitReason
import com.hawkeyexb.ppass.backup.flow.WakeScheduler
import com.hawkeyexb.ppass.backup.flow.runFlowWake
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.transport.PairingStore
import java.util.UUID
import java.util.concurrent.TimeUnit

const val BACKUP_WORK_NAME = "ppass-auto-backup"
const val CATCHUP_WORK_NAME = "ppass-catchup-backup"
const val PROCESS_CATCHUP_WORK_NAME = "ppass-process-catchup"
const val MANUAL_BACKUP_WORK_NAME = "ppass-manual-backup"
const val PERIODIC_FALLBACK_HOURS = 5L
const val CONTENT_UPDATE_DELAY_MS = 5_000L
const val CONTENT_MAX_DELAY_MS = 30_000L
private const val KEY_AUTOMATIC_WAKE = "automatic_wake"
private const val KEY_REASON = "trigger_reason"

/** 旧版本遗留的独立探测任务名前缀，仅用于取消升级前残留。 */
const val UNREACHABLE_PROBE_WORK_PREFIX = "ppass-unreachable-probe-"
private const val LEGACY_UNREACHABLE_PROBE_COUNT = 3

/** 单条 KEEP 退避探测链：4 拍间隔 10/20/40/80 分钟，一次故障只排一组（由引擎持久化标记保证）。 */
const val UNREACHABLE_PROBE_LADDER_WORK_NAME = "ppass-unreachable-probe-ladder"
const val CONSTRAINT_WAKE_WORK_NAME = "ppass-constraint-wake"

/** 额度复位一次性唤醒（不复用周期任务，以免 WorkManager 推迟周期运行）。 */
const val BUDGET_RESET_WAKE_WORK_NAME = "ppass-fgs-budget-reset-wake"
/** 续传哨兵工作名（在传时登记、正常收尾撤掉；进程中途被杀后拉起续传）。 */
const val RESUME_SENTINEL_WORK_NAME = "ppass-resume-sentinel"
val UNREACHABLE_PROBE_DELAYS_MINUTES = listOf(10L, 20L, 40L, 80L)

/** 自动开关控制的后台生产者（刻意不含 Manual）。 */
internal fun autoBackupWorkNames(): List<String> = listOf(
    BACKUP_WORK_NAME,
    CATCHUP_WORK_NAME,
    PROCESS_CATCHUP_WORK_NAME,
    MEDIA_WATCH_BACKUP_WORK_NAME,
)

/**
 * 唤醒网络能力要求：去掉 `NET_CAPABILITY_VALIDATED`，允许未验证外网的纯局域网/Captive Wi-Fi 触发；
 * 条件唤醒（`conditionWake=true`）保留标准 `NetworkType`，防止未验证 Wi-Fi 导致引擎空转重排。
 */
internal fun requiredNetworkCapabilities(spec: BackupConstraintsSpec): List<Int> =
    buildList {
        add(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        if (spec.requiresUnmetered) add(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
    }

internal fun constraintsOf(spec: BackupConstraintsSpec, conditionWake: Boolean = false): Constraints {
    if (conditionWake) {
        return Constraints.Builder()
            .setRequiredNetworkType(if (spec.requiresUnmetered) NetworkType.UNMETERED else NetworkType.CONNECTED)
            .setRequiresBatteryNotLow(spec.requiresBatteryNotLow)
            .build()
    }
    val request = NetworkRequest.Builder()
        .apply { requiredNetworkCapabilities(spec).forEach { addCapability(it) } }
        .removeCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
        .build()
    return Constraints.Builder()
        .setRequiredNetworkRequest(request, if (spec.requiresUnmetered) NetworkType.UNMETERED else NetworkType.CONNECTED)
        .setRequiresBatteryNotLow(spec.requiresBatteryNotLow)
        .build()
}

internal fun backupWorkRequest(
    spec: BackupConstraintsSpec,
    automatic: Boolean = true,
    reason: TriggerReason = TriggerReason.MEDIA_CHANGE,
    initialDelayMinutes: Long = 0L,
    initialDelayMs: Long = TimeUnit.MINUTES.toMillis(initialDelayMinutes),
    conditionWake: Boolean = false,
    id: UUID? = null,
): OneTimeWorkRequest =
    OneTimeWorkRequestBuilder<BackupWorker>()
        .apply { if (id != null) setId(id) }
        .setConstraints(constraintsOf(spec, conditionWake))
        .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
        .setInitialDelay(initialDelayMs, TimeUnit.MILLISECONDS)
        .setInputData(androidx.work.workDataOf(KEY_AUTOMATIC_WAKE to automatic, KEY_REASON to reason.name))
        .build()

/** 基于 WorkManager 的 Flow 唤醒调度器实现。 */
class WorkManagerWakeScheduler(private val context: Context) : WakeScheduler {
    /** 未配对时禁止排入任何唤醒，防止断开清理后在途周期收尾误排回任务。 */
    private fun unpaired(what: String): Boolean {
        if (PairingStore(context.filesDir).load() != null) return false
        PLog.i("PPassFlowWake", "not paired: not scheduling $what")
        return true
    }

    override fun scheduleUnreachableProbes() {
        if (unpaired("unreachable probes")) return
        val settings = BackupSettings(context.filesDir).load()
        val probes = UNREACHABLE_PROBE_DELAYS_MINUTES.map { delayMinutes ->
            backupWorkRequest(
                constraintsFor(BackupTier.USER_PRESENT, settings),
                automatic = false,
                reason = TriggerReason.UNREACHABLE_PROBE,
                initialDelayMinutes = delayMinutes,
            )
        }
        WorkManager.getInstance(context)
            .beginUniqueWork(UNREACHABLE_PROBE_LADDER_WORK_NAME, ExistingWorkPolicy.KEEP, probes.first())
            .let { chain -> probes.drop(1).fold(chain) { c, next -> c.then(next) } }
            .enqueue()
    }

    override fun cancelUnreachableProbes() {
        val wm = WorkManager.getInstance(context)
        wm.cancelUniqueWork(UNREACHABLE_PROBE_LADDER_WORK_NAME)
        for (i in 1..LEGACY_UNREACHABLE_PROBE_COUNT) wm.cancelUniqueWork("$UNREACHABLE_PROBE_WORK_PREFIX$i")
    }

    override fun scheduleWhenConditionsMet(reason: WaitReason) {
        if (unpaired("constraint wake")) return
        val spec = when (reason) {
            WaitReason.WIFI -> BackupConstraintsSpec(requiresBatteryNotLow = false, requiresUnmetered = true)
            WaitReason.BATTERY -> BackupConstraintsSpec(
                requiresBatteryNotLow = true,
                requiresUnmetered = BackupSettings(context.filesDir).load().wifiOnly,
            )
            else -> return
        }
        WorkManager.getInstance(context).enqueueUniqueWork(
            CONSTRAINT_WAKE_WORK_NAME,
            ExistingWorkPolicy.REPLACE,
            backupWorkRequest(spec, automatic = false, reason = TriggerReason.CONSTRAINTS_MET, conditionWake = true),
        )
    }

    override fun scheduleBudgetResetWake(delayMs: Long) {
        if (unpaired("budget reset wake")) return
        val settings = BackupSettings(context.filesDir).load()
        WorkManager.getInstance(context).enqueueUniqueWork(
            BUDGET_RESET_WAKE_WORK_NAME,
            ExistingWorkPolicy.REPLACE,
            backupWorkRequest(
                constraintsFor(BackupTier.BACKGROUND, settings),
                automatic = true,
                reason = TriggerReason.BUDGET_RESET,
                initialDelayMs = delayMs,
            ),
        )
    }

    override fun cancelBudgetResetWake() {
        WorkManager.getInstance(context).cancelUniqueWork(BUDGET_RESET_WAKE_WORK_NAME)
    }

    override fun armResumeSentinel(delayMs: Long) {
        if (unpaired("resume sentinel")) return
        val settings = BackupSettings(context.filesDir).load()
        WorkManager.getInstance(context).enqueueUniqueWork(
            RESUME_SENTINEL_WORK_NAME,
            ExistingWorkPolicy.REPLACE,
            backupWorkRequest(
                constraintsFor(BackupTier.USER_PRESENT, settings),
                automatic = false,
                reason = TriggerReason.RESUME_SENTINEL,
                initialDelayMs = delayMs,
            ),
        )
    }

    override fun cancelResumeSentinel() {
        WorkManager.getInstance(context).cancelUniqueWork(RESUME_SENTINEL_WORK_NAME)
    }
}

/** 用户在场触发（选完范围/回前台）：传 `automatic=false`，即使后台自动备份关闭也执行。 */
fun triggerUserPresentBackup(context: Context) = enqueueFlowWake(
    context, CATCHUP_WORK_NAME, BackupTier.USER_PRESENT, ExistingWorkPolicy.KEEP, automatic = false,
    reason = TriggerReason.APP_FOREGROUND,
)

fun triggerManualBackup(context: Context) = enqueueFlowWake(
    context, MANUAL_BACKUP_WORK_NAME, BackupTier.MANUAL, ExistingWorkPolicy.KEEP, automatic = false,
    reason = TriggerReason.MANUAL,
)

fun cancelManualBackup(context: Context) {
    WorkManager.getInstance(context).cancelUniqueWork(MANUAL_BACKUP_WORK_NAME)
}

fun triggerProcessStartCatchup(context: Context) = enqueueFlowWake(
    context, PROCESS_CATCHUP_WORK_NAME, BackupTier.BACKGROUND, ExistingWorkPolicy.KEEP,
    reason = TriggerReason.PROCESS_START,
)

private fun enqueueFlowWake(
    context: Context,
    name: String,
    tier: BackupTier,
    policy: ExistingWorkPolicy,
    automatic: Boolean = true,
    reason: TriggerReason,
) {
    if (automatic && !AutoBackupPrefs(context.filesDir).enabled()) return
    val settings = BackupSettings(context.filesDir).load()
    WorkManager.getInstance(context).enqueueUniqueWork(
        name,
        policy,
        backupWorkRequest(constraintsFor(tier, settings), automatic, reason),
    )
}

fun scheduleAutoBackup(context: Context) {
    if (!AutoBackupPrefs(context.filesDir).enabled()) return
    val settings = BackupSettings(context.filesDir).load()
    val request = PeriodicWorkRequestBuilder<BackupWorker>(PERIODIC_FALLBACK_HOURS, TimeUnit.HOURS)
        .setConstraints(constraintsOf(constraintsFor(BackupTier.BACKGROUND, settings)))
        .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
        .setInputData(
            androidx.work.workDataOf(
                KEY_AUTOMATIC_WAKE to true,
                KEY_REASON to TriggerReason.PERIODIC.name,
            ),
        )
        .build()
    WorkManager.getInstance(context).enqueueUniquePeriodicWork(
        BACKUP_WORK_NAME,
        ExistingPeriodicWorkPolicy.UPDATE,
        request,
    )
    cancelLegacyContentTriggerWork(context)
    ensureMediaWatch(context)
}

fun rescheduleAutoBackup(context: Context) {
    scheduleAutoBackup(context)
    if (!AutoBackupPrefs(context.filesDir).enabled()) return
    refreshPendingWatchBackupConstraintsAsync(context)
}

/** 重连已知桌面时按保留意图与授权决定是否恢复自动备份（新桌面由 onboarding 处理）。 */
enum class AutoBackupResume {
    /** 意图与授权均在，重新排上后台生产者。 */
    ENABLE,
    /** 意图仍在但后台授权缺失，保留意图先不排期。 */
    SUSPEND,
    /** 用户未要求后台备份，严禁代为开启。 */
    LEAVE_OFF,
}

fun autoBackupResumeDecision(
    userRequested: Boolean,
    backgroundAuthorized: Boolean,
): AutoBackupResume = when {
    !userRequested -> AutoBackupResume.LEAVE_OFF
    backgroundAuthorized -> AutoBackupResume.ENABLE
    else -> AutoBackupResume.SUSPEND
}

/** 断开配对时停用生产者并保留用户意图（旧文件 userRequested 为空时按 enabled 固化），单次原子落盘。 */
fun suspendAutoBackupForPairingChange(dir: java.io.File) {
    AutoBackupPrefs(dir).apply { set(requested = requested(), enabled = false) }
}

/** 快速重连路径按保留意图恢复自动备份；换新电脑走 onboarding 重新询问，不走此入口。 */
fun restoreAutoBackupAfterRepair(context: Context, backgroundAuthorized: Boolean) {
    val requested = AutoBackupPrefs(context.filesDir).requested()
    when (autoBackupResumeDecision(requested, backgroundAuthorized)) {
        AutoBackupResume.ENABLE -> enableAutoBackup(context)
        AutoBackupResume.SUSPEND -> suspendAutoBackupUntilAuthorized(context)
        AutoBackupResume.LEAVE_OFF -> Unit
    }
}

/** 后台授权恢复后，按用户意图决定是否重新启用生产者。 */
enum class AuthorizationRestore {
    /** 条件不满足（未配对 / 无意图 / 生产者已在运行 / 仍缺授权），不作调整。 */
    NONE,
    /** 意图与授权均恢复，按 [enableAutoBackup] 重新排期。 */
    RESUMED,
    /** 意图与授权均在，但监听曾被强停待用户确认：只恢复开关，不重挂监听。 */
    RESUMED_AWAITING_CONSENT,
}

/** 测试口：隔离 WorkManager 调度调用，供 JVM 单测完整执行文件落盘逻辑。 */
internal fun interface AutoBackupScheduler {
    fun schedule()
}

internal fun restoreAutoBackupIfAuthorized(
    dir: java.io.File,
    paired: Boolean,
    backgroundAuthorized: Boolean,
    awaitingUserConsent: Boolean,
    scheduler: AutoBackupScheduler,
): AuthorizationRestore {
    if (!paired) return AuthorizationRestore.NONE
    val prefs = AutoBackupPrefs(dir)
    if (prefs.enabled()) return AuthorizationRestore.NONE
    if (autoBackupResumeDecision(prefs.requested(), backgroundAuthorized) != AutoBackupResume.ENABLE) {
        return AuthorizationRestore.NONE
    }
    if (awaitingUserConsent) {
        prefs.setEnabled(true)
        return AuthorizationRestore.RESUMED_AWAITING_CONSENT
    }
    markAutoBackupEnabled(dir)
    scheduler.schedule()
    return AuthorizationRestore.RESUMED
}

/** 前台 `ON_RESUME` 与进程启动共用的授权恢复入口；[source] 仅用于日志区分恢复路径。 */
fun restoreAutoBackupAfterAuthorizationReturned(
    context: Context,
    backgroundAuthorized: Boolean,
    source: String,
): AuthorizationRestore {
    val outcome = restoreAutoBackupIfAuthorized(
        dir = context.filesDir,
        paired = com.hawkeyexb.ppass.transport.PairingStore(context.filesDir).load() != null,
        backgroundAuthorized = backgroundAuthorized,
        awaitingUserConsent = BackupHealthPrefs(context.filesDir).load().interruptedUnacknowledged,
    ) { scheduleAutoBackup(context) }
    when (outcome) {
        AuthorizationRestore.RESUMED -> PLog.i(
            "PPassAutoBackup",
            "background backup resumed source=$source: battery optimization exemption is back and the " +
                "user still wants background backup; periodic work and media watch rescheduled",
        )
        AuthorizationRestore.RESUMED_AWAITING_CONSENT -> PLog.i(
            "PPassAutoBackup",
            "background backup re-enabled source=$source: exemption is back, but the watcher was " +
                "stopped earlier and the user has not tapped resume yet; not rescheduling (MOB-28)",
        )
        AuthorizationRestore.NONE -> Unit
    }
    return outcome
}

/** Disables future automatic producers; it never mutates the current Flow round. */
fun disableAutoBackup(context: Context) {
    AutoBackupPrefs(context.filesDir).set(requested = false, enabled = false)
    val workManager = WorkManager.getInstance(context)
    autoBackupWorkNames().forEach(workManager::cancelUniqueWork)
    cancelMediaWatch(context)
}

/** Re-enables normal automatic producers; it never means "continue this round". */
fun enableAutoBackup(context: Context) {
    markAutoBackupEnabled(context.filesDir)
    scheduleAutoBackup(context)
}

/** [enableAutoBackup] 的落盘一半，供恢复路径复用。 */
internal fun markAutoBackupEnabled(dir: java.io.File) {
    AutoBackupPrefs(dir).set(requested = true, enabled = true)
}

/** Keep the user's choice, but stop automatic producers until authorization returns. */
fun suspendAutoBackupUntilAuthorized(context: Context) {
    markAutoBackupSuspended(context.filesDir)
    val workManager = WorkManager.getInstance(context)
    autoBackupWorkNames().forEach(workManager::cancelUniqueWork)
    cancelMediaWatch(context)
}

/** [suspendAutoBackupUntilAuthorized] 的落盘一半（保留意图、停用生产者），供测试与恢复复用。 */
internal fun markAutoBackupSuspended(dir: java.io.File) {
    AutoBackupPrefs(dir).set(requested = true, enabled = false)
}

/** OS 唤醒适配器：只等循环检查阶段，实际传输跑在进程级 FGS 中（不受 WorkManager 10 分钟限制）。 */
class BackupWorker(
    context: Context,
    params: WorkerParameters,
) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result = try {
        val automatic = inputData.getBoolean(KEY_AUTOMATIC_WAKE, true)
        val reason = inputData.getString(KEY_REASON)
            ?.let { name -> TriggerReason.entries.firstOrNull { it.name == name } }
            ?: TriggerReason.MEDIA_CHANGE
        // 先于后台开关检查确定事件，确保电池优化被重开后仍能触发提醒。
        evaluateDefinitiveEvents(applicationContext)
        if (!automatic || AutoBackupPrefs(applicationContext.filesDir).enabled()) {
            runFlowWake(applicationContext, reason)
        }
        Result.success()
    } catch (t: Throwable) {
        PLog.w("PPassFlowWake", "Flow wake failed", t)
        Result.retry()
    }
}
