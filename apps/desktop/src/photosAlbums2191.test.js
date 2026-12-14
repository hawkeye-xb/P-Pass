// @vitest-environment jsdom
// #2191 照片页顶栏瘦身与多选批量流、相册页新建自动进详情页 + 双向加图 + 多选批量管理行为测试。
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/svelte";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const { invoke, toastSuccess } = vi.hoisted(() => {
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: { getItem: () => null, setItem() {}, removeItem() {} },
  });
  return { invoke: vi.fn(), toastSuccess: vi.fn() };
});

vi.mock("@tauri-apps/api/core", () => ({
  invoke,
  convertFileSrc: (file, p = "asset") => `${p}://localhost/${file}`,
}));
vi.mock("@tauri-apps/api/app", () => ({ getVersion: async () => "0.13.0" }));
vi.mock("@tauri-apps/api/event", () => ({ listen: async () => () => {} }));
vi.mock("@tauri-apps/plugin-dialog", () => ({ open: vi.fn(), confirm: vi.fn(async () => true), message: vi.fn() }));
vi.mock("@tauri-apps/plugin-updater", () => ({ check: async () => null }));
vi.mock("@tauri-apps/plugin-opener", () => ({ openUrl: vi.fn() }));
vi.mock("svelte-sonner", async (importOriginal) => {
  const actual = await importOriginal();
  return {
    ...actual,
    toast: {
      ...actual.toast,
      success: (...args) => {
        toastSuccess(...args);
        return actual.toast.success(...args);
      },
    },
  };
});

import App from "./App.svelte";
import { setLocale } from "./lib/i18n.js";
import tokens from "../../../assets/design/tokens.json";

const tokensOf = (el) => new Set((el.getAttribute("class") || "").split(/\s+/).filter(Boolean));
const parseTwPx = (token, prefix) => {
  if (!token.startsWith(prefix)) return null;
  const val = token.slice(prefix.length);
  const arb = val.match(/^\[(\d+(?:\.\d+)?)px\]$/);
  if (arb) return Number(arb[1]);
  if (/^\d+(?:\.\d+)?$/.test(val)) return Number(val) * 4;
  return null;
};
const resolveHeightPx = (el) => {
  const toks = [...tokensOf(el)];
  const dataSize = el.getAttribute("data-size");
  let h = 0;
  for (const tok of toks) {
    const direct =
      parseTwPx(tok, "h-") ??
      parseTwPx(tok, "size-") ??
      parseTwPx(tok, "min-h-") ??
      (dataSize ? parseTwPx(tok, `data-[size=${dataSize}]:h-`) : null);
    if (direct !== null) h = Math.max(h, direct);
  }
  return h;
};
const resolveMinWidthPx = (el) => {
  const toks = [...tokensOf(el)];
  let w = 0;
  for (const tok of toks) {
    const direct = parseTwPx(tok, "w-") ?? parseTwPx(tok, "size-") ?? parseTwPx(tok, "min-w-");
    if (direct !== null) w = Math.max(w, direct);
  }
  return w;
};
const resolveBarGeometry = (barEl) => {
  const toks = [...tokensOf(barEl)];
  let minH = 0;
  let padX = 0;
  let padY = 0;
  for (const tok of toks) {
    const mh = parseTwPx(tok, "min-h-");
    if (mh !== null) minH = mh;
    const px = parseTwPx(tok, "px-");
    if (px !== null) padX = px;
    const py = parseTwPx(tok, "py-");
    if (py !== null) padY = py;
  }
  const controls = [...barEl.querySelectorAll("button")];
  expect(controls.length).toBeGreaterThan(0);
  const controlHeights = controls.map(resolveHeightPx);
  const maxControlH = Math.max(...controlHeights);
  const renderedHeight = Math.max(minH, maxControlH + padY * 2);
  return { minH, padX, padY, controlHeights, maxControlH, renderedHeight };
};

const h1 = "1".repeat(64);
const h2 = "2".repeat(64);
const h3 = "3".repeat(64);
const devA = "a".repeat(64);
const devB = "b".repeat(64);

const PHOTOS = [
  { hash: h1, media_type: "photo", taken_at: 1_700_000_300, src_device: devA },
  { hash: h2, media_type: "photo", taken_at: 1_700_000_200, src_device: devA },
  { hash: h3, media_type: "photo", taken_at: 1_700_000_100, src_device: devB },
];

