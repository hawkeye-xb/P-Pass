//! Connection pool wrapper + embedded migrations.

use std::collections::HashMap;
use std::path::Path;
use std::str::FromStr;
use std::sync::{Arc, RwLock};

use sqlx::sqlite::{SqliteConnectOptions, SqlitePool, SqlitePoolOptions};

use crate::{Pairing, PairingVault, Result, StorageError, VaultAlignment};

/// #1117：有效配对记录的内存副本，键为 NodeId。授权判定只读它，不查库。
/// 所有 `Db` 克隆共享同一份；只有 `device_repo` 里的配对写方法会改它。
/// 正本：没有 [`PairingVault`] 时是库本身；有时是 vault（#1115，macOS 钥匙串），
/// 库里的 `pairing` 表只是镜像，副本只从 vault 加载（见 `pairing_vault.rs`）。
pub(crate) type PairingIndex = Arc<RwLock<HashMap<Vec<u8>, Pairing>>>;

/// Embedded migrations — the schema ships inside the binary, so a daemon
/// upgrade migrates the index on first open.
pub(crate) static MIGRATOR: sqlx::migrate::Migrator = sqlx::migrate!("./migrations");

/// Handle to the index database. Cheap to clone (wraps a pool).
#[derive(Clone)]
pub struct Db {
    pool: SqlitePool,
    pub(crate) flow_recovery: Arc<crate::flow_delivery_repo::FlowRecovery>,
    pairings: PairingIndex,
    /// 配对记录的写入一次只走一个：事务提交和副本更新作为一个整体，
    /// 并发的配对 / 删除不会让副本与库的先后顺序不一致。
    pairing_writes: Arc<tokio::sync::Mutex<()>>,
    /// #1115：配对记录正本。`None` = 库就是正本（Windows / Linux / 测试沙盒）。
    vault: Option<Arc<dyn PairingVault>>,
}

impl Db {
    /// Open (creating if missing) the index at `path` and run migrations.
    pub async fn open(path: &Path) -> Result<Db> {
        let opts = SqliteConnectOptions::new()
            .filename(path)
            .create_if_missing(true)
            // WAL: readers (timeline) don't block the writer (ingest).
            .journal_mode(sqlx::sqlite::SqliteJournalMode::Wal)
            .foreign_keys(true);
        Self::with_options(opts).await
    }

    /// In-memory database for tests. `max_connections(1)` because every
    /// new connection to `sqlite::memory:` would be a *different* empty DB.
    pub async fn open_in_memory() -> Result<Db> {
        let opts = SqliteConnectOptions::from_str("sqlite::memory:")
            .expect("static connection string")
            .foreign_keys(true);
        // #1505：私有 `:memory:` 单连接池必须关闭 acquire 前 ping 与空闲/寿终回收，
        // 避免外层取消 `acquire()` 时丢弃唯一连接并关闭整座内存库（`no such table`）。
        // 严禁后续在此处添加 `before_acquire` / `after_connect` 钩子，否则会重新引入
        // 可取消的 `.await` 窗口，导致取消后连环关闭唯一连接而丢表。
        let pool = SqlitePoolOptions::new()
            .max_connections(1)
            .test_before_acquire(false)
            .idle_timeout(None)
            .max_lifetime(None)
            .connect_with(opts)
            .await?;
        Self::ready(pool).await
    }

    /// #1115：打开库，配对记录正本在 `vault`。先按正本对齐镜像，再从正本加载内存副本。
    /// 读正本失败 ⇒ `Err`（调用方拒绝启动），不回退到镜像。
    pub async fn open_with_vault(
        path: &Path,
        vault: Arc<dyn PairingVault>,
    ) -> Result<(Db, VaultAlignment)> {
        let opts = SqliteConnectOptions::new()
            .filename(path)
            .create_if_missing(true)
            .journal_mode(sqlx::sqlite::SqliteJournalMode::Wal)
            .foreign_keys(true);
        let pool = SqlitePoolOptions::new().connect_with(opts).await?;
        Self::ready_with_vault(pool, vault).await
    }

