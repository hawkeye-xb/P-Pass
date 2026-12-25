//! Query plane (T-033): timeline pages, thumbnails, blob tickets.
//!
//! 契约: `timeline.page` 走 repo; `thumb.get` 缓存命中直读，未生成触发
//! 即时生成（**5 s 超时回内置占位图**，绝不让 UI 干等）; `asset.blob_ticket`
//! 发 iroh-blobs 票据供原图/视频拉取。
//!
//! DESK-34 (#428): 生成路径加了 `ThumbGate`——同一 hash 的 in-flight 去重、
//! 失败/超时后的内存负缓存（带过期，daemon 重启即清空），以及失败 WARN 日志。
//!
//! IDX-06 (#442): 入库后的后台预生成（`crate::thumb_pregen`）与 `thumb.get`
//! 共用同一个 `ThumbGate` 和同一份收尾逻辑 [`settle_generation`]——同一
//! hash 不管谁先触发，底层只生成一次。`thumb.get` 的生成期间会点亮
//! `ThumbGate::foreground`，预生成见它非零就暂停取新活（前台优先）。
//!
//! DESK-35 (#441): 失败不再在最终路径留占位图（见 media-codec thumb.rs），
//! 且收尾时清掉最终路径上的残留文件——「最终路径有文件 ⇔ 真缩略图」，
//! 重试与否只由 gate 的负缓存（10 分钟 / 重启）决定。

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use base64::Engine as _;
use proto::{
    AssetMeta, AssetVerifyPresentReply, AssetVerifyPresentRequest, BlobTicketResponse, MotionClip,
    ThumbGet, ThumbSize, TimelineQuery, VerifyBinding, VERIFY_PRESENT_BATCH_MAX,
};
use storage::{AssetMetaExtra, Db, TimelineFilter, TimelineMediaKind};
use transport::Blobs;

use crate::layout::{TrustedLibraryRoot, TrustedRootLease};
use crate::relocate::{RelocationCoordinator, RelocationGuardState};
use crate::stats;

/// #2478：单次 `asset.verify_present` RPC 的 TLS 认证上下文（逐流透传，严禁跨 RPC 绑定 QUIC 连接 ID）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerifyAuthContext {
    pub peer: transport::NodeId,
    pub auth_pairing_id: String,
    pub daemon_instance_id: String,
}

/// 仅用于确定性并发交错测试的同步观察点。
#[doc(hidden)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VerifyProbeStage {
    AfterHead,
    AfterProbe,
}

/// The 5 s thumb-generation budget (契约).
pub(crate) const THUMB_BUDGET: Duration = Duration::from_secs(5);

/// DESK-34 (#428): how long a failed / over-budget generation keeps its
/// negative-cache entry. Within this window `thumb.get` for that hash answers
/// the placeholder immediately instead of spawning another generation (on a
/// Mac without ffmpeg that is another 4 s qlmanage). After it — or after a
/// daemon restart, since the table is in memory only — the next request
/// retries. Ten minutes: long enough that scrolling back and forth over the
/// same page never re-pays, short enough that a transient cause (a system
/// permission prompt the user has since answered) heals in one session.
///
/// DESK-35 (#441): a failed generation leaves nothing at the final thumb
/// paths (and [`settle_generation`] purges any stale file there), so this
/// window is the one and only retry bound for every failure kind.
pub(crate) const THUMB_RETRY_AFTER: Duration = Duration::from_secs(10 * 60);

/// Above this many entries, expired negative records are pruned on insert —
/// keeps the table bounded without a background sweeper.
const THUMB_GATE_PRUNE_AT: usize = 4096;

/// How many `thumb.get`-owned generations may run at once. The budget only
/// bounds how long a request waits: a generation past it keeps its thread
/// (and the decoder keeps its CPU) until it returns on its own. Without a
/// cap, every distinct slow file would add one more busy blocking thread.
/// A request that finds every slot taken answers the placeholder at once
/// and does not reserve the hash, so it is retried as soon as it is asked
/// again. Pre-generation has its own fixed-size pool and is not counted
/// here; the two together bound how many thumbnails decode at once.
pub(crate) const THUMB_FOREGROUND_MAX: usize = 4;

/// The thumbnail generator `thumb.get` (and the pre-generation pool) calls.
/// Production is always `media_codec::make_thumbs`; the indirection exists
/// so contract tests can count invocations and inject slow / failing
/// generations.
pub(crate) type ThumbGen = media_codec::ThumbGenerator;

#[derive(Debug, thiserror::Error)]
pub enum QueryError {
    #[error("storage: {0}")]
    Storage(#[from] storage::StorageError),
    #[error("bad request")]
    BadRequest,
    /// #1732：库不可用——库标记缺失、`.ppf/library-id` 缺失/不可读，或正在换库搬迁。
    /// 验真入口据此整批拒答（fail-closed），绝不逐项猜测。
    #[error("library unavailable")]
    LibraryUnavailable,
    #[error("unknown asset")]
    NotFound,
    #[error("blob ticket: {0}")]
    Ticket(String),
}

/// Cloneable query engine; the router holds one.
#[derive(Clone)]
pub struct QueryEngine {
    pub(crate) db: Db,
    blobs: Arc<Blobs>,
    pub(crate) library_root: PathBuf,
    pub(crate) thumbs_root: PathBuf,
    /// DESK-34 (#428): in-flight dedup + negative cache, shared by every
    /// clone of this engine (the router clones it — a per-clone table
    /// would silently defeat the dedup).
    pub(crate) gate: Arc<ThumbGate>,
    pub(crate) album_publisher: Arc<crate::album::Publisher>,
    pub(crate) generator: ThumbGen,
    pub(crate) budget: Duration,
    pub(crate) retry_after: Duration,
    /// #2478：会话级已锚定可信库根控制器（未启用或已失效一律 fail-closed）。
    pub(crate) trusted_root: TrustedLibraryRoot,
    /// #2478：本机数据根目录，供统一 `RelocationCoordinator` 核验挪库计划文件。
    pub(crate) local_base: Option<PathBuf>,
    /// #2478：挪库全周期代次协调器（生产共享进程级单例，测试可注入隔离实例）。
    pub(crate) relocation_coordinator: Arc<RelocationCoordinator>,
    /// 确定性并发测试钩子（生产恒为 `None`）。
    pub(crate) verify_probe_hook: Option<Arc<dyn Fn(VerifyProbeStage) + Send + Sync>>,
}

/// One hash's generation bookkeeping.
enum Slot {
    /// A generation is running. `done` flips to `true` once the owner task
    /// has finished all bookkeeping (state written, slot updated).
    InFlight {
        started: Instant,
        done: tokio::sync::watch::Receiver<bool>,
    },
    /// The last generation failed (placeholder outcome or task death).
    Failed { at: Instant },
}

pub(crate) struct ThumbGate {
    slots: Mutex<HashMap<[u8; 32], Slot>>,
    /// IDX-06 (#442): how many `thumb.get`-owned generations are running.
    /// Pre-generation waits for this to reach zero before taking new work,
    /// which is what "thumb.get 优先" means in practice: the background
    /// pool's threads are low priority, but a video's ffmpeg / qlmanage
    /// child process is not, so yielding is the only real lever.
    foreground: tokio::sync::watch::Sender<usize>,
    /// [`THUMB_FOREGROUND_MAX`] permits; a `thumb.get` generation holds one
    /// from reservation until its blocking task has actually returned.
    generations: Arc<tokio::sync::Semaphore>,
}

impl Default for ThumbGate {
    fn default() -> Self {
        Self::with_generation_cap(THUMB_FOREGROUND_MAX)
    }
}

/// Holds one unit of `ThumbGate::foreground` for as long as it lives —
/// a Drop guard, so a panicking owner task can never leave the counter
/// stuck above zero and starve pre-generation forever.
struct ForegroundGuard(tokio::sync::watch::Sender<usize>);

impl ForegroundGuard {
    fn new(gate: &ThumbGate) -> Self {
        gate.foreground.send_modify(|n| *n += 1);
        Self(gate.foreground.clone())
    }
}

impl Drop for ForegroundGuard {
    fn drop(&mut self) {
        self.0.send_modify(|n| *n = n.saturating_sub(1));
    }
}

/// What a `thumb.get` miss should do, decided under the gate lock.
pub(crate) enum Plan {
    /// Answer the placeholder now; do not generate. `retry_after` is when
    /// asking again can change the answer (DESK-34 #428, surfaced to the
    /// client as `ThumbData::retry_after_ms`).
    Placeholder { retry_after: Duration },
    /// Someone else is generating: wait, bounded by the original deadline.
    Wait {
        started: Instant,
        done: tokio::sync::watch::Receiver<bool>,
    },
    /// We reserved the slot: we must start the generation.
    Spawn {
        started: Instant,
        tx: tokio::sync::watch::Sender<bool>,
        done: tokio::sync::watch::Receiver<bool>,
        /// `thumb.get` only (see [`ThumbGate::plan_foreground`]).
        permit: Option<tokio::sync::OwnedSemaphorePermit>,
    },
}

impl ThumbGate {
    pub(crate) fn with_generation_cap(cap: usize) -> Self {
        Self {
            slots: Mutex::default(),
            foreground: tokio::sync::watch::Sender::new(0),
            generations: Arc::new(tokio::sync::Semaphore::new(cap)),
        }
    }

    /// Resolves once no `thumb.get`-owned generation is running.
    pub(crate) async fn foreground_idle(&self) {
        let mut rx = self.foreground.subscribe();
        let _ = rx.wait_for(|n| *n == 0).await;
    }

    /// Pre-generation's entry: its pool bounds its own concurrency.
    pub(crate) fn plan(&self, hash: &[u8; 32], budget: Duration, retry_after: Duration) -> Plan {
        self.plan_inner(hash, budget, retry_after, false)
    }

    /// `thumb.get`'s entry: a `Spawn` also carries a generation permit, taken
    /// under the same lock that reserves the slot, so a full cap never leaves
    /// a reserved slot behind for joiners to wait on.
    pub(crate) fn plan_foreground(
        &self,
        hash: &[u8; 32],
        budget: Duration,
        retry_after: Duration,
    ) -> Plan {
        self.plan_inner(hash, budget, retry_after, true)
    }

    fn plan_inner(
        &self,
        hash: &[u8; 32],
        budget: Duration,
        retry_after: Duration,
        foreground: bool,
    ) -> Plan {
        let mut slots = self.slots.lock().unwrap_or_else(|p| p.into_inner());
        match slots.get(hash) {
            Some(Slot::Failed { at }) if at.elapsed() < retry_after => {
                return Plan::Placeholder {
                    retry_after: retry_after - at.elapsed(),
                }
            }
            // Over budget and still running: a waiter would only time out
            // again — answer at once (the timeout half of the negative
            // cache), and never start a second generation for the hash.
            // The retry hint is one more budget: the generation is already
            // past it, and qlmanage's own deadline sits inside it.
            Some(Slot::InFlight { started, .. }) if started.elapsed() >= budget => {
                return Plan::Placeholder {
                    retry_after: budget,
                }
            }
            Some(Slot::InFlight { started, done }) => {
                return Plan::Wait {
                    started: *started,
                    done: done.clone(),
                }
            }
            _ => {}
        }
        let permit = if foreground {
            match Arc::clone(&self.generations).try_acquire_owned() {
                Ok(p) => Some(p),
                // Every slot is busy: nothing is reserved, ask again later.
                Err(_) => {
                    return Plan::Placeholder {
                        retry_after: budget,
                    }
                }
            }
        } else {
            None
        };
        let started = Instant::now();
        let (tx, done) = tokio::sync::watch::channel(false);
        slots.insert(
            *hash,
            Slot::InFlight {
                started,
                done: done.clone(),
            },
        );
        Plan::Spawn {
            started,
            tx,
            done,
            permit,
        }
    }

