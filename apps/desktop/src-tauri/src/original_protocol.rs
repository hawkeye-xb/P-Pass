//! 0.13.3 Track C：桌面端放大查看原盘与 `ppf-decoder` 内存回退。
//!
//! 复用既有只读协议 `ppf-thumb`（`docs/decisions/2026-11-28-desktop-thumb-protocol.md`）
//! 的 scheme 与 WebView 原生缓存通道，不新增自定义 scheme、不改 CSP/capabilities：
//! - `/<64位小写hex>.original`：按 `asset.path` 解析出库内原图，校验 canonical 路径仍在
//!   库根内（拒绝越界、目录、符号链接逃逸）后直出原盘字节，交给 WebView 原生硬解；
//!   WebView 解不开（如 Windows 看 HEIC、双端看 RAW）或 RAW 扩展名时返回 `415`，
//!   前端 `onerror` 后改请求 `.decoded`。
//! - `/<64位小写hex>.decoded`：按需在沙箱里拉起既有 `ppf-decoder`（`4096` 长边、EXIF
//!   已摆正），把 RGBA 像素在**内存里**编码成 JPEG；结果只驻留后端进程小容量 LRU
//!   （[`DECODED_LRU_CAPACITY`] 张），**绝不写 `.ppf/thumbs` 或任何磁盘位置**。
//! - `/release`：清空 LRU。前端关闭看图器时用一个 `new Image()` 探针触发（`img-src`
//!   已放行本 scheme），不占 `connect-src`、不新增 Tauri command。
//!
//! 所有响应都带 `Cache-Control: no-store`：原图本身已在库盘，WebView 再缓存一份就是
//! 重复占盘；解码结果也只该活在进程内存的 LRU 里（`INV-8` 零持久增长）。

use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;

use serde_json::Value;
use tauri::http::{header, Method, Request, Response, StatusCode};

use crate::motion_protocol::extract_library_dir_from_status;

/// 成功命中也不许 WebView 落盘缓存：原图已在库盘，解码结果只在内存 LRU。
const CACHE_CONTROL_NO_STORE: &str = "no-store";
/// 解码结果在内存里最多保留最近 3–5 张（方案 §3.2：小容量 LRU 覆盖连续放大）。
pub(crate) const DECODED_LRU_CAPACITY: usize = 4;
/// 与 `crates/decode-worker/src/proto.rs::MAX_EDGE_LIMIT` 对齐。
const DECODE_MAX_EDGE: u32 = 4096;
/// 单张解码整体时限；到点强杀沙箱子进程。
const DECODE_DEADLINE: Duration = Duration::from_secs(30);
/// 与 daemon 侧一致的内存上限（120 MP RGBA 加中间缓冲）。
const WORKER_MEMORY_BYTES: u64 = 2 * 1024 * 1024 * 1024;
/// `ppf-decoder` 输入上限（与 `decode_worker::proto::MAX_PAYLOAD` 一致）。
const MAX_DECODE_PAYLOAD: u64 = 256 * 1024 * 1024;
/// 4096 × 4096 RGBA 的最大字节数，读回包时做上限校验。
const MAX_DECODED_PIXELS: u64 = DECODE_MAX_EDGE as u64 * DECODE_MAX_EDGE as u64;
const DECODED_JPEG_QUALITY: u8 = 90;

// `ppf-decoder` 线协议（`crates/decode-worker/src/proto.rs`，“PPDQ”/“PPDR” v1）。
// 桌面壳是独立 Cargo workspace，刻意不把 image/libheif/rawler 依赖树拉进壳：
// 这里只实现客户端所需的最小读写，格式常量与协议文档保持一字不差。
const REQ_MAGIC: &[u8; 4] = b"PPDQ";
const RESP_MAGIC: &[u8; 4] = b"PPDR";
const PROTO_VERSION: u8 = 1;
const KIND_STILL: u8 = 1;
const STATUS_OK: u8 = 0;
const MAX_EXT_LEN: usize = 16;
const MAX_MSG_LEN: usize = 512;

