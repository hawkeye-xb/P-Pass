package com.hawkeyexb.ppass.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import com.hawkeyexb.ppass.backup.order.*
import org.junit.Assert.assertEquals
import com.hawkeyexb.ppass.backup.BackupTriplet
import com.hawkeyexb.ppass.backup.MediaAccess
import com.hawkeyexb.ppass.backup.flow.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "zh-rCN-w390dp-h900dp", application = android.app.Application::class)
class SyncStageTest {
    @get:Rule val compose = createComposeRule()

    @Test fun stagesKeepFileAndRealProgress() {
        var item by mutableStateOf(CurrentItem(1, "clip.mp4", 0, 2, preparing = true))
        compose.setContent {
            PPTheme {
                HomeScreen("PC", BackupUiState.Sending(1, 2, item.fileName), {},
                    triplet = BackupTriplet(n = 2, m = 0, lastSuccessAt = 0, confirmedRaw = 0),
                    autoBackupRuleOn = true, mediaAccess = MediaAccess.FULL, hasUsableSource = true,
                    hasSelectedAlbum = true, transferRow = transferRowOf(item, TransferMark(1, 2, 0), 30000),
                    transferProgress = transferPermilleOf(item)?.div(1000f))
            }
        }
        compose.onNodeWithText("准备导入 · clip.mp4").assertIsDisplayed()
        compose.runOnIdle { item = item.copy(bytesSent = 1, preparing = false) }
        compose.onNodeWithText("发送中 · clip.mp4").assertIsDisplayed()
        compose.onNodeWithText("1 / 2 B", substring = true).assertIsDisplayed()
        compose.runOnIdle { item = item.copy(bytesSent = 2) }
        compose.onNodeWithText("电脑保存中 · clip.mp4").assertIsDisplayed()
        compose.onNodeWithText("2 / 2 B", substring = true).assertIsDisplayed()
        compose.runOnIdle { item = item.copy(bytesSent = 0, totalBytes = 0) }
        compose.onNodeWithText("电脑保存中", substring = true).assertDoesNotExist()
        compose.runOnIdle { item = item.copy(bytesSent = 1) }
        compose.onNodeWithText("1 B", substring = true).assertIsDisplayed()
    }

