//! SYNC-01: 外部删除对账（幽灵照片根治）。
//!
//! 现象：用户在 Finder 手动删掉库目录文件后，手机时间线依旧看到旧照片
//! ——thumb 存储独立于 originals，索引（asset 表）也没清，三处不同步。
//!
//! 对账语义：磁盘（`originals/`，asset.rel_path 指向的位置）↔ 索引
//! （asset 表）。**磁盘上没了的条目** = 外部删除（无法归因到设备，
//! actor=NULL 如实记审计）→ 清 asset 行 + thumb 文件 + 审计
//! `asset.removed_external`。
//!
//! 触发：①daemon 启动时跑一轮（重启即收敛）；②运行期每小时 re-diff。
//! 现状是「目录监听为主（WATCH-01 `LibraryWatcher`），本对账每小时兜底」：
//! 监听启动失败时 daemon 不退出，收敛延迟退回最多 1 小时。
//!
//! ⚠️ 对账竞态安全依赖 T-011 ingest 先落文件后插行的顺序（先写盘再
//! INSERT asset 行）——磁盘写入与索引插入之间没有窗口，对账永远不会把
//! 刚落盘还没来得及插行的文件误判为「外部删除」；此顺序改不得。
//!
//! ⚠️ 已知边界（写卡时核对，已记录）：**blob 不删**——iroh-blobs 0.103
//! 无公开 delete API（`delete_with_opts` 是 pub(crate)，手删文件会破坏
//! FsStore 的 meta 索引）；孤儿 blob 是内容寻址的，asset 行删除后没有任何
//! 产品路径引用它，惰性无害，未来空间回收另立卡（docs/product/2026-08-12-cache-redlines.md
//! 同源备忘）。identity 文件被删场景：daemon 重启后 load_or_mint_identity
//! 会铸造新身份（老设备失去访问权）——属既有行为，不在本卡范围。

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use storage::{AuditEntry, Db};

use crate::events::{self, EventBus};

/// 缺失主路径资产的对账结果（#2149）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum MissingAssetOutcome {
    /// `asset_source` 中存在另一份存活且内容一致的物理副本，已晋升为新主路径。
    Promoted(String),
    /// 并发路径已先行改变了该资产的主路径（或文件已回到原位），本轮跳过删除。
    ConcurrentChanged,
    /// 无任何存活副本，已按外部删除清理 `asset` 行并记录 `external_delete` 墓碑。
    Removed,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum CandidateProbe {
    MissingOrInvalid,
    LiveHash([u8; 32]),
}

fn probe_candidate_file(full: &std::path::Path) -> std::io::Result<CandidateProbe> {
    let meta = match std::fs::symlink_metadata(full) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Ok(CandidateProbe::MissingOrInvalid);
        }
        Err(e) => return Err(e),
    };
    if !meta.file_type().is_file() || meta.len() == 0 {
        return Ok(CandidateProbe::MissingOrInvalid);
    }
    match core_index::hash_file(full) {
        Ok(h) => Ok(CandidateProbe::LiveHash(h)),
        Err(core_index::IndexError::Io { source, .. })
            if source.kind() == std::io::ErrorKind::NotFound =>
        {
            Ok(CandidateProbe::MissingOrInvalid)
        }
        Err(core_index::IndexError::Io { source, .. }) => Err(source),
        Err(other) => Err(std::io::Error::other(other.to_string())),
    }
}

/// 一轮对账的统计（供调用方记录/测试断言）。
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct ReconcileReport {
    /// 移除的幽灵资产条数（0 = 磁盘与索引一致）。
    pub removed: usize,
    /// IDX-01: 收编的孤儿文件条数（磁盘上有、索引里没有）。
    pub adopted: u64,
}

/// 磁盘 ↔ 索引对账器。只依赖 Db + library_root（blob 删除见模块注释）。
#[derive(Clone)]
pub struct Reconcile {
    db: Db,
    library_root: PathBuf,
    /// 累计移除计数（诊断用；Arc 使 clone 实例共享同一统计）。
    total_removed: std::sync::Arc<AtomicUsize>,
    events: Option<EventBus>,
    /// IDX-01: 本机 NodeId。`None` = 不跑收编方向——`watcher.rs` 构造的
    /// 那一份只借用 [`Reconcile::remove_asset`]，不该顺带扫全库。
    local_node_id: Option<Vec<u8>>,
    /// #1260：缩略图根（本机）。默认库盘 `.ppf/thumbs`（老布局）。
    thumbs_root: PathBuf,
    #[cfg(test)]
    probe: PathProbe,
    #[cfg(test)]
    candidate: fn(&std::path::Path) -> std::io::Result<CandidateProbe>,
    #[cfg(test)]
    before_delete: Option<std::sync::Arc<tokio::sync::Barrier>>,
}

#[cfg(test)]
type PathProbe = std::sync::Arc<dyn Fn(&std::path::Path) -> std::io::Result<bool> + Send + Sync>;
impl Reconcile {
    pub(crate) fn path_present(&self, rel: &str) -> core_index::Result<bool> {
        let path = self.library_root.join(rel);
        #[cfg(test)]
        let present = (self.probe)(&path);
        #[cfg(not(test))]
        let present = path.try_exists();
        present.map_err(|source| core_index::IndexError::Io { path, source })
    }
    #[cfg(test)]
    pub(crate) async fn watch_root(&self) -> usize {
        let mut watcher = crate::watcher::LibraryWatcher::new(
            self.db.clone(),
            &self.library_root,
            [0; 32],
            events::bus().0,
        );
        watcher.test_reconcile_root(self.clone()).await
    }
    pub fn new(db: Db, library_root: impl Into<PathBuf>) -> Self {
        let library_root = library_root.into();
        Self {
            db,
            thumbs_root: library_root.join(".ppf/thumbs"),
            library_root,
            total_removed: std::sync::Arc::new(AtomicUsize::new(0)),
            events: None,
            #[cfg(test)]
            probe: std::sync::Arc::new(std::path::Path::try_exists),
            #[cfg(test)]
            candidate: probe_candidate_file,
            #[cfg(test)]
            before_delete: None,
            local_node_id: None,
        }
    }

    /// #1260：缩略图放本机（`LibraryLayout::thumbs`）。
    pub fn with_thumbs_root(mut self, thumbs_root: impl Into<PathBuf>) -> Self {
        self.thumbs_root = thumbs_root.into();
        self
    }

    /// IDX-01: 接上本机 NodeId 即打开「收孤儿」方向。只有 `main.rs` 那份
    /// 常驻对账器该接——接了才会每轮扫 `originals/` 补索引缺失的行。
    /// 归属规则由 `core_index` 决定（`originals/<64hex>/` 反推来源设备，
    /// 否则算本机），这里只负责把本机身份递进去。
    pub fn with_local_node_id(mut self, node_id: impl Into<Vec<u8>>) -> Self {
        self.local_node_id = Some(node_id.into());
        self
    }

    /// SYNC-02：接上事件总线后，每跑完一轮就直发一次
    /// `timeline.invalidated`——单轮整轮操作，天然只触发一次，不经
    /// [`crate::events::Throttle`]（那个只用于 ingest 的高频逐文件调用）。
    pub fn with_events(mut self, events: EventBus) -> Self {
        self.events = Some(events);
        self
    }

    /// 已累计移除的条目数（运行期任务可查）。
    pub fn total_removed(&self) -> usize {
        self.total_removed.load(Ordering::Relaxed)
    }

