// 照片墙窗口对账（纯函数，无 DOM/IPC 依赖）：重取当前前缀窗口并按 hash 三向合并，
// 原地保持未变条目引用以避免 Svelte keyed each 销毁 DOM 重拉缩略图。
import { normalizeMotionClip } from "./lib/mediaMeta.js";

/** 墙的排序键比较（与 daemon 的 ORDER BY 同源，否则插入位置会错）。 */
export function comparePhotoOrder(a, b) {
  const ta = a.taken_at ?? 0;
  const tb = b.taken_at ?? 0;
  if (ta !== tb) return tb - ta;
  return a.hash < b.hash ? -1 : a.hash > b.hash ? 1 : 0;
}

/**
 * 三向合并：仅当 reachedEnd 或排序键落在 fresh 闭区间内才移除缺失项（防误删被新照片挤出窗口的条目）；
 * 字段未变时保留原对象引用，避免子组件 $effect 重跑。
 *
 * @param held      墙上现有条目（按排序键降序）
 * @param fresh     本次重取到的条目（同序，覆盖 held 的前缀窗口）
 * @param reachedEnd 本次重取是否走到了库的末尾
 * @returns {{items: Array, added: number, updated: number, removed: number}}
 */
export function reconcilePhotoWall(held, fresh, reachedEnd) {
  const freshByHash = new Map(fresh.map((it) => [it.hash, it]));
  const covered = coveredRange(fresh);

  const items = [];
  let updated = 0;
  let removed = 0;

  for (const cur of held) {
    const next = freshByHash.get(cur.hash);
    if (next) {
      if (samePhoto(cur, next)) {
        items.push(cur); // 保持同一引用以免重建 DOM 与缩略图
      } else {
        items.push(next);
        updated += 1;
      }
      continue;
    }
    if (reachedEnd || inRange(cur, covered)) {
      removed += 1;
      continue;
    }
    items.push(cur);
  }

  // 新到达的按排序键插入（补录老照片 taken_at 可能靠后）。
  const heldHashes = new Set(held.map((p) => p.hash));
  let added = 0;
  for (const it of fresh) {
    if (heldHashes.has(it.hash)) continue;
    insertSorted(items, it);
    added += 1;
  }

  return { items, added, updated, removed };
}

/** 本次重取覆盖的排序键闭区间（空则为 null）。 */
function coveredRange(fresh) {
  if (fresh.length === 0) return null;
  return { first: fresh[0], last: fresh[fresh.length - 1] };
}

function inRange(item, range) {
  if (!range) return false;
  return (
    comparePhotoOrder(range.first, item) <= 0 && comparePhotoOrder(item, range.last) <= 0
  );
}

/** 展示相关的字段全比一遍。漏一个字段 = 那个字段的变化永远刷不出来。 */
function samePhoto(a, b) {
  return (
    a.taken_at === b.taken_at &&
    a.media_type === b.media_type &&
    a.width === b.width &&
    a.height === b.height &&
    a.bytes === b.bytes &&
    a.src_device === b.src_device &&
    a.duration_ms === b.duration_ms &&
    a.thumbhash === b.thumbhash &&
    a.source_count === b.source_count &&
    sameMotionClip(a.motion_clip, b.motion_clip)
  );
}

function sameMotionClip(a, b) {
  const ca = normalizeMotionClip(a);
  const cb = normalizeMotionClip(b);
  if (!ca && !cb) return true;
  if (!ca || !cb) return false;
  return (
    ca.blob_hash === cb.blob_hash &&
    ca.offset === cb.offset &&
    ca.length === cb.length &&
    ca.kind === cb.kind
  );
}

export function insertSorted(arr, item) {
  let lo = 0;
  let hi = arr.length;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1;
    if (comparePhotoOrder(arr[mid], item) <= 0) lo = mid + 1;
    else hi = mid;
  }
  arr.splice(lo, 0, item);
  return arr;
}
