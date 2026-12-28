use super::*;
use sqlx::ConnectOptions;
use std::fs;
use std::sync::Arc;

const A: &str = "originals/a.jpg";
const MOV: &str = "originals/a.mov";
const B: &str = "originals/b/a.jpg";
const H: [u8; 32] = [1; 32];
struct Fixture {
    dir: tempfile::TempDir,
    check: Db,
    r: Reconcile,
    thumb: PathBuf,
}

impl Fixture {
    async fn new() -> Self {
        let dir = library_dir();
        let file = dir.path().join("index.db");
        let db = Db::open(&file).await.unwrap();
        let check = Db::open(&file).await.unwrap();
        let r = Reconcile::new(db, dir.path());
        let thumb = media_codec::thumb_paths(&r.thumbs_root, &H).all()[0].to_owned();
        fs::create_dir_all(thumb.parent().unwrap()).unwrap();
        fs::write(&thumb, b"thumb").unwrap();
        fs::create_dir_all(dir.path().join("originals/b")).unwrap();
        let f = Self {
            dir,
            check,
            r,
            thumb,
        };
        f.pair(1, A, MOV).await;
        f.source(A).await;
        fs::write(f.dir.path().join(MOV), b"movie").unwrap();
        f
    }
    async fn pair(&self, id: u8, still: &str, mov: &str) {
        for (n, path, mime) in [(id, still, "image/jpeg"), (id + 1, mov, "video/quicktime")] {
            self.check
                .insert_asset(&storage::Asset {
                    hash: vec![n; 32],
                    rel_path: path.into(),
                    media_type: mime.into(),
                    bytes: 10,
                    taken_at: None,
                    width: None,
                    height: None,
                    src_device: vec![9; 32],
                    added_at: 10,
                    thumb_state: 1,
                    duration_ms: None,
                    thumbhash: None,
                    meta_state: 0,
                })
                .await
                .unwrap();
        }
        self.check
            .upsert_asset_pair(&storage::AssetPair {
                pair_id: format!("live:{id}"),
                pair_kind: PairKind::LivePhoto,
                primary_hash: vec![id; 32],
                companion_hash: vec![id + 1; 32],
                src_device: vec![9; 32],
                created_at: 10,
            })
            .await
            .unwrap();
    }
    async fn source(&self, path: &str) {
        self.check
            .upsert_asset_source(&storage::AssetSource {
                hash: H.to_vec(),
                rel_path: path.into(),
                src_device: vec![9; 32],
                file_name: "a.jpg".into(),
                source_kind: "library".into(),
                source_album: None,
                added_at: 10,
            })
            .await
            .unwrap();
    }
    async fn retained(&self, path: &str) {
        assert_eq!(
            self.check.get_asset(&H).await.unwrap().unwrap().rel_path,
            path
        );
        assert!(self
            .check
            .list_distinct_source_rel_paths(&H)
            .await
            .unwrap()
            .iter()
            .any(|p| p == path));
        assert_eq!(
            self.check
                .get_pair_by_primary(&H)
                .await
                .unwrap()
                .unwrap()
                .pair_id,
            "live:1"
        );
        assert_eq!(fs::read(&self.thumb).unwrap(), b"thumb");
        assert!(self
            .check
            .list_tombstones_for_asset(&H)
            .await
            .unwrap()
            .is_empty());
        assert_eq!(self.r.total_removed(), 0);
    }
    fn deny(&mut self, path: &'static str, at: usize) -> Arc<AtomicUsize> {
        let calls = Arc::new(AtomicUsize::new(0));
        let count = calls.clone();
        self.r.probe = Arc::new(move |p| {
            if p.ends_with(path) && count.fetch_add(1, Ordering::Relaxed) == at {
                return Err(std::io::ErrorKind::PermissionDenied.into());
            }
            p.try_exists()
        });
        calls
    }
}

