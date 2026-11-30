// 仅针对库内删除（asset.removed_external）提醒从源头删除；add/move 不警告以免噪音麻木。

/** 警告的时间窗（24 小时），避免历史删除记录每次打开都反复提示。 */
export const EXTERNAL_DELETE_WINDOW_MS = 24 * 60 * 60 * 1000;

/**
 * 审计事件流 → 该不该出警告。
 *
 * @param events 审计行（`audit.list` 的 `{ kind, ts }`，ts = unix ms）
 * @param nowMs 现在（unix ms）
 * @param opts.windowMs 时间窗（默认 [EXTERNAL_DELETE_WINDOW_MS]）
 * @param opts.dismissedAt 用户点过「知道了」的时刻，仅压住该时刻及之前的记录
 * @returns `{ count, latestAt }`，无可警告的删除时返回 `null`
 */
export function externalDeleteNotice(events, nowMs, opts = {}) {
  const windowMs = opts.windowMs ?? EXTERNAL_DELETE_WINDOW_MS;
  const dismissedAt = opts.dismissedAt ?? 0;
  let count = 0;
  let latestAt = 0;
  for (const e of events ?? []) {
    if (!e || e.kind !== "asset.removed_external") continue;
    const ts = Number(e.ts);
    if (!Number.isFinite(ts)) continue;
    if (nowMs - ts > windowMs) continue;
    if (ts <= dismissedAt) continue;
    count += 1;
    if (ts > latestAt) latestAt = ts;
  }
  return count > 0 ? { count, latestAt } : null;
}
