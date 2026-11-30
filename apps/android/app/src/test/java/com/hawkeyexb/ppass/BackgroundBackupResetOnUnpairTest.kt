package com.hawkeyexb.ppass

import com.hawkeyexb.ppass.backup.DisconnectDisposition
import com.hawkeyexb.ppass.backup.DisconnectState
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 断开配对仅停止后台生产者并绝不打开后台备份；清除用户备份意图的逻辑仅在「换新电脑的 onboarding 入口」触发。
 */
class BackgroundBackupResetOnUnpairTest {

    private fun mainActivity() =
        File("src/main/java/com/hawkeyexb/ppass/MainActivity.kt").readText()

    @Test
    fun disconnecting_stops_the_producer_and_never_turns_it_on() {
        val cleanup = mainActivity().substringAfter("private fun clearLocalPairing(")
            .substringBefore("\n}")

        // MOB-95：处置挪进了断开清单，clearLocalPairing 只按清单执行。
        assertTrue("断开必须按清单执行", cleanup.contains("applyDisconnectManifest("))
        assertEquals(
            "断开必须走停生产者、留意图的那条处置",
            DisconnectDisposition.RESET,
            DisconnectState.AUTO_BACKUP_PREFS.disposition,
        )
        val executor = File("src/main/java/com/hawkeyexb/ppass/backup/DisconnectStateManifest.kt").readText()
        assertTrue(
            "清单里 RESET 那一行的实现就是停生产者、留意图",
            executor.contains("DisconnectState.AUTO_BACKUP_PREFS -> suspendAutoBackupForPairingChange(filesDir)"),
        )
        // MOB-68 的红线，原样保留——断开的执行体（clearLocalPairing + 清单）都不许出现。
        for (body in listOf(cleanup, executor)) {
            assertFalse("断开绝不能打开后台备份", body.contains("setEnabled(true)"))
            assertFalse("断开绝不能替用户要后台备份", body.contains("setRequested(true)"))
        }
    }

    @Test
    fun the_intent_is_cleared_when_a_different_desktop_starts_onboarding() {
        // MOB-68 的原意（换台电脑要重新问）没丢，只是挪了地方。
        val onboardingBranch = mainActivity()
            .substringAfter("if (hasExistingLedgerFor(outcome.pairing))")
            .substringBefore("enterBucketPicker(outcome.pairing, firstTime = true)")

        assertTrue(
            "换新电脑走 onboarding 的那条路要清掉上一台的后台备份意图",
            onboardingBranch.contains("setRequested(false)"),
        )
    }
}
