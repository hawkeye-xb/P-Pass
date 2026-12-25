mod common;

use std::sync::Arc;

use daemon::events;
use daemon::flow_delivery::{DeliveryError, FetchStage, FlowDelivery, FlowPathRegistry};
use proto::FlowFetchRequest;
use storage::{Asset, Db, Pairing, Role};
use tempfile::tempdir;
use transport::{Blobs, ConnectionStatus, IrohTransport, TransportConfig, ALPN_BLOBS};

fn request(epoch: &str, lease: &str, hash: [u8; 32], provider: String) -> FlowFetchRequest {
    FlowFetchRequest {
        queue_sequence: 7,
        pairing_id: epoch.into(),
        lease_token: lease.into(),
        content_hash: hex::encode(hash),
        file_name: "IMG_0007.jpg".into(),
        media_type: "image/jpeg".into(),
        provider,
        capture_at_ms: 0,
        size_bytes: 0,
        source: Default::default(),
        ..Default::default()
    }
}

async fn pair(db: &Db, node: &[u8; 32], id: &str) {
    db.accept_pairing(
        node,
        "phone",
        &Pairing {
            id: id.into(),
            node_id: node.to_vec(),
            role: Role::Member,
            paired_at: 1,
        },
    )
    .await
    .unwrap();
}

async fn paired_db(epoch: &str, peer: transport::NodeId) -> Db {
    let db = Db::open_in_memory().await.unwrap();
    db.accept_pairing(
        &peer.0,
        "phone",
        &Pairing {
            id: epoch.into(),
            node_id: peer.0.to_vec(),
            role: Role::Member,
            paired_at: 1,
        },
    )
    .await
    .unwrap();
    db
}

#[tokio::test(flavor = "multi_thread")]
async fn mismatched_epoch_lease_or_hash_never_starts_a_native_fetch() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let provider_blobs = Arc::new(provider_blobs);
    let source = root.path().join("source.jpg");
    std::fs::write(&source, b"native fetch guard fixture").unwrap();
    let hash = *blake3::hash(b"native fetch guard fixture").as_bytes();
    provider_blobs.import(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path());
    let provider = provider_transport.local_addr().to_string();
    let current = request("epoch-current", "lease-current", hash, provider.clone());
    delivery
        .offer(provider_transport.node_id(), &current)
        .await
        .unwrap();

    // The active protocol addresses a grant by tuple (epoch + lease + seq):
    // a stale epoch or lease names no grant, and a status poll on it must
    // neither find one nor start a native fetch. #1050: the old full-request
    // `flow.fetch` also compared content_hash/provider; no active method
    // takes those any more, so that third variant is gone with it.
    for invalid in [
        request("epoch-stale", "lease-current", hash, provider.clone()),
        request("epoch-current", "lease-stale", hash, provider),
    ] {
        assert!(matches!(
            common::await_receipt(&delivery, provider_transport.node_id(), &invalid).await,
            Err(DeliveryError::GrantNotFound)
        ));
    }
    assert_eq!(receiver_blobs.local_bytes(hash).await.unwrap(), 0);
    assert!(db
        .flow_receipt(
            provider_transport.node_id().0.as_slice(),
            "epoch-current",
            7
        )
        .await
        .unwrap()
        .is_none());
}

#[tokio::test(flavor = "multi_thread")]
async fn verified_native_fetch_materializes_before_a_durable_receipt() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let provider_blobs = Arc::new(provider_blobs);
    let bytes = b"verified native fetch fixture";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs, root.path());
    let offer = request("epoch-current", "lease-current", hash, ticket.clone());
    delivery
        .offer(provider_transport.node_id(), &offer)
        .await
        .unwrap();

    let receipt = common::await_receipt(&delivery, provider_transport.node_id(), &offer)
        .await
        .unwrap();
    assert_eq!(receipt.queue_sequence, 7);
    assert_eq!(receipt.pairing_id, "epoch-current");
    assert_eq!(receipt.lease_token, "lease-current");
    assert_eq!(receipt.content_hash, hex::encode(hash));
    assert!(!receipt.receipt_id.is_empty());
    assert!(
        db.get_asset(&hash).await.unwrap().is_some(),
        "receipt requires indexed materialization"
    );
    // #1044 B1（AUDIT-01）：Flow 逐张入库不写 `ingest.*` 长期审计。
    // 反证：flow_delivery 退回 `ingest()`，这里会多出一条 `ingest.new`。
    let kinds: Vec<String> = db
        .list_audit(50)
        .await
        .unwrap()
        .into_iter()
        .map(|r| r.entry.kind)
        .collect();
    assert!(
        !kinds.iter().any(|k| k.starts_with("ingest.")),
        "Flow 入库不许写逐张审计, got {kinds:?}"
    );
    let persisted = db
        .flow_receipt(
            provider_transport.node_id().0.as_slice(),
            "epoch-current",
            7,
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        persisted.receipt_id, receipt.receipt_id,
        "receipt must be durable before returning"
    );

    let resumed = request("epoch-current", "lease-recovered", hash, ticket);
    delivery
        .offer(provider_transport.node_id(), &resumed)
        .await
        .expect("same epoch and hash may rebind a recovered lease");
    let resumed_receipt = common::await_receipt(&delivery, provider_transport.node_id(), &resumed)
        .await
        .expect("completed content must replay its durable receipt");
    assert_eq!(resumed_receipt.receipt_id, receipt.receipt_id);
    assert_eq!(resumed_receipt.lease_token, "lease-recovered");
}

#[tokio::test(flavor = "multi_thread")]
async fn concurrent_retries_of_one_grant_share_the_durable_receipt() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let provider_blobs = Arc::new(provider_blobs);
    // Big enough that the two loopback fetches overlap without relying on a
    // timing sleep in the production code.
    let bytes = vec![0x5a; 8 * 1024 * 1024];
    let source = root.path().join("large-source.jpg");
    std::fs::write(&source, &bytes).unwrap();
    let hash = *blake3::hash(&bytes).as_bytes();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs, root.path());
    let offer = request("epoch-current", "lease-current", hash, ticket);
    delivery
        .offer(provider_transport.node_id(), &offer)
        .await
        .unwrap();

    let (first, second) = tokio::join!(
        common::await_receipt(&delivery, provider_transport.node_id(), &offer),
        common::await_receipt(&delivery, provider_transport.node_id(), &offer),
    );
    let first = first.expect("first fetch must materialize");
    let second = second.expect("concurrent retry must replay receipt");
    assert_eq!(first.receipt_id, second.receipt_id);
    assert!(db.get_asset(&hash).await.unwrap().is_some());
}

/// REBUILD-07 RED: a phone keeps its NodeId across a revoke/rejoin, but a
/// rejoin is a brand-new pairing record with a new id, and Android restarts its
/// durable sequence at 1. #1117: the old id's receipts are deleted together with
/// the old pairing record (no cancelled history is kept), and the new id's
/// sequence namespace is independent of anything the old one used.
#[tokio::test(flavor = "multi_thread")]
async fn rejoined_device_reuses_a_sequence_in_its_new_pairing_id() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let provider_blobs = Arc::new(provider_blobs);
    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-before-rejoin", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs, root.path());

    let old_bytes = b"REBUILD-07 original photo";
    let old_source = root.path().join("old.jpg");
    std::fs::write(&old_source, old_bytes).unwrap();
    let old_hash = *blake3::hash(old_bytes).as_bytes();
    let old_ticket = provider_blobs.push(old_hash, &old_source).await.unwrap();
    let old_request = request("epoch-before-rejoin", "old-lease", old_hash, old_ticket);
    delivery
        .offer(provider_transport.node_id(), &old_request)
        .await
        .unwrap();
    common::await_receipt(&delivery, provider_transport.node_id(), &old_request)
        .await
        .unwrap();
    assert!(db.get_asset(&old_hash).await.unwrap().is_some());

    assert!(db
        .flow_receipt(&provider_transport.node_id().0, "epoch-before-rejoin", 7)
        .await
        .unwrap()
        .is_some());
    pair(&db, &provider_transport.node_id().0, "epoch-after-rejoin").await;
    assert!(
        db.flow_receipt(&provider_transport.node_id().0, "epoch-before-rejoin", 7)
            .await
            .unwrap()
            .is_none(),
        "#1117: the old pairing id's receipt goes away with the old pairing record"
    );
    let new_bytes = b"REBUILD-07 photo after rejoin";
    let new_source = root.path().join("new.jpg");
    std::fs::write(&new_source, new_bytes).unwrap();
    let new_hash = *blake3::hash(new_bytes).as_bytes();
    let new_ticket = provider_blobs.push(new_hash, &new_source).await.unwrap();
    let new_request = request("epoch-after-rejoin", "new-lease", new_hash, new_ticket);

    delivery
        .offer(provider_transport.node_id(), &new_request)
        .await
        .expect("the new pairing epoch owns a fresh sequence namespace");
    common::await_receipt(&delivery, provider_transport.node_id(), &new_request)
        .await
        .expect("newly authorised work with the reused sequence must complete");
    assert!(db.get_asset(&old_hash).await.unwrap().is_some());
    assert!(db.get_asset(&new_hash).await.unwrap().is_some());
}

/// BLOB-02: the production Flow sequence uses the durable active-grant query
/// to protect the actual iroh fetch, then releases the fetched hash after the
/// receipt makes that grant completed.
#[tokio::test(flavor = "multi_thread")]
async fn completed_flow_fetch_is_reclaimed_by_periodic_gc() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let bytes = b"BLOB-02 real Flow GC fixture";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let callback_db = db.clone();
    let receiver_blobs = Arc::new(
        Blobs::open_with_periodic_gc(
            &receiver_transport,
            &root.path().join("flow-blobs"),
            std::time::Duration::from_millis(20),
            move || {
                let db = callback_db.clone();
                Box::pin(async move {
                    db.active_flow_content_hashes().await.map_err(|error| {
                        transport::TransportError::Io(format!(
                            "query active Flow hashes for GC protection: {error}"
                        ))
                    })
                })
                    as std::pin::Pin<
                        Box<
                            dyn std::future::Future<
                                    Output = transport::Result<std::collections::HashSet<[u8; 32]>>,
                                > + Send,
                        >,
                    >
            },
        )
        .await
        .unwrap(),
    );
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path());
    let offer = request("epoch-current", "lease-current", hash, ticket);

    delivery
        .offer(provider_transport.node_id(), &offer)
        .await
        .unwrap();
    common::await_receipt(&delivery, provider_transport.node_id(), &offer)
        .await
        .unwrap();
    assert!(db
        .flow_receipt(
            provider_transport.node_id().0.as_slice(),
            "epoch-current",
            7
        )
        .await
        .unwrap()
        .is_some());

    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
    while receiver_blobs.local_bytes(hash).await.unwrap() != 0 {
        assert!(
            std::time::Instant::now() < deadline,
            "the completed Flow hash was not reclaimed within one GC test window"
        );
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn authenticated_control_peer_may_offer_a_distinct_native_provider_ticket() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let bytes = b"separate Android provider endpoint";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let control_transport = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
        .await
        .unwrap();
    assert_ne!(provider_transport.node_id(), control_transport.node_id());
    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", control_transport.node_id()).await;
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs, root.path());
    let offer = request("epoch-current", "lease-current", hash, ticket);

    delivery
        .offer(control_transport.node_id(), &offer)
        .await
        .unwrap();
    let receipt = common::await_receipt(&delivery, control_transport.node_id(), &offer)
        .await
        .unwrap();

    assert_eq!(receipt.content_hash, hex::encode(hash));
    assert!(db.get_asset(&hash).await.unwrap().is_some());
}

/// #744（验收人 2026-10-10 拍板的规则）：取消只保证「**取消那一刻**不交付、
/// 不发回执」。取消前已经传过来的字节不算错——传完了就是传完了。手机下次
/// 继续（同一 tuple 再 offer）时：本地已有就直接完成，没有就重新传。
///
/// 所以这里断言的是这条端到端规则，**不再断言**「取消后本地字节为 0」：
/// offer 一返回后台下载就开始了，30 字节的小文件可能在 cancel 生效前就下完，
/// 那句断言是在和后台下载赛跑（#744 在 Windows runner 上红过）。
/// cancel 与完成谁先到都合法：
/// - cancel 先到：状态是 cancelled、没有回执；
/// - 完成先到：cancel 打不中 active 行（幂等 Ok、不改状态），回执已经在了。
///
/// 两种情况下，继续之后都必须收敛到「完成 + 恰好一份回执」。
#[tokio::test(flavor = "multi_thread")]
async fn cancel_is_honored_now_and_a_later_offer_completes_the_item() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let source = root.path().join("source.jpg");
    let bytes = b"cancelled native fetch fixture";
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    provider_blobs.import(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path());
    let peer = provider_transport.node_id();
    let offer = request(
        "epoch-current",
        "lease-current",
        hash,
        provider_transport.local_addr().to_string(),
    );
    let receipt_row = || async {
        db.flow_receipt(peer.0.as_slice(), "epoch-current", 7)
            .await
            .unwrap()
    };

    delivery.offer(peer, &offer).await.unwrap();
    // #1027：cancel_tuple 幂等，两种先后都答 Ok；谁先到由随后的状态判定。
    delivery
        .cancel_by_tuple(peer, &common::tuple_of(&offer))
        .await
        .expect("cancel_tuple is idempotent whichever side won the race");
    match delivery
        .status(peer, &common::tuple_of(&offer))
        .await
        .unwrap()
        .state
        .as_str()
    {
        "cancelled" => {
            assert!(matches!(
                common::await_receipt(&delivery, peer, &offer).await,
                Err(DeliveryError::Cancelled)
            ));
            assert!(
                receipt_row().await.is_none(),
                "a cancelled item must not receive a receipt at cancel time"
            );
        }
        // 完成先到：传完了就是传完了。
        "completed" => assert!(
            receipt_row().await.is_some(),
            "a completed item must carry its receipt"
        ),
        other => panic!("unexpected state after cancel: {other}"),
    }

    // 手机继续：同一 tuple 再 offer，必须收敛到完成。
    delivery.offer(peer, &offer).await.unwrap();
    let receipt = common::await_receipt(&delivery, peer, &offer)
        .await
        .expect("continuing a cancelled item must complete it");
    assert_eq!(receipt.content_hash, hex::encode(hash));
    assert!(receipt_row().await.is_some());
    assert!(db.get_asset(&hash).await.unwrap().is_some());
}

