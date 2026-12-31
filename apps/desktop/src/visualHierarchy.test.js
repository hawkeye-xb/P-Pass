// @vitest-environment jsdom
//
// #2083 + #2084 桌面端视觉层级、可点性、降噪与向导焦点真实 DOM 行为回归：
// 挂载真实 NavItem / App / Wizard / WizardWindows 组件，断言渲染 class、
// 无障碍名、tooltip、焦点目标与 #2079 先断开再移除分支均按规范生效。
import { cleanup, fireEvent, render, screen, within } from "@testing-library/svelte";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import HouseIcon from "@lucide/svelte/icons/house";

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

import { open as openDialog, confirm as confirmDialog } from "@tauri-apps/plugin-dialog";
import { check as checkUpdate } from "@tauri-apps/plugin-updater";
import { openUrl } from "@tauri-apps/plugin-opener";
import { runUpdate } from "./lib/updateFlow.js";
import App from "./App.svelte";
import Wizard from "./Wizard.svelte";
import WizardWindows from "./WizardWindows.svelte";
import { NavItem } from "$lib/components/ui/nav-item";
import { daemonMethodOf } from "./lib/daemonApi.js";

const NOW = 1_800_000_000_000;

function makeDevice(ch, name, extra = {}) {
  return {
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
  };
}

