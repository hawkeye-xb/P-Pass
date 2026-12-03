//! #2265 / #2264：桌面端动图视频原位切片只读协议 `ppf-motion`。
//!
//! 职责边界：
//! - 仅接受 `GET` / `HEAD` 请求；支持 URL 形态：
//!   1. 标准 `convertFileSrc` 路径：`/<64位小写hex>.<offset>.<length>.mp4`
//!   2. 查询串形态：`/<64位小写hex>?offset=<u64>&length=<u64>`（或 `.mp4` 后缀 / `/clip?blob_hash=...&offset=...&length=...`）
//! - 根目录仅由后台可信 `status` 响应同步至 [`MotionLibraryState`]（不可用态立刻清空），
//!   解析 `blob_hash` 后必须在 `library_root` 内完成 `canonicalize` + 逐级无软链边界校验。
//! - 严格校验 `length >= 8`、`offset.checked_add(length) <= file_len`、且物理 `offset` 处包含
//!   ISO BMFF `ftyp` 盒子（`[4..8] == b"ftyp"`），防止把普通 JPEG 或损毁数据当视频喂给播放器。
//! - 原位按 `[offset + rel_start ..= offset + rel_end]` 分块只读流式响应 `200` / `206` / `416`，
//!   绝不向磁盘写出任何临时 `.mp4` 文件或副本（严守 1x 占盘）。

use std::collections::HashMap;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, RwLock};

use serde_json::Value;
use tauri::http::{header, Method, Request, Response, StatusCode, Uri};

/// 成功命中的长期不可变缓存头：内容寻址 `(blob_hash, offset, length)` 不变，交由 WebView 缓存复用。
pub(crate) const CACHE_CONTROL_IMMUTABLE: &str = "public, max-age=31536000, immutable";
/// 负响应禁缓存：缺失 / 未就绪 / 越界 / 坏文件不得被 WebView 缓存。
pub(crate) const CACHE_CONTROL_NO_STORE: &str = "no-store";
/// 分块读取粒度（64 KiB），避免整文件读盘或超大单次缓冲。
pub(crate) const STREAM_CHUNK_BYTES: usize = 64 * 1024;
/// 仅在同一 `library_root` 下缓存已校验的原片路径，避免 `<video>` 多次 Range 请求重复走 IPC。
const MAX_CACHED_PATHS: usize = 256;

#[derive(Default)]
struct MotionStateInner {
    library_root: Option<PathBuf>,
    resolved_paths: HashMap<String, PathBuf>,
}

/// 当前已加载库的根目录与只读资产路径缓存，仅由后台可信 `status` 响应更新。
#[derive(Clone, Default)]
pub(crate) struct MotionLibraryState(Arc<RwLock<MotionStateInner>>);

impl MotionLibraryState {
    pub(crate) fn library_root(&self) -> Option<PathBuf> {
        self.0
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .library_root
            .clone()
    }

    pub(crate) fn set(&self, root: Option<PathBuf>) {
        let mut inner = self.0.write().unwrap_or_else(|e| e.into_inner());
        if inner.library_root != root {
            inner.library_root = root;
            inner.resolved_paths.clear();
        }
    }

    /// 按后台 `status` 响应刷新当前库根目录；不可用态一律清空根目录与路径缓存。
    pub(crate) fn sync_from_status(&self, status: &Value) {
        self.set(extract_library_dir_from_status(status));
    }

    fn cached_path(&self, library_root: &Path, blob_hash: &str) -> Option<PathBuf> {
        let inner = self.0.read().unwrap_or_else(|e| e.into_inner());
        if inner.library_root.as_deref() != Some(library_root) {
            return None;
        }
        inner.resolved_paths.get(blob_hash).cloned()
    }

    fn remember_path(&self, library_root: &Path, blob_hash: &str, canon_path: PathBuf) {
        let mut inner = self.0.write().unwrap_or_else(|e| e.into_inner());
        if inner.library_root.as_deref() != Some(library_root) {
            return;
        }
        if inner.resolved_paths.len() >= MAX_CACHED_PATHS
            && !inner.resolved_paths.contains_key(blob_hash)
        {
            inner.resolved_paths.clear();
        }
        inner
            .resolved_paths
            .insert(blob_hash.to_string(), canon_path);
    }

    fn forget_path(&self, blob_hash: &str) {
        let mut inner = self.0.write().unwrap_or_else(|e| e.into_inner());
        inner.resolved_paths.remove(blob_hash);
    }
}

