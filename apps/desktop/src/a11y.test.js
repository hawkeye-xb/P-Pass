// @vitest-environment jsdom
// 桌面端无障碍测试：axe 扫描（主界面 5 页 + 向导 2 变体 + 配对弹窗）及对比度/焦点/可访问名逐项断言。
import { cleanup, render, screen, fireEvent } from "@testing-library/svelte";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import axe from "axe-core";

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
  convertFileSrc: (p, protocol) => `${protocol}://localhost/${p}`,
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
// D4：下载/安装的编排桩——测试里直接驱动 onPhase/onProgress，不碰插件。
vi.mock("./lib/updateFlow.js", () => ({ runUpdate: vi.fn(async () => {}) }));

import App from "./App.svelte";
import Wizard from "./Wizard.svelte";
import WizardWindows from "./WizardWindows.svelte";
import { daemonMethodOf } from "./lib/daemonApi.js";
import { check as checkUpdate } from "@tauri-apps/plugin-updater";
import { runUpdate } from "./lib/updateFlow.js";
import tokens from "../../../assets/design/tokens.json";

// jsdom 环境里 vite 会把 import.meta.url 解析成 http://localhost:3000/…，
// 不能拿去定位源码文件；门禁（just done 与 CI）固定用
// `pnpm -C apps/desktop test` 跑这里，工作目录就是 apps/desktop。
const srcFile = (rel) => readFileSync(join(process.cwd(), "src", rel), "utf8");

// ---- 数据形状 ----
const NOW = 1_800_000_000_000;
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
const photo = (n) => ({
  hash: n.toString(16).padStart(64, "0"),
  taken_at: 1_799_000_000 + n * 60,
  media_type: "image",
});
const auditEvent = (n) => ({
  id: `e${n}`,
  ts: NOW - n * 60_000,
  kind: "pair.requested",
  actor: null,
  payload: {},
});

/** 常驻服务正常、数据齐全的桌面。 */
function daemon({ devices = [], photos = [], audit = [] } = {}) {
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
              photo_sources: photos.length,
              photo_count: photos.length,
              paired_devices: devices.filter((d) => d.removal === "none").length,
              disconnected_devices: 0,
              removed_devices: 0,
              library_dir: "/Users/demo/照片库",
              disk_free_bytes: 5_000_000_000,
              disk_total_bytes: 100_000_000_000,
              disk_encryption: "on",
            };
          case "devices.list":
            return { devices, last_backup_overall: null };
          case "device.watermarks":
            return { watermarks: [] };
          case "audit.list":
            return { events: audit };
          case "timeline.page":
            return { items: photos, next: null };
          case "album.list":
            return {
              albums_rev: 1,
              albums: [
                { album_id: "shared-1", kind: "shared", name: "周末相册", cover_hash: photos[0]?.hash ?? null, item_count: photos.length },
                { album_id: "source-1", kind: "source", name: "相机", owner_device: devices[0]?.node_id, cover_hash: photos[0]?.hash ?? null, item_count: photos.length },
              ],
            };
          case "album.items":
            return {
              albums_rev: 1,
              album_id: "shared-1",
              items: photos.map((asset) => ({ asset })),
              next: null,
            };
          case "pairing.pending":
            return { pending: [] };
          case "pairing.start":
            return { qr: "ppf://pair?node=aa&t=bb" };
          default:
            return {};
        }
      default:
        return null;
    }
  });
}

async function settle(ms = 0) {
  await vi.advanceTimersByTimeAsync(ms);
}

async function open(hash = "") {
  location.hash = hash;
  render(App);
  await settle();
}

// axe 与 fake timers 不合（内部 setTimeout 永远不触发会挂）：扫描期间用真钟。
// 扫 html 而不是 body：page-has-heading-one 这类页面级规则的判定点是 html，
// 扫 body 会把它们整批跳过（等于没测）。
async function scan(container = document.documentElement) {
  vi.useRealTimers();
  try {
    const res = await axe.run(container, {
      runOnly: {
        type: "tag",
        values: ["wcag2a", "wcag2aa", "wcag21aa", "wcag22aa", "best-practice"],
      },
      rules: { "color-contrast": { enabled: false } },
    });
    return res.violations;
  } finally {
    vi.useFakeTimers();
  }
}
const fmt = (v) =>
  `${v.id}(${v.impact}): ` +
  v.nodes.slice(0, 3).map((n) => n.target.join(" ")).join(" | ");

