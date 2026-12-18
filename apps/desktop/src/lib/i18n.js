// 桌面端统一文案入口：合并跨端字典与桌面字典，会话内单语言并同步托盘菜单。
import sharedEn from "../../../../assets/i18n/en.json";
import sharedZh from "../../../../assets/i18n/zh.json";
import desktopEn from "../i18n/en.json";
import desktopZh from "../i18n/zh.json";

const DICTS = { en: { ...sharedEn, ...desktopEn }, zh: { ...sharedZh, ...desktopZh } };

/** "zh*" → zh，其余（含空串/缺失）→ en，与平台层默认语言口径一致。 */
export function localeFor(lang) {
  if (!lang) return "en";
  return String(lang).toLowerCase().startsWith("zh") ? "zh" : "en";
}

// 界面语言偏好存在 localStorage，不写入 daemon 的 config.toml（后者仅放库配置）。
export const LANG_PREF_KEY = "ppass.ui_language";
export const LANG_PREFS = ["system", "zh", "en"];

function systemLang() {
  return typeof navigator !== "undefined" ? navigator.language : "";
}

/** Only "zh" / "en" are real choices; missing, garbage or "system" → "system". */
export function normalizePref(v) {
  return v === "zh" || v === "en" ? v : "system";
}

/** Saved choice; storage missing or throwing (private mode) → "system". */
export function readLangPref(storage = globalThis.localStorage) {
  try {
    return normalizePref(storage?.getItem(LANG_PREF_KEY));
  } catch {
    return "system";
  }
}

/** The locale a preference resolves to right now. */
export function localeForPref(pref) {
  const p = normalizePref(pref);
  return p === "system" ? localeFor(systemLang()) : p;
}

function syncDocumentLang(locale) {
  if (typeof document !== "undefined" && document?.documentElement) {
    document.documentElement.lang = locale === "zh" ? "zh-CN" : "en";
  }
}

let current = localeForPref(readLangPref());
syncDocumentLang(current);

/** Force a locale (tests, and applyLangPref below). */
export function setLocale(lang) {
  current = localeFor(lang);
  syncDocumentLang(current);
}

/**
 * 切换界面语言：先落盘（失败则抛错不重载），再尽力同步托盘语言并重载以刷新所有 t()。
 */
export async function applyLangPref(pref, { storage = globalThis.localStorage, invoke, reload }) {
  const p = normalizePref(pref);
  if (p === "system") storage.removeItem(LANG_PREF_KEY);
  else storage.setItem(LANG_PREF_KEY, p);
  setLocale(localeForPref(p));
  await Promise.resolve(invoke("set_tray_locale", { lang: getLocale() })).catch(() => {});
  reload();
}

export function getLocale() {
  return current;
}

export function t(key, vars = {}) {
  let s = DICTS[current][key] ?? key;
  for (const [k, v] of Object.entries(vars)) s = s.replaceAll(`{${k}}`, String(v));
  return s;
}

/** Is `key` a registered dictionary key? */
export function hasKey(key) {
  return typeof key === "string" && Object.prototype.hasOwnProperty.call(DICTS[current], key);
}

/**
 * 报错渲染：正文取最内层已登记 key（排除兜底 `ui.err_generic`），找不到则用 wrapperKey；
 * 原始内容（OS 原文、stderr、JS 异常）仅写 console，不暴露到界面。
 *
 * @param {unknown} e
 * @param {string} [wrapperKey] 内层不是已登记 key 时显示的包装句
 * @returns {{ key: string, text: string, code: string }}
 */
export function errMessage(e, wrapperKey) {
  const inner = innermostKeyed(e);
  if (inner) {
    if (inner.key !== e) console.warn("[err]", inner.key, "raw:", e);
    return { key: inner.key, text: t(inner.key, renderVars(inner.params)), code: errCode(inner.key) };
  }
  console.warn("[err] shown as", wrapperKey || "ui.err_generic", "raw:", e);
  const key = wrapperKey && hasKey(wrapperKey) ? wrapperKey : "ui.err_generic";
  return { key, text: t(key), code: errCode(key) };
}

/** 错误代码：key 去掉 `ui.err_` / `err.` / `ui.` 前缀（`ui.err_generic` → `generic`）。 */
export function errCode(key) {
  return String(key).replace(/^(ui\.err_|err\.|ui\.)/, "");
}

/** 「错误代码：…」那行小字。 */
export function errCodeLine(msg) {
  return t("ui.err_code", { code: msg.code });
}

/** 只要正文的地方（例如另一句话里的 `{err}`）。 */
export function errText(e) {
  return errMessage(e).text;
}

/** 窗口与后台服务通信失败类错误，toast 提供「重启后台服务」操作。 */
const SERVICE_LINK_ERROR_KEYS = new Set([
  "ui.err_socket_name",
  "ui.err_connect",
  "ui.err_send",
  "ui.err_read_response",
  "ui.err_daemon_unresponsive",
  "ui.err_ipc_thread_spawn",
  "ui.err_ipc_thread_exit",
  "ui.err_not_json",
]);

/** 报错 toast 要不要带「重启后台服务」按钮：按正文所用 key（`errMessage().key`）判断。 */
export function offersServiceRestart(key) {
  return SERVICE_LINK_ERROR_KEYS.has(key);
}

/** keyed 错误的 key（`{"key": "ui.err_…"}` 或其 JSON 串）；不是就 null。 */
export function errKey(e) {
  return asKeyed(e)?.key ?? null;
}

/** 嵌套里最内层的已登记 keyed 错误（`ui.err_generic` 不算）；没有就 null。 */
function innermostKeyed(e) {
  const keyed = asKeyed(e);
  if (keyed) {
    for (const v of Object.values(keyed.params || {})) {
      const deeper = innermostKeyed(v);
      if (deeper) return deeper;
    }
    return isShownKey(keyed.key) ? keyed : null;
  }
  return typeof e === "string" && isShownKey(e) ? { key: e, params: {} } : null;
}

function isShownKey(key) {
  return hasKey(key) && key !== "ui.err_generic";
}

function renderVars(params) {
  const vars = {};
  for (const [k, v] of Object.entries(params || {})) {
    const nested = asKeyed(v);
    vars[k] = nested && hasKey(nested.key) ? t(nested.key, renderVars(nested.params)) : String(v);
  }
  return vars;
}

function asKeyed(e) {
  if (e && typeof e === "object" && typeof e.key === "string") return e;
  if (typeof e === "string" && e.startsWith("{")) {
    try {
      const v = JSON.parse(e);
      if (v && typeof v.key === "string") return v;
    } catch {
    }
  }
  return null;
}
