//! Integration tests for #2475 (`docs/decisions/2026-12-26-0142-desktop-connection-lease.md`):
//! - `TC-CORE-001`: active outbound lease survives idle sweep across `idle_timeout`
//!   and is evicted at the exact boundary after release.
//! - `TC-CORE-002`: inbound connections stay isolated from the outbound cache,
//!   survive outbound sweeps, share a unified read-only snapshot, and orphan
//!   inbound connections are actively closed.
//! - `TC-CORE-003`: shared `ALPN_BLOBS` stall retirement preserves concurrent
//!   healthy streams and closes on tail lease drop; `close_peer` advances peer
//!   epoch to fence in-flight redials and closes inbound, superseded, and
//!   desktop `dial_dedicated` connections with `UNPAIRED_CLOSE_CODE` (410).
//! - `TC-CORE-004`: non-tail lease release at `t=50ms` never rewrites
//!   `last_idle_at`, read-only status sampling every 25ms never extends idle
//!   lifetime, and eviction fires at exact `t_tail + idle_timeout`.

use std::path::Path;
use std::pin::Pin;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use futures_core::Stream;
use iroh::protocol::Router as IrohRouter;
use iroh::{Endpoint, EndpointAddr};
use iroh_blobs::provider::events::{
    ConnectMode, EventMask, EventSender, ObserveMode, ProviderMessage, RequestMode, ThrottleMode,
};
use iroh_blobs::store::fs::FsStore;
use iroh_blobs::BlobsProtocol;
use tokio::sync::Notify;
use transport::{
    BeforeInsertHook, Blobs, ConnInfo, ConnectionStatus, IrohTransport, MonotonicClock, PathKind,
    PeerAddr, Transport, TransportConfig, TransportError, VideoRangeStream, ALPN_BLOBS, ALPN_CTRL,
    NOT_PAIRED_CLOSE_CODE, UNPAIRED_CLOSE_CODE,
};

#[derive(Clone)]
struct TestClock {
    now: Arc<Mutex<Instant>>,
}

impl TestClock {
    fn new() -> Self {
        Self {
            now: Arc::new(Mutex::new(Instant::now())),
        }
    }

    fn now(&self) -> Instant {
        *self.now.lock().unwrap()
    }

    fn advance(&self, delta: Duration) -> Instant {
        let mut g = self.now.lock().unwrap();
        *g += delta;
        *g
    }

    fn monotonic(&self) -> MonotonicClock {
        let now = Arc::clone(&self.now);
        Arc::new(move || *now.lock().unwrap())
    }
}

fn payload(len: usize, seed: u64) -> Vec<u8> {
    let mut v = Vec::with_capacity(len);
    let mut s = seed;
    while v.len() < len {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        v.extend_from_slice(&s.to_le_bytes());
    }
    v.truncate(len);
    v
}

fn frame(body: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(4 + body.len());
    out.extend_from_slice(&(body.len() as u32).to_le_bytes());
    out.extend_from_slice(body);
    out
}

async fn next_incoming<S: Stream + Unpin>(s: &mut S) -> Option<S::Item> {
    std::future::poll_fn(|cx| Pin::new(&mut *s).poll_next(cx)).await
}

async fn wait_for_condition(desc: &str, mut cond: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while !cond() {
        assert!(Instant::now() < deadline, "timed out waiting for: {desc}");
        tokio::task::yield_now().await;
    }
}

async fn bind_test_transport(
    alpns: Vec<String>,
    idle_timeout: Duration,
    clock: &TestClock,
) -> IrohTransport {
    IrohTransport::bind_for_lease_test(
        TransportConfig::loopback(alpns),
        idle_timeout,
        clock.monotonic(),
        false,
    )
    .await
    .expect("bind test transport")
}

async fn bind_blobs_provider(
    dir: &Path,
    data: &[u8],
) -> (IrohTransport, Blobs, [u8; 32], PeerAddr, String) {
    let tp = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
        .await
        .expect("bind provider");
    let src = dir.join("blob.bin");
    std::fs::write(&src, data).expect("write source blob");
    let hash = *blake3::hash(data).as_bytes();
    let mut blobs = Blobs::open(&tp, &dir.join("provider-store"))
        .await
        .expect("open provider store");
    blobs.serve();
    let ticket = blobs.push(hash, &src).await.expect("push blob");
    let addr = tp.local_addr();
    (tp, blobs, hash, addr, ticket)
}

