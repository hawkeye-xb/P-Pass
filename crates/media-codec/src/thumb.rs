//! Thumbnail generation: 256px + 1440px longest-edge JPEGs under
//! `thumbs/<hash前2>/<hash>.{256,1440}.jpg` plus an in-memory ~25-byte
//! `thumbhash` placeholder (`docs/decisions/2026-11-30-013-m1-foundation.md`).
//! Legacy `<hash>.1024.jpg` files from pre-0.13 libraries remain readable and
//! sweepable via [`ThumbPaths::t1024`] and [`RECOGNIZED_THUMB_SIZES`].
//!
//! 契约: `make_thumbs` never panics and never errors. Any failure —
//! unreadable file, corrupt image, missing ffmpeg — says so in the outcome
//! and the caller records `thumb_state = 2`.
//!
//! DESK-35 (#441): a failure writes **nothing** at the final thumb paths.
//! It used to write the placeholder JPEG there, and since a file at the
//! final path is a cache hit, one transient failure (qlmanage timing out
//! behind a permission prompt) froze that asset on the gray placeholder
//! forever. Now "a file at the final path" means "real pixels", and the
//! placeholder is served from memory ([`placeholder_jpeg`]) by whoever
//! answers the request, leaving the retry decision to the caller.

use std::fs;
use std::path::{Path, PathBuf};

use image::DynamicImage;

use crate::{ffmpeg, quicklook, sandbox, CodecError, Result};

/// 新生成缩略图落盘的两档长边尺寸（256 网格档 + 1440 大图预览档）。
pub const THUMB_SIZES: [u32; 2] = [256, 1440];
/// 磁盘上合法缩略图档位全集（含存量老库升级遗留的 `1024` 档，供孤儿清扫与对账识别）。
pub const RECOGNIZED_THUMB_SIZES: [u32; 3] = [256, 1024, 1440];
pub const JPEG_QUALITY: u8 = 85;
/// `thumbhash` 编码输入上限（库要求宽高均 ≤ 100）。
pub const THUMBHASH_MAX_EDGE: u32 = 100;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ThumbPaths {
    pub t256: PathBuf,
    pub t1024: PathBuf,
    pub t1440: PathBuf,
}

