//! Ingest: hash → dedup → land under `originals/` → index row → audit.
//!
//! 契约 (T-011): `ingest(IncomingFile) -> IngestOutcome{New|Duplicate|Moved}`.
//! EXIF `DateTimeOriginal` is the timeline key; missing EXIF falls back to
//! the file's mtime. Watcher/legacy ingest is audited to device granularity
//! (审计裁决 2026-07-29); Flow ingest only audits the two exceptions
//! (`Ingestor::ingest_flow`, #1044 B1).

use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use storage::{Asset, AssetPair, AssetSource, AuditEntry, Db, PairKind};
use time::OffsetDateTime;

use crate::{
    albums_snapshot::{
        sync_albums_snapshot, sync_albums_snapshot_if_behind, sync_albums_snapshot_preserving_pairs,
    },
    dedup, motion, IndexError, Result,
};

/// 设备交图时的来源分类与来源相册提示（0016 / #2149）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SourceHint {
    /// `'library'`（默认） | `'picked'` | `'folder'`。
    pub source_kind: Option<String>,
    /// 设备侧相册名或目录标识；非空时同事务建/更 `kind='source'` 相册并同步 `.ppf/albums.json`。
    pub source_album: Option<String>,
}

/// 入库时由调用方显式提供的 Live / Motion Photo 配对线索（#2264）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairHint {
    /// 可选显式主键；`None` 时按 `(primary_hash, companion_hash)` 推导确定性 `live:<hex>`。
    pub pair_id: Option<String>,
    pub pair_kind: PairKind,
    /// 配对另一半资产的 32 字节内容哈希。
    pub peer_hash: Vec<u8>,
    /// `true` 表示当前入库文件为 companion（如 `.MOV`），`false` 表示主静图。
    pub self_is_companion: bool,
}

/// A file handed to ingest — bytes already fully on local disk (landed by
/// the blobs receiver, or found by the directory watcher). Ingest *moves*
/// it into the library; on `Duplicate` the source file is left untouched.
#[derive(Debug, Clone)]
pub struct IncomingFile {
    /// Where the bytes currently sit.
    pub src_path: PathBuf,
    /// Uploader-provided name, e.g. `IMG_1234.HEIC`. Reduced to its final
    /// component before use — a name can never escape the library dir.
    pub file_name: String,
    /// MIME type, e.g. `image/jpeg`.
    pub media_type: String,
    /// Uploading device NodeId (32 bytes) — audit actor + layout dir.
    pub src_device: Vec<u8>,
    /// DESK-12: the uploader's own capture-time fact (phone MediaStore
    /// `DATE_TAKEN`, unix ms), used only when the file carries no EXIF.
    /// `None` for callers that have no such fact (legacy batch pipeline,
    /// local directory watcher) — those keep the pre-existing mtime
    /// fallback. This must NEVER override embedded EXIF: EXIF travels with
    /// the bytes through content-addressed transfer and is already correct;
    /// only the *local mtime* is untrustworthy for Flow-delivered files
    /// (iroh-blobs `export_to` stamps the export moment, not the original
    /// capture moment — the mtime silently becomes "when this daemon wrote
    /// the file to disk", not "when the photo was taken").
    pub capture_at_ms_hint: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IngestOutcome {
    /// Landed and indexed; path relative to the library root.
    New(String),
    /// Content already in the library **and the recorded file is still
    /// there** — nothing was written.
    Duplicate,
    /// WATCH-03：同一内容已在索引里，但记录的文件不在磁盘上了，而这份
    /// 字节又出现在别处 —— 这是「移动」，不是新增也不是重复。索引改指
    /// 新位置（hash 是身份，路径只是当前住址），行不删。
    Moved(String),
}

/// 入库的审计口径（#1044 B1）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum AuditPolicy {
    /// 目录监听、旧批量管线：逐张记 `ingest.new` / `ingest.duplicate`，
    /// 例外照记。
    Full,
    /// Flow：只记 `asset.relocated` / `asset.replaced_in_place` 两种例外。
    ExceptionsOnly,
}

/// Ingest façade over one library directory + its index.
#[derive(Clone)]
pub struct Ingestor {
    pub(crate) db: Db,
    pub(crate) library_root: PathBuf,
    /// IDX-08 (#1010): the target OS's file-name policy, injected by the
    /// daemon from `platform::adapter()`. `None` keeps the POSIX behaviour
    /// (macOS/Linux). The function receives the name after core's traversal
    /// cleanup and returns the name to create on disk.
    pub(crate) file_name_sanitizer: Option<fn(&str) -> String>,
}

impl Ingestor {
    pub fn new(db: Db, library_root: impl Into<PathBuf>) -> Self {
        Self {
            db,
            library_root: library_root.into(),
            file_name_sanitizer: None,
        }
    }

    /// IDX-08 (#1010): inject the current OS's file-name policy. The daemon
    /// passes `platform::adapter().ingest_file_name_sanitizer()`; tests can
    /// pass a fake policy. `None` keeps the pre-#1010 behaviour.
    #[must_use]
    pub fn with_file_name_sanitizer(mut self, sanitizer: Option<fn(&str) -> String>) -> Self {
        self.file_name_sanitizer = sanitizer;
        self
    }

    /// WATCH-07：被 ingest 的文件就是索引记录里的同一个文件（同一路径）时，
    /// 这次 ingest 是「复检」而不是事件——备份管线 place() 之后 watcher 必然
    /// 再报一遍这个路径，每个文件写一条 `ingest.duplicate` 会把活动流刷屏。
    /// 审计只记「数据层面发生的事」：同一文件被看了第二遍 = 什么都没发生。
    /// 而**不同路径**出现的同内容文件是用户真实放了一份拷贝，仍记审计。
    /// canonicalize 双侧比较（/var vs /private/var 陷阱，WATCH-03 踩过）；
    /// 任一侧失败保守按「不同」处理（宁可多记一行，不漏真实事件）。
    fn is_recorded_file(&self, src_path: &Path, recorded_rel: &str) -> bool {
        let recorded = self.library_root.join(recorded_rel);
        match (src_path.canonicalize(), recorded.canonicalize()) {
            (Ok(a), Ok(b)) => a == b,
            _ => false,
        }
    }

