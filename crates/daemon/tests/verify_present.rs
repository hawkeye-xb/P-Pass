//! #1732 / #2478 acceptance: 跨重启持久可信根底座与 `asset.verify_present` 强绑定控制面契约测试。
//!
//! 覆盖 `docs/decisions/2026-12-26-0142-safe-cleanup-and-durable-dedup.md` 的桌面侧
//! `INV-2478-1`..`INV-2478-3`、`TC-CORE-048`、`TC-CORE-050`、`TC-CORE-051` 与 `T1`：
//! - 跨重启持久物理根锚定：既有库无锚点保守拒绝、`daemon` 停机换入同 `.ppf/library-id`
//!   副本盘再重启必拒、`library.recheck` 不把错盘重授权、换回原盘恢复、受控选库 /
//!   `relocate::complete` 更新锚点后放行；
//! - 单次 RPC 首尾强绑定与中途换盘/换上级目录不混卷、同内容重写 `.ppf/library-id` 拒放；
//! - 统一 `RelocationCoordinator`：活跃搬迁屏障、挪库计划发布/清除与尾部复核交错、
//!   不可读/损坏/目录占位的 `relocation.json` 拒放；
//! - `0/199/200/201` 批界、严格 64 位小写 hex、`verified ∩ missing == ∅`、
//!   省略 `expected_binding` 仍走同一可信路径并回填 `binding`；
//! - 伴随件缺失 / 截断 / 0 字节 / 目录 / 越界软链 / `PermissionDenied` 均判缺失且不靠别名翻案；
//! - Router 端到端：`asset.verify_present.bound.v1` 能力广播、跨短连接（不绑 QUIC 连接 ID）复用
//!   `VerifyBinding`、Viewer `RoleForbidden`、未配对 `NotPaired`、重配失配、正常卸载/退出有界释放根句柄。

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use daemon::ipc::{library_missing_dispatch, IpcClient, MissingFacts};
use daemon::layout::{
    record_library_id, record_trusted_root_anchor, TrustedLibraryRoot, TrustedRootRejection,
};
use daemon::library_location::LibraryLocation;
use daemon::query::{QueryError, VerifyAuthContext, VerifyProbeStage};
use daemon::relocate::{self, RelocationCoordinator, RelocationGuardState};
use daemon::{QueryEngine, Router};
use proto::{
    methods, AssetVerifyPresentReply, AssetVerifyPresentRequest, Reason, Req, Resp, VerifyBinding,
    VERIFY_PRESENT_BATCH_MAX,
};
use storage::{Asset, AssetPair, AssetSource, Db, PairKind, Pairing, Role};
use transport::{Blobs, IrohTransport, NodeId, Transport, TransportConfig};

const ALPNS: &[&str] = &[transport::ALPN_CTRL, transport::ALPN_BLOBS];
const LIB_ID: &str = "0123456789abcdef0123456789abcdef";
const INSTANCE_ID: &str = "fedcba9876543210fedcba9876543210";
const PAIRING_ID: &str = "verify-pairing-1";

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

fn unprivileged_dir_link() -> &'static platform::test_support::DirLinkKind {
    platform::test_support::dir_link_kinds()
        .iter()
        .find(|k| !k.may_need_privilege)
        .expect("每平台至少一种免特权目录链接")
}

/// 跨平台删除目录链接（Unix symlink 用 `remove_file`，Windows junction 用 `remove_dir`）。
fn remove_dir_link(link: &Path) {
    if fs::remove_file(link).is_err() {
        fs::remove_dir(link).unwrap();
    }
}

fn seed_library_dir(root: &Path, lib_id: Option<&str>) {
    fs::create_dir_all(root.join(".ppf")).unwrap();
    fs::create_dir_all(root.join("originals")).unwrap();
    if let Some(id) = lib_id {
        fs::write(root.join(".ppf/library-id"), id.as_bytes()).unwrap();
    }
}

/// 已完成持久物理根锚定、独立挪库协调器与有效配对的 QueryEngine 夹具。
struct Engine {
    _dir: tempfile::TempDir,
    root: PathBuf,
    local_base: PathBuf,
    db: Db,
    coordinator: Arc<RelocationCoordinator>,
    trusted: TrustedLibraryRoot,
    query: QueryEngine,
    auth: VerifyAuthContext,
    _tp: IrohTransport,
}

impl Engine {
    async fn new_anchored() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("library");
        let local_base = dir.path().join("local");
        fs::create_dir_all(&local_base).unwrap();
        seed_library_dir(&root, Some(LIB_ID));
        record_library_id(&local_base, LIB_ID).unwrap();
        record_trusted_root_anchor(&local_base, &root, LIB_ID).unwrap();

        let trusted = TrustedLibraryRoot::open_verified(&root, &local_base, LIB_ID).unwrap();
        Self::from_parts(dir, root, local_base, trusted).await
    }

    async fn from_parts(
        dir: tempfile::TempDir,
        root: PathBuf,
        local_base: PathBuf,
        trusted: TrustedLibraryRoot,
    ) -> Self {
        let db = Db::open_in_memory().await.unwrap();
        let peer = NodeId([0x42u8; 32]);
        db.accept_pairing(
            &peer.0,
            "phone",
            &Pairing {
                id: PAIRING_ID.into(),
                node_id: peer.0.to_vec(),
                role: Role::Member,
                paired_at: 1,
            },
        )
        .await
        .unwrap();

        let tp = endpoint().await;
        let blobs = Arc::new(Blobs::open(&tp, &dir.path().join("blobs")).await.unwrap());
        let coordinator = Arc::new(RelocationCoordinator::new());
        let query = QueryEngine::new(db.clone(), blobs.clone(), &root)
            .with_trusted_root(trusted.clone())
            .with_relocation_guard(&local_base, Arc::clone(&coordinator));
        let auth = VerifyAuthContext {
            peer,
            auth_pairing_id: PAIRING_ID.into(),
            daemon_instance_id: INSTANCE_ID.into(),
        };
        Self {
            _dir: dir,
            root,
            local_base,
            db,
            coordinator,
            trusted,
            query,
            auth,
            _tp: tp,
        }
    }

    async fn seed(&self, name: &str, content: &[u8]) -> ([u8; 32], String) {
        let rel = format!("originals/{name}");
        let abs = self.root.join(&rel);
        fs::create_dir_all(abs.parent().unwrap()).unwrap();
        fs::write(&abs, content).unwrap();
        let hash = *blake3::hash(content).as_bytes();
        self.insert_row(&hash, &rel, content.len() as i64).await;
        (hash, rel)
    }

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
        self.verify_with_binding(hashes, None).await
    }

    async fn verify_with_binding(
        &self,
        hashes: Vec<String>,
        expected_binding: Option<VerifyBinding>,
    ) -> Result<AssetVerifyPresentReply, QueryError> {
        self.query
            .verify_present(
                &self.auth,
                &AssetVerifyPresentRequest {
                    hashes,
                    expected_binding,
                },
            )
            .await
    }
}

