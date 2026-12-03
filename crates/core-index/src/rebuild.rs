//! Rebuild: ADR-006 made executable — wipe the asset table and re-derive
//! every row from the files under `originals/` alone.
//!
//! 契约 (T-012): `rebuild(db, library_root, local_node_id)` 清 asset 表 →
//! 全量重扫入库。
//! Every field of an asset row is recomputed from the tree:
//! `src_device` from the `<deviceId>` directory (full NodeId hex), falling
//! back to **本机** for anything outside that layout,
//! `taken_at` from EXIF with mtime fallback (same rules as ingest),
//! `media_type` from the file extension.
//!
//! 用户手放的文件（不在 canonical `<deviceId>/<yyyy>/<mm>/` 布局里）照样
//! 入索引，`src_device` = **本机**（2026-08-21 用户裁决）。
//!
//! 为什么是本机而不是空：这类文件没有走过我们的上传协议，它出现在库里
//! 只能是有人用本机的文件系统权限放进去的——归本机是诚实的推断，而且
//! **这条规则目录树自己就能重现**（重建总在本机上跑，本机身份现成），
//! 所以 ADR-006「光靠目录树就能完整重建索引」这条铁律不用破。空值更
//! 保守，但会让「只看我的 / 只看家人的」筛选器算不出归属、把照片藏起来
//! ——对家庭相册来说那是更坏的结果。
//!
//! ⚠️ 要记账的漂移：把整个库搬到**新机器**上重建，这些文件会被归到新
//! 机器名下。内容与时间线不受影响，只影响「谁的照片」这一栏。
//!
//! 归属口径必须与 `ingest` 一致（watcher 发现库内文件时传的 src_device
//! 就是本机 node_id）——严格入库 + 宽容重建的话，重建一次库的语义就变了。
//!
//! Known, accepted drift vs. the original ingest: a client-provided MIME
//! type that disagrees with the file extension is not recoverable, and
//! `added_at` is the rebuild time — both are index metadata, not content
//! truth.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

use storage::{Asset, AssetPair, AssetSource, AuditEntry, Db, PairKind};

use crate::{
    albums_snapshot::{
        restore_albums_from_snapshot_if_empty, restore_pairs_from_snapshot,
        sync_albums_snapshot_preserving_pairs,
    },
    ingest, motion, IndexError, ResidueSweep, Result,
};

const MOTION_BACKFILL_META_KEY: &str = "m25_motion_backfill_v1";

/// What a rebuild did. `duplicates` counts extra on-disk copies of content
/// already indexed this run — the first path (lexicographic) wins the row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RebuildReport {
    pub indexed: u64,
    pub duplicates: u64,
}

/// IDX-01: what one orphan-adoption pass did. Deliberately **not**
/// [`RebuildReport`]: after a wipe, "skipped" can only mean "a second
/// on-disk copy of content this very run already indexed"; incrementally
/// it overwhelmingly means "already in the index, nothing to do". Same
/// number, different fact — reusing the field name would make every
/// reader of the hourly report draw the wrong conclusion.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AdoptReport {
    /// Files on disk that had no index row and now have one.
    pub adopted: u64,
    /// Files whose content was already indexed — the healthy steady state.
    pub already_indexed: u64,
    /// #1047: 0-byte files left alone — never adopted, never deleted. An
    /// empty file is not a photo, but it also cannot be proven to be ours
    /// (a user may have dropped it there), so the only safe move is to skip.
    pub skipped_empty: u64,
}