function setupDesktop({ initialAlbums = null, initialItems = null, pairedDevices = 2 } = {}) {
  let rev = 1;
  let nextId = 1;
  const albumMap = new Map(
    (
      initialAlbums ?? [
        { album_id: "shared-1", kind: "shared", name: "周末出游", cover_hash: h1, item_count: 2 },
        { album_id: "source-1", kind: "source", name: "旅行", owner_device: devA, cover_hash: h1, item_count: 2 },
      ]
    ).map((a) => [a.album_id, { ...a }]),
  );
  const itemsMap = new Map(
    initialItems ?? [
      ["shared-1", [{ asset: PHOTOS[0] }, { asset: PHOTOS[1] }]],
      ["source-1", [{ asset: PHOTOS[0] }, { asset: PHOTOS[1] }]],
    ],
  );

  invoke.mockImplementation(async (cmd, p) => {
    switch (cmd) {
      case "wizard_state":
        return { show_wizard: false };
      case "service_state":
        return { state: "running" };
      case "daemon_status":
        return {
          version: "0.13.0",
          library_dir: "/Users/demo/secret-library-path",
          photo_count: PHOTOS.length,
          photo_sources: 9,
          paired_devices: pairedDevices,
        };
      case "daemon_devices_list":
        return {
          devices:
            pairedDevices === 0
              ? []
              : [
                  { node_id: devA, name: "小米手机", removal: "none" },
                  { node_id: devB, name: "备用 iPhone", removal: "none" },
                ],
        };
      case "daemon_timeline_page": {
        const list = p?.device_id ? PHOTOS.filter((x) => x.src_device === p.device_id) : PHOTOS;
        return { items: list, next: null };
      }
      case "daemon_album_list":
        return { albums_rev: rev, albums: [...albumMap.values()] };
      case "daemon_album_items":
        return { albums_rev: rev, album_id: p.album_id, items: itemsMap.get(p.album_id) ?? [], next: null };
      case "daemon_album_create": {
        const id = `created-${nextId++}`;
        const album = { album_id: id, kind: "shared", name: p.name, cover_hash: null, item_count: 0 };
        albumMap.set(id, album);
        itemsMap.set(id, []);
        return { albums_rev: ++rev, album };
      }
      case "daemon_album_add_items": {
        const curItems = itemsMap.get(p.album_id) ?? [];
        const existing = new Set(curItems.map((x) => x.asset.hash));
        let added = 0;
        for (const h of p.hashes) {
          if (!existing.has(h)) {
            const found = PHOTOS.find((x) => x.hash === h) ?? { hash: h, media_type: "photo", taken_at: 0 };
            curItems.push({ asset: found });
            existing.add(h);
            added += 1;
          }
        }
        itemsMap.set(p.album_id, curItems);
        const cur = albumMap.get(p.album_id);
        if (cur) {
          albumMap.set(p.album_id, {
            ...cur,
            cover_hash: cur.cover_hash ?? curItems[0]?.asset.hash ?? null,
            item_count: curItems.length,
          });
        }
        return { albums_rev: ++rev, added };
      }
      case "daemon_album_remove_items": {
        const removeSet = new Set(p.hashes);
        const nextItems = (itemsMap.get(p.album_id) ?? []).filter((x) => !removeSet.has(x.asset.hash));
        itemsMap.set(p.album_id, nextItems);
        const cur = albumMap.get(p.album_id);
        if (cur) {
          albumMap.set(p.album_id, {
            ...cur,
            cover_hash: nextItems[0]?.asset.hash ?? null,
            item_count: nextItems.length,
          });
        }
        return { albums_rev: ++rev, removed: p.hashes.length };
      }
      case "reveal_library":
        return null;
      default:
        return {};
    }
  });

  render(App);
}

beforeEach(() => {
  setLocale("zh");
  location.hash = "#/photos";
  invoke.mockReset();
  toastSuccess.mockReset();
  window.matchMedia = () => ({
    matches: false,
    media: "",
    addEventListener() {},
    removeEventListener() {},
    addListener() {},
    removeListener() {},
  });
  vi.stubGlobal(
    "IntersectionObserver",
    class {
      constructor(cb) {
        this.cb = cb;
      }
      observe() {
        this.cb([{ isIntersecting: true }]);
      }
      disconnect() {}
    },
  );
});

afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
});