    /// Close out a generation: a failure becomes a negative record,
    /// anything else clears the slot so a later miss starts fresh.
    pub(crate) fn finish(&self, hash: &[u8; 32], failed: bool, retry_after: Duration) {
        let mut slots = self.slots.lock().unwrap_or_else(|p| p.into_inner());
        if failed {
            if slots.len() >= THUMB_GATE_PRUNE_AT {
                slots.retain(|_, s| match s {
                    Slot::Failed { at } => at.elapsed() < retry_after,
                    Slot::InFlight { .. } => true,
                });
            }
            slots.insert(*hash, Slot::Failed { at: Instant::now() });
        } else {
            slots.remove(hash);
        }
    }
}

/// 缩略图生成前采集的存量保护与源元数据上下文（`thumb.get` 与 `thumb_pregen` 共用）。
#[derive(Debug, Clone)]
pub(crate) struct GenerationContext {
    pub src: PathBuf,
    /// 存量 `thumb_state = 1` 且已有 `.256.jpg` 或 `.1024.jpg` 时为 `true`：
    /// 按需升级 `1440` 若失败，保留既有缩略图与 `thumb_state = 1` 不降级。
    pub preserve_existing_thumbs: bool,
    pub had_dims: bool,
    pub needs_duration: bool,
    pub had_thumbhash: bool,
    pub prev_meta_state: i64,
}

impl GenerationContext {
    pub(crate) fn from_asset(
        asset: &storage::Asset,
        src: PathBuf,
        preserve_existing_thumbs: bool,
    ) -> Self {
        Self {
            src,
            preserve_existing_thumbs,
            had_dims: asset.width.is_some() && asset.height.is_some(),
            needs_duration: asset.duration_ms.is_none()
                && (asset.media_type.starts_with("video/")
                    || asset.media_type == "application/octet-stream"),
            had_thumbhash: asset.thumbhash.is_some(),
            prev_meta_state: asset.meta_state,
        }
    }
}

enum CachedThumb {
    Hit(Vec<u8>),
    Miss,
    Unavailable(Duration),
}

/// DESK-34 / IDX-06: close out one generation — shared by the `thumb.get`
/// owner task and the pre-generation pool, so both write `thumb_state`,
/// log, and release the gate slot identically. `joined` is the generator's
/// result, or why there is none (task death, pool worker lost).
///
/// DESK-35 (#441): on failure, whatever sits at the final thumb paths is
/// removed (unless `ctx.preserve_existing_thumbs` protects valid legacy
/// `.256.jpg`/`.1024.jpg` during an on-demand `1440` upgrade).
#[allow(clippy::too_many_arguments)]
pub(crate) async fn settle_generation(
    db: &Db,
    gate: &ThumbGate,
    thumbs_root: &Path,
    hash: &[u8; 32],
    ctx: GenerationContext,
    joined: Result<media_codec::ThumbResult, String>,
    retry_after: Duration,
    tx: tokio::sync::watch::Sender<bool>,
) {
    let prefix = hash_prefix(hash);
    let mut generated_thumbhash: Option<Vec<u8>> = None;
    let (desired_thumb_state, failed) = match joined {
        Ok(result) => match result.outcome {
            media_codec::ThumbOutcome::Generated => {
                generated_thumbhash = result.thumbhash;
                (Some(1), false)
            }
            media_codec::ThumbOutcome::Placeholder { reason } => {
                tracing::warn!(
                    hash = %prefix,
                    reason = %reason,
                    "thumb generation failed; placeholder served"
                );
                ((!ctx.preserve_existing_thumbs).then_some(2), true)
            }
            // 解码子进程本机不可用：系统性问题，不记 thumb_state=2
            // （否则整库被永久冻成占位图），走 retry_after 重试。
            media_codec::ThumbOutcome::Unavailable { reason } => {
                tracing::error!(
                    hash = %prefix,
                    reason = %reason,
                    "decode sandbox unavailable; placeholder served, will retry"
                );
                (None, true)
            }
        },
        Err(e) => {
            tracing::warn!(
                hash = %prefix,
                reason = %e,
                "thumb generation task died; placeholder served"
            );
            ((!ctx.preserve_existing_thumbs).then_some(2), true)
        }
    };
    let paths = media_codec::thumb_paths(thumbs_root, hash);
    if failed {
        if ctx.preserve_existing_thumbs {
            let _ = tokio::fs::remove_file(&paths.t1440).await;
        } else {
            for p in paths.all() {
                let _ = tokio::fs::remove_file(p).await;
            }
        }
    } else {
        // 新 `.1440.jpg` 确认已落盘后再删除被取代的存量 `.1024.jpg`（含 pre-#441 占位残留），严守占盘 1x。
        if tokio::fs::try_exists(&paths.t1440).await.unwrap_or(false) {
            let _ = tokio::fs::remove_file(&paths.t1024).await;
        }
        let (pw, ph, pdur) = if !ctx.had_dims || ctx.needs_duration {
            let src = ctx.src.clone();
            let need_dims = !ctx.had_dims;
            let need_dur = ctx.needs_duration;
            tokio::task::spawn_blocking(move || {
                if !src.is_file() {
                    return (None, None, None);
                }
                let p = core_media::probe_media(&src);
                let (w, h) = if need_dims {
                    (p.width, p.height)
                } else {
                    (None, None)
                };
                let dur = if need_dur { p.duration_ms } else { None };
                (w, h, dur)
            })
            .await
            .unwrap_or((None, None, None))
        } else {
            (None, None, None)
        };
        if generated_thumbhash.is_some() || pw.is_some() || ph.is_some() || pdur.is_some() {
            let final_has_dims = ctx.had_dims || (pw.is_some() && ph.is_some());
            let final_has_th = ctx.had_thumbhash || generated_thumbhash.is_some();
            let next_meta_state = if final_has_dims && final_has_th {
                1
            } else if ctx.prev_meta_state == 2 {
                2
            } else {
                0
            };
            if let Err(e) = db
                .set_asset_meta(
                    hash,
                    pw.map(i64::from),
                    ph.map(i64::from),
                    pdur.and_then(|ms| i64::try_from(ms).ok()),
                    generated_thumbhash.as_deref(),
                    next_meta_state,
                )
                .await
            {
                tracing::warn!(hash = %prefix, "asset meta write failed: {e}");
            }
        }
    }
    if let Some(state) = desired_thumb_state {
        if let Err(e) = db.set_thumb_state(hash, state).await {
            tracing::warn!(hash = %prefix, "thumb_state write failed: {e}");
        }
    }
    gate.finish(hash, failed, retry_after);
    let _ = tx.send(true);
}

/// DESK-34 (#428): one `thumb.get` answer — the bytes, whether they are
/// the built-in placeholder, and (for a placeholder) when a retry can help.
/// `retry_after == 0` on a placeholder means retrying is pointless.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ThumbReply {
    pub bytes: Vec<u8>,
    pub placeholder: bool,
    pub retry_after: Duration,
}

impl ThumbReply {
    fn real(bytes: Vec<u8>) -> Self {
        Self {
            bytes,
            placeholder: false,
            retry_after: Duration::ZERO,
        }
    }

    /// The wire form (`ThumbData`); the new fields are skipped for a real
    /// thumb, so that frame is unchanged from before #428.
    pub fn into_wire(self) -> proto::ThumbData {
        use base64::Engine as _;
        proto::ThumbData {
            jpeg_base64: base64::engine::general_purpose::STANDARD.encode(&self.bytes),
            placeholder: self.placeholder,
            retry_after_ms: u64::try_from(self.retry_after.as_millis()).unwrap_or(u64::MAX),
        }
    }
}

/// Short, log-friendly hash prefix.
pub(crate) fn hash_prefix(hash: &[u8; 32]) -> String {
    hash[..6].iter().map(|b| format!("{b:02x}")).collect()
}

impl QueryEngine {
    pub fn new(db: Db, blobs: Arc<Blobs>, library_root: impl Into<PathBuf>) -> Self {
        let root = library_root.into();
        Self {
            db,
            blobs,
            thumbs_root: root.join(".ppf/thumbs"),
            library_root: root,
            gate: Arc::default(),
            album_publisher: Arc::default(),
            generator: Arc::new(|hash: &[u8; 32], src: &Path, root: &Path| {
                media_codec::make_thumbs(hash, src, root)
            }),
            budget: THUMB_BUDGET,
            retry_after: THUMB_RETRY_AFTER,
            trusted_root: TrustedLibraryRoot::disabled(),
            local_base: None,
            relocation_coordinator: RelocationCoordinator::global(),
            verify_probe_hook: None,
        }
    }

    /// #1260：缩略图放本机（`LibraryLayout::thumbs`）；不调时沿用库盘 `.ppf/thumbs`（老布局）。
    pub fn with_thumbs_root(mut self, thumbs_root: impl Into<PathBuf>) -> Self {
        self.thumbs_root = thumbs_root.into();
        self
    }

    /// #2478：注入经开库持久锚点校验通过的可信库根控制器。
    pub fn with_trusted_root(mut self, trusted_root: TrustedLibraryRoot) -> Self {
        self.trusted_root = trusted_root;
        self
    }

    /// #2478：注入本机数据目录与统一挪库协调器，供 `verify_present` 首尾代次复核使用。
    pub fn with_relocation_guard(
        mut self,
        local_base: impl Into<PathBuf>,
        coordinator: Arc<RelocationCoordinator>,
    ) -> Self {
        self.local_base = Some(local_base.into());
        self.relocation_coordinator = coordinator;
        self
    }

    /// 确定性测试用同步钩子：在 `verify_present` 的 Head 之后 / Probe 之后触发回调，零 `sleep`。
    #[doc(hidden)]
    pub fn with_verify_probe_hook(
        mut self,
        hook: impl Fn(VerifyProbeStage) + Send + Sync + 'static,
    ) -> Self {
        self.verify_probe_hook = Some(Arc::new(hook));
        self
    }

    /// TEL-04 / #949: `thumb()`/`original()` each write one local
    /// `first_byte` stats line (ms/kind) per successful request.
    fn record_first_byte(&self, started: std::time::Instant, kind: &'static str) {
        stats::record(stats::Event::FirstByte {
            ms: started.elapsed().as_millis() as u64,
            kind,
        });
    }

    /// 库根目录路径，供共享 `album.*` 处理器同步 `.ppf/albums.json`。
    pub fn library_root(&self) -> &Path {
        &self.library_root
    }

