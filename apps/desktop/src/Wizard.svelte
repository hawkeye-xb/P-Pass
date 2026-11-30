<script>
  import { invoke } from "@tauri-apps/api/core";
  import { Button } from "$lib/components/ui/button";
  import { errCodeLine, errMessage, t } from "$lib/i18n.js";
  import { createWizardFlow, stepBar } from "$lib/wizardFlow.js";

  // 向导主按钮较默认主按钮更宽，与 Windows 向导保持一致。
  const WIZARD_PRIMARY_WIDE = "px-[26px]";

  let { defaultDir, configuredLibraryDir, onDone } = $props();

  let view = $state({ step: 1, libraryDir: "", busy: false, error: "" });
  let power = $state(null); // {kind, minutes}
  const flow = createWizardFlow({
    defaultDir,
    configuredLibraryDir,
    onDone,
    onChange: (patch) => Object.assign(view, patch),
    beforeStep2: async () => {
      power = await invoke("power_hint");
    },
  });
  Object.assign(view, flow.snapshot());

  // 切步后将焦点移入新步骤标题（配合 tabindex="-1"），避免焦点掉回 body。
  let stepTitle = $state(null);
  $effect(() => {
    view.step;
    stepTitle?.focus();
  });

  // 独立的 busy/error 状态，避免连带置灰「继续」按钮。
  let sleepFixBusy = $state(false);
  let sleepFixError = $state(null);
  async function fixAutoSleep() {
    sleepFixBusy = true;
    sleepFixError = null;
    try {
      await invoke("disable_auto_sleep");
      power = await invoke("power_hint");
    } catch (e) {
      sleepFixError = errMessage(e, "ui.wizard_sleep_fix_failed_mac");
    } finally {
      sleepFixBusy = false;
    }
  }
</script>

