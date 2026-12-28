-- SQLite 不能原地扩展 state CHECK；保留 0018 以前的每个字段与配对级联。
CREATE TABLE flow_delivery_new (
  pairing_id        TEXT NOT NULL REFERENCES pairing(id) ON DELETE CASCADE,
  queue_sequence    INTEGER NOT NULL,
  lease_token       TEXT NOT NULL,
  content_hash      BLOB NOT NULL,
  file_name         TEXT NOT NULL,
  media_type        TEXT NOT NULL,
  provider          TEXT NOT NULL,
  state             TEXT NOT NULL CHECK (state IN ('active', 'cancelled', 'completed', 'failed')),
  receipt_id        TEXT,
  last_resumed_ms   INTEGER NOT NULL DEFAULT 0,
  source            TEXT NOT NULL DEFAULT 'auto',
  pair_group_id     TEXT,
  pair_role         TEXT,
  pair_kind         TEXT,
  pair_primary_hash TEXT,
  failure_reason    TEXT,
  failure_class     TEXT CHECK (failure_class IN ('permanent', 'transient')),
  retry_after_ms    INTEGER CHECK (retry_after_ms >= 0),
  PRIMARY KEY (pairing_id, queue_sequence),
  CHECK ((state = 'failed' AND receipt_id IS NULL AND failure_reason IS NOT NULL AND failure_class IS NOT NULL)
      OR (state <> 'failed' AND failure_reason IS NULL AND failure_class IS NULL AND retry_after_ms IS NULL))
);
INSERT INTO flow_delivery_new (
  pairing_id, queue_sequence, lease_token, content_hash, file_name, media_type,
  provider, state, receipt_id, last_resumed_ms, source, pair_group_id, pair_role, pair_kind, pair_primary_hash
) SELECT pairing_id, queue_sequence, lease_token, content_hash, file_name, media_type,
  provider, state, receipt_id, last_resumed_ms, source, pair_group_id, pair_role, pair_kind, pair_primary_hash
FROM flow_delivery;
DROP TABLE flow_delivery;
ALTER TABLE flow_delivery_new RENAME TO flow_delivery;

-- 每个失败尝试仅保留查询所需的元数据，删除交付行/解除配对时一并清理。
CREATE TABLE flow_failure (
  pairing_id     TEXT NOT NULL,
  queue_sequence INTEGER NOT NULL,
  lease_token    TEXT NOT NULL,
  failure_reason TEXT NOT NULL,
  failure_class  TEXT NOT NULL CHECK (failure_class IN ('permanent', 'transient')),
  retry_after_ms INTEGER CHECK (retry_after_ms >= 0),
  PRIMARY KEY (pairing_id, queue_sequence, lease_token),
  FOREIGN KEY (pairing_id, queue_sequence) REFERENCES flow_delivery ON DELETE CASCADE
) WITHOUT ROWID;

-- 与单条 CAS / 启动批量收敛同一条语句提交，写历史失败则整条回滚。
CREATE TRIGGER flow_remember_failure AFTER UPDATE OF state ON flow_delivery
WHEN NEW.state = 'failed'
BEGIN
  INSERT INTO flow_failure VALUES (NEW.pairing_id, NEW.queue_sequence, NEW.lease_token,
    NEW.failure_reason, NEW.failure_class, NEW.retry_after_ms);
END;

-- 同一失败尝试不能通过重提、重绑旧回执或损坏重开变回 active/completed。
CREATE TRIGGER flow_reject_failed_lease BEFORE UPDATE OF lease_token ON flow_delivery
WHEN EXISTS (SELECT 1 FROM flow_failure WHERE pairing_id = NEW.pairing_id
  AND queue_sequence = NEW.queue_sequence AND lease_token = NEW.lease_token)
BEGIN
  SELECT RAISE(IGNORE);
END;