/// TC-CORE-001 (INV-2475-1):
/// Holding an active outbound `ConnectionLease` protects an 8 MiB streaming
/// fetch paused at chunk 2 across `idle_timeout` (150ms -> 500ms); after the
/// fetch finishes and drops the lease, the connection stays alive at +149ms
/// and is evicted at exact +150ms.
#[tokio::test(flavor = "multi_thread")]
async fn tc_core_001_active_lease_survives_idle_sweep_and_evicts_at_exact_boundary() {
    let dir = tempfile::tempdir().unwrap();
    let data = payload(8 * 1024 * 1024, 0x2475_0001_0000_0001);
    let (provider_tp, provider_blobs, hash, provider_addr, _ticket) =
        bind_blobs_provider(dir.path(), &data).await;
    let provider_id = provider_tp.node_id();

    let clock = TestClock::new();
    let idle_timeout = Duration::from_millis(150);
    let rx_tp = bind_test_transport(
        vec![ALPN_CTRL.into(), ALPN_BLOBS.into()],
        idle_timeout,
        &clock,
    )
    .await;
    let rx_blobs = Arc::new(
        Blobs::open(&rx_tp, &dir.path().join("rx-store"))
            .await
            .expect("open rx store"),
    );

    let at_chunk_2 = Arc::new(Notify::new());
    let resume_fetch = Arc::new(Notify::new());
    let chunk_events = Arc::new(AtomicUsize::new(0));
    let connected_status = Arc::new(Mutex::new(None));

    let fetch_task = {
        let rx_blobs = Arc::clone(&rx_blobs);
        let provider_addr = provider_addr.clone();
        let at_chunk_2 = Arc::clone(&at_chunk_2);
        let resume_fetch = Arc::clone(&resume_fetch);
        let chunk_events = Arc::clone(&chunk_events);
        let connected_status = Arc::clone(&connected_status);
        tokio::spawn(async move {
            rx_blobs
                .fetch_from_with_stall_and_progress_hook(
                    &provider_addr,
                    hash,
                    Duration::from_secs(30),
                    move |st| {
                        *connected_status.lock().unwrap() = Some(st);
                    },
                    move |_bytes| {
                        let at_chunk_2 = Arc::clone(&at_chunk_2);
                        let resume_fetch = Arc::clone(&resume_fetch);
                        let seq = chunk_events.fetch_add(1, Ordering::SeqCst) + 1;
                        async move {
                            if seq == 2 {
                                at_chunk_2.notify_one();
                                resume_fetch.notified().await;
                            }
                        }
                    },
                )
                .await
        })
    };

    tokio::time::timeout(Duration::from_secs(10), at_chunk_2.notified())
        .await
        .expect("8 MiB fetch should reach chunk 2");
    assert_eq!(
        *connected_status.lock().unwrap(),
        Some(ConnectionStatus::Direct),
        "lease-bound path observation must report Direct"
    );

    let (stable_id, active_leases, _) = rx_tp
        .outbound_reusable_snapshot(provider_id, ALPN_BLOBS)
        .expect("active blobs connection must be in reusable outbound table");
    assert_eq!(active_leases, 1, "active fetch must hold exactly 1 lease");

    // Advance virtual clock well past 150ms idle threshold while transfer is active.
    for step in [150u64, 150, 200] {
        clock.advance(Duration::from_millis(step));
        assert_eq!(
            rx_tp.evict_idle_now(),
            0,
            "active leased connection must never be evicted by idle sweep"
        );
        let snap = rx_tp
            .outbound_reusable_snapshot(provider_id, ALPN_BLOBS)
            .expect("leased connection must remain reusable and live");
        assert_eq!(
            snap.0, stable_id,
            "connection stable_id must stay identical"
        );
        assert_eq!(snap.1, 1, "lease count must remain 1 during transfer");
    }

    resume_fetch.notify_one();
    fetch_task
        .await
        .expect("fetch task join")
        .expect("8 MiB fetch must complete cleanly after sweep");

    let dest = dir.path().join("exported.bin");
    rx_blobs.export_to(hash, &dest).await.expect("export 8 MiB");
    let got = std::fs::read(&dest).expect("read exported");
    assert_eq!(got.len(), data.len());
    assert_eq!(*blake3::hash(&got).as_bytes(), hash);

    let t_release = clock.now();
    let (sid_after, leases_after, idle_at) = rx_tp
        .outbound_reusable_snapshot(provider_id, ALPN_BLOBS)
        .expect("completed connection should stay pooled until idle_timeout");
    assert_eq!(sid_after, stable_id);
    assert_eq!(leases_after, 0);
    assert_eq!(idle_at, t_release);

    // Boundary: +149ms must still stay alive; +150ms must evict cleanly.
    clock.advance(Duration::from_millis(149));
    assert_eq!(
        rx_tp.evict_idle_now(),
        0,
        "connection at idle_timeout - 1ms must survive"
    );
    assert!(rx_tp
        .outbound_reusable_snapshot(provider_id, ALPN_BLOBS)
        .is_some());

    clock.advance(Duration::from_millis(1));
    assert_eq!(
        rx_tp.evict_idle_now(),
        1,
        "connection at exact idle_timeout must be evicted"
    );
    assert!(rx_tp
        .outbound_reusable_snapshot(provider_id, ALPN_BLOBS)
        .is_none());
    assert!(rx_tp.outbound_live_ids(provider_id).is_empty());

    if let Ok(blobs) = Arc::try_unwrap(rx_blobs) {
        blobs.close().await;
    }
    rx_tp.close().await;
    provider_blobs.close().await;
    provider_tp.close().await;
}

