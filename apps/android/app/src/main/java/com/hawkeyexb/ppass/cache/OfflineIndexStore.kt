package com.hawkeyexb.ppass.cache

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import com.hawkeyexb.ppass.proto.AlbumSummary
import com.hawkeyexb.ppass.proto.AssetMeta

/**
 * 离线相册快照（来自 `album.list`，只存内容 ID 与版本号，不存电脑路径）。
 */
internal data class OfflineAlbumSnapshot(
    val albumsRev: Long = 0L,
    val albums: List<AlbumSummary> = emptyList(),
)

/**
 * 离线元数据索引端口（独立于三桶缓存，不受「清理缓存」影响）。
 * 只保存内容 `hash` 与展示元数据，绝不保存电脑本地路径。
 */
internal interface OfflineIndexStore {
    fun loadAssets(daemonNodeId: String): List<AssetMeta>

    /** 完整刷新首页时间线时，覆盖该电脑的本地资产索引（同步移除已被电脑删除的资产）。 */
    fun replaceAssets(daemonNodeId: String, assets: List<AssetMeta>)

    /** 分页追加或增量补拉时，upsert 到本地资产索引。 */
    fun upsertAssets(daemonNodeId: String, assets: List<AssetMeta>)

    fun loadAlbums(daemonNodeId: String): OfflineAlbumSnapshot

    fun replaceAlbums(daemonNodeId: String, albumsRev: Long, albums: List<AlbumSummary>)

    /** 断开配对时清空该电脑的离线索引（进程持有 SQLite 句柄，通过表清理而非删文件）。 */
    fun clearForDaemon(daemonNodeId: String)

    fun clearAll()
}

/**
 * 内存版离线索引实现，供 JVM 单测直接验证离线启动、增量更新与清理缓存隔离。
 */
internal class InMemoryOfflineIndexStore : OfflineIndexStore {
    private val assetsByDaemon = LinkedHashMap<String, LinkedHashMap<String, AssetMeta>>()
    private val albumsByDaemon = LinkedHashMap<String, OfflineAlbumSnapshot>()

    @Synchronized
    override fun loadAssets(daemonNodeId: String): List<AssetMeta> =
        assetsByDaemon[daemonNodeId]
            ?.values
            ?.sortedWith(compareByDescending<AssetMeta> { it.takenAt }.thenBy { it.hash })
            ?: emptyList()

    @Synchronized
    override fun replaceAssets(daemonNodeId: String, assets: List<AssetMeta>) {
        val map = LinkedHashMap<String, AssetMeta>(assets.size)
        for (asset in assets) {
            if (asset.hash.isNotBlank()) map[asset.hash] = asset
        }
        assetsByDaemon[daemonNodeId] = map
    }

    @Synchronized
    override fun upsertAssets(daemonNodeId: String, assets: List<AssetMeta>) {
        val map = assetsByDaemon.getOrPut(daemonNodeId) { LinkedHashMap() }
        for (asset in assets) {
            if (asset.hash.isNotBlank()) map[asset.hash] = asset
        }
    }

    @Synchronized
    override fun loadAlbums(daemonNodeId: String): OfflineAlbumSnapshot =
        albumsByDaemon[daemonNodeId] ?: OfflineAlbumSnapshot()

    @Synchronized
    override fun replaceAlbums(daemonNodeId: String, albumsRev: Long, albums: List<AlbumSummary>) {
        albumsByDaemon[daemonNodeId] = OfflineAlbumSnapshot(albumsRev = albumsRev, albums = albums.toList())
    }

    @Synchronized
    override fun clearForDaemon(daemonNodeId: String) {
        assetsByDaemon.remove(daemonNodeId)
        albumsByDaemon.remove(daemonNodeId)
    }

    @Synchronized
    override fun clearAll() {
        assetsByDaemon.clear()
        albumsByDaemon.clear()
    }
}

/**
 * 生产 SQLite 离线元数据索引（数据库文件 `offline-index.db`，不计入三桶缓存配额）。
 */
