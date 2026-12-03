//! Video range streaming over verified BLAKE3 16 KiB chunk groups (`VideoRangeStream`)
//! plus an iOS-friendly authenticated loopback HTTP byte-range server (`LoopbackRangeServer`).
//!
//! Design invariants (M2.5 / ADR `2026-12-03-m25-video-streaming-and-motion-photos`):
//! - Verified size check on `open()` via `ChunkRanges::last_chunk()` against declared size.
//! - Every network fetch aligns to `GROUP_BYTES` (16 KiB BLAKE3 Bao groups) and clamps forward
//!   lookahead to 256–512 KiB — never buffers or downloads the whole video in the background.
//! - Concurrent seeks immediately trigger the prior seek's `CancellationToken` before waiting
//!   on I/O so AVFoundation/ExoPlayer scrubbing stays responsive without wasting bandwidth.
//! - `LoopbackRangeServer` binds `127.0.0.1:0` with a 128-bit CSPRNG URL path token, allows
//!   `GET`/`HEAD` only, streams bounded 256 KiB chunks, and triggers zero external egress.

use std::collections::HashMap;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;

use futures_core::Stream;
use iroh::endpoint::Connection;
use iroh_blobs::api::proto::{BlobStatus, ExportRangesItem};
use iroh_blobs::api::TempTag;
use iroh_blobs::protocol::{ChunkRanges, ChunkRangesExt, GetRequest};
use iroh_blobs::store::fs::FsStore;
use iroh_blobs::{BlobFormat, Hash, HashAndFormat};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Mutex as AsyncMutex;
use tokio_util::sync::CancellationToken;

use crate::blobs::{drive_with_stall, GROUP_BYTES};
use crate::{Blobs, IrohTransport, PeerAddr, Result, TransportError};

/// Minimum forward lookahead fetched on a cache miss (256 KiB).
pub const MIN_VIDEO_LOOKAHEAD_BYTES: u64 = 256 * 1024;
/// Default forward lookahead fetched on a cache miss (256 KiB).
pub const DEFAULT_VIDEO_LOOKAHEAD_BYTES: u64 = MIN_VIDEO_LOOKAHEAD_BYTES;
/// Maximum forward lookahead fetched on a cache miss (512 KiB).
pub const MAX_VIDEO_LOOKAHEAD_BYTES: u64 = 512 * 1024;

/// Chunk size used by [`LoopbackRangeServer`] when streaming a `200`/`206` body.
const HTTP_STREAM_CHUNK_BYTES: u64 = 256 * 1024;
/// Maximum HTTP request header block accepted by [`LoopbackRangeServer`].
const MAX_HTTP_HEADER_BYTES: usize = 16 * 1024;

struct InFlightSeek {
    generation: u64,
    caller_cancel: CancellationToken,
    op_cancel: CancellationToken,
}

#[cfg(test)]
type FetchPauseHook = Arc<dyn Fn(u64) -> Pin<Box<dyn Future<Output = ()> + Send>> + Send + Sync>;

struct VideoRangeStreamInner {
    transport: IrohTransport,
    provider: PeerAddr,
    hash: [u8; 32],
    total_size: u64,
    byte_stall: Duration,
    lookahead_bytes: u64,
    scratch_dir: PathBuf,
    store: AsyncMutex<Option<FsStore>>,
    _tag: AsyncMutex<Option<TempTag>>,
    conn: AsyncMutex<Option<Connection>>,
    fetch_mutex: AsyncMutex<()>,
    in_flight: StdMutex<Option<InFlightSeek>>,
    next_gen: AtomicU64,
    closed: AtomicBool,
    #[cfg(test)]
    fetch_pause_hook: StdMutex<Option<FetchPauseHook>>,
}

impl Drop for VideoRangeStreamInner {
    fn drop(&mut self) {
        self.closed.store(true, Ordering::Release);
        if let Some(prev) = self.in_flight.lock().expect("video stream lock").take() {
            prev.caller_cancel.cancel();
            prev.op_cancel.cancel();
        }
        let store = self.store.get_mut().take();
        let conn = self.conn.get_mut().take();
        let scratch = self.scratch_dir.clone();
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn(async move {
                if let Some(c) = conn {
                    c.close(0u32.into(), b"video stream dropped");
                }
                if let Some(s) = store {
                    let _ = s.shutdown().await;
                }
                let _ = std::fs::remove_dir_all(&scratch);
            });
        } else {
            if let Some(c) = conn {
                c.close(0u32.into(), b"video stream dropped");
            }
            drop(store);
            let _ = std::fs::remove_dir_all(&scratch);
        }
    }
}

impl VideoRangeStreamInner {
    async fn ensure_connection(&self) -> Result<Connection> {
        let mut slot = self.conn.lock().await;
        if let Some(existing) = slot.as_ref() {
            if existing.close_reason().is_none() {
                return Ok(existing.clone());
            }
        }
        let peer = self.provider.node_id();
        let conn = self
            .transport
            .connect_raw(peer, Some(&self.provider), crate::ALPN_BLOBS)
            .await
            .map_err(|e| TransportError::Io(format!("connect for video range stream: {e}")))?;
        *slot = Some(conn.clone());
        Ok(conn)
    }

    async fn reset_connection_if(&self, conn: &Connection, reason: &[u8]) {
        conn.close(0u32.into(), reason);
        let mut slot = self.conn.lock().await;
        if let Some(existing) = slot.as_ref() {
            if existing.stable_id() == conn.stable_id() {
                *slot = None;
            }
        }
    }

    async fn with_store<F, T>(&self, f: F) -> Result<T>
    where
        F: FnOnce(FsStore) -> Pin<Box<dyn Future<Output = Result<T>> + Send>>,
    {
        let store = {
            let guard = self.store.lock().await;
            guard
                .as_ref()
                .cloned()
                .ok_or_else(|| TransportError::Io("video stream closed".into()))?
        };
        f(store).await
    }
}

