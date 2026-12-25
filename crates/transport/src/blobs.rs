//! iroh-blobs wrapper (T-021): content-addressed photo/video transfer
//! with transparent resume.
//!
//! 契约: `push(hash, path)` makes a local file fetchable under its BLAKE3
//! hash and returns a ticket; `pull(ticket, dest)` fetches it — resuming
//! from whatever partial data the store already holds — and exports to
//! `dest`. Verification is inherent: iroh-blobs streams are BLAKE3-verified
//! chunk by chunk, and the hash domain is the same one core-index uses for
//! dedup (架构 §4.2).
//!
//! Serving uses an [`iroh::protocol::Router`] on [`crate::ALPN_BLOBS`].
//! A daemon that serves both planes (ctrl + blobs) moves its ctrl accept
//! loop into the same Router at T-030 — an endpoint has one accept queue.

use std::collections::{HashMap, HashSet, VecDeque};
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use iroh::endpoint::Connection;
use iroh::protocol::{AcceptError, ProtocolHandler, Router};
use iroh_blobs::api::blobs::{AddPathOptions, ImportMode};
use iroh_blobs::api::TempTag;
use iroh_blobs::provider::events::{
    AbortReason, ConnectMode, EventMask, EventResult, EventSender, ObserveMode, ProviderMessage,
    RequestMode, RequestUpdate, ThrottleMode,
};
use iroh_blobs::store::fs::{options::Options, FsStore};
use iroh_blobs::store::{GcConfig, ProtectCb, ProtectOutcome};
use iroh_blobs::ticket::BlobTicket;
use iroh_blobs::{BlobFormat, BlobsProtocol, Hash, HashAndFormat};

use crate::iroh_impl::{IrohTransport, PeerAddr};
use crate::{NodeId, Result, TransportError};

/// #546: may this peer use the blobs data plane right now? Asked once when
/// a connection arrives and again for every request on it, so a revocation
/// takes effect on the very next request of an already-open connection.
/// Anything but `true` (including a failed lookup) is a denial.
pub type PeerGate = Arc<dyn Fn(NodeId) -> Pin<Box<dyn Future<Output = bool> + Send>> + Send + Sync>;

/// QUIC application close code for a gate denial (0 is the normal close).
pub(crate) const DENIED_CLOSE_CODE: u32 = 403;

/// #546: the daemon's blobs handler. Two checkpoints, both the same
/// [`PeerGate`]:
///
/// 1. connection level — [`ProtocolHandler::accept`] refuses the connection
///    before iroh-blobs reads a single request from it;
/// 2. request level — iroh-blobs' own `Intercept` provider events: every
///    get / get-many / observe request re-asks the gate for the connection's
///    peer (revocation reaches already-open connections), and push requests
///    are always refused (nobody may write into the daemon's store over the
///    network; its only writers are its own pulls and imports).
///
/// A request-level denial also closes the connection.
#[derive(Clone)]
pub(crate) struct GatedBlobs {
    inner: BlobsProtocol,
    gate: PeerGate,
    /// Open connections by iroh-blobs' `connection_id` (= QUIC stable id):
    /// which peer the request events belong to, and what to close on denial.
    live: LiveConnections,
}

type LiveConnections = Arc<Mutex<HashMap<u64, (NodeId, Connection)>>>;

impl std::fmt::Debug for GatedBlobs {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("GatedBlobs").finish_non_exhaustive()
    }
}

impl GatedBlobs {
    fn new(store: &FsStore, gate: PeerGate, playback_tags: Arc<PlaybackTagPool>) -> Self {
        let live: LiveConnections = Arc::default();
        let events = spawn_request_gate(Arc::clone(&gate), Arc::clone(&live), playback_tags);
        Self {
            inner: BlobsProtocol::new(store, Some(events)),
            gate,
            live,
        }
    }
}

impl GatedBlobs {
    /// #1119：这台设备正在服务中的 blobs 连接（交给 `close_peer` 关闭）。
    pub(crate) fn connections_of(&self, peer: NodeId) -> Vec<Connection> {
        self.live
            .lock()
            .expect("blobs live connections lock")
            .values()
            .filter(|(p, _)| *p == peer)
            .map(|(_, c)| c.clone())
            .collect()
    }
}

impl ProtocolHandler for GatedBlobs {
    async fn accept(&self, connection: Connection) -> std::result::Result<(), AcceptError> {
        let peer = NodeId(*connection.remote_id().as_bytes());
        if !(self.gate)(peer).await {
            connection.close(DENIED_CLOSE_CODE.into(), b"not authorized");
            return Ok(());
        }
        let id = connection.stable_id() as u64;
        self.live
            .lock()
            .expect("blobs live connections lock")
            .insert(id, (peer, connection.clone()));
        let result = self.inner.accept(connection).await;
        self.live
            .lock()
            .expect("blobs live connections lock")
            .remove(&id);
        result
    }

    async fn shutdown(&self) {
        self.inner.shutdown().await;
    }
}

/// The request-level half of [`GatedBlobs`]. Note iroh-blobs 0.103 routes
/// EVERY request kind (get, get-many, observe, push) through the `get`
/// request mode, so `get: Intercept` is what makes all of them arrive here;
/// each is answered on its own task so one slow lookup never serializes
/// other connections.
macro_rules! spawn_playback_tracker {
    ($pool:expr, $updates:expr) => {{
        let pool = Arc::clone(&$pool);
        let mut updates = $updates;
        tokio::spawn(async move {
            let mut lease: Option<PlaybackLease> = None;
            let mut current_hash: Option<[u8; 32]> = None;
            while let Ok(Some(update)) = updates.recv().await {
                match update {
                    RequestUpdate::Started(started) => {
                        let hash = *started.hash.as_bytes();
                        current_hash = Some(hash);
                        lease = Some(pool.acquire_lease(hash));
                    }
                    RequestUpdate::Progress(_) => {
                        if let Some(hash) = current_hash {
                            pool.touch(hash);
                        }
                    }
                    RequestUpdate::Completed(_) | RequestUpdate::Aborted(_) => {
                        lease.take();
                    }
                }
            }
            drop(lease);
        })
    }};
}

fn spawn_request_gate(
    gate: PeerGate,
    live: LiveConnections,
    playback_tags: Arc<PlaybackTagPool>,
) -> EventSender {
    let mask = EventMask {
        connected: ConnectMode::None,
        get: RequestMode::Intercept,
        get_many: RequestMode::Intercept,
        push: RequestMode::Disabled,
        observe: ObserveMode::Intercept,
        throttle: ThrottleMode::None,
    };
    let (tx, mut rx) = EventSender::channel(64, mask);
    tokio::spawn(async move {
        while let Some(message) = rx.recv().await {
            let gate = Arc::clone(&gate);
            let live = Arc::clone(&live);
            let playback_tags = Arc::clone(&playback_tags);
            match message {
                ProviderMessage::GetRequestReceived(msg) => {
                    let id = msg.inner.connection_id;
                    let hash = *msg.inner.request.hash.as_bytes();
                    let updates = msg.rx;
                    tokio::spawn(async move {
                        let verdict = request_verdict(&gate, &live, id, true).await;
                        let allowed = verdict.is_ok();
                        msg.tx.send(verdict).await.ok();
                        if allowed {
                            playback_tags.touch(hash);
                            let _ = spawn_playback_tracker!(playback_tags, updates).await;
                        }
                    });
                }
                ProviderMessage::GetManyRequestReceived(msg) => {
                    let id = msg.inner.connection_id;
                    tokio::spawn(async move {
                        let verdict = request_verdict(&gate, &live, id, true).await;
                        msg.tx.send(verdict).await.ok();
                    });
                }
                ProviderMessage::ObserveRequestReceived(msg) => {
                    let id = msg.inner.connection_id;
                    tokio::spawn(async move {
                        let verdict = request_verdict(&gate, &live, id, true).await;
                        msg.tx.send(verdict).await.ok();
                    });
                }
                ProviderMessage::PushRequestReceived(msg) => {
                    let id = msg.inner.connection_id;
                    tokio::spawn(async move {
                        let verdict = request_verdict(&gate, &live, id, false).await;
                        msg.tx.send(verdict).await.ok();
                    });
                }
                ProviderMessage::Throttle(msg) => {
                    msg.tx.send(Ok(())).await.ok();
                }
                // Notify-only variants carry no verdict; the mask above
                // never produces them.
                _ => {}
            }
        }
    });
    tx
}

