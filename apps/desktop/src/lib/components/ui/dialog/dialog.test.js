// @vitest-environment jsdom
// WAI-ARIA 模态对话框焦点管理、Tab 循环、背景 inert 及多弹窗叠层交接测试。
import { cleanup, render } from "@testing-library/svelte";
import { createRawSnippet } from "svelte";
import { afterEach, describe, expect, it, vi } from "vitest";
import Dialog, { FOCUSABLE } from "./dialog.svelte";
import StackFixture from "./stack.fixture.svelte";

const body = (html) => createRawSnippet(() => ({ render: () => `<div>${html}</div>` }));
const tab = (shiftKey = false) =>
  document.dispatchEvent(new KeyboardEvent("keydown", { key: "Tab", shiftKey, bubbles: true, cancelable: true }));
// svelte:window 的 onkeydown 挂在 window 上；document 上冒泡的事件会到达 window。

afterEach(() => {
  cleanup();
  document.body.innerHTML = "";
});

function opener() {
  const b = document.createElement("button");
  b.textContent = "打开";
  document.body.appendChild(b);
  b.focus();
  return b;
}

describe("dialog 焦点管理", () => {
  it("打开时焦点进第一个可聚焦元素；没有就聚焦面板", async () => {
    opener();
    const { unmount } = render(Dialog, {
      open: true,
      children: body('<button id="a">甲</button><button id="b">乙</button>'),
    });
    await Promise.resolve();
    expect(document.activeElement?.id).toBe("a");
    unmount();

    opener();
    render(Dialog, { open: true, children: body("<p>只有文字</p>") });
    await Promise.resolve();
    expect(document.activeElement?.getAttribute("role")).toBe("dialog");
    expect(document.activeElement?.getAttribute("tabindex")).toBe("-1");
  });

  it("Tab / Shift+Tab 在弹窗内循环", async () => {
    opener();
    render(Dialog, {
      open: true,
      children: body('<button id="a">甲</button><button id="b">乙</button>'),
    });
    await Promise.resolve();
    const a = document.getElementById("a");
    const b = document.getElementById("b");
    b.focus();
    tab();
    expect(document.activeElement).toBe(a);
    tab(true);
    expect(document.activeElement).toBe(b);
  });

  // jsdom 不认 video/audio 为可聚焦元素，直接断言 FOCUSABLE 选择器命中与 tabindex="-1" 排除。
  it("焦点序列含 video/audio[controls]、contenteditable、iframe；仍排除 tabindex=-1", async () => {
    opener();
    render(Dialog, {
      open: true,
      children: body(
        '<button id="a">甲</button><video id="v" controls></video><audio id="au" controls></audio>' +
          '<div id="ce" contenteditable="true">可编辑</div><div id="ce-bare" contenteditable>裸写</div>' +
          '<iframe id="fr" title="内嵌"></iframe><div id="neg" tabindex="-1">不参与</div>' +
          '<div id="neg-ce" contenteditable tabindex="-1">不参与</div>' +
          '<video id="neg-v" controls tabindex="-1"></video>',
      ),
    });
    await Promise.resolve();
    const panel = document.querySelector('[role="dialog"]');
    expect(Array.from(panel.querySelectorAll(FOCUSABLE)).map((el) => el.id)).toEqual([
      "a",
      "v",
      "au",
      "ce",
      "ce-bare",
      "fr",
    ]);
  });

  // jsdom 不执行 inert，直接把焦点移到面板外以验证 Tab / Shift+Tab 拉回逻辑。
  it("焦点在面板外时，Tab / Shift+Tab 把它拉回面板", async () => {
    const o = opener();
    render(Dialog, {
      open: true,
      children: body('<button id="a">甲</button><button id="b">乙</button>'),
    });
    await Promise.resolve();
    const a = document.getElementById("a");
    const b = document.getElementById("b");
    const panel = document.querySelector('[role="dialog"]');

    o.focus();
    expect(document.activeElement).toBe(o);
    tab();
    expect(document.activeElement).toBe(a);

    o.focus();
    expect(document.activeElement).toBe(o);
    tab(true);
    expect(document.activeElement).toBe(b);

    panel.focus();
    expect(document.activeElement).toBe(panel);
    tab();
    expect(document.activeElement).toBe(a);
  });

  it("打开时背景被 inert，关闭后解除；弹窗自身不 inert", async () => {
    const o = opener();
    const { rerender } = render(Dialog, {
      open: true,
      children: body('<button id="a">甲</button>'),
    });
    await Promise.resolve();
    expect(o.getAttribute("inert")).toBe("");
    const panel = document.querySelector('[role="dialog"]');
    expect(panel.getAttribute("inert")).toBe(null);
    expect(document.getElementById("a").closest('[role="dialog"]')).toBe(panel);
    expect(document.getElementById("a").closest("[inert]")).toBe(null);
    await rerender({ open: false });
    expect(o.getAttribute("inert")).toBe(null);
  });

  it("没有 onClose 的弹窗：Esc 不关闭，焦点留在弹窗内", async () => {
    opener();
    render(Dialog, {
      open: true,
      children: body('<button id="a">甲</button><button id="b">乙</button>'),
    });
    await Promise.resolve();
    document.dispatchEvent(
      new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }),
    );
    await Promise.resolve();
    expect(document.querySelector('[role="dialog"]')).toBeTruthy();
    expect(["a", "b"]).toContain(document.activeElement?.id);
  });

  it("传了 onClose 的弹窗：Esc 触发关闭", async () => {
    opener();
    const onClose = vi.fn();
    render(Dialog, {
      open: true,
      onClose,
      children: body('<button id="a">甲</button>'),
    });
    await Promise.resolve();
    document.dispatchEvent(
      new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }),
    );
    await Promise.resolve();
    expect(onClose).toHaveBeenCalledTimes(1);
  });

  it("关闭后焦点回到打开前的元素；元素已移除时回 main 兜底，不落 body", async () => {
    const o = opener();
    const { rerender } = render(Dialog, { open: true, children: body('<button id="a">甲</button>') });
    await Promise.resolve();
    expect(document.activeElement?.id).toBe("a");
    await rerender({ open: false });
    expect(document.activeElement).toBe(o);

    const main = document.createElement("main");
    main.setAttribute("tabindex", "-1");
    document.body.appendChild(main);
    const o2 = opener();
    const r2 = render(Dialog, { open: true, children: body('<button id="c">丙</button>') });
    await Promise.resolve();
    o2.remove();
    await r2.rerender({ open: false });
    expect(document.activeElement).toBe(main);
  });

  // 夹具模板序照 App.svelte（确认弹窗在前、查看器在后），验证先关的查看器不会摘掉背景 inert。
  it("两个弹窗同一轮更新交接：焦点留在新弹窗内，背景仍带 inert", async () => {
    const o = opener();
    const { rerender } = render(StackFixture, { viewerOpen: true, confirmOpen: false });
    await Promise.resolve();
    expect(document.activeElement?.id).toBe("in-viewer");
    expect(o.getAttribute("inert")).toBe("");
    await rerender({ viewerOpen: false, confirmOpen: true });
    expect(document.activeElement?.id).toBe("in-confirm");
    expect(o.getAttribute("inert")).toBe("");
    expect(document.activeElement).not.toBe(o);
  });

  it("触发元素被禁用（仍在 DOM）时关闭弹窗，焦点回 main 兜底", async () => {
    const main = document.createElement("main");
    main.setAttribute("tabindex", "-1");
    document.body.appendChild(main);
    const o = opener();
    const { rerender } = render(Dialog, { open: true, children: body('<button id="a">甲</button>') });
    await Promise.resolve();
    expect(document.activeElement?.id).toBe("a");
    o.disabled = true;
    await rerender({ open: false });
    expect(document.activeElement).toBe(main);
  });

  it("双弹窗叠层时按 Esc 仅关闭栈顶弹窗，底层弹窗保持打开", async () => {
    opener();
    const closeBottom = vi.fn();
    const closeTop = vi.fn();
    render(Dialog, {
      open: true,
      fullscreen: true,
      onClose: closeBottom,
      children: body('<button id="bottom-btn">底层</button>'),
    });
    await Promise.resolve();
    const bottomPanel = document.querySelector('[role="dialog"]');
    expect(bottomPanel.className).toContain("bg-surface-dark");
    expect(bottomPanel.className).not.toContain("bg-paper");

    render(Dialog, {
      open: true,
      onClose: closeTop,
      children: body('<button id="top-btn">顶层</button>'),
    });
    await Promise.resolve();

    document.dispatchEvent(
      new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }),
    );
    await Promise.resolve();
    expect(closeTop).toHaveBeenCalledTimes(1);
    expect(closeBottom).not.toHaveBeenCalled();
  });
});
