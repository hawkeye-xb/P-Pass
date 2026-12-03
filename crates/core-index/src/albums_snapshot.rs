//! `<library_root>/.ppf/albums.json` 虚拟相册灾备快照读写与空库恢复（#2149）。
//!
//! 设计依据（`docs/decisions/2026-11-30-013-m1-foundation.md` §1）：
//! - 索引 `index.sqlite` 存放在本机目录，而虚拟相册结构属于用户/家庭组织资产，无法仅靠
//!   `originals/` 目录树反推；因此在库盘 `.ppf/albums.json` 维护原子快照；
//! - 写入采用同目录临时文件 + `sync_all` + `rename` 原子替换；若 `library_root` 或其下的库标记
//!   `.ppf/` 目录不存在（如外接盘未挂载或卸载后残留空挂载点，`#1253`），绝不凭空创建目录；
//! - 进程内串行化导出与写入，且单调校验 `albums_rev` 不回退；
//! - `rebuild` 或新机首次开库检测到 `album` 表为空且 `.ppf/albums.json` 存在时，自动导入恢复
//!   `album`、`album_item` 与 `albums_rev`（含当时磁盘暂缺哈希的引用）。

use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use serde_json::{json, Value};
use storage::{
    AlbumKind, AlbumsSnapshot, AssetPair, Db, PairKind, SnapshotAlbum, SnapshotAlbumItem,
    SnapshotAssetPair, ALBUMS_SNAPSHOT_SCHEMA_VER,
};

use crate::{IndexError, Result};

/// 库盘上的虚拟相册灾备快照相对路径（同时受 `tools/check-disk-growth.py` 门禁监管）。
pub const ALBUMS_SNAPSHOT_REL: &str = ".ppf/albums.json";

/// 将 `AlbumsSnapshot` 编码为确定性排序的 pretty JSON 字节流。
pub fn encode_albums_snapshot(snap: &AlbumsSnapshot) -> Vec<u8> {
    let albums: Vec<Value> = snap
        .albums
        .iter()
        .map(|a| {
            let items: Vec<Value> = a
                .items
                .iter()
                .map(|it| {
                    json!({
                        "hash": encode_hex(&it.hash),
                        "added_by": it.added_by.as_deref().map(encode_hex),
                        "added_at": it.added_at,
                    })
                })
                .collect();
            json!({
                "album_id": a.album_id,
                "kind": a.kind.as_str(),
                "owner_device": a.owner_device.as_deref().map(encode_hex),
                "source_key": a.source_key,
                "name": a.name,
                "cover_hash": a.cover_hash.as_deref().map(encode_hex),
                "rev": a.rev,
                "created_at": a.created_at,
                "updated_at": a.updated_at,
                "items": items,
            })
        })
        .collect();

    let pairs: Vec<Value> = snap
        .pairs
        .iter()
        .map(|p| {
            json!({
                "pair_id": p.pair_id,
                "pair_kind": p.pair_kind.as_str(),
                "primary_hash": encode_hex(&p.primary_hash),
                "companion_hash": encode_hex(&p.companion_hash),
                "src_device": encode_hex(&p.src_device),
                "created_at": p.created_at,
            })
        })
        .collect();

    let root = json!({
        "schema_ver": snap.schema_ver,
        "albums_rev": snap.albums_rev,
        "albums": albums,
        "pairs": pairs,
    });
    let mut out = serde_json::to_vec_pretty(&root).expect("JSON Value serialization is infallible");
    out.push(b'\n');
    out
}

