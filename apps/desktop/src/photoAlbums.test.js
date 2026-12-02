// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/svelte";
import { afterEach, beforeEach, expect, it, vi } from "vitest";

const { invoke, handlers, confirm } = vi.hoisted(() => {
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: { getItem: () => null, setItem() {}, removeItem() {} },
  });
  return { invoke: vi.fn(), handlers: new Map(), confirm: vi.fn() };
});
vi.mock("@tauri-apps/api/core", () => ({
  invoke,
  convertFileSrc: (file, p = "asset") => `${p}://localhost/${file}`,
}));
vi.mock("@tauri-apps/api/app", () => ({ getVersion: async () => "0.13.0" }));
vi.mock("@tauri-apps/api/event", () => ({ listen: async (name, fn) => {
  handlers.set(name, fn);
  return () => handlers.delete(name);
} }));
vi.mock("@tauri-apps/plugin-dialog", () => ({ open: vi.fn(), confirm, message: vi.fn() }));
vi.mock("@tauri-apps/plugin-updater", () => ({ check: async () => null }));
vi.mock("@tauri-apps/plugin-opener", () => ({ openUrl: vi.fn() }));

import App from "./App.svelte";
import { setLocale } from "./lib/i18n.js";

const hash = "a".repeat(64);
const device = "b".repeat(64);
const asset = { hash, media_type: "photo", taken_at: 0 };

function desktop(mediaType = "photo") {
  let rev = 1;
  const rows = new Map([["source", {
    album_id: "source",
    kind: "source",
    name: "旅行",
    owner_device: device,
    cover_hash: hash,
    item_count: 1,
  }]]);
  const items = new Map([["source", [{ asset, added_by: device }]]]);
  invoke.mockImplementation(async (cmd, p) => {
    switch (cmd) {
      case "wizard_state": return { show_wizard: false };
      case "service_state": return { state: "running" };
      case "daemon_status": return { version: "0.13.0", library_dir: "/library" };
      case "daemon_devices_list": return { devices: [{ node_id: device, name: "旅行手机" }] };
      case "daemon_timeline_page": return { items: [{ ...asset, media_type: mediaType }] };
      case "daemon_album_list": return { albums_rev: rev, albums: [...rows.values()] };
      case "daemon_album_items": return { albums_rev: rev, album_id: p.album_id, items: items.get(p.album_id) ?? [] };
      case "daemon_album_create": {
        const album = { album_id: "shared", kind: "shared", name: p.name, cover_hash: null, item_count: 0 };
        rows.set("shared", album);
        return { albums_rev: ++rev, album };
      }
      case "daemon_album_rename": {
        const album = { ...rows.get(p.album_id), name: p.name };
        rows.set(p.album_id, album);
        return { albums_rev: ++rev, album };
      }
      case "daemon_album_add_items": {
        items.set(p.album_id, p.hashes.map((h) => ({ asset: { ...asset, hash: h } })));
        const cur = rows.get(p.album_id);
        if (cur) rows.set(p.album_id, { ...cur, cover_hash: p.hashes[0] ?? null, item_count: p.hashes.length });
        return { albums_rev: ++rev, added: p.hashes.length };
      }
      case "daemon_album_remove_items": {
        items.set(p.album_id, []);
        const cur = rows.get(p.album_id);
        if (cur) rows.set(p.album_id, { ...cur, cover_hash: null, item_count: 0 });
        return { albums_rev: ++rev, removed: p.hashes.length };
      }
      case "daemon_album_delete":
        rows.delete(p.album_id);
        items.delete(p.album_id);
        return { albums_rev: ++rev, deleted: true };
      case "allow_media_scope": return "/library/originals/video.mov";
      case "daemon_thumb_get": return { jpeg_base64: "VEhVTUI=" };
      case "daemon_asset_path": return { path: "/library/originals/example.heic" };
      default: return {};
    }
  });
  render(App);
  return { remoteRename(name) {
    rows.set("shared", { ...rows.get("shared"), name });
    handlers.get("daemon-event")?.({ payload: { event: "albums.changed", data: { albums_rev: ++rev } } });
  } };
}

