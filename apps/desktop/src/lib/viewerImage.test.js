import { describe, expect, it, vi } from "vitest";
import {
  createImageViewer,
  decodedImageUrl,
  originalImageUrl,
  releaseOriginalCache,
  releaseOriginalsUrl,
} from "./viewerImage.js";

const hash = "a".repeat(64);
const url = (size) => `ppf-thumb://localhost/${hash}.${size}.jpg`;

function viewer(call = vi.fn(async () => ({ jpeg_base64: "/9j/2Q==" }))) {
  const onChange = vi.fn();
  const scheduleRetry = vi.fn(() => () => {});
  const loader = createImageViewer({
    call,
    convertFileSrc: (file, protocol) => `${protocol}://localhost/${file}`,
    onChange,
    scheduleRetry,
  }, hash);
  return { ...loader, call, onChange, scheduleRetry, current: () => onChange.mock.lastCall[0] };
}

describe("大图预览", () => {
  it("已有 1440 直读，不传原图字节也不发 IPC", () => {
    const v = viewer();
    v.load();
    expect(v.current().src).toBe(url(1440));
    expect(v.call).not.toHaveBeenCalled();
  });

  it("1440 直读缺档时先显示旧 1024，再用本次生成的 1440 JPEG", async () => {
    const v = viewer();
    v.load();
    const initial = v.current();
    const generated = v.onError(initial);
    expect(v.current().src).toBe(url(1024));
    expect(v.call).toHaveBeenCalledExactlyOnceWith("thumb.get", { hash, size: 1440 });
    await generated;
    expect(v.current().src).toBe("data:image/jpeg;base64,/9j/2Q==");
    expect(v.current()).not.toBe(initial);
  });

  it("生成失败保留旧图；两档都缺失时明确显示加载失败", async () => {
    const v = viewer(vi.fn(async () => ({ placeholder: true, retry_after_ms: 600_000 })));
    v.load();
    await v.onError(v.current());
    expect(v.current().src).toBe(url(1024));
    expect(v.scheduleRetry).not.toHaveBeenCalled();
    await v.onError(v.current());
    expect(v.current().kind).toBe("failed");
    expect(v.call).toHaveBeenCalledTimes(1);
  });

  it("生成中的占位只重试一次，迟到错误和已关闭窗口都不写回", async () => {
    let finish;
    const v = viewer(vi.fn()
      .mockResolvedValueOnce({ placeholder: true, retry_after_ms: 5000 })
      .mockImplementationOnce(() => new Promise((resolve) => { finish = resolve; })));
    v.load();
    const initial = v.current();
    await v.onError(initial);
    expect(v.scheduleRetry).toHaveBeenCalledExactlyOnceWith(5000, expect.any(Function));
    await v.onError(initial);
    expect(v.call).toHaveBeenCalledTimes(1);
    const retry = v.scheduleRetry.mock.lastCall[1]();
    v.dispose();
    finish({ jpeg_base64: "/9j/2Q==" });
    await retry;
    expect(v.current().src).toBe(url(1024));
  });

  it("生成 1440 时旧 1024 尚未载入，也直接使用生成的 JPEG", async () => {
    const v = viewer();
    v.load();
    const generated = v.onError(v.current());
    const old = v.current();
    await generated;
    await v.onError(old);
    expect(v.current().src).toBe("data:image/jpeg;base64,/9j/2Q==");
    expect(v.call).toHaveBeenCalledTimes(1);
  });
});

describe("0.13.3 Track C：放大原盘与 ppf-decoder 内存回退 URL", () => {
  const cf = (file, protocol = "asset") => `${protocol}://localhost/${file}`;

  it("原盘与解码结果走既有 ppf-thumb scheme，非法 hash/协议源返回 null", () => {
    expect(originalImageUrl(cf, hash)).toBe(`ppf-thumb://localhost/${hash}.original`);
    expect(decodedImageUrl(cf, hash)).toBe(`ppf-thumb://localhost/${hash}.decoded`);
    expect(releaseOriginalsUrl(cf)).toBe("ppf-thumb://localhost/release");

    expect(originalImageUrl(cf, "../escape")).toBeNull();
    expect(originalImageUrl(cf, "A".repeat(64))).toBeNull();
    expect(decodedImageUrl(cf, hash.slice(1))).toBeNull();
    // convertFileSrc 返回别的 scheme（例如旧版 asset）时绝不把原盘地址交出去。
    expect(originalImageUrl((file) => `asset://localhost/${file}`, hash)).toBeNull();
    expect(originalImageUrl(null, hash)).toBeNull();
  });

  it("关闭看图器用 img 探针触发 /release（不占 connect-src、不新增命令）", () => {
    const OriginalImage = globalThis.Image;
    let probe = null;
    class ProbeImage {
      constructor() {
        probe = this;
      }
    }
    globalThis.Image = ProbeImage;
    try {
      const created = releaseOriginalCache(cf);
      expect(created).toBe(probe);
      expect(probe.src).toBe("ppf-thumb://localhost/release");
      expect(releaseOriginalCache((file) => `asset://localhost/${file}`)).toBeNull();
    } finally {
      globalThis.Image = OriginalImage;
    }
  });
});
