//! Asset repository: insert/get + cursor-paged timeline.

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use sqlx::Row;

use crate::{Db, PairKind, Result, StorageError};

/// 单文件内嵌动态照片的 MP4 字节区间元数据（映射 `asset` 表 `0017` 新增三列）。
/// 严格维持 1x 占盘，绝不在磁盘拆出第二份 MP4。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AssetMotion {
    pub offset: u64,
    pub bytes: u64,
    pub kind: PairKind,
}

/// One indexed photo/video. Mirrors the `asset` table (§5 v1.1).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Asset {
    /// BLAKE3 content hash, 32 bytes (same domain as iroh-blobs).
    pub hash: Vec<u8>,
    /// Path relative to the library root, e.g. `originals/dev/2026/07/x.heic`.
    pub rel_path: String,
    pub media_type: String,
    pub bytes: i64,
    /// EXIF capture time, mtime fallback (unix ms). The timeline key.
    /// T-011's ingest always sets it; `None` only for degenerate rows.
    pub taken_at: Option<i64>,
    pub width: Option<i64>,
    pub height: Option<i64>,
    /// Uploader NodeId (32 bytes).
    pub src_device: Vec<u8>,
    pub added_at: i64,
    /// 0 = pending, 1 = done, 2 = failed (placeholder thumb served).
    pub thumb_state: i64,
    /// 视频毫秒时长；静态图片或待回填行可为 `None`（0016 / #2149）。
    pub duration_ms: Option<i64>,
    /// 约 25–32 字节 ThumbHash 占位码；待回填行可为 `None`（0016 / #2149）。
    pub thumbhash: Option<Vec<u8>>,
    /// 元数据回填状态：0 = pending, 1 = done, 2 = failed（与 `thumb_state` 解耦，0016）。
    pub meta_state: i64,
}

/// One timeline page, newest first.
#[derive(Debug)]
pub struct TimelinePage {
    pub assets: Vec<Asset>,
    /// Pass back to `timeline_page` for the next page; `None` = no more.
    pub next_cursor: Option<String>,
}

/// Optional media kind filter for timeline queries.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TimelineMediaKind {
    Photo,
    Video,
}

/// Optional filter predicates applied to [`Db::timeline_page_filtered`].
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TimelineFilter {
    /// 32-byte NodeId; matches `asset.src_device` or any row in `asset_source`.
    pub device_id: Option<Vec<u8>>,
    /// Virtual album ID; matches rows present in `album_item`.
    pub album_id: Option<String>,
    /// `"photo"` vs `"video"` media kind filter.
    pub media_kind: Option<TimelineMediaKind>,
}

/// One backup-activity batch (T-090 `activity.list`): a run of assets
/// from one device whose arrival times never gap past the window.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActivityBatch {
    /// Uploader NodeId (32 bytes).
    pub node_id: Vec<u8>,
    /// Device display name; `None` when the uploader is not (or no
    /// longer) in the device roster.
    pub name: Option<String>,
    /// Batch timestamp = newest `added_at` inside the batch (unix ms).
    pub at: i64,
    pub asset_count: i64,
}

impl Db {
    /// Insert a new asset row. Duplicate hash is an error — dedup decisions
    /// (T-011) check `get_asset` first; a violation here means a logic bug.
    pub async fn insert_asset(&self, a: &Asset) -> Result<()> {
        self.insert_asset_with_motion(a, None).await
    }

    /// 插入资产行并可选写入 `0017` 动态照片字节区间（`motion_offset` / `motion_bytes` / `motion_kind`）。
    pub async fn insert_asset_with_motion(
        &self,
        a: &Asset,
        motion: Option<&AssetMotion>,
    ) -> Result<()> {
        let (motion_offset, motion_bytes, motion_kind) = validate_asset_motion(motion)?;
        sqlx::query(
            "INSERT INTO asset (
                 hash, rel_path, media_type, bytes, taken_at, width, height,
                 src_device, added_at, thumb_state, duration_ms, thumbhash, meta_state,
                 motion_offset, motion_bytes, motion_kind
             ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        )
        .bind(&a.hash)
        .bind(&a.rel_path)
        .bind(&a.media_type)
        .bind(a.bytes)
        .bind(a.taken_at)
        .bind(a.width)
        .bind(a.height)
        .bind(&a.src_device)
        .bind(a.added_at)
        .bind(a.thumb_state)
        .bind(a.duration_ms)
        .bind(&a.thumbhash)
        .bind(a.meta_state)
        .bind(motion_offset)
        .bind(motion_bytes)
        .bind(motion_kind)
        .execute(self.pool())
        .await?;
        Ok(())
    }

    /// 写入或清空资产的 `0017` 动态照片三列（`None` 清回 `NULL`）。返回受影响行数。
    pub async fn set_asset_motion(&self, hash: &[u8], motion: Option<&AssetMotion>) -> Result<u64> {
        let (motion_offset, motion_bytes, motion_kind) = validate_asset_motion(motion)?;
        let res = sqlx::query(
            "UPDATE asset
             SET motion_offset = ?1,
                 motion_bytes = ?2,
                 motion_kind = ?3
             WHERE hash = ?4",
        )
        .bind(motion_offset)
        .bind(motion_bytes)
        .bind(motion_kind)
        .bind(hash)
        .execute(self.pool())
        .await?;
        Ok(res.rows_affected())
    }

    /// 读取资产的 `0017` 动态照片三列；任一列为 `NULL` 或非正整数时返回 `None`。
    pub async fn get_asset_motion(&self, hash: &[u8]) -> Result<Option<AssetMotion>> {
        let row = sqlx::query(
            "SELECT motion_offset, motion_bytes, motion_kind
             FROM asset WHERE hash = ?1",
        )
        .bind(hash)
        .fetch_optional(self.pool())
        .await?;
        let Some(row) = row else {
            return Ok(None);
        };
        let off: Option<i64> = row.get("motion_offset");
        let len: Option<i64> = row.get("motion_bytes");
        let kind: Option<String> = row.get("motion_kind");
        match (off, len, kind) {
            (Some(o), Some(l), Some(k)) if o > 0 && l > 0 => Ok(Some(AssetMotion {
                offset: o as u64,
                bytes: l as u64,
                kind: PairKind::parse(&k)?,
            })),
            _ => Ok(None),
        }
    }

