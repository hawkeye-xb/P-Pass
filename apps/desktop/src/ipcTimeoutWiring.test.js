// 验证 ipc timeout 走既有 service-state 通道，不在 refresh() 误判失联或新开提示分支。
// 注：不剥块注释，避免破坏 App.svelte <style> 段解析。
import { describe, expect, it } from "vitest";
import { readFileSync } from "node:fs";

// CRLF 归一成 LF，保证正则在 Windows 检出下稳定工作。
const app = readFileSync(new URL("./App.svelte", import.meta.url), "utf8").replace(
  /\r\n/g,
  "\n",
);

describe("NET-11 ipc timeout 呈现接线", () => {
  const refreshBody = app.match(/async function refresh\(\) \{[\s\S]*?\n  \}\n/)?.[0] ?? "";

  it("refresh 的失败路径不再自己判失联（状态归 Rust 的 service-state）", () => {
    // 数据刷新失败只清 status；服务状态由 Rust 事件流拥有。旧实现里
    // `online = false` 会把一次超时/一次 devices.list 失败变成「服务没运行」。
    expect(refreshBody).not.toMatch(/\bonline\s*=\s*false/);
    expect(refreshBody).not.toMatch(/\bserviceState\s*=/);
    expect(app).toContain('listen("service-state"');
  });

  it("不新开 timeout 专属提示渠道（前端不特判 ipc timeout）", () => {
    // 全文件不许出现对 "ipc timeout" 的字符串特判——超时就是失联，走同一条路。
    expect(app).not.toContain("ipc timeout");
  });
});
