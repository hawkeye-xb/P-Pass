// 安全边界：更新下载与安装必须走壳具名命令（在安装前校验发布者与期望版本），网页不直接调插件下载/安装。
import { Channel, invoke } from "@tauri-apps/api/core";

/** 检查更新清单请求的总时长上限（毫秒），与壳侧 MANIFEST_TIMEOUT 同量级。 */
export const UPDATE_CHECK_TIMEOUT_MS = 30_000;

/** @param {{version: string}} update  插件 check() 返回的、界面上展示给用户的那个更新 */
export function verifiedUpdate(update) {
  return {
    download(onEvent) {
      const channel = new Channel();
      channel.onmessage = onEvent;
      // 壳会校验清单版本必须与界面展示一致，拒绝安装未展示版本。
      return invoke("update_download", { expected_version: update.version, on_event: channel });
    },
    install() {
      return invoke("update_install");
    },
  };
}
