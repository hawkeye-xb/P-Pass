// @vitest-environment jsdom
// 0.13.3 Track C：桌面端翻页秒出 1440、放大自动切原盘、原生解不开时保底 1440
// 并无感切到后端 `ppf-decoder` 内存解码结果。
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/svelte";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import PhotoViewer from "./lib/PhotoViewer.svelte";
import { setLocale } from "./lib/i18n.js";

const HASH = "b".repeat(64);
const OTHER = "c".repeat(64);
const DEV = "1".repeat(64);

const PHOTO = { hash: HASH, media_type: "photo", taken_at: 1_700_000_000, src_device: DEV };
const PHOTO_2 = { hash: OTHER, media_type: "photo", taken_at: 1_699_999_000, src_device: DEV };

const thumbUrl = (hash, size) => `ppf-thumb://localhost/${hash}.${size}.jpg`;
const originalUrl = (hash) => `ppf-thumb://localhost/${hash}.original`;
const decodedUrl = (hash) => `ppf-thumb://localhost/${hash}.decoded`;

function renderViewer(overrides = {}) {
  const call = vi.fn(async (method, params) => {
    if (method === "asset.path") {
      return { path: `/library/originals/${params.hash}.jpg`, source_devices: [DEV] };
    }
    if (method === "thumb.get") return { jpeg_base64: "VEhVTUI=" };
    return {};
  });
  const props = {
    item: PHOTO,
    list: [PHOTO, PHOTO_2],
    devices: [{ node_id: DEV, name: "客厅手机" }],
    suspended: false,
    call,
    invoke: vi.fn(async () => ({})),
    convertFileSrc: (file, protocol = "asset") => `${protocol}://localhost/${file}`,
    photoName: (it) => (it ? `photo-${it.hash.slice(0, 6)}` : ""),
    formatExactTime: () => "2026-12-10 20:00",
    onClose: vi.fn(),
    onSelectItem: vi.fn(),
    ...overrides,
  };
  const view = render(PhotoViewer, { props });
  return { ...view, props, call };
}

beforeEach(() => {
  setLocale("zh");
});

afterEach(() => {
  cleanup();
  document.body.innerHTML = "";
});

describe("0.13.3 Track C 桌面端原图查看", () => {
  it("翻页默认只贴 1440，不请求原图、没有手动下载原图按钮", async () => {
    const { call } = renderViewer();
    const dialog = await screen.findByRole("dialog");

    const base = await within(dialog).findByTestId("photo-viewer-base-image");
    expect(base.getAttribute("src")).toBe(thumbUrl(HASH, 1440));
    // 等 asset.path 回来（确认有原文件）也不主动请求原图。
    await waitFor(() => expect(call).toHaveBeenCalledWith("asset.path", { hash: HASH }));
    expect(within(dialog).queryByTestId("viewer-original-image")).toBeNull();
    // 手机式「查看原图 (X MB)」按钮不存在；只有右上角菜单里的系统打开入口。
    expect(within(dialog).queryByText(/查看原图/)).toBeNull();
  });

  it("zoom > 1x 自动无缝切到原盘高清源，切回 1x 立即撤掉高清层", async () => {
    const { props } = renderViewer();
    const dialog = await screen.findByRole("dialog");
    await within(dialog).findByTestId("photo-viewer-base-image");
    await waitFor(() => expect(props.call).toHaveBeenCalled());

    await fireEvent.click(within(dialog).getByRole("button", { name: "放大" }));

    const hi = await within(dialog).findByTestId("viewer-original-image");
    expect(hi.getAttribute("src")).toBe(originalUrl(HASH));
    expect(hi.getAttribute("data-original-stage")).toBe("raw");
    // 1440 底图还在下面，高清层只是叠加，不换掉底图。
    expect(within(dialog).getByTestId("photo-viewer-base-image").getAttribute("src")).toBe(
      thumbUrl(HASH, 1440),
    );

    await fireEvent.click(within(dialog).getByRole("button", { name: "重置缩放" }));
    await waitFor(() =>
      expect(within(dialog).queryByTestId("viewer-original-image")).toBeNull(),
    );
    expect(within(dialog).getByTestId("photo-viewer-base-image")).toBeTruthy();
  });

  it("原盘 onerror 时保底 1440 不白屏，并平滑切到 ppf-decoder 内存解码结果", async () => {
    const { props } = renderViewer();
    const dialog = await screen.findByRole("dialog");
    await within(dialog).findByTestId("photo-viewer-base-image");
    await waitFor(() => expect(props.call).toHaveBeenCalled());

    await fireEvent.click(within(dialog).getByRole("button", { name: "放大" }));
    const raw = await within(dialog).findByTestId("viewer-original-image");
    expect(raw.getAttribute("src")).toBe(originalUrl(HASH));

    // 模拟 Windows 看 HEIC / RAW：WebView 原生解码失败。
    await fireEvent.error(raw);

    const decoded = await within(dialog).findByTestId("viewer-original-image");
    expect(decoded.getAttribute("src")).toBe(decodedUrl(HASH));
    expect(decoded.getAttribute("data-original-stage")).toBe("decoded");
    // 解码层载入前透明，底图始终可见——不白屏、不闪裂图。
    expect(decoded.className).toContain("opacity-0");
    expect(within(dialog).getByTestId("photo-viewer-base-image").getAttribute("src")).toBe(
      thumbUrl(HASH, 1440),
    );

    // 后端内存 JPEG 载入后淡入覆盖高清层。
    await fireEvent.load(decoded);
    await waitFor(() =>
      expect(
        within(dialog).getByTestId("viewer-original-image").className,
      ).toContain("opacity-100"),
    );

    // 连解码器也解不开：撤掉高清层，稳稳停在 1440。
    await fireEvent.error(within(dialog).getByTestId("viewer-original-image"));
    await waitFor(() =>
      expect(within(dialog).queryByTestId("viewer-original-image")).toBeNull(),
    );
    expect(within(dialog).getByTestId("photo-viewer-base-image").getAttribute("src")).toBe(
      thumbUrl(HASH, 1440),
    );
  });

  it("关闭看图器时用 /release 探针清空后端内存 LRU", async () => {
    const OriginalImage = globalThis.Image;
    const probes = [];
    class ProbeImage {
      constructor() {
        probes.push(this);
      }
    }
    globalThis.Image = ProbeImage;
    try {
      const view = renderViewer();
      const dialog = await screen.findByRole("dialog");
      await within(dialog).findByTestId("photo-viewer-base-image");
      expect(probes.map((p) => p.src)).not.toContain("ppf-thumb://localhost/release");

      await view.rerender({ ...view.props, item: null });
      await waitFor(() =>
        expect(probes.map((p) => p.src)).toContain("ppf-thumb://localhost/release"),
      );
    } finally {
      globalThis.Image = OriginalImage;
    }
  });
});
