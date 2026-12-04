// @vitest-environment jsdom
// #2293：920×600 最小窗口、英文「Family & devices」下，含星期+时刻的最近备份列
// 曾因右列固定 138px 被挤成两行（"Last backup Wed" / "16:27"）。这里挂真实 App，
// 钉住每条备份文案的完整渲染、右列 white-space:nowrap 与最小列宽预算；
// 故障在场时（右列无 nowrap / 宽度不足）本条必须红。
import { cleanup, render, screen } from "@testing-library/svelte";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const { invokeMock, handlers } = vi.hoisted(() => {
  const mem = new Map();
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: {
      getItem: (k) => (mem.has(k) ? mem.get(k) : null),
      setItem: (k, v) => mem.set(k, String(v)),
      removeItem: (k) => mem.delete(k),
      clear: () => mem.clear(),
    },
  });
  Object.defineProperty(navigator, "language", { configurable: true, value: "zh-CN" });
  return { invokeMock: vi.fn(), handlers: new Map() };
});

vi.mock("@tauri-apps/api/core", () => ({
  invoke: invokeMock,
  convertFileSrc: (p) => p,
}));
vi.mock("@tauri-apps/api/app", () => ({ getVersion: async () => "0.6.0" }));
vi.mock("@tauri-apps/api/event", () => ({
  listen: async (name, fn) => {
    handlers.set(name, fn);
    return () => handlers.delete(name);
  },
}));
vi.mock("@tauri-apps/plugin-dialog", () => ({
  open: vi.fn(),
  confirm: vi.fn(async () => true),
  message: vi.fn(async () => {}),
}));
vi.mock("@tauri-apps/plugin-updater", () => ({ check: vi.fn(async () => null) }));
vi.mock("@tauri-apps/plugin-opener", () => ({
  revealItemInDir: vi.fn(),
  openUrl: vi.fn(),
}));
vi.mock("./lib/updateFlow.js", () => ({ runUpdate: vi.fn(async () => {}) }));

import App from "./App.svelte";
import { daemonMethodOf } from "./lib/daemonApi.js";
import { setLocale } from "./lib/i18n.js";

// 2026-12-06 是周日：周六为昨天，周三/周二/周四落在「一周内」分支。
const NOW = new Date(2026, 11, 6, 10, 0, 0).getTime();
const AT_YESTERDAY = new Date(2026, 11, 5, 16, 27, 0).getTime();
const AT_WED = new Date(2026, 11, 2, 16, 27, 0).getTime();
const AT_TUE = new Date(2026, 11, 1, 15, 13, 0).getTime();
const AT_THU = new Date(2026, 11, 3, 23, 59, 0).getTime();

const device = (ch, name, extra = {}) => ({
  node_id: ch.repeat(64),
  name,
  removal: "none",
  row_state: "idle",
  presence: "online",
  connection: "direct",
  flow_connection: null,
  last_seen: NOW - 60_000,
  last_activity_at: NOW - 60_000,
  needs_update: null,
  needs_attention: false,
  ...extra,
});

const DEVICES = [
  device("a", "Wed Phone"),
  device("b", "Tue Phone"),
  device("c", "Thu Phone"),
  device("d", "Fresh Phone"),
  device("e", "Yesterday Phone"),
  device("f", "Old Phone", {
    removal: "disconnected",
    row_state: "disconnected",
    departed_at: AT_YESTERDAY,
    departed_by: "phone",
  }),
];
const WATERMARKS = [
  { node_id: "a".repeat(64), last_backup_at: AT_WED },
  { node_id: "b".repeat(64), last_backup_at: AT_TUE },
  { node_id: "c".repeat(64), last_backup_at: AT_THU },
  { node_id: "e".repeat(64), last_backup_at: AT_YESTERDAY },
];

