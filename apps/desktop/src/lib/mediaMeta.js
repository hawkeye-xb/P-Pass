// 纯 JS 工具：视频时长规范格式化、ThumbHash base64 解码与大图来源设备名解析。
// 无 DOM/网络副作用，全部函数可在纯 Node/Vitest 下单测。

import { thumbHashToDataURL } from "thumbhash";
import { displayName } from "./deviceDisplayName.js";

const THUMBHASH_CACHE_LIMIT = 512;
const thumbHashCache = new Map();

/**
 * 规范格式化视频时长：`m:ss`（不足 1 小时）或 `h:mm:ss`（≥ 1 小时）。
 * 缺失、非有限数或非正数返回 `null`（与 Android `formatVideoDuration` 同口径）。
 *
 * @param {number | null | undefined} durationMs
 * @returns {string | null}
 */
export function formatVideoDuration(durationMs) {
  if (typeof durationMs !== "number" || !Number.isFinite(durationMs) || durationMs <= 0) {
    return null;
  }
  const totalSeconds = Math.max(1, Math.floor(durationMs / 1000));
  const hours = Math.floor(totalSeconds / 3600);
  const minutes = Math.floor((totalSeconds % 3600) / 60);
  const seconds = totalSeconds % 60;
  const ss = String(seconds).padStart(2, "0");
  if (hours > 0) {
    const mm = String(minutes).padStart(2, "0");
    return `${hours}:${mm}:${ss}`;
  }
  return `${minutes}:${ss}`;
}

/**
 * 将后端返回的 base64 ThumbHash 解码为 data:image/png;base64,... URL。
 * 输入为空或损坏时安全返回 `null`，不抛错；内部做有界 LRU 缓存。
 *
 * @param {string | null | undefined} base64
 * @returns {string | null}
 */
export function decodeThumbHashUrl(base64) {
  if (typeof base64 !== "string") return null;
  const trimmed = base64.trim();
  if (!trimmed) return null;
  if (thumbHashCache.has(trimmed)) {
    const cached = thumbHashCache.get(trimmed);
    thumbHashCache.delete(trimmed);
    thumbHashCache.set(trimmed, cached);
    return cached;
  }
  try {
    const bytes = decodeBase64Bytes(trimmed);
    if (!bytes || bytes.length < 5) return null;
    const url = thumbHashToDataURL(bytes);
    if (thumbHashCache.size >= THUMBHASH_CACHE_LIMIT) {
      const oldest = thumbHashCache.keys().next().value;
      if (oldest !== undefined) thumbHashCache.delete(oldest);
    }
    thumbHashCache.set(trimmed, url);
    return url;
  } catch {
    return null;
  }
}

function decodeBase64Bytes(b64) {
  if (typeof globalThis.atob === "function") {
    const bin = globalThis.atob(b64);
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i += 1) {
      out[i] = bin.charCodeAt(i);
    }
    return out;
  }
  if (typeof globalThis.Buffer === "function") {
    return Uint8Array.from(globalThis.Buffer.from(b64, "base64"));
  }
  return null;
}

/**
 * 解析照片详情要展示的去重来源设备名列表。
 * 优先使用 `asset.path` 返回的完整 `sourceDevices`（多设备备份去重列表），
 * 尚未返回或为空时回退到条目自身 `src_device`。
 *
 * @param {{ src_device?: string | null } | null | undefined} item
 * @param {string[] | null | undefined} sourceDevices
 * @param {Array<{ node_id?: string | null, name?: string | null, model?: string | null }>} devices
 * @returns {string[]}
 */
export function resolveSourceDeviceNames(item, sourceDevices, devices = []) {
  const rawIds =
    Array.isArray(sourceDevices) && sourceDevices.length > 0
      ? sourceDevices
      : item?.src_device
        ? [item.src_device]
        : [];
  const byId = new Map();
  for (const d of devices ?? []) {
    if (d?.node_id) byId.set(d.node_id, d);
  }
  const seen = new Set();
  const names = [];
  for (const id of rawIds) {
    if (typeof id !== "string") continue;
    const norm = id.trim();
    if (!norm || seen.has(norm)) continue;
    seen.add(norm);
    const dev = byId.get(norm);
    names.push(displayName(dev ?? { node_id: norm }));
  }
  return names;
}

/**
 * 规范化可选动态照片元数据 `motion_clip`（`{ blob_hash, offset, length, kind }`）。
 * 缺失、非对象或字段非法时安全返回 `null`，确保非动图条目行为零变化。
 *
 * @param {unknown} raw
 * @returns {{ blob_hash: string, offset: number, length: number, kind: string } | null}
 */
export function normalizeMotionClip(raw) {
  if (!raw || typeof raw !== "object") return null;
  const blobHash = typeof raw.blob_hash === "string" ? raw.blob_hash.trim() : "";
  const offset = raw.offset;
  const length = raw.length;
  const kind = typeof raw.kind === "string" ? raw.kind.trim() : "";
  if (
    !blobHash ||
    !kind ||
    typeof offset !== "number" ||
    !Number.isFinite(offset) ||
    offset < 0 ||
    !Number.isInteger(offset) ||
    typeof length !== "number" ||
    !Number.isFinite(length) ||
    length <= 0 ||
    !Number.isInteger(length)
  ) {
    return null;
  }
  return {
    blob_hash: blobHash,
    offset,
    length,
    kind,
  };
}

/**
 * 从资产条目提取有效的 `motion_clip` 元数据；视频条目或缺失时返回 `null`。
 *
 * @param {{ media_type?: string | null, motion_clip?: unknown } | null | undefined} asset
 * @returns {{ blob_hash: string, offset: number, length: number, kind: string } | null}
 */
export function resolveMotionClip(asset) {
  if (!asset || String(asset.media_type || "").startsWith("video")) return null;
  return normalizeMotionClip(asset.motion_clip);
}
