//! Android Motion Photo 1.0 / 旧版 `GCamera:MicroVideoOffset` 解析、防假 `LIVE`
//! `ftyp` 硬校验以及 Apple Live Photo `ContentIdentifier` 提取契约测试（#2264）。

use std::io::Cursor;

use core_media::{
    probe_motion_photo, probe_motion_photo_reader, read_content_identifier,
    read_content_identifier_reader, MotionPhotoClip,
};

fn minimal_mp4_clip(brand: &[u8; 4], body_len: usize) -> Vec<u8> {
    let mut ftyp = Vec::with_capacity(24 + body_len);
    ftyp.extend_from_slice(&24u32.to_be_bytes());
    ftyp.extend_from_slice(b"ftyp");
    ftyp.extend_from_slice(brand);
    ftyp.extend_from_slice(&0u32.to_be_bytes());
    ftyp.extend_from_slice(brand);
    ftyp.extend_from_slice(b"isom");
    ftyp.extend_from_slice(&(8u32 + body_len as u32).to_be_bytes());
    ftyp.extend_from_slice(b"mdat");
    ftyp.resize(24 + 8 + body_len, 0xAA);
    ftyp
}

fn jpeg_with_xmp(xmp: &str, trailing: &[u8]) -> Vec<u8> {
    let mut app1 = b"http://ns.adobe.com/xap/1.0/\0".to_vec();
    app1.extend_from_slice(xmp.as_bytes());
    let seg_len = u16::try_from(app1.len() + 2).expect("xmp fits in APP1");

    let mut out = vec![0xFF, 0xD8, 0xFF, 0xE1];
    out.extend_from_slice(&seg_len.to_be_bytes());
    out.extend_from_slice(&app1);
    // 最小 SOF0 (4x2) + SOS + EOI
    out.extend_from_slice(&[0xFF, 0xC0, 0, 11, 8, 0, 2, 0, 4, 1, 1, 0x11, 0]);
    out.extend_from_slice(&[0xFF, 0xDA, 0, 8, 1, 1, 0, 0, 63, 0, 0x55]);
    out.extend_from_slice(&[0xFF, 0xD9]);
    out.extend_from_slice(trailing);
    out
}

fn mp_1_0_xmp(mp4_len: usize, with_gainmap: bool) -> String {
    let gainmap = if with_gainmap {
        r#"
        <rdf:li rdf:parseType="Resource">
          <Container:Item
            Item:Mime="image/jpeg"
            Item:Semantic="GainMap"
            Item:Length="128"
            Item:Padding="4"/>
        </rdf:li>"#
    } else {
        ""
    };
    format!(
        r#"<x:xmpmeta xmlns:x="adobe:ns:meta/">
  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
    <rdf:Description rdf:about=""
      xmlns:Camera="http://ns.google.com/photos/1.0/camera/"
      xmlns:Container="http://ns.google.com/photos/1.0/container/"
      xmlns:Item="http://ns.google.com/photos/1.0/container/item/"
      Camera:MotionPhoto="1"
      Camera:MotionPhotoVersion="1"
      Camera:MotionPhotoPresentationTimestampUs="500000">
      <Container:Directory>
        <rdf:Seq>
          <rdf:li rdf:parseType="Resource">
            <Container:Item
              Item:Mime="image/jpeg"
              Item:Semantic="Primary"
              Item:Length="0"
              Item:Padding="0"/>
          </rdf:li>{gainmap}
          <rdf:li rdf:parseType="Resource">
            <Container:Item
              Item:Mime="video/mp4"
              Item:Semantic="MotionPhoto"
              Item:Length="{mp4_len}"
              Item:Padding="0"/>
          </rdf:li>
        </rdf:Seq>
      </Container:Directory>
    </rdf:Description>
  </rdf:RDF>
</x:xmpmeta>"#
    )
}