/// 解析 `.ppf/albums.json` 字节流；遇到损坏 JSON、缺失字段、非法 hex 或未知版本时显式报错。
pub fn decode_albums_snapshot(bytes: &[u8]) -> Result<AlbumsSnapshot> {
    let root: Value = serde_json::from_slice(bytes)
        .map_err(|e| IndexError::InvalidSnapshot(format!("invalid json: {e}")))?;
    let obj = root
        .as_object()
        .ok_or_else(|| IndexError::InvalidSnapshot("root must be a JSON object".into()))?;

    let schema_ver_u64 = obj
        .get("schema_ver")
        .and_then(Value::as_u64)
        .ok_or_else(|| IndexError::InvalidSnapshot("missing integer schema_ver".into()))?;
    let schema_ver = u32::try_from(schema_ver_u64)
        .map_err(|_| IndexError::InvalidSnapshot("schema_ver overflow".into()))?;
    if schema_ver != ALBUMS_SNAPSHOT_SCHEMA_VER {
        return Err(IndexError::Storage(
            storage::StorageError::UnsupportedSnapshotVersion(schema_ver),
        ));
    }

    let albums_rev = obj
        .get("albums_rev")
        .and_then(Value::as_i64)
        .ok_or_else(|| IndexError::InvalidSnapshot("missing integer albums_rev".into()))?;

    let raw_albums = obj
        .get("albums")
        .and_then(Value::as_array)
        .ok_or_else(|| IndexError::InvalidSnapshot("missing albums array".into()))?;

    let mut albums = Vec::with_capacity(raw_albums.len());
    for (idx, entry) in raw_albums.iter().enumerate() {
        let a = entry.as_object().ok_or_else(|| {
            IndexError::InvalidSnapshot(format!("albums[{idx}] must be an object"))
        })?;
        let album_id = req_str(a, "album_id", idx)?.to_string();
        let kind_str = req_str(a, "kind", idx)?;
        let kind = AlbumKind::parse(kind_str)?;
        let owner_device = opt_hex(a, "owner_device", idx)?;
        let source_key = opt_str(a, "source_key", idx)?;
        let name = req_str(a, "name", idx)?.to_string();
        let cover_hash = opt_hex(a, "cover_hash", idx)?;
        let rev = req_i64(a, "rev", idx)?;
        let created_at = req_i64(a, "created_at", idx)?;
        let updated_at = req_i64(a, "updated_at", idx)?;

        let raw_items = a
            .get("items")
            .and_then(Value::as_array)
            .ok_or_else(|| IndexError::InvalidSnapshot(format!("albums[{idx}].items missing")))?;
        let mut items = Vec::with_capacity(raw_items.len());
        for (j, item_val) in raw_items.iter().enumerate() {
            let it = item_val.as_object().ok_or_else(|| {
                IndexError::InvalidSnapshot(format!("albums[{idx}].items[{j}] must be an object"))
            })?;
            let hash_str = it.get("hash").and_then(Value::as_str).ok_or_else(|| {
                IndexError::InvalidSnapshot(format!("albums[{idx}].items[{j}].hash missing"))
            })?;
            let hash = decode_hex(hash_str).ok_or_else(|| {
                IndexError::InvalidSnapshot(format!("albums[{idx}].items[{j}].hash invalid hex"))
            })?;
            let added_by = match it.get("added_by") {
                None | Some(Value::Null) => None,
                Some(Value::String(s)) => Some(decode_hex(s).ok_or_else(|| {
                    IndexError::InvalidSnapshot(format!(
                        "albums[{idx}].items[{j}].added_by invalid hex"
                    ))
                })?),
                _ => {
                    return Err(IndexError::InvalidSnapshot(format!(
                        "albums[{idx}].items[{j}].added_by must be string or null"
                    )))
                }
            };
            let added_at = it.get("added_at").and_then(Value::as_i64).ok_or_else(|| {
                IndexError::InvalidSnapshot(format!("albums[{idx}].items[{j}].added_at missing"))
            })?;
            items.push(SnapshotAlbumItem {
                hash,
                added_by,
                added_at,
            });
        }

        albums.push(SnapshotAlbum {
            album_id,
            kind,
            owner_device,
            source_key,
            name,
            cover_hash,
            rev,
            created_at,
            updated_at,
            items,
        });
    }

    let pairs = decode_snapshot_pairs(obj)?;

    Ok(AlbumsSnapshot {
        schema_ver,
        albums_rev,
        albums,
        pairs,
    })
}