/// 探针触发的释放响应：1×1 透明 GIF（`img-src` 已放行本 scheme）。
const TRANSPARENT_GIF: &[u8] = &[
    0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00,
    0xff, 0xff, 0xff, 0x21, 0xf9, 0x04, 0x01, 0x00, 0x00, 0x00, 0x00, 0x2c, 0x00, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x01, 0x00, 0x00, 0x02, 0x02, 0x44, 0x01, 0x00, 0x3b,
];

/// 当前库根 + 解码结果内存 LRU。库根只由后台可信 `status` 响应同步。
#[derive(Clone, Default)]
pub(crate) struct OriginalState(Arc<StateInner>);

#[derive(Default)]
struct StateInner {
    library_root: RwLock<Option<PathBuf>>,
    lru: Mutex<LruInner>,
    /// 解码串行化：同一时刻只拉起一个沙箱 `ppf-decoder`，避免连续放大时进程风暴。
    decode_lock: Mutex<()>,
}

#[derive(Default)]
struct LruInner {
    entries: std::collections::HashMap<String, LruEntry>,
    tick: u64,
}

struct LruEntry {
    jpeg: Arc<Vec<u8>>,
    last_used: u64,
}

impl OriginalState {
    pub(crate) fn library_root(&self) -> Option<PathBuf> {
        self.0
            .library_root
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub(crate) fn set_library_root(&self, root: Option<PathBuf>) {
        *self
            .0
            .library_root
            .write()
            .unwrap_or_else(|e| e.into_inner()) = root;
    }

    /// 按后台 `status` 响应刷新库根；不可用态一律清空。换库时内存解码结果也一并作废。
    pub(crate) fn sync_from_status(&self, status: &Value) {
        let next = extract_library_dir_from_status(status);
        let changed = {
            let current = self
                .0
                .library_root
                .read()
                .unwrap_or_else(|e| e.into_inner());
            *current != next
        };
        if changed {
            self.clear();
        }
        self.set_library_root(next);
    }

    /// 取缓存或按需解码。`decode` 只在未命中时调用，且全局串行。
    fn decoded<F>(&self, hash: &str, decode: F) -> Result<Arc<Vec<u8>>, String>
    where
        F: FnOnce() -> Result<Vec<u8>, String>,
    {
        if let Some(hit) = self.lru_get(hash) {
            return Ok(hit);
        }
        let _guard = self.0.decode_lock.lock().unwrap_or_else(|e| e.into_inner());
        // 等锁期间可能已被前一个请求解出。
        if let Some(hit) = self.lru_get(hash) {
            return Ok(hit);
        }
        let jpeg = decode()?;
        if jpeg.len() < 2 || jpeg[0] != 0xFF || jpeg[1] != 0xD8 {
            return Err("decoder did not produce a JPEG".to_string());
        }
        Ok(self.lru_insert(hash, jpeg))
    }

    fn lru_get(&self, hash: &str) -> Option<Arc<Vec<u8>>> {
        let mut inner = self.0.lru.lock().unwrap_or_else(|e| e.into_inner());
        inner.tick = inner.tick.wrapping_add(1);
        let tick = inner.tick;
        let entry = inner.entries.get_mut(hash)?;
        entry.last_used = tick;
        Some(entry.jpeg.clone())
    }

    fn lru_insert(&self, hash: &str, jpeg: Vec<u8>) -> Arc<Vec<u8>> {
        let mut inner = self.0.lru.lock().unwrap_or_else(|e| e.into_inner());
        inner.tick = inner.tick.wrapping_add(1);
        let tick = inner.tick;
        if !inner.entries.contains_key(hash) && inner.entries.len() >= DECODED_LRU_CAPACITY {
            if let Some(oldest) = inner
                .entries
                .iter()
                .min_by_key(|(_, e)| e.last_used)
                .map(|(k, _)| k.clone())
            {
                inner.entries.remove(&oldest);
            }
        }
        let jpeg = Arc::new(jpeg);
        inner.entries.insert(
            hash.to_string(),
            LruEntry {
                jpeg: jpeg.clone(),
                last_used: tick,
            },
        );
        jpeg
    }

    /// 关闭看图器 / 换库时立即释放全部高频占用。
    pub(crate) fn clear(&self) {
        let mut inner = self.0.lru.lock().unwrap_or_else(|e| e.into_inner());
        inner.entries.clear();
    }

    #[cfg(test)]
    fn cached_len(&self) -> usize {
        self.0
            .lru
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entries
            .len()
    }
}

/// 处理一条 `ppf-thumb` 请求里属于原图通道的路径；不是原图路径返回 `None`，
/// 由调用方继续走缩略图处理。
pub(crate) fn try_serve_original(
    state: &OriginalState,
    req: &Request<Vec<u8>>,
) -> Option<Response<Vec<u8>>> {
    try_serve_original_with(
        state,
        req,
        resolve_via_daemon,
        |path: &Path| std::fs::read(path),
        decode_original_jpeg,
    )
}

fn try_serve_original_with<R, F, D>(
    state: &OriginalState,
    req: &Request<Vec<u8>>,
    resolve: R,
    read_file: F,
    decode: D,
) -> Option<Response<Vec<u8>>>
where
    R: FnOnce(&str) -> Result<PathBuf, String>,
    F: FnOnce(&Path) -> std::io::Result<Vec<u8>>,
    D: FnOnce(&Path) -> Result<Vec<u8>, String>,
{
    let name = req.uri().path().strip_prefix('/')?;
    let route = OriginalRoute::parse(name)?;
    // 只有确实命中本通道的路径才由这里给出响应；其余一律交回缩略图。
    if req.method() != Method::GET {
        return Some(not_found_response());
    }
    let uri = req.uri();
    if uri.port().is_some() || uri.query().is_some() || uri.to_string().contains('#') {
        return Some(not_found_response());
    }
    if !matches!(
        uri.host(),
        None | Some("localhost") | Some("ppf-thumb.localhost")
    ) {
        return Some(not_found_response());
    }
    Some(match route {
        OriginalRoute::Release => {
            state.clear();
            gif_response()
        }
        OriginalRoute::Raw(hash) => {
            let Some(root) = state.library_root() else {
                return Some(not_found_response());
            };
            let Ok(path) = resolve(hash) else {
                return Some(not_found_response());
            };
            let Ok(path) = confine_to_library(&root, &path) else {
                return Some(not_found_response());
            };
            let Some(content_type) = webview_content_type(&path) else {
                return Some(unsupported_response());
            };
            let Ok(bytes) = read_file(&path) else {
                return Some(not_found_response());
            };
            image_response(content_type, bytes)
        }
        OriginalRoute::Decoded(hash) => {
            let decoded = state.decoded(hash, || {
                let root = state
                    .library_root()
                    .ok_or_else(|| "library root unavailable".to_string())?;
                let path = resolve(hash)?;
                let path = confine_to_library(&root, &path).map_err(|e| e.to_string())?;
                decode(&path)
            });
            match decoded {
                Ok(jpeg) => image_response("image/jpeg", jpeg.as_ref().clone()),
                Err(_) => not_found_response(),
            }
        }
    })
}

#[derive(Debug, PartialEq, Eq)]
enum OriginalRoute<'a> {
    Raw(&'a str),
    Decoded(&'a str),
    Release,
}

impl<'a> OriginalRoute<'a> {
    fn parse(name: &'a str) -> Option<Self> {
        if name == "release" {
            return Some(Self::Release);
        }
        if let Some(hash) = name.strip_suffix(".original") {
            return is_hash_hex(hash).then_some(Self::Raw(hash));
        }
        if let Some(hash) = name.strip_suffix(".decoded") {
            return is_hash_hex(hash).then_some(Self::Decoded(hash));
        }
        None
    }
}

fn is_hash_hex(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// 把 daemon `asset.path` 交出的路径再钉回当前库根：canonicalize 后必须仍是库根内的
/// 普通文件（拒绝 `..`、目录、指向库外的符号链接/junction）。daemon 侧本身已经
/// `core_index::resolve_in_library` 过一次，这里做同机二次封口，防库目录被并发替换。
fn confine_to_library(library_root: &Path, candidate: &Path) -> Result<PathBuf, &'static str> {
    let root = library_root
        .canonicalize()
        .map_err(|_| "library root unresolvable")?;
    if !root.is_dir() {
        return Err("library root is not a directory");
    }
    let canon = candidate
        .canonicalize()
        .map_err(|_| "original path unresolvable")?;
    if !canon.starts_with(&root) {
        return Err("original escapes library root");
    }
    if !canon.is_file() {
        return Err("original is not a regular file");
    }
    Ok(canon)
}

/// 纯位图（且各端 WebView 可能硬解）的 Content-Type；其余（RAW / TIFF / 未知）
/// 返回 `None`，让前端先 `415` 再走 `ppf-decoder` 内存兜底。
fn webview_content_type(path: &Path) -> Option<&'static str> {
    let ext = path.extension()?.to_str()?.to_ascii_lowercase();
    Some(match ext.as_str() {
        "jpg" | "jpeg" => "image/jpeg",
        "png" => "image/png",
        "webp" => "image/webp",
        "gif" => "image/gif",
        "avif" => "image/avif",
        "heic" | "heif" => "image/heic",
        _ => return None,
    })
}

/// 走 daemon 可信 `asset.path`（内部是 `core_index::resolve_in_library`），
/// 渲染进程永远只递 hash，不递路径。
fn resolve_via_daemon(hash: &str) -> Result<PathBuf, String> {
    let reply = crate::ipc::DaemonHandle::discover()?
        .call("asset.path", serde_json::json!({ "hash": hash }))?;
    reply["path"]
        .as_str()
        .filter(|p| !p.trim().is_empty())
        .map(PathBuf::from)
        .ok_or_else(|| "asset.path returned no path".to_string())
}

/// 找沙箱解码器：Windows 发行包与外壳 sidecar 同目录；macOS 发行包把它放在嵌套
/// daemon helper App 里（#1110，`Contents/Helpers/ppf-daemon.app/Contents/MacOS/`），
/// 与 `ppf-daemon` 同级。后者用 `HostingAdapter::bundled_daemon_path` 定位，
/// 不自己拼平台路径（G1）。
fn decoder_worker_path() -> Option<PathBuf> {
    if let Some(path) = platform::isolated::decoder_worker_path() {
        return Some(path);
    }
    use platform::HostingAdapter as _;
    let exe = std::env::current_exe().ok()?;
    let daemon = platform::hosting().bundled_daemon_path(&exe)?;
    let candidate = daemon
        .parent()?
        .join(format!("ppf-decoder{}", std::env::consts::EXE_SUFFIX));
    candidate.is_file().then_some(candidate)
}

fn response(status: StatusCode, content_type: &'static str, body: Vec<u8>) -> Response<Vec<u8>> {
    Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, content_type)
        .header(header::CACHE_CONTROL, CACHE_CONTROL_NO_STORE)
        .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff")
        .body(body)
        .expect("static original response")
}