/// Clear the asset table and re-index everything under
/// `<library_root>/originals`. A missing `originals/` yields an empty
/// index, not an error (a fresh library is a valid library). Hidden
/// entries (`.DS_Store`, dotdirs) are skipped. One audit row records the
/// reconciliation with `actor = None` — the filesystem cannot say who.
pub async fn rebuild(db: &Db, library_root: &Path, local_node_id: &[u8]) -> Result<RebuildReport> {
    db.clear_assets().await?;

    let scan = index_missing_files(db, library_root, local_node_id).await?;
    // #2149：若删过 index.sqlite（或新机首次开库）导致 album 表为空，从库盘 .ppf/albums.json
    // 自动恢复相册、条目与 albums_rev；若只是原地 rebuild，album_item 未设外键级联本就保留，
    // count_albums > 0 时此步 O(1) 幂等跳过。
    restore_albums_from_snapshot_if_empty(db, library_root).await?;
    // #2264：优先从 `.ppf/albums.json` 恢复 Live Photo 配对，再对未配对资产按
    // Apple ContentIdentifier 与同目录同词干规则兜底重建（Android Motion Photo 的
    // `motion_*` 列已在 `index_missing_files` 扫描阶段通过容器头/XMP 重算入库）。
    restore_pairs_from_snapshot(db, library_root).await?;
    rebuild_fallback_pairings(db, library_root).await?;
    db.set_library_meta(MOTION_BACKFILL_META_KEY, "1").await?;

    let report = RebuildReport {
        indexed: scan.inserted,
        duplicates: scan.skipped,
    };

    db.append_audit(&AuditEntry::local(
        unix_ms_now(),
        None,
        "index.rebuild",
        None,
        Some(
            serde_json::json!({
                "indexed": report.indexed,
                "duplicates": report.duplicates,
            })
            .to_string(),
        ),
    ))
    .await?;
    Ok(report)
}

/// IDX-01: adopt files that are on disk under `originals/` but have no
/// index row — **without touching the rows that are already there**.
///
/// 这是 ADR-006「originals 是真相」缺失的那一半。`Reconcile`（SYNC-01）
/// 早就在做另一半（行在、文件没了 → 删行），但没有人做「文件在、行没了
/// → 补行」，于是索引一旦丢失，照片就永久看不见——真实事故见 IDX-01 卡。
///
/// 与 [`rebuild`] 共用同一个扫描循环，唯一的差别就是**不清表**：
/// `added_at` / `width` / `height` / `thumb_state` 对现存行一字不动，
/// 所以这个函数可以每小时跑、可以开机跑，而 `rebuild` 不行。
///
/// ⚠️ 安全前提（IDX-01 卡里逐条核实过）：本仓**没有**任何「删索引行但把
/// 文件留在 `originals/` 里」的产品路径——三处删除全部先确认文件已消失。
/// 哪天新增了这种功能（产品级删除/隐藏），这个函数会在下次收编时把它
/// 复活，届时必须先给它接上墓碑判据再继续自动跑。
pub async fn adopt_orphans(
    db: &Db,
    library_root: &Path,
    local_node_id: &[u8],
) -> Result<AdoptReport> {
    let scan = index_missing_files(db, library_root, local_node_id).await?;
    let backfill_done = db
        .get_library_meta(MOTION_BACKFILL_META_KEY)
        .await?
        .as_deref()
        == Some("1");
    if !backfill_done {
        backfill_missing_motion_columns(db, library_root).await?;
    }
    if !backfill_done || scan.inserted > 0 {
        // #2264：生产侧删库重建/升级恢复实际走 `Reconcile::run_once -> adopt_orphans`；
        // 必须先从 `.ppf/albums.json` 恢复既有配对，再做 ContentIdentifier / 同目录同词干兜底，
        // 绝不能在未恢复前就回写覆盖快照。
        restore_pairs_from_snapshot(db, library_root).await?;
        rebuild_fallback_pairings(db, library_root).await?;
    }
    if !backfill_done {
        db.set_library_meta(MOTION_BACKFILL_META_KEY, "1").await?;
    }
    let report = AdoptReport {
        adopted: scan.inserted,
        already_indexed: scan.skipped,
        skipped_empty: scan.empty,
    };

    // WATCH-07 的噪声纪律：这个函数每小时跑一轮，稳态就是「一条没收」——
    // 那种情况写审计等于每小时刷一行屏。只有真收编了才记。
    if report.adopted > 0 {
        db.append_audit(&AuditEntry::local(
            unix_ms_now(),
            None,
            "index.adopted",
            None,
            Some(
                serde_json::json!({
                    "adopted": report.adopted,
                    "already_indexed": report.already_indexed,
                })
                .to_string(),
            ),
        ))
        .await?;
    }
    Ok(report)
}