#[test]
fn parses_valid_motion_photo_1_0_with_and_without_gainmap() {
    let mp4 = minimal_mp4_clip(b"mp42", 64);

    // 1. 标准 Motion Photo 1.0 JPEG（无 GainMap）
    let xmp = mp_1_0_xmp(mp4.len(), false);
    let jpg_only = jpeg_with_xmp(&xmp, &[]);
    let expected_offset = jpg_only.len() as u64;
    let full = jpeg_with_xmp(&xmp, &mp4);

    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("PXL_10.jpg");
    std::fs::write(&path, &full).unwrap();
    assert_eq!(
        probe_motion_photo(&path),
        Some(MotionPhotoClip {
            offset: expected_offset,
            length: mp4.len() as u64,
        })
    );

    // 2. Ultra HDR GainMap 与 MotionPhoto 共存（GainMap 在 Primary 与 MotionPhoto 之间，共 132 字节）
    let xmp_hdr = mp_1_0_xmp(mp4.len(), true);
    let mut trailing = vec![0x77u8; 132];
    let hdr_jpg_prefix = jpeg_with_xmp(&xmp_hdr, &trailing);
    let hdr_offset = hdr_jpg_prefix.len() as u64;
    trailing.extend_from_slice(&mp4);
    let hdr_full = jpeg_with_xmp(&xmp_hdr, &trailing);
    assert_eq!(
        probe_motion_photo_reader(&mut Cursor::new(hdr_full)),
        Some(MotionPhotoClip {
            offset: hdr_offset,
            length: mp4.len() as u64,
        })
    );
}

#[test]
fn parses_valid_motion_photo_1_0_child_elements_and_heic() {
    let mp4 = minimal_mp4_clip(b"mp42", 48);
    let xmp = format!(
        r#"<x:xmpmeta xmlns:x="adobe:ns:meta/">
  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
    <rdf:Description>
      <Camera:MotionPhoto>1</Camera:MotionPhoto>
      <Container:Directory>
        <rdf:Seq>
          <rdf:li rdf:parseType="Resource">
            <Container:Item>
              <Item:Mime>image/heic</Item:Mime>
              <Item:Semantic>Primary</Item:Semantic>
            </Container:Item>
          </rdf:li>
          <rdf:li rdf:parseType="Resource">
            <Container:Item>
              <Item:Mime>video/mp4</Item:Mime>
              <Item:Semantic>MotionPhoto</Item:Semantic>
              <Item:Length>{}</Item:Length>
              <Item:Padding>8</Item:Padding>
            </Container:Item>
          </rdf:li>
        </rdf:Seq>
      </Container:Directory>
    </rdf:Description>
  </rdf:RDF>
</x:xmpmeta>"#,
        mp4.len()
    );

    // 构造带 `meta` (`iinf` mime + `iloc` idat) 的最小 HEIC，尾部追加 MP4 + 8 字节 Padding。
    fn box4(typ: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let mut b = Vec::with_capacity(8 + payload.len());
        b.extend_from_slice(&((8 + payload.len()) as u32).to_be_bytes());
        b.extend_from_slice(typ);
        b.extend_from_slice(payload);
        b
    }

    let mut ftyp_payload = b"heic".to_vec();
    ftyp_payload.extend_from_slice(&0u32.to_be_bytes());
    ftyp_payload.extend_from_slice(b"heicmif1");
    let ftyp = box4(b"ftyp", &ftyp_payload);

    // infe v2: version(1)+flags(3) + item_id(2)=1 + prot(2)=0 + type("mime") + name("\0") + content_type("application/rdf+xml\0")
    let mut infe = vec![2, 0, 0, 0];
    infe.extend_from_slice(&1u16.to_be_bytes());
    infe.extend_from_slice(&0u16.to_be_bytes());
    infe.extend_from_slice(b"mime");
    infe.push(0);
    infe.extend_from_slice(b"application/rdf+xml\0");
    let mut iinf = vec![0, 0, 0, 0];
    iinf.extend_from_slice(&1u16.to_be_bytes());
    iinf.extend_from_slice(&box4(b"infe", &infe));

    // iloc v1: construction_method=1 (idat), off_size=4, len_size=4, base_size=0, index_size=0
    let mut iloc = vec![1, 0, 0, 0, 0x44, 0x00];
    iloc.extend_from_slice(&1u16.to_be_bytes()); // count=1
    iloc.extend_from_slice(&1u16.to_be_bytes()); // id=1
    iloc.extend_from_slice(&1u16.to_be_bytes()); // method=1 (idat)
    iloc.extend_from_slice(&0u16.to_be_bytes()); // data_ref=0
    iloc.extend_from_slice(&1u16.to_be_bytes()); // extent_count=1
    iloc.extend_from_slice(&0u32.to_be_bytes()); // off=0 inside idat
    iloc.extend_from_slice(&(xmp.len() as u32).to_be_bytes());

    let mut meta_body = vec![0u8; 4];
    meta_body.extend_from_slice(&box4(b"iinf", &iinf));
    meta_body.extend_from_slice(&box4(b"iloc", &iloc));
    meta_body.extend_from_slice(&box4(b"idat", xmp.as_bytes()));
    let meta = box4(b"meta", &meta_body);

    let mut heic = Vec::new();
    heic.extend_from_slice(&ftyp);
    heic.extend_from_slice(&meta);
    let expected_offset = heic.len() as u64;
    heic.extend_from_slice(&mp4);
    heic.extend_from_slice(&[0u8; 8]); // Item:Padding="8"

    assert_eq!(
        probe_motion_photo_reader(&mut Cursor::new(heic)),
        Some(MotionPhotoClip {
            offset: expected_offset,
            length: mp4.len() as u64,
        })
    );
}

