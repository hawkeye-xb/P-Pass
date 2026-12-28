//! M2.5 #2264 Motion Photo / Live Photo 后端全链路集成测试：
//! 1. Android Motion Photo `ingest` 识别偏移并严守 `1x` 占盘（不拆出第二份 MP4），微信重压缩截断图不误打假 `LIVE`；
//! 2. iPhone `HEIC/JPG + .MOV` 同目录同词干双序入库自动配对 + 去重命中（`ingest_with_pair` / `record_duplicate_source_with_pair`）幂等补配；
//! 3. `rebuild` 优先从 `.ppf/albums.json` 恢复配对，缺失或未覆盖时按 Apple `ContentIdentifier`（含改名/跨目录）与同目录同词干兜底，并重扫恢复 Android Motion Photo 偏移。

use std::path::{Path, PathBuf};

use core_index::{
    adopt_orphans, decode_albums_snapshot, hash_file, is_live_pair_still_valid, rebuild,
    resolve_in_library, sync_albums_snapshot, IncomingFile, IngestOutcome, Ingestor, PairHint,
    SourceHint, ALBUMS_SNAPSHOT_REL,
};
use storage::{AssetPair, Db, PairKind, TimelineFilter};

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

fn minimal_mp4_clip(body_len: usize) -> Vec<u8> {
    let mut ftyp = Vec::with_capacity(24 + 8 + body_len);
    ftyp.extend_from_slice(&24u32.to_be_bytes());
    ftyp.extend_from_slice(b"ftyp");
    ftyp.extend_from_slice(b"mp42");
    ftyp.extend_from_slice(&0u32.to_be_bytes());
    ftyp.extend_from_slice(b"mp42");
    ftyp.extend_from_slice(b"isom");
    ftyp.extend_from_slice(&(8u32 + body_len as u32).to_be_bytes());
    ftyp.extend_from_slice(b"mdat");
    ftyp.resize(24 + 8 + body_len, 0xAA);
    ftyp
}

fn jpeg_with_app1_and_tail(app1: &[u8], tail: &[u8]) -> Vec<u8> {
    let seg_len = u16::try_from(app1.len() + 2).expect("APP1 fits in u16");
    let mut out = vec![0xFF, 0xD8, 0xFF, 0xE1];
    out.extend_from_slice(&seg_len.to_be_bytes());
    out.extend_from_slice(app1);
    // 最小 SOF0 (4x2) + SOS + EOI
    out.extend_from_slice(&[0xFF, 0xC0, 0, 11, 8, 0, 2, 0, 4, 1, 1, 0x11, 0]);
    out.extend_from_slice(&[0xFF, 0xDA, 0, 8, 1, 1, 0, 0, 63, 0, 0x55]);
    out.extend_from_slice(&[0xFF, 0xD9]);
    out.extend_from_slice(tail);
    out
}

fn motion_photo_1_0_jpeg(mp4: &[u8], declared_len: usize) -> (Vec<u8>, u64) {
    let xmp = format!(
        r#"<x:xmpmeta xmlns:x="adobe:ns:meta/">
  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
    <rdf:Description rdf:about=""
      xmlns:Camera="http://ns.google.com/photos/1.0/camera/"
      xmlns:Container="http://ns.google.com/photos/1.0/container/"
      xmlns:Item="http://ns.google.com/photos/1.0/container/item/"
      Camera:MotionPhoto="1"
      Camera:MotionPhotoVersion="1">
      <Container:Directory>
        <rdf:Seq>
          <rdf:li rdf:parseType="Resource">
            <Container:Item Item:Mime="image/jpeg" Item:Semantic="Primary" Item:Length="0"/>
          </rdf:li>
          <rdf:li rdf:parseType="Resource">
            <Container:Item Item:Mime="video/mp4" Item:Semantic="MotionPhoto" Item:Length="{declared_len}"/>
          </rdf:li>
        </rdf:Seq>
      </Container:Directory>
    </rdf:Description>
  </rdf:RDF>
</x:xmpmeta>"#
    );
    let mut app1 = b"http://ns.adobe.com/xap/1.0/\0".to_vec();
    app1.extend_from_slice(xmp.as_bytes());
    let still_len = jpeg_with_app1_and_tail(&app1, &[]).len() as u64;
    let bytes = jpeg_with_app1_and_tail(&app1, mp4);
    (bytes, still_len)
}

fn apple_exif_jpeg(uuid: &str) -> Vec<u8> {
    let mut mn = Vec::new();
    mn.extend_from_slice(b"Apple iOS\0");
    mn.extend_from_slice(&[0x00, 0x01]);
    mn.extend_from_slice(b"MM");
    mn.extend_from_slice(&1u16.to_be_bytes());
    mn.extend_from_slice(&0x0011u16.to_be_bytes());
    mn.extend_from_slice(&2u16.to_be_bytes());
    mn.extend_from_slice(&((uuid.len() + 1) as u32).to_be_bytes());
    mn.extend_from_slice(&32u32.to_be_bytes());
    mn.extend_from_slice(&0u32.to_be_bytes());
    mn.extend_from_slice(uuid.as_bytes());
    mn.push(0);

    let mut tiff = Vec::new();
    tiff.extend_from_slice(b"MM\0*");
    tiff.extend_from_slice(&8u32.to_be_bytes());
    tiff.extend_from_slice(&1u16.to_be_bytes());
    tiff.extend_from_slice(&0x8769u16.to_be_bytes());
    tiff.extend_from_slice(&4u16.to_be_bytes());
    tiff.extend_from_slice(&1u32.to_be_bytes());
    tiff.extend_from_slice(&26u32.to_be_bytes());
    tiff.extend_from_slice(&0u32.to_be_bytes());
    tiff.extend_from_slice(&1u16.to_be_bytes());
    tiff.extend_from_slice(&0x927Cu16.to_be_bytes());
    tiff.extend_from_slice(&7u16.to_be_bytes());
    tiff.extend_from_slice(&(mn.len() as u32).to_be_bytes());
    tiff.extend_from_slice(&44u32.to_be_bytes());
    tiff.extend_from_slice(&0u32.to_be_bytes());
    tiff.extend_from_slice(&mn);

    let mut app1 = b"Exif\0\0".to_vec();
    app1.extend_from_slice(&tiff);
    jpeg_with_app1_and_tail(&app1, &[])
}

fn qt_box(typ: &[u8; 4], payload: &[u8]) -> Vec<u8> {
    let mut b = Vec::with_capacity(8 + payload.len());
    b.extend_from_slice(&((8 + payload.len()) as u32).to_be_bytes());
    b.extend_from_slice(typ);
    b.extend_from_slice(payload);
    b
}