// ── TC-CORE-050：实盘 stat、伴随件与 PermissionDenied 不翻案 ────────────

#[tokio::test]
async fn tc_core_050_deleted_truncated_zero_directory_and_escaped_files_are_missing() {
    let e = Engine::new_anchored().await;

    // 1) 原文件被物理删除。
    let (deleted, deleted_rel) = e.seed("deleted.jpg", b"original-photo-bytes-deleted").await;
    fs::remove_file(e.root.join(&deleted_rel)).unwrap();

    // 2) 原文件被截断。
    let truncated_content = b"original-photo-bytes-truncated";
    let (truncated, truncated_rel) = e.seed("truncated.jpg", truncated_content).await;
    fs::write(
        e.root.join(&truncated_rel),
        &truncated_content[..truncated_content.len() - 1],
    )
    .unwrap();

    // 3) 原文件被清零（0 字节）。
    let (zeroed, zeroed_rel) = e.seed("zeroed.jpg", b"original-photo-bytes-zeroed").await;
    fs::write(e.root.join(&zeroed_rel), b"").unwrap();

    // 4) 原文件被换成目录。
    let (replaced, replaced_rel) = e
        .seed("replaced.jpg", b"original-photo-bytes-replaced")
        .await;
    fs::remove_file(e.root.join(&replaced_rel)).unwrap();
    fs::create_dir(e.root.join(&replaced_rel)).unwrap();

    // 5) `rel_path` 用 `..` 越界，且库外文件大小一致。
    let outside_content = b"outside-the-library";
    let outside = e.root.parent().unwrap().join("outside.jpg");
    fs::write(&outside, outside_content).unwrap();
    let escaped = [0xE1u8; 32];
    e.insert_row(&escaped, "../outside.jpg", outside_content.len() as i64)
        .await;

    // 6) `rel_path` 是绝对路径。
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
            hex32(&zeroed),
            hex32(&replaced),
            hex32(&escaped),
            hex32(&absolute),
        ])
        .await
        .unwrap();
    assert!(reply.verified.is_empty());
    assert_eq!(reply.missing.len(), 6);
    assert!(
        reply.binding.is_some(),
        "省略 expected_binding 时也必须经同一可信探测路径返回 binding"
    );
}

