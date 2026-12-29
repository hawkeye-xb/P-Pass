//! REBUILD-02 durable state for one native iroh-blobs delivery at a time.
//!
//! The grant is the Desktop-side authority for an item tuple. It records the
//! pairing record id, lease, and BLAKE3 hash together, so an old phone-side
//! retry cannot be mistaken for the current item. Completion is a separate
//! durable transition made only after materialization.
//!
//! #1117：交付记录挂在配对记录上（`pairing_id`，外键 ON DELETE CASCADE）。
//! 配对记录一删，它名下的租约与回执随之删除；重新配对拿新 id，序号空间独立。

use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, Ordering};

use sqlx::Row;

use crate::{Db, Result};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FlowGrant {
    /// 交付方设备（由配对记录推出；写入时不落库，读出时 join 回来）。
    pub node_id: Vec<u8>,
    pub queue_sequence: i64,
    pub pairing_id: String,
    pub lease_token: String,
    pub content_hash: Vec<u8>,
    pub file_name: String,
    pub media_type: String,
    pub provider: String,
    pub state: FlowGrantState,
    pub receipt_id: Option<String>,
    /// #1272: `"auto"`（自动备份）或 `"picked"`（手机上手动挑选）。手机不报时是 `"auto"`。
    pub source: String,
    /// #2482：旧记录的空来源由 source 推导，拍摄时间 0 表示没有提示。
    pub source_kind: Option<String>,
    pub source_album: Option<String>,
    pub capture_at_ms: i64,
    /// #2264: 可选伴随配对元数据（随 grant 持久化，确保 daemon 重启后 `resume_request` 无损恢复配对）。
    pub pair_group_id: Option<String>,
    pub pair_role: Option<String>,
    pub pair_kind: Option<String>,
    pub pair_primary_hash: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FlowGrantState {
    Active,
    Cancelled,
    Completed,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FlowFailure {
    pub failure_reason: String,
    pub failure_class: String,
    pub retry_after_ms: Option<u64>,
}

fn retry_ms(value: Option<u64>) -> Result<Option<i64>> {
    value
        .map(|ms| {
            i64::try_from(ms).map_err(|_| crate::StorageError::InvalidEnum {
                field: "retry_after_ms",
                value: ms.to_string(),
            })
        })
        .transpose()
}

impl FlowGrantState {
    fn as_str(self) -> &'static str {
        match self {
            Self::Active => "active",
            Self::Cancelled => "cancelled",
            Self::Completed => "completed",
            Self::Failed => "failed",
        }
    }

    fn from_db(value: &str) -> Self {
        match value {
            "active" => Self::Active,
            "cancelled" => Self::Cancelled,
            "completed" => Self::Completed,
            "failed" => Self::Failed,
            _ => Self::Cancelled,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FlowReceipt {
    pub receipt_id: String,
    pub pairing_id: String,
    pub lease_token: String,
    pub content_hash: Vec<u8>,
}

/// #2480：`0018` schema 下某条 `flow_delivery` 记录的权威快照，用于健康重绑与坏件重开 CAS。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DbGrantSnapshot {
    pub state: FlowGrantState,
    pub lease_token: String,
    pub receipt_id: Option<String>,
    pub content_hash: Vec<u8>,
}

impl From<&FlowGrant> for DbGrantSnapshot {
    fn from(grant: &FlowGrant) -> Self {
        Self {
            state: grant.state,
            lease_token: grant.lease_token.clone(),
            receipt_id: grant.receipt_id.clone(),
            content_hash: grant.content_hash.clone(),
        }
    }
}

/// #2480：已完成交付记录在同事务内健康重绑（保留原 `receipt_id`）并写入来源/配对的结果。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FlowRebindOutcome {
    /// 已在 `BEGIN IMMEDIATE` 内核验实盘身份并原子完成 `lease_token`/`provider` 重绑与来源/配对写入。
    Rebound {
        albums_changed: bool,
        pair_changed: bool,
    },
    /// `flow_delivery` 行已不再匹配预期快照（`state`/`lease_token`/`receipt_id`/`content_hash` 发生变化）。
    SnapshotMismatch,
    /// 资产缺失或事务提交门实盘复核未通过。
    AssetMissing,
}

/// 去重快路在单事务内完成交付记录并写入 `asset_source`（及可选 `asset_pair`）的三态结果（#2149 / #2264）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FlowDuplicateCompleteOutcome {
    /// 已在同一事务内将 `flow_delivery` 置为 `completed` 并记录 `asset_source`（及可选来源相册 / `asset_pair`）。
    Completed {
        albums_changed: bool,
        pair_changed: bool,
    },
    /// `flow_delivery` 已不在 `active` 状态（输给并发 cancel/完成），未写入任何 `asset_source` 或 `asset_pair`。
    GrantNotActive,
    /// `content_hash`（及其 `asset_alias` 指向的新哈希）在 `asset` 表中已不存在，事务未提交，`grant` 保持原状。
    AssetMissing,
}

/// #1272：只读地数一下「手机上手动挑选、已送达」的张数。照片库找不到时数据库还在本机，
/// 说明里要写这个数。打不开 / 没有这一列（更早的版本建的库）⇒ `None`，调用方不显示这一句。
pub async fn completed_picked_count_at(path: &std::path::Path) -> Option<i64> {
    use sqlx::ConnectOptions as _;
    let mut conn = sqlx::sqlite::SqliteConnectOptions::new()
        .filename(path)
        .read_only(true)
        .connect()
        .await
        .ok()?;
    sqlx::query_scalar(
        "SELECT COUNT(*) FROM flow_delivery WHERE source = 'picked' AND state = 'completed'",
    )
    .fetch_one(&mut conn)
    .await
    .ok()
}

/// 读出交付记录时 join 配对记录取回设备 NodeId。
/// 用宏配合 `concat!` 让调用处产出编译期 `&'static str`，满足 sqlx 0.9 `SqlSafeStr`。
macro_rules! grant_select_sql {
    () => {
        "SELECT p.node_id, f.queue_sequence, f.pairing_id, f.lease_token,
            f.content_hash, f.file_name, f.media_type, f.provider, f.state, f.receipt_id, f.source,
            f.source_kind, f.source_album, f.capture_at_ms,
            f.pair_group_id, f.pair_role, f.pair_kind, f.pair_primary_hash
     FROM flow_delivery f JOIN pairing p ON p.id = f.pairing_id"
    };
}

/// Before routing starts, every active row belongs to the previous process.
/// If the startup write fails, keep that invariant until one writer durably
/// retires all those leases. Readers never acquire the writer gate or load a
/// list of interrupted tuples. All clones of a Db share this state.
#[derive(Default)]
pub(crate) struct FlowRecovery {
    pending: AtomicBool,
    writer: tokio::sync::Mutex<()>,
}

impl FlowRecovery {
    fn pending(&self) -> bool {
        self.pending.load(Ordering::Acquire)
    }
}

pub const FLOW_RETRY_AFTER_MS: u64 = 2_000;

impl Db {
    /// Persist or replace a non-completed single-item grant. Completed rows
    /// are immutable receipts; callers must not overwrite their evidence.
    /// Stamps the resume clock with the wall clock; see
    /// [`Self::upsert_flow_grant_at`].
    pub async fn upsert_flow_grant(&self, grant: &FlowGrant) -> Result<()> {
        self.upsert_flow_grant_at(grant, wall_clock_ms()).await
    }

    /// Same as [`Self::upsert_flow_grant`] with an explicit `now_ms`: an
    /// offer is the phone resuming this tuple, so it restarts the
    /// [`Self::stale_active_flow_grants`] clock (#413 §6).
    pub async fn upsert_flow_grant_at(&self, grant: &FlowGrant, now_ms: i64) -> Result<()> {
        self.finish_pending_flow_recovery().await?;
        sqlx::query(
            "INSERT INTO flow_delivery
                (pairing_id, queue_sequence, lease_token, content_hash, file_name, media_type, provider, state, receipt_id, last_resumed_ms, source,
                 source_kind, source_album, capture_at_ms, pair_group_id, pair_role, pair_kind, pair_primary_hash)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?)
             ON CONFLICT(pairing_id, queue_sequence) DO UPDATE SET
                lease_token = excluded.lease_token,
                content_hash = excluded.content_hash,
                file_name = excluded.file_name,
                media_type = excluded.media_type,
                provider = excluded.provider,
                state = excluded.state,
                failure_reason = NULL,
                failure_class = NULL,
                retry_after_ms = NULL,
                receipt_id = NULL,
                last_resumed_ms = excluded.last_resumed_ms,
                source = excluded.source,
                source_kind = excluded.source_kind,
                source_album = excluded.source_album,
                capture_at_ms = excluded.capture_at_ms,
                pair_group_id = excluded.pair_group_id,
                pair_role = excluded.pair_role,
                pair_kind = excluded.pair_kind,
                pair_primary_hash = excluded.pair_primary_hash
             WHERE flow_delivery.state != 'completed'",
        )
        .bind(&grant.pairing_id)
        .bind(grant.queue_sequence)
        .bind(&grant.lease_token)
        .bind(&grant.content_hash)
        .bind(&grant.file_name)
        .bind(&grant.media_type)
        .bind(&grant.provider)
        .bind(grant.state.as_str())
        .bind(now_ms)
        .bind(&grant.source)
        .bind(&grant.source_kind)
        .bind(&grant.source_album)
        .bind(grant.capture_at_ms)
        .bind(&grant.pair_group_id)
        .bind(&grant.pair_role)
        .bind(&grant.pair_kind)
        .bind(&grant.pair_primary_hash)
        .execute(self.pool())
        .await?;
        Ok(())
    }

    /// Refresh the resume clock for an active transfer, never on a status read.
    /// Only an active row is touched; returns whether one was.
    pub async fn touch_active_flow_grant(&self, grant: &FlowGrant, now_ms: i64) -> Result<bool> {
        if self.flow_recovery.pending() {
            return Ok(false);
        }
        let result = sqlx::query(
            "UPDATE flow_delivery SET last_resumed_ms = ?
             WHERE pairing_id = ? AND queue_sequence = ? AND lease_token = ?
               AND state = 'active'",
        )
        .bind(now_ms)
        .bind(&grant.pairing_id)
        .bind(grant.queue_sequence)
        .bind(&grant.lease_token)
        .execute(self.pool())
        .await?;
        Ok(result.rows_affected() == 1)
    }

    /// #413 §6: active grants whose last resume is older than `cutoff_ms`.
    /// Selection only — the caller decides (e.g. skips a still-running
    /// fetch) and cancels through the guarded [`Self::cancel_flow_grant`].
    pub async fn stale_active_flow_grants(&self, cutoff_ms: i64) -> Result<Vec<FlowGrant>> {
        if self.flow_recovery.pending() {
            return Ok(Vec::new());
        }
        let rows = sqlx::query(concat!(
            grant_select_sql!(),
            " WHERE f.state = 'active' AND f.last_resumed_ms < ?
             ORDER BY f.last_resumed_ms"
        ))
        .bind(cutoff_ms)
        .fetch_all(self.pool())
        .await?;
        Ok(rows.into_iter().map(flow_grant_from_row).collect())
    }

    /// #413 §7 `index_ok`: the index database is open and its schema
    /// answers a query. Deliberately a read — a health probe must never
    /// contend with ingest for the write lock.
    pub async fn index_health_check(&self) -> Result<()> {
        sqlx::query("SELECT 1 FROM asset LIMIT 1")
            .fetch_optional(self.pool())
            .await?;
        Ok(())
    }

    /// A completed asset may be rediscovered after the phone lost only its
    /// local lease. The receipt stays immutable, but an authenticated caller
    /// with the same pairing and content hash may bind a fresh lease/provider
    /// to replay that receipt without re-fetching the bytes.
    pub async fn rebind_completed_flow_grant(&self, grant: &FlowGrant) -> Result<bool> {
        let result = sqlx::query(
            "UPDATE flow_delivery SET lease_token = ?, provider = ?
             WHERE pairing_id = ? AND queue_sequence = ?
               AND content_hash = ? AND state = 'completed'",
        )
        .bind(&grant.lease_token)
        .bind(&grant.provider)
        .bind(&grant.pairing_id)
        .bind(grant.queue_sequence)
        .bind(&grant.content_hash)
        .execute(self.pool())
        .await?;
        Ok(result.rows_affected() == 1)
    }

    /// 一条交付记录。`node_id` 必须是这次配对的设备——别的设备拿着这个 id 查不到。
    pub async fn flow_grant(
        &self,
        node_id: &[u8],
        pairing_id: &str,
        queue_sequence: i64,
    ) -> Result<Option<FlowGrant>> {
        self.flow_grant_by_sequence(node_id, pairing_id, queue_sequence)
            .await
    }

    /// Read the current lease independently of the caller's (possibly stale) token.
    pub async fn flow_grant_by_sequence(
        &self,
        node_id: &[u8],
        pairing_id: &str,
        queue_sequence: i64,
    ) -> Result<Option<FlowGrant>> {
        loop {
            let pending = self.flow_recovery.pending();
            let row = sqlx::query(concat!(
                grant_select_sql!(),
                " WHERE p.node_id = ? AND f.pairing_id = ? AND f.queue_sequence = ?"
            ))
            .bind(node_id)
            .bind(pairing_id)
            .bind(queue_sequence)
            .fetch_optional(self.pool())
            .await?;
            // If the gate opened during this read, the snapshot could be
            // either pre-recovery or a newly admitted offer. Read it again.
            if pending && !self.flow_recovery.pending() {
                continue;
            }
            return Ok(row.map(flow_grant_from_row).map(|mut grant| {
                if pending && grant.state == FlowGrantState::Active {
                    grant.state = FlowGrantState::Failed;
                }
                grant
            }));
        }
    }

    /// Hashes of Flow items whose durable state still permits/resumes a native
    /// fetch. This is the sole storage-backed protection source for the
    /// flow-blobs GC callback.
    pub async fn active_flow_content_hashes(&self) -> Result<HashSet<[u8; 32]>> {
        if self.flow_recovery.pending() {
            return Ok(HashSet::new());
        }
        let hashes: Vec<Vec<u8>> =
            sqlx::query_scalar("SELECT content_hash FROM flow_delivery WHERE state = 'active'")
                .fetch_all(self.pool())
                .await?;
        Ok(hashes
            .into_iter()
            .filter_map(|hash| hash.try_into().ok())
            .collect())
    }

    /// Record cancellation only if this still is the exact current item.
    /// #1076: the item is the tuple; `provider` (where the bytes come from)
    /// is not part of it, so a re-offer that only swapped the provider ticket
    /// is still the same item.
    pub async fn cancel_flow_grant(&self, grant: &FlowGrant) -> Result<bool> {
        if self.flow_recovery.pending() {
            return Ok(false);
        }
        let result = sqlx::query(
            "UPDATE flow_delivery SET state = 'cancelled'
             WHERE pairing_id = ? AND queue_sequence = ? AND lease_token = ?
               AND content_hash = ? AND state = 'active'",
        )
        .bind(&grant.pairing_id)
        .bind(grant.queue_sequence)
        .bind(&grant.lease_token)
        .bind(&grant.content_hash)
        .execute(self.pool())
        .await?;
        Ok(result.rows_affected() == 1)
    }

    /// Record the first terminal result only. The history trigger shares this CAS.
    pub async fn fail_flow_grant(
        &self,
        grant: &FlowGrant,
        reason: &str,
        class: &str,
        retry_after_ms: Option<u64>,
    ) -> Result<bool> {
        if self.flow_recovery.pending() {
            return Ok(false);
        }
        let result = sqlx::query(
            "UPDATE flow_delivery SET state = 'failed', failure_reason = ?, failure_class = ?, retry_after_ms = ?
             WHERE pairing_id = ? AND queue_sequence = ? AND lease_token = ?
               AND content_hash = ? AND state = 'active'",
        )
        .bind(reason)
        .bind(class)
        .bind(retry_ms(retry_after_ms)?)
        .bind(&grant.pairing_id)
        .bind(grant.queue_sequence)
        .bind(&grant.lease_token)
        .bind(&grant.content_hash)
        .execute(self.pool())
        .await?;
        Ok(result.rows_affected() == 1)
    }

    /// A new lease can fail disk verification before taking over an existing receipt.
    /// Only record the new attempt if that exact completed snapshot is still current.
    pub async fn fail_flow_rebind(
        &self,
        grant: &FlowGrant,
        expected_snap: &DbGrantSnapshot,
        reason: &str,
        class: &str,
        retry_after_ms: Option<u64>,
    ) -> Result<bool> {
        if expected_snap.state != FlowGrantState::Completed
            || grant.content_hash != expected_snap.content_hash
            || grant.lease_token == expected_snap.lease_token
        {
            return Ok(false);
        }
        let result = sqlx::query(
            "INSERT INTO flow_failure (pairing_id, queue_sequence, lease_token, failure_reason, failure_class, retry_after_ms)
             SELECT pairing_id, queue_sequence, ?, ?, ?, ? FROM flow_delivery
             WHERE pairing_id = ? AND queue_sequence = ? AND lease_token = ?
               AND content_hash = ? AND state = 'completed' AND receipt_id = ?
             ON CONFLICT(pairing_id, queue_sequence, lease_token) DO NOTHING",
        )
        .bind(&grant.lease_token)
        .bind(reason)
        .bind(class)
        .bind(retry_ms(retry_after_ms)?)
        .bind(&grant.pairing_id)
        .bind(grant.queue_sequence)
        .bind(&expected_snap.lease_token)
        .bind(&grant.content_hash)
        .bind(&expected_snap.receipt_id)
        .execute(self.pool())
        .await?;
        Ok(result.rows_affected() == 1)
    }

    /// Called once before accepting offers. A process restart has lost all fetch owners.
    pub async fn converge_inflight_grants_on_boot(&self) -> Result<u64> {
        self.flow_recovery.pending.store(true, Ordering::Release);
        self.finish_pending_flow_recovery().await
    }

    /// A failed or cancelled write leaves recovery pending. Never bulk-fail
    /// active rows again after a concurrent fresh offer has passed this gate.
    async fn finish_pending_flow_recovery(&self) -> Result<u64> {
        if !self.flow_recovery.pending() {
            return Ok(0);
        }
        let _guard = self.flow_recovery.writer.lock().await;
        if !self.flow_recovery.pending() {
            return Ok(0);
        }
        // An abandoned sqlx worker must not execute a late bulk UPDATE after
        // the next writer opens the gate. Roll back on cancellation.
        let mut tx = self.begin_immediate().await?;
        let result = sqlx::query(
            "UPDATE flow_delivery SET state = 'failed', failure_reason = 'fetch_failed',
                failure_class = 'transient', retry_after_ms = ? WHERE state = 'active'",
        )
        .bind(FLOW_RETRY_AFTER_MS as i64)
        .execute(&mut *tx)
        .await?;
        tx.commit().await?;
        self.flow_recovery.pending.store(false, Ordering::Release);
        Ok(result.rows_affected())
    }

    /// Peer-scoped, read-only lookup for both current and superseded failures.
    pub async fn flow_failure(
        &self,
        node_id: &[u8],
        pairing_id: &str,
        queue_sequence: i64,
        lease_token: &str,
    ) -> Result<Option<FlowFailure>> {
        if self.flow_recovery.pending() {
            let interrupted: bool = sqlx::query_scalar(
                "SELECT EXISTS(SELECT 1 FROM flow_delivery f JOIN pairing p ON p.id = f.pairing_id
                 WHERE p.node_id = ? AND f.pairing_id = ? AND f.queue_sequence = ?
                   AND f.lease_token = ? AND f.state = 'active')",
            )
            .bind(node_id)
            .bind(pairing_id)
            .bind(queue_sequence)
            .bind(lease_token)
            .fetch_one(self.pool())
            .await?;
            if interrupted && self.flow_recovery.pending() {
                return Ok(Some(FlowFailure {
                    failure_reason: "fetch_failed".into(),
                    failure_class: "transient".into(),
                    retry_after_ms: Some(FLOW_RETRY_AFTER_MS),
                }));
            }
        }
        let row: Option<(String, String, Option<i64>)> = sqlx::query_as(
            "SELECT f.failure_reason, f.failure_class, f.retry_after_ms
             FROM flow_failure f JOIN pairing p ON p.id = f.pairing_id
             WHERE p.node_id = ? AND f.pairing_id = ? AND f.queue_sequence = ? AND f.lease_token = ?",
        )
        .bind(node_id)
        .bind(pairing_id)
        .bind(queue_sequence)
        .bind(lease_token)
        .fetch_optional(self.pool())
        .await?;
        Ok(
            row.map(|(failure_reason, failure_class, retry)| FlowFailure {
                failure_reason,
                failure_class,
                retry_after_ms: retry.map(|ms| ms as u64),
            }),
        )
    }

    /// Atomically record a receipt after the original is materialized. The
    /// exact active tuple is rechecked here, so cancellation/supersession —
    /// or the pairing record having been deleted — can never receive a
    /// completion receipt. #1076: the provider is not rechecked.
    pub async fn complete_flow_grant(&self, grant: &FlowGrant, receipt_id: &str) -> Result<bool> {
        if self.flow_recovery.pending() {
            return Ok(false);
        }
        let result = sqlx::query(
            "UPDATE flow_delivery SET state = 'completed', receipt_id = ?
             WHERE pairing_id = ? AND queue_sequence = ? AND lease_token = ?
               AND content_hash = ? AND state = 'active'",
        )
        .bind(receipt_id)
        .bind(&grant.pairing_id)
        .bind(grant.queue_sequence)
        .bind(&grant.lease_token)
        .bind(&grant.content_hash)
        .execute(self.pool())
        .await?;
        Ok(result.rows_affected() == 1)
    }

    /// 去重快路（NET-20 / #2149 / #2264）单事务完成（无配对写入的兼容入口）。
    pub async fn complete_flow_grant_with_source(
        &self,
        grant: &FlowGrant,
        receipt_id: &str,
        file_name: &str,
        source_kind: &str,
        source_album: Option<String>,
        now_ms: i64,
    ) -> Result<FlowDuplicateCompleteOutcome> {
        self.complete_flow_grant_with_source_and_pair(
            grant,
            receipt_id,
            file_name,
            source_kind,
            source_album,
            None,
            now_ms,
        )
        .await
    }

    /// 去重快路（NET-20 / #2149 / #2264）单事务完成（无额外磁盘复核回调的兼容入口）。
    #[allow(clippy::too_many_arguments)]
    pub async fn complete_flow_grant_with_source_and_pair(
        &self,
        grant: &FlowGrant,
        receipt_id: &str,
        file_name: &str,
        source_kind: &str,
        source_album: Option<String>,
        pair: Option<&crate::AssetPair>,
        now_ms: i64,
    ) -> Result<FlowDuplicateCompleteOutcome> {
        self.complete_flow_grant_verified_with_source_and_pair(
            grant,
            receipt_id,
            file_name,
            source_kind,
            source_album,
            pair,
            now_ms,
            |_, _, _| true,
        )
        .await
    }

    /// #2480：带 `BEGIN IMMEDIATE` 提交门实盘复核回调的单事务去重完成：
    /// 1. 在同一写事务内直接查 `asset` 主行优先，仅主行缺失时再回退查 `asset_alias`；
    /// 2. 在持写事务锁期间调用 `confirm_disk(&asset_hash, &rel_path, bytes)` 复核相对可信根的轻量
    ///    `fstatat` 身份，失配即回滚并返回 [`FlowDuplicateCompleteOutcome::AssetMissing`]；
    /// 3. 原子将 `state = 'active'` 跃迁为 `'completed'` 并写入 `asset_source` / 可选 `asset_pair`。
    #[allow(clippy::too_many_arguments)]
    pub async fn complete_flow_grant_verified_with_source_and_pair<F>(
        &self,
        grant: &FlowGrant,
        receipt_id: &str,
        file_name: &str,
        source_kind: &str,
        source_album: Option<String>,
        pair: Option<&crate::AssetPair>,
        now_ms: i64,
        confirm_disk: F,
    ) -> Result<FlowDuplicateCompleteOutcome>
    where
        F: FnOnce(&[u8], &str, i64) -> bool,
    {
        if self.flow_recovery.pending() {
            return Ok(FlowDuplicateCompleteOutcome::GrantNotActive);
        }
        let mut tx = self.begin_immediate().await?;

        let direct: Option<(Vec<u8>, String, i64)> =
            sqlx::query_as("SELECT hash, rel_path, bytes FROM asset WHERE hash = ?1")
                .bind(&grant.content_hash)
                .fetch_optional(&mut *tx)
                .await?;
        let resolved = match direct {
            Some(found) => Some(found),
            None => {
                let alias: Option<(Vec<u8>,)> =
                    sqlx::query_as("SELECT new_hash FROM asset_alias WHERE old_hash = ?1")
                        .bind(&grant.content_hash)
                        .fetch_optional(&mut *tx)
                        .await?;
                match alias {
                    Some((target,)) => {
                        sqlx::query_as("SELECT hash, rel_path, bytes FROM asset WHERE hash = ?1")
                            .bind(&target)
                            .fetch_optional(&mut *tx)
                            .await?
                    }
                    None => None,
                }
            }
        };
        let Some((asset_hash, rel_path, asset_bytes)) = resolved else {
            return Ok(FlowDuplicateCompleteOutcome::AssetMissing);
        };
        if !confirm_disk(&asset_hash, &rel_path, asset_bytes) {
            return Ok(FlowDuplicateCompleteOutcome::AssetMissing);
        }

        let updated = sqlx::query(
            "UPDATE flow_delivery SET state = 'completed', receipt_id = ?
             WHERE pairing_id = ? AND queue_sequence = ? AND lease_token = ?
               AND content_hash = ? AND state = 'active'",
        )
        .bind(receipt_id)
        .bind(&grant.pairing_id)
        .bind(grant.queue_sequence)
        .bind(&grant.lease_token)
        .bind(&grant.content_hash)
        .execute(&mut *tx)
        .await?;
        if updated.rows_affected() != 1 {
            return Ok(FlowDuplicateCompleteOutcome::GrantNotActive);
        }

        let albums_changed = crate::source_repo::record_source_delivery_tx(
            &mut tx,
            &crate::AssetSource {
                hash: asset_hash,
                rel_path,
                src_device: grant.node_id.clone(),
                file_name: file_name.to_string(),
                source_kind: source_kind.to_string(),
                source_album,
                added_at: now_ms,
            },
        )
        .await?;

        let pair_changed = match pair {
            Some(p) => crate::source_repo::upsert_asset_pair_tx(&mut tx, p).await?,
            None => false,
        };

        tx.commit().await?;
        Ok(FlowDuplicateCompleteOutcome::Completed {
            albums_changed,
            pair_changed,
        })
    }

    /// #2480：健康已完成元组单事务重绑（`NET-22`）：
    /// - 核对 `(state='completed', old_lease_token, old_receipt_id, content_hash)` 并**保留原 `receipt_id`**；
    /// - 在 `BEGIN IMMEDIATE` 事务内直查 `asset` 优先于 `asset_alias`，并通过 `confirm_disk` 复核实盘物理身份；
    /// - 同事务写入 `asset_source`（及来源相册）与可选 `asset_pair`。
    #[allow(clippy::too_many_arguments)]
    pub async fn rebind_completed_flow_grant_with_source_and_pair<F>(
        &self,
        grant: &FlowGrant,
        expected_snap: &DbGrantSnapshot,
        file_name: &str,
        source_kind: &str,
        source_album: Option<String>,
        pair: Option<&crate::AssetPair>,
        now_ms: i64,
        confirm_disk: F,
    ) -> Result<FlowRebindOutcome>
    where
        F: FnOnce(&[u8], &str, i64) -> bool,
    {
        if expected_snap.state != FlowGrantState::Completed {
            return Ok(FlowRebindOutcome::SnapshotMismatch);
        }
        let Some(expected_receipt_id) = expected_snap.receipt_id.as_deref() else {
            return Ok(FlowRebindOutcome::SnapshotMismatch);
        };
        let mut tx = self.begin_immediate().await?;

        let direct: Option<(Vec<u8>, String, i64)> =
            sqlx::query_as("SELECT hash, rel_path, bytes FROM asset WHERE hash = ?1")
                .bind(&grant.content_hash)
                .fetch_optional(&mut *tx)
                .await?;
        let resolved = match direct {
            Some(found) => Some(found),
            None => {
                let alias: Option<(Vec<u8>,)> =
                    sqlx::query_as("SELECT new_hash FROM asset_alias WHERE old_hash = ?1")
                        .bind(&grant.content_hash)
                        .fetch_optional(&mut *tx)
                        .await?;
                match alias {
                    Some((target,)) => {
                        sqlx::query_as("SELECT hash, rel_path, bytes FROM asset WHERE hash = ?1")
                            .bind(&target)
                            .fetch_optional(&mut *tx)
                            .await?
                    }
                    None => None,
                }
            }
        };
        let Some((asset_hash, rel_path, asset_bytes)) = resolved else {
            return Ok(FlowRebindOutcome::AssetMissing);
        };
        if !confirm_disk(&asset_hash, &rel_path, asset_bytes) {
            return Ok(FlowRebindOutcome::AssetMissing);
        }

        let updated = sqlx::query(
            "UPDATE flow_delivery
             SET lease_token = ?1, provider = ?2, last_resumed_ms = ?3,
                 source = ?9, source_kind = ?10, source_album = ?11, capture_at_ms = ?12
             WHERE pairing_id = ?4 AND queue_sequence = ?5
               AND state = 'completed'
               AND lease_token = ?6
               AND receipt_id = ?7
               AND content_hash = ?8",
        )
        .bind(&grant.lease_token)
        .bind(&grant.provider)
        .bind(now_ms)
        .bind(&grant.pairing_id)
        .bind(grant.queue_sequence)
        .bind(&expected_snap.lease_token)
        .bind(expected_receipt_id)
        .bind(&expected_snap.content_hash)
        .bind(&grant.source)
        .bind(&grant.source_kind)
        .bind(&grant.source_album)
        .bind(grant.capture_at_ms)
        .execute(&mut *tx)
        .await?;
        if updated.rows_affected() != 1 {
            return Ok(FlowRebindOutcome::SnapshotMismatch);
        }

        let albums_changed = crate::source_repo::record_source_delivery_tx(
            &mut tx,
            &crate::AssetSource {
                hash: asset_hash,
                rel_path,
                src_device: grant.node_id.clone(),
                file_name: file_name.to_string(),
                source_kind: source_kind.to_string(),
                source_album,
                added_at: now_ms,
            },
        )
        .await?;

        let pair_changed = match pair {
            Some(p) => crate::source_repo::upsert_asset_pair_tx(&mut tx, p).await?,
            None => false,
        };

        tx.commit().await?;
        Ok(FlowRebindOutcome::Rebound {
            albums_changed,
            pair_changed,
        })
    }

    /// #2480：已证坏件的 `completed` 行绑定旧快照 CAS 重开为干净 `active`（清 `receipt_id = NULL`）。
    ///
    /// 仅由携带有效 `provider` 的明确 `flow.offer` 所有者在通过容量准入后调用，绝不误伤并发产生的新终态。
    pub async fn reopen_corrupt_completed_flow_grant_cas(
        &self,
        grant: &FlowGrant,
        expected_snap: &DbGrantSnapshot,
        now_ms: i64,
    ) -> Result<bool> {
        self.finish_pending_flow_recovery().await?;
        if expected_snap.state != FlowGrantState::Completed {
            return Ok(false);
        }
        let Some(expected_receipt_id) = expected_snap.receipt_id.as_deref() else {
            return Ok(false);
        };
        let result = sqlx::query(
            "UPDATE flow_delivery
             SET lease_token = ?1,
                 provider = ?2,
                 file_name = ?3,
                 media_type = ?4,
                 state = 'active',
                 receipt_id = NULL,
                 last_resumed_ms = ?5,
                 source = ?6,
                 source_kind = ?7,
                 source_album = ?8,
                 capture_at_ms = ?9,
                 pair_group_id = ?10,
                 pair_role = ?11,
                 pair_kind = ?12,
                 pair_primary_hash = ?13
             WHERE pairing_id = ?14 AND queue_sequence = ?15
               AND state = 'completed'
               AND lease_token = ?16
               AND receipt_id = ?17
               AND content_hash = ?18",
        )
        .bind(&grant.lease_token)
        .bind(&grant.provider)
        .bind(&grant.file_name)
        .bind(&grant.media_type)
        .bind(now_ms)
        .bind(&grant.source)
        .bind(&grant.source_kind)
        .bind(&grant.source_album)
        .bind(grant.capture_at_ms)
        .bind(&grant.pair_group_id)
        .bind(&grant.pair_role)
        .bind(&grant.pair_kind)
        .bind(&grant.pair_primary_hash)
        .bind(&grant.pairing_id)
        .bind(grant.queue_sequence)
        .bind(&expected_snap.lease_token)
        .bind(expected_receipt_id)
        .bind(&expected_snap.content_hash)
        .execute(self.pool())
        .await?;
        Ok(result.rows_affected() == 1)
    }

    /// The receipt adapter reads only completed rows; active/cancelled work
    /// is intentionally indistinguishable from no receipt at all.
    pub async fn flow_receipt(
        &self,
        node_id: &[u8],
        pairing_id: &str,
        queue_sequence: i64,
    ) -> Result<Option<FlowReceipt>> {
        let row = sqlx::query(
            "SELECT f.receipt_id, f.pairing_id, f.lease_token, f.content_hash
             FROM flow_delivery f JOIN pairing p ON p.id = f.pairing_id
             WHERE p.node_id = ? AND f.pairing_id = ? AND f.queue_sequence = ?
               AND f.state = 'completed'",
        )
        .bind(node_id)
        .bind(pairing_id)
        .bind(queue_sequence)
        .fetch_optional(self.pool())
        .await?;
        Ok(row.map(|row| FlowReceipt {
            receipt_id: row.get("receipt_id"),
            pairing_id: row.get("pairing_id"),
            lease_token: row.get("lease_token"),
            content_hash: row.get("content_hash"),
        }))
    }
}

