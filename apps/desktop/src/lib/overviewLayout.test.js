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
    // 232(padding+hero+strip+gaps) + 36(activity chrome) + 6*40 <= 600
    expect(232 + 36 + auditLimit * 40).toBeLessThanOrEqual(600);
    // 232 + 104(backup chrome) + 3*65 <= 600
    expect(232 + 104 + deviceLimit * 65).toBeLessThanOrEqual(600);
  });

  it("传入实测 gridAvailHeight 时按剩余空间精确收缩（含标题/摘要带换行场景）", () => {
    const normal = overviewRowLimits({
      contentWidth: 780,
      contentHeight: 600,
      gridAvailHeight: 368,
    });
    expect(normal).toEqual({ wide: true, deviceLimit: 3, auditLimit: 6 });
    expect(36 + normal.auditLimit * 40).toBeLessThanOrEqual(368);

    const wrapped = overviewRowLimits({
      contentWidth: 780,
      contentHeight: 600,
      gridAvailHeight: 284,
    });
    expect(wrapped).toEqual({ wide: true, deviceLimit: 2, auditLimit: 6 });
    expect(36 + wrapped.auditLimit * 40).toBeLessThanOrEqual(284);
    expect(104 + wrapped.deviceLimit * 65).toBeLessThanOrEqual(284);
  });

  it("宽栏按左栏「备份状态」已展示设备数联动收紧右栏条数，使右栏高度不超过左栏", () => {
    expect(
      overviewRowLimits({
        contentWidth: 900,
        contentHeight: 860,
        deviceCount: 1,
        hasMoreDevices: false,
      }).auditLimit,
    ).toBe(2);
    expect(
      overviewRowLimits({
        contentWidth: 900,
        contentHeight: 860,
        deviceCount: 2,
        hasMoreDevices: false,
      }).auditLimit,
    ).toBe(4);
    expect(
      overviewRowLimits({
        contentWidth: 900,
        contentHeight: 860,
        deviceCount: 3,
        hasMoreDevices: false,
      }).auditLimit,
    ).toBe(6);
    expect(
      overviewRowLimits({
        contentWidth: 900,
        contentHeight: 860,
        deviceCount: 6,
        hasMoreDevices: false,
      }).auditLimit,
    ).toBe(6);
  });

  it("窄栏堆叠（<760px）与矮窗/高窗边界维持合理上下限", () => {
    const stacked = overviewRowLimits({
      contentWidth: 680,
      contentHeight: 600,
      gridAvailHeight: 368,
    });
    expect(stacked.wide).toBe(false);
    expect(stacked.deviceLimit).toBe(1);
    expect(stacked.auditLimit).toBe(3);
    expect(104 + stacked.deviceLimit * 65 + 22 + 36 + stacked.auditLimit * 40).toBeLessThanOrEqual(368);

    expect(overviewRowLimits({ contentWidth: 900, contentHeight: 420 })).toEqual({
      wide: true,
      deviceLimit: 1,
      auditLimit: 2,
    });
    expect(overviewRowLimits({ contentWidth: 900, contentHeight: 860 })).toEqual({
      wide: true,
      deviceLimit: 7,
      auditLimit: 6,
    });
    expect(overviewRowLimits({ contentWidth: 680, contentHeight: 100 })).toEqual({
      wide: false,
      deviceLimit: 1,
      auditLimit: 1,
    });
  });
});