const button = (name) => screen.findByRole("button", { name });
const click = async (name) => fireEvent.click(await button(name));
const dialog = () => screen.findByRole("dialog");
async function openViewerMenu(viewerScope) {
  const trigger = viewerScope.getByTestId("photo-viewer-more");
  await fireEvent.pointerDown(trigger, { button: 0, ctrlKey: false });
}

beforeEach(() => {
  setLocale("zh");
  location.hash = "#/photos";
  invoke.mockReset();
  handlers.clear();
  confirm.mockReset().mockResolvedValue(true);
  window.matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {} });
  vi.stubGlobal("IntersectionObserver", class { observe() {} disconnect() {} });
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

it("显示 1440 预览；系统打开与文件管理器只发送照片标识", async () => {
  desktop();
  await click(/^查看大图/);
  const viewer = within(await dialog());
  const img = await viewer.findByRole("img", { name: /^查看大图/ });
  expect(img.getAttribute("src")).toBe(`ppf-thumb://localhost/${hash}.1440.jpg`);
  expect(invoke.mock.calls.some(([cmd]) => cmd === "daemon_thumb_get")).toBe(false);
  for (const [label, command] of [["用系统应用打开原文件", "open_asset"], ["在文件管理器中显示", "reveal_asset"]]) {
    await openViewerMenu(viewer);
    const action = await viewer.findByRole("menuitem", { name: label });
    await waitFor(() => expect(action.getAttribute("aria-disabled")).not.toBe("true"));
    await fireEvent.click(action);
    expect(invoke).toHaveBeenCalledWith(command, { hash });
  }
});

it("旧库的 1440 路径未命中时，使用本次请求返回的预览而不再读同一个路径", async () => {
  desktop();
  await click(/^查看大图/);
  const viewer = within(await dialog());
  const initial = viewer.getByRole("img", { name: /^查看大图/ });
  expect(initial.getAttribute("src")).toBe(`ppf-thumb://localhost/${hash}.1440.jpg`);
  await fireEvent.error(initial);
  await waitFor(() => {
    expect(viewer.getByRole("img", { name: /^查看大图/ }).getAttribute("src"))
      .toBe("data:image/jpeg;base64,VEhVTUI=");
  });
  expect(invoke.mock.calls.filter(([cmd]) => cmd === "daemon_thumb_get"))
    .toEqual([["daemon_thumb_get", { hash, size: 1440 }]]);
});