beforeEach(() => {
  vi.useFakeTimers();
  invokeMock.mockReset();
  handlers.clear();
  location.hash = "";
  // 测试文档按真壳 index.html 补齐文档级属性（<html lang> 与 <title>），
  // 否则 axe 的 document-title / html-has-lang 会在每个扫描里误报。
  document.documentElement.lang = "zh-CN";
  document.title = "P-Pass";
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
  document.body.innerHTML = "";
  vi.useRealTimers();
});

// 向导单独渲染时补上 App 会提供的 main + h1，页面级规则才有意义。
function stage() {
  const main = document.createElement("main");
  const h1 = document.createElement("h1");
  h1.textContent = "P-Pass";
  const stage = document.createElement("div");
  main.append(h1, stage);
  document.body.appendChild(main);
  return stage;
}

// ---- 第 1 层：axe 扫描零 violation ----

describe("#1132 axe 扫描零 violation", () => {
  const RICH = {
    devices: [device("a", "客厅的手机"), device("b", "书房的平板")],
    photos: [photo(1), photo(2), photo(3)],
    audit: [auditEvent(1), auditEvent(2)],
  };

  // 设备页扫描前先点进改名态：改名输入框（D2）只有这时才在 DOM 里——
  // 不点进去，把 aria-label 拿掉 axe 也照样全绿，验收 6 的「label 必须出现」判不了红。
  const enterRename = {
    设备: async () => {
      await fireEvent.click(screen.getByRole("button", { name: "客厅的手机" }));
      await settle();
      expect(screen.getByRole("textbox", { name: "改名" })).toBeTruthy();
    },
  };

  for (const [name, hash] of [
    ["总览", "#/overview"],
    ["照片", "#/photos"],
    ["相册", "#/albums"],
    ["设备", "#/devices"],
    ["活动", "#/log"],
    ["设置", "#/settings"],
  ]) {
    it(`主界面·${name}页`, async () => {
      daemon(RICH);
      await open(hash);
      await settle();
      await enterRename[name]?.();
      expect((await scan()).map(fmt)).toEqual([]);
    });
  }

  it("主界面·设置页语言下拉展开时", async () => {
    vi.useRealTimers();
    daemon(RICH);
    location.hash = "#/settings";
    render(App);
    await fireEvent.click(await screen.findByTestId("settings-language-select"));
    expect(await screen.findByRole("option", { name: "跟随系统" })).toBeTruthy();
    expect((await scan()).map(fmt)).toEqual([]);
  });

  it("主界面·相册详情页（公共相册照片墙与角标操作）", async () => {
    daemon(RICH);
    await open("#/albums");
    await settle();
    await fireEvent.click(screen.getByRole("button", { name: /^周末相册/ }));
    await settle();
    expect(screen.getByTestId("album-detail-header")).toBeTruthy();
    expect((await scan()).map(fmt)).toEqual([]);
  });

  it("向导·macOS·第 1 步", async () => {
    invokeMock.mockImplementation(async (cmd) => (cmd === "power_hint" ? { kind: "never" } : null));
    render(
      Wizard,
      {
        target: stage(),
        props: { defaultDir: "/Users/demo/Pictures/P-Pass", configuredLibraryDir: null, onDone: () => {} },
      },
    );
    await settle();
    expect((await scan()).map(fmt)).toEqual([]);
  });

  it("向导·macOS·第 2 步（电源已通过）", async () => {
    invokeMock.mockImplementation(async (cmd) => (cmd === "power_hint" ? { kind: "never" } : null));
    render(
      Wizard,
      {
        target: stage(),
        props: { defaultDir: "/Users/demo/Pictures/P-Pass", configuredLibraryDir: null, onDone: () => {} },
      },
    );
    await settle();
    await fireEvent.click(screen.getByRole("button", { name: "继续" }));
    await settle();
    expect((await scan()).map(fmt)).toEqual([]);
  });

  it("向导·macOS·第 3 步", async () => {
    invokeMock.mockImplementation(async (cmd) => (cmd === "power_hint" ? { kind: "never" } : null));
    render(
      Wizard,
      {
        target: stage(),
        props: { defaultDir: "/Users/demo/Pictures/P-Pass", configuredLibraryDir: null, onDone: () => {} },
      },
    );
    await settle();
    await fireEvent.click(screen.getByRole("button", { name: "继续" }));
    await settle();
    await fireEvent.click(screen.getByRole("button", { name: "继续" }));
    await settle();
    expect((await scan()).map(fmt)).toEqual([]);
  });

  it("向导·macOS·失败态（选目录报错）", async () => {
    invokeMock.mockImplementation(async (cmd) => {
      if (cmd === "pick_library_dir") throw new Error("no folder");
      return null;
    });
    render(
      Wizard,
      {
        target: stage(),
        props: { defaultDir: "/Users/demo/Pictures/P-Pass", configuredLibraryDir: null, onDone: () => {} },
      },
    );
    await settle();
    await fireEvent.click(screen.getByRole("button", { name: "更改…" }));
    await settle();
    expect(screen.getByRole("alert")).toBeTruthy();
    expect((await scan()).map(fmt)).toEqual([]);
  });

  it("向导·Windows·第 1 步", async () => {
    invokeMock.mockImplementation(async () => null);
    render(
      WizardWindows,
      {
        target: stage(),
        props: { defaultDir: "/Users/demo/Pictures/P-Pass", configuredLibraryDir: null, onDone: () => {} },
      },
    );
    await settle();
    expect((await scan()).map(fmt)).toEqual([]);
  });

  it("向导·Windows·第 3 步", async () => {
    invokeMock.mockImplementation(async () => null);
    render(
      WizardWindows,
      {
        target: stage(),
        props: { defaultDir: "/Users/demo/Pictures/P-Pass", configuredLibraryDir: null, onDone: () => {} },
      },
    );
    await settle();
    await fireEvent.click(screen.getByRole("button", { name: "继续" }));
    await settle();
    await fireEvent.click(screen.getByRole("button", { name: "继续" }));
    await settle();
    expect((await scan()).map(fmt)).toEqual([]);
  });

  it("向导·Windows·失败态（选目录报错）", async () => {
    invokeMock.mockImplementation(async (cmd) => {
      if (cmd === "pick_library_dir") throw new Error("no folder");
      return null;
    });
    render(
      WizardWindows,
      {
        target: stage(),
        props: { defaultDir: "/Users/demo/Pictures/P-Pass", configuredLibraryDir: null, onDone: () => {} },
      },
    );
    await settle();
    await fireEvent.click(screen.getByRole("button", { name: "更改…" }));
    await settle();
    expect(screen.getByRole("alert")).toBeTruthy();
    expect((await scan()).map(fmt)).toEqual([]);
  });

  it("配对二维码弹窗打开时（背景 inert、弹窗有名称）", async () => {
    daemon(RICH);
    await open("#/overview");
    await settle();
    await fireEvent.click(screen.getByRole("button", { name: "添加设备" }));
    await settle();
    // CodeRabbit：先断言弹窗真的开了再扫——点按失效时总览本身仍全绿，会漏扫整个弹窗。
    expect(screen.getByRole("dialog", { name: "配对二维码" })).toBeTruthy();
    expect((await scan()).map(fmt)).toEqual([]);
  });

  it("全屏暗色大图查看器与居中「添加到公共相册」弹窗（#2190）", async () => {
    vi.useRealTimers();
    daemon(RICH);
    location.hash = "#/photos";
    render(App);
    const thumbs = await screen.findAllByRole("button", { name: /查看大图/ });
    await fireEvent.click(thumbs[0]);
    const viewer = await screen.findByRole("dialog", { name: /查看大图/ });
    expect(viewer).toBeTruthy();

    // 打开 [···] 菜单并展开详情侧栏后扫 axe
    const more = screen.getByTestId("photo-viewer-more");
    await fireEvent.pointerDown(more, { button: 0, ctrlKey: false });
    await fireEvent.click(await screen.findByRole("menuitem", { name: "查看详情" }));
    expect(await screen.findByTestId("photo-viewer-details")).toBeTruthy();
    expect((await scan()).map(fmt)).toEqual([]);

    // 打开居中「添加到公共相册」弹窗后扫 axe
    vi.useRealTimers();
    await fireEvent.pointerDown(more, { button: 0, ctrlKey: false });
    await fireEvent.click(await screen.findByRole("menuitem", { name: "添加到公共相册" }));
    expect(await screen.findByRole("dialog", { name: "添加到公共相册" })).toBeTruthy();
    expect((await scan()).map(fmt)).toEqual([]);
  });

  it("照片页多选批量操作条、··· 菜单内说明项与公共相册「+ 添加照片」选图弹窗（#2191）", async () => {
    vi.useRealTimers();
    daemon(RICH);
    location.hash = "#/photos";
    render(App);
    await screen.findAllByRole("button", { name: /^查看大图/ });

    // 打开右上角「···」菜单（含底部非交互说明项）后扫 axe
    const morePhotos = screen.getByTestId("photos-more-menu");
    await fireEvent.pointerDown(morePhotos, { button: 0, ctrlKey: false });
    expect(await screen.findByTestId("photos-footnote-note")).toBeTruthy();
    expect((await scan()).map(fmt)).toEqual([]);
    await fireEvent.keyDown(document, { key: "Escape" });

    await fireEvent.click(await screen.findByRole("button", { name: "选择" }));
    expect(await screen.findByTestId("photos-selection-bar")).toBeTruthy();
    const firstCheck = (await screen.findAllByRole("checkbox", { name: /^选择照片/ }))[0];
    await fireEvent.click(firstCheck);
    expect((await scan()).map(fmt)).toEqual([]);

    // 切到相册详情页打开「+ 添加照片」选图弹窗扫 axe
    vi.useRealTimers();
    const nav = document.querySelector("aside.sidebar nav");
    await fireEvent.click(nav.querySelectorAll("button")[2]);
    expect(await screen.findByTestId("album-source-subtitle")).toBeTruthy();
    expect((await scan()).map(fmt)).toEqual([]);
    await fireEvent.click(await screen.findByRole("button", { name: /^相机/ }));
    const sourceMore = await screen.findByTestId("album-detail-more");
    await fireEvent.pointerDown(sourceMore, { button: 0, ctrlKey: false });
    expect(await screen.findByTestId("album-source-readonly-note")).toBeTruthy();
    expect((await scan()).map(fmt)).toEqual([]);
    await fireEvent.keyDown(document, { key: "Escape" });
    await fireEvent.click(screen.getByRole("button", { name: "返回相册列表" }));
    await fireEvent.click(await screen.findByRole("button", { name: /^周末相册/ }));
    await fireEvent.click(await screen.findByRole("button", { name: "添加照片" }));
    expect(await screen.findByTestId("album-photo-picker-grid")).toBeTruthy();
    expect((await scan()).map(fmt)).toEqual([]);
  });
});