    /// NET-20: true iff `hash` already has a durable, on-disk copy in this
    /// library. A caller about to fetch bytes over the network can skip that
    /// fetch entirely when this returns true.
    ///
    /// Deliberately NOT just `db.get_asset(hash).is_some()` — an index row
    /// whose recorded file no longer exists on disk (WATCH-03: the file was
    /// externally deleted, then the same content reappeared elsewhere) is
    /// not a durable copy; `ingest_inner`'s own duplicate check makes this
    /// exact distinction (`existing.rel_path` must still resolve), and this
    /// method mirrors it so the two duplicate judgements never diverge.
    ///
    /// #851: a hash that was superseded (a location-redacted copy replaced by its original) counts
    /// as durable when its replacement is — otherwise a phone re-reporting the old hash (presence
    /// reconcile, a second device, a revoked location grant) would upload the redacted copy again
    /// next to the original.
    pub async fn has_durable_copy(&self, hash: &[u8; 32]) -> Result<bool> {
        let existing = match self.db.get_asset(hash).await? {
            Some(existing) => existing,
            None => match self.db.alias_target(hash).await? {
                Some(target) => match self.db.get_asset(&target).await? {
                    Some(existing) => existing,
                    None => return Ok(false),
                },
                None => return Ok(false),
            },
        };
        Ok(self.library_root.join(&existing.rel_path).exists())
    }

    pub async fn ingest(&self, f: &IncomingFile) -> Result<IngestOutcome> {
        self.ingest_with_source(f, &SourceHint::default()).await
    }

    pub async fn ingest_with_source(
        &self,
        f: &IncomingFile,
        hint: &SourceHint,
    ) -> Result<IngestOutcome> {
        self.ingest_with_pair(f, hint, None).await
    }

    /// 携带可选显式配对线索 `pair_hint` 的全量审计入库入口（#2264）。
    pub async fn ingest_with_pair(
        &self,
        f: &IncomingFile,
        hint: &SourceHint,
        pair_hint: Option<&PairHint>,
    ) -> Result<IngestOutcome> {
        self.ingest_inner(f, hint, pair_hint, AuditPolicy::Full)
            .await
    }

    /// AUDIT-01（#1044 B1）：Flow 逐张入库不写长期审计——一轮只有一条
    /// `flow.round.finished`（daemon 路由手机事实写入）。只有两种「数据层面
    /// 真发生了事」的例外照记：文件重新落盘（`asset.relocated`）、落位时
    /// 让掉了占着同一路径的老行（`asset.replaced_in_place`）。
    /// `ingest.new` / `ingest.duplicate` 不写。其余与 [`Self::ingest`] 逐字
    /// 相同；目录监听与 rebuild 仍走全量审计的 [`Self::ingest`]。
    pub async fn ingest_flow(&self, f: &IncomingFile) -> Result<IngestOutcome> {
        self.ingest_flow_with_source(f, &SourceHint::default())
            .await
    }

    pub async fn ingest_flow_with_source(
        &self,
        f: &IncomingFile,
        hint: &SourceHint,
    ) -> Result<IngestOutcome> {
        self.ingest_flow_with_pair(f, hint, None).await
    }

    /// 携带可选显式配对线索 `pair_hint` 的 Flow 例外审计入库入口（#2264）。
    pub async fn ingest_flow_with_pair(
        &self,
        f: &IncomingFile,
        hint: &SourceHint,
        pair_hint: Option<&PairHint>,
    ) -> Result<IngestOutcome> {
        self.ingest_inner(f, hint, pair_hint, AuditPolicy::ExceptionsOnly)
            .await
    }

    /// Flow 去重快路（`has_durable_copy == true`、网络跳过拉取原图字节）时的来源登记：
    /// 不创建任何物理文件、硬链接或软链接，仅将本次交图的设备与来源相册线索记入
    /// `asset_source`（若触发来源相册变更或快照落后则同步落盘 `.ppf/albums.json`）。
    pub async fn record_duplicate_source(
        &self,
        hash: &[u8; 32],
        src_device: &[u8],
        file_name: &str,
        hint: &SourceHint,
    ) -> Result<bool> {
        self.record_duplicate_source_with_pair(hash, src_device, file_name, hint, None)
            .await
    }

    /// 去重命中时一并幂等补全 Live / Motion 配对登记，绝不在磁盘写第二份文件（#2264）。
    pub async fn record_duplicate_source_with_pair(
        &self,
        hash: &[u8; 32],
        src_device: &[u8],
        file_name: &str,
        hint: &SourceHint,
        pair_hint: Option<&PairHint>,
    ) -> Result<bool> {
        let existing = match self.db.get_asset(hash).await? {
            Some(existing) => existing,
            None => match self.db.alias_target(hash).await? {
                Some(target) => match self.db.get_asset(&target).await? {
                    Some(existing) => existing,
                    None => return Ok(false),
                },
                None => return Ok(false),
            },
        };
        if !self.library_root.join(&existing.rel_path).exists() {
            return Ok(false);
        }
        let now_ms = unix_ms_now();
        self.record_delivery_and_sync(
            &existing.hash,
            &existing.rel_path,
            src_device,
            file_name,
            hint,
            now_ms,
        )
        .await?;
        self.register_pairing_for_asset(
            &existing.hash,
            &existing.rel_path,
            &existing.media_type,
            src_device,
            now_ms,
            pair_hint,
        )
        .await?;
        Ok(true)
    }

    /// Flow 去重快路（NET-20 / #2149）单事务完成与来源登记（无显式配对线索）。
    pub async fn complete_duplicate_flow_grant(
        &self,
        grant: &storage::FlowGrant,
        receipt_id: &str,
        hint: &SourceHint,
    ) -> Result<storage::FlowDuplicateCompleteOutcome> {
        self.complete_duplicate_flow_grant_with_pair(grant, receipt_id, hint, None)
            .await
    }