it("侧栏独立相册导航与照片页解耦；按设备筛选照片，来源相册只读且显示封面与元信息", async () => {
  desktop();
  // 照片页不再包含「全部照片 / 相册」二级切换按钮
  expect(screen.queryByRole("button", { name: "全部照片" })).toBeNull();
  const nav = document.querySelector("aside.sidebar nav");
  const navLabels = Array.from(nav.querySelectorAll("button")).map((b) => b.textContent?.trim());
  expect(navLabels).toEqual(["总览", "照片", "相册", "家人与设备", "活动记录", "设置"]);

  const trigger = await screen.findByTestId("photos-device-select");
  await fireEvent.click(trigger);
  const opt = await screen.findByRole("option", { name: "旅行手机" });
  await fireEvent.pointerDown(opt, { button: 0 });
  await fireEvent.pointerUp(opt, { button: 0 });
  await waitFor(() => expect(invoke).toHaveBeenCalledWith("daemon_timeline_page", { cursor: null, limit: 60, device_id: device }));

  // 点击侧栏「相册」一级导航，进入独立相册页
  await fireEvent.click(within(nav).getByRole("button", { name: "相册" }));
  expect(location.hash).toBe("#/albums");
  expect(document.querySelector("main.content")?.getAttribute("data-page")).toBe("albums");
  expect(await screen.findByTestId("page-albums")).toBeTruthy();
  expect(await screen.findByRole("heading", { name: "我的相册" })).toBeTruthy();
  // #2253 (D#2243): 我的相册分组副标题补齐来源只读说明及取消勾选后果。
  // 反证：删去 album-source-subtitle 或弱化取消勾选提示，以下断言必红。
  const sourceSubtitle = await screen.findByTestId("album-source-subtitle");
  expect(sourceSubtitle.textContent).toContain("按手机备份范围自动生成");
  expect(sourceSubtitle.textContent).toContain("手机「备份范围」");
  expect(sourceSubtitle.textContent).toContain("取消勾选仅停止备份新照片，不会删除电脑已备份照片");
  const sourceCard = await button(/^旅行/);
  expect(sourceCard.textContent).toContain("1 张 · 旅行手机");
  await fireEvent.click(sourceCard);

  expect(await screen.findByRole("heading", { name: "旅行" })).toBeTruthy();
  expect(await screen.findByText("1 张 · 来源：旅行手机")).toBeTruthy();
  expect(screen.queryByRole("button", { name: "添加照片" })).toBeNull();
  expect(screen.queryByRole("button", { name: "改名" })).toBeNull();
  expect(screen.queryByRole("button", { name: "删除相册" })).toBeNull();
  expect(screen.queryByRole("button", { name: "移出相册" })).toBeNull();

  // #2253 (D#2243): 来源相册详情页顶栏 [···] 菜单收纳只读说明（非 menuitem），不含改名/删除写操作。
  // 反证：隐藏来源相册 [···] 菜单或漏掉只读/取消勾选说明，以下断言必红。
  const sourceMore = await screen.findByTestId("album-detail-more");
  await fireEvent.pointerDown(sourceMore, { button: 0, ctrlKey: false });
  const readonlyNote = await screen.findByTestId("album-source-readonly-note");
  expect(readonlyNote.getAttribute("role")).not.toBe("menuitem");
  expect(readonlyNote.textContent).toContain("按手机备份范围自动生成");
  expect(readonlyNote.textContent).toContain("手机「备份范围」");
  expect(readonlyNote.textContent).toContain("取消勾选仅停止备份新照片，不会删除电脑已备份照片");
  expect(screen.queryByRole("menuitem", { name: "改名" })).toBeNull();
  expect(screen.queryByRole("menuitem", { name: "删除相册" })).toBeNull();
  const listCallsBeforeRefresh = invoke.mock.calls.filter(([cmd]) => cmd === "daemon_album_list").length;
  await fireEvent.click(await screen.findByRole("menuitem", { name: "刷新" }));
  await waitFor(() => {
    expect(invoke.mock.calls.filter(([cmd]) => cmd === "daemon_album_list").length).toBeGreaterThan(listCallsBeforeRefresh);
  });

  // 来源相册详情页大图查看器 [···] 菜单不显示移出项
  await click(/^查看大图/);
  const viewer = within(await dialog());
  await openViewerMenu(viewer);
  expect(await viewer.findByRole("menuitem", { name: "添加到公共相册" })).toBeTruthy();
  expect(viewer.queryByRole("menuitem", { name: "移出相册" })).toBeNull();
  await fireEvent.click(viewer.getByRole("button", { name: "关闭" }));

  // 返回相册列表
  await click("返回相册列表");
  expect(await screen.findByTestId("albums-header")).toBeTruthy();
});

