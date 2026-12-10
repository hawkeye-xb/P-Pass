// 存回项验活与候选输入的纯逻辑反证：hash 键、URI 索引与取消传播。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.backup.SavedGalleryEntry
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class CleanupServicePureTest {

    private val hashA = "ab".repeat(32)
    private val hashB = "cd".repeat(32)
    private val uriA = "content://media/external/images/media/41"
    private val uriB = "content://media/external/images/media/42"

    private fun entry(uri: String) = SavedGalleryEntry(uri, bytes = 4096L, savedAtEpochMs = 1L)

    private fun media(id: Long, uri: String) = CleanupMedia(
        mediaId = id,
        uri = uri,
        bucketId = 10L,
        sourceVersion = "100:4096",
        bytes = 4096L,
        dateTakenMs = 1L,
        dateAddedMs = 1L,
        isFavorite = false,
        mimeType = "image/jpeg",
    )

    @Test
    fun `validated saved entries are keyed by the real blake3 hash and never by uri`() = runBlocking {
        val validated = validatedSavedEntries(
            mapOf(hashA to entry(uriA), hashB to entry(uriB)),
        ) { _, _ -> true }

        assertEquals(setOf(hashA, hashB), validated.keys)
        assertEquals(uriA, validated.getValue(hashA).mediaStoreUri)

        val mediaById = mapOf(41L to media(41, uriA), 42L to media(42, uriB))
        val byUri = buildSavedMediaByUri(validated, mediaById)
        assertEquals(setOf(uriA, uriB), byUri.keys)
        assertEquals(41L, byUri.getValue(uriA).mediaId)

        val selection = selectCleanupCandidates(
            nowMs = 10_000L,
            retention = CleanupRetention.ALL,
            protectFavorites = false,
            scopeBucketIds = null,
            orders = emptyList(),
            orderMedia = emptyMap(),
            savedEntries = validated,
            savedMediaByUri = byUri,
        )
        assertEquals(2, selection.releasable.size)
        assertEquals(
            "送进 asset.verify_present 的 contentHash 必须是 BLAKE3 hash，绝不能是 content:// URI",
            setOf(hashA, hashB),
            selection.releasable.map { it.contentHash }.toSet(),
        )
        assertTrue(selection.releasable.none { it.contentHash.startsWith("content://") })
    }

    @Test
    fun `cancellation while validating saved entries propagates and stops the loop`() = runBlocking {
        var visited = 0
        try {
            validatedSavedEntries(
                mapOf(hashA to entry(uriA), hashB to entry(uriB)),
            ) { hash, _ ->
                visited++
                if (hash == hashA) throw CancellationException("page closed")
                true
            }
            fail("CancellationException 必须向上传播")
        } catch (expected: CancellationException) {
            assertEquals("取消后不得继续遍历并误删后面的有效存回记录", 1, visited)
        }
    }

    @Test
    fun `saved entry is valid only when the hit is the same saved gallery uri`() {
        val entry = entry(uriA)
        assertTrue(
            isSavedEntryStillValid(
                entry,
                com.hawkeyexb.ppass.backup.LocalGalleryHit(uriA, 4096L, com.hawkeyexb.ppass.backup.LocalGallerySource.SAVED_GALLERY),
            ),
        )
        assertEquals(
            false,
            isSavedEntryStillValid(
                entry,
                com.hawkeyexb.ppass.backup.LocalGalleryHit(uriB, 4096L, com.hawkeyexb.ppass.backup.LocalGallerySource.SAVED_GALLERY),
            ),
        )
        assertEquals(
            false,
            isSavedEntryStillValid(
                entry,
                com.hawkeyexb.ppass.backup.LocalGalleryHit(uriA, 4096L, com.hawkeyexb.ppass.backup.LocalGallerySource.BACKUP_LEDGER),
            ),
        )
    }
}