fn image_response(content_type: &'static str, bytes: Vec<u8>) -> Response<Vec<u8>> {
    response(StatusCode::OK, content_type, bytes)
}

fn gif_response() -> Response<Vec<u8>> {
    image_response("image/gif", TRANSPARENT_GIF.to_vec())
}

fn not_found_response() -> Response<Vec<u8>> {
    response(StatusCode::NOT_FOUND, "text/plain", Vec::new())
}

fn unsupported_response() -> Response<Vec<u8>> {
    response(StatusCode::UNSUPPORTED_MEDIA_TYPE, "text/plain", Vec::new())
}

/// 按需拉起沙箱 `ppf-decoder`，在内存里把原盘解成 ≤4096 长边的 JPEG。
fn decode_original_jpeg(path: &Path) -> Result<Vec<u8>, String> {
    let mut file = std::fs::File::open(path).map_err(|e| e.to_string())?;
    let len = file.metadata().map_err(|e| e.to_string())?.len();
    if len > MAX_DECODE_PAYLOAD {
        return Err(format!("{len} bytes exceeds the decode input limit"));
    }
    let ext = path
        .extension()
        .map(|e| e.to_string_lossy().to_lowercase())
        .filter(|e| e.len() <= MAX_EXT_LEN)
        .unwrap_or_default();
    let worker = decoder_worker_path().ok_or_else(|| "ppf-decoder missing".to_string())?;
    let mut child = platform::isolated::spawn_isolated(
        &worker,
        &platform::isolated::Limits {
            memory_bytes: WORKER_MEMORY_BYTES,
            win32k_lockdown: true,
        },
    )
    .map_err(|e| format!("spawn {}: {e}", worker.display()))?;
    let (Some(mut stdin), Some(mut stdout)) = (child.stdin.take(), child.stdout.take()) else {
        return Err("decode worker pipes missing".to_string());
    };

    // 看门狗：到点强杀，子进程管道关闭后阻塞读写随之返回。
    let killer = child.killer();
    let (stop_tx, stop_rx) = std::sync::mpsc::channel::<()>();
    let (timed_out_tx, timed_out_rx) = std::sync::mpsc::channel::<()>();
    let watchdog = std::thread::spawn(move || {
        if let Err(std::sync::mpsc::RecvTimeoutError::Timeout) =
            stop_rx.recv_timeout(DECODE_DEADLINE)
        {
            let _ = timed_out_tx.send(());
            killer.kill();
        }
    });

    let sent = (|| -> std::io::Result<()> {
        stdin.write_all(REQ_MAGIC)?;
        stdin.write_all(&[PROTO_VERSION, KIND_STILL])?;
        stdin.write_all(&DECODE_MAX_EDGE.to_le_bytes())?;
        stdin.write_all(&[ext.len() as u8])?;
        stdin.write_all(ext.as_bytes())?;
        stdin.write_all(&len.to_le_bytes())?;
        std::io::copy(&mut (&mut file).take(len), &mut stdin)?;
        Ok(())
    })();
    drop(stdin);
    let resp = match sent {
        Ok(()) => read_decode_response(&mut stdout),
        Err(e) => Err(e.to_string()),
    };
    let _ = child.wait();
    let _ = stop_tx.send(());
    let _ = watchdog.join();

    if timed_out_rx.try_recv().is_ok() {
        return Err(format!("decode timed out after {DECODE_DEADLINE:?}"));
    }
    let (width, height, rgba) = resp?;
    let image = image::RgbaImage::from_raw(width, height, rgba)
        .ok_or_else(|| "decoder returned an inconsistent pixel buffer".to_string())?;
    let mut out = Vec::new();
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, DECODED_JPEG_QUALITY)
        .encode_image(&image::DynamicImage::ImageRgba8(image))
        .map_err(|e| format!("jpeg encode: {e}"))?;
    Ok(out)
}

