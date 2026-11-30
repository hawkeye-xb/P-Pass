import { closeToTrayHint } from "./platformUx.js";

/** 存在 localStorage（非 config.toml，避免向导重写配置模板时擦除）。 */
export const TRAY_HINT_SHOWN_KEY = "ppf.trayHintShown";

/**
 * 关窗藏到托盘时是否弹窗提示（平台允许且未提示过）。
 * @param {object} ux  `platform_ux` 命令的结果（字段缺失会抛错）
 * @param {string|null} alreadyShown  localStorage 读到的值；读不到传 null
 * @returns {boolean} 要不要弹
 */
export function shouldShowTrayHint(ux, alreadyShown) {
  if (!closeToTrayHint(ux)) return false;
  return !alreadyShown;
}
