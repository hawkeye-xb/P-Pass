// 桌面前端服务时序常量（供 businessRulesTable.test.js 与文档 §12 表比对）。

/** 前端自愈（self_heal_daemon）两次尝试之间的冷却（§8.3）。 */
export const SELF_HEAL_COOLDOWN_MS = 30000;

/** 兜底刷新周期：事件之外每隔这么久对一次 status（§6.6）。 */
export const FALLBACK_REFRESH_MS = 60000;