    /// `timeline.page`: keyset pagination straight off the repo, with optional
    /// device / album / media_kind filtering and extended metadata hydration.
    pub async fn timeline(&self, q: &TimelineQuery) -> Result<proto::TimelinePage, QueryError> {
        let device_id = match q.device_id.as_deref() {
            Some(hex) => Some(parse_hex_32(hex).ok_or(QueryError::BadRequest)?.to_vec()),
            None => None,
        };
        let album_id = q
            .album_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let media_kind = match q.media_kind.as_deref() {
            None => None,
            Some("photo") => Some(TimelineMediaKind::Photo),
            Some("video") => Some(TimelineMediaKind::Video),
            Some(_) => return Err(QueryError::BadRequest),
        };
        let filter = TimelineFilter {
            device_id,
            album_id,
            media_kind,
        };
        let page = match self
            .db
            .timeline_page_filtered(q.cursor.as_deref(), q.limit, &filter)
            .await
        {
            Ok(p) => p,
            Err(storage::StorageError::InvalidCursor) => return Err(QueryError::BadRequest),
            Err(e) => return Err(QueryError::Storage(e)),
        };
        let hashes: Vec<Vec<u8>> = page.assets.iter().map(|a| a.hash.clone()).collect();
        let extras = self.db.asset_meta_extras(&hashes).await?;
        Ok(proto::TimelinePage {
            items: page
                .assets
                .iter()
                .map(|a| asset_meta_with_extra(a, extras.get(&a.hash)))
                .collect(),
            next: page.next_cursor,
        })
    }

    /// `asset.meta`: one asset by hash.
    pub async fn asset_meta(&self, hash_hex: &str) -> Result<AssetMeta, QueryError> {
        let hash = parse_hex_32(hash_hex).ok_or(QueryError::NotFound)?;
        let asset = self
            .db
            .get_asset(&hash)
            .await?
            .ok_or(QueryError::NotFound)?;
        let extras = self
            .db
            .asset_meta_extras(std::slice::from_ref(&asset.hash))
            .await?;
        Ok(asset_meta_with_extra(&asset, extras.get(&asset.hash)))
    }

    /// `thumb.get` bytes only — see [`Self::thumb_reply`].
    pub async fn thumb(&self, t: &ThumbGet) -> Result<Vec<u8>, QueryError> {
        Ok(self.thumb_reply(t).await?.bytes)
    }

    async fn read_cached_thumb(
        &self,
        paths: &media_codec::ThumbPaths,
        size: ThumbSize,
        started: Instant,
    ) -> CachedThumb {
        let path = match size {
            ThumbSize::S256 => &paths.t256,
            ThumbSize::S1024 => &paths.t1024,
            ThumbSize::S1440 => &paths.t1440,
        };
        match tokio::fs::read(path).await {
            Ok(bytes) => return CachedThumb::Hit(bytes),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => {
                tracing::warn!("thumbnail cache read failed: {e}");
                return CachedThumb::Unavailable(self.retry_after);
            }
        }
        if size != ThumbSize::S1024 {
            return CachedThumb::Miss;
        }
        match tokio::fs::try_exists(&paths.t1440).await {
            Ok(false) => return CachedThumb::Miss,
            Ok(true) => {}
            Err(e) => {
                tracing::warn!("preview cache lookup failed: {e}");
                return CachedThumb::Unavailable(self.retry_after);
            }
        }

        // Keep legacy responses within their wire limit without adding a disk tier.
        let remaining = || self.budget.saturating_sub(started.elapsed());
        let Ok(Ok(permit)) = tokio::time::timeout(
            remaining(),
            Arc::clone(&self.gate.generations).acquire_owned(),
        )
        .await
        else {
            return CachedThumb::Unavailable(self.budget);
        };
        if remaining().is_zero() {
            return CachedThumb::Unavailable(self.budget);
        }
        let source = paths.t1440.clone();
        let budget = self.budget;
        let foreground = ForegroundGuard::new(&self.gate);
        let job = tokio::task::spawn_blocking(move || {
            let (_permit, _foreground) = (permit, foreground);
            let remaining = budget.saturating_sub(started.elapsed());
            if remaining.is_zero() {
                return Ok(None);
            }
            media_codec::resize_cached_preview(&source, size as u32, remaining).map(Some)
        });
        match tokio::time::timeout(remaining(), job).await {
            Ok(Ok(Ok(Some(bytes)))) => CachedThumb::Hit(bytes),
            Ok(Ok(Ok(None))) => CachedThumb::Unavailable(self.budget),
            Ok(Ok(Err(e))) => {
                tracing::warn!("legacy preview conversion failed: {e}");
                CachedThumb::Unavailable(self.retry_after)
            }
            Ok(Err(e)) => {
                tracing::warn!("legacy preview conversion task failed: {e}");
                CachedThumb::Unavailable(self.retry_after)
            }
            Err(_) => CachedThumb::Unavailable(self.budget),
        }
    }

    /// `thumb.get`: cache hit reads the file; miss generates within the
    /// budget; over-budget (or unknown asset) answers the placeholder —
    /// a grid never blocks on a slow decode.
    ///
    /// DESK-34 (#428): the answer says whether it is the placeholder and,
    /// if so, when asking again can help — so a client can re-fetch once
    /// instead of keeping the gray square for as long as it is on screen.
    pub async fn thumb_reply(&self, t: &ThumbGet) -> Result<ThumbReply, QueryError> {
        let started = std::time::Instant::now();
        let size = t.size;
        let placeholder = |retry_after: Duration| ThumbReply {
            bytes: media_codec::placeholder_jpeg(size as u32),
            placeholder: true,
            retry_after,
        };
        let Some(hash) = parse_hash(&t.hash) else {
            self.record_first_byte(started, "thumb");
            return Ok(placeholder(Duration::ZERO));
        };
        let paths = media_codec::thumb_paths(&self.thumbs_root, &hash);
        let cached = match self.read_cached_thumb(&paths, size, started).await {
            CachedThumb::Hit(bytes) => Some(ThumbReply::real(bytes)),
            CachedThumb::Unavailable(retry_after) => Some(placeholder(retry_after)),
            CachedThumb::Miss => None,
        };
        if let Some(reply) = cached {
            self.record_first_byte(started, "thumb");
            return Ok(reply);
        }

        // Miss: the asset must exist.
        let Some(asset) = self.db.get_asset(&hash).await? else {
            self.record_first_byte(started, "thumb");
            return Ok(placeholder(Duration::ZERO));
        };

        // #1150: the source must resolve inside the library root; a recorded
        // path that escapes (`..`, absolute, outward symlink) is never opened.
        let Ok(src) =
            core_index::resolve_in_library_or_missing(&self.library_root, &asset.rel_path)
        else {
            tracing::warn!(hash = %hash_prefix(&hash), "thumb source is outside the library; placeholder served");
            self.record_first_byte(started, "thumb");
            return Ok(placeholder(self.retry_after));
        };

        let preserve_existing_thumbs = asset.thumb_state == 1
            && (tokio::fs::try_exists(&paths.t256).await.unwrap_or(false)
                || tokio::fs::try_exists(&paths.t1024).await.unwrap_or(false));
        let ctx = GenerationContext::from_asset(&asset, src, preserve_existing_thumbs);

        // DESK-34 (#428): consult the gate before spawning anything — a
        // recent failure answers at once, a running generation is joined
        // instead of duplicated. No `.await` may sit between reserving a
        // slot (`Plan::Spawn`) and `spawn_generation`: a request dropped
        // there (connection closed) would leave the slot InFlight with no
        // owner, wedging the hash on the placeholder until restart.
        let (gen_started, mut done) =
            match self
                .gate
                .plan_foreground(&hash, self.budget, self.retry_after)
            {
                Plan::Placeholder { retry_after } => {
                    self.record_first_byte(started, "thumb");
                    return Ok(placeholder(retry_after));
                }
                Plan::Wait { started, done } => (started, done),
                Plan::Spawn {
                    started: gen_started,
                    tx,
                    done,
                    permit,
                } => {
                    self.spawn_generation(hash, ctx, tx, permit);
                    (gen_started, done)
                }
            };

        // Bounded wait on the shared deadline (the generation's start, not
        // this request's): joiners never stretch the 5 s promise.
        let remaining = self.budget.saturating_sub(gen_started.elapsed());
        let finished = tokio::time::timeout(remaining, done.wait_for(|d| *d))
            .await
            .is_ok();
        let result = if finished {
            // Finished without a file = the generation failed and the
            // negative cache now holds the hash for the full window.
            match self.read_cached_thumb(&paths, size, started).await {
                CachedThumb::Hit(bytes) => ThumbReply::real(bytes),
                CachedThumb::Miss => placeholder(self.retry_after),
                CachedThumb::Unavailable(retry_after) => placeholder(retry_after),
            }
        } else {
            // Budget blown: placeholder now; the owner task keeps running
            // and the file may still land on disk for a later request.
            placeholder(self.budget)
        };
        self.record_first_byte(started, "thumb");
        Ok(result)
    }

    /// DESK-34 (#428): run one generation to completion, detached from any
    /// requester. It owns the bookkeeping the old timeout branch skipped:
    /// `thumb_state` is written whenever the generation ends (even past the
    /// budget), failures land in the negative cache, and every failure or
    /// budget overrun is a WARN carrying hash prefix and reason — before
    /// this, thumbnail generation logged nothing at all.
    fn spawn_generation(
        &self,
        hash: [u8; 32],
        ctx: GenerationContext,
        tx: tokio::sync::watch::Sender<bool>,
        permit: Option<tokio::sync::OwnedSemaphorePermit>,
    ) {
        let db = self.db.clone();
        let gate = Arc::clone(&self.gate);
        let generator = Arc::clone(&self.generator);
        let thumbs_root = self.thumbs_root.clone();
        let (budget, retry_after) = (self.budget, self.retry_after);
        // Taken synchronously, before the task exists: pre-generation must
        // already see the foreground as busy by the time `thumb()` returns.
        let foreground = ForegroundGuard::new(&self.gate);
        tokio::spawn(async move {
            let _foreground = foreground;
            // Released only after the blocking task has returned — an
            // over-budget generation keeps occupying its slot.
            let _permit = permit;
            let prefix = hash_prefix(&hash);
            let root = thumbs_root.clone();
            let src = ctx.src.clone();
            let mut handle = tokio::task::spawn_blocking(move || generator(&hash, &src, &root));
            let joined = match tokio::time::timeout(budget, &mut handle).await {
                Ok(joined) => joined,
                Err(_) => {
                    tracing::warn!(
                        hash = %prefix,
                        reason = "timeout",
                        "thumb generation exceeded the {budget:?} budget; placeholder served, \
                         hash short-circuited until it finishes"
                    );
                    handle.await
                }
            };
            settle_generation(
                &db,
                &gate,
                &thumbs_root,
                &hash,
                ctx,
                joined.map_err(|e| e.to_string()),
                retry_after,
                tx,
            )
            .await;
        });
    }

    /// #1150: resolve an indexed `rel_path` to a real path inside the library
    /// root, or `NotFound` (never say why to the peer; the reason is logged).
    fn confined(&self, rel_path: &str) -> Result<PathBuf, QueryError> {
        core_index::resolve_in_library(&self.library_root, rel_path).map_err(|e| {
            tracing::warn!("#1150: refusing to read outside the library: {e}");
            QueryError::NotFound
        })
    }

