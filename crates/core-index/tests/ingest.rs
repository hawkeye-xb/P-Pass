//! T-011 acceptance: ingest lands files, dedups by content, audits, and
//! reports errors that name the failing path.

use std::fs;
use std::path::Path;

use core_index::{IncomingFile, IngestOutcome, Ingestor};
use storage::Db;
use time::{Date, Month, PrimitiveDateTime, Time, UtcOffset};

/// EXIF `DateTimeOriginal` 是**无时区的墙钟**。IDX-03（#330）起，没有
/// `OffsetTime*` 标签时 core-media 按 daemon 本机当前偏移解释它，而不再
/// 把裸值当 UTC。这里按**当前偏移推导**期望值（不是硬编 `+08:00`，也不
/// 是 `assume_utc()`），所以用例在任何 `TZ` 下都确定性通过。
fn exif_wall_clock_as_unix_ms(dt: PrimitiveDateTime) -> i64 {
    let local =
        UtcOffset::current_local_offset().expect("取不到本机 UTC 偏移，期望值无从推导——不许猜一个");
    dt.assume_offset(local).unix_timestamp() * 1000
}

const DEV_A: [u8; 32] = [0xaa; 32];
// Full NodeId as hex (§4.2 <deviceId>) — rebuild (T-012) must recover the
// complete 32-byte src_device from the directory name alone (ADR-006).
const DEV_DIR_A: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

mod common;
use common::jpeg_with_exif;

fn incoming(dir: &Path, name: &str, content: &[u8]) -> IncomingFile {
    let src = dir.join(format!("staging-{}", name.replace(['/', '\\'], "_")));
    fs::write(&src, content).unwrap();
    IncomingFile {
        src_path: src,
        file_name: name.into(),
        media_type: "image/jpeg".into(),
        src_device: DEV_A.to_vec(),
        capture_at_ms_hint: None,
    }
}

async fn setup() -> (tempfile::TempDir, Db, Ingestor) {
    let dir = tempfile::tempdir().unwrap();
    let db = Db::open_in_memory().await.unwrap();
    let ing = Ingestor::new(db.clone(), dir.path().join("library"));
    (dir, db, ing)
}

