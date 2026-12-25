//! #1260：照片库盘上与本机上各放什么。
//!
//! 照片库那块盘只放照片和「传输时必须与照片同盘」的数据：`originals/`、库标记 `.ppf/`
//! （含 [`LIBRARY_ID_FILE`]）、两套 blob store 的数据 / 临时目录、各个 staging。服务自己的数据
//! ——索引、两个 blob store 的元数据库、缩略图——放本机，按库 ID 分目录
//! （`<本机数据目录>/libraries/<库 ID>/`）：空闲时服务不占库盘上任何文件，用户推出外接盘不再
//! 「磁盘正在使用」；换库位置时只要库 ID 不变，本机数据就跟着走（#639）。
//!
//! 标准做法：后台服务型软件（Syncthing、Immich、Lightroom 目录）都是「数据库在本机、媒体随便放」，
//! 媒体文件夹里只留一个标记。iroh-blobs 的 `FsStore::load_with_opts(db_path, Options)` 原生支持
//! 元数据库与数据分开放（数据与临时目录须同盘，正好都在库盘上）。

use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use serde::{Deserialize, Serialize};

use crate::library_location::LIBRARY_MARKER;

/// 库标记目录里的库 ID 文件（随机 128 位 hex，写一次永不改）。
pub const LIBRARY_ID_FILE: &str = "library-id";
/// 本机数据目录下按库 ID 分的子目录。
pub const LIBRARIES_DIR: &str = "libraries";
/// 本机记的「当前库 ID」——库盘上的 ID 与它不同 = 那里是别的库，不往里写。
pub const CURRENT_ID_FILE: &str = "current-library-id";
/// #2478 / #2480：本机 `libraries/` 下与 `<library_id>` 关联的持久可信物理根锚点文件后缀。
///
/// 独立存为 `<local_base>/libraries/<id>.trusted-root.json`，不提前创建 `<local_base>/libraries/<id>/`
/// 数据目录，避免与老库迁移 `migrate_local::settle` 的原子目录 `rename(<id>.migrating -> <id>)` 冲突。
pub const TRUSTED_ROOT_ANCHOR_SUFFIX: &str = ".trusted-root.json";
/// 持久锚点格式版本号。
const TRUSTED_ROOT_ANCHOR_VERSION: u32 = 1;
/// `.ppf/library-id` 读取字节上限（防止异常大文件拖垮校验）。
const MAX_LIBRARY_ID_FILE_BYTES: u64 = 128;