it("创建、改名、加图、角标/大图移图、推送刷新和删除分组不影响图库照片", async () => {
  const d = desktop();
  const nav = document.querySelector("aside.sidebar nav");

  await fireEvent.click(within(nav).getByRole("button", { name: "相册" }));
  await click("新建相册");
  const createDialog = within(await dialog());
  expect(createDialog.getByRole("button", { name: "创建" }).disabled).toBe(true);
  await fireEvent.input(createDialog.getByLabelText("相册名称"), { target: { value: "  周末  " } });
  await fireEvent.click(createDialog.getByRole("button", { name: "创建" }));
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());

  // 新建公共相册后自动进入详情页，且展示「+ 添加照片」入口
  expect(await screen.findByRole("heading", { name: "周末" })).toBeTruthy();
  expect(await screen.findByText("0 张 · 创建于：此电脑")).toBeTruthy();
  expect(await screen.findByTestId("album-empty-add-photos")).toBeTruthy();

  // 改名收口在顶栏 [···] 菜单内
  const openAlbumMore = async () => {
    const more = await screen.findByTestId("album-detail-more");
    await fireEvent.pointerDown(more, { button: 0, ctrlKey: false });
  };
  await openAlbumMore();
  await fireEvent.click(await screen.findByRole("menuitem", { name: "改名" }));
  const renameDialog = within(await dialog());
  await fireEvent.input(renameDialog.getByLabelText("相册名称"), { target: { value: "周末出游" } });
  await fireEvent.click(renameDialog.getByRole("button", { name: "保存" }));
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
  expect(await screen.findByRole("heading", { name: "周末出游" })).toBeTruthy();

  d.remoteRename("家人出游");
  expect(await screen.findByRole("heading", { name: "家人出游" })).toBeTruthy();

  // 切回侧栏「照片」页，在大图查看器 [···] 菜单弹出居中「添加到公共相册」Dialog，一键加入并关闭
  await fireEvent.click(within(nav).getByRole("button", { name: "照片" }));
  await click(/^查看大图/);
  const viewer = within(await dialog());
  await openViewerMenu(viewer);
  await fireEvent.click(await viewer.findByRole("menuitem", { name: "添加到公共相册" }));
  const addDialog = await screen.findByRole("dialog", { name: "添加到公共相册" });
  await fireEvent.click(await within(addDialog).findByRole("button", { name: /^家人出游/ }));
  await waitFor(() => expect(screen.queryByRole("dialog", { name: "添加到公共相册" })).toBeNull());
  expect(invoke).toHaveBeenCalledWith("daemon_album_add_items", { album_id: "shared", hashes: [hash] });
  await fireEvent.click(viewer.getByRole("button", { name: "关闭" }));

  // 回到侧栏「相册」页查看刚加入的照片，验证多选批量移出与紧凑墙（无裸露单张移除钮）
  await fireEvent.click(within(nav).getByRole("button", { name: "相册" }));
  if (!screen.queryByRole("heading", { name: "家人出游" })) await click(/^家人出游/);
  const wall = await screen.findByTestId("album-photo-wall");
  expect(screen.queryByText(/添加自/)).toBeNull();
  expect(within(wall).queryByRole("button", { name: "移出相册" })).toBeNull();
  await fireEvent.click(within(wall).getByRole("checkbox", { name: /^选择照片/ }));
  await click("移出相册");
  expect(await screen.findByText("这个相册还没有照片。")).toBeTruthy();
  expect(invoke).toHaveBeenCalledWith("daemon_album_remove_items", { album_id: "shared", hashes: [hash] });

  // 再加一次图，验证从公共相册点开大图查看器也可在 [···] 菜单中直接移出相册
  await fireEvent.click(within(nav).getByRole("button", { name: "照片" }));
  await click(/^查看大图/);
  const viewer2 = within(await dialog());
  await openViewerMenu(viewer2);
  await fireEvent.click(await viewer2.findByRole("menuitem", { name: "添加到公共相册" }));
  const addDialog2 = await screen.findByRole("dialog", { name: "添加到公共相册" });
  await fireEvent.click(await within(addDialog2).findByRole("button", { name: /^家人出游/ }));
  await waitFor(() => expect(screen.queryByRole("dialog", { name: "添加到公共相册" })).toBeNull());
  await fireEvent.click(viewer2.getByRole("button", { name: "关闭" }));

  await fireEvent.click(within(nav).getByRole("button", { name: "相册" }));
  await click(/^家人出游/);
  await click(/^查看大图/);
  const albumViewer = within(await dialog());
  await openViewerMenu(albumViewer);
  await fireEvent.click(await albumViewer.findByRole("menuitem", { name: "移出相册" }));
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
  expect(await screen.findByText("这个相册还没有照片。")).toBeTruthy();

  // 删除相册收口在 [···] 菜单，仍需二次确认
  confirm.mockResolvedValueOnce(false);
  await openAlbumMore();
  await fireEvent.click(await screen.findByRole("menuitem", { name: "删除相册" }));
  expect(confirm).toHaveBeenCalledWith("删除「家人出游」只会移除相册分组，不会删除原文件。", expect.any(Object));
  expect(invoke.mock.calls.some(([cmd]) => cmd === "daemon_album_delete")).toBe(false);
  await openAlbumMore();
  await fireEvent.click(await screen.findByRole("menuitem", { name: "删除相册" }));
  await waitFor(() => expect(screen.queryByRole("heading", { name: "家人出游" })).toBeNull());
  expect(invoke).toHaveBeenCalledWith("daemon_album_delete", { album_id: "shared" });

  // 删除分组后原照片仍在时间线
  await fireEvent.click(within(nav).getByRole("button", { name: "照片" }));
  expect(await button(/^查看大图/)).toBeTruthy();
});

