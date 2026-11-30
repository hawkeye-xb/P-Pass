// 配对请求弹窗视图模型：以 node_id + requested_at 区分每次申请，
// 保持 busy/failed 阶段不随队列先清空而消失（daemon confirm 返回前会先撤队列）。

/** 一次申请的 id。 */
export function requestId(item) {
  return `${item?.node_id ?? item?.name ?? ""}:${item?.requested_at ?? ""}`;
}

/**
 * 用 daemon 的最新队列对齐弹窗里的块。
 * @returns {{ rows: Array<{id: string, item: object, phase: string}>, added: string[] }}
 */
export function syncRequests(rows, pendingList) {
  const pending = Array.isArray(pendingList) ? pendingList : [];
  const byId = new Map(rows.map((r) => [r.id, r]));
  const live = new Set();
  const added = [];
  const next = [];
  for (const item of pending) {
    const id = requestId(item);
    live.add(id);
    const old = byId.get(id);
    if (old) next.push({ ...old, item });
    else {
      next.push({ id, item, phase: "input" });
      added.push(id);
    }
  }
  // 队列里没了的：等结果的、已作废待确认的留下，其余随之消失。
  for (const r of rows) {
    if (!live.has(r.id) && (r.phase === "busy" || r.phase === "failed")) next.push(r);
  }
  return { rows: next, added };
}

export function setPhase(rows, id, phase) {
  return rows.map((r) => (r.id === id ? { ...r, phase } : r));
}

export function removeRequest(rows, id) {
  return rows.filter((r) => r.id !== id);
}