/// `readable = false` (push) is refused without asking the gate. A request
/// on a connection the handler does not know (never admitted) is refused.
async fn request_verdict(
    gate: &PeerGate,
    live: &LiveConnections,
    connection_id: u64,
    readable: bool,
) -> EventResult {
    let entry = live
        .lock()
        .expect("blobs live connections lock")
        .get(&connection_id)
        .cloned();
    let allowed = match &entry {
        Some((peer, _)) if readable => gate(*peer).await,
        _ => false,
    };
    if allowed {
        return Ok(());
    }
    if let Some((_, connection)) = entry {
        connection.close(DENIED_CLOSE_CODE.into(), b"not authorized");
    }
    Err(AbortReason::Permission)
}

/// Default interval between periodic GC sweeps on the playback/backup blob store.
pub const DEFAULT_PLAYBACK_GC_INTERVAL: Duration = Duration::from_secs(60);
/// Default idle lifetime of a transient playback `TempTag` retained by [`Blobs::push`].
pub const DEFAULT_PLAYBACK_TAG_TTL: Duration = Duration::from_secs(10 * 60);
/// Default maximum number of concurrently retained transient playback `TempTag`s.
pub const DEFAULT_PLAYBACK_MAX_TAGS: usize = 64;
/// Default maximum total estimated outboard bytes retained by transient playback tags (128 MiB).
pub const DEFAULT_PLAYBACK_MAX_OUTBOARD_BYTES: u64 = 128 * 1024 * 1024;

/// Bounded retention and periodic GC settings for transient playback tags
/// created by [`Blobs::push`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PlaybackGcConfig {
    pub gc_interval: Duration,
    pub tag_ttl: Duration,
    pub max_tags: usize,
    pub max_outboard_bytes: u64,
}

impl Default for PlaybackGcConfig {
    fn default() -> Self {
        Self {
            gc_interval: DEFAULT_PLAYBACK_GC_INTERVAL,
            tag_ttl: DEFAULT_PLAYBACK_TAG_TTL,
            max_tags: DEFAULT_PLAYBACK_MAX_TAGS,
            max_outboard_bytes: DEFAULT_PLAYBACK_MAX_OUTBOARD_BYTES,
        }
    }
}

struct PlaybackTagEntry {
    hash: [u8; 32],
    _tag: TempTag,
    outboard_bytes: u64,
    last_used_at: tokio::time::Instant,
}

#[derive(Default)]
struct PlaybackPoolState {
    entries: VecDeque<PlaybackTagEntry>,
    active_counts: HashMap<[u8; 32], usize>,
}

struct PlaybackTagPool {
    config: PlaybackGcConfig,
    state: Mutex<PlaybackPoolState>,
}

impl PlaybackTagPool {
    fn new(config: PlaybackGcConfig) -> Self {
        Self {
            config,
            state: Mutex::new(PlaybackPoolState::default()),
        }
    }

    fn estimated_outboard_bytes(file_bytes: u64) -> u64 {
        if file_bytes <= GROUP_BYTES {
            0
        } else {
            (file_bytes.div_ceil(GROUP_BYTES) - 1) * 64
        }
    }

    fn is_active_locked(active_counts: &HashMap<[u8; 32], usize>, hash: &[u8; 32]) -> bool {
        active_counts.get(hash).copied().unwrap_or(0) > 0
    }

    fn touch_locked(
        entries: &mut VecDeque<PlaybackTagEntry>,
        hash: &[u8; 32],
        now: tokio::time::Instant,
    ) {
        if let Some(pos) = entries.iter().position(|e| &e.hash == hash) {
            if let Some(mut entry) = entries.remove(pos) {
                entry.last_used_at = now;
                entries.push_back(entry);
            }
        }
    }

    fn prune_expired_locked(
        state: &mut PlaybackPoolState,
        ttl: Duration,
        now: tokio::time::Instant,
    ) -> usize {
        let before = state.entries.len();
        let active_counts = &state.active_counts;
        state.entries.retain(|entry| {
            Self::is_active_locked(active_counts, &entry.hash)
                || now.saturating_duration_since(entry.last_used_at) < ttl
        });
        before.saturating_sub(state.entries.len())
    }

    fn retain(&self, hash: [u8; 32], tag: TempTag, file_bytes: u64) {
        let now = tokio::time::Instant::now();
        let mut state = self.state.lock().expect("playback tag pool lock");
        Self::prune_expired_locked(&mut state, self.config.tag_ttl, now);
        state.entries.retain(|entry| entry.hash != hash);
        if self.config.max_tags == 0 && !Self::is_active_locked(&state.active_counts, &hash) {
            return;
        }
        let outboard_bytes = Self::estimated_outboard_bytes(file_bytes);
        state.entries.push_back(PlaybackTagEntry {
            hash,
            _tag: tag,
            outboard_bytes,
            last_used_at: now,
        });
        let mut total_outboard: u64 = state.entries.iter().map(|entry| entry.outboard_bytes).sum();
        // Evict only idle entries (never an entry with an active playback lease), keeping
        // at least the freshly pushed tag so immediate ticket reads never lose protection.
        while state.entries.len() > 1
            && (state.entries.len() > self.config.max_tags
                || total_outboard > self.config.max_outboard_bytes)
        {
            let evict_idx = state
                .entries
                .iter()
                .enumerate()
                .take(state.entries.len().saturating_sub(1))
                .find(|(_, entry)| !Self::is_active_locked(&state.active_counts, &entry.hash))
                .map(|(idx, _)| idx);
            let Some(idx) = evict_idx else {
                break;
            };
            if let Some(evicted) = state.entries.remove(idx) {
                total_outboard = total_outboard.saturating_sub(evicted.outboard_bytes);
            }
        }
    }

    fn touch(&self, hash: [u8; 32]) {
        let now = tokio::time::Instant::now();
        let mut state = self.state.lock().expect("playback tag pool lock");
        Self::touch_locked(&mut state.entries, &hash, now);
    }

    fn acquire_lease(self: &Arc<Self>, hash: [u8; 32]) -> PlaybackLease {
        let now = tokio::time::Instant::now();
        {
            let mut state = self.state.lock().expect("playback tag pool lock");
            *state.active_counts.entry(hash).or_insert(0) += 1;
            Self::touch_locked(&mut state.entries, &hash, now);
        }
        PlaybackLease {
            pool: Arc::clone(self),
            hash,
        }
    }

    fn release_lease(&self, hash: [u8; 32]) {
        let now = tokio::time::Instant::now();
        let mut state = self.state.lock().expect("playback tag pool lock");
        if let Some(count) = state.active_counts.get_mut(&hash) {
            if *count > 1 {
                *count -= 1;
            } else {
                state.active_counts.remove(&hash);
            }
        }
        // Reset idle TTL window starting from when active playback stopped.
        Self::touch_locked(&mut state.entries, &hash, now);
    }

    fn prune_expired(&self) -> usize {
        let now = tokio::time::Instant::now();
        let mut state = self.state.lock().expect("playback tag pool lock");
        Self::prune_expired_locked(&mut state, self.config.tag_ttl, now)
    }

    fn len(&self) -> usize {
        self.state
            .lock()
            .expect("playback tag pool lock")
            .entries
            .len()
    }