/// 严格 32 个小写十六进制字符（128-bit ID 规范格式，用于 `VerifyBinding` 与可信根核验）。
pub fn is_lower_hex_16(id: &str) -> bool {
    id.len() == 32
        && id
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// 库盘上的库 ID；没有（老库还没迁移、或不是 P-Pass 库）或读不出来 ⇒ `None`。
pub fn read_library_id(root: &Path) -> Option<String> {
    let text = std::fs::read_to_string(root.join(LIBRARY_MARKER).join(LIBRARY_ID_FILE)).ok()?;
    let id = text.trim();
    valid_id(id).then(|| id.to_string())
}

fn valid_id(id: &str) -> bool {
    id.len() == 32 && id.bytes().all(|b| b.is_ascii_hexdigit())
}

/// 库盘上没有库 ID 就生成一个（先写临时文件再改名，原子落盘）；有就原样返回。
pub fn ensure_library_id(root: &Path) -> std::io::Result<String> {
    if let Some(id) = read_library_id(root) {
        return Ok(id);
    }
    let mut raw = [0u8; 16];
    getrandom::fill(&mut raw).map_err(|e| std::io::Error::other(e.to_string()))?;
    let id: String = raw.iter().map(|b| format!("{b:02x}")).collect();
    write_atomically(
        &root.join(LIBRARY_MARKER).join(LIBRARY_ID_FILE),
        id.as_bytes(),
    )?;
    Ok(id)
}

/// 本机记的当前库 ID。
pub fn recorded_library_id(local_base: &Path) -> Option<String> {
    let text =
        std::fs::read_to_string(local_base.join(LIBRARIES_DIR).join(CURRENT_ID_FILE)).ok()?;
    let id = text.trim();
    valid_id(id).then(|| id.to_string())
}

/// 记下当前库 ID（换库位置 / 首次迁移时）。
pub fn record_library_id(local_base: &Path, id: &str) -> std::io::Result<()> {
    write_atomically(
        &local_base.join(LIBRARIES_DIR).join(CURRENT_ID_FILE),
        id.as_bytes(),
    )
}

/// 先写同目录临时文件、fsync，再改名。
pub(crate) fn write_atomically(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let dir = path.parent().unwrap_or(Path::new("."));
    std::fs::create_dir_all(dir)?;
    let tmp = dir.join(format!(
        ".{}.tmp-{}",
        path.file_name().and_then(|n| n.to_str()).unwrap_or("file"),
        std::process::id()
    ));
    {
        let mut f = std::fs::File::create(&tmp)?;
        f.write_all(bytes)?;
        f.sync_all()?;
    }
    std::fs::rename(&tmp, path)
}

/// 库此刻在不在（启动判定与「重新检查」共用）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Presence {
    Present,
    /// 没有库标记：盘没接上、文件夹被移走 / 改名 / 删除。
    MarkerMissing,
    /// 有库标记，但库 ID 与本机记的不同：那里是别的库，不往里写。
    OtherLibrary {
        found: String,
        expected: String,
    },
}

/// 判据：库标记在，且库盘上的库 ID（有的话）等于本机记的（有的话）。老库还没有库 ID、或本机
/// 还没记过，都算在——迁移那一步会补上。
pub fn library_presence(root: &Path, local_base: &Path) -> Presence {
    if !crate::library_location::library_marker_present(root) {
        return Presence::MarkerMissing;
    }
    match (read_library_id(root), recorded_library_id(local_base)) {
        (Some(found), Some(expected)) if found != expected => {
            Presence::OtherLibrary { found, expected }
        }
        _ => Presence::Present,
    }
}

/// 一个库的各类文件落在哪。
#[derive(Debug, Clone)]
pub struct LibraryLayout {
    root: PathBuf,
    local: PathBuf,
    /// 迁移没能完成的这一次启动：照旧用库盘 `.ppf/` 里的老布局（下次启动重试迁移）。
    legacy: bool,
}

impl LibraryLayout {
    /// `root` = 照片库；`local_base` = 本机服务数据目录；`id` = 库 ID。
    pub fn new(root: &Path, local_base: &Path, id: &str) -> Self {
        Self {
            root: root.to_path_buf(),
            local: local_dir(local_base, id),
            legacy: false,
        }
    }

    /// 老布局（#1260 之前）：服务数据都在库盘 `.ppf/` 里。
    pub fn legacy(root: &Path) -> Self {
        Self {
            root: root.to_path_buf(),
            local: root.join(LIBRARY_MARKER),
            legacy: true,
        }
    }

    pub fn is_legacy(&self) -> bool {
        self.legacy
    }

    /// 照片库根目录。
    pub fn root(&self) -> &Path {
        &self.root
    }

    /// 本机上这个库的数据目录。
    pub fn local(&self) -> &Path {
        &self.local
    }

    /// 索引（本机）。
    pub fn index_db(&self) -> PathBuf {
        self.local.join("index.sqlite")
    }

    /// 缩略图根（本机）。
    pub fn thumbs(&self) -> PathBuf {
        self.local.join("thumbs")
    }

    /// 回退 blob store 的元数据库（本机）。
    pub fn blobs_db(&self) -> PathBuf {
        if self.legacy {
            return legacy::blobs_db(&self.root);
        }
        self.local.join("blobs.db")
    }