internal class SqliteOfflineIndexStore private constructor(
    private val helper: Helper,
) : OfflineIndexStore {

    private class Helper(context: Context, name: String) : SQLiteOpenHelper(context, name, null, VERSION) {
        override fun onCreate(db: SQLiteDatabase) {
            db.execSQL(
                "CREATE TABLE offline_assets (" +
                    "daemon_node_id TEXT NOT NULL, " +
                    "hash TEXT NOT NULL, " +
                    "taken_at INTEGER NOT NULL, " +
                    "media_type TEXT NOT NULL, " +
                    "width INTEGER NOT NULL, " +
                    "height INTEGER NOT NULL, " +
                    "bytes INTEGER NOT NULL, " +
                    "src_device TEXT, " +
                    "duration_ms INTEGER, " +
                    "thumbhash TEXT, " +
                    "source_count INTEGER, " +
                    "pair_id TEXT, " +
                    "pair_role TEXT, " +
                    "PRIMARY KEY (daemon_node_id, hash))",
            )
            db.execSQL(
                "CREATE INDEX idx_offline_assets_order ON offline_assets(daemon_node_id, taken_at DESC, hash ASC)",
            )
            db.execSQL(
                "CREATE TABLE offline_albums (" +
                    "daemon_node_id TEXT NOT NULL, " +
                    "album_id TEXT NOT NULL, " +
                    "kind TEXT NOT NULL, " +
                    "owner_device TEXT, " +
                    "source_key TEXT, " +
                    "name TEXT NOT NULL, " +
                    "cover_hash TEXT, " +
                    "item_count INTEGER NOT NULL, " +
                    "rev INTEGER NOT NULL, " +
                    "created_at INTEGER NOT NULL, " +
                    "updated_at INTEGER NOT NULL, " +
                    "PRIMARY KEY (daemon_node_id, album_id))",
            )
            db.execSQL(
                "CREATE TABLE offline_album_meta (" +
                    "daemon_node_id TEXT PRIMARY KEY, " +
                    "albums_rev INTEGER NOT NULL)",
            )
        }

        override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) = Unit
    }

    private val db: SQLiteDatabase get() = helper.writableDatabase

    @Synchronized
    override fun loadAssets(daemonNodeId: String): List<AssetMeta> {
        val out = ArrayList<AssetMeta>()
        db.rawQuery(
            "SELECT hash, taken_at, media_type, width, height, bytes, src_device, " +
                "duration_ms, thumbhash, source_count, pair_id, pair_role " +
                "FROM offline_assets WHERE daemon_node_id = ? ORDER BY taken_at DESC, hash ASC",
            arrayOf(daemonNodeId),
        ).use { c ->
            while (c.moveToNext()) {
                out.add(
                    AssetMeta(
                        hash = c.getString(0),
                        takenAt = c.getLong(1),
                        mediaType = c.getString(2),
                        width = c.getInt(3),
                        height = c.getInt(4),
                        bytes = c.getLong(5),
                        srcDevice = if (c.isNull(6)) null else c.getString(6),
                        durationMs = if (c.isNull(7)) null else c.getLong(7),
                        thumbhash = if (c.isNull(8)) null else c.getString(8),
                        sourceCount = if (c.isNull(9)) null else c.getInt(9),
                        pairId = if (c.isNull(10)) null else c.getString(10),
                        pairRole = if (c.isNull(11)) null else c.getString(11),
                    ),
                )
            }
        }
        return out
    }

    @Synchronized
    override fun replaceAssets(daemonNodeId: String, assets: List<AssetMeta>) {
        db.beginTransaction()
        try {
            db.delete("offline_assets", "daemon_node_id = ?", arrayOf(daemonNodeId))
            for (asset in assets) {
                if (asset.hash.isBlank()) continue
                db.insertWithOnConflict(
                    "offline_assets",
                    null,
                    asset.toContentValues(daemonNodeId),
                    SQLiteDatabase.CONFLICT_REPLACE,
                )
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    @Synchronized
    override fun upsertAssets(daemonNodeId: String, assets: List<AssetMeta>) {
        if (assets.isEmpty()) return
        db.beginTransaction()
        try {
            for (asset in assets) {
                if (asset.hash.isBlank()) continue
                db.insertWithOnConflict(
                    "offline_assets",
                    null,
                    asset.toContentValues(daemonNodeId),
                    SQLiteDatabase.CONFLICT_REPLACE,
                )
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    @Synchronized
    override fun loadAlbums(daemonNodeId: String): OfflineAlbumSnapshot {
        val rev = db.rawQuery(
            "SELECT albums_rev FROM offline_album_meta WHERE daemon_node_id = ?",
            arrayOf(daemonNodeId),
        ).use { c ->
            if (c.moveToFirst()) c.getLong(0) else 0L
        }
        val albums = ArrayList<AlbumSummary>()
        db.rawQuery(
            "SELECT album_id, kind, owner_device, source_key, name, cover_hash, item_count, rev, created_at, updated_at " +
                "FROM offline_albums WHERE daemon_node_id = ? ORDER BY updated_at DESC, album_id ASC",
            arrayOf(daemonNodeId),
        ).use { c ->
            while (c.moveToNext()) {
                albums.add(
                    AlbumSummary(
                        albumId = c.getString(0),
                        kind = c.getString(1),
                        ownerDevice = if (c.isNull(2)) null else c.getString(2),
                        sourceKey = if (c.isNull(3)) null else c.getString(3),
                        name = c.getString(4),
                        coverHash = if (c.isNull(5)) null else c.getString(5),
                        itemCount = c.getLong(6),
                        rev = c.getLong(7),
                        createdAt = c.getLong(8),
                        updatedAt = c.getLong(9),
                    ),
                )
            }
        }
        return OfflineAlbumSnapshot(albumsRev = rev, albums = albums)
    }

    @Synchronized
    override fun replaceAlbums(daemonNodeId: String, albumsRev: Long, albums: List<AlbumSummary>) {
        db.beginTransaction()
        try {
            db.delete("offline_albums", "daemon_node_id = ?", arrayOf(daemonNodeId))
            for (album in albums) {
                if (album.albumId.isBlank()) continue
                db.insertWithOnConflict(
                    "offline_albums",
                    null,
                    ContentValues().apply {
                        put("daemon_node_id", daemonNodeId)
                        put("album_id", album.albumId)
                        put("kind", album.kind)
                        put("owner_device", album.ownerDevice)
                        put("source_key", album.sourceKey)
                        put("name", album.name)
                        put("cover_hash", album.coverHash)
                        put("item_count", album.itemCount)
                        put("rev", album.rev)
                        put("created_at", album.createdAt)
                        put("updated_at", album.updatedAt)
                    },
                    SQLiteDatabase.CONFLICT_REPLACE,
                )
            }
            db.insertWithOnConflict(
                "offline_album_meta",
                null,
                ContentValues().apply {
                    put("daemon_node_id", daemonNodeId)
                    put("albums_rev", albumsRev)
                },
                SQLiteDatabase.CONFLICT_REPLACE,
            )
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    @Synchronized
    override fun clearForDaemon(daemonNodeId: String) {
        db.beginTransaction()
        try {
            db.delete("offline_assets", "daemon_node_id = ?", arrayOf(daemonNodeId))
            db.delete("offline_albums", "daemon_node_id = ?", arrayOf(daemonNodeId))
            db.delete("offline_album_meta", "daemon_node_id = ?", arrayOf(daemonNodeId))
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    @Synchronized
    override fun clearAll() {
        db.beginTransaction()
        try {
            db.delete("offline_assets", null, null)
            db.delete("offline_albums", null, null)
            db.delete("offline_album_meta", null, null)
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    private fun AssetMeta.toContentValues(daemonNodeId: String): ContentValues = ContentValues().apply {
        put("daemon_node_id", daemonNodeId)
        put("hash", hash)
        put("taken_at", takenAt)
        put("media_type", mediaType)
        put("width", width)
        put("height", height)
        put("bytes", bytes)
        put("src_device", srcDevice)
        if (durationMs != null) put("duration_ms", durationMs) else putNull("duration_ms")
        put("thumbhash", thumbhash)
        if (sourceCount != null) put("source_count", sourceCount) else putNull("source_count")
        put("pair_id", pairId)
        put("pair_role", pairRole)
    }

    companion object {
        const val DB_NAME = "offline-index.db"
        private const val VERSION = 1

        @Volatile
        private var instance: SqliteOfflineIndexStore? = null

        fun get(context: Context): SqliteOfflineIndexStore {
            instance?.let { return it }
            return synchronized(this) {
                instance ?: SqliteOfflineIndexStore(Helper(context.applicationContext, DB_NAME)).also {
                    instance = it
                }
            }
        }
    }
}