    /// #1732 / #2478：`asset.verify_present` —— 严格三段式强绑定实盘 `stat` 验真：
    ///
    /// 1. **Head**：获取已锚定可信库根租约，核对实时配对、统一挪库协调器 `Idle { epoch }`、
    ///    同一受限句柄下的 `.ppf/library-id` 与物理标记、以及当前挂载路径仍解析到同一物理根；
    ///    构造无状态四元组 `VerifyBinding`（无论请求是否携带 `expected_binding`，均走同一条
    ///    可信探测路径并回填 `reply.binding`）；若携带 `expected_binding` 且失配即整批拒答。
    /// 2. **Probe**：对去重后的合法 64 位小写 hex（上限 [`VERIFY_PRESENT_BATCH_MAX`]）逐项经
    ///    `stat_confined_at(trusted.pinned_root, rel, expected)` 核对普通文件同卷且精确字节长度；
    ///    仅主路径明确 `NotFound` 时顺查 `asset_source`，`PermissionDenied`/越界软链/目录/截断
    ///    一律 fail-closed 归 `missing` 且不得靠别名翻案。
    /// 3. **Tail**：复核可信根未失效、当前挂载路径仍指向同一物理根与标记、配对未变、挪库代次
    ///    仍为同一 `Idle { epoch }`；任一变化整批作废返 [`QueryError::LibraryUnavailable`]。
    pub async fn verify_present(
        &self,
        auth: &VerifyAuthContext,
        req: &AssetVerifyPresentRequest,
    ) -> Result<AssetVerifyPresentReply, QueryError> {
        let Some(lease) = self.trusted_root.try_acquire() else {
            return Err(QueryError::LibraryUnavailable);
        };
        let Some(local_base) = self.local_base.clone() else {
            return Err(QueryError::LibraryUnavailable);
        };
        if !crate::layout::is_lower_hex_16(&auth.daemon_instance_id)
            || auth.auth_pairing_id.is_empty()
        {
            return Err(QueryError::LibraryUnavailable);
        }
        if !self.pairing_matches(auth) {
            return Err(QueryError::LibraryUnavailable);
        }

        let head_epoch = self.verify_root_snapshot(&lease, &local_base, None).await?;
        let head_binding = VerifyBinding {
            pairing_id: auth.auth_pairing_id.clone(),
            library_id: lease.library_id().to_string(),
            daemon_instance_id: auth.daemon_instance_id.clone(),
            root_fingerprint: compute_root_fingerprint(
                &auth.daemon_instance_id,
                lease.library_id(),
                lease.canonical_root(),
                lease.root_identity(),
                lease.marker_identity(),
                head_epoch,
            ),
        };
        if let Some(expected) = &req.expected_binding {
            if expected != &head_binding {
                return Err(QueryError::LibraryUnavailable);
            }
        }

        if req.hashes.len() > VERIFY_PRESENT_BATCH_MAX {
            return Err(QueryError::BadRequest);
        }
        // 去重（保持首次出现顺序）并严格校验 64 位小写 hex；任何一条不合法整批拒。
        let mut unique: Vec<&str> = Vec::with_capacity(req.hashes.len());
        let mut seen = std::collections::HashSet::with_capacity(req.hashes.len());
        for hex in &req.hashes {
            if !is_lower_hex_32(hex) {
                return Err(QueryError::BadRequest);
            }
            if seen.insert(hex.as_str()) {
                unique.push(hex.as_str());
            }
        }

        if let Some(hook) = &self.verify_probe_hook {
            hook(VerifyProbeStage::AfterHead);
        }

        let mut verified = Vec::with_capacity(unique.len());
        let mut missing = Vec::with_capacity(unique.len());
        for hex in unique {
            let Some(hash) = parse_hex_32(hex) else {
                return Err(QueryError::BadRequest);
            };
            if self.asset_present_on_disk_at(&lease, &hash).await {
                verified.push(hex.to_string());
            } else {
                missing.push(hex.to_string());
            }
        }

        if let Some(hook) = &self.verify_probe_hook {
            hook(VerifyProbeStage::AfterProbe);
        }

        // Tail 复核：可信根未失效、实时配对未变、当前挂载仍解析为同一物理根与标记、挪库代次未变。
        if !self.trusted_root.is_valid() || !self.pairing_matches(auth) {
            return Err(QueryError::LibraryUnavailable);
        }
        self.verify_root_snapshot(&lease, &local_base, Some(head_epoch))
            .await?;

        Ok(AssetVerifyPresentReply {
            verified,
            missing,
            binding: Some(head_binding),
        })
    }

    fn pairing_matches(&self, auth: &VerifyAuthContext) -> bool {
        self.db
            .active_pairing(&auth.peer.0)
            .is_some_and(|p| p.id == auth.auth_pairing_id)
    }

    /// Head / Tail 共用的可信根与挪库代次核验：
    /// 1. `relocation_coordinator.guard_state(local_base)` 必须为 `Idle { epoch }`（Tail 还要求等于 `expected_epoch`）；
    /// 2. 通过 `lease.pinned_root()` 读取 `.ppf/library-id`（32 位小写 hex）且物理身份与锚点一致；
    /// 3. 从当前挂载路径 `self.library_root` 不跟随探测，验证仍解析到同一个物理根与标记身份。
    async fn verify_root_snapshot(
        &self,
        lease: &TrustedRootLease,
        local_base: &Path,
        expected_epoch: Option<u64>,
    ) -> Result<u64, QueryError> {
        let mount_path = self.library_root.clone();
        let local_base = local_base.to_path_buf();
        let coordinator = Arc::clone(&self.relocation_coordinator);
        let checked = lease
            .with_blocking(move |active| {
                let epoch = match coordinator.guard_state(&local_base) {
                    RelocationGuardState::Idle { epoch } => epoch,
                    RelocationGuardState::BlockedOrUnknown => return None,
                };
                if let Some(want) = expected_epoch {
                    if epoch != want {
                        return None;
                    }
                }
                let (pinned_id, pinned_marker_id) =
                    crate::layout::read_library_id_from_pinned(active.pinned_root()).ok()?;
                if pinned_id != active.library_id() || pinned_marker_id != active.marker_identity()
                {
                    return None;
                }
                let (cur_pinned, cur_id, cur_marker_id) =
                    crate::layout::probe_pinned_library_identity(&mount_path).ok()?;
                let same_mount = cur_pinned.root_identity() == active.root_identity()
                    && cur_id == active.library_id()
                    && cur_marker_id == active.marker_identity();
                drop(cur_pinned);
                same_mount.then_some(epoch)
            })
            .await
            .ok()
            .flatten();
        checked.ok_or(QueryError::LibraryUnavailable)
    }

    /// #1732 / #2478：相对已锚定根句柄核对单个 hash。索引缺失或字节数非正 ⇒ missing。
    /// 仅当主路径明确 `NotFound` 时顺查 `asset_source` 里其余已登记路径；`Refused`（目录、
    /// 截断、0 字节、越界软链、`PermissionDenied`、跨卷、I/O 错）严禁靠别名翻案。
    async fn asset_present_on_disk_at(&self, lease: &TrustedRootLease, hash: &[u8]) -> bool {
        let Ok(Some(asset)) = self.db.get_asset(hash).await else {
            return false;
        };
        if asset.bytes <= 0 {
            return false;
        }
        let expected = asset.bytes as u64;
        let primary_rel = asset.rel_path.clone();
        let primary = {
            let rel = primary_rel.clone();
            lease
                .with_blocking(move |active| stat_confined_at(active.pinned_root(), &rel, expected))
                .await
                .unwrap_or(StatOutcome::Refused)
        };
        match primary {
            StatOutcome::Verified => return true,
            StatOutcome::Refused => return false,
            StatOutcome::NotFound => {}
        }
        let Ok(paths) = self.db.list_distinct_source_rel_paths(hash).await else {
            return false;
        };
        let candidates: Vec<String> = paths
            .into_iter()
            .filter(|rel| rel != &primary_rel)
            .collect();
        if candidates.is_empty() {
            return false;
        }
        lease
            .with_blocking(move |active| {
                candidates.iter().any(|rel| {
                    stat_confined_at(active.pinned_root(), rel, expected) == StatOutcome::Verified
                })
            })
            .await
            .unwrap_or(false)
    }

    /// `asset.blob_ticket`: make the original fetchable and hand out a
    /// ticket. Import is idempotent (content-addressed store).
    pub async fn blob_ticket(&self, hash_hex: &str) -> Result<BlobTicketResponse, QueryError> {
        let hash = parse_hash(hash_hex).ok_or(QueryError::NotFound)?;
        let asset = self
            .db
            .get_asset(&hash)
            .await?
            .ok_or(QueryError::NotFound)?;
        let abs = self.confined(&asset.rel_path)?;
        let ticket = self
            .blobs
            .push(hash, &abs)
            .await
            .map_err(|e| QueryError::Ticket(e.to_string()))?;
        Ok(BlobTicketResponse { ticket })
    }

    /// DESK-03: `asset.path` — the ORIGINAL file's absolute path on disk.
    /// 桌面壳与 daemon 同机：Finder 揭示直接指向这个路径（读 rel_path
    /// 拼 library_root，不做任何复制）。仅桌面 IPC 消费，不走网络平面。
    pub async fn asset_path(&self, hash_hex: &str) -> Result<PathBuf, QueryError> {
        let hash = parse_hash(hash_hex).ok_or(QueryError::NotFound)?;
        let asset = self
            .db
            .get_asset(&hash)
            .await?
            .ok_or(QueryError::NotFound)?;
        self.confined(&asset.rel_path)
    }

    /// #248 / #2176：返回某资产的全部去重来源设备 NodeId（按首次入库时间升序）。
    /// 仅本地桌面 IPC 详情页消费，不走网络协议；空/非 32 字节的来源（如本地采纳）跳过。
    pub async fn asset_source_devices(&self, hash_hex: &str) -> Result<Vec<String>, QueryError> {
        let hash = parse_hash(hash_hex).ok_or(QueryError::NotFound)?;
        let sources = self.db.list_asset_sources(&hash).await?;
        let mut out: Vec<String> = Vec::new();
        for src in sources {
            if src.src_device.len() != 32 {
                continue;
            }
            let hex: String = src.src_device.iter().map(|b| format!("{b:02x}")).collect();
            if !out.contains(&hex) {
                out.push(hex);
            }
        }
        Ok(out)
    }
}

/// storage 行 → 线上元数据: taken_at ms→s, MIME → "photo"/"video" 粗类，
/// 同时回填可选的 `duration_ms`、`thumbhash`、`source_count`、`pair_id`、`pair_role`、`motion_clip`。
pub(crate) fn asset_meta_with_extra(
    a: &storage::Asset,
    extra: Option<&AssetMetaExtra>,
) -> AssetMeta {
    AssetMeta {
        hash: a.hash.iter().map(|b| format!("{b:02x}")).collect(),
        taken_at: a.taken_at.unwrap_or(0) / 1000,
        media_type: if a.media_type.starts_with("video/") {
            "video".into()
        } else {
            "photo".into()
        },
        width: a.width.unwrap_or(0) as u32,
        height: a.height.unwrap_or(0) as u32,
        bytes: a.bytes.max(0) as u64,
        src_device: (a.src_device.len() == 32)
            .then(|| a.src_device.iter().map(|b| format!("{b:02x}")).collect()),
        duration_ms: a.duration_ms.and_then(|v| u64::try_from(v).ok()),
        thumbhash: a
            .thumbhash
            .as_ref()
            .filter(|b| !b.is_empty())
            .map(|b| base64::engine::general_purpose::STANDARD.encode(b)),
        source_count: extra.and_then(|e| e.source_count),
        pair_id: extra.and_then(|e| e.pair_id.clone()),
        pair_role: extra.and_then(|e| e.pair_role.clone()),
        motion_clip: extra
            .and_then(|e| e.motion_clip.as_ref())
            .map(|clip| MotionClip {
                blob_hash: clip.blob_hash.iter().map(|b| format!("{b:02x}")).collect(),
                offset: clip.offset,
                length: clip.length,
                kind: clip.kind.as_str().to_owned(),
            }),
    }
}

