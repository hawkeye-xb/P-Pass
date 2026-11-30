// 手机主动断开保留设备档案与名称并标「已断开」（纯函数，无 DOM/Tauri 依赖）。

import { t } from "./i18n.js";

/**
 * 已断开设备的行文案（不复用 presenceText，因断开是授权终止而非连接状态）。
 *
 * @param {string|null} disconnectedAtText 已人性化的断开时刻（humanTime 输出）
 * @param {string|null} departedBy devices.list 的 `departed_by`；`"identity"` 表示电脑更换了身份
 */
export function disconnectedRow(disconnectedAtText = null, departedBy = null) {
  return {
    alert: false,
    dot: "idle",
    sub: disconnectedAtText ? t("ui.disconnected_at", { time: disconnectedAtText }) : t("ui.disconnected"),
    right: departedBy === "identity" ? t("ui.disconnected_identity_hint") : t("ui.disconnected_hint"),
  };
}
