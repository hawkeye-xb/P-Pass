package com.hawkeyexb.ppass.backup

/**
 * The user-visible background-backup truth. The stored policy is intentionally
 * not enough: Android permission and the watcher health are separate facts.
 */
sealed interface BackgroundBackupState {
    data object OffByUser : BackgroundBackupState
    data object NeedsSystemAuthorization : BackgroundBackupState
    data object Armed : BackgroundBackupState
    data object SystemStoppedWatcher : BackgroundBackupState
}

/**
 * @param producerEnabled `AutoBackupPrefs.enabled()` indicating whether the scheduler producer is active
 *   (kept without default so every caller wires the real producer state).
 */
fun backgroundBackupStateOf(
    userEnabled: Boolean,
    systemWhitelisted: Boolean,
    producerEnabled: Boolean,
    watcherScheduled: Boolean,
    watcherInterrupted: Boolean,
): BackgroundBackupState = when {
    !userEnabled -> BackgroundBackupState.OffByUser
    !systemWhitelisted -> BackgroundBackupState.NeedsSystemAuthorization
    !producerEnabled || watcherInterrupted || !watcherScheduled -> BackgroundBackupState.SystemStoppedWatcher
    else -> BackgroundBackupState.Armed
}