/// What one [`index_missing_files`] scan did.
struct ScanOutcome {
    inserted: u64,
    skipped: u64,
    empty: u64,
}

/// The scan shared by [`rebuild`] and [`adopt_orphans`]: walk
/// `<library_root>/originals` and insert a row for every file whose
/// content is not indexed yet. Returns `(inserted, skipped)`.
async fn index_missing_files(
    db: &Db,
    library_root: &Path,
    local_node_id: &[u8],
) -> Result<ScanOutcome> {
    let originals = library_root.join("originals");
    let mut files = Vec::new();
    if originals.is_dir() {
        collect_files(&originals, &mut files)?;
    }
    // Lexicographic order makes the duplicate-content winner deterministic.
    files.sort();

    let mut inserted = 0u64;
    let mut skipped = 0u64;
    let mut empty = 0u64;
    for (path, media_type) in &files {
        // #1047: 0 字节文件不是照片，不收编。入库被杀在「占位」与「写完」之间
        // 的老版本会留下占着最终文件名的 0 字节文件，旧逻辑把它按空内容的
        // hash 收成一条正式资产（时间线上出现打不开的「照片」）。
        // 只跳过、不删：这种文件与用户自己放进库里的空文件在磁盘上无法区分，
        // 删除没有安全的判据。
        let len = fs::metadata(path)
            .map_err(|source| IndexError::Io {
                path: path.clone(),
                source,
            })?
            .len();
        if len == 0 {
            empty += 1;
            continue;
        }
        let hash = crate::hash_file(path)?;
        let rel_path = rel_path_of(library_root, path)?;
        let src_device = device_of(&rel_path, local_node_id);
        let file_name = path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| "unnamed.bin".into());
        let now_ms = unix_ms_now();
        if let Some(existing) = db.get_asset(&hash).await? {
            let primary_alive = library_root.join(&existing.rel_path).exists();
            if !primary_alive {
                // WATCH-03 / 多副本兜底：索引里记录的原主路径已不在磁盘上，而本次扫描发现了存活同内容路径，
                // 直接将存活路径晋升为新主路径（并保留原主路径上的逻辑来源记录），无需先删行再插行。
                db.promote_asset_path(&hash, &existing.rel_path, &rel_path)
                    .await?;
            }
            // 若该路径就是主路径（或刚由失联主路径晋升而来），沿用 `existing.src_device` 幂等兜底，
            // 避免每小时 `adopt_orphans` 用路径推断出的 `local_node_id` 污染已入库资产的设备归属；
            // 仅当原主路径仍存活且 `rel_path != existing.rel_path`（确为第二份物理副本）时按路径登记副本来历。
            let recorded_device = if primary_alive && existing.rel_path != rel_path {
                src_device
            } else {
                existing.src_device
            };
            db.upsert_asset_source(&AssetSource {
                hash: hash.to_vec(),
                rel_path,
                src_device: recorded_device,
                file_name,
                source_kind: "library".into(),
                source_album: None,
                added_at: now_ms,
            })
            .await?;
            skipped += 1;
            continue;
        }
        let meta = fs::metadata(path).map_err(|source| IndexError::Io {
            path: path.clone(),
            source,
        })?;
        // IDX-03: 与 `ingest.rs` 逐字同一口径的 header-only probe。这里曾经
        // 硬写 `None`，而同一个插入块里的 `taken_at` 是实算的——于是所有经
        // adopt/rebuild 入库的行（手放进 originals/ 的文件、索引丢失后被重新
        // 收编的文件）尺寸永远是 NULL，UI 一路兜成 `0×0`。
        //
        // ⚠️ 这里只补上了两条入库路径中的一条。`ingest` 那条另有一处独立
        // 缺陷：它探的是 `f.src_path`，而 flow 投递给它的是 staging 里那个
        // **没有扩展名**的文件（`flow_delivery.rs` 的 `staged_path`），
        // `image::image_dimensions` 只按扩展名认格式，于是手机推上来的照片
        // 在 ingest 侧同样恒为 NULL。那处不在 IDX-03 范围内，另开卡。
        //
        // 开销（卡面判断 ①）：只在**新插入行**上跑，已在册的行连这段都到不了
        // （上面 `get_asset` 就 continue 了）。而这个循环对每个文件本来就已经
        // 付了一次全文件 `hash_file`，新行还要再付一次 EXIF 解析；只读文件头的
        // probe 比两者都便宜。每小时那一轮的稳态是「一条没收」= 零次 probe。
        // M1 #2150: 与 `ingest.rs` 统一走 `core_media::probe_media`（内容魔数 +
        // 方向修正宽高 + MP4/MOV 时长），零像素解码；确实无头部尺寸的异体编码仍诚实记 None。
        let probed = core_media::probe_media(path);
        let motion_path = path.clone();
        let motion_mime = (*media_type).to_string();
        let motion = tokio::task::spawn_blocking(move || {
            motion::detect_asset_motion(&motion_path, &motion_mime)
        })
        .await
        .expect("motion photo probe panicked");
        let width = probed.width.map(i64::from);
        let height = probed.height.map(i64::from);
        let duration_ms = probed.duration_ms.and_then(|d| i64::try_from(d).ok());
        let insert = db
            .insert_asset_with_motion(
                &Asset {
                    hash: hash.to_vec(),
                    rel_path: rel_path.clone(),
                    media_type: (*media_type).into(),
                    bytes: meta.len() as i64,
                    taken_at: Some(ingest::taken_at_ms(path, None)?),
                    width,
                    height,
                    src_device: src_device.clone(),
                    added_at: now_ms,
                    thumb_state: 0,
                    duration_ms,
                    thumbhash: None,
                    meta_state: 0,
                },
                motion.as_ref(),
            )
            .await;
        match insert {
            Ok(()) => {
                db.upsert_asset_source(&AssetSource {
                    hash: hash.to_vec(),
                    rel_path,
                    src_device,
                    file_name,
                    source_kind: "library".into(),
                    source_album: None,
                    added_at: now_ms,
                })
                .await?;
                inserted += 1;
            }
            // IDX-01: `insert_asset` 撞主键就报错（它的契约是"重复 = 逻辑
            // bug"），对一次性的 rebuild 成立，但 adopt 要和 ingest 长期
            // 并存——`get_asset` 与 insert 之间真有窗口。窗口输了不是错误，
            // 是"别人先落库了"，按跳过处理；**只有确认对方真的落了行才
            // 咽下这个错**，否则原样上抛，不拿竞态当万能借口。
            Err(_) if db.get_asset(&hash).await?.is_some() => {
                db.upsert_asset_source(&AssetSource {
                    hash: hash.to_vec(),
                    rel_path,
                    src_device,
                    file_name,
                    source_kind: "library".into(),
                    source_album: None,
                    added_at: now_ms,
                })
                .await?;
                skipped += 1;
            }
            Err(e) => return Err(e.into()),
        }
    }
    Ok(ScanOutcome {
        inserted,
        skipped,
        empty,
    })
}

