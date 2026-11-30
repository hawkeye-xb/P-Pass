import { directThumbUrl } from "./thumbLoader.js";

// 按需解码超过 5 秒会先返回占位；十分钟负缓存不在本次打开时等待。
const GENERATION_WAIT_MS = 5000;

export function createImageViewer({ call, convertFileSrc, onChange, scheduleRetry }, hash) {
  const full = directThumbUrl(convertFileSrc, hash, 1440);
  const legacy = directThumbUrl(convertFileSrc, hash, 1024);
  let active = true;
  let frame = null;
  let cancelRetry;
  let generating = false;
  let legacyReady = false;

  function show(kind, src) {
    frame = { kind, src };
    onChange(frame);
  }

  async function generate(mayRetry) {
    let reply;
    try {
      reply = await call("thumb.get", { hash, size: 1440 });
    } catch (_) {
      // 后台不可用时已有 1024 仍可读取。
    }
    if (!active) return;
    if (reply?.placeholder === false) {
      generating = false;
      show("generated", full);
    } else if (mayRetry && reply?.placeholder && reply.retry_after_ms > 0 &&
               reply.retry_after_ms <= GENERATION_WAIT_MS) {
      cancelRetry = scheduleRetry(reply.retry_after_ms, () => {
        if (active) return generate(false);
      });
    } else {
      generating = false;
      if (frame.kind === "loading") show("failed");
    }
  }

  return {
    load() {
      if (full) show("initial", full);
      else show("failed");
    },
    onLoad(loaded) {
      if (active && frame === loaded && frame.kind === "legacy") legacyReady = true;
    },
    onError(failed) {
      if (!active || frame !== failed) return;
      if (frame.kind === "initial") {
        generating = true;
        if (legacy) show("legacy", legacy);
        else show("loading");
        return generate(true);
      }
      if (frame.kind === "generated" && legacyReady) show("legacy", legacy);
      else if (frame.kind === "legacy" || frame.kind === "generated") {
        show(generating ? "loading" : "failed");
      }
    },
    dispose() {
      active = false;
      cancelRetry?.();
    },
  };
}