    /// Flow 去重快路（NET-20 / #2149 / #2264）单事务完成与来源/配对登记：
    /// 1. 复核磁盘物理原图仍在；若在 `has_durable_copy` 后已被外部删除则返回 `AssetMissing`（不标完成，供调用方回退拉取）；
    /// 2. 在单个 SQLite 写事务内同时完成 `flow_delivery` 状态跃迁、`asset_source`（及来源相册）与可选 `asset_pair` 写入，
    ///    杜绝「grant 已标 `completed` 但 `asset_pair` 缺失」；
    /// 3. 提交后同步或追平 `.ppf/albums.json`。
    pub async fn complete_duplicate_flow_grant_with_pair(
        &self,
        grant: &storage::FlowGrant,
        receipt_id: &str,
        hint: &SourceHint,
        pair_hint: Option<&PairHint>,
    ) -> Result<storage::FlowDuplicateCompleteOutcome> {
        let Ok(hash) = <[u8; 32]>::try_from(grant.content_hash.as_slice()) else {
            return Ok(storage::FlowDuplicateCompleteOutcome::AssetMissing);
        };
        if !self.has_durable_copy(&hash).await? {
            return Ok(storage::FlowDuplicateCompleteOutcome::AssetMissing);
        }
        let now_ms = unix_ms_now();
        let resolved_pair = match pair_hint {
            Some(ph) => match (
                self.resolve_peer_hash(&hash).await?,
                self.resolve_peer_hash(&ph.peer_hash).await?,
            ) {
                (Some(self_hash), Some(peer_hash)) => {
                    let (primary_hash, companion_hash) = if ph.self_is_companion {
                        (peer_hash, self_hash)
                    } else {
                        (self_hash, peer_hash)
                    };
                    let pair_id = ph.pair_id.clone().unwrap_or_else(|| {
                        motion::deterministic_live_pair_id(&primary_hash, &companion_hash)
                    });
                    Some(AssetPair {
                        pair_id,
                        pair_kind: ph.pair_kind,
                        primary_hash,
                        companion_hash,
                        src_device: grant.node_id.clone(),
                        created_at: now_ms,
                    })
                }
                _ => None,
            },
            None => None,
        };
        let clean_name = sanitize_file_name(&grant.file_name);
        let kind = hint
            .source_kind
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("library");
        let outcome = self
            .db
            .complete_flow_grant_with_source_and_pair(
                grant,
                receipt_id,
                &clean_name,
                kind,
                hint.source_album.clone(),
                resolved_pair.as_ref(),
                now_ms,
            )
            .await?;
        if let storage::FlowDuplicateCompleteOutcome::Completed {
            albums_changed,
            pair_changed,
        } = outcome
        {
            if albums_changed {
                sync_albums_snapshot(&self.db, &self.library_root).await?;
            } else if pair_changed {
                sync_albums_snapshot_preserving_pairs(&self.db, &self.library_root).await?;
            } else {
                sync_albums_snapshot_if_behind(&self.db, &self.library_root).await?;
            }
        }
        Ok(outcome)
    }

    async fn record_delivery_and_sync(
        &self,
        hash: &[u8],
        rel_path: &str,
        src_device: &[u8],
        raw_file_name: &str,
        hint: &SourceHint,
        now_ms: i64,
    ) -> Result<()> {
        let clean_name = sanitize_file_name(raw_file_name);
        let kind = hint
            .source_kind
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("library");
        let changed = self
            .db
            .record_source_delivery(&AssetSource {
                hash: hash.to_vec(),
                rel_path: rel_path.to_string(),
                src_device: src_device.to_vec(),
                file_name: clean_name,
                source_kind: kind.to_string(),
                source_album: hint.source_album.clone(),
                added_at: now_ms,
            })
            .await?;
        if changed {
            sync_albums_snapshot(&self.db, &self.library_root).await?;
        } else {
            sync_albums_snapshot_if_behind(&self.db, &self.library_root).await?;
        }
        Ok(())
    }

    async fn resolve_peer_hash(&self, peer_hash: &[u8]) -> Result<Option<Vec<u8>>> {
        if self.db.get_asset(peer_hash).await?.is_some() {
            return Ok(Some(peer_hash.to_vec()));
        }
        if let Some(target) = self.db.alias_target(peer_hash).await? {
            if self.db.get_asset(&target).await?.is_some() {
                return Ok(Some(target));
            }
        }
        Ok(None)
    }

    async fn register_pairing_for_asset(
        &self,
        hash: &[u8],
        rel_path: &str,
        media_type: &str,
        src_device: &[u8],
        now_ms: i64,
        pair_hint: Option<&PairHint>,
    ) -> Result<()> {
        if let Some(hint) = pair_hint {
            let Some(peer_hash) = self.resolve_peer_hash(&hint.peer_hash).await? else {
                return Ok(());
            };
            let (primary_hash, companion_hash) = if hint.self_is_companion {
                (peer_hash, hash.to_vec())
            } else {
                (hash.to_vec(), peer_hash)
            };
            let pair_id = hint.pair_id.clone().unwrap_or_else(|| {
                motion::deterministic_live_pair_id(&primary_hash, &companion_hash)
            });
            let pair = AssetPair {
                pair_id,
                pair_kind: hint.pair_kind,
                primary_hash,
                companion_hash,
                src_device: src_device.to_vec(),
                created_at: now_ms,
            };
            return motion::upsert_pair_and_sync(&self.db, &self.library_root, &pair).await;
        }
        motion::pair_same_dir_stem_for_asset(
            &self.db,
            &self.library_root,
            hash,
            rel_path,
            media_type,
            src_device,
            now_ms,
        )
        .await
    }

    async fn clear_detached_live_pair_on_move(&self, hash: &[u8], new_rel: &str) -> Result<()> {
        let mut removed = false;
        if let Some(pair) = self.db.get_pair_by_primary(hash).await? {
            if pair.pair_kind == PairKind::LivePhoto {
                if let Some(comp) = self.db.get_asset(&pair.companion_hash).await? {
                    let valid = motion::is_live_pair_still_valid(
                        &self.library_root,
                        &pair.pair_id,
                        pair.pair_kind,
                        new_rel,
                        &comp.rel_path,
                        true,
                    )
                    .await;
                    if !valid && self.db.delete_asset_pair(&pair.pair_id).await? > 0 {
                        removed = true;
                    }
                }
            }
        }
        if let Some(pair) = self.db.get_pair_by_companion(hash).await? {
            if pair.pair_kind == PairKind::LivePhoto {
                if let Some(prim) = self.db.get_asset(&pair.primary_hash).await? {
                    let valid = motion::is_live_pair_still_valid(
                        &self.library_root,
                        &pair.pair_id,
                        pair.pair_kind,
                        &prim.rel_path,
                        new_rel,
                        true,
                    )
                    .await;
                    if !valid && self.db.delete_asset_pair(&pair.pair_id).await? > 0 {
                        removed = true;
                    }
                }
            }
        }
        if removed {
            sync_albums_snapshot(&self.db, &self.library_root).await?;
        }
        Ok(())
    }

