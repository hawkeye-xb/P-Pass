//! `core_media::probe` 内容魔数识别与无像素头部元数据探测契约测试（M1 #2150）。
//!
//! 所有测试素材均在内存中用字节构造并写入**无任何扩展名**的临时文件，
//! 验证魔数识别、EXIF / HEIF `irot` / MP4 `tkhd` 旋转宽高交换、相机 RAW 多容器尺寸与
//! 破损/循环指针头部下的零崩溃兜底。

use std::io::Cursor;

use core_media::{
    detect_media_kind, probe_media, probe_media_reader, DetectedFormat, DetectedKind, ProbedMedia,
};

fn isobmff_box(typ: &[u8; 4], payload: &[u8]) -> Vec<u8> {
    let len = (8 + payload.len()) as u32;
    let mut b = Vec::with_capacity(len as usize);
    b.extend_from_slice(&len.to_be_bytes());
    b.extend_from_slice(typ);
    b.extend_from_slice(payload);
    b
}

fn minimal_jpeg_sof(w: u16, h: u16, orientation: Option<u16>) -> Vec<u8> {
    let mut out = vec![0xFF, 0xD8];
    if let Some(orient) = orientation {
        let mut tiff = Vec::new();
        tiff.extend_from_slice(b"II*\x00");
        tiff.extend_from_slice(&8u32.to_le_bytes());
        tiff.extend_from_slice(&1u16.to_le_bytes());
        tiff.extend_from_slice(&0x0112u16.to_le_bytes());
        tiff.extend_from_slice(&3u16.to_le_bytes());
        tiff.extend_from_slice(&1u32.to_le_bytes());
        tiff.extend_from_slice(&orient.to_le_bytes());
        tiff.extend_from_slice(&0u16.to_le_bytes());
        tiff.extend_from_slice(&0u32.to_le_bytes());

        let mut app1 = b"Exif\x00\x00".to_vec();
        app1.extend_from_slice(&tiff);
        out.extend_from_slice(&[0xFF, 0xE1]);
        out.extend_from_slice(&((app1.len() + 2) as u16).to_be_bytes());
        out.extend_from_slice(&app1);
    }
    let sof0 = [
        8u8,
        (h >> 8) as u8,
        h as u8,
        (w >> 8) as u8,
        w as u8,
        1,
        1,
        0x11,
        0,
    ];
    out.extend_from_slice(&[0xFF, 0xC0]);
    out.extend_from_slice(&((sof0.len() + 2) as u16).to_be_bytes());
    out.extend_from_slice(&sof0);
    out.extend_from_slice(&[0xFF, 0xD9]);
    out
}