fn wall_clock_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn flow_grant_from_row(row: sqlx::sqlite::SqliteRow) -> FlowGrant {
    FlowGrant {
        node_id: row.get("node_id"),
        queue_sequence: row.get("queue_sequence"),
        pairing_id: row.get("pairing_id"),
        lease_token: row.get("lease_token"),
        content_hash: row.get("content_hash"),
        file_name: row.get("file_name"),
        media_type: row.get("media_type"),
        provider: row.get("provider"),
        state: FlowGrantState::from_db(row.get::<String, _>("state").as_str()),
        receipt_id: row.get("receipt_id"),
        source: row.get("source"),
        source_kind: row.get("source_kind"),
        source_album: row.get("source_album"),
        capture_at_ms: row.get("capture_at_ms"),
        pair_group_id: row.get("pair_group_id"),
        pair_role: row.get("pair_role"),
        pair_kind: row.get("pair_kind"),
        pair_primary_hash: row.get("pair_primary_hash"),
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashSet;

    use super::{FlowGrant, FlowGrantState};
    use crate::{Db, DepartedBy, Pairing, Role};

    async fn paired_db(id: &str) -> Db {
        let db = Db::open_in_memory().await.unwrap();
        pair(&db, id).await;
        db
    }

    async fn pair(db: &Db, id: &str) {
        let p = Pairing {
            id: id.into(),
            node_id: vec![9; 32],
            role: Role::Member,
            paired_at: 1,
        };
        db.accept_pairing(&p.node_id, "phone", &p).await.unwrap();
    }

    fn grant(hash: u8, state: FlowGrantState, sequence: i64) -> FlowGrant {
        FlowGrant {
            node_id: vec![9; 32],
            queue_sequence: sequence,
            pairing_id: "pairing".into(),
            lease_token: format!("lease-{sequence}"),
            content_hash: vec![hash; 32],
            file_name: format!("{sequence}.jpg"),
            media_type: "image/jpeg".into(),
            provider: "provider".into(),
            state,
            receipt_id: None,
            source: "auto".into(),
            source_kind: None,
            source_album: None,
            capture_at_ms: 0,
            pair_group_id: None,
            pair_role: None,
            pair_kind: None,
            pair_primary_hash: None,
        }
    }

    #[tokio::test]
    async fn folder_meta_legacy_insert_defaults_and_state_updates_preserve_metadata() {
        let db = paired_db("pairing").await;
        sqlx::query("INSERT INTO flow_delivery (pairing_id, queue_sequence, lease_token, content_hash, file_name, media_type, provider, state) VALUES ('pairing', 1, 'lease-1', zeroblob(32), '1.jpg', 'image/jpeg', 'provider', 'active')")
            .execute(db.pool()).await.unwrap();
        let meta = || {
            sqlx::query_as::<_, (Option<String>, Option<String>, i64)>("SELECT source_kind, source_album, capture_at_ms FROM flow_delivery WHERE queue_sequence=1").fetch_one(db.pool())
        };
        assert_eq!(meta().await.unwrap(), (None, None, 0));
        let mut g = grant(0, FlowGrantState::Active, 1);
        sqlx::query("UPDATE flow_delivery SET source_kind='folder', source_album='Film', capture_at_ms=1234567890123").execute(db.pool()).await.unwrap();
        let expected = (
            Some("folder".to_string()),
            Some("Film".to_string()),
            1234567890123,
        );
        assert!(db.touch_active_flow_grant(&g, 123).await.unwrap());
        assert_eq!(meta().await.unwrap(), expected);
        assert!(db.cancel_flow_grant(&g).await.unwrap());
        assert_eq!(meta().await.unwrap(), expected);
        g = db
            .flow_grant(&g.node_id, &g.pairing_id, 1)
            .await
            .unwrap()
            .unwrap();
        g.state = FlowGrantState::Active;
        db.upsert_flow_grant(&g).await.unwrap();
        assert!(db.complete_flow_grant(&g, "receipt").await.unwrap());
        assert_eq!(meta().await.unwrap(), expected);
        g.lease_token = "lease-2".into();
        assert!(db.rebind_completed_flow_grant(&g).await.unwrap());
        assert_eq!(meta().await.unwrap(), expected);
    }

    #[tokio::test]
    async fn failed_lease_cannot_be_revived_by_reoffer() {
        let db = paired_db("pairing").await;
        let g = grant(1, FlowGrantState::Active, 1);
        db.upsert_flow_grant(&g).await.unwrap();
        sqlx::query("UPDATE flow_delivery SET state='failed', failure_reason='storage_full', failure_class='permanent'")
            .execute(db.pool()).await.unwrap();
        db.upsert_flow_grant(&g).await.unwrap();
        assert!(!db.complete_flow_grant(&g, "late").await.unwrap());
        let state: String = sqlx::query_scalar("SELECT state FROM flow_delivery")
            .fetch_one(db.pool())
            .await
            .unwrap();
        assert_eq!(state, "failed");
    }

    #[tokio::test]
    async fn wal_reads_last_committed_failure_while_writer_holds_next_attempt() {
        let dir = tempfile::tempdir().unwrap();
        let db = Db::open(&dir.path().join("index.sqlite")).await.unwrap();
        pair(&db, "pairing").await;
        let g = grant(1, FlowGrantState::Active, 1);
        db.upsert_flow_grant(&g).await.unwrap();
        assert!(db
            .fail_flow_grant(&g, "storage_full", "permanent", None)
            .await
            .unwrap());
        let mut tx = db.begin_immediate().await.unwrap();
        sqlx::query("UPDATE flow_delivery SET state='active', lease_token='next', failure_reason=NULL, failure_class=NULL")
            .execute(&mut *tx).await.unwrap();
        // Warm the second connection before measuring only the two snapshot reads.
        let reader = db.pool().acquire().await.unwrap();
        drop(reader);
        tokio::time::timeout(std::time::Duration::from_millis(100), async {
            let row = db
                .flow_grant_by_sequence(&g.node_id, "pairing", 1)
                .await
                .unwrap()
                .unwrap();
            assert_eq!(row.state, FlowGrantState::Failed);
            assert_eq!(row.lease_token, g.lease_token);
            assert_eq!(
                db.flow_failure(&g.node_id, "pairing", 1, &row.lease_token)
                    .await
                    .unwrap()
                    .unwrap()
                    .failure_reason,
                "storage_full"
            );
        })
        .await
        .expect("snapshot reads must not wait for commit");
        tx.rollback().await.unwrap();
    }

    #[tokio::test]
    async fn history_write_failure_rolls_back_the_terminal_cas() {
        let db = paired_db("pairing").await;
        let g = grant(1, FlowGrantState::Active, 1);
        db.upsert_flow_grant(&g).await.unwrap();
        sqlx::query("CREATE TRIGGER reject_history BEFORE INSERT ON flow_failure BEGIN SELECT RAISE(ABORT, 'write failed'); END")
            .execute(db.pool()).await.unwrap();
        let err = db
            .fail_flow_grant(&g, "storage_full", "permanent", None)
            .await
            .unwrap_err();
        assert!(err.to_string().contains("write failed"));
        assert!(db
            .flow_failure(&g.node_id, "pairing", 1, &g.lease_token)
            .await
            .unwrap()
            .is_none());
        assert_eq!(
            db.flow_grant(&g.node_id, "pairing", 1).await.unwrap(),
            Some(g)
        );
    }

    #[tokio::test]
    async fn terminal_cas_has_one_winner_even_on_separate_wal_connections() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("index.sqlite");
        let db = Db::open(&path).await.unwrap();
        pair(&db, "pairing").await;
        let g = grant(1, FlowGrantState::Active, 1);
        db.upsert_flow_grant(&g).await.unwrap();
        let other = Db::open(&path).await.unwrap();
        let (success, failure) = tokio::join!(
            db.complete_flow_grant(&g, "winner"),
            other.fail_flow_grant(&g, "storage_full", "permanent", None),
        );
        let success = success.unwrap();
        assert_ne!(success, failure.unwrap());
        assert!(!db.complete_flow_grant(&g, "late").await.unwrap());
        assert!(!db
            .fail_flow_grant(&g, "fetch_failed", "transient", Some(2000))
            .await
            .unwrap());
        let row = db
            .flow_grant(&g.node_id, "pairing", 1)
            .await
            .unwrap()
            .unwrap();
        let failed = db
            .flow_failure(&g.node_id, "pairing", 1, &g.lease_token)
            .await
            .unwrap();
        assert_eq!(row.receipt_id.as_deref(), success.then_some("winner"));
        assert_eq!(
            failed.map(|f| f.failure_reason),
            (!success).then(|| "storage_full".to_owned())
        );
    }

    #[tokio::test]
    async fn deferred_boot_recovery_covers_more_than_the_cache_and_does_not_retire_new_offers() {
        let db = paired_db("pairing").await;
        sqlx::query("WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n<1025)
            INSERT INTO flow_delivery (pairing_id,queue_sequence,lease_token,content_hash,file_name,media_type,provider,state)
            SELECT 'pairing',n,'old',zeroblob(32),'photo','image/jpeg','ticket','active' FROM seq")
            .execute(db.pool()).await.unwrap();
        sqlx::query("CREATE TRIGGER full BEFORE INSERT ON flow_failure BEGIN SELECT RAISE(ABORT,'full'); END")
            .execute(db.pool()).await.unwrap();
        assert!(db.converge_inflight_grants_on_boot().await.is_err());
        let a = grant(1, FlowGrantState::Active, 1);
        let b = grant(2, FlowGrantState::Active, 1025);
        assert!(db.upsert_flow_grant(&a).await.is_err());
        for g in [&a, &b] {
            let old = db
                .flow_grant(&g.node_id, "pairing", g.queue_sequence)
                .await
                .unwrap()
                .unwrap();
            assert_eq!(old.state, FlowGrantState::Failed);
            assert!(!db.cancel_flow_grant(&old).await.unwrap());
            assert!(!db.complete_flow_grant(&old, "late").await.unwrap());
            assert!(!db
                .fail_flow_grant(&old, "storage_full", "permanent", None)
                .await
                .unwrap());
            assert!(db
                .flow_failure(&[8; 32], "pairing", g.queue_sequence, "old")
                .await
                .unwrap()
                .is_none());
        }
        sqlx::query("DROP TRIGGER full")
            .execute(db.pool())
            .await
            .unwrap();
        let (first, second) = tokio::join!(db.upsert_flow_grant(&a), db.upsert_flow_grant(&b));
        first.unwrap();
        second.unwrap();
        for g in [&a, &b] {
            assert_eq!(
                db.flow_grant(&g.node_id, "pairing", g.queue_sequence)
                    .await
                    .unwrap()
                    .as_ref(),
                Some(g)
            );
            assert_eq!(
                db.flow_failure(&g.node_id, "pairing", g.queue_sequence, "old")
                    .await
                    .unwrap()
                    .unwrap()
                    .failure_reason,
                "fetch_failed"
            );
        }
    }

    #[tokio::test]
    async fn boot_converges_only_active_and_retains_peer_scoped_history_across_restarts() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("index.sqlite");
        let db = Db::open(&path).await.unwrap();
        pair(&db, "pairing").await;
        let interrupted = grant(1, FlowGrantState::Active, 1);
        let done = grant(2, FlowGrantState::Active, 2);
        let cancelled = grant(3, FlowGrantState::Active, 3);
        let failed = grant(4, FlowGrantState::Active, 4);
        for g in [&interrupted, &done, &cancelled, &failed] {
            db.upsert_flow_grant(g).await.unwrap();
        }
        assert!(db.complete_flow_grant(&done, "kept").await.unwrap());
        assert!(db.cancel_flow_grant(&cancelled).await.unwrap());
        assert!(db
            .fail_flow_grant(&failed, "storage_full", "permanent", None)
            .await
            .unwrap());
        db.close().await;
        let db = Db::open(&path).await.unwrap();
        assert_eq!(db.converge_inflight_grants_on_boot().await.unwrap(), 1);
        assert_eq!(db.converge_inflight_grants_on_boot().await.unwrap(), 0);
        let peer = &[9; 32];
        for (seq, state) in [
            (1, FlowGrantState::Failed),
            (2, FlowGrantState::Completed),
            (3, FlowGrantState::Cancelled),
            (4, FlowGrantState::Failed),
        ] {
            assert_eq!(
                db.flow_grant_by_sequence(peer, "pairing", seq)
                    .await
                    .unwrap()
                    .unwrap()
                    .state,
                state
            );
        }
        assert!(db.active_flow_content_hashes().await.unwrap().is_empty());
        let mut fresh = interrupted.clone();
        fresh.lease_token = "next".into();
        db.upsert_flow_grant(&fresh).await.unwrap();
        db.upsert_flow_grant(&interrupted).await.unwrap();
        assert!(!db
            .fail_flow_grant(&interrupted, "storage_full", "permanent", None)
            .await
            .unwrap());
        assert_eq!(
            db.flow_grant(peer, "pairing", 1).await.unwrap(),
            Some(fresh.clone())
        );
        assert!(db.complete_flow_grant(&fresh, "fresh").await.unwrap());
        db.close().await;
        let db = Db::open(&path).await.unwrap();
        assert_eq!(
            db.flow_failure(peer, "pairing", 1, "lease-1")
                .await
                .unwrap(),
            Some(super::FlowFailure {
                failure_reason: "fetch_failed".into(),
                failure_class: "transient".into(),
                retry_after_ms: Some(2000),
            })
        );
        assert_eq!(
            db.flow_failure(peer, "pairing", 4, "lease-4")
                .await
                .unwrap(),
            Some(super::FlowFailure {
                failure_reason: "storage_full".into(),
                failure_class: "permanent".into(),
                retry_after_ms: None,
            })
        );
        assert!(db
            .flow_failure(&[8; 32], "pairing", 1, "lease-1")
            .await
            .unwrap()
            .is_none());
        assert!(db
            .flow_failure(peer, "pairing", 1, "next")
            .await
            .unwrap()
            .is_none());
        db.remove_pairing(peer, None, DepartedBy::Owner, 1)
            .await
            .unwrap();
        let count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM flow_failure")
            .fetch_one(db.pool())
            .await
            .unwrap();
        assert_eq!(count, 0);
    }

    #[tokio::test]
    async fn failed_rebind_preserves_receipt_and_blocks_replay_of_failed_token() {
        let db = paired_db("pairing").await;
        let mut g = grant(1, FlowGrantState::Active, 1);
        db.upsert_flow_grant(&g).await.unwrap();
        assert!(db.complete_flow_grant(&g, "receipt").await.unwrap());
        let old = db
            .flow_grant(&g.node_id, "pairing", 1)
            .await
            .unwrap()
            .unwrap();
        let snap = super::DbGrantSnapshot::from(&old);
        assert!(!db
            .fail_flow_rebind(&g, &snap, "storage_failed", "transient", Some(2000))
            .await
            .unwrap());
        g.lease_token = "new".into();
        assert!(db
            .fail_flow_rebind(&g, &snap, "storage_failed", "transient", Some(2000))
            .await
            .unwrap());
        assert!(!db
            .fail_flow_rebind(&g, &snap, "storage_full", "permanent", None)
            .await
            .unwrap());
        assert!(!db.rebind_completed_flow_grant(&g).await.unwrap());
        assert!(!db
            .reopen_corrupt_completed_flow_grant_cas(&g, &snap, 1)
            .await
            .unwrap());
        assert_eq!(
            db.flow_grant(&g.node_id, "pairing", 1).await.unwrap(),
            Some(old)
        );
        assert_eq!(
            db.flow_failure(&g.node_id, "pairing", 1, "new")
                .await
                .unwrap()
                .unwrap()
                .failure_reason,
            "storage_failed"
        );
        g.lease_token = "fresh".into();
        assert!(db.rebind_completed_flow_grant(&g).await.unwrap());
        g.lease_token = "late".into();
        assert!(!db
            .fail_flow_rebind(&g, &snap, "storage_full", "permanent", None)
            .await
            .unwrap());
    }

    /// #1272：电脑端记下每一张是怎么来的（自动备份 / 手动挑选）。
    /// 反证：upsert 不写 source 列（落成默认 'auto'），picked 断言变红。
    #[tokio::test]
    async fn a_grant_records_how_the_phone_came_to_send_it() {
        let db = paired_db("pairing").await;
        let auto = grant(1, FlowGrantState::Active, 1);
        let mut picked = grant(2, FlowGrantState::Active, 2);
        picked.source = "picked".into();
        db.upsert_flow_grant(&auto).await.unwrap();
        db.upsert_flow_grant(&picked).await.unwrap();

        let read = |seq| {
            let db = db.clone();
            async move {
                db.flow_grant(&[9; 32], "pairing", seq)
                    .await
                    .unwrap()
                    .unwrap()
                    .source
            }
        };
        assert_eq!(read(1).await, "auto");
        assert_eq!(read(2).await, "picked");
    }

    /// #1272：库找不到时只读数「手选、已送达」的张数：只数手选 + 已完成，自动备份的、没完成的不数；
    /// 文件不在 / 打不开 ⇒ None。反证：去掉 `source = 'picked'` 条件 → 把自动备份的也数进去，红。
    #[tokio::test]
    async fn counts_completed_picked_grants_read_only() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("index.sqlite");
        let db = Db::open(&path).await.unwrap();
        pair(&db, "pairing").await;
        let auto = grant(1, FlowGrantState::Active, 1);
        let mut picked_done = grant(2, FlowGrantState::Active, 2);
        picked_done.source = "picked".into();
        let mut picked_done_too = grant(3, FlowGrantState::Active, 3);
        picked_done_too.source = "picked".into();
        let mut picked_open = grant(4, FlowGrantState::Active, 4);
        picked_open.source = "picked".into();
        for g in [&auto, &picked_done, &picked_done_too, &picked_open] {
            db.upsert_flow_grant(g).await.unwrap();
        }
        for g in [&auto, &picked_done, &picked_done_too] {
            assert!(db.complete_flow_grant(g, "receipt").await.unwrap());
        }
        assert_eq!(super::completed_picked_count_at(&path).await, Some(2));
        assert_eq!(
            super::completed_picked_count_at(&dir.path().join("missing.sqlite")).await,
            None
        );
    }

    #[tokio::test]
    async fn active_flow_content_hashes_excludes_completed_and_cancelled_grants() {
        let db = paired_db("pairing").await;
        db.upsert_flow_grant(&grant(1, FlowGrantState::Active, 1))
            .await
            .unwrap();
        db.upsert_flow_grant(&grant(2, FlowGrantState::Cancelled, 2))
            .await
            .unwrap();
        db.upsert_flow_grant(&grant(3, FlowGrantState::Completed, 3))
            .await
            .unwrap();

        assert_eq!(
            db.active_flow_content_hashes().await.unwrap(),
            HashSet::from([[1; 32]]),
            "only an active Flow grant may keep a flow-blobs hash alive"
        );
    }

    /// #1117：重新配对 = 新配对记录。旧记录删除时它的回执一起删；新 id 拥有
    /// 独立的序号空间，旧 id 再也查不到。
    /// 反证：去掉 flow_delivery 的 ON DELETE CASCADE，旧回执断言变红。
    #[tokio::test]
    async fn a_rejoin_gets_a_fresh_sequence_space_and_old_receipts_go_with_the_old_pairing() {
        let db = paired_db("before-rejoin").await;
        let mut old = grant(1, FlowGrantState::Completed, 1);
        old.pairing_id = "before-rejoin".into();
        db.upsert_flow_grant(&old).await.unwrap();
        db.remove_pairing(&[9; 32], None, DepartedBy::Device, 1)
            .await
            .unwrap();
        pair(&db, "after-rejoin").await;

        let mut renewed = grant(2, FlowGrantState::Active, 1);
        renewed.pairing_id = "after-rejoin".into();
        db.upsert_flow_grant(&renewed).await.unwrap();

        assert_eq!(
            db.flow_grant(&old.node_id, &old.pairing_id, 1)
                .await
                .unwrap(),
            None,
            "the old pairing's receipts were deleted with it"
        );
        assert_eq!(
            db.flow_grant(&renewed.node_id, &renewed.pairing_id, 1)
                .await
                .unwrap(),
            Some(renewed)
        );
    }

    /// 别的设备拿着这次配对的 id 查不到它的交付记录。
    #[tokio::test]
    async fn another_device_cannot_read_this_pairings_grants() {
        let db = paired_db("pairing").await;
        db.upsert_flow_grant(&grant(1, FlowGrantState::Completed, 1))
            .await
            .unwrap();
        assert!(db
            .flow_grant(&[8; 32], "pairing", 1)
            .await
            .unwrap()
            .is_none());
        assert!(db
            .flow_receipt(&[8; 32], "pairing", 1)
            .await
            .unwrap()
            .is_none());
    }

    /// #413 §6: 超过期限没续传的 active grant 才算过期；completed/cancelled
    /// 永不出现在结果里，刚续传（重新 offer）过的也不算。
    #[tokio::test]
    async fn stale_active_grants_are_selected_by_their_last_resume_time_only() {
        let db = paired_db("pairing").await;
        db.upsert_flow_grant_at(&grant(1, FlowGrantState::Active, 1), 1_000)
            .await
            .unwrap();
        db.upsert_flow_grant_at(&grant(2, FlowGrantState::Active, 2), 5_000)
            .await
            .unwrap();
        db.upsert_flow_grant_at(&grant(3, FlowGrantState::Cancelled, 3), 1_000)
            .await
            .unwrap();
        db.upsert_flow_grant_at(&grant(4, FlowGrantState::Completed, 4), 1_000)
            .await
            .unwrap();

        let stale = db.stale_active_flow_grants(2_000).await.unwrap();
        assert_eq!(stale, vec![grant(1, FlowGrantState::Active, 1)]);

        // Re-offering the same tuple is the resume signal: it refreshes the clock.
        db.upsert_flow_grant_at(&grant(1, FlowGrantState::Active, 1), 9_000)
            .await
            .unwrap();
        assert!(db.stale_active_flow_grants(2_000).await.unwrap().is_empty());

        // A status-driven respawn refreshes it too, but only for an active row.
        assert!(db
            .touch_active_flow_grant(&grant(2, FlowGrantState::Active, 2), 20_000)
            .await
            .unwrap());
        assert!(!db
            .touch_active_flow_grant(&grant(3, FlowGrantState::Active, 3), 20_000)
            .await
            .unwrap());
        assert_eq!(
            db.stale_active_flow_grants(10_000).await.unwrap(),
            vec![grant(1, FlowGrantState::Active, 1)]
        );
    }

    /// #1076: a re-offer that only swaps the provider ticket is the same item.
    /// A fetch still holding the old provider can complete it or cancel it.
    #[tokio::test]
    async fn complete_and_cancel_ignore_a_replaced_provider() {
        let db = paired_db("pairing").await;
        let old = grant(1, FlowGrantState::Active, 1);
        let mut reoffered = old.clone();
        reoffered.provider = "provider-2".into();

        db.upsert_flow_grant(&old).await.unwrap();
        db.upsert_flow_grant(&reoffered).await.unwrap();
        assert!(db.complete_flow_grant(&old, "receipt").await.unwrap());

        let other = grant(2, FlowGrantState::Active, 2);
        let mut other_reoffered = other.clone();
        other_reoffered.provider = "provider-2".into();
        db.upsert_flow_grant(&other).await.unwrap();
        db.upsert_flow_grant(&other_reoffered).await.unwrap();
        assert!(db.cancel_flow_grant(&other).await.unwrap());

        // Counter-proof: the tuple still guards — another lease cannot finish it.
        let third = grant(3, FlowGrantState::Active, 3);
        db.upsert_flow_grant(&third).await.unwrap();
        let mut stranger = third.clone();
        stranger.lease_token = "lease-other".into();
        assert!(!db.complete_flow_grant(&stranger, "receipt").await.unwrap());
    }

    /// 配对记录被删后，在途拉取再也拿不到回执：记录已随配对级联删除。
    #[tokio::test]
    async fn a_deleted_pairing_can_never_receive_a_completion() {
        let db = paired_db("pairing").await;
        let g = grant(1, FlowGrantState::Active, 1);
        db.upsert_flow_grant(&g).await.unwrap();
        db.remove_pairing(&[9; 32], None, DepartedBy::Owner, 1)
            .await
            .unwrap();
        assert!(!db.complete_flow_grant(&g, "receipt").await.unwrap());
        assert!(db.active_flow_content_hashes().await.unwrap().is_empty());
    }

    #[tokio::test]
    async fn index_health_check_answers_on_an_open_index() {
        let db = Db::open_in_memory().await.unwrap();
        db.index_health_check().await.unwrap();
        // Counter-proof: a closed index must not report healthy.
        db.pool().close().await;
        assert!(db.index_health_check().await.is_err());
    }

    #[tokio::test]
    async fn complete_flow_grant_with_source_is_atomic_on_missing_asset_and_cancelled_grant() {
        use super::FlowDuplicateCompleteOutcome;

        let db = paired_db("pairing").await;
        let g_missing = grant(0x55, FlowGrantState::Active, 10);
        db.upsert_flow_grant(&g_missing).await.unwrap();

        // 1. 资产已不在库中：不得标记 completed，也不得写 asset_source
        assert_eq!(
            db.complete_flow_grant_with_source(
                &g_missing,
                "rcpt-missing",
                "10.jpg",
                "library",
                Some("Trip".into()),
                1000,
            )
            .await
            .unwrap(),
            FlowDuplicateCompleteOutcome::AssetMissing
        );
        assert_eq!(
            db.flow_grant(&[9; 32], "pairing", 10)
                .await
                .unwrap()
                .unwrap()
                .state,
            FlowGrantState::Active
        );

        // 插入真实资产后：
        db.insert_asset(&crate::Asset {
            hash: vec![0x55; 32],
            rel_path: "originals/dev/p.jpg".into(),
            media_type: "image/jpeg".into(),
            bytes: 128,
            taken_at: Some(100),
            width: None,
            height: None,
            src_device: vec![1; 32],
            added_at: 100,
            thumb_state: 0,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        })
        .await
        .unwrap();

        // 2. 已取消的 grant 输掉竞态时：不得写入假设备来源或相册
        let g_cancelled = grant(0x55, FlowGrantState::Cancelled, 11);
        db.upsert_flow_grant(&g_cancelled).await.unwrap();
        assert_eq!(
            db.complete_flow_grant_with_source(
                &g_cancelled,
                "rcpt-cancel",
                "11.jpg",
                "picked",
                Some("Trip".into()),
                1001,
            )
            .await
            .unwrap(),
            FlowDuplicateCompleteOutcome::GrantNotActive
        );
        assert!(db.list_asset_sources(&[0x55; 32]).await.unwrap().is_empty());
        assert_eq!(db.albums_rev().await.unwrap(), 0);

        // 3. active grant + 资产存在：同一事务完成回执、登记来源并创建来源相册
        assert_eq!(
            db.complete_flow_grant_with_source(
                &g_missing,
                "rcpt-ok",
                "10.jpg",
                "picked",
                Some("Trip".into()),
                1002,
            )
            .await
            .unwrap(),
            FlowDuplicateCompleteOutcome::Completed {
                albums_changed: true,
                pair_changed: false,
            }
        );
        assert_eq!(
            db.flow_receipt(&[9; 32], "pairing", 10)
                .await
                .unwrap()
                .unwrap()
                .receipt_id,
            "rcpt-ok"
        );
        let sources = db.list_asset_sources(&[0x55; 32]).await.unwrap();
        assert_eq!(sources.len(), 1);
        assert_eq!(sources[0].src_device, vec![9; 32]);
        assert_eq!(sources[0].source_album.as_deref(), Some("Trip"));
    }

    /// #2264：去重快路同事务原子写入 `asset_pair`（失败回滚保 `active` 可重试；成功则回执与配对同事务落地），
    /// 且 `FlowGrant` 完整持久化/还原 `pair_*` 字段。
    #[tokio::test]
    async fn complete_flow_grant_with_pair_is_atomic_and_grant_persists_pair_fields() {
        use super::FlowDuplicateCompleteOutcome;
        use crate::{Asset, AssetPair, PairKind};

        let db = paired_db("pairing").await;
        let primary_hash = vec![0xA1; 32];
        let companion_hash = vec![0xB2; 32];
        let missing_primary_hash = vec![0xCC; 32];

        db.insert_asset(&Asset {
            hash: primary_hash.clone(),
            rel_path: "originals/dev/IMG_1.HEIC".into(),
            media_type: "image/heic".into(),
            bytes: 2048,
            taken_at: Some(100),
            width: Some(4032),
            height: Some(3024),
            src_device: vec![9; 32],
            added_at: 100,
            thumb_state: 0,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        })
        .await
        .unwrap();
        db.insert_asset(&Asset {
            hash: companion_hash.clone(),
            rel_path: "originals/dev/EXISTING_CLIP.MOV".into(),
            media_type: "video/quicktime".into(),
            bytes: 4096,
            taken_at: Some(100),
            width: None,
            height: None,
            src_device: vec![9; 32],
            added_at: 101,
            thumb_state: 0,
            duration_ms: Some(1500),
            thumbhash: None,
            meta_state: 0,
        })
        .await
        .unwrap();

        let mut g = grant(0xB2, FlowGrantState::Active, 42);
        g.file_name = "DIFFERENT_STEM.MOV".into();
        g.media_type = "video/quicktime".into();
        g.pair_group_id = Some("group-42".into());
        g.pair_role = Some("companion".into());
        g.pair_kind = Some("live_photo".into());
        g.pair_primary_hash = Some("a1".repeat(32));
        db.upsert_flow_grant(&g).await.unwrap();

        let reloaded = db
            .flow_grant(&[9; 32], "pairing", 42)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(reloaded.pair_group_id.as_deref(), Some("group-42"));
        assert_eq!(reloaded.pair_role.as_deref(), Some("companion"));
        assert_eq!(reloaded.pair_kind.as_deref(), Some("live_photo"));
        assert_eq!(reloaded.pair_primary_hash, Some("a1".repeat(32)));

        // 反证：若 pair 引用不存在的主图哈希（触发外键约束失败），整笔事务回滚：
        // flow_delivery 必须保持 active，不得出现「grant 已 completed 但 asset_pair 缺失」。
        let bad_pair = AssetPair {
            pair_id: "live:bad".into(),
            pair_kind: PairKind::LivePhoto,
            primary_hash: missing_primary_hash,
            companion_hash: companion_hash.clone(),
            src_device: vec![9; 32],
            created_at: 2000,
        };
        assert!(
            db.complete_flow_grant_with_source_and_pair(
                &g,
                "rcpt-bad",
                "DIFFERENT_STEM.MOV",
                "library",
                None,
                Some(&bad_pair),
                2000,
            )
            .await
            .is_err(),
            "asset_pair 写入失败必须触发事务报错"
        );
        let after_err = db
            .flow_grant(&[9; 32], "pairing", 42)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            after_err.state,
            FlowGrantState::Active,
            "失败回滚后 grant 必须保持 active 以便重试"
        );
        assert!(db
            .flow_receipt(&[9; 32], "pairing", 42)
            .await
            .unwrap()
            .is_none());
        assert!(db
            .list_asset_sources(&companion_hash)
            .await
            .unwrap()
            .is_empty());

        // 正证：合法 pair 在同一事务内把 grant 置为 completed、登记 asset_source 并写入 asset_pair。
        let ok_pair = AssetPair {
            pair_id: "live:ok".into(),
            pair_kind: PairKind::LivePhoto,
            primary_hash: primary_hash.clone(),
            companion_hash: companion_hash.clone(),
            src_device: vec![9; 32],
            created_at: 2001,
        };
        assert_eq!(
            db.complete_flow_grant_with_source_and_pair(
                &g,
                "rcpt-ok-42",
                "DIFFERENT_STEM.MOV",
                "library",
                None,
                Some(&ok_pair),
                2001,
            )
            .await
            .unwrap(),
            FlowDuplicateCompleteOutcome::Completed {
                albums_changed: false,
                pair_changed: true,
            }
        );
        assert_eq!(
            db.flow_receipt(&[9; 32], "pairing", 42)
                .await
                .unwrap()
                .unwrap()
                .receipt_id,
            "rcpt-ok-42"
        );
        let stored_pair = db
            .get_pair_by_primary(&primary_hash)
            .await
            .unwrap()
            .expect("asset_pair must be written atomically");
        assert_eq!(stored_pair.companion_hash, companion_hash);
    }

    /// #2480：健康已完成元组单事务重绑保留原 `receipt_id` 且受 `confirm_disk` 与旧快照 CAS 守护；
    /// 坏件重开 CAS 严格比对 `(state, lease_token, receipt_id, content_hash)`，不误伤并发终态。
    #[tokio::test]
    async fn rebind_and_reopen_cas_enforce_snapshot_and_disk_confirm() {
        use super::{DbGrantSnapshot, FlowRebindOutcome};
        use crate::Asset;

        let db = paired_db("pairing").await;
        let hash = vec![0x77; 32];
        db.insert_asset(&Asset {
            hash: hash.clone(),
            rel_path: "originals/dev/77.jpg".into(),
            media_type: "image/jpeg".into(),
            bytes: 256,
            taken_at: Some(100),
            width: None,
            height: None,
            src_device: vec![9; 32],
            added_at: 100,
            thumb_state: 0,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        })
        .await
        .unwrap();

        let g1 = grant(0x77, FlowGrantState::Active, 70);
        db.upsert_flow_grant(&g1).await.unwrap();
        assert!(db.complete_flow_grant(&g1, "rcpt-orig-70").await.unwrap());
        let completed = db
            .flow_grant(&[9; 32], "pairing", 70)
            .await
            .unwrap()
            .unwrap();
        let snap1 = DbGrantSnapshot::from(&completed);

        let mut g2 = g1.clone();
        g2.lease_token = "lease-70-v2".into();
        g2.provider = "provider-v2".into();

        // 磁盘复核拒绝 ⇒ 事务回滚，原 lease/receipt/asset_source 一字未动。
        assert_eq!(
            db.rebind_completed_flow_grant_with_source_and_pair(
                &g2,
                &snap1,
                "70.jpg",
                "library",
                Some("AlbumA".into()),
                None,
                5000,
                |_, _, _| false,
            )
            .await
            .unwrap(),
            FlowRebindOutcome::AssetMissing
        );
        assert_eq!(
            db.flow_grant(&[9; 32], "pairing", 70)
                .await
                .unwrap()
                .unwrap()
                .lease_token,
            "lease-70"
        );
        assert!(db.list_asset_sources(&hash).await.unwrap().is_empty());

        // 磁盘复核通过 ⇒ 保留原 receipt_id，更新 lease/provider，同事务写 asset_source 与相册。
        assert_eq!(
            db.rebind_completed_flow_grant_with_source_and_pair(
                &g2,
                &snap1,
                "70.jpg",
                "library",
                Some("AlbumA".into()),
                None,
                5001,
                |h, rel, bytes| h == hash.as_slice()
                    && rel == "originals/dev/77.jpg"
                    && bytes == 256,
            )
            .await
            .unwrap(),
            FlowRebindOutcome::Rebound {
                albums_changed: true,
                pair_changed: false,
            }
        );
        let rebound = db
            .flow_grant(&[9; 32], "pairing", 70)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(rebound.lease_token, "lease-70-v2");
        assert_eq!(rebound.receipt_id.as_deref(), Some("rcpt-orig-70"));
        assert_eq!(db.list_asset_sources(&hash).await.unwrap().len(), 1);

        // 用过期快照 snap1 尝试 CAS 重开 ⇒ 必须被拒（0 行受影响）。
        let mut g3 = g2.clone();
        g3.lease_token = "lease-70-v3".into();
        g3.provider = "provider-v3".into();
        assert!(!db
            .reopen_corrupt_completed_flow_grant_cas(&g3, &snap1, 5002)
            .await
            .unwrap());

        // 用最新快照 CAS 重开 ⇒ 翻为 active 且清空 receipt_id。
        let snap2 = DbGrantSnapshot::from(&rebound);
        assert!(db
            .reopen_corrupt_completed_flow_grant_cas(&g3, &snap2, 5003)
            .await
            .unwrap());
        let reopened = db
            .flow_grant(&[9; 32], "pairing", 70)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(reopened.state, FlowGrantState::Active);
        assert_eq!(reopened.receipt_id, None);
        assert_eq!(reopened.lease_token, "lease-70-v3");
    }
}
