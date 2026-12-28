//! Ingest: hash → dedup → land under `originals/` → index row → audit.
//!
//! 契约 (T-011): `ingest(IncomingFile) -> IngestOutcome{New|Duplicate|Moved}`.
//! EXIF `DateTimeOriginal` is the timeline key; missing EXIF falls back to
//! the file's mtime. Watcher/legacy ingest is audited to device granularity
//! (审计裁决 2026-07-29); Flow ingest only audits the two exceptions
//! (`Ingestor::ingest_flow`, #1044 B1).

use std::fs;
use std::io::{Read as _, Seek as _, SeekFrom, Write as _};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use storage::{Asset, AssetPair, AssetSource, AuditEntry, Db, DbGrantSnapshot, PairKind};
use time::OffsetDateTime;
use tokio_util::sync::CancellationToken;

use crate::{
    albums_snapshot::{
        sync_albums_snapshot, sync_albums_snapshot_if_behind, sync_albums_snapshot_preserving_pairs,
    },
    confine::{
        hash_open_file_streaming, verify_durable_copy_background, verify_open_file_blake3,
        AssetCoordGate, BackgroundVerifyOutcome, VerifiedDurableCopy, STREAM_VERIFY_CHUNK_BYTES,
    },
    dedup, motion, IndexError, Result,
};

pub type BeforeRenameHook = Arc<dyn Fn(&str, &str, &str) + Send + Sync>;
pub type BeforeDirFsyncHook = Arc<dyn Fn(&str) -> std::io::Result<()> + Send + Sync>;
pub type BeforeCopyReserveHook = Arc<dyn Fn(u64) -> std::io::Result<()> + Send + Sync>;

/// #2480：受限原子发布阶段的可注入测试门闩（生产路径传 `None`）。
///
/// 供 `TC-CORE-039` 确定性构造「同父目录替换临时名」「发布前移动持有目录」「发布后父目录 fsync 失败」
/// 以及「强制走复制回退 + 复制阶段空间预留」反证，无需任何 `sleep`。
#[derive(Clone, Default)]
pub struct PublishTestHooks {
    /// 强制跳过句柄硬链、走受控复制分支（跨平台确定性验证复制路径）。
    pub force_copy_fallback: bool,
    /// 在 `rename_no_replace(tmp_name -> candidate)` 之前触发：`(target_dir_rel, tmp_name, candidate)`。
    pub before_rename: Option<BeforeRenameHook>,
    /// 在 `target_dir.sync_dir()` 之前触发：`published_rel`，返回 `Err` 即模拟父目录 `fsync` 失败。
    pub before_dir_fsync: Option<BeforeDirFsyncHook>,
    /// 进入受控复制分支创建临时件前触发：`file_bytes`，用于动态追加同卷复制预算或注入 ENOSPC。
    pub before_copy_reserve: Option<BeforeCopyReserveHook>,
}

/// 一次受限发布成功落盘的产物句柄；若后续步骤（父目录 `fsync`、可信根复核或写库）失败，
/// 仅相对 `target_dir` 按精确物理身份回滚本次发布的对象，绝不按裸路径删除。
struct PublishedConfinedFile {
    rel_path: String,
    target_dir: platform::ConfinedDirHandle,
    file_name: String,
    identity: platform::PhysicalFileId,
}

impl PublishedConfinedFile {
    fn rollback(&self) {
        let _ = self
            .target_dir
            .unlink_if_same_identity(&self.file_name, self.identity);
    }
}

static PUBLISH_TEMP_SEQ: AtomicU64 = AtomicU64::new(0);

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
    /// #2480: 按 `asset_hash` 分片的提交门协调锁（同一内容哈希的去重提交、重绑与补写入库串行化）。
    pub(crate) coord_gate: AssetCoordGate,
}

impl Ingestor {
    pub fn new(db: Db, library_root: impl Into<PathBuf>) -> Self {
        Self {
            db,
            library_root: library_root.into(),
            file_name_sanitizer: None,
            coord_gate: AssetCoordGate::default(),
        }
    }

    /// 注入共享的按 `hash` 提交门协调锁。
    #[must_use]
    pub fn with_coord_gate(mut self, coord_gate: AssetCoordGate) -> Self {
        self.coord_gate = coord_gate;
        self
    }