/// #744 规则的另一半：取消前字节**已经在本地**时，继续不需要再传。
///
/// 现实里「继续」是手机重新发起 offer，发起时手机必然在线，所以发送端是在线
/// 的；但这里让它的存储里**根本没有这份内容**，再把内容直接放进接收端的 blob
/// 存储，模拟「取消前已经传完」。发送端给不出任何字节，只要最后完成了，就证明
/// 用的是本地那份。
#[tokio::test(flavor = "multi_thread")]
async fn bytes_already_local_complete_a_cancelled_item_without_refetching() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let peer = provider_transport.node_id();
    let provider_addr = provider_transport.local_addr().to_string();
    // 在线、在服务，但存储里没有这份内容。
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();

    let source = root.path().join("source.jpg");
    let bytes = b"bytes that arrived before the cancel";
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    receiver_blobs.import(hash, &source).await.unwrap();
    assert_eq!(
        receiver_blobs.local_bytes(hash).await.unwrap(),
        bytes.len() as u64
    );

    let db = paired_db("epoch-current", peer).await;
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path());
    let offer = request("epoch-current", "lease-current", hash, provider_addr);

    delivery.offer(peer, &offer).await.unwrap();
    // 谁先到都行（见上一条）；这里只关心继续之后的结果。
    let _ = delivery
        .cancel_by_tuple(peer, &common::tuple_of(&offer))
        .await;
    delivery.offer(peer, &offer).await.unwrap();
    let receipt = tokio::time::timeout(
        std::time::Duration::from_secs(30),
        common::await_receipt(&delivery, peer, &offer),
    )
    .await
    .expect("must not hang when the bytes are already local")
    .expect("bytes already local must complete the item even though the sender has none");
    assert_eq!(receipt.content_hash, hex::encode(hash));
    assert!(db.get_asset(&hash).await.unwrap().is_some());
}

// DESK-11 RED: a successful Flow fetch materializes and receipts a phone's
// photo, but FlowDelivery (unlike BackupEngine, which wires `with_events`)
// carries no event bus — the desktop timeline is never told to refresh.
// Real-device symptom: "photo arrived, confirmed on phone, but desktop
// library doesn't show it until the next batch/hourly reconcile"
// (2026-09-06, test.5). Root cause confirmed by source read: `FlowDelivery`
// struct has no throttle/events field and `main.rs` never calls an
// equivalent `.with_events(...)` on it (contrast with
// `BackupEngine::new(...).with_events(event_bus.clone())`).
#[tokio::test(flavor = "multi_thread")]
async fn successful_flow_fetch_notifies_the_desktop_timeline() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let bytes = b"DESK-11 timeline notification fixture";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let (event_bus, mut event_rx) = events::bus();
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs, root.path())
        .with_events_and_window(event_bus, std::time::Duration::from_millis(20));
    let offer = request("epoch-current", "lease-current", hash, ticket);
    delivery
        .offer(provider_transport.node_id(), &offer)
        .await
        .unwrap();

    common::await_receipt(&delivery, provider_transport.node_id(), &offer)
        .await
        .unwrap();

    // NET-05 adds three device refreshes around the pre-existing timeline
    // signal: admitted/unknown, exact blobs route, and terminal clear. The
    // timeline event must still arrive; device refreshes must not mask it.
    // NET-14 adds one more: a completed fetch also pushes `flow.delivered`
    // for the phone's subscribed status.
    let mut device_changes = 0;
    let mut saw_timeline = false;
    let mut saw_delivered = false;
    for _ in 0..5 {
        let event = tokio::time::timeout(std::time::Duration::from_secs(1), event_rx.recv())
            .await
            .expect("Flow events must reach the desktop")
            .unwrap();
        match event["event"].as_str() {
            Some(events::DEVICE_CHANGED) => device_changes += 1,
            Some(events::TIMELINE_INVALIDATED) => saw_timeline = true,
            Some(events::FLOW_DELIVERED) => {
                saw_delivered = true;
                assert_eq!(
                    event["data"]["node_id"].as_str(),
                    Some(provider_transport.node_id().to_string()).as_deref(),
                    "flow.delivered must name the phone it belongs to"
                );
                assert!(
                    event["data"]["receipt"]["receipt_id"].as_str().is_some(),
                    "flow.delivered must carry the same receipt the phone would get from status()"
                );
            }
            other => panic!("unexpected Flow desktop event: {other:?}"),
        }
    }
    assert_eq!(
        device_changes, 3,
        "begin, ready, and terminal clear must each refresh devices"
    );
    assert!(
        saw_timeline,
        "a completed Flow fetch must still refresh the timeline"
    );
    assert!(
        saw_delivered,
        "NET-14: a completed Flow fetch must push flow.delivered, not rely solely on the phone's next status() poll"
    );
}

// NET-14 RED: a background fetch task that ends in a real (not suspended/
// cancelled) failure must push `flow.failed` — the phone must learn this
// from a push, not only by noticing its next status() poll still says
// "in progress" forever.
#[tokio::test(flavor = "multi_thread")]
async fn failed_background_fetch_pushes_flow_failed_with_node_id_and_tuple() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let bytes = b"NET-14 flow.failed push fixture";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();
    let provider_node = provider_transport.node_id();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_node).await;
    let (event_bus, mut event_rx) = events::bus();
    let delivery = FlowDelivery::new(db, receiver_blobs, root.path())
        .with_events_and_window(event_bus, std::time::Duration::from_millis(20));
    let offer = request("epoch-current", "lease-current", hash, ticket);

    // Take the provider fully offline BEFORE offer() spawns the background
    // fetch task — mirrors network_fetch_failure_records_a_fetch_failed_
    // error_at_fetch_stage's proven pattern for a real (not fabricated)
    // network failure.
    provider_transport.close().await;
    drop(provider_blobs);
    drop(provider_transport);
    delivery.offer(provider_node, &offer).await.unwrap();

    // Drain events until flow.failed arrives (device_changed/timeline
    // events may interleave; this test only cares that flow.failed shows
    // up with the right shape).
    let failed = tokio::time::timeout(std::time::Duration::from_secs(45), async {
        loop {
            let event = event_rx.recv().await.unwrap();
            if event["event"].as_str() == Some(events::FLOW_FAILED) {
                return event;
            }
        }
    })
    .await
    .expect("a background fetch failure must push flow.failed within a few seconds");

    assert_eq!(
        failed["data"]["node_id"].as_str(),
        Some(provider_node.to_string()).as_deref(),
        "flow.failed must name the phone whose fetch failed"
    );
    assert_eq!(failed["data"]["queue_sequence"].as_u64(), Some(7));
    assert_eq!(
        failed["data"]["lease_token"].as_str(),
        Some("lease-current")
    );
    assert_eq!(failed["data"]["reason"].as_str(), Some("fetch_failed"));
}

// must not erase the new item's data-plane path. The key is the exact Flow
// lease, not only the paired control peer.
#[test]
fn old_flow_lease_cannot_clear_a_newer_data_plane_path() {
    let paths = FlowPathRegistry::default();
    let peer = transport::NodeId([0x5a; 32]);

    paths.begin(peer, 7, "lease-old");
    paths.set_if_current(peer, 7, "lease-old", ConnectionStatus::Direct);
    paths.begin(peer, 8, "lease-new");
    paths.set_if_current(peer, 8, "lease-new", ConnectionStatus::Relay);

    assert!(
        !paths.clear_if_current(peer, 7, "lease-old"),
        "stale completion must not clear the newer active transfer"
    );
    assert_eq!(paths.get(peer), Some(ConnectionStatus::Relay));
}

// ── TEL-02 / #949: FlowDelivery writes conn/flow_item stats to the local log ──

/// In-memory log sink for a thread-local test subscriber.
#[derive(Clone, Default)]
struct LogCapture(Arc<std::sync::Mutex<Vec<u8>>>);

impl std::io::Write for LogCapture {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(buf);
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

impl<'a> tracing_subscriber::fmt::MakeWriter<'a> for LogCapture {
    type Writer = LogCapture;
    fn make_writer(&'a self) -> Self::Writer {
        self.clone()
    }
}

impl LogCapture {
    /// Stats lines captured so far (target `ppf::stats` only).
    fn stats_lines(&self) -> Vec<String> {
        String::from_utf8(self.0.lock().unwrap().clone())
            .unwrap()
            .lines()
            .filter(|l| l.contains(daemon::stats::TARGET))
            .map(str::to_string)
            .collect()
    }
}

/// A multi-thread runtime whose every worker / blocking thread (and the
/// calling thread) logs into `cap` through the daemon's production default
/// filter. Ingest uses `block_in_place`, so a current-thread runtime is not
/// an option; a thread-local default per runtime thread keeps parallel tests
/// in this binary from seeing each other's lines (a global subscriber would
/// mix them).
fn captured_runtime(
    cap: &LogCapture,
) -> (tokio::runtime::Runtime, tracing::subscriber::DefaultGuard) {
    let dispatch = tracing::Dispatch::new(
        tracing_subscriber::fmt()
            .with_env_filter(tracing_subscriber::EnvFilter::new(format!(
                "info,{}",
                transport::QUIET_LOG_DIRECTIVES
            )))
            .with_ansi(false)
            .with_writer(cap.clone())
            .finish(),
    );
    let for_threads = dispatch.clone();
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .on_thread_start(move || {
            // The guard lives as long as the runtime thread itself.
            std::mem::forget(tracing::dispatcher::set_default(&for_threads));
        })
        .build()
        .unwrap();
    let guard = tracing::dispatcher::set_default(&dispatch);
    (rt, guard)
}

#[test]
fn successful_fetch_logs_one_conn_and_one_flow_item_stats_line() {
    let cap = LogCapture::default();
    let (rt, _guard) = captured_runtime(&cap);
    rt.block_on(successful_fetch_logs_one_conn_and_one_flow_item_stats_line_body(&cap));
}

async fn successful_fetch_logs_one_conn_and_one_flow_item_stats_line_body(cap: &LogCapture) {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let bytes = b"TEL-02 stats fixture bytes";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;

    let delivery = FlowDelivery::new(db.clone(), receiver_blobs, root.path());
    let offer = request("epoch-current", "lease-current", hash, ticket);
    delivery
        .offer(provider_transport.node_id(), &offer)
        .await
        .unwrap();
    common::await_receipt(&delivery, provider_transport.node_id(), &offer)
        .await
        .unwrap();

    let lines = cap.stats_lines();
    assert_eq!(lines.len(), 2, "one conn + one flow_item: {lines:?}");
    assert!(lines[0].contains("event=\"conn\""), "{}", lines[0]);
    assert!(lines[0].contains("fail_stage=\"none\""), "{}", lines[0]);
    assert!(lines[1].contains("event=\"flow_item\""), "{}", lines[1]);
    assert!(
        lines[1].contains(&format!("bytes={}", bytes.len())),
        "{}",
        lines[1]
    );
    assert!(lines[1].contains("resumed=false"), "{}", lines[1]);
}

#[test]
fn network_fetch_failure_logs_conn_lines_at_the_fetch_stage() {
    let cap = LogCapture::default();
    let (rt, _guard) = captured_runtime(&cap);
    rt.block_on(network_fetch_failure_logs_conn_lines_at_the_fetch_stage_body(&cap));
}

async fn network_fetch_failure_logs_conn_lines_at_the_fetch_stage_body(cap: &LogCapture) {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let bytes = b"TEL-03 network failure fixture";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();
    let provider_node = provider_transport.node_id();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_node).await;

    let delivery = FlowDelivery::new(db.clone(), receiver_blobs, root.path());
    let offer = request("epoch-current", "lease-current", hash, ticket);
    delivery.offer(provider_node, &offer).await.unwrap();

    // Take the provider fully offline after the ticket is issued but
    // before the fetch runs — a real network failure, not a fabricated
    // error variant.
    provider_transport.close().await;
    drop(provider_blobs);
    drop(provider_transport);