#[tokio::test]
async fn tc_core_050_live_photo_companion_defects_and_permission_denied_never_use_alias_fallback() {
    let e = Engine::new_anchored().await;
    let primary_bytes = b"live-photo-primary-heic-bytes";
    let companion_bytes = b"live-photo-companion-mov-bytes";
    let (primary, _) = e.seed("IMG_0001.HEIC", primary_bytes).await;
    let (companion_missing, comp_missing_rel) = e.seed("IMG_0001.MOV", companion_bytes).await;
    fs::remove_file(e.root.join(&comp_missing_rel)).unwrap();

    e.db.upsert_asset_pair(&AssetPair {
        pair_id: "live-pair-1".into(),
        pair_kind: PairKind::LivePhoto,
        primary_hash: primary.to_vec(),
        companion_hash: companion_missing.to_vec(),
        src_device: vec![9u8; 32],
        created_at: 1,
    })
    .await
    .unwrap();

    // 主图在场、伴随视频缺失：伴随视频必须归 missing（手机端双件齐备才允许释放）。
    let reply = e
        .verify(vec![hex32(&primary), hex32(&companion_missing)])
        .await
        .unwrap();
    assert_eq!(reply.verified, vec![hex32(&primary)]);
    assert_eq!(reply.missing, vec![hex32(&companion_missing)]);

    // 主路径截断、换成目录、越界目录链接、越界文件软链、PermissionDenied：
    // 即使 `asset_source` 存在完好别名副本，也绝不允许靠别名翻案！
    let add_surviving_alias = |hash: [u8; 32], alias_name: &str, bytes: &[u8]| {
        let alias_name = alias_name.to_string();
        let rel = format!("originals/{alias_name}");
        fs::write(e.root.join(&rel), bytes).unwrap();
        let db = e.db.clone();
        async move {
            db.record_source_delivery(&AssetSource {
                hash: hash.to_vec(),
                rel_path: rel,
                src_device: vec![9u8; 32],
                file_name: alias_name,
                source_kind: "library".into(),
                source_album: None,
                added_at: 2,
            })
            .await
            .unwrap();
        }
    };

    // A) 截断 + 存活别名
    let trunc_bytes = b"live-photo-companion-trunc-bytes";
    let (trunc_h, trunc_rel) = e.seed("comp-trunc.mov", trunc_bytes).await;
    fs::write(
        e.root.join(&trunc_rel),
        &trunc_bytes[..trunc_bytes.len() - 2],
    )
    .unwrap();
    add_surviving_alias(trunc_h, "alias-trunc.mov", trunc_bytes).await;

    // B) 0 字节 + 存活别名
    let zero_bytes = b"live-photo-companion-zero-bytes";
    let (zero_h, zero_rel) = e.seed("comp-zero.mov", zero_bytes).await;
    fs::write(e.root.join(&zero_rel), b"").unwrap();
    add_surviving_alias(zero_h, "alias-zero.mov", zero_bytes).await;

    // C) 同名目录 + 存活别名
    let dir_bytes = b"live-photo-companion-dir-bytes";
    let (dir_h, dir_rel) = e.seed("comp-dir.mov", dir_bytes).await;
    fs::remove_file(e.root.join(&dir_rel)).unwrap();
    fs::create_dir(e.root.join(&dir_rel)).unwrap();
    add_surviving_alias(dir_h, "alias-dir.mov", dir_bytes).await;

    // D) 越界中间目录链接/junction + 存活别名
    let outside_dir = e.root.parent().unwrap().join("outside-comp");
    fs::create_dir_all(&outside_dir).unwrap();
    fs::write(outside_dir.join("escape.mov"), companion_bytes).unwrap();
    let link_dir = e.root.join("originals/escaped-dir");
    unprivileged_dir_link()
        .make(&outside_dir, &link_dir)
        .unwrap();
    let escaped_dir_h = [0xD4u8; 32];
    e.insert_row(
        &escaped_dir_h,
        "originals/escaped-dir/escape.mov",
        companion_bytes.len() as i64,
    )
    .await;
    add_surviving_alias(escaped_dir_h, "alias-escaped-dir.mov", companion_bytes).await;

    let mut must_be_missing = vec![
        hex32(&trunc_h),
        hex32(&zero_h),
        hex32(&dir_h),
        hex32(&escaped_dir_h),
    ];

    // E) 越界文件符号链接 + 存活别名（有权限建软链时实测）
    let outside_file = outside_dir.join("escape-file.mov");
    fs::write(&outside_file, companion_bytes).unwrap();
    let escaped_file_rel = "originals/escape-file.mov";
    match platform::test_support::file_symlink(&outside_file, &e.root.join(escaped_file_rel)) {
        Ok(()) => {
            let h = [0xD5u8; 32];
            e.insert_row(&h, escaped_file_rel, companion_bytes.len() as i64)
                .await;
            add_surviving_alias(h, "alias-escaped-file.mov", companion_bytes).await;
            must_be_missing.push(hex32(&h));
        }
        Err(err) if err.kind() == std::io::ErrorKind::PermissionDenied => {
            eprintln!("跳过文件符号链接子断言：缺少权限（{err}）");
        }
        Err(err) => panic!("建文件符号链接失败：{err}"),
    }

    // F) PermissionDenied + 存活别名
    let denied_bytes = b"live-photo-companion-denied-bytes";
    let (denied_h, denied_rel) = e.seed("comp-denied.mov", denied_bytes).await;
    add_surviving_alias(denied_h, "alias-denied.mov", denied_bytes).await;
    let denied_abs = e.root.join(&denied_rel);
    let _deny_guard = platform::test_support::deny_file_read(&denied_abs).unwrap();
    if fs::File::open(&denied_abs).is_err() {
        must_be_missing.push(hex32(&denied_h));
    } else {
        eprintln!("跳过 PermissionDenied 子断言：当前特权用户绕过了读拒绝");
    }

    let reply = e.verify(must_be_missing.clone()).await.unwrap();
    assert!(
        reply.verified.is_empty(),
        "主路径 Refused/PermissionDenied 绝不能靠 asset_source 别名翻案：{:?}",
        reply.verified
    );
    assert_eq!(reply.missing, must_be_missing);
}

#[tokio::test]
async fn tc_core_050_only_true_not_found_on_primary_allows_surviving_source_path() {
    let e = Engine::new_anchored().await;
    let content = b"moved-photo-bytes";

    // 主路径移走、索引尚未更新 ⇒ fail-closed missing。
    let (moved, old_rel) = e.seed("move-me.jpg", content).await;
    let new_rel = "originals/2027/sub/move-me.jpg";
    fs::create_dir_all(e.root.join("originals/2027/sub")).unwrap();
    fs::rename(e.root.join(&old_rel), e.root.join(new_rel)).unwrap();
    let before = e.verify(vec![hex32(&moved)]).await.unwrap();
    assert_eq!(before.missing, vec![hex32(&moved)]);
    assert!(before.verified.is_empty());

    // 更新 rel_path 后 ⇒ verified。
    e.db.update_asset_rel_path(&moved, new_rel).await.unwrap();
    let after = e.verify(vec![hex32(&moved)]).await.unwrap();
    assert_eq!(after.verified, vec![hex32(&moved)]);
    assert!(after.missing.is_empty());

    // 主路径明确 NotFound，但 `asset_source` 有另一条受限合法存活路径 ⇒ verified。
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

    // 索引缺失与 bytes <= 0 ⇒ missing。
    let zero_row = [0xF2u8; 32];
    fs::write(e.root.join("originals/zero-row.jpg"), content).unwrap();
    e.insert_row(&zero_row, "originals/zero-row.jpg", 0).await;
    let unknown = [0xEEu8; 32];
    let reply = e
        .verify(vec![hex32(&zero_row), hex32(&unknown)])
        .await
        .unwrap();
    assert!(reply.verified.is_empty());
    assert_eq!(reply.missing, vec![hex32(&zero_row), hex32(&unknown)]);
}

// ── TC-CORE-048：跨重启持久物理根锚定、停机换副本盘、recheck 不重授权 ────

