//! #1505：`Db::open_in_memory()` 与 `Db::open_in_memory_with_vault()` 取消防丢表回归测试。
//!
//! 对齐决策文档 `docs/decisions/2026-12-16-0141-core-storage-sqlx09-and-in-memory-db.md`
//! 第 2 步的 `INV-1..4` 验收标准（纯本地 SQLite 测试，不监听任何网络端口）。

use std::sync::Arc;
use std::time::Duration;

use storage::{Asset, Db, FlowGrant, FlowGrantState, MemoryVault, Pairing, Role, StorageError};

async fn seed_db(db: &Db, tag: &str, seed_byte: u8) -> (Vec<u8>, Vec<u8>) {
    let node_id = vec![seed_byte; 32];
    let pairing = Pairing {
        id: format!("pair-{tag}"),
        node_id: node_id.clone(),
        role: Role::Member,
        paired_at: 1_750_000_000_000,
    };
    db.accept_pairing(&node_id, &format!("Device-{tag}"), &pairing)
        .await
        .expect("seed pairing");

    let hash = vec![seed_byte.wrapping_add(1); 32];
    let asset = Asset {
        hash: hash.clone(),
        rel_path: format!("originals/{tag}/IMG_0001.jpg"),
        media_type: "image/jpeg".to_string(),
        bytes: 4096,
        taken_at: Some(1_750_000_001_000),
        width: Some(1920),
        height: Some(1080),
        src_device: node_id.clone(),
        added_at: 1_750_000_002_000,
        thumb_state: 1,
        duration_ms: None,
        thumbhash: Some(vec![0x01, 0x02, 0x03]),
        meta_state: 1,
    };
    db.insert_asset(&asset).await.expect("seed asset");

    let grant = FlowGrant {
        node_id: node_id.clone(),
        queue_sequence: 1,
        pairing_id: format!("pair-{tag}"),
        lease_token: format!("lease-{tag}"),
        content_hash: hash.clone(),
        file_name: "IMG_0001.jpg".to_string(),
        media_type: "image/jpeg".to_string(),
        provider: format!("provider-{tag}"),
        state: FlowGrantState::Active,
        receipt_id: None,
        source: "auto".to_string(),
        pair_group_id: None,
        pair_role: None,
        pair_kind: None,
        pair_primary_hash: None,
    };
    db.upsert_flow_grant_at(&grant, 1_750_000_003_000)
        .await
        .expect("seed flow grant");

    (node_id, hash)
}

async fn assert_seed_intact(db: &Db, tag: &str, node_id: &[u8], hash: &[u8]) {
    db.index_health_check()
        .await
        .expect("index_health_check must succeed with schema intact");

    let grant = db
        .flow_grant(node_id, &format!("pair-{tag}"), 1)
        .await
        .expect("flow_grant query must succeed")
        .expect("seeded flow_delivery row must remain");
    assert_eq!(grant.lease_token, format!("lease-{tag}"));
    assert_eq!(grant.content_hash, hash);

    let asset = db
        .get_asset(hash)
        .await
        .expect("get_asset query must succeed")
        .expect("seeded asset row must remain");
    assert_eq!(asset.rel_path, format!("originals/{tag}/IMG_0001.jpg"));
    assert_eq!(asset.thumbhash, Some(vec![0x01, 0x02, 0x03]));

    let devices = db
        .list_devices()
        .await
        .expect("list_devices query must succeed");
    let dev = devices
        .iter()
        .find(|d| d.profile.node_id == node_id)
        .expect("seeded device_profile row must remain");
    assert_eq!(dev.profile.name, format!("Device-{tag}"));
    assert_eq!(
        dev.pairing.as_ref().expect("seeded pairing row").id,
        format!("pair-{tag}")
    );

    let active = db
        .active_pairing(node_id)
        .expect("active_pairing in-memory copy must remain");
    assert_eq!(active.id, format!("pair-{tag}"));
}

async fn run_50_round_acquire_cancel_check(db: &Db, tag: &str, node_id: &[u8], hash: &[u8]) {
    let pairing_id = format!("pair-{tag}");
    for round in 0..50 {
        // 等唯一连接归还并处于空闲队列，刻意命中 acquire() 取消窗口。
        tokio::time::sleep(Duration::from_millis(5)).await;
        let _cancelled = tokio::select! {
            biased;
            _ = db.flow_grant(node_id, &pairing_id, 1) => false,
            _ = std::future::ready(()) => true,
        };
        // 留出后台 close 任务落地窗口，验证下一次查询不会连到空库。
        tokio::time::sleep(Duration::from_millis(10)).await;
        let next = db.flow_grant(node_id, &pairing_id, 1).await;
        let grant = next
            .unwrap_or_else(|e| panic!("round {round}: query after cancelled acquire failed: {e}"))
            .unwrap_or_else(|| panic!("round {round}: seeded flow_grant disappeared"));
        assert_eq!(grant.lease_token, format!("lease-{tag}"));
    }

    assert_seed_intact(db, tag, node_id, hash).await;
}

