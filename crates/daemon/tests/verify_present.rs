//! PR-1 (#1732) acceptance: 桌面端实盘 `stat` 验真控制面接口 `asset.verify_present`.
//!
//! 覆盖技术方案 2026-12-10-013-m3-safe-cleanup.md 的 INV-1 / INV-2 / INV-3：
//! - INV-1：磁盘原文件被删 / 截断 / 换成目录 / 路径越界（`..`、绝对路径、库外软链）时，
//!   即使 SQLite `asset` 行还在（未对账），一律归 `missing`。
//! - INV-2：库内移动文件、`rel_path` 落库前 fail-closed 归 `missing`；对账更新
//!   `rel_path`（或 `asset_source` 多路径兜底存活）后归 `verified`。
//! - INV-3：`.ppf/library-id` 缺失、换库 `relocating` ⇒ `library_unavailable`；
//!   超批 / 非法 hash ⇒ `bad_request`；router 端到端透传而非吞成 `not_found`；
//!   viewer ⇒ `role_forbidden`；帧上限映射；去重后严格互斥完备。
//!
//! 反证：临时去掉 `stat_confined` 的 `is_file() && len == expected` 核对，INV-1 变红；
//! 临时去掉 `library_ready_for_verification` 里的 library-id 检查，INV-3 变红。

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use daemon::query::QueryError;
use daemon::{QueryEngine, Router};
use proto::{
    methods, AssetVerifyPresentReply, AssetVerifyPresentRequest, Reason, Req, Resp,
    VERIFY_PRESENT_BATCH_MAX,
};
use storage::{Asset, AssetSource, Db, Pairing, Role};
use transport::{Blobs, IrohTransport, Transport, TransportConfig};

const ALPNS: &[&str] = &[transport::ALPN_CTRL, transport::ALPN_BLOBS];

async fn endpoint() -> IrohTransport {
    IrohTransport::bind(TransportConfig::loopback(
        ALPNS.iter().map(|s| s.to_string()).collect(),
    ))
    .await
    .unwrap()
}

fn hex32(hash: &[u8; 32]) -> String {
    hash.iter().map(|b| format!("{b:02x}")).collect()
}

/// 一个已建好库标记（可选 `library-id`）的 QueryEngine 夹具。
struct Engine {
    _dir: tempfile::TempDir,
    root: PathBuf,
    db: Db,
    query: QueryEngine,
    _tp: IrohTransport,
}

impl Engine {
    async fn new(with_library_id: bool, relocating: bool) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("library");
        fs::create_dir_all(root.join(".ppf")).unwrap();
        fs::create_dir_all(root.join("originals")).unwrap();
        if with_library_id {
            fs::write(
                root.join(".ppf/library-id"),
                b"0123456789abcdef0123456789abcdef",
            )
            .unwrap();
        }
        let db = Db::open_in_memory().await.unwrap();
        let tp = endpoint().await;
        let blobs = Arc::new(Blobs::open(&tp, &dir.path().join("blobs")).await.unwrap());
        let query =
            QueryEngine::new(db.clone(), blobs, &root).with_relocating_probe(move || relocating);
        Self {
            _dir: dir,
            root,
            db,
            query,
            _tp: tp,
        }
    }

    /// 在库内写一个文件并登记 `asset` 行（与入库后的索引状态一致）。
    async fn seed(&self, name: &str, content: &[u8]) -> ([u8; 32], String) {
        let rel = format!("originals/{name}");
        let abs = self.root.join(&rel);
        fs::create_dir_all(abs.parent().unwrap()).unwrap();
        fs::write(&abs, content).unwrap();
        let hash = *blake3::hash(content).as_bytes();
        self.insert_row(&hash, &rel, content.len() as i64).await;
        (hash, rel)
    }

    /// 只登记索引行，不写文件（用于越界 / 无文件等反证场景）。
    async fn insert_row(&self, hash: &[u8; 32], rel: &str, bytes: i64) {
        self.db
            .insert_asset(&Asset {
                hash: hash.to_vec(),
                rel_path: rel.into(),
                media_type: "image/jpeg".into(),
                bytes,
                taken_at: Some(1),
                width: None,
                height: None,
                src_device: vec![9u8; 32],
                added_at: 1,
                thumb_state: 1,
                duration_ms: None,
                thumbhash: None,
                meta_state: 0,
            })
            .await
            .unwrap();
    }

    async fn verify(&self, hashes: Vec<String>) -> Result<AssetVerifyPresentReply, QueryError> {
        self.query
            .verify_present(&AssetVerifyPresentRequest { hashes })
            .await
    }
}

