package com.hawkeyexb.ppass.backup.flow

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MOB62RuntimeInitializationTest {
    private fun source(): String =
        File("src/main/java/com/hawkeyexb/ppass/backup/flow/AndroidFlowRuntime.kt").readText()

    /** 原生初始化不得持有 runtimeLock，避免阻塞全部运行时入口。 */
    @Test
    fun runtime_map_lock_never_wraps_native_provider_open() {
        val source = source()
        val runtimeFor = source.substringAfter("internal fun runtimeFor(context: Context)").substringBefore("private fun buildRuntime(")
        assertFalse("runtimeFor 里不许直接 open 原生仓库", runtimeFor.contains("sharedNativeProvider(app)"))
        assertTrue("构造在专门的线程上跑", runtimeFor.contains("thread(name = \"ppass-flow-init\")"))
        assertTrue("调用方有界等待初始化", runtimeFor.contains("task.get(INIT_TIMEOUT_MS, TimeUnit.MILLISECONDS)"))
        assertTrue("超时要留痕", runtimeFor.contains("initialization still running after"))
        val build = source.substringAfter("private fun buildRuntime(")
        assertTrue("原生 open 在构造里", build.contains("sharedNativeProvider(app)"))
    }

    /** 原生仓库进程内单例开一次永不关（同进程第二次 open 会永久阻塞）；解配仅 revoke 在飞传输而不 close。 */
    @Test
    fun the_native_provider_is_opened_once_per_process_and_never_closed() {
        val source = source()
        assertTrue(
            "原生仓库必须是进程内单例",
            source.contains("private var sharedNativeProvider: AndroidNativeIrohBlobsProvider?"),
        )
        // 唯一一处真 open，在单例的惰性初始化里。
        assertTrue(
            "只允许单例里 open 一次",
            source.split("AndroidNativeIrohBlobsProvider.open(").size - 1 == 1,
        )
        // 真 open 和「复用」必须分开打日志：一个进程里「opening」只该出现
        // 一次，出现第二次就是单例被绕过了（而第二次打开会永久阻塞）。
        assertTrue(
            "真 open 要有独立的一条日志",
            source.contains("native blobs provider: opening (once per process)"),
        )
        val clear = source.substringAfter("fun clearFlowRuntime(").substringBefore("\n}")
        assertFalse("解除配对不许关仓库——关了同一进程内再也开不回来", clear.contains(".close()"))
        assertTrue("解除配对要停掉在飞的传输", clear.contains("sharedNativeProvider?.revoke("))
        assertTrue("旧运行时仍要显式关", clear.contains("stale?.shutdown()"))
    }
}
