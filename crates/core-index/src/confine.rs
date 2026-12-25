//! #1150：读库内文件前先确认路径没有跑出库根。
//!
//! 索引里的 `rel_path` 来自库内数据库；库目录里也可能被同用户的其他进程放进符号链接。
//! 读原图 / 交出 blob / 生成缩略图之前，把「库根 + rel_path」解析成真实路径，
//! 必须仍在库根之内：`..`、绝对路径、指向库外的符号链接一律拒绝。

use std::collections::HashMap;
use std::io::{Read as _, Seek as _, SeekFrom};
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex, Weak};

use storage::Db;
use tokio::sync::{Mutex as AsyncMutex, OwnedMutexGuard, Semaphore};
use tokio_util::sync::CancellationToken;

/// #2480：控制面内联实盘 BLAKE3 核验的统一单文件上限（16 MiB）。
/// 超过该值或内联并发信号量满额时立即转后台异步核验，绝不在控制面排队等待。
pub const INLINE_DURABLE_VERIFY_MAX_BYTES: u64 = 16 * 1024 * 1024;

/// #2480：控制面内联实盘核验的非阻塞并发上限（`Semaphore::new(4)` + `try_acquire_owned()`）。
pub const INLINE_DURABLE_VERIFY_CONCURRENCY: usize = 4;

/// #2480：流式 BLAKE3 核验与受控复制的分块大小（256 KiB），块间检查 `CancellationToken`。
pub const STREAM_VERIFY_CHUNK_BYTES: usize = 256 * 1024;

/// 已验普通文件的物理身份与元数据指纹，用于提交门轻量 `fstatat` 复核。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VerifiedFileIdentity {
    pub physical: platform::PhysicalFileId,
    pub bytes: u64,
    pub mtime_ns: i128,
}

impl VerifiedFileIdentity {
    pub fn from_stat(stat: &platform::ConfinedStat) -> Self {
        Self {
            physical: stat.identity,
            bytes: stat.len,
            mtime_ns: stat.mtime_ns,
        }
    }

    pub fn matches_stat(&self, stat: &platform::ConfinedStat) -> bool {
        self.physical == stat.identity && self.bytes == stat.len && self.mtime_ns == stat.mtime_ns
    }
}

/// 经相对 [`platform::PinnedLibraryRoot`] 逐级不跟随打开并完成流式 BLAKE3 核验的在盘正本。
///
/// 持有 `held_file: std::fs::File` 直至同 `hash` [`AssetCoordGate`] 与 `BEGIN IMMEDIATE` 提交门，
/// 并在提交门再次相对可信根执行轻量 `fstatat` 复核。
pub struct VerifiedDurableCopy {
    pub asset_hash: [u8; 32],
    pub rel_path: String,
    pub bytes: u64,
    pub via_alias: bool,
    pub identity: VerifiedFileIdentity,
    pub held_file: std::fs::File,
}

impl VerifiedDurableCopy {
    /// 相对可信库根轻量 `fstatat` 复核 `(dev_or_vol, ino_or_file_id, bytes, mtime_ns)` 仍与已验句柄一致。
    pub fn confirm_at_root(&self, pinned_root: &platform::PinnedLibraryRoot) -> bool {
        pinned_root
            .stat_confined_regular_file(&self.rel_path)
            .is_ok_and(|st| self.identity.matches_stat(&st))
    }
}

/// 需转入后台流式验盘的候选信息（超过 16 MiB 或内联并发信号量满额）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DurableVerifyCandidate {
    pub asset_hash: [u8; 32],
    pub rel_path: String,
    pub expected_bytes: u64,
    pub via_alias: bool,
}

/// 控制面内联实盘核验的三态结果。
pub enum InlineVerifyOutcome {
    Verified(VerifiedDurableCopy),
    NotDurable,
    NeedsBackgroundHash(DurableVerifyCandidate),
}

/// 后台流式实盘核验的三态结果。
pub enum BackgroundVerifyOutcome {
    Verified(VerifiedDurableCopy),
    NotDurable,
    Cancelled,
}

type AssetLockMap = HashMap<[u8; 32], Weak<AsyncMutex<()>>>;

/// #2480：按 `asset_hash` 分片的进程内提交门协调锁，串行化同一内容哈希的去重提交、重绑与补写入库。
/// 使用 `Weak` 存放，锁无持有者时自动回收，不随资产数量增长。
#[derive(Clone, Default)]
pub struct AssetCoordGate {
    locks: Arc<Mutex<AssetLockMap>>,
}

