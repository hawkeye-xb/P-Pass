-- 0.13 M1 终局底座迁移（#2149，方案 docs/decisions/2026-11-30-013-m1-foundation.md §1）。
-- 一次性落地 asset 扩展列、asset_source 多来源登记本、asset_pair 配对底座、
-- album / album_item 虚拟相册账本与 library_meta 单调计数。

ALTER TABLE asset ADD COLUMN duration_ms INTEGER;
ALTER TABLE asset ADD COLUMN thumbhash BLOB;
ALTER TABLE asset ADD COLUMN meta_state INTEGER NOT NULL DEFAULT 0;

CREATE INDEX idx_asset_meta_state ON asset(meta_state) WHERE meta_state = 0;

CREATE TABLE asset_source (
    hash         BLOB    NOT NULL REFERENCES asset(hash) ON DELETE CASCADE,
    rel_path     TEXT    NOT NULL,
    src_device   BLOB    NOT NULL,
    file_name    TEXT    NOT NULL,
    source_kind  TEXT    NOT NULL DEFAULT 'library',
    source_album TEXT,
    added_at     INTEGER NOT NULL,
    PRIMARY KEY (hash, src_device, rel_path)
);

CREATE INDEX idx_asset_source_device ON asset_source(src_device);
CREATE INDEX idx_asset_source_rel_path ON asset_source(rel_path);

CREATE TABLE asset_pair (
    pair_id        TEXT    PRIMARY KEY,
    pair_kind      TEXT    NOT NULL CHECK(pair_kind IN ('live_photo','motion_photo')),
    primary_hash   BLOB    NOT NULL REFERENCES asset(hash) ON DELETE CASCADE,
    companion_hash BLOB    NOT NULL REFERENCES asset(hash) ON DELETE CASCADE,
    src_device     BLOB    NOT NULL,
    created_at     INTEGER NOT NULL,
    UNIQUE(primary_hash, companion_hash)
);

CREATE INDEX idx_asset_pair_companion ON asset_pair(companion_hash);

CREATE TABLE album (
    album_id     TEXT    PRIMARY KEY,
    kind         TEXT    NOT NULL CHECK(kind IN ('source','shared')),
    owner_device BLOB,
    source_key   TEXT,
    name         TEXT    NOT NULL,
    cover_hash   BLOB,
    rev          INTEGER NOT NULL DEFAULT 1,
    created_at   INTEGER NOT NULL,
    updated_at   INTEGER NOT NULL
);

CREATE UNIQUE INDEX idx_album_source_unique
    ON album(owner_device, source_key)
    WHERE kind = 'source';

-- album_item.hash 不设 ON DELETE CASCADE 到 asset(hash)：
-- rebuild 清表或原文件暂时移出再放回时不丢虚拟相册引用；业务读取时 INNER JOIN asset。
CREATE TABLE album_item (
    album_id TEXT    NOT NULL REFERENCES album(album_id) ON DELETE CASCADE,
    hash     BLOB    NOT NULL,
    added_by BLOB,
    added_at INTEGER NOT NULL,
    PRIMARY KEY (album_id, hash)
);

CREATE INDEX idx_album_item_hash ON album_item(hash);

CREATE TABLE library_meta (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

INSERT OR IGNORE INTO library_meta (key, value) VALUES ('albums_rev', '0');

-- 存量资产初始来源回填：从已有 asset 行推导初始交图记录。
INSERT OR IGNORE INTO asset_source (
    hash, rel_path, src_device, file_name, source_kind, source_album, added_at
)
SELECT
    hash,
    rel_path,
    src_device,
    substr(rel_path, length(rtrim(rel_path, replace(rel_path, '/', ''))) + 1),
    'library',
    NULL,
    added_at
FROM asset;