#[test]
fn extensionless_bitmaps_are_detected_and_oriented_by_magic_bytes() {
    let tmp = tempfile::tempdir().unwrap();

    // JPEG 400×300 + Orientation=6 → 300×400
    let jpg_path = tmp.path().join("staged-jpeg-0");
    std::fs::write(&jpg_path, minimal_jpeg_sof(400, 300, Some(6))).unwrap();
    assert_eq!(detect_media_kind(&jpg_path), Some(DetectedKind::Image));
    let p = probe_media(&jpg_path);
    assert_eq!(p.format, Some(DetectedFormat::Jpeg));
    assert_eq!((p.width, p.height), (Some(300), Some(400)));
    assert_eq!(p.orientation, Some(6));
    assert_eq!(p.duration_ms, None);

    // PNG 17×9（无扩展名）
    let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
    png.extend_from_slice(&13u32.to_be_bytes());
    png.extend_from_slice(b"IHDR");
    png.extend_from_slice(&17u32.to_be_bytes());
    png.extend_from_slice(&9u32.to_be_bytes());
    png.extend_from_slice(&[8, 2, 0, 0, 0, 0, 0, 0, 0]);
    let png_path = tmp.path().join("staged-png-1");
    std::fs::write(&png_path, png).unwrap();
    let p = probe_media(&png_path);
    assert_eq!(p.format, Some(DetectedFormat::Png));
    assert_eq!((p.width, p.height), (Some(17), Some(9)));

    // GIF 23×11
    let mut gif = b"GIF89a".to_vec();
    gif.extend_from_slice(&23u16.to_le_bytes());
    gif.extend_from_slice(&11u16.to_le_bytes());
    gif.extend_from_slice(&[0, 0, 0]);
    let p = probe_media_reader(&mut Cursor::new(gif));
    assert_eq!(p.format, Some(DetectedFormat::Gif));
    assert_eq!((p.width, p.height), (Some(23), Some(11)));

    // BMP 31×(-13 top-down) → 31×13
    let mut bmp = vec![0u8; 54];
    bmp[0..2].copy_from_slice(b"BM");
    bmp[14..18].copy_from_slice(&40u32.to_le_bytes());
    bmp[18..22].copy_from_slice(&31i32.to_le_bytes());
    bmp[22..26].copy_from_slice(&(-13i32).to_le_bytes());
    let p = probe_media_reader(&mut Cursor::new(bmp));
    assert_eq!(p.format, Some(DetectedFormat::Bmp));
    assert_eq!((p.width, p.height), (Some(31), Some(13)));

    // WebP VP8X 41×19（24-bit width-1 / height-1）
    let mut vp8x = vec![0u8; 10];
    vp8x[4..7].copy_from_slice(&40u32.to_le_bytes()[0..3]);
    vp8x[7..10].copy_from_slice(&18u32.to_le_bytes()[0..3]);
    let mut webp = b"RIFF".to_vec();
    webp.extend_from_slice(&22u32.to_le_bytes());
    webp.extend_from_slice(b"WEBP");
    webp.extend_from_slice(b"VP8X");
    webp.extend_from_slice(&10u32.to_le_bytes());
    webp.extend_from_slice(&vp8x);
    let p = probe_media_reader(&mut Cursor::new(webp));
    assert_eq!(p.format, Some(DetectedFormat::Webp));
    assert_eq!((p.width, p.height), (Some(41), Some(19)));
}

#[test]
fn heic_primary_ispe_and_irot_do_not_double_swap_with_exif() {
    // 构造带缩略图项(item 2: 320×240)与主项(item 1: 4032×3024, irot=1 即 90° 旋转)的 HEIC。
    let mut ftyp = b"heic".to_vec();
    ftyp.extend_from_slice(&0u32.to_be_bytes());
    ftyp.extend_from_slice(b"heicmif1");

    // pitm v0: item_id = 1
    let mut pitm = vec![0u8; 6];
    pitm[4..6].copy_from_slice(&1u16.to_be_bytes());

    // ipco: [1]=ispe(320,240), [2]=ispe(4032,3024), [3]=irot(1)
    let make_ispe = |w: u32, h: u32| {
        let mut b = vec![0u8; 12];
        b[4..8].copy_from_slice(&w.to_be_bytes());
        b[8..12].copy_from_slice(&h.to_be_bytes());
        isobmff_box(b"ispe", &b)
    };
    let mut ipco_body = make_ispe(320, 240);
    ipco_body.extend_from_slice(&make_ispe(4032, 3024));
    ipco_body.extend_from_slice(&isobmff_box(b"irot", &[1u8]));

    // ipma v0 flags=0: 2 items -> item 2 assoc [1], item 1 assoc [2, 3]
    let mut ipma = Vec::new();
    ipma.extend_from_slice(&0u32.to_be_bytes()); // v0, flags=0
    ipma.extend_from_slice(&2u32.to_be_bytes()); // entry_count = 2
    ipma.extend_from_slice(&2u16.to_be_bytes());
    ipma.push(1);
    ipma.push(1); // prop 1
    ipma.extend_from_slice(&1u16.to_be_bytes());
    ipma.push(2);
    ipma.push(2); // prop 2 (4032×3024)
    ipma.push(0x80 | 3); // essential + prop 3 (irot=1)

    let mut iprp_body = isobmff_box(b"ipco", &ipco_body);
    iprp_body.extend_from_slice(&isobmff_box(b"ipma", &ipma));

    let mut meta_body = vec![0u8; 4]; // FullBox version+flags
    meta_body.extend_from_slice(&isobmff_box(b"pitm", &pitm));
    meta_body.extend_from_slice(&isobmff_box(b"iprp", &iprp_body));

    let mut heic = isobmff_box(b"ftyp", &ftyp);
    heic.extend_from_slice(&isobmff_box(b"meta", &meta_body));

    let p = probe_media_reader(&mut Cursor::new(heic));
    assert_eq!(p.kind, Some(DetectedKind::Image));
    assert_eq!(p.format, Some(DetectedFormat::Heif));
    assert_eq!(
        (p.width, p.height),
        (Some(3024), Some(4032)),
        "主项 pitm=1 的 4032×3024 经 irot=1 旋转后应为 3024×4032，不误取缩略图 320×240"
    );
}

