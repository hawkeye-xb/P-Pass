//! #851: 用原图替换旧副本——索引侧的原子一步与别名查询。

use crate::{album_repo::bump_albums_rev_tx, Asset, Db, Result};

/// 一次尚未换完文件的替换（见 migrations/0011）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingSwap {
    pub new_hash: Vec<u8>,
    pub rel_path: String,
    pub staged_path: String,
}

impl Db {
    /// 一个事务里：插新行、把旧行的设备来源与虚拟相册引用迁到新指纹、删旧行、
    /// 记别名（并把指向旧指纹的旧别名改指新指纹）、记一条待换文件。
    /// 任何一步失败整体回滚，索引不会出现「旧行没了、新行没进来」或「替换原图后相册/来源丢了」。
    pub async fn supersede_asset(
        &self,
        old_hash: &[u8],
        new: &Asset,
        staged_path: &str,
        now_ms: i64,
    ) -> Result<()> {
        let mut tx = self.pool().begin().await?;
        let old_motion: Option<(Option<i64>, Option<i64>, Option<String>)> = sqlx::query_as(
            "SELECT motion_offset, motion_bytes, motion_kind FROM asset WHERE hash = ?1",
        )
        .bind(old_hash)
        .fetch_optional(&mut *tx)
        .await?;
        let (motion_offset, motion_bytes, motion_kind) = old_motion.unwrap_or((None, None, None));

        sqlx::query(
            "INSERT INTO asset (
                 hash, rel_path, media_type, bytes, taken_at, width, height,
                 src_device, added_at, thumb_state, duration_ms, thumbhash, meta_state,
                 motion_offset, motion_bytes, motion_kind
             ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        )
        .bind(&new.hash)
        .bind(&new.rel_path)
        .bind(&new.media_type)
        .bind(new.bytes)
        .bind(new.taken_at)
        .bind(new.width)
        .bind(new.height)
        .bind(&new.src_device)
        .bind(new.added_at)
        .bind(new.thumb_state)
        .bind(new.duration_ms)
        .bind(&new.thumbhash)
        .bind(new.meta_state)
        .bind(motion_offset)
        .bind(motion_bytes)
        .bind(motion_kind)
        .execute(&mut *tx)
        .await?;

        sqlx::query(
            "INSERT OR IGNORE INTO asset_source (
                 hash, rel_path, src_device, file_name, source_kind, source_album, added_at
             )
             SELECT ?1, ?2, src_device, file_name, source_kind, source_album, added_at
             FROM asset_source
             WHERE hash = ?3",
        )
        .bind(&new.hash)
        .bind(&new.rel_path)
        .bind(old_hash)
        .execute(&mut *tx)
        .await?;

        let moved_items = sqlx::query("UPDATE OR IGNORE album_item SET hash = ?1 WHERE hash = ?2")
            .bind(&new.hash)
            .bind(old_hash)
            .execute(&mut *tx)
            .await?
            .rows_affected();
        let deduped_items = sqlx::query("DELETE FROM album_item WHERE hash = ?1")
            .bind(old_hash)
            .execute(&mut *tx)
            .await?
            .rows_affected();
        if moved_items > 0 || deduped_items > 0 {
            sqlx::query(
                "UPDATE album
                 SET rev = rev + 1,
                     updated_at = MAX(updated_at, ?1),
                     cover_hash = CASE WHEN cover_hash = ?2 THEN ?3 ELSE cover_hash END
                 WHERE cover_hash = ?2
                    OR EXISTS (
                        SELECT 1 FROM album_item
                        WHERE album_item.album_id = album.album_id AND album_item.hash = ?3
                    )",
            )
            .bind(now_ms)
            .bind(old_hash)
            .bind(&new.hash)
            .execute(&mut *tx)
            .await?;
            bump_albums_rev_tx(&mut tx).await?;
        }

        sqlx::query("DELETE FROM asset WHERE hash = ?")
            .bind(old_hash)
            .execute(&mut *tx)
            .await?;
        sqlx::query("UPDATE asset_alias SET new_hash = ? WHERE new_hash = ?")
            .bind(&new.hash)
            .bind(old_hash)
            .execute(&mut *tx)
            .await?;
        sqlx::query("INSERT OR REPLACE INTO asset_alias (old_hash, new_hash, superseded_at) VALUES (?, ?, ?)")
            .bind(old_hash)
            .bind(&new.hash)
            .bind(now_ms)
            .execute(&mut *tx)
            .await?;
        sqlx::query("INSERT OR REPLACE INTO asset_swap_pending (new_hash, rel_path, staged_path) VALUES (?, ?, ?)")
            .bind(&new.hash)
            .bind(&new.rel_path)
            .bind(staged_path)
            .execute(&mut *tx)
            .await?;
        tx.commit().await?;
        Ok(())
    }

    /// 这个指纹被替换成了哪个（没有替换过 = `None`）。
    pub async fn alias_target(&self, old_hash: &[u8]) -> Result<Option<Vec<u8>>> {
        let row: Option<(Vec<u8>,)> =
            sqlx::query_as("SELECT new_hash FROM asset_alias WHERE old_hash = ?")
                .bind(old_hash)
                .fetch_optional(self.pool())
                .await?;
        Ok(row.map(|r| r.0))
    }

    pub async fn pending_swaps(&self) -> Result<Vec<PendingSwap>> {
        let rows: Vec<(Vec<u8>, String, String)> =
            sqlx::query_as("SELECT new_hash, rel_path, staged_path FROM asset_swap_pending")
                .fetch_all(self.pool())
                .await?;
        Ok(rows
            .into_iter()
            .map(|(new_hash, rel_path, staged_path)| PendingSwap {
                new_hash,
                rel_path,
                staged_path,
            })
            .collect())
    }

    pub async fn clear_pending_swap(&self, new_hash: &[u8]) -> Result<()> {
        sqlx::query("DELETE FROM asset_swap_pending WHERE new_hash = ?")
            .bind(new_hash)
            .execute(self.pool())
            .await?;
        Ok(())
    }
}
