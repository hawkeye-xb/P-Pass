//! Android Motion Photo 标准解析 + 防假 `LIVE` 硬校验，以及 Apple Live Photo
//! `ContentIdentifier` 跨容器提取（M2.5 #2264，方案 §3）。
//!
//! 只读文件头、XMP 与容器元数据盒子（绝不解码像素、绝不拆出第二个 MP4 文件）：
//! - Android 11+ Motion Photo 1.0：XMP `Container:Directory` + `Item:Length`
//!   （兼容 `Item:Padding`、与 `GainMap` 共存、属性与子元素两种 RDF 写法）；
//! - Android 旧版：`GCamera:MicroVideoOffset`（自文件末尾倒推偏移）；
//! - **防假 `LIVE` 硬校验**：必须满足 `offset > 0`、`length >= 12`、`offset + length <= file_size`，
//!   且实测 `offset` 位置存在合法 ISO BMFF `ftyp` 盒子（`+4..+8 == "ftyp"`、盒子长度在 `[12, length]`
//!   且 brand 为可见 ASCII）。经微信转发或编辑截断尾部 MP4 的图一律返回 `None`；
//! - Apple Live Photo `ContentIdentifier`：从 JPEG/HEIC EXIF `MakerNote` (`0x0011`) 与
//!   QuickTime MOV `moov/meta/keys+ilst` (`com.apple.quicktime.content.identifier`) 提取。

use std::fs::File;
use std::io::{BufReader, Read, Seek, SeekFrom};
use std::path::Path;

use crate::probe::{detect_bytes, DetectedFormat, DetectedKind};

const MAX_BOX_STEPS: usize = 4096;
const MAX_JPEG_SEGMENTS: usize = 4096;
const MAX_XMP_BYTES: usize = 1024 * 1024;
const SMALL_BOX_CAP: u64 = 16 * 1024 * 1024;
const MAX_IFD_ENTRIES: usize = 256;

/// Android 单文件动态照片内嵌 MP4 片段（已通过 `ftyp` 盒子硬校验）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MotionPhotoClip {
    /// 内嵌 MP4 容器在原文件中的起始字节偏移（严格 `> 0`）。
    pub offset: u64,
    /// 内嵌 MP4 容器字节长度（严格 `> 0`，且 `offset + length <= file_size`）。
    pub length: u64,
}

/// 探测文件是否为合法的 Android Motion Photo；校验不过一律返回 `None`（视作普通静图）。
pub fn probe_motion_photo(path: &Path) -> Option<MotionPhotoClip> {
    let file = File::open(path).ok()?;
    let mut reader = BufReader::new(file);
    probe_motion_photo_reader(&mut reader)
}

/// [`probe_motion_photo`] 的流式 `Read + Seek` 入口。
pub fn probe_motion_photo_reader<R: Read + Seek>(reader: &mut R) -> Option<MotionPhotoClip> {
    let file_size = reader.seek(SeekFrom::End(0)).ok()?;
    if file_size < 20 {
        return None;
    }
    reader.seek(SeekFrom::Start(0)).ok()?;
    let mut prefix = [0u8; 64];
    let n = read_up_to(reader, &mut prefix).ok()?;
    if n < 12 {
        return None;
    }

    let xmp_packets = if prefix[..n].starts_with(&[0xFF, 0xD8]) {
        extract_jpeg_xmp_packets(reader)?
    } else if &prefix[4..8] == b"ftyp" {
        let Some((DetectedKind::Image, fmt, _)) = detect_bytes(&prefix[..n]) else {
            return None;
        };
        if !matches!(fmt, DetectedFormat::Heif | DetectedFormat::Avif) {
            return None;
        }
        extract_heif_xmp_packets(reader, file_size)?
    } else {
        return None;
    };

    for xmp_bytes in xmp_packets {
        if let Some((offset, length)) = parse_motion_photo_xmp(&xmp_bytes, file_size) {
            if verify_mp4_ftyp_at(reader, file_size, offset, length) {
                return Some(MotionPhotoClip { offset, length });
            }
            // 一旦 XMP 显式给出动态照片区间却未能通过 `ftyp` 硬校验，立刻按普通静图处理，绝不猜第二套偏移。
            return None;
        }
    }

    None
}

/// 从 JPEG / HEIC（EXIF Apple MakerNote `0x0011`）或 QuickTime MOV
/// （`moov` -> `meta` -> `keys`/`ilst` `com.apple.quicktime.content.identifier`）提取配对 UUID。
pub fn read_content_identifier(path: &Path) -> Option<String> {
    let file = File::open(path).ok()?;
    let mut reader = BufReader::new(file);
    read_content_identifier_reader(&mut reader)
}

