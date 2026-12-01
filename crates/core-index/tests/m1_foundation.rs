//! #2149（`[M1-1]` 存储终局迁移 0016、`asset_source` 多来源登记与 `.ppf/albums.json` 灾备重建）集成测试。
//!
//! 覆盖核心契约（`docs/decisions/2026-11-30-013-m1-foundation.md` §1）：
//! 1. 多设备同内容入库严格维持 `1x` 物理原文件（不建第二份文件、不建硬链接或软链接），
//!    通过 `asset_source` 记录各设备归属及 `source_album`，自动维护 `kind='source'` 相册并原子落盘 `.ppf/albums.json`；
//! 2. 删掉 `index.sqlite` 后运行 `rebuild` 及新库首次开库时，从 `originals/` + `.ppf/albums.json`
//!    完整恢复 `shared` / `source` 相册、`albums_rev` 及暂缺原图的哈希引用，随后原图补回自动显现。

use std::future::Future;
use std::path::{Path, PathBuf};
use std::time::Duration;

use core_index::{
    adopt_orphans, decode_albums_snapshot, hash_file, rebuild,
    restore_albums_from_snapshot_if_empty, sync_albums_snapshot, IncomingFile, IngestOutcome,
    Ingestor, SourceHint, ALBUMS_SNAPSHOT_REL,
};
use storage::{AlbumKind, Db};

fn collect_all_entries(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(rd) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in rd.flatten() {
        let path = entry.path();
        let ft = std::fs::symlink_metadata(&path).unwrap().file_type();
        if ft.is_dir() {
            collect_all_entries(&path, out);
        } else {
            out.push(path);
        }
    }
}

