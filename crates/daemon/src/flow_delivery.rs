//! REBUILD-02 single-item native iroh-blobs delivery.
//!
//! This module is intentionally independent from `backup.rs`: the frozen
//! manifest/push/commit batch pipeline never participates. A phone first
//! offers one exact tuple; the Desktop fetches it in the background. The
//! Desktop checks the persisted current pairing epoch and the persisted grant
//! both before native fetch and before it writes a receipt.
//!
//! NET-06: `offer` used to only persist the grant — the phone then had to
//! call a long-blocking `flow.fetch` RPC itself, which welded "submit the
//! job" and "wait for the result" into one round trip (NET-01's root cause).
//! Now `offer` durably persists the grant AND immediately spawns the native
//! fetch in the background (`spawn_fetch_task`); the phone polls `status` (a
//! short, control-plane-only RPC) and pulls the receipt once it reports
//! `completed`. #1050: the `flow.fetch` / `flow.cancel` RPCs themselves are
//! gone (only phones older than Android v0.9.0 ever sent them).

use std::collections::{HashMap, VecDeque};
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use tokio::sync::{Mutex as AsyncMutex, Semaphore};
use tokio_util::sync::CancellationToken;

use core_index::{
    device_dir, verify_durable_copy_background, verify_durable_copy_inline,
    BackgroundVerifyOutcome, IncomingFile, IndexError, IngestOutcome, Ingestor,
    InlineVerifyOutcome, PublishTestHooks, SupersedeApplied, SupersedeCheck, VerifiedDurableCopy,
    VerifiedFileIdentity, INLINE_DURABLE_VERIFY_CONCURRENCY, INLINE_DURABLE_VERIFY_MAX_BYTES,
};
use platform::PlatformAdapter as _;
use proto::{
    DesktopHealth, FlowCompletionReceipt, FlowFetchRequest, FlowStatusReply, FlowSupersedeReply,
    FlowSupersedeRequest, FlowTupleRef, Reason, SupersedeRefusal,
};
use storage::{Db, DbGrantSnapshot, FlowGrant, FlowGrantState, FlowRebindOutcome};
use transport::{Blobs, ConnectionStatus, NodeId, PeerAddr};

use crate::awake::AwakeHold;
use crate::events::{EventBus, Throttle, DEFAULT_THROTTLE_WINDOW};
use crate::layout::{TrustedLibraryRoot, TrustedRootLease};
use crate::stats;
use crate::subscriptions::SubscriptionRegistry;
use crate::thumb_pregen::ThumbPregen;

type PeerFetchLock = Arc<AsyncMutex<()>>;
type FetchLocks = Arc<Mutex<HashMap<[u8; 32], PeerFetchLock>>>;
/// #1078: (peer, content hash) → in-flight fetch exit signal.
type HashFlights = Arc<Mutex<HashMap<([u8; 32], [u8; 32]), HashEntry>>>;
type Clock = Arc<dyn Fn() -> i64 + Send + Sync>;
type FreeSpaceProbe = Arc<dyn Fn(&Path) -> Option<u64> + Send + Sync>;
type VolumeIdProbe = Arc<dyn Fn(&Path) -> Option<u64> + Send + Sync>;
type AsyncUnitHook =
    Arc<dyn Fn() -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>> + Send + Sync>;
type StageHook = Arc<
    dyn Fn(FetchStage) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>>
        + Send
        + Sync,
>;

/// #1076: the points a background fetch passes between its tuple checks.
/// Only [`FlowDelivery::with_fetch_stage_hook`] observes them (tests pause a
/// fetch there to land a re-offer inside the window).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum FetchStage {
    /// Bytes fetched and `require_active` passed; nothing materialized yet.
    Verified,
    /// The photo is in the library; the receipt is not written yet.
    Ingested,
}

/// #413 §6: an active grant nobody resumed by re-offer for this
/// long is cancelled, so its partial leaves the GC protection set. Covers a
/// phone that will never come back for the item (App uninstalled, item
/// dropped while the Desktop was unreachable).
pub const GRANT_RESUME_TTL_MS: i64 = 3 * 24 * 60 * 60 * 1000;

/// Headroom kept free on top of what one item needs at offer time, and the
/// line below which an unexplained write failure is read as "disk full".
/// Covers the index WAL, thumbnails and other writers sharing the volume.
pub const SPACE_RESERVE_BYTES: u64 = 256 * 1024 * 1024;

/// #413 contract §5: the public reason a Desktop could not store an item,
/// carried as `flow.failed.reason` and as an offer rejection's `reason`. The
/// phone maps each one to `PeerFailure(PeerFailureKind)`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PeerFailure {
    /// ENOSPC / quota: the library volume has no room.
    StorageFull,
    /// The photo library folder is missing or not writable.
    LibraryUnavailable,
    /// Any other write failure (index database, blob store, ...).
    StorageFailed,
}

impl PeerFailure {
    pub fn reason(self) -> Reason {
        match self {
            Self::StorageFull => Reason::StorageFull,
            Self::LibraryUnavailable => Reason::LibraryUnavailable,
            Self::StorageFailed => Reason::StorageFailed,
        }
    }
}

/// Pure classification of a Desktop-side write failure. The io error, when
/// there is one, is trusted first; a failure that carries no usable kind
/// (blob-store errors arrive as text) is explained by the environment
/// observed right after it: a library that is gone, then a volume that is
/// out of space. Unknown free space is never guessed as full.
pub fn classify_peer_failure(
    io_kind: Option<ErrorKind>,
    library_writable: bool,
    free_bytes: Option<u64>,
) -> PeerFailure {
    match io_kind {
        Some(ErrorKind::StorageFull | ErrorKind::QuotaExceeded) => return PeerFailure::StorageFull,
        Some(ErrorKind::ReadOnlyFilesystem | ErrorKind::PermissionDenied | ErrorKind::NotFound) => {
            return PeerFailure::LibraryUnavailable
        }
        _ => {}
    }
    if !library_writable {
        PeerFailure::LibraryUnavailable
    } else if free_bytes.is_some_and(|free| free < SPACE_RESERVE_BYTES) {
        PeerFailure::StorageFull
    } else {
        PeerFailure::StorageFailed
    }
}

#[derive(Clone, Debug, thiserror::Error)]
pub enum DeliveryError {
    /// #1070: the request's pairing epoch is not the current one.
    #[error("request does not carry the current pairing epoch")]
    PairingMismatch,
    /// #1070: no grant matches this exact tuple and can still advance.
    #[error("no grant matches this exact tuple and can still advance")]
    GrantNotFound,
    /// #1070: the queue sequence is already held by another completed item.
    #[error("queue sequence is already held by another completed item")]
    GrantConflict,
    /// #1070: durable delivery state contradicts itself (a bug, not the
    /// phone's fault).
    #[error("inconsistent delivery state: {0}")]
    Inconsistent(&'static str),
    #[error("previous flow commit is still pending; retry later")]
    CommitPending,
    #[error("delivery was cancelled before completion")]
    Cancelled,
    #[error("invalid flow delivery request: {0}")]
    InvalidRequest(String),
    #[error("native iroh-blobs fetch: {0}")]
    Fetch(String),
    /// #413: each materialize failure carries its public classification
    /// (`failure`) next to the fine-grained detail stage (the variant).
    #[error("create flow staging directory: {detail}")]
    MaterializeStaging {
        failure: PeerFailure,
        detail: String,
    },
    #[error("export fetched item from blob store: {detail}")]
    MaterializeExport {
        failure: PeerFailure,
        detail: String,
    },
    #[error("ingest materialized item into the index: {detail}")]
    MaterializeIngest {
        failure: PeerFailure,
        detail: String,
    },
    #[error("durable delivery state: {0}")]
    Storage(String),
    /// #413 §7: offer-time precheck — the item cannot fit, nothing started.
    #[error("not enough free space: need {needed} bytes, {free} free")]
    InsufficientSpace { needed: u64, free: u64 },
    /// #413 §7: the photo library folder is missing or not writable.
    #[error("photo library unavailable: {0}")]
    LibraryUnavailable(String),
}

impl DeliveryError {
    /// TEL-03: fixed fine-grained failure code — one per distinct failure
    /// class (logged as `detail=` next to the public [`Self::wire_code`]).
    /// Never the wrapped `String` (that text comes from `e.to_string()` on
    /// third-party errors and may carry a path or other unknown content).
    /// Materialize is split into staging/export/ingest instead
    /// of one generic code because those are three different subsystems
    /// (filesystem, blob store, index) with different fix-it implications.
    fn detail_code(&self) -> &'static str {
        match self {
            DeliveryError::PairingMismatch => "pairing_mismatch",
            DeliveryError::GrantNotFound => "grant_not_found",
            DeliveryError::GrantConflict => "grant_conflict",
            DeliveryError::Inconsistent(_) => "inconsistent_state",
            DeliveryError::CommitPending => "commit_pending",
            DeliveryError::Cancelled => "cancelled",
            DeliveryError::InvalidRequest(_) => "invalid_request",
            DeliveryError::Fetch(_) => "fetch_failed",
            DeliveryError::MaterializeStaging { .. } => "materialize_staging_failed",
            DeliveryError::MaterializeExport { .. } => "materialize_export_failed",
            DeliveryError::MaterializeIngest { .. } => "materialize_ingest_failed",
            DeliveryError::Storage(_) => "storage_failed",
            DeliveryError::InsufficientSpace { .. } => "offer_storage_full",
            DeliveryError::LibraryUnavailable(_) => "library_unavailable",
        }
    }

    /// #413 contract §5 / #1070: the reason the phone sees — `flow.failed.reason`
    /// and an offer rejection's `reason`. Storage-side failures collapse to
    /// the three [`PeerFailure`] reasons. The log line keeps the finer
    /// [`Self::detail_code`].
    pub fn wire_code(&self) -> Reason {
        match self {
            DeliveryError::MaterializeStaging { failure, .. }
            | DeliveryError::MaterializeExport { failure, .. }
            | DeliveryError::MaterializeIngest { failure, .. } => failure.reason(),
            DeliveryError::InsufficientSpace { .. } => Reason::StorageFull,
            DeliveryError::LibraryUnavailable(_) => Reason::LibraryUnavailable,
            DeliveryError::Storage(_) | DeliveryError::CommitPending => Reason::StorageFailed,
            DeliveryError::PairingMismatch => Reason::PairingMismatch,
            DeliveryError::GrantNotFound => Reason::GrantNotFound,
            DeliveryError::GrantConflict => Reason::GrantConflict,
            DeliveryError::Cancelled => Reason::Cancelled,
            DeliveryError::InvalidRequest(_) => Reason::BadRequest,
            DeliveryError::Fetch(_) => Reason::FetchFailed,
            DeliveryError::Inconsistent(_) => Reason::Internal,
        }
    }

    /// The storage-side classification, if this is a storage-side failure.
    pub fn peer_failure(&self) -> Option<PeerFailure> {
        match self {
            DeliveryError::MaterializeStaging { failure, .. }
            | DeliveryError::MaterializeExport { failure, .. }
            | DeliveryError::MaterializeIngest { failure, .. } => Some(*failure),
            DeliveryError::InsufficientSpace { .. } => Some(PeerFailure::StorageFull),
            DeliveryError::LibraryUnavailable(_) => Some(PeerFailure::LibraryUnavailable),
            DeliveryError::Storage(_) | DeliveryError::CommitPending => {
                Some(PeerFailure::StorageFailed)
            }
            _ => None,
        }
    }
}

/// NET-05: process-local route fact for an active Flow data fetch. The map is
/// keyed by the paired control peer because desktop device rows are keyed that
/// way; the stored status itself is read from the possibly-distinct blobs
/// provider. It is neither history nor a billing source.
#[derive(Clone, Default)]
pub struct FlowPathRegistry {
    entries: Arc<Mutex<HashMap<[u8; 32], ActiveFlowPath>>>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct ActiveFlowPath {
    queue_sequence: i64,
    lease_token: String,
    status: ConnectionStatus,
}

impl FlowPathRegistry {
    /// A request has been admitted but its data-plane connection is not ready.
    /// `Unknown` means exactly that; it never guesses a route.
    pub fn begin(&self, peer: NodeId, queue_sequence: i64, lease_token: &str) -> bool {
        self.replace_if_changed(
            peer,
            ActiveFlowPath {
                queue_sequence,
                lease_token: lease_token.to_owned(),
                status: ConnectionStatus::Unknown,
            },
        )
    }

    /// Update only the exact strict item that is still active for this peer.
    pub fn set_if_current(
        &self,
        peer: NodeId,
        queue_sequence: i64,
        lease_token: &str,
        status: ConnectionStatus,
    ) -> bool {
        let mut entries = self.entries.lock().expect("flow path registry lock");
        let Some(current) = entries.get_mut(&peer.0) else {
            return false;
        };
        if current.queue_sequence != queue_sequence || current.lease_token != lease_token {
            return false;
        }
        if current.status == status {
            return false;
        }
        current.status = status;
        true
    }

    /// #1117：配对记录被删——不论哪一项，这台设备的路径登记都清掉。
    pub fn clear_peer(&self, peer: NodeId) -> bool {
        self.entries
            .lock()
            .expect("flow path registry lock")
            .remove(&peer.0)
            .is_some()
    }

    /// A late old request cannot remove a newer item's route: both lease and
    /// sequence must match. The boolean tells the caller whether to refresh UI.
    pub fn clear_if_current(&self, peer: NodeId, queue_sequence: i64, lease_token: &str) -> bool {
        let mut entries = self.entries.lock().expect("flow path registry lock");
        let Some(current) = entries.get(&peer.0) else {
            return false;
        };
        if current.queue_sequence != queue_sequence || current.lease_token != lease_token {
            return false;
        }
        entries.remove(&peer.0);
        true
    }

    /// `None` means no active Flow fetch, not that the device is offline.
    pub fn get(&self, peer: NodeId) -> Option<ConnectionStatus> {
        self.entries
            .lock()
            .expect("flow path registry lock")
            .get(&peer.0)
            .map(|entry| entry.status)
    }

    fn replace_if_changed(&self, peer: NodeId, next: ActiveFlowPath) -> bool {
        let mut entries = self.entries.lock().expect("flow path registry lock");
        if entries.get(&peer.0) == Some(&next) {
            return false;
        }
        entries.insert(peer.0, next);
        true
    }
}

/// Clears a transient route on every terminal branch, including `?` returns.
struct FlowPathGuard {
    paths: FlowPathRegistry,
    events: Option<EventBus>,
    peer: NodeId,
    queue_sequence: i64,
    lease_token: String,
}

impl FlowPathGuard {
    fn start(
        paths: FlowPathRegistry,
        events: Option<EventBus>,
        peer: NodeId,
        grant: &FlowGrant,
    ) -> Self {
        if paths.begin(peer, grant.queue_sequence, &grant.lease_token) {
            emit_device_changed(events.as_ref());
        }
        Self {
            paths,
            events,
            peer,
            queue_sequence: grant.queue_sequence,
            lease_token: grant.lease_token.clone(),
        }
    }

    fn set_path(&self, status: ConnectionStatus) {
        if self
            .paths
            .set_if_current(self.peer, self.queue_sequence, &self.lease_token, status)
        {
            emit_device_changed(self.events.as_ref());
        }
    }
}

impl Drop for FlowPathGuard {
    fn drop(&mut self) {
        if self
            .paths
            .clear_if_current(self.peer, self.queue_sequence, &self.lease_token)
        {
            emit_device_changed(self.events.as_ref());
        }
    }
}

fn emit_device_changed(events: Option<&EventBus>) {
    if let Some(events) = events {
        crate::events::emit(events, crate::events::DEVICE_CHANGED, serde_json::json!({}));
    }
}

/// #2480：按物理卷索引的进程内并发空间预留账本，防止多个并发尝试各自查询磁盘剩余空间导致双算可用容量。
#[derive(Clone, Default)]
struct VolumeSpaceLedger {
    reserved: Arc<Mutex<HashMap<u64, u64>>>,
}

impl VolumeSpaceLedger {
    fn try_reserve(
        &self,
        reqs: &[(u64, PathBuf, u64)],
        free_space: &FreeSpaceProbe,
    ) -> Result<VolumeSpaceReservation, DeliveryError> {
        let mut map = self.reserved.lock().unwrap_or_else(|e| e.into_inner());
        let mut grants = Vec::with_capacity(reqs.len());
        for (vol_id, probe_path, payload) in reqs {
            if *payload == 0 {
                continue;
            }
            if let Some(free) = free_space(probe_path) {
                let already = map.get(vol_id).copied().unwrap_or(0);
                let net_free = free.saturating_sub(already);
                let needed = payload.saturating_add(SPACE_RESERVE_BYTES);
                if net_free < needed {
                    return Err(DeliveryError::InsufficientSpace {
                        needed,
                        free: net_free,
                    });
                }
            }
            grants.push((*vol_id, *payload));
        }
        for (vol_id, payload) in &grants {
            let entry = map.entry(*vol_id).or_insert(0);
            *entry = entry.saturating_add(*payload);
        }
        Ok(VolumeSpaceReservation {
            ledger: self.clone(),
            grants,
        })
    }

    fn reserved_bytes(&self, vol_id: u64) -> u64 {
        self.reserved
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&vol_id)
            .copied()
            .unwrap_or(0)
    }

    fn release(&self, grants: &[(u64, u64)]) {
        let mut map = self.reserved.lock().unwrap_or_else(|e| e.into_inner());
        for (vol_id, amount) in grants {
            if let Some(entry) = map.get_mut(vol_id) {
                *entry = entry.saturating_sub(*amount);
                if *entry == 0 {
                    map.remove(vol_id);
                }
            }
        }
    }
}

/// #2480：单次交付尝试持有的同卷/跨卷空间预留 RAII 句柄；正常结案、失败或取消退出时自动归还。
struct VolumeSpaceReservation {
    ledger: VolumeSpaceLedger,
    grants: Vec<(u64, u64)>,
}

impl VolumeSpaceReservation {
    fn empty(ledger: VolumeSpaceLedger) -> Self {
        Self {
            ledger,
            grants: Vec::new(),
        }
    }

    fn release(&mut self) {
        if !self.grants.is_empty() {
            self.ledger.release(&self.grants);
            self.grants.clear();
        }
    }
}

impl Drop for VolumeSpaceReservation {
    fn drop(&mut self) {
        self.release();
    }
}

/// #2480：受限库根句柄包装——优先直接复用 `2478-A` 的 [`TrustedRootLease`]；卸载/退出显式失效时
/// fail-closed 返回 `LibraryUnavailable`；未配置锚点的旧库或纯单测夹具按本次调用打开受限根句柄。
enum FlowRootHandle {
    Lease(TrustedRootLease),
    Scoped(platform::PinnedLibraryRoot),
}

impl FlowRootHandle {
    fn pinned_root(&self) -> &platform::PinnedLibraryRoot {
        match self {
            Self::Lease(lease) => lease.pinned_root(),
            Self::Scoped(pinned) => pinned,
        }
    }
}

/// #2480：分离「携带新 `provider` 票据的明确 `offer`」与「无票据只读 `status` 验盘」的数据结构，
/// 严禁用必须带 `provider` 的 `FlowFetchRequest` 装载无票据验盘。
#[derive(Clone)]
enum VerifyTrigger {
    OfferWithProvider {
        grant: Box<FlowGrant>,
        request: Box<FlowFetchRequest>,
    },
    StatusOnly,
}

