// 「重启后台服务」结果文案：更新场景要求版本变化，失联恢复场景只要答上即算成功。

/**
 * @param {{changed?: boolean, still_starting?: boolean, old_version?: string|null, new_version?: string|null}} r
 * @param {"update" | "recover"} purpose
 * @returns {{ key: string, params?: object, tone: "success" | "warning" }}
 */
export function restartOutcomeMessage(r, purpose) {
  if (r?.still_starting) return { key: "ui.restart_service_still_starting", tone: "warning" };
  if (purpose === "recover") return { key: "ui.restart_service_recovered", tone: "success" };
  if (r?.changed) {
    return r.old_version
      ? { key: "ui.restart_service_ok", params: { from: r.old_version, to: r.new_version }, tone: "success" }
      : { key: "ui.restart_service_started", params: { version: r.new_version }, tone: "success" };
  }
  return { key: "ui.restart_service_no_change", params: { version: r?.new_version ?? "?" }, tone: "warning" };
}
