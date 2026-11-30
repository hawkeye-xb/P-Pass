//! IDX-06 (#442): background thumbnail pre-generation.
//!
//! 设计文档的入库流程是「blob 落盘 → EXIF → 缩略图 256 + 预览 1024 → 写索引」，
//! 且「全管线低优先级线程池，索引期间不抢用户机器」。在这之前缩略图只在
//! `thumb.get` 里现场生成：照片墙第一次滚到一屏视频，每一格同时起一个
//! qlmanage（#428 卡一屏的主因）。
//!
//! 这里把入库成功的资产投递给 `media_codec::ThumbPool`（低优先级线程，
//! 并发度 = [`PREGEN_WORKERS`]），另有一条启动补齐：daemon 起来后在后台
//! 按时间线从新到旧扫 `thumb_state=0` 的行（以及 `thumb_state=2`，每次
//! 启动重试一次——DESK-35 #441）。
//!
//! 三条硬约束，各有落点：
//! - **不阻塞入库**：[`ThumbPregen::ingested`] 只往无界通道里塞一个
//!   rel_path，永不 await。
//! - **与 `thumb.get` 共用 gate**：生成前走同一个 `ThumbGate::plan`，收尾走
//!   同一个 `settle_generation`。同一 hash 不论谁先到，底层只生成一次；
//!   后到的 `thumb.get` 按 #440 的规矩加入等待或直接回占位图。
//! - **前台优先**：先拿 permit（总数 = 线程池线程数，所以一旦拿到 gate
//!   槽位，池里必有空闲线程立刻开工，`Slot::InFlight.started` 不会因为
//!   排队而失真），再等 `thumb.get` 自己的生成全部结束，才去占槽位。
//!   视频的 ffmpeg / qlmanage 是子进程，不继承线程优先级——所以让路比
//!   降优先级更要紧。

use std::path::Path;
use std::sync::Arc;

use tokio::sync::{mpsc, OwnedSemaphorePermit, Semaphore};

use crate::query::{hash_prefix, settle_generation, GenerationContext, Plan, QueryEngine};

/// Pre-generation concurrency cap. One: a video's first frame is a child
/// process at normal priority, and the whole point is not to compete with
/// the user's machine (or with `thumb.get`) while a library indexes.
pub const PREGEN_WORKERS: usize = 1;

/// Rows per `timeline_page` during the backfill scan (the repo's cap is 1000).
const SCAN_PAGE: u32 = 500;

enum Msg {
    /// An ingest just landed this rel_path in the index.
    Ingested(String),
    /// Scan the whole index for rows still missing thumbs.
    Scan { retry_failed: bool },
}

/// Cheap, cloneable handle the ingest paths hold. Every method is
/// fire-and-forget: none of them can block or fail an ingest.
#[derive(Clone)]
pub struct ThumbPregen {
    tx: mpsc::UnboundedSender<Msg>,
}

impl ThumbPregen {
    /// An ingest succeeded (New / Moved) at `rel_path`. The hash is looked
    /// up by the worker, not here, so the ingest path pays nothing.
    pub fn ingested(&self, rel_path: &str) {
        let _ = self.tx.send(Msg::Ingested(rel_path.to_owned()));
    }

    /// Queue a backfill pass over every `thumb_state=0` row, newest first.
    /// `retry_failed` also retries `thumb_state=2` rows once — the daemon
    /// passes `true` exactly once, at startup (DESK-35 #441).
    pub fn backfill(&self, retry_failed: bool) {
        let _ = self.tx.send(Msg::Scan { retry_failed });
    }
}

struct Worker {
    engine: QueryEngine,
    pool: media_codec::ThumbPool,
    permits: Arc<Semaphore>,
    /// Two overlapping scans would queue every row twice.
    scan_lock: tokio::sync::Mutex<()>,
}

impl QueryEngine {
    /// Start the pre-generation pool (`workers` low-priority threads) and
    /// return the handle the ingest paths use. Must run inside a tokio
    /// runtime. The generator is this engine's — the very function
    /// `thumb.get` calls — so both paths count as one.
    pub fn start_thumb_pregen(&self, workers: usize) -> ThumbPregen {
        let workers = workers.max(1);
        let worker = Arc::new(Worker {
            pool: media_codec::ThumbPool::with_generator(
                workers,
                self.thumbs_root.clone(),
                Arc::clone(&self.generator),
            ),
            engine: self.clone(),
            permits: Arc::new(Semaphore::new(workers)),
            scan_lock: tokio::sync::Mutex::new(()),
        });
        let (tx, mut rx) = mpsc::unbounded_channel();
        tokio::spawn(async move {
            while let Some(msg) = rx.recv().await {
                match msg {
                    Msg::Ingested(rel) => {
                        // Taking the permit here (not in the task) keeps the
                        // number of live tasks bounded by the cap.
                        let Ok(permit) = Arc::clone(&worker.permits).acquire_owned().await else {
                            return;
                        };
                        let w = Arc::clone(&worker);
                        tokio::spawn(async move { w.ingested(&rel, permit).await });
                    }
                    Msg::Scan { retry_failed } => {
                        let w = Arc::clone(&worker);
                        tokio::spawn(async move { w.scan(retry_failed).await });
                    }
                }
            }
        });
        ThumbPregen { tx }
    }
}

