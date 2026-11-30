// 透明 Overlay 拖拽命中区测试（仅限两个 32px 空 hit area）。
import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

// CRLF 归一成 LF，确保 Windows 检出下换行断言一致。
function read(url) {
  return readFileSync(url, "utf8").replace(/\r\n/g, "\n");
}

const app = read(new URL("./App.svelte", import.meta.url));
const css = read(new URL("./app.css", import.meta.url));
const titlebar = read(new URL("./titlebar.js", import.meta.url));

function expectBand(name) {
  expect(app).toContain(
    `<div class="titlebar-drag-region ${name}" aria-hidden="true"></div>`,
  );
}

describe("DESK-14 透明 Overlay 拖拽命中区", () => {
  it("主界面与首启向导各有一个空的专用 hit area", () => {
    expectBand("shell-titlebar-drag-region");
    expectBand("wizard-titlebar-drag-region");
  });

  it("仅给专用元素动态标记，不能再给 sidebar 或 wizard 容器打标", () => {
    expect(titlebar).toContain('const DRAG_SELECTOR = ".titlebar-drag-region"');
    expect(titlebar).toContain('el.setAttribute("data-tauri-drag-region", "")');
    expect(titlebar).not.toContain('".sidebar"');
    expect(titlebar).not.toContain('".wizard-shell"');
  });

  it("命中区仅在 macOS Overlay 可见，绝对定位且不改变视觉或文档流", () => {
    expect(css).toContain(".titlebar-drag-region {\n  display: none;");
    expect(css).toContain("#app.macos-overlay-titlebar .titlebar-drag-region {");
    expect(css).toContain("height: 32px;");
    expect(css).toContain("position: absolute;");
    expect(css).toContain("background: transparent;");
  });

  // DESK-69 (#997) / #1043：平台门的判据在 platformUx.test.js（usesOverlayTitlebar），
  // 能力来自 Rust 侧 platform_ux；这里只锁住 titlebar.js 问的是它、而不是
  // UserAgent 或平台名。
  it("平台门问 platformUx 的能力，不嗅探 UserAgent", () => {
    expect(titlebar).toContain("usesOverlayTitlebar(ux)");
    expect(titlebar).toContain("loadPlatformUx()");
    expect(titlebar).not.toContain("userAgent");
    expect(titlebar).not.toContain("currentPlatform");
  });
});
