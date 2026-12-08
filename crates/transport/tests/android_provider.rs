use std::fs;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use iroh_blobs::store::fs::FsStore;
use iroh_blobs::ticket::BlobTicket;
use tempfile::tempdir;
use transport::{
    AndroidBlobsProvider, Blobs, ConnectionStatus, IrohTransport, TransportConfig, ALPN_BLOBS,
};

fn blake3_of(bytes: &[u8]) -> [u8; 32] {
    *blake3::hash(bytes).as_bytes()
}

#[test]
fn provider_registration_serves_native_ticket_then_revoke_stops_it() {
    let dir = tempdir().unwrap();
    let source = dir.path().join("source.jpg");
    let contents = b"android-native-provider";
    fs::write(&source, contents).unwrap();
    let hash = blake3_of(contents);
    let provider = AndroidBlobsProvider::new_loopback(dir.path()).unwrap();

    let ticket = provider.register_path(hash, &source).unwrap();
    let (_, ticket_hash, _) = ticket.parse::<BlobTicket>().unwrap().into_parts();
    assert_eq!(ticket_hash.as_bytes(), &hash);

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let receiver = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
        provider.set_allowed_peer(Some(receiver.node_id()));
        let receiver_store = dir.path().join("receiver-store");
        let blobs = Blobs::open(&receiver, &receiver_store).await.unwrap();
        let destination = dir.path().join("received.jpg");
        assert_eq!(blobs.pull(&ticket, &destination).await.unwrap(), hash);
        assert_eq!(fs::read(&destination).unwrap(), contents);

        blobs.close().await;
        receiver.close().await;
    });

    provider.stop_active_fetch();
    provider.revoke();
    assert!(!provider.is_active());
}

/// NET-14 RED→GREEN: the phone (acting as the iroh-blobs sender/provider
/// here — the daemon pulls from it) must have a LOCAL fact for "did the
/// peer actually finish pulling my bytes", sourced from iroh-blobs' own
/// provider events, not from asking the remote peer anything. Before a
/// pull: no lease = `NoLease`. After a full pull completes: `Completed`
/// with the exact hash — this must flip on its own, the test never calls
/// any completion API on the provider side.
#[test]
fn transfer_status_reports_no_lease_then_completed_after_a_real_pull() {
    let dir = tempdir().unwrap();
    let source = dir.path().join("source.jpg");
    let contents = b"net-14-local-ground-truth-completion";
    fs::write(&source, contents).unwrap();
    let hash = blake3_of(contents);
    let provider = AndroidBlobsProvider::new_loopback(dir.path()).unwrap();

    assert_eq!(
        provider.transfer_status(),
        transport::ActiveTransferStatus::NoLease,
        "before any registration there is no lease to report on"
    );

    let ticket = provider.register_path(hash, &source).unwrap();

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let receiver = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
        provider.set_allowed_peer(Some(receiver.node_id()));
        let receiver_store = dir.path().join("receiver-store");
        let blobs = Blobs::open(&receiver, &receiver_store).await.unwrap();
        let destination = dir.path().join("received.jpg");
        assert_eq!(blobs.pull(&ticket, &destination).await.unwrap(), hash);
        blobs.close().await;
        receiver.close().await;
    });

    assert_eq!(
        provider.transfer_status(),
        transport::ActiveTransferStatus::Completed { hash },
        "a real completed pull must flip local status without anyone asking the remote peer"
    );
}

/// NET-14 RED→GREEN: while nobody has connected yet, status must say so
/// honestly (`InProgress { connected: false, .. }`), never `Completed` and
/// never silently indistinguishable from a lease that's actually being
/// pulled right now.
#[test]
fn transfer_status_before_any_connection_is_in_progress_not_connected() {
    let dir = tempdir().unwrap();
    let source = dir.path().join("source.jpg");
    let contents = b"net-14-nobody-has-connected-yet";
    fs::write(&source, contents).unwrap();
    let hash = blake3_of(contents);
    let provider = AndroidBlobsProvider::new_loopback(dir.path()).unwrap();
    provider.register_path(hash, &source).unwrap();

    match provider.transfer_status() {
        transport::ActiveTransferStatus::InProgress {
            connected,
            idle_for,
            bytes_sent,
            byte_idle_for,
        } => {
            assert!(!connected, "nobody has dialed in yet");
            assert!(
                idle_for.is_none(),
                "no iroh-blobs event has fired yet, so there is no idle duration to report"
            );
            assert!(bytes_sent.is_none() && byte_idle_for.is_none());
        }
        other => panic!("expected InProgress{{connected:false}}, got {other:?}"),
    }
}

