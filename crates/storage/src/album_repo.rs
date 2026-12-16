//! 虚拟相册账本与库级版本计数（`album` / `album_item` / `library_meta`，0016 / #2149）。
//!
//! 关键不变式（方案 `docs/decisions/2026-11-30-013-m1-foundation.md` §1）：
//! - `album_item.hash` **不设**指向 `asset(hash)` 的外键级联：`rebuild` 清空 `asset` 表或
//!   用户暂时把原文件移出 `originals/` 再放回时，相册条目引用不丢失；
//! - 业务侧读取相册内可见资产统一走 [`Db::list_album_assets`]（`INNER JOIN asset`），
//!   磁盘缺失的幽灵引用在查询结果中自动隐藏，文件回到库中后无需重建相册即可恢复显示；
//! - 每次相册或相册条目发生实际变更，同一 SQLite 事务内递增 `album.rev` 与
//!   `library_meta` 的 `albums_rev`，供上层原子同步 `<library_root>/.ppf/albums.json`。

use sqlx::{Row, Sqlite, Transaction};

use crate::{
    asset_repo::{asset_from_row, decode_cursor, encode_cursor},
    Asset, Db, PairKind, Result, StorageError,
};

/// 单事务授权相册写操作的业务错误。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AlbumOpError {
    /// 目标相册不存在。
    NotFound,
    /// An asset in the requested batch is not in the library.
    AssetNotFound,
    /// 越权操作（如修改 `kind = 'source'` 相册、非创建设备改名/删除、非创建设备移出他人条目）。
    Forbidden,
}

/// 附带可见资产计数的相册摘要（`INNER JOIN asset`）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AlbumWithCount {
    pub album: Album,
    pub item_count: u64,
}

/// 分页返回的单条相册资产记录（含添加者与添加时间）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AlbumAssetEntry {
    pub asset: Asset,
    pub added_by: Option<Vec<u8>>,
    pub added_at: i64,
}

/// 相册内可见资产的一页查询结果。
#[derive(Debug)]
pub struct AlbumItemsPage {
    pub albums_rev: i64,
    pub items: Vec<AlbumAssetEntry>,
    pub next_cursor: Option<String>,
}

/// 当前 `.ppf/albums.json` 快照格式版本。
pub const ALBUMS_SNAPSHOT_SCHEMA_VER: u32 = 1;

/// 相册类别：设备来源自动聚合相册（`source`）或跨设备共享相册（`shared`）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AlbumKind {
    Source,
    Shared,
}

impl AlbumKind {
    pub fn as_str(self) -> &'static str {
        match self {
            AlbumKind::Source => "source",
            AlbumKind::Shared => "shared",
        }
    }

    pub fn parse(s: &str) -> Result<Self> {
        match s {
            "source" => Ok(AlbumKind::Source),
            "shared" => Ok(AlbumKind::Shared),
            other => Err(StorageError::InvalidEnum {
                field: "album.kind",
                value: other.to_string(),
            }),
        }
    }
}

/// 一张虚拟相册（映射 `album` 表）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Album {
    pub album_id: String,
    pub kind: AlbumKind,
    /// `source` 相册归属设备 NodeId；`shared` 相册创建设备 NodeId（电脑端创建为 `None`）。
    pub owner_device: Option<Vec<u8>>,
    /// `source` 相册在来源设备上的唯一标识（如系统相册名或相对目录键）。
    pub source_key: Option<String>,
    pub name: String,
    pub cover_hash: Option<Vec<u8>>,
    pub rev: i64,
    pub created_at: i64,
    pub updated_at: i64,
}

/// 相册中的一条资产哈希引用（映射 `album_item` 表，含尚未落盘或暂缺原图的哈希）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AlbumItem {
    pub album_id: String,
    pub hash: Vec<u8>,
    /// 添加该条目的设备 NodeId（电脑端添加为 `None`）。
    pub added_by: Option<Vec<u8>>,
    pub added_at: i64,
}

/// `.ppf/albums.json` 中单条相册条目的内存表示。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SnapshotAlbumItem {
    pub hash: Vec<u8>,
    pub added_by: Option<Vec<u8>>,
    pub added_at: i64,
}

/// `.ppf/albums.json` 中单个相册（含条目）的内存表示。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SnapshotAlbum {
    pub album_id: String,
    pub kind: AlbumKind,
    pub owner_device: Option<Vec<u8>>,
    pub source_key: Option<String>,
    pub name: String,
    pub cover_hash: Option<Vec<u8>>,
    pub rev: i64,
    pub created_at: i64,
    pub updated_at: i64,
    pub items: Vec<SnapshotAlbumItem>,
}

/// `.ppf/albums.json` 中单条 Live Photo / Motion Photo 配对灾备条目（#2264）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SnapshotAssetPair {
    pub pair_id: String,
    pub pair_kind: PairKind,
    pub primary_hash: Vec<u8>,
    pub companion_hash: Vec<u8>,
    pub src_device: Vec<u8>,
    pub created_at: i64,
}

/// `.ppf/albums.json` 完整灾备快照内存模型。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AlbumsSnapshot {
    pub schema_ver: u32,
    pub albums_rev: i64,
    pub albums: Vec<SnapshotAlbum>,
    pub pairs: Vec<SnapshotAssetPair>,
}

pub(crate) fn generate_hex_id() -> Result<String> {
    let mut raw = [0u8; 16];
    getrandom::fill(&mut raw)
        .map_err(|e| StorageError::Db(sqlx::Error::Io(std::io::Error::other(e.to_string()))))?;
    Ok(raw.iter().map(|b| format!("{b:02x}")).collect())
}

/// 在给定写事务内将 `library_meta.albums_rev` 单调 `+1` 并返回最新值。
fn next_rev(rev: i64) -> Result<i64> {
    rev.checked_add(1)
        .ok_or(StorageError::AlbumRevisionExhausted)
}

pub(crate) async fn bump_albums_rev_tx(tx: &mut Transaction<'_, Sqlite>) -> Result<i64> {
    let current: Option<i64> = sqlx::query_scalar(
        "SELECT CAST(value AS INTEGER) FROM library_meta WHERE key = 'albums_rev'",
    )
    .fetch_optional(&mut **tx)
    .await?;
    let rev = next_rev(current.unwrap_or(0))?;
    sqlx::query(
        "INSERT INTO library_meta (key, value) VALUES ('albums_rev', ?1)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
    )
    .bind(rev.to_string())
    .execute(&mut **tx)
    .await?;
    Ok(rev)
}