    // The background attempt `offer()` started fails at the fetch stage. Wait
    // (bounded) until it has left its conn line, then assert no terminal state.
    let started = std::time::Instant::now();
    while cap.stats_lines().is_empty() {
        assert!(
            started.elapsed() < std::time::Duration::from_secs(90),
            "the failed background fetch left no conn line within 90s"
        );
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    assert!(
        db.flow_receipt(provider_node.0.as_slice(), "epoch-current", 7)
            .await
            .unwrap()
            .is_none(),
        "a failed fetch must not leave a receipt"
    );

    // #620: 条数不是不变量——失败退场后，状态轮询可能合法地再起一次尝试，
    // 多出第二条 conn。这里断言语义：至少一条，且每条
    // 都是 fetch 阶段失败的 conn；成功路径的 flow_item 一条都不能有。
    let lines = cap.stats_lines();
    assert!(!lines.is_empty(), "至少一次后台尝试要留下 conn");
    assert!(
        lines
            .iter()
            .all(|l| l.contains("event=\"conn\"") && l.contains("fail_stage=\"fetch\"")),
        "每行都必须是 fetch 阶段失败的 conn：{lines:?}"
    );
}

// ── NET-06: flow.status / flow.suspend (control-plane, async 202 model) ──

fn tuple_ref(epoch: &str, lease: &str, queue_sequence: u64) -> proto::FlowTupleRef {
    proto::FlowTupleRef {
        queue_sequence,
        pairing_id: epoch.into(),
        lease_token: lease.into(),
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn status_reports_not_found_for_an_unknown_tuple() {
    let root = tempdir().unwrap();
    let peer = transport::NodeId([0x33; 32]);
    let db = paired_db("epoch-current", peer).await;
    let transport = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
        .await
        .unwrap();
    let blobs = Arc::new(
        Blobs::open(&transport, &root.path().join("store"))
            .await
            .unwrap(),
    );
    let delivery = FlowDelivery::new(db, blobs, root.path());

    let reply = delivery
        .status(peer, &tuple_ref("epoch-current", "lease-current", 7))
        .await
        .unwrap();
    assert_eq!(reply.state, "not_found");
    assert!(reply.receipt.is_none());
    assert!(!reply.task_running);
}

#[tokio::test(flavor = "multi_thread")]
async fn offer_immediately_starts_the_background_fetch_task() {
    // NET-06 core fix: `offer` must itself trigger the transfer instead of
    // waiting for the phone to call the long-blocking `fetch` RPC — that
    // "submit and wait in one round trip" shape was NET-01's root cause.
    // Uses a payload large enough that the background task is still
    // running when `status` is polled right after `offer` returns.
    const PAYLOAD: usize = 8 * 1024 * 1024;
    let mut payload = Vec::with_capacity(PAYLOAD);
    let mut s: u64 = 0x0FFE_2026_0914_0001;
    while payload.len() < PAYLOAD {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        payload.extend_from_slice(&s.to_le_bytes());
    }
    payload.truncate(PAYLOAD);

    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let source = root.path().join("source.bin");
    std::fs::write(&source, &payload).unwrap();
    let hash = *blake3::hash(&payload).as_bytes();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db, receiver_blobs.clone(), root.path());
    let offer = request("epoch-current", "lease-current", hash, ticket);

    // offer() itself must return promptly (it never awaits the transfer).
    let offer_started = std::time::Instant::now();
    delivery
        .offer(provider_transport.node_id(), &offer)
        .await
        .unwrap();
    assert!(
        offer_started.elapsed() < std::time::Duration::from_secs(1),
        "offer() must return promptly and never block on the data plane"
    );

    // Poll status until either the task is observed running, or the
    // transfer already completed (a fast loopback transfer can beat the
    // poll) — either outcome proves offer triggered work without a
    // separate fetch() call from the caller.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    let mut saw_active_or_completed = false;
    while std::time::Instant::now() < deadline {
        let reply = delivery
            .status(
                provider_transport.node_id(),
                &tuple_ref("epoch-current", "lease-current", 7),
            )
            .await
            .unwrap();
        if reply.state == "completed" || (reply.state == "active" && reply.task_running) {
            saw_active_or_completed = true;
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    }
    assert!(
        saw_active_or_completed,
        "offer() must have started the transfer without any fetch() call from the caller"
    );

    // It must actually finish on its own, with zero further calls from us.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        let reply = delivery
            .status(
                provider_transport.node_id(),
                &tuple_ref("epoch-current", "lease-current", 7),
            )
            .await
            .unwrap();
        if reply.state == "completed" {
            assert!(reply.receipt.is_some());
            break;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "offer-triggered background fetch did not complete within 5s"
        );
        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    }
}

// NET-22 RED: rebind_completed_flow_grant's branch (a DIFFERENT
// lease_token/provider re-offering the SAME already-completed queue_sequence
// — e.g. a restarted discovery cursor, not NET-20's cross-tuple content
// match) historically rebound the row and returned Ok silently: no push,
// no wake. The phone was left with only its 30s local-idle-stall fallback
// to discover a receipt the daemon had known about the entire time (real
// device, 2026-09-16). This must behave identically to NET-20's sibling
// branch (complete_without_fetch): same fact ("already have it"), same
// flow.delivered push.
#[tokio::test(flavor = "multi_thread")]
async fn reoffering_an_already_completed_tuple_under_a_new_lease_still_pushes_flow_delivered() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let bytes = b"NET-22 re-offer after completion fixture";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let (event_bus, mut event_rx) = events::bus();
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs, root.path())
        .with_events_and_window(event_bus, std::time::Duration::from_millis(20));

    // First pass: genuinely complete the tuple (same shape as
    // successful_flow_fetch_notifies_the_desktop_timeline).
    let first_offer = request("epoch-current", "lease-first", hash, ticket.clone());
    delivery
        .offer(provider_transport.node_id(), &first_offer)
        .await
        .unwrap();
    common::await_receipt(&delivery, provider_transport.node_id(), &first_offer)
        .await
        .unwrap();
    // Drain the first pass's events (device changes x3, timeline, delivered)
    // — already covered by successful_flow_fetch_notifies_the_desktop_timeline.
    for _ in 0..5 {
        tokio::time::timeout(std::time::Duration::from_secs(1), event_rx.recv())
            .await
            .expect("first pass events must arrive")
            .unwrap();
    }

    // Second pass: the SAME queue_sequence re-offered under a new
    // lease_token/provider (the tuple key request() always uses is
    // queue_sequence=1, pairing_id="epoch-current" — see request()).
    // This must hit rebind_completed_flow_grant, not complete_without_fetch.
    let reoffer = request("epoch-current", "lease-second", hash, ticket);
    let rebind_reply = delivery
        .offer(provider_transport.node_id(), &reoffer)
        .await
        .unwrap();
    // NET-24: the rebind branch is terminal at offer time too — its reply
    // must carry the receipt, not leave the caller waiting on the push.
    assert_eq!(
        rebind_reply.state, "completed",
        "NET-24: re-offering an already-completed tuple must report the terminal \
         state on the offer reply itself"
    );
    assert!(
        rebind_reply.receipt.is_some(),
        "NET-24: a completed offer reply must carry the durable receipt"
    );