    fn total_outboard_bytes(&self) -> u64 {
        self.state
            .lock()
            .expect("playback tag pool lock")
            .entries
            .iter()
            .map(|entry| entry.outboard_bytes)
            .sum()
    }

    fn clear(&self) {
        self.state
            .lock()
            .expect("playback tag pool lock")
            .entries
            .clear();
    }
}

/// Active playback lease pinning a transient playback tag against TTL/LRU GC while
/// chunks are being served or streamed. Dropping it refreshes `last_used_at` so idle
/// expiration starts after playback finishes.
pub struct PlaybackLease {
    pool: Arc<PlaybackTagPool>,
    hash: [u8; 32],
}

impl Drop for PlaybackLease {
    fn drop(&mut self) {
        self.pool.release_lease(self.hash);
    }
}

fn spawn_playback_activity_sink(pool: Arc<PlaybackTagPool>) -> EventSender {
    let mask = EventMask {
        connected: ConnectMode::None,
        get: RequestMode::NotifyLog,
        get_many: RequestMode::None,
        push: RequestMode::Disabled,
        observe: ObserveMode::None,
        throttle: ThrottleMode::None,
    };
    let (tx, mut rx) = EventSender::channel(64, mask);
    tokio::spawn(async move {
        while let Some(message) = rx.recv().await {
            if let ProviderMessage::GetRequestReceivedNotify(msg) = message {
                drop(spawn_playback_tracker!(pool, msg.rx));
            }
        }
    });
    tx
}

/// Keeps a blob alive in the store against periodic GC while an active
/// transfer (`backup` fetch + export) is in progress.
pub struct BlobHold {
    _tag: TempTag,
}

/// Blob store + optional serving router for one endpoint.
///
/// The store directory holds both complete blobs and partial downloads —
/// keeping it across restarts is what makes resume work.
pub struct Blobs {
    store: FsStore,
    transport: IrohTransport,
    /// Present while serving; dropped (with shutdown) in [`Self::close`].
    router: Option<Router>,
    playback_tags: Arc<PlaybackTagPool>,
}

impl Blobs {
    async fn load_store(
        transport: &IrohTransport,
        db_path: &Path,
        data_root: &Path,
        gc: Option<GcConfig>,
        playback_tags: Arc<PlaybackTagPool>,
    ) -> Result<Self> {
        let mut options = Options::new(data_root);
        options.gc = gc;
        let store = FsStore::load_with_opts(db_path.to_path_buf(), options)
            .await
            .map_err(|e| {
                TransportError::Io(format!("blob store {db_path:?} / {data_root:?}: {e}"))
            })?;
        Ok(Self {
            store,
            transport: transport.clone(),
            router: None,
            playback_tags,
        })
    }

    /// Open (or create) the blob store at `store_dir` for this endpoint.
    pub async fn open(transport: &IrohTransport, store_dir: &Path) -> Result<Self> {
        Self::open_split(transport, &store_dir.join("blobs.db"), store_dir).await
    }

    /// #1260: open a store whose metadata database lives apart from its data. `db_path` is the
    /// redb file (the daemon keeps it on the local disk); `data_root` holds `data/` and `temp/`
    /// (kept next to the photo library — iroh-blobs requires temp and data on one volume so it
    /// can move finished files into place atomically, and exports land on that volume too).
    pub async fn open_split(
        transport: &IrohTransport,
        db_path: &Path,
        data_root: &Path,
    ) -> Result<Self> {
        let playback_tags = Arc::new(PlaybackTagPool::new(PlaybackGcConfig::default()));
        Self::load_store(transport, db_path, data_root, None, playback_tags).await
    }

    /// Open a blob store with bounded transient playback tag retention and periodic GC.
    ///
    /// Expired playback `TempTag`s from [`Self::push`] are pruned before each GC run so their
    /// outboard `.obao4` files and metadata entries are reclaimed without touching referenced
    /// files in `originals/`.
    pub async fn open_with_playback_gc(
        transport: &IrohTransport,
        store_dir: &Path,
        config: PlaybackGcConfig,
    ) -> Result<Self> {
        Self::open_split_with_playback_gc(transport, &store_dir.join("blobs.db"), store_dir, config)
            .await
    }

    /// [`Self::open_with_playback_gc`] with the metadata database apart from the data.
    pub async fn open_split_with_playback_gc(
        transport: &IrohTransport,
        db_path: &Path,
        data_root: &Path,
        config: PlaybackGcConfig,
    ) -> Result<Self> {
        let playback_tags = Arc::new(PlaybackTagPool::new(config));
        let tags_for_gc = Arc::clone(&playback_tags);
        let callback: ProtectCb = Arc::new(move |_live| {
            tags_for_gc.prune_expired();
            Box::pin(async move { ProtectOutcome::Continue })
        });
        let gc = Some(GcConfig {
            interval: config.gc_interval,
            add_protected: Some(callback),
        });
        Self::load_store(transport, db_path, data_root, gc, playback_tags).await
    }

    /// Open a blob store with periodic iroh GC. `protected_hashes` is queried
    /// immediately before every collection run; only the hashes it returns
    /// are retained. A query error aborts that run rather than risking an
    /// active transfer's partial data.
    pub async fn open_with_periodic_gc<F>(
        transport: &IrohTransport,
        store_dir: &Path,
        interval: Duration,
        protected_hashes: F,
    ) -> Result<Self>
    where
        F: Fn() -> Pin<Box<dyn Future<Output = Result<HashSet<[u8; 32]>>> + Send>>
            + Send
            + Sync
            + 'static,
    {
        Self::open_split_with_periodic_gc(
            transport,
            &store_dir.join("blobs.db"),
            store_dir,
            interval,
            protected_hashes,
        )
        .await
    }

    /// [`Self::open_with_periodic_gc`] with the metadata database apart from the data
    /// (see [`Self::open_split`]).
    pub async fn open_split_with_periodic_gc<F>(
        transport: &IrohTransport,
        db_path: &Path,
        data_root: &Path,
        interval: Duration,
        protected_hashes: F,
    ) -> Result<Self>
    where
        F: Fn() -> Pin<Box<dyn Future<Output = Result<HashSet<[u8; 32]>>> + Send>>
            + Send
            + Sync
            + 'static,
    {
        let playback_tags = Arc::new(PlaybackTagPool::new(PlaybackGcConfig::default()));
        let tags_for_gc = Arc::clone(&playback_tags);
        let protected_hashes = Arc::new(protected_hashes);
        let callback: ProtectCb = Arc::new(move |live| {
            tags_for_gc.prune_expired();
            let protected_hashes = Arc::clone(&protected_hashes);
            let query = tokio::spawn(async move { protected_hashes().await });
            Box::pin(async move {
                match query.await {
                    Ok(Ok(hashes)) => {
                        live.extend(hashes.into_iter().map(Hash::from_bytes));
                        ProtectOutcome::Continue
                    }
                    Ok(Err(error)) => {
                        tracing::warn!(
                            "BLOB-02: skipping flow-blobs GC because protected hash query failed: {error}"
                        );
                        ProtectOutcome::Abort
                    }
                    Err(error) => {
                        tracing::warn!(
                            "BLOB-02: skipping flow-blobs GC because protected hash task failed: {error}"
                        );
                        ProtectOutcome::Abort
                    }
                }
            })
        });
        let gc = Some(GcConfig {
            interval,
            add_protected: Some(callback),
        });
        Self::load_store(transport, db_path, data_root, gc, playback_tags).await
    }

