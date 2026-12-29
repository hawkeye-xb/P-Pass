package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.backup.order.*
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

class SyncOrderTest {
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