impl AssetCoordGate {
    pub async fn lock(&self, hash: [u8; 32]) -> OwnedMutexGuard<()> {
        let mutex = {
            let mut map = self.locks.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(existing) = map.get(&hash).and_then(Weak::upgrade) {
                existing
            } else {
                // 惰性清掉已失效的弱引用，防止映射表无限膨胀。
                if map.len() > 256 {
                    map.retain(|_, v| v.strong_count() > 0);
                }
                let fresh = Arc::new(AsyncMutex::new(()));
                map.insert(hash, Arc::downgrade(&fresh));
                fresh
            }
        };
        mutex.lock_owned().await
    }
}

/// 在已打开普通文件句柄上按 `256 KiB` 分块流式计算 BLAKE3（块间检查取消令牌）。
pub fn hash_open_file_streaming(
    file: &mut std::fs::File,
    cancel: Option<&CancellationToken>,
) -> std::io::Result<([u8; 32], u64)> {
    hash_open_file_streaming_with_hook(file, cancel, None)
}

pub(crate) fn hash_open_file_streaming_with_hook(
    file: &mut std::fs::File,
    cancel: Option<&CancellationToken>,
    on_chunk: Option<&(dyn Fn(usize) + Send + Sync)>,
) -> std::io::Result<([u8; 32], u64)> {
    file.seek(SeekFrom::Start(0))?;
    let mut hasher = blake3::Hasher::new();
    let mut buf = vec![0u8; STREAM_VERIFY_CHUNK_BYTES];
    let mut total = 0u64;
    loop {
        if cancel.is_some_and(CancellationToken::is_cancelled) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::Interrupted,
                "streaming hash cancelled",
            ));
        }
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        total = total.saturating_add(n as u64);
        if let Some(cb) = on_chunk {
            cb(n);
        }
    }
    Ok((*hasher.finalize().as_bytes(), total))
}

/// 在已打开的受限普通文件句柄上核验精确长度与流式 BLAKE3，并复核读取前后物理身份与 `mtime_ns` 未变。
pub(crate) fn verify_open_file_blake3(
    file: &mut std::fs::File,
    expected_bytes: u64,
    expected_hash: &[u8; 32],
    cancel: Option<&CancellationToken>,
    on_chunk: Option<&(dyn Fn(usize) + Send + Sync)>,
) -> std::io::Result<Option<VerifiedFileIdentity>> {
    if expected_bytes == 0 {
        return Ok(None);
    }
    let before = match platform::stat_open_regular_file(file) {
        Ok(st) => st,
        Err(_) => return Ok(None),
    };
    if before.len != expected_bytes {
        return Ok(None);
    }
    let (computed, total_read) = hash_open_file_streaming_with_hook(file, cancel, on_chunk)?;
    if total_read != expected_bytes || &computed != expected_hash {
        return Ok(None);
    }
    let after = match platform::stat_open_regular_file(file) {
        Ok(st) => st,
        Err(_) => return Ok(None),
    };
    let id = VerifiedFileIdentity::from_stat(&before);
    if !id.matches_stat(&after) {
        return Ok(None);
    }
    Ok(Some(id))
}

/// 解析资产行：**直接 `db.get_asset(hash)` 严格优先于 `alias_target(hash)`**。
pub(crate) async fn resolve_asset_direct_first(
    db: &Db,
    hash: &[u8; 32],
) -> crate::Result<Option<(storage::Asset, [u8; 32], bool)>> {
    if let Some(asset) = db.get_asset(hash).await? {
        if let Ok(asset_hash) = <[u8; 32]>::try_from(asset.hash.as_slice()) {
            return Ok(Some((asset, asset_hash, false)));
        }
    }
    if let Some(target) = db.alias_target(hash).await? {
        if let Some(asset) = db.get_asset(&target).await? {
            if let Ok(asset_hash) = <[u8; 32]>::try_from(asset.hash.as_slice()) {
                return Ok(Some((asset, asset_hash, true)));
            }
        }
    }
    Ok(None)
}