#[test]
fn camera_raw_containers_probe_full_sensor_dimensions_without_extension() {
    // 1. Adobe DNG：IFD0 含 DNGVersion(0xC612)、DefaultCropSize(0xC620 = [6000, 4000])、Orientation=8
    let mut dng = Vec::new();
    dng.extend_from_slice(b"II*\x00");
    dng.extend_from_slice(&8u32.to_le_bytes());
    dng.extend_from_slice(&3u16.to_le_bytes());
    // Orientation = 8 (270° CW)
    dng.extend_from_slice(&0x0112u16.to_le_bytes());
    dng.extend_from_slice(&3u16.to_le_bytes());
    dng.extend_from_slice(&1u32.to_le_bytes());
    dng.extend_from_slice(&8u16.to_le_bytes());
    dng.extend_from_slice(&0u16.to_le_bytes());
    // DNGVersion = 1.4.0.0
    dng.extend_from_slice(&0xC612u16.to_le_bytes());
    dng.extend_from_slice(&1u16.to_le_bytes());
    dng.extend_from_slice(&4u32.to_le_bytes());
    dng.extend_from_slice(&[1, 4, 0, 0]);
    // DefaultCropSize (LONG[2] at offset 50): [6000, 4000]
    dng.extend_from_slice(&0xC620u16.to_le_bytes());
    dng.extend_from_slice(&4u16.to_le_bytes());
    dng.extend_from_slice(&2u32.to_le_bytes());
    dng.extend_from_slice(&50u32.to_le_bytes());
    dng.extend_from_slice(&0u32.to_le_bytes()); // next_ifd = 0 (now at byte 50)
    assert_eq!(dng.len(), 50);
    dng.extend_from_slice(&6000u32.to_le_bytes());
    dng.extend_from_slice(&4000u32.to_le_bytes());

    let p = probe_media_reader(&mut Cursor::new(dng));
    assert_eq!(p.format, Some(DetectedFormat::Raw));
    assert_eq!(p.mime, Some("image/x-adobe-dng"));
    assert_eq!((p.width, p.height), (Some(4000), Some(6000)));

    // 2. Canon CR2（`II*\x00..CR\x02\x00`）：IFD0 缩略图 160×120 (SubfileType=1)，IFD1 全尺寸 5184×3456 (SubfileType=0)
    let mut cr2 = Vec::new();
    cr2.extend_from_slice(b"II*\x00");
    cr2.extend_from_slice(&16u32.to_le_bytes());
    cr2.extend_from_slice(b"CR\x02\x00");
    cr2.extend_from_slice(&0u32.to_le_bytes());
    // IFD0 at 16: 3 entries (2 + 36 + 4 = 42 bytes -> IFD1 at 58)
    cr2.extend_from_slice(&3u16.to_le_bytes());
    for (tag, val) in [(0x00FEu16, 1u32), (0x0100, 160), (0x0101, 120)] {
        cr2.extend_from_slice(&tag.to_le_bytes());
        cr2.extend_from_slice(&4u16.to_le_bytes());
        cr2.extend_from_slice(&1u32.to_le_bytes());
        cr2.extend_from_slice(&val.to_le_bytes());
    }
    cr2.extend_from_slice(&58u32.to_le_bytes());
    assert_eq!(cr2.len(), 58);
    // IFD1 at 58: 3 entries
    cr2.extend_from_slice(&3u16.to_le_bytes());
    for (tag, val) in [(0x00FEu16, 0u32), (0x0100, 5184), (0x0101, 3456)] {
        cr2.extend_from_slice(&tag.to_le_bytes());
        cr2.extend_from_slice(&4u16.to_le_bytes());
        cr2.extend_from_slice(&1u32.to_le_bytes());
        cr2.extend_from_slice(&val.to_le_bytes());
    }
    cr2.extend_from_slice(&0u32.to_le_bytes());

    let p = probe_media_reader(&mut Cursor::new(cr2));
    assert_eq!(p.format, Some(DetectedFormat::Raw));
    assert_eq!(p.mime, Some("image/x-canon-cr2"));
    assert_eq!((p.width, p.height), (Some(5184), Some(3456)));

    // 3. Canon CR3（ISOBMFF `ftypcrx `）
    let mut cr3_ftyp = b"crx ".to_vec();
    cr3_ftyp.extend_from_slice(&1u32.to_be_bytes());
    cr3_ftyp.extend_from_slice(b"crx isom");
    let mut tkhd = vec![0u8; 84];
    tkhd[0..4].copy_from_slice(&7u32.to_be_bytes());
    tkhd[40..44].copy_from_slice(&0x0001_0000i32.to_be_bytes());
    tkhd[56..60].copy_from_slice(&0x0001_0000i32.to_be_bytes());
    tkhd[72..76].copy_from_slice(&0x4000_0000i32.to_be_bytes());
    tkhd[76..80].copy_from_slice(&(6000u32 << 16).to_be_bytes());
    tkhd[80..84].copy_from_slice(&(4000u32 << 16).to_be_bytes());
    let trak = isobmff_box(b"trak", &isobmff_box(b"tkhd", &tkhd));
    let mut cr3 = isobmff_box(b"ftyp", &cr3_ftyp);
    cr3.extend_from_slice(&isobmff_box(b"moov", &trak));

    let p = probe_media_reader(&mut Cursor::new(cr3));
    assert_eq!(p.format, Some(DetectedFormat::Raw));
    assert_eq!(p.mime, Some("image/x-canon-cr3"));
    assert_eq!((p.width, p.height), (Some(6000), Some(4000)));

    // 4. Fujifilm RAF（内嵌预览 JPEG 4896×3264 + Orientation=6 → 3264×4896）
    let embedded = minimal_jpeg_sof(4896, 3264, Some(6));
    let mut raf = vec![0u8; 0x60];
    raf[0..16].copy_from_slice(b"FUJIFILMCCD-RAW ");
    raf[0x54..0x58].copy_from_slice(&0x60u32.to_be_bytes());
    raf[0x58..0x5C].copy_from_slice(&(embedded.len() as u32).to_be_bytes());
    raf.extend_from_slice(&embedded);
    let p = probe_media_reader(&mut Cursor::new(raf));
    assert_eq!(p.format, Some(DetectedFormat::Raw));
    assert_eq!(p.mime, Some("image/x-fuji-raf"));
    assert_eq!((p.width, p.height), (Some(3264), Some(4896)));

    // 5. Panasonic RW2（`IIU\x00`，传感器有效边框 [10, 20, 3010, 4020] → 4000×3000）
    let mut rw2 = Vec::new();
    rw2.extend_from_slice(b"IIU\x00");
    rw2.extend_from_slice(&8u32.to_le_bytes());
    rw2.extend_from_slice(&4u16.to_le_bytes());
    for (tag, val) in [
        (0x0004u16, 10u16),
        (0x0005, 20),
        (0x0006, 3010),
        (0x0007, 4020),
    ] {
        rw2.extend_from_slice(&tag.to_le_bytes());
        rw2.extend_from_slice(&3u16.to_le_bytes());
        rw2.extend_from_slice(&1u32.to_le_bytes());
        rw2.extend_from_slice(&val.to_le_bytes());
        rw2.extend_from_slice(&0u16.to_le_bytes());
    }
    rw2.extend_from_slice(&0u32.to_le_bytes());
    let p = probe_media_reader(&mut Cursor::new(rw2));
    assert_eq!(p.format, Some(DetectedFormat::Raw));
    assert_eq!(p.mime, Some("image/x-panasonic-rw2"));
    assert_eq!((p.width, p.height), (Some(4000), Some(3000)));
}