function setupDaemon({
  devices = [],
  photos = [],
  audit = [],
  testBuild = false,
  wizardState = { show_wizard: false },
  statusError = null,
  devicesError = null,
  pairedOverride = null,
  photoCountOverride = null,
  removedDevices = 0,
  lastBackupOverall = null,
} = {}) {
  invokeMock.mockImplementation(async (cmd) => {
    switch (daemonMethodOf(cmd) ? "daemon" : cmd) {
      case "wizard_state":
        return wizardState;
      case "platform_ux":
        return { close_to_tray_hint: false, overlay_titlebar: true, sleep_owner: "user" };
      case "service_state":
        return { state: "running" };
      case "is_test_build":
        return testBuild;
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
            if (statusError) throw new Error(statusError);
            return {
              version: "v0.6.0",
              pending_pairs: 0,
              photo_sources: photoCountOverride ?? photos.length,
              photo_count: photoCountOverride ?? photos.length,
              paired_devices:
                pairedOverride ?? devices.filter((d) => d.removal === "none").length,
              disconnected_devices: devices.filter((d) => d.removal === "disconnected").length,
              removed_devices: removedDevices,
              library_dir: "/Users/demo/照片库",
              disk_free_bytes: 5_000_000_000,
              disk_total_bytes: 100_000_000_000,
              disk_encryption: "on",
            };
          case "devices.list":
            if (devicesError) throw new Error(devicesError);
            return { devices, last_backup_overall: lastBackupOverall };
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
                { album_id: "shared-1", kind: "shared", name: "周末出游", cover_hash: null, item_count: 0 },
                { album_id: "source-1", kind: "source", name: "相册来源", owner_device: devices[0]?.node_id, cover_hash: null, item_count: 2 },
              ],
            };
          case "album.items":
            return {
              albums_rev: 1,
              album_id: "shared-1",
              items: [{ asset: { hash: "a".repeat(64), media_type: "photo", taken_at: 0 } }],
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

function tokensOf(el) {
  return new Set((el.getAttribute("class") || "").split(/\s+/).filter(Boolean));
}

async function openApp(hash = "") {
  location.hash = hash;
  render(App);
  await vi.advanceTimersByTimeAsync(0);
}

describe("#2083 + #2084 桌面端视觉权重、降噪、可点性与向导焦点", () => {
  beforeEach(() => {
    vi.useFakeTimers();
    vi.setSystemTime(NOW);
    location.hash = "";
    localStorage.clear();
    localStorage.setItem("ppass.locale", "zh");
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
    invokeMock.mockReset();
    handlers.clear();
  });

  it("#2092 + #2182 NavItem 选中态保留浅纸底与加粗，去掉多余 1px 内阴影与左侧竖条", () => {
    render(NavItem, { icon: HouseIcon, label: "总览", active: true });
    render(NavItem, { icon: HouseIcon, label: "照片", active: false });

    const activeBtn = screen.getByRole("button", { name: "总览" });
    const activeTokens = tokensOf(activeBtn);
    expect(activeBtn.getAttribute("aria-current")).toBe("page");
    expect(activeTokens.has("data-[active=true]:bg-paper")).toBe(true);
    expect(activeTokens.has("data-[active=true]:text-ink")).toBe(true);
    expect(activeTokens.has("data-[active=true]:font-semibold")).toBe(true);
    expect(Array.from(activeTokens).some((c) => c.includes("shadow-[inset"))).toBe(false);
    expect(Array.from(activeTokens).some((c) => c.includes("before:"))).toBe(false);
    expect(activeTokens.has("focus-visible:ring-2")).toBe(true);

    const idleBtn = screen.getByRole("button", { name: "照片" });
    expect(idleBtn.getAttribute("aria-current")).toBeNull();
    expect(tokensOf(idleBtn).has("data-[active=false]:hover:bg-hairline/60")).toBe(true);
  });

  it("#2092 总览 0 台态突出添加第一台设备卡并附手机端下载引导，隐藏空状态与活动区", async () => {
    setupDaemon({ devices: [] });
    openUrl.mockClear();
    await openApp("#/overview");

    expect(screen.queryByTestId("overview-summary-strip")).toBeNull();
    expect(screen.queryByTestId("overview-grid")).toBeNull();
    expect(screen.queryByTestId("overview-backup-card")).toBeNull();
    expect(screen.queryByTestId("overview-activity-card")).toBeNull();

    const emptyCard = screen.getByTestId("overview-empty-add");
    expect(emptyCard.textContent).toContain("添加第一台设备");
    const qrPrimaryBtn = screen.getByRole("button", { name: "显示配对二维码" });
    expect(tokensOf(qrPrimaryBtn).has("bg-primary")).toBe(true);
    expect(screen.getByRole("button", { name: "无法扫码？复制配对码" })).toBeTruthy();

    const dlLink = screen.getByTestId("mobile-download-empty");
    expect(dlLink.textContent).toContain("还没装手机端？前往官网下载");
    await fireEvent.click(dlLink);
    await vi.advanceTimersByTimeAsync(0);
    expect(openUrl).toHaveBeenCalledWith("https://p-pass.hawkeye-xb.com");
  });

  it("#2092 总览日常态呈现 3 层视觉金字塔、摘要跳转、安静时间线与动态条数伸缩", async () => {
    let roCallback = null;
    const origRO = globalThis.ResizeObserver;
    globalThis.ResizeObserver = class {
      constructor(cb) {
        roCallback = cb;
      }
      observe() {}
      disconnect() {}
    };

    try {
      const devs = Array.from({ length: 5 }, (_, i) =>
        makeDevice(String.fromCharCode(97 + i), `设备${i + 1}`, {
          last_activity_at: NOW - i * 10_000,
          ...(i === 0 ? { row_state: "needs_attention", needs_attention: true } : {}),
        }),
      );
      const events = Array.from({ length: 8 }, (_, i) => ({
        id: `e${i}`,
        ts: NOW - (i + 1) * 60_000,
        kind: "pair.accepted",
        actor: "a".repeat(64),
        payload: {},
      }));

      setupDaemon({ devices: devs, audit: events });
      await openApp("#/overview");

      // 顶层：Hero 标题 + 右上角次级「添加设备」按钮 + 3 项摘要带
      const addBtn = screen.getByRole("button", { name: "添加设备" });
      expect(tokensOf(addBtn).has("bg-primary")).toBe(false);
      expect(tokensOf(addBtn).has("border-border-strong")).toBe(true);

      const strip = screen.getByTestId("overview-summary-strip");
      expect(strip.closest('[data-slot="card"]')).toBeNull();
      expect(strip.textContent).toContain("已配对设备 5 台");
      expect(strip.textContent).toContain("磁盘可用");
      const healthBtn = screen.getByTestId("overview-health-btn");
      expect(healthBtn.textContent).toContain("1 台设备需关注");

      // 高度较小（矮窗）：ResizeObserver 推入窄高内容区，设备与活动条数同步收紧
      roCallback?.([{ contentRect: { width: 900, height: 420 } }]);
      await vi.advanceTimersByTimeAsync(0);
      const overviewGrid = screen.getByTestId("overview-grid");
      expect(tokensOf(overviewGrid).has("overview-grid")).toBe(true);
      expect(Array.from(overviewGrid.children).map((el) => el.getAttribute("data-testid"))).toEqual([
        "overview-backup-card",
        "overview-activity-card",
      ]);
      const backupCard = screen.getByTestId("overview-backup-card");
      const activityCard = screen.getByTestId("overview-activity-card");
      expect(backupCard.querySelectorAll("ul li")).toHaveLength(1);
      expect(activityCard.querySelectorAll("ul li")).toHaveLength(2);

      // 高度变大（高窗）：动态展开更多设备与活动动态，同时右栏收紧上限至 6 条以不压过左栏
      roCallback?.([{ contentRect: { width: 900, height: 860 } }]);
      await vi.advanceTimersByTimeAsync(0);
      expect(backupCard.querySelectorAll("ul li")).toHaveLength(5);
      expect(activityCard.querySelectorAll("ul li")).toHaveLength(6);

      // 底层安静时间线：不套白卡边框、不用 <b> 加粗、「查看全部 ›」与「最近活动」标题同行右上角
      expect(activityCard.closest('[data-slot="card"]')).toBeNull();
      expect(activityCard.querySelector("ul b")).toBeNull();
      const allActivityBtn = within(activityCard).getByRole("button", { name: /查看全部/ });
      const activityHeaderRow = activityCard.firstElementChild;
      expect(activityHeaderRow.querySelector("h3")?.textContent).toContain("最近活动");
      expect(activityHeaderRow.contains(allActivityBtn)).toBe(true);
      expect(tokensOf(activityHeaderRow).has("justify-between")).toBe(true);

      // 备份状态设备行显示次行并可点击直达设备页
      const firstDeviceRow = backupCard.querySelector("ul li button");
      expect(firstDeviceRow?.textContent).toContain("设备1");
      expect(firstDeviceRow?.textContent).toContain("未备份");
      await fireEvent.click(firstDeviceRow);
      await vi.advanceTimersByTimeAsync(0);
      expect(screen.getByTestId("page-devices")).toBeTruthy();

      // 切回总览，点击摘要带「1 台设备需关注」直达设备页
      await fireEvent.click(screen.getByRole("button", { name: "总览" }));
      await vi.advanceTimersByTimeAsync(0);
      await fireEvent.click(screen.getByTestId("overview-health-btn"));
      await vi.advanceTimersByTimeAsync(0);
      expect(screen.getByTestId("page-devices")).toBeTruthy();
    } finally {
      globalThis.ResizeObserver = origRO;
    }
  });

  it("#2092 总览无异常设备时摘要带显示绿点「一切正常」", async () => {
    setupDaemon({ devices: [makeDevice("a", "客厅的手机")] });
    await openApp("#/overview");

    const strip = screen.getByTestId("overview-summary-strip");
    expect(strip.textContent).toContain("一切正常");
    expect(screen.queryByTestId("overview-health-btn")).toBeNull();
    expect(strip.querySelector(".bg-safe")).toBeTruthy();
  });

  it("#2092 二维码弹窗删去 desktop-name 行、统一间距顺序并含官网下载引导", async () => {
    setupDaemon({ devices: [makeDevice("a", "客厅的手机")] });
    openUrl.mockClear();
    await openApp("#/overview");
    await fireEvent.click(screen.getByRole("button", { name: "添加设备" }));
    await vi.advanceTimersByTimeAsync(0);

    const qrDialog = screen.getByRole("dialog", { name: "配对二维码" });
    const dialogTokens = tokensOf(qrDialog);
    expect(dialogTokens.has("flex-col")).toBe(true);
    expect(dialogTokens.has("gap-[14px]")).toBe(true);
    expect(screen.queryByTestId("desktop-name")).toBeNull();
    const dialogChildTags = Array.from(qrDialog.children).map((el) => el.tagName);
    expect(dialogChildTags).toEqual(["H3", "IMG", "P", "DIV", "BUTTON", "BUTTON"]);

    const closeBtn = screen.getByRole("button", { name: "关闭" });
    const closeTokens = tokensOf(closeBtn);
    expect(closeTokens.has("bg-primary")).toBe(false);
    expect(closeTokens.has("border-border-strong")).toBe(true);

    const dlModalBtn = screen.getByTestId("mobile-download-modal");
    expect(dlModalBtn.textContent).toContain("还没装手机端？前往官网下载");
    await fireEvent.click(dlModalBtn);
    await vi.advanceTimersByTimeAsync(0);
    expect(openUrl).toHaveBeenCalledWith("https://p-pass.hawkeye-xb.com");
  });

  it("#2168 920×600 最小窗口下添加设备配对弹窗约束视口高度并按视口缩放二维码，防纵向溢出", async () => {
    setupDaemon({ devices: [makeDevice("a", "客厅的手机")] });
    await openApp("#/overview");
    await fireEvent.click(screen.getByRole("button", { name: "添加设备" }));
    await vi.advanceTimersByTimeAsync(0);

    const qrDialog = screen.getByRole("dialog", { name: "配对二维码" });
    const dialogTokens = tokensOf(qrDialog);
    expect(dialogTokens.has("max-h-[calc(100vh-2rem)]")).toBe(true);
    expect(dialogTokens.has("overflow-y-auto")).toBe(true);
    expect(tokensOf(qrDialog.parentElement).has("p-4")).toBe(true);

    const qrImg = screen.getByTestId("pair-qr");
    const qrTokens = tokensOf(qrImg);
    expect(qrTokens.has("aspect-square")).toBe(true);
    expect(qrTokens.has("shrink-0")).toBe(true);
    expect(
      [...qrTokens].some((tok) => tok.startsWith("w-[min(") && tok.includes("100vh")),
    ).toBe(true);

    // 关键内容完整留在弹窗内（标题 + 二维码 + 说明 + 刷新/关闭按钮 + 复制配对码 + 官网下载引导）
    expect(qrDialog.textContent).toContain("配对二维码");
    expect(qrDialog.textContent).toContain("用家人手机上的 P-Pass 扫描");
    expect(within(qrDialog).getByRole("button", { name: "刷新二维码" })).toBeTruthy();
    expect(within(qrDialog).getByRole("button", { name: "关闭" })).toBeTruthy();
    expect(within(qrDialog).getByRole("button", { name: "无法扫码？复制配对码" })).toBeTruthy();
    expect(within(qrDialog).getByTestId("mobile-download-modal")).toBeTruthy();
  });

  it("#2092 设置页删除角落版本号、版本行上移至检查更新前、行高紧凑且全部交互无回归", async () => {
    setupDaemon({ devices: [makeDevice("a", "客厅的手机")], testBuild: true });
    openUrl.mockClear();
    confirmDialog.mockClear();
    openDialog.mockResolvedValueOnce(null);
    await openApp("#/settings");

    // 角落版本号已彻底删除
    expect(document.querySelector(".version-footer")).toBeNull();
    expect(document.querySelector("footer")).toBeNull();

    const layers = screen.getByTestId("settings-layers");
    expect(tokensOf(layers).has("settings-grid")).toBe(true);
    expect(screen.queryByTestId("settings-primary-col")).toBeNull();
    expect(Array.from(layers.children).map((el) => el.getAttribute("data-testid"))).toEqual([
      "settings-library-card",
      "settings-secondary-col",
      "settings-danger-zone",
    ]);
    expect(tokensOf(layers.children[0]).has("settings-library-card")).toBe(true);
    expect(tokensOf(layers.children[1]).has("settings-secondary-col")).toBe(true);
    expect(tokensOf(layers.children[1]).has("gap-[22px]")).toBe(true);
    expect(tokensOf(layers.children[2]).has("settings-danger-card")).toBe(true);

    // ① 核心区：路径、磁盘水位、打开/搬迁交互（更改照片库位置默认折叠降权，展开后触发）
    const libCard = screen.getByTestId("settings-library-card");
    expect(libCard.textContent).toContain("/Users/demo/照片库");
    expect(screen.getByRole("progressbar", { name: "磁盘空间" }).getAttribute("aria-valuenow")).toBe("95");
    await fireEvent.click(screen.getByRole("button", { name: "打开照片库" }));
    await vi.advanceTimersByTimeAsync(0);
    expect(invokeMock).toHaveBeenCalledWith("reveal_library");
    const relocateToggle = screen.getByTestId("change-library-toggle");
    expect(relocateToggle.getAttribute("aria-expanded")).toBe("false");
    expect(screen.queryByTestId("change-library")).toBeNull();
    await fireEvent.click(relocateToggle);
    expect(relocateToggle.getAttribute("aria-expanded")).toBe("true");
    const changeBtn = screen.getByTestId("change-library");
    expect(tokensOf(changeBtn).has("underline")).toBe(true);
    expect(tokensOf(changeBtn).has("bg-transparent")).toBe(true);
    await fireEvent.click(changeBtn);
    await vi.advanceTimersByTimeAsync(0);
    expect(invokeMock).toHaveBeenCalledWith("pick_library_dir", {
      fromDefault: false,
      title: "更改照片库位置",
    });

    // ② 右列拆分组：独立语言卡 + 独立「关于」分组（标题在卡外顶部）+ 统一 48px 行高与分割线
    const secondaryCol = screen.getByTestId("settings-secondary-col");
    const langCard = within(secondaryCol).getByTestId("settings-language-card");
    const aboutGroup = within(secondaryCol).getByTestId("settings-about-group");
    const aboutCard = within(aboutGroup).getByTestId("about-card");
    expect(langCard.getAttribute("data-size")).toBe("flush");
    expect(aboutCard.getAttribute("data-size")).toBe("flush");
    expect(aboutCard.contains(langCard)).toBe(false);
    expect(aboutCard.querySelector("h3")).toBeNull();
    const aboutHeading = within(aboutGroup).getByRole("heading", { level: 3, name: "关于" });
    expect(aboutCard.contains(aboutHeading)).toBe(false);

    const langRow = within(langCard).getByTestId("settings-language");
    expect(aboutCard.contains(langRow)).toBe(false);
    const langRowTokens = tokensOf(langRow);
    expect(langRowTokens.has("flex")).toBe(true);
    expect(langRowTokens.has("min-h-[48px]")).toBe(true);
    expect(langRowTokens.has("items-center")).toBe(true);
    expect(langRowTokens.has("justify-between")).toBe(true);
    expect(langRowTokens.has("gap-[12px]")).toBe(true);
    expect(langRowTokens.has("px-[22px]")).toBe(true);
    expect(langRowTokens.has("border-b")).toBe(false);
    const langTrigger = within(langRow).getByTestId("settings-language-select");
    const triggerTokens = tokensOf(langTrigger);
    expect(langTrigger.getAttribute("data-size")).toBe("sm");
    expect(triggerTokens.has("min-w-[144px]")).toBe(true);
    expect(triggerTokens.has("outline-none")).toBe(true);
    expect(triggerTokens.has("focus-visible:ring-2")).toBe(true);
    expect(triggerTokens.has("focus-visible:ring-ring")).toBe(true);
    expect(langCard.firstElementChild).toBe(langRow);

    const shellRow = screen.getByTestId("about-shell-version");
    expect(shellRow.textContent).toContain("v0.6.0");
    expect(screen.getByTestId("about-test-build").textContent).toBe("测试版");
    const serviceRow = screen.getByTestId("about-service-version");
    expect(serviceRow.textContent).toContain("v0.6.0");

    const checkBtn = screen.getByRole("button", { name: "检查更新" });
    expect(tokensOf(checkBtn).has("h-[30px]")).toBe(true);
    expect(tokensOf(checkBtn).has("min-h-[30px]")).toBe(true);

    // 确认 DOM 顺序：壳版本 → 服务版本 → 检查更新（含内联更新状态）→ 外链，且全行统一 48px 最小高与水平内边距
    const cardChildren = Array.from(aboutCard.children);
    const shellIdx = cardChildren.findIndex((el) => el.contains(shellRow));
    const serviceIdx = cardChildren.findIndex((el) => el.contains(serviceRow));
    const updateIdx = cardChildren.findIndex((el) => el.contains(checkBtn));
    const linkIdx = cardChildren.findIndex((el) => el.getAttribute("data-testid") === "about-link-website");
    expect(shellIdx).toBeLessThan(serviceIdx);
    expect(serviceIdx).toBeLessThan(updateIdx);
    expect(updateIdx).toBeLessThan(linkIdx);
    expect(linkIdx).toBe(updateIdx + 1);

    const shellRowEl = cardChildren[shellIdx];
    const serviceRowEl = cardChildren[serviceIdx];
    const updateRowEl = cardChildren[updateIdx];
    const linkRowEl = cardChildren[linkIdx];
    for (const rowEl of [shellRowEl, serviceRowEl, updateRowEl, linkRowEl]) {
      const toks = tokensOf(rowEl);
      expect(toks.has("min-h-[48px]")).toBe(true);
      expect(toks.has("px-[22px]")).toBe(true);
    }
    expect(tokensOf(shellRowEl).has("border-t")).toBe(false);
    for (const rowEl of [serviceRowEl, updateRowEl, linkRowEl]) {
      const toks = tokensOf(rowEl);
      expect(toks.has("border-t")).toBe(true);
      expect(toks.has("border-divider")).toBe(true);
    }

    // 短更新状态（「已是最新版本。」）收进「软件更新」行内，不再单起带顶部分割线的独立区块
    const updateStatus = within(updateRowEl).getByTestId("update-status");
    expect(updateStatus.getAttribute("role")).toBe("status");
    expect(updateStatus.textContent).toContain("已是最新版本");
    expect(tokensOf(updateStatus).has("border-t")).toBe(false);
    expect(tokensOf(updateStatus).has("col-start-1")).toBe(true);
    expect(tokensOf(updateStatus).has("row-start-2")).toBe(true);

    // 先清空挂载期自动检查记录，再点击「检查更新」，确保只测点击本身
    checkUpdate.mockClear();
    await fireEvent.click(checkBtn);
    await vi.advanceTimersByTimeAsync(0);
    expect(checkUpdate).toHaveBeenCalledTimes(1);

    await fireEvent.click(screen.getByTestId("about-link-website"));
    await vi.advanceTimersByTimeAsync(0);
    expect(openUrl).toHaveBeenCalledWith("https://p-pass.hawkeye-xb.com/zh/");

    // ③ 危险区：紧凑横排（左标题与后果 + 右红色危险按钮），容器保持中性纸卡
    const dangerZone = screen.getByTestId("settings-danger-zone");
    const dangerTokens = tokensOf(dangerZone);
    expect(dangerTokens.has("flex-row")).toBe(true);
    expect(dangerTokens.has("justify-between")).toBe(true);
    expect(dangerTokens.has("border-act")).toBe(false);
    expect(dangerTokens.has("bg-act-bg")).toBe(false);
    const stopHeading = screen.getByRole("heading", { name: "停止后台服务" });
    expect(tokensOf(stopHeading).has("text-ink")).toBe(true);
    expect(tokensOf(stopHeading).has("text-act")).toBe(false);
    expect(dangerZone.textContent).toContain("停止后备份暂停");
    const stopBtn = screen.getByRole("button", { name: "停止后台服务" });
    expect(tokensOf(stopBtn).has("text-act")).toBe(true);
    await fireEvent.click(stopBtn);
    await vi.advanceTimersByTimeAsync(0);
    expect(confirmDialog).toHaveBeenCalled();
    expect(invokeMock).toHaveBeenCalledWith("stop_daemon");
  });

  it("#2551 软件更新状态常驻复用同一节点（ARIA22）：短状态行内展示、进度与失败跨全宽且均无独立顶部分割线", async () => {
    setupDaemon({ devices: [makeDevice("a", "客厅的手机")] });
    let releaseStatus;
    const statusGate = new Promise((r) => (releaseStatus = r));
    const baseInvoke = invokeMock.getMockImplementation();
    invokeMock.mockImplementation(async (cmd, args) => {
      if (daemonMethodOf(cmd) === "status") return statusGate.then(() => baseInvoke(cmd, args));
      return baseInvoke(cmd, args);
    });

    let resolveCheck;
    checkUpdate.mockImplementationOnce(() => new Promise((r) => (resolveCheck = r)));

    await openApp("#/settings");

    const updateRow = screen.getByTestId("about-update-row");
    const statusNode = within(updateRow).getByTestId("update-status");
    const checkBtn = within(updateRow).getByRole("button", { name: "检查更新" });

    // 1. idle：常驻挂载且为空，零顶边距与零分割线
    expect(statusNode.getAttribute("role")).toBe("status");
    expect(statusNode.textContent.trim()).toBe("");
    expect(tokensOf(statusNode).has("border-t")).toBe(false);
    expect(tokensOf(statusNode).has("mt-[2px]")).toBe(false);
    expect(tokensOf(statusNode).has("mt-[8px]")).toBe(false);

    // 2. checking：复用同一 DOM 节点，短状态收进左列次级文案，检查更新按钮跨两行居中
    releaseStatus();
    await vi.advanceTimersByTimeAsync(0);
    expect(within(updateRow).getByTestId("update-status")).toBe(statusNode);
    expect(statusNode.textContent).toContain("正在检查更新");
    expect(tokensOf(statusNode).has("border-t")).toBe(false);
    expect(tokensOf(statusNode).has("col-start-1")).toBe(true);
    expect(tokensOf(statusNode).has("row-start-2")).toBe(true);
    expect(tokensOf(checkBtn).has("row-span-2")).toBe(true);

    // 3. up-to-date：同一节点更新为「已是最新版本。」，不单起分割线行
    resolveCheck(null);
    await vi.advanceTimersByTimeAsync(0);
    expect(within(updateRow).getByTestId("update-status")).toBe(statusNode);
    expect(statusNode.textContent).toContain("已是最新版本");
    expect(tokensOf(statusNode).has("border-t")).toBe(false);
    expect(tokensOf(statusNode).has("col-start-1")).toBe(true);
    expect(tokensOf(statusNode).has("row-start-2")).toBe(true);

    // 4. downloading：同一节点跨两列承载 progressbar，仍在 role="status" 内且无顶部分割线
    let rejectDownload;
    checkUpdate.mockResolvedValueOnce({ version: "9.9.9" });
    confirmDialog.mockResolvedValueOnce(true);
    runUpdate.mockImplementationOnce(({ onPhase, onProgress }) => {
      onPhase("downloading");
      onProgress(42);
      return new Promise((_, reject) => (rejectDownload = reject));
    });
    await fireEvent.click(checkBtn);
    await vi.advanceTimersByTimeAsync(0);
    expect(within(updateRow).getByTestId("update-status")).toBe(statusNode);
    expect(tokensOf(statusNode).has("border-t")).toBe(false);
    expect(tokensOf(statusNode).has("col-span-2")).toBe(true);
    expect(tokensOf(checkBtn).has("row-span-2")).toBe(false);
    const progressbar = within(statusNode).getByRole("progressbar", { name: "正在下载更新…" });
    expect(progressbar.getAttribute("aria-valuenow")).toBe("42");

    // 5. failed：同一节点切换为 alert + 重试按钮，仍无独立分割线
    rejectDownload(new Error("download failed"));
    await vi.advanceTimersByTimeAsync(0);
    expect(within(updateRow).getByTestId("update-status")).toBe(statusNode);
    expect(tokensOf(statusNode).has("border-t")).toBe(false);
    expect(tokensOf(statusNode).has("col-span-2")).toBe(true);
    expect(within(statusNode).getByRole("alert").textContent).toContain("更新");
    expect(within(statusNode).getByRole("button", { name: "重试" })).toBeTruthy();
  });

  it("#2227 920×600 最小窗口下设置页语言行与下拉宽度约束不超宽、单行容纳且不溢屏", async () => {
    const origClientW = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientWidth");
    const origScrollW = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "scrollWidth");
    const origGetRect = HTMLElement.prototype.getBoundingClientRect;

    const MIN_WIN_W = 920;
    const SIDEBAR_W = 64; // <1080px 折叠侧栏
    const CONTENT_W = MIN_WIN_W - SIDEBAR_W; // 856px
    const PAD_X = 76; // 38px * 2
    const INNER_W = CONTENT_W - PAD_X; // 780px（<860px 容器断点，单列铺满）
    const ABOUT_MIN_COL_W = 300; // >=860px 双列时 minmax(300px, 1fr)

    const pxToken = (toks, prefix) => {
      const hit = [...toks].find((c) => c.startsWith(prefix));
      const m = hit?.match(/\[(\d+)px\]/);
      return m ? Number(m[1]) : 0;
    };

    // 由真实 DOM class token 推导语言行所需最小宽度：改大 min-w-[…] 或加长 padding 时立刻判红
    const langRowDemand = (row) => {
      const rowTokens = tokensOf(row);
      const trigger = row.querySelector('[data-testid="settings-language-select"]');
      const triggerTokens = tokensOf(trigger);
      const padX = pxToken(rowTokens, "px-[") * 2;
      const gap = pxToken(rowTokens, "gap-[");
      const triggerMinW = pxToken(triggerTokens, "min-w-[");
      const labelLen = (row.querySelector("span")?.textContent || "").trim().length;
      return padX + labelLen * 15 + gap + triggerMinW;
    };

    Object.defineProperty(HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get() {
        if (this.matches?.("main.content")) return CONTENT_W;
        if (this.getAttribute?.("data-testid") === "settings-language-card") return INNER_W;
        if (this.getAttribute?.("data-testid") === "about-card") return INNER_W;
        if (this.getAttribute?.("data-testid") === "settings-language") return INNER_W;
        return 0;
      },
    });
    Object.defineProperty(HTMLElement.prototype, "scrollWidth", {
      configurable: true,
      get() {
        if (this.matches?.("main.content")) {
          const row = this.querySelector('[data-testid="settings-language"]');
          return Math.max(CONTENT_W, row ? PAD_X + langRowDemand(row) : CONTENT_W);
        }
        if (this.getAttribute?.("data-testid") === "settings-language") {
          return Math.max(INNER_W, langRowDemand(this));
        }
        return 0;
      },
    });
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.matches?.("main.content")) {
        return { top: 0, bottom: 600, left: SIDEBAR_W, right: MIN_WIN_W, width: CONTENT_W, height: 600 };
      }
      if (this.getAttribute?.("data-testid") === "settings-language") {
        const w = Math.max(INNER_W, langRowDemand(this));
        return { top: 381, bottom: 438, left: 102, right: 102 + w, width: w, height: 57 };
      }
      if (this.getAttribute?.("data-testid") === "settings-language-select") {
        const w = pxToken(tokensOf(this), "min-w-[");
        return { top: 391, bottom: 427, left: 860 - w, right: 860, width: w, height: 36 };
      }
      return { top: 0, bottom: 0, left: 0, right: 0, width: 0, height: 0 };
    };

    try {
      setupDaemon({ devices: [makeDevice("a", "客厅的手机")] });
      await openApp("#/settings");

      const mainContent = document.querySelector("main.content");
      const langRow = screen.getByTestId("settings-language");
      const trigger = within(langRow).getByTestId("settings-language-select");

      // 单行容纳、不可折行超宽
      expect(tokensOf(langRow).has("flex-wrap")).toBe(false);
      expect(tokensOf(trigger).has("whitespace-nowrap")).toBe(true);
      expect(langRowDemand(langRow)).toBeLessThanOrEqual(ABOUT_MIN_COL_W);
      expect(langRow.scrollWidth).toBeLessThanOrEqual(langRow.clientWidth);
      expect(mainContent.scrollWidth).toBeLessThanOrEqual(mainContent.clientWidth);
      expect(trigger.getBoundingClientRect().right).toBeLessThanOrEqual(MIN_WIN_W);
      expect(langRow.getBoundingClientRect().right).toBeLessThanOrEqual(MIN_WIN_W);
    } finally {
      HTMLElement.prototype.getBoundingClientRect = origGetRect;
      if (origClientW) Object.defineProperty(HTMLElement.prototype, "clientWidth", origClientW);
      else delete HTMLElement.prototype.clientWidth;
      if (origScrollW) Object.defineProperty(HTMLElement.prototype, "scrollWidth", origScrollW);
      else delete HTMLElement.prototype.scrollWidth;
    }
  });

  it("#2084 + #2079 设备页显示改名铅笔提示、文件夹文字按钮，并保留已配对「断开」/已断开「移除」的柔和危险权重", async () => {
    setupDaemon({
      devices: [
        makeDevice("a", "客厅的手机", { removal: "none" }),
        makeDevice("b", "卧室的手机", { removal: "disconnected" }),
      ],
    });
    await openApp("#/devices");

    // 改名按钮保持精确可访问名，同时内含 aria-hidden 铅笔图标与 group 悬停联动
    const renameBtn = screen.getByRole("button", { name: "客厅的手机" });
    expect(tokensOf(renameBtn).has("group")).toBe(true);
    expect(tokensOf(renameBtn).has("no-underline")).toBe(true);
    expect(tokensOf(renameBtn).has("hover:underline")).toBe(true);
    const pencilSvg = renameBtn.querySelector("svg");
    expect(pencilSvg).toBeTruthy();
    expect(pencilSvg.getAttribute("aria-hidden")).toBe("true");
    expect(tokensOf(pencilSvg).has("size-[13px]")).toBe(true);

    // 文件夹按钮展示文字「文件夹」且带完整 aria-label
    const pairedFolderBtn = screen.getByRole("button", { name: "打开文件夹 客厅的手机" });
    expect(pairedFolderBtn.textContent?.trim()).toBe("文件夹");
    expect(tokensOf(pairedFolderBtn).has("text-[13.5px]")).toBe(true);
    expect(tokensOf(pairedFolderBtn).has("text-ink-60")).toBe(true);
    expect(tokensOf(pairedFolderBtn).has("no-underline")).toBe(true);

    // #2079：已配对行只显示「断开」，已断开行只显示「移除」，均采用柔和危险权重
    const disconnectBtn = screen.getByRole("button", { name: "断开 客厅的手机" });
    expect(screen.queryByRole("button", { name: "移除 客厅的手机" })).toBeNull();
    const removeBtn = screen.getByRole("button", { name: "移除 卧室的手机" });
    expect(screen.queryByRole("button", { name: "断开 卧室的手机" })).toBeNull();

    for (const actionBtn of [disconnectBtn, removeBtn]) {
      const cls = tokensOf(actionBtn);
      expect(cls.has("text-[13.5px]")).toBe(true);
      expect(cls.has("font-medium")).toBe(true);
      expect(cls.has("text-ink-40")).toBe(true);
      expect(cls.has("hover:bg-act-bg")).toBe(true);
      expect(cls.has("hover:text-act")).toBe(true);
      expect(cls.has("focus-visible:bg-act-bg")).toBe(true);
      expect(cls.has("focus-visible:text-act")).toBe(true);
      expect(cls.has("text-act")).toBe(false);
      expect(cls.has("font-semibold")).toBe(false);
    }
  });

  it("#2084 总览最近活动隐藏短 ID 并将完整身份放进 tooltip，活动记录页低调等宽展示 shortId 与 tabular-nums 时间", async () => {
    const dev = makeDevice("a", "客厅的手机");
    const evt = {
      id: "e1",
      ts: NOW - 60_000,
      kind: "pair.accepted",
      actor: "a".repeat(64),
      payload: {},
    };

    setupDaemon({ devices: [dev], audit: [evt] });
    await openApp("#/overview");
    const activitySection = screen.getByTestId("overview-activity-card");
    const overviewItem = activitySection.querySelector("ul li");
    expect(overviewItem).toBeTruthy();
    expect(activitySection.querySelector("ul b")).toBeNull();
    expect(overviewItem.textContent).toContain("客厅的手机");
    expect(overviewItem.textContent).not.toContain("#aaaaaaaa");
    expect(overviewItem.getAttribute("title")).toBe("客厅的手机 · #aaaaaaaa");

    cleanup();
    setupDaemon({ devices: [dev], audit: [evt] });
    await openApp("#/log");
    const logItem = document.querySelector("main.content ul li");
    expect(logItem).toBeTruthy();
    const actorBold = logItem.querySelector("b");
    expect(actorBold?.textContent).toBe("客厅的手机");
    expect(tokensOf(actorBold).has("font-semibold")).toBe(true);
    const shortIdSpan = logItem.querySelector("span.font-mono");
    expect(shortIdSpan?.textContent).toBe("#aaaaaaaa");
    const shortTokens = tokensOf(shortIdSpan);
    expect(shortTokens.has("text-[12px]")).toBe(true);
    expect(shortTokens.has("font-normal")).toBe(true);
    expect(shortTokens.has("text-ink-40")).toBe(true);
    const timeSpan = logItem.querySelector("span.ml-auto");
    expect(tokensOf(timeSpan).has("tabular-nums")).toBe(true);
  });

  it("#2084 + #2550 桌面端不再使用绿色 text-safe 文字链接，普通链接保留克制下划线，向导非交互标题聚焦保持 tabindex=-1 且不挂焦点环", async () => {
    const dev = makeDevice("a", "客厅的手机");
    const evt = {
      id: "e1",
      ts: NOW - 60_000,
      kind: "pair.accepted",
      actor: "a".repeat(64),
      payload: {},
    };
    setupDaemon({ devices: [dev], audit: [evt] });
    await openApp("#/overview");

    const allActivityLink = screen.getByRole("button", { name: /查看全部/ });
    const linkTokens = tokensOf(allActivityLink);
    expect(linkTokens.has("text-safe")).toBe(false);
    expect(linkTokens.has("underline")).toBe(true);
    expect(linkTokens.has("decoration-border-strong")).toBe(true);

    for (const btn of document.querySelectorAll("button")) {
      expect(tokensOf(btn).has("text-safe")).toBe(false);
    }

    const expectFocusedStepHeadingWithoutRing = () => {
      const heading = document.activeElement;
      expect(heading?.tagName).toBe("H2");
      expect(heading?.getAttribute("tabindex")).toBe("-1");
      const cls = tokensOf(heading);
      expect(cls.has("outline-none")).toBe(true);
      expect(cls.has("focus-visible:ring-2")).toBe(false);
      expect(cls.has("focus-visible:ring-ring")).toBe(false);
    };

    const expectButtonHasFocusRing = (btn) => {
      const cls = tokensOf(btn);
      expect(cls.has("focus-visible:ring-2")).toBe(true);
      expect(cls.has("focus-visible:ring-ring")).toBe(true);
    };

    cleanup();
    invokeMock.mockImplementation(async (cmd) => (cmd === "power_hint" ? { kind: "never" } : null));
    render(Wizard, {
      props: {
        defaultDir: "/Users/demo/Pictures/P-Pass",
        configuredLibraryDir: "/Volumes/Backup/P-Pass",
        onDone: () => {},
      },
    });
    await vi.advanceTimersByTimeAsync(0);
    expectFocusedStepHeadingWithoutRing();
    const useDefaultLink = screen.getByRole("button", { name: /回到默认位置/ });
    expect(tokensOf(useDefaultLink).has("text-safe")).toBe(false);
    expect(tokensOf(useDefaultLink).has("underline")).toBe(true);
    expectButtonHasFocusRing(useDefaultLink);

    const macStep1Continue = screen.getByRole("button", { name: "继续" });
    expectButtonHasFocusRing(macStep1Continue);
    await fireEvent.click(macStep1Continue);
    await vi.advanceTimersByTimeAsync(0);
    expectFocusedStepHeadingWithoutRing();

    const macStep2Continue = screen.getByRole("button", { name: "继续" });
    expectButtonHasFocusRing(macStep2Continue);
    await fireEvent.click(macStep2Continue);
    await vi.advanceTimersByTimeAsync(0);
    expectFocusedStepHeadingWithoutRing();
    expectButtonHasFocusRing(screen.getByRole("button", { name: "完成" }));

    cleanup();
    invokeMock.mockImplementation(async () => null);
    render(WizardWindows, {
      props: {
        defaultDir: "C:\\Users\\demo\\Pictures\\P-Pass",
        configuredLibraryDir: "D:\\Photos\\P-Pass",
        onDone: () => {},
      },
    });
    await vi.advanceTimersByTimeAsync(0);
    expectFocusedStepHeadingWithoutRing();
    const winDefaultLink = screen.getByRole("button", { name: /回到默认位置/ });
    expect(tokensOf(winDefaultLink).has("text-safe")).toBe(false);
    expect(tokensOf(winDefaultLink).has("underline")).toBe(true);
    expectButtonHasFocusRing(winDefaultLink);

    const winStep1Continue = screen.getByRole("button", { name: "继续" });
    expectButtonHasFocusRing(winStep1Continue);
    await fireEvent.click(winStep1Continue);
    await vi.advanceTimersByTimeAsync(0);
    expectFocusedStepHeadingWithoutRing();

    const winStep2Continue = screen.getByRole("button", { name: "继续" });
    expectButtonHasFocusRing(winStep2Continue);
    await fireEvent.click(winStep2Continue);
    await vi.advanceTimersByTimeAsync(0);
    expectFocusedStepHeadingWithoutRing();
    expectButtonHasFocusRing(screen.getByRole("button", { name: "完成" }));
  });

  it("#2092 总览点击指定设备行跳到设备页后精准滚动、聚焦并短暂高亮对应行", async () => {
    const dev1 = makeDevice("a", "书房手机", { last_activity_at: NOW - 30_000 });
    const dev2 = makeDevice("b", "客厅手机", { last_activity_at: NOW - 60_000 });
    const dev3 = makeDevice("c", "卧室手机", { last_activity_at: NOW - 90_000 });
    const originalScrollIntoView = HTMLElement.prototype.scrollIntoView;
    const origRO = globalThis.ResizeObserver;
    const scrollIntoViewMock = vi.fn();
    let roCallback = null;
    HTMLElement.prototype.scrollIntoView = scrollIntoViewMock;
    globalThis.ResizeObserver = class {
      constructor(cb) {
        roCallback = cb;
      }
      observe() {}
      disconnect() {}
    };

    try {
      setupDaemon({ devices: [dev1, dev2, dev3] });
      await openApp("#/overview");
      roCallback?.([{ contentRect: { width: 900, height: 860 } }]);
      await vi.advanceTimersByTimeAsync(0);

      const backupCard = screen.getByTestId("overview-backup-card");
      const dev2Btn = Array.from(backupCard.querySelectorAll("button")).find((btn) =>
        btn.textContent?.includes("客厅手机"),
      );
      expect(dev2Btn).toBeTruthy();

      await fireEvent.click(dev2Btn);
      await vi.advanceTimersByTimeAsync(0);

      expect(screen.getByTestId("page-devices")).toBeTruthy();
      const targetRow = document.querySelector(`[data-device-id="${dev2.node_id}"]`);
      expect(targetRow).toBeTruthy();
      expect(targetRow.getAttribute("tabindex")).toBe("-1");
      expect(document.activeElement).toBe(targetRow);
      expect(targetRow.getAttribute("data-highlighted")).toBe("true");
      expect(tokensOf(targetRow).has("bg-linen")).toBe(true);
      expect(scrollIntoViewMock).toHaveBeenCalledWith({ block: "nearest", behavior: "smooth" });

      const otherRow = document.querySelector(`[data-device-id="${dev1.node_id}"]`);
      expect(otherRow.getAttribute("data-highlighted")).toBeNull();

      await vi.advanceTimersByTimeAsync(2500);
      expect(targetRow.getAttribute("data-highlighted")).toBeNull();
    } finally {
      HTMLElement.prototype.scrollIntoView = originalScrollIntoView;
      globalThis.ResizeObserver = origRO;
    }
  });

  it("#2092 status 读取失败（status === null）或 devices.list 失败时不误显添加第一台设备空态", async () => {
    setupDaemon({ statusError: "status_unavailable" });
    await openApp("#/overview");

    expect(screen.queryByTestId("overview-empty-add")).toBeNull();
    expect(screen.getByTestId("overview-grid")).toBeTruthy();
    expect(screen.getByTestId("overview-backup-card")).toBeTruthy();

    cleanup();
    setupDaemon({ devices: [], pairedOverride: 0, devicesError: "devices_unavailable" });
    await openApp("#/overview");

    expect(screen.queryByTestId("overview-empty-add")).toBeNull();
    expect(screen.getByTestId("overview-grid")).toBeTruthy();
    expect(screen.getByTestId("devices-error")).toBeTruthy();
  });

  it("#2092 离线超 15 天且 needs_attention=false 的设备与摘要带关注数一致，窄高下仍置顶", async () => {
    let roCallback = null;
    const origRO = globalThis.ResizeObserver;
    globalThis.ResizeObserver = class {
      constructor(cb) {
        roCallback = cb;
      }
      observe() {}
      disconnect() {}
    };

    try {
      const devs = [
        makeDevice("a", "正常手机1", { last_activity_at: NOW - 10_000 }),
        makeDevice("b", "正常手机2", { last_activity_at: NOW - 20_000 }),
        makeDevice("c", "久未联系手机", {
          presence: "offline",
          row_state: "idle",
          needs_attention: false,
          last_seen: NOW - 16 * 86_400_000,
          last_activity_at: NOW - 16 * 86_400_000,
        }),
      ];
      setupDaemon({ devices: devs });
      await openApp("#/overview");

      roCallback?.([{ contentRect: { width: 900, height: 420 } }]);
      await vi.advanceTimersByTimeAsync(0);

      expect(screen.getByTestId("overview-health-btn").textContent).toContain("1 台设备需关注");
      const backupCard = screen.getByTestId("overview-backup-card");
      const rows = backupCard.querySelectorAll("ul li");
      expect(rows).toHaveLength(1);
      expect(rows[0].textContent).toContain("久未联系手机");
      expect(backupCard.textContent).toContain("另有 2 台正常");
    } finally {
      globalThis.ResizeObserver = origRO;
    }
  });

  it("#2092 首启向导渲染在独立 wizard-shell 容器内且操作按钮完整可达，主界面使用 shell 与 content 容器", async () => {
    setupDaemon({
      wizardState: {
        show_wizard: true,
        default_dir: "/Users/demo/Pictures/P-Pass",
        configured_library_dir: null,
      },
    });
    await openApp();

    const wizardShell = document.querySelector("main.wizard-shell");
    expect(wizardShell).toBeTruthy();
    expect(document.querySelector(".shell")).toBeNull();
    expect(wizardShell.querySelector("button")).toBeTruthy();

    cleanup();
    setupDaemon({ devices: [makeDevice("a", "客厅的手机")] });
    await openApp("#/settings");
    expect(document.querySelector("main.wizard-shell")).toBeNull();
    expect(document.querySelector(".shell")).toBeTruthy();
    expect(document.querySelector("main.content")).toBeTruthy();

    const layers = screen.getByTestId("settings-layers");
    expect(Array.from(layers.children).map((el) => el.getAttribute("data-testid"))).toEqual([
      "settings-library-card",
      "settings-secondary-col",
      "settings-danger-zone",
    ]);
  });

  it("#2104 有已配对设备但无最近备份记录时，已配对设备只出现 1 次于摘要带且不重复展示照片库张数", async () => {
    setupDaemon({
      devices: [
        makeDevice("a", "客厅的手机"),
        makeDevice("b", "旧手机", { removal: "disconnected" }),
      ],
      photoCountOverride: 385,
      removedDevices: 2,
    });
    await openApp("#/overview");

    const overviewPage = screen.getByTestId("page-overview");
    const pageText = overviewPage.textContent || "";
    expect(pageText).toContain("全家 385 张照片，保存在这台电脑上");
    expect(pageText).not.toContain("照片库 385 张");
    expect(pageText.match(/已配对设备/g) ?? []).toHaveLength(1);
    expect(overviewPage.querySelector("h2 + p")).toBeNull();

    const strip = screen.getByTestId("overview-summary-strip");
    expect(strip.textContent).toContain("已配对设备 1 台");
    expect(strip.textContent).toContain("另有 1 台已断开");
    expect(strip.textContent).toContain("另有 2 台已移除");
  });

  it("#2129 macOS 最小窗口 920×600 与长活动文案下，总览最近活动单行截断且容器不出现纵向滚动条", async () => {
    let roCallback = null;
    const origRO = globalThis.ResizeObserver;
    const origClientH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientHeight");
    const origClientW = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientWidth");
    const origScrollH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "scrollHeight");
    const origGetRect = HTMLElement.prototype.getBoundingClientRect;

    const MIN_WIN_H = 600;
    const CONTENT_W = 856; // 920 - 64 (<1080px 侧栏宽度)
    const PAD_TOP = 34;
    const PAD_BOTTOM = 48;
    const HEADER_OVERHEAD = 150; // hero(66) + gap(22) + summary-strip(40) + gap(22)
    const GRID_TOP = PAD_TOP + HEADER_OVERHEAD; // 184

    const computeOverviewLayout = (el) => {
      const activityCard = el.querySelector('[data-testid="overview-activity-card"]');
      const backupCard = el.querySelector('[data-testid="overview-backup-card"]');
      const activityRows = activityCard ? Array.from(activityCard.querySelectorAll("ul li")) : [];
      const backupRows = backupCard ? Array.from(backupCard.querySelectorAll("ul li")) : [];

      // 右栏宽约 289px（扣时间与间距后文案仅 ~220px ≈ 16 个中文字符宽），未截断的长文案按真实宽度换行
      const activityH =
        4 +
        28 +
        activityRows.reduce((sum, li) => {
          const textSpan = li.querySelector("span.flex-1");
          const hasTruncate = textSpan ? tokensOf(textSpan).has("truncate") : false;
          const textLen = (textSpan?.textContent || "").trim().length;
          const lines = hasTruncate ? 1 : Math.max(1, Math.ceil(textLen / 16));
          return sum + 19 + lines * 19;
        }, 0) +
        30;

      const backupH = 42 + 32 + backupRows.length * 65 + (backupCard?.textContent?.includes("另有") ? 30 : 0);
      const gridH = Math.max(activityH, backupH);
      return { activityH, backupH, gridH, totalScrollH: GRID_TOP + gridH + PAD_BOTTOM };
    };

    Object.defineProperty(HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get() {
        return this.matches?.("main.content") ? MIN_WIN_H : 0;
      },
    });
    Object.defineProperty(HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get() {
        return this.matches?.("main.content") ? CONTENT_W : 0;
      },
    });
    Object.defineProperty(HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        if (this.matches?.("main.content")) return computeOverviewLayout(this).totalScrollH;
        return 0;
      },
    });
    HTMLElement.prototype.getBoundingClientRect = function () {
      const content = document.querySelector("main.content");
      if (this === content) {
        return { top: 0, bottom: MIN_WIN_H, left: 64, right: 920, width: CONTENT_W, height: MIN_WIN_H };
      }
      if (this.getAttribute?.("data-testid") === "overview-grid" && content) {
        const { gridH } = computeOverviewLayout(content);
        return { top: GRID_TOP, bottom: GRID_TOP + gridH, left: 102, right: 882, width: 780, height: gridH };
      }
      if (this.getAttribute?.("data-testid") === "overview-activity-card" && content) {
        const { activityH } = computeOverviewLayout(content);
        return { top: GRID_TOP, bottom: GRID_TOP + activityH, left: 593, right: 882, width: 289, height: activityH };
      }
      if (this.getAttribute?.("data-testid") === "overview-backup-card" && content) {
        const { backupH } = computeOverviewLayout(content);
        return { top: GRID_TOP, bottom: GRID_TOP + backupH, left: 102, right: 565, width: 463, height: backupH };
      }
      return { top: 0, bottom: 0, left: 0, right: 0, width: 0, height: 0 };
    };
    globalThis.ResizeObserver = class {
      constructor(cb) {
        roCallback = cb;
      }
      observe() {}
      disconnect() {}
    };

    try {
      const devs = Array.from({ length: 6 }, (_, i) =>
        makeDevice(String.fromCharCode(97 + i), `客厅妈妈的备用手机编号_${i + 1}`, {
          last_activity_at: NOW - i * 10_000,
        }),
      );
      const events = Array.from({ length: 10 }, (_, i) => ({
        id: `long-${i}`,
        ts: NOW - (i + 1) * 60_000,
        kind: i % 3 === 0 ? "flow.round.finished" : i % 3 === 1 ? "device.renamed" : "asset.removed_external",
        actor: "a".repeat(64),
        counts: { backedUp: 128, needsAttention: 3, skipped: 4 },
        payload: {
          oldName: "卧室旧版测试用长名称手机",
          newName: "客厅全家相册主力备份手机",
          relPath: "DCIM/Camera/IMG_20261130_104500_HDR_LONG_NAME.JPG",
        },
      }));

      setupDaemon({
        devices: devs,
        audit: events,
        photoCountOverride: 1280,
        lastBackupOverall: { at: NOW - 120_000, name: "客厅妈妈的备用手机编号_1" },
      });
      await openApp("#/overview");
      roCallback?.([{ contentRect: { width: CONTENT_W - 76, height: MIN_WIN_H - PAD_TOP - PAD_BOTTOM } }]);
      await vi.advanceTimersByTimeAsync(0);

      const mainContent = document.querySelector("main.content");
      const activityCard = screen.getByTestId("overview-activity-card");
      const activityRows = Array.from(activityCard.querySelectorAll("ul li"));
      expect(activityRows.length).toBeGreaterThanOrEqual(4);

      // 每条活动文案容器必须单行截断，避免长文案折行撑爆 920×600 可视区
      for (const li of activityRows) {
        const textSpan = li.querySelector("span.flex-1");
        expect(tokensOf(textSpan).has("truncate")).toBe(true);
        expect(tokensOf(li).has("items-center")).toBe(true);
      }

      // 容器不能出现纵向溢出/滚动条，且底部「查看全部 ›」必须留在可视底边距内
      expect(mainContent.scrollHeight).toBeLessThanOrEqual(mainContent.clientHeight);
      expect(activityCard.getBoundingClientRect().bottom).toBeLessThanOrEqual(MIN_WIN_H - PAD_BOTTOM);
      expect(screen.getByRole("button", { name: /查看全部/ })).toBeTruthy();
    } finally {
      globalThis.ResizeObserver = origRO;
      HTMLElement.prototype.getBoundingClientRect = origGetRect;
      if (origClientH) Object.defineProperty(HTMLElement.prototype, "clientHeight", origClientH);
      else delete HTMLElement.prototype.clientHeight;
      if (origClientW) Object.defineProperty(HTMLElement.prototype, "clientWidth", origClientW);
      else delete HTMLElement.prototype.clientWidth;
      if (origScrollH) Object.defineProperty(HTMLElement.prototype, "scrollHeight", origScrollH);
      else delete HTMLElement.prototype.scrollHeight;
    }
  });

  it("#2129 最小窗口下字体放大/实测行高超出预算时，溢出兜底分支动态收紧条目数直至容器无纵向滚动条", async () => {
    let roCallback = null;
    const origRO = globalThis.ResizeObserver;
    const origClientH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientHeight");
    const origClientW = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientWidth");
    const origScrollH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "scrollHeight");
    const origGetRect = HTMLElement.prototype.getBoundingClientRect;

    const MIN_WIN_H = 600;
    const CONTENT_W = 856;
    const PAD_BOTTOM = 48;
    const GRID_TOP = 184;

    // 模拟字号/行距偏大导致单行高度超出预算（活动 54px、设备 92px），
    // 仅靠 gridAvailHeight 初始渲染（3 设备 + 7 活动）仍会溢出 600px，必须走 $effect 溢出收紧分支
    const measure = (el) => {
      const activityRows = el.querySelectorAll('[data-testid="overview-activity-card"] ul li').length;
      const backupRows = el.querySelectorAll('[data-testid="overview-backup-card"] ul li').length;
      const activityH = 4 + 28 + activityRows * 54 + 30;
      const backupH = 42 + 32 + backupRows * 92 + 30;
      const gridH = Math.max(activityH, backupH);
      return { activityH, backupH, gridH, totalScrollH: GRID_TOP + gridH + PAD_BOTTOM };
    };

    Object.defineProperty(HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get() {
        return this.matches?.("main.content") ? MIN_WIN_H : 0;
      },
    });
    Object.defineProperty(HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get() {
        return this.matches?.("main.content") ? CONTENT_W : 0;
      },
    });
    Object.defineProperty(HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        return this.matches?.("main.content") ? measure(this).totalScrollH : 0;
      },
    });
    HTMLElement.prototype.getBoundingClientRect = function () {
      const content = document.querySelector("main.content");
      if (this === content) {
        return { top: 0, bottom: MIN_WIN_H, left: 64, right: 920, width: CONTENT_W, height: MIN_WIN_H };
      }
      if (this.getAttribute?.("data-testid") === "overview-grid" && content) {
        const { gridH } = measure(content);
        return { top: GRID_TOP, bottom: GRID_TOP + gridH, left: 102, right: 882, width: 780, height: gridH };
      }
      if (this.getAttribute?.("data-testid") === "overview-activity-card" && content) {
        const { activityH } = measure(content);
        return { top: GRID_TOP, bottom: GRID_TOP + activityH, left: 593, right: 882, width: 289, height: activityH };
      }
      if (this.getAttribute?.("data-testid") === "overview-backup-card" && content) {
        const { backupH } = measure(content);
        return { top: GRID_TOP, bottom: GRID_TOP + backupH, left: 102, right: 565, width: 463, height: backupH };
      }
      return { top: 0, bottom: 0, left: 0, right: 0, width: 0, height: 0 };
    };
    globalThis.ResizeObserver = class {
      constructor(cb) {
        roCallback = cb;
      }
      observe() {}
      disconnect() {}
    };

    try {
      const devs = Array.from({ length: 6 }, (_, i) =>
        makeDevice(String.fromCharCode(97 + i), `设备${i + 1}`, { last_activity_at: NOW - i * 10_000 }),
      );
      const events = Array.from({ length: 12 }, (_, i) => ({
        id: `e-${i}`,
        ts: NOW - (i + 1) * 60_000,
        kind: "pair.accepted",
        actor: "a".repeat(64),
        payload: {},
      }));
      setupDaemon({
        devices: devs,
        audit: events,
        lastBackupOverall: { at: NOW - 60_000, name: "设备1" },
      });
      await openApp("#/overview");
      roCallback?.([{ contentRect: { width: CONTENT_W - 76, height: MIN_WIN_H - 82 } }]);
      await vi.advanceTimersByTimeAsync(0);

      const mainContent = document.querySelector("main.content");
      const activityCard = screen.getByTestId("overview-activity-card");
      const backupCard = screen.getByTestId("overview-backup-card");

      expect(mainContent.scrollHeight).toBeLessThanOrEqual(mainContent.clientHeight);
      expect(activityCard.getBoundingClientRect().bottom).toBeLessThanOrEqual(MIN_WIN_H - PAD_BOTTOM);
      expect(backupCard.getBoundingClientRect().bottom).toBeLessThanOrEqual(MIN_WIN_H - PAD_BOTTOM);
      expect(activityCard.querySelectorAll("ul li").length).toBeLessThanOrEqual(5);
      expect(backupCard.querySelectorAll("ul li").length).toBeLessThanOrEqual(2);
      expect(screen.getByRole("button", { name: /查看全部/ })).toBeTruthy();
    } finally {
      globalThis.ResizeObserver = origRO;
      HTMLElement.prototype.getBoundingClientRect = origGetRect;
      if (origClientH) Object.defineProperty(HTMLElement.prototype, "clientHeight", origClientH);
      else delete HTMLElement.prototype.clientHeight;
      if (origClientW) Object.defineProperty(HTMLElement.prototype, "clientWidth", origClientW);
      else delete HTMLElement.prototype.clientWidth;
      if (origScrollH) Object.defineProperty(HTMLElement.prototype, "scrollHeight", origScrollH);
      else delete HTMLElement.prototype.scrollHeight;
    }
  });

  it("#2129 多台置顶异常设备不可继续收紧时溢出兜底稳定收敛，不触发 Svelte 更新死循环", async () => {
    let roCallback = null;
    const origRO = globalThis.ResizeObserver;
    const origClientH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientHeight");
    const origClientW = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientWidth");
    const origScrollH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "scrollHeight");
    const origGetRect = HTMLElement.prototype.getBoundingClientRect;

    const MIN_WIN_H = 600;
    const CONTENT_W = 856;
    const PAD_BOTTOM = 48;
    const GRID_TOP = 240;

    const measure = (el) => {
      const activityRows = el.querySelectorAll('[data-testid="overview-activity-card"] ul li').length;
      const backupRows = el.querySelectorAll('[data-testid="overview-backup-card"] ul li').length;
      const activityH = 4 + 28 + activityRows * 48 + 30;
      // 3 台异常设备固定置顶（约 3*92 + 104 = 380px > 312px），降 deviceLimit 无法再减行
      const backupH = 42 + 32 + backupRows * 92 + 30;
      const gridH = Math.max(activityH, backupH);
      return { activityH, backupH, gridH, totalScrollH: GRID_TOP + gridH + PAD_BOTTOM };
    };

    Object.defineProperty(HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get() {
        return this.matches?.("main.content") ? MIN_WIN_H : 0;
      },
    });
    Object.defineProperty(HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get() {
        return this.matches?.("main.content") ? CONTENT_W : 0;
      },
    });
    Object.defineProperty(HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        return this.matches?.("main.content") ? measure(this).totalScrollH : 0;
      },
    });
    HTMLElement.prototype.getBoundingClientRect = function () {
      const content = document.querySelector("main.content");
      if (this === content) {
        return { top: 0, bottom: MIN_WIN_H, left: 64, right: 920, width: CONTENT_W, height: MIN_WIN_H };
      }
      if (this.getAttribute?.("data-testid") === "overview-grid" && content) {
        const { gridH } = measure(content);
        return { top: GRID_TOP, bottom: GRID_TOP + gridH, left: 102, right: 882, width: 780, height: gridH };
      }
      if (this.getAttribute?.("data-testid") === "overview-activity-card" && content) {
        const { activityH } = measure(content);
        return { top: GRID_TOP, bottom: GRID_TOP + activityH, left: 593, right: 882, width: 289, height: activityH };
      }
      if (this.getAttribute?.("data-testid") === "overview-backup-card" && content) {
        const { backupH } = measure(content);
        return { top: GRID_TOP, bottom: GRID_TOP + backupH, left: 102, right: 565, width: 463, height: backupH };
      }
      return { top: 0, bottom: 0, left: 0, right: 0, width: 0, height: 0 };
    };
    globalThis.ResizeObserver = class {
      constructor(cb) {
        roCallback = cb;
      }
      observe() {}
      disconnect() {}
    };

    try {
      const devs = [
        makeDevice("a", "异常手机1", { row_state: "needs_attention", needs_attention: true, last_activity_at: NOW - 10_000 }),
        makeDevice("b", "异常手机2", { row_state: "needs_attention", needs_attention: true, last_activity_at: NOW - 20_000 }),
        makeDevice("c", "异常手机3", { row_state: "needs_attention", needs_attention: true, last_activity_at: NOW - 30_000 }),
        makeDevice("d", "正常手机4", { last_activity_at: NOW - 40_000 }),
      ];
      const events = Array.from({ length: 10 }, (_, i) => ({
        id: `ea-${i}`,
        ts: NOW - (i + 1) * 60_000,
        kind: "pair.accepted",
        actor: "a".repeat(64),
        payload: {},
      }));
      setupDaemon({
        devices: devs,
        audit: events,
        lastBackupOverall: { at: NOW - 60_000, name: "异常手机1" },
      });
      await openApp("#/overview");
      roCallback?.([{ contentRect: { width: CONTENT_W - 76, height: MIN_WIN_H - 82 } }]);
      await vi.advanceTimersByTimeAsync(0);

      // 不抛出 effect_update_depth_exceeded，且正常设备被收紧、只保留 3 台置顶异常设备，活动也收紧到不自身溢出
      const backupCard = screen.getByTestId("overview-backup-card");
      const activityCard = screen.getByTestId("overview-activity-card");
      expect(backupCard.querySelectorAll("ul li")).toHaveLength(3);
      expect(activityCard.getBoundingClientRect().bottom).toBeLessThanOrEqual(MIN_WIN_H - PAD_BOTTOM);
      expect(screen.getByRole("button", { name: /查看全部/ })).toBeTruthy();
    } finally {
      globalThis.ResizeObserver = origRO;
      HTMLElement.prototype.getBoundingClientRect = origGetRect;
      if (origClientH) Object.defineProperty(HTMLElement.prototype, "clientHeight", origClientH);
      else delete HTMLElement.prototype.clientHeight;
      if (origClientW) Object.defineProperty(HTMLElement.prototype, "clientWidth", origClientW);
      else delete HTMLElement.prototype.clientWidth;
      if (origScrollH) Object.defineProperty(HTMLElement.prototype, "scrollHeight", origScrollH);
      else delete HTMLElement.prototype.scrollHeight;
    }
  });

  it("#2171 + #2191 相册独立一级页无外层 Card 嵌套、封面无框圆角、详情页紧凑照片墙且无裸露单张移除钮", async () => {
    setupDaemon({ devices: [makeDevice("a", "客厅的手机")] });
    await openApp("#/albums");

    const main = document.querySelector('main.content[data-page="albums"]');
    expect(main).toBeTruthy();
    const albumsPage = screen.getByTestId("page-albums");
    expect(albumsPage.querySelector('[data-slot="card"]')).toBeNull();
    const scroller = screen.getByTestId("albums-scroll");
    expect(tokensOf(scroller).has("overflow-y-auto")).toBe(true);
    expect(tokensOf(scroller).has("min-h-0")).toBe(true);
    const sharedGrid = screen.getByTestId("album-grid-shared");
    const firstAlbumBtn = sharedGrid.querySelector("button");
    expect(firstAlbumBtn).toBeTruthy();
    expect(tokensOf(firstAlbumBtn).has("border-border")).toBe(false);
    expect(firstAlbumBtn.textContent).toContain("0 张 · 公共");

    await fireEvent.click(firstAlbumBtn);
    await vi.advanceTimersByTimeAsync(0);

    const wall = screen.getByTestId("album-photo-wall");
    const firstTile = wall.querySelector("li");
    expect(firstTile).toBeTruthy();
    expect(tokensOf(firstTile).has("border")).toBe(false);
    // #2191 去掉每张图裸露单张移除按钮，改为悬停/聚焦显隐的 Checkbox 多选入口
    expect(screen.queryByRole("button", { name: "移出相册" })).toBeNull();
    const checkbox = screen.getByRole("checkbox", { name: /^选择照片/ });
    const checkboxWrapCls = tokensOf(checkbox.parentElement);
    expect(checkboxWrapCls.has("opacity-0")).toBe(true);
    expect(checkboxWrapCls.has("group-hover:opacity-100")).toBe(true);
    expect(checkboxWrapCls.has("group-focus-within:opacity-100")).toBe(true);
    expect(tokensOf(checkbox).has("focus-visible:ring-2")).toBe(true);
    expect(screen.getByTestId("album-detail-more")).toBeTruthy();
  });

  it("总览右栏活动条数随左栏设备数联动收紧，仅 1 台或 2 台设备时右栏体量不超过左栏", async () => {
    let roCallback = null;
    const origRO = globalThis.ResizeObserver;
    globalThis.ResizeObserver = class {
      constructor(cb) {
        roCallback = cb;
      }
      observe() {}
      disconnect() {}
    };

    try {
      const events = Array.from({ length: 10 }, (_, i) => ({
        id: `ev-${i}`,
        ts: NOW - (i + 1) * 60_000,
        kind: "pair.accepted",
        actor: "a".repeat(64),
        payload: {},
      }));

      // 1 台设备 + 高窗：右栏收紧至 2 条
      setupDaemon({ devices: [makeDevice("a", "客厅手机")], audit: events });
      await openApp("#/overview");
      roCallback?.([{ contentRect: { width: 900, height: 860 } }]);
      await vi.advanceTimersByTimeAsync(0);
      expect(screen.getByTestId("overview-backup-card").querySelectorAll("ul li")).toHaveLength(1);
      expect(screen.getByTestId("overview-activity-card").querySelectorAll("ul li").length).toBeLessThanOrEqual(2);

      cleanup();
      // 2 台设备 + 高窗：右栏收紧至 <= 4 条
      setupDaemon({
        devices: [makeDevice("a", "客厅手机"), makeDevice("b", "书房平板")],
        audit: events,
      });
      await openApp("#/overview");
      roCallback?.([{ contentRect: { width: 900, height: 860 } }]);
      await vi.advanceTimersByTimeAsync(0);
      expect(screen.getByTestId("overview-backup-card").querySelectorAll("ul li")).toHaveLength(2);
      expect(screen.getByTestId("overview-activity-card").querySelectorAll("ul li").length).toBeLessThanOrEqual(4);
    } finally {
      globalThis.ResizeObserver = origRO;
    }
  });

  it("#2182 照片/设备/活动记录页去掉外层大 Card 壳，保持通透画布", async () => {
    setupDaemon({ devices: [makeDevice("a", "客厅的手机")] });
    for (const [hash, testId] of [
      ["#/photos", "page-photos"],
      ["#/devices", "page-devices"],
      ["#/log", "page-log"],
    ]) {
      cleanup();
      await openApp(hash);
      const page = screen.getByTestId(testId);
      expect(page.querySelector('[data-slot="card"]')).toBeNull();
    }
  });

  it("#2234 中英文界面下 920×600 与 1080×600 设备列表行严格单行不换行且名称保留足够空间", async () => {
    const { setLocale } = await import("./lib/i18n.js");
    const pxToken = (toks, prefix) => {
      const hit = [...toks].find((c) => c.startsWith(prefix));
      const m = hit?.match(/\[(\d+)px\]/);
      return m ? Number(m[1]) : 0;
    };

    const MIN_INNER_920 = 920 - 64 - 76; // 780px（<1080px 收起侧栏 + 38px*2 padding）
    const MIN_INNER_1080 = 1080 - 216 - 76; // 788px（>=1080px 展开侧栏 + 38px*2 padding）
    const HIGHLIGHT_PAD_X = 24; // px-3 左右共 24px
    const MIN_NAME_W = 160;

    try {
      for (const lang of ["zh", "en"]) {
        cleanup();
        setLocale(lang);
        setupDaemon({
          devices: [
            makeDevice("a", "妈妈的 iPhone 16 Pro Max 备用机", {
              removal: "none",
              presence: "online",
              connection: "direct",
              needs_update: "phone",
            }),
            makeDevice("b", "客厅的备用手机", {
              removal: "none",
              row_state: "needs_attention",
              needs_attention: true,
              needs_update: "desktop",
            }),
            makeDevice("c", "旧手机已断开", {
              removal: "disconnected",
              row_state: "disconnected",
              departed_at: NOW - 60_000,
              departed_by: "identity",
            }),
          ],
        });
        await openApp("#/devices");

        const rows = Array.from(document.querySelectorAll("[data-device-id]"));
        expect(rows).toHaveLength(3);

        for (const li of rows) {
          const rowToks = tokensOf(li);
          expect(rowToks.has("flex")).toBe(true);
          expect(rowToks.has("flex-nowrap")).toBe(true);
          expect(rowToks.has("flex-wrap")).toBe(false);
          expect(rowToks.has("overflow-hidden")).toBe(false);

          const children = Array.from(li.children);
          expect(children).toHaveLength(7);
          const [dot, nameCol, nodeIdEl, subEl, rightEl, folderBtn, actionBtn] = children;

          // 名称列自适应压缩并截断，完整设备名留在 title；更新提示同样受 max-w-full truncate 约束
          const nameColToks = tokensOf(nameCol);
          expect(nameColToks.has("flex-1")).toBe(true);
          expect(nameColToks.has("min-w-0")).toBe(true);
          const renameBtn = nameCol.querySelector("button");
          expect(renameBtn).toBeTruthy();
          expect(tokensOf(renameBtn).has("max-w-full")).toBe(true);
          expect(tokensOf(renameBtn).has("min-w-0")).toBe(true);
          expect(tokensOf(renameBtn.querySelector("span")).has("truncate")).toBe(true);
          expect(renameBtn.getAttribute("title")).toContain(renameBtn.textContent.trim());

          const updateBadge = nameCol.querySelector('[data-testid="device-needs-update"]');
          if (updateBadge) {
            expect(tokensOf(updateBadge).has("max-w-full")).toBe(true);
            expect(tokensOf(updateBadge).has("truncate")).toBe(true);
          }

          // 固定列与右侧按钮不可被挤压或折行
          expect(tokensOf(nodeIdEl).has("shrink-0")).toBe(true);
          expect(tokensOf(subEl).has("shrink-0")).toBe(true);
          expect(tokensOf(rightEl).has("shrink-0")).toBe(true);
          expect(tokensOf(folderBtn).has("shrink-0")).toBe(true);
          expect(tokensOf(folderBtn).has("whitespace-nowrap")).toBe(true);
          expect(tokensOf(actionBtn).has("shrink-0")).toBe(true);
          expect(tokensOf(actionBtn).has("whitespace-nowrap")).toBe(true);

          // 由真实 DOM class token 计算非名称列预算：即使叠加高亮 px-3，在 920×600 与 1080×600 下
          // 仍为设备名保留 >=160px，绝不溢出行或迫使按钮折行。
          const dotW = pxToken(tokensOf(dot), "w-[");
          const gapX = pxToken(rowToks, "gap-x-[");
          const nodeIdW = pxToken(tokensOf(nodeIdEl), "w-[");
          const subW = pxToken(tokensOf(subEl), "w-[");
          const rightW = pxToken(tokensOf(rightEl), "w-[");
          const folderEstW = 72; // 15px icon + 6px gap + "Folder"/"文件夹" + 8px padding
          const actionEstW = lang === "en" ? 82 : 40; // "Disconnect"/"断开"
          const nonNameTotal =
            dotW + 6 * gapX + nodeIdW + subW + rightW + folderEstW + actionEstW;

          expect(nonNameTotal + MIN_NAME_W).toBeLessThanOrEqual(MIN_INNER_920);
          expect(nonNameTotal + MIN_NAME_W + HIGHLIGHT_PAD_X).toBeLessThanOrEqual(MIN_INNER_920);
          expect(nonNameTotal + MIN_NAME_W + HIGHLIGHT_PAD_X).toBeLessThanOrEqual(MIN_INNER_1080);
        }

        // 进入改名态，输入框受 min-w-0 + w-full + max-w-[260px] 约束
        const firstRenameBtn = rows[0].querySelector("button");
        await fireEvent.click(firstRenameBtn);
        await vi.advanceTimersByTimeAsync(0);
        const inp = rows[0].querySelector("input");
        expect(inp).toBeTruthy();
        expect(tokensOf(inp).has("w-full")).toBe(true);
        expect(tokensOf(inp).has("min-w-0")).toBe(true);
        expect(tokensOf(inp).has("max-w-[260px]")).toBe(true);
      }
    } finally {
      setLocale("zh");
    }
  });
});
