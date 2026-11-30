// 桌面前端平台界面能力读取：由 Rust 侧 `platform_ux` 命令下发，字段缺失或未知一律报错。
import { invoke } from "@tauri-apps/api/core";

let pending = null;

/**
 * 平台界面能力（进程内只问一次；失败了下次再问）。
 * @returns {Promise<{close_to_tray_hint: boolean, overlay_titlebar: boolean, sleep_owner: "user" | "daemon" | null}>}
 */
export function loadPlatformUx() {
  if (!pending) {
    pending = Promise.resolve(invoke("platform_ux")).catch((e) => {
      pending = null;
      throw e;
    });
  }
  return pending;
}

function unsupported(ux, what) {
  throw new Error(`platformUx.${what}: unsupported platform capabilities ${JSON.stringify(ux)}`);
}

function flag(ux, key, what) {
  const v = ux?.[key];
  return typeof v === "boolean" ? v : unsupported(ux, what);
}

/**
 * 按睡眠责任方选择向导视图（无桌面向导的平台给 null 并报错）。
 * @returns {"user-sleep" | "daemon-sleep"}
 */
export function wizardVariant(ux) {
  switch (ux?.sleep_owner) {
    case "user":
      return "user-sleep";
    case "daemon":
      return "daemon-sleep";
    default:
      return unsupported(ux, "wizardVariant");
  }
}

/** 关窗（藏到托盘）时要不要提示一次「还在后台运行」。 */
export function closeToTrayHint(ux) {
  return flag(ux, "close_to_tray_hint", "closeToTrayHint");
}

/** 标题栏是否为透明 Overlay（需要前端自己放拖拽命中区）。 */
export function usesOverlayTitlebar(ux) {
  return flag(ux, "overlay_titlebar", "usesOverlayTitlebar");
}
