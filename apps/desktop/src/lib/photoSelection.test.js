import { describe, expect, it } from "vitest";
import { applyRangeSelection, pruneSelection, toggleSelection } from "./photoSelection.js";

describe("photoSelection 纯状态工具", () => {
  const ordered = ["h1", "h2", "h3", "h4", "h5"];

  it("toggleSelection 单点切换选中/取消", () => {
    const s1 = toggleSelection(new Set(), "h2");
    expect([...s1]).toEqual(["h2"]);
    const s2 = toggleSelection(s1, "h4");
    expect([...s2]).toEqual(["h2", "h4"]);
    const s3 = toggleSelection(s2, "h2");
    expect([...s3]).toEqual(["h4"]);
  });

  it("applyRangeSelection 支持正向与反向 Shift 连续区间选，缺锚点退化为单点切换", () => {
    const forward = applyRangeSelection(new Set(["h2"]), ordered, "h2", "h4");
    expect([...forward]).toEqual(["h2", "h3", "h4"]);

    const reverse = applyRangeSelection(new Set(["h4"]), ordered, "h4", "h1");
    expect([...reverse].sort()).toEqual(["h1", "h2", "h3", "h4"]);

    const noAnchor = applyRangeSelection(new Set(), ordered, null, "h3");
    expect([...noAnchor]).toEqual(["h3"]);

    const missingAnchor = applyRangeSelection(new Set(), ordered, "ghost", "h5");
    expect([...missingAnchor]).toEqual(["h5"]);
  });

  it("pruneSelection 仅保留仍在当前可见列表中的选中项", () => {
    const pruned = pruneSelection(new Set(["h1", "h3", "gone"]), ["h3", "h4"]);
    expect([...pruned]).toEqual(["h3"]);
    expect(pruneSelection(new Set(), ordered).size).toBe(0);
  });
});
