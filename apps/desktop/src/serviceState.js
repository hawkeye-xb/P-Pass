// 后台服务状态展示与恢复动作映射：状态由 Rust 侧拥有并经 `service-state` 事件推送，
// 数据刷新结果（如 devices.list 失败）不改变服务状态。

export const SERVICE_STATES = [
  "not_configured",
  "stopped",
  "starting",
  "running",
  "unreachable",
];

export function isServiceState(value) {
  return SERVICE_STATES.includes(value);
}

/** Extract a state from a Tauri `service-state` payload, or null. */
export function serviceStateFromEvent(payload) {
  const state = payload?.state;
  return isServiceState(state) ? state : null;
}

export function isServiceRunning(state) {
  return state === "running";
}

export function isServiceRecovery(previous, next) {
  return isServiceRunning(next) && (previous === "unreachable" || previous === "stopped");
}

/**
 * 首页阻断卡的恢复动作：stopped → start（启动），unreachable → restart（重启，先杀再拉）。
 * @returns {"start" | "restart" | null}
 */
export function serviceRecoveryAction(state) {
  if (state === "stopped") return "start";
  if (state === "unreachable") return "restart";
  return null;
}

/** Stop is offered only while the service is actually there. */
export function canStopService(state) {
  return state === "running" || state === "starting";
}

/** i18n key for the sidebar pill / its title (reuses existing dictionary entries). */
export function serviceStateLabelKey(state) {
  switch (state) {
    case "running":
      return "ui.service_running_long";
    case "starting":
      return "ui.starting";
    case "stopped":
    case "unreachable":
    case "not_configured":
    default:
      return "ui.offline_banner";
  }
}

/** i18n key for the explanation under the badge. */
export function serviceStateActionKey(state) {
  return state === "stopped" ? "ui.service_stopped" : "ui.offline_action";
}

/** Rust `service_state::STOPPED_OUTSIDE`。 */
export const STOPPED_OUTSIDE = "stopped outside";

/** 数据刷新不得改变服务状态（状态仅由 Rust 连接层驱动）。 */
export function serviceStateAfterDataRefresh(state) {
  return state;
}