    /// 测试用：内存库 + 指定的正本。
    pub async fn open_in_memory_with_vault(
        vault: Arc<dyn PairingVault>,
    ) -> Result<(Db, VaultAlignment)> {
        let opts = SqliteConnectOptions::from_str("sqlite::memory:")
            .expect("static connection string")
            .foreign_keys(true);
        // #1505：同 `open_in_memory`，私有 `:memory:` 单连接池禁止 acquire 前 ping 与
        // 空闲/寿终回收；严禁后续添加 `before_acquire` / `after_connect` 钩子，否则会
        // 重新引入可取消 `.await` 窗口导致取消后连环关闭唯一连接而丢表。
        let pool = SqlitePoolOptions::new()
            .max_connections(1)
            .test_before_acquire(false)
            .idle_timeout(None)
            .max_lifetime(None)
            .connect_with(opts)
            .await?;
        Self::ready_with_vault(pool, vault).await
    }

    async fn with_options(opts: SqliteConnectOptions) -> Result<Db> {
        let pool = SqlitePoolOptions::new().connect_with(opts).await?;
        Self::ready(pool).await
    }

    /// 迁移，然后从库加载配对记录的内存副本（库就是正本）。
    async fn ready(pool: SqlitePool) -> Result<Db> {
        run_migrations(&pool).await?;
        let db = Db {
            pool,
            flow_recovery: Arc::default(),
            pairings: Arc::default(),
            pairing_writes: Arc::default(),
            vault: None,
        };
        let all = db.list_pairings().await?;
        db.replace_pairing_index(all);
        Ok(db)
    }

    async fn ready_with_vault(
        pool: SqlitePool,
        vault: Arc<dyn PairingVault>,
    ) -> Result<(Db, VaultAlignment)> {
        run_migrations(&pool).await?;
        let db = Db {
            pool,
            flow_recovery: Arc::default(),
            pairings: Arc::default(),
            pairing_writes: Arc::default(),
            vault: Some(vault),
        };
        let authority = db.vault_call(|v| v.load_all()).await?;
        let alignment = db.align_mirror(&authority).await?;
        db.replace_pairing_index(authority);
        Ok((db, alignment))
    }

    /// 正本的同步调用放进 blocking 线程（钥匙串读写是同步 Security 调用，毫秒级）。
    /// 没有正本时不会被调到。
    pub(crate) async fn vault_call<T, F>(&self, f: F) -> Result<T>
    where
        T: Send + 'static,
        F: FnOnce(&dyn PairingVault) -> std::result::Result<T, String> + Send + 'static,
    {
        let vault = Arc::clone(self.vault.as_ref().expect("vault_call 只在有正本时调用"));
        let location = vault.location();
        match tokio::task::spawn_blocking(move || f(vault.as_ref())).await {
            Ok(Ok(v)) => Ok(v),
            Ok(Err(detail)) => Err(StorageError::Vault { location, detail }),
            Err(e) => Err(StorageError::Vault {
                location,
                detail: format!("调用线程失败：{e}"),
            }),
        }
    }

    pub(crate) fn has_vault(&self) -> bool {
        self.vault.is_some()
    }

    pub(crate) async fn pairing_write_guard(&self) -> tokio::sync::MutexGuard<'_, ()> {
        self.pairing_writes.lock().await
    }

    pub(crate) fn pairing_index(&self) -> &PairingIndex {
        &self.pairings
    }

    fn replace_pairing_index(&self, all: Vec<Pairing>) {
        let mut index = self.pairings.write().unwrap_or_else(|e| e.into_inner());
        *index = all.into_iter().map(|p| (p.node_id.clone(), p)).collect();
    }

    /// 关掉连接池（等在用的连接归还后关闭）。之后这个 `Db` 的任何查询都会失败。
    pub async fn close(&self) {
        self.pool.close().await;
    }

    /// 返回当前连接池 `(总连接数, 空闲连接数)`，用于并发取消与连接归还确定性测试同步。
    pub fn pool_counts(&self) -> (u32, usize) {
        (self.pool.size(), self.pool.num_idle())
    }

    pub(crate) fn pool(&self) -> &SqlitePool {
        &self.pool
    }

    /// 开启 `BEGIN IMMEDIATE` 写事务：在事务起点即经 SQLite `busy_timeout` 排队获取写锁，
    /// 避免多连接池下「先 `SELECT` 拿读快照、再 `UPDATE/INSERT` 升级写锁」触发 `SQLITE_BUSY_SNAPSHOT`。
    pub(crate) async fn begin_immediate(&self) -> Result<sqlx::Transaction<'_, sqlx::Sqlite>> {
        Ok(self.pool.begin_with("BEGIN IMMEDIATE").await?)
    }
}