async fn backfill_missing_motion_columns(db: &Db, library_root: &Path) -> Result<()> {
    let missing = db.list_images_missing_motion().await?;
    if missing.is_empty() {
        return Ok(());
    }
    let root = library_root.to_path_buf();
    let detected = tokio::task::spawn_blocking(move || {
        let mut updates = Vec::new();
        for (hash, rel_path, media_type) in missing {
            let abs = root.join(&rel_path);
            if abs.is_file() {
                if let Some(m) = motion::detect_asset_motion(&abs, &media_type) {
                    updates.push((hash, m));
                }
            }
        }
        updates
    })
    .await
    .expect("motion backfill probe panicked");
    for (hash, m) in detected {
        db.set_asset_motion(&hash, Some(&m)).await?;
    }
    Ok(())
}

#[derive(Clone)]
struct FallbackCandidate {
    hash: Vec<u8>,
    rel_path: String,
    src_device: Vec<u8>,
    content_id: Option<String>,
}

/// 当 `.ppf/albums.json` 缺失或未覆盖全部 Live Photo 时，按以下顺序为剩余未配对资产重建 `asset_pair`：
/// 1. 读取 Apple QuickTime / EXIF `ContentIdentifier` 精确匹配（即便文件被跨目录移动或重命名也能配回）；
/// 2. 对两端均无 `ContentIdentifier` 的剩余文件，按同目录同词干（`HEIC/JPG` + `.MOV`）匹配。
async fn rebuild_fallback_pairings(db: &Db, library_root: &Path) -> Result<()> {
    let existing = db.list_asset_pairs().await?;
    let mut paired_hashes: HashSet<Vec<u8>> = HashSet::with_capacity(existing.len() * 2);
    for p in existing {
        paired_hashes.insert(p.primary_hash);
        paired_hashes.insert(p.companion_hash);
    }

    let raw = db.list_asset_pairing_candidates().await?;
    let mut still_specs = Vec::new();
    let mut mov_specs = Vec::new();
    for (hash, rel_path, media_type, src_device) in raw {
        if paired_hashes.contains(&hash) {
            continue;
        }
        if motion::is_live_still_candidate(&rel_path, &media_type) {
            still_specs.push((hash, rel_path, src_device));
        } else if motion::is_mov_companion_candidate(&rel_path, &media_type) {
            mov_specs.push((hash, rel_path, src_device));
        }
    }
    if still_specs.is_empty() || mov_specs.is_empty() {
        return Ok(());
    }

    let root = library_root.to_path_buf();
    let (stills, movs) = tokio::task::spawn_blocking(move || {
        let load = |specs: Vec<(Vec<u8>, String, Vec<u8>)>| -> Vec<FallbackCandidate> {
            specs
                .into_iter()
                .map(|(hash, rel_path, src_device)| {
                    let abs = root.join(&rel_path);
                    let content_id = core_media::read_content_identifier(&abs);
                    FallbackCandidate {
                        hash,
                        rel_path,
                        src_device,
                        content_id,
                    }
                })
                .collect()
        };
        (load(still_specs), load(mov_specs))
    })
    .await
    .expect("rebuild content_id scan panicked");

    let mut movs_by_cid: HashMap<String, Vec<usize>> = HashMap::new();
    for (idx, m) in movs.iter().enumerate() {
        if let Some(cid) = &m.content_id {
            movs_by_cid
                .entry(cid.to_ascii_lowercase())
                .or_default()
                .push(idx);
        }
    }

    let mut used_stills = HashSet::new();
    let mut used_movs = HashSet::new();
    let mut to_insert = Vec::new();
    let now_ms = unix_ms_now();

    // Pass 1: Apple ContentIdentifier 精确匹配（优先选同目录同词干，否则取首个命中）
    for (s_idx, still) in stills.iter().enumerate() {
        let Some(cid) = &still.content_id else {
            continue;
        };
        let Some(candidates) = movs_by_cid.get(&cid.to_ascii_lowercase()) else {
            continue;
        };
        let picked = candidates
            .iter()
            .copied()
            .filter(|m_idx| !used_movs.contains(m_idx))
            .max_by_key(|m_idx| {
                motion::same_dir_same_stem(&still.rel_path, &movs[*m_idx].rel_path)
            });
        if let Some(m_idx) = picked {
            used_stills.insert(s_idx);
            used_movs.insert(m_idx);
            let mov = &movs[m_idx];
            to_insert.push(AssetPair {
                pair_id: motion::deterministic_live_pair_id(&still.hash, &mov.hash),
                pair_kind: PairKind::LivePhoto,
                primary_hash: still.hash.clone(),
                companion_hash: mov.hash.clone(),
                src_device: still.src_device.clone(),
                created_at: now_ms,
            });
        }
    }

    // Pass 2: 无 ContentIdentifier 的剩余候选按同目录同词干兜底
    let mut movs_by_dir_stem: HashMap<(String, String), Vec<usize>> = HashMap::new();
    for (m_idx, m) in movs.iter().enumerate() {
        if used_movs.contains(&m_idx) || m.content_id.is_some() {
            continue;
        }
        let (dir, stem, _) = motion::split_rel_dir_stem_ext(&m.rel_path);
        movs_by_dir_stem
            .entry((dir.to_string(), stem.to_ascii_lowercase()))
            .or_default()
            .push(m_idx);
    }
    for (s_idx, still) in stills.iter().enumerate() {
        if used_stills.contains(&s_idx) || still.content_id.is_some() {
            continue;
        }
        let (dir, stem, _) = motion::split_rel_dir_stem_ext(&still.rel_path);
        let Some(candidates) = movs_by_dir_stem.get(&(dir.to_string(), stem.to_ascii_lowercase()))
        else {
            continue;
        };
        if let Some(m_idx) = candidates
            .iter()
            .copied()
            .find(|m_idx| !used_movs.contains(m_idx))
        {
            used_stills.insert(s_idx);
            used_movs.insert(m_idx);
            let mov = &movs[m_idx];
            to_insert.push(AssetPair {
                pair_id: motion::deterministic_live_pair_id(&still.hash, &mov.hash),
                pair_kind: PairKind::LivePhoto,
                primary_hash: still.hash.clone(),
                companion_hash: mov.hash.clone(),
                src_device: still.src_device.clone(),
                created_at: now_ms,
            });
        }
    }

    if !to_insert.is_empty() {
        for pair in &to_insert {
            db.upsert_asset_pair(pair).await?;
        }
        sync_albums_snapshot_preserving_pairs(db, library_root).await?;
    }
    Ok(())
}