/// Range-seeking verified video reader backed by iroh-blobs 16 KiB chunk groups.
#[derive(Clone)]
pub struct VideoRangeStream {
    inner: Arc<VideoRangeStreamInner>,
}

impl VideoRangeStream {
    /// Open a remote video for random-access byte-range reads.
    ///
    /// Immediately fetches `ChunkRanges::last_chunk()` and checks the BLAKE3
    /// Bao-verified total size against `declared_size` (> 0).
    pub async fn open(
        transport: &IrohTransport,
        scratch_dir: &Path,
        ticket: &str,
        declared_size: u64,
        byte_stall: Duration,
    ) -> Result<Self> {
        Self::open_with_lookahead(
            transport,
            scratch_dir,
            ticket,
            declared_size,
            byte_stall,
            DEFAULT_VIDEO_LOOKAHEAD_BYTES,
        )
        .await
    }

    /// [`Self::open`] with an explicit lookahead budget clamped to `[256 KiB, 512 KiB]`.
    pub async fn open_with_lookahead(
        transport: &IrohTransport,
        scratch_dir: &Path,
        ticket: &str,
        declared_size: u64,
        byte_stall: Duration,
        lookahead_bytes: u64,
    ) -> Result<Self> {
        if declared_size == 0 {
            return Err(TransportError::Io(
                "video declared size must be greater than zero".into(),
            ));
        }
        let (provider, hash) = Blobs::parse_blob_ticket(ticket)?;
        let stream_dir = scratch_dir.join(format!("video-stream-{}", random_hex_128()?));
        std::fs::create_dir_all(&stream_dir)
            .map_err(|e| TransportError::Io(format!("create scratch dir {stream_dir:?}: {e}")))?;

        let init = async {
            let store = FsStore::load(&stream_dir)
                .await
                .map_err(|e| TransportError::Io(format!("open video stream store: {e}")))?;
            let h = Hash::from_bytes(hash);
            let tag = store
                .tags()
                .temp_tag(HashAndFormat {
                    hash: h,
                    format: BlobFormat::Raw,
                })
                .await
                .map_err(|e| TransportError::Io(format!("temp tag {h}: {e}")))?;

            let peer = provider.node_id();
            let conn = transport
                .connect_raw(peer, Some(&provider), crate::ALPN_BLOBS)
                .await
                .map_err(|e| TransportError::Io(format!("connect for video header check: {e}")))?;
            let req = GetRequest::builder()
                .root(ChunkRanges::last_chunk())
                .build(h);
            let progress = store.remote().execute_get(conn.clone(), req);
            drive_with_stall(progress, &conn, peer, byte_stall, |_| {}).await?;

            let verified_size = match store
                .blobs()
                .status(h)
                .await
                .map_err(|e| TransportError::Io(format!("status of {h}: {e}")))?
            {
                BlobStatus::Complete { size } | BlobStatus::Partial { size: Some(size) } => size,
                other => {
                    conn.close(0u32.into(), b"size unverified");
                    let _ = store.shutdown().await;
                    return Err(TransportError::Io(format!(
                        "video size not verified from last chunk ({other:?})"
                    )));
                }
            };
            if verified_size != declared_size {
                conn.close(0u32.into(), b"size mismatch");
                let _ = store.shutdown().await;
                return Err(TransportError::Io(format!(
                    "verified video size {verified_size} does not match declared size {declared_size}"
                )));
            }

            Ok(Self {
                inner: Arc::new(VideoRangeStreamInner {
                    transport: transport.clone(),
                    provider,
                    hash,
                    total_size: verified_size,
                    byte_stall,
                    lookahead_bytes: lookahead_bytes
                        .clamp(MIN_VIDEO_LOOKAHEAD_BYTES, MAX_VIDEO_LOOKAHEAD_BYTES),
                    scratch_dir: stream_dir.clone(),
                    store: AsyncMutex::new(Some(store)),
                    _tag: AsyncMutex::new(Some(tag)),
                    conn: AsyncMutex::new(Some(conn)),
                    fetch_mutex: AsyncMutex::new(()),
                    in_flight: StdMutex::new(None),
                    next_gen: AtomicU64::new(0),
                    closed: AtomicBool::new(false),
                    #[cfg(test)]
                    fetch_pause_hook: StdMutex::new(None),
                }),
            })
        }
        .await;

        if init.is_err() {
            let _ = std::fs::remove_dir_all(&stream_dir);
        }
        init
    }

    /// Verified total length of the video in bytes.
    pub fn total_size(&self) -> u64 {
        self.inner.total_size
    }

    /// Verified BLAKE3 hash of the video.
    pub fn content_hash(&self) -> [u8; 32] {
        self.inner.hash
    }

    /// Verified bytes currently cached in the stream's temporary scratch store.
    pub async fn local_bytes(&self) -> Result<u64> {
        let h = Hash::from_bytes(self.inner.hash);
        self.inner
            .with_store(|store| {
                Box::pin(async move {
                    let info = store
                        .remote()
                        .local(h)
                        .await
                        .map_err(|e| TransportError::Io(format!("local bytes of {h}: {e}")))?;
                    Ok(info.local_bytes())
                })
            })
            .await
    }