    async fn ingest_inner(
        &self,
        f: &IncomingFile,
        hint: &SourceHint,
        pair_hint: Option<&PairHint>,
        policy: AuditPolicy,
    ) -> Result<IngestOutcome> {
        let audited = policy == AuditPolicy::Full;
        // block_in_place: hashing and (cross-volume) copying a large file
        // are CPU/IO-bound synchronous work whose cost scales with file
        // size — running them inline on a tokio worker thread starves every
        // other task scheduled on that thread for the duration. Traced to a
        // real symptom: a multi-hundred-MB Flow transfer's ingest froze the
        // desktop UI (photo wall refresh, pause/cancel clicks queued behind
        // the same local IPC handling) for as long as the hash+copy took
        // (2026-09-07). `block_in_place` moves this call off the runtime's
        // async scheduling for its duration without needing a dedicated
        // thread pool; it requires a multi-thread runtime, which every
        // production call site (the daemon binary) already uses.
        let hash = tokio::task::block_in_place(|| dedup::hash_file(&f.src_path))?;
        let now_ms = unix_ms_now();

        if let Some(existing) = self.db.get_asset(&hash).await? {
            if self.library_root.join(&existing.rel_path).exists() {
                let same_file = self.is_recorded_file(&f.src_path, &existing.rel_path);
                let pair_dev: &[u8] = if same_file && hint.source_album.is_none() {
                    // WATCH-07：目录监听对刚落位的主文件本身的复检，不将本机监听身份混入 `asset_source`。
                    sync_albums_snapshot_if_behind(&self.db, &self.library_root).await?;
                    &existing.src_device
                } else {
                    // 如果源文件已在 originals/ 树内且是不同于主路径的第二份物理副本，
                    // 按其真实物理 rel_path 登记进 asset_source（供主路径删除时存活晋升）；
                    // 否则（来自库外 staging 的重复上传）不落第二份文件，挂在既有主路径名下。
                    let source_rel = match self.rel_inside_originals(&f.src_path) {
                        Some(in_tree_rel) => in_tree_rel,
                        None => existing.rel_path.clone(),
                    };
                    self.record_delivery_and_sync(
                        &hash,
                        &source_rel,
                        &f.src_device,
                        &f.file_name,
                        hint,
                        now_ms,
                    )
                    .await?;
                    &f.src_device
                };
                self.register_pairing_for_asset(
                    &hash,
                    &existing.rel_path,
                    &existing.media_type,
                    pair_dev,
                    now_ms,
                    pair_hint,
                )
                .await?;
                if audited && !same_file {
                    self.audit(
                        now_ms,
                        f,
                        &hash,
                        "ingest.duplicate",
                        Some(existing.rel_path),
                    )
                    .await?;
                }
                return Ok(IngestOutcome::Duplicate);
            }
            // WATCH-03：记录的住址空了，同一内容又出现在 src_path。
            // 这份内容早就属于这个库，只是搬了家——重新指向，不重复入库。
            // 已经在 originals/ 树内 = 用户自己摆的位置，就地采纳（分类归
            // 用户）；来自库外（staging）= 按 canonical 布局落位。
            let (new_rel, in_tree_move) = match self.rel_inside_originals(&f.src_path) {
                Some(rel) => (rel, true),
                None => {
                    let companion_target =
                        self.resolve_companion_placement_target(pair_hint).await?;
                    let taken_at = taken_at_ms(&f.src_path, f.capture_at_ms_hint)?;
                    (self.place(f, taken_at, companion_target.as_ref())?, false)
                }
            };
            self.db
                .promote_asset_path(&hash, &existing.rel_path, &new_rel)
                .await?;
            let pair_dev: &[u8] = if in_tree_move && hint.source_album.is_none() {
                // Finder 库内搬家：`promote_asset_path` 已把原设备来源迁至 `new_rel`，
                // 仅用原资产 `src_device` 幂等兜底物理路径记录，不混入 watcher 本机身份。
                self.db
                    .upsert_asset_source(&AssetSource {
                        hash: hash.to_vec(),
                        rel_path: new_rel.clone(),
                        src_device: existing.src_device.clone(),
                        file_name: sanitize_file_name(&f.file_name),
                        source_kind: "library".into(),
                        source_album: None,
                        added_at: now_ms,
                    })
                    .await?;
                sync_albums_snapshot_if_behind(&self.db, &self.library_root).await?;
                &existing.src_device
            } else {
                self.record_delivery_and_sync(
                    &hash,
                    &new_rel,
                    &f.src_device,
                    &f.file_name,
                    hint,
                    now_ms,
                )
                .await?;
                &f.src_device
            };
            if existing.media_type.starts_with("image/")
                && self.db.get_asset_motion(&hash).await?.is_none()
            {
                let abs = self.library_root.join(&new_rel);
                let detected = tokio::task::block_in_place(|| {
                    motion::detect_asset_motion(&abs, &existing.media_type)
                });
                if detected.is_some() {
                    self.db.set_asset_motion(&hash, detected.as_ref()).await?;
                }
            }
            self.clear_detached_live_pair_on_move(&hash, &new_rel)
                .await?;
            self.register_pairing_for_asset(
                &hash,
                &new_rel,
                &existing.media_type,
                pair_dev,
                now_ms,
                pair_hint,
            )
            .await?;
            self.audit(now_ms, f, &hash, "asset.relocated", Some(new_rel.clone()))
                .await?;
            return Ok(IngestOutcome::Moved(new_rel));
        }

        let bytes = fs::metadata(&f.src_path)
            .map_err(|source| IndexError::Io {
                path: f.src_path.clone(),
                source,
            })?
            .len() as i64;
        let taken_at = taken_at_ms(&f.src_path, f.capture_at_ms_hint)?;
        // M1 #2150: 按内容魔数与容器头提取旋转修正后的宽高与视频毫秒时长，
        // 消除 staging 无扩展名文件（flow_delivery 暂存路径）宽高恒为 NULL 的盲区。
        let probed = core_media::probe_media(&f.src_path);
        let motion =
            tokio::task::block_in_place(|| motion::detect_asset_motion(&f.src_path, &f.media_type));
        let width = probed.width.map(i64::from);
        let height = probed.height.map(i64::from);
        let duration_ms = probed.duration_ms.and_then(|d| i64::try_from(d).ok());
        // 宽容落位（2026-08-21 用户裁决）：`originals/` 是**用户的**目录。
        // 已经在树内的文件就地采纳（他在 Finder 里怎么摆就怎么留）；只有
        // 来自库外（手机上传落在 staging）的文件才由我们按 canonical 布局
        // 找个家——那些文件此刻还没有家。
        //
        // 理由（实测支撑见 docs/product/2026-08-21-macos-fs-events.md）：
        // 系统分不清「拖进来」和「拖出去」，我们本来就必须 stat 每个路径，
        // 宽容不多花一分钱；而备份工具最不该干的事就是把用户的文件从他放的
        // 位置挪走。ADR-006 的重建路径本来就是宽容的（rebuild.rs 模块注释），
        // 严格入库 + 宽容重建 = 重建一次库的语义就变了。
        let (rel_path, we_moved_it) = match self.rel_inside_originals(&f.src_path) {
            Some(rel) => (rel, false),
            None => {
                let companion_target = self.resolve_companion_placement_target(pair_hint).await?;
                (self.place(f, taken_at, companion_target.as_ref())?, true)
            }
        };

        // 「一个路径只能被一条索引行占用」：用户编辑了一张我们收到的照片，
        // 内容变了 → hash 变了 → 走到这里是一条新行，而老行还指着同一个
        // 路径。老行记的那份内容在磁盘上**确实已经不存在了**，让位。
        // ⚠️ 已知欠账：老行的缩略图文件成为孤儿（thumb 按 hash 存，
        // core-index 不掌握 .ppf/thumbs 布局——那是 daemon 侧 Reconcile 的
        // 职责）。与 reconcile.rs 里已接受的孤儿 blob 同一类：内容寻址、
        // 无任何产品路径引用它，惰性无害。
        if let Some(evicted) = self.db.hash_at_rel_path(&rel_path).await? {
            if evicted != hash {
                let evicted_had_pairs = self.db.delete_pairs_for_hash(&evicted).await? > 0;
                self.db.delete_asset(&evicted).await?;
                if evicted_had_pairs {
                    sync_albums_snapshot(&self.db, &self.library_root).await?;
                }
                self.audit(
                    now_ms,
                    f,
                    &hash,
                    "asset.replaced_in_place",
                    Some(rel_path.clone()),
                )
                .await?;
            }
        }

        let asset = Asset {
            hash: hash.to_vec(),
            rel_path: rel_path.clone(),
            media_type: f.media_type.clone(),
            bytes,
            taken_at: Some(taken_at),
            width,
            height,
            src_device: f.src_device.clone(),
            added_at: now_ms,
            thumb_state: 0,
            duration_ms,
            thumbhash: None,
            meta_state: 0,
        };
        if let Err(e) = self
            .db
            .insert_asset_with_motion(&asset, motion.as_ref())
            .await
        {
            // 只回滚**我们自己搬进来的**文件（来自库外）。就地采纳的文件是
            // 用户放在那儿的，入库失败绝不能把它删掉——那是删用户数据。
            if we_moved_it {
                let _ = fs::remove_file(self.library_root.join(&rel_path));
            }
            if is_unique_violation(&e) {
                // Lost a race with a concurrent ingest of the same content.
                if let Some(winner) = self.db.get_asset(&hash).await? {
                    let winner_rel = if !we_moved_it {
                        rel_path
                    } else {
                        winner.rel_path
                    };
                    self.record_delivery_and_sync(
                        &hash,
                        &winner_rel,
                        &f.src_device,
                        &f.file_name,
                        hint,
                        now_ms,
                    )
                    .await?;
                    self.register_pairing_for_asset(
                        &hash,
                        &winner_rel,
                        &winner.media_type,
                        &f.src_device,
                        now_ms,
                        pair_hint,
                    )
                    .await?;
                }
                if audited {
                    self.audit(now_ms, f, &hash, "ingest.duplicate", None)
                        .await?;
                }
                return Ok(IngestOutcome::Duplicate);
            }
            return Err(e.into());
        }

        self.record_delivery_and_sync(&hash, &rel_path, &f.src_device, &f.file_name, hint, now_ms)
            .await?;
        self.register_pairing_for_asset(
            &hash,
            &rel_path,
            &f.media_type,
            &f.src_device,
            now_ms,
            pair_hint,
        )
        .await?;

        if audited {
            self.audit(now_ms, f, &hash, "ingest.new", Some(rel_path.clone()))
                .await?;
        }
        Ok(IngestOutcome::New(rel_path))
    }