/// #2480：单一 per-tuple `TupleAttemptSlot` 掌管的四阶段所有权（无第二套旁路待验表）。
#[derive(Clone)]
enum TupleOwnerPhase {
    /// 历史 `completed` 行正在后台流式验盘（SQLite 保持原 `completed` 与原 `receipt_id` 不动）。
    VerifyingCompleted { db_snap: DbGrantSnapshot },
    /// 待验途中被 `suspend` 暂停（驻槽屏蔽陈旧回执，等下次明确 `offer`）。
    VerifySuspended { db_snap: DbGrantSnapshot },
    // A failed read is not evidence that the existing receipt is corrupt.
    VerifyError {
        db_snap: DbGrantSnapshot,
        error: DeliveryError,
    },
    /// 活跃拉取 / `#1668` 同 hash 合并复用 / 导出 / 入库提交（`state = 'active'`）。
    ActiveDelivery,
    /// 已证坏件但尚无新 `provider` 票据（保留历史 `completed` 行，对匹配 `lease` 的 `status` 返 `cancelled`）。
    CorruptAwaitingOffer { db_snap: DbGrantSnapshot },
}

/// 超过 16 MiB 或信号量满额转后台验盘成功后，向紧随其后的**单次** `status` 轮询移交结果的一次性票据。
///
/// 绝非进程内完成布尔缓存：单次消费即从槽位移除，且消费时仍须相对可信根执行轻量 `fstatat` 复核
/// `(dev_or_vol, ino_or_file_id, bytes, mtime_ns)`；任何后续 `status` 均须重新按实盘证据核验。
struct VerifyReadyOnce {
    stat: AsyncMutex<Option<tokio::task::JoinHandle<Result<bool, DeliveryError>>>>,
    db_snap: DbGrantSnapshot,
    rel_path: String,
    identity: VerifiedFileIdentity,
    expires_at: std::time::Instant,
}

const VERIFY_READY_ONCE_TTL: std::time::Duration = std::time::Duration::from_secs(30);

/// #2480：按 `(peer, pairing_id, queue_sequence)` 唯一索引的元组单槽键。
#[derive(Clone, Debug, Eq, Hash, PartialEq)]
struct TupleSlotKey {
    peer: [u8; 32],
    pairing_id: String,
    queue_sequence: i64,
}

impl TupleSlotKey {
    fn of_grant(peer: NodeId, grant: &FlowGrant) -> Self {
        Self {
            peer: peer.0,
            pairing_id: grant.pairing_id.clone(),
            queue_sequence: grant.queue_sequence,
        }
    }

    fn of_tuple(peer: NodeId, tuple: &FlowTupleRef) -> Self {
        Self {
            peer: peer.0,
            pairing_id: tuple.pairing_id.clone(),
            queue_sequence: tuple.queue_sequence as i64,
        }
    }
}

// Failed CAS writes (notably SQLITE_FULL) must remain observable. Never
// consult this fallback ahead of a matching completed or cancelled row.
#[derive(Default)]
struct FailedOutcomeCache(VecDeque<(TupleSlotKey, String, FlowStatusReply)>);

impl FailedOutcomeCache {
    fn get(&self, key: &TupleSlotKey, lease: &str) -> Option<FlowStatusReply> {
        self.0
            .iter()
            .find(|(k, l, _)| k == key && l == lease)
            .map(|(_, _, reply)| reply.clone())
    }

    fn remove(&mut self, key: &TupleSlotKey, lease: &str) {
        self.0.retain(|(k, l, _)| k != key || l != lease);
    }

    fn insert(&mut self, key: TupleSlotKey, lease: String, reply: FlowStatusReply) {
        self.remove(&key, &lease);
        if self.0.len() == FAILED_OUTCOME_CAPACITY {
            self.0.pop_front();
        }
        self.0.push_back((key, lease, reply));
    }
}

struct TupleAttemptSlot {
    owner_gen: u64,
    reserved_gen: u64,
    lease_token: String,
    phase: Option<TupleOwnerPhase>,
    committing: bool,
    commit_settled: CancellationToken,
    cancel: CancellationToken,
    exited: Option<CancellationToken>,
    task_running: bool,
    ready_once: Option<Arc<VerifyReadyOnce>>,
}

impl TupleAttemptSlot {
    fn empty() -> Self {
        Self {
            owner_gen: 0,
            reserved_gen: 0,
            lease_token: String::new(),
            phase: None,
            committing: false,
            commit_settled: CancellationToken::new(),
            cancel: CancellationToken::new(),
            exited: None,
            task_running: false,
            ready_once: None,
        }
    }

    fn is_garbage(&self) -> bool {
        !self.task_running
            && !self.committing
            && self.phase.is_none()
            && self.ready_once.is_none()
            && self.owner_gen == self.reserved_gen
    }
}

/// #2480：进入第一处不可逆文件发布前获取的提交阶段守卫；析构时释放 `committing` 并唤醒后继等待者。
struct CommitGuard {
    tasks: FlowTaskRegistry,
    key: TupleSlotKey,
    owner_gen: u64,
}

impl Drop for CommitGuard {
    fn drop(&mut self) {
        self.tasks.leave_commit(&self.key, self.owner_gen);
    }
}

/// NET-06 / #2480：每个 `(peer, pairing_id, queue_sequence)` 唯一的单槽所有权注册表。
#[derive(Clone, Default)]
pub struct FlowTaskRegistry {
    slots: Arc<Mutex<HashMap<TupleSlotKey, TupleAttemptSlot>>>,
    /// #1078: in-flight fetch keyed by (control peer, content hash).
    hashes: HashFlights,
    next_generation: Arc<AtomicU64>,
}

/// #1078: an entry in the hash-keyed in-flight map.
struct HashEntry {
    exited: CancellationToken,
    generation: u64,
}

/// #1078: a claim on one (peer, hash) in-flight fetch.
struct HashFlight {
    tasks: FlowTaskRegistry,
    peer: [u8; 32],
    hash: [u8; 32],
    generation: u64,
}

impl Drop for HashFlight {
    fn drop(&mut self) {
        self.tasks
            .release_hash(&self.peer, &self.hash, self.generation);
    }
}

/// #1668: how a background delivery task ended.
enum FetchTaskOutcome {
    Fetched(FlowCompletionReceipt),
    Reused,
}

/// 后台任务（`ActiveDelivery` 或 `VerifyingCompleted`）的退出守卫：
/// 仅在 `slot.owner_gen == self.owner_gen` 时清理运行态并唤醒等待 `exited` 的调用方。
struct TaskExit {
    tasks: FlowTaskRegistry,
    key: TupleSlotKey,
    owner_gen: u64,
    exited: CancellationToken,
}

impl Drop for TaskExit {
    fn drop(&mut self) {
        self.tasks.on_task_exit(&self.key, self.owner_gen);
        self.exited.cancel();
    }
}

pub(crate) use storage::FLOW_RETRY_AFTER_MS;
pub(crate) const FAILED_OUTCOME_CAPACITY: usize = 1024;
pub(crate) const STATUS_VERIFY_WAIT: std::time::Duration = std::time::Duration::from_millis(50);
pub(crate) const CANCEL_AWAIT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(2);

#[must_use = "await the interrupted tasks' exit"]
struct Interrupted(Vec<CancellationToken>);

impl Interrupted {
    fn count(&self) -> usize {
        self.0.len()
    }

    async fn exited(self) -> bool {
        self.exited_by(tokio::time::Instant::now() + CANCEL_AWAIT_TIMEOUT)
            .await
    }

    async fn exited_by(self, deadline: tokio::time::Instant) -> bool {
        let drain = async {
            for exited in &self.0 {
                exited.cancelled().await;
            }
        };
        if tokio::time::timeout_at(deadline, drain).await.is_err() {
            tracing::warn!("flow cancellation timeout; detaching previous generation");
            // Wake same-content joiners as well; release_hash checks generation.
            for exited in self.0 {
                exited.cancel();
            }
            return false;
        }
        true
    }
}

/// `status` 读取单槽时观察到的已决/进行中阶段。
enum CompletedSlotObservation {
    None,
    VerifySuspended,
    VerifyError(DeliveryError),
    CorruptAwaitingOffer,
    VerifyingRunning,
    ReadyOnce(Arc<VerifyReadyOnce>),
}

impl FlowTaskRegistry {
    fn next_gen(&self) -> u64 {
        self.next_generation.fetch_add(1, Ordering::Relaxed) + 1
    }

    /// True if a background task is currently running for this exact `(tuple, lease_token)`.
    fn is_running(&self, peer: NodeId, grant: &FlowGrant) -> bool {
        let key = TupleSlotKey::of_grant(peer, grant);
        let slots = self.slots.lock().expect("flow task registry lock");
        slots.get(&key).is_some_and(|s| {
            s.task_running && !s.cancel.is_cancelled() && s.lease_token == grant.lease_token
        })
    }

    fn is_verifying(&self, key: &TupleSlotKey, lease: &str) -> bool {
        self.slots
            .lock()
            .expect("flow task registry lock")
            .get(key)
            .is_some_and(|s| {
                s.lease_token == lease
                    && s.task_running
                    && !s.cancel.is_cancelled()
                    && matches!(s.phase, Some(TupleOwnerPhase::VerifyingCompleted { .. }))
            })
    }

    fn is_live_active_for_lease(&self, key: &TupleSlotKey, lease_token: &str) -> bool {
        let slots = self.slots.lock().expect("flow task registry lock");
        slots.get(key).is_some_and(|s| {
            s.task_running
                && s.lease_token == lease_token
                && !s.cancel.is_cancelled()
                && matches!(s.phase, Some(TupleOwnerPhase::ActiveDelivery))
        })
    }

    // Only CommitGuard::drop proves that publication has settled. A timeout
    // ends the caller's wait, never the writer's ownership or exit signal.
    async fn await_commit(
        settled: CancellationToken,
        deadline: tokio::time::Instant,
    ) -> Result<(), DeliveryError> {
        tokio::time::timeout_at(deadline, settled.cancelled())
            .await
            .map_err(|_| {
                tracing::warn!("flow commit still pending; retaining owner");
                DeliveryError::CommitPending
            })
    }

    async fn wait_until_not_committing(&self, key: &TupleSlotKey) -> Result<(), DeliveryError> {
        let deadline = tokio::time::Instant::now() + CANCEL_AWAIT_TIMEOUT;
        loop {
            let settled = {
                let slots = self.slots.lock().expect("flow task registry lock");
                let Some(slot) = slots.get(key).filter(|s| s.committing) else {
                    return Ok(());
                };
                slot.commit_settled.clone()
            };
            Self::await_commit(settled, deadline).await?;
        }
    }

    /// 预约本槽位的新尝试代次，并通知仍在运行的前任任务退出（不持锁等待）。
    async fn reserve_and_stop_previous(&self, key: &TupleSlotKey) -> Result<u64, DeliveryError> {
        let deadline = tokio::time::Instant::now() + CANCEL_AWAIT_TIMEOUT;
        loop {
            let wait_action = {
                let mut slots = self.slots.lock().expect("flow task registry lock");
                let slot = slots
                    .entry(key.clone())
                    .or_insert_with(TupleAttemptSlot::empty);
                if slot.committing {
                    Err(slot.commit_settled.clone())
                } else {
                    let my_res = self.next_gen();
                    slot.reserved_gen = my_res;
                    slot.ready_once = None;
                    let old_exited = if slot.task_running {
                        slot.cancel.cancel();
                        slot.exited.clone()
                    } else {
                        None
                    };
                    Ok((my_res, old_exited))
                }
            };
            match wait_action {
                Err(settled) => Self::await_commit(settled, deadline).await?,
                Ok((my_res, old_exited)) => {
                    if let Some(exited) = old_exited {
                        Interrupted(vec![exited]).exited_by(deadline).await;
                        let mut slots = self.slots.lock().expect("flow task registry lock");
                        if let Some(slot) = slots
                            .get_mut(key)
                            .filter(|s| s.reserved_gen == my_res && s.cancel.is_cancelled())
                        {
                            slot.task_running = false;
                            slot.exited = None;
                            slot.phase = None;
                        }
                    }
                    return Ok(my_res);
                }
            }
        }
    }

    /// 跨等待后核对 `reserved_gen` 仍当前并安装新后台任务所有权；失配返 `None`。
    fn install_task_if_reserved(
        &self,
        key: &TupleSlotKey,
        reserved_gen: u64,
        lease_token: String,
        phase: TupleOwnerPhase,
    ) -> Option<(u64, CancellationToken, CancellationToken)> {
        let mut slots = self.slots.lock().expect("flow task registry lock");
        let slot = slots.get_mut(key)?;
        if slot.reserved_gen != reserved_gen || slot.committing || slot.task_running {
            return None;
        }
        let cancel = CancellationToken::new();
        let exited = CancellationToken::new();
        slot.owner_gen = reserved_gen;
        slot.lease_token = lease_token;
        slot.phase = Some(phase);
        slot.cancel = cancel.clone();
        slot.exited = Some(exited.clone());
        slot.task_running = true;
        slot.ready_once = None;
        Some((reserved_gen, cancel, exited))
    }

    /// 原子尝试安装 `VerifyingCompleted(StatusOnly)`（仅在空闲无预约时安装，已有进行中的验盘则共享）。
    fn try_install_status_verify_if_idle(
        &self,
        key: &TupleSlotKey,
        lease_token: String,
        db_snap: DbGrantSnapshot,
    ) -> Option<(u64, CancellationToken, CancellationToken)> {
        let mut slots = self.slots.lock().expect("flow task registry lock");
        let slot = slots
            .entry(key.clone())
            .or_insert_with(TupleAttemptSlot::empty);
        if slot.task_running || slot.committing || slot.owner_gen != slot.reserved_gen {
            return None;
        }
        let gen = self.next_gen();
        let cancel = CancellationToken::new();
        let exited = CancellationToken::new();
        slot.owner_gen = gen;
        slot.reserved_gen = gen;
        slot.lease_token = lease_token;
        slot.phase = Some(TupleOwnerPhase::VerifyingCompleted { db_snap });
        slot.cancel = cancel.clone();
        slot.exited = Some(exited.clone());
        slot.task_running = true;
        slot.ready_once = None;
        Some((gen, cancel, exited))
    }

    /// 第一处不可逆文件发布前的最终内存裁决门：仅当 `owner_gen` 仍当前且未取消时置 `committing = true`。
    fn enter_commit(&self, key: &TupleSlotKey, owner_gen: u64) -> Option<CommitGuard> {
        let mut slots = self.slots.lock().expect("flow task registry lock");
        let slot = slots.get_mut(key)?;
        if slot.owner_gen != owner_gen || slot.cancel.is_cancelled() || slot.committing {
            return None;
        }
        slot.commit_settled = CancellationToken::new();
        slot.committing = true;
        Some(CommitGuard {
            tasks: self.clone(),
            key: key.clone(),
            owner_gen,
        })
    }

    /// 内联坏件重开 CAS 前的提交门：仅当 `reserved_gen` 仍当前且无任务/提交在途时置 `committing = true`
    /// 并绑定 `owner_gen = reserved_gen` 与 `lease_token`，使并发 `cancel_for_tuple` 必须等重开与安装完成。
    fn enter_commit_if_reserved(
        &self,
        key: &TupleSlotKey,
        reserved_gen: u64,
        lease_token: String,
    ) -> Option<CommitGuard> {
        let mut slots = self.slots.lock().expect("flow task registry lock");
        let slot = slots.get_mut(key)?;
        if slot.reserved_gen != reserved_gen || slot.committing || slot.task_running {
            return None;
        }
        slot.owner_gen = reserved_gen;
        slot.cancel = CancellationToken::new();
        slot.lease_token = lease_token;
        slot.commit_settled = CancellationToken::new();
        slot.committing = true;
        Some(CommitGuard {
            tasks: self.clone(),
            key: key.clone(),
            owner_gen: reserved_gen,
        })
    }

    /// 在持有 `enter_commit_if_reserved` 的 `CommitGuard` 期间原子安装新后台任务所有权。
    fn install_task_while_committing(
        &self,
        key: &TupleSlotKey,
        owner_gen: u64,
        lease_token: String,
        phase: TupleOwnerPhase,
    ) -> Option<(u64, CancellationToken, CancellationToken)> {
        let mut slots = self.slots.lock().expect("flow task registry lock");
        let slot = slots.get_mut(key)?;
        if slot.owner_gen != owner_gen
            || slot.reserved_gen != owner_gen
            || !slot.committing
            || slot.cancel.is_cancelled()
            || slot.task_running
        {
            return None;
        }
        let cancel = CancellationToken::new();
        let exited = CancellationToken::new();
        slot.lease_token = lease_token;
        slot.phase = Some(phase);
        slot.cancel = cancel.clone();
        slot.exited = Some(exited.clone());
        slot.task_running = true;
        slot.ready_once = None;
        Some((owner_gen, cancel, exited))
    }

    fn leave_commit(&self, key: &TupleSlotKey, owner_gen: u64) {
        let mut slots = self.slots.lock().expect("flow task registry lock");
        if let Some(slot) = slots.get_mut(key) {
            if slot.owner_gen == owner_gen && slot.committing {
                slot.committing = false;
                slot.commit_settled.cancel();
                if slot.is_garbage() {
                    slots.remove(key);
                }
            }
        }
    }

    /// 跨等待后校验当前后台任务是否仍是有效所有者且未被取消。
    fn is_current_owner_and_live(&self, key: &TupleSlotKey, owner_gen: u64) -> bool {
        let slots = self.slots.lock().expect("flow task registry lock");
        slots
            .get(key)
            .is_some_and(|s| s.owner_gen == owner_gen && !s.cancel.is_cancelled())
    }

    /// 后台验盘检出坏件且由 `OfferWithProvider` 触发、CAS 重开成功后，同代次无缝切换至 `ActiveDelivery`。
    fn promote_verify_to_active_if_owner(
        &self,
        key: &TupleSlotKey,
        owner_gen: u64,
        lease_token: String,
    ) -> bool {
        let mut slots = self.slots.lock().expect("flow task registry lock");
        let Some(slot) = slots.get_mut(key) else {
            return false;
        };
        if slot.owner_gen != owner_gen || slot.cancel.is_cancelled() {
            return false;
        }
        slot.lease_token = lease_token;
        slot.phase = Some(TupleOwnerPhase::ActiveDelivery);
        true
    }

    /// 后台任务完成时仅在仍为当前 `owner_gen` 且未取消时落位目标状态（如 `CorruptAwaitingOffer` 或一次性 `ready_once`）。
    fn settle_verify_if_owner(
        &self,
        key: &TupleSlotKey,
        owner_gen: u64,
        next_phase: Option<TupleOwnerPhase>,
        ready_once: Option<VerifyReadyOnce>,
    ) -> bool {
        let mut slots = self.slots.lock().expect("flow task registry lock");
        let Some(slot) = slots.get_mut(key) else {
            return false;
        };
        if slot.owner_gen != owner_gen || slot.cancel.is_cancelled() {
            return false;
        }
        slot.phase = next_phase;
        slot.ready_once = ready_once.map(Arc::new);
        true
    }

    /// 健康重绑成功后清理旧快照对应的静止状态（`CorruptAwaitingOffer` / `VerifySuspended` / `ready_once`），
    /// 绝不干扰已接管的活跃任务。
    fn clear_quiescent_matching_snap(&self, key: &TupleSlotKey, db_snap: &DbGrantSnapshot) {
        let mut slots = self.slots.lock().expect("flow task registry lock");
        let Some(slot) = slots.get_mut(key) else {
            return;
        };
        if slot.task_running || slot.committing || slot.owner_gen != slot.reserved_gen {
            return;
        }
        let matches = match &slot.phase {
            Some(
                TupleOwnerPhase::CorruptAwaitingOffer { db_snap: s }
                | TupleOwnerPhase::VerifyError { db_snap: s, .. }
                | TupleOwnerPhase::VerifySuspended { db_snap: s },
            ) => s == db_snap,
            _ => false,
        };
        if matches {
            slot.phase = None;
        }
        if slot
            .ready_once
            .as_ref()
            .is_some_and(|r| &r.db_snap == db_snap)
        {
            slot.ready_once = None;
        }
        if slot.is_garbage() {
            slots.remove(key);
        }
    }

