// 开机重挂照片监听：JobInfo 的 trigger URI 与 setPersisted 在 AOSP 中互斥，每次重启都会消失，
// 需由 BOOT_COMPLETED 拉起恢复（force-stop 后系统不发此广播，符合强停后等待用户打开的预期）。
package com.hawkeyexb.ppass.backup

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.SystemClock
import com.hawkeyexb.ppass.log.PLog
import kotlin.concurrent.thread

class BootWatchReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent?) {
        // 只认开机广播（LOCKED_BOOT_COMPLETED 不处理——我们的状态在
        // credential-encrypted 存储里，用户解锁前读不到）。
        if (intent?.action != Intent.ACTION_BOOT_COMPLETED) return
        // goAsync：onReceive 返回后进程就可被回收，而对账要读文件 + 发 binder。
        // 不用 goAsync 的话这段活可能跑不完（"实测通常来得及"不算保证）。
        val pending = goAsync()
        val app = context.applicationContext
        thread(name = "ppass-boot-rearm") {
            try {
                reconcileWatchOnProcessStart(
                    app, System.currentTimeMillis(), SystemClock.elapsedRealtime(),
                )
            } catch (t: Throwable) {
                PLog.w("PPassWatch", "boot rearm failed", t)
            } finally {
                pending.finish()
            }
        }
    }
}