    /// 回退 blob store 的数据与临时目录（库盘）。
    pub fn blobs_data(&self) -> PathBuf {
        self.root.join(LIBRARY_MARKER).join("blobs")
    }

    /// Flow blob store 的元数据库（本机）。
    pub fn flow_blobs_db(&self) -> PathBuf {
        if self.legacy {
            return legacy::flow_blobs_db(&self.root);
        }
        self.local.join("flow-blobs.db")
    }

    /// Flow blob store 的数据与临时目录（库盘）。
    pub fn flow_blobs_data(&self) -> PathBuf {
        self.root.join(LIBRARY_MARKER).join("flow-blobs")
    }
}

/// `<local_base>/libraries/<id>`。
pub fn local_dir(local_base: &Path, id: &str) -> PathBuf {
    local_base.join(LIBRARIES_DIR).join(id)
}

/// #2478 / #2480：与本机索引目录关联持久化的物理根锚点。
///
/// 锚定库根目录与 `.ppf/library-id` 的物理身份，防止 `daemon` 停机期间换入带相同
/// `.ppf/library-id` 的副本盘再重启后放行删除。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TrustedRootAnchor {
    pub version: u32,
    pub library_id: String,
    pub root_identity: platform::PhysicalFileId,
    pub marker_identity: platform::PhysicalFileId,
}

/// `<local_base>/libraries/<id>.trusted-root.json`。
pub fn trusted_root_anchor_path(local_base: &Path, id: &str) -> PathBuf {
    local_base
        .join(LIBRARIES_DIR)
        .join(format!("{id}{TRUSTED_ROOT_ANCHOR_SUFFIX}"))
}

/// 读取本机持久化的可信根锚点；缺失、损坏、版本不符或 ID 不匹配一律返 `None`（fail-closed）。
pub fn read_trusted_root_anchor(local_base: &Path, id: &str) -> Option<TrustedRootAnchor> {
    if !is_lower_hex_16(id) {
        return None;
    }
    let text = std::fs::read_to_string(trusted_root_anchor_path(local_base, id)).ok()?;
    let anchor: TrustedRootAnchor = serde_json::from_str(&text).ok()?;
    if anchor.version != TRUSTED_ROOT_ANCHOR_VERSION
        || anchor.library_id != id
        || !is_lower_hex_16(&anchor.library_id)
    {
        return None;
    }
    Some(anchor)
}

/// 通过同一受限 [`platform::PinnedLibraryRoot`] 句柄读取 `.ppf/library-id`（严格 32 位小写 hex）
/// 并返回该打开句柄的物理身份，消除逻辑标记与物理身份之间的 TOCTOU。
pub fn read_library_id_from_pinned(
    pinned: &platform::PinnedLibraryRoot,
) -> std::io::Result<(String, platform::PhysicalFileId)> {
    let rel = format!("{LIBRARY_MARKER}/{LIBRARY_ID_FILE}");
    let (file, stat) = pinned
        .open_confined_regular_file(&rel)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e.to_string()))?;
    if stat.len == 0 || stat.len > MAX_LIBRARY_ID_FILE_BYTES {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "library-id file size out of bounds",
        ));
    }
    let mut text = String::new();
    file.take(MAX_LIBRARY_ID_FILE_BYTES + 1)
        .read_to_string(&mut text)?;
    let id = text.trim();
    if !is_lower_hex_16(id) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "library-id is not 32 lowercase hex characters",
        ));
    }
    Ok((id.to_string(), stat.identity))
}

/// 以不跟随方式打开库根并通过同一受限句柄采集 `(pinned_root, library_id, marker_identity)`。
pub fn probe_pinned_library_identity(
    root: &Path,
) -> std::io::Result<(
    platform::PinnedLibraryRoot,
    String,
    platform::PhysicalFileId,
)> {
    let pinned = platform::PinnedLibraryRoot::open(root)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e.to_string()))?;
    let (library_id, marker_identity) = read_library_id_from_pinned(&pinned)?;
    Ok((pinned, library_id, marker_identity))
}