impl Worker {
    async fn ingested(&self, rel_path: &str, permit: OwnedSemaphorePermit) {
        let hash = match self.engine.db.hash_at_rel_path(rel_path).await {
            Ok(Some(h)) => h,
            Ok(None) => return, // evicted again before we got here
            Err(e) => {
                tracing::warn!("IDX-06: 预生成查 hash 失败 {rel_path}: {e}");
                return;
            }
        };
        let Ok(hash) = <[u8; 32]>::try_from(hash.as_slice()) else {
            return;
        };
        self.process(hash, false, permit).await;
    }

    async fn scan(self: Arc<Self>, retry_failed: bool) {
        let _only_one = self.scan_lock.lock().await;
        let mut cursor: Option<String> = None;
        let mut queued = 0u64;
        loop {
            let page = match self
                .engine
                .db
                .timeline_page(cursor.as_deref(), SCAN_PAGE)
                .await
            {
                Ok(p) => p,
                Err(e) => {
                    tracing::warn!("IDX-06: 缩略图补齐扫描失败，下次启动再试: {e}");
                    return;
                }
            };
            for asset in &page.assets {
                let wanted = asset.thumb_state == 0 || (retry_failed && asset.thumb_state == 2);
                if !wanted {
                    continue;
                }
                let Ok(hash) = <[u8; 32]>::try_from(asset.hash.as_slice()) else {
                    continue;
                };
                let Ok(permit) = Arc::clone(&self.permits).acquire_owned().await else {
                    return;
                };
                queued += 1;
                // The permit rides into `process`; at most `workers` rows
                // are in flight, and ingests interleave with the scan.
                let w = Arc::clone(&self);
                tokio::spawn(async move { w.process(hash, retry_failed, permit).await });
            }
            match page.next_cursor {
                Some(c) => cursor = Some(c),
                None => break,
            }
        }
        if queued > 0 {
            tracing::info!("IDX-06: 缩略图补齐处理 {queued} 条（retry_failed={retry_failed}）");
        }
        self.scan_legacy_meta(retry_failed).await;
    }

    /// 存量老库低优先级元数据补齐：遍历 `pending_meta_page`，仅用 `core_media::probe_media`
    /// 补齐缺失的 `width` / `height` / `duration_ms`，并从既有 `.256.jpg`（或既有大图缩略图）
    /// 经隔离解码子进程补算 `thumbhash`，绝不批量重编 `.1440.jpg`。
    async fn scan_legacy_meta(self: &Arc<Self>, retry_failed: bool) {
        let mut cursor: Option<String> = None;
        let mut queued = 0u64;
        loop {
            let page = match self
                .engine
                .db
                .pending_meta_page(cursor.as_deref(), SCAN_PAGE, retry_failed)
                .await
            {
                Ok(p) => p,
                Err(e) => {
                    tracing::warn!("IDX-06: 存量元数据补齐扫描失败，下次再试: {e}");
                    return;
                }
            };
            for asset in &page.assets {
                let Ok(hash) = <[u8; 32]>::try_from(asset.hash.as_slice()) else {
                    continue;
                };
                let Ok(permit) = Arc::clone(&self.permits).acquire_owned().await else {
                    return;
                };
                queued += 1;
                let w = Arc::clone(self);
                tokio::spawn(async move { w.process_meta(hash, retry_failed, permit).await });
            }
            match page.next_cursor {
                Some(c) => cursor = Some(c),
                None => break,
            }
        }
        if queued > 0 {
            tracing::info!("IDX-06: 存量元数据补齐处理 {queued} 条（retry_failed={retry_failed}）");
        }
    }

    /// One asset, holding one permit throughout.
    async fn process(&self, hash: [u8; 32], retry_failed: bool, permit: OwnedSemaphorePermit) {
        let _permit = permit;
        let engine = &self.engine;
        // Foreground first: never start while a `thumb.get` generation runs.
        engine.gate.foreground_idle().await;

        let asset = match engine.db.get_asset(&hash).await {
            Ok(Some(a)) => a,
            Ok(None) => return,
            Err(e) => {
                tracing::warn!(hash = %hash_prefix(&hash), "IDX-06: 预生成读资产失败: {e}");
                return;
            }
        };
        // DESK-35 (#441): a `thumb_state=2` row may still have an older
        // build's placeholder JPEGs at the final paths. They look like a
        // cache hit, so the disk check is skipped for it: regenerate, and
        // `settle_generation` purges them if this attempt fails too.
        let legacy_retry = asset.thumb_state == 2;
        if legacy_retry && !retry_failed {
            return;
        }
        // 存量 `thumb_state=1` 资产若因文件移动触发 `ingested`，只要既有 `.256.jpg` 与
        // `.1024.jpg`/`.1440.jpg` 完好，绝不在后台顺手重编 `.1440.jpg`（`1440` 仅按需升级）。
        if asset.thumb_state == 1 && has_usable_thumbs(&engine.thumbs_root, &hash) {
            return;
        }
        if !legacy_retry && both_on_disk(&engine.thumbs_root, &hash) {
            if asset.thumb_state != 1 {
                let _ = engine.db.set_thumb_state(&hash, 1).await;
            }
            return;
        }
        // #1150: same confinement as `thumb.get`.
        let Ok(src) =
            core_index::resolve_in_library_or_missing(&engine.library_root, &asset.rel_path)
        else {
            return;
        };
        let paths_before = media_codec::thumb_paths(&engine.thumbs_root, &hash);
        let preserve_existing_thumbs = asset.thumb_state == 1
            && (tokio::fs::try_exists(&paths_before.t256)
                .await
                .unwrap_or(false)
                || tokio::fs::try_exists(&paths_before.t1024)
                    .await
                    .unwrap_or(false));
        let ctx = GenerationContext::from_asset(&asset, src.clone(), preserve_existing_thumbs);

        // Same gate as `thumb.get`. Nothing below may `.await` before the
        // job is submitted: a waiter's budget runs from the slot's start.
        let tx = match engine.gate.plan(&hash, engine.budget, engine.retry_after) {
            Plan::Spawn { tx, .. } => tx,
            // Someone is generating it, or it failed recently: not ours.
            Plan::Wait { .. } | Plan::Placeholder { .. } => return,
        };
        // A `thumb.get` may have finished this hash between the check above
        // and the reservation — do not generate it a second time.
        if !legacy_retry && both_on_disk(&engine.thumbs_root, &hash) {
            engine.gate.finish(&hash, false, engine.retry_after);
            let _ = tx.send(true);
            return;
        }
        let (reply, result) = tokio::sync::oneshot::channel();
        self.pool.submit_with(hash, src, move |r| {
            let _ = reply.send(r);
        });
        let joined = result
            .await
            .map_err(|_| "pre-generation worker dropped the job".to_string());
        settle_generation(
            &engine.db,
            &engine.gate,
            &engine.thumbs_root,
            &hash,
            ctx,
            joined,
            engine.retry_after,
            tx,
        )
        .await;
    }

