//! 内容魔数媒体探测与无像素头部元数据提取（M1 #2150，方案 §4）。
//!
//! 只看字节魔数、容器盒子（ISOBMFF `ftyp` / `meta` / `moov`）与 IFD / EXIF 头，
//! **绝不解码像素**、**绝不依赖文件扩展名**：
//! - 常见位图：JPEG、PNG、GIF、WebP、BMP、ICO、TIFF；
//! - ISOBMFF `ftyp` 家族：HEIC/HEIF、AVIF、Canon CR3、MP4、QuickTime MOV；
//! - 相机 RAW：DNG、CR2、CR3、NEF、ARW、RAF、RW2、ORF、PEF、SRW 等；
//! - 其它视频容器：WebM / MKV / AVI / MPEG / FLV 等（经 `infer` 魔数识别）。
//!
//! 方向与宽高契约：
//! - 位图 / TIFF / RAW：按 EXIF `Orientation` `5..=8` 交换宽高；
//! - HEIC / HEIF / AVIF：按 ISO/IEC 23008-12 §A.2.1 主项 `ispe`（含 `clap` 裁剪）取尺寸；
//!   存在 `irot` 时以 `(angle & 1) == 1` 判定 90°/270° 旋转，**不再叠加 EXIF Orientation**
//!   （手机竖拍 HEIC 常同时写 `irot` 与 EXIF `Orientation=6` 描述同一次旋转）；仅无 `irot` 时回退 EXIF；
//! - MP4 / MOV：流式遍历 `moov`（`Seek` O(1) 跳过 `mdat`），支持 v0/v1 `mvhd`/`mdhd` 毫秒时长与
//!   v0/v1 `tkhd` 16.16 定点宽高 + 3×3 旋转矩阵（90°/270° 自动交换宽高），缺失时回退 `nom-exif`。

use std::collections::HashSet;
use std::fs::File;
use std::io::{BufReader, Read, Seek, SeekFrom};
use std::path::Path;

use nom_exif::{
    EntryValue, Exif, ExifTag, MediaKind as NomKind, MediaParser, MediaSource, TrackInfoTag,
};

/// 媒体大类（按内容魔数判定，不看扩展名）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DetectedKind {
    Image,
    Video,
}

/// 细分容器格式（供解码分流与头部解析使用）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DetectedFormat {
    Jpeg,
    Png,
    Gif,
    Webp,
    Bmp,
    Ico,
    Tiff,
    Heif,
    Avif,
    Raw,
    Mp4,
    Mov,
    OtherVideo,
}

/// 无像素头部探测结果；任何破损或未知字段均诚实返回 `None`，永不报错或恐慌。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ProbedMedia {
    pub kind: Option<DetectedKind>,
    pub format: Option<DetectedFormat>,
    pub mime: Option<&'static str>,
    /// 显示方向修正后的像素宽。
    pub width: Option<u32>,
    /// 显示方向修正后的像素高。
    pub height: Option<u32>,
    /// 视频毫秒时长（静态图片恒为 `None`）。
    pub duration_ms: Option<u64>,
    /// EXIF Orientation `1..=8`（存在时返回）。
    pub orientation: Option<u16>,
}

const MAGIC_PREFIX_CAP: usize = 4096;
const MAX_IFD_VISITS: usize = 32;
const MAX_BOX_STEPS: usize = 4096;
const SMALL_BOX_CAP: u64 = 16 * 1024 * 1024;

/// 仅凭前若干字节（建议 ≤ 4096）按魔数判定大类、细分格式与标准 MIME。
pub fn detect_bytes(prefix: &[u8]) -> Option<(DetectedKind, DetectedFormat, &'static str)> {
    if prefix.len() < 4 {
        return None;
    }

    // 1. 专属相机 RAW 魔数头（先于通用 TIFF / ISOBMFF 分支）。
    if prefix.starts_with(b"FUJIFILMCCD-RAW ") {
        return Some((DetectedKind::Image, DetectedFormat::Raw, "image/x-fuji-raf"));
    }
    if prefix.starts_with(b"IIRO") || prefix.starts_with(b"IIRS") || prefix.starts_with(b"MMOR") {
        return Some((
            DetectedKind::Image,
            DetectedFormat::Raw,
            "image/x-olympus-orf",
        ));
    }
    if prefix.starts_with(b"IIU\x00") {
        return Some((
            DetectedKind::Image,
            DetectedFormat::Raw,
            "image/x-panasonic-rw2",
        ));
    }
    if (prefix.starts_with(b"II*\x00") || prefix.starts_with(b"MM\x00*"))
        && prefix.len() >= 10
        && &prefix[8..10] == b"CR"
    {
        return Some((
            DetectedKind::Image,
            DetectedFormat::Raw,
            "image/x-canon-cr2",
        ));
    }

    // 2. ISOBMFF `ftyp` 盒子：区分 CR3 / AVIF / HEIC / MOV / MP4。
    if prefix.len() >= 12 && &prefix[4..8] == b"ftyp" {
        if let Some(hit) = classify_ftyp(prefix) {
            return Some(hit);
        }
    }

    // 3. TIFF 容器：检查前缀内可达 IFD 是否携带 DNG / CFA / 相机 RAW 特征标签。
    if prefix.starts_with(b"II*\x00") || prefix.starts_with(b"MM\x00*") {
        if let Some(raw_mime) = sniff_tiff_raw_in_prefix(prefix) {
            return Some((DetectedKind::Image, DetectedFormat::Raw, raw_mime));
        }
        if let Some(kind) = infer::get(prefix) {
            let mime = kind.mime_type();
            if is_raw_mime(mime) {
                return Some((DetectedKind::Image, DetectedFormat::Raw, mime));
            }
        }
        return Some((DetectedKind::Image, DetectedFormat::Tiff, "image/tiff"));
    }

    // 4. 常见位图显式魔数 + `infer` 兜底。
    if prefix.starts_with(&[0xFF, 0xD8, 0xFF]) {
        return Some((DetectedKind::Image, DetectedFormat::Jpeg, "image/jpeg"));
    }
    if prefix.starts_with(b"\x89PNG\r\n\x1a\n") {
        return Some((DetectedKind::Image, DetectedFormat::Png, "image/png"));
    }
    if prefix.starts_with(b"GIF87a") || prefix.starts_with(b"GIF89a") {
        return Some((DetectedKind::Image, DetectedFormat::Gif, "image/gif"));
    }
    if prefix.len() >= 12 && &prefix[0..4] == b"RIFF" && &prefix[8..12] == b"WEBP" {
        return Some((DetectedKind::Image, DetectedFormat::Webp, "image/webp"));
    }
    if prefix.starts_with(b"BM") && prefix.len() >= 14 {
        return Some((DetectedKind::Image, DetectedFormat::Bmp, "image/bmp"));
    }
    if prefix.starts_with(&[0x00, 0x00, 0x01, 0x00]) && prefix.len() >= 6 {
        let count = u16::from_le_bytes([prefix[4], prefix[5]]);
        if count > 0 {
            return Some((DetectedKind::Image, DetectedFormat::Ico, "image/x-icon"));
        }
    }

    let kind = infer::get(prefix)?;
    let mime = kind.mime_type();
    match kind.matcher_type() {
        infer::MatcherType::Image => {
            let fmt = if is_raw_mime(mime) {
                DetectedFormat::Raw
            } else {
                match mime {
                    "image/jpeg" => DetectedFormat::Jpeg,
                    "image/png" => DetectedFormat::Png,
                    "image/gif" => DetectedFormat::Gif,
                    "image/webp" => DetectedFormat::Webp,
                    "image/bmp" => DetectedFormat::Bmp,
                    "image/vnd.microsoft.icon" | "image/x-icon" => DetectedFormat::Ico,
                    "image/tiff" => DetectedFormat::Tiff,
                    "image/avif" => DetectedFormat::Avif,
                    "image/heic" | "image/heif" => DetectedFormat::Heif,
                    _ => return None,
                }
            };
            Some((DetectedKind::Image, fmt, mime))
        }
        infer::MatcherType::Video => {
            let fmt = match mime {
                "video/mp4" | "video/x-m4v" | "video/3gpp" | "video/3gpp2" => DetectedFormat::Mp4,
                "video/quicktime" => DetectedFormat::Mov,
                _ => DetectedFormat::OtherVideo,
            };
            Some((DetectedKind::Video, fmt, mime))
        }
        _ => None,
    }
}

