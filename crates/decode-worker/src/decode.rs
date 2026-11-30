//! 静态图解码：按字节魔数优先分流常见位图（`image-rs`）、HEIC/HEIF/AVIF
//! （`libheif`）与相机 RAW（`rawler`：优先抽内嵌足够大的预览 JPEG，无内嵌或过小
//! 时回退解 Bayer 传感器数据）。输入是内存字节（子进程里没有文件系统可读），
//! 输出是已摆正方向的像素。

use std::io::Cursor;
use std::panic::{catch_unwind, AssertUnwindSafe};

use image::{DynamicImage, ImageDecoder, ImageFormat, ImageReader, Limits};
use libheif_rs::{ColorSpace, HeifContext, LibHeif, RgbChroma};
use rawler::decoders::{RawDecodeParams, WellKnownIFD};
use rawler::formats::tiff::IFD;
use rawler::imgop::develop::RawDevelop;
use rawler::rawsource::RawSource;
use rawler::tags::{ExifTag, TiffCommonTag};

/// 单张静态图的像素上限（宽 × 高）。覆盖 1 亿像素级传感器与拼接全景；
/// 再大的给占位图（原图照常存储）。按头部声明的尺寸在分配像素缓冲前检查。
pub const MAX_IMAGE_PIXELS: u64 = 120_000_000;

/// image-rs 的分配上限：`MAX_IMAGE_PIXELS` 的 RGBA8（480 MB）放得下。
pub const MAX_DECODE_ALLOC: u64 = 512 * 1024 * 1024;

/// 默认大档预览目标长边：RAW 内嵌预览达到该边长即可免解 Bayer。
pub const DEFAULT_TARGET_MAX_EDGE: u32 = 1440;

/// image-rs 单边上限；JPEG 自身的格式上限。
const MAX_IMAGE_EDGE: u32 = 65_535;

/// 解码失败的两类：内容解不开 / 超限被拒。
#[derive(Debug)]
pub enum DecodeError {
    Failed(String),
    Rejected(String),
}