/// 在受控选库（`config.set_library`）或受控搬迁完成（`relocate::complete`）时记录持久可信根锚点。
///
/// 严禁在普通 daemon 重启或 `library.recheck` 路径调用本函数覆写锚点。
pub fn record_trusted_root_anchor(
    local_base: &Path,
    root: &Path,
    expected_id: &str,
) -> std::io::Result<TrustedRootAnchor> {
    if !is_lower_hex_16(expected_id) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "expected library id is not 32 lowercase hex characters",
        ));
    }
    let (pinned, found_id, marker_identity) = probe_pinned_library_identity(root)?;
    if found_id != expected_id {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "library-id mismatch while recording trusted root anchor",
        ));
    }
    let anchor = TrustedRootAnchor {
        version: TRUSTED_ROOT_ANCHOR_VERSION,
        library_id: found_id,
        root_identity: pinned.root_identity(),
        marker_identity,
    };
    let bytes = serde_json::to_vec_pretty(&anchor)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e.to_string()))?;
    write_atomically(&trusted_root_anchor_path(local_base, expected_id), &bytes)?;
    Ok(anchor)
}

/// 开库校验可信根失败的原因（用于诊断日志与测试断言）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TrustedRootRejection {
    /// 期望库 ID 非法。
    InvalidLibraryId,
    /// 本机尚未记录该库的持久物理锚点（如升级前的既有库），需经受控选库或搬迁确认。
    AnchorMissing,
    /// 无法以不跟随方式打开库根或读取 `.ppf/library-id`。
    OpenFailed(String),
    /// 库根内的 `.ppf/library-id` 与期望库 ID 不一致。
    LibraryIdMismatch { expected: String, found: String },
    /// 逻辑库 ID 相同，但库根或 `.ppf/library-id` 的物理身份与持久锚点不匹配（副本盘或设备号变动）。
    PhysicalIdentityMismatch,
}

impl std::fmt::Display for TrustedRootRejection {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InvalidLibraryId => write!(f, "invalid library id"),
            Self::AnchorMissing => write!(f, "trusted root anchor missing"),
            Self::OpenFailed(msg) => write!(f, "failed to open library root: {msg}"),
            Self::LibraryIdMismatch { expected, found } => {
                write!(
                    f,
                    "library id mismatch (expected {expected}, found {found})"
                )
            }
            Self::PhysicalIdentityMismatch => {
                write!(f, "physical root or marker identity mismatch")
            }
        }
    }
}

/// 已通过持久锚点核验的可信库根只读视图（由在途 [`TrustedRootLease`] 持有）。
pub struct ActiveTrustedRoot {
    library_id: String,
    canonical_root: PathBuf,
    root_identity: platform::PhysicalFileId,
    marker_identity: platform::PhysicalFileId,
    pinned_root: platform::PinnedLibraryRoot,
}

impl ActiveTrustedRoot {
    pub fn library_id(&self) -> &str {
        &self.library_id
    }

    pub fn canonical_root(&self) -> &Path {
        &self.canonical_root
    }

    pub fn root_identity(&self) -> platform::PhysicalFileId {
        self.root_identity
    }

    pub fn marker_identity(&self) -> platform::PhysicalFileId {
        self.marker_identity
    }

    pub fn pinned_root(&self) -> &platform::PinnedLibraryRoot {
        &self.pinned_root
    }
}

struct TrustedRootSlot {
    active: Option<Arc<ActiveTrustedRoot>>,
    invalidated: bool,
    /// `true` 仅表示曾显式调用过 [`TrustedLibraryRoot::invalidate`]（卸载/退出）；
    /// 与升级前尚无持久锚点的 [`TrustedLibraryRoot::disabled`] 区分，便于 `FlowDelivery`
    /// 在卸载期 fail-closed 同时不阻断旧库备份。
    explicitly_invalidated: bool,
    in_flight: usize,
}

