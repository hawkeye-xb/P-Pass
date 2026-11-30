//! #2112：桌面端只读缩略图自定义协议 `ppf-thumb`（ADR：`docs/decisions/2026-11-28-desktop-thumb-protocol.md`）。
//!
//! 职责边界：
//! - 只接受 `GET` 请求，且路径严格匹配 `/<64位小写hex>.<256|1024|1440>.jpg`（单段文件名）。
//! - 根目录仅由后台可信 `status` 响应同步至 [`ThumbDirState`]，不向前端暴露任何写入口或绝对路径。
//! - 逐级拦截符号链接越界，并校验内容非空且以 JPEG 魔数 `FF D8` 开头；命中返回
//!   `200 image/jpeg` + `Cache-Control: public, max-age=31536000, immutable`。
//! - 未就绪、非法路径、越界、软链、缺失、权限拒绝或坏文件统一返回 `404` +
//!   `Cache-Control: no-store`（前端 `onerror` 立即无感降级到有界并发的 `thumb.get` IPC）。

use std::path::{Path, PathBuf};
use std::sync::RwLock;

use serde_json::Value;
use tauri::http::{header, Method, Request, Response, StatusCode};

/// 成功命中的长期不可变缓存头：内容寻址 `(hash, size)` 不变，交由 WebView 原生缓存复用。
pub(crate) const CACHE_CONTROL_IMMUTABLE: &str = "public, max-age=31536000, immutable";
/// 负响应禁缓存：缺失 / 未就绪 / 权限拒绝不得被 WebView 缓存。
pub(crate) const CACHE_CONTROL_NO_STORE: &str = "no-store";

/// 当前已加载库的缩略图目录状态，仅由后台可信 `status` 响应写入。
#[derive(Default)]
pub(crate) struct ThumbDirState(RwLock<Option<PathBuf>>);

impl ThumbDirState {
    pub(crate) fn get(&self) -> Option<PathBuf> {
        self.0.read().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub(crate) fn set(&self, dir: Option<PathBuf>) {
        *self.0.write().unwrap_or_else(|e| e.into_inner()) = dir;
    }

    /// 按后台 `status` 响应刷新当前缩略图目录；无可用库态一律清空为 `None`。
    pub(crate) fn sync_from_status(&self, status: &Value) {
        self.set(extract_thumbs_dir_from_status(status));
    }
}

/// 从 `status` 响应提取可用缩略图目录。
/// `unconfigured` / `library_missing` / `relocating` 一律返回 `None`。
pub(crate) fn extract_thumbs_dir_from_status(status: &Value) -> Option<PathBuf> {
    if status["unconfigured"].as_bool() == Some(true)
        || status["library_missing"].as_bool() == Some(true)
        || status["relocating"].as_bool() == Some(true)
    {
        return None;
    }
    status["thumbs_dir"]
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
}

/// 严格校验单段缩略图文件名：`<64位小写hex>.<256|1024>.jpg`。
/// 任何 `/`、`\`、`..`、`%`、大写 hex、其它尺寸或扩展名一律拒绝。
fn parse_thumb_filename(filename: &str) -> Option<(&str, &str)> {
    if !filename.is_ascii() {
        return None;
    }
    if filename.len() != 64 + 8 && filename.len() != 64 + 9 {
        return None;
    }
    let (hash, suffix) = filename.split_at(64);
    if !hash.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')) {
        return None;
    }
    if !matches!(suffix, ".256.jpg" | ".1024.jpg" | ".1440.jpg") {
        return None;
    }
    Some((hash, filename))
}

fn not_found_response() -> Response<Vec<u8>> {
    Response::builder()
        .status(StatusCode::NOT_FOUND)
        .header(header::CONTENT_TYPE, "text/plain")
        .header(header::CACHE_CONTROL, CACHE_CONTROL_NO_STORE)
        .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff")
        .body(Vec::new())
        .expect("static 404 response")
}

fn ok_jpeg_response(bytes: Vec<u8>) -> Response<Vec<u8>> {
    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "image/jpeg")
        .header(header::CACHE_CONTROL, CACHE_CONTROL_IMMUTABLE)
        .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff")
        .body(bytes)
        .expect("static 200 jpeg response")
}

/// 处理一条 `ppf-thumb` 自定义协议请求（在阻塞线程池中调用）。
pub(crate) fn serve_thumb_request(
    thumbs_dir: Option<&Path>,
    req: &Request<Vec<u8>>,
) -> Response<Vec<u8>> {
    serve_thumb_request_with_reader(thumbs_dir, req, |p| std::fs::read(p))
}