/// 在给定写事务内确保 `(owner_device, source_key)` 对应的 `kind='source'` 相册存在并收录 `hash`。
///
/// 返回 `true` 表示新建了来源相册或新增了相册条目（此时已同事务递增 `albums_rev`）；
/// 返回 `false` 表示该照片已在该来源相册中，未产生任何写放大。
pub(crate) async fn ensure_source_album_item_tx(
    tx: &mut Transaction<'_, Sqlite>,
    owner_device: &[u8],
    source_key: &str,
    hash: &[u8],
    added_at: i64,
) -> Result<bool> {
    let existing: Option<(String, Option<Vec<u8>>)> = sqlx::query_as(
        "SELECT album_id, cover_hash FROM album
         WHERE kind = 'source' AND owner_device = ?1 AND source_key = ?2",
    )
    .bind(owner_device)
    .bind(source_key)
    .fetch_optional(&mut **tx)
    .await?;

    match existing {
        None => {
            let album_id = generate_hex_id()?;
            sqlx::query(
                "INSERT INTO album (
                     album_id, kind, owner_device, source_key, name, cover_hash,
                     rev, created_at, updated_at
                 ) VALUES (?1, 'source', ?2, ?3, ?4, ?5, 1, ?6, ?6)",
            )
            .bind(&album_id)
            .bind(owner_device)
            .bind(source_key)
            .bind(source_key)
            .bind(hash)
            .bind(added_at)
            .execute(&mut **tx)
            .await?;

            sqlx::query(
                "INSERT OR IGNORE INTO album_item (album_id, hash, added_by, added_at)
                 VALUES (?1, ?2, ?3, ?4)",
            )
            .bind(&album_id)
            .bind(hash)
            .bind(owner_device)
            .bind(added_at)
            .execute(&mut **tx)
            .await?;

            bump_albums_rev_tx(tx).await?;
            Ok(true)
        }
        Some((album_id, cover_hash)) => {
            let ins = sqlx::query(
                "INSERT OR IGNORE INTO album_item (album_id, hash, added_by, added_at)
                 VALUES (?1, ?2, ?3, ?4)",
            )
            .bind(&album_id)
            .bind(hash)
            .bind(owner_device)
            .bind(added_at)
            .execute(&mut **tx)
            .await?;

            if ins.rows_affected() == 0 {
                return Ok(false);
            }

            let next_cover = cover_hash.as_deref().unwrap_or(hash);
            sqlx::query(
                "UPDATE album
                 SET rev = rev + 1,
                     updated_at = MAX(updated_at, ?1),
                     cover_hash = ?2
                 WHERE album_id = ?3",
            )
            .bind(added_at)
            .bind(next_cover)
            .bind(&album_id)
            .execute(&mut **tx)
            .await?;

            bump_albums_rev_tx(tx).await?;
            Ok(true)
        }
    }
}

// Project visible assets without rewriting the recovery ledger.
// 用宏配合 `concat!` 让调用处产出编译期 `&'static str`，满足 sqlx 0.9 `SqlSafeStr`。
macro_rules! album_summaries_sql {
    () => {
        "
    SELECT al.album_id, al.kind, al.owner_device, al.source_key, al.name,
           al.rev, al.created_at, al.updated_at,
           COALESCE(
               (SELECT ai.hash FROM album_item ai JOIN asset a ON a.hash = ai.hash
                WHERE ai.album_id = al.album_id
                  AND ai.hash = al.cover_hash
                  AND NOT EXISTS (SELECT 1 FROM asset_pair ap WHERE ap.companion_hash = a.hash)),
               (SELECT ai.hash FROM album_item ai JOIN asset a ON a.hash = ai.hash
                WHERE ai.album_id = al.album_id
                  AND NOT EXISTS (SELECT 1 FROM asset_pair ap WHERE ap.companion_hash = a.hash)
                ORDER BY ai.added_at, ai.hash LIMIT 1)
           ) AS cover_hash,
           (SELECT COUNT(*) FROM album_item ai JOIN asset a ON a.hash = ai.hash
            WHERE ai.album_id = al.album_id
              AND NOT EXISTS (SELECT 1 FROM asset_pair ap WHERE ap.companion_hash = a.hash)) AS item_count
    FROM album al"
    };
}

fn album_summary_from_row(row: &sqlx::sqlite::SqliteRow) -> Result<AlbumWithCount> {
    Ok(AlbumWithCount {
        album: album_from_row(row)?,
        item_count: u64::try_from(row.get::<i64, _>("item_count")).unwrap_or(0),
    })
}

fn album_from_row(r: &sqlx::sqlite::SqliteRow) -> Result<Album> {
    let kind_str: String = r.get("kind");
    Ok(Album {
        album_id: r.get("album_id"),
        kind: AlbumKind::parse(&kind_str)?,
        owner_device: r.get("owner_device"),
        source_key: r.get("source_key"),
        name: r.get("name"),
        cover_hash: r.get("cover_hash"),
        rev: r.get("rev"),
        created_at: r.get("created_at"),
        updated_at: r.get("updated_at"),
    })
}

impl Db {
    /// 读取库级相册单调版本号 `albums_rev`（初始为 `0`）。
    pub async fn albums_rev(&self) -> Result<i64> {
        let rev: Option<i64> = sqlx::query_scalar(
            "SELECT CAST(value AS INTEGER) FROM library_meta WHERE key = 'albums_rev'",
        )
        .fetch_optional(self.pool())
        .await?;
        Ok(rev.unwrap_or(0))
    }

    /// 相册总数（用于判空决定是否从 `.ppf/albums.json` 导入恢复）。
    pub async fn count_albums(&self) -> Result<i64> {
        Ok(sqlx::query_scalar("SELECT COUNT(*) FROM album")
            .fetch_one(self.pool())
            .await?)
    }