/// [`read_content_identifier`] 的流式 `Read + Seek` 入口。
pub fn read_content_identifier_reader<R: Read + Seek>(reader: &mut R) -> Option<String> {
    let file_size = reader.seek(SeekFrom::End(0)).ok()?;
    if file_size < 12 {
        return None;
    }
    reader.seek(SeekFrom::Start(0)).ok()?;
    let mut prefix = [0u8; 512];
    let n = read_up_to(reader, &mut prefix).ok()?;
    let (kind, fmt, _) = detect_bytes(&prefix[..n])?;

    match (kind, fmt) {
        (DetectedKind::Image, DetectedFormat::Jpeg) => read_exif_content_id_from_container(reader),
        (DetectedKind::Image, DetectedFormat::Heif | DetectedFormat::Avif) => {
            read_exif_content_id_from_container(reader)
                .or_else(|| read_heif_exif_item_content_id(reader, file_size))
        }
        (DetectedKind::Video, DetectedFormat::Mov | DetectedFormat::Mp4) => {
            read_quicktime_content_id(reader, file_size)
        }
        _ => None,
    }
}

fn verify_mp4_ftyp_at<R: Read + Seek>(
    reader: &mut R,
    file_size: u64,
    offset: u64,
    length: u64,
) -> bool {
    if offset == 0 || length < 12 {
        return false;
    }
    let Some(end) = offset.checked_add(length) else {
        return false;
    };
    if end > file_size {
        return false;
    }
    if reader.seek(SeekFrom::Start(offset)).is_err() {
        return false;
    }
    let mut hdr = [0u8; 12];
    if reader.read_exact(&mut hdr).is_err() {
        return false;
    }
    if &hdr[4..8] != b"ftyp" {
        return false;
    }
    let box_size = u64::from(u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]));
    if box_size < 12 || box_size > length {
        return false;
    }
    hdr[8..12].iter().all(|b| (0x20..=0x7E).contains(b))
}

