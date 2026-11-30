// 确定事件 / 失败通知的 Android 发送端；保留固定渠道 id 与通知 id（替换原通知而非叠发）。
package com.hawkeyexb.ppass.backup

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.hawkeyexb.ppass.MainActivity
import com.hawkeyexb.ppass.R

class SystemFailureNotifier(
    private val context: Context,
    private val prefs: NotifyOnFailurePrefs,
) : FailureNotifier {
    override fun enabled(): Boolean = prefs.enabled()

    override fun postFailure(failedItems: Int) {
        // 具备运行时与系统通知权限时才发送。
        if (!canPostNotifications(context)) return
        val nm = context.getSystemService(NotificationManager::class.java)
        ensureAttentionChannel(context, nm)
        val open = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pi = PendingIntent.getActivity(
            context,
            0,
            open,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = NotificationCompat.Builder(context, FAIL_CHANNEL_ID)
            .setContentTitle(context.getString(R.string.notif_backup_failed_title))
            .setContentText(context.resources.getQuantityString(R.plurals.notif_backup_failed_body, failedItems, failedItems))
            .setSmallIcon(R.drawable.ic_notification)
            .setAutoCancel(true)
            .setContentIntent(pi)
            .build()
        nm.notify(FAIL_NOTIFICATION_ID, notification)
    }

    private companion object {
        const val FAIL_NOTIFICATION_ID = 2027
    }
}

/** 保持固定渠道 id（`ppass.backup.failed`）以保留用户既调渠道设置；承载「需要你处理」确定事件。 */
internal const val FAIL_CHANNEL_ID = "ppass.backup.failed"

private fun ensureAttentionChannel(context: Context, nm: NotificationManager) {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        nm.createNotificationChannel(
            NotificationChannel(
                FAIL_CHANNEL_ID,
                context.getString(R.string.notif_channel_backup_failed),
                NotificationManager.IMPORTANCE_DEFAULT,
            ),
        )
    }
}

/** 每类确定事件使用独立通知 id（避开 FGS 2026 与失败通知 2027）与独立 requestCode。 */
internal fun definitiveNotificationIdOf(event: DefinitiveEvent): Int = when (event) {
    DefinitiveEvent.PAIRING_LOST -> 2028
    DefinitiveEvent.MEDIA_ACCESS_REVOKED -> 2029
    DefinitiveEvent.BACKGROUND_STOPPED -> 2030
}

/**
 * 确定事件 Android 发送端，点击跳转对应处理入口（配对失效/后台被停进 App，相册权限进系统应用详情页）。
 */
class SystemDefinitiveEventNotifier(
    private val context: Context,
    private val prefs: NotifyOnFailurePrefs,
) : DefinitiveEventNotifier {
    override fun enabled(): Boolean = prefs.enabled() && canPostNotifications(context)

    override fun post(notice: DefinitiveNotice) {
        if (!canPostNotifications(context)) return
        val nm = context.getSystemService(NotificationManager::class.java)
        ensureAttentionChannel(context, nm)
        val (title, body) = when (notice) {
            DefinitiveNotice.PairingLost ->
                R.string.pairing_lost_title to R.string.notif_pairing_lost_body
            is DefinitiveNotice.MediaAccessRevoked ->
                if (notice.now == MediaAccess.NONE) {
                    R.string.no_media_access_title to R.string.notif_media_none_body
                } else {
                    R.string.partial_access_title to R.string.notif_media_partial_body
                }
            is DefinitiveNotice.BackgroundStopped ->
                if (notice.batteryOnly) {
                    R.string.notif_battery_reenabled_title to R.string.notif_battery_reenabled_body
                } else {
                    R.string.notif_background_stopped_title to R.string.notif_background_stopped_body
                }
        }
        val target = when (notice.event) {
            DefinitiveEvent.MEDIA_ACCESS_REVOKED -> Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.fromParts("package", context.packageName, null),
            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            DefinitiveEvent.PAIRING_LOST, DefinitiveEvent.BACKGROUND_STOPPED ->
                Intent(context, MainActivity::class.java).apply {
                    flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
                }
        }
        val id = definitiveNotificationIdOf(notice.event)
        val pi = PendingIntent.getActivity(
            context,
            id,
            target,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val bodyText = context.getString(body)
        val notification = NotificationCompat.Builder(context, FAIL_CHANNEL_ID)
            .setContentTitle(context.getString(title))
            .setContentText(bodyText)
            .setStyle(NotificationCompat.BigTextStyle().bigText(bodyText))
            .setSmallIcon(R.drawable.ic_notification)
            .setAutoCancel(true)
            .setContentIntent(pi)
            .build()
        nm.notify(id, notification)
    }

    override fun cancel(event: DefinitiveEvent) {
        NotificationManagerCompat.from(context).cancel(definitiveNotificationIdOf(event))
    }
}

/** 当前是否可发非 FGS 通知（API 33+ 须 POST_NOTIFICATIONS，且系统设置未关闭通知）。 */
fun canPostNotifications(context: Context): Boolean {
    val granted = Build.VERSION.SDK_INT < 33 ||
        ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
    return granted && NotificationManagerCompat.from(context).areNotificationsEnabled()
}