function daemon() {
  invokeMock.mockImplementation(async (cmd) => {
    switch (daemonMethodOf(cmd) ? "daemon" : cmd) {
      case "wizard_state":
        return { show_wizard: false };
      case "service_state":
        return { state: "running" };
      case "is_test_build":
        return false;
      case "pending_shell_version":
        return "";
      case "update_failure_state":
        return { failed: false };
      case "kernel_convergence_phase":
        return "idle";
      case "set_tray_locale":
      case "notify_system":
      case "self_heal_daemon":
      case "power_hint":
      case "resident_hosting":
        return null;
      case "pair_qr_svg":
        return "<svg></svg>";
      case "daemon":
        switch (daemonMethodOf(cmd)) {
          case "status":
            return {
              version: "v0.6.0",
              pending_pairs: 0,
              photo_sources: 0,
              photo_count: 0,
              paired_devices: DEVICES.filter((d) => d.removal === "none").length,
              disconnected_devices: DEVICES.filter((d) => d.removal !== "none").length,
              removed_devices: 0,
            };
          case "devices.list":
            return { devices: DEVICES, last_backup_overall: null };
          case "device.watermarks":
            return { watermarks: WATERMARKS };
          case "audit.list":
            return { events: [] };
          case "timeline.page":
            return { items: [], next: null };
          case "pairing.pending":
            return { pending: [] };
          default:
            return {};
        }
      default:
        return null;
    }
  });
}

async function open(hash = "#/devices") {
  location.hash = hash;
  render(App);
  await vi.advanceTimersByTimeAsync(0);
}

/** li 内名为 name 的设备行右列（最近备份列）。 */
function rightOf(name) {
  const row = screen.getByRole("button", { name }).closest("li");
  expect(row).toBeTruthy();
  return row.querySelector(".device-row-right");
}

const classesOf = (el) => new Set((el.getAttribute("class") || "").split(/\s+/));

/** 从 class token 取 px 数值（min-w-[168px] / w-[138px]）。 */
const pxToken = (classes, prefix) => {
  const hit = [...classes].find((c) => c.startsWith(prefix));
  const m = hit?.match(/\[(\d+)px\]/);
  return m ? Number(m[1]) : 0;
};

/**
 * 13.5px 下文案的保守宽度估计：CJK 按整字 13.5px，ASCII 按 7.25px（含空格）。
 * 只用于给右列最小宽度设下限，不依赖浏览器排版。
 */
function textDemandPx(text) {
  let px = 0;
  for (const ch of text) px += /[　-鿿＀-￯]/.test(ch) ? 13.5 : 7.25;
  return Math.ceil(px);
}

/** 920×600 最小窗口、<1080px 折叠侧栏、38px 内容左右 padding。 */
const INNER_W = 920 - 64 - 38 * 2; // 780px

beforeEach(() => {
  vi.useFakeTimers();
  vi.setSystemTime(NOW);
  invokeMock.mockReset();
  handlers.clear();
  globalThis.IntersectionObserver = class {
    observe() {}
    disconnect() {}
  };
  window.matchMedia = () => ({
    matches: false,
    addEventListener() {},
    removeEventListener() {},
    addListener() {},
    removeListener() {},
  });
});
afterEach(() => {
  cleanup();
  vi.useRealTimers();
  setLocale("zh");
});