/// 读取文件前 4 KiB 按魔数判定媒体大类（无扩展名文件同样准确）。
pub fn detect_media_kind(path: &Path) -> Option<DetectedKind> {
    let mut f = File::open(path).ok()?;
    let mut buf = [0u8; MAGIC_PREFIX_CAP];
    let n = read_up_to(&mut f, &mut buf).ok()?;
    detect_bytes(&buf[..n]).map(|(k, _, _)| k)
}

/// 按内容魔数与容器头探测媒体宽高、旋转修正与视频时长（零像素解码）。
pub fn probe_media(path: &Path) -> ProbedMedia {
    let Ok(file) = File::open(path) else {
        return ProbedMedia::default();
    };
    let mut reader = BufReader::new(file);
    probe_media_reader(&mut reader)
}

/// 流式探测任意 `Read + Seek` 源。
pub fn probe_media_reader<R: Read + Seek>(reader: &mut R) -> ProbedMedia {
    if reader.seek(SeekFrom::Start(0)).is_err() {
        return ProbedMedia::default();
    }
    let mut prefix = [0u8; MAGIC_PREFIX_CAP];
    let Ok(n) = read_up_to(reader, &mut prefix) else {
        return ProbedMedia::default();
    };
    let Some((mut kind, mut format, mut mime)) = detect_bytes(&prefix[..n]) else {
        return ProbedMedia::default();
    };

    // TIFF 的 IFD0 可能位于 4 KiB 之后（例如紧跟大块图像数据后）：用完整 Seek 再判一次 RAW。
    let mut tiff_info = None;
    if matches!(format, DetectedFormat::Tiff | DetectedFormat::Raw)
        && (prefix[..n].starts_with(b"II*\x00") || prefix[..n].starts_with(b"MM\x00*"))
    {
        let info = parse_tiff_ifds(reader);
        if info.is_dng {
            kind = DetectedKind::Image;
            format = DetectedFormat::Raw;
            mime = "image/x-adobe-dng";
        } else if info.is_raw && format == DetectedFormat::Tiff {
            kind = DetectedKind::Image;
            format = DetectedFormat::Raw;
            mime = "image/x-dcraw";
        }
        tiff_info = Some(info);
    }

    let mut out = ProbedMedia {
        kind: Some(kind),
        format: Some(format),
        mime: Some(mime),
        ..ProbedMedia::default()
    };

    match format {
        DetectedFormat::Jpeg => {
            let dims = parse_jpeg_sof(reader);
            let (exif_dims, orient) = probe_nom_exif(reader);
            let orient = orient.or_else(|| probe_kamadak_orientation(reader));
            out.orientation = orient;
            if let Some((w, h)) = dims.or(exif_dims) {
                let (w, h) = apply_exif_orientation(w, h, orient);
                out.width = Some(w);
                out.height = Some(h);
            }
        }
        DetectedFormat::Png => {
            let dims = parse_png_dims(&prefix[..n]);
            let (exif_dims, orient) = probe_nom_exif(reader);
            out.orientation = orient;
            if let Some((w, h)) = dims.or(exif_dims) {
                let (w, h) = apply_exif_orientation(w, h, orient);
                out.width = Some(w);
                out.height = Some(h);
            }
        }
        DetectedFormat::Gif => {
            if let Some((w, h)) = parse_gif_dims(&prefix[..n]) {
                out.width = Some(w);
                out.height = Some(h);
            }
        }
        DetectedFormat::Bmp => {
            if let Some((w, h)) = parse_bmp_dims(&prefix[..n]) {
                out.width = Some(w);
                out.height = Some(h);
            }
        }
        DetectedFormat::Ico => {
            if let Some((w, h)) = parse_ico_dims(&prefix[..n]) {
                out.width = Some(w);
                out.height = Some(h);
            }
        }
        DetectedFormat::Webp => {
            let dims = parse_webp_dims(&prefix[..n]);
            let (exif_dims, orient) = probe_nom_exif(reader);
            let orient = orient.or_else(|| probe_kamadak_orientation(reader));
            out.orientation = orient;
            if let Some((w, h)) = dims.or(exif_dims) {
                let (w, h) = apply_exif_orientation(w, h, orient);
                out.width = Some(w);
                out.height = Some(h);
            }
        }
        DetectedFormat::Heif | DetectedFormat::Avif => {
            let heif = parse_heif_meta(reader);
            let (exif_dims, orient) = probe_heif_exif(reader);
            out.orientation = orient;
            if let Some((w, h)) = heif.dims.or(exif_dims) {
                let (w, h) = if heif.irot_angle.is_some_and(|angle| angle & 1 == 1) {
                    (h, w)
                } else {
                    apply_exif_orientation(w, h, heif.exif_fallback(orient))
                };
                out.width = Some(w);
                out.height = Some(h);
            }
        }
        DetectedFormat::Tiff | DetectedFormat::Raw => {
            probe_raw_or_tiff(reader, &prefix[..n], tiff_info, &mut out);
        }
        DetectedFormat::Mp4 | DetectedFormat::Mov => {
            let moov = parse_mp4_moov(reader);
            out.width = moov.width;
            out.height = moov.height;
            out.duration_ms = moov.duration_ms;
            if out.width.is_none() || out.height.is_none() || out.duration_ms.is_none() {
                if let Some((tw, th, tdur)) = probe_nom_track(reader) {
                    out.width = out.width.or(tw);
                    out.height = out.height.or(th);
                    out.duration_ms = out.duration_ms.or(tdur);
                }
            }
        }
        DetectedFormat::OtherVideo => {
            if let Some((tw, th, tdur)) = probe_nom_track(reader) {
                out.width = tw;
                out.height = th;
                out.duration_ms = tdur;
            }
        }
    }

    out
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

fn is_raw_mime(mime: &str) -> bool {
    matches!(
        mime,
        "image/x-canon-cr2"
            | "image/x-canon-cr3"
            | "image/x-nikon-nef"
            | "image/x-sony-arw"
            | "image/x-adobe-dng"
            | "image/x-panasonic-rw2"
            | "image/x-olympus-orf"
            | "image/x-fuji-raf"
            | "image/x-pentax-pef"
            | "image/x-samsung-srw"
            | "image/x-hasselblad-3fr"
            | "image/x-dcraw"
    )
}

fn classify_ftyp(prefix: &[u8]) -> Option<(DetectedKind, DetectedFormat, &'static str)> {
    let raw_size = u32::from_be_bytes([prefix[0], prefix[1], prefix[2], prefix[3]]) as usize;
    let end = if raw_size >= 16 {
        raw_size.min(prefix.len())
    } else {
        prefix.len().min(64)
    };
    let major = &prefix[8..12];
    let mut brands: Vec<&[u8]> = vec![major];
    if end >= 16 {
        let mut off = 16;
        while off + 4 <= end {
            brands.push(&prefix[off..off + 4]);
            off += 4;
        }
    }

    if brands.contains(&b"crx ".as_slice()) {
        return Some((
            DetectedKind::Image,
            DetectedFormat::Raw,
            "image/x-canon-cr3",
        ));
    }
    if matches!(major, b"avif" | b"avis") {
        return Some((DetectedKind::Image, DetectedFormat::Avif, "image/avif"));
    }
    if matches!(
        major,
        b"heic" | b"heix" | b"hevc" | b"hevx" | b"heim" | b"heis"
    ) {
        return Some((DetectedKind::Image, DetectedFormat::Heif, "image/heic"));
    }
    if matches!(major, b"mif1" | b"msf1") {
        if brands.contains(&b"avif".as_slice()) || brands.contains(&b"avis".as_slice()) {
            return Some((DetectedKind::Image, DetectedFormat::Avif, "image/avif"));
        }
        if brands.contains(&b"heic".as_slice())
            || brands.contains(&b"heix".as_slice())
            || brands.contains(&b"hevc".as_slice())
        {
            return Some((DetectedKind::Image, DetectedFormat::Heif, "image/heic"));
        }
        return Some((DetectedKind::Image, DetectedFormat::Heif, "image/heif"));
    }
    if major == b"qt  " {
        return Some((DetectedKind::Video, DetectedFormat::Mov, "video/quicktime"));
    }
    for b in &brands {
        if matches!(
            *b,
            b"isom"
                | b"iso2"
                | b"iso3"
                | b"iso4"
                | b"iso5"
                | b"iso6"
                | b"mp41"
                | b"mp42"
                | b"avc1"
                | b"hvc1"
                | b"M4V "
                | b"m4v "
                | b"3gp4"
                | b"3gp5"
                | b"3gp6"
                | b"3g2a"
                | b"f4v "
        ) {
            return Some((DetectedKind::Video, DetectedFormat::Mp4, "video/mp4"));
        }
    }
    if brands.contains(&b"qt  ".as_slice()) {
        return Some((DetectedKind::Video, DetectedFormat::Mov, "video/quicktime"));
    }
    None
}

fn apply_exif_orientation(w: u32, h: u32, orientation: Option<u16>) -> (u32, u32) {
    match orientation {
        Some(5..=8) => (h, w),
        _ => (w, h),
    }
}

fn probe_nom_exif<R: Read + Seek>(reader: &mut R) -> (Option<(u32, u32)>, Option<u16>) {
    if reader.seek(SeekFrom::Start(0)).is_err() {
        return (None, None);
    }
    let Ok(ms) = MediaSource::seekable(&mut *reader) else {
        return (None, None);
    };
    if ms.kind() != NomKind::Image {
        return (None, None);
    }
    let mut parser = MediaParser::new();
    let Ok(iter) = parser.parse_exif(ms) else {
        return (None, None);
    };
    let exif: Exif = iter.into();
    let orient = exif
        .get(ExifTag::Orientation)
        .and_then(entry_u32)
        .and_then(|v| u16::try_from(v).ok())
        .filter(|o| (1..=8).contains(o));
    let w = exif
        .get(ExifTag::ExifImageWidth)
        .and_then(entry_u32)
        .filter(|&v| v > 0)
        .or_else(|| {
            exif.get(ExifTag::ImageWidth)
                .and_then(entry_u32)
                .filter(|&v| v > 0)
        });
    let h = exif
        .get(ExifTag::ExifImageHeight)
        .and_then(entry_u32)
        .filter(|&v| v > 0)
        .or_else(|| {
            exif.get(ExifTag::ImageHeight)
                .and_then(entry_u32)
                .filter(|&v| v > 0)
        });
    let dims = w.zip(h);
    (dims, orient)
}

fn probe_nom_track<R: Read + Seek>(
    reader: &mut R,
) -> Option<(Option<u32>, Option<u32>, Option<u64>)> {
    reader.seek(SeekFrom::Start(0)).ok()?;
    let ms = MediaSource::seekable(&mut *reader).ok()?;
    let mut parser = MediaParser::new();
    let track = parser.parse_track(ms).ok()?;
    let w = track
        .get(TrackInfoTag::Width)
        .and_then(entry_u32)
        .filter(|&v| v > 0);
    let h = track
        .get(TrackInfoTag::Height)
        .and_then(entry_u32)
        .filter(|&v| v > 0);
    let dur = track.get(TrackInfoTag::DurationMs).and_then(entry_u64);
    Some((w, h, dur))
}

fn probe_kamadak_orientation<R: Read + Seek>(reader: &mut R) -> Option<u16> {
    reader.seek(SeekFrom::Start(0)).ok()?;
    let mut buf = BufReader::new(&mut *reader);
    let exif = exif::Reader::new().read_from_container(&mut buf).ok()?;
    let v = exif
        .get_field(exif::Tag::Orientation, exif::In::PRIMARY)?
        .value
        .get_uint(0)?;
    u16::try_from(v).ok().filter(|o| (1..=8).contains(o))
}

fn entry_u32(v: &EntryValue) -> Option<u32> {
    match v {
        EntryValue::U8(n) => Some(u32::from(*n)),
        EntryValue::U16(n) => Some(u32::from(*n)),
        EntryValue::U32(n) => Some(*n),
        EntryValue::U64(n) => u32::try_from(*n).ok(),
        EntryValue::I32(n) => u32::try_from(*n).ok(),
        EntryValue::U16Array(arr) => arr.first().copied().map(u32::from),
        EntryValue::U32Array(arr) => arr.first().copied(),
        _ => None,
    }
}

fn entry_u64(v: &EntryValue) -> Option<u64> {
    match v {
        EntryValue::U8(n) => Some(u64::from(*n)),
        EntryValue::U16(n) => Some(u64::from(*n)),
        EntryValue::U32(n) => Some(u64::from(*n)),
        EntryValue::U64(n) => Some(*n),
        EntryValue::I64(n) => u64::try_from(*n).ok(),
        _ => None,
    }
}

// ── 位图容器头尺寸解析 ──────────────────────────────────────────────

fn parse_png_dims(prefix: &[u8]) -> Option<(u32, u32)> {
    if prefix.len() < 24 || &prefix[12..16] != b"IHDR" {
        return None;
    }
    let w = u32::from_be_bytes([prefix[16], prefix[17], prefix[18], prefix[19]]);
    let h = u32::from_be_bytes([prefix[20], prefix[21], prefix[22], prefix[23]]);
    (w > 0 && h > 0).then_some((w, h))
}

fn parse_gif_dims(prefix: &[u8]) -> Option<(u32, u32)> {
    if prefix.len() < 10 {
        return None;
    }
    let w = u32::from(u16::from_le_bytes([prefix[6], prefix[7]]));
    let h = u32::from(u16::from_le_bytes([prefix[8], prefix[9]]));
    (w > 0 && h > 0).then_some((w, h))
}

fn parse_bmp_dims(prefix: &[u8]) -> Option<(u32, u32)> {
    if prefix.len() < 26 {
        return None;
    }
    let dib_size = u32::from_le_bytes([prefix[14], prefix[15], prefix[16], prefix[17]]);
    if dib_size == 12 {
        let w = u32::from(u16::from_le_bytes([prefix[18], prefix[19]]));
        let h = u32::from(u16::from_le_bytes([prefix[20], prefix[21]]));
        return (w > 0 && h > 0).then_some((w, h));
    }
    if dib_size >= 40 {
        let w = i32::from_le_bytes([prefix[18], prefix[19], prefix[20], prefix[21]]);
        let h = i32::from_le_bytes([prefix[22], prefix[23], prefix[24], prefix[25]]);
        let w = u32::try_from(w).ok()?;
        let h = h.unsigned_abs();
        return (w > 0 && h > 0).then_some((w, h));
    }
    None
}

fn parse_ico_dims(prefix: &[u8]) -> Option<(u32, u32)> {
    if prefix.len() < 22 {
        return None;
    }
    let count = usize::from(u16::from_le_bytes([prefix[4], prefix[5]]));
    let mut best: Option<(u32, u32)> = None;
    for i in 0..count.min(32) {
        let off = 6 + i * 16;
        if off + 2 > prefix.len() {
            break;
        }
        let w = if prefix[off] == 0 {
            256
        } else {
            u32::from(prefix[off])
        };
        let h = if prefix[off + 1] == 0 {
            256
        } else {
            u32::from(prefix[off + 1])
        };
        if best.is_none_or(|(bw, bh)| u64::from(w) * u64::from(h) > u64::from(bw) * u64::from(bh)) {
            best = Some((w, h));
        }
    }
    best
}

fn parse_webp_dims(prefix: &[u8]) -> Option<(u32, u32)> {
    if prefix.len() < 30 || &prefix[0..4] != b"RIFF" || &prefix[8..12] != b"WEBP" {
        return None;
    }
    let mut off = 12usize;
    while off + 8 <= prefix.len() {
        let fourcc = &prefix[off..off + 4];
        let size = u32::from_le_bytes([
            prefix[off + 4],
            prefix[off + 5],
            prefix[off + 6],
            prefix[off + 7],
        ]) as usize;
        let payload = off + 8;
        match fourcc {
            b"VP8X" if payload + 10 <= prefix.len() => {
                let w = 1 + u32::from_le_bytes([
                    prefix[payload + 4],
                    prefix[payload + 5],
                    prefix[payload + 6],
                    0,
                ]);
                let h = 1 + u32::from_le_bytes([
                    prefix[payload + 7],
                    prefix[payload + 8],
                    prefix[payload + 9],
                    0,
                ]);
                return (w > 0 && h > 0).then_some((w, h));
            }
            b"VP8 " if payload + 10 <= prefix.len() => {
                if prefix[payload + 3..payload + 6] == [0x9D, 0x01, 0x2A] {
                    let w = u32::from(
                        u16::from_le_bytes([prefix[payload + 6], prefix[payload + 7]]) & 0x3FFF,
                    );
                    let h = u32::from(
                        u16::from_le_bytes([prefix[payload + 8], prefix[payload + 9]]) & 0x3FFF,
                    );
                    return (w > 0 && h > 0).then_some((w, h));
                }
            }
            b"VP8L" if payload + 5 <= prefix.len() && prefix[payload] == 0x2F => {
                let b0 = u32::from(prefix[payload + 1]);
                let b1 = u32::from(prefix[payload + 2]);
                let b2 = u32::from(prefix[payload + 3]);
                let b3 = u32::from(prefix[payload + 4]);
                let w = 1 + (b0 | ((b1 & 0x3F) << 8));
                let h = 1 + ((b1 >> 6) | (b2 << 2) | ((b3 & 0x0F) << 10));
                return (w > 0 && h > 0).then_some((w, h));
            }
            _ => {}
        }
        let padded = size.saturating_add(size & 1);
        off = payload.checked_add(padded)?;
    }
    None
}

fn parse_jpeg_sof<R: Read + Seek>(reader: &mut R) -> Option<(u32, u32)> {
    reader.seek(SeekFrom::Start(0)).ok()?;
    parse_jpeg_sof_at(reader)
}

fn parse_jpeg_sof_at<R: Read + Seek>(reader: &mut R) -> Option<(u32, u32)> {
    let mut soi = [0u8; 2];
    reader.read_exact(&mut soi).ok()?;
    if soi != [0xFF, 0xD8] {
        return None;
    }
    for _ in 0..MAX_BOX_STEPS {
        let mut b = [0u8; 1];
        reader.read_exact(&mut b).ok()?;
        if b[0] != 0xFF {
            continue;
        }
        while b[0] == 0xFF {
            reader.read_exact(&mut b).ok()?;
        }
        let marker = b[0];
        if marker == 0x00 || (0xD0..=0xD7).contains(&marker) || marker == 0x01 {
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
        let is_sof = matches!(
            marker,
            0xC0..=0xC3 | 0xC5..=0xC7 | 0xC9..=0xCB | 0xCD..=0xCF
        );
        if is_sof {
            if seg_len < 7 {
                return None;
            }
            let mut sof = [0u8; 5];
            reader.read_exact(&mut sof).ok()?;
            let h = u32::from(u16::from_be_bytes([sof[1], sof[2]]));
            let w = u32::from(u16::from_be_bytes([sof[3], sof[4]]));
            return (w > 0 && h > 0).then_some((w, h));
        }
        reader
            .seek(SeekFrom::Current(i64::from(seg_len - 2)))
            .ok()?;
    }
    None
}

// ── TIFF / 相机 RAW 探测 ─────────────────────────────────────────────

#[derive(Default)]
struct TiffProbe {
    is_dng: bool,
    is_raw: bool,
    dims: Option<(u32, u32)>,
    orientation: Option<u16>,
}

fn sniff_tiff_raw_in_prefix(prefix: &[u8]) -> Option<&'static str> {
    let le = if prefix.starts_with(b"II*\x00") {
        true
    } else if prefix.starts_with(b"MM\x00*") {
        false
    } else {
        return None;
    };
    if prefix.len() < 8 {
        return None;
    }
    let u16e = |off: usize| -> Option<u16> {
        let s = prefix.get(off..off + 2)?;
        Some(if le {
            u16::from_le_bytes([s[0], s[1]])
        } else {
            u16::from_be_bytes([s[0], s[1]])
        })
    };
    let u32e = |off: usize| -> Option<u32> {
        let s = prefix.get(off..off + 4)?;
        Some(if le {
            u32::from_le_bytes([s[0], s[1], s[2], s[3]])
        } else {
            u32::from_be_bytes([s[0], s[1], s[2], s[3]])
        })
    };
    let ifd0 = u32e(4)? as usize;
    let count = usize::from(u16e(ifd0)?);
    let mut is_dng = false;
    let mut is_raw = false;
    for i in 0..count.min(256) {
        let entry = ifd0.checked_add(2)?.checked_add(i * 12)?;
        let Some(tag) = u16e(entry) else {
            break;
        };
        match tag {
            0xC612 | 0xC614 => is_dng = true, // DNGVersion / UniqueCameraModel
            0x828D | 0x828E | 0xC61A | 0xC620 | 0x7000 | 0x014A => {
                // CFARepeatPatternDim / CFAPattern / BlackLevel / DefaultCropSize / Sony / SubIFDs
                if tag != 0x014A {
                    is_raw = true;
                } else {
                    // 检查 prefix 内可达的 SubIFD 是否含 CFA / LinearRaw 标签
                    let fmt = u16e(entry + 2).unwrap_or(0);
                    let cnt = u32e(entry + 4).unwrap_or(0) as usize;
                    if fmt == 4 {
                        if cnt == 1 {
                            if let Some(sub) = u32e(entry + 8) {
                                if sub_ifd_looks_raw(sub as usize, &u16e) {
                                    is_raw = true;
                                }
                            }
                        } else if let Some(arr_off) = u32e(entry + 8) {
                            let arr_off = arr_off as usize;
                            for j in 0..cnt.min(8) {
                                if let Some(sub) = u32e(arr_off + j * 4) {
                                    if sub_ifd_looks_raw(sub as usize, &u16e) {
                                        is_raw = true;
                                    }
                                }
                            }
                        }
                    }
                }
            }
            0x0106 => {
                // PhotometricInterpretation: 32803 = CFA, 34892 = LinearRaw
                let val = u16e(entry + 8).unwrap_or(0);
                if val == 32803 || val == 34892 {
                    is_raw = true;
                }
            }
            _ => {}
        }
    }
    if is_dng {
        Some("image/x-adobe-dng")
    } else if is_raw {
        Some("image/x-dcraw")
    } else {
        None
    }
}

fn sub_ifd_looks_raw(off: usize, u16e: &impl Fn(usize) -> Option<u16>) -> bool {
    let Some(cnt) = u16e(off) else {
        return false;
    };
    for i in 0..usize::from(cnt).min(128) {
        let Some(entry) = off.checked_add(2).and_then(|v| v.checked_add(i * 12)) else {
            break;
        };
        let Some(tag) = u16e(entry) else {
            break;
        };
        if matches!(tag, 0x828D | 0x828E | 0xC61A | 0xC620) {
            return true;
        }
        if tag == 0x0106 {
            let val = u16e(entry + 8).unwrap_or(0);
            if val == 32803 || val == 34892 {
                return true;
            }
        }
    }
    false
}

fn probe_raw_or_tiff<R: Read + Seek>(
    reader: &mut R,
    prefix: &[u8],
    tiff_info: Option<TiffProbe>,
    out: &mut ProbedMedia,
) {
    // 1. Canon CR3（ISOBMFF `ftypcrx `）：优先读 EXIF（CMT1/CMT2），回退 ISOBMFF `tkhd` 轨道宽高。
    if prefix.len() >= 12 && &prefix[4..12] == b"ftypcrx " {
        let (exif_dims, orient) = probe_nom_exif(reader);
        let moov = parse_mp4_moov(reader);
        out.orientation = orient;
        if let Some((w, h)) = exif_dims.or_else(|| moov.width.zip(moov.height)) {
            let (w, h) = apply_exif_orientation(w, h, orient);
            out.width = Some(w);
            out.height = Some(h);
        }
        return;
    }

    // 2. Fujifilm RAF：偏移 0x54..0x5C 存内嵌预览 JPEG 的 BE (offset, length)。
    if prefix.starts_with(b"FUJIFILMCCD-RAW ") {
        let (exif_dims, orient) = probe_nom_exif(reader);
        let raf_jpeg = parse_raf_embedded_jpeg(reader, prefix);
        let orient = orient.or(raf_jpeg.and_then(|(_, o)| o));
        out.orientation = orient;
        if let Some((w, h)) = exif_dims.or(raf_jpeg.map(|(d, _)| d)) {
            let (w, h) = apply_exif_orientation(w, h, orient);
            out.width = Some(w);
            out.height = Some(h);
        }
        return;
    }

    // 3. Panasonic RW2（`IIU\x00`）与 Olympus ORF（`IIRO`/`IIRS`/`MMOR`）：IFD0 同为 12 字节目录项。
    if prefix.starts_with(b"IIU\x00")
        || prefix.starts_with(b"IIRO")
        || prefix.starts_with(b"IIRS")
        || prefix.starts_with(b"MMOR")
    {
        let info = parse_tiff_ifds(reader);
        let (exif_dims, nom_orient) = probe_nom_exif(reader);
        let orient = info.orientation.or(nom_orient);
        out.orientation = orient;
        if let Some((w, h)) = info.dims.or(exif_dims) {
            let (w, h) = apply_exif_orientation(w, h, orient);
            out.width = Some(w);
            out.height = Some(h);
        }
        return;
    }

    // 4. 标准 TIFF 头（TIFF / DNG / CR2 / NEF / ARW / PEF / SRW）。
    let info = tiff_info.unwrap_or_else(|| parse_tiff_ifds(reader));
    let (exif_dims, nom_orient) = probe_nom_exif(reader);
    let orient = info
        .orientation
        .or(nom_orient)
        .or_else(|| probe_kamadak_orientation(reader));
    out.orientation = orient;
    if let Some((w, h)) = info.dims.or(exif_dims) {
        let (w, h) = apply_exif_orientation(w, h, orient);
        out.width = Some(w);
        out.height = Some(h);
    }
}

fn parse_raf_embedded_jpeg<R: Read + Seek>(
    reader: &mut R,
    prefix: &[u8],
) -> Option<((u32, u32), Option<u16>)> {
    if prefix.len() < 0x5C {
        return None;
    }
    let jpeg_off = u64::from(u32::from_be_bytes([
        prefix[0x54],
        prefix[0x55],
        prefix[0x56],
        prefix[0x57],
    ]));
    let jpeg_len = u64::from(u32::from_be_bytes([
        prefix[0x58],
        prefix[0x59],
        prefix[0x5A],
        prefix[0x5B],
    ]));
    if jpeg_off == 0 || jpeg_len < 4 {
        return None;
    }
    reader.seek(SeekFrom::Start(jpeg_off)).ok()?;
    let dims = parse_jpeg_sof_at(reader)?;
    // 读取内嵌 JPEG 前 64 KiB 提取 EXIF Orientation（若外层 nom-exif 未读到）。
    let cap = usize::try_from(jpeg_len.min(64 * 1024)).ok()?;
    reader.seek(SeekFrom::Start(jpeg_off)).ok()?;
    let mut head = vec![0u8; cap];
    let n = read_up_to(reader, &mut head).ok()?;
    let mut cur = std::io::Cursor::new(&head[..n]);
    let orient = probe_kamadak_orientation(&mut cur);
    Some((dims, orient))
}

fn parse_tiff_ifds<R: Read + Seek>(reader: &mut R) -> TiffProbe {
    let mut out = TiffProbe::default();
    if reader.seek(SeekFrom::Start(0)).is_err() {
        return out;
    }
    let mut hdr = [0u8; 8];
    if reader.read_exact(&mut hdr).is_err() {
        return out;
    }
    let le = if &hdr[0..2] == b"II" {
        true
    } else if &hdr[0..2] == b"MM" {
        false
    } else {
        return out;
    };
    let is_rw2 = &hdr[0..4] == b"IIU\x00";
    let ifd0 = u64::from(read_u32(&hdr[4..8], le));
    let mut queue = vec![(ifd0, true)];
    let mut visited = HashSet::new();

    let mut crop_dims: Option<(u32, u32)> = None;
    let mut primary_dims: Option<(u32, u32)> = None;
    let mut exif_dims: Option<(u32, u32)> = None;
    let mut fallback_dims: Option<(u32, u32)> = None;

    while let Some((off, is_root)) = queue.pop() {
        if off == 0 || visited.len() >= MAX_IFD_VISITS || !visited.insert(off) {
            continue;
        }
        if reader.seek(SeekFrom::Start(off)).is_err() {
            continue;
        }
        let mut cnt_buf = [0u8; 2];
        if reader.read_exact(&mut cnt_buf).is_err() {
            continue;
        }
        let entry_count = usize::from(read_u16(&cnt_buf, le)).min(512);
        let mut entries = vec![0u8; entry_count * 12];
        if reader.read_exact(&mut entries).is_err() {
            continue;
        }
        // 读取 next_ifd 指针（紧随目录项之后）。
        let mut next_buf = [0u8; 4];
        if reader.read_exact(&mut next_buf).is_ok() {
            let next = u64::from(read_u32(&next_buf, le));
            if next != 0 {
                queue.push((next, false));
            }
        }

        let mut subfile_type: Option<u32> = None;
        let mut img_w: Option<u32> = None;
        let mut img_h: Option<u32> = None;
        let mut rw2_top: Option<u32> = None;
        let mut rw2_left: Option<u32> = None;
        let mut rw2_bottom: Option<u32> = None;
        let mut rw2_right: Option<u32> = None;
        let mut rw2_w: Option<u32> = None;
        let mut rw2_h: Option<u32> = None;
        let mut exif_w: Option<u32> = None;
        let mut exif_h: Option<u32> = None;

        for chunk in entries.as_chunks::<12>().0 {
            let tag = read_u16(&chunk[0..2], le);
            let fmt = read_u16(&chunk[2..4], le);
            let count = read_u32(&chunk[4..8], le);
            let val_bytes = &chunk[8..12];

            match tag {
                0xC612 | 0xC614 => out.is_dng = true,
                0x828D | 0x828E | 0xC61A | 0x7000 => out.is_raw = true,
                0x00FE => subfile_type = read_tiff_uint(reader, le, fmt, count, val_bytes),
                0x0100 => img_w = read_tiff_uint(reader, le, fmt, count, val_bytes),
                0x0101 => img_h = read_tiff_uint(reader, le, fmt, count, val_bytes),
                0x0106 => {
                    if let Some(p) = read_tiff_uint(reader, le, fmt, count, val_bytes) {
                        if p == 32803 || p == 34892 {
                            out.is_raw = true;
                        }
                    }
                }
                0x0112 if is_root || out.orientation.is_none() => {
                    if let Some(o) = read_tiff_uint(reader, le, fmt, count, val_bytes)
                        .and_then(|v| u16::try_from(v).ok())
                        .filter(|o| (1..=8).contains(o))
                    {
                        out.orientation = Some(o);
                    }
                }
                0x014A | 0x8769 => {
                    // SubIFDs / ExifIFD
                    for sub in read_tiff_uint_vec(reader, le, fmt, count.min(16), val_bytes) {
                        if sub > 0 {
                            queue.push((u64::from(sub), false));
                        }
                    }
                }
                0xA002 => exif_w = read_tiff_uint(reader, le, fmt, count, val_bytes),
                0xA003 => exif_h = read_tiff_uint(reader, le, fmt, count, val_bytes),
                0xC620 if count == 2 => {
                    out.is_raw = true;
                    let vals = read_tiff_uint_vec(reader, le, fmt, 2, val_bytes);
                    if vals.len() == 2 && vals[0] > 0 && vals[1] > 0 {
                        update_larger(&mut crop_dims, (vals[0], vals[1]));
                    }
                }
                // Panasonic RW2 IFD0 传感器有效区域标签
                0x0002 if is_rw2 => rw2_h = read_tiff_uint(reader, le, fmt, count, val_bytes),
                0x0003 if is_rw2 => rw2_w = read_tiff_uint(reader, le, fmt, count, val_bytes),
                0x0004 if is_rw2 => rw2_top = read_tiff_uint(reader, le, fmt, count, val_bytes),
                0x0005 if is_rw2 => rw2_left = read_tiff_uint(reader, le, fmt, count, val_bytes),
                0x0006 if is_rw2 => rw2_bottom = read_tiff_uint(reader, le, fmt, count, val_bytes),
                0x0007 if is_rw2 => rw2_right = read_tiff_uint(reader, le, fmt, count, val_bytes),
                _ => {}
            }
        }

        if let (Some(t), Some(l), Some(b), Some(r)) = (rw2_top, rw2_left, rw2_bottom, rw2_right) {
            if r > l && b > t {
                update_larger(&mut crop_dims, (r - l, b - t));
            }
        } else if let (Some(w), Some(h)) = (rw2_w, rw2_h) {
            if w > 0 && h > 0 {
                update_larger(&mut primary_dims, (w, h));
            }
        }

        if let (Some(w), Some(h)) = (exif_w, exif_h) {
            if w > 0 && h > 0 {
                update_larger(&mut exif_dims, (w, h));
            }
        }

        if let (Some(w), Some(h)) = (img_w, img_h) {
            if w > 0 && h > 0 {
                if subfile_type == Some(0) || (is_root && subfile_type.is_none()) {
                    update_larger(&mut primary_dims, (w, h));
                } else {
                    update_larger(&mut fallback_dims, (w, h));
                }
            }
        }
    }

    // 相机 RAW（如 CR2 IFD0 嵌预览而传感器在后续 IFD，或 NEF/ARW SubIFD 全尺寸）：
    // DefaultCropSize 最精确，其次 NewSubfileType==0 全尺寸，再次 ExifImageWidth/Height，最后最大 IFD。
    out.dims = crop_dims.or(primary_dims).or(exif_dims).or(fallback_dims);
    out
}

fn update_larger(slot: &mut Option<(u32, u32)>, cand: (u32, u32)) {
    let cand_area = u64::from(cand.0) * u64::from(cand.1);
    if slot.is_none_or(|(w, h)| cand_area > u64::from(w) * u64::from(h)) {
        *slot = Some(cand);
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

fn read_tiff_uint<R: Read + Seek>(
    reader: &mut R,
    le: bool,
    fmt: u16,
    count: u32,
    val_bytes: &[u8],
) -> Option<u32> {
    read_tiff_uint_vec(reader, le, fmt, count.min(1), val_bytes)
        .into_iter()
        .next()
}

fn read_tiff_uint_vec<R: Read + Seek>(
    reader: &mut R,
    le: bool,
    fmt: u16,
    count: u32,
    val_bytes: &[u8],
) -> Vec<u32> {
    if count == 0 {
        return Vec::new();
    }
    let elem_size: usize = match fmt {
        1 | 6 | 7 => 1,
        3 | 8 => 2,
        4 | 9 | 13 => 4, // LONG / SLONG / IFD offset
        5 => 8,          // RATIONAL (numerator / denominator)
        _ => return Vec::new(),
    };
    let Some(total_bytes) = (count as usize).checked_mul(elem_size) else {
        return Vec::new();
    };
    let mut raw = vec![0u8; total_bytes];
    if total_bytes <= 4 {
        raw.copy_from_slice(&val_bytes[..total_bytes]);
    } else {
        let off = u64::from(read_u32(val_bytes, le));
        let Ok(saved) = reader.stream_position() else {
            return Vec::new();
        };
        let ok = reader
            .seek(SeekFrom::Start(off))
            .and_then(|_| reader.read_exact(&mut raw))
            .is_ok();
        let _ = reader.seek(SeekFrom::Start(saved));
        if !ok {
            return Vec::new();
        }
    }
    let mut out = Vec::with_capacity(count as usize);
    for chunk in raw.chunks_exact(elem_size) {
        let val = match fmt {
            1 | 7 => u32::from(chunk[0]),
            3 => u32::from(read_u16(chunk, le)),
            4 | 13 => read_u32(chunk, le),
            5 => {
                let num = read_u32(&chunk[0..4], le);
                let den = read_u32(&chunk[4..8], le);
                if den == 0 {
                    continue;
                }
                num / den
            }
            _ => continue,
        };
        out.push(val);
    }
    out
}

// ── HEIF / AVIF `meta` 主项 `ispe` + `clap` + `irot` 解析 ────────────

#[derive(Default)]
struct HeifMeta {
    dims: Option<(u32, u32)>,
    irot_angle: Option<u8>,
    mirrored: bool,
}

impl HeifMeta {
    fn has_container_orientation(&self) -> bool {
        self.irot_angle.is_some() || self.mirrored
    }

    fn exif_fallback(&self, orientation: Option<u16>) -> Option<u16> {
        // libheif already applies the primary item's rotation and mirroring.
        if self.has_container_orientation() {
            None
        } else {
            orientation
        }
    }
}

/// EXIF orientation to apply after the decoder's HEIF container transforms.
pub fn heif_exif_orientation_fallback<R: Read + Seek>(reader: &mut R) -> Option<u16> {
    let heif = parse_heif_meta(reader);
    if heif.has_container_orientation() {
        return None;
    }
    probe_heif_exif(reader).1
}

fn probe_heif_exif<R: Read + Seek>(reader: &mut R) -> (Option<(u32, u32)>, Option<u16>) {
    let (dims, orientation) = probe_nom_exif(reader);
    let orientation = orientation.or_else(|| probe_kamadak_orientation(reader));
    (dims, orientation)
}

#[derive(Clone, Copy)]
enum HeifProp {
    Ispe(u32, u32),
    Clap(u32, u32),
    Irot(u8),
    Imir,
    Other,
}

fn parse_heif_meta<R: Read + Seek>(reader: &mut R) -> HeifMeta {
    let mut out = HeifMeta::default();
    let Ok(end) = reader.seek(SeekFrom::End(0)) else {
        return out;
    };
    if reader.seek(SeekFrom::Start(0)).is_err() {
        return out;
    }
    for _ in 0..MAX_BOX_STEPS {
        let Some((typ, payload_pos, box_end)) = next_box(reader, end) else {
            break;
        };
        if &typ == b"meta" {
            let payload_len = box_end.saturating_sub(payload_pos);
            if (4..=SMALL_BOX_CAP).contains(&payload_len) {
                let mut buf = vec![0u8; payload_len as usize];
                if reader.read_exact(&mut buf).is_ok() {
                    // ISO FullBox `meta` 前 4 字节为 version + flags。
                    parse_heif_meta_body(&buf[4..], &mut out);
                }
            }
            break;
        }
        if reader.seek(SeekFrom::Start(box_end)).is_err() {
            break;
        }
    }
    out
}

fn parse_heif_meta_body(body: &[u8], out: &mut HeifMeta) {
    let mut pitm: Option<u32> = None;
    let mut ipco_slice: Option<&[u8]> = None;
    let mut ipma_slice: Option<&[u8]> = None;

    let mut off = 0usize;
    while let Some((typ, payload, next)) = slice_box(body, off) {
        match &typ {
            b"pitm" if payload.len() >= 6 => {
                let ver = payload[0];
                if ver == 0 {
                    pitm = Some(u32::from(u16::from_be_bytes([payload[4], payload[5]])));
                } else if payload.len() >= 8 {
                    pitm = Some(u32::from_be_bytes([
                        payload[4], payload[5], payload[6], payload[7],
                    ]));
                }
            }
            b"iprp" => {
                let mut ioff = 0usize;
                while let Some((ityp, ipayload, inext)) = slice_box(payload, ioff) {
                    match &ityp {
                        b"ipco" => ipco_slice = Some(ipayload),
                        b"ipma" => ipma_slice = Some(ipayload),
                        _ => {}
                    }
                    ioff = inext;
                }
            }
            _ => {}
        }
        off = next;
    }

    let Some(ipco) = ipco_slice else {
        return;
    };
    let mut props = Vec::new();
    let mut poff = 0usize;
    while let Some((ptyp, ppayload, pnext)) = slice_box(ipco, poff) {
        let prop = match &ptyp {
            b"ispe" if ppayload.len() >= 12 => {
                let w = u32::from_be_bytes([ppayload[4], ppayload[5], ppayload[6], ppayload[7]]);
                let h = u32::from_be_bytes([ppayload[8], ppayload[9], ppayload[10], ppayload[11]]);
                if w > 0 && h > 0 {
                    HeifProp::Ispe(w, h)
                } else {
                    HeifProp::Other
                }
            }
            b"clap" if ppayload.len() >= 16 => {
                let wn = u32::from_be_bytes([ppayload[0], ppayload[1], ppayload[2], ppayload[3]]);
                let wd = u32::from_be_bytes([ppayload[4], ppayload[5], ppayload[6], ppayload[7]]);
                let hn = u32::from_be_bytes([ppayload[8], ppayload[9], ppayload[10], ppayload[11]]);
                let hd =
                    u32::from_be_bytes([ppayload[12], ppayload[13], ppayload[14], ppayload[15]]);
                if wd > 0 && hd > 0 && wn / wd > 0 && hn / hd > 0 {
                    HeifProp::Clap(wn / wd, hn / hd)
                } else {
                    HeifProp::Other
                }
            }
            b"irot" if !ppayload.is_empty() => HeifProp::Irot(ppayload[0] & 0x03),
            b"imir" if !ppayload.is_empty() => HeifProp::Imir,
            _ => HeifProp::Other,
        };
        props.push(prop);
        poff = pnext;
    }

    // 优先按主项 `pitm` 在 `ipma` 中的关联属性取值（避免误取缩略图或网格分片 `ispe`）。
    if let (Some(primary_id), Some(ipma)) = (pitm, ipma_slice) {
        if let Some(indices) = parse_ipma_for_item(ipma, primary_id) {
            let mut ispe = None;
            let mut clap = None;
            let mut irot = None;
            for idx in indices {
                if let Some(prop) = idx.checked_sub(1).and_then(|i| props.get(i)) {
                    match *prop {
                        HeifProp::Ispe(w, h) => ispe = Some((w, h)),
                        HeifProp::Clap(w, h) => clap = Some((w, h)),
                        HeifProp::Irot(a) => irot = Some(a),
                        HeifProp::Imir => out.mirrored = true,
                        HeifProp::Other => {}
                    }
                }
            }
            out.dims = clap.or(ispe);
            out.irot_angle = irot;
            if out.dims.is_some() {
                return;
            }
        }
    }

    // 无 `pitm` / `ipma` 关联时回退最大 `ispe`。
    let mut best_ispe = None;
    for prop in &props {
        if let HeifProp::Ispe(w, h) = *prop {
            update_larger(&mut best_ispe, (w, h));
        }
    }
    out.dims = best_ispe;
}

fn parse_ipma_for_item(ipma: &[u8], target_item: u32) -> Option<Vec<usize>> {
    if ipma.len() < 8 {
        return None;
    }
    let version = ipma[0];
    let flags = u32::from_be_bytes([0, ipma[1], ipma[2], ipma[3]]);
    let entry_count = u32::from_be_bytes([ipma[4], ipma[5], ipma[6], ipma[7]]) as usize;
    let mut off = 8usize;
    for _ in 0..entry_count.min(1024) {
        let item_id = if version < 1 {
            let s = ipma.get(off..off + 2)?;
            off += 2;
            u32::from(u16::from_be_bytes([s[0], s[1]]))
        } else {
            let s = ipma.get(off..off + 4)?;
            off += 4;
            u32::from_be_bytes([s[0], s[1], s[2], s[3]])
        };
        let assoc_count = usize::from(*ipma.get(off)?);
        off += 1;
        let mut indices = Vec::with_capacity(assoc_count);
        for _ in 0..assoc_count {
            let idx = if (flags & 1) != 0 {
                let s = ipma.get(off..off + 2)?;
                off += 2;
                usize::from(u16::from_be_bytes([s[0], s[1]]) & 0x7FFF)
            } else {
                let b = *ipma.get(off)?;
                off += 1;
                usize::from(b & 0x7F)
            };
            indices.push(idx);
        }
        if item_id == target_item {
            return Some(indices);
        }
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

// ── MP4 / MOV 流式 `moov`（`mvhd` 时长 + `tkhd` 宽高与旋转矩阵） ─────

#[derive(Default)]
struct Mp4Moov {
    width: Option<u32>,
    height: Option<u32>,
    duration_ms: Option<u64>,
}

#[derive(Default)]
struct TrackMeta {
    is_video: bool,
    width: Option<u32>,
    height: Option<u32>,
    duration_ms: Option<u64>,
}

fn parse_mp4_moov<R: Read + Seek>(reader: &mut R) -> Mp4Moov {
    let mut out = Mp4Moov::default();
    let Ok(end) = reader.seek(SeekFrom::End(0)) else {
        return out;
    };
    if reader.seek(SeekFrom::Start(0)).is_err() {
        return out;
    }
    for _ in 0..MAX_BOX_STEPS {
        let Some((typ, payload_pos, box_end)) = next_box(reader, end) else {
            break;
        };
        if &typ == b"moov" {
            parse_moov_children(reader, payload_pos, box_end, &mut out);
            break;
        }
        if reader.seek(SeekFrom::Start(box_end)).is_err() {
            break;
        }
    }
    out
}

fn parse_moov_children<R: Read + Seek>(reader: &mut R, start: u64, end: u64, out: &mut Mp4Moov) {
    if reader.seek(SeekFrom::Start(start)).is_err() {
        return;
    }
    let mut best_video_dims: Option<(u32, u32)> = None;
    let mut any_track_dims: Option<(u32, u32)> = None;
    let mut track_dur: Option<u64> = None;

    for _ in 0..MAX_BOX_STEPS {
        let Ok(pos) = reader.stream_position() else {
            break;
        };
        if pos >= end {
            break;
        }
        let Some((typ, payload_pos, box_end)) = next_box(reader, end) else {
            break;
        };
        match &typ {
            b"mvhd" => {
                out.duration_ms = parse_mvhd_or_mdhd_duration(reader, payload_pos, box_end);
            }
            b"trak" => {
                let tm = parse_trak(reader, payload_pos, box_end);
                if let (Some(w), Some(h)) = (tm.width, tm.height) {
                    if tm.is_video {
                        update_larger(&mut best_video_dims, (w, h));
                    } else {
                        update_larger(&mut any_track_dims, (w, h));
                    }
                }
                if tm.is_video && tm.duration_ms.is_some() {
                    track_dur = track_dur.max(tm.duration_ms);
                } else if track_dur.is_none() {
                    track_dur = tm.duration_ms;
                }
            }
            _ => {}
        }
        if reader.seek(SeekFrom::Start(box_end)).is_err() {
            break;
        }
    }

    if let Some((w, h)) = best_video_dims.or(any_track_dims) {
        out.width = Some(w);
        out.height = Some(h);
    }
    if out.duration_ms.is_none() {
        out.duration_ms = track_dur;
    }
}

fn parse_trak<R: Read + Seek>(reader: &mut R, start: u64, end: u64) -> TrackMeta {
    let mut tm = TrackMeta::default();
    if reader.seek(SeekFrom::Start(start)).is_err() {
        return tm;
    }
    for _ in 0..MAX_BOX_STEPS {
        let Ok(pos) = reader.stream_position() else {
            break;
        };
        if pos >= end {
            break;
        }
        let Some((typ, payload_pos, box_end)) = next_box(reader, end) else {
            break;
        };
        match &typ {
            b"tkhd" => {
                if let Some((w, h)) = parse_tkhd_dims(reader, payload_pos, box_end) {
                    tm.width = Some(w);
                    tm.height = Some(h);
                }
            }
            b"mdia" => {
                parse_mdia(reader, payload_pos, box_end, &mut tm);
            }
            _ => {}
        }
        if reader.seek(SeekFrom::Start(box_end)).is_err() {
            break;
        }
    }
    tm
}

fn parse_mdia<R: Read + Seek>(reader: &mut R, start: u64, end: u64, tm: &mut TrackMeta) {
    if reader.seek(SeekFrom::Start(start)).is_err() {
        return;
    }
    for _ in 0..MAX_BOX_STEPS {
        let Ok(pos) = reader.stream_position() else {
            break;
        };
        if pos >= end {
            break;
        }
        let Some((typ, payload_pos, box_end)) = next_box(reader, end) else {
            break;
        };
        match &typ {
            b"mdhd" => {
                tm.duration_ms = parse_mvhd_or_mdhd_duration(reader, payload_pos, box_end);
            }
            b"hdlr" => {
                let len = box_end.saturating_sub(payload_pos);
                if len >= 12 {
                    let mut buf = [0u8; 12];
                    if reader.read_exact(&mut buf).is_ok() && &buf[8..12] == b"vide" {
                        tm.is_video = true;
                    }
                }
            }
            _ => {}
        }
        if reader.seek(SeekFrom::Start(box_end)).is_err() {
            break;
        }
    }
}

fn parse_mvhd_or_mdhd_duration<R: Read + Seek>(
    reader: &mut R,
    start: u64,
    end: u64,
) -> Option<u64> {
    let len = end.checked_sub(start)?;
    if len < 20 {
        return None;
    }
    reader.seek(SeekFrom::Start(start)).ok()?;
    let mut vf = [0u8; 4];
    reader.read_exact(&mut vf).ok()?;
    let version = vf[0];
    let (timescale, duration) = match version {
        0 => {
            let mut b = [0u8; 16];
            reader.read_exact(&mut b).ok()?;
            let ts = u64::from(u32::from_be_bytes([b[8], b[9], b[10], b[11]]));
            let dur = u64::from(u32::from_be_bytes([b[12], b[13], b[14], b[15]]));
            if dur == u64::from(u32::MAX) {
                return None;
            }
            (ts, dur)
        }
        1 if len >= 32 => {
            let mut b = [0u8; 28];
            reader.read_exact(&mut b).ok()?;
            let ts = u64::from(u32::from_be_bytes([b[16], b[17], b[18], b[19]]));
            let dur = u64::from_be_bytes([b[20], b[21], b[22], b[23], b[24], b[25], b[26], b[27]]);
            if dur == u64::MAX {
                return None;
            }
            (ts, dur)
        }
        _ => return None,
    };
    if timescale == 0 {
        return None;
    }
    u64::try_from((u128::from(duration) * 1000) / u128::from(timescale)).ok()
}

/// 解析 ISO/IEC 14496-12 §8.3.2 `tkhd`（v0 = 84 字节载荷，v1 = 96 字节载荷）：
/// 3×3 定点矩阵 `[a, b, u, c, d, v, x, y, w]` 中，90° / 270°（含镜像转置）满足
/// `a == 0 && d == 0 && (b != 0 || c != 0)`，此时显示宽高需要对调。
fn parse_tkhd_dims<R: Read + Seek>(reader: &mut R, start: u64, end: u64) -> Option<(u32, u32)> {
    let len = end.checked_sub(start)?;
    if len < 84 {
        return None;
    }
    reader.seek(SeekFrom::Start(start)).ok()?;
    let mut vf = [0u8; 4];
    reader.read_exact(&mut vf).ok()?;
    let version = vf[0];
    let skip_before_matrix: i64 = match version {
        0 => 36, // creation(4)+mod(4)+track_id(4)+reserved(4)+duration(4)+reserved(8)+layer(2)+alt(2)+vol(2)+reserved(2)
        1 if len >= 96 => 48, // creation(8)+mod(8)+track_id(4)+reserved(4)+duration(8)+reserved(8)+layer(2)+alt(2)+vol(2)+reserved(2)
        _ => return None,
    };
    reader.seek(SeekFrom::Current(skip_before_matrix)).ok()?;
    let mut tail = [0u8; 44]; // 36B matrix + 4B width(16.16) + 4B height(16.16)
    reader.read_exact(&mut tail).ok()?;

    let a = i32::from_be_bytes([tail[0], tail[1], tail[2], tail[3]]);
    let b = i32::from_be_bytes([tail[4], tail[5], tail[6], tail[7]]);
    let c = i32::from_be_bytes([tail[12], tail[13], tail[14], tail[15]]);
    let d = i32::from_be_bytes([tail[16], tail[17], tail[18], tail[19]]);

    let w_fixed = u32::from_be_bytes([tail[36], tail[37], tail[38], tail[39]]);
    let h_fixed = u32::from_be_bytes([tail[40], tail[41], tail[42], tail[43]]);
    let w = w_fixed >> 16;
    let h = h_fixed >> 16;
    if w == 0 || h == 0 {
        return None;
    }
    let transposed = a == 0 && d == 0 && (b != 0 || c != 0);
    Some(if transposed { (h, w) } else { (w, h) })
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