// ── INV-1 ────────────────────────────────────────────

#[tokio::test]
async fn inv1_deleted_truncated_directory_and_escaped_files_are_all_missing() {
    let e = Engine::new(true, false).await;

    // 1) 原文件被物理删除，SQLite 行还在（不跑 Reconcile）。
    let deleted_content = b"original-photo-bytes-deleted";
    let (deleted, deleted_rel) = e.seed("deleted.jpg", deleted_content).await;
    fs::remove_file(e.root.join(&deleted_rel)).unwrap();

    // 2) 原文件被截断，字节数与 asset.bytes 不符。
    let truncated_content = b"original-photo-bytes-truncated";
    let (truncated, truncated_rel) = e.seed("truncated.jpg", truncated_content).await;
    fs::write(
        e.root.join(&truncated_rel),
        &truncated_content[..truncated_content.len() - 1],
    )
    .unwrap();

    // 3) 原文件被换成目录。
    let replaced_content = b"original-photo-bytes-replaced";
    let (replaced, replaced_rel) = e.seed("replaced.jpg", replaced_content).await;
    fs::remove_file(e.root.join(&replaced_rel)).unwrap();
    fs::create_dir(e.root.join(&replaced_rel)).unwrap();

    // 4) `rel_path` 用 `..` 越界，且库外文件大小与索引一致。
    let outside_content = b"outside-the-library";
    let outside = e.root.parent().unwrap().join("outside.jpg");
    fs::write(&outside, outside_content).unwrap();
    let escaped = [0xE1u8; 32];
    e.insert_row(&escaped, "../outside.jpg", outside_content.len() as i64)
        .await;

    // 5) `rel_path` 是绝对路径。
    let absolute = [0xE2u8; 32];
    e.insert_row(
        &absolute,
        outside.to_str().unwrap(),
        outside_content.len() as i64,
    )
    .await;

    let reply = e
        .verify(vec![
            hex32(&deleted),
            hex32(&truncated),
            hex32(&replaced),
            hex32(&escaped),
            hex32(&absolute),
        ])
        .await
        .unwrap();
    assert!(
        reply.verified.is_empty(),
        "磁盘上没有完整副本时一个都不能放行：{:?}",
        reply.verified
    );
    assert_eq!(reply.missing.len(), 5);
}

#[cfg(unix)]
#[tokio::test]
async fn inv1_symlink_escape_is_missing() {
    use std::os::unix::fs::symlink;

    let e = Engine::new(true, false).await;
    let content = b"outside-via-symlink";
    let outside = e.root.parent().unwrap().join("link-target.jpg");
    fs::write(&outside, content).unwrap();
    let hash = *blake3::hash(content).as_bytes();
    let rel = "originals/escape.jpg";
    symlink(&outside, e.root.join(rel)).unwrap();
    e.insert_row(&hash, rel, content.len() as i64).await;

    let reply = e.verify(vec![hex32(&hash)]).await.unwrap();
    assert!(reply.verified.is_empty(), "库外软链必须归 missing");
    assert_eq!(reply.missing, vec![hex32(&hash)]);
}

#[cfg(windows)]
#[tokio::test]
async fn inv1_symlink_escape_is_missing() {
    let e = Engine::new(true, false).await;
    let content = b"outside-via-symlink";
    let outside = e.root.parent().unwrap().join("link-target.jpg");
    fs::write(&outside, content).unwrap();
    let hash = *blake3::hash(content).as_bytes();
    let rel = "originals/escape.jpg";
    // 普通用户未开开发者模式时创建符号链接会被系统拒绝；此时跳过该子用例
    // （`..` / 绝对路径越界已由上面的跨平台用例覆盖）。
    if std::os::windows::fs::symlink_file(&outside, e.root.join(rel)).is_err() {
        return;
    }
    e.insert_row(&hash, rel, content.len() as i64).await;

    let reply = e.verify(vec![hex32(&hash)]).await.unwrap();
    assert!(reply.verified.is_empty(), "库外软链必须归 missing");
    assert_eq!(reply.missing, vec![hex32(&hash)]);
}