    /// 列出指定目录（精确一层子文件，不递归子目录）内的资产，用于同目录同词干 Live Photo 配对。
    pub async fn list_assets_in_dir(&self, dir_rel: &str) -> Result<Vec<Asset>> {
        let dir_rel = dir_rel.trim_end_matches('/');
        let escaped = escape_like(dir_rel);
        let rows = if dir_rel.is_empty() {
            sqlx::query(
                "SELECT hash, rel_path, media_type, bytes, taken_at, width, height,
                        src_device, added_at, thumb_state,
                        duration_ms, thumbhash, meta_state
                 FROM asset
                 WHERE rel_path NOT LIKE '%/%'
                 ORDER BY rel_path ASC",
            )
            .fetch_all(self.pool())
            .await?
        } else {
            let direct = format!("{escaped}/%");
            let nested = format!("{escaped}/%/%");
            sqlx::query(
                "SELECT hash, rel_path, media_type, bytes, taken_at, width, height,
                        src_device, added_at, thumb_state,
                        duration_ms, thumbhash, meta_state
                 FROM asset
                 WHERE rel_path LIKE ?1 ESCAPE '\\'
                   AND rel_path NOT LIKE ?2 ESCAPE '\\'
                 ORDER BY rel_path ASC",
            )
            .bind(direct)
            .bind(nested)
            .fetch_all(self.pool())
            .await?
        };
        Ok(rows
            .iter()
            .map(asset_from_row)
            .filter(|a| {
                let parent = a.rel_path.rsplit_once('/').map_or("", |(d, _)| d);
                parent == dir_rel
            })
            .collect())
    }

    /// Wipe every asset row. Only the index rebuild (T-012, ADR-006) may
    /// call this — the table is derived data, re-scannable from `originals/`.
    pub async fn clear_assets(&self) -> Result<u64> {
        let done = sqlx::query("DELETE FROM asset")
            .execute(self.pool())
            .await?;
        Ok(done.rows_affected())
    }

    /// All (hash, rel_path) pairs — SYNC-01 启动对账的数据源：磁盘 ↔ 索引
    /// diff 靠它枚举索引侧全集（不需要完整 Asset，省内存）。
    pub async fn list_asset_paths(&self) -> Result<Vec<(Vec<u8>, String)>> {
        let rows = sqlx::query("SELECT hash, rel_path FROM asset")
            .fetch_all(self.pool())
            .await?;
        Ok(rows
            .iter()
            .map(|r| (r.get("hash"), r.get("rel_path")))
            .collect())
    }

    /// 供 `rebuild` 回退配对使用的轻量全量资产摘要 `(hash, rel_path, media_type, src_device)`。
    pub async fn list_asset_pairing_candidates(
        &self,
    ) -> Result<Vec<(Vec<u8>, String, String, Vec<u8>)>> {
        let rows = sqlx::query(
            "SELECT hash, rel_path, media_type, src_device FROM asset ORDER BY rel_path ASC",
        )
        .fetch_all(self.pool())
        .await?;
        Ok(rows
            .iter()
            .map(|r| {
                (
                    r.get("hash"),
                    r.get("rel_path"),
                    r.get("media_type"),
                    r.get("src_device"),
                )
            })
            .collect())
    }

    /// 列出 `motion_kind IS NULL` 的存量图片资产 `(hash, rel_path, media_type)`，供升级后首次 `adopt_orphans` 补扫 Android Motion Photo。
    pub async fn list_images_missing_motion(&self) -> Result<Vec<(Vec<u8>, String, String)>> {
        let rows = sqlx::query(
            "SELECT hash, rel_path, media_type FROM asset
             WHERE media_type LIKE 'image/%' AND motion_kind IS NULL
             ORDER BY rel_path ASC",
        )
        .fetch_all(self.pool())
        .await?;
        Ok(rows
            .iter()
            .map(|r| (r.get("hash"), r.get("rel_path"), r.get("media_type")))
            .collect())
    }

    /// (hash, rel_path) of rows whose stored MIME is neither `image/*` nor
    /// `video/*`, or is one of `also_non_media` — #1044 B3 存量清理的候选集
    /// （旧版 adopt/rebuild 把非媒体文件收成过 octet-stream 行，旧监听收过
    /// svg/ico）。是否真不是媒体由调用方按 `core_index::media_kind` 再判一次；
    /// 本层只做 MIME 筛选，排除哪些 MIME 是调用方的业务规则。
    pub async fn list_non_media_typed_assets(
        &self,
        also_non_media: &[&str],
    ) -> Result<Vec<(Vec<u8>, String)>> {
        let mut qb = sqlx::QueryBuilder::<sqlx::Sqlite>::new(
            "SELECT hash, rel_path FROM asset
             WHERE (media_type NOT LIKE 'image/%' AND media_type NOT LIKE 'video/%')",
        );
        if !also_non_media.is_empty() {
            qb.push(" OR media_type IN (");
            {
                let mut sep = qb.separated(", ");
                for m in also_non_media {
                    sep.push_bind(*m);
                }
            }
            qb.push(")");
        }
        let rows = qb.build().fetch_all(self.pool()).await?;
        Ok(rows
            .iter()
            .map(|r| (r.get("hash"), r.get("rel_path")))
            .collect())
    }

    /// (hash, rel_path) pairs whose rel_path lives under `prefix` —
    /// WATCH-01 局部对账（变化目录）数据源：只枚举受影响子树，不用
    /// 全量拉。`prefix` 按目录边界匹配（`originals/ab` 不误中
    /// `originals/abc`）。
    ///
    /// ⚠️ WATCH-02：`prefix` 尾部斜杠必须先剥掉。调用方用
    /// `format!("originals/{rel}")` 拼前缀，整棵子树被删时 `rel` 为空串
    /// → prefix = `"originals/"` → 拼出 `LIKE 'originals//%'` → 双斜杠
    /// 命中 0 行 → 删除方向静默失效（用户 Finder 清空 originals 后索引
    /// 一条不减）。剥斜杠让「目录边界」语义对根目录同样成立。
    pub async fn list_asset_paths_under(&self, prefix: &str) -> Result<Vec<(Vec<u8>, String)>> {
        let like = format!("{}/%", prefix.trim_end_matches('/'));
        let rows = sqlx::query("SELECT hash, rel_path FROM asset WHERE rel_path LIKE ?")
            .bind(like)
            .fetch_all(self.pool())
            .await?;
        Ok(rows
            .iter()
            .map(|r| (r.get("hash"), r.get("rel_path")))
            .collect())
    }

