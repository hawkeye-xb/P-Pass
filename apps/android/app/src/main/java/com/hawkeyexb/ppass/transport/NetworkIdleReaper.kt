// 空闲回收 iroh endpoint：iroh endpoint 空闲时仍会周期 ping relay 与发 net report，
// 当 App 不在前台且引擎本轮结束并等待 [graceMs] 后关闭（有在飞任务时延后再试），下次按需懒绑定。
package com.hawkeyexb.ppass.transport

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

internal const val NETWORK_IDLE_GRACE_MS = 30_000L

internal class NetworkIdleReaper(
    private val scope: CoroutineScope,
    /** 关掉空闲的 endpoint。返回 false = 现在不能关（有东西在用），过一会再试。 */
    private val park: suspend () -> Boolean,
    private val graceMs: Long = NETWORK_IDLE_GRACE_MS,
    private val log: (String) -> Unit = {},
) {
    private val lock = Any()
    private var foreground = false
    private var engineBusy = false
    private var pending: Job? = null

    /** App 有可见的 Activity。 */
    fun setForeground(visible: Boolean) = update { foreground = visible }

    /** Flow 引擎这一轮还没结束（检查 / 传输中）。 */
    fun setEngineBusy(busy: Boolean) = update { engineBusy = busy }

    /** 有 endpoint 刚绑上（懒绑定）：已经空闲的话重新排一次回收，别让它又一直挂着。 */
    fun onBound() = update {}

    private fun update(change: () -> Unit) = synchronized(lock) {
        change()
        if (idle()) {
            if (pending?.isActive != true) pending = scope.launch { reap() }
        } else {
            pending?.cancel()
            pending = null
        }
    }

    private fun idle() = !foreground && !engineBusy

    private suspend fun reap() {
        while (true) {
            delay(graceMs)
            if (!synchronized(lock) { idle() }) return
            if (park()) {
                log("network idle for ${graceMs}ms in background: endpoints parked")
                return
            }
            log("network idle but still in use: retrying in ${graceMs}ms")
        }
    }
}
