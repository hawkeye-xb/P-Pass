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
const TARGET_CANCELLED_ROUNDS: usize = 50;
const MAX_ATTEMPTS: usize = 500;

enum FirstPollOutcome {
    CompletedEarly,
    NotCheckedOutYet,
    CancelledWhileCheckedOut,
}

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
        source_kind: None,
        source_album: None,
        capture_at_ms: 0,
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
    let expected_lease = format!("lease-{tag}");
    let mut cancelled_rounds = 0usize;
    let mut attempts = 0usize;

    while cancelled_rounds < TARGET_CANCELLED_ROUNDS {
        assert!(
            attempts < MAX_ATTEMPTS,
            "{tag}: failed to observe {TARGET_CANCELLED_ROUNDS} real Pending cancellations within {MAX_ATTEMPTS} attempts (observed {cancelled_rounds})"
        );
        attempts += 1;

        let before = wait_pool_counts(
            db,
            SYNC_TIMEOUT,
            "pool_counts == (1, 1) before acquire cancel",
            |size, idle| size == 1 && idle == 1,
        )
        .await;
        assert_eq!(before, (1, 1));

        let outcome = {
            let mut fut = Box::pin(db.flow_grant(node_id, &pairing_id, 1));
            let first_poll = tokio::select! {
                biased;
                res = &mut fut => Some(res),
                _ = std::future::ready(()) => None,
            };
            match first_poll {
                Some(res) => {
                    // 后台 SQLite 线程极快时，内存库查询可能在首次 poll 内直接合法完成；
                    // 验证返回值正确后重试，且不计入真实取消轮数。
                    let grant = res
                        .unwrap_or_else(|e| {
                            panic!(
                                "{tag} attempt {attempts} (cancelled {cancelled_rounds}): \
                                 early-completed flow_grant failed: {e}"
                            )
                        })
                        .unwrap_or_else(|| {
                            panic!(
                                "{tag} attempt {attempts} (cancelled {cancelled_rounds}): \
                                 early-completed flow_grant returned None"
                            )
                        });
                    assert_eq!(grant.lease_token, expected_lease);
                    assert_eq!(grant.content_hash, hash);
                    FirstPollOutcome::CompletedEarly
                }
                None => {
                    let counts = db.pool_counts();
                    if counts == (1, 1) {
                        // 极少数多核窗口：`PoolInner::release()` 已递增 `num_idle` 但尚未完成
                        // `guard.release_permit()`，导致 `acquire_permit()` 在 `pop_idle` 前先返回 Pending。
                        drop(fut);
                        FirstPollOutcome::NotCheckedOutYet
                    } else {
                        assert_eq!(
                            counts,
                            (1, 0),
                            "{tag} attempt {attempts} (cancelled {cancelled_rounds}): \
                             sole connection must be checked out before drop(fut)"
                        );
                        drop(fut);
                        FirstPollOutcome::CancelledWhileCheckedOut
                    }
                }
            }
        };

        match outcome {
            FirstPollOutcome::CompletedEarly => {
                wait_pool_counts(
                    db,
                    SYNC_TIMEOUT,
                    "pool_counts == (1, 1) after first-poll completion",
                    |size, idle| size == 1 && idle == 1,
                )
                .await;
                continue;
            }
            FirstPollOutcome::NotCheckedOutYet => {
                tokio::task::yield_now().await;
                continue;
            }
            FirstPollOutcome::CancelledWhileCheckedOut => {}
        }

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
            .unwrap_or_else(|e| {
                panic!("round {cancelled_rounds}: query after cancelled acquire failed: {e}")
            })
            .unwrap_or_else(|| panic!("round {cancelled_rounds}: seeded flow_grant disappeared"));
        assert_eq!(grant.lease_token, expected_lease);
        assert_eq!(grant.content_hash, hash);
        assert_eq!(
            db.pool_counts().0,
            1,
            "round {cancelled_rounds}: pool size must remain 1 after recovery query"
        );
        cancelled_rounds += 1;
    }

    assert_eq!(cancelled_rounds, TARGET_CANCELLED_ROUNDS);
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