#[tokio::test]
async fn tc_core_048_offline_clone_swap_is_rejected_recheck_never_reauthorizes_and_original_recovers(
) {
    let dir = tempfile::tempdir().unwrap();
    let local_base = dir.path().join("local");
    fs::create_dir_all(&local_base).unwrap();
    let mount_path = dir.path().join("mounted-library");
    let original_backup = dir.path().join("original-disk-away");
    let clone_disk = dir.path().join("clone-disk");

    // 1) 既有库尚无持久物理锚点（模拟升级前存量库）：开库必须保守拒绝 AnchorMissing。
    seed_library_dir(&mount_path, Some(LIB_ID));
    record_library_id(&local_base, LIB_ID).unwrap();
    assert_eq!(
        TrustedLibraryRoot::open_verified(&mount_path, &local_base, LIB_ID).err(),
        Some(TrustedRootRejection::AnchorMissing)
    );
    // 禁用态 QueryEngine 拒放。
    {
        let db = Db::open_in_memory().await.unwrap();
        let peer = NodeId([0x11u8; 32]);
        db.accept_pairing(
            &peer.0,
            "phone",
            &Pairing {
                id: PAIRING_ID.into(),
                node_id: peer.0.to_vec(),
                role: Role::Member,
                paired_at: 1,
            },
        )
        .await
        .unwrap();
        let tp = endpoint().await;
        let blobs = Arc::new(Blobs::open(&tp, &dir.path().join("blobs0")).await.unwrap());
        let query = QueryEngine::new(db, blobs, &mount_path)
            .with_trusted_root(TrustedLibraryRoot::disabled())
            .with_relocation_guard(&local_base, Arc::new(RelocationCoordinator::new()));
        let auth = VerifyAuthContext {
            peer,
            auth_pairing_id: PAIRING_ID.into(),
            daemon_instance_id: INSTANCE_ID.into(),
        };
        assert!(matches!(
            query
                .verify_present(&auth, &AssetVerifyPresentRequest::default())
                .await,
            Err(QueryError::LibraryUnavailable)
        ));
    }

    // 2) 受控选库写入持久物理锚点，首次启动核验通过。
    let photo = b"authentic-disk-photo";
    fs::write(mount_path.join("originals/p.jpg"), photo).unwrap();
    record_trusted_root_anchor(&local_base, &mount_path, LIB_ID).unwrap();
    let first_boot = TrustedLibraryRoot::open_verified(&mount_path, &local_base, LIB_ID).unwrap();
    // 模拟 daemon 停机，释放原盘目录句柄。
    assert!(first_boot.release_and_wait(Duration::from_secs(1)).await);
    drop(first_boot);

    // 3) 停机期间换入带完全相同 `.ppf/library-id` 与同名照片的副本盘。
    seed_library_dir(&clone_disk, Some(LIB_ID));
    fs::write(clone_disk.join("originals/p.jpg"), photo).unwrap();
    fs::rename(&mount_path, &original_backup).unwrap();
    fs::rename(&clone_disk, &mount_path).unwrap();

    // 4) 重启开库校验：即使 `.ppf/library-id` 完全相同，物理根身份不匹配必拒！
    assert_eq!(
        TrustedLibraryRoot::open_verified(&mount_path, &local_base, LIB_ID).err(),
        Some(TrustedRootRejection::PhysicalIdentityMismatch)
    );

    // 5) 触发 `library.recheck`：绝不允许借 `library.recheck` 静默覆写持久锚点！
    let recheck_req = Req {
        id: "recheck-1".into(),
        method: "library.recheck".into(),
        params: serde_json::json!({}),
        ..Default::default()
    };
    let recheck_resp = library_missing_dispatch(
        &recheck_req,
        IpcClient::Shell,
        "0.14.2",
        1,
        MissingFacts {
            dir: &mount_path,
            local_base: &local_base,
            picked_count: None,
        },
        None,
    );
    assert!(recheck_resp.ok);
    assert_eq!(
        TrustedLibraryRoot::open_verified(&mount_path, &local_base, LIB_ID).err(),
        Some(TrustedRootRejection::PhysicalIdentityMismatch),
        "library.recheck 严禁把副本盘静默重授权"
    );

    // 6) 换回原盘后重启：无需重新授权即可自动恢复可信根！
    fs::rename(&mount_path, &clone_disk).unwrap();
    fs::rename(&original_backup, &mount_path).unwrap();
    let recovered = TrustedLibraryRoot::open_verified(&mount_path, &local_base, LIB_ID).unwrap();
    assert!(recovered.is_valid());
    assert!(recovered.release_and_wait(Duration::from_secs(1)).await);
}

#[tokio::test]
async fn tc_core_048_controlled_set_library_and_relocate_complete_update_persistent_anchor() {
    let dir = tempfile::tempdir().unwrap();
    let platform_dir = dir.path().join("platform");
    fs::create_dir_all(&platform_dir).unwrap();
    let lib_a = dir.path().join("lib-a");
    let lib_b = dir.path().join("lib-b");

    // 1) 受控选库 `LibraryLocation::set` 写入持久物理锚点。
    let loc = LibraryLocation::with(None, platform_dir.clone());
    loc.set(lib_a.to_str().unwrap(), None).unwrap();
    let id = daemon::layout::read_library_id(&lib_a).unwrap();
    let trusted_a = TrustedLibraryRoot::open_verified(&lib_a, &platform_dir, &id).unwrap();
    assert!(trusted_a.release_and_wait(Duration::from_secs(1)).await);
    drop(trusted_a);

    // 2) 受控搬迁 `relocate::plan` → `move_library` → `relocate::complete` 更新锚点到新位置。
    fs::create_dir_all(lib_a.join("originals")).unwrap();
    fs::write(lib_a.join("originals/moved.jpg"), b"moved-bytes").unwrap();
    let check = relocate::plan(&lib_a, &lib_b, &platform_dir, None).unwrap();
    let _moved =
        relocate::move_library(&platform_dir, &check.plan, &|_, _| {}, &|| Ok(vec![])).unwrap();
    relocate::complete(&platform_dir, &check.plan, |to| {
        loc.commit_relocated(&to.to_string_lossy()).map(|_| ())
    })
    .unwrap();

    let trusted_b = TrustedLibraryRoot::open_verified(&lib_b, &platform_dir, &id).unwrap();
    assert!(trusted_b.is_valid());
    assert!(trusted_b.release_and_wait(Duration::from_secs(1)).await);

    // 3) 回归：受控选库写入单文件物理锚点后，不提前建出 `libraries/<id>/` 数据目录，
    //    老库迁移 `migrate_local::settle` 的原子 `rename(<id>.migrating -> <id>)` 正常通过且锚点完好。
    let legacy_dir = dir.path().join("legacy-lib");
    let legacy_local = dir.path().join("legacy-local");
    fs::create_dir_all(legacy_dir.join(".ppf")).unwrap();
    let legacy_db = Db::open(&daemon::layout::legacy::index_db(&legacy_dir))
        .await
        .unwrap();
    legacy_db.close().await;
    let legacy_loc = LibraryLocation::with(None, legacy_local.clone());
    legacy_loc.set(legacy_dir.to_str().unwrap(), None).unwrap();
    let legacy_id = daemon::layout::read_library_id(&legacy_dir).unwrap();
    assert!(!daemon::layout::local_dir(&legacy_local, &legacy_id).exists());
    let settled = daemon::migrate_local::settle(&legacy_dir, &legacy_local).await;
    assert!(
        matches!(settled, daemon::migrate_local::Settled::Local(_)),
        "锚点文件不得阻塞老库迁移：{settled:?}"
    );
    let trusted_legacy =
        TrustedLibraryRoot::open_verified(&legacy_dir, &legacy_local, &legacy_id).unwrap();
    assert!(
        trusted_legacy
            .release_and_wait(Duration::from_secs(1))
            .await
    );
}

