//! iroh-backed implementation of the [`Transport`] trait (ADR-001).
//!
//! All iroh types stay private to this module; the public surface exposes
//! only opaque wrappers ([`PeerAddr`], [`Incoming`], [`BiStream`]).

use std::collections::HashMap;
use std::fmt;
use std::future::Future;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Weak};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};

use iroh::endpoint::{presets, Connection, ReadExactError, RecvStream, SendStream};
use iroh::{Endpoint, EndpointAddr, EndpointId, RelayMode, RelayUrl, SecretKey, TransportAddr};

use crate::conninfo::{classify, status_of_live, ConnInfo, ConnectionStatus, PathFacts};
use crate::{NodeId, Result, Transport, TransportError};

/// Construction inputs, mapped from the daemon `Config` (T-004): the daemon
/// passes `Config.relay_urls` in here. Address lookup (发现) stays on n0
/// public infrastructure for MVP per ADR-009 (Phase 2: self-hosted pkarr);
/// `Config.rendezvous_url` is retired (#1041: accepted and ignored).
#[derive(Debug, Clone)]
pub struct TransportConfig {
    /// Custom relay servers. Empty = n0 default relays (when `n0_services`
    /// is on) or fully relay-less (when off).
    pub relay_urls: Vec<String>,
    /// Use n0 public infrastructure defaults (relays + address lookup).
    /// Off = offline mode: only peers registered via [`IrohTransport::add_peer`]
    /// are reachable — what tests and LAN-only setups need.
    pub n0_services: bool,
    /// Stable identity key (32 bytes). `None` = fresh ephemeral key.
    pub secret_key: Option<[u8; 32]>,
    /// ALPNs accepted when listening (e.g. [`crate::ALPN_CTRL`]).
    pub alpns: Vec<String>,
    /// UDP bind address. `None` = OS-assigned port.
    pub bind_addr: Option<SocketAddr>,
}

impl TransportConfig {
    /// Production shape: endpoints from the daemon config (T-004).
    pub fn from_endpoints(relay_urls: Vec<String>, alpns: Vec<String>) -> Self {
        Self {
            relay_urls,
            n0_services: true,
            secret_key: None,
            alpns,
            bind_addr: None,
        }
    }

    /// Offline loopback shape: no relays, no address lookup, random 127.0.0.1 port.
    /// Fully self-contained — CI runs this without network access and without
    /// triggering macOS application firewall prompts (#2410).
    pub fn loopback(alpns: Vec<String>) -> Self {
        Self {
            relay_urls: Vec::new(),
            n0_services: false,
            secret_key: None,
            alpns,
            bind_addr: Some(SocketAddr::from(([127, 0, 0, 1], 0))),
        }
    }

    /// Offline wildcard shape: no relays, no address lookup, OS-assigned
    /// wildcard port (`bind_addr: None`). Used by LAN-only setups (`CtrlConfig.offline`)
    /// that must remain reachable across devices on the local network (#2410).
    pub fn offline(alpns: Vec<String>) -> Self {
        Self {
            relay_urls: Vec::new(),
            n0_services: false,
            secret_key: None,
            alpns,
            bind_addr: None,
        }
    }
}

/// Opaque peer address bundle (identity key + direct addresses + relay URL).
/// Obtained from [`IrohTransport::local_addr`] and handed to the other side —
/// in-process for now; pairing tickets serialize this in T-031.
#[derive(Debug, Clone)]
pub struct PeerAddr(EndpointAddr);

impl PeerAddr {
    pub fn from_endpoint_addr(addr: EndpointAddr) -> Self {
        Self(addr)
    }

    pub(crate) fn into_endpoint_addr(self) -> EndpointAddr {
        self.0
    }

    #[cfg(all(test, feature = "mobile-ffi"))]
    pub(crate) fn has_addrs(&self) -> bool {
        !self.0.addrs.is_empty()
    }

    /// Address of `node` reachable via `relay` (pairing link `r=`), or with no
    /// address hints at all (`relay = None`: iroh resolves it through address
    /// lookup when the endpoint has n0 services on).
    pub fn from_node_relay(node: NodeId, relay: Option<&str>) -> Result<Self> {
        let mut addr = EndpointAddr::from(endpoint_id(node)?);
        if let Some(relay) = relay {
            let url: RelayUrl = relay.parse().map_err(|e| {
                TransportError::InvalidPairLink(format!("relay url {relay:?}: {e}"))
            })?;
            addr.addrs.insert(TransportAddr::Relay(url));
        }
        Ok(Self(addr))
    }

    pub fn node_id(&self) -> NodeId {
        NodeId(*self.0.id.as_bytes())
    }

    /// First relay URL, if any. Pairing QR (H-10b rework): the QR's `a=`
    /// param used to carry the full PeerAddr (id + relay + direct IPs,
    /// 100–180 chars base64) — too dense to scan. Now the QR carries just
    /// the relay URL (`r=`), and the Android side rebuilds the token.
    pub fn relay_url(&self) -> Option<String> {
        self.0.addrs.iter().find_map(|a| match a {
            TransportAddr::Relay(u) => Some(u.to_string()),
            _ => None,
        })
    }
}

/// Compact URL-safe token (base64url over the serialized address) — what
/// pairing QR codes carry so a scan connects without any discovery
/// service (the serialization T-020 predicted T-031 would need; landed
/// during the dogfood smoke that proved discovery can't be relied on).
impl fmt::Display for PeerAddr {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        use base64::Engine as _;
        let json = serde_json::to_vec(&self.0).map_err(|_| fmt::Error)?;
        write!(
            f,
            "{}",
            base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(json)
        )
    }
}

impl std::str::FromStr for PeerAddr {
    type Err = TransportError;

    fn from_str(s: &str) -> Result<Self> {
        use base64::Engine as _;
        let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .decode(s.trim())
            .map_err(|_| TransportError::InvalidNodeId)?;
        let addr: EndpointAddr =
            serde_json::from_slice(&bytes).map_err(|_| TransportError::InvalidNodeId)?;
        Ok(PeerAddr(addr))
    }
}

/// Connections unused for this duration are explicitly closed by the cache reaper.
const CONNECTION_IDLE_TIMEOUT: Duration = Duration::from_secs(120);

/// Monotonic clock provider (production uses [`Instant::now`]; tests may inject
/// a deterministic monotonic clock).
pub type MonotonicClock = Arc<dyn Fn() -> Instant + Send + Sync>;

/// Test-only async hook invoked after a raw QUIC dial finishes and before the
/// new connection is inserted into [`OutboundTable`].
#[doc(hidden)]
pub type BeforeInsertHook =
    Arc<dyn Fn(NodeId, &str) -> Pin<Box<dyn Future<Output = ()> + Send>> + Send + Sync>;

#[derive(Clone, Debug, Eq, Hash, PartialEq)]
struct ConnectionKey {
    peer: NodeId,
    alpn: String,
}

impl ConnectionKey {
    fn new(peer: NodeId, alpn: &str) -> Self {
        Self {
            peer,
            alpn: alpn.to_owned(),
        }
    }
}

struct ReusableSlot {
    stable_id: usize,
}

struct OutboundRecord {
    peer: NodeId,
    /// `Some` = reusable pool entry; `None` = desktop `dial_dedicated` connection.
    key: Option<ConnectionKey>,
    /// Marked true when replaced by redial or retired on stall.
    superseded: bool,
    /// Close reason executed outside the lock when the tail lease drops.
    close_when_idle: Option<&'static [u8]>,
    /// `peer_epochs[peer]` snapshot captured when the dial started.
    epoch: u64,
    conn: Connection,
    active_leases: usize,
    last_idle_at: Instant,
}

/// Single-lock outbound connection ledger separating reusable `(peer, ALPN)`
/// slots from all live outbound connections (`stable_id`) and monotonic peer
/// revocation epochs (`peer_epochs`).
#[derive(Default)]
struct OutboundTable {
    reusable: HashMap<ConnectionKey, ReusableSlot>,
    live_outbound: HashMap<usize, OutboundRecord>,
    peer_epochs: HashMap<NodeId, u64>,
}

struct EvictedConnection {
    peer: NodeId,
    alpn: String,
    idle_ms: u128,
    conn: Connection,
}

enum InsertReusableOutcome {
    Inserted {
        stable_id: usize,
        replaced_to_close: Option<(Connection, &'static [u8])>,
    },
    EpochMismatch,
}

enum InsertDedicatedOutcome {
    Inserted { stable_id: usize },
    EpochMismatch,
}

struct AcquireReusableResult {
    hit: Option<(usize, Connection)>,
    stale_to_close: Option<(Connection, &'static [u8])>,
}

impl OutboundTable {
    fn epoch_of(&self, peer: NodeId) -> u64 {
        self.peer_epochs.get(&peer).copied().unwrap_or(0)
    }

    fn acquire_reusable_at(
        &mut self,
        peer: NodeId,
        alpn: &str,
        expected_epoch: u64,
    ) -> AcquireReusableResult {
        let key = ConnectionKey::new(peer, alpn);
        let Some(slot) = self.reusable.get(&key).map(|s| s.stable_id) else {
            return AcquireReusableResult {
                hit: None,
                stale_to_close: None,
            };
        };
        let current_epoch = self.epoch_of(peer);
        let is_live = match self.live_outbound.get_mut(&slot) {
            Some(rec)
                if rec.conn.close_reason().is_none()
                    && !rec.superseded
                    && rec.epoch == current_epoch
                    && current_epoch == expected_epoch =>
            {
                rec.active_leases += 1;
                return AcquireReusableResult {
                    hit: Some((slot, rec.conn.clone())),
                    stale_to_close: None,
                };
            }
            Some(_) => false,
            None => false,
        };
        debug_assert!(!is_live);
        if current_epoch != expected_epoch {
            return AcquireReusableResult {
                hit: None,
                stale_to_close: None,
            };
        }
        self.reusable.remove(&key);
        let stale_to_close = if self
            .live_outbound
            .get(&slot)
            .is_some_and(|rec| rec.active_leases == 0)
        {
            self.live_outbound.remove(&slot).and_then(|rec| {
                if rec.conn.close_reason().is_none() {
                    let reason = rec.close_when_idle.unwrap_or(b"connection superseded");
                    Some((rec.conn, reason))
                } else {
                    None
                }
            })
        } else {
            None
        };
        AcquireReusableResult {
            hit: None,
            stale_to_close,
        }
    }