fn read_up_to<R: Read>(r: &mut R, buf: &mut [u8]) -> std::io::Result<usize> {
    let mut total = 0;
    while total < buf.len() {
        match r.read(&mut buf[total..]) {
            Ok(0) => break,
            Ok(n) => total += n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
    Ok(total)
}

// ── JPEG / HEIC XMP 提取 ─────────────────────────────────────────────────────

fn extract_jpeg_xmp_packets<R: Read + Seek>(reader: &mut R) -> Option<Vec<Vec<u8>>> {
    reader.seek(SeekFrom::Start(0)).ok()?;
    let mut soi = [0u8; 2];
    reader.read_exact(&mut soi).ok()?;
    if soi != [0xFF, 0xD8] {
        return None;
    }
    let mut packets = Vec::new();
    for _ in 0..MAX_JPEG_SEGMENTS {
        let mut b = [0u8; 1];
        if reader.read_exact(&mut b).is_err() {
            break;
        }
        if b[0] != 0xFF {
            continue;
        }
        while b[0] == 0xFF {
            if reader.read_exact(&mut b).is_err() {
                return Some(packets);
            }
        }
        let marker = b[0];
        if marker == 0x00 || marker == 0x01 || (0xD0..=0xD7).contains(&marker) {
            continue;
        }
        if marker == 0xD9 || marker == 0xDA {
            break;
        }
        let mut len_bytes = [0u8; 2];
        reader.read_exact(&mut len_bytes).ok()?;
        let seg_len = u16::from_be_bytes(len_bytes);
        if seg_len < 2 {
            return None;
        }
        let payload_len = usize::from(seg_len - 2);
        if marker == 0xE1 && payload_len > 0 && payload_len <= MAX_XMP_BYTES {
            let mut payload = vec![0u8; payload_len];
            reader.read_exact(&mut payload).ok()?;
            if let Some(xmp) = strip_jpeg_xmp_header(&payload) {
                packets.push(xmp.to_vec());
            }
        } else if payload_len > 0 {
            reader.seek(SeekFrom::Current(payload_len as i64)).ok()?;
        }
    }
    Some(packets)
}

fn strip_jpeg_xmp_header(payload: &[u8]) -> Option<&[u8]> {
    if let Some(nul) = payload.iter().take(64).position(|&b| b == 0) {
        let hdr = &payload[..nul];
        if hdr.starts_with(b"http") && hdr.ends_with(b"ns.adobe.com/xap/1.0/") {
            return Some(&payload[nul + 1..]);
        }
    }
    if payload.starts_with(b"<?xpacket") || payload.starts_with(b"<x:xmpmeta") {
        return Some(payload);
    }
    None
}

fn extract_heif_xmp_packets<R: Read + Seek>(
    reader: &mut R,
    file_size: u64,
) -> Option<Vec<Vec<u8>>> {
    let meta = read_top_level_meta_box(reader, file_size)?;
    if meta.len() < 4 {
        return None;
    }
    let meta_body = &meta[4..];
    let items = collect_heif_items(meta_body, Some(b"mime"))?;
    let idat_body = find_child_box(meta_body, b"idat");
    let mut packets = Vec::new();
    for item in items {
        if let Some(bytes) = read_iloc_item_bytes(reader, file_size, meta_body, idat_body, item.id)
        {
            if bytes.len() <= MAX_XMP_BYTES && looks_like_xmp(&bytes) {
                packets.push(bytes);
            }
        }
    }
    Some(packets)
}

fn looks_like_xmp(bytes: &[u8]) -> bool {
    let sample = &bytes[..bytes.len().min(512)];
    let Ok(s) = std::str::from_utf8(sample) else {
        return false;
    };
    s.contains("xmpmeta") || s.contains("rdf:RDF") || s.contains("<?xpacket")
}

// ── Motion Photo 1.0 & MicroVideoOffset XMP 解析 ─────────────────────────────

#[derive(Debug, Default)]
struct DirectoryItem {
    mime: Option<String>,
    semantic: Option<String>,
    length: Option<u64>,
    padding: Option<u64>,
}

#[derive(Debug, Default)]
struct ParsedMotionXmp {
    motion_photo_flag: Option<bool>,
    micro_video_flag: Option<bool>,
    micro_video_offset: Option<u64>,
    dir_items: Vec<DirectoryItem>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TextField {
    MotionPhoto,
    MicroVideo,
    MicroVideoOffset,
    ItemMime,
    ItemSemantic,
    ItemLength,
    ItemPadding,
}

fn parse_motion_photo_xmp(bytes: &[u8], file_size: u64) -> Option<(u64, u64)> {
    let s = std::str::from_utf8(bytes).ok()?;
    let s = s.strip_prefix('\u{FEFF}').unwrap_or(s);
    let parsed = parse_xmp_fields(s);

    // 1. 优先解析 Android 11+ Motion Photo 1.0（Container:Directory + Item:Length）。
    if let Some(idx) = find_motion_photo_item_index(&parsed) {
        if parsed.motion_photo_flag == Some(false) {
            return None;
        }
        let item = &parsed.dir_items[idx];
        let length = item.length.filter(|&l| l > 0)?;
        let mut suffix = item.padding.unwrap_or(0);
        for later in &parsed.dir_items[idx + 1..] {
            suffix = suffix
                .checked_add(later.length.unwrap_or(0))?
                .checked_add(later.padding.unwrap_or(0))?;
        }
        let offset = file_size.checked_sub(suffix)?.checked_sub(length)?;
        return Some((offset, length));
    }

    // 2. 回退旧版 GCamera:MicroVideoOffset（自文件末尾倒推长度）。
    if let Some(mv_len) = parsed.micro_video_offset.filter(|&l| l > 0) {
        if parsed.micro_video_flag == Some(false) {
            return None;
        }
        let offset = file_size.checked_sub(mv_len)?;
        return Some((offset, mv_len));
    }

    None
}

fn find_motion_photo_item_index(parsed: &ParsedMotionXmp) -> Option<usize> {
    for (idx, item) in parsed.dir_items.iter().enumerate() {
        let is_video_mime = item
            .mime
            .as_deref()
            .is_some_and(|m| m.trim().to_ascii_lowercase().starts_with("video/"));
        let is_motion_semantic = item
            .semantic
            .as_deref()
            .is_some_and(|s| s.trim().eq_ignore_ascii_case("MotionPhoto"));
        if is_motion_semantic && (item.mime.is_none() || is_video_mime) {
            return Some(idx);
        }
        if parsed.motion_photo_flag == Some(true) && is_video_mime && item.semantic.is_none() {
            return Some(idx);
        }
    }
    None
}

fn parse_xmp_fields(xml: &str) -> ParsedMotionXmp {
    let mut out = ParsedMotionXmp::default();
    let mut pos = 0usize;
    let bytes = xml.as_bytes();
    let mut stack: Vec<String> = Vec::new();
    let mut dir_depth = 0usize;
    let mut current_item: Option<DirectoryItem> = None;
    let mut active_text: Option<(usize, TextField, String)> = None;

    while pos < bytes.len() {
        let Some(lt_rel) = xml[pos..].find('<') else {
            break;
        };
        let text_slice = &xml[pos..pos + lt_rel];
        if let Some((_, _, ref mut buf)) = active_text {
            buf.push_str(text_slice);
        }
        let tag_start = pos + lt_rel;
        if xml[tag_start..].starts_with("<!--") {
            let Some(end_rel) = xml[tag_start + 4..].find("-->") else {
                break;
            };
            pos = tag_start + 4 + end_rel + 3;
            continue;
        }
        if xml[tag_start..].starts_with("<?") {
            let Some(end_rel) = xml[tag_start + 2..].find("?>") else {
                break;
            };
            pos = tag_start + 2 + end_rel + 2;
            continue;
        }
        if xml[tag_start..].starts_with("<![CDATA[") {
            let Some(end_rel) = xml[tag_start + 9..].find("]]>") else {
                break;
            };
            if let Some((_, _, ref mut buf)) = active_text {
                buf.push_str(&xml[tag_start + 9..tag_start + 9 + end_rel]);
            }
            pos = tag_start + 9 + end_rel + 3;
            continue;
        }
        let Some(gt_rel) = find_tag_close(&xml[tag_start + 1..]) else {
            break;
        };
        let tag_inner = xml[tag_start + 1..tag_start + 1 + gt_rel].trim();
        pos = tag_start + 1 + gt_rel + 1;

        if let Some(close_name) = tag_inner.strip_prefix('/') {
            let close_local = local_name(close_name.trim());
            if let Some((depth, field, buf)) = active_text.take() {
                if stack.len() == depth {
                    apply_field(&mut out, current_item.as_mut(), field, buf.trim());
                } else {
                    active_text = Some((depth, field, buf));
                }
            }
            if let Some(top) = stack.last() {
                if top == close_local {
                    if close_local == "li" && dir_depth > 0 {
                        if let Some(it) = current_item.take() {
                            out.dir_items.push(it);
                        }
                    } else if close_local == "Directory" && dir_depth > 0 {
                        dir_depth -= 1;
                    }
                    stack.pop();
                }
            }
            continue;
        }

        let (raw_body, self_closing) = match tag_inner.strip_suffix('/') {
            Some(stripped) => (stripped.trim_end(), true),
            None => (tag_inner, false),
        };
        let Some((qname, attrs)) = parse_tag_name_and_attrs(raw_body) else {
            continue;
        };
        let local = local_name(qname);

        if local == "Directory" && !self_closing {
            dir_depth += 1;
        }
        if dir_depth > 0 && local == "li" {
            current_item = Some(DirectoryItem::default());
        }

        for (attr_qname, attr_val) in &attrs {
            let attr_local = local_name(attr_qname);
            if dir_depth > 0 {
                if let Some(item) = current_item.as_mut() {
                    match attr_local {
                        "Mime" => item.mime = Some(attr_val.clone()),
                        "Semantic" => item.semantic = Some(attr_val.clone()),
                        "Length" => item.length = attr_val.trim().parse::<u64>().ok(),
                        "Padding" => item.padding = attr_val.trim().parse::<u64>().ok(),
                        _ => {}
                    }
                }
            } else {
                match attr_local {
                    "MotionPhoto" => out.motion_photo_flag = parse_flag_01(attr_val),
                    "MicroVideo" => out.micro_video_flag = parse_flag_01(attr_val),
                    "MicroVideoOffset" => {
                        out.micro_video_offset = attr_val.trim().parse::<u64>().ok();
                    }
                    _ => {}
                }
            }
        }

        if self_closing {
            if dir_depth > 0 && local == "li" {
                if let Some(it) = current_item.take() {
                    out.dir_items.push(it);
                }
            }
        } else {
            stack.push(local.to_string());
            let field = if dir_depth > 0 && current_item.is_some() {
                match local {
                    "Mime" => Some(TextField::ItemMime),
                    "Semantic" => Some(TextField::ItemSemantic),
                    "Length" => Some(TextField::ItemLength),
                    "Padding" => Some(TextField::ItemPadding),
                    _ => None,
                }
            } else if dir_depth == 0 {
                match local {
                    "MotionPhoto" => Some(TextField::MotionPhoto),
                    "MicroVideo" => Some(TextField::MicroVideo),
                    "MicroVideoOffset" => Some(TextField::MicroVideoOffset),
                    _ => None,
                }
            } else {
                None
            };
            if let Some(f) = field {
                active_text = Some((stack.len(), f, String::new()));
            }
        }
    }

    out
}

fn apply_field(
    out: &mut ParsedMotionXmp,
    item: Option<&mut DirectoryItem>,
    field: TextField,
    val: &str,
) {
    match field {
        TextField::MotionPhoto => out.motion_photo_flag = parse_flag_01(val),
        TextField::MicroVideo => out.micro_video_flag = parse_flag_01(val),
        TextField::MicroVideoOffset => out.micro_video_offset = val.parse::<u64>().ok(),
        TextField::ItemMime => {
            if let Some(it) = item {
                it.mime = Some(val.to_string());
            }
        }
        TextField::ItemSemantic => {
            if let Some(it) = item {
                it.semantic = Some(val.to_string());
            }
        }
        TextField::ItemLength => {
            if let Some(it) = item {
                it.length = val.parse::<u64>().ok();
            }
        }
        TextField::ItemPadding => {
            if let Some(it) = item {
                it.padding = val.parse::<u64>().ok();
            }
        }
    }
}

fn parse_flag_01(val: &str) -> Option<bool> {
    match val.trim() {
        "1" | "true" | "True" => Some(true),
        "0" | "false" | "False" => Some(false),
        _ => None,
    }
}

fn local_name(qname: &str) -> &str {
    qname.rsplit_once(':').map_or(qname, |(_, local)| local)
}

fn find_tag_close(s: &str) -> Option<usize> {
    let mut quote: Option<u8> = None;
    for (idx, b) in s.bytes().enumerate() {
        match quote {
            Some(q) if b == q => quote = None,
            Some(_) => {}
            None if b == b'"' || b == b'\'' => quote = Some(b),
            None if b == b'>' => return Some(idx),
            None => {}
        }
    }
    None
}

fn parse_tag_name_and_attrs(raw: &str) -> Option<(&str, Vec<(&str, String)>)> {
    let bytes = raw.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() && bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    let name_start = i;
    while i < bytes.len() && !bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    if i == name_start {
        return None;
    }
    let tag_name = &raw[name_start..i];
    let mut attrs = Vec::new();
    while i < bytes.len() {
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        let attr_start = i;
        while i < bytes.len() && !bytes[i].is_ascii_whitespace() && bytes[i] != b'=' {
            i += 1;
        }
        if i == attr_start {
            break;
        }
        let attr_name = &raw[attr_start..i];
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() || bytes[i] != b'=' {
            continue;
        }
        i += 1;
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        let q = bytes[i];
        if q != b'"' && q != b'\'' {
            break;
        }
        i += 1;
        let val_start = i;
        while i < bytes.len() && bytes[i] != q {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        attrs.push((attr_name, raw[val_start..i].to_string()));
        i += 1;
    }
    Some((tag_name, attrs))
}

// ── Apple Live Photo ContentIdentifier 提取 ──────────────────────────────────

fn read_exif_content_id_from_container<R: Read + Seek>(reader: &mut R) -> Option<String> {
    reader.seek(SeekFrom::Start(0)).ok()?;
    let mut buf = BufReader::new(reader);
    let exif = exif::Reader::new().read_from_container(&mut buf).ok()?;
    content_id_from_exif(&exif)
}

fn read_heif_exif_item_content_id<R: Read + Seek>(
    reader: &mut R,
    file_size: u64,
) -> Option<String> {
    let meta = read_top_level_meta_box(reader, file_size)?;
    if meta.len() < 4 {
        return None;
    }
    let meta_body = &meta[4..];
    let items = collect_heif_items(meta_body, Some(b"Exif"))?;
    let idat_body = find_child_box(meta_body, b"idat");
    for item in items {
        let Some(raw) = read_iloc_item_bytes(reader, file_size, meta_body, idat_body, item.id)
        else {
            continue;
        };
        if raw.len() < 8 {
            continue;
        }
        // ISO/IEC 23008-12 Exif item: 4-byte BE exif_tiff_header_offset, then TIFF (or "Exif\0\0" + TIFF).
        let tiff_off = u32::from_be_bytes([raw[0], raw[1], raw[2], raw[3]]) as usize;
        let after_hdr = raw.get(4..)?;
        let candidate = after_hdr.get(tiff_off..).unwrap_or(after_hdr);
        let tiff = candidate.strip_prefix(b"Exif\0\0").unwrap_or(candidate);
        if let Ok(exif) = exif::Reader::new().read_raw(tiff.to_vec()) {
            if let Some(id) = content_id_from_exif(&exif) {
                return Some(id);
            }
        }
    }
    None
}

fn content_id_from_exif(exif: &exif::Exif) -> Option<String> {
    let field = exif.get_field(exif::Tag::MakerNote, exif::In::PRIMARY)?;
    let bytes = match &field.value {
        exif::Value::Undefined(b, _) => b.as_slice(),
        _ => return None,
    };
    parse_apple_makernote_content_id(bytes)
}

/// 解析 Apple iOS EXIF MakerNote（`Apple iOS\0` + 2B 版本 + `MM`/`II` + IFD @14），
/// 提取 tag `0x0011` (`ContentIdentifier`)。
fn parse_apple_makernote_content_id(mn: &[u8]) -> Option<String> {
    if !mn.starts_with(b"Apple iOS\0") || mn.len() < 16 {
        return None;
    }
    let le = match &mn[12..14] {
        b"MM" => false,
        b"II" => true,
        _ => return None,
    };
    let count = usize::from(read_u16(mn.get(14..16)?, le)).min(MAX_IFD_ENTRIES);
    for i in 0..count {
        let off = 16 + i * 12;
        let entry = mn.get(off..off + 12)?;
        let tag = read_u16(&entry[0..2], le);
        let fmt = read_u16(&entry[2..4], le);
        let cnt = read_u32(&entry[4..8], le) as usize;
        if tag == 0x0011 && fmt == 2 && cnt > 0 && cnt <= 256 {
            let raw = if cnt <= 4 {
                entry.get(8..8 + cnt)?
            } else {
                let ptr = read_u32(&entry[8..12], le) as usize;
                mn.get(ptr..ptr.checked_add(cnt)?)?
            };
            let s = std::str::from_utf8(raw).ok()?.trim_end_matches('\0').trim();
            if !s.is_empty() {
                return Some(s.to_string());
            }
        }
    }
    None
}

fn read_quicktime_content_id<R: Read + Seek>(reader: &mut R, file_size: u64) -> Option<String> {
    reader.seek(SeekFrom::Start(0)).ok()?;
    for _ in 0..MAX_BOX_STEPS {
        let (typ, payload_pos, box_end) = next_box(reader, file_size)?;
        if &typ == b"moov" {
            return parse_moov_for_content_id(reader, payload_pos, box_end);
        }
        reader.seek(SeekFrom::Start(box_end)).ok()?;
    }
    None
}

fn parse_moov_for_content_id<R: Read + Seek>(
    reader: &mut R,
    start: u64,
    end: u64,
) -> Option<String> {
    reader.seek(SeekFrom::Start(start)).ok()?;
    for _ in 0..MAX_BOX_STEPS {
        let pos = reader.stream_position().ok()?;
        if pos >= end {
            break;
        }
        let (typ, payload_pos, box_end) = next_box(reader, end)?;
        match &typ {
            b"meta" => {
                let len = box_end.checked_sub(payload_pos)?;
                if len <= SMALL_BOX_CAP {
                    let mut buf = vec![0u8; len as usize];
                    if reader.read_exact(&mut buf).is_ok() {
                        if let Some(id) = parse_qt_meta_content_id(&buf) {
                            return Some(id);
                        }
                    }
                }
            }
            b"udta" => {
                if let Some(id) = parse_moov_for_content_id(reader, payload_pos, box_end) {
                    return Some(id);
                }
            }
            _ => {}
        }
        reader.seek(SeekFrom::Start(box_end)).ok()?;
    }
    None
}

fn parse_qt_meta_content_id(meta_payload: &[u8]) -> Option<String> {
    // QuickTime `moov/meta` 可能是无 version/flags 的裸容器，也可能是 4 字节 FullBox。
    let body = if looks_like_qt_meta_children(meta_payload) {
        meta_payload
    } else if meta_payload.len() >= 4 && looks_like_qt_meta_children(&meta_payload[4..]) {
        &meta_payload[4..]
    } else {
        return None;
    };

    let keys_payload = find_child_box(body, b"keys")?;
    let ilst_payload = find_child_box(body, b"ilst")?;
    let target_idx = find_qt_key_index(keys_payload, b"com.apple.quicktime.content.identifier")?;
    read_qt_ilst_value(ilst_payload, target_idx)
}

fn looks_like_qt_meta_children(buf: &[u8]) -> bool {
    let Some((typ, _, _)) = slice_box(buf, 0) else {
        return false;
    };
    matches!(&typ, b"hdlr" | b"keys" | b"ilst")
}

fn find_qt_key_index(keys_payload: &[u8], target: &[u8]) -> Option<u32> {
    if keys_payload.len() < 8 {
        return None;
    }
    let count = u32::from_be_bytes([
        keys_payload[4],
        keys_payload[5],
        keys_payload[6],
        keys_payload[7],
    ]);
    let mut off = 8usize;
    for idx in 1..=count.min(4096) {
        let hdr = keys_payload.get(off..off + 8)?;
        let key_size = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as usize;
        if key_size < 8 {
            return None;
        }
        let next = off.checked_add(key_size)?;
        let key_name = keys_payload.get(off + 8..next)?;
        if key_name == target {
            return Some(idx);
        }
        off = next;
    }
    None
}

fn read_qt_ilst_value(ilst_payload: &[u8], target_idx: u32) -> Option<String> {
    let mut off = 0usize;
    while let Some((typ, payload, next)) = slice_box(ilst_payload, off) {
        let idx = u32::from_be_bytes(typ);
        if idx == target_idx {
            let mut doff = 0usize;
            while let Some((dtyp, dpayload, dnext)) = slice_box(payload, doff) {
                if &dtyp == b"data" && dpayload.len() >= 8 {
                    let data_type =
                        u32::from_be_bytes([dpayload[0], dpayload[1], dpayload[2], dpayload[3]]);
                    let raw = &dpayload[8..];
                    let text = match data_type {
                        1 => std::str::from_utf8(raw).ok().map(str::to_string),
                        2 if raw.len().is_multiple_of(2) => {
                            let units: Vec<u16> = raw
                                .as_chunks::<2>()
                                .0
                                .iter()
                                .map(|c| u16::from_be_bytes(*c))
                                .collect();
                            String::from_utf16(&units).ok()
                        }
                        _ => None,
                    };
                    if let Some(s) = text {
                        let clean = s.trim_end_matches('\0').trim();
                        if !clean.is_empty() {
                            return Some(clean.to_string());
                        }
                    }
                }
                doff = dnext;
            }
        }
        off = next;
    }
    None
}

// ── ISOBMFF / HEIC `meta` 公共读取辅助 ───────────────────────────────────────

struct HeifItem {
    id: u32,
}

fn read_top_level_meta_box<R: Read + Seek>(reader: &mut R, file_size: u64) -> Option<Vec<u8>> {
    reader.seek(SeekFrom::Start(0)).ok()?;
    for _ in 0..MAX_BOX_STEPS {
        let (typ, payload_pos, box_end) = next_box(reader, file_size)?;
        if &typ == b"meta" {
            let len = box_end.checked_sub(payload_pos)?;
            if !(4..=SMALL_BOX_CAP).contains(&len) {
                return None;
            }
            let mut buf = vec![0u8; len as usize];
            reader.read_exact(&mut buf).ok()?;
            return Some(buf);
        }
        reader.seek(SeekFrom::Start(box_end)).ok()?;
    }
    None
}

fn collect_heif_items(meta_body: &[u8], wanted_type: Option<&[u8; 4]>) -> Option<Vec<HeifItem>> {
    let iinf = find_child_box(meta_body, b"iinf")?;
    if iinf.is_empty() {
        return Some(Vec::new());
    }
    let version = iinf[0];
    let mut off = 4 + if version == 0 { 2 } else { 4 };
    let mut out = Vec::new();
    while let Some((typ, payload, next)) = slice_box(iinf, off) {
        if &typ == b"infe" && payload.len() >= 8 {
            let v = payload[0];
            if v >= 2 {
                let p = 4usize;
                let (id, after) = if v == 2 {
                    let s = payload.get(p..p + 2)?;
                    (u32::from(u16::from_be_bytes([s[0], s[1]])), p + 2)
                } else {
                    let s = payload.get(p..p + 4)?;
                    (u32::from_be_bytes([s[0], s[1], s[2], s[3]]), p + 4)
                };
                let item_type = payload.get(after + 2..after + 6)?;
                if wanted_type.is_none_or(|w| item_type == w) {
                    out.push(HeifItem { id });
                }
            }
        }
        off = next;
    }
    Some(out)
}

fn read_iloc_item_bytes<R: Read + Seek>(
    reader: &mut R,
    file_size: u64,
    meta_body: &[u8],
    idat_body: Option<&[u8]>,
    target_id: u32,
) -> Option<Vec<u8>> {
    let iloc = find_child_box(meta_body, b"iloc")?;
    let mut r = SliceReader { b: iloc, p: 0 };
    let version = r.u8()?;
    r.skip(3)?;
    let sizes = r.u8()?;
    let (off_size, len_size) = ((sizes >> 4) as usize, (sizes & 0xF) as usize);
    let sizes2 = r.u8()?;
    let base_size = (sizes2 >> 4) as usize;
    let index_size = if version == 1 || version == 2 {
        (sizes2 & 0xF) as usize
    } else {
        0
    };
    let count = if version < 2 { r.uint(2)? } else { r.uint(4)? };
    for _ in 0..count.min(4096) {
        let id = if version < 2 { r.uint(2)? } else { r.uint(4)? } as u32;
        let method = if version == 1 || version == 2 {
            r.uint(2)? & 0xF
        } else {
            0
        };
        r.skip(2)?;
        let base = r.uint(base_size)?;
        let extents = r.uint(2)?;
        let mut collected = Vec::new();
        let mut matched = false;
        for _ in 0..extents.min(64) {
            r.uint(index_size)?;
            let off = r.uint(off_size)?;
            let len = r.uint(len_size)?;
            if id == target_id && len > 0 && len <= MAX_XMP_BYTES as u64 {
                matched = true;
                let start = base.checked_add(off)?;
                if method == 0 {
                    let end = start.checked_add(len)?;
                    if end > file_size {
                        return None;
                    }
                    let mut chunk = vec![0u8; len as usize];
                    reader.seek(SeekFrom::Start(start)).ok()?;
                    reader.read_exact(&mut chunk).ok()?;
                    collected.extend_from_slice(&chunk);
                } else if method == 1 {
                    let idat = idat_body?;
                    let s = usize::try_from(start).ok()?;
                    let e = s.checked_add(len as usize)?;
                    collected.extend_from_slice(idat.get(s..e)?);
                } else {
                    return None;
                }
            }
        }
        if matched && !collected.is_empty() {
            return Some(collected);
        }
    }
    None
}

fn find_child_box<'a>(buf: &'a [u8], wanted: &[u8; 4]) -> Option<&'a [u8]> {
    let mut off = 0usize;
    while let Some((typ, payload, next)) = slice_box(buf, off) {
        if &typ == wanted {
            return Some(payload);
        }
        off = next;
    }
    None
}

fn slice_box(buf: &[u8], off: usize) -> Option<([u8; 4], &[u8], usize)> {
    let hdr = buf.get(off..off + 8)?;
    let size32 = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]);
    let typ = [hdr[4], hdr[5], hdr[6], hdr[7]];
    let (header_len, box_size) = match size32 {
        0 => (8usize, buf.len().checked_sub(off)?),
        1 => {
            let ext = buf.get(off + 8..off + 16)?;
            let sz64 = u64::from_be_bytes([
                ext[0], ext[1], ext[2], ext[3], ext[4], ext[5], ext[6], ext[7],
            ]);
            (16usize, usize::try_from(sz64).ok()?)
        }
        n if n >= 8 => (8usize, n as usize),
        _ => return None,
    };
    if box_size < header_len {
        return None;
    }
    let next = off.checked_add(box_size)?;
    if next > buf.len() {
        return None;
    }
    Some((typ, &buf[off + header_len..next], next))
}