    pub fn coord_gate(&self) -> &AssetCoordGate {
        &self.coord_gate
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

    /// NET-20 / #2480: true iff `hash` already has a content-verified durable
    /// regular-file copy on disk (confined no-follow open + exact byte length +
    /// streaming BLAKE3 match). Direct `asset` hits strictly take priority over
    /// `asset_alias`; dead primary paths check `asset_source` survivors and
    /// promote them via `promote_asset_path`.
    pub async fn has_durable_copy(&self, hash: &[u8; 32]) -> Result<bool> {
        let Ok(pinned) = platform::PinnedLibraryRoot::open(&self.library_root) else {
            return Ok(false);
        };
        let cancel = CancellationToken::new();
        Ok(matches!(
            verify_durable_copy_background(&self.db, &pinned, hash, &cancel, None).await?,
            BackgroundVerifyOutcome::Verified(_)
        ))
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

    /// #2480：携带受控 `staged_file` 句柄与前置 `expected_hash` 的 Flow 专用入库入口：
    /// 1. 在任何目标目录创建、隐藏临时件写入、文件发布或 SQLite 查询/写入之前，先在受控 `staged_file`
    ///    句柄上流式计算 BLAKE3 并比对 `expected_hash`；失配即零副作用中止并仅按 `staged_identity`
    ///    清理本尝试暂存件；
    /// 2. 持同 `hash` [`AssetCoordGate`] 复核磁盘是否已有完好正本；原路径坏件或同名目录占位一字不动；
    /// 3. 按 `fsync(file)` → 相对 `ConfinedDirHandle` 原子 `no-replace` 发布 → `fsync` 最终父目录及
    ///    新建目录链 → 相对 `pinned_root` 物理身份复核 → 写索引/来源/配对顺序提交，并在退出前仅按
    ///    `staged_identity` 清理本尝试暂存件。
    #[allow(clippy::too_many_arguments)]
    pub async fn ingest_flow_expected_with_pair(
        &self,
        pinned_root: &platform::PinnedLibraryRoot,
        staged_dir: &platform::ConfinedDirHandle,
        staged_name: &str,
        mut staged_file: fs::File,
        staged_identity: platform::PhysicalFileId,
        expected_hash: [u8; 32],
        f: &IncomingFile,
        hint: &SourceHint,
        pair_hint: Option<&PairHint>,
        publish_hooks: Option<&PublishTestHooks>,
    ) -> Result<IngestOutcome> {
        // 门禁 1：先算受控句柄哈希，在任何目录创建、临时件写入、文件发布或 DB 查询/写入之前比对 expected_hash。
        let (computed_hash, staged_bytes) =
            tokio::task::block_in_place(|| hash_open_file_streaming(&mut staged_file, None))
                .map_err(|source| IndexError::Io {
                    path: f.src_path.clone(),
                    source,
                })?;
        if computed_hash != expected_hash {
            drop(staged_file);
            let _ = staged_dir.unlink_if_same_identity(staged_name, staged_identity);
            return Err(IndexError::HashMismatch {
                expected: expected_hash,
                actual: computed_hash,
            });
        }

        let _coord = self.coord_gate.lock(expected_hash).await;
        let now_ms = unix_ms_now();

        if let Some(existing) = self.db.get_asset(&expected_hash).await? {
            if let Some(verified) = verify_single_rel_on_disk(
                pinned_root,
                &expected_hash,
                &existing.rel_path,
                existing.bytes,
            )
            .await
            {
                if verified.confirm_at_root(pinned_root) {
                    self.record_delivery_and_sync(
                        &expected_hash,
                        &verified.rel_path,
                        &f.src_device,
                        &f.file_name,
                        hint,
                        now_ms,
                    )
                    .await?;
                    self.register_pairing_for_asset(
                        &expected_hash,
                        &verified.rel_path,
                        &existing.media_type,
                        &f.src_device,
                        now_ms,
                        pair_hint,
                    )
                    .await?;
                    drop(verified);
                    drop(staged_file);
                    let _ = staged_dir.unlink_if_same_identity(staged_name, staged_identity);
                    return Ok(IngestOutcome::Duplicate);
                }
            }

            // 原主路径损坏或缺失：先查 asset_source 是否存在磁盘完好存活件并晋升（带 0 行有界重试）。
            let cancel = CancellationToken::new();
            if let BackgroundVerifyOutcome::Verified(verified) =
                verify_durable_copy_background(&self.db, pinned_root, &expected_hash, &cancel, None)
                    .await?
            {
                if !verified.via_alias && verified.confirm_at_root(pinned_root) {
                    self.record_delivery_and_sync(
                        &expected_hash,
                        &verified.rel_path,
                        &f.src_device,
                        &f.file_name,
                        hint,
                        now_ms,
                    )
                    .await?;
                    self.register_pairing_for_asset(
                        &expected_hash,
                        &verified.rel_path,
                        &existing.media_type,
                        &f.src_device,
                        now_ms,
                        pair_hint,
                    )
                    .await?;
                    drop(verified);
                    drop(staged_file);
                    let _ = staged_dir.unlink_if_same_identity(staged_name, staged_identity);
                    return Ok(IngestOutcome::Duplicate);
                }
            }

            // 磁盘上确实无任何完好正本：原坏占位（0 字节 / 等长坏件 / 同名目录）一字不动，
            // 按既有设备分目录与 Live Photo 伴随件对齐规则安全发布到新候选名并晋升。
            let companion_target = self.resolve_companion_placement_target(pair_hint).await?;
            let taken_at = taken_at_ms(&f.src_path, f.capture_at_ms_hint)?;
            let published = self.place_confined(
                pinned_root,
                f,
                taken_at,
                companion_target.as_ref(),
                &mut staged_file,
                staged_identity,
                expected_hash,
                staged_bytes,
                publish_hooks,
            )?;

            // promote_asset_path 核对受影响行数 > 0；0 行时有界重读重探至多 2 次。
            let mut dead_rel = existing.rel_path.clone();
            let mut promoted = false;
            for _retry in 0..3 {
                if self
                    .db
                    .promote_asset_path(&expected_hash, &dead_rel, &published.rel_path)
                    .await?
                    > 0
                {
                    promoted = true;
                    break;
                }
                match self.db.get_asset(&expected_hash).await? {
                    Some(latest) => {
                        if let Some(verified) = verify_single_rel_on_disk(
                            pinned_root,
                            &expected_hash,
                            &latest.rel_path,
                            latest.bytes,
                        )
                        .await
                        {
                            if verified.confirm_at_root(pinned_root) {
                                published.rollback();
                                self.record_delivery_and_sync(
                                    &expected_hash,
                                    &verified.rel_path,
                                    &f.src_device,
                                    &f.file_name,
                                    hint,
                                    now_ms,
                                )
                                .await?;
                                self.register_pairing_for_asset(
                                    &expected_hash,
                                    &verified.rel_path,
                                    &latest.media_type,
                                    &f.src_device,
                                    now_ms,
                                    pair_hint,
                                )
                                .await?;
                                drop(verified);
                                drop(staged_file);
                                let _ = staged_dir
                                    .unlink_if_same_identity(staged_name, staged_identity);
                                return Ok(IngestOutcome::Duplicate);
                            }
                        }
                        dead_rel = latest.rel_path;
                    }
                    None => break,
                }
            }
            if !promoted {
                published.rollback();
                drop(staged_file);
                let _ = staged_dir.unlink_if_same_identity(staged_name, staged_identity);
                return Err(IndexError::Io {
                    path: self.library_root.join(&published.rel_path),
                    source: std::io::Error::other(
                        "promote_asset_path affected 0 rows after bounded retries",
                    ),
                });
            }

            let new_rel = published.rel_path.clone();
            self.record_delivery_and_sync(
                &expected_hash,
                &new_rel,
                &f.src_device,
                &f.file_name,
                hint,
                now_ms,
            )
            .await?;
            if existing.media_type.starts_with("image/")
                && self.db.get_asset_motion(&expected_hash).await?.is_none()
            {
                let abs = self.library_root.join(&new_rel);
                let detected = tokio::task::block_in_place(|| {
                    motion::detect_asset_motion(&abs, &existing.media_type)
                });
                if detected.is_some() {
                    self.db
                        .set_asset_motion(&expected_hash, detected.as_ref())
                        .await?;
                }
            }
            self.clear_detached_live_pair_on_move(&expected_hash, &new_rel)
                .await?;
            self.register_pairing_for_asset(
                &expected_hash,
                &new_rel,
                &existing.media_type,
                &f.src_device,
                now_ms,
                pair_hint,
            )
            .await?;
            self.audit(
                now_ms,
                f,
                &expected_hash,
                "asset.relocated",
                Some(new_rel.clone()),
            )
            .await?;
            drop(staged_file);
            let _ = staged_dir.unlink_if_same_identity(staged_name, staged_identity);
            return Ok(IngestOutcome::Moved(new_rel));
        }

        // 全新资产：提取元数据 → 受限持久发布 → 写库（失败按物理身份回滚）→ 按物理身份清暂存。
        let bytes = staged_bytes as i64;
        let taken_at = taken_at_ms(&f.src_path, f.capture_at_ms_hint)?;
        let probed = core_media::probe_media(&f.src_path);
        let detected_motion =
            tokio::task::block_in_place(|| motion::detect_asset_motion(&f.src_path, &f.media_type));
        let width = probed.width.map(i64::from);
        let height = probed.height.map(i64::from);
        let duration_ms = probed.duration_ms.and_then(|d| i64::try_from(d).ok());

        let companion_target = self.resolve_companion_placement_target(pair_hint).await?;
        let published = self.place_confined(
            pinned_root,
            f,
            taken_at,
            companion_target.as_ref(),
            &mut staged_file,
            staged_identity,
            expected_hash,
            staged_bytes,
            publish_hooks,
        )?;
        let rel_path = published.rel_path.clone();

        if let Some(evicted) = self.db.hash_at_rel_path(&rel_path).await? {
            if evicted != expected_hash {
                let evicted_had_pairs = self.db.delete_pairs_for_hash(&evicted).await? > 0;
                self.db.delete_asset(&evicted).await?;
                if evicted_had_pairs {
                    sync_albums_snapshot(&self.db, &self.library_root).await?;
                }
                self.audit(
                    now_ms,
                    f,
                    &expected_hash,
                    "asset.replaced_in_place",
                    Some(rel_path.clone()),
                )
                .await?;
            }
        }

        let asset = Asset {
            hash: expected_hash.to_vec(),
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
            .insert_asset_with_motion(&asset, detected_motion.as_ref())
            .await
        {
            published.rollback();
            drop(staged_file);
            let _ = staged_dir.unlink_if_same_identity(staged_name, staged_identity);
            if is_unique_violation(&e) {
                if let Some(winner) = self.db.get_asset(&expected_hash).await? {
                    self.record_delivery_and_sync(
                        &expected_hash,
                        &winner.rel_path,
                        &f.src_device,
                        &f.file_name,
                        hint,
                        now_ms,
                    )
                    .await?;
                    self.register_pairing_for_asset(
                        &expected_hash,
                        &winner.rel_path,
                        &winner.media_type,
                        &f.src_device,
                        now_ms,
                        pair_hint,
                    )
                    .await?;
                }
                return Ok(IngestOutcome::Duplicate);
            }
            return Err(e.into());
        }

        self.record_delivery_and_sync(
            &expected_hash,
            &rel_path,
            &f.src_device,
            &f.file_name,
            hint,
            now_ms,
        )
        .await?;
        self.register_pairing_for_asset(
            &expected_hash,
            &rel_path,
            &f.media_type,
            &f.src_device,
            now_ms,
            pair_hint,
        )
        .await?;

        drop(staged_file);
        let _ = staged_dir.unlink_if_same_identity(staged_name, staged_identity);
        Ok(IngestOutcome::New(rel_path))
    }

    /// 去重命中时一并幂等补全 Live / Motion 配对登记，绝不在磁盘写第二份文件（#2264 / #2480）。
    pub async fn record_duplicate_source_with_pair(
        &self,
        hash: &[u8; 32],
        src_device: &[u8],
        file_name: &str,
        hint: &SourceHint,
        pair_hint: Option<&PairHint>,
    ) -> Result<bool> {
        let Ok(pinned) = platform::PinnedLibraryRoot::open(&self.library_root) else {
            return Ok(false);
        };
        let cancel = CancellationToken::new();
        let BackgroundVerifyOutcome::Verified(verified) =
            verify_durable_copy_background(&self.db, &pinned, hash, &cancel, None).await?
        else {
            return Ok(false);
        };
        let _coord = self.coord_gate.lock(verified.asset_hash).await;
        if !verified.confirm_at_root(&pinned) {
            return Ok(false);
        }
        let Some(existing) = self.db.get_asset(&verified.asset_hash).await? else {
            return Ok(false);
        };
        let now_ms = unix_ms_now();
        self.record_delivery_and_sync(
            &existing.hash,
            &verified.rel_path,
            src_device,
            file_name,
            hint,
            now_ms,
        )
        .await?;
        self.register_pairing_for_asset(
            &existing.hash,
            &verified.rel_path,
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

    /// Flow 去重快路（NET-20 / #2149 / #2264 / #2480）单事务完成与来源/配对登记：
    /// 复用受限实盘核验并持有 `held_file` 直至同 `hash` [`AssetCoordGate`] 与 `BEGIN IMMEDIATE` 提交门。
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
        let Ok(pinned) = platform::PinnedLibraryRoot::open(&self.library_root) else {
            return Ok(storage::FlowDuplicateCompleteOutcome::AssetMissing);
        };
        let cancel = CancellationToken::new();
        let BackgroundVerifyOutcome::Verified(verified) =
            verify_durable_copy_background(&self.db, &pinned, &hash, &cancel, None).await?
        else {
            return Ok(storage::FlowDuplicateCompleteOutcome::AssetMissing);
        };
        self.complete_duplicate_flow_grant_verified_with_pair(
            &pinned, &verified, grant, receipt_id, hint, pair_hint,
        )
        .await
    }

    /// #2480：调用方已持有 [`VerifiedDurableCopy`]（及其 `held_file`）时的去重提交门入口：
    /// 获取同 `hash` [`AssetCoordGate`]，在 `BEGIN IMMEDIATE` 事务内再次相对 `pinned_root` 执行
    /// 轻量 `fstatat` 复核 `(dev_or_vol, ino_or_file_id, bytes, mtime_ns)` 后原子落库。
    #[allow(clippy::too_many_arguments)]
    pub async fn complete_duplicate_flow_grant_verified_with_pair(
        &self,
        pinned_root: &platform::PinnedLibraryRoot,
        verified: &VerifiedDurableCopy,
        grant: &storage::FlowGrant,
        receipt_id: &str,
        hint: &SourceHint,
        pair_hint: Option<&PairHint>,
    ) -> Result<storage::FlowDuplicateCompleteOutcome> {
        let _coord = self.coord_gate.lock(verified.asset_hash).await;
        let now_ms = unix_ms_now();
        let resolved_pair = self
            .resolve_asset_pair_for_commit(&verified.asset_hash, &grant.node_id, now_ms, pair_hint)
            .await?;
        let clean_name = sanitize_file_name(&grant.file_name);
        let kind = hint
            .source_kind
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("library");
        let outcome = self
            .db
            .complete_flow_grant_verified_with_source_and_pair(
                grant,
                receipt_id,
                &clean_name,
                kind,
                hint.source_album.clone(),
                resolved_pair.as_ref(),
                now_ms,
                |asset_hash, rel_path, asset_bytes| {
                    asset_hash == verified.asset_hash.as_slice()
                        && rel_path == verified.rel_path
                        && u64::try_from(asset_bytes).ok() == Some(verified.bytes)
                        && verified.confirm_at_root(pinned_root)
                },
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

    /// #2480：调用方已持有 [`VerifiedDurableCopy`]（及其 `held_file`）时的健康已完成重绑提交门入口：
    /// 获取同 `hash` [`AssetCoordGate`]，在 `BEGIN IMMEDIATE` 事务内再次相对 `pinned_root` 执行
    /// 轻量 `fstatat` 复核后，核对旧快照 CAS 重绑 `lease_token`/`provider`（保留原 `receipt_id`）
    /// 并同事务写 `asset_source` / `asset_pair`。
    #[allow(clippy::too_many_arguments)]
    pub async fn rebind_completed_flow_grant_verified_with_pair(
        &self,
        pinned_root: &platform::PinnedLibraryRoot,
        verified: &VerifiedDurableCopy,
        grant: &storage::FlowGrant,
        expected_snap: &DbGrantSnapshot,
        hint: &SourceHint,
        pair_hint: Option<&PairHint>,
    ) -> Result<storage::FlowRebindOutcome> {
        let _coord = self.coord_gate.lock(verified.asset_hash).await;
        let now_ms = unix_ms_now();
        let resolved_pair = self
            .resolve_asset_pair_for_commit(&verified.asset_hash, &grant.node_id, now_ms, pair_hint)
            .await?;
        let clean_name = sanitize_file_name(&grant.file_name);
        let kind = hint
            .source_kind
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("library");
        let outcome = self
            .db
            .rebind_completed_flow_grant_with_source_and_pair(
                grant,
                expected_snap,
                &clean_name,
                kind,
                hint.source_album.clone(),
                resolved_pair.as_ref(),
                now_ms,
                |asset_hash, rel_path, asset_bytes| {
                    asset_hash == verified.asset_hash.as_slice()
                        && rel_path == verified.rel_path
                        && u64::try_from(asset_bytes).ok() == Some(verified.bytes)
                        && verified.confirm_at_root(pinned_root)
                },
            )
            .await?;
        if let storage::FlowRebindOutcome::Rebound {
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

    async fn resolve_asset_pair_for_commit(
        &self,
        self_asset_hash: &[u8; 32],
        src_device: &[u8],
        now_ms: i64,
        pair_hint: Option<&PairHint>,
    ) -> Result<Option<AssetPair>> {
        let Some(ph) = pair_hint else {
            return Ok(None);
        };
        let Some(peer_hash) = self.resolve_peer_hash(&ph.peer_hash).await? else {
            return Ok(None);
        };
        let (primary_hash, companion_hash) = if ph.self_is_companion {
            (peer_hash, self_asset_hash.to_vec())
        } else {
            (self_asset_hash.to_vec(), peer_hash)
        };
        let pair_id = ph
            .pair_id
            .clone()
            .unwrap_or_else(|| motion::deterministic_live_pair_id(&primary_hash, &companion_hash));
        Ok(Some(AssetPair {
            pair_id,
            pair_kind: ph.pair_kind,
            primary_hash,
            companion_hash,
            src_device: src_device.to_vec(),
            created_at: now_ms,
        }))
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
        let probe_error = |source| IndexError::Io {
            path: self.library_root.clone(),
            source,
        };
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
                    .await
                    .map_err(probe_error)?;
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
                    .await
                    .map_err(probe_error)?;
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
        let _coord = self.coord_gate.lock(hash).await;
        let now_ms = unix_ms_now();

        if let Some(existing) = self.db.get_asset(&hash).await? {
            let durable_existing = match platform::PinnedLibraryRoot::open(&self.library_root) {
                Ok(pinned) => {
                    verify_single_rel_on_disk(&pinned, &hash, &existing.rel_path, existing.bytes)
                        .await
                        .is_some()
                }
                Err(_) => false,
            };
            if durable_existing {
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

    /// #2480：受限目录句柄持久发布入口：
    /// 1. 保留 `ingest.rs:882-895` 既有按来源设备分目录及 Live Photo 伴随件对齐计算；
    /// 2. 从 `pinned_root` 逐级不跟随创建/打开受限目标父目录 `ConfinedDirHandle`；
    /// 3. 仅当平台支持直接绑定已验文件句柄的相对 `linkat` 并立即经 `target_dir.stat_nofollow` 证实
    ///    物理身份等于 `staged_identity` 时才硬链，否则从受控 `staged_file` 流式复制到本尝试专属
    ///    `O_CREAT | O_EXCL | O_NOFOLLOW` 隐藏临时件（边复制边复核 `expected_hash`）；
    /// 4. 严格按 `fsync(file)` → 相对 `ConfinedDirHandle` 原子 `no-replace` → `fsync` 最终父目录与
    ///    新建目录链 → 相对 `pinned_root` 复核最终路径物理身份顺序落地。
    #[allow(clippy::too_many_arguments)]
    fn place_confined(
        &self,
        pinned_root: &platform::PinnedLibraryRoot,
        f: &IncomingFile,
        taken_at_ms: i64,
        companion_target: Option<&(String, String)>,
        staged_file: &mut fs::File,
        staged_identity: platform::PhysicalFileId,
        expected_hash: [u8; 32],
        expected_bytes: u64,
        publish_hooks: Option<&PublishTestHooks>,
    ) -> Result<PublishedConfinedFile> {
        tokio::task::block_in_place(|| {
            self.place_confined_blocking(
                pinned_root,
                f,
                taken_at_ms,
                companion_target,
                staged_file,
                staged_identity,
                expected_hash,
                expected_bytes,
                publish_hooks,
            )
        })
    }

    #[allow(clippy::too_many_arguments)]
    fn place_confined_blocking(
        &self,
        pinned_root: &platform::PinnedLibraryRoot,
        f: &IncomingFile,
        taken_at_ms: i64,
        companion_target: Option<&(String, String)>,
        staged_file: &mut fs::File,
        staged_identity: platform::PhysicalFileId,
        expected_hash: [u8; 32],
        expected_bytes: u64,
        publish_hooks: Option<&PublishTestHooks>,
    ) -> Result<PublishedConfinedFile> {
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

        let (target_dir, created_ancestors) = pinned_root
            .open_or_create_confined_dir(&dir_rel)
            .map_err(|e| IndexError::Io {
                path: self.library_root.join(&dir_rel),
                source: confined_open_to_io(e),
            })?;

        let (stem, ext) = split_name(&name);
        let force_copy = publish_hooks.is_some_and(|h| h.force_copy_fallback);
        let mut try_hard_link =
            !force_copy && platform::ConfinedDirHandle::supports_direct_proven_hard_link();
        let mut staged_synced = false;

        // 受控复制分支的惰性专属隐藏临时件（在全部候选名间复用，退出时仅按物理身份清理）。
        let mut copy_tmp: Option<(fs::File, String, platform::PhysicalFileId)> = None;

        for i in 0..10_000u32 {
            let candidate =
                fit_candidate_name(stem, ext, i, &fallback_cleaned, self.file_name_sanitizer);
            let rel_path = format!("{dir_rel}/{candidate}");

            if try_hard_link && copy_tmp.is_none() {
                if !staged_synced {
                    // 硬链分支同样确保已验对象数据先落盘（只读句柄在某些平台可能拒 fsync 时不阻断同文件发布，
                    // 但一般可写或 POSIX fd 均可成功 sync_all；失败则退回受控复制分支以可写句柄 sync_all）。
                    if staged_file.sync_all().is_err() {
                        try_hard_link = false;
                    } else {
                        staged_synced = true;
                    }
                }
                if try_hard_link {
                    match target_dir.link_proven_file_no_replace(
                        staged_file,
                        staged_identity,
                        &candidate,
                    ) {
                        Ok(()) => {
                            let published = PublishedConfinedFile {
                                rel_path: rel_path.clone(),
                                target_dir,
                                file_name: candidate,
                                identity: staged_identity,
                            };
                            return finish_confined_publish(
                                pinned_root,
                                published,
                                &created_ancestors,
                                &self.library_root,
                                publish_hooks,
                            );
                        }
                        Err(platform::ConfinedPublishError::AlreadyExists) => continue,
                        Err(platform::ConfinedPublishError::LinkUnsupported) => {
                            try_hard_link = false;
                        }
                        Err(e) => {
                            return Err(IndexError::Io {
                                path: self.library_root.join(&rel_path),
                                source: e.into_io_error(),
                            });
                        }
                    }
                }
            }

            // 受控复制分支：创建本尝试专属 O_CREAT|O_EXCL|O_NOFOLLOW 隐藏临时件并边复制边校验哈希。
            if copy_tmp.is_none() {
                if let Some(reserve_cb) = publish_hooks.and_then(|h| h.before_copy_reserve.as_ref())
                {
                    if let Err(source) = reserve_cb(expected_bytes) {
                        return Err(IndexError::Io {
                            path: self.library_root.join(&rel_path),
                            source,
                        });
                    }
                }
                let seq = PUBLISH_TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
                let tmp_name = format!(
                    "{INGEST_TEMP_PREFIX}{}-{}-{seq}{INGEST_TEMP_SUFFIX}",
                    std::process::id(),
                    SystemTime::now()
                        .duration_since(UNIX_EPOCH)
                        .map(|d| d.as_nanos())
                        .unwrap_or(0)
                );
                let (mut tmp_file, tmp_stat) = target_dir
                    .create_exclusive_file(&tmp_name)
                    .map_err(|e| IndexError::Io {
                        path: self.library_root.join(&dir_rel).join(&tmp_name),
                        source: confined_open_to_io(e),
                    })?;
                let tmp_identity = tmp_stat.identity;

                let copy_res = copy_and_verify_from_handle(
                    staged_file,
                    &mut tmp_file,
                    expected_hash,
                    expected_bytes,
                );
                match copy_res {
                    Ok(()) => {}
                    Err(CopyVerifyError::HashMismatch { actual }) => {
                        drop(tmp_file);
                        let _ = target_dir.unlink_if_same_identity(&tmp_name, tmp_identity);
                        return Err(IndexError::HashMismatch {
                            expected: expected_hash,
                            actual,
                        });
                    }
                    Err(CopyVerifyError::Io(source)) => {
                        drop(tmp_file);
                        let _ = target_dir.unlink_if_same_identity(&tmp_name, tmp_identity);
                        return Err(IndexError::Io {
                            path: self.library_root.join(&dir_rel).join(&tmp_name),
                            source,
                        });
                    }
                }
                if let Err(source) = tmp_file.sync_all() {
                    drop(tmp_file);
                    let _ = target_dir.unlink_if_same_identity(&tmp_name, tmp_identity);
                    return Err(IndexError::Io {
                        path: self.library_root.join(&dir_rel).join(&tmp_name),
                        source,
                    });
                }
                copy_tmp = Some((tmp_file, tmp_name, tmp_identity));
            }

            let Some((ref tmp_file, ref tmp_name, tmp_identity)) = copy_tmp else {
                unreachable!("copy_tmp initialized above");
            };
            if let Some(hook) = publish_hooks.and_then(|h| h.before_rename.as_ref()) {
                hook(&dir_rel, tmp_name, &candidate);
            }
            match target_dir.rename_no_replace(tmp_file, tmp_name, tmp_identity, &candidate) {
                Ok(()) => {
                    // 临时件已原子更名为最终候选名，显式释放打开的写句柄（Windows 兼容）后再 fsync 目录。
                    drop(copy_tmp.take());
                    let published = PublishedConfinedFile {
                        rel_path: rel_path.clone(),
                        target_dir,
                        file_name: candidate,
                        identity: tmp_identity,
                    };
                    return finish_confined_publish(
                        pinned_root,
                        published,
                        &created_ancestors,
                        &self.library_root,
                        publish_hooks,
                    );
                }
                Err(platform::ConfinedPublishError::AlreadyExists) => continue,
                Err(e) => {
                    if let Some((f_owned, name_owned, id_owned)) = copy_tmp.take() {
                        drop(f_owned);
                        let _ = target_dir.unlink_if_same_identity(&name_owned, id_owned);
                    }
                    return Err(IndexError::Io {
                        path: self.library_root.join(&rel_path),
                        source: e.into_io_error(),
                    });
                }
            }
        }

        if let Some((f_owned, name_owned, id_owned)) = copy_tmp.take() {
            drop(f_owned);
            let _ = target_dir.unlink_if_same_identity(&name_owned, id_owned);
        }
        Err(IndexError::NameSpaceExhausted(name))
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
        if let Ok(pinned) = platform::PinnedLibraryRoot::open(&self.library_root) {
            let mut src_file = fs::File::open(&f.src_path).map_err(|source| IndexError::Io {
                path: f.src_path.clone(),
                source,
            })?;
            let src_stat =
                platform::stat_open_regular_file(&src_file).map_err(|e| IndexError::Io {
                    path: f.src_path.clone(),
                    source: confined_open_to_io(e),
                })?;
            let (hash, bytes) =
                hash_open_file_streaming(&mut src_file, None).map_err(|source| IndexError::Io {
                    path: f.src_path.clone(),
                    source,
                })?;
            let published = self.place_confined_blocking(
                &pinned,
                f,
                taken_at_ms,
                companion_target,
                &mut src_file,
                src_stat.identity,
                hash,
                bytes,
                None,
            )?;
            drop(src_file);
            let _ = fs::remove_file(&f.src_path);
            return Ok(published.rel_path);
        }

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

enum CopyVerifyError {
    HashMismatch { actual: [u8; 32] },
    Io(std::io::Error),
}

fn copy_and_verify_from_handle(
    src: &mut fs::File,
    dst: &mut fs::File,
    expected_hash: [u8; 32],
    expected_bytes: u64,
) -> std::result::Result<(), CopyVerifyError> {
    src.seek(SeekFrom::Start(0)).map_err(CopyVerifyError::Io)?;
    let mut hasher = blake3::Hasher::new();
    let mut buf = vec![0u8; STREAM_VERIFY_CHUNK_BYTES];
    let mut total = 0u64;
    loop {
        let n = src.read(&mut buf).map_err(CopyVerifyError::Io)?;
        if n == 0 {
            break;
        }
        dst.write_all(&buf[..n]).map_err(CopyVerifyError::Io)?;
        hasher.update(&buf[..n]);
        total = total.saturating_add(n as u64);
    }
    let actual = *hasher.finalize().as_bytes();
    if total != expected_bytes || actual != expected_hash {
        return Err(CopyVerifyError::HashMismatch { actual });
    }
    dst.flush().map_err(CopyVerifyError::Io)?;
    if let Ok(mtime) = src.metadata().and_then(|m| m.modified()) {
        let _ = dst.set_modified(mtime);
    }
    Ok(())
}

fn finish_confined_publish(
    pinned_root: &platform::PinnedLibraryRoot,
    published: PublishedConfinedFile,
    created_ancestors: &[platform::ConfinedDirHandle],
    library_root: &Path,
    publish_hooks: Option<&PublishTestHooks>,
) -> Result<PublishedConfinedFile> {
    if let Some(hook) = publish_hooks.and_then(|h| h.before_dir_fsync.as_ref()) {
        if let Err(source) = hook(&published.rel_path) {
            published.rollback();
            return Err(IndexError::Io {
                path: library_root.join(&published.rel_path),
                source,
            });
        }
    }
    if let Err(source) = published.target_dir.sync_dir() {
        published.rollback();
        return Err(IndexError::Io {
            path: library_root.join(&published.rel_path),
            source,
        });
    }
    for ancestor in created_ancestors.iter().rev() {
        if let Err(source) = ancestor.sync_dir() {
            published.rollback();
            return Err(IndexError::Io {
                path: library_root.join(&published.rel_path),
                source,
            });
        }
    }
    // 相对可信库根最终物理身份复核：若发布前持有的父目录已被外部移走，此处必失配并回滚，
    // 绝不登记错路径或签发回执。
    match pinned_root.stat_confined_regular_file(&published.rel_path) {
        Ok(st) if st.identity == published.identity => Ok(published),
        Ok(_) => {
            published.rollback();
            Err(IndexError::Io {
                path: library_root.join(&published.rel_path),
                source: std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "published path does not resolve to the published file identity",
                ),
            })
        }
        Err(e) => {
            published.rollback();
            Err(IndexError::Io {
                path: library_root.join(&published.rel_path),
                source: confined_open_to_io(e),
            })
        }
    }
}

fn confined_open_to_io(e: platform::ConfinedOpenError) -> std::io::Error {
    match e {
        platform::ConfinedOpenError::Io(io) => io,
        platform::ConfinedOpenError::NotFound => {
            std::io::Error::new(std::io::ErrorKind::NotFound, "confined path not found")
        }
        platform::ConfinedOpenError::PermissionDenied => {
            std::io::Error::new(std::io::ErrorKind::PermissionDenied, "permission denied")
        }
        platform::ConfinedOpenError::AlreadyExists => {
            std::io::Error::new(std::io::ErrorKind::AlreadyExists, "entry already exists")
        }
        other => std::io::Error::other(other.to_string()),
    }
}

async fn verify_single_rel_on_disk(
    pinned_root: &platform::PinnedLibraryRoot,
    expected_hash: &[u8; 32],
    rel_path: &str,
    expected_bytes_i64: i64,
) -> Option<VerifiedDurableCopy> {
    let expected_bytes = u64::try_from(expected_bytes_i64).ok()?;
    if expected_bytes == 0 {
        return None;
    }
    let (mut file, stat) = pinned_root.open_confined_regular_file(rel_path).ok()?;
    if stat.len != expected_bytes {
        return None;
    }
    let verified = tokio::task::block_in_place(|| {
        verify_open_file_blake3(&mut file, expected_bytes, expected_hash, None, None)
    })
    .ok()??;
    Some(VerifiedDurableCopy {
        asset_hash: *expected_hash,
        rel_path: rel_path.to_string(),
        bytes: expected_bytes,
        via_alias: false,
        identity: verified,
        held_file: file,
    })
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