    /// Start answering fetch requests on [`crate::ALPN_BLOBS`], as the
    /// endpoint's ONLY accept consumer (pure provider — e.g. the phone
    /// side of a backup). A process that also runs [`Transport::listen`]
    /// must use [`Self::attach_to_listener`] instead: one endpoint has
    /// one accept queue.
    ///
    /// #546: this router is NOT gated — it answers anyone who knows a hash.
    /// No production process calls it (the phone serves through
    /// [`crate::AndroidBlobsProvider`], the daemon through
    /// [`Self::attach_to_listener`]); it stays as a test fixture for a
    /// stand-in provider.
    pub fn serve(&mut self) {
        if self.router.is_some() {
            return;
        }
        let events = spawn_playback_activity_sink(Arc::clone(&self.playback_tags));
        let proto = BlobsProtocol::new(&self.store, Some(events));
        let router = Router::builder(self.transport.endpoint().clone())
            .accept(crate::ALPN_BLOBS.as_bytes(), proto)
            .spawn();
        self.router = Some(router);
    }

    /// Serve fetch requests through the transport's own `listen` loop —
    /// the daemon shape (ctrl + blobs on one endpoint, T-033). The
    /// transport dispatches `ALPN_BLOBS` connections to this store.
    ///
    /// #546: every inbound blobs connection AND every request on it passes
    /// `gate` first — the same whitelist the ctrl / upload planes
    /// enforce. There is deliberately no ungated variant: a daemon cannot
    /// attach its store to the network without saying who may read it.
    pub fn attach_to_listener(&self, gate: PeerGate) {
        self.transport.set_blobs_handler(GatedBlobs::new(
            &self.store,
            gate,
            Arc::clone(&self.playback_tags),
        ));
    }

    /// Reference `path` in-place via `ImportMode::TryReference` and return a
    /// ticket a peer can pull or range-stream with.
    ///
    /// Preserves the 1x disk invariant: `path` (e.g. under `originals/`) is
    /// never copied into the blob store — only the BLAKE3 outboard (`.obao4`)
    /// is stored, guarded by a bounded transient [`TempTag`] pool so periodic
    /// GC reclaims outboards after playback stops. `hash` is the caller's
    /// BLAKE3 of the file (core-index already computed it) — a mismatch means
    /// the file changed underneath us and is an error, not a silent re-key.
    pub async fn push(&self, hash: [u8; 32], path: &Path) -> Result<String> {
        let abs_path = if path.is_absolute() {
            path.to_path_buf()
        } else {
            std::fs::canonicalize(path)
                .map_err(|e| TransportError::Io(format!("resolve {path:?}: {e}")))?
        };
        let file_bytes = tokio::fs::metadata(&abs_path)
            .await
            .map_err(|e| TransportError::Io(format!("stat {abs_path:?}: {e}")))?
            .len();
        let tag = self
            .store
            .blobs()
            .add_path_with_opts(AddPathOptions {
                path: abs_path.clone(),
                mode: ImportMode::TryReference,
                format: BlobFormat::Raw,
            })
            .temp_tag()
            .await
            .map_err(|e| TransportError::Io(format!("import {abs_path:?}: {e}")))?;
        let imported = tag.hash();
        if imported != Hash::from_bytes(hash) {
            return Err(TransportError::Io(format!(
                "content of {abs_path:?} no longer matches its index hash (file changed?)"
            )));
        }
        self.playback_tags.retain(hash, tag, file_bytes);
        let ticket = BlobTicket::new(
            self.transport.local_addr().into_endpoint_addr(),
            imported,
            BlobFormat::Raw,
        );
        Ok(ticket.to_string())
    }

    /// Acquire a temporary tag keeping `hash` protected from periodic GC while
    /// an active transfer (`backup` fetch + export) uses this store.
    pub async fn hold_temp_tag(&self, hash: [u8; 32]) -> Result<BlobHold> {
        let h = Hash::from_bytes(hash);
        let tag = self
            .store
            .tags()
            .temp_tag(HashAndFormat {
                hash: h,
                format: BlobFormat::Raw,
            })
            .await
            .map_err(|e| TransportError::Io(format!("hold temp tag {h}: {e}")))?;
        Ok(BlobHold { _tag: tag })
    }

    /// Number of transient playback tags currently retained by this store.
    pub fn playback_tag_count(&self) -> usize {
        self.playback_tags.len()
    }

    /// Total estimated outboard bytes across currently retained transient playback tags.
    pub fn playback_outboard_bytes(&self) -> u64 {
        self.playback_tags.total_outboard_bytes()
    }

    /// Drop all retained transient playback tags immediately so the next GC run reclaims them.
    pub fn clear_playback_tags(&self) {
        self.playback_tags.clear();
    }

    /// Pin a pushed playback hash against TTL/LRU eviction while streaming/playback is active.
    pub fn acquire_playback_lease(&self, hash: [u8; 32]) -> PlaybackLease {
        self.playback_tags.acquire_lease(hash)
    }

    /// Refresh idle TTL & LRU recency for `hash` when playback requests continue.
    pub fn touch_playback(&self, hash: [u8; 32]) {
        self.playback_tags.touch(hash);
    }

    /// Fetch the blob a ticket points at and export it to `dest`.
    /// Partial data already in the store is not re-downloaded (断点续传
    /// 透传 — iroh-blobs fetches only the missing ranges). Returns the
    /// verified BLAKE3 hash.
    pub async fn pull(&self, ticket: &str, dest: &Path) -> Result<[u8; 32]> {
        let ticket: BlobTicket = ticket
            .parse()
            .map_err(|e| TransportError::Io(format!("invalid blob ticket: {e}")))?;
        let (addr, hash, _format) = ticket.into_parts();

        let conn = self
            .transport
            .endpoint()
            .connect(addr, crate::ALPN_BLOBS.as_bytes())
            .await
            .map_err(|e| TransportError::Io(format!("connect for pull: {e}")))?;
        self.store
            .remote()
            .fetch(conn, hash)
            .await
            .map_err(|e| TransportError::Io(format!("fetch {hash}: {e}")))?;
        self.store
            .blobs()
            .export(hash, dest)
            .await
            .map_err(|e| TransportError::Io(format!("export to {dest:?}: {e}")))?;
        Ok(*hash.as_bytes())
    }

    /// [`Self::pull`] with live byte progress and the NET-29 stall watchdog instead of no
    /// deadline of its own: `on_bytes` gets the payload bytes received so far; the fetch fails
    /// once `byte_stall` passes without a single payload byte (a slow but moving transfer is
    /// never cut). Used by the phone's "get the original" action.
    pub async fn pull_observed(
        &self,
        ticket: &str,
        dest: &Path,
        byte_stall: Duration,
        on_bytes: impl FnMut(u64),
    ) -> Result<[u8; 32]> {
        let ticket: BlobTicket = ticket
            .parse()
            .map_err(|e| TransportError::Io(format!("invalid blob ticket: {e}")))?;
        let (addr, hash, _format) = ticket.into_parts();
        let peer = crate::NodeId(*addr.id.as_bytes());
        // #1124：拨号被对端用应用关闭码拒绝、或取回途中连接被对端关掉（401 / 410），
        // 都以有类型的 PeerClosed 交出——手机据此走被拒即清理，而不是当成连不上。
        let conn = self
            .transport
            .endpoint()
            .connect(addr, crate::ALPN_BLOBS.as_bytes())
            .await
            .map_err(|e| crate::iroh_impl::connect_err(peer, e))?;
        let progress = self.store.remote().fetch(conn.clone(), hash);
        drive_with_stall(progress, &conn, peer, byte_stall, on_bytes)
            .await
            .map_err(|e| crate::iroh_impl::peer_closed(&conn).unwrap_or(e))?;
        self.store
            .blobs()
            .export(hash, dest)
            .await
            .map_err(|e| TransportError::Io(format!("export to {dest:?}: {e}")))?;
        Ok(*hash.as_bytes())
    }

    /// Fetch one blob straight from a known peer (no ticket): the backup
    /// receive path (T-032) — the storage side pulls exactly the hashes
    /// it decided are missing, from the device that announced them.
    /// Inbound peers are dialable because the transport registers their
    /// observed addresses on accept.
    pub async fn fetch_from(&self, peer: crate::NodeId, hash: [u8; 32]) -> Result<()> {
        self.fetch_from_observing_path(peer, hash, |_| {}).await
    }