    /// Read `[offset, offset + len)` (clamped to [`Self::total_size`]), aligned internally to
    /// 16 KiB BLAKE3 chunk groups with a 256–512 KiB forward lookahead on misses.
    ///
    /// Calling `read_range` while a prior seek is still in flight immediately cancels that
    /// older request's `CancellationToken` before waiting to execute the newer seek.
    pub async fn read_range(
        &self,
        offset: u64,
        len: usize,
        cancel: &CancellationToken,
    ) -> Result<Vec<u8>> {
        if self.inner.closed.load(Ordering::Acquire) {
            return Err(TransportError::Io("video stream closed".into()));
        }

        let my_gen = self.inner.next_gen.fetch_add(1, Ordering::Relaxed) + 1;
        let op_cancel = CancellationToken::new();
        {
            let mut slot = self
                .inner
                .in_flight
                .lock()
                .expect("video stream in_flight lock");
            if let Some(prev) = slot.replace(InFlightSeek {
                generation: my_gen,
                caller_cancel: cancel.clone(),
                op_cancel: op_cancel.clone(),
            }) {
                prev.caller_cancel.cancel();
                prev.op_cancel.cancel();
            }
        }
        struct InFlightGuard<'a> {
            inner: &'a VideoRangeStreamInner,
            generation: u64,
        }
        impl Drop for InFlightGuard<'_> {
            fn drop(&mut self) {
                let mut slot = self
                    .inner
                    .in_flight
                    .lock()
                    .expect("video stream in_flight lock");
                if slot
                    .as_ref()
                    .is_some_and(|cur| cur.generation == self.generation)
                {
                    *slot = None;
                }
            }
        }
        let _in_flight_guard = InFlightGuard {
            inner: &self.inner,
            generation: my_gen,
        };

        if is_cancelled(cancel, &op_cancel) {
            return Err(cancelled_error());
        }
        if offset >= self.inner.total_size || len == 0 {
            return Ok(Vec::new());
        }

        let req_end = offset.saturating_add(len as u64).min(self.inner.total_size);
        let req_aligned_start = (offset / GROUP_BYTES) * GROUP_BYTES;
        let req_aligned_end = req_end.div_ceil(GROUP_BYTES) * GROUP_BYTES;

        let _fetch_guard = tokio::select! {
            biased;
            _ = cancel.cancelled() => return Err(cancelled_error()),
            _ = op_cancel.cancelled() => return Err(cancelled_error()),
            guard = self.inner.fetch_mutex.lock() => guard,
        };

        if self.inner.closed.load(Ordering::Acquire) {
            return Err(TransportError::Io("video stream closed".into()));
        }
        if is_cancelled(cancel, &op_cancel) {
            return Err(cancelled_error());
        }

        let store = {
            let guard = self.inner.store.lock().await;
            guard
                .as_ref()
                .cloned()
                .ok_or_else(|| TransportError::Io("video stream closed".into()))?
        };
        let h = Hash::from_bytes(self.inner.hash);
        let check_req = GetRequest::builder()
            .root(ChunkRanges::bytes(req_aligned_start..req_aligned_end))
            .build(h);
        let local = store
            .remote()
            .local_for_request(check_req)
            .await
            .map_err(|e| TransportError::Io(format!("local check for {h}: {e}")))?;

        if !local.is_complete() {
            #[cfg(test)]
            let hook = self
                .inner
                .fetch_pause_hook
                .lock()
                .expect("fetch pause hook lock")
                .clone();
            #[cfg(test)]
            if let Some(hook) = hook {
                tokio::select! {
                    biased;
                    _ = cancel.cancelled() => return Err(cancelled_error()),
                    _ = op_cancel.cancelled() => return Err(cancelled_error()),
                    _ = hook(offset) => {}
                }
                if is_cancelled(cancel, &op_cancel) {
                    return Err(cancelled_error());
                }
            }

            let fetch_end = req_end
                .max(offset.saturating_add(self.inner.lookahead_bytes))
                .min(self.inner.total_size);
            let fetch_aligned_end = fetch_end.div_ceil(GROUP_BYTES) * GROUP_BYTES;
            let request = GetRequest::builder()
                .root(ChunkRanges::bytes(req_aligned_start..fetch_aligned_end))
                .build(h);
            let conn = tokio::select! {
                biased;
                _ = cancel.cancelled() => return Err(cancelled_error()),
                _ = op_cancel.cancelled() => return Err(cancelled_error()),
                c = self.inner.ensure_connection() => c?,
            };
            let progress = store.remote().execute_get(conn.clone(), request);
            let fetch_res = tokio::select! {
                biased;
                _ = cancel.cancelled() => {
                    self.inner.reset_connection_if(&conn, b"seek cancelled").await;
                    Err(cancelled_error())
                }
                _ = op_cancel.cancelled() => {
                    self.inner.reset_connection_if(&conn, b"seek preempted").await;
                    Err(cancelled_error())
                }
                res = drive_with_stall(
                    progress,
                    &conn,
                    self.inner.provider.node_id(),
                    self.inner.byte_stall,
                    |_| {},
                ) => res,
            };
            if let Err(err) = fetch_res {
                self.inner
                    .reset_connection_if(&conn, b"fetch aborted")
                    .await;
                return Err(err);
            }
        }

        if is_cancelled(cancel, &op_cancel) {
            return Err(cancelled_error());
        }

        let want_len = usize::try_from(req_end - offset)
            .map_err(|_| TransportError::Io("range length overflows usize".into()))?;
        let mut out = Vec::with_capacity(want_len);
        let mut cursor = offset;
        let export = store
            .blobs()
            .export_ranges(h, req_aligned_start..req_aligned_end);
        let mut items = std::pin::pin!(export.stream());
        while let Some(item) = std::future::poll_fn(|cx| items.as_mut().poll_next(cx)).await {
            match item {
                ExportRangesItem::Size(_) => {}
                ExportRangesItem::Data(leaf) => {
                    let leaf_start = leaf.offset;
                    let leaf_end = leaf_start + leaf.data.len() as u64;
                    let slice_start = cursor.max(leaf_start);
                    let slice_end = req_end.min(leaf_end);
                    if slice_start < slice_end {
                        if slice_start != cursor {
                            return Err(TransportError::Io(format!(
                                "gap in verified range export for {h}: {cursor}..{slice_start}"
                            )));
                        }
                        let from = usize::try_from(slice_start - leaf_start)
                            .map_err(|_| TransportError::Io("slice offset overflow".into()))?;
                        let to = usize::try_from(slice_end - leaf_start)
                            .map_err(|_| TransportError::Io("slice end overflow".into()))?;
                        out.extend_from_slice(&leaf.data[from..to]);
                        cursor = slice_end;
                    }
                }
                ExportRangesItem::Error(e) => {
                    return Err(TransportError::Io(format!(
                        "export verified range of {h}: {e}"
                    )));
                }
            }
        }
        if cursor != req_end || out.len() != want_len {
            return Err(TransportError::Io(format!(
                "incomplete verified range export for {h}: expected {offset}..{req_end}, got {cursor}"
            )));
        }
        Ok(out)
    }

    /// Close the stream, stop any active seeks, shut down its scratch store, and delete temp data.
    pub async fn close(&self) {
        self.inner.closed.store(true, Ordering::Release);
        if let Some(prev) = self
            .inner
            .in_flight
            .lock()
            .expect("video stream lock")
            .take()
        {
            prev.caller_cancel.cancel();
            prev.op_cancel.cancel();
        }
        if let Some(conn) = self.inner.conn.lock().await.take() {
            conn.close(0u32.into(), b"video stream closed");
        }
        let _ = self.inner._tag.lock().await.take();
        if let Some(store) = self.inner.store.lock().await.take() {
            let _ = store.shutdown().await;
        }
        let _ = std::fs::remove_dir_all(&self.inner.scratch_dir);
    }

    #[cfg(test)]
    fn set_fetch_pause_hook(&self, hook: Option<FetchPauseHook>) {
        *self
            .inner
            .fetch_pause_hook
            .lock()
            .expect("fetch pause hook lock") = hook;
    }
}

