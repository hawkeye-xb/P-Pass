package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.backup.order.*
import com.hawkeyexb.ppass.backup.folder.FOLDER_ID_FLAG
import com.hawkeyexb.ppass.backup.factsOrUnreadable
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

class SyncOrderTest {
    @Test fun deletedFolderItemDisappearsBeforeRescan() = runTest {
        val folder = FOLDER_ID_FLAG or 71L
        val rig = Rig(this, inScopeBuckets = setOf(folder))
        try {
            val id = FOLDER_ID_FLAG or 4L
            rig.order(rig.photo(id, 1, bucketId = folder), OrderState.FAILED)
            val index = SyncRowIndex()
            assertEquals(1, rig.engine.syncDetails(index).size)
            rig.media.remove(id)
            index.invalidate()
            assertTrue(rig.engine.syncDetails(index).isEmpty())
            assertEquals(OrderState.FAILED, rig.state(id))
        } finally { rig.close() }
    }

    @Test fun unselectedRevokedFolderNeverReadAndAlbumCanRetry() = runTest {
        val folder = FOLDER_ID_FLAG or 71L
        val media = FakeMedia()
        val reads = mutableListOf<Long>()
        val source = object : MediaSnapshotSource by media {
            override fun lookup(mediaId: Long): MediaDetails? {
                reads += mediaId
                if (mediaId != 1L) throw SourceUnavailableException("private folder")
                return media.lookup(mediaId)
            }
        }
        val rig = Rig(this, primaryMedia = media, mediaOverride = source)
        try {
            val a = rig.order(rig.photo(1, 1), OrderState.FAILED)
            rig.order(rig.photo(FOLDER_ID_FLAG or 2L, 2, bucketId = folder), OrderState.FAILED)
            media.since = 0L
            val rows = rig.engine.syncDetails()
            assertEquals(listOf(a.id), rows.map { it.key.id })
            assertTrue(reads.all { it == 1L })
            assertTrue(rig.engine.retryOne(rows.single().key).await())
            rig.settle()
            assertEquals(OrderState.CONFIRMED, rig.state(1))
        } finally { rig.close() }
    }

    @Test fun unavailableSelectedSourceIsVisibleButDoesNotBlockAlbum() = runTest {
        val folder = FOLDER_ID_FLAG or 71L
        val media = FakeMedia()
        val source = object : MediaSnapshotSource by media {
            override fun lookup(mediaId: Long): MediaDetails? {
                if (mediaId != 1L) throw SourceUnavailableException("private folder")
                return media.lookup(mediaId)
            }
        }
        val rig = Rig(this, primaryMedia = media, mediaOverride = source, inScopeBuckets = setOf(folder))
        try {
            val a = rig.order(rig.photo(1, 1), OrderState.FAILED)
            rig.order(rig.photo(FOLDER_ID_FLAG or 2L, 2, bucketId = folder), OrderState.FAILED)
            val rows = rig.engine.syncDetails()
            assertEquals(listOf(a.id), rows.filter { it.canRetry }.map { it.key.id })
            assertEquals(com.hawkeyexb.ppass.R.string.state_waiting_source_unavailable, rows.last().status(null))
            val facts = FlowProjection.facts(rig.store, rig.control, setOf(7L, folder), 2, null,
                sinceSec = 0, scopeTimeOf = { id, _ -> source.lookup(id)!!.snapshot.dateAddedSec }, details = rows)
            assertEquals(2L, facts.failed)
            assertTrue(rig.engine.retryOne(rows.first().key).await())
            rig.settle()
            assertEquals(OrderState.CONFIRMED, rig.state(1))
        } finally { rig.close() }
    }

    @Test fun movedAndRedatedMediaUseLiveScope() = runTest {
        val rig = Rig(this)
        try {
            val first = rig.photo(1, 1, dateAdded = 0)
            val second = rig.photo(2, 2, dateAdded = 100)
            rig.order(first, OrderState.FAILED)
            rig.order(second, OrderState.FAILED)
            rig.media.since = 50
            rig.media.put(first.copy(dateAdded = 100))
            rig.media.put(second.copy(bucketId = 8))
            assertEquals(listOf(1L), rig.engine.syncDetails().map { it.key.mediaId })
            rig.media.put(first.copy(dateAdded = 49))
            assertTrue(rig.engine.syncDetails().isEmpty())
        } finally { rig.close() }
    }

    @Test fun cancellationAndDatabaseErrorsAreNotSourceFailures() {
        val dbError = IllegalStateException("db locked")
        var seen: Exception? = null
        assertFalse(factsOrUnreadable(null, null, { seen = it }) { throw dbError }.countsReadable)
        assertSame(dbError, seen)
        assertThrows(CancellationException::class.java) {
            factsOrUnreadable(null, null, {}) { throw CancellationException() }
        }
    }