/// 从 `status` 响应提取可用库根目录。
/// `unconfigured` / `library_missing` / `relocating` 一律返回 `None`。
pub(crate) fn extract_library_dir_from_status(status: &Value) -> Option<PathBuf> {
    if status["unconfigured"].as_bool() == Some(true)
        || status["library_missing"].as_bool() == Some(true)
        || status["relocating"].as_bool() == Some(true)
    {
        return None;
    }
    status["library_dir"]
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct MotionRequestParams {
    pub(crate) blob_hash: String,
    pub(crate) offset: u64,
    pub(crate) length: u64,
}

fn is_valid_hash_hex(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn parse_canonical_u64(s: &str) -> Option<u64> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    if s.len() > 1 && s.starts_with('0') {
        return None;
    }
    s.parse::<u64>().ok()
}

fn parse_motion_uri(uri: &Uri) -> Result<MotionRequestParams, StatusCode> {
    if uri.port().is_some() || uri.to_string().contains('#') {
        return Err(StatusCode::BAD_REQUEST);
    }
    if !matches!(
        uri.host(),
        None | Some("localhost") | Some("ppf-motion.localhost")
    ) {
        return Err(StatusCode::FORBIDDEN);
    }
    let raw_path = uri.path();
    if !raw_path.is_ascii()
        || raw_path.contains('%')
        || raw_path.contains('\\')
        || raw_path.contains("..")
    {
        return Err(StatusCode::FORBIDDEN);
    }
    let segment = raw_path.strip_prefix('/').ok_or(StatusCode::BAD_REQUEST)?;
    if segment.is_empty() || segment.contains('/') {
        return Err(StatusCode::FORBIDDEN);
    }

    let params = match uri.query() {
        None => {
            // 形态 1：<64位小写hex>.<offset>.<length>.mp4
            let mut parts = segment.split('.');
            let hash = parts.next().ok_or(StatusCode::BAD_REQUEST)?;
            let offset_s = parts.next().ok_or(StatusCode::BAD_REQUEST)?;
            let length_s = parts.next().ok_or(StatusCode::BAD_REQUEST)?;
            let ext = parts.next().ok_or(StatusCode::BAD_REQUEST)?;
            if parts.next().is_some() || ext != "mp4" || !is_valid_hash_hex(hash) {
                return Err(StatusCode::BAD_REQUEST);
            }
            let offset = parse_canonical_u64(offset_s).ok_or(StatusCode::BAD_REQUEST)?;
            let length = parse_canonical_u64(length_s).ok_or(StatusCode::BAD_REQUEST)?;
            MotionRequestParams {
                blob_hash: hash.to_string(),
                offset,
                length,
            }
        }
        Some(query) => {
            if !query.is_ascii() || query.contains('%') || query.contains("..") {
                return Err(StatusCode::BAD_REQUEST);
            }
            let mut blob_hash: Option<String> = None;
            let mut offset: Option<u64> = None;
            let mut length: Option<u64> = None;
            if segment != "clip" {
                let candidate = segment.strip_suffix(".mp4").unwrap_or(segment);
                if !is_valid_hash_hex(candidate) {
                    return Err(StatusCode::BAD_REQUEST);
                }
                blob_hash = Some(candidate.to_string());
            }
            for pair in query.split('&') {
                let (k, v) = pair.split_once('=').ok_or(StatusCode::BAD_REQUEST)?;
                match k {
                    "blob_hash" if blob_hash.is_none() && is_valid_hash_hex(v) => {
                        blob_hash = Some(v.to_string());
                    }
                    "offset" if offset.is_none() => {
                        offset = Some(parse_canonical_u64(v).ok_or(StatusCode::BAD_REQUEST)?);
                    }
                    "length" if length.is_none() => {
                        length = Some(parse_canonical_u64(v).ok_or(StatusCode::BAD_REQUEST)?);
                    }
                    _ => return Err(StatusCode::BAD_REQUEST),
                }
            }
            MotionRequestParams {
                blob_hash: blob_hash.ok_or(StatusCode::BAD_REQUEST)?,
                offset: offset.ok_or(StatusCode::BAD_REQUEST)?,
                length: length.ok_or(StatusCode::BAD_REQUEST)?,
            }
        }
    };

    if params.length < 8 || params.offset.checked_add(params.length).is_none() {
        return Err(StatusCode::BAD_REQUEST);
    }
    Ok(params)
}

/// 严格校验目标路径必须位于 `library_root` 之内且全程无符号链接逃逸。
fn confine_motion_source(library_root: &Path, candidate: &Path) -> Result<PathBuf, StatusCode> {
    if candidate
        .components()
        .any(|c| matches!(c, Component::ParentDir))
    {
        return Err(StatusCode::FORBIDDEN);
    }
    let canon_root = std::fs::canonicalize(library_root).map_err(|_| StatusCode::NOT_FOUND)?;
    if !canon_root.is_dir() {
        return Err(StatusCode::NOT_FOUND);
    }
    let meta = std::fs::symlink_metadata(candidate).map_err(|e| {
        if e.kind() == std::io::ErrorKind::NotFound {
            StatusCode::NOT_FOUND
        } else {
            StatusCode::FORBIDDEN
        }
    })?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(StatusCode::FORBIDDEN);
    }
    let canon_target = std::fs::canonicalize(candidate).map_err(|e| {
        if e.kind() == std::io::ErrorKind::NotFound {
            StatusCode::NOT_FOUND
        } else {
            StatusCode::FORBIDDEN
        }
    })?;
    if !canon_target.starts_with(&canon_root) || !canon_target.is_file() {
        return Err(StatusCode::FORBIDDEN);
    }
    let rel = candidate
        .strip_prefix(&canon_root)
        .or_else(|_| candidate.strip_prefix(library_root))
        .map_err(|_| StatusCode::FORBIDDEN)?;
    let mut cur = canon_root;
    for comp in rel.components() {
        match comp {
            Component::Normal(part) => {
                cur.push(part);
                let step_meta =
                    std::fs::symlink_metadata(&cur).map_err(|_| StatusCode::FORBIDDEN)?;
                if step_meta.file_type().is_symlink() {
                    return Err(StatusCode::FORBIDDEN);
                }
            }
            Component::CurDir => {}
            _ => return Err(StatusCode::FORBIDDEN),
        }
    }
    Ok(canon_target)
}

