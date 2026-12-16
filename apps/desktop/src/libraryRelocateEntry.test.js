// @vitest-environment jsdom
//
// 设置页「更改照片库位置」折叠降权入口与整库搬迁完整真实 DOM 流程回归（#639 / #2391）。
import { cleanup, fireEvent, render, screen } from "@testing-library/svelte";
import { tick } from "svelte";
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
vi.mock("@tauri-apps/api/app", () => ({ getVersion: async () => "0.14.0" }));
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

import { confirm as confirmDialog } from "@tauri-apps/plugin-dialog";
import App from "./App.svelte";
import { daemonMethodOf } from "./lib/daemonApi.js";
import { setLocale, t } from "./lib/i18n.js";

function tokensOf(el) {
  return new Set(String(el?.getAttribute("class") || "").split(/\s+/).filter(Boolean));
}

function setupRelocateMocks({
  statusOverride = {},
  pickedDir = "/Volumes/Disk/P-Pass",
  dryRunResult = { ok: true, to: "/Volumes/Disk/P-Pass", non_empty: false },
  dryRunError = null,
} = {}) {
  invokeMock.mockImplementation(async (cmd, args) => {
    switch (daemonMethodOf(cmd) ? "daemon" : cmd) {
      case "wizard_state":
        return { show_wizard: false };
      case "platform_ux":
        return { close_to_tray_hint: false, overlay_titlebar: false, sleep_owner: "user" };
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
      case "pick_library_dir":
        return pickedDir;
      case "relocate_library":
        if (args?.dryRun === true) {
          if (dryRunError) throw new Error(dryRunError);
          return dryRunResult;
        }
        return { ok: true };
      case "set_tray_locale":
      case "notify_system":
      case "self_heal_daemon":
      case "power_hint":
      case "resident_hosting":
        return null;
      case "daemon":
        switch (daemonMethodOf(cmd)) {
          case "status":
            return {
              version: "v0.14.0",
              pending_pairs: 0,
              photo_sources: 0,
              photo_count: 0,
              paired_devices: 0,
              disconnected_devices: 0,
              removed_devices: 0,
              library_dir: "/Users/demo/照片库",
              disk_free_bytes: 50_000_000_000,
              disk_total_bytes: 100_000_000_000,
              disk_encryption: "on",
              ...statusOverride,
            };
          case "devices.list":
            return { devices: [], last_backup_overall: null };
          case "device.watermarks":
            return { watermarks: [] };
          case "audit.list":
            return { events: [] };
          case "timeline.page":
            return { items: [], next: null };
          case "album.list":
            return { albums_rev: 1, albums: [] };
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

async function openSettingsPage() {
  location.hash = "#/settings";
  render(App);
  await vi.advanceTimersByTimeAsync(0);
  await screen.findByTestId("settings-library-card");
}

describe("#639 / #2391: 设置页「更改照片库位置」折叠降权与整库搬迁真实 DOM 回归", () => {
  beforeEach(() => {
    vi.useFakeTimers();
    localStorage.clear();
    handlers.clear();
    invokeMock.mockReset();
    confirmDialog.mockReset().mockResolvedValue(true);
    window.matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {} });
    setLocale("zh");
    location.hash = "#/";
  });

  afterEach(() => {
    cleanup();
    vi.useRealTimers();
  });

  it("设置页初次渲染默认收起迁移入口，展开后呈低强调链接样式并显示后果说明", async () => {
    setupRelocateMocks();
    await openSettingsPage();

    const libCard = screen.getByTestId("settings-library-card");
    expect(libCard.textContent).toContain("/Users/demo/照片库");
    expect(screen.getByRole("button", { name: "打开照片库" })).toBeTruthy();

    // 默认收起：操作入口与后果说明均不可见/不可点击
    const toggle = screen.getByTestId("change-library-toggle");
    expect(toggle.getAttribute("aria-expanded")).toBe("false");
    expect(screen.queryByTestId("change-library-panel")).toBeNull();
    expect(screen.queryByTestId("change-library")).toBeNull();
    expect(libCard.textContent).not.toContain(t("ui.library_change_hint"));

    // 点击展开：面板显示说明文案与低强调 link 按钮
    await fireEvent.click(toggle);
    expect(toggle.getAttribute("aria-expanded")).toBe("true");
    const panel = screen.getByTestId("change-library-panel");
    expect(panel.textContent).toContain(t("ui.library_change_hint"));
    const changeBtn = screen.getByTestId("change-library");
    const btnTokens = tokensOf(changeBtn);
    expect(btnTokens.has("underline")).toBe(true);
    expect(btnTokens.has("bg-transparent")).toBe(true);
    expect(btnTokens.has("border-[1.5px]")).toBe(false);
  });

  it("完整真实 DOM 流程：展开 → 选目录 → dry-run 预检 → 含非空提示二次确认 → 正式搬迁", async () => {
    setupRelocateMocks({
      pickedDir: "/Volumes/Disk/P-Pass",
      dryRunResult: { ok: true, to: "/Volumes/Disk/P-Pass", non_empty: true },
    });
    await openSettingsPage();

    await fireEvent.click(screen.getByTestId("change-library-toggle"));
    await fireEvent.click(screen.getByTestId("change-library"));
    await vi.advanceTimersByTimeAsync(0);

    const calls = invokeMock.mock.calls.map(([cmd, args]) => [cmd, args]);
    const pickIdx = calls.findIndex(([cmd]) => cmd === "pick_library_dir");
    const dryIdx = calls.findIndex(([cmd, args]) => cmd === "relocate_library" && args?.dryRun === true);
    const execIdx = calls.findIndex(([cmd, args]) => cmd === "relocate_library" && args?.dryRun === false);

    expect(pickIdx).toBeGreaterThan(-1);
    expect(dryIdx).toBeGreaterThan(pickIdx);
    expect(execIdx).toBeGreaterThan(dryIdx);
    expect(calls.some(([cmd]) => cmd === "set_library_dir")).toBe(false);

    expect(confirmDialog).toHaveBeenCalledTimes(1);
    const [confirmBody, confirmOpts] = confirmDialog.mock.calls[0];
    expect(confirmBody).toContain("照片库将搬到：/Volumes/Disk/P-Pass");
    expect(confirmBody).toContain("这个文件夹里已有其他文件，照片会和它们放在一起");
    expect(confirmOpts).toMatchObject({ title: "更改照片库位置", kind: "warning" });
  });

  it("取消二次确认或 dry-run 预检失败时，不触发正式搬迁", async () => {
    setupRelocateMocks({
      dryRunResult: { ok: true, to: "/Volumes/Disk/P-Pass", non_empty: false },
    });
    confirmDialog.mockResolvedValueOnce(false);
    await openSettingsPage();

    await fireEvent.click(screen.getByTestId("change-library-toggle"));
    await fireEvent.click(screen.getByTestId("change-library"));
    await vi.advanceTimersByTimeAsync(0);

    expect(confirmDialog).toHaveBeenCalledTimes(1);
    expect(invokeMock.mock.calls.some(([cmd, args]) => cmd === "relocate_library" && args?.dryRun === false)).toBe(false);

    // dry-run 预检失败：不弹确认框、不触发正式搬迁
    invokeMock.mockClear();
    confirmDialog.mockClear();
    setupRelocateMocks({ dryRunError: "err_relocate_no_space" });
    await fireEvent.click(screen.getByTestId("change-library"));
    await vi.advanceTimersByTimeAsync(0);

    expect(confirmDialog).not.toHaveBeenCalled();
    expect(invokeMock.mock.calls.some(([cmd, args]) => cmd === "relocate_library" && args?.dryRun === false)).toBe(false);
  });

  it("经由 hashchange 离开并返回设置页时，折叠面板自动复位为收起状态", async () => {
    setupRelocateMocks();
    await openSettingsPage();

    const toggle = screen.getByTestId("change-library-toggle");
    await fireEvent.click(toggle);
    expect(toggle.getAttribute("aria-expanded")).toBe("true");
    expect(screen.getByTestId("change-library")).toBeTruthy();

    // 模拟浏览器历史后退/前进通过 hashchange 离开设置页
    window.location.hash = "#/overview";
    window.dispatchEvent(new HashChangeEvent("hashchange"));
    await vi.advanceTimersByTimeAsync(0);
    expect(screen.queryByTestId("settings-library-card")).toBeNull();

    // 再次通过 hashchange 返回设置页，必须复位为收起态
    window.location.hash = "#/settings";
    window.dispatchEvent(new HashChangeEvent("hashchange"));
    await vi.advanceTimersByTimeAsync(0);
    const resetToggle = await screen.findByTestId("change-library-toggle");
    expect(resetToggle.getAttribute("aria-expanded")).toBe("false");
    expect(screen.queryByTestId("change-library-panel")).toBeNull();
    expect(screen.queryByTestId("change-library")).toBeNull();
  });

  it("同一事件循环内连续切换 hash（#/overview → #/settings）时，排队 hashchange 仍将折叠面板复位", async () => {
    setupRelocateMocks();
    await openSettingsPage();

    const toggle = screen.getByTestId("change-library-toggle");
    await fireEvent.click(toggle);
    expect(toggle.getAttribute("aria-expanded")).toBe("true");
    expect(screen.getByTestId("change-library")).toBeTruthy();

    // 同一事件循环 tick 内连续改写 hash，不手动同步 dispatchEvent
    window.location.hash = "#/overview";
    window.location.hash = "#/settings";
    await vi.advanceTimersByTimeAsync(0);
    await tick();

    const resetToggle = await screen.findByTestId("change-library-toggle");
    expect(resetToggle.getAttribute("aria-expanded")).toBe("false");
    expect(screen.queryByTestId("change-library-panel")).toBeNull();
    expect(screen.queryByTestId("change-library")).toBeNull();
  });

  it("搬迁进行中整个窗口锁定：外壳 inert、显示进度锁定层且无交互按钮", async () => {
    setupRelocateMocks({
      statusOverride: {
        relocating: true,
        relocate_to: "/Volumes/Disk/P-Pass",
        relocate_done_bytes: 512,
        relocate_total_bytes: 1024,
      },
    });
    await openSettingsPage();

    const shell = document.querySelector(".shell");
    expect(Boolean(shell?.inert || shell?.hasAttribute("inert"))).toBe(true);
    const lock = screen.getByTestId("relocate-lock");
    expect(lock.textContent).toContain(t("ui.blocked_relocating"));
    expect(lock.textContent).toContain("/Volumes/Disk/P-Pass");
    expect(lock.querySelectorAll("button").length).toBe(0);
  });

  it.each([
    ["zh", "照片库将搬到：/Volumes/Disk", "这个文件夹里已有其他文件，照片会和它们放在一起"],
    ["en", "The photo library will move to: /Volumes/Disk", "already has other files"],
  ])("%s：确认框文案对齐", (lang, head, nonEmpty) => {
    setLocale(lang);
    expect(t("ui.change_body", { dir: "/Volumes/Disk" })).toContain(head);
    expect(t("ui.change_target_not_empty")).toContain(nonEmpty);
  });

  // 旧文案说「已备份的照片不会迁移、手机要重新扫码」——与整库搬迁正好相反，不许再出现。
  it.each(["zh", "en"])("%s：说明不再说重新扫码 / 重新备份", (lang) => {
    setLocale(lang);
    for (const key of ["ui.change_body", "ui.change_saved", "ui.library_change_hint"]) {
      expect(t(key, { dir: "/x" })).not.toMatch(/都要重新扫|需重新扫码确认|请让每台手机重新扫码|不会迁移|starts empty|must scan|pair each phone again/);
    }
  });
});
