// DESK-34 (#428) + #551 + #2112: 照片墙缩略图单元的加载编排（PhotoThumb.svelte 的逻辑本体）。
//
// 规则（有界，不轮询）：
// - #2112 直读优先：当 `directUrl()` 返回合法的 `ppf-thumb` URL 时，直接下发给 `<img>`
//   （0 次 `thumb.get` IPC）；仅当 `<img>` 针对该直读 URL 触发 `onImgError`（404 / 未就绪 /
//   权限拒绝）时，才回退到 `thumb.get` IPC，且回退后的 `data:` URL 再报错不递归重拉。
// - 真图：终态，永不重拉。
// - 占位图且 retry_after_ms > 0：等窗口到期，**且组件可见**时重取一次；
//   每次挂载至多一次，重取回来仍是占位图就停在占位图。
// - 占位图且 retry_after_ms == 0（未知资产/坏 hash）：不重取。
// - #2112 瞬时 IPC 报错：按有限退避（最多 2 次：`[500, 1500]` ms，到期且组件可见）重取；
//   2 次重试仍失败才置失败态（灰块）并停下（不轮询、不自旋）。
// - #551：失败态后，只有「服务恢复」信号（retryFailed()，App 在
//   onServiceBackOnline 时发）才重取——等组件可见时重拉（优先再试直读）。
//   真图/占位图/加载中调它一律 no-op，重复调用幂等。
//
// 依赖全部注入，便于测试：
//   call(method, params) -> Promise<ThumbData>
//   directUrl?()         -> string | null
//   schedule(ms, fn)     -> cancel()
//   whenVisible(fn)      -> cancel()   组件（已/将）可见时调 fn 一次
//   onSrc(src) / onFailed()
// params 在每次 load 时读（组件传 getter，拿到的是当前 props）。

const HASH_64_HEX = /^[0-9a-f]{64}$/;

/** #2112：瞬时 IPC 错误的有限退避重试间隔（毫秒），最多 2 次。 */
export const IPC_RETRY_DELAYS_MS = Object.freeze([500, 1500]);

/**
 * 构造只读自定义协议 `ppf-thumb` 的直读 URL（跨端由 Tauri `convertFileSrc` 决定 scheme）。
 * 参数不合法或返回值不是 `ppf-thumb` 协议源时返回 `null`，调用方直接走 `thumb.get`。
 */
export function directThumbUrl(convertFileSrc, hash, size) {
  if (typeof convertFileSrc !== "function") return null;
  if (typeof hash !== "string" || !HASH_64_HEX.test(hash)) return null;
  if (size !== 256 && size !== 1024) return null;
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
  // #551：上一次 load 在有限重试耗尽后仍以调用报错告终（且之后没有新的 load 在跑）。
  let lastFailed = false;
  let cancelFailedRetry = null;
  // #2112：当前挂给 <img> 的直读 URL；仅它触发 onImgError 才回退 thumb.get。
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
    onSrc(`data:image/jpeg;base64,${r.jpeg_base64}`);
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
