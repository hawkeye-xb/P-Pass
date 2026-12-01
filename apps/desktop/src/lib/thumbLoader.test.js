// DESK-34 (#428) + #551 + #2112: 缩略图直读优先、404 回退、占位图与瞬时错误有界重取回归锁。
import { describe, expect, it } from "vitest";
import { createThumbLoader, directThumbUrl, IPC_RETRY_DELAYS_MS } from "./thumbLoader.js";

const SAMPLE_HASH = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const REAL = { jpeg_base64: "REAL" };
const placeholder = (ms) => ({ jpeg_base64: "GRAY", placeholder: true, retry_after_ms: ms });

/** 手动推进的假计时器 + 假可见性；call 按脚本依次返回。 */
function harness(replies, { visible = true, hash = "abc", size = 256, directUrl = null } = {}) {
  const calls = [];
  const timers = [];
  const visWaiters = [];
  const state = { src: null, failed: false, visible };
  const deps = {
    call: async (method, params) => {
      calls.push({ method, params });
      const r = replies[Math.min(calls.length - 1, replies.length - 1)];
      if (r instanceof Error) throw r;
      return r;
    },
    directUrl: typeof directUrl === "function" ? directUrl : directUrl ? () => directUrl : undefined,
    schedule: (ms, fn) => {
      const t = { ms, fn, cancelled: false, fired: false };
      timers.push(t);
      return () => (t.cancelled = true);
    },
    whenVisible: (fn) => {
      const w = { fn, cancelled: false };
      if (state.visible) fn();
      else visWaiters.push(w);
      return () => (w.cancelled = true);
    },
    onSrc: (s) => {
      if (s) state.failed = false;
      state.src = s;
    },
    onFailed: () => {
      state.src = null;
      state.failed = true;
    },
  };
  const loader = createThumbLoader(deps, { hash, size });
  const flush = () => new Promise((r) => setTimeout(r, 0));
  const fire = async () => {
    const pending = timers.filter((t) => !t.cancelled && !t.fired);
    for (const t of pending) {
      t.fired = true;
      t.fn();
    }
    await flush();
  };
  const becomeVisible = async () => {
    state.visible = true;
    for (const w of visWaiters.splice(0)) if (!w.cancelled) w.fn();
    await flush();
  };
  /** 推进耗尽全部有限 IPC 退避重试，进入最终 failed 态。 */
  const exhaustIpcRetries = async () => {
    for (let i = 0; i < IPC_RETRY_DELAYS_MS.length; i++) {
      await fire();
    }
  };
  return { loader, calls, timers, state, flush, fire, becomeVisible, exhaustIpcRetries };
}

describe("#2112：ppf-thumb 直读优先与 404 回退", () => {
  it("directThumbUrl 同时兼容 custom scheme 与 http localhost 两种形态，非法入参返回 null", () => {
    const macStyle = (file, protocol) => `${protocol}://localhost/${file}`;
    const winStyle = (file, protocol) => `http://${protocol}.localhost/${file}`;

    expect(directThumbUrl(macStyle, SAMPLE_HASH, 256)).toBe(
      `ppf-thumb://localhost/${SAMPLE_HASH}.256.jpg`,
    );
    expect(directThumbUrl(winStyle, SAMPLE_HASH, 1024)).toBe(
      `http://ppf-thumb.localhost/${SAMPLE_HASH}.1024.jpg`,
    );

    expect(directThumbUrl(macStyle, SAMPLE_HASH, 1440)).toBe(
      `ppf-thumb://localhost/${SAMPLE_HASH}.1440.jpg`,
    );
    expect(directThumbUrl(winStyle, SAMPLE_HASH, 1440)).toBe(
      `http://ppf-thumb.localhost/${SAMPLE_HASH}.1440.jpg`,
    );

    // 非法 hash / 尺寸 / 未实现协议的 mock convertFileSrc → 返回 null，直接走 thumb.get。
    expect(directThumbUrl(macStyle, "abc", 256)).toBeNull();
    expect(directThumbUrl(macStyle, SAMPLE_HASH.toUpperCase(), 256)).toBeNull();
    expect(directThumbUrl(macStyle, SAMPLE_HASH, 512)).toBeNull();
    expect(directThumbUrl((p) => p, SAMPLE_HASH, 256)).toBeNull();
    expect(directThumbUrl(null, SAMPLE_HASH, 256)).toBeNull();
  });

  it("直读命中（两种 URL 形态）实现 0 次 thumb.get 调用", async () => {
    for (const url of [
      `ppf-thumb://localhost/${SAMPLE_HASH}.256.jpg`,
      `http://ppf-thumb.localhost/${SAMPLE_HASH}.256.jpg`,
    ]) {
      const h = harness([REAL], { hash: SAMPLE_HASH, directUrl: url });
      await h.loader.load();
      expect(h.state.src).toBe(url);
      expect(h.state.failed).toBe(false);
      expect(h.calls).toHaveLength(0);
      expect(h.timers).toHaveLength(0);
    }
  });

  it("直读 404 触发 onImgError 立即回退 thumb.get；回退后 data URL 再出错不递归重拉", async () => {
    const url = `ppf-thumb://localhost/${SAMPLE_HASH}.256.jpg`;
    const h = harness([REAL], { hash: SAMPLE_HASH, directUrl: url });
    await h.loader.load();
    expect(h.calls).toHaveLength(0);

    await h.loader.onImgError(url);
    expect(h.calls).toHaveLength(1);
    expect(h.calls[0]).toEqual({ method: "thumb.get", params: { hash: SAMPLE_HASH, size: 256 } });
    expect(h.state.src).toBe("data:image/jpeg;base64,REAL");

    // 回退后的 data: URL 再次触发 onImgError 必须是 no-op，不循环拉取。
    await h.loader.onImgError("data:image/jpeg;base64,REAL");
    await h.loader.onImgError(url);
    expect(h.calls).toHaveLength(1);
  });
});