/// TC-CORE-002 (INV-2475-3 & INV-2475-4):
/// Inbound connections never enter `OutboundTable` or overwrite outbound keys;
/// silent inbound subscriptions survive outbound sweeps > 500ms and deliver
/// push frames; unified read-only snapshot works when only inbound exists;
/// orphan inbound connections (no blobs_handler, cancelled handler task,
/// dropped listener channel, quota/admission reject) are explicitly closed and
/// removed from `inbound`.
#[tokio::test(flavor = "multi_thread")]
async fn tc_core_002_inbound_isolation_push_survival_explicit_close_and_unified_snapshot() {
    let clock = TestClock::new();
    let idle_timeout = Duration::from_millis(150);
    // Desktop listens on CTRL + BLOBS with NO blobs_handler installed.
    let desktop = bind_test_transport(
        vec![ALPN_CTRL.into(), ALPN_BLOBS.into()],
        idle_timeout,
        &clock,
    )
    .await;
    let phone = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_CTRL.into()]))
        .await
        .expect("bind phone");
    let phone_id = desktop.add_peer(phone.local_addr());
    let desktop_id = phone.add_peer(desktop.local_addr());

    // Phone accepts one inbound ctrl stream from desktop so desktop has a live outbound slot.
    let phone_listener = phone.clone();
    let phone_srv = tokio::spawn(async move {
        let mut inc = phone_listener.listen().await;
        let conn = next_incoming(&mut inc)
            .await
            .expect("outbound from desktop");
        let mut bi = conn.accept_bi().await.expect("accept bi");
        // 读到首帧后保留 conn 与 bi 存活（由下方 phone_srv.abort() 清理）。
        // 若在这里读到 FIN 就 drop，会把 CONNECTION_CLOSE 提前送到 desktop，
        // evict_idle_now() 会把它算进 closed_ids 而不是 to_evict（Windows 多核调度下必现，#2499）。
        let _ = bi.recv_frame().await;
        let _held = (conn, bi);
        std::future::pending::<()>().await;
    });

    let mut desktop_out = desktop
        .connect(phone_id, ALPN_CTRL)
        .await
        .expect("desktop outbound ctrl");
    desktop_out
        .send_frame(&frame(b"outbound-init"))
        .await
        .expect("send init");
    let (outbound_id, out_leases, _) = desktop
        .outbound_reusable_snapshot(phone_id, ALPN_CTRL)
        .expect("desktop outbound slot");
    assert_eq!(out_leases, 1);

    // Desktop listen loop yields inbound connections to this test.
    let desktop_listener = desktop.clone();
    let mut desktop_inc = desktop_listener.listen().await;

    // Phone opens a long-lived inbound subscription connection to desktop.
    let mut sub_client = phone
        .connect(desktop_id, ALPN_CTRL)
        .await
        .expect("phone inbound subscribe");
    sub_client
        .send_frame(&frame(b"timeline.subscribe"))
        .await
        .expect("send subscribe");

    let sub_inc = tokio::time::timeout(Duration::from_secs(5), next_incoming(&mut desktop_inc))
        .await
        .expect("desktop receives inbound subscribe")
        .expect("inbound connection");
    let mut sub_server_bi = sub_inc.accept_bi().await.expect("accept subscribe stream");
    let req = sub_server_bi
        .recv_frame()
        .await
        .expect("recv subscribe")
        .expect("frame");
    assert_eq!(&req[4..], b"timeline.subscribe");

    let inbound_ids = desktop.inbound_live_ids(phone_id);
    assert_eq!(inbound_ids.len(), 1);
    let inbound_id = inbound_ids[0];
    assert_ne!(
        inbound_id, outbound_id,
        "inbound and outbound connections must have distinct stable_ids"
    );
    assert_eq!(
        desktop
            .outbound_reusable_snapshot(phone_id, ALPN_CTRL)
            .expect("outbound slot must not be overwritten by inbound")
            .0,
        outbound_id
    );

    // Drop desktop's outbound stream, advance clock 500ms, evict outbound only.
    drop(desktop_out);
    clock.advance(Duration::from_millis(500));
    assert_eq!(
        desktop.evict_idle_now(),
        1,
        "only the idle outbound connection should be evicted"
    );
    assert!(desktop.outbound_live_ids(phone_id).is_empty());
    assert_eq!(
        desktop.inbound_live_ids(phone_id),
        vec![inbound_id],
        "silent inbound subscription must NOT be evicted by outbound reaper"
    );

    // Unified read-only snapshot when ONLY inbound connection exists.
    assert_eq!(
        desktop.connection_status(phone_id),
        ConnectionStatus::Direct
    );
    assert_eq!(desktop.conn_info(phone_id).path, Some(PathKind::Lan));
    assert_eq!(
        desktop.path_of(phone_id, ALPN_CTRL).and_then(|c| c.path),
        Some(PathKind::Lan)
    );

    // Push event over the long-silent inbound subscription arrives cleanly.
    sub_server_bi
        .send_frame(&frame(b"push:timeline.invalidated"))
        .await
        .expect("send push over silent inbound");
    let pushed = tokio::time::timeout(Duration::from_secs(5), sub_client.recv_frame())
        .await
        .expect("push arrives promptly")
        .expect("recv ok")
        .expect("push frame");
    assert_eq!(&pushed[4..], b"push:timeline.invalidated");

    // (a) No blobs_handler: inbound ALPN_BLOBS connection is explicitly closed.
    let no_blobs_peer = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
        .await
        .expect("bind no_blobs_peer");
    no_blobs_peer.add_peer(desktop.local_addr());
    // 无 blobs_handler 时服务端在握手完成即主动关闭；Windows 上 close 可能先于 open_bi 返回到达，
    // connect() 本身就直接返回 Err(PeerClosed)。流级 FIN（Ok(None)）或连接级 Err 都算「被服务端关闭」#2499。
    let closed = match no_blobs_peer.connect(desktop_id, ALPN_BLOBS).await {
        Ok(mut blobs_bi) => {
            let _ = blobs_bi.send_frame(&frame(b"probe")).await;
            let res = tokio::time::timeout(Duration::from_secs(5), blobs_bi.recv_frame())
                .await
                .expect("no blobs_handler must actively close connection");
            matches!(res, Ok(None) | Err(_))
        }
        Err(_) => true,
    };
    assert!(
        closed,
        "expected close error after connecting without blobs_handler"
    );
    wait_for_condition("no_blobs_peer removed from inbound", || {
        desktop.inbound_tracked_count(no_blobs_peer.node_id()) == 0
    })
    .await;

    // (b) Handler task cancelled: Incoming::drop actively closes connection.
    let cancelled_peer = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_CTRL.into()]))
        .await
        .expect("bind cancelled_peer");
    cancelled_peer.add_peer(desktop.local_addr());
    let mut cancelled_bi = cancelled_peer
        .connect(desktop_id, ALPN_CTRL)
        .await
        .expect("dial for cancelled handler");
    cancelled_bi
        .send_frame(&frame(b"ping"))
        .await
        .expect("send ping");
    let inc_to_cancel =
        tokio::time::timeout(Duration::from_secs(5), next_incoming(&mut desktop_inc))
            .await
            .expect("receive inbound for cancel")
            .expect("incoming");
    let accepted_ready = Arc::new(Notify::new());
    let accepted_ready_tx = Arc::clone(&accepted_ready);
    let handler_task = tokio::spawn(async move {
        let mut bi = inc_to_cancel.accept_bi().await.expect("accept bi");
        let _ = bi.recv_frame().await;
        accepted_ready_tx.notify_one();
        std::future::pending::<()>().await;
    });
    accepted_ready.notified().await;
    handler_task.abort();
    let _ = handler_task.await;
    let res = tokio::time::timeout(Duration::from_secs(5), cancelled_bi.recv_frame())
        .await
        .expect("cancelled handler must actively close inbound connection");
    // abort 释放 BiStream 与 Incoming 时，流级 FIN（Ok(None)）可能先于 CONNECTION_CLOSE（Err）到达；
    // 两者均代表对端已关闭，不能收到有效帧，且下方仍要求 inbound_tracked_count 归零（#2499）。
    assert!(
        matches!(res, Ok(None) | Err(_)),
        "expected close after task cancel, got {res:?}"
    );
    wait_for_condition("cancelled_peer removed from inbound", || {
        desktop.inbound_tracked_count(cancelled_peer.node_id()) == 0
    })
    .await;

    // (b2) Dropping Incoming after handing off an accepted BiStream keeps the
    // stream usable until the BiStream itself drops, then closes promptly.
    let handoff_peer = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_CTRL.into()]))
        .await
        .expect("bind handoff_peer");
    handoff_peer.add_peer(desktop.local_addr());
    let mut handoff_client = handoff_peer
        .connect(desktop_id, ALPN_CTRL)
        .await
        .expect("dial for handoff");
    handoff_client
        .send_frame(&frame(b"before-drop-inc"))
        .await
        .expect("send before drop");
    let handoff_inc = tokio::time::timeout(Duration::from_secs(5), next_incoming(&mut desktop_inc))
        .await
        .expect("receive inbound for handoff")
        .expect("incoming");
    let mut handoff_server_bi = handoff_inc.accept_bi().await.expect("accept handoff bi");
    drop(handoff_inc);
    let got_before = handoff_server_bi
        .recv_frame()
        .await
        .expect("recv ok after dropping Incoming")
        .expect("frame");
    assert_eq!(&got_before[4..], b"before-drop-inc");
    handoff_server_bi
        .send_frame(&frame(b"still-alive"))
        .await
        .expect("send ok after dropping Incoming");
    let echo = tokio::time::timeout(Duration::from_secs(5), handoff_client.recv_frame())
        .await
        .expect("client receives reply after server dropped Incoming")
        .expect("recv ok")
        .expect("frame");
    assert_eq!(&echo[4..], b"still-alive");
    drop(handoff_server_bi);
    let res = tokio::time::timeout(Duration::from_secs(5), handoff_client.recv_frame())
        .await
        .expect("dropping final BiStream owner closes inbound connection");
    // 同 (b)：BiStream 析构时流级 FIN（Ok(None)）可能先于 CONNECTION_CLOSE（Err）到达（#2499）。
    assert!(
        matches!(res, Ok(None) | Err(_)),
        "expected close after final BiStream drop, got {res:?}"
    );
    wait_for_condition("handoff_peer removed from inbound", || {
        desktop.inbound_tracked_count(handoff_peer.node_id()) == 0
    })
    .await;
    handoff_peer.close().await;

    // (c) Quota / classify == None rejection via close_not_paired sends 401.
    let rejected_peer = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_CTRL.into()]))
        .await
        .expect("bind rejected_peer");
    rejected_peer.add_peer(desktop.local_addr());
    let mut rejected_bi = rejected_peer
        .connect(desktop_id, ALPN_CTRL)
        .await
        .expect("dial for quota reject");
    rejected_bi
        .send_frame(&frame(b"hello"))
        .await
        .expect("send hello");
    let rejected_inc =
        tokio::time::timeout(Duration::from_secs(5), next_incoming(&mut desktop_inc))
            .await
            .expect("receive inbound for reject")
            .expect("incoming");
    rejected_inc.close_not_paired();
    drop(rejected_inc);
    let err = tokio::time::timeout(Duration::from_secs(5), rejected_bi.recv_frame())
        .await
        .expect("rejected peer observes close promptly")
        .expect_err("must fail with 401");
    assert!(
        matches!(
            err,
            TransportError::PeerClosed { peer, code }
                if peer == desktop_id && code == u64::from(NOT_PAIRED_CLOSE_CODE)
        ),
        "expected PeerClosed(401), got {err:?}"
    );
    wait_for_condition("rejected_peer removed from inbound", || {
        desktop.inbound_tracked_count(rejected_peer.node_id()) == 0
    })
    .await;

    // (d) Listener receiver dropped: tx.send fails and listen() actively closes.
    let closed_listener_tp =
        bind_test_transport(vec![ALPN_CTRL.into()], idle_timeout, &clock).await;
    let closed_id = closed_listener_tp.node_id();
    let dropped_rx = closed_listener_tp.listen().await;
    drop(dropped_rx);
    let orphan_peer = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_CTRL.into()]))
        .await
        .expect("bind orphan_peer");
    orphan_peer.add_peer(closed_listener_tp.local_addr());
    // 监听通道已 drop 时服务端在握手完成即主动关闭；同 (a)，connect() 自身也可能直接 Err，
    // 已建连时流级 FIN（Ok(None)）与连接级 Err 均视为已关闭（#2499）。
    let closed = match orphan_peer.connect(closed_id, ALPN_CTRL).await {
        Ok(mut orphan_bi) => {
            let _ = orphan_bi.send_frame(&frame(b"hi")).await;
            let res = tokio::time::timeout(Duration::from_secs(5), orphan_bi.recv_frame())
                .await
                .expect("dropped listener channel must actively close connection");
            matches!(res, Ok(None) | Err(_))
        }
        Err(_) => true,
    };
    assert!(closed, "expected close when listener dropped");
    wait_for_condition("orphan_peer removed from inbound", || {
        closed_listener_tp.inbound_tracked_count(orphan_peer.node_id()) == 0
    })
    .await;

    drop(sub_server_bi);
    drop(sub_inc);
    drop(desktop_inc);
    phone_srv.abort();
    orphan_peer.close().await;
    closed_listener_tp.close().await;
    rejected_peer.close().await;
    cancelled_peer.close().await;
    no_blobs_peer.close().await;
    phone.close().await;
    desktop.close().await;
}