#[tokio::test]
async fn inv2481_primary() {
    for at in [0, 1] {
        let mut f = Fixture::new().await;
        let calls = f.deny(A, at);
        assert_eq!(f.r.run_once().await.removed, 0);
        f.retained(A).await;
        assert_eq!(calls.load(Ordering::Relaxed), at + 1);
    }
}
#[tokio::test]
async fn inv2481_secondary() {
    let mut f = Fixture::new().await;
    f.source(B).await;
    fs::write(f.dir.path().join(A), b"still").unwrap();
    f.deny(B, 0);
    assert_eq!(f.r.run_once().await.removed, 0);
    f.retained(A).await;
    assert_eq!(
        f.check
            .list_distinct_source_rel_paths(&H)
            .await
            .unwrap()
            .len(),
        2
    );
}
#[tokio::test]
async fn inv2481_candidate() {
    let mut f = Fixture::new().await;
    f.source(B).await;
    f.r.candidate = |_| Err(std::io::ErrorKind::PermissionDenied.into());
    assert_eq!(f.r.run_once().await.removed, 0);
    f.retained(A).await;
}
#[tokio::test]
async fn inv2481_confirmed() {
    let f = Fixture::new().await;
    assert_eq!(f.r.run_once().await.removed, 1);
    assert_eq!(f.r.run_once().await.removed, 0);
    assert_eq!(f.r.total_removed(), 1);
    assert!(f.check.get_asset(&H).await.unwrap().is_none());
    assert_eq!(f.check.count_asset_pairs().await.unwrap(), 0);
    assert!(!f.thumb.try_exists().unwrap());
    let rows = f.check.list_tombstones_for_asset(&H).await.unwrap();
    assert_eq!(rows.len(), 1);
    let e = &rows[0].entry;
    assert_eq!(e.reason, "external_delete");
    assert!(e.discoverer.is_none());
    assert_eq!(
        e.payload.as_deref(),
        Some(r#"{"relPath":"originals/a.jpg"}"#)
    );
}
#[tokio::test]
async fn inv2481_promoted() {
    let mut f = Fixture::new().await;
    let gate = Arc::new(tokio::sync::Barrier::new(2));
    f.r.before_delete = Some(gate.clone());
    let race = async {
        gate.wait().await;
        fs::write(f.dir.path().join(B), b"still").unwrap();
        assert_eq!(f.check.promote_asset_path(&H, A, B).await.unwrap(), 1);
        gate.wait().await;
    };
    let (report, ()) = tokio::join!(f.r.run_once(), race);
    assert_eq!(report.removed, 0);
    f.retained(B).await;
}
#[tokio::test]
async fn inv2481_rollback() {
    for action in ["RAISE(ABORT,'reject')", "RAISE(IGNORE)"] {
        let f = Fixture::new().await;
        let mut conn = sqlx::sqlite::SqliteConnectOptions::new()
            .filename(f.dir.path().join("index.db"))
            .connect()
            .await
            .unwrap();
        let sql = format!(
            "CREATE TRIGGER reject BEFORE INSERT ON audit_tombstone BEGIN SELECT {action}; END"
        );
        sqlx::query(sqlx::AssertSqlSafe(sql))
            .execute(&mut conn)
            .await
            .unwrap();
        assert_eq!(f.r.run_once().await.removed, 0);
        f.retained(A).await;
    }
}
#[tokio::test]
async fn inv2481_watcher() {
    let mut f = Fixture::new().await;
    let calls = f.deny(A, 0);
    assert_eq!(f.r.watch_root().await, 0);
    assert_eq!(calls.load(Ordering::Relaxed), 1);
    f.retained(A).await;
}
#[tokio::test]
async fn inv2481_pair_errors() {
    for bad in [A, MOV] {
        let f = Fixture::new().await;
        let root = f.dir.path();
        fs::write(root.join(A), b"still").unwrap();
        // 目录能通过初查，但无法当媒体读取；另一端提供 CID，不能把错误当无 CID。
        fs::remove_file(root.join(bad)).unwrap();
        fs::create_dir(root.join(bad)).unwrap();
        let jpeg = make_apple_exif_jpeg_with_cid("77777777-8888-9999-AAAA-BBBBBBBBBBBB");
        let mov = make_qt_mov_with_cid(Some("11111111-2222-3333-4444-555555555555"), b"mov");
        if bad == A {
            fs::write(root.join(MOV), &mov).unwrap();
        } else {
            fs::write(root.join(A), &jpeg).unwrap();
        }
        f.pair(3, "originals/c.jpg", "originals/c.mov").await;
        fs::write(root.join("originals/c.jpg"), jpeg).unwrap();
        fs::write(root.join("originals/c.mov"), mov).unwrap();
        assert_eq!(f.r.run_once().await.removed, 0);
        f.retained(A).await;
        assert!(f
            .check
            .get_pair_by_primary(&[3; 32])
            .await
            .unwrap()
            .is_none());
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn moved_with_unreadable_partner_still_audits_and_retries_after_reopen() {
    let f = Fixture::new().await;
    let root = f.dir.path();
    let moved = "originals/b/new.mov";
    fs::rename(root.join(MOV), root.join(moved)).unwrap();
    let hash = core_index::hash_file(&root.join(moved)).unwrap().to_vec();
    let mut asset = f.check.get_asset(&[2; 32]).await.unwrap().unwrap();
    f.check.delete_asset(&asset.hash).await.unwrap();
    asset.hash = hash.clone();
    f.check.insert_asset(&asset).await.unwrap();
    f.check
        .upsert_asset_pair(&storage::AssetPair {
            pair_id: "explicit".into(),
            pair_kind: PairKind::LivePhoto,
            primary_hash: H.to_vec(),
            companion_hash: hash,
            src_device: vec![9; 32],
            created_at: 10,
        })
        .await
        .unwrap();
    fs::create_dir(root.join(A)).unwrap();
    let incoming = core_index::IncomingFile {
        src_path: root.join(moved),
        file_name: "new.mov".into(),
        media_type: "video/quicktime".into(),
        src_device: vec![9; 32],
        capture_at_ms_hint: None,
    };
    let ing = core_index::Ingestor::new(f.check.clone(), root);
    assert_eq!(
        ing.ingest(&incoming).await.unwrap(),
        core_index::IngestOutcome::Moved(moved.into())
    );
    assert!(f
        .check
        .list_audit(10)
        .await
        .unwrap()
        .iter()
        .any(|r| r.entry.kind == "asset.relocated"));
    assert_eq!(f.check.count_asset_pairs().await.unwrap(), 1);
    fs::remove_dir(root.join(A)).unwrap();
    fs::write(root.join(A), b"still").unwrap();
    Reconcile::new(Db::open(&root.join("index.db")).await.unwrap(), root)
        .run_once()
        .await;
    assert_eq!(f.check.count_asset_pairs().await.unwrap(), 0);
}

#[tokio::test]
async fn protected_move_rechecks_explicit_pair_after_recovery() {
    let mut f = Fixture::new().await;
    let root = f.dir.path();
    let mut pair = f.check.get_pair_by_primary(&H).await.unwrap().unwrap();
    f.check.delete_asset_pair(&pair.pair_id).await.unwrap();
    pair.pair_id = "explicit".into();
    f.check.upsert_asset_pair(&pair).await.unwrap();
    fs::write(root.join(B), b"still").unwrap();
    f.check.promote_asset_path(&H, A, B).await.unwrap();
    f.deny(B, 0);
    f.r.run_once().await;
    assert_eq!(f.check.count_asset_pairs().await.unwrap(), 1);
    f.r.run_once().await;
    assert_eq!(f.check.count_asset_pairs().await.unwrap(), 0);
}

#[tokio::test]
async fn stale_probe_cannot_clear_newer_move() {
    let f = Fixture::new().await;
    f.check.promote_asset_path(&H, A, B).await.unwrap();
    let old = f
        .check
        .list_asset_pairs_with_paths()
        .await
        .unwrap()
        .pop()
        .unwrap();
    assert!(old.move_token.is_some());
    f.check.promote_asset_path(&H, B, A).await.unwrap();
    assert!(!f.check.finish_pair_check(&old, false).await.unwrap());
    let current = f
        .check
        .list_asset_pairs_with_paths()
        .await
        .unwrap()
        .pop()
        .unwrap();
    assert_ne!(old.move_token, current.move_token);
    assert!(current.move_token.is_some());
    fs::write(f.dir.path().join(A), b"still").unwrap();
    f.r.run_once().await;
    assert!(f.check.list_asset_pairs_with_paths().await.unwrap()[0]
        .move_token
        .is_none());
}