    /// [`Self::fetch_from`] at an address the requester reported for this fetch (#1270: dialed
    /// for this fetch only, never registered; see [`Self::fetch_from_observing_path_with_stall`]).
    pub async fn fetch_from_addr(&self, provider: &PeerAddr, hash: [u8; 32]) -> Result<()> {
        let peer = provider.node_id();
        let leased = self
            .transport
            .connect_leased(peer, Some(provider), crate::ALPN_BLOBS)
            .await
            .map_err(|e| TransportError::Io(format!("connect for fetch: {e}")))?;
        self.store
            .remote()
            .fetch(leased.conn.clone(), Hash::from_bytes(hash))
            .await
            .map_err(|e| TransportError::Io(format!("fetch from {peer:?}: {e}")))?;
        drop(leased);
        Ok(())
    }

    /// Same data-plane operation, with one synchronous snapshot immediately
    /// after the cached blobs connection is ready and before a stream is
    /// opened. This reports iroh's selected path for *this exact leased
    /// connection*, not a ctrl-plane or remembered peer-level connection.
    pub async fn fetch_from_observing_path<F>(
        &self,
        peer: crate::NodeId,
        hash: [u8; 32],
        on_connected: F,
    ) -> Result<()>
    where
        F: FnOnce(crate::ConnectionStatus),
    {
        let leased = self
            .transport
            .connect_leased(peer, None, crate::ALPN_BLOBS)
            .await
            .map_err(|e| TransportError::Io(format!("connect for fetch: {e}")))?;
        on_connected(leased.path_status());
        self.store
            .remote()
            .fetch(leased.conn.clone(), Hash::from_bytes(hash))
            .await
            .map_err(|e| TransportError::Io(format!("fetch from {peer:?}: {e}")))?;
        drop(leased);
        Ok(())
    }

    /// NET-29 (#467): [`Self::fetch_from_observing_path`] with a byte-stall
    /// watchdog. The fetch fails once `byte_stall` passes without a single
    /// payload-byte progress event from iroh-blobs' own fetch stream — not a
    /// total-duration timeout, so a slow but moving relay transfer is never
    /// cut. On a stall the progress stream owner is destroyed first and the
    /// shared connection is retired from the reusable slot; it is closed
    /// immediately only if this caller is the sole lease holder, preserving
    /// concurrent healthy streams sharing the same connection.
    ///
    /// #1270: `provider` is the address the requester reported for this fetch. It is dialed for
    /// this fetch only (relays outside this endpoint's own set dropped) and never written to the
    /// shared address book, so it cannot change how this endpoint reaches anyone else.
    pub async fn fetch_from_observing_path_with_stall<F>(
        &self,
        provider: &PeerAddr,
        hash: [u8; 32],
        byte_stall: Duration,
        on_connected: F,
    ) -> Result<()>
    where
        F: FnOnce(crate::ConnectionStatus),
    {
        self.fetch_from_with_stall_inner(provider, hash, byte_stall, on_connected, |_| {
            std::future::ready(())
        })
        .await
    }

    /// Test seam: identical to [`Self::fetch_from_observing_path_with_stall`]
    /// with an async progress hook invoked on every payload-byte progress
    /// event so tests can deterministically latch a live transfer without
    /// fixed sleeps.
    #[doc(hidden)]
    pub async fn fetch_from_with_stall_and_progress_hook<F, H, Fut>(
        &self,
        provider: &PeerAddr,
        hash: [u8; 32],
        byte_stall: Duration,
        on_connected: F,
        on_progress: H,
    ) -> Result<()>
    where
        F: FnOnce(crate::ConnectionStatus),
        H: FnMut(u64) -> Fut,
        Fut: Future<Output = ()>,
    {
        self.fetch_from_with_stall_inner(provider, hash, byte_stall, on_connected, on_progress)
            .await
    }

    async fn fetch_from_with_stall_inner<F, H, Fut>(
        &self,
        provider: &PeerAddr,
        hash: [u8; 32],
        byte_stall: Duration,
        on_connected: F,
        on_progress: H,
    ) -> Result<()>
    where
        F: FnOnce(crate::ConnectionStatus),
        H: FnMut(u64) -> Fut,
        Fut: Future<Output = ()>,
    {
        let peer = provider.node_id();
        let leased = self
            .transport
            .connect_leased(peer, Some(provider), crate::ALPN_BLOBS)
            .await
            .map_err(|e| TransportError::Io(format!("connect for fetch: {e}")))?;
        on_connected(leased.path_status());
        let progress = self
            .store
            .remote()
            .fetch(leased.conn.clone(), Hash::from_bytes(hash));
        let res = drive_with_stall_leased(
            progress,
            &self.transport,
            &leased,
            peer,
            byte_stall,
            on_progress,
        )
        .await;
        drop(leased);
        res
    }

    /// #851: fetch only the byte `ranges` of `hash` from `peer`, plus the blob's last chunk so its
    /// total size is verified too. Every byte that arrives is verified against `hash` by iroh-blobs'
    /// bao streaming; ranges are widened to whole 16 KiB chunk groups (the store's verification
    /// unit). Returns the verified total size and the verified bytes that cover `ranges`, as
    /// `(offset, bytes)` pieces in ascending order.
    ///
    /// The partial blob is held by a temp tag for the duration, so the store's periodic GC (which
    /// only protects active Flow grants) cannot collect it between the get and the export.
    ///
    /// #1270: `provider` is dialed as in [`Self::fetch_from_observing_path_with_stall`].
    pub async fn fetch_byte_ranges(
        &self,
        provider: &PeerAddr,
        hash: [u8; 32],
        ranges: &[std::ops::Range<u64>],
        byte_stall: Duration,
    ) -> Result<(u64, Vec<(u64, Vec<u8>)>)> {
        use futures_core::Stream;
        use iroh_blobs::api::proto::ExportRangesItem;
        use iroh_blobs::protocol::{ChunkRanges, ChunkRangesExt, GetRequest};
        use iroh_blobs::{BlobFormat, HashAndFormat};

        let h = Hash::from_bytes(hash);
        let _hold = self
            .store
            .tags()
            .temp_tag(HashAndFormat {
                hash: h,
                format: BlobFormat::Raw,
            })
            .await
            .map_err(|e| TransportError::Io(format!("temp tag {h}: {e}")))?;
        let mut wanted = ChunkRanges::last_chunk();
        let mut groups: Vec<std::ops::Range<u64>> = Vec::new();
        for r in ranges.iter().filter(|r| r.start < r.end) {
            let start = r.start / GROUP_BYTES * GROUP_BYTES;
            let end = r.end.div_ceil(GROUP_BYTES) * GROUP_BYTES;
            wanted |= ChunkRanges::bytes(start..end);
            groups.push(start..end);
        }
        groups.sort_by_key(|g| g.start);
        groups.dedup();
        let peer = provider.node_id();
        let leased = self
            .transport
            .connect_leased(peer, Some(provider), crate::ALPN_BLOBS)
            .await
            .map_err(|e| TransportError::Io(format!("connect for ranged fetch: {e}")))?;
        let request = GetRequest::builder().root(wanted).build(h);
        let progress = self
            .store
            .remote()
            .execute_get(leased.conn.clone(), request);
        drive_with_stall_leased(progress, &self.transport, &leased, peer, byte_stall, |_| {
            std::future::ready(())
        })
        .await?;
        drop(leased);

        // The size comes from the store's status: the last chunk was part of the request, so it is
        // the verified size (a partial export emits no `Size` item).
        let size = match self
            .store
            .blobs()
            .status(h)
            .await
            .map_err(|e| TransportError::Io(format!("status of {h}: {e}")))?
        {
            iroh_blobs::api::proto::BlobStatus::Complete { size } => size,
            iroh_blobs::api::proto::BlobStatus::Partial { size: Some(size) } => size,
            other => {
                return Err(TransportError::Io(format!(
                    "ranged fetch of {h}: size not verified ({other:?})"
                )))
            }
        };
        let mut pieces: Vec<(u64, Vec<u8>)> = Vec::new();
        for group in groups {
            let export = self.store.blobs().export_ranges(h, group);
            let mut items = std::pin::pin!(export.stream());
            while let Some(item) = std::future::poll_fn(|cx| items.as_mut().poll_next(cx)).await {
                match item {
                    ExportRangesItem::Size(_) => {}
                    ExportRangesItem::Data(leaf) => match pieces.last_mut() {
                        Some((off, buf)) if *off + buf.len() as u64 == leaf.offset => {
                            buf.extend_from_slice(&leaf.data)
                        }
                        Some((off, buf)) if leaf.offset < *off + buf.len() as u64 => {
                            // Overlapping groups (two ranges in the same group): keep the first copy.
                        }
                        _ => pieces.push((leaf.offset, leaf.data.to_vec())),
                    },
                    ExportRangesItem::Error(e) => {
                        return Err(TransportError::Io(format!("export ranges of {h}: {e}")))
                    }
                }
            }
        }
        Ok((size, pieces))
    }