    /// 占着 `rel_path` 这个位置的那条资产的 hash（没有则 `None`）——
    /// 「一个路径只能被一条索引行占用」这条不变量的查询侧。
    ///
    /// 为什么需要它：`hash` 是主键、`rel_path` **没有唯一约束**。用户在
    /// Finder 里编辑一张我们收到的照片 → 内容变了 → hash 变了 → 在我们眼里
    /// 是另一张照片 → 插新行；而老行还指着同一个路径（文件存在，对账不会
    /// 清它）→ **同一个文件被两条行占着**，照片墙上出现两次，其中一张的
    /// 缩略图取不出来（thumb 按 hash 存）。
    pub async fn hash_at_rel_path(&self, rel_path: &str) -> Result<Option<Vec<u8>>> {
        let row: Option<(Vec<u8>,)> = sqlx::query_as("SELECT hash FROM asset WHERE rel_path = ?")
            .bind(rel_path)
            .fetch_optional(self.pool())
            .await?;
        Ok(row.map(|r| r.0))
    }

    /// 把一条资产重新指向新的 `rel_path` —— WATCH-03「库内移动」。
    /// 用户在 Finder 里把照片拖进自建目录属于重新分类，内容没变（hash
    /// 是身份），索引跟着走即可，绝不能删行让照片凭空消失；同时在单事务内将原主路径上的
    /// 设备来源记录同步迁移到新 `rel_path`（#2149）。
    /// 返回受影响行数（0 = 该 hash 不在索引里）。
    pub async fn update_asset_rel_path(&self, hash: &[u8], rel_path: &str) -> Result<u64> {
        let mut tx = self.begin_immediate().await?;
        let existing: Option<(String,)> =
            sqlx::query_as("SELECT rel_path FROM asset WHERE hash = ?")
                .bind(hash)
                .fetch_optional(&mut *tx)
                .await?;
        let Some((old_rel,)) = existing else {
            return Ok(0);
        };
        let affected =
            crate::source_repo::promote_asset_path_tx(&mut tx, hash, &old_rel, rel_path).await?;
        if affected > 0 {
            tx.commit().await?;
        }
        Ok(affected)
    }

    /// Remove one asset row — SYNC-01 外部删除对账（索引是派生数据，
    /// 磁盘文件没了，行就没有存在意义）。
    pub async fn delete_asset(&self, hash: &[u8]) -> Result<u64> {
        Ok(sqlx::query("DELETE FROM asset WHERE hash = ?")
            .bind(hash)
            .execute(self.pool())
            .await?
            .rows_affected())
    }

    /// Record the thumbnail pipeline's verdict for one asset
    /// (0 pending / 1 done / 2 failed-placeholder, T-013/T-033).
    /// #1044 B3：改正一条资产记录的 MIME（旧口径把 `.avi` 之类记成了
    /// octet-stream），同时把缩略图状态归零——旧的生成结论是按错的类型
    /// 下的，让它按正确的类型重来。
    pub async fn correct_asset_media_type(&self, hash: &[u8], media_type: &str) -> Result<u64> {
        let res = sqlx::query("UPDATE asset SET media_type = ?, thumb_state = 0 WHERE hash = ?")
            .bind(media_type)
            .bind(hash)
            .execute(self.pool())
            .await?;
        Ok(res.rows_affected())
    }

    pub async fn set_thumb_state(&self, hash: &[u8], state: i64) -> Result<()> {
        sqlx::query("UPDATE asset SET thumb_state = ? WHERE hash = ?")
            .bind(state)
            .bind(hash)
            .execute(self.pool())
            .await?;
        Ok(())
    }

    /// 更新 0016 扩展轻量元数据（宽高、视频时长、`thumbhash` 与 `meta_state`）。
    pub async fn set_asset_meta(
        &self,
        hash: &[u8],
        width: Option<i64>,
        height: Option<i64>,
        duration_ms: Option<i64>,
        thumbhash: Option<&[u8]>,
        meta_state: i64,
    ) -> Result<u64> {
        let res = sqlx::query(
            "UPDATE asset
             SET width = COALESCE(?1, width),
                 height = COALESCE(?2, height),
                 duration_ms = COALESCE(?3, duration_ms),
                 thumbhash = COALESCE(?4, thumbhash),
                 meta_state = ?5
             WHERE hash = ?6",
        )
        .bind(width)
        .bind(height)
        .bind(duration_ms)
        .bind(thumbhash)
        .bind(meta_state)
        .bind(hash)
        .execute(self.pool())
        .await?;
        Ok(res.rows_affected())
    }