fn decode_snapshot_pairs(obj: &serde_json::Map<String, Value>) -> Result<Vec<SnapshotAssetPair>> {
    let raw_pairs = match obj.get("pairs") {
        None | Some(Value::Null) => return Ok(Vec::new()),
        Some(Value::Array(arr)) => arr,
        Some(_) => {
            return Err(IndexError::InvalidSnapshot(
                "pairs must be an array or null".into(),
            ))
        }
    };
    let mut pairs = Vec::with_capacity(raw_pairs.len());
    for (idx, entry) in raw_pairs.iter().enumerate() {
        let p = entry.as_object().ok_or_else(|| {
            IndexError::InvalidSnapshot(format!("pairs[{idx}] must be an object"))
        })?;
        let pair_id = p
            .get("pair_id")
            .and_then(Value::as_str)
            .ok_or_else(|| IndexError::InvalidSnapshot(format!("pairs[{idx}].pair_id missing")))?
            .to_string();
        let kind_str = p.get("pair_kind").and_then(Value::as_str).ok_or_else(|| {
            IndexError::InvalidSnapshot(format!("pairs[{idx}].pair_kind missing"))
        })?;
        let pair_kind = PairKind::parse(kind_str)?;
        let primary_hex = p
            .get("primary_hash")
            .and_then(Value::as_str)
            .ok_or_else(|| {
                IndexError::InvalidSnapshot(format!("pairs[{idx}].primary_hash missing"))
            })?;
        let primary_hash = decode_hex(primary_hex).ok_or_else(|| {
            IndexError::InvalidSnapshot(format!("pairs[{idx}].primary_hash invalid hex"))
        })?;
        let companion_hex = p
            .get("companion_hash")
            .and_then(Value::as_str)
            .ok_or_else(|| {
                IndexError::InvalidSnapshot(format!("pairs[{idx}].companion_hash missing"))
            })?;
        let companion_hash = decode_hex(companion_hex).ok_or_else(|| {
            IndexError::InvalidSnapshot(format!("pairs[{idx}].companion_hash invalid hex"))
        })?;
        let src_dev_hex = p.get("src_device").and_then(Value::as_str).ok_or_else(|| {
            IndexError::InvalidSnapshot(format!("pairs[{idx}].src_device missing"))
        })?;
        let src_device = decode_hex(src_dev_hex).ok_or_else(|| {
            IndexError::InvalidSnapshot(format!("pairs[{idx}].src_device invalid hex"))
        })?;
        let created_at = p.get("created_at").and_then(Value::as_i64).ok_or_else(|| {
            IndexError::InvalidSnapshot(format!("pairs[{idx}].created_at missing integer"))
        })?;
        pairs.push(SnapshotAssetPair {
            pair_id,
            pair_kind,
            primary_hash,
            companion_hash,
            src_device,
            created_at,
        });
    }
    Ok(pairs)
}

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);
const TMP_PREFIX: &str = ".albums.json.tmp-";

fn snapshot_sync_lock_for(library_root: &Path) -> Arc<tokio::sync::Mutex<()>> {
    type LockMap = Mutex<HashMap<PathBuf, Arc<tokio::sync::Mutex<()>>>>;
    static LOCKS: OnceLock<LockMap> = OnceLock::new();
    let key = library_root
        .canonicalize()
        .unwrap_or_else(|_| library_root.to_path_buf());
    let map = LOCKS.get_or_init(|| Mutex::new(HashMap::new()));
    let mut guard = map.lock().unwrap_or_else(|e| e.into_inner());
    guard
        .entry(key)
        .or_insert_with(|| Arc::new(tokio::sync::Mutex::new(())))
        .clone()
}

