//! Storage — SQLite index over the photo library (T-010).
//!
//! The index is *derived data*: original files under `originals/` are the
//! truth; this database can be rebuilt from them at any time (ADR-006).
//! Schema: 架构文档 §5 v1.1 — see `migrations/0001_init.sql`.
//!
//! All timestamps are unix epoch milliseconds.

mod album_repo;
mod asset_repo;
mod audit_repo;
pub mod copy;
mod db;
mod device_repo;
mod diag_repo;
mod flow_delivery_repo;
mod low_space_repo;
mod pairing_vault;
mod source_repo;
mod supersede_repo;

pub use album_repo::{
    Album, AlbumAssetEntry, AlbumItem, AlbumItemsPage, AlbumKind, AlbumOpError, AlbumWithCount,
    AlbumsSnapshot, SnapshotAlbum, SnapshotAlbumItem, SnapshotAssetPair,
    ALBUMS_SNAPSHOT_SCHEMA_VER,
};
pub use asset_repo::{
    ActivityBatch, Asset, AssetMotion, TimelineFilter, TimelineMediaKind, TimelinePage,
};
pub use audit_repo::{
    AuditEntry, AuditOperationEntry, AuditOperationRecord, AuditRecord, DecisionEntry,
    DecisionRecord, ExternalRemoval, ItemEvidenceEntry, ItemEvidenceRecord, TombstoneEntry,
    TombstoneRecord,
};
pub use db::Db;
pub use device_repo::{DepartedBy, DeviceProfile, DeviceRow, DeviceWatermark, Pairing, Role};
pub use diag_repo::DiagEvent;
pub use flow_delivery_repo::{
    completed_picked_count_at, DbGrantSnapshot, FlowDuplicateCompleteOutcome, FlowFailure,
    FlowGrant, FlowGrantState, FlowRebindOutcome, FlowReceipt, FLOW_RETRY_AFTER_MS,
};
pub use low_space_repo::LowSpaceNotice;
pub use pairing_vault::{MemoryVault, PairingVault, VaultAlignment};
pub use source_repo::{
    AssetMetaExtra, AssetPair, AssetPairWithPaths, AssetSource, MotionClipInfo, PairKind,
};
pub use supersede_repo::PendingSwap;

/// Storage-layer errors.
#[derive(Debug, thiserror::Error)]
pub enum StorageError {
    #[error("database: {0}")]
    Db(#[from] sqlx::Error),

    #[error("migration: {0}")]
    Migrate(#[from] sqlx::migrate::MigrateError),

    #[error("invalid timeline cursor")]
    InvalidCursor,

    #[error("invalid {field} value: {value}")]
    InvalidEnum { field: &'static str, value: String },

    #[error("album revision exhausted")]
    AlbumRevisionExhausted,

    #[error("unsupported albums snapshot schema version: {0}")]
    UnsupportedSnapshotVersion(u32),

    /// #1115：配对记录正本（钥匙串）读写失败。
    #[error("pairing vault ({location}): {detail}")]
    Vault { location: String, detail: String },
}

impl StorageError {
    /// #1044：库里记着本二进制没有的 migration——用更旧的版本打开了新版本
    /// 建过的库。daemon 据此输出 keyed 启动错误，桌面给「装回新版本」指引。
    pub fn is_schema_newer_than_binary(&self) -> bool {
        matches!(
            self,
            StorageError::Migrate(sqlx::migrate::MigrateError::VersionMissing(_))
        )
    }
}

pub type Result<T> = std::result::Result<T, StorageError>;
