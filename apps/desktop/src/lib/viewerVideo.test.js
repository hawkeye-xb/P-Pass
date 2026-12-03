// 视频查看器加载编排测试（安全边界、回退路径与代际防竞态）。
import { describe, expect, it } from "vitest";
import * as viewerVideo from "./viewerVideo.js";
const {
  VIDEO_ERROR_KIND,
  classifyVideoError,
  directMotionUrl,
  loadMotionClipViewer,
  loadVideoViewer,
  loadVideoThumbnail,
  handleVideoError,
  resolveMotionClipProtocolSrc,
} = viewerVideo;

/** 立即成功/失败的假 invoke/convertFileSrc/call。 */
const okInvoke = async () => "/canon/clip.mp4";
const convert = (p) => `asset://localhost/${p.replace(/^\//, "")}`;

describe("安全契约", () => {
  it("asset 协议只传 hash，绝不把渲染进程路径卷进 scope", async () => {
    let seen = null;
    const deps = {
      invoke: async (cmd, args) => {
        seen = { cmd, args };
        return "/canon/clip.mp4";
      },
      call: async () => {
        throw new Error("unreachable");
      },
      convertFileSrc: convert,
      isCancelled: () => false,
    };
    const r = await loadVideoViewer(deps, { hash: "abc123" });
    expect(seen).toEqual({ cmd: "allow_media_scope", args: { hash: "abc123" } });
    expect(r).toEqual({ kind: "video", src: "asset://localhost/canon/clip.mp4", path: "/canon/clip.mp4" });
  });
});

describe("回退契约", () => {
  it("asset 协议失败（scope 拒绝/文件缺失/不支持）→ thumb.get 缩略图兜底", async () => {
    const calls = [];
    const deps = {
      invoke: async () => {
        calls.push("allow_media_scope");
        throw new Error("scope rejected");
      },
      call: async (method, params) => {
        calls.push(method);
        expect(method).toBe("thumb.get");
        expect(params).toEqual({ hash: "abc123", size: 1024 });
        return { jpeg_base64: "TUI=" };
      },
      convertFileSrc: convert,
      isCancelled: () => false,
    };
    const r = await loadVideoViewer(deps, { hash: "abc123" });
    expect(r).toEqual({ kind: "thumb", src: "data:image/jpeg;base64,TUI=" });
    expect(calls).toEqual(["allow_media_scope", "thumb.get"]);
  });

  it("缩略图也失败 → 才判失败", async () => {
    const deps = {
      invoke: async () => {
        throw new Error("scope rejected");
      },
      call: async () => {
        throw new Error("thumb failed too");
      },
      convertFileSrc: convert,
      isCancelled: () => false,
    };
    const r = await loadVideoViewer(deps, { hash: "abc123" });
    expect(r).toEqual({ kind: "failed" });
  });

  it("视频能够流式播放时，不传输任何媒体字节的 IPC 回包", async () => {
    const call = async () => { throw new Error("unexpected media IPC"); };
    const result = await loadVideoViewer({
      invoke: okInvoke, call, convertFileSrc: convert, isCancelled: () => false,
    }, { hash: "abc123" });
    expect(result).toEqual({ kind: "video", src: "asset://localhost/canon/clip.mp4", path: "/canon/clip.mp4" });
  });
});

describe("竞态契约", () => {
  it("授权成功后才取消 —— 不覆盖新 viewer（cancelled）", async () => {
    let cancelled = false;
    const deps = {
      invoke: async () => {
        cancelled = true; // 授权返回前，用户已经关掉/换人
        return "/canon/clip.mp4";
      },
      call: async () => {
        throw new Error("unreachable");
      },
      convertFileSrc: convert,
      isCancelled: () => cancelled,
    };
    const r = await loadVideoViewer(deps, { hash: "abc123" });
    expect(r).toEqual({ kind: "cancelled" });
  });

  it("缩略图兜底返回前取消 → 不许覆盖新 viewer", async () => {
    let cancelled = false;
    const deps = {
      invoke: async () => {
        throw new Error("scope rejected");
      },
      call: async () => {
        cancelled = true; // 缩略图返回前取消
        return { jpeg_base64: "TUI=" };
      },
      convertFileSrc: convert,
      isCancelled: () => cancelled,
    };
    const r = await loadVideoViewer(deps, { hash: "abc123" });
    expect(r).toEqual({ kind: "cancelled" });
  });
});

