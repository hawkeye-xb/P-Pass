// @vitest-environment jsdom
// #557 + #2227：设置页「语言：跟随系统 / 中文 / English」。
//
// 钉住三件事：
// 1. 选择会持久化（跟随系统 = 清掉存储，回到按系统语言）；
// 2. 启动时先用保存的选择，没有/垃圾值才用 navigator.language；
// 3. 设置页渲染「语言 / Language」Select 控件，选择后调 applyLangPref 持久化、通知托盘 set_tray_locale 并重载窗口。
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/svelte";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import desktopZh from "./i18n/zh.json";
import desktopEn from "./i18n/en.json";

const { invokeMock, memStorage } = vi.hoisted(() => {
  const mem = new Map();
  const storage = {
    getItem: (k) => (mem.has(k) ? mem.get(k) : null),
    setItem: (k, v) => mem.set(k, String(v)),
    removeItem: (k) => mem.delete(k),
    clear: () => mem.clear(),
  };
  Object.defineProperty(globalThis, "localStorage", { configurable: true, value: storage });
  Object.defineProperty(navigator, "language", { configurable: true, value: "zh-CN" });
  return { invokeMock: vi.fn(), memStorage: storage };
});

vi.mock("@tauri-apps/api/core", () => ({
  invoke: invokeMock,
  convertFileSrc: (p) => p,
}));
vi.mock("@tauri-apps/api/app", () => ({ getVersion: async () => "0.6.0" }));
vi.mock("@tauri-apps/api/event", () => ({
  listen: async () => () => {},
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

function memoryStorage(init = {}) {
  const m = new Map(Object.entries(init));
  return {
    getItem: (k) => (m.has(k) ? m.get(k) : null),
    setItem: (k, v) => m.set(k, String(v)),
    removeItem: (k) => m.delete(k),
    _map: m,
  };
}

async function freshI18n({ saved, systemLang, storage } = {}) {
  vi.resetModules();
  const s = storage ?? memoryStorage(saved === undefined ? {} : { "ppass.ui_language": saved });
  vi.stubGlobal("localStorage", s);
  vi.stubGlobal("navigator", { language: systemLang });
  const mod = await import("./lib/i18n.js");
  return { mod, storage: s };
}

afterEach(() => {
  vi.unstubAllGlobals();
});

describe("#557 启动时的语言", () => {
  it("有保存的选择就用它，不看系统语言", async () => {
    expect((await freshI18n({ saved: "en", systemLang: "zh-CN" })).mod.getLocale()).toBe("en");
    expect((await freshI18n({ saved: "zh", systemLang: "en-US" })).mod.getLocale()).toBe("zh");
  });

  it("没有选择、选了跟随系统或存的是垃圾值 → 按 navigator.language", async () => {
    expect((await freshI18n({ systemLang: "en-US" })).mod.getLocale()).toBe("en");
    expect((await freshI18n({ saved: "system", systemLang: "en-US" })).mod.getLocale()).toBe("en");
    expect((await freshI18n({ saved: "fr", systemLang: "zh-Hans" })).mod.getLocale()).toBe("zh");
  });

  it("存储读不了（隐私模式会抛）→ 按系统语言，不崩", async () => {
    const throwing = {
      getItem: () => {
        throw new Error("SecurityError");
      },
    };
    const { mod } = await freshI18n({ storage: throwing, systemLang: "en-GB" });
    expect(mod.getLocale()).toBe("en");
    expect(mod.readLangPref(throwing)).toBe("system");
  });
});

describe("#557 切换语言", () => {
  it("选 English：写入存储、托盘收到 en、窗口重载", async () => {
    const { mod, storage } = await freshI18n({ systemLang: "zh-CN" });
    const invoke = vi.fn().mockResolvedValue(null);
    const reload = vi.fn();
    await mod.applyLangPref("en", { storage, invoke, reload });

    expect(storage.getItem(mod.LANG_PREF_KEY)).toBe("en");
    expect(mod.readLangPref(storage)).toBe("en");
    expect(invoke).toHaveBeenCalledWith("set_tray_locale", { lang: "en" });
    expect(reload).toHaveBeenCalledTimes(1);
    // 托盘先改，再重载（重载后就没机会了）。
    expect(invoke.mock.invocationCallOrder[0]).toBeLessThan(reload.mock.invocationCallOrder[0]);
  });

  it("选跟随系统：清掉保存值，托盘收到按系统语言解析出的 zh/en", async () => {
    const { mod, storage } = await freshI18n({ saved: "zh", systemLang: "en-US" });
    const invoke = vi.fn().mockResolvedValue(null);
    await mod.applyLangPref("system", { storage, invoke, reload: vi.fn() });

    expect(storage.getItem(mod.LANG_PREF_KEY)).toBeNull();
    expect(invoke).toHaveBeenCalledWith("set_tray_locale", { lang: "en" });
  });

  it("托盘改字失败不挡切换（只影响托盘），窗口照样重载", async () => {
    const { mod, storage } = await freshI18n({ systemLang: "en-US" });
    const reload = vi.fn();
    await mod.applyLangPref("zh", {
      storage,
      invoke: vi.fn().mockRejectedValue(new Error("no tray")),
      reload,
    });
    expect(storage.getItem(mod.LANG_PREF_KEY)).toBe("zh");
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it("存不进去就报错、不重载——否则重载后会悄悄回到旧语言", async () => {
    const { mod } = await freshI18n({ systemLang: "zh-CN" });
    const storage = {
      getItem: () => null,
      setItem: () => {
        throw new Error("QuotaExceededError");
      },
      removeItem: () => {},
    };
    const invoke = vi.fn();
    const reload = vi.fn();
    await expect(mod.applyLangPref("en", { storage, invoke, reload })).rejects.toThrow("QuotaExceededError");
    expect(invoke).not.toHaveBeenCalled();
    expect(reload).not.toHaveBeenCalled();
  });
});

function setupSettingsDaemon() {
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
      case "daemon":
        switch (daemonMethodOf(cmd)) {
          case "status":
            return {
              version: "v0.6.0",
              pending_pairs: 0,
              photo_sources: 0,
              photo_count: 0,
              paired_devices: 0,
              disconnected_devices: 0,
              removed_devices: 0,
              library_dir: "/Users/demo/照片库",
              disk_free_bytes: 5_000_000_000,
              disk_total_bytes: 100_000_000_000,
              disk_encryption: "on",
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

describe("#2227 设置页恢复语言切换入口（跟随系统 / 中文 / English）", () => {
  beforeEach(() => {
    invokeMock.mockReset();
    memStorage.clear();
    Object.defineProperty(globalThis, "localStorage", { configurable: true, value: memStorage });
    Object.defineProperty(navigator, "language", { configurable: true, value: "zh-CN" });
    setLocale("zh-CN");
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
    setupSettingsDaemon();
  });

  afterEach(() => {
    cleanup();
    document.body.innerHTML = "";
    vi.restoreAllMocks();
  });

  it("设置页渲染「语言」Select（跟随系统 / 中文 / English），切换后写入存储并通知托盘 set_tray_locale", async () => {
    location.hash = "#/settings";
    render(App);

    const langCard = await screen.findByTestId("settings-language-card");
    const aboutCard = screen.getByTestId("about-card");
    expect(aboutCard.contains(langCard)).toBe(false);
    const row = within(langCard).getByTestId("settings-language");
    expect(row.textContent).toContain("语言");
    expect(row.querySelector("select")).toBeNull();

    const trigger = within(row).getByTestId("settings-language-select");
    expect(trigger.getAttribute("aria-label")).toBe("语言");
    expect(trigger.textContent).toContain("跟随系统");

    await fireEvent.click(trigger);

    expect(await screen.findByRole("option", { name: "跟随系统" })).toBeTruthy();
    expect(screen.getByRole("option", { name: "中文" })).toBeTruthy();
    const enOpt = screen.getByRole("option", { name: "English" });

    await fireEvent.pointerDown(enOpt, { button: 0 });
    await fireEvent.pointerUp(enOpt, { button: 0 });

    await waitFor(() => {
      expect(memStorage.getItem("ppass.ui_language")).toBe("en");
      expect(invokeMock).toHaveBeenCalledWith("set_tray_locale", { lang: "en" });
    });
  });

  it("英文界面已保存 en 时渲染 Language 选择器，切回 Follow system 后清掉存储并按系统语言通知托盘", async () => {
    memStorage.setItem("ppass.ui_language", "en");
    setLocale("en");
    location.hash = "#/settings";
    render(App);

    const row = await screen.findByTestId("settings-language");
    expect(row.textContent).toContain("Language");
    const trigger = within(row).getByTestId("settings-language-select");
    expect(trigger.getAttribute("aria-label")).toBe("Language");
    expect(trigger.textContent).toContain("English");

    await fireEvent.click(trigger);

    expect(await screen.findByRole("option", { name: "Chinese" })).toBeTruthy();
    const sysOpt = screen.getByRole("option", { name: "Follow system" });

    await fireEvent.pointerDown(sysOpt, { button: 0 });
    await fireEvent.pointerUp(sysOpt, { button: 0 });

    await waitFor(() => {
      expect(memStorage.getItem("ppass.ui_language")).toBeNull();
      expect(invokeMock).toHaveBeenCalledWith("set_tray_locale", { lang: "zh" });
    });
  });

  it("存储写入失败时提示保存失败，不通知托盘", async () => {
    const failingStorage = {
      getItem: () => null,
      setItem: () => {
        throw new Error("QuotaExceededError");
      },
      removeItem: () => {},
    };
    Object.defineProperty(globalThis, "localStorage", { configurable: true, value: failingStorage });

    location.hash = "#/settings";
    render(App);

    const trigger = await screen.findByTestId("settings-language-select");
    invokeMock.mockClear();
    await fireEvent.click(trigger);

    const enOpt = await screen.findByRole("option", { name: "English" });
    await fireEvent.pointerDown(enOpt, { button: 0 });
    await fireEvent.pointerUp(enOpt, { button: 0 });

    await waitFor(() => {
      expect(document.body.textContent).toContain("设置没有保存");
    });
    expect(invokeMock).not.toHaveBeenCalledWith("set_tray_locale", expect.anything());
  });

  it("中英双语字典包含 ui.language 及三项选项文案", () => {
    for (const key of ["ui.language", "ui.language_system", "ui.language_zh", "ui.language_en"]) {
      expect(typeof desktopZh[key]).toBe("string");
      expect(desktopZh[key].length).toBeGreaterThan(0);
      expect(typeof desktopEn[key]).toBe("string");
      expect(desktopEn[key].length).toBeGreaterThan(0);
    }
  });
});

describe("#2422 documentElement.lang 与当前语言同步", () => {
  it("初始化时根据保存偏好或系统语言同步 document.documentElement.lang", async () => {
    await freshI18n({ saved: "en", systemLang: "zh-CN" });
    expect(document.documentElement.lang).toBe("en");

    await freshI18n({ saved: "zh", systemLang: "en-US" });
    expect(document.documentElement.lang).toBe("zh-CN");

    await freshI18n({ systemLang: "en-US" });
    expect(document.documentElement.lang).toBe("en");

    await freshI18n({ systemLang: "zh-Hans" });
    expect(document.documentElement.lang).toBe("zh-CN");
  });

  it("setLocale 与 applyLangPref 切换语言时同步更新 document.documentElement.lang", async () => {
    const { mod, storage } = await freshI18n({ systemLang: "zh-CN" });
    expect(document.documentElement.lang).toBe("zh-CN");

    mod.setLocale("en");
    expect(document.documentElement.lang).toBe("en");

    mod.setLocale("zh");
    expect(document.documentElement.lang).toBe("zh-CN");

    const reload = vi.fn();
    await mod.applyLangPref("en", {
      storage,
      invoke: vi.fn().mockResolvedValue(null),
      reload,
    });
    expect(document.documentElement.lang).toBe("en");
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it("非浏览器环境（无 document）下初始化与 setLocale 不报错", async () => {
    vi.resetModules();
    vi.stubGlobal("document", undefined);
    vi.stubGlobal("localStorage", memoryStorage({ "ppass.ui_language": "en" }));
    vi.stubGlobal("navigator", { language: "zh-CN" });
    const mod = await import("./lib/i18n.js");
    expect(mod.getLocale()).toBe("en");
    expect(() => mod.setLocale("zh")).not.toThrow();
    expect(mod.getLocale()).toBe("zh");
  });

  it("apps/desktop/index.html 默认 lang 为中性 en，不写死 zh-CN", () => {
    const html = readFileSync(join(process.cwd(), "index.html"), "utf8");
    expect(html).toMatch(/<html\s+lang="en">/);
    expect(html).not.toContain('<html lang="zh-CN">');
  });
});
