// macOS Overlay 标题栏：仅给专用透明命中区打 data-tauri-drag-region，避免影响导航与表单交互。
import { loadPlatformUx, usesOverlayTitlebar } from "./platformUx.js";

const DRAG_SELECTOR = ".titlebar-drag-region";

function tagDragRegions(root) {
  for (const el of root.querySelectorAll(DRAG_SELECTOR)) {
    if (!el.hasAttribute("data-tauri-drag-region")) {
      el.setAttribute("data-tauri-drag-region", "");
    }
  }
}

export async function setupTitlebarDragRegions(uxPromise = loadPlatformUx()) {
  let ux;
  try {
    ux = await uxPromise;
  } catch (e) {
    // platform_ux 不可用时退回系统标题栏，避免阻塞界面启动。
    console.warn("[titlebar] platform_ux unavailable:", e);
    return;
  }
  const appEl = document.getElementById("app");
  if (!appEl) return;
  if (!usesOverlayTitlebar(ux)) return;
  appEl.classList.add("macos-overlay-titlebar");
  tagDragRegions(appEl);
  new MutationObserver(() => tagDragRegions(appEl)).observe(appEl, {
    childList: true,
    subtree: true,
  });
}