describe("onerror 代际守卫（handleVideoError）", () => {
  // A→B 迟到的 DOM 错误：A 的媒体错误事件在「活跃代已经换成 B」之后才
  // 到达，它绝不允许把 B 的视频变成 A 的缩略图。这里用「行为」锁，不是
  // 源码字符串比对——直接跑 A 的 token 对 B 的活跃代发守护，断言输出。
  it("旧代 A 的错误在 B 活跃后到达 → ignored，且绝不请求 B 的缩略图", async () => {
    // 活跃代：B（gen=2, hash=B）。
    let active = { gen: 2, hash: "hashB" };
    const requested = [];
    const out = await handleVideoError({
      token: { gen: 1, hash: "hashA" }, // 旧 A 元素自己那代的快照
      isActive: () => active.gen === 1 && active.hash === "hashA", // B 活跃 → false
      loadThumb: async (hash) => {
        requested.push(hash);
        return { kind: "thumb", src: `data:image/jpeg;base64,${hash}` };
      },
    });
    expect(out).toBe("ignored");
    // 关键：B 的缩略图不允许被请求，A 的图更不允许落到 B 头上。
    expect(requested).toEqual([]);
  });

  it("await thumb.get 期间切换成新代 → ignored，丢弃晚到的缩略图", async () => {
    let active = { gen: 1, hash: "hashA" };
    let resolveThumb;
    const thumb = new Promise((res) => (resolveThumb = res));
    const requested = [];
    const outP = handleVideoError({
      token: { gen: 1, hash: "hashA" },
      isActive: () => active.gen === 1 && active.hash === "hashA",
      loadThumb: async (hash) => {
        requested.push(hash);
        return thumb;
      },
    });
    // thumb.get 返回前，用户切换到了新代 B。
    active = { gen: 2, hash: "hashB" };
    resolveThumb({ kind: "thumb", src: "data:image/jpeg;base64,AAA=" });
    const out = await outP;
    expect(out).toBe("ignored");
    expect(requested).toEqual(["hashA"]);
  });

  it("仍活跃（gen/hash 都匹配）→ applied，缩略图可落地", async () => {
    const active = { gen: 1, hash: "hashA" };
    const out = await handleVideoError({
      token: { gen: 1, hash: "hashA" },
      isActive: () => active.gen === 1 && active.hash === "hashA",
      loadThumb: async (hash) => ({ kind: "thumb", src: `thumb-of-${hash}` }),
    });
    expect(out).toEqual({ kind: "applied", result: { kind: "thumb", src: "thumb-of-hashA" } });
  });

  it("关闭重开同一个 hash 的旧代（gen 不同）→ ignored，不误伤新代", async () => {
    // 同一 asset 关闭再重开：新代 gen=2，旧 video 元素的错误仍带 gen=1。
    let active = { gen: 2, hash: "same" };
    const requested = [];
    const out = await handleVideoError({
      token: { gen: 1, hash: "same" },
      isActive: () => active.gen === 1 && active.hash === "same",
      loadThumb: async (hash) => {
        requested.push(hash);
        return { kind: "thumb", src: `data:image/jpeg;base64,${hash}` };
      },
    });
    expect(out).toBe("ignored");
    expect(requested).toEqual([]);
  });

  it("缩略图也失败 → applied 且 result.kind=failed（调用方去亮降级提示）", async () => {
    const active = { gen: 1, hash: "hashA" };
    const out = await handleVideoError({
      token: { gen: 1, hash: "hashA" },
      isActive: () => active.gen === 1 && active.hash === "hashA",
      loadThumb: async () => ({ kind: "failed" }),
    });
    expect(out).toEqual({ kind: "applied", result: { kind: "failed" } });
  });
});