describe("真图是终态", () => {
  it("真图不排任何重取", async () => {
    const h = harness([REAL]);
    await h.loader.load();
    expect(h.state.src).toBe("data:image/jpeg;base64,REAL");
    expect(h.timers).toHaveLength(0);
    expect(h.calls).toHaveLength(1);
  });
});

describe("占位图有界重取", () => {
  it("按 daemon 给的 retry_after_ms 排一次，到期可见即重取，拿到真图", async () => {
    const h = harness([placeholder(600000), REAL]);
    await h.loader.load();
    expect(h.state.src).toBe("data:image/jpeg;base64,GRAY");
    expect(h.timers.map((t) => t.ms)).toEqual([600000]);
    expect(h.calls).toHaveLength(1); // 到期前不重取
    await h.fire();
    expect(h.calls).toHaveLength(2);
    expect(h.calls[1]).toEqual({ method: "thumb.get", params: { hash: "abc", size: 256 } });
    expect(h.state.src).toBe("data:image/jpeg;base64,REAL");
  });

  it("重取回来仍是占位图就停，不排第二次", async () => {
    const h = harness([placeholder(5000), placeholder(5000)]);
    await h.loader.load();
    await h.fire();
    expect(h.calls).toHaveLength(2);
    expect(h.timers).toHaveLength(1);
    await h.fire();
    expect(h.calls).toHaveLength(2);
    expect(h.state.src).toBe("data:image/jpeg;base64,GRAY");
  });

  it("到期时不可见就等可见，不可见期间不发请求", async () => {
    const h = harness([placeholder(5000), REAL], { visible: false });
    await h.loader.load();
    await h.fire();
    expect(h.calls).toHaveLength(1);
    await h.becomeVisible();
    expect(h.calls).toHaveLength(2);
    expect(h.state.src).toBe("data:image/jpeg;base64,REAL");
  });

  it("retry_after_ms 缺省/为 0（未知资产、旧 daemon）不重取", async () => {
    for (const r of [placeholder(0), { jpeg_base64: "GRAY", placeholder: true }]) {
      const h = harness([r]);
      await h.loader.load();
      expect(h.timers).toHaveLength(0);
    }
  });

  it("卸载后取消挂起的重取", async () => {
    const h = harness([placeholder(5000), REAL]);
    await h.loader.load();
    h.loader.dispose();
    expect(h.timers[0].cancelled).toBe(true);
    h.timers[0].fn(); // 即使计时器仍被触发也不重取
    await h.flush();
    expect(h.calls).toHaveLength(1);
  });

  // 注（#2112，AGENTS.md 第 321 条）：原「调用报错立即显示失败灰块，不重取」已由 #2112
  // 升级为「瞬时 IPC 报错按 [500, 1500]ms 有限退避重试最多 2 次，仍失败才落灰块且不再轮询」。
  // 保留「有界、最终停在失败态不自旋」的原测试意图。
  it("瞬时 IPC 报错退避重试最多 2 次，成功即恢复真图，2 次皆败才落失败灰块且不再排定时器", async () => {
    // 1. 首次与第 1 次重试失败，第 2 次重试恢复真图
    const recover = harness([new Error("broken pipe"), new Error("too many open files"), REAL]);
    await recover.loader.load();
    expect(recover.state.failed).toBe(false);
    expect(recover.timers.map((t) => t.ms)).toEqual([500]);
    await recover.fire();
    expect(recover.state.failed).toBe(false);
    expect(recover.timers.map((t) => t.ms)).toEqual([500, 1500]);
    await recover.fire();
    expect(recover.calls).toHaveLength(3);
    expect(recover.state.failed).toBe(false);
    expect(recover.state.src).toBe("data:image/jpeg;base64,REAL");

    // 2. 连续 3 次（首拉 + 2 次重试）全失败才进入 failed 态，之后不再排第 3 次定时器
    const fail = harness([new Error("daemon down")]);
    await fail.loader.load();
    expect(fail.state.failed).toBe(false);
    expect(fail.timers.map((t) => t.ms)).toEqual([500]);
    await fail.fire();
    expect(fail.state.failed).toBe(false);
    expect(fail.timers.map((t) => t.ms)).toEqual([500, 1500]);
    await fail.fire();
    expect(fail.calls).toHaveLength(3);
    expect(fail.state.failed).toBe(true);
    expect(fail.timers).toHaveLength(2);
    await fail.fire();
    expect(fail.calls).toHaveLength(3);
  });

  it("瞬时报错重试到期时不可见则等可见，dispose 后取消重试", async () => {
    const h = harness([new Error("transient"), REAL], { visible: false });
    await h.loader.load();
    await h.fire();
    expect(h.calls).toHaveLength(1);
    await h.becomeVisible();
    expect(h.calls).toHaveLength(2);
    expect(h.state.src).toBe("data:image/jpeg;base64,REAL");

    const d = harness([new Error("transient"), REAL]);
    await d.loader.load();
    d.loader.dispose();
    expect(d.timers[0].cancelled).toBe(true);
    d.timers[0].fn();
    await d.flush();
    expect(d.calls).toHaveLength(1);
  });
});