    /// 创建一张公共相册（`kind = 'shared'`），同事务递增 `albums_rev`。
    pub async fn create_shared_album(
        &self,
        name: &str,
        owner_device: Option<&[u8]>,
        now_ms: i64,
    ) -> Result<Album> {
        let album_id = generate_hex_id()?;
        let mut tx = self.begin_immediate().await?;
        sqlx::query(
            "INSERT INTO album (
                 album_id, kind, owner_device, source_key, name, cover_hash,
                 rev, created_at, updated_at
             ) VALUES (?1, 'shared', ?2, NULL, ?3, NULL, 1, ?4, ?4)",
        )
        .bind(&album_id)
        .bind(owner_device)
        .bind(name)
        .bind(now_ms)
        .execute(&mut *tx)
        .await?;
        bump_albums_rev_tx(&mut tx).await?;
        tx.commit().await?;
        Ok(Album {
            album_id,
            kind: AlbumKind::Shared,
            owner_device: owner_device.map(|b| b.to_vec()),
            source_key: None,
            name: name.to_string(),
            cover_hash: None,
            rev: 1,
            created_at: now_ms,
            updated_at: now_ms,
        })
    }

    /// 重命名相册，若存在则同事务递增 `album.rev` 与 `albums_rev`。返回受影响行数。
    pub async fn rename_album(&self, album_id: &str, new_name: &str, now_ms: i64) -> Result<u64> {
        let mut tx = self.begin_immediate().await?;
        let res = sqlx::query(
            "UPDATE album
             SET name = ?1, rev = rev + 1, updated_at = MAX(updated_at, ?2)
             WHERE album_id = ?3",
        )
        .bind(new_name)
        .bind(now_ms)
        .bind(album_id)
        .execute(&mut *tx)
        .await?;
        let affected = res.rows_affected();
        if affected > 0 {
            bump_albums_rev_tx(&mut tx).await?;
        }
        tx.commit().await?;
        Ok(affected)
    }

    /// 删除相册（仅删虚拟相册及级联 `album_item`，绝不触碰 `asset` 与磁盘原图）。
    pub async fn delete_album(&self, album_id: &str) -> Result<u64> {
        let mut tx = self.begin_immediate().await?;
        let res = sqlx::query("DELETE FROM album WHERE album_id = ?1")
            .bind(album_id)
            .execute(&mut *tx)
            .await?;
        let affected = res.rows_affected();
        if affected > 0 {
            bump_albums_rev_tx(&mut tx).await?;
        }
        tx.commit().await?;
        Ok(affected)
    }

    /// 向指定相册批量加入资产哈希（幂等忽略已存在项）；若有新增则同事务递增 `album.rev` 与 `albums_rev`。
    pub async fn add_album_items(
        &self,
        album_id: &str,
        hashes: &[Vec<u8>],
        added_by: Option<&[u8]>,
        added_at: i64,
    ) -> Result<u64> {
        if hashes.is_empty() {
            return Ok(0);
        }
        let mut tx = self.begin_immediate().await?;
        let mut inserted = 0u64;
        for hash in hashes {
            let res = sqlx::query(
                "INSERT OR IGNORE INTO album_item (album_id, hash, added_by, added_at)
                 VALUES (?1, ?2, ?3, ?4)",
            )
            .bind(album_id)
            .bind(hash)
            .bind(added_by)
            .bind(added_at)
            .execute(&mut *tx)
            .await?;
            inserted += res.rows_affected();
        }
        if inserted > 0 {
            let first_hash = &hashes[0];
            sqlx::query(
                "UPDATE album
                 SET rev = rev + 1,
                     updated_at = MAX(updated_at, ?1),
                     cover_hash = COALESCE(cover_hash, ?2)
                 WHERE album_id = ?3",
            )
            .bind(added_at)
            .bind(first_hash)
            .bind(album_id)
            .execute(&mut *tx)
            .await?;
            bump_albums_rev_tx(&mut tx).await?;
        }
        tx.commit().await?;
        Ok(inserted)
    }

    /// 从指定相册批量移除资产哈希；若有实际移除则同事务递增 `album.rev` 与 `albums_rev`。
    pub async fn remove_album_items(
        &self,
        album_id: &str,
        hashes: &[Vec<u8>],
        now_ms: i64,
    ) -> Result<u64> {
        if hashes.is_empty() {
            return Ok(0);
        }
        let mut tx = self.begin_immediate().await?;
        let mut removed = 0u64;
        for hash in hashes {
            let res = sqlx::query("DELETE FROM album_item WHERE album_id = ?1 AND hash = ?2")
                .bind(album_id)
                .bind(hash)
                .execute(&mut *tx)
                .await?;
            removed += res.rows_affected();
        }
        if removed > 0 {
            sqlx::query(
                "UPDATE album
                 SET rev = rev + 1,
                     updated_at = MAX(updated_at, ?1),
                     cover_hash = CASE
                         WHEN cover_hash IS NOT NULL
                              AND EXISTS (
                                  SELECT 1 FROM album_item
                                  WHERE album_id = ?2 AND hash = album.cover_hash
                              )
                         THEN cover_hash
                         ELSE (
                             SELECT hash FROM album_item
                             WHERE album_id = ?2
                             ORDER BY added_at ASC, hash ASC
                             LIMIT 1
                         )
                     END
                 WHERE album_id = ?2",
            )
            .bind(now_ms)
            .bind(album_id)
            .execute(&mut *tx)
            .await?;
            bump_albums_rev_tx(&mut tx).await?;
        }
        tx.commit().await?;
        Ok(removed)
    }

    pub async fn get_album(&self, album_id: &str) -> Result<Option<Album>> {
        let row = sqlx::query(
            "SELECT album_id, kind, owner_device, source_key, name, cover_hash,
                    rev, created_at, updated_at
             FROM album WHERE album_id = ?1",
        )
        .bind(album_id)
        .fetch_optional(self.pool())
        .await?;
        row.map(|r| album_from_row(&r)).transpose()
    }

    /// 按更新时间倒序（同刻按 `album_id` 升序）列出全部相册。
    pub async fn list_albums(&self) -> Result<Vec<Album>> {
        let rows = sqlx::query(
            "SELECT album_id, kind, owner_device, source_key, name, cover_hash,
                    rev, created_at, updated_at
             FROM album
             ORDER BY updated_at DESC, album_id ASC",
        )
        .fetch_all(self.pool())
        .await?;
        rows.iter().map(album_from_row).collect()
    }

    /// 列出相册的原始引用账本（包含当前不在 `asset` 表中的暂缺哈希）。
    pub async fn list_album_items(&self, album_id: &str) -> Result<Vec<AlbumItem>> {
        let rows = sqlx::query(
            "SELECT album_id, hash, added_by, added_at
             FROM album_item
             WHERE album_id = ?1
             ORDER BY added_at ASC, hash ASC",
        )
        .bind(album_id)
        .fetch_all(self.pool())
        .await?;
        Ok(rows
            .iter()
            .map(|r| AlbumItem {
                album_id: r.get("album_id"),
                hash: r.get("hash"),
                added_by: r.get("added_by"),
                added_at: r.get("added_at"),
            })
            .collect())
    }

    /// 列出相册内当前存活且可见的资产（`INNER JOIN asset`，折叠 `asset_pair.companion_hash`，
    /// 按拍摄时间倒序、同刻按 hash 升序）。
    pub async fn list_album_assets(&self, album_id: &str) -> Result<Vec<Asset>> {
        let rows = sqlx::query(
            "SELECT a.hash, a.rel_path, a.media_type, a.bytes, a.taken_at, a.width, a.height,
                    a.src_device, a.added_at, a.thumb_state,
                    a.duration_ms, a.thumbhash, a.meta_state
             FROM album_item ai
             INNER JOIN asset a ON a.hash = ai.hash
             WHERE ai.album_id = ?1
               AND NOT EXISTS (SELECT 1 FROM asset_pair ap WHERE ap.companion_hash = a.hash)
             ORDER BY COALESCE(a.taken_at, 0) DESC, a.hash ASC",
        )
        .bind(album_id)
        .fetch_all(self.pool())
        .await?;
        Ok(rows.iter().map(asset_from_row).collect())
    }

    /// 只读快照事务：返回 `(albums_rev, 全部相册及其可见资产计数)`。
    pub async fn list_albums_with_counts(&self) -> Result<(i64, Vec<AlbumWithCount>)> {
        let mut tx = self.pool().begin().await?;
        let rev: Option<i64> = sqlx::query_scalar(
            "SELECT CAST(value AS INTEGER) FROM library_meta WHERE key = 'albums_rev'",
        )
        .fetch_optional(&mut *tx)
        .await?;
        let albums_rev = rev.unwrap_or(0);

        let rows = sqlx::query(concat!(
            album_summaries_sql!(),
            " ORDER BY al.updated_at DESC, al.album_id ASC"
        ))
        .fetch_all(&mut *tx)
        .await?;
        let out = rows
            .iter()
            .map(album_summary_from_row)
            .collect::<Result<_>>()?;
        tx.commit().await?;
        Ok((albums_rev, out))
    }

    /// 只读快照事务：按 `(COALESCE(taken_at, 0) DESC, hash ASC)` keyset 分页查询指定相册的可见资产。
    /// 相册不存在返回 `Ok(None)`。
    pub async fn album_items_page(
        &self,
        album_id: &str,
        cursor: Option<&str>,
        limit: u32,
    ) -> Result<Option<AlbumItemsPage>> {
        let limit = limit.clamp(1, 1000);
        let probe = i64::from(limit) + 1;
        let decoded_cursor = cursor.map(decode_cursor).transpose()?;

        let mut tx = self.pool().begin().await?;
        let exists: Option<i64> =
            sqlx::query_scalar("SELECT 1 FROM album WHERE album_id = ?1 LIMIT 1")
                .bind(album_id)
                .fetch_optional(&mut *tx)
                .await?;
        if exists.is_none() {
            return Ok(None);
        }

        let rev: Option<i64> = sqlx::query_scalar(
            "SELECT CAST(value AS INTEGER) FROM library_meta WHERE key = 'albums_rev'",
        )
        .fetch_optional(&mut *tx)
        .await?;
        let albums_rev = rev.unwrap_or(0);

        let rows = match decoded_cursor {
            None => sqlx::query(
                "SELECT a.hash, a.rel_path, a.media_type, a.bytes, a.taken_at, a.width, a.height,
                            a.src_device, a.added_at, a.thumb_state,
                            a.duration_ms, a.thumbhash, a.meta_state,
                            ai.added_by AS item_added_by,
                            ai.added_at AS item_added_at
                     FROM album_item ai
                     INNER JOIN asset a ON a.hash = ai.hash
                     WHERE ai.album_id = ?1
                       AND NOT EXISTS (SELECT 1 FROM asset_pair ap WHERE ap.companion_hash = a.hash)
                     ORDER BY COALESCE(a.taken_at, 0) DESC, a.hash ASC
                     LIMIT ?2",
            )
            .bind(album_id)
            .bind(probe)
            .fetch_all(&mut *tx)
            .await?,
            Some((taken_at, hash)) => sqlx::query(
                "SELECT a.hash, a.rel_path, a.media_type, a.bytes, a.taken_at, a.width, a.height,
                            a.src_device, a.added_at, a.thumb_state,
                            a.duration_ms, a.thumbhash, a.meta_state,
                            ai.added_by AS item_added_by,
                            ai.added_at AS item_added_at
                     FROM album_item ai
                     INNER JOIN asset a ON a.hash = ai.hash
                     WHERE ai.album_id = ?1
                       AND NOT EXISTS (SELECT 1 FROM asset_pair ap WHERE ap.companion_hash = a.hash)
                       AND (COALESCE(a.taken_at, 0) < ?2
                            OR (COALESCE(a.taken_at, 0) = ?2 AND a.hash > ?3))
                     ORDER BY COALESCE(a.taken_at, 0) DESC, a.hash ASC
                     LIMIT ?4",
            )
            .bind(album_id)
            .bind(taken_at)
            .bind(hash.as_slice())
            .bind(probe)
            .fetch_all(&mut *tx)
            .await?,
        };

        let mut items: Vec<AlbumAssetEntry> = rows
            .iter()
            .map(|r| AlbumAssetEntry {
                asset: asset_from_row(r),
                added_by: r.get("item_added_by"),
                added_at: r.get("item_added_at"),
            })
            .collect();

        let next_cursor = if items.len() > limit as usize {
            items.truncate(limit as usize);
            items
                .last()
                .map(|last| encode_cursor(last.asset.taken_at.unwrap_or(0), &last.asset.hash))
        } else {
            None
        };

        tx.commit().await?;
        Ok(Some(AlbumItemsPage {
            albums_rev,
            items,
            next_cursor,
        }))
    }

    /// 创建公共相册并在同一事务内返回最新 `(Album, albums_rev)`。
    pub async fn create_shared_album_with_rev(
        &self,
        name: &str,
        owner_device: Option<&[u8]>,
        now_ms: i64,
    ) -> Result<(Album, i64)> {
        let album_id = generate_hex_id()?;
        let mut tx = self.begin_immediate().await?;
        sqlx::query(
            "INSERT INTO album (
                 album_id, kind, owner_device, source_key, name, cover_hash,
                 rev, created_at, updated_at
             ) VALUES (?1, 'shared', ?2, NULL, ?3, NULL, 1, ?4, ?4)",
        )
        .bind(&album_id)
        .bind(owner_device)
        .bind(name)
        .bind(now_ms)
        .execute(&mut *tx)
        .await?;
        let albums_rev = bump_albums_rev_tx(&mut tx).await?;
        tx.commit().await?;
        Ok((
            Album {
                album_id,
                kind: AlbumKind::Shared,
                owner_device: owner_device.map(|b| b.to_vec()),
                source_key: None,
                name: name.to_string(),
                cover_hash: None,
                rev: 1,
                created_at: now_ms,
                updated_at: now_ms,
            },
            albums_rev,
        ))
    }

    /// 单事务鉴权并重命名公共相册：
    /// - 仅允许 `kind = 'shared'`；
    /// - `actor == None`（电脑端兜底）或 `album.owner_device == actor` 放行，否则 `Err(AlbumOpError::Forbidden)`。
    pub async fn rename_shared_album_authorized(
        &self,
        album_id: &str,
        new_name: &str,
        actor: Option<&[u8]>,
        now_ms: i64,
    ) -> Result<std::result::Result<(AlbumWithCount, i64), AlbumOpError>> {
        let mut tx = self.begin_immediate().await?;
        let row = sqlx::query(
            "SELECT album_id, kind, owner_device, source_key, name, cover_hash,
                    rev, created_at, updated_at
             FROM album WHERE album_id = ?1",
        )
        .bind(album_id)
        .fetch_optional(&mut *tx)
        .await?;
        let Some(row) = row else {
            return Ok(Err(AlbumOpError::NotFound));
        };
        let album = album_from_row(&row)?;
        if album.kind != AlbumKind::Shared {
            return Ok(Err(AlbumOpError::Forbidden));
        }
        if let Some(caller) = actor {
            if album.owner_device.as_deref() != Some(caller) {
                return Ok(Err(AlbumOpError::Forbidden));
            }
        }

        sqlx::query(
            "UPDATE album SET name = ?1, rev = ?2, updated_at = MAX(updated_at, ?3)
             WHERE album_id = ?4",
        )
        .bind(new_name)
        .bind(next_rev(album.rev)?)
        .bind(now_ms)
        .bind(album_id)
        .execute(&mut *tx)
        .await?;
        let albums_rev = bump_albums_rev_tx(&mut tx).await?;
        let row = sqlx::query(concat!(album_summaries_sql!(), " WHERE al.album_id = ?1"))
            .bind(album_id)
            .fetch_one(&mut *tx)
            .await?;
        let summary = album_summary_from_row(&row)?;
        tx.commit().await?;
        Ok(Ok((summary, albums_rev)))
    }

    /// 单事务鉴权并删除公共相册（仅删 `album` 与级联 `album_item`，绝不触碰 `asset`）：
    /// - 仅允许 `kind = 'shared'`；
    /// - `actor == None`（电脑端兜底）或 `album.owner_device == actor` 放行，否则 `Err(AlbumOpError::Forbidden)`。
    pub async fn delete_shared_album_authorized(
        &self,
        album_id: &str,
        actor: Option<&[u8]>,
    ) -> Result<std::result::Result<i64, AlbumOpError>> {
        let mut tx = self.begin_immediate().await?;
        let row = sqlx::query(
            "SELECT album_id, kind, owner_device, source_key, name, cover_hash,
                    rev, created_at, updated_at
             FROM album WHERE album_id = ?1",
        )
        .bind(album_id)
        .fetch_optional(&mut *tx)
        .await?;
        let Some(row) = row else {
            return Ok(Err(AlbumOpError::NotFound));
        };
        let album = album_from_row(&row)?;
        if album.kind != AlbumKind::Shared {
            return Ok(Err(AlbumOpError::Forbidden));
        }
        if let Some(caller) = actor {
            if album.owner_device.as_deref() != Some(caller) {
                return Ok(Err(AlbumOpError::Forbidden));
            }
        }

        sqlx::query("DELETE FROM album WHERE album_id = ?1")
            .bind(album_id)
            .execute(&mut *tx)
            .await?;
        let albums_rev = bump_albums_rev_tx(&mut tx).await?;
        tx.commit().await?;
        Ok(Ok(albums_rev))
    }

    /// 单事务鉴权并向公共相册加图：
    /// - 仅允许 `kind = 'shared'`（任意 Member 或电脑端均可加图，记录 `added_by = actor`）。
    pub async fn add_shared_album_items_authorized(
        &self,
        album_id: &str,
        hashes: &[Vec<u8>],
        actor: Option<&[u8]>,
        added_at: i64,
    ) -> Result<std::result::Result<(u64, i64), AlbumOpError>> {
        let mut tx = self.begin_immediate().await?;
        let row = sqlx::query(
            "SELECT album_id, kind, owner_device, source_key, name, cover_hash,
                    rev, created_at, updated_at
             FROM album WHERE album_id = ?1",
        )
        .bind(album_id)
        .fetch_optional(&mut *tx)
        .await?;
        let Some(row) = row else {
            return Ok(Err(AlbumOpError::NotFound));
        };
        let album = album_from_row(&row)?;
        if album.kind != AlbumKind::Shared {
            return Ok(Err(AlbumOpError::Forbidden));
        }

        let mut inserted = 0u64;
        for hash in hashes {
            let exists: Option<i64> = sqlx::query_scalar("SELECT 1 FROM asset WHERE hash = ?1")
                .bind(hash)
                .fetch_optional(&mut *tx)
                .await?;
            if exists.is_none() {
                return Ok(Err(AlbumOpError::AssetNotFound));
            }
            inserted += sqlx::query(
                "INSERT INTO album_item (album_id, hash, added_by, added_at)
                 VALUES (?1, ?2, ?3, ?4) ON CONFLICT(album_id, hash) DO NOTHING",
            )
            .bind(album_id)
            .bind(hash)
            .bind(actor)
            .bind(added_at)
            .execute(&mut *tx)
            .await?
            .rows_affected();
        }

        let albums_rev = if inserted > 0 {
            let first_hash = &hashes[0];
            sqlx::query(
                "UPDATE album
                 SET rev = ?4,
                     updated_at = MAX(updated_at, ?1),
                     cover_hash = COALESCE(cover_hash, ?2)
                 WHERE album_id = ?3",
            )
            .bind(added_at)
            .bind(first_hash)
            .bind(album_id)
            .bind(next_rev(album.rev)?)
            .execute(&mut *tx)
            .await?;
            bump_albums_rev_tx(&mut tx).await?
        } else {
            let rev: Option<i64> = sqlx::query_scalar(
                "SELECT CAST(value AS INTEGER) FROM library_meta WHERE key = 'albums_rev'",
            )
            .fetch_optional(&mut *tx)
            .await?;
            rev.unwrap_or(0)
        };

        tx.commit().await?;
        Ok(Ok((inserted, albums_rev)))
    }

    /// 单事务鉴权并从公共相册移出条目：
    /// - 仅允许 `kind = 'shared'`；
    /// - `actor == None`（电脑端兜底）或 `album.owner_device == actor` 可移出任意条目；
    /// - 其他 `Member` 仅可移出 `added_by == actor` 的条目；请求中包含任一非自己添加的现存条目时
    ///   整次事务原子回滚并返回 `Err(AlbumOpError::Forbidden)`。
    pub async fn remove_shared_album_items_authorized(
        &self,
        album_id: &str,
        hashes: &[Vec<u8>],
        actor: Option<&[u8]>,
        now_ms: i64,
    ) -> Result<std::result::Result<(u64, i64), AlbumOpError>> {
        let mut tx = self.begin_immediate().await?;
        let row = sqlx::query(
            "SELECT album_id, kind, owner_device, source_key, name, cover_hash,
                    rev, created_at, updated_at
             FROM album WHERE album_id = ?1",
        )
        .bind(album_id)
        .fetch_optional(&mut *tx)
        .await?;
        let Some(row) = row else {
            return Ok(Err(AlbumOpError::NotFound));
        };
        let album = album_from_row(&row)?;
        if album.kind != AlbumKind::Shared {
            return Ok(Err(AlbumOpError::Forbidden));
        }

        if let Some(caller) = actor {
            if album.owner_device.as_deref() != Some(caller) {
                for hash in hashes {
                    let item_row = sqlx::query(
                        "SELECT added_by FROM album_item WHERE album_id = ?1 AND hash = ?2",
                    )
                    .bind(album_id)
                    .bind(hash)
                    .fetch_optional(&mut *tx)
                    .await?;
                    if let Some(r) = item_row {
                        let added_by: Option<Vec<u8>> = r.get("added_by");
                        if added_by.as_deref() != Some(caller) {
                            return Ok(Err(AlbumOpError::Forbidden));
                        }
                    }
                }
            }
        }

        let mut removed = 0u64;
        for hash in hashes {
            let res = sqlx::query("DELETE FROM album_item WHERE album_id = ?1 AND hash = ?2")
                .bind(album_id)
                .bind(hash)
                .execute(&mut *tx)
                .await?;
            removed += res.rows_affected();
        }

        let albums_rev = if removed > 0 {
            sqlx::query(
                "UPDATE album
                 SET rev = ?3,
                     updated_at = MAX(updated_at, ?1),
                     cover_hash = CASE
                         WHEN cover_hash IS NOT NULL
                              AND EXISTS (
                                  SELECT 1 FROM album_item
                                  WHERE album_id = ?2 AND hash = album.cover_hash
                              )
                         THEN cover_hash
                         ELSE (
                             SELECT hash FROM album_item
                             WHERE album_id = ?2
                             ORDER BY added_at ASC, hash ASC
                             LIMIT 1
                         )
                     END
                 WHERE album_id = ?2",
            )
            .bind(now_ms)
            .bind(album_id)
            .bind(next_rev(album.rev)?)
            .execute(&mut *tx)
            .await?;
            bump_albums_rev_tx(&mut tx).await?
        } else {
            let rev: Option<i64> = sqlx::query_scalar(
                "SELECT CAST(value AS INTEGER) FROM library_meta WHERE key = 'albums_rev'",
            )
            .fetch_optional(&mut *tx)
            .await?;
            rev.unwrap_or(0)
        };

        tx.commit().await?;
        Ok(Ok((removed, albums_rev)))
    }

    /// 导出完整相册与引用账本供写入 `.ppf/albums.json`（只读快照事务保证 `albums_rev` 与条目一致）。
    pub async fn export_albums_snapshot(&self) -> Result<AlbumsSnapshot> {
        let mut tx = self.pool().begin().await?;
        let rev: Option<i64> = sqlx::query_scalar(
            "SELECT CAST(value AS INTEGER) FROM library_meta WHERE key = 'albums_rev'",
        )
        .fetch_optional(&mut *tx)
        .await?;
        let albums_rev = rev.unwrap_or(0);

        let album_rows = sqlx::query(
            "SELECT album_id, kind, owner_device, source_key, name, cover_hash,
                    rev, created_at, updated_at
             FROM album
             ORDER BY created_at ASC, album_id ASC",
        )
        .fetch_all(&mut *tx)
        .await?;

        let mut albums = Vec::with_capacity(album_rows.len());
        for row in &album_rows {
            let parsed = album_from_row(row)?;
            let item_rows = sqlx::query(
                "SELECT hash, added_by, added_at
                 FROM album_item
                 WHERE album_id = ?1
                 ORDER BY added_at ASC, hash ASC",
            )
            .bind(&parsed.album_id)
            .fetch_all(&mut *tx)
            .await?;
            let items = item_rows
                .iter()
                .map(|ir| SnapshotAlbumItem {
                    hash: ir.get("hash"),
                    added_by: ir.get("added_by"),
                    added_at: ir.get("added_at"),
                })
                .collect();
            albums.push(SnapshotAlbum {
                album_id: parsed.album_id,
                kind: parsed.kind,
                owner_device: parsed.owner_device,
                source_key: parsed.source_key,
                name: parsed.name,
                cover_hash: parsed.cover_hash,
                rev: parsed.rev,
                created_at: parsed.created_at,
                updated_at: parsed.updated_at,
                items,
            });
        }
        let pair_rows = sqlx::query(
            "SELECT pair_id, pair_kind, primary_hash, companion_hash, src_device, created_at
             FROM asset_pair
             ORDER BY created_at ASC, pair_id ASC",
        )
        .fetch_all(&mut *tx)
        .await?;
        let mut pairs = Vec::with_capacity(pair_rows.len());
        for pr in &pair_rows {
            let kind_str: String = pr.get("pair_kind");
            pairs.push(SnapshotAssetPair {
                pair_id: pr.get("pair_id"),
                pair_kind: PairKind::parse(&kind_str)?,
                primary_hash: pr.get("primary_hash"),
                companion_hash: pr.get("companion_hash"),
                src_device: pr.get("src_device"),
                created_at: pr.get("created_at"),
            });
        }

        tx.commit().await?;
        Ok(AlbumsSnapshot {
            schema_ver: ALBUMS_SNAPSHOT_SCHEMA_VER,
            albums_rev,
            albums,
            pairs,
        })
    }

    /// 当且仅当 `album` 表为空时，将 `.ppf/albums.json` 快照全量导入恢复（含暂缺原图哈希的引用）。
    ///
    /// 返回 `Ok(true)` 表示执行了导入恢复；若 `album` 表已有数据则原样保留并返回 `Ok(false)`。
    pub async fn import_albums_snapshot_if_empty(&self, snap: &AlbumsSnapshot) -> Result<bool> {
        if snap.schema_ver != ALBUMS_SNAPSHOT_SCHEMA_VER {
            return Err(StorageError::UnsupportedSnapshotVersion(snap.schema_ver));
        }

        let mut tx = self.begin_immediate().await?;
        let existing_count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM album")
            .fetch_one(&mut *tx)
            .await?;
        if existing_count > 0 {
            return Ok(false);
        }

        for album in &snap.albums {
            sqlx::query(
                "INSERT INTO album (
                     album_id, kind, owner_device, source_key, name, cover_hash,
                     rev, created_at, updated_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            )
            .bind(&album.album_id)
            .bind(album.kind.as_str())
            .bind(&album.owner_device)
            .bind(&album.source_key)
            .bind(&album.name)
            .bind(&album.cover_hash)
            .bind(album.rev)
            .bind(album.created_at)
            .bind(album.updated_at)
            .execute(&mut *tx)
            .await?;

            for item in &album.items {
                sqlx::query(
                    "INSERT OR IGNORE INTO album_item (album_id, hash, added_by, added_at)
                     VALUES (?1, ?2, ?3, ?4)",
                )
                .bind(&album.album_id)
                .bind(&item.hash)
                .bind(&item.added_by)
                .bind(item.added_at)
                .execute(&mut *tx)
                .await?;
            }
        }

        sqlx::query(
            "INSERT INTO library_meta (key, value)
             VALUES ('albums_rev', CAST(?1 AS TEXT))
             ON CONFLICT(key) DO UPDATE
               SET value = CAST(MAX(CAST(library_meta.value AS INTEGER), ?1) AS TEXT)",
        )
        .bind(snap.albums_rev)
        .execute(&mut *tx)
        .await?;

        tx.commit().await?;
        Ok(true)
    }

    /// 读取 `library_meta` 中的单键值标记（用于升级回填幂等位等内部元信息）。
    pub async fn get_library_meta(&self, key: &str) -> Result<Option<String>> {
        let row: Option<(String,)> =
            sqlx::query_as("SELECT value FROM library_meta WHERE key = ?1")
                .bind(key)
                .fetch_optional(self.pool())
                .await?;
        Ok(row.map(|r| r.0))
    }

    /// 写入或更新 `library_meta` 中的单键值标记。
    pub async fn set_library_meta(&self, key: &str, value: &str) -> Result<()> {
        sqlx::query(
            "INSERT INTO library_meta (key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        )
        .bind(key)
        .bind(value)
        .execute(self.pool())
        .await?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn rename_rejects_exhausted_revision_without_committing() {
        let db = Db::open_in_memory().await.unwrap();
        let (album, library_rev) = db
            .create_shared_album_with_rev("Before", None, 1)
            .await
            .unwrap();
        sqlx::query("UPDATE album SET rev = ?1 WHERE album_id = ?2")
            .bind(i64::MAX)
            .bind(&album.album_id)
            .execute(db.pool())
            .await
            .unwrap();
        assert!(db
            .rename_shared_album_authorized(&album.album_id, "After", None, 2)
            .await
            .is_err());
        let saved = db.get_album(&album.album_id).await.unwrap().unwrap();
        assert_eq!(saved.name, "Before");
        assert_eq!(saved.rev, i64::MAX);
        assert_eq!(db.albums_rev().await.unwrap(), library_rev);
    }

    fn sample_asset(n: u8, taken_at: i64) -> Asset {
        let mut hash = vec![0u8; 32];
        hash[0] = n;
        Asset {
            hash,
            rel_path: format!("originals/dev/2026/11/IMG_{n:03}.jpg"),
            media_type: "image/jpeg".into(),
            bytes: 2048,
            taken_at: Some(taken_at),
            width: Some(1920),
            height: Some(1080),
            src_device: vec![0xA1; 32],
            added_at: taken_at,
            thumb_state: 0,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        }
    }

    #[tokio::test]
    async fn album_items_survive_asset_deletion_and_reappear_on_reinsert() {
        // 核心不变式：album_item.hash 不设 ON DELETE CASCADE 到 asset(hash)。
        // 反证：若误设外键级联，clear_assets 或 delete_asset 会连带删光相册条目，
        // 后续 rebuild 或原文件挪回库目录时相册将永久变空。
        let db = Db::open_in_memory().await.unwrap();
        let a1 = sample_asset(1, 1_700_000_001_000);
        let a2 = sample_asset(2, 1_700_000_002_000);
        db.insert_asset(&a1).await.unwrap();
        db.insert_asset(&a2).await.unwrap();

        let album = db
            .create_shared_album("家庭旅行", Some(&[0xB1; 32]), 1_700_000_010_000)
            .await
            .unwrap();
        let added = db
            .add_album_items(
                &album.album_id,
                &[a1.hash.clone(), a2.hash.clone()],
                Some(&[0xB1; 32]),
                1_700_000_011_000,
            )
            .await
            .unwrap();
        assert_eq!(added, 2);
        assert_eq!(db.albums_rev().await.unwrap(), 2);

        // 删除 a1（模拟原文件暂时被移出库目录）
        db.delete_asset(&a1.hash).await.unwrap();
        // 原始引用账本仍完整保留 2 条，而可见资产只返回仍在库里的 a2
        assert_eq!(db.list_album_items(&album.album_id).await.unwrap().len(), 2);
        let visible = db.list_album_assets(&album.album_id).await.unwrap();
        assert_eq!(visible.len(), 1);
        assert_eq!(visible[0].hash, a2.hash);

        // 清空整张 asset 表（模拟 rebuild 第一步 clear_assets）
        db.clear_assets().await.unwrap();
        assert_eq!(db.list_album_items(&album.album_id).await.unwrap().len(), 2);
        assert!(db
            .list_album_assets(&album.album_id)
            .await
            .unwrap()
            .is_empty());

        // 原文件重新扫描入库后，无需重加相册即可完整恢复可见
        db.insert_asset(&a1).await.unwrap();
        db.insert_asset(&a2).await.unwrap();
        let restored = db.list_album_assets(&album.album_id).await.unwrap();
        assert_eq!(restored.len(), 2);
        assert_eq!(restored[0].hash, a2.hash, "按 taken_at DESC 排序");
        assert_eq!(restored[1].hash, a1.hash);
    }

    #[tokio::test]
    async fn snapshot_export_and_import_restores_into_fresh_db_only_when_empty() {
        let db1 = Db::open_in_memory().await.unwrap();
        let a1 = sample_asset(10, 1_700_000_100_000);
        let missing_hash = vec![0xFE; 32];
        db1.insert_asset(&a1).await.unwrap();

        let shared = db1
            .create_shared_album("宝宝成长", None, 1_700_000_200_000)
            .await
            .unwrap();
        db1.add_album_items(
            &shared.album_id,
            &[a1.hash.clone(), missing_hash.clone()],
            None,
            1_700_000_201_000,
        )
        .await
        .unwrap();

        let snap = db1.export_albums_snapshot().await.unwrap();
        assert_eq!(snap.schema_ver, ALBUMS_SNAPSHOT_SCHEMA_VER);
        assert_eq!(snap.albums_rev, 2);
        assert_eq!(snap.albums.len(), 1);
        assert_eq!(snap.albums[0].items.len(), 2);

        // 全新空库（例如删掉 index.sqlite 后新建）导入快照：包含暂不在 asset 表中的 missing_hash 也能恢复
        let db2 = Db::open_in_memory().await.unwrap();
        assert!(db2.import_albums_snapshot_if_empty(&snap).await.unwrap());
        assert_eq!(db2.albums_rev().await.unwrap(), 2);
        let albums = db2.list_albums().await.unwrap();
        assert_eq!(albums.len(), 1);
        assert_eq!(albums[0].name, "宝宝成长");
        assert_eq!(
            db2.list_album_items(&shared.album_id).await.unwrap().len(),
            2
        );

        // 非空库再次调用 import_albums_snapshot_if_empty 必须幂等跳过，不覆盖现有修改
        db2.rename_album(&shared.album_id, "宝宝成长 2026", 1_700_000_300_000)
            .await
            .unwrap();
        assert!(!db2.import_albums_snapshot_if_empty(&snap).await.unwrap());
        assert_eq!(
            db2.get_album(&shared.album_id).await.unwrap().unwrap().name,
            "宝宝成长 2026"
        );
    }

    #[tokio::test]
    async fn album_queries_fold_companion_mov_from_counts_cover_and_pages() {
        let db = Db::open_in_memory().await.unwrap();
        let primary = sample_asset(21, 1_700_000_500_000);
        let mut companion = sample_asset(22, 1_700_000_500_000);
        companion.media_type = "video/quicktime".into();
        companion.rel_path = "originals/dev/2026/07/IMG_021.MOV".into();
        let plain = sample_asset(23, 1_700_000_400_000);
        for a in [&primary, &companion, &plain] {
            db.insert_asset(a).await.unwrap();
        }
        db.upsert_asset_pair(&crate::AssetPair {
            pair_id: "live-album-fold".into(),
            pair_kind: PairKind::LivePhoto,
            primary_hash: primary.hash.clone(),
            companion_hash: companion.hash.clone(),
            src_device: vec![9u8; 32],
            created_at: 1_700_000_500_000,
        })
        .await
        .unwrap();

        let shared = db
            .create_shared_album("Live Fold", None, 1_700_000_600_000)
            .await
            .unwrap();
        // Put companion first so it would become cover_hash if companion folding were missing.
        db.add_album_items(
            &shared.album_id,
            &[
                companion.hash.clone(),
                primary.hash.clone(),
                plain.hash.clone(),
            ],
            None,
            1_700_000_601_000,
        )
        .await
        .unwrap();

        let (_, summaries) = db.list_albums_with_counts().await.unwrap();
        let summary = summaries
            .iter()
            .find(|s| s.album.album_id == shared.album_id)
            .unwrap();
        assert_eq!(
            summary.item_count, 2,
            "item_count must exclude companion MOV"
        );
        assert_ne!(
            summary.album.cover_hash.as_deref(),
            Some(companion.hash.as_slice()),
            "cover_hash must not select folded companion MOV"
        );

        let visible = db.list_album_assets(&shared.album_id).await.unwrap();
        assert_eq!(visible.len(), 2);
        assert!(visible.iter().all(|a| a.hash != companion.hash));

        let page1 = db
            .album_items_page(&shared.album_id, None, 1)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(page1.items.len(), 1);
        assert_eq!(page1.items[0].asset.hash, primary.hash);
        let page2 = db
            .album_items_page(&shared.album_id, page1.next_cursor.as_deref(), 10)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(page2.items.len(), 1);
        assert_eq!(page2.items[0].asset.hash, plain.hash);
        assert!(page2.next_cursor.is_none());
    }
}