    /// 票据属于槽位，不属于某次 RPC。超时只放弃等待，下一次继续等待同一个 stat。
    async fn consume_stat(
        &self,
        key: &TupleSlotKey,
        ready: &Arc<VerifyReadyOnce>,
        deadline: tokio::time::Instant,
        check: impl FnOnce() -> Result<bool, DeliveryError> + Send + 'static,
    ) -> Result<Option<bool>, DeliveryError> {
        let Ok(mut pending) = ready.stat.try_lock() else {
            return Ok(None);
        };
        let handle = pending.get_or_insert_with(|| tokio::task::spawn_blocking(check));
        let Ok(result) = tokio::time::timeout_at(deadline, handle).await else {
            return Ok(None);
        };
        // 不重复 poll 已完成的 JoinHandle；代次变化或并发消费后不得发布旧结果。
        *pending = None;
        let mut slots = self.slots.lock().expect("flow task registry lock");
        let Some(slot) = slots.get_mut(key) else {
            return Ok(None);
        };
        if !slot
            .ready_once
            .as_ref()
            .is_some_and(|current| Arc::ptr_eq(current, ready))
        {
            return Ok(None);
        }
        slot.ready_once = None;
        if slot.is_garbage() {
            slots.remove(key);
        }
        let valid = result
            .map_err(|_| DeliveryError::Inconsistent("status verification worker stopped"))??;
        Ok(Some(valid && ready.expires_at > std::time::Instant::now()))
    }

    /// `status` 查询历史 `completed` 行时读取单槽现态；一次性 `ready_once` 被消费即清除。
    fn observe_completed_slot(
        &self,
        key: &TupleSlotKey,
        db_snap: &DbGrantSnapshot,
    ) -> CompletedSlotObservation {
        let mut slots = self.slots.lock().expect("flow task registry lock");
        let Some(slot) = slots.get_mut(key) else {
            return CompletedSlotObservation::None;
        };
        if let Some(ready) = &slot.ready_once {
            if ready.db_snap == *db_snap && ready.expires_at > std::time::Instant::now() {
                return CompletedSlotObservation::ReadyOnce(ready.clone());
            }
            slot.ready_once = None;
        }
        match &slot.phase {
            Some(TupleOwnerPhase::VerifyError { db_snap: s, error }) if s == db_snap => {
                let error = error.clone();
                slot.phase = None;
                if slot.is_garbage() {
                    slots.remove(key);
                }
                CompletedSlotObservation::VerifyError(error)
            }
            Some(TupleOwnerPhase::VerifySuspended { db_snap: s }) if s == db_snap => {
                CompletedSlotObservation::VerifySuspended
            }
            Some(TupleOwnerPhase::CorruptAwaitingOffer { db_snap: s }) if s == db_snap => {
                CompletedSlotObservation::CorruptAwaitingOffer
            }
            Some(TupleOwnerPhase::VerifyingCompleted { db_snap: s, .. })
                if s == db_snap && slot.task_running =>
            {
                CompletedSlotObservation::VerifyingRunning
            }
            _ => {
                if slot.is_garbage() {
                    slots.remove(key);
                }
                CompletedSlotObservation::None
            }
        }
    }

    /// 任务退出守卫回调：仅在 `owner_gen` 仍匹配时清除运行态。
    fn on_task_exit(&self, key: &TupleSlotKey, owner_gen: u64) {
        let mut slots = self.slots.lock().expect("flow task registry lock");
        let remove = if let Some(slot) = slots.get_mut(key) {
            if slot.owner_gen == owner_gen {
                slot.task_running = false;
                slot.exited = None;
                // 活跃阶段退出时若未转为静止态（如 CorruptAwaitingOffer / VerifySuspended），清空 phase。
                if matches!(
                    slot.phase,
                    Some(
                        TupleOwnerPhase::ActiveDelivery
                            | TupleOwnerPhase::VerifyingCompleted { .. }
                    )
                ) {
                    slot.phase = None;
                }
                slot.is_garbage()
            } else {
                false
            }
        } else {
            false
        };
        if remove {
            slots.remove(key);
        }
    }

    /// #2480：`suspend` 仅中断匹配 `lease_token` 的当前任务，等其退出后再次核对 `owner_gen` 与
    /// `reserved_gen` 仍未变化才写入 `VerifySuspended`；等待期间若被新尝试 B 接管（即便同 `lease`），
    /// 保守退出绝不误停 B。
    async fn suspend_matching_lease(
        &self,
        key: &TupleSlotKey,
        lease_token: &str,
    ) -> Result<(), DeliveryError> {
        let deadline = tokio::time::Instant::now() + CANCEL_AWAIT_TIMEOUT;
        let mut generation = None;
        let (target_gen, verifying_snap, exited) = loop {
            let settled = {
                let mut slots = self.slots.lock().expect("flow task registry lock");
                let Some(slot) = slots.get_mut(key) else {
                    return Ok(());
                };
                if slot.lease_token != lease_token
                    || generation.is_some_and(|g| g != slot.owner_gen)
                {
                    return Ok(());
                }
                if !slot.committing {
                    slot.ready_once = None;
                    if !slot.task_running {
                        if slot.is_garbage() {
                            slots.remove(key);
                        }
                        return Ok(());
                    }
                    let snap = match &slot.phase {
                        Some(TupleOwnerPhase::VerifyingCompleted { db_snap }) => {
                            Some(db_snap.clone())
                        }
                        _ => None,
                    };
                    // Cancellation and entry to commit are mutually exclusive under this lock.
                    slot.cancel.cancel();
                    break (slot.owner_gen, snap, slot.exited.clone());
                }
                generation = Some(slot.owner_gen);
                slot.commit_settled.clone()
            };
            Self::await_commit(settled, deadline).await?;
        };
        if let Some(ex) = exited {
            Interrupted(vec![ex]).exited_by(deadline).await;
            self.on_task_exit(key, target_gen);
        }
        if let Some(snap) = verifying_snap {
            let mut slots = self.slots.lock().expect("flow task registry lock");
            let slot = slots
                .entry(key.clone())
                .or_insert_with(TupleAttemptSlot::empty);
            if (slot.owner_gen == target_gen && slot.reserved_gen == target_gen)
                || (slot.owner_gen == 0 && slot.reserved_gen == 0)
            {
                // 若 TaskExit 已移除了空槽，仍仅在无新接管者时落位 VerifySuspended。
                if slot.owner_gen == 0 {
                    slot.owner_gen = target_gen;
                    slot.reserved_gen = target_gen;
                    slot.lease_token = lease_token.to_string();
                }
                slot.phase = Some(TupleOwnerPhase::VerifySuspended { db_snap: snap });
                slot.task_running = false;
                slot.exited = None;
                slot.ready_once = None;
            }
        }
        Ok(())
    }

    /// 显式整单取消：若当前任务已进 `committing` 则先锁外等待结案；否则推进 `reserved_gen` 并取消当前尝试，
    /// 保证取消与首次不可逆文件发布争抢中，赢在发布前时 0 落盘。
    async fn cancel_for_tuple(
        &self,
        key: &TupleSlotKey,
        lease_token: &str,
    ) -> Result<Option<CancellationToken>, DeliveryError> {
        let deadline = tokio::time::Instant::now() + CANCEL_AWAIT_TIMEOUT;
        loop {
            let step = {
                let mut slots = self.slots.lock().expect("flow task registry lock");
                let Some(slot) = slots.get_mut(key) else {
                    return Ok(None);
                };
                if slot.lease_token != lease_token {
                    return Ok(None);
                }
                if slot.committing {
                    Err(slot.commit_settled.clone())
                } else {
                    let cancel_gen = self.next_gen();
                    slot.reserved_gen = cancel_gen;
                    slot.cancel.cancel();
                    slot.ready_once = None;
                    let exited = slot.exited.clone();
                    if !slot.task_running {
                        slot.owner_gen = cancel_gen;
                        slot.phase = None;
                        if slot.is_garbage() {
                            slots.remove(key);
                        }
                    }
                    Ok(exited)
                }
            };
            match step {
                Err(settled) => Self::await_commit(settled, deadline).await?,
                Ok(exited) => return Ok(exited),
            }
        }
    }

    /// #1078: atomically claim (peer, hash) for a fetch.
    fn claim_hash(
        &self,
        peer: [u8; 32],
        hash: [u8; 32],
        exited: CancellationToken,
    ) -> Result<u64, CancellationToken> {
        let mut hashes = self.hashes.lock().expect("flow hash flight lock");
        match hashes.get(&(peer, hash)) {
            Some(entry) if !entry.exited.is_cancelled() => Err(entry.exited.clone()),
            _ => {
                let generation = self.next_gen();
                hashes.insert((peer, hash), HashEntry { exited, generation });
                Ok(generation)
            }
        }
    }

    /// #1078: release a (peer, hash) claim.
    fn release_hash(&self, peer: &[u8; 32], hash: &[u8; 32], generation: u64) {
        let mut hashes = self.hashes.lock().expect("flow hash flight lock");
        if hashes
            .get(&(*peer, *hash))
            .is_some_and(|e| e.generation == generation)
        {
            hashes.remove(&(*peer, *hash));
        }
    }

    /// #563 `device.revoke`: cancel every task registered for this control peer.
    fn interrupt_peer(&self, peer: NodeId) -> Interrupted {
        let mut slots = self.slots.lock().expect("flow task registry lock");
        let mut out = Vec::new();
        slots.retain(|key, slot| {
            if key.peer != peer.0 {
                return true;
            }
            slot.cancel.cancel();
            slot.ready_once = None;
            if slot.committing {
                // A group timeout may wake its own waiter, not the actual writer's joiners.
                out.push(
                    slot.exited
                        .as_ref()
                        .unwrap_or(&slot.commit_settled)
                        .child_token(),
                );
                true
            } else if let Some(ex) = slot.exited.clone() {
                out.push(ex);
                true
            } else {
                false
            }
        });
        Interrupted(out)
    }

    /// #1260: library volume is being ejected — cancel every running task & drop idle state.
    fn interrupt_all(&self) -> Interrupted {
        let mut slots = self.slots.lock().expect("flow task registry lock");
        let mut out = Vec::new();
        slots.retain(|_, slot| {
            slot.cancel.cancel();
            slot.ready_once = None;
            if slot.committing {
                // A group timeout may wake its own waiter, not the actual writer's joiners.
                out.push(
                    slot.exited
                        .as_ref()
                        .unwrap_or(&slot.commit_settled)
                        .child_token(),
                );
                true
            } else if let Some(ex) = slot.exited.clone() {
                out.push(ex);
                true
            } else {
                false
            }
        });
        Interrupted(out)
    }
}

/// #1126: see [`FlowDelivery::provider_endpoints`].
type ProviderEndpoints = Arc<Mutex<HashMap<[u8; 32], Vec<NodeId>>>>;

/// #1126: how many provider endpoints to remember per phone (it rebinds on network trouble and
/// after parking; older ones are long closed).
const PROVIDER_ENDPOINTS_PER_PEER: usize = 4;

/// Adapter from a current flow item to the native iroh-blobs receiver.
#[derive(Clone)]
pub struct FlowDelivery {
    db: Db,
    blobs: Arc<Blobs>,
    ingestor: Ingestor,
    staging: PathBuf,
    /// DESK-11: mirrors `BackupEngine`'s throttle — a completed fetch signals
    /// the desktop timeline the same way a legacy batch ingest does. `None`
    /// (the pre-fix default) means "no one is listening", matching how
    /// `main.rs` constructs this port today.
    throttle: Option<Throttle>,
    /// NET-05: process-local path state for currently-active Flow data streams.
    paths: FlowPathRegistry,
    /// Path mutations notify the desktop device rows independently of the
    /// ingestion throttle above.
    events: Option<EventBus>,
    /// Android can retry an item after its RPC times out while the daemon is
    /// still materializing that same fetch. One lock per paired phone prevents
    /// the retry from deleting or moving the first fetch's staging path.
    fetch_locks: FetchLocks,
    /// #1126: the provider endpoints each paired phone's fetches dialled (a phone's upload
    /// provider runs its own endpoint identity, not the phone's control-plane NodeId). Removing
    /// the phone closes these too, so its provider hears the 410. A few most recent per phone.
    provider_endpoints: ProviderEndpoints,
    /// NET-06: process-local registry of the background native-fetch task
    /// per exact tuple, so `suspend`/`cancel_by_tuple` can interrupt it and
    /// `status` can tell "still working" from "stopped".
    tasks: FlowTaskRegistry,
    failures: Arc<Mutex<FailedOutcomeCache>>,
    /// NET-25: 只用来在推送发出时记一句"这台手机此刻在不在订阅表里"。
    /// `None`（测试/单组件构造）= 不记这一维，推送行为完全不变。
    subscriptions: Option<SubscriptionRegistry>,
    /// NET-26 (#419): every running background fetch task holds one lease;
    /// the platform "stay awake" assertion lives while any lease does.
    /// Default is a no-op; `main.rs` wires [`AwakeHold::platform`].
    awake: AwakeHold,
    /// #413: the photo library folder (the daemon data dir). Health and the
    /// materialize guard check it; nothing here ever recreates it.
    library_root: PathBuf,
    /// #413 §6: resume-deadline clock (unix ms). Tests inject one.
    now: Clock,
    /// #413 §7: free bytes on `library_root`'s volume. Tests inject one.
    free_space: FreeSpaceProbe,
    /// IDX-06 (#442): background thumbnail pre-generation. `None` = no
    /// pre-generation; `thumb.get` still generates on first view.
    thumbs: Option<ThumbPregen>,
    /// #1260: thumbnail root (local disk). Defaults to the library's `.ppf/thumbs` (old layout).
    thumbs_root: PathBuf,
    /// NET-29 (#467): how long one native fetch may go without receiving a
    /// payload byte before it fails as `fetch_failed`. Tests inject one.
    fetch_byte_stall: std::time::Duration,
    /// #763: landing folders (`originals/<device>/<yyyy>/<mm>`) where a real
    /// ingest failed. `hello.health` re-probes each one and reports the
    /// library unwritable for that phone until the folder takes a file
    /// again. Process-local: a daemon restart forgets them (one more failed
    /// item re-learns the folder).
    landing_failures: Arc<Mutex<std::collections::HashSet<PathBuf>>>,
    /// #1076: see [`FetchStage`]. `None` in production.
    stage_hook: Option<StageHook>,
    /// #2480：直接复用 `2478-A` 的持久锚定可信库根控制器（卸载/退出失效后 fail-closed）。
    trusted_root: Option<TrustedLibraryRoot>,
    /// #2480：`flow-blobs` 数据目录（与 `staging` / `library_root` 按实际物理卷分别预算）。
    blobs_data_dir: PathBuf,
    /// #2480：控制面内联实盘 BLAKE3 核验非阻塞并发上限（`Semaphore::new(4)`）。
    inline_verify_sem: Arc<Semaphore>,
    /// #2480：内联核验单文件字节上限（默认 16 MiB，测试可覆盖）。
    inline_verify_max_bytes: u64,
    /// #2480：按物理卷索引的进程内并发空间预留账本。
    volume_ledger: VolumeSpaceLedger,
    /// #2480：路径到物理卷 ID 探测（默认 `platform::volume_id_of_path`，测试可注入）。
    volume_id: VolumeIdProbe,
    /// #2480：测试/模拟强制按复制回退高水位公式预算。
    force_copy_fallback_budget: bool,
    /// #2480：受限原子发布阶段测试门闩（生产恒 `None`）。
    publish_hooks: Option<PublishTestHooks>,
    /// #2480：后台流式验盘每读完一块触发的测试回调（生产恒 `None`）。
    verify_chunk_hook: Option<Arc<dyn Fn(usize) + Send + Sync>>,
    /// #2480：第一处不可逆文件发布前 `enter_commit` 之前的测试门闩（生产恒 `None`）。
    pre_commit_hook: Option<AsyncUnitHook>,
}

/// #763: bound on remembered failing landing folders. Each is one month of
/// one phone; past the cap a new failure is simply not remembered (the phone
/// side still stops on its own retry cap).
const MAX_LANDING_FAILURES: usize = 64;

/// NET-29 (#467) capture 1: the daemon's fetch sent its request and then
/// waited forever — no bytes, no error — while the phone kept polling an
/// `active` grant. With no byte progress for this long the fetch fails, the
/// daemon pushes `flow.failed` (`fetch_failed` → a path failure on the phone)
/// and the phone serves and offers again. Byte progress resets the clock, so
/// only a transfer that has stopped moving is cut. Set below the phone's own
/// 180 s byte-stall give-up (`BYTE_STALL_THRESHOLD_MS`) so the desktop, which
/// sees the stall first-hand, reports it first.
pub const FETCH_BYTE_STALL_LIMIT: std::time::Duration = std::time::Duration::from_secs(60);

impl FlowDelivery {
    /// `library_root` is the daemon data directory. The dedicated flow blob
    /// store is deliberately not the legacy `.ppf/blobs` inbox: that legacy
    /// store is cleared on daemon startup, while this store retains native
    /// partials across restart for iroh-blobs resume.
    pub fn new(db: Db, blobs: Arc<Blobs>, library_root: impl AsRef<Path>) -> Self {
        let root = library_root.as_ref().to_path_buf();
        Self {
            ingestor: Ingestor::new(db.clone(), &root)
                .with_file_name_sanitizer(platform::adapter().ingest_file_name_sanitizer()),
            db,
            blobs,
            staging: root.join(".ppf/flow-staging"),
            blobs_data_dir: root.join(".ppf/flow-blobs"),
            throttle: None,
            paths: FlowPathRegistry::default(),
            events: None,
            fetch_locks: Arc::default(),
            provider_endpoints: Arc::default(),
            tasks: FlowTaskRegistry::default(),
            failures: Default::default(),
            subscriptions: None,
            awake: AwakeHold::noop(),
            thumbs_root: root.join(".ppf/thumbs"),
            library_root: root,
            now: Arc::new(unix_ms_now),
            free_space: Arc::new(platform_free_bytes),
            thumbs: None,
            fetch_byte_stall: FETCH_BYTE_STALL_LIMIT,
            landing_failures: Arc::default(),
            stage_hook: None,
            trusted_root: None,
            inline_verify_sem: Arc::new(Semaphore::new(INLINE_DURABLE_VERIFY_CONCURRENCY)),
            inline_verify_max_bytes: INLINE_DURABLE_VERIFY_MAX_BYTES,
            volume_ledger: VolumeSpaceLedger::default(),
            volume_id: Arc::new(platform::volume_id_of_path),
            force_copy_fallback_budget: false,
            publish_hooks: None,
            verify_chunk_hook: None,
            pre_commit_hook: None,
        }
    }

    /// Run exactly once, before accepting offers (never on clone or reconnect).
    pub async fn converge_on_boot(&self) -> Result<(), DeliveryError> {
        match self.db.converge_inflight_grants_on_boot().await {
            Ok(0) => {}
            Ok(count) => tracing::info!(count, "recovered interrupted flow deliveries"),
            Err(error) => {
                // Storage now projects interrupted leases as failed on read and
                // retries persistence before admitting any new active lease.
                tracing::warn!(%error, "flow recovery write deferred; serving interrupted leases read-only");
            }
        }
        Ok(())
    }

    /// #2480：复用 `2478-A` 落地的持久可信库根控制器。
    pub fn with_trusted_root(mut self, trusted_root: TrustedLibraryRoot) -> Self {
        self.trusted_root = Some(trusted_root);
        self
    }

    /// #2480：指定 `flow-blobs` 数据目录用于按物理卷分别预算高水位。
    pub fn with_blobs_data_dir(mut self, dir: impl Into<PathBuf>) -> Self {
        self.blobs_data_dir = dir.into();
        self
    }

