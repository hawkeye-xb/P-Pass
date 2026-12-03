-- 0.13 M2.5 FlowGrant 伴随配对元数据持久化（#2264，方案 docs/decisions/2026-12-03-m25-video-streaming-and-motion-photos.md §3）。
-- 在 flow_delivery 表追加可选配对元数据列，保证 daemon 重启后通过 resume_request(&grant) 仍能无损还原 companion 配对关系，
-- 不依赖文件名词干匹配。

ALTER TABLE flow_delivery ADD COLUMN pair_group_id TEXT;
ALTER TABLE flow_delivery ADD COLUMN pair_role TEXT;
ALTER TABLE flow_delivery ADD COLUMN pair_kind TEXT;
ALTER TABLE flow_delivery ADD COLUMN pair_primary_hash TEXT;
