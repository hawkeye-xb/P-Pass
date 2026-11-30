// @vitest-environment jsdom
// 向导完成阶段 daemon 启动失败提示渲染测试（验证具体原因优先于兜底文案且 stderr 不进界面）。
import { cleanup, render, screen, fireEvent } from "@testing-library/svelte";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import Wizard from "./Wizard.svelte";
import WizardWindows from "./WizardWindows.svelte";
import { setLocale } from "./lib/i18n.js";
import { daemonMethodOf } from "./lib/daemonApi.js";

setLocale("zh");

const DAEMON_STDERR =
  "migration: migration 2 was previously applied but is missing in the resolved migrations";
const STARTUP_ERROR = { key: "ui.startup_migration_guidance", detail: DAEMON_STDERR };
// daemon 认出 migration mismatch 时红条说的人话与错误代码。
const HUMAN = "P-Pass 版本太旧，无法打开现有照片库。请安装最新版本。";
const HUMAN_CODE = "错误代码：startup_migration_guidance";
// 只在 daemon 没认出原因时才该出现的兜底——它赢了就说明读原因那条路断了。
const FALLBACK = "备份没能启动。请再试一次。";
const FALLBACK_CODE = "错误代码：wizard_daemon_not_started";

const { invokeMock } = vi.hoisted(() => ({ invokeMock: vi.fn() }));

vi.mock("@tauri-apps/api/core", () => ({ invoke: invokeMock }));
vi.mock("@tauri-apps/plugin-dialog", () => ({ open: vi.fn() }));

/**
 * 一个「daemon 永远起不来」的桌面：start_daemon 说自己成功了，但之后每次
 * status 探活都失败——正是 launchd 把 daemon 拉起来又立刻崩掉的形状。
 */
function daemonNeverBecomesReady({ startupError }) {
  invokeMock.mockImplementation(async (cmd) => {
    switch (daemonMethodOf(cmd) ? "daemon" : cmd) {
      case "write_config":
        return null;
      case "power_hint":
        return { kind: "never" };
      case "start_daemon":
        return "resident";
      case "daemon":
        throw new Error("no daemon");
      case "daemon_startup_error":
        return startupError;
      default:
        throw new Error(`未预期的 command：${cmd}`);
    }
  });
}

/** 点一个按钮，并把它引发的那串 await 放完。 */
async function click(name) {
  await fireEvent.click(screen.getByRole("button", { name }));
  await vi.advanceTimersByTimeAsync(0);
}

/**
 * 从第 1 步一路点到"完成"，把 10 秒的就绪轮询（20 × 500ms）走完，
 * 返回渲染出来的那条红条的文本。
 */
async function runToStartupFailure(Component) {
  render(Component, {
    props: {
      defaultDir: "/Users/someone/Pictures/P-Pass",
      configuredLibraryDir: null,
      onDone: vi.fn(),
    },
  });

  await click("继续"); // 第 1 步 → 第 2 步（write_config + power_hint）
  await click("继续"); // 第 2 步 → 第 3 步
  await click("完成"); // finishSetup：start_daemon + 就绪轮询
  await vi.advanceTimersByTimeAsync(10_000);

  const bar = document.querySelector("p.text-act");
  expect(bar, "启动失败后必须渲染出一条红条").not.toBeNull();
  return bar.textContent;
}

describe.each([
  ["Wizard.svelte", Wizard],
  ["WizardWindows.svelte", WizardWindows],
])("%s：daemon 起不来时向导红条说的话", (_name, Component) => {
  beforeEach(() => {
    vi.useFakeTimers();
    invokeMock.mockReset();
  });
  afterEach(() => {
    // globals 没开 ⇒ testing-library 的自动清理不会注册，必须手动卸载，
    // 否则第二个用例会在上一个向导的 DOM 上找到两个「继续」。
    cleanup();
    vi.useRealTimers();
  });

  it("红条说 daemon 认出的原因并附错误代码，stderr 原文不进界面，兜底文案不许顶替", async () => {
    daemonNeverBecomesReady({ startupError: STARTUP_ERROR });

    const text = await runToStartupFailure(Component);

    // 已知故障要有人听得懂的解释，附上能对照日志的错误代码。
    expect(text).toContain(HUMAN);
    expect(text).toContain(HUMAN_CODE);
    // B13：原文只进 console。
    expect(text).not.toContain(DAEMON_STDERR);
    // M3 的判据：`startupFailureKey(stderr) ||` 被摘掉时，顶上来的就是它。
    expect(text).not.toContain(FALLBACK);
    // DESK-09 卡面原文：不许退化成"没有在 10 秒内就绪"这种什么都没说的话。
    expect(text).not.toContain("没有在 10 秒内就绪");
  });

  it("daemon 没认出原因时才轮到兜底文案（不许编一个错误原因）", async () => {
    // plist 不在 / 日志读不到 → 包装层如实返回 null。
    daemonNeverBecomesReady({ startupError: null });

    const text = await runToStartupFailure(Component);

    expect(text).toContain(FALLBACK);
    expect(text).toContain(FALLBACK_CODE);
    // 读不到就说读不到，不许把上一种情况的人话套上来。
    expect(text).not.toContain(HUMAN);
  });
});
