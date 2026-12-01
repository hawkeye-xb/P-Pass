// Button 组件 variant/size 视觉契约测试。
import { describe, expect, it } from "vitest";
import { buttonVariants } from "./button.svelte";

// 按空白分词匹配，避免 "h-11" 被 "min-h-11" 子串误命中。
function tokens(classString) {
  return new Set(classString.split(/\s+/).filter(Boolean));
}

describe("Button 组件合同", () => {
  it("primary（默认）：44px 高，ink 底纸字——tokens.json tap-min 达标", () => {
    const cls = tokens(buttonVariants({ variant: "primary", size: "default" }));
    expect(cls.has("h-11")).toBe(true);
    expect(cls.has("bg-primary")).toBe(true);
    expect(cls.has("text-primary-foreground")).toBe(true);
    expect(cls.has("text-[15px]")).toBe(true);
  });

  it("secondary：透明底 + 1.5px 描边", () => {
    const cls = tokens(buttonVariants({ variant: "secondary", size: "default" }));
    expect(cls.has("h-11")).toBe(true);
    expect(cls.has("border-[1.5px]")).toBe(true);
    expect(cls.has("border-border-strong")).toBe(true);
    expect(cls.has("bg-transparent")).toBe(true);
  });

  it("danger：纸底红字红边——不是 shadcn 默认的红底红字", () => {
    const cls = tokens(buttonVariants({ variant: "danger", size: "default" }));
    expect(cls.has("bg-paper")).toBe(true);
    expect(cls.has("text-act")).toBe(true);
    expect(cls.has("bg-destructive/10")).toBe(false);
  });

  it("link：紧凑文字链接，不吃 44px 高度下限（本身就是文档化例外）", () => {
    const cls = tokens(buttonVariants({ variant: "link", size: "default" }));
    expect(cls.has("h-auto")).toBe(true);
    expect(cls.has("h-11")).toBe(false);
  });

  it("link：默认带克制下划线、居中灰墨色且悬停加黑下划线，不再提供安全绿 tone", () => {
    const cls = tokens(buttonVariants({ variant: "link", size: "default" }));
    expect(cls.has("underline")).toBe(true);
    expect(cls.has("decoration-border-strong")).toBe(true);
    expect(cls.has("text-ink-60")).toBe(true);
    expect(cls.has("text-safe")).toBe(false);
  });

  it("size=compact 是显式例外，且不覆盖 link 自己的紧凑高度", () => {
    const compactPrimary = tokens(buttonVariants({ variant: "primary", size: "compact" }));
    expect(compactPrimary.has("h-10")).toBe(true);
    expect(compactPrimary.has("h-11")).toBe(false);
  });

  it("ghost：无边框透明底、44px 高、悬停浅亚麻底", () => {
    const cls = tokens(buttonVariants({ variant: "ghost", size: "default" }));
    expect(cls.has("h-11")).toBe(true);
    expect(cls.has("border-none")).toBe(true);
    expect(cls.has("bg-transparent")).toBe(true);
    expect(cls.has("hover:bg-linen")).toBe(true);
  });

  it("size=icon：44x44 方形等高图标按钮（与 primary/secondary/Select 齐平）", () => {
    const cls = tokens(buttonVariants({ variant: "ghost", size: "icon" }));
    expect(cls.has("h-11")).toBe(true);
    expect(cls.has("w-11")).toBe(true);
    expect(cls.has("p-0")).toBe(true);
  });

  it("默认 variant 是 primary，不是 shadcn 原装的 default", () => {
    const cls = tokens(buttonVariants({}));
    expect(cls.has("bg-primary")).toBe(true);
    expect(cls.has("h-11")).toBe(true);
  });
});