/// 场景 1：两台设备投递相同字节照片（首台完整入库、次台分别走 `ingest_flow_with_source` 与
/// `record_duplicate_source` 去重快路），`originals/` 下严格保持唯一 1 份普通文件（无硬链接、无软链接），
/// `asset_source` 完整保留双设备来源且各自生成 `kind='source'` 相册并落盘 `.ppf/albums.json`。
///
/// 反证：若去重分支漏调 `record_delivery_and_sync` 或创建了第二路径硬链接/副本，来源数或目录项文件数断言即红。
#[tokio::test(flavor = "multi_thread")]
async fn multi_device_same_photo_keeps_1x_original_without_links_and_syncs_source_albums() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = tmp.path().join("library");
    std::fs::create_dir_all(lib.join(".ppf")).unwrap();
    let db = Db::open(&tmp.path().join("index.sqlite")).await.unwrap();
    let ingestor = Ingestor::new(db.clone(), lib.clone());

    let content = b"shared-family-moment-jpeg-bytes";
    let stage_a = tmp.path().join("stage_a.jpg");
    std::fs::write(&stage_a, content).unwrap();
    let hash_arr = hash_file(&stage_a).unwrap();

    let dev_a = vec![0xA1u8; 32];
    let dev_b = vec![0xB2u8; 32];
    let dev_c = vec![0xC3u8; 32];

    // 设备 A 首次入库，带来源相册 "Camera"：
    let out_a = ingestor
        .ingest_flow_with_source(
            &IncomingFile {
                src_path: stage_a,
                file_name: "IMG_0001.JPG".into(),
                media_type: "image/jpeg".into(),
                src_device: dev_a.clone(),
                capture_at_ms_hint: Some(1_730_000_000_000),
            },
            &SourceHint {
                source_kind: Some("library".into()),
                source_album: Some("Camera".into()),
            },
        )
        .await
        .unwrap();
    let primary_rel = match out_a {
        IngestOutcome::New(rel) => rel,
        other => panic!("expected New, got {other:?}"),
    };

    // 设备 B 走 staging 重复入库，带来源相册 "Favorites"：
    let stage_b = tmp.path().join("stage_b.jpg");
    std::fs::write(&stage_b, content).unwrap();
    let out_b = ingestor
        .ingest_flow_with_source(
            &IncomingFile {
                src_path: stage_b,
                file_name: "FAV_0001.JPG".into(),
                media_type: "image/jpeg".into(),
                src_device: dev_b.clone(),
                capture_at_ms_hint: Some(1_730_000_000_000),
            },
            &SourceHint {
                source_kind: Some("library".into()),
                source_album: Some("Favorites".into()),
            },
        )
        .await
        .unwrap();
    assert_eq!(out_b, IngestOutcome::Duplicate);

    // 设备 C 走 NET-20 网络免拉取去重快路（`record_duplicate_source`），带来源相册 "SharedTrip"：
    let recorded = ingestor
        .record_duplicate_source(
            &hash_arr,
            &dev_c,
            "TRIP_0001.JPG",
            &SourceHint {
                source_kind: Some("picked".into()),
                source_album: Some("SharedTrip".into()),
            },
        )
        .await
        .unwrap();
    assert!(recorded);

    // 1x 物理原文件与零硬/软链接校验：
    let mut files = Vec::new();
    collect_all_entries(&lib.join("originals"), &mut files);
    assert_eq!(
        files.len(),
        1,
        "originals/ 下必须严格只有 1 份物理原文件：{files:?}"
    );
    let sym_meta = std::fs::symlink_metadata(&files[0]).unwrap();
    assert!(
        sym_meta.file_type().is_file() && !sym_meta.file_type().is_symlink(),
        "原图必须是普通文件，严禁软链接"
    );

    // 3 台设备的逻辑来源全部挂在同一主 rel_path 下：
    let sources = db.list_asset_sources(&hash_arr).await.unwrap();
    assert_eq!(sources.len(), 3);
    assert!(sources.iter().all(|s| s.rel_path == primary_rel));
    let kinds: Vec<(&[u8], &str, Option<&str>)> = sources
        .iter()
        .map(|s| {
            (
                s.src_device.as_slice(),
                s.source_kind.as_str(),
                s.source_album.as_deref(),
            )
        })
        .collect();
    assert_eq!(
        kinds,
        vec![
            (dev_a.as_slice(), "library", Some("Camera")),
            (dev_b.as_slice(), "library", Some("Favorites")),
            (dev_c.as_slice(), "picked", Some("SharedTrip")),
        ]
    );

    // 3 个 kind='source' 相册均已建立并同步落盘到 `.ppf/albums.json`：
    let albums = db.list_albums().await.unwrap();
    assert_eq!(albums.len(), 3);
    for a in &albums {
        assert_eq!(a.kind, AlbumKind::Source);
        assert_eq!(db.list_album_assets(&a.album_id).await.unwrap().len(), 1);
    }

    let snap_bytes = std::fs::read(lib.join(ALBUMS_SNAPSHOT_REL)).unwrap();
    let snap = decode_albums_snapshot(&snap_bytes).unwrap();
    assert_eq!(snap.albums.len(), 3);
    assert_eq!(snap.albums_rev, db.albums_rev().await.unwrap());
    drop(ingestor);
    db.close().await;
}