// ── TC-CORE-048：单次 RPC 中途换盘再换回 / 换上级目录不混卷 ────────────

#[tokio::test]
async fn tc_core_048_mid_rpc_mount_swap_and_swap_back_never_mixes_volumes_and_tail_catches_swap() {
    let dir = tempfile::tempdir().unwrap();
    let local_base = dir.path().join("local");
    fs::create_dir_all(&local_base).unwrap();

    // vol_a（可信原盘）与 vol_b（同 library-id 伪造盘）；mount_parent 是免特权目录链接/junction，
    // 真实库挂载路径为 mount_parent/library（library 本身是真目录，三平台均可安全切换上级目录）。
    let vol_a = dir.path().join("vol-a");
    let vol_b = dir.path().join("vol-b");
    seed_library_dir(&vol_a.join("library"), Some(LIB_ID));
    seed_library_dir(&vol_b.join("library"), Some(LIB_ID));

    let mount_parent = dir.path().join("mount-parent");
    let link_kind = unprivileged_dir_link();
    link_kind.make(&vol_a, &mount_parent).unwrap();
    let mount_lib = mount_parent.join("library");

    record_library_id(&local_base, LIB_ID).unwrap();
    record_trusted_root_anchor(&local_base, &mount_lib, LIB_ID).unwrap();
    let trusted = TrustedLibraryRoot::open_verified(&mount_lib, &local_base, LIB_ID).unwrap();
    let e = Engine::from_parts(dir, mount_lib.clone(), local_base.clone(), trusted).await;

    // 原盘 vol_a 上此文件已物理删除，而伪造盘 vol_b 上放了等长假文件试图欺骗 Probe。
    let fake_bytes = b"forged-photo-on-volume-b";
    let (hash, rel) = e.seed("victim.jpg", fake_bytes).await;
    fs::remove_file(vol_a.join("library").join(&rel)).unwrap();
    fs::create_dir_all(vol_b.join("library/originals")).unwrap();
    fs::write(vol_b.join("library").join(&rel), fake_bytes).unwrap();

    // 场景 A：Head 后切到 vol_b，Probe 完后换回 vol_a —— Probe 全程相对 pinned_root（vol_a），
    // 绝不会混入 vol_b 的假文件，因此 victim 必归 missing！
    {
        let mp = mount_parent.clone();
        let va = vol_a.clone();
        let vb = vol_b.clone();
        let query = e
            .query
            .clone()
            .with_verify_probe_hook(move |stage| match stage {
                VerifyProbeStage::AfterHead => {
                    remove_dir_link(&mp);
                    link_kind.make(&vb, &mp).unwrap();
                }
                VerifyProbeStage::AfterProbe => {
                    remove_dir_link(&mp);
                    link_kind.make(&va, &mp).unwrap();
                }
            });
        let reply = query
            .verify_present(
                &e.auth,
                &AssetVerifyPresentRequest {
                    hashes: vec![hex32(&hash)],
                    expected_binding: None,
                },
            )
            .await
            .unwrap();
        assert!(
            reply.verified.is_empty(),
            "中途换盘再换回绝不能把 vol_b 的假文件混进 verified"
        );
        assert_eq!(reply.missing, vec![hex32(&hash)]);
    }

    // 场景 B：Head 后切到 vol_b 且 Tail 时仍指向 vol_b —— Tail 复核发现挂载根变化，整批作废！
    {
        let mp = mount_parent.clone();
        let vb = vol_b.clone();
        let query = e.query.clone().with_verify_probe_hook(move |stage| {
            if stage == VerifyProbeStage::AfterHead {
                remove_dir_link(&mp);
                link_kind.make(&vb, &mp).unwrap();
            }
        });
        let err = query
            .verify_present(
                &e.auth,
                &AssetVerifyPresentRequest {
                    hashes: vec![hex32(&hash)],
                    expected_binding: None,
                },
            )
            .await
            .unwrap_err();
        assert!(matches!(err, QueryError::LibraryUnavailable));
        // 复原链接
        remove_dir_link(&mount_parent);
        link_kind.make(&vol_a, &mount_parent).unwrap();
    }

    // 场景 C：Probe 期间替换 `.ppf/library-id` 为同内容新文件（marker_identity 变化）⇒ Tail 必拒！
    {
        let marker = vol_a.join("library/.ppf/library-id");
        let query = e.query.clone().with_verify_probe_hook(move |stage| {
            if stage == VerifyProbeStage::AfterProbe {
                let tmp_marker = marker.with_file_name("library-id.replaced");
                fs::write(&tmp_marker, LIB_ID.as_bytes()).unwrap();
                fs::remove_file(&marker).unwrap();
                fs::rename(&tmp_marker, &marker).unwrap();
            }
        });
        let err = query
            .verify_present(
                &e.auth,
                &AssetVerifyPresentRequest {
                    hashes: vec![hex32(&hash)],
                    expected_binding: None,
                },
            )
            .await
            .unwrap_err();
        assert!(matches!(err, QueryError::LibraryUnavailable));
    }
}

// ── TC-CORE-051：批界、挪库协调器交错、不可读 plan、binding 校验 ────────