#[tokio::test]
async fn inv1_unindexed_hash_and_nonpositive_bytes_are_missing() {
    let e = Engine::new(true, false).await;
    let content = b"row-with-zero-bytes";
    let hash = *blake3::hash(content).as_bytes();
    let rel = "originals/zero.jpg";
    fs::write(e.root.join(rel), content).unwrap();
    // 索引记录存在、文件也在，但 `asset.bytes <= 0` 不允许作为放行依据。
    e.insert_row(&hash, rel, 0).await;
    let unknown = [0xEEu8; 32];

    let reply = e.verify(vec![hex32(&hash), hex32(&unknown)]).await.unwrap();
    assert!(reply.verified.is_empty());
    assert_eq!(reply.missing, vec![hex32(&hash), hex32(&unknown)]);
}

// ── INV-2 ────────────────────────────────────────────

#[tokio::test]
async fn inv2_in_library_move_needs_reconcile_or_a_surviving_source_path() {
    let e = Engine::new(true, false).await;
    let content = b"moved-photo-bytes";

    // 主路径场景：移动文件，`asset.rel_path` 尚未更新 ⇒ 必须 missing。
    let (moved, old_rel) = e.seed("move-me.jpg", content).await;
    let new_rel = "originals/2027/sub/move-me.jpg";
    fs::create_dir_all(e.root.join("originals/2027/sub")).unwrap();
    fs::rename(e.root.join(&old_rel), e.root.join(new_rel)).unwrap();
    let before = e.verify(vec![hex32(&moved)]).await.unwrap();
    assert_eq!(
        before.missing,
        vec![hex32(&moved)],
        "落库前必须 fail-closed"
    );
    assert!(before.verified.is_empty());

    // 对账更新 `asset.rel_path` 后 ⇒ verified。
    e.db.update_asset_rel_path(&moved, new_rel).await.unwrap();
    let after = e.verify(vec![hex32(&moved)]).await.unwrap();
    assert_eq!(after.verified, vec![hex32(&moved)]);
    assert!(after.missing.is_empty());

    // 多路径兜底：主路径仍失效，但 `asset_source` 里另一条已登记路径存活 ⇒ verified。
    let fallback = [0xF1u8; 32];
    let fallback_rel = "originals/fallback.jpg";
    fs::write(e.root.join(fallback_rel), content).unwrap();
    e.insert_row(&fallback, "originals/stale.jpg", content.len() as i64)
        .await;
    e.db.record_source_delivery(&AssetSource {
        hash: fallback.to_vec(),
        rel_path: fallback_rel.into(),
        src_device: vec![9u8; 32],
        file_name: "fallback.jpg".into(),
        source_kind: "library".into(),
        source_album: None,
        added_at: 1,
    })
    .await
    .unwrap();
    let via_fallback = e.verify(vec![hex32(&fallback)]).await.unwrap();
    assert_eq!(via_fallback.verified, vec![hex32(&fallback)]);
    assert!(via_fallback.missing.is_empty());
}