    fn insert_reusable(
        &mut self,
        peer: NodeId,
        alpn: &str,
        dial_epoch: u64,
        conn: Connection,
        now: Instant,
    ) -> InsertReusableOutcome {
        if self.epoch_of(peer) != dial_epoch {
            return InsertReusableOutcome::EpochMismatch;
        }
        let key = ConnectionKey::new(peer, alpn);
        let stable_id = conn.stable_id();
        let mut replaced_to_close = None;
        if let Some(old_slot) = self
            .reusable
            .insert(key.clone(), ReusableSlot { stable_id })
        {
            if old_slot.stable_id != stable_id {
                if let Some(old) = self.live_outbound.get_mut(&old_slot.stable_id) {
                    old.superseded = true;
                    if old.active_leases == 0 {
                        if let Some(removed) = self.live_outbound.remove(&old_slot.stable_id) {
                            if removed.conn.close_reason().is_none() {
                                let reason =
                                    removed.close_when_idle.unwrap_or(b"connection superseded");
                                replaced_to_close = Some((removed.conn, reason));
                            }
                        }
                    }
                }
            }
        }
        self.live_outbound.insert(
            stable_id,
            OutboundRecord {
                peer,
                key: Some(key),
                superseded: false,
                close_when_idle: None,
                epoch: dial_epoch,
                conn,
                active_leases: 1,
                last_idle_at: now,
            },
        );
        InsertReusableOutcome::Inserted {
            stable_id,
            replaced_to_close,
        }
    }

    fn insert_dedicated(
        &mut self,
        peer: NodeId,
        dial_epoch: u64,
        conn: Connection,
        now: Instant,
    ) -> InsertDedicatedOutcome {
        if self.epoch_of(peer) != dial_epoch {
            return InsertDedicatedOutcome::EpochMismatch;
        }
        let stable_id = conn.stable_id();
        self.live_outbound.insert(
            stable_id,
            OutboundRecord {
                peer,
                key: None,
                superseded: false,
                close_when_idle: Some(b"dedicated closed"),
                epoch: dial_epoch,
                conn,
                active_leases: 1,
                last_idle_at: now,
            },
        );
        InsertDedicatedOutcome::Inserted { stable_id }
    }

    fn supersede_reusable_if_same(&mut self, peer: NodeId, alpn: &str, stable_id: usize) {
        let key = ConnectionKey::new(peer, alpn);
        if self
            .reusable
            .get(&key)
            .is_some_and(|slot| slot.stable_id == stable_id)
        {
            self.reusable.remove(&key);
        }
        if let Some(rec) = self.live_outbound.get_mut(&stable_id) {
            rec.superseded = true;
        }
    }

    fn retire_stalled(&mut self, stable_id: usize) -> Option<Connection> {
        let rec = self.live_outbound.get_mut(&stable_id)?;
        if let Some(ref key) = rec.key {
            if self
                .reusable
                .get(key)
                .is_some_and(|slot| slot.stable_id == stable_id)
            {
                self.reusable.remove(key);
            }
        }
        rec.superseded = true;
        rec.close_when_idle = Some(b"fetch stalled");
        if rec.active_leases <= 1 && rec.conn.close_reason().is_none() {
            Some(rec.conn.clone())
        } else {
            None
        }
    }

    fn release_lease(
        &mut self,
        stable_id: usize,
        now: Instant,
    ) -> Option<(Connection, &'static [u8])> {
        let rec = self.live_outbound.get_mut(&stable_id)?;
        rec.active_leases = rec.active_leases.saturating_sub(1);
        if rec.active_leases > 0 {
            return None;
        }
        rec.last_idle_at = now;
        let already_closed = rec.conn.close_reason().is_some();
        let should_remove = rec.superseded || rec.close_when_idle.is_some() || already_closed;
        if !should_remove {
            return None;
        }
        let rec = self.live_outbound.remove(&stable_id)?;
        if let Some(ref key) = rec.key {
            if self
                .reusable
                .get(key)
                .is_some_and(|slot| slot.stable_id == stable_id)
            {
                self.reusable.remove(key);
            }
        }
        if already_closed {
            return None;
        }
        let reason = rec.close_when_idle.unwrap_or(b"connection superseded");
        Some((rec.conn, reason))
    }

    fn on_connection_closed(&mut self, stable_id: usize) {
        if let Some(rec) = self.live_outbound.remove(&stable_id) {
            if let Some(ref key) = rec.key {
                if self
                    .reusable
                    .get(key)
                    .is_some_and(|slot| slot.stable_id == stable_id)
                {
                    self.reusable.remove(key);
                }
            }
        }
    }

    fn evict_idle(&mut self, now: Instant, idle_timeout: Duration) -> Vec<EvictedConnection> {
        let mut to_evict = Vec::new();
        let mut closed_ids = Vec::new();
        for (&stable_id, rec) in &self.live_outbound {
            if rec.conn.close_reason().is_some() {
                closed_ids.push(stable_id);
                continue;
            }
            if rec.active_leases == 0
                && !rec.superseded
                && rec.key.is_some()
                && now.saturating_duration_since(rec.last_idle_at) >= idle_timeout
            {
                to_evict.push(stable_id);
            }
        }
        for id in closed_ids {
            self.on_connection_closed(id);
        }
        let mut evicted = Vec::with_capacity(to_evict.len());
        for id in to_evict {
            if let Some(rec) = self.live_outbound.remove(&id) {
                let alpn = if let Some(ref key) = rec.key {
                    if self
                        .reusable
                        .get(key)
                        .is_some_and(|slot| slot.stable_id == id)
                    {
                        self.reusable.remove(key);
                    }
                    key.alpn.clone()
                } else {
                    String::from_utf8_lossy(rec.conn.alpn()).into_owned()
                };
                evicted.push(EvictedConnection {
                    peer: rec.peer,
                    alpn,
                    idle_ms: now.saturating_duration_since(rec.last_idle_at).as_millis(),
                    conn: rec.conn,
                });
            }
        }
        evicted
    }

    /// Atomically advance `peer_epochs[peer]` and drain every live outbound
    /// connection belonging to `peer` (reusable, superseded in-flight, and
    /// desktop `dial_dedicated`).
    fn take_peer_and_bump_epoch(&mut self, peer: NodeId) -> Vec<Connection> {
        *self.peer_epochs.entry(peer).or_insert(0) += 1;
        self.reusable.retain(|key, _| key.peer != peer);
        let mut taken = Vec::new();
        self.live_outbound.retain(|_, rec| {
            if rec.peer == peer {
                if rec.conn.close_reason().is_none() {
                    taken.push(rec.conn.clone());
                }
                false
            } else {
                true
            }
        });
        taken
    }

    fn snapshot_live_peer(&self, peer: NodeId) -> Option<Connection> {
        let current_epoch = self.epoch_of(peer);
        self.live_outbound
            .values()
            .filter(|rec| {
                rec.peer == peer && rec.epoch == current_epoch && rec.conn.close_reason().is_none()
            })
            .max_by_key(|rec| {
                (
                    rec.active_leases > 0,
                    rec.last_idle_at,
                    rec.conn.stable_id(),
                )
            })
            .map(|rec| rec.conn.clone())
    }

    fn snapshot_live_key(&self, peer: NodeId, alpn: &str) -> Option<Connection> {
        let current_epoch = self.epoch_of(peer);
        let key = ConnectionKey::new(peer, alpn);
        if let Some(slot) = self.reusable.get(&key) {
            if let Some(rec) = self.live_outbound.get(&slot.stable_id) {
                if rec.epoch == current_epoch
                    && !rec.superseded
                    && rec.conn.close_reason().is_none()
                {
                    return Some(rec.conn.clone());
                }
            }
        }
        self.live_outbound
            .values()
            .filter(|rec| {
                rec.peer == peer
                    && rec.epoch == current_epoch
                    && rec.conn.alpn() == alpn.as_bytes()
                    && rec.conn.close_reason().is_none()
            })
            .max_by_key(|rec| {
                (
                    rec.active_leases > 0,
                    rec.last_idle_at,
                    rec.conn.stable_id(),
                )
            })
            .map(|rec| rec.conn.clone())
    }
}

pub(crate) struct ConnectionLease {
    table: Weak<Mutex<OutboundTable>>,
    stable_id: usize,
    clock: MonotonicClock,
}

impl Drop for ConnectionLease {
    fn drop(&mut self) {
        let Some(table) = self.table.upgrade() else {
            return;
        };
        let to_close = {
            let mut guard = match table.lock() {
                Ok(g) => g,
                Err(poisoned) => poisoned.into_inner(),
            };
            guard.release_lease(self.stable_id, (self.clock)())
        };
        if let Some((conn, reason)) = to_close {
            conn.close(0u32.into(), reason);
        }
    }
}

pub(crate) struct LeasedConnection {
    pub(crate) conn: Connection,
    pub(crate) lease: ConnectionLease,
}

impl LeasedConnection {
    pub(crate) fn stable_id(&self) -> usize {
        self.lease.stable_id
    }

