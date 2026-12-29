//! Platform-neutral one-lease iroh-blobs provider kernel (IOS-05 #312).
//!
//! No binding lives here: both phones reach it through the one uniffi binding
//! (`mobile_ffi::Provider`, #1126). Everything a binding needs is `pub` on [`BlobsProvider`].
//!
//! A provider keeps one endpoint across Flow items. Registrations add their
//! current source to the same private store; revocation only stops the active
//! fetch, leaving the endpoint alive until the provider is closed so daemon
//! connection reuse survives one-item Flow deliveries.
//!
//! NET-29 (#467): the one exception is an endpoint that did not come online
//! (no home relay connected) within the serve deadline. That endpoint is
//! replaced by a freshly bound one before the failure is returned, so the
//! next attempt in the same process serves from a new endpoint instead of
//! waiting on the same stuck one until the process restarts. The store, held
//! imports and the dispatch slot are not touched by the replacement.

use std::collections::{HashMap, HashSet};
use std::fs::{File, Metadata};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};

use iroh::endpoint::Connection;
use iroh::protocol::{AcceptError, ProtocolHandler, Router};
use iroh::{TransportAddr, Watcher};
use iroh_blobs::api::blobs::{AddPathOptions, BlobStatus, ImportMode};
use iroh_blobs::api::TempTag;
use iroh_blobs::provider::events::{
    EventMask, EventSender, ProviderMessage, RequestMode, RequestUpdate,
};
use iroh_blobs::store::fs::options::Options;
use iroh_blobs::store::fs::FsStore;
use iroh_blobs::store::GcConfig;
use iroh_blobs::ticket::BlobTicket;
use iroh_blobs::{BlobFormat, BlobsProtocol, Hash};

use crate::{IrohTransport, Result, TransportConfig, TransportError, ALPN_BLOBS};

/// A process-local provider that exposes the current Flow item over one
/// long-lived iroh endpoint. The returned ticket is the only network
/// capability handed to the desktop.
///
/// BLOB-03: the store is opened with periodic GC. Imports complete without a
/// named tag — the only thing keeping the active lease's blob alive between a
/// register and its revoke is the [`TempTag`] held in [`ActiveProvider`]. The
/// tag is dropped when the lease is revoked, so a validated completion receipt
/// (or a pause/cancel) releases the blob to the next 60s GC pass while a
/// still-active lease stays protected through any number of GC cycles.
pub struct BlobsProvider {
    runtime: tokio::runtime::Runtime,
    store: FsStore,
    /// NET-29: the current endpoint. Replaced (never mutated) when it did not
    /// come online in time; every reader takes the current `Arc` once.
    ///
    /// #434: `None` until the first serve/register needs it, and again after
    /// [`Self::park`]. An idle bound endpoint is not free: iroh pings its home
    /// relay every 15 s and re-runs a net report every 20–26 s, which on a
    /// cellular network keeps the radio awake for as long as the process lives.
    endpoint: Mutex<Option<Arc<ProviderEndpoint>>>,
    /// #434: serialises lazy binds so two concurrent serves bind once.
    bind_gate: tokio::sync::Mutex<()>,
    /// Config for the endpoint of each generation (0 = the first bind).
    /// Production returns the same config every time; tests inject a
    /// never-online first endpoint.
    endpoint_config: EndpointConfigFactory,
    /// How many times the endpoint has been replaced in this process.
    generation: AtomicU64,
    /// Serve / register deadline for the endpoint to come online.
    online_timeout: Duration,
    /// #1180: how long the current endpoint gets to come online before it is
    /// replaced early. `>= online_timeout` disables the early replacement and
    /// restores the pre-#1180 single-deadline path.
    online_probe_timeout: Duration,
    lease_slot: Arc<Mutex<LeaseSlot>>,
    /// #413 §3 / #2476: contents imported by [`Self::import_media_with_epoch`]
    /// and not yet released, indexed by `(Hash, import_id)` and guarded by
    /// `revoke_epoch`.
    imports: Mutex<ImportsTable>,
    /// What this process knows about where each hash's data lives in the
    /// store — see [`StoredAs`] for why this exists.
    stored: Mutex<HashMap<Hash, StoredAs>>,
    /// Imports run one at a time: the "was this hash already in the store"
    /// snapshot taken before a reference import must not race another import.
    import_lock: Mutex<()>,
    /// #547: the only peer allowed to pull from this provider — the paired
    /// desktop's NodeId, set by the app from its pairing record. `None`
    /// (the initial state, and after unpair) refuses everyone.
    allowed_peer: AllowedPeer,
    /// #1126: see [`PeerClosedHook`].
    close_hook: CloseHook,
    /// #584: retire tasks that have not finished shutting the old endpoint
    /// down — a park only counts as settled once this drains back to zero.
    retire_pending: Arc<AtomicU64>,
    /// Deterministic seams for E2 concurrency/lifecycle tests (default: all None).
    test_hooks: ProviderTestHooks,
}

#[derive(Default)]
struct ProviderTestHooks {
    after_online: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    import_before_lock: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    import_after_gate2: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    import_before_commit: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    health_snapshot_before_recheck: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
}

impl ProviderTestHooks {
    fn after_online(&self) -> Option<Arc<dyn Fn() + Send + Sync>> {
        self.after_online
            .lock()
            .expect("after_online hook lock")
            .clone()
    }

    fn import_before_lock(&self) -> Option<Arc<dyn Fn() + Send + Sync>> {
        self.import_before_lock
            .lock()
            .expect("import_before_lock hook lock")
            .clone()
    }

    fn import_after_gate2(&self) -> Option<Arc<dyn Fn() + Send + Sync>> {
        self.import_after_gate2
            .lock()
            .expect("import_after_gate2 hook lock")
            .clone()
    }

    fn import_before_commit(&self) -> Option<Arc<dyn Fn() + Send + Sync>> {
        self.import_before_commit
            .lock()
            .expect("import_before_commit hook lock")
            .clone()
    }

    fn health_snapshot_before_recheck(&self) -> Option<Arc<dyn Fn() + Send + Sync>> {
        self.health_snapshot_before_recheck
            .lock()
            .expect("health_snapshot_before_recheck hook lock")
            .clone()
    }
}

/// #2476: per-import handle table keyed by `(Hash, import_id)` and fenced by `revoke_epoch`.
#[derive(Default)]
struct ImportsTable {
    revoke_epoch: u64,
    next_import_id: u64,
    entries: HashMap<Hash, Vec<(u64, HeldImport)>>,
}

impl ImportsTable {
    fn allocate_id(&mut self) -> u64 {
        self.next_import_id = self.next_import_id.wrapping_add(1).max(1);
        self.next_import_id
    }

    fn find(&self, hash: Hash, import_id: u64) -> Option<&HeldImport> {
        self.entries
            .get(&hash)?
            .iter()
            .find(|(id, _)| *id == import_id)
            .map(|(_, held)| held)
    }

    fn latest_id(&self, hash: Hash) -> Option<u64> {
        self.entries.get(&hash)?.last().map(|(id, _)| *id)
    }

    fn insert(&mut self, hash: Hash, import_id: u64, held: HeldImport) {
        self.entries
            .entry(hash)
            .or_default()
            .push((import_id, held));
    }

    fn remove_one(&mut self, hash: Hash, import_id: u64) -> Option<HeldImport> {
        let bucket = self.entries.get_mut(&hash)?;
        let pos = bucket.iter().position(|(id, _)| *id == import_id)?;
        let (_, held) = bucket.swap_remove(pos);
        if bucket.is_empty() {
            self.entries.remove(&hash);
        }
        Some(held)
    }

    fn remove_all_for_hash(&mut self, hash: Hash) -> Vec<(u64, HeldImport)> {
        self.entries.remove(&hash).unwrap_or_default()
    }

    fn held_count(&self, hash: Hash) -> usize {
        self.entries.get(&hash).map_or(0, Vec::len)
    }

    fn total_held_count(&self) -> usize {
        self.entries.values().map(Vec::len).sum()
    }
}

/// #2476: unified dispatch + active lease slot fenced by monotonic `lease_gen`
/// and `current_reservation`. Always acquired after `imports` (lock order:
/// `import_lock -> stored -> imports -> lease_slot`), never held across `.await`,
/// I/O, `handler.status()`, connection close, or `HeldImport`/`TempTag` drop.
#[derive(Default)]
struct LeaseSlot {
    lease_gen: u64,
    next_reservation_id: u64,
    current_reservation: Option<u64>,
    active: Option<ActiveProvider>,
}

/// Ticket and monotonic generation returned by [`BlobsProvider::serve_leased`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServedLease {
    pub ticket: String,
    pub lease_gen: u64,
}

/// Atomic lease health snapshot returned by [`BlobsProvider::lease_health_snapshot`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LeaseHealthSnapshot {
    pub status: ActiveTransferStatus,
    pub source_fault: Option<SourceFault>,
}

/// #547: shared by every endpoint generation's dispatch (NET-29 replacement
/// must keep the same gate, never open or close it by accident).
type AllowedPeer = Arc<Mutex<Option<crate::NodeId>>>;

/// #1126：允许的那台电脑用应用关闭码关掉了一条入站连接——(电脑 NodeId, 关闭码)。电脑删掉这台
/// 设备时用 410 关掉它正在拉图的连接，手机靠这个在没有控制面连接时也能立刻知道。
pub type PeerClosedHook = Arc<dyn Fn(crate::NodeId, u64) + Send + Sync>;
/// 所有端点代共享同一个槽（与 [`AllowedPeer`] 同理）。
#[derive(Clone, Default)]
struct CloseHook(Arc<Mutex<Option<PeerClosedHook>>>);

impl std::fmt::Debug for CloseHook {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("CloseHook")
    }
}

impl CloseHook {
    fn get(&self) -> Option<PeerClosedHook> {
        self.0.lock().expect("provider close hook lock").clone()
    }

    fn set(&self, hook: Option<PeerClosedHook>) {
        *self.0.lock().expect("provider close hook lock") = hook;
    }
}

/// QUIC application close code for a peer the provider refuses.
const NOT_PAIRED_CLOSE_CODE: u32 = 403;

/// First 4 bytes of a NodeId for logs — never the dialable full id.
fn peer_prefix(peer: &crate::NodeId) -> String {
    peer.0[..4].iter().map(|b| format!("{b:02x}")).collect()
}

type EndpointConfigFactory = Box<dyn Fn(u64) -> TransportConfig + Send + Sync>;

/// Production deadline for the provider endpoint to come online before a
/// ticket is handed out (iroh recommends a timeout close to its net report
/// timeout, so at least one net report has been attempted).
pub const PROVIDER_ONLINE_TIMEOUT: Duration = Duration::from_secs(15);

/// #1180: short probe window inside [`PROVIDER_ONLINE_TIMEOUT`]. The endpoint
/// that is already bound gets this long to recover from a brief network flap;
/// if it is still offline after that, it is replaced early and the replacement
/// spends whatever budget is left. One serve therefore still waits at most one
/// `online_timeout` — the probe is a slice of it, never an extra wait.
pub const PROVIDER_ONLINE_PROBE_TIMEOUT: Duration = Duration::from_secs(3);

/// #584: upper bound on a retired endpoint's graceful router shutdown. iroh's
/// own close-wait is bounded (~3 s worst case by QUIC config), but a
/// backgrounded peer may never ack close frames — after this we close the
/// endpoint directly and drop every reference so its UDP sockets are freed.
const ENDPOINT_SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(10);

/// One bound provider endpoint and the router accepting `ALPN_BLOBS` on it.
struct ProviderEndpoint {
    transport: IrohTransport,
    config: TransportConfig,
    router: Router,
    /// Set when this endpoint has been replaced. Its router's shutdown must
    /// then not reach the shared handler: `BlobsProtocol::shutdown` shuts the
    /// provider store down, which the replacement endpoint still serves from.
    retired: Arc<AtomicBool>,
    /// #729: the peer connections THIS endpoint accepted — and only those.
    /// A connection belongs to the endpoint that accepted it, so retiring
    /// this endpoint closes exactly this table; a replacement endpoint's
    /// connections live in its own table and are never touched. (The lease
    /// handler's own table stays lease-wide on purpose: revoke, #547
    /// close_foreign and `status().connected` span every endpoint.)
    connections: Arc<EndpointConnections>,
}

/// #729: one endpoint's accepted connections, keyed by a per-endpoint id.
#[derive(Debug, Default)]
struct EndpointConnections {
    next: AtomicU64,
    open: Mutex<HashMap<u64, Connection>>,
}

impl EndpointConnections {
    fn insert(&self, connection: Connection) -> u64 {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        self.open
            .lock()
            .expect("endpoint connections lock")
            .insert(id, connection);
        id
    }

    fn remove(&self, id: u64) {
        self.open
            .lock()
            .expect("endpoint connections lock")
            .remove(&id);
    }

    /// #584 + #729: close every connection this endpoint accepted and drop
    /// its handles, so they no longer keep the retired endpoint (and its UDP
    /// sockets) alive.
    fn close_all(&self, reason: &[u8]) {
        let connections =
            std::mem::take(&mut *self.open.lock().expect("endpoint connections lock"));
        for (_, connection) in connections {
            connection.close(0u32.into(), reason);
        }
    }

    #[cfg(test)]
    fn len(&self) -> usize {
        self.open.lock().expect("endpoint connections lock").len()
    }
}

/// #729: drops the connection from its endpoint's table on every exit path of
/// [`ActiveBlobsDispatch::accept`] (a missed removal would hold the handle —
/// and with it the endpoint — the #584 way).
struct EndpointConnectionGuard<'a> {
    connections: &'a EndpointConnections,
    id: u64,
}

impl Drop for EndpointConnectionGuard<'_> {
    fn drop(&mut self) {
        self.connections.remove(self.id);
    }
}

impl ProviderEndpoint {
    async fn bind(
        config: TransportConfig,
        lease_slot: &Arc<Mutex<LeaseSlot>>,
        allowed_peer: &AllowedPeer,
        close_hook: &CloseHook,
    ) -> Result<Self> {
        let transport = IrohTransport::bind(config.clone()).await?;
        let retired = Arc::new(AtomicBool::new(false));
        let connections = Arc::new(EndpointConnections::default());
        let router = Router::builder(transport.endpoint().clone())
            .accept(
                ALPN_BLOBS.as_bytes(),
                ActiveBlobsDispatch {
                    lease_slot: Arc::clone(lease_slot),
                    retired: Arc::clone(&retired),
                    allowed_peer: Arc::clone(allowed_peer),
                    close_hook: close_hook.clone(),
                    connections: Arc::clone(&connections),
                },
            )
            .spawn();
        Ok(Self {
            transport,
            config,
            router,
            retired,
            connections,
        })
    }

    /// `online()` pends forever without relays, so only endpoints that have
    /// relays wait for it.
    fn waits_for_online(&self) -> bool {
        self.config.n0_services || !self.config.relay_urls.is_empty()
    }

