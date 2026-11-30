// App 写 logcat 的唯一脱敏出口（受 `LogExitGateTest` 源码检查约束）：Throwable 先转文本再统一过 [Redact.redact]，
// 不直接传给系统 `Log.w(tag, msg, t)` 以防泄漏完整异常消息与 cause 链。
package com.hawkeyexb.ppass.log

import android.util.Log

object PLog {

    /** 写出端：生产 = `android.util.Log.println`；JVM 单测里换成收集器（真 Log 在 JVM 上会抛）。 */
    fun interface Sink {
        fun write(priority: Int, tag: String, message: String)
    }

    private val logcat = Sink { priority, tag, message -> Log.println(priority, tag, message) }

    @Volatile
    internal var sink: Sink = logcat

    /** 测试结束时还原。 */
    internal fun resetSink() {
        sink = logcat
    }

    // android.util.Log 的级别常量值（文档化的稳定 ABI）。
    const val VERBOSE = 2
    const val DEBUG = 3
    const val INFO = 4
    const val WARN = 5
    const val ERROR = 6

    fun v(tag: String, msg: String, tr: Throwable? = null) = write(VERBOSE, tag, msg, tr)
    fun d(tag: String, msg: String, tr: Throwable? = null) = write(DEBUG, tag, msg, tr)
    fun i(tag: String, msg: String, tr: Throwable? = null) = write(INFO, tag, msg, tr)
    fun w(tag: String, msg: String, tr: Throwable? = null) = write(WARN, tag, msg, tr)
    fun e(tag: String, msg: String, tr: Throwable? = null) = write(ERROR, tag, msg, tr)

    /** 写出前的最终文本（与 `Log.w(tag, msg, t)` 同形：msg + 换行 + 栈），已脱敏。 */
    internal fun render(msg: String, tr: Throwable?): String {
        val raw = if (tr == null) msg else msg + "\n" + tr.stackTraceToString()
        return Redact.redact(raw)
    }

    private fun write(priority: Int, tag: String, msg: String, tr: Throwable?) {
        sink.write(priority, tag, render(msg, tr))
    }
}
