// @vitest-environment jsdom
// #2252（D#2240）桌面端全屏查看器视频移除原生 <video controls> 压暗遮罩，改用轻量底部播控条真实 DOM 交互测试。
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/svelte";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import axe from "axe-core";
import PhotoViewer from "./lib/PhotoViewer.svelte";
import { setLocale } from "./lib/i18n.js";
import tokens from "../../../assets/design/tokens.json";

const videoHash1 = "a".repeat(64);
const photoHash2 = "b".repeat(64);
const devA = "1".repeat(64);

const VIDEO_ITEM = {
  hash: videoHash1,
  media_type: "video",
  taken_at: 1_700_000_000,
  duration_ms: 125_000,
  src_device: devA,
};

const PHOTO_ITEM = {
  hash: photoHash2,
  media_type: "photo",
  taken_at: 1_699_999_000,
  src_device: devA,
};

/** 为 jsdom 里的 <video> 装上真实播放/暂停/时长/音量状态机，验证 DOM 与播控条闭环同步。 */
function attachMediaHarness(video, { duration = 125 } = {}) {
  let paused = true;
  let ended = false;
  let currentTime = 0;
  let muted = Boolean(video.muted);
  let volume = 1;
  const playSpy = vi.fn(() => {
    paused = false;
    ended = false;
    video.dispatchEvent(new Event("play"));
    return Promise.resolve();
  });
  const pauseSpy = vi.fn(() => {
    paused = true;
    video.dispatchEvent(new Event("pause"));
  });

  Object.defineProperties(video, {
    paused: { configurable: true, get: () => paused },
    ended: { configurable: true, get: () => ended },
    duration: { configurable: true, get: () => duration },
    videoWidth: { configurable: true, get: () => 1920 },
    videoHeight: { configurable: true, get: () => 1080 },
    currentTime: {
      configurable: true,
      get: () => currentTime,
      set: (v) => {
        currentTime = Number(v);
      },
    },
    muted: {
      configurable: true,
      get: () => muted,
      set: (v) => {
        muted = Boolean(v);
      },
    },
    volume: {
      configurable: true,
      get: () => volume,
      set: (v) => {
        volume = Number(v);
      },
    },
    play: { configurable: true, value: playSpy },
    pause: { configurable: true, value: pauseSpy },
  });

  return {
    playSpy,
    pauseSpy,
    setTime(sec) {
      currentTime = sec;
      video.dispatchEvent(new Event("timeupdate"));
    },
    finish() {
      currentTime = duration;
      paused = true;
      ended = true;
      video.dispatchEvent(new Event("ended"));
    },
  };
}

function renderVideoViewer(overrides = {}) {
  const invoke = vi.fn(async (cmd, args) => {
    if (cmd === "allow_media_scope") return `/library/originals/${args.hash}.mp4`;
    return {};
  });
  const call = vi.fn(async (method, params) => {
    if (method === "asset.path") {
      return { path: `/library/originals/${params.hash}.mp4`, source_devices: [devA] };
    }
    if (method === "thumb.get") {
      return { jpeg_base64: "VEhVTUI=" };
    }
    return {};
  });
  const onClose = vi.fn();
  const onSelectItem = vi.fn();

  const props = {
    item: VIDEO_ITEM,
    list: [VIDEO_ITEM, PHOTO_ITEM],
    devices: [{ node_id: devA, name: "客厅手机" }],
    suspended: false,
    call,
    invoke,
    convertFileSrc: (file, proto = "asset") => `${proto}://localhost/${file}`,
    photoName: (it) => (it ? `clip-${it.hash.slice(0, 6)}` : ""),
    formatExactTime: () => "2026-12-02 20:00",
    onClose,
    onSelectItem,
    ...overrides,
  };

  const view = render(PhotoViewer, { props });
  return { ...view, invoke, call, onClose, onSelectItem };
}

function contrastRatio(fgHex, bgHex) {
  const lum = (hex) => {
    const c = [0, 2, 4].map((i) => parseInt(hex.slice(i + 1, i + 3), 16) / 255);
    const [r, g, b] = c.map((s) => (s <= 0.04045 ? s / 12.92 : ((s + 0.055) / 1.055) ** 2.4));
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  };
  const [l1, l2] = [lum(fgHex), lum(bgHex)].sort((a, b) => b - a);
  return (l1 + 0.05) / (l2 + 0.05);
}