    /// `src` 若已在本库的 `originals/` 树内，返回它的 rel_path（`/`
    /// 分隔，与索引口径一致）；否则 `None`。
    ///
    /// ⚠️ 两侧都要 canonicalize：macOS 上 `/var` 是 `/private/var` 的
    /// 符号链接，watcher 的监听根做过 canonicalize 而 `library_root` 通常
    /// 没有，不规范化的话 `strip_prefix` 永远失败，库内移动会被误判成
    /// 「来自库外」而被搬回日期目录。
    fn rel_inside_originals(&self, src: &Path) -> Option<String> {
        let root = self.library_root.canonicalize().ok()?;
        let src = src.canonicalize().ok()?;
        let rel = src.strip_prefix(&root).ok()?;
        let parts: Option<Vec<&str>> = rel
            .components()
            .map(|c| c.as_os_str().to_str())
            .collect::<Option<Vec<_>>>();
        let parts = parts?;
        if parts.first() != Some(&"originals") {
            return None; // .ppf/staging 之类不是「用户摆的位置」
        }
        Some(parts.join("/"))
    }

    /// 当入库文件为 companion（如 `.MOV`）且通过 `peer_hash` 能查到已落盘主静图时，
    /// 解析主图所在目录与已落盘词干（#2307：优先落主图同目录并沿用 `FullSizeRender-2` 词干）。
    async fn resolve_companion_placement_target(
        &self,
        pair_hint: Option<&PairHint>,
    ) -> Result<Option<(String, String)>> {
        let Some(ph) = pair_hint else {
            return Ok(None);
        };
        if !ph.self_is_companion {
            return Ok(None);
        }
        let Some(primary_hash) = self.resolve_peer_hash(&ph.peer_hash).await? else {
            return Ok(None);
        };
        let Some(primary) = self.db.get_asset(&primary_hash).await? else {
            return Ok(None);
        };
        let (dir, stem, _) = motion::split_rel_dir_stem_ext(&primary.rel_path);
        if !is_safe_originals_dir(dir) || !is_safe_stem(stem) {
            return Ok(None);
        }
        let Ok(canon_originals) =
            crate::confine::resolve_in_library(&self.library_root, "originals")
        else {
            return Ok(None);
        };
        let Ok(canon_dir) = crate::confine::resolve_in_library(&self.library_root, dir) else {
            return Ok(None);
        };
        let Ok(canon_primary) =
            crate::confine::resolve_in_library(&self.library_root, &primary.rel_path)
        else {
            return Ok(None);
        };
        if !canon_dir.is_dir()
            || !canon_dir.starts_with(&canon_originals)
            || !canon_primary.is_file()
            || !canon_primary.starts_with(&canon_originals)
        {
            return Ok(None);
        }
        Ok(Some((dir.to_string(), stem.to_string())))
    }

    /// Move the source file to `originals/<device>/<yyyy>/<mm>/<name>`
    /// (or aligned to `companion_target` `(dir_rel, primary_stem)`),
    /// suffixing `-1`, `-2`, … on name collisions. Returns the rel path.
    ///
    /// `block_in_place`: a cross-volume move falls back to a full-file copy
    /// (`publish_no_clobber`) — for a large Flow-delivered video this can run for
    /// seconds, and without this it runs inline on the async runtime the
    /// same way the hash above did (2026-09-07 real-device symptom: desktop
    /// UI froze for the duration).
    fn place(
        &self,
        f: &IncomingFile,
        taken_at_ms: i64,
        companion_target: Option<&(String, String)>,
    ) -> Result<String> {
        tokio::task::block_in_place(|| self.place_blocking(f, taken_at_ms, companion_target))
    }