describe("#2191 照片页顶栏瘦身与多选批量流、相册页双向加图与批量管理", () => {
  it("照片页顶栏去掉物理路径与常驻低频大按钮，改用 Select 设备筛选 +「选择」+「···」收口打开照片库和刷新", async () => {
    setupDesktop();
    const header = await screen.findByTestId("photos-header");

    // 左侧仅留标题 + 轻量计数，不含物理路径噪音
    await waitFor(() => {
      expect(within(header).getByTestId("photos-count").textContent?.trim()).toBe("3 张");
    });
    expect(header.textContent).not.toContain("/Users/demo/secret-library-path");
    expect(header.textContent).not.toContain("原始文件存放在");

    // 取消原生 <select> 与常驻「在文件管理器中打开」「刷新」按钮
    expect(header.querySelector("select")).toBeNull();
    expect(within(header).queryByRole("button", { name: "在文件管理器中打开" })).toBeNull();
    expect(within(header).queryByRole("button", { name: "刷新" })).toBeNull();

    // shadcn-svelte Select 筛选设备生效
    const selectTrigger = within(header).getByTestId("photos-device-select");
    expect(selectTrigger.textContent).toContain("全部设备");
    await fireEvent.click(selectTrigger);
    const deviceOpt = await screen.findByRole("option", { name: "备用 iPhone" });
    await fireEvent.pointerDown(deviceOpt, { button: 0 });
    await fireEvent.pointerUp(deviceOpt, { button: 0 });
    await waitFor(() => {
      expect(invoke).toHaveBeenCalledWith("daemon_timeline_page", { cursor: null, limit: 60, device_id: devB });
    });

    // 「···」DropdownMenu 收口「在文件管理器中打开」和「刷新」，并在底部以非交互说明收口原底部删除提示
    const pagePhotos = screen.getByTestId("page-photos");
    expect(pagePhotos.querySelector(":scope > p")).toBeNull();
    expect(pagePhotos.textContent).not.toContain("照片是普通文件，整理、导出、删除请在文件管理器中进行。");

    const moreBtn = within(header).getByTestId("photos-more-menu");
    await fireEvent.pointerDown(moreBtn, { button: 0, ctrlKey: false });
    const footnoteNote = await within(header).findByTestId("photos-footnote-note");
    expect(footnoteNote.textContent).toContain("照片是普通文件，整理、导出、删除请在文件管理器中进行。");
    expect(footnoteNote.getAttribute("role")).not.toBe("menuitem");
    await fireEvent.click(await within(header).findByRole("menuitem", { name: "在文件管理器中打开" }));
    expect(invoke).toHaveBeenCalledWith("reveal_library");

    const beforeRefreshCalls = invoke.mock.calls.filter(([c]) => c === "daemon_timeline_page").length;
    await fireEvent.pointerDown(moreBtn, { button: 0, ctrlKey: false });
    await fireEvent.click(await within(header).findByRole("menuitem", { name: "刷新" }));
    await waitFor(() => {
      expect(invoke.mock.calls.filter(([c]) => c === "daemon_timeline_page").length).toBeGreaterThan(
        beforeRefreshCalls,
      );
    });
  });

  it("照片页多选双入口（点「选择」/Checkbox）、Shift 区间连选、全选、Esc 退出与批量添加到公共相册", async () => {
    setupDesktop();
    await screen.findAllByRole("button", { name: /^查看大图/ });

    // 入口 1：点击「选择」进入多选，顶栏原地切换为批量操作条
    await fireEvent.click(screen.getByRole("button", { name: "选择" }));
    const bar = await screen.findByTestId("photos-selection-bar");
    expect(screen.queryByTestId("photos-header")).toBeNull();
    expect(within(bar).getByTestId("photos-selected-count").textContent).toContain("已选 0 项");
    expect(within(bar).getByRole("button", { name: "添加到公共相册" }).disabled).toBe(true);

    // 点击第 1 张，再 Shift+点第 3 张，连续选中全部 3 张
    const tiles = screen.getAllByRole("button", { name: /^查看大图/ });
    await fireEvent.click(tiles[0]);
    expect(within(bar).getByTestId("photos-selected-count").textContent).toContain("已选 1 项");
    await fireEvent.click(tiles[2], { shiftKey: true });
    expect(within(bar).getByTestId("photos-selected-count").textContent).toContain("已选 3 项");
    expect(within(bar).getByRole("button", { name: "取消全选" })).toBeTruthy();

    // Esc 退出多选模式并恢复顶栏
    await fireEvent.keyDown(window, { key: "Escape" });
    expect(await screen.findByTestId("photos-header")).toBeTruthy();
    expect(screen.queryByTestId("photos-selection-bar")).toBeNull();

    // 入口 2：直接点击第 2 张缩略图左上角 Checkbox 进入多选，再点第 3 张，批量添加到公共相册
    const checkboxes = screen.getAllByRole("checkbox", { name: /^选择照片/ });
    await fireEvent.click(checkboxes[1]);
    const bar2 = await screen.findByTestId("photos-selection-bar");
    expect(within(bar2).getByTestId("photos-selected-count").textContent).toContain("已选 1 项");
    await fireEvent.click(screen.getAllByRole("button", { name: /^查看大图/ })[2]);
    expect(within(bar2).getByTestId("photos-selected-count").textContent).toContain("已选 2 项");

    // 点击「添加到公共相册」复用居中 AddToAlbumDialog，点选相册一键批量加入并退出多选
    await fireEvent.click(within(bar2).getByRole("button", { name: "添加到公共相册" }));
    const addDialog = await screen.findByRole("dialog", { name: "添加到公共相册" });
    expect(within(addDialog).getByTestId("add-to-album-count").textContent).toContain("已选 2 项");
    await fireEvent.click(await within(addDialog).findByRole("button", { name: /^周末出游/ }));

    await waitFor(() => expect(screen.queryByRole("dialog", { name: "添加到公共相册" })).toBeNull());
    expect(invoke).toHaveBeenCalledWith("daemon_album_add_items", {
      album_id: "shared-1",
      hashes: [h2, h3],
    });
    expect(await screen.findByTestId("photos-header")).toBeTruthy();
    expect(toastSuccess).toHaveBeenCalledWith("已添加到「周末出游」", undefined);
  });

  it("相册页新建公共相册后自动进入详情页，支持「+ 添加照片」批量选图并立即刷新详情墙", async () => {
    location.hash = "#/albums";
    setupDesktop();

    await fireEvent.click(await screen.findByRole("button", { name: "新建相册" }));
    const createDlg = await screen.findByRole("dialog", { name: "新建相册" });
    await fireEvent.input(within(createDlg).getByLabelText("相册名称"), { target: { value: "春游" } });
    await fireEvent.click(within(createDlg).getByRole("button", { name: "创建" }));

    // 自动进入新建相册「春游」详情页，显示空态与「+ 添加照片」入口
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "新建相册" })).toBeNull());
    expect(await screen.findByRole("heading", { name: "春游" })).toBeTruthy();
    const emptyAddBtn = await screen.findByTestId("album-empty-add-photos");

    // 打开「+ 添加照片」选择器，勾选 2 张照片批量加入
    await fireEvent.click(emptyAddBtn);
    const picker = await screen.findByRole("dialog", { name: "添加照片到「春游」" });
    const pickerTiles = await within(picker).findAllByRole("button", { name: /^查看大图/ });
    await fireEvent.click(pickerTiles[0]);
    await fireEvent.click(pickerTiles[2]);
    expect(within(picker).getByTestId("album-photo-picker-count").textContent).toContain("已选 2 项");

    await fireEvent.click(within(picker).getByRole("button", { name: "添加 2 张" }));
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "添加照片到「春游」" })).toBeNull());
    expect(invoke).toHaveBeenCalledWith("daemon_album_add_items", {
      album_id: "created-1",
      hashes: [h1, h3],
    });
    expect(toastSuccess).toHaveBeenCalledWith("已添加到「春游」", undefined);

    // 详情页照片墙已刷新出 2 张照片
    const wall = await screen.findByTestId("album-photo-wall");
    expect(within(wall).getAllByRole("button", { name: /^查看大图/ })).toHaveLength(2);
  });

  it("公共相册详情多选批量移出、来源相册（我的相册）详情多选批量加入公共相册", async () => {
    location.hash = "#/albums";
    setupDesktop();

    // 1. 进入公共相册「周末出游」，确认无裸露移除钮且低频操作收进 [···]，多选 2 张批量移出
    await fireEvent.click(await screen.findByRole("button", { name: /^周末出游/ }));
    const sharedWall = await screen.findByTestId("album-photo-wall");
    expect(within(sharedWall).queryByRole("button", { name: "移出相册" })).toBeNull();
    expect(screen.queryByRole("button", { name: "改名" })).toBeNull();
    expect(screen.queryByRole("button", { name: "删除相册" })).toBeNull();

    const sharedChecks = within(sharedWall).getAllByRole("checkbox", { name: /^选择照片/ });
    await fireEvent.click(sharedChecks[0]);
    await fireEvent.click(sharedChecks[1], { shiftKey: true });
    const albumBar = await screen.findByTestId("album-selection-bar");
    expect(within(albumBar).getByTestId("album-selected-count").textContent).toContain("已选 2 项");

    await fireEvent.click(within(albumBar).getByRole("button", { name: "移出相册" }));
    await waitFor(() => expect(screen.getByText("这个相册还没有照片。")).toBeTruthy());
    expect(invoke).toHaveBeenCalledWith("daemon_album_remove_items", {
      album_id: "shared-1",
      hashes: [h1, h2],
    });
    expect(toastSuccess).toHaveBeenCalledWith("已移出 2 项。", undefined);

    // 2. 返回列表进入来源相册「旅行」，验证 [···] 仅收纳只读说明与刷新，再多选 2 张加入公共相册
    await fireEvent.click(screen.getByRole("button", { name: "返回相册列表" }));
    await fireEvent.click(await screen.findByRole("button", { name: /^旅行/ }));
    const sourceMore = await screen.findByTestId("album-detail-more");
    await fireEvent.pointerDown(sourceMore, { button: 0, ctrlKey: false });
    expect((await screen.findByTestId("album-source-readonly-note")).textContent).toContain(
      "取消勾选仅停止备份新照片，不会删除电脑已备份照片",
    );
    expect(screen.queryByRole("menuitem", { name: "改名" })).toBeNull();
    expect(screen.queryByRole("menuitem", { name: "删除相册" })).toBeNull();
    await fireEvent.keyDown(document, { key: "Escape" });
    expect(screen.queryByRole("button", { name: "添加照片" })).toBeNull();

    await fireEvent.click(screen.getByRole("button", { name: "选择" }));
    const srcBar = await screen.findByTestId("album-selection-bar");
    await fireEvent.click(within(srcBar).getByRole("button", { name: "全选" }));
    expect(within(srcBar).getByTestId("album-selected-count").textContent).toContain("已选 2 项");

    await fireEvent.click(within(srcBar).getByRole("button", { name: "添加到公共相册" }));
    const addDlg = await screen.findByRole("dialog", { name: "添加到公共相册" });
    expect(within(addDlg).getByTestId("add-to-album-count").textContent).toContain("已选 2 项");
    await fireEvent.click(await within(addDlg).findByRole("button", { name: /^周末出游/ }));

    await waitFor(() => expect(screen.queryByRole("dialog", { name: "添加到公共相册" })).toBeNull());
    expect(invoke).toHaveBeenCalledWith("daemon_album_add_items", {
      album_id: "shared-1",
      hashes: [h1, h2],
    });
    expect(screen.queryByTestId("album-selection-bar")).toBeNull();
  });

  it("三处照片网格去掉选中黑框与 checkbox 圆形套壳，且照片页/相册页切换选择态锁定顶栏高度防抖动", async () => {
    const assertCleanTile = (tileBtn, checkbox, { selected }) => {
      const btnCls = tileBtn.className.split(/\s+/);
      expect(btnCls).not.toContain("ring-ink");
      expect(btnCls).not.toContain("ring-offset-2");
      expect(btnCls).not.toContain("hover:outline-2");
      expect(btnCls).not.toContain("hover:outline-ink");
      if (selected) {
        expect(tileBtn.querySelector('[data-selected-overlay="true"]')).toBeTruthy();
      }
      const wrapCls = checkbox.parentElement.className.split(/\s+/);
      expect(wrapCls).not.toContain("rounded-full");
      expect(wrapCls).not.toContain("bg-surface-dark/65");
      const boxCls = checkbox.className.split(/\s+/);
      expect(boxCls.some((c) => c.startsWith("shadow-"))).toBe(true);
      expect(boxCls.some((c) => c.startsWith("data-checked:bg-"))).toBe(true);
    };

    // 1. 照片页：顶栏与选择栏统一锁定 min-h-[52px]，选择栏恢复 px-4 py-2 留白且保持 0px 跳动（#2254 / D#2239）
    setupDesktop();
    const header = await screen.findByTestId("photos-header");
    expect(header.className.split(/\s+/)).toContain("min-h-[52px]");

    const photoTiles = await screen.findAllByRole("button", { name: /^查看大图/ });
    const photoChecks = screen.getAllByRole("checkbox", { name: /^选择照片/ });
    assertCleanTile(photoTiles[0], photoChecks[0], { selected: false });

    await fireEvent.click(screen.getByRole("button", { name: "选择" }));
    const bar = await screen.findByTestId("photos-selection-bar");
    expect(bar.className.split(/\s+/)).toContain("min-h-[52px]");
    expect(bar.className.split(/\s+/)).toContain("px-4");
    expect(bar.className.split(/\s+/)).toContain("py-2");
    expect(bar.className.split(/\s+/)).not.toContain("py-2.5");

    await fireEvent.click(screen.getAllByRole("button", { name: /^查看大图/ })[0]);
    assertCleanTile(
      screen.getAllByRole("button", { name: /^查看大图/ })[0],
      screen.getAllByRole("checkbox", { name: /^选择照片/ })[0],
      { selected: true },
    );

    cleanup();
    // 2. 相册详情页：进入选择态保留 album-detail-header 并同高锁定 52px 切换操作条，无多余圆形套壳与黑框（#2366）
    location.hash = "#/albums";
    setupDesktop();
    await fireEvent.click(await screen.findByRole("button", { name: /^周末出游/ }));
    const albumWall = await screen.findByTestId("album-photo-wall");
    const detailHeader = screen.getByTestId("album-detail-header");
    expect(detailHeader.querySelector('[data-testid="album-detail-actions"]')?.className.split(/\s+/)).toContain("min-h-[52px]");

    await fireEvent.click(screen.getByRole("button", { name: "选择" }));
    expect(screen.getByTestId("album-detail-header")).toBeTruthy();
    const albumBar = await screen.findByTestId("album-selection-bar");
    expect(albumBar.className.split(/\s+/)).toContain("min-h-[52px]");
    expect(albumBar.className.split(/\s+/)).toContain("px-4");
    expect(albumBar.className.split(/\s+/)).toContain("py-2");
    expect(albumBar.className.split(/\s+/)).not.toContain("py-2.5");
    await fireEvent.click(within(albumWall).getAllByRole("button", { name: /^查看大图/ })[0]);
    assertCleanTile(
      within(albumWall).getAllByRole("button", { name: /^查看大图/ })[0],
      within(albumWall).getAllByRole("checkbox", { name: /^选择照片/ })[0],
      { selected: true },
    );

    // 3. 选图弹窗：同样去掉黑框与圆形套壳
    await fireEvent.click(within(albumBar).getByRole("button", { name: "退出选择" }));
    await fireEvent.click(screen.getByRole("button", { name: "添加照片" }));
    const picker = await screen.findByRole("dialog", { name: "添加照片到「周末出游」" });
    const pickerTiles = await within(picker).findAllByRole("button", { name: /^查看大图/ });
    await fireEvent.click(pickerTiles[2]);
    assertCleanTile(
      within(picker).getAllByRole("button", { name: /^查看大图/ })[2],
      within(picker).getAllByRole("checkbox", { name: /^选择照片/ })[2],
      { selected: true },
    );
  });

  // #2254（D#2239）反证说明：
  // 1) 若 photos-selection-bar 退回 min-h-11 / px-3 或删掉 py-2，留白与锁高断言立即判红；
  // 2) 若 photos-header 退回 min-h-11（44px）而非 min-h-[52px]，顶栏高度与 0px 跳动断言立即判红；
  // 3) 若 photos-selection-bar 内部按钮仍保留 h-10（40px）而未收齐到 h-9（36px），
  //    在 py-2（上下共 16px）下外框会被撑到 40 + 16 = 56px != 52px，导致 4px 跳动并判红。
  it("#2254 photos-selection-bar 恢复 px-4 py-2 留白并与 photos-header 统一锁高 52px，进出多选 0px 跳动", async () => {
    setupDesktop();
    const header = await screen.findByTestId("photos-header");
    await screen.findAllByRole("button", { name: /^查看大图/ });
    const headerCls = tokensOf(header);
    expect(headerCls.has("min-h-[52px]")).toBe(true);
    expect(headerCls.has("min-h-11")).toBe(false);
    const headerGeom = resolveBarGeometry(header);
    expect(headerGeom.minH).toBe(52);
    expect(headerGeom.maxControlH).toBe(44);
    expect(headerGeom.renderedHeight).toBe(52);

    // 切入多选态：photos-selection-bar 具备 min-h-[52px] + px-4 + py-2，且内部按钮统一 36px，总高严格 52px（0px 跳动）
    await fireEvent.click(within(header).getByRole("button", { name: "选择" }));
    const bar = await screen.findByTestId("photos-selection-bar");
    expect(screen.queryByTestId("photos-header")).toBeNull();

    const barCls = tokensOf(bar);
    expect(barCls.has("min-h-[52px]")).toBe(true);
    expect(barCls.has("min-h-11")).toBe(false);
    expect(barCls.has("px-4")).toBe(true);
    expect(barCls.has("px-3")).toBe(false);
    expect(barCls.has("py-2")).toBe(true);
    expect(barCls.has("py-2.5")).toBe(false);
    expect(barCls.has("bg-linen")).toBe(true);
    expect(barCls.has("items-center")).toBe(true);

    // 验证左侧退出按钮与右侧两个操作按钮均收齐到 36px（h-9 / size-9），避免在 py-2 下把容器撑到 56px
    const exitBtn = within(bar).getByRole("button", { name: "退出选择" });
    const selectAllBtn = within(bar).getByRole("button", { name: "全选" });
    const addBtn = within(bar).getByRole("button", { name: "添加到公共相册" });
    expect(resolveHeightPx(exitBtn)).toBe(36);
    expect(resolveHeightPx(selectAllBtn)).toBe(36);
    expect(resolveHeightPx(addBtn)).toBe(36);
    expect(tokensOf(selectAllBtn).has("h-10")).toBe(false);
    expect(tokensOf(addBtn).has("h-10")).toBe(false);

    const barGeom = resolveBarGeometry(bar);
    expect(barGeom.minH).toBe(52);
    expect(barGeom.padX).toBe(16);
    expect(barGeom.padY).toBe(8);
    expect(barGeom.renderedHeight).toBe(52);
    expect(barGeom.renderedHeight - headerGeom.renderedHeight).toBe(0);

    // 全选后文案切换为「取消全选」与「已选 3 项」，高度和留白保持不变
    await fireEvent.click(selectAllBtn);
    expect(within(bar).getByTestId("photos-selected-count").textContent).toContain("已选 3 项");
    expect(within(bar).getByRole("button", { name: "取消全选" })).toBeTruthy();
    expect(resolveBarGeometry(bar).renderedHeight).toBe(52);

    // 点击退出按钮恢复顶栏，切回后高度仍为 52px（0px 跳动）
    await fireEvent.click(exitBtn);
    const restoredHeader = await screen.findByTestId("photos-header");
    expect(screen.queryByTestId("photos-selection-bar")).toBeNull();
    expect(resolveBarGeometry(restoredHeader).renderedHeight).toBe(52);
    expect(resolveBarGeometry(restoredHeader).renderedHeight - barGeom.renderedHeight).toBe(0);
  });

  // #2366 INV-2 反证说明：
  // 1) 若 album-selection-bar 仍保留 min-h-11 / px-3 或缺少 py-2，留白与锁高断言立即判红；
  // 2) 若 album-detail-actions 仍为 min-h-11（44px），进出多选模式会产生 8px 高度跳动并判红；
  // 3) 若 album-selection-bar 内部按钮未收齐到 h-9（36px），在 py-2（上下 16px）下外框会被撑到 56px 并判红。
  it("#2366 INV-2: 相册详情页 album-selection-bar 对齐 photos-selection-bar 留白(px-4 py-2)、锁高(52px)与按钮高度(h-9)，进出多选 0px 跳动", async () => {
    location.hash = "#/albums";
    setupDesktop();

    const verifyAlbumSelectionBar = async (albumNamePattern, primaryActionLabel) => {
      await fireEvent.click(await screen.findByRole("button", { name: albumNamePattern }));
      await screen.findByTestId("album-photo-wall");

      const actions = screen.getByTestId("album-detail-actions");
      const actionsCls = tokensOf(actions);
      expect(actionsCls.has("min-h-[52px]")).toBe(true);
      expect(actionsCls.has("min-h-11")).toBe(false);
      const actionsGeom = resolveBarGeometry(actions);
      expect(actionsGeom.minH).toBe(52);
      expect(actionsGeom.renderedHeight).toBe(52);

      // 进入多选：album-selection-bar 具备与 photos-selection-bar 一致的 min-h-[52px] px-4 py-2，按钮统一 36px，总高 52px
      await fireEvent.click(within(actions).getByRole("button", { name: "选择" }));
      const bar = await screen.findByTestId("album-selection-bar");
      const barCls = tokensOf(bar);
      expect(barCls.has("min-h-[52px]")).toBe(true);
      expect(barCls.has("min-h-11")).toBe(false);
      expect(barCls.has("px-4")).toBe(true);
      expect(barCls.has("px-3")).toBe(false);
      expect(barCls.has("py-2")).toBe(true);
      expect(barCls.has("py-2.5")).toBe(false);
      expect(barCls.has("bg-linen")).toBe(true);
      expect(barCls.has("items-center")).toBe(true);

      const exitBtn = within(bar).getByRole("button", { name: "退出选择" });
      const selectAllBtn = within(bar).getByRole("button", { name: "全选" });
      const primaryBtn = within(bar).getByRole("button", { name: primaryActionLabel });
      expect(resolveHeightPx(exitBtn)).toBe(36);
      expect(resolveHeightPx(selectAllBtn)).toBe(36);
      expect(resolveHeightPx(primaryBtn)).toBe(36);
      expect(tokensOf(selectAllBtn).has("h-10")).toBe(false);
      expect(tokensOf(primaryBtn).has("h-10")).toBe(false);

      const barGeom = resolveBarGeometry(bar);
      expect(barGeom.minH).toBe(52);
      expect(barGeom.padX).toBe(16);
      expect(barGeom.padY).toBe(8);
      expect(barGeom.renderedHeight).toBe(52);
      expect(barGeom.renderedHeight - actionsGeom.renderedHeight).toBe(0);

      // 全选后文案切换且总高不变
      await fireEvent.click(selectAllBtn);
      expect(within(bar).getByTestId("album-selected-count").textContent).toContain("已选 2 项");
      expect(within(bar).getByRole("button", { name: "取消全选" })).toBeTruthy();
      expect(resolveBarGeometry(bar).renderedHeight).toBe(52);

      // 退出多选后恢复正常操作栏，高度仍严格 52px（0px 跳动）
      await fireEvent.click(exitBtn);
      const restoredActions = await screen.findByTestId("album-detail-actions");
      expect(screen.queryByTestId("album-selection-bar")).toBeNull();
      expect(resolveBarGeometry(restoredActions).renderedHeight).toBe(52);
      expect(resolveBarGeometry(restoredActions).renderedHeight - barGeom.renderedHeight).toBe(0);

      await fireEvent.click(screen.getByRole("button", { name: "返回相册列表" }));
      await screen.findByTestId("albums-header");
    };

    // 分别验证公共相册（移出相册）与来源相册（添加到公共相册）两套操作分支
    await verifyAlbumSelectionBar(/^周末出游/, "移出相册");
    await verifyAlbumSelectionBar(/^旅行/, "添加到公共相册");
  });

  // #2366 INV-3 反证说明：
  // 1) 若相册详情页返回按钮仍停留在 px-1 py-0.5（热区约 22–24px），未达到 tokens.json size.desktop.tap-min (44px)，本条判红；
  // 2) 若扩大内边距后未用负左外边距（-ml-*）抵消左侧内边距，左箭头会相对下方相册标题右偏，对齐断言判红。
  it("#2366 INV-3: 相册详情页返回按钮点击热区达到 tokens.json desktop.tap-min (44px) 且左箭头与标题左边缘对齐", async () => {
    const tapMinPx = Number.parseInt(tokens.size.desktop["tap-min"].value, 10);
    expect(tapMinPx).toBe(44);

    location.hash = "#/albums";
    setupDesktop();
    await fireEvent.click(await screen.findByRole("button", { name: /^周末出游/ }));
    const detailHeader = await screen.findByTestId("album-detail-header");

    const backBtn = within(detailHeader).getByRole("button", { name: "返回相册列表" });
    const backCls = tokensOf(backBtn);

    // 1. 热区达到桌面控件点击热区下限 44px，不再使用过小的 px-1 / py-0.5
    expect(resolveHeightPx(backBtn)).toBeGreaterThanOrEqual(tapMinPx);
    expect(resolveMinWidthPx(backBtn)).toBeGreaterThanOrEqual(tapMinPx);
    expect(backCls.has("py-0.5")).toBe(false);
    expect(backCls.has("px-1")).toBe(false);

    // 2. 左侧内边距与负左外边距严格抵消，保持左箭头与同列下方相册标题左边缘整齐对齐
    let padLeftPx = 0;
    let negMarginLeftPx = 0;
    for (const tok of backCls) {
      const pl = parseTwPx(tok, "pl-") ?? parseTwPx(tok, "px-");
      if (pl !== null) padLeftPx = pl;
      const nml = parseTwPx(tok, "-ml-");
      if (nml !== null) negMarginLeftPx = nml;
    }
    expect(padLeftPx).toBeGreaterThan(0);
    expect(negMarginLeftPx).toBe(padLeftPx);

    const heading = within(backBtn.parentElement).getByRole("heading", { name: "周末出游" });
    expect(heading).toBeTruthy();

    // 3. 点击返回按钮正常回到相册列表页
    await fireEvent.click(backBtn);
    expect(await screen.findByTestId("albums-header")).toBeTruthy();
  });

  const expectSecondaryButton = (btn) => {
    const cls = tokensOf(btn);
    expect(cls.has("bg-primary")).toBe(false);
    expect(cls.has("text-primary-foreground")).toBe(false);
    expect(cls.has("bg-transparent")).toBe(true);
    expect(cls.has("border-border-strong")).toBe(true);
  };

  const expectPrimaryButton = (btn) => {
    const cls = tokensOf(btn);
    expect(cls.has("bg-primary")).toBe(true);
    expect(cls.has("text-primary-foreground")).toBe(true);
    expect(cls.has("border-border-strong")).toBe(false);
  };

  // #2386 INV-1 反证说明：
  // 1) 若相册列表顶栏「新建相册」仍使用 variant="primary"（含 bg-primary），本条断言立即判红；
  // 2) 若非空公共相册详情顶栏「添加照片」仍使用 variant="primary"（含 bg-primary），本条断言立即判红；
  // 3) 若总览页右上角「添加设备」偏离 secondary，本条断言立即判红。
  it("#2386 INV-1: 各页顶栏常驻添加/新建按钮统一为 secondary（总览添加设备、相册列表新建相册、非空公共相册详情添加照片）", async () => {
    location.hash = "#/overview";
    setupDesktop({ pairedDevices: 2 });

    // 1. 总览页（有已配对设备）：右上角「+ 添加设备」为 secondary
    const overviewAddDeviceBtn = await screen.findByRole("button", { name: "添加设备" });
    expectSecondaryButton(overviewAddDeviceBtn);

    // 2. 相册列表页：顶栏「+ 新建相册」为 secondary，顶栏无墨黑 primary 按钮
    const nav = document.querySelector("aside.sidebar nav");
    await fireEvent.click(within(nav).getByRole("button", { name: "相册" }));
    const albumsHeader = await screen.findByTestId("albums-header");
    const newAlbumBtn = within(albumsHeader).getByRole("button", { name: "新建相册" });
    expectSecondaryButton(newAlbumBtn);
    expect(
      [...albumsHeader.querySelectorAll("button")].filter((b) => tokensOf(b).has("bg-primary")),
    ).toHaveLength(0);

    // 3. 非空公共相册详情页：顶栏「+ 添加照片」为 secondary，顶栏无墨黑 primary 按钮
    await fireEvent.click(await screen.findByRole("button", { name: /^周末出游/ }));
    await screen.findByTestId("album-photo-wall");
    const detailActions = screen.getByTestId("album-detail-actions");
    const topbarAddPhotosBtn = within(detailActions).getByRole("button", { name: "添加照片" });
    expectSecondaryButton(topbarAddPhotosBtn);
    expect(
      [...detailActions.querySelectorAll("button")].filter((b) => tokensOf(b).has("bg-primary")),
    ).toHaveLength(0);
  });

  // #2386 INV-2 反证说明：
  // 1) 若空公共相册页内「添加照片」引导仍停留在 secondary，或顶栏同时渲染 primary 导致双主按钮，本条判红；
  // 2) 若无设备总览的「显示配对二维码」降级为 secondary，本条判红；
  // 3) 若新建相册弹窗「创建」或添加照片弹窗「添加 N 张」最终确认按钮失去 primary 样式，本条判红。
  it("#2386 INV-2: 仅空态主引导与弹窗最终确认提交使用墨黑 primary（无设备总览、空公共相册、新建与加图弹窗）", async () => {
    location.hash = "#/overview";
    setupDesktop({ pairedDevices: 0 });

    // 1. 无设备总览：空态主引导「显示配对二维码」保持 primary
    const emptyOverviewCard = await screen.findByTestId("overview-empty-add");
    const generateQrBtn = within(emptyOverviewCard).getByRole("button", { name: "显示配对二维码" });
    expectPrimaryButton(generateQrBtn);

    // 2. 切到相册页打开新建相册弹窗：确认按钮「创建」保持 primary，取消保持 secondary
    const nav = document.querySelector("aside.sidebar nav");
    await fireEvent.click(within(nav).getByRole("button", { name: "相册" }));
    const albumsHeader = await screen.findByTestId("albums-header");
    await fireEvent.click(within(albumsHeader).getByRole("button", { name: "新建相册" }));
    const createDlg = await screen.findByRole("dialog", { name: "新建相册" });
    expectSecondaryButton(within(createDlg).getByRole("button", { name: "取消" }));
    const createSubmitBtn = within(createDlg).getByRole("button", { name: "创建" });
    expectPrimaryButton(createSubmitBtn);

    // 提交新建后自动进入空公共相册详情页
    await fireEvent.input(within(createDlg).getByLabelText("相册名称"), { target: { value: "春游" } });
    await fireEvent.click(createSubmitBtn);
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "新建相册" })).toBeNull());
    expect(await screen.findByRole("heading", { name: "春游" })).toBeTruthy();

    // 3. 空公共相册页：空态引导「添加照片」为 primary，且是空相册页内唯一 primary 按钮（顶栏添加照片保持 secondary）
    const emptyAddBtn = await screen.findByTestId("album-empty-add-photos");
    expectPrimaryButton(emptyAddBtn);
    const detailActions = screen.getByTestId("album-detail-actions");
    const topbarAddBtn = within(detailActions).getByRole("button", { name: "添加照片" });
    expectSecondaryButton(topbarAddBtn);
    const pageAlbums = screen.getByTestId("page-albums");
    const primaryButtonsInEmptyAlbum = [...pageAlbums.querySelectorAll("button")].filter((b) =>
      tokensOf(b).has("bg-primary"),
    );
    expect(primaryButtonsInEmptyAlbum).toEqual([emptyAddBtn]);

    // 4. 添加照片选图弹窗：取消保持 secondary，最终提交按钮（「添加照片」/「添加 2 张」）保持 primary
    await fireEvent.click(emptyAddBtn);
    const picker = await screen.findByRole("dialog", { name: "添加照片到「春游」" });
    expectSecondaryButton(within(picker).getByRole("button", { name: "取消" }));
    expectPrimaryButton(within(picker).getByRole("button", { name: "添加照片" }));

    const pickerTiles = await within(picker).findAllByRole("button", { name: /^查看大图/ });
    await fireEvent.click(pickerTiles[0]);
    await fireEvent.click(pickerTiles[1]);
    const pickerConfirmBtn = within(picker).getByRole("button", { name: "添加 2 张" });
    expectPrimaryButton(pickerConfirmBtn);
  });
});
