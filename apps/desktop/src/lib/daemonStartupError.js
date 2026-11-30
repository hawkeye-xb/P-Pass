import { hasKey } from "./i18n.js";

/**
 * 读取 daemon 启动失败原因 key；原始 stderr 仅写 console，不暴露到界面。
 *
 * @param {{key?: string|null, detail?: string}|null} failure
 * @returns {string|null} 已登记的原因 key；没有就 null（调用方用兜底文案）
 */
export function startupFailureKey(failure) {
  const detail = String(failure?.detail || "").trim();
  if (detail) console.warn("[daemon startup] stderr:", detail);
  return failure?.key && hasKey(failure.key) ? failure.key : null;
}
