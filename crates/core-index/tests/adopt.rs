//! IDX-01 验收：`adopt_orphans` 是 ADR-006 缺失的那一半——「文件在、索引
//! 行没了 → 补回来」，而且**不许清表**。
//!
//! 与 `rebuild.rs`（T-012）的分工：那边守的是「清表重建能逐字段复原」，
//! 这边守的是「增量收编不碰已在册的行」。两套判据都要在，因为它们现在
//! 共用同一个扫描循环——哪天有人为了让其中一条过而改动循环，另一条会
//! 当场拦住。

use std::path::Path;

use core_index::{adopt_orphans, hash_file};
use storage::{Asset, Db};

const LOCAL: [u8; 32] = [0xcc; 32];

fn write(root: &Path, rel: &str, content: &[u8]) -> std::path::PathBuf {
    let p = root.join(rel);
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(&p, content).unwrap();
    p
}

async fn setup() -> (tempfile::TempDir, Db) {
    (
        tempfile::tempdir().unwrap(),
        Db::open_in_memory().await.unwrap(),
    )
}

/// 本卡的核心判据：索引空了、文件还在 → 收编必须把它们全部找回来，
/// 且归属从 `originals/<64hex>/` 反推，而不是一律记成本机。
#[tokio::test(flavor = "multi_thread")]
async fn orphans_on_disk_come_back_with_their_original_owner() {
    let (dir, db) = setup().await;
    let root = dir.path().join("library");
    let dev = "ab".repeat(32);
    write(&root, &format!("originals/{dev}/2026/09/a.jpg"), b"aaa");
    write(&root, &format!("originals/{dev}/2026/09/b.jpg"), b"bbb");
    write(&root, "originals/hand-dropped.jpg", b"ccc");

    let report = adopt_orphans(&db, &root, &LOCAL).await.unwrap();

    assert_eq!(report.adopted, 3);
    assert_eq!(report.already_indexed, 0);
    let page = db.timeline_page(None, 10).await.unwrap();
    assert_eq!(page.assets.len(), 3);
    let owners: Vec<Vec<u8>> = page.assets.iter().map(|a| a.src_device.clone()).collect();
    assert_eq!(
        owners.iter().filter(|o| *o == &LOCAL.to_vec()).count(),
        1,
        "只有不在 <deviceId>/ 布局里的那一个算本机（与 rebuild 同一口径）"
    );
}

/// 反证②的单元版：收编跑第二遍不能改动第一遍留下的任何字段。
/// 若有人把 `adopt_orphans` 实现成 clear+rebuild，`added_at` 会变，这条必红。
#[tokio::test(flavor = "multi_thread")]
async fn a_second_pass_is_a_no_op_and_rewrites_nothing() {
    let (dir, db) = setup().await;
    let root = dir.path().join("library");
    let p = write(&root, "originals/a.jpg", b"aaa");
    let hash = hash_file(&p).unwrap().to_vec();

    assert_eq!(adopt_orphans(&db, &root, &LOCAL).await.unwrap().adopted, 1);
    let first = db.get_asset(&hash).await.unwrap().unwrap();

    let second = adopt_orphans(&db, &root, &LOCAL).await.unwrap();
    assert_eq!(second.adopted, 0, "第二遍没有新东西可收");
    assert_eq!(second.already_indexed, 1);

    let after = db.get_asset(&hash).await.unwrap().unwrap();
    assert_eq!(after.added_at, first.added_at, "added_at 不许被重写");
    assert_eq!(after.rel_path, first.rel_path);
    assert_eq!(after.thumb_state, first.thumb_state);
}

/// 已有行必须原封不动，只补缺的那一条——这是「不清表」最直接的表述。
#[tokio::test(flavor = "multi_thread")]
async fn existing_rows_survive_untouched_while_the_missing_one_is_added() {
    let (dir, db) = setup().await;
    let root = dir.path().join("library");
    let kept = write(&root, "originals/kept.jpg", b"kept");
    write(&root, "originals/missing.jpg", b"missing");
    let kept_hash = hash_file(&kept).unwrap().to_vec();
    db.insert_asset(&Asset {
        hash: kept_hash.clone(),
        rel_path: "originals/kept.jpg".into(),
        media_type: "image/jpeg".into(),
        bytes: 4,
        taken_at: Some(999),
        width: Some(1920),
        height: Some(1080),
        src_device: vec![7u8; 32],
        added_at: 4242,
        thumb_state: 1,
        duration_ms: None,
        thumbhash: None,
        meta_state: 0,
    })
    .await
    .unwrap();

    let report = adopt_orphans(&db, &root, &LOCAL).await.unwrap();

    assert_eq!(report.adopted, 1);
    assert_eq!(report.already_indexed, 1);
    let row = db.get_asset(&kept_hash).await.unwrap().unwrap();
    assert_eq!(
        (row.added_at, row.width, row.height, row.thumb_state),
        (4242, Some(1920), Some(1080), 1),
        "在册行的每个字段都不许动"
    );
    assert_eq!(row.src_device, vec![7u8; 32], "归属也不许被反推覆盖");
}