/// Authenticated localhost-only HTTP/1.1 byte-range server backed by a [`VideoRangeStream`].
///
/// Intended for iOS `AVURLAsset` / `NSURLSession` playback without copying whole videos to disk:
/// binds `127.0.0.1:0`, gates requests behind a 128-bit CSPRNG URL path token, allows only `GET`
/// and `HEAD`, and serves `206 Partial Content` in bounded chunks.
pub struct LoopbackRangeServer {
    port: u16,
    token: String,
    url: String,
    stream: VideoRangeStream,
    shutdown: CancellationToken,
    join: StdMutex<Option<tokio::task::JoinHandle<()>>>,
}

impl LoopbackRangeServer {
    /// Bind on `127.0.0.1:0` with a fresh 128-bit CSPRNG path token and start serving `stream`.
    pub async fn start(stream: VideoRangeStream, content_type: impl Into<String>) -> Result<Self> {
        let content_type = sanitize_content_type(content_type.into());
        let token = random_hex_128()?;
        let listener = TcpListener::bind(("127.0.0.1", 0))
            .await
            .map_err(|e| TransportError::Io(format!("bind loopback range server: {e}")))?;
        let port = listener
            .local_addr()
            .map_err(|e| TransportError::Io(format!("loopback local_addr: {e}")))?
            .port();
        let url = format!("http://127.0.0.1:{port}/{token}");
        let shutdown = CancellationToken::new();

        let accept_shutdown = shutdown.clone();
        let accept_stream = stream.clone();
        let accept_token = token.clone();
        let join = tokio::spawn(async move {
            loop {
                tokio::select! {
                    biased;
                    _ = accept_shutdown.cancelled() => break,
                    accepted = listener.accept() => {
                        let Ok((socket, _addr)) = accepted else {
                            break;
                        };
                        let conn_stream = accept_stream.clone();
                        let conn_token = accept_token.clone();
                        let conn_type = content_type.clone();
                        let conn_shutdown = accept_shutdown.clone();
                        tokio::spawn(async move {
                            let _ = handle_http_connection(
                                socket,
                                conn_stream,
                                &conn_token,
                                &conn_type,
                                conn_shutdown,
                            )
                            .await;
                        });
                    }
                }
            }
        });

        Ok(Self {
            port,
            token,
            url,
            stream,
            shutdown,
            join: StdMutex::new(Some(join)),
        })
    }

    /// Bound loopback port.
    pub fn port(&self) -> u16 {
        self.port
    }

    /// 128-bit CSPRNG random path token (32 lowercase hex characters).
    pub fn token(&self) -> &str {
        &self.token
    }

    /// Full authenticated loopback URL (`http://127.0.0.1:<port>/<token>`).
    pub fn url(&self) -> &str {
        &self.url
    }

    /// Stop accepting new connections, abort active handlers, and wait for the listener task.
    pub async fn shutdown(&self) {
        self.shutdown.cancel();
        let handle = self.join.lock().expect("loopback join lock").take();
        if let Some(h) = handle {
            let _ = h.await;
        }
        self.stream.close().await;
    }
}