    /// 对账一轮：枚举索引侧全集，磁盘上缺文件即按外部删除清理。
    /// 任何单条失败不中断整轮（一条坏路径不拖垮其余），返回统计。
    pub async fn run_once(&self) -> ReconcileReport {
        let mut report = ReconcileReport::default();
        if !self.library_here() {
            return report;
        }

        // #1044 B3：口径统一前 adopt/rebuild 收进来的非媒体行（`Thumbs.db`、
        // `desktop.ini`……）在这里清掉。每轮都跑：稳态零命中，只是一条带
        // 索引的筛选查询。
        self.purge_non_media_rows().await;

        // #2264：在 `adopt_orphans` 原地晋升路径前拍下现存 `asset_pair` 路径快照，
        // 以便本轮结束后识别「伴随 `.MOV` 被外部移出原配对目录/词干」的失效配对并降级回普通静图。
        let before_pairs = self
            .db
            .list_asset_pairs_with_paths()
            .await
            .unwrap_or_default();

        // IDX-01 / #2149: 先跑孤儿收编与路径原地晋升，再跑缺失路径对账：
        // - 若用户在 Finder 里将照片从目录 X 移到目录 Y，先跑 `adopt_orphans` 会识别出
        //   旧 `rel_path` 已消失且 Y 的 BLAKE3 哈希匹配既有资产，当场 `promote_asset_path`
        //   原地更新主路径与 `asset_source`，不删 `asset`、不删缩略图、不写假 `external_delete` 墓碑；
        // - 若用户在目录 Z 放了同内容第二份副本，`adopt_orphans` 先把 Z 记入 `asset_source`，
        //   随后即使 X 被删也能由 `reconcile_missing_asset` 无损晋升 Z；
        // - 不看 `audit_tombstone`：墓碑记的是"这份内容离开过库"，而此刻文件躺在 `originals/`
        //   说明用户把它放回来了（此时保留在 `album_item` 中的哈希引用也随之自动恢复可见）。
        if let Some(node_id) = &self.local_node_id {
            match core_index::adopt_orphans(&self.db, &self.library_root, node_id).await {
                Ok(adopted) => report.adopted = adopted.adopted,
                // 与下面 `list_asset_paths` 失败同一条纪律：对账是收敛手段，
                // 一轮收编失败就等下一轮，绝不把 daemon 启动搞挂。
                Err(e) => tracing::warn!("IDX-01: 孤儿收编本轮失败，等下一轮：{e}"),
            }
        }

        let Ok(paths) = self.db.list_asset_paths().await else {
            // 索引不可读（库损坏等）——静默跳过本轮，等下一轮再试；
            // 对账是收敛手段，不能把 daemon 启动搞挂。
            return report;
        };
        let mut protected = HashSet::new();
        for (hash, rel_path) in paths {
            match self.reconcile_path(&hash, &rel_path).await {
                Ok(Some(MissingAssetOutcome::Removed)) => {
                    report.removed += 1;
                    self.total_removed.fetch_add(1, Ordering::Relaxed);
                }
                Ok(Some(MissingAssetOutcome::ConcurrentChanged)) => {
                    protected.insert(hash);
                }
                Err(e) => {
                    tracing::warn!("对账失败，本轮保留资产及配对：{e}");
                    protected.insert(hash);
                }
                Ok(_) => {}
            }
        }
        self.reconcile_stale_pairs(&before_pairs, &protected).await;

        if let Some(bus) = &self.events {
            events::emit(bus, events::TIMELINE_INVALIDATED, serde_json::json!({}));
        }
        report
    }

    async fn reconcile_path(
        &self,
        hash: &[u8],
        rel: &str,
    ) -> core_index::Result<Option<MissingAssetOutcome>> {
        if !self.path_present(rel)? {
            return self.reconcile_missing_asset(hash, rel).await.map(Some);
        }
        // 全部探测完成才裁剪，避免后一个来源不确定时已改写前面的来源。
        let mut dead = Vec::new();
        for cand in self.db.list_distinct_source_rel_paths(hash).await? {
            if cand != rel && !self.path_present(&cand)? {
                dead.push(cand);
            }
        }
        for cand in dead {
            self.db.prune_dead_source_path(hash, &cand, rel).await?;
        }
        Ok(None)
    }

    /// 清理确实损坏/失效的 `asset_pair`（任一端文件缺失、或两端 CID 冲突/拆离且不满足同目录同词干），
    /// 让主静图干净降级为普通静态照片；若双端均在磁盘且 `ContentIdentifier` 仍匹配（含跨目录/改名）
    /// 或双端同目录同词干成对迁徙，则保留配对（#2264）。
    async fn reconcile_stale_pairs(
        &self,
        before_pairs: &[storage::AssetPairWithPaths],
        protected: &HashSet<Vec<u8>>,
    ) {
        let Ok(current_pairs) = self.db.list_asset_pairs_with_paths().await else {
            return;
        };
        if current_pairs.is_empty() {
            return;
        }
        let before_by_id: HashMap<&str, (&str, &str)> = before_pairs
            .iter()
            .map(|p| {
                (
                    p.pair.pair_id.as_str(),
                    (p.primary_rel_path.as_str(), p.companion_rel_path.as_str()),
                )
            })
            .collect();

        let mut deleted = 0u64;
        for cur in current_pairs {
            if protected.contains(&cur.pair.primary_hash)
                || protected.contains(&cur.pair.companion_hash)
            {
                continue;
            }
            let moved_apart =
                before_by_id
                    .get(cur.pair.pair_id.as_str())
                    .is_some_and(|(old_p, old_c)| {
                        cur.primary_rel_path != *old_p || cur.companion_rel_path != *old_c
                    });
            let valid = core_index::is_live_pair_still_valid(
                &self.library_root,
                &cur.pair.pair_id,
                cur.pair.pair_kind,
                &cur.primary_rel_path,
                &cur.companion_rel_path,
                moved_apart,
            )
            .await;
            match valid {
                Err(e) => {
                    tracing::warn!("无法核验 Live Photo 配对 {}，保留：{e}", cur.pair.pair_id)
                }
                Ok(true) => {}
                Ok(false) => match self.db.delete_asset_pair(&cur.pair.pair_id).await {
                    Ok(n) => deleted += n,
                    Err(e) => tracing::warn!(
                        "#2264: 清理失效 Live Photo 配对 {} 失败：{e}",
                        cur.pair.pair_id
                    ),
                },
            }
        }
        if deleted > 0 {
            let _ = core_index::sync_albums_snapshot(&self.db, &self.library_root).await;
        }
    }

    /// #1044 B3：清掉「存的 MIME 不是图/视频、按扩展名也不是媒体」的行。
    /// 只删索引行与缩略图——文件原地不动，不写墓碑也不写审计：这不是
    /// 外部删除，是旧口径收错了。Flow 行的 MIME 由手机给（`image/*`、
    /// `video/*`），即使文件名没有扩展名也不在候选集里。
    async fn purge_non_media_rows(&self) {
        let candidates = match self
            .db
            .list_non_media_typed_assets(core_index::NON_MEDIA_IMAGE_TYPES)
            .await
        {
            Ok(c) => c,
            Err(e) => {
                tracing::warn!("#1044: 非媒体存量行查询失败，等下一轮：{e}");
                return;
            }
        };
        let mut purged = 0usize;
        for (hash, rel_path) in candidates {
            // 按扩展名其实是媒体（旧 rebuild 只认 9 个扩展名，`.avi` 之类被记成
            // octet-stream、又被当成照片）：只改正 MIME，不删。
            if let Some(mime) = core_index::media_type_for(std::path::Path::new(&rel_path)) {
                if let Err(e) = self.db.correct_asset_media_type(&hash, mime).await {
                    tracing::warn!("#1044: 改正 {rel_path} 的 MIME 失败：{e}");
                }
                continue;
            }
            self.remove_thumbs(&hash);
            match self.db.delete_asset(&hash).await {
                Ok(n) => purged += n as usize,
                Err(e) => tracing::warn!("#1044: 清理非媒体行 {rel_path} 失败：{e}"),
            }
        }
        if purged > 0 {
            tracing::info!("#1044: 清掉 {purged} 条非媒体索引行（文件未动）");
        }
    }

