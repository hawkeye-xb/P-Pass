// 15 天未上报在线的配对设备提示判定（独立于 5 天离线/备份哨兵，纯函数）。

const STALE_HINT_MS = 15 * 24 * 3600 * 1000;

/**
 * last_seen 距今是否严格超过 15 天（缺失/非正值返回 false）。
 */
export function staleHint(lastSeen, nowMs = Date.now()) {
  if (typeof lastSeen !== "number" || !Number.isFinite(lastSeen) || lastSeen <= 0) return false;
  return nowMs - lastSeen > STALE_HINT_MS;
}