    @Test fun pendingAndSendingOpenNeutralDetailsWithoutFailures() {
        val row = SyncRow(RetryKey(1, "A", 1, "v"), "movie.mp4", null, failure = null, canRetry = false)
        var current by mutableStateOf<CurrentItem?>(null)
        var rows by mutableStateOf(listOf(row))
        var connection by mutableStateOf(ConnectionState(ConnectionState.Status.Offline))
        var checks = 0
        compose.setContent {
            PPTheme {
                val state = current?.let { BackupUiState.Sending(1, 1, it.fileName) }
                    ?: BackupUiState.Waiting(WaitReason.DESKTOP_UNREACHABLE)
                HomeScreen("PC", state, {}, connection = connection, syncRows = rows, syncCurrent = current,
                    syncPairingId = "A", onOpenSyncDetails = { checks++ })
            }
        }
        fun open() {
            compose.onNodeWithText("项备份失败", substring = true).assertDoesNotExist()
            val entry = compose.onNodeWithText("未完成与失败").performScrollTo().assertIsDisplayed()
            val layouts = mutableListOf<androidx.compose.ui.text.TextLayoutResult>()
            compose.onNodeWithText("未完成与失败", useUnmergedTree = true)
                .performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.GetTextLayoutResult) { it(layouts) }
            assertEquals(PPColor.Ink, layouts.single().layoutInput.style.color)
            entry.performClick()
            compose.onNodeWithText("movie.mp4").assertIsDisplayed()
            compose.onNodeWithText("重试").assertDoesNotExist()
        }
        open()
        compose.onNodeWithText("大小未知 · 等待发送").assertIsDisplayed()
        compose.onNodeWithText("返回").performClick()
        compose.runOnIdle { current = CurrentItem(1, "movie.mp4", 1, 2) }
        open()
        compose.onNodeWithText("大小未知 · 发送中").assertIsDisplayed()
        compose.runOnIdle { current = current!!.copy(bytesSent = 2) }
        compose.onNodeWithText("大小未知 · 电脑保存中").assertIsDisplayed()
        compose.runOnIdle { connection = ConnectionState(ConnectionState.Status.PairingLost) }
        compose.onNodeWithText("未完成与失败").assertDoesNotExist()
        compose.onNodeWithText("movie.mp4").assertDoesNotExist()
        compose.runOnIdle {
            assertEquals(2, checks)
            rows = emptyList()
            current = null
            connection = ConnectionState(ConnectionState.Status.Connected)
        }
        compose.onNodeWithText("未完成与失败").assertDoesNotExist()
    }

    @Test fun preparingDetailNamesFileOnlyInHeadline() {
        val row = SyncRow(RetryKey(1, "A", 1, "v"), "clip.mp4", null, failure = null, canRetry = false)
        compose.setContent {
            PPTheme {
                HomeScreen("PC", BackupUiState.Preparing, {}, syncPairingId = "A", syncRows = listOf(row),
                    syncCurrent = CurrentItem(1, "clip.mp4", 0, 0, preparing = true))
            }
        }
        compose.onNodeWithText("未完成与失败").performScrollTo().performClick()
        compose.onNodeWithText("clip.mp4").assertIsDisplayed()
        compose.onNodeWithText("大小未知 · 准备导入").assertIsDisplayed()
        compose.onAllNodesWithText("clip.mp4", substring = true).assertCountEquals(1)
    }

    @Test fun redCardOpensDetails() {
        val store = InMemoryOrderStore()
        fun add(id: Long, state: OrderState, pair: String = "A", name: String = "same.jpg"): Order {
            val row = store.insert(NewOrder(id, "v", 7, null, state, pair, fileName = name))
            if (state == OrderState.FAILED) store.transition(row.id, setOf(state), state, error = OrderError.READ)
            return row
        }
        add(1, OrderState.FAILED, name = "old.jpg")
        add(1, OrderState.PENDING)
        val failed = add(2, OrderState.FAILED)
        add(3, OrderState.CONFIRMED, name = "done.jpg")
        add(4, OrderState.FAILED, "B", "foreign.jpg")
        var pair by mutableStateOf("A")
        val rows = SyncRowIndex().project(store.currentInStates(OrderState.entries.toSet()), pair, com.hawkeyexb.ppass.backup.BackupScope(setOf(7L), null)) { id ->
            MediaDetails(MediaSnapshot(id, "v", 7, 0), "uri", "ignored", "image/jpeg", if (id == 1L) 0 else 123, 0)
        }
        val selected = mutableListOf<RetryKey>()
        var checks = 0
        val facts = FlowProjection.facts(store, FakeControl(), setOf(7), 2, null, details = rows)
        compose.setContent {
            PPTheme {
                HomeScreen("PC", backupUiStateOf(facts), {}, syncRows = facts.details, syncPairingId = pair, onOpenSyncDetails = { checks++ }, onRetryOne = { selected += it })
            }
        }
        compose.onNodeWithText("1 项备份失败").performScrollTo().performClick()
        compose.onNodeWithText("未完成与失败").assertIsDisplayed()
        compose.onNodeWithText("释放空间前仍需检查电脑上的文件。").assertIsDisplayed()
        compose.onAllNodesWithText("same.jpg").assertCountEquals(2)
        compose.onNodeWithText("大小未知 · 等待发送").assertIsDisplayed()
        compose.onNodeWithText("无法读取文件", substring = true).assertIsDisplayed()
        compose.onNodeWithText("123", substring = true).assertIsDisplayed()
        for (hidden in listOf("flow.failed", "old.jpg", "done.jpg", "foreign.jpg")) {
            compose.onNodeWithText(hidden, substring = true).assertDoesNotExist()
        }
        compose.onNodeWithText("重试").performClick()
        compose.runOnIdle {
            assertEquals(1, checks)
            assertEquals(listOf(failed.retryKey()), selected)
            pair = "B"
        }
        compose.onNodeWithText("未完成与失败").assertDoesNotExist()
        compose.onNodeWithText("same.jpg").assertDoesNotExist()
    }
}