/// TC-CORE-003 (Part A — INV-2475-1 shared stall isolation):
/// On a shared `ALPN_BLOBS` connection, Stream B (4 MiB full fetch paused at
/// chunk 2) and Stream A (`fetch_byte_ranges`, stalled with zero bytes) share
/// the exact same QUIC connection (`active_leases == 2`). When Stream A hits
/// `byte_stall`, it destroys its progress stream owner and retires the slot
/// WITHOUT closing the connection; Stream A's retry dials a fresh connection
/// and succeeds, while Stream B finishes all 4 MiB on the original connection
/// and closes the retired connection upon releasing the tail lease.
#[tokio::test(flavor = "multi_thread")]
async fn tc_core_003_shared_stall_preserves_healthy_stream_and_retires_tail() {
    let dir = tempfile::tempdir().unwrap();
    let data_a = payload(128 * 1024, 0x2475_0003_AAAA_0001);
    let data_b = payload(4 * 1024 * 1024, 0x2475_0003_BBBB_0002);
    let src_a = dir.path().join("a.bin");
    let src_b = dir.path().join("b.bin");
    std::fs::write(&src_a, &data_a).unwrap();
    std::fs::write(&src_b, &data_b).unwrap();
    let hash_a = *blake3::hash(&data_a).as_bytes();
    let hash_b = *blake3::hash(&data_b).as_bytes();

    // Custom intercepting blobs provider: stalls the first connection_id that
    // requests `hash_a`, allows `hash_b` immediately, and allows `hash_a` on
    // any subsequent (fresh) connection_id.
    let ep = Endpoint::builder(iroh::endpoint::presets::Minimal)
        .clear_ip_transports()
        .portmapper_config(iroh::endpoint::PortmapperConfig::Disabled)
        .bind_addr(std::net::SocketAddr::from(([127, 0, 0, 1], 0)))
        .unwrap()
        .bind()
        .await
        .unwrap();
    let provider_store = FsStore::load(dir.path().join("custom-provider"))
        .await
        .unwrap();
    let tag_a = provider_store.blobs().add_path(&src_a).await.unwrap();
    let tag_b = provider_store.blobs().add_path(&src_b).await.unwrap();
    assert_eq!(*tag_a.hash.as_bytes(), hash_a);
    assert_eq!(*tag_b.hash.as_bytes(), hash_b);

    let mask = EventMask {
        connected: ConnectMode::None,
        get: RequestMode::Intercept,
        get_many: RequestMode::None,
        push: RequestMode::Disabled,
        observe: ObserveMode::None,
        throttle: ThrottleMode::None,
    };
    let (ev_tx, mut ev_rx) = EventSender::channel(64, mask);
    let stalled_conn_id = Arc::new(Mutex::new(None::<u64>));
    let b_wire_conn_id = Arc::new(Mutex::new(None::<u64>));
    let observed_ab_snapshot = Arc::new(Mutex::new(None::<(usize, usize)>));
    let stream_a_arrived = Arc::new(Notify::new());
    let held_verdicts = Arc::new(Mutex::new(Vec::new()));

    let blobs_proto = BlobsProtocol::new(&provider_store, Some(ev_tx));
    let router = IrohRouter::builder(ep.clone())
        .accept(ALPN_BLOBS.as_bytes(), blobs_proto)
        .spawn();
    let provider_addr = PeerAddr::from_endpoint_addr(EndpointAddr {
        id: ep.id(),
        addrs: ep.addr().addrs,
    });
    let provider_id = provider_addr.node_id();

    let clock = TestClock::new();
    let rx_tp =
        bind_test_transport(vec![ALPN_BLOBS.into()], Duration::from_millis(150), &clock).await;
    let rx_blobs = Arc::new(
        Blobs::open(&rx_tp, &dir.path().join("rx-store"))
            .await
            .unwrap(),
    );

    let provider_event_task = {
        let stalled_conn_id = Arc::clone(&stalled_conn_id);
        let b_wire_conn_id = Arc::clone(&b_wire_conn_id);
        let observed_ab_snapshot = Arc::clone(&observed_ab_snapshot);
        let stream_a_arrived = Arc::clone(&stream_a_arrived);
        let held_verdicts = Arc::clone(&held_verdicts);
        let rx_tp = rx_tp.clone();
        tokio::spawn(async move {
            while let Some(msg) = ev_rx.recv().await {
                if let ProviderMessage::GetRequestReceived(req) = msg {
                    let req_hash = *req.inner.request.hash.as_bytes();
                    let cid = req.inner.connection_id;
                    if req_hash == hash_b {
                        *b_wire_conn_id.lock().unwrap() = Some(cid);
                    }
                    if req_hash == hash_a {
                        let mut first = stalled_conn_id.lock().unwrap();
                        if first.is_none() || *first == Some(cid) {
                            *first = Some(cid);
                            // Capture the receiver-side lease snapshot right as
                            // Stream A's request arrives on the wire (before A's
                            // stall deadline can expire even on loaded CI).
                            if let Some((sid, leases, _)) =
                                rx_tp.outbound_reusable_snapshot(provider_id, ALPN_BLOBS)
                            {
                                *observed_ab_snapshot.lock().unwrap() = Some((sid, leases));
                            }
                            // Hold verdict without replying => zero payload bytes => real stall.
                            held_verdicts.lock().unwrap().push(req.tx);
                            stream_a_arrived.notify_one();
                            continue;
                        }
                    }
                    let _ = req.tx.send(Ok(())).await;
                }
            }
        })
    };

    // Start healthy Stream B and latch it mid-transfer at chunk 2.
    let b_at_chunk_2 = Arc::new(Notify::new());
    let b_resume = Arc::new(Notify::new());
    let b_chunks = Arc::new(AtomicUsize::new(0));
    let stream_b_task = {
        let rx_blobs = Arc::clone(&rx_blobs);
        let provider_addr = provider_addr.clone();
        let b_at_chunk_2 = Arc::clone(&b_at_chunk_2);
        let b_resume = Arc::clone(&b_resume);
        let b_chunks = Arc::clone(&b_chunks);
        tokio::spawn(async move {
            rx_blobs
                .fetch_from_with_stall_and_progress_hook(
                    &provider_addr,
                    hash_b,
                    Duration::from_secs(30),
                    |_| {},
                    move |_| {
                        let b_at_chunk_2 = Arc::clone(&b_at_chunk_2);
                        let b_resume = Arc::clone(&b_resume);
                        let seq = b_chunks.fetch_add(1, Ordering::SeqCst) + 1;
                        async move {
                            if seq == 2 {
                                b_at_chunk_2.notify_one();
                                b_resume.notified().await;
                            }
                        }
                    },
                )
                .await
        })
    };

    tokio::time::timeout(Duration::from_secs(10), b_at_chunk_2.notified())
        .await
        .expect("stream B reaches chunk 2");
    let (conn1_id, leases_before_a, _) = rx_tp
        .outbound_reusable_snapshot(provider_id, ALPN_BLOBS)
        .expect("stream B holds conn1");
    assert_eq!(leases_before_a, 1);

    // Start Stream A (ranged fetch) sharing the exact same ALPN_BLOBS connection.
    let stream_a_task = {
        let rx_blobs = Arc::clone(&rx_blobs);
        let provider_addr = provider_addr.clone();
        tokio::spawn(async move {
            rx_blobs
                .fetch_byte_ranges(
                    &provider_addr,
                    hash_a,
                    std::slice::from_ref(&(0..16384)),
                    Duration::from_millis(600),
                )
                .await
        })
    };

    tokio::time::timeout(Duration::from_secs(5), stream_a_arrived.notified())
        .await
        .expect("stream A request arrives at provider");
    assert_eq!(
        *stalled_conn_id.lock().unwrap(),
        *b_wire_conn_id.lock().unwrap(),
        "provider must observe stream A and stream B on the exact same QUIC connection"
    );
    let (conn_during_ab, leases_during_ab) = observed_ab_snapshot
        .lock()
        .unwrap()
        .expect("shared conn1 snapshot captured when stream A arrived");
    assert_eq!(conn_during_ab, conn1_id, "stream A and B must share conn1");
    assert_eq!(
        leases_during_ab, 2,
        "both streams must hold leases on conn1"
    );

    // Stream A stalls after 250ms, destroys progress stream owner, retires conn1
    // from reusable, but MUST NOT close conn1 because stream B still holds a lease.
    let err_a = tokio::time::timeout(Duration::from_secs(5), stream_a_task)
        .await
        .expect("stream A stall timeout completes")
        .expect("join stream A")
        .expect_err("stream A must fail with stall");
    assert!(
        err_a.to_string().contains("stalled"),
        "expected stall error, got {err_a}"
    );
    assert!(
        rx_tp
            .outbound_reusable_snapshot(provider_id, ALPN_BLOBS)
            .is_none(),
        "retired conn1 must be removed from reusable slot"
    );
    assert!(
        rx_tp.outbound_live_ids(provider_id).contains(&conn1_id),
        "conn1 must stay alive in live_outbound while healthy stream B holds its lease"
    );

    // Stream A retries immediately: dials a fresh connection conn2 != conn1 and succeeds.
    let (size_a, pieces_a) = rx_blobs
        .fetch_byte_ranges(
            &provider_addr,
            hash_a,
            std::slice::from_ref(&(0..16384)),
            Duration::from_secs(10),
        )
        .await
        .expect("stream A retry on fresh connection must succeed");
    assert_eq!(size_a, data_a.len() as u64);
    assert_eq!(&pieces_a[0].1[..16384], &data_a[..16384]);
    let (conn2_id, _, _) = rx_tp
        .outbound_reusable_snapshot(provider_id, ALPN_BLOBS)
        .expect("retry established fresh reusable conn2");
    assert_ne!(conn2_id, conn1_id, "retry must dial a fresh connection");

    // Resume healthy Stream B: completes all 4 MiB on original conn1 without error!
    b_resume.notify_one();
    tokio::time::timeout(Duration::from_secs(15), stream_b_task)
        .await
        .expect("stream B completes promptly")
        .expect("join stream B")
        .expect("healthy stream B on shared conn1 must NOT be killed by stream A stall");
    let dest_b = dir.path().join("b-out.bin");
    rx_blobs.export_to(hash_b, &dest_b).await.unwrap();
    let got_b = std::fs::read(&dest_b).unwrap();
    assert_eq!(got_b.len(), data_b.len());
    assert_eq!(*blake3::hash(&got_b).as_bytes(), hash_b);

    // Dropping Stream B's tail lease must automatically close retired conn1 while keeping conn2.
    assert!(
        !rx_tp.outbound_live_ids(provider_id).contains(&conn1_id),
        "tail lease release must close and remove retired conn1"
    );
    assert!(
        rx_tp.outbound_live_ids(provider_id).contains(&conn2_id),
        "fresh conn2 must remain unaffected"
    );

    // Sole-holder stall (`active_leases == 1`) closes the connection immediately.
    // Force a stall on conn2 by inserting conn2's server-side ID into stalled_conn_id?
    // Even cleaner: request hash_a again after resetting stalled_conn_id to None.
    *stalled_conn_id.lock().unwrap() = None;
    let sole_err = rx_blobs
        .fetch_byte_ranges(
            &provider_addr,
            hash_a,
            std::slice::from_ref(&(16384..32768)),
            Duration::from_millis(200),
        )
        .await
        .expect_err("sole holder stall must fail");
    assert!(sole_err.to_string().contains("stalled"));
    assert!(
        !rx_tp.outbound_live_ids(provider_id).contains(&conn2_id),
        "sole-holder stall must close conn2 immediately"
    );

    provider_event_task.abort();
    drop(held_verdicts);
    let _ = router.shutdown().await;
    let _ = provider_store.shutdown().await;
    if let Ok(blobs) = Arc::try_unwrap(rx_blobs) {
        blobs.close().await;
    }
    rx_tp.close().await;
}

