// 离线元数据索引（#2175 / #1732 / #1583）：
// 独立 SQLite 持久化在 Application Support/PPass/offline-index.db，不计入三桶缓存。
// 只存内容 hash、拍摄时间、宽高、duration_ms、thumbhash、来源设备与相册快照（album / rev），绝不存电脑路径。
import Foundation

/// 离线持久化的单条照片/视频元数据。
public struct OfflineAssetRecord: Equatable, Sendable {
    public let hash: String
    public let takenAt: Int64
    public let mediaType: String
    public let width: Int
    public let height: Int
    public let bytes: Int64
    public let durationMs: Int64?
    public let thumbhash: String?
    public let srcDevice: String?

    public init(hash: String, takenAt: Int64, mediaType: String, width: Int, height: Int,
                bytes: Int64, durationMs: Int64? = nil, thumbhash: String? = nil, srcDevice: String? = nil) {
        self.hash = hash
        self.takenAt = takenAt
        self.mediaType = mediaType
        self.width = width
        self.height = height
        self.bytes = bytes
        self.durationMs = durationMs
        self.thumbhash = thumbhash
        self.srcDevice = srcDevice
    }
}

/// 离线持久化的相册快照记录（与服务端 `album.list` 同步）。
public struct OfflineAlbumSnapshot: Equatable, Sendable {
    public let albumId: String
    public let kind: String
    public let ownerDevice: String?
    public let sourceKey: String?
    public let name: String
    public let rev: Int64
    public let coverHash: String?
    public let itemCount: Int
    public let createdAt: Int64
    public let updatedAt: Int64

    public init(albumId: String, kind: String = "shared", ownerDevice: String? = nil, sourceKey: String? = nil,
                name: String, rev: Int64, coverHash: String? = nil, itemCount: Int = 0,
                createdAt: Int64 = 0, updatedAt: Int64 = 0) {
        self.albumId = albumId
        self.kind = kind
        self.ownerDevice = ownerDevice
        self.sourceKey = sourceKey
        self.name = name
        self.rev = rev
        self.coverHash = coverHash
        self.itemCount = itemCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// 离线元数据 SQLite 索引（单连接 + NSLock，线程安全）。
public final class OfflineMetadataIndex: @unchecked Sendable {
    public static let fileName = "offline-index.db"

    public let path: String
    private let lock = NSLock()
    private var db: SQLiteDatabase
    private let logger: CoreLogger

    public init(directory: URL, logger: CoreLogger = NoopLogger()) throws {
        self.logger = logger
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.path = directory.appendingPathComponent(Self.fileName).path
        self.db = try Self.openAndMigrate(path: path, logger: logger)
    }

    private static func openAndMigrate(path: String, logger: CoreLogger) throws -> SQLiteDatabase {
        do {
            let db = try SQLiteDatabase(path: path)
            try migrate(db)
            return db
        } catch let err as SQLiteError where err.isCorruption {
            logger.log("offline-index: db corrupted, recreating: \(err)")
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: path + suffix)
            }
            let db = try SQLiteDatabase(path: path)
            try migrate(db)
            return db
        }
    }

    private static func migrate(_ db: SQLiteDatabase) throws {
        try db.exec("""
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            CREATE TABLE IF NOT EXISTS offline_assets (
                hash TEXT PRIMARY KEY,
                taken_at INTEGER NOT NULL,
                media_type TEXT NOT NULL,
                width INTEGER NOT NULL DEFAULT 0,
                height INTEGER NOT NULL DEFAULT 0,
                bytes INTEGER NOT NULL DEFAULT 0,
                duration_ms INTEGER,
                thumbhash TEXT,
                src_device TEXT
            );
            CREATE INDEX IF NOT EXISTS idx_offline_assets_taken
                ON offline_assets (taken_at DESC, hash DESC);
            CREATE TABLE IF NOT EXISTS offline_albums (
                album_id TEXT PRIMARY KEY,
                kind TEXT NOT NULL DEFAULT 'shared',
                owner_device TEXT,
                source_key TEXT,
                name TEXT NOT NULL,
                rev INTEGER NOT NULL DEFAULT 0,
                cover_hash TEXT,
                item_count INTEGER NOT NULL DEFAULT 0,
                created_at INTEGER NOT NULL DEFAULT 0,
                updated_at INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS offline_meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """)
        try ensureAlbumColumns(db)
    }

    private static func ensureAlbumColumns(_ db: SQLiteDatabase) throws {
        var cols: Set<String> = []
        try db.query("PRAGMA table_info(offline_albums)") { row in
            cols.insert(row.text(1))
        }
        if !cols.contains("kind") {
            try db.exec("ALTER TABLE offline_albums ADD COLUMN kind TEXT NOT NULL DEFAULT 'shared';")
        }
        if !cols.contains("owner_device") {
            try db.exec("ALTER TABLE offline_albums ADD COLUMN owner_device TEXT;")
        }
        if !cols.contains("source_key") {
            try db.exec("ALTER TABLE offline_albums ADD COLUMN source_key TEXT;")
        }
        if !cols.contains("created_at") {
            try db.exec("ALTER TABLE offline_albums ADD COLUMN created_at INTEGER NOT NULL DEFAULT 0;")
        }
    }