/// 反证：主路径真实存在但触发 `StatOutcome::Refused`（截断 / 换成同名目录）时，
/// 即使 `asset_source` 里另有一条字节数完整、内容正确的存活路径，也绝不允许
/// 走回退放行——必须 `verified` 判空、该 hash 归 `missing`。若把 `Refused` 错误地
/// 继续走回退，这条变红。
#[tokio::test]
async fn inv2_primary_refused_never_falls_back_to_a_surviving_source_path() {
    // A) 主路径被截断：大小不符 ⇒ Refused。
    let e = Engine::new(true, false).await;
    let content = b"truncated-primary-bytes";
    let (hash, rel) = e.seed("primary.jpg", content).await;
    fs::write(e.root.join(&rel), &content[..content.len() - 1]).unwrap();
    let alt_rel = "originals/alt-complete.jpg";
    fs::write(e.root.join(alt_rel), content).unwrap();
    e.db.record_source_delivery(&AssetSource {
        hash: hash.to_vec(),
        rel_path: alt_rel.into(),
        src_device: vec![9u8; 32],
        file_name: "alt-complete.jpg".into(),
        source_kind: "library".into(),
        source_album: None,
        added_at: 1,
    })
    .await
    .unwrap();
    let reply = e.verify(vec![hex32(&hash)]).await.unwrap();
    assert!(
        reply.verified.is_empty(),
        "主路径 Refused 时不能用其他登记路径放行：{:?}",
        reply.verified
    );
    assert_eq!(reply.missing, vec![hex32(&hash)]);

    // B) 主路径被替换为同名目录 ⇒ Refused。
    let content = b"directory-primary-bytes";
    let (hash, rel) = e.seed("dir-primary.jpg", content).await;
    fs::remove_file(e.root.join(&rel)).unwrap();
    fs::create_dir(e.root.join(&rel)).unwrap();
    let alt_rel = "originals/alt2-complete.jpg";
    fs::write(e.root.join(alt_rel), content).unwrap();
    e.db.record_source_delivery(&AssetSource {
        hash: hash.to_vec(),
        rel_path: alt_rel.into(),
        src_device: vec![9u8; 32],
        file_name: "alt2-complete.jpg".into(),
        source_kind: "library".into(),
        source_album: None,
        added_at: 1,
    })
    .await
    .unwrap();
    let reply = e.verify(vec![hex32(&hash)]).await.unwrap();
    assert!(
        reply.verified.is_empty(),
        "主路径是目录时不能用其他登记路径放行：{:?}",
        reply.verified
    );
    assert_eq!(reply.missing, vec![hex32(&hash)]);
}

// ── INV-3 ────────────────────────────────────────────

#[tokio::test]
async fn inv3_library_gate_requires_marker_library_id_and_no_relocation() {
    let content = b"gate-photo";
    let hash = *blake3::hash(content).as_bytes();
    let hex = hex32(&hash);

    // `.ppf/library-id` 缺失：库标记在也不行。
    let no_id = Engine::new(false, false).await;
    no_id.seed("gate.jpg", content).await;
    assert!(matches!(
        no_id.verify(vec![hex.clone()]).await,
        Err(QueryError::LibraryUnavailable)
    ));

    // 换库搬迁中。
    let relocating = Engine::new(true, true).await;
    relocating.seed("gate.jpg", content).await;
    assert!(matches!(
        relocating.verify(vec![hex.clone()]).await,
        Err(QueryError::LibraryUnavailable)
    ));

    // 库标记本身缺失。
    let no_marker = Engine::new(true, false).await;
    no_marker.seed("gate.jpg", content).await;
    fs::remove_dir_all(no_marker.root.join(".ppf")).unwrap();
    assert!(matches!(
        no_marker.verify(vec![hex]).await,
        Err(QueryError::LibraryUnavailable)
    ));
}

/// 反证：`.ppf/library-id` 存在但内容为空 / 非 32 位 hex 时，必须整批
/// `library_unavailable`（`layout::read_library_id` 的格式校验拦住）。
/// 若退回「只要文件可读就算」的判定，这条变红。
#[tokio::test]
async fn inv3_empty_or_corrupt_library_id_is_unavailable() {
    let content = b"gate-photo";
    let hash = *blake3::hash(content).as_bytes();
    for bad in [&b""[..], &b"corrupted-library-id"[..]] {
        let e = Engine::new(true, false).await;
        e.seed("gate.jpg", content).await;
        fs::write(e.root.join(".ppf/library-id"), bad).unwrap();
        assert!(
            matches!(
                e.verify(vec![hex32(&hash)]).await,
                Err(QueryError::LibraryUnavailable)
            ),
            "library-id 内容 {:?} 必须整批拒答",
            String::from_utf8_lossy(bad)
        );
    }
}

