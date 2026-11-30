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
  const rows = new Map([["source", { album_id: "source", kind: "source", name: "旅行", owner_device: device }]]);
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
        const album = { album_id: "shared", kind: "shared", name: p.name };
        rows.set("shared", album);
        return { albums_rev: ++rev, album };
      }
      case "daemon_album_rename": {
        const album = { ...rows.get(p.album_id), name: p.name };
        rows.set(p.album_id, album);
        return { albums_rev: ++rev, album };
      }
      case "daemon_album_add_items":
        items.set(p.album_id, p.hashes.map((hash) => ({ asset: { ...asset, hash } })));
        return { albums_rev: ++rev, added: p.hashes.length };
      case "daemon_album_remove_items":
        items.set(p.album_id, []);
        return { albums_rev: ++rev, removed: p.hashes.length };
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
    const action = viewer.getByRole("button", { name: label });
    await waitFor(() => expect(action.disabled).toBe(false));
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

it("按设备筛选全部图库，来源相册只读且显示设备名", async () => {
  desktop();
  const filters = await screen.findByRole("combobox", { name: "来源设备" });
  await screen.findByRole("option", { name: "旅行手机" });
  await fireEvent.change(filters, { target: { value: device } });
  await waitFor(() => expect(invoke).toHaveBeenCalledWith("daemon_timeline_page", { cursor: null, limit: 60, device_id: device }));
  await click("相册");
  expect(await screen.findByRole("heading", { name: "我的相册" })).toBeTruthy();
  await click(/^旅行/);
  expect(await screen.findAllByText("来源：旅行手机")).toHaveLength(2);
  expect(screen.queryByRole("button", { name: "改名" })).toBeNull();
  expect(screen.queryByRole("button", { name: "删除相册" })).toBeNull();
  expect(screen.queryByRole("button", { name: "移出相册" })).toBeNull();
});

it("创建、改名、加图、移图、推送刷新和删除分组不影响图库照片", async () => {
  const d = desktop();
  await click("相册");
  await click("新建公共相册");
  await fireEvent.input(await screen.findByLabelText("相册名称"), { target: { value: "  周末  " } });
  await click("创建");
  await click(/^周末/);
  expect(await screen.findByText("创建于：此电脑")).toBeTruthy();
  await click("改名");
  await fireEvent.input(await screen.findByLabelText("相册名称"), { target: { value: "周末出游" } });
  await click("保存");
  expect(await screen.findByRole("heading", { name: "周末出游" })).toBeTruthy();
  d.remoteRename("家人出游");
  expect(await screen.findByRole("heading", { name: "家人出游" })).toBeTruthy();

  await click("全部照片");
  await click(/^查看大图/);
  const viewer = within(await dialog());
  await fireEvent.click(viewer.getByRole("button", { name: "加入公共相册" }));
  const picker = await viewer.findByRole("combobox", { name: "公共相册" });
  await fireEvent.change(picker, { target: { value: "shared" } });
  await fireEvent.click(viewer.getByRole("button", { name: "加入" }));
  await waitFor(() => expect(viewer.queryByRole("button", { name: "加入" })).toBeNull());
  expect(invoke).toHaveBeenCalledWith("daemon_album_add_items", { album_id: "shared", hashes: [hash] });
  await fireEvent.click(viewer.getByRole("button", { name: "关闭" }));

  await click("相册");
  if (!screen.queryByRole("heading", { name: "家人出游" })) await click(/^家人出游/);
  expect(await screen.findByText("添加自：此电脑")).toBeTruthy();
  await click("移出相册");
  expect(await screen.findByText("这个相册还没有照片。")).toBeTruthy();
  expect(invoke).toHaveBeenCalledWith("daemon_album_remove_items", { album_id: "shared", hashes: [hash] });
  confirm.mockResolvedValueOnce(false);
  await click("删除相册");
  expect(confirm).toHaveBeenCalledWith("删除「家人出游」只会移除相册分组，不会删除原文件。", expect.any(Object));
  expect(invoke.mock.calls.some(([cmd]) => cmd === "daemon_album_delete")).toBe(false);
  await click("删除相册");
  await waitFor(() => expect(screen.queryByRole("heading", { name: "家人出游" })).toBeNull());
  expect(invoke).toHaveBeenCalledWith("daemon_album_delete", { album_id: "shared" });
  await click("全部照片");
  expect(await button(/^查看大图/)).toBeTruthy();
});

it("英文界面显示预览入口和公共相册的只读分组", async () => {
  setLocale("en");
  desktop();
  await click("Albums");
  expect(await screen.findByRole("heading", { name: "Shared albums" })).toBeTruthy();
  expect(await screen.findByRole("heading", { name: "My albums" })).toBeTruthy();
  await click("All photos");
  await click(/^View full size/);
  expect(within(await dialog()).getByRole("button", { name: "Open original in default app" })).toBeTruthy();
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

async function openVideo(container) {
  await click(/^查看大图/);
  return waitFor(() => {
    const video = container.querySelector("video");
    expect(video).not.toBeNull();
    return video;
  });
}
