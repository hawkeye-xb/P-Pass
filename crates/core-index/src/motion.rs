//! Live Photo / Motion Photo 入库与重建共享判据与辅助方法（#2264）。

use std::path::Path;

use storage::{AssetMotion, AssetPair, Db, PairKind};

use crate::{albums_snapshot::sync_albums_snapshot_preserving_pairs, Result};

/// 拆分 `rel_path` 为 `(dir, stem, ext)`（`dir` 不带尾斜杠）。
pub(crate) fn split_rel_dir_stem_ext(rel_path: &str) -> (&str, &str, Option<&str>) {
    let (dir, name) = match rel_path.rsplit_once('/') {
        Some((d, f)) => (d, f),
        None => ("", rel_path),
    };
    let (stem, ext) = match name.rsplit_once('.') {
        Some((s, e)) if !s.is_empty() && !e.is_empty() => (s, Some(e)),
        _ => (name, None),
    };
    (dir, stem, ext)
}

pub fn same_dir_same_stem(a_rel: &str, b_rel: &str) -> bool {
    let (da, sa, _) = split_rel_dir_stem_ext(a_rel);
    let (db, sb, _) = split_rel_dir_stem_ext(b_rel);
    da == db && sa.eq_ignore_ascii_case(sb)
}

pub(crate) fn is_mov_companion_candidate(rel_path: &str, media_type: &str) -> bool {
    let (_, _, ext) = split_rel_dir_stem_ext(rel_path);
    match ext {
        Some(e) => e.eq_ignore_ascii_case("mov"),
        None => media_type == "video/quicktime",
    }
}

pub(crate) fn is_live_still_candidate(rel_path: &str, media_type: &str) -> bool {
    !is_mov_companion_candidate(rel_path, media_type) && media_type.starts_with("image/")
}

pub(crate) fn content_ids_compatible(a: Option<&str>, b: Option<&str>) -> bool {
    match (a, b) {
        (Some(x), Some(y)) => x.eq_ignore_ascii_case(y),
        (None, None) => true,
        _ => false,
    }
}

/// 由 `(primary_hash, companion_hash)` 推导确定性 `pair_id`，
/// 保证多次去重入库与删库 `rebuild` 产出同一主键且与 M1 快照幂等对齐。
pub(crate) fn deterministic_live_pair_id(primary_hash: &[u8], companion_hash: &[u8]) -> String {
    let mut hasher = blake3::Hasher::new();
    hasher.update(b"ppass-live-pair-v1:");
    hasher.update(primary_hash);
    hasher.update(companion_hash);
    let hex: String = hasher.finalize().as_bytes()[..16]
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    format!("live:{hex}")
}

/// 探测单文件 Android Motion Photo 偏移；只读容器头与 XMP 并做 `ftyp` 硬校验，绝不拆出第二份 MP4。
pub(crate) fn detect_asset_motion(path: &Path, media_type: &str) -> Option<AssetMotion> {
    let is_image = media_type.starts_with("image/")
        || core_media::detect_media_kind(path) == Some(core_media::DetectedKind::Image);
    if !is_image {
        return None;
    }
    let clip = core_media::probe_motion_photo(path)?;
    Some(AssetMotion {
        offset: clip.offset,
        bytes: clip.length,
        kind: PairKind::MotionPhoto,
    })
}

/// 幂等写入 `asset_pair` 并在确实新增/变更时刷新 `.ppf/albums.json` 快照（若 `.ppf/` 存在）。
pub(crate) async fn upsert_pair_and_sync(
    db: &Db,
    library_root: &Path,
    pair: &AssetPair,
) -> Result<()> {
    let already = db
        .get_pair_by_primary(&pair.primary_hash)
        .await?
        .is_some_and(|existing| {
            existing.companion_hash == pair.companion_hash && existing.pair_kind == pair.pair_kind
        });
    db.upsert_asset_pair(pair).await?;
    if !already {
        sync_albums_snapshot_preserving_pairs(db, library_root).await?;
    }
    Ok(())
}