/// #1047 / #1183: 清掉入库被打断留下的临时文件。运行期随时可跑（#1183 起在后台跑）。
///
/// **判据（全部满足才删）**：
/// 1. 位于 `<library_root>/originals/` 之下的普通文件（符号链接不跟、不删；目录不删）；
/// 2. 文件名严格匹配入库临时名 `.ppf-ingest-<随机>.part`（前缀与后缀同时匹配）；
/// 3. 名字里的 pid（`.ppf-ingest-<pid>-<纳秒>.part`）不是本进程——本进程的临时文件可能
///    正在写，属于「正在进行的操作」（#1183；之前靠「只在启动、任何入库开始之前跑」保证）；
/// 4. 索引里没有任何一行指向这个路径。
///
/// 不按「0 字节」「内容残缺」「mtime」等内容特征判断——用户自己放进库里的
/// 文件（含空文件、残缺文件）在内容上与残留无法区分，误删就是删用户数据。
/// 临时文件永远是**复制出来的副本**（源文件在入库完成前一直留在 staging），
/// 所以删掉它不会丢任何数据。
pub async fn sweep_ingest_residue(db: &Db, library_root: &Path) -> Result<ResidueSweep> {
    let originals = library_root.join("originals");
    let candidates = tokio::task::spawn_blocking(move || -> Result<Vec<(PathBuf, u64)>> {
        // `originals` 本身是符号链接（库外）或不存在：不进去。
        match fs::symlink_metadata(&originals) {
            Ok(m) if m.is_dir() => {}
            _ => return Ok(Vec::new()),
        }
        let mut candidates = Vec::new();
        collect_ingest_temps(&originals, &mut candidates)?;
        Ok(candidates)
    })
    .await
    .map_err(|e| IndexError::Io {
        path: library_root.join("originals"),
        source: std::io::Error::other(e.to_string()),
    })??;
    let me = std::process::id();
    let mut out = ResidueSweep::default();
    for (path, len) in candidates {
        let name = path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default();
        if ingest::ingest_temp_pid(&name) == Some(me) {
            out.kept.push(("-".into(), "in_flight"));
            continue;
        }
        let rel = rel_path_of(library_root, &path)?;
        if db.hash_at_rel_path(&rel).await?.is_some() {
            out.kept.push(("-".into(), "indexed"));
            continue;
        }
        match fs::remove_file(&path) {
            Ok(()) => {
                out.removed += 1;
                out.freed_bytes += len;
            }
            Err(_) => out.kept.push(("-".into(), "remove_failed")),
        }
    }
    Ok(out)
}