/// TC-CORE-003 (Part B — INV-2475-2 epoch fencing, superseded & desktop `dial_dedicated`):
/// `close_peer(peer_a)` atomically advances `peer_epochs[peer_a]`, closes
/// live inbound, live/superseded outbound, and active desktop `VideoRangeStream`
/// (`dial_dedicated`) connections with `UNPAIRED_CLOSE_CODE` (410) exactly once;
/// catches an in-flight redial paused before insert and closes it with 410
/// without inserting it into `OutboundTable`; ignores pre-closed connections,
/// leaves unrelated `peer_c` untouched, and allows a fresh post-unpair re-pair.
#[tokio::test(flavor = "multi_thread")]
async fn tc_core_003_close_peer_epoch_fences_redial_superseded_and_dedicated() {
    let dir = tempfile::tempdir().unwrap();
    let clock = TestClock::new();
    let desktop = bind_test_transport(
        vec![ALPN_CTRL.into(), ALPN_BLOBS.into()],
        Duration::from_millis(150),
        &clock,
    )
    .await;

    // Peer A serves both ALPN_CTRL (via listen) and ALPN_BLOBS (via GatedBlobs on listen).
    let peer_a = IrohTransport::bind(TransportConfig::loopback(vec![
        ALPN_CTRL.into(),
        ALPN_BLOBS.into(),
    ]))
    .await
    .expect("bind peer_a");
    let video_data = payload(512 * 1024, 0x2475_0003_71DE_0001);
    let video_src = dir.path().join("video.mp4");
    std::fs::write(&video_src, &video_data).unwrap();
    let video_hash = *blake3::hash(&video_data).as_bytes();
    let peer_a_blobs = Blobs::open(&peer_a, &dir.path().join("peer-a-store"))
        .await
        .unwrap();
    let allow_all: transport::PeerGate = Arc::new(|_| Box::pin(async { true }));
    peer_a_blobs.attach_to_listener(allow_all);
    let video_ticket = peer_a_blobs.push(video_hash, &video_src).await.unwrap();

    // Unrelated Peer C serves ALPN_CTRL.
    let peer_c = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_CTRL.into()]))
        .await
        .expect("bind peer_c");

    let peer_a_id = desktop.add_peer(peer_a.local_addr());
    let peer_c_id = desktop.add_peer(peer_c.local_addr());
    let desktop_id = peer_a.add_peer(desktop.local_addr());

    // Start Peer A's ctrl listener recording accepted connections so we can
    // observe UNPAIRED_CLOSE_CODE (410) on the late in-flight redial.
    let peer_a_close_codes = Arc::new(Mutex::new(Vec::<u64>::new()));
    let peer_a_listener_task = {
        let peer_a = peer_a.clone();
        let close_codes = Arc::clone(&peer_a_close_codes);
        tokio::spawn(async move {
            let mut inc = peer_a.listen().await;
            while let Some(conn) = next_incoming(&mut inc).await {
                let close_codes = Arc::clone(&close_codes);
                tokio::spawn(async move {
                    match conn.accept_bi().await {
                        Ok(mut bi) => {
                            while let Ok(Some(f)) = bi.recv_frame().await {
                                let _ = bi.send_frame(&f).await;
                            }
                            // 读到 EOF 后保留 conn 与 bi 存活（对齐 tc_core_002 / #2499）：
                            // 若在这里 drop，peer 会主动发 CONNECTION_CLOSE；Windows 上它先于
                            // desktop.evict_idle_now() 到达，服务器侧走 closed_ids 而非 to_evict，
                            // 第 972 行会返回 0（期望 1）。
                            let _held = (conn, bi);
                            std::future::pending::<()>().await;
                        }
                        Err(TransportError::PeerClosed { code, .. }) => {
                            close_codes.lock().unwrap().push(code);
                        }
                        Err(_) => {}
                    }
                });
            }
        })
    };

    // Start Peer C's ctrl echo listener.
    let peer_c_listener_task = {
        let peer_c = peer_c.clone();
        tokio::spawn(async move {
            let mut inc = peer_c.listen().await;
            while let Some(conn) = next_incoming(&mut inc).await {
                tokio::spawn(async move {
                    if let Ok(mut bi) = conn.accept_bi().await {
                        while let Ok(Some(f)) = bi.recv_frame().await {
                            let _ = bi.send_frame(&f).await;
                        }
                    }
                });
            }
        })
    };

    // Start Desktop's ctrl listener.
    let mut desktop_inc = desktop.listen().await;

    // 1) Pre-closed connection to peer_a (must NOT pollute close_peer count).
    {
        let mut pre = desktop.connect(peer_a_id, ALPN_CTRL).await.unwrap();
        pre.send_frame(&frame(b"pre")).await.unwrap();
        let _ = pre.recv_frame().await.unwrap();
    }
    clock.advance(Duration::from_millis(200));
    assert_eq!(desktop.evict_idle_now(), 1);
    assert!(desktop.outbound_live_ids(peer_a_id).is_empty());

    // 2) Live unrelated Peer C connection.
    let mut peer_c_bi = desktop.connect(peer_c_id, ALPN_CTRL).await.unwrap();
    peer_c_bi.send_frame(&frame(b"c-before")).await.unwrap();
    assert_eq!(
        &peer_c_bi.recv_frame().await.unwrap().unwrap()[4..],
        b"c-before"
    );

    // 3) Live inbound connection from Peer A to Desktop.
    let mut inbound_from_a = peer_a.connect(desktop_id, ALPN_CTRL).await.unwrap();
    inbound_from_a.send_frame(&frame(b"sub-a")).await.unwrap();
    let desktop_a_inc =
        tokio::time::timeout(Duration::from_secs(5), next_incoming(&mut desktop_inc))
            .await
            .expect("desktop accepts inbound from peer_a")
            .expect("incoming");
    let mut desktop_a_bi = desktop_a_inc.accept_bi().await.unwrap();
    let _ = desktop_a_bi.recv_frame().await.unwrap();

    // 4) Live desktop `dial_dedicated` connection via VideoRangeStream.
    let video_stream = VideoRangeStream::open(
        &desktop,
        &dir.path().join("video-scratch"),
        &video_ticket,
        video_data.len() as u64,
        Duration::from_secs(10),
    )
    .await
    .expect("open VideoRangeStream via dial_dedicated");
    let dedicated_ids = desktop.outbound_live_ids(peer_a_id);
    assert_eq!(
        dedicated_ids.len(),
        1,
        "desktop dial_dedicated must be tracked in live_outbound"
    );

    // 4b) Also establish a live pooled outbound ALPN_BLOBS connection to peer_a
    // so close_peer must drain reusable + dedicated + inbound simultaneously.
    let desktop_blobs = Blobs::open(&desktop, &dir.path().join("desktop-blobs"))
        .await
        .unwrap();
    desktop_blobs
        .fetch_from_addr(&peer_a.local_addr(), video_hash)
        .await
        .expect("pooled ALPN_BLOBS fetch before unpair");
    assert_eq!(
        desktop.outbound_live_ids(peer_a_id).len(),
        2,
        "must track both dial_dedicated and pooled ALPN_BLOBS in live_outbound"
    );

    // 5) In-flight redial to Peer A paused right before inserting into OutboundTable.
    let redial_paused = Arc::new(Notify::new());
    let redial_resume = Arc::new(Notify::new());
    let hook: BeforeInsertHook = {
        let redial_paused = Arc::clone(&redial_paused);
        let redial_resume = Arc::clone(&redial_resume);
        Arc::new(move |peer, alpn| {
            let matched = peer == peer_a_id && alpn == ALPN_CTRL;
            let redial_paused = Arc::clone(&redial_paused);
            let redial_resume = Arc::clone(&redial_resume);
            Box::pin(async move {
                if matched {
                    redial_paused.notify_one();
                    redial_resume.notified().await;
                }
            })
        })
    };
    desktop.set_before_insert_hook(Some(hook));

    let in_flight_dial = {
        let desktop = desktop.clone();
        tokio::spawn(async move { desktop.connect(peer_a_id, ALPN_CTRL).await })
    };
    tokio::time::timeout(Duration::from_secs(5), redial_paused.notified())
        .await
        .expect("in-flight dial reached before_insert hook");

    // Park a second concurrent caller on the same `(peer_a_id, ALPN_CTRL)`
    // connect_gate BEFORE close_peer runs: polling once synchronously reads
    // `dial_epoch = 0`, misses the reusable cache, and parks on `gate.lock()`.
    let queued_waiter = desktop.connect(peer_a_id, ALPN_CTRL);
    tokio::pin!(queued_waiter);
    {
        use std::future::Future;
        let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
        assert!(
            queued_waiter.as_mut().poll(&mut cx).is_pending(),
            "queued caller must park behind connect_gate while in-flight dial holds it"
        );
    }

    // 6) Execute close_peer(peer_a): bumps epoch 0 -> 1, closes live inbound +
    // pooled ALPN_BLOBS + desktop dial_dedicated.
    assert_eq!(desktop.peer_epoch(peer_a_id), 0);
    let closed = desktop.close_peer(peer_a_id);
    assert_eq!(desktop.peer_epoch(peer_a_id), 1);
    assert_eq!(
        closed, 3,
        "must close exact live connections (1 inbound + 1 dial_dedicated + 1 pooled blobs) without double counting pre-closed"
    );

    // Inbound peer_a observes UNPAIRED_CLOSE_CODE (410).
    let inbound_err = tokio::time::timeout(Duration::from_secs(5), inbound_from_a.recv_frame())
        .await
        .expect("inbound peer_a sees close promptly")
        .expect_err("must receive 410");
    assert!(
        matches!(
            inbound_err,
            TransportError::PeerClosed { peer, code }
                if peer == desktop_id && code == u64::from(UNPAIRED_CLOSE_CODE)
        ),
        "expected PeerClosed(410) on inbound, got {inbound_err:?}"
    );

    // Dedicated video stream connection was closed by close_peer (no longer in live_outbound).
    assert!(
        desktop.outbound_live_ids(peer_a_id).is_empty(),
        "dial_dedicated must be removed and closed by close_peer"
    );

    // 7) Resume the stale in-flight redial: epoch mismatch must reject BOTH the
    // in-flight dialer AND the queued gate waiter, NEVER inserting into OutboundTable!
    redial_resume.notify_one();
    let dial_res = tokio::time::timeout(Duration::from_secs(5), in_flight_dial)
        .await
        .expect("in-flight dial completes")
        .expect("join in-flight dial");
    assert!(
        dial_res.is_err(),
        "stale epoch dial must fail instead of returning a stream"
    );
    let waiter_res = tokio::time::timeout(Duration::from_secs(5), queued_waiter)
        .await
        .expect("queued gate waiter completes");
    assert!(
        waiter_res.is_err(),
        "queued gate waiter from before close_peer must fail instead of dialing on new epoch"
    );
    assert!(
        desktop.outbound_live_ids(peer_a_id).is_empty(),
        "stale epoch dial must never enter live_outbound"
    );
    assert!(
        desktop
            .outbound_reusable_snapshot(peer_a_id, ALPN_CTRL)
            .is_none(),
        "stale epoch dial must never enter reusable cache"
    );
    wait_for_condition("peer_a observes 410 on fenced late dial", || {
        peer_a_close_codes
            .lock()
            .unwrap()
            .contains(&u64::from(UNPAIRED_CLOSE_CODE))
    })
    .await;

    // 8) Unrelated Peer C continues working without interruption.
    peer_c_bi.send_frame(&frame(b"c-after")).await.unwrap();
    assert_eq!(
        &peer_c_bi.recv_frame().await.unwrap().unwrap()[4..],
        b"c-after"
    );

    // 9) Post-unpair fresh re-pair connection on new epoch (1) succeeds cleanly.
    desktop.set_before_insert_hook(None);
    let mut repaired_bi = desktop
        .connect(peer_a_id, ALPN_CTRL)
        .await
        .expect("fresh connection after unpair must succeed on new epoch");
    repaired_bi.send_frame(&frame(b"repaired")).await.unwrap();
    assert_eq!(
        &repaired_bi.recv_frame().await.unwrap().unwrap()[4..],
        b"repaired"
    );

    video_stream.close().await;
    desktop_blobs.close().await;
    drop(desktop_a_bi);
    drop(desktop_a_inc);
    drop(desktop_inc);
    peer_a_listener_task.abort();
    peer_c_listener_task.abort();
    peer_a_blobs.close().await;
    peer_a.close().await;
    peer_c.close().await;
    desktop.close().await;
}

