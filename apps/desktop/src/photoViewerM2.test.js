// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/svelte";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { rgbaToThumbHash } from "thumbhash";

const { invoke } = vi.hoisted(() => {
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: { getItem: () => null, setItem() {}, removeItem() {} },
  });
  return { invoke: vi.fn() };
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

import App from "./App.svelte";
import { setLocale } from "./lib/i18n.js";

function sampleThumbHashBase64() {
  const rgba = new Uint8Array(4 * 4 * 4).fill(180);
  return Buffer.from(rgbaToThumbHash(4, 4, rgba)).toString("base64");
}

const hash1 = "1".repeat(64);
const hash2 = "2".repeat(64);
const devA = "a".repeat(64);
const devB = "b".repeat(64);

class FakeIntersectionObserver {
  constructor(cb) {
    this.cb = cb;
  }
  observe() {}
  disconnect() {}
}

beforeEach(() => {
  setLocale("zh");
  location.hash = "#/photos";
  invoke.mockReset();
  globalThis.IntersectionObserver = FakeIntersectionObserver;
  if (!window.matchMedia) {
    window.matchMedia = () => ({
      matches: false,
      media: "",
      addEventListener() {},
      removeEventListener() {},
      addListener() {},
      removeListener() {},
    });
  }
});

afterEach(() => {
  cleanup();
});

it("照片墙展示 thumbhash 占位与视频时长角标，页头保持安静只显示真实张数", async () => {
  const th = sampleThumbHashBase64();
  invoke.mockImplementation(async (cmd, p) => {
    switch (cmd) {
      case "wizard_state": return { show_wizard: false };
      case "service_state": return { state: "running" };
      case "daemon_status": return {
        version: "0.13.0",
        library_dir: "/library",
        photo_count: 2,
        photo_sources: 5,
      };
      case "daemon_devices_list": return {
        devices: [
          { node_id: devA, name: "小米手机" },
          { node_id: devB, name: "备用 iPhone" },
        ],
      };
      case "daemon_timeline_page": return {
        items: [
          { hash: hash1, media_type: "photo", taken_at: 1_700_000_000, src_device: devA, thumbhash: th },
          { hash: hash2, media_type: "video", taken_at: 1_699_999_000, src_device: devB, duration_ms: 125_000 },
        ],
        next: null,
      };
      case "daemon_asset_path": return {
        path: "/library/originals/a.jpg",
        source_devices: p.hash === hash1 ? [devA, devB] : [devB],
      };
      default: return {};
    }
  });

  render(App);

  const page = await screen.findByTestId("page-photos");
  // 页头安静只展示真实张数（2 张），不展示合并重复噪音
  await waitFor(() => {
    expect(page.textContent).toContain("2 张");
  });
  const headerSub = page.querySelector("p");
  expect(headerSub?.textContent).toContain("2 张");
  expect(headerSub?.textContent).not.toContain("5");
  expect(headerSub?.textContent).not.toContain("合并");

  // thumbhash 占位图已渲染
  const placeholder = await within(page).findByTestId("thumbhash-placeholder");
  expect(placeholder.getAttribute("src")).toMatch(/^data:image\/png;base64,/);

  // 视频角标显示规范格式化时长 2:05
  const badge = await within(page).findByTestId("video-duration-badge");
  expect(badge.textContent.trim()).toBe("2:05");

  // 点击第一张照片打开全屏暗色大图查看器，检查暗色背景、缩放控件、更多菜单「查看详情」与键盘切图
  const buttons = within(page).getAllByRole("button", { name: /查看大图/ });
  await fireEvent.click(buttons[0]);

  const dialog = await screen.findByRole("dialog");
  const dialogClasses = new Set((dialog.getAttribute("class") || "").split(/\s+/));
  expect(dialogClasses.has("bg-surface-dark")).toBe(true);
  expect(dialogClasses.has("bg-paper")).toBe(false);
  expect(within(dialog).getByTestId("photo-viewer-topbar")).toBeTruthy();

  // 打开顶栏 [···] 菜单并点「查看详情」，查看来源设备信息
  const moreBtn = within(dialog).getByTestId("photo-viewer-more");
  await fireEvent.pointerDown(moreBtn, { button: 0, ctrlKey: false });
  const detailsItem = await screen.findByRole("menuitem", { name: "查看详情" });
  await fireEvent.click(detailsItem);

  await waitFor(() => {
    expect(within(dialog).getByTestId("photo-viewer-sources").textContent).toContain("备份来源：小米手机、备用 iPhone");
  });

  // 缩放按钮可放大并重置
  expect(within(dialog).getByTestId("photo-zoom-scale").textContent.trim()).toBe("100%");
  await fireEvent.click(within(dialog).getByRole("button", { name: "放大" }));
  await waitFor(() => {
    expect(within(dialog).getByTestId("photo-zoom-scale").textContent.trim()).not.toBe("100%");
  });
  await fireEvent.click(within(dialog).getByRole("button", { name: "重置缩放" }));
  await waitFor(() => {
    expect(within(dialog).getByTestId("photo-zoom-scale").textContent.trim()).toBe("100%");
  });

  // 键盘右箭头切换到下一张（视频，仅来自 备用 iPhone）
  await fireEvent.keyDown(window, { key: "ArrowRight" });
  await waitFor(() => {
    expect(within(dialog).getByTestId("photo-viewer-sources").textContent).toContain("备份来源：备用 iPhone");
    expect(within(dialog).getByTestId("photo-viewer-sources").textContent).not.toContain("小米手机");
  });

  // Esc 关闭查看器
  await fireEvent.keyDown(window, { key: "Escape" });
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
});
