// @vitest-environment jsdom
// #2182 新增标准件（Select / DropdownMenu / Checkbox）与 Input 高度/导出契约测试。
import { render, screen } from "@testing-library/svelte";
import { describe, expect, it } from "vitest";
import { Checkbox } from "./checkbox/index.js";
import * as DropdownMenu from "./dropdown-menu/index.js";
import { Input } from "./input/index.js";
import * as Select from "./select/index.js";

describe("#2182 shadcn-svelte 标准件与统一控件高度", () => {
  it("Checkbox 可渲染并支持 checked 状态与克制 2px 焦点环", () => {
    render(Checkbox, { checked: true, "aria-label": "选择照片" });
    const box = screen.getByRole("checkbox", { name: "选择照片" });
    expect(box.getAttribute("aria-checked")).toBe("true");
    const cls = new Set(box.className.split(/\s+/));
    expect(cls.has("focus-visible:ring-2")).toBe(true);
    expect(cls.has("focus-visible:ring-ring")).toBe(true);
  });

  it("Input 默认高度为 h-11（44px）与 Button/Select 齐平且带 2px 焦点环", () => {
    render(Input, { "aria-label": "相册名", value: "家人的夏天" });
    const input = screen.getByRole("textbox", { name: "相册名" });
    const cls = new Set(input.className.split(/\s+/));
    expect(cls.has("h-11")).toBe(true);
    expect(cls.has("min-h-11")).toBe(true);
    expect(cls.has("focus-visible:ring-2")).toBe(true);
    expect(cls.has("focus-visible:ring-ring")).toBe(true);
  });

  it("DropdownMenu 与 Select 完整导出根/触发器/内容/选项/分隔线", () => {
    expect(DropdownMenu.Root).toBeTruthy();
    expect(DropdownMenu.Trigger).toBeTruthy();
    expect(DropdownMenu.Content).toBeTruthy();
    expect(DropdownMenu.Item).toBeTruthy();
    expect(DropdownMenu.Separator).toBeTruthy();

    expect(Select.Root).toBeTruthy();
    expect(Select.Trigger).toBeTruthy();
    expect(Select.Content).toBeTruthy();
    expect(Select.Item).toBeTruthy();
  });
});