fn minimal_quicktime_mov(uuid: Option<&str>, salt: &[u8]) -> Vec<u8> {
    let mut qt_ftyp = b"qt  ".to_vec();
    qt_ftyp.extend_from_slice(&0u32.to_be_bytes());
    qt_ftyp.extend_from_slice(b"qt  ");

    let mut out = qt_box(b"ftyp", &qt_ftyp);
    if let Some(cid) = uuid {
        let key_name = b"com.apple.quicktime.content.identifier";
        let mut key_entry = Vec::new();
        key_entry.extend_from_slice(&((8 + key_name.len()) as u32).to_be_bytes());
        key_entry.extend_from_slice(b"mdta");
        key_entry.extend_from_slice(key_name);
        let mut keys = vec![0u8; 4];
        keys.extend_from_slice(&1u32.to_be_bytes());
        keys.extend_from_slice(&key_entry);

        let mut data_payload = Vec::new();
        data_payload.extend_from_slice(&1u32.to_be_bytes());
        data_payload.extend_from_slice(&0u32.to_be_bytes());
        data_payload.extend_from_slice(cid.as_bytes());
        let ilst = qt_box(&1u32.to_be_bytes(), &qt_box(b"data", &data_payload));

        let mut meta = qt_box(b"hdlr", &[0u8; 24]);
        meta.extend_from_slice(&qt_box(b"keys", &keys));
        meta.extend_from_slice(&qt_box(b"ilst", &ilst));
        out.extend_from_slice(&qt_box(b"moov", &qt_box(b"meta", &meta)));
    } else {
        // 无 ContentIdentifier 的合法最小 MOV：带 mvhd + trak(tkhd/mdia) 时长盒或 free 占位
        out.extend_from_slice(&qt_box(b"moov", &qt_box(b"udta", salt)));
    }
    if !salt.is_empty() {
        out.extend_from_slice(&qt_box(b"free", salt));
    }
    out
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ingest_records_motion_photo_without_splitting_and_rejects_truncated() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = tmp.path().join("lib");
    let stage = tmp.path().join("stage");
    std::fs::create_dir_all(lib.join(".ppf")).unwrap();
    std::fs::create_dir_all(&stage).unwrap();

    let db = Db::open(&tmp.path().join("index.sqlite")).await.unwrap();
    let ingestor = Ingestor::new(db.clone(), &lib);

    let mp4 = minimal_mp4_clip(96);
    let (valid_bytes, expected_offset) = motion_photo_1_0_jpeg(&mp4, mp4.len());
    let truncated_bytes = motion_photo_1_0_jpeg(&[], mp4.len()).0;

    let valid_src = stage.join("PXL_OK.jpg");
    let trunc_src = stage.join("PXL_WECHAT_TRUNC.jpg");
    std::fs::write(&valid_src, &valid_bytes).unwrap();
    std::fs::write(&trunc_src, &truncated_bytes).unwrap();
    let valid_hash = hash_file(&valid_src).unwrap();
    let trunc_hash = hash_file(&trunc_src).unwrap();

    let dev = vec![0x11; 32];
    let ts = 1_783_000_000_000;
    assert!(matches!(
        ingestor
            .ingest(&IncomingFile {
                src_path: valid_src,
                file_name: "PXL_OK.jpg".into(),
                media_type: "image/jpeg".into(),
                src_device: dev.clone(),
                capture_at_ms_hint: Some(ts),
            })
            .await
            .unwrap(),
        IngestOutcome::New(_)
    ));
    assert!(matches!(
        ingestor
            .ingest(&IncomingFile {
                src_path: trunc_src,
                file_name: "PXL_WECHAT_TRUNC.jpg".into(),
                media_type: "image/jpeg".into(),
                src_device: dev,
                capture_at_ms_hint: Some(ts + 1000),
            })
            .await
            .unwrap(),
        IngestOutcome::New(_)
    ));

    let valid_motion = db.get_asset_motion(&valid_hash).await.unwrap().unwrap();
    assert_eq!(valid_motion.offset, expected_offset);
    assert_eq!(valid_motion.bytes, mp4.len() as u64);
    assert_eq!(valid_motion.kind, PairKind::MotionPhoto);

    assert_eq!(
        db.get_asset_motion(&trunc_hash).await.unwrap(),
        None,
        "被截断无 ftyp 尾部的图片入库后绝不能带 motion_* 列"
    );

    let clips = db
        .motion_clips_for_assets(&[valid_hash.to_vec(), trunc_hash.to_vec()])
        .await
        .unwrap();
    assert_eq!(clips.len(), 1);
    assert_eq!(clips[&valid_hash.to_vec()].blob_hash, valid_hash.to_vec());
    assert!(!clips.contains_key(trunc_hash.as_slice()));

    // 严格 1x 占盘：originals/ 下只有这 2 个原文件，绝不能拆出第 3 份 .mp4
    let mut entries = Vec::new();
    collect_all_entries(&lib.join("originals"), &mut entries);
    assert_eq!(entries.len(), 2);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ingest_live_photo_auto_pairs_both_orders_and_dedup_registers_idempotently() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = tmp.path().join("lib");
    let stage = tmp.path().join("stage");
    std::fs::create_dir_all(lib.join(".ppf")).unwrap();
    std::fs::create_dir_all(&stage).unwrap();

    let db = Db::open(&tmp.path().join("index.sqlite")).await.unwrap();
    let ingestor = Ingestor::new(db.clone(), &lib);

    let dev_a = vec![0xAA; 32];
    let dev_b = vec![0xBB; 32];
    let cid1 = "11111111-2222-3333-4444-555555555555";
    let cid2 = "66666666-7777-8888-9999-AAAAAAAAAAAA";

    // A) 同目录同词干：先传 HEIC/JPG，再传 MOV
    let s1 = stage.join("IMG_1001.JPG");
    let m1 = stage.join("IMG_1001.MOV");
    std::fs::write(&s1, apple_exif_jpeg(cid1)).unwrap();
    std::fs::write(&m1, minimal_quicktime_mov(Some(cid1), b"m1")).unwrap();
    let s1_hash = hash_file(&s1).unwrap();
    let m1_hash = hash_file(&m1).unwrap();
    let m1_len = std::fs::metadata(&m1).unwrap().len();

    let ts = 1_783_000_000_000;
    ingestor
        .ingest(&IncomingFile {
            src_path: s1,
            file_name: "IMG_1001.JPG".into(),
            media_type: "image/jpeg".into(),
            src_device: dev_a.clone(),
            capture_at_ms_hint: Some(ts),
        })
        .await
        .unwrap();
    ingestor
        .ingest(&IncomingFile {
            src_path: m1.clone(),
            file_name: "IMG_1001.MOV".into(),
            media_type: "video/quicktime".into(),
            src_device: dev_a.clone(),
            capture_at_ms_hint: Some(ts),
        })
        .await
        .unwrap();

    let pair1 = db.get_pair_by_primary(&s1_hash).await.unwrap().unwrap();
    assert_eq!(pair1.companion_hash, m1_hash.to_vec());
    assert_eq!(pair1.pair_kind, PairKind::LivePhoto);

    // 主时间线折叠 companion .MOV，但 MotionClip 水合指向 companion .MOV（offset=0）
    let grid = db
        .timeline_page_filtered(None, 20, &TimelineFilter::default())
        .await
        .unwrap();
    assert_eq!(grid.assets.len(), 1);
    assert_eq!(grid.assets[0].hash, s1_hash.to_vec());

    let clips = db
        .motion_clips_for_assets(&[s1_hash.to_vec()])
        .await
        .unwrap();
    assert_eq!(clips[&s1_hash.to_vec()].blob_hash, m1_hash.to_vec());
    assert_eq!(clips[&s1_hash.to_vec()].offset, 0);
    assert_eq!(clips[&s1_hash.to_vec()].length, m1_len);

    // B) 逆序：先传 MOV 再传静图
    let s2 = stage.join("IMG_1002.JPG");
    let m2 = stage.join("IMG_1002.MOV");
    std::fs::write(&s2, apple_exif_jpeg(cid2)).unwrap();
    std::fs::write(&m2, minimal_quicktime_mov(Some(cid2), b"m2")).unwrap();
    let s2_hash = hash_file(&s2).unwrap();
    let m2_hash = hash_file(&m2).unwrap();

    ingestor
        .ingest(&IncomingFile {
            src_path: m2,
            file_name: "IMG_1002.MOV".into(),
            media_type: "video/quicktime".into(),
            src_device: dev_a.clone(),
            capture_at_ms_hint: Some(ts + 5000),
        })
        .await
        .unwrap();
    ingestor
        .ingest(&IncomingFile {
            src_path: s2,
            file_name: "IMG_1002.JPG".into(),
            media_type: "image/jpeg".into(),
            src_device: dev_a.clone(),
            capture_at_ms_hint: Some(ts + 5000),
        })
        .await
        .unwrap();
    assert_eq!(
        db.get_pair_by_primary(&s2_hash)
            .await
            .unwrap()
            .unwrap()
            .companion_hash,
        m2_hash.to_vec()
    );

    // C) 去重命中时显式 PairHint 幂等补配对（跨设备或重复上传同一 MOV 时不写第 5 份物理文件）
    let s3 = stage.join("SOLO_STILL.jpg");
    let m3 = stage.join("SOLO_COMP.mov");
    std::fs::write(&s3, apple_exif_jpeg("33333333-0000-0000-0000-000000000001")).unwrap();
    std::fs::write(&m3, minimal_quicktime_mov(None, b"solo-mov-only")).unwrap();
    let s3_hash = hash_file(&s3).unwrap();
    let m3_hash = hash_file(&m3).unwrap();

    ingestor
        .ingest(&IncomingFile {
            src_path: s3,
            file_name: "SOLO_STILL.jpg".into(),
            media_type: "image/jpeg".into(),
            src_device: dev_a.clone(),
            capture_at_ms_hint: Some(ts + 10_000),
        })
        .await
        .unwrap();
    ingestor
        .ingest(&IncomingFile {
            src_path: m3,
            file_name: "DIFFERENT_NAME.mov".into(),
            media_type: "video/quicktime".into(),
            src_device: dev_a,
            capture_at_ms_hint: Some(ts + 50_000),
        })
        .await
        .unwrap();
    assert!(db.get_pair_by_primary(&s3_hash).await.unwrap().is_none());

    // 另一台设备通过去重快路上报相同 m3_hash 并携带 PairHint：幂等补配对
    let ok = ingestor
        .record_duplicate_source_with_pair(
            &m3_hash,
            &dev_b,
            "IMG_DUP.MOV",
            &SourceHint::default(),
            Some(&PairHint {
                pair_id: None,
                pair_kind: PairKind::LivePhoto,
                peer_hash: s3_hash.to_vec(),
                self_is_companion: true,
            }),
        )
        .await
        .unwrap();
    assert!(ok);
    assert_eq!(db.count_asset_pairs().await.unwrap(), 3);

    // 再次通过 ingest_with_pair 投递同内容 m3 走 Duplicate：不复制文件、配对数保持 3
    let dup_m3 = stage.join("DUP_UPLOAD.MOV");
    std::fs::write(&dup_m3, minimal_quicktime_mov(None, b"solo-mov-only")).unwrap();
    let dup_outcome = ingestor
        .ingest_with_pair(
            &IncomingFile {
                src_path: dup_m3,
                file_name: "DUP_UPLOAD.MOV".into(),
                media_type: "video/quicktime".into(),
                src_device: dev_b,
                capture_at_ms_hint: Some(ts),
            },
            &SourceHint::default(),
            Some(&PairHint {
                pair_id: None,
                pair_kind: PairKind::LivePhoto,
                peer_hash: s3_hash.to_vec(),
                self_is_companion: true,
            }),
        )
        .await
        .unwrap();
    assert_eq!(dup_outcome, IngestOutcome::Duplicate);
    assert_eq!(db.count_asset_pairs().await.unwrap(), 3);

    let mut entries = Vec::new();
    collect_all_entries(&lib.join("originals"), &mut entries);
    assert_eq!(
        entries.len(),
        6,
        "originals/ 只允许存在 6 个不重复物理原文件"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn rebuild_prefers_snapshot_pairs_then_falls_back_to_cid_and_stem_and_rescans_motion() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = tmp.path().join("lib");
    std::fs::create_dir_all(lib.join(".ppf")).unwrap();
    let orig = lib.join("originals");
    std::fs::create_dir_all(orig.join("album_a")).unwrap();
    std::fs::create_dir_all(orig.join("album_b")).unwrap();
    std::fs::create_dir_all(orig.join("cam")).unwrap();
    std::fs::create_dir_all(orig.join("android")).unwrap();

    // 1. 快照优先配对（文件名/目录故意不同，纯靠 .ppf/albums.json 恢复）
    let snap_still_p = orig.join("album_a/SNAP_STILL.jpg");
    let snap_mov_p = orig.join("album_b/SNAP_MOV.mov");
    std::fs::write(
        &snap_still_p,
        apple_exif_jpeg("AAAAAAAA-0001-0001-0001-000000000001"),
    )
    .unwrap();
    std::fs::write(&snap_mov_p, minimal_quicktime_mov(None, b"snap-mov")).unwrap();
    let snap_still_h = hash_file(&snap_still_p).unwrap();
    let snap_mov_h = hash_file(&snap_mov_p).unwrap();

    // 2. 无快照兜底 Pass 1：Apple ContentIdentifier 跨目录 & 改名重配对
    let cid_match = "BBBBBBBB-0002-0002-0002-000000000002";
    let cid_still_p = orig.join("album_a/RENAMED_STILL.jpg");
    let cid_mov_p = orig.join("album_b/RENAMED_CLIP.mov");
    std::fs::write(&cid_still_p, apple_exif_jpeg(cid_match)).unwrap();
    std::fs::write(
        &cid_mov_p,
        minimal_quicktime_mov(Some(cid_match), b"cid-mov"),
    )
    .unwrap();
    let cid_still_h = hash_file(&cid_still_p).unwrap();
    let cid_mov_h = hash_file(&cid_mov_p).unwrap();

    // 3. 无快照兜底 Pass 2：无 ContentIdentifier 的同目录同词干配对
    let stem_still_p = orig.join("cam/PLAIN_9.jpg");
    let stem_mov_p = orig.join("cam/plain_9.MOV");
    std::fs::write(
        &stem_still_p,
        jpeg_with_app1_and_tail(b"Exif\0\0MM\0*\0\0\0\x08\0\0\0\0\0\0", &[]),
    )
    .unwrap();
    std::fs::write(&stem_mov_p, minimal_quicktime_mov(None, b"stem-mov")).unwrap();
    let stem_still_h = hash_file(&stem_still_p).unwrap();
    let stem_mov_h = hash_file(&stem_mov_p).unwrap();

    // 4. 反例防护：同目录同词干但 ContentIdentifier 明确冲突时绝不误配对
    let bad_still_p = orig.join("cam/CONFLICT_8.jpg");
    let bad_mov_p = orig.join("cam/CONFLICT_8.mov");
    std::fs::write(
        &bad_still_p,
        apple_exif_jpeg("CCCCCCCC-0003-0003-0003-000000000003"),
    )
    .unwrap();
    std::fs::write(
        &bad_mov_p,
        minimal_quicktime_mov(Some("DDDDDDDD-0004-0004-0004-000000000004"), b"bad-mov"),
    )
    .unwrap();
    let bad_still_h = hash_file(&bad_still_p).unwrap();

    // 5. Android Motion Photo：重扫恢复 motion_* 列
    let mp4 = minimal_mp4_clip(64);
    let (and_bytes, and_offset) = motion_photo_1_0_jpeg(&mp4, mp4.len());
    let and_p = orig.join("android/PXL_REBUILD.jpg");
    std::fs::write(&and_p, &and_bytes).unwrap();
    let and_h = hash_file(&and_p).unwrap();

    // 在旧库写入 .ppf/albums.json 快照（仅记录 snap 配对），随后模拟删库重开
    let local_dev = vec![0xCC; 32];
    let old_db_path = tmp.path().join("old.sqlite");
    {
        let old_db = Db::open(&old_db_path).await.unwrap();
        let make_asset = |hash: &[u8; 32], rel: &str, mime: &str| storage::Asset {
            hash: hash.to_vec(),
            rel_path: rel.into(),
            media_type: mime.into(),
            bytes: 100,
            taken_at: Some(1_700_000_000_000),
            width: Some(4),
            height: Some(2),
            src_device: local_dev.clone(),
            added_at: 1_700_000_000_000,
            thumb_state: 0,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        };
        old_db
            .insert_asset(&make_asset(
                &snap_still_h,
                "originals/album_a/SNAP_STILL.jpg",
                "image/jpeg",
            ))
            .await
            .unwrap();
        old_db
            .insert_asset(&make_asset(
                &snap_mov_h,
                "originals/album_b/SNAP_MOV.mov",
                "video/quicktime",
            ))
            .await
            .unwrap();
        old_db
            .upsert_asset_pair(&AssetPair {
                pair_id: "pair-from-snapshot".into(),
                pair_kind: PairKind::LivePhoto,
                primary_hash: snap_still_h.to_vec(),
                companion_hash: snap_mov_h.to_vec(),
                src_device: local_dev.clone(),
                created_at: 1_700_000_000_000,
            })
            .await
            .unwrap();
        assert!(sync_albums_snapshot(&old_db, &lib).await.unwrap());
        assert!(lib.join(ALBUMS_SNAPSHOT_REL).is_file());
    }

    // 全新空库执行 rebuild
    let new_db = Db::open(&tmp.path().join("rebuilt.sqlite")).await.unwrap();
    let report = rebuild(&new_db, &lib, &local_dev).await.unwrap();
    assert_eq!(report.indexed, 9);

    let snap_pair = new_db
        .get_pair_by_primary(&snap_still_h)
        .await
        .unwrap()
        .expect("快照中的 pair_id 应优先按原 ID 恢复");
    assert_eq!(snap_pair.pair_id, "pair-from-snapshot");
    assert_eq!(snap_pair.companion_hash, snap_mov_h.to_vec());

    let cid_pair = new_db
        .get_pair_by_primary(&cid_still_h)
        .await
        .unwrap()
        .expect("改名跨目录的 Live Photo 应靠 ContentIdentifier 兜底配回");
    assert_eq!(cid_pair.companion_hash, cid_mov_h.to_vec());

    let stem_pair = new_db
        .get_pair_by_primary(&stem_still_h)
        .await
        .unwrap()
        .expect("无 ContentIdentifier 时应按同目录同词干兜底配回");
    assert_eq!(stem_pair.companion_hash, stem_mov_h.to_vec());

    assert_eq!(
        new_db.get_pair_by_primary(&bad_still_h).await.unwrap(),
        None,
        "ContentIdentifier 冲突时禁止误配对"
    );

    let rebuilt_motion = new_db
        .get_asset_motion(&and_h)
        .await
        .unwrap()
        .expect("rebuild 必须重扫恢复 Android Motion Photo 偏移");
    assert_eq!(rebuilt_motion.offset, and_offset);
    assert_eq!(rebuilt_motion.bytes, mp4.len() as u64);
    assert_eq!(rebuilt_motion.kind, PairKind::MotionPhoto);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn adopt_orphans_production_recovery_restores_snapshot_cid_stem_and_legacy_0016_motion() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = tmp.path().join("lib");
    std::fs::create_dir_all(lib.join(".ppf")).unwrap();
    let orig = lib.join("originals");
    std::fs::create_dir_all(orig.join("snap_a")).unwrap();
    std::fs::create_dir_all(orig.join("snap_b")).unwrap();
    std::fs::create_dir_all(orig.join("cid_a")).unwrap();
    std::fs::create_dir_all(orig.join("cid_b")).unwrap();
    std::fs::create_dir_all(orig.join("stem")).unwrap();
    std::fs::create_dir_all(orig.join("android")).unwrap();

    // 1. 快照跨目录配对
    let snap_s_p = orig.join("snap_a/SNAP_STILL.jpg");
    let snap_m_p = orig.join("snap_b/SNAP_CLIP.mov");
    std::fs::write(
        &snap_s_p,
        apple_exif_jpeg("EEEEEEEE-0001-0001-0001-000000000001"),
    )
    .unwrap();
    std::fs::write(&snap_m_p, minimal_quicktime_mov(None, b"adopt-snap")).unwrap();
    let snap_s_h = hash_file(&snap_s_p).unwrap();
    let snap_m_h = hash_file(&snap_m_p).unwrap();

    // 2. 跨目录改名 Apple CID 配对（无快照兜底）
    let cid = "FFFFFFFF-0002-0002-0002-000000000002";
    let cid_s_p = orig.join("cid_a/PHOTO_NEWNAME.jpg");
    let cid_m_p = orig.join("cid_b/VIDEO_RENAMED.mov");
    std::fs::write(&cid_s_p, apple_exif_jpeg(cid)).unwrap();
    std::fs::write(&cid_m_p, minimal_quicktime_mov(Some(cid), b"adopt-cid")).unwrap();
    let cid_s_h = hash_file(&cid_s_p).unwrap();
    let cid_m_h = hash_file(&cid_m_p).unwrap();

    // 3. 同目录同词干无 CID 配对
    let stem_s_p = orig.join("stem/PAIR_1.jpg");
    let stem_m_p = orig.join("stem/PAIR_1.mov");
    std::fs::write(
        &stem_s_p,
        jpeg_with_app1_and_tail(b"Exif\0\0MM\0*\0\0\0\x08\0\0\0\0\0\0", &[]),
    )
    .unwrap();
    std::fs::write(&stem_m_p, minimal_quicktime_mov(None, b"adopt-stem")).unwrap();
    let stem_s_h = hash_file(&stem_s_p).unwrap();
    let stem_m_h = hash_file(&stem_m_p).unwrap();

    // 4. Android Motion Photo
    let mp4 = minimal_mp4_clip(72);
    let (and_bytes, and_offset) = motion_photo_1_0_jpeg(&mp4, mp4.len());
    let and_p = orig.join("android/PXL_ADOPT.jpg");
    std::fs::write(&and_p, &and_bytes).unwrap();
    let and_h = hash_file(&and_p).unwrap();

    let local_dev = vec![0xDD; 32];
    {
        let seed_db = Db::open(&tmp.path().join("seed.sqlite")).await.unwrap();
        let seed_asset = |h: &[u8; 32], rel: &str, mime: &str| storage::Asset {
            hash: h.to_vec(),
            rel_path: rel.into(),
            media_type: mime.into(),
            bytes: 120,
            taken_at: Some(1_700_000_000_000),
            width: Some(4),
            height: Some(2),
            src_device: local_dev.clone(),
            added_at: 100,
            thumb_state: 0,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        };
        seed_db
            .insert_asset(&seed_asset(
                &snap_s_h,
                "originals/snap_a/SNAP_STILL.jpg",
                "image/jpeg",
            ))
            .await
            .unwrap();
        seed_db
            .insert_asset(&seed_asset(
                &snap_m_h,
                "originals/snap_b/SNAP_CLIP.mov",
                "video/quicktime",
            ))
            .await
            .unwrap();
        seed_db
            .upsert_asset_pair(&AssetPair {
                pair_id: "pair-snap-adopt".into(),
                pair_kind: PairKind::LivePhoto,
                primary_hash: snap_s_h.to_vec(),
                companion_hash: snap_m_h.to_vec(),
                src_device: local_dev.clone(),
                created_at: 100,
            })
            .await
            .unwrap();
        assert!(sync_albums_snapshot(&seed_db, &lib).await.unwrap());
    }

    // 模拟删库后仅走生产入口 `adopt_orphans`（而非手动直调 `rebuild()`）
    let fresh_db = Db::open(&tmp.path().join("fresh.sqlite")).await.unwrap();
    let rep = adopt_orphans(&fresh_db, &lib, &local_dev).await.unwrap();
    assert_eq!(rep.adopted, 7);

    assert_eq!(
        fresh_db
            .get_pair_by_primary(&snap_s_h)
            .await
            .unwrap()
            .expect("adopt_orphans 必须从 .ppf/albums.json 恢复快照配对")
            .pair_id,
        "pair-snap-adopt"
    );
    assert_eq!(
        fresh_db
            .get_pair_by_primary(&cid_s_h)
            .await
            .unwrap()
            .expect("adopt_orphans 必须兜底配回跨目录/改名 CID 配对")
            .companion_hash,
        cid_m_h.to_vec()
    );
    assert_eq!(
        fresh_db
            .get_pair_by_primary(&stem_s_h)
            .await
            .unwrap()
            .expect("adopt_orphans 必须配回同目录同词干配对")
            .companion_hash,
        stem_m_h.to_vec()
    );
    let adopted_motion = fresh_db.get_asset_motion(&and_h).await.unwrap().unwrap();
    assert_eq!(adopted_motion.offset, and_offset);
    assert_eq!(adopted_motion.bytes, mp4.len() as u64);

    // 验证写回 .ppf/albums.json 后所有配对均完整保留、未被局部配对覆盖抹掉
    let snap =
        decode_albums_snapshot(&std::fs::read(lib.join(ALBUMS_SNAPSHOT_REL)).unwrap()).unwrap();
    assert!(
        snap.pairs.iter().any(|p| p.pair_id == "pair-snap-adopt"),
        "snapshots pairs 必须完整保留在 .ppf/albums.json"
    );
    assert_eq!(snap.pairs.len(), 3);

    // 路径 B：模拟 0016 -> 0017 存量升级库（资产行已在库但 motion_kind IS NULL 且未跑过回填标记）
    let upgraded_db = Db::open(&tmp.path().join("upgraded.sqlite")).await.unwrap();
    let legacy_row = |h: &[u8; 32], rel: &str, mime: &str| storage::Asset {
        hash: h.to_vec(),
        rel_path: rel.into(),
        media_type: mime.into(),
        bytes: 120,
        taken_at: Some(1_700_000_000_000),
        width: Some(800),
        height: Some(600),
        src_device: local_dev.clone(),
        added_at: 7777,
        thumb_state: 1,
        duration_ms: None,
        thumbhash: None,
        meta_state: 1,
    };
    upgraded_db
        .insert_asset(&legacy_row(
            &and_h,
            "originals/android/PXL_ADOPT.jpg",
            "image/jpeg",
        ))
        .await
        .unwrap();
    upgraded_db
        .insert_asset(&legacy_row(
            &cid_s_h,
            "originals/cid_a/PHOTO_NEWNAME.jpg",
            "image/jpeg",
        ))
        .await
        .unwrap();
    upgraded_db
        .insert_asset(&legacy_row(
            &cid_m_h,
            "originals/cid_b/VIDEO_RENAMED.mov",
            "video/quicktime",
        ))
        .await
        .unwrap();
    assert!(upgraded_db
        .get_asset_motion(&and_h)
        .await
        .unwrap()
        .is_none());

    let up_rep = adopt_orphans(&upgraded_db, &lib, &local_dev).await.unwrap();
    assert_eq!(up_rep.adopted, 4);
    let backfilled = upgraded_db
        .get_asset_motion(&and_h)
        .await
        .unwrap()
        .expect("0016 存量 Android 动图必须在首次 adopt_orphans 后完成回填");
    assert_eq!(backfilled.offset, and_offset);
    assert_eq!(backfilled.bytes, mp4.len() as u64);
    // 原有行元字段保持不动（不违背 adopt 不碰已在册行字段的不变量）
    let kept_row = upgraded_db.get_asset(&and_h).await.unwrap().unwrap();
    assert_eq!(kept_row.added_at, 7777);
    assert_eq!(kept_row.thumb_state, 1);
    assert_eq!(
        upgraded_db
            .get_pair_by_primary(&cid_s_h)
            .await
            .unwrap()
            .expect("0016 升级后首次 adopt_orphans 同样补全跨目录 CID 配对")
            .companion_hash,
        cid_m_h.to_vec()
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ingest_move_keeps_matching_cid_pair_and_clears_detached_non_cid_pair() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = tmp.path().join("lib");
    let stage = tmp.path().join("stage");
    std::fs::create_dir_all(lib.join(".ppf")).unwrap();
    std::fs::create_dir_all(lib.join("originals/other")).unwrap();
    std::fs::create_dir_all(&stage).unwrap();

    let db = Db::open(&tmp.path().join("index.sqlite")).await.unwrap();
    let ingestor = Ingestor::new(db.clone(), &lib);
    let dev = vec![0x55; 32];
    let ts = 1_783_100_000_000;

    // 1. 含相同 CID 的 Live Photo：把 .MOV 移出原目录后仍保留配对
    let cid = "12121212-3434-5656-7878-909090909090";
    let s1 = stage.join("IMG_CID.JPG");
    let m1 = stage.join("IMG_CID.MOV");
    std::fs::write(&s1, apple_exif_jpeg(cid)).unwrap();
    std::fs::write(&m1, minimal_quicktime_mov(Some(cid), b"cid-move")).unwrap();
    let s1_h = hash_file(&s1).unwrap();
    let m1_h = hash_file(&m1).unwrap();

    let IngestOutcome::New(_) = ingestor
        .ingest(&IncomingFile {
            src_path: s1,
            file_name: "IMG_CID.JPG".into(),
            media_type: "image/jpeg".into(),
            src_device: dev.clone(),
            capture_at_ms_hint: Some(ts),
        })
        .await
        .unwrap()
    else {
        panic!("expected New")
    };
    let IngestOutcome::New(m1_rel) = ingestor
        .ingest(&IncomingFile {
            src_path: m1,
            file_name: "IMG_CID.MOV".into(),
            media_type: "video/quicktime".into(),
            src_device: dev.clone(),
            capture_at_ms_hint: Some(ts),
        })
        .await
        .unwrap()
    else {
        panic!("expected New")
    };
    assert!(db.get_pair_by_primary(&s1_h).await.unwrap().is_some());

    let moved_m1 = lib.join("originals/other/MOVED_CID_CLIP.MOV");
    std::fs::rename(lib.join(&m1_rel), &moved_m1).unwrap();
    let out = ingestor
        .ingest(&IncomingFile {
            src_path: moved_m1,
            file_name: "MOVED_CID_CLIP.MOV".into(),
            media_type: "video/quicktime".into(),
            src_device: dev.clone(),
            capture_at_ms_hint: Some(ts),
        })
        .await
        .unwrap();
    assert_eq!(
        out,
        IngestOutcome::Moved("originals/other/MOVED_CID_CLIP.MOV".into())
    );
    assert_eq!(
        db.get_pair_by_primary(&s1_h)
            .await
            .unwrap()
            .expect("ContentIdentifier 匹配的 Live Photo 即使伴随视频移目录改名也必须保留配对")
            .companion_hash,
        m1_h.to_vec()
    );

    // 2. 无 CID 的普通配对：单侧移走并改名到别的目录后清除配对
    let s2 = stage.join("PLAIN_2.JPG");
    let m2 = stage.join("PLAIN_2.MOV");
    std::fs::write(
        &s2,
        jpeg_with_app1_and_tail(b"Exif\0\0MM\0*\0\0\0\x08\0\0\0\0\0\0", &[]),
    )
    .unwrap();
    std::fs::write(&m2, minimal_quicktime_mov(None, b"plain-move")).unwrap();
    let s2_h = hash_file(&s2).unwrap();

    ingestor
        .ingest(&IncomingFile {
            src_path: s2,
            file_name: "PLAIN_2.JPG".into(),
            media_type: "image/jpeg".into(),
            src_device: dev.clone(),
            capture_at_ms_hint: Some(ts + 5000),
        })
        .await
        .unwrap();
    let IngestOutcome::New(m2_rel) = ingestor
        .ingest(&IncomingFile {
            src_path: m2,
            file_name: "PLAIN_2.MOV".into(),
            media_type: "video/quicktime".into(),
            src_device: dev.clone(),
            capture_at_ms_hint: Some(ts + 5000),
        })
        .await
        .unwrap()
    else {
        panic!("expected New")
    };
    assert!(db.get_pair_by_primary(&s2_h).await.unwrap().is_some());

    let moved_m2 = lib.join("originals/other/DETACHED_2.MOV");
    std::fs::rename(lib.join(&m2_rel), &moved_m2).unwrap();
    let out2 = ingestor
        .ingest(&IncomingFile {
            src_path: moved_m2,
            file_name: "DETACHED_2.MOV".into(),
            media_type: "video/quicktime".into(),
            src_device: dev,
            capture_at_ms_hint: Some(ts + 5000),
        })
        .await
        .unwrap();
    assert_eq!(
        out2,
        IngestOutcome::Moved("originals/other/DETACHED_2.MOV".into())
    );
    assert!(
        db.get_pair_by_primary(&s2_h).await.unwrap().is_none(),
        "无 ContentIdentifier 的配对在伴随视频移出原目录与词干后应解除配对"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ingest_companion_mov_aligns_with_primary_dir_and_stem_on_name_collision_and_preserves_existing_pairs(
) {
    let tmp = tempfile::tempdir().unwrap();
    let lib = tmp.path().join("lib");
    let stage = tmp.path().join("stage");
    std::fs::create_dir_all(lib.join(".ppf")).unwrap();
    std::fs::create_dir_all(&stage).unwrap();

    let db = Db::open(&tmp.path().join("index.sqlite")).await.unwrap();
    let ingestor = Ingestor::new(db.clone(), &lib);

    let dev = vec![0x77; 32];
    let dev_hex: String = dev.iter().map(|b| format!("{b:02x}")).collect();
    // 2018-12-11T19:58:42Z
    let ts_2018_12: i64 = 1_544_558_322_000;
    // 2019-01-15T12:00:00Z（验证伴随 .MOV 即使 mtime/capture_at_ms 在不同月份，也优先落主图同目录同词干）
    let ts_2019_01: i64 = 1_547_553_600_000;

    // 0. 预置存量历史不对齐配对（2018/11/Legacy-2.jpeg + Legacy-1.mov，通过 ContentIdentifier 匹配）：
    // 验证新逻辑既能让新入库伴随 .MOV 对齐词干，也不破坏已有存量配对与 rebuild。
    let legacy_dir = lib.join(format!("originals/{dev_hex}/2018/11"));
    std::fs::create_dir_all(&legacy_dir).unwrap();
    let legacy_cid = "C7CD2B65-77E4-4349-B0BE-47411A92257C";
    let legacy_still_p = legacy_dir.join("Legacy-2.jpeg");
    let legacy_mov_p = legacy_dir.join("Legacy-1.mov");
    std::fs::write(&legacy_still_p, apple_exif_jpeg(legacy_cid)).unwrap();
    std::fs::write(
        &legacy_mov_p,
        minimal_quicktime_mov(Some(legacy_cid), b"legacy-pair"),
    )
    .unwrap();
    let legacy_still_h = hash_file(&legacy_still_p).unwrap();
    let legacy_mov_h = hash_file(&legacy_mov_p).unwrap();
    let IngestOutcome::New(legacy_still_rel) = ingestor
        .ingest(&IncomingFile {
            src_path: legacy_still_p,
            file_name: "Legacy-2.jpeg".into(),
            media_type: "image/jpeg".into(),
            src_device: dev.clone(),
            capture_at_ms_hint: Some(ts_2018_12),
        })
        .await
        .unwrap()
    else {
        panic!("expected New for legacy still");
    };
    let IngestOutcome::New(legacy_mov_rel) = ingestor
        .ingest_flow_with_pair(
            &IncomingFile {
                src_path: legacy_mov_p,
                file_name: "Legacy-1.mov".into(),
                media_type: "video/quicktime".into(),
                src_device: dev.clone(),
                capture_at_ms_hint: Some(ts_2018_12),
            },
            &SourceHint::default(),
            Some(&PairHint {
                pair_id: None,
                pair_kind: PairKind::LivePhoto,
                peer_hash: legacy_still_h.to_vec(),
                self_is_companion: true,
            }),
        )
        .await
        .unwrap()
    else {
        panic!("expected New for legacy mov");
    };
    assert_eq!(
        legacy_still_rel,
        format!("originals/{dev_hex}/2018/11/Legacy-2.jpeg")
    );
    assert_eq!(
        legacy_mov_rel,
        format!("originals/{dev_hex}/2018/11/Legacy-1.mov")
    );

    // 1. 同目录先入库两张普通 FullSizeRender.jpeg（占去 FullSizeRender.jpeg 与 FullSizeRender-1.jpeg）
    for idx in 0..2u8 {
        let p = stage.join(format!("plain_{idx}.jpeg"));
        let mut bytes = jpeg_with_app1_and_tail(b"Exif\0\0MM\0*\0\0\0\x08\0\0\0\0\0\0", &[]);
        bytes.push(idx + 10);
        std::fs::write(&p, bytes).unwrap();
        let out = ingestor
            .ingest(&IncomingFile {
                src_path: p,
                file_name: "FullSizeRender.jpeg".into(),
                media_type: "image/jpeg".into(),
                src_device: dev.clone(),
                capture_at_ms_hint: Some(ts_2018_12),
            })
            .await
            .unwrap();
        let expected_rel = if idx == 0 {
            format!("originals/{dev_hex}/2018/12/FullSizeRender.jpeg")
        } else {
            format!("originals/{dev_hex}/2018/12/FullSizeRender-1.jpeg")
        };
        assert_eq!(out, IngestOutcome::New(expected_rel));
    }

    // 2. 再入库一对 Live Photo：主图因重名递增落成 FullSizeRender-2.jpeg，
    // 伴随 .MOV 即使在空缺 FullSizeRender.mov 且拍摄提示落到 2019/01 时，也必须落成同目录 FullSizeRender-2.mov！
    let live_cid = "A1B2C3D4-E5F6-4789-ABCD-0123456789AB";
    let live_still = stage.join("live_2.jpeg");
    let live_mov = stage.join("live_2.mov");
    std::fs::write(&live_still, apple_exif_jpeg(live_cid)).unwrap();
    std::fs::write(
        &live_mov,
        minimal_quicktime_mov(Some(live_cid), b"live-mov-2"),
    )
    .unwrap();
    let live_still_h = hash_file(&live_still).unwrap();
    let live_mov_h = hash_file(&live_mov).unwrap();

    let IngestOutcome::New(live_still_rel) = ingestor
        .ingest_flow_with_pair(
            &IncomingFile {
                src_path: live_still,
                file_name: "FullSizeRender.jpeg".into(),
                media_type: "image/jpeg".into(),
                src_device: dev.clone(),
                capture_at_ms_hint: Some(ts_2018_12),
            },
            &SourceHint::default(),
            None,
        )
        .await
        .unwrap()
    else {
        panic!("expected New for live primary");
    };
    assert_eq!(
        live_still_rel,
        format!("originals/{dev_hex}/2018/12/FullSizeRender-2.jpeg")
    );

    let IngestOutcome::New(live_mov_rel) = ingestor
        .ingest_flow_with_pair(
            &IncomingFile {
                src_path: live_mov,
                file_name: "FullSizeRender.mov".into(),
                media_type: "video/quicktime".into(),
                src_device: dev.clone(),
                capture_at_ms_hint: Some(ts_2019_01),
            },
            &SourceHint::default(),
            Some(&PairHint {
                pair_id: None,
                pair_kind: PairKind::LivePhoto,
                peer_hash: live_still_h.to_vec(),
                self_is_companion: true,
            }),
        )
        .await
        .unwrap()
    else {
        panic!("expected New for live companion");
    };
    assert_eq!(
        live_mov_rel,
        format!("originals/{dev_hex}/2018/12/FullSizeRender-2.mov"),
        "伴随 .MOV 必须优先落在主图同目录并复用主图已落盘词干 FullSizeRender-2"
    );
    let pair = db
        .get_pair_by_primary(&live_still_h)
        .await
        .unwrap()
        .expect("asset_pair 必须正确关联主静图与伴随 .mov");
    assert_eq!(pair.companion_hash, live_mov_h.to_vec());
    assert_eq!(pair.pair_kind, PairKind::LivePhoto);

    // 3. 当目标对齐路径 FullSizeRender-3.mov 已被外部文件占用时，绝不覆盖，安全退回 FullSizeRender-3-1.mov 并正常配对。
    let occupied_mov = lib.join(format!("originals/{dev_hex}/2018/12/FullSizeRender-3.mov"));
    std::fs::write(&occupied_mov, b"existing user mov must never be clobbered").unwrap();

    let live3_cid = "B2C3D4E5-F6A7-4890-BCDE-1234567890CD";
    let live3_still = stage.join("live_3.jpeg");
    let live3_mov = stage.join("live_3.mov");
    std::fs::write(&live3_still, apple_exif_jpeg(live3_cid)).unwrap();
    std::fs::write(
        &live3_mov,
        minimal_quicktime_mov(Some(live3_cid), b"live-mov-3"),
    )
    .unwrap();
    let live3_still_h = hash_file(&live3_still).unwrap();
    let live3_mov_h = hash_file(&live3_mov).unwrap();

    let IngestOutcome::New(live3_still_rel) = ingestor
        .ingest_flow_with_pair(
            &IncomingFile {
                src_path: live3_still,
                file_name: "FullSizeRender.jpeg".into(),
                media_type: "image/jpeg".into(),
                src_device: dev.clone(),
                capture_at_ms_hint: Some(ts_2018_12),
            },
            &SourceHint::default(),
            None,
        )
        .await
        .unwrap()
    else {
        panic!("expected New for live3 primary");
    };
    assert_eq!(
        live3_still_rel,
        format!("originals/{dev_hex}/2018/12/FullSizeRender-3.jpeg")
    );

    let IngestOutcome::New(live3_mov_rel) = ingestor
        .ingest_flow_with_pair(
            &IncomingFile {
                src_path: live3_mov,
                file_name: "FullSizeRender.mov".into(),
                media_type: "video/quicktime".into(),
                src_device: dev.clone(),
                capture_at_ms_hint: Some(ts_2018_12),
            },
            &SourceHint::default(),
            Some(&PairHint {
                pair_id: None,
                pair_kind: PairKind::LivePhoto,
                peer_hash: live3_still_h.to_vec(),
                self_is_companion: true,
            }),
        )
        .await
        .unwrap()
    else {
        panic!("expected New for live3 companion");
    };
    assert_eq!(
        live3_mov_rel,
        format!("originals/{dev_hex}/2018/12/FullSizeRender-3-1.mov")
    );
    assert_eq!(
        std::fs::read(&occupied_mov).unwrap(),
        b"existing user mov must never be clobbered"
    );
    assert_eq!(
        db.get_pair_by_primary(&live3_still_h)
            .await
            .unwrap()
            .unwrap()
            .companion_hash,
        live3_mov_h.to_vec()
    );

    // 4. 验证存量已有配对与新对齐配对在 is_live_pair_still_valid 与 rebuild 下均完整保留。
    let legacy_pair = db
        .get_pair_by_primary(&legacy_still_h)
        .await
        .unwrap()
        .unwrap();
    assert!(is_live_pair_still_valid(
        &lib,
        &legacy_pair.pair_id,
        legacy_pair.pair_kind,
        &legacy_still_rel,
        &legacy_mov_rel,
        false,
    )
    .await
    .unwrap());
    assert!(is_live_pair_still_valid(
        &lib,
        &pair.pair_id,
        pair.pair_kind,
        &live_still_rel,
        &live_mov_rel,
        false,
    )
    .await
    .unwrap());

    let rebuilt_db = Db::open(&tmp.path().join("rebuilt.sqlite")).await.unwrap();
    rebuild(&rebuilt_db, &lib, &dev).await.unwrap();
    assert_eq!(
        rebuilt_db
            .get_pair_by_primary(&legacy_still_h)
            .await
            .unwrap()
            .expect("rebuild 必须保留存量老配对")
            .companion_hash,
        legacy_mov_h.to_vec()
    );
    assert_eq!(
        rebuilt_db
            .get_pair_by_primary(&live_still_h)
            .await
            .unwrap()
            .expect("rebuild 必须保留同词干配对")
            .companion_hash,
        live_mov_h.to_vec()
    );
    assert_eq!(
        rebuilt_db
            .get_pair_by_primary(&live3_still_h)
            .await
            .unwrap()
            .expect("rebuild 必须保留冲突回退配对")
            .companion_hash,
        live3_mov_h.to_vec()
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn companion_placement_refuses_symlink_escaping_library_root_and_falls_back() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = tmp.path().join("lib");
    let stage = tmp.path().join("stage");
    let outside = tmp.path().join("outside");
    std::fs::create_dir_all(lib.join(".ppf")).unwrap();
    std::fs::create_dir_all(&stage).unwrap();
    std::fs::create_dir_all(&outside).unwrap();

    let db = Db::open(&tmp.path().join("index.sqlite")).await.unwrap();
    let ingestor = Ingestor::new(db.clone(), &lib);

    let dev = vec![0x44; 32];
    let dev_hex: String = dev.iter().map(|b| format!("{b:02x}")).collect();
    let cid = "C3D4E5F6-0718-49AB-CDEF-0123456789AB";
    // 2018-12 落盘主图，2019-01 供退回默认目录与主图目录明确区分
    let ts_2018_12 = 1_544_832_000_000i64;
    let ts_2019_01 = 1_547_510_400_000i64;

    let still = stage.join("IMG_SYM.JPG");
    std::fs::write(&still, apple_exif_jpeg(cid)).unwrap();
    let still_h = hash_file(&still).unwrap();

    let IngestOutcome::New(still_rel) = ingestor
        .ingest_flow_with_pair(
            &IncomingFile {
                src_path: still,
                file_name: "IMG_SYM.JPG".into(),
                media_type: "image/jpeg".into(),
                src_device: dev.clone(),
                capture_at_ms_hint: Some(ts_2018_12),
            },
            &SourceHint::default(),
            None,
        )
        .await
        .unwrap()
    else {
        panic!("expected New for primary");
    };
    let still_dir_rel = still_rel.rsplit_once('/').unwrap().0;
    let orig_dir = lib.join(still_dir_rel);
    let moved_dir = outside.join("relocated_dir");
    std::fs::rename(&orig_dir, &moved_dir).unwrap();

    for kind in platform::test_support::dir_link_kinds() {
        if let Err(e) = kind.make(&moved_dir, &orig_dir) {
            assert!(kind.may_need_privilege, "{}: {e}", kind.name);
            continue;
        }
        let mov = stage.join(format!("IMG_SYM_{}.MOV", kind.name));
        std::fs::write(&mov, minimal_quicktime_mov(Some(cid), kind.name.as_bytes())).unwrap();
        let mov_h = hash_file(&mov).unwrap();

        let IngestOutcome::New(mov_rel) = ingestor
            .ingest_flow_with_pair(
                &IncomingFile {
                    src_path: mov,
                    file_name: "IMG_SYM.MOV".into(),
                    media_type: "video/quicktime".into(),
                    src_device: dev.clone(),
                    capture_at_ms_hint: Some(ts_2019_01),
                },
                &SourceHint::default(),
                Some(&PairHint {
                    pair_id: None,
                    pair_kind: PairKind::LivePhoto,
                    peer_hash: still_h.to_vec(),
                    self_is_companion: true,
                }),
            )
            .await
            .unwrap()
        else {
            panic!("expected New for companion under fallback");
        };

        assert_eq!(
            mov_rel,
            format!("originals/{dev_hex}/2019/01/IMG_SYM.MOV"),
            "主图目录是逃逸库外的符号链接时，伴随 MOV 必须退回库内默认目录"
        );
        assert!(
            resolve_in_library(&lib, &mov_rel).is_ok(),
            "退回后的伴随 MOV 必须严格位于库根之内"
        );
        let mut outside_entries = Vec::new();
        collect_all_entries(&moved_dir, &mut outside_entries);
        assert_eq!(
            outside_entries.len(),
            1,
            "库外目录中只允许保留原主图，绝不能写入任何新 .MOV"
        );
        assert_eq!(
            db.get_pair_by_primary(&still_h)
                .await
                .unwrap()
                .unwrap()
                .companion_hash,
            mov_h.to_vec()
        );
        return;
    }
    panic!("no supported dir link kind succeeded in test environment");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn companion_placement_reserves_255_byte_budget_on_collision_without_clobber() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = tmp.path().join("lib");
    let stage = tmp.path().join("stage");
    std::fs::create_dir_all(lib.join(".ppf")).unwrap();
    std::fs::create_dir_all(&stage).unwrap();

    let db = Db::open(&tmp.path().join("index.sqlite")).await.unwrap();
    let ingestor = Ingestor::new(db.clone(), &lib);

    let dev = vec![0x55; 32];
    let dev_hex: String = dev.iter().map(|b| format!("{b:02x}")).collect();
    let ts_2018_12 = 1_544_832_000_000i64;

    // A) 251 个 ASCII 'a' + ".jpg" = 255 字节，对应对齐 ".mov" 已被占用，冲突 "-1.mov" 绝不能超过 255 字节。
    let long_stem = "a".repeat(251);
    let long_still_name = format!("{long_stem}.jpg");
    assert_eq!(long_still_name.len(), 255);
    let occupied_mov = lib.join(format!("originals/{dev_hex}/2018/12/{long_stem}.mov"));
    std::fs::create_dir_all(occupied_mov.parent().unwrap()).unwrap();
    std::fs::write(&occupied_mov, b"occupied 255B mov must not be overwritten").unwrap();

    let cid1 = "D4E5F6A7-1829-4ABC-DEF0-1234567890AB";
    let s1 = stage.join("s255.jpg");
    let m1 = stage.join("clip.mov");
    std::fs::write(&s1, apple_exif_jpeg(cid1)).unwrap();
    std::fs::write(&m1, minimal_quicktime_mov(Some(cid1), b"m-255-ascii")).unwrap();
    let s1_h = hash_file(&s1).unwrap();
    let m1_h = hash_file(&m1).unwrap();

    let IngestOutcome::New(s1_rel) = ingestor
        .ingest_flow_with_pair(
            &IncomingFile {
                src_path: s1,
                file_name: long_still_name,
                media_type: "image/jpeg".into(),
                src_device: dev.clone(),
                capture_at_ms_hint: Some(ts_2018_12),
            },
            &SourceHint::default(),
            None,
        )
        .await
        .unwrap()
    else {
        panic!("expected New for 255B primary");
    };
    assert_eq!(
        s1_rel,
        format!("originals/{dev_hex}/2018/12/{long_stem}.jpg")
    );

    let IngestOutcome::New(m1_rel) = ingestor
        .ingest_flow_with_pair(
            &IncomingFile {
                src_path: m1,
                file_name: "clip.mov".into(),
                media_type: "video/quicktime".into(),
                src_device: dev.clone(),
                capture_at_ms_hint: Some(ts_2018_12),
            },
            &SourceHint::default(),
            Some(&PairHint {
                pair_id: None,
                pair_kind: PairKind::LivePhoto,
                peer_hash: s1_h.to_vec(),
                self_is_companion: true,
            }),
        )
        .await
        .unwrap()
    else {
        panic!("expected New for 255B companion collision");
    };
    let m1_name = m1_rel.rsplit('/').next().unwrap();
    assert!(
        m1_name.len() <= 255,
        "冲突后缀落盘文件名必须 <= 255 字节，实际={} ({m1_name})",
        m1_name.len()
    );
    assert!(m1_name.ends_with("-1.mov"), "actual={m1_name}");
    assert_eq!(
        std::fs::read(&occupied_mov).unwrap(),
        b"occupied 255B mov must not be overwritten"
    );
    assert_eq!(
        db.get_pair_by_primary(&s1_h)
            .await
            .unwrap()
            .unwrap()
            .companion_hash,
        m1_h.to_vec()
    );

    // B) 含多字节 UTF-8 字符跨越截断边界的 255 字节主图词干冲突，必须在合法字符边界回退且 <= 255 字节。
    let utf8_stem = format!("x{}a", "照".repeat(83)); // 1 + 83*3 + 1 = 251 bytes（第 249 字节落在第 83 个「照」字内部）
    let utf8_still_name = format!("{utf8_stem}.jpg");
    assert_eq!(utf8_still_name.len(), 255);
    let utf8_occupied_mov = lib.join(format!("originals/{dev_hex}/2018/12/{utf8_stem}.mov"));
    std::fs::write(&utf8_occupied_mov, b"utf8 occupied").unwrap();

    let cid2 = "E5F6A7B8-293A-4BCD-EF01-234567890ABC";
    let s2 = stage.join("s255_utf8.jpg");
    let m2 = stage.join("clip_utf8.mov");
    std::fs::write(&s2, apple_exif_jpeg(cid2)).unwrap();
    std::fs::write(&m2, minimal_quicktime_mov(Some(cid2), b"m-255-utf8")).unwrap();
    let s2_h = hash_file(&s2).unwrap();

    let IngestOutcome::New(_) = ingestor
        .ingest_flow_with_pair(
            &IncomingFile {
                src_path: s2,
                file_name: utf8_still_name,
                media_type: "image/jpeg".into(),
                src_device: dev.clone(),
                capture_at_ms_hint: Some(ts_2018_12),
            },
            &SourceHint::default(),
            None,
        )
        .await
        .unwrap()
    else {
        panic!("expected New for utf8 255B primary");
    };
    let IngestOutcome::New(m2_rel) = ingestor
        .ingest_flow_with_pair(
            &IncomingFile {
                src_path: m2,
                file_name: "clip_utf8.mov".into(),
                media_type: "video/quicktime".into(),
                src_device: dev,
                capture_at_ms_hint: Some(ts_2018_12),
            },
            &SourceHint::default(),
            Some(&PairHint {
                pair_id: None,
                pair_kind: PairKind::LivePhoto,
                peer_hash: s2_h.to_vec(),
                self_is_companion: true,
            }),
        )
        .await
        .unwrap()
    else {
        panic!("expected New for utf8 255B companion");
    };
    let m2_name = m2_rel.rsplit('/').next().unwrap();
    assert!(m2_name.len() <= 255, "len={}", m2_name.len());
    assert!(m2_name.ends_with("-1.mov"), "actual={m2_name}");
    assert_eq!(std::fs::read(&utf8_occupied_mov).unwrap(), b"utf8 occupied");
}

#[tokio::test]
async fn live_pair_probe_distinguishes_missing_no_cid_and_io_failure_on_either_side() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let probe =
        |p, c| is_live_pair_still_valid(root, "live:test", PairKind::LivePhoto, p, c, false);
    std::fs::write(root.join("A.jpg"), jpeg_with_app1_and_tail(b"", b"")).unwrap();
    assert!(!probe("A.jpg", "A.mov").await.unwrap());
    std::fs::write(root.join("A.mov"), minimal_quicktime_mov(None, b"test")).unwrap();
    assert!(probe("A.jpg", "A.mov").await.unwrap());
    std::fs::rename(root.join("A.mov"), root.join("B.mov")).unwrap();
    assert!(!probe("A.jpg", "B.mov").await.unwrap());
    assert!(is_live_pair_still_valid(
        root,
        "snapshot",
        PairKind::LivePhoto,
        "A.jpg",
        "B.mov",
        false
    )
    .await
    .unwrap());
    std::fs::rename(root.join("B.mov"), root.join("A.mov")).unwrap();
    std::fs::create_dir(root.join("bad")).unwrap();
    for (p, c) in [
        ("bad", "A.mov"),
        ("A.jpg", "bad"),
        ("absent", "bad"),
        ("bad", "absent"),
    ] {
        probe(p, c)
            .await
            .expect_err("不是普通文件不能判为无 CID 或缺失");
    }
    let invalid = "bad\0name";
    for (p, c) in [(invalid, "A.mov"), ("A.jpg", invalid), ("absent", invalid)] {
        assert_eq!(
            probe(p, c).await.unwrap_err().kind(),
            std::io::ErrorKind::InvalidInput
        );
    }
}
