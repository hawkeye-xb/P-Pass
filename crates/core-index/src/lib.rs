//! Core index — ingest, dedup, timeline (T-011).
//!
//! Pure domain logic over `storage`: files land under
//! `originals/<device>/<yyyy>/<mm>/` and the SQLite index mirrors them.
//! Originals are the truth; the index is rebuildable (ADR-006).
//!
//! Architecture enforcement: no `iroh` imports, no platform `#[cfg]`.

use std::path::PathBuf;

mod albums_snapshot;
mod confine;
mod dedup;
mod ingest;
mod media;
mod motion;
mod rebuild;
mod supersede;
mod timeline;

pub use albums_snapshot::{
    decode_albums_snapshot, encode_albums_snapshot, read_albums_snapshot,
    restore_albums_from_snapshot_if_empty, restore_pairs_from_snapshot, sync_albums_snapshot,
    sync_albums_snapshot_if_behind, write_albums_snapshot_atomically, ALBUMS_SNAPSHOT_REL,
};
pub use confine::{
    hash_open_file_streaming, resolve_in_library, resolve_in_library_or_missing,
    verify_durable_copy_background, verify_durable_copy_inline, AssetCoordGate,
    BackgroundVerifyOutcome, ConfineError, DurableVerifyCandidate, InlineVerifyOutcome,
    VerifiedDurableCopy, VerifiedFileIdentity, INLINE_DURABLE_VERIFY_CONCURRENCY,
    INLINE_DURABLE_VERIFY_MAX_BYTES, STREAM_VERIFY_CHUNK_BYTES,
};
pub use core_media::{
    probe_motion_photo, probe_motion_photo_reader, read_content_identifier,
    read_content_identifier_reader, MotionPhotoClip,
};
pub use dedup::hash_file;
pub use ingest::{
    device_dir, IncomingFile, IngestOutcome, Ingestor, PairHint, PublishTestHooks, SourceHint,
};
pub use media::{media_kind, media_type_for, MediaKind, NON_MEDIA_IMAGE_TYPES};
pub use motion::{is_live_pair_still_valid, same_dir_same_stem};
pub use rebuild::{adopt_orphans, rebuild, sweep_ingest_residue, AdoptReport, RebuildReport};
pub use supersede::{
    sweep_supersede_staging, sweep_superseded_residue, ResidueSweep, SupersedeApplied,
    SupersedeCheck, SupersedePlan, MAX_REGION_BYTES, SUPERSEDED_RESIDUE_DIR, SUPERSEDE_STAGING_DIR,
};
pub use timeline::timeline_page;

/// Index-layer errors. Every I/O failure names the path it happened on —
/// clients turn these into human-readable diagnostics (审计裁决 2026-07-29:
/// "读取失败要说清是文件不存在").
#[derive(Debug, thiserror::Error)]
pub enum IndexError {
    #[error("file {path}: {source}")]
    Io {
        path: PathBuf,
        #[source]
        source: std::io::Error,
    },

    #[error("storage: {0}")]
    Storage(#[from] storage::StorageError),

    #[error("no free file name for {0} after 10000 attempts")]
    NameSpaceExhausted(String),

    #[error("invalid albums snapshot: {0}")]
    InvalidSnapshot(String),

    #[error("staged file BLAKE3 hash mismatch before publish")]
    HashMismatch {
        expected: [u8; 32],
        actual: [u8; 32],
    },
}

pub type Result<T> = std::result::Result<T, IndexError>;