/// 场景 2：删掉 `index.sqlite` 后执行 `rebuild`（以及新机首次打开空库恢复），
/// 从 `originals/` + `.ppf/albums.json` 完整重建照片与 `shared`/`source` 虚拟相册；
/// 快照中暂缺原图的哈希引用同样保留，原图后续补回并经 `adopt_orphans` 收编后自动显现。
///
/// 反证：去掉 `rebuild` / `restore_albums_from_snapshot_if_empty` 的快照导入，或给 `album_item`
/// 加上 `asset(hash)` 外键级联删除，删库重建后相册或延迟补回条目均丢失，断言必红。
#[tokio::test(flavor = "multi_thread")]
async fn rebuild_and_fresh_db_restore_shared_and_source_albums_from_ppf_snapshot() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = tmp.path().join("library");
    std::fs::create_dir_all(lib.join(".ppf")).unwrap();
    let sqlite_path = tmp.path().join("index.sqlite");

    let dev_a = vec![0xAAu8; 32];
    let local_node = [0xCCu8; 32];
    let (h1, h_delayed, expected_rev);

    let shared_id = {
        let db = Db::open(&sqlite_path).await.unwrap();
        let ingestor = Ingestor::new(db.clone(), lib.clone());

        let s1 = tmp.path().join("p1.jpg");
        std::fs::write(&s1, b"photo-already-on-disk").unwrap();
        h1 = hash_file(&s1).unwrap().to_vec();
        ingestor
            .ingest_flow_with_source(
                &IncomingFile {
                    src_path: s1,
                    file_name: "p1.jpg".into(),
                    media_type: "image/jpeg".into(),
                    src_device: dev_a.clone(),
                    capture_at_ms_hint: Some(1_730_000_100_000),
                },
                &SourceHint {
                    source_kind: Some("library".into()),
                    source_album: Some("Camera".into()),
                },
            )
            .await
            .unwrap();

        // 第二张照片此刻原图尚未落盘（例如迁移途中或外部暂时移走），但哈希已在公共相册中：
        let delayed_bytes = b"photo-arriving-later";
        h_delayed = blake3::hash(delayed_bytes).as_bytes().to_vec();

        let shared = db
            .create_shared_album("2026 家庭精选", Some(&dev_a), 5000)
            .await
            .unwrap();
        let shared_id = shared.album_id.clone();
        db.add_album_items(
            &shared_id,
            &[h1.clone(), h_delayed.clone()],
            Some(&dev_a),
            5001,
        )
        .await
        .unwrap();
        sync_albums_snapshot(&db, &lib).await.unwrap();
        expected_rev = db.albums_rev().await.unwrap();
        assert!(lib.join(ALBUMS_SNAPSHOT_REL).is_file());
        drop(ingestor);
        db.close().await;
        shared_id
    };

    // 彻底删除本机 `index.sqlite`（连同 wal/shm），模拟索引毁损重建或换新电脑首次挂载库盘：
    remove_sqlite_files_with_retry(&sqlite_path)
        .await
        .expect("close() 后必须释放 SQLite 文件句柄（含 Windows）");
    assert!(!sqlite_path.exists());
    assert!(!PathBuf::from(format!("{}-wal", sqlite_path.display())).exists());
    assert!(!PathBuf::from(format!("{}-shm", sqlite_path.display())).exists());

    // 路径 A：新库直接跑 `rebuild(&fresh_db, &lib, &local_node)`：
    let fresh_db = Db::open(&sqlite_path).await.unwrap();
    let report = rebuild(&fresh_db, &lib, &local_node).await.unwrap();
    assert_eq!(report.indexed, 1);
    assert_eq!(fresh_db.albums_rev().await.unwrap(), expected_rev);

    let albums = fresh_db.list_albums().await.unwrap();
    assert_eq!(albums.len(), 2, "shared 与 source 两个相册都必须从快照恢复");
    let shared = albums
        .iter()
        .find(|a| a.album_id == shared_id)
        .expect("公共相册已恢复");
    assert_eq!(shared.name, "2026 家庭精选");
    assert_eq!(shared.kind, AlbumKind::Shared);
    assert_eq!(
        fresh_db.list_album_assets(&shared_id).await.unwrap().len(),
        1,
        "当前只有 1 张原图在库，可见资产数为 1"
    );
    assert_eq!(
        fresh_db.list_album_items(&shared_id).await.unwrap().len(),
        2,
        "暂缺原图的哈希引用必须完整保留在 album_item 中"
    );

    // 随后暂缺的那张原图放回 originals/，经 `adopt_orphans` 收编后无需重导快照即自动在相册显现：
    let late_path = lib.join("originals/restored_later.jpg");
    std::fs::write(&late_path, b"photo-arriving-later").unwrap();
    assert_eq!(
        adopt_orphans(&fresh_db, &lib, &local_node)
            .await
            .unwrap()
            .adopted,
        1
    );
    let visible_after = fresh_db.list_album_assets(&shared_id).await.unwrap();
    assert_eq!(visible_after.len(), 2);

    // 路径 B：新机 daemon 开库入口 `restore_albums_from_snapshot_if_empty` 幂等验证：
    let second_machine_db = Db::open_in_memory().await.unwrap();
    assert!(
        restore_albums_from_snapshot_if_empty(&second_machine_db, &lib)
            .await
            .unwrap(),
        "空库首次调用应导入 `.ppf/albums.json`"
    );
    assert!(
        !restore_albums_from_snapshot_if_empty(&second_machine_db, &lib)
            .await
            .unwrap(),
        "非空库再次调用必须幂等跳过，绝不覆盖实时变更"
    );
    assert_eq!(second_machine_db.albums_rev().await.unwrap(), expected_rev);
    fresh_db.close().await;
    second_machine_db.close().await;
}