    let mut saw_delivered = false;
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(2);
    while tokio::time::Instant::now() < deadline {
        let Ok(Ok(event)) =
            tokio::time::timeout(std::time::Duration::from_millis(200), event_rx.recv()).await
        else {
            continue;
        };
        if event["event"].as_str() == Some(events::FLOW_DELIVERED) {
            assert_eq!(
                event["data"]["lease_token"].as_str(),
                Some("lease-second"),
                "the pushed receipt must reflect the rebound (new) lease, not the stale first one"
            );
            saw_delivered = true;
            break;
        }
    }
    assert!(
        saw_delivered,
        "NET-22: re-offering an already-completed tuple under a new lease must still push \
         flow.delivered — the phone must not be left waiting on its local-idle-stall fallback \
         for a receipt the daemon already had"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn offer_skips_the_network_fetch_when_content_already_has_a_durable_copy() {
    // NET-20: content already in the library (a different tuple, or a
    // rediscovered/re-offered item) must never trigger a real iroh-blobs
    // fetch — it should complete immediately from the presence check.
    let root = tempdir().unwrap();
    let peer = transport::NodeId([0x55; 32]);
    let db = paired_db("epoch-current", peer).await;
    let bytes = b"NET-20 presence check fixture";
    let hash = *blake3::hash(bytes).as_bytes();
    // Seed the library with a durable copy under this hash — the file must
    // actually exist on disk (has_durable_copy checks existence, not just
    // the index row) at the rel_path the row claims.
    std::fs::create_dir_all(root.path().join("originals")).unwrap();
    let rel_path = "originals/existing.jpg".to_string();
    std::fs::write(root.path().join(&rel_path), bytes).unwrap();
    db.insert_asset(&Asset {
        hash: hash.to_vec(),
        rel_path: rel_path.clone(),
        media_type: "image/jpeg".into(),
        bytes: bytes.len() as i64,
        taken_at: Some(1),
        width: None,
        height: None,
        src_device: vec![9u8; 32],
        added_at: 1,
        thumb_state: 0,
        duration_ms: None,
        thumbhash: None,
        meta_state: 0,
    })
    .await
    .unwrap();

    let transport = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
        .await
        .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let delivery = FlowDelivery::new(db, receiver_blobs.clone(), root.path());
    // A syntactically valid provider address that is never dialed — the
    // presence check must short-circuit before any fetch attempt touches
    // it. Uses the receiver's own address only because `provider_for` just
    // parses/registers it (no dial happens here); if the code under test
    // ever did dial it, this would still be a harmless loopback no-op, not
    // a false pass.
    let never_dialed_provider = transport.local_addr().to_string();
    let offer = request(
        "epoch-current",
        "lease-new-tuple",
        hash,
        never_dialed_provider,
    );

    delivery.offer(peer, &offer).await.unwrap();

    // Must resolve to completed promptly without ever needing a task poll —
    // there is no background fetch task to wait on.
    let reply = delivery
        .status(peer, &tuple_ref("epoch-current", "lease-new-tuple", 7))
        .await
        .unwrap();
    assert_eq!(
        reply.state, "completed",
        "presence-checked content must complete without a network fetch"
    );
    assert!(!reply.task_running);
    let receipt = reply
        .receipt
        .expect("completed status must carry a receipt");
    assert_eq!(receipt.content_hash, hex::encode(hash));
    // Nothing was ever pulled into the flow-blobs store for this hash.
    assert_eq!(receiver_blobs.local_bytes(hash).await.unwrap(), 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn concurrent_offers_of_the_same_content_share_one_download() {
    // #1078：两条不同 tuple、同一 content_hash 的记录并发 offer，同一时刻只有
    // 一路网络拉取；另一条等它完成后经 complete_without_fetch 拿到回执，只入库
    // 一次。反证：去掉 spawn_fetch_task 里的 claim_hash（同 hash 各起一个任务），
    // 下面的 verified/ingested 计数会变成 2（各下载一次、各入库一次）。
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let provider_blobs = Arc::new(provider_blobs);
    // 尺寸够大，两路 loopback fetch 会真实重叠，不靠代码里的定时 sleep。
    let bytes = vec![0x5a; 8 * 1024 * 1024];
    let source = root.path().join("large-source.jpg");
    std::fs::write(&source, &bytes).unwrap();
    let hash = *blake3::hash(&bytes).as_bytes();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let verified = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let ingested = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let (hook_verified, hook_ingested) = (verified.clone(), ingested.clone());
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path())
        .with_fetch_stage_hook(move |stage| {
            let verified = hook_verified.clone();
            let ingested = hook_ingested.clone();
            Box::pin(async move {
                match stage {
                    FetchStage::Verified => {
                        verified.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    }
                    FetchStage::Ingested => {
                        ingested.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    }
                }
            })
        });

    // 两条不同 tuple（不同 queue_sequence）的记录，内容相同。
    let a = request("epoch-current", "lease-a", hash, ticket.clone());
    let mut b = request("epoch-current", "lease-b", hash, ticket);
    b.queue_sequence = 8;

    let (reply_a, reply_b) = tokio::join!(
        delivery.offer(provider_transport.node_id(), &a),
        delivery.offer(provider_transport.node_id(), &b),
    );
    reply_a.unwrap();
    reply_b.unwrap();

    // 两条都拿到回执。
    let receipt_a = common::await_receipt(&delivery, provider_transport.node_id(), &a)
        .await
        .unwrap();
    let receipt_b = common::await_receipt(&delivery, provider_transport.node_id(), &b)
        .await
        .unwrap();
    assert_eq!(receipt_a.content_hash, hex::encode(hash));
    assert_eq!(receipt_b.content_hash, hex::encode(hash));

    // 同一 hash 只发生一次下载、一次入库。
    assert_eq!(
        verified.load(std::sync::atomic::Ordering::SeqCst),
        1,
        "同一 hash 的两条记录并发 offer 只该有一次网络拉取"
    );
    assert_eq!(
        ingested.load(std::sync::atomic::Ordering::SeqCst),
        1,
        "同一 hash 的两条记录只该入库一次"
    );
    assert!(db.get_asset(&hash).await.unwrap().is_some());
}

#[tokio::test(flavor = "multi_thread")]
async fn a_coalesced_offer_returns_promptly_instead_of_waiting_on_the_shared_download() {
    // #1668：同 hash 的第一路拉取还在途中时，第二条同 hash 的 offer 必须立刻返回，
    // 不能在自己的调用栈里等那一路下载完——手机端每次调用总时限 15 秒，大文件会直接
    // 表现为失败。这里用 Verified 阶段的门把第一路定在途中，让「并发」是确定的。
    // 反证：把等待放回 offer_inner（原地 `other.cancelled().await`），下面 500ms
    // 的超时会红；第一路仍由 release 放行，最终两条记录都拿到回执、只入库一次。
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let provider_blobs = Arc::new(provider_blobs);
    let bytes = vec![0x6b; 4 * 1024 * 1024];
    let source = root.path().join("slow-source.jpg");
    std::fs::write(&source, &bytes).unwrap();
    let hash = *blake3::hash(&bytes).as_bytes();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let verified = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let ingested = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let in_flight = Arc::new(tokio::sync::Notify::new());
    let release = Arc::new(tokio::sync::Notify::new());
    let (hook_verified, hook_ingested) = (verified.clone(), ingested.clone());
    let (hook_in_flight, hook_release) = (in_flight.clone(), release.clone());
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path())
        .with_fetch_stage_hook(move |stage| {
            let verified = hook_verified.clone();
            let ingested = hook_ingested.clone();
            let in_flight = hook_in_flight.clone();
            let release = hook_release.clone();
            Box::pin(async move {
                match stage {
                    FetchStage::Verified => {
                        verified.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                        // 第一路停在这里，直到测试放行——它整个期间都握着 hash 认领。
                        in_flight.notify_one();
                        release.notified().await;
                    }
                    FetchStage::Ingested => {
                        ingested.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    }
                }
            })
        });

    let a = request("epoch-current", "lease-a", hash, ticket.clone());
    let mut b = request("epoch-current", "lease-b", hash, ticket);
    b.queue_sequence = 8;
    let peer = provider_transport.node_id();

    let reply_a = delivery.offer(peer, &a).await.unwrap();
    assert_eq!(reply_a.state, "active");
    tokio::time::timeout(std::time::Duration::from_secs(30), in_flight.notified())
        .await
        .expect("the first fetch never reached the paused stage");

    // 第一路还在途中（verified 已到、回执还没落盘），第二条同 hash 的 offer 必须
    // 毫秒级返回。
    let started = std::time::Instant::now();
    let reply_b = tokio::time::timeout(
        std::time::Duration::from_millis(500),
        delivery.offer(peer, &b),
    )
    .await
    .expect("#1668: a second offer of the same hash must not wait for the shared download")
    .unwrap();
    let elapsed = started.elapsed();
    assert!(
        elapsed < std::time::Duration::from_millis(500),
        "the second offer took {elapsed:?} while the first fetch was still in flight"
    );
    assert_eq!(
        reply_b.state, "active",
        "the coalesced offer keeps reporting the async-202 shape"
    );
    assert!(
        reply_b.task_running,
        "the wait for the shared download is handed to a background task"
    );

    // 放行第一路：两条记录最终都拿到回执，同 hash 只下载、入库一次。
    release.notify_one();
    let receipt_a = common::await_receipt(&delivery, peer, &a).await.unwrap();
    let receipt_b = common::await_receipt(&delivery, peer, &b).await.unwrap();
    assert_eq!(receipt_a.content_hash, hex::encode(hash));
    assert_eq!(receipt_b.content_hash, hex::encode(hash));
    assert_eq!(
        verified.load(std::sync::atomic::Ordering::SeqCst),
        1,
        "the coalesced offer must reuse the in-flight download, not pull again"
    );
    assert_eq!(
        ingested.load(std::sync::atomic::Ordering::SeqCst),
        1,
        "the same content is ingested once"
    );
    assert!(db.get_asset(&hash).await.unwrap().is_some());
}

#[tokio::test(flavor = "multi_thread")]
async fn offer_reply_carries_the_terminal_receipt_when_content_already_exists() {
    // NET-24: the fix itself. NET-20's dedup completes synchronously inside
    // the offer handler, so `emit_flow_delivered` fires before a caller that
    // subscribes *after* offer can possibly be listening — and the event bus
    // drops a broadcast with no subscribers outright. The reply the caller is
    // already awaiting is therefore the only guaranteed channel, and it must
    // carry the terminal state. Real device 2026-09-16: without this the
    // phone sat out a 30s local-idle timeout per photo for receipts the
    // daemon had the whole time.
    let root = tempdir().unwrap();
    let peer = transport::NodeId([0x5A; 32]);
    let db = paired_db("epoch-current", peer).await;
    let bytes = b"NET-24 offer-reply terminal fixture";
    let hash = *blake3::hash(bytes).as_bytes();
    std::fs::create_dir_all(root.path().join("originals")).unwrap();
    let rel_path = "originals/net24-existing.jpg".to_string();
    std::fs::write(root.path().join(&rel_path), bytes).unwrap();
    db.insert_asset(&Asset {
        hash: hash.to_vec(),
        rel_path: rel_path.clone(),
        media_type: "image/jpeg".into(),
        bytes: bytes.len() as i64,
        taken_at: Some(1),
        width: None,
        height: None,
        src_device: vec![9u8; 32],
        added_at: 1,
        thumb_state: 0,
        duration_ms: None,
        thumbhash: None,
        meta_state: 0,
    })
    .await
    .unwrap();

    let transport = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
        .await
        .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let delivery = FlowDelivery::new(db, receiver_blobs.clone(), root.path());
    let offer = request(
        "epoch-current",
        "lease-net24",
        hash,
        transport.local_addr().to_string(),
    );

    // The assertion that matters: no status() poll, no push subscription —
    // the offer call alone hands back the completed receipt.
    let reply = delivery.offer(peer, &offer).await.unwrap();

    assert_eq!(
        reply.state, "completed",
        "NET-24: a dedup hit must report `completed` on the offer reply itself, \
         not force the caller onto the push/timeout path"
    );
    assert!(
        !reply.task_running,
        "nothing was spawned — there is no fetch task for a dedup hit"
    );
    let receipt = reply
        .receipt
        .expect("NET-24: a completed offer reply must carry the durable receipt");
    assert_eq!(receipt.content_hash, hex::encode(hash));
    // And it is the same receipt a later status() reports — the reply is not
    // a separate, weaker fact invented for this path.
    let polled = delivery
        .status(peer, &tuple_ref("epoch-current", "lease-net24", 7))
        .await
        .unwrap();
    assert_eq!(
        polled.receipt.map(|r| r.receipt_id),
        Some(receipt.receipt_id)
    );
    assert_eq!(receiver_blobs.local_bytes(hash).await.unwrap(), 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn offer_reply_is_active_when_a_real_fetch_must_run() {
    // NET-24 counterpart: the genuinely-async case must still answer "202 —
    // go wait". If this regressed to `completed` the caller would accept a
    // receipt for bytes that never moved.
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let payload = vec![7u8; 4 * 1024 * 1024];
    let source = root.path().join("net24-source.bin");
    std::fs::write(&source, &payload).unwrap();
    let hash = *blake3::hash(&payload).as_bytes();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db, receiver_blobs, root.path());
    let offer = request("epoch-current", "lease-net24-miss", hash, ticket);

    let reply = delivery
        .offer(provider_transport.node_id(), &offer)
        .await
        .unwrap();

    assert_eq!(
        reply.state, "active",
        "NET-24: content the library does not have must still be the async case"
    );
    assert!(
        reply.task_running,
        "spawn_fetch_task just registered this tuple, so the reply must say so"
    );
    assert!(
        reply.receipt.is_none(),
        "NET-24: an active reply must never carry a receipt — nothing completed yet"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn offer_still_fetches_when_content_is_not_yet_in_the_library() {
    // NET-20 regression guard: the presence check must not swallow the
    // normal "content genuinely missing" path — this is byte-for-byte the
    // pre-existing `verified_native_fetch_materializes_before_a_durable_receipt`
    // shape, just re-asserted here to pin it against the new short-circuit.
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let bytes = b"NET-20 genuine miss fixture";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs, root.path());
    let offer = request("epoch-current", "lease-current", hash, ticket);
    delivery
        .offer(provider_transport.node_id(), &offer)
        .await
        .unwrap();

    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        let reply = delivery
            .status(
                provider_transport.node_id(),
                &tuple_ref("epoch-current", "lease-current", 7),
            )
            .await
            .unwrap();
        if reply.state == "completed" {
            break;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "genuinely missing content must still be fetched and complete"
        );
        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    }
    assert!(
        db.get_asset(&hash).await.unwrap().is_some(),
        "a real fetch must still land the asset in the index"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn status_reports_active_with_no_task_running_before_any_fetch_starts() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let bytes = b"NET-06 status active fixture";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db, receiver_blobs, root.path());
    let offer = request("epoch-current", "lease-current", hash, ticket);
    delivery
        .offer(provider_transport.node_id(), &offer)
        .await
        .unwrap();

    // NET-06: offer() now triggers the background fetch itself, so for a
    // tiny payload it may already have completed by the time this polls —
    // the only thing this test still asserts is that `status` never lies
    // about a task still running once it has certainly stopped.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        let reply = delivery
            .status(
                provider_transport.node_id(),
                &tuple_ref("epoch-current", "lease-current", 7),
            )
            .await
            .unwrap();
        if reply.state == "completed" {
            assert!(
                !reply.task_running,
                "a completed grant must never report a running task"
            );
            break;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "offer-triggered background fetch for a tiny fixture did not complete within 5s"
        );
        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn status_reports_completed_with_the_durable_receipt() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let bytes = b"NET-06 status completed fixture";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db, receiver_blobs, root.path());
    let offer = request("epoch-current", "lease-current", hash, ticket);
    delivery
        .offer(provider_transport.node_id(), &offer)
        .await
        .unwrap();
    let receipt = common::await_receipt(&delivery, provider_transport.node_id(), &offer)
        .await
        .unwrap();

    let reply = delivery
        .status(
            provider_transport.node_id(),
            &tuple_ref("epoch-current", "lease-current", 7),
        )
        .await
        .unwrap();
    assert_eq!(reply.state, "completed");
    assert!(!reply.task_running);
    let got = reply
        .receipt
        .expect("completed status must carry a receipt");
    assert_eq!(got.receipt_id, receipt.receipt_id);
}

#[tokio::test(flavor = "multi_thread")]
async fn repeated_fetch_and_status_on_a_completed_grant_never_retouch_the_data_plane() {
    // NET-16 (split from NET-06): `status_reports_completed_with_the_durable_receipt`
    // proves a status() *reads* the receipt; nothing proved that repeated
    // calls are *pure* receipt reads. Cut the provider's endpoint dead right
    // after the one genuine completion, then call fetch()/status() again:
    // any defensive re-fetch or re-spawn would now hit a dead network, and
    // removing the completed short-circuit in fetch_inner() turns the repeat
    // fetch() into Err(Cancelled) — either way the case below goes red.
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let bytes = b"NET-16 zero-retransmit fixture";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db, receiver_blobs.clone(), root.path());
    let offer = request("epoch-current", "lease-current", hash, ticket);
    let peer = provider_transport.node_id();

    delivery.offer(peer, &offer).await.unwrap();
    let first = common::await_receipt(&delivery, peer, &offer)
        .await
        .unwrap();
    // The first fetch really did run the data plane — bytes landed locally.
    assert_eq!(
        receiver_blobs.local_bytes(hash).await.unwrap(),
        bytes.len() as u64,
        "the initial fetch must have pulled the content"
    );

    // Sever the data plane: the provider endpoint no longer accepts any
    // connection, so any later network attempt cannot silently succeed.
    provider_transport.close().await;

    for round in 1..=3 {
        let again = common::await_receipt(&delivery, peer, &offer)
            .await
            .unwrap_or_else(|error| {
                panic!("repeat fetch #{round} on a completed grant must replay the durable receipt, got {error:?}")
            });
        assert_eq!(
            again.receipt_id, first.receipt_id,
            "repeat fetch #{round} must return the same durable receipt"
        );
        let reply = delivery
            .status(peer, &tuple_ref("epoch-current", "lease-current", 7))
            .await
            .unwrap();
        assert_eq!(reply.state, "completed");
        assert!(
            !reply.task_running,
            "repeat fetch/status #{round} must never register a new fetch task",
        );
        assert_eq!(
            reply
                .receipt
                .expect("completed status must carry a receipt")
                .receipt_id,
            first.receipt_id
        );
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn status_reports_cancelled_after_cancel() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let bytes = b"NET-06 status cancelled fixture";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db, receiver_blobs, root.path());
    let offer = request("epoch-current", "lease-current", hash, ticket);
    delivery
        .offer(provider_transport.node_id(), &offer)
        .await
        .unwrap();
    delivery
        .cancel_by_tuple(provider_transport.node_id(), &common::tuple_of(&offer))
        .await
        .unwrap();

    let reply = delivery
        .status(
            provider_transport.node_id(),
            &tuple_ref("epoch-current", "lease-current", 7),
        )
        .await
        .unwrap();
    assert_eq!(reply.state, "cancelled");
}

/// NET-06 Android wiring gap: `CancellationRoundController` batch-cancels
/// items whose local one-shot provider ticket is already gone (a phone
/// that exhausted its retry budget discards `content_hash`/`provider`
/// before moving on). `cancel_tuple` must cancel using only the tuple
/// identity — no ticket/content_hash/provider round-trip required.
#[tokio::test(flavor = "multi_thread")]
async fn cancel_by_tuple_cancels_without_content_hash_or_provider() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let bytes = b"NET-06 cancel_tuple fixture";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db, receiver_blobs, root.path());
    let offer = request("epoch-current", "lease-current", hash, ticket);
    delivery
        .offer(provider_transport.node_id(), &offer)
        .await
        .unwrap();

    // The phone has already discarded `offer` (content_hash/provider) —
    // only the tuple identity survives. `cancel_tuple` must still work.
    delivery
        .cancel_by_tuple(
            provider_transport.node_id(),
            &tuple_ref("epoch-current", "lease-current", 7),
        )
        .await
        .unwrap();

    let reply = delivery
        .status(
            provider_transport.node_id(),
            &tuple_ref("epoch-current", "lease-current", 7),
        )
        .await
        .unwrap();
    assert_eq!(
        reply.state, "cancelled",
        "cancel_by_tuple must mark the grant cancelled, same terminal state as any cancel"
    );
}

/// Counterexample: a tuple with no matching grant (never offered, or a
/// stale lease_token from a superseded offer) must not be silently
/// accepted — it is `grant_not_found` (#1070).
#[tokio::test(flavor = "multi_thread")]
async fn cancel_by_tuple_rejects_an_unknown_tuple() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&provider_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db, receiver_blobs, root.path());

    let result = delivery
        .cancel_by_tuple(
            provider_transport.node_id(),
            &tuple_ref("epoch-current", "never-offered", 99),
        )
        .await;
    assert!(
        matches!(result, Err(DeliveryError::GrantNotFound)),
        "an unknown tuple must be rejected, not silently accepted as a no-op"
    );
}

/// #1027 counterexample: idempotency covers only a tuple that really exists and
/// has already ended. A tuple with no matching grant (never offered, or a stale
/// lease_token) is still `grant_not_found` for `suspend`, as for `cancel_tuple`.
#[tokio::test(flavor = "multi_thread")]
async fn suspend_rejects_an_unknown_tuple() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&provider_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db, receiver_blobs, root.path());

    let result = delivery
        .suspend(
            provider_transport.node_id(),
            &tuple_ref("epoch-current", "never-offered", 99),
        )
        .await;
    assert!(
        matches!(result, Err(DeliveryError::GrantNotFound)),
        "an unknown tuple must be rejected, not silently accepted as a no-op"
    );
}

