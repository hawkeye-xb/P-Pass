import { describe, expect, it } from "vitest";
import { overviewRowLimits } from "./overviewLayout.js";

describe("overviewRowLimits", () => {
  it("920×600 最小窗口宽栏回退估算自洽，不超出 600px 高度预算", () => {
    const { wide, deviceLimit, auditLimit } = overviewRowLimits({
      contentWidth: 780,
      contentHeight: 600,
    });
    expect(wide).toBe(true);
    expect(deviceLimit).toBe(3);
    expect(auditLimit).toBe(6);
    // 232(padding+hero+strip+gaps) + 62(activity chrome) + 6*39 <= 600
    expect(232 + 62 + auditLimit * 39).toBeLessThanOrEqual(600);
    // 232 + 104(backup chrome) + 3*65 <= 600
    expect(232 + 104 + deviceLimit * 65).toBeLessThanOrEqual(600);
  });

  it("传入实测 gridAvailHeight 时按剩余空间精确收缩（含标题/摘要带换行场景）", () => {
    const normal = overviewRowLimits({
      contentWidth: 780,
      contentHeight: 600,
      gridAvailHeight: 368,
    });
    expect(normal).toEqual({ wide: true, deviceLimit: 3, auditLimit: 7 });
    expect(62 + normal.auditLimit * 39).toBeLessThanOrEqual(368);

    const wrapped = overviewRowLimits({
      contentWidth: 780,
      contentHeight: 600,
      gridAvailHeight: 284,
    });
    expect(wrapped).toEqual({ wide: true, deviceLimit: 2, auditLimit: 5 });
    expect(62 + wrapped.auditLimit * 39).toBeLessThanOrEqual(284);
    expect(104 + wrapped.deviceLimit * 65).toBeLessThanOrEqual(284);
  });

  it("窄栏堆叠（<760px）与矮窗/高窗边界维持合理上下限", () => {
    const stacked = overviewRowLimits({
      contentWidth: 680,
      contentHeight: 600,
      gridAvailHeight: 368,
    });
    expect(stacked.wide).toBe(false);
    expect(stacked.deviceLimit).toBe(1);
    expect(stacked.auditLimit).toBe(2);
    expect(104 + stacked.deviceLimit * 65 + 22 + 62 + stacked.auditLimit * 39).toBeLessThanOrEqual(368);

    expect(overviewRowLimits({ contentWidth: 900, contentHeight: 420 })).toEqual({
      wide: true,
      deviceLimit: 1,
      auditLimit: 2,
    });
    expect(overviewRowLimits({ contentWidth: 900, contentHeight: 860 })).toEqual({
      wide: true,
      deviceLimit: 7,
      auditLimit: 12,
    });
    expect(overviewRowLimits({ contentWidth: 680, contentHeight: 100 })).toEqual({
      wide: false,
      deviceLimit: 1,
      auditLimit: 1,
    });
  });
});
