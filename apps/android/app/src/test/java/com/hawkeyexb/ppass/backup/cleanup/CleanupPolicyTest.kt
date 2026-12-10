// #1732 / M3 PR-3：候选筛选纯逻辑反证（INV-5 / INV-6 / INV-M3-11）。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.backup.SavedGalleryEntry
import com.hawkeyexb.ppass.backup.folder.FOLDER_ID_FLAG
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CleanupPolicyTest {

    private val now = 1_800_000_000_000L
    private val day = CLEANUP_DAY_MS

    private fun hash(ch: Char): String = ch.toString().repeat(64)

    private fun order(
        id: Long,
        mediaId: Long = id,
        bucketId: Long = 10L,
        contentHash: String? = hash('a'),
        state: OrderState = OrderState.CONFIRMED,
        sourceMissing: Boolean = false,
        version: String = "100:4096",
        locationRedacted: Boolean = false,
    ) = Order(
        id = id,
        mediaId = mediaId,
        sourceVersion = version,
        bucketId = bucketId,
        contentHash = contentHash,
        state = state,
        attempts = 0,
        pairingId = "pair",
        createdAtMs = 0L,
        updatedAtMs = 0L,
        sourceMissing = sourceMissing,
        locationRedacted = locationRedacted,
    )

    private fun media(
        id: Long,
        bucketId: Long = 10L,
        version: String = "100:4096",
        bytes: Long = 4096L,
        takenAtMs: Long = now - 40 * day,
        addedAtMs: Long = now - 40 * day,
        favorite: Boolean = false,
        uri: String = "content://media/external/images/media/$id",
    ) = CleanupMedia(
        mediaId = id,
        uri = uri,
        bucketId = bucketId,
        sourceVersion = version,
        bytes = bytes,
        dateTakenMs = takenAtMs,
        dateAddedMs = addedAtMs,
        isFavorite = favorite,
        mimeType = "image/jpeg",
    )

    private fun select(
        retention: CleanupRetention = CleanupRetention.ALL,
        protectFavorites: Boolean = false,
        scope: Set<Long>? = setOf(10L),
        orders: List<Order> = emptyList(),
        orderMedia: Map<Long, CleanupMedia> = emptyMap(),
        savedEntries: Map<String, SavedGalleryEntry> = emptyMap(),
        savedMedia: Map<String, CleanupMedia> = emptyMap(),
    ) = selectCleanupCandidates(
        nowMs = now,
        retention = retention,
        protectFavorites = protectFavorites,
        scopeBucketIds = scope,
        orders = orders,
        orderMedia = orderMedia,
        savedEntries = savedEntries,
        savedMediaByUri = savedMedia,
    )

    @Test
    fun `inv5 excludes folder unconfirmed missing hash edited and out-of-scope items`() {
        val folderMediaId = FOLDER_ID_FLAG or 5L
        val valid = order(id = 1, mediaId = 1)
        val result = select(
            orders = listOf(
                valid,
                order(id = 2, mediaId = 2, bucketId = FOLDER_ID_FLAG or 9L),
                order(id = 3, mediaId = 3, state = OrderState.PENDING),
                order(id = 4, mediaId = 4, sourceMissing = true),
                order(id = 5, mediaId = 5, contentHash = null),
                order(id = 6, mediaId = 6, version = "999:4096"),
                order(id = 7, mediaId = 7, bucketId = 99L),
                order(id = 8, mediaId = folderMediaId),
            ),
            orderMedia = mapOf(
                1L to media(1),
                2L to media(2),
                3L to media(3),
                4L to media(4),
                5L to media(5),
                6L to media(6),
                7L to media(7, bucketId = 99L),
                folderMediaId to media(folderMediaId),
            ),
            scope = setOf(10L),
        )
        assertEquals(listOf(1L), result.releasable.map { it.mediaId })
    }

    @Test
    fun `location redacted orders are excluded until the original replacement completes`() {
        val redacted = order(id = 1, mediaId = 1, locationRedacted = true)
        val replaced = order(id = 2, mediaId = 2, locationRedacted = false)
        val result = select(
            orders = listOf(redacted, replaced),
            orderMedia = mapOf(1L to media(1), 2L to media(2)),
        )
        assertEquals(
            "电脑仍只有去位置副本时绝不能释放手机原图",
            listOf(2L),
            result.releasable.map { it.mediaId },
        )
    }

    @Test
    fun `inv6 default protects recent and favorite photos`() {
        val orders = listOf(
            order(id = 1, mediaId = 1, contentHash = hash('1')),
            order(id = 2, mediaId = 2, contentHash = hash('2')),
            order(id = 3, mediaId = 3, contentHash = hash('3')),
        )
        val media = mapOf(
            1L to media(1, takenAtMs = now - 5 * day, addedAtMs = now - 5 * day),
            2L to media(2, takenAtMs = now - 40 * day, addedAtMs = now - 40 * day, favorite = true),
            3L to media(3, takenAtMs = now - 40 * day, addedAtMs = now - 40 * day),
        )

        val byDefault = select(
            retention = CleanupRetention.LAST_30,
            protectFavorites = true,
            orders = orders,
            orderMedia = media,
        )
        assertEquals(listOf(3L), byDefault.releasable.map { it.mediaId })
        assertEquals(1, byDefault.protectedByAge)
        assertEquals(1, byDefault.protectedByFavorite)

        val allAndFavoritesOff = select(
            retention = CleanupRetention.ALL,
            protectFavorites = false,
            orders = orders,
            orderMedia = media,
        )
        assertEquals(setOf(1L, 2L, 3L), allAndFavoritesOff.releasable.map { it.mediaId }.toSet())
        assertEquals(0, allAndFavoritesOff.protectedCount)

        val allAndFavoritesOn = select(
            retention = CleanupRetention.ALL,
            protectFavorites = true,
            orders = orders,
            orderMedia = media,
        )
        assertEquals(setOf(1L, 3L), allAndFavoritesOn.releasable.map { it.mediaId }.toSet())
        assertEquals(1, allAndFavoritesOn.protectedByFavorite)
    }

    @Test
    fun `inv_m3_11 old photo saved today is protected by DATE_ADDED until retention is all`() {
        val savedHash = hash('f')
        val uri = "content://media/external/images/media/7"
        val entry = SavedGalleryEntry(
            mediaStoreUri = uri,
            bytes = 4096L,
            savedAtEpochMs = now - 1_000L,
        )
        val row = media(
            id = 7,
            takenAtMs = now - 3 * 365 * day,
            addedAtMs = now - 1_000L,
        )

        val default = select(
            retention = CleanupRetention.LAST_30,
            protectFavorites = true,
            orders = emptyList(),
            savedEntries = mapOf(savedHash to entry),
            savedMedia = mapOf(uri to row),
        )
        assertTrue("刚存回的老照片默认必须受保护", default.releasable.isEmpty())
        assertEquals(1, default.protectedByAge)

        val all = select(
            retention = CleanupRetention.ALL,
            protectFavorites = true,
            orders = emptyList(),
            savedEntries = mapOf(savedHash to entry),
            savedMedia = mapOf(uri to row),
        )
        assertEquals(1, all.releasable.size)
        assertEquals(CleanupOrigin.SAVED_TO_GALLERY, all.releasable.single().origin)
        assertEquals(uri, all.releasable.single().uri)
    }

    @Test
    fun `saved entries require a validated live media row with unchanged bytes`() {
        val uri = "content://media/external/images/media/8"
        val entry = SavedGalleryEntry(uri, bytes = 4096L, savedAtEpochMs = now - 40 * day)
        val other = SavedGalleryEntry("content://media/external/images/media/9", 4096L, now)

        val missingRow = select(savedEntries = mapOf(hash('a') to entry), savedMedia = emptyMap())
        assertTrue(missingRow.releasable.isEmpty())

        val resized = select(
            savedEntries = mapOf(hash('a') to entry),
            savedMedia = mapOf(uri to media(8, bytes = 2048L)),
        )
        assertTrue("字节不一致（涂改/裁剪）必须整项排除", resized.releasable.isEmpty())

        val noRowForKey = select(
            savedEntries = mapOf(hash('a') to entry, hash('b') to other),
            savedMedia = mapOf(uri to media(8)),
        )
        assertEquals(1, noRowForKey.releasable.size)
        assertEquals(uri, noRowForKey.releasable.single().uri)
    }

    @Test
    fun `scope redline allows saved items but never orders without a selected scope`() {
        val uri = "content://media/external/images/media/11"
        val entry = SavedGalleryEntry(uri, 4096L, now - 40 * day)
        val result = select(
            retention = CleanupRetention.ALL,
            scope = null,
            orders = listOf(order(id = 1, mediaId = 1)),
            orderMedia = mapOf(1L to media(1)),
            savedEntries = mapOf(hash('b') to entry),
            savedMedia = mapOf(uri to media(11)),
        )
        assertEquals(listOf(11L), result.releasable.map { it.mediaId })
    }

    @Test
    fun `submitting a batch requires the exact same local version`() {
        val candidate = CleanupCandidate(
            mediaId = 5,
            bucketId = 10,
            uri = "content://media/external/images/media/5",
            contentHash = hash('a'),
            bytes = 4096,
            sourceVersion = "100:4096",
            protectAnchorMs = now,
            takenAtMs = now,
            isFavorite = false,
            origin = CleanupOrigin.BACKUP_LEDGER,
            mimeType = "image/jpeg",
        )
        assertTrue(isSameLocalVersion(candidate, media(5)))
        assertFalse("原位编辑后 sourceVersion 变化 → 必须跳过", isSameLocalVersion(candidate, media(5, version = "200:4096")))
        assertFalse("字节数变化 → 必须跳过", isSameLocalVersion(candidate, media(5, bytes = 8192)))
        assertFalse("行已不在相册 → 必须跳过", isSameLocalVersion(candidate, null))
    }

    @Test
    fun `age protection boundary uses strict less-than`() {
        assertTrue(isProtectedByAge(now, CleanupRetention.LAST_30, now - 30 * day + 1))
        assertFalse(isProtectedByAge(now, CleanupRetention.LAST_30, now - 30 * day))
        assertFalse(isProtectedByAge(now, CleanupRetention.ALL, now - 1))
        assertTrue("时间不可判定时 fail-closed", isProtectedByAge(now, CleanupRetention.LAST_30, 0L))
    }
}