/// (peer, queue_sequence, lease_token), never by content_hash alone — two
/// distinct devices independently holding a grant for the *same* content
/// (e.g. both backing up the same screenshot) must not let one device's
/// suspend abort the other device's unrelated in-flight transfer.
#[tokio::test(flavor = "multi_thread")]
async fn suspend_on_one_device_does_not_touch_another_devices_grant_for_the_same_hash() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let bytes = b"NET-06 cross-device isolation fixture";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );

    let device_a = transport::NodeId([0xAA; 32]);
    let device_b = transport::NodeId([0xBB; 32]);
    let db = Db::open_in_memory().await.unwrap();
    // #1117: a pairing id is globally unique, so each device gets its own.
    for (peer, name, id) in [
        (device_a, "phone-a", "epoch-a"),
        (device_b, "phone-b", "epoch-b"),
    ] {
        db.accept_pairing(
            &peer.0,
            name,
            &Pairing {
                id: id.into(),
                node_id: peer.0.to_vec(),
                role: Role::Member,
                paired_at: 1,
            },
        )
        .await
        .unwrap();
    }
    let delivery = FlowDelivery::new(db, receiver_blobs, root.path());

    let offer_a = request("epoch-a", "lease-a", hash, ticket.clone());
    let offer_b = request("epoch-b", "lease-b", hash, ticket);
    delivery.offer(device_a, &offer_a).await.unwrap();
    delivery.offer(device_b, &offer_b).await.unwrap();

    // Suspending device A's tuple must be a no-op for device B's grant: B
    // is untouched (still active, no interruption reported as an error).
    delivery
        .suspend(device_a, &tuple_ref("epoch-a", "lease-a", 7))
        .await
        .unwrap();
    let status_b = delivery
        .status(device_b, &tuple_ref("epoch-b", "lease-b", 7))
        .await
        .unwrap();
    assert_eq!(
        status_b.state, "active",
        "device B's independent grant for the same content hash must be unaffected by device A's suspend"
    );

    // Both fetches must still be able to complete independently.
    common::await_receipt(&delivery, device_a, &offer_a)
        .await
        .unwrap();
    common::await_receipt(&delivery, device_b, &offer_b)
        .await
        .unwrap();
}

/// Core NET-06 review fix #1 + suspend acceptance: interrupting the
/// in-progress native fetch task must actually stop it quickly (not wait
/// for the transfer to finish naturally), and must leave the grant `active`
/// so a later offer resumes from the partial instead of restarting —
/// contrasted with `cancel`, which marks the grant `cancelled` and lets the
/// partial fall out of GC protection. Uses the same kill/retry idiom as
/// `transport::tests::blobs_resume` (`abort()` racing a live transfer).
#[tokio::test(flavor = "multi_thread")]
async fn suspend_interrupts_an_in_progress_fetch_and_keeps_the_grant_active() {
    const PAYLOAD: usize = 24 * 1024 * 1024;
    let mut payload = Vec::with_capacity(PAYLOAD);
    let mut s: u64 = 0xC0FF_EE00_1234_5678;
    while payload.len() < PAYLOAD {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        payload.extend_from_slice(&s.to_le_bytes());
    }
    payload.truncate(PAYLOAD);

    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let source = root.path().join("source.bin");
    std::fs::write(&source, &payload).unwrap();
    let hash = *blake3::hash(&payload).as_bytes();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();
    let provider_node = provider_transport.node_id();

    let db = paired_db("epoch-current", provider_node).await;
    let offer = request("epoch-current", "lease-current", hash, ticket);
    let receiver_store = root.path().join("receiver-store");

    const KILL_THRESHOLD: u64 = 2 * 1024 * 1024;
    let mut suspended_mid_flight = false;
    for attempt in 0..8 {
        let _ = std::fs::remove_dir_all(&receiver_store);
        let receiver_transport =
            IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
                .await
                .unwrap();
        let receiver_blobs = Arc::new(
            Blobs::open(&receiver_transport, &receiver_store)
                .await
                .unwrap(),
        );
        let delivery = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path());
        delivery.offer(provider_node, &offer).await.unwrap();

        // Never poll the delivery here: a status poll would respawn the very
        // task this test is about to interrupt (NET-15).
        if !common::wait_mid_flight(&db, provider_node, &offer, &receiver_store, KILL_THRESHOLD)
            .await
        {
            eprintln!("attempt {attempt}: transfer outran the kill threshold, retrying");
            continue;
        }

        delivery
            .suspend(
                provider_node,
                &tuple_ref("epoch-current", "lease-current", 7),
            )
            .await
            .unwrap();

        // The interrupt is observed as "the task stopped moving bytes" within
        // 2 s; the grant itself must stay active (checked below).
        // #1084: suspend returns only once the fetch task has ended — no
        // byte-count sampling or wall-clock guess needed.
        assert!(
            !delivery
                .task_running(
                    provider_node,
                    &tuple_ref("epoch-current", "lease-current", 7)
                )
                .await
                .unwrap(),
            "suspend must not return before the interrupted fetch task has ended"
        );

        // The grant must still be active — suspend never touches durable
        // state — so status must NOT report cancelled/not_found. NET-15
        // changed what a status poll MEANS on an Active grant with no
        // running task: the poll itself respawns the delivery — a caller
        // polling this exact tuple is waiting on it, which is the same
        // resume fact a later `flow.offer` carries (grants are per-peer, so
        // one peer's pause can never be disturbed by another peer's poll).
        // The interrupt itself is asserted above via the fetch outcome and
        // the 2s bound; the registry is no longer a read-only observable.
        let status = delivery
            .status(
                provider_node,
                &tuple_ref("epoch-current", "lease-current", 7),
            )
            .await
            .unwrap();
        assert_eq!(
            status.state, "active",
            "suspend must leave the grant active, unlike cancel"
        );
        assert!(
            status.task_running,
            "NET-15: a status poll on the Active-but-interrupted grant respawns the delivery"
        );

        suspended_mid_flight = true;
        break;
    }
    assert!(
        suspended_mid_flight,
        "never managed to suspend mid-flight across 8 attempts — transfer kept outrunning the kill threshold"
    );
}

/// Suspend→resume: after an interrupted fetch, a fresh `flow.offer` +
/// status polling on the same tuple must complete using the partial bytes
/// already on disk (iroh-blobs' own resume, same guarantee `blobs_resume.rs`
/// validates), not restart the transfer from zero.
#[tokio::test(flavor = "multi_thread")]
async fn suspend_then_resume_completes_from_the_retained_partial() {
    const PAYLOAD: usize = 24 * 1024 * 1024;
    let mut payload = Vec::with_capacity(PAYLOAD);
    let mut s: u64 = 0xABCD_1234_9876_0001;
    while payload.len() < PAYLOAD {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        payload.extend_from_slice(&s.to_le_bytes());
    }
    payload.truncate(PAYLOAD);

    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let source = root.path().join("source.bin");
    std::fs::write(&source, &payload).unwrap();
    let hash = *blake3::hash(&payload).as_bytes();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();
    let provider_node = provider_transport.node_id();

    let db = paired_db("epoch-current", provider_node).await;
    let offer = request("epoch-current", "lease-current", hash, ticket);
    let receiver_store = root.path().join("receiver-store");

    const KILL_THRESHOLD: u64 = 2 * 1024 * 1024;
    let mut resumed_successfully = false;
    for attempt in 0..8 {
        let _ = std::fs::remove_dir_all(&receiver_store);
        let receiver_transport =
            IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
                .await
                .unwrap();
        let receiver_blobs = Arc::new(
            Blobs::open(&receiver_transport, &receiver_store)
                .await
                .unwrap(),
        );
        let delivery = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path());
        delivery.offer(provider_node, &offer).await.unwrap();

        // Never poll the delivery here: a status poll would respawn the very
        // task this test is about to interrupt (NET-15).
        if !common::wait_mid_flight(&db, provider_node, &offer, &receiver_store, KILL_THRESHOLD)
            .await
        {
            eprintln!("attempt {attempt}: transfer outran the kill threshold, retrying");
            continue;
        }

        delivery
            .suspend(
                provider_node,
                &tuple_ref("epoch-current", "lease-current", 7),
            )
            .await
            .unwrap();
        // #1084: suspend returns only once the fetch task has ended — no
        // byte-count sampling or wall-clock guess needed.
        assert!(
            !delivery
                .task_running(
                    provider_node,
                    &tuple_ref("epoch-current", "lease-current", 7)
                )
                .await
                .unwrap(),
            "suspend must not return before the interrupted fetch task has ended"
        );
        let partial_bytes_on_disk = receiver_blobs.local_bytes(hash).await.unwrap();
        assert!(
            partial_bytes_on_disk > 0 && partial_bytes_on_disk < PAYLOAD as u64,
            "expected a genuine partial on disk after suspend, got {partial_bytes_on_disk} of {PAYLOAD}"
        );

        // Fresh delivery handle (simulates the phone re-offering after a
        // "continue" tap) — resume must not restart from zero.
        let resume_delivery = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path());
        resume_delivery.offer(provider_node, &offer).await.unwrap();
        let receipt = common::await_receipt(&resume_delivery, provider_node, &offer)
            .await
            .expect("resume after suspend must complete, not restart-and-fail");
        assert_eq!(receipt.content_hash, hex::encode(hash));
        assert_eq!(
            receiver_blobs.local_bytes(hash).await.unwrap(),
            PAYLOAD as u64,
            "resumed transfer must end with the full byte count, not the partial"
        );

        resumed_successfully = true;
        break;
    }
    assert!(
        resumed_successfully,
        "never captured a genuine partial to resume from across 8 attempts"
    );
}

/// NET-15: a daemon restart must not orphan an Active delivery. A brand-new
/// `FlowDelivery` over the same durable db + retained blob store models the
/// process restart: the in-memory task registry is empty while the grant row
/// still says Active. The phone's only post-restart signal is its `flow.status`
/// poll — that poll must respawn the background fetch itself (no fresh offer)
/// and the respawned transfer must resume from the retained partial, not
/// restart from zero bytes. `suspend` here is only the in-process stand-in
/// for process death: it interrupts the task and, exactly like a restart,
/// leaves the durable grant Active with nothing running.
#[tokio::test(flavor = "multi_thread")]
async fn status_respawns_the_delivery_task_lost_to_a_daemon_restart() {
    const PAYLOAD: usize = 24 * 1024 * 1024;
    let mut payload = Vec::with_capacity(PAYLOAD);
    let mut s: u64 = 0x5EAF_00D1_2345_6789;
    while payload.len() < PAYLOAD {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        payload.extend_from_slice(&s.to_le_bytes());
    }
    payload.truncate(PAYLOAD);

    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let source = root.path().join("source.bin");
    std::fs::write(&source, &payload).unwrap();
    let hash = *blake3::hash(&payload).as_bytes();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();
    let provider_node = provider_transport.node_id();

    let db = paired_db("epoch-current", provider_node).await;
    let offer = request("epoch-current", "lease-current", hash, ticket);
    let receiver_store = root.path().join("receiver-store");

    const KILL_THRESHOLD: u64 = 2 * 1024 * 1024;
    let mut recovered = false;
    for attempt in 0..8 {
        let _ = std::fs::remove_dir_all(&receiver_store);
        let receiver_transport =
            IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
                .await
                .unwrap();
        let receiver_blobs = Arc::new(
            Blobs::open(&receiver_transport, &receiver_store)
                .await
                .unwrap(),
        );
        let delivery = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path());
        delivery.offer(provider_node, &offer).await.unwrap();

        // Never poll the delivery here: a status poll would respawn the very
        // task this test is about to interrupt (NET-15).
        if !common::wait_mid_flight(&db, provider_node, &offer, &receiver_store, KILL_THRESHOLD)
            .await
        {
            eprintln!("attempt {attempt}: transfer outran the kill threshold, retrying");
            continue;
        }

        // Stand-in for process death: interrupt the task, durable grant
        // stays Active, then drop the old handle entirely.
        delivery
            .suspend(
                provider_node,
                &tuple_ref("epoch-current", "lease-current", 7),
            )
            .await
            .unwrap();
        // #1084: suspend returns only once the fetch task has ended — no
        // byte-count sampling or wall-clock guess needed.
        assert!(
            !delivery
                .task_running(
                    provider_node,
                    &tuple_ref("epoch-current", "lease-current", 7)
                )
                .await
                .unwrap(),
            "suspend must not return before the interrupted fetch task has ended"
        );
        let partial = receiver_blobs.local_bytes(hash).await.unwrap();
        assert!(
            partial > 0 && partial < PAYLOAD as u64,
            "expected a genuine partial on disk before the restart, got {partial} of {PAYLOAD}"
        );
        drop(delivery);

        // The restarted daemon: fresh handle, same db + same retained store.
        let restarted = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path());
        let reply = restarted
            .status(
                provider_node,
                &tuple_ref("epoch-current", "lease-current", 7),
            )
            .await
            .unwrap();
        assert_eq!(
            reply.state, "active",
            "the grant must still be Active after restart"
        );
        assert!(
            reply.task_running,
            "NET-15: status() must respawn the delivery task lost to the restart \
             (grant Active, no task running)"
        );

        // No fresh offer happens — the waiting phone only polls status. The
        // delivery must converge to completed on the respawned task alone.
        let started = std::time::Instant::now();
        let receipt = loop {
            let reply = restarted
                .status(
                    provider_node,
                    &tuple_ref("epoch-current", "lease-current", 7),
                )
                .await
                .unwrap();
            match reply.state.as_str() {
                "completed" => break reply.receipt.expect("completed carries a receipt"),
                "active" => {}
                other => panic!("unexpected state while waiting for respawned delivery: {other}"),
            }
            assert!(
                started.elapsed() < std::time::Duration::from_secs(60),
                "respawned delivery did not converge to completed within 60s"
            );
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        };
        assert_eq!(receipt.content_hash, hex::encode(hash));
        assert_eq!(
            receiver_blobs.local_bytes(hash).await.unwrap(),
            PAYLOAD as u64,
            "respawned transfer must end with the full byte count, not the partial"
        );

        recovered = true;
        break;
    }
    assert!(
        recovered,
        "never captured a genuine partial to restart-recover from across 8 attempts"
    );
}

