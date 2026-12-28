use super::*;
use sqlx::Connection;
use std::time::Duration;
use transport::{IrohTransport, TransportConfig, ALPN_BLOBS};

#[tokio::test]
async fn flow_2479_unresponsive_owners_share_one_cancel_deadline() {
    let tasks = Interrupted(vec![CancellationToken::new(), CancellationToken::new()]);
    tokio::time::timeout(Duration::from_secs(3), tasks.exited())
        .await
        .expect("旧任务不得无限阻塞接管");
}

#[tokio::test]
async fn flow_2479_status_ignores_writer_and_fetch_lock_and_survives_failed_sqlite_write() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("index.sqlite");
    let db = Db::open(&path).await.unwrap();
    let peer = NodeId([7; 32]);
    db.accept_pairing(
        &peer.0,
        "phone",
        &storage::Pairing {
            id: "epoch".into(),
            node_id: peer.0.to_vec(),
            role: storage::Role::Member,
            paired_at: 1,
        },
    )
    .await
    .unwrap();
    let transport = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_BLOBS.into()]))
        .await
        .unwrap();
    let blobs = Arc::new(
        Blobs::open(&transport, &root.path().join("store"))
            .await
            .unwrap(),
    );
    let delivery = FlowDelivery::new(db.clone(), blobs.clone(), root.path());
    let offer = FlowFetchRequest {
        queue_sequence: 7,
        pairing_id: "epoch".into(),
        lease_token: "current".into(),
        content_hash: "ab".repeat(32),
        file_name: "image.jpg".into(),
        media_type: "image/jpeg".into(),
        provider: transport.local_addr().to_string(),
        ..Default::default()
    };
    let grant = delivery.checked_request(peer, &offer).await.unwrap();
    db.upsert_flow_grant(&grant).await.unwrap();
    let tuple = FlowTupleRef {
        queue_sequence: 7,
        pairing_id: "epoch".into(),
        lease_token: "current".into(),
    };
    let stale = FlowTupleRef {
        lease_token: "old".into(),
        ..tuple.clone()
    };
    assert_eq!(
        delivery.status(peer, &stale).await.unwrap().state,
        "cancelled"
    );
    let mut writer = sqlx::SqliteConnection::connect_with(
        &sqlx::sqlite::SqliteConnectOptions::new().filename(&path),
    )
    .await
    .unwrap();
    let lock = delivery.fetch_lock(peer);
    let guard = lock.lock().await;
    let mut tx = writer.begin().await.unwrap();
    sqlx::query("UPDATE flow_delivery SET state='cancelled'")
        .execute(&mut *tx)
        .await
        .unwrap();
    let reply = tokio::time::timeout(Duration::from_millis(100), delivery.status(peer, &tuple))
        .await
        .expect("查询不得等写锁")
        .unwrap();
    assert_eq!(reply.state, "active");
    assert!(!reply.task_running);
    tx.rollback().await.unwrap();
    drop(guard);
    let old = root.path().join(delivery.staged_file_name(&grant, 1));
    let new = root.path().join(delivery.staged_file_name(&grant, 2));
    std::fs::write(&old, b"partial").unwrap();
    std::fs::write(&new, b"replacement").unwrap();
    std::fs::remove_file(old).unwrap();
    assert_eq!(std::fs::read(new).unwrap(), b"replacement");
    sqlx::query("CREATE TRIGGER full BEFORE UPDATE ON flow_delivery BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END").execute(&mut writer).await.unwrap();
    delivery
        .record_failure(
            peer,
            &grant,
            &DeliveryError::InsufficientSpace { needed: 2, free: 1 },
        )
        .await;
    assert_eq!(
        db.flow_grant(&peer.0, "epoch", 7)
            .await
            .unwrap()
            .unwrap()
            .state,
        FlowGrantState::Active
    );
    for _ in 0..5 {
        let reply = delivery.status(peer, &tuple).await.unwrap();
        assert_eq!(reply.state, "cancelled");
        assert_eq!(reply.failure_reason, Some(Reason::StorageFull));
        assert_eq!(reply.failure_class.as_deref(), Some("permanent"));
        assert!(!reply.task_running && reply.receipt.is_none() && reply.retry_after_ms.is_none());
        assert_eq!(delivery.offer(peer, &offer).await.unwrap(), reply);
    }
    sqlx::query("DROP TRIGGER full")
        .execute(&mut writer)
        .await
        .unwrap();
    let restarted = FlowDelivery::new(db.clone(), blobs.clone(), root.path());
    restarted.converge_on_boot().await.unwrap();
    let failed = restarted.status(peer, &tuple).await.unwrap();
    assert_eq!(failed.failure_reason, Some(Reason::FetchFailed));
    assert_eq!(failed.retry_after_ms, Some(2000));
    assert_eq!(failed.failure_class.as_deref(), Some("transient"));
    let next = FlowGrant {
        lease_token: "replacement".into(),
        ..grant
    };
    db.upsert_flow_grant(&next).await.unwrap();
    let reopened = FlowDelivery::new(db, blobs, root.path());
    assert_eq!(reopened.status(peer, &tuple).await.unwrap(), failed);
    assert_eq!(reopened.offer(peer, &offer).await.unwrap(), failed);
}

#[test]
fn flow_2479_failure_cache_is_bounded_and_lease_scoped() {
    let mut cache = FailedOutcomeCache::default();
    let key = TupleSlotKey {
        peer: [8; 32],
        pairing_id: "p".into(),
        queue_sequence: 8,
    };
    let reply = FlowStatusReply {
        state: "cancelled".into(),
        failure_reason: Some(Reason::StorageFull),
        ..Default::default()
    };
    for n in 0..=1024 {
        cache.insert(key.clone(), n.to_string(), reply.clone());
    }
    assert!(cache.get(&key, "0").is_none());
    assert_eq!(cache.get(&key, "1"), Some(reply.clone()));
    assert_eq!(cache.get(&key, "1024"), Some(reply));
    assert!(cache
        .get(
            &TupleSlotKey {
                peer: [9; 32],
                ..key
            },
            "1024"
        )
        .is_none());
}