#[tokio::test]
async fn tc_core_051_batch_boundaries_0_199_200_201_dedup_and_binding_checks() {
    let e = Engine::new_anchored().await;
    let (present, _) = e.seed("present.jpg", b"present-photo").await;
    let (gone, gone_rel) = e.seed("gone.jpg", b"deleted-photo").await;
    fs::remove_file(e.root.join(&gone_rel)).unwrap();
    let unknown = [0xC3u8; 32];

    // 0 条：合法且返回 binding（且 root_fingerprint 绝不泄露原始路径）。
    let empty = e.verify(vec![]).await.unwrap();
    assert!(empty.verified.is_empty() && empty.missing.is_empty());
    let binding = empty.binding.expect("空批也必须返回 binding");
    assert_eq!(binding.pairing_id, PAIRING_ID);
    assert_eq!(binding.library_id, LIB_ID);
    assert_eq!(binding.daemon_instance_id, INSTANCE_ID);
    assert_eq!(binding.root_fingerprint.len(), 64);
    assert!(
        !binding
            .root_fingerprint
            .contains(&e.root.display().to_string()),
        "root_fingerprint 绝不能包含原始路径"
    );

    // 199 条：合法。
    let batch_199: Vec<String> = (0..199).map(|i| format!("{i:064x}")).collect();
    let reply_199 = e
        .verify_with_binding(batch_199, Some(binding.clone()))
        .await
        .unwrap();
    assert_eq!(reply_199.missing.len(), 199);
    assert_eq!(reply_199.binding.as_ref(), Some(&binding));

    // 200 条（VERIFY_PRESENT_BATCH_MAX）：合法。
    let batch_200: Vec<String> = (0..VERIFY_PRESENT_BATCH_MAX)
        .map(|i| format!("{i:064x}"))
        .collect();
    let reply_200 = e
        .verify_with_binding(batch_200, Some(binding.clone()))
        .await
        .unwrap();
    assert_eq!(reply_200.missing.len(), VERIFY_PRESENT_BATCH_MAX);
    assert!(reply_200.verified.is_empty());

    // 201 条：BadRequest。
    let batch_201: Vec<String> = (0..=VERIFY_PRESENT_BATCH_MAX)
        .map(|i| format!("{i:064x}"))
        .collect();
    assert!(matches!(
        e.verify(batch_201).await,
        Err(QueryError::BadRequest)
    ));

    // 非法 hex 严格拒绝。
    for bad in [
        "AB".repeat(32),
        "ab".repeat(31),
        format!("{}a", "ab".repeat(32)),
        format!("{}zz", "ab".repeat(31)),
        format!("0x{}", "ab".repeat(31)),
        format!(" {}", "ab".repeat(32)),
        String::new(),
    ] {
        assert!(matches!(
            e.verify(vec![bad.clone()]).await,
            Err(QueryError::BadRequest)
        ));
    }

    // 去重后互斥完备。
    let input = vec![
        hex32(&present),
        hex32(&present),
        hex32(&gone),
        hex32(&unknown),
        hex32(&present),
    ];
    let reply = e
        .verify_with_binding(input.clone(), Some(binding.clone()))
        .await
        .unwrap();
    assert_eq!(reply.verified, vec![hex32(&present)]);
    assert_eq!(reply.missing, vec![hex32(&gone), hex32(&unknown)]);
    assert!(reply.verified.iter().all(|h| !reply.missing.contains(h)));

    // expected_binding 四元组任意字段失配 ⇒ LibraryUnavailable。
    for tampered in [
        VerifyBinding {
            pairing_id: "other-pairing".into(),
            ..binding.clone()
        },
        VerifyBinding {
            library_id: "ffffffffffffffffffffffffffffffff".into(),
            ..binding.clone()
        },
        VerifyBinding {
            daemon_instance_id: "00000000000000000000000000000000".into(),
            ..binding.clone()
        },
        VerifyBinding {
            root_fingerprint: "00".repeat(32),
            ..binding.clone()
        },
    ] {
        assert!(matches!(
            e.verify_with_binding(vec![hex32(&present)], Some(tampered))
                .await,
            Err(QueryError::LibraryUnavailable)
        ));
    }
}

#[tokio::test]
async fn tc_core_051_relocation_coordinator_interleaving_and_unreadable_plan_fail_closed() {
    let e = Engine::new_anchored().await;
    let (hash, _) = e.seed("reloc.jpg", b"reloc-photo").await;
    let plan_file = relocate::relocation_plan_path(&e.local_base);

    // 1) 活跃搬迁屏障期间：BlockedOrUnknown ⇒ LibraryUnavailable。
    {
        let _active = e.coordinator.enter_active();
        assert_eq!(
            e.coordinator.guard_state(&e.local_base),
            RelocationGuardState::BlockedOrUnknown
        );
        assert!(matches!(
            e.verify(vec![hex32(&hash)]).await,
            Err(QueryError::LibraryUnavailable)
        ));
    }

    // 2) 挪库计划发布并清除与尾部复核交错：即使 Tail 时计划文件已删，epoch 已递增 ⇒ 必拒！
    {
        let coord = Arc::clone(&e.coordinator);
        let root = e.root.clone();
        let target = e.root.parent().unwrap().join("reloc-target-interleave");
        let base = e.local_base.clone();
        let query = e.query.clone().with_verify_probe_hook(move |stage| {
            if stage == VerifyProbeStage::AfterProbe {
                coord.plan(&root, &target, &base, None).unwrap();
                coord.clear(&base);
            }
        });
        assert!(matches!(
            query
                .verify_present(
                    &e.auth,
                    &AssetVerifyPresentRequest {
                        hashes: vec![hex32(&hash)],
                        expected_binding: None,
                    },
                )
                .await,
            Err(QueryError::LibraryUnavailable)
        ));
    }

    // 3) 损坏 JSON 的 relocation-plan 文件 ⇒ BlockedOrUnknown ⇒ 拒放。
    fs::create_dir_all(plan_file.parent().unwrap()).unwrap();
    fs::write(&plan_file, b"{corrupt json").unwrap();
    assert_eq!(
        e.coordinator.guard_state(&e.local_base),
        RelocationGuardState::BlockedOrUnknown
    );
    assert!(matches!(
        e.verify(vec![hex32(&hash)]).await,
        Err(QueryError::LibraryUnavailable)
    ));

    // 4) 不可读（PermissionDenied）的 relocation-plan 文件 ⇒ BlockedOrUnknown ⇒ 拒放。
    {
        let _deny = platform::test_support::deny_file_read(&plan_file).unwrap();
        assert_eq!(
            e.coordinator.guard_state(&e.local_base),
            RelocationGuardState::BlockedOrUnknown
        );
        assert!(matches!(
            e.verify(vec![hex32(&hash)]).await,
            Err(QueryError::LibraryUnavailable)
        ));
    }
    fs::remove_file(&plan_file).unwrap();

    // 5) relocation-plan 被目录占位 ⇒ BlockedOrUnknown ⇒ 拒放。
    fs::create_dir_all(&plan_file).unwrap();
    assert_eq!(
        e.coordinator.guard_state(&e.local_base),
        RelocationGuardState::BlockedOrUnknown
    );
    assert!(matches!(
        e.verify(vec![hex32(&hash)]).await,
        Err(QueryError::LibraryUnavailable)
    ));
    fs::remove_dir_all(&plan_file).unwrap();

    // 清除异常后恢复 Idle 并放行。
    assert!(matches!(
        e.coordinator.guard_state(&e.local_base),
        RelocationGuardState::Idle { .. }
    ));
    let ok = e.verify(vec![hex32(&hash)]).await.unwrap();
    assert_eq!(ok.verified, vec![hex32(&hash)]);
}

