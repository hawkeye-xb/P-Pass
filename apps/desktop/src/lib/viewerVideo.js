// 视频查看器加载编排：asset 协议只传 hash（后端按记录解析并只授权单文件），
// 失败时回退 thumb.get 缩略图，全程通过 isCancelled 防止旧请求覆盖。

/**
 * 视频查看器的加载结果分派。
 *
 * @param {{invoke: Function, call: Function, convertFileSrc: Function,
 *          isCancelled: () => boolean}} deps
 * @param {{hash: string, size?: number}} asset
 * @returns {Promise<
 *   | {kind: "video", src: string, path: string}
 *   | {kind: "thumb", src: string}
 *   | {kind: "failed"}
 *   | {kind: "cancelled"}>}
 */
export async function loadVideoViewer(deps, { hash, size = 1024 }) {
  const { invoke, call, convertFileSrc, isCancelled } = deps;
  try {
    // 安全边界：后端只收 hash 并授权单个文件，不接受任意路径。
    const canon = await invoke("allow_media_scope", { hash });
    if (isCancelled()) return { kind: "cancelled" };
    return { kind: "video", src: convertFileSrc(canon), path: canon };
  } catch (_) {
    return loadVideoThumbnail(deps, { hash, size });
  }
}

/**
 * 视频播放里的缩略图兜底（`<video>` onerror / asset 协议失败共用）。
 *
 * @param {{call: Function, isCancelled: () => boolean}} deps
 * @param {{hash: string, size?: number}} asset
 */
export async function loadVideoThumbnail(deps, { hash, size = 1024 }) {
  const { call, isCancelled } = deps;
  try {
    const t = await call("thumb.get", { hash, size });
    if (isCancelled()) return { kind: "cancelled" };
    return { kind: "thumb", src: `data:image/jpeg;base64,${t.jpeg_base64}` };
  } catch (_) {
    if (isCancelled()) return { kind: "cancelled" };
    return { kind: "failed" };
  }
}

/**
 * `<video>` onerror 代际守卫：用不可变 token（gen + hash）校验，
 * 避免关闭重开同 hash 或迟到错误覆盖当前 viewer。
 *
 * @param {{
 *   token: {gen: number, hash: string},
 *   isActive: () => boolean,
 *   loadThumb: (hash: string) => Promise<
 *     {kind: "thumb", src: string} | {kind: "failed"} | {kind: "cancelled"}
 *   >,
 * }} deps
 * @returns {Promise<
 *   "ignored" | {kind: "applied", result:
 *     {kind: "thumb", src: string} | {kind: "failed"} | {kind: "cancelled"}
 *   }
 * >}
 */
export async function handleVideoError({ token, isActive, loadThumb }) {
  if (!token || !isActive()) return "ignored";
  const r = await loadThumb(token.hash);
  if (!isActive()) return "ignored";
  return { kind: "applied", result: r };
}

/**
 * `<video>` onloadedmetadata 无画面检测：WebView 缺少视频解码器（如无 HEVC 扩展）时
 * 不触发 `onerror` 而呈现 `0×0` 黑框，此时回退展示高清缩略图。
 *
 * @param {{
 *   token: {gen: number, hash: string},
 *   videoWidth: number,
 *   videoHeight: number,
 *   isActive: () => boolean,
 *   loadThumb: (hash: string) => Promise<
 *     {kind: "thumb", src: string} | {kind: "failed"} | {kind: "cancelled"}
 *   >,
 * }} deps
 */
export async function handleVideoLoadedMetadata({
  token,
  videoWidth,
  videoHeight,
  isActive,
  loadThumb,
}) {
  if (videoWidth > 0 && videoHeight > 0) return "ignored";
  return handleVideoError({ token, isActive, loadThumb });
}

/**
 * 将视频当前播放进度或总时长（秒）格式化为 `m:ss` 或 `h:mm:ss`。
 * 非有限数或非正数统一归零为 `0:00`，供底部播控条实时时间展示。
 *
 * @param {number | null | undefined} seconds
 * @returns {string}
 */
export function formatPlaybackTime(seconds) {
  if (typeof seconds !== "number" || !Number.isFinite(seconds) || seconds <= 0) {
    return "0:00";
  }
  const total = Math.floor(seconds);
  const hours = Math.floor(total / 3600);
  const minutes = Math.floor((total % 3600) / 60);
  const secs = total % 60;
  const ss = String(secs).padStart(2, "0");
  if (hours > 0) {
    return `${hours}:${String(minutes).padStart(2, "0")}:${ss}`;
  }
  return `${minutes}:${ss}`;
}

/**
 * 将拖动目标时间（秒）限制在 `[0, duration]` 合法区间内。
 *
 * @param {number | null | undefined} seconds
 * @param {number | null | undefined} duration
 * @returns {number}
 */
export function clampSeekTime(seconds, duration) {
  const dur =
    typeof duration === "number" && Number.isFinite(duration) && duration > 0
      ? duration
      : 0;
  const target = typeof seconds === "number" && Number.isFinite(seconds) ? seconds : 0;
  return Math.max(0, Math.min(dur, target));
}

/**
 * 将音量值规范到 `[0, 1]` 并保留两位小数，防止非法值写入 `<video>.volume`。
 *
 * @param {number | null | undefined} value
 * @returns {number}
 */
export function normalizeVolume(value) {
  const v = typeof value === "number" && Number.isFinite(value) ? value : 1;
  return Math.max(0, Math.min(1, Math.round(v * 100) / 100));
}