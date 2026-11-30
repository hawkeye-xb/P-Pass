// 设备计数文案（只读 daemon status 下发的统计数，不在前端自数列表）。

import { t } from "./i18n.js";

/** 计数后面补的「（另有 M 台已断开）」；没有已断开的就没有这句。 */
export function disconnectedClause(disconnected) {
  return disconnected > 0 ? t("ui.disconnected_count", { n: disconnected }) : "";
}

/** 没有在用设备的空状态。有已断开的要说清是几台，别和顶部计数打架。 */
export function noDevicesText(disconnected) {
  return disconnected > 0
    ? t("ui.no_devices_disconnected", { n: disconnected })
    : t("ui.no_devices");
}