#[tokio::test]
async fn inv3_batch_and_hex_inputs_are_strict() {
    let e = Engine::new(true, false).await;

    // 空批：合法，空应答。
    let empty = e.verify(vec![]).await.unwrap();
    assert!(empty.verified.is_empty() && empty.missing.is_empty());

    // 超批（201）：bad_request，整批拒答。
    let over: Vec<String> = (0..=VERIFY_PRESENT_BATCH_MAX)
        .map(|i| format!("{i:064x}"))
        .collect();
    assert_eq!(over.len(), VERIFY_PRESENT_BATCH_MAX + 1);
    assert!(matches!(e.verify(over).await, Err(QueryError::BadRequest)));

    // 恰好 200 条：合法（都不在库里 ⇒ 全 missing），边界不误拒。
    let at_limit: Vec<String> = (0..VERIFY_PRESENT_BATCH_MAX)
        .map(|i| format!("{i:064x}"))
        .collect();
    let reply = e.verify(at_limit).await.unwrap();
    assert_eq!(reply.missing.len(), VERIFY_PRESENT_BATCH_MAX);
    assert!(reply.verified.is_empty());

    // 非法 hex：大写、非 64 位、非 hex 字符、带前缀、空白。
    for bad in [
        "AB".repeat(32),                  // 大写
        "ab".repeat(31),                  // 63 位
        format!("{}a", "ab".repeat(32)),  // 65 位
        format!("{}zz", "ab".repeat(31)), // 非 hex 字符
        format!("0x{}", "ab".repeat(31)), // 前缀
        format!(" {}", "ab".repeat(32)),  // 前导空白
        String::new(),                    // 空串
    ] {
        assert!(
            matches!(
                e.verify(vec![bad.clone()]).await,
                Err(QueryError::BadRequest)
            ),
            "必须拒绝非法 hash: {bad:?}"
        );
    }

    // 批内混入一条非法：整批拒答，不静默跳过。
    assert!(matches!(
        e.verify(vec!["ab".repeat(32), "cd".repeat(31)]).await,
        Err(QueryError::BadRequest)
    ));
}

#[tokio::test]
async fn inv3_dedup_and_partition_are_mutually_exclusive_and_complete() {
    let e = Engine::new(true, false).await;
    let present = b"present-photo";
    let gone = b"deleted-photo";
    let (a, _) = e.seed("present.jpg", present).await;
    let (b, b_rel) = e.seed("gone.jpg", gone).await;
    fs::remove_file(e.root.join(&b_rel)).unwrap();
    let c = [0xC3u8; 32]; // 索引里根本没有

    let input = vec![hex32(&a), hex32(&a), hex32(&b), hex32(&c), hex32(&a)];
    let reply = e.verify(input.clone()).await.unwrap();

    assert_eq!(reply.verified, vec![hex32(&a)]);
    assert_eq!(reply.missing, vec![hex32(&b), hex32(&c)]);

    // verified ∩ missing = ∅
    let overlap: Vec<_> = reply
        .verified
        .iter()
        .filter(|h| reply.missing.contains(h))
        .collect();
    assert!(overlap.is_empty(), "verified 与 missing 必须互斥");
    // verified ∪ missing = unique(hashes)
    let mut union: Vec<String> = reply
        .verified
        .iter()
        .chain(reply.missing.iter())
        .cloned()
        .collect();
    union.sort();
    let mut unique = input;
    unique.sort();
    unique.dedup();
    assert_eq!(union, unique, "两桶必须完备覆盖去重后的输入");
}

// ── Router 端到端：错误码不得被吞成 not_found ─────────

struct Routed {
    daemon_tp: IrohTransport,
    client_tp: IrohTransport,
    _query: QueryEngine,
}

impl Routed {
    async fn call(&self, method: &str, params: serde_json::Value) -> Resp {
        let mut stream = self
            .client_tp
            .connect(self.daemon_tp.node_id(), transport::ALPN_CTRL)
            .await
            .unwrap();
        let req = Req {
            id: format!("req-{method}"),
            method: method.into(),
            params,
            ..Default::default()
        };
        stream
            .send_frame(&proto::codec::encode(&req).unwrap())
            .await
            .unwrap();
        stream.finish().unwrap();
        let frame = stream.recv_frame().await.unwrap().expect("a response");
        proto::codec::decode::<Resp>(&frame).unwrap()
    }
}