/// WATCH-07 的噪声纪律：这个函数每小时跑一轮，稳态就是一条都没收。
/// 那种情况写审计 = 每小时刷一行屏。只有真收编了才准记。
#[tokio::test(flavor = "multi_thread")]
async fn an_empty_pass_writes_no_audit_row() {
    let (dir, db) = setup().await;
    let root = dir.path().join("library");
    write(&root, "originals/a.jpg", b"aaa");

    adopt_orphans(&db, &root, &LOCAL).await.unwrap();
    let after_first = db.list_audit(50).await.unwrap();
    assert_eq!(
        after_first
            .iter()
            .filter(|r| r.entry.kind == "index.adopted")
            .count(),
        1,
        "真收编了就该留一条痕"
    );

    adopt_orphans(&db, &root, &LOCAL).await.unwrap();
    let after_second = db.list_audit(50).await.unwrap();
    assert_eq!(
        after_second
            .iter()
            .filter(|r| r.entry.kind == "index.adopted")
            .count(),
        1,
        "空跑一轮不许再加一行——否则每小时刷屏"
    );
}

/// 磁盘上两份相同内容只占一行，且计入 `already_indexed` 而不是 `adopted`
/// （字典序在前的那份赢，与 rebuild 同一规则）。
#[tokio::test(flavor = "multi_thread")]
async fn duplicate_content_counts_as_already_indexed_not_adopted() {
    let (dir, db) = setup().await;
    let root = dir.path().join("library");
    write(&root, "originals/a.jpg", b"same");
    write(&root, "originals/z.jpg", b"same");

    let report = adopt_orphans(&db, &root, &LOCAL).await.unwrap();

    assert_eq!(report.adopted, 1);
    assert_eq!(report.already_indexed, 1);
    let page = db.timeline_page(None, 10).await.unwrap();
    assert_eq!(page.assets.len(), 1);
    assert_eq!(page.assets[0].rel_path, "originals/a.jpg");
}

/// IDX-03：收编一张尺寸可读的 JPEG，行里必须带**真实**像素尺寸。
///
/// 这条守的是「三层各自降级、合起来产出 `0×0`」的最上游那一层：
/// `index_missing_files` 曾把 `width`/`height` 直接写死 `None`，而同一个
/// 插入块里的 `taken_at` 是实算的——桌面库 121 张全 NULL 就是这么来的。
///
/// 7×3 是故意不对称的：宽高写反也会被这条当场抓住。
#[tokio::test(flavor = "multi_thread")]
async fn adopted_rows_carry_the_real_pixel_dimensions() {
    let (dir, db) = setup().await;
    let root = dir.path().join("library");
    let p = root.join("originals/wide.jpg");
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    image::RgbImage::new(7, 3).save(&p).unwrap();
    // 前提自检：文件本身的尺寸确实读得出来。缺了这句，下面的断言变红时
    // 分不清是产品码没写还是 fixture 根本不是张能解码的图。
    assert_eq!(
        image::image_dimensions(&p).unwrap(),
        (7, 3),
        "fixture 自身必须是一张尺寸读得出来的真图"
    );
    let hash = hash_file(&p).unwrap().to_vec();

    assert_eq!(adopt_orphans(&db, &root, &LOCAL).await.unwrap().adopted, 1);

    let row = db.get_asset(&hash).await.unwrap().unwrap();
    assert_eq!(
        (row.width, row.height),
        (Some(7), Some(3)),
        "收编进来的行必须带真实尺寸——写死 None 就是 IDX-03 的 0×0"
    );
}

/// IDX-03 的另一半：探不到尺寸时必须诚实地 `None`，不许兜成 `Some(0)`。
///
/// 视频与异体编码本来就没有 header-only 尺寸，那不是异常态；把它记成 0
/// 等于造一个「看起来像真数据的假数据」，比空着更糟（卡面原话）。
#[tokio::test(flavor = "multi_thread")]
async fn unprobeable_files_keep_honest_null_dimensions() {
    let (dir, db) = setup().await;
    let root = dir.path().join("library");
    let p = write(&root, "originals/clip.mp4", b"not really a video");
    let hash = hash_file(&p).unwrap().to_vec();

    assert_eq!(adopt_orphans(&db, &root, &LOCAL).await.unwrap().adopted, 1);

    let row = db.get_asset(&hash).await.unwrap().unwrap();
    assert_eq!(
        (row.width, row.height),
        (None, None),
        "探不到就是探不到，不许拿 0 充数"
    );
}