#[test]
fn mp4_and_mov_v1_boxes_skip_mdat_and_apply_tkhd_rotation() {
    // 构造 v1 64 位 mvhd + v1 270° 旋转 tkhd 的 QuickTime MOV，前置 8 KiB mdat。
    let mut ftyp = b"qt  ".to_vec();
    ftyp.extend_from_slice(&0u32.to_be_bytes());
    ftyp.extend_from_slice(b"qt  ");

    let mdat = isobmff_box(b"mdat", &vec![0u8; 8192]);

    // mvhd v1: version=1(4B) + ctime(8B) + mtime(8B) + timescale(4B) + duration(8B) + rest(80B)
    let mut mvhd = vec![0u8; 112];
    mvhd[0] = 1;
    mvhd[20..24].copy_from_slice(&600u32.to_be_bytes()); // timescale = 600
    mvhd[24..32].copy_from_slice(&7_500u64.to_be_bytes()); // 7500 / 600s = 12_500ms

    // tkhd v1 (96 bytes): version=1, matrix at 52..88, width at 88..92, height at 92..96
    let mut tkhd = vec![0u8; 96];
    tkhd[0] = 1;
    tkhd[3] = 0x07;
    // 270° CW: a=0, b=-1.0, c=1.0, d=0
    tkhd[56..60].copy_from_slice(&(-0x0001_0000i32).to_be_bytes());
    tkhd[64..68].copy_from_slice(&0x0001_0000i32.to_be_bytes());
    tkhd[84..88].copy_from_slice(&0x4000_0000i32.to_be_bytes());
    tkhd[88..92].copy_from_slice(&(3840u32 << 16).to_be_bytes());
    tkhd[92..96].copy_from_slice(&(2160u32 << 16).to_be_bytes());

    let mut hdlr = vec![0u8; 24];
    hdlr[8..12].copy_from_slice(b"vide");
    let mut trak_body = isobmff_box(b"tkhd", &tkhd);
    trak_body.extend_from_slice(&isobmff_box(b"mdia", &isobmff_box(b"hdlr", &hdlr)));

    let mut moov_body = isobmff_box(b"mvhd", &mvhd);
    moov_body.extend_from_slice(&isobmff_box(b"trak", &trak_body));

    let mut mov = isobmff_box(b"ftyp", &ftyp);
    mov.extend_from_slice(&mdat);
    mov.extend_from_slice(&isobmff_box(b"moov", &moov_body));

    let p = probe_media_reader(&mut Cursor::new(mov));
    assert_eq!(p.kind, Some(DetectedKind::Video));
    assert_eq!(p.format, Some(DetectedFormat::Mov));
    assert_eq!((p.width, p.height), (Some(2160), Some(3840)));
    assert_eq!(p.duration_ms, Some(12_500));
}

#[test]
fn hostile_cyclic_tiff_and_truncated_inputs_never_loop_or_panic() {
    // 构造 next_ifd 指回自身 (offset 8) 的恶意 TIFF。
    let mut cyclic = Vec::new();
    cyclic.extend_from_slice(b"II*\x00");
    cyclic.extend_from_slice(&8u32.to_le_bytes());
    cyclic.extend_from_slice(&0u16.to_le_bytes()); // 0 entries
    cyclic.extend_from_slice(&8u32.to_le_bytes()); // next_ifd = 8 (self loop!)

    let p = probe_media_reader(&mut Cursor::new(cyclic));
    assert_eq!(p.format, Some(DetectedFormat::Tiff));
    assert_eq!((p.width, p.height), (None, None));

    // 空输入与垃圾输入均返回全 None。
    assert_eq!(
        probe_media_reader(&mut Cursor::new(b"" as &[u8])),
        ProbedMedia::default()
    );
    assert_eq!(
        probe_media_reader(&mut Cursor::new(b"not a media file")),
        ProbedMedia::default()
    );
}
