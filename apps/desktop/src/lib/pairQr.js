// 配对二维码状态机：以 daemon 下发的 expires_at_ms 为准，快到期自动换码，达到上限后盖住等待手动刷新。

/** 离失效还剩这么久时自动换码：留够手机扫码到发出申请的时间。 */
export const QR_REFRESH_LEAD_MS = 30_000;
/** 一次打开弹窗最多自动换几次码；之后盖住过期的码，等人点刷新。 */
export const QR_AUTO_REFRESH_MAX = 3;

/**
 * 弹窗里这张码此刻该怎么处理（expiresAt 非有限数时恒为 "show" 以兼容旧 daemon）。
 * @returns {"show" | "refresh" | "expired"}
 */
export function qrPhase({ now, expiresAt, autoRefreshes, lead = QR_REFRESH_LEAD_MS, max = QR_AUTO_REFRESH_MAX }) {
  if (!Number.isFinite(expiresAt)) return "show";
  if (autoRefreshes < max && now >= expiresAt - lead) return "refresh";
  return now > expiresAt ? "expired" : "show";
}