/// 清扫 `.ppf/` 下由已退出旧进程崩溃遗留的 `.albums.json.tmp-<pid>-<seq>` 临时普通文件；
/// 本进程 `pid` 正在写的临时文件一律不碰。
fn sweep_stale_snapshot_temps(ppf_dir: &Path) {
    let Ok(rd) = fs::read_dir(ppf_dir) else {
        return;
    };
    let self_pid = std::process::id();
    for entry in rd.flatten() {
        let name = entry.file_name();
        let Some(s) = name.to_str() else {
            continue;
        };
        let Some(rest) = s.strip_prefix(TMP_PREFIX) else {
            continue;
        };
        let Some((pid_str, _)) = rest.split_once('-') else {
            continue;
        };
        let Ok(pid) = pid_str.parse::<u32>() else {
            continue;
        };
        if pid == self_pid {
            continue;
        }
        let path = entry.path();
        if fs::symlink_metadata(&path).is_ok_and(|m| m.file_type().is_file()) {
            let _ = fs::remove_file(&path);
        }
    }
}

/// 原子写入 `<library_root>/.ppf/albums.json`（同目录临时文件 + `sync_all` + `rename`）。
///
/// - 若 `library_root` 或其下的库标记目录 `.ppf/` 当前不存在，返回 `Ok(false)`，绝不在未挂载路径
///   或卸载后残留的空挂载点目录凭空创建 `.ppf` 假库标记（`#1253`）；
/// - 若磁盘上已有可解码的快照且 `existing.albums_rev > snap.albums_rev`，拒绝倒退覆盖并返回 `Ok(false)`。
pub fn write_albums_snapshot_atomically(
    library_root: &Path,
    snap: &AlbumsSnapshot,
) -> Result<bool> {
    if !library_root.is_dir() {
        return Ok(false);
    }
    let target = library_root.join(ALBUMS_SNAPSHOT_REL);
    let parent = target
        .parent()
        .expect("ALBUMS_SNAPSHOT_REL has .ppf parent");
    if !parent.is_dir() {
        return Ok(false);
    }

    if let Ok(Some(existing)) = read_albums_snapshot(library_root) {
        if existing.albums_rev > snap.albums_rev {
            return Ok(false);
        }
    }

    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = parent.join(format!("{TMP_PREFIX}{}-{seq}", std::process::id()));
    let payload = encode_albums_snapshot(snap);

    let write_res = (|| -> std::io::Result<()> {
        let mut f = fs::File::create(&tmp)?;
        f.write_all(&payload)?;
        f.sync_all()?;
        drop(f);
        fs::rename(&tmp, &target)
    })();

    if let Err(source) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(IndexError::Io {
            path: target,
            source,
        });
    }
    sweep_stale_snapshot_temps(parent);
    Ok(true)
}

/// 读取 `<library_root>/.ppf/albums.json`；文件不存在时返回 `Ok(None)`。
pub fn read_albums_snapshot(library_root: &Path) -> Result<Option<AlbumsSnapshot>> {
    let target = library_root.join(ALBUMS_SNAPSHOT_REL);
    let bytes = match fs::read(&target) {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(source) => {
            return Err(IndexError::Io {
                path: target,
                source,
            })
        }
    };
    decode_albums_snapshot(&bytes).map(Some)
}

/// 从 `db` 导出当前全量相册账本并原子落盘至 `<library_root>/.ppf/albums.json`。
///
/// 按 `library_root` 串行化「导出 + 原子落盘」临界区，防止同库并发变更时旧导出晚落盘覆盖新快照，
/// 同时不阻塞不同库目录之间的独立操作。
pub async fn sync_albums_snapshot(db: &Db, library_root: &Path) -> Result<bool> {
    let lock = snapshot_sync_lock_for(library_root);
    let _guard = lock.lock().await;
    let snap = db.export_albums_snapshot().await?;
    let root = library_root.to_path_buf();
    tokio::task::spawn_blocking(move || write_albums_snapshot_atomically(&root, &snap))
        .await
        .expect("albums snapshot write task panicked")
}

