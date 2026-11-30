// 桌面首页 L1 阻断状态裁决（在场时接管英雄标题并隐藏计数；胶囊文案需在侧栏 151px 内单行显示）。

import { STOPPED_OUTSIDE } from "../serviceState.js";

/**
 * @param {string} serviceState 壳的服务状态（running / starting / stopped / unreachable / not_configured）
 * @param {object|null} status 后台 `status` 应答
 * @param {string|null} [reason] 壳给的状态原因（`stopped outside` = 外部正常停止）
 * @returns {{ id: string, tone: "act" | "waiting" | "idle", headlineKey: string, pillKey: string } | null}
 */
export function homeBlocker(serviceState, status, reason) {
  if (serviceState === "starting") {
    return { id: "service_starting", tone: "waiting", headlineKey: "ui.blocked_service_starting", pillKey: "ui.blocked_service_starting_pill" };
  }
  // 外部正常停服务属于用户主动意图，用中性色（idle）而非告警红。
  if (serviceState === "stopped" && reason === STOPPED_OUTSIDE) {
    return { id: "service_stopped_outside", tone: "idle", headlineKey: "ui.blocked_service_stopped_outside", pillKey: "ui.blocked_service_down_pill" };
  }
  if (serviceState !== "running") {
    return { id: "service_down", tone: "act", headlineKey: "ui.blocked_service_down", pillKey: "ui.blocked_service_down_pill" };
  }
  if (status?.relocating) {
    return { id: "relocating", tone: "waiting", headlineKey: "ui.blocked_relocating", pillKey: "ui.blocked_relocating_pill" };
  }
  if (status?.library_missing) {
    return { id: "library_missing", tone: "act", headlineKey: "ui.blocked_library_missing", pillKey: "ui.blocked_library_missing_pill" };
  }
  return null;
}
