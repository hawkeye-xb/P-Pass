-- 旧行没有来源提示，由读取方按 source 推导；0 表示沿用 EXIF / 文件时间回退。
ALTER TABLE flow_delivery ADD COLUMN source_kind TEXT;
ALTER TABLE flow_delivery ADD COLUMN source_album TEXT;
ALTER TABLE flow_delivery ADD COLUMN capture_at_ms INTEGER NOT NULL DEFAULT 0;
