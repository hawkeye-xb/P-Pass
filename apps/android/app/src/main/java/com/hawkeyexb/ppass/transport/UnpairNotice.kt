// 主动断开配对是一次性行为：确认后立刻清理本地凭据回欢迎页，同时在应用级作用域尽力发送一次
// 通知（带 pairing_id 防误删新配对），不重试、不持久化发件箱。
package com.hawkeyexb.ppass.transport

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import com.hawkeyexb.ppass.proto.Resp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** 断开通知的等待上限（iOS `UnpairNotice.timeoutMs` 同值）。 */
internal const val UNPAIR_NOTICE_TIMEOUT_MS = 5_000L

/** device.unpair 的参数：带上要结束的那次配对的配对 id（没有就不带）。 */
internal fun unpairParams(pairingId: String): JsonObject = buildJsonObject {
    if (pairingId.isNotBlank()) put("pairing_id", pairingId)
}

/**
 * 发一次，最多等 [UNPAIR_NOTICE_TIMEOUT_MS]。连不上 / 超时 = null，被拒原样返回；除外层取消外不抛。
 * 结局只用来写日志，不决定任何后续动作。
 */
internal suspend fun sendUnpairNoticeOnce(send: suspend () -> Resp): Resp? =
    withTimeoutOrNull(UNPAIR_NOTICE_TIMEOUT_MS) {
        try {
            send()
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            null
        }
    }

/**
 * 断开的固定次序：通知丢进 [background]（应用级作用域）后台发，本地清理立刻无条件执行、不等通知。
 * [notify] 必须只依赖调用前已取出的值（清理之后原配对已不在）。通知失败、挂住、超时、所在协程被取消
 * （界面被关掉）都不影响清理；通知的异常在这里吞掉（结局由 [notify] 自己写日志），不连累 [background]。
 */
internal suspend fun disconnectAndNotifyInBackground(
    notify: suspend () -> Unit,
    clearLocal: suspend () -> Unit,
    background: CoroutineScope,
) {
    try {
        background.launch {
            try {
                notify()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                // 通知只尽力一次；失败不重试、不影响已完成的断开。
            }
        }
    } catch (e: Exception) {
        // background 已关闭：放弃通知，照常清理。
    }
    withContext(NonCancellable) { clearLocal() }
}

/** 取消旧版按全限定类名打 tag 的遗留 WorkManager 通知任务。 */
internal const val LEGACY_UNPAIR_NOTICE_TAG = "com.hawkeyexb.ppass.transport.UnpairNoticeWorker"

fun cancelLegacyUnpairNotices(context: Context) {
    WorkManager.getInstance(context).cancelAllWorkByTag(LEGACY_UNPAIR_NOTICE_TAG)
}

/**
 * 墓碑：类名必须留着——WorkManager 可能在 [cancelLegacyUnpairNotices] 之前就拉起老任务（它先于
 * Application.onCreate 初始化）。拉起来也不联网，直接结束、不重试。
 */
class UnpairNoticeWorker(appContext: Context, params: WorkerParameters) : CoroutineWorker(appContext, params) {
    override suspend fun doWork(): Result = Result.failure()
}