    /// 按时间线从新到旧分页拉取待补齐轻量元数据的已就绪缩略图资产（M1 #2150）：
    /// 覆盖存量老库 `meta_state = 0`、`width IS NULL`（且未永久失败）及启动重试 `meta_state = 2`。
    pub async fn pending_meta_page(
        &self,
        cursor: Option<&str>,
        limit: u32,
        retry_failed: bool,
    ) -> Result<TimelinePage> {
        let limit = limit.clamp(1, 1000);
        let probe = i64::from(limit) + 1;
        let retry_flag = i64::from(retry_failed);

        let rows = match cursor {
            None => {
                sqlx::query(
                    "SELECT hash, rel_path, media_type, bytes, taken_at, width, height,
                            src_device, added_at, thumb_state,
                            duration_ms, thumbhash, meta_state
                     FROM asset
                     WHERE thumb_state = 1
                       AND (meta_state = 0
                            OR (width IS NULL AND meta_state != 2)
                            OR (?1 = 1 AND meta_state = 2))
                     ORDER BY COALESCE(taken_at, 0) DESC, hash ASC
                     LIMIT ?2",
                )
                .bind(retry_flag)
                .bind(probe)
                .fetch_all(self.pool())
                .await?
            }
            Some(c) => {
                let (taken_at, hash) = decode_cursor(c)?;
                sqlx::query(
                    "SELECT hash, rel_path, media_type, bytes, taken_at, width, height,
                            src_device, added_at, thumb_state,
                            duration_ms, thumbhash, meta_state
                     FROM asset
                     WHERE thumb_state = 1
                       AND (meta_state = 0
                            OR (width IS NULL AND meta_state != 2)
                            OR (?1 = 1 AND meta_state = 2))
                       AND (COALESCE(taken_at, 0) < ?2
                            OR (COALESCE(taken_at, 0) = ?2 AND hash > ?3))
                     ORDER BY COALESCE(taken_at, 0) DESC, hash ASC
                     LIMIT ?4",
                )
                .bind(retry_flag)
                .bind(taken_at)
                .bind(hash.as_slice())
                .bind(probe)
                .fetch_all(self.pool())
                .await?
            }
        };

        let mut assets: Vec<Asset> = rows.iter().map(asset_from_row).collect();
        let next_cursor = if assets.len() > limit as usize {
            assets.truncate(limit as usize);
            let last = assets.last().expect("limit >= 1");
            Some(encode_cursor(last.taken_at.unwrap_or(0), &last.hash))
        } else {
            None
        };
        Ok(TimelinePage {
            assets,
            next_cursor,
        })
    }

    /// Total number of indexed assets — `status.photo_count` (T-090).
    /// Read-only; the count is over the whole library regardless of
    /// which device contributed the asset.
    pub async fn count_assets(&self) -> Result<i64> {
        Ok(sqlx::query_scalar("SELECT COUNT(*) FROM asset")
            .fetch_one(self.pool())
            .await?)
    }

    /// DEV-04: 某一台设备贡献过多少张——重连审批框里「这台以前连过」
    /// 的实证。数字本身就是业主该知道的事：允许之后恢复的是**这些**
    /// 照片的续传，不是从零开始。
    pub async fn count_assets_from_device(&self, node_id: &[u8]) -> Result<i64> {
        Ok(
            sqlx::query_scalar("SELECT COUNT(*) FROM asset WHERE src_device = ?")
                .bind(node_id)
                .fetch_one(self.pool())
                .await?,
        )
    }

    /// DESK-03: 贡献过照片的设备数（status.photo_sources）——
    /// 「共 N 张 · 来自 M 台设备」的 M。
    pub async fn count_asset_sources(&self) -> Result<i64> {
        Ok(
            sqlx::query_scalar("SELECT COUNT(DISTINCT src_device) FROM asset")
                .fetch_one(self.pool())
                .await?,
        )
    }

