// @vitest-environment jsdom
import { describe, expect, it, vi } from "vitest";
import {
  createViewerZoom,
  VIEWER_DOUBLE_CLICK_SCALE,
  VIEWER_MIN_SCALE,
  viewerShortcutAction,
} from "./viewerZoom.js";

function makeFakePanzoom(el) {
  let scale = 1;
  const api = {
    getScale: () => scale,
    zoom: vi.fn((next) => {
      scale = next;
      el.dispatchEvent(new CustomEvent("panzoomchange", { detail: { scale } }));
    }),
    zoomIn: vi.fn(() => {
      scale = Math.min(5, scale + 0.5);
      el.dispatchEvent(new CustomEvent("panzoomchange", { detail: { scale } }));
    }),
    zoomOut: vi.fn(() => {
      scale = Math.max(1, scale - 0.5);
      el.dispatchEvent(new CustomEvent("panzoomchange", { detail: { scale } }));
    }),
    reset: vi.fn(() => {
      scale = 1;
      el.dispatchEvent(new CustomEvent("panzoomchange", { detail: { scale } }));
    }),
    zoomWithWheel: vi.fn(() => {
      scale = Math.min(5, scale + 0.5);
      el.dispatchEvent(new CustomEvent("panzoomchange", { detail: { scale } }));
    }),
    destroy: vi.fn(),
  };
  return api;
}

describe("createViewerZoom", () => {
  it("支持按钮缩放、滚轮缩放、双击切换缩放与重置，并在 dispose 时注销监听", () => {
    const viewport = document.createElement("div");
    const img = document.createElement("img");
    viewport.appendChild(img);

    let fake;
    let passedOpts;
    const scales = [];
    const ctrl = createViewerZoom(img, {
      viewportEl: viewport,
      onScaleChange: (s) => scales.push(s),
      createPanzoom: (target, opts) => {
        passedOpts = opts;
        fake = makeFakePanzoom(target);
        return fake;
      },
    });

    expect(passedOpts?.contain).toBeUndefined();
    expect(passedOpts?.minScale).toBe(VIEWER_MIN_SCALE);
    expect(ctrl.getScale()).toBe(VIEWER_MIN_SCALE);

    ctrl.zoomIn();
    expect(ctrl.getScale()).toBe(1.5);
    expect(fake.zoomIn).toHaveBeenCalledTimes(1);

    ctrl.zoomOut();
    expect(ctrl.getScale()).toBe(1);
    expect(fake.reset).toHaveBeenCalledTimes(1);

    // 滚轮缩放触发 zoomWithWheel 并阻止默认滚动
    const wheel = new WheelEvent("wheel", { deltaY: -120, cancelable: true });
    viewport.dispatchEvent(wheel);
    expect(wheel.defaultPrevented).toBe(true);
    expect(fake.zoomWithWheel).toHaveBeenCalledTimes(1);
    expect(ctrl.getScale()).toBe(1.5);

    // 双击已放大图片时重置回 1x，再次双击放大到默认倍率
    img.dispatchEvent(new MouseEvent("dblclick", { cancelable: true }));
    expect(ctrl.getScale()).toBe(1);
    img.dispatchEvent(new MouseEvent("dblclick", { cancelable: true }));
    expect(ctrl.getScale()).toBe(VIEWER_DOUBLE_CLICK_SCALE);

    ctrl.dispose();
    expect(fake.destroy).toHaveBeenCalledTimes(1);
    expect(scales[0]).toBe(1);
  });
});

describe("viewerShortcutAction", () => {
  it("映射左右切图与缩放快捷键，忽略输入框与修饰键", () => {
    expect(viewerShortcutAction({ key: "ArrowLeft", target: document.body })).toBe("prev");
    expect(viewerShortcutAction({ key: "ArrowRight", target: document.body })).toBe("next");
    expect(viewerShortcutAction({ key: "+", target: document.body })).toBe("zoom-in");
    expect(viewerShortcutAction({ key: "=", target: document.body })).toBe("zoom-in");
    expect(viewerShortcutAction({ key: "-", target: document.body })).toBe("zoom-out");
    expect(viewerShortcutAction({ key: "0", target: document.body })).toBe("reset");

    const input = document.createElement("input");
    expect(viewerShortcutAction({ key: "ArrowRight", target: input })).toBeNull();
    expect(viewerShortcutAction({ key: "ArrowRight", ctrlKey: true, target: document.body })).toBeNull();
  });
});