#[test]
fn parses_valid_legacy_gcamera_micro_video_offset() {
    let mp4 = minimal_mp4_clip(b"isom", 80);
    let xmp = format!(
        r#"<x:xmpmeta xmlns:x="adobe:ns:meta/">
  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
    <rdf:Description
      xmlns:GCamera="http://ns.google.com/photos/1.0/camera/"
      GCamera:MicroVideo="1"
      GCamera:MicroVideoVersion="1"
      GCamera:MicroVideoOffset="{}"
      GCamera:MicroVideoPresentationTimestampUs="100000"/>
  </rdf:RDF>
</x:xmpmeta>"#,
        mp4.len()
    );
    let jpg_only = jpeg_with_xmp(&xmp, &[]);
    let expected_offset = jpg_only.len() as u64;
    let full = jpeg_with_xmp(&xmp, &mp4);

    assert_eq!(
        probe_motion_photo_reader(&mut Cursor::new(full)),
        Some(MotionPhotoClip {
            offset: expected_offset,
            length: mp4.len() as u64,
        })
    );
}

#[test]
fn rejects_truncated_corrupt_or_recompressed_photos_without_false_live_badge() {
    let mp4 = minimal_mp4_clip(b"mp42", 128);

    // 1. 微信转发重压缩：XMP 被保留但尾部 MP4 被截光（长度不足）
    let xmp_mp1 = mp_1_0_xmp(mp4.len(), false);
    let truncated_mp1 = jpeg_with_xmp(&xmp_mp1, &[]);
    assert_eq!(
        probe_motion_photo_reader(&mut Cursor::new(truncated_mp1)),
        None,
        "MP4 尾部已被截掉的图绝不能打假 LIVE 角标"
    );

    // 2. XMP 保留、总文件体积凑巧比 Item:Length 大（如重新编码成更大画质 JPEG），但计算偏移处不是 `ftyp` 盒子
    let huge_reencoded_jpeg = jpeg_with_xmp(&xmp_mp1, &vec![0x55u8; mp4.len() + 64]);
    assert_eq!(
        probe_motion_photo_reader(&mut Cursor::new(huge_reencoded_jpeg)),
        None,
        "目标偏移没有合法 ftyp 盒子时必须降级为普通静图"
    );

    // 3. 尾部 MP4 少了最后 1 字节（offset 往前漂移 1 字节，不再对齐 `ftyp`）
    let off_by_one = jpeg_with_xmp(&xmp_mp1, &mp4[..mp4.len() - 1]);
    assert_eq!(
        probe_motion_photo_reader(&mut Cursor::new(off_by_one)),
        None
    );

    // 4. 旧版 GCamera:MicroVideoOffset 在截断或错位时同样拒绝
    let xmp_legacy = format!(
        r#"<x:xmpmeta xmlns:x="adobe:ns:meta/">
  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
    <rdf:Description GCamera:MicroVideo="1" GCamera:MicroVideoOffset="{}"/>
  </rdf:RDF>
</x:xmpmeta>"#,
        mp4.len()
    );
    let legacy_truncated = jpeg_with_xmp(&xmp_legacy, &mp4[..mp4.len() / 2]);
    assert_eq!(
        probe_motion_photo_reader(&mut Cursor::new(legacy_truncated)),
        None
    );

    // 5. 显式关闭开关（MotionPhoto="0" / MicroVideo="0"）或长度 0 / 溢出值
    let xmp_disabled =
        mp_1_0_xmp(mp4.len(), false).replace("MotionPhoto=\"1\"", "MotionPhoto=\"0\"");
    assert_eq!(
        probe_motion_photo_reader(&mut Cursor::new(jpeg_with_xmp(&xmp_disabled, &mp4))),
        None
    );
    let xmp_overflow = mp_1_0_xmp(usize::MAX, false);
    assert_eq!(
        probe_motion_photo_reader(&mut Cursor::new(jpeg_with_xmp(&xmp_overflow, &mp4))),
        None
    );

    // 6. 伪造一个 `ftyp` 盒子但 box_size > length（越界畸形盒子）
    let mut bad_ftyp = mp4.clone();
    bad_ftyp[0..4].copy_from_slice(&999_999u32.to_be_bytes());
    assert_eq!(
        probe_motion_photo_reader(&mut Cursor::new(jpeg_with_xmp(&xmp_mp1, &bad_ftyp))),
        None
    );
}