#[tokio::test]
async fn tc_core_048_unmount_and_shutdown_release_root_handle_within_budget() {
    let e = Engine::new_anchored().await;
    let (hash, _) = e.seed("unmount.jpg", b"unmount-bytes").await;

    // A) Probe 期间收到卸载失效信号：在途 RPC 在 Tail 立即作废，且租约释放后卸载立即返回 true。
    let invalidated = Arc::new(AtomicBool::new(false));
    let trusted_for_hook = e.trusted.clone();
    let flag = Arc::clone(&invalidated);
    let query = e.query.clone().with_verify_probe_hook(move |stage| {
        if stage == VerifyProbeStage::AfterProbe {
            trusted_for_hook.invalidate();
            flag.store(true, Ordering::SeqCst);
        }
    });
    assert!(matches!(
        query
            .verify_present(
                &e.auth,
                &AssetVerifyPresentRequest {
                    hashes: vec![hex32(&hash)],
                    expected_binding: None,
                },
            )
            .await,
        Err(QueryError::LibraryUnavailable)
    ));
    assert!(invalidated.load(Ordering::SeqCst));
    assert_eq!(e.trusted.in_flight_count(), 0);
    assert!(e.trusted.release_and_wait(Duration::from_secs(1)).await);

    // 句柄已彻底释放：即使在 Windows 上也可立即重命名库根目录（不被打开目录句柄卡住）。
    let moved_root = e.root.with_file_name("library-after-unmount");
    fs::rename(&e.root, &moved_root).unwrap();
    assert!(moved_root.is_dir());

    // B) 有未退出在途租约时，`release_and_wait` 严格在 budget 内有界返回 `false`，释放后返 `true`。
    let e2 = Engine::new_anchored().await;
    let lease = e2.trusted.try_acquire().expect("active lease");
    assert_eq!(e2.trusted.in_flight_count(), 1);
    assert!(
        !e2.trusted.release_and_wait(Duration::from_millis(20)).await,
        "在途租约未退出时必须有界返回 false 而非死锁"
    );
    assert!(e2.trusted.try_acquire().is_none(), "失效后严禁放行新租约");
    drop(lease);
    assert!(e2.trusted.release_and_wait(Duration::from_secs(1)).await);
}

// ── Router 端到端：能力广播、鉴权、跨短连接强绑定与重配失配 ────────────

struct Routed {
    daemon_tp: IrohTransport,
    client_tp: IrohTransport,
    db: Db,
    router_instance_id: String,
    _query: QueryEngine,
}