    /// NET-29 diagnostics: why this endpoint is not online, from iroh's own
    /// stable watchers — the home relay (URL, connected, last connection
    /// error) and how many direct addresses it has.
    fn online_diagnostics(&self) -> String {
        let endpoint = self.transport.endpoint();
        let relays = endpoint.home_relay_status().get();
        let relay = if relays.is_empty() {
            "none".to_owned()
        } else {
            relays
                .iter()
                .map(|status| {
                    let error = status
                        .last_error()
                        .map(|error| format!(" lastError={error}"))
                        .unwrap_or_default();
                    format!(
                        "{} connected={}{error}",
                        status.url(),
                        status.is_connected()
                    )
                })
                .collect::<Vec<_>>()
                .join("; ")
        };
        let direct = endpoint
            .addr()
            .addrs
            .iter()
            .filter(|addr| matches!(addr, TransportAddr::Ip(_)))
            .count();
        format!(
            "endpoint={} homeRelay=[{relay}] directAddrs={direct}",
            endpoint.id().fmt_short()
        )
    }
}

struct ActiveProvider {
    handler: StopAwareBlobsProtocol,
    /// Legacy `register_*` path: the tag of the blob served by this lease.
    retained: Option<TempTag>,
    /// #413 / #2476: the exact `(hash, import_id)` this lease serves (its tag
    /// lives in `BlobsProvider::imports`).
    served: Option<(Hash, u64)>,
}

impl ActiveProvider {
    /// Closes active connections and drops retained tags outside `lease_slot`.
    /// Callers must call `handler.disable_accepting()` while still holding
    /// `lease_slot` before dropping the lock.
    fn close_and_drop(self) {
        self.handler.disable_accepting();
        self.handler.close_active_connections();
        // `retained` drops here outside `lease_slot`.
    }
}

/// The endpoint's router is permanent, while each Flow item swaps the backing
/// handler atomically under `lease_slot`.
#[derive(Clone)]
struct ActiveBlobsDispatch {
    lease_slot: Arc<Mutex<LeaseSlot>>,
    /// See [`ProviderEndpoint::retired`].
    retired: Arc<AtomicBool>,
    /// #547: see [`BlobsProvider::allowed_peer`].
    allowed_peer: AllowedPeer,
    /// #1126: see [`PeerClosedHook`].
    close_hook: CloseHook,
    /// #729: see [`ProviderEndpoint::connections`] (the same table).
    connections: Arc<EndpointConnections>,
}

impl std::fmt::Debug for ActiveBlobsDispatch {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ActiveBlobsDispatch")
            .field("retired", &self.retired)
            .finish()
    }
}

impl ProtocolHandler for ActiveBlobsDispatch {
    async fn accept(&self, connection: Connection) -> std::result::Result<(), AcceptError> {
        if self.retired.load(Ordering::SeqCst) {
            connection.close(0u32.into(), b"provider endpoint replaced");
            return Ok(());
        }
        // #547: a ticket is not a capability. Only the paired desktop's
        // identity gets past this line; everyone else is closed before
        // iroh-blobs reads a request.
        let peer = crate::NodeId(*connection.remote_id().as_bytes());
        let allowed = *self
            .allowed_peer
            .lock()
            .expect("Android provider allowed peer lock");
        if allowed != Some(peer) {
            tracing::warn!(
                "blobs provider: refused peer={} (not the paired desktop)",
                peer_prefix(&peer)
            );
            connection.close(NOT_PAIRED_CLOSE_CODE.into(), b"not paired");
            return Ok(());
        }
        // #729: register with this endpoint before serving, then re-check
        // `retired` — the same register-then-recheck as the handler's
        // `accepting`: a retire landing between the first check and the
        // insert has already emptied the table, so close it here instead.
        let _registered = EndpointConnectionGuard {
            connections: &self.connections,
            id: self.connections.insert(connection.clone()),
        };
        if self.retired.load(Ordering::SeqCst) {
            connection.close(0u32.into(), b"provider endpoint replaced");
            return Ok(());
        }
        let handler = self
            .lease_slot
            .lock()
            .expect("provider lease slot lock")
            .active
            .as_ref()
            .map(|active| active.handler.clone());
        let result = match handler {
            Some(handler) => handler.accept(connection.clone()).await,
            None => {
                connection.close(0u32.into(), b"provider revoked");
                return Ok(());
            }
        };
        // #1126: the serve loop ends when the connection does (or on an error while it is still
        // open — then wait for it to close, the guard keeps it registered until then). Only a
        // close frame FROM the paired desktop counts: local closes (park / retire / revoke) and
        // timeouts never reach the hook (`ApplicationClosed` is the remote's frame only).
        // Code 0 is this protocol's ordinary close (a finished pull, an endpoint going away) —
        // a verdict always carries its own code (401 / 410).
        if let iroh::endpoint::ConnectionError::ApplicationClosed(close) = connection.closed().await
        {
            let code = close.error_code.into_inner();
            if let (Some(hook), true) = (self.close_hook.get(), code != 0) {
                // Off the runtime: the app's reaction (forget the pairing → revoke / shutdown)
                // calls back into this provider's blocking API.
                std::thread::spawn(move || hook(peer, code));
            }
        }
        result
    }

    async fn shutdown(&self) {
        if self.retired.load(Ordering::SeqCst) {
            return;
        }
        let handler = self
            .lease_slot
            .lock()
            .expect("provider lease slot lock")
            .active
            .as_ref()
            .map(|active| active.handler.clone());
        if let Some(handler) = handler {
            handler.shutdown().await;
        }
    }
}

/// Local ground truth for "is anyone actually pulling bytes right now, and
/// did the last one finish or die". NET-14: the phone must never treat
/// "desktop hasn't answered yet" as equivalent to "nothing is happening" —
/// this comes from iroh-blobs' own provider events (get/notify), not a
/// derived guess, so a slow-but-alive relay transfer is never mistaken for a
/// stalled one.
#[derive(Debug, Default)]
struct ActivityState {
    last_progress_at: Option<Instant>,
    completed_hash: Option<Hash>,
    aborted_hash: Option<Hash>,
    /// #417 (#410 参数): the furthest `RequestUpdate::Progress.end_offset` seen
    /// for this lease — i.e. how many file bytes the peer has pulled.
    bytes_sent: Option<u64>,
    /// When [`Self::bytes_sent`] last moved FORWARD. Only file-byte progress
    /// refreshes this; connection-level events (ClientConnected,
    /// GetRequestReceived, Started) deliberately do not, so a peer that keeps
    /// a connection open without pulling bytes shows up as a byte stall.
    last_byte_at: Option<Instant>,
}

#[derive(Clone, Debug, Default)]
struct TransferActivity(Arc<Mutex<ActivityState>>);

impl TransferActivity {
    fn touch(&self) {
        self.0
            .lock()
            .expect("transfer activity lock")
            .last_progress_at = Some(Instant::now());
    }

    /// #417: record a file-byte progress event. Only a strictly larger
    /// `end_offset` counts as progress (a repeated or smaller offset — e.g. a
    /// resumed request re-reporting an earlier range — is not new bytes).
    fn record_bytes(&self, end_offset: u64) {
        let mut state = self.0.lock().expect("transfer activity lock");
        state.last_progress_at = Some(Instant::now());
        if state.bytes_sent.is_none_or(|sent| end_offset > sent) {
            state.bytes_sent = Some(end_offset);
            state.last_byte_at = Some(Instant::now());
        }
    }

    /// `(bytes pulled so far, time since that number last grew)`; `None`
    /// before the first byte-progress event of this lease.
    fn byte_progress(&self) -> Option<(u64, Duration)> {
        let state = self.0.lock().expect("transfer activity lock");
        match (state.bytes_sent, state.last_byte_at) {
            (Some(sent), Some(at)) => Some((sent, at.elapsed())),
            _ => None,
        }
    }

    /// Legacy `register_*` helper only; `serve_leased` always constructs a fresh
    /// `StopAwareBlobsProtocol` with an isolated `TransferActivity`.
    fn reset(&self) {
        *self.0.lock().expect("transfer activity lock") = ActivityState::default();
    }

    fn mark_completed(&self, hash: Hash) {
        let mut state = self.0.lock().expect("transfer activity lock");
        state.completed_hash = Some(hash);
        state.last_progress_at = Some(Instant::now());
    }

    fn mark_aborted(&self, hash: Hash) {
        let mut state = self.0.lock().expect("transfer activity lock");
        state.aborted_hash = Some(hash);
        state.last_progress_at = Some(Instant::now());
    }

    /// How long since the last progress signal (started/progress/completed/
    /// aborted) for the current handler's lifetime. `None` = never any
    /// activity yet (nobody has connected to pull anything).
    fn idle_for(&self) -> Option<Duration> {
        self.0
            .lock()
            .expect("transfer activity lock")
            .last_progress_at
            .map(|at| at.elapsed())
    }

    /// Non-consuming read: has the peer's pull for this lease completed.
    /// Deliberately not "take" — [`StopAwareBlobsProtocol::status`] is a
    /// read-only query the caller may poll any number of times, and every
    /// call must see the same terminal fact until the lease itself is
    /// replaced (a fresh handler gets a fresh `TransferActivity`).
    fn completed_hash(&self) -> Option<Hash> {
        self.0
            .lock()
            .expect("transfer activity lock")
            .completed_hash
    }

    /// Non-consuming read, mirrors [`Self::completed_hash`].
    fn aborted_hash(&self) -> Option<Hash> {
        self.0.lock().expect("transfer activity lock").aborted_hash
    }
}

/// The caller-facing summary of [`TransferActivity`] + the connection table,
/// read together under `BlobsProvider::active`'s lock so the two
/// never observe inconsistent halves of the same instant.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ActiveTransferStatus {
    /// No lease is currently registered — nothing to report on.
    NoLease,
    /// The peer's pull for the current lease's hash completed.
    Completed { hash: [u8; 32] },
    /// iroh-blobs itself aborted the peer's request (rate limit/permission —
    /// see `AbortReason`), not a network condition.
    Aborted { hash: [u8; 32] },
    /// Still open: nobody has completed or been aborted yet.
    InProgress {
        /// At least one QUIC connection is currently accepted for this
        /// lease's ALPN (does not by itself prove bytes are moving, but
        /// rules out "nobody is even attempting to connect").
        connected: bool,
        /// Time since the last iroh-blobs get-request/progress/completed/
        /// aborted event, if any has ever fired for this lease.
        idle_for: Option<Duration>,
        /// #417: file bytes the peer has pulled so far (furthest
        /// `Progress.end_offset`); `None` before any byte moved.
        bytes_sent: Option<u64>,
        /// #417: time since [`Self::InProgress::bytes_sent`] last grew;
        /// connection events never reset it. `None` before any byte moved.
        byte_idle_for: Option<Duration>,
    },
}

/// Wraps iroh-blobs' protocol handler to retain/close active QUIC
/// connections and to record [`TransferActivity`] from iroh-blobs' own
/// provider events (NET-14: local ground truth, not a derived guess). The
/// blob wire protocol itself remains entirely upstream iroh-blobs; no chunk
/// or offset protocol is introduced here.
#[derive(Debug, Clone)]
struct StopAwareBlobsProtocol {
    inner: BlobsProtocol,
    accepting: Arc<AtomicBool>,
    next_connection: Arc<AtomicU64>,
    active: Arc<Mutex<HashMap<u64, Connection>>>,
    activity: TransferActivity,
}

impl StopAwareBlobsProtocol {
    fn new(store: &FsStore) -> Self {
        let activity = TransferActivity::default();
        let events = spawn_activity_event_sink(activity.clone());
        Self {
            inner: BlobsProtocol::new(store, Some(events)),
            accepting: Arc::new(AtomicBool::new(true)),
            next_connection: Arc::new(AtomicU64::new(1)),
            active: Arc::default(),
            activity,
        }
    }

    /// Synchronously flips `accepting` to `false` without taking any lock.
    /// Safe to invoke inside `lease_slot` so an already-cloned handler refuses
    /// new incoming connections immediately upon slot switch or pause.
    fn disable_accepting(&self) {
        self.accepting.store(false, Ordering::SeqCst);
    }

    /// Closes every currently tracked connection outside `lease_slot`.
    fn close_active_connections(&self) {
        let connections = {
            let mut active = self
                .active
                .lock()
                .expect("active provider connections lock");
            std::mem::take(&mut *active)
        };
        for (_, connection) in connections {
            connection.close(0u32.into(), b"provider revoked");
        }
    }

    fn stop_active_fetch(&self) {
        self.disable_accepting();
        self.close_active_connections();
    }

    /// #547: close every live connection whose peer is not `allowed` (the
    /// paired desktop changed or was cleared).
    fn close_foreign(&self, allowed: Option<crate::NodeId>) {
        let active = self
            .active
            .lock()
            .expect("active provider connections lock");
        for connection in active.values() {
            let peer = crate::NodeId(*connection.remote_id().as_bytes());
            if allowed != Some(peer) {
                connection.close(NOT_PAIRED_CLOSE_CODE.into(), b"not paired");
            }
        }
    }

    /// NET-14: the local, iroh-blobs-sourced fact for "what is happening to
    /// this exact lease's blob right now" — never derived from whether a
    /// remote peer has answered anything.
    fn status(&self) -> ActiveTransferStatus {
        if let Some(hash) = self.activity.completed_hash() {
            return ActiveTransferStatus::Completed {
                hash: *hash.as_bytes(),
            };
        }
        if let Some(hash) = self.activity.aborted_hash() {
            return ActiveTransferStatus::Aborted {
                hash: *hash.as_bytes(),
            };
        }
        let connected = !self
            .active
            .lock()
            .expect("active provider connections lock")
            .is_empty();
        let bytes = self.activity.byte_progress();
        ActiveTransferStatus::InProgress {
            connected,
            idle_for: self.activity.idle_for(),
            bytes_sent: bytes.map(|(sent, _)| sent),
            byte_idle_for: bytes.map(|(_, idle)| idle),
        }
    }
}

/// Builds the event channel iroh-blobs pushes `Notify` provider events
/// into, and spawns the task that turns them into [`TransferActivity`].
/// Deliberately uses the `Notify` request modes, not `Intercept` — the
/// transfer must never wait on this task's scheduling to proceed; this is
/// pure observation, not a permission gate (AGENTS.md 设计纪律 4: iroh 事实
/// 以库事件为唯一来源，这里就是把库已经在发、此前被 `None` 关掉的事件接上，
/// 不是发明新协议).
fn spawn_activity_event_sink(activity: TransferActivity) -> EventSender {
    let mask = EventMask {
        connected: iroh_blobs::provider::events::ConnectMode::Notify,
        get: RequestMode::NotifyLog,
        get_many: RequestMode::None,
        push: RequestMode::Disabled,
        observe: iroh_blobs::provider::events::ObserveMode::None,
        throttle: iroh_blobs::provider::events::ThrottleMode::None,
    };
    let (tx, mut rx) = EventSender::channel(64, mask);
    tokio::spawn(async move {
        while let Some(message) = rx.recv().await {
            match message {
                ProviderMessage::ClientConnectedNotify(_) => activity.touch(),
                ProviderMessage::GetRequestReceivedNotify(msg) => {
                    activity.touch();
                    // Inlined (not a separate typed fn): the update
                    // receiver's concrete type is irpc's, and this crate
                    // deliberately does not take irpc as a direct
                    // dependency — inference through `msg.rx` avoids
                    // spelling that type out, which is what triggered a
                    // transitive re-resolve incompatible with the pinned
                    // iroh-blobs 0.103.0 build (2026-09-16, NET-14).
                    let activity = activity.clone();
                    let mut updates = msg.rx;
                    tokio::spawn(async move {
                        let mut current_hash: Option<Hash> = None;
                        while let Ok(Some(update)) = updates.recv().await {
                            match update {
                                RequestUpdate::Started(started) => {
                                    current_hash = Some(started.hash);
                                    activity.touch();
                                }
                                // #417: only file-byte progress feeds the byte-stall
                                // clock (connection events above never do).
                                RequestUpdate::Progress(progress) => {
                                    activity.record_bytes(progress.end_offset)
                                }
                                RequestUpdate::Completed(_) => match current_hash {
                                    Some(hash) => activity.mark_completed(hash),
                                    None => activity.touch(),
                                },
                                RequestUpdate::Aborted(_) => match current_hash {
                                    Some(hash) => activity.mark_aborted(hash),
                                    None => activity.touch(),
                                },
                            }
                        }
                    });
                }
                _ => {}
            }
        }
    });
    tx
}

