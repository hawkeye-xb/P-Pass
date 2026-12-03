//! #851: 用原图替换旧副本——索引侧的原子一步与别名查询。

use sqlx::Row;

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

        // #2264：0016 外键 `ON DELETE CASCADE` 会在删旧 `asset` 行时级联清理 `asset_pair`。
        // 先读取全部关联配对，删除旧行后再重映射到 `new.hash`（无论旧 hash 是主静图还是伴随视频）。
        let old_pair_rows = sqlx::query(
            "SELECT pair_id, pair_kind, primary_hash, companion_hash, src_device, created_at
             FROM asset_pair
             WHERE primary_hash = ?1 OR companion_hash = ?1",
        )
        .bind(old_hash)
        .fetch_all(&mut *tx)
        .await?;

        sqlx::query("DELETE FROM asset WHERE hash = ?")
            .bind(old_hash)
            .execute(&mut *tx)
            .await?;

        for row in old_pair_rows {
            let pair_id: String = row.get("pair_id");
            let pair_kind: String = row.get("pair_kind");
            let primary_hash: Vec<u8> = row.get("primary_hash");
            let companion_hash: Vec<u8> = row.get("companion_hash");
            let src_device: Vec<u8> = row.get("src_device");
            let created_at: i64 = row.get("created_at");
            let next_primary = if primary_hash.as_slice() == old_hash {
                new.hash.clone()
            } else {
                primary_hash
            };
            let next_companion = if companion_hash.as_slice() == old_hash {
                new.hash.clone()
            } else {
                companion_hash
            };
            if next_primary == next_companion {
                continue;
            }
            sqlx::query(
                "INSERT OR IGNORE INTO asset_pair (
                     pair_id, pair_kind, primary_hash, companion_hash, src_device, created_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            )
            .bind(&pair_id)
            .bind(&pair_kind)
            .bind(&next_primary)
            .bind(&next_companion)
            .bind(&src_device)
            .bind(created_at)
            .execute(&mut *tx)
            .await?;
        }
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{AssetMotion, AssetPair, PairKind};

    fn test_asset(hash_byte: u8, rel: &str, mime: &str, bytes: i64) -> Asset {
        Asset {
            hash: vec![hash_byte; 32],
            rel_path: rel.into(),
            media_type: mime.into(),
            bytes,
            taken_at: Some(1_700_000_000_000),
            width: Some(4032),
            height: Some(3024),
            src_device: vec![0x11; 32],
            added_at: 100,
            thumb_state: 0,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        }
    }

    /// #2264 反证：抹地点原图替换（`supersede_asset`）无论是换掉主静图还是换掉伴随 `.MOV`，
    /// 都必须把 `asset_pair` 迁移指向新指纹并保留 Android `motion_*`，不得因外键级联导致实况降级成静图。
    ///
    /// 反证：若去掉 `supersede_asset` 中删除 `old_hash` 后的 `asset_pair` 重建循环，
    /// `get_pair_by_primary` / `motion_clips_for_assets` 立即断言变红。
    #[tokio::test]
    async fn supersede_preserves_asset_pair_and_motion_clip_for_primary_and_companion() {
        let db = Db::open_in_memory().await.unwrap();

        // 1. Live Photo 主静图被原图替换：old_still -> new_still，仍与 companion_mov 配对
        let old_still = test_asset(0x11, "originals/IMG_1.HEIC", "image/heic", 1000);
        let mov = test_asset(0x12, "originals/IMG_1.MOV", "video/quicktime", 2500);
        db.insert_asset(&old_still).await.unwrap();
        db.insert_asset(&mov).await.unwrap();
        db.upsert_asset_pair(&AssetPair {
            pair_id: "live:sup-1".into(),
            pair_kind: PairKind::LivePhoto,
            primary_hash: old_still.hash.clone(),
            companion_hash: mov.hash.clone(),
            src_device: vec![0x11; 32],
            created_at: 200,
        })
        .await
        .unwrap();

        let new_still = test_asset(0x21, "originals/IMG_1.HEIC", "image/heic", 1000);
        db.supersede_asset(
            &old_still.hash,
            &new_still,
            ".ppf/supersede-staging/21.tmp",
            300,
        )
        .await
        .unwrap();

        let kept = db
            .get_pair_by_primary(&new_still.hash)
            .await
            .unwrap()
            .expect("主静图替换原图后 Live Photo 配对不得丢失");
        assert_eq!(kept.pair_id, "live:sup-1");
        assert_eq!(kept.companion_hash, mov.hash);

        // 2. 伴随 .MOV 同样被原图替换：old_mov -> new_mov，主静图指向 new_mov 且长度更新
        let new_mov = test_asset(0x22, "originals/IMG_1.MOV", "video/quicktime", 3200);
        db.supersede_asset(&mov.hash, &new_mov, ".ppf/supersede-staging/22.tmp", 400)
            .await
            .unwrap();

        let updated = db
            .get_pair_by_primary(&new_still.hash)
            .await
            .unwrap()
            .expect("伴随视频替换原图后配对不得丢失");
        assert_eq!(updated.companion_hash, new_mov.hash);

        let clips = db
            .motion_clips_for_assets(std::slice::from_ref(&new_still.hash))
            .await
            .unwrap();
        let clip = clips.get(&new_still.hash).expect("MotionClip 必须继续水合");
        assert_eq!(clip.blob_hash, new_mov.hash);
        assert_eq!(clip.length, 3200);
        assert_eq!(clip.kind, PairKind::LivePhoto);

        // 3. 时间线继续折叠伴随视频 new_mov
        let timeline = db.timeline_page(None, 20).await.unwrap();
        let hashes: Vec<Vec<u8>> = timeline.assets.into_iter().map(|a| a.hash).collect();
        assert_eq!(hashes, vec![new_still.hash.clone()]);

        // 4. Android Motion Photo 替换原图同样保留 motion_* 列
        let old_and = test_asset(0x31, "originals/PXL_1.jpg", "image/jpeg", 4000);
        let motion = AssetMotion {
            offset: 1024,
            bytes: 2976,
            kind: PairKind::MotionPhoto,
        };
        db.insert_asset_with_motion(&old_and, Some(&motion))
            .await
            .unwrap();
        let new_and = test_asset(0x32, "originals/PXL_1.jpg", "image/jpeg", 4000);
        db.supersede_asset(
            &old_and.hash,
            &new_and,
            ".ppf/supersede-staging/32.tmp",
            500,
        )
        .await
        .unwrap();
        assert_eq!(
            db.get_asset_motion(&new_and.hash).await.unwrap(),
            Some(motion)
        );
    }
}