    pub(crate) fn path_status(&self) -> ConnectionStatus {
        status_of_live(classify(&path_facts(&self.conn)))
    }
}

/// Managed desktop `dial_dedicated` connection tracked in `OutboundTable::live_outbound`.
#[derive(Clone)]
pub(crate) struct DedicatedConnection(Arc<LeasedConnection>);

impl DedicatedConnection {
    pub(crate) fn conn(&self) -> &Connection {
        &self.0.conn
    }

    pub(crate) fn stable_id(&self) -> usize {
        self.0.stable_id()
    }

    pub(crate) fn close_now(&self, reason: &[u8]) {
        self.0.conn.close(0u32.into(), reason);
    }
}

fn peer_prefix(peer: NodeId) -> String {
    format!(
        "{:02x}{:02x}{:02x}{:02x}",
        peer.0[0], peer.0[1], peer.0[2], peer.0[3]
    )
}

fn run_evict_idle(
    outbound: &Arc<Mutex<OutboundTable>>,
    idle_timeout: Duration,
    now: Instant,
) -> usize {
    let stale = outbound
        .lock()
        .expect("outbound table lock")
        .evict_idle(now, idle_timeout);
    let count = stale.len();
    for item in stale {
        item.conn.close(0u32.into(), b"connection cache idle");
        tracing::info!(
            peer = %peer_prefix(item.peer),
            alpn = %item.alpn,
            idle_ms = item.idle_ms,
            "evicted idle outbound connection"
        );
    }
    count
}

fn spawn_connection_reaper(
    outbound: Weak<Mutex<OutboundTable>>,
    idle_timeout: Duration,
    clock: MonotonicClock,
) {
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(idle_timeout);
        loop {
            tick.tick().await;
            let Some(outbound) = outbound.upgrade() else {
                return;
            };
            let _ = run_evict_idle(&outbound, idle_timeout, (clock)());
        }
    });
}

struct InboundRecord {
    peer: NodeId,
    accepted_seq: u64,
    conn: Connection,
}

/// #1119：登记一条入站连接，连接关闭时自动移除。
fn track_inbound(
    inbound: &InboundConnections,
    inbound_seq: &AtomicU64,
    peer: NodeId,
    conn: Connection,
) {
    let id = conn.stable_id();
    let accepted_seq = inbound_seq.fetch_add(1, Ordering::Relaxed) + 1;
    inbound.lock().expect("inbound connections lock").insert(
        id,
        InboundRecord {
            peer,
            accepted_seq,
            conn: conn.clone(),
        },
    );
    let weak = Arc::downgrade(inbound);
    tokio::spawn(async move {
        let _ = conn.closed().await;
        if let Some(inbound) = weak.upgrade() {
            inbound
                .lock()
                .expect("inbound connections lock")
                .remove(&id);
        }
    });
}

fn watch_outbound_close(outbound: Weak<Mutex<OutboundTable>>, stable_id: usize, conn: Connection) {
    tokio::spawn(async move {
        let _ = conn.closed().await;
        if let Some(outbound) = outbound.upgrade() {
            outbound
                .lock()
                .expect("outbound table lock")
                .on_connection_closed(stable_id);
        }
    });
}

type ConnectGate = Arc<tokio::sync::Mutex<()>>;

/// The iroh transport: one QUIC endpoint plus its outbound lease table and
/// isolated inbound connection tracker.
#[derive(Clone)]
pub struct IrohTransport {
    ep: Endpoint,
    /// Peer address book, fed by [`Self::add_peer`] (pairing/tickets).
    peers: Arc<Mutex<lru::LruCache<NodeId, EndpointAddr>>>,
    outbound: Arc<Mutex<OutboundTable>>,
    idle_timeout: Duration,
    clock: MonotonicClock,
    before_insert_hook: Arc<Mutex<Option<BeforeInsertHook>>>,
    /// One gate per `(peer, ALPN)`: serializes cache misses for the SAME key
    /// so concurrent requests cannot perform duplicate handshakes before
    /// either inserts its connection. NET-26 (#419): this used to be a
    /// single transport-wide gate, so one phone whose handshake hung
    /// (up to the ~30s connect timeout) queued every other peer's first
    /// connect behind it. Different keys now handshake in parallel.
    /// Entries are never pruned — the map is bounded by peers × ALPNs.
    connect_gates: Arc<Mutex<HashMap<ConnectionKey, ConnectGate>>>,
    /// Optional blobs handler: `listen` routes `ALPN_BLOBS` connections
    /// here instead of the ctrl stream (one endpoint = one accept queue;
    /// a daemon serving both planes shares the loop, T-033).
    blobs_handler: Arc<Mutex<Option<crate::blobs::GatedBlobs>>>,
    /// #1119 / #2475：每一条仍活着的入站连接（按 QUIC stable id 物理隔离，
    /// 不进入出站缓存，也不参与出站空闲清扫）。
    inbound: InboundConnections,
    inbound_seq: Arc<AtomicU64>,
    /// #1122：入站连接的准入判据（见 [`Self::set_admission`]）。
    admission: AdmissionSlot,
    /// #1270：本端点自己配置的中继（[`own_relays`]）。对端在请求里上报的地址，只留下
    /// 这里面的中继（见 [`scoped`]）。
    relays: Arc<Vec<RelayUrl>>,
}

/// #1122：入站连接准入判据：`(对端, ALPN) -> 放行？`。未设置 = 全部放行。
pub type Admission = Arc<dyn Fn(NodeId, &[u8]) -> bool + Send + Sync>;

#[derive(Clone, Default)]
struct AdmissionSlot(Arc<std::sync::RwLock<Option<Admission>>>);

impl AdmissionSlot {
    fn admits(&self, peer: NodeId, alpn: &[u8]) -> bool {
        match self.0.read().unwrap_or_else(|e| e.into_inner()).as_ref() {
            Some(admit) => admit(peer, alpn),
            None => true,
        }
    }
}

/// 装在端点上的 iroh 钩子：只管入站（我方是服务端）的连接，出站一律放行。
#[derive(Clone)]
struct AdmissionHook(AdmissionSlot);

impl std::fmt::Debug for AdmissionHook {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("AdmissionHook")
    }
}

impl iroh::endpoint::EndpointHooks for AdmissionHook {
    fn after_handshake<'a>(
        &'a self,
        conn: &'a Connection,
    ) -> impl std::future::Future<Output = iroh::endpoint::AfterHandshakeOutcome> + Send + 'a {
        let outcome = if conn.side() == iroh::endpoint::Side::Server
            && !self
                .0
                .admits(NodeId(*conn.remote_id().as_bytes()), conn.alpn())
        {
            iroh::endpoint::AfterHandshakeOutcome::Reject {
                error_code: crate::NOT_PAIRED_CLOSE_CODE.into(),
                reason: b"not_paired".to_vec(),
            }
        } else {
            iroh::endpoint::AfterHandshakeOutcome::Accept
        };
        async move { outcome }
    }
}

type InboundConnections = Arc<Mutex<HashMap<usize, InboundRecord>>>;

/// #1270：本端点自己用的那组中继，与 [`IrohTransport::bind`] 交给 builder 的一致：配置里的
/// 自定义中继；没配且开着 n0 服务时是 n0 预设的默认中继（同一个 `default_relay_mode()`）；
/// 离线形态没有中继。
fn own_relays(cfg: &TransportConfig) -> Result<Vec<RelayUrl>> {
    if !cfg.relay_urls.is_empty() {
        return cfg
            .relay_urls
            .iter()
            .map(|u| u.parse::<RelayUrl>())
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(|e| TransportError::Bind(format!("invalid relay url: {e}")));
    }
    Ok(if cfg.n0_services {
        iroh::endpoint::default_relay_mode().relay_map().urls()
    } else {
        Vec::new()
    })
}

/// #1270：对端在请求里上报的地址，只用于那一次拨号，不进地址簿。中继只留 `relays`（本端点
/// 自己的）里的，其余丢掉——iroh 会去连地址里任何一个中继 URL（#1268）；直连地址原样
/// 保留：连接有 TLS 身份认证，拨错了只是连不上。
fn scoped(addr: &EndpointAddr, relays: &[RelayUrl]) -> EndpointAddr {
    EndpointAddr {
        id: addr.id,
        addrs: addr
            .addrs
            .iter()
            .filter(|a| match a {
                TransportAddr::Ip(_) => true,
                TransportAddr::Relay(url) => relays.contains(url),
                _ => false,
            })
            .cloned()
            .collect(),
    }
}

/// DAE-02: derive the stable node id from the identity secret key
/// WITHOUT binding an endpoint.
///
/// The single-instance claim must run before the transport bind: with a
/// fixed-port config, binding first fails outright while the incumbent
/// holds the port (real machine finding — a 0.2.1 upgrade died on
/// "Failed to bind sockets" before its version handshake ever ran, so
/// the takeover never happened). The IPC socket name depends on the node
/// id, which is a pure function of the identity key — no endpoint needed.
pub fn node_id_from_secret_key(bytes: &[u8; 32]) -> NodeId {
    let sk = SecretKey::from_bytes(bytes);
    NodeId(*sk.public().as_bytes())
}

impl IrohTransport {
    pub async fn bind(cfg: TransportConfig) -> Result<Self> {
        Self::bind_with_policy(cfg, CONNECTION_IDLE_TIMEOUT, Arc::new(Instant::now), true).await
    }

