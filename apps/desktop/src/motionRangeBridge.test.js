// @vitest-environment jsdom
// #2265：App.svelte → PhotoViewer → resolveMotionClipProtocolSrc → ppf-motion 协议端到端接线回归锁。
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/svelte";
import { afterEach, beforeEach, expect, it, vi } from "vitest";

const { invoke } = vi.hoisted(() => {
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: { getItem: () => null, setItem() {}, removeItem() {} },
  });
  return { invoke: vi.fn() };
});

vi.mock("@tauri-apps/api/core", () => ({
  invoke,
  convertFileSrc: (file, proto = "asset") => `${proto}://localhost/${file}`,
}));
vi.mock("@tauri-apps/api/app", () => ({ getVersion: async () => "0.13.0" }));
vi.mock("@tauri-apps/api/event", () => ({ listen: async () => () => {} }));
vi.mock("@tauri-apps/plugin-dialog", () => ({ open: vi.fn(), confirm: vi.fn(), message: vi.fn() }));
vi.mock("@tauri-apps/plugin-updater", () => ({ check: async () => null }));
vi.mock("@tauri-apps/plugin-opener", () => ({ openUrl: vi.fn() }));

import App from "./App.svelte";
import { setLocale } from "./lib/i18n.js";

const motionHash = "c".repeat(64);
const liveImgHash = "d".repeat(64);
const liveVidHash = "e".repeat(64);
const devA = "1".repeat(64);

class FakeIntersectionObserver {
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
  document.body.innerHTML = "";
});

// 反证：若 App.svelte 未把 resolveMotionClipProtocolSrc 传入 PhotoViewer，
// 点击 motion_photo（offset > 0）的 LIVE 开关会退回 unavailable 提示而无法渲染 <video>，本条红。
it("App.svelte 全链路把 motion_photo 与 live_photo 的 LIVE 播放接到 ppf-motion 协议 URL", async () => {
  invoke.mockImplementation(async (cmd, p) => {
    switch (cmd) {
      case "wizard_state":
        return { show_wizard: false };
      case "service_state":
        return { state: "running" };
      case "daemon_status":
        return { version: "0.13.0", library_dir: "/library", photo_count: 2 };
      case "daemon_devices_list":
        return { devices: [{ node_id: devA, name: "测试手机" }] };
      case "daemon_timeline_page":
        return {
          items: [
            {
              hash: motionHash,
              media_type: "photo",
              taken_at: 1_700_000_000,
              src_device: devA,
              motion_clip: {
                blob_hash: motionHash,
                offset: 98304,
                length: 262144,
                kind: "motion_photo",
              },
            },
            {
              hash: liveImgHash,
              media_type: "photo",
              taken_at: 1_699_999_000,
              src_device: devA,
              motion_clip: {
                blob_hash: liveVidHash,
                offset: 0,
                length: 131072,
                kind: "live_photo",
              },
            },
          ],
          next: null,
        };
      case "daemon_asset_path":
        return { path: `/library/originals/${p.hash}.jpg`, source_devices: [devA] };
      default:
        return {};
    }
  });

  render(App);

  const page = await screen.findByTestId("page-photos");
  const buttons = await waitFor(() => {
    const all = within(page).getAllByRole("button", { name: /查看大图/ });
    expect(all.length).toBe(2);
    return all;
  });

  // 1. 打开第 1 张（Android 嵌入式 motion_photo，offset > 0），点击 LIVE
  await fireEvent.click(buttons[0]);
  const dialog = await screen.findByRole("dialog");
  await fireEvent.click(within(dialog).getByTestId("photo-viewer-live-toggle"));

  const motionVideo = await within(dialog).findByTestId("motion-clip-video");
  expect(motionVideo.getAttribute("src")).toBe(
    `ppf-motion://localhost/${motionHash}.98304.262144.mp4`,
  );
  expect(within(dialog).queryByTestId("motion-clip-guidance")).toBeNull();

  // 2. 切到第 2 张（iOS live_photo，offset == 0），点击 LIVE 也统一走 ppf-motion
  await fireEvent.keyDown(window, { key: "ArrowRight" });
  await waitFor(() => {
    expect(within(dialog).queryByTestId("motion-clip-video")).toBeNull();
  });
  await fireEvent.click(within(dialog).getByTestId("photo-viewer-live-toggle"));
  const liveVideo = await within(dialog).findByTestId("motion-clip-video");
  expect(liveVideo.getAttribute("src")).toBe(
    `ppf-motion://localhost/${liveVidHash}.0.131072.mp4`,
  );
});