/// 增量同步相册与实况配对快照：写盘前先把 `.ppf/albums.json` 里尚未写入当前 `db` 的有效配对恢复/并入，
/// 避免局部入库或恢复中途回写快照时抹除尚未收编的跨目录配对（#2264）。
pub(crate) async fn sync_albums_snapshot_preserving_pairs(
    db: &Db,
    library_root: &Path,
) -> Result<bool> {
    restore_pairs_from_snapshot(db, library_root).await?;
    let lock = snapshot_sync_lock_for(library_root);
    let _guard = lock.lock().await;
    let mut snap = db.export_albums_snapshot().await?;
    let root = library_root.to_path_buf();
    tokio::task::spawn_blocking(move || {
        merge_unrestored_snapshot_pairs(&root, &mut snap);
        write_albums_snapshot_atomically(&root, &snap)
    })
    .await
    .expect("albums snapshot write task panicked")
}

fn merge_unrestored_snapshot_pairs(library_root: &Path, snap: &mut AlbumsSnapshot) {
    let Ok(Some(existing)) = read_albums_snapshot(library_root) else {
        return;
    };
    if existing.pairs.is_empty() {
        return;
    }
    let mut seen_ids: HashSet<String> = snap.pairs.iter().map(|p| p.pair_id.clone()).collect();
    let mut seen_edges: HashSet<(Vec<u8>, Vec<u8>)> = snap
        .pairs
        .iter()
        .map(|p| (p.primary_hash.clone(), p.companion_hash.clone()))
        .collect();
    let mut merged = false;
    for p in existing.pairs {
        let edge = (p.primary_hash.clone(), p.companion_hash.clone());
        if seen_ids.contains(&p.pair_id) || seen_edges.contains(&edge) {
            continue;
        }
        seen_ids.insert(p.pair_id.clone());
        seen_edges.insert(edge);
        snap.pairs.push(p);
        merged = true;
    }
    if merged {
        snap.pairs.sort_by(|a, b| {
            a.created_at
                .cmp(&b.created_at)
                .then_with(|| a.pair_id.cmp(&b.pair_id))
        });
    }
}

/// 当 `db.albums_rev() > 0` 且磁盘 `<library_root>/.ppf/albums.json` 缺失、损坏或修订号落后时，
/// 在同库互斥锁内重新导出并原子追平快照（供失败后幂等重试、`supersede` 恢复等路径自愈）。
pub async fn sync_albums_snapshot_if_behind(db: &Db, library_root: &Path) -> Result<bool> {
    if db.albums_rev().await? <= 0 {
        return Ok(false);
    }
    let lock = snapshot_sync_lock_for(library_root);
    let _guard = lock.lock().await;
    let db_rev = db.albums_rev().await?;
    if db_rev <= 0 {
        return Ok(false);
    }
    let probe_root = library_root.to_path_buf();
    let needs_sync = tokio::task::spawn_blocking(move || {
        if !probe_root.is_dir() || !probe_root.join(".ppf").is_dir() {
            return false;
        }
        !matches!(
            read_albums_snapshot(&probe_root),
            Ok(Some(existing)) if existing.albums_rev >= db_rev
        )
    })
    .await
    .expect("albums snapshot probe task panicked");

    if !needs_sync {
        return Ok(false);
    }
    let mut snap = db.export_albums_snapshot().await?;
    let root = library_root.to_path_buf();
    tokio::task::spawn_blocking(move || {
        merge_unrestored_snapshot_pairs(&root, &mut snap);
        write_albums_snapshot_atomically(&root, &snap)
    })
    .await
    .expect("albums snapshot write task panicked")
}