impl Drop for LoopbackRangeServer {
    fn drop(&mut self) {
        self.shutdown.cancel();
        if let Some(h) = self.join.lock().expect("loopback join lock").take() {
            h.abort();
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HttpRange {
    All,
    Partial { start: u64, end: u64 },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RangeParseError {
    BadSyntax,
    Unsatisfiable,
}

fn parse_byte_range(
    header: &str,
    total_size: u64,
) -> std::result::Result<HttpRange, RangeParseError> {
    if total_size == 0 {
        return Err(RangeParseError::Unsatisfiable);
    }
    let trimmed = header.trim();
    let Some(spec) = trimmed
        .strip_prefix("bytes=")
        .or_else(|| trimmed.strip_prefix("BYTES="))
    else {
        return Err(RangeParseError::BadSyntax);
    };
    let spec = spec.trim();
    if spec.is_empty() || spec.contains(',') {
        return Err(RangeParseError::Unsatisfiable);
    }
    let Some((start_s, end_s)) = spec.split_once('-') else {
        return Err(RangeParseError::BadSyntax);
    };
    let start_s = start_s.trim();
    let end_s = end_s.trim();
    if start_s.is_empty() {
        let suffix: u64 = end_s.parse().map_err(|_| RangeParseError::BadSyntax)?;
        if suffix == 0 {
            return Err(RangeParseError::Unsatisfiable);
        }
        let start = total_size.saturating_sub(suffix);
        return Ok(HttpRange::Partial {
            start,
            end: total_size - 1,
        });
    }
    let start: u64 = start_s.parse().map_err(|_| RangeParseError::BadSyntax)?;
    if start >= total_size {
        return Err(RangeParseError::Unsatisfiable);
    }
    let end = if end_s.is_empty() {
        total_size - 1
    } else {
        let parsed_end: u64 = end_s.parse().map_err(|_| RangeParseError::BadSyntax)?;
        if parsed_end < start {
            return Err(RangeParseError::Unsatisfiable);
        }
        parsed_end.min(total_size - 1)
    };
    Ok(HttpRange::Partial { start, end })
}

async fn handle_http_connection(
    socket: TcpStream,
    stream: VideoRangeStream,
    expected_token: &str,
    content_type: &str,
    shutdown: CancellationToken,
) -> Result<()> {
    let (read_half, mut write_half) = socket.into_split();
    let mut reader = BufReader::new(read_half);

    loop {
        let req_opt = tokio::select! {
            biased;
            _ = shutdown.cancelled() => return Ok(()),
            res = read_http_request(&mut reader) => res?,
        };
        let Some(req) = req_opt else {
            return Ok(());
        };

        let expected_path = format!("/{expected_token}");
        let req_path = req.target.split('?').next().unwrap_or(&req.target);
        if !constant_time_eq(req_path.as_bytes(), expected_path.as_bytes()) {
            write_simple_response(
                &mut write_half,
                "403 Forbidden",
                &[("Connection", "close"), ("Cache-Control", "no-store")],
            )
            .await?;
            return Ok(());
        }

        let is_head = match req.method.as_str() {
            "GET" => false,
            "HEAD" => true,
            _ => {
                write_simple_response(
                    &mut write_half,
                    "405 Method Not Allowed",
                    &[
                        ("Allow", "GET, HEAD"),
                        ("Connection", "close"),
                        ("Cache-Control", "no-store"),
                    ],
                )
                .await?;
                return Ok(());
            }
        };

        let total_size = stream.total_size();
        let range = match req.headers.get("range") {
            Some(raw) => match parse_byte_range(raw, total_size) {
                Ok(r) => r,
                Err(_) => {
                    let cr = format!("bytes */{total_size}");
                    write_simple_response(
                        &mut write_half,
                        "416 Range Not Satisfiable",
                        &[
                            ("Accept-Ranges", "bytes"),
                            ("Content-Range", &cr),
                            ("Connection", "close"),
                            ("Cache-Control", "no-store"),
                        ],
                    )
                    .await?;
                    return Ok(());
                }
            },
            None => HttpRange::All,
        };

        let close_after = req
            .headers
            .get("connection")
            .is_some_and(|v| v.eq_ignore_ascii_case("close"))
            || req.version == "HTTP/1.0";
        let conn_hdr = if close_after { "close" } else { "keep-alive" };

        let (start, end, is_partial) = match range {
            HttpRange::All => (0u64, total_size - 1, false),
            HttpRange::Partial { start, end } => (start, end, true),
        };
        let body_len = end - start + 1;

        if is_head {
            write_range_headers(
                &mut write_half,
                is_partial,
                start,
                end,
                total_size,
                body_len,
                content_type,
                conn_hdr,
            )
            .await?;
            if close_after {
                return Ok(());
            }
            continue;
        }

        // Fetch first chunk BEFORE committing status 200/206 so upstream/BLAKE3 failure can report 502 cleanly.
        let req_cancel = shutdown.child_token();
        let first_len = usize::try_from(body_len.min(HTTP_STREAM_CHUNK_BYTES))
            .map_err(|_| TransportError::Io("chunk size overflow".into()))?;
        let first_chunk = match stream.read_range(start, first_len, &req_cancel).await {
            Ok(bytes) => bytes,
            Err(_) => {
                write_simple_response(
                    &mut write_half,
                    "502 Bad Gateway",
                    &[("Connection", "close"), ("Cache-Control", "no-store")],
                )
                .await?;
                return Ok(());
            }
        };

        write_range_headers(
            &mut write_half,
            is_partial,
            start,
            end,
            total_size,
            body_len,
            content_type,
            conn_hdr,
        )
        .await?;
        write_half
            .write_all(&first_chunk)
            .await
            .map_err(|e| TransportError::Io(format!("write loopback chunk: {e}")))?;

        let mut cursor = start + first_chunk.len() as u64;
        while cursor <= end {
            if shutdown.is_cancelled() {
                return Ok(());
            }
            let remaining = end - cursor + 1;
            let next_len = usize::try_from(remaining.min(HTTP_STREAM_CHUNK_BYTES))
                .map_err(|_| TransportError::Io("chunk size overflow".into()))?;
            let chunk = stream.read_range(cursor, next_len, &req_cancel).await?;
            if chunk.is_empty() {
                return Err(TransportError::Io(
                    "unexpected empty chunk while streaming video range".into(),
                ));
            }
            write_half
                .write_all(&chunk)
                .await
                .map_err(|e| TransportError::Io(format!("write loopback chunk: {e}")))?;
            cursor += chunk.len() as u64;
        }
        write_half
            .flush()
            .await
            .map_err(|e| TransportError::Io(format!("flush loopback socket: {e}")))?;

        if close_after {
            return Ok(());
        }
    }
}

struct ParsedHttpRequest {
    method: String,
    target: String,
    version: String,
    headers: HashMap<String, String>,
}

async fn read_http_request<R: tokio::io::AsyncRead + Unpin>(
    reader: &mut BufReader<R>,
) -> Result<Option<ParsedHttpRequest>> {
    let mut lines = Vec::new();
    let mut total_bytes = 0usize;
    loop {
        let mut line = String::new();
        let n = reader
            .read_line(&mut line)
            .await
            .map_err(|e| TransportError::Io(format!("read HTTP request: {e}")))?;
        if n == 0 {
            if lines.is_empty() {
                return Ok(None);
            }
            return Err(TransportError::Io("truncated HTTP request".into()));
        }
        total_bytes += n;
        if total_bytes > MAX_HTTP_HEADER_BYTES {
            return Err(TransportError::Io("HTTP headers exceed limit".into()));
        }
        if line == "\r\n" || line == "\n" {
            if lines.is_empty() {
                continue;
            }
            break;
        }
        lines.push(line.trim_end_matches(['\r', '\n']).to_owned());
    }

    let mut req_parts = lines[0].split_whitespace();
    let Some(method) = req_parts.next() else {
        return Err(TransportError::Io("missing HTTP method".into()));
    };
    let Some(target) = req_parts.next() else {
        return Err(TransportError::Io("missing HTTP target".into()));
    };
    let version = req_parts.next().unwrap_or("HTTP/1.1");

    let mut headers = HashMap::new();
    for line in &lines[1..] {
        if let Some((name, val)) = line.split_once(':') {
            headers.insert(name.trim().to_ascii_lowercase(), val.trim().to_owned());
        }
    }

    Ok(Some(ParsedHttpRequest {
        method: method.to_ascii_uppercase(),
        target: target.to_owned(),
        version: version.to_owned(),
        headers,
    }))
}

#[allow(clippy::too_many_arguments)]
async fn write_range_headers<W: tokio::io::AsyncWrite + Unpin>(
    writer: &mut W,
    is_partial: bool,
    start: u64,
    end: u64,
    total_size: u64,
    content_length: u64,
    content_type: &str,
    connection: &str,
) -> Result<()> {
    let mut buf = String::new();
    if is_partial {
        buf.push_str("HTTP/1.1 206 Partial Content\r\n");
        buf.push_str(&format!(
            "Content-Range: bytes {start}-{end}/{total_size}\r\n"
        ));
    } else {
        buf.push_str("HTTP/1.1 200 OK\r\n");
    }
    buf.push_str("Accept-Ranges: bytes\r\n");
    buf.push_str(&format!("Content-Length: {content_length}\r\n"));
    buf.push_str(&format!("Content-Type: {content_type}\r\n"));
    buf.push_str("Cache-Control: no-store\r\n");
    buf.push_str(&format!("Connection: {connection}\r\n\r\n"));
    writer
        .write_all(buf.as_bytes())
        .await
        .map_err(|e| TransportError::Io(format!("write loopback headers: {e}")))?;
    writer
        .flush()
        .await
        .map_err(|e| TransportError::Io(format!("flush loopback headers: {e}")))
}

async fn write_simple_response<W: tokio::io::AsyncWrite + Unpin>(
    writer: &mut W,
    status: &str,
    headers: &[(&str, &str)],
) -> Result<()> {
    let mut buf = format!("HTTP/1.1 {status}\r\nContent-Length: 0\r\n");
    for (k, v) in headers {
        buf.push_str(&format!("{k}: {v}\r\n"));
    }
    buf.push_str("\r\n");
    writer
        .write_all(buf.as_bytes())
        .await
        .map_err(|e| TransportError::Io(format!("write loopback response: {e}")))?;
    writer
        .flush()
        .await
        .map_err(|e| TransportError::Io(format!("flush loopback response: {e}")))
}

fn sanitize_content_type(raw: String) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.contains(['\r', '\n']) {
        "video/mp4".to_owned()
    } else {
        trimmed.to_owned()
    }
}

fn random_hex_128() -> Result<String> {
    let mut raw = [0u8; 16];
    getrandom::fill(&mut raw)
        .map_err(|e| TransportError::Io(format!("CSPRNG unavailable: {e}")))?;
    let mut hex = String::with_capacity(32);
    for b in raw {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{b:02x}");
    }
    Ok(hex)
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn is_cancelled(caller: &CancellationToken, internal: &CancellationToken) -> bool {
    caller.is_cancelled() || internal.is_cancelled()
}

fn cancelled_error() -> TransportError {
    TransportError::Io("cancelled".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{IrohTransport, TransportConfig};
    use std::io::{Seek, SeekFrom, Write};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::sync::Notify;

    fn deterministic_video(len: usize, seed: u64) -> Vec<u8> {
        let mut data = Vec::with_capacity(len);
        let mut s = seed;
        while data.len() < len {
            s ^= s << 13;
            s ^= s >> 7;
            s ^= s << 17;
            let bytes = s.to_le_bytes();
            let take = (len - data.len()).min(bytes.len());
            data.extend_from_slice(&bytes[..take]);
        }
        // Embed recognizable MP4-like `ftyp` header at 0..16 and `moov` tail at end-16..end.
        if data.len() >= 16 {
            data[4..12].copy_from_slice(b"ftypmp42");
            let tail = data.len() - 16;
            data[tail..tail + 8].copy_from_slice(b"moovtail");
        }
        data
    }

    async fn setup_provider(
        dir: &Path,
        payload: &[u8],
    ) -> (IrohTransport, Blobs, PathBuf, [u8; 32], String) {
        let src = dir.join("video.mp4");
        std::fs::write(&src, payload).unwrap();
        let hash = *blake3::hash(payload).as_bytes();
        let tp = IrohTransport::bind(TransportConfig::loopback(
            vec![crate::ALPN_BLOBS.to_owned()],
        ))
        .await
        .unwrap();
        let mut blobs = Blobs::open(&tp, &dir.join("provider-store")).await.unwrap();
        blobs.serve();
        let ticket = blobs.push(hash, &src).await.unwrap();
        (tp, blobs, src, hash, ticket)
    }

    async fn send_http_and_read(port: u16, req: &str) -> (u16, HashMap<String, String>, Vec<u8>) {
        let mut tcp = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        tcp.write_all(req.as_bytes()).await.unwrap();
        tcp.shutdown().await.unwrap();
        let mut raw = Vec::new();
        tcp.read_to_end(&mut raw).await.unwrap();
        let split = raw
            .windows(4)
            .position(|w| w == b"\r\n\r\n")
            .expect("HTTP header separator");
        let head = String::from_utf8(raw[..split].to_vec()).unwrap();
        let body = raw[split + 4..].to_vec();
        let mut lines = head.split("\r\n");
        let status_line = lines.next().unwrap();
        let code: u16 = status_line
            .split_whitespace()
            .nth(1)
            .unwrap()
            .parse()
            .unwrap();
        let mut headers = HashMap::new();
        for line in lines {
            if let Some((k, v)) = line.split_once(':') {
                headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_owned());
            }
        }
        (code, headers, body)
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn moov_at_end_seek_and_bounded_lookahead_never_download_whole_video() {
        const TOTAL: usize = 4 * 1024 * 1024;
        let dir = tempfile::tempdir().unwrap();
        let payload = deterministic_video(TOTAL, 0x2263_0001);
        let (_ptp, pblobs, _src, hash, ticket) = setup_provider(dir.path(), &payload).await;

        let ctp = IrohTransport::bind(TransportConfig::loopback(
            vec![crate::ALPN_BLOBS.to_owned()],
        ))
        .await
        .unwrap();
        let scratch = dir.path().join("client-scratch");
        let stream = VideoRangeStream::open(
            &ctp,
            &scratch,
            &ticket,
            TOTAL as u64,
            Duration::from_secs(10),
        )
        .await
        .unwrap();
        assert_eq!(stream.total_size(), TOTAL as u64);
        assert_eq!(stream.content_hash(), hash);

        let tok = CancellationToken::new();
        // 1. Seek directly to moov-at-end (`TOTAL - 8192`).
        let moov_off = (TOTAL - 8192) as u64;
        let moov = stream.read_range(moov_off, 8192, &tok).await.unwrap();
        assert_eq!(moov, payload[TOTAL - 8192..]);

        // 2. Seek back to head `0..4096` (pulls 256 KiB forward lookahead starting at 0).
        let head = stream.read_range(0, 4096, &tok).await.unwrap();
        assert_eq!(head, payload[..4096]);

        // 3. Subsequent read within 256 KiB lookahead matches exact bytes without network blow-up.
        let after_head = stream.read_range(4096, 8192, &tok).await.unwrap();
        assert_eq!(after_head, payload[4096..12288]);

        let cached = stream.local_bytes().await.unwrap();
        assert!(
            cached <= 600 * 1024,
            "lookahead must stay bounded without background full download, cached={cached} / {TOTAL}"
        );

        stream.close().await;
        pblobs.close().await;
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn rapid_seeks_preemptively_cancel_older_tokens_and_serve_only_last() {
        const TOTAL: usize = 2 * 1024 * 1024;
        let dir = tempfile::tempdir().unwrap();
        let payload = deterministic_video(TOTAL, 0x2263_0002);
        let (_ptp, pblobs, _src, _hash, ticket) = setup_provider(dir.path(), &payload).await;

        let ctp = IrohTransport::bind(TransportConfig::loopback(
            vec![crate::ALPN_BLOBS.to_owned()],
        ))
        .await
        .unwrap();
        let stream = VideoRangeStream::open(
            &ctp,
            &dir.path().join("client-scratch"),
            &ticket,
            TOTAL as u64,
            Duration::from_secs(10),
        )
        .await
        .unwrap();

        let hold_gate = Arc::new(Notify::new());
        let entered_notify = Arc::new(Notify::new());
        let entered_offsets = Arc::new(StdMutex::new(Vec::<u64>::new()));
        let en = Arc::clone(&entered_notify);
        let eo = Arc::clone(&entered_offsets);
        let hg = Arc::clone(&hold_gate);
        stream.set_fetch_pause_hook(Some(Arc::new(move |offset| {
            let en = Arc::clone(&en);
            let eo = Arc::clone(&eo);
            let hg = Arc::clone(&hg);
            Box::pin(async move {
                if offset < 1_024 * 1024 {
                    eo.lock().unwrap().push(offset);
                    en.notify_one();
                    hg.notified().await;
                }
            })
        })));

        let t1 = CancellationToken::new();
        let t2 = CancellationToken::new();
        let t3 = CancellationToken::new();
        let t4 = CancellationToken::new();
        let t5 = CancellationToken::new();

        let s1 = stream.clone();
        let c1 = t1.clone();
        let h1 = tokio::spawn(async move { s1.read_range(0, 4096, &c1).await });
        entered_notify.notified().await;

        let s2 = stream.clone();
        let c2 = t2.clone();
        let h2 = tokio::spawn(async move { s2.read_range(262_144, 4096, &c2).await });
        entered_notify.notified().await;
        assert!(t1.is_cancelled(), "seek 2 must preempt seek 1's token");

        let s3 = stream.clone();
        let c3 = t3.clone();
        let h3 = tokio::spawn(async move { s3.read_range(524_288, 4096, &c3).await });
        entered_notify.notified().await;
        assert!(t2.is_cancelled(), "seek 3 must preempt seek 2's token");

        let s4 = stream.clone();
        let c4 = t4.clone();
        let h4 = tokio::spawn(async move { s4.read_range(786_432, 4096, &c4).await });
        entered_notify.notified().await;
        assert!(t3.is_cancelled(), "seek 4 must preempt seek 3's token");

        let s5 = stream.clone();
        let c5 = t5.clone();
        let last_offset = 1_310_720u64;
        let h5 = tokio::spawn(async move { s5.read_range(last_offset, 4096, &c5).await });
        let r5 = h5.await.unwrap().unwrap();
        hold_gate.notify_waiters();

        assert!(t1.is_cancelled() && t2.is_cancelled() && t3.is_cancelled() && t4.is_cancelled());
        assert!(!t5.is_cancelled());
        assert!(h1.await.unwrap().is_err());
        assert!(h2.await.unwrap().is_err());
        assert!(h3.await.unwrap().is_err());
        assert!(h4.await.unwrap().is_err());
        assert_eq!(
            *entered_offsets.lock().unwrap(),
            vec![0, 262_144, 524_288, 786_432]
        );
        assert_eq!(
            r5,
            payload[last_offset as usize..last_offset as usize + 4096]
        );

        stream.close().await;
        pblobs.close().await;
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn blake3_tampered_source_and_declared_size_mismatch_are_rejected() {
        const TOTAL: usize = 1024 * 1024;
        let dir = tempfile::tempdir().unwrap();
        let payload = deterministic_video(TOTAL, 0x2263_0003);
        let (_ptp, pblobs, src, _hash, ticket) = setup_provider(dir.path(), &payload).await;

        let ctp = IrohTransport::bind(TransportConfig::loopback(
            vec![crate::ALPN_BLOBS.to_owned()],
        ))
        .await
        .unwrap();

        // Counter-proof 1: wrong declared_size is rejected at open() time.
        let wrong_size = VideoRangeStream::open(
            &ctp,
            &dir.path().join("bad-size"),
            &ticket,
            (TOTAL + 1) as u64,
            Duration::from_secs(5),
        )
        .await;
        assert!(
            wrong_size.is_err(),
            "declared size mismatch must fail open()"
        );

        let stream = VideoRangeStream::open(
            &ctp,
            &dir.path().join("good-size"),
            &ticket,
            TOTAL as u64,
            Duration::from_secs(5),
        )
        .await
        .unwrap();

        // Untampered initial head read succeeds.
        let tok = CancellationToken::new();
        let head = stream.read_range(0, 4096, &tok).await.unwrap();
        assert_eq!(head, payload[..4096]);

        // Counter-proof 2: tamper 1 byte in provider's TryReference source file at offset 600 KiB.
        {
            let mut f = std::fs::OpenOptions::new()
                .read(true)
                .write(true)
                .open(&src)
                .unwrap();
            let tamper_off = 600 * 1024;
            let orig = payload[tamper_off];
            f.seek(SeekFrom::Start(tamper_off as u64)).unwrap();
            f.write_all(&[orig ^ 0xFF]).unwrap();
            f.sync_all().unwrap();
        }
        let tampered_read = stream.read_range(600 * 1024, 4096, &tok).await;
        assert!(
            tampered_read.is_err(),
            "BLAKE3 group verification must reject tampered external bytes"
        );

        stream.close().await;
        pblobs.close().await;
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn loopback_range_server_enforces_token_methods_headers_and_chunked_206() {
        const TOTAL: usize = 640 * 1024;
        let dir = tempfile::tempdir().unwrap();
        let payload = deterministic_video(TOTAL, 0x2263_0004);
        let (_ptp, pblobs, _src, _hash, ticket) = setup_provider(dir.path(), &payload).await;

        let ctp = IrohTransport::bind(TransportConfig::loopback(
            vec![crate::ALPN_BLOBS.to_owned()],
        ))
        .await
        .unwrap();
        let stream = VideoRangeStream::open(
            &ctp,
            &dir.path().join("http-scratch"),
            &ticket,
            TOTAL as u64,
            Duration::from_secs(10),
        )
        .await
        .unwrap();

        let server = LoopbackRangeServer::start(stream, "video/mp4")
            .await
            .unwrap();
        assert_eq!(server.token().len(), 32);
        assert!(server.url().starts_with("http://127.0.0.1:"));

        // Bad / missing token -> 403 Forbidden.
        let (code, _, _) = send_http_and_read(
            server.port(),
            "GET /deadbeef HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        )
        .await;
        assert_eq!(code, 403);
        let (code, _, _) = send_http_and_read(
            server.port(),
            "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        )
        .await;
        assert_eq!(code, 403);

        // Non-GET/HEAD -> 405 Method Not Allowed.
        let (code, _, _) = send_http_and_read(
            server.port(),
            &format!(
                "POST /{} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
                server.token()
            ),
        )
        .await;
        assert_eq!(code, 405);

        // HEAD with valid token -> 200 OK + headers, 0 body bytes.
        let (code, hdrs, body) = send_http_and_read(
            server.port(),
            &format!(
                "HEAD /{} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
                server.token()
            ),
        )
        .await;
        assert_eq!(code, 200);
        assert_eq!(hdrs.get("accept-ranges").map(String::as_str), Some("bytes"));
        assert_eq!(
            hdrs.get("content-length").map(String::as_str),
            Some(TOTAL.to_string().as_str())
        );
        assert_eq!(
            hdrs.get("content-type").map(String::as_str),
            Some("video/mp4")
        );
        assert!(body.is_empty());

        // Single Range probe -> 206 Partial Content.
        let (code, hdrs, body) = send_http_and_read(
            server.port(),
            &format!(
                "GET /{} HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-63\r\nConnection: close\r\n\r\n",
                server.token()
            ),
        )
        .await;
        assert_eq!(code, 206);
        assert_eq!(
            hdrs.get("content-range").map(String::as_str),
            Some(format!("bytes 0-63/{TOTAL}").as_str())
        );
        assert_eq!(hdrs.get("content-length").map(String::as_str), Some("64"));
        assert_eq!(body, payload[..64]);

        // Suffix moov tail range -> 206 Partial Content.
        let (code, hdrs, body) = send_http_and_read(
            server.port(),
            &format!(
                "GET /{} HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=-1024\r\nConnection: close\r\n\r\n",
                server.token()
            ),
        )
        .await;
        assert_eq!(code, 206);
        assert_eq!(
            hdrs.get("content-range").map(String::as_str),
            Some(format!("bytes {}-{}/{TOTAL}", TOTAL - 1024, TOTAL - 1).as_str())
        );
        assert_eq!(body, payload[TOTAL - 1024..]);

        // Open-ended multi-chunk 206 range (`640 KiB - 1024` > 256 KiB chunk size).
        let (code, hdrs, body) = send_http_and_read(
            server.port(),
            &format!(
                "GET /{} HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=1024-\r\nConnection: close\r\n\r\n",
                server.token()
            ),
        )
        .await;
        assert_eq!(code, 206);
        assert_eq!(
            hdrs.get("content-length").map(String::as_str),
            Some((TOTAL - 1024).to_string().as_str())
        );
        assert_eq!(body, payload[1024..]);

        // Out-of-bounds Range -> 416.
        let (code, _, _) = send_http_and_read(
            server.port(),
            &format!(
                "GET /{} HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes={TOTAL}-\r\nConnection: close\r\n\r\n",
                server.token()
            ),
        )
        .await;
        assert_eq!(code, 416);

        server.shutdown().await;
        pblobs.close().await;
    }
}