#[cfg(test)]
fn asset_meta(a: &storage::Asset) -> AssetMeta {
    asset_meta_with_extra(a, None)
}

/// #1732：严格 64 位**小写** hex（BLAKE3 的规范线格式）。大写、`0x` 前缀、
/// 空白、长度不符一律不合法——批内一条不合法整批 `bad_request`。
fn is_lower_hex_32(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// #1732：单个路径的限域实盘核对结果。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum StatOutcome {
    /// 限域解析成功，且是普通文件、字节数与索引一致。
    Verified,
    /// 路径确实不存在（可以顺查其他已登记路径）。
    NotFound,
    /// 其余一切（目录、大小不符、权限拒绝、越界/逃逸、损坏软链、I/O 错）：fail-closed。
    Refused,
}

/// #2478：键控 BLAKE3 计算 `VerifyBinding.root_fingerprint`（不外发原始路径）。
fn compute_root_fingerprint(
    daemon_instance_id: &str,
    library_id: &str,
    canonical_root: &Path,
    root_identity: platform::PhysicalFileId,
    marker_identity: platform::PhysicalFileId,
    relocate_epoch: u64,
) -> String {
    let key = blake3::derive_key(
        "p-pass.verify-binding.root-fingerprint.v1",
        daemon_instance_id.as_bytes(),
    );
    let mut hasher = blake3::Hasher::new_keyed(&key);
    let feed = |h: &mut blake3::Hasher, bytes: &[u8]| {
        h.update(&(bytes.len() as u64).to_le_bytes());
        h.update(bytes);
    };
    feed(&mut hasher, library_id.as_bytes());
    feed(&mut hasher, canonical_root.as_os_str().as_encoded_bytes());
    hasher.update(&root_identity.to_le_bytes());
    hasher.update(&marker_identity.to_le_bytes());
    hasher.update(&relocate_epoch.to_le_bytes());
    hasher.finalize().to_hex().to_string()
}

/// #1732 / #2478：相对已锚定库根句柄逐级不跟随执行实盘 `stat` 核对（普通文件、同卷且精确字节长度 > 0）。
/// 不读文件内容、不重算 BLAKE3。
fn stat_confined_at(pinned: &platform::PinnedLibraryRoot, rel: &str, expected: u64) -> StatOutcome {
    if expected == 0 {
        return StatOutcome::Refused;
    }
    match pinned.probe_confined_regular_file(rel) {
        platform::ConfinedProbeOutcome::RegularFile(stat) if stat.len == expected => {
            StatOutcome::Verified
        }
        platform::ConfinedProbeOutcome::RegularFile(_) => StatOutcome::Refused,
        platform::ConfinedProbeOutcome::NotFound => StatOutcome::NotFound,
        platform::ConfinedProbeOutcome::Refused => StatOutcome::Refused,
    }
}

pub(crate) fn parse_hex_32(hex: &str) -> Option<[u8; 32]> {
    let hex = hex.trim();
    if hex.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    for (i, chunk) in hex.as_bytes().as_chunks::<2>().0.iter().enumerate() {
        let hi = (chunk[0] as char).to_digit(16)?;
        let lo = (chunk[1] as char).to_digit(16)?;
        out[i] = ((hi << 4) | lo) as u8;
    }
    Some(out)
}

