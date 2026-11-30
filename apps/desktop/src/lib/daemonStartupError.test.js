import { describe, expect, it, vi } from "vitest";
import { startupFailureKey } from "./daemonStartupError.js";

// stderr 原文仅写 console，不暴露到界面；红条仅使用 daemon 识别出的原因 key。

describe("startupFailureKey", () => {
  it("daemon 认出的原因给 key，stderr 原文只进 console", () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    try {
      const detail =
        "migration: migration 12 was previously applied but is missing in the resolved migrations";
      expect(startupFailureKey({ key: "ui.startup_migration_guidance", detail })).toBe(
        "ui.startup_migration_guidance",
      );
      expect(warn).toHaveBeenCalledWith(expect.any(String), detail);
    } finally {
      warn.mockRestore();
    }
  });

  it("#1044：没有 key 就不猜——即使原文看起来像 migration 报错；未登记的 key 也不用", () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    try {
      const detail =
        "Error: migration: migration 2 was previously applied but is missing in the resolved migrations";
      expect(startupFailureKey({ key: null, detail })).toBeNull();
      expect(startupFailureKey({ key: "ui.never_registered", detail })).toBeNull();
      expect(startupFailureKey(null)).toBeNull();
    } finally {
      warn.mockRestore();
    }
  });
});