    /// #2480：覆盖内联实盘 BLAKE3 核验的单文件字节上限（测试用，默认 16 MiB）。
    pub fn with_inline_verify_max_bytes(mut self, max_bytes: u64) -> Self {
        self.inline_verify_max_bytes = max_bytes;
        self
    }

    /// #2480：覆盖内联实盘核验信号量（测试用，验证满额立即转后台不排队等待）。
    pub fn with_inline_verify_semaphore(mut self, sem: Arc<Semaphore>) -> Self {
        self.inline_verify_sem = sem;
        self
    }

    /// #2480：注入受限发布阶段门闩（`TC-CORE-039` 用）。
    pub fn with_publish_hooks(mut self, hooks: PublishTestHooks) -> Self {
        if hooks.force_copy_fallback {
            self.force_copy_fallback_budget = true;
        }
        self.publish_hooks = Some(hooks);
        self
    }

    /// #2480：强制按复制回退同卷高水位公式预算（测试用）。
    pub fn with_force_copy_fallback_budget(mut self, force: bool) -> Self {
        self.force_copy_fallback_budget = force;
        self
    }

    /// #2480：注入物理卷 ID 探测（测试多卷/同卷分别预算）。
    pub fn with_volume_id_probe(
        mut self,
        probe: impl Fn(&Path) -> Option<u64> + Send + Sync + 'static,
    ) -> Self {
        self.volume_id = Arc::new(probe);
        self
    }

    /// #2480：后台流式验盘分块回调（测试用，确定性在块间暂停/触发并发操作，零 sleep）。
    pub fn with_verify_chunk_hook(mut self, hook: impl Fn(usize) + Send + Sync + 'static) -> Self {
        self.verify_chunk_hook = Some(Arc::new(hook));
        self
    }

    /// #2480：第一处不可逆文件发布前 `enter_commit` 之前的测试门闩（`TC-CORE-038` 取消争抢用）。
    pub fn with_pre_commit_hook(
        mut self,
        hook: impl Fn() -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>>
            + Send
            + Sync
            + 'static,
    ) -> Self {
        self.pre_commit_hook = Some(Arc::new(hook));
        self
    }

    /// #2480：观测当前路径所在物理卷的在途预留字节数（供测试断言结案后预留归零）。
    pub fn reserved_volume_bytes(&self, path: &Path) -> u64 {
        let vol = (self.volume_id)(path).unwrap_or(0);
        self.volume_ledger.reserved_bytes(vol)
    }

    fn acquire_root_handle(&self) -> Result<FlowRootHandle, DeliveryError> {
        if let Some(tr) = &self.trusted_root {
            if let Some(lease) = tr.try_acquire() {
                return Ok(FlowRootHandle::Lease(lease));
            }
            if tr.was_invalidated() {
                return Err(DeliveryError::LibraryUnavailable(
                    "trusted library root invalidated".into(),
                ));
            }
        }
        platform::PinnedLibraryRoot::open(&self.library_root)
            .map(FlowRootHandle::Scoped)
            .map_err(|e| DeliveryError::LibraryUnavailable(e.to_string()))
    }

    /// NET-29: override [`FETCH_BYTE_STALL_LIMIT`] (tests).
    pub fn with_fetch_byte_stall(mut self, limit: std::time::Duration) -> Self {
        self.fetch_byte_stall = limit;
        self
    }

    /// #1076: await `hook` at each [`FetchStage`] of a background fetch (tests).
    pub fn with_fetch_stage_hook(
        mut self,
        hook: impl Fn(FetchStage) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>>
            + Send
            + Sync
            + 'static,
    ) -> Self {
        self.stage_hook = Some(Arc::new(hook));
        self
    }

    async fn reached(&self, stage: FetchStage) {
        if let Some(hook) = &self.stage_hook {
            hook(stage).await;
        }
    }

    /// IDX-06 (#442): hand every freshly materialized item to the
    /// low-priority thumbnail pre-generation pool.
    /// #1260: thumbnails live on the local disk (`LibraryLayout::thumbs`).
    pub fn with_thumbs_root(mut self, thumbs_root: impl Into<PathBuf>) -> Self {
        self.thumbs_root = thumbs_root.into();
        self
    }

    pub fn with_thumb_pregen(mut self, thumbs: ThumbPregen) -> Self {
        self.thumbs = Some(thumbs);
        self
    }

    /// #413 §6: override the resume-deadline clock (unix ms).
    pub fn with_clock(mut self, now: impl Fn() -> i64 + Send + Sync + 'static) -> Self {
        self.now = Arc::new(now);
        self
    }

    /// #413 §7: override the free-space source for the library volume.
    pub fn with_free_space_probe(
        mut self,
        probe: impl Fn(&Path) -> Option<u64> + Send + Sync + 'static,
    ) -> Self {
        self.free_space = Arc::new(probe);
        self
    }

    /// #413 §7 / contract §5: the `hello.health` answer for `peer`. Filesystem
    /// probes run off the async workers: a sleeping external drive can stall
    /// `statvfs`, and hello is on the control path.
    ///
    /// #763: `library_writable` answers "can this phone's next photo land",
    /// not only "is `.ppf/` writable": see [`landing_writable`].
    pub async fn health(&self, peer: NodeId) -> DesktopHealth {
        let root = self.library_root.clone();
        let probe = self.free_space.clone();
        let failures = self.landing_failures.clone();
        let (free, writable) = tokio::task::spawn_blocking(move || {
            (probe(&root), landing_writable(&root, &peer, &failures))
        })
        .await
        .unwrap_or((None, false));
        DesktopHealth {
            free_bytes: free.map(|bytes| i64::try_from(bytes).unwrap_or(i64::MAX)),
            library_writable: writable,
            index_ok: self.db.index_health_check().await.is_ok(),
        }
    }

    /// Classify a storage-side failure against the environment right now.
    fn classify(&self, io_kind: Option<ErrorKind>) -> PeerFailure {
        // #555：Full（盘满）不算「不可用」——否则 classify_peer_failure 的
        // !writable → LibraryUnavailable 分支会先抢走，free 检查永远轮不到。
        classify_peer_failure(
            io_kind,
            library_probe(&self.library_root) != LibraryProbe::Unavailable,
            (self.free_space)(&self.library_root),
        )
    }

    fn ingest_failure(&self, error: &IndexError) -> DeliveryError {
        let io_kind = match error {
            IndexError::Storage(err) if sqlite_full(err) => Some(ErrorKind::StorageFull),
            IndexError::Io { source, path } => {
                self.remember_landing_failure(path);
                Some(source.kind())
            }
            _ => None,
        };
        DeliveryError::MaterializeIngest {
            failure: self.classify(io_kind),
            detail: error.to_string(),
        }
    }

    /// #763: an ingest failed at `path`; remember the landing folder it
    /// belongs to so `hello.health` stops reporting this phone's library as
    /// writable until that folder takes a file again. Paths outside
    /// `originals/` (staging, the source file) say nothing about landing.
    fn remember_landing_failure(&self, path: &Path) {
        let Some(dir) = landing_dir_of(&self.library_root, path) else {
            return;
        };
        let mut failures = self
            .landing_failures
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if failures.len() < MAX_LANDING_FAILURES || failures.contains(&dir) {
            tracing::warn!(dir = %dir.display(), "flow: landing folder refused a photo; health reports it until it accepts one");
            failures.insert(dir);
        }
    }

    /// #413 §7 / #2480: offer-time admission & per-volume reservation.
    ///
    /// 按 `blobs_data_dir`、`staging` 与 `library_root` 各自实际所在物理卷分别累加所需空间：
    /// - 同卷且进入复制回退分支时：所需空间 = `剩余 blob 写量 + 完整导出 + 完整复制 + 256 MiB 保留量`；
    /// - 经 [`VolumeSpaceLedger`] 原子扣除同卷在途预留字节，避免并发尝试双算可用空间；
    /// - 返回的 RAII [`VolumeSpaceReservation`] 随任务结案/失败/取消自动归还。
    async fn admit_and_reserve(
        &self,
        hash: &[u8; 32],
        size_bytes: i64,
    ) -> Result<VolumeSpaceReservation, DeliveryError> {
        match library_probe(&self.library_root) {
            LibraryProbe::Unavailable => {
                return Err(DeliveryError::LibraryUnavailable(
                    "library folder missing or not writable".into(),
                ));
            }
            LibraryProbe::Full => {
                return Err(DeliveryError::InsufficientSpace {
                    needed: SPACE_RESERVE_BYTES,
                    free: (self.free_space)(&self.library_root).unwrap_or(0),
                });
            }
            LibraryProbe::Writable => {}
        }
        let Ok(size) = u64::try_from(size_bytes) else {
            return Ok(VolumeSpaceReservation::empty(self.volume_ledger.clone()));
        };
        if size == 0 {
            return Ok(VolumeSpaceReservation::empty(self.volume_ledger.clone()));
        }
        let partial = self.blobs.local_bytes(*hash).await.unwrap_or(0).min(size);
        let remaining_blob = size.saturating_sub(partial);

        let blobs_vol = (self.volume_id)(&self.blobs_data_dir).unwrap_or(0);
        let staging_vol = (self.volume_id)(&self.staging).unwrap_or(0);
        let lib_vol = (self.volume_id)(&self.library_root).unwrap_or(0);
        let needs_copy_budget = self.force_copy_fallback_budget
            || !platform::ConfinedDirHandle::supports_direct_proven_hard_link()
            || staging_vol != lib_vol;

        let mut reqs: Vec<(u64, PathBuf, u64)> = Vec::new();
        let mut add_req = |vol: u64, path: &Path, bytes: u64| {
            if bytes == 0 {
                return;
            }
            if let Some((_, _, existing)) = reqs.iter_mut().find(|(v, _, _)| *v == vol) {
                *existing = existing.saturating_add(bytes);
            } else {
                reqs.push((vol, path.to_path_buf(), bytes));
            }
        };
        add_req(blobs_vol, &self.blobs_data_dir, remaining_blob);
        add_req(staging_vol, &self.staging, size);
        if needs_copy_budget {
            add_req(lib_vol, &self.library_root, size);
        }

        self.volume_ledger.try_reserve(&reqs, &self.free_space)
    }

    fn effective_publish_hooks(&self) -> Option<PublishTestHooks> {
        let mut hooks = self.publish_hooks.clone().unwrap_or_default();
        let already_budgeted_copy = self.force_copy_fallback_budget
            || !platform::ConfinedDirHandle::supports_direct_proven_hard_link()
            || (self.volume_id)(&self.staging) != (self.volume_id)(&self.library_root);
        if !already_budgeted_copy && hooks.before_copy_reserve.is_none() {
            // 若在支持硬链的平台上因文件系统退回复制分支（如 exFAT/FAT32），
            // 在建临时件前动态校验并核对同卷仍有 `size + 256 MiB` 净余量，防止无预算写爆盘。
            let ledger = self.volume_ledger.clone();
            let free_space = self.free_space.clone();
            let volume_id = self.volume_id.clone();
            let lib_root = self.library_root.clone();
            hooks.before_copy_reserve = Some(Arc::new(move |copy_bytes: u64| {
                let vol = volume_id(&lib_root).unwrap_or(0);
                if let Some(free) = free_space(&lib_root) {
                    let net_free = free.saturating_sub(ledger.reserved_bytes(vol));
                    let needed = copy_bytes.saturating_add(SPACE_RESERVE_BYTES);
                    if net_free < needed {
                        return Err(std::io::Error::from(ErrorKind::StorageFull));
                    }
                }
                Ok(())
            }));
        }
        Some(hooks)
    }

    /// #413 §6: cancel every active grant nobody resumed within
    /// [`GRANT_RESUME_TTL_MS`], so GC may reclaim its partial. A grant whose
    /// fetch is still running in this process is never expired, however old
    /// its last offer. Returns how many grants were cancelled.
    pub async fn expire_stale_grants(&self) -> Result<usize, DeliveryError> {
        let cutoff = (self.now)().saturating_sub(GRANT_RESUME_TTL_MS);
        let stale = self
            .db
            .stale_active_flow_grants(cutoff)
            .await
            .map_err(storage_error)?;
        let mut expired = 0;
        for grant in stale {
            let peer = match array32(&grant.node_id) {
                Some(bytes) => NodeId(bytes),
                None => continue,
            };
            if self.tasks.is_running(peer, &grant) {
                continue;
            }
            if self
                .db
                .cancel_flow_grant(&grant)
                .await
                .map_err(storage_error)?
            {
                tracing::info!(
                    "flow grant expired after {} days without resume seq={} peer={peer:?}",
                    GRANT_RESUME_TTL_MS / (24 * 60 * 60 * 1000),
                    grant.queue_sequence
                );
                expired += 1;
            }
        }
        Ok(expired)
    }

    /// NET-26 (#419): hold this awake assertion while any background fetch
    /// task runs (reference counted across tasks, released by the last).
    pub fn with_awake(mut self, awake: AwakeHold) -> Self {
        self.awake = awake;
        self
    }

    /// NET-25: 接上按 `NodeId` 登记的订阅表，**只读**，只为 `emit_flow_delivered`
    /// 那行日志服务——推送本身发不发、发给谁，一概不受影响。
    pub fn with_subscriptions(mut self, subscriptions: SubscriptionRegistry) -> Self {
        self.subscriptions = Some(subscriptions);
        self
    }

    /// DESK-11: wire the desktop timeline event bus, same contract as
    /// `BackupEngine::with_events` — a completed fetch's ingest schedules a
    /// throttled `timeline.invalidated` instead of leaving the desktop to
    /// wait for the next batch/hourly reconcile.
    pub fn with_events(self, events: EventBus) -> Self {
        self.with_events_and_window(events, DEFAULT_THROTTLE_WINDOW)
    }

    /// Variant with an injectable throttle window — same rationale as
    /// `BackupEngine::with_events_and_window` (tests need a deterministic,
    /// short window rather than relying on wall-clock timing).
    pub fn with_events_and_window(mut self, events: EventBus, window: std::time::Duration) -> Self {
        self.throttle = Some(Throttle::new(events.clone(), window));
        self.events = Some(events);
        self
    }

    /// Main injects the same registry into IPC, so `devices.list` can expose
    /// only an active Flow's real data-plane path without persisting it.
    pub fn with_path_registry(mut self, paths: FlowPathRegistry) -> Self {
        self.paths = paths;
        self
    }

    pub fn path_registry(&self) -> FlowPathRegistry {
        self.paths.clone()
    }

    /// Persist the current exact grant, then immediately start the native
    /// fetch in the background (idempotent: a no-op if one is already
    /// running for this exact tuple). This method itself never touches the
    /// data plane and always returns promptly — "offer秒回" per the card.
    /// NET-24: replies with the same [`FlowStatusReply`] a `flow.status`
    /// call issued right now would return. The async-202 shape stays for
    /// work that really is async (`state == "active"`), but when the grant
    /// is already terminal at offer time — NET-20's content dedup, NET-22's
    /// rebind of an already-completed tuple — the terminal state travels
    /// back on the reply the caller is already blocked on. Standard 202
    /// practice: 200/201-with-the-result and 202-go-poll are chosen per
    /// response, not fixed per endpoint (cf. Docker Registry v2 blob mount:
    /// 201 when the digest is already present, 202 when an upload is
    /// actually needed).
    pub async fn offer(
        &self,
        peer: NodeId,
        request: &FlowFetchRequest,
    ) -> Result<FlowStatusReply, DeliveryError> {
        self.offer_inner(peer, request).await
    }