/// Contrast with suspend: `cancel` marks the grant `cancelled`, so its
/// partial is NOT GC-protected and gets reclaimed — the opposite of
/// suspend's "keep it for resume" contract. Reuses the periodic-GC harness
/// from `completed_flow_fetch_is_reclaimed_by_periodic_gc`.
#[tokio::test(flavor = "multi_thread")]
async fn cancel_after_interrupt_lets_the_partial_fall_out_of_gc_protection() {
    const PAYLOAD: usize = 24 * 1024 * 1024;
    let mut payload = Vec::with_capacity(PAYLOAD);
    let mut s: u64 = 0x5EAF_00D1_2345_6789;
    while payload.len() < PAYLOAD {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        payload.extend_from_slice(&s.to_le_bytes());
    }
    payload.truncate(PAYLOAD);

    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let source = root.path().join("source.bin");
    std::fs::write(&source, &payload).unwrap();
    let hash = *blake3::hash(&payload).as_bytes();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let ticket = provider_blobs.push(hash, &source).await.unwrap();
    let provider_node = provider_transport.node_id();

    let db = paired_db("epoch-current", provider_node).await;
    let callback_db = db.clone();
    let receiver_store = root.path().join("receiver-store");

    const KILL_THRESHOLD: u64 = 2 * 1024 * 1024;
    let mut cancelled_and_reclaimed = false;
    // #825：失败时要能说清是哪一种——GC 没跑（H1）、跑了但这份内容仍在保护名单里，
    // 或者 GC 跑了、没被保护却仍没删掉（H2 / H3）。保护名单回调是本测试自己的闭包，
    // 在这里计数。
    let gc_runs = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let gc_query_errors = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let gc_runs_protecting_it = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    for attempt in 0..8 {
        let _ = std::fs::remove_dir_all(&receiver_store);
        let receiver_transport =
            IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
                .await
                .unwrap();
        let gc_db = callback_db.clone();
        let (runs, errors, protecting) = (
            gc_runs.clone(),
            gc_query_errors.clone(),
            gc_runs_protecting_it.clone(),
        );
        let receiver_blobs = Arc::new(
            Blobs::open_with_periodic_gc(
                &receiver_transport,
                &receiver_store,
                std::time::Duration::from_millis(20),
                move || {
                    let db = gc_db.clone();
                    let (runs, errors, protecting) =
                        (runs.clone(), errors.clone(), protecting.clone());
                    Box::pin(async move {
                        runs.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                        let result = db.active_flow_content_hashes().await;
                        match &result {
                            Ok(set) if set.contains(&hash) => {
                                protecting.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                            }
                            Ok(_) => {}
                            Err(error) => errors.lock().unwrap().push(error.to_string()),
                        }
                        result.map_err(|error| {
                            transport::TransportError::Io(format!(
                                "query active Flow hashes for GC protection: {error}"
                            ))
                        })
                    })
                        as std::pin::Pin<
                            Box<
                                dyn std::future::Future<
                                        Output = transport::Result<
                                            std::collections::HashSet<[u8; 32]>,
                                        >,
                                    > + Send,
                            >,
                        >
                },
            )
            .await
            .unwrap(),
        );
        let offer = request("epoch-current", "lease-current", hash, ticket.clone());
        let delivery = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path());
        delivery.offer(provider_node, &offer).await.unwrap();

        let fetch_delivery = delivery.clone();
        let fetch_offer = offer.clone();
        let fetch = tokio::spawn(async move {
            common::await_receipt(&fetch_delivery, provider_node, &fetch_offer).await
        });

        let started = std::time::Instant::now();
        while !fetch.is_finished() && common::dir_bytes(&receiver_store) < KILL_THRESHOLD {
            assert!(started.elapsed() < std::time::Duration::from_secs(60));
            tokio::time::sleep(std::time::Duration::from_millis(2)).await;
        }
        if fetch.is_finished() {
            eprintln!("attempt {attempt}: transfer outran the kill threshold, retrying");
            continue;
        }

        delivery
            .cancel_by_tuple(provider_node, &common::tuple_of(&offer))
            .await
            .unwrap();
        let _ = tokio::time::timeout(std::time::Duration::from_secs(2), fetch).await;

        let status = delivery
            .status(
                provider_node,
                &tuple_ref("epoch-current", "lease-current", 7),
            )
            .await
            .unwrap();
        assert_eq!(
            status.state, "cancelled",
            "cancel must mark the grant cancelled, unlike suspend"
        );

        let (runs_at_cancel, protecting_at_cancel) = (
            gc_runs.load(std::sync::atomic::Ordering::SeqCst),
            gc_runs_protecting_it.load(std::sync::atomic::Ordering::SeqCst),
        );
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
        while receiver_blobs.local_bytes(hash).await.unwrap() != 0 {
            if std::time::Instant::now() >= deadline {
                let runs = gc_runs.load(std::sync::atomic::Ordering::SeqCst) - runs_at_cancel;
                let protecting = gc_runs_protecting_it.load(std::sync::atomic::Ordering::SeqCst)
                    - protecting_at_cancel;
                panic!(
                    "cancelled partial was not reclaimed by periodic GC within the window \
                     (#825 evidence: attempt={attempt}, local_bytes={}, GC runs since cancel={runs}, \
                     of which still listed it as protected={protecting}, active grant hashes now \
                     contain it={}, protected-hash query errors={:?})",
                    receiver_blobs.local_bytes(hash).await.unwrap(),
                    db.active_flow_content_hashes()
                        .await
                        .map(|set| set.contains(&hash))
                        .unwrap_or(false),
                    gc_query_errors.lock().unwrap(),
                );
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }

        cancelled_and_reclaimed = true;
        break;
    }
    assert!(
        cancelled_and_reclaimed,
        "never captured a genuine partial to cancel across 8 attempts"
    );
}

/// NET-17, race direction 1: a `cancel` whose durable write lands BEFORE
/// `complete_flow_grant` (the irreversible boundary) must converge the tuple
/// to `cancelled`. The ordering is proven by data, not by sleep: the kill
/// threshold guarantees the fetch is still in flight (receiver store holds
/// >= KILL_THRESHOLD but the task has not finished), and `complete_flow_grant`
/// strictly follows the fetch inside `run_fetch_body` — so at the moment
/// `cancel` executes, the boundary provably has not been crossed. The same
/// test then drives the OPPOSITE order on a second item (complete first,
/// cancel after) and asserts the late cancel loses — each NET-17 test
/// exercises both directions of the race for real.
#[tokio::test(flavor = "multi_thread")]
async fn cancel_before_complete_flow_grant_converges_to_cancelled() {
    const PAYLOAD: usize = 24 * 1024 * 1024;
    let mut payload = Vec::with_capacity(PAYLOAD);
    let mut s: u64 = 0xCAFE_17A1_0000_0001;
    while payload.len() < PAYLOAD {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        payload.extend_from_slice(&s.to_le_bytes());
    }
    payload.truncate(PAYLOAD);

    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let source = root.path().join("source-x.bin");
    std::fs::write(&source, &payload).unwrap();
    let hash_x = *blake3::hash(&payload).as_bytes();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let ticket_x = provider_blobs.push(hash_x, &source).await.unwrap();
    // Second, small item drives the opposite (complete-first) order below.
    let bytes_y = b"net-17 complete-first fixture";
    let source_y = root.path().join("source-y.jpg");
    std::fs::write(&source_y, bytes_y).unwrap();
    let hash_y = *blake3::hash(bytes_y).as_bytes();
    let ticket_y = provider_blobs.push(hash_y, &source_y).await.unwrap();
    let provider_node = provider_transport.node_id();

    let db = paired_db("epoch-current", provider_node).await;
    let offer_x = request("epoch-current", "lease-x", hash_x, ticket_x);
    let receiver_store = root.path().join("receiver-store");

    const KILL_THRESHOLD: u64 = 2 * 1024 * 1024;
    let mut cancelled_before_the_boundary = false;
    let mut raced_delivery: Option<FlowDelivery> = None;
    for attempt in 0..8 {
        let _ = std::fs::remove_dir_all(&receiver_store);
        let receiver_transport =
            IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
                .await
                .unwrap();
        let receiver_blobs = Arc::new(
            Blobs::open(&receiver_transport, &receiver_store)
                .await
                .unwrap(),
        );
        let delivery = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path());
        delivery.offer(provider_node, &offer_x).await.unwrap();

        let fetch_delivery = delivery.clone();
        let fetch_offer = offer_x.clone();
        let fetch = tokio::spawn(async move {
            common::await_receipt(&fetch_delivery, provider_node, &fetch_offer).await
        });

        let started = std::time::Instant::now();
        while !fetch.is_finished() && common::dir_bytes(&receiver_store) < KILL_THRESHOLD {
            assert!(
                started.elapsed() < std::time::Duration::from_secs(60),
                "fetch moved no bytes toward the kill threshold in 60s"
            );
            tokio::time::sleep(std::time::Duration::from_millis(2)).await;
        }
        if fetch.is_finished() {
            eprintln!("attempt {attempt}: transfer outran the kill threshold, retrying");
            continue;
        }
        // Still in flight => complete_flow_grant provably not executed =>
        // this cancel is deterministically FIRST across the boundary.
        delivery
            .cancel_by_tuple(provider_node, &common::tuple_of(&offer_x))
            .await
            .unwrap();

        let outcome = tokio::time::timeout(std::time::Duration::from_secs(2), fetch)
            .await
            .expect("a cancelled fetch task must settle within 2s")
            .expect("the spawned test task itself must not panic/be cancelled");
        assert!(
            matches!(outcome, Err(DeliveryError::Cancelled)),
            "a fetch whose grant was cancelled before the boundary must resolve as Cancelled, got: {outcome:?}"
        );

        let status = delivery
            .status(provider_node, &tuple_ref("epoch-current", "lease-x", 7))
            .await
            .unwrap();
        assert_eq!(
            status.state, "cancelled",
            "cancel before the irreversible boundary must converge the tuple to cancelled"
        );
        assert!(
            db.flow_receipt(provider_node.0.as_slice(), "epoch-current", 7)
                .await
                .unwrap()
                .is_none(),
            "a cancelled tuple must not carry a completion receipt"
        );
        // The terminal state is final: neither a repeat cancel nor a late
        // suspend may move it (both require the grant to still be active).
        // #1027: a late suspend / cancel_tuple is idempotent — the goal (this
        // tuple stops) is already reached, so it answers Ok and moves nothing.
        delivery
            .suspend(provider_node, &tuple_ref("epoch-current", "lease-x", 7))
            .await
            .expect("a late suspend on the cancelled tuple is an idempotent no-op");
        delivery
            .cancel_by_tuple(provider_node, &tuple_ref("epoch-current", "lease-x", 7))
            .await
            .expect("a repeat cancel_tuple on the cancelled tuple is an idempotent no-op");
        let after = delivery
            .status(provider_node, &tuple_ref("epoch-current", "lease-x", 7))
            .await
            .unwrap();
        assert_eq!(
            after.state, "cancelled",
            "the idempotent no-ops must not move the cancelled tuple"
        );

        cancelled_before_the_boundary = true;
        raced_delivery = Some(delivery);
        break;
    }
    assert!(
        cancelled_before_the_boundary,
        "never captured a mid-flight cancel across 8 attempts"
    );

    // Opposite order, same test: the second item crosses the boundary FIRST
    // (fetch runs to completion — `fetch` only returns after the durable
    // completed state is observable), then the late cancel/suspend must lose.
    let delivery = raced_delivery.expect("the raced delivery must be in scope");
    let offer_y = FlowFetchRequest {
        queue_sequence: 8,
        lease_token: "lease-y".into(),
        content_hash: hex::encode(hash_y),
        provider: ticket_y,
        ..request("epoch-current", "lease-y", hash_y, String::new())
    };
    delivery.offer(provider_node, &offer_y).await.unwrap();
    let receipt = common::await_receipt(&delivery, provider_node, &offer_y)
        .await
        .expect("the second item must complete normally");
    assert_eq!(receipt.queue_sequence, 8);

    // #1027: suspend / cancel_tuple after completion answer Ok (idempotent)
    // and must not flip the completed tuple — asserted by the status below.
    delivery
        .suspend(provider_node, &tuple_ref("epoch-current", "lease-y", 8))
        .await
        .expect("a suspend landing AFTER complete_flow_grant is an idempotent no-op");
    delivery
        .cancel_by_tuple(provider_node, &tuple_ref("epoch-current", "lease-y", 8))
        .await
        .expect("a cancel_tuple landing AFTER complete_flow_grant is an idempotent no-op");
    let status = delivery
        .status(provider_node, &tuple_ref("epoch-current", "lease-y", 8))
        .await
        .unwrap();
    assert_eq!(
        status.state, "completed",
        "complete_flow_grant went first, so the tuple stays completed no matter what arrives late"
    );
    assert_eq!(
        status
            .receipt
            .as_ref()
            .map(|receipt| receipt.receipt_id.as_str()),
        Some(receipt.receipt_id.as_str()),
        "the durable receipt must survive the late cancel/suspend"
    );
}