/// 场景 3：
/// 1. 目录监听 / `adopt_orphans` 复检已落位的主文件时，绝不将本机 `local_node_id` 混入手机投递照片的 `asset_source`；
/// 2. 若 `.ppf/albums.json` 因前序故障缺失或落后，重复重试同一 `(hash, src_device, source_album)` 或执行 `finish_pending_swaps`
///    即使 `albums_rev` 未再次递增，也会自动追平写出最新 `.ppf/albums.json`。
#[tokio::test(flavor = "multi_thread")]
async fn retry_and_pending_swaps_heal_lagging_snapshot_without_polluting_device_sources() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = tmp.path().join("library");
    std::fs::create_dir_all(lib.join(".ppf")).unwrap();
    let db = Db::open_in_memory().await.unwrap();
    let ingestor = Ingestor::new(db.clone(), lib.clone());

    let stage = tmp.path().join("cam.jpg");
    std::fs::write(&stage, b"camera-roll-item").unwrap();
    let hash_arr = hash_file(&stage).unwrap();
    let phone_dev = vec![0x55u8; 32];
    let local_desktop = [0xEEu8; 32];

    let rel = match ingestor
        .ingest_flow_with_source(
            &IncomingFile {
                src_path: stage,
                file_name: "CAM_01.JPG".into(),
                media_type: "image/jpeg".into(),
                src_device: phone_dev.clone(),
                capture_at_ms_hint: Some(1_730_000_200_000),
            },
            &SourceHint {
                source_kind: Some("library".into()),
                source_album: Some("Camera".into()),
            },
        )
        .await
        .unwrap()
    {
        IngestOutcome::New(r) => r,
        other => panic!("expected New, got {other:?}"),
    };

    // 模拟 LibraryWatcher 与每小时 `adopt_orphans` 扫过这同一份主文件：
    let watch_out = ingestor
        .ingest(&IncomingFile {
            src_path: lib.join(&rel),
            file_name: "CAM_01.JPG".into(),
            media_type: "image/jpeg".into(),
            src_device: local_desktop.to_vec(),
            capture_at_ms_hint: None,
        })
        .await
        .unwrap();
    assert_eq!(watch_out, IngestOutcome::Duplicate);
    adopt_orphans(&db, &lib, &local_desktop).await.unwrap();

    let sources = db.list_asset_sources(&hash_arr).await.unwrap();
    assert_eq!(
        sources.len(),
        1,
        "目录监听与孤儿巡检不得把桌面本机身份塞进手机照片的 asset_source：{sources:?}"
    );
    assert_eq!(sources[0].src_device, phone_dev);

    // 模拟上次快照写盘中途崩溃导致 `.ppf/albums.json` 缺失，随后手机用完全相同的来源幂等重试：
    let snap_path = lib.join(ALBUMS_SNAPSHOT_REL);
    std::fs::remove_file(&snap_path).unwrap();
    assert!(!snap_path.exists());

    ingestor
        .record_duplicate_source(
            &hash_arr,
            &phone_dev,
            "CAM_01.JPG",
            &SourceHint {
                source_kind: Some("library".into()),
                source_album: Some("Camera".into()),
            },
        )
        .await
        .unwrap();
    assert!(
        snap_path.is_file(),
        "幂等重试即使 albums_changed == false 也必须追平缺失的 .ppf/albums.json"
    );

    // 再次移走快照，验证 daemon 启动入口 `finish_pending_swaps` 同样追平落后的快照：
    std::fs::remove_file(&snap_path).unwrap();
    assert_eq!(ingestor.finish_pending_swaps().await.unwrap(), 0);
    let healed = decode_albums_snapshot(&std::fs::read(&snap_path).unwrap()).unwrap();
    assert_eq!(healed.albums_rev, db.albums_rev().await.unwrap());
    assert_eq!(healed.albums.len(), 1);

    drop(ingestor);
    db.close().await;
}