    async fn offer_inner(
        &self,
        peer: NodeId,
        request: &FlowFetchRequest,
    ) -> Result<FlowStatusReply, DeliveryError> {
        // DIAG-B：offer 到达时这台手机有没有挂着订阅。手机的推送订阅是在 offer 之后才建的，
        // 与后面的 `flow.delivered push … peer_subscribed=` 对照，判断推送是否早于订阅。
        tracing::info!(
            "flow.offer received seq={} peer_subscribed={} peer={peer:?}",
            request.queue_sequence,
            self.subscriptions.as_ref().map_or_else(
                || "unwired".to_string(),
                |r| r.is_subscribed(peer).to_string()
            ),
        );
        let checked = self.checked_request(peer, request).await?;
        self.provider_for(&checked)?;
        let hash = array32(&checked.content_hash).expect("validated by checked_request");
        let slot_key = TupleSlotKey::of_grant(peer, &checked);
        let pair_hint = pair_hint_for_request(request);

        for _round in 0..4 {
            let mut grant = checked.clone();
            self.tasks.wait_until_not_committing(&slot_key).await?;

            // 先查持久行：历史 completed 元组必须经实盘内容核验与快照 CAS（严禁未验盘直接重绑）。
            if let Some(existing) = self
                .db
                .flow_grant(&peer.0, &grant.pairing_id, grant.queue_sequence)
                .await
                .map_err(storage_error)?
            {
                restore_missing_source_meta(&mut grant, request, &existing);
                if existing.lease_token != grant.lease_token
                    || matches!(
                        existing.state,
                        FlowGrantState::Active | FlowGrantState::Failed
                    )
                {
                    if let Some(reply) = self.failure_reply(&slot_key, &grant.lease_token).await? {
                        return Ok(reply);
                    }
                }
                if existing.state == FlowGrantState::Completed {
                    if existing.content_hash != grant.content_hash {
                        return Err(DeliveryError::GrantConflict);
                    }
                    let db_snap = DbGrantSnapshot::from(&existing);
                    let root_handle = self.acquire_root_handle()?;
                    let inline = verify_durable_copy_inline(
                        &self.db,
                        root_handle.pinned_root(),
                        &hash,
                        &self.inline_verify_sem,
                        self.inline_verify_max_bytes,
                    )
                    .await
                    .map_err(|e| self.ingest_failure(&e))?;

                    match inline {
                        InlineVerifyOutcome::Verified(copy) => {
                            let source_hint = source_hint_for_grant(&grant);
                            match self
                                .ingestor
                                .rebind_completed_flow_grant_verified_with_pair(
                                    root_handle.pinned_root(),
                                    &copy,
                                    &grant,
                                    &db_snap,
                                    &source_hint,
                                    pair_hint.as_ref(),
                                )
                                .await
                                .map_err(|e| self.ingest_failure(&e))?
                            {
                                FlowRebindOutcome::Rebound { pair_changed, .. } => {
                                    drop(copy);
                                    drop(root_handle);
                                    if pair_changed {
                                        if let Some(throttle) = &self.throttle {
                                            throttle.signal();
                                        }
                                    }
                                    self.tasks
                                        .clear_quiescent_matching_snap(&slot_key, &db_snap);
                                    let rebound = self.matching_grant(&grant).await?;
                                    let receipt = self.persisted_receipt(&rebound).await?;
                                    self.emit_flow_delivered(peer, &rebound, &receipt);
                                    return Ok(FlowStatusReply {
                                        state: "completed".into(),
                                        receipt: Some(receipt),
                                        task_running: false,
                                        ..Default::default()
                                    });
                                }
                                FlowRebindOutcome::SnapshotMismatch => continue,
                                FlowRebindOutcome::AssetMissing => {
                                    // 核验后、提交前文件发生变动：跌落至下方坏件重开路径。
                                }
                            }
                        }
                        InlineVerifyOutcome::NeedsBackgroundHash(_) => {
                            drop(root_handle);
                            let my_res = self.tasks.reserve_and_stop_previous(&slot_key).await?;
                            let phase = TupleOwnerPhase::VerifyingCompleted {
                                db_snap: db_snap.clone(),
                            };
                            if let Some((owner_gen, cancel, exited)) =
                                self.tasks.install_task_if_reserved(
                                    &slot_key,
                                    my_res,
                                    grant.lease_token.clone(),
                                    phase,
                                )
                            {
                                self.spawn_verify_completed_task(
                                    peer,
                                    slot_key.clone(),
                                    owner_gen,
                                    cancel,
                                    exited,
                                    VerifyTrigger::OfferWithProvider {
                                        grant: Box::new(grant.clone()),
                                        request: Box::new(request.clone()),
                                    },
                                    db_snap,
                                    hash,
                                );
                                return Ok(FlowStatusReply {
                                    state: "active".into(),
                                    receipt: None,
                                    task_running: true,
                                    ..Default::default()
                                });
                            }
                            // 预约被新尝试顶掉：只读现态返回。
                            return self
                                .status(
                                    peer,
                                    &FlowTupleRef {
                                        queue_sequence: request.queue_sequence,
                                        pairing_id: request.pairing_id.clone(),
                                        lease_token: request.lease_token.clone(),
                                    },
                                )
                                .await;
                        }
                        InlineVerifyOutcome::NotDurable => {}
                    }

                    // 已证坏件且当前为携带有效 provider 的明确 offer：过容量准入后按旧快照 CAS 重开。
                    drop(root_handle);
                    let reservation = self.admit_and_reserve(&hash, request.size_bytes).await?;
                    let my_res = self.tasks.reserve_and_stop_previous(&slot_key).await?;
                    let Some(reopen_guard) = self.tasks.enter_commit_if_reserved(
                        &slot_key,
                        my_res,
                        grant.lease_token.clone(),
                    ) else {
                        drop(reservation);
                        return self
                            .status(
                                peer,
                                &FlowTupleRef {
                                    queue_sequence: request.queue_sequence,
                                    pairing_id: request.pairing_id.clone(),
                                    lease_token: request.lease_token.clone(),
                                },
                            )
                            .await;
                    };
                    let reopened = self
                        .db
                        .reopen_corrupt_completed_flow_grant_cas(&grant, &db_snap, (self.now)())
                        .await
                        .map_err(storage_error)?;
                    if !reopened {
                        drop(reopen_guard);
                        drop(reservation);
                        continue;
                    }
                    let stored = self.matching_grant(&grant).await?;
                    let spawned = self.tasks.install_task_while_committing(
                        &slot_key,
                        my_res,
                        stored.lease_token.clone(),
                        TupleOwnerPhase::ActiveDelivery,
                    );
                    drop(reopen_guard);
                    if let Some((owner_gen, cancel, exited)) = spawned {
                        self.spawn_fetch_task_owned(
                            peer,
                            slot_key,
                            owner_gen,
                            cancel,
                            exited,
                            stored.clone(),
                            request.clone(),
                            reservation,
                            false,
                        );
                    }
                    return Ok(FlowStatusReply {
                        state: "active".into(),
                        receipt: None,
                        task_running: self.tasks.is_running(peer, &stored),
                        ..Default::default()
                    });
                }
            }

            // 非 completed 元组：先走受限实盘内联核验（NET-20，16 MiB + Semaphore(4) 非阻塞）。
            let root_handle = self.acquire_root_handle()?;
            let inline = verify_durable_copy_inline(
                &self.db,
                root_handle.pinned_root(),
                &hash,
                &self.inline_verify_sem,
                self.inline_verify_max_bytes,
            )
            .await
            .map_err(|e| self.ingest_failure(&e))?;

            match inline {
                InlineVerifyOutcome::Verified(copy) => {
                    self.db
                        .upsert_flow_grant_at(&grant, (self.now)())
                        .await
                        .map_err(storage_error)?;
                    let stored = self.matching_grant(&grant).await?;
                    if stored.state == FlowGrantState::Failed {
                        return self.reply_for_grant(peer, &stored).await;
                    }
                    if stored.state == FlowGrantState::Completed {
                        drop(copy);
                        drop(root_handle);
                        continue;
                    }
                    match self
                        .try_complete_without_fetch_verified(
                            None,
                            peer,
                            root_handle.pinned_root(),
                            &copy,
                            &stored,
                            pair_hint.as_ref(),
                        )
                        .await
                    {
                        Ok(Some(reply)) => return Ok(reply),
                        Ok(None) => {}
                        Err(error) => {
                            if !self
                                .tasks
                                .is_live_active_for_lease(&slot_key, &stored.lease_token)
                            {
                                self.record_failure(peer, &stored, &error).await;
                            }
                            return Err(error);
                        }
                    }
                    // 核验后、提交前原图被外部删改：若同 lease 任务仍在跑（#1076）保留原任务，否则准入重拉。
                    drop(copy);
                    drop(root_handle);
                    if self
                        .tasks
                        .is_live_active_for_lease(&slot_key, &stored.lease_token)
                    {
                        return Ok(FlowStatusReply {
                            state: "active".into(),
                            receipt: None,
                            task_running: self.tasks.is_running(peer, &stored),
                            ..Default::default()
                        });
                    }
                    let reservation = match self.admit_and_reserve(&hash, request.size_bytes).await
                    {
                        Ok(r) => r,
                        Err(err) => {
                            self.record_failure(peer, &stored, &err).await;
                            return Err(err);
                        }
                    };
                    return self
                        .launch_active_delivery(
                            peer,
                            slot_key,
                            stored,
                            request.clone(),
                            reservation,
                            false,
                        )
                        .await;
                }
                InlineVerifyOutcome::NeedsBackgroundHash(_) => {
                    drop(root_handle);
                    // 索引存在但超过 16 MiB 或内联并发满额：不阻塞控制面，转入后台先验盘（完好则零流量去重，坏件再过准入拉取）。
                    self.db
                        .upsert_flow_grant_at(&grant, (self.now)())
                        .await
                        .map_err(storage_error)?;
                    let stored = self.matching_grant(&grant).await?;
                    if stored.state == FlowGrantState::Failed {
                        return self.reply_for_grant(peer, &stored).await;
                    }
                    if stored.state == FlowGrantState::Completed {
                        continue;
                    }
                    if self
                        .tasks
                        .is_live_active_for_lease(&slot_key, &stored.lease_token)
                    {
                        return Ok(FlowStatusReply {
                            state: "active".into(),
                            receipt: None,
                            task_running: self.tasks.is_running(peer, &stored),
                            ..Default::default()
                        });
                    }
                    return self
                        .launch_active_delivery(
                            peer,
                            slot_key,
                            stored,
                            request.clone(),
                            VolumeSpaceReservation::empty(self.volume_ledger.clone()),
                            true,
                        )
                        .await;
                }
                InlineVerifyOutcome::NotDurable => {
                    drop(root_handle);
                    // #1076：同 lease 的活跃拉取任务仍在运行且未被取消，保留原任务并刷新 provider / 续传时钟。
                    if self
                        .tasks
                        .is_live_active_for_lease(&slot_key, &grant.lease_token)
                    {
                        self.db
                            .upsert_flow_grant_at(&grant, (self.now)())
                            .await
                            .map_err(storage_error)?;
                        let stored = self.matching_grant(&grant).await?;
                        if stored.state == FlowGrantState::Failed {
                            return self.reply_for_grant(peer, &stored).await;
                        }
                        if stored.state == FlowGrantState::Completed {
                            continue;
                        }
                        return Ok(FlowStatusReply {
                            state: "active".into(),
                            receipt: None,
                            task_running: self.tasks.is_running(peer, &stored),
                            ..Default::default()
                        });
                    }
                    let reservation = self.admit_and_reserve(&hash, request.size_bytes).await?;
                    self.db
                        .upsert_flow_grant_at(&grant, (self.now)())
                        .await
                        .map_err(storage_error)?;
                    let stored = self.matching_grant(&grant).await?;
                    if stored.state == FlowGrantState::Failed {
                        return self.reply_for_grant(peer, &stored).await;
                    }
                    if stored.state == FlowGrantState::Completed {
                        drop(reservation);
                        continue;
                    }
                    return self
                        .launch_active_delivery(
                            peer,
                            slot_key,
                            stored,
                            request.clone(),
                            reservation,
                            false,
                        )
                        .await;
                }
            }
        }
        Err(DeliveryError::Inconsistent(
            "flow offer retry budget exhausted due to concurrent state changes",
        ))
    }

    async fn launch_active_delivery(
        &self,
        peer: NodeId,
        slot_key: TupleSlotKey,
        stored: FlowGrant,
        request: FlowFetchRequest,
        reservation: VolumeSpaceReservation,
        verify_existing_first: bool,
    ) -> Result<FlowStatusReply, DeliveryError> {
        let my_res = self.tasks.reserve_and_stop_previous(&slot_key).await?;
        if let Some((owner_gen, cancel, exited)) = self.tasks.install_task_if_reserved(
            &slot_key,
            my_res,
            stored.lease_token.clone(),
            TupleOwnerPhase::ActiveDelivery,
        ) {
            self.spawn_fetch_task_owned(
                peer,
                slot_key,
                owner_gen,
                cancel,
                exited,
                stored.clone(),
                request,
                reservation,
                verify_existing_first,
            );
        }
        Ok(FlowStatusReply {
            state: "active".into(),
            receipt: None,
            task_running: self.tasks.is_running(peer, &stored),
            ..Default::default()
        })
    }