/// #2480：受限内联实盘核验（`<= inline_max_bytes` 且非阻塞 `try_acquire_owned()` 命中信号量时内联完成，
/// 否则立即返回 [`InlineVerifyOutcome::NeedsBackgroundHash`] 转后台，不在控制面排队等待）。
///
/// - 直接 `db.get_asset(hash)` 优先于 `alias_target(hash)`；
/// - 主路径失效时顺查 `asset_source` 存活候选并通过 `promote_asset_path` 晋升，核对受影响行数 `> 0`
///   （`0` 行时有界重读重探至多 2 次）。
pub async fn verify_durable_copy_inline(
    db: &Db,
    pinned_root: &platform::PinnedLibraryRoot,
    hash: &[u8; 32],
    inline_sem: &Arc<Semaphore>,
    inline_max_bytes: u64,
) -> crate::Result<InlineVerifyOutcome> {
    for _attempt in 0..3 {
        let Some((asset, asset_hash, via_alias)) = resolve_asset_direct_first(db, hash).await?
        else {
            return Ok(InlineVerifyOutcome::NotDurable);
        };
        let Ok(expected_bytes) = u64::try_from(asset.bytes) else {
            return Ok(InlineVerifyOutcome::NotDurable);
        };
        if expected_bytes == 0 {
            return Ok(InlineVerifyOutcome::NotDurable);
        }

        // 1. 先核验主路径 `asset.rel_path`。
        if let Ok((mut file, stat)) = pinned_root.open_confined_regular_file(&asset.rel_path) {
            if stat.len == expected_bytes {
                if expected_bytes > inline_max_bytes {
                    return Ok(InlineVerifyOutcome::NeedsBackgroundHash(
                        DurableVerifyCandidate {
                            asset_hash,
                            rel_path: asset.rel_path,
                            expected_bytes,
                            via_alias,
                        },
                    ));
                }
                let Ok(_permit) = Arc::clone(inline_sem).try_acquire_owned() else {
                    return Ok(InlineVerifyOutcome::NeedsBackgroundHash(
                        DurableVerifyCandidate {
                            asset_hash,
                            rel_path: asset.rel_path,
                            expected_bytes,
                            via_alias,
                        },
                    ));
                };
                let verified = tokio::task::block_in_place(|| {
                    verify_open_file_blake3(&mut file, expected_bytes, &asset_hash, None, None)
                });
                if let Ok(Some(identity)) = verified {
                    return Ok(InlineVerifyOutcome::Verified(VerifiedDurableCopy {
                        asset_hash,
                        rel_path: asset.rel_path,
                        bytes: expected_bytes,
                        via_alias,
                        identity,
                        held_file: file,
                    }));
                }
            }
        }

        // 2. 主路径失效（缺失 / 0 字节 / 等长坏件 / 目录 / 越界链接）：顺查 asset_source 存活候选并晋升。
        let sources = db.list_distinct_source_rel_paths(&asset_hash).await?;
        let mut promote_raced = false;
        for cand_rel in sources {
            if cand_rel == asset.rel_path {
                continue;
            }
            let Ok((mut file, stat)) = pinned_root.open_confined_regular_file(&cand_rel) else {
                continue;
            };
            if stat.len != expected_bytes {
                continue;
            }
            if expected_bytes > inline_max_bytes {
                return Ok(InlineVerifyOutcome::NeedsBackgroundHash(
                    DurableVerifyCandidate {
                        asset_hash,
                        rel_path: cand_rel,
                        expected_bytes,
                        via_alias,
                    },
                ));
            }
            let Ok(_permit) = Arc::clone(inline_sem).try_acquire_owned() else {
                return Ok(InlineVerifyOutcome::NeedsBackgroundHash(
                    DurableVerifyCandidate {
                        asset_hash,
                        rel_path: cand_rel,
                        expected_bytes,
                        via_alias,
                    },
                ));
            };
            let verified = tokio::task::block_in_place(|| {
                verify_open_file_blake3(&mut file, expected_bytes, &asset_hash, None, None)
            });
            if let Ok(Some(identity)) = verified {
                let affected = db
                    .promote_asset_path(&asset_hash, &asset.rel_path, &cand_rel)
                    .await?;
                if affected > 0 {
                    return Ok(InlineVerifyOutcome::Verified(VerifiedDurableCopy {
                        asset_hash,
                        rel_path: cand_rel,
                        bytes: expected_bytes,
                        via_alias,
                        identity,
                        held_file: file,
                    }));
                }
                promote_raced = true;
                break;
            }
        }
        if !promote_raced {
            return Ok(InlineVerifyOutcome::NotDurable);
        }
    }
    Ok(InlineVerifyOutcome::NotDurable)
}

