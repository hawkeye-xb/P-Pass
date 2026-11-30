// 首启向导共用状态机（工厂 + onChange 回调以脱离 Svelte 单测）。
// 前两步仅收集选择，第 3 步 finishSetup 才写配置并启动 daemon，避免中途退出留空库或提前弹本地网络授权。

import { invoke } from "@tauri-apps/api/core";

import { callDaemon } from "./daemonApi.js";
import { startupFailureKey } from "./daemonStartupError.js";
import { errMessage, t } from "./i18n.js";

/** 向导共三步。 */
export const WIZARD_STEP_COUNT = 3;

/** 就绪轮询：20 次 × 500ms = 10 秒（daemon 拉起来到能答 status 的上限）。 */
export const READY_POLLS = 20;
export const READY_POLL_MS = 500;

/**
 * 步骤条：每一步的编号、文案与状态（current / done / todo）。
 * @param {number} step 当前步骤（1 起）
 */
export function stepBar(step) {
  const labels = [
    t("ui.wizard_step_library"),
    t("ui.wizard_step_sleep"),
    t("ui.wizard_step_service"),
  ];
  return labels.map((label, i) => ({
    n: i + 1,
    label,
    state: step === i + 1 ? "current" : step > i + 1 ? "done" : "todo",
  }));
}

/**
 * @param {object} opts
 * @param {string} opts.defaultDir              新建库的默认目录
 * @param {string | null} [opts.configuredLibraryDir]  config 已指向的库（预填，防孤儿库）
 * @param {() => void} opts.onDone              第 3 步完成、服务就绪
 * @param {(patch: object) => void} opts.onChange  状态变化时给出变化的字段
 * @param {() => Promise<void>} [opts.beforeStep2]
 *        进第 2 步之前的钩子（macOS：读电源状态）。抛错 = 留在第 1 步并显示红条。
 */
export function createWizardFlow({
  defaultDir,
  configuredLibraryDir,
  onDone,
  onChange,
  beforeStep2,
}) {
  const state = {
    step: 1,
    libraryDir: configuredLibraryDir || defaultDir,
    busy: false,
    error: "",
  };

  function set(patch) {
    Object.assign(state, patch);
    onChange(patch);
  }

  async function chooseFolder() {
    try {
      const dir = await invoke("pick_library_dir", {
        title: t("ui.wizard_choose_folder_title"),
        fromDefault: true,
      });
      if (dir) set({ libraryDir: dir, error: "" });
    } catch (e) {
      set({ error: errMessage(e, "ui.wizard_save_failed") });
    }
  }

  async function useDefault() {
    try {
      await invoke("use_default_library_dir");
      set({ libraryDir: defaultDir, error: "" });
    } catch (e) {
      set({ error: errMessage(e, "ui.wizard_save_failed") });
    }
  }

  /** 第 1 → 2 步：只记住选择（目录在第 3 步「完成」时才写）。 */
  async function toStep2() {
    set({ error: "", busy: true });
    try {
      if (beforeStep2) await beforeStep2();
      set({ step: 2 });
    } catch (e) {
      set({ error: errMessage(e, "ui.wizard_save_failed") });
    } finally {
      set({ busy: false });
    }
  }

  /** 第 2 → 3 步。 */
  function toStep3() {
    set({ step: 3 });
  }

  function back() {
    set({ step: Math.max(1, state.step - 1) });
  }

  /** 第 3 步完成：写库位置 → 启动 daemon 并轮询就绪 → onDone()。 */
  async function finishSetup() {
    set({ error: "", busy: true });
    try {
      await invoke("write_config");
    } catch (e) {
      set({ step: 1, busy: false, error: errMessage(e, "ui.wizard_save_failed") });
      return;
    }
    try {
      await invoke("start_daemon");
      let ready = false;
      for (let i = 0; i < READY_POLLS; i++) {
        await new Promise((r) => setTimeout(r, READY_POLL_MS));
        try {
          await callDaemon("status");
          ready = true;
          break;
        } catch (_) {}
      }
      if (!ready) {
        let stderr = null;
        try {
          stderr = await invoke("daemon_startup_error");
        } catch (_) {}
        throw startupFailureKey(stderr) || "ui.wizard_daemon_not_started";
      }
      onDone();
    } catch (e) {
      set({ error: errMessage(e, "ui.wizard_start_failed") });
    } finally {
      set({ busy: false });
    }
  }

  return {
    /** 当前状态的快照（初值用；之后以 onChange 的 patch 为准）。 */
    snapshot: () => ({ ...state }),
    chooseFolder,
    useDefault,
    toStep2,
    toStep3,
    back,
    finishSetup,
  };
}