/// 在事务外临时关闭外键约束后执行嵌入式迁移，完成后无条件恢复 `PRAGMA foreign_keys = ON`。
/// 原因：SQLite 禁止在事务内修改 `foreign_keys`，而 `sqlx-sqlite` 的迁移总是在事务内执行，
/// 0015 重建被 `pairing` 外键引用的 `device_profile` 表必须在迁移前关闭外键检查。
async fn run_migrations(pool: &SqlitePool) -> Result<()> {
    let mut conn = pool.acquire().await?;
    sqlx::query("PRAGMA foreign_keys = OFF")
        .execute(&mut *conn)
        .await?;
    let res = MIGRATOR.run(&mut *conn).await;
    let restore = sqlx::query("PRAGMA foreign_keys = ON")
        .execute(&mut *conn)
        .await;
    res?;
    restore?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// #1237：编进程序的迁移脚本一律是 LF。校验值按原始字节算，CRLF 检出（Windows 的
    /// core.autocrlf）编出的程序会拒绝 LF 检出编出的程序建的库，反之亦然。
    /// 反证：把任一 `.sql` 转成 CRLF 再编译 → 红。
    #[test]
    fn embedded_migrations_have_lf_line_endings() {
        for m in MIGRATOR.iter() {
            assert!(
                !m.sql.as_str().contains('\r'),
                "迁移 {} ({}) 含 CR：检查 .gitattributes 的 *.sql eol=lf",
                m.version,
                m.description
            );
        }
    }

    /// #1044：新版本建过的库被旧版本打开 = 库里有本二进制不认识的
    /// migration。这一种失败要能被认出来（daemon 输出 keyed 错误）。
    #[tokio::test]
    async fn a_library_from_a_newer_version_is_recognised() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("index.sqlite");
        let db = Db::open(&path).await.unwrap();
        sqlx::query(
            "INSERT INTO _sqlx_migrations (version, description, success, checksum, execution_time)
             VALUES (99999, 'from the future', 1, x'00', 0)",
        )
        .execute(db.pool())
        .await
        .unwrap();
        db.pool().close().await;

        let err = Db::open(&path)
            .await
            .err()
            .expect("must refuse a newer schema");
        assert!(err.is_schema_newer_than_binary(), "{err}");
        assert!(!crate::StorageError::InvalidCursor.is_schema_newer_than_binary());
    }

    /// #2149：验证 0016 终局迁移对存量 0015 老库的升级回填与二次打开幂等性。
    #[tokio::test]
    async fn migration_0016_backfills_legacy_assets_and_reopens_idempotently() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("index.sqlite");
        let opts = SqliteConnectOptions::new()
            .filename(&path)
            .create_if_missing(true)
            .journal_mode(sqlx::sqlite::SqliteJournalMode::Wal)
            .foreign_keys(true);
        let pool = SqlitePoolOptions::new()
            .max_connections(1)
            .connect_with(opts)
            .await
            .unwrap();

        // 1. 先只跑到 0015，构造升级前的真实老库与存量 asset 行。
        let pre_0016 = sqlx::migrate::Migrator {
            migrations: std::borrow::Cow::Owned(
                MIGRATOR
                    .migrations
                    .iter()
                    .filter(|m| m.version < 16)
                    .cloned()
                    .collect(),
            ),
            ignore_missing: MIGRATOR.ignore_missing,
            locking: MIGRATOR.locking,
            no_tx: MIGRATOR.no_tx,
            ..sqlx::migrate::Migrator::DEFAULT
        };
        {
            let mut conn = pool.acquire().await.unwrap();
            sqlx::query("PRAGMA foreign_keys = OFF")
                .execute(&mut *conn)
                .await
                .unwrap();
            pre_0016.run(&mut *conn).await.unwrap();
            sqlx::query("PRAGMA foreign_keys = ON")
                .execute(&mut *conn)
                .await
                .unwrap();
        }

        let h1 = vec![0x11u8; 32];
        let h2 = vec![0x22u8; 32];
        let d1 = vec![0xA1u8; 32];
        let d2 = vec![0xB2u8; 32];
        for (h, rel, dev, added) in [
            (
                &h1,
                "originals/a1a1a1a1/2026/07/IMG_0001.HEIC",
                &d1,
                1_750_000_001_000i64,
            ),
            (&h2, "originals/flat.jpg", &d2, 1_750_000_002_000i64),
        ] {
            sqlx::query(
                "INSERT INTO asset (
                     hash, rel_path, media_type, bytes, taken_at, width, height,
                     src_device, added_at, thumb_state
                 ) VALUES (?, ?, 'image/jpeg', 1234, 1750000000000, 800, 600, ?, ?, 1)",
            )
            .bind(h)
            .bind(rel)
            .bind(dev)
            .bind(added)
            .execute(&pool)
            .await
            .unwrap();
        }
        pool.close().await;

        // 2. 用当前二进制打开老库，触发 0016 迁移与存量 asset_source 回填。
        let db = Db::open(&path).await.expect("upgrade 0015 -> 0016");
        let a1 = db.get_asset(&h1).await.unwrap().expect("h1 preserved");
        assert_eq!(a1.duration_ms, None);
        assert_eq!(a1.thumbhash, None);
        assert_eq!(a1.meta_state, 0);
        assert_eq!(a1.thumb_state, 1, "既有 thumb_state 保持不变");
        assert_eq!(db.albums_rev().await.unwrap(), 0);

        let s1 = db.list_asset_sources(&h1).await.unwrap();
        assert_eq!(s1.len(), 1);
        assert_eq!(s1[0].rel_path, "originals/a1a1a1a1/2026/07/IMG_0001.HEIC");
        assert_eq!(s1[0].file_name, "IMG_0001.HEIC");
        assert_eq!(s1[0].src_device, d1);
        assert_eq!(s1[0].source_kind, "library");
        assert_eq!(s1[0].source_album, None);
        assert_eq!(s1[0].added_at, 1_750_000_001_000);

        let s2 = db.list_asset_sources(&h2).await.unwrap();
        assert_eq!(s2.len(), 1);
        assert_eq!(s2[0].file_name, "flat.jpg");
        db.close().await;

        // 3. 再次打开同一数据库，验证迁移幂等、不重复生成记录。
        let db_again = Db::open(&path).await.expect("reopen migrated 0016 db");
        assert_eq!(db_again.list_asset_sources(&h1).await.unwrap().len(), 1);
        assert_eq!(db_again.list_asset_sources(&h2).await.unwrap().len(), 1);
    }

    /// #2264：验证 0017 迁移对存量 0016 老库的平滑升级——保留全部 M1 字段与 `asset_pair` 语义，
    /// 新增的 `motion_offset` / `motion_bytes` / `motion_kind` 初始均为 `NULL`，可读写且二次打开幂等。
    #[tokio::test]
    async fn migration_0017_upgrades_0016_db_preserving_rows_and_pairs() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("index.sqlite");
        let opts = SqliteConnectOptions::new()
            .filename(&path)
            .create_if_missing(true)
            .journal_mode(sqlx::sqlite::SqliteJournalMode::Wal)
            .foreign_keys(true);
        let pool = SqlitePoolOptions::new()
            .max_connections(1)
            .connect_with(opts)
            .await
            .unwrap();

        let pre_0017 = sqlx::migrate::Migrator {
            migrations: std::borrow::Cow::Owned(
                MIGRATOR
                    .migrations
                    .iter()
                    .filter(|m| m.version < 17)
                    .cloned()
                    .collect(),
            ),
            ignore_missing: MIGRATOR.ignore_missing,
            locking: MIGRATOR.locking,
            no_tx: MIGRATOR.no_tx,
            ..sqlx::migrate::Migrator::DEFAULT
        };
        {
            let mut conn = pool.acquire().await.unwrap();
            sqlx::query("PRAGMA foreign_keys = OFF")
                .execute(&mut *conn)
                .await
                .unwrap();
            pre_0017.run(&mut *conn).await.unwrap();
            sqlx::query("PRAGMA foreign_keys = ON")
                .execute(&mut *conn)
                .await
                .unwrap();
        }

        let still_hash = vec![0x31u8; 32];
        let mov_hash = vec![0x32u8; 32];
        let android_hash = vec![0x33u8; 32];
        let dev = vec![0xA1u8; 32];
        for (h, rel, mime, bytes, dur) in [
            (
                &still_hash,
                "originals/a/IMG_001.HEIC",
                "image/heic",
                10_000i64,
                None::<i64>,
            ),
            (
                &mov_hash,
                "originals/a/IMG_001.MOV",
                "video/quicktime",
                25_000i64,
                Some(1800i64),
            ),
            (
                &android_hash,
                "originals/a/MVIMG_002.jpg",
                "image/jpeg",
                50_000i64,
                None::<i64>,
            ),
        ] {
            sqlx::query(
                "INSERT INTO asset (
                     hash, rel_path, media_type, bytes, taken_at, width, height,
                     src_device, added_at, thumb_state, duration_ms, meta_state
                 ) VALUES (?, ?, ?, ?, 1750000000000, 4032, 3024, ?, 1750000000000, 1, ?, 1)",
            )
            .bind(h)
            .bind(rel)
            .bind(mime)
            .bind(bytes)
            .bind(&dev)
            .bind(dur)
            .execute(&pool)
            .await
            .unwrap();
        }
        sqlx::query(
            "INSERT INTO asset_pair (
                 pair_id, pair_kind, primary_hash, companion_hash, src_device, created_at
             ) VALUES ('legacy-live', 'live_photo', ?, ?, ?, 1750000000000)",
        )
        .bind(&still_hash)
        .bind(&mov_hash)
        .bind(&dev)
        .execute(&pool)
        .await
        .unwrap();
        pool.close().await;

        let db = Db::open(&path).await.expect("upgrade 0016 -> 0017");
        let a_still = db.get_asset(&still_hash).await.unwrap().unwrap();
        assert_eq!(a_still.thumb_state, 1);
        assert_eq!(a_still.meta_state, 1);
        assert_eq!(db.get_asset_motion(&android_hash).await.unwrap(), None);
        let pair = db
            .get_pair_by_primary(&still_hash)
            .await
            .unwrap()
            .expect("existing asset_pair preserved");
        assert_eq!(pair.companion_hash, mov_hash);

        let motion = crate::AssetMotion {
            offset: 30_000,
            bytes: 20_000,
            kind: crate::PairKind::MotionPhoto,
        };
        assert_eq!(
            db.set_asset_motion(&android_hash, Some(&motion))
                .await
                .unwrap(),
            1
        );
        assert_eq!(
            db.get_asset_motion(&android_hash).await.unwrap(),
            Some(motion.clone())
        );
        db.close().await;

        let db_again = Db::open(&path).await.expect("reopen migrated 0017 db");
        assert_eq!(
            db_again.get_asset_motion(&android_hash).await.unwrap(),
            Some(motion)
        );
        assert_eq!(
            db_again.get_pair_by_primary(&still_hash).await.unwrap(),
            Some(pair)
        );
    }

    const INV2_SYNC_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(2);

    async fn wait_pool_counts(
        db: &Db,
        timeout: std::time::Duration,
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
                panic!(
                    "timed out after {timeout:?} waiting for {desc}; last pool_counts={counts:?}"
                );
            }
            tokio::task::yield_now().await;
            let counts = db.pool_counts();
            if predicate(counts.0, counts.1) {
                return counts;
            }
            tokio::time::sleep(std::time::Duration::from_millis(1)).await;
        }
    }

    /// 首次观测到内层 Future 返回 `Poll::Pending` 时即发出就绪信号并保持挂起，
    /// 确保并发竞争任务在外层 `abort()` 前已实际进入连接池等待点且不会抢先退出。
    struct HoldAfterFirstPending<F> {
        inner: std::pin::Pin<Box<F>>,
        ready: Option<tokio::sync::oneshot::Sender<()>>,
        holding: bool,
    }

    impl<F> HoldAfterFirstPending<F> {
        fn new(fut: F, ready: tokio::sync::oneshot::Sender<()>) -> Self {
            Self {
                inner: Box::pin(fut),
                ready: Some(ready),
                holding: false,
            }
        }
    }

    impl<F: std::future::Future> std::future::Future for HoldAfterFirstPending<F> {
        type Output = F::Output;

        fn poll(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
        ) -> std::task::Poll<Self::Output> {
            if self.holding {
                return std::task::Poll::Pending;
            }
            match self.inner.as_mut().poll(cx) {
                std::task::Poll::Ready(out) => std::task::Poll::Ready(out),
                std::task::Poll::Pending => {
                    self.holding = true;
                    if let Some(tx) = self.ready.take() {
                        let _ = tx.send(());
                    }
                    std::task::Poll::Pending
                }
            }
        }
    }

    async fn seed_inv2_db(db: &Db, tag: &str, seed_byte: u8) -> (Vec<u8>, Vec<u8>) {
        let node_id = vec![seed_byte; 32];
        let pairing = Pairing {
            id: format!("pair-{tag}"),
            node_id: node_id.clone(),
            role: crate::Role::Member,
            paired_at: 1_750_000_000_000,
        };
        db.accept_pairing(&node_id, &format!("Device-{tag}"), &pairing)
            .await
            .expect("seed pairing");

        let hash = vec![seed_byte.wrapping_add(1); 32];
        let asset = crate::Asset {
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

        let grant = crate::FlowGrant {
            node_id: node_id.clone(),
            queue_sequence: 1,
            pairing_id: format!("pair-{tag}"),
            lease_token: format!("lease-{tag}"),
            content_hash: hash.clone(),
            file_name: "IMG_0001.jpg".to_string(),
            media_type: "image/jpeg".to_string(),
            provider: format!("provider-{tag}"),
            state: crate::FlowGrantState::Active,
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

    async fn assert_inv2_seed_intact(db: &Db, tag: &str, node_id: &[u8], hash: &[u8]) {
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

    async fn run_50_round_inv2_aborted_write_tx(
        db: &Db,
        tag: &str,
        seed_node: &[u8],
        seed_hash: &[u8],
    ) {
        let pairing_id = format!("pair-{tag}");
        for round in 0..50u8 {
            wait_pool_counts(
                db,
                INV2_SYNC_TIMEOUT,
                "pool_counts == (1, 1) before round",
                |size, idle| size == 1 && idle == 1,
            )
            .await;

            let tmp_node = vec![round.wrapping_add(0x40); 32];
            let tmp_asset = crate::Asset {
                hash: vec![round.wrapping_add(0x80); 32],
                rel_path: format!("originals/{tag}/tmp_{round}.jpg"),
                media_type: "image/jpeg".to_string(),
                bytes: 1024,
                taken_at: Some(1_750_000_100_000),
                width: Some(800),
                height: Some(600),
                src_device: seed_node.to_vec(),
                added_at: 1_750_000_100_000,
                thumb_state: 0,
                duration_ms: None,
                thumbhash: None,
                meta_state: 0,
            };

            let (tx_ready_tx, tx_ready_rx) = tokio::sync::oneshot::channel();
            let db_tx = db.clone();
            let tmp_node_for_tx = tmp_node.clone();
            let tmp_name = format!("TmpUncommitted-{tag}-{round}");
            let tmp_ts = 1_750_000_100_000 + i64::from(round);
            let h_tx = tokio::spawn(async move {
                let mut tx = db_tx
                    .begin_immediate()
                    .await
                    .expect("begin_immediate must succeed");
                let res = sqlx::query(
                    "INSERT INTO device_profile (node_id, name, first_seen_at) VALUES (?, ?, ?)",
                )
                .bind(&tmp_node_for_tx)
                .bind(&tmp_name)
                .bind(tmp_ts)
                .execute(&mut *tx)
                .await
                .expect("uncommitted insert inside active write tx must succeed");
                assert_eq!(
                    res.rows_affected(),
                    1,
                    "uncommitted insert inside active write tx must affect 1 row"
                );
                let _ = tx_ready_tx.send(());
                std::future::pending::<()>().await;
                drop(tx);
            });

            tokio::time::timeout(INV2_SYNC_TIMEOUT, tx_ready_rx)
                .await
                .unwrap_or_else(|_| panic!("round {round}: timed out waiting for tx_ready_rx"))
                .unwrap_or_else(|_| {
                    panic!("round {round}: h_tx exited before uncommitted insert completed")
                });
            assert_eq!(
                db.pool_counts(),
                (1, 0),
                "round {round}: sole connection must remain held by uncommitted write tx"
            );

            let db_asset = db.clone();
            let db_read = db.clone();
            let seed_node_owned = seed_node.to_vec();
            let pairing_id_owned = pairing_id.clone();

            let (write_ready_tx, write_ready_rx) = tokio::sync::oneshot::channel();
            let h_write = tokio::spawn(HoldAfterFirstPending::new(
                async move { db_asset.insert_asset(&tmp_asset).await },
                write_ready_tx,
            ));
            let (read_ready_tx, read_ready_rx) = tokio::sync::oneshot::channel();
            let h_read = tokio::spawn(HoldAfterFirstPending::new(
                async move {
                    db_read
                        .flow_grant(&seed_node_owned, &pairing_id_owned, 1)
                        .await
                },
                read_ready_tx,
            ));

            tokio::time::timeout(INV2_SYNC_TIMEOUT, write_ready_rx)
                .await
                .unwrap_or_else(|_| panic!("round {round}: timed out waiting for write_ready_rx"))
                .unwrap_or_else(|_| {
                    panic!("round {round}: h_write exited before entering pending")
                });
            tokio::time::timeout(INV2_SYNC_TIMEOUT, read_ready_rx)
                .await
                .unwrap_or_else(|_| panic!("round {round}: timed out waiting for read_ready_rx"))
                .unwrap_or_else(|_| panic!("round {round}: h_read exited before entering pending"));

            match round % 3 {
                0 => {
                    h_write.abort();
                    h_read.abort();
                    h_tx.abort();
                }
                1 => {
                    h_tx.abort();
                    h_write.abort();
                    h_read.abort();
                }
                _ => {
                    h_read.abort();
                    h_tx.abort();
                    h_write.abort();
                }
            }

            let (res_tx, res_write, res_read) = tokio::time::timeout(INV2_SYNC_TIMEOUT, async {
                tokio::join!(h_tx, h_write, h_read)
            })
            .await
            .unwrap_or_else(|_| panic!("round {round}: timed out joining aborted tasks"));

            let err_tx = res_tx.expect_err("round h_tx must fail via abort");
            assert!(err_tx.is_cancelled(), "round {round}: h_tx: {err_tx}");
            let err_write = res_write.expect_err("round h_write must fail via abort");
            assert!(
                err_write.is_cancelled(),
                "round {round}: h_write: {err_write}"
            );
            let err_read = res_read.expect_err("round h_read must fail via abort");
            assert!(err_read.is_cancelled(), "round {round}: h_read: {err_read}");

            wait_pool_counts(
                db,
                INV2_SYNC_TIMEOUT,
                "pool_counts == (1, 1) after concurrent tx abort",
                |size, idle| size == 1 && idle == 1,
            )
            .await;

            let rolled_back_count: i64 =
                sqlx::query_scalar("SELECT COUNT(*) FROM device_profile WHERE node_id = ?")
                    .bind(&tmp_node)
                    .fetch_one(db.pool())
                    .await
                    .expect("rollback verification query must succeed");
            assert_eq!(
                rolled_back_count, 0,
                "round {round}: aborted uncommitted write tx must roll back tmp_node"
            );
        }

        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            assert_inv2_seed_intact(db, tag, seed_node, seed_hash).await;

            let post_hash = vec![0xEEu8; 32];
            let post_rel_path = format!("originals/{tag}/post_cancel.jpg");
            let post_asset = crate::Asset {
                hash: post_hash.clone(),
                rel_path: post_rel_path.clone(),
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
            let fetched = db
                .get_asset(&post_hash)
                .await
                .expect("post write readback")
                .expect("post write row must persist");
            assert_eq!(fetched.rel_path, post_rel_path);
        })
        .await
        .expect("pool must neither leak connections nor deadlock within 5s");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn inv2_open_in_memory_survives_50_rounds_of_aborted_write_tx_and_concurrent_queries() {
        let db = Db::open_in_memory().await.expect("open_in_memory");
        let (seed_node, seed_hash) = seed_inv2_db(&db, "inv2-mem", 0x33).await;
        run_50_round_inv2_aborted_write_tx(&db, "inv2-mem", &seed_node, &seed_hash).await;
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn inv2_open_in_memory_with_vault_survives_50_rounds_of_aborted_write_tx_and_concurrent_queries(
    ) {
        let vault = Arc::new(crate::MemoryVault::default());
        let (db, _) = Db::open_in_memory_with_vault(vault)
            .await
            .expect("open_in_memory_with_vault");
        let (seed_node, seed_hash) = seed_inv2_db(&db, "inv2-vault", 0x37).await;
        run_50_round_inv2_aborted_write_tx(&db, "inv2-vault", &seed_node, &seed_hash).await;
    }

    async fn assert_idle_acquire_ready_on_first_poll(db: &Db, label: &str) {
        // 先完成一次 acquire + return_to_pool().await 预热，确保 `num_idle` 递增、入队与
        // semaphore permit 释放全部落定，避免 `pool_counts() == (1, 1)` 与 permit 释放间的瞬时差。
        let mut warmup = db
            .pool
            .acquire()
            .await
            .unwrap_or_else(|e| panic!("{label}: initial acquire failed: {e}"));
        warmup.return_to_pool().await;

        for iter in 0..50usize {
            assert_eq!(
                db.pool_counts(),
                (1, 1),
                "{label} iter {iter}: sole connection must be idle before synchronous poll"
            );
            let mut fut = std::pin::pin!(db.pool.acquire());
            let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
            let mut acquired = match std::future::Future::poll(fut.as_mut(), &mut cx) {
                std::task::Poll::Ready(Ok(conn)) => conn,
                std::task::Poll::Ready(Err(err)) => {
                    panic!("{label} iter {iter}: synchronous pool.acquire() failed: {err}")
                }
                std::task::Poll::Pending => {
                    panic!(
                        "{label} iter {iter}: pool.acquire() returned Poll::Pending on idle pool \
                         (check test_before_acquire/before_acquire/after_connect)"
                    )
                }
            };
            assert_eq!(
                db.pool_counts(),
                (1, 0),
                "{label} iter {iter}: sole connection must be checked out while held"
            );
            acquired.return_to_pool().await;
        }

        assert_eq!(
            db.pool_counts(),
            (1, 1),
            "{label}: sole connection must remain idle after 50 synchronous acquires"
        );
        db.index_health_check()
            .await
            .unwrap_or_else(|e| panic!("{label}: index_health_check failed: {e}"));
    }

    #[tokio::test]
    async fn open_in_memory_idle_acquire_completes_synchronously_on_first_poll() {
        let db = Db::open_in_memory().await.expect("open_in_memory");
        assert_idle_acquire_ready_on_first_poll(&db, "open_in_memory").await;
    }

    #[tokio::test]
    async fn open_in_memory_with_vault_idle_acquire_completes_synchronously_on_first_poll() {
        let vault = Arc::new(crate::MemoryVault::default());
        let (db, _) = Db::open_in_memory_with_vault(vault)
            .await
            .expect("open_in_memory_with_vault");
        assert_idle_acquire_ready_on_first_poll(&db, "open_in_memory_with_vault").await;
    }
}