struct TrustedRootInner {
    state: Mutex<TrustedRootSlot>,
    drained: tokio::sync::Notify,
}

/// 在途读盘/探测用方持有的可信库根租约。
///
/// 持有期间保证底层目录句柄有效；析构时先释放句柄引用再递减在途计数，若根已失效且归零则
/// 立即唤醒正在等待卸载或退出的调用方。
pub struct TrustedRootLease {
    active: Option<Arc<ActiveTrustedRoot>>,
    inner: Arc<TrustedRootInner>,
}

impl TrustedRootLease {
    fn active(&self) -> &ActiveTrustedRoot {
        // active 仅在 Drop 中被置 None，存活期间恒为 Some。
        match self.active.as_ref() {
            Some(active) => active,
            None => unreachable!("TrustedRootLease active dropped early"),
        }
    }

    pub fn library_id(&self) -> &str {
        self.active().library_id()
    }

    pub fn canonical_root(&self) -> &Path {
        self.active().canonical_root()
    }

    pub fn root_identity(&self) -> platform::PhysicalFileId {
        self.active().root_identity()
    }

    pub fn marker_identity(&self) -> platform::PhysicalFileId {
        self.active().marker_identity()
    }

    pub fn pinned_root(&self) -> &platform::PinnedLibraryRoot {
        self.active().pinned_root()
    }

    /// 在阻塞线程池中借用本租约保护的 [`ActiveTrustedRoot`] 执行文件系统探针。
    ///
    /// 调用返回前已释放工作线程上的 `Arc` 克隆，确保 [`TrustedRootLease`] 析构并归零计数时
    /// 不会残留打开的 OS 目录句柄。
    pub async fn with_blocking<F, R>(&self, f: F) -> Result<R, tokio::task::JoinError>
    where
        F: FnOnce(&ActiveTrustedRoot) -> R + Send + 'static,
        R: Send + 'static,
    {
        let active = match self.active.as_ref() {
            Some(active) => Arc::clone(active),
            None => unreachable!("TrustedRootLease active dropped early"),
        };
        tokio::task::spawn_blocking(move || f(&active)).await
    }
}

impl Drop for TrustedRootLease {
    fn drop(&mut self) {
        // 必须在唤醒卸载等待者前释放本租约持有的 Arc，确保最后一个引用释放时 OS 目录句柄已关闭。
        self.active.take();
        let notify = {
            let mut slot = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            slot.in_flight = slot.in_flight.saturating_sub(1);
            slot.invalidated && slot.in_flight == 0
        };
        if notify {
            self.inner.drained.notify_waiters();
        }
    }
}

/// #2478 / #2480：会话级可信库根控制器（可克隆共享给 `QueryEngine`、卸载审批与退出流程）。
///
/// - 仅在开库阶段通过持久物理锚点比对后启用；
/// - 既有库无锚点或物理身份变动时以 [`Self::disabled`] 保守拒绝释放验真；
/// - 退出或批准正常卸载时通过 [`Self::release_and_wait`] 先使根失效阻断新探针，再有界等待
///   在途租约退出并彻底关闭根目录句柄。
#[derive(Clone)]
pub struct TrustedLibraryRoot {
    inner: Arc<TrustedRootInner>,
}

impl TrustedLibraryRoot {
    /// 创建一个未启用的可信根控制器（所有 `try_acquire` 恒返 `None`，fail-closed）。
    pub fn disabled() -> Self {
        Self {
            inner: Arc::new(TrustedRootInner {
                state: Mutex::new(TrustedRootSlot {
                    active: None,
                    invalidated: true,
                    explicitly_invalidated: false,
                    in_flight: 0,
                }),
                drained: tokio::sync::Notify::new(),
            }),
        }
    }

    /// 是否已因卸载或退出被显式置失效。
    pub fn was_invalidated(&self) -> bool {
        let slot = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        slot.explicitly_invalidated
    }

