// 回归锁：活动流的 #each key 必须是审计主键 e.id（同毫秒多条事件用 ts+kind 会撞键）。
import { describe, expect, it } from "vitest";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const src = readFileSync(
  join(dirname(fileURLToPath(import.meta.url)), "App.svelte"),
  "utf8",
);

/** 夹出所有 keyed `#each` 的 key 表达式。 */
function eachKeys(s) {
  return [...s.matchAll(/\{#each\s+([^}]*?)\s+as\s+([^(}]*?)\(([^)]*)\)\}/g)].map(
    (m) => ({ list: m[1].trim(), key: m[3].trim() }),
  );
}

describe("活动流的 each key", () => {
  it("锚点还在——App.svelte 里确实有遍历 visibleAudit 的 keyed each", () => {
    const audit = eachKeys(src).filter((e) => e.list.includes("visibleAudit"));
    // ⚠️ 没有这条断言，下面那个 every() 在零元素上恒真（正则一改就静默失效）。
    expect(audit.length).toBeGreaterThanOrEqual(2);
  });

  it("key 用 e.id，不许拿 ts 拼", () => {
    for (const { list, key } of eachKeys(src).filter((e) =>
      e.list.includes("visibleAudit"),
    )) {
      expect(key, `each ${list} 的 key`).toBe("e.id");
      expect(key).not.toMatch(/\bts\b/);
    }
  });
});