/// 核验一组已有 `asset_pair` 在当前磁盘路径上是否仍然有效（#2264）：
/// - 双侧物理文件均必须存在；
/// - 若双侧文件均带有同一 Apple `ContentIdentifier`，即便跨目录或已改名也视为有效；
/// - 否则若同目录同词干且未出现单侧缺失/CID 冲突则视为有效；
/// - 未发生位移的非 `live:` 显式/快照配对予以保留（除非双侧 CID 明确冲突）。
pub async fn is_live_pair_still_valid(
    library_root: &Path,
    pair_id: &str,
    pair_kind: PairKind,
    primary_rel: &str,
    companion_rel: &str,
    moved_apart: bool,
) -> bool {
    let root = library_root.to_path_buf();
    let p_rel = primary_rel.to_string();
    let c_rel = companion_rel.to_string();
    let pid = pair_id.to_string();
    tokio::task::spawn_blocking(move || {
        let p_abs = root.join(&p_rel);
        let c_abs = root.join(&c_rel);
        if !p_abs.exists() || !c_abs.exists() {
            return false;
        }
        if pair_kind != PairKind::LivePhoto {
            return true;
        }
        let same_stem = same_dir_same_stem(&p_rel, &c_rel);
        let p_cid = core_media::read_content_identifier(&p_abs);
        let c_cid = core_media::read_content_identifier(&c_abs);
        match (p_cid.as_deref(), c_cid.as_deref()) {
            (Some(a), Some(b)) => a.eq_ignore_ascii_case(b),
            _ if same_stem && p_cid.is_none() && c_cid.is_none() => true,
            _ if !moved_apart && !pid.starts_with("live:") => true,
            _ => false,
        }
    })
    .await
    .unwrap_or(false)
}

/// 针对单个已入库资产，尝试在同目录同词干范围内查找另一半并注册 Live Photo 配对。
pub(crate) async fn pair_same_dir_stem_for_asset(
    db: &Db,
    library_root: &Path,
    hash: &[u8],
    rel_path: &str,
    media_type: &str,
    src_device: &[u8],
    now_ms: i64,
) -> Result<()> {
    let is_mov = is_mov_companion_candidate(rel_path, media_type);
    let is_still = is_live_still_candidate(rel_path, media_type);
    if !is_mov && !is_still {
        return Ok(());
    }
    // 快路：已参与配对时直接跳过磁盘读取（避免 watcher 复检产生多余 I/O）。
    if is_mov && db.get_pair_by_companion(hash).await?.is_some() {
        return Ok(());
    }
    if is_still && db.get_pair_by_primary(hash).await?.is_some() {
        return Ok(());
    }

    let (dir, stem, _) = split_rel_dir_stem_ext(rel_path);
    let siblings = db.list_assets_in_dir(dir).await?;
    let candidates: Vec<storage::Asset> = siblings
        .into_iter()
        .filter(|s| {
            if s.hash == hash {
                return false;
            }
            let (_, cand_stem, _) = split_rel_dir_stem_ext(&s.rel_path);
            if !cand_stem.eq_ignore_ascii_case(stem) {
                return false;
            }
            if is_mov {
                is_live_still_candidate(&s.rel_path, &s.media_type)
            } else {
                is_mov_companion_candidate(&s.rel_path, &s.media_type)
            }
        })
        .collect();
    if candidates.is_empty() {
        return Ok(());
    }

    let self_abs = library_root.join(rel_path);
    let cand_paths: Vec<(storage::Asset, std::path::PathBuf)> = candidates
        .into_iter()
        .map(|c| {
            let p = library_root.join(&c.rel_path);
            (c, p)
        })
        .collect();

    let matched = tokio::task::spawn_blocking(move || {
        let self_cid = core_media::read_content_identifier(&self_abs);
        for (cand, cand_abs) in cand_paths {
            let cand_cid = core_media::read_content_identifier(&cand_abs);
            if content_ids_compatible(self_cid.as_deref(), cand_cid.as_deref()) {
                return Some(cand);
            }
        }
        None
    })
    .await
    .expect("motion pairing probe panicked");

    if let Some(partner) = matched {
        let (primary_hash, companion_hash, pair_dev) = if is_mov {
            (partner.hash, hash.to_vec(), partner.src_device)
        } else {
            (hash.to_vec(), partner.hash, src_device.to_vec())
        };
        let pair = AssetPair {
            pair_id: deterministic_live_pair_id(&primary_hash, &companion_hash),
            pair_kind: PairKind::LivePhoto,
            primary_hash,
            companion_hash,
            src_device: pair_dev,
            created_at: now_ms,
        };
        upsert_pair_and_sync(db, library_root, &pair).await?;
    }
    Ok(())
}
