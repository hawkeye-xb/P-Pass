import { describe, expect, it } from "vitest";
import { rgbaToThumbHash } from "thumbhash";
import {
  decodeThumbHashUrl,
  formatVideoDuration,
  normalizeMotionClip,
  resolveMotionClip,
  resolveSourceDeviceNames,
} from "./mediaMeta.js";
import { setLocale } from "./i18n.js";

function sampleThumbHashBase64() {
  // 4x4 暖色块生成合法 ThumbHash
  const rgba = new Uint8Array(4 * 4 * 4);
  for (let i = 0; i < rgba.length; i += 4) {
    rgba[i] = 210;
    rgba[i + 1] = 150;
    rgba[i + 2] = 95;
    rgba[i + 3] = 255;
  }
  const bytes = rgbaToThumbHash(4, 4, rgba);
  return Buffer.from(bytes).toString("base64");
}

describe("formatVideoDuration", () => {
  it("缺失、非正数或非法输入返回 null", () => {
    expect(formatVideoDuration(null)).toBeNull();
    expect(formatVideoDuration(undefined)).toBeNull();
    expect(formatVideoDuration(0)).toBeNull();
    expect(formatVideoDuration(-1000)).toBeNull();
    expect(formatVideoDuration(Number.NaN)).toBeNull();
  });

  it("不足 1 秒按 0:01 展示，不足 1 小时按 m:ss，达到 1 小时按 h:mm:ss", () => {
    expect(formatVideoDuration(300)).toBe("0:01");
    expect(formatVideoDuration(5_000)).toBe("0:05");
    expect(formatVideoDuration(65_000)).toBe("1:05");
    expect(formatVideoDuration(3_605_000)).toBe("1:00:05");
    expect(formatVideoDuration(7_325_000)).toBe("2:02:05");
  });
});

describe("decodeThumbHashUrl", () => {
  it("将合法 base64 解码为 PNG data URL 并安全处理非法输入", () => {
    const b64 = sampleThumbHashBase64();
    const url = decodeThumbHashUrl(b64);
    expect(url).toMatch(/^data:image\/png;base64,/);
    expect(decodeThumbHashUrl(b64)).toBe(url);

    expect(decodeThumbHashUrl(null)).toBeNull();
    expect(decodeThumbHashUrl("")).toBeNull();
    expect(decodeThumbHashUrl("   ")).toBeNull();
    expect(decodeThumbHashUrl("!!!invalid!!!")).toBeNull();
    expect(decodeThumbHashUrl("AA==")).toBeNull();
  });
});

describe("resolveSourceDeviceNames", () => {
  it("优先展示去重后的完整 sourceDevices，缺失时回退到 item.src_device", () => {
    setLocale("zh");
    const devA = "a".repeat(64);
    const devB = "b".repeat(64);
    const devUnknown = "c".repeat(64);
    const devices = [
      { node_id: devA, name: "小米手机" },
      { node_id: devB, name: "", model: "iPhone 17e" },
    ];

    expect(
      resolveSourceDeviceNames(
        { src_device: devA },
        [devA, devB, devA, devUnknown],
        devices
      )
    ).toEqual(["小米手机", "iPhone 17e · bbbb", "手机 · cccc"]);

    expect(resolveSourceDeviceNames({ src_device: devA }, null, devices)).toEqual(["小米手机"]);
    expect(resolveSourceDeviceNames({ src_device: null }, [], devices)).toEqual([]);
  });
});

describe("normalizeMotionClip / resolveMotionClip", () => {
  it("合法 live_photo 与 motion_photo 规范化保留字段；缺失或非法返回 null", () => {
    const hash = "d".repeat(64);
    expect(
      normalizeMotionClip({ blob_hash: ` ${hash} `, offset: 0, length: 4096, kind: "live_photo" }),
    ).toEqual({
      blob_hash: hash,
      offset: 0,
      length: 4096,
      kind: "live_photo",
    });

    expect(
      resolveMotionClip({
        media_type: "photo",
        motion_clip: { blob_hash: hash, offset: 12000, length: 204800, kind: "motion_photo" },
      }),
    ).toEqual({
      blob_hash: hash,
      offset: 12000,
      length: 204800,
      kind: "motion_photo",
    });

    expect(resolveMotionClip(null)).toBeNull();
    expect(resolveMotionClip({ media_type: "photo" })).toBeNull();
    expect(resolveMotionClip({ media_type: "video", motion_clip: { blob_hash: hash, offset: 0, length: 100, kind: "live_photo" } })).toBeNull();
    expect(normalizeMotionClip({ blob_hash: "", offset: 0, length: 100, kind: "live_photo" })).toBeNull();
    expect(normalizeMotionClip({ blob_hash: hash, offset: -1, length: 100, kind: "motion_photo" })).toBeNull();
    expect(normalizeMotionClip({ blob_hash: hash, offset: 0, length: 0, kind: "live_photo" })).toBeNull();
    expect(normalizeMotionClip({ blob_hash: hash, offset: 0, length: 100, kind: "" })).toBeNull();
  });
});