async fn routed(root: &Path, db: Db, query: QueryEngine, role: Role) -> Routed {
    let daemon_tp = endpoint().await;
    let router = Router::new(db.clone(), "storage").with_query(query.clone());
    let serve_tp = daemon_tp.clone();
    tokio::spawn(async move { router.serve(&serve_tp).await });

    let client_tp = endpoint().await;
    client_tp.add_peer(daemon_tp.local_addr());
    db.accept_pairing(
        &client_tp.node_id().0,
        "phone",
        &Pairing {
            id: "verify-pairing".into(),
            node_id: client_tp.node_id().0.to_vec(),
            role,
            paired_at: 1,
        },
    )
    .await
    .unwrap();
    let _ = root;
    Routed {
        daemon_tp,
        client_tp,
        _query: query,
    }
}

async fn router_engine(with_library_id: bool) -> (tempfile::TempDir, PathBuf, Db, QueryEngine) {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("library");
    fs::create_dir_all(root.join(".ppf")).unwrap();
    if with_library_id {
        fs::write(
            root.join(".ppf/library-id"),
            b"0123456789abcdef0123456789abcdef",
        )
        .unwrap();
    }
    let db = Db::open_in_memory().await.unwrap();
    let tp = endpoint().await;
    let blobs = Arc::new(Blobs::open(&tp, &dir.path().join("blobs")).await.unwrap());
    let query = QueryEngine::new(db.clone(), blobs, &root);
    (dir, root, db, query)
}

#[tokio::test(flavor = "multi_thread")]
async fn router_passes_library_unavailable_and_bad_request_through() {
    // 库不可用：必须 library_unavailable，而不是 not_found。
    let (_dir, root, db, query) = router_engine(false).await;
    let unavail = routed(&root, db, query, Role::Member).await;
    let resp = unavail
        .call(
            methods::ASSET_VERIFY_PRESENT,
            serde_json::json!({ "hashes": ["ab".repeat(32)] }),
        )
        .await;
    assert!(!resp.ok);
    assert_eq!(
        resp.error.unwrap().reason(),
        &Reason::LibraryUnavailable,
        "LibraryUnavailable 不得被默认分支吞成 NotFound"
    );

    // 入参非法：必须 bad_request，而不是 not_found。
    let (_dir, root, db, query) = router_engine(true).await;
    let bad = routed(&root, db, query, Role::Member).await;
    let resp = bad
        .call(
            methods::ASSET_VERIFY_PRESENT,
            serde_json::json!({ "hashes": ["AB".repeat(32)] }),
        )
        .await;
    assert!(!resp.ok);
    assert_eq!(
        resp.error.unwrap().reason(),
        &Reason::BadRequest,
        "BadRequest 不得被默认分支吞成 NotFound"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn router_denies_viewer_and_advertises_the_capability() {
    let (_dir, root, db, query) = router_engine(true).await;
    let viewer = routed(&root, db, query, Role::Viewer).await;

    let hello = viewer.call("hello", serde_json::json!({})).await;
    assert!(hello.ok);
    let caps = hello.result.unwrap()["capabilities"].clone();
    assert!(
        caps.as_array()
            .unwrap()
            .iter()
            .any(|c| c == proto::capabilities::ASSET_VERIFY_PRESENT_V1),
        "hello 必须广播 asset.verify_present.v1"
    );

    let resp = viewer
        .call(
            methods::ASSET_VERIFY_PRESENT,
            serde_json::json!({ "hashes": ["ab".repeat(32)] }),
        )
        .await;
    assert!(!resp.ok);
    assert_eq!(
        resp.error.unwrap().reason(),
        &Reason::RoleForbidden,
        "viewer 必须在鉴权点被拒"
    );

    // 帧上限映射与 SERVER_CAPABILITIES 常量的直接断言。
    assert_eq!(
        daemon::frame_limits::method_cap(methods::ASSET_VERIFY_PRESENT),
        daemon::frame_limits::PRESENCE_FRAME_MAX
    );
    assert!(
        daemon::router::SERVER_CAPABILITIES.contains(&proto::capabilities::ASSET_VERIFY_PRESENT_V1)
    );
}