    /// Backup activity batches, newest first (T-090 `activity.list`).
    /// Read-only aggregation over the existing `asset` table — no new
    /// tables, no write path.
    ///
    /// 聚合口径（与 IPC 契约一致，改动需双方同步）：
    /// - 时间基准是 `added_at`（资产落库时刻）——activity 回答的是
    ///   “备份什么时候发生”，不是照片拍摄时间（`taken_at`）。
    /// - 批次 = 同一 `src_device` 内按 `added_at` 升序排列后，相邻
    ///   间隔 ≤ `gap_ms` 的连续段；间隔 > `gap_ms` 即断开为新批次。
    ///   （SQL 里用 LAG 标记断点，再前缀和编号；断点判定用严格大于，
    ///   所以 `gap_ms = 0` 时相同时间戳仍同批、任何递增即断批。）
    /// - 批次时间 `at` = 段内最大 `added_at`；结果按 `at` 倒序，
    ///   同刻按 `src_device` 升序保证输出确定。
    /// - 设备名 LEFT JOIN 自 `device_profile`（档案永不删除）；没有档案的上传者名为 NULL。
    pub async fn list_activity(&self, gap_ms: i64, limit: u32) -> Result<Vec<ActivityBatch>> {
        let limit = i64::from(limit.clamp(1, 1000));
        let rows = sqlx::query(
            "WITH flagged AS (
               SELECT src_device, added_at,
                      CASE WHEN LAG(added_at) OVER w IS NULL
                             OR added_at - LAG(added_at) OVER w > ?1
                           THEN 1 ELSE 0 END AS is_new
               FROM asset
               WINDOW w AS (PARTITION BY src_device ORDER BY added_at)
             ),
             batched AS (
               -- Default RANGE frame on purpose: added_at ties are peers
               -- and must land in the same batch regardless of LAG's
               -- (arbitrary) ordering among them.
               SELECT src_device, added_at,
                      SUM(is_new) OVER (PARTITION BY src_device
                                        ORDER BY added_at) AS batch_no
               FROM flagged
             )
             SELECT b.src_device, d.name, MAX(b.added_at) AS at,
                    COUNT(*) AS asset_count
             FROM batched b LEFT JOIN device_profile d ON d.node_id = b.src_device
             GROUP BY b.src_device, b.batch_no
             ORDER BY at DESC, b.src_device ASC
             LIMIT ?2",
        )
        .bind(gap_ms)
        .bind(limit)
        .fetch_all(self.pool())
        .await?;
        Ok(rows
            .iter()
            .map(|r| ActivityBatch {
                node_id: r.get("src_device"),
                name: r.get("name"),
                at: r.get("at"),
                asset_count: r.get("asset_count"),
            })
            .collect())
    }

    pub async fn get_asset(&self, hash: &[u8]) -> Result<Option<Asset>> {
        let row = sqlx::query(
            "SELECT hash, rel_path, media_type, bytes, taken_at, width, height,
                    src_device, added_at, thumb_state,
                    duration_ms, thumbhash, meta_state
             FROM asset WHERE hash = ?",
        )
        .bind(hash)
        .fetch_optional(self.pool())
        .await?;
        Ok(row.map(|r| asset_from_row(&r)))
    }

    /// Newest-first timeline, keyset-paged on the `(taken_at, hash)`
    /// composite key (契约). `cursor: None` = first page. `NULL taken_at`
    /// sorts as 0 (oldest); ties on `taken_at` break by ascending hash, so
    /// the order is total and pages never overlap or skip.
    pub async fn timeline_page(&self, cursor: Option<&str>, limit: u32) -> Result<TimelinePage> {
        self.timeline_page_filtered(cursor, limit, &TimelineFilter::default())
            .await
    }

    /// Filtered variant of [`Self::timeline_page`]: supports optional device,
    /// virtual album, and media-kind predicates while preserving the exact
    /// `(COALESCE(taken_at, 0) DESC, hash ASC)` keyset cursor order.
    pub async fn timeline_page_filtered(
        &self,
        cursor: Option<&str>,
        limit: u32,
        filter: &TimelineFilter,
    ) -> Result<TimelinePage> {
        let limit = limit.clamp(1, 1000);
        let probe = i64::from(limit) + 1;
        let decoded_cursor = cursor.map(decode_cursor).transpose()?;

        let mut qb = sqlx::QueryBuilder::<sqlx::Sqlite>::new(
            "SELECT a.hash, a.rel_path, a.media_type, a.bytes, a.taken_at, a.width, a.height,
                    a.src_device, a.added_at, a.thumb_state,
                    a.duration_ms, a.thumbhash, a.meta_state
             FROM asset a",
        );

        let mut has_where = false;
        let mut push_cond = |qb: &mut sqlx::QueryBuilder<sqlx::Sqlite>| {
            if has_where {
                qb.push(" AND ");
            } else {
                qb.push(" WHERE ");
                has_where = true;
            }
        };

        if let Some((taken_at, hash)) = decoded_cursor {
            push_cond(&mut qb);
            qb.push("(COALESCE(a.taken_at, 0) < ");
            qb.push_bind(taken_at);
            qb.push(" OR (COALESCE(a.taken_at, 0) = ");
            qb.push_bind(taken_at);
            qb.push(" AND a.hash > ");
            qb.push_bind(hash);
            qb.push("))");
        }

        if let Some(ref device_id) = filter.device_id {
            push_cond(&mut qb);
            qb.push("(a.src_device = ");
            qb.push_bind(device_id.clone());
            qb.push(" OR EXISTS (SELECT 1 FROM asset_source s WHERE s.hash = a.hash AND s.src_device = ");
            qb.push_bind(device_id.clone());
            qb.push("))");
        }

        if let Some(ref album_id) = filter.album_id {
            push_cond(&mut qb);
            qb.push("EXISTS (SELECT 1 FROM album_item ai WHERE ai.album_id = ");
            qb.push_bind(album_id.clone());
            qb.push(" AND ai.hash = a.hash)");
        }

        if let Some(kind) = filter.media_kind {
            push_cond(&mut qb);
            match kind {
                TimelineMediaKind::Video => qb.push("a.media_type LIKE 'video/%'"),
                TimelineMediaKind::Photo => qb.push("a.media_type NOT LIKE 'video/%'"),
            };
        }

        // #2264 M2.5：时间线主网格与各筛选视图折叠 `asset_pair.companion_hash`，
        // 配对的伴随 `.MOV` 不再作为独立网格项暴露。
        push_cond(&mut qb);
        qb.push("NOT EXISTS (SELECT 1 FROM asset_pair ap WHERE ap.companion_hash = a.hash)");

        qb.push(" ORDER BY COALESCE(a.taken_at, 0) DESC, a.hash ASC LIMIT ");
        qb.push_bind(probe);

        let rows = qb.build().fetch_all(self.pool()).await?;

        let mut assets: Vec<Asset> = rows.iter().map(asset_from_row).collect();
        let next_cursor = if assets.len() > limit as usize {
            assets.truncate(limit as usize);
            let last = assets.last().expect("limit >= 1");
            Some(encode_cursor(last.taken_at.unwrap_or(0), &last.hash))
        } else {
            None
        };
        Ok(TimelinePage {
            assets,
            next_cursor,
        })
    }
}

pub(crate) fn validate_asset_motion(
    motion: Option<&AssetMotion>,
) -> Result<(Option<i64>, Option<i64>, Option<&'static str>)> {
    let Some(m) = motion else {
        return Ok((None, None, None));
    };
    if m.offset == 0 || m.bytes == 0 {
        return Err(StorageError::InvalidEnum {
            field: "asset.motion_offset",
            value: format!("{}:{}", m.offset, m.bytes),
        });
    }
    let off = i64::try_from(m.offset).map_err(|_| StorageError::InvalidEnum {
        field: "asset.motion_offset",
        value: m.offset.to_string(),
    })?;
    let len = i64::try_from(m.bytes).map_err(|_| StorageError::InvalidEnum {
        field: "asset.motion_bytes",
        value: m.bytes.to_string(),
    })?;
    Ok((Some(off), Some(len), Some(m.kind.as_str())))
}

fn escape_like(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        if matches!(ch, '\\' | '%' | '_') {
            out.push('\\');
        }
        out.push(ch);
    }
    out
}

pub(crate) fn asset_from_row(r: &sqlx::sqlite::SqliteRow) -> Asset {
    Asset {
        hash: r.get("hash"),
        rel_path: r.get("rel_path"),
        media_type: r.get("media_type"),
        bytes: r.get("bytes"),
        taken_at: r.get("taken_at"),
        width: r.get("width"),
        height: r.get("height"),
        src_device: r.get("src_device"),
        added_at: r.get("added_at"),
        thumb_state: r.get("thumb_state"),
        duration_ms: r.get("duration_ms"),
        thumbhash: r.get("thumbhash"),
        meta_state: r.get("meta_state"),
    }
}

/// Cursor wire format: base64url(8-byte BE taken_at ++ 32-byte hash).
pub(crate) fn encode_cursor(taken_at: i64, hash: &[u8]) -> String {
    let mut buf = Vec::with_capacity(8 + hash.len());
    buf.extend_from_slice(&taken_at.to_be_bytes());
    buf.extend_from_slice(hash);
    URL_SAFE_NO_PAD.encode(buf)
}

