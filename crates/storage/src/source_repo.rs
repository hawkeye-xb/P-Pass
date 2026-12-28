//! 多来源交图登记本（`asset_source`）与 Live/Motion 配对底座（`asset_pair`，0016 / #2149）。
//!
//! 设计要点（方案 `docs/decisions/2026-11-30-013-m1-foundation.md` §1）：
//! - 物理占盘始终维持 `1x`（绝不创建硬链接或软链接）：不同设备上传相同 BLAKE3 `hash` 时，
//!   磁盘只保留 `asset.rel_path` 这一份原文件，`asset_source` 以 `(hash, src_device, rel_path)`
//!   记录各台设备的交图事实、原始文件名与来源相册线索；
//! - 若磁盘上确实存在多份同内容物理副本（如用户手动拷入），当主 `asset.rel_path` 被外部删除时，
//!   [`Db::promote_asset_path`] 在单事务内将存活路径晋升为新主路径，并将原挂在旧主路径上的
//!   其他设备逻辑来源记录无缝迁移至存活路径。

use std::collections::HashMap;

use sqlx::Row;

use crate::{album_repo::ensure_source_album_item_tx, Db, Result, StorageError};

/// 统一动态照片只读描述符，供 `daemon::query` 批量水合 `AssetMeta.motion_clip`（#2264 / M2.5 §3）。
///
/// 两种物理来源统一映射到相同结构：
/// - iPhone Live Photo（`asset_pair` + companion `.MOV`）：
///   `blob_hash = companion_hash`, `offset = 0`, `length = companion.bytes`, `kind = LivePhoto`
/// - Android Motion Photo（单文件 `asset.motion_*`）：
///   `blob_hash = primary_hash`, `offset = motion_offset`, `length = motion_bytes`, `kind = MotionPhoto`
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MotionClipInfo {
    pub blob_hash: Vec<u8>,
    pub offset: u64,
    pub length: u64,
    pub kind: PairKind,
}

/// 供 `AssetMeta` 批量回填的来源数量、Live/Motion 配对信息与统一动图区间。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AssetMetaExtra {
    pub source_count: Option<u32>,
    pub pair_id: Option<String>,
    pub pair_role: Option<String>,
    pub motion_clip: Option<MotionClipInfo>,
}

/// 携带主/伴随资产当前 `rel_path` 的配对行，供 `Reconcile` 判定伴随 `.MOV` 是否已被删/移。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AssetPairWithPaths {
    /// 每次位移更换，避免旧核验结果覆盖下一次移动。
    pub move_token: Option<String>,
    pub pair: AssetPair,
    pub primary_rel_path: String,
    pub companion_rel_path: String,
}

/// 一条设备交图或物理副本来源记录（映射 `asset_source` 表）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AssetSource {
    pub hash: Vec<u8>,
    pub rel_path: String,
    pub src_device: Vec<u8>,
    pub file_name: String,
    /// `'library'` | `'picked'` | `'folder'`。
    pub source_kind: String,
    pub source_album: Option<String>,
    pub added_at: i64,
}

/// Live Photo / Motion Photo 配对类型（映射 `asset_pair.pair_kind`）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PairKind {
    LivePhoto,
    MotionPhoto,
}

impl PairKind {
    pub fn as_str(self) -> &'static str {
        match self {
            PairKind::LivePhoto => "live_photo",
            PairKind::MotionPhoto => "motion_photo",
        }
    }

    pub fn parse(s: &str) -> Result<Self> {
        match s {
            "live_photo" => Ok(PairKind::LivePhoto),
            "motion_photo" => Ok(PairKind::MotionPhoto),
            other => Err(StorageError::InvalidEnum {
                field: "asset_pair.pair_kind",
                value: other.to_string(),
            }),
        }
    }
}

/// 一组主静图与伴随视频配对记录（映射 `asset_pair` 表）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AssetPair {
    pub pair_id: String,
    pub pair_kind: PairKind,
    pub primary_hash: Vec<u8>,
    pub companion_hash: Vec<u8>,
    pub src_device: Vec<u8>,
    pub created_at: i64,
}

fn source_from_row(r: &sqlx::sqlite::SqliteRow) -> AssetSource {
    AssetSource {
        hash: r.get("hash"),
        rel_path: r.get("rel_path"),
        src_device: r.get("src_device"),
        file_name: r.get("file_name"),
        source_kind: r.get("source_kind"),
        source_album: r.get("source_album"),
        added_at: r.get("added_at"),
    }
}

fn pair_from_row(r: &sqlx::sqlite::SqliteRow) -> Result<AssetPair> {
    let kind_str: String = r.get("pair_kind");
    Ok(AssetPair {
        pair_id: r.get("pair_id"),
        pair_kind: PairKind::parse(&kind_str)?,
        primary_hash: r.get("primary_hash"),
        companion_hash: r.get("companion_hash"),
        src_device: r.get("src_device"),
        created_at: r.get("created_at"),
    })
}