fn failed(e: impl ToString) -> DecodeError {
    DecodeError::Failed(e.to_string())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum StillRoute {
    Bitmap,
    Heif,
    Raw,
}

/// 解码为方向已摆正的像素（默认目标长边 `DEFAULT_TARGET_MAX_EDGE`）。
pub fn decode_bytes(bytes: &[u8], ext: &str) -> Result<DynamicImage, DecodeError> {
    decode_bytes_with_target(bytes, ext, DEFAULT_TARGET_MAX_EDGE)
}

/// 按调用方所需的目标长边解码为方向已摆正的像素。
pub fn decode_bytes_with_target(
    bytes: &[u8],
    ext: &str,
    target_max_edge: u32,
) -> Result<DynamicImage, DecodeError> {
    let ext_lower = ext.trim_start_matches('.').to_ascii_lowercase();
    match sniff_still_route(bytes, &ext_lower) {
        StillRoute::Heif => decode_heic(bytes),
        StillRoute::Raw => decode_raw(bytes, target_max_edge),
        StillRoute::Bitmap => decode_with_limits(bytes, &ext_lower),
    }
}

fn sniff_still_route(bytes: &[u8], ext: &str) -> StillRoute {
    // 1. 先按容器魔数识别（无扩展名或错误扩展名文件同样命中正确解码器）。
    if bytes.len() >= 12 && &bytes[4..8] == b"ftyp" {
        if is_cr3_ftyp(bytes) {
            return StillRoute::Raw;
        }
        if is_heif_ftyp(bytes) {
            return StillRoute::Heif;
        }
    }
    if bytes.starts_with(b"FUJIFILMCCD-RAW ")
        || bytes.starts_with(b"IIRO")
        || bytes.starts_with(b"IIRS")
        || bytes.starts_with(b"MMOR")
        || bytes.starts_with(b"IIU\x00")
        || bytes.starts_with(b"\x00MRM")
        || bytes.starts_with(b"FOVb")
    {
        return StillRoute::Raw;
    }
    if bytes.starts_with(b"II*\x00") || bytes.starts_with(b"MM\x00*") {
        // TIFF 家族（DNG / CR2 / NEF / ARW / PEF / SRW / 3FR / IIQ 等）统一交 rawler。
        return StillRoute::Raw;
    }
    if let Some(kind) = infer::get(bytes) {
        match kind.mime_type() {
            "image/heif" | "image/heic" | "image/avif" => return StillRoute::Heif,
            "image/x-canon-cr2"
            | "image/x-canon-cr3"
            | "image/x-canon-crw"
            | "image/x-nikon-nef"
            | "image/x-sony-arw"
            | "image/x-adobe-dng"
            | "image/x-panasonic-rw2"
            | "image/x-olympus-orf"
            | "image/x-fuji-raf"
            | "image/x-pentax-pef"
            | "image/x-samsung-srw"
            | "image/x-hasselblad-3fr"
            | "image/x-dcraw" => return StillRoute::Raw,
            m if m.starts_with("image/") => return StillRoute::Bitmap,
            _ => {}
        }
    }
    if bytes.starts_with(b"BM") {
        return StillRoute::Bitmap;
    }

    // 2. 魔数不足或未命中时回退扩展名提示。
    match ext {
        "heic" | "heif" | "avif" => StillRoute::Heif,
        "dng" | "cr2" | "cr3" | "crw" | "nef" | "nrw" | "arw" | "srf" | "sr2" | "raf" | "rw2"
        | "orf" | "pef" | "srw" | "3fr" | "fff" | "iiq" | "mef" | "mos" | "mrw" | "erf" | "kdc"
        | "dcr" | "rwl" | "tiff" | "tif" => StillRoute::Raw,
        _ => StillRoute::Bitmap,
    }
}

fn is_cr3_ftyp(bytes: &[u8]) -> bool {
    let ftyp_end = (u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as usize)
        .min(bytes.len())
        .min(128);
    if ftyp_end < 12 {
        return false;
    }
    if &bytes[8..12] == b"crx " {
        return true;
    }
    let mut off = 16usize;
    while off + 4 <= ftyp_end {
        if &bytes[off..off + 4] == b"crx " {
            return true;
        }
        off += 4;
    }
    false
}

fn is_heif_ftyp(bytes: &[u8]) -> bool {
    let ftyp_end = (u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as usize)
        .min(bytes.len())
        .min(128);
    if ftyp_end < 12 {
        return false;
    }
    let is_heif_brand = |b: &[u8]| {
        matches!(
            b,
            b"heic"
                | b"heix"
                | b"hevc"
                | b"hevx"
                | b"heim"
                | b"heis"
                | b"avif"
                | b"avis"
                | b"mif1"
                | b"msf1"
        )
    };
    if is_heif_brand(&bytes[8..12]) {
        return true;
    }
    let mut off = 16usize;
    while off + 4 <= ftyp_end {
        if is_heif_brand(&bytes[off..off + 4]) {
            return true;
        }
        off += 4;
    }
    false
}

fn check_pixels(w: u32, h: u32) -> Result<(), DecodeError> {
    let pixels = u64::from(w) * u64::from(h);
    if pixels > MAX_IMAGE_PIXELS {
        return Err(DecodeError::Rejected(format!(
            "{w}x{h} = {pixels} pixels exceeds the {MAX_IMAGE_PIXELS}-pixel limit"
        )));
    }
    Ok(())
}

fn image_limits() -> Limits {
    let mut limits = Limits::default();
    limits.max_image_width = Some(MAX_IMAGE_EDGE);
    limits.max_image_height = Some(MAX_IMAGE_EDGE);
    limits.max_alloc = Some(MAX_DECODE_ALLOC);
    limits
}

/// 带显式上限的 image-rs 解码：先解析头部，声明的尺寸通过检查才分配像素缓冲。
fn decode_with_limits(bytes: &[u8], ext: &str) -> Result<DynamicImage, DecodeError> {
    let mut reader = ImageReader::new(Cursor::new(bytes))
        .with_guessed_format()
        .map_err(failed)?;
    if reader.format().is_none() {
        if let Some(f) = ImageFormat::from_extension(ext) {
            reader.set_format(f);
        }
    }
    reader.limits(image_limits());
    let mut decoder = reader.into_decoder().map_err(failed)?;
    let (w, h) = decoder.dimensions();
    check_pixels(w, h)?;
    if decoder.total_bytes() > MAX_DECODE_ALLOC {
        return Err(DecodeError::Rejected(format!(
            "{w}x{h} needs {} bytes, over the {MAX_DECODE_ALLOC}-byte limit",
            decoder.total_bytes()
        )));
    }
    let orientation = decoder
        .orientation()
        .unwrap_or(image::metadata::Orientation::NoTransforms);
    let mut img = DynamicImage::from_decoder(decoder).map_err(failed)?;
    img.apply_orientation(orientation);
    Ok(img)
}

fn decode_heic(bytes: &[u8]) -> Result<DynamicImage, DecodeError> {
    let lib = LibHeif::new();
    let ctx = HeifContext::read_from_bytes(bytes).map_err(failed)?;
    let handle = ctx.primary_image_handle().map_err(failed)?;
    // 尺寸来自容器头部；libheif 分配解码平面之前先拒。
    check_pixels(handle.width(), handle.height())?;
    let img = lib
        .decode(&handle, ColorSpace::Rgb(RgbChroma::Rgb), None)
        .map_err(failed)?;

    let planes = img.planes();
    let plane = planes
        .interleaved
        .ok_or_else(|| failed("no interleaved RGB plane"))?;
    let (w, h, stride) = (plane.width, plane.height, plane.stride);

    // stride 可能大于 width*3：逐行拷进紧凑缓冲。
    let mut rgb = Vec::with_capacity((w * h * 3) as usize);
    for y in 0..h as usize {
        let row = plane
            .data
            .get(y * stride..y * stride + (w as usize) * 3)
            .ok_or_else(|| failed("plane shorter than its declared size"))?;
        rgb.extend_from_slice(row);
    }
    let buf = image::RgbImage::from_raw(w, h, rgb).ok_or_else(|| failed("plane size mismatch"))?;
    let orientation = core_media::heif_exif_orientation_fallback(&mut Cursor::new(bytes))
        .and_then(|value| u8::try_from(value).ok())
        .and_then(image::metadata::Orientation::from_exif);
    Ok(apply_exif_orient(DynamicImage::ImageRgb8(buf), orientation))
}

fn decode_raw(bytes: &[u8], target_max_edge: u32) -> Result<DynamicImage, DecodeError> {
    catch_unwind(AssertUnwindSafe(|| {
        decode_raw_inner(bytes, target_max_edge)
    }))
    .map_err(|_| DecodeError::Failed("raw decoder panicked".into()))?
}

fn decode_raw_inner(bytes: &[u8], target_max_edge: u32) -> Result<DynamicImage, DecodeError> {
    let rawsrc = RawSource::new_from_slice(bytes);
    let decoder = rawler::get_decoder(&rawsrc).map_err(failed)?;
    let params = RawDecodeParams::default();

    // 在分配传感器或预览像素前先扫头部 IFD / 容器尺寸上限。
    check_raw_header_limits(bytes, decoder.as_ref())?;

    let meta_exif_orient = decoder
        .raw_metadata(&rawsrc, &params)
        .ok()
        .and_then(|m| m.exif.orientation)
        .and_then(|o| u8::try_from(o).ok())
        .and_then(image::metadata::Orientation::from_exif);
    let root_ifd_orient = decoder
        .ifd(WellKnownIFD::Root)
        .ok()
        .flatten()
        .and_then(|ifd| {
            ifd.get_entry(TiffCommonTag::Orientation)
                .and_then(|e| u8::try_from(e.force_u16(0)).ok())
                .and_then(image::metadata::Orientation::from_exif)
        });
    let exif_orient = meta_exif_orient.or(root_ifd_orient);

    let min_preview_edge = target_max_edge.max(1);
    let mut fallback_preview: Option<DynamicImage> = None;

    // 1. 优先提取内嵌全尺寸或边长 >= target_max_edge 的预览 JPEG，避免 50MP Bayer 解码开销。
    for candidate in [
        decoder.full_image(&rawsrc, &params),
        decoder.preview_image(&rawsrc, &params),
    ] {
        if let Ok(Some(img)) = candidate {
            check_pixels(img.width(), img.height())?;
            let edge = img.width().max(img.height());
            if edge >= min_preview_edge {
                return Ok(apply_exif_orient(img, exif_orient));
            }
            let replace = fallback_preview
                .as_ref()
                .is_none_or(|prev| edge > prev.width().max(prev.height()));
            if replace {
                fallback_preview = Some(img);
            }
        }
    }

    // 2. 无内嵌预览或内嵌预览边长小于目标档位时，回退 rawler 解 Bayer 传感器数据。
    match decoder.raw_image(&rawsrc, &params, false) {
        Ok(rawimage) => {
            let rw = u32::try_from(rawimage.width).unwrap_or(u32::MAX);
            let rh = u32::try_from(rawimage.height).unwrap_or(u32::MAX);
            check_pixels(rw, rh)?;
            let orient = exif_orient.or_else(|| rawler_orient_to_image(rawimage.orientation));
            match RawDevelop::default()
                .develop_intermediate(&rawimage)
                .map(|im| im.to_dynamic_image())
            {
                Ok(Some(developed)) => {
                    check_pixels(developed.width(), developed.height())?;
                    Ok(apply_exif_orient(developed, orient))
                }
                Ok(None) => {
                    if let Some(prev) = fallback_preview
                        .or_else(|| decoder.thumbnail_image(&rawsrc, &params).ok().flatten())
                    {
                        check_pixels(prev.width(), prev.height())?;
                        return Ok(apply_exif_orient(prev, orient));
                    }
                    Err(DecodeError::Failed(
                        "raw develop produced empty image".into(),
                    ))
                }
                Err(dev_err) => {
                    if let Some(prev) = fallback_preview
                        .or_else(|| decoder.thumbnail_image(&rawsrc, &params).ok().flatten())
                    {
                        check_pixels(prev.width(), prev.height())?;
                        return Ok(apply_exif_orient(prev, orient));
                    }
                    Err(failed(dev_err))
                }
            }
        }
        Err(raw_err) => {
            if let Some(prev) = fallback_preview
                .or_else(|| decoder.thumbnail_image(&rawsrc, &params).ok().flatten())
            {
                check_pixels(prev.width(), prev.height())?;
                return Ok(apply_exif_orient(prev, exif_orient));
            }
            Err(failed(raw_err))
        }
    }
}

fn check_raw_header_limits(
    bytes: &[u8],
    decoder: &dyn rawler::decoders::Decoder,
) -> Result<(), DecodeError> {
    for wk in [WellKnownIFD::Root, WellKnownIFD::Raw, WellKnownIFD::Exif] {
        if let Ok(Some(ifd)) = decoder.ifd(wk) {
            check_ifd_tree_limits(&ifd, 0)?;
        }
    }
    if bytes.len() >= 12 && &bytes[4..8] == b"ftyp" {
        check_cr3_ispe_limits(bytes)?;
    }
    Ok(())
}

fn check_ifd_tree_limits(ifd: &IFD, depth: usize) -> Result<(), DecodeError> {
    if depth > 8 {
        return Ok(());
    }
    if let (Some(w), Some(h)) = (
        ifd.get_entry(TiffCommonTag::ImageWidth)
            .map(|e| e.force_u32(0)),
        ifd.get_entry(TiffCommonTag::ImageLength)
            .map(|e| e.force_u32(0)),
    ) {
        check_pixels(w, h)?;
    }
    if let (Some(w), Some(h)) = (
        ifd.get_entry(ExifTag::ExifImageWidth)
            .map(|e| e.force_u32(0)),
        ifd.get_entry(ExifTag::ExifImageHeight)
            .map(|e| e.force_u32(0)),
    ) {
        check_pixels(w, h)?;
    }
    for sub_list in ifd.sub_ifds().values() {
        for sub in sub_list {
            check_ifd_tree_limits(sub, depth + 1)?;
        }
    }
    Ok(())
}

fn check_cr3_ispe_limits(bytes: &[u8]) -> Result<(), DecodeError> {
    // 扫描头部前 256 KiB 内的 `ispe` 全盒（version/flags 4B + width 4B + height 4B）。
    let scan = &bytes[..bytes.len().min(256 * 1024)];
    let mut i = 4usize;
    while i + 16 <= scan.len() {
        if &scan[i..i + 4] == b"ispe" {
            let box_len = u32::from_be_bytes([scan[i - 4], scan[i - 3], scan[i - 2], scan[i - 1]]);
            if box_len == 20 && scan[i + 4] == 0 {
                let w = u32::from_be_bytes([scan[i + 8], scan[i + 9], scan[i + 10], scan[i + 11]]);
                let h =
                    u32::from_be_bytes([scan[i + 12], scan[i + 13], scan[i + 14], scan[i + 15]]);
                check_pixels(w, h)?;
            }
        }
        i += 1;
    }
    Ok(())
}

fn rawler_orient_to_image(o: rawler::Orientation) -> Option<image::metadata::Orientation> {
    let exif = match o {
        rawler::Orientation::Normal => 1,
        rawler::Orientation::HorizontalFlip => 2,
        rawler::Orientation::Rotate180 => 3,
        rawler::Orientation::VerticalFlip => 4,
        rawler::Orientation::Transpose => 5,
        rawler::Orientation::Rotate90 => 6,
        rawler::Orientation::Transverse => 7,
        rawler::Orientation::Rotate270 => 8,
        rawler::Orientation::Unknown => return None,
    };
    image::metadata::Orientation::from_exif(exif)
}

fn apply_exif_orient(
    mut img: DynamicImage,
    orient: Option<image::metadata::Orientation>,
) -> DynamicImage {
    if let Some(o) = orient {
        img.apply_orientation(o);
    }
    img
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bmp_header(w: u32, h: u32) -> Vec<u8> {
        let mut b = Vec::new();
        b.extend_from_slice(b"BM");
        b.extend_from_slice(&0u32.to_le_bytes());
        b.extend_from_slice(&0u32.to_le_bytes());
        b.extend_from_slice(&54u32.to_le_bytes());
        b.extend_from_slice(&40u32.to_le_bytes());
        b.extend_from_slice(&(w as i32).to_le_bytes());
        b.extend_from_slice(&(h as i32).to_le_bytes());
        b.extend_from_slice(&1u16.to_le_bytes());
        b.extend_from_slice(&24u16.to_le_bytes());
        b.extend_from_slice(&[0u8; 24]);
        b
    }

    fn msg(e: DecodeError) -> String {
        match e {
            DecodeError::Failed(m) | DecodeError::Rejected(m) => m,
        }
    }

    fn tiny_heic() -> Vec<u8> {
        std::fs::read(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/tiny.heic")).unwrap()
    }

    #[test]
    fn pixel_limit_boundary() {
        assert!(check_pixels(10_000, 12_000).is_ok());
        assert!(check_pixels(10_000, 12_001).is_err());
        assert!(check_pixels(u32::MAX, u32::MAX).is_err());
    }

    #[test]
    fn oversized_image_is_rejected_from_its_header() {
        let err = decode_bytes(&bmp_header(12_000, 11_000), "bmp").unwrap_err();
        assert!(matches!(&err, DecodeError::Rejected(m) if m.contains("pixel limit")));
        // 对照：同样的头在上限内，只会因缺像素数据失败。
        let err = decode_bytes(&bmp_header(64, 48), "bmp").unwrap_err();
        assert!(matches!(err, DecodeError::Failed(_)));
    }

    #[test]
    fn edge_past_limit_is_refused_by_image_rs() {
        let err = decode_bytes(&bmp_header(MAX_IMAGE_EDGE + 1, 1), "bmp").unwrap_err();
        assert!(!msg(err).contains("pixel limit"));
    }

    #[test]
    fn oversized_heic_is_rejected_before_decode() {
        let mut bytes = tiny_heic();
        let at = bytes.windows(4).position(|w| w == b"ispe").unwrap();
        bytes[at + 8..at + 12].copy_from_slice(&12_000u32.to_be_bytes());
        bytes[at + 12..at + 16].copy_from_slice(&11_000u32.to_be_bytes());
        let err = decode_bytes(&bytes, "heic").unwrap_err();
        assert!(msg(err).contains("pixel limit"));
        // 对照：原夹具能解。
        assert_eq!(decode_bytes(&tiny_heic(), "heic").unwrap().width(), 64);
    }

    /// 2×1 的 JPEG（左红右蓝），在 SOI 后插一段 EXIF 方向 = `orientation`。
    fn jpeg_with_orientation(orientation: u16) -> Vec<u8> {
        let mut buf = image::RgbImage::new(2, 1);
        buf.put_pixel(0, 0, image::Rgb([255, 0, 0]));
        buf.put_pixel(1, 0, image::Rgb([0, 0, 255]));
        let mut jpg = Vec::new();
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpg, 100)
            .encode_image(&buf)
            .unwrap();
        let mut exif = b"Exif\0\0MM\0\x2a\0\0\0\x08".to_vec();
        exif.extend_from_slice(&1u16.to_be_bytes()); // 1 个 IFD 条目
        exif.extend_from_slice(&0x0112u16.to_be_bytes()); // Orientation
        exif.extend_from_slice(&3u16.to_be_bytes()); // SHORT
        exif.extend_from_slice(&1u32.to_be_bytes());
        exif.extend_from_slice(&orientation.to_be_bytes());
        exif.extend_from_slice(&[0, 0]);
        exif.extend_from_slice(&0u32.to_be_bytes()); // 无下一个 IFD
        let mut out = jpg[..2].to_vec();
        out.extend_from_slice(&[0xFF, 0xE1]);
        out.extend_from_slice(&((exif.len() + 2) as u16).to_be_bytes());
        out.extend_from_slice(&exif);
        out.extend_from_slice(&jpg[2..]);
        out
    }

    #[test]
    fn exif_orientation_is_applied() {
        let img = decode_bytes(&jpeg_with_orientation(6), "jpg").unwrap();
        // 方向 6：顺时针转 90°，2×1 → 1×2，红在上。
        assert_eq!((img.width(), img.height()), (1, 2));
        let p = img.to_rgb8().get_pixel(0, 0).0;
        assert!(p[0] > 200 && p[2] < 60, "{p:?}");
        let img = decode_bytes(&jpeg_with_orientation(1), "jpg").unwrap();
        assert_eq!((img.width(), img.height()), (2, 1));
    }

    #[test]
    fn heic_applies_exif_orientation_unless_container_already_rotates() {
        // Synthetic 64x48 image: red left, blue right, EXIF Orientation=6.
        for bytes in [
            &include_bytes!("../tests/exif-only.heic")[..],
            &include_bytes!("../tests/exif-and-irot.heic")[..],
        ] {
            let img = decode_bytes(bytes, "").unwrap().to_rgb8();
            assert_eq!(img.dimensions(), (48, 64));
            let top = img.get_pixel(24, 16).0;
            let bottom = img.get_pixel(24, 48).0;
            assert!(top[0] > 200 && top[2] < 60, "{top:?}");
            assert!(bottom[2] > 200 && bottom[0] < 60, "{bottom:?}");
        }
    }

    #[test]
    fn heic_does_not_repeat_container_mirror_from_exif() {
        let bytes = include_bytes!("../tests/exif-and-imir.heic");
        let img = decode_bytes(bytes, "").unwrap().to_rgb8();
        assert_eq!(img.dimensions(), (64, 48));
        let left = img.get_pixel(16, 24).0;
        let right = img.get_pixel(48, 24).0;
        assert!(
            left[2] > 200 && left[0] < 60,
            "expected blue on left: {left:?}"
        );
        assert!(
            right[0] > 200 && right[2] < 60,
            "expected red on right: {right:?}"
        );
    }

    #[test]
    fn extensionless_magic_routes_jpeg_heic_and_malformed_raw() {
        // 无扩展名暂存文件靠字节魔数分流到 image-rs / libheif / rawler。
        let jpg = decode_bytes(&jpeg_with_orientation(6), "").unwrap();
        assert_eq!((jpg.width(), jpg.height()), (1, 2));

        let heic = decode_bytes(&tiny_heic(), "").unwrap();
        assert_eq!(heic.width(), 64);

        let broken_raf = decode_bytes(b"FUJIFILMCCD-RAW truncated", "").unwrap_err();
        assert!(matches!(broken_raf, DecodeError::Failed(_)));
    }

    /// 构造自包含最小 DNG（小端 TIFF）：
    /// - Root IFD 为未压缩 16-bit RGGB Bayer 传感器数据（主色调红色）+ `Orientation`
    /// - 可选通过 `SubIFDs`（`0x014A`）挂载一张 `NewSubFileType = 1` 的 8-bit RGB 预览图（主色调绿色）
    /// - `alloc_pixels = false` 时只写头部声明尺寸（用于验证分配前像素上限拦截）
    fn synth_dng(
        raw_w: u32,
        raw_h: u32,
        orientation: u16,
        preview: Option<(u32, u32)>,
        alloc_pixels: bool,
    ) -> Vec<u8> {
        struct TagEntry {
            tag: u16,
            ty: u16,
            count: u32,
            data: Vec<u8>,
        }

        fn u16_entry(tag: u16, v: u16) -> TagEntry {
            TagEntry {
                tag,
                ty: 3,
                count: 1,
                data: v.to_le_bytes().to_vec(),
            }
        }
        fn u32_entry(tag: u16, v: u32) -> TagEntry {
            TagEntry {
                tag,
                ty: 4,
                count: 1,
                data: v.to_le_bytes().to_vec(),
            }
        }
        fn ascii_entry(tag: u16, s: &[u8]) -> TagEntry {
            TagEntry {
                tag,
                ty: 2,
                count: s.len() as u32,
                data: s.to_vec(),
            }
        }

        fn write_ifd(buf: &mut Vec<u8>, mut entries: Vec<TagEntry>) {
            entries.sort_by_key(|e| e.tag);
            let ifd_start = buf.len();
            let count = entries.len() as u16;
            buf.extend_from_slice(&count.to_le_bytes());
            let table_pos = buf.len();
            buf.resize(table_pos + entries.len() * 12 + 4, 0);

            for (idx, e) in entries.iter().enumerate() {
                let slot = table_pos + idx * 12;
                buf[slot..slot + 2].copy_from_slice(&e.tag.to_le_bytes());
                buf[slot + 2..slot + 4].copy_from_slice(&e.ty.to_le_bytes());
                buf[slot + 4..slot + 8].copy_from_slice(&e.count.to_le_bytes());
                if e.data.len() <= 4 {
                    buf[slot + 8..slot + 8 + e.data.len()].copy_from_slice(&e.data);
                } else {
                    if !buf.len().is_multiple_of(2) {
                        buf.push(0);
                    }
                    let off = buf.len() as u32;
                    buf[slot + 8..slot + 12].copy_from_slice(&off.to_le_bytes());
                    buf.extend_from_slice(&e.data);
                }
            }
            let _ = ifd_start;
        }

        let mut buf = Vec::new();
        buf.extend_from_slice(b"II*\x00");
        buf.extend_from_slice(&0u32.to_le_bytes()); // 稍后回填 root IFD 偏移

        // 1. 先放传感器像素与可选预览像素，拿到确定偏移。
        let raw_strip_bytes = if alloc_pixels {
            let mut bayer = Vec::with_capacity((raw_w * raw_h * 2) as usize);
            // RGGB 2×2：偶行偶列是 R（60000），其余通道给低值（2000），冲印出来明显偏红。
            for y in 0..raw_h {
                for x in 0..raw_w {
                    let sample: u16 = if y % 2 == 0 && x % 2 == 0 {
                        60_000
                    } else {
                        2_000
                    };
                    bayer.extend_from_slice(&sample.to_le_bytes());
                }
            }
            bayer
        } else {
            vec![0u8; 8]
        };
        let raw_strip_off = buf.len() as u32;
        buf.extend_from_slice(&raw_strip_bytes);

        let preview_ifd_off = if let Some((pw, ph)) = preview {
            let prev_strip_off = buf.len() as u32;
            // 预览图全部填纯绿色 `[0, 240, 0]`，用来区分走的是内嵌预览还是 Bayer 解码。
            let prev_len = (pw * ph * 3) as usize;
            for _ in 0..(pw * ph) {
                buf.extend_from_slice(&[0u8, 240, 0]);
            }
            if !buf.len().is_multiple_of(2) {
                buf.push(0);
            }
            let sub_off = buf.len() as u32;
            let sub_entries = vec![
                u32_entry(0x00FE, 1), // NewSubFileType = 1 (Preview)
                u32_entry(0x0100, pw),
                u32_entry(0x0101, ph),
                TagEntry {
                    tag: 0x0102, // BitsPerSample = [8, 8, 8]
                    ty: 3,
                    count: 3,
                    data: [8u16, 8, 8]
                        .into_iter()
                        .flat_map(u16::to_le_bytes)
                        .collect(),
                },
                u16_entry(0x0103, 1), // Compression = None
                u16_entry(0x0106, 2), // PhotometricInterpretation = RGB
                u32_entry(0x0111, prev_strip_off),
                u16_entry(0x0115, 3), // SamplesPerPixel = 3
                u32_entry(0x0116, ph),
                u32_entry(0x0117, prev_len as u32),
            ];
            write_ifd(&mut buf, sub_entries);
            Some(sub_off)
        } else {
            None
        };

        if !buf.len().is_multiple_of(2) {
            buf.push(0);
        }
        let root_off = buf.len() as u32;
        buf[4..8].copy_from_slice(&root_off.to_le_bytes());

        // ColorMatrix1: 3×3 单位阵（SRATIONAL = 10）
        let mut cm1 = Vec::with_capacity(9 * 8);
        for r in 0..3 {
            for c in 0..3 {
                let num: i32 = if r == c { 10_000 } else { 0 };
                cm1.extend_from_slice(&num.to_le_bytes());
                cm1.extend_from_slice(&10_000i32.to_le_bytes());
            }
        }
        // AsShotNeutral: [1/1, 1/1, 1/1]（RATIONAL = 5）
        let mut neutral = Vec::with_capacity(3 * 8);
        for _ in 0..3 {
            neutral.extend_from_slice(&1u32.to_le_bytes());
            neutral.extend_from_slice(&1u32.to_le_bytes());
        }

        let mut root_entries = vec![
            u32_entry(0x00FE, 0), // NewSubFileType = 0 (Full-resolution RAW)
            u32_entry(0x0100, raw_w),
            u32_entry(0x0101, raw_h),
            u16_entry(0x0102, 16),    // BitsPerSample = 16
            u16_entry(0x0103, 1),     // Compression = None
            u16_entry(0x0106, 32803), // PhotometricInterpretation = CFA
            ascii_entry(0x010F, b"Test\0"),
            ascii_entry(0x0110, b"SynthDNG\0"),
            u32_entry(0x0111, raw_strip_off),
            u16_entry(0x0112, orientation),
            u16_entry(0x0115, 1), // SamplesPerPixel = 1
            u32_entry(0x0116, raw_h),
            u32_entry(0x0117, raw_strip_bytes.len() as u32),
            TagEntry {
                tag: 0x828D, // CFARepeatPatternDim = [2, 2]
                ty: 3,
                count: 2,
                data: [2u16, 2].into_iter().flat_map(u16::to_le_bytes).collect(),
            },
            TagEntry {
                tag: 0x828E, // CFAPattern = RGGB
                ty: 1,
                count: 4,
                data: vec![0, 1, 1, 2],
            },
            TagEntry {
                tag: 0xC612, // DNGVersion = 1.4.0.0
                ty: 1,
                count: 4,
                data: vec![1, 4, 0, 0],
            },
            u32_entry(0xC61D, 65_535), // WhiteLevel
            TagEntry {
                tag: 0xC621, // ColorMatrix1
                ty: 10,
                count: 9,
                data: cm1,
            },
            u16_entry(0xC65A, 21), // CalibrationIlluminant1 = D65
            TagEntry {
                tag: 0xC628, // AsShotNeutral
                ty: 5,
                count: 3,
                data: neutral,
            },
        ];
        if let Some(sub_off) = preview_ifd_off {
            root_entries.push(u32_entry(0x014A, sub_off));
        }
        write_ifd(&mut buf, root_entries);
        buf
    }

    #[test]
    fn raw_prefers_sufficient_embedded_preview_and_applies_exif_orientation() {
        // 传感器 32×16（红）+ 内嵌预览 40×20（绿）+ Orientation = 6，无扩展名传给解码器。
        let dng = synth_dng(32, 16, 6, Some((40, 20)), true);
        let img = decode_bytes_with_target(&dng, "", 32).unwrap();
        // 预览长边 40 >= 32，应直接采用绿色预览并顺时针旋转 90° 为 20×40。
        assert_eq!((img.width(), img.height()), (20, 40));
        let p = img.to_rgb8().get_pixel(10, 10).0;
        assert!(p[1] > 200 && p[0] < 30, "expected green preview, got {p:?}");
    }

    #[test]
    fn raw_without_or_with_tiny_preview_falls_back_to_bayer_and_rotates() {
        // 1) 无内嵌预览：走 rawler Bayer 冲印（32×16 红色），按 Orientation=6 转成 16×32。
        let dng_no_prev = synth_dng(32, 16, 6, None, true);
        let img = decode_bytes(&dng_no_prev, "").unwrap();
        assert_eq!((img.width(), img.height()), (16, 32));
        let p = img.to_rgb8().get_pixel(8, 16).0;
        assert!(
            p[0] > p[1] && p[0] > p[2],
            "expected red Bayer demosaic, got {p:?}"
        );

        // 2) 内嵌预览过小（8×4 绿 < target 32）：跳过过小预览，回退解 32×16 红色 Bayer。
        let dng_small_prev = synth_dng(32, 16, 6, Some((8, 4)), true);
        let img2 = decode_bytes_with_target(&dng_small_prev, "", 32).unwrap();
        assert_eq!((img2.width(), img2.height()), (16, 32));
        let p2 = img2.to_rgb8().get_pixel(8, 16).0;
        assert!(
            p2[0] > p2[1] && p2[0] > p2[2],
            "expected Bayer fallback over tiny green preview, got {p2:?}"
        );
    }

    #[test]
    fn oversized_raw_is_rejected_from_ifd_header_before_alloc() {
        let dng = synth_dng(12_000, 11_000, 1, None, false);
        let err = decode_bytes(&dng, "").unwrap_err();
        assert!(
            matches!(&err, DecodeError::Rejected(m) if m.contains("pixel limit")),
            "unexpected error: {err:?}"
        );
    }
}