/// NET-17, race direction 2: once `complete_flow_grant` has executed, a late
/// `cancel` must lose (`suspend` / `cancel_tuple` answer Ok as idempotent
/// no-ops, #1027) and the tuple stays `completed` with its
/// receipt ("bytes were not wasted — the photo really is backed up"). The
/// ordering is proven by observation, not sleep: `fetch` returns only after
/// the durable completed state is readable. The same test then drives the
/// OPPOSITE order (mid-flight cancel before the boundary) on a second item
/// and asserts it converges to `cancelled` — mirroring
/// `cancel_before_complete_flow_grant_converges_to_cancelled` so both NET-17
/// tests cover both directions of the race.
#[tokio::test(flavor = "multi_thread")]
async fn complete_flow_grant_before_cancel_converges_to_completed() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    // Small item drives the complete-first direction.
    let bytes_y = b"net-17 complete-first fixture";
    let source_y = root.path().join("source-y.jpg");
    std::fs::write(&source_y, bytes_y).unwrap();
    let hash_y = *blake3::hash(bytes_y).as_bytes();
    let ticket_y = provider_blobs.push(hash_y, &source_y).await.unwrap();
    // Big item drives the opposite (cancel-first) direction below.
    const PAYLOAD: usize = 24 * 1024 * 1024;
    let mut payload = Vec::with_capacity(PAYLOAD);
    let mut s: u64 = 0xCAFE_17B2_0000_0001;
    while payload.len() < PAYLOAD {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        payload.extend_from_slice(&s.to_le_bytes());
    }
    payload.truncate(PAYLOAD);
    let source_x = root.path().join("source-x.bin");
    std::fs::write(&source_x, &payload).unwrap();
    let hash_x = *blake3::hash(&payload).as_bytes();
    let ticket_x = provider_blobs.push(hash_x, &source_x).await.unwrap();
    let provider_node = provider_transport.node_id();

    let db = paired_db("epoch-current", provider_node).await;
    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs, root.path());

    // Direction 2 first: the boundary is crossed before the phone's cancel
    // is even sent — complete_flow_grant provably executed because `fetch`
    // returns the durable receipt.
    let offer_y = FlowFetchRequest {
        queue_sequence: 8,
        lease_token: "lease-y".into(),
        content_hash: hex::encode(hash_y),
        provider: ticket_y,
        ..request("epoch-current", "lease-y", hash_y, String::new())
    };
    delivery.offer(provider_node, &offer_y).await.unwrap();
    let receipt = common::await_receipt(&delivery, provider_node, &offer_y)
        .await
        .expect("the small item must complete normally");
    assert_eq!(receipt.queue_sequence, 8);

    // #1027: the late suspend / cancel_tuple answer Ok (idempotent) without
    // touching the completed tuple — the status below stays `completed`.
    delivery
        .suspend(provider_node, &tuple_ref("epoch-current", "lease-y", 8))
        .await
        .expect("the late suspend is an idempotent no-op");
    delivery
        .cancel_by_tuple(provider_node, &tuple_ref("epoch-current", "lease-y", 8))
        .await
        .expect("the late cancel_tuple is an idempotent no-op");
    let status = delivery
        .status(provider_node, &tuple_ref("epoch-current", "lease-y", 8))
        .await
        .unwrap();
    assert_eq!(
        status.state, "completed",
        "the terminal state after the boundary is completed and must be deterministic"
    );
    assert_eq!(
        status
            .receipt
            .as_ref()
            .map(|receipt| receipt.receipt_id.as_str()),
        Some(receipt.receipt_id.as_str()),
        "the durable receipt must survive the late cancel/suspend"
    );

    // Opposite order, same test: the big item is cancelled while provably
    // still in flight (same kill-threshold idiom as the NET-06/NET-15 race
    // tests) — cancel crosses the boundary FIRST and the tuple must
    // converge to cancelled.
    let offer_x = request("epoch-current", "lease-x", hash_x, ticket_x);
    let receiver_store = root.path().join("receiver-store");
    const KILL_THRESHOLD: u64 = 2 * 1024 * 1024;
    let mut cancelled_before_the_boundary = false;
    for attempt in 0..8 {
        let _ = std::fs::remove_dir_all(&receiver_store);
        let receiver_transport =
            IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
                .await
                .unwrap();
        let receiver_blobs = Arc::new(
            Blobs::open(&receiver_transport, &receiver_store)
                .await
                .unwrap(),
        );
        let attempt_delivery = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path());
        attempt_delivery
            .offer(provider_node, &offer_x)
            .await
            .unwrap();

        let fetch_delivery = attempt_delivery.clone();
        let fetch_offer = offer_x.clone();
        let fetch = tokio::spawn(async move {
            common::await_receipt(&fetch_delivery, provider_node, &fetch_offer).await
        });

        let started = std::time::Instant::now();
        while !fetch.is_finished() && common::dir_bytes(&receiver_store) < KILL_THRESHOLD {
            assert!(
                started.elapsed() < std::time::Duration::from_secs(60),
                "fetch moved no bytes toward the kill threshold in 60s"
            );
            tokio::time::sleep(std::time::Duration::from_millis(2)).await;
        }
        if fetch.is_finished() {
            eprintln!("attempt {attempt}: transfer outran the kill threshold, retrying");
            continue;
        }
        // Still in flight => complete_flow_grant provably not executed =>
        // this cancel is deterministically FIRST across the boundary.
        attempt_delivery
            .cancel_by_tuple(provider_node, &common::tuple_of(&offer_x))
            .await
            .unwrap();

        let outcome = tokio::time::timeout(std::time::Duration::from_secs(2), fetch)
            .await
            .expect("a cancelled fetch task must settle within 2s")
            .expect("the spawned test task itself must not panic/be cancelled");
        assert!(
            matches!(outcome, Err(DeliveryError::Cancelled)),
            "a fetch whose grant was cancelled before the boundary must resolve as Cancelled, got: {outcome:?}"
        );

        let status = attempt_delivery
            .status(provider_node, &tuple_ref("epoch-current", "lease-x", 7))
            .await
            .unwrap();
        assert_eq!(
            status.state, "cancelled",
            "cancel before the irreversible boundary must converge the tuple to cancelled"
        );
        assert!(
            db.flow_receipt(provider_node.0.as_slice(), "epoch-current", 7)
                .await
                .unwrap()
                .is_none(),
            "a cancelled tuple must not carry a completion receipt"
        );

        cancelled_before_the_boundary = true;
        break;
    }
    assert!(
        cancelled_before_the_boundary,
        "never captured a mid-flight cancel across 8 attempts"
    );
}

/// NET-29 (#467) capture 1 RED→GREEN: the provider accepts the blobs
/// connection but never answers the request (its transport holds the
/// connection with no blobs handler attached) — the daemon's fetch sent its
/// request and then waited forever, while the phone kept polling `active`.
/// With no payload byte inside the stall limit the fetch must fail, push
/// `flow.failed` with `fetch_failed` (a path failure on the phone, which then
/// serves and offers again), and stop running, so the next offer / status
/// poll starts a fresh attempt.
#[tokio::test(flavor = "multi_thread")]
async fn a_fetch_that_receives_no_bytes_fails_within_the_stall_limit_and_pushes_flow_failed() {
    use transport::Transport;

    const STALL: std::time::Duration = std::time::Duration::from_millis(500);
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    let bytes = b"NET-29 silent provider fixture";
    let source = root.path().join("source.jpg");
    std::fs::write(&source, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    // A ticket for content the provider has — its blobs handler accepts the
    // connection and holds the gate pending forever without answering the
    // request, simulating a silent stalled provider (#2475 actively closes
    // ALPN_BLOBS connections when no blobs handler is attached).
    let ticket = provider_blobs.push(hash, &source).await.unwrap();
    let silent_gate: transport::PeerGate = Arc::new(|_| Box::pin(std::future::pending::<bool>()));
    provider_blobs.attach_to_listener(silent_gate);
    let _silent_listener = provider_transport.listen().await;
    let provider_node = provider_transport.node_id();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-current", provider_node).await;
    let (event_bus, mut event_rx) = events::bus();
    let delivery = FlowDelivery::new(db, receiver_blobs, root.path())
        .with_events_and_window(event_bus, std::time::Duration::from_millis(20))
        .with_fetch_byte_stall(STALL);
    let offer = request("epoch-current", "lease-current", hash, ticket);

    let started = std::time::Instant::now();
    let reply = delivery.offer(provider_node, &offer).await.unwrap();
    assert_eq!(reply.state, "active");
    let failed = tokio::time::timeout(std::time::Duration::from_secs(10), async {
        loop {
            let event = event_rx.recv().await.unwrap();
            if event["event"].as_str() == Some(events::FLOW_FAILED) {
                return event;
            }
        }
    })
    .await
    .expect("a fetch with no byte progress must fail and push flow.failed, not hang");
    let took = started.elapsed();
    assert!(took >= STALL, "failed before the stall limit: {took:?}");
    assert_eq!(failed["data"]["reason"].as_str(), Some("fetch_failed"));
    assert_eq!(failed["data"]["queue_sequence"].as_u64(), Some(7));
    assert_eq!(
        failed["data"]["lease_token"].as_str(),
        Some("lease-current")
    );

    // The grant stays active (a path failure is resumable), and the stalled
    // task is gone: the next offer starts a fresh fetch task.
    let again = delivery.offer(provider_node, &offer).await.unwrap();
    assert_eq!(again.state, "active");
    assert!(
        again.task_running,
        "a re-offer after the stall starts a new attempt"
    );
}

/// #1272: the desktop records how each item came to be sent — `picked` when the phone says the
/// user picked it in the system photo picker, `auto` when it says nothing (an old phone, or the
/// backup rule). Counter-proof: drop `source` from `checked_request` (always auto) → the picked
/// assertion fails.
#[tokio::test(flavor = "multi_thread")]
async fn offer_records_the_item_source_the_phone_reported() {
    let root = tempdir().unwrap();
    let peer = transport::NodeId([0x66; 32]);
    let db = paired_db("epoch-current", peer).await;
    let transport = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
        .await
        .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs, root.path());
    let provider = transport.local_addr().to_string();

    let mut picked = request(
        "epoch-current",
        "lease-picked",
        [0x11; 32],
        provider.clone(),
    );
    picked.queue_sequence = 8;
    picked.source = proto::FlowItemSource::Picked;
    // An old phone's offer: no `source` key at all on the wire.
    let mut old_wire =
        serde_json::to_value(request("epoch-current", "lease-old", [0x22; 32], provider)).unwrap();
    old_wire.as_object_mut().unwrap().remove("source");
    let old: FlowFetchRequest = serde_json::from_value(old_wire).unwrap();

    delivery.offer(peer, &picked).await.unwrap();
    delivery.offer(peer, &old).await.unwrap();

    let source = |seq| {
        let db = db.clone();
        async move {
            db.flow_grant(&peer.0, "epoch-current", seq)
                .await
                .unwrap()
                .expect("offer persisted a grant")
                .source
        }
    };
    assert_eq!(source(8).await, "picked");
    assert_eq!(source(7).await, "auto");
}

/// #2149：第二台已配对设备对库中已有 `hash` 发起 `flow.offer`（命中 NET-20 `complete_without_fetch`
/// 免拉取快路）时，必须将该设备及 `source_kind` 补记进 `asset_source`，同时 `originals/` 严格维持
/// 唯一 1 份普通文件（不写第二份、不建硬链接或软链接）。
/// 反证：去掉 `complete_without_fetch` 中的 `record_duplicate_source` 调用，`sources` 不含 `peer_b`，断言红。
#[tokio::test(flavor = "multi_thread")]
async fn second_device_dedup_offer_records_asset_source_without_creating_second_file_or_links() {
    let root = tempdir().unwrap();
    let peer_a = transport::NodeId([0x61; 32]);
    let peer_b = transport::NodeId([0x62; 32]);
    let db = Db::open_in_memory().await.unwrap();
    for (peer, name, id) in [(peer_a, "phone-a", "pair-a"), (peer_b, "phone-b", "pair-b")] {
        db.accept_pairing(
            &peer.0,
            name,
            &Pairing {
                id: id.into(),
                node_id: peer.0.to_vec(),
                role: Role::Member,
                paired_at: 1,
            },
        )
        .await
        .unwrap();
    }

    let bytes = b"M1-1 cross-device dedup source attribution";
    let hash = *blake3::hash(bytes).as_bytes();
    std::fs::create_dir_all(root.path().join("originals")).unwrap();
    let rel_path = "originals/device_a_primary.jpg".to_string();
    let primary_path = root.path().join(&rel_path);
    std::fs::write(&primary_path, bytes).unwrap();
    db.insert_asset(&Asset {
        hash: hash.to_vec(),
        rel_path: rel_path.clone(),
        media_type: "image/jpeg".into(),
        bytes: bytes.len() as i64,
        taken_at: Some(1_730_000_000_000),
        width: Some(100),
        height: Some(100),
        src_device: peer_a.0.to_vec(),
        added_at: 10,
        thumb_state: 0,
        duration_ms: None,
        thumbhash: None,
        meta_state: 0,
    })
    .await
    .unwrap();
    db.upsert_asset_source(&storage::AssetSource {
        hash: hash.to_vec(),
        rel_path: rel_path.clone(),
        src_device: peer_a.0.to_vec(),
        file_name: "IMG_A.JPG".into(),
        source_kind: "library".into(),
        source_album: None,
        added_at: 10,
    })
    .await
    .unwrap();

    let transport = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
        .await
        .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs, root.path());

    let mut offer_b = request(
        "pair-b",
        "lease-b-dedup",
        hash,
        transport.local_addr().to_string(),
    );
    offer_b.file_name = "IMG_B_PICKED.JPG".into();
    offer_b.source = proto::FlowItemSource::Picked;

    let reply = delivery.offer(peer_b, &offer_b).await.unwrap();
    assert_eq!(reply.state, "completed");

    let sources = db.list_asset_sources(&hash).await.unwrap();
    assert_eq!(
        sources.len(),
        2,
        "手机 A 与手机 B 都必须在 asset_source 留痕"
    );
    let b_row = sources
        .iter()
        .find(|s| s.src_device == peer_b.0)
        .expect("去重快路必须补记手机 B 的来源");
    assert_eq!(b_row.rel_path, rel_path);
    assert_eq!(b_row.file_name, "IMG_B_PICKED.JPG");
    assert_eq!(b_row.source_kind, "picked");

    let entries: Vec<_> = std::fs::read_dir(root.path().join("originals"))
        .unwrap()
        .flatten()
        .collect();
    assert_eq!(entries.len(), 1, "严禁写第二份原图或建链接目录");
    let meta = std::fs::symlink_metadata(&primary_path).unwrap();
    assert!(meta.file_type().is_file() && !meta.file_type().is_symlink());
}