impl ProtocolHandler for StopAwareBlobsProtocol {
    async fn accept(&self, connection: Connection) -> std::result::Result<(), AcceptError> {
        if !self.accepting.load(Ordering::SeqCst) {
            connection.close(0u32.into(), b"provider revoked");
            return Ok(());
        }

        let id = self.next_connection.fetch_add(1, Ordering::Relaxed);
        self.active
            .lock()
            .expect("active provider connections lock")
            .insert(id, connection.clone());
        if !self.accepting.load(Ordering::SeqCst) {
            self.active
                .lock()
                .expect("active provider connections lock")
                .remove(&id);
            connection.close(0u32.into(), b"provider revoked");
            return Ok(());
        }
        let result = self.inner.accept(connection).await;
        self.active
            .lock()
            .expect("active provider connections lock")
            .remove(&id);
        result
    }

    async fn shutdown(&self) {
        self.stop_active_fetch();
        self.inner.shutdown().await;
    }
}

impl BlobsProvider {
    pub fn new(root: impl AsRef<Path>) -> Result<Self> {
        Self::with_config(
            root,
            TransportConfig::from_endpoints(Vec::new(), vec![ALPN_BLOBS.to_owned()]),
            Some(Duration::from_secs(60)),
        )
    }

    /// Production endpoint shape with an injected GC interval. IOS-07 (#334):
    /// the iOS suspension test needs GC passes inside a few seconds (the
    /// production 60s would make it a multi-minute run); everything else is
    /// exactly [`Self::new`].
    pub fn with_gc_interval(root: impl AsRef<Path>, gc_interval: Duration) -> Result<Self> {
        Self::with_config(
            root,
            TransportConfig::from_endpoints(Vec::new(), vec![ALPN_BLOBS.to_owned()]),
            Some(gc_interval),
        )
    }

    /// NET-29 test constructor: generation `n`'s endpoint is bound with
    /// `config_for(n)` and gets `online_timeout` to come online, so a test
    /// can make the first endpoint never come online and observe the
    /// replacement serve.
    pub fn with_endpoint_factory(
        root: impl AsRef<Path>,
        config_for: impl Fn(u64) -> TransportConfig + Send + Sync + 'static,
        online_timeout: Duration,
    ) -> Result<Self> {
        Self::build(
            root,
            Box::new(config_for),
            None,
            online_timeout,
            PROVIDER_ONLINE_PROBE_TIMEOUT,
        )
    }

    /// #1180 test constructor: like [`Self::with_endpoint_factory`] but with an
    /// explicit probe window, so a test can observe the early replacement
    /// without changing production timing. `online_probe_timeout >=
    /// online_timeout` keeps the old single-deadline behaviour.
    pub fn with_endpoint_factory_and_probe(
        root: impl AsRef<Path>,
        config_for: impl Fn(u64) -> TransportConfig + Send + Sync + 'static,
        online_timeout: Duration,
        online_probe_timeout: Duration,
    ) -> Result<Self> {
        Self::build(
            root,
            Box::new(config_for),
            None,
            online_timeout,
            online_probe_timeout,
        )
    }

    /// Loopback-only constructor for native-provider protocol verification.
    pub fn new_loopback(root: impl AsRef<Path>) -> Result<Self> {
        Self::with_config(
            root,
            TransportConfig::loopback(vec![ALPN_BLOBS.to_owned()]),
            None,
        )
    }

    /// Loopback constructor with an injected GC interval, for BLOB-03 tests
    /// that need to observe reclamation without waiting the production 60s.
    pub fn new_loopback_with_gc(root: impl AsRef<Path>, gc_interval: Duration) -> Result<Self> {
        Self::with_config(
            root,
            TransportConfig::loopback(vec![ALPN_BLOBS.to_owned()]),
            Some(gc_interval),
        )
    }

    fn with_config(
        root: impl AsRef<Path>,
        config: TransportConfig,
        gc_interval: Option<Duration>,
    ) -> Result<Self> {
        Self::build(
            root,
            Box::new(move |_| config.clone()),
            gc_interval,
            PROVIDER_ONLINE_TIMEOUT,
            PROVIDER_ONLINE_PROBE_TIMEOUT,
        )
    }

