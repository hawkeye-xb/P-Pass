-- 0.13 M2.5 统一动态照片底座迁移（#2264，方案 docs/decisions/2026-12-03-m25-video-streaming-and-motion-photos.md §3）。
-- 为 asset 表追加单文件内嵌动态照片的可选字节区间与类型列（1x 占盘，绝不拆出第二份 MP4），
-- 不改动 M1 已有列与 asset_pair 配对语义。

ALTER TABLE asset ADD COLUMN motion_offset INTEGER;
ALTER TABLE asset ADD COLUMN motion_bytes INTEGER;
ALTER TABLE asset ADD COLUMN motion_kind TEXT;