    /// Test seam: bind with an injectable monotonic clock, custom idle timeout,
    /// and optional background reaper so idle eviction can be driven
    /// deterministically via [`Self::evict_idle_now`].
    #[doc(hidden)]
    pub async fn bind_for_lease_test(
        cfg: TransportConfig,
        idle_timeout: Duration,
        clock: MonotonicClock,
        spawn_reaper: bool,
    ) -> Result<Self> {
        Self::bind_with_policy(cfg, idle_timeout, clock, spawn_reaper).await
    }

    async fn bind_with_policy(
        cfg: TransportConfig,
        idle_timeout: Duration,
        clock: MonotonicClock,
        spawn_reaper: bool,
    ) -> Result<Self> {
        let mut builder = if cfg.n0_services {
            Endpoint::builder(presets::N0)
        } else {
            Endpoint::builder(presets::Minimal)
        };

        let relays = own_relays(&cfg)?;
        if !cfg.relay_urls.is_empty() {
            builder = builder.relay_mode(RelayMode::custom(relays.clone()));
        }
        if let Some(bytes) = cfg.secret_key {
            builder = builder.secret_key(SecretKey::from_bytes(&bytes));
        }
        if let Some(addr) = cfg.bind_addr {
            if addr.ip().is_loopback() {
                // #2410：iroh 预设自带 `[::]:0` 与 UPnP/SSDP (`0.0.0.0:0`) portmapper，
                // 回环绑定时必须显式清空 IP 传输并禁用 portmapper 才能做到 0 通配套接字。
                builder = builder
                    .clear_ip_transports()
                    .portmapper_config(iroh::endpoint::PortmapperConfig::Disabled);
            }
            builder = builder
                .bind_addr(addr)
                .map_err(|e| TransportError::Bind(e.to_string()))?;
        }

        // #1122：每条连接上对端可同时打开的双向流数（iroh/quinn 自带的传输参数）。
        let quic = iroh::endpoint::QuicTransportConfig::builder()
            .max_concurrent_bidi_streams(crate::MAX_CONCURRENT_BIDI_STREAMS.into())
            .build();
        // #1122：入站连接握手完成（已知对端 NodeId 与 ALPN）即按准入判据放行或拒绝，
        // 用 iroh 自带的 EndpointHooks::after_handshake——被拒的不读任何请求。
        let admission = AdmissionSlot::default();
        let alpns = cfg.alpns.iter().map(|a| a.as_bytes().to_vec()).collect();
        let ep = builder
            .transport_config(quic)
            .hooks(AdmissionHook(admission.clone()))
            .alpns(alpns)
            .bind()
            .await
            .map_err(|e| TransportError::Bind(e.to_string()))?;

        let outbound = Arc::<Mutex<OutboundTable>>::default();
        if spawn_reaper {
            spawn_connection_reaper(Arc::downgrade(&outbound), idle_timeout, Arc::clone(&clock));
        }
        Ok(Self {
            ep,
            peers: Arc::new(Mutex::new(lru::LruCache::new(
                std::num::NonZeroUsize::new(crate::PEER_BOOK_CAPACITY).expect("nonzero"),
            ))),
            admission,
            relays: Arc::new(relays),
            outbound,
            idle_timeout,
            clock,
            before_insert_hook: Arc::default(),
            connect_gates: Arc::default(),
            blobs_handler: Arc::default(),
            inbound: Arc::default(),
            inbound_seq: Arc::new(AtomicU64::new(0)),
        })
    }

    pub fn node_id(&self) -> NodeId {
        NodeId(*self.ep.id().as_bytes())
    }

    /// Our address bundle, for handing to a peer. CGNAT-range addresses
    /// (100.64.0.0/10 — Tailscale & carrier NAT) are filtered out: they
    /// are only reachable inside that overlay and poison path selection
    /// for everyone else (real-world bug: a Tailscale install made the
    /// same-machine backup pull time out).
    pub fn local_addr(&self) -> PeerAddr {
        let mut addr = self.ep.addr();
        addr.addrs.retain(|a| match a {
            TransportAddr::Ip(sa) => !is_cgnat(&sa.ip()),
            _ => true,
        });
        PeerAddr(addr)
    }

    /// Register a peer's address bundle; returns its [`NodeId`] for use
    /// with [`Transport::connect`].
    pub fn add_peer(&self, addr: PeerAddr) -> NodeId {
        let id = addr.node_id();
        self.peers.lock().expect("peers lock").put(id, addr.0);
        id
    }

    /// Wait until address discovery is far enough that hole-punching works
    /// — a relay home is assigned and the endpoint's advertised address
    /// carries it. Bounded by `timeout`; returns whether it became ready.
    ///
    /// The backup provider MUST await this before announcing its address,
    /// or a same-network peer that can't直连 has no relay to fall back to
    /// (real bug: fresh endpoint announces a bare IP, reverse-dial times
    /// out). iroh's own docs: "After online() returns…holepunching should
    /// work as expected."
    pub async fn wait_online(&self, timeout: std::time::Duration) -> bool {
        tokio::time::timeout(timeout, self.ep.online())
            .await
            .is_ok()
    }

    /// Gracefully close the endpoint (flushes connection close frames).
    pub async fn close(&self) {
        self.ep.close().await;
    }

    /// Local socket addresses currently bound by this endpoint (#2410).
    pub fn bound_sockets(&self) -> Vec<SocketAddr> {
        self.ep.bound_sockets()
    }

    /// Shared read-only connection selector for [`Self::connection_status`] and
    /// [`Self::conn_info`]. Prefers live outbound connections and falls back to
    /// the latest live inbound connection without refreshing `last_idle_at` or
    /// holding any lock across `path_facts`.
    fn select_snapshot_connection(&self, peer: NodeId) -> Option<Connection> {
        let outbound_conn = {
            let table = self.outbound.lock().expect("outbound table lock");
            table.snapshot_live_peer(peer)
        };
        if outbound_conn.is_some() {
            return outbound_conn;
        }
        let inbound = self.inbound.lock().expect("inbound connections lock");
        inbound
            .values()
            .filter(|rec| rec.peer == peer && rec.conn.close_reason().is_none())
            .max_by_key(|rec| rec.accepted_seq)
            .map(|rec| rec.conn.clone())
    }

    /// T-090: neutral connection status of one peer, for `devices.list`.
    ///
    /// Pure read-only snapshot shared with [`Self::conn_info`]: prefers live
    /// outbound connections and falls back to the latest live inbound
    /// connection without refreshing idle timestamps.
    pub fn connection_status(&self, peer: NodeId) -> ConnectionStatus {
        let Some(conn) = self.select_snapshot_connection(peer) else {
            return ConnectionStatus::Offline;
        };
        status_of_live(classify(&path_facts(&conn)))
    }

    /// Return the current path facts for one live `(peer, ALPN)` connection
    /// (outbound first, falling back to the latest live inbound connection).
    /// Pure read-only: never refreshes `last_idle_at`.
    pub fn path_of(&self, peer: NodeId, alpn: &str) -> Option<ConnInfo> {
        let outbound_conn = {
            let table = self.outbound.lock().expect("outbound table lock");
            table.snapshot_live_key(peer, alpn)
        };
        let conn = match outbound_conn {
            Some(conn) => Some(conn),
            None => {
                let inbound = self.inbound.lock().expect("inbound connections lock");
                inbound
                    .values()
                    .filter(|rec| {
                        rec.peer == peer
                            && rec.conn.alpn() == alpn.as_bytes()
                            && rec.conn.close_reason().is_none()
                    })
                    .max_by_key(|rec| rec.accepted_seq)
                    .map(|rec| rec.conn.clone())
            }
        }?;
        Some(classify(&path_facts(&conn)))
    }

    /// Exact route verdict for one live `(peer, ALPN)` connection. Absence
    /// after a successful connect is represented as `Unknown`, never as
    /// `Offline`: callers use this while a higher-level operation is active.
    pub fn path_status_of(&self, peer: NodeId, alpn: &str) -> ConnectionStatus {
        self.path_of(peer, alpn)
            .map(status_of_live)
            .unwrap_or(ConnectionStatus::Unknown)
    }

    /// #1119 / #2475：这台设备的配对记录已删除——原子递增该 peer 的代次并抽走
    /// 全部仍存活且尚未关闭的出站（含可复用、已顶替在途与桌面专拨）、入站及 blobs
    /// 处理中的连接，锁外按 `stable_id` 去重后恰发送一次
    /// [`crate::UNPAIRED_CLOSE_CODE`]（410）。返回关掉了几条连接。
    pub fn close_peer(&self, peer: NodeId) -> usize {
        let mut conns = self
            .outbound
            .lock()
            .expect("outbound table lock")
            .take_peer_and_bump_epoch(peer);
        {
            let mut inbound = self.inbound.lock().expect("inbound connections lock");
            inbound.retain(|_, rec| {
                if rec.peer == peer {
                    if rec.conn.close_reason().is_none() {
                        conns.push(rec.conn.clone());
                    }
                    false
                } else {
                    true
                }
            });
        }
        let blobs = self
            .blobs_handler
            .lock()
            .expect("blobs handler lock")
            .clone();
        if let Some(blobs) = blobs {
            conns.extend(blobs.connections_of(peer));
        }
        let mut seen = std::collections::HashSet::new();
        for conn in conns {
            if conn.close_reason().is_none() && seen.insert(conn.stable_id()) {
                conn.close(crate::UNPAIRED_CLOSE_CODE.into(), b"unpaired");
            }
        }
        seen.len()
    }

    /// Test seam: run one idle-eviction pass at the current clock reading.
    #[doc(hidden)]
    pub fn evict_idle_now(&self) -> usize {
        run_evict_idle(&self.outbound, self.idle_timeout, (self.clock)())
    }