    fn build(
        root: impl AsRef<Path>,
        endpoint_config: EndpointConfigFactory,
        gc_interval: Option<Duration>,
        online_timeout: Duration,
        online_probe_timeout: Duration,
    ) -> Result<Self> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .map_err(|error| {
                TransportError::Io(format!("start Android provider runtime: {error}"))
            })?;
        let root = root.as_ref().join("iroh-blobs-provider");
        // #1821: a fresh process has no live transfer lease, so everything in
        // the store belongs to a previous process. Retire the whole directory
        // before opening it: the in-memory `stored` map is empty after a
        // restart, and a surviving hash would make the next import of the same
        // content look like `AlreadyInStore` and fall back to a full copy.
        //
        // A second live provider on the same root would be broken by this
        // rename. Each phone runs one provider in one process (a second one on
        // the same root already blocks on the store's exclusive open, MOB-91),
        // and the adoption plan relies on that: multi-instance protection stays
        // with the store, not with a new registry here.
        retire_provider_store(&root)?;
        let lease_slot: Arc<Mutex<LeaseSlot>> = Arc::default();
        let allowed_peer: AllowedPeer = Arc::default();
        let store = runtime.block_on(async {
            let mut options = Options::new(&root);
            if let Some(interval) = gc_interval {
                options.gc = Some(GcConfig {
                    interval,
                    add_protected: None,
                });
            }
            let store = FsStore::load_with_opts(root.join("blobs.db"), options)
                .await
                .map_err(|error| {
                    TransportError::Io(format!("open Android provider store {root:?}: {error}"))
                })?;
            // BLOB-03 migration: versions before this card used the default
            // `AddProgress` await, which creates a persistent named tag for
            // every source blob. This store is dedicated to the Android
            // provider, and a fresh process has no active Flow lease, so all
            // named tags here are stale provider retention. Remove them before
            // serving anything; the following GC pass reclaims their payloads.
            // Current registrations use TempTag exclusively, so this is
            // idempotent and never clears an active source.
            let removed = store.tags().delete_all().await.map_err(|error| {
                TransportError::Io(format!("clear legacy Android provider tags: {error}"))
            })?;
            if removed > 0 {
                tracing::info!("BLOB-03: released {removed} legacy Android provider blob tags");
            }
            // #434: no endpoint yet — the first serve binds it.
            Ok::<_, TransportError>(store)
        });
        // The new store is open; the retired directories (this run's included)
        // are unreachable now, so delete them all. Best-effort: a leftover
        // directory is swept on the next start. Also on a failed open — the
        // rename did not free any space, so a full disk would otherwise keep
        // the provider from ever starting again.
        if let Some(parent) = root.parent() {
            sweep_retired_provider_stores(parent);
        }
        let store = store?;
        Ok(Self {
            runtime,
            store,
            endpoint: Mutex::new(None),
            bind_gate: tokio::sync::Mutex::new(()),
            endpoint_config,
            generation: AtomicU64::new(0),
            online_timeout,
            online_probe_timeout,
            lease_slot,
            imports: Mutex::default(),
            stored: Mutex::default(),
            import_lock: Mutex::default(),
            allowed_peer,
            close_hook: CloseHook::default(),
            retire_pending: Arc::default(),
            test_hooks: ProviderTestHooks::default(),
        })
    }

    /// #547: the one peer allowed to pull from this provider (the paired
    /// desktop), or `None` to refuse everyone. Takes effect for the next
    /// connection; live connections from any other peer are closed now.
    pub fn set_allowed_peer(&self, peer: Option<crate::NodeId>) {
        *self
            .allowed_peer
            .lock()
            .expect("Android provider allowed peer lock") = peer;
        let handler = self
            .lease_slot
            .lock()
            .expect("provider lease slot lock")
            .active
            .as_ref()
            .map(|active| active.handler.clone());
        if let Some(handler) = handler {
            handler.close_foreign(peer);
        }
    }

    /// #1126: register (or clear with `None`) the [`PeerClosedHook`]. Applies to connections
    /// that close from now on, on every endpoint generation.
    pub fn set_peer_close_hook(&self, hook: Option<PeerClosedHook>) {
        self.close_hook.set(hook);
    }

    /// Imports [path] under [declared_hash] into the provider's persistent
    /// store and returns a ticket for its long-lived endpoint.
    pub fn register_path(&self, declared_hash: [u8; 32], path: &Path) -> Result<String> {
        self.runtime
            .block_on(self.register_path_async(declared_hash, path))
    }

    /// Imports an already-open [source] (the caller hands over ownership)
    /// under [declared_hash] and returns a ticket for the long-lived endpoint.
    /// The import completes before returning. Bindings that receive a raw
    /// descriptor (Android's ParcelFileDescriptor) duplicate it first.
    pub fn register_file(&self, declared_hash: [u8; 32], source: File) -> Result<String> {
        self.runtime
            .block_on(self.register_file_async(declared_hash, source))
    }

    /// #2476: current monotonic revoke epoch (incremented by [`Self::revoke`]).
    pub fn current_revoke_epoch(&self) -> u64 {
        self.imports.lock().expect("held imports lock").revoke_epoch
    }

    /// #2476: check whether [expected_epoch] still matches the current revoke
    /// epoch before doing any FFI-boundary file open or fd duplication.
    pub fn check_revoke_epoch(&self, expected_epoch: u64) -> std::result::Result<(), ImportError> {
        let current = self.current_revoke_epoch();
        if current != expected_epoch {
            return Err(ImportError::RevokedEpoch {
                expected: expected_epoch,
                current,
            });
        }
        Ok(())
    }

    /// #2476: pre-claim a monotonic reservation id before dispatching a
    /// `serve_leased` call. Any newer reservation or `revoke()` supersedes
    /// earlier pending reservations automatically.
    pub fn begin_serve_reservation(&self) -> u64 {
        let mut slot = self.lease_slot.lock().expect("provider lease slot lock");
        slot.next_reservation_id = slot.next_reservation_id.wrapping_add(1).max(1);
        let id = slot.next_reservation_id;
        slot.current_reservation = Some(id);
        id
    }

    /// #2476: cancel a pending serve reservation if it is still the current one.
    pub fn cancel_serve_reservation(&self, reservation_id: u64) {
        let mut slot = self.lease_slot.lock().expect("provider lease slot lock");
        if slot.current_reservation == Some(reservation_id) {
            slot.current_reservation = None;
        }
    }

    /// Legacy test helper: disables accepting and closes connections on the
    /// currently installed handler without revoking imports.
    pub fn stop_active_fetch(&self) {
        let handler = {
            let slot = self.lease_slot.lock().expect("provider lease slot lock");
            slot.active.as_ref().map(|active| {
                active.handler.disable_accepting();
                active.handler.clone()
            })
        };
        if let Some(handler) = handler {
            handler.close_active_connections();
        }
    }

    /// #2476: stop only the lease matching [expected_gen], disabling incoming
    /// accepts under `lease_slot` and closing active connections outside the
    /// lock. Does NOT touch `self.imports`, preserving held imports for
    /// in-round short retries.
    pub fn stop_lease(&self, expected_gen: u64) -> bool {
        let old = {
            let mut slot = self.lease_slot.lock().expect("provider lease slot lock");
            if slot.lease_gen != expected_gen {
                return false;
            }
            let old = slot.active.take();
            if let Some(ref active) = old {
                active.handler.disable_accepting();
            }
            old
        };
        if let Some(old) = old {
            old.close_and_drop();
            true
        } else {
            false
        }
    }

    /// Stops the active fetch without discarding the provider endpoint and
    /// drops every held import (explicit disconnect / unpair only).
    /// Increments `revoke_epoch` and `lease_gen` and clears any pending serve
    /// reservation atomically under `imports -> lease_slot`.
    pub fn revoke(&self) {
        let (dropped_imports, old_active) = {
            let mut imports = self.imports.lock().expect("held imports lock");
            let mut slot = self.lease_slot.lock().expect("provider lease slot lock");
            imports.revoke_epoch = imports.revoke_epoch.wrapping_add(1);
            let dropped_imports = std::mem::take(&mut imports.entries);
            slot.lease_gen = slot.lease_gen.wrapping_add(1);
            slot.current_reservation = None;
            let old_active = slot.active.take();
            if let Some(ref old) = old_active {
                old.handler.disable_accepting();
            }
            (dropped_imports, old_active)
        };
        if let Some(old) = old_active {
            old.close_and_drop();
        }
        drop(dropped_imports);
    }

    /// #2476: release provider retention for the exact lease generation
    /// [expected_gen] without stopping the handler or discarding the endpoint.
    /// Removes only the exact `(hash, import_id)` served by that lease, leaving
    /// other holders of the same hash untouched.
    pub fn release_lease_retention(&self, expected_gen: u64) -> bool {
        let (dropped_held, dropped_retained, matched) = {
            let mut imports = self.imports.lock().expect("held imports lock");
            let mut slot = self.lease_slot.lock().expect("provider lease slot lock");
            if slot.lease_gen != expected_gen {
                return false;
            }
            let Some(active) = slot.active.as_mut() else {
                return false;
            };
            let retained = active.retained.take();
            let served = active.served.take();
            let held = served.and_then(|(hash, import_id)| imports.remove_one(hash, import_id));
            (held, retained, true)
        };
        drop(dropped_held);
        drop(dropped_retained);
        matched
    }

    /// Legacy test helper: releases retention on whichever lease is currently active.
    pub fn release_retention(&self) {
        let (dropped_held, dropped_retained) = {
            let mut imports = self.imports.lock().expect("held imports lock");
            let mut slot = self.lease_slot.lock().expect("provider lease slot lock");
            let Some(active) = slot.active.as_mut() else {
                return;
            };
            let retained = active.retained.take();
            let served = active.served.take();
            let held = served.and_then(|(hash, import_id)| imports.remove_one(hash, import_id));
            (held, retained)
        };
        drop(dropped_held);
        drop(dropped_retained);
    }

    pub fn is_active(&self) -> bool {
        self.lease_slot
            .lock()
            .expect("provider lease slot lock")
            .active
            .is_some()
    }

    /// #2476: generation-checked atomic health snapshot. Clones only lightweight
    /// `handler`/`watch` handles under `imports -> lease_slot`, computes
    /// `handler.status()` and `watch.check()` outside all locks, then re-checks
    /// `slot.lease_gen == expected_gen && slot.active.is_some()` before returning.
    pub fn lease_health_snapshot(&self, expected_gen: u64) -> LeaseHealthSnapshot {
        let (handler, watch) = {
            let imports = self.imports.lock().expect("held imports lock");
            let slot = self.lease_slot.lock().expect("provider lease slot lock");
            if slot.lease_gen != expected_gen {
                return LeaseHealthSnapshot {
                    status: ActiveTransferStatus::NoLease,
                    source_fault: None,
                };
            }
            let Some(active) = slot.active.as_ref() else {
                return LeaseHealthSnapshot {
                    status: ActiveTransferStatus::NoLease,
                    source_fault: None,
                };
            };
            let watch = active
                .served
                .and_then(|(hash, import_id)| imports.find(hash, import_id))
                .and_then(|held| held.watch.clone());
            (active.handler.clone(), watch)
        };
        let status = handler.status();
        let source_fault = watch.as_ref().and_then(SourceWatch::check);
        if let Some(hook) = self.test_hooks.health_snapshot_before_recheck() {
            hook();
        }
        let still_current = {
            let slot = self.lease_slot.lock().expect("provider lease slot lock");
            slot.lease_gen == expected_gen && slot.active.is_some()
        };
        if !still_current {
            return LeaseHealthSnapshot {
                status: ActiveTransferStatus::NoLease,
                source_fault: None,
            };
        }
        LeaseHealthSnapshot {
            status,
            source_fault,
        }
    }

    /// NET-14: local ground truth for "what is happening to the current
    /// lease's transfer right now" — clones the handler under a short lock
    /// and computes `handler.status()` outside `lease_slot`.
    pub fn transfer_status(&self) -> ActiveTransferStatus {
        let handler = self
            .lease_slot
            .lock()
            .expect("provider lease slot lock")
            .active
            .as_ref()
            .map(|active| active.handler.clone());
        match handler {
            Some(handler) => handler.status(),
            None => ActiveTransferStatus::NoLease,
        }
    }

    /// #417 (#410): `(file bytes pulled, time since that last grew)` for the
    /// current lease, independent of whether the pull has since completed.
    pub fn byte_progress(&self) -> Option<(u64, Duration)> {
        let handler = self
            .lease_slot
            .lock()
            .expect("provider lease slot lock")
            .active
            .as_ref()
            .map(|active| active.handler.clone());
        handler.and_then(|handler| handler.activity.byte_progress())
    }

    /// #417: tell iroh the OS network changed (Android `ConnectivityManager`
    /// callback), so it re-probes paths instead of waiting for its own timers.
    pub fn network_change(&self) {
        // #434: no endpoint = nothing to re-probe (the next bind sees the new network).
        if let Some(endpoint) = self.current_endpoint() {
            self.runtime
                .block_on(endpoint.transport.endpoint().network_change());
        }
    }

    /// #434: bind the endpoint now (without waiting for it to come online) so
    /// it can reach its home relay while the caller does other work — the
    /// first serve after [`Self::park`] would otherwise start that from zero
    /// and spend its whole online budget on it. Idempotent.
    pub fn prewarm(&self) -> Result<()> {
        self.runtime.block_on(self.bound_endpoint()).map(|_| ())
    }

    /// #434: whether an endpoint is bound right now.
    pub fn is_endpoint_bound(&self) -> bool {
        self.current_endpoint().is_some()
    }

    /// #584 test hook: retire tasks still shutting old endpoints down.
    #[doc(hidden)]
    pub fn pending_retirements(&self) -> u64 {
        self.retire_pending.load(Ordering::SeqCst)
    }

    /// #584 test hook: the UDP ports the current endpoint is bound to
    /// (empty while parked).
    #[doc(hidden)]
    pub fn bound_socket_ports(&self) -> Vec<u16> {
        self.current_endpoint()
            .map(|endpoint| {
                endpoint
                    .transport
                    .endpoint()
                    .bound_sockets()
                    .iter()
                    .map(|addr| addr.port())
                    .collect()
            })
            .unwrap_or_default()
    }

    #[cfg(all(test, feature = "mobile-ffi"))]
    pub(crate) fn bound_sockets(&self) -> Vec<std::net::SocketAddr> {
        self.current_endpoint()
            .map(|endpoint| endpoint.transport.bound_sockets())
            .unwrap_or_default()
    }

    #[cfg(all(test, feature = "mobile-ffi"))]
    pub(crate) fn endpoint_waits_for_online(&self) -> Option<bool> {
        self.current_endpoint()
            .map(|endpoint| endpoint.waits_for_online())
    }

    #[cfg(all(test, feature = "mobile-ffi"))]
    pub(crate) fn endpoint_config_for_test(&self) -> TransportConfig {
        (self.endpoint_config)(0)
    }

    /// #434: close the endpoint while nothing is being served, so an idle
    /// process stops pinging relays. The store, held imports and the lease
    /// handler stay as they are; the next serve/register binds a fresh
    /// endpoint (the ticket carries its address, exactly as after a NET-29
    /// replacement). Refused — returns `false` — while a peer connection is
    /// open or a pull has not finished, so it can never cut a live transfer.
    pub fn park(&self) -> bool {
        let busy = matches!(
            self.transfer_status(),
            ActiveTransferStatus::InProgress {
                connected: true,
                ..
            }
        );
        if busy {
            return false;
        }
        let parked = self.endpoint.lock().expect("provider endpoint lock").take();
        if let Some(parked) = parked {
            let id = parked.transport.endpoint().id().fmt_short().to_string();
            self.retire(parked);
            tracing::info!("#434: provider endpoint={id} parked while idle");
        }
        true
    }

    /// NET-29: how many times the endpoint has been replaced because it did
    /// not come online in time.
    pub fn endpoint_generation(&self) -> u64 {
        self.generation.load(Ordering::SeqCst)
    }

    /// The node id the next ticket would carry (tests observe replacement).
    pub fn endpoint_node_id(&self) -> Result<crate::NodeId> {
        let endpoint = self.runtime.block_on(self.bound_endpoint())?;
        Ok(endpoint.transport.node_id())
    }

    /// NET-29 test hook: replace the current endpoint exactly as a failed
    /// online wait does, while a lease handler may already be installed (the
    /// serial-items case a never-online first endpoint cannot reach).
    #[doc(hidden)]
    pub fn replace_endpoint_for_test(&self) -> String {
        self.runtime.block_on(async {
            match self.bound_endpoint().await {
                Ok(stuck) => self.replace_endpoint(&stuck).await,
                Err(error) => format!("bind failed: {error}"),
            }
        })
    }

    fn current_endpoint(&self) -> Option<Arc<ProviderEndpoint>> {
        self.endpoint
            .lock()
            .expect("provider endpoint lock")
            .clone()
    }

    /// #434: the current endpoint, binding one first if there is none.
    async fn bound_endpoint(&self) -> Result<Arc<ProviderEndpoint>> {
        if let Some(endpoint) = self.current_endpoint() {
            return Ok(endpoint);
        }
        let _gate = self.bind_gate.lock().await;
        if let Some(endpoint) = self.current_endpoint() {
            return Ok(endpoint);
        }
        let generation = self.generation.load(Ordering::SeqCst);
        let fresh = Arc::new(
            ProviderEndpoint::bind(
                (self.endpoint_config)(generation),
                &self.lease_slot,
                &self.allowed_peer,
                &self.close_hook,
            )
            .await?,
        );
        *self.endpoint.lock().expect("provider endpoint lock") = Some(Arc::clone(&fresh));
        Ok(fresh)
    }

    /// Mark [endpoint] retired and shut its router down. Retired: the dispatch
    /// shutdown is a no-op, so this only closes that endpoint — never the
    /// shared store.
    ///
    /// #584: iroh releases the endpoint's UDP sockets only once EVERY clone
    /// of the `Endpoint` is dropped, and `Router::shutdown` waits for the
    /// peer's close acks — which a backgrounded desktop may never send
    /// (observed on Mate60 / Samsung: one leaked v4+v6 socket pair per
    /// transfer round). So: close this endpoint's peer connections up front
    /// (they hold `Connection` handles that keep the endpoint alive) — #729:
    /// only the ones IT accepted, never a replacement endpoint's — bound the
    /// shutdown wait, close the endpoint directly on timeout, and drop the
    /// last references inside the task. Any other lingering holder shows up
    /// in the strong-count warning instead of leaking silently.
    fn retire(&self, endpoint: Arc<ProviderEndpoint>) {
        endpoint.retired.store(true, Ordering::SeqCst);
        endpoint.connections.close_all(b"provider endpoint retired");
        let router = endpoint.router.clone();
        self.retire_pending.fetch_add(1, Ordering::SeqCst);
        let pending = Arc::clone(&self.retire_pending);
        self.runtime.spawn(async move {
            if tokio::time::timeout(ENDPOINT_SHUTDOWN_TIMEOUT, router.shutdown())
                .await
                .is_err()
            {
                tracing::warn!(
                    "#584: provider endpoint shutdown exceeded {ENDPOINT_SHUTDOWN_TIMEOUT:?}; closing it directly"
                );
            }
            // Idempotent after Router::shutdown; covers the timed-out case.
            endpoint.transport.close().await;
            let holders = Arc::strong_count(&endpoint);
            if holders > 1 {
                tracing::warn!(
                    "#584: retired provider endpoint still has {} other holder(s) at drop",
                    holders - 1
                );
            }
            drop(endpoint);
            pending.fetch_sub(1, Ordering::SeqCst);
        });
    }

    /// Returns the current endpoint once it is online (or needs no relay).
    ///
    /// NET-29: an endpoint that stays offline for the whole deadline is
    /// replaced by a freshly bound one BEFORE the failure is returned. The
    /// error keeps the "did not become online" wording the Android caller
    /// classifies as `provider_offline`, and carries the stuck endpoint's
    /// diagnostics.
    ///
    /// #1180 (ADR 2026-12-08-0132): the wait is split into a short probe and
    /// the rest of the same deadline. The already-bound endpoint gets
    /// `online_probe_timeout` first, so a brief flap that reconnects on its own
    /// keeps the endpoint and any in-flight transfer. If it is still offline
    /// after the probe, the endpoint is replaced *early*; the replacement then
    /// gets only `online_timeout - elapsed`, so one serve still waits at most
    /// one deadline. A replacement that comes online inside that remainder
    /// succeeds in this serve. Only if it stays offline too does the NET-29
    /// failure path run (replace, then return the compatible error).
    async fn online_endpoint(&self, stage: &str) -> Result<Arc<ProviderEndpoint>> {
        let mut endpoint = self.bound_endpoint().await?;
        if !endpoint.waits_for_online() {
            return Ok(endpoint);
        }
        let wait_started = tokio::time::Instant::now();
        // `min` keeps the probe inside the deadline. When it equals the
        // deadline there is no budget left to try a replacement, so this is
        // exactly the pre-#1180 single-deadline path.
        let probe_window = self.online_probe_timeout.min(self.online_timeout);
        let probe_enabled = probe_window < self.online_timeout;
        if endpoint.transport.wait_online(probe_window).await {
            return Ok(endpoint);
        }
        if probe_enabled {
            // The current endpoint did not reconnect inside the probe: this is
            // the #1180 case (stuck old endpoint, not a brief flap). Record its
            // diagnostics before retiring it, then swap it right away instead
            // of spending the whole deadline on it.
            let diagnostics = endpoint.online_diagnostics();
            let replaced = self.replace_endpoint(&endpoint).await;
            tracing::warn!(
                "NET-29: Android provider endpoint still offline after the {}ms probe before {stage} ({diagnostics}); {replaced}",
                probe_window.as_millis()
            );
            // `replace_endpoint` keeps the old endpoint when the rebind fails;
            // waiting on whatever is current preserves the contract either way.
            endpoint = self.current_endpoint().unwrap_or(endpoint);
            if !endpoint.waits_for_online() {
                tracing::info!(
                    "NET-29: replacement endpoint is online for {stage} after {}ms of {}ms deadline",
                    wait_started.elapsed().as_millis(),
                    self.online_timeout.as_millis()
                );
                return Ok(endpoint);
            }
            // Only the budget left after the probe (and the rebind) is spent on
            // the replacement: probe + remainder can never exceed one deadline.
            let remaining = self.online_timeout.saturating_sub(wait_started.elapsed());
            if endpoint.transport.wait_online(remaining).await {
                tracing::info!(
                    "NET-29: replacement endpoint came online before {stage} after {}ms of {}ms deadline",
                    wait_started.elapsed().as_millis(),
                    self.online_timeout.as_millis()
                );
                return Ok(endpoint);
            }
        }
        // QA-20 (#570)：记下**实际**等了多久，在换 endpoint（bind 没有上限）之前取值，
        // 写进日志和返回的错误。原先日志里只有配置的 deadline，证明不了「真的只等了一个
        // deadline」；放进错误里，调用方（手机端诊断、测试）每次都拿得到，不依赖日志。
        let waited = wait_started.elapsed();
        let waited_note = format!(
            "waited {}ms of {}ms deadline",
            waited.as_millis(),
            self.online_timeout.as_millis()
        );
        let diagnostics = endpoint.online_diagnostics();
        let replaced = self.replace_endpoint(&endpoint).await;
        tracing::warn!(
            "NET-29: Android provider endpoint not online before {stage} ({waited_note}; {diagnostics}); {replaced}"
        );
        // 前缀「did not become online before {stage}」保持不变：Android 端按它归类为
        // provider_offline（NativeFlowDeliveryPort.kt 用 contains 匹配）。
        Err(TransportError::Io(format!(
            "Android provider endpoint did not become online before {stage} ({waited_note}; {diagnostics}; {replaced})"
        )))
    }

    /// Swap [stuck] for a freshly bound endpoint and retire it. Returns a
    /// diagnostic phrase; a failed bind keeps the old endpoint (the next
    /// failure tries again).
    async fn replace_endpoint(&self, stuck: &Arc<ProviderEndpoint>) -> String {
        let next_generation = self.generation.load(Ordering::SeqCst) + 1;
        let fresh = match ProviderEndpoint::bind(
            (self.endpoint_config)(next_generation),
            &self.lease_slot,
            &self.allowed_peer,
            &self.close_hook,
        )
        .await
        {
            Ok(fresh) => Arc::new(fresh),
            Err(error) => return format!("rebind failed: {error}"),
        };
        let fresh_id = fresh.transport.endpoint().id().fmt_short().to_string();
        {
            let mut current = self.endpoint.lock().expect("provider endpoint lock");
            if !current
                .as_ref()
                .is_some_and(|current| Arc::ptr_eq(current, stuck))
            {
                // Another caller already replaced (or parked) it; keep theirs.
                return "already replaced".to_owned();
            }
            *current = Some(fresh);
            self.generation.store(next_generation, Ordering::SeqCst);
        }
        self.retire(Arc::clone(stuck));
        format!("replaced by endpoint={fresh_id} generation={next_generation}")
    }

    /// BLOB-03 test hook: whether a complete blob is still present in the
    /// provider store (a named tag or an un-released TempTag keeps it there;
    /// periodic GC removes it once the lease's TempTag is dropped).
    pub fn has_blob(&self, hash: [u8; 32]) -> bool {
        self.runtime
            .block_on(self.store.blobs().has(Hash::from_bytes(hash)))
            .unwrap_or(false)
    }

    /// #703 test hook: wait until the store's current metadata write batch has
    /// committed — and with it, the file deletes that batch scheduled.
    ///
    /// `has_blob` can already answer "gone" while the GC delete sits in a write
    /// batch that has not committed yet (iroh-blobs serves reads inside the
    /// open batch, and only removes `.data`/`.obao4` files after the commit).
    /// `sync_db` is a top-level command, so the store's actor handles it only
    /// after that batch has committed and its deletes have run. Call this after
    /// `has_blob` turns false and before asserting anything about the disk.
    pub fn sync_store(&self) -> Result<()> {
        self.runtime
            .block_on(self.store.sync_db())
            .map_err(|error| TransportError::Io(format!("sync Android provider store: {error}")))
    }

    /// Async variant of [`Self::has_blob`], callable from inside a tokio test
    /// runtime (where `has_blob`'s nested `block_on` would panic).
    pub async fn has_blob_async(&self, hash: [u8; 32]) -> bool {
        self.store
            .blobs()
            .has(Hash::from_bytes(hash))
            .await
            .unwrap_or(false)
    }

    async fn register_path_async(&self, declared_hash: [u8; 32], path: &Path) -> Result<String> {
        // BLOB-03: import with `temp_tag` (ephemeral liveness), never a named
        // tag. The TempTag is carried into the active lease and dropped on
        // revoke, so once the lease is released the blob is reclaimable by the
        // store's periodic GC instead of lingering forever under a named tag.
        let tag = self
            .store
            .blobs()
            .add_path(path)
            .temp_tag()
            .await
            .map_err(|error| {
                TransportError::Io(format!("import Android provider path {path:?}: {error}"))
            })?;
        self.activate(declared_hash, tag).await
    }

    async fn register_file_async(&self, declared_hash: [u8; 32], source: File) -> Result<String> {
        // #413 §3: 1 MiB reads (the 4 KiB default was ~2.5x slower).
        let stream = tokio_util::io::ReaderStream::with_capacity(
            tokio::fs::File::from_std(source),
            COPY_READ_BUFFER,
        );
        let tag = self
            .store
            .blobs()
            .add_stream(stream)
            .await
            .temp_tag()
            .await
            .map_err(|error| {
                TransportError::Io(format!("import Android provider descriptor: {error}"))
            })?;
        self.activate(declared_hash, tag).await
    }

    /// Test-only helper to install a bare active handler.
    #[cfg(test)]
    fn install_active_handler_for_test(&self) -> StopAwareBlobsProtocol {
        let handler = StopAwareBlobsProtocol::new(&self.store);
        let old = {
            let mut slot = self.lease_slot.lock().expect("provider lease slot lock");
            let old = slot.active.take();
            if let Some(ref prev) = old {
                prev.handler.disable_accepting();
            }
            slot.lease_gen = slot.lease_gen.wrapping_add(1);
            slot.active = Some(ActiveProvider {
                handler: handler.clone(),
                retained: None,
                served: None,
            });
            old
        };
        if let Some(old) = old {
            old.close_and_drop();
        }
        handler
    }

    async fn activate(&self, declared_hash: [u8; 32], tag: TempTag) -> Result<String> {
        let imported_hash = tag.hash();
        if imported_hash != Hash::from_bytes(declared_hash) {
            return Err(TransportError::Io(
                "Android provider source does not match its declared content hash".into(),
            ));
        }

        let endpoint = self.online_endpoint("ticket registration").await?;
        let fresh_handler = StopAwareBlobsProtocol::new(&self.store);
        let (dropped_retained, unused_handler) = {
            let mut slot = self.lease_slot.lock().expect("provider lease slot lock");
            slot.lease_gen = slot.lease_gen.wrapping_add(1);
            if let Some(active) = slot.active.as_mut() {
                // Legacy `register_*` tests expect the existing ALPN handler to
                // stay alive across serial registrations so cached receiver
                // connections keep working. Production `serve_leased` always
                // swaps in a fresh `StopAwareBlobsProtocol`.
                active.handler.activity.reset();
                let old_retained = active.retained.replace(tag);
                active.served = None;
                (old_retained, Some(fresh_handler))
            } else {
                slot.active = Some(ActiveProvider {
                    handler: fresh_handler,
                    retained: Some(tag),
                    served: None,
                });
                (None, None)
            }
        };
        drop(dropped_retained);
        if let Some(unused) = unused_handler {
            unused.stop_active_fetch();
        }
        Ok(BlobTicket::new(
            endpoint.transport.endpoint().addr(),
            imported_hash,
            BlobFormat::Raw,
        )
        .to_string())
    }

    /// #2476 deterministic test hooks (default: None, zero production overhead).
    #[doc(hidden)]
    pub fn set_after_online_hook_for_test(&self, hook: Option<Arc<dyn Fn() + Send + Sync>>) {
        *self
            .test_hooks
            .after_online
            .lock()
            .expect("after_online hook lock") = hook;
    }

    #[doc(hidden)]
    pub fn set_import_before_lock_hook_for_test(&self, hook: Option<Arc<dyn Fn() + Send + Sync>>) {
        *self
            .test_hooks
            .import_before_lock
            .lock()
            .expect("import_before_lock hook lock") = hook;
    }

    #[doc(hidden)]
    pub fn set_import_after_gate2_hook_for_test(&self, hook: Option<Arc<dyn Fn() + Send + Sync>>) {
        *self
            .test_hooks
            .import_after_gate2
            .lock()
            .expect("import_after_gate2 hook lock") = hook;
    }

    #[doc(hidden)]
    pub fn set_import_before_commit_hook_for_test(
        &self,
        hook: Option<Arc<dyn Fn() + Send + Sync>>,
    ) {
        *self
            .test_hooks
            .import_before_commit
            .lock()
            .expect("import_before_commit hook lock") = hook;
    }

    #[doc(hidden)]
    pub fn set_health_snapshot_before_recheck_hook_for_test(
        &self,
        hook: Option<Arc<dyn Fn() + Send + Sync>>,
    ) {
        *self
            .test_hooks
            .health_snapshot_before_recheck
            .lock()
            .expect("health_snapshot_before_recheck hook lock") = hook;
    }
}