it("英文界面侧栏显示独立 Albums 导航，照片页与相册页文案完整", async () => {
  setLocale("en");
  desktop();
  const nav = document.querySelector("aside.sidebar nav");
  await fireEvent.click(within(nav).getByRole("button", { name: "Albums" }));
  expect(await screen.findByRole("heading", { name: "Shared albums" })).toBeTruthy();
  expect(await screen.findByRole("heading", { name: "My albums" })).toBeTruthy();
  const enSourceSubtitle = await screen.findByTestId("album-source-subtitle");
  expect(enSourceSubtitle.textContent).toContain("backup range");
  expect(enSourceSubtitle.textContent).toContain("won't delete photos already backed up");
  expect(screen.getByRole("button", { name: "New album" })).toBeTruthy();
  await fireEvent.click(await button(/^旅行/));
  const enSourceMore = await screen.findByTestId("album-detail-more");
  await fireEvent.pointerDown(enSourceMore, { button: 0, ctrlKey: false });
  const enReadonlyNote = await screen.findByTestId("album-source-readonly-note");
  expect(enReadonlyNote.textContent).toContain("backup range");
  expect(enReadonlyNote.textContent).toContain("won't delete photos already backed up");
  expect(screen.queryByRole("menuitem", { name: "Rename" })).toBeNull();
  expect(screen.queryByRole("menuitem", { name: "Delete album" })).toBeNull();
  await fireEvent.keyDown(document, { key: "Escape" });
  await fireEvent.click(within(nav).getByRole("button", { name: "Photos" }));
  expect(screen.queryByRole("button", { name: "All photos" })).toBeNull();
  await click(/^View full size/);
  const enViewer = within(await dialog());
  await openViewerMenu(enViewer);
  expect(await enViewer.findByRole("menuitem", { name: "Open original in default app" })).toBeTruthy();
});

it("视频继续走单文件流式授权，旧代错误不影响新打开的视频", async () => {
  desktop("video");
  const container = document.body;
  const first = await openVideo(container);
  expect(first.getAttribute("src")).toBe("asset://localhost//library/originals/video.mov");
  expect(invoke).toHaveBeenCalledWith("allow_media_scope", { hash });
  await click("关闭");
  const second = await openVideo(container);
  expect(second).not.toBe(first);
  await fireEvent.error(first);
  expect(container.querySelector("video")).toBe(second);
  Object.defineProperties(second, { videoWidth: { value: 0 }, videoHeight: { value: 0 } });
  await fireEvent.loadedMetadata(second);
  const fallback = await within(await dialog()).findByRole("img", { name: /^查看大图/ });
  expect(fallback.getAttribute("src")).toBe("data:image/jpeg;base64,VEhVTUI=");
  expect(invoke).toHaveBeenCalledWith("daemon_thumb_get", { hash, size: 1024 });
});

it("新建相册弹窗保存失败时错误提示渲染在 Dialog 内部", async () => {
  desktop();
  const baseImpl = invoke.getMockImplementation();
  invoke.mockImplementation(async (cmd, p) => {
    if (cmd === "daemon_album_create") throw new Error("write failed");
    return baseImpl(cmd, p);
  });

  const nav = await screen.findByRole("navigation");
  await fireEvent.click(within(nav).getByRole("button", { name: "相册" }));
  await click("新建相册");

  const dlg = await dialog();
  await fireEvent.input(within(dlg).getByLabelText("相册名称"), { target: { value: "失败测试" } });
  await fireEvent.click(within(dlg).getByRole("button", { name: "创建" }));

  const alert = await within(dlg).findByRole("alert");
  expect(alert.textContent).toContain("相册没有更新");
});

async function openVideo(container) {
  await click(/^查看大图/);
  return waitFor(() => {
    const video = container.querySelector("video");
    expect(video).not.toBeNull();
    return video;
  });
}