/// #2480：后台流式实盘 BLAKE3 核验（`256 KiB` 分块，块间检查 `CancellationToken`）。
///
/// 与 [`verify_durable_copy_inline`] 共享完全一致的「直接命中优先 + `asset_source` 存活晋升
/// （`0` 行有界重试至多 2 次）」判据，返回持续持有 `held_file` 的 [`VerifiedDurableCopy`]。
pub async fn verify_durable_copy_background(
    db: &Db,
    pinned_root: &platform::PinnedLibraryRoot,
    hash: &[u8; 32],
    cancel: &CancellationToken,
    on_chunk: Option<&(dyn Fn(usize) + Send + Sync)>,
) -> crate::Result<BackgroundVerifyOutcome> {
    for _attempt in 0..3 {
        if cancel.is_cancelled() {
            return Ok(BackgroundVerifyOutcome::Cancelled);
        }
        let Some((asset, asset_hash, via_alias)) = resolve_asset_direct_first(db, hash).await?
        else {
            return Ok(BackgroundVerifyOutcome::NotDurable);
        };
        let Ok(expected_bytes) = u64::try_from(asset.bytes) else {
            return Ok(BackgroundVerifyOutcome::NotDurable);
        };
        if expected_bytes == 0 {
            return Ok(BackgroundVerifyOutcome::NotDurable);
        }

        if let Ok((mut file, stat)) = pinned_root.open_confined_regular_file(&asset.rel_path) {
            if stat.len == expected_bytes {
                let verified = tokio::task::block_in_place(|| {
                    verify_open_file_blake3(
                        &mut file,
                        expected_bytes,
                        &asset_hash,
                        Some(cancel),
                        on_chunk,
                    )
                });
                match verified {
                    Ok(Some(identity)) => {
                        return Ok(BackgroundVerifyOutcome::Verified(VerifiedDurableCopy {
                            asset_hash,
                            rel_path: asset.rel_path,
                            bytes: expected_bytes,
                            via_alias,
                            identity,
                            held_file: file,
                        }));
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {
                        return Ok(BackgroundVerifyOutcome::Cancelled);
                    }
                    _ => {}
                }
            }
        }

        let sources = db.list_distinct_source_rel_paths(&asset_hash).await?;
        let mut promote_raced = false;
        for cand_rel in sources {
            if cancel.is_cancelled() {
                return Ok(BackgroundVerifyOutcome::Cancelled);
            }
            if cand_rel == asset.rel_path {
                continue;
            }
            let Ok((mut file, stat)) = pinned_root.open_confined_regular_file(&cand_rel) else {
                continue;
            };
            if stat.len != expected_bytes {
                continue;
            }
            let verified = tokio::task::block_in_place(|| {
                verify_open_file_blake3(
                    &mut file,
                    expected_bytes,
                    &asset_hash,
                    Some(cancel),
                    on_chunk,
                )
            });
            match verified {
                Ok(Some(identity)) => {
                    let affected = db
                        .promote_asset_path(&asset_hash, &asset.rel_path, &cand_rel)
                        .await?;
                    if affected > 0 {
                        return Ok(BackgroundVerifyOutcome::Verified(VerifiedDurableCopy {
                            asset_hash,
                            rel_path: cand_rel,
                            bytes: expected_bytes,
                            via_alias,
                            identity,
                            held_file: file,
                        }));
                    }
                    promote_raced = true;
                    break;
                }
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {
                    return Ok(BackgroundVerifyOutcome::Cancelled);
                }
                _ => {}
            }
        }
        if !promote_raced {
            return Ok(BackgroundVerifyOutcome::NotDurable);
        }
    }
    Ok(BackgroundVerifyOutcome::NotDurable)
}

/// 解析失败的原因。调用方一律当「找不到这个文件」处理，不向对端泄露路径。
#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum ConfineError {
    /// `rel_path` 本身就不是库内相对路径（绝对路径、`..`、盘符前缀）。
    #[error("rel_path is not a plain relative path")]
    NotRelative,
    /// 真实路径不在库根之内（符号链接越界）。
    #[error("resolved path leaves the library root")]
    Escapes,
    /// 库根或目标文件解析不出来（不存在、无权限）。
    #[error("cannot resolve path: {0}")]
    Unresolvable(String),
}

