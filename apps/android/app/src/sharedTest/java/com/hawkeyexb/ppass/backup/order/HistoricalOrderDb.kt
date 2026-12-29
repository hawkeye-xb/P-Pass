package com.hawkeyexb.ppass.backup.order

import android.content.Context

// 冻结历史结构，不从当前建库语句倒推；v4 有两种 location_redacted 默认值（新装 0，升级 1）。
fun createHistoricalOrderDb(context: Context, name: String, version: Int) {
    context.deleteDatabase(name)
    context.openOrCreateDatabase(name, Context.MODE_PRIVATE, null).use { db ->
        val pairing = if (version < 5) "pairing_epoch" else "pairing_id"
        val location = if (version == 3) "" else ", location_redacted INTEGER NOT NULL DEFAULT 0"
        db.execSQL(
            """CREATE TABLE orders (
                id INTEGER PRIMARY KEY AUTOINCREMENT, media_id INTEGER NOT NULL, source_version TEXT NOT NULL,
                bucket_id INTEGER NOT NULL, content_hash TEXT, state TEXT NOT NULL CHECK (state IN
                ('PENDING','TRANSFERRING','CONFIRMED','FAILED','SKIPPED_BY_USER','SKIPPED_SOURCE_MISSING')),
                attempts INTEGER NOT NULL DEFAULT 0, $pairing TEXT NOT NULL, created_at_ms INTEGER NOT NULL,
                updated_at_ms INTEGER NOT NULL, source_missing INTEGER NOT NULL DEFAULT 0 $location)""",
        )
        db.execSQL("CREATE INDEX orders_media_id ON orders (media_id, id)")
        db.execSQL("CREATE INDEX orders_content_hash ON orders (content_hash)")
        db.execSQL("CREATE INDEX orders_state ON orders (state, id)")
        db.execSQL("CREATE TABLE skip_list (media_id INTEGER PRIMARY KEY, bucket_id INTEGER NOT NULL, source_version TEXT NOT NULL, created_at_ms INTEGER NOT NULL)")
        db.execSQL("CREATE TABLE volume_state (volume_name TEXT PRIMARY KEY, generation INTEGER NOT NULL, generation_media_id INTEGER NOT NULL, media_store_version TEXT)")
        db.execSQL("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        db.execSQL("CREATE TABLE audit_outbox (seq INTEGER PRIMARY KEY AUTOINCREMENT, event_id TEXT NOT NULL UNIQUE, kind TEXT NOT NULL, round_id TEXT, occurred_at_ms INTEGER NOT NULL, payload TEXT NOT NULL)")
        for (id in 1..2) {
            val flag = if (version == 3) "" else ", ${id - 1}"
            db.execSQL("INSERT INTO orders VALUES ($id,1,'100:10',7,'h$id','CONFIRMED',2,'e$id',100,200,0$flag)")
        }
        // 保留已经删除的最大 ID，验证迁移不能只按现存行续号。
        db.execSQL("UPDATE sqlite_sequence SET seq=99 WHERE name='orders'")
        db.execSQL("INSERT INTO audit_outbox VALUES (7,'evt','kind','round',400,'{}')")
        db.execSQL("INSERT INTO skip_list VALUES (3,7,'300:30',300)")
        db.execSQL("INSERT INTO volume_state VALUES ('external',42,8,'v')")
        db.execSQL("INSERT INTO meta VALUES ('scan_cursor','123')")
        if (version == 6) {
            db.execSQL("ALTER TABLE orders ADD COLUMN date_added_sec INTEGER NOT NULL DEFAULT 0")
            db.execSQL("ALTER TABLE skip_list ADD COLUMN date_added_sec INTEGER NOT NULL DEFAULT 0")
            db.execSQL("UPDATE orders SET date_added_sec=17")
        }
        db.version = version
    }
}