/// #1047 反证：0 字节文件（入库被杀留下的占位，或用户自己放的空文件）
/// 不得被收编成资产，也不得被删——删没有安全的判据。正常文件照常收编。
/// 去掉 `index_missing_files` 里的 `len == 0` 跳过，这条必红（asset 表会多出
/// 一条 bytes=0 的行）。
#[tokio::test(flavor = "multi_thread")]
async fn zero_byte_files_are_neither_adopted_nor_deleted() {
    let (dir, db) = setup().await;
    let root = dir.path().join("library");
    let dev = "ab".repeat(32);
    let empty = write(&root, &format!("originals/{dev}/2026/10/IMG_1.jpg"), b"");
    let users_empty = write(&root, "originals/我的相册/placeholder.jpg", b"");
    write(
        &root,
        &format!("originals/{dev}/2026/10/IMG_2.jpg"),
        b"real",
    );

    let report = adopt_orphans(&db, &root, &LOCAL).await.unwrap();

    assert_eq!(report.adopted, 1, "只收编有内容的那一个");
    assert_eq!(report.skipped_empty, 2);
    let page = db.timeline_page(None, 10).await.unwrap();
    assert_eq!(page.assets.len(), 1);
    assert!(
        page.assets.iter().all(|a| a.bytes > 0),
        "不得出现 bytes=0 的资产"
    );
    assert!(empty.exists() && users_empty.exists(), "0 字节文件不许被删");
}

/// #1044 B3：「什么算照片」只有一份口径（`core_index::media_kind`）。
/// Windows 资源管理器留下的 `Thumbs.db`/`desktop.ini`、用户随手放的
/// `notes.txt`、无扩展名文件都不是媒体，收编不许把它们变成照片墙上
/// 永远解不出的灰块。反证：去掉扫描里的 `media_kind` 过滤，这条收 5 个。
#[tokio::test(flavor = "multi_thread")]
async fn non_media_files_are_never_adopted() {
    let (dir, db) = setup().await;
    let root = dir.path().join("library");
    let dev = "ab".repeat(32);
    write(
        &root,
        &format!("originals/{dev}/2026/09/Thumbs.db"),
        b"thumbs cache",
    );
    write(
        &root,
        &format!("originals/{dev}/2026/09/desktop.ini"),
        b"[.ShellClassInfo]",
    );
    write(&root, "originals/notes.txt", b"shopping list");
    write(&root, "originals/noext", b"no extension");
    write(
        &root,
        &format!("originals/{dev}/2026/09/IMG_1.JPG"),
        b"real photo",
    );

    let report = adopt_orphans(&db, &root, &LOCAL).await.unwrap();

    assert_eq!(report.adopted, 1, "只收那张照片");
    let page = db.timeline_page(None, 10).await.unwrap();
    assert_eq!(page.assets.len(), 1);
    assert!(page.assets[0].rel_path.ends_with("IMG_1.JPG"));
    assert_eq!(page.assets[0].media_type, "image/jpeg");
}

/// #1044 追加拍板：svg/svgz/ico 不收编；tiff/avif/jxl/RAW 照收。
/// 反证：去掉 media.rs 里的排除表，这条收 7 个。
#[tokio::test(flavor = "multi_thread")]
async fn vector_images_and_icons_are_not_adopted_but_other_images_are() {
    let (dir, db) = setup().await;
    let root = dir.path().join("library");
    for (name, body) in [
        ("logo.svg", &b"<svg/>"[..]),
        ("logo.svgz", b"gz"),
        ("favicon.ico", b"ico"),
        ("scan.tiff", b"tiff"),
        ("a.avif", b"avif"),
        ("a.jxl", b"jxl"),
        ("a.raf", b"raf"),
    ] {
        write(&root, &format!("originals/{name}"), body);
    }

    let report = adopt_orphans(&db, &root, &LOCAL).await.unwrap();

    assert_eq!(report.adopted, 4);
    let page = db.timeline_page(None, 10).await.unwrap();
    let mut names: Vec<&str> = page.assets.iter().map(|a| a.rel_path.as_str()).collect();
    names.sort();
    assert_eq!(
        names,
        vec![
            "originals/a.avif",
            "originals/a.jxl",
            "originals/a.raf",
            "originals/scan.tiff"
        ]
    );
}