    /// Export a (complete) blob from the store to a file.
    ///
    /// #1306: the bytes go to [`export_temp_path`] first and are renamed onto
    /// `dest` only once complete and synced, so a file named `dest` is always
    /// whole. The store writes its target in place: an export cut short (disk
    /// full, process killed) used to leave a truncated file under the final
    /// name, and callers take that name to mean "complete".
    pub async fn export_to(&self, hash: [u8; 32], dest: &Path) -> Result<()> {
        let tmp = export_temp_path(dest);
        let _ = std::fs::remove_file(&tmp);
        let res = async {
            self.store
                .blobs()
                .export(Hash::from_bytes(hash), &tmp)
                .await
                .map_err(|e| TransportError::Io(format!("export to {dest:?}: {e}")))?;
            // Write access: Windows refuses to flush a read-only handle.
            std::fs::OpenOptions::new()
                .write(true)
                .open(&tmp)
                .and_then(|f| f.sync_all())
                .map_err(|e| TransportError::Io(format!("sync {tmp:?}: {e}")))?;
            std::fs::rename(&tmp, dest)
                .map_err(|e| TransportError::Io(format!("rename {tmp:?} -> {dest:?}: {e}")))
        }
        .await;
        if res.is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
        res
    }

    /// Import a file into the store so peers can fetch it (backup client
    /// side). Returns an error if the content hash does not match.
    pub async fn import(&self, hash: [u8; 32], path: &Path) -> Result<()> {
        let tag = self
            .store
            .blobs()
            .add_path(path)
            .await
            .map_err(|e| TransportError::Io(format!("import {path:?}: {e}")))?;
        if tag.hash != Hash::from_bytes(hash) {
            return Err(TransportError::Io(format!(
                "content of {path:?} does not match its declared hash"
            )));
        }
        Ok(())
    }

    /// Parse a native iroh-blobs ticket into its provider address and hash. Nothing is
    /// registered (#1270): pass the address to the fetch that uses it. The caller must compare
    /// the hash to its durable Flow grant.
    pub fn parse_blob_ticket(ticket: &str) -> Result<(PeerAddr, [u8; 32])> {
        let ticket = ticket
            .parse::<BlobTicket>()
            .map_err(|e| TransportError::Io(format!("invalid blob ticket: {e}")))?;
        let hash = *ticket.hash().as_bytes();
        Ok((PeerAddr::from_endpoint_addr(ticket.addr().clone()), hash))
    }

    /// Bytes of this blob already present locally (0 = nothing yet).
    /// Diagnostics + the resume test's evidence that a restart kept data.
    pub async fn local_bytes(&self, hash: [u8; 32]) -> Result<u64> {
        let info = self
            .store
            .remote()
            .local(Hash::from_bytes(hash))
            .await
            .map_err(|e| TransportError::Io(format!("local info: {e}")))?;
        Ok(info.local_bytes())
    }

    /// Bytes of `range` of this blob present locally. Unlike [`Self::local_bytes`], which
    /// totals every range held, this says whether one specific stretch is still all there —
    /// e.g. that a retained partial's prefix survived, however much was written after it.
    pub async fn local_bytes_in(&self, hash: [u8; 32], range: std::ops::Range<u64>) -> Result<u64> {
        use iroh_blobs::protocol::{ChunkRanges, ChunkRangesExt, GetRequest};

        let request = GetRequest::builder()
            .root(ChunkRanges::bytes(range))
            .build(Hash::from_bytes(hash));
        let info = self
            .store
            .remote()
            .local_for_request(request)
            .await
            .map_err(|e| TransportError::Io(format!("local info: {e}")))?;
        Ok(info.local_bytes())
    }

    /// Where a store for `data_dir` lives (one fixed layout, so restarts
    /// find the same partial data).
    pub fn store_dir(data_dir: &Path) -> PathBuf {
        data_dir.join("blobs")
    }

    /// #1260: wait until the store has no running work — its per-blob entities then unload and
    /// close their data files (iroh-blobs' entity manager drops idle entities).
    pub async fn wait_idle(&self) {
        let _ = self.store.wait_idle().await;
    }

    /// Shut down serving (if any) and flush the store.
    pub async fn close(mut self) {
        if let Some(router) = self.router.take() {
            let _ = router.shutdown().await;
        }
        let _ = self.store.shutdown().await;
    }
}

/// #851: iroh-blobs verifies in 16 KiB chunk groups (`IROH_BLOCK_SIZE`); ranged requests are
/// widened to whole groups so every piece we export is a complete, verified group.
pub(crate) const GROUP_BYTES: u64 = 16 * 1024;

enum StallDriveOutcome {
    Done,
    Err(TransportError),
    Stalled,
}

async fn drive_progress_until_stall<F, Fut>(
    progress: iroh_blobs::api::remote::GetProgress,
    peer: crate::NodeId,
    byte_stall: Duration,
    mut on_bytes: F,
) -> StallDriveOutcome
where
    F: FnMut(u64) -> Fut,
    Fut: Future<Output = ()>,
{
    use futures_core::Stream;
    use iroh_blobs::api::remote::GetProgressItem;

    // Own the pinned progress stream in a Box so dropping `items` on timeout
    // destroys the underlying Get future and its `noq::RecvStream` (sending
    // STOP_SENDING) before any connection retirement decision runs.
    let mut items = Box::pin(progress.stream());
    loop {
        let next = tokio::time::timeout(
            byte_stall,
            std::future::poll_fn(|cx| items.as_mut().poll_next(cx)),
        )
        .await;
        match next {
            Ok(Some(GetProgressItem::Progress(bytes))) => {
                on_bytes(bytes).await;
                continue;
            }
            Ok(Some(GetProgressItem::Done(_))) => return StallDriveOutcome::Done,
            Ok(Some(GetProgressItem::Error(e))) => {
                return StallDriveOutcome::Err(TransportError::Io(format!(
                    "fetch from {peer:?}: {e}"
                )));
            }
            Ok(None) => {
                return StallDriveOutcome::Err(TransportError::Io(format!(
                    "fetch from {peer:?}: progress stream closed without a result"
                )));
            }
            Err(_) => {
                drop(items);
                return StallDriveOutcome::Stalled;
            }
        }
    }
}

