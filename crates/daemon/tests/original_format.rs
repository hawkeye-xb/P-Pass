//! 系统关联应用读原文件路径，不按浏览器的解码能力或文件体积筛选。

use std::sync::Arc;

use daemon::QueryEngine;
use transport::{Blobs, IrohTransport, TransportConfig};

async fn engine_with(
    root: &std::path::Path,
    file_name: &str,
    media_type: &str,
    bytes: &[u8],
) -> (QueryEngine, [u8; 32]) {
    let db = storage::Db::open_in_memory().await.unwrap();
    let library_root = root.join("library");
    let ing = core_index::Ingestor::new(db.clone(), library_root.clone());
    let src = root.join("stage.bin");
    std::fs::write(&src, bytes).unwrap();
    let hash = *blake3::hash(bytes).as_bytes();
    ing.ingest(&core_index::IncomingFile {
        src_path: src,
        file_name: file_name.into(),
        media_type: media_type.into(),
        src_device: vec![9u8; 32],
        capture_at_ms_hint: None,
    })
    .await
    .unwrap();
    let transport = IrohTransport::bind(TransportConfig::loopback(vec!["ppf/blobs/1".into()]))
        .await
        .unwrap();
    let blobs = Arc::new(
        Blobs::open(&transport, &root.join("blobs-store"))
            .await
            .unwrap(),
    );
    (QueryEngine::new(db, blobs, library_root), hash)
}

#[tokio::test(flavor = "multi_thread")]
async fn original_paths_preserve_formats_for_system_apps() {
    let cases = [
        ("a.jpg", "image/jpeg"),
        ("a.png", "image/png"),
        ("a.gif", "image/gif"),
        ("a.webp", "image/webp"),
        ("a.heic", "image/heic"),
        ("a.heif", "image/heif"),
        ("a.dng", "image/x-adobe-dng"),
        ("a.cr2", "image/x-canon-cr2"),
        ("a.tif", "image/tiff"),
        ("a.mp4", "video/mp4"),
    ];
    for (name, mime) in cases {
        let root = tempfile::tempdir().unwrap();
        let body = format!("fake-{name}").into_bytes();
        let (q, hash) = engine_with(root.path(), name, mime, &body).await;
        let path = q.asset_path(&hex::encode(hash)).await.unwrap();
        assert_eq!(path.file_name().unwrap(), name);
        assert_eq!(std::fs::read(path).unwrap(), body);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn system_open_path_does_not_apply_the_old_ipc_byte_cap() {
    const OLD_CAP: usize = 12 * 1024 * 1024;
    for size in [OLD_CAP, OLD_CAP + 1] {
        let root = tempfile::tempdir().unwrap();
        let (q, hash) = engine_with(root.path(), "large.jpg", "image/jpeg", &vec![7; size]).await;
        let path = q.asset_path(&hex::encode(hash)).await.unwrap();
        assert_eq!(std::fs::metadata(path).unwrap().len(), size as u64);
    }
}