    /// 批量写入或更新资产元数据（单事务）。
    public func upsertAssets(_ assets: [OfflineAssetRecord]) throws {
        guard !assets.isEmpty else { return }
        try lock.withLock {
            try db.exec("BEGIN IMMEDIATE")
            do {
                let sql = """
                    INSERT INTO offline_assets (hash, taken_at, media_type, width, height, bytes, duration_ms, thumbhash, src_device)
                    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                    ON CONFLICT(hash) DO UPDATE SET
                        taken_at = excluded.taken_at,
                        media_type = excluded.media_type,
                        width = excluded.width,
                        height = excluded.height,
                        bytes = excluded.bytes,
                        duration_ms = COALESCE(excluded.duration_ms, offline_assets.duration_ms),
                        thumbhash = COALESCE(excluded.thumbhash, offline_assets.thumbhash),
                        src_device = COALESCE(excluded.src_device, offline_assets.src_device)
                    """
                for a in assets {
                    try db.run(sql, [
                        .text(a.hash),
                        .int(a.takenAt),
                        .text(a.mediaType),
                        .int(Int64(a.width)),
                        .int(Int64(a.height)),
                        .int(a.bytes),
                        a.durationMs.map(SQLiteValue.int) ?? .null,
                        .optText(a.thumbhash),
                        .optText(a.srcDevice),
                    ])
                }
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }
    }

    /// 按拍摄时间倒序分页读取离线索引。
    public func listAssets(limit: Int = 500, offset: Int = 0) throws -> [OfflineAssetRecord] {
        try lock.withLock {
            var out: [OfflineAssetRecord] = []
            try db.query("""
                SELECT hash, taken_at, media_type, width, height, bytes, duration_ms, thumbhash, src_device
                FROM offline_assets
                ORDER BY taken_at DESC, hash DESC
                LIMIT ?1 OFFSET ?2
                """, [.int(Int64(limit)), .int(Int64(offset))]) { row in
                out.append(OfflineAssetRecord(
                    hash: row.text(0),
                    takenAt: row.int(1),
                    mediaType: row.text(2),
                    width: Int(row.int(3)),
                    height: Int(row.int(4)),
                    bytes: row.int(5),
                    durationMs: row.isNull(6) ? nil : row.int(6),
                    thumbhash: row.optText(7),
                    srcDevice: row.optText(8)
                ))
            }
            return out
        }
    }

    public func assetCount() throws -> Int {
        try lock.withLock {
            var count = 0
            try db.query("SELECT COUNT(*) FROM offline_assets") { row in
                count = Int(row.int(0))
            }
            return count
        }
    }

    /// 返回本地离线索引中每个已记录内容摘要对应的字节大小（供清理体积估算，无记录则返回空）。
    public func allBytesByHash() throws -> [String: Int64] {
        try lock.withLock {
            var map: [String: Int64] = [:]
            try db.query("SELECT hash, bytes FROM offline_assets WHERE bytes > 0") { row in
                let hash = row.text(0)
                let bytes = row.int(1)
                if !hash.isEmpty, bytes > 0 {
                    map[hash] = bytes
                }
            }
            return map
        }
    }

    /// 整体替换相册快照（支持 `album` / `rev` 离线读）。
    public func replaceAlbums(_ albums: [OfflineAlbumSnapshot], rev: Int64? = nil) throws {
        try lock.withLock {
            try db.exec("BEGIN IMMEDIATE")
            do {
                try db.run("DELETE FROM offline_albums")
                let sql = """
                    INSERT INTO offline_albums (album_id, kind, owner_device, source_key, name, rev, cover_hash, item_count, created_at, updated_at)
                    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
                    """
                for a in albums {
                    try db.run(sql, [
                        .text(a.albumId),
                        .text(a.kind),
                        .optText(a.ownerDevice),
                        .optText(a.sourceKey),
                        .text(a.name),
                        .int(a.rev),
                        .optText(a.coverHash),
                        .int(Int64(a.itemCount)),
                        .int(a.createdAt),
                        .int(a.updatedAt),
                    ])
                }
                if let rev {
                    try db.run("INSERT OR REPLACE INTO offline_meta (key, value) VALUES ('albums_rev', ?1)", [.text(String(rev))])
                }
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }
    }

    public func listAlbums() throws -> [OfflineAlbumSnapshot] {
        try lock.withLock {
            var out: [OfflineAlbumSnapshot] = []
            try db.query("""
                SELECT album_id, kind, owner_device, source_key, name, rev, cover_hash, item_count, created_at, updated_at
                FROM offline_albums
                ORDER BY updated_at DESC, name ASC
                """) { row in
                out.append(OfflineAlbumSnapshot(
                    albumId: row.text(0),
                    kind: row.text(1),
                    ownerDevice: row.optText(2),
                    sourceKey: row.optText(3),
                    name: row.text(4),
                    rev: row.int(5),
                    coverHash: row.optText(6),
                    itemCount: Int(row.int(7)),
                    createdAt: row.int(8),
                    updatedAt: row.int(9)
                ))
            }
            return out
        }
    }

    public func albumsRev() throws -> Int64? {
        try lock.withLock {
            var out: Int64?
            try db.query("SELECT value FROM offline_meta WHERE key = 'albums_rev'") { row in
                out = Int64(row.text(0))
            }
            return out
        }
    }

    /// 清空全部离线索引（换电脑配对或断开时使用）。
    public func clearAll() throws {
        try lock.withLock {
            try db.exec("BEGIN IMMEDIATE")
            do {
                try db.run("DELETE FROM offline_assets")
                try db.run("DELETE FROM offline_albums")
                try db.run("DELETE FROM offline_meta")
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }
    }
}