/// 解析单个 HTTP `Range: bytes=...` 请求头，映射到视频切片内闭区间 `[rel_start, rel_end]`。
/// 支持 `bytes=start-end`、`bytes=start-` 与 `bytes=-suffix`；越界或非法返回 `416`。
fn parse_http_range(raw: &str, total_len: u64) -> Result<(u64, u64), StatusCode> {
    if total_len == 0 {
        return Err(StatusCode::RANGE_NOT_SATISFIABLE);
    }
    let trimmed = raw.trim();
    let Some((unit, spec)) = trimmed.split_once('=') else {
        return Err(StatusCode::RANGE_NOT_SATISFIABLE);
    };
    if !unit.trim().eq_ignore_ascii_case("bytes") {
        return Err(StatusCode::RANGE_NOT_SATISFIABLE);
    }
    let spec = spec.trim();
    if spec.is_empty() || spec.contains(',') {
        return Err(StatusCode::RANGE_NOT_SATISFIABLE);
    }
    let Some((start_s, end_s)) = spec.split_once('-') else {
        return Err(StatusCode::RANGE_NOT_SATISFIABLE);
    };
    let start_s = start_s.trim();
    let end_s = end_s.trim();

    if start_s.is_empty() {
        // 后缀范围：bytes=-<suffix>
        if end_s.is_empty() || !end_s.bytes().all(|b| b.is_ascii_digit()) {
            return Err(StatusCode::RANGE_NOT_SATISFIABLE);
        }
        let suffix = end_s
            .parse::<u64>()
            .map_err(|_| StatusCode::RANGE_NOT_SATISFIABLE)?;
        if suffix == 0 {
            return Err(StatusCode::RANGE_NOT_SATISFIABLE);
        }
        let rel_start = total_len.saturating_sub(suffix);
        return Ok((rel_start, total_len - 1));
    }

    if !start_s.bytes().all(|b| b.is_ascii_digit()) {
        return Err(StatusCode::RANGE_NOT_SATISFIABLE);
    }
    let rel_start = start_s
        .parse::<u64>()
        .map_err(|_| StatusCode::RANGE_NOT_SATISFIABLE)?;
    if rel_start >= total_len {
        return Err(StatusCode::RANGE_NOT_SATISFIABLE);
    }

    if end_s.is_empty() {
        return Ok((rel_start, total_len - 1));
    }

    if !end_s.bytes().all(|b| b.is_ascii_digit()) {
        return Err(StatusCode::RANGE_NOT_SATISFIABLE);
    }
    let raw_end = end_s
        .parse::<u64>()
        .map_err(|_| StatusCode::RANGE_NOT_SATISFIABLE)?;
    if rel_start > raw_end {
        return Err(StatusCode::RANGE_NOT_SATISFIABLE);
    }
    let rel_end = raw_end.min(total_len - 1);
    Ok((rel_start, rel_end))
}

/// 在文件物理区间 `[phys_start, phys_start + byte_len)` 内按 64 KiB 分块只读。
fn read_exact_slice_chunked(
    file: &mut std::fs::File,
    phys_start: u64,
    byte_len: u64,
) -> std::io::Result<Vec<u8>> {
    let total = usize::try_from(byte_len)
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "slice too large"))?;
    file.seek(SeekFrom::Start(phys_start))?;
    let mut out = Vec::with_capacity(total.min(STREAM_CHUNK_BYTES));
    let mut remaining = total;
    let mut buf = [0u8; STREAM_CHUNK_BYTES];
    while remaining > 0 {
        let to_read = remaining.min(buf.len());
        let n = file.read(&mut buf[..to_read])?;
        if n == 0 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::UnexpectedEof,
                "unexpected eof while reading motion slice",
            ));
        }
        out.extend_from_slice(&buf[..n]);
        remaining -= n;
    }
    Ok(out)
}

fn error_response(status: StatusCode) -> Response<Vec<u8>> {
    let mut builder = Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, "text/plain")
        .header(header::CACHE_CONTROL, CACHE_CONTROL_NO_STORE)
        .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff");
    if status == StatusCode::METHOD_NOT_ALLOWED {
        builder = builder.header(header::ALLOW, "GET, HEAD");
    }
    builder.body(Vec::new()).expect("static error response")
}

fn range_not_satisfiable_response(total_len: u64) -> Response<Vec<u8>> {
    Response::builder()
        .status(StatusCode::RANGE_NOT_SATISFIABLE)
        .header(header::CONTENT_RANGE, format!("bytes */{total_len}"))
        .header(header::ACCEPT_RANGES, "bytes")
        .header(header::CACHE_CONTROL, CACHE_CONTROL_NO_STORE)
        .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff")
        .body(Vec::new())
        .expect("static 416 response")
}

fn video_response(
    status: StatusCode,
    total_len: u64,
    range: Option<(u64, u64)>,
    body: Vec<u8>,
) -> Response<Vec<u8>> {
    let content_len = match range {
        Some((s, e)) => e - s + 1,
        None => total_len,
    };
    let mut builder = Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, "video/mp4")
        .header(header::ACCEPT_RANGES, "bytes")
        .header(header::CONTENT_LENGTH, content_len.to_string())
        .header(header::CACHE_CONTROL, CACHE_CONTROL_IMMUTABLE)
        .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff");
    if let Some((s, e)) = range {
        builder = builder.header(header::CONTENT_RANGE, format!("bytes {s}-{e}/{total_len}"));
    }
    builder.body(body).expect("static video response")
}

