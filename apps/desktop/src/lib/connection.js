// devices.list[].connection / presence → 设备行 sub 文案与状态点色（纯函数，无 DOM/Tauri 依赖）。

import { t } from "./i18n.js";

/**
 * 传输中的连接路径提示；null 时退回常规 presence 展示。
 */
export function flowConnectionText(flowConnection) {
  switch (flowConnection) {
    case "direct":
      return { sub: t("ui.flow_direct"), dot: "safe" };
    case "relay":
      return { sub: t("ui.flow_relay"), dot: "wait" };
    case "unknown":
      return { sub: t("ui.flow_unknown"), dot: "wait" };
    default:
      return null;
  }
}

/**
 * presence 三档（online / recent / offline）→ 设备行副文案与点色。
 * @param {string} presence
 * @param {string} connection devices.list[].connection 四态
 * @param {string|null} relativeText relativeTime 输出（recent 用）
 * @param {string|null} humanText humanTime 输出（offline 用）
 */
export function presenceText(presence, connection, relativeText = null, humanText = null) {
  switch (presence) {
    case "online":
      if (connection === "direct") return { sub: t("ui.conn_direct"), dot: "safe" };
      if (connection === "relay") return { sub: t("ui.conn_relay"), dot: "wait" };
      return { sub: t("ui.presence_online"), dot: "safe" };
    case "recent":
      return { sub: relativeText ? t("ui.presence_recent", { time: relativeText }) : t("ui.presence_just_now"), dot: "idle" };
    case "offline":
    default:
      return {
        sub: humanText ? t("ui.conn_offline_since", { time: humanText }) : t("ui.presence_waiting"),
        dot: "idle",
      };
  }
}