impl Db {
    /// 扫描磁盘（`rebuild` / `adopt_orphans`）时幂等登记一条物理路径记录，不覆盖已有业务来源字段。
    pub async fn upsert_asset_source(&self, s: &AssetSource) -> Result<()> {
        sqlx::query(
            "INSERT INTO asset_source (
                 hash, rel_path, src_device, file_name, source_kind, source_album, added_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
             ON CONFLICT(hash, src_device, rel_path) DO UPDATE
               SET source_album = COALESCE(asset_source.source_album, excluded.source_album)",
        )
        .bind(&s.hash)
        .bind(&s.rel_path)
        .bind(&s.src_device)
        .bind(&s.file_name)
        .bind(&s.source_kind)
        .bind(&s.source_album)
        .bind(s.added_at)
        .execute(self.pool())
        .await?;
        Ok(())
    }

    /// 真实设备交图（首张落盘或去重命中已有 `hash`）的原子登记：
    /// 单事务写入/更新 `asset_source`，若携带非空 `source_album`，同事务创建或复用
    /// `(src_device, source_album)` 对应的 `kind='source'` 相册并追加 `album_item`、推进 `albums_rev`。
    ///
    /// 返回 `Ok(true)` 表示本次事务修改了相册或相册条目（调用方随后应原子同步 `.ppf/albums.json`）。
    pub async fn record_source_delivery(&self, s: &AssetSource) -> Result<bool> {
        let mut tx = self.begin_immediate().await?;
        let albums_changed = record_source_delivery_tx(&mut tx, s).await?;
        tx.commit().await?;
        Ok(albums_changed)
    }

    /// 列出指定资产的全部设备来源与物理路径记录（按首次记录时间升序）。
    pub async fn list_asset_sources(&self, hash: &[u8]) -> Result<Vec<AssetSource>> {
        let rows = sqlx::query(
            "SELECT hash, rel_path, src_device, file_name, source_kind, source_album, added_at
             FROM asset_source
             WHERE hash = ?1
             ORDER BY added_at ASC, src_device ASC, rel_path ASC",
        )
        .bind(hash)
        .fetch_all(self.pool())
        .await?;
        Ok(rows.iter().map(source_from_row).collect())
    }

    /// 列出指定资产在 `asset_source` 中登记过的所有不重复 `rel_path`（供对账寻找存活副本）。
    pub async fn list_distinct_source_rel_paths(&self, hash: &[u8]) -> Result<Vec<String>> {
        let rows = sqlx::query(
            "SELECT rel_path
             FROM asset_source
             WHERE hash = ?1
             GROUP BY rel_path
             ORDER BY MIN(added_at) ASC, rel_path ASC",
        )
        .bind(hash)
        .fetch_all(self.pool())
        .await?;
        Ok(rows.iter().map(|r| r.get("rel_path")).collect())
    }

    /// 当旧主路径 `dead_rel_path` 失效（被删或库内移动）且确认 `survivor_rel_path` 存活时：
    /// 在单事务内先以 `WHERE hash = ?2 AND rel_path = ?3` 条件将 `asset.rel_path` 晋升为
    /// `survivor_rel_path`，仅当主路径仍等于 `dead_rel_path` 时才把挂在其下的逻辑设备来源迁移至
    /// `survivor_rel_path` 并清理失效路径记录（若并发调用已抢先改写主路径则返回 `Ok(0)`，绝不倒退覆盖）。
    pub async fn promote_asset_path(
        &self,
        hash: &[u8],
        dead_rel_path: &str,
        survivor_rel_path: &str,
    ) -> Result<u64> {
        let mut tx = self.begin_immediate().await?;
        let affected =
            promote_asset_path_tx(&mut tx, hash, dead_rel_path, survivor_rel_path).await?;
        if affected > 0 {
            tx.commit().await?;
        }
        Ok(affected)
    }

    /// 当主路径 `primary_rel_path` 存活，但某个次要物理副本路径 `dead_rel_path` 已被删除时，
    /// 将该次要路径上的设备来源归并到主路径并清理失效路径记录。
    pub async fn prune_dead_source_path(
        &self,
        hash: &[u8],
        dead_rel_path: &str,
        primary_rel_path: &str,
    ) -> Result<u64> {
        if dead_rel_path == primary_rel_path {
            return Ok(0);
        }
        let mut tx = self.begin_immediate().await?;
        sqlx::query(
            "INSERT INTO asset_source (
                 hash, rel_path, src_device, file_name, source_kind, source_album, added_at
             )
             SELECT hash, ?1, src_device, file_name, source_kind, source_album, added_at
             FROM asset_source
             WHERE hash = ?2 AND rel_path = ?3
             ON CONFLICT(hash, src_device, rel_path) DO UPDATE
               SET source_album = COALESCE(asset_source.source_album, excluded.source_album),
                   added_at = MIN(asset_source.added_at, excluded.added_at)",
        )
        .bind(primary_rel_path)
        .bind(hash)
        .bind(dead_rel_path)
        .execute(&mut *tx)
        .await?;

