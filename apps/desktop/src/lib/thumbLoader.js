// 照片墙缩略图加载编排：直读 `ppf-thumb` 优先（失败回退 `thumb.get`），
// 占位图与瞬时 IPC 错误采用有界可见性重试（不轮询）。

const HASH_64_HEX = /^[0-9a-f]{64}$/;

/** 瞬时 IPC 错误的有限退避重试间隔（毫秒），最多 2 次。 */
export const IPC_RETRY_DELAYS_MS = Object.freeze([500, 1500]);

/**
 * 构造只读自定义协议 `ppf-thumb` 的直读 URL（跨端由 Tauri `convertFileSrc` 决定 scheme）。
 * 参数不合法或返回值不是 `ppf-thumb` 协议源时返回 `null`，调用方直接走 `thumb.get`。
 */
export function directThumbUrl(convertFileSrc, hash, size) {
  if (typeof convertFileSrc !== "function") return null;
  if (typeof hash !== "string" || !HASH_64_HEX.test(hash)) return null;
  if (size !== 256 && size !== 1024 && size !== 1440) return null;
  let url;
  try {
    url = convertFileSrc(`${hash}.${size}.jpg`, "ppf-thumb");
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

export function createThumbLoader(deps, params) {
  const { call, directUrl, schedule, whenVisible, onSrc, onFailed } = deps;
  let retried = false;
  let disposed = false;
  let cancelPending = null;
  let lastFailed = false;
  let cancelFailedRetry = null;
  let activeDirectSrc = null;
  let directFailed = false;
  let errRetries = 0;
  let loadSeq = 0;

  function clearPending() {
    if (cancelPending) {
      cancelPending();
      cancelPending = null;
    }
  }

  async function fetchViaIpc() {
    if (disposed) return;
    const seq = ++loadSeq;
    lastFailed = false;
    let r;
    try {
      r = await call("thumb.get", { hash: params.hash, size: params.size });
    } catch (_) {
      if (disposed || seq !== loadSeq) return;
      if (errRetries < IPC_RETRY_DELAYS_MS.length) {
        const delay = IPC_RETRY_DELAYS_MS[errRetries++];
        clearPending();
        cancelPending = schedule(delay, () => {
          cancelPending = whenVisible(() => {
            cancelPending = null;
            if (!disposed && seq === loadSeq) fetchViaIpc();
          });
        });
        return;
      }
      lastFailed = true;
      onSrc(null);
      onFailed();
      return;
    }
    if (disposed || seq !== loadSeq) return;
    errRetries = 0;
    onSrc(`data:image/jpeg;base64,${r.jpeg_base64}`, { placeholder: Boolean(r.placeholder) });
    const wait = Number(r.retry_after_ms) || 0;
    if (r.placeholder && wait > 0 && !retried) {
      retried = true;
      clearPending();
      cancelPending = schedule(wait, () => {
        cancelPending = whenVisible(() => {
          cancelPending = null;
          if (!disposed && seq === loadSeq) fetchViaIpc();
        });
      });
    }
  }

  async function load() {
    if (disposed) return;
    clearPending();
    if (cancelFailedRetry) {
      cancelFailedRetry();
      cancelFailedRetry = null;
    }
    lastFailed = false;
    errRetries = 0;
    if (!directFailed && typeof directUrl === "function") {
      const url = directUrl();
      if (url) {
        activeDirectSrc = url;
        onSrc(url);
        return;
      }
    }
    activeDirectSrc = null;
    await fetchViaIpc();
  }

  function onImgError(failedSrc) {
    if (disposed || !activeDirectSrc || failedSrc !== activeDirectSrc) return;
    activeDirectSrc = null;
    directFailed = true;
    errRetries = 0;
    onSrc(null);
    return fetchViaIpc();
  }

  function retryFailed() {
    if (disposed || !lastFailed) return;
    if (cancelFailedRetry) cancelFailedRetry();
    cancelFailedRetry = whenVisible(() => {
      cancelFailedRetry = null;
      if (!disposed && lastFailed) {
        directFailed = false;
        load();
      }
    });
  }

  return {
    load,
    onImgError,
    retryFailed,
    dispose() {
      disposed = true;
      activeDirectSrc = null;
      clearPending();
      if (cancelFailedRetry) cancelFailedRetry();
      cancelFailedRetry = null;
    },
  };
}