/// #417 (#410 参数)：3 分钟无新字节判路径失败，前提是 `RequestUpdate::Progress` 在当前
/// EventMask 下真的会到达。用一个多 MB 的 blob 做一次真实拉取，断言记录下了文件字节进度，
/// 而且进度是按 `end_offset` 前进的（不是连接事件）。反证：把 Progress 分支改回 `touch()`
/// （不记字节）→ `byte_progress()` 为 None，这条变红。
#[test]
fn byte_progress_is_recorded_from_real_transfer_progress_events() {
    let dir = tempdir().unwrap();
    let source = dir.path().join("big.bin");
    let contents: Vec<u8> = (0..(8 * 1024 * 1024u32)).map(|i| (i % 251) as u8).collect();
    fs::write(&source, &contents).unwrap();
    let hash = blake3_of(&contents);
    let provider = AndroidBlobsProvider::new_loopback(dir.path()).unwrap();
    let ticket = provider.register_path(hash, &source).unwrap();
    assert!(
        provider.byte_progress().is_none(),
        "no bytes before anyone pulls"
    );

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let receiver = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
        provider.set_allowed_peer(Some(receiver.node_id()));
        let blobs = Blobs::open(&receiver, &dir.path().join("receiver-store"))
            .await
            .unwrap();
        assert_eq!(
            blobs
                .pull(&ticket, &dir.path().join("received.bin"))
                .await
                .unwrap(),
            hash
        );
        blobs.close().await;
        receiver.close().await;
    });

    // The event sink is a separate task; give it a moment to drain.
    let mut progress = None;
    for _ in 0..50 {
        progress = provider.byte_progress();
        if progress.is_some_and(|(sent, _)| sent > 0) {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let (sent, _) = progress.expect("Progress events must reach the activity sink");
    assert!(
        sent > 0 && sent <= contents.len() as u64,
        "bytes_sent={sent}"
    );
}

/// #417：同一个 handler 上连续两张（成功之后只 release_retention、不 revoke——生产路径就是这样）。
/// 第二张的状态必须是它自己的：不能继承上一张的 `Completed{A}`，也不能继承上一张的 `bytes_sent`。
/// 反证：去掉 activate() 里的 activity.reset() → 注册 B 之后 status 仍是 Completed{A}，红。
#[test]
fn serial_items_on_one_handler_do_not_inherit_the_previous_lease_activity() {
    let dir = tempdir().unwrap();
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    let provider = AndroidBlobsProvider::new_loopback(dir.path()).unwrap();
    let a: Vec<u8> = (0..(4 * 1024 * 1024u32)).map(|i| (i % 241) as u8).collect();
    let b: Vec<u8> = (0..(1024 * 1024u32)).map(|i| (i % 239) as u8).collect();
    let (pa, pb) = (dir.path().join("a.bin"), dir.path().join("b.bin"));
    fs::write(&pa, &a).unwrap();
    fs::write(&pb, &b).unwrap();
    let (ha, hb) = (blake3_of(&a), blake3_of(&b));

    let pull = |ticket: String, name: &str| {
        let receiver_dir = dir.path().join(format!("recv-{name}"));
        runtime.block_on(async {
            let receiver = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
                .await
                .unwrap();
            provider.set_allowed_peer(Some(receiver.node_id()));
            let blobs = Blobs::open(&receiver, &receiver_dir).await.unwrap();
            blobs
                .pull(&ticket, &receiver_dir.join("out.bin"))
                .await
                .unwrap();
            blobs.close().await;
            receiver.close().await;
        });
    };

    let ta = provider.register_path(ha, &pa).unwrap();
    pull(ta, "a");
    let mut completed_a = false;
    for _ in 0..50 {
        if provider.transfer_status() == (transport::ActiveTransferStatus::Completed { hash: ha }) {
            completed_a = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    assert!(completed_a, "A completes first");
    provider.release_retention();

    let tb = provider.register_path(hb, &pb).unwrap();
    match provider.transfer_status() {
        transport::ActiveTransferStatus::InProgress { bytes_sent, .. } => {
            assert!(
                bytes_sent.is_none(),
                "B starts with no bytes, not A's {bytes_sent:?}"
            )
        }
        other => panic!("B must start InProgress, got {other:?}"),
    }
    assert!(provider.byte_progress().is_none());

    pull(tb, "b");
    let mut progress = None;
    for _ in 0..50 {
        progress = provider.byte_progress();
        if progress.is_some_and(|(sent, _)| sent > 0) {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let (sent, _) = progress.expect("B reports its own byte progress");
    assert!(
        sent <= b.len() as u64,
        "bytes_sent={sent} must describe B, not A"
    );
}

#[test]
fn provider_keeps_one_endpoint_for_serial_flow_items() {
    let dir = tempdir().unwrap();
    let provider = AndroidBlobsProvider::new_loopback(dir.path()).unwrap();
    let first = b"first Android Flow item";
    let second = b"second Android Flow item";
    let first_path = dir.path().join("first.jpg");
    let second_path = dir.path().join("second.jpg");
    fs::write(&first_path, first).unwrap();
    fs::write(&second_path, second).unwrap();
    let first_hash = blake3_of(first);
    let second_hash = blake3_of(second);
    let first_ticket = provider.register_path(first_hash, &first_path).unwrap();
    let (first_addr, ticket_hash, _) = first_ticket.parse::<BlobTicket>().unwrap().into_parts();
    assert_eq!(ticket_hash.as_bytes(), &first_hash);

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    let receiver = runtime
        .block_on(IrohTransport::bind(TransportConfig::loopback(vec![
            ALPN_BLOBS.into(),
        ])))
        .unwrap();
    provider.set_allowed_peer(Some(receiver.node_id()));
    let blobs = runtime
        .block_on(Blobs::open(&receiver, &dir.path().join("receiver-store")))
        .unwrap();
    let provider_id = receiver.add_peer(transport::PeerAddr::from_endpoint_addr(first_addr));
    let observed = Arc::new(Mutex::new(None));
    let observed_by_callback = Arc::clone(&observed);
    runtime
        .block_on(
            blobs.fetch_from_observing_path(provider_id, first_hash, move |status| {
                *observed_by_callback.lock().unwrap() = Some(status);
            }),
        )
        .unwrap();
    assert_eq!(
        *observed.lock().unwrap(),
        Some(ConnectionStatus::Direct),
        "the callback must report the selected blobs-plane path, not ctrl state"
    );

    // This registration happens after the first fetch completed, mirroring
    // Flow's strict one-item progression. It must retain the provider NodeId
    // so the receiver's `(NodeId, ALPN)` cache can open its next stream there.
    let second_ticket = provider.register_path(second_hash, &second_path).unwrap();
    let (second_addr, ticket_hash, _) = second_ticket.parse::<BlobTicket>().unwrap().into_parts();
    assert_eq!(ticket_hash.as_bytes(), &second_hash);
    assert_eq!(provider_id, transport::NodeId(*second_addr.id.as_bytes()));
    runtime
        .block_on(blobs.fetch_from(provider_id, second_hash))
        .unwrap();

    let destination = dir.path().join("second-received.jpg");
    runtime
        .block_on(blobs.export_to(second_hash, &destination))
        .unwrap();
    assert_eq!(fs::read(destination).unwrap(), second);
    runtime.block_on(blobs.close());
    runtime.block_on(receiver.close());
}

/// BLOB-03 RED: a registered source with an active lease must survive at least
/// one GC interval while its `TempTag` holds it — the import must not create a
/// named tag (which would also survive, masking the bug), so the only thing
/// keeping the blob present is the provider's lease retention.
#[test]
fn active_lease_blob_survives_a_gc_cycle() {
    let dir = tempdir().unwrap();
    let source = dir.path().join("source.jpg");
    let contents = b"android-provider-retained-while-leased";
    fs::write(&source, contents).unwrap();
    let hash = blake3_of(contents);

    let provider =
        AndroidBlobsProvider::new_loopback_with_gc(dir.path(), Duration::from_millis(20)).unwrap();
    provider.register_path(hash, &source).unwrap();
    assert!(provider.has_blob(hash), "blob must be imported before GC");

    // Sleep several GC periods: the active lease's TempTag is still held, so
    // the blob must not be reaped even though no named tag pins it.
    std::thread::sleep(Duration::from_millis(120));
    assert!(
        provider.has_blob(hash),
        "an active lease's blob must survive multiple GC cycles"
    );

    // Revoke drops the TempTag; the next pass must reclaim it.
    provider.revoke();
    wait_until_gone(&provider, hash);
}

/// BLOB-03: release_retention (the success boundary) drops only the lease tag
/// — not the handler — so the blob is reclaimable while the endpoint and ALPN
/// handler remain alive for the next serial item's connection reuse.
#[test]
fn released_blob_is_reclaimed_but_endpoint_survives_for_reuse() {
    let dir = tempdir().unwrap();
    let first = dir.path().join("first.jpg");
    let second = dir.path().join("second.jpg");
    let first_bytes = b"first serial Flow item";
    let second_bytes = b"second serial Flow item";
    fs::write(&first, first_bytes).unwrap();
    fs::write(&second, second_bytes).unwrap();
    let first_hash = blake3_of(first_bytes);
    let second_hash = blake3_of(second_bytes);

    let provider =
        AndroidBlobsProvider::new_loopback_with_gc(dir.path(), Duration::from_millis(20)).unwrap();

    let first_ticket = provider.register_path(first_hash, &first).unwrap();
    let (first_addr, ticket_hash, _) = first_ticket.parse::<BlobTicket>().unwrap().into_parts();
    assert_eq!(ticket_hash.as_bytes(), &first_hash);

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    let provider_id = runtime.block_on(async {
        let receiver = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
        provider.set_allowed_peer(Some(receiver.node_id()));
        let blobs = Blobs::open(&receiver, &dir.path().join("receiver-store"))
            .await
            .unwrap();
        let provider_id = receiver.add_peer(transport::PeerAddr::from_endpoint_addr(first_addr));
        blobs.fetch_from(provider_id, first_hash).await.unwrap();
        (provider_id, receiver, blobs)
    });
    let (provider_id, receiver, blobs) = provider_id;

    // Validated successful transfer -> release retention WITHOUT revoking.
    provider.release_retention();
    assert!(provider.is_active(), "release must not drop the endpoint");
    // GC must reclaim the released blob even though the endpoint stays alive.
    wait_until_gone(&provider, first_hash);

    // The next serial item reuses the same endpoint and serves correctly.
    let second_ticket = provider.register_path(second_hash, &second).unwrap();
    let (second_addr, ticket_hash, _) = second_ticket.parse::<BlobTicket>().unwrap().into_parts();
    assert_eq!(ticket_hash.as_bytes(), &second_hash);
    assert_eq!(provider_id, transport::NodeId(*second_addr.id.as_bytes()));
    runtime
        .block_on(blobs.fetch_from(provider_id, second_hash))
        .unwrap();

    provider.revoke();
    runtime.block_on(blobs.close());
    runtime.block_on(receiver.close());
}

/// BLOB-03 migration: old builds awaited AddProgress directly, leaving a
/// persistent named tag in the provider-only store. Opening a repaired
/// provider must release that legacy tag so its data is eligible for GC; an
/// upgrade must not merely prevent future growth while preserving old copies.
#[test]
fn opening_provider_releases_legacy_named_tag_for_gc() {
    let dir = tempdir().unwrap();
    let source = dir.path().join("legacy-source.jpg");
    let bytes = b"legacy Android provider blob";
    fs::write(&source, bytes).unwrap();
    let hash = blake3_of(bytes);
    let provider_root = dir.path().join("iroh-blobs-provider");

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let store = FsStore::load(&provider_root).await.unwrap();
        // Intentionally reproduce the pre-BLOB-03 default: IntoFuture calls
        // AddProgress::with_tag(), which creates a persistent named tag.
        store.blobs().add_path(&source).await.unwrap();
        assert!(store.blobs().has(hash).await.unwrap());
        // An app update starts a new process. Explicitly shut down this
        // old-version store before the upgraded provider reopens its database,
        // rather than hanging the test on an intentional exclusive store lock.
        store.shutdown().await.unwrap();
    });
    drop(runtime);

    let provider =
        AndroidBlobsProvider::new_loopback_with_gc(dir.path(), Duration::from_millis(20)).unwrap();
    wait_until_gone(&provider, hash);
}

fn wait_until_gone(provider: &AndroidBlobsProvider, hash: [u8; 32]) {
    let deadline = std::time::Instant::now() + Duration::from_secs(3);
    while provider.has_blob(hash) {
        assert!(
            std::time::Instant::now() < deadline,
            "revoked blob was not reclaimed by periodic GC"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// #547: bind a loopback identity and open a receiver store for it.
async fn receiver_at(dir: &std::path::Path, name: &str) -> (IrohTransport, Blobs) {
    let tp = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
        .await
        .unwrap();
    let blobs = Blobs::open(&tp, &dir.join(name)).await.unwrap();
    (tp, blobs)
}

/// #547 RED→GREEN: a valid ticket held by anyone but the paired desktop
/// yields no bytes; the paired desktop pulls the same ticket normally.
#[test]
fn only_the_paired_desktop_can_pull_a_valid_ticket() {
    let dir = tempdir().unwrap();
    let source = dir.path().join("source.jpg");
    let contents = b"#547 the photo a leaked ticket points at";
    fs::write(&source, contents).unwrap();
    let hash = blake3_of(contents);
    let provider = AndroidBlobsProvider::new_loopback(dir.path()).unwrap();
    let ticket = provider.register_path(hash, &source).unwrap();

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let (desktop_tp, desktop) = receiver_at(dir.path(), "desktop-store").await;
        let (_stranger_tp, stranger) = receiver_at(dir.path(), "stranger-store").await;
        provider.set_allowed_peer(Some(desktop_tp.node_id()));

        let leaked = dir.path().join("leaked.jpg");
        assert!(
            stranger.pull(&ticket, &leaked).await.is_err(),
            "a ticket is not a capability: an unpaired identity must be refused"
        );
        assert_eq!(
            stranger.local_bytes(hash).await.unwrap(),
            0,
            "no byte left the phone"
        );
        assert!(!leaked.exists());

        let received = dir.path().join("received.jpg");
        assert_eq!(desktop.pull(&ticket, &received).await.unwrap(), hash);
        assert_eq!(fs::read(&received).unwrap(), contents);
    });
}

/// #547: fail closed — a provider nobody told about a paired desktop
/// serves no one, not even the desktop that holds the ticket.
#[test]
fn provider_without_a_paired_desktop_refuses_everyone() {
    let dir = tempdir().unwrap();
    let source = dir.path().join("source.jpg");
    let contents = b"#547 no pairing yet";
    fs::write(&source, contents).unwrap();
    let hash = blake3_of(contents);
    let provider = AndroidBlobsProvider::new_loopback(dir.path()).unwrap();
    let ticket = provider.register_path(hash, &source).unwrap();

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let (_tp, anyone) = receiver_at(dir.path(), "anyone-store").await;
        assert!(anyone
            .pull(&ticket, &dir.path().join("out.jpg"))
            .await
            .is_err());
        assert_eq!(anyone.local_bytes(hash).await.unwrap(), 0);
    });
}

/// #547: unpair (allowed peer cleared) cuts the former desktop off — on its
/// already-open connection and on any new one.
#[test]
fn clearing_the_paired_desktop_cuts_it_off() {
    let dir = tempdir().unwrap();
    let first = b"#547 first item".to_vec();
    let second = b"#547 second item".to_vec();
    let first_src = dir.path().join("first.jpg");
    let second_src = dir.path().join("second.jpg");
    fs::write(&first_src, &first).unwrap();
    fs::write(&second_src, &second).unwrap();
    let provider = AndroidBlobsProvider::new_loopback(dir.path()).unwrap();
    let first_ticket = provider
        .register_path(blake3_of(&first), &first_src)
        .unwrap();

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    let (desktop_tp, desktop) = runtime.block_on(receiver_at(dir.path(), "desktop-store"));
    provider.set_allowed_peer(Some(desktop_tp.node_id()));
    let (provider_addr, _) = Blobs::parse_blob_ticket(&first_ticket).unwrap();
    runtime
        .block_on(desktop.fetch_from_addr(&provider_addr, blake3_of(&first)))
        .unwrap();

    let _second_ticket = provider
        .register_path(blake3_of(&second), &second_src)
        .unwrap();
    provider.set_allowed_peer(None);
    runtime.block_on(async {
        assert!(
            desktop
                .fetch_from_addr(&provider_addr, blake3_of(&second))
                .await
                .is_err(),
            "an unpaired desktop must not keep pulling"
        );
        assert!(desktop
            .fetch_from_addr(&provider_addr, blake3_of(&second))
            .await
            .is_err());
        assert_eq!(desktop.local_bytes(blake3_of(&second)).await.unwrap(), 0);
    });
}

/// #1126：电脑删掉这台设备时用 410 关掉它正在拉图的连接——provider 的关闭钩子收到
/// (电脑 NodeId, 410)。本地关闭（revoke）不算；钩子里直接回调 provider 的阻塞接口不死锁。
#[test]
fn the_paired_desktop_closing_with_410_reaches_the_close_hook() {
    let dir = tempdir().unwrap();
    let source = dir.path().join("source.jpg");
    let contents = b"close-hook-1126";
    fs::write(&source, contents).unwrap();
    let hash = blake3_of(contents);
    let provider = Arc::new(AndroidBlobsProvider::new_loopback(dir.path()).unwrap());
    let (tx, rx) = std::sync::mpsc::channel::<(transport::NodeId, u64)>();
    {
        let tx = Mutex::new(tx);
        let me = Arc::clone(&provider);
        provider.set_peer_close_hook(Some(Arc::new(move |peer, code| {
            // The app's reaction: forget the pairing → stop serving and drop the endpoint
            // (`prewarm` / `park` are the provider's blocking `block_on` API).
            me.revoke();
            let _ = me.prewarm();
            let _ = tx.lock().unwrap().send((peer, code));
        })));
    }
    let ticket = provider.register_path(hash, &source).unwrap();
    let (provider_addr, _, _) = ticket.parse::<BlobTicket>().unwrap().into_parts();
    let provider_node = transport::NodeId(*provider_addr.id.as_bytes());

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    let desktop = runtime.block_on(async {
        let (desktop, blobs) = receiver_at(dir.path(), "desk").await;
        provider.set_allowed_peer(Some(desktop.node_id()));
        // The daemon's way (flow delivery): learn the provider from the ticket, then fetch over
        // the cached connection.
        let (addr, ticket_hash) = Blobs::parse_blob_ticket(&ticket).unwrap();
        assert_eq!(addr.node_id(), provider_node);
        blobs.fetch_from_addr(&addr, ticket_hash).await.unwrap();
        (desktop, blobs)
    });
    assert!(
        rx.recv_timeout(Duration::from_millis(500)).is_err(),
        "an open connection is no close"
    );
    // The desktop removes this phone: every connection to its provider closes with 410.
    let closed = desktop.0.close_peer(provider_node);
    assert!(
        closed >= 1,
        "the pull's connection is cached on the desktop"
    );
    let (peer, code) = rx
        .recv_timeout(Duration::from_secs(10))
        .expect("the close hook fires");
    assert_eq!(peer, desktop.0.node_id());
    assert_eq!(code, 410);
    assert!(!provider.is_active(), "the hook's revoke ran (no deadlock)");
    provider.set_peer_close_hook(None);
    runtime.block_on(async {
        desktop.1.close().await;
        desktop.0.close().await;
    });
}

/// #1126 反面：provider 自己关掉的连接（revoke / 换端点）不是电脑的结论，钩子不响。
#[test]
fn a_locally_closed_connection_does_not_fire_the_close_hook() {
    let dir = tempdir().unwrap();
    let source = dir.path().join("source.jpg");
    let contents = b"local-close-1126";
    fs::write(&source, contents).unwrap();
    let hash = blake3_of(contents);
    let provider = AndroidBlobsProvider::new_loopback(dir.path()).unwrap();
    let (tx, rx) = std::sync::mpsc::channel::<u64>();
    let tx = Mutex::new(tx);
    provider.set_peer_close_hook(Some(Arc::new(move |_, code| {
        let _ = tx.lock().unwrap().send(code);
    })));
    let ticket = provider.register_path(hash, &source).unwrap();
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    let desktop = runtime.block_on(async {
        let (desktop, blobs) = receiver_at(dir.path(), "desk").await;
        provider.set_allowed_peer(Some(desktop.node_id()));
        let destination = dir.path().join("received.jpg");
        assert_eq!(blobs.pull(&ticket, &destination).await.unwrap(), hash);
        (desktop, blobs)
    });
    provider.stop_active_fetch();
    provider.revoke();
    let got = rx.recv_timeout(Duration::from_secs(2));
    assert!(got.is_err(), "a local close must not fire: {got:?}");
    runtime.block_on(async {
        desktop.1.close().await;
        desktop.0.close().await;
    });
}

// ------------------------------------------------------------------ #1180 short probe

/// #1180: start a plain-HTTP iroh relay on loopback. `Endpoint::online()`
/// never resolves for a relay-less loopback config, so this is the minimal
/// real relay that makes the probe path observable. Plain HTTP keeps the test
/// self-contained (no TLS trust configuration).
fn start_plain_relay(runtime: &tokio::runtime::Runtime) -> (String, iroh_relay::server::Server) {
    runtime.block_on(async {
        let listener = std::net::TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 0))
            .expect("bind relay listener");
        let addr = listener.local_addr().expect("relay listener addr");
        let mut relay = iroh_relay::server::RelayConfig::from_http_listener(listener)
            .expect("relay config from listener");
        relay.relay_urls = Some(
            iroh_relay::server::RelayUrls::new([format!("http://{addr}")
                .parse()
                .expect("valid relay url")])
            .expect("relay urls"),
        );
        let mut config = iroh_relay::server::ServerConfig::default();
        config.relay = Some(relay);
        let server = iroh_relay::server::Server::spawn(config)
            .await
            .expect("spawn relay server");
        (format!("http://{addr}"), server)
    })
}

