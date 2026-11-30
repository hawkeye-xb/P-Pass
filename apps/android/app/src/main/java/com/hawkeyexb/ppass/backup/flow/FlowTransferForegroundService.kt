// 传输前台服务与 PARTIAL_WAKE_LOCK 生命周期管理（与循环生命周期绑定，单轮仅由 FlowEngine 申请一次）。
package com.hawkeyexb.ppass.backup.flow

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.hawkeyexb.ppass.MainActivity
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.log.PLog
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.withTimeoutOrNull

/** 按类名匹配 `ForegroundServiceStartNotAllowedException`，因该类自 API 31 起才存在。 */
internal fun isForegroundStartRefusal(failure: Throwable): Boolean =
    failure.javaClass.simpleName == "ForegroundServiceStartNotAllowedException"

/** 仅系统明确返回 "Time limit" 时判定为 dataSync 额度耗尽。 */
internal fun isSystemBudgetExhausted(failure: Throwable): Boolean =
    isForegroundStartRefusal(failure) && (failure.message ?: "").contains("Time limit")

internal fun fgsBlockReasonOf(failure: Throwable): FgsBlockReason =
    if (isSystemBudgetExhausted(failure)) FgsBlockReason.BUDGET_EXHAUSTED else FgsBlockReason.START_REFUSED

/** 服务在 `onStartCommand` 中观测到的结论（被拒时保留系统原始原因供日志记录）。 */
internal sealed interface FgsVerdict {
    data object Granted : FgsVerdict

    data class Refused(val reason: FgsBlockReason, val detail: String) : FgsVerdict
}

/** 有界等待服务启动结论；null 表示真正超时（明确拒绝会作为 [FgsVerdict.Refused] 原样返回）。 */
internal suspend fun awaitFgsVerdict(verdict: Deferred<FgsVerdict>, timeoutMs: Long): FgsVerdict? =
    withTimeoutOrNull(timeoutMs) { verdict.await() }

/** 格式化未拿到前台的日志（被拒写具体原因，真超时才写 no verdict）。 */
internal fun fgsNotGrantedLog(verdict: FgsVerdict?, timeoutMs: Long): String = when (verdict) {
    is FgsVerdict.Refused -> "foreground: refused by the system (${verdict.reason}: ${verdict.detail}); waiting for the next trigger"
    null -> "foreground: no verdict within ${timeoutMs}ms; treating as refused"
    FgsVerdict.Granted -> "foreground: granted"
}

/** 记录系统拒绝前台（仅明确额度耗尽时才写「确定被拒」供后台跳过申请）。 */
internal fun noteFgsRefusal(control: FlowControl?, refusal: Throwable, now: BootInstant?): FgsBlockReason {
    val reason = fgsBlockReasonOf(refusal)
    control?.recordFgsBlock(reason)
    if (reason == FgsBlockReason.BUDGET_EXHAUSTED) control?.recordBudgetRefusal(now)
    return reason
}

/** 读取系统额度时钟当前时刻；读取失败返回 null（调用方据此不跳过申请）。 */
internal fun androidBootInstant(context: Context): BootInstant? = runCatching {
    BootInstant(Settings.Global.getInt(context.contentResolver, Settings.Global.BOOT_COUNT), SystemClock.elapsedRealtime())
}.getOrNull()

/** 进程内 FGS 服务与租约交接总线。 */
internal object FlowForegroundHandoff {
    /** 租约 `acquire` 等待的前台启动结论（由服务 `onStartCommand` 完成）。 */
    @Volatile var verdict: CompletableDeferred<FgsVerdict>? = null
    /** 服务当前是否真实驻留前台。 */
    @Volatile var held: Boolean = false
    /** 服务被系统 `onTimeout` 收走时通知引擎停循环。 */
    @Volatile var onLost: ((FgsBlockReason) -> Unit)? = null
    /** 供服务写入受阻事实的控制端口。 */
    @Volatile var control: FlowControl? = null
    @Volatile var latestText: String = ""
    /** App 最近一次进入前台的时刻（由 ForegroundWatcher 同步写入）。 */
    @Volatile var lastAppForegroundAt: BootInstant? = null
}