impl ThumbPaths {
    /// 该资产可能落盘的全部缩略图路径（256 / 存量 1024 / 1440）。
    pub fn all(&self) -> [&Path; 3] {
        [&self.t256, &self.t1024, &self.t1440]
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ThumbOutcome {
    /// Real pixels. Caller records thumb_state = 1.
    Generated,
    /// Decode failed — nothing was written; `reason` is the human-readable
    /// cause. Caller serves [`placeholder_jpeg`] and records thumb_state = 2.
    Placeholder { reason: String },
    /// 解码子进程本机不可用（系统性问题）：nothing written，也**不**记
    /// thumb_state = 2 —— 否则一次系统问题会把整库永久冻成占位图
    /// （DESK-35 同类教训）。调用方走重试，仍先给占位图。
    Unavailable { reason: String },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ThumbResult {
    pub paths: ThumbPaths,
    pub outcome: ThumbOutcome,
    pub thumbhash: Option<Vec<u8>>,
}

/// Where the thumbs of `hash` live under `thumbs_root` (§4.2 layout:
/// two-hex-char fan-out directory, then `<hash>.<size>.jpg`).
pub fn thumb_paths(thumbs_root: &Path, hash: &[u8; 32]) -> ThumbPaths {
    let hex: String = hash.iter().map(|b| format!("{b:02x}")).collect();
    let dir = thumbs_root.join(&hex[..2]);
    ThumbPaths {
        t256: dir.join(format!("{hex}.256.jpg")),
        t1024: dir.join(format!("{hex}.1024.jpg")),
        t1440: dir.join(format!("{hex}.1440.jpg")),
    }
}

/// Generate `.256.jpg` + `.1440.jpg` thumbnails and `thumbhash` for `src_path`,
/// whose content hash is `hash`. Video first-frame goes through ffmpeg/system;
/// stills decode in the isolated `ppf-decoder` worker.
pub fn make_thumbs(hash: &[u8; 32], src_path: &Path, thumbs_root: &Path) -> ThumbResult {
    let paths = thumb_paths(thumbs_root, hash);
    match generate(src_path, &paths) {
        Ok(thumbhash) => ThumbResult {
            paths,
            outcome: ThumbOutcome::Generated,
            thumbhash,
        },
        Err(CodecError::SandboxUnavailable(reason)) => ThumbResult {
            paths,
            outcome: ThumbOutcome::Unavailable { reason },
            thumbhash: None,
        },
        // DESK-35 (#441): no placeholder at the final paths — see module doc.
        Err(e) => ThumbResult {
            paths,
            outcome: ThumbOutcome::Placeholder {
                reason: e.to_string(),
            },
            thumbhash: None,
        },
    }
}

fn is_video_source(src_path: &Path) -> bool {
    match core_index::media_kind(src_path) {
        Some(core_index::MediaKind::Video) => true,
        Some(_) => false,
        None => core_media::detect_media_kind(src_path) == Some(core_media::DetectedKind::Video),
    }
}

fn generate(src_path: &Path, paths: &ThumbPaths) -> Result<Option<Vec<u8>>> {
    let img = if is_video_source(src_path) {
        first_frame(src_path)?
    } else {
        sandbox::decode_image(src_path)?
    };
    // 先合成白底再缩放与算 thumbhash：非预乘 alpha 直接缩放会把透明像素里的黑色带进边缘，
    // 同时保证新图 thumbhash 与老库从 `.256.jpg` 补算的 thumbhash 视觉底色一致。
    let img = flatten_on_white(img);
    let thumbhash = compute_thumbhash(&img);
    write_thumb(&img, 256, &paths.t256)?;
    write_thumb(&img, 1440, &paths.t1440)?;
    Ok(thumbhash)
}

/// 将已摆正方向的图像缩至 ≤100×100 RGBA8 并编码为 ~25 字节 `thumbhash`。
pub fn compute_thumbhash(img: &DynamicImage) -> Option<Vec<u8>> {
    if img.width() == 0 || img.height() == 0 {
        return None;
    }
    let small = if img.width() <= THUMBHASH_MAX_EDGE && img.height() <= THUMBHASH_MAX_EDGE {
        img.to_rgba8()
    } else {
        img.thumbnail(THUMBHASH_MAX_EDGE, THUMBHASH_MAX_EDGE)
            .to_rgba8()
    };
    let (w, h) = (small.width() as usize, small.height() as usize);
    if w == 0 || h == 0 || w > THUMBHASH_MAX_EDGE as usize || h > THUMBHASH_MAX_EDGE as usize {
        return None;
    }
    Some(thumbhash::rgba_to_thumb_hash(w, h, small.as_raw()))
}

/// 从存量 `.256.jpg` 经隔离解码子进程取回 ≤100×100 像素并计算 `thumbhash`
/// （老库低优先级元数据补齐专用，宿主进程不直接解析 JPEG 容器）。
pub fn thumbhash_from_thumb_256(thumb_256_path: &Path) -> Result<Vec<u8>> {
    let img = sandbox::decode_image_max_edge(thumb_256_path, THUMBHASH_MAX_EDGE)?;
    let img = flatten_on_white(img);
    compute_thumbhash(&img).ok_or_else(|| CodecError::Decode {
        path: thumb_256_path.to_path_buf(),
        msg: "empty image for thumbhash".into(),
    })
}

/// Serve a smaller preview from the cached JPEG without writing another tier.
pub fn resize_cached_preview(
    path: &Path,
    max_edge: u32,
    deadline: std::time::Duration,
) -> Result<Vec<u8>> {
    let img = sandbox::decode_image_at_edge_within(path, max_edge, deadline)?;
    let mut bytes = Vec::new();
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut bytes, JPEG_QUALITY)
        .encode_image(&img.to_rgb8())
        .map_err(|e| CodecError::Decode {
            path: path.to_path_buf(),
            msg: e.to_string(),
        })?;
    Ok(bytes)
}

fn first_frame(src: &Path) -> Result<DynamicImage> {
    // MOB-74 B (user decision 2026-09-13: 「能用系统的就先用系统的」):
    // ffmpeg keeps priority when the release pipeline ships or the operator
    // configures one (PPF_FFMPEG / bundled / PATH); otherwise macOS videos
    // fall through to the system Quick Look thumbnailer — zero bundle size,
    // zero license. Both fail -> Err -> make_thumbs reports Placeholder
    // (nothing on disk), and thumb_state=2 stays the durable evidence.
    match ffmpeg::ffmpeg_path() {
        Some(ff) => {
            let tmp = tempfile::Builder::new()
                .suffix(".jpg")
                .tempfile()
                .map_err(|source| CodecError::Io {
                    path: src.to_path_buf(),
                    source,
                })?;
            ffmpeg::extract_frame(&ff, src, tmp.path())?;
            sandbox::decode_image(tmp.path())
        }
        None => {
            // DESK-16 (#165)：系统兜底两半，按「本平台有没有这个能力」依次问。
            // macOS：qlmanage（探测固定路径，见 quicklook.rs）。
            if let Some(ql) = quicklook::qlmanage_path() {
                let dir = tempfile::Builder::new()
                    .tempdir()
                    .map_err(|source| CodecError::Io {
                        path: src.to_path_buf(),
                        source,
                    })?;
                let png = quicklook::extract_frame(&ql, src, dir.path())?;
                return sandbox::decode_image(&png);
            }
            // Windows：#1730 用 Media Foundation 视频 decoder 解首帧（独立子进程、
            // stdin 字节进出），不退回 daemon 直接解析、不退回外部 ffmpeg。
            // 本平台有没有这条路由 platform 的能力接口判，不在这里写 cfg（B.2）。
            if platform::video_decode::video_decode_available() {
                return sandbox::decode_video(src);
            }
            // 没有系统兜底的其它平台 ⇒ 只剩 ffmpeg 一条路，而它不在，视频给占位图。
            Err(CodecError::FfmpegMissing)
        }
    }
}

/// JPEG 没有透明通道：带 alpha 的图（透明 PNG、ICO、贴纸）按行业做法合成到
/// 白色背景上。直接丢掉 alpha 会露出透明像素里存的 RGB（多数是黑），照片墙
/// 上就成了黑块。不透明的图原样返回。
fn flatten_on_white(img: DynamicImage) -> DynamicImage {
    if !img.color().has_alpha() {
        return img;
    }
    let rgba = img.to_rgba8();
    let flat = image::RgbImage::from_fn(rgba.width(), rgba.height(), |x, y| {
        let [r, g, b, a] = rgba.get_pixel(x, y).0;
        let a = u16::from(a);
        let over = |c: u8| ((u16::from(c) * a + 255 * (255 - a) + 127) / 255) as u8;
        image::Rgb([over(r), over(g), over(b)])
    });
    DynamicImage::ImageRgb8(flat)
}

/// Downscale to `size` longest edge (never upscale) and write atomically:
/// temp file in the target dir, then rename — a crash never leaves a
/// half-written thumb at the final path.
fn write_thumb(img: &DynamicImage, size: u32, dest: &Path) -> Result<()> {
    let scaled = if img.width() <= size && img.height() <= size {
        img.clone()
    } else {
        img.thumbnail(size, size)
    };
    write_jpeg_atomic(&scaled.to_rgb8(), dest)
}

/// The built-in placeholder: a neutral gray square with a darker inner
/// frame — obviously "no preview", deterministic, no bundled asset.
fn placeholder_image(size: u32) -> image::RgbImage {
    let mut img = image::RgbImage::from_pixel(size, size, image::Rgb([224, 224, 224]));
    let margin = size / 8;
    for x in margin..size - margin {
        for y in [margin, size - margin - 1] {
            img.put_pixel(x, y, image::Rgb([160, 160, 160]));
            img.put_pixel(y, x, image::Rgb([160, 160, 160]));
        }
    }
    img
}

/// The built-in placeholder as encoded JPEG bytes — what `thumb.get`
/// answers when generation can't finish in time (T-033's 5 s budget).
pub fn placeholder_jpeg(size: u32) -> Vec<u8> {
    let img = placeholder_image(size);
    let mut out = Vec::new();
    let mut enc = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, JPEG_QUALITY);
    // Encoding an in-memory RGB image into a Vec cannot fail for the
    // sizes we use; a hypothetical failure yields an empty (still
    // harmless) payload rather than a panic.
    let _ = enc.encode_image(&img);
    out
}

fn write_jpeg_atomic(img: &image::RgbImage, dest: &Path) -> Result<()> {
    let dir = dest.parent().unwrap_or(Path::new("."));
    let io_err = |source| CodecError::Io {
        path: dest.to_path_buf(),
        source,
    };
    fs::create_dir_all(dir).map_err(io_err)?;
    let tmp = tempfile::Builder::new()
        .prefix(".thumb-")
        .tempfile_in(dir)
        .map_err(io_err)?;
    {
        use std::io::Write;
        let mut writer = std::io::BufWriter::new(tmp.as_file());
        let mut enc = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut writer, JPEG_QUALITY);
        enc.encode_image(img).map_err(|e| CodecError::Decode {
            path: dest.to_path_buf(),
            msg: e.to_string(),
        })?;
        writer.flush().map_err(io_err)?;
    }
    tmp.persist(dest).map_err(|e| CodecError::Io {
        path: dest.to_path_buf(),
        source: e.error,
    })?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn layout_is_two_hex_fanout() {
        let paths = thumb_paths(Path::new("/t"), &[0xab; 32]);
        let hex = "ab".repeat(32);
        assert_eq!(paths.t256, PathBuf::from(format!("/t/ab/{hex}.256.jpg")));
        assert_eq!(paths.t1024, PathBuf::from(format!("/t/ab/{hex}.1024.jpg")));
        assert_eq!(paths.t1440, PathBuf::from(format!("/t/ab/{hex}.1440.jpg")));
    }

    #[test]
    fn placeholder_is_decodable_and_sized() {
        let img = placeholder_image(256);
        assert_eq!((img.width(), img.height()), (256, 256));
    }
}
