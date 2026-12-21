// 应用内更新顺序：下载 →（仅替换前）暂停 daemon → 安装；失败时关闭暂停窗口再自愈，避免下载中断或 launchd 抢拉旧内核。

/**
 * @param {object} deps
 * @param {{download: Function, install: Function}} deps.update  tauri-plugin-updater 的 Update
 * @param {() => Promise<unknown>} deps.pauseDaemon   尽力而为：失败只记日志，不挡更新
 * @param {() => Promise<unknown>} deps.selfHeal      失败路径用，尽力而为
 * @param {(phase: "downloading" | "verifying" | "installing") => void} deps.onPhase
 * @param {(percent: number | null) => void} deps.onProgress  总长未知时给 null，不编百分比
 * @param {(msg: string, e: unknown) => void} [deps.warn]
 */
export async function runUpdate({
  update,
  pauseDaemon,
  selfHeal,
  onPhase,
  onProgress,
  warn = () => {},
}) {
  let receivingProgress = true;
  try {
    onPhase("downloading");
    let total = 0;
    let done = 0;
    await update.download((ev) => {
      if (!receivingProgress) return;
      if (ev.event === "Started") {
        total = ev.data?.contentLength || 0;
        done = 0;
        onProgress(total ? 0 : null);
      } else if (ev.event === "Progress") {
        done += ev.data?.chunkLength || 0;
        onProgress(
          total ? Math.min(100, Math.round((done / total) * 100)) : null,
        );
      } else if (ev.event === "Verifying") {
        onPhase("verifying");
        onProgress(100);
      }
    });
    receivingProgress = false;
    try {
      await pauseDaemon();
    } catch (e) {
      warn("pause_daemon_for_update failed (continuing anyway):", e);
    }
    onPhase("installing");
    await update.install();
  } catch (e) {
    receivingProgress = false;
    try {
      await selfHeal();
    } catch (_) {}
    throw e;
  }
}