describe("#2293 最近备份列在 920×600 英文/中文下保持单行", () => {
  it("英文：三条含星期+时刻的文案与 Never backed up 完整单行，右列 nowrap 且列宽足够", async () => {
    setLocale("en");
    daemon();
    await open();

    const cases = [
      ["Wed Phone", "Last backup Wed 16:27"],
      ["Tue Phone", "Last backup Tue 15:13"],
      ["Thu Phone", "Last backup Thu 23:59"],
      ["Fresh Phone", "Never backed up"],
    ];

    for (const [name, expected] of cases) {
      const right = rightOf(name);
      // 文案整体留在同一元素里（不是 "Last backup Wed" + "16:27" 两个块）。
      expect(right.textContent).toBe(expected);
      expect(right.querySelector("br")).toBeNull();
      // CSS 明确禁止换行且不锁定固定 width（允许 Yesterday 等更长文案继续撑开）；truncate / overflow-hidden 不允许。
      const classes = classesOf(right);
      expect(classes.has("whitespace-nowrap")).toBe(true);
      expect(classes.has("truncate")).toBe(false);
      expect(classes.has("overflow-hidden")).toBe(false);
      expect([...classes].some((c) => /^w-\[/.test(c))).toBe(false);
      // 右列最小宽度必须覆盖常见英文星期文案的实际排版需求。
      expect(pxToken(classes, "min-w-[")).toBeGreaterThanOrEqual(textDemandPx(expected));
    }

    // 更长文案（如 Last backup Yesterday 16:27）须继续保持 nowrap 且不被固定 width / max-w 锁死或截断。
    const yesterdayRight = rightOf("Yesterday Phone");
    expect(yesterdayRight.textContent).toBe("Last backup Yesterday 16:27");
    expect(yesterdayRight.querySelector("br")).toBeNull();
    const yesterdayClasses = classesOf(yesterdayRight);
    expect(yesterdayClasses.has("whitespace-nowrap")).toBe(true);
    expect(yesterdayClasses.has("min-w-[168px]")).toBe(true);
    expect(yesterdayClasses.has("truncate")).toBe(false);
    expect(yesterdayClasses.has("overflow-hidden")).toBe(false);
    expect([...yesterdayClasses].some((c) => /^w-\[|^max-w-/.test(c))).toBe(false);

    // 固定列宽度预算：920×600 下名称列仍留有可读宽度，整行无横向溢出。
    const rightMin = pxToken(classesOf(rightOf("Wed Phone")), "min-w-[");
    const fixed =
      9 + // 状态点
      72 + // #node_id
      132 + // 副状态列
      rightMin + // 最近备份列
      80 + // Folder 按钮（保守）
      90 + // Disconnect 按钮（英文，保守）
      10 * 6; // 6 个列间距
    expect(fixed + 120).toBeLessThanOrEqual(INNER_W);
  });

  it("中文：最近备份与还没备份过同样单行，右列不折行", async () => {
    setLocale("zh");
    daemon();
    await open();

    const cases = [
      ["Wed Phone", "最近备份 周三 16:27"],
      ["Yesterday Phone", "最近备份 昨天 16:27"],
      ["Fresh Phone", "还没备份过"],
    ];

    for (const [name, expected] of cases) {
      const right = rightOf(name);
      expect(right.textContent).toBe(expected);
      expect(right.querySelector("br")).toBeNull();
      const classes = classesOf(right);
      expect(classes.has("whitespace-nowrap")).toBe(true);
      expect([...classes].some((c) => /^w-\[/.test(c))).toBe(false);
      expect(pxToken(classes, "min-w-[")).toBeGreaterThanOrEqual(textDemandPx(expected));
    }
  });

  it("已断开设备行保留在已断开分组，且右列提示保留固定窄列允许换行不被误改", async () => {
    setLocale("en");
    daemon();
    await open();

    const disconnectedHeading = screen.getByTestId("device-group-disconnected");
    expect(disconnectedHeading.textContent).toBe("Disconnected");
    const discRight = rightOf("Old Phone");
    expect(discRight.textContent).toBe("Scan the QR code again to restore");
    const discClasses = classesOf(discRight);
    expect(discClasses.has("w-[138px]")).toBe(true);
    expect(discClasses.has("whitespace-nowrap")).toBe(false);
  });

  it("设备名仍在剩余宽度内截断，行保持 flex-nowrap 且不裁切焦点环", async () => {
    setLocale("en");
    daemon();
    await open();

    const nameBtn = screen.getByRole("button", { name: "Wed Phone" });
    const row = nameBtn.closest("li");
    const rowClasses = classesOf(row);
    expect(rowClasses.has("flex-nowrap")).toBe(true);
    expect(rowClasses.has("overflow-hidden")).toBe(false);
    const nameCol = classesOf(nameBtn.parentElement);
    expect(nameCol.has("flex-1")).toBe(true);
    expect(nameCol.has("min-w-0")).toBe(true);
    const label = nameBtn.querySelector("span");
    expect(label?.textContent).toBe("Wed Phone");
    expect(classesOf(label).has("truncate")).toBe(true);
  });
});
