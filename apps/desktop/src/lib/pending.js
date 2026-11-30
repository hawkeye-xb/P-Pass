// 配对请求弹窗纯函数（无 DOM/Tauri 依赖）：按 node_id 识别已知设备重连并沿用桌面改名。

import { t } from "./i18n.js";

/** 这条 pending 是老设备重连吗。 */
export function isKnownDevice(item) {
  return Boolean(item?.known);
}

/**
 * 审批弹窗的标题：单台直接点名，多台只报数量。
 * @param {Array<object>} pendingList pairing.pending 的全量列表
 */
export function pendingDialogText(pendingList) {
  const list = Array.isArray(pendingList) ? pendingList : [];
  if (list.length > 1) {
    return { title: t("ui.pending_many_title", { n: list.length }) };
  }
  const only = list[0];
  if (!only) return { title: "" };
  return {
    title: t(isKnownDevice(only) ? "ui.pending_known_title" : "ui.pending_one_title", { name: only.name }),
  };
}

/**
 * 单行副文案：已知设备展示首次配对时间与照片数，新设备返回 null。
 * @param {object} item pairing.pending 的一行
 * @param {string|null} pairedAtText 已人性化的首次配对时刻（humanTime 输出）
 */
export function pendingSubText(item, pairedAtText = null) {
  if (!isKnownDevice(item)) return null;
  const parts = [];
  if (pairedAtText) parts.push(t("ui.pending_sub_paired_at", { time: pairedAtText }));
  const n = Number(item?.photo_count ?? 0);
  if (n > 0) parts.push(t("ui.pending_sub_photos", { n }));
  return parts.length > 0 ? parts.join(" · ") : t("ui.pending_sub_known");
}

/** 「允许」按钮的文案键：重连用「允许重连」，新设备用「允许」。 */
export function pendingAllowKey(item) {
  return isKnownDevice(item) ? "ui.allow_reconnect" : "ui.allow";
}

/**
 * 配对结果提示中的设备名：优先取 pending 行（含桌面改名），横幅按钮无 item 时回退 confirm 回执。
 * @param {object|null|undefined} item pairing.pending 的那一行（可能没有）
 * @param {object|null|undefined} resp pairing.confirm 的回执
 * @returns {string}
 */
export function pairResultName(item, resp) {
  const fromTable = typeof item?.name === "string" ? item.name.trim() : "";
  if (fromTable) return fromTable;
  return typeof resp?.device === "string" ? resp.device.trim() : "";
}

/** 确认验证码需为恰好 6 位数字（后端只允许试一次）。 */
export function isPairCode(code) {
  return /^[0-9]{6}$/.test(String(code ?? "").trim());
}

/** 输入框过滤：只留数字，最多 6 位。 */
export function normalizePairCode(raw) {
  return String(raw ?? "").replace(/[^0-9]/g, "").slice(0, 6);
}

/** `pairing.confirm` 的结果 toast 文案与色阶。 */
export function pairConfirmToast(accept, reply, shownName) {
  if (!accept) return { key: "ui.pair_denied", params: { name: shownName }, tone: "warning" };
  if (reply?.verifying) return { key: "ui.pair_verifying", params: { name: shownName }, tone: "info" };
  return { key: "ui.pair_allowed", params: { name: shownName }, tone: "success" };
}