fn relay_config(relay_url: &str) -> TransportConfig {
    TransportConfig {
        relay_urls: vec![relay_url.to_owned()],
        n0_services: false,
        secret_key: None,
        alpns: vec![ALPN_BLOBS.into()],
        bind_addr: None,
    }
}

/// #1180 RED→GREEN: the already-bound endpoint stays offline past the short
/// probe, so it is replaced early; the replacement comes online and the SAME
/// serve succeeds well inside the 15 s budget (instead of failing after the
/// full deadline). The returned ticket is then pulled for real.
#[test]
fn a_stuck_endpoint_is_replaced_after_the_probe_and_the_replacement_serves() {
    let dir = tempdir().unwrap();
    let contents = b"#1180 replacement endpoint serves";
    let source = dir.path().join("source.jpg");
    fs::write(&source, contents).unwrap();
    let hash = blake3_of(contents);

    let provider = AndroidBlobsProvider::with_endpoint_factory_and_probe(
        dir.path(),
        |generation| match generation {
            0 => {
                // Same shape as the #467 captures: the only relay is a closed
                // local port, so `online()` never resolves.
                TransportConfig {
                    relay_urls: vec!["http://127.0.0.1:1".into()],
                    n0_services: false,
                    secret_key: None,
                    alpns: vec![ALPN_BLOBS.into()],
                    bind_addr: None,
                }
            }
            _ => TransportConfig::loopback(vec![ALPN_BLOBS.into()]),
        },
        Duration::from_secs(15),
        Duration::from_secs(1),
    )
    .unwrap();
    let import = provider
        .import_media(None, fs::File::open(&source).unwrap())
        .unwrap();
    assert_eq!(import.hash, hash);
    let stuck = provider.endpoint_node_id().expect("bind stuck endpoint");

    let started = std::time::Instant::now();
    let ticket = provider
        .serve(hash)
        .expect("the replacement endpoint must serve inside the deadline");
    let elapsed = started.elapsed();
    assert_eq!(provider.endpoint_generation(), 1);
    assert_ne!(
        provider.endpoint_node_id().expect("bind fresh endpoint"),
        stuck,
        "the ticket must come from a replacement endpoint"
    );
    assert!(
        elapsed >= Duration::from_secs(1),
        "the stuck endpoint must get the short probe first: {elapsed:?}"
    );
    assert!(
        elapsed < Duration::from_secs(15),
        "the serve must succeed inside the single deadline, not after it: {elapsed:?}"
    );

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let (receiver, blobs) = receiver_at(dir.path(), "receiver-store").await;
        provider.set_allowed_peer(Some(receiver.node_id()));
        let destination = dir.path().join("received.jpg");
        assert_eq!(blobs.pull(&ticket, &destination).await.unwrap(), hash);
        assert_eq!(fs::read(&destination).unwrap(), contents);
        blobs.close().await;
        receiver.close().await;
    });
}

