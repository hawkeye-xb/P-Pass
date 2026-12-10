import { directThumbUrl } from "./thumbLoader.js";

// 按需解码超过 5 秒会先返回占位；十分钟负缓存不在本次打开时等待。
const GENERATION_WAIT_MS = 5000;

const HASH_64_HEX = /^[0-9a-f]{64}$/;

/** 构造 `ppf-thumb` scheme 下的单段 URL；返回不是本协议源时给 `null`。 */
function thumbProtocolUrl(convertFileSrc, name) {
  if (typeof convertFileSrc !== "function") return null;
  let url;
  try {
    url = convertFileSrc(name, "ppf-thumb");
  } catch (_) {
    return null;
  }
  if (typeof url !== "string") return null;
  if (
    url.startsWith("ppf-thumb://") ||
    url.startsWith("http://ppf-thumb.localhost/") ||
    url.startsWith("https://ppf-thumb.localhost/")
  ) {
    return url;
  }
  return null;
}

/**
 * 放大时优先直读的原盘字节（0 转码、0 占盘）：WebView 原生支持时直接硬解；
 * 解不开（Windows HEIC / 双端 RAW）会触发 `<img>` `onerror`，再走 {@link decodedImageUrl}。
 */
export function originalImageUrl(convertFileSrc, hash) {
  if (typeof hash !== "string" || !HASH_64_HEX.test(hash)) return null;
  return thumbProtocolUrl(convertFileSrc, `${hash}.original`);
}

/** 后端 `ppf-decoder` 内存解码后的 JPEG（只在进程 LRU 里，不落盘）。 */
export function decodedImageUrl(convertFileSrc, hash) {
  if (typeof hash !== "string" || !HASH_64_HEX.test(hash)) return null;
  return thumbProtocolUrl(convertFileSrc, `${hash}.decoded`);
}

/** `/release` 探针 URL：关闭看图器时清空后端内存 LRU。 */
export function releaseOriginalsUrl(convertFileSrc) {
  return thumbProtocolUrl(convertFileSrc, "release");
}

/**
 * 关看图器时释放后端高频占用。用 `new Image()` 发一个只读 GET 探针：
 * `img-src` 已放行 `ppf-thumb`，不占 `connect-src`，也不新增 Tauri command。
 * 返回探针元素（测试可断言），没有可用 URL 时返回 `null`。
 */
export function releaseOriginalCache(convertFileSrc) {
  const url = releaseOriginalsUrl(convertFileSrc);
  if (!url || typeof Image !== "function") return null;
  const probe = new Image();
  probe.src = url;
  return probe;
}

export function createImageViewer({ call, convertFileSrc, onChange, scheduleRetry }, hash) {
  const full = directThumbUrl(convertFileSrc, hash, 1440);
  const legacy = directThumbUrl(convertFileSrc, hash, 1024);
  let active = true;
  let frame = null;
  let cancelRetry;
  let generating = false;

  function show(kind, src) {
    frame = { kind, src };
    onChange(frame);
  }

  async function generate(mayRetry) {
    let reply;
    try {
      reply = await call("thumb.get", { hash, size: 1440 });
    } catch (_) {
      // 后台不可用时已有 1024 仍可读取。
    }
    if (!active) return;
    if (!reply?.placeholder && reply?.jpeg_base64) {
      generating = false;
      // 直读未命中时用本次生成的预览，避免重读刚失败的 URL。
      show("generated", `data:image/jpeg;base64,${reply.jpeg_base64}`);
    } else if (mayRetry && reply?.placeholder && reply.retry_after_ms > 0 &&
               reply.retry_after_ms <= GENERATION_WAIT_MS) {
      cancelRetry = scheduleRetry(reply.retry_after_ms, () => {
        if (active) return generate(false);
      });
    } else {
      generating = false;
      if (frame.kind === "loading") show("failed");
    }
  }

  return {
    load() {
      if (full) show("initial", full);
      else show("failed");
    },
    onError(failed) {
      if (!active || frame !== failed) return;
      if (frame.kind === "initial") {
        generating = true;
        if (legacy) show("legacy", legacy);
        else show("loading");
        return generate(true);
      }
      if (frame.kind === "legacy" || frame.kind === "generated") {
        show(generating ? "loading" : "failed");
      }
    },
    dispose() {
      active = false;
      cancelRetry?.();
    },
  };
}