/// IDX-08 (#1010): a fake platform policy with the two names the issue
/// names. The real Windows rules live in `crates/platform`; core only has to
/// apply whatever policy it is handed, after its own traversal cleanup.
fn fake_windows_name(name: &str) -> String {
    match name {
        "a:b.jpg" => "a_b.jpg".into(),
        "CON.jpg" => "_CON.jpg".into(),
        other => other.into(),
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn platform_file_name_policy_rewrites_the_landed_name() {
    let dir = tempfile::tempdir().unwrap();
    let db = Db::open_in_memory().await.unwrap();
    let root = dir.path().join("library");
    let ing = Ingestor::new(db, root.clone()).with_file_name_sanitizer(Some(fake_windows_name));

    for (requested, expected, content) in [
        // A path-shaped request proves the policy runs on the last component,
        // not on the raw phone name.
        ("dir/a:b.jpg", "a_b.jpg", &b"fake policy a"[..]),
        ("CON.jpg", "_CON.jpg", &b"fake policy b"[..]),
    ] {
        let mut f = incoming(dir.path(), "safe.jpg", content);
        f.file_name = requested.into();
        let IngestOutcome::New(rel) = ing.ingest(&f).await.unwrap() else {
            panic!("expected New for {requested}");
        };
        assert!(
            rel.ends_with(&format!("/{expected}")),
            "requested={requested}, expected suffix /{expected}, got {rel}"
        );
        assert!(root.join(&rel).is_file(), "landed file missing: {rel}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn new_file_lands_moved_and_indexed() {
    let (dir, db, ing) = setup().await;
    let content = jpeg_with_exif("2024:05:06 07:08:09");
    let f = incoming(dir.path(), "IMG_1.jpg", &content);

    let outcome = ing.ingest(&f).await.unwrap();
    let IngestOutcome::New(rel) = outcome else {
        panic!("expected New, got {outcome:?}");
    };
    assert_eq!(rel, format!("originals/{DEV_DIR_A}/2024/05/IMG_1.jpg"));

    // Moved, not copied — staging file is gone, library file is identical.
    assert!(!f.src_path.exists(), "source must be moved away");
    let landed = fs::read(dir.path().join("library").join(&rel)).unwrap();
    assert_eq!(landed, content);

    let hash = blake3_of(&content);
    let asset = db.get_asset(&hash).await.unwrap().expect("indexed");
    assert_eq!(asset.rel_path, rel);
    assert_eq!(asset.bytes, content.len() as i64);
    assert_eq!(asset.thumb_state, 0, "thumbs are pending until T-013");
    assert_eq!(asset.src_device, DEV_A.to_vec());
}

#[tokio::test(flavor = "multi_thread")]
async fn exif_datetime_original_becomes_taken_at() {
    let (dir, db, ing) = setup().await;
    let content = jpeg_with_exif("2024:05:06 07:08:09");
    let f = incoming(dir.path(), "IMG_2.jpg", &content);
    ing.ingest(&f).await.unwrap();

    let expected = exif_wall_clock_as_unix_ms(PrimitiveDateTime::new(
        Date::from_calendar_date(2024, Month::May, 6).unwrap(),
        Time::from_hms(7, 8, 9).unwrap(),
    ));
    let asset = db.get_asset(&blake3_of(&content)).await.unwrap().unwrap();
    assert_eq!(asset.taken_at, Some(expected), "EXIF wins over mtime");
}

#[tokio::test(flavor = "multi_thread")]
async fn no_exif_falls_back_to_mtime() {
    let (dir, db, ing) = setup().await;
    let content = b"plain bytes, no exif".to_vec();
    let f = incoming(dir.path(), "note.bin", &content);
    let mtime = fs::metadata(&f.src_path).unwrap().modified().unwrap();
    let mtime_ms = mtime
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64;

    ing.ingest(&f).await.unwrap();
    let asset = db.get_asset(&blake3_of(&content)).await.unwrap().unwrap();
    assert_eq!(asset.taken_at, Some(mtime_ms));
}

// DESK-12 RED: a Flow-delivered file with no EXIF (e.g. a screenshot) must
// use the phone's own capture-time hint, NOT the local mtime — the mtime of
// a file exported by iroh-blobs is the export/ingest moment, not the real
// capture moment (real-device symptom: old photos landing in "this month").
// Content WITH EXIF is unaffected — the hint is a no-EXIF fallback only,
// asserted separately below.
#[tokio::test(flavor = "multi_thread")]
async fn no_exif_prefers_the_uploader_capture_hint_over_mtime() {
    let (dir, db, ing) = setup().await;
    let content = b"screenshot bytes, no exif".to_vec();
    let src = dir.path().join("staging-screenshot.png");
    fs::write(&src, &content).unwrap();
    // A capture time far from "now" — if this test passes with the ingest
    // wall-clock or the file's mtime instead, the assertion below fails.
    let hint_ms = PrimitiveDateTime::new(
        Date::from_calendar_date(2019, Month::March, 3).unwrap(),
        Time::from_hms(1, 2, 3).unwrap(),
    )
    .assume_utc()
    .unix_timestamp()
        * 1000;
    let f = IncomingFile {
        src_path: src,
        file_name: "screenshot.png".into(),
        media_type: "image/png".into(),
        src_device: DEV_A.to_vec(),
        capture_at_ms_hint: Some(hint_ms),
    };

    ing.ingest(&f).await.unwrap();
    let asset = db.get_asset(&blake3_of(&content)).await.unwrap().unwrap();
    assert_eq!(
        asset.taken_at,
        Some(hint_ms),
        "DESK-12: no-EXIF content must use the uploader's capture hint, not local mtime"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn exif_still_wins_over_an_uploader_capture_hint() {
    let (dir, db, ing) = setup().await;
    let content = jpeg_with_exif("2024:05:06 07:08:09");
    let src = dir.path().join("staging-exif-vs-hint.jpg");
    fs::write(&src, &content).unwrap();
    // A deliberately different hint — if EXIF is bypassed, this value would
    // win instead, and the assertion below (comparing to the EXIF-derived
    // timestamp) fails.
    let wrong_hint_ms = 1_000_000_000_000i64;
    let f = IncomingFile {
        src_path: src,
        file_name: "IMG_hint.jpg".into(),
        media_type: "image/jpeg".into(),
        src_device: DEV_A.to_vec(),
        capture_at_ms_hint: Some(wrong_hint_ms),
    };

    ing.ingest(&f).await.unwrap();
    let expected = exif_wall_clock_as_unix_ms(PrimitiveDateTime::new(
        Date::from_calendar_date(2024, Month::May, 6).unwrap(),
        Time::from_hms(7, 8, 9).unwrap(),
    ));
    let asset = db.get_asset(&blake3_of(&content)).await.unwrap().unwrap();
    assert_eq!(
        asset.taken_at,
        Some(expected),
        "DESK-12: EXIF must still win even when an uploader hint is present"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn same_content_different_name_is_duplicate_and_leaves_source() {
    let (dir, db, ing) = setup().await;
    let content = jpeg_with_exif("2023:01:02 03:04:05");
    let f1 = incoming(dir.path(), "a.jpg", &content);
    let f2 = incoming(dir.path(), "totally-different-name.jpg", &content);

    assert!(matches!(
        ing.ingest(&f1).await.unwrap(),
        IngestOutcome::New(_)
    ));
    assert_eq!(ing.ingest(&f2).await.unwrap(), IngestOutcome::Duplicate);

    // Duplicate writes nothing and leaves the caller's file alone.
    assert!(f2.src_path.exists(), "duplicate source must be untouched");
    let page = core_index::timeline_page(&db, None, 100).await.unwrap();
    assert_eq!(page.assets.len(), 1, "one content, one row");
}

#[tokio::test(flavor = "multi_thread")]
async fn watcher_recheck_of_the_recorded_file_is_not_an_audit_event() {
    // WATCH-07：备份管线 place() 落位后，watcher 会对同一路径再 ingest 一遍。
    // 这是「复检」不是事件——必须仍返回 Duplicate，但不许写 ingest.duplicate
    // 审计行（每个文件一条会把活动流刷屏）。
    // 反证：把 ingest.rs 里的 is_recorded_file 判定去掉，本测试立刻变红。
    let (dir, db, ing) = setup().await;
    let content = jpeg_with_exif("2024:05:06 07:08:09");
    let f = incoming(dir.path(), "IMG_1.jpg", &content);
    let IngestOutcome::New(rel) = ing.ingest(&f).await.unwrap() else {
        panic!("first ingest must be New");
    };

    // watcher 视角：对已经落位的库内文件再发起一次 ingest
    let recheck = IncomingFile {
        src_path: dir.path().join("library").join(&rel),
        file_name: "IMG_1.jpg".into(),
        media_type: "image/jpeg".into(),
        src_device: DEV_A.to_vec(),
        capture_at_ms_hint: None,
    };
    assert_eq!(
        ing.ingest(&recheck).await.unwrap(),
        IngestOutcome::Duplicate
    );

    let log = db.list_audit(10).await.unwrap();
    let kinds: Vec<&str> = log.iter().map(|r| r.entry.kind.as_str()).collect();
    assert_eq!(
        kinds,
        ["ingest.new"],
        "同一文件的复检不许产生审计行, got {kinds:?}"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn same_content_at_a_different_path_is_still_audited() {
    // WATCH-07 的行为保留守卫：用户在**另一个路径**放了一份同内容文件，
    // 这是真实发生的事，审计必须照记。
    let (dir, db, ing) = setup().await;
    let content = jpeg_with_exif("2023:01:02 03:04:05");
    ing.ingest(&incoming(dir.path(), "a.jpg", &content))
        .await
        .unwrap();
    ing.ingest(&incoming(dir.path(), "copy-elsewhere.jpg", &content))
        .await
        .unwrap();

    let log = db.list_audit(10).await.unwrap();
    let kinds: Vec<&str> = log.iter().map(|r| r.entry.kind.as_str()).collect();
    assert!(
        kinds.contains(&"ingest.duplicate"),
        "不同路径的重复内容必须记审计, got {kinds:?}"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn name_conflicts_get_dash_suffixes() {
    let (dir, _db, ing) = setup().await;
    // Three different contents, same file name, no EXIF (all land in the
    // mtime month — the same directory).
    let mut rels = Vec::new();
    for n in 0..3u8 {
        let f = incoming(dir.path(), &format!("v{n}/IMG_9.jpg"), &[n; 100]);
        let IngestOutcome::New(rel) = ing.ingest(&f).await.unwrap() else {
            panic!("distinct contents must all be New");
        };
        rels.push(rel);
    }
    let names: Vec<&str> = rels.iter().map(|r| r.rsplit('/').next().unwrap()).collect();
    assert_eq!(names, ["IMG_9.jpg", "IMG_9-1.jpg", "IMG_9-2.jpg"]);
}

#[tokio::test(flavor = "multi_thread")]
async fn ingest_is_audited_to_device_granularity() {
    let (dir, db, ing) = setup().await;
    let content = b"audited content".to_vec();
    ing.ingest(&incoming(dir.path(), "x.jpg", &content))
        .await
        .unwrap();
    ing.ingest(&incoming(dir.path(), "y.jpg", &content))
        .await
        .unwrap();

    let log = db.list_audit(10).await.unwrap();
    let kinds: Vec<&str> = log.iter().map(|r| r.entry.kind.as_str()).collect();
    assert!(kinds.contains(&"ingest.new"), "got {kinds:?}");
    assert!(kinds.contains(&"ingest.duplicate"), "got {kinds:?}");
    for r in &log {
        assert_eq!(
            r.entry.actor,
            Some(DEV_A.to_vec()),
            "product-path ops are attributed to the device"
        );
        assert_eq!(r.entry.target_hash, Some(blake3_of(&content).to_vec()));
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn missing_source_error_names_the_path() {
    let (dir, _db, ing) = setup().await;
    let f = IncomingFile {
        src_path: dir.path().join("does-not-exist.jpg"),
        file_name: "does-not-exist.jpg".into(),
        media_type: "image/jpeg".into(),
        src_device: DEV_A.to_vec(),
        capture_at_ms_hint: None,
    };
    let msg = ing.ingest(&f).await.unwrap_err().to_string();
    assert!(
        msg.contains("does-not-exist.jpg"),
        "human-readable error must name the file: {msg}"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn traversal_file_name_cannot_escape_library() {
    let (dir, _db, ing) = setup().await;
    let f = incoming(dir.path(), "../../escape.jpg", b"traversal attempt");
    let IngestOutcome::New(rel) = ing.ingest(&f).await.unwrap() else {
        panic!("expected New");
    };
    assert!(
        rel.ends_with("/escape.jpg") && !rel.contains(".."),
        "sanitized rel_path: {rel}"
    );
    assert!(dir.path().join("library").join(&rel).exists());
}

fn blake3_of(content: &[u8]) -> [u8; 32] {
    *blake3::hash(content).as_bytes()
}

// ---------------------------------------------------------------------------
// WATCH-03：hash 是身份，rel_path 只是当前住址。
// ---------------------------------------------------------------------------

#[tokio::test(flavor = "multi_thread")]
async fn move_inside_originals_repoints_the_row_in_place() {
    // 用户在 Finder 里把照片拖进自建目录 = 重新分类。库内位置由用户说了
    // 算，不搬回日期布局；索引改指新位置，行不删。
    let (dir, db, ing) = setup().await;
    let root = dir.path().join("library");
    let content = jpeg_with_exif("2024:05:06 07:08:09");
    let f1 = incoming(dir.path(), "IMG_M.jpg", &content);
    let IngestOutcome::New(rel) = ing.ingest(&f1).await.unwrap() else {
        panic!("first ingest must be New");
    };

    // 模拟 Finder 移动：文件搬到用户自建的相册目录。
    let album = root.join("originals/我的婚礼");
    fs::create_dir_all(&album).unwrap();
    let dest = album.join("IMG_M.jpg");
    fs::rename(root.join(&rel), &dest).unwrap();

    // watcher 在新位置又发现了这份内容。
    let f2 = IncomingFile {
        src_path: dest.clone(),
        file_name: "IMG_M.jpg".into(),
        media_type: "image/jpeg".into(),
        src_device: DEV_A.to_vec(),
        capture_at_ms_hint: None,
    };
    let outcome = ing.ingest(&f2).await.unwrap();
    assert_eq!(
        outcome,
        IngestOutcome::Moved("originals/我的婚礼/IMG_M.jpg".into()),
        "记录的住址空了 + 同内容在库内别处 = 移动，不是重复"
    );
    assert!(dest.exists(), "用户摆的位置不得被搬走");

    let page = core_index::timeline_page(&db, None, 100).await.unwrap();
    assert_eq!(page.assets.len(), 1, "移动不产生第二行");
    assert_eq!(page.assets[0].rel_path, "originals/我的婚礼/IMG_M.jpg");
}

#[tokio::test(flavor = "multi_thread")]
async fn reupload_of_an_externally_deleted_photo_lands_in_canonical_layout() {
    // 手机重传一张曾被外部删掉的照片：来源在库外（staging），按 canonical
    // 布局落位，而不是就地采纳。
    let (dir, db, ing) = setup().await;
    let root = dir.path().join("library");
    let content = jpeg_with_exif("2024:05:06 07:08:09");
    let f1 = incoming(dir.path(), "IMG_R.jpg", &content);
    let IngestOutcome::New(rel) = ing.ingest(&f1).await.unwrap() else {
        panic!("first ingest must be New");
    };
    fs::remove_file(root.join(&rel)).unwrap(); // 用户在 Finder 删了

    let f2 = incoming(dir.path(), "IMG_R.jpg", &content);
    let outcome = ing.ingest(&f2).await.unwrap();
    let IngestOutcome::Moved(new_rel) = outcome else {
        panic!("expected Moved, got {outcome:?}");
    };
    assert!(
        new_rel.starts_with(&format!("originals/{DEV_DIR_A}/")),
        "库外来源必须按日期布局落位，got {new_rel}"
    );
    assert!(root.join(&new_rel).exists(), "文件必须真的落到新位置");
    assert!(!f2.src_path.exists(), "staging 文件已被移走");

    let page = core_index::timeline_page(&db, None, 100).await.unwrap();
    assert_eq!(page.assets.len(), 1);
    assert_eq!(page.assets[0].rel_path, new_rel);
}

#[tokio::test(flavor = "multi_thread")]
async fn duplicate_stays_duplicate_while_the_recorded_file_is_present() {
    // 反向守卫：文件还在位时必须仍然是 Duplicate——否则 Moved 分支会把
    // 正常的重传路径吞掉，源文件被误移走。
    let (dir, _db, ing) = setup().await;
    let content = jpeg_with_exif("2022:03:04 05:06:07");
    let f1 = incoming(dir.path(), "IMG_D.jpg", &content);
    assert!(matches!(
        ing.ingest(&f1).await.unwrap(),
        IngestOutcome::New(_)
    ));
    let f2 = incoming(dir.path(), "IMG_D.jpg", &content);
    assert_eq!(ing.ingest(&f2).await.unwrap(), IngestOutcome::Duplicate);
    assert!(f2.src_path.exists(), "Duplicate 不得动来源文件");
}

// ---------------------------------------------------------------------------
// 2026-08-21 宽容落位 + 路径唯一性
// ---------------------------------------------------------------------------

#[tokio::test(flavor = "multi_thread")]
async fn a_file_already_inside_originals_is_adopted_where_it_lies() {
    // 用户在 Finder 里建了「我的婚礼」并把照片放进去 —— 我们只索引，不搬。
    let (dir, db, ing) = setup().await;
    let root = dir.path().join("library");
    let album = root.join("originals/我的婚礼");
    fs::create_dir_all(&album).unwrap();
    let placed = album.join("IMG_W.jpg");
    fs::write(&placed, jpeg_with_exif("2024:06:01 10:00:00")).unwrap();

    let outcome = ing
        .ingest(&IncomingFile {
            src_path: placed.clone(),
            file_name: "IMG_W.jpg".into(),
            media_type: "image/jpeg".into(),
            src_device: DEV_A.to_vec(),
            capture_at_ms_hint: None,
        })
        .await
        .unwrap();

    assert_eq!(
        outcome,
        IngestOutcome::New("originals/我的婚礼/IMG_W.jpg".into()),
        "库内文件就地采纳"
    );
    assert!(placed.exists(), "用户摆的位置不得被动");
    assert!(
        !root.join(format!("originals/{DEV_DIR_A}")).exists(),
        "不该为库内文件建 canonical 目录"
    );
    let page = core_index::timeline_page(&db, None, 10).await.unwrap();
    assert_eq!(page.assets[0].rel_path, "originals/我的婚礼/IMG_W.jpg");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_file_from_outside_still_lands_in_the_canonical_layout() {
    // 反向守卫：手机上传落在 staging（库外），必须由我们找个家——否则
    // 宽容落位会把「谁都不搬」当成默认，上传的文件永远留在中转区。
    let (dir, _db, ing) = setup().await;
    let f = incoming(
        dir.path(),
        "IMG_U.jpg",
        &jpeg_with_exif("2024:06:02 10:00:00"),
    );
    let IngestOutcome::New(rel) = ing.ingest(&f).await.unwrap() else {
        panic!("expected New");
    };
    assert!(
        rel.starts_with(&format!("originals/{DEV_DIR_A}/")),
        "库外来源必须按日期布局落位，got {rel}"
    );
    assert!(!f.src_path.exists(), "staging 文件已被移走");
}

#[tokio::test(flavor = "multi_thread")]
async fn editing_an_indexed_file_leaves_exactly_one_row_at_that_path() {
    // 用户在 Finder 里改了一张已入库的照片：内容变了 → hash 变了 → 在我们
    // 眼里是另一张照片。老那条行还指着同一个路径（文件存在，对账不会清它）
    // —— 必须让位，否则同一个文件被两条行占着，照片墙上出现两次，其中一张
    // 的缩略图取不出来（thumb 按 hash 存）。
    let (dir, db, ing) = setup().await;
    let root = dir.path().join("library");
    let originals = root.join("originals");
    fs::create_dir_all(&originals).unwrap();
    let path = originals.join("IMG_X.jpg");

    fs::write(&path, jpeg_with_exif("2024:06:03 10:00:00")).unwrap();
    let f = IncomingFile {
        src_path: path.clone(),
        file_name: "IMG_X.jpg".into(),
        media_type: "image/jpeg".into(),
        src_device: DEV_A.to_vec(),
        capture_at_ms_hint: None,
    };
    assert!(matches!(
        ing.ingest(&f).await.unwrap(),
        IngestOutcome::New(_)
    ));
    let first_hash = db.list_asset_paths().await.unwrap()[0].0.clone();

    // 就地编辑（内容变了，路径没变）。
    // 改内容（换个合法的 EXIF 时间即可——字节不同就是另一份内容）。
    fs::write(&path, jpeg_with_exif("2024:06:03 11:22:33")).unwrap();
    assert!(matches!(
        ing.ingest(&f).await.unwrap(),
        IngestOutcome::New(_)
    ));

    let rows = db.list_asset_paths().await.unwrap();
    assert_eq!(rows.len(), 1, "一个路径只能被一条索引行占用");
    assert_eq!(rows[0].1, "originals/IMG_X.jpg");
    assert_ne!(rows[0].0, first_hash, "留下的必须是新内容那条");
    // 审计如实记「原地被替换」，不是「外部删除」。
    let n: i64 = sqlx_count(&db, "asset.replaced_in_place").await;
    assert_eq!(n, 1, "让位必须留审计");
}

async fn sqlx_count(db: &Db, action: &str) -> i64 {
    db.list_audit(500)
        .await
        .unwrap()
        .iter()
        .filter(|r| r.entry.kind == action)
        .count() as i64
}

// ---------------------------------------------------------------------------
// #1044 B1（AUDIT-01）：Flow 入库只在两种例外写审计
// ---------------------------------------------------------------------------

/// Flow 一轮只写一条 `flow.round.finished`（由 daemon 路由手机事实写入），
/// 逐张的 `ingest.new` / `ingest.duplicate` 不进长期审计。
/// 反证：`ingest_flow` 退回全量审计，这条立刻变红。
#[tokio::test(flavor = "multi_thread")]
async fn flow_ingest_writes_no_per_item_audit_rows() {
    let (dir, db, ing) = setup().await;
    let content = jpeg_with_exif("2024:05:06 07:08:09");
    let first = ing
        .ingest_flow(&incoming(dir.path(), "IMG_F.jpg", &content))
        .await
        .unwrap();
    assert!(matches!(first, IngestOutcome::New(_)));
    let again = ing
        .ingest_flow(&incoming(dir.path(), "IMG_F2.jpg", &content))
        .await
        .unwrap();
    assert_eq!(again, IngestOutcome::Duplicate);

    let log = db.list_audit(10).await.unwrap();
    let kinds: Vec<&str> = log.iter().map(|r| r.entry.kind.as_str()).collect();
    assert!(kinds.is_empty(), "Flow 逐张入库不写审计, got {kinds:?}");
}

/// 例外①：手机重传一张「索引里有、文件已丢」的照片——文件重新落盘，
/// 这是数据层面真正发生的事，记 `asset.relocated`。
#[tokio::test(flavor = "multi_thread")]
async fn flow_reupload_of_a_lost_file_is_audited_as_relocated() {
    let (dir, db, ing) = setup().await;
    let root = dir.path().join("library");
    let content = jpeg_with_exif("2024:05:06 07:08:09");
    let IngestOutcome::New(rel) = ing
        .ingest_flow(&incoming(dir.path(), "IMG_R.jpg", &content))
        .await
        .unwrap()
    else {
        panic!("first ingest must be New");
    };
    fs::remove_file(root.join(&rel)).unwrap();

    let outcome = ing
        .ingest_flow(&incoming(dir.path(), "IMG_R.jpg", &content))
        .await
        .unwrap();
    assert!(
        matches!(outcome, IngestOutcome::Moved(_)),
        "got {outcome:?}"
    );
    assert_eq!(sqlx_count(&db, "asset.relocated").await, 1);
    assert_eq!(sqlx_count(&db, "ingest.new").await, 0);
}

/// 例外②：落位的路径被另一条（文件已不在的）行占着——老行让位，记
/// `asset.replaced_in_place`。
#[tokio::test(flavor = "multi_thread")]
async fn flow_landing_on_an_occupied_path_is_audited_as_replaced_in_place() {
    let (dir, db, ing) = setup().await;
    let root = dir.path().join("library");
    let IngestOutcome::New(rel) = ing
        .ingest_flow(&incoming(
            dir.path(),
            "IMG_P.jpg",
            &jpeg_with_exif("2024:05:06 07:08:09"),
        ))
        .await
        .unwrap()
    else {
        panic!("first ingest must be New");
    };
    fs::remove_file(root.join(&rel)).unwrap();

    // 同名、同拍摄时间、不同内容 → canonical 布局落到同一个路径。
    let outcome = ing
        .ingest_flow(&incoming(
            dir.path(),
            "IMG_P.jpg",
            &jpeg_with_exif("2024:05:06 07:08:09")
                .into_iter()
                .chain(*b"edit")
                .collect::<Vec<u8>>(),
        ))
        .await
        .unwrap();
    assert_eq!(outcome, IngestOutcome::New(rel));
    assert_eq!(sqlx_count(&db, "asset.replaced_in_place").await, 1);
    assert_eq!(sqlx_count(&db, "ingest.new").await, 0);
}

// ---------------------------------------------------------------------------
// M1 #2150：无扩展名 staging 文件魔数探测、EXIF 旋转宽高与 MP4 视频时长入库
// ---------------------------------------------------------------------------

/// 最小合规 JPEG（SOF0 指定原始像素 `raw_w × raw_h`，APP1 EXIF 写入 `Orientation`）。
fn jpeg_sof_with_orientation(raw_w: u16, raw_h: u16, orientation: u16) -> Vec<u8> {
    // Little-endian TIFF IFD0，仅 1 个标签 Orientation (0x0112, SHORT=3, count=1)。
    let mut tiff = Vec::new();
    tiff.extend_from_slice(b"II*\x00");
    tiff.extend_from_slice(&8u32.to_le_bytes());
    tiff.extend_from_slice(&1u16.to_le_bytes());
    tiff.extend_from_slice(&0x0112u16.to_le_bytes());
    tiff.extend_from_slice(&3u16.to_le_bytes());
    tiff.extend_from_slice(&1u32.to_le_bytes());
    tiff.extend_from_slice(&orientation.to_le_bytes());
    tiff.extend_from_slice(&0u16.to_le_bytes());
    tiff.extend_from_slice(&0u32.to_le_bytes());

    let mut app1_payload = b"Exif\x00\x00".to_vec();
    app1_payload.extend_from_slice(&tiff);
    let app1_len = (app1_payload.len() + 2) as u16;

    // SOF0 载荷：precision(1) + height(2 BE) + width(2 BE) + components(1) + comp1(3)
    let sof0_payload = [
        8u8,
        (raw_h >> 8) as u8,
        raw_h as u8,
        (raw_w >> 8) as u8,
        raw_w as u8,
        1,
        1,
        0x11,
        0,
    ];
    let sof0_len = (sof0_payload.len() + 2) as u16;

    let mut out = vec![0xFF, 0xD8, 0xFF, 0xE1];
    out.extend_from_slice(&app1_len.to_be_bytes());
    out.extend_from_slice(&app1_payload);
    out.extend_from_slice(&[0xFF, 0xC0]);
    out.extend_from_slice(&sof0_len.to_be_bytes());
    out.extend_from_slice(&sof0_payload);
    out.extend_from_slice(&[0xFF, 0xD9]);
    out
}

/// 最小合规 MP4（`ftypmp42` + `moov` 含 `mvhd` 时长与 90° 旋转矩阵 `tkhd`）。
fn mp4_rotated_90(raw_w: u16, raw_h: u16, duration_ms: u32) -> Vec<u8> {
    fn mp4_box(typ: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let len = (8 + payload.len()) as u32;
        let mut b = Vec::with_capacity(len as usize);
        b.extend_from_slice(&len.to_be_bytes());
        b.extend_from_slice(typ);
        b.extend_from_slice(payload);
        b
    }

    let mut ftyp = Vec::new();
    ftyp.extend_from_slice(b"mp42");
    ftyp.extend_from_slice(&0u32.to_be_bytes());
    ftyp.extend_from_slice(b"mp42isom");

    // mvhd v0: version/flags(4) + ctime(4) + mtime(4) + timescale(4) + duration(4) + rest(76)
    let mut mvhd = vec![0u8; 100];
    mvhd[12..16].copy_from_slice(&1000u32.to_be_bytes());
    mvhd[16..20].copy_from_slice(&duration_ms.to_be_bytes());

    // tkhd v0 (84 bytes): matrix at 40..76, width at 76..80 (16.16), height at 80..84 (16.16)
    let mut tkhd = vec![0u8; 84];
    tkhd[3] = 0x07; // track_enabled | in_movie | in_preview
                    // 90° CW matrix: a=0, b=1.0, u=0, c=-1.0, d=0, v=0, x=0, y=0, w=1.0 (2.30)
    tkhd[44..48].copy_from_slice(&0x0001_0000i32.to_be_bytes());
    tkhd[52..56].copy_from_slice(&(-0x0001_0000i32).to_be_bytes());
    tkhd[72..76].copy_from_slice(&0x4000_0000i32.to_be_bytes());
    tkhd[76..80].copy_from_slice(&(u32::from(raw_w) << 16).to_be_bytes());
    tkhd[80..84].copy_from_slice(&(u32::from(raw_h) << 16).to_be_bytes());

    let mut hdlr = vec![0u8; 24];
    hdlr[8..12].copy_from_slice(b"vide");
    let mdia = mp4_box(b"mdia", &mp4_box(b"hdlr", &hdlr));

    let mut trak_body = mp4_box(b"tkhd", &tkhd);
    trak_body.extend_from_slice(&mdia);
    let trak = mp4_box(b"trak", &trak_body);

    let mut moov_body = mp4_box(b"mvhd", &mvhd);
    moov_body.extend_from_slice(&trak);

    let mut out = mp4_box(b"ftyp", &ftyp);
    out.extend_from_slice(&mp4_box(b"moov", &moov_body));
    out
}

#[tokio::test(flavor = "multi_thread")]
async fn extensionless_staged_files_record_rotated_dimensions_and_video_duration() {
    // 复现生产 flow_delivery.rs 的 staged_path（如 `node-1-deadbeef`，无任何扩展名）：
    // 旧版 `image::image_dimensions` 只认扩展名，入库宽高恒为 NULL，视频也无时长。
    let (dir, db, ing) = setup().await;
    let staging_dir = dir.path().join("staging");
    fs::create_dir_all(&staging_dir).unwrap();

    // 1. 无扩展名竖拍 JPEG（原始 400×300，EXIF Orientation=6 → 入库应为 300×400）。
    let staged_jpg = staging_dir.join("node-1-photo-noext");
    let jpg_bytes = jpeg_sof_with_orientation(400, 300, 6);
    fs::write(&staged_jpg, &jpg_bytes).unwrap();
    let jpg_hash = *blake3::hash(&jpg_bytes).as_bytes();
    let out_jpg = ing
        .ingest_flow(&IncomingFile {
            src_path: staged_jpg,
            file_name: "IMG_9001.JPG".into(),
            media_type: "image/jpeg".into(),
            src_device: DEV_A.to_vec(),
            capture_at_ms_hint: Some(1_700_000_000_000),
        })
        .await
        .unwrap();
    assert!(matches!(out_jpg, IngestOutcome::New(_)));

    let stored_jpg = db.get_asset(&jpg_hash).await.unwrap().unwrap();
    assert_eq!(
        (stored_jpg.width, stored_jpg.height, stored_jpg.duration_ms),
        (Some(300), Some(400), None),
        "无扩展名竖拍照片必须按魔数与 EXIF Orientation=6 写入旋转后宽高"
    );

    // 2. 无扩展名竖拍 MP4（原始轨道 1920×1080，tkhd 90° 旋转矩阵，时长 4321ms → 1080×1920）。
    let staged_mp4 = staging_dir.join("node-2-video-noext");
    let mp4_bytes = mp4_rotated_90(1920, 1080, 4_321);
    fs::write(&staged_mp4, &mp4_bytes).unwrap();
    let mp4_hash = *blake3::hash(&mp4_bytes).as_bytes();
    let out_mp4 = ing
        .ingest_flow(&IncomingFile {
            src_path: staged_mp4,
            file_name: "VID_9002.MP4".into(),
            media_type: "video/mp4".into(),
            src_device: DEV_A.to_vec(),
            capture_at_ms_hint: Some(1_700_000_001_000),
        })
        .await
        .unwrap();
    assert!(matches!(out_mp4, IngestOutcome::New(_)));

    let stored_mp4 = db.get_asset(&mp4_hash).await.unwrap().unwrap();
    assert_eq!(
        (stored_mp4.width, stored_mp4.height, stored_mp4.duration_ms),
        (Some(1080), Some(1920), Some(4_321)),
        "无扩展名竖拍 MP4 必须写入 tkhd 旋转后宽高与毫秒时长"
    );

    // 3. rebuild 重建后与 ingest 逐字段一致。
    let fresh = Db::open_in_memory().await.unwrap();
    core_index::rebuild(&fresh, &dir.path().join("library"), &DEV_A)
        .await
        .unwrap();
    let reb_jpg = fresh.get_asset(&jpg_hash).await.unwrap().unwrap();
    let reb_mp4 = fresh.get_asset(&mp4_hash).await.unwrap().unwrap();
    assert_eq!(
        (reb_jpg.width, reb_jpg.height, reb_jpg.duration_ms),
        (Some(300), Some(400), None)
    );
    assert_eq!(
        (reb_mp4.width, reb_mp4.height, reb_mp4.duration_ms),
        (Some(1080), Some(1920), Some(4_321))
    );
}

// ---------------------------------------------------------------------------
// #2480（TC-CORE-038 / TC-CORE-039）：实盘内容核验、受限发布门闩与前置期望哈希
// ---------------------------------------------------------------------------

fn stage_confined_file(
    pinned: &platform::PinnedLibraryRoot,
    root: &Path,
    name: &str,
    bytes: &[u8],
) -> (
    platform::ConfinedDirHandle,
    fs::File,
    platform::PhysicalFileId,
    std::path::PathBuf,
) {
    let (staged_dir, _) = pinned
        .open_or_create_confined_dir(".ppf/flow-staging")
        .unwrap();
    let abs = root.join(".ppf/flow-staging").join(name);
    fs::write(&abs, bytes).unwrap();
    let (file, stat) = staged_dir.open_regular_file(name).unwrap();
    (staged_dir, file, stat.identity, abs)
}

#[tokio::test(flavor = "multi_thread")]
async fn tc_core_038_corrupt_placeholders_never_dedup_and_stay_untouched() {
    let (dir, db, ing) = setup().await;
    let root = dir.path().join("library");
    fs::create_dir_all(&root).unwrap();
    let pinned = platform::PinnedLibraryRoot::open(&root).unwrap();

    // 1) 0 字节坏件、等长改写坏件、同名目录占位三种损坏形态均不得被误判为 durable，
    //    补写时原占位一字不动，另名原子发布并晋升 asset.rel_path。
    for (idx, kind) in ["zero_bytes", "same_len_corrupt", "same_name_dir"]
        .into_iter()
        .enumerate()
    {
        let content = jpeg_with_exif(&format!("2024:05:0{} 08:00:00", idx + 1));
        let hash = blake3_of(&content);
        let file_name = format!("IMG_CORRUPT_{idx}.jpg");

        let (sd, sf, sid, abs) =
            stage_confined_file(&pinned, &root, &format!("stage-init-{idx}"), &content);
        let IngestOutcome::New(orig_rel) = ing
            .ingest_flow_expected_with_pair(
                &pinned,
                &sd,
                &format!("stage-init-{idx}"),
                sf,
                sid,
                hash,
                &IncomingFile {
                    src_path: abs,
                    file_name: file_name.clone(),
                    media_type: "image/jpeg".into(),
                    src_device: DEV_A.to_vec(),
                    capture_at_ms_hint: None,
                },
                &core_index::SourceHint::default(),
                None,
                None,
            )
            .await
            .unwrap()
        else {
            panic!("initial ingest must be New");
        };

        let orig_abs = root.join(&orig_rel);
        let mut expected_corrupt_bytes = Vec::new();
        match kind {
            "zero_bytes" => {
                fs::write(&orig_abs, b"").unwrap();
            }
            "same_len_corrupt" => {
                expected_corrupt_bytes = content.iter().map(|b| b ^ 0xFF).collect();
                assert_eq!(expected_corrupt_bytes.len(), content.len());
                fs::write(&orig_abs, &expected_corrupt_bytes).unwrap();
            }
            "same_name_dir" => {
                fs::remove_file(&orig_abs).unwrap();
                fs::create_dir_all(&orig_abs).unwrap();
                fs::write(orig_abs.join("keep.txt"), b"user-dir-content").unwrap();
            }
            _ => unreachable!(),
        }

        assert!(
            !ing.has_durable_copy(&hash).await.unwrap(),
            "{kind}: 损坏占位绝不得被判为 durable copy"
        );

        let (sd2, sf2, sid2, abs2) =
            stage_confined_file(&pinned, &root, &format!("stage-reup-{idx}"), &content);
        let outcome = ing
            .ingest_flow_expected_with_pair(
                &pinned,
                &sd2,
                &format!("stage-reup-{idx}"),
                sf2,
                sid2,
                hash,
                &IncomingFile {
                    src_path: abs2.clone(),
                    file_name: file_name.clone(),
                    media_type: "image/jpeg".into(),
                    src_device: DEV_A.to_vec(),
                    capture_at_ms_hint: None,
                },
                &core_index::SourceHint::default(),
                None,
                None,
            )
            .await
            .unwrap();
        let IngestOutcome::Moved(new_rel) = outcome else {
            panic!("{kind}: 补写必须返回 Moved(new_rel)，实得 {outcome:?}");
        };
        assert_ne!(new_rel, orig_rel, "{kind}: 必须落到新候选名而非覆盖原占位");
        assert!(!abs2.exists(), "{kind}: 本尝试暂存件必须按物理身份清掉");
        assert_eq!(
            core_index::hash_file(&root.join(&new_rel)).unwrap(),
            hash,
            "{kind}: 新落盘正本内容必须与源一致"
        );
        assert_eq!(
            db.get_asset(&hash).await.unwrap().unwrap().rel_path,
            new_rel
        );

        // 原坏占位一字未动。
        match kind {
            "zero_bytes" => assert_eq!(fs::read(&orig_abs).unwrap(), b""),
            "same_len_corrupt" => assert_eq!(fs::read(&orig_abs).unwrap(), expected_corrupt_bytes),
            "same_name_dir" => {
                assert!(orig_abs.is_dir());
                assert_eq!(
                    fs::read(orig_abs.join("keep.txt")).unwrap(),
                    b"user-dir-content"
                );
            }
            _ => unreachable!(),
        }
    }

    // 2) 完好原件：has_durable_copy == true，重复入库返回 Duplicate 且不写第二份正本。
    let intact = jpeg_with_exif("2024:05:09 09:00:00");
    let intact_hash = blake3_of(&intact);
    let (sd_i, sf_i, sid_i, abs_i) = stage_confined_file(&pinned, &root, "stage-intact-1", &intact);
    let IngestOutcome::New(intact_rel) = ing
        .ingest_flow_expected_with_pair(
            &pinned,
            &sd_i,
            "stage-intact-1",
            sf_i,
            sid_i,
            intact_hash,
            &IncomingFile {
                src_path: abs_i,
                file_name: "IMG_INTACT.jpg".into(),
                media_type: "image/jpeg".into(),
                src_device: DEV_A.to_vec(),
                capture_at_ms_hint: None,
            },
            &core_index::SourceHint::default(),
            None,
            None,
        )
        .await
        .unwrap()
    else {
        panic!("intact initial must be New");
    };
    assert!(ing.has_durable_copy(&intact_hash).await.unwrap());
    let (sd_i2, sf_i2, sid_i2, abs_i2) =
        stage_confined_file(&pinned, &root, "stage-intact-2", &intact);
    let dup = ing
        .ingest_flow_expected_with_pair(
            &pinned,
            &sd_i2,
            "stage-intact-2",
            sf_i2,
            sid_i2,
            intact_hash,
            &IncomingFile {
                src_path: abs_i2.clone(),
                file_name: "IMG_INTACT.jpg".into(),
                media_type: "image/jpeg".into(),
                src_device: DEV_A.to_vec(),
                capture_at_ms_hint: None,
            },
            &core_index::SourceHint::default(),
            None,
            None,
        )
        .await
        .unwrap();
    assert_eq!(dup, IngestOutcome::Duplicate);
    assert!(!abs_i2.exists(), "Duplicate 同样须清理本次暂存件");
    assert_eq!(
        db.get_asset(&intact_hash).await.unwrap().unwrap().rel_path,
        intact_rel
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn tc_core_038_staged_hash_mismatch_has_zero_side_effects() {
    let (dir, db, ing) = setup().await;
    let root = dir.path().join("library");
    fs::create_dir_all(&root).unwrap();
    let pinned = platform::PinnedLibraryRoot::open(&root).unwrap();

    let payload = jpeg_with_exif("2024:06:10 10:00:00");
    let wrong_expected = [0xEE; 32];
    let (sd, sf, sid, abs) = stage_confined_file(&pinned, &root, "stage-mismatch", &payload);
    // 旁路放置另一尝试的无关暂存件，证明失配清理绝不误删他人文件。
    let bystander = root.join(".ppf/flow-staging/bystander-other");
    fs::write(&bystander, b"do-not-touch").unwrap();

    let err = ing
        .ingest_flow_expected_with_pair(
            &pinned,
            &sd,
            "stage-mismatch",
            sf,
            sid,
            wrong_expected,
            &IncomingFile {
                src_path: abs.clone(),
                file_name: "IMG_MISMATCH.jpg".into(),
                media_type: "image/jpeg".into(),
                src_device: DEV_A.to_vec(),
                capture_at_ms_hint: None,
            },
            &core_index::SourceHint {
                source_kind: Some("library".into()),
                source_album: Some("ShouldNotExist".into()),
            },
            None,
            None,
        )
        .await
        .unwrap_err();
    assert!(
        matches!(err, core_index::IndexError::HashMismatch { .. }),
        "expected HashMismatch, got {err:?}"
    );
    assert!(
        !root.join("originals").exists(),
        "哈希失配前严禁创建任何 originals 目标目录"
    );
    assert!(!abs.exists(), "本尝试失配暂存件必须按物理身份回收");
    assert_eq!(fs::read(&bystander).unwrap(), b"do-not-touch");
    assert_eq!(db.count_assets().await.unwrap(), 0);
    assert!(db.list_albums().await.unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread")]
async fn tc_core_039_publish_gates_temp_swap_parent_move_and_dir_fsync_failure() {
    use std::sync::Arc;

    // 1) 同父目录替换临时名：发布前外人把 tmp_name 换成别的文件 → 必拒、0 发布、0 写库、外人文件不误删。
    {
        let (dir, db, ing) = setup().await;
        let root = dir.path().join("library");
        fs::create_dir_all(&root).unwrap();
        let pinned = platform::PinnedLibraryRoot::open(&root).unwrap();
        let payload = jpeg_with_exif("2024:07:01 10:00:00");
        let hash = blake3_of(&payload);
        let (sd, sf, sid, abs) = stage_confined_file(&pinned, &root, "stage-swap", &payload);

        let root_clone = root.clone();
        let hooks = core_index::PublishTestHooks {
            force_copy_fallback: true,
            before_rename: Some(Arc::new(move |dir_rel, tmp_name, _cand| {
                let target_dir = root_clone.join(dir_rel);
                let foreign = target_dir.join("foreign-swap.bin");
                fs::write(&foreign, b"attacker-bytes").unwrap();
                fs::rename(&foreign, target_dir.join(tmp_name)).unwrap();
            })),
            before_dir_fsync: None,
            before_copy_reserve: None,
        };
        let res = ing
            .ingest_flow_expected_with_pair(
                &pinned,
                &sd,
                "stage-swap",
                sf,
                sid,
                hash,
                &IncomingFile {
                    src_path: abs,
                    file_name: "IMG_SWAP.jpg".into(),
                    media_type: "image/jpeg".into(),
                    src_device: DEV_A.to_vec(),
                    capture_at_ms_hint: None,
                },
                &core_index::SourceHint::default(),
                None,
                Some(&hooks),
            )
            .await;
        assert!(res.is_err(), "同父目录替换临时名必须拒绝发布");
        assert_eq!(db.count_assets().await.unwrap(), 0);
        let month_dir = root.join(format!("originals/{DEV_DIR_A}/2024/07"));
        assert!(
            !month_dir.join("IMG_SWAP.jpg").exists(),
            "绝不得把被替换的临时文件发布为正式名"
        );
    }

    // 2) 发布前移动持有目录：严禁登记错路径、严禁留残余发布件。
    {
        let (dir, db, ing) = setup().await;
        let root = dir.path().join("library");
        fs::create_dir_all(&root).unwrap();
        let pinned = platform::PinnedLibraryRoot::open(&root).unwrap();
        let payload = jpeg_with_exif("2024:07:02 10:00:00");
        let hash = blake3_of(&payload);
        let (sd, sf, sid, abs) = stage_confined_file(&pinned, &root, "stage-move", &payload);

        let root_clone = root.clone();
        let moved_to = dir.path().join("moved-parent-elsewhere");
        let moved_clone = moved_to.clone();
        let root_clone2 = root.clone();
        let moved_clone2 = moved_to.clone();
        let hooks = core_index::PublishTestHooks {
            force_copy_fallback: true,
            before_rename: Some(Arc::new(move |dir_rel, _tmp_name, _cand| {
                let target_dir = root_clone.join(dir_rel);
                if target_dir.exists() && !moved_clone.exists() {
                    let _ = fs::rename(&target_dir, &moved_clone);
                }
            })),
            before_dir_fsync: Some(Arc::new(move |published_rel| {
                // Windows NTFS 在子临时文件句柄仍打开时拒绝移动父目录；
                // 此处临时写句柄刚释放、持有目录句柄仍在时补移父目录，验证可信根复核与按句柄回滚。
                if !moved_clone2.exists() {
                    if let Some((dir_rel, _)) = published_rel.rsplit_once('/') {
                        let target_dir = root_clone2.join(dir_rel);
                        if target_dir.exists() {
                            fs::rename(&target_dir, &moved_clone2)?;
                        }
                    }
                }
                Ok(())
            })),
            before_copy_reserve: None,
        };
        let res = ing
            .ingest_flow_expected_with_pair(
                &pinned,
                &sd,
                "stage-move",
                sf,
                sid,
                hash,
                &IncomingFile {
                    src_path: abs,
                    file_name: "IMG_MOVED_DIR.jpg".into(),
                    media_type: "image/jpeg".into(),
                    src_device: DEV_A.to_vec(),
                    capture_at_ms_hint: None,
                },
                &core_index::SourceHint::default(),
                None,
                Some(&hooks),
            )
            .await;
        assert!(moved_to.exists(), "测试必须实际移走持有目录，避免假绿");
        assert!(res.is_err(), "发布前移动持有目录必须被可信根复核拦截");
        assert_eq!(db.count_assets().await.unwrap(), 0);
        assert!(
            !moved_to.join("IMG_MOVED_DIR.jpg").exists(),
            "回滚必须经持有目录句柄按物理身份回收本次发布对象"
        );
    }

    // 3) 发布后父目录 fsync 失败：必须回滚刚发布的文件且 0 写库。
    {
        let (dir, db, ing) = setup().await;
        let root = dir.path().join("library");
        fs::create_dir_all(&root).unwrap();
        let pinned = platform::PinnedLibraryRoot::open(&root).unwrap();
        let payload = jpeg_with_exif("2024:07:03 10:00:00");
        let hash = blake3_of(&payload);
        let (sd, sf, sid, abs) = stage_confined_file(&pinned, &root, "stage-fsync", &payload);

        let hooks = core_index::PublishTestHooks {
            force_copy_fallback: true,
            before_rename: None,
            before_dir_fsync: Some(Arc::new(|_rel| {
                Err(std::io::Error::other("injected parent dir fsync failure"))
            })),
            before_copy_reserve: None,
        };
        let res = ing
            .ingest_flow_expected_with_pair(
                &pinned,
                &sd,
                "stage-fsync",
                sf,
                sid,
                hash,
                &IncomingFile {
                    src_path: abs,
                    file_name: "IMG_FSYNC.jpg".into(),
                    media_type: "image/jpeg".into(),
                    src_device: DEV_A.to_vec(),
                    capture_at_ms_hint: None,
                },
                &core_index::SourceHint::default(),
                None,
                Some(&hooks),
            )
            .await;
        assert!(res.is_err(), "父目录 fsync 失败必须中止且不落库");
        assert_eq!(db.count_assets().await.unwrap(), 0);
        let month_dir = root.join(format!("originals/{DEV_DIR_A}/2024/07"));
        assert!(
            !month_dir.join("IMG_FSYNC.jpg").exists(),
            "父目录 fsync 失败后必须按物理身份回滚已发布文件"
        );
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn tc_core_039_preserves_live_photo_companion_alignment_direct_priority_and_source_promotion()
{
    let (dir, db, ing) = setup().await;
    let root = dir.path().join("library");
    fs::create_dir_all(&root).unwrap();
    let pinned = platform::PinnedLibraryRoot::open(&root).unwrap();

    // 1) Live Photo 伴随件损坏补写时，仍保留与主静图同目录、同词干对齐规则（不覆盖旧坏占位）。
    let still = jpeg_with_exif("2024:08:01 12:00:00");
    let still_hash = blake3_of(&still);
    let IngestOutcome::New(still_rel) = ing
        .ingest_flow(&incoming(dir.path(), "LIVE_01.JPG", &still))
        .await
        .unwrap()
    else {
        panic!("still must be New");
    };
    let mov = mp4_rotated_90(1080, 1920, 1800);
    let mov_hash = blake3_of(&mov);
    let pair_hint = core_index::PairHint {
        pair_id: Some("live:pair-align".into()),
        pair_kind: storage::PairKind::LivePhoto,
        peer_hash: still_hash.to_vec(),
        self_is_companion: true,
    };
    let (sd1, sf1, sid1, abs1) = stage_confined_file(&pinned, &root, "stage-mov-1", &mov);
    let IngestOutcome::New(mov_rel) = ing
        .ingest_flow_expected_with_pair(
            &pinned,
            &sd1,
            "stage-mov-1",
            sf1,
            sid1,
            mov_hash,
            &IncomingFile {
                src_path: abs1,
                file_name: "OTHER_NAME.MOV".into(),
                media_type: "video/quicktime".into(),
                src_device: DEV_A.to_vec(),
                capture_at_ms_hint: Some(1_700_000_000_000),
            },
            &core_index::SourceHint::default(),
            Some(&pair_hint),
            None,
        )
        .await
        .unwrap()
    else {
        panic!("mov must be New");
    };
    let still_parent = Path::new(&still_rel).parent().unwrap();
    assert_eq!(Path::new(&mov_rel).parent().unwrap(), still_parent);
    assert!(mov_rel.ends_with("/LIVE_01.MOV"), "got {mov_rel}");

    // 将伴随件原地改坏（等长），再次入库须保留同目录对齐（LIVE_01-1.MOV），且原坏占位不动。
    let corrupt_mov: Vec<u8> = mov.iter().map(|b| b ^ 0xAA).collect();
    fs::write(root.join(&mov_rel), &corrupt_mov).unwrap();
    let (sd2, sf2, sid2, abs2) = stage_confined_file(&pinned, &root, "stage-mov-2", &mov);
    let IngestOutcome::Moved(mov_rel_2) = ing
        .ingest_flow_expected_with_pair(
            &pinned,
            &sd2,
            "stage-mov-2",
            sf2,
            sid2,
            mov_hash,
            &IncomingFile {
                src_path: abs2,
                file_name: "OTHER_NAME.MOV".into(),
                media_type: "video/quicktime".into(),
                src_device: DEV_A.to_vec(),
                capture_at_ms_hint: Some(1_700_000_000_000),
            },
            &core_index::SourceHint::default(),
            Some(&pair_hint),
            None,
        )
        .await
        .unwrap()
    else {
        panic!("corrupt companion backfill must be Moved");
    };
    assert_eq!(Path::new(&mov_rel_2).parent().unwrap(), still_parent);
    assert!(mov_rel_2.ends_with("/LIVE_01-1.MOV"), "got {mov_rel_2}");
    assert_eq!(fs::read(root.join(&mov_rel)).unwrap(), corrupt_mov);

    // 2) 直接 db.get_asset(hash) 优先于 alias_target(hash)；且 asset_source 存活候选可经 promote_asset_path 晋升。
    let direct_bytes = jpeg_with_exif("2024:08:02 12:00:00");
    let direct_hash = blake3_of(&direct_bytes);
    let alias_bytes = jpeg_with_exif("2024:08:03 12:00:00");
    let alias_hash = blake3_of(&alias_bytes);
    let IngestOutcome::New(direct_rel) = ing
        .ingest_flow(&incoming(dir.path(), "DIRECT.JPG", &direct_bytes))
        .await
        .unwrap()
    else {
        panic!("direct must be New");
    };
    let alias_rel = "originals/alias_target.jpg";
    fs::write(root.join(alias_rel), &alias_bytes).unwrap();
    let direct_row = db.get_asset(&direct_hash).await.unwrap().unwrap();
    let alias_row = storage::Asset {
        hash: alias_hash.to_vec(),
        rel_path: alias_rel.into(),
        media_type: "image/jpeg".into(),
        bytes: alias_bytes.len() as i64,
        taken_at: Some(1),
        width: None,
        height: None,
        src_device: DEV_A.to_vec(),
        added_at: 2,
        thumb_state: 0,
        duration_ms: None,
        thumbhash: None,
        meta_state: 0,
    };
    // 建立 direct_hash -> alias_hash 别名后再补回 direct_row，制造两者并存场景。
    db.supersede_asset(&direct_hash, &alias_row, "staged-unused", 2)
        .await
        .unwrap();
    db.clear_pending_swap(&alias_hash).await.unwrap();
    db.insert_asset(&direct_row).await.unwrap();

    // 直接命中时 via_alias 必须为 false，且指向 direct_hash 而非 alias_hash。
    let sem = std::sync::Arc::new(tokio::sync::Semaphore::new(
        core_index::INLINE_DURABLE_VERIFY_CONCURRENCY,
    ));
    match core_index::verify_durable_copy_inline(
        &db,
        &pinned,
        &direct_hash,
        &sem,
        core_index::INLINE_DURABLE_VERIFY_MAX_BYTES,
    )
    .await
    .unwrap()
    {
        core_index::InlineVerifyOutcome::Verified(v) => {
            assert!(
                !v.via_alias,
                "直接 get_asset(hash) 必须严格优先于 alias_target"
            );
            assert_eq!(v.asset_hash, direct_hash);
            assert_eq!(v.rel_path, direct_rel);
        }
        _ => panic!("direct asset should verify inline"),
    }

    // 主路径损坏但 asset_source 里有完好物理副本 ⇒ 经 promote_asset_path 自动晋升。
    let survivor_rel = "originals/survivor_copy.jpg";
    fs::write(root.join(survivor_rel), &direct_bytes).unwrap();
    db.upsert_asset_source(&storage::AssetSource {
        hash: direct_hash.to_vec(),
        rel_path: survivor_rel.into(),
        src_device: DEV_A.to_vec(),
        file_name: "survivor_copy.jpg".into(),
        source_kind: "library".into(),
        source_album: None,
        added_at: 100,
    })
    .await
    .unwrap();
    fs::write(root.join(&direct_rel), b"").unwrap(); // 原主路径变 0 字节

    match core_index::verify_durable_copy_inline(
        &db,
        &pinned,
        &direct_hash,
        &sem,
        core_index::INLINE_DURABLE_VERIFY_MAX_BYTES,
    )
    .await
    .unwrap()
    {
        core_index::InlineVerifyOutcome::Verified(v) => {
            assert_eq!(v.rel_path, survivor_rel);
            assert_eq!(
                db.get_asset(&direct_hash).await.unwrap().unwrap().rel_path,
                survivor_rel
            );
        }
        _ => panic!("survivor in asset_source must be verified and promoted"),
    }
}