        let del = sqlx::query("DELETE FROM asset_source WHERE hash = ?1 AND rel_path = ?2")
            .bind(hash)
            .bind(dead_rel_path)
            .execute(&mut *tx)
            .await?;
        tx.commit().await?;
        Ok(del.rows_affected())
    }

    /// 幂等写入或更新一条 Live Photo / Motion Photo 配对关系。
    pub async fn upsert_asset_pair(&self, pair: &AssetPair) -> Result<()> {
        let mut tx = self.begin_immediate().await?;
        let _ = upsert_asset_pair_tx(&mut tx, pair).await?;
        tx.commit().await?;
        Ok(())
    }

    pub async fn get_pair_by_primary(&self, primary_hash: &[u8]) -> Result<Option<AssetPair>> {
        let row = sqlx::query(
            "SELECT pair_id, pair_kind, primary_hash, companion_hash, src_device, created_at
             FROM asset_pair
             WHERE primary_hash = ?1
             ORDER BY created_at ASC, pair_id ASC
             LIMIT 1",
        )
        .bind(primary_hash)
        .fetch_optional(self.pool())
        .await?;
        row.map(|r| pair_from_row(&r)).transpose()
    }

    pub async fn get_pair_by_companion(&self, companion_hash: &[u8]) -> Result<Option<AssetPair>> {
        let row = sqlx::query(
            "SELECT pair_id, pair_kind, primary_hash, companion_hash, src_device, created_at
             FROM asset_pair
             WHERE companion_hash = ?1
             ORDER BY created_at ASC, pair_id ASC
             LIMIT 1",
        )
        .bind(companion_hash)
        .fetch_optional(self.pool())
        .await?;
        row.map(|r| pair_from_row(&r)).transpose()
    }

    pub async fn delete_asset_pair(&self, pair_id: &str) -> Result<u64> {
        Ok(sqlx::query("DELETE FROM asset_pair WHERE pair_id = ?1")
            .bind(pair_id)
            .execute(self.pool())
            .await?
            .rows_affected())
    }

    pub async fn delete_pairs_for_hash(&self, hash: &[u8]) -> Result<u64> {
        Ok(
            sqlx::query("DELETE FROM asset_pair WHERE primary_hash = ?1 OR companion_hash = ?1")
                .bind(hash)
                .execute(self.pool())
                .await?
                .rows_affected(),
        )
    }

    pub async fn count_asset_pairs(&self) -> Result<i64> {
        Ok(sqlx::query_scalar("SELECT COUNT(*) FROM asset_pair")
            .fetch_one(self.pool())
            .await?)
    }

    pub async fn list_asset_pairs(&self) -> Result<Vec<AssetPair>> {
        let rows = sqlx::query(
            "SELECT pair_id, pair_kind, primary_hash, companion_hash, src_device, created_at
             FROM asset_pair
             ORDER BY created_at ASC, pair_id ASC",
        )
        .fetch_all(self.pool())
        .await?;
        rows.iter().map(pair_from_row).collect()
    }

    pub async fn list_asset_pairs_with_paths(&self) -> Result<Vec<AssetPairWithPaths>> {
        // 资产删除会级联删除配对；清理不再对应任何配对的延期标记。
        sqlx::query(
            "DELETE FROM library_meta WHERE key GLOB 'pair-move:*'
            AND NOT EXISTS (SELECT 1 FROM asset_pair WHERE pair_id = substr(library_meta.key, 11))",
        )
        .execute(self.pool())
        .await?;
        self.pairs_with_paths(None).await
    }

    pub async fn pairs_with_paths(&self, hash: Option<&[u8]>) -> Result<Vec<AssetPairWithPaths>> {
        let rows = sqlx::query(
            "SELECT ap.pair_id, ap.pair_kind, ap.primary_hash, ap.companion_hash,
                    ap.src_device, ap.created_at,
                    m.value AS move_token, p.rel_path AS primary_rel_path,
                    c.rel_path AS companion_rel_path
             FROM asset_pair ap
             INNER JOIN asset p ON p.hash = ap.primary_hash
             INNER JOIN asset c ON c.hash = ap.companion_hash
             LEFT JOIN library_meta m ON m.key = 'pair-move:' || ap.pair_id
             WHERE ?1 IS NULL OR ap.primary_hash=?1 OR ap.companion_hash=?1
             ORDER BY ap.created_at ASC, ap.pair_id ASC",
        )
        .bind(hash)
        .fetch_all(self.pool())
        .await?;
        rows.iter()
            .map(|r| {
                Ok(AssetPairWithPaths {
                    move_token: r.get("move_token"),
                    pair: pair_from_row(r)?,
                    primary_rel_path: r.get("primary_rel_path"),
                    companion_rel_path: r.get("companion_rel_path"),
                })
            })
            .collect()
    }

    /// 只应用本次探测对应的移动结果。新一次晋升会产生不同标记。
    pub async fn finish_pair_check(
        &self,
        snapshot: &AssetPairWithPaths,
        valid: bool,
    ) -> Result<bool> {
        if valid && snapshot.move_token.is_none() {
            return Ok(false);
        }
        let mut tx = self.begin_immediate().await?;
        let id = &snapshot.pair.pair_id;
        let current: Option<String> =
            sqlx::query_scalar("SELECT value FROM library_meta WHERE key='pair-move:' || ?")
                .bind(id)
                .fetch_optional(&mut *tx)
                .await?;
        if current != snapshot.move_token {
            return Ok(false);
        }
        let removed = if valid {
            false
        } else {
            sqlx::query(
                "DELETE FROM asset_pair WHERE pair_id=? AND primary_hash=? AND companion_hash=?",
            )
            .bind(id)
            .bind(&snapshot.pair.primary_hash)
            .bind(&snapshot.pair.companion_hash)
            .execute(&mut *tx)
            .await?
            .rows_affected()
                > 0
        };
        if current.is_some() {
            sqlx::query("DELETE FROM library_meta WHERE key='pair-move:' || ?")
                .bind(id)
                .execute(&mut *tx)
                .await?;
        }
        tx.commit().await?;
        Ok(removed)
    }

    /// 批量查询一组主资产对应的统一动态照片描述符 `MotionClipInfo`，供 `daemon::query`
    /// 直接水合 `AssetMeta.motion_clip`（避免 N+1 查询）：
    /// - `asset_pair` 命中的 Live Photo 映射到 `{ blob_hash: companion_hash, offset: 0, length: companion.bytes, kind: LivePhoto }`
    /// - 单文件 `asset.motion_*` 命中的 Motion Photo 映射到 `{ blob_hash: primary_hash, offset: motion_offset, length: motion_bytes, kind: MotionPhoto }`
    pub async fn motion_clips_for_assets(
        &self,
        hashes: &[Vec<u8>],
    ) -> Result<HashMap<Vec<u8>, MotionClipInfo>> {
        let mut out: HashMap<Vec<u8>, MotionClipInfo> = HashMap::new();
        if hashes.is_empty() {
            return Ok(out);
        }

        for chunk in hashes.chunks(200) {
            let mut pqb = sqlx::QueryBuilder::<sqlx::Sqlite>::new(
                "SELECT ap.primary_hash, ap.companion_hash, ap.pair_kind, comp.bytes AS companion_bytes
                 FROM asset_pair ap
                 INNER JOIN asset comp ON comp.hash = ap.companion_hash
                 WHERE ap.primary_hash IN (",
            );
            {
                let mut sep = pqb.separated(", ");
                for h in chunk {
                    sep.push_bind(h);
                }
            }
            pqb.push(") ORDER BY ap.created_at ASC, ap.pair_id ASC");
            let pair_rows = pqb.build().fetch_all(self.pool()).await?;
            for r in pair_rows {
                let primary_hash: Vec<u8> = r.get("primary_hash");
                if out.contains_key(&primary_hash) {
                    continue;
                }
                let companion_bytes: i64 = r.get("companion_bytes");
                if companion_bytes <= 0 {
                    continue;
                }
                let companion_hash: Vec<u8> = r.get("companion_hash");
                let kind_str: String = r.get("pair_kind");
                out.insert(
                    primary_hash,
                    MotionClipInfo {
                        blob_hash: companion_hash,
                        offset: 0,
                        length: companion_bytes as u64,
                        kind: PairKind::parse(&kind_str)?,
                    },
                );
            }

            let mut mqb = sqlx::QueryBuilder::<sqlx::Sqlite>::new(
                "SELECT hash, bytes, motion_offset, motion_bytes, motion_kind
                 FROM asset
                 WHERE motion_offset IS NOT NULL
                   AND motion_bytes IS NOT NULL
                   AND motion_kind IS NOT NULL
                   AND hash IN (",
            );
            {
                let mut sep = mqb.separated(", ");
                for h in chunk {
                    sep.push_bind(h);
                }
            }
            mqb.push(")");
            let motion_rows = mqb.build().fetch_all(self.pool()).await?;
            for r in motion_rows {
                let hash: Vec<u8> = r.get("hash");
                if out.contains_key(&hash) {
                    continue;
                }
                let total_bytes: i64 = r.get("bytes");
                let off: i64 = r.get("motion_offset");
                let len: i64 = r.get("motion_bytes");
                let kind_str: String = r.get("motion_kind");
                if off <= 0 || len <= 0 || total_bytes <= 0 {
                    continue;
                }
                let Some(end) = off.checked_add(len) else {
                    continue;
                };
                if end > total_bytes {
                    continue;
                }
                out.insert(
                    hash.clone(),
                    MotionClipInfo {
                        blob_hash: hash,
                        offset: off as u64,
                        length: len as u64,
                        kind: PairKind::parse(&kind_str)?,
                    },
                );
            }
        }

        Ok(out)
    }

    /// 批量查询一组资产的 `source_count`（`asset_source` 不同 `src_device` 数）、
    /// `pair_id` / `pair_role`（`asset_pair` 主/伴随角色）与 `motion_clip`，避免时间线页 N+1 查询。
    pub async fn asset_meta_extras(
        &self,
        hashes: &[Vec<u8>],
    ) -> Result<HashMap<Vec<u8>, AssetMetaExtra>> {
        let mut out: HashMap<Vec<u8>, AssetMetaExtra> = HashMap::new();
        if hashes.is_empty() {
            return Ok(out);
        }

        // 每批最多 200 个参数，远低于 SQLite SQLITE_MAX_VARIABLE_NUMBER (999)。
        for chunk in hashes.chunks(200) {
            let mut qb = sqlx::QueryBuilder::<sqlx::Sqlite>::new(
                "SELECT hash, COUNT(DISTINCT src_device) AS cnt FROM asset_source WHERE hash IN (",
            );
            {
                let mut sep = qb.separated(", ");
                for h in chunk {
                    sep.push_bind(h);
                }
            }
            qb.push(") GROUP BY hash");
            let rows = qb.build().fetch_all(self.pool()).await?;
            for r in rows {
                let hash: Vec<u8> = r.get("hash");
                let cnt: i64 = r.get("cnt");
                if cnt > 0 {
                    out.entry(hash).or_default().source_count = u32::try_from(cnt).ok();
                }
            }

            let mut pqb = sqlx::QueryBuilder::<sqlx::Sqlite>::new(
                "SELECT pair_id, primary_hash, companion_hash FROM asset_pair WHERE primary_hash IN (",
            );
            {
                let mut sep = pqb.separated(", ");
                for h in chunk {
                    sep.push_bind(h);
                }
            }
            pqb.push(") OR companion_hash IN (");
            {
                let mut sep = pqb.separated(", ");
                for h in chunk {
                    sep.push_bind(h);
                }
            }
            pqb.push(") ORDER BY created_at ASC, pair_id ASC");
            let pair_rows = pqb.build().fetch_all(self.pool()).await?;
            for r in pair_rows {
                let pair_id: String = r.get("pair_id");
                let primary_hash: Vec<u8> = r.get("primary_hash");
                let companion_hash: Vec<u8> = r.get("companion_hash");
                for (hash, role) in [(primary_hash, "primary"), (companion_hash, "companion")] {
                    if chunk.contains(&hash) {
                        let entry = out.entry(hash).or_default();
                        if entry.pair_id.is_none() {
                            entry.pair_id = Some(pair_id.clone());
                            entry.pair_role = Some(role.to_owned());
                        }
                    }
                }
            }
        }

        let clips = self.motion_clips_for_assets(hashes).await?;
        for (hash, clip) in clips {
            out.entry(hash).or_default().motion_clip = Some(clip);
        }

        Ok(out)
    }
}

/// 在调用方持有的写事务内幂等写入或更新 `asset_pair`（供去重快路单事务原子绑定）。
/// 返回 `Ok(true)` 表示本次事务新增或变更了配对关系。
pub(crate) async fn upsert_asset_pair_tx(
    tx: &mut sqlx::Transaction<'_, sqlx::Sqlite>,
    pair: &AssetPair,
) -> Result<bool> {
    let existing: Option<(String,)> = sqlx::query_as(
        "SELECT pair_kind FROM asset_pair WHERE primary_hash = ?1 AND companion_hash = ?2 LIMIT 1",
    )
    .bind(&pair.primary_hash)
    .bind(&pair.companion_hash)
    .fetch_optional(&mut **tx)
    .await?;
    let already_same = existing
        .as_ref()
        .is_some_and(|(kind,)| kind == pair.pair_kind.as_str());

    sqlx::query(
        "INSERT INTO asset_pair (
             pair_id, pair_kind, primary_hash, companion_hash, src_device, created_at
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
         ON CONFLICT(primary_hash, companion_hash) DO UPDATE
           SET pair_kind = excluded.pair_kind,
               src_device = excluded.src_device",
    )
    .bind(&pair.pair_id)
    .bind(pair.pair_kind.as_str())
    .bind(&pair.primary_hash)
    .bind(&pair.companion_hash)
    .bind(&pair.src_device)
    .bind(pair.created_at)
    .execute(&mut **tx)
    .await?;
    if existing.is_none() {
        sqlx::query("DELETE FROM library_meta WHERE key='pair-move:' || ?")
            .bind(&pair.pair_id)
            .execute(&mut **tx)
            .await?;
    }
    Ok(!already_same)
}

pub(crate) async fn record_source_delivery_tx(
    tx: &mut sqlx::Transaction<'_, sqlx::Sqlite>,
    s: &AssetSource,
) -> Result<bool> {
    let normalized_album = s
        .source_album
        .as_deref()
        .map(str::trim)
        .filter(|k| !k.is_empty());

    sqlx::query(
        "INSERT INTO asset_source (
             hash, rel_path, src_device, file_name, source_kind, source_album, added_at
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
         ON CONFLICT(hash, src_device, rel_path) DO UPDATE
           SET file_name = excluded.file_name,
               source_kind = excluded.source_kind,
               source_album = COALESCE(excluded.source_album, asset_source.source_album),
               added_at = MIN(asset_source.added_at, excluded.added_at)",
    )
    .bind(&s.hash)
    .bind(&s.rel_path)
    .bind(&s.src_device)
    .bind(&s.file_name)
    .bind(&s.source_kind)
    .bind(normalized_album)
    .bind(s.added_at)
    .execute(&mut **tx)
    .await?;

    if let Some(album_key) = normalized_album {
        ensure_source_album_item_tx(tx, &s.src_device, album_key, &s.hash, s.added_at).await
    } else {
        Ok(false)
    }
}

pub(crate) async fn promote_asset_path_tx(
    tx: &mut sqlx::Transaction<'_, sqlx::Sqlite>,
    hash: &[u8],
    dead_rel_path: &str,
    survivor_rel_path: &str,
) -> Result<u64> {
    let res = sqlx::query("UPDATE asset SET rel_path = ?1 WHERE hash = ?2 AND rel_path = ?3")
        .bind(survivor_rel_path)
        .bind(hash)
        .bind(dead_rel_path)
        .execute(&mut **tx)
        .await?;
    let affected = res.rows_affected();
    if affected > 0 && dead_rel_path != survivor_rel_path {
        // 路径和配对待核验状态一起生效，跨进程重启也不会忘记单侧移动。
        sqlx::query(
            "INSERT OR REPLACE INTO library_meta(key,value)
            SELECT 'pair-move:' || pair_id, hex(randomblob(16)) FROM asset_pair
            WHERE pair_kind='live_photo' AND (primary_hash=?1 OR companion_hash=?1)",
        )
        .bind(hash)
        .execute(&mut **tx)
        .await?;
        sqlx::query(
            "INSERT INTO asset_source (
                 hash, rel_path, src_device, file_name, source_kind, source_album, added_at
             )
             SELECT hash, ?1, src_device, file_name, source_kind, source_album, added_at
             FROM asset_source
             WHERE hash = ?2 AND rel_path = ?3
             ON CONFLICT(hash, src_device, rel_path) DO UPDATE
               SET source_album = COALESCE(asset_source.source_album, excluded.source_album),
                   added_at = MIN(asset_source.added_at, excluded.added_at)",
        )
        .bind(survivor_rel_path)
        .bind(hash)
        .bind(dead_rel_path)
        .execute(&mut **tx)
        .await?;

        sqlx::query("DELETE FROM asset_source WHERE hash = ?1 AND rel_path = ?2")
            .bind(hash)
            .bind(dead_rel_path)
            .execute(&mut **tx)
            .await?;
    }
    Ok(affected)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{AlbumKind, Asset};

    fn make_asset(n: u8, rel_path: &str, dev: u8) -> Asset {
        let mut hash = vec![0u8; 32];
        hash[0] = n;
        Asset {
            hash,
            rel_path: rel_path.into(),
            media_type: "image/jpeg".into(),
            bytes: 4096,
            taken_at: Some(1_700_000_000_000),
            width: Some(3024),
            height: Some(4032),
            src_device: vec![dev; 32],
            added_at: 1_700_000_000_000,
            thumb_state: 0,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        }
    }

    #[tokio::test]
    async fn duplicate_delivery_records_multiple_devices_and_source_albums_atomically() {
        let db = Db::open_in_memory().await.unwrap();
        let a = make_asset(1, "originals/aabbccdd/2026/11/IMG_0001.jpg", 0x11);
        db.insert_asset(&a).await.unwrap();

        // 设备 A 首次上传（普通图库，无来源相册）
        let changed_a = db
            .record_source_delivery(&AssetSource {
                hash: a.hash.clone(),
                rel_path: a.rel_path.clone(),
                src_device: vec![0x11; 32],
                file_name: "IMG_0001.jpg".into(),
                source_kind: "library".into(),
                source_album: None,
                added_at: 100,
            })
            .await
            .unwrap();
        assert!(!changed_a, "无 source_album 不得产生相册变更");
        assert_eq!(db.albums_rev().await.unwrap(), 0);

        // 设备 B 上传相同 hash（去重命中，物理路径仍指主 rel_path，但携带来源相册「京都秋日」）
        let changed_b = db
            .record_source_delivery(&AssetSource {
                hash: a.hash.clone(),
                rel_path: a.rel_path.clone(),
                src_device: vec![0x22; 32],
                file_name: "DSC_9981.jpg".into(),
                source_kind: "folder".into(),
                source_album: Some("京都秋日".into()),
                added_at: 200,
            })
            .await
            .unwrap();
        assert!(
            changed_b,
            "首次为 (dev B, 京都秋日) 建来源相册应推进 albums_rev"
        );
        assert_eq!(db.albums_rev().await.unwrap(), 1);

        // 重复重放同一条交图记录必须完全幂等（不新建重复相册，也不递增 albums_rev）
        let replay = db
            .record_source_delivery(&AssetSource {
                hash: a.hash.clone(),
                rel_path: a.rel_path.clone(),
                src_device: vec![0x22; 32],
                file_name: "DSC_9981.jpg".into(),
                source_kind: "folder".into(),
                source_album: Some("京都秋日".into()),
                added_at: 250,
            })
            .await
            .unwrap();
        assert!(!replay);
        assert_eq!(db.albums_rev().await.unwrap(), 1);

        // asset 表仍只有 1 行（1x），asset_source 记录了 A 与 B 两台设备的来源事实
        assert_eq!(db.count_assets().await.unwrap(), 1);
        let sources = db.list_asset_sources(&a.hash).await.unwrap();
        assert_eq!(sources.len(), 2);
        assert_eq!(sources[0].src_device, vec![0x11; 32]);
        assert_eq!(sources[1].src_device, vec![0x22; 32]);
        assert_eq!(sources[1].source_album.as_deref(), Some("京都秋日"));

        let albums = db.list_albums().await.unwrap();
        assert_eq!(albums.len(), 1);
        assert_eq!(albums[0].kind, AlbumKind::Source);
        assert_eq!(albums[0].owner_device.as_deref(), Some(&[0x22u8; 32][..]));
        assert_eq!(albums[0].source_key.as_deref(), Some("京都秋日"));
        let visible = db.list_album_assets(&albums[0].album_id).await.unwrap();
        assert_eq!(visible.len(), 1);
        assert_eq!(visible[0].hash, a.hash);
    }

    #[tokio::test]
    async fn promote_asset_path_migrates_logical_sources_from_dead_primary() {
        let db = Db::open_in_memory().await.unwrap();
        let primary = "originals/dev1/2026/11/a.jpg";
        let backup_copy = "originals/manual-copy/a_copy.jpg";
        let a = make_asset(2, primary, 0x11);
        db.insert_asset(&a).await.unwrap();

        // 设备 0x11 与去重命中的设备 0x22 都挂在原主路径 primary 下；
        // 同时用户在磁盘另一个目录手动拷了一份同内容物理副本 backup_copy（设备 0x99 本机收编）。
        db.record_source_delivery(&AssetSource {
            hash: a.hash.clone(),
            rel_path: primary.into(),
            src_device: vec![0x11; 32],
            file_name: "a.jpg".into(),
            source_kind: "library".into(),
            source_album: None,
            added_at: 100,
        })
        .await
        .unwrap();
        db.record_source_delivery(&AssetSource {
            hash: a.hash.clone(),
            rel_path: primary.into(),
            src_device: vec![0x22; 32],
            file_name: "from_mom.jpg".into(),
            source_kind: "picked".into(),
            source_album: Some("家庭精选".into()),
            added_at: 150,
        })
        .await
        .unwrap();
        db.upsert_asset_source(&AssetSource {
            hash: a.hash.clone(),
            rel_path: backup_copy.into(),
            src_device: vec![0x99; 32],
            file_name: "a_copy.jpg".into(),
            source_kind: "library".into(),
            source_album: None,
            added_at: 200,
        })
        .await
        .unwrap();

        // 原主路径被删，晋升 backup_copy 为新主路径
        let updated = db
            .promote_asset_path(&a.hash, primary, backup_copy)
            .await
            .unwrap();
        assert_eq!(updated, 1);

        let after = db.get_asset(&a.hash).await.unwrap().unwrap();
        assert_eq!(after.rel_path, backup_copy);

        // 挂在旧路径上的 0x11 和 0x22 逻辑来源全部迁移到了新存活路径，且无任何残留死路径
        let sources = db.list_asset_sources(&a.hash).await.unwrap();
        assert_eq!(sources.len(), 3);
        assert!(sources.iter().all(|s| s.rel_path == backup_copy));
        assert!(sources.iter().any(
            |s| s.src_device == vec![0x22; 32] && s.source_album.as_deref() == Some("家庭精选")
        ));
    }

    #[tokio::test]
    async fn asset_pair_cascades_when_either_asset_is_deleted() {
        let db = Db::open_in_memory().await.unwrap();
        let still = make_asset(10, "originals/dev/IMG_0010.HEIC", 0x11);
        let mut video = make_asset(11, "originals/dev/IMG_0010.MOV", 0x11);
        video.media_type = "video/quicktime".into();
        video.duration_ms = Some(1800);
        db.insert_asset(&still).await.unwrap();
        db.insert_asset(&video).await.unwrap();

        let pair = AssetPair {
            pair_id: "pair-0010".into(),
            pair_kind: PairKind::LivePhoto,
            primary_hash: still.hash.clone(),
            companion_hash: video.hash.clone(),
            src_device: vec![0x11; 32],
            created_at: 500,
        };
        db.upsert_asset_pair(&pair).await.unwrap();
        assert_eq!(
            db.get_pair_by_primary(&still.hash).await.unwrap(),
            Some(pair.clone())
        );
        assert_eq!(
            db.get_pair_by_companion(&video.hash).await.unwrap(),
            Some(pair)
        );

        // 删除伴随视频后，配对关系随 ON DELETE CASCADE 自动解除
        db.delete_asset(&video.hash).await.unwrap();
        assert_eq!(db.get_pair_by_primary(&still.hash).await.unwrap(), None);
    }

    #[tokio::test]
    async fn stale_promote_asset_path_never_overwrites_newer_primary_or_sources() {
        let db = Db::open_in_memory().await.unwrap();
        let old_primary = "originals/dev1/2026/11/old.jpg";
        let newer_primary = "originals/dev1/2026/11/newer.jpg";
        let stale_cand = "originals/dev1/2026/11/stale_cand.jpg";
        let a = make_asset(20, old_primary, 0x11);
        db.insert_asset(&a).await.unwrap();
        db.record_source_delivery(&AssetSource {
            hash: a.hash.clone(),
            rel_path: old_primary.into(),
            src_device: vec![0x11; 32],
            file_name: "old.jpg".into(),
            source_kind: "library".into(),
            source_album: Some("旅行".into()),
            added_at: 100,
        })
        .await
        .unwrap();

        assert_eq!(
            db.promote_asset_path(&a.hash, old_primary, newer_primary)
                .await
                .unwrap(),
            1
        );
        // 迟到的旧对账拿着已过期的 `old_primary` 试图晋升 `stale_cand`，必须因主路径不匹配返回 0：
        assert_eq!(
            db.promote_asset_path(&a.hash, old_primary, stale_cand)
                .await
                .unwrap(),
            0
        );
        assert_eq!(
            db.get_asset(&a.hash).await.unwrap().unwrap().rel_path,
            newer_primary
        );
        let sources = db.list_asset_sources(&a.hash).await.unwrap();
        assert_eq!(sources.len(), 1);
        assert_eq!(sources[0].rel_path, newer_primary);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn concurrent_update_asset_rel_path_moves_sources_atomically() {
        let dir = tempfile::tempdir().unwrap();
        let db = Db::open(&dir.path().join("index.sqlite")).await.unwrap();
        let start = "originals/p0.jpg";
        let a = make_asset(21, start, 0x11);
        db.insert_asset(&a).await.unwrap();
        db.record_source_delivery(&AssetSource {
            hash: a.hash.clone(),
            rel_path: start.into(),
            src_device: vec![0x11; 32],
            file_name: "p0.jpg".into(),
            source_kind: "library".into(),
            source_album: Some("家庭".into()),
            added_at: 100,
        })
        .await
        .unwrap();

        let mut handles = Vec::new();
        for idx in 1..=8 {
            let db_c = db.clone();
            let h = a.hash.clone();
            handles.push(tokio::spawn(async move {
                db_c.update_asset_rel_path(&h, &format!("originals/p{idx}.jpg"))
                    .await
                    .unwrap()
            }));
        }
        for h in handles {
            assert_eq!(h.await.unwrap(), 1);
        }

        let final_rel = db.get_asset(&a.hash).await.unwrap().unwrap().rel_path;
        let sources = db.list_asset_sources(&a.hash).await.unwrap();
        assert_eq!(sources.len(), 1, "并发改路径绝不能留下旧路径残影");
        assert_eq!(sources[0].rel_path, final_rel);
        db.close().await;
    }

    #[tokio::test]
    async fn motion_clips_for_assets_hydrates_live_photo_and_motion_photo_in_batch() {
        let db = Db::open_in_memory().await.unwrap();

        // 1. iPhone Live Photo（asset_pair）
        let live_still = make_asset(30, "originals/dev/IMG_1030.HEIC", 0x11);
        let mut live_mov = make_asset(31, "originals/dev/IMG_1030.MOV", 0x11);
        live_mov.media_type = "video/quicktime".into();
        live_mov.bytes = 123_456;
        db.insert_asset(&live_still).await.unwrap();
        db.insert_asset(&live_mov).await.unwrap();
        db.upsert_asset_pair(&AssetPair {
            pair_id: "live-30".into(),
            pair_kind: PairKind::LivePhoto,
            primary_hash: live_still.hash.clone(),
            companion_hash: live_mov.hash.clone(),
            src_device: vec![0x11; 32],
            created_at: 100,
        })
        .await
        .unwrap();

        // 2. Android Motion Photo（单文件内嵌偏移）
        let mut android_mp = make_asset(32, "originals/dev/MVIMG_1032.jpg", 0x22);
        android_mp.bytes = 50_000;
        db.insert_asset_with_motion(
            &android_mp,
            Some(&crate::AssetMotion {
                offset: 30_000,
                bytes: 20_000,
                kind: PairKind::MotionPhoto,
            }),
        )
        .await
        .unwrap();

        // 3. 普通静图 + 越界异常行（offset + bytes > file_size 时必须忽略，不出假 MotionClip）
        let plain = make_asset(33, "originals/dev/IMG_1033.jpg", 0x22);
        db.insert_asset(&plain).await.unwrap();
        let mut corrupt = make_asset(34, "originals/dev/CORRUPT.jpg", 0x22);
        corrupt.bytes = 1000;
        db.insert_asset_with_motion(
            &corrupt,
            Some(&crate::AssetMotion {
                offset: 800,
                bytes: 400,
                kind: PairKind::MotionPhoto,
            }),
        )
        .await
        .unwrap();

        let hashes = vec![
            live_still.hash.clone(),
            live_mov.hash.clone(),
            android_mp.hash.clone(),
            plain.hash.clone(),
            corrupt.hash.clone(),
        ];
        let clips = db.motion_clips_for_assets(&hashes).await.unwrap();
        assert_eq!(
            clips.get(&live_still.hash),
            Some(&MotionClipInfo {
                blob_hash: live_mov.hash.clone(),
                offset: 0,
                length: 123_456,
                kind: PairKind::LivePhoto,
            })
        );
        assert_eq!(clips.get(&live_mov.hash), None);
        assert_eq!(
            clips.get(&android_mp.hash),
            Some(&MotionClipInfo {
                blob_hash: android_mp.hash.clone(),
                offset: 30_000,
                length: 20_000,
                kind: PairKind::MotionPhoto,
            })
        );
        assert_eq!(clips.get(&plain.hash), None);
        assert_eq!(clips.get(&corrupt.hash), None);

        let extras = db.asset_meta_extras(&hashes).await.unwrap();
        assert_eq!(
            extras
                .get(&live_still.hash)
                .and_then(|e| e.motion_clip.as_ref()),
            clips.get(&live_still.hash)
        );
        assert_eq!(
            extras
                .get(&android_mp.hash)
                .and_then(|e| e.motion_clip.as_ref()),
            clips.get(&android_mp.hash)
        );
        assert_eq!(
            extras
                .get(&live_mov.hash)
                .and_then(|e| e.pair_role.as_deref()),
            Some("companion")
        );
        assert_eq!(
            extras
                .get(&live_mov.hash)
                .and_then(|e| e.motion_clip.as_ref()),
            None
        );
    }
}