    /// 缩略图文件（`<缩略图根>/<2hex>/<hex>.{256,1024,1440}.jpg`）——纯文件，
    /// 直接删；不存在（从未生成过缩略图或无存量档）也正常。
    fn remove_thumbs(&self, hash: &[u8]) {
        if let Ok(h32) = <[u8; 32]>::try_from(hash) {
            let paths = media_codec::thumb_paths(&self.thumbs_root, &h32);
            for p in paths.all() {
                if let Err(e) = std::fs::remove_file(p) {
                    if e.kind() != std::io::ErrorKind::NotFound {
                        tracing::warn!("删除缩略图失败：{e}");
                    }
                }
            }
        }
    }

    /// 清理单个幽灵资产：thumb 文件 + asset 行 + 审计。
    /// #1253：库标记不在 = 库此刻不在（盘被拔、目录被改名或挪走），不是照片被删了——这时一条都不删。
    /// 删除方向的两个入口（每小时全量对账、目录监听的局部对账）删之前都先问这一句。
    pub(crate) fn library_here(&self) -> bool {
        let here = crate::library_location::library_marker_present(&self.library_root);
        if !here {
            tracing::warn!(
                "#1253: 库标记不在（{}）——库此刻不在，本轮不按「文件没了」删除索引",
                self.library_root.display()
            );
        }
        here
    }

    /// #2149：主路径 `rel_path` 缺失时的统一裁决（`run_once` 与 `LibraryWatcher::reconcile_under` 共用）：
    /// 1. 先检查 `asset_source` 是否登记了另一份存活的普通文件副本且 BLAKE3 哈希仍等于 `hash`；
    ///    - 若遇到权限拒绝或瞬态 I/O 错误（非 `ErrorKind::NotFound`），记 `warn` 并提前返回 `Err`，绝不误删 `asset`；
    ///    - 若找到匹配副本，调用条件化 `promote_asset_path` 将存活副本提升为主路径并合并来源，不删 `asset`、不删缩略图、不写墓碑；
    /// 2. 若无任何存活副本，复核索引行仍停留在 `rel_path` 且原路径仍缺失后，调用 `remove_asset` 执行外部删除。
    pub(crate) async fn reconcile_missing_asset(
        &self,
        hash: &[u8],
        rel_path: &str,
    ) -> core_index::Result<MissingAssetOutcome> {
        #[cfg(test)]
        let candidate = self.candidate;
        #[cfg(not(test))]
        let candidate = probe_candidate_file;
        self.reconcile_missing_asset_with(hash, rel_path, candidate)
            .await
    }

    async fn reconcile_missing_asset_with<F>(
        &self,
        hash: &[u8],
        rel_path: &str,
        probe: F,
    ) -> core_index::Result<MissingAssetOutcome>
    where
        F: Fn(&std::path::Path) -> std::io::Result<CandidateProbe> + Send + Sync + Copy + 'static,
    {
        let candidates = self.db.list_distinct_source_rel_paths(hash).await?;
        let mut dead_cands = Vec::new();
        for cand in candidates {
            if cand == rel_path {
                continue;
            }
            let full = self.library_root.join(&cand);
            let full_for_probe = full.clone();
            let probed = tokio::task::spawn_blocking(move || probe(&full_for_probe))
                .await
                .map_err(|e| core_index::IndexError::Io {
                    path: full.clone(),
                    source: std::io::Error::other(e.to_string()),
                })?;
            match probed {
                Err(io_err) => {
                    tracing::warn!(
                        "SYNC-01: 读取候选副本 {} 遇到非缺失 I/O 错误，跳过本轮删除以防误删：{io_err}",
                        full.display()
                    );
                    return Err(core_index::IndexError::Io {
                        path: full,
                        source: io_err,
                    });
                }
                Ok(CandidateProbe::MissingOrInvalid) => {
                    dead_cands.push(cand);
                }
                Ok(CandidateProbe::LiveHash(actual)) => {
                    if actual.as_slice() == hash {
                        let promoted = self.db.promote_asset_path(hash, rel_path, &cand).await?;
                        if promoted == 0 {
                            return Ok(MissingAssetOutcome::ConcurrentChanged);
                        }
                        for dead in &dead_cands {
                            let _ = self.db.prune_dead_source_path(hash, dead, &cand).await;
                        }
                        return Ok(MissingAssetOutcome::Promoted(cand));
                    }
                }
            }
        }
        if self.path_present(rel_path)? {
            return Ok(MissingAssetOutcome::ConcurrentChanged);
        }
        #[cfg(test)]
        if let Some(gate) = &self.before_delete {
            gate.wait().await;
            gate.wait().await;
        }
        self.remove_asset(hash, rel_path).await
    }

    /// 只有事务提交后才能清缩略图、刷新相册和记录兼容活动。收尾失败不改变删除事实。
    async fn remove_asset(
        &self,
        hash: &[u8],
        rel_path: &str,
    ) -> core_index::Result<MissingAssetOutcome> {
        let storage::ExternalRemoval::Removed { had_pair } = self
            .db
            .remove_external_if_current(hash, rel_path, &fresh_id(), now_ms())
            .await?
        else {
            return Ok(MissingAssetOutcome::ConcurrentChanged);
        };
        self.remove_thumbs(hash);
        if had_pair {
            if let Err(e) = core_index::sync_albums_snapshot(&self.db, &self.library_root).await {
                tracing::warn!("外部删除已提交，相册快照更新失败：{e}");
            }
        }
        match self
            .db
            .append_audit(&AuditEntry::local(
                now_ms(),
                None,
                "asset.removed_external",
                Some(hash.to_vec()),
                Some(serde_json::json!({"relPath":rel_path}).to_string()),
            ))
            .await
        {
            Ok(true) => {}
            Ok(false) => tracing::warn!("外部删除已提交，兼容活动写入被忽略"),
            Err(e) => tracing::warn!("外部删除已提交，兼容活动写入失败：{e}"),
        }
        Ok(MissingAssetOutcome::Removed)
    }
}

