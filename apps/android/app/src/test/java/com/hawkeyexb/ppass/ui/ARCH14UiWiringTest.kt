// FlowUiProjection 生产接线源码门禁（holder → MainActivity → HomeScreen / 前台服务通知，失败通知 main 无调用点）。
package com.hawkeyexb.ppass.ui

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ARCH14UiWiringTest {
    private val main = File("src/main/java/com/hawkeyexb/ppass")
    private fun read(path: String) = File(main, path).readText()

    private val home get() = read("ui/HomeScreen.kt")
    private val activity get() = read("MainActivity.kt")
    private val holder get() = read("backup/BackupUiStateHolder.kt")

    // 反证：MainActivity 不把 holder.cancelConfirmCount 交给 HomeScreen → 确认框永远不出现，红。
    @Test
    fun the_cancel_remaining_row_and_dialog_are_wired_end_to_end() {
        val call = activity.substringAfter("HomeScreen(").substringBefore("onDisconnect")
        listOf(
            "cancelRemainingCount = holder.cancelRemainingCount.value",
            "onRequestCancelRemaining = { holder.requestCancelRemaining() }",
            "cancelConfirmCount = holder.cancelConfirmCount.value",
            "onConfirmCancelRemaining = { holder.confirmCancelRemaining() }",
            "onDismissCancelRemaining = { holder.dismissCancelRemaining() }",
            "skippedCount = holder.skippedCount.value",
            "onRestoreSkipped = { holder.restoreSkipped() }",
            "transferProgress = holder.transferProgress.value",
            "waitReasonRes = holder.waitReasonNotice.value",
            "desktopLowSpace = holder.desktopLowSpace.value",
        ).forEach { assertTrue("MainActivity → HomeScreen 缺少 `$it`", call.contains(it)) }

        assertTrue(holder.contains("cancelRemainingRowCount(p, pairingLostState.value.value)"))
        assertTrue(holder.contains("_skippedCount.value = skippedRowCount(p)"))
        // 命令带日志名转发引擎。
        assertTrue(holder.contains("fun restoreSkipped() = command(\"restore-skipped\") { gateway?.restoreSkipped() }"))
        assertTrue(holder.contains("_triplet.value = flowTripletOf(p, lastBucketIds)"))
        assertTrue(holder.contains("_waitReasonNotice.value = waitReasonTextRes(p)"))
        assertTrue(holder.contains("_desktopLowSpace.value = desktopLowSpaceWarning(p)"))
        assertTrue(holder.contains("transferPermilleOf(p.current)"))
        assertTrue("点那一行要先向引擎要快照再弹框", holder.contains("fun requestCancelRemaining()") && holder.contains("g.remainingSnapshot()"))
    }

    // 取消边界为弹窗那一刻拿到的快照，确认时不重算。
    @Test
    fun the_cancel_confirmation_hands_back_the_snapshot_taken_when_the_dialog_opened() {
        val request = holder.substringAfter("fun requestCancelRemaining()").substringBefore("fun restoreSkipped()")
        assertTrue(request.contains("cancelSnapshot = snapshot.takeIf { it.count > 0 }"))
        assertTrue(request.contains("_cancelConfirmCount.value = cancelSnapshot?.count"))
        val confirm = holder.substringAfter("fun confirmCancelRemaining()").substringBefore("private fun currentFacts")
        assertTrue(confirm.contains("val snapshot = cancelSnapshot ?: return"))
        assertTrue(confirm.contains("gateway?.cancelRemaining(snapshot)"))
        assertFalse("确认时不许重算", confirm.contains("remainingSnapshot()"))
    }

    // UI 只经 EngineGateway 操作引擎。
    @Test
    fun the_holder_reaches_the_engine_only_through_the_gateway() = kotlinx.coroutines.test.runTest {
        val calls = mutableListOf<String>()
        val fakeGateway = object : com.hawkeyexb.ppass.backup.EngineGateway {
            override val view = kotlinx.coroutines.flow.MutableStateFlow<com.hawkeyexb.ppass.backup.flow.EngineView?>(null)
            override val revision = kotlinx.coroutines.flow.emptyFlow<Long>()
            override fun facts(bucketIds: Set<Long>?, inScopeTotal: Long?, sinceSec: Long?) =
                com.hawkeyexb.ppass.backup.flow.FlowProjection(view = null, confirmed = 0L, inScopeTotal = inScopeTotal, failed = 0L)
            override suspend fun pause() { calls += "pause" }
            override suspend fun resume() { calls += "resume" }
            override suspend fun remainingSnapshot(): com.hawkeyexb.ppass.backup.flow.RemainingSnapshot = error("unused")
            override suspend fun cancelRemaining(snapshot: com.hawkeyexb.ppass.backup.flow.RemainingSnapshot) { calls += "cancel" }
            override suspend fun restoreSkipped() { calls += "restore" }
            override fun syncDetails() = emptyList<com.hawkeyexb.ppass.backup.flow.SyncRow>()
            override suspend fun retryOne(key: com.hawkeyexb.ppass.backup.flow.RetryKey) = false
            override suspend fun retryFailed() { calls += "retry" }
            override fun onMediaChanged() { calls += "media" }
            override fun close() { calls += "close" }
        }
        com.hawkeyexb.ppass.backup.dispatchFlowCommand(com.hawkeyexb.ppass.backup.flow.FlowCommand.Pause, fakeGateway) { calls += "wake" }
        com.hawkeyexb.ppass.backup.dispatchFlowCommand(com.hawkeyexb.ppass.backup.flow.FlowCommand.Continue, fakeGateway) { calls += "wake" }
        com.hawkeyexb.ppass.backup.dispatchFlowCommand(com.hawkeyexb.ppass.backup.flow.FlowCommand.Retry, fakeGateway) { calls += "wake" }
        com.hawkeyexb.ppass.backup.dispatchFlowCommand(com.hawkeyexb.ppass.backup.flow.FlowCommand.Wake, fakeGateway) { calls += "wake" }
        assertEquals(listOf("pause", "resume", "retry", "wake"), calls)
    }

    // 确认框展示 N 且关闭按钮不得叫「取消」。
    @Test
    fun the_confirm_dialog_names_N_and_its_dismiss_button_is_not_called_cancel() {
        val dialog = home.substringAfter("if (cancelConfirmCount != null) {").substringBefore("\n    Column(")
        assertTrue(dialog.contains("R.plurals.cancel_remaining_confirm_title, cancelConfirmCount, cancelConfirmCount"))
        assertTrue(dialog.contains("R.plurals.cancel_remaining_label, cancelConfirmCount, cancelConfirmCount"))
        val dismiss = dialog.substringAfter("dismissButton")
        assertTrue(dismiss.contains("R.string.back"))
        assertFalse(dismiss.contains("R.string.cancel)"))
    }

    // 取消轮的 UI 删掉：英雄区的「取消当前轮」、「当前轮已取消」状态、取消轮的恢复管线。
    // 取消只剩一个入口：设置卡「取消剩余 N 张」；恢复只剩一个入口：设置卡「已跳过的照片 · 点击恢复」。
    // 反证：把英雄区的「取消当前轮」加回来 → 第一条断言红。
    @Test
    fun the_cancellation_round_ui_is_gone_and_there_is_exactly_one_cancel_entry() {
        listOf("backup_cancel_current_round", "backup_round_cancelled", "CancelledCurrentRound", "restoreCancelledRounds", "cancelledRoundNotice")
            .forEach { gone ->
                assertFalse("HomeScreen 还在引用 $gone", home.contains(gone))
                assertFalse("MainActivity 还在引用 $gone", activity.contains(gone))
                assertFalse("holder 还在引用 $gone", holder.contains(gone))
            }
        assertEquals(1, Regex("onClick = if \\(commandPending\\) null else onRequestCancelRemaining").findAll(home).count())
        val skippedRow = home.substringAfter("if (skippedCount != null) {").substringBefore("\n                }\n")
        assertTrue(skippedRow.contains("R.string.cancelled_round_cell_label"))
        assertTrue(skippedRow.contains("R.string.cancelled_round_cell_value, skippedCount.toInt()"))
        assertTrue(skippedRow.contains("onRestoreSkipped"))
    }

    // 「电脑上少了照片、正在重新传回」提示：Flow 自动补传不打扰，此处确保已清理。
    @Test
    fun the_reupload_notice_is_gone() {
        val notices = read("ui/HomeNotices.kt")
        assertFalse(notices.contains("reupload_notice"))
        assertFalse(notices.contains("reuploadCount"))
        assertFalse(holder.contains("reuploadNoticeCount"))
        assertFalse(activity.contains("reuploadNoticeCount"))
    }

    // 英雄区与通知共用同一个进度千分比函数。
    @Test
    fun the_hero_bar_and_the_transfer_notification_share_one_progress_function() {
        val fgs = read("backup/flow/FlowTransferForegroundService.kt")
        assertTrue(fgs.contains("val permille = transferPermilleOf(current)"))
        assertFalse(fgs.contains("* 1000) / current.totalBytes"))
        assertTrue(home.contains("val progress = transferProgress"))
        assertFalse(home.contains("roundProgress"))
    }

    // 失败通知代码保留但 main 中无调用点。
    @Test
    fun the_failure_notification_is_kept_but_never_posted() {
        val callers = main.walkTopDown()
            .filter { it.isFile && it.extension == "kt" }
            .filterNot { it.name == "FailureNotifier.kt" || it.name == "SystemFailureNotifier.kt" }
            .filter { f -> f.readText().let { it.contains("postFailure(") || it.contains("SystemFailureNotifier(") } }
            .map { it.name }
            .toList()
        assertEquals("失败通知不该有调用点", emptyList<String>(), callers)
        assertTrue(File(main, "backup/SystemFailureNotifier.kt").isFile)
        val fail = read("backup/flow/FlowEngine.kt").substringAfter("private fun fail(").substringBefore("store.transition(")
        assertTrue("调用点必须写明为什么不发", fail.contains("故意不在这里调用") && fail.contains("分类") && fail.contains("兜底"))
    }
}