/// #1180: an endpoint that comes online within the probe window must be kept
/// — no replacement, no interrupted transfer. A real local relay makes
/// `online()` resolve on the production (non-loopback) path. The window is
/// wider than the 3 s production probe because a *cold* local relay
/// connection takes about 3 s here; the production case this protects is a
/// warm reconnection after a brief flap, which is faster.
#[test]
fn an_endpoint_that_is_online_within_the_probe_window_is_not_replaced() {
    let dir = tempdir().unwrap();
    let contents = b"#1180 endpoint online inside probe";
    let source = dir.path().join("source.jpg");
    fs::write(&source, contents).unwrap();
    let hash = blake3_of(contents);

    let relay_runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    let (relay_url, _relay) = start_plain_relay(&relay_runtime);
    let provider = AndroidBlobsProvider::with_endpoint_factory_and_probe(
        dir.path(),
        move |_| relay_config(&relay_url),
        Duration::from_secs(15),
        Duration::from_secs(10),
    )
    .unwrap();
    let import = provider
        .import_media(None, fs::File::open(&source).unwrap())
        .unwrap();
    assert_eq!(import.hash, hash);

    let started = std::time::Instant::now();
    let ticket = provider
        .serve(hash)
        .expect("an endpoint that is online inside the probe must serve");
    let elapsed = started.elapsed();
    assert!(!ticket.is_empty());
    assert_eq!(
        provider.endpoint_generation(),
        0,
        "an endpoint that came online inside the probe must not be replaced"
    );
    assert!(
        elapsed < Duration::from_secs(10),
        "the serve must return inside the probe window: {elapsed:?}"
    );
}