    /// Test seam: install or clear a hook invoked after raw `dial()` finishes
    /// and before inserting the connection into `OutboundTable`.
    #[doc(hidden)]
    pub fn set_before_insert_hook(&self, hook: Option<BeforeInsertHook>) {
        *self
            .before_insert_hook
            .lock()
            .expect("before insert hook lock") = hook;
    }

    /// Test seam: read-only snapshot `(stable_id, active_leases, last_idle_at)`
    /// of the reusable outbound entry for `(peer, alpn)`.
    #[doc(hidden)]
    pub fn outbound_reusable_snapshot(
        &self,
        peer: NodeId,
        alpn: &str,
    ) -> Option<(usize, usize, Instant)> {
        let table = self.outbound.lock().expect("outbound table lock");
        let slot = table.reusable.get(&ConnectionKey::new(peer, alpn))?;
        let rec = table.live_outbound.get(&slot.stable_id)?;
        if rec.conn.close_reason().is_some() || rec.superseded {
            return None;
        }
        Some((slot.stable_id, rec.active_leases, rec.last_idle_at))
    }

    /// Test seam: sorted `stable_id` list of unclosed outbound connections for `peer`.
    #[doc(hidden)]
    pub fn outbound_live_ids(&self, peer: NodeId) -> Vec<usize> {
        let table = self.outbound.lock().expect("outbound table lock");
        let mut ids: Vec<usize> = table
            .live_outbound
            .iter()
            .filter(|(_, rec)| rec.peer == peer && rec.conn.close_reason().is_none())
            .map(|(&id, _)| id)
            .collect();
        ids.sort_unstable();
        ids
    }

    /// Test seam: sorted `stable_id` list of unclosed inbound connections for `peer`.
    #[doc(hidden)]
    pub fn inbound_live_ids(&self, peer: NodeId) -> Vec<usize> {
        let inbound = self.inbound.lock().expect("inbound connections lock");
        let mut ids: Vec<usize> = inbound
            .iter()
            .filter(|(_, rec)| rec.peer == peer && rec.conn.close_reason().is_none())
            .map(|(&id, _)| id)
            .collect();
        ids.sort_unstable();
        ids
    }

    /// Test seam: number of entries currently stored in `inbound` for `peer`
    /// (including entries awaiting `conn.closed()` cleanup).
    #[doc(hidden)]
    pub fn inbound_tracked_count(&self, peer: NodeId) -> usize {
        self.inbound
            .lock()
            .expect("inbound connections lock")
            .values()
            .filter(|rec| rec.peer == peer)
            .count()
    }

    /// Test seam: current revocation epoch for `peer`.
    #[doc(hidden)]
    pub fn peer_epoch(&self, peer: NodeId) -> u64 {
        self.outbound
            .lock()
            .expect("outbound table lock")
            .epoch_of(peer)
    }

    /// #1122：设置入站连接的准入判据。握手完成后、读任何请求之前判定；被拒的
    /// 连接收到 [`crate::NOT_PAIRED_CLOSE_CODE`]，不登记地址、不进连接缓存。
    pub fn set_admission(&self, admit: Admission) {
        *self.admission.0.write().unwrap_or_else(|e| e.into_inner()) = Some(admit);
    }

    /// Crate-internal endpoint access (blobs.rs shares the endpoint).
    pub(crate) fn endpoint(&self) -> &Endpoint {
        &self.ep
    }

    /// Crate-internal: register the blobs handler the `listen` loop
    /// dispatches `ALPN_BLOBS` connections to.
    pub(crate) fn set_blobs_handler(&self, handler: crate::blobs::GatedBlobs) {
        *self.blobs_handler.lock().expect("blobs handler lock") = Some(handler);
    }

    fn supersede_reusable_if_same(&self, peer: NodeId, alpn: &str, stable_id: usize) {
        self.outbound
            .lock()
            .expect("outbound table lock")
            .supersede_reusable_if_same(peer, alpn, stable_id);
    }

    /// Retire a stalled shared reusable connection. Only closes immediately if
    /// the caller is the sole lease holder (`active_leases == 1`); otherwise
    /// marks `close_when_idle` so other healthy streams finish cleanly and the
    /// tail lease closes it on drop.
    pub(crate) fn retire_stalled_leased(&self, leased: &LeasedConnection) {
        let immediate_close = self
            .outbound
            .lock()
            .expect("outbound table lock")
            .retire_stalled(leased.stable_id());
        if let Some(conn) = immediate_close {
            conn.close(0u32.into(), b"fetch stalled");
        }
    }

    /// The dedup gate for one `(peer, ALPN)` key (created on first use).
    /// The std lock is released before the caller awaits the gate.
    fn connect_gate(&self, peer: NodeId, alpn: &str) -> ConnectGate {
        Arc::clone(
            self.connect_gates
                .lock()
                .expect("connect gates lock")
                .entry(ConnectionKey::new(peer, alpn))
                .or_default(),
        )
    }

    fn make_leased(&self, stable_id: usize, conn: Connection) -> LeasedConnection {
        LeasedConnection {
            conn,
            lease: ConnectionLease {
                table: Arc::downgrade(&self.outbound),
                stable_id,
                clock: Arc::clone(&self.clock),
            },
        }
    }

    async fn maybe_run_before_insert_hook(&self, peer: NodeId, alpn: &str) {
        let hook = self
            .before_insert_hook
            .lock()
            .expect("before insert hook lock")
            .clone();
        if let Some(hook) = hook {
            hook(peer, alpn).await;
        }
    }

    /// Crate-internal: atomically acquire a leased reusable connection for
    /// `(peer, ALPN)`, dialing `hint` (see [`scoped`]) on a cache miss.
    pub(crate) async fn acquire_leased(
        &self,
        peer: NodeId,
        hint: Option<&PeerAddr>,
        alpn: &str,
    ) -> Result<LeasedConnection> {
        let (first_check, dial_epoch) = {
            let mut table = self.outbound.lock().expect("outbound table lock");
            let epoch = table.epoch_of(peer);
            let res = table.acquire_reusable_at(peer, alpn, epoch);
            (res, epoch)
        };
        if let Some((stale_conn, reason)) = first_check.stale_to_close {
            stale_conn.close(0u32.into(), reason);
        }
        if let Some((stable_id, conn)) = first_check.hit {
            return Ok(self.make_leased(stable_id, conn));
        }

        self.acquire_leased_behind_gate(peer, hint, alpn, dial_epoch)
            .await
    }

    async fn acquire_leased_at_epoch(
        &self,
        peer: NodeId,
        hint: Option<&PeerAddr>,
        alpn: &str,
        dial_epoch: u64,
    ) -> Result<LeasedConnection> {
        let (first_check, epoch_ok) = {
            let mut table = self.outbound.lock().expect("outbound table lock");
            let ok = table.epoch_of(peer) == dial_epoch;
            let res = if ok {
                table.acquire_reusable_at(peer, alpn, dial_epoch)
            } else {
                AcquireReusableResult {
                    hit: None,
                    stale_to_close: None,
                }
            };
            (res, ok)
        };
        if let Some((stale_conn, reason)) = first_check.stale_to_close {
            stale_conn.close(0u32.into(), reason);
        }
        if !epoch_ok {
            return Err(TransportError::Connect {
                peer,
                reason: "peer unpaired during dial".into(),
            });
        }
        if let Some((stable_id, conn)) = first_check.hit {
            return Ok(self.make_leased(stable_id, conn));
        }

        self.acquire_leased_behind_gate(peer, hint, alpn, dial_epoch)
            .await
    }

    async fn acquire_leased_behind_gate(
        &self,
        peer: NodeId,
        hint: Option<&PeerAddr>,
        alpn: &str,
        dial_epoch: u64,
    ) -> Result<LeasedConnection> {
        let gate = self.connect_gate(peer, alpn);
        let _connect_gate = gate.lock().await;
        let (second_check, epoch_ok) = {
            let mut table = self.outbound.lock().expect("outbound table lock");
            let ok = table.epoch_of(peer) == dial_epoch;
            let res = if ok {
                table.acquire_reusable_at(peer, alpn, dial_epoch)
            } else {
                AcquireReusableResult {
                    hit: None,
                    stale_to_close: None,
                }
            };
            (res, ok)
        };
        if let Some((stale_conn, reason)) = second_check.stale_to_close {
            stale_conn.close(0u32.into(), reason);
        }
        if !epoch_ok {
            return Err(TransportError::Connect {
                peer,
                reason: "peer unpaired during dial".into(),
            });
        }
        if let Some((stable_id, conn)) = second_check.hit {
            return Ok(self.make_leased(stable_id, conn));
        }

        let conn = self.dial(peer, hint, alpn).await?;
        self.maybe_run_before_insert_hook(peer, alpn).await;
        let now = (self.clock)();
        let outcome = self
            .outbound
            .lock()
            .expect("outbound table lock")
            .insert_reusable(peer, alpn, dial_epoch, conn.clone(), now);
        match outcome {
            InsertReusableOutcome::EpochMismatch => {
                conn.close(crate::UNPAIRED_CLOSE_CODE.into(), b"unpaired");
                Err(TransportError::Connect {
                    peer,
                    reason: "peer unpaired during dial".into(),
                })
            }
            InsertReusableOutcome::Inserted {
                stable_id,
                replaced_to_close,
            } => {
                watch_outbound_close(Arc::downgrade(&self.outbound), stable_id, conn.clone());
                if let Some((old_conn, reason)) = replaced_to_close {
                    old_conn.close(0u32.into(), reason);
                }
                Ok(self.make_leased(stable_id, conn))
            }
        }
    }