// ---- 第 2 层：逐项断言 ----

describe("#1132 逐项断言", () => {
  // D2：axe `label` critical 的根因。jsdom 没有 CSS，焦点样式走源码断言。
  it("D2 改名输入框有可访问名称，且不再吞掉焦点可见性", async () => {
    daemon({ devices: [device("a", "客厅的手机")] });
    await open("#/devices");
    await settle();
    await fireEvent.click(screen.getByRole("button", { name: "客厅的手机" }));
    await settle();
    expect(screen.getByRole("textbox", { name: "改名" })).toBeTruthy();
    const src = srcFile("App.svelte");
    const inputChunk = src.slice(src.indexOf("NAME-01: 改名输入框"), src.indexOf("{:else}", src.indexOf("NAME-01: 改名输入框")));
    expect(inputChunk).not.toContain("focus:outline-none");
  });

  // D3：axe `scrollable-region-focusable`——jsdom 测不出溢出，这里钉
  // 结构要求：滚动区自身可聚焦且有名称。
  it("D3 活动记录滚动区可聚焦、有名称", async () => {
    daemon({ audit: [auditEvent(1)] });
    await open("#/log");
    await settle();
    const region = screen.getByRole("region", { name: "活动记录" });
    expect(region.getAttribute("tabindex")).toBe("0");
  });

  // D4：下载中的进度条要有 progressbar 语义，状态行要能被听到。
  it("D4 下载进度条有 role 与数值，状态行在 live 区域里", async () => {
    daemon();
    runUpdate.mockImplementationOnce(({ onPhase, onProgress }) => {
      onPhase("downloading");
      onProgress(42);
      return new Promise(() => {});
    });
    checkUpdate.mockResolvedValueOnce({ version: "9.9.9" });
    await open("#/settings");
    await settle();
    const bar = screen.getByRole("progressbar", { name: "正在下载更新…" });
    expect(bar.getAttribute("aria-valuenow")).toBe("42");
    expect(bar.getAttribute("aria-valuemin")).toBe("0");
    expect(bar.getAttribute("aria-valuemax")).toBe("100");
    expect(bar.closest('[role="status"]')).toBeTruthy();
  });

  // D4：失败状态要能被听到（role=alert），并保留重试出口。
  it("D4 更新失败有 role=alert 与重试", async () => {
    daemon();
    checkUpdate.mockResolvedValueOnce({ version: "9.9.9" });
    runUpdate.mockImplementationOnce(async () => {
      throw new Error("download failed");
    });
    await open("#/settings");
    await settle();
    expect(screen.getByRole("alert").textContent).toContain("更新");
    expect(screen.getByRole("button", { name: "重试" })).toBeTruthy();
  });

  // CodeRabbit（ARIA22）：live region 要先挂载、后写内容——点「检查更新」时
  // 区域和首条消息同时插入，读屏可能不播报首条；区域常驻（空闲时零高度）才补得上。
  // CodeRabbit：App 挂载即自动检查更新（onMount → refresh → checkForUpdate(false)），
  // 桩立即返回 null 会把 updatePhase 推过 idle——把状态行改回条件挂载，本用例
  // 照样绿，判不了「先挂载、后写内容」。按住首轮 refresh 的 status（daemon_status）：
  // 检查还没开始，区域必须已挂载且为空；放行后断言同一节点收到状态文本。
  // 反证：状态行改回 `{#if updatePhase !== "idle"}` 条件挂载 ⇒ 本条红（按住期间区域缺席）。
  it("D4 更新状态区域在自动检查开始前就已挂载，同一节点随后收到状态", async () => {
    daemon();
    let release;
    const gate = new Promise((r) => (release = r));
    const base = invokeMock.getMockImplementation();
    invokeMock.mockImplementation(async (cmd, args) => {
      if (daemonMethodOf(cmd) === "status") return gate.then(() => base(cmd, args));
      return base(cmd, args);
    });
    await open("#/settings");
    await settle();
    // 侧栏服务胶囊也是 role=status，按 testid 定位更新状态区。
    const region = document.querySelector('[data-testid="update-status"]');
    expect(region?.getAttribute("role")).toBe("status");
    // 检查还没开始（updatePhase 仍是 idle）：区域已挂载但没有内容可播报。
    expect(region?.textContent.trim()).toBe("");
    release();
    await settle();
    // ARIA22：写内容的是同一个常驻节点，不是先挂载后替换。
    expect(document.querySelector('[data-testid="update-status"]')).toBe(region);
    expect(region.textContent).toContain("已是最新");
  });

  // D5：切步后焦点掉到 BODY 是卡上原发现。
  it("D5 macOS 向导：切步焦点落在新步骤标题，当前步有 aria-current", async () => {
    invokeMock.mockImplementation(async (cmd) => (cmd === "power_hint" ? { kind: "never" } : null));
    render(
      Wizard,
      {
        target: stage(),
        props: { defaultDir: "/Users/demo/Pictures/P-Pass", configuredLibraryDir: null, onDone: () => {} },
      },
    );
    await settle();
    expect(document.querySelector('[aria-current="step"]').textContent).toContain("1");
    await fireEvent.click(screen.getByRole("button", { name: "继续" }));
    await settle();
    expect(document.activeElement?.tagName).toBe("H2");
    expect(document.querySelector('[aria-current="step"]').textContent).toContain("2");
  });

  it("D5 Windows 向导：切步焦点落在新步骤标题，当前步有 aria-current", async () => {
    invokeMock.mockImplementation(async () => null);
    render(
      WizardWindows,
      {
        target: stage(),
        props: { defaultDir: "/Users/demo/Pictures/P-Pass", configuredLibraryDir: null, onDone: () => {} },
      },
    );
    await settle();
    await fireEvent.click(screen.getByRole("button", { name: "继续" }));
    await settle();
    expect(document.activeElement?.tagName).toBe("H2");
    expect(document.querySelector('[aria-current="step"]').textContent).toContain("2");
  });

  // D6：按钮名重复 ×40 的根因；大图 alt="" 的根因。照片给两张同一分钟的
  // （连拍）——名称唯一只能靠序号兜住，不能靠拍摄时间错开（CodeRabbit）。
  it("D6 缩略图名称各不相同（同一分钟连拍也如此），大图 alt 非空", async () => {
    daemon({
      photos: [photo(1), photo(2), { ...photo(3), taken_at: photo(2).taken_at }],
    });
    await open("#/photos");
    await settle();
    const thumbs = screen.getAllByRole("button", { name: /查看大图/ });
    expect(thumbs.length).toBe(3);
    const names = thumbs.map((b) => b.getAttribute("aria-label"));
    expect(new Set(names).size).toBe(3);
    await fireEvent.click(thumbs[0]);
    await settle();
    const img = screen.getByRole("img", { name: /查看大图/ });
    expect((img.getAttribute("alt") || "").length).toBeGreaterThan(0);
  });

  // 设备行「断开」/「移除」按钮可访问名必须包含设备名。
  it("D10 断开与移除按钮名称带设备名", async () => {
    daemon({
      devices: [
        device("a", "客厅的手机"),
        device("b", "书房的平板"),
        device("c", "旧手机", {
          removal: "disconnected",
          row_state: "disconnected",
          presence: "offline",
          connection: "offline",
        }),
      ],
    });
    await open("#/devices");
    await settle();
    const disconnects = screen.getAllByRole("button", { name: /^断开 / });
    expect(disconnects.length).toBe(2);
    const names = disconnects.map((b) => b.getAttribute("aria-label"));
    expect(names).toContain("断开 客厅的手机");
    expect(names).toContain("断开 书房的平板");
    expect(new Set(names).size).toBe(2);
    const removes = screen.getAllByRole("button", { name: /^移除 / });
    expect(removes.map((b) => b.getAttribute("aria-label"))).toEqual(["移除 旧手机"]);
  });

  // WCAG 1.4.10 + #2234：920×600 以上设备行保持单行 flex-nowrap，名称列以 flex-1 min-w-0 压缩并截断，
  // 窄列宽保证 ≥160px 可用空间；<700px 容器（200% 缩放）经 CSS @container 重排避免横向溢出。
  it("D9 设备行保持单行不换行且名称按钮/改名框受约束不盖住 #ID", async () => {
    daemon({ devices: [device("a", "Galaxy S24 Ultra")] });
    await open("#/devices");
    await settle();

    const nameBtn = screen.getByRole("button", { name: "Galaxy S24 Ultra" });
    const row = nameBtn.closest("li");
    expect(row).toBeTruthy();
    const rowClasses = (row.getAttribute("class") || "").split(/\s+/);
    expect(rowClasses).toContain("flex-nowrap");
    expect(rowClasses).not.toContain("flex-wrap");
    expect(rowClasses).not.toContain("overflow-hidden");

    const nameCol = nameBtn.parentElement;
    const colClasses = (nameCol.getAttribute("class") || "").split(/\s+/);
    expect(colClasses).toContain("flex-1");
    expect(colClasses).toContain("min-w-0");

    // 按钮自身受容器宽度约束，文字由内部 truncate 截断（不把 overflow-hidden 放父级，
    // 避免裁掉按钮外圈 focus-visible:ring-2），完整名称保留在 title。
    const btnClasses = (nameBtn.getAttribute("class") || "").split(/\s+/);
    expect(btnClasses).toContain("max-w-full");
    expect(btnClasses).toContain("min-w-0");
    expect(nameBtn.getAttribute("title")).toContain("Galaxy S24 Ultra");
    const labelSpan = nameBtn.querySelector("span");
    expect(labelSpan).toBeTruthy();
    expect((labelSpan.getAttribute("class") || "").split(/\s+/)).toContain("truncate");
    expect(labelSpan.textContent).toBe("Galaxy S24 Ultra");

    // 点击进入改名态：输入框同样受名称列宽度约束（w-full + min-w-0 + max-w-[260px]），不压过 #ID。
    await fireEvent.click(nameBtn);
    await settle();
    const input = screen.getByRole("textbox", { name: "改名" });
    const inputClasses = (input.getAttribute("class") || "").split(/\s+/);
    expect(inputClasses).toContain("w-full");
    expect(inputClasses).toContain("min-w-0");
    expect(inputClasses).toContain("max-w-[260px]");
  });

  // CodeRabbit（Major）：大图查看器开着时来了配对申请——确认弹窗自动打开，
  // 但两个遮罩同 z-50，查看器还盖在上面又被 inert，用户看到的是一层点不动的
  // 查看器，可操作的确认弹窗反而在底下。修法：确认弹窗打开时把查看器关掉。
  // 反证：去掉 showConfirmModal = true 旁的 photoViewer = null ⇒ 本条红。
  it("配对申请到达时关掉开着的照片查看器，确认弹窗独占最上层", async () => {
    daemon({ photos: [photo(1)] });
    await open("#/photos");
    await settle();
    await fireEvent.click(screen.getAllByRole("button", { name: /查看大图/ })[0]);
    await settle();
    expect(screen.queryByRole("dialog", { name: /查看大图/ })).toBeTruthy();
    // daemon 队列里出现一条申请（事件触发 refresh，重拉 pairing.pending 后自动弹确认框）。
    const base = invokeMock.getMockImplementation();
    invokeMock.mockImplementation(async (cmd, args) => {
      if (daemonMethodOf(cmd) === "pairing.pending") {
        return {
          pending: [
            { node_id: "cc".repeat(64), known: false, name: "客厅的 iPhone", requested_at: NOW, expired: false },
          ],
        };
      }
      return base(cmd, args);
    });
    handlers.get("daemon-event")?.({ payload: { event: "pairing.pending_changed", data: {} } });
    await settle();
    expect(screen.queryByRole("dialog", { name: /查看大图/ })).toBeNull();
    const confirmPanel = screen.getByRole("dialog", { name: "客厅的 iPhone 请求加入" });
    // 独立评审阻断：查看器关、确认弹窗开落在同一轮更新里，交接后焦点必须在
    // 确认弹窗内、背景（main / 侧栏）仍带 inert——查看器的清理不得摘掉确认
    // 弹窗要用的 inert，也不得把焦点抢回缩略图（dialog.svelte 按栈接管）。
    // 反证：dialog.svelte 改回「标记时跳过已 inert 的兄弟 + 清理时无条件摘光、
    // 无条件回触发元素」⇒ 本条红（背景失去 inert、焦点落在弹窗外）。
    expect(confirmPanel.contains(document.activeElement)).toBe(true);
    expect(document.activeElement).not.toBe(document.body);
    expect(document.querySelector("main.content")?.hasAttribute("inert")).toBe(true);
    expect(document.querySelector("aside.sidebar")?.hasAttribute("inert")).toBe(true);
  });
});