fn read_decode_response(r: &mut impl Read) -> Result<(u32, u32, Vec<u8>), String> {
    let mut magic = [0u8; 4];
    r.read_exact(&mut magic).map_err(|e| e.to_string())?;
    if &magic != RESP_MAGIC {
        return Err("bad decode response magic".to_string());
    }
    let version = read_u8(r)?;
    if version != PROTO_VERSION {
        return Err(format!("unsupported decode response version {version}"));
    }
    let status = read_u8(r)?;
    if status != STATUS_OK {
        let msg_len = read_u16(r)? as usize;
        if msg_len > MAX_MSG_LEN {
            return Err("decode failure message too long".to_string());
        }
        let mut msg = vec![0u8; msg_len];
        r.read_exact(&mut msg).map_err(|e| e.to_string())?;
        return Err(String::from_utf8_lossy(&msg).to_string());
    }
    let width = read_u32(r)?;
    let height = read_u32(r)?;
    let len = u64::from_le_bytes(read_arr::<8>(r)?);
    if width == 0 || height == 0 || u64::from(width) * u64::from(height) > MAX_DECODED_PIXELS {
        return Err("decoder returned an out-of-range image size".to_string());
    }
    let expected = u64::from(width) * u64::from(height) * 4;
    if len != expected {
        return Err("decoder returned an inconsistent pixel length".to_string());
    }
    let mut rgba = vec![0u8; len as usize];
    r.read_exact(&mut rgba).map_err(|e| e.to_string())?;
    Ok((width, height, rgba))
}