describe("onloadedmetadata 无视频轨黑框降级（#2047 handleVideoLoadedMetadata）", () => {
  it("videoWidth === 0（仅识别容器/音频，解不出视频画面）→ 走代际守卫回退加载 1024px 缩略图", async () => {
    expect(typeof viewerVideo.handleVideoLoadedMetadata).toBe("function");
    const active = { gen: 1, hash: "hevcMov" };
    const requested = [];
    const out = await viewerVideo.handleVideoLoadedMetadata({
      token: { gen: 1, hash: "hevcMov" },
      videoWidth: 0,
      videoHeight: 0,
      isActive: () => active.gen === 1 && active.hash === "hevcMov",
      loadThumb: async (hash) => {
        requested.push(hash);
        return { kind: "thumb", src: `thumb-1024-${hash}` };
      },
    });
    expect(requested).toEqual(["hevcMov"]);
    expect(out).toEqual({
      kind: "applied",
      result: { kind: "thumb", src: "thumb-1024-hevcMov" },
    });
  });

  it("videoHeight === 0 或非正数尺寸 → 同样回退加载缩略图", async () => {
    expect(typeof viewerVideo.handleVideoLoadedMetadata).toBe("function");
    const active = { gen: 3, hash: "clip0" };
    const out = await viewerVideo.handleVideoLoadedMetadata({
      token: { gen: 3, hash: "clip0" },
      videoWidth: 1920,
      videoHeight: 0,
      isActive: () => active.gen === 3 && active.hash === "clip0",
      loadThumb: async (hash) => ({ kind: "thumb", src: `thumb-${hash}` }),
    });
    expect(out).toEqual({ kind: "applied", result: { kind: "thumb", src: "thumb-clip0" } });
  });

  it("videoWidth > 0 && videoHeight > 0（正常可解码视频画面）→ ignored，不请求缩略图", async () => {
    expect(typeof viewerVideo.handleVideoLoadedMetadata).toBe("function");
    const requested = [];
    const out = await viewerVideo.handleVideoLoadedMetadata({
      token: { gen: 1, hash: "h264Mp4" },
      videoWidth: 1920,
      videoHeight: 1080,
      isActive: () => true,
      loadThumb: async (hash) => {
        requested.push(hash);
        return { kind: "thumb", src: "unexpected" };
      },
    });
    expect(out).toBe("ignored");
    expect(requested).toEqual([]);
  });

  it("旧代元素的 loadedmetadata（videoWidth === 0）迟到到达 → ignored，绝不污染当前活跃代", async () => {
    expect(typeof viewerVideo.handleVideoLoadedMetadata).toBe("function");
    const active = { gen: 2, hash: "newClip" };
    const requested = [];
    const out = await viewerVideo.handleVideoLoadedMetadata({
      token: { gen: 1, hash: "oldMov" },
      videoWidth: 0,
      videoHeight: 0,
      isActive: () => active.gen === 1 && active.hash === "oldMov",
      loadThumb: async (hash) => {
        requested.push(hash);
        return { kind: "thumb", src: `thumb-${hash}` };
      },
    });
    expect(out).toBe("ignored");
    expect(requested).toEqual([]);
  });
});

describe("播控条纯函数工具（#2252 formatPlaybackTime / clampSeekTime / normalizeVolume）", () => {
  // 反证：若 formatPlaybackTime 对 0/NaN/负数返回 null 或 "0:01" 而非 "0:00"，或小时格式漏补零 ⇒ 本条红。
  it("formatPlaybackTime 将非法/非正秒数归零为 0:00，正常秒数按 m:ss 或 h:mm:ss 展示", () => {
    expect(viewerVideo.formatPlaybackTime(null)).toBe("0:00");
    expect(viewerVideo.formatPlaybackTime(undefined)).toBe("0:00");
    expect(viewerVideo.formatPlaybackTime(Number.NaN)).toBe("0:00");
    expect(viewerVideo.formatPlaybackTime(-5)).toBe("0:00");
    expect(viewerVideo.formatPlaybackTime(0)).toBe("0:00");
    expect(viewerVideo.formatPlaybackTime(0.8)).toBe("0:00");
    expect(viewerVideo.formatPlaybackTime(9)).toBe("0:09");
    expect(viewerVideo.formatPlaybackTime(125.9)).toBe("2:05");
    expect(viewerVideo.formatPlaybackTime(3661)).toBe("1:01:01");
  });

  // 反证：若 clampSeekTime 放行负数、超过 duration 或 NaN ⇒ 拖动进度条时 `<video>.currentTime` 越界，本条红。
  it("clampSeekTime 将拖动时间严格钳位在 [0, duration]", () => {
    expect(viewerVideo.clampSeekTime(-10, 120)).toBe(0);
    expect(viewerVideo.clampSeekTime(45.5, 120)).toBe(45.5);
    expect(viewerVideo.clampSeekTime(200, 120)).toBe(120);
    expect(viewerVideo.clampSeekTime(Number.NaN, 120)).toBe(0);
    expect(viewerVideo.clampSeekTime(30, 0)).toBe(0);
    expect(viewerVideo.clampSeekTime(30, Number.NaN)).toBe(0);
  });

  // 反证：若 normalizeVolume 允许越出 [0, 1] 或保留浮点噪声 ⇒ 音量滑块与 `<video>.volume` 不同步，本条红。
  it("normalizeVolume 将音量钳位到 [0, 1] 并规整两位小数", () => {
    expect(viewerVideo.normalizeVolume(-0.2)).toBe(0);
    expect(viewerVideo.normalizeVolume(0)).toBe(0);
    expect(viewerVideo.normalizeVolume(0.35000000001)).toBe(0.35);
    expect(viewerVideo.normalizeVolume(1.5)).toBe(1);
    expect(viewerVideo.normalizeVolume(Number.NaN)).toBe(1);
  });
});