/// #1180: when the old endpoint AND its replacement stay offline, the serve
/// fails after exactly one `online_timeout` (probe + remaining budget), never
/// probe + a second full deadline. The error keeps the `did not become online
/// before {stage}` wording the Android caller classifies as `provider_offline`.
#[test]
fn old_and_replacement_endpoints_that_stay_offline_fail_within_one_deadline() {
    let dir = tempdir().unwrap();
    let contents = b"#1180 both endpoints offline";
    let source = dir.path().join("source.jpg");
    fs::write(&source, contents).unwrap();
    let hash = blake3_of(contents);

    let provider = AndroidBlobsProvider::with_endpoint_factory_and_probe(
        dir.path(),
        |_| TransportConfig {
            relay_urls: vec!["http://127.0.0.1:1".into()],
            n0_services: false,
            secret_key: None,
            alpns: vec![ALPN_BLOBS.into()],
            bind_addr: None,
        },
        Duration::from_secs(6),
        Duration::from_secs(3),
    )
    .unwrap();
    let import = provider
        .import_media(None, fs::File::open(&source).unwrap())
        .unwrap();
    assert_eq!(import.hash, hash);

    let started = std::time::Instant::now();
    let error = provider.serve(hash).unwrap_err().to_string();
    let elapsed = started.elapsed();

    assert!(
        error.contains("did not become online before serving"),
        "{error}"
    );
    assert!(
        error.contains("homeRelay=["),
        "diagnostics missing: {error}"
    );
    assert!(
        error.contains("ms of 6000ms deadline"),
        "the configured deadline must be the one used: {error}"
    );
    assert!(
        elapsed >= Duration::from_millis(5500),
        "the full single deadline must be spent before failing: {elapsed:?}"
    );
    // A naive probe + a second full deadline would take ~9 s; the real-clock
    // upper bound leaves scheduling slack (the virtual-clock test above is
    // the exact `== online_timeout` proof).
    assert!(
        elapsed < Duration::from_millis(8500),
        "probe + replacement must stay inside one deadline: {elapsed:?}"
    );
    // NET-29 leaves a fresh endpoint behind: initial bind → early replacement
    // → final failure replacement.
    assert_eq!(provider.endpoint_generation(), 2);
    assert!(provider.is_held(hash));
}