/// Shared-connection NET-29 byte-stall watchdog: destroys the progress stream
/// owner first, then retires the stalled connection via
/// [`IrohTransport::retire_stalled_leased`] so concurrent healthy streams on
/// the same connection are not killed.
async fn drive_with_stall_leased<F, Fut>(
    progress: iroh_blobs::api::remote::GetProgress,
    transport: &IrohTransport,
    leased: &crate::iroh_impl::LeasedConnection,
    peer: crate::NodeId,
    byte_stall: Duration,
    on_bytes: F,
) -> Result<()>
where
    F: FnMut(u64) -> Fut,
    Fut: Future<Output = ()>,
{
    match drive_progress_until_stall(progress, peer, byte_stall, on_bytes).await {
        StallDriveOutcome::Done => Ok(()),
        StallDriveOutcome::Err(e) => Err(e),
        StallDriveOutcome::Stalled => {
            transport.retire_stalled_leased(leased);
            Err(TransportError::Io(format!(
                "fetch from {peer:?}: stalled, no payload bytes for {byte_stall:?}"
            )))
        }
    }
}

/// NET-29 (#467) byte-stall watchdog for exclusive (non-pooled) connections
/// (`pull_observed`, `VideoRangeStream`): destroys the progress stream owner
/// first, then closes the exclusive connection so the next attempt redials.
pub(crate) async fn drive_with_stall(
    progress: iroh_blobs::api::remote::GetProgress,
    conn: &Connection,
    peer: crate::NodeId,
    byte_stall: Duration,
    mut on_bytes: impl FnMut(u64),
) -> Result<()> {
    match drive_progress_until_stall(progress, peer, byte_stall, move |b| {
        on_bytes(b);
        std::future::ready(())
    })
    .await
    {
        StallDriveOutcome::Done => Ok(()),
        StallDriveOutcome::Err(e) => Err(e),
        StallDriveOutcome::Stalled => {
            conn.close(0u32.into(), b"fetch stalled");
            Err(TransportError::Io(format!(
                "fetch from {peer:?}: stalled, no payload bytes for {byte_stall:?}"
            )))
        }
    }
}

/// Suffix of a blob export still in progress (#1306): [`Blobs::export_to`]
/// writes `<dest>.export` and renames it onto `dest` when complete. Residue
/// sweeps treat a leftover one as a partial file.
pub const EXPORT_TEMP_SUFFIX: &str = ".export";

/// Where [`Blobs::export_to`] writes before the rename: `dest` plus
/// [`EXPORT_TEMP_SUFFIX`], in the same directory (the rename stays on one volume).
pub fn export_temp_path(dest: &Path) -> PathBuf {
    let mut name = dest
        .file_name()
        .map(|n| n.to_os_string())
        .unwrap_or_default();
    name.push(EXPORT_TEMP_SUFFIX);
    dest.with_file_name(name)
}

#[cfg(test)]
mod pull_observed_tests {
    use super::*;
    use crate::{IrohTransport, TransportConfig};
    use std::sync::{Arc, Mutex};

    /// 提供方 + 一个 2 MiB 的确定性载荷；返回 (传输端点, blobs, 内容哈希, ticket, 载荷)。
    async fn provider(dir: &Path) -> (IrohTransport, Blobs, [u8; 32], String, Vec<u8>) {
        let tp = IrohTransport::bind(TransportConfig::loopback(
            vec![crate::ALPN_BLOBS.to_owned()],
        ))
        .await
        .unwrap();
        let mut data = Vec::with_capacity(2 * 1024 * 1024);
        let mut s: u64 = 0x5EED_0953_0000_0001;
        while data.len() < 2 * 1024 * 1024 {
            s ^= s << 13;
            s ^= s >> 7;
            s ^= s << 17;
            data.extend_from_slice(&s.to_le_bytes());
        }
        let src = dir.join("original.bin");
        std::fs::write(&src, &data).unwrap();
        let hash = *blake3::hash(&data).as_bytes();
        let mut blobs = Blobs::open(&tp, &dir.join("provider-store")).await.unwrap();
        blobs.serve();
        let ticket = blobs.push(hash, &src).await.unwrap();
        (tp, blobs, hash, ticket, data)
    }

    /// 进度回调被调用（单调不减、末值 = 载荷长度），成功后导出内容与哈希一致。
    #[tokio::test(flavor = "multi_thread")]
    async fn pull_observed_reports_progress_and_exports_verified_content() {
        let dir = tempfile::tempdir().unwrap();
        let (_tp, _provider, hash, ticket, data) = provider(dir.path()).await;

        let rx_tp =
            IrohTransport::bind(TransportConfig::loopback(
                vec![crate::ALPN_BLOBS.to_owned()],
            ))
            .await
            .unwrap();
        let rx = Blobs::open(&rx_tp, &dir.path().join("receiver-store"))
            .await
            .unwrap();
        let dest = dir.path().join("out.bin");

        let seen = Arc::new(Mutex::new(Vec::<u64>::new()));
        let sink = seen.clone();
        let got = rx
            .pull_observed(&ticket, &dest, Duration::from_secs(20), move |b| {
                sink.lock().unwrap().push(b)
            })
            .await
            .unwrap();

        assert_eq!(got, hash, "returned hash is the content BLAKE3");
        let exported = std::fs::read(&dest).unwrap();
        assert_eq!(exported.len(), data.len());
        assert_eq!(*blake3::hash(&exported).as_bytes(), hash);

        let seen = seen.lock().unwrap().clone();
        assert!(!seen.is_empty(), "progress callback was never called");
        assert!(
            seen.windows(2).all(|w| w[0] <= w[1]),
            "progress went backwards: {seen:?}"
        );
        assert_eq!(*seen.last().unwrap(), data.len() as u64);
        rx.close().await;
    }
}

#[cfg(test)]
mod try_reference_and_gc_tests {
    use super::*;
    use crate::{IrohTransport, TransportConfig};
    use std::io::{BufWriter, Write};

    fn loopback_blobs() -> TransportConfig {
        TransportConfig::loopback(vec![crate::ALPN_BLOBS.to_owned()])
    }

    struct StoreDiskUsage {
        data_bytes: u64,
        outboard_bytes: u64,
        total_bytes: u64,
    }