/// 若 `db` 中 `album` 表为空且 `<library_root>/.ppf/albums.json` 存在，则导入恢复相册、条目与 `albums_rev`。
///
/// 返回 `Ok(true)` 表示实际执行了恢复；表非空或快照文件不存在均返回 `Ok(false)`。
pub async fn restore_albums_from_snapshot_if_empty(db: &Db, library_root: &Path) -> Result<bool> {
    let sweep_root = library_root.to_path_buf();
    let _ = tokio::task::spawn_blocking(move || {
        let ppf = sweep_root.join(".ppf");
        if ppf.is_dir() {
            sweep_stale_snapshot_temps(&ppf);
        }
    })
    .await;

    if db.count_albums().await? > 0 {
        return Ok(false);
    }
    let root = library_root.to_path_buf();
    let Some(snap) = tokio::task::spawn_blocking(move || read_albums_snapshot(&root))
        .await
        .expect("albums snapshot read task panicked")?
    else {
        return Ok(false);
    };
    Ok(db.import_albums_snapshot_if_empty(&snap).await?)
}

/// 从 `<library_root>/.ppf/albums.json` 恢复 `asset_pair` 实况配对记录（仅当 `primary_hash` 与
/// `companion_hash` 均已在当前 `asset` 表中索引时写入，跳过磁盘已缺失的孤儿配对）。
pub async fn restore_pairs_from_snapshot(db: &Db, library_root: &Path) -> Result<u64> {
    let root = library_root.to_path_buf();
    let Some(snap) = tokio::task::spawn_blocking(move || read_albums_snapshot(&root))
        .await
        .expect("albums snapshot read task panicked")?
    else {
        return Ok(0);
    };
    if snap.pairs.is_empty() {
        return Ok(0);
    }
    let existing: HashSet<(Vec<u8>, Vec<u8>)> = db
        .list_asset_pairs()
        .await?
        .into_iter()
        .map(|p| (p.primary_hash, p.companion_hash))
        .collect();
    let mut restored = 0u64;
    for p in snap.pairs {
        if existing.contains(&(p.primary_hash.clone(), p.companion_hash.clone())) {
            continue;
        }
        if db.get_asset(&p.primary_hash).await?.is_none()
            || db.get_asset(&p.companion_hash).await?.is_none()
        {
            continue;
        }
        let pair = AssetPair {
            pair_id: p.pair_id,
            pair_kind: p.pair_kind,
            primary_hash: p.primary_hash,
            companion_hash: p.companion_hash,
            src_device: p.src_device,
            created_at: p.created_at,
        };
        db.upsert_asset_pair(&pair).await?;
        restored += 1;
    }
    Ok(restored)
}

fn encode_hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn decode_hex(s: &str) -> Option<Vec<u8>> {
    if !s.len().is_multiple_of(2) {
        return None;
    }
    let mut out = Vec::with_capacity(s.len() / 2);
    let raw = s.as_bytes();
    for i in (0..raw.len()).step_by(2) {
        let pair = std::str::from_utf8(&raw[i..i + 2]).ok()?;
        out.push(u8::from_str_radix(pair, 16).ok()?);
    }
    Some(out)
}

fn req_str<'a>(obj: &'a serde_json::Map<String, Value>, key: &str, idx: usize) -> Result<&'a str> {
    obj.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| IndexError::InvalidSnapshot(format!("albums[{idx}].{key} missing")))
}

fn opt_str(obj: &serde_json::Map<String, Value>, key: &str, idx: usize) -> Result<Option<String>> {
    match obj.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.clone())),
        _ => Err(IndexError::InvalidSnapshot(format!(
            "albums[{idx}].{key} must be string or null"
        ))),
    }
}

fn opt_hex(obj: &serde_json::Map<String, Value>, key: &str, idx: usize) -> Result<Option<Vec<u8>>> {
    match obj.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => decode_hex(s)
            .map(Some)
            .ok_or_else(|| IndexError::InvalidSnapshot(format!("albums[{idx}].{key} invalid hex"))),
        _ => Err(IndexError::InvalidSnapshot(format!(
            "albums[{idx}].{key} must be hex string or null"
        ))),
    }
}

