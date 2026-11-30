// 中断待确认时，只挡「重挂后台监听」，不挡「用户在前台的补捞」。
// 使用源码断言锁住 MainActivity/foregroundCatchup 与 BackupWorker 中的门控位置。
package com.hawkeyexb.ppass

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ForegroundSyncNotFrozenTest {

    private fun codeOf(file: File): String =
        file.readText()
            .replace(Regex("/\\*.*?\\*/", RegexOption.DOT_MATCHES_ALL), "")
            .lines()
            .filterNot { it.trimStart().startsWith("//") }
            .joinToString("\n")

    private fun repoRoot(): File {
        var dir = File(System.getProperty("user.dir"))
        while (!File(dir, "apps/android").isDirectory) {
            dir = dir.parentFile ?: error("apps/android not found")
        }
        return dir
    }

    /** 夹出那个 LaunchedEffect 的**块内**源码。
     *
     *  ⚠️ 必须夹右边界。OneBackupPipelineTest 记过这个教训：只切左边界会把
     *  锚点之后的整个文件都带进来，于是"块内不许有 X"这条断言实际是在全文
     *  找 X，改坏了也照样绿。 */
    private fun launchedEffectBody(): String {
        val src = codeOf(
            File(repoRoot(), "apps/android/app/src/main/java/com/hawkeyexb/ppass/MainActivity.kt")
        )
        // 前台补捞由共用函数 `foregroundCatchup` 承载（LaunchedEffect 与 ON_RESUME 共用）。
        val from = "val foregroundCatchup ="
        assertTrue("源码锚点已消失，断言失效：$from", src.contains(from))
        val tail = src.substringAfter(from)
        val to = "LaunchedEffect(backupInterrupted)"
        assertTrue("源码结束锚点已消失，断言失效：$to", tail.contains(to))
        return tail.substringBefore(to)
    }

    @Test
    fun foreground_catchup_is_not_gated_by_the_interruption_flag() {
        val body = launchedEffectBody()
        assertTrue(
            "前台补捞必须在块内被调用",
            body.contains("triggerUserPresentBackup"),
        )
        // 块内不许命中中断标志就整块早退，否则前台同步会被冻住。
        assertFalse(
            "中断待确认时不许整块早退——那会把前台补捞一起冻住（MOB-35）",
            body.contains("if (backupInterrupted) return"),
        )
        // 依赖单语句 `if (!backupInterrupted) scheduleAutoBackup` 保证门控仅作用于重挂（不包住前台补捞）。
    }

    @Test
    fun background_rearm_is_still_gated() {
        val body = launchedEffectBody()
        assertTrue(
            "后台监听的重挂必须仍受中断标志门控（MOB-28 红线）",
            body.contains("if (!backupInterrupted) scheduleAutoBackup"),
        )
    }

    @Test
    fun resume_stays_the_only_rearm_entry_point() {
        // 除了用户点「恢复备份」，其余位置不允许无门控重挂后台监听。
        val health = codeOf(
            File(
                repoRoot(),
                "apps/android/app/src/main/java/com/hawkeyexb/ppass/backup/BackupHealth.kt",
            )
        )
        assertTrue(
            "resumeAfterInterruption 仍须是那个入口",
            health.contains("fun resumeAfterInterruption"),
        )
        // ASK_USER 分支里不许出现重挂调用。
        val askUser = health
            .substringAfter("WatchRecovery.ASK_USER ->")
            .substringBefore("WatchRecovery.NORMAL")
        assertFalse(
            "ASK_USER 分支不许重挂后台监听",
            askUser.contains("scheduleAutoBackup"),
        )
    }

    /** 全文扫描：`ensureMediaWatch(` 每次调用都必须受中断门控或属于显式重挂白名单。 */
    @Test
    fun every_incidental_rearm_path_is_gated() {
        val worker = codeOf(
            File(
                repoRoot(),
                "apps/android/app/src/main/java/com/hawkeyexb/ppass/backup/BackupWorker.kt",
            )
        )
        // 白名单：scheduleAutoBackup 是显式重挂入口（resumeAfterInterruption
        // 与开机/正常路径都靠它），它自己不设门。
        val explicitEntry = "fun scheduleAutoBackup"
        val callSites = worker.lines()
            .withIndex()
            .filter { (_, l) -> l.contains("ensureMediaWatch(") && !l.contains("fun ensureMediaWatch") }
        assertTrue("源码锚点已消失：找不到任何 ensureMediaWatch 调用", callSites.isNotEmpty())

        // scheduleAutoBackup 函数体的行号区间——它里面那一处允许无门。
        val startIdx = worker.lines().indexOfFirst { it.contains(explicitEntry) }
        assertTrue("源码锚点已消失：$explicitEntry", startIdx >= 0)
        val endIdx = worker.lines()
            .drop(startIdx + 1)
            .indexOfFirst { it.startsWith("fun ") || it.startsWith("private fun ") }
            .let { if (it < 0) worker.lines().size else startIdx + 1 + it }

        for ((idx, line) in callSites) {
            val insideExplicitEntry = idx in startIdx until endIdx
            if (insideExplicitEntry) continue
            assertTrue(
                "第 ${idx + 1} 行的 ensureMediaWatch 没有门控——中断待确认时它会" +
                    "把监听悄悄装回去，破 MOB-28 红线：${line.trim()}",
                line.contains("mayRearmWatchIncidentally"),
            )
        }
    }

    @Test
    fun interruption_copy_says_it_is_the_background_that_stopped() {
        // 文案不许自相矛盾：前台明明在传，提示不能说"什么都没在传"。
        val zh = File(
            repoRoot(),
            // 该通知仅在 Android 存在，位于 strings_android_only.xml。
            "apps/android/app/src/main/res/values-zh/strings_android_only.xml",
        ).readText()
        // 中断通知文案已统一至「系统停止了后台备份」。
        val line = zh.lines().first { it.contains("\"notif_background_stopped_body\"") }
        assertTrue("中文文案要点明停的是「后台」：$line", line.contains("后台"))
        assertTrue(
            "中文文案要告诉用户前台仍会传：$line",
            line.contains("打开 P-Pass"),
        )
    }
}