class AndroidForegroundLease(
    context: Context,
    private val control: FlowControl,
    private val verdictTimeoutMs: Long = VERDICT_TIMEOUT_MS,
) : ForegroundLease {
    private val app = context.applicationContext
    private val wakeLock: PowerManager.WakeLock =
        (app.getSystemService(Context.POWER_SERVICE) as PowerManager)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "ppass:flow-loop")
            .apply { setReferenceCounted(false) }

    @Volatile private var lastRenewAt = 0L

    override suspend fun acquire(): Boolean {
        FlowForegroundHandoff.control = control
        val verdict = CompletableDeferred<FgsVerdict>()
        FlowForegroundHandoff.verdict = verdict
        val intent = Intent(app, FlowTransferForegroundService::class.java)
        try {
            ContextCompat.startForegroundService(app, intent)
        } catch (refusal: IllegalStateException) {
            if (!isForegroundStartRefusal(refusal)) throw refusal
            val reason = noteFgsRefusal(control, refusal, androidBootInstant(app))
            PLog.w(TAG, "foreground: startForegroundService refused ($reason: ${refusal.message}); waiting for the next trigger")
            FlowForegroundHandoff.verdict = null
            return false
        }
        val outcome = awaitFgsVerdict(verdict, verdictTimeoutMs)
        if (outcome != FgsVerdict.Granted) {
            // 不在这里 stopService：服务可能尚未走到 startForeground，直接停会触发系统崩溃；迟到的 onStartCommand 会自行 stopSelf。
            PLog.w(TAG, fgsNotGrantedLog(outcome, verdictTimeoutMs))
            FlowForegroundHandoff.verdict = null
            return false
        }
        wakeLock.acquire(WAKE_LOCK_TIMEOUT_MS)
        lastRenewAt = System.currentTimeMillis()
        control.clearFgsBlock()
        PLog.i(TAG, "foreground: held (FGS + PARTIAL_WAKE_LOCK ${WAKE_LOCK_TIMEOUT_MS}ms)")
        return true
    }

    override fun isHeld(): Boolean = FlowForegroundHandoff.held

    override fun renew() {
        val now = System.currentTimeMillis()
        if (now - lastRenewAt < RENEW_THROTTLE_MS) return
        lastRenewAt = now
        // 非引用计数：再 acquire 一次就是把超时往后推。
        if (FlowForegroundHandoff.held) wakeLock.acquire(WAKE_LOCK_TIMEOUT_MS)
    }

    override fun update(status: LoopStatus) {
        if (!FlowForegroundHandoff.held) return
        // 没有通知权限（Android 13+ 未授予 / 用户关了本 App 的通知）就不刷新：FGS 本身照常，只是不去 notify。
        if (!androidx.core.app.NotificationManagerCompat.from(app).areNotificationsEnabled()) return
        runCatching {
            app.getSystemService(NotificationManager::class.java)
                .notify(NOTIFICATION_ID, buildTransferNotification(app, status))
        }
    }

    override fun release() {
        runCatching { if (wakeLock.isHeld) wakeLock.release() }
        FlowForegroundHandoff.verdict = null
        if (FlowForegroundHandoff.held) {
            FlowForegroundHandoff.held = false
            app.stopService(Intent(app, FlowTransferForegroundService::class.java))
        }
        PLog.i(TAG, "foreground: released")
    }

    companion object {
        private const val TAG = "PPassFlow"

        /** 系统给 startForegroundService 的宽限大约 5 秒；超过就当被拒。 */
        const val VERDICT_TIMEOUT_MS = 6_000L

        /** 必须长于 3 分钟的字节停滞窗口；有进度就续期。 */
        const val WAKE_LOCK_TIMEOUT_MS = 10 * 60 * 1000L
        private const val RENEW_THROTTLE_MS = 30_000L
    }
}

internal const val NOTIFICATION_ID = 2026
private const val CHANNEL_ID = "ppass.backup.transfer"

/**
 * 传输通知内容：锁屏版（[publicText]）仅保留标题与进度，解锁后完整版（[privateText]）显示当前文件名。
 */
internal data class TransferNotificationParts(
    val title: String,
    val privateText: String,
    val publicText: String,
    /** null + [indeterminate] 表示有在传照片但无字节进度；null + 非 [indeterminate] 表示无进度条。 */
    val permille: Int?,
    val indeterminate: Boolean,
)

internal fun transferNotificationParts(title: String, status: LoopStatus): TransferNotificationParts {
    val current = status.current
    val permille = transferPermilleOf(current)
    return TransferNotificationParts(
        title = title,
        privateText = current?.fileName?.takeIf { it.isNotBlank() } ?: title,
        publicText = title,
        permille = permille,
        indeterminate = permille == null && current != null,
    )
}