<div class="mt-4 flex flex-col gap-[22px] rounded-xl border border-border bg-paper px-8 py-7">
  <div class="flex gap-2">
    {#each stepBar(view.step) as s}
      <span aria-current={s.state === "current" ? "step" : undefined}
        class="text-[13px] font-semibold {s.state === 'current' ? 'text-ink' : s.state === 'done' ? 'text-safe' : 'text-ink-40'}">
        {s.n}. {s.label}
      </span>
    {/each}
  </div>

  {#if view.error}
    <p role="alert" class="m-0 rounded-md bg-act-bg px-[14px] py-[10px] text-[15px] text-act">
      {view.error.text}<span class="mt-[2px] block text-[12px]">{errCodeLine(view.error)}</span>
    </p>
  {/if}

  {#if view.step === 1}
    <div class="flex flex-col gap-4">
      <h2 bind:this={stepTitle} tabindex="-1" class="m-0 font-serif text-[28px] font-normal leading-[1.3] outline-none focus-visible:ring-3 focus-visible:ring-ring">{t("ui.wizard_library_title")}</h2>
      <p class="m-0 text-[15px] leading-[1.7] text-ink-60">{t("ui.wizard_library_body_mac")}</p>
      <div class="flex items-center gap-[10px]">
        <code class="flex-1 rounded-xl bg-linen px-4 py-[13px] font-mono text-[14px] text-ink-60 break-all">{view.libraryDir}</code>
        <Button variant="secondary" class="flex-none" onclick={flow.chooseFolder}>{t("ui.wizard_change_folder")}</Button>
      </div>
      {#if view.libraryDir !== defaultDir}
        <Button variant="link" class="self-start" onclick={flow.useDefault} title={t("ui.wizard_use_default")}>↺ {t("ui.wizard_use_default")}</Button>
      {/if}
      <!-- TCC 保护目录（「桌面」「文稿」）会额外触发 macOS 权限弹窗。 -->
      <p class="m-0 rounded-xl bg-waiting-bg px-4 py-3 text-[13.5px] leading-[1.6] text-ink-60">{t("ui.wizard_library_tip_mac")}</p>
    </div>
    <div class="mt-auto flex items-center justify-between">
      <span></span>
      <Button class={WIZARD_PRIMARY_WIDE} disabled={!view.libraryDir || view.busy} onclick={flow.toStep2}>{t("ui.wizard_continue")}</Button>
    </div>
  {:else if view.step === 2}
    <div class="flex flex-col gap-4">
      <h2 bind:this={stepTitle} tabindex="-1" class="m-0 font-serif text-[28px] font-normal leading-[1.3] outline-none focus-visible:ring-3 focus-visible:ring-ring">{t("ui.wizard_sleep_title")}</h2>
      <p class="m-0 text-[15px] leading-[1.7] text-ink-60">{t("ui.wizard_sleep_body")}</p>
      {#if power?.kind === "never"}
        <div class="flex items-center gap-3 rounded-xl border border-border px-[18px] py-[14px]">
          <span class="h-[9px] w-[9px] flex-none rounded-full bg-safe"></span>
          <span class="flex-1 text-[15px] font-semibold">{t("ui.wizard_sleep_never")}</span>
          <span class="text-[13px] text-safe">✓ {t("ui.wizard_check_passed")}</span>
        </div>
      {:else if power?.kind === "sleeps"}
        <div class="flex flex-col gap-3 rounded-xl border border-border bg-waiting-bg px-[18px] py-[14px]">
          <div class="flex items-center gap-3">
            <span class="h-[9px] w-[9px] flex-none rounded-full bg-waiting"></span>
            <div class="flex-1">
              <p class="m-0 text-[15px] font-semibold">{t("ui.wizard_sleep_on")}</p>
              <p class="m-0 mt-[3px] text-[13px] leading-[1.5] text-ink-60">
                {t("ui.wizard_sleep_minutes", { n: power.minutes })}
              </p>
            </div>
          </div>
          <div class="flex items-center gap-[10px]">
            <Button size="compact" disabled={sleepFixBusy} onclick={fixAutoSleep}>
              {sleepFixBusy ? t("ui.wizard_sleep_fixing") : t("ui.wizard_sleep_fix")}
            </Button>
            <Button variant="secondary" size="compact" onclick={() => invoke("open_power_settings")}>{t("ui.wizard_open_power_settings")}</Button>
          </div>
          <p class="m-0 text-[13px] leading-[1.5] text-ink-60">{t("ui.wizard_sleep_fix_needs_password")}</p>
          {#if sleepFixError}
            <p role="alert" class="m-0 text-[13px] text-act">
              {sleepFixError.text}<span class="mt-[2px] block text-[12px]">{errCodeLine(sleepFixError)}</span>
            </p>
          {/if}
        </div>
      {:else}
        <p class="m-0 text-[13px] leading-[1.6] text-ink-40">{t("ui.wizard_power_unknown")}</p>
      {/if}
    </div>
    <div class="mt-auto flex items-center justify-between">
      <Button variant="link" onclick={flow.back}>‹ {t("ui.wizard_back")}</Button>
      <Button class={WIZARD_PRIMARY_WIDE} onclick={flow.toStep3}>{t("ui.wizard_continue")}</Button>
    </div>
  {:else if view.step === 3}
    <div class="flex flex-col gap-4">
      <h2 bind:this={stepTitle} tabindex="-1" class="m-0 font-serif text-[28px] font-normal leading-[1.3] outline-none focus-visible:ring-3 focus-visible:ring-ring">{t("ui.wizard_service_title")}</h2>
      <p class="m-0 text-[15px] leading-[1.7] text-ink-60">{t("ui.wizard_service_body")}</p>
      <!-- 启动 daemon 后系统会分别弹出开机自启通知与本地网络授权（显示进程名 ppf-daemon），拒绝直连后仍可经中继互通。 -->
      <div class="rounded-xl border border-border">
        <div class="flex gap-3 border-b border-divider px-[18px] py-[13px]">
          <span class="w-[120px] flex-none text-[14px] font-semibold text-ink-60">{t("ui.wizard_notice_only_label")}</span>
          <span class="text-[14px] leading-[1.5] text-ink-60">{t("ui.wizard_autostart_notice_mac")}</span>
        </div>
        <div class="flex gap-3 px-[18px] py-[13px]">
          <span class="w-[120px] flex-none text-[14px] font-semibold text-ink-60">{t("ui.wizard_allow_label")}</span>
          <span class="text-[14px] leading-[1.5] text-ink-60">{t("ui.wizard_local_network_mac")}</span>
        </div>
      </div>
    </div>
    <div class="mt-auto flex items-center justify-between">
      <Button variant="link" onclick={flow.back}>‹ {t("ui.wizard_back")}</Button>
      <Button class={WIZARD_PRIMARY_WIDE} disabled={view.busy} onclick={flow.finishSetup}>
        {view.busy ? t("ui.starting") : t("ui.wizard_finish")}
      </Button>
    </div>
  {/if}
</div>
