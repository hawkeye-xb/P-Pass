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

#[tokio::test]
async fn flow_2479_boot_write_failure_keeps_interrupted_leases_queryable() {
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
    let delivery = FlowDelivery::new(db.clone(), blobs, root.path());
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
    db.upsert_flow_grant_at(&grant, 0).await.unwrap();
    let tuple = FlowTupleRef {
        queue_sequence: 7,
        pairing_id: "epoch".into(),
        lease_token: "current".into(),
    };
    let mut writer = sqlx::SqliteConnection::connect_with(
        &sqlx::sqlite::SqliteConnectOptions::new().filename(&path),
    )
    .await
    .unwrap();
    sqlx::query("CREATE TRIGGER full BEFORE UPDATE ON flow_delivery BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END").execute(&mut writer).await.unwrap();
    delivery
        .converge_on_boot()
        .await
        .expect("routing must start even when the disk is full");
    let interrupted = delivery.status(peer, &tuple).await.unwrap();
    assert_eq!(interrupted.state, "cancelled");
    assert_eq!(interrupted.failure_reason, Some(Reason::FetchFailed));
    assert_eq!(interrupted.failure_class.as_deref(), Some("transient"));
    assert_eq!(interrupted.retry_after_ms, Some(2000));
    assert!(!interrupted.task_running);
    assert_eq!(delivery.offer(peer, &offer).await.unwrap(), interrupted);
    assert_eq!(delivery.expire_stale_grants().await.unwrap(), 0);
    sqlx::query("DROP TRIGGER full")
        .execute(&mut writer)
        .await
        .unwrap();
    // 同内容拉取由 hash 所有权串行化。持有它，让新任务在网络请求前等待。
    let hash = [0xab; 32];
    let generation = delivery
        .tasks
        .claim_hash(peer.0, hash, CancellationToken::new())
        .unwrap();
    let _flight = HashFlight {
        tasks: delivery.tasks.clone(),
        peer: peer.0,
        hash,
        generation,
    };
    let fresh = FlowFetchRequest {
        lease_token: "replacement".into(),
        ..offer.clone()
    };
    let next = delivery.checked_request(peer, &fresh).await.unwrap();
    let accepted = delivery.offer(peer, &fresh).await.unwrap();
    assert_eq!(accepted.state, "active");
    assert!(accepted.task_running);
    assert_eq!(delivery.status(peer, &tuple).await.unwrap(), interrupted);
    assert_eq!(delivery.offer(peer, &offer).await.unwrap(), interrupted);
    assert_eq!(
        db.flow_grant(&peer.0, "epoch", 7).await.unwrap(),
        Some(next)
    );
}

#[tokio::test]
async fn slow_stat_keeps_the_verified_ticket_across_status_timeouts() {
    let tasks = FlowTaskRegistry::default();
    let key = TupleSlotKey {
        peer: [1; 32],
        pairing_id: "p".into(),
        queue_sequence: 3,
    };
    let snap = DbGrantSnapshot {
        state: FlowGrantState::Completed,
        lease_token: "lease".into(),
        receipt_id: Some("receipt".into()),
        content_hash: vec![1; 32],
    };
    let (generation, _, _) = tasks
        .try_install_status_verify_if_idle(&key, "lease".into(), snap.clone())
        .unwrap();
    tasks.settle_verify_if_owner(
        &key,
        generation,
        None,
        Some(VerifyReadyOnce {
            stat: AsyncMutex::new(None),
            db_snap: snap.clone(),
            rel_path: "photo".into(),
            identity: VerifiedFileIdentity {
                physical: platform::PhysicalFileId {
                    volume_id: 1,
                    file_id_lo: 2,
                    file_id_hi: 0,
                },
                bytes: 3,
                mtime_ns: 4,
            },
            expires_at: std::time::Instant::now() + VERIFY_READY_ONCE_TTL,
        }),
    );
    tasks.on_task_exit(&key, generation);
    let CompletedSlotObservation::ReadyOnce(first) = tasks.observe_completed_slot(&key, &snap)
    else {
        panic!("未拿到首次核验结果")
    };
    let (release, gate) = std::sync::mpsc::channel();
    let timed_out = tasks
        .consume_stat(&key, &first, tokio::time::Instant::now(), move || {
            gate.recv_timeout(Duration::from_secs(5)).unwrap();
            Ok(true)
        })
        .await
        .unwrap();
    assert_eq!(timed_out, None);
    release.send(()).unwrap();
    let CompletedSlotObservation::ReadyOnce(next) = tasks.observe_completed_slot(&key, &snap)
    else {
        panic!("RPC 未取得 stat 结果时不得消耗票据")
    };
    assert_eq!(
        tasks
            .consume_stat(
                &key,
                &next,
                tokio::time::Instant::now() + Duration::from_secs(3),
                || panic!("不得重复验盘")
            )
            .await
            .unwrap(),
        Some(true)
    );
    assert!(matches!(
        tasks.observe_completed_slot(&key, &snap),
        CompletedSlotObservation::None
    ));
}

#[test]
fn flow_2482_source_kind_is_allowlisted_and_picked_never_creates_an_album() {
    for (kind, expected) in [
        (None, "library"),
        (Some(" folder "), "folder"),
        (Some("camera"), "camera"),
        (Some("screenshot"), "screenshot"),
        (Some("picked"), "library"),
        (Some("unknown"), "library"),
    ] {
        let hint = normalized_source_hint("auto", kind, Some(" Clips "));
        assert_eq!(hint.source_kind.as_deref(), Some(expected));
        assert_eq!(hint.source_album.as_deref(), Some("Clips"));
        let picked = normalized_source_hint("picked", kind, Some(" Clips "));
        assert_eq!(picked.source_kind.as_deref(), Some("picked"));
        assert_eq!(picked.source_album, None);
    }
}