#[cfg(test)]
mod endpoint_ownership_tests {
    use super::*;

    const WAIT: Duration = Duration::from_secs(10);

    fn wait_until(what: &str, mut done: impl FnMut() -> bool) {
        let deadline = Instant::now() + WAIT;
        while !done() {
            assert!(Instant::now() < deadline, "timed out waiting for {what}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    /// #729: two endpoint generations each hold an accepted connection from
    /// the paired peer (constructed deterministically — in production the
    /// replacement's window is tiny: its ticket must reach the desktop
    /// before `retire` runs). Retiring the old generation closes and drops
    /// exactly its own connections (#584: no handle keeps it alive); the new
    /// generation's connection stays open and still counts for the lease.
    #[test]
    fn retiring_an_endpoint_closes_only_the_connections_it_accepted() {
        let dir = tempfile::tempdir().unwrap();
        let provider = BlobsProvider::new_loopback(dir.path()).unwrap();
        // A lease handler must be installed, or dispatch closes every
        // connection as "provider revoked" and the test proves nothing.
        provider
            .runtime
            .block_on(async { provider.install_active_handler_for_test() });
        let old = provider
            .runtime
            .block_on(provider.bound_endpoint())
            .unwrap();
        let fresh = Arc::new(
            provider
                .runtime
                .block_on(ProviderEndpoint::bind(
                    TransportConfig::loopback(vec![ALPN_BLOBS.to_owned()]),
                    &provider.lease_slot,
                    &provider.allowed_peer,
                    &provider.close_hook,
                ))
                .unwrap(),
        );

        let peer_runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .unwrap();
        let peer = peer_runtime
            .block_on(IrohTransport::bind(TransportConfig::loopback(vec![
                ALPN_BLOBS.to_owned(),
            ])))
            .unwrap();
        provider.set_allowed_peer(Some(peer.node_id()));
        let dial = |endpoint: &ProviderEndpoint| {
            peer_runtime
                .block_on(
                    peer.endpoint()
                        .connect(endpoint.transport.endpoint().addr(), ALPN_BLOBS.as_bytes()),
                )
                .unwrap()
        };
        let to_old = dial(&old);
        let to_fresh = dial(&fresh);
        wait_until("both endpoints to register their connection", || {
            old.connections.len() == 1 && fresh.connections.len() == 1
        });

        provider.retire(Arc::clone(&old));
        // Snapshot right after retire, asserted last so the behavioural checks
        // below report first.
        let old_handles_after_retire = old.connections.len();

        let closed =
            peer_runtime.block_on(async { tokio::time::timeout(WAIT, to_old.closed()).await });
        assert!(
            closed.is_ok(),
            "the retired endpoint's own connection was not closed"
        );

        // Give a wrongly sent close frame time to arrive before judging.
        std::thread::sleep(Duration::from_millis(300));
        assert_eq!(
            to_fresh.close_reason(),
            None,
            "#729: retiring the old endpoint closed the replacement's connection"
        );
        assert_eq!(fresh.connections.len(), 1);
        assert!(matches!(
            provider.transfer_status(),
            ActiveTransferStatus::InProgress {
                connected: true,
                ..
            }
        ));
        assert_eq!(
            old_handles_after_retire, 0,
            "#584: retire must drop the retired endpoint's connection handles"
        );

        to_fresh.close(0u32.into(), b"test done");
        peer_runtime.block_on(peer.close());
    }

    /// TC-CORE-008: an already-cloned old `StopAwareBlobsProtocol` handler MUST
    /// refuse incoming connections immediately once a slot switch or `stop_lease`
    /// flips `accepting = false` synchronously inside `lease_slot`.
    #[test]
    fn tc_core_008_cloned_old_handler_refuses_incoming_immediately_after_slot_switch() {
        let dir = tempfile::tempdir().unwrap();
        let provider = BlobsProvider::new_loopback(dir.path()).unwrap();
        let cloned_old = provider
            .runtime
            .block_on(async { provider.install_active_handler_for_test() });

        // Bind a dedicated loopback endpoint directly wired to `cloned_old` so we
        // test the already-cloned handler after the slot has switched away from it.
        let peer_runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .unwrap();
        let (server_transport, server_router, client) = peer_runtime.block_on(async {
            let server = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
                .await
                .unwrap();
            let router = Router::builder(server.endpoint().clone())
                .accept(ALPN_BLOBS.as_bytes(), cloned_old.clone())
                .spawn();
            let client = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
                .await
                .unwrap();
            (server, router, client)
        });

        // Switch the provider's slot to a brand-new handler: this MUST flip
        // `cloned_old.accepting = false` synchronously under `lease_slot`.
        let _new_handler = provider
            .runtime
            .block_on(async { provider.install_active_handler_for_test() });
        assert!(
            !cloned_old.accepting.load(Ordering::SeqCst),
            "slot switch must synchronously disable accepting on the replaced handler"
        );

        let close_reason = peer_runtime.block_on(async {
            let conn = client
                .endpoint()
                .connect(server_transport.endpoint().addr(), ALPN_BLOBS.as_bytes())
                .await
                .unwrap();
            tokio::time::timeout(WAIT, conn.closed())
                .await
                .expect("old handler must close incoming connection immediately")
        });
        assert!(
            matches!(
                close_reason,
                iroh::endpoint::ConnectionError::ApplicationClosed(ref frame)
                    if frame.error_code.into_inner() == 0 && frame.reason.as_ref() == b"provider revoked"
            ),
            "expected immediate provider revoked close from disabled old handler, got {close_reason:?}"
        );

        peer_runtime.block_on(async {
            let _ = server_router.shutdown().await;
            client.close().await;
            server_transport.close().await;
        });
    }
}

#[cfg(test)]
mod net29_tests {
    use super::*;
    use std::fs::File;
    use std::time::Duration;

    /// NET-29: an endpoint whose only relay is a closed local port — iroh's
    /// `online()` can never resolve, exactly like the provider endpoint in
    /// the #467 captures that never got a home relay connected. Minimal
    /// preset: no n0 address lookup, so this stays fully offline.
    fn never_online() -> TransportConfig {
        TransportConfig {
            relay_urls: vec!["http://127.0.0.1:1".into()],
            ..TransportConfig::loopback(vec![ALPN_BLOBS.into()])
        }
    }

    const NET29_ONLINE_TIMEOUT: Duration = Duration::from_millis(400);

    fn photo_bytes(len: usize, seed: u64) -> Vec<u8> {
        let mut x = 0x9E37_79B9_7F4A_7C15u64 ^ seed;
        (0..len)
            .map(|_| {
                x ^= x << 13;
                x ^= x >> 7;
                x ^= x << 17;
                x as u8
            })
            .collect()
    }

    /// NET-29: an endpoint that stays offline is replaced on EVERY failed
    /// serve — every attempt gets a fresh endpoint instead of the same stuck
    /// one, and one serve waits one deadline (no widened wait inside one
    /// serve).
    ///
    /// QA-20 (#570) 原先在 `tests/media_import.rs` 用墙钟量这条：Windows
    /// runner 争用时量到过 1.57s（#1730 的 1582ms），而受控实验里
    /// `wait_online` 内部一直只等 400–444ms——定时器只保证「不早于 deadline
    /// 唤醒」，CPU 被抢占时回调迟到多久都合法，于是墙钟上界量的是机器忙不忙，
    /// 不是产品等了几次。这里改成在 tokio 的虚拟时钟上量（#1758）：时钟只在
    /// 定时器到期时前进，调度延迟影响不到它，于是「虚拟时间正好前进一个
    /// deadline」真的只证明「等了一个 deadline、没等第二个」。产品逻辑一行未改。
    ///
    /// 两个落点决定了用例放在本模块而不是 `tests/media_import.rs`：
    /// - `time::pause()` 只对 current_thread runtime 生效，provider 自己的
    ///   runtime 是 multi_thread（`BlobsProvider::build`），停不了；
    /// - 但 `wait_online` 的 `tokio::time::timeout` 认的是**当前任务所在的**
    ///   runtime。所以测试自建一个暂停的 current_thread runtime，在它上面 await
    ///   整个 `serve_async`（`serve` 的同步外壳只是 block_on 它），定时器就落在
    ///   虚拟时钟上；`serve_async` 里若多等一次 deadline（重试），虚拟时间会走
    ///   两个 deadline，这里立刻红。
    #[test]
    fn a_persistently_offline_provider_replaces_its_endpoint_on_each_failed_serve() {
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("photo.jpg");
        std::fs::write(&source, photo_bytes(20 * 1024, 30)).unwrap();
        let provider = BlobsProvider::with_endpoint_factory(
            dir.path(),
            |_| never_online(),
            NET29_ONLINE_TIMEOUT,
        )
        .unwrap();
        let import = provider
            .import_media(None, File::open(&source).unwrap())
            .unwrap();
        let virtual_clock = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .start_paused(true)
            .build()
            .unwrap();

        let mut seen = vec![provider.endpoint_node_id().expect("bind provider endpoint")];
        for attempt in 1..=3u64 {
            // These two sync calls enter the provider's own runtime; keep them
            // outside `block_on` (a runtime cannot be entered from inside one).
            let (error, waited) = virtual_clock.block_on(async {
                let started = tokio::time::Instant::now();
                let error = provider
                    .serve_async(Hash::from_bytes(import.hash))
                    .await
                    .unwrap_err()
                    .to_string();
                (error, tokio::time::Instant::now() - started)
            });
            assert!(error.contains("did not become online"), "{error}");
            let deadline_ms = NET29_ONLINE_TIMEOUT.as_millis();
            assert!(
                error.contains(&format!("ms of {deadline_ms}ms deadline")),
                "the configured deadline must be the one used: {error}"
            );
            assert_eq!(
                waited, NET29_ONLINE_TIMEOUT,
                "one serve waits exactly one deadline"
            );
            assert_eq!(provider.endpoint_generation(), attempt);
            let id = provider.endpoint_node_id().expect("bind provider endpoint");
            assert!(
                !seen.contains(&id),
                "attempt {attempt} reused a stuck endpoint"
            );
            seen.push(id);
        }
        assert!(provider.is_held(import.hash));
    }

    /// #1180: production-shaped probe and deadline. The virtual clock makes
    /// 3 s / 15 s exact without a real sleep.
    const NET29_PROBE: Duration = Duration::from_secs(3);
    const NET29_FULL_DEADLINE: Duration = Duration::from_secs(15);

    /// #1180 RED→GREEN: the bound endpoint is still offline after the short
    /// probe, so it is replaced early; the replacement comes online and THIS
    /// serve succeeds inside the one 15 s budget. Before the fix the same
    /// serve spent the full deadline on the stuck endpoint and failed.
    #[test]
    fn a_stuck_endpoint_is_replaced_after_the_probe_and_the_replacement_serves() {
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("photo.jpg");
        std::fs::write(&source, photo_bytes(20 * 1024, 1180)).unwrap();
        let provider = BlobsProvider::with_endpoint_factory_and_probe(
            dir.path(),
            |generation| match generation {
                0 => never_online(),
                _ => TransportConfig::loopback(vec![ALPN_BLOBS.into()]),
            },
            NET29_FULL_DEADLINE,
            NET29_PROBE,
        )
        .unwrap();
        let import = provider
            .import_media(None, File::open(&source).unwrap())
            .unwrap();
        let stuck = provider.endpoint_node_id().expect("bind provider endpoint");
        let virtual_clock = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .start_paused(true)
            .build()
            .unwrap();

        let (ticket, waited) = virtual_clock.block_on(async {
            let started = tokio::time::Instant::now();
            let ticket = provider
                .serve_async(Hash::from_bytes(import.hash))
                .await
                .expect("the replacement endpoint must serve inside the deadline");
            (ticket, tokio::time::Instant::now() - started)
        });

        assert!(!ticket.is_empty());
        assert_eq!(
            waited, NET29_PROBE,
            "the stuck endpoint must be replaced after exactly the probe window"
        );
        assert_eq!(provider.endpoint_generation(), 1);
        assert_ne!(
            provider.endpoint_node_id().expect("bind provider endpoint"),
            stuck,
            "the served ticket must come from the replacement endpoint"
        );
    }

    /// #1180 counter-proof for the budget: when the endpoint AND its
    /// replacement stay offline, the serve still fails after exactly ONE
    /// `online_timeout` (probe + remaining), never probe + a full deadline.
    /// The error wording stays the NET-29 one the Android caller classifies.
    #[test]
    fn persistently_offline_old_and_new_endpoints_fail_within_one_deadline() {
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("photo.jpg");
        std::fs::write(&source, photo_bytes(20 * 1024, 1181)).unwrap();
        let provider = BlobsProvider::with_endpoint_factory_and_probe(
            dir.path(),
            |_| never_online(),
            NET29_FULL_DEADLINE,
            NET29_PROBE,
        )
        .unwrap();
        let import = provider
            .import_media(None, File::open(&source).unwrap())
            .unwrap();
        let virtual_clock = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .start_paused(true)
            .build()
            .unwrap();

        let (error, waited) = virtual_clock.block_on(async {
            let started = tokio::time::Instant::now();
            let error = provider
                .serve_async(Hash::from_bytes(import.hash))
                .await
                .unwrap_err()
                .to_string();
            (error, tokio::time::Instant::now() - started)
        });

        assert!(
            error.contains("did not become online before serving"),
            "{error}"
        );
        assert!(
            error.contains(&format!(
                "ms of {}ms deadline",
                NET29_FULL_DEADLINE.as_millis()
            )),
            "the configured deadline must be the one used: {error}"
        );
        assert!(
            error.contains("homeRelay=["),
            "diagnostics missing: {error}"
        );
        assert_eq!(
            waited, NET29_FULL_DEADLINE,
            "probe plus the replacement wait must not exceed one deadline"
        );
        // NET-29 still leaves a fresh endpoint behind for the next serve:
        // initial bind → early replacement → final failure replacement.
        assert_eq!(provider.endpoint_generation(), 2);
        assert!(provider.is_held(import.hash));
    }
}

// ------------------------------------------------------------------ #413 媒体导入

/// Sources at or below this size are inlined by the store whatever the import
/// mode (`Options::new` default `max_data_inlined`), so referencing buys
/// nothing.
const INLINE_MAX_BYTES: u64 = 16 * 1024;

/// #413 §3: read buffer of the copy fallback.
const COPY_READ_BUFFER: usize = 1 << 20;

/// How many leading bytes the reference check compares between the
/// descriptor and the path. Location redaction rewrites EXIF, which lives in
/// the file header, so a divergence between the two views shows up here.
const HEAD_COMPARE_BYTES: usize = 64 * 1024;

/// Why an import did not reference the original. Reported to the caller —
/// the fallback is correct but costs a full copy, so it must be visible.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImportFallback {
    /// The caller has no filesystem path (API 29, or MediaStore has none).
    NoPath,
    /// At or below [`INLINE_MAX_BYTES`]: the store inlines it anyway.
    Small,
    /// Crash amnesia (#1821): the persistent store holds this hash but this
    /// process has no `stored` record for it — a previous process imported it
    /// and died before releasing. Copying would turn the transfer cache into a
    /// second copy of the source, so the import fails instead.
    AlreadyInStore,
    /// #1821: this process already references the hash through a different
    /// path. iroh-blobs 0.103 merges External paths and reopens only the
    /// sorted-first one, so dropping the earlier path would poison this
    /// content; the import copies so that content survives that deletion.
    SharedReference,
    /// The path does not name the descriptor's file (device / inode / size
    /// differ), or cannot be stat'ed.
    IdentityMismatch,
    /// Same file, but the leading bytes read through the path differ from
    /// the descriptor's (e.g. location redaction applied to only one view).
    HeadMismatch,
    /// iroh-blobs refused the reference import.
    ReferenceFailed,
    /// The file changed while its outboard was computed.
    ChangedDuringImport,
}

impl ImportFallback {
    pub fn as_str(self) -> &'static str {
        match self {
            ImportFallback::NoPath => "no_path",
            ImportFallback::Small => "small",
            ImportFallback::AlreadyInStore => "already_in_store",
            ImportFallback::SharedReference => "shared_reference",
            ImportFallback::IdentityMismatch => "identity_mismatch",
            ImportFallback::HeadMismatch => "head_mismatch",
            ImportFallback::ReferenceFailed => "reference_failed",
            ImportFallback::ChangedDuringImport => "changed_during_import",
        }
    }
}

/// Result of [`BlobsProvider::import_media_with_epoch`]. The import is held
/// (kept alive against GC) until [`BlobsProvider::release_import`] (or
/// [`BlobsProvider::revoke`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MediaImport {
    pub hash: [u8; 32],
    pub size: u64,
    /// #2476: unique per-import handle id within this provider instance.
    pub import_id: u64,
    /// #2476: the revoke epoch this import belongs to.
    pub revoke_epoch: u64,
    /// The store references the original file instead of holding a copy.
    pub by_reference: bool,
    /// Set whenever `by_reference` is false.
    pub fallback: Option<ImportFallback>,
    /// Diagnostics for the fallback (e.g. both identity tuples).
    pub detail: Option<String>,
}