#[tokio::test(flavor = "multi_thread")]
async fn flow_offer_propagates_source_album_into_source_albums_for_fresh_and_duplicate_paths() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let provider_blobs = Arc::new(provider_blobs);
    let source = root.path().join("source.jpg");
    std::fs::write(&source, b"source album propagation fixture 2188").unwrap();
    let hash = *blake3::hash(b"source album propagation fixture 2188").as_bytes();
    provider_blobs.import(hash, &source).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-2188", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path());
    let ticket = provider_transport.local_addr().to_string();

    let mut req = request("epoch-2188", "lease-2188", hash, ticket.clone());
    req.source_album = Some("Camera".into());
    delivery
        .offer(provider_transport.node_id(), &req)
        .await
        .unwrap();

    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        let reply = delivery
            .status(
                provider_transport.node_id(),
                &tuple_ref("epoch-2188", "lease-2188", 7),
            )
            .await
            .unwrap();
        if reply.state == "completed" {
            break;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "flow offer with source_album never completed"
        );
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }

    let (_, albums) = db.list_albums_with_counts().await.unwrap();
    let source_albums: Vec<_> = albums
        .iter()
        .filter(|a| a.album.kind == storage::AlbumKind::Source)
        .collect();
    assert_eq!(
        source_albums.len(),
        1,
        "flow.offer carrying source_album must create a kind='source' album"
    );
    assert_eq!(source_albums[0].album.name, "Camera");
    assert_eq!(source_albums[0].item_count, 1);

    let mut dup_req = request("epoch-2188", "lease-2188-dup", hash, ticket);
    dup_req.queue_sequence = 8;
    dup_req.source_album = Some("Screenshots".into());
    let dup_reply = delivery
        .offer(provider_transport.node_id(), &dup_req)
        .await
        .unwrap();
    assert_eq!(dup_reply.state, "completed");

    let (_, albums_after_dup) = db.list_albums_with_counts().await.unwrap();
    let names: Vec<_> = albums_after_dup
        .iter()
        .filter(|a| a.album.kind == storage::AlbumKind::Source)
        .map(|a| a.album.name.as_str())
        .collect();
    assert!(
        names.contains(&"Camera") && names.contains(&"Screenshots"),
        "duplicate fast-path must also propagate source_album; got {names:?}"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn flow_offer_companion_live_photo_pairs_fresh_and_dedup_hit_without_duplicate_file() {
    let root = tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let provider_blobs = Arc::new(provider_blobs);

    let still_a = root.path().join("IMG_2264_A.HEIC");
    let still_b = root.path().join("IMG_2264_B.HEIC");
    let mov_src = root.path().join("IMG_2264_A.MOV");
    let still_a_bytes = b"live-photo-primary-still-a-2264";
    let still_b_bytes = b"live-photo-primary-still-b-2264";
    let mov_bytes = b"\x00\x00\x00\x14ftypqt  live-photo-companion-mov-2264";
    std::fs::write(&still_a, still_a_bytes).unwrap();
    std::fs::write(&still_b, still_b_bytes).unwrap();
    std::fs::write(&mov_src, mov_bytes).unwrap();

    let hash_still_a = *blake3::hash(still_a_bytes).as_bytes();
    let hash_still_b = *blake3::hash(still_b_bytes).as_bytes();
    let hash_mov = *blake3::hash(mov_bytes).as_bytes();
    provider_blobs.import(hash_still_a, &still_a).await.unwrap();
    provider_blobs.import(hash_still_b, &still_b).await.unwrap();
    provider_blobs.import(hash_mov, &mov_src).await.unwrap();

    let receiver_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs = Arc::new(
        Blobs::open(&receiver_transport, &root.path().join("receiver-store"))
            .await
            .unwrap(),
    );
    let db = paired_db("epoch-2264", provider_transport.node_id()).await;
    let delivery = FlowDelivery::new(db.clone(), receiver_blobs.clone(), root.path());
    let ticket = provider_transport.local_addr().to_string();

    async fn wait_complete(
        delivery: &FlowDelivery,
        peer: transport::NodeId,
        lease: &str,
        seq: u64,
    ) {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        loop {
            let reply = delivery
                .status(peer, &tuple_ref("epoch-2264", lease, seq))
                .await
                .unwrap();
            if reply.state == "completed" {
                return;
            }
            assert!(
                std::time::Instant::now() < deadline,
                "flow offer seq={seq} never completed"
            );
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    }

    // 1. 先上传主静图 A
    let mut req_a = request("epoch-2264", "lease-a", hash_still_a, ticket.clone());
    req_a.queue_sequence = 101;
    req_a.file_name = "IMG_2264_A.HEIC".into();
    req_a.media_type = "image/heic".into();
    delivery
        .offer(provider_transport.node_id(), &req_a)
        .await
        .unwrap();
    wait_complete(&delivery, provider_transport.node_id(), "lease-a", 101).await;

    // 2. 紧跟上传配对 MOV（显式携带 pair_role / pair_kind / pair_primary_hash，独立高段 queue_sequence）
    let mut req_mov_a = request("epoch-2264", "companion-1", hash_mov, ticket.clone());
    req_mov_a.queue_sequence = (1u64 << 46) + 1;
    req_mov_a.file_name = "COMPANION_DIFFERENT_STEM.MOV".into();
    req_mov_a.media_type = "video/quicktime".into();
    req_mov_a.pair_role = Some("companion".into());
    req_mov_a.pair_kind = Some("live_photo".into());
    req_mov_a.pair_primary_hash = Some(blake3::Hash::from_bytes(hash_still_a).to_hex().to_string());
    delivery
        .offer(provider_transport.node_id(), &req_mov_a)
        .await
        .unwrap();
    wait_complete(
        &delivery,
        provider_transport.node_id(),
        "companion-1",
        (1u64 << 46) + 1,
    )
    .await;

    let pair_a = db
        .get_pair_by_primary(&hash_still_a)
        .await
        .unwrap()
        .expect("fresh companion flow.offer must persist asset_pair");
    assert_eq!(pair_a.companion_hash, hash_mov);
    assert_eq!(pair_a.pair_kind, storage::PairKind::LivePhoto);

    // 3. 再上传主静图 B，然后以相同 MOV 字节走去重快路：必须单次 offer 即完成、幂等写 asset_pair 且不写第二份 MOV 文件。
    let mut req_b = request("epoch-2264", "lease-b", hash_still_b, ticket.clone());
    req_b.queue_sequence = 102;
    req_b.file_name = "IMG_2264_B.HEIC".into();
    req_b.media_type = "image/heic".into();
    delivery
        .offer(provider_transport.node_id(), &req_b)
        .await
        .unwrap();
    wait_complete(&delivery, provider_transport.node_id(), "lease-b", 102).await;

    let mut req_mov_b = request("epoch-2264", "companion-2", hash_mov, ticket);
    req_mov_b.queue_sequence = (1u64 << 46) + 2;
    req_mov_b.file_name = "IMG_2264_B.MOV".into();
    req_mov_b.media_type = "video/quicktime".into();
    req_mov_b.pair_role = Some("companion".into());
    req_mov_b.pair_kind = Some("live_photo".into());
    req_mov_b.pair_primary_hash = Some(blake3::Hash::from_bytes(hash_still_b).to_hex().to_string());
    let dup_reply = delivery
        .offer(provider_transport.node_id(), &req_mov_b)
        .await
        .unwrap();
    assert_eq!(
        dup_reply.state, "completed",
        "duplicate companion MOV must resolve immediately without re-fetching"
    );

    let pair_b = db
        .get_pair_by_primary(&hash_still_b)
        .await
        .unwrap()
        .expect("dedup companion flow.offer must idempotently write asset_pair");
    assert_eq!(pair_b.companion_hash, hash_mov);
    assert_eq!(pair_b.pair_kind, storage::PairKind::LivePhoto);

    // 统计 originals/ 下所有物理文件：只能有 2 张静图 + 1 份 MOV（共 3 份，严格 1x 占盘）。
    fn count_files(dir: &std::path::Path) -> usize {
        let mut n = 0;
        for entry in std::fs::read_dir(dir).unwrap().flatten() {
            let p = entry.path();
            if p.is_dir() {
                n += count_files(&p);
            } else {
                n += 1;
            }
        }
        n
    }
    assert_eq!(
        count_files(&root.path().join("originals")),
        3,
        "companion MOV dedup hit must not write a second MOV copy on disk"
    );
}

/// #2264：daemon 重启恢复回归测试（`COMPANION_DIFFERENT_STEM.MOV`）。
/// 持久化 active `FlowGrant`（含 `pair_role` / `pair_kind` / `pair_primary_hash`）后重启 `FlowDelivery`，
/// 通过 `status()` 走 `resume_request(&grant)` 拉取并入库，验证不依赖文件名词干也能恢复 `asset_pair`。
#[tokio::test(flavor = "multi_thread")]
async fn companion_flow_grant_persists_pair_fields_and_recovers_pairing_after_daemon_restart() {
    let root = tempfile::tempdir().unwrap();
    let provider_transport =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let mut provider_blobs = Blobs::open(&provider_transport, &root.path().join("provider-store"))
        .await
        .unwrap();
    provider_blobs.serve();
    let provider_blobs = Arc::new(provider_blobs);

    let still_bytes = {
        let mut buf = Vec::new();
        let img = image::RgbImage::from_pixel(4, 4, image::Rgb([11, 22, 33]));
        image::DynamicImage::ImageRgb8(img)
            .write_to(
                &mut std::io::Cursor::new(&mut buf),
                image::ImageFormat::Jpeg,
            )
            .unwrap();
        buf
    };
    let mov_bytes = b"\x00\x00\x00\x14ftypqt  MOV_RESTART_BODY".to_vec();

    let still_src = root.path().join("IMG_PRIMARY_999.JPG");
    let mov_src = root.path().join("COMPANION_DIFFERENT_STEM.MOV");
    std::fs::write(&still_src, &still_bytes).unwrap();
    std::fs::write(&mov_src, &mov_bytes).unwrap();
    let hash_still = *blake3::hash(&still_bytes).as_bytes();
    let hash_mov = *blake3::hash(&mov_bytes).as_bytes();
    provider_blobs.import(hash_still, &still_src).await.unwrap();
    provider_blobs.import(hash_mov, &mov_src).await.unwrap();
    let db = paired_db("epoch-2264-restart", provider_transport.node_id()).await;
    let ticket_still = provider_transport.local_addr().to_string();
    let ticket_mov = ticket_still.clone();

    // 第一阶段（重启前）：主图完成入库；companion 的 active FlowGrant 已落盘（模拟拉取前崩溃）。
    let receiver_transport_1 =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs_1 = Arc::new(
        Blobs::open(&receiver_transport_1, &root.path().join("receiver-store-1"))
            .await
            .unwrap(),
    );
    let delivery_1 = FlowDelivery::new(db.clone(), receiver_blobs_1, root.path());

    let mut req_still = request(
        "epoch-2264-restart",
        "lease-still",
        hash_still,
        ticket_still,
    );
    req_still.queue_sequence = 301;
    req_still.file_name = "IMG_PRIMARY_999.JPG".into();
    req_still.media_type = "image/jpeg".into();
    delivery_1
        .offer(provider_transport.node_id(), &req_still)
        .await
        .unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        let reply = delivery_1
            .status(
                provider_transport.node_id(),
                &tuple_ref("epoch-2264-restart", "lease-still", 301),
            )
            .await
            .unwrap();
        if reply.state == "completed" {
            break;
        }
        assert!(std::time::Instant::now() < deadline);
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }

    let companion_seq = (1i64 << 46) + 99;
    let primary_hex = blake3::Hash::from_bytes(hash_still).to_hex().to_string();
    db.upsert_flow_grant(&storage::FlowGrant {
        node_id: provider_transport.node_id().0.to_vec(),
        queue_sequence: companion_seq,
        pairing_id: "epoch-2264-restart".into(),
        lease_token: "companion-99".into(),
        content_hash: hash_mov.to_vec(),
        file_name: "COMPANION_DIFFERENT_STEM.MOV".into(),
        media_type: "video/quicktime".into(),
        provider: ticket_mov,
        state: storage::FlowGrantState::Active,
        receipt_id: None,
        source: "auto".into(),
        pair_group_id: Some("group-restart-99".into()),
        pair_role: Some("companion".into()),
        pair_kind: Some("live_photo".into()),
        pair_primary_hash: Some(primary_hex),
    })
    .await
    .unwrap();
    drop(delivery_1);

    // 第二阶段（模拟 daemon 重启后的全新 FlowDelivery 实例，内存无任何原始 offer）：
    // 手机轮询 status() 触发 resume_request(&grant) 重建拉取并入库，必须恢复配对关系。
    let receiver_transport_2 =
        IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
            .await
            .unwrap();
    let receiver_blobs_2 = Arc::new(
        Blobs::open(&receiver_transport_2, &root.path().join("receiver-store-2"))
            .await
            .unwrap(),
    );
    let restarted_delivery = FlowDelivery::new(db.clone(), receiver_blobs_2, root.path());
    let restart_deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        let reply = restarted_delivery
            .status(
                provider_transport.node_id(),
                &tuple_ref("epoch-2264-restart", "companion-99", companion_seq as u64),
            )
            .await
            .unwrap();
        if reply.state == "completed" {
            break;
        }
        assert!(
            std::time::Instant::now() < restart_deadline,
            "restarted companion grant never completed"
        );
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }

    let restored_pair = db
        .get_pair_by_primary(&hash_still)
        .await
        .unwrap()
        .expect("daemon restart via resume_request(&grant) must restore asset_pair even with different filename stem");
    assert_eq!(restored_pair.companion_hash, hash_mov);
    assert_eq!(restored_pair.pair_kind, storage::PairKind::LivePhoto);
    assert_eq!(restored_pair.pair_id, "group-restart-99");
}