    fn walk_store_bytes(dir: &Path) -> StoreDiskUsage {
        let mut usage = StoreDiskUsage {
            data_bytes: 0,
            outboard_bytes: 0,
            total_bytes: 0,
        };
        let mut stack = vec![dir.to_path_buf()];
        while let Some(cur) = stack.pop() {
            let Ok(entries) = std::fs::read_dir(&cur) else {
                continue;
            };
            for entry in entries.flatten() {
                let path = entry.path();
                if path.is_dir() {
                    stack.push(path);
                } else {
                    let len = entry.metadata().map(|m| m.len()).unwrap_or(0);
                    usage.total_bytes += len;
                    if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
                        if ext == "data" {
                            usage.data_bytes += len;
                        } else if ext == "obao4" {
                            usage.outboard_bytes += len;
                        }
                    }
                }
            }
        }
        usage
    }

    fn write_non_sparse_file(path: &Path, total_bytes: u64, seed: u64) -> [u8; 32] {
        let mut pattern = Vec::with_capacity(1024 * 1024);
        let mut s = seed;
        while pattern.len() < 1024 * 1024 {
            s ^= s << 13;
            s ^= s >> 7;
            s ^= s << 17;
            pattern.extend_from_slice(&s.to_le_bytes());
        }
        let file = std::fs::File::create(path).expect("create test video");
        let mut writer = BufWriter::with_capacity(4 * 1024 * 1024, file);
        let mut hasher = blake3::Hasher::new();
        let mut remaining = total_bytes;
        while remaining > 0 {
            let chunk = usize::try_from(remaining.min(pattern.len() as u64)).expect("chunk");
            writer.write_all(&pattern[..chunk]).expect("write chunk");
            hasher.update(&pattern[..chunk]);
            remaining -= chunk as u64;
        }
        writer.flush().expect("flush");
        writer
            .into_inner()
            .expect("inner")
            .sync_all()
            .expect("sync");
        *hasher.finalize().as_bytes()
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn push_1gib_uses_try_reference_1x_disk_and_counter_proof_copy_grows_storage() {
        const ONE_GIB: u64 = 1024 * 1024 * 1024;
        let dir = tempfile::tempdir().unwrap();
        let originals = dir.path().join("originals");
        std::fs::create_dir_all(&originals).unwrap();
        let video_path = originals.join("clip_1gib.mp4");
        let hash = write_non_sparse_file(&video_path, ONE_GIB, 0x5EED_2263_0000_0001);

        let tp = IrohTransport::bind(loopback_blobs()).await.unwrap();
        let ref_store_dir = dir.path().join("ref-blobs");
        let blobs = Blobs::open(&tp, &ref_store_dir).await.unwrap();
        let ticket = blobs.push(hash, &video_path).await.unwrap();
        let (_, ticket_hash) = Blobs::parse_blob_ticket(&ticket).unwrap();
        assert_eq!(ticket_hash, hash);
        blobs.wait_idle().await;

        let ref_usage = walk_store_bytes(&ref_store_dir);
        assert_eq!(
            ref_usage.data_bytes, 0,
            "TryReference must store zero copied .data payload bytes"
        );
        assert!(
            ref_usage.outboard_bytes > 0 && ref_usage.outboard_bytes < 8 * 1024 * 1024,
            "expected ~4 MiB .obao4 outboard for 1 GiB video, got {}",
            ref_usage.outboard_bytes
        );
        assert!(
            ref_usage.total_bytes < 32 * 1024 * 1024,
            "TryReference blob store total bytes must stay < 32 MiB, got {} bytes",
            ref_usage.total_bytes
        );
        blobs.close().await;

        // Counter-proof: ImportMode::Copy duplicates the 1 GiB payload into `.data` inside blobs/.
        let copy_store_dir = dir.path().join("copy-blobs");
        let copy_store = FsStore::load(&copy_store_dir).await.unwrap();
        let _tag = copy_store
            .blobs()
            .add_path_with_opts(AddPathOptions {
                path: video_path.clone(),
                mode: ImportMode::Copy,
                format: BlobFormat::Raw,
            })
            .temp_tag()
            .await
            .unwrap();
        let _ = copy_store.wait_idle().await;

        let copy_usage = walk_store_bytes(&copy_store_dir);
        assert!(
            copy_usage.data_bytes >= ONE_GIB,
            "counter-proof ImportMode::Copy must create >= 1 GiB payload copy in store (got {})",
            copy_usage.data_bytes
        );
        assert!(
            copy_usage.total_bytes >= ONE_GIB,
            "counter-proof ImportMode::Copy total store bytes must grow >= 1 GiB (got {})",
            copy_usage.total_bytes
        );
        let _ = copy_store.shutdown().await;
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn push_bounded_playback_tags_and_ttl_gc_reclaim_outboards_without_deleting_originals() {
        let dir = tempfile::tempdir().unwrap();
        let originals = dir.path().join("originals");
        std::fs::create_dir_all(&originals).unwrap();
        let p1 = originals.join("v1.mp4");
        let p2 = originals.join("v2.mp4");
        let p3 = originals.join("v3.mp4");
        let h1 = write_non_sparse_file(&p1, 512 * 1024, 0x11);
        let h2 = write_non_sparse_file(&p2, 512 * 1024, 0x22);
        let h3 = write_non_sparse_file(&p3, 512 * 1024, 0x33);

        let tp = IrohTransport::bind(loopback_blobs()).await.unwrap();
        let store_dir = dir.path().join("gc-blobs");
        let blobs = Blobs::open_with_playback_gc(
            &tp,
            &store_dir,
            PlaybackGcConfig {
                gc_interval: Duration::from_millis(80),
                tag_ttl: Duration::from_secs(60),
                max_tags: 2,
                max_outboard_bytes: 16 * 1024 * 1024,
            },
        )
        .await
        .unwrap();

        blobs.push(h1, &p1).await.unwrap();
        blobs.push(h2, &p2).await.unwrap();
        blobs.push(h3, &p3).await.unwrap();
        assert_eq!(
            blobs.playback_tag_count(),
            2,
            "max_tags=2 must evict oldest transient playback tag"
        );

        let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
        loop {
            if blobs.local_bytes(h1).await.unwrap() == 0 {
                break;
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "GC did not reclaim evicted playback tag h1 in time"
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert!(blobs.local_bytes(h2).await.unwrap() > 0);
        assert!(blobs.local_bytes(h3).await.unwrap() > 0);
        assert!(p1.exists(), "originals/v1.mp4 must never be removed by GC");
        blobs.close().await;

        // TTL expiry reclaims remaining playback tags and outboards.
        let ttl_dir = dir.path().join("ttl-blobs");
        let ttl_blobs = Blobs::open_with_playback_gc(
            &tp,
            &ttl_dir,
            PlaybackGcConfig {
                gc_interval: Duration::from_millis(80),
                tag_ttl: Duration::from_millis(120),
                max_tags: 8,
                max_outboard_bytes: 16 * 1024 * 1024,
            },
        )
        .await
        .unwrap();
        ttl_blobs.push(h1, &p1).await.unwrap();
        let ttl_deadline = tokio::time::Instant::now() + Duration::from_secs(20);
        loop {
            if ttl_blobs.playback_tag_count() == 0 && ttl_blobs.local_bytes(h1).await.unwrap() == 0
            {
                break;
            }
            assert!(
                tokio::time::Instant::now() < ttl_deadline,
                "TTL + periodic GC did not reclaim playback tag & outboard in time"
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert!(
            p1.exists(),
            "originals/v1.mp4 must stay intact after TTL GC"
        );
        ttl_blobs.close().await;
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn active_playback_lease_prevents_ttl_and_lru_gc_until_idle() {
        let dir = tempfile::tempdir().unwrap();
        let originals = dir.path().join("originals");
        std::fs::create_dir_all(&originals).unwrap();
        let p1 = originals.join("long_play.mp4");
        let p2 = originals.join("other.mp4");
        let h1 = write_non_sparse_file(&p1, 512 * 1024, 0x44);
        let h2 = write_non_sparse_file(&p2, 512 * 1024, 0x55);

        let tp = IrohTransport::bind(loopback_blobs()).await.unwrap();
        let store_dir = dir.path().join("active-gc-blobs");
        let blobs = Blobs::open_with_playback_gc(
            &tp,
            &store_dir,
            PlaybackGcConfig {
                gc_interval: Duration::from_millis(40),
                tag_ttl: Duration::from_millis(120),
                max_tags: 1,
                max_outboard_bytes: 16 * 1024 * 1024,
            },
        )
        .await
        .unwrap();

        blobs.push(h1, &p1).await.unwrap();
        let lease = blobs.acquire_playback_lease(h1);
        // Pushing h2 with max_tags=1 must NOT evict h1 while playback is active.
        blobs.push(h2, &p2).await.unwrap();
        assert_eq!(blobs.playback_tag_count(), 2);

        // Wait well past 3x tag_ttl and multiple GC sweeps: h1 must remain pinned.
        tokio::time::sleep(Duration::from_millis(380)).await;
        assert!(
            blobs.local_bytes(h1).await.unwrap() > 0,
            "actively played blob must not be evicted past TTL during playback"
        );
        assert!(
            blobs.playback_tag_count() >= 1,
            "active playback lease must stay retained"
        );

        // Once playback stops (lease dropped), idle TTL expires and GC reclaims h1.
        drop(lease);
        let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
        loop {
            if blobs.playback_tag_count() == 0 && blobs.local_bytes(h1).await.unwrap() == 0 {
                break;
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "idle playback blob was not reclaimed after playback ended"
            );
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
        assert!(p1.exists(), "originals/long_play.mp4 must stay intact");
        blobs.close().await;
    }
}