describe("#551：服务恢复后失败态重取", () => {
  it("调用报错耗尽重试 → 灰块；retryFailed 后可见即重取一次，拿到真图", async () => {
    const h = harness([
      new Error("daemon unreachable"),
      new Error("daemon unreachable"),
      new Error("daemon unreachable"),
      REAL,
    ]);
    await h.loader.load();
    await h.exhaustIpcRetries();
    expect(h.state.failed).toBe(true);
    expect(h.calls).toHaveLength(3);
    h.loader.retryFailed();
    await h.flush();
    expect(h.calls).toHaveLength(4);
    expect(h.state.src).toBe("data:image/jpeg;base64,REAL");
    expect(h.state.failed).toBe(false);
  });

  it("不可见时等到可见才重取", async () => {
    const h = harness(
      [
        new Error("x"),
        new Error("x"),
        new Error("x"),
        REAL,
      ],
      { visible: true },
    );
    await h.loader.load();
    await h.exhaustIpcRetries();
    expect(h.state.failed).toBe(true);
    h.state.visible = false;
    h.loader.retryFailed();
    await h.flush();
    expect(h.calls).toHaveLength(3);
    await h.becomeVisible();
    expect(h.calls).toHaveLength(4);
    expect(h.state.src).toBe("data:image/jpeg;base64,REAL");
  });

  it("真图 / 占位图不受 retryFailed 影响（不重拉）", async () => {
    const real = harness([REAL]);
    await real.loader.load();
    real.loader.retryFailed();
    await real.flush();
    expect(real.calls).toHaveLength(1);

    const ph = harness([placeholder(0)]);
    await ph.loader.load();
    ph.loader.retryFailed();
    await ph.flush();
    expect(ph.calls).toHaveLength(1);
  });

  it("重复信号幂等：可见前连发两次只重取一次；dispose 后不重取", async () => {
    const h = harness([new Error("x"), new Error("x"), new Error("x"), REAL]);
    await h.loader.load();
    await h.exhaustIpcRetries();
    h.state.visible = false;
    h.loader.retryFailed();
    h.loader.retryFailed();
    await h.becomeVisible();
    expect(h.calls).toHaveLength(4);

    const d = harness([new Error("x"), new Error("x"), new Error("x"), REAL]);
    await d.loader.load();
    await d.exhaustIpcRetries();
    d.state.visible = false;
    d.loader.retryFailed();
    d.loader.dispose();
    await d.becomeVisible();
    expect(d.calls).toHaveLength(3);
  });

  it("重取仍失败就停在灰块，直到下一次恢复信号", async () => {
    const h = harness([
      new Error("x"),
      new Error("x"),
      new Error("x"),
      new Error("x"),
      new Error("x"),
      new Error("x"),
      REAL,
    ]);
    await h.loader.load();
    await h.exhaustIpcRetries();
    h.loader.retryFailed();
    await h.flush();
    await h.exhaustIpcRetries();
    expect(h.calls).toHaveLength(6);
    expect(h.state.src).toBe(null);
    expect(h.state.failed).toBe(true);
    await h.fire();
    expect(h.calls).toHaveLength(6);
    h.loader.retryFailed();
    await h.flush();
    expect(h.calls).toHaveLength(7);
    expect(h.state.src).toBe("data:image/jpeg;base64,REAL");
  });

  it("onSrc 透传 placeholder 标志，供 ThumbHash 仅在真实缩略图到达后隐藏", async () => {
    const events = [];
    const replies = [placeholder(500), REAL];
    let timers = [];
    const loader = createThumbLoader(
      {
        call: async () => replies.shift(),
        schedule: (_ms, fn) => {
          timers.push(fn);
          return () => {};
        },
        whenVisible: (fn) => {
          fn();
          return () => {};
        },
        onSrc: (s, meta) => events.push({ s, placeholder: Boolean(meta?.placeholder) }),
        onFailed: () => {},
      },
      { hash: SAMPLE_HASH, size: 256 },
    );
    await loader.load();
    expect(events[0]).toEqual({ s: "data:image/jpeg;base64,GRAY", placeholder: true });
    for (const fn of timers) fn();
    await new Promise((r) => setTimeout(r, 0));
    expect(events[1]).toEqual({ s: "data:image/jpeg;base64,REAL", placeholder: false });
  });
});