    async fn process_meta(&self, hash: [u8; 32], retry_failed: bool, permit: OwnedSemaphorePermit) {
        let _permit = permit;
        let engine = &self.engine;
        // 前台 `thumb.get` 生成期间无条件让路。
        engine.gate.foreground_idle().await;

        let asset = match engine.db.get_asset(&hash).await {
            Ok(Some(a)) => a,
            Ok(None) => return,
            Err(e) => {
                tracing::warn!(hash = %hash_prefix(&hash), "IDX-06: 存量元数据读资产失败: {e}");
                return;
            }
        };
        if asset.thumb_state != 1 {
            return;
        }
        let needs_meta = asset.meta_state == 0
            || (asset.width.is_none() && asset.meta_state != 2)
            || (retry_failed && asset.meta_state == 2);
        if !needs_meta {
            return;
        }

        let need_dims = asset.width.is_none() || asset.height.is_none();
        let need_duration = asset.duration_ms.is_none()
            && (asset.media_type.starts_with("video/")
                || asset.media_type == "application/octet-stream");
        let need_thumbhash = asset.thumbhash.is_none();
        if !need_dims && !need_duration && !need_thumbhash {
            let _ = engine
                .db
                .set_asset_meta(&hash, None, None, None, None, 1)
                .await;
            return;
        }

        let src =
            core_index::resolve_in_library_or_missing(&engine.library_root, &asset.rel_path).ok();
        let thumbs_root = engine.thumbs_root.clone();

        let (probed_w, probed_h, probed_dur, probed_th, sandbox_unavailable, decode_err) =
            tokio::task::spawn_blocking(move || {
                let mut pw = None;
                let mut ph = None;
                let mut pdur = None;
                if let Some(src) = src.filter(|p| (need_dims || need_duration) && p.is_file()) {
                    let p = core_media::probe_media(&src);
                    if need_dims {
                        pw = p.width.map(i64::from);
                        ph = p.height.map(i64::from);
                    }
                    if need_duration {
                        pdur = p.duration_ms.and_then(|ms| i64::try_from(ms).ok());
                    }
                }

                let mut pth = None;
                let mut unavail = None;
                let mut derr = None;
                if need_thumbhash {
                    let paths = media_codec::thumb_paths(&thumbs_root, &hash);
                    let candidate = [&paths.t256, &paths.t1440, &paths.t1024]
                        .into_iter()
                        .find(|p| p.is_file());
                    if let Some(tp) = candidate {
                        match media_codec::thumbhash_from_thumb_256(tp) {
                            Ok(th) => pth = Some(th),
                            Err(media_codec::CodecError::SandboxUnavailable(reason)) => {
                                unavail = Some(reason);
                            }
                            Err(e) => derr = Some(e.to_string()),
                        }
                    }
                }
                (pw, ph, pdur, pth, unavail, derr)
            })
            .await
            .unwrap_or((None, None, None, None, None, Some("task panicked".into())));

        let prefix = hash_prefix(&hash);
        if let Some(reason) = sandbox_unavailable {
            tracing::warn!(
                hash = %prefix,
                reason = %reason,
                "legacy meta backfill: decode sandbox unavailable, will retry"
            );
            let keep_state = if asset.meta_state == 2 { 2 } else { 0 };
            let _ = engine
                .db
                .set_asset_meta(&hash, probed_w, probed_h, probed_dur, None, keep_state)
                .await;
            return;
        }

        let final_has_dims = (asset.width.is_some() || probed_w.is_some())
            && (asset.height.is_some() || probed_h.is_some());
        let final_has_th = asset.thumbhash.is_some() || probed_th.is_some();
        let next_state = if final_has_dims && final_has_th {
            1
        } else {
            if let Some(reason) = decode_err {
                tracing::warn!(
                    hash = %prefix,
                    reason = %reason,
                    "legacy thumbhash backfill failed"
                );
            }
            2
        };
        if let Err(e) = engine
            .db
            .set_asset_meta(
                &hash,
                probed_w,
                probed_h,
                probed_dur,
                probed_th.as_deref(),
                next_state,
            )
            .await
        {
            tracing::warn!(hash = %prefix, "legacy meta write failed: {e}");
        }
    }
}