async fn run_50_round_concurrent_tx_aborts(db: &Db, tag: &str, seed_node: &[u8], seed_hash: &[u8]) {
    let pairing_id = format!("pair-{tag}");
    for round in 0..50u8 {
        let tmp_node = vec![round.wrapping_add(0x40); 32];
        let tmp_pair = Pairing {
            id: format!("tmp-pair-{tag}-{round}"),
            node_id: tmp_node.clone(),
            role: Role::Member,
            paired_at: 1_750_000_100_000 + i64::from(round),
        };
        let tmp_asset = Asset {
            hash: vec![round.wrapping_add(0x80); 32],
            rel_path: format!("originals/{tag}/tmp_{round}.jpg"),
            media_type: "image/jpeg".to_string(),
            bytes: 1024,
            taken_at: Some(1_750_000_100_000),
            width: Some(800),
            height: Some(600),
            src_device: tmp_node.clone(),
            added_at: 1_750_000_100_000,
            thumb_state: 0,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        };

        let db_pair = db.clone();
        let db_asset = db.clone();
        let db_read = db.clone();
        let seed_node_owned = seed_node.to_vec();
        let pairing_id_owned = pairing_id.clone();

        let h_pair = tokio::spawn(async move {
            let _ = db_pair.accept_pairing(&tmp_node, "Tmp", &tmp_pair).await;
        });
        let h_asset = tokio::spawn(async move {
            let _ = db_asset.insert_asset(&tmp_asset).await;
        });
        let h_read = tokio::spawn(async move {
            let _ = db_read
                .flow_grant(&seed_node_owned, &pairing_id_owned, 1)
                .await;
        });

        if round % 3 == 0 {
            tokio::task::yield_now().await;
        }
        h_pair.abort();
        h_asset.abort();
        h_read.abort();
        let _ = h_pair.await;
        let _ = h_asset.await;
        let _ = h_read.await;

        tokio::time::sleep(Duration::from_millis(5)).await;
        let _ = tokio::select! {
            biased;
            _ = db.flow_grant(seed_node, &pairing_id, 1) => false,
            _ = std::future::ready(()) => true,
        };
    }

    tokio::time::timeout(Duration::from_secs(5), async {
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert_seed_intact(db, tag, seed_node, seed_hash).await;

        let post_hash = vec![0xEEu8; 32];
        let post_asset = Asset {
            hash: post_hash.clone(),
            rel_path: format!("originals/{tag}/post_cancel.jpg"),
            media_type: "image/jpeg".to_string(),
            bytes: 2048,
            taken_at: Some(1_750_000_200_000),
            width: Some(1280),
            height: Some(720),
            src_device: seed_node.to_vec(),
            added_at: 1_750_000_200_000,
            thumb_state: 1,
            duration_ms: None,
            thumbhash: None,
            meta_state: 1,
        };
        db.insert_asset(&post_asset)
            .await
            .expect("pool must remain usable for writes after cancelled tx");
        assert!(db
            .get_asset(&post_hash)
            .await
            .expect("post write readback")
            .is_some());
    })
    .await
    .expect("pool must neither leak connections nor deadlock within 5s");
}

#[tokio::test(flavor = "multi_thread")]
async fn open_in_memory_survives_50_rounds_of_cancelled_acquire_preserving_schema_and_seed_data() {
    let db = Db::open_in_memory().await.expect("open_in_memory");
    let (node_id, hash) = seed_db(&db, "mem-acquire", 0x11).await;
    run_50_round_acquire_cancel_check(&db, "mem-acquire", &node_id, &hash).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn open_in_memory_with_vault_survives_50_rounds_of_cancelled_acquire_preserving_schema_and_seed_data(
) {
    let vault = Arc::new(MemoryVault::with(Vec::new()));
    let (db, _) = Db::open_in_memory_with_vault(vault)
        .await
        .expect("open_in_memory_with_vault");
    let (node_id, hash) = seed_db(&db, "vault-acquire", 0x22).await;
    run_50_round_acquire_cancel_check(&db, "vault-acquire", &node_id, &hash).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn open_in_memory_survives_50_rounds_of_concurrent_tx_aborts_and_query_cancels() {
    let db = Db::open_in_memory().await.expect("open_in_memory");
    let (seed_node, seed_hash) = seed_db(&db, "mem-tx", 0x33).await;
    run_50_round_concurrent_tx_aborts(&db, "mem-tx", &seed_node, &seed_hash).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn open_in_memory_with_vault_survives_50_rounds_of_concurrent_tx_aborts_and_query_cancels() {
    let vault = Arc::new(MemoryVault::with(Vec::new()));
    let (db, _) = Db::open_in_memory_with_vault(vault)
        .await
        .expect("open_in_memory_with_vault");
    let (seed_node, seed_hash) = seed_db(&db, "vault-tx", 0x37).await;
    run_50_round_concurrent_tx_aborts(&db, "vault-tx", &seed_node, &seed_hash).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn explicit_close_still_closes_in_memory_pools() {
    let db_mem = Db::open_in_memory().await.expect("open_in_memory");
    db_mem.close().await;
    assert!(matches!(
        db_mem.list_devices().await,
        Err(StorageError::Db(sqlx::Error::PoolClosed))
    ));
    assert!(matches!(
        db_mem.index_health_check().await,
        Err(StorageError::Db(sqlx::Error::PoolClosed))
    ));

    let vault = Arc::new(MemoryVault::with(Vec::new()));
    let (db_vault, _) = Db::open_in_memory_with_vault(vault)
        .await
        .expect("open_in_memory_with_vault");
    db_vault.close().await;
    assert!(matches!(
        db_vault.list_devices().await,
        Err(StorageError::Db(sqlx::Error::PoolClosed))
    ));
    assert!(matches!(
        db_vault.index_health_check().await,
        Err(StorageError::Db(sqlx::Error::PoolClosed))
    ));
}
