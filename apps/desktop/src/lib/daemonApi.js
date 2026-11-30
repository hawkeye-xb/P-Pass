// 安全边界：仅白名单内的后台方法可经具名命令调用，其余均被本表及 Tauri capabilities 拒绝。
import { invoke } from "@tauri-apps/api/core";

export const DAEMON_COMMANDS = Object.freeze({
  status: "daemon_status",
  "low_space.ack": "daemon_low_space_ack",
  "library.recheck": "daemon_library_recheck",
  "pairing.start": "daemon_pairing_start",
  "pairing.stop": "daemon_pairing_stop",
  "pairing.pending": "daemon_pairing_pending",
  "pairing.confirm": "daemon_pairing_confirm",
  "devices.list": "daemon_devices_list",
  "device.watermarks": "daemon_device_watermarks",
  "device.disconnect": "daemon_device_disconnect",
  "device.revoke": "daemon_device_revoke",
  "device.rename": "daemon_device_rename",
  "device.folder": "daemon_device_folder",
  "audit.list": "daemon_audit_list",
  "timeline.page": "daemon_timeline_page",
  "thumb.get": "daemon_thumb_get",
  "asset.path": "daemon_asset_path",
  "album.list": "daemon_album_list",
  "album.items": "daemon_album_items",
  "album.create": "daemon_album_create",
  "album.rename": "daemon_album_rename",
  "album.delete": "daemon_album_delete",
  "album.add_items": "daemon_album_add_items",
  "album.remove_items": "daemon_album_remove_items",
});

const METHOD_OF = Object.freeze(
  Object.fromEntries(Object.entries(DAEMON_COMMANDS).map(([m, c]) => [c, m])),
);

/** 具名命令名 → 后台方法名；不是后台命令返回 undefined（测试的 invoke 桩用）。 */
export function daemonMethodOf(command) {
  return Object.prototype.hasOwnProperty.call(METHOD_OF, command) ? METHOD_OF[command] : undefined;
}

/** 调一个后台方法。参数键名与后台服务一致（snake_case）。 */
export function callDaemon(method, params = {}) {
  if (!Object.prototype.hasOwnProperty.call(DAEMON_COMMANDS, method)) {
    return Promise.reject(new Error(`daemon method not exposed to the webview: ${method}`));
  }
  return invoke(DAEMON_COMMANDS[method], params);
}