/// Like [`collect_files`] but matches only temp names, and does descend into
/// nothing it cannot prove is a plain directory (no symlink following).
fn collect_ingest_temps(dir: &Path, out: &mut Vec<(PathBuf, u64)>) -> Result<()> {
    let io_err = |source| IndexError::Io {
        path: dir.to_path_buf(),
        source,
    };
    for entry in fs::read_dir(dir).map_err(io_err)? {
        let entry = entry.map_err(io_err)?;
        let kind = entry.file_type().map_err(io_err)?;
        if kind.is_dir() {
            collect_ingest_temps(&entry.path(), out)?;
        } else if kind.is_file()
            && entry
                .file_name()
                .to_str()
                .is_some_and(ingest::is_ingest_temp_name)
        {
            let len = entry.metadata().map(|m| m.len()).unwrap_or(0);
            out.push((entry.path(), len));
        }
    }
    Ok(())
}

/// Depth-first listing of media files (#1044 B3: the shared table behind
/// [`crate::media_kind`] is the only judge — `Thumbs.db`/`desktop.ini`/`notes.txt` never enter the
/// index), skipping hidden names.
fn collect_files(dir: &Path, out: &mut Vec<(PathBuf, &'static str)>) -> Result<()> {
    let io_err = |source| IndexError::Io {
        path: dir.to_path_buf(),
        source,
    };
    for entry in fs::read_dir(dir).map_err(io_err)? {
        let entry = entry.map_err(io_err)?;
        if entry.file_name().to_string_lossy().starts_with('.') {
            continue;
        }
        let path = entry.path();
        let kind = entry.file_type().map_err(io_err)?;
        if kind.is_dir() {
            collect_files(&path, out)?;
        } else if kind.is_file() {
            if let Some(media_type) = crate::media_type_for(&path) {
                out.push((path, media_type));
            }
        }
    }
    Ok(())
}

/// Library-relative path with `/` separators on every platform — the form
/// stored in `asset.rel_path`.
fn rel_path_of(root: &Path, path: &Path) -> Result<String> {
    let rel = path.strip_prefix(root).map_err(|_| IndexError::Io {
        path: path.to_path_buf(),
        source: std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "file is outside the library root",
        ),
    })?;
    Ok(rel
        .components()
        .map(|c| c.as_os_str().to_string_lossy())
        .collect::<Vec<_>>()
        .join("/"))
}