/// 把库内相对路径 `rel` 解析为真实绝对路径，保证它在 `library_root` 之内。
///
/// - 先按字面拒绝绝对路径与 `..`——`Path::join` 遇到绝对路径会**整个替换**库根；
/// - 库根与目标都 canonicalize：macOS 上 `/var` 是 `/private/var` 的符号链接，
///   只规范化一侧会让 `starts_with` 误判；
/// - 返回的是 canonical 路径，调用方应打开它，而不是原来拼出的路径。
pub fn resolve_in_library(library_root: &Path, rel: &str) -> Result<PathBuf, ConfineError> {
    let rel_path = Path::new(rel);
    if rel.is_empty()
        || !rel_path
            .components()
            .all(|c| matches!(c, Component::Normal(_) | Component::CurDir))
    {
        return Err(ConfineError::NotRelative);
    }
    let root = library_root
        .canonicalize()
        .map_err(|e| ConfineError::Unresolvable(format!("library root: {e}")))?;
    let resolved = root
        .join(rel_path)
        .canonicalize()
        .map_err(|e| ConfineError::Unresolvable(e.to_string()))?;
    if resolved.starts_with(&root) {
        Ok(resolved)
    } else {
        Err(ConfineError::Escapes)
    }
}

/// 同 [`resolve_in_library`]，但「文件根本不存在」不算违规：返回库根下的字面路径，
/// 让调用方照常走自己的「文件缺失」失败路径（缩略图生成失败要记账、进负缓存）。
/// 路径上有任何东西存在却解析不出来（指向库外或悬空的符号链接、无权限）仍然拒绝。
pub fn resolve_in_library_or_missing(
    library_root: &Path,
    rel: &str,
) -> Result<PathBuf, ConfineError> {
    match resolve_in_library(library_root, rel) {
        Err(ConfineError::Unresolvable(why)) => {
            // 库根自己不存在：同样没有任何东西可读，走调用方的「缺失」路径。
            let root = match library_root.canonicalize() {
                Ok(r) => r,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => library_root.to_path_buf(),
                Err(e) => return Err(ConfineError::Unresolvable(format!("library root: {e}"))),
            };
            let lexical = root.join(rel);
            match std::fs::symlink_metadata(&lexical) {
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                    // 中间目录若是库外符号链接，canonicalize 会成功而非走到这里；
                    // 走到这里说明最终那一段不存在，且路径上没有解析不了的链接。
                    Ok(lexical)
                }
                _ => Err(ConfineError::Unresolvable(why)),
            }
        }
        other => other,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn lib() -> (tempfile::TempDir, PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("lib");
        fs::create_dir_all(root.join("originals/d")).unwrap();
        fs::write(root.join("originals/d/a.jpg"), b"x").unwrap();
        (dir, root)
    }

    #[test]
    fn a_plain_file_inside_the_library_resolves() {
        let (_g, root) = lib();
        let p = resolve_in_library(&root, "originals/d/a.jpg").unwrap();
        assert!(p.starts_with(root.canonicalize().unwrap()));
        assert_eq!(fs::read(p).unwrap(), b"x");
    }

    /// 反证：去掉字面检查，`..` 能走到库外的真实文件，这条红。
    #[test]
    fn dot_dot_and_absolute_paths_are_refused() {
        let (g, root) = lib();
        let outside = g.path().join("secret.txt");
        fs::write(&outside, b"s").unwrap();
        assert_eq!(
            resolve_in_library(&root, "../secret.txt"),
            Err(ConfineError::NotRelative)
        );
        assert_eq!(
            resolve_in_library(&root, "originals/../../secret.txt"),
            Err(ConfineError::NotRelative)
        );
        assert_eq!(
            resolve_in_library(&root, outside.to_str().unwrap()),
            Err(ConfineError::NotRelative),
            "绝对路径会让 join 替换库根"
        );
        assert_eq!(
            resolve_in_library(&root, ""),
            Err(ConfineError::NotRelative)
        );
    }

    #[test]
    fn a_missing_file_is_tolerated_only_by_the_missing_variant() {
        let (_g, root) = lib();
        let p = resolve_in_library_or_missing(&root, "originals/d/none.jpg").unwrap();
        assert!(p.starts_with(root.canonicalize().unwrap()) && !p.exists());
        assert_eq!(
            resolve_in_library_or_missing(&root, "../x.jpg"),
            Err(ConfineError::NotRelative)
        );
    }

    #[test]
    fn a_missing_file_is_unresolvable() {
        let (_g, root) = lib();
        assert!(matches!(
            resolve_in_library(&root, "originals/d/none.jpg"),
            Err(ConfineError::Unresolvable(_))
        ));
    }
}
