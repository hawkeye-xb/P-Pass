// @vitest-environment jsdom
// #2190 全屏暗色沉浸大图查看器与全站共用居中「添加到公共相册」Dialog 真实 DOM 交互测试。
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
vi.mock("@tauri-apps/plugin-dialog", () => ({ open: vi.fn(), confirm: vi.fn(), message: vi.fn() }));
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
import AddToAlbumDialog from "./lib/AddToAlbumDialog.svelte";
import { setLocale } from "./lib/i18n.js";

const hash1 = "1".repeat(64);
const hash2 = "2".repeat(64);
const hash3 = "3".repeat(64);
const devA = "a".repeat(64);

function tokensOf(el) {
  return new Set((el.getAttribute("class") || "").split(/\s+/).filter(Boolean));
}

async function openMoreMenu(viewer) {
  const trigger = within(viewer).getByTestId("photo-viewer-more");
  await fireEvent.pointerDown(trigger, { button: 0, ctrlKey: false });
}

function setupDesktop({ albums = [] } = {}) {
  let rev = 1;
  let nextId = 1;
  const rows = new Map(albums.map((a) => [a.album_id, { ...a }]));
  invoke.mockImplementation(async (cmd, p) => {
    switch (cmd) {
      case "wizard_state":
        return { show_wizard: false };
      case "service_state":
        return { state: "running" };
      case "daemon_status":
        return { version: "0.13.0", library_dir: "/library", photo_count: 2 };
      case "daemon_devices_list":
        return { devices: [{ node_id: devA, name: "小米手机" }] };
      case "daemon_timeline_page":
        return {
          items: [
            { hash: hash1, media_type: "photo", taken_at: 1_700_000_000, src_device: devA },
            { hash: hash2, media_type: "photo", taken_at: 1_699_999_000, src_device: devA },
          ],
          next: null,
        };
      case "daemon_asset_path":
        return {
          path: p.hash === hash1 ? "/library/originals/photo1.jpg" : "/library/originals/photo2.jpg",
          source_devices: [devA],
        };
      case "daemon_album_list":
        return { albums_rev: rev, albums: [...rows.values()] };
      case "daemon_album_create": {
        const album = {
          album_id: `created-${nextId++}`,
          kind: "shared",
          name: p.name,
          cover_hash: null,
          item_count: 0,
        };
        rows.set(album.album_id, album);
        return { albums_rev: ++rev, album };
      }
      case "daemon_album_add_items": {
        const cur = rows.get(p.album_id);
        if (cur) {
          rows.set(p.album_id, {
            ...cur,
            cover_hash: cur.cover_hash ?? p.hashes[0] ?? null,
            item_count: (cur.item_count ?? 0) + p.hashes.length,
          });
        }
        return { albums_rev: ++rev, added: p.hashes.length };
      }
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

describe("#2190 全屏暗色沉浸大图查看器与居中「添加到公共相册」Dialog", () => {
  it("大图查看器采用全屏 --pp-surface-dark 沉浸布局，无白底圆角壳与底部 5 按钮栏，顶栏 [←]/[···] 可达", async () => {
    setupDesktop({
      albums: [
        { album_id: "shared-1", kind: "shared", name: "周末出游", cover_hash: hash2, item_count: 3 },
      ],
    });
    const thumbs = await screen.findAllByRole("button", { name: /查看大图/ });
    await fireEvent.click(thumbs[0]);

    const viewer = await screen.findByRole("dialog");
    const cls = tokensOf(viewer);
    expect(cls.has("bg-surface-dark")).toBe(true);
    expect(cls.has("h-full")).toBe(true);
    expect(cls.has("w-full")).toBe(true);
    expect(cls.has("bg-paper")).toBe(false);
    expect(cls.has("rounded-xl")).toBe(false);

    // 取消底部 5 按钮栏，不再默认露出底部操作按钮
    expect(viewer.querySelector(".modal-actions")).toBeNull();
    expect(within(viewer).queryByRole("button", { name: "添加到公共相册" })).toBeNull();
    expect(within(viewer).queryByRole("button", { name: "用系统应用打开原文件" })).toBeNull();
    expect(within(viewer).queryByRole("button", { name: "在文件管理器中显示" })).toBeNull();

    // 顶栏左侧 [←] 返回/关闭、右侧 [···] 更多菜单
    const topbar = within(viewer).getByTestId("photo-viewer-topbar");
    const backBtn = within(topbar).getByRole("button", { name: "关闭" });
    expect(backBtn.querySelector("svg")).toBeTruthy();
    expect(within(topbar).getByRole("button", { name: "更多操作" })).toBeTruthy();

    // 点开 [···] 菜单并验证 Esc 先关菜单不关查看器
    await openMoreMenu(viewer);
    expect(await within(viewer).findByRole("menuitem", { name: "添加到公共相册" })).toBeTruthy();
    expect(within(viewer).getByRole("menuitem", { name: "查看详情" })).toBeTruthy();
    expect(within(viewer).getByRole("menuitem", { name: "用系统应用打开原文件" })).toBeTruthy();
    expect(within(viewer).getByRole("menuitem", { name: "在文件管理器中显示" })).toBeTruthy();
    expect(within(viewer).queryByRole("menuitem", { name: "移出相册" })).toBeNull();

    // 真实键盘 Esc 从当前焦点/document 冒泡到 window：先关闭菜单，不关闭底层查看器
    await fireEvent.keyDown(document.activeElement ?? document.body, { key: "Escape" });
    await waitFor(() => expect(within(viewer).queryByRole("menuitem", { name: "查看详情" })).toBeNull());
    expect(screen.getByRole("dialog")).toBe(viewer);

    // 点击 [←] 关闭查看器
    await fireEvent.click(backBtn);
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
  });

  it("点击「查看详情」展开右侧暗色详情面板并展示拍摄时间、原文件路径与来源设备", async () => {
    setupDesktop();
    const thumbs = await screen.findAllByRole("button", { name: /查看大图/ });
    await fireEvent.click(thumbs[0]);

    const viewer = await screen.findByRole("dialog");
    expect(within(viewer).queryByTestId("photo-viewer-details")).toBeNull();

    await openMoreMenu(viewer);
    await fireEvent.click(await within(viewer).findByRole("menuitem", { name: "查看详情" }));

    const details = await within(viewer).findByTestId("photo-viewer-details");
    await waitFor(() => {
      expect(details.textContent).toContain("/library/originals/photo1.jpg");
    });
    expect(details.textContent).toContain("照片");
    expect(within(details).getByTestId("photo-viewer-sources").textContent).toContain("备份来源：小米手机");

    // 关闭详情面板但不关闭查看器
    await fireEvent.click(within(details).getByRole("button", { name: "关闭 查看详情" }));
    expect(within(viewer).queryByTestId("photo-viewer-details")).toBeNull();
    expect(screen.getByRole("dialog")).toBe(viewer);
  });

  it("从 [···] 打开居中「添加到公共相册」Dialog：Esc 仅关弹窗、ArrowRight 不切底图、点击相册一键加入并弹 toast", async () => {
    setupDesktop({
      albums: [
        { album_id: "shared-1", kind: "shared", name: "周末出游", cover_hash: hash2, item_count: 3 },
        { album_id: "shared-2", kind: "shared", name: "空相册", cover_hash: null, item_count: 0 },
      ],
    });
    const thumbs = await screen.findAllByRole("button", { name: /查看大图/ });
    await fireEvent.click(thumbs[0]);
    const viewer = await screen.findByRole("dialog");

    // 打开居中「添加到公共相册」Dialog
    await openMoreMenu(viewer);
    await fireEvent.click(await within(viewer).findByRole("menuitem", { name: "添加到公共相册" }));

    const addDialog = await screen.findByRole("dialog", { name: "添加到公共相册" });
    const addCls = tokensOf(addDialog);
    expect(addCls.has("bg-paper")).toBe(true);
    expect(addCls.has("rounded-xl")).toBe(true);

    // 居中弹窗打开期间按 ArrowRight 不得切换底层大图
    const imgBefore = within(viewer).getByRole("img", { name: /查看大图/ }).getAttribute("src");
    await fireEvent.keyDown(window, { key: "ArrowRight" });
    expect(within(viewer).getByRole("img", { name: /查看大图/ }).getAttribute("src")).toBe(imgBefore);

    // 列表展示封面缩略图与元信息
    const list = await within(addDialog).findByTestId("add-to-album-list");
    const weekendBtn = within(list).getByRole("button", { name: /^周末出游/ });
    expect(weekendBtn.textContent).toContain("3 张");
    expect(weekendBtn.querySelector("img")).toBeTruthy();
    const emptyBtn = within(list).getByRole("button", { name: /^空相册/ });
    expect(emptyBtn.querySelector("svg")).toBeTruthy();

    // Esc 仅关闭居中弹窗，不关闭底层大图查看器
    await fireEvent.keyDown(window, { key: "Escape" });
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "添加到公共相册" })).toBeNull());
    expect(screen.getByRole("dialog")).toBe(viewer);

    // 再次打开并点选「周末出游」，立即加入、关闭弹窗并弹 sonner toast
    await openMoreMenu(viewer);
    await fireEvent.click(await within(viewer).findByRole("menuitem", { name: "添加到公共相册" }));
    const addDialog2 = await screen.findByRole("dialog", { name: "添加到公共相册" });
    await fireEvent.click(await within(addDialog2).findByRole("button", { name: /^周末出游/ }));

    await waitFor(() => expect(screen.queryByRole("dialog", { name: "添加到公共相册" })).toBeNull());
    expect(invoke).toHaveBeenCalledWith("daemon_album_add_items", {
      album_id: "shared-1",
      hashes: [hash1],
    });
    expect(toastSuccess).toHaveBeenCalledWith("已添加到「周末出游」", undefined);
  });

  it("无公共相册时顶部「+ 新建相册」仍可用，原地输名直接新建并把当前照片加入，关闭弹窗并弹 toast", async () => {
    setupDesktop({ albums: [] });
    const thumbs = await screen.findAllByRole("button", { name: /查看大图/ });
    await fireEvent.click(thumbs[0]);
    const viewer = await screen.findByRole("dialog");

    await openMoreMenu(viewer);
    await fireEvent.click(await within(viewer).findByRole("menuitem", { name: "添加到公共相册" }));

    const addDialog = await screen.findByRole("dialog", { name: "添加到公共相册" });
    expect(await within(addDialog).findByText("还没有可加入的公共相册。")).toBeTruthy();

    // 点击顶部「+ 新建相册」，原地出现输入框
    await fireEvent.click(within(addDialog).getByTestId("add-to-album-new"));
    const input = await within(addDialog).findByLabelText("相册名称");
    const submitBtn = within(addDialog).getByRole("button", { name: "创建" });
    expect(submitBtn.disabled).toBe(true);

    await fireEvent.input(input, { target: { value: "  家庭聚会  " } });
    expect(submitBtn.disabled).toBe(false);
    await fireEvent.click(submitBtn);

    await waitFor(() => expect(screen.queryByRole("dialog", { name: "添加到公共相册" })).toBeNull());
    expect(invoke).toHaveBeenCalledWith("daemon_album_create", { name: "家庭聚会" });
    expect(invoke).toHaveBeenCalledWith("daemon_album_add_items", {
      album_id: "created-1",
      hashes: [hash1],
    });
    expect(toastSuccess).toHaveBeenCalledWith("已添加到「家庭聚会」", undefined);
  });

  it("AddToAlbumDialog 支持批量 hashes 数组（供后续多选复用）并正确处理加载/写入失败", async () => {
    const onClose = vi.fn();
    const onAdded = vi.fn();
    const onWarning = vi.fn();
    let failLoad = true;
    let failWrite = true;
    const call = vi.fn(async (method, params) => {
      if (method === "album.list") {
        if (failLoad) throw new Error("network");
        return {
          albums: [
            { album_id: "shared-batch", kind: "shared", name: "全家福", cover_hash: null, item_count: 5 },
          ],
        };
      }
      if (method === "album.add_items") {
        if (failWrite) throw new Error("disk full");
        return { added: params.hashes.length, snapshot_pending: false };
      }
      return {};
    });

    render(AddToAlbumDialog, {
      props: {
        open: true,
        hashes: [hash1, hash2, hash3],
        call,
        devices: [],
        onClose,
        onAdded,
        onWarning,
      },
    });

    const dlg = await screen.findByRole("dialog", { name: "添加到公共相册" });
    expect(within(dlg).getByTestId("add-to-album-count").textContent).toContain("已选 3 项");

    // 首次加载失败展示错误与重试
    expect((await within(dlg).findByRole("alert")).textContent).toContain("无法加载相册");
    failLoad = false;
    await fireEvent.click(within(dlg).getByRole("button", { name: "重试" }));

    const albumRow = await within(dlg).findByRole("button", { name: /^全家福/ });
    // 写入失败时弹窗不关，内部播报 alert
    await fireEvent.click(albumRow);
    expect((await within(dlg).findByRole("alert")).textContent).toContain("相册没有更新");
    expect(onClose).not.toHaveBeenCalled();

    // 再次点击写入成功：批量传入全部 3 个 hashes 并回调 onAdded + onClose
    failWrite = false;
    await fireEvent.click(albumRow);
    await waitFor(() => expect(onClose).toHaveBeenCalledTimes(1));
    expect(call).toHaveBeenCalledWith("album.add_items", {
      album_id: "shared-batch",
      hashes: [hash1, hash2, hash3],
    });
    expect(onAdded).toHaveBeenCalledWith({
      added: 3,
      albumId: "shared-batch",
      albumName: "全家福",
      total: 3,
    });
  });
});