/// `src_device` back out of `originals/<deviceId>/…`: the full 64-hex-char
/// directory decodes to the 32-byte NodeId. Anything else（用户手放的文件、
/// 外来布局）归 **本机**——见模块注释的裁决与理由。
fn device_of(rel_path: &str, local_node_id: &[u8]) -> Vec<u8> {
    let dir = rel_path.split('/').nth(1).unwrap_or_default();
    if dir.len() != 64 {
        return local_node_id.to_vec();
    }
    let mut id = Vec::with_capacity(32);
    let b = dir.as_bytes();
    for i in (0..64).step_by(2) {
        let Ok(byte) = u8::from_str_radix(std::str::from_utf8(&b[i..i + 2]).unwrap_or(""), 16)
        else {
            return local_node_id.to_vec();
        };
        id.push(byte);
    }
    id
}

fn unix_ms_now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    const LOCAL: [u8; 32] = [0xcc; 32];

    #[test]
    fn device_of_decodes_full_node_id() {
        let hex = "ab".repeat(32);
        assert_eq!(
            device_of(&format!("originals/{hex}/2026/07/a.jpg"), &LOCAL),
            vec![0xab; 32],
            "canonical 布局：设备身份从目录名解码，不受本机身份影响"
        );
    }

    #[test]
    fn device_of_falls_back_to_local_outside_the_canonical_layout() {
        // 太短、非 hex、或压根没有子目录 → 归本机（2026-08-21 裁决）。
        for rel in [
            "originals/abcd/2026/07/a.jpg",
            "originals/我的婚礼/a.jpg",
            "originals/dropped.jpg",
            "originals",
        ] {
            assert_eq!(device_of(rel, &LOCAL), LOCAL.to_vec(), "rel = {rel}");
        }
        let not_hex = "zz".repeat(32);
        assert_eq!(
            device_of(&format!("originals/{not_hex}/a.jpg"), &LOCAL),
            LOCAL.to_vec(),
            "长度对但不是 hex 也归本机"
        );
    }
}