/// #2476: errors returned by [`BlobsProvider::import_media_with_epoch`].
#[derive(Debug, thiserror::Error)]
pub enum ImportError {
    #[error("reference rejected: {0:?}")]
    ReferenceRejected(ImportFallback),
    /// The caller's `expected_epoch` no longer matches `ImportsTable::revoke_epoch`.
    #[error("import epoch revoked (expected {expected}, current {current})")]
    RevokedEpoch { expected: u64, current: u64 },
    #[error(transparent)]
    Transport(#[from] TransportError),
}

/// A referenced original could not be verified. Only confirmed absence may
/// be treated as deletion; access failures must leave the item retryable.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SourceFault {
    /// The original was deleted or moved.
    Missing,
    /// Permission, device or other I/O error while checking the original.
    Unavailable,
    /// Still there, but size / mtime / file identity differ from the import.
    Changed,
}

impl SourceFault {
    fn from_metadata_error(error: &std::io::Error) -> Self {
        match error.kind() {
            std::io::ErrorKind::NotFound => Self::Missing,
            _ => Self::Unavailable,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            SourceFault::Missing => "missing",
            SourceFault::Unavailable => "unavailable",
            SourceFault::Changed => "changed",
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum ServeError {
    /// Serve is only possible for a held import; `has()` is not evidence
    /// (it stays true for an External entry whose file is gone).
    #[error("content {0} is not imported; import it before serving")]
    NotImported(String),
    #[error("referenced source {}", .0.as_str())]
    Source(SourceFault),
    /// #2476: the caller's `expected_epoch` no longer matches `ImportsTable::revoke_epoch`.
    #[error("serve epoch revoked (expected {expected}, current {current})")]
    RevokedEpoch { expected: u64, current: u64 },
    /// #2476: the pre-claimed `reservation_id` was cancelled or superseded by a newer serve.
    #[error("serve reservation {reservation_id} is stale")]
    ReservationStale { reservation_id: u64 },
    #[error(transparent)]
    Transport(#[from] TransportError),
}

/// Snapshot of a referenced original at import time.
#[derive(Debug, Clone)]
struct SourceWatch {
    path: PathBuf,
    len: u64,
    modified: Option<SystemTime>,
    file_id: Option<FileIdentity>,
}

impl SourceWatch {
    fn of(path: &Path, meta: &Metadata) -> Self {
        Self {
            path: path.to_owned(),
            len: meta.len(),
            modified: meta.modified().ok(),
            file_id: file_id(meta),
        }
    }

    fn check(&self) -> Option<SourceFault> {
        match std::fs::metadata(&self.path) {
            Err(error) => Some(SourceFault::from_metadata_error(&error)),
            Ok(meta) => (meta.len() != self.len
                || meta.modified().ok() != self.modified
                || file_id(&meta) != self.file_id)
                .then_some(SourceFault::Changed),
        }
    }
}

fn describe(meta: &Metadata) -> String {
    match file_id(meta) {
        Some(id) => format!(
            "dev={} ino={} size={} mtime={}.{:09} file={}",
            id.dev,
            id.ino,
            id.len,
            id.mtime_sec,
            id.mtime_nsec,
            meta.is_file()
        ),
        None => format!("size={} file={}", meta.len(), meta.is_file()),
    }
}

/// What `stat` says about one file. Only the phone binding build (`mobile-ffi`) reads it;
/// every other build has no identity and therefore always copies.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct FileIdentity {
    dev: u64,
    ino: u64,
    len: u64,
    mtime_sec: i64,
    mtime_nsec: i64,
}

#[cfg(feature = "mobile-ffi")]
fn file_id(meta: &Metadata) -> Option<FileIdentity> {
    use std::os::unix::fs::MetadataExt;
    Some(FileIdentity {
        dev: meta.dev(),
        ino: meta.ino(),
        len: meta.len(),
        mtime_sec: meta.mtime(),
        mtime_nsec: meta.mtime_nsec(),
    })
}

#[cfg(not(feature = "mobile-ffi"))]
fn file_id(_meta: &Metadata) -> Option<FileIdentity> {
    None
}

/// Whether the descriptor's file and the path's file are the same file.
///
/// On Android 11+ `_data` goes through the FUSE mount while the
/// ContentResolver descriptor points at the lower filesystem: `st_dev`
/// always differs (emulator API 35: fd dev=65068, path dev=83) while inode,
/// size and mtime match. So `st_dev` is not compared; inode + size + mtime
/// (with nanoseconds) must all match. The 64 KiB head comparison afterwards
/// and iroh's per-leaf validation while serving remain the content guards.
fn same_file(fd: &FileIdentity, path: &FileIdentity) -> bool {
    fd.ino == path.ino
        && fd.len == path.len
        && fd.mtime_sec == path.mtime_sec
        && fd.mtime_nsec == path.mtime_nsec
}

struct HeldImport {
    _tag: TempTag,
    watch: Option<SourceWatch>,
}

/// Where this process last put a hash's data. A hash imported by copy is
/// owned (owned data wins every later merge); a referenced hash remembers
/// its paths, because a later reference import from another path would be
/// merged behind the sorted-first one.
#[derive(Debug, Clone, PartialEq, Eq)]
enum StoredAs {
    Owned,
    External { path: PathBuf, len: u64 },
}

type Fallback = (ImportFallback, Option<String>);

/// 回收目录前缀：`iroh-blobs-provider-retired-<pid>-<纳秒>`。
const RETIRED_PROVIDER_PREFIX: &str = "iroh-blobs-provider-retired-";

/// #1821：把上一进程的 provider store 整个 rename 进同级回收目录，O(1)、
/// 与目录里有多少数据无关。
///
/// 必须在 `FsStore::load_with_opts` 之前：store 一旦打开，目录就归 iroh 管，
/// 而 iroh-blobs 0.103.1 没有公开的一次性 GC（`store::gc` 是 crate 私有）。
/// 与 daemon 的 `retire_blob_store`（`crates/daemon/src/inbox.rs`）同一模式。
///
/// 退役失败显式失败：回落成打开旧 store，会让「进程内 `stored` 为空」变成
/// `AlreadyInStore` 的整份复制，占盘破 1x。
fn retire_provider_store(root: &Path) -> Result<()> {
    let meta = match std::fs::symlink_metadata(root) {
        Ok(meta) => meta,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => {
            return Err(TransportError::Io(format!(
                "stat provider store {root:?}: {error}"
            )))
        }
    };
    if !meta.is_dir() {
        return Err(TransportError::Io(format!(
            "provider store {root:?} is not a directory"
        )));
    }
    let parent = root
        .parent()
        .ok_or_else(|| TransportError::Io(format!("provider store {root:?} has no parent")))?;
    let nanos = SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let retired = parent.join(format!(
        "{RETIRED_PROVIDER_PREFIX}{}-{nanos}",
        std::process::id()
    ));
    std::fs::rename(root, &retired).map_err(|error| {
        TransportError::Io(format!(
            "retire provider store {root:?} -> {retired:?}: {error}"
        ))
    })?;
    tracing::info!("retired provider store left by a previous process");
    Ok(())
}

/// 删掉 [parent] 下所有回收目录（含本次刚退役的）。best-effort：删不掉的
/// 留给下次启动的清扫，不能挡住 provider 起来。
fn sweep_retired_provider_stores(parent: &Path) {
    let Ok(entries) = std::fs::read_dir(parent) else {
        return;
    };
    let mut removed = 0u64;
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let Some((pid, nanos)) = name
            .strip_prefix(RETIRED_PROVIDER_PREFIX)
            .and_then(|rest| rest.split_once('-'))
        else {
            continue;
        };
        if pid.is_empty()
            || nanos.is_empty()
            || !pid.bytes().all(|b| b.is_ascii_digit())
            || !nanos.bytes().all(|b| b.is_ascii_digit())
        {
            continue;
        }
        if !entry.file_type().is_ok_and(|kind| kind.is_dir()) {
            continue;
        }
        match std::fs::remove_dir_all(entry.path()) {
            Ok(()) => removed += 1,
            Err(error) => tracing::warn!(
                "could not remove retired provider store ({error}); the next start retries"
            ),
        }
    }
    if removed > 0 {
        tracing::info!("removed {removed} retired provider store(s)");
    }
}

fn read_head(file: &mut File, len: usize) -> std::io::Result<Vec<u8>> {
    let mut head = vec![0u8; len];
    file.seek(SeekFrom::Start(0))?;
    file.read_exact(&mut head)?;
    Ok(head)
}

impl BlobsProvider {
    /// #413 §3 / #2476: import one original fenced by [expected_epoch],
    /// referencing it in place when [data_path] provably names the same file
    /// as [source] (the opened descriptor), and copying from [source]
    /// otherwise unless `reference_only` permits only inline data. Enforces three epoch checkpoints:
    /// 1. Before waiting on `import_lock` (and FFI checks before open/dup);
    /// 2. Immediately after acquiring `import_lock` (also allocating a unique `import_id`);
    /// 3. Right before inserting into `self.imports` (dropping `TempTag` outside the lock on mismatch).
    pub fn import_media_with_epoch(
        &self,
        data_path: Option<&Path>,
        source: File,
        expected_epoch: u64,
        reference_only: bool,
    ) -> std::result::Result<MediaImport, ImportError> {
        // Gate 1: reject stale callers before queuing on `import_lock`.
        self.check_revoke_epoch(expected_epoch)?;
        if let Some(hook) = self.test_hooks.import_before_lock() {
            hook();
        }
        let _serial = self.import_lock.lock().expect("media import lock");
        // Gate 2: re-check after acquiring `import_lock` and allocate unique `import_id`.
        let import_id = {
            let mut imports = self.imports.lock().expect("held imports lock");
            if imports.revoke_epoch != expected_epoch {
                return Err(ImportError::RevokedEpoch {
                    expected: expected_epoch,
                    current: imports.revoke_epoch,
                });
            }
            imports.allocate_id()
        };
        if let Some(hook) = self.test_hooks.import_after_gate2() {
            hook();
        }
        self.runtime.block_on(self.import_media_async(
            data_path,
            source,
            import_id,
            expected_epoch,
            reference_only,
        ))
    }

    /// Legacy test convenience wrapper using the current revoke epoch.
    /// Production FFI paths must always pass the caller-bound `expected_epoch`
    /// via [`Self::import_media_with_epoch`].
    pub fn import_media(&self, data_path: Option<&Path>, source: File) -> Result<MediaImport> {
        let expected_epoch = self.current_revoke_epoch();
        self.import_media_with_epoch(data_path, source, expected_epoch, false)
            .map_err(|error| match error {
                ImportError::RevokedEpoch { expected, current } => TransportError::Io(format!(
                    "import epoch revoked (expected {expected}, current {current})"
                )),
                ImportError::ReferenceRejected(reason) => {
                    TransportError::Io(reason.as_str().to_owned())
                }
                ImportError::Transport(err) => err,
            })
    }

    async fn import_media_async(
        &self,
        data_path: Option<&Path>,
        mut source: File,
        import_id: u64,
        expected_epoch: u64,
        reference_only: bool,
    ) -> std::result::Result<MediaImport, ImportError> {
        let fd_meta = source.metadata().map_err(|error| {
            TransportError::Io(format!("stat Android source descriptor: {error}"))
        })?;
        let plan = match data_path {
            None => Err((ImportFallback::NoPath, None)),
            Some(path) => reference_plan(path, &fd_meta, &mut source),
        };
        self.import_with_plan(plan, source, import_id, expected_epoch, reference_only)
            .await
    }

    async fn import_with_plan(
        &self,
        plan: std::result::Result<SourceWatch, Fallback>,
        source: File,
        import_id: u64,
        expected_epoch: u64,
        reference_only: bool,
    ) -> std::result::Result<MediaImport, ImportError> {
        let (fallback, keep) = match plan {
            Ok(watch) => match self
                .import_by_reference(watch, import_id, expected_epoch, reference_only)
                .await
            {
                Ok(done) => return Ok(done),
                Err(ReferenceImportErr::Revoked(err)) => return Err(err),
                Err(ReferenceImportErr::Fallback(failed)) => failed,
            },
            Err(fallback) => (fallback, None),
        };
        if reference_only && fallback.0 != ImportFallback::Small {
            drop(keep);
            return Err(ImportError::ReferenceRejected(fallback.0));
        }
        if fallback.0 == ImportFallback::AlreadyInStore {
            // #1821: the store holds this content from a previous process and
            // this one has no reference to it. Copying would make the transfer
            // cache a second copy of the source; fail this item instead.
            drop(keep);
            return Err(ImportError::Transport(TransportError::Io(
                "import refused: already_in_store without a live reference (crash-resume state)"
                    .to_owned(),
            )));
        }
        let inline_only = reference_only && fallback.0 == ImportFallback::Small;
        let done = self
            .import_by_copy(source, fallback, import_id, expected_epoch, inline_only)
            .await;
        // A reference entry kept alive until its owned copy replaced it.
        drop(keep);
        done
    }

    async fn commit_import(
        &self,
        hash: Hash,
        import_id: u64,
        expected_epoch: u64,
        tag: TempTag,
        watch: Option<SourceWatch>,
    ) -> std::result::Result<(), ImportError> {
        if let Some(hook) = self.test_hooks.import_before_commit() {
            let _ = tokio::task::spawn_blocking(move || hook()).await;
        }
        // Gate 3: verify epoch immediately before inserting into `self.imports`.
        let held = HeldImport { _tag: tag, watch };
        let rejected = {
            let mut imports = self.imports.lock().expect("held imports lock");
            if imports.revoke_epoch != expected_epoch {
                Some((imports.revoke_epoch, held))
            } else {
                imports.insert(hash, import_id, held);
                None
            }
        };
        if let Some((current, dropped_held)) = rejected {
            // Drop `HeldImport` / `TempTag` outside the lock.
            drop(dropped_held);
            return Err(ImportError::RevokedEpoch {
                expected: expected_epoch,
                current,
            });
        }
        Ok(())
    }

    async fn import_by_reference(
        &self,
        watch: SourceWatch,
        import_id: u64,
        expected_epoch: u64,
        reference_only: bool,
    ) -> std::result::Result<MediaImport, ReferenceImportErr> {
        let before: HashSet<Hash> = match self.store.blobs().list().hashes().await {
            Ok(hashes) => hashes.into_iter().collect(),
            Err(error) => {
                return Err(ReferenceImportErr::Fallback((
                    (
                        ImportFallback::ReferenceFailed,
                        Some(format!("list store: {error}")),
                    ),
                    None,
                )))
            }
        };
        // TryReference merges external paths before returning the hash. A rejected
        // sorted-first path must not become the backing file of a live reference.
        // Only a different path with the same size can collide; normally one pass.
        #[cfg(feature = "mobile-ffi")]
        if reference_only {
            let candidates: HashSet<_> = {
                let stored = self.stored.lock().expect("stored locations lock");
                before.iter().copied().filter(|hash| matches!(stored.get(hash),
                    Some(StoredAs::External { path, len }) if *len == watch.len && *path != watch.path
                )).collect()
            };
            if !candidates.is_empty() {
                let mut hasher = blake3::Hasher::new();
                let read = File::open(&watch.path)
                    .and_then(|file| std::io::copy(&mut file.take(watch.len), &mut hasher));
                let reason = if watch.check().is_some() {
                    Some(ImportFallback::ChangedDuringImport)
                } else if !matches!(read, Ok(n) if n == watch.len) {
                    Some(ImportFallback::ReferenceFailed)
                } else if candidates.contains(&Hash::from_bytes(*hasher.finalize().as_bytes())) {
                    Some(ImportFallback::SharedReference)
                } else {
                    None
                };
                if let Some(reason) = reason {
                    return Err(ReferenceImportErr::Fallback(((reason, None), None)));
                }
            }
        }
        #[cfg(not(feature = "mobile-ffi"))]
        let _ = reference_only;
        let tag = match self
            .store
            .blobs()
            .add_path_with_opts(AddPathOptions {
                path: watch.path.clone(),
                mode: ImportMode::TryReference,
                format: BlobFormat::Raw,
            })
            .temp_tag()
            .await
        {
            Ok(tag) => tag,
            Err(error) => {
                return Err(ReferenceImportErr::Fallback((
                    (ImportFallback::ReferenceFailed, Some(error.to_string())),
                    None,
                )))
            }
        };
        let hash = tag.hash();
        {
            let mut stored = self.stored.lock().expect("stored locations lock");
            let only_this_path = StoredAs::External {
                path: watch.path.clone(),
                len: watch.len,
            };
            let safe = !before.contains(&hash)
                || matches!(stored.get(&hash), Some(StoredAs::Owned))
                || stored.get(&hash) == Some(&only_this_path);
            if !safe {
                // #1821: two different causes share this branch. No `stored`
                // record means a previous process left the hash behind (crash
                // amnesia) — never copy for that. A record for another path is
                // the shared-reference case, which keeps its copy.
                let fallback = if stored.contains_key(&hash) {
                    ImportFallback::SharedReference
                } else {
                    ImportFallback::AlreadyInStore
                };
                let detail = format!("{} already stored as {:?}", hash, stored.get(&hash));
                return Err(ReferenceImportErr::Fallback((
                    (fallback, Some(detail)),
                    Some(tag),
                )));
            }
            if !before.contains(&hash) {
                stored.insert(hash, only_this_path);
            }
        }
        if let Some(fault) = watch.check() {
            let detail = format!("source {} during import", fault.as_str());
            return Err(ReferenceImportErr::Fallback((
                (ImportFallback::ChangedDuringImport, Some(detail)),
                Some(tag),
            )));
        }
        let size = watch.len;
        self.commit_import(hash, import_id, expected_epoch, tag, Some(watch))
            .await
            .map_err(ReferenceImportErr::Revoked)?;
        Ok(MediaImport {
            hash: *hash.as_bytes(),
            size,
            import_id,
            revoke_epoch: expected_epoch,
            by_reference: true,
            fallback: None,
            detail: None,
        })
    }

    async fn import_by_copy(
        &self,
        mut source: File,
        fallback: Fallback,
        import_id: u64,
        expected_epoch: u64,
        inline_only: bool,
    ) -> std::result::Result<MediaImport, ImportError> {
        // The reference check may have read the head; a pipe cannot seek and
        // was never read.
        let _ = source.seek(SeekFrom::Start(0));
        let blobs = self.store.blobs();
        let add = if inline_only {
            // A recording can grow past the inline threshold after stat. Never
            // feed an unbounded stream to the store, even for an inline plan.
            let mut bytes = Vec::new();
            source
                .take(INLINE_MAX_BYTES + 1)
                .read_to_end(&mut bytes)
                .map_err(|_| ImportError::ReferenceRejected(ImportFallback::ReferenceFailed))?;
            if bytes.len() as u64 > INLINE_MAX_BYTES {
                return Err(ImportError::ReferenceRejected(
                    ImportFallback::ChangedDuringImport,
                ));
            }
            blobs.add_bytes(bytes)
        } else {
            blobs
                .add_stream(tokio_util::io::ReaderStream::with_capacity(
                    tokio::fs::File::from_std(source),
                    COPY_READ_BUFFER,
                ))
                .await
        };
        let tag = add.temp_tag().await.map_err(|error| {
            TransportError::Io(format!("copy Android source descriptor: {error}"))
        })?;
        let hash = tag.hash();
        let size = match self.store.blobs().status(hash).await {
            Ok(BlobStatus::Complete { size }) => size,
            Ok(other) => {
                return Err(ImportError::Transport(TransportError::Io(format!(
                    "copied source {hash} is not complete: {other:?}"
                ))))
            }
            Err(error) => {
                return Err(ImportError::Transport(TransportError::Io(format!(
                    "status of copied source {hash}: {error}"
                ))))
            }
        };
        self.stored
            .lock()
            .expect("stored locations lock")
            .insert(hash, StoredAs::Owned);
        self.commit_import(hash, import_id, expected_epoch, tag, None)
            .await?;
        Ok(MediaImport {
            hash: *hash.as_bytes(),
            size,
            import_id,
            revoke_epoch: expected_epoch,
            by_reference: false,
            fallback: Some(fallback.0),
            detail: fallback.1,
        })
    }

    /// #2476: serve an exact held `(content_hash, import_id)` fenced by
    /// `expected_epoch` and a pre-claimed `reservation_id`.
    /// - Fast-checks epoch, reservation, and import presence before awaiting `online_endpoint`;
    /// - Performs the final source health probe AFTER `online_endpoint().await`;
    /// - Re-checks reservation, epoch, and import presence under `imports -> lease_slot`
    ///   BEFORE disabling the active handler;
    /// - Installs a fresh `StopAwareBlobsProtocol`, synchronously disables the replaced
    ///   handler's `accepting` flag under `lease_slot`, and closes old connections outside locks.
    pub fn serve_leased(
        &self,
        content_hash: [u8; 32],
        import_id: u64,
        expected_epoch: u64,
        reservation_id: u64,
    ) -> std::result::Result<ServedLease, ServeError> {
        self.runtime.block_on(self.serve_leased_async(
            Hash::from_bytes(content_hash),
            import_id,
            expected_epoch,
            reservation_id,
        ))
    }

    async fn serve_leased_async(
        &self,
        hash: Hash,
        import_id: u64,
        expected_epoch: u64,
        reservation_id: u64,
    ) -> std::result::Result<ServedLease, ServeError> {
        // 1. Entry fast-check under `imports -> lease_slot`.
        {
            let imports = self.imports.lock().expect("held imports lock");
            let slot = self.lease_slot.lock().expect("provider lease slot lock");
            if imports.revoke_epoch != expected_epoch {
                return Err(ServeError::RevokedEpoch {
                    expected: expected_epoch,
                    current: imports.revoke_epoch,
                });
            }
            if slot.current_reservation != Some(reservation_id) {
                return Err(ServeError::ReservationStale { reservation_id });
            }
            if imports.find(hash, import_id).is_none() {
                return Err(ServeError::NotImported(hash.to_string()));
            }
        }

        // 2. Await endpoint online outside all mutexes.
        let endpoint = self.online_endpoint("serving").await?;

        if let Some(hook) = self.test_hooks.after_online() {
            let _ = tokio::task::spawn_blocking(move || hook()).await;
        }

        // 3. Re-verify after online wait and clone `watch` under `imports -> lease_slot`.
        let watch = {
            let imports = self.imports.lock().expect("held imports lock");
            let slot = self.lease_slot.lock().expect("provider lease slot lock");
            if imports.revoke_epoch != expected_epoch {
                return Err(ServeError::RevokedEpoch {
                    expected: expected_epoch,
                    current: imports.revoke_epoch,
                });
            }
            if slot.current_reservation != Some(reservation_id) {
                return Err(ServeError::ReservationStale { reservation_id });
            }
            let held = imports
                .find(hash, import_id)
                .ok_or_else(|| ServeError::NotImported(hash.to_string()))?;
            held.watch.clone()
        };

        // 4. Final source health probe AFTER `online_endpoint().await`, outside all locks.
        if let Some(fault) = watch.as_ref().and_then(SourceWatch::check) {
            return Err(ServeError::Source(fault));
        }

        // Construct a brand-new `StopAwareBlobsProtocol` with isolated `TransferActivity` outside locks.
        let fresh_handler = StopAwareBlobsProtocol::new(&self.store);

        // 5. Final atomic publish under `imports -> lease_slot`.
        // Verify reservation, epoch, and import identity BEFORE touching the current active slot.
        let publish_result = {
            let imports = self.imports.lock().expect("held imports lock");
            let mut slot = self.lease_slot.lock().expect("provider lease slot lock");
            if imports.revoke_epoch != expected_epoch {
                Err((
                    ServeError::RevokedEpoch {
                        expected: expected_epoch,
                        current: imports.revoke_epoch,
                    },
                    fresh_handler,
                ))
            } else if slot.current_reservation != Some(reservation_id) {
                Err((
                    ServeError::ReservationStale { reservation_id },
                    fresh_handler,
                ))
            } else if imports.find(hash, import_id).is_none() {
                Err((ServeError::NotImported(hash.to_string()), fresh_handler))
            } else {
                let old_active = slot.active.take();
                if let Some(ref old) = old_active {
                    old.handler.disable_accepting();
                }
                slot.lease_gen = slot.lease_gen.wrapping_add(1);
                let lease_gen = slot.lease_gen;
                slot.current_reservation = None;
                slot.active = Some(ActiveProvider {
                    handler: fresh_handler,
                    retained: None,
                    served: Some((hash, import_id)),
                });
                Ok((lease_gen, old_active))
            }
        };

        let (lease_gen, old_active) = match publish_result {
            Ok(ok) => ok,
            Err((error, unused_handler)) => {
                unused_handler.stop_active_fetch();
                return Err(error);
            }
        };

        // 6. Close replaced active connections outside all locks.
        if let Some(old) = old_active {
            old.close_and_drop();
        }

        let ticket = BlobTicket::new(endpoint.transport.endpoint().addr(), hash, BlobFormat::Raw)
            .to_string();
        Ok(ServedLease { ticket, lease_gen })
    }

    /// Legacy test helper: serve the latest held import for [content_hash].
    /// Production FFI paths must use [`Self::begin_serve_reservation`] + [`Self::serve_leased`].
    pub fn serve(&self, content_hash: [u8; 32]) -> std::result::Result<String, ServeError> {
        self.runtime
            .block_on(self.serve_async(Hash::from_bytes(content_hash)))
    }

    async fn serve_async(&self, hash: Hash) -> std::result::Result<String, ServeError> {
        let (import_id, expected_epoch, reservation_id) = {
            let imports = self.imports.lock().expect("held imports lock");
            let mut slot = self.lease_slot.lock().expect("provider lease slot lock");
            let import_id = imports
                .latest_id(hash)
                .ok_or_else(|| ServeError::NotImported(hash.to_string()))?;
            slot.next_reservation_id = slot.next_reservation_id.wrapping_add(1).max(1);
            let res_id = slot.next_reservation_id;
            slot.current_reservation = Some(res_id);
            (import_id, imports.revoke_epoch, res_id)
        };
        let served = self
            .serve_leased_async(hash, import_id, expected_epoch, reservation_id)
            .await?;
        Ok(served.ticket)
    }

    /// #2476: release only the exact `(content_hash, import_id)` hold, leaving
    /// other holders of the same hash intact. Does not stop an active fetch.
    /// Idempotent. Returns `true` if that exact handle was present and removed.
    pub fn release_import(&self, content_hash: [u8; 32], import_id: u64) -> bool {
        let hash = Hash::from_bytes(content_hash);
        let dropped = {
            let mut imports = self.imports.lock().expect("held imports lock");
            let mut slot = self.lease_slot.lock().expect("provider lease slot lock");
            if let Some(active) = slot.active.as_mut() {
                if active.served == Some((hash, import_id)) {
                    active.served = None;
                }
            }
            imports.remove_one(hash, import_id)
        };
        let existed = dropped.is_some();
        drop(dropped);
        existed
    }

    /// Legacy test helper: drops all holds for [content_hash].
    /// Production callers must use [`Self::release_import`].
    pub fn release(&self, content_hash: [u8; 32]) {
        let hash = Hash::from_bytes(content_hash);
        let dropped = {
            let mut imports = self.imports.lock().expect("held imports lock");
            let mut slot = self.lease_slot.lock().expect("provider lease slot lock");
            if let Some(active) = slot.active.as_mut() {
                if active
                    .served
                    .is_some_and(|(served_hash, _)| served_hash == hash)
                {
                    active.served = None;
                }
            }
            imports.remove_all_for_hash(hash)
        };
        drop(dropped);
    }

    /// Whether [content_hash] has at least one held import.
    pub fn is_held(&self, content_hash: [u8; 32]) -> bool {
        self.held_count(content_hash) > 0
    }

    /// #2476: number of active import handles currently holding [content_hash].
    pub fn held_count(&self, content_hash: [u8; 32]) -> usize {
        self.imports
            .lock()
            .expect("held imports lock")
            .held_count(Hash::from_bytes(content_hash))
    }

    /// #2476: total number of active import handles across all hashes.
    pub fn total_held_count(&self) -> usize {
        self.imports
            .lock()
            .expect("held imports lock")
            .total_held_count()
    }

    /// Legacy test helper: whether the current lease's referenced original is
    /// gone or changed. Clones `watch` under `imports -> lease_slot` and checks
    /// outside all locks.
    pub fn source_fault(&self) -> Option<SourceFault> {
        let watch = {
            let imports = self.imports.lock().expect("held imports lock");
            let slot = self.lease_slot.lock().expect("provider lease slot lock");
            let (hash, import_id) = slot.active.as_ref()?.served?;
            imports.find(hash, import_id)?.watch.clone()?
        };
        watch.check()
    }
}

enum ReferenceImportErr {
    Revoked(ImportError),
    Fallback((Fallback, Option<TempTag>)),
}

/// Decide whether [path] may be referenced for the file behind [source].
fn reference_plan(
    path: &Path,
    fd_meta: &Metadata,
    source: &mut File,
) -> std::result::Result<SourceWatch, Fallback> {
    if !fd_meta.is_file() {
        return Err((
            ImportFallback::IdentityMismatch,
            Some(format!(
                "descriptor is not a regular file: {}",
                describe(fd_meta)
            )),
        ));
    }
    if fd_meta.len() <= INLINE_MAX_BYTES {
        return Err((ImportFallback::Small, None));
    }
    if !path.is_absolute() {
        return Err((
            ImportFallback::IdentityMismatch,
            Some(format!("path is not absolute: {path:?}")),
        ));
    }
    let path_meta = std::fs::metadata(path).map_err(|error| {
        (
            ImportFallback::IdentityMismatch,
            Some(format!("stat {path:?}: {error}")),
        )
    })?;
    let same = match (file_id(fd_meta), file_id(&path_meta)) {
        // Same inode but a different version between the two stats: an active
        // recording must cool down rather than fail as a different source.
        (Some(fd_id), Some(path_id))
            if fd_id.ino == path_id.ino && !same_file(&fd_id, &path_id) =>
        {
            return Err((ImportFallback::ChangedDuringImport, None));
        }
        (Some(fd_id), Some(path_id)) => same_file(&fd_id, &path_id),
        _ => false,
    };
    if !same {
        return Err((
            ImportFallback::IdentityMismatch,
            Some(format!(
                "fd [{}] vs path {path:?} [{}]",
                describe(fd_meta),
                describe(&path_meta)
            )),
        ));
    }
    let head_len = HEAD_COMPARE_BYTES.min(fd_meta.len() as usize);
    let heads = read_head(source, head_len).and_then(|fd_head| {
        let mut by_path = File::open(path)?;
        Ok((fd_head, read_head(&mut by_path, head_len)?))
    });
    match heads {
        Ok((fd_head, path_head)) if fd_head == path_head => Ok(SourceWatch::of(path, &path_meta)),
        Ok(_) => Err((
            ImportFallback::HeadMismatch,
            Some(format!(
                "first {head_len} bytes differ between fd and {path:?}"
            )),
        )),
        Err(error) => Err((
            ImportFallback::IdentityMismatch,
            Some(format!("read head of fd / {path:?}: {error}")),
        )),
    }
}

/// #1821: crash amnesia — the store holds a hash while this process has no
/// `stored` record for it. The import must fail, never fall back to a copy.
/// Reverse-proof: removing the refusal lets `import_by_copy` run and a full
/// `.data` payload appears.
#[cfg(all(test, feature = "mobile-ffi"))]
mod crash_amnesia_tests {
    use super::*;

    fn files_under(dir: &Path, extension: &str, out: &mut Vec<PathBuf>) {
        let Ok(entries) = std::fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                files_under(&path, extension, out);
            } else if path.extension().is_some_and(|e| e == extension) {
                out.push(path);
            }
        }
    }