internal fun buildTransferNotification(context: Context, status: LoopStatus): Notification {
    val nm = context.getSystemService(NotificationManager::class.java)
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        nm.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, context.getString(R.string.notif_channel_transfer), NotificationManager.IMPORTANCE_LOW),
        )
    }
    val open = Intent(context, MainActivity::class.java).apply {
        flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
    }
    val pi = PendingIntent.getActivity(context, 0, open, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
    val parts = transferNotificationParts(context.getString(R.string.notif_transfer_title), status)
    // 使用当前这一张的字节进度，避免大库进度条长期不动或高频回调查库。
    fun NotificationCompat.Builder.withProgress(): NotificationCompat.Builder = apply {
        if (parts.permille != null) setProgress(1000, parts.permille, false)
        else if (parts.indeterminate) setProgress(0, 0, true)
    }
    val lockScreenVersion = NotificationCompat.Builder(context, CHANNEL_ID)
        .setContentTitle(parts.title)
        .setContentText(parts.publicText)
        .setSmallIcon(R.drawable.ic_notification)
        .withProgress()
        .build()
    return NotificationCompat.Builder(context, CHANNEL_ID)
        .setContentTitle(parts.title)
        .setContentText(parts.privateText)
        .setSmallIcon(R.drawable.ic_notification)
        .setOngoing(true)
        .setOnlyAlertOnce(true)
        .setContentIntent(pi)
        .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
        .setPublicVersion(lockScreenVersion)
        .withProgress()
        .build()
}

/** 声明 `foregroundServiceType="dataSync"` 以匹配清单及 WorkManager 的 FGS 类型。 */
class FlowTransferForegroundService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val waiting = FlowForegroundHandoff.verdict?.takeIf { it.isActive }
        val notification = buildTransferNotification(this, LoopStatus(LoopPhase.RUNNING))
        try {
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (refusal: IllegalStateException) {
            if (!isForegroundStartRefusal(refusal)) throw refusal
            val reason = noteFgsRefusal(FlowForegroundHandoff.control, refusal, androidBootInstant(this))
            PLog.w("PPassFlow", "foreground: startForeground refused ($reason: ${refusal.message}); recorded")
            FlowForegroundHandoff.held = false
            waiting?.complete(FgsVerdict.Refused(reason, refusal.message.orEmpty()))
            stopSelf()
            return START_NOT_STICKY
        }
        FlowForegroundHandoff.control?.recordFgsGrant(androidBootInstant(this))
        if (waiting == null) {
            // 无等待者（acquire 已超时或循环已结束）：满足 startForeground 义务后立即退出。
            FlowForegroundHandoff.held = false
            stopForegroundCompat()
            stopSelf()
            return START_NOT_STICKY
        }
        FlowForegroundHandoff.held = true
        waiting.complete(FgsVerdict.Granted)
        return START_NOT_STICKY
    }

    /**
     * Android 15：dataSync 额度在服务运行中耗尽时回调。本轮只停止并记录（不再调 startForegroundService，下轮照常再申请）；
     * 此处不记确定被拒（AOSP 在 `enableFgsTimeoutCrashBehavior` 关闭时下次 startForeground 会直接复位，仅真正抛出 "Time limit already exhausted" 才作为后台跳过依据）。
     */
    @androidx.annotation.RequiresApi(35)
    override fun onTimeout(startId: Int, fgsType: Int) {
        PLog.w("PPassFlow", "foreground: onTimeout (dataSync budget); stopping this round, the next trigger may try again")
        FlowForegroundHandoff.held = false
        FlowForegroundHandoff.control?.recordFgsBlock(FgsBlockReason.BUDGET_EXHAUSTED)
        runCatching { FlowForegroundHandoff.onLost?.invoke(FgsBlockReason.BUDGET_EXHAUSTED) }
        stopForegroundCompat()
        stopSelf()
    }

    override fun onDestroy() {
        FlowForegroundHandoff.held = false
        super.onDestroy()
    }

    private fun stopForegroundCompat() {
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        }
    }
}

/** 将 FGS 受阻原因映射为用户可见文案资源；null 表示无可展示原因。 */
fun fgsBlockNoticeRes(reason: FgsBlockReason?): Int? = when (reason) {
    FgsBlockReason.BUDGET_EXHAUSTED -> R.string.state_background_budget_paused
    FgsBlockReason.START_REFUSED -> R.string.state_background_protection_unknown
    null -> null
}