beforeEach(() => {
  setLocale("zh");
  document.documentElement.lang = "zh-CN";
  document.title = "P-Pass";
});

afterEach(() => {
  cleanup();
  document.body.innerHTML = "";
});

describe("#2252 全屏视频轻量底部播控条（移除原生 controls 压暗遮罩）", () => {
  // 反证：若 <video> 仍保留原生 controls 属性、破坏 allow_media_scope 授权链路，
  // 或把播控条叠盖在视频主体容器内 ⇒ 本条红。
  it("移除 <video> 原生 controls 属性，保留 allow_media_scope 流式播放，播控条位于视频下方独立分排不压暗画面", async () => {
    const { invoke } = renderVideoViewer();
    const dialog = await screen.findByRole("dialog");

    const video = await waitFor(() => {
      const el = dialog.querySelector("video");
      expect(el).not.toBeNull();
      return el;
    });

    expect(invoke).toHaveBeenCalledWith("allow_media_scope", { hash: videoHash1 });
    expect(video.getAttribute("src")).toBe(`asset://localhost//library/originals/${videoHash1}.mp4`);
    expect(video.hasAttribute("controls")).toBe(false);
    expect(video.controls).toBe(false);

    const layout = within(dialog).getByTestId("photo-viewer-video-layout");
    const bar = within(dialog).getByTestId("video-control-bar");
    expect(bar.getAttribute("role")).toBe("group");
    expect(bar.getAttribute("aria-label")).toBe("视频播放控制");

    // 播控条与视频容器为纵向兄弟节点，绝不作为定位遮罩叠压在视频画面上方
    const layoutChildren = Array.from(layout.children);
    expect(layoutChildren).toHaveLength(2);
    expect(layoutChildren[0].contains(video)).toBe(true);
    expect(layoutChildren[0].contains(bar)).toBe(false);
    expect(layoutChildren[1]).toBe(bar);
    expect((bar.getAttribute("class") || "").split(/\s+/)).not.toContain("absolute");

    // 对比度遵循 tokens.json：paper (#FBF8F2) 在 ink (#171512) 与 surface-dark (#211E1A) 上均 ≥ 7:1
    const paper = tokens.color.paper.value;
    const ink = tokens.color.ink.value;
    const surfaceDark = tokens.color["surface-dark"].value;
    expect(contrastRatio(paper, ink)).toBeGreaterThanOrEqual(7);
    expect(contrastRatio(paper, surfaceDark)).toBeGreaterThanOrEqual(7);
  });

  // 反证：若点击播放/暂停按钮或视频画面未能真实调用 play()/pause()，或 aria-label 未同步切换，
  // 或播完重播未归零进度 ⇒ 本条红。
  it("点击播放/暂停按钮与视频主体均可真实切换播放状态，并同步更新按钮 aria-label 与完播状态", async () => {
    renderVideoViewer();
    const dialog = await screen.findByRole("dialog");
    const video = await waitFor(() => {
      const el = dialog.querySelector("video");
      expect(el).not.toBeNull();
      return el;
    });
    const media = attachMediaHarness(video, { duration: 125 });
    await fireEvent.loadedMetadata(video);

    const playBtn = within(dialog).getByRole("button", { name: "播放" });
    await fireEvent.click(playBtn);
    expect(media.playSpy).toHaveBeenCalledTimes(1);
    expect(within(dialog).getByRole("button", { name: "暂停" })).toBe(playBtn);

    // 再次点击按钮暂停
    await fireEvent.click(playBtn);
    expect(media.pauseSpy).toHaveBeenCalledTimes(1);
    expect(within(dialog).getByRole("button", { name: "播放" })).toBe(playBtn);

    // 点击视频画面直接播放，完播后恢复为「播放」且再次播放归零 currentTime
    await fireEvent.click(video);
    expect(media.playSpy).toHaveBeenCalledTimes(2);
    expect(playBtn.getAttribute("aria-label")).toBe("暂停");

    media.finish();
    await waitFor(() => expect(playBtn.getAttribute("aria-label")).toBe("播放"));
    expect(within(dialog).getByTestId("video-time-display").textContent.trim()).toBe("2:05 / 2:05");

    await fireEvent.click(playBtn);
    expect(video.currentTime).toBe(0);
    expect(media.playSpy).toHaveBeenCalledTimes(3);
  });

  // 反证：若进度条拖动未回写 <video>.currentTime、或当前/总时长显示未随 timeupdate / seek 更新 ⇒ 本条红。
  it("拖动进度条正确 seek 到目标秒数，并实时更新当前/总时长显示", async () => {
    renderVideoViewer();
    const dialog = await screen.findByRole("dialog");
    const video = await waitFor(() => {
      const el = dialog.querySelector("video");
      expect(el).not.toBeNull();
      return el;
    });
    const media = attachMediaHarness(video, { duration: 125 });

    // 元数据尚未到达前，已用 item.duration_ms 预填总时长 2:05
    expect(within(dialog).getByTestId("video-time-display").textContent.trim()).toBe("0:00 / 2:05");

    await fireEvent.loadedMetadata(video);
    const seekSlider = within(dialog).getByRole("slider", { name: "播放进度" });
    expect(seekSlider.disabled).toBe(false);

    // 播放推进 45 秒
    media.setTime(45);
    await waitFor(() => {
      expect(within(dialog).getByTestId("video-time-display").textContent.trim()).toBe("0:45 / 2:05");
    });

    // 用户拖动进度条到 90 秒（1:30）
    await fireEvent.input(seekSlider, { target: { value: "90" } });
    expect(video.currentTime).toBe(90);
    expect(within(dialog).getByTestId("video-time-display").textContent.trim()).toBe("1:30 / 2:05");
    expect(seekSlider.getAttribute("aria-valuetext")).toBe("1:30 / 2:05");
  });

  // 反证：若静音切换不更新 video.muted 与 aria-label，或拖动音量滑块未联动取消静音/静音与音量记忆 ⇒ 本条红。
  it("静音按钮与音量滑块联动更新 video.muted / video.volume 与按钮无障碍名称", async () => {
    renderVideoViewer();
    const dialog = await screen.findByRole("dialog");
    const video = await waitFor(() => {
      const el = dialog.querySelector("video");
      expect(el).not.toBeNull();
      return el;
    });
    attachMediaHarness(video, { duration: 60 });

    // 初始保持默认静音（与原 <video muted> 一致），按钮提供「取消静音」
    const muteBtn = within(dialog).getByRole("button", { name: "取消静音" });
    const volumeSlider = within(dialog).getByRole("slider", { name: "音量" });
    expect(video.muted).toBe(true);
    expect(volumeSlider.getAttribute("aria-valuetext")).toBe("0%");

    // 点击取消静音 → 恢复满音量，按钮切换为「静音」
    await fireEvent.click(muteBtn);
    expect(video.muted).toBe(false);
    expect(video.volume).toBe(1);
    expect(muteBtn.getAttribute("aria-label")).toBe("静音");
    expect(volumeSlider.getAttribute("aria-valuetext")).toBe("100%");

    // 拖动音量滑块到 0.4 → 更新音量
    await fireEvent.input(volumeSlider, { target: { value: "0.4" } });
    expect(video.volume).toBe(0.4);
    expect(video.muted).toBe(false);
    expect(volumeSlider.getAttribute("aria-valuetext")).toBe("40%");

    // 拖动音量到 0 → 自动静音，再次点「取消静音」恢复上次非零音量 0.4
    await fireEvent.input(volumeSlider, { target: { value: "0" } });
    expect(video.muted).toBe(true);
    expect(muteBtn.getAttribute("aria-label")).toBe("取消静音");

    await fireEvent.click(muteBtn);
    expect(video.muted).toBe(false);
    expect(video.volume).toBe(0.4);
    expect(muteBtn.getAttribute("aria-label")).toBe("静音");
    expect(volumeSlider.getAttribute("aria-valuetext")).toBe("40%");
  });

  // 反证：若 Space 无法播放/暂停、或在按钮上误拦截 Space、或进度条上按左右键误翻页、或 Esc 无法退出 ⇒ 本条红。
  it("键盘操作友好：Space 播控不劫持按钮、滑块左右键不翻页、舞台左右键翻页与 Esc 退出无冲突", async () => {
    const { onClose, onSelectItem } = renderVideoViewer();
    const dialog = await screen.findByRole("dialog");
    const video = await waitFor(() => {
      const el = dialog.querySelector("video");
      expect(el).not.toBeNull();
      return el;
    });
    const media = attachMediaHarness(video, { duration: 125 });
    await fireEvent.loadedMetadata(video);

    // 打开视频后焦点落在播放按钮上，避免误按 Space 直接关掉查看器
    const playBtn = within(dialog).getByTestId("video-play-toggle");
    await waitFor(() => expect(document.activeElement).toBe(playBtn));

    // 在舞台 / 进度条上按 Space 可切换播放/暂停（长按 repeat 不抖动）
    const stage = within(dialog).getByTestId("photo-viewer-stage");
    await fireEvent.keyDown(stage, { key: " " });
    expect(media.playSpy).toHaveBeenCalledTimes(1);
    await fireEvent.keyDown(stage, { key: " ", repeat: true });
    expect(media.pauseSpy).toHaveBeenCalledTimes(0);

    const seekSlider = within(dialog).getByTestId("video-seek-slider");
    await fireEvent.keyDown(seekSlider, { key: " " });
    expect(media.pauseSpy).toHaveBeenCalledTimes(1);

    // 在静音按钮上按 Space 不被全局播控劫持
    const muteBtn = within(dialog).getByTestId("video-mute-toggle");
    await fireEvent.keyDown(muteBtn, { key: " " });
    expect(media.playSpy).toHaveBeenCalledTimes(1);

    // 焦点在进度条滑块时按 ArrowRight 仅调进度，不触发翻页
    await fireEvent.keyDown(seekSlider, { key: "ArrowRight" });
    expect(onSelectItem).not.toHaveBeenCalled();

    // 焦点在舞台/查看器时按 ArrowRight 正常切到下一项
    await fireEvent.keyDown(stage, { key: "ArrowRight" });
    expect(onSelectItem).toHaveBeenCalledWith(PHOTO_ITEM);

    // 打开 [···] 菜单时按 Space 不触发播放，按 Esc 仅关菜单不关查看器
    const moreBtn = within(dialog).getByTestId("photo-viewer-more");
    await fireEvent.pointerDown(moreBtn, { button: 0, ctrlKey: false });
    expect(await within(dialog).findByRole("menuitem", { name: "查看详情" })).toBeTruthy();
    await fireEvent.keyDown(window, { key: " " });
    expect(media.playSpy).toHaveBeenCalledTimes(1);

    await fireEvent.keyDown(document.activeElement ?? document.body, { key: "Escape" });
    await waitFor(() => expect(within(dialog).queryByRole("menuitem", { name: "查看详情" })).toBeNull());
    expect(onClose).not.toHaveBeenCalled();

    // 菜单关闭后再按 Esc 正常退出查看器
    await fireEvent.keyDown(window, { key: "Escape" });
    expect(onClose).toHaveBeenCalledTimes(1);
  });

  // 反证：若英文模式下播控条任一按钮/滑块缺失英文 aria-label 或泄露中文，或 axe 扫描出现无障碍违规 ⇒ 本条红。
  it("英文文案齐全无中文泄露，且全屏视频查看器与轻量播控条通过 axe 无障碍扫描零 violation", async () => {
    setLocale("en");
    document.documentElement.lang = "en";
    renderVideoViewer();
    const dialog = await screen.findByRole("dialog");
    const video = await waitFor(() => {
      const el = dialog.querySelector("video");
      expect(el).not.toBeNull();
      return el;
    });
    attachMediaHarness(video, { duration: 75 });
    await fireEvent.loadedMetadata(video);

    const bar = within(dialog).getByRole("group", { name: "Video playback controls" });
    expect(within(bar).getByRole("button", { name: "Play" })).toBeTruthy();
    expect(within(bar).getByRole("slider", { name: "Playback progress" })).toBeTruthy();
    expect(within(bar).getByRole("button", { name: "Unmute" })).toBeTruthy();
    expect(within(bar).getByRole("slider", { name: "Volume" })).toBeTruthy();
    expect(bar.textContent).not.toMatch(/[\u4e00-\u9fff]/);

    // 点击切换英文文案
    await fireEvent.click(within(bar).getByRole("button", { name: "Play" }));
    expect(within(bar).getByRole("button", { name: "Pause" })).toBeTruthy();
    await fireEvent.click(within(bar).getByRole("button", { name: "Unmute" }));
    expect(within(bar).getByRole("button", { name: "Mute" })).toBeTruthy();

    const results = await axe.run(dialog, {
      runOnly: {
        type: "tag",
        values: ["wcag2a", "wcag2aa", "wcag21aa", "wcag22aa", "best-practice"],
      },
      rules: { "color-contrast": { enabled: false } },
    });
    expect(results.violations.map((v) => `${v.id}: ${v.help}`)).toEqual([]);
  });
});