    /// 开库校验门：以不跟随方式打开库根，经同一受限句柄读取 `.ppf/library-id`（32 位小写 hex）
    /// 与物理身份，与本机持久锚点逐项比对，全部匹配后返回已启用的 [`TrustedLibraryRoot`]。
    pub fn open_verified(
        root: &Path,
        local_base: &Path,
        expected_library_id: &str,
    ) -> Result<Self, TrustedRootRejection> {
        if !is_lower_hex_16(expected_library_id) {
            return Err(TrustedRootRejection::InvalidLibraryId);
        }
        let Some(anchor) = read_trusted_root_anchor(local_base, expected_library_id) else {
            return Err(TrustedRootRejection::AnchorMissing);
        };
        let (pinned, found_id, marker_identity) = probe_pinned_library_identity(root)
            .map_err(|e| TrustedRootRejection::OpenFailed(e.to_string()))?;
        if found_id != expected_library_id {
            return Err(TrustedRootRejection::LibraryIdMismatch {
                expected: expected_library_id.to_string(),
                found: found_id,
            });
        }
        if pinned.root_identity() != anchor.root_identity
            || marker_identity != anchor.marker_identity
        {
            return Err(TrustedRootRejection::PhysicalIdentityMismatch);
        }
        let canonical_root = pinned.canonical_root().to_path_buf();
        let root_identity = pinned.root_identity();
        let active = Arc::new(ActiveTrustedRoot {
            library_id: found_id,
            canonical_root,
            root_identity,
            marker_identity,
            pinned_root: pinned,
        });
        Ok(Self {
            inner: Arc::new(TrustedRootInner {
                state: Mutex::new(TrustedRootSlot {
                    active: Some(active),
                    invalidated: false,
                    explicitly_invalidated: false,
                    in_flight: 0,
                }),
                drained: tokio::sync::Notify::new(),
            }),
        })
    }

    /// 尝试获取在途租约；未启用或已失效（正在卸载/退出）返 `None`。
    pub fn try_acquire(&self) -> Option<TrustedRootLease> {
        let mut slot = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if slot.invalidated {
            return None;
        }
        let active = Arc::clone(slot.active.as_ref()?);
        slot.in_flight += 1;
        Some(TrustedRootLease {
            active: Some(active),
            inner: Arc::clone(&self.inner),
        })
    }

    /// 当前可信根是否仍处于有效启用态（未失效且持有活跃句柄）。
    pub fn is_valid(&self) -> bool {
        let slot = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        !slot.invalidated && slot.active.is_some()
    }

    /// 当前在途租约计数（用于可观测性与有界卸载测试）。
    pub fn in_flight_count(&self) -> usize {
        let slot = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        slot.in_flight
    }

    /// 立即使根失效、阻断新租约进入并释放控制器自身的句柄引用。
    /// 若此时无在途租约，OS 根目录句柄在返回前已关闭，返回 `true`。
    pub fn invalidate(&self) -> bool {
        let (taken, drained) = {
            let mut slot = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            slot.invalidated = true;
            slot.explicitly_invalidated = true;
            let taken = slot.active.take();
            (taken, slot.in_flight == 0)
        };
        drop(taken);
        if drained {
            self.inner.drained.notify_waiters();
        }
        drained
    }

    /// 正常卸载或退出时的有界释放：先使根失效并释放控制器句柄，随后在 `budget` 内等待所有
    /// 在途用方释放租约。返回 `true` 表示全部在途租约已清空且根目录句柄已彻底释放。
    pub async fn release_and_wait(&self, budget: std::time::Duration) -> bool {
        let deadline = tokio::time::Instant::now() + budget;
        loop {
            let notified = self.inner.drained.notified();
            if self.invalidate() {
                return true;
            }
            let now = tokio::time::Instant::now();
            if now >= deadline {
                return self.in_flight_count() == 0;
            }
            if tokio::time::timeout(deadline - now, notified)
                .await
                .is_err()
            {
                return self.in_flight_count() == 0;
            }
        }
    }
}