fn read_arr<const N: usize>(r: &mut impl Read) -> Result<[u8; N], String> {
    let mut buf = [0u8; N];
    r.read_exact(&mut buf).map_err(|e| e.to_string())?;
    Ok(buf)
}

fn read_u8(r: &mut impl Read) -> Result<u8, String> {
    Ok(read_arr::<1>(r)?[0])
}

fn read_u16(r: &mut impl Read) -> Result<u16, String> {
    Ok(u16::from_le_bytes(read_arr(r)?))
}

fn read_u32(r: &mut impl Read) -> Result<u32, String> {
    Ok(u32::from_le_bytes(read_arr(r)?))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const JPEG: &[u8] = &[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0xFF, 0xD9];
    const HASH_A: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const HASH_B: &str = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const HASH_C: &str = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc";
    const HASH_D: &str = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd";
    const HASH_E: &str = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee";

    fn get_req(uri: &str) -> Request<Vec<u8>> {
        Request::builder()
            .method(Method::GET)
            .uri(uri)
            .body(Vec::new())
            .expect("valid request")
    }

    fn library_with(files: &[(&str, &[u8])]) -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        for (rel, bytes) in files {
            let path = dir.path().join(rel);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, bytes).unwrap();
        }
        dir
    }

    fn state_for(root: &Path) -> OriginalState {
        let state = OriginalState::default();
        state.set_library_root(Some(root.to_path_buf()));
        state
    }

    /// 遍历目录，返回 (相对路径, 文件长度) 集合——用于证明解码前后零新文件。
    fn snapshot(root: &Path) -> Vec<(String, u64)> {
        fn walk(root: &Path, dir: &Path, out: &mut Vec<(String, u64)>) {
            let Ok(entries) = std::fs::read_dir(dir) else {
                return;
            };
            for entry in entries.flatten() {
                let path = entry.path();
                let meta = std::fs::symlink_metadata(&path).unwrap();
                let rel = path
                    .strip_prefix(root)
                    .unwrap()
                    .to_string_lossy()
                    .into_owned();
                if meta.is_dir() {
                    out.push((format!("{rel}/"), 0));
                    walk(root, &path, out);
                } else {
                    out.push((rel, meta.len()));
                }
            }
        }
        let mut out = Vec::new();
        walk(root, root, &mut out);
        out.sort();
        out
    }

    #[test]
    fn raw_serves_canonical_original_bytes_and_marks_unsupported_formats() {
        let lib = library_with(&[
            ("originals/d/a.jpg", JPEG),
            ("originals/d/c.nef", b"raw-bytes"),
            ("originals/d/e.tiff", b"tiff-bytes"),
        ]);
        let state = state_for(lib.path());
        let jpg = lib.path().join("originals/d/a.jpg");
        let nef = lib.path().join("originals/d/c.nef");
        let resolve = |hash: &str| -> Result<PathBuf, String> {
            match hash {
                HASH_A => Ok(jpg.clone()),
                HASH_C => Ok(nef.clone()),
                HASH_E => Ok(lib.path().join("originals/d/e.tiff")),
                _ => Err("missing".to_string()),
            }
        };

        let resp = try_serve_original_with(
            &state,
            &get_req(&format!("ppf-thumb://localhost/{HASH_A}.original")),
            resolve,
            |p| std::fs::read(p),
            |_| unreachable!("raw path must not decode"),
        )
        .expect("raw route");
        assert_eq!(resp.status(), StatusCode::OK);
        assert_eq!(
            resp.headers()
                .get(header::CONTENT_TYPE)
                .and_then(|v| v.to_str().ok()),
            Some("image/jpeg")
        );
        assert_eq!(
            resp.headers()
                .get(header::CACHE_CONTROL)
                .and_then(|v| v.to_str().ok()),
            Some(CACHE_CONTROL_NO_STORE)
        );
        assert_eq!(resp.body().as_slice(), JPEG);

        // RAW 与 WebView 无望的容器直接 415，前端 onerror 后走内存解码。
        for hash in [HASH_C, HASH_E] {
            let resp = try_serve_original_with(
                &state,
                &get_req(&format!("ppf-thumb://localhost/{hash}.original")),
                resolve,
                |_| unreachable!("unsupported formats must not be read as raw"),
                |_| unreachable!("raw route must not decode"),
            )
            .expect("raw route");
            assert_eq!(resp.status(), StatusCode::UNSUPPORTED_MEDIA_TYPE, "{hash}");
        }
    }

    #[test]
    fn decoded_hits_memory_lru_and_writes_nothing_to_disk() {
        let lib = library_with(&[("originals/d/a.heic", b"heic-bytes")]);
        let state = state_for(lib.path());
        let heic = lib.path().join("originals/d/a.heic");
        let before = snapshot(lib.path());
        let resolve = move |_: &str| Ok::<PathBuf, String>(heic.clone());
        let calls = std::cell::Cell::new(0);

        for _ in 0..2 {
            let resp = try_serve_original_with(
                &state,
                &get_req(&format!("ppf-thumb://localhost/{HASH_A}.decoded")),
                &resolve,
                |_| unreachable!("decoded path must not read raw bytes"),
                |_| {
                    calls.set(calls.get() + 1);
                    Ok(JPEG.to_vec())
                },
            )
            .expect("decoded route");
            assert_eq!(resp.status(), StatusCode::OK);
            assert_eq!(resp.body().as_slice(), JPEG);
        }
        assert_eq!(calls.get(), 1, "同一 hash 第二次必须命中内存 LRU");
        assert_eq!(
            snapshot(lib.path()),
            before,
            "INV-8：解码不能新增任何持久文件"
        );

        // 关闭看图器：/release 立即清空内存 LRU（探针返回合法 1×1 GIF）。
        let release = try_serve_original_with(
            &state,
            &get_req("ppf-thumb://localhost/release"),
            &resolve,
            |_| unreachable!(),
            |_| unreachable!(),
        )
        .expect("release route");
        assert_eq!(release.status(), StatusCode::OK);
        assert_eq!(
            release
                .headers()
                .get(header::CONTENT_TYPE)
                .and_then(|v| v.to_str().ok()),
            Some("image/gif")
        );
        assert_eq!(state.cached_len(), 0);

        let resp = try_serve_original_with(
            &state,
            &get_req(&format!("ppf-thumb://localhost/{HASH_A}.decoded")),
            &resolve,
            |_| unreachable!(),
            |_| {
                calls.set(calls.get() + 1);
                Ok(JPEG.to_vec())
            },
        )
        .expect("decoded route");
        assert_eq!(resp.status(), StatusCode::OK);
        assert_eq!(calls.get(), 2, "release 后必须重新解码");
    }

    #[test]
    fn decoded_lru_evicts_least_recently_used_beyond_capacity() {
        let state = OriginalState::default();
        let decode = |_| Ok::<Vec<u8>, String>(JPEG.to_vec());
        for hash in [HASH_A, HASH_B, HASH_C, HASH_D] {
            state.decoded(hash, || decode(())).unwrap();
        }
        assert_eq!(state.cached_len(), DECODED_LRU_CAPACITY);
        // 触一下最老的 A，再插 E：应淘汰 B，A 留下。
        state
            .decoded(HASH_A, || unreachable!("A should hit"))
            .unwrap();
        state.decoded(HASH_E, || decode(())).unwrap();
        assert_eq!(state.cached_len(), DECODED_LRU_CAPACITY);
        assert!(state.lru_get(HASH_A).is_some(), "最近用过的 A 必须保留");
        assert!(state.lru_get(HASH_B).is_none(), "最久未用的 B 必须被淘汰");
        assert!(state.lru_get(HASH_C).is_some());
        assert!(state.lru_get(HASH_D).is_some());
        assert!(state.lru_get(HASH_E).is_some());
    }

    #[test]
    fn confine_rejects_escape_directory_and_symlink() {
        let outer = tempfile::tempdir().unwrap();
        let lib = outer.path().join("lib");
        let outside = outer.path().join("outside");
        std::fs::create_dir_all(lib.join("originals/d")).unwrap();
        std::fs::create_dir_all(&outside).unwrap();
        let inside = lib.join("originals/d/a.jpg");
        std::fs::write(&inside, JPEG).unwrap();
        let secret = outside.join("secret.jpg");
        std::fs::write(&secret, JPEG).unwrap();

        // 正常文件通过（返回 canonical 路径）。
        let ok = confine_to_library(&lib, &inside).unwrap();
        assert_eq!(ok, inside.canonicalize().unwrap());

        // 越界。/.. 与目录都必须拒绝。
        assert!(confine_to_library(&lib, &secret).is_err());
        assert!(confine_to_library(&lib, &lib.join("../outside/secret.jpg")).is_err());
        assert!(confine_to_library(&lib, &lib.join("originals/d")).is_err());

        // 文件级软链指向库外（无权限建链的环境跳过，与 thumb 协议测试同口径）。
        let link = lib.join("originals/d/escape.jpg");
        match platform::test_support::file_symlink(&secret, &link) {
            Ok(()) => {
                assert!(
                    confine_to_library(&lib, &link).is_err(),
                    "指向库外的符号链接必须被拒绝"
                );
                let _ = std::fs::remove_file(&link);
            }
            Err(e) => eprintln!("跳过软链子用例（当前环境无创建权限）：{e}"),
        }
    }

    #[test]
    fn status_syncs_library_root_and_clears_lru_on_library_change() {
        let state = OriginalState::default();
        assert_eq!(state.library_root(), None);

        state.sync_from_status(&json!({ "library_dir": "/tmp/lib-a" }));
        assert_eq!(state.library_root(), Some(PathBuf::from("/tmp/lib-a")));
        state
            .decoded(HASH_A, || Ok::<Vec<u8>, String>(JPEG.to_vec()))
            .unwrap();
        assert_eq!(state.cached_len(), 1);

        // 换库：旧库内存解码结果作废。
        state.sync_from_status(&json!({ "library_dir": "/tmp/lib-b" }));
        assert_eq!(state.library_root(), Some(PathBuf::from("/tmp/lib-b")));
        assert_eq!(state.cached_len(), 0);

        // 不可用态清空。
        for status in [
            json!({ "library_missing": true, "library_dir": "/tmp/lib-b" }),
            json!({ "relocating": true, "library_dir": "/tmp/lib-b" }),
            json!({ "unconfigured": true, "library_dir": "/tmp/lib-b" }),
            json!({ "library_dir": "" }),
            json!({}),
        ] {
            state.set_library_root(Some(PathBuf::from("/tmp/lib-b")));
            state.sync_from_status(&status);
            assert_eq!(state.library_root(), None, "{status}");
        }
    }

    #[test]
    fn non_original_paths_fall_through_to_thumb_and_bad_requests_404() {
        let state = OriginalState::default();
        let thumb = format!("{HASH_A}.1440.jpg");
        assert!(
            try_serve_original(&state, &get_req(&format!("ppf-thumb://localhost/{thumb}")))
                .is_none()
        );
        assert!(
            try_serve_original(&state, &get_req("ppf-thumb://localhost/index.sqlite")).is_none()
        );

        let lib = library_with(&[("originals/d/a.jpg", JPEG)]);
        let state = state_for(lib.path());
        for uri in [
            format!("ppf-thumb://localhost/{HASH_A}.original?x=1"),
            format!("ppf-thumb://evil.example/{HASH_A}.original"),
        ] {
            let resp = try_serve_original(&state, &get_req(&uri)).expect("reserved route");
            assert_eq!(resp.status(), StatusCode::NOT_FOUND, "{uri}");
        }
        // 非法 hash 不算本通道的保留名（语法就不成立），原样交回缩略图 → 404。
        for uri in [
            format!(
                "ppf-thumb://localhost/{}.original",
                HASH_A.to_ascii_uppercase()
            ),
            format!("ppf-thumb://localhost/{}.original", &HASH_A[..63]),
        ] {
            assert!(
                try_serve_original(&state, &get_req(&uri)).is_none(),
                "{uri}"
            );
        }
        let post = Request::builder()
            .method(Method::POST)
            .uri(format!("ppf-thumb://localhost/{HASH_A}.original"))
            .body(Vec::new())
            .unwrap();
        assert_eq!(
            try_serve_original(&state, &post)
                .expect("reserved route")
                .status(),
            StatusCode::NOT_FOUND
        );
        // 库根未就绪：原图一律 404（不泄露路径）。
        let unready = OriginalState::default();
        let resp = try_serve_original_with(
            &unready,
            &get_req(&format!("ppf-thumb://localhost/{HASH_A}.original")),
            |_| Ok(PathBuf::from("/nowhere")),
            |_| unreachable!(),
            |_| unreachable!(),
        )
        .expect("reserved route");
        assert_eq!(resp.status(), StatusCode::NOT_FOUND);
    }
}
