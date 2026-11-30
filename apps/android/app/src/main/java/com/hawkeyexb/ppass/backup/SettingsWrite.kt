// 设置写盘的 UI 边界：store 写失败一律抛出以暴露后台问题，UI 侧经此写盘并从盘重读保证显示值等于磁盘事实。
package com.hawkeyexb.ppass.backup

import androidx.annotation.StringRes
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.log.PLog

internal class SettingsWriter(private val notify: (Int) -> Unit) {

    /**
     * 执行写盘（成功返回 true；失败记日志、提示 [failedText] 返回 false，调用方不得继续执行副作用）。
     */
    fun write(what: String, value: Any?, @StringRes failedText: Int = R.string.setting_save_failed, op: () -> Unit): Boolean =
        try {
            op()
            PLog.i(TAG, "settings: saved $what=$value")
            true
        } catch (e: Exception) {
            PLog.w(TAG, "settings: write failed ($what)", e)
            notify(failedText)
            false
        }

    /** 非用户交互触发的写盘（对账、启动初始化等）：失败只记日志、不弹窗，返回 false。 */
    fun quiet(what: String, value: Any?, op: () -> Unit): Boolean =
        try {
            op()
            PLog.i(TAG, "settings: saved $what=$value")
            true
        } catch (e: Exception) {
            PLog.w(TAG, "settings: write failed ($what)", e)
            false
        }

    /** 写 [value]，然后返回盘上的真实值（[load]）——成功时就是 [value]，失败时是原来的值。界面拿返回值显示。 */
    fun <T> persist(what: String, value: T, save: (T) -> Unit, load: () -> T): T {
        write(what, value) { save(value) }
        return load()
    }

    private companion object {
        const val TAG = "PPassSettings"
    }
}

/** 配对文件写盘（成功返回 null，失败记日志并返回原因供配对失败页展示，防止进入重启即丢的假配对状态）。 */
internal fun savePairingOrError(save: () -> Unit): String? =
    try {
        save()
        null
    } catch (e: Exception) {
        PLog.w("PPassPair", "pair: cannot persist pairing.json", e)
        e.message ?: e.javaClass.simpleName
    }