// ---- D7 / D12：WCAG 公式直接算 token 对（color-contrast 在 jsdom 不可测的替代）----

function contrast(fgHex, bgHex) {
  const lum = (hex) => {
    const c = [0, 2, 4].map((i) => parseInt(hex.slice(i + 1, i + 3), 16) / 255);
    const [r, g, b] = c.map((s) =>
      s <= 0.04045 ? s / 12.92 : ((s + 0.055) / 1.055) ** 2.4,
    );
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  };
  const [l1, l2] = [lum(fgHex), lum(bgHex)].sort((a, b) => b - a);
  return (l1 + 0.05) / (l2 + 0.05);
}

describe("#1132 对比度（D7 / D12）", () => {
  const value = (k) => tokens.color[k].value.replace(/#([0-9a-f]{6})[0-9a-f]{2}?/i, "#$1");

  // D7：小字 ink-40 直接落纸底时的对比度下限（已移除角落 version-footer，仅保留 token 数学校验）。
  it("D7 ink-40 on paper ≥ 4.5:1（去掉半透明后的小字下限）", () => {
    expect(contrast(value("ink-40"), value("paper"))).toBeGreaterThanOrEqual(4.5);
  });

  // D12：焦点环用克制 2px ring-ring（ink-40 全量，在 paper 上 ≥ 4.5:1），且不再与全局 outline 叠加。
  it("D12 焦点环 ink-40 on paper ≥ 3:1，且不再用 50% 透明或全局粗黑 outline 叠环", () => {
    expect(contrast(value("ink-40"), value("paper"))).toBeGreaterThanOrEqual(3);
    for (const f of [
      "lib/components/ui/button/button.svelte",
      "lib/components/ui/input/input.svelte",
      "lib/components/ui/dialog/dialog.svelte",
    ]) {
      const src = srcFile(f);
      expect(src).not.toContain("ring-ring/50");
      expect(src).toContain("focus-visible:ring-2");
      expect(src).toContain("focus-visible:ring-ring");
    }
    expect(srcFile("App.svelte")).not.toContain(":global(:focus-visible)");
  });

  // D7 同类（CodeRabbit）：向导/设备/活动/设置的错误码行也是 12px 半透明小字
  // ——act 压 80% 后纸底 4.03:1、act-bg 上 3.56:1，都低于 4.5。同 D7 口径：
  // 去掉半透明，act 直接落底（纸底 5.70:1、act-bg 4.86:1）。
  // CodeRabbit：按独立的类名 token 检查，不依赖类名顺序——旧断言只认
  // 「text-[12px] opacity-80」这个固定子串，写成 `opacity-80 text-[12px]` 就漏。
  // 逐个 class 属性看：凡带 text-[12px] 的元素不得再压任何透明度（12px 小字一律全量色）。
  // 反证：往任一 12px 元素的 class 里加回 opacity-80（顺序不限）⇒ 本条红。
  it("D7 同类：错误码行不再压透明度，act 在纸底 / act-bg ≥ 4.5:1", () => {
    expect(contrast(value("act"), value("paper"))).toBeGreaterThanOrEqual(4.5);
    expect(contrast(value("act"), value("act-bg"))).toBeGreaterThanOrEqual(4.5);
    for (const f of ["App.svelte", "Wizard.svelte", "WizardWindows.svelte"]) {
      for (const m of srcFile(f).matchAll(/class="([^"]*)"/g)) {
        const cls = m[1].split(/\s+/);
        expect(
          cls.includes("text-[12px]") && cls.some((c) => /^opacity-/.test(c)),
          `${f}: 12px 小字压了透明度「${m[1]}」`,
        ).toBe(false);
      }
    }
  });
});
