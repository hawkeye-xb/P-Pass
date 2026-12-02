// 桌面大图查看器缩放与键盘导航控制器（基于开源 @panzoom/panzoom）。
// 零遥测、无外网请求；将 Panzoom DOM 生命周期与缩放倍率状态解耦以便单测。

import Panzoom from "@panzoom/panzoom";

export const VIEWER_MIN_SCALE = 1;
export const VIEWER_MAX_SCALE = 5;
export const VIEWER_ZOOM_STEP = 0.5;
export const VIEWER_DOUBLE_CLICK_SCALE = 2.5;

/**
 * 在大图 `<img>` 上挂载 Panzoom 实例，支持滚轮缩放、拖拽平移、双击切换缩放与按钮缩放/重置。
 *
 * @param {HTMLElement} imgEl
 * @param {{
 *   viewportEl?: HTMLElement | null,
 *   onScaleChange?: (scale: number) => void,
 *   createPanzoom?: typeof Panzoom,
 * }} [options]
 */
export function createViewerZoom(imgEl, options = {}) {
  const { viewportEl = imgEl?.parentElement ?? null, onScaleChange, createPanzoom = Panzoom } = options;
  let scale = VIEWER_MIN_SCALE;

  let panzoom = null;
  try {
    panzoom = createPanzoom(imgEl, {
      minScale: VIEWER_MIN_SCALE,
      maxScale: VIEWER_MAX_SCALE,
      step: VIEWER_ZOOM_STEP,
      cursor: "grab",
      disablePan: false,
    });
  } catch {
    // 兼容无 CSSMatrix / 无完整布局环境的 jsdom，退化为本地缩放状态以不阻塞渲染与切图。
    panzoom = null;
  }

  function emitScale(next) {
    const clamped = Math.max(VIEWER_MIN_SCALE, Math.min(VIEWER_MAX_SCALE, Number(next) || VIEWER_MIN_SCALE));
    scale = Math.round(clamped * 100) / 100;
    onScaleChange?.(scale);
  }

  function handleChange(event) {
    const next = event?.detail?.scale ?? panzoom?.getScale?.() ?? VIEWER_MIN_SCALE;
    emitScale(next);
  }

  function handleWheel(event) {
    event.preventDefault();
    if (panzoom) {
      panzoom.zoomWithWheel(event);
    } else if (event.deltaY < 0) {
      zoomIn();
    } else if (event.deltaY > 0) {
      zoomOut();
    }
  }

  function toggleDoubleClick(event) {
    event?.preventDefault?.();
    if (scale > VIEWER_MIN_SCALE + 0.01) {
      reset();
    } else {
      panzoom?.zoom(VIEWER_DOUBLE_CLICK_SCALE, { animate: true });
      emitScale(panzoom?.getScale?.() ?? VIEWER_DOUBLE_CLICK_SCALE);
    }
  }

  function zoomIn() {
    panzoom?.zoomIn({ animate: true });
    emitScale(panzoom?.getScale?.() ?? Math.min(VIEWER_MAX_SCALE, scale + VIEWER_ZOOM_STEP));
  }

  function zoomOut() {
    const next = Math.max(VIEWER_MIN_SCALE, scale - VIEWER_ZOOM_STEP);
    if (next <= VIEWER_MIN_SCALE + 0.01) {
      reset();
      return;
    }
    panzoom?.zoomOut({ animate: true });
    emitScale(panzoom?.getScale?.() ?? next);
  }

  function reset() {
    panzoom?.reset({ animate: true });
    emitScale(VIEWER_MIN_SCALE);
  }

  imgEl.addEventListener("panzoomchange", handleChange);
  imgEl.addEventListener("dblclick", toggleDoubleClick);
  viewportEl?.addEventListener("wheel", handleWheel, { passive: false });
  emitScale(VIEWER_MIN_SCALE);

  return {
    getScale: () => scale,
    zoomIn,
    zoomOut,
    reset,
    toggleDoubleClick,
    dispose() {
      imgEl.removeEventListener("panzoomchange", handleChange);
      imgEl.removeEventListener("dblclick", toggleDoubleClick);
      viewportEl?.removeEventListener("wheel", handleWheel);
      panzoom?.destroy?.();
    },
  };
}

/**
 * 判断键盘事件是否应被大图查看器拦截（忽略输入框/文本域/select 内的按键；
 * 空格键用于视频播放/暂停，仅在非按钮/菜单/文本输入焦点上触发，避免劫持原生控件激活）。
 *
 * @param {KeyboardEvent} event
 * @returns {"prev" | "next" | "zoom-in" | "zoom-out" | "reset" | "toggle-play" | null}
 */
export function viewerShortcutAction(event) {
  if (!event || event.altKey || event.ctrlKey || event.metaKey) return null;
  const target = event.target;
  const tag = target?.tagName?.toUpperCase?.();
  const isRangeInput = tag === "INPUT" && target?.type?.toLowerCase?.() === "range";
  if (event.key === " " || event.code === "Space") {
    if (
      tag === "BUTTON" ||
      tag === "A" ||
      tag === "TEXTAREA" ||
      tag === "SELECT" ||
      (tag === "INPUT" && !isRangeInput) ||
      target?.isContentEditable ||
      target?.closest?.('button, a[href], [role="button"], [role="menuitem"], [role="option"]')
    ) {
      return null;
    }
    return "toggle-play";
  }
  if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || target?.isContentEditable) {
    return null;
  }
  switch (event.key) {
    case "ArrowLeft":
      return "prev";
    case "ArrowRight":
      return "next";
    case "+":
    case "=":
      return "zoom-in";
    case "-":
    case "_":
      return "zoom-out";
    case "0":
      return "reset";
    default:
      return null;
  }
}