#[test]
fn reads_matching_apple_content_identifier_from_jpeg_heic_and_quicktime_mov() {
    let uuid = "C09DCB26-D321-4254-9F68-2E2E7FA16155";

    // 1. 构造含 Apple iOS MakerNote (tag 0x0011) 的 JPEG EXIF
    let mut mn = Vec::new();
    mn.extend_from_slice(b"Apple iOS\0");
    mn.extend_from_slice(&[0x00, 0x01]);
    mn.extend_from_slice(b"MM");
    // IFD @14: 1 entry, data starts at 14 + 2 + 12 + 4 = 32
    mn.extend_from_slice(&1u16.to_be_bytes());
    mn.extend_from_slice(&0x0011u16.to_be_bytes());
    mn.extend_from_slice(&2u16.to_be_bytes()); // ASCII
    let uuid_nul_len = (uuid.len() + 1) as u32;
    mn.extend_from_slice(&uuid_nul_len.to_be_bytes());
    mn.extend_from_slice(&32u32.to_be_bytes());
    mn.extend_from_slice(&0u32.to_be_bytes());
    assert_eq!(mn.len(), 32);
    mn.extend_from_slice(uuid.as_bytes());
    mn.push(0);

    // TIFF wrapping ExifIFD -> MakerNote (0x927C)
    let mut tiff = Vec::new();
    tiff.extend_from_slice(b"MM\0*");
    tiff.extend_from_slice(&8u32.to_be_bytes());
    // IFD0 @8: 1 entry (0x8769 ExifIFD @26)
    tiff.extend_from_slice(&1u16.to_be_bytes());
    tiff.extend_from_slice(&0x8769u16.to_be_bytes());
    tiff.extend_from_slice(&4u16.to_be_bytes());
    tiff.extend_from_slice(&1u32.to_be_bytes());
    tiff.extend_from_slice(&26u32.to_be_bytes());
    tiff.extend_from_slice(&0u32.to_be_bytes());
    assert_eq!(tiff.len(), 26);
    // ExifIFD @26: 1 entry (0x927C MakerNote @44)
    tiff.extend_from_slice(&1u16.to_be_bytes());
    tiff.extend_from_slice(&0x927Cu16.to_be_bytes());
    tiff.extend_from_slice(&7u16.to_be_bytes()); // UNDEFINED
    tiff.extend_from_slice(&(mn.len() as u32).to_be_bytes());
    tiff.extend_from_slice(&44u32.to_be_bytes());
    tiff.extend_from_slice(&0u32.to_be_bytes());
    assert_eq!(tiff.len(), 44);
    tiff.extend_from_slice(&mn);

    let mut app1 = b"Exif\0\0".to_vec();
    app1.extend_from_slice(&tiff);
    let mut jpeg = vec![0xFF, 0xD8, 0xFF, 0xE1];
    jpeg.extend_from_slice(&((app1.len() + 2) as u16).to_be_bytes());
    jpeg.extend_from_slice(&app1);
    jpeg.extend_from_slice(&[0xFF, 0xD9]);

    let dir = tempfile::tempdir().unwrap();
    let jpg_path = dir.path().join("IMG_0001.JPG");
    std::fs::write(&jpg_path, &jpeg).unwrap();
    assert_eq!(read_content_identifier(&jpg_path).as_deref(), Some(uuid));

    // 2. 构造含 `com.apple.quicktime.content.identifier` 的 QuickTime `.MOV`
    fn box4(typ: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let mut b = Vec::with_capacity(8 + payload.len());
        b.extend_from_slice(&((8 + payload.len()) as u32).to_be_bytes());
        b.extend_from_slice(typ);
        b.extend_from_slice(payload);
        b
    }
    let mut qt_ftyp = b"qt  ".to_vec();
    qt_ftyp.extend_from_slice(&0u32.to_be_bytes());
    qt_ftyp.extend_from_slice(b"qt  ");

    let key_name = b"com.apple.quicktime.content.identifier";
    let mut key_entry = Vec::new();
    key_entry.extend_from_slice(&((8 + key_name.len()) as u32).to_be_bytes());
    key_entry.extend_from_slice(b"mdta");
    key_entry.extend_from_slice(key_name);
    let mut keys = vec![0u8; 4]; // version/flags
    keys.extend_from_slice(&1u32.to_be_bytes()); // entry_count=1
    keys.extend_from_slice(&key_entry);

    let mut data_payload = Vec::new();
    data_payload.extend_from_slice(&1u32.to_be_bytes()); // type=1 UTF-8
    data_payload.extend_from_slice(&0u32.to_be_bytes()); // locale
    data_payload.extend_from_slice(uuid.as_bytes());
    let ilst = box4(&1u32.to_be_bytes(), &box4(b"data", &data_payload));

    let mut qt_meta_body = box4(b"hdlr", &[0u8; 24]);
    qt_meta_body.extend_from_slice(&box4(b"keys", &keys));
    qt_meta_body.extend_from_slice(&box4(b"ilst", &ilst));
    let moov = box4(b"moov", &box4(b"meta", &qt_meta_body));

    let mut mov = box4(b"ftyp", &qt_ftyp);
    mov.extend_from_slice(&moov);
    let mov_path = dir.path().join("IMG_0001.MOV");
    std::fs::write(&mov_path, &mov).unwrap();

    assert_eq!(read_content_identifier(&mov_path).as_deref(), Some(uuid));
    assert_eq!(
        read_content_identifier_reader(&mut Cursor::new(mov)).as_deref(),
        Some(uuid)
    );
}

