// `triggerUserPresentBackup` fires for foreground user actions even when the background auto-backup switch is off.
package com.hawkeyexb.ppass.backup

import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test

class NET06UserPresentBackupNotGatedTest {
    @Test
    fun user_present_backup_is_not_gated_by_the_automatic_backup_switch() {
        val source = File("src/main/java/com/hawkeyexb/ppass/backup/BackupWorker.kt").readText()
        val fnBody = source.substringAfter("fun triggerUserPresentBackup(context: Context)")
            .substringBefore("\n\nfun triggerManualBackup")
        assertTrue(
            "confirming a scope while a human is present must not be silenced by the " +
                "background auto-backup switch — pass automatic=false",
            fnBody.contains("automatic = false"),
        )
    }
}