fn fresh_id() -> String {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).expect("OS randomness for tombstone id");
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    mod atomic_tests {
        include!("reconcile/atomic_tests.rs");
    }
    use storage::PairKind;

    use super::*;

    /// 带库标记的临时照片库（#1253：没有库标记的目录在删除方向上一律当「库不在」）。
    fn library_dir() -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir_all(dir.path().join(crate::library_location::LIBRARY_MARKER)).unwrap();
        dir
    }

    #[tokio::test]
    async fn run_once_emits_timeline_invalidated_exactly_once() {
        let db = Db::open_in_memory().await.unwrap();
        let dir = library_dir();
        let (bus, mut rx) = events::bus();
        let reconcile = Reconcile::new(db, dir.path()).with_events(bus);

        let report = reconcile.run_once().await;
        assert_eq!(report.removed, 0, "空索引，磁盘侧自然也没有需要清理的");

        let msg = rx.try_recv().expect("跑完一轮该发一次");
        assert_eq!(msg["event"], events::TIMELINE_INVALIDATED);
        assert!(
            rx.try_recv().is_err(),
            "单轮 reconcile 只应触发一次，不是零次也不是多次"
        );
    }

    // IDX-01 RED: 对账必须有「收孤儿」这一半——文件躺在 originals/ 里、
    // 索引却没有它的行时，跑一轮必须把它补回来。去掉 run_once 里那段
    // adopt_orphans 调用，这条立刻变红（本卡的故障判据）。
    #[tokio::test]
    async fn run_once_adopts_a_file_that_has_no_index_row() {
        let db = Db::open_in_memory().await.unwrap();
        let dir = library_dir();
        let local = [0xccu8; 32];
        let src_dev = "aa".repeat(32);
        let month = dir.path().join(format!("originals/{src_dev}/2026/09"));
        std::fs::create_dir_all(&month).unwrap();
        std::fs::write(month.join("orphan.jpg"), b"orphan bytes").unwrap();

        let reconcile = Reconcile::new(db.clone(), dir.path()).with_local_node_id(local);
        let report = reconcile.run_once().await;

        assert_eq!(report.adopted, 1, "磁盘上有、索引里没有 → 必须收编");
        assert_eq!(report.removed, 0, "没有幽灵行可删");
        let page = db.timeline_page(None, 10).await.unwrap();
        assert_eq!(page.assets.len(), 1, "收编完必须能从时间线读出来");
        assert_eq!(
            page.assets[0].src_device,
            hex_to_bytes(&src_dev),
            "归属必须从 originals/<64hex>/ 反推到来源设备，不是记成本机"
        );
    }

    // #1253：库标记不在（盘被拔、库目录被改名或挪走）时，「文件不见了」不等于「照片被删了」——一条都不删；
    // 标记回来后照常删（正向对照）。反证：去掉 run_once 里的 library_here 护栏 → 第一段 removed = 1，红。
    #[tokio::test]
    async fn a_missing_library_marker_deletes_nothing() {
        let db = Db::open_in_memory().await.unwrap();
        let dir = library_dir();
        let month = dir.path().join("originals/aa/2026/09");
        std::fs::create_dir_all(&month).unwrap();
        std::fs::write(month.join("p.jpg"), b"photo bytes").unwrap();
        let reconcile = Reconcile::new(db.clone(), dir.path()).with_local_node_id([0xccu8; 32]);
        assert_eq!(reconcile.run_once().await.adopted, 1);

        std::fs::remove_file(month.join("p.jpg")).unwrap();
        std::fs::remove_dir(dir.path().join(crate::library_location::LIBRARY_MARKER)).unwrap();
        assert_eq!(
            reconcile.run_once().await.removed,
            0,
            "库不在时不按「文件没了」删"
        );
        assert_eq!(db.timeline_page(None, 10).await.unwrap().assets.len(), 1);

        std::fs::create_dir_all(dir.path().join(crate::library_location::LIBRARY_MARKER)).unwrap();
        assert_eq!(
            reconcile.run_once().await.removed,
            1,
            "库在、文件确实没了才删"
        );
    }

    // IDX-01: 没接 with_local_node_id 就不许扫全库——watcher.rs 借用
    // remove_asset 的那一份走的就是这条路，它不该顺带做全库收编。
    #[tokio::test]
    async fn adoption_stays_off_until_the_local_node_id_is_wired() {
        let db = Db::open_in_memory().await.unwrap();
        let dir = library_dir();
        let month = dir.path().join("originals/aa/2026/09");
        std::fs::create_dir_all(&month).unwrap();
        std::fs::write(month.join("orphan.jpg"), b"orphan bytes").unwrap();

        let report = Reconcile::new(db.clone(), dir.path()).run_once().await;

        assert_eq!(report.adopted, 0);
        assert_eq!(
            db.timeline_page(None, 10).await.unwrap().assets.len(),
            0,
            "没打开收编开关就一行都不许写"
        );
    }

    // IDX-01 反证②（不越界）：收编**不是**清表重建。已经在册的行，
    // added_at / thumb_state 必须一字不动——真走了 clear+rebuild 这条必红。
    #[tokio::test]
    async fn adoption_never_rewrites_rows_that_are_already_indexed() {
        let db = Db::open_in_memory().await.unwrap();
        let dir = library_dir();
        let month = dir.path().join("originals/aa/2026/09");
        std::fs::create_dir_all(&month).unwrap();
        let kept = month.join("kept.jpg");
        std::fs::write(&kept, b"kept bytes").unwrap();
        let kept_hash = core_index::hash_file(&kept).unwrap().to_vec();
        db.insert_asset(&storage::Asset {
            hash: kept_hash.clone(),
            rel_path: "originals/aa/2026/09/kept.jpg".into(),
            media_type: "image/jpeg".into(),
            bytes: 10,
            taken_at: Some(111),
            width: Some(640),
            height: Some(480),
            src_device: vec![7u8; 32],
            added_at: 12345,
            thumb_state: 1,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        })
        .await
        .unwrap();
        std::fs::write(month.join("new.jpg"), b"new bytes").unwrap();

        let report = Reconcile::new(db.clone(), dir.path())
            .with_local_node_id([0xccu8; 32])
            .run_once()
            .await;

        assert_eq!(report.adopted, 1, "只该收那一个没入册的");
        let kept_row = db.get_asset(&kept_hash).await.unwrap().expect("原行还在");
        assert_eq!(kept_row.added_at, 12345, "added_at 不许被重写");
        assert_eq!(kept_row.thumb_state, 1, "thumb_state 不许被归零");
        assert_eq!(kept_row.width, Some(640), "width 不许被抹成 NULL");
        assert_eq!(kept_row.src_device, vec![7u8; 32], "归属不许被改写");
    }

    // #1044 B3：旧版 adopt/rebuild 把 `Thumbs.db` 之类收成过 octet-stream 行。
    // 口径统一后，对账要把这些存量行清掉——只清索引行与缩略图，文件原地
    // 不动、不写墓碑（这不是「外部删除」）。Flow 行（MIME 由手机给、文件名
    // 可能没有扩展名）不许误伤。反证：去掉 run_once 里的清理调用，第一条
    // 断言变红。
    #[tokio::test]
    async fn non_media_rows_left_by_old_adopt_are_purged_without_touching_files() {
        let db = Db::open_in_memory().await.unwrap();
        let dir = library_dir();
        let month = dir.path().join("originals/aa/2026/09");
        std::fs::create_dir_all(&month).unwrap();
        let row = |hash: u8, rel: &str, media_type: &str| storage::Asset {
            hash: vec![hash; 32],
            rel_path: rel.into(),
            media_type: media_type.into(),
            bytes: 1,
            taken_at: None,
            width: None,
            height: None,
            src_device: vec![7u8; 32],
            added_at: 1,
            thumb_state: 2,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        };
        std::fs::write(month.join("Thumbs.db"), b"junk").unwrap();
        db.insert_asset(&row(
            1,
            "originals/aa/2026/09/Thumbs.db",
            "application/octet-stream",
        ))
        .await
        .unwrap();
        std::fs::write(month.join("clip.avi"), b"old adopt video").unwrap();
        db.insert_asset(&row(
            3,
            "originals/aa/2026/09/clip.avi",
            "application/octet-stream",
        ))
        .await
        .unwrap();
        std::fs::write(month.join("IMG_flow"), b"flow photo").unwrap();
        db.insert_asset(&row(2, "originals/aa/2026/09/IMG_flow", "image/jpeg"))
            .await
            .unwrap();

        // #1044 追加拍板：旧监听收过的 svg（MIME 记成 image/svg+xml）也是存量。
        std::fs::write(month.join("logo.svg"), b"<svg/>").unwrap();
        db.insert_asset(&row(4, "originals/aa/2026/09/logo.svg", "image/svg+xml"))
            .await
            .unwrap();

        let report = Reconcile::new(db.clone(), dir.path()).run_once().await;

        assert!(
            db.get_asset(&[1u8; 32]).await.unwrap().is_none(),
            "非媒体存量行要清掉"
        );
        assert!(
            db.get_asset(&[4u8; 32]).await.unwrap().is_none(),
            "svg 存量行要清掉"
        );
        assert!(
            month.join("logo.svg").exists(),
            "只清索引，svg 文件原地不动"
        );
        assert!(month.join("Thumbs.db").exists(), "只清索引，文件原地不动");
        assert!(
            db.get_asset(&[2u8; 32]).await.unwrap().is_some(),
            "Flow 行按手机给的 MIME 保留"
        );
        let avi = db
            .get_asset(&[3u8; 32])
            .await
            .unwrap()
            .expect("是媒体，不删");
        assert_eq!(
            avi.media_type, "video/x-msvideo",
            "旧口径记错的 MIME 要改正"
        );
        assert_eq!(avi.thumb_state, 0, "按正确类型重新生成缩略图");
        assert_eq!(report.removed, 0, "这不是外部删除，不计入 removed");
        let tombstones = db.list_tombstones_for_asset(&[1u8; 32]).await.unwrap();
        assert!(tombstones.is_empty(), "不写墓碑");
    }

    fn hex_to_bytes(hex: &str) -> Vec<u8> {
        (0..hex.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
            .collect()
    }

    #[tokio::test]
    async fn run_once_without_events_bus_does_not_panic() {
        let db = Db::open_in_memory().await.unwrap();
        let dir = library_dir();
        let reconcile = Reconcile::new(db, dir.path()); // 没接 with_events

        reconcile.run_once().await;
    }

    // AUDIT-04 RED: an external delete must leave a durable tombstone that
    // survives the asset row's own deletion (card decision #3). Comment
    // out the `append_tombstone` call above and this test goes red.
    #[tokio::test]
    async fn external_delete_leaves_a_tombstone_that_outlives_the_asset_row() {
        let db = Db::open_in_memory().await.unwrap();
        let dir = library_dir();
        let hash = vec![0x42u8; 32];
        db.insert_asset(&storage::Asset {
            hash: hash.clone(),
            rel_path: "originals/gone.jpg".into(),
            media_type: "image/jpeg".into(),
            bytes: 1,
            taken_at: Some(1),
            width: None,
            height: None,
            src_device: vec![1u8; 32],
            added_at: 1,
            thumb_state: 0,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        })
        .await
        .unwrap();
        // The file was never actually written to disk under `dir` — this
        // simulates the Finder-style external delete reconcile detects.
        let reconcile = Reconcile::new(db.clone(), dir.path());

        let report = reconcile.run_once().await;
        assert_eq!(report.removed, 1);

        assert!(
            db.get_asset(&hash).await.unwrap().is_none(),
            "the asset row must actually be gone"
        );
        let tombstones = db.list_tombstones_for_asset(&hash).await.unwrap();
        assert_eq!(
            tombstones.len(),
            1,
            "tombstone must survive the asset row's own deletion"
        );
        assert_eq!(tombstones[0].entry.reason, "external_delete");
        assert!(
            tombstones[0].entry.discoverer.is_none(),
            "filesystem-detected deletion is unattributable by design"
        );
        assert!(!tombstones[0].entry.recoverable);
    }

    // #2149：多副本下删除主路径文件时，自动晋升 `asset_source` 里的存活副本，
    // 不删 `asset`、不写 `external_delete` 墓碑，相册条目持续可见。
    // 反证：若 `reconcile_missing_asset` 直接走 `remove_asset`，此处 `removed == 1` 且相册变空，断言红。
    #[tokio::test(flavor = "multi_thread")]
    async fn deleting_primary_copy_promotes_surviving_duplicate_and_keeps_album_membership() {
        let db = Db::open_in_memory().await.unwrap();
        let dir = library_dir();
        let local = [0xccu8; 32];
        let a_dir = dir.path().join("originals/folder-a");
        let b_dir = dir.path().join("originals/folder-b");
        std::fs::create_dir_all(&a_dir).unwrap();
        std::fs::create_dir_all(&b_dir).unwrap();
        let bytes = b"identical photo bytes across two folders";
        std::fs::write(a_dir.join("dup.jpg"), bytes).unwrap();
        std::fs::write(b_dir.join("dup.jpg"), bytes).unwrap();
        let hash = core_index::hash_file(&a_dir.join("dup.jpg"))
            .unwrap()
            .to_vec();

        let reconcile = Reconcile::new(db.clone(), dir.path()).with_local_node_id(local);
        let r1 = reconcile.run_once().await;
        assert_eq!((r1.adopted, r1.removed), (1, 0));
        let asset_before = db.get_asset(&hash).await.unwrap().unwrap();
        assert_eq!(asset_before.rel_path, "originals/folder-a/dup.jpg");
        assert_eq!(
            db.list_distinct_source_rel_paths(&hash).await.unwrap(),
            vec![
                "originals/folder-a/dup.jpg".to_string(),
                "originals/folder-b/dup.jpg".to_string()
            ]
        );

        let album = db.create_shared_album("家庭旅行", None, 100).await.unwrap();
        db.add_album_items(&album.album_id, std::slice::from_ref(&hash), None, 101)
            .await
            .unwrap();

        // 删除主副本 folder-a/dup.jpg，次要副本 folder-b/dup.jpg 仍在（含未接 local_node_id 的局部对账路径）：
        std::fs::remove_file(a_dir.join("dup.jpg")).unwrap();
        let watcher_reconcile = Reconcile::new(db.clone(), dir.path());
        let outcome = watcher_reconcile
            .reconcile_missing_asset(&hash, "originals/folder-a/dup.jpg")
            .await
            .unwrap();
        assert_eq!(
            outcome,
            MissingAssetOutcome::Promoted("originals/folder-b/dup.jpg".into())
        );

        let asset_after = db
            .get_asset(&hash)
            .await
            .unwrap()
            .expect("存活副本在，资产不得删除");
        assert_eq!(asset_after.rel_path, "originals/folder-b/dup.jpg");
        assert!(
            db.list_tombstones_for_asset(&hash)
                .await
                .unwrap()
                .is_empty(),
            "有存活副本晋升时绝不写 external_delete 墓碑"
        );
        let visible = db.list_album_assets(&album.album_id).await.unwrap();
        assert_eq!(visible.len(), 1);
        assert_eq!(visible[0].rel_path, "originals/folder-b/dup.jpg");
    }

    // #2149：用户在 Finder 里把单份照片从旧目录移到新目录后跑 `run_once`，
    // 原地更新 `rel_path`（保留 `added_at` / `thumb_state`）、零墓碑、不丢相册引用。
    // 反证：若 `run_once` 先删后收，此处会产生 `removed == 1` + `external_delete` 墓碑 + `thumb_state` 归零，断言红。
    #[tokio::test(flavor = "multi_thread")]
    async fn moving_file_across_folders_updates_path_in_place_without_tombstone_or_album_loss() {
        let db = Db::open_in_memory().await.unwrap();
        let dir = library_dir();
        let local = [0xccu8; 32];
        let old_dir = dir.path().join("originals/2026/05");
        let new_dir = dir.path().join("originals/精选");
        std::fs::create_dir_all(&old_dir).unwrap();
        std::fs::create_dir_all(&new_dir).unwrap();
        let old_file = old_dir.join("move_me.jpg");
        std::fs::write(&old_file, b"moved photo content").unwrap();
        let hash = core_index::hash_file(&old_file).unwrap().to_vec();

        db.insert_asset(&storage::Asset {
            hash: hash.clone(),
            rel_path: "originals/2026/05/move_me.jpg".into(),
            media_type: "image/jpeg".into(),
            bytes: 19,
            taken_at: Some(1_700_000_000_000),
            width: Some(800),
            height: Some(600),
            src_device: vec![0xaa; 32],
            added_at: 77777,
            thumb_state: 1,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        })
        .await
        .unwrap();
        let album = db.create_shared_album("精选", None, 200).await.unwrap();
        db.add_album_items(&album.album_id, std::slice::from_ref(&hash), None, 201)
            .await
            .unwrap();

        std::fs::rename(&old_file, new_dir.join("move_me.jpg")).unwrap();

        let reconcile = Reconcile::new(db.clone(), dir.path()).with_local_node_id(local);
        let report = reconcile.run_once().await;
        assert_eq!(report.removed, 0, "库内挪动文件不得算作外部删除");
        assert_eq!(report.adopted, 0, "已在册哈希原地晋升不虚增 adopted");

        let updated = db.get_asset(&hash).await.unwrap().unwrap();
        assert_eq!(updated.rel_path, "originals/精选/move_me.jpg");
        assert_eq!(updated.added_at, 77777, "added_at 原封不动");
        assert_eq!(updated.thumb_state, 1, "缩略图状态不归零");
        assert!(db
            .list_tombstones_for_asset(&hash)
            .await
            .unwrap()
            .is_empty());
        assert_eq!(
            db.list_album_assets(&album.album_id).await.unwrap().len(),
            1
        );
    }

    // #2149：`album_item` 不设到 `asset(hash)` 的外键级联——原图被外部删除期间相册不可见该幽灵，
    // 但哈希引用保留；当原图稍后放回 `originals/` 被重新收编后，相册成员自动恢复可见。
    // 反证：若 `album_item` 配了 `ON DELETE CASCADE`，第一轮删除就会抹掉相册成员，放回后长度为 0，断言红。
    #[tokio::test(flavor = "multi_thread")]
    async fn external_delete_keeps_album_item_and_reappearing_file_restores_album_visibility() {
        let db = Db::open_in_memory().await.unwrap();
        let dir = library_dir();
        let local = [0xccu8; 32];
        let folder = dir.path().join("originals/2026/11");
        std::fs::create_dir_all(&folder).unwrap();
        let file = folder.join("temp_away.jpg");
        let content = b"temporarily moved outside library";
        std::fs::write(&file, content).unwrap();
        let hash = core_index::hash_file(&file).unwrap().to_vec();

        let reconcile = Reconcile::new(db.clone(), dir.path()).with_local_node_id(local);
        assert_eq!(reconcile.run_once().await.adopted, 1);
        let album = db.create_shared_album("灾备验证", None, 300).await.unwrap();
        db.add_album_items(&album.album_id, std::slice::from_ref(&hash), None, 301)
            .await
            .unwrap();
        assert_eq!(
            db.list_album_assets(&album.album_id).await.unwrap().len(),
            1
        );

        // 外部移出库盘：
        std::fs::remove_file(&file).unwrap();
        assert_eq!(reconcile.run_once().await.removed, 1);
        assert!(
            db.list_album_assets(&album.album_id)
                .await
                .unwrap()
                .is_empty(),
            "原图不在时相册可见视图不返回幽灵条目"
        );
        let retained: Vec<Vec<u8>> = db
            .list_album_items(&album.album_id)
            .await
            .unwrap()
            .into_iter()
            .map(|it| it.hash)
            .collect();
        assert_eq!(
            retained,
            vec![hash.clone()],
            "album_item 哈希引用必须保留，不能被级联删除"
        );

        // 用户把原图重新放回 originals/：
        std::fs::write(&file, content).unwrap();
        assert_eq!(reconcile.run_once().await.adopted, 1);
        let restored = db.list_album_assets(&album.album_id).await.unwrap();
        assert_eq!(restored.len(), 1);
        assert_eq!(restored[0].hash, hash);
    }

    // #2149 防误删护栏：
    // 1. 候选副本存在但探针遇到权限拒绝 / 瞬态 I/O 错误（非 NotFound）时，绝不能把该副本视作已死并误删 `asset`；
    // 2. 若枚举缺失列表后并发流程已把 `asset.rel_path` 迁到新路径，持旧 `rel_path` 的对账必须返回 `ConcurrentChanged`，不得覆盖新路径或删除资产。
    #[tokio::test(flavor = "multi_thread")]
    async fn candidate_io_error_or_stale_rel_path_never_deletes_live_asset() {
        let db = Db::open_in_memory().await.unwrap();
        let dir = library_dir();
        let hash = vec![0x99u8; 32];
        db.insert_asset(&storage::Asset {
            hash: hash.clone(),
            rel_path: "originals/a/gone.jpg".into(),
            media_type: "image/jpeg".into(),
            bytes: 16,
            taken_at: Some(10),
            width: None,
            height: None,
            src_device: vec![0x11; 32],
            added_at: 10,
            thumb_state: 1,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        })
        .await
        .unwrap();
        db.upsert_asset_source(&storage::AssetSource {
            hash: hash.clone(),
            rel_path: "originals/b/locked_copy.jpg".into(),
            src_device: vec![0x22; 32],
            file_name: "locked_copy.jpg".into(),
            source_kind: "library".into(),
            source_album: None,
            added_at: 11,
        })
        .await
        .unwrap();

        let reconcile = Reconcile::new(db.clone(), dir.path());
        let io_res = reconcile
            .reconcile_missing_asset_with(&hash, "originals/a/gone.jpg", |_p| {
                Err(std::io::Error::new(
                    std::io::ErrorKind::PermissionDenied,
                    "transient EACCES on secondary copy",
                ))
            })
            .await;
        assert!(io_res.is_err(), "非 NotFound 的候选读取错误必须中止删除");
        assert!(
            db.get_asset(&hash).await.unwrap().is_some(),
            "候选副本 I/O 报错时绝不可误删 asset"
        );
        assert!(db
            .list_tombstones_for_asset(&hash)
            .await
            .unwrap()
            .is_empty());

        // 模拟并发流程已将资产主路径迁到 `originals/c/fresh.jpg`：
        let c_dir = dir.path().join("originals/c");
        std::fs::create_dir_all(&c_dir).unwrap();
        std::fs::write(c_dir.join("fresh.jpg"), b"fresh").unwrap();
        db.update_asset_rel_path(&hash, "originals/c/fresh.jpg")
            .await
            .unwrap();

        let stale_outcome = reconcile
            .reconcile_missing_asset(&hash, "originals/a/gone.jpg")
            .await
            .unwrap();
        assert_eq!(stale_outcome, MissingAssetOutcome::ConcurrentChanged);
        let asset_now = db.get_asset(&hash).await.unwrap().unwrap();
        assert_eq!(asset_now.rel_path, "originals/c/fresh.jpg");
    }

    /// #2264 反证场景 1：伴随 `.MOV` 被用户在库外直接删除后，`Reconcile` 清理失效 `asset_pair`，
    /// 主静图降级为普通静图（`motion_clips_for_assets` 返回空，时间线仅保留主静图本身）。
    ///
    /// 反证：若 `remove_asset` / `asset_pair` 级联清理或 `reconcile_stale_pairs` 被注释，
    /// 下方的 `get_pair_by_primary().is_none()` 与 `motion_clips_for_assets().is_empty()` 立即变红。
    #[tokio::test(flavor = "multi_thread")]
    async fn external_mov_deletion_clears_stale_pair_and_degrades_primary_to_still() {
        let dir = library_dir();
        let db = Db::open_in_memory().await.unwrap();
        let orig = dir.path().join("originals/dev/2026/12");
        std::fs::create_dir_all(&orig).unwrap();

        let still_path = orig.join("IMG_5001.JPG");
        let mov_path = orig.join("IMG_5001.MOV");
        std::fs::write(&still_path, b"still-bytes").unwrap();
        std::fs::write(&mov_path, b"mov-bytes-for-live").unwrap();
        let still_hash = core_index::hash_file(&still_path).unwrap().to_vec();
        let mov_hash = core_index::hash_file(&mov_path).unwrap().to_vec();

        let insert_one = |hash: Vec<u8>, rel: &str, mime: &str, len: i64| storage::Asset {
            hash,
            rel_path: rel.into(),
            media_type: mime.into(),
            bytes: len,
            taken_at: Some(1_783_000_000_000),
            width: Some(12),
            height: Some(8),
            src_device: vec![0x11; 32],
            added_at: 100,
            thumb_state: 0,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        };
        db.insert_asset(&insert_one(
            still_hash.clone(),
            "originals/dev/2026/12/IMG_5001.JPG",
            "image/jpeg",
            11,
        ))
        .await
        .unwrap();
        db.insert_asset(&insert_one(
            mov_hash.clone(),
            "originals/dev/2026/12/IMG_5001.MOV",
            "video/quicktime",
            18,
        ))
        .await
        .unwrap();
        db.upsert_asset_pair(&storage::AssetPair {
            pair_id: "live:delete-check".into(),
            pair_kind: PairKind::LivePhoto,
            primary_hash: still_hash.clone(),
            companion_hash: mov_hash.clone(),
            src_device: vec![0x11; 32],
            created_at: 100,
        })
        .await
        .unwrap();
        core_index::sync_albums_snapshot(&db, dir.path())
            .await
            .unwrap();

        // 用户在 Finder 中只删除伴随 .MOV，保留主静图
        std::fs::remove_file(&mov_path).unwrap();

        let reconcile = Reconcile::new(db.clone(), dir.path());
        let report = reconcile.run_once().await;
        assert_eq!(report.removed, 1);

        assert!(db.get_asset(&still_hash).await.unwrap().is_some());
        assert!(db.get_asset(&mov_hash).await.unwrap().is_none());
        assert!(
            db.get_pair_by_primary(&still_hash).await.unwrap().is_none(),
            "伴随 .MOV 外部删除后必须清理失效配对"
        );
        assert!(db
            .motion_clips_for_assets(std::slice::from_ref(&still_hash))
            .await
            .unwrap()
            .is_empty());

        let snap = core_index::read_albums_snapshot(dir.path())
            .unwrap()
            .unwrap();
        assert!(
            snap.pairs.is_empty(),
            "失效配对清理后 `.ppf/albums.json` 同步归零，防后续重建复活幽灵配对"
        );
    }

    /// #2264 反证场景 2：伴随 `.MOV` 被用户在库内移离原目录后，`adopt_orphans` 保住视频本身，
    /// `reconcile_stale_pairs` 清除失效 `asset_pair` 让原静图降级为普通照片、移出的视频独立显现；
    /// 若静图与 `.MOV` 双端成对迁入同一新目录，则必须保留配对关系。
    ///
    /// 反证：若把 `run_once` 里的 `self.reconcile_stale_pairs(&before_pairs).await;` 注释掉，
    /// 下方单侧移走 `.MOV` 后的 `get_pair_by_primary(&s1_hash).is_none()` 与独立视频时间线数量断言必红。
    #[tokio::test(flavor = "multi_thread")]
    async fn external_mov_move_away_clears_stale_pair_while_joint_move_keeps_pair() {
        let dir = library_dir();
        let db = Db::open_in_memory().await.unwrap();
        let dev = vec![0x33; 32];
        let orig_a = dir.path().join("originals/a");
        let orig_b = dir.path().join("originals/b");
        let moved_clips = dir.path().join("originals/moved_clips");
        let vacation = dir.path().join("originals/vacation");
        std::fs::create_dir_all(&orig_a).unwrap();
        std::fs::create_dir_all(&orig_b).unwrap();
        std::fs::create_dir_all(&moved_clips).unwrap();
        std::fs::create_dir_all(&vacation).unwrap();

        // 组 1：稍后仅把 MOV 单独移到 `originals/moved_clips/`
        let s1_p = orig_a.join("IMG_6001.JPG");
        let m1_p = orig_a.join("IMG_6001.MOV");
        std::fs::write(&s1_p, b"still-one-unique").unwrap();
        std::fs::write(&m1_p, b"mov-one-unique-bytes").unwrap();
        let s1_hash = core_index::hash_file(&s1_p).unwrap().to_vec();
        let m1_hash = core_index::hash_file(&m1_p).unwrap().to_vec();

        // 组 2：稍后把 JPG 与 MOV 双端同时移入 `originals/vacation/`
        let s2_p = orig_b.join("IMG_6002.JPG");
        let m2_p = orig_b.join("IMG_6002.MOV");
        std::fs::write(&s2_p, b"still-two-unique").unwrap();
        std::fs::write(&m2_p, b"mov-two-unique-bytes").unwrap();
        let s2_hash = core_index::hash_file(&s2_p).unwrap().to_vec();
        let m2_hash = core_index::hash_file(&m2_p).unwrap().to_vec();

        let seed = |hash: Vec<u8>, rel: &str, mime: &str| storage::Asset {
            hash,
            rel_path: rel.into(),
            media_type: mime.into(),
            bytes: 20,
            taken_at: Some(1_783_000_000_000),
            width: Some(12),
            height: Some(8),
            src_device: dev.clone(),
            added_at: 100,
            thumb_state: 0,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        };
        for (h, r, m) in [
            (s1_hash.clone(), "originals/a/IMG_6001.JPG", "image/jpeg"),
            (
                m1_hash.clone(),
                "originals/a/IMG_6001.MOV",
                "video/quicktime",
            ),
            (s2_hash.clone(), "originals/b/IMG_6002.JPG", "image/jpeg"),
            (
                m2_hash.clone(),
                "originals/b/IMG_6002.MOV",
                "video/quicktime",
            ),
        ] {
            db.insert_asset(&seed(h, r, m)).await.unwrap();
        }
        db.upsert_asset_pair(&storage::AssetPair {
            pair_id: "live:move-check-1".into(),
            pair_kind: PairKind::LivePhoto,
            primary_hash: s1_hash.clone(),
            companion_hash: m1_hash.clone(),
            src_device: dev.clone(),
            created_at: 100,
        })
        .await
        .unwrap();
        db.upsert_asset_pair(&storage::AssetPair {
            pair_id: "live:move-check-2".into(),
            pair_kind: PairKind::LivePhoto,
            primary_hash: s2_hash.clone(),
            companion_hash: m2_hash.clone(),
            src_device: dev.clone(),
            created_at: 101,
        })
        .await
        .unwrap();

        // 执行外部移动：组 1 单侧移走 MOV；组 2 双端成对迁入 vacation/
        std::fs::rename(&m1_p, moved_clips.join("IMG_6001.MOV")).unwrap();
        std::fs::rename(&s2_p, vacation.join("IMG_6002.JPG")).unwrap();
        std::fs::rename(&m2_p, vacation.join("IMG_6002.MOV")).unwrap();

        let reconcile = Reconcile::new(db.clone(), dir.path()).with_local_node_id(dev);
        let report = reconcile.run_once().await;
        assert_eq!(
            report.removed, 0,
            "所有文件仍在库内不同路径，不应误删资产行"
        );

        // 组 1 配对已解除：主图降级为普通静图，移走的 MOV 在主时间线中独立呈现
        assert!(
            db.get_pair_by_primary(&s1_hash).await.unwrap().is_none(),
            "单侧移出伴随 .MOV 后必须清除失效 asset_pair"
        );
        assert!(db
            .motion_clips_for_assets(std::slice::from_ref(&s1_hash))
            .await
            .unwrap()
            .is_empty());

        // 组 2 双端同迁保留配对，companion 继续折叠
        assert_eq!(
            db.get_pair_by_primary(&s2_hash)
                .await
                .unwrap()
                .unwrap()
                .companion_hash,
            m2_hash
        );
        let timeline = db
            .timeline_page_filtered(None, 20, &storage::TimelineFilter::default())
            .await
            .unwrap();
        assert_eq!(
            timeline.assets.len(),
            3,
            "组1静图 + 组1已拆出的MOV + 组2静图 共 3 条主网格条目（组2 MOV 仍折叠）"
        );
    }

    fn make_apple_exif_jpeg_with_cid(uuid: &str) -> Vec<u8> {
        let mut mn = Vec::new();
        mn.extend_from_slice(b"Apple iOS\0");
        mn.extend_from_slice(&[0x00, 0x01]);
        mn.extend_from_slice(b"MM");
        mn.extend_from_slice(&1u16.to_be_bytes());
        mn.extend_from_slice(&0x0011u16.to_be_bytes());
        mn.extend_from_slice(&2u16.to_be_bytes());
        mn.extend_from_slice(&((uuid.len() + 1) as u32).to_be_bytes());
        mn.extend_from_slice(&32u32.to_be_bytes());
        mn.extend_from_slice(&0u32.to_be_bytes());
        mn.extend_from_slice(uuid.as_bytes());
        mn.push(0);

        let mut tiff = Vec::new();
        tiff.extend_from_slice(b"MM\0*");
        tiff.extend_from_slice(&8u32.to_be_bytes());
        tiff.extend_from_slice(&1u16.to_be_bytes());
        tiff.extend_from_slice(&0x8769u16.to_be_bytes());
        tiff.extend_from_slice(&4u16.to_be_bytes());
        tiff.extend_from_slice(&1u32.to_be_bytes());
        tiff.extend_from_slice(&26u32.to_be_bytes());
        tiff.extend_from_slice(&0u32.to_be_bytes());
        tiff.extend_from_slice(&1u16.to_be_bytes());
        tiff.extend_from_slice(&0x927Cu16.to_be_bytes());
        tiff.extend_from_slice(&7u16.to_be_bytes());
        tiff.extend_from_slice(&(mn.len() as u32).to_be_bytes());
        tiff.extend_from_slice(&44u32.to_be_bytes());
        tiff.extend_from_slice(&0u32.to_be_bytes());
        tiff.extend_from_slice(&mn);

        let mut app1 = b"Exif\0\0".to_vec();
        app1.extend_from_slice(&tiff);
        let seg_len = u16::try_from(app1.len() + 2).unwrap();
        let mut out = vec![0xFF, 0xD8, 0xFF, 0xE1];
        out.extend_from_slice(&seg_len.to_be_bytes());
        out.extend_from_slice(&app1);
        out.extend_from_slice(&[0xFF, 0xC0, 0, 11, 8, 0, 2, 0, 4, 1, 1, 0x11, 0]);
        out.extend_from_slice(&[0xFF, 0xDA, 0, 8, 1, 1, 0, 0, 63, 0, 0x55, 0xFF, 0xD9]);
        out
    }

    fn make_qt_mov_with_cid(uuid: Option<&str>, salt: &[u8]) -> Vec<u8> {
        fn b4(typ: &[u8; 4], payload: &[u8]) -> Vec<u8> {
            let mut b = Vec::with_capacity(8 + payload.len());
            b.extend_from_slice(&((8 + payload.len()) as u32).to_be_bytes());
            b.extend_from_slice(typ);
            b.extend_from_slice(payload);
            b
        }
        let mut qt_ftyp = b"qt  ".to_vec();
        qt_ftyp.extend_from_slice(&0u32.to_be_bytes());
        qt_ftyp.extend_from_slice(b"qt  ");
        let mut out = b4(b"ftyp", &qt_ftyp);
        if let Some(cid) = uuid {
            let key_name = b"com.apple.quicktime.content.identifier";
            let mut key_entry = Vec::new();
            key_entry.extend_from_slice(&((8 + key_name.len()) as u32).to_be_bytes());
            key_entry.extend_from_slice(b"mdta");
            key_entry.extend_from_slice(key_name);
            let mut keys = vec![0u8; 4];
            keys.extend_from_slice(&1u32.to_be_bytes());
            keys.extend_from_slice(&key_entry);
            let mut data_payload = Vec::new();
            data_payload.extend_from_slice(&1u32.to_be_bytes());
            data_payload.extend_from_slice(&0u32.to_be_bytes());
            data_payload.extend_from_slice(cid.as_bytes());
            let ilst = b4(&1u32.to_be_bytes(), &b4(b"data", &data_payload));
            let mut meta = b4(b"hdlr", &[0u8; 24]);
            meta.extend_from_slice(&b4(b"keys", &keys));
            meta.extend_from_slice(&b4(b"ilst", &ilst));
            out.extend_from_slice(&b4(b"moov", &b4(b"meta", &meta)));
        }
        if !salt.is_empty() {
            out.extend_from_slice(&b4(b"free", salt));
        }
        out
    }

    /// #2264 组合反证：模拟生产 `Reconcile::run_once -> adopt_orphans` 删库恢复后连续多轮对账：
    /// 1. 跨目录改名的 Apple `ContentIdentifier` 配对（`live:` 前缀且不同目录/词干）与 `.ppf/albums.json` 跨目录快照配对均必须完整恢复并在后续 `Reconcile::run_once` 中绝不被 `reconcile_stale_pairs` 误删；
    /// 2. 只有当伴随 `.MOV` 真被外部删除，或在磁盘上被换掉成 CID 不匹配的 `.MOV` 时，才清理配对并降级回普通静图。
    ///
    /// 反证：若 `reconcile_stale_pairs` 不核验 `ContentIdentifier` 而直接按 `detached_live = pair_id.starts_with("live:") && !same_dir_stem` 删除，则首轮/次轮 `run_once` 后 `cid_s_hash` 配对立即被误删而变红。
    #[tokio::test(flavor = "multi_thread")]
    async fn production_reconcile_after_adopt_and_rebuild_keeps_cid_pairs_until_mov_deleted_or_mismatched(
    ) {
        let dir = library_dir();
        let dev = vec![0x44; 32];
        let orig_a = dir.path().join("originals/dir_a");
        let orig_b = dir.path().join("originals/dir_b");
        std::fs::create_dir_all(&orig_a).unwrap();
        std::fs::create_dir_all(&orig_b).unwrap();

        let cid_match = "77777777-8888-9999-AAAA-BBBBBBBBBBBB";
        let cid_s_p = orig_a.join("PHOTO_ALPHA.JPG");
        let cid_m_p = orig_b.join("CLIP_BETA.MOV");
        std::fs::write(&cid_s_p, make_apple_exif_jpeg_with_cid(cid_match)).unwrap();
        std::fs::write(&cid_m_p, make_qt_mov_with_cid(Some(cid_match), b"ok-mov")).unwrap();
        let cid_s_hash = core_index::hash_file(&cid_s_p).unwrap().to_vec();
        let cid_m_hash = core_index::hash_file(&cid_m_p).unwrap().to_vec();

        // 模拟删库后全新空库，直接运行生产入口 `Reconcile::run_once`
        let db = Db::open_in_memory().await.unwrap();
        let reconcile = Reconcile::new(db.clone(), dir.path()).with_local_node_id(dev);
        let r1 = reconcile.run_once().await;
        assert_eq!(r1.adopted, 2);

        assert_eq!(
            db.get_pair_by_primary(&cid_s_hash)
                .await
                .unwrap()
                .expect("生产路径 adopt_orphans + reconcile 后跨目录 CID 配对必须完整保留")
                .companion_hash,
            cid_m_hash
        );

        // 再跑第二轮 Reconcile（稳态对账）：跨目录 CID 配对仍不得误删
        let r2 = reconcile.run_once().await;
        assert_eq!(r2.removed, 0);
        assert!(
            db.get_pair_by_primary(&cid_s_hash).await.unwrap().is_some(),
            "多轮 Reconcile 后合法跨目录 CID 配对必须持续存活"
        );

        // 场景 A：把磁盘上的伴随 .MOV 换成 CID 明确不匹配的视频（即便仍在同路径）→ Reconcile 识别冲突并清除配对降级回静图
        std::fs::write(
            &cid_m_p,
            make_qt_mov_with_cid(Some("00000000-0000-0000-0000-000000000000"), b"mismatch"),
        )
        .unwrap();
        let _ = reconcile.run_once().await;
        assert!(
            db.get_pair_by_primary(&cid_s_hash).await.unwrap().is_none(),
            "伴随 .MOV 被换成不匹配 CID 后必须清除失效配对并降级回静图"
        );
        assert!(db
            .motion_clips_for_assets(std::slice::from_ref(&cid_s_hash))
            .await
            .unwrap()
            .is_empty());

        // 恢复匹配 .MOV 后重新配回（经 rebuild 再跑 Reconcile），再验证真正删除 .MOV 时降级
        std::fs::write(&cid_m_p, make_qt_mov_with_cid(Some(cid_match), b"ok-mov")).unwrap();
        core_index::rebuild(&db, dir.path(), &[0x44; 32])
            .await
            .unwrap();
        assert!(db.get_pair_by_primary(&cid_s_hash).await.unwrap().is_some());
        let r3 = reconcile.run_once().await;
        assert_eq!(r3.removed, 0);
        assert!(
            db.get_pair_by_primary(&cid_s_hash).await.unwrap().is_some(),
            "先 rebuild 再跑 Reconcile::run_once 同样不得误删合法跨目录配对"
        );

        std::fs::remove_file(&cid_m_p).unwrap();
        let r4 = reconcile.run_once().await;
        assert_eq!(r4.removed, 1);
        assert!(db.get_pair_by_primary(&cid_s_hash).await.unwrap().is_none());
    }
}