#[test]
fn reads_apple_content_identifier_from_real_heic_exif_items() {
    let uuid = "E8B3D24A-7F1C-4A9E-8C21-5123456789AB";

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

    fn box4(typ: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let mut b = Vec::with_capacity(8 + payload.len());
        b.extend_from_slice(&((8 + payload.len()) as u32).to_be_bytes());
        b.extend_from_slice(typ);
        b.extend_from_slice(payload);
        b
    }

    let mut iso_exif_item = 6u32.to_be_bytes().to_vec();
    iso_exif_item.extend_from_slice(b"Exif\0\0");
    iso_exif_item.extend_from_slice(&tiff);

    let mut ftyp_payload = b"heic".to_vec();
    ftyp_payload.extend_from_slice(&0u32.to_be_bytes());
    ftyp_payload.extend_from_slice(b"mif1heic");
    let ftyp = box4(b"ftyp", &ftyp_payload);

    let mut infe = vec![2u8, 0, 0, 0];
    infe.extend_from_slice(&1u16.to_be_bytes());
    infe.extend_from_slice(&0u16.to_be_bytes());
    infe.extend_from_slice(b"Exif");
    infe.extend_from_slice(b"Exif\0");
    let infe_box = box4(b"infe", &infe);

    let mut iinf_body = vec![0u8, 0, 0, 0];
    iinf_body.extend_from_slice(&1u16.to_be_bytes());
    iinf_body.extend_from_slice(&infe_box);
    let iinf = box4(b"iinf", &iinf_body);

    let mut iloc_body = vec![1u8, 0, 0, 0, 0x44, 0x00];
    iloc_body.extend_from_slice(&1u16.to_be_bytes());
    iloc_body.extend_from_slice(&1u16.to_be_bytes());
    iloc_body.extend_from_slice(&0u16.to_be_bytes());
    iloc_body.extend_from_slice(&0u16.to_be_bytes());
    iloc_body.extend_from_slice(&1u16.to_be_bytes());
    let off_patch = iloc_body.len();
    iloc_body.extend_from_slice(&0u32.to_be_bytes());
    iloc_body.extend_from_slice(&(iso_exif_item.len() as u32).to_be_bytes());

    let placeholder_meta = {
        let mut m = vec![0u8; 4];
        m.extend_from_slice(&box4(b"hdlr", &[0u8; 24]));
        m.extend_from_slice(&iinf);
        m.extend_from_slice(&box4(b"iloc", &iloc_body));
        box4(b"meta", &m)
    };
    let mdat_payload_offset = (ftyp.len() + placeholder_meta.len() + 8) as u32;
    iloc_body[off_patch..off_patch + 4].copy_from_slice(&mdat_payload_offset.to_be_bytes());

    let mut meta_body = vec![0u8; 4];
    meta_body.extend_from_slice(&box4(b"hdlr", &[0u8; 24]));
    meta_body.extend_from_slice(&iinf);
    meta_body.extend_from_slice(&box4(b"iloc", &iloc_body));
    let mut heic_mdat = ftyp.clone();
    heic_mdat.extend_from_slice(&box4(b"meta", &meta_body));
    heic_mdat.extend_from_slice(&box4(b"mdat", &iso_exif_item));

    let dir = tempfile::tempdir().unwrap();
    let heic_path = dir.path().join("IMG_HEIC_01.HEIC");
    std::fs::write(&heic_path, &heic_mdat).unwrap();
    assert_eq!(read_content_identifier(&heic_path).as_deref(), Some(uuid));

    let mut bare_exif_item = 0u32.to_be_bytes().to_vec();
    bare_exif_item.extend_from_slice(&tiff);
    let mut iloc_idat = vec![1u8, 0, 0, 0, 0x44, 0x00];
    iloc_idat.extend_from_slice(&1u16.to_be_bytes());
    iloc_idat.extend_from_slice(&1u16.to_be_bytes());
    iloc_idat.extend_from_slice(&1u16.to_be_bytes());
    iloc_idat.extend_from_slice(&0u16.to_be_bytes());
    iloc_idat.extend_from_slice(&1u16.to_be_bytes());
    iloc_idat.extend_from_slice(&0u32.to_be_bytes());
    iloc_idat.extend_from_slice(&(bare_exif_item.len() as u32).to_be_bytes());

    let mut meta2 = vec![0u8; 4];
    meta2.extend_from_slice(&box4(b"hdlr", &[0u8; 24]));
    meta2.extend_from_slice(&iinf);
    meta2.extend_from_slice(&box4(b"iloc", &iloc_idat));
    meta2.extend_from_slice(&box4(b"idat", &bare_exif_item));
    let mut heic_idat = ftyp;
    heic_idat.extend_from_slice(&box4(b"meta", &meta2));

    assert_eq!(
        read_content_identifier_reader(&mut Cursor::new(heic_idat)).as_deref(),
        Some(uuid)
    );
}