fn next_box<R: Read + Seek>(reader: &mut R, limit: u64) -> Option<([u8; 4], u64, u64)> {
    let start = reader.stream_position().ok()?;
    if start.checked_add(8)? > limit {
        return None;
    }
    let mut hdr = [0u8; 8];
    reader.read_exact(&mut hdr).ok()?;
    let size32 = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]);
    let typ = [hdr[4], hdr[5], hdr[6], hdr[7]];
    let (header_len, box_end) = match size32 {
        0 => (8u64, limit),
        1 => {
            if start.checked_add(16)? > limit {
                return None;
            }
            let mut ext = [0u8; 8];
            reader.read_exact(&mut ext).ok()?;
            let sz64 = u64::from_be_bytes(ext);
            if sz64 < 16 {
                return None;
            }
            (16u64, start.checked_add(sz64)?.min(limit))
        }
        n if n >= 8 => (8u64, start.checked_add(u64::from(n))?.min(limit)),
        _ => return None,
    };
    let payload_pos = start.checked_add(header_len)?;
    if box_end < payload_pos {
        return None;
    }
    Some((typ, payload_pos, box_end))
}

struct SliceReader<'a> {
    b: &'a [u8],
    p: usize,
}

impl SliceReader<'_> {
    fn u8(&mut self) -> Option<u8> {
        let v = *self.b.get(self.p)?;
        self.p += 1;
        Some(v)
    }
    fn skip(&mut self, n: usize) -> Option<()> {
        let next = self.p.checked_add(n)?;
        (next <= self.b.len()).then(|| self.p = next)
    }
    fn uint(&mut self, n: usize) -> Option<u64> {
        if n > 8 {
            return None;
        }
        let next = self.p.checked_add(n)?;
        let s = self.b.get(self.p..next)?;
        let v = s.iter().fold(0u64, |acc, x| (acc << 8) | u64::from(*x));
        self.p = next;
        Some(v)
    }
}

fn read_u16(b: &[u8], le: bool) -> u16 {
    if le {
        u16::from_le_bytes([b[0], b[1]])
    } else {
        u16::from_be_bytes([b[0], b[1]])
    }
}

fn read_u32(b: &[u8], le: bool) -> u32 {
    if le {
        u32::from_le_bytes([b[0], b[1], b[2], b[3]])
    } else {
        u32::from_be_bytes([b[0], b[1], b[2], b[3]])
    }
}