    #[test]
    fn only_enoent_is_missing() {
        for errno in [libc::EACCES, libc::EPERM, libc::EIO, libc::ENOTDIR] {
            let fault = SourceFault::from_metadata_error(&std::io::Error::from_raw_os_error(errno));
            assert_eq!(fault, SourceFault::Unavailable);
            assert_eq!(fault.as_str(), "unavailable");
        }
        assert_eq!(
            SourceFault::from_metadata_error(&std::io::Error::from_raw_os_error(libc::ENOENT)),
            SourceFault::Missing
        );
    }

    #[test]
    fn same_inode_append_between_stats_is_changed_not_identity_mismatch() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("growing.mov");
        std::fs::write(&path, vec![7; 65536]).unwrap();
        let mut fd = File::open(&path).unwrap();
        let before = fd.metadata().unwrap();
        std::fs::OpenOptions::new()
            .write(true)
            .open(&path)
            .unwrap()
            .set_len(65537)
            .unwrap();
        let reason = reference_plan(&path, &before, &mut fd).unwrap_err().0;
        assert_eq!(reason, ImportFallback::ChangedDuringImport);
    }

    #[test]
    fn reference_only_rejects_every_non_inline_plan_without_payload() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("recording.mov");
        std::fs::write(&path, vec![7; 2 * 1024 * 1024]).unwrap();
        let provider = BlobsProvider::new_loopback(dir.path()).unwrap();
        for reason in [
            ImportFallback::NoPath,
            ImportFallback::HeadMismatch,
            ImportFallback::IdentityMismatch,
            ImportFallback::ReferenceFailed,
            ImportFallback::ChangedDuringImport,
            ImportFallback::AlreadyInStore,
            ImportFallback::SharedReference,
            ImportFallback::Small,
        ] {
            // Small simulates a file that grew past the inline limit between stat and read.
            let expected = if reason == ImportFallback::Small {
                ImportFallback::ChangedDuringImport
            } else {
                reason
            };
            let result = provider.runtime.block_on(provider.import_with_plan(
                Err((reason, None)),
                File::open(&path).unwrap(),
                1,
                provider.current_revoke_epoch(),
                true,
            ));
            assert!(
                matches!(result, Err(ImportError::ReferenceRejected(actual)) if actual == expected),
                "{result:?}"
            );
        }
        provider.sync_store().unwrap();
        let mut data = Vec::new();
        files_under(dir.path(), "data", &mut data);
        assert!(data.is_empty(), "unexpected payload: {data:?}");
    }

    #[test]
    fn amnesia_without_a_live_reference_fails_without_a_copy() {
        let dir = tempfile::tempdir().unwrap();
        let bytes: Vec<u8> = (0..5 * 1024 * 1024u32).map(|i| (i % 251) as u8).collect();
        let first = dir.path().join("a-first.jpg");
        let second = dir.path().join("b-second.jpg");
        std::fs::write(&first, &bytes).unwrap();
        std::fs::write(&second, &bytes).unwrap();
        let provider =
            BlobsProvider::new_loopback_with_gc(dir.path(), Duration::from_secs(3600)).unwrap();
        let a = provider
            .import_media(Some(&first), File::open(&first).unwrap())
            .unwrap();
        assert!(a.by_reference, "{a:?}");

        // What a restart leaves behind: the store still has the hash, the
        // in-memory map is empty.
        provider
            .stored
            .lock()
            .expect("stored locations lock")
            .clear();

        let refused = provider.import_media(Some(&second), File::open(&second).unwrap());
        assert!(
            refused.is_err(),
            "crash amnesia must not fall back to a copy: {refused:?}"
        );
        let mut data = Vec::new();
        files_under(&dir.path().join("iroh-blobs-provider"), "data", &mut data);
        assert!(data.is_empty(), "no payload copy: {data:?}");
    }
}

#[cfg(test)]
mod file_identity_tests {
    use super::*;

    const FD: FileIdentity = FileIdentity {
        dev: 65068,
        ino: 499_733,
        len: 532_102,
        mtime_sec: 1_790_243_013,
        mtime_nsec: 123_456_789,
    };

    #[test]
    fn fuse_path_with_a_different_device_is_the_same_file() {
        // Emulator API 35 observation: only st_dev differs between the two views.
        assert!(same_file(&FD, &FileIdentity { dev: 83, ..FD }));
        assert!(same_file(&FD, &FD));
    }

    #[test]
    fn inode_size_or_mtime_difference_is_another_file() {
        assert!(!same_file(&FD, &FileIdentity { ino: 499_734, ..FD }));
        assert!(!same_file(
            &FD,
            &FileIdentity {
                dev: 83,
                ino: 1,
                ..FD
            }
        ));
        assert!(!same_file(&FD, &FileIdentity { len: 532_103, ..FD }));
        assert!(!same_file(
            &FD,
            &FileIdentity {
                mtime_sec: 1_790_243_014,
                ..FD
            }
        ));
        assert!(!same_file(
            &FD,
            &FileIdentity {
                mtime_nsec: 0,
                ..FD
            }
        ));
    }
}
