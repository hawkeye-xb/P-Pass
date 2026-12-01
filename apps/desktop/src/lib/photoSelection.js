// 照片网格与相册详情共用多选状态纯函数（支持单点切换、Shift 连续区间选与列表同步裁剪）。

/**
 * 切换单个 hash 的选中态，返回新 Set。
 *
 * @param {ReadonlySet<string>} selected
 * @param {string} hash
 * @returns {Set<string>}
 */
export function toggleSelection(selected, hash) {
  const next = new Set(selected);
  if (next.has(hash)) next.delete(hash);
  else next.add(hash);
  return next;
}

/**
 * 应用 Shift 连续区间选：当 anchor 与 target 均在有序列表中时，选中闭区间内全部条目；
 * 否则退化为普通单点切换。
 *
 * @param {ReadonlySet<string>} selected
 * @param {readonly string[]} orderedHashes
 * @param {string | null | undefined} anchorHash
 * @param {string} targetHash
 * @returns {Set<string>}
 */
export function applyRangeSelection(selected, orderedHashes, anchorHash, targetHash) {
  if (!anchorHash) return toggleSelection(selected, targetHash);
  const start = orderedHashes.indexOf(anchorHash);
  const end = orderedHashes.indexOf(targetHash);
  if (start < 0 || end < 0) return toggleSelection(selected, targetHash);
  const next = new Set(selected);
  const lo = Math.min(start, end);
  const hi = Math.max(start, end);
  for (let i = lo; i <= hi; i += 1) {
    next.add(orderedHashes[i]);
  }
  return next;
}

/**
 * 列表刷新或移除后，仅保留仍在当前列表中的选中项。
 *
 * @param {ReadonlySet<string>} selected
 * @param {readonly string[]} visibleHashes
 * @returns {Set<string>}
 */
export function pruneSelection(selected, visibleHashes) {
  if (selected.size === 0) return new Set();
  const visible = new Set(visibleHashes);
  const next = new Set();
  for (const h of selected) {
    if (visible.has(h)) next.add(h);
  }
  return next;
}