/// Windows `ERROR_SHARING_VIOLATION` (`os error 32`): `sqlx::SqlitePool::close().await` 返回后，
/// 后台 worker 释放 Win32 句柄或安全软件扫盘可能造成极短的共享占用窗口。
const WIN_ERROR_SHARING_VIOLATION: i32 = 32;
const SQLITE_REMOVE_MAX_ATTEMPTS: usize = 60;
const SQLITE_REMOVE_RETRY_DELAY: Duration = Duration::from_millis(25);

async fn retry_on_sharing_violation<F, S, Fut>(
    max_attempts: usize,
    delay: Duration,
    mut op: F,
    mut sleep: S,
) -> std::io::Result<()>
where
    F: FnMut() -> std::io::Result<()>,
    S: FnMut(Duration) -> Fut,
    Fut: Future<Output = ()>,
{
    assert!(max_attempts >= 1, "max_attempts must be >= 1");
    for attempt in 0..max_attempts {
        match op() {
            Ok(()) => return Ok(()),
            Err(err)
                if err.raw_os_error() == Some(WIN_ERROR_SHARING_VIOLATION)
                    && attempt + 1 < max_attempts =>
            {
                sleep(delay).await;
            }
            Err(err) => return Err(err),
        }
    }
    unreachable!("loop always returns on Ok or final Err")
}

async fn remove_file_ignoring_not_found_with_retry(
    path: &Path,
    allow_missing: bool,
) -> std::io::Result<()> {
    retry_on_sharing_violation(
        SQLITE_REMOVE_MAX_ATTEMPTS,
        SQLITE_REMOVE_RETRY_DELAY,
        || match std::fs::remove_file(path) {
            Err(err) if allow_missing && err.kind() == std::io::ErrorKind::NotFound => Ok(()),
            other => other,
        },
        tokio::time::sleep,
    )
    .await
}

async fn remove_sqlite_files_with_retry(sqlite_path: &Path) -> std::io::Result<()> {
    remove_file_ignoring_not_found_with_retry(sqlite_path, false).await?;
    for suffix in ["-wal", "-shm"] {
        let sidecar = PathBuf::from(format!("{}{suffix}", sqlite_path.display()));
        remove_file_ignoring_not_found_with_retry(&sidecar, true).await?;
    }
    Ok(())
}

/// 验证删库逻辑在遇到瞬时共享冲突（`os error 32`）时按有界预算重试并最终删掉真实文件，
/// 以及连同 `-wal` / `-shm` 伴随文件一起清理（伴随文件不存在时幂等成功）。
#[tokio::test]
async fn remove_sqlite_retries_transient_sharing_violation_until_deleted() {
    let tmp = tempfile::tempdir().unwrap();
    let sqlite_path = tmp.path().join("index.sqlite");
    let wal_path = PathBuf::from(format!("{}-wal", sqlite_path.display()));
    let shm_path = PathBuf::from(format!("{}-shm", sqlite_path.display()));
    std::fs::write(&sqlite_path, b"sqlite-bytes").unwrap();

    // 1. 不允许重试（max_attempts = 1）时，瞬时 `os error 32` 直接暴露且文件仍在盘上：
    let mut single_attempt = 0usize;
    let err = retry_on_sharing_violation(
        1,
        Duration::ZERO,
        || {
            single_attempt += 1;
            if single_attempt <= 3 {
                Err(std::io::Error::from_raw_os_error(
                    WIN_ERROR_SHARING_VIOLATION,
                ))
            } else {
                std::fs::remove_file(&sqlite_path)
            }
        },
        |_| async {},
    )
    .await
    .unwrap_err();
    assert_eq!(err.raw_os_error(), Some(WIN_ERROR_SHARING_VIOLATION));
    assert!(sqlite_path.exists());

    // 2. 开启有界重试后，前 3 次瞬时 `os error 32` 被重试，第 4 次成功删除真实文件：
    let mut attempts = 0usize;
    let mut sleeps = 0usize;
    retry_on_sharing_violation(
        5,
        Duration::from_millis(1),
        || {
            attempts += 1;
            if attempts <= 3 {
                Err(std::io::Error::from_raw_os_error(
                    WIN_ERROR_SHARING_VIOLATION,
                ))
            } else {
                std::fs::remove_file(&sqlite_path)
            }
        },
        |_| {
            sleeps += 1;
            async {}
        },
    )
    .await
    .unwrap();
    assert_eq!(attempts, 4);
    assert_eq!(sleeps, 3);
    assert!(!sqlite_path.exists());

    // 3. `remove_sqlite_files_with_retry` 清理主库及 `-wal`/`-shm`，且在无伴随文件时同样成功：
    std::fs::write(&sqlite_path, b"sqlite-bytes").unwrap();
    std::fs::write(&wal_path, b"wal-bytes").unwrap();
    std::fs::write(&shm_path, b"shm-bytes").unwrap();
    remove_sqlite_files_with_retry(&sqlite_path).await.unwrap();
    assert!(!sqlite_path.exists() && !wal_path.exists() && !shm_path.exists());

    std::fs::write(&sqlite_path, b"sqlite-only").unwrap();
    remove_sqlite_files_with_retry(&sqlite_path).await.unwrap();
    assert!(!sqlite_path.exists());
}