/// 处理一条 `ppf-motion` 自定义协议请求（在阻塞线程池中调用）。
pub(crate) fn serve_motion_request(
    state: &MotionLibraryState,
    req: &Request<Vec<u8>>,
) -> Response<Vec<u8>> {
    serve_motion_request_with_resolver(state, req, |hash| crate::resolve_asset_file(hash, false))
}

fn serve_motion_request_with_resolver(
    state: &MotionLibraryState,
    req: &Request<Vec<u8>>,
    resolve_asset_path: impl FnOnce(&str) -> Result<PathBuf, String>,
) -> Response<Vec<u8>> {
    let is_head = match *req.method() {
        Method::GET => false,
        Method::HEAD => true,
        _ => return error_response(StatusCode::METHOD_NOT_ALLOWED),
    };

    let params = match parse_motion_uri(req.uri()) {
        Ok(p) => p,
        Err(code) => return error_response(code),
    };

    let Some(library_root) = state.library_root() else {
        return error_response(StatusCode::NOT_FOUND);
    };

    let canon_target = if let Some(cached) = state.cached_path(&library_root, &params.blob_hash) {
        match confine_motion_source(&library_root, &cached) {
            Ok(path) => path,
            Err(code) => {
                state.forget_path(&params.blob_hash);
                return error_response(code);
            }
        }
    } else {
        let Ok(candidate) = resolve_asset_path(&params.blob_hash) else {
            return error_response(StatusCode::NOT_FOUND);
        };
        let path = match confine_motion_source(&library_root, &candidate) {
            Ok(p) => p,
            Err(code) => return error_response(code),
        };
        state.remember_path(&library_root, &params.blob_hash, path.clone());
        path
    };

    let mut file = match std::fs::File::open(&canon_target) {
        Ok(f) => f,
        Err(e) => {
            let status = if e.kind() == std::io::ErrorKind::PermissionDenied {
                StatusCode::FORBIDDEN
            } else {
                StatusCode::NOT_FOUND
            };
            return error_response(status);
        }
    };

    let Ok(meta) = file.metadata() else {
        return error_response(StatusCode::NOT_FOUND);
    };
    let file_len = meta.len();
    let Some(slice_end) = params.offset.checked_add(params.length) else {
        return error_response(StatusCode::BAD_REQUEST);
    };
    if slice_end > file_len {
        return error_response(StatusCode::NOT_FOUND);
    }

    // 校验物理 offset 起始字节确实是 ISO BMFF `ftyp` 盒子（[4..8] == b"ftyp"）。
    let mut ftyp_hdr = [0u8; 8];
    if file.seek(SeekFrom::Start(params.offset)).is_err() || file.read_exact(&mut ftyp_hdr).is_err()
    {
        return error_response(StatusCode::NOT_FOUND);
    }
    if &ftyp_hdr[4..8] != b"ftyp" {
        return error_response(StatusCode::BAD_REQUEST);
    }

    // RFC 9110 §14.2：Range 仅对 GET 生效，HEAD 一律忽略 Range 返回 200 OK + 完整 Content-Length + 空响应体。
    if is_head {
        return video_response(StatusCode::OK, params.length, None, Vec::new());
    }

    if let Some(range_val) = req.headers().get(header::RANGE) {
        let Ok(range_str) = range_val.to_str() else {
            return range_not_satisfiable_response(params.length);
        };
        let Ok((rel_start, rel_end)) = parse_http_range(range_str, params.length) else {
            return range_not_satisfiable_response(params.length);
        };
        let Some(phys_start) = params.offset.checked_add(rel_start) else {
            return error_response(StatusCode::BAD_REQUEST);
        };
        let range_len = rel_end - rel_start + 1;
        let Ok(bytes) = read_exact_slice_chunked(&mut file, phys_start, range_len) else {
            return error_response(StatusCode::NOT_FOUND);
        };
        return video_response(
            StatusCode::PARTIAL_CONTENT,
            params.length,
            Some((rel_start, rel_end)),
            bytes,
        );
    }

    let Ok(bytes) = read_exact_slice_chunked(&mut file, params.offset, params.length) else {
        return error_response(StatusCode::NOT_FOUND);
    };
    video_response(StatusCode::OK, params.length, None, bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::collections::BTreeSet;

    const SAMPLE_HASH: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    fn make_req(method: Method, uri: &str, range: Option<&str>) -> Request<Vec<u8>> {
        let mut builder = Request::builder().method(method).uri(uri);
        if let Some(r) = range {
            builder = builder.header(header::RANGE, r);
        }
        builder.body(Vec::new()).expect("valid request")
    }

    /// 构造「JPEG 前缀 + 确定性伪 MP4（含合法 ftyp 盒 + 跨分块负载）+ 尾部噪声」测试母片。
    fn build_motion_photo_container(jpeg_len: usize, mp4_len: usize, tail_len: usize) -> Vec<u8> {
        assert!(mp4_len >= 24);
        let mut buf = Vec::with_capacity(jpeg_len + mp4_len + tail_len);
        // 1. 伪 JPEG 前缀
        for i in 0..jpeg_len {
            buf.push(match i {
                0 => 0xFF,
                1 => 0xD8,
                _ => ((i * 7 + 3) & 0xFF) as u8,
            });
        }
        // 2. 嵌入式 MP4 切片（偏移 jpeg_len）
        let mut mp4 = Vec::with_capacity(mp4_len);
        mp4.extend_from_slice(&24u32.to_be_bytes());
        mp4.extend_from_slice(b"ftyp");
        mp4.extend_from_slice(b"mp42");
        mp4.extend_from_slice(&0u32.to_be_bytes());
        mp4.extend_from_slice(b"mp42isom");
        for idx in 24..mp4_len {
            mp4.push(((idx * 31 + 17) % 251) as u8);
        }
        buf.extend_from_slice(&mp4);
        // 3. 尾部无关数据
        for i in 0..tail_len {
            buf.push(((i + 0xA0) & 0xFF) as u8);
        }
        buf
    }

    fn snapshot_dir_entries(root: &Path) -> BTreeSet<PathBuf> {
        let mut out = BTreeSet::new();
        let mut stack = vec![root.to_path_buf()];
        while let Some(dir) = stack.pop() {
            if let Ok(rd) = std::fs::read_dir(&dir) {
                for entry in rd.flatten() {
                    let p = entry.path();
                    out.insert(p.clone());
                    if p.is_dir() {
                        stack.push(p);
                    }
                }
            }
        }
        out
    }

    /// 正常 `200` 完整流（GET / HEAD）、`206` 单段 / 尾部 / 跨 64 KiB 分块 Range 精确映射
    /// `[offset + s ..= offset + e]`，并证明全程零临时文件写入（严守 1x 占盘）。
    /// 反证：若把物理读起始偏移改错（例如漏加 `params.offset`）或去掉 `Accept-Ranges` ⇒ 本条红。
    #[test]
    fn streams_full_and_ranged_slices_in_place_without_temp_files() {
        let dir = tempfile::tempdir().unwrap();
        let lib = dir.path().join("library");
        let orig = lib.join("originals");
        std::fs::create_dir_all(&orig).unwrap();
        let file_path = orig.join("MVIMG_001.jpg");

        let offset = 12_345u64;
        // 超过 2 个 STREAM_CHUNK_BYTES（64 KiB），专门覆盖跨分块切片读取。
        let length = (STREAM_CHUNK_BYTES * 2 + 137) as u64;
        let container = build_motion_photo_container(offset as usize, length as usize, 512);
        std::fs::write(&file_path, &container).unwrap();
        let expected_mp4 = &container[offset as usize..(offset + length) as usize];

        let state = MotionLibraryState::default();
        state.sync_from_status(&json!({ "library_dir": lib.to_string_lossy() }));

        let before_entries = snapshot_dir_entries(dir.path());

        let mac_uri = format!("ppf-motion://localhost/{SAMPLE_HASH}.{offset}.{length}.mp4");
        let win_uri = format!("http://ppf-motion.localhost/{SAMPLE_HASH}.{offset}.{length}.mp4");
        let query_uri =
            format!("ppf-motion://localhost/{SAMPLE_HASH}?offset={offset}&length={length}");

        // 1. 无 Range 的 GET（macOS / Windows 形态与 query 形态）→ 200 完整切片，不含 JPEG 前缀与尾部
        for uri in [&mac_uri, &win_uri, &query_uri] {
            let resp = serve_motion_request_with_resolver(
                &state,
                &make_req(Method::GET, uri, None),
                |_| Ok(file_path.clone()),
            );
            assert_eq!(resp.status(), StatusCode::OK, "{uri}");
            assert_eq!(
                resp.headers()
                    .get(header::CONTENT_TYPE)
                    .and_then(|v| v.to_str().ok()),
                Some("video/mp4")
            );
            assert_eq!(
                resp.headers()
                    .get(header::ACCEPT_RANGES)
                    .and_then(|v| v.to_str().ok()),
                Some("bytes")
            );
            assert_eq!(
                resp.headers()
                    .get(header::CONTENT_LENGTH)
                    .and_then(|v| v.to_str().ok()),
                Some(length.to_string().as_str())
            );
            assert_eq!(resp.body().as_slice(), expected_mp4);
        }

        // 2. HEAD 无 Range 与 HEAD 带 Range → 只回响应头，空 body
        let head_full = serve_motion_request_with_resolver(
            &state,
            &make_req(Method::HEAD, &mac_uri, None),
            |_| Ok(file_path.clone()),
        );
        assert_eq!(head_full.status(), StatusCode::OK);
        assert_eq!(
            head_full
                .headers()
                .get(header::CONTENT_LENGTH)
                .and_then(|v| v.to_str().ok()),
            Some(length.to_string().as_str())
        );
        assert!(head_full.body().is_empty());

        let head_range = serve_motion_request_with_resolver(
            &state,
            &make_req(Method::HEAD, &win_uri, Some("bytes=0-15")),
            |_| Ok(file_path.clone()),
        );
        assert_eq!(head_range.status(), StatusCode::OK);
        assert!(head_range.headers().get(header::CONTENT_RANGE).is_none());
        assert_eq!(
            head_range
                .headers()
                .get(header::CONTENT_LENGTH)
                .and_then(|v| v.to_str().ok()),
            Some(length.to_string().as_str())
        );
        assert!(head_range.body().is_empty());

        // 3. 206 单段（头部 probe `bytes=0-7`）
        let probe = serve_motion_request_with_resolver(
            &state,
            &make_req(Method::GET, &mac_uri, Some("bytes=0-7")),
            |_| Ok(file_path.clone()),
        );
        assert_eq!(probe.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(probe.body().as_slice(), &expected_mp4[0..=7]);
        assert_eq!(&probe.body()[4..8], b"ftyp");

        // 4. 206 跨 64 KiB 分块中段（横跨 STREAM_CHUNK_BYTES 边界）
        let cross_s = STREAM_CHUNK_BYTES as u64 - 500;
        let cross_e = STREAM_CHUNK_BYTES as u64 + 900;
        let cross = serve_motion_request_with_resolver(
            &state,
            &make_req(
                Method::GET,
                &win_uri,
                Some(&format!("bytes={cross_s}-{cross_e}")),
            ),
            |_| Ok(file_path.clone()),
        );
        assert_eq!(cross.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(
            cross
                .headers()
                .get(header::CONTENT_RANGE)
                .and_then(|v| v.to_str().ok()),
            Some(format!("bytes {cross_s}-{cross_e}/{length}").as_str())
        );
        assert_eq!(
            cross.body().as_slice(),
            &expected_mp4[cross_s as usize..=cross_e as usize]
        );

        // 5. 206 尾部（open-ended `bytes=start-` 与 suffix `bytes=-N`，绝不泄露出 tail_len 字节）
        let tail_start = length - 128;
        let open_tail = serve_motion_request_with_resolver(
            &state,
            &make_req(Method::GET, &mac_uri, Some(&format!("bytes={tail_start}-"))),
            |_| Ok(file_path.clone()),
        );
        assert_eq!(open_tail.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(
            open_tail
                .headers()
                .get(header::CONTENT_RANGE)
                .and_then(|v| v.to_str().ok()),
            Some(format!("bytes {tail_start}-{}/{length}", length - 1).as_str())
        );
        assert_eq!(
            open_tail.body().as_slice(),
            &expected_mp4[tail_start as usize..]
        );

        let suffix_tail = serve_motion_request_with_resolver(
            &state,
            &make_req(Method::GET, &mac_uri, Some("bytes=-64")),
            |_| Ok(file_path.clone()),
        );
        assert_eq!(suffix_tail.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(
            suffix_tail
                .headers()
                .get(header::CONTENT_RANGE)
                .and_then(|v| v.to_str().ok()),
            Some(format!("bytes {}-{}/{length}", length - 64, length - 1).as_str())
        );
        assert_eq!(
            suffix_tail.body().as_slice(),
            &expected_mp4[(length as usize - 64)..]
        );

        // 6. live_photo（offset == 0）同样支持原位流式播放
        let live_path = orig.join("IMG_LIVE.mov");
        let live_mp4 = &container[offset as usize..(offset + 1024) as usize];
        std::fs::write(&live_path, live_mp4).unwrap();
        let live_hash = "b".repeat(64);
        let live_uri = format!("ppf-motion://localhost/{live_hash}.0.1024.mp4");
        let live_resp = serve_motion_request_with_resolver(
            &state,
            &make_req(Method::GET, &live_uri, Some("bytes=0-31")),
            |_| Ok(live_path.clone()),
        );
        assert_eq!(live_resp.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(live_resp.body().as_slice(), &live_mp4[0..=31]);

        // 7. 零临时文件写入证明：目录结构只包含测试预先建好的母片与 live_path，无任何 .mp4 副本或临时文件
        let after_entries = snapshot_dir_entries(dir.path());
        assert_eq!(
            after_entries,
            before_entries
                .union(&BTreeSet::from([live_path]))
                .cloned()
                .collect()
        );
    }

    /// 校验无 `ftyp` 盒子拒收、越界 Range 返回 `416`、越界切片返回 `400`/`404`。
    /// 反证：去掉 `ftyp` 校验 ⇒ 纯 JPEG 母片会返回 200/206，本条红。
    #[test]
    fn rejects_non_ftyp_slices_and_out_of_bounds_ranges() {
        let dir = tempfile::tempdir().unwrap();
        let lib = dir.path().join("library");
        std::fs::create_dir_all(&lib).unwrap();

        // 纯 JPEG 文件（无 ftyp）
        let pure_jpg = lib.join("still.jpg");
        let mut jpg_bytes = vec![0xFF, 0xD8, 0xFF, 0xE0];
        jpg_bytes.resize(4096, 0x42);
        std::fs::write(&pure_jpg, &jpg_bytes).unwrap();

        let state = MotionLibraryState::default();
        state.sync_from_status(&json!({ "library_dir": lib.to_string_lossy() }));

        let bad_ftyp_uri = format!("ppf-motion://localhost/{SAMPLE_HASH}.100.1024.mp4");
        let resp_ftyp = serve_motion_request_with_resolver(
            &state,
            &make_req(Method::GET, &bad_ftyp_uri, None),
            |_| Ok(pure_jpg.clone()),
        );
        assert_eq!(resp_ftyp.status(), StatusCode::BAD_REQUEST);

        // 合法 ftyp 母片，测越界切片与越界 Range 416（使用独立内容哈希）
        let valid_hash = "c".repeat(64);
        let container = build_motion_photo_container(512, 1024, 0);
        let valid_file = lib.join("motion.jpg");
        std::fs::write(&valid_file, &container).unwrap();

        // offset + length > file_len → 404
        let oob_slice_uri = format!("ppf-motion://localhost/{valid_hash}.512.2048.mp4");
        let resp_oob_slice = serve_motion_request_with_resolver(
            &state,
            &make_req(Method::GET, &oob_slice_uri, None),
            |_| Ok(valid_file.clone()),
        );
        assert_eq!(resp_oob_slice.status(), StatusCode::NOT_FOUND);

        // length == 0 / length < 8 → 400
        for bad_len_uri in [
            format!("ppf-motion://localhost/{valid_hash}.512.0.mp4"),
            format!("ppf-motion://localhost/{valid_hash}.512.4.mp4"),
        ] {
            let resp = serve_motion_request_with_resolver(
                &state,
                &make_req(Method::GET, &bad_len_uri, None),
                |_| Ok(valid_file.clone()),
            );
            assert_eq!(resp.status(), StatusCode::BAD_REQUEST, "{bad_len_uri}");
        }

        // Range 越界（start >= length / start > end / suffix 0 / 非法格式）→ 416
        let ok_uri = format!("ppf-motion://localhost/{valid_hash}.512.1024.mp4");
        for bad_range in [
            "bytes=1024-1030",
            "bytes=5000-",
            "bytes=200-100",
            "bytes=-0",
            "bytes=abc-def",
            "items=0-10",
            "bytes=0-1, 2-3",
        ] {
            let resp = serve_motion_request_with_resolver(
                &state,
                &make_req(Method::GET, &ok_uri, Some(bad_range)),
                |_| Ok(valid_file.clone()),
            );
            assert_eq!(
                resp.status(),
                StatusCode::RANGE_NOT_SATISFIABLE,
                "{bad_range}"
            );
            assert_eq!(
                resp.headers()
                    .get(header::CONTENT_RANGE)
                    .and_then(|v| v.to_str().ok()),
                Some("bytes */1024"),
                "{bad_range}"
            );
        }
    }

    /// 拒绝路径遍历、外域 host、库外真实路径与软链逃逸（403），非 GET/HEAD 返回 405。
    #[test]
    fn rejects_traversal_foreign_hosts_outside_paths_and_symlinks() {
        let outer = tempfile::tempdir().unwrap();
        let lib = outer.path().join("library");
        let outside = outer.path().join("outside");
        std::fs::create_dir_all(lib.join("originals")).unwrap();
        std::fs::create_dir_all(&outside).unwrap();

        let container = build_motion_photo_container(0, 1024, 0);
        let secret = outside.join("secret.mp4");
        std::fs::write(&secret, &container).unwrap();

        let state = MotionLibraryState::default();
        state.sync_from_status(&json!({ "library_dir": lib.to_string_lossy() }));

        let valid_uri = format!("ppf-motion://localhost/{SAMPLE_HASH}.0.1024.mp4");

        // 1. URI 路径穿越 / 外域 / 额外斜杠 / % 编码
        for bad_uri in [
            format!("ppf-motion://localhost/../{SAMPLE_HASH}.0.1024.mp4"),
            format!("ppf-motion://localhost/%2e%2e/{SAMPLE_HASH}.0.1024.mp4"),
            format!("ppf-motion://localhost/originals/{SAMPLE_HASH}.0.1024.mp4"),
            format!("ppf-motion://evil.example/{SAMPLE_HASH}.0.1024.mp4"),
        ] {
            let resp = serve_motion_request_with_resolver(
                &state,
                &make_req(Method::GET, &bad_uri, None),
                |_| Ok(secret.clone()),
            );
            assert_eq!(resp.status(), StatusCode::FORBIDDEN, "{bad_uri}");
        }

        // 2. resolver 返回库外路径或带 `..` 路径 → 403
        for bad_target in [
            secret.clone(),
            lib.join("originals")
                .join("..")
                .join("..")
                .join("outside")
                .join("secret.mp4"),
        ] {
            let resp = serve_motion_request_with_resolver(
                &state,
                &make_req(Method::GET, &valid_uri, None),
                |_| Ok(bad_target.clone()),
            );
            assert_eq!(
                resp.status(),
                StatusCode::FORBIDDEN,
                "{}",
                bad_target.display()
            );
        }

        // 3. 文件级软链指向库外 → 403
        let file_link = lib.join("originals").join("escape.mp4");
        match platform::test_support::file_symlink(&secret, &file_link) {
            Ok(()) => {
                let resp = serve_motion_request_with_resolver(
                    &state,
                    &make_req(Method::GET, &valid_uri, None),
                    |_| Ok(file_link.clone()),
                );
                assert_eq!(resp.status(), StatusCode::FORBIDDEN);
                let _ = std::fs::remove_file(&file_link);
            }
            Err(e) => {
                eprintln!("跳过文件软链子用例（当前环境无创建权限）：{e}");
            }
        }

        // 4. 目录级软链 / junction 指向库外 → 403
        let dir_link = lib.join("originals").join("link_dir");
        for kind in platform::test_support::dir_link_kinds() {
            let _ = std::fs::remove_dir(&dir_link);
            let _ = std::fs::remove_file(&dir_link);
            match kind.make(&outside, &dir_link) {
                Ok(()) => {
                    let target = dir_link.join("secret.mp4");
                    let resp = serve_motion_request_with_resolver(
                        &state,
                        &make_req(Method::GET, &valid_uri, None),
                        |_| Ok(target.clone()),
                    );
                    assert_eq!(resp.status(), StatusCode::FORBIDDEN, "{}", kind.name);
                    let _ = std::fs::remove_dir(&dir_link);
                    let _ = std::fs::remove_file(&dir_link);
                }
                Err(e) if kind.may_need_privilege => {
                    eprintln!("跳过目录链接 {}（需特权）：{e}", kind.name);
                }
                Err(e) => panic!("无法创建目录链接 {}：{e}", kind.name),
            }
        }

        // 5. 非 GET/HEAD 方法 → 405
        for method in [Method::POST, Method::PUT, Method::DELETE] {
            let resp = serve_motion_request_with_resolver(
                &state,
                &make_req(method.clone(), &valid_uri, None),
                |_| Ok(secret.clone()),
            );
            assert_eq!(resp.status(), StatusCode::METHOD_NOT_ALLOWED, "{method}");
        }
    }

    /// `MotionLibraryState::sync_from_status` 在换库或不可用态时立刻清空库根与路径缓存。
    #[test]
    fn sync_library_state_clears_root_and_cache_on_switch_or_unavailable() {
        let state = MotionLibraryState::default();
        assert_eq!(state.library_root(), None);

        let lib_a = PathBuf::from("/tmp/lib-a");
        let lib_b = PathBuf::from("/tmp/lib-b");
        state.sync_from_status(&json!({ "library_dir": "/tmp/lib-a" }));
        assert_eq!(state.library_root(), Some(lib_a.clone()));
        state.remember_path(
            &lib_a,
            SAMPLE_HASH,
            PathBuf::from("/tmp/lib-a/originals/a.jpg"),
        );
        assert!(state.cached_path(&lib_a, SAMPLE_HASH).is_some());

        // 换库清空旧缓存
        state.sync_from_status(&json!({ "library_dir": "/tmp/lib-b" }));
        assert_eq!(state.library_root(), Some(lib_b.clone()));
        assert!(state.cached_path(&lib_a, SAMPLE_HASH).is_none());
        assert!(state.cached_path(&lib_b, SAMPLE_HASH).is_none());

        // 不可用态立刻清空
        for status in [
            json!({ "unconfigured": true, "library_dir": "/tmp/lib-b" }),
            json!({ "library_missing": true, "library_dir": "/tmp/lib-b" }),
            json!({ "relocating": true, "library_dir": "/tmp/lib-b" }),
            json!({ "library_dir": "" }),
            json!({}),
        ] {
            state.sync_from_status(&json!({ "library_dir": "/tmp/lib-b" }));
            state.remember_path(
                &lib_b,
                SAMPLE_HASH,
                PathBuf::from("/tmp/lib-b/originals/b.jpg"),
            );
            state.sync_from_status(&status);
            assert_eq!(state.library_root(), None, "{status}");
            assert!(state.cached_path(&lib_b, SAMPLE_HASH).is_none(), "{status}");
        }
    }

    /// RFC 9110 §14.2：`HEAD` 请求即使携带 `Range` 头也必须忽略之，
    /// 始终返回 `200 OK`、完整切片 `Content-Length`、`Accept-Ranges: bytes` 且响应体为空。
    /// 反证：若把 `is_head` 判断放回 `Range` 解析分支之后 ⇒ `bytes=0-63` 返 `206`、越界 `Range` 返 `416`，本条红。
    #[test]
    fn head_ignores_range_per_rfc_9110() {
        let dir = tempfile::tempdir().unwrap();
        let lib = dir.path().join("library");
        std::fs::create_dir_all(&lib).unwrap();

        let offset = 256u64;
        let length = 2048u64;
        let container = build_motion_photo_container(offset as usize, length as usize, 128);
        let file_path = lib.join("MVIMG_HEAD.jpg");
        std::fs::write(&file_path, &container).unwrap();

        let state = MotionLibraryState::default();
        state.sync_from_status(&json!({ "library_dir": lib.to_string_lossy() }));

        let uri = format!("ppf-motion://localhost/{SAMPLE_HASH}.{offset}.{length}.mp4");
        for range_hdr in ["bytes=0-63", "bytes=999999-"] {
            let resp = serve_motion_request_with_resolver(
                &state,
                &make_req(Method::HEAD, &uri, Some(range_hdr)),
                |_| Ok(file_path.clone()),
            );
            assert_eq!(resp.status(), StatusCode::OK, "{range_hdr}");
            assert!(
                resp.headers().get(header::CONTENT_RANGE).is_none(),
                "{range_hdr}"
            );
            assert_eq!(
                resp.headers()
                    .get(header::ACCEPT_RANGES)
                    .and_then(|v| v.to_str().ok()),
                Some("bytes"),
                "{range_hdr}"
            );
            assert_eq!(
                resp.headers()
                    .get(header::CONTENT_LENGTH)
                    .and_then(|v| v.to_str().ok()),
                Some("2048"),
                "{range_hdr}"
            );
            assert_eq!(
                resp.headers()
                    .get(header::CONTENT_TYPE)
                    .and_then(|v| v.to_str().ok()),
                Some("video/mp4"),
                "{range_hdr}"
            );
            assert!(resp.body().is_empty(), "{range_hdr}");
        }
    }
}