    /// Dials [peer] at `hint` (scoped, when it names [peer] and something usable is left), else
    /// at its registered address (or by NodeId lookup).
    async fn dial(&self, peer: NodeId, hint: Option<&PeerAddr>, alpn: &str) -> Result<Connection> {
        let hinted = hint
            .filter(|h| h.node_id() == peer)
            .map(|h| scoped(&h.0, &self.relays))
            .filter(|a| !a.addrs.is_empty());
        let addr = match hinted {
            Some(addr) => addr,
            None => {
                let known = self.peers.lock().expect("peers lock").get(&peer).cloned();
                match known {
                    Some(addr) => addr,
                    None => EndpointAddr::from(endpoint_id(peer)?),
                }
            }
        };
        self.ep
            .connect(addr, alpn.as_bytes())
            .await
            .map_err(|e| connect_err(peer, e))
    }

    /// A connection of its own, outside the per-peer cache, plus one stream
    /// on it — the iOS control client's request model (#963): one connection
    /// per request or per push stream, like HTTP without keep-alive. The
    /// daemon serves one connection's streams one after another (`router.rs`
    /// serve loop), so requests sharing a cached connection queue behind
    /// each other and a push stream would block them all. Android does the
    /// same (`DaemonClient.call` dials per call). Path knowledge is still
    /// shared through the one Endpoint, so this costs a handshake, not a
    /// fresh hole-punch. The caller owns the connection and closes it.
    #[cfg(feature = "mobile-ffi")]
    pub(crate) async fn connect_dedicated(
        &self,
        peer: NodeId,
        alpn: &str,
    ) -> Result<(Connection, BiStream)> {
        let conn = self.dial(peer, None, alpn).await?;
        let (send, recv) = conn.open_bi().await.map_err(|e| conn_err(&conn, e))?;
        let stream = BiStream {
            send,
            recv,
            conn: conn.clone(),
            _lease: None,
            _inbound_guard: None,
        };
        Ok((conn, stream))
    }

    /// Crate-internal leased connection for the blobs fetch path; `hint` as in
    /// [`Self::acquire_leased`].
    pub(crate) async fn connect_leased(
        &self,
        peer: NodeId,
        hint: Option<&PeerAddr>,
        alpn: &str,
    ) -> Result<LeasedConnection> {
        self.acquire_leased(peer, hint, alpn).await
    }

    /// Crate-internal managed uncached dedicated connection (desktop video
    /// preview): tracked in `OutboundTable::live_outbound` under `peer_epochs`
    /// and automatically closed when the last holder drops.
    pub(crate) async fn dial_dedicated(
        &self,
        peer: NodeId,
        hint: Option<&PeerAddr>,
        alpn: &str,
    ) -> Result<DedicatedConnection> {
        let dial_epoch = self
            .outbound
            .lock()
            .expect("outbound table lock")
            .epoch_of(peer);
        let conn = self.dial(peer, hint, alpn).await?;
        self.maybe_run_before_insert_hook(peer, alpn).await;
        let now = (self.clock)();
        let outcome = self
            .outbound
            .lock()
            .expect("outbound table lock")
            .insert_dedicated(peer, dial_epoch, conn.clone(), now);
        match outcome {
            InsertDedicatedOutcome::EpochMismatch => {
                conn.close(crate::UNPAIRED_CLOSE_CODE.into(), b"unpaired");
                Err(TransportError::Connect {
                    peer,
                    reason: "peer unpaired during dial".into(),
                })
            }
            InsertDedicatedOutcome::Inserted { stable_id } => {
                watch_outbound_close(Arc::downgrade(&self.outbound), stable_id, conn.clone());
                Ok(DedicatedConnection(Arc::new(
                    self.make_leased(stable_id, conn),
                )))
            }
        }
    }
}

impl Transport for IrohTransport {
    /// Spawns an accept loop and yields handshake-complete connections.
    /// Intended to be called once by the daemon's serve loop.
    async fn listen(&self) -> impl futures_core::Stream<Item = Incoming> {
        let (tx, rx) = tokio::sync::mpsc::channel(16);
        let ep = self.ep.clone();
        let peers = Arc::clone(&self.peers);
        let blobs_handler = Arc::clone(&self.blobs_handler);
        let inbound = Arc::clone(&self.inbound);
        let inbound_seq = Arc::clone(&self.inbound_seq);
        tokio::spawn(async move {
            while let Some(incoming) = ep.accept().await {
                let Ok(mut accepting) = incoming.accept() else {
                    continue;
                };
                let tx = tx.clone();
                let peers = Arc::clone(&peers);
                let blobs_handler = Arc::clone(&blobs_handler);
                let inbound = Arc::clone(&inbound);
                let inbound_seq = Arc::clone(&inbound_seq);
                // Finish each handshake off the accept loop so one slow
                // client cannot stall the others.
                tokio::spawn(async move {
                    let Ok(alpn) = accepting.alpn().await else {
                        return;
                    };
                    let Ok(conn) = accepting.await else {
                        return;
                    };
                    let peer = NodeId(*conn.remote_id().as_bytes());
                    let alpn = String::from_utf8_lossy(&alpn).into_owned();
                    track_inbound(&inbound, &inbound_seq, peer, conn.clone());
                    // Register the dialer's observed addresses so this side
                    // can dial BACK (e.g. blobs pull during backup, T-032) —
                    // inbound peers are reachable without discovery services.
                    let addrs: std::collections::BTreeSet<TransportAddr> = conn
                        .paths()
                        .iter()
                        .map(|p| p.remote_addr().clone())
                        .collect();
                    if addrs.is_empty() {
                        tracing::debug!("inbound {peer:?}: no observable addresses to register");
                    } else {
                        // #544：只记数量与类别，不记具体地址。
                        let relay = addrs
                            .iter()
                            .filter(|a| matches!(a, TransportAddr::Relay(_)))
                            .count();
                        tracing::debug!(
                            "inbound {peer:?}: registering {} addrs ({relay} relay)",
                            addrs.len()
                        );
                        let ep_addr = EndpointAddr {
                            id: conn.remote_id(),
                            addrs,
                        };
                        peers.lock().expect("peers lock").put(peer, ep_addr);
                    }
                    // Data-plane connections go straight to the blobs
                    // handler; only ctrl-plane connections reach the app.
                    if alpn == crate::ALPN_BLOBS {
                        let handler = blobs_handler.lock().expect("blobs handler lock").clone();
                        match handler {
                            Some(h) => {
                                use iroh::protocol::ProtocolHandler;
                                let _ = h.accept(conn.clone()).await;
                                if conn.close_reason().is_none() {
                                    conn.close(0u32.into(), b"blobs handler exited");
                                }
                            }
                            None => {
                                conn.close(0u32.into(), b"no blobs handler");
                            }
                        }
                        return;
                    }
                    let close_guard = Arc::new(InboundCloseGuard { conn: conn.clone() });
                    if let Err(tokio::sync::mpsc::error::SendError(inc)) = tx
                        .send(Incoming {
                            peer,
                            alpn,
                            conn,
                            close_guard,
                        })
                        .await
                    {
                        inc.close_with_reason(b"listener closed");
                    }
                });
            }
        });

        IncomingStream { rx }
    }

    async fn connect(&self, peer: NodeId, alpn: &str) -> Result<BiStream> {
        let dial_epoch = self
            .outbound
            .lock()
            .expect("outbound table lock")
            .epoch_of(peer);
        let leased = self
            .acquire_leased_at_epoch(peer, None, alpn, dial_epoch)
            .await?;
        match leased.conn.open_bi().await {
            Ok((send, recv)) => Ok(BiStream {
                send,
                recv,
                conn: leased.conn,
                _lease: Some(leased.lease),
                _inbound_guard: None,
            }),
            Err(_) => {
                // A remote close can be in flight before `close_reason()` is
                // observable locally. Supersede this reusable slot and retry
                // once on a fresh connection within the same peer epoch rather
                // than handing callers a dead stream or redialing after unpair.
                self.supersede_reusable_if_same(peer, alpn, leased.stable_id());
                drop(leased);
                let fresh = self
                    .acquire_leased_at_epoch(peer, None, alpn, dial_epoch)
                    .await?;
                let (send, recv) = fresh
                    .conn
                    .open_bi()
                    .await
                    .map_err(|e| conn_err(&fresh.conn, e))?;
                Ok(BiStream {
                    send,
                    recv,
                    conn: fresh.conn,
                    _lease: Some(fresh.lease),
                    _inbound_guard: None,
                })
            }
        }
    }

    fn conn_info(&self, peer: NodeId) -> ConnInfo {
        let Some(conn) = self.select_snapshot_connection(peer) else {
            return ConnInfo::NONE;
        };
        classify(&path_facts(&conn))
    }
}

/// iroh-independent snapshot of a connection's open paths (shared by
/// `conn_info` and `connection_status`).
pub(crate) fn path_facts(conn: &Connection) -> Vec<PathFacts> {
    conn.paths()
        .iter()
        .map(|p| PathFacts {
            selected: p.is_selected(),
            relay: p.is_relay(),
            remote_ip: match p.remote_addr() {
                TransportAddr::Ip(sa) => Some(sa.ip()),
                _ => None,
            },
            rtt: p.rtt(),
        })
        .collect()
}

/// 100.64.0.0/10 — RFC 6598 carrier-grade NAT, also used by Tailscale.
fn is_cgnat(ip: &std::net::IpAddr) -> bool {
    match ip {
        std::net::IpAddr::V4(v4) => {
            let o = v4.octets();
            o[0] == 100 && (64..128).contains(&o[1])
        }
        std::net::IpAddr::V6(_) => false,
    }
}