    fn place_blocking(
        &self,
        f: &IncomingFile,
        taken_at_ms: i64,
        companion_target: Option<&(String, String)>,
    ) -> Result<String> {
        // IDX-08 (#1010): traversal cleanup first (last component, `.`/`..`,
        // empty → unnamed.bin), then the target OS's legality policy. The
        // policy never sees a path; POSIX runs with no policy and keeps the
        // old names byte-for-byte.
        let cleaned = sanitize_file_name(&f.file_name);
        let fallback_cleaned = cleaned.clone();
        let (dir_rel, raw_name) = match companion_target {
            Some((primary_dir, primary_stem)) => {
                let (_, ext) = split_name(&cleaned);
                let aligned = match ext {
                    Some(ext) => format!("{primary_stem}.{ext}"),
                    None => primary_stem.clone(),
                };
                (primary_dir.clone(), sanitize_file_name(&aligned))
            }
            None => {
                let (yyyy, mm) = year_month(taken_at_ms);
                (
                    format!("originals/{}/{yyyy:04}/{mm:02}", device_dir(&f.src_device)),
                    cleaned,
                )
            }
        };
        let name = match self.file_name_sanitizer {
            Some(sanitize) => sanitize(&raw_name),
            None => raw_name,
        };
        let dir_abs = self.library_root.join(&dir_rel);
        fs::create_dir_all(&dir_abs).map_err(|source| IndexError::Io {
            path: dir_abs.clone(),
            source,
        })?;

        let (stem, ext) = split_name(&name);
        // 跨卷（或文件系统不支持硬链接）时才会用到的临时文件，惰性创建、
        // 各候选名共用一份。**只在最终目录里**，所以与最终文件同卷。
        let mut temp: Option<PathBuf> = None;
        for i in 0..10_000u32 {
            let candidate =
                fit_candidate_name(stem, ext, i, &fallback_cleaned, self.file_name_sanitizer);
            let dest = dir_abs.join(&candidate);
            match publish_no_clobber(&f.src_path, &dest, &dir_abs, &mut temp) {
                Ok(()) => {
                    discard_temp(&mut temp);
                    return Ok(format!("{dir_rel}/{candidate}"));
                }
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(source) => {
                    discard_temp(&mut temp);
                    return Err(IndexError::Io { path: dest, source });
                }
            }
        }
        discard_temp(&mut temp);
        Err(IndexError::NameSpaceExhausted(name))
    }

    async fn audit(
        &self,
        ts: i64,
        f: &IncomingFile,
        hash: &[u8; 32],
        kind: &str,
        detail: Option<String>,
    ) -> Result<()> {
        self.db
            .append_audit(&AuditEntry::local(
                ts,
                Some(f.src_device.clone()),
                kind,
                Some(hash.to_vec()),
                detail.map(|d| serde_json::json!({ "detail": d }).to_string()),
            ))
            .await?;
        Ok(())
    }
}

/// EXIF `DateTimeOriginal` (fallback `DateTime`) as unix ms — read via
/// core-media (T-013) — first choice always. DESK-12: when the file has no
/// EXIF, an uploader-supplied capture-time hint (phone MediaStore
/// `DATE_TAKEN`) is preferred over the local file's mtime — Flow-delivered
/// files land via iroh-blobs `export_to`, whose mtime is the export moment,
/// not the original capture moment (screenshots/some videos have no EXIF
/// and were landing in "this month" instead of their real date). The local
/// mtime remains the last-resort fallback for callers with no hint (legacy
/// batch pipeline, local directory watcher) and for a hint of 0 (unknown).
pub(crate) fn taken_at_ms(path: &Path, capture_at_ms_hint: Option<i64>) -> Result<i64> {
    if let Some(ms) = core_media::read_meta(path).taken_at_ms {
        return Ok(ms);
    }
    if let Some(hint) = capture_at_ms_hint {
        if hint > 0 {
            return Ok(hint);
        }
    }
    let io_err = |source| IndexError::Io {
        path: path.to_path_buf(),
        source,
    };
    let mtime = fs::metadata(path)
        .map_err(io_err)?
        .modified()
        .map_err(io_err)?;
    Ok(system_time_ms(mtime))
}

/// Layout dir for a device: the full NodeId as hex (§4.2 `<deviceId>`).
/// The tree alone must reproduce every index field on rebuild (ADR-006) —
/// a truncated prefix would lose `src_device` when the index is wiped.
pub fn device_dir(node_id: &[u8]) -> String {
    node_id.iter().map(|b| format!("{b:02x}")).collect()
}

fn year_month(unix_ms: i64) -> (i32, u8) {
    let dt = OffsetDateTime::from_unix_timestamp(unix_ms.div_euclid(1000))
        .unwrap_or(OffsetDateTime::UNIX_EPOCH);
    (dt.year(), u8::from(dt.month()))
}

fn is_safe_originals_dir(dir: &str) -> bool {
    if dir.is_empty() || dir.contains('\\') {
        return false;
    }
    let mut parts = dir.split('/');
    parts.next() == Some("originals") && parts.all(|p| !p.is_empty() && p != "." && p != "..")
}

fn is_safe_stem(stem: &str) -> bool {
    !stem.is_empty() && stem != "." && stem != ".." && !stem.contains(['/', '\\'])
}

/// Final path component only; `.`/`..`/empty become a safe placeholder.
fn sanitize_file_name(name: &str) -> String {
    let last = name.rsplit(['/', '\\']).next().unwrap_or_default().trim();
    match last {
        "" | "." | ".." => "unnamed.bin".into(),
        ok => ok.into(),
    }
}

/// `IMG_1.jpg` → (`IMG_1`, Some(`jpg`)); dotless and dotfiles keep the
/// whole name as stem so `-N` suffixes stay readable.
fn split_name(name: &str) -> (&str, Option<&str>) {
    match name.rsplit_once('.') {
        Some((stem, ext)) if !stem.is_empty() && !ext.is_empty() => (stem, Some(ext)),
        _ => (name, None),
    }
}

const MAX_FILE_NAME_BYTES: usize = 255;

