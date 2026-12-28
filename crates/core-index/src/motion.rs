//! Live Photo / Motion Photo 入库与重建共享判据与辅助方法（#2264）。

use std::io::{self, BufReader, Read, Seek, SeekFrom};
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

// 媒体解析器将格式不匹配和底层 I/O 故障都折叠为 None。只在核验已有配对时
// 记录首个底层错误，避免 EXIF / HEIF 等解析分支的回退掩盖故障。
struct CheckedReader<R> {
    inner: R,
    error: Option<io::Error>,
}

impl<R> CheckedReader<R> {
    fn record<T>(&mut self, result: io::Result<T>) -> io::Result<T> {
        result.map_err(|err| {
            let kind = err.kind();
            self.error.get_or_insert(err);
            kind.into()
        })
    }
}

impl<R: Read> Read for CheckedReader<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let result = self.inner.read(buf);
        self.record(result)
    }

    fn read_exact(&mut self, buf: &mut [u8]) -> io::Result<()> {
        let result = self.inner.read_exact(buf);
        self.record(result)
    }
}

impl<R: Seek> Seek for CheckedReader<R> {
    fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> {
        let result = self.inner.seek(pos);
        self.record(result)
    }
}

fn checked_content_id(reader: impl Read + Seek) -> io::Result<Option<String>> {
    let mut reader = CheckedReader {
        inner: reader,
        error: None,
    };
    let cid = core_media::read_content_identifier_reader(&mut reader);
    match reader.error {
        Some(err) => Err(err),
        None => Ok(cid),
    }
}

enum PairFile {
    Missing,
    Present(Option<String>),
}

fn probe_pair_file(
    path: &Path,
    read_cid: bool,
    open: impl FnOnce(&Path) -> io::Result<std::fs::File>,
) -> io::Result<PairFile> {
    match std::fs::metadata(path) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(PairFile::Missing),
        Err(e) => return Err(e),
        Ok(meta) if !meta.is_file() => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "expected regular file",
            ))
        }
        Ok(_) => {}
    }
    // stat 后文件消失也是本轮不确定，不能将打开失败当成已确认缺失。
    let cid = if read_cid {
        checked_content_id(BufReader::new(open(path)?))?
    } else {
        None
    };
    Ok(PairFile::Present(cid))
}

async fn run_pair_probe(
    probe: impl FnOnce() -> io::Result<bool> + Send + 'static,
) -> io::Result<bool> {
    tokio::task::spawn_blocking(probe)
        .await
        .map_err(io::Error::other)?
}

/// 核验一组已有 `asset_pair` 在当前磁盘路径上是否仍然有效（#2264）：
/// - 双侧物理文件均必须存在；
/// - 若双侧文件均带有同一 Apple `ContentIdentifier`，即便跨目录或已改名也视为有效；
/// - 否则若同目录同词干且未出现单侧缺失/CID 冲突则视为有效；
/// - 未发生位移的非 `live:` 显式/快照配对予以保留（除非双侧 CID 明确冲突）。
///
/// `Err` 表示本轮无法确认，调用方必须保留配对。
pub async fn is_live_pair_still_valid(
    library_root: &Path,
    pair_id: &str,
    pair_kind: PairKind,
    primary_rel: &str,
    companion_rel: &str,
    moved_apart: bool,
) -> io::Result<bool> {
    let primary = library_root.join(primary_rel);
    let companion = library_root.join(companion_rel);
    let same_stem = same_dir_same_stem(primary_rel, companion_rel);
    let explicit = !moved_apart && !pair_id.starts_with("live:");
    run_pair_probe(move || {
        let live = pair_kind == PairKind::LivePhoto;
        // 一端缺失也须探测另一端；不确定优先于缺失。
        let probe = |path: &Path| {
            probe_pair_file(path, live, |p| std::fs::File::open(p))
                .map_err(|err| io::Error::new(err.kind(), format!("{}: {err}", path.display())))
        };
        let (PairFile::Present(p), PairFile::Present(c)) = (probe(&primary)?, probe(&companion)?)
        else {
            return Ok(false);
        };
        Ok(match (p, c) {
            (Some(a), Some(b)) => a.eq_ignore_ascii_case(&b),
            (None, None) => !live || same_stem || explicit,
            _ => explicit,
        })
    })
    .await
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

#[cfg(test)]
mod tests {
    use super::*;

    struct FaultyReader {
        fail_seek: bool,
    }
    impl Read for FaultyReader {
        fn read(&mut self, _: &mut [u8]) -> io::Result<usize> {
            Err(io::ErrorKind::PermissionDenied.into())
        }
    }
    impl Seek for FaultyReader {
        fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> {
            if self.fail_seek {
                return Err(io::ErrorKind::BrokenPipe.into());
            }
            Ok(if matches!(pos, SeekFrom::End(_)) {
                1024
            } else {
                0
            })
        }
    }

    #[test]
    fn live_pair_probe_does_not_swallow_reader_errors_as_absent_cid() {
        for (fail_seek, kind) in [
            (true, io::ErrorKind::BrokenPipe),
            (false, io::ErrorKind::PermissionDenied),
        ] {
            assert_eq!(
                checked_content_id(FaultyReader { fail_seek })
                    .unwrap_err()
                    .kind(),
                kind
            );
        }
    }

    #[test]
    fn live_pair_probe_open_failure_after_stat_is_not_missing() {
        let tmp = tempfile::NamedTempFile::new().unwrap();
        let result = probe_pair_file(tmp.path(), true, |_| Err(io::ErrorKind::NotFound.into()));
        assert!(matches!(result, Err(e) if e.kind() == io::ErrorKind::NotFound));
    }

    #[tokio::test]
    async fn live_pair_probe_task_failure_is_not_invalidity() {
        let err = run_pair_probe(|| panic!("probe failed")).await.unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::Other);
    }
}