fn req_i64(obj: &serde_json::Map<String, Value>, key: &str, idx: usize) -> Result<i64> {
    obj.get(key)
        .and_then(Value::as_i64)
        .ok_or_else(|| IndexError::InvalidSnapshot(format!("albums[{idx}].{key} missing integer")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn snapshot_json_roundtrip_is_deterministic_and_rejects_bad_schema() {
        let snap = AlbumsSnapshot {
            schema_ver: ALBUMS_SNAPSHOT_SCHEMA_VER,
            albums_rev: 7,
            albums: vec![SnapshotAlbum {
                album_id: "0123456789abcdef0123456789abcdef".into(),
                kind: AlbumKind::Shared,
                owner_device: Some(vec![0xAB; 32]),
                source_key: None,
                name: "周末露营".into(),
                cover_hash: Some(vec![0xCD; 32]),
                rev: 3,
                created_at: 1_700_000_000_000,
                updated_at: 1_700_000_050_000,
                items: vec![SnapshotAlbumItem {
                    hash: vec![0xCD; 32],
                    added_by: Some(vec![0xAB; 32]),
                    added_at: 1_700_000_010_000,
                }],
            }],
            pairs: vec![SnapshotAssetPair {
                pair_id: "live:010203".into(),
                pair_kind: PairKind::LivePhoto,
                primary_hash: vec![0xCD; 32],
                companion_hash: vec![0xEF; 32],
                src_device: vec![0xAB; 32],
                created_at: 1_700_000_020_000,
            }],
        };

        let encoded1 = encode_albums_snapshot(&snap);
        let decoded = decode_albums_snapshot(&encoded1).unwrap();
        assert_eq!(decoded, snap);
        let encoded2 = encode_albums_snapshot(&decoded);
        assert_eq!(encoded1, encoded2, "同一份快照多次导出必须逐字节一致");

        // M1 旧版未携带 pairs 字段的快照也必须向后兼容解码为空 vec
        let legacy_m1 = br#"{"schema_ver": 1, "albums_rev": 2, "albums": []}"#;
        let legacy_decoded = decode_albums_snapshot(legacy_m1).unwrap();
        assert!(legacy_decoded.pairs.is_empty());

        // 未知 schema_ver 必须显式报错，绝不静默降级忽略
        let future = br#"{"schema_ver": 99, "albums_rev": 1, "albums": []}"#;
        assert!(matches!(
            decode_albums_snapshot(future),
            Err(IndexError::Storage(
                storage::StorageError::UnsupportedSnapshotVersion(99)
            ))
        ));
    }

    #[test]
    fn missing_library_root_or_missing_ppf_marker_is_never_created_by_snapshot_writer() {
        let dir = tempfile::tempdir().unwrap();
        let missing_root = dir.path().join("unmounted-disk");
        let snap = AlbumsSnapshot {
            schema_ver: ALBUMS_SNAPSHOT_SCHEMA_VER,
            albums_rev: 1,
            albums: vec![],
            pairs: vec![],
        };
        assert!(!write_albums_snapshot_atomically(&missing_root, &snap).unwrap());
        assert!(
            !missing_root.exists(),
            "#1253：未挂载的库根目录绝不能被快照写入凭空建出来"
        );

        // 外接盘卸载后残留空挂载点目录（`library_root` 存在但无 `.ppf` 库标记目录）：
        // 绝不能凭空新建 `.ppf` 假库标记目录（`#1253`）。
        let empty_mountpoint = dir.path().join("unmounted-mountpoint-stub");
        fs::create_dir_all(&empty_mountpoint).unwrap();
        assert!(!write_albums_snapshot_atomically(&empty_mountpoint, &snap).unwrap());
        assert!(
            !empty_mountpoint.join(".ppf").exists(),
            "#1253：空挂载点目录下缺失 `.ppf` 时绝不能创建 `.ppf` 假库标记"
        );
    }

    #[test]
    fn stale_lower_albums_rev_never_overwrites_newer_snapshot_on_disk() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("lib");
        fs::create_dir_all(root.join(".ppf")).unwrap();

        let newer = AlbumsSnapshot {
            schema_ver: ALBUMS_SNAPSHOT_SCHEMA_VER,
            albums_rev: 10,
            albums: vec![SnapshotAlbum {
                album_id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".into(),
                kind: AlbumKind::Shared,
                owner_device: None,
                source_key: None,
                name: "最新相册".into(),
                cover_hash: None,
                rev: 2,
                created_at: 100,
                updated_at: 200,
                items: vec![],
            }],
            pairs: vec![],
        };
        assert!(write_albums_snapshot_atomically(&root, &newer).unwrap());

        let stale = AlbumsSnapshot {
            schema_ver: ALBUMS_SNAPSHOT_SCHEMA_VER,
            albums_rev: 9,
            albums: vec![],
            pairs: vec![],
        };
        assert!(
            !write_albums_snapshot_atomically(&root, &stale).unwrap(),
            "旧版本快照不得倒退覆盖磁盘上的新版本快照"
        );

        let on_disk = read_albums_snapshot(&root).unwrap().unwrap();
        assert_eq!(on_disk, newer);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn concurrent_sync_albums_snapshot_converges_to_latest_db_revision() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("lib");
        fs::create_dir_all(root.join(".ppf")).unwrap();
        let db = Db::open(&dir.path().join("index.sqlite")).await.unwrap();

        let mut handles = Vec::new();
        for idx in 0..16 {
            let db_clone = db.clone();
            let root_clone = root.clone();
            handles.push(tokio::spawn(async move {
                db_clone
                    .create_shared_album(&format!("并发相册-{idx}"), None, 1_700_000_000_000 + idx)
                    .await
                    .unwrap();
                assert!(sync_albums_snapshot(&db_clone, &root_clone).await.unwrap());
            }));
        }
        for h in handles {
            h.await.unwrap();
        }

        let expected_rev = db.albums_rev().await.unwrap();
        assert_eq!(expected_rev, 16);
        let on_disk = read_albums_snapshot(&root).unwrap().unwrap();
        assert_eq!(on_disk.albums_rev, expected_rev);
        assert_eq!(on_disk.albums.len(), 16);
        db.close().await;
    }

    #[tokio::test]
    async fn sync_albums_snapshot_if_behind_heals_missing_or_stale_snapshot_and_sweeps_orphan_tmp()
    {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("lib");
        let ppf = root.join(".ppf");
        fs::create_dir_all(&ppf).unwrap();
        let db = Db::open_in_memory().await.unwrap();

        // albums_rev == 0 时不做任何落盘
        assert!(!sync_albums_snapshot_if_behind(&db, &root).await.unwrap());
        assert!(!root.join(ALBUMS_SNAPSHOT_REL).exists());

        // 模拟旧崩溃进程留下的 `.albums.json.tmp-<other_pid>-0` 孤儿文件：
        let other_pid = std::process::id().wrapping_add(99_999);
        let orphan_tmp = ppf.join(format!(".albums.json.tmp-{other_pid}-0"));
        fs::write(&orphan_tmp, b"partial-crash-bytes").unwrap();

        // DB 已有修订但前次落盘曾失败（磁盘上尚无 albums.json）：`if_behind` 必须自动补齐并清扫孤儿 tmp
        db.create_shared_album("补写相册", None, 1000)
            .await
            .unwrap();
        assert!(sync_albums_snapshot_if_behind(&db, &root).await.unwrap());
        assert!(!orphan_tmp.exists(), "非当前进程的崩溃残留临时文件应被清扫");
        assert_eq!(
            read_albums_snapshot(&root).unwrap().unwrap().albums_rev,
            db.albums_rev().await.unwrap()
        );

        // 已追平时再次调用应幂等返回 false
        assert!(!sync_albums_snapshot_if_behind(&db, &root).await.unwrap());
    }
}
