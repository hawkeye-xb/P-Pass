//! `<library_root>/.ppf/albums.json` 虚拟相册灾备快照读写与空库恢复（#2149）。
//!
//! 设计依据（`docs/decisions/2026-11-30-013-m1-foundation.md` §1）：
//! - 索引 `index.sqlite` 存放在本机目录，而虚拟相册结构属于用户/家庭组织资产，无法仅靠
//!   `originals/` 目录树反推；因此在库盘 `.ppf/albums.json` 维护原子快照；
//! - 写入采用同目录临时文件 + `sync_all` + `rename` 原子替换；若 `library_root` 本身不存在
//!   （如外接盘未挂载，`#1253`），绝不凭空创建目录；
//! - `rebuild` 或新机首次开库检测到 `album` 表为空且 `.ppf/albums.json` 存在时，自动导入恢复
//!   `album`、`album_item` 与 `albums_rev`（含当时磁盘暂缺哈希的引用）。

use std::fs;
use std::io::Write as _;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};
use storage::{
    AlbumKind, AlbumsSnapshot, Db, SnapshotAlbum, SnapshotAlbumItem, ALBUMS_SNAPSHOT_SCHEMA_VER,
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

    let root = json!({
        "schema_ver": snap.schema_ver,
        "albums_rev": snap.albums_rev,
        "albums": albums,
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

    Ok(AlbumsSnapshot {
        schema_ver,
        albums_rev,
        albums,
    })
}

/// 原子写入 `<library_root>/.ppf/albums.json`（同目录临时文件 + `sync_all` + `rename`）。
///
/// 若 `library_root` 当前不存在，返回 `Ok(false)`，绝不在未挂载路径建假目录（`#1253`）。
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
    fs::create_dir_all(parent).map_err(|source| IndexError::Io {
        path: parent.to_path_buf(),
        source,
    })?;

    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp = parent.join(format!(".albums.json.tmp-{}-{nanos}", std::process::id()));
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
pub async fn sync_albums_snapshot(db: &Db, library_root: &Path) -> Result<bool> {
    let snap = db.export_albums_snapshot().await?;
    let root = library_root.to_path_buf();
    tokio::task::spawn_blocking(move || write_albums_snapshot_atomically(&root, &snap))
        .await
        .expect("albums snapshot write task panicked")
}

/// 若 `db` 中 `album` 表为空且 `<library_root>/.ppf/albums.json` 存在，则导入恢复相册、条目与 `albums_rev`。
///
/// 返回 `Ok(true)` 表示实际执行了恢复；表非空或快照文件不存在均返回 `Ok(false)`。
pub async fn restore_albums_from_snapshot_if_empty(db: &Db, library_root: &Path) -> Result<bool> {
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
        };

        let encoded1 = encode_albums_snapshot(&snap);
        let decoded = decode_albums_snapshot(&encoded1).unwrap();
        assert_eq!(decoded, snap);
        let encoded2 = encode_albums_snapshot(&decoded);
        assert_eq!(encoded1, encoded2, "同一份快照多次导出必须逐字节一致");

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
    fn missing_library_root_is_never_created_by_snapshot_writer() {
        let dir = tempfile::tempdir().unwrap();
        let missing_root = dir.path().join("unmounted-disk");
        let snap = AlbumsSnapshot {
            schema_ver: ALBUMS_SNAPSHOT_SCHEMA_VER,
            albums_rev: 1,
            albums: vec![],
        };
        assert!(!write_albums_snapshot_atomically(&missing_root, &snap).unwrap());
        assert!(
            !missing_root.exists(),
            "#1253：未挂载的库根目录绝不能被快照写入凭空建出来"
        );
    }
}