fn truncate_utf8_bytes(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

fn format_indexed_name(stem: &str, ext: Option<&str>, index: u32) -> String {
    match (index, ext) {
        (0, Some(ext)) => format!("{stem}.{ext}"),
        (0, None) => stem.to_string(),
        (i, Some(ext)) => format!("{stem}-{i}.{ext}"),
        (i, None) => format!("{stem}-{i}"),
    }
}

fn try_bounded_candidate(
    stem: &str,
    ext: Option<&str>,
    index: u32,
    sanitizer: Option<fn(&str) -> String>,
) -> Option<String> {
    let raw = format_indexed_name(stem, ext, index);
    let candidate = match sanitizer {
        Some(sanitize) => sanitize(&raw),
        None => raw,
    };
    if candidate.len() <= MAX_FILE_NAME_BYTES && !matches!(candidate.as_str(), "" | "." | "..") {
        return Some(candidate);
    }
    let suffix_len = if index == 0 {
        0
    } else {
        1 + index.to_string().len()
    };
    let ext_len = ext.map_or(0, |e| 1 + e.len());
    let stem_budget = MAX_FILE_NAME_BYTES.checked_sub(suffix_len + ext_len)?;
    if stem_budget == 0 {
        return None;
    }
    let clipped = truncate_utf8_bytes(stem, stem_budget).trim_end_matches(['.', ' ']);
    if !is_safe_stem(clipped) {
        return None;
    }
    let fitted_raw = format_indexed_name(clipped, ext, index);
    let fitted = match sanitizer {
        Some(sanitize) => sanitize(&fitted_raw),
        None => fitted_raw,
    };
    if fitted.len() <= MAX_FILE_NAME_BYTES && !matches!(fitted.as_str(), "" | "." | "..") {
        Some(fitted)
    } else {
        None
    }
}

/// 生成单个候选落盘文件名，确保对齐名或碰撞 `-N` 后缀永不超过 255 字节，
/// 超长时在 UTF-8 字符边界截断词干或退回上传方原安全短名。
fn fit_candidate_name(
    stem: &str,
    ext: Option<&str>,
    index: u32,
    fallback_cleaned: &str,
    sanitizer: Option<fn(&str) -> String>,
) -> String {
    if let Some(fitted) = try_bounded_candidate(stem, ext, index, sanitizer) {
        return fitted;
    }
    let (fb_stem, fb_ext) = split_name(fallback_cleaned);
    if let Some(fitted) = try_bounded_candidate(fb_stem, fb_ext, index, sanitizer) {
        return fitted;
    }
    let safe_ext = ext.filter(|e| e.len() <= 32).unwrap_or("bin");
    format_indexed_name("companion", Some(safe_ext), index)
}

/// 入库临时文件的命名特征（#1047）：`.ppf-ingest-<随机>.part`。
///
/// 点文件——`collect_files` / watcher 本来就跳过——所以半截内容即使留在
/// `originals/` 里也不会被当成照片收编；启动清理只认这一种名字
/// （[`is_ingest_temp_name`]），绝不按「0 字节」「看起来不完整」之类的
/// 内容特征去猜，因为用户自己放进库里的文件在内容上与它们无法区分。
const INGEST_TEMP_PREFIX: &str = ".ppf-ingest-";
const INGEST_TEMP_SUFFIX: &str = ".part";

/// 文件名是否是入库临时文件（前缀与后缀必须**同时**严格匹配）。
pub(crate) fn is_ingest_temp_name(name: &str) -> bool {
    name.len() > INGEST_TEMP_PREFIX.len() + INGEST_TEMP_SUFFIX.len()
        && name.starts_with(INGEST_TEMP_PREFIX)
        && name.ends_with(INGEST_TEMP_SUFFIX)
}

/// #1183：入库临时名里写入进程的 pid（`.ppf-ingest-<pid>-<纳秒>.part`，见
/// [`publish_no_clobber`]）。不是这个形态（旧版或别的写法）回 `None`。
pub(crate) fn ingest_temp_pid(name: &str) -> Option<u32> {
    if !is_ingest_temp_name(name) {
        return None;
    }
    let middle = &name[INGEST_TEMP_PREFIX.len()..name.len() - INGEST_TEMP_SUFFIX.len()];
    let (pid, _) = middle.split_once('-')?;
    if pid.is_empty() || !pid.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    pid.parse().ok()
}

/// 把 `src` 的内容以 `dest` 为名**不覆盖地**放进目录（#1047）。
///
/// 目标是「`dest` 这个名字一出现，里面就是完整内容」——没有「先占位 0 字节、
/// 再填内容」的窗口，所以进程在任何一刻被杀（SIGKILL / 断电）都不会在
/// `originals/` 里留下占着最终文件名的 0 字节或半截文件：
///
/// 1. `hard_link(src, dest)`：同卷时一步到位。目标已存在则原子地报
///    `AlreadyExists`（调用方换下一个候选名）——和旧的 `create_new` 同样
///    不会被并发入库抢到同一个名字，也不会盖掉用户已有的文件。随后删 `src`；
///    被杀在两步之间只会留下「两份都完整」。
/// 2. 跨卷 / 文件系统不支持硬链接：先把内容复制到**目标目录里**的点文件临时
///    名（半截内容只会出现在这个名字下，源文件此时仍完好，所以启动清理删它
///    不会丢任何数据），再对临时文件做 `hard_link(temp, dest)`。
/// 3. 连硬链接都做不了（FAT/exFAT 一类）：退回 `create_new` 占位 + 同目录
///    rename 覆盖——窗口缩到两次系统调用之间，且内容此刻已完整落在临时文件
///    里，对账看到的至多是一个被 rename 立刻覆盖的占位。
///
/// `temp` 由调用方持有，跨候选名复用，结束时用 [`discard_temp`] 清掉。
fn publish_no_clobber(
    src: &Path,
    dest: &Path,
    dir: &Path,
    temp: &mut Option<PathBuf>,
) -> std::io::Result<()> {
    use std::io::ErrorKind;
    if temp.is_none() {
        match fs::hard_link(src, dest) {
            Ok(()) => return fs::remove_file(src),
            Err(e) if e.kind() == ErrorKind::AlreadyExists => return Err(e),
            // 跨卷 / 不支持硬链接 / 源是不能链接的东西：走临时文件路径。
            Err(_) => {}
        }
    }
    let tmp = match temp {
        Some(t) => t.clone(),
        None => {
            let t = dir.join(format!(
                "{INGEST_TEMP_PREFIX}{}-{}{INGEST_TEMP_SUFFIX}",
                std::process::id(),
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map(|d| d.as_nanos())
                    .unwrap_or(0)
            ));
            *temp = Some(t.clone());
            copy_durable(src, &t)?;
            t
        }
    };
    match fs::hard_link(&tmp, dest) {
        Ok(()) => {}
        Err(e) if e.kind() == ErrorKind::AlreadyExists => return Err(e),
        Err(_) => {
            // 文件系统不支持硬链接：占位后立刻 rename 覆盖。
            fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(dest)?;
            if let Err(e) = fs::rename(&tmp, dest) {
                let _ = fs::remove_file(dest);
                return Err(e);
            }
            *temp = None;
            return fs::remove_file(src);
        }
    }
    fs::remove_file(&tmp)?;
    *temp = None;
    fs::remove_file(src)
}

/// 复制并把内容落到介质上：rename 之前不落盘，断电后可能得到「名字在、内容是空」。
/// 在自己打开的可写句柄上写、在同一个句柄上 sync：Windows 的 FlushFileBuffers
/// 要写权限（只读句柄报 os error 5），而 `fs::copy` 会把只读属性带到目标上。
fn copy_durable(src: &Path, dst: &Path) -> std::io::Result<()> {
    let mut from = fs::File::open(src)?;
    let mut to = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .open(dst)?;
    std::io::copy(&mut from, &mut to)?;
    to.sync_all()
}

fn discard_temp(temp: &mut Option<PathBuf>) {
    if let Some(t) = temp.take() {
        let _ = fs::remove_file(t);
    }
}

fn is_unique_violation(e: &storage::StorageError) -> bool {
    match e {
        storage::StorageError::Db(sqlx_err) => sqlx_err
            .as_database_error()
            .is_some_and(|d| d.is_unique_violation()),
        _ => false,
    }
}

fn unix_ms_now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn system_time_ms(t: SystemTime) -> i64 {
    t.duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitize_strips_directories_and_traversal() {
        assert_eq!(sanitize_file_name("IMG_1.jpg"), "IMG_1.jpg");
        assert_eq!(sanitize_file_name("a/b/../IMG_1.jpg"), "IMG_1.jpg");
        assert_eq!(sanitize_file_name("..\\..\\evil.exe"), "evil.exe");
        assert_eq!(sanitize_file_name(".."), "unnamed.bin");
        assert_eq!(sanitize_file_name(""), "unnamed.bin");
        assert_eq!(sanitize_file_name("a/b/"), "unnamed.bin");
    }

    #[test]
    fn split_name_handles_dotless_and_dotfiles() {
        assert_eq!(split_name("IMG_1.jpg"), ("IMG_1", Some("jpg")));
        assert_eq!(split_name("noext"), ("noext", None));
        assert_eq!(split_name(".nomedia"), (".nomedia", None));
        assert_eq!(split_name("dot."), ("dot.", None));
    }

    #[test]
    fn year_month_matches_calendar() {
        // 2026-07-29T12:00:00Z
        assert_eq!(year_month(1_785_326_400_000), (2026, 7));
        assert_eq!(year_month(0), (1970, 1));
        // Pre-epoch stays sane (div_euclid, no panic).
        assert_eq!(year_month(-1), (1969, 12));
    }

    #[test]
    fn device_dir_is_full_node_id_hex() {
        let d = device_dir(&[0xab; 32]);
        assert_eq!(d.len(), 64);
        assert_eq!(d, "ab".repeat(32));
    }
}

#[cfg(test)]
mod publish_tests {
    use super::*;

    fn dirs() -> (tempfile::TempDir, PathBuf, PathBuf) {
        let t = tempfile::tempdir().unwrap();
        let src = t.path().join("src.bin");
        fs::write(&src, b"payload").unwrap();
        let dir = t.path().join("originals");
        fs::create_dir_all(&dir).unwrap();
        (t, src, dir)
    }

    fn listing(dir: &Path) -> Vec<String> {
        let mut v: Vec<String> = fs::read_dir(dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        v.sort();
        v
    }

    /// 同卷：一步到位，目录里只有最终文件，源被移走。
    #[test]
    fn same_volume_publish_leaves_only_the_final_file() {
        let (_t, src, dir) = dirs();
        let mut temp = None;
        publish_no_clobber(&src, &dir.join("a.jpg"), &dir, &mut temp).unwrap();
        assert!(temp.is_none());
        assert_eq!(listing(&dir), ["a.jpg"]);
        assert_eq!(fs::read(dir.join("a.jpg")).unwrap(), b"payload");
        assert!(!src.exists());
    }

    /// 已存在的名字（用户的文件）绝不被覆盖，源保持原样。
    #[test]
    fn existing_destination_is_never_clobbered() {
        let (_t, src, dir) = dirs();
        fs::write(dir.join("a.jpg"), b"users own").unwrap();
        let mut temp = None;
        let e = publish_no_clobber(&src, &dir.join("a.jpg"), &dir, &mut temp).unwrap_err();
        assert_eq!(e.kind(), std::io::ErrorKind::AlreadyExists);
        assert_eq!(fs::read(dir.join("a.jpg")).unwrap(), b"users own");
        assert!(src.exists());
    }

    /// 跨卷路径（这里强制 `temp` 已存在来走它）：内容先完整落在点文件临时名，
    /// 最终名一出现就是完整内容；完成后临时名消失。
    #[test]
    fn temp_path_publishes_complete_content_and_cleans_up() {
        let (_t, src, dir) = dirs();
        let tmp = dir.join(format!("{INGEST_TEMP_PREFIX}t-1{INGEST_TEMP_SUFFIX}"));
        fs::copy(&src, &tmp).unwrap();
        let mut temp = Some(tmp.clone());
        publish_no_clobber(&src, &dir.join("b.jpg"), &dir, &mut temp).unwrap();
        assert_eq!(listing(&dir), ["b.jpg"]);
        assert_eq!(fs::read(dir.join("b.jpg")).unwrap(), b"payload");
        assert!(temp.is_none() && !tmp.exists() && !src.exists());
    }

    #[test]
    fn copy_durable_syncs_a_copy_of_a_read_only_source() {
        // 跨卷 / exFAT 时走的拷贝回退；源设成只读，覆盖 Windows 上句柄权限的坑。
        let (_t, src, dir) = dirs();
        let mut perm = fs::metadata(&src).unwrap().permissions();
        perm.set_readonly(true);
        fs::set_permissions(&src, perm).unwrap();
        let dst = dir.join("copy.part");
        copy_durable(&src, &dst).unwrap();
        assert_eq!(fs::read(&dst).unwrap(), b"payload");
    }

    #[test]
    fn temp_name_matcher_is_strict() {
        assert!(is_ingest_temp_name(".ppf-ingest-1-2.part"));
        for bad in [
            ".ppf-ingest-.part",
            ".ppf-ingest-1-2",
            "ppf-ingest-1-2.part",
            ".ppf-ingest-1-2.part.bak",
            "IMG.part",
        ] {
            assert!(!is_ingest_temp_name(bad), "{bad}");
        }
    }
}
