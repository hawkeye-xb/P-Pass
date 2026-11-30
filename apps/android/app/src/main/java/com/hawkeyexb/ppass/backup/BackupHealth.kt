// 监听中断区分与用户确认恢复：用开机时刻（wall - elapsedRealtime）区分系统重启与同一次开机内被强停/OEM 清理。
package com.hawkeyexb.ppass.backup

import android.content.Context
import com.hawkeyexb.ppass.io.atomicReplace
import com.hawkeyexb.ppass.transport.PairingStore
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/** 监听不在位时的恢复决策。 */
enum class WatchRecovery {
    /** 监听在位，正常路径。 */
    NORMAL,
    /** 重启或首次安装导致监听缺失（非用户主动停止），自动重新挂载。 */
    AUTO_REARM,
    /** 同一次开机内监听凭空消失（强停或 OEM 清理），禁止自动恢复并提示用户点击。 */
    ASK_USER,
}

/** 同一次开机内 `currentTimeMillis - elapsedRealtime` 为稳定值，重启后变化，无需权限。 */
internal fun bootStampOf(nowMs: Long, elapsedRealtimeMs: Long): Long = nowMs - elapsedRealtimeMs

/** 容差 60s 以吸收 NTP 校时抖动。 */
internal const val BOOT_STAMP_TOLERANCE_MS = 60_000L

internal fun isSameBoot(a: Long, b: Long): Boolean =
    kotlin.math.abs(a - b) <= BOOT_STAMP_TOLERANCE_MS

/** `awaitingUserConsent` 必须最先判断：待确认期间即使重启也不能悄悄替用户恢复。 */
internal fun decideRecovery(
    watchScheduled: Boolean,
    sameBootAsLastRun: Boolean,
    awaitingUserConsent: Boolean,
): WatchRecovery = when {
    awaitingUserConsent -> WatchRecovery.ASK_USER
    watchScheduled -> WatchRecovery.NORMAL
    !sameBootAsLastRun -> WatchRecovery.AUTO_REARM
    else -> WatchRecovery.ASK_USER
}

@Serializable
data class BackupHealthState(
    /** 检测到调度中断且用户尚未确认知晓。 */
    val interruptedUnacknowledged: Boolean = false,
    /** 检测到中断的时刻（unix ms；0 表示无记录）。 */
    val detectedAt: Long = 0L,
    /** 上次进程记录的开机时刻；0 表示首次安装，按不同次开机处理。 */
    val lastBootStamp: Long = 0L,
)

/** 中断记录落盘（供跨组件及进程重启后读取）。 */
class BackupHealthPrefs(private val dir: File) {
    private val file = File(dir, "backup_health.json")
    private val json = Json { ignoreUnknownKeys = true }

    fun load(): BackupHealthState =
        if (file.isFile) {
            runCatching {
                json.decodeFromString(BackupHealthState.serializer(), file.readText())
            }.getOrDefault(BackupHealthState())
        } else BackupHealthState()

    /** 必须 copy 更新，防止覆盖清零 [lastBootStamp] 导致后续无法识别同次开机中断。 */
    fun recordInterrupted(now: Long) {
        save(load().copy(interruptedUnacknowledged = true, detectedAt = now))
    }

    /** 每次进程启动记一次开机时刻（用于与中断判定对照）。 */
    fun recordBootStamp(stamp: Long) {
        save(load().copy(lastBootStamp = stamp))
    }

    /** 标记用户已知晓：UI 提示消失，但保留 [BackupHealthState.detectedAt]。 */
    fun acknowledge() {
        save(load().copy(interruptedUnacknowledged = false))
    }

    private fun save(state: BackupHealthState) {
        dir.mkdirs()
        val tmp = File(dir, "backup_health.json.tmp")
        tmp.writeText(json.encodeToString(BackupHealthState.serializer(), state))
        check(atomicReplace(tmp, file)) { "cannot persist backup_health.json" }
    }
}

/**
 * 进程启动与开机广播共用的监听对账（阻塞 IO，需在非主线程调用）。
 * 直接查 JobScheduler 里的看门 job（WorkManager `getWorkInfos` 在 force-stop 后仍保留记录，不可作判据）。
 */
fun reconcileWatchOnProcessStart(context: Context, nowMs: Long, elapsedMs: Long) {
    if (PairingStore(context.filesDir).load() == null) return
    // 需排在早退与 decideRecovery 之前：若系统设置里恢复了电池白名单，先恢复生产者与看门 job 再对账。
    restoreAutoBackupAfterAuthorizationReturned(
        context,
        com.hawkeyexb.ppass.battery.AndroidBackgroundAuthorizationAdapter(context).isGranted(),
        "process_start",
    )
    if (!AutoBackupPrefs(context.filesDir).enabled()) return

    val prefs = BackupHealthPrefs(context.filesDir)
    val state = prefs.load()
    val stamp = bootStampOf(nowMs, elapsedMs)
    val decision = decideRecovery(
        watchScheduled = isMediaWatchScheduled(context),
        sameBootAsLastRun = isSameBoot(stamp, state.lastBootStamp),
        awaitingUserConsent = state.interruptedUnacknowledged,
    )
    // 无论结果如何都先记录本次开机时刻，确保下次能识别同一次开机。
    prefs.recordBootStamp(stamp)

    when (decision) {
        WatchRecovery.ASK_USER -> {
            if (!state.interruptedUnacknowledged) prefs.recordInterrupted(nowMs)
        }
        WatchRecovery.NORMAL, WatchRecovery.AUTO_REARM -> {
            scheduleAutoBackup(context)
            triggerProcessStartCatchup(context)
        }
    }
}

/** 用户点击「恢复备份」后的唯一重挂入口。 */
fun resumeAfterInterruption(context: Context) {
    acknowledgeInterruptionThenRearm(context.filesDir) {
        scheduleAutoBackup(context)
        triggerUserPresentBackup(context)
    }
}

/** 先落盘已确认状态再重挂；落盘失败则抛出而不重挂。 */
internal fun acknowledgeInterruptionThenRearm(dir: File, rearm: () -> Unit) {
    BackupHealthPrefs(dir).acknowledge()
    rearm()
}
