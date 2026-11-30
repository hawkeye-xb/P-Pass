// Maps each desktop `reason` to its phone-side outcome across offer/status rejections and `flow.failed` pushes.
// Exhaustive over [Reason] without an `else` branch so newly added reasons force explicit placement.
package com.hawkeyexb.ppass.transport

import com.hawkeyexb.ppass.proto.Reason

enum class ReasonClass {
    /**
     * The desktop no longer recognizes this pairing: delete local pairing state (PairingRejectionCleanup) and prompt re-scan.
     */
    PAIRING_LOST,
    /** P-Pass on one side is too old for the other: stop, count nothing, keep the pairing, say which. */
    OUTDATED,
    /** Desktop-side problems: stop the round, count nothing, show the cause, retry later. */
    STORAGE_FULL,
    LIBRARY_UNAVAILABLE,
    STORAGE_FAILED,
    DESKTOP_INTERNAL,
    /** The path did not carry the item: stays resumable, counts nothing. */
    PATH,
    /** Should not happen — a request the desktop could not use, the two sides' records of this one
     *  item out of step, or a reason this build does not know: one item failed. Skip it, carry on
     *  with the round, count an attempt (MAX_FAILURES), reconciliation retries it; logged with its
     *  reason and queue sequence. */
    ITEM_FAILED,
}

fun reasonClassOf(reason: Reason): ReasonClass = when (reason) {
    // Only the two explicit "not paired" answers unpair; role_forbidden means the pairing itself is valid.
    Reason.NOT_PAIRED, Reason.PAIRING_MISMATCH -> ReasonClass.PAIRING_LOST
    // unsupported_method: the desktop does not know a method this phone relies on — it is too old.
    Reason.PHONE_OUTDATED, Reason.DESKTOP_OUTDATED, Reason.UNSUPPORTED_METHOD -> ReasonClass.OUTDATED
    Reason.STORAGE_FULL -> ReasonClass.STORAGE_FULL
    Reason.LIBRARY_UNAVAILABLE -> ReasonClass.LIBRARY_UNAVAILABLE
    Reason.STORAGE_FAILED -> ReasonClass.STORAGE_FAILED
    Reason.INTERNAL -> ReasonClass.DESKTOP_INTERNAL
    Reason.FETCH_FAILED -> ReasonClass.PATH
    Reason.ROLE_FORBIDDEN, Reason.BAD_REQUEST, Reason.NOT_FOUND, Reason.BACKUP_FAILED, Reason.CANCELLED,
    Reason.PAIR_TOKEN_INVALID, Reason.PAIR_CODE_WRONG, Reason.GRANT_NOT_FOUND, Reason.GRANT_CONFLICT, Reason.UNKNOWN,
    -> ReasonClass.ITEM_FAILED
}

fun isPairingLost(reason: Reason): Boolean = reasonClassOf(reason) == ReasonClass.PAIRING_LOST

/**
 * A successful `hello` lacking this phone's pairing id indicates the desktop has no matching pairing record.
 */
fun helloDeniesPairing(advertisedPairingId: String?, localPairingId: String): Boolean =
    advertisedPairingId.isNullOrBlank() || advertisedPairingId != localPairingId