fn parse_hash(hex: &str) -> Option<[u8; 32]> {
    parse_hex_32(hex)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn asset(src_device: Vec<u8>) -> storage::Asset {
        storage::Asset {
            hash: vec![0x11; 32],
            rel_path: "originals/test.jpg".into(),
            media_type: "image/jpeg".into(),
            bytes: 42,
            taken_at: Some(1_690_000_000_000),
            width: Some(4032),
            height: Some(3024),
            src_device,
            added_at: 1_690_000_000_000,
            thumb_state: 1,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        }
    }

    #[test]
    fn asset_meta_exposes_full_source_node_id_and_hides_empty_source() {
        assert_eq!(
            asset_meta(&asset(vec![0xab; 32])).src_device,
            Some("ab".repeat(32))
        );
        assert_eq!(asset_meta(&asset(vec![])).src_device, None);
    }

    #[tokio::test]
    async fn timeline_and_asset_meta_hydrate_motion_clip_and_fold_companion_mov() {
        let root = tempfile::tempdir().unwrap();
        let db = Db::open_in_memory().await.unwrap();
        let live_primary = vec![0xA1u8; 32];
        let live_companion = vec![0xA2u8; 32];
        let android_motion = vec![0xB1u8; 32];
        let fake_live_still = vec![0xC1u8; 32];

        for (hash, rel, media_type, bytes, taken_at) in [
            (
                &live_primary,
                "originals/IMG_LIVE.HEIC",
                "image/heic",
                400_000i64,
                1_700_000_400_000i64,
            ),
            (
                &live_companion,
                "originals/IMG_LIVE.MOV",
                "video/quicktime",
                1_800_000i64,
                1_700_000_400_000i64,
            ),
            (
                &android_motion,
                "originals/PXL_MOTION.jpg",
                "image/jpeg",
                684_382i64,
                1_700_000_300_000i64,
            ),
            (
                &fake_live_still,
                "originals/PXL_FAKE_TRUNCATED.jpg",
                "image/jpeg",
                12_634i64,
                1_700_000_200_000i64,
            ),
        ] {
            db.insert_asset(&storage::Asset {
                hash: hash.clone(),
                rel_path: rel.into(),
                media_type: media_type.into(),
                bytes,
                taken_at: Some(taken_at),
                width: Some(1280),
                height: Some(960),
                src_device: vec![0x09; 32],
                added_at: taken_at,
                thumb_state: 0,
                duration_ms: None,
                thumbhash: None,
                meta_state: 0,
            })
            .await
            .unwrap();
        }
        db.upsert_asset_pair(&storage::AssetPair {
            pair_id: "live-pair-query".into(),
            pair_kind: storage::PairKind::LivePhoto,
            primary_hash: live_primary.clone(),
            companion_hash: live_companion.clone(),
            src_device: vec![0x09; 32],
            created_at: 1_700_000_400_000,
        })
        .await
        .unwrap();
        db.set_asset_motion(
            &android_motion,
            Some(&storage::AssetMotion {
                offset: 8_524,
                bytes: 675_858,
                kind: storage::PairKind::MotionPhoto,
            }),
        )
        .await
        .unwrap();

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
        let engine = QueryEngine::new(db, blobs, root.path());

        let expected_live = MotionClip {
            blob_hash: "a2".repeat(32),
            offset: 0,
            length: 1_800_000,
            kind: "live_photo".into(),
        };
        let expected_android = MotionClip {
            blob_hash: "b1".repeat(32),
            offset: 8_524,
            length: 675_858,
            kind: "motion_photo".into(),
        };

        let page = engine
            .timeline(&TimelineQuery {
                cursor: None,
                limit: 20,
                device_id: None,
                album_id: None,
                media_kind: None,
            })
            .await
            .unwrap();
        assert_eq!(page.items.len(), 3, "companion MOV must be folded out");
        assert!(page.items.iter().all(|it| it.hash != "a2".repeat(32)));
        assert_eq!(
            page.items
                .iter()
                .find(|it| it.hash == "a1".repeat(32))
                .unwrap()
                .motion_clip
                .as_ref(),
            Some(&expected_live)
        );
        assert_eq!(
            page.items
                .iter()
                .find(|it| it.hash == "b1".repeat(32))
                .unwrap()
                .motion_clip
                .as_ref(),
            Some(&expected_android)
        );
        assert_eq!(
            page.items
                .iter()
                .find(|it| it.hash == "c1".repeat(32))
                .unwrap()
                .motion_clip,
            None
        );

        assert_eq!(
            engine
                .asset_meta(&"a1".repeat(32))
                .await
                .unwrap()
                .motion_clip,
            Some(expected_live)
        );
        assert_eq!(
            engine
                .asset_meta(&"b1".repeat(32))
                .await
                .unwrap()
                .motion_clip,
            Some(expected_android)
        );
        assert_eq!(
            engine
                .asset_meta(&"c1".repeat(32))
                .await
                .unwrap()
                .motion_clip,
            None
        );
    }

    // ── DESK-34 (#428): thumb.get gate contract ───────────────────────────
    //
    // The injected generators below write NOTHING to disk on failure —
    // which, since DESK-35 (#441), is also what the real `make_thumbs` does.
    // (Before it, the real codec wrote placeholder JPEGs at the final paths;
    // `a_failed_real_generation_is_retried_after_the_window` pins that down.)

    use std::sync::atomic::{AtomicUsize, Ordering};

    const VIDEO_A: [u8; 32] = [0x5a; 32];
    const VIDEO_B: [u8; 32] = [0xb7; 32];

    struct Fixture {
        engine: QueryEngine,
        _root: tempfile::TempDir,
    }

    async fn fixture(
        generator: ThumbGen,
        budget: Duration,
        retry_after: Duration,
        hashes: &[[u8; 32]],
    ) -> Fixture {
        let root = tempfile::tempdir().unwrap();
        let db = Db::open_in_memory().await.unwrap();
        for (i, h) in hashes.iter().enumerate() {
            db.insert_asset(&storage::Asset {
                hash: h.to_vec(),
                rel_path: format!("originals/clip{i}.mp4"),
                media_type: "video/mp4".into(),
                bytes: 42,
                taken_at: Some(1_690_000_000_000),
                width: None,
                height: None,
                src_device: vec![9u8; 32],
                added_at: 1_690_000_000_000,
                thumb_state: 0,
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
        engine.generator = generator;
        engine.budget = budget;
        engine.retry_after = retry_after;
        Fixture {
            engine,
            _root: root,
        }
    }

    fn get(hash: &[u8; 32]) -> ThumbGet {
        ThumbGet {
            hash: hex::encode(hash),
            size: ThumbSize::S256,
        }
    }

    /// Fails like a qlmanage non-zero exit, counts calls, writes nothing.
    fn failing_gen(calls: Arc<AtomicUsize>, delay: Duration) -> ThumbGen {
        Arc::new(move |hash: &[u8; 32], _src: &Path, root: &Path| {
            calls.fetch_add(1, Ordering::SeqCst);
            std::thread::sleep(delay);
            media_codec::ThumbResult {
                paths: media_codec::thumb_paths(root, hash),
                outcome: media_codec::ThumbOutcome::Placeholder {
                    reason: "quicklook on clip.mp4: qlmanage exited with exit status: 1".into(),
                },
                thumbhash: None,
            }
        })
    }

    /// #1221: fails like `failing_gen`, but every call past the first
    /// `free` ones blocks on `release` first. A held generation is over
    /// budget for exactly as long as the test says, so "does not wait on
    /// the generation" is checked against an event instead of a wall-clock
    /// millisecond threshold that a loaded machine blows. Dropping the
    /// sender (also on panic) lets a held call proceed, so a red run can
    /// never hang runtime shutdown on the blocking pool.
    fn held_failing_gen(
        calls: Arc<AtomicUsize>,
        release: std::sync::mpsc::Receiver<()>,
        free: usize,
    ) -> ThumbGen {
        let release = std::sync::Mutex::new(release);
        Arc::new(move |hash: &[u8; 32], _src: &Path, root: &Path| {
            if calls.fetch_add(1, Ordering::SeqCst) >= free {
                let _ = release.lock().unwrap().recv();
            }
            media_codec::ThumbResult {
                paths: media_codec::thumb_paths(root, hash),
                outcome: media_codec::ThumbOutcome::Placeholder {
                    reason: "quicklook on clip.mp4: qlmanage exited with exit status: 1".into(),
                },
                thumbhash: None,
            }
        })
    }

    async fn thumb_state(f: &Fixture, hash: &[u8; 32]) -> i64 {
        f.engine
            .db
            .get_asset(hash)
            .await
            .unwrap()
            .unwrap()
            .thumb_state
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn failed_generation_is_negative_cached_and_not_respawned() {
        // #1221: only the first generation fails at once; any later one is
        // held, and the budget is an hour. A negative-cache miss would
        // either respawn (held → waits out the budget) or wait on its own,
        // so "answers at once" is a 10 s smoke bound against a 1 h stall.
        let calls = Arc::new(AtomicUsize::new(0));
        let (_release, release_rx) = std::sync::mpsc::channel::<()>();
        let f = fixture(
            held_failing_gen(Arc::clone(&calls), release_rx, 1),
            Duration::from_secs(3600),
            Duration::from_secs(3600),
            &[VIDEO_A],
        )
        .await;
        let placeholder = media_codec::placeholder_jpeg(256);

        assert_eq!(f.engine.thumb(&get(&VIDEO_A)).await.unwrap(), placeholder);
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        assert_eq!(
            thumb_state(&f, &VIDEO_A).await,
            2,
            "failure must be recorded"
        );

        for _ in 0..5 {
            let answer =
                tokio::time::timeout(Duration::from_secs(10), f.engine.thumb(&get(&VIDEO_A)))
                    .await
                    .expect("must answer at once, not wait on a generation");
            assert_eq!(answer.unwrap(), placeholder);
        }
        assert_eq!(
            calls.load(Ordering::SeqCst),
            1,
            "a negative-cached hash must never spawn another generation"
        );
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn over_budget_generation_short_circuits_followers_and_still_records_state() {
        // qlmanage stuck on a permission prompt: the generation outlives
        // the budget. Followers must not pay the budget again, must not
        // start a second generation, and the state must land when it ends.
        //
        // #1221: the generation is held until released, so it is over
        // budget by construction rather than by an 800 ms sleep racing the
        // scheduler. Only lower bounds and "< one budget" remain: a timer
        // never fires early, and a follower that paid the budget again
        // would take at least one budget however idle the machine is.
        let calls = Arc::new(AtomicUsize::new(0));
        let (release, release_rx) = std::sync::mpsc::channel::<()>();
        let budget = Duration::from_secs(2);
        let f = fixture(
            held_failing_gen(Arc::clone(&calls), release_rx, 0),
            budget,
            Duration::from_secs(3600),
            &[VIDEO_A],
        )
        .await;

        let t = Instant::now();
        let first = tokio::time::timeout(
            Duration::from_secs(30),
            f.engine.thumb_reply(&get(&VIDEO_A)),
        )
        .await
        .expect("first request is bounded by the budget, not by the generation")
        .unwrap();
        let took = t.elapsed();
        assert!(
            took >= budget,
            "answered before the budget ran out: {took:?}"
        );
        assert!(first.placeholder);
        assert_eq!(first.retry_after, budget, "the budget-timeout reply");

        let t = Instant::now();
        f.engine.thumb(&get(&VIDEO_A)).await.unwrap();
        let took = t.elapsed();
        assert!(
            took < budget,
            "follower must not wait out a blown budget again, took {took:?}"
        );
        assert_eq!(calls.load(Ordering::SeqCst), 1, "no second generation");

        // The detached owner task records thumb_state once it finishes —
        // the old timeout branch never wrote any state.
        release.send(()).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while thumb_state(&f, &VIDEO_A).await != 2 {
            assert!(Instant::now() < deadline, "thumb_state never recorded");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        // …and after it finished, the failure stays negative-cached.
        f.engine.thumb(&get(&VIDEO_A)).await.unwrap();
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn negative_entry_expires_and_the_hash_is_retried() {
        let calls = Arc::new(AtomicUsize::new(0));
        let f = fixture(
            failing_gen(Arc::clone(&calls), Duration::ZERO),
            Duration::from_secs(2),
            // #1221: wide enough that the back-to-back second request lands
            // inside it on a loaded machine; 150 ms did not always.
            Duration::from_secs(1),
            &[VIDEO_A],
        )
        .await;
        f.engine.thumb(&get(&VIDEO_A)).await.unwrap();
        f.engine.thumb(&get(&VIDEO_A)).await.unwrap();
        assert_eq!(calls.load(Ordering::SeqCst), 1, "inside the window: cached");
        tokio::time::sleep(Duration::from_millis(1200)).await;
        f.engine.thumb(&get(&VIDEO_A)).await.unwrap();
        assert_eq!(calls.load(Ordering::SeqCst), 2, "after the window: retried");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn concurrent_misses_on_one_hash_share_a_single_generation() {
        const N: usize = 20;
        let calls = Arc::new(AtomicUsize::new(0));
        let c = Arc::clone(&calls);
        let generator: ThumbGen = Arc::new(move |hash: &[u8; 32], _src: &Path, root: &Path| {
            c.fetch_add(1, Ordering::SeqCst);
            std::thread::sleep(Duration::from_millis(300));
            let paths = media_codec::thumb_paths(root, hash);
            std::fs::create_dir_all(paths.t256.parent().unwrap()).unwrap();
            std::fs::write(&paths.t256, b"REAL-256").unwrap();
            std::fs::write(&paths.t1440, b"REAL-1440").unwrap();
            media_codec::ThumbResult {
                paths,
                outcome: media_codec::ThumbOutcome::Generated,
                thumbhash: None,
            }
        });
        let f = fixture(
            generator,
            Duration::from_secs(3),
            Duration::from_secs(3600),
            &[VIDEO_A],
        )
        .await;

        let tasks: Vec<_> = (0..N)
            .map(|_| {
                let engine = f.engine.clone(); // clones must share the gate
                tokio::spawn(async move { engine.thumb(&get(&VIDEO_A)).await.unwrap() })
            })
            .collect();
        for t in tasks {
            assert_eq!(
                t.await.unwrap(),
                b"REAL-256",
                "every waiter gets the real thumb"
            );
        }
        assert_eq!(
            calls.load(Ordering::SeqCst),
            1,
            "{N} concurrent thumb.get for one hash must run the generator once"
        );
        assert_eq!(thumb_state(&f, &VIDEO_A).await, 1);
    }

    /// Blocks every call on `release` and records the peak number of calls
    /// in flight at once. Succeeds (writes real thumbs) once released.
    fn held_counting_gen(
        calls: Arc<AtomicUsize>,
        peak: Arc<AtomicUsize>,
        release: std::sync::mpsc::Receiver<()>,
    ) -> ThumbGen {
        let running = Arc::new(AtomicUsize::new(0));
        let release = std::sync::Mutex::new(release);
        Arc::new(move |hash: &[u8; 32], _src: &Path, root: &Path| {
            calls.fetch_add(1, Ordering::SeqCst);
            let now = running.fetch_add(1, Ordering::SeqCst) + 1;
            peak.fetch_max(now, Ordering::SeqCst);
            let _ = release.lock().unwrap().recv();
            running.fetch_sub(1, Ordering::SeqCst);
            let paths = media_codec::thumb_paths(root, hash);
            std::fs::create_dir_all(paths.t256.parent().unwrap()).unwrap();
            std::fs::write(&paths.t256, b"REAL-256").unwrap();
            std::fs::write(&paths.t1440, b"REAL-1440").unwrap();
            media_codec::ThumbResult {
                paths,
                outcome: media_codec::ThumbOutcome::Generated,
                thumbhash: None,
            }
        })
    }

    async fn wait_calls(calls: &AtomicUsize, n: usize) {
        let deadline = Instant::now() + Duration::from_secs(10);
        while calls.load(Ordering::SeqCst) < n {
            assert!(Instant::now() < deadline, "generation {n} never started");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn thumb_get_generations_never_exceed_the_concurrency_cap() {
        // CAP generations are held past the budget (a decode that does not
        // return). Further misses on other hashes must not start more: they
        // answer the placeholder at once, reserve nothing, and generate
        // normally once a slot frees up.
        const CAP: usize = 2;
        const HASHES: [[u8; 32]; 5] = [[0x11; 32], [0x22; 32], [0x33; 32], [0x44; 32], [0x55; 32]];
        let calls = Arc::new(AtomicUsize::new(0));
        let peak = Arc::new(AtomicUsize::new(0));
        let (release, release_rx) = std::sync::mpsc::channel::<()>();
        let budget = Duration::from_secs(1);
        let mut f = fixture(
            held_counting_gen(Arc::clone(&calls), Arc::clone(&peak), release_rx),
            budget,
            Duration::from_secs(3600),
            &HASHES,
        )
        .await;
        f.engine.gate = Arc::new(ThumbGate::with_generation_cap(CAP));

        for (i, h) in HASHES[..CAP].iter().enumerate() {
            let reply = f.engine.thumb_reply(&get(h)).await.unwrap();
            assert!(reply.placeholder, "held generation answers by the budget");
            wait_calls(&calls, i + 1).await;
        }
        for h in &HASHES[CAP..] {
            let reply =
                tokio::time::timeout(Duration::from_secs(10), f.engine.thumb_reply(&get(h)))
                    .await
                    .expect("a full cap answers at once")
                    .unwrap();
            assert!(reply.placeholder);
            assert_eq!(
                reply.retry_after, budget,
                "busy: ask again after one budget"
            );
        }
        assert_eq!(
            calls.load(Ordering::SeqCst),
            CAP,
            "no generation may start while {CAP} are still running"
        );
        assert_eq!(peak.load(Ordering::SeqCst), CAP);

        // Free the held ones; the rejected hashes were not negative-cached.
        for _ in 0..CAP {
            release.send(()).unwrap();
        }
        let deadline = Instant::now() + Duration::from_secs(10);
        while f.engine.gate.generations.available_permits() < CAP {
            assert!(Instant::now() < deadline, "permits never came back");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        drop(release); // later generations run straight through
        let reply = f.engine.thumb_reply(&get(&HASHES[CAP])).await.unwrap();
        assert_eq!(reply.bytes, b"REAL-256", "a rejected hash generates later");
        assert_eq!(calls.load(Ordering::SeqCst), CAP + 1);
        assert!(peak.load(Ordering::SeqCst) <= CAP);
    }

    /// #613: a generator that cannot finish until the test says so — the
    /// test's own sync point. Without it the poll loop below raced the
    /// request: on a loaded machine the whole generation could run inside
    /// the very poll that reserved the gate slot (`watch` `wait_for`
    /// resolves inline once the value is `true`), so the future came back
    /// `Ready` before the loop ever looked at `slots` — and the case judged
    /// itself "inconclusive" instead of testing anything.
    fn gated_gen(calls: Arc<AtomicUsize>, release: std::sync::mpsc::Receiver<()>) -> ThumbGen {
        let release = std::sync::Mutex::new(release);
        Arc::new(move |hash: &[u8; 32], _src: &Path, root: &Path| {
            calls.fetch_add(1, Ordering::SeqCst);
            // Runs on a blocking-pool thread (`spawn_blocking`), so blocking
            // here is fine. `Err` = already released: a second call must not
            // hang the suite, it just proceeds.
            let _ = release.lock().unwrap().recv();
            let paths = media_codec::thumb_paths(root, hash);
            std::fs::create_dir_all(paths.t256.parent().unwrap()).unwrap();
            std::fs::write(&paths.t256, b"REAL-256").unwrap();
            std::fs::write(&paths.t1440, b"REAL-1440").unwrap();
            media_codec::ThumbResult {
                paths,
                outcome: media_codec::ThumbOutcome::Generated,
                thumbhash: None,
            }
        })
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_request_dropped_mid_flight_never_wedges_the_hash() {
        // A connection closing mid-request drops the `thumb()` future at
        // whatever `.await` it sits on. If that happened after the gate
        // slot was reserved but before the owner task existed, the slot
        // would stay InFlight forever and the hash would answer the
        // placeholder until restart, with no generation ever run.
        let calls = Arc::new(AtomicUsize::new(0));
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let f = fixture(
            gated_gen(Arc::clone(&calls), release_rx),
            Duration::from_millis(200),
            Duration::from_secs(3600),
            &[VIDEO_A],
        )
        .await;
        // Poll by hand and drop the future the moment the gate holds a slot
        // for the hash — the narrowest point a real disconnect could hit.
        // #613: with the generation held by `release_rx`, "finished" can no
        // longer race this observation. A future that answers before the
        // slot was seen now means the gate stopped keeping in-flight
        // requests — a real regression, never an inconclusive run.
        {
            let req = get(&VIDEO_A);
            let mut fut = std::pin::pin!(f.engine.thumb(&req));
            let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
            let deadline = Instant::now() + Duration::from_secs(5);
            loop {
                assert!(
                    std::future::Future::poll(fut.as_mut(), &mut cx).is_pending(),
                    "request completed before the gate slot was observed — \
                     the gate must hold in-flight requests"
                );
                if f.engine.gate.slots.lock().unwrap().contains_key(&VIDEO_A) {
                    break; // drop `fut` here
                }
                assert!(Instant::now() < deadline, "gate slot never appeared");
                tokio::task::yield_now().await;
            }
        }
        // The dropped request must not take the generation with it: release
        // it, let the detached owner settle, then a later request must get
        // the real thumbnail. A slot left InFlight answers the placeholder
        // here — that is the wedge this case exists to catch.
        release_tx.send(()).unwrap();
        f.engine.gate.foreground_idle().await;
        tokio::time::sleep(Duration::from_millis(300)).await; // past the budget
        let bytes = f.engine.thumb(&get(&VIDEO_A)).await.unwrap();
        assert!(
            bytes == b"REAL-256",
            "the hash must still get its real thumbnail after a dropped request \
             (got {} bytes, generator calls = {})",
            bytes.len(),
            calls.load(Ordering::SeqCst)
        );
    }

    /// E2 DESK-35 (#441), with the REAL codec: a generation that fails
    /// (corrupt original) is negative-cached for the window — no re-pay, the
    /// #428 guard — and once the window passes, the same hash is generated
    /// again and serves the real thumbnail. Before the fix `make_thumbs`
    /// wrote the placeholder at the final path and the disk hit served it
    /// forever.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_failed_real_generation_is_retried_after_the_window() {
        use crate::thumb_pregen::tests::{fixture, write_jpeg};
        let calls = Arc::new(AtomicUsize::new(0));
        let c = Arc::clone(&calls);
        // Every generation's outcome, so a red run says why (#1294).
        let outcomes = Arc::new(std::sync::Mutex::new(Vec::new()));
        let o = Arc::clone(&outcomes);
        let generator: ThumbGen = Arc::new(move |hash: &[u8; 32], src: &Path, root: &Path| {
            c.fetch_add(1, Ordering::SeqCst);
            let r = media_codec::make_thumbs(hash, src, root);
            o.lock().unwrap().push(r.outcome.clone());
            r
        });
        let a = [0x41; 32];
        let mut f = fixture(
            Some(generator),
            Duration::from_millis(1500),
            &[(a, "originals/p.jpg".into(), 0)],
        )
        .await;
        // The first request must wait for the first generation to END: the
        // window counts from its end, and the file is rewritten right after.
        // With the fixture's 3 s budget a slow decode (busy machine: the
        // sandboxed worker's start-up alone can take seconds) returned the
        // placeholder early, the generation then failed late, and the third
        // request still fell inside the window (#1294). Budget overruns have
        // their own tests; this one is about the window.
        f.engine.budget = Duration::from_secs(60);
        let src = f.library().join("originals/p.jpg");
        std::fs::create_dir_all(src.parent().unwrap()).unwrap();
        std::fs::write(&src, b"not a jpeg (yet)").unwrap();
        let placeholder = media_codec::placeholder_jpeg(256);

        assert_eq!(f.engine.thumb(&get(&a)).await.unwrap(), placeholder);
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        let paths = media_codec::thumb_paths(&f.engine.thumbs_root, &a);
        assert!(
            !paths.t256.exists() && !paths.t1024.exists() && !paths.t1440.exists(),
            "a failure must not land at the final thumb paths"
        );

        // The cause goes away (the user answered the permission prompt).
        write_jpeg(&src);
        assert_eq!(f.engine.thumb(&get(&a)).await.unwrap(), placeholder);
        assert_eq!(
            calls.load(Ordering::SeqCst),
            1,
            "inside the window: negative-cached, no second generation"
        );

        tokio::time::sleep(Duration::from_millis(1700)).await;
        let bytes = f.engine.thumb(&get(&a)).await.unwrap();
        assert_ne!(
            bytes,
            placeholder,
            "after the window the hash is retried and serves the real thumbnail; \
             generations so far: {:?}",
            outcomes.lock().unwrap()
        );
        image::load_from_memory(&bytes).expect("real JPEG");
        assert_eq!(calls.load(Ordering::SeqCst), 2);
        assert_eq!(
            f.engine
                .db
                .get_asset(&a)
                .await
                .unwrap()
                .unwrap()
                .thumb_state,
            1
        );
    }

    /// `tracing` sink for the log contract.
    #[derive(Clone, Default)]
    struct LogBuf(Arc<Mutex<Vec<u8>>>);
    impl std::io::Write for LogBuf {
        fn write(&mut self, b: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(b);
            Ok(b.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    // current_thread on purpose: the owner task runs on this thread, so the
    // thread-local subscriber below sees its events.
    #[tokio::test]
    async fn generation_failures_and_overruns_log_warn_with_hash_prefix_and_reason() {
        let buf = LogBuf::default();
        let sink = buf.clone();
        let subscriber = tracing_subscriber::fmt()
            .with_ansi(false)
            .with_max_level(tracing::Level::WARN)
            .with_writer(move || sink.clone())
            .finish();
        // A second live dispatcher is load-bearing. With exactly one
        // registered, tracing-core takes its `has_just_one` shortcut and
        // computes a callsite's interest from the *registering thread's*
        // default: a parallel test (no subscriber) hitting the shared WARN
        // callsite first caches `Interest::never`, and this test's events
        // vanish (tracing-core 0.1.36 callsite.rs `register_dispatch`).
        // With two, interest is the union over every registered dispatcher.
        let _second = tracing::Dispatch::new(tracing_subscriber::registry());
        let _guard = tracing::subscriber::set_default(subscriber);

        let generator: ThumbGen = Arc::new(|hash: &[u8; 32], _src: &Path, root: &Path| {
            if *hash == VIDEO_B {
                std::thread::sleep(Duration::from_millis(400)); // over budget
            }
            media_codec::ThumbResult {
                paths: media_codec::thumb_paths(root, hash),
                outcome: media_codec::ThumbOutcome::Placeholder {
                    reason: "quicklook on clip.mp4: qlmanage produced no thumbnail".into(),
                },
                thumbhash: None,
            }
        });
        let f = fixture(
            generator,
            Duration::from_millis(150),
            Duration::from_secs(3600),
            &[VIDEO_A, VIDEO_B],
        )
        .await;
        f.engine.thumb(&get(&VIDEO_A)).await.unwrap();
        f.engine.thumb(&get(&VIDEO_B)).await.unwrap();
        // Let B's owner task finish so its failure line is written too.
        let deadline = Instant::now() + Duration::from_secs(5);
        while thumb_state(&f, &VIDEO_B).await != 2 {
            assert!(Instant::now() < deadline, "B never finished");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }

        let log = String::from_utf8(buf.0.lock().unwrap().clone()).unwrap();
        let lines: Vec<&str> = log.lines().collect();
        let has = |prefix: &str, needle: &str| {
            lines
                .iter()
                .any(|l| l.contains("WARN") && l.contains(prefix) && l.contains(needle))
        };
        assert!(
            has(&hash_prefix(&VIDEO_A), "produced no thumbnail"),
            "failure WARN with prefix + reason missing:\n{log}"
        );
        assert!(
            has(&hash_prefix(&VIDEO_B), "timeout"),
            "budget-overrun WARN with prefix + reason missing:\n{log}"
        );
        assert!(
            !log.contains(&hex::encode(VIDEO_A)),
            "log carries a prefix, not the full hash"
        );
    }

    // ── DESK-34 (#428): the reply says "placeholder" and when to retry ────

    #[tokio::test(flavor = "multi_thread")]
    async fn a_failure_reply_is_marked_placeholder_with_the_remaining_window() {
        let calls = Arc::new(AtomicUsize::new(0));
        let window = Duration::from_secs(600);
        let f = fixture(
            failing_gen(Arc::clone(&calls), Duration::ZERO),
            Duration::from_secs(2),
            window,
            &[VIDEO_A],
        )
        .await;

        // The generating request itself: failed just now -> full window.
        let first = f.engine.thumb_reply(&get(&VIDEO_A)).await.unwrap();
        assert!(first.placeholder);
        assert_eq!(first.bytes, media_codec::placeholder_jpeg(256));
        assert_eq!(first.retry_after, window);

        // A negative-cache hit: the REMAINING window, never more.
        std::thread::sleep(Duration::from_millis(50));
        let hit = f.engine.thumb_reply(&get(&VIDEO_A)).await.unwrap();
        assert!(hit.placeholder);
        assert!(
            hit.retry_after > Duration::ZERO && hit.retry_after < window,
            "remaining window expected, got {:?}",
            hit.retry_after
        );

        let wire = serde_json::to_value(hit.into_wire()).unwrap();
        assert_eq!(wire["placeholder"], true);
        assert!(wire["retry_after_ms"].as_u64().unwrap() <= 600_000);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn an_over_budget_reply_asks_to_retry_after_one_budget() {
        // #1221: held, not slept — the short-circuit check needs the
        // generation still in flight, which an 800 ms sleep only promised
        // on an idle machine.
        let calls = Arc::new(AtomicUsize::new(0));
        let (_release, release_rx) = std::sync::mpsc::channel::<()>();
        let budget = Duration::from_millis(200);
        let f = fixture(
            held_failing_gen(Arc::clone(&calls), release_rx, 0),
            budget,
            Duration::from_secs(3600),
            &[VIDEO_A],
        )
        .await;
        let timed_out = f.engine.thumb_reply(&get(&VIDEO_A)).await.unwrap();
        assert!(timed_out.placeholder);
        assert_eq!(timed_out.retry_after, budget);
        let short_circuited = f.engine.thumb_reply(&get(&VIDEO_A)).await.unwrap();
        assert!(short_circuited.placeholder);
        assert_eq!(short_circuited.retry_after, budget);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_real_thumb_reply_is_unmarked_and_serializes_as_before() {
        let generator: ThumbGen = Arc::new(|hash: &[u8; 32], _src: &Path, root: &Path| {
            let paths = media_codec::thumb_paths(root, hash);
            std::fs::create_dir_all(paths.t256.parent().unwrap()).unwrap();
            std::fs::write(&paths.t256, b"REAL-256").unwrap();
            std::fs::write(&paths.t1440, b"REAL-1440").unwrap();
            media_codec::ThumbResult {
                paths,
                outcome: media_codec::ThumbOutcome::Generated,
                thumbhash: None,
            }
        });
        let f = fixture(
            generator,
            Duration::from_secs(3),
            Duration::from_secs(3600),
            &[VIDEO_A],
        )
        .await;
        for _ in 0..2 {
            // generated now, then a disk hit
            let r = f.engine.thumb_reply(&get(&VIDEO_A)).await.unwrap();
            assert_eq!(r.bytes, b"REAL-256");
            assert!(!r.placeholder);
            assert_eq!(r.retry_after, Duration::ZERO);
            let wire = serde_json::to_value(r.into_wire()).unwrap();
            let keys: Vec<_> = wire.as_object().unwrap().keys().cloned().collect();
            assert_eq!(
                keys,
                vec!["jpeg_base64".to_string()],
                "real-thumb frame unchanged"
            );
        }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn an_unknown_asset_placeholder_says_retrying_is_pointless() {
        let calls = Arc::new(AtomicUsize::new(0));
        let f = fixture(
            failing_gen(Arc::clone(&calls), Duration::ZERO),
            Duration::from_secs(2),
            Duration::from_secs(3600),
            &[],
        )
        .await;
        let r = f.engine.thumb_reply(&get(&VIDEO_B)).await.unwrap();
        assert!(r.placeholder);
        assert_eq!(r.retry_after, Duration::ZERO);
        assert_eq!(calls.load(Ordering::SeqCst), 0);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn legacy_1024_hits_disk_upgrades_to_1440_on_demand_and_cleans_stale_1024() {
        use crate::thumb_pregen::tests::fixture as pregen_fixture;
        let calls = Arc::new(AtomicUsize::new(0));
        let c = Arc::clone(&calls);
        let generator: ThumbGen = Arc::new(move |hash: &[u8; 32], src: &Path, root: &Path| {
            c.fetch_add(1, Ordering::SeqCst);
            media_codec::make_thumbs(hash, src, root)
        });
        let a = [0x61; 32];
        let mut f = pregen_fixture(
            Some(generator),
            Duration::from_secs(600),
            &[(a, "originals/legacy.jpg".into(), 1)],
        )
        .await;
        f.engine.budget = Duration::from_secs(60);

        let src = f.library().join("originals/legacy.jpg");
        std::fs::create_dir_all(src.parent().unwrap()).unwrap();
        image::RgbImage::from_fn(1600, 800, |x, y| {
            image::Rgb([(x % 256) as u8, (y % 256) as u8, 120])
        })
        .save_with_format(&src, image::ImageFormat::Jpeg)
        .unwrap();

        let paths = media_codec::thumb_paths(&f.engine.thumbs_root, &a);
        std::fs::create_dir_all(paths.t256.parent().unwrap()).unwrap();
        std::fs::write(&paths.t256, b"LEGACY-256").unwrap();
        std::fs::write(&paths.t1024, b"LEGACY-1024").unwrap();

        // 1. 存量 `.1024.jpg` 存在时，`S1024` 直接命中老文件，不触发任何重编。
        let r1024 = f
            .engine
            .thumb_reply(&ThumbGet {
                hash: hex::encode(a),
                size: ThumbSize::S1024,
            })
            .await
            .unwrap();
        assert!(!r1024.placeholder);
        assert_eq!(r1024.bytes, b"LEGACY-1024");
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        assert!(!paths.t1440.exists());

        // 2. 首次请求 `S1440` 按需生成 `.1440.jpg` 并在落盘后清理 `.1024.jpg`，顺带补齐元数据。
        let r1440 = f
            .engine
            .thumb_reply(&ThumbGet {
                hash: hex::encode(a),
                size: ThumbSize::S1440,
            })
            .await
            .unwrap();
        assert!(!r1440.placeholder);
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        let decoded = image::load_from_memory(&r1440.bytes).expect("real 1440 jpeg");
        assert_eq!((decoded.width(), decoded.height()), (1440, 720));
        assert!(paths.t1440.is_file());
        assert!(
            !paths.t1024.exists(),
            "stale .1024.jpg must be removed once .1440.jpg lands"
        );

        let updated = f.engine.db.get_asset(&a).await.unwrap().unwrap();
        assert_eq!(updated.thumb_state, 1);
        assert_eq!((updated.width, updated.height), (Some(1600), Some(800)));
        assert!(updated.thumbhash.is_some());
        assert_eq!(updated.meta_state, 1);

        // 3. 只剩缓存时，旧客户端仍能拿到不超过 1024 的预览。
        std::fs::remove_file(&src).unwrap();
        let r1024_after = f
            .engine
            .thumb_reply(&ThumbGet {
                hash: hex::encode(a),
                size: ThumbSize::S1024,
            })
            .await
            .unwrap();
        assert!(!r1024_after.placeholder);
        let compat =
            image::load_from_memory_with_format(&r1024_after.bytes, image::ImageFormat::Jpeg)
                .expect("legacy client receives a JPEG");
        assert_eq!((compat.width(), compat.height()), (1024, 512));
        assert!(
            !paths.t1024.exists(),
            "compatibility must not add a disk tier"
        );
        assert_eq!(std::fs::read(&paths.t1440).unwrap(), r1440.bytes);
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn legacy_1440_upgrade_failure_preserves_existing_256_and_1024_thumbs() {
        use crate::thumb_pregen::tests::fixture as pregen_fixture;
        let calls = Arc::new(AtomicUsize::new(0));
        let a = [0x62; 32];
        let mut f = pregen_fixture(
            Some(failing_gen(Arc::clone(&calls), Duration::ZERO)),
            Duration::from_secs(600),
            &[(a, "originals/legacy-missing.jpg".into(), 1)],
        )
        .await;
        f.engine.budget = Duration::from_secs(10);

        let paths = media_codec::thumb_paths(&f.engine.thumbs_root, &a);
        std::fs::create_dir_all(paths.t256.parent().unwrap()).unwrap();
        std::fs::write(&paths.t256, b"LEGACY-256").unwrap();
        std::fs::write(&paths.t1024, b"LEGACY-1024").unwrap();

        let r1440 = f
            .engine
            .thumb_reply(&ThumbGet {
                hash: hex::encode(a),
                size: ThumbSize::S1440,
            })
            .await
            .unwrap();
        assert!(r1440.placeholder);
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        // 存量保护：既有 `.256.jpg` / `.1024.jpg` 不删，`thumb_state` 不降级为 2。
        assert_eq!(
            f.engine
                .db
                .get_asset(&a)
                .await
                .unwrap()
                .unwrap()
                .thumb_state,
            1
        );
        assert_eq!(std::fs::read(&paths.t256).unwrap(), b"LEGACY-256");
        assert_eq!(std::fs::read(&paths.t1024).unwrap(), b"LEGACY-1024");

        let r256 = f
            .engine
            .thumb(&ThumbGet {
                hash: hex::encode(a),
                size: ThumbSize::S256,
            })
            .await
            .unwrap();
        let r1024 = f
            .engine
            .thumb(&ThumbGet {
                hash: hex::encode(a),
                size: ThumbSize::S1024,
            })
            .await
            .unwrap();
        assert_eq!(r256, b"LEGACY-256");
        assert_eq!(r1024, b"LEGACY-1024");
    }

    #[tokio::test]
    async fn asset_source_devices_returns_deduped_32_byte_ids_in_order() {
        let hash = [0x42u8; 32];
        let dev_a = vec![0xaa; 32];
        let dev_b = vec![0xbb; 32];
        let f = fixture(
            failing_gen(Arc::new(AtomicUsize::new(0)), Duration::ZERO),
            Duration::from_secs(1),
            Duration::from_secs(1),
            &[],
        )
        .await;
        f.engine
            .db
            .insert_asset(&storage::Asset {
                hash: hash.to_vec(),
                rel_path: "originals/multi.jpg".into(),
                media_type: "image/jpeg".into(),
                bytes: 123,
                taken_at: Some(1_700_000_000_000),
                width: Some(100),
                height: Some(100),
                src_device: dev_a.clone(),
                added_at: 1_700_000_000_000,
                thumb_state: 1,
                duration_ms: None,
                thumbhash: None,
                meta_state: 1,
            })
            .await
            .unwrap();
        f.engine
            .db
            .upsert_asset_source(&storage::AssetSource {
                hash: hash.to_vec(),
                rel_path: "originals/multi.jpg".into(),
                src_device: dev_a.clone(),
                file_name: "a.jpg".into(),
                source_kind: "upload".into(),
                source_album: None,
                added_at: 100,
            })
            .await
            .unwrap();
        // 空 src_device（如本地采纳）应被跳过
        f.engine
            .db
            .upsert_asset_source(&storage::AssetSource {
                hash: hash.to_vec(),
                rel_path: "originals/local.jpg".into(),
                src_device: Vec::new(),
                file_name: "local.jpg".into(),
                source_kind: "adopt".into(),
                source_album: None,
                added_at: 150,
            })
            .await
            .unwrap();
        f.engine
            .db
            .upsert_asset_source(&storage::AssetSource {
                hash: hash.to_vec(),
                rel_path: "originals/multi.jpg".into(),
                src_device: dev_b.clone(),
                file_name: "b.jpg".into(),
                source_kind: "upload".into(),
                source_album: None,
                added_at: 200,
            })
            .await
            .unwrap();
        // 同设备重复路径应去重
        f.engine
            .db
            .upsert_asset_source(&storage::AssetSource {
                hash: hash.to_vec(),
                rel_path: "originals/dup.jpg".into(),
                src_device: dev_a.clone(),
                file_name: "a2.jpg".into(),
                source_kind: "upload".into(),
                source_album: None,
                added_at: 300,
            })
            .await
            .unwrap();

        let devices = f
            .engine
            .asset_source_devices(&hex::encode(hash))
            .await
            .unwrap();
        assert_eq!(devices, vec!["aa".repeat(32), "bb".repeat(32)]);
    }
}