fn serve_thumb_request_with_reader(
    thumbs_dir: Option<&Path>,
    req: &Request<Vec<u8>>,
    read_file: impl FnOnce(&Path) -> std::io::Result<Vec<u8>>,
) -> Response<Vec<u8>> {
    if req.method() != Method::GET {
        return not_found_response();
    }
    let uri = req.uri();
    if uri.port().is_some() || uri.query().is_some() || uri.to_string().contains('#') {
        return not_found_response();
    }
    if !matches!(
        uri.host(),
        None | Some("localhost") | Some("ppf-thumb.localhost")
    ) {
        return not_found_response();
    }
    let Some(filename) = uri.path().strip_prefix('/') else {
        return not_found_response();
    };
    let Some((hash, filename)) = parse_thumb_filename(filename) else {
        return not_found_response();
    };
    let Some(root) = thumbs_dir else {
        return not_found_response();
    };
    let Ok(canon_root) = std::fs::canonicalize(root) else {
        return not_found_response();
    };
    if !canon_root.is_dir() {
        return not_found_response();
    }
    let subdir = root.join(&hash[..2]);
    let Ok(subdir_meta) = std::fs::symlink_metadata(&subdir) else {
        return not_found_response();
    };
    if subdir_meta.file_type().is_symlink() || !subdir_meta.is_dir() {
        return not_found_response();
    }
    let target = subdir.join(filename);
    let Ok(target_meta) = std::fs::symlink_metadata(&target) else {
        return not_found_response();
    };
    if target_meta.file_type().is_symlink() || !target_meta.is_file() {
        return not_found_response();
    }
    let Ok(canon_target) = std::fs::canonicalize(&target) else {
        return not_found_response();
    };
    if !canon_target.starts_with(&canon_root) || !canon_target.is_file() {
        return not_found_response();
    }
    let Ok(bytes) = read_file(&canon_target) else {
        return not_found_response();
    };
    // 校验非空且为 JPEG 魔数 FF D8，防止半截或损坏文件被长期 immutable 缓存。
    if bytes.len() < 2 || bytes[0] != 0xFF || bytes[1] != 0xD8 {
        return not_found_response();
    }
    ok_jpeg_response(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const SAMPLE_HASH: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const SAMPLE_JPEG: &[u8] = &[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0xFF, 0xD9];

    fn get_req(uri: &str) -> Request<Vec<u8>> {
        Request::builder()
            .method(Method::GET)
            .uri(uri)
            .body(Vec::new())
            .expect("valid request")
    }

    fn write_thumb(root: &Path, hash: &str, size: u32, bytes: &[u8]) -> PathBuf {
        let dir = root.join(&hash[..2]);
        std::fs::create_dir_all(&dir).expect("create subdir");
        let file = dir.join(format!("{hash}.{size}.jpg"));
        std::fs::write(&file, bytes).expect("write thumb");
        file
    }

    fn assert_404_no_store(resp: &Response<Vec<u8>>, label: &str) {
        assert_eq!(resp.status(), StatusCode::NOT_FOUND, "{label}");
        assert_eq!(
            resp.headers()
                .get(header::CONTENT_TYPE)
                .and_then(|v| v.to_str().ok()),
            Some("text/plain"),
            "{label}"
        );
        assert_eq!(
            resp.headers()
                .get(header::CACHE_CONTROL)
                .and_then(|v| v.to_str().ok()),
            Some(CACHE_CONTROL_NO_STORE),
            "{label}"
        );
    }

    /// 正常命中返回 200 image/jpeg + immutable 缓存头 + nosniff，
    /// 同时兼容 custom scheme host 与 http localhost host 两种 WebView 形态。
    #[test]
    fn valid_thumb_requests_return_200_jpeg_with_immutable_headers() {
        let dir = tempfile::tempdir().unwrap();
        write_thumb(dir.path(), SAMPLE_HASH, 256, SAMPLE_JPEG);
        write_thumb(dir.path(), SAMPLE_HASH, 1024, SAMPLE_JPEG);
        write_thumb(dir.path(), SAMPLE_HASH, 1440, SAMPLE_JPEG);

        for uri in [
            format!("ppf-thumb://localhost/{SAMPLE_HASH}.256.jpg"),
            format!("http://ppf-thumb.localhost/{SAMPLE_HASH}.1024.jpg"),
            format!("ppf-thumb://localhost/{SAMPLE_HASH}.1440.jpg"),
            format!("http://ppf-thumb.localhost/{SAMPLE_HASH}.1440.jpg"),
            format!("/{SAMPLE_HASH}.256.jpg"),
        ] {
            let resp = serve_thumb_request(Some(dir.path()), &get_req(&uri));
            assert_eq!(resp.status(), StatusCode::OK, "{uri}");
            assert_eq!(
                resp.headers()
                    .get(header::CONTENT_TYPE)
                    .and_then(|v| v.to_str().ok()),
                Some("image/jpeg"),
                "{uri}"
            );
            assert_eq!(
                resp.headers()
                    .get(header::CACHE_CONTROL)
                    .and_then(|v| v.to_str().ok()),
                Some(CACHE_CONTROL_IMMUTABLE),
                "{uri}"
            );
            assert_eq!(
                resp.headers()
                    .get(header::X_CONTENT_TYPE_OPTIONS)
                    .and_then(|v| v.to_str().ok()),
                Some("nosniff"),
                "{uri}"
            );
            assert_eq!(resp.body().as_slice(), SAMPLE_JPEG, "{uri}");
        }
    }

    /// 路径穿越、非法字符、大写 hex、非法尺寸/扩展名、非 GET、外域/查询串/片段一律 404 no-store。
    #[test]
    fn rejects_invalid_filenames_methods_hosts_and_traversal() {
        let dir = tempfile::tempdir().unwrap();
        write_thumb(dir.path(), SAMPLE_HASH, 256, SAMPLE_JPEG);

        let upper_hash = SAMPLE_HASH.to_ascii_uppercase();
        let short_hash = &SAMPLE_HASH[..63];
        let long_hash = format!("{SAMPLE_HASH}0");

        let bad_uris = [
            format!("ppf-thumb://localhost/../{SAMPLE_HASH}.256.jpg"),
            format!("ppf-thumb://localhost/%2e%2e/{SAMPLE_HASH}.256.jpg"),
            format!("ppf-thumb://localhost/01/{SAMPLE_HASH}.256.jpg"),
            format!("ppf-thumb://localhost/{SAMPLE_HASH}.256.jpg/extra"),
            format!("ppf-thumb://localhost/{upper_hash}.256.jpg"),
            format!("ppf-thumb://localhost/{short_hash}.256.jpg"),
            format!("ppf-thumb://localhost/{long_hash}.256.jpg"),
            format!("ppf-thumb://localhost/{SAMPLE_HASH}.512.jpg"),
            format!("ppf-thumb://localhost/{SAMPLE_HASH}.256.png"),
            format!("ppf-thumb://localhost/{SAMPLE_HASH}.256.jpeg"),
            format!("ppf-thumb://localhost/{SAMPLE_HASH}.256.jpg?v=1"),
            format!("ppf-thumb://localhost/{SAMPLE_HASH}.256.jpg%23frag"),
            format!("ppf-thumb://evil.example/{SAMPLE_HASH}.256.jpg"),
            format!("http://localhost:8080/{SAMPLE_HASH}.256.jpg"),
            "ppf-thumb://localhost/index.sqlite".to_string(),
            "ppf-thumb://localhost/".to_string(),
        ];
        for uri in bad_uris {
            let resp = serve_thumb_request(Some(dir.path()), &get_req(&uri));
            assert_404_no_store(&resp, &uri);
        }

        // 反斜杠无法直接进合法 URI，单独测文件名解析函数。
        assert!(parse_thumb_filename(&format!("01\\{SAMPLE_HASH}.256.jpg")).is_none());
        assert!(parse_thumb_filename(&format!("..\\{SAMPLE_HASH}.256.jpg")).is_none());

        for method in [Method::POST, Method::HEAD, Method::PUT, Method::DELETE] {
            let req = Request::builder()
                .method(method.clone())
                .uri(format!("ppf-thumb://localhost/{SAMPLE_HASH}.256.jpg"))
                .body(Vec::new())
                .unwrap();
            let resp = serve_thumb_request(Some(dir.path()), &req);
            assert_404_no_store(&resp, method.as_str());
        }
    }

    /// 未就绪、目录缺失、文件缺失、空文件、非 FF D8 坏魔数、权限拒绝均返回 404 no-store。
    /// 反证：去掉 FF D8 魔数校验 ⇒ bad-magic 用例变 200，红。
    #[test]
    fn missing_unready_corrupt_and_permission_denied_return_404_no_store() {
        let dir = tempfile::tempdir().unwrap();
        let uri = format!("ppf-thumb://localhost/{SAMPLE_HASH}.256.jpg");

        // 1. thumbs_dir 未就绪（None）
        assert_404_no_store(
            &serve_thumb_request(None, &get_req(&uri)),
            "thumbs_dir=None",
        );

        // 2. thumbs_dir 目录不存在
        let absent = dir.path().join("does-not-exist");
        assert_404_no_store(
            &serve_thumb_request(Some(&absent), &get_req(&uri)),
            "absent root",
        );

        // 3. 文件不存在
        assert_404_no_store(
            &serve_thumb_request(Some(dir.path()), &get_req(&uri)),
            "missing file",
        );

        // 4. 空文件
        write_thumb(dir.path(), SAMPLE_HASH, 256, b"");
        assert_404_no_store(
            &serve_thumb_request(Some(dir.path()), &get_req(&uri)),
            "empty file",
        );

        // 5. 非 JPEG 魔数文件（例如损坏写入 / PNG 头）
        write_thumb(dir.path(), SAMPLE_HASH, 256, b"\x89PNG\r\n\x1a\n");
        assert_404_no_store(
            &serve_thumb_request(Some(dir.path()), &get_req(&uri)),
            "bad jpeg magic",
        );

        // 6. 合法文件但读盘返回 PermissionDenied（模拟服务账户私有目录对普通用户不可读）
        write_thumb(dir.path(), SAMPLE_HASH, 256, SAMPLE_JPEG);
        let resp = serve_thumb_request_with_reader(Some(dir.path()), &get_req(&uri), |_| {
            Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                "permission denied",
            ))
        });
        assert_404_no_store(&resp, "permission denied");
    }

    /// 指向库外文件或目录的符号链接 / junction 必须被拦截并返回 404 no-store。
    #[test]
    fn symlinks_escaping_thumbs_dir_are_rejected() {
        let outer = tempfile::tempdir().unwrap();
        let thumbs = outer.path().join("thumbs");
        let outside = outer.path().join("outside");
        std::fs::create_dir_all(thumbs.join(&SAMPLE_HASH[..2])).unwrap();
        std::fs::create_dir_all(&outside).unwrap();
        let secret = outside.join(format!("{SAMPLE_HASH}.256.jpg"));
        std::fs::write(&secret, SAMPLE_JPEG).unwrap();

        let uri = format!("ppf-thumb://localhost/{SAMPLE_HASH}.256.jpg");

        // 1. 文件级软链指向 thumbs_dir 之外
        let file_link = thumbs
            .join(&SAMPLE_HASH[..2])
            .join(format!("{SAMPLE_HASH}.256.jpg"));
        match platform::test_support::file_symlink(&secret, &file_link) {
            Ok(()) => {
                let resp = serve_thumb_request(Some(&thumbs), &get_req(&uri));
                assert_404_no_store(&resp, "file symlink escape");
                let _ = std::fs::remove_file(&file_link);
            }
            Err(e) => {
                eprintln!("跳过文件软链子用例（当前环境无创建权限）：{e}");
            }
        }

        // 2. 子目录级软链 / junction 指向 thumbs_dir 之外
        let sub_path = thumbs.join(&SAMPLE_HASH[..2]);
        std::fs::remove_dir_all(&sub_path).unwrap();
        for kind in platform::test_support::dir_link_kinds() {
            let _ = std::fs::remove_dir(&sub_path);
            let _ = std::fs::remove_file(&sub_path);
            match kind.make(&outside, &sub_path) {
                Ok(()) => {
                    let resp = serve_thumb_request(Some(&thumbs), &get_req(&uri));
                    assert_404_no_store(&resp, kind.name);
                    let _ = std::fs::remove_dir(&sub_path);
                    let _ = std::fs::remove_file(&sub_path);
                }
                Err(e) if kind.may_need_privilege => {
                    eprintln!("跳过目录链接 {}（需特权）：{e}", kind.name);
                }
                Err(e) => panic!("无法创建目录链接 {}：{e}", kind.name),
            }
        }
    }

    /// `ThumbDirState::sync_from_status` 随正常 status 写入/换库更新，
    /// 遇到无可用库态或空串时立刻清空。
    #[test]
    fn sync_thumb_dir_from_status_tracks_ready_and_clears_unavailable() {
        let state = ThumbDirState::default();
        assert_eq!(state.get(), None);

        state.sync_from_status(&json!({ "thumbs_dir": "/tmp/lib-a/thumbs" }));
        assert_eq!(state.get(), Some(PathBuf::from("/tmp/lib-a/thumbs")));

        // 换库更新
        state.sync_from_status(&json!({ "thumbs_dir": "/tmp/lib-b/thumbs" }));
        assert_eq!(state.get(), Some(PathBuf::from("/tmp/lib-b/thumbs")));

        // 任一不可用状态均清空，即使响应里意外携带 thumbs_dir
        for status in [
            json!({ "unconfigured": true, "thumbs_dir": "/tmp/lib-b/thumbs" }),
            json!({ "library_missing": true, "thumbs_dir": "/tmp/lib-b/thumbs" }),
            json!({ "relocating": true, "thumbs_dir": "/tmp/lib-b/thumbs" }),
            json!({ "thumbs_dir": "" }),
            json!({ "thumbs_dir": "   " }),
            json!({}),
        ] {
            state.set(Some(PathBuf::from("/tmp/lib-b/thumbs")));
            state.sync_from_status(&status);
            assert_eq!(state.get(), None, "{status}");
        }
    }
}
