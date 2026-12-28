use daemon::Reconcile;
use storage::{Asset, Db};

#[tokio::test]
async fn inv2481_parent_not_directory_is_not_confirmed_missing() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    std::fs::create_dir(root.join(daemon::library_location::LIBRARY_MARKER)).unwrap();
    std::fs::create_dir(root.join("originals")).unwrap();
    std::fs::write(root.join("originals/parent"), b"not a directory").unwrap();
    let path = "originals/parent/photo.jpg";
    // 部分系统将非目录父路径也报告为 NotFound；只验证真实的不确定错误。
    if matches!(root.join(path).try_exists(), Ok(false)) {
        return;
    }
    assert!(root.join(path).try_exists().is_err());
    let db = Db::open_in_memory().await.unwrap();
    db.insert_asset(&Asset {
        hash: vec![1; 32],
        rel_path: path.into(),
        media_type: "image/jpeg".into(),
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
    assert_eq!(Reconcile::new(db.clone(), root).run_once().await.removed, 0);
    assert!(db.get_asset(&[1; 32]).await.unwrap().is_some());
    assert!(db.list_tombstones(10).await.unwrap().is_empty());
}
