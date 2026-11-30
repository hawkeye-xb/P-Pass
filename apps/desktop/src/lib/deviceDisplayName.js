// 统一设备显示名口径（列表、水位卡、弹窗共用），纯函数无 DOM/Tauri 依赖。

import { t } from "./i18n.js";

/**
 * 设备在界面上显示的名字：有名字用名字，空名回退到「型号 · ID 前 4 位」或「手机 · ID 前 4 位」。
 *
 * @param {{ name?: string|null, model?: string|null, node_id?: string|null }} d devices.list 的一行
 * @returns {string}
 */
export function displayName(d) {
  const name = d?.name?.trim();
  if (name) return name;
  const id = String(d?.node_id ?? "").slice(0, 4);
  const model = d?.model?.trim();
  return model ? `${model} · ${id}` : t("ui.device_fallback_name", { id });
}