impl Routed {
    async fn call(&self, method: &str, params: serde_json::Value) -> Resp {
        // 每次调用新建短连接（与移动端 CtrlClient 一致），验证不绑定 QUIC 连接 ID。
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

async fn start_router(db: Db, query: QueryEngine, role: Option<Role>, pairing_id: &str) -> Routed {
    let daemon_tp = endpoint().await;
    let router = Router::new(db.clone(), "storage").with_query(query.clone());
    let router_instance_id = router.daemon_instance_id().to_string();
    let serve_tp = daemon_tp.clone();
    tokio::spawn(async move { router.serve(&serve_tp).await });

    let client_tp = endpoint().await;
    client_tp.add_peer(daemon_tp.local_addr());
    if let Some(role) = role {
        db.accept_pairing(
            &client_tp.node_id().0,
            "phone",
            &Pairing {
                id: pairing_id.into(),
                node_id: client_tp.node_id().0.to_vec(),
                role,
                paired_at: 1,
            },
        )
        .await
        .unwrap();
    }
    Routed {
        daemon_tp,
        client_tp,
        db,
        router_instance_id,
        _query: query,
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn router_advertises_bound_v1_and_enforces_viewer_unpaired_and_re_pairing() {
    // 1) 未配对 ⇒ NotPaired；Viewer ⇒ RoleForbidden；hello 广播 bound.v1。
    let e = Engine::new_anchored().await;
    let unpaired = start_router(e.db.clone(), e.query.clone(), None, "none").await;
    let resp = unpaired
        .call(
            methods::ASSET_VERIFY_PRESENT,
            serde_json::json!({ "hashes": ["ab".repeat(32)] }),
        )
        .await;
    assert!(!resp.ok);
    assert_eq!(resp.error.unwrap().reason(), &Reason::NotPaired);

    let viewer = start_router(
        e.db.clone(),
        e.query.clone(),
        Some(Role::Viewer),
        "viewer-p",
    )
    .await;
    let hello = viewer.call("hello", serde_json::json!({})).await;
    assert!(hello.ok);
    let caps = hello.result.unwrap()["capabilities"].clone();
    let cap_list = caps.as_array().unwrap();
    assert!(cap_list
        .iter()
        .any(|c| c == proto::capabilities::ASSET_VERIFY_PRESENT_V1));
    assert!(cap_list
        .iter()
        .any(|c| c == proto::capabilities::ASSET_VERIFY_PRESENT_BOUND_V1));
    assert!(daemon::router::SERVER_CAPABILITIES
        .contains(&proto::capabilities::ASSET_VERIFY_PRESENT_BOUND_V1));

    let resp = viewer
        .call(
            methods::ASSET_VERIFY_PRESENT,
            serde_json::json!({ "hashes": ["ab".repeat(32)] }),
        )
        .await;
    assert!(!resp.ok);
    assert_eq!(resp.error.unwrap().reason(), &Reason::RoleForbidden);

    // 2) Member 跨短连接复用 VerifyBinding；重配后旧 expected_binding 必拒！
    let (photo_hash, _) = e.seed("router-photo.jpg", b"router-photo-bytes").await;
    let member = start_router(
        e.db.clone(),
        e.query.clone(),
        Some(Role::Member),
        "pairing-gen-1",
    )
    .await;

    // 首次请求省略 expected_binding ⇒ 返回完整 VerifyBinding。
    let first = member
        .call(
            methods::ASSET_VERIFY_PRESENT,
            serde_json::json!({ "hashes": [hex32(&photo_hash)] }),
        )
        .await;
    assert!(first.ok);
    let first_reply: AssetVerifyPresentReply =
        serde_json::from_value(first.result.unwrap()).unwrap();
    assert_eq!(first_reply.verified, vec![hex32(&photo_hash)]);
    let binding = first_reply.binding.expect("必须返回 binding");
    assert_eq!(binding.pairing_id, "pairing-gen-1");
    assert_eq!(binding.library_id, LIB_ID);
    assert_eq!(binding.daemon_instance_id, member.router_instance_id);
    assert_eq!(binding.daemon_instance_id.len(), 32);

    // 第二条全新 QUIC 连接携带 expected_binding ⇒ 成功（验证不绑定 QUIC 连接 ID）。
    let second = member
        .call(
            methods::ASSET_VERIFY_PRESENT,
            serde_json::json!({
                "hashes": [hex32(&photo_hash)],
                "expected_binding": binding,
            }),
        )
        .await;
    assert!(second.ok);

    // 模拟设备撤销并重新配对（新 pairing_id = pairing-gen-2）。
    daemon::unpair::remove_pairing(
        &member.db,
        daemon::unpair::Holders::default(),
        member.client_tp.node_id(),
        None,
        storage::DepartedBy::Owner,
        2,
    )
    .await
    .unwrap();
    member
        .db
        .accept_pairing(
            &member.client_tp.node_id().0,
            "phone",
            &Pairing {
                id: "pairing-gen-2".into(),
                node_id: member.client_tp.node_id().0.to_vec(),
                role: Role::Member,
                paired_at: 2,
            },
        )
        .await
        .unwrap();

    // 携带旧 pairing_id 的 expected_binding ⇒ LibraryUnavailable！
    let stale = member
        .call(
            methods::ASSET_VERIFY_PRESENT,
            serde_json::json!({
                "hashes": [hex32(&photo_hash)],
                "expected_binding": binding,
            }),
        )
        .await;
    assert!(!stale.ok);
    assert_eq!(stale.error.unwrap().reason(), &Reason::LibraryUnavailable);

    // 3) BadRequest / LibraryUnavailable 透传且不被吞成 NotFound。
    let bad = member
        .call(
            methods::ASSET_VERIFY_PRESENT,
            serde_json::json!({ "hashes": ["AB".repeat(32)] }),
        )
        .await;
    assert!(!bad.ok);
    assert_eq!(bad.error.unwrap().reason(), &Reason::BadRequest);

    // 4) 单次 RPC 期间撤销配对 ⇒ Tail 复核拦截返 LibraryUnavailable。
    let e2 = Engine::new_anchored().await;
    let (h2, _) = e2.seed("revoke-mid-rpc.jpg", b"revoke-mid-rpc").await;
    let peer_slot: Arc<Mutex<Option<NodeId>>> = Arc::new(Mutex::new(None));
    let db_for_hook = e2.db.clone();
    let rt = tokio::runtime::Handle::current();
    let slot_for_hook = Arc::clone(&peer_slot);
    let hooked_query = e2.query.clone().with_verify_probe_hook(move |stage| {
        if stage == VerifyProbeStage::AfterProbe {
            if let Some(peer) = *slot_for_hook.lock().unwrap() {
                let db = db_for_hook.clone();
                let rt = rt.clone();
                std::thread::spawn(move || {
                    rt.block_on(async move {
                        daemon::unpair::remove_pairing(
                            &db,
                            daemon::unpair::Holders::default(),
                            peer,
                            None,
                            storage::DepartedBy::Owner,
                            2,
                        )
                        .await
                        .unwrap();
                    });
                })
                .join()
                .unwrap();
            }
        }
    });
    let mid_revoke = start_router(e2.db.clone(), hooked_query, Some(Role::Member), "mid-p").await;
    *peer_slot.lock().unwrap() = Some(mid_revoke.client_tp.node_id());
    let mid_resp = mid_revoke
        .call(
            methods::ASSET_VERIFY_PRESENT,
            serde_json::json!({ "hashes": [hex32(&h2)] }),
        )
        .await;
    assert!(!mid_resp.ok);
    assert_eq!(
        mid_resp.error.unwrap().reason(),
        &Reason::LibraryUnavailable
    );

    assert_eq!(
        daemon::frame_limits::method_cap(methods::ASSET_VERIFY_PRESENT),
        daemon::frame_limits::PRESENCE_FRAME_MAX
    );
}