fn both_on_disk(thumbs_root: &Path, hash: &[u8; 32]) -> bool {
    let paths = media_codec::thumb_paths(thumbs_root, hash);
    paths.t256.is_file() && paths.t1440.is_file()
}

fn has_usable_thumbs(thumbs_root: &Path, hash: &[u8; 32]) -> bool {
    let paths = media_codec::thumb_paths(thumbs_root, hash);
    paths.t256.is_file() && (paths.t1440.is_file() || paths.t1024.is_file())
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Mutex;
    use std::time::{Duration, Instant};

    use proto::{ThumbGet, ThumbSize};
    use storage::Db;
    use transport::Blobs;

    use crate::query::ThumbGen;

    pub(crate) struct Fixture {
        pub engine: QueryEngine,
        pub root: tempfile::TempDir,
    }

    impl Fixture {
        pub fn library(&self) -> PathBuf {
            self.root.path().join("library")
        }
    }

    /// `assets`: (hash, rel_path, thumb_state).
    pub(crate) async fn fixture(
        generator: Option<ThumbGen>,
        retry_after: Duration,
        assets: &[([u8; 32], String, i64)],
    ) -> Fixture {
        let root = tempfile::tempdir().unwrap();
        let db = Db::open_in_memory().await.unwrap();
        for (i, (h, rel, state)) in assets.iter().enumerate() {
            db.insert_asset(&storage::Asset {
                hash: h.to_vec(),
                rel_path: rel.clone(),
                media_type: "image/jpeg".into(),
                bytes: 42,
                // Distinct taken_at: the scan walks the timeline newest-first.
                taken_at: Some(1_690_000_000_000 + i as i64),
                width: None,
                height: None,
                src_device: vec![9u8; 32],
                added_at: 1_690_000_000_000,
                thumb_state: *state,
                duration_ms: None,
                thumbhash: None,
                meta_state: 0,
            })
            .await
            .unwrap();
        }
        let transport = transport::IrohTransport::bind(transport::TransportConfig::loopback(vec![
            "ppf/blobs/1".into(),
        ]))
        .await
        .unwrap();
        let blobs = Arc::new(
            Blobs::open(&transport, &root.path().join("blobs"))
                .await
                .unwrap(),
        );
        let mut engine = QueryEngine::new(db, blobs, root.path().join("library"));
        if let Some(g) = generator {
            engine.generator = g;
        }
        engine.budget = Duration::from_secs(3);
        engine.retry_after = retry_after;
        Fixture { engine, root }
    }

    pub(crate) fn write_jpeg(path: &Path) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        image::RgbImage::from_fn(320, 240, |x, y| {
            image::Rgb([(x % 256) as u8, (y % 256) as u8, 90])
        })
        .save_with_format(path, image::ImageFormat::Jpeg)
        .unwrap();
    }

    fn h(n: u8) -> [u8; 32] {
        [n; 32]
    }

    async fn state(f: &Fixture, hash: &[u8; 32]) -> i64 {
        f.engine
            .db
            .get_asset(hash)
            .await
            .unwrap()
            .unwrap()
            .thumb_state
    }

    pub(crate) async fn wait_state(f: &Fixture, hash: &[u8; 32], want: i64, what: &str) {
        let deadline = Instant::now() + Duration::from_secs(10);
        while state(f, hash).await != want {
            assert!(
                Instant::now() < deadline,
                "{what}: thumb_state never reached {want}"
            );
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }

    pub(crate) struct ObservedThumbEvent {
        pub hash: [u8; 32],
        pub thread_name: String,
        pub outcome: media_codec::ThumbOutcome,
    }

    /// #1358 / #1506：把真实/桩缩略图生成器包一层事件通道——测试等真实生成结束事件
    /// 而非 10 秒墙钟，且遇到 `Unavailable` / `Placeholder` 时立刻带原因报错，不空等超时。
    pub(crate) fn observed_thumb_gen(
        inner: ThumbGen,
    ) -> (
        ThumbGen,
        tokio::sync::mpsc::UnboundedReceiver<ObservedThumbEvent>,
    ) {
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        let wrapped: ThumbGen = Arc::new(move |hash: &[u8; 32], src: &Path, root: &Path| {
            let thread_name = std::thread::current().name().unwrap_or("").to_owned();
            let res = inner(hash, src, root);
            let _ = tx.send(ObservedThumbEvent {
                hash: *hash,
                thread_name,
                outcome: res.outcome.clone(),
            });
            res
        });
        (wrapped, rx)
    }

    pub(crate) async fn wait_event(
        rx: &mut tokio::sync::mpsc::UnboundedReceiver<ObservedThumbEvent>,
        what: &str,
    ) -> Result<ObservedThumbEvent, String> {
        tokio::time::timeout(Duration::from_secs(60), rx.recv())
            .await
            .map_err(|_| format!("{what}: timed out waiting for thumb generation event"))?
            .ok_or_else(|| format!("{what}: thumb generation channel closed"))
    }

    pub(crate) async fn wait_generated(
        rx: &mut tokio::sync::mpsc::UnboundedReceiver<ObservedThumbEvent>,
        count: usize,
        what: &str,
    ) -> Result<Vec<ObservedThumbEvent>, String> {
        let mut events = Vec::with_capacity(count);
        for i in 0..count {
            let ev = wait_event(rx, &format!("{what} ({}/{count})", i + 1)).await?;
            if !matches!(ev.outcome, media_codec::ThumbOutcome::Generated) {
                return Err(format!(
                    "{what}: thumb generation failed immediately (hash={}, thread={}, outcome={:?})",
                    hex::encode(ev.hash),
                    ev.thread_name,
                    ev.outcome
                ));
            }
            events.push(ev);
        }
        Ok(events)
    }

    fn get(hash: &[u8; 32]) -> ThumbGet {
        ThumbGet {
            hash: hex::encode(hash),
            size: ThumbSize::S256,
        }
    }

    /// Writes fake "real" thumbs for `hash` under `root`.
    fn write_fake_thumbs(root: &Path, hash: &[u8; 32]) -> media_codec::ThumbResult {
        let paths = media_codec::thumb_paths(root, hash);
        std::fs::create_dir_all(paths.t256.parent().unwrap()).unwrap();
        std::fs::write(&paths.t256, b"REAL-256").unwrap();
        std::fs::write(&paths.t1440, b"REAL-1440").unwrap();
        media_codec::ThumbResult {
            paths,
            outcome: media_codec::ThumbOutcome::Generated,
            thumbhash: None,
        }
    }

    /// E2: the startup backfill picks up `thumb_state=0` rows and generates
    /// both sizes with the real codec, on the low-priority pool's threads.
    #[tokio::test(flavor = "multi_thread")]
    async fn backfill_generates_every_state_0_row_on_pool_threads() {
        let calls = Arc::new(AtomicUsize::new(0));
        let c = Arc::clone(&calls);
        let counting_gen: ThumbGen = Arc::new(move |hash: &[u8; 32], src: &Path, root: &Path| {
            c.fetch_add(1, Ordering::SeqCst);
            media_codec::make_thumbs(hash, src, root)
        });
        let (generator, mut rx) = observed_thumb_gen(counting_gen);
        let rows: Vec<_> = (1..=3u8)
            .map(|i| (h(i), format!("originals/p{i}.jpg"), 0))
            .collect();
        let f = fixture(Some(generator), Duration::from_secs(600), &rows).await;
        for (_, rel, _) in &rows {
            write_jpeg(&f.library().join(rel));
        }

        let pregen = f.engine.start_thumb_pregen(PREGEN_WORKERS);
        pregen.backfill(false);

        let events = wait_generated(&mut rx, rows.len(), "backfill")
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        for (hash, _, _) in &rows {
            wait_state(&f, hash, 1, "backfill").await;
            let paths = media_codec::thumb_paths(&f.engine.thumbs_root, hash);
            for (p, edge) in [(&paths.t256, 256), (&paths.t1440, 1440)] {
                let img = image::open(p).unwrap_or_else(|e| panic!("{p:?} must decode: {e}"));
                assert!(img.width().max(img.height()) <= edge);
            }
            assert!(!paths.t1024.exists());
            let row = f.engine.db.get_asset(hash).await.unwrap().unwrap();
            assert!(row.thumbhash.is_some());
            assert_eq!(row.meta_state, 1);
        }
        let mut seen: Vec<[u8; 32]> = events.iter().map(|e| e.hash).collect();
        seen.sort();
        let mut expected: Vec<[u8; 32]> = rows.iter().map(|(hash, _, _)| *hash).collect();
        expected.sort();
        assert_eq!(seen, expected, "every row must be generated once");
        assert_eq!(calls.load(Ordering::SeqCst), 3, "one generation per row");
        assert!(
            rx.try_recv().is_err(),
            "no duplicate generation after all rows finished"
        );
        assert!(
            events.iter().all(|e| e.thread_name.starts_with("thumb-")),
            "pre-generation must run on the low-priority pool, ran on {:?}",
            events.iter().map(|e| &e.thread_name).collect::<Vec<_>>()
        );
    }

    /// #1358 / #1506 反证：解码子进程缺失（`Unavailable`）时必须立刻带原因返回 Err，
    /// 不再走超时路径后报无头绪的 `thumb_state never reached 1`。
    #[tokio::test(flavor = "multi_thread")]
    async fn wait_generated_fails_fast_with_reason_on_unavailable() {
        let inner: ThumbGen =
            Arc::new(
                |hash: &[u8; 32], _src: &Path, root: &Path| media_codec::ThumbResult {
                    paths: media_codec::thumb_paths(root, hash),
                    outcome: media_codec::ThumbOutcome::Unavailable {
                        reason: "ppf-decoder missing".into(),
                    },
                    thumbhash: None,
                },
            );
        let (generator, mut rx) = observed_thumb_gen(inner);
        let a = h(0xee);
        let f = fixture(
            Some(generator),
            Duration::from_secs(600),
            &[(a, "originals/missing-decoder.jpg".into(), 0)],
        )
        .await;
        let pregen = f.engine.start_thumb_pregen(PREGEN_WORKERS);
        pregen.ingested("originals/missing-decoder.jpg");

        let err = wait_generated(&mut rx, 1, "unavailable-check")
            .await
            .err()
            .expect("Unavailable 必须立即判错");
        assert!(
            !err.contains("timed out"),
            "必须走事件快速失败分支而非超时: {err}"
        );
        assert!(err.contains("Unavailable"), "错误应暴露真实原因: {err}");
        assert!(
            err.contains("ppf-decoder missing"),
            "错误应携带子进程原因: {err}"
        );
    }

    /// E2: pre-generation and `thumb.get` on the same hash share the gate —
    /// the generator runs exactly once and the request gets the real thumb.
    #[tokio::test(flavor = "multi_thread")]
    async fn pregen_and_thumb_get_on_one_hash_generate_once() {
        let calls = Arc::new(AtomicUsize::new(0));
        let c = Arc::clone(&calls);
        let generator: ThumbGen = Arc::new(move |hash: &[u8; 32], _src: &Path, root: &Path| {
            c.fetch_add(1, Ordering::SeqCst);
            std::thread::sleep(Duration::from_millis(500));
            write_fake_thumbs(root, hash)
        });
        let a = h(0xa1);
        let f = fixture(
            Some(generator),
            Duration::from_secs(600),
            &[(a, "originals/a.jpg".into(), 0)],
        )
        .await;
        let pregen = f.engine.start_thumb_pregen(PREGEN_WORKERS);
        pregen.ingested("originals/a.jpg");
        // Pre-generation goes first: wait until its generation is running.
        let deadline = Instant::now() + Duration::from_secs(5);
        while calls.load(Ordering::SeqCst) == 0 {
            assert!(Instant::now() < deadline, "pre-generation never started");
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let bytes = f.engine.thumb(&get(&a)).await.unwrap();
        assert_eq!(bytes, b"REAL-256", "thumb.get joins the running generation");
        wait_state(&f, &a, 1, "pregen").await;
        assert_eq!(
            calls.load(Ordering::SeqCst),
            1,
            "pre-generation + thumb.get on one hash must generate once"
        );
    }

    /// E2: concurrency never exceeds the cap (and does reach it — a cap of
    /// 2 that only ever ran one at a time would not prove the bound).
    #[tokio::test(flavor = "multi_thread")]
    async fn pregen_concurrency_never_exceeds_the_cap() {
        const CAP: usize = 2;
        let now = Arc::new(AtomicUsize::new(0));
        let max = Arc::new(AtomicUsize::new(0));
        let (n, m) = (Arc::clone(&now), Arc::clone(&max));
        let generator: ThumbGen = Arc::new(move |hash: &[u8; 32], _src: &Path, root: &Path| {
            let cur = n.fetch_add(1, Ordering::SeqCst) + 1;
            m.fetch_max(cur, Ordering::SeqCst);
            std::thread::sleep(Duration::from_millis(120));
            n.fetch_sub(1, Ordering::SeqCst);
            write_fake_thumbs(root, hash)
        });
        let rows: Vec<_> = (1..=8u8)
            .map(|i| (h(i), format!("originals/c{i}.jpg"), 0))
            .collect();
        let f = fixture(Some(generator), Duration::from_secs(600), &rows).await;
        let pregen = f.engine.start_thumb_pregen(CAP);
        pregen.backfill(false);
        // Ingests interleave with the scan and share the same cap.
        for (_, rel, _) in rows.iter().step_by(2) {
            pregen.ingested(rel);
        }
        for (hash, _, _) in &rows {
            wait_state(&f, hash, 1, "cap").await;
        }
        let max = max.load(Ordering::SeqCst);
        assert!(max <= CAP, "{max} generations ran at once, cap is {CAP}");
        assert_eq!(max, CAP, "the pool never used its full width");
    }

    /// E2 (thumb.get 优先): while a `thumb.get` generation runs, the
    /// pre-generation pool does not start new work.
    #[tokio::test(flavor = "multi_thread")]
    async fn pregen_yields_while_a_thumb_get_generation_runs() {
        type Log = Arc<Mutex<Vec<(u8, &'static str, Instant)>>>;
        let log: Log = Arc::default();
        let l = Arc::clone(&log);
        let generator: ThumbGen = Arc::new(move |hash: &[u8; 32], _src: &Path, root: &Path| {
            l.lock().unwrap().push((hash[0], "start", Instant::now()));
            std::thread::sleep(Duration::from_millis(400));
            let r = write_fake_thumbs(root, hash);
            l.lock().unwrap().push((hash[0], "end", Instant::now()));
            r
        });
        let (fg, bg) = (h(0xf0), h(0xb0));
        let f = fixture(
            Some(generator),
            Duration::from_secs(600),
            &[
                (fg, "originals/fg.jpg".into(), 0),
                (bg, "originals/bg.jpg".into(), 0),
            ],
        )
        .await;
        let pregen = f.engine.start_thumb_pregen(PREGEN_WORKERS);
        let engine = f.engine.clone();
        let foreground = tokio::spawn(async move { engine.thumb(&get(&fg)).await.unwrap() });
        let deadline = Instant::now() + Duration::from_secs(5);
        while log.lock().unwrap().is_empty() {
            assert!(Instant::now() < deadline, "foreground never started");
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        pregen.ingested("originals/bg.jpg");
        foreground.await.unwrap();
        wait_state(&f, &bg, 1, "background").await;

        let log = log.lock().unwrap().clone();
        let at = |who: u8, what: &str| {
            log.iter()
                .find(|(h, w, _)| *h == who && *w == what)
                .map(|(_, _, t)| *t)
                .unwrap()
        };
        assert!(
            at(0xb0, "start") >= at(0xf0, "end"),
            "pre-generation started while thumb.get was still generating: {log:?}"
        );
    }

    /// E2 DESK-35 (#441): a `thumb_state=2` row left by an older build (the
    /// placeholder JPEG sitting at the final paths, which `thumb.get` serves
    /// as a disk hit forever) is retried by the startup backfill — and only
    /// by that one (`retry_failed = true`).
    #[tokio::test(flavor = "multi_thread")]
    async fn startup_backfill_retries_legacy_placeholder_rows() {
        let (generator, mut rx) = observed_thumb_gen(Arc::new(media_codec::make_thumbs));
        let a = h(0x2a);
        let f = fixture(
            Some(generator),
            Duration::from_secs(600),
            &[(a, "originals/l.jpg".into(), 2)],
        )
        .await;
        write_jpeg(&f.library().join("originals/l.jpg"));
        // What the pre-#441 codec left behind.
        let paths = media_codec::thumb_paths(&f.engine.thumbs_root, &a);
        std::fs::create_dir_all(paths.t256.parent().unwrap()).unwrap();
        let placeholder = media_codec::placeholder_jpeg(256);
        std::fs::write(&paths.t256, &placeholder).unwrap();
        std::fs::write(&paths.t1024, media_codec::placeholder_jpeg(1024)).unwrap();
        assert_eq!(f.engine.thumb(&get(&a)).await.unwrap(), placeholder);

        let pregen = f.engine.start_thumb_pregen(PREGEN_WORKERS);
        // The hourly (adopt) backfill leaves failed rows alone …
        pregen.backfill(false);
        tokio::time::sleep(Duration::from_millis(300)).await;
        assert_eq!(state(&f, &a).await, 2, "retry_failed=false must not retry");
        assert!(
            rx.try_recv().is_err(),
            "retry_failed=false must not invoke generator"
        );
        // … the startup one retries them.
        pregen.backfill(true);
        wait_generated(&mut rx, 1, "legacy retry")
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        wait_state(&f, &a, 1, "legacy retry").await;
        let bytes = f.engine.thumb(&get(&a)).await.unwrap();
        assert_ne!(
            bytes, placeholder,
            "a real thumbnail replaced the placeholder"
        );
        image::load_from_memory(&bytes).expect("real JPEG");
    }

    /// E2 DESK-35 (#441): when that retry fails again, the stale placeholder
    /// files are removed, so once the negative-cache window passes
    /// `thumb.get` retries instead of hitting disk forever.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_failed_legacy_retry_clears_the_stale_placeholder() {
        let (generator, mut rx) = observed_thumb_gen(Arc::new(media_codec::make_thumbs));
        let a = h(0x2b);
        let f = fixture(
            Some(generator),
            Duration::from_secs(600),
            &[(a, "originals/bad.jpg".into(), 2)],
        )
        .await;
        let src = f.library().join("originals/bad.jpg");
        std::fs::create_dir_all(src.parent().unwrap()).unwrap();
        std::fs::write(&src, b"still not a jpeg").unwrap();
        let paths = media_codec::thumb_paths(&f.engine.thumbs_root, &a);
        std::fs::create_dir_all(paths.t256.parent().unwrap()).unwrap();
        std::fs::write(&paths.t256, media_codec::placeholder_jpeg(256)).unwrap();
        std::fs::write(&paths.t1024, media_codec::placeholder_jpeg(1024)).unwrap();

        let pregen = f.engine.start_thumb_pregen(PREGEN_WORKERS);
        pregen.backfill(true);
        let ev = wait_event(&mut rx, "failed legacy retry")
            .await
            .unwrap_or_else(|e| panic!("{e}"));
        assert!(
            matches!(ev.outcome, media_codec::ThumbOutcome::Placeholder { .. }),
            "corrupt JPEG retry must produce Placeholder (not Unavailable): {:?}",
            ev.outcome
        );
        let deadline = Instant::now() + Duration::from_secs(10);
        while paths.t256.exists() || paths.t1024.exists() || paths.t1440.exists() {
            assert!(
                Instant::now() < deadline,
                "stale placeholder files were never removed"
            );
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(state(&f, &a).await, 2);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn legacy_meta_backfill_populates_dims_duration_and_thumbhash_without_reencoding_1440() {
        let gen_calls = Arc::new(AtomicUsize::new(0));
        let gc = Arc::clone(&gen_calls);
        let forbidden_gen: ThumbGen = Arc::new(move |hash: &[u8; 32], src: &Path, root: &Path| {
            gc.fetch_add(1, Ordering::SeqCst);
            media_codec::make_thumbs(hash, src, root)
        });

        let photo_noext = h(0x71);
        let video_row = h(0x72);
        let half_migrated = h(0x73);
        let f = fixture(
            Some(forbidden_gen),
            Duration::from_secs(600),
            &[
                (photo_noext, "originals/legacy-heic-noext".into(), 1),
                (half_migrated, "originals/legacy-photo.jpg".into(), 1),
            ],
        )
        .await;

        // 模拟 `meta_state = 1` 但 `width IS NULL` 的遗留行，验证 `(width IS NULL AND meta_state != 2)` 兜底。
        f.engine
            .db
            .set_asset_meta(&half_migrated, None, None, None, None, 1)
            .await
            .unwrap();
        // 将视频行的 media_type 置为真实 `video/mp4`。
        f.engine
            .db
            .insert_asset(&storage::Asset {
                hash: video_row.to_vec(),
                rel_path: "originals/legacy-clip.mp4".into(),
                media_type: "video/mp4".into(),
                bytes: 42,
                taken_at: Some(1_690_000_000_999),
                width: None,
                height: None,
                src_device: vec![9u8; 32],
                added_at: 1_690_000_000_000,
                thumb_state: 1,
                duration_ms: None,
                thumbhash: None,
                meta_state: 0,
            })
            .await
            .unwrap();

        let codec_fixtures = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .join("media-codec/tests/fixtures");
        let heic_dst = f.library().join("originals/legacy-heic-noext");
        std::fs::create_dir_all(heic_dst.parent().unwrap()).unwrap();
        std::fs::copy(codec_fixtures.join("tiny.heic"), &heic_dst).unwrap();
        std::fs::copy(
            codec_fixtures.join("tiny.mp4"),
            f.library().join("originals/legacy-clip.mp4"),
        )
        .unwrap();
        write_jpeg(&f.library().join("originals/legacy-photo.jpg"));

        // 预置存量 `.256.jpg` 与 `.1024.jpg`（无 `.1440.jpg`）。
        for hash in [photo_noext, video_row, half_migrated] {
            let paths = media_codec::thumb_paths(&f.engine.thumbs_root, &hash);
            write_jpeg(&paths.t256);
            std::fs::write(&paths.t1024, b"LEGACY-1024-BYTES").unwrap();
        }

        let pregen = f.engine.start_thumb_pregen(PREGEN_WORKERS);
        pregen.backfill(false);

        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            let a1 = f.engine.db.get_asset(&photo_noext).await.unwrap().unwrap();
            let a2 = f.engine.db.get_asset(&video_row).await.unwrap().unwrap();
            let a3 = f
                .engine
                .db
                .get_asset(&half_migrated)
                .await
                .unwrap()
                .unwrap();
            if a1.meta_state == 1 && a2.meta_state == 1 && a3.meta_state == 1 && a3.width.is_some()
            {
                assert_eq!((a1.width, a1.height), (Some(64), Some(48)));
                assert!(a1.thumbhash.is_some());
                assert_eq!((a2.width, a2.height), (Some(64), Some(48)));
                assert!(a2.duration_ms.unwrap_or(0) > 0, "video duration backfilled");
                assert!(a2.thumbhash.is_some());
                assert_eq!((a3.width, a3.height), (Some(320), Some(240)));
                assert!(a3.thumbhash.is_some());
                break;
            }
            assert!(
                Instant::now() < deadline,
                "legacy meta backfill never converged: a1={a1:?}, a2={a2:?}, a3={a3:?}"
            );
            tokio::time::sleep(Duration::from_millis(25)).await;
        }

        assert_eq!(
            gen_calls.load(Ordering::SeqCst),
            0,
            "legacy meta backfill must NEVER invoke make_thumbs or re-encode 1440"
        );
        for hash in [photo_noext, video_row, half_migrated] {
            let paths = media_codec::thumb_paths(&f.engine.thumbs_root, &hash);
            assert!(!paths.t1440.exists(), "must not bulk-generate .1440.jpg");
            assert_eq!(std::fs::read(&paths.t1024).unwrap(), b"LEGACY-1024-BYTES");
        }
        let rem = f
            .engine
            .db
            .pending_meta_page(None, 50, false)
            .await
            .unwrap();
        assert!(rem.assets.is_empty(), "all pending_meta rows settled");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn legacy_meta_backfill_marks_broken_rows_state_2_and_stops_rescanning() {
        let broken = h(0x74);
        let f = fixture(
            None,
            Duration::from_secs(600),
            &[(broken, "originals/corrupt.jpg".into(), 1)],
        )
        .await;
        let src = f.library().join("originals/corrupt.jpg");
        std::fs::create_dir_all(src.parent().unwrap()).unwrap();
        std::fs::write(&src, b"corrupt original").unwrap();
        let paths = media_codec::thumb_paths(&f.engine.thumbs_root, &broken);
        std::fs::create_dir_all(paths.t256.parent().unwrap()).unwrap();
        std::fs::write(&paths.t256, b"corrupt thumb").unwrap();

        let pregen = f.engine.start_thumb_pregen(PREGEN_WORKERS);
        pregen.backfill(false);

        let deadline = Instant::now() + Duration::from_secs(15);
        while f
            .engine
            .db
            .get_asset(&broken)
            .await
            .unwrap()
            .unwrap()
            .meta_state
            != 2
        {
            assert!(
                Instant::now() < deadline,
                "broken row never reached meta_state=2"
            );
            tokio::time::sleep(Duration::from_millis(20)).await;
        }

        // 每小时巡检 `backfill(false)` 不再重复扫描 `meta_state = 2` 的行。
        let rem_hourly = f
            .engine
            .db
            .pending_meta_page(None, 50, false)
            .await
            .unwrap();
        assert!(rem_hourly.assets.is_empty());
        // 下次启动 `retry_failed = true` 仍可拾起一次。
        let rem_startup = f.engine.db.pending_meta_page(None, 50, true).await.unwrap();
        assert_eq!(rem_startup.assets.len(), 1);
    }
}
