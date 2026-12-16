//! #1505：`Db::open_in_memory()` 与 `Db::open_in_memory_with_vault()` 取消防丢表回归测试。
//!
//! 对齐决策文档 `docs/decisions/2026-12-16-0141-core-storage-sqlx09-and-in-memory-db.md`
//! 第 2 步的 `INV-1` 与 `INV-4` 验收标准（纯本地 SQLite 测试，不监听任何网络端口）。
//! 注：`INV-2` 活跃未提交写事务取消与回滚压测位于 `crates/storage/src/db.rs` 的
//! `#[cfg(test)] mod tests` 中，以便直接持有内部 `Db::begin_immediate()` 未提交事务而不对外暴露额外 API。

use std::sync::Arc;
use std::time::Duration;

use storage::{Asset, Db, FlowGrant, FlowGrantState, MemoryVault, Pairing, Role, StorageError};

const SYNC_TIMEOUT: Duration = Duration::from_secs(2);

async fn wait_pool_counts(
    db: &Db,
    timeout: Duration,
    desc: &str,
    mut predicate: impl FnMut(u32, usize) -> bool,
) -> (u32, usize) {
    let deadline = tokio::time::Instant::now() + timeout;
    loop {
        let counts = db.pool_counts();
        if predicate(counts.0, counts.1) {
            return counts;
        }
        if tokio::time::Instant::now() >= deadline {
            panic!("timed out after {timeout:?} waiting for {desc}; last pool_counts={counts:?}");
        }
        tokio::task::yield_now().await;
        let counts = db.pool_counts();
        if predicate(counts.0, counts.1) {
            return counts;
        }
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
}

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
        let before = wait_pool_counts(
            db,
            SYNC_TIMEOUT,
            "pool_counts == (1, 1) before acquire cancel",
            |size, idle| size == 1 && idle == 1,
        )
        .await;
        assert_eq!(before, (1, 1));

        let cancelled = {
            let mut fut = Box::pin(db.flow_grant(node_id, &pairing_id, 1));
            let cancelled = tokio::select! {
                biased;
                res = &mut fut => panic!(
                    "round {round}: flow_grant unexpectedly finished on first poll before cancellation: {res:?}"
                ),
                _ = std::future::ready(()) => true,
            };
            assert!(cancelled, "round {round}: acquire must be cancelled");
            assert_eq!(
                db.pool_counts(),
                (1, 0),
                "round {round}: sole connection must be checked out before drop(fut)"
            );
            drop(fut);
            cancelled
        };
        assert!(cancelled);

        // 等待后台回收或关连接任务收敛，再由下一次查询立即检验内存库与连接状态。
        wait_pool_counts(
            db,
            SYNC_TIMEOUT,
            "pool cleanup after cancel (idle >= 1 || size == 0)",
            |size, idle| idle >= 1 || size == 0,
        )
        .await;

        let next = db.flow_grant(node_id, &pairing_id, 1).await;
        let grant = next
            .unwrap_or_else(|e| panic!("round {round}: query after cancelled acquire failed: {e}"))
            .unwrap_or_else(|| panic!("round {round}: seeded flow_grant disappeared"));
        assert_eq!(grant.lease_token, format!("lease-{tag}"));
        assert_eq!(
            db.pool_counts().0,
            1,
            "round {round}: pool size must remain 1 after recovery query"
        );
    }

    assert_seed_intact(db, tag, node_id, hash).await;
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
