/**
 * 判断服务是否刚从离线恢复（仅 `false -> true` 算恢复，初次探活 `null -> true` 不算以免重复拉取）。
 * @param {boolean | null} prev  上一次探活结果；null = 本进程还没探过
 * @param {boolean} reachable     这一次探活是否可达
 * @returns {boolean} 是否应当把依赖服务的视图重新拉一遍
 */
export function serviceCameBack(prev, reachable) {
  return prev === false && reachable === true;
}
