// Frozen legacy types still referenced by ConfirmedStore.
package com.hawkeyexb.ppass.backup

import java.io.InputStream

/** One backup candidate: content + identity, source-agnostic
 *  (MediaStore URIs on the phone, plain files in tests). */
data class Candidate(
    val hash: String,
    val fileName: String,
    val mediaType: String,
    val bytes: Long,
    /** Re-openable content source. */
    val open: () -> InputStream,
)

data class BackupReport(
    val offered: Int,
    val pushed: Int,
    val ingested: Int,
    val duplicates: Int,
    /** manifest 返回 missing 的 hash 集合（校准确认缓存用）。 */
    val missing: Set<String>,
)