/// 老布局（#1260 之前）在库盘 `.ppf/` 里的各个位置——只有迁移读它们。
pub mod legacy {
    use std::path::{Path, PathBuf};

    use crate::library_location::LIBRARY_MARKER;

    pub fn index_db(root: &Path) -> PathBuf {
        root.join(LIBRARY_MARKER).join("index.sqlite")
    }
    pub fn thumbs(root: &Path) -> PathBuf {
        root.join(LIBRARY_MARKER).join("thumbs")
    }
    pub fn blobs_db(root: &Path) -> PathBuf {
        root.join(LIBRARY_MARKER).join("blobs").join("blobs.db")
    }
    pub fn flow_blobs_db(root: &Path) -> PathBuf {
        root.join(LIBRARY_MARKER)
            .join("flow-blobs")
            .join("blobs.db")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn library() -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir_all(dir.path().join(LIBRARY_MARKER)).unwrap();
        dir
    }

    #[test]
    fn library_id_is_written_once_and_kept() {
        let lib = library();
        assert_eq!(read_library_id(lib.path()), None);
        let id = ensure_library_id(lib.path()).unwrap();
        assert_eq!(id.len(), 32);
        assert_eq!(ensure_library_id(lib.path()).unwrap(), id, "写一次永不改");
        assert_eq!(read_library_id(lib.path()), Some(id));
    }

    // 库在不在：标记 + 库 ID 与本机记的一致。反证：不比库 ID ⇒ 第三段（别的库）判成在，红。
    #[test]
    fn presence_requires_the_marker_and_the_same_library_id() {
        let local = tempfile::tempdir().unwrap();
        let none = tempfile::tempdir().unwrap();
        assert_eq!(
            library_presence(&none.path().join("x"), local.path()),
            Presence::MarkerMissing
        );

        let lib = library();
        assert_eq!(
            library_presence(lib.path(), local.path()),
            Presence::Present,
            "老库还没有 ID"
        );
        let id = ensure_library_id(lib.path()).unwrap();
        record_library_id(local.path(), &id).unwrap();
        assert_eq!(
            library_presence(lib.path(), local.path()),
            Presence::Present
        );

        let other = library();
        let other_id = ensure_library_id(other.path()).unwrap();
        assert_eq!(
            library_presence(other.path(), local.path()),
            Presence::OtherLibrary {
                found: other_id,
                expected: id
            }
        );
    }

    // 老布局与迁移前完全同一组路径（迁移失败的那次启动照旧能开库）。
    #[test]
    fn the_legacy_layout_is_the_pre_1260_paths() {
        let root = Path::new("/Lib");
        let l = LibraryLayout::legacy(root);
        assert_eq!(l.index_db(), legacy::index_db(root));
        assert_eq!(l.thumbs(), legacy::thumbs(root));
        assert_eq!(l.blobs_db(), legacy::blobs_db(root));
        assert_eq!(l.flow_blobs_db(), legacy::flow_blobs_db(root));
        assert_eq!(l.blobs_data(), Path::new("/Lib/.ppf/blobs"));
    }

    #[test]
    fn service_data_is_local_and_transfer_data_stays_on_the_library() {
        let layout = LibraryLayout::new(Path::new("/Volumes/X/Lib"), Path::new("/L"), "ab");
        for local in [
            layout.index_db(),
            layout.thumbs(),
            layout.blobs_db(),
            layout.flow_blobs_db(),
        ] {
            assert!(local.starts_with("/L/libraries/ab"), "{local:?}");
        }
        for on_library in [layout.blobs_data(), layout.flow_blobs_data()] {
            assert!(
                on_library.starts_with("/Volumes/X/Lib/.ppf"),
                "{on_library:?}"
            );
        }
    }
}