    #[allow(clippy::too_many_arguments)]
    async fn try_complete_without_fetch_verified(
        &self,
        reservation: Option<&mut VolumeSpaceReservation>,
        peer: NodeId,
        pinned_root: &platform::PinnedLibraryRoot,
        verified: &VerifiedDurableCopy,
        grant: &FlowGrant,
        pair_hint: Option<&core_index::PairHint>,
    ) -> Result<Option<FlowStatusReply>, DeliveryError> {
        let receipt_id = receipt_id()?;
        let source_hint = source_hint_for_grant(grant);
        match self
            .ingestor
            .complete_duplicate_flow_grant_verified_with_pair(
                pinned_root,
                verified,
                grant,
                &receipt_id,
                &source_hint,
                pair_hint,
            )
            .await
            .map_err(|e| self.ingest_failure(&e))?
        {
            storage::FlowDuplicateCompleteOutcome::Completed { pair_changed, .. } => {
                if pair_changed {
                    if let Some(throttle) = &self.throttle {
                        throttle.signal();
                    }
                }
                let receipt = receipt_from(grant, receipt_id);
                if let Some(reservation) = reservation {
                    reservation.release();
                }
                self.emit_flow_delivered(peer, grant, &receipt);
                Ok(Some(FlowStatusReply {
                    state: "completed".into(),
                    receipt: Some(receipt),
                    task_running: false,
                    ..Default::default()
                }))
            }
            storage::FlowDuplicateCompleteOutcome::GrantNotActive => {
                let current = self.matching_grant(grant).await?;
                if current.state == FlowGrantState::Completed {
                    core_index::sync_albums_snapshot_if_behind(&self.db, &self.library_root)
                        .await
                        .map_err(|e| self.ingest_failure(&e))?;
                }
                Ok(Some(self.reply_for_grant(peer, &current).await?))
            }
            storage::FlowDuplicateCompleteOutcome::AssetMissing => Ok(None),
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn spawn_verify_completed_task(
        &self,
        peer: NodeId,
        slot_key: TupleSlotKey,
        owner_gen: u64,
        cancel: CancellationToken,
        exited: CancellationToken,
        trigger: VerifyTrigger,
        db_snap: DbGrantSnapshot,
        hash: [u8; 32],
    ) {
        let delivery = self.clone();
        let exit_signal = exited.clone();
        let exit = TaskExit {
            tasks: delivery.tasks.clone(),
            key: slot_key.clone(),
            owner_gen,
            exited,
        };
        let attempted = match &trigger {
            VerifyTrigger::OfferWithProvider { grant, .. } => Some(grant.as_ref().clone()),
            VerifyTrigger::StatusOnly => None,
        };
        // 只有带供数端的 offer 可能转为下载；只读回执核验不延长设备唤醒。
        let awake = attempted.as_ref().map(|_| self.awake.lease());
        self.spawn_guarded(exit, attempted, async move {
            let _awake = awake;

            let root_handle = match delivery.acquire_root_handle() {
                Ok(h) => h,
                Err(error) => {
                    if let VerifyTrigger::OfferWithProvider { grant, .. } = &trigger {
                        delivery
                            .record_owned_failure(peer, owner_gen, grant, &error)
                            .await;
                    } else {
                        delivery.tasks.settle_verify_if_owner(
                            &slot_key,
                            owner_gen,
                            Some(TupleOwnerPhase::VerifyError { db_snap, error }),
                            None,
                        );
                    }
                    return;
                }
            };

            let chunk_hook = delivery.verify_chunk_hook.clone();
            let chunk_cb: Option<&(dyn Fn(usize) + Send + Sync)> = chunk_hook.as_deref();
            let verify_res = verify_durable_copy_background(
                &delivery.db,
                root_handle.pinned_root(),
                &hash,
                &cancel,
                chunk_cb,
            )
            .await;

            // 跨等待复核：失配或已被取消则立刻放弃写入，绝不覆盖新尝试或 VerifySuspended。
            if !delivery
                .tasks
                .is_current_owner_and_live(&slot_key, owner_gen)
            {
                return;
            }

            let copy_opt = match verify_res {
                Ok(BackgroundVerifyOutcome::Verified(copy)) => Some(copy),
                Ok(BackgroundVerifyOutcome::NotDurable) => None,
                Ok(BackgroundVerifyOutcome::Cancelled) => return,
                Err(e) => {
                    let err = delivery.ingest_failure(&e);
                    if let VerifyTrigger::OfferWithProvider { grant, .. } = &trigger {
                        delivery
                            .record_owned_failure(peer, owner_gen, grant, &err)
                            .await;
                    } else {
                        delivery.tasks.settle_verify_if_owner(
                            &slot_key,
                            owner_gen,
                            Some(TupleOwnerPhase::VerifyError {
                                db_snap,
                                error: err,
                            }),
                            None,
                        );
                    }
                    return;
                }
            };

            if let Some(copy) = copy_opt {
                match trigger {
                    VerifyTrigger::OfferWithProvider { grant, request } => {
                        let Some(_commit_guard) = delivery.tasks.enter_commit(&slot_key, owner_gen)
                        else {
                            return;
                        };
                        let source_hint = source_hint_for_grant(&grant);
                        let pair_hint = pair_hint_for_request(&request);
                        match delivery
                            .ingestor
                            .rebind_completed_flow_grant_verified_with_pair(
                                root_handle.pinned_root(),
                                &copy,
                                &grant,
                                &db_snap,
                                &source_hint,
                                pair_hint.as_ref(),
                            )
                            .await
                        {
                            Ok(FlowRebindOutcome::Rebound { pair_changed, .. }) => {
                                if pair_changed {
                                    if let Some(throttle) = &delivery.throttle {
                                        throttle.signal();
                                    }
                                }
                                if let Ok(rebound) = delivery.matching_grant(&grant).await {
                                    if let Ok(receipt) = delivery.persisted_receipt(&rebound).await
                                    {
                                        delivery.emit_flow_delivered(peer, &rebound, &receipt);
                                    }
                                }
                                return;
                            }
                            Ok(FlowRebindOutcome::SnapshotMismatch) => return,
                            Ok(FlowRebindOutcome::AssetMissing) => {
                                // 核验后、提交前文件发生变动：释放提交守卫，转入下方坏件重开。
                                drop(_commit_guard);
                                drop(copy);
                                drop(root_handle);
                                delivery
                                    .handle_background_corrupt_offer(
                                        peer,
                                        slot_key,
                                        owner_gen,
                                        cancel,
                                        exit_signal,
                                        *grant,
                                        *request,
                                        db_snap,
                                        hash,
                                    )
                                    .await;
                                return;
                            }
                            Err(e) => {
                                let err = delivery.ingest_failure(&e);
                                delivery
                                    .record_owned_failure(peer, owner_gen, &grant, &err)
                                    .await;
                                return;
                            }
                        }
                    }
                    VerifyTrigger::StatusOnly => {
                        let _coord = delivery.ingestor.coord_gate().lock(copy.asset_hash).await;
                        if !delivery
                            .tasks
                            .is_current_owner_and_live(&slot_key, owner_gen)
                        {
                            return;
                        }
                        if copy.confirm_at_root(root_handle.pinned_root()) {
                            let ready = VerifyReadyOnce {
                                stat: AsyncMutex::new(None),
                                db_snap: db_snap.clone(),
                                rel_path: copy.rel_path.clone(),
                                identity: copy.identity,
                                expires_at: std::time::Instant::now() + VERIFY_READY_ONCE_TTL,
                            };
                            delivery.tasks.settle_verify_if_owner(
                                &slot_key,
                                owner_gen,
                                None,
                                Some(ready),
                            );
                            return;
                        }
                        // 提交门轻量 stat 复核失配：按坏件处理。
                        delivery.tasks.settle_verify_if_owner(
                            &slot_key,
                            owner_gen,
                            Some(TupleOwnerPhase::CorruptAwaitingOffer { db_snap }),
                            None,
                        );
                        return;
                    }
                }
            }

            // 磁盘已证坏件：按触发类型精确分流。
            drop(root_handle);
            match trigger {
                VerifyTrigger::StatusOnly => {
                    // 无票据 status：绝不拉取、绝不改 SQLite 历史行，驻留 CorruptAwaitingOffer，后续 status 返 cancelled。
                    delivery.tasks.settle_verify_if_owner(
                        &slot_key,
                        owner_gen,
                        Some(TupleOwnerPhase::CorruptAwaitingOffer { db_snap }),
                        None,
                    );
                }
                VerifyTrigger::OfferWithProvider { grant, request } => {
                    delivery
                        .handle_background_corrupt_offer(
                            peer,
                            slot_key,
                            owner_gen,
                            cancel,
                            exit_signal,
                            *grant,
                            *request,
                            db_snap,
                            hash,
                        )
                        .await;
                }
            }
        });
    }

    #[allow(clippy::too_many_arguments)]
    async fn handle_background_corrupt_offer(
        &self,
        peer: NodeId,
        slot_key: TupleSlotKey,
        owner_gen: u64,
        cancel: CancellationToken,
        exit_signal: CancellationToken,
        grant: FlowGrant,
        request: FlowFetchRequest,
        db_snap: DbGrantSnapshot,
        hash: [u8; 32],
    ) {
        if !self.tasks.is_current_owner_and_live(&slot_key, owner_gen) {
            return;
        }
        let reservation = match self.admit_and_reserve(&hash, request.size_bytes).await {
            Ok(r) => r,
            Err(error) => {
                if self.tasks.settle_verify_if_owner(
                    &slot_key,
                    owner_gen,
                    Some(TupleOwnerPhase::CorruptAwaitingOffer { db_snap }),
                    None,
                ) {
                    self.record_owned_failure(peer, owner_gen, &grant, &error)
                        .await;
                }
                return;
            }
        };
        let Some(reopen_guard) = self.tasks.enter_commit(&slot_key, owner_gen) else {
            return;
        };
        let reopened = match self
            .db
            .reopen_corrupt_completed_flow_grant_cas(&grant, &db_snap, (self.now)())
            .await
        {
            Ok(ok) => ok,
            Err(e) => {
                drop(reopen_guard);
                self.record_owned_failure(peer, owner_gen, &grant, &storage_error(e))
                    .await;
                return;
            }
        };
        if !reopened {
            return;
        }
        if !self.tasks.promote_verify_to_active_if_owner(
            &slot_key,
            owner_gen,
            grant.lease_token.clone(),
        ) {
            return;
        }
        let stored = match self.matching_grant(&grant).await {
            Ok(g) => g,
            Err(e) => {
                drop(reopen_guard);
                self.record_owned_failure(peer, owner_gen, &grant, &e).await;
                return;
            }
        };
        drop(reopen_guard);
        match self
            .fetch_or_join(
                reservation,
                peer,
                &slot_key,
                owner_gen,
                &cancel,
                &stored,
                &request,
                hash,
                exit_signal,
            )
            .await
        {
            Ok(FetchTaskOutcome::Fetched(receipt)) => {
                self.emit_flow_delivered(peer, &stored, &receipt);
            }
            Ok(FetchTaskOutcome::Reused) => {}
            Err(DeliveryError::Cancelled) => {
                tracing::debug!(
                    "flow delivery background task for {peer:?} suspended or cancelled"
                );
            }
            Err(error) => {
                tracing::warn!("flow delivery background task for {peer:?} failed: {error}");
                self.record_owned_failure(peer, owner_gen, &stored, &error)
                    .await;
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn spawn_fetch_task_owned(
        &self,
        peer: NodeId,
        slot_key: TupleSlotKey,
        owner_gen: u64,
        cancel: CancellationToken,
        exited: CancellationToken,
        grant: FlowGrant,
        request: FlowFetchRequest,
        reservation: VolumeSpaceReservation,
        verify_existing_first: bool,
    ) {
        let hash = array32(&grant.content_hash).expect("validated by checked_request");
        let delivery = self.clone();
        let awake = self.awake.lease();
        let exit_signal = exited.clone();
        let exit = TaskExit {
            tasks: delivery.tasks.clone(),
            key: slot_key.clone(),
            owner_gen,
            exited,
        };
        let attempted = Some(grant.clone());
        self.spawn_guarded(exit, attempted, async move {
            let _awake = awake;
            let mut reservation = reservation;

            if verify_existing_first {
                let root_handle = match delivery.acquire_root_handle() {
                    Ok(h) => h,
                    Err(error) => {
                        delivery
                            .record_owned_failure(peer, owner_gen, &grant, &error)
                            .await;
                        return;
                    }
                };
                let chunk_hook = delivery.verify_chunk_hook.clone();
                let chunk_cb: Option<&(dyn Fn(usize) + Send + Sync)> = chunk_hook.as_deref();
                match verify_durable_copy_background(
                    &delivery.db,
                    root_handle.pinned_root(),
                    &hash,
                    &cancel,
                    chunk_cb,
                )
                .await
                {
                    Ok(BackgroundVerifyOutcome::Verified(copy)) => {
                        let Some(_commit_guard) = delivery.tasks.enter_commit(&slot_key, owner_gen)
                        else {
                            return;
                        };
                        match delivery
                            .try_complete_without_fetch_verified(
                                None,
                                peer,
                                root_handle.pinned_root(),
                                &copy,
                                &grant,
                                pair_hint_for_request(&request).as_ref(),
                            )
                            .await
                        {
                            Ok(Some(_)) => return,
                            Ok(None) => {}
                            Err(error) => {
                                delivery
                                    .record_owned_failure(peer, owner_gen, &grant, &error)
                                    .await;
                                return;
                            }
                        }
                    }
                    Ok(BackgroundVerifyOutcome::Cancelled) => return,
                    Ok(BackgroundVerifyOutcome::NotDurable) => {}
                    Err(e) => {
                        delivery
                            .record_owned_failure(
                                peer,
                                owner_gen,
                                &grant,
                                &delivery.ingest_failure(&e),
                            )
                            .await;
                        return;
                    }
                }
                drop(root_handle);
                // 磁盘坏件：补做容量准入（失败则取消刚写的 active grant 并推送 storage_full）。
                match delivery.admit_and_reserve(&hash, request.size_bytes).await {
                    Ok(res) => reservation = res,
                    Err(error) => {
                        delivery
                            .record_owned_failure(peer, owner_gen, &grant, &error)
                            .await;
                        return;
                    }
                }
            }

            let outcome = delivery
                .fetch_or_join(
                    reservation,
                    peer,
                    &slot_key,
                    owner_gen,
                    &cancel,
                    &grant,
                    &request,
                    hash,
                    exit_signal,
                )
                .await;
            match outcome {
                Ok(FetchTaskOutcome::Fetched(receipt)) => {
                    delivery.emit_flow_delivered(peer, &grant, &receipt);
                }
                Ok(FetchTaskOutcome::Reused) => {}
                Err(DeliveryError::Cancelled) => {
                    tracing::debug!(
                        "flow delivery background task for {peer:?} suspended or cancelled"
                    );
                }
                Err(error) => {
                    tracing::warn!("flow delivery background task for {peer:?} failed: {error}");
                    delivery
                        .record_owned_failure(peer, owner_gen, &grant, &error)
                        .await;
                }
            }
        });
    }

    /// #1668 / #2480: the background task body — fetch this tuple's content, or
    /// wait for another tuple of the same peer pulling the same hash and reuse
    /// its result ONLY after running real confined BLAKE3 verification + commit gate.
    #[allow(clippy::too_many_arguments)]
    // 预留归拉取过程所有，返回调用方发布终态前必须释放，避免下一次准入重复扣减。
    async fn fetch_or_join(
        &self,
        mut reservation: VolumeSpaceReservation,
        peer: NodeId,
        slot_key: &TupleSlotKey,
        owner_gen: u64,
        cancel: &CancellationToken,
        grant: &FlowGrant,
        request: &FlowFetchRequest,
        hash: [u8; 32],
        exited: CancellationToken,
    ) -> Result<FetchTaskOutcome, DeliveryError> {
        loop {
            if cancel.is_cancelled() || !self.tasks.is_current_owner_and_live(slot_key, owner_gen) {
                return Err(DeliveryError::Cancelled);
            }
            match self.tasks.claim_hash(peer.0, hash, exited.clone()) {
                Ok(generation) => {
                    let _hash = HashFlight {
                        tasks: self.tasks.clone(),
                        peer: peer.0,
                        hash,
                        generation,
                    };
                    return self
                        .run_fetch_body(peer, slot_key, owner_gen, cancel, grant, request)
                        .await
                        .map(FetchTaskOutcome::Fetched);
                }
                Err(other) => {
                    tracing::debug!(
                        "flow delivery for {peer:?} joins an in-flight fetch of the same content"
                    );
                    tokio::select! {
                        _ = other.cancelled() => {}
                        _ = cancel.cancelled() => return Err(DeliveryError::Cancelled),
                    }
                    if cancel.is_cancelled()
                        || !self.tasks.is_current_owner_and_live(slot_key, owner_gen)
                    {
                        return Err(DeliveryError::Cancelled);
                    }
                    let root_handle = self.acquire_root_handle()?;
                    let chunk_hook = self.verify_chunk_hook.clone();
                    let chunk_cb: Option<&(dyn Fn(usize) + Send + Sync)> = chunk_hook.as_deref();
                    match verify_durable_copy_background(
                        &self.db,
                        root_handle.pinned_root(),
                        &hash,
                        cancel,
                        chunk_cb,
                    )
                    .await
                    .map_err(|e| self.ingest_failure(&e))?
                    {
                        BackgroundVerifyOutcome::Verified(copy) => {
                            let Some(_commit_guard) = self.tasks.enter_commit(slot_key, owner_gen)
                            else {
                                return Err(DeliveryError::Cancelled);
                            };
                            if self
                                .try_complete_without_fetch_verified(
                                    Some(&mut reservation),
                                    peer,
                                    root_handle.pinned_root(),
                                    &copy,
                                    grant,
                                    pair_hint_for_request(request).as_ref(),
                                )
                                .await?
                                .is_some()
                            {
                                return Ok(FetchTaskOutcome::Reused);
                            }
                        }
                        BackgroundVerifyOutcome::Cancelled => return Err(DeliveryError::Cancelled),
                        BackgroundVerifyOutcome::NotDurable => {}
                    }
                }
            }
        }
    }

    /// NET-14: best-effort push — `self.events` is `None` in tests/single-
    /// component construction (same contract as `emit_device_changed`), and
    /// even in production a dropped subscription just means the phone falls
    /// back to its next `status()` poll (the recipient-side rule this card
    /// establishes: push accelerates, it is never the only path).
    fn emit_flow_delivered(
        &self,
        peer: NodeId,
        grant: &FlowGrant,
        receipt: &FlowCompletionReceipt,
    ) {
        let Some(events) = &self.events else { return };
        // NET-25: 推送发出的那一刻，这台手机在不在订阅表里。broadcast 无订阅
        // 者时 send 直接丢弃，所以 subscribed=false 就是"这条推送被丢掉了"的
        // 直接证据。带上 seq——DedupGuard 会折叠完全相同的行。
        tracing::info!(
            "flow.delivered push seq={} peer_subscribed={} peer={peer:?}",
            grant.queue_sequence,
            self.subscriptions.as_ref().map_or_else(
                || "unwired".to_string(),
                |r| r.is_subscribed(peer).to_string()
            ),
        );
        crate::events::emit(
            events,
            crate::events::FLOW_DELIVERED,
            serde_json::json!({
                "node_id": peer.to_string(),
                "queue_sequence": grant.queue_sequence,
                "pairing_id": grant.pairing_id,
                "lease_token": grant.lease_token,
                "receipt": receipt,
            }),
        );
    }

    /// Keep ownership until even an unexpected worker panic is reconciled.
    /// A read-only verifier must never turn an existing receipt into a failure.
    fn spawn_guarded(
        &self,
        exit: TaskExit,
        attempted: Option<FlowGrant>,
        worker: impl std::future::Future<Output = ()> + Send + 'static,
    ) {
        let delivery = self.clone();
        let handle = tokio::spawn(worker);
        tokio::spawn(async move {
            if let Err(error) = handle.await {
                tracing::warn!("flow worker stopped unexpectedly: {error}");
                if let Some(grant) = attempted {
                    delivery
                        .record_owned_failure(
                            NodeId(exit.key.peer),
                            exit.owner_gen,
                            &grant,
                            &DeliveryError::Fetch("worker stopped".into()),
                        )
                        .await;
                }
            }
            drop(exit);
        });
    }

    async fn record_owned_failure(
        &self,
        peer: NodeId,
        owner_gen: u64,
        grant: &FlowGrant,
        error: &DeliveryError,
    ) {
        let snap = {
            let key = TupleSlotKey::of_grant(peer, grant);
            let slots = self.tasks.slots.lock().expect("flow task registry lock");
            let Some(slot) = slots
                .get(&key)
                .filter(|slot| slot.owner_gen == owner_gen && !slot.cancel.is_cancelled())
            else {
                return;
            };
            match &slot.phase {
                Some(
                    TupleOwnerPhase::VerifyingCompleted { db_snap }
                    | TupleOwnerPhase::CorruptAwaitingOffer { db_snap },
                ) => Some(db_snap.clone()),
                _ => None,
            }
        };
        self.persist_failure(peer, grant, error, snap.as_ref())
            .await;
    }

    async fn record_failure(&self, peer: NodeId, grant: &FlowGrant, error: &DeliveryError) {
        self.persist_failure(peer, grant, error, None).await;
    }

    async fn persist_failure(
        &self,
        peer: NodeId,
        grant: &FlowGrant,
        error: &DeliveryError,
        rebind: Option<&DbGrantSnapshot>,
    ) {
        let reason = error.wire_code();
        let (class, retry_after_ms) = match reason {
            Reason::StorageFull
            | Reason::LibraryUnavailable
            | Reason::PairingMismatch
            | Reason::NotPaired
            | Reason::BadRequest => ("permanent", None),
            Reason::Cancelled => return,
            _ => ("transient", Some(FLOW_RETRY_AFTER_MS)),
        };
        let key = TupleSlotKey::of_grant(peer, grant);
        let reply = FlowStatusReply {
            state: "cancelled".into(),
            failure_reason: Some(reason.clone()),
            failure_class: Some(class.into()),
            retry_after_ms,
            ..Default::default()
        };
        self.failures.lock().expect("flow failures").insert(
            key.clone(),
            grant.lease_token.clone(),
            reply,
        );
        // Rebinding has no active row until the corrupt-copy CAS reopens it.
        // Record that attempt against the old snapshot without replacing its receipt.
        let result = match rebind {
            Some(snap) => {
                self.db
                    .fail_flow_rebind(grant, snap, reason.as_str(), class, retry_after_ms)
                    .await
            }
            None => {
                self.db
                    .fail_flow_grant(grant, reason.as_str(), class, retry_after_ms)
                    .await
            }
        };
        match result {
            Ok(false) => {
                // A different terminal result won. Do not publish a losing failure.
                self.failures
                    .lock()
                    .expect("flow failures")
                    .remove(&key, &grant.lease_token);
                return;
            }
            Err(e) => tracing::warn!("cannot persist flow failure; retaining memory fallback: {e}"),
            Ok(true) => {}
        }
        self.emit_flow_failed(peer, grant, error);
    }

    async fn failure_reply(
        &self,
        key: &TupleSlotKey,
        lease: &str,
    ) -> Result<Option<FlowStatusReply>, DeliveryError> {
        if let Some(reply) = self.failures.lock().expect("flow failures").get(key, lease) {
            return Ok(Some(reply));
        }
        let Some(failure) = self
            .db
            .flow_failure(&key.peer, &key.pairing_id, key.queue_sequence, lease)
            .await
            .map_err(storage_error)?
        else {
            return Ok(None);
        };
        Ok(Some(FlowStatusReply {
            state: "cancelled".into(),
            failure_reason: Some(
                Reason::registered(&failure.failure_reason)
                    .ok_or(DeliveryError::Inconsistent("unknown flow failure reason"))?,
            ),
            failure_class: Some(failure.failure_class),
            retry_after_ms: failure.retry_after_ms,
            ..Default::default()
        }))
    }

    fn emit_flow_failed(&self, peer: NodeId, grant: &FlowGrant, error: &DeliveryError) {
        let Some(events) = &self.events else { return };
        // DIAG-B2：与 flow.delivered 那行对称——失败推送发出时这台手机在不在订阅表里。
        tracing::info!(
            "flow.failed push seq={} code={} detail={} peer_subscribed={} peer={peer:?}",
            grant.queue_sequence,
            error.wire_code(),
            error.detail_code(),
            self.subscriptions.as_ref().map_or_else(
                || "unwired".to_string(),
                |r| r.is_subscribed(peer).to_string()
            ),
        );
        crate::events::emit(
            events,
            crate::events::FLOW_FAILED,
            // #413 contract §5: public reason only; the fine-grained
            // detail code stays in the log line above.
            serde_json::to_value(proto::FlowFailedPush {
                node_id: peer.to_string(),
                queue_sequence: grant.queue_sequence,
                pairing_id: grant.pairing_id.clone(),
                lease_token: grant.lease_token.clone(),
                reason: error.wire_code(),
            })
            .unwrap_or_default(),
        );
    }

    /// The actual native-fetch → materialize → pre-publish commit gate → confined ingest →
    /// durable-receipt pipeline for one exact tuple.
    async fn run_fetch_body(
        &self,
        peer: NodeId,
        slot_key: &TupleSlotKey,
        owner_gen: u64,
        cancel: &CancellationToken,
        grant: &FlowGrant,
        request: &FlowFetchRequest,
    ) -> Result<FlowCompletionReceipt, DeliveryError> {
        let item_started = std::time::Instant::now();
        let hash = array32(&grant.content_hash).expect("validated by checked_request");
        let provider = self.provider_for(grant)?;
        self.note_provider_endpoint(peer, provider.node_id());

        let path_guard = FlowPathGuard::start(self.paths.clone(), self.events.clone(), peer, grant);

        let fetch_started = std::time::Instant::now();
        let mut conn_path: &'static str = "unknown";
        let fetch_result = tokio::select! {
            res = self.blobs.fetch_from_observing_path_with_stall(
                &provider,
                hash,
                self.fetch_byte_stall,
                |status| {
                    conn_path = status.as_str();
                    path_guard.set_path(status);
                },
            ) => res,
            _ = cancel.cancelled() => return Err(DeliveryError::Cancelled),
        };
        drop(path_guard);
        let fetch_ms = fetch_started.elapsed().as_millis() as u64;
        if let Err(e) = fetch_result {
            self.record_conn(conn_path, fetch_ms, Some("fetch"));
            return Err(DeliveryError::Fetch(e.to_string()));
        }
        self.record_conn(conn_path, fetch_ms, None);

        if cancel.is_cancelled() || !self.tasks.is_current_owner_and_live(slot_key, owner_gen) {
            return Err(DeliveryError::Cancelled);
        }
        self.require_active(grant).await?;
        self.reached(FetchStage::Verified).await;
        if cancel.is_cancelled() || !self.tasks.is_current_owner_and_live(slot_key, owner_gen) {
            return Err(DeliveryError::Cancelled);
        }

        // #413 / #2480: 通过受限库根句柄打开/创建 `.ppf/flow-staging`，绝不重建消失的库根目录。
        let root_handle = self.acquire_root_handle()?;
        let (staged_dir, staged_ancestors) = root_handle
            .pinned_root()
            .open_or_create_confined_dir(".ppf/flow-staging")
            .map_err(|e| {
                let io_kind = match &e {
                    platform::ConfinedOpenError::Io(io) => Some(io.kind()),
                    platform::ConfinedOpenError::PermissionDenied => {
                        Some(ErrorKind::PermissionDenied)
                    }
                    platform::ConfinedOpenError::NotFound => Some(ErrorKind::NotFound),
                    _ => None,
                };
                DeliveryError::MaterializeStaging {
                    failure: self.classify(io_kind),
                    detail: format!("open confined staging: {e}"),
                }
            })?;
        for anc in &staged_ancestors {
            let _ = anc.sync_dir();
        }
        let staged_name = self.staged_file_name(grant, owner_gen);
        let staged_abs = self.staging.join(&staged_name);
        let export_res = {
            let export_fut = self.blobs.export_to(hash, &staged_abs);
            tokio::pin!(export_fut);
            tokio::select! {
                res = &mut export_fut => res,
                _ = cancel.cancelled() => {
                    // 丢弃 export_to 不会终止底层 iroh-blobs 导出任务：先等它结束，
                    // 再在磁盘预约仍有效时彻底清理暂存与 .export 临时文件。
                    let _ = export_fut.await;
                    let _ = std::fs::remove_file(&staged_abs);
                    let _ = std::fs::remove_file(transport::export_temp_path(&staged_abs));
                    return Err(DeliveryError::Cancelled);
                }
            }
        };
        if let Err(e) = export_res {
            let _ = std::fs::remove_file(&staged_abs);
            let _ = std::fs::remove_file(transport::export_temp_path(&staged_abs));
            return Err(DeliveryError::MaterializeExport {
                failure: self.classify(None),
                detail: e.to_string(),
            });
        }
        // 写方（export_to）已彻底退出：相对受限目录句柄以 O_NOFOLLOW 打开普通文件并绑定其物理身份。
        let (staged_file, staged_stat) =
            staged_dir.open_regular_file(&staged_name).map_err(|e| {
                DeliveryError::MaterializeExport {
                    failure: self.classify(None),
                    detail: format!("open staged file confined: {e}"),
                }
            })?;
        let staged_identity = staged_stat.identity;
        let item_bytes = staged_stat.len;

        // 测试门闩（生产 None）：用于在首次不可逆发布前确定性注入 cancel_by_tuple 争抢。
        if let Some(hook) = &self.pre_commit_hook {
            hook().await;
        }

        // #2480：第一处不可逆文件发布前的最终内存-数据库裁决门（慢速 I/O 不留在叶子锁内）。
        let Some(_commit_guard) = self.tasks.enter_commit(slot_key, owner_gen) else {
            drop(staged_file);
            let _ = staged_dir.unlink_if_same_identity(&staged_name, staged_identity);
            return Err(DeliveryError::Cancelled);
        };
        if let Err(err) = self.require_authorized(grant).await {
            drop(staged_file);
            let _ = staged_dir.unlink_if_same_identity(&staged_name, staged_identity);
            return Err(err);
        }

        let pair_hint = pair_hint_for_request(request);
        let publish_hooks = self.effective_publish_hooks();
        match self
            .ingestor
            .ingest_flow_expected_with_pair(
                root_handle.pinned_root(),
                &staged_dir,
                &staged_name,
                staged_file,
                staged_identity,
                hash,
                &IncomingFile {
                    src_path: staged_abs,
                    file_name: grant.file_name.clone(),
                    media_type: grant.media_type.clone(),
                    src_device: grant.node_id.clone(),
                    capture_at_ms_hint: Some(grant.capture_at_ms),
                },
                &source_hint_for_grant(grant),
                pair_hint.as_ref(),
                publish_hooks.as_ref(),
            )
            .await
        {
            Ok(outcome) => {
                if let (IngestOutcome::New(rel) | IngestOutcome::Moved(rel), Some(thumbs)) =
                    (&outcome, &self.thumbs)
                {
                    thumbs.ingested(rel);
                }
                if let Some(throttle) = &self.throttle {
                    throttle.signal();
                }
            }
            Err(e) => {
                let _ = staged_dir.unlink_if_same_identity(&staged_name, staged_identity);
                return Err(self.ingest_failure(&e));
            }
        }
        // 不可逆发布与资产索引提交已结案：释放提交守卫，使后续重发可在回执窗口内直接核盘复用。
        drop(_commit_guard);
        self.reached(FetchStage::Ingested).await;

        let Some(_receipt_guard) = self.tasks.enter_commit(slot_key, owner_gen) else {
            return Err(DeliveryError::Cancelled);
        };
        let receipt_id = receipt_id()?;
        if !self
            .db
            .complete_flow_grant(grant, &receipt_id)
            .await
            .map_err(storage_error)?
        {
            let current = self.matching_grant(grant).await?;
            if current.state == FlowGrantState::Completed {
                return self.persisted_receipt(&current).await;
            }
            return Err(DeliveryError::Cancelled);
        }
        self.record_flow_item(item_bytes, item_started.elapsed().as_secs(), false);
        Ok(receipt_from(grant, receipt_id))
    }

    /// #851 `flow.supersede`: replace this phone's location-redacted copy with the original, in
    /// place. Only the metadata byte ranges of the original travel (verified against its hash by
    /// iroh-blobs); the spliced file must hash to `new_hash` and differ from the old copy only where
    /// the old copy has zeros. Every refusal leaves the library untouched.
    ///
    /// The network fetch is bounded by the byte-stall watchdog; the local splice and swap are never
    /// cut short (a half-applied swap is what `finish_pending_swaps` exists for, not a timeout).
    /// Serialized with this phone's fetches through the same per-phone lock.
    pub async fn supersede(
        &self,
        peer: NodeId,
        request: &FlowSupersedeRequest,
    ) -> Result<FlowSupersedeReply, DeliveryError> {
        let refused = |reason: SupersedeRefusal| FlowSupersedeReply {
            outcome: "refused".into(),
            reason: Some(reason),
        };
        let (Some(old), Some(new)) = (parse_hash(&request.old_hash), parse_hash(&request.new_hash))
        else {
            return Ok(refused(SupersedeRefusal::BadRequest));
        };
        // #1117：只认这台设备当前配对记录的 id（内存副本）。
        let current = self.db.active_pairing(&peer.0).map(|p| p.id);
        if request.pairing_id.is_empty() || current.as_deref() != Some(request.pairing_id.as_str())
        {
            return Ok(refused(SupersedeRefusal::PairingMismatch));
        }
        let Ok((provider, ticket_hash)) = Blobs::parse_blob_ticket(&request.provider) else {
            return Ok(refused(SupersedeRefusal::BadRequest));
        };
        // 提供方是手机的 blobs 端点（独立于控制面身份，与 flow.offer 一样不比对）；取到的每个字节都按
        // new_hash 校验，票据指向别的内容就拒绝。
        if ticket_hash != new {
            return Ok(refused(SupersedeRefusal::BadRequest));
        }
        let fetch_lock = self.fetch_lock(peer);
        let _guard = fetch_lock.lock().await;

        let plan = match self
            .ingestor
            .plan_supersede(&old, &new, &peer.0)
            .await
            .map_err(|e| self.ingest_failure(&e))?
        {
            SupersedeCheck::AlreadyDone => {
                return Ok(FlowSupersedeReply {
                    outcome: "replaced".into(),
                    reason: None,
                })
            }
            SupersedeCheck::Refused(reason) => {
                tracing::info!(
                    "#851 supersede {} → {} refused: {reason}",
                    &request.old_hash[..8],
                    &request.new_hash[..8]
                );
                return Ok(refused(supersede_refusal(reason)));
            }
            SupersedeCheck::Ready(plan) => plan,
        };
        let (size, pieces) = match self
            .blobs
            .fetch_byte_ranges(&provider, new, &plan.ranges, self.fetch_byte_stall)
            .await
        {
            Ok(got) => got,
            Err(e) => {
                tracing::warn!(
                    "#851 supersede {}: ranged fetch failed: {e}",
                    &request.new_hash[..8]
                );
                return Ok(refused(SupersedeRefusal::FetchFailed));
            }
        };
        let fetched: u64 = pieces.iter().map(|(_, b)| b.len() as u64).sum();
        let applied = self
            .ingestor
            .apply_supersede(&plan, &new, size, &pieces, (self.now)())
            .await
            .map_err(|e| self.ingest_failure(&e))?;
        match applied {
            SupersedeApplied::Refused(reason) => {
                tracing::info!(
                    "#851 supersede {} → {} refused after fetch: {reason}",
                    &request.old_hash[..8],
                    &request.new_hash[..8]
                );
                Ok(refused(supersede_refusal(reason)))
            }
            SupersedeApplied::Replaced { rel_path } => {
                // 旧指纹的缩略图没人再引用：删掉（含存量 1024 与新 1440 档，不留孤儿）；新指纹的照常预生成。
                let stale = media_codec::thumb_paths(&self.thumbs_root, &old);
                for p in stale.all() {
                    let _ = std::fs::remove_file(p);
                }
                if let Some(thumbs) = &self.thumbs {
                    thumbs.ingested(&rel_path);
                }
                if let Some(throttle) = &self.throttle {
                    throttle.signal();
                }
                let _ = self
                    .db
                    .append_audit(&storage::AuditEntry::local(
                        (self.now)(),
                        Some(peer.0.to_vec()),
                        "asset.superseded",
                        Some(new.to_vec()),
                        Some(
                            serde_json::json!({
                                "old_hash": request.old_hash,
                                "rel_path": rel_path,
                                "fetched_bytes": fetched,
                                "size": size,
                            })
                            .to_string(),
                        ),
                    ))
                    .await;
                tracing::info!("#851 supersede {} → {} replaced at {rel_path} ({fetched} of {size} bytes fetched)", &request.old_hash[..8], &request.new_hash[..8]);
                Ok(FlowSupersedeReply {
                    outcome: "replaced".into(),
                    reason: None,
                })
            }
        }
    }

    /// NET-06: cancel by tuple identity alone — same lookup path as
    /// `status`/`suspend` (`tuple_grant`, which needs only queue_sequence +
    /// pairing_id + lease_token). Reuses the daemon's own stored
    /// content_hash/provider instead of requiring the caller to supply
    /// them, so a phone that already discarded a failed item's one-shot
    /// provider ticket can still cancel the daemon's matching grant.
    /// Mark the grant Cancelled, interrupt any in-progress task, clear the
    /// active path entry.
    /// #1260: let go of the library's volume before it is ejected: stop every running fetch
    /// (grants stay active, so phones resume later) and wait until the flow blob store has
    /// closed the partial files it kept open. Bounded by the caller.
    pub async fn release_library(&self) {
        let interrupted = self.tasks.interrupt_all();
        let n = interrupted.count();
        let deadline = tokio::time::Instant::now() + CANCEL_AWAIT_TIMEOUT;
        if !interrupted.exited_by(deadline).await {
            tracing::warn!("flow workers still draining on library release");
            return;
        }
        if tokio::time::timeout_at(deadline, self.blobs.wait_idle())
            .await
            .is_err()
        {
            tracing::warn!("flow blob store still draining after cancellation");
            return;
        }
        tracing::info!("#1260: 照片库所在的卷要推出——已停下 {n} 个在途传输并关闭库盘上的文件");
    }

    pub async fn cancel_by_tuple(
        &self,
        peer: NodeId,
        tuple: &FlowTupleRef,
    ) -> Result<(), DeliveryError> {
        self.cancel_by_tuple_inner(peer, tuple).await
    }

    async fn cancel_by_tuple_inner(
        &self,
        peer: NodeId,
        tuple: &FlowTupleRef,
    ) -> Result<(), DeliveryError> {
        let Some(grant) = self.tuple_grant(peer, tuple).await? else {
            return Err(DeliveryError::GrantNotFound);
        };
        let slot_key = TupleSlotKey::of_grant(peer, &grant);
        // 先过单槽取消门（若对方已进入 committing 则先锁外等待结案；否则阻断 enter_commit 确保 0 落盘）。
        let deadline = tokio::time::Instant::now() + CANCEL_AWAIT_TIMEOUT;
        let exited = self
            .tasks
            .cancel_for_tuple(&slot_key, &grant.lease_token)
            .await?;
        let _ = self
            .db
            .cancel_flow_grant(&grant)
            .await
            .map_err(storage_error)?;
        if let Some(ex) = exited {
            Interrupted(vec![ex]).exited_by(deadline).await;
        }
        if self
            .paths
            .clear_if_current(peer, grant.queue_sequence, &grant.lease_token)
        {
            emit_device_changed(self.events.as_ref());
        }
        Ok(())
    }

    /// NET-06 / #2480: read-only status query.
    ///
    /// - Only offers can start a transfer. An obsolete lease is cancelled,
    ///   unless we have a more specific failure for that exact attempt.
    /// - #2480: a completed receipt still needs fresh proof. The per-slot
    ///   verifier owns all hash and coordination waits, never the RPC.
    pub async fn status(
        &self,
        peer: NodeId,
        tuple: &FlowTupleRef,
    ) -> Result<FlowStatusReply, DeliveryError> {
        let slot_key = TupleSlotKey::of_tuple(peer, tuple);
        // Capture both sides of the snapshot read: a rebind may commit and
        // leave the registry between reading the old row and checking its lease.
        let pending_rebind = self.tasks.is_verifying(&slot_key, &tuple.lease_token);
        let Some(grant) = self
            .db
            .flow_grant_by_sequence(&peer.0, &tuple.pairing_id, tuple.queue_sequence as i64)
            .await
            .map_err(storage_error)?
        else {
            return Ok(FlowStatusReply {
                state: "not_found".into(),
                ..Default::default()
            });
        };
        if grant.lease_token != tuple.lease_token {
            if let Some(reply) = self.failure_reply(&slot_key, &tuple.lease_token).await? {
                return Ok(reply);
            }
            // A rebind verifies against the old receipt before atomically changing its token.
            let verifying =
                pending_rebind || self.tasks.is_verifying(&slot_key, &tuple.lease_token);
            return Ok(FlowStatusReply {
                state: if verifying { "active" } else { "cancelled" }.into(),
                task_running: verifying,
                ..Default::default()
            });
        }
        match grant.state {
            FlowGrantState::Cancelled | FlowGrantState::Active | FlowGrantState::Failed => {
                self.reply_for_grant(peer, &grant).await
            }
            FlowGrantState::Completed => {
                let db_snap = DbGrantSnapshot::from(&grant);
                // One fast-path wait at most. Late verification stays attached to
                // the slot for the next poll; never cancel it on a query timeout.
                let deadline = tokio::time::Instant::now() + STATUS_VERIFY_WAIT;
                let mut started = false;
                loop {
                    match self.tasks.observe_completed_slot(&slot_key, &db_snap) {
                        CompletedSlotObservation::VerifyError(error) => return Err(error),
                        CompletedSlotObservation::VerifySuspended => {
                            return Ok(FlowStatusReply {
                                state: "active".into(),
                                ..Default::default()
                            })
                        }
                        CompletedSlotObservation::CorruptAwaitingOffer => {
                            return Ok(FlowStatusReply {
                                state: "cancelled".into(),
                                ..Default::default()
                            })
                        }
                        CompletedSlotObservation::VerifyingRunning => break,
                        CompletedSlotObservation::ReadyOnce(ready) => {
                            let delivery = self.clone();
                            let path = ready.rel_path.clone();
                            let identity = ready.identity;
                            match self
                                .tasks
                                .consume_stat(&slot_key, &ready, deadline, move || {
                                    let root_handle = delivery.acquire_root_handle()?;
                                    Ok(root_handle
                                        .pinned_root()
                                        .stat_confined_regular_file(&path)
                                        .is_ok_and(|st| identity.matches_stat(&st)))
                                })
                                .await?
                            {
                                None => break,
                                Some(true) => return self.reply_for_grant(peer, &grant).await,
                                Some(false) => {}
                            }
                        }
                        CompletedSlotObservation::None => {}
                    }
                    if started {
                        break;
                    }
                    let hash = array32(&grant.content_hash).ok_or(DeliveryError::Inconsistent(
                        "completed grant content_hash is not 32 bytes",
                    ))?;
                    let Some((owner_gen, cancel, exited)) =
                        self.tasks.try_install_status_verify_if_idle(
                            &slot_key,
                            tuple.lease_token.clone(),
                            db_snap.clone(),
                        )
                    else {
                        break;
                    };
                    let permit = self.inline_verify_sem.clone().try_acquire_owned().ok();
                    self.spawn_verify_completed_task(
                        peer,
                        slot_key.clone(),
                        owner_gen,
                        cancel,
                        exited.clone(),
                        VerifyTrigger::StatusOnly,
                        db_snap.clone(),
                        hash,
                    );
                    if permit.is_none()
                        || tokio::time::timeout_at(deadline, exited.cancelled())
                            .await
                            .is_err()
                    {
                        break;
                    }
                    started = true;
                }
                Ok(FlowStatusReply {
                    state: "active".into(),
                    task_running: self.tasks.is_running(peer, &grant),
                    ..Default::default()
                })
            }
        }
    }

    async fn reply_for_grant(
        &self,
        peer: NodeId,
        grant: &FlowGrant,
    ) -> Result<FlowStatusReply, DeliveryError> {
        match grant.state {
            FlowGrantState::Failed => self
                .failure_reply(&TupleSlotKey::of_grant(peer, grant), &grant.lease_token)
                .await?
                .ok_or(DeliveryError::Inconsistent("failed grant missing failure")),
            FlowGrantState::Active => {
                if let Some(reply) = self
                    .failures
                    .lock()
                    .expect("flow failures")
                    .get(&TupleSlotKey::of_grant(peer, grant), &grant.lease_token)
                {
                    return Ok(reply);
                }
                Ok(FlowStatusReply {
                    state: "active".into(),
                    receipt: None,
                    task_running: self.tasks.is_running(peer, grant),
                    ..Default::default()
                })
            }
            FlowGrantState::Cancelled => Ok(FlowStatusReply {
                state: "cancelled".into(),
                receipt: None,
                task_running: false,
                ..Default::default()
            }),
            FlowGrantState::Completed => {
                let receipt = self.persisted_receipt(grant).await?;
                Ok(FlowStatusReply {
                    state: "completed".into(),
                    receipt: Some(receipt),
                    task_running: false,
                    ..Default::default()
                })
            }
        }
    }

    /// NET-06 / #2480: pause semantics.
    ///
    /// 中断匹配 `lease_token` 的在途拉取或后台验盘；等待其退出后重新核对 `owner_gen` 与
    /// `reserved_gen` 仍未变化才落位 `VerifySuspended`（`0018` 同 `lease` 被新尝试 B 接管时
    /// 保守退出，绝不误停 B）。
    pub async fn suspend(&self, peer: NodeId, tuple: &FlowTupleRef) -> Result<(), DeliveryError> {
        let Some(grant) = self.tuple_grant(peer, tuple).await? else {
            return Err(DeliveryError::GrantNotFound);
        };
        if grant.state == FlowGrantState::Cancelled {
            return Ok(());
        }
        let slot_key = TupleSlotKey::of_tuple(peer, tuple);
        self.tasks
            .suspend_matching_lease(&slot_key, &grant.lease_token)
            .await
    }

    /// Read only the registry; unlike status this does not verify completed files.
    pub async fn task_running(
        &self,
        peer: NodeId,
        tuple: &FlowTupleRef,
    ) -> Result<bool, DeliveryError> {
        Ok(self
            .tuple_grant(peer, tuple)
            .await?
            .is_some_and(|grant| self.tasks.is_running(peer, &grant)))
    }

    /// Looks up the exact grant a [`FlowTupleRef`] names, or `None` if
    /// no grant exists for this (peer, pairing_id, queue_sequence) or if
    /// the stored lease_token no longer matches (a newer offer has already
    /// superseded this exact lease — from the caller's perspective, this
    /// tuple identity is gone).
    async fn tuple_grant(
        &self,
        peer: NodeId,
        tuple: &FlowTupleRef,
    ) -> Result<Option<FlowGrant>, DeliveryError> {
        let Some(stored) = self
            .db
            .flow_grant(&peer.0, &tuple.pairing_id, tuple.queue_sequence as i64)
            .await
            .map_err(storage_error)?
        else {
            return Ok(None);
        };
        if stored.lease_token != tuple.lease_token {
            return Ok(None);
        }
        Ok(Some(stored))
    }

    async fn checked_request(
        &self,
        peer: NodeId,
        request: &FlowFetchRequest,
    ) -> Result<FlowGrant, DeliveryError> {
        if request.queue_sequence > i64::MAX as u64
            || request.pairing_id.is_empty()
            || request.lease_token.is_empty()
            || request.file_name.is_empty()
            || request.media_type.is_empty()
            || request.provider.is_empty()
        {
            return Err(DeliveryError::InvalidRequest(
                "missing required item field".into(),
            ));
        }
        let hash = parse_hash(&request.content_hash).ok_or_else(|| {
            DeliveryError::InvalidRequest("content_hash must be 64 hex characters".into())
        })?;
        let current = self.db.active_pairing(&peer.0).map(|p| p.id);
        if current.as_deref() != Some(request.pairing_id.as_str()) {
            return Err(DeliveryError::PairingMismatch);
        }
        let hint = normalized_source_hint(
            request.source.as_str(),
            request.source_kind.as_deref(),
            request.source_album.as_deref(),
        );
        Ok(FlowGrant {
            node_id: peer.0.to_vec(),
            queue_sequence: request.queue_sequence as i64,
            pairing_id: request.pairing_id.clone(),
            lease_token: request.lease_token.clone(),
            content_hash: hash.to_vec(),
            file_name: request.file_name.clone(),
            media_type: request.media_type.clone(),
            provider: request.provider.clone(),
            state: FlowGrantState::Active,
            receipt_id: None,
            // #1272: recorded as the phone reported it; an old phone reports nothing → auto.
            source: request.source.as_str().into(),
            source_kind: hint.source_kind,
            source_album: hint.source_album,
            capture_at_ms: request.capture_at_ms,
            // #2264: persist optional companion pair metadata so daemon restart respawn restores pairing.
            pair_group_id: request.pair_group_id.clone(),
            pair_role: request.pair_role.clone(),
            pair_kind: request.pair_kind.clone(),
            pair_primary_hash: request.pair_primary_hash.clone(),
        })
    }

    async fn matching_grant(&self, grant: &FlowGrant) -> Result<FlowGrant, DeliveryError> {
        let Some(stored) = self
            .db
            .flow_grant(&grant.node_id, &grant.pairing_id, grant.queue_sequence)
            .await
            .map_err(storage_error)?
        else {
            return Err(DeliveryError::GrantNotFound);
        };
        // #1076: identity is the tuple. `provider` only says where the bytes
        // come from — a re-offer may replace it while a fetch runs — so it is
        // never compared. The content itself is pinned by `content_hash`.
        if stored.pairing_id != grant.pairing_id
            || stored.lease_token != grant.lease_token
            || stored.content_hash != grant.content_hash
        {
            return Err(DeliveryError::GrantConflict);
        }
        Ok(stored)
    }

    /// The authenticated control peer owns the Flow grant, while Android's
    /// native iroh-blobs provider owns its own endpoint and ticket. A re-offer
    /// may replace the ticket (#1076); whichever one a fetch uses, its hash is
    /// rechecked against the grant's content hash here and iroh-blobs verifies
    /// every byte against that hash, so the provider never decides what
    /// content lands and does not weaken the tuple gate.
    ///
    /// #1270: the address is only parsed. The fetch for this grant dials it
    /// itself; it never enters the transport's shared address book, so a
    /// device's report cannot change how this desktop reaches anyone else.
    fn provider_for(&self, grant: &FlowGrant) -> Result<PeerAddr, DeliveryError> {
        let (provider, ticket_hash) = match Blobs::parse_blob_ticket(&grant.provider) {
            Ok((provider, ticket_hash)) => (provider, Some(ticket_hash)),
            // Keep the existing Desktop-only fixture/address form valid while
            // Android's provider supplies the stronger self-contained ticket.
            Err(_) => (
                grant
                    .provider
                    .parse::<PeerAddr>()
                    .map_err(|e| DeliveryError::InvalidRequest(format!("provider: {e}")))?,
                None,
            ),
        };
        if ticket_hash.is_some_and(|hash| hash.as_slice() != grant.content_hash.as_slice()) {
            return Err(DeliveryError::InvalidRequest(
                "provider ticket names different content".into(),
            ));
        }
        Ok(provider)
    }

    /// #563: [`Self::require_active`] plus "the device still holds this
    /// grant's pairing record". #1117: a deleted pairing record already took
    /// its grants with it (cascade), so `require_active` fails first; the
    /// check below covers a record replaced in between.
    async fn require_authorized(&self, grant: &FlowGrant) -> Result<(), DeliveryError> {
        self.require_active(grant).await?;
        let current = self.db.active_pairing(&grant.node_id).map(|p| p.id);
        if current.as_deref() == Some(grant.pairing_id.as_str()) {
            return Ok(());
        }
        let _ = self
            .db
            .cancel_flow_grant(grant)
            .await
            .map_err(storage_error)?;
        tracing::info!(
            "#563: device no longer authorized, dropping flow item before ingest seq={}",
            grant.queue_sequence
        );
        Err(DeliveryError::Cancelled)
    }

    /// #1117 / #563：`peer` 的配对记录已被删除（`crate::unpair` 唯一入口调用）。
    /// 它的交付记录已随配对记录级联删除；这里收掉内存态：中断它的全部在途拉取
    /// 并等其退出（在途的那张不会进照片库），清掉它的传输路径登记与拉取锁。
    /// 返回中断了几个任务。
    /// #1126: remember that [peer]'s fetch dials [provider].
    fn note_provider_endpoint(&self, peer: NodeId, provider: NodeId) {
        let mut map = self
            .provider_endpoints
            .lock()
            .expect("flow provider endpoints lock");
        let seen = map.entry(peer.0).or_default();
        seen.retain(|p| *p != provider);
        seen.push(provider);
        if seen.len() > PROVIDER_ENDPOINTS_PER_PEER {
            seen.remove(0);
        }
    }

    /// #1126: the provider endpoints [peer]'s fetches dialled, forgotten as they are handed out
    /// (the unpair path closes their connections).
    pub fn take_provider_endpoints(&self, peer: NodeId) -> Vec<NodeId> {
        self.provider_endpoints
            .lock()
            .expect("flow provider endpoints lock")
            .remove(&peer.0)
            .unwrap_or_default()
    }

    pub async fn release_peer(&self, peer: NodeId) -> usize {
        let tasks = self.tasks.interrupt_peer(peer);
        let interrupted = tasks.count();
        if !tasks.exited().await {
            tracing::warn!("flow workers still draining after unpair");
        }
        self.failures
            .lock()
            .expect("flow failures")
            .0
            .retain(|(key, _, _)| key.peer != peer.0);
        if self.paths.clear_peer(peer) {
            emit_device_changed(self.events.as_ref());
        }
        self.fetch_locks
            .lock()
            .expect("flow fetch lock registry")
            .remove(&peer.0);
        tracing::info!(
            "#1117: pairing removed, interrupted {interrupted} fetch task(s) peer={peer:?}"
        );
        interrupted
    }

    async fn require_active(&self, grant: &FlowGrant) -> Result<(), DeliveryError> {
        match self.matching_grant(grant).await?.state {
            FlowGrantState::Active => Ok(()),
            FlowGrantState::Cancelled | FlowGrantState::Failed => Err(DeliveryError::Cancelled),
            FlowGrantState::Completed => Err(DeliveryError::GrantNotFound),
        }
    }

    async fn persisted_receipt(
        &self,
        grant: &FlowGrant,
    ) -> Result<FlowCompletionReceipt, DeliveryError> {
        let Some(receipt) = self
            .db
            .flow_receipt(&grant.node_id, &grant.pairing_id, grant.queue_sequence)
            .await
            .map_err(storage_error)?
        else {
            return Err(DeliveryError::Inconsistent(
                "completed grant has no receipt",
            ));
        };
        if receipt.pairing_id != grant.pairing_id
            || receipt.lease_token != grant.lease_token
            || receipt.content_hash != grant.content_hash
        {
            return Err(DeliveryError::Inconsistent(
                "receipt does not match its grant",
            ));
        }
        Ok(receipt_from(grant, receipt.receipt_id))
    }

    /// 按尝试代次隔离的暂存文件名，尾段保持 `-<64 hex>` 以与 `ResidueSweeper` 的
    /// `flow_staged_file_hash_hex` 契约完全兼容。
    fn staged_file_name(&self, grant: &FlowGrant, owner_gen: u64) -> String {
        format!(
            "{}-{}-g{owner_gen}-{}",
            hex::encode(&grant.node_id),
            grant.queue_sequence,
            hex::encode(&grant.content_hash)
        )
    }

    fn fetch_lock(&self, peer: NodeId) -> PeerFetchLock {
        self.fetch_locks
            .lock()
            .expect("flow fetch lock registry")
            .entry(peer.0)
            .or_insert_with(|| Arc::new(AsyncMutex::new(())))
            .clone()
    }

    /// TEL-02 / #949: `conn` — one local stats line per background fetch
    /// attempt, terminal state only (success or the `fetch` failure stage).
    /// `path` is never a raw error string, only `ConnectionStatus::as_str()`'s
    /// fixed vocabulary.
    fn record_conn(&self, path: &'static str, ms: u64, fail_stage: Option<&'static str>) {
        stats::record(stats::Event::Conn {
            path,
            ms,
            fail_stage,
        });
    }

    /// TEL-02 / #949: `flow_item` — one local stats line per successful
    /// background fetch, after the receipt is durable. Never called on a
    /// failed or cancelled request.
    fn record_flow_item(&self, bytes: u64, dur_s: u64, resumed: bool) {
        stats::record(stats::Event::FlowItem {
            bytes,
            dur_s,
            resumed,
        });
    }
}

fn receipt_from(grant: &FlowGrant, receipt_id: String) -> FlowCompletionReceipt {
    FlowCompletionReceipt {
        queue_sequence: grant.queue_sequence as u64,
        receipt_id,
        pairing_id: grant.pairing_id.clone(),
        lease_token: grant.lease_token.clone(),
        content_hash: hex::encode(&grant.content_hash),
    }
}

/// #1070: core-index names a supersede refusal with a `&'static str`; the
/// wire carries the registered [`SupersedeRefusal`]. Every string core-index
/// returns is registered (pinned by `every_core_index_refusal_is_registered`);
/// an unregistered one is a bug, logged and answered as `bad_request` —
/// either way nothing changed on disk.
fn supersede_refusal(reason: &str) -> SupersedeRefusal {
    SupersedeRefusal::from_wire(reason).unwrap_or_else(|| {
        tracing::error!("#1070: unregistered supersede refusal {reason:?}");
        SupersedeRefusal::BadRequest
    })
}

fn parse_hash(value: &str) -> Option<[u8; 32]> {
    if value.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    for (index, chunk) in value.as_bytes().as_chunks::<2>().0.iter().enumerate() {
        let hi = (chunk[0] as char).to_digit(16)?;
        let lo = (chunk[1] as char).to_digit(16)?;
        out[index] = ((hi << 4) | lo) as u8;
    }
    Some(out)
}

fn array32(value: &[u8]) -> Option<[u8; 32]> {
    value.try_into().ok()
}

fn receipt_id() -> Result<String, DeliveryError> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes)
        .map_err(|e| DeliveryError::Storage(format!("receipt randomness: {e}")))?;
    Ok(hex::encode(bytes))
}

/// #413 §7 / #763 `library_writable` for `peer`: every folder this phone's
/// next photo depends on accepts a file.
///
/// 1. The library itself ([`library_probe`]: `.ppf/` or the root).
/// 2. The phone's device folder `originals/<device>` — the parent of every
///    month folder a new photo may need to create ([`dir_accepts`]).
/// 3. Every landing folder of this phone where a real ingest failed
///    (`failures`); one that accepts a file again is forgotten.
///
/// A month folder that refuses writes while its parent does not is only
/// learned from the first failed photo — which month the next photo needs is
/// not known here.
///
/// Probe files under `originals/` are dot-files, created and removed at once:
/// the watcher and the reconcile scan skip hidden paths
/// (`watcher.rs` `affected_dirs` / `walk_media`, `rebuild.rs`), so a probe
/// on every hello (as often as every 30 s while the phone app is open) costs
/// no sync work. Nothing else is ever created: a missing folder is probed at
/// its nearest existing ancestor, never made.
///
/// 盘满时探针建不了文件——bool 视图如实报 false（此时确实建不了）；
/// 「这是盘满还是文件夹坏了」的三态裁决在 [`library_probe`]。
fn landing_writable(
    root: &Path,
    peer: &NodeId,
    failures: &Mutex<std::collections::HashSet<PathBuf>>,
) -> bool {
    if library_probe(root) != LibraryProbe::Writable {
        return false;
    }
    let device = root.join("originals").join(device_dir(&peer.0));
    if dir_accepts(root, &device) != LibraryProbe::Writable {
        return false;
    }
    let mut failures = failures.lock().unwrap_or_else(|e| e.into_inner());
    let mine: Vec<PathBuf> = failures
        .iter()
        .filter(|dir| dir.starts_with(&device))
        .cloned()
        .collect();
    let mut writable = true;
    for dir in mine {
        if dir_accepts(root, &dir) == LibraryProbe::Writable {
            tracing::info!(dir = %dir.display(), "flow: landing folder accepts files again");
            failures.remove(&dir);
        } else {
            writable = false;
        }
    }
    writable
}

/// #763: the landing folder (`originals/<device>/<yyyy>/<mm>`, the layout
/// `Ingestor::place` writes) a failed ingest path belongs to. `None` for a
/// path outside `originals/` or shallower than a month folder.
fn landing_dir_of(root: &Path, path: &Path) -> Option<PathBuf> {
    let originals = root.join("originals");
    let rel = path.strip_prefix(&originals).ok()?;
    let parts: Vec<_> = rel.components().take(3).collect();
    if parts.len() < 3 {
        return None;
    }
    Some(parts.iter().fold(originals, |dir, part| dir.join(part)))
}

/// #763: could a file be created in `dir` (inside `root`) the way
/// `Ingestor::place` does — `create_dir_all` then create a file? Probed
/// without creating any folder: walk up to the nearest existing ancestor; it
/// must be a folder that accepts a file. A plain file in the way is
/// [`LibraryProbe::Unavailable`].
fn dir_accepts(root: &Path, dir: &Path) -> LibraryProbe {
    let mut nearest = dir;
    while !nearest.exists() {
        match nearest.parent() {
            Some(parent) if parent.starts_with(root) => nearest = parent,
            _ => return LibraryProbe::Unavailable,
        }
    }
    if !nearest.is_dir() {
        return LibraryProbe::Unavailable;
    }
    write_probe(nearest)
}

/// #555：库目录写入探针的三态裁决。「文件夹打不开」与「盘满了」不是一回事——
/// 磁盘满时探针以 ENOSPC / 配额失败，此前一律归 false（不可用），手机据此报
/// 「存储电脑照片库文件夹无法打开」（错误归因；2026-09-30 真机实录：Mac 剩
/// 约 200MB，261KB 截图被报成文件夹打不开）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LibraryProbe {
    /// 文件夹存在且能建文件。
    Writable,
    /// 文件夹在，但探针因空间耗尽失败——归为空间不足，不是不可用。
    Full,
    /// 文件夹不存在或不可写。
    Unavailable,
}

fn library_probe(root: &Path) -> LibraryProbe {
    if !root.is_dir() {
        return LibraryProbe::Unavailable;
    }
    let internal = root.join(".ppf");
    let dir = if internal.is_dir() {
        internal
    } else {
        root.to_path_buf()
    };
    write_probe(&dir)
}

/// Create and remove one hidden probe file in `dir`.
fn write_probe(dir: &Path) -> LibraryProbe {
    static PROBE_SEQ: AtomicU64 = AtomicU64::new(0);
    let probe = dir.join(format!(
        ".write-probe-{}-{}",
        std::process::id(),
        PROBE_SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    match std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&probe)
    {
        Ok(file) => {
            drop(file);
            let _ = std::fs::remove_file(&probe);
            LibraryProbe::Writable
        }
        Err(e) => probe_failure_verdict(e.kind()),
    }
}

/// #555：探针失败的归类（纯函数）：ENOSPC / 配额 = 盘满，其余 = 不可用。
/// 反证：去掉 StorageFull|QuotaExceeded 那一支，#555 的两条断言变红。
pub fn probe_failure_verdict(kind: ErrorKind) -> LibraryProbe {
    match kind {
        ErrorKind::StorageFull | ErrorKind::QuotaExceeded => LibraryProbe::Full,
        _ => LibraryProbe::Unavailable,
    }
}

/// Same volume query as `status.disk_free_bytes` (T-090 / DAE-05):
/// `statvfs` `f_bavail` semantics, `None` where the platform cannot answer.
fn platform_free_bytes(path: &Path) -> Option<u64> {
    use platform::PlatformAdapter as _;
    platform::adapter().volume_stats(path).map(|v| v.free)
}

fn unix_ms_now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn sqlite_full(error: &storage::StorageError) -> bool {
    // SQLITE_FULL: use the SQLite code, never localised error text.
    matches!(error, storage::StorageError::Db(db) if db.as_database_error().and_then(|e| e.code()).as_deref() == Some("13"))
}

fn storage_error(error: storage::StorageError) -> DeliveryError {
    if sqlite_full(&error) {
        return DeliveryError::MaterializeIngest {
            failure: PeerFailure::StorageFull,
            detail: error.to_string(),
        };
    }
    DeliveryError::Storage(error.to_string())
}

/// #2479 重启后必须由手机重新授权，不复活旧租约。只为同一配对、序号和内容补回缺省提示。
fn restore_missing_source_meta(
    grant: &mut FlowGrant,
    request: &FlowFetchRequest,
    existing: &FlowGrant,
) {
    if existing.content_hash != grant.content_hash {
        return;
    }
    if grant.capture_at_ms == 0 {
        grant.capture_at_ms = existing.capture_at_ms;
    }
    if existing.source != grant.source {
        return;
    }
    let prior = source_hint_for_grant(existing);
    if request.source_kind.is_none() && request.source_album.is_none() {
        grant.source_kind.clone_from(&prior.source_kind);
    }
    if request.source_album.is_none() && grant.source_kind == prior.source_kind {
        grant.source_album = prior.source_album;
    }
}

fn source_hint_for_grant(grant: &FlowGrant) -> core_index::SourceHint {
    normalized_source_hint(
        &grant.source,
        grant.source_kind.as_deref(),
        grant.source_album.as_deref(),
    )
}

fn normalized_source_hint(
    source: &str,
    source_kind: Option<&str>,
    source_album: Option<&str>,
) -> core_index::SourceHint {
    let kind = match (source, source_kind.map(str::trim)) {
        ("picked", _) => "picked",
        (_, Some(kind @ ("folder" | "library" | "camera" | "screenshot"))) => kind,
        _ => "library",
    };
    let album = if kind == "picked" {
        None
    } else {
        source_album
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
    };
    core_index::SourceHint {
        source_kind: Some(kind.to_string()),
        source_album: album,
    }
}

fn pair_hint_for_request(request: &FlowFetchRequest) -> Option<core_index::PairHint> {
    let primary_hex = request.pair_primary_hash.as_deref()?.trim();
    let peer_hash = parse_hash(primary_hex)?;
    let self_is_companion = match request.pair_role.as_deref().map(str::trim) {
        Some("companion") | None | Some("") => true,
        Some("primary") => false,
        Some(_) => return None,
    };
    let pair_kind = match request.pair_kind.as_deref().map(str::trim) {
        Some(raw) if !raw.is_empty() => storage::PairKind::parse(raw).ok()?,
        _ => storage::PairKind::LivePhoto,
    };
    let pair_id = request
        .pair_group_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    Some(core_index::PairHint {
        pair_id,
        pair_kind,
        peer_hash: peer_hash.to_vec(),
        self_is_companion,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// #1070: every refusal string core-index can return is a registered
    /// `SupersedeRefusal` (scanned from its source, so a new one fails here).
    #[test]
    fn every_core_index_refusal_is_registered() {
        let src = include_str!("../../core-index/src/supersede.rs");
        let mut seen = 0;
        for line in src.lines() {
            for marker in ["Refused(\"", "Err(\""] {
                if let Some(at) = line.find(marker) {
                    let rest = &line[at + marker.len()..];
                    let name = &rest[..rest.find('"').unwrap()];
                    assert!(
                        SupersedeRefusal::from_wire(name).is_some(),
                        "core-index refusal {name:?} is not registered"
                    );
                    seen += 1;
                }
            }
        }
        assert!(seen >= 9, "scanner found only {seen} refusals");
        assert_eq!(
            supersede_refusal("not_a_redaction"),
            SupersedeRefusal::NotARedaction
        );
        assert_eq!(
            supersede_refusal("never_registered"),
            SupersedeRefusal::BadRequest
        );
    }

    /// #1070: each DeliveryError names one registered reason.
    #[test]
    fn delivery_errors_map_to_registered_reasons() {
        let cases = [
            (DeliveryError::PairingMismatch, Reason::PairingMismatch),
            (DeliveryError::GrantNotFound, Reason::GrantNotFound),
            (DeliveryError::GrantConflict, Reason::GrantConflict),
            (DeliveryError::Cancelled, Reason::Cancelled),
            (
                DeliveryError::InvalidRequest("x".into()),
                Reason::BadRequest,
            ),
            (DeliveryError::Fetch("x".into()), Reason::FetchFailed),
            (DeliveryError::Inconsistent("x"), Reason::Internal),
            (DeliveryError::Storage("x".into()), Reason::StorageFailed),
            (
                DeliveryError::InsufficientSpace { needed: 2, free: 1 },
                Reason::StorageFull,
            ),
            (
                DeliveryError::LibraryUnavailable("x".into()),
                Reason::LibraryUnavailable,
            ),
            (
                DeliveryError::MaterializeIngest {
                    failure: PeerFailure::StorageFull,
                    detail: "x".into(),
                },
                Reason::StorageFull,
            ),
        ];
        for (error, reason) in cases {
            assert_eq!(error.wire_code(), reason, "{error}");
        }
    }
}

#[cfg(test)]
mod boundary_tests;
#[cfg(test)]
mod commit_owner_tests;
