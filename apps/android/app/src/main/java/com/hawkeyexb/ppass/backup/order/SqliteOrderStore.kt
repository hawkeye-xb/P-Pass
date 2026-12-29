// ARCH-12 (#416) / ARCH-13 (#417): order 存储的 android.database.sqlite 实现。不引入 Room 等任何新依赖。
//
// 这个文件刻意写得「一眼能审完」：每个方法一条或几条手写 SQL，写操作全部包在
// beginTransaction / setTransactionSuccessful / endTransaction 里。迁移由 Robolectric 原生 SQLite 覆盖，完整契约另在设备上运行。
package com.hawkeyexb.ppass.backup.order

import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.DatabaseUtils
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteException
import android.database.sqlite.SQLiteOpenHelper
import org.json.JSONObject

class SqliteOrderStore private constructor(
    private val helper: SQLiteOpenHelper,
    private val clock: () -> Long,
) : OrderStore {

    companion object {
        const val DEFAULT_DB_NAME = "backup-orders.db"

        /**
         * v2（#417）：加 QUEUED 状态、`source_missing` 列、审计 outbox 与 meta 表，`pairing_epoch` 改成 TEXT。
         * v3（#413 三层模型）：状态集合改成 PENDING / TRANSFERRING / CONFIRMED / FAILED / SKIPPED_BY_USER /
         * SKIPPED_SOURCE_MISSING；加跳过名单表（意图）与扫描游标；卷游标列改名 generation。
         * v4（#843）：orders 加 `location_redacted`。v3→v4 只加列、不删表——已确认的行是「哪些照片传过、
         * 传的是哪份字节」的唯一记录，删了会让全部照片重新导入；v3 的行一律记 1（那时 App 没有位置权限，读到的都是抹过的）。
         * v5（#1117 协议 v3）：`pairing_epoch` 改为 `pairing_id`，保留原值和订单编号。
         * v6（#1263）：orders 与 skip_list 加 `date_added_sec`（范围的时间条件）。**v5→v6 只加列、不删表**（同 v3→v4 的理由：
         * 已确认的行是「哪些照片传过」的唯一记录）；老行记 0，「从今天起」时不在范围里，「全部」时照常。
         */
        private const val SCHEMA_VERSION = 7
        private const val PAGE_SIZE = 256
        private const val AUDIT_ONCE_PREFIX = "audit_once:"

        /** App 的正式库。[name] 为 null 时是纯内存库（设备测试用，不碰 App 数据）。 */
        fun open(context: Context?, name: String? = DEFAULT_DB_NAME, clock: () -> Long = System::currentTimeMillis): SqliteOrderStore =
            SqliteOrderStore(Helper(context, name), clock)

        private val ALL_STATES = OrderState.entries.joinToString(",") { "'${it.name}'" }

        private val TABLES = listOf("orders", "volume_state", "audit_outbox", "meta", "skip_list")

        private val ORDER_INDEXES = listOf(
            // (media_id, id)：既是 media_id 索引，也让「每个 media_id 取 id 最大的一行」走索引。
            "CREATE INDEX orders_media_id ON orders (media_id, id)",
            "CREATE INDEX orders_content_hash ON orders (content_hash)",
            "CREATE INDEX orders_state ON orders (state, id)",
        )

        private val SCHEMA = listOf(
            """
            CREATE TABLE orders (
                id              INTEGER PRIMARY KEY AUTOINCREMENT,
                media_id        INTEGER NOT NULL,
                source_version  TEXT    NOT NULL,
                bucket_id       INTEGER NOT NULL,
                content_hash    TEXT,
                state           TEXT    NOT NULL CHECK (state IN ($ALL_STATES)),
                attempts        INTEGER NOT NULL DEFAULT 0,
                pairing_id   TEXT    NOT NULL,
                created_at_ms   INTEGER NOT NULL,
                updated_at_ms   INTEGER NOT NULL,
                source_missing  INTEGER NOT NULL DEFAULT 0,
                location_redacted INTEGER NOT NULL DEFAULT 0,
                date_added_sec  INTEGER NOT NULL DEFAULT 0,
                file_name TEXT,
                last_error TEXT,
                confirmed_at_ms INTEGER
            )
            """.trimIndent(),
            *ORDER_INDEXES.toTypedArray(),
            """
            CREATE TABLE volume_state (
                volume_name          TEXT    PRIMARY KEY,
                generation           INTEGER NOT NULL,
                generation_media_id  INTEGER NOT NULL,
                media_store_version  TEXT
            )
            """.trimIndent(),
            // 意图层：用户取消剩余时写、恢复时清。bucket_id 是跳过那一刻的相册（UI 按相册数「已跳过」）。
            """
            CREATE TABLE skip_list (
                media_id        INTEGER PRIMARY KEY,
                bucket_id       INTEGER NOT NULL,
                source_version  TEXT    NOT NULL,
                created_at_ms   INTEGER NOT NULL,
                date_added_sec  INTEGER NOT NULL DEFAULT 0
            )
            """.trimIndent(),
            """
            CREATE TABLE audit_outbox (
                seq            INTEGER PRIMARY KEY AUTOINCREMENT,
                event_id       TEXT    NOT NULL UNIQUE,
                kind           TEXT    NOT NULL,
                round_id       TEXT,
                occurred_at_ms INTEGER NOT NULL,
                payload        TEXT    NOT NULL
            )
            """.trimIndent(),
            "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
        )

        private const val COLUMNS =
            "id, media_id, source_version, bucket_id, content_hash, state, attempts, pairing_id, created_at_ms, updated_at_ms, source_missing, location_redacted, date_added_sec, file_name, last_error, confirmed_at_ms"

        /** 「o 是它那个 media_id 的当前行」。 */
        private const val IS_CURRENT = "o.id = (SELECT MAX(id) FROM orders WHERE media_id = o.media_id)"

        /** 每个 media_id 当前的那一行 = 该 media_id 下 id 最大的行。按 media_id 键集分页。 */
        private const val CURRENT_PAGE_SQL =
            "SELECT $COLUMNS FROM orders o WHERE o.media_id > ? AND $IS_CURRENT ORDER BY o.media_id ASC LIMIT $PAGE_SIZE"

        /** #1263：v5→v6 只加列（见 [SCHEMA_VERSION]）。 */
        internal val V5_TO_V6 = listOf(
            "ALTER TABLE orders ADD COLUMN date_added_sec INTEGER NOT NULL DEFAULT 0",
            "ALTER TABLE skip_list ADD COLUMN date_added_sec INTEGER NOT NULL DEFAULT 0",
        )

        /** 范围的过滤片段（`AND …`）：相册 + 时间。[col] 是表别名前缀（`o.` 或空）。 */
        internal fun scopeFilter(bucketIds: Set<Long>?, sinceSec: Long?, col: String): String =
            bucketIds?.let { " AND ${col}bucket_id IN (${it.joinToString(",")})" }.orEmpty() +
                sinceSec?.let { " AND ${col}date_added_sec >= $it" }.orEmpty()

        private const val OWNER_KEY = "owner"
        private const val SCAN_DIRTY_KEY = "scan_dirty"
        private const val SCAN_CURSOR_KEY = "scan_cursor"

        /** AUDIT-07（#499）：未闭合那一轮的 round_id（见 [OrderStore.openRoundId]）。 */
        private const val OPEN_ROUND_KEY = "open_round_id"
    }

    private class Helper(context: Context?, name: String?) : SQLiteOpenHelper(context, name, null, SCHEMA_VERSION) {
        override fun onCreate(db: SQLiteDatabase) {
            SCHEMA.forEach(db::execSQL)
        }

        override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
            // SQLiteOpenHelper 将整个回调和版本号更新放在同一事务；异常必须向外传播。
            for (version in oldVersion until newVersion) {
                when (version) {
                    3 -> db.execSQL("ALTER TABLE orders ADD COLUMN location_redacted INTEGER NOT NULL DEFAULT 1")
                    4 -> migrateV4ToV5(db)
                    5 -> V5_TO_V6.forEach(db::execSQL)
                    6 -> {
                        db.execSQL("ALTER TABLE orders ADD COLUMN file_name TEXT")
                        db.execSQL("ALTER TABLE orders ADD COLUMN last_error TEXT")
                        db.execSQL("ALTER TABLE orders ADD COLUMN confirmed_at_ms INTEGER")
                    }
                    else -> throw SQLiteException("Missing order database migration: $version → ${version + 1}")
                }
            }
        }

        // Android 8 的 SQLite 不支持 RENAME COLUMN。固定 v5 的列和状态，避免未来新列混入历史步骤。
        private fun migrateV4ToV5(db: SQLiteDatabase) {
            fun scalar(sql: String) = DatabaseUtils.longForQuery(db, sql, null)
            val sequence = scalar("SELECT COALESCE(MAX(seq), 0) FROM sqlite_sequence WHERE name='orders'")
            db.execSQL(
                """CREATE TABLE orders_v5 (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    media_id INTEGER NOT NULL,
                    source_version TEXT NOT NULL,
                    bucket_id INTEGER NOT NULL,
                    content_hash TEXT,
                    state TEXT NOT NULL CHECK (state IN ('PENDING','TRANSFERRING','CONFIRMED','FAILED',
                        'SKIPPED_BY_USER','SKIPPED_SOURCE_MISSING')),
                    attempts INTEGER NOT NULL DEFAULT 0,
                    pairing_id TEXT NOT NULL,
                    created_at_ms INTEGER NOT NULL,
                    updated_at_ms INTEGER NOT NULL,
                    source_missing INTEGER NOT NULL DEFAULT 0,
                    location_redacted INTEGER NOT NULL DEFAULT 0
                )""",
            )
            db.execSQL(
                """INSERT INTO orders_v5 (id, media_id, source_version, bucket_id, content_hash, state, attempts,
                       pairing_id, created_at_ms, updated_at_ms, source_missing, location_redacted)
                   SELECT id, media_id, source_version, bucket_id, content_hash, state, attempts,
                       pairing_epoch, created_at_ms, updated_at_ms, source_missing, location_redacted FROM orders""",
            )
            if (DatabaseUtils.queryNumEntries(db, "orders_v5") != DatabaseUtils.queryNumEntries(db, "orders")) {
                throw SQLiteException("Order row count changed during migration")
            }
            db.execSQL("DROP TABLE orders")
            db.execSQL("ALTER TABLE orders_v5 RENAME TO orders")
            ORDER_INDEXES.forEach(db::execSQL)

            // 已删除的编号也不能复用。空表可能没有序列行，且 sqlite_sequence.name 无唯一约束。
            val highWater = maxOf(sequence, scalar("SELECT COALESCE(MAX(id), 0) FROM orders"))
            db.execSQL("DELETE FROM sqlite_sequence WHERE name='orders'")
            db.execSQL("INSERT INTO sqlite_sequence(name, seq) VALUES ('orders', ?)", arrayOf(highWater))
        }

        override fun onDowngrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) = recreate(db)

        private fun recreate(db: SQLiteDatabase) {
            TABLES.forEach { db.execSQL("DROP TABLE IF EXISTS $it") }
            onCreate(db)
        }
    }

    private val db: SQLiteDatabase get() = helper.writableDatabase

    fun close() = helper.close()

    private inline fun <T> inTransaction(block: SQLiteDatabase.() -> T): T {
        val d = db
        d.beginTransaction()
        try {
            val result = d.block()
            d.setTransactionSuccessful()
            return result
        } finally {
            d.endTransaction()
        }
    }

    private fun Cursor.toOrder(): Order = Order(
        id = getLong(0),
        mediaId = getLong(1),
        sourceVersion = getString(2),
        bucketId = getLong(3),
        contentHash = if (isNull(4)) null else getString(4),
        state = OrderState.valueOf(getString(5)),
        attempts = getInt(6),
        pairingId = getString(7),
        createdAtMs = getLong(8),
        updatedAtMs = getLong(9),
        sourceMissing = getInt(10) != 0,
        locationRedacted = getInt(11) != 0,
        locationVerdict = LocationVerdict.ofCode(getInt(11)),
        dateAddedSec = getLong(12),
        fileName = getString(13),
        lastError = getString(14)?.let { code -> OrderError.entries.find { it.name == code } ?: OrderError.UNKNOWN },
        confirmedAt = if (isNull(15)) null else getLong(15),
    )

    private fun queryOrders(sql: String, vararg args: String): List<Order> =
        db.rawQuery(sql, args).use { c ->
            val out = ArrayList<Order>(c.count)
            while (c.moveToNext()) out += c.toOrder()
            out
        }

    private fun SQLiteDatabase.insertRow(order: NewOrder, now: Long): Long {
        val values = ContentValues().apply {
            put("media_id", order.mediaId)
            put("source_version", order.sourceVersion)
            put("bucket_id", order.bucketId)
            put("content_hash", order.contentHash)
            put("state", order.state.name)
            put("attempts", 0)
            put("pairing_id", order.pairingId)
            put("created_at_ms", now)
            put("updated_at_ms", now)
            put("source_missing", 0)
            put("location_redacted", if (order.locationRedacted) 1 else 0)
            put("date_added_sec", order.dateAddedSec)
            put("file_name", order.fileName.displayNameOnly())
            if (order.receipt && order.state == OrderState.CONFIRMED) put("confirmed_at_ms", now)
        }
        // insertOrThrow：失败抛异常，事务随之回滚（insert() 会吞掉错误返回 -1）。
        return insertOrThrow("orders", null, values)
    }

    private fun SQLiteDatabase.writeAdvance(advance: GenerationAdvance?) {
        advance ?: return
        // 不用 UPSERT（ON CONFLICT … DO UPDATE 要 SQLite 3.24，API 26 带的是 3.18）。
        val exists = rawQuery("SELECT 1 FROM volume_state WHERE volume_name = ?", arrayOf(advance.volumeName)).use { it.moveToFirst() }
        if (!exists) {
            execSQL(
                "INSERT INTO volume_state (volume_name, generation, generation_media_id, media_store_version) VALUES (?, ?, ?, NULL)",
                arrayOf<Any>(advance.volumeName, advance.generation, advance.mediaId),
            )
            return
        }
        // 字典序取大：只在 (generation, media_id) 更靠后时才写。
        compileStatement(
            "UPDATE volume_state SET generation = ?, generation_media_id = ? WHERE volume_name = ? " +
                "AND (generation < ? OR (generation = ? AND generation_media_id < ?))",
        ).use { st ->
            st.bindLong(1, advance.generation)
            st.bindLong(2, advance.mediaId)
            st.bindString(3, advance.volumeName)
            st.bindLong(4, advance.generation)
            st.bindLong(5, advance.generation)
            st.bindLong(6, advance.mediaId)
            st.executeUpdateDelete()
        }
    }

    private fun SQLiteDatabase.metaGet(key: String): String? =
        rawQuery("SELECT value FROM meta WHERE key = ?", arrayOf(key)).use { c -> if (c.moveToFirst()) c.getString(0) else null }

    private fun SQLiteDatabase.metaPut(key: String, value: String) =
        execSQL("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", arrayOf(key, value))

    private fun SQLiteDatabase.metaDelete(key: String) =
        execSQL("DELETE FROM meta WHERE key = ?", arrayOf(key))

    private fun SQLiteDatabase.readScan(): ScanState =
        ScanState(dirty = metaGet(SCAN_DIRTY_KEY) == "1", cursor = metaGet(SCAN_CURSOR_KEY)?.toLongOrNull() ?: 0L)

    private fun SQLiteDatabase.writeScan(scan: ScanState) {
        metaPut(SCAN_DIRTY_KEY, if (scan.dirty) "1" else "0")
        metaPut(SCAN_CURSOR_KEY, scan.cursor.toString())
    }

    private fun SQLiteDatabase.writeScanTo(cursor: Long?) {
        cursor ?: return
        val scan = readScan()
        if (cursor > scan.cursor) writeScan(scan.copy(cursor = cursor))
    }

    private fun SQLiteDatabase.writeAudit(audit: AuditRecord?) {
        audit ?: return
        val values = ContentValues().apply {
            put("event_id", audit.eventId)
            put("kind", audit.kind)
            put("round_id", audit.roundId)
            put("occurred_at_ms", audit.occurredAtMs)
            put("payload", JSONObject(audit.payload).toString())
        }
        insertOrThrow("audit_outbox", null, values)
    }

    override fun insert(order: NewOrder, advance: GenerationAdvance?, scanTo: Long?, audit: AuditRecord?): Order {
        val id = inTransaction {
            val id = insertRow(order, clock())
            writeAdvance(advance)
            writeScanTo(scanTo)
            writeAudit(audit)
            id
        }
        return checkNotNull(get(id)) { "inserted order $id not readable" }
    }

    override fun get(id: Long): Order? =
        queryOrders("SELECT $COLUMNS FROM orders WHERE id = ?", id.toString()).firstOrNull()

    override fun currentForMedia(mediaId: Long): Order? =
        queryOrders("SELECT $COLUMNS FROM orders WHERE media_id = ? ORDER BY id DESC LIMIT 1", mediaId.toString()).firstOrNull()

    override fun <R> readCurrentOrders(block: (Sequence<Order>) -> R): R {
        // 每页一次查询、查完即关游标，所以 Sequence 里不挂着打开的 Cursor；
        // block 里写库也安全：键集分页只往 media_id 更大的方向走，读过的不会再出现。
        val rows = sequence {
            var after = Long.MIN_VALUE
            while (true) {
                val page = queryOrders(CURRENT_PAGE_SQL, after.toString())
                yieldAll(page)
                if (page.size < PAGE_SIZE) break
                after = page.last().mediaId
            }
        }
        return block(rows)
    }

    override fun currentInStates(states: Set<OrderState>, afterId: Long, limit: Int): List<Order> {
        if (states.isEmpty()) return emptyList()
        val list = states.joinToString(",") { "'${it.name}'" }
        return queryOrders(
            "SELECT $COLUMNS FROM orders o WHERE o.state IN ($list) AND o.id > ? AND $IS_CURRENT ORDER BY o.id ASC LIMIT $limit",
            afterId.toString(),
        )
    }

    override fun confirmedWithHashAfter(afterId: Long, limit: Int): List<Order> =
        queryOrders(
            "SELECT $COLUMNS FROM orders o WHERE o.state = '${OrderState.CONFIRMED.name}' AND o.content_hash IS NOT NULL " +
                "AND o.id > ? AND $IS_CURRENT ORDER BY o.id ASC LIMIT $limit",
            afterId.toString(),
        )

    // location_redacted：0 = 原样字节；1 = 抹过、待替换；≥ 2 = 抹过、已有结论（[LocationVerdict]，不再是待办）。
    override fun locationRedactedAfter(afterId: Long, limit: Int): List<Order> =
        queryOrders(
            "SELECT $COLUMNS FROM orders o WHERE o.state = '${OrderState.CONFIRMED.name}' AND o.content_hash IS NOT NULL " +
                "AND o.location_redacted = 1 AND o.source_missing = 0 AND o.id > ? AND $IS_CURRENT ORDER BY o.id ASC LIMIT $limit",
            afterId.toString(),
        )

    override fun resolveLocationRedaction(id: Long, verdict: LocationVerdict) {
        inTransaction {
            execSQL("UPDATE orders SET location_redacted = ? WHERE id = ?", arrayOf(verdict.code, id))
        }
    }

    override fun transition(
        id: Long,
        expected: Set<OrderState>,
        to: OrderState,
        countAttempt: Boolean,
        contentHash: String?,
        advance: GenerationAdvance?,
        scanTo: Long?,
        audit: AuditRecord?,
        error: OrderError?,
        receipt: Boolean,
    ): Boolean {
        if (expected.isEmpty()) return false
        require(contentHash == null || contentHash.isNotBlank()) { "contentHash must be null or non-blank" }
        val placeholders = expected.joinToString(",") { "?" }
        val attemptsSql = if (countAttempt) ", attempts = attempts + 1" else ""
        val hashSql = if (contentHash != null) ", content_hash = IFNULL(content_hash, ?)" else ""
        val sql = "UPDATE orders SET state = ?, updated_at_ms = ?, last_error = ?, confirmed_at_ms = ?$attemptsSql$hashSql WHERE id = ? AND state IN ($placeholders)"
        return inTransaction {
            val changed = compileStatement(sql).use { st ->
                var i = 1
                st.bindString(i++, to.name)
                val now = clock()
                st.bindLong(i++, now)
                if (to == OrderState.FAILED && error != null) st.bindString(i++, error.name) else st.bindNull(i++)
                if (receipt && to == OrderState.CONFIRMED) st.bindLong(i++, now) else st.bindNull(i++)
                if (contentHash != null) st.bindString(i++, contentHash)
                st.bindLong(i++, id)
                expected.forEach { s -> st.bindString(i++, s.name) }
                st.executeUpdateDelete() == 1
            }
            if (changed) {
                writeAdvance(advance)
                writeScanTo(scanTo)
                writeAudit(audit)
            }
            changed
        }
    }

    override fun setSourceMissing(id: Long, missing: Boolean, audit: AuditRecord?): Boolean = inTransaction {
        // 不写 updated_at_ms（见接口 KDoc）；只有 CONFIRMED、且值真的变了才算改。
        val changed = compileStatement(
            "UPDATE orders SET source_missing = ? WHERE id = ? AND state = '${OrderState.CONFIRMED.name}' AND source_missing != ?",
        ).use { st ->
            val flag = if (missing) 1L else 0L
            st.bindLong(1, flag)
            st.bindLong(2, id)
            st.bindLong(3, flag)
            st.executeUpdateDelete() == 1
        }
        if (changed) writeAudit(audit)
        changed
    }

    override fun isSkipped(mediaId: Long): Boolean =
        db.rawQuery("SELECT 1 FROM skip_list WHERE media_id = ?", arrayOf(mediaId.toString())).use { it.moveToFirst() }

    override fun <R> readSkipList(block: (Sequence<Long>) -> R): R {
        // 与 readCurrentOrders 同样按页读、查完即关。
        val ids = sequence {
            var after = Long.MIN_VALUE
            while (true) {
                val page = db.rawQuery(
                    "SELECT media_id FROM skip_list WHERE media_id > ? ORDER BY media_id ASC LIMIT $PAGE_SIZE",
                    arrayOf(after.toString()),
                ).use { c ->
                    val out = ArrayList<Long>(c.count)
                    while (c.moveToNext()) out += c.getLong(0)
                    out
                }
                yieldAll(page)
                if (page.size < PAGE_SIZE) break
                after = page.last()
            }
        }
        return block(ids)
    }

    override fun countSkipped(bucketIds: Set<Long>?, sinceSec: Long?, scopeTimeOf: ScopeTimeOf?): Long {
        if (bucketIds != null && bucketIds.isEmpty()) return 0L
        if (scopeTimeOf != null && sinceSec != null) {
            val filter = scopeFilter(bucketIds, null, col = "")
            return db.rawQuery("SELECT media_id, date_added_sec FROM skip_list WHERE 1 = 1$filter", null).use { c ->
                var count = 0L
                while (c.moveToNext()) if (scopeTimeOf(c.getLong(0), c.getLong(1)) >= sinceSec) count++
                count
            }
        }
        val filter = scopeFilter(bucketIds, sinceSec, col = "")
        return db.rawQuery("SELECT COUNT(*) FROM skip_list WHERE 1 = 1$filter", null).use { c -> if (c.moveToFirst()) c.getLong(0) else 0L }
    }

    override fun cancelRemaining(targets: List<SkipTarget>, audit: AuditRecord?): SkipResult = inTransaction {
        val now = clock()
        var written = 0
        var ordersSkipped = 0
        var untouched = 0
        // 逐条执行预编译语句，不拼 IN (…)：API 26 的 SQLite 绑定变量上限是 999。
        compileStatement(
            "INSERT OR IGNORE INTO skip_list (media_id, bucket_id, source_version, created_at_ms, date_added_sec) VALUES (?, ?, ?, ?, ?)",
        ).use { addSkip ->
            compileStatement(
                "UPDATE orders SET state = '${OrderState.SKIPPED_BY_USER.name}', updated_at_ms = ? WHERE id = ?",
            ).use { skipOrder ->
                for (target in targets) {
                    require(target.mediaId > 0) { "mediaId must be positive, got ${target.mediaId}" }
                    val current = rawQuery(
                        "SELECT id, state, source_version FROM orders WHERE media_id = ? ORDER BY id DESC LIMIT 1",
                        arrayOf(target.mediaId.toString()),
                    ).use { c -> if (c.moveToFirst()) Triple(c.getLong(0), OrderState.valueOf(c.getString(1)), c.getString(2)) else null }
                    if (current != null && current.second.isSettled && current.third == target.sourceVersion) {
                        untouched++
                        continue
                    }
                    addSkip.bindLong(1, target.mediaId)
                    addSkip.bindLong(2, target.bucketId)
                    addSkip.bindString(3, target.sourceVersion)
                    addSkip.bindLong(4, now)
                    addSkip.bindLong(5, target.dateAddedSec)
                    if (addSkip.executeInsert() != -1L) written++
                    if (current != null && current.second.isOpen) {
                        skipOrder.bindLong(1, now)
                        skipOrder.bindLong(2, current.first)
                        skipOrder.executeUpdateDelete()
                        ordersSkipped++
                    }
                }
            }
        }
        writeAudit(audit)
        SkipResult(written, ordersSkipped, untouched)
    }

    override fun restoreSkipped(audit: AuditRecord?): Int = inTransaction {
        // whereClause 传 "1"：传 null 时 SQLiteDatabase.delete 按文档返回 0，拿不到真实张数。
        val removed = delete("skip_list", "1", null)
        writeScan(ScanState(dirty = true, cursor = 0L))
        writeAudit(audit)
        removed
    }

    override fun volumeState(volumeName: String): VolumeState? =
        db.rawQuery(
            "SELECT volume_name, generation, generation_media_id, media_store_version FROM volume_state WHERE volume_name = ?",
            arrayOf(volumeName),
        ).use { c ->
            if (c.moveToFirst()) VolumeState(c.getString(0), c.getLong(1), c.getLong(2), if (c.isNull(3)) null else c.getString(3)) else null
        }

    override fun saveVolumeState(state: VolumeState) {
        inTransaction {
            val values = ContentValues().apply {
                put("volume_name", state.volumeName)
                put("generation", state.generation)
                put("generation_media_id", state.generationMediaId)
                put("media_store_version", state.mediaStoreVersion)
            }
            replaceOrThrow("volume_state", null, values)
        }
    }

    override fun advanceGeneration(advance: GenerationAdvance) {
        inTransaction { writeAdvance(advance) }
    }

    override fun scanState(): ScanState = db.readScan()

    override fun markScanDirty() {
        inTransaction { writeScan(ScanState(dirty = true, cursor = 0L)) }
    }

    override fun advanceScan(cursor: Long) {
        inTransaction { writeScanTo(cursor) }
    }

    override fun finishScan() {
        inTransaction { writeScan(ScanState(dirty = false, cursor = 0L)) }
    }

    override fun retryFailed(audit: AuditRecord?): Int = inTransaction {
        val changed = compileStatement(
            "UPDATE orders SET state = '${OrderState.PENDING.name}', last_error = NULL, updated_at_ms = ? " +
                "WHERE state = '${OrderState.FAILED.name}' AND id = (SELECT MAX(id) FROM orders o2 WHERE o2.media_id = orders.media_id)",
        ).use { st ->
            st.bindLong(1, clock())
            st.executeUpdateDelete()
        }
        writeAudit(audit)
        changed
    }

    override fun countCurrentByState(bucketIds: Set<Long>?, sinceSec: Long?, scopeTimeOf: ScopeTimeOf?): Map<OrderState, Long> {
        if (bucketIds != null && bucketIds.isEmpty()) return emptyMap()
        if (scopeTimeOf != null && sinceSec != null) {
            val out = readCurrentOrders { rows ->
                rows.filter { (bucketIds == null || it.bucketId in bucketIds) && scopeTimeOf(it.mediaId, it.dateAddedSec) >= sinceSec }
                    .filter { it.state != OrderState.SKIPPED_BY_USER }
                    .groupingBy { it.state }.eachCount().mapValues { it.value.toLong() }.toMutableMap()
            }
            val skipped = countSkipped(bucketIds, sinceSec, scopeTimeOf)
            if (skipped > 0) out[OrderState.SKIPPED_BY_USER] = skipped
            return out
        }
        val bucketFilter = scopeFilter(bucketIds, sinceSec, col = "o.")
        val out = db.rawQuery(
            "SELECT o.state, COUNT(*) FROM orders o WHERE $IS_CURRENT$bucketFilter AND o.state != '${OrderState.SKIPPED_BY_USER.name}' GROUP BY o.state",
            null,
        ).use { c ->
            val out = LinkedHashMap<OrderState, Long>()
            while (c.moveToNext()) out[OrderState.valueOf(c.getString(0))] = c.getLong(1)
            out
        }
        // 「已跳过」是意图：报跳过名单的张数（见接口 KDoc）。
        val skipped = countSkipped(bucketIds, sinceSec, scopeTimeOf)
        if (skipped > 0) out[OrderState.SKIPPED_BY_USER] = skipped
        return out
    }

    override fun countConfirmedPresent(bucketIds: Set<Long>?, sinceSec: Long?, scopeTimeOf: ScopeTimeOf?): Long {
        if (bucketIds != null && bucketIds.isEmpty()) return 0L
        if (scopeTimeOf != null && sinceSec != null) {
            return readCurrentOrders { rows ->
                rows.count {
                    it.state == OrderState.CONFIRMED && !it.sourceMissing &&
                        (bucketIds == null || it.bucketId in bucketIds) && scopeTimeOf(it.mediaId, it.dateAddedSec) >= sinceSec
                }.toLong()
            }
        }
        val bucketFilter = scopeFilter(bucketIds, sinceSec, col = "o.")
        return db.rawQuery(
            "SELECT COUNT(*) FROM orders o WHERE o.state = '${OrderState.CONFIRMED.name}' AND o.source_missing = 0 AND $IS_CURRENT$bucketFilter",
            null,
        ).use { c -> if (c.moveToFirst()) c.getLong(0) else 0L }
    }

    override fun lastConfirmedAtMs(): Long =
        db.rawQuery("SELECT MAX(o.updated_at_ms) FROM orders o WHERE o.state = '${OrderState.CONFIRMED.name}' AND $IS_CURRENT", null).use { c ->
            if (c.moveToFirst() && !c.isNull(0)) c.getLong(0) else 0L
        }

    override fun countSourceMissingSkipped(afterMs: Long, upToMs: Long): Long =
        db.rawQuery(
            "SELECT COUNT(*) FROM orders o WHERE o.state = '${OrderState.SKIPPED_SOURCE_MISSING.name}' " +
                "AND o.updated_at_ms > ? AND o.updated_at_ms <= ? AND $IS_CURRENT",
            arrayOf(afterMs.toString(), upToMs.toString()),
        ).use { c -> if (c.moveToFirst()) c.getLong(0) else 0L }

    override fun appendAudit(audit: AuditRecord) {
        inTransaction { writeAudit(audit) }
    }

    // 记过的 key 存在 meta 表（不升 schema：升版本 = 删表重建）。换桌面清库时不删——新 order id 抬到 idFloor 之上，撞不上旧 key。
    override fun appendAuditOnce(onceKey: String, audit: AuditRecord): Boolean = inTransaction {
        val key = AUDIT_ONCE_PREFIX + onceKey
        if (metaGet(key) != null) return@inTransaction false
        metaPut(key, audit.eventId)
        writeAudit(audit)
        true
    }

    override fun pendingAuditAfter(afterSeq: Long, limit: Int): List<SequencedAudit> =
        db.rawQuery(
            "SELECT seq, event_id, kind, round_id, occurred_at_ms, payload FROM audit_outbox WHERE seq > ? ORDER BY seq ASC LIMIT $limit",
            arrayOf(afterSeq.toString()),
        ).use { c ->
            val out = ArrayList<SequencedAudit>(c.count)
            while (c.moveToNext()) {
                val json = JSONObject(c.getString(5))
                val payload = json.keys().asSequence().associateWith { json.getString(it) }
                out += SequencedAudit(
                    c.getLong(0),
                    AuditRecord(c.getString(1), c.getString(2), if (c.isNull(3)) null else c.getString(3), c.getLong(4), payload),
                )
            }
            out
        }

    override fun acknowledgeAudit(eventIds: Set<String>) {
        if (eventIds.isEmpty()) return
        inTransaction {
            compileStatement("DELETE FROM audit_outbox WHERE event_id = ?").use { st ->
                for (id in eventIds) {
                    st.bindString(1, id)
                    st.executeUpdateDelete()
                }
            }
        }
    }

    override fun openRoundId(): String? = db.metaGet(OPEN_ROUND_KEY)

    override fun openRound(roundId: String) = inTransaction { metaPut(OPEN_ROUND_KEY, roundId) }

    override fun closeRound(audit: AuditRecord?) = inTransaction {
        writeAudit(audit)
        metaDelete(OPEN_ROUND_KEY)
    }

    override fun claimOwner(ownerKey: String, idFloor: Long): Boolean = inTransaction {
        val previous = metaGet(OWNER_KEY)
        if (previous == ownerKey) return@inTransaction false
        val cleared = previous != null
        if (cleared) {
            // 跳过名单保留：用户意图与哪台桌面无关（#413 裁定 9）。
            execSQL("DELETE FROM orders")
            execSQL("DELETE FROM volume_state")
            execSQL("DELETE FROM audit_outbox")
            // AUDIT-07（#499）：未闭合的那一轮属于旧桌面那套账，一起作废——不然下一次进程启动会拿它
            // 给新桌面补一条没有证据的终态。
            metaDelete(OPEN_ROUND_KEY)
            writeScan(ScanState(dirty = true, cursor = 0L))
        }
        // sqlite_sequence 由 AUTOINCREMENT 表自动建出；手写一行把起点抬上去。
        execSQL("DELETE FROM sqlite_sequence WHERE name = 'orders'")
        val maxId = rawQuery("SELECT IFNULL(MAX(id), 0) FROM orders", null).use { c -> c.moveToFirst(); c.getLong(0) }
        execSQL("INSERT INTO sqlite_sequence (name, seq) VALUES ('orders', ?)", arrayOf(maxOf(idFloor, maxId)))
        metaPut(OWNER_KEY, ownerKey)
        cleared
    }
}