/// 验证持续占用与非共享冲突错误边界：
/// - `os error 32` 耗尽预算后必须停下并返回原错误，不无限自旋；
/// - 非 `os error 32`（如 `PermissionDenied`）必须在首次失败即返回，不做多余重试。
#[tokio::test]
async fn remove_sqlite_stops_on_exhausted_budget_or_non_sharing_error() {
    let mut attempts = 0usize;
    let mut sleeps = 0usize;
    let err = retry_on_sharing_violation(
        3,
        Duration::from_millis(1),
        || {
            attempts += 1;
            Err(std::io::Error::from_raw_os_error(
                WIN_ERROR_SHARING_VIOLATION,
            ))
        },
        |_| {
            sleeps += 1;
            async {}
        },
    )
    .await
    .unwrap_err();
    assert_eq!(err.raw_os_error(), Some(WIN_ERROR_SHARING_VIOLATION));
    assert_eq!(attempts, 3);
    assert_eq!(sleeps, 2);

    let mut non_sharing_attempts = 0usize;
    let mut non_sharing_sleeps = 0usize;
    let denied = retry_on_sharing_violation(
        5,
        Duration::from_millis(1),
        || {
            non_sharing_attempts += 1;
            Err(std::io::Error::from(std::io::ErrorKind::PermissionDenied))
        },
        |_| {
            non_sharing_sleeps += 1;
            async {}
        },
    )
    .await
    .unwrap_err();
    assert_eq!(denied.kind(), std::io::ErrorKind::PermissionDenied);
    assert_eq!(non_sharing_attempts, 1);
    assert_eq!(non_sharing_sleeps, 0);
}

/// 确认 `Db::close` 对真实重开库路径无残留占用：关闭后立即可在同一路径重开读写。
#[tokio::test(flavor = "multi_thread")]
async fn db_close_allows_immediate_reopen_without_residual_lock() {
    let tmp = tempfile::tempdir().unwrap();
    let sqlite_path = tmp.path().join("index.sqlite");
    let dev = vec![0x11u8; 32];

    let db = Db::open(&sqlite_path).await.unwrap();
    let album = db
        .create_shared_album("重开测试相册", Some(&dev), 1000)
        .await
        .unwrap();
    let rev_before = db.albums_rev().await.unwrap();
    db.close().await;

    let reopened = Db::open(&sqlite_path).await.unwrap();
    assert_eq!(reopened.albums_rev().await.unwrap(), rev_before);
    let list = reopened.list_albums().await.unwrap();
    assert_eq!(list.len(), 1);
    assert_eq!(list[0].album_id, album.album_id);
    reopened
        .create_shared_album("重开后写入", Some(&dev), 2000)
        .await
        .unwrap();
    assert_eq!(reopened.albums_rev().await.unwrap(), rev_before + 1);
    reopened.close().await;
}