pub(crate) fn decode_cursor(cursor: &str) -> Result<(i64, Vec<u8>)> {
    let bytes = URL_SAFE_NO_PAD
        .decode(cursor)
        .map_err(|_| StorageError::InvalidCursor)?;
    if bytes.len() != 8 + 32 {
        return Err(StorageError::InvalidCursor);
    }
    let taken_at = i64::from_be_bytes(bytes[..8].try_into().expect("8 bytes"));
    Ok((taken_at, bytes[8..].to_vec()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn asset(n: u8, taken_at: Option<i64>) -> Asset {
        Asset {
            hash: {
                let mut h = vec![0u8; 32];
                h[0] = n;
                h
            },
            rel_path: format!("originals/dev/2026/07/IMG_{n:03}.jpg"),
            media_type: "image/jpeg".into(),
            bytes: 1000 + i64::from(n),
            taken_at,
            width: Some(4032),
            height: Some(3024),
            src_device: vec![9u8; 32],
            added_at: 1_753_770_000_000,
            thumb_state: 0,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        }
    }

    #[tokio::test]
    async fn migration_runs_from_zero_and_tables_exist() {
        let db = Db::open_in_memory().await.expect("open + migrate");
        for table in [
            "asset",
            "asset_source",
            "asset_pair",
            "album",
            "album_item",
            "library_meta",
            "device_profile",
            "pairing",
            "backup_watermark",
            "flow_delivery",
            "diag_event",
            "audit_operation",
            "audit_item_evidence",
            "audit_tombstone",
            "audit_decision",
        ] {
            let n: i64 = sqlx::query_scalar(
                "SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?",
            )
            .bind(table)
            .fetch_one(db.pool())
            .await
            .expect("query sqlite_master");
            assert_eq!(n, 1, "table {table} must exist after migration");
        }
    }

    #[tokio::test]
    async fn paths_under_prefix_tolerates_a_trailing_slash() {
        // WATCH-02 回归：调用方拼 `format!("originals/{rel}")`，整棵子树
        // 被删时 rel 是空串 → prefix = "originals/"。剥不掉尾斜杠就会拼出
        // `LIKE 'originals//%'`，一行不中，删除方向静默失效。
        let db = Db::open_in_memory().await.unwrap();
        db.insert_asset(&asset(1, None)).await.unwrap();
        db.insert_asset(&asset(2, None)).await.unwrap();

        assert_eq!(
            db.list_asset_paths_under("originals").await.unwrap().len(),
            2,
            "无尾斜杠"
        );
        assert_eq!(
            db.list_asset_paths_under("originals/").await.unwrap().len(),
            2,
            "带尾斜杠必须等价——这就是 WATCH-02"
        );
        assert_eq!(
            db.list_asset_paths_under("originals/dev/2026")
                .await
                .unwrap()
                .len(),
            2,
            "中间层前缀"
        );
    }

    #[tokio::test]
    async fn paths_under_prefix_respects_directory_boundaries() {
        // `originals/dev` 不得误中 `originals/devil`——目录边界语义。
        let db = Db::open_in_memory().await.unwrap();
        db.insert_asset(&asset(1, None)).await.unwrap();
        let mut sibling = asset(2, None);
        sibling.rel_path = "originals/devil/2026/07/IMG_002.jpg".into();
        db.insert_asset(&sibling).await.unwrap();

        let under = db.list_asset_paths_under("originals/dev").await.unwrap();
        assert_eq!(under.len(), 1, "前缀孪生目录不得混入");
        assert_eq!(under[0].1, "originals/dev/2026/07/IMG_001.jpg");
    }

    #[tokio::test]
    async fn rel_path_can_be_repointed_without_touching_identity() {
        // WATCH-03：库内移动 = 改住址，hash（身份）不变，行不删。
        let db = Db::open_in_memory().await.unwrap();
        let a = asset(1, Some(1_700_000_000_000));
        db.insert_asset(&a).await.unwrap();

        let n = db
            .update_asset_rel_path(&a.hash, "originals/我的婚礼/IMG_001.jpg")
            .await
            .unwrap();
        assert_eq!(n, 1);
        let back = db.get_asset(&a.hash).await.unwrap().unwrap();
        assert_eq!(back.rel_path, "originals/我的婚礼/IMG_001.jpg");
        assert_eq!(back.bytes, a.bytes, "改住址不得动其他字段");
        assert_eq!(back.taken_at, a.taken_at);

        assert_eq!(
            db.update_asset_rel_path(&[9u8; 32], "originals/x.jpg")
                .await
                .unwrap(),
            0,
            "不存在的 hash 返回 0 行，不报错"
        );
    }

    #[tokio::test]
    async fn insert_get_roundtrip_and_duplicate_rejected() {
        let db = Db::open_in_memory().await.unwrap();
        let a = asset(1, Some(1_700_000_000_000));
        db.insert_asset(&a).await.expect("first insert");
        let back = db.get_asset(&a.hash).await.unwrap().expect("row exists");
        assert_eq!(back, a);
        assert!(
            db.insert_asset(&a).await.is_err(),
            "duplicate hash must be rejected by the PRIMARY KEY"
        );
        assert!(db.get_asset(&[0u8; 32]).await.unwrap().is_none());
    }

    #[tokio::test]
    async fn timeline_pages_100_rows_no_dup_no_miss() {
        let db = Db::open_in_memory().await.unwrap();
        // 100 rows: shared taken_at values (hash tiebreak), one NULL.
        for n in 0..100u8 {
            let taken_at = match n {
                7 => None,
                _ => Some(1_700_000_000_000 + i64::from(n / 3) * 60_000),
            };
            db.insert_asset(&asset(n, taken_at)).await.unwrap();
        }

        let mut seen: Vec<Vec<u8>> = Vec::new();
        let mut cursor: Option<String> = None;
        let mut pages = 0;
        loop {
            let page = db.timeline_page(cursor.as_deref(), 7).await.unwrap();
            assert!(!page.assets.is_empty(), "no empty pages are handed out");
            seen.extend(page.assets.iter().map(|a| a.hash.clone()));
            pages += 1;
            assert!(pages <= 20, "runaway pagination");
            match page.next_cursor {
                Some(c) => cursor = Some(c),
                None => break,
            }
        }

        assert_eq!(seen.len(), 100, "no missed rows");
        let unique: std::collections::HashSet<_> = seen.iter().cloned().collect();
        assert_eq!(unique.len(), 100, "no duplicated rows");
        assert_eq!(pages, 15, "100 rows / 7 per page");
    }

    #[tokio::test]
    async fn timeline_order_is_newest_first_and_total() {
        let db = Db::open_in_memory().await.unwrap();
        for n in 0..20u8 {
            db.insert_asset(&asset(n, Some(1_700_000_000_000 + i64::from(n % 5))))
                .await
                .unwrap();
        }
        let page = db.timeline_page(None, 20).await.unwrap();
        let keys: Vec<(i64, Vec<u8>)> = page
            .assets
            .iter()
            .map(|a| (a.taken_at.unwrap_or(0), a.hash.clone()))
            .collect();
        let mut expected = keys.clone();
        // Newest first; ties broken by ascending hash.
        expected.sort_by(|(ta, ha), (tb, hb)| tb.cmp(ta).then(ha.cmp(hb)));
        assert_eq!(
            keys, expected,
            "ORDER BY must match (taken_at DESC, hash ASC)"
        );
    }

    // ── T-090: photo_count + activity aggregation ──

    fn asset_at(src: u8, hash_byte: u8, added_at: i64) -> Asset {
        let mut a = asset(hash_byte, Some(added_at));
        a.src_device = vec![src; 32];
        a.added_at = added_at;
        a
    }

    // DEV-04: 重连审批框里的「已存 N 张」只算这一台——全库总数在那个
    // 语境下是误导（业主要判断的是「允许它回来恢复的是什么」）。
    #[tokio::test]
    async fn count_assets_from_device_counts_only_that_device() {
        let db = Db::open_in_memory().await.unwrap();
        for n in 0..3u8 {
            db.insert_asset(&asset_at(0xE1, n, 1_700_000_000_000 + i64::from(n)))
                .await
                .unwrap();
        }
        for n in 10..15u8 {
            db.insert_asset(&asset_at(0xE2, n, 1_700_000_000_000 + i64::from(n)))
                .await
                .unwrap();
        }
        assert_eq!(db.count_assets().await.unwrap(), 8);
        assert_eq!(db.count_assets_from_device(&[0xE1; 32]).await.unwrap(), 3);
        assert_eq!(db.count_assets_from_device(&[0xE2; 32]).await.unwrap(), 5);
        // 没贡献过照片的设备 = 0，不是错误——重连弹窗照样要显示。
        assert_eq!(db.count_assets_from_device(&[0xE9; 32]).await.unwrap(), 0);
    }

    #[tokio::test]
    async fn count_assets_matches_rows() {
        let db = Db::open_in_memory().await.unwrap();
        assert_eq!(db.count_assets().await.unwrap(), 0);
        for n in 0..5u8 {
            db.insert_asset(&asset(n, Some(1))).await.unwrap();
        }
        assert_eq!(db.count_assets().await.unwrap(), 5);
    }

    #[tokio::test]
    async fn activity_batches_split_on_gap_and_partition_by_device() {
        let db = Db::open_in_memory().await.unwrap();
        let t0 = 1_700_000_000_000i64;
        let min = 60_000i64;
        // Device 1: three assets 1 min apart (one batch), then two more
        // after a 30-min silence (second batch).
        db.insert_asset(&asset_at(1, 1, t0)).await.unwrap();
        db.insert_asset(&asset_at(1, 2, t0 + min)).await.unwrap();
        db.insert_asset(&asset_at(1, 3, t0 + 2 * min))
            .await
            .unwrap();
        db.insert_asset(&asset_at(1, 4, t0 + 32 * min))
            .await
            .unwrap();
        db.insert_asset(&asset_at(1, 5, t0 + 33 * min))
            .await
            .unwrap();
        // Device 2: one asset inside device 1's first window — still its
        // own batch (partitioned per device).
        db.insert_asset(&asset_at(2, 6, t0 + min)).await.unwrap();

        let gap = 10 * min;
        let batches = db.list_activity(gap, 50).await.unwrap();
        assert_eq!(batches.len(), 3, "two device-1 batches + one device-2");
        // Newest first: d1 batch2 (t0+33m), d1 batch1 (t0+2m), d2 (t0+1m).
        assert_eq!(batches[0].node_id, vec![1u8; 32]);
        assert_eq!(batches[0].at, t0 + 33 * min);
        assert_eq!(batches[0].asset_count, 2);
        assert_eq!(batches[1].node_id, vec![1u8; 32]);
        assert_eq!(batches[1].at, t0 + 2 * min);
        assert_eq!(batches[1].asset_count, 3);
        assert_eq!(batches[2].node_id, vec![2u8; 32]);
        assert_eq!(batches[2].asset_count, 1);
        // Uploader not in the device roster → name is NULL, batch stays.
        assert_eq!(batches[0].name, None);

        // limit truncates from the newest end.
        let top = db.list_activity(gap, 1).await.unwrap();
        assert_eq!(top.len(), 1);
        assert_eq!(top[0].at, t0 + 33 * min);

        // gap 0 = any strictly increasing added_at breaks the batch:
        // 6 distinct timestamps → 6 batches (aggregation really works).
        let split = db.list_activity(0, 50).await.unwrap();
        assert_eq!(split.len(), 6);
    }

    #[tokio::test]
    async fn activity_ties_stay_in_one_batch_and_names_join() {
        let db = Db::open_in_memory().await.unwrap();
        // Two assets at the exact same instant: one batch even at gap 0.
        db.insert_asset(&asset_at(3, 1, 42)).await.unwrap();
        db.insert_asset(&asset_at(3, 2, 42)).await.unwrap();
        let batches = db.list_activity(0, 50).await.unwrap();
        assert_eq!(batches.len(), 1, "identical timestamps never split");
        assert_eq!(batches[0].asset_count, 2);

        // A rostered device contributes its display name.
        let p = crate::Pairing {
            id: "p3".into(),
            node_id: vec![3u8; 32],
            role: crate::Role::Member,
            paired_at: 1,
        };
        db.accept_pairing(&p.node_id, "妈妈的手机", &p)
            .await
            .unwrap();
        // 配对记录删了，档案还在：名字照常带出。
        db.remove_pairing(&p.node_id, None, crate::DepartedBy::Owner, 2)
            .await
            .unwrap();
        let batches = db.list_activity(0, 50).await.unwrap();
        assert_eq!(batches[0].name.as_deref(), Some("妈妈的手机"));
    }

    #[tokio::test]
    async fn invalid_cursor_is_an_error_not_a_panic() {
        let db = Db::open_in_memory().await.unwrap();
        assert!(matches!(
            db.timeline_page(Some("not-a-cursor!!"), 10).await,
            Err(StorageError::InvalidCursor)
        ));
        assert!(matches!(
            db.timeline_page(Some("AAAA"), 10).await,
            Err(StorageError::InvalidCursor)
        ));
    }

    #[tokio::test]
    async fn motion_columns_roundtrip_update_clear_and_reject_invalid() {
        let db = Db::open_in_memory().await.unwrap();
        let mut a = asset(1, Some(1_750_000_000_000));
        a.bytes = 4096;
        let motion = AssetMotion {
            offset: 2048,
            bytes: 2048,
            kind: PairKind::MotionPhoto,
        };
        db.insert_asset_with_motion(&a, Some(&motion))
            .await
            .unwrap();
        assert_eq!(db.get_asset_motion(&a.hash).await.unwrap(), Some(motion));

        // 无效区间（0 偏移或 0 字节）必须拒绝，不能把半截假记录写进库。
        assert!(db
            .set_asset_motion(
                &a.hash,
                Some(&AssetMotion {
                    offset: 0,
                    bytes: 100,
                    kind: PairKind::MotionPhoto,
                }),
            )
            .await
            .is_err());

        // 清空退化为普通静图。
        assert_eq!(db.set_asset_motion(&a.hash, None).await.unwrap(), 1);
        assert_eq!(db.get_asset_motion(&a.hash).await.unwrap(), None);
    }

    // #2264 M2.5 反证：时间线主网格与筛选视图必须折叠 `asset_pair.companion_hash`。
    // 撤销 `timeline_page_filtered` 中的 `NOT EXISTS (... companion_hash = a.hash)` 条件，
    // 本用例主网格、video 筛选与 device 筛选断言立刻全部变红。
    #[tokio::test]
    async fn timeline_collapses_paired_companion_assets_across_filters() {
        let db = Db::open_in_memory().await.unwrap();
        let still = asset(1, Some(1_750_000_001_000));
        let mut mov = asset(2, Some(1_750_000_002_000));
        mov.rel_path = "originals/dev/2026/07/IMG_001.MOV".into();
        mov.media_type = "video/quicktime".into();
        mov.duration_ms = Some(1800);
        let mut standalone_vid = asset(3, Some(1_750_000_003_000));
        standalone_vid.rel_path = "originals/dev/2026/07/VID_003.MP4".into();
        standalone_vid.media_type = "video/mp4".into();
        standalone_vid.duration_ms = Some(9000);

        db.insert_asset(&still).await.unwrap();
        db.insert_asset(&mov).await.unwrap();
        db.insert_asset(&standalone_vid).await.unwrap();
        db.upsert_asset_pair(&crate::AssetPair {
            pair_id: "live-001".into(),
            pair_kind: PairKind::LivePhoto,
            primary_hash: still.hash.clone(),
            companion_hash: mov.hash.clone(),
            src_device: still.src_device.clone(),
            created_at: 1_750_000_002_000,
        })
        .await
        .unwrap();

        let main_page = db.timeline_page(None, 20).await.unwrap();
        let main_hashes: Vec<Vec<u8>> = main_page.assets.iter().map(|a| a.hash.clone()).collect();
        assert_eq!(
            main_hashes,
            vec![standalone_vid.hash.clone(), still.hash.clone()]
        );

        let video_page = db
            .timeline_page_filtered(
                None,
                20,
                &TimelineFilter {
                    media_kind: Some(TimelineMediaKind::Video),
                    ..Default::default()
                },
            )
            .await
            .unwrap();
        let video_hashes: Vec<Vec<u8>> = video_page.assets.iter().map(|a| a.hash.clone()).collect();
        assert_eq!(video_hashes, vec![standalone_vid.hash.clone()]);

        let dev_page = db
            .timeline_page_filtered(
                None,
                20,
                &TimelineFilter {
                    device_id: Some(still.src_device.clone()),
                    ..Default::default()
                },
            )
            .await
            .unwrap();
        let dev_hashes: Vec<Vec<u8>> = dev_page.assets.iter().map(|a| a.hash.clone()).collect();
        assert_eq!(
            dev_hashes,
            vec![standalone_vid.hash.clone(), still.hash.clone()]
        );

        // 一旦解除配对，原伴随视频平滑恢复可见，不丢数据。
        assert_eq!(db.delete_asset_pair("live-001").await.unwrap(), 1);
        let after_unpair = db.timeline_page(None, 20).await.unwrap();
        assert_eq!(after_unpair.assets.len(), 3);
    }

    #[tokio::test]
    async fn list_assets_in_dir_matches_exact_directory_only() {
        let db = Db::open_in_memory().await.unwrap();
        let mut a1 = asset(1, Some(10));
        a1.rel_path = "originals/100%_dir/IMG_1.HEIC".into();
        let mut a2 = asset(2, Some(11));
        a2.rel_path = "originals/100%_dir/sub/IMG_2.MOV".into();
        let mut a3 = asset(3, Some(12));
        a3.rel_path = "originals/100X_dir/IMG_3.MOV".into();
        db.insert_asset(&a1).await.unwrap();
        db.insert_asset(&a2).await.unwrap();
        db.insert_asset(&a3).await.unwrap();

        let listed = db.list_assets_in_dir("originals/100%_dir").await.unwrap();
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].hash, a1.hash);
    }
}
