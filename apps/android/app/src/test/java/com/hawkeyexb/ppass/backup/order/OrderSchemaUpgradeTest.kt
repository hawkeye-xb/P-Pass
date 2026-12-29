package com.hawkeyexb.ppass.backup.order

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteException
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode

@RunWith(RobolectricTestRunner::class)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
@Config(sdk = [35], application = android.app.Application::class)
class OrderSchemaUpgradeTest {
    private val context = RuntimeEnvironment.getApplication()
    private val name = "order-upgrade.db"

    @After
    fun cleanup() {
        context.deleteDatabase(name)
    }

    @Test fun displayFieldsSurviveReopenAndOnlyReceiptConfirms() {
        fun <T> reopen(action: (SqliteOrderStore) -> T): T {
            val store = SqliteOrderStore.open(context, name) { 1234L }
            return try { action(store) } finally { store.close() }
        }
        val sending = OrderState.TRANSFERRING
        val failed = OrderState.FAILED
        val id = reopen { it.insert(NewOrder(1, "v", 7, "h", sending, "pid", fileName = "/private/movie.mp4")).id }
        reopen {
            assertEquals("movie.mp4", it.get(id)!!.fileName)
            assertEquals(null, it.get(id)!!.confirmedAt)
            assertTrue(it.transition(id, setOf(sending), failed, error = OrderError.READ))
        }
        reopen {
            assertEquals(OrderError.READ, it.get(id)!!.lastError)
            assertEquals(null, it.get(id)!!.confirmedAt)
            assertTrue(it.transition(id, setOf(failed), OrderState.PENDING))
        }
        reopen {
            assertEquals(null, it.get(id)!!.lastError)
            assertTrue(it.transition(id, setOf(OrderState.PENDING), sending))
            assertEquals(null, it.get(id)!!.confirmedAt)
            assertTrue(it.transition(id, setOf(sending), OrderState.CONFIRMED, receipt = true))
        }
        reopen { assertEquals(1234L, it.get(id)!!.confirmedAt) }
    }

    @Test fun fromV3() = verifyUpgrade(3)
    @Test fun fromV4() = verifyUpgrade(4)
    @Test fun fromV5() = verifyUpgrade(5)

    @Test fun fromV6() = verifyUpgrade(6)

    @Test fun duplicateSecondDisplayColumnRollsBackFirstAndVersion() {
        createHistoricalOrderDb(context, name, 6)
        raw().use { it.execSQL("ALTER TABLE orders ADD COLUMN last_error TEXT") }
        val before = snapshot()
        assertThrows(SQLiteException::class.java) { upgrade() }
        assertEquals(before, snapshot())
    }

    private fun verifyUpgrade(version: Int) {
        createHistoricalOrderDb(context, name, version)
        val store = SqliteOrderStore.open(context, name)
        try {
            for (id in 1L..2L) {
                val row = checkNotNull(store.get(id)) { "v$version 丢失订单 $id" }
                assertEquals(OrderState.CONFIRMED, row.state)
                assertEquals("h$id", row.contentHash)
                assertEquals("e$id", row.pairingId)
                assertEquals(version == 3 || id == 2L, row.locationRedacted)
                assertEquals(if (version == 6) 17L else 0L, row.dateAddedSec)
            }
            assertEquals(2L, store.currentForMedia(1)!!.id)
        } finally {
            store.close()
        }
        raw().use { db ->
            assertEquals(7, db.version)
            assertEquals(
                (1..2).map { id ->
                    val flag = if (version == 3) 1 else id - 1
                    listOf("$id", "1", "100:10", "7", "h$id", "CONFIRMED", "2", "e$id", "100", "200", "0", "$flag", if (version == 6) "17" else "0", null, null, null)
                },
                db.rows("SELECT * FROM orders ORDER BY id"),
            )
            assertEquals(listOf(listOf("3", "7", "300:30", "300", "0")), db.rows("SELECT * FROM skip_list"))
            assertEquals(listOf(listOf("external", "42", "8", "v")), db.rows("SELECT * FROM volume_state"))
            assertEquals(listOf(listOf("scan_cursor", "123")), db.rows("SELECT * FROM meta"))
            assertEquals(listOf(listOf("7", "evt", "kind", "round", "400", "{}")), db.rows("SELECT * FROM audit_outbox"))
            fun columns(index: String) = db.rows("PRAGMA index_info($index)").map { it[2] }
            assertEquals(listOf("media_id", "id"), columns("orders_media_id"))
            assertEquals(listOf("content_hash"), columns("orders_content_hash"))
            assertEquals(listOf("state", "id"), columns("orders_state"))
            db.execSQL("INSERT INTO skip_list(media_id,bucket_id,source_version,created_at_ms) VALUES(4,7,'v',1)")
            assertEquals(listOf(listOf("0")), db.rows("SELECT date_added_sec FROM skip_list WHERE media_id=4"))
            db.verifyNextOrder()
        }
    }

    private fun raw() = context.openOrCreateDatabase(name, Context.MODE_PRIVATE, null)

    private fun SQLiteDatabase.rows(sql: String) = rawQuery(sql, null).use { cursor ->
        buildList {
            while (cursor.moveToNext()) add(List(cursor.columnCount) { cursor.getString(it) })
        }
    }

    private fun SQLiteDatabase.verifyNextOrder() {
        execSQL(
            """INSERT INTO orders(media_id,source_version,bucket_id,state,pairing_id,created_at_ms,updated_at_ms)
                VALUES(4,'v',7,'PENDING','new',1,1)""",
        )
        assertEquals(listOf(listOf("100", "0", "0")), rows("SELECT id,location_redacted,date_added_sec FROM orders WHERE media_id=4"))
    }

    private fun upgrade() {
        val store = SqliteOrderStore.open(context, name)
        try {
            store.get(1)
        } finally {
            store.close()
        }
    }

    @Test
    fun emptyOrdersStillKeepSequence() {
        createHistoricalOrderDb(context, name, 4)
        raw().use { it.execSQL("DELETE FROM orders") }
        upgrade()
        raw().use { it.verifyNextOrder() }
    }

    private fun snapshot(skips: String = "skip_list") = raw().use { db ->
        listOf("PRAGMA user_version", "SELECT * FROM sqlite_master ORDER BY name")
            .plus(listOf("orders", skips, "volume_state", "audit_outbox", "meta", "sqlite_sequence").map {
                "SELECT * FROM $it ORDER BY rowid"
            }).associateWith { db.rows(it) }
    }

    @Test
    fun lastStepFailureRollsBackEntireUpgrade() {
        createHistoricalOrderDb(context, name, 3)
        // 暂时移走表，让最后一条 ALTER 失败；原表连同数据一起移回即可重试。
        raw().use { it.execSQL("ALTER TABLE skip_list RENAME TO held_skips") }
        val before = snapshot("held_skips")
        val error = assertThrows(SQLiteException::class.java) { upgrade() }
        assertTrue(error.message.orEmpty().contains("skip_list"))
        assertEquals(before, snapshot("held_skips"))
        raw().use { it.execSQL("ALTER TABLE held_skips RENAME TO skip_list") }
        upgrade()
        raw().use {
            assertEquals(7, it.version)
            assertEquals(listOf(listOf("h1"), listOf("h2")), it.rows("SELECT content_hash FROM orders ORDER BY id"))
        }
    }

    @Test
    fun missingStepDoesNotDestroyData() {
        createHistoricalOrderDb(context, name, 3)
        raw().use { it.version = 2 }
        val before = snapshot()
        assertThrows(SQLiteException::class.java) { upgrade() }
        assertEquals(before, snapshot())
    }
}