pub(crate) fn endpoint_id(id: NodeId) -> Result<EndpointId> {
    EndpointId::from_bytes(&id.0).map_err(|_| TransportError::InvalidNodeId)
}

/// Stream of inbound connections, backed by the accept-loop channel.
pub struct IncomingStream {
    rx: tokio::sync::mpsc::Receiver<Incoming>,
}

impl futures_core::Stream for IncomingStream {
    type Item = Incoming;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Incoming>> {
        self.rx.poll_recv(cx)
    }
}

/// Shared RAII close guard for an inbound connection: keeps the connection
/// open while either [`Incoming`] or any accepted [`BiStream`] is still alive,
/// and actively closes it once the last owner drops.
struct InboundCloseGuard {
    conn: Connection,
}

impl Drop for InboundCloseGuard {
    fn drop(&mut self) {
        if self.conn.close_reason().is_none() {
            self.conn.close(0u32.into(), b"inbound handler closed");
        }
    }
}

/// An inbound connection whose handshake (including ALPN) has completed.
pub struct Incoming {
    peer: NodeId,
    alpn: String,
    conn: Connection,
    close_guard: Arc<InboundCloseGuard>,
}

impl Incoming {
    pub fn peer(&self) -> NodeId {
        self.peer
    }

    pub fn alpn(&self) -> &str {
        &self.alpn
    }

    /// #1149：用应用关闭码 [`crate::NOT_PAIRED_CLOSE_CODE`] 关掉这条连接
    /// （配对窗口关闭后，收回在场的未配对连接）。
    pub fn close_not_paired(&self) {
        self.conn
            .close(crate::NOT_PAIRED_CLOSE_CODE.into(), b"not_paired");
    }

    fn close_with_reason(&self, reason: &[u8]) {
        if self.conn.close_reason().is_none() {
            self.conn.close(0u32.into(), reason);
        }
    }

    /// Accept the next bidirectional stream the dialer opens.
    /// QUIC streams are lazy: this resolves once the dialer sends data.
    pub async fn accept_bi(&self) -> Result<BiStream> {
        let (send, recv) = self
            .conn
            .accept_bi()
            .await
            .map_err(|e| conn_err(&self.conn, e))?;
        Ok(BiStream {
            send,
            recv,
            conn: self.conn.clone(),
            _lease: None,
            _inbound_guard: Some(Arc::clone(&self.close_guard)),
        })
    }
}

/// A bidirectional stream carrying length-prefixed frames (详细设计 §3.2
/// control plane). Frames are opaque bytes here — encoding/decoding lives
/// in `proto::codec`; the 4-byte LE length header is shared wire format.
pub struct BiStream {
    /// Shared inbound close guard so dropping [`Incoming`] after `accept_bi()`
    /// never kills an in-use stream, while dropping the last owner closes the
    /// inbound connection before `send` emits a trailing stream FIN.
    _inbound_guard: Option<Arc<InboundCloseGuard>>,
    send: SendStream,
    recv: RecvStream,
    /// #1122：所属连接——流出错时看它是不是被对端用应用关闭码关掉的。
    conn: Connection,
    /// Outbound connection lease (present for pooled outbound streams, `None`
    /// for inbound streams and mobile dedicated streams).
    _lease: Option<ConnectionLease>,
}

/// #1122：拨号失败。对端握手后用应用关闭码拒绝了这次连接（准入钩子的 401）⇒
/// [`TransportError::PeerClosed`]；其余 ⇒ [`TransportError::Connect`]。
pub(crate) fn connect_err(peer: NodeId, e: iroh::endpoint::ConnectError) -> TransportError {
    match e {
        iroh::endpoint::ConnectError::Connection {
            source: iroh::endpoint::ConnectionError::ApplicationClosed(close),
            ..
        } => TransportError::PeerClosed {
            peer,
            code: close.error_code.into_inner(),
        },
        e => TransportError::Connect {
            peer,
            reason: e.to_string(),
        },
    }
}

/// #1122：连接被对端用应用关闭码关掉（关闭帧来自经 TLS 认证的对端）？是就交出
/// 带对端与关闭码的有类型错误。本地关闭、超时、网络断都不算。
pub(crate) fn peer_closed(conn: &Connection) -> Option<TransportError> {
    match conn.close_reason()? {
        iroh::endpoint::ConnectionError::ApplicationClosed(close) => {
            Some(TransportError::PeerClosed {
                peer: NodeId(*conn.remote_id().as_bytes()),
                code: close.error_code.into_inner(),
            })
        }
        _ => None,
    }
}

/// 流 / 连接上的错误：对端应用关闭优先报成 [`TransportError::PeerClosed`]。
fn conn_err(conn: &Connection, e: impl std::fmt::Display) -> TransportError {
    peer_closed(conn).unwrap_or_else(|| TransportError::Io(e.to_string()))
}

/// #1122：读帧正文时每次最多读这么多（缓冲按实际收到的数据增长）。
const READ_CHUNK: usize = 64 * 1024;

/// #1122：全进程的在途帧字节预算（见 [`crate::FRAME_BUDGET_BYTES`]）。
fn frame_budget() -> &'static tokio::sync::Semaphore {
    static BUDGET: std::sync::OnceLock<tokio::sync::Semaphore> = std::sync::OnceLock::new();
    BUDGET.get_or_init(|| tokio::sync::Semaphore::new(crate::FRAME_BUDGET_BYTES as usize))
}

impl BiStream {
    /// Send one complete frame, as produced by `proto::codec::encode`
    /// (the buffer already starts with its 4-byte LE length header).
    pub async fn send_frame(&mut self, frame: &[u8]) -> Result<()> {
        self.send
            .write_all(frame)
            .await
            .map_err(|e| conn_err(&self.conn, e))
    }

    /// Receive one complete frame (header + payload), ready for
    /// `proto::codec::decode`. `Ok(None)` = peer finished cleanly.
    pub async fn recv_frame(&mut self) -> Result<Option<Vec<u8>>> {
        self.recv_frame_max(crate::MAX_FRAME).await
    }

    /// #1122：读一帧，正文不超过 `max` 字节。
    ///
    /// - 不按对端声明的长度预分配：缓冲随实际收到的数据增量增长（每次最多
    ///   [`READ_CHUNK`]），声明了 16 MiB 却只发几个字节的对端只占几个字节。
    /// - 声明长度超过 `max` 直接拒绝，一个字节的正文都不读。
    /// - 正文必须在 [`crate::FRAME_READ_TIMEOUT`] 内读完（含等待在途字节预算），
    ///   慢速发送者超时即放弃这条流。
    /// - 读正文期间占用全进程在途字节预算 [`crate::FRAME_BUDGET_BYTES`]，读完归还。
    pub async fn recv_frame_max(&mut self, max: u32) -> Result<Option<Vec<u8>>> {
        self.recv_frame_within(max, crate::FRAME_READ_TIMEOUT).await
    }

    /// [`Self::recv_frame_max`] with an explicit body deadline (tests use a short one).
    pub async fn recv_frame_within(
        &mut self,
        max: u32,
        deadline: std::time::Duration,
    ) -> Result<Option<Vec<u8>>> {
        let mut header = [0u8; 4];
        match self.recv.read_exact(&mut header).await {
            Ok(()) => {}
            Err(ReadExactError::FinishedEarly(0)) => return Ok(None),
            Err(e) => return Err(conn_err(&self.conn, e)),
        }
        let len = u32::from_le_bytes(header);
        let max = max.min(crate::MAX_FRAME);
        if len > max {
            return Err(TransportError::FrameTooLarge { len, max });
        }
        let recv = &mut self.recv;
        let conn = &self.conn;
        let body = async move {
            let _budget = frame_budget()
                .acquire_many(len.max(1))
                .await
                .map_err(|e| TransportError::Io(e.to_string()))?;
            let mut frame = Vec::with_capacity(4 + (len as usize).min(READ_CHUNK));
            frame.extend_from_slice(&header);
            let mut chunk = vec![0u8; READ_CHUNK.min(len as usize)];
            while frame.len() < 4 + len as usize {
                let want = (4 + len as usize - frame.len()).min(chunk.len());
                match recv.read(&mut chunk[..want]).await {
                    Ok(Some(n)) => frame.extend_from_slice(&chunk[..n]),
                    Ok(None) => {
                        return Err(TransportError::TruncatedFrame {
                            expected: len as usize,
                            got: frame.len() - 4,
                        })
                    }
                    Err(e) => return Err(conn_err(conn, e)),
                }
            }
            Ok(Some(frame))
        };
        tokio::time::timeout(deadline, body)
            .await
            .map_err(|_| TransportError::FrameTimeout(deadline))?
    }

    /// Read the next chunk of raw (unframed) bytes — a raw-stream plane's
    /// payload after its header frame.
    /// `Ok(None)` = sender finished.
    pub async fn recv_chunk(&mut self, max: usize) -> Result<Option<Vec<u8>>> {
        let mut buf = vec![0u8; max];
        match self.recv.read(&mut buf).await {
            Ok(Some(n)) => {
                buf.truncate(n);
                Ok(Some(buf))
            }
            Ok(None) => Ok(None),
            Err(e) => Err(conn_err(&self.conn, e)),
        }
    }

    /// Finish the send side (graceful half-close). The peer's
    /// `recv_frame` then returns `Ok(None)`.
    pub fn finish(&mut self) -> Result<()> {
        self.send.finish().map_err(|e| conn_err(&self.conn, e))
    }