describe("MediaError 分类与动图解析（classifyVideoError / loadMotionClipViewer）", () => {
  // 反证：若将 MEDIA_ERR_SRC_NOT_SUPPORTED / MEDIA_ERR_DECODE 误判成 network 或 unknown，
  // 遇到杜比视界/无 HEVC 扩展时界面就会误报网络错误而非播放指引，本条红。
  it("classifyVideoError 区分不支持编码与网络/中止/未知错误", () => {
    expect(classifyVideoError({ code: 4 })).toBe(VIDEO_ERROR_KIND.UNSUPPORTED_CODEC);
    expect(classifyVideoError({ code: 3 })).toBe(VIDEO_ERROR_KIND.UNSUPPORTED_CODEC);
    expect(classifyVideoError({ code: 2 })).toBe(VIDEO_ERROR_KIND.NETWORK);
    expect(classifyVideoError({ code: 1 })).toBe(VIDEO_ERROR_KIND.ABORTED);
    expect(classifyVideoError(null)).toBe(VIDEO_ERROR_KIND.UNKNOWN);
  });

  it("handleVideoError 传入 error 时附带 errorKind 且不破坏旧调用形态", async () => {
    const out = await handleVideoError({
      token: { gen: 1, hash: "hevc1" },
      error: { code: 4 },
      isActive: () => true,
      loadThumb: async (h) => ({ kind: "thumb", src: `thumb-${h}` }),
    });
    expect(out).toEqual({
      kind: "applied",
      result: { kind: "thumb", src: "thumb-hevc1" },
      errorKind: VIDEO_ERROR_KIND.UNSUPPORTED_CODEC,
    });
  });

  it("loadMotionClipViewer：支持自定义解析器、live_photo 默认 allow_media_scope 与偏移动图安全退化", async () => {
    expect(await loadMotionClipViewer({}, { item: { hash: "h1" } })).toEqual({ kind: "none" });

    const liveClip = { blob_hash: "mov123", offset: 0, length: 4096, kind: "live_photo" };
    const seen = [];
    const liveRes = await loadMotionClipViewer(
      {
        invoke: async (cmd, args) => {
          seen.push({ cmd, args });
          return "/library/originals/IMG_1234.MOV";
        },
        convertFileSrc: convert,
        isCancelled: () => false,
      },
      { item: { hash: "img123", motion_clip: liveClip }, motionClip: liveClip },
    );
    expect(seen).toEqual([{ cmd: "allow_media_scope", args: { hash: "mov123" } }]);
    expect(liveRes).toEqual({
      kind: "clip",
      src: "asset://localhost/library/originals/IMG_1234.MOV",
      path: "/library/originals/IMG_1234.MOV",
      motionClip: liveClip,
    });

    const motionClip = { blob_hash: "jpg123", offset: 102400, length: 20480, kind: "motion_photo" };
    expect(await loadMotionClipViewer({ invoke: okInvoke, convertFileSrc: convert }, { motionClip })).toEqual({
      kind: "unavailable",
    });

    const customRes = await loadMotionClipViewer(
      {
        resolveMotionClipSrc: async (_item, clip) => `http://127.0.0.1:9999/clip/${clip.blob_hash}?offset=${clip.offset}`,
        isCancelled: () => false,
      },
      { item: { hash: "jpg123", motion_clip: motionClip }, motionClip },
    );
    expect(customRes).toEqual({
      kind: "clip",
      src: "http://127.0.0.1:9999/clip/jpg123?offset=102400",
      path: null,
      motionClip,
    });

    let cancelled = false;
    const cancelledRes = await loadMotionClipViewer(
      {
        resolveMotionClipSrc: async () => {
          cancelled = true;
          return "http://127.0.0.1:9999/clip";
        },
        isCancelled: () => cancelled,
      },
      { motionClip },
    );
    expect(cancelledRes).toEqual({ kind: "cancelled" });
  });

  // 反证：若 directMotionUrl 丢失 Windows `http://ppf-motion.localhost/` 兼容或允许非法偏移/大写 hash，本条红。
  it("directMotionUrl 与 resolveMotionClipProtocolSrc：统一支持 macOS/Windows ppf-motion 协议与边界校验", async () => {
    const sampleHash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const movHash = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
    const macStyle = (file, protocol) => `${protocol}://localhost/${file}`;
    const winStyle = (file, protocol) => `http://${protocol}.localhost/${file}`;

    const motionClip = { blob_hash: sampleHash, offset: 12345, length: 67890, kind: "motion_photo" };
    const liveClip = { blob_hash: movHash, offset: 0, length: 40960, kind: "live_photo" };

    expect(directMotionUrl(macStyle, motionClip)).toBe(
      `ppf-motion://localhost/${sampleHash}.12345.67890.mp4`,
    );
    expect(directMotionUrl(winStyle, motionClip)).toBe(
      `http://ppf-motion.localhost/${sampleHash}.12345.67890.mp4`,
    );
    expect(directMotionUrl(macStyle, liveClip)).toBe(
      `ppf-motion://localhost/${movHash}.0.40960.mp4`,
    );
    expect(directMotionUrl(winStyle, liveClip)).toBe(
      `http://ppf-motion.localhost/${movHash}.0.40960.mp4`,
    );

    // 非法参数或未实现 ppf-motion 协议的 convertFileSrc 一律返回 null
    expect(directMotionUrl(macStyle, { blob_hash: "short", offset: 0, length: 100, kind: "motion_photo" })).toBeNull();
    expect(directMotionUrl(macStyle, { blob_hash: sampleHash.toUpperCase(), offset: 0, length: 100, kind: "motion_photo" })).toBeNull();
    expect(directMotionUrl(macStyle, { blob_hash: sampleHash, offset: -1, length: 100, kind: "motion_photo" })).toBeNull();
    expect(directMotionUrl(macStyle, { blob_hash: sampleHash, offset: 0, length: 0, kind: "motion_photo" })).toBeNull();
    expect(directMotionUrl(macStyle, { blob_hash: sampleHash, offset: Number.MAX_SAFE_INTEGER, length: 10, kind: "motion_photo" })).toBeNull();
    expect(directMotionUrl((p) => p, motionClip)).toBeNull();
    expect(directMotionUrl(null, motionClip)).toBeNull();

    // resolveMotionClipProtocolSrc 经 loadMotionClipViewer 统一解析 live_photo 与 motion_photo
    const seen = [];
    const invoke = async (cmd, args) => {
      seen.push({ cmd, args });
      return `/library/originals/${args.hash}.mov`;
    };
    const motionLoaded = await loadMotionClipViewer(
      { invoke, convertFileSrc: winStyle, resolveMotionClipSrc: resolveMotionClipProtocolSrc },
      { motionClip },
    );
    expect(motionLoaded).toEqual({
      kind: "clip",
      src: `http://ppf-motion.localhost/${sampleHash}.12345.67890.mp4`,
      path: null,
      motionClip,
    });
    const liveLoaded = await loadMotionClipViewer(
      { invoke, convertFileSrc: macStyle, resolveMotionClipSrc: resolveMotionClipProtocolSrc },
      { motionClip: liveClip },
    );
    expect(liveLoaded).toEqual({
      kind: "clip",
      src: `ppf-motion://localhost/${movHash}.0.40960.mp4`,
      path: null,
      motionClip: liveClip,
    });
    expect(seen).toEqual([]);

    // 仅在旧式单参 asset convertFileSrc 环境下，live_photo 才回退 allow_media_scope，motion_photo 安全返回 unavailable
    const fallbackLive = await loadMotionClipViewer(
      { invoke, convertFileSrc: convert, resolveMotionClipSrc: resolveMotionClipProtocolSrc },
      { motionClip: liveClip },
    );
    expect(fallbackLive).toEqual({
      kind: "clip",
      src: `asset://localhost/library/originals/${movHash}.mov`,
      path: `/library/originals/${movHash}.mov`,
      motionClip: liveClip,
    });
    expect(
      await loadMotionClipViewer(
        { invoke, convertFileSrc: convert, resolveMotionClipSrc: resolveMotionClipProtocolSrc },
        { motionClip },
      ),
    ).toEqual({ kind: "unavailable" });
  });
});
