// 人性化时间与相对时间（纯函数，无 DOM/Tauri 依赖；时间戳单位为 unix 毫秒）。

import { t } from "./i18n.js";

const DAY_MS = 86_400_000;
const WEEKDAY = [
  "ui.weekday_sun",
  "ui.weekday_mon",
  "ui.weekday_tue",
  "ui.weekday_wed",
  "ui.weekday_thu",
  "ui.weekday_fri",
  "ui.weekday_sat",
];

const pad = (n) => String(n).padStart(2, "0");
const hm = (d) => `${pad(d.getHours())}:${pad(d.getMinutes())}`;
// 按本地日历日零点对齐（「昨天」指日历昨天，而非 24 小时前）
const dayStart = (d) => new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();

/**
 * unix 毫秒 → 人性化时间（缺失/非正值返回 null，避免渲染 1970-01-01）。
 */
export function humanTime(tsMs, nowMs = Date.now()) {
  if (typeof tsMs !== "number" || !Number.isFinite(tsMs) || tsMs <= 0) return null;
  if (nowMs - tsMs < 60_000) return t("ui.time_just_now"); // 含轻微时钟超前
  const d = new Date(tsMs);
  const now = new Date(nowMs);
  const dayDiff = Math.round((dayStart(now) - dayStart(d)) / DAY_MS);
  if (dayDiff <= 0) return t("ui.time_today", { time: hm(d) });
  if (dayDiff === 1) return t("ui.time_yesterday", { time: hm(d) });
  if (dayDiff < 7) return t("ui.time_weekday", { day: t(WEEKDAY[d.getDay()]), time: hm(d) });
  if (d.getFullYear() === now.getFullYear()) return `${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
}

/**
 * 相对时间（<60s 刚刚 / <60min / <24h / <30d，更早或缺失返回 null 由调用方退回日历格式）。
 */
export function relativeTime(tsMs, nowMs = Date.now()) {
  if (typeof tsMs !== "number" || !Number.isFinite(tsMs) || tsMs <= 0) return null;
  const diff = nowMs - tsMs;
  if (diff < 60_000) return t("ui.time_just_now");
  const minutes = Math.max(1, Math.floor(diff / 60_000));
  if (minutes < 60) return t("ui.time_minutes_ago", { n: minutes });
  const hours = Math.max(1, Math.floor(minutes / 60));
  if (hours < 24) return t("ui.time_hours_ago", { n: hours });
  const days = Math.max(1, Math.floor(hours / 24));
  if (days < 30) return t("ui.time_days_ago", { n: days });
  return null;
}

/** 距今整天数（向下取整，最小 0）；缺失/0/负值 → null。哨兵行文案用。 */
export function daysSince(tsMs, nowMs = Date.now()) {
  if (typeof tsMs !== "number" || !Number.isFinite(tsMs) || tsMs <= 0) return null;
  return Math.max(0, Math.floor((nowMs - tsMs) / DAY_MS));
}