/// TC-CORE-004 (INV-2475-1 & INV-2475-4):
/// Stream 1 and Stream 2 share an outbound connection at `t=0`.
/// - Stream 1 releases at `t=50ms` (non-tail): `last_idle_at` MUST remain `t0`
///   (not overwritten to `t0 + 50ms`), and connection survives idle sweep while
///   Stream 2 holds its lease.
/// - Stream 2 (tail) releases at `t=250ms`: `last_idle_at` becomes `t0 + 250ms`.
/// - Sampling `connection_status`, `conn_info`, and `path_of` every 25ms NEVER
///   extends `last_idle_at`.
/// - At `t=399ms` (`250 + 149`) the connection stays alive; at `t=400ms`
///   (`250 + 150`) it is evicted precisely on schedule.
#[tokio::test(flavor = "multi_thread")]
async fn tc_core_004_non_tail_release_and_readonly_status_sampling_do_not_extend_idle() {
    let clock = TestClock::new();
    let t0 = clock.now();
    let idle_timeout = Duration::from_millis(150);

    let server = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_CTRL.into()]))
        .await
        .expect("bind server");
    let server_listener = server.clone();
    let server_task = tokio::spawn(async move {
        let mut inc = server_listener.listen().await;
        let conn = next_incoming(&mut inc).await.expect("inbound");
        let _bi1 = conn.accept_bi().await.expect("bi1");
        let _bi2 = conn.accept_bi().await.expect("bi2");
        std::future::pending::<()>().await;
    });

    let desktop = bind_test_transport(vec![ALPN_CTRL.into()], idle_timeout, &clock).await;
    let server_id = desktop.add_peer(server.local_addr());

    let mut stream_1 = desktop.connect(server_id, ALPN_CTRL).await.unwrap();
    stream_1.send_frame(&frame(b"s1")).await.unwrap();
    let mut stream_2 = desktop.connect(server_id, ALPN_CTRL).await.unwrap();
    stream_2.send_frame(&frame(b"s2")).await.unwrap();

    let (sid, leases, idle_at_0) = desktop
        .outbound_reusable_snapshot(server_id, ALPN_CTRL)
        .expect("shared connection");
    assert_eq!(leases, 2);
    assert_eq!(idle_at_0, t0);

    // Non-tail release at t = t0 + 50ms: MUST NOT rewrite last_idle_at!
    clock.advance(Duration::from_millis(50));
    drop(stream_1);
    let (sid_after_1, leases_after_1, idle_at_after_1) = desktop
        .outbound_reusable_snapshot(server_id, ALPN_CTRL)
        .expect("connection still held by stream 2");
    assert_eq!(sid_after_1, sid);
    assert_eq!(leases_after_1, 1);
    assert_eq!(
        idle_at_after_1, t0,
        "non-tail release at t=50ms must NOT overwrite last_idle_at"
    );

    // Even past t0 + 240ms while stream 2 is still active, idle sweep skips it.
    clock.advance(Duration::from_millis(190)); // now t0 + 240ms
    assert_eq!(desktop.evict_idle_now(), 0);
    assert_eq!(
        desktop
            .outbound_reusable_snapshot(server_id, ALPN_CTRL)
            .expect("still leased")
            .2,
        t0
    );

    // Tail lease releases at t = t0 + 250ms: idle clock starts now.
    let t_tail = clock.advance(Duration::from_millis(10)); // t0 + 250ms
    assert_eq!(t_tail.duration_since(t0), Duration::from_millis(250));
    drop(stream_2);
    let (sid_after_2, leases_after_2, idle_at_after_2) = desktop
        .outbound_reusable_snapshot(server_id, ALPN_CTRL)
        .expect("idle connection remains cached");
    assert_eq!(sid_after_2, sid);
    assert_eq!(leases_after_2, 0);
    assert_eq!(
        idle_at_after_2, t_tail,
        "tail lease release must record last_idle_at = t_tail (250ms)"
    );

    // Poll connection_status / conn_info / path_of every 25ms (275..=375ms):
    // MUST NOT extend last_idle_at.
    for _ in 0..5 {
        clock.advance(Duration::from_millis(25));
        assert_eq!(
            desktop.connection_status(server_id),
            ConnectionStatus::Direct
        );
        assert_eq!(desktop.conn_info(server_id).path, Some(PathKind::Lan));
        assert_eq!(
            desktop.path_of(server_id, ALPN_CTRL).and_then(|c| c.path),
            Some(PathKind::Lan)
        );
        let snap = desktop
            .outbound_reusable_snapshot(server_id, ALPN_CTRL)
            .expect("still alive before 400ms");
        assert_eq!(
            snap.2, t_tail,
            "read-only status queries must never refresh last_idle_at"
        );
        assert_eq!(desktop.evict_idle_now(), 0);
    }

    // t = t0 + 399ms (149ms idle): still alive.
    let t_399 = clock.advance(Duration::from_millis(24));
    assert_eq!(t_399.duration_since(t0), Duration::from_millis(399));
    assert_eq!(desktop.evict_idle_now(), 0);
    assert!(desktop
        .outbound_reusable_snapshot(server_id, ALPN_CTRL)
        .is_some());

    // t = t0 + 400ms (150ms idle): evicted precisely on boundary.
    let t_400 = clock.advance(Duration::from_millis(1));
    assert_eq!(t_400.duration_since(t0), Duration::from_millis(400));
    assert_eq!(desktop.evict_idle_now(), 1);
    assert!(desktop
        .outbound_reusable_snapshot(server_id, ALPN_CTRL)
        .is_none());
    assert!(desktop.outbound_live_ids(server_id).is_empty());
    assert_eq!(
        desktop.connection_status(server_id),
        ConnectionStatus::Offline
    );
    assert_eq!(desktop.conn_info(server_id), ConnInfo::NONE);

    server_task.abort();
    desktop.close().await;
    server.close().await;
}
