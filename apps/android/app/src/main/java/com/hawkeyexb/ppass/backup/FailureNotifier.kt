// Boundary between the failure path (JVM-testable) and Android system notifications.
// Notification sending is best-effort and suppressed failures never affect persisted backup state.
package com.hawkeyexb.ppass.backup

/** Implementation gate: only [enabled] may suppress, never the caller's ledger path. */
interface FailureNotifier {
    /** The user's "备份失败时通知我" preference (NotifyOnFailurePrefs). */
    fun enabled(): Boolean

    /**
     * Post one system notification for the terminal-failure transition.
     *
     * @param failedItems total items currently in FAILED_NEEDS_USER — the
     *   honest count the message shows, folded by the fixed notification id
     *   (a second failure replaces the first, never a second buzz).
     */
    fun postFailure(failedItems: Int)
}

/** JVM-side default: a FlowRunner built without an Android runtime stays silent. */
object NoopFailureNotifier : FailureNotifier {
    override fun enabled(): Boolean = false
    override fun postFailure(failedItems: Int) = Unit
}