    @Test fun summaryAndDetailsRejectEditedForeignAndOutOfScopeBeforeRescan() = runTest {
        val rig = Rig(this)
        try {
            val edited = rig.photo(1, 1)
            rig.order(edited, OrderState.FAILED)
            rig.media.put(edited.copy(modified = 999))
            rig.order(rig.photo(2, 2, bucketId = 10), OrderState.FAILED)
            val foreign = rig.photo(3, 3)
            rig.store.insert(NewOrder(3, foreign.snapshot.sourceVersion, 7, null, OrderState.PENDING, "old"))
            val details = rig.engine.syncDetails()
            val facts = FlowProjection.facts(rig.store, rig.control, setOf(7L), 2L, null, details = details)
            assertTrue(details.isEmpty())
            assertEquals(details.count { it.failure != null }.toLong(), facts.failed)
            assertEquals(details.size.toLong(), facts.unfinished)
            assertFalse(backupUiStateOf(facts) is com.hawkeyexb.ppass.ui.BackupUiState.Trouble)
        } finally { rig.close() }
    }

    @Test fun unchangedOrdersReuseMetadataUntilMediaInvalidation() = runTest {
        val rig = Rig(this)
        try {
            val index = SyncRowIndex()
            val photo = rig.photo(1, 1)
            rig.order(photo, OrderState.FAILED)
            var reads = 0
            fun rows() = index.project(rig.store.currentInStates(setOf(OrderState.FAILED)), "e1", com.hawkeyexb.ppass.backup.BackupScope(setOf(7L), null)) {
                reads++
                rig.media.lookup(it)
            }
            repeat(10) { assertEquals(1, rows().size) }
            assertEquals(1, reads)
            rig.order(rig.photo(2, 2), OrderState.FAILED)
            assertEquals(2, rows().size)
            assertEquals(2, reads)
            rig.media.put(photo.copy(modified = 999))
            index.invalidate()
            repeat(10) { assertEquals(listOf(2L), rows().map { it.key.mediaId }) }
            assertEquals(4, reads)
        } finally { rig.close() }
    }

    @Test fun fullProgressIsNotAReceiptAndFailureIsSanitized() = runTest {
        val rig = Rig(this)
        try {
            rig.photo(1, 1)
            rig.delivery.progress = { request, publish ->
                publish(request.details.sizeBytes)
                assertNull(rig.store.get(request.orderId)!!.confirmedAt)
            }
            repeat(2) { rig.delivery.script.add { DeliveryOutcome.ItemFailure("private text") } }
            rig.trigger()
            val failed = rig.store.currentForMedia(1)!!
            assertEquals("IMG_1.jpg", failed.fileName)
            assertEquals(OrderError.UNKNOWN, failed.lastError)
            assertNull(failed.confirmedAt)
            assertTrue(rig.engine.retryOne(failed.retryKey()).await())
            rig.settle()
            val complete = rig.store.get(failed.id)!!
            assertEquals(OrderState.CONFIRMED, complete.state)
            assertNotNull(complete.confirmedAt)
            assertNull(complete.lastError)
            assertNull(rig.engine.status.value.current)
        } finally { rig.close() }
    }

    @Test fun retryDoesNotWakeOtherFailedOrders() = runTest {
        val rig = Rig(this)
        try {
            val a = rig.order(rig.photo(1, 1), OrderState.FAILED)
            val b = rig.order(rig.photo(2, 2), OrderState.FAILED)
            assertTrue(rig.engine.retryOne(a.retryKey()).await())
            rig.settle()
            assertEquals(listOf(1L), rig.delivery.deliveredMediaIds)
            assertEquals(b, rig.store.get(b.id))
        } finally { rig.close() }
    }

    @Test fun sameNameOnlySelectedCurrentVersionCanRetry() = runTest {
        val rig = Rig(this)
        try {
            fun add(id: Long, pair: String = "e1", state: OrderState = OrderState.FAILED): Order {
                val photo = rig.photo(id, id)
                return rig.store.insert(NewOrder(id, photo.snapshot.sourceVersion, 7, null, state, pair, fileName = "same.jpg"))
            }
            val old = add(1)
            val selected = add(1)
            val other = add(2)
            val foreign = add(3, "other")
            val confirmed = add(4, state = OrderState.CONFIRMED)
            val changed = add(5)
            rig.media.put(rig.media.photos.single { it.mediaId == 5L }.copy(modified = 999))
            val pending = add(6, state = OrderState.PENDING)
            val rows = rig.engine.syncDetails()
            assertEquals(listOf(selected.id, other.id, pending.id), rows.map { it.key.id })
            assertEquals(listOf(11L, 12L, 16L), rows.map { it.size })
            rig.control.setPaused(true)
            for (row in listOf(old, foreign, confirmed, changed, pending)) assertFalse(rig.engine.retryOne(row.retryKey()).await())
            assertTrue(rig.engine.retryOne(selected.retryKey()).await())
            assertFalse(rig.engine.retryOne(selected.retryKey()).await())
            assertEquals(OrderState.PENDING, rig.store.get(selected.id)!!.state)
            assertEquals(other, rig.store.get(other.id))
            rig.pid = PairingId("new")
            assertFalse(rig.engine.retryOne(other.retryKey()).await())
        } finally { rig.close() }
    }
}
