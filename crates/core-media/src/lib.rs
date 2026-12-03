//! Core media — EXIF metadata for the photo domain (T-013).
//!
//! Pure parsing, no pixels: decoding and thumbnailing live in
//! `media-codec`. `read_meta` is best-effort by contract — media files
//! from the wild are hostile input, and a photo with broken EXIF is
//! still a photo (missing fields, never errors).

mod exif_meta;
mod metadata_ranges;
mod motion_photo;
mod probe;

pub use exif_meta::{read_meta, read_meta_with_local_offset, MediaMeta};
pub use metadata_ranges::{metadata_ranges, metadata_ranges_from};
pub use motion_photo::{
    probe_motion_photo, probe_motion_photo_reader, read_content_identifier,
    read_content_identifier_reader, MotionPhotoClip,
};
pub use probe::{
    detect_bytes, detect_media_kind, heif_exif_orientation_fallback, probe_media,
    probe_media_reader, DetectedFormat, DetectedKind, ProbedMedia,
};