    /// #1119：等对端确认收齐这条流已发出的全部数据（QUIC 层确认，不代表对端
    /// 已处理）。在 [`Self::finish`] 之后、主动关闭连接之前用——QUIC 的连接关闭
    /// 会丢弃尚未送达的流数据。对端停止接收或连接已断也算结束。
    pub async fn delivered(&self) {
        let _ = self.send.stopped().await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Minimal `StreamExt::next` stand-in (no futures-util dependency).
    async fn next_incoming<S: futures_core::Stream + Unpin>(s: &mut S) -> Option<S::Item> {
        std::future::poll_fn(|cx| Pin::new(&mut *s).poll_next(cx)).await
    }

    fn ctrl_loopback() -> TransportConfig {
        TransportConfig::loopback(vec![crate::ALPN_CTRL.into()])
    }

    /// #2410 INV-2/INV-3：`loopback` 锁定 `127.0.0.1:0`，`offline` 与
    /// `from_endpoints` 保持 `bind_addr: None`（不锁回环）。
    #[test]
    fn transport_config_constructors_keep_expected_bind_addrs() {
        let lp = TransportConfig::loopback(vec![crate::ALPN_CTRL.into()]);
        assert_eq!(lp.bind_addr, Some(SocketAddr::from(([127, 0, 0, 1], 0))));
        assert!(!lp.n0_services);
        assert!(lp.relay_urls.is_empty());

        let off = TransportConfig::offline(vec![crate::ALPN_CTRL.into()]);
        assert_eq!(off.bind_addr, None);
        assert!(!off.n0_services);
        assert!(off.relay_urls.is_empty());

        let prod = TransportConfig::from_endpoints(
            vec!["https://relay.example".into()],
            vec![crate::ALPN_CTRL.into()],
        );
        assert_eq!(prod.bind_addr, None);
        assert!(prod.n0_services);
        assert_eq!(prod.relay_urls, vec!["https://relay.example"]);
    }

    /// #1270：上报地址只留本端点自己的中继，直连地址不动。三种端点形态各验一遍：自定义
    /// 中继、n0 默认中继、离线（没有中继）。反证：`scoped` 不再过滤中继（`Relay(_) => true`），
    /// 「别处的中继被丢掉」三条断言变红；过滤掉全部中继，「自己的中继留着」两条变红。
    #[test]
    fn reported_address_keeps_only_this_endpoints_own_relays() {
        let id = SecretKey::from_bytes(&[0x41; 32]).public();
        let ip = TransportAddr::Ip("192.0.2.7:4433".parse().unwrap());
        let elsewhere: RelayUrl = "https://relay.elsewhere.example".parse().unwrap();
        let reported = |relay: &RelayUrl| EndpointAddr {
            id,
            addrs: [
                ip.clone(),
                TransportAddr::Relay(relay.clone()),
                TransportAddr::Relay(elsewhere.clone()),
            ]
            .into(),
        };
        let relays_of = |a: &EndpointAddr| -> Vec<RelayUrl> { a.relay_urls().cloned().collect() };

        let custom = TransportConfig {
            relay_urls: vec!["https://relay.self-host.example".into()],
            ..ctrl_loopback()
        };
        let own = own_relays(&custom).unwrap();
        let kept = scoped(&reported(&own[0]), &own);
        assert_eq!(relays_of(&kept), own, "自定义中继：自己的留着，别处的丢掉");
        assert!(kept.addrs.contains(&ip), "直连地址不动");

        let n0 = TransportConfig::from_endpoints(Vec::new(), vec![crate::ALPN_CTRL.into()]);
        let own = own_relays(&n0).unwrap();
        assert!(!own.is_empty(), "n0 形态有默认中继");
        let kept = scoped(&reported(&own[0]), &own);
        assert_eq!(relays_of(&kept), vec![own[0].clone()], "n0 默认中继：同上");

        let offline = own_relays(&ctrl_loopback()).unwrap();
        assert!(offline.is_empty());
        let kept = scoped(&reported(&elsewhere), &offline);
        assert!(relays_of(&kept).is_empty(), "离线形态：一个中继都不留");
        assert_eq!(kept.addrs.len(), 1, "只剩直连地址");
    }

    /// A reachable ctrl-ALPN server whose accept loop runs (without it the
    /// dialer's handshake never completes).
    async fn serving_peer() -> (IrohTransport, tokio::task::JoinHandle<()>) {
        let server = IrohTransport::bind(ctrl_loopback())
            .await
            .expect("bind server");
        let listener = server.clone();
        let task = tokio::spawn(async move {
            let mut incoming = listener.listen().await;
            let mut held = Vec::new();
            while let Some(inc) = next_incoming(&mut incoming).await {
                held.push(inc);
            }
        });
        (server, task)
    }

    /// Register a peer whose only address is a bound-but-never-read UDP
    /// socket: nothing answers and no ICMP unreachable comes back, so a
    /// handshake to it hangs until iroh's own connect timeout.
    fn blackhole_peer(client: &IrohTransport) -> (NodeId, std::net::UdpSocket) {
        let sink = std::net::UdpSocket::bind("127.0.0.1:0").expect("bind blackhole");
        let id = SecretKey::from_bytes(&[0x42; 32]).public();
        let addr = EndpointAddr {
            id,
            addrs: [TransportAddr::Ip(
                sink.local_addr().expect("blackhole addr"),
            )]
            .into_iter()
            .collect(),
        };
        (client.add_peer(PeerAddr(addr)), sink)
    }

    /// NET-26 (#419): a handshake hung on one peer must not queue another
    /// peer's first connect behind it. With the old transport-wide gate,
    /// B's connect waits for A's handshake to time out and this budget fails.
    #[tokio::test]
    async fn hung_handshake_to_one_peer_does_not_block_another_peer() {
        let client = IrohTransport::bind(ctrl_loopback())
            .await
            .expect("bind client");
        let (server, server_task) = serving_peer().await;
        let reachable = client.add_peer(server.local_addr());
        let (blackhole, _sink) = blackhole_peer(&client);

        let hung_client = client.clone();
        let hung = tokio::spawn(async move {
            hung_client
                .acquire_leased(blackhole, None, crate::ALPN_CTRL)
                .await
                .map(|_| ())
        });
        // Let the hung handshake take its gate first.
        tokio::time::sleep(Duration::from_millis(300)).await;
        assert!(
            !hung.is_finished(),
            "blackhole handshake must still be pending"
        );

        let started = Instant::now();
        let leased = tokio::time::timeout(
            Duration::from_secs(5),
            client.acquire_leased(reachable, None, crate::ALPN_CTRL),
        )
        .await
        .expect("connect to a reachable peer must not wait on another peer's hung handshake")
        .expect("connect to reachable peer");
        assert_eq!(NodeId(*leased.conn.remote_id().as_bytes()), reachable);
        eprintln!("reachable peer connected in {:?}", started.elapsed());
        assert!(
            !hung.is_finished(),
            "blackhole handshake should still be hanging"
        );

        hung.abort();
        server_task.abort();
        client.close().await;
        server.close().await;
    }

    /// The gate's original job (a9ea255f): concurrent cache misses for the
    /// SAME `(peer, ALPN)` share one handshake instead of racing duplicates.
    #[tokio::test]
    async fn concurrent_connects_to_one_key_share_one_handshake() {
        let client = IrohTransport::bind(ctrl_loopback())
            .await
            .expect("bind client");
        let (server, server_task) = serving_peer().await;
        let peer = client.add_peer(server.local_addr());

        let attempts: Vec<_> = (0..8)
            .map(|_| {
                let client = client.clone();
                tokio::spawn(async move {
                    client
                        .acquire_leased(peer, None, crate::ALPN_CTRL)
                        .await
                        .expect("connect")
                        .stable_id()
                })
            })
            .collect();
        let mut ids = std::collections::BTreeSet::new();
        for attempt in attempts {
            ids.insert(attempt.await.expect("connect task"));
        }
        assert_eq!(
            ids.len(),
            1,
            "one key must yield exactly one handshake, got {ids:?}"
        );

        server_task.abort();
        client.close().await;
        server.close().await;
    }

    /// Diagnostic: how long a blackhole handshake hangs on its own. The
    /// budget in the cross-peer test must sit well below this.
    #[tokio::test]
    #[ignore = "diagnostic: measures the iroh connect timeout (slow)"]
    async fn measure_blackhole_handshake_duration() {
        let client = IrohTransport::bind(ctrl_loopback())
            .await
            .expect("bind client");
        let (blackhole, _sink) = blackhole_peer(&client);
        let started = Instant::now();
        let result = client
            .acquire_leased(blackhole, None, crate::ALPN_CTRL)
            .await;
        eprintln!(
            "blackhole connect ended after {:?}: {:?}",
            started.elapsed(),
            result.map(|_| ())
        );
        client.close().await;
    }

    #[tokio::test]
    async fn node_id_from_secret_key_matches_bound_endpoint() {
        // DAE-02 根基：不 bind 预派的 node_id 必须与真实 endpoint 的
        // node_id 逐字节一致——main 用它在 transport bind 之前跑单实例
        // claim（socket_name 依赖 node_id）。漂移 = 身份错乱。
        let secret = [0x77; 32];
        let predicted = node_id_from_secret_key(&secret);
        let mut cfg = TransportConfig::loopback(vec![crate::ALPN_CTRL.into()]);
        cfg.secret_key = Some(secret);
        let tp = IrohTransport::bind(cfg).await.unwrap();
        assert_eq!(
            tp.node_id(),
            predicted,
            "pre-derived node id must match the bound endpoint"
        );
        assert_eq!(predicted.to_string().len(), 64);
    }
}
