<script>
  import { reconcilePhotoWall } from "./photoWall.js";
  import { FALLBACK_REFRESH_MS, SELF_HEAL_COOLDOWN_MS } from "./lib/serviceTiming.js";
  import { shouldShowTrayHint, TRAY_HINT_SHOWN_KEY } from "./trayHint.js";
  import { loadPlatformUx, wizardVariant } from "./platformUx.js";
    import {
    serviceRecoveryAction,
    canStopService,
    isServiceRunning,
    isServiceRecovery,
    serviceStateActionKey,
    serviceStateFromEvent,
    serviceStateLabelKey,
  } from "./serviceState.js";
  import { invoke, convertFileSrc } from "@tauri-apps/api/core";
  import { callDaemon } from "./lib/daemonApi.js";
  import { createLibraryAlert, recheckLibrary } from "./lib/libraryMissing.js";
  import { homeBlocker } from "./lib/homeBlocker.js";
  import { restartOutcomeMessage } from "./lib/restartOutcome.js";
  import CircleAlertIcon from "@lucide/svelte/icons/circle-alert";
  import { getVersion } from "@tauri-apps/api/app";
  import { listen } from "@tauri-apps/api/event";
  import {
    confirm as confirmDialog,
    message as messageDialog,
  } from "@tauri-apps/plugin-dialog";
  import { check as checkUpdate } from "@tauri-apps/plugin-updater";
  import { openUrl } from "@tauri-apps/plugin-opener";
  import { openLibraryDir } from "./lib/openLibrary.js";
  import { runUpdate } from "./lib/updateFlow.js";
  import { UPDATE_CHECK_TIMEOUT_MS, verifiedUpdate } from "./lib/updateCommands.js";
  import {
    RELEASES_URL,
    updateFailureBodyKey,
    updateFailureBodyParams,
    updateFailureServiceKey,
  } from "./lib/updateFailure.js";
  import { onMount, onDestroy } from "svelte";
  import Wizard from "./Wizard.svelte";
  import WizardWindows from "./WizardWindows.svelte";
  import PhotoThumb from "./lib/PhotoThumb.svelte";
  import PhotoAlbums from "./lib/PhotoAlbums.svelte";
  import AlbumPicker from "./lib/AlbumPicker.svelte";
  import { Button } from "$lib/components/ui/button";
  import { Card } from "$lib/components/ui/card";
  import { Dialog } from "$lib/components/ui/dialog";
  import { Input } from "$lib/components/ui/input";
  import { onDigitsInput, onDigitsPaste } from "./lib/digitsField.js";
  import Loader2Icon from "@lucide/svelte/icons/loader-2";
  import { Toaster } from "$lib/components/ui/sonner";
  import { NavItem } from "$lib/components/ui/nav-item";
  import { toast } from "svelte-sonner";
  // 深路径 import 只打包用到的图标。
  import HouseIcon from "@lucide/svelte/icons/house";
  import ImageIcon from "@lucide/svelte/icons/image";
  import ImagesIcon from "@lucide/svelte/icons/images";
  import SmartphoneIcon from "@lucide/svelte/icons/smartphone";
  import ClockIcon from "@lucide/svelte/icons/clock";
  import SettingsIcon from "@lucide/svelte/icons/settings";
  import FolderOpenIcon from "@lucide/svelte/icons/folder-open";
  import PencilIcon from "@lucide/svelte/icons/pencil";
  import ExternalLinkIcon from "@lucide/svelte/icons/external-link";
  import { aboutLinks } from "./lib/aboutLinks.js";
  import { humanTime } from "./lib/humanTime.js";
  import { byActivity, deviceRow, overviewRows } from "./lib/deviceOverview.js";
  import { disconnectedClause, noDevicesText } from "./lib/deviceCounts.js";
  import { deviceGroups as deviceGroupsOf } from "./lib/deviceGroups.js";
  import { displayName } from "./lib/deviceDisplayName.js";
  import { OVERVIEW_CONTENT_PAD_X, overviewRowLimits } from "./lib/overviewLayout.js";
  import {
    pendingDialogText,
    pendingSubText,
    pendingAllowKey,
    pairResultName,
    isPairCode,
    normalizePairCode,
    pairConfirmToast,
    isKnownDevice,
  } from "./lib/pending.js";
  import { requestId, syncRequests, setPhase, removeRequest } from "./lib/pairRequests.js";
  import { qrPhase } from "./lib/pairQr.js";
  import { formatBytes, diskUsedPercent } from "./lib/formatBytes.js";
  import { externalDeleteNotice } from "./lib/externalDelete.js";
  import { auditActorParts, auditText, auditWho } from "./auditProjection.js";
  import {
    loadVideoViewer,
    loadVideoThumbnail,
    handleVideoError,
    handleVideoLoadedMetadata,
  } from "./lib/viewerVideo.js";
  import { createImageViewer } from "./lib/viewerImage.js";
  import { formatVideoDuration, resolveSourceDeviceNames } from "./lib/mediaMeta.js";
  import {
    createViewerZoom,
    VIEWER_MAX_SCALE,
    VIEWER_MIN_SCALE,
    viewerShortcutAction,
  } from "./lib/viewerZoom.js";
  import { t, errText, errMessage, errCodeLine, errKey, offersServiceRestart, getLocale, readLangPref, applyLangPref } from "./lib/i18n.js";

  // icon 仅在 <1080px 收起态显示，展开态只显示 label。
  const NAV = [
    { id: "overview", label: t("ui.nav_overview"), icon: HouseIcon },
    { id: "photos", label: t("ui.nav_photos"), icon: ImageIcon },
    { id: "albums", label: t("ui.nav_albums"), icon: ImagesIcon },
    { id: "devices", label: t("ui.nav_devices"), icon: SmartphoneIcon },
    { id: "log", label: t("ui.nav_log"), icon: ClockIcon },
    { id: "settings", label: t("ui.settings"), icon: SettingsIcon },
  ];
  const pageFromHash = () => {
    const m = (location.hash || "").match(/^#\/(overview|photos|albums|devices|log|settings)$/);
    return m ? m[1] : "overview";
  };
  let page = $state(pageFromHash());
  let focusedDeviceId = $state(null);
  let highlightedDeviceId = $state(null);
  let highlightDeviceTimer = null;
  function go(id) {
    if (relocLock) return;
    page = id;
    location.hash = `#/${id}`;
  }
  function goToDevice(nodeId) {
    if (relocLock) return;
    focusedDeviceId = nodeId;
    go("devices");
  }
  function onHashChange() {
    page = pageFromHash();
  }

  // 向导是否显示由 Rust 侧 wizard_state 裁决；platformUx 为 null 时向导延后渲染。
  let wizard = $state(null);
  let platformUx = $state(null);
  let starting = $state(false);
  // Windows NSIS 静默安装器会终止调用进程，install() 后的恢复语句可能不执行，
  // 因此自愈由 Rust 侧 `unreachable` 状态驱动并静默按冷却窗口重试。
  let lastSelfHealAttempt = 0;
  let selfHealRetry;

  // 设置页语言入口暂时隐藏，保留能力供恢复与契约测试使用。
  const LANG_OPTIONS = [
    { pref: "system", label: "ui.language_system" },
    { pref: "zh", label: "ui.language_zh" },
    { pref: "en", label: "ui.language_en" },
  ];
  const langPref = readLangPref();
  async function changeLanguage(pref) {
    if (pref === langPref) return;
    try {
      await applyLangPref(pref, { invoke, reload: () => location.reload() });
    } catch (e) {
      flashError(e, "ui.save_failed");
    }
  }

  // 序号防并发乱序：先发后到的旧 wizard_state 应答不得覆盖最新状态。
  let wizardSeq = 0;
  async function checkWizard() {
    const seq = ++wizardSeq;
    const next = await invoke("wizard_state");
    if (seq === wizardSeq) wizard = next;
  }

  async function stopService() {
    const yes = await confirmDialog(t("ui.stop_confirm_body"), {
      title: t("ui.stop_confirm_title"),
      kind: "warning",
    });
    if (!yes) return;
    try {
      await invoke("stop_daemon");
      flashMessage(t("ui.service_stopped"), "warning");
    } catch (e) {
      flashError(e, "ui.stop_failed");
    }
    await syncServiceState();
  }

  async function onServiceStopped(ev) {
    const err = ev?.payload;
    if (err) flashError(err, "ui.stop_failed");
    else flashMessage(t("ui.service_stopped"), "warning");
    await syncServiceState();
  }

  async function syncServiceState() {
    try {
      await checkWizard();
    } catch (_) {}
    await refresh();
  }

  async function startDaemonNow() {
    starting = true;
    try {
      await invoke("start_daemon");
    } catch (e) {
      flashError(e, "ui.start_failed");
    } finally {
      setTimeout(() => (starting = false), 3000);
    }
    try {
      await checkWizard();
    } catch (_) {}
    for (let i = 0; i < 10 && !isServiceRunning(serviceState); i++) {
      await new Promise((r) => setTimeout(r, 3000));
      await refresh();
    }
  }

  // 服务状态由 Rust 经 service-state 事件驱动；初始为 starting（daemon 与壳分进程），数据刷新不写此值。
  let serviceState = $state("starting");
  let serviceReason = $state(null);
  let status = $state(null);
  let devicesError = $state(null);
  // 互斥锁：防止并发 refresh 在 ack 完成前重复弹出同一条低空间通知。
  let lowSpaceNoticeBusy = false;
  async function showLowSpaceNotice(notice) {
    if (!notice || lowSpaceNoticeBusy) return;
    lowSpaceNoticeBusy = true;
    try {
      await invoke("notify_system", {
        title: t("ui.low_space_title"),
        body: t("ui.low_space_body", { free: formatBytes(notice.free_bytes ?? null) }),
      }).catch(() => {});
      await call("low_space.ack").catch(() => {});
    } finally {
      lowSpaceNoticeBusy = false;
    }
  }
  let devices = $state([]);
  let qrDataUrl = $state("");
  let qrText = $state("");
  let qrExpiresAt = $state(null);
  let qrNow = $state(Date.now());
  let qrAutoRefreshes = $state(0);
  let qrRefreshing = false;
  const qrState = $derived(qrPhase({ now: qrNow, expiresAt: qrExpiresAt, autoRefreshes: qrAutoRefreshes }));
  let pendingCount = $state(0);
  let pendingList = $state([]);

  let showPairModal = $state(false);
  let qrError = $state(null);
  let showConfirmModal = $state(false);
  let watermarks = $state({});
  let lastBackupOverallWire = $state(null);
  let auditEvents = $state([]);
  let auditError = $state(null);
  let version = $state("");
  // 拿到壳版本后立即补一次 refresh，使 daemon 能计算 shell_relation。
  getVersion()
    .then((v) => {
      version = v;
      void refresh();
    })
    .catch(() => {});
  let installedVersion = $state("");
  invoke("pending_shell_version")
    .then((v) => (installedVersion = v || ""))
    .catch(() => {});
  const shellVersion = $derived(version);
  const serviceVersion = $derived(status?.version || "");
  const shellRelation = $derived(status?.shell_relation ?? null);
  const versionsDiffer = $derived(!!shellRelation && shellRelation !== "same");
  const shellIsStale = $derived(!!installedVersion);
  let isTestBuild = $state(false);
  invoke("is_test_build")
    .then((v) => (isTestBuild = !!v))
    .catch(() => {});
  // 仅当壳比服务新且壳本身不是旧盘版本时，才提示「重启后台服务」（避免壳旧服务新时死循环）。
  const serviceIsStale = $derived(shellRelation === "shell_newer" && !shellIsStale);
  let nowMs = $state(Date.now());

  async function call(method, params = {}) {
    return await callDaemon(method, params);
  }

  function flashMessage(msg, tone = "success", description, action) {
    const opts = description || action ? { description, action } : undefined;
    if (tone === "error") toast.error(msg, opts);
    else if (tone === "warning") toast.warning(msg, opts);
    else toast.success(msg, opts);
  }

  function flashError(e, wrapperKey) {
    const m = errMessage(e, wrapperKey);
    const action = offersServiceRestart(m.key)
      ? { label: t("ui.restart_service"), onClick: () => restartDaemonProcess("recover") }
      : undefined;
    flashMessage(m.text, "error", errCodeLine(m), action);
  }

  const blocker = $derived(homeBlocker(serviceState, status, serviceReason));
  const relocLock = $derived(status?.relocating === true);

  const libraryAlert = createLibraryAlert(invoke, getLocale);
  let lastRelocateError = null;
  let lastRelocateLeftover = null;
  let libraryRecheckBusy = $state(false);
  async function recheckLibraryNow() {
    libraryRecheckBusy = true;
    try {
      if ((await recheckLibrary(callDaemon)) === "still_missing") {
        flashMessage(t("ui.library_missing_still"), "warning");
      }
    } catch (_) {
    } finally {
      libraryRecheckBusy = false;
    }
  }

  async function refresh() {
    try {
      status = await call("status", { shell_version: version });
      void showLowSpaceNotice(status.low_space_notice);
      libraryAlert.sync(status.library_missing);
      if (status.relocate_error && status.relocate_error !== lastRelocateError) {
        flashMessage(t("ui.relocate_failed", { err: errText(status.relocate_error) }), "error");
      }
      lastRelocateError = status.relocate_error ?? null;
      if (status.relocate_leftover && status.relocate_leftover !== lastRelocateLeftover) {
        flashMessage(t("ui.relocate_leftover", { dir: status.relocate_leftover }), "warning");
      }
      lastRelocateLeftover = status.relocate_leftover ?? null;
      pendingCount = status.pending_pairs ?? 0;
      let pendingKnown = false;
      try {
        const p = await call("pairing.pending", {});
        pendingList = (p.pending ?? []).map((x) =>
          typeof x === "string" ? { name: x } : x
        );
        pendingKnown = true;
      } catch (_) {
        pendingList = [];
      }
      const synced = syncRequests(pairRequests, pendingList);
      // 队列读不到时保留弹窗内带错误的块，避免连不上后台时把错误提示一起关掉。
      const keptOnError = pendingKnown
        ? []
        : pairRequests.filter((r) => pairErrors[r.id] && !synced.rows.some((x) => x.id === r.id));
      pairRequests = [...synced.rows, ...keptOnError];
      const liveIds = new Set(pairRequests.map((r) => r.id));
      if (Object.keys(pairErrors).some((id) => !liveIds.has(id))) {
        pairErrors = Object.fromEntries(Object.entries(pairErrors).filter(([id]) => liveIds.has(id)));
      }
      if (synced.added.length > 0) {
        showPairModal = false;
        // 同为 z-50 的查看器会压住确认弹窗，需先关闭（inert 与焦点由 Dialog 栈接管）。
        closePhotoViewer();
        showConfirmModal = true;
      }
      try {
        const d = await call("devices.list", { include_departed: true });
        devices = d.devices ?? [];
        lastBackupOverallWire = d.last_backup_overall ?? null;
        devicesError = null;
      } catch (e) {
        devicesError = errMessage(e);
      }
      nowMs = Date.now();
      try {
        const w = await call("device.watermarks");
        watermarks = Object.fromEntries((w.watermarks ?? []).map((x) => [x.node_id, x]));
      } catch (_) {}
      try {
        const au = await call("audit.list", { limit: 500, visibility: "user" });
        auditEvents = (au.events ?? []).slice().sort((x, y) => (y.ts ?? 0) - (x.ts ?? 0));
        auditError = null;
      } catch (e) {
        auditEvents = [];
        auditError = errMessage(e, "ui.log_load_failed");
      }
    } catch (e) {
      // 数据刷新失败只清计数，不改服务状态。
      status = null;
      void e;
    }
  }

  function exactTime(tsMs) {
    if (typeof tsMs !== "number" || !Number.isFinite(tsMs) || tsMs <= 0) return null;
    const d = new Date(tsMs);
    const p = (n) => String(n).padStart(2, "0");
    return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
  }

  // 删除警告仅存内存（时效 24h，重开后复现可接受，避免落盘迁移）。
  let deleteWarnDismissedAt = $state(0);
  const deleteWarning = $derived(
    externalDeleteNotice(auditEvents, nowMs, { dismissedAt: deleteWarnDismissedAt })
  );

  const visibleAudit = $derived(auditEvents);

  const DOT_BG = { idle: "bg-idle", act: "bg-act", safe: "bg-safe", wait: "bg-waiting" };

  let contentEl = $state(null);
  let overviewGridEl = $state(null);
  let overviewBackupEl = $state(null);
  let overviewActivityEl = $state(null);
  let contentHeight = $state(0);
  let contentWidth = $state(0);
  let gridAvailHeight = $state(null);
  let auditCapOverride = $state(null);
  let deviceCapOverride = $state(null);
  let lastOverviewSig = "";

  $effect(() => {
    const el = contentEl;
    if (!el) return;
    const updateSize = () => {
      contentHeight = el.clientHeight || 0;
      contentWidth = Math.max(0, (el.clientWidth || 0) - OVERVIEW_CONTENT_PAD_X);
    };
    updateSize();
    if (typeof ResizeObserver === "undefined") return;
    const ro = new ResizeObserver((entries) => {
      const rect = entries[0]?.contentRect;
      contentHeight = el.clientHeight || rect?.height || 0;
      contentWidth = rect?.width ?? Math.max(0, (el.clientWidth || 0) - OVERVIEW_CONTENT_PAD_X);
    });
    ro.observe(el);
    return () => ro.disconnect();
  });

  const overviewBaseLimits = $derived(
    overviewRowLimits({ contentWidth, contentHeight, gridAvailHeight }),
  );
  const isWideOverview = $derived(overviewBaseLimits.wide);
  const overviewDeviceLimit = $derived(
    deviceCapOverride === null
      ? overviewBaseLimits.deviceLimit
      : Math.max(1, Math.min(overviewBaseLimits.deviceLimit, deviceCapOverride)),
  );
  const overviewAuditLimit = $derived(
    auditCapOverride === null
      ? overviewBaseLimits.auditLimit
      : Math.max(1, Math.min(overviewBaseLimits.auditLimit, auditCapOverride)),
  );

  const lastBackupOverall = $derived(lastBackupOverallWire);
  const deviceGroups = $derived(deviceGroupsOf(devices, byActivity));
  const waterRows = $derived(overviewRows(devices, watermarks, nowMs, overviewDeviceLimit));
  const overviewAlertCount = $derived(
    devices.filter(
      (d) => d.removal === "none" && deviceRow(d, watermarks[d.node_id], nowMs).alert,
    ).length,
  );

  $effect(() => {
    if (page !== "overview" || !contentEl || !overviewGridEl) {
      gridAvailHeight = null;
      auditCapOverride = null;
      deviceCapOverride = null;
      lastOverviewSig = "";
      return;
    }

    const sig = [
      contentHeight,
      contentWidth,
      pairedCount,
      visibleAudit.length,
      devices.length,
      Boolean(lastBackupOverall),
      Boolean(deleteWarning),
      pendingCount,
      Boolean(updateFailure),
      getLocale(),
    ].join(":");
    if (sig !== lastOverviewSig) {
      lastOverviewSig = sig;
      if (auditCapOverride !== null || deviceCapOverride !== null) {
        auditCapOverride = null;
        deviceCapOverride = null;
        return;
      }
    }

    const clientH = contentEl.clientHeight;
    if (!clientH) return;

    const padBottom =
      Number.parseFloat(getComputedStyle(contentEl).paddingBottom) || 48;
    const contentRect = contentEl.getBoundingClientRect();
    const gridRect = overviewGridEl.getBoundingClientRect();
    if (gridRect.top > contentRect.top || gridRect.height > 0) {
      const gridTop = gridRect.top - contentRect.top + contentEl.scrollTop;
      const measuredAvail = Math.max(0, Math.floor(clientH - padBottom - gridTop));
      if (gridAvailHeight === null || Math.abs(measuredAvail - gridAvailHeight) > 1) {
        gridAvailHeight = measuredAvail;
      }
    }

    if (contentEl.scrollHeight > clientH) {
      const backupH = overviewBackupEl?.getBoundingClientRect().height ?? 0;
      const activityH = overviewActivityEl?.getBoundingClientRect().height ?? 0;
      const shownAuditCount = Math.min(visibleAudit.length, overviewAuditLimit);
      const shownDeviceCount = waterRows.shown.length;
      const canTrimAudit = overviewAuditLimit > 1 && shownAuditCount > 1;
      // overviewRows 始终置顶保留全部 alert 设备，降 cap 无法减少 alert 行
      const canTrimDevice =
        overviewDeviceLimit > 1 && shownDeviceCount > Math.max(1, overviewAlertCount);
      const stepAudit = () => {
        const nextLimit = Math.max(1, shownAuditCount - 1);
        if (nextLimit < overviewAuditLimit) {
          auditCapOverride = nextLimit;
          return true;
        }
        return false;
      };
      const stepDevice = () => {
        const nextLimit = Math.max(1, shownDeviceCount - 1);
        if (nextLimit < overviewDeviceLimit) {
          deviceCapOverride = nextLimit;
          return true;
        }
        return false;
      };

      if (overviewBaseLimits.wide) {
        if (canTrimAudit && activityH >= backupH && stepAudit()) {
          return;
        } else if (canTrimDevice && backupH >= activityH && stepDevice()) {
          return;
        } else if (canTrimAudit && stepAudit()) {
          return;
        } else if (canTrimDevice && stepDevice()) {
          return;
        }
      } else if (canTrimAudit && stepAudit()) {
        return;
      } else if (canTrimDevice && stepDevice()) {
        return;
      }
    }
  });

  $effect(() => {
    if (page !== "devices" || !focusedDeviceId) return;
    const id = focusedDeviceId;
    if (deviceGroups.length === 0) return;
    const target = Array.from(contentEl?.querySelectorAll("[data-device-id]") ?? []).find(
      (el) => el.getAttribute("data-device-id") === id,
    );
    if (!target) return;
    target.scrollIntoView?.({ block: "nearest", behavior: "smooth" });
    target.focus({ preventScroll: true });
    highlightedDeviceId = id;
    focusedDeviceId = null;
    clearTimeout(highlightDeviceTimer);
    highlightDeviceTimer = setTimeout(() => {
      if (highlightedDeviceId === id) highlightedDeviceId = null;
    }, 2500);
  });

  async function startPairing({ auto = false } = {}) {
    showPairModal = true;
    if (!auto) qrAutoRefreshes = 0;
    qrRefreshing = true;
    qrError = null;
    try {
      const r = await call("pairing.start");
      qrText = r.qr;
      qrExpiresAt = Number.isFinite(r.expires_at_ms) ? r.expires_at_ms : null;
      qrNow = Date.now();
      // 壳生成 SVG：npm qrcode 与 freezePrototype 冲突会白屏。
      const svg = await invoke("pair_qr_svg", { text: r.qr });
      qrDataUrl = "data:image/svg+xml;charset=utf-8," + encodeURIComponent(svg);
    } catch (e) {
      // 自动换码失败保留现有二维码直到过期，手动失败清掉旧码以露出错误提示。
      if (!auto) {
        qrDataUrl = "";
        qrText = "";
        qrExpiresAt = null;
      }
      if (!qrDataUrl) qrError = errMessage(e, "ui.pair_failed");
    } finally {
      qrRefreshing = false;
    }
  }

  // 每秒轮询并监听 visibilitychange：Mac 休眠或切后台时定时器会延迟，切回前台需立即判过期。
  function tickQr() {
    qrNow = Date.now();
    if (qrState === "refresh" && !qrRefreshing) {
      qrAutoRefreshes += 1;
      startPairing({ auto: true });
    }
  }
  $effect(() => {
    if (!showPairModal) return;
    const timer = setInterval(tickQr, 1000);
    document.addEventListener("visibilitychange", tickQr);
    return () => {
      clearInterval(timer);
      document.removeEventListener("visibilitychange", tickQr);
    };
  });

  function closePairModal() {
    showPairModal = false;
    qrError = null;
    qrDataUrl = "";
    qrText = "";
    qrExpiresAt = null;
    // 关闭弹窗即停止配对入口，收回未用令牌。
    call("pairing.stop").catch(() => {});
  }

  async function copyPairString() {
    if (!qrText) return;
    try {
      await navigator.clipboard.writeText(qrText);
      flashMessage(t("ui.pair_string_copied"));
    } catch {
    }
  }

  async function copyPairQuiet() {
    try {
      const r = qrText || (await call("pairing.start")).qr;
      qrText = r;
      await navigator.clipboard.writeText(r);
      flashMessage(t("ui.pair_string_copied"));
    } catch {
    }
  }

  let pairRequests = $state([]);
  let pairCodes = $state({});
  // 弹窗内「非码错」失败按申请 id 存（弹窗期间背景 inert，顶层 toast 读屏不可达）。
  let pairErrors = $state({});

  function closeConfirmModal() {
    showConfirmModal = false;
    pairRequests = pairRequests.filter((r) => r.phase !== "failed");
  }

  function clearPairError(id) {
    if (!(id in pairErrors)) return;
    const next = { ...pairErrors };
    delete next[id];
    pairErrors = next;
  }

  async function restartPairService(id) {
    if (await restartDaemonProcess("recover")) clearPairError(id);
  }

  function showQrAgain(id) {
    pairRequests = removeRequest(pairRequests, id);
    showConfirmModal = false;
    startPairing();
  }

  async function confirmPair(accept, item, code = null) {
    const id = requestId(item);
    const row = pairRequests.find((r) => r.id === id);
    if (row?.phase === "busy" || row?.phase === "failed") return;
    clearPairError(id);
    pairRequests = setPhase(pairRequests, id, "busy");
    try {
      // 显式传 node_id（重连设备改过名，队列里是手机自报名，不能按名字找）。
      const r = await call("pairing.confirm", {
        accept,
        node_id: item?.node_id,
        device_name: item?.name,
        code: accept ? code : null,
      });
      const shown = pairResultName(item, r);
      const toast = pairConfirmToast(accept, r, shown);
      flashMessage(t(toast.key, toast.params), toast.tone);
      pairRequests = removeRequest(pairRequests, id);
    } catch (e) {
      if (accept && errKey(e) === "ui.err_pair_code_wrong") {
        pairRequests = setPhase(pairRequests, id, "failed");
      } else if (showConfirmModal) {
        // 弹窗期间背景 inert，错误必须在弹窗内用 role="alert" 播报。
        pairErrors = { ...pairErrors, [id]: errMessage(e, "ui.confirm_failed") };
        pairRequests = setPhase(pairRequests, id, "input");
      } else {
        flashError(e, "ui.confirm_failed");
        pairRequests = setPhase(pairRequests, id, "input");
      }
    } finally {
      pairCodes = { ...pairCodes, [id]: "" };
    }
    await refresh();
  }

  async function revoke(nodeId, name) {
    const yes = await confirmDialog(t("ui.revoke_confirm_body", { name }), {
      title: t("ui.revoke_confirm_title"),
      kind: "warning",
    });
    if (!yes) return;
    try {
      await call("device.revoke", { node_id: nodeId });
      flashMessage(t("ui.revoked", { name }), "warning");
      await refresh();
    } catch (e) {
      flashError(e, "ui.revoke_failed");
    }
  }

  async function disconnectDevice(nodeId, name) {
    const yes = await confirmDialog(t("ui.disconnect_confirm_body", { name }), {
      title: t("ui.disconnect_confirm_title"),
      kind: "warning",
    });
    if (!yes) return;
    try {
      await call("device.disconnect", { node_id: nodeId });
      flashMessage(t("ui.device_disconnected", { name }), "warning");
      await refresh();
    } catch (e) {
      flashError(e, "ui.disconnect_failed");
    }
  }

  let renameTarget = $state(null); // { nodeId, name }
  let renameValue = $state("");

  function startRename(d) {
    renameTarget = { nodeId: d.node_id, name: d.name };
    renameValue = d.name;
  }

  async function commitRename() {
    const target = renameTarget;
    if (!target) return;
    const trimmed = renameValue.trim();
    renameTarget = null;
    if (!trimmed || trimmed === target.name) return;
    try {
      const r = await call("device.rename", {
        node_id: target.nodeId,
        name: trimmed,
      });
      toast.success(t("ui.rename_saved", { name: r.name ?? trimmed }));
      await refresh();
    } catch (e) {
      flashError(e, "ui.rename_failed");
    }
  }

  async function openLibrary() {
    try {
      await openLibraryDir({ reveal: () => invoke("reveal_library") });
    } catch (e) {
      flashError(e, "ui.open_failed");
    }
  }

  async function openDeviceFolder(nodeId) {
    try {
      await invoke("reveal_device_folder", { node_id: nodeId });
    } catch (e) {
      flashError(e, "ui.device_open_folder_failed");
    }
  }

  async function chooseFolder() {
    const dir = await invoke("pick_library_dir", {
      title: t("ui.change_title"),
      fromDefault: false,
    });
    if (!dir) return;
    let check;
    try {
      check = await invoke("relocate_library", { dryRun: true });
    } catch (e) {
      flashError(e, "ui.save_failed");
      return;
    }
    const body = [t("ui.change_body", { dir: check?.to ?? dir })];
    if (check?.non_empty) body.push(t("ui.change_target_not_empty"));
    const yes = await confirmDialog(body.join("\n\n"), {
      title: t("ui.change_title"),
      kind: "warning",
    });
    if (!yes) return;
    try {
      await invoke("relocate_library", { dryRun: false });
      flashMessage(t("ui.change_saved", { dir: check?.to ?? dir }));
    } catch (e) {
      flashError(e, "ui.save_failed");
    }
  }

  // DESK-10: 导出走桌面壳本地组装的 export_logs_bundle（daemon 不可用时仍需导出）。
  let exportingLogs = false;
  async function exportLogs() {
    if (exportingLogs) return;
    exportingLogs = true;
    try {
      const r = await invoke("export_logs_bundle");
      if (!r) return;
      flashMessage(t("ui.logs_exported", { path: r.zip }));
    } catch (e) {
      flashError(e, "ui.export_failed");
    } finally {
      exportingLogs = false;
    }
  }

  async function onHiddenToTray() {
    let shown = null;
    try {
      shown = localStorage.getItem(TRAY_HINT_SHOWN_KEY);
    } catch {
    }
    if (!shouldShowTrayHint(await loadPlatformUx(), shown)) return;
    try {
      localStorage.setItem(TRAY_HINT_SHOWN_KEY, "1");
    } catch {
    }
    await messageDialog(
      t("ui.tray_hint_body"),
      { title: t("ui.tray_hint_title"), kind: "info" },
    );
  }

  let timer;
  let unlisten;
  let unlistenTray;
  let unlistenStopped;
  let unlistenExportLogs;
  let unlistenKernel;
  let unlistenServiceState;
  let kernelPhase = $state("idle");
  function onKernelPhase(ev) {
    kernelPhase = ev?.payload || "idle";
    if (kernelPhase === "done" || kernelPhase === "failed") refresh();
  }
  onMount(() => {
    invoke("set_tray_locale", { lang: getLocale() }).catch(() => {});
    loadPlatformUx()
      .then((ux) => (platformUx = ux))
      .catch((e) => console.warn("[platform_ux] unavailable:", e));
    checkWizard();
    refresh().then(() => checkForUpdate(false));
    timer = setInterval(refresh, FALLBACK_REFRESH_MS);
    listen("daemon-event", onDaemonEvent).then((f) => (unlisten = f));
    listen("hidden-to-tray", onHiddenToTray).then((f) => (unlistenTray = f));
    listen("service-stopped", onServiceStopped).then((f) => (unlistenStopped = f));
    listen("export-logs-requested", exportLogs).then((f) => (unlistenExportLogs = f));
    // 先挂监听再读初始值，避免监听就绪前漏掉状态转换事件。
    listen("kernel-convergence", onKernelPhase).then((f) => (unlistenKernel = f));
    invoke("kernel_convergence_phase")
      .then((p) => (kernelPhase = p || "idle"))
      .catch(() => {});
    loadUpdateFailure();
    listen("service-state", (ev) => applyServiceState(serviceStateFromEvent(ev?.payload), ev?.payload?.reason)).then(
      (f) => (unlistenServiceState = f),
    );
    invoke("service_state")
      .then((s) => applyServiceState(s?.state, s?.reason))
      .catch(() => {});
    window.addEventListener("hashchange", onHashChange);
  });
  onDestroy(() => {
    clearInterval(timer);
    clearTimeout(selfHealRetry);
    clearTimeout(highlightDeviceTimer);
    unlisten?.();
    unlistenTray?.();
    unlistenStopped?.();
    unlistenExportLogs?.();
    unlistenKernel?.();
    unlistenServiceState?.();
    window.removeEventListener("hashchange", onHashChange);
  });

  function onDaemonEvent(ev) {
    const name = ev?.payload?.event;
    if (!name) return;
    if (name === "albums.changed" || name === "timeline.invalidated") albumsRevision++;
    if (
      name === "activity.appended" ||
      name === "device.changed" ||
      name === "timeline.invalidated"
    ) {
      syncPhotosWallIncremental();
    }
    refresh();
  }

  function resetPhotosWall() {
    photosGen++;
    photosLoaded = false;
    photos = [];
    photosNext = null;
  }

  function onServiceBackOnline() {
    albumsRevision++;
    if (photos.length > 0) syncPhotosWallIncremental();
    else resetPhotosWall();
    // 驱动停服期间失败的缩略图格子在可见时重取一次（不重建墙 DOM）。
    thumbServiceEpoch++;
  }
  let thumbServiceEpoch = $state(0);

  function applyServiceState(next, reason) {
    if (!next) return;
    const previous = serviceState;
    serviceState = next;
    serviceReason = reason ?? null;
    checkWizard().catch(() => {});
    if (next === "running") {
      clearTimeout(selfHealRetry);
      if (isServiceRecovery(previous, next)) onServiceBackOnline();
      refresh();
    } else if (next === "unreachable") {
      maybeSelfHeal();
    } else if (next === "stopped") {
      clearTimeout(selfHealRetry);
    }
  }

  async function maybeSelfHeal() {
    if (serviceState !== "unreachable") {
      clearTimeout(selfHealRetry);
      return;
    }
    clearTimeout(selfHealRetry);
    const now = Date.now();
    const wait = SELF_HEAL_COOLDOWN_MS - (now - lastSelfHealAttempt);
    if (wait > 0) {
      selfHealRetry = setTimeout(maybeSelfHeal, wait);
      return;
    }
    lastSelfHealAttempt = now;
    try {
      await invoke("self_heal_daemon");
    } catch (_) {
    }
    if (serviceState === "unreachable") {
      selfHealRetry = setTimeout(maybeSelfHeal, SELF_HEAL_COOLDOWN_MS);
    }
  }

  // 照片墙增量对账：重取当前前缀窗口（+1 页缓冲）并三向合并，避免清空重建 DOM。
  let photosSyncing = false;

  async function syncPhotosWallIncremental() {
    if (!photosLoaded || photosSyncing) return;
    photosSyncing = true;
    const gen = photosGen;
    try {
      const held = photos.length;
      const fresh = [];
      let cursor = null;
      let reachedEnd = false;
      const cap = held + PHOTOS_PAGE_SIZE;
      while (fresh.length < cap) {
        const r = await fetchPhotoPage(cursor);
        const items = r.items ?? [];
        fresh.push(...items);
        cursor = r.next ?? null;
        if (!cursor) {
          reachedEnd = true;
          break;
        }
        if (items.length === 0) break;
      }
      if (gen !== photosGen) return;
      const merged = reconcilePhotoWall(photos, fresh, reachedEnd);
      if (merged.added || merged.updated || merged.removed) {
        photos = merged.items;
        if (reachedEnd) photosNext = null;
      }
    } catch (_) {
    } finally {
      photosSyncing = false;
    }
  }

  // 更新状态机：idle → checking → (up-to-date | available → downloading → installing → installed → relaunching) | failed
  let updatePhase = $state("idle");
  let updateProgress = $state(null); // 0..100；null = 总长未知
  let updateError = $state(null);
  let pendingVersion = $state("");
  const updateBusy = $derived(
    updatePhase === "checking" ||
      updatePhase === "downloading" ||
      updatePhase === "installing" ||
      updatePhase === "relaunching"
  );

  let updateFailure = $state(null);

  async function loadUpdateFailure() {
    try {
      const s = await invoke("update_failure_state");
      if (s?.failed) updateFailure = s;
    } catch (e) {
      console.warn("[updater] update_failure_state failed:", e);
    }
  }

  async function clearUpdateFailureMarker() {
    try {
      await invoke("clear_update_failure");
    } catch (e) {
      console.warn("[updater] clear_update_failure failed:", e);
    }
  }

  async function retryFailedUpdate() {
    await clearUpdateFailureMarker();
    updateFailure = null;
    await checkForUpdate(true);
  }

  async function dismissUpdateFailure() {
    await clearUpdateFailureMarker();
    updateFailure = null;
  }

  async function openManualDownload() {
    try {
      await openUrl(RELEASES_URL);
    } catch (e) {
      console.warn("[updater] open releases page failed:", e);
    }
  }

  async function openAboutLink(url) {
    try {
      await openUrl(url);
    } catch (e) {
      console.warn("[about] open external link failed:", url, e);
      flashMessage(t("ui.about_open_failed"), "warning");
    }
  }

  async function relaunchShellNow() {
    updateError = null;
    updatePhase = "relaunching";
    try {
      await invoke("relaunch_shell");
    } catch (e) {
      updatePhase = "installed";
      flashMessage(t("ui.update_relaunch_failed"), "warning");
      console.warn("[updater] relaunch_shell failed:", e);
    }
  }

  let restartingService = $state(false);
  async function restartDaemonProcess(purpose = "update") {
    if (restartingService) return false;
    const yes = await confirmDialog(t("ui.restart_service_confirm_body"), {
      title: t("ui.restart_service_confirm_title"),
      kind: "warning",
    });
    if (!yes) return false;
    restartingService = true;
    try {
      const m = restartOutcomeMessage(await invoke("restart_daemon_process"), purpose);
      flashMessage(t(m.key, m.params), m.tone);
      return true;
    } catch (e) {
      flashError(e, "ui.restart_service_failed");
      return false;
    } finally {
      restartingService = false;
    }
  }

  async function checkForUpdate(manual = true) {
    if (updateBusy) return;
    updateError = null;
    updateProgress = null;
    updatePhase = "checking";
    let update;
    try {
      update = await checkUpdate({ timeout: UPDATE_CHECK_TIMEOUT_MS });
    } catch (e) {
      // 检查失败单独置 failed，不伪装成 up-to-date。
      console.warn("[updater] check failed:", e);
      updatePhase = "failed";
      updateError = errMessage(e, "ui.update_failed");
      return;
    }
    if (!update) {
      updatePhase = "up-to-date";
      return;
    }
    pendingVersion = update.version;
    updatePhase = "available";
    const ok = await confirmDialog(t("ui.update_available", { version: update.version }), {
      title: "P-Pass",
      okLabel: t("ui.update_install_btn"),
      cancelLabel: t("ui.update_cancel_btn"),
    });
    if (!ok) {
      updatePhase = "idle";
      return;
    }
    try {
      await runUpdate({
        update: verifiedUpdate(update),
        pauseDaemon: () => invoke("pause_daemon_for_update"),
        selfHeal: () => invoke("resume_after_failed_update"),
        onPhase: (p) => (updatePhase = p),
        onProgress: (pct) => (updateProgress = pct),
        warn: (m, e) => console.warn("[updater]", m, e),
      });
      await messageDialog(t("ui.update_installed"), {
        title: "P-Pass",
        kind: "info",
        // message 的 okLabel 已弃用，用 buttons。
        buttons: { ok: t("ui.update_restart_btn") },
      });
      updatePhase = "installed";
      await relaunchShellNow();
    } catch (e) {
      const msg = String(e);
      console.warn("[updater] update failed:", e);
      updatePhase = "failed";
      updateError = errMessage("ui.update_failed");
      let key = "ui.update_failed";
      try {
        key = await invoke("update_failure_key", { message: msg });
      } catch (_) {}
      updateError = errMessage(key, "ui.update_failed");
      flashError(key, "ui.update_failed");
    }
  }

  const pairedCount = $derived(status?.paired_devices ?? 0);
  const disconnectedCount = $derived(status?.disconnected_devices ?? 0);
  const diskFree = $derived(formatBytes(status?.disk_free_bytes ?? null));
  const diskTotal = $derived(formatBytes(status?.disk_total_bytes ?? null));
  const diskPct = $derived(
    diskUsedPercent(status?.disk_free_bytes ?? null, status?.disk_total_bytes ?? null)
  );
  const photoCount = $derived(
    typeof status?.photo_count === "number" && Number.isFinite(status.photo_count)
      ? status.photo_count
      : null
  );

  const photoSources = $derived(
    typeof status?.photo_sources === "number" && Number.isFinite(status.photo_sources)
      ? status.photo_sources
      : null
  );
  const PHOTOS_PAGE_SIZE = 60;
  let photoDevice = $state("");
  let albumsRevision = $state(0);
  let albumPickerOpen = $state(false);
  let viewerAlbum = $state(null);
  let viewerRemovingFromAlbum = $state(false);
  let viewerList = $state([]);
  let viewerSourceDevices = $state(null);
  let viewerZoomScale = $state(VIEWER_MIN_SCALE);
  let viewerViewportEl = $state(null);
  let viewerImgEl = $state(null);
  let viewerZoom = null;
  let photos = $state([]);

  const viewerIndex = $derived(
    photoViewer ? viewerList.findIndex((it) => it.hash === photoViewer.hash) : -1
  );
  const viewerHasPrev = $derived(viewerIndex > 0);
  const viewerHasNext = $derived(viewerIndex >= 0 && viewerIndex < viewerList.length - 1);
  const viewerSourceNames = $derived(
    resolveSourceDeviceNames(photoViewer, viewerSourceDevices, devices)
  );
  const viewerImageActive = $derived(
    Boolean(photoViewer && !viewerVideoSrc && (imageFrame?.src || viewerSrc))
  );

  function openPhotoViewer(item, album = null, list = null) {
    viewerAlbum = album?.kind === "shared" ? album : null;
    viewerList = Array.isArray(list) && list.length > 0 ? list : photos;
    photoViewer = item;
  }

  function closePhotoViewer() {
    photoViewer = null;
    viewerAlbum = null;
    viewerList = [];
  }

  function stepPhotoViewer(delta) {
    if (viewerIndex < 0) return;
    const next = viewerList[viewerIndex + delta];
    if (next) photoViewer = next;
  }

  function onViewerKeydown(event) {
    if (!photoViewer) return;
    const action = viewerShortcutAction(event);
    if (!action) return;
    if (action === "prev" && viewerHasPrev) {
      event.preventDefault();
      stepPhotoViewer(-1);
    } else if (action === "next" && viewerHasNext) {
      event.preventDefault();
      stepPhotoViewer(1);
    } else if (action === "zoom-in" && viewerZoom) {
      event.preventDefault();
      viewerZoom.zoomIn();
    } else if (action === "zoom-out" && viewerZoom) {
      event.preventDefault();
      viewerZoom.zoomOut();
    } else if (action === "reset" && viewerZoom) {
      event.preventDefault();
      viewerZoom.reset();
    }
  }

  async function removeViewerPhotoFromAlbum() {
    if (!photoViewer || !viewerAlbum || viewerRemovingFromAlbum) return;
    viewerRemovingFromAlbum = true;
    try {
      const result = await call("album.remove_items", {
        album_id: viewerAlbum.album_id,
        hashes: [photoViewer.hash],
      });
      if (result.snapshot_pending) warnAlbumSnapshot();
      albumsRevision++;
      flashMessage(t("ui.album_removed"));
      closePhotoViewer();
    } catch (_) {
      flashMessage(t("ui.album_write_failed"), "error");
    } finally {
      viewerRemovingFromAlbum = false;
    }
  }

  function fetchPhotoPage(cursor) {
    return call("timeline.page", { cursor, limit: PHOTOS_PAGE_SIZE, ...(photoDevice ? { device_id: photoDevice } : {}) });
  }

  function selectPhotoDevice(event) {
    photoDevice = event.currentTarget.value;
    resetPhotosWall();
  }

  function confirmAlbumDelete(name) {
    return confirmDialog(t("ui.album_delete_body", { name }), {
      title: t("ui.album_delete"), kind: "warning", okLabel: t("ui.album_delete"),
    });
  }

  function warnAlbumSnapshot() {
    flashMessage(t("ui.album_snapshot_pending"), "warning");
  }

  function onAlbumAdded(added) {
    albumsRevision++;
    flashMessage(t(added ? "ui.album_added" : "ui.album_already_added"));
  }
  let photosNext = $state(null);
  let photosLoading = $state(false);
  let photosLoaded = $state(false);
  let photosGen = 0; // 代际比较：防止 resetPhotosWall 前发出的过期请求写回
  let sentinelEl = $state(null);
  let photoViewer = $state(null);
  let viewerSrc = $state(null);
  let imageFrame = $state.raw(null);
  let imageViewer;
  let viewerHasOriginal = $state(false);
  let viewerVideoSrc = $state(null);
  let viewerFailed = $state(false);
  let viewerVideoGen = 0; // 不可变代际快照，防迟到 video 错误覆盖新 viewer
  let viewerVideoToken = $state(null);

  async function loadPhotosPage() {
    if (photosLoading || !photosNext) return;
    photosLoading = true;
    const gen = photosGen;
    try {
      const r = await fetchPhotoPage(photosNext);
      if (gen !== photosGen) return;
      photos = photos.concat(r.items ?? []);
      photosNext = r.next ?? null;
    } catch (_) {
      if (gen === photosGen) photosNext = null;
    } finally {
      photosLoading = false;
      if (gen === photosGen) photosLoaded = true;
    }
  }

  $effect(() => {
    if (page !== "photos") return;
    if (!photosLoaded && !photosLoading) {
      photosLoading = true;
      const gen = photosGen;
      fetchPhotoPage(null)
        .then((r) => {
          if (gen !== photosGen) return;
          photos = r.items ?? [];
          photosNext = r.next ?? null;
        })
        .catch(() => {
          if (gen === photosGen) photosNext = null;
        })
        .finally(() => {
          photosLoading = false;
          // 过期拉取不置 photosLoaded，以便 photosLoading 落下后本 $effect 按新代际重拉。
          if (gen === photosGen) photosLoaded = true;
        });
    }
    if (sentinelEl) {
      const io = new IntersectionObserver(
        (entries) => {
          if (entries[0].isIntersecting) loadPhotosPage();
        },
        { rootMargin: "400px" }
      );
      io.observe(sentinelEl);
      return () => io.disconnect();
    }
  });

  // 按本地零点时间戳算周边界，保证跨月/跨年时本周分组正确（taken_at 为秒）。
  function photoDayBounds(now) {
    const startOfToday = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
    const DAY = 86400000;
    const weekStart = startOfToday - (((now.getDay() + 6) % 7) * DAY);
    const monthStart = new Date(now.getFullYear(), now.getMonth(), 1).getTime();
    return { today: startOfToday, yesterday: startOfToday - DAY, week: weekStart, month: monthStart };
  }
  function photoGroupKey(tsSec, b) {
    const ms = tsSec * 1000;
    if (ms >= b.today) return "today";
    if (ms >= b.yesterday) return "yesterday";
    if (ms >= b.week) return "week";
    if (ms >= b.month) return "month";
    return "earlier";
  }
  const photoGroups = $derived.by(() => {
    const bounds = photoDayBounds(new Date(nowMs));
    const groups = [
      { key: "today", label: t("ui.photos_today"), items: [] },
      { key: "yesterday", label: t("ui.photos_yesterday"), items: [] },
      { key: "week", label: t("ui.photos_week"), items: [] },
      { key: "month", label: t("ui.photos_month"), items: [] },
      { key: "earlier", label: t("ui.photos_earlier"), items: [] },
    ];
    for (const item of photos) {
      groups.find((g) => g.key === photoGroupKey(item.taken_at, bounds)).items.push(item);
    }
    return groups.filter((g) => g.items.length > 0);
  });

  const photoIndex = $derived(new Map(photos.map((p, i) => [p.hash, i + 1])));
  function photoName(item) {
    if (!item) return "";
    const n = photoIndex.get(item.hash);
    const at = typeof item.taken_at === "number" && item.taken_at > 0 ? exactTime(item.taken_at * 1000) : null;
    return (
      t("ui.photo_view_large") +
      (at ? ` · ${at}` : "") +
      (n ? ` · ${n}` : "")
    );
  }

  $effect(() => {
    const v = photoViewer;
    viewerSrc = null;
    imageFrame = null;
    albumPickerOpen = false;
    viewerHasOriginal = false;
    viewerSourceDevices = null;
    viewerZoomScale = VIEWER_MIN_SCALE;
    viewerVideoSrc = null;
    viewerVideoToken = null;
    viewerFailed = false;
    if (!v) return;
    let cancelled = false;
    const isCancelled = () => cancelled;
    const isVideo = String(v.media_type || "").startsWith("video");
    if (isVideo) {
      viewerVideoGen += 1;
      viewerVideoToken = { gen: viewerVideoGen, hash: v.hash };
    }

    call("asset.path", { hash: v.hash }).then((result) => {
      if (cancelled) return;
      if (!isVideo) viewerHasOriginal = !!result?.path;
      if (Array.isArray(result?.source_devices)) {
        viewerSourceDevices = result.source_devices;
      }
    }).catch(() => {});

    if (isVideo) {
      (async () => {
        const r = await loadVideoViewer(
          { invoke, call, convertFileSrc, isCancelled },
          { hash: v.hash }
        );
        if (isCancelled()) return;
        if (r.kind === "video") {
          viewerHasOriginal = true;
          viewerVideoSrc = r.src;
        } else if (r.kind === "thumb") {
          viewerSrc = r.src;
        } else {
          viewerFailed = true;
        }
      })();
    } else {
      imageViewer = createImageViewer({
        call,
        convertFileSrc,
        onChange: (frame) => { imageFrame = frame; },
        scheduleRetry: (ms, retry) => {
          const timer = setTimeout(retry, ms);
          return () => clearTimeout(timer);
        },
      }, v.hash);
      imageViewer.load();
    }
    return () => {
      cancelled = true;
      imageViewer?.dispose();
      imageViewer = null;
    };
  });

  $effect(() => {
    const img = viewerImgEl;
    const viewport = viewerViewportEl;
    if (!photoViewer || !img || viewerVideoSrc) {
      viewerZoomScale = VIEWER_MIN_SCALE;
      return;
    }
    const ctrl = createViewerZoom(img, {
      viewportEl: viewport,
      onScaleChange: (s) => {
        viewerZoomScale = s;
      },
    });
    viewerZoom = ctrl;
    return () => {
      ctrl.dispose();
      if (viewerZoom === ctrl) viewerZoom = null;
    };
  });

  async function originalAction(command, errorKey) {
    if (!viewerHasOriginal || !photoViewer) return;
    try {
      await invoke(command, { hash: photoViewer.hash });
    } catch (e) {
      flashError(e, errorKey);
    }
  }

  function applyVideoFallbackOutcome(out) {
    if (out === "ignored" || out.kind !== "applied") return;
    const r = out.result;
    if (r.kind === "thumb") {
      viewerVideoSrc = null;
      viewerSrc = r.src;
    } else {
      viewerFailed = true;
    }
  }

  function readVideoToken(el) {
    const rawGen = el?.dataset?.videoGen;
    const gen = rawGen != null ? Number(rawGen) : NaN;
    const hash = el?.dataset?.videoHash;
    if (!Number.isInteger(gen) || !hash) return null;
    return { gen, hash };
  }

  async function onVideoError(event) {
    const token = readVideoToken(event?.currentTarget);
    if (!token) return;
    const isActive = () =>
      viewerVideoToken?.gen === token.gen && viewerVideoToken?.hash === token.hash;
    const out = await handleVideoError({
      token,
      isActive,
      loadThumb: (h) => loadVideoThumbnail({ call, isCancelled: () => false }, { hash: h }),
    });
    applyVideoFallbackOutcome(out);
  }

  async function onVideoLoadedMetadata(event) {
    const el = event?.currentTarget;
    const token = readVideoToken(el);
    if (!token) return;
    const isActive = () =>
      viewerVideoToken?.gen === token.gen && viewerVideoToken?.hash === token.hash;
    const out = await handleVideoLoadedMetadata({
      token,
      videoWidth: Number(el?.videoWidth) || 0,
      videoHeight: Number(el?.videoHeight) || 0,
      isActive,
      loadThumb: (h) => loadVideoThumbnail({ call, isCancelled: () => false }, { hash: h }),
    });
    applyVideoFallbackOutcome(out);
  }
</script>

<Toaster position="top-right" />

<svelte:window onkeydown={onViewerKeydown} />

{#if wizard?.show_wizard}
  <div class="titlebar-drag-region wizard-titlebar-drag-region" aria-hidden="true"></div>
  <main class="wizard-shell" tabindex="-1">
    <header>
      <h1>P-Pass</h1>
    </header>

    {#if !platformUx}
    {:else if wizardVariant(platformUx) === "daemon-sleep"}
      <WizardWindows
        defaultDir={wizard.default_dir}
        configuredLibraryDir={wizard.configured_library_dir}
        onDone={() => { checkWizard(); refresh(); }}
      />
    {:else}
      <Wizard
        defaultDir={wizard.default_dir}
        configuredLibraryDir={wizard.configured_library_dir}
        onDone={() => { checkWizard(); refresh(); }}
      />
    {/if}
  </main>
{:else}
  <div class="titlebar-drag-region shell-titlebar-drag-region" aria-hidden="true"></div>
  <div class="shell" inert={relocLock}>
    <aside class="sidebar">
      <div class="brand">P-Pass</div>
      <nav>
        {#each NAV as n}
          <NavItem icon={n.icon} label={n.label} active={page === n.id} onclick={() => go(n.id)} />
        {/each}
      </nav>
      <!-- 收起态仅显示圆点，需保留 role="status" 与 aria-label 供读屏播报。 -->
      <div
        class="service-pill"
        class:ok={!blocker}
        class:bad={blocker?.tone === "act"}
        class:wait={blocker?.tone === "waiting"}
        role="status"
        aria-label={t(blocker ? blocker.pillKey : serviceStateLabelKey(serviceState))}
        title={t(blocker ? blocker.pillKey : serviceStateLabelKey(serviceState))}
        data-testid="service-pill"
      >
        <span class="dot"></span>
        <span class="service-label">{t(blocker ? blocker.pillKey : serviceStateLabelKey(serviceState))}</span>
      </div>
    </aside>

    <!-- tabindex="-1"：弹窗触发元素被移除时由 Dialog 兜底聚焦至此，不进 Tab 序。 -->
    <main class="content" data-page={page} tabindex="-1" bind:this={contentEl}>
      <div class="content-container">
      <h1 class="sr-only">P-Pass</h1>

      {#if updateFailure}
        <div
          class="mb-4 rounded-xl border border-act/30 bg-act-bg px-5 py-4"
          role="alert"
          data-testid="update-failure-banner"
        >
          <p class="m-0 text-[15px] font-semibold text-act">
            {t("ui.update_failed_banner_title")}
          </p>
          <p class="m-0 mt-1 text-[13.5px] leading-[1.6] text-ink-60">
            {t(updateFailureBodyKey(updateFailure), updateFailureBodyParams(updateFailure))}
            {" "}
            {t(updateFailureServiceKey(updateFailure, isServiceRunning(serviceState)))}
          </p>
          <p class="m-0 mt-1 text-[12.5px] leading-[1.6] text-ink-40">
            {t("ui.update_failed_manual_hint")}
          </p>
          <div class="mt-3 flex items-center gap-2">
            <Button class="h-[34px] px-4 text-[13px]" onclick={retryFailedUpdate}>
              {t("ui.update_retry")}
            </Button>
            <Button
              variant="secondary"
              class="h-[34px] px-4 text-[13px]"
              onclick={openManualDownload}
            >
              {t("ui.update_manual_download")}
            </Button>
            <Button variant="link" onclick={dismissUpdateFailure}>{t("ui.close")}</Button>
          </div>
        </div>
      {/if}

      {#if page === "overview"}
        <section class="page" data-testid="page-overview">
          <div class="flex flex-wrap items-start justify-between gap-[16px]">
            <div class="min-w-0 flex-1">
              {#if blocker}
                <h2
                  class="m-0 font-serif text-[32px] font-normal leading-[1.25] {blocker.tone === 'act' ? 'text-act' : blocker.tone === 'idle' ? 'text-ink' : 'text-waiting'}"
                  data-testid="blocker-headline"
                >
                  {t(blocker.headlineKey)}
                </h2>
              {:else}
                <h2 class="m-0 font-serif text-[32px] font-normal leading-[1.25] text-ink">
                  {#if photoCount !== null}{t("ui.overview_title_count", { n: photoCount })}{:else}{t("ui.overview_title")}{/if}
                </h2>
                {#if lastBackupOverall}
                  <p class="mt-[6px] text-[14px] text-ink-40">
                    {t("ui.overview_last_backup", { time: humanTime(lastBackupOverall.at, nowMs), name: lastBackupOverall.name })}
                  </p>
                {:else if pairedCount === 0}
                  <p class="mt-[6px] text-[14px] text-ink-40">
                    {t("ui.paired_count", { n: pairedCount })}{disconnectedClause(disconnectedCount)}{#if status?.removed_devices > 0}{t("ui.revoked_count", { n: status.removed_devices })}{/if}
                  </p>
                {/if}
              {/if}
            </div>
            {#if !blocker && pairedCount > 0}
              <Button variant="secondary" class="flex-none" onclick={() => startPairing()}>
                <span aria-hidden="true">+</span><span>{t("ui.add_device")}</span>
              </Button>
            {/if}
          </div>

          {#if !blocker && pairedCount > 0}
            <div
              class="flex flex-wrap items-center gap-x-[14px] gap-y-[6px] border-y border-divider py-[10px] text-[13px] text-ink-60"
              data-testid="overview-summary-strip"
            >
              <span>{t("ui.paired_count", { n: pairedCount })}{disconnectedClause(disconnectedCount)}{#if status?.removed_devices > 0}{t("ui.revoked_count", { n: status.removed_devices })}{/if}</span>
              {#if diskFree !== null && diskTotal !== null}
                <span class="text-border-strong" aria-hidden="true">|</span>
                <span>{t("ui.overview_disk_summary", { free: diskFree, total: diskTotal })}</span>
              {/if}
              <span class="text-border-strong" aria-hidden="true">|</span>
              {#if overviewAlertCount > 0}
                <button
                  type="button"
                  class="inline-flex cursor-pointer items-center gap-[6px] rounded-sm border-0 bg-transparent p-0 font-sans text-[13px] font-medium text-act outline-none hover:underline focus-visible:ring-3 focus-visible:ring-ring"
                  data-testid="overview-health-btn"
                  onclick={() => go("devices")}
                >
                  <span class="h-[8px] w-[8px] flex-none rounded-full bg-act"></span>
                  <span>{t("ui.overview_devices_attention", { n: overviewAlertCount })}</span>
                </button>
              {:else if devicesError}
                <span class="inline-flex items-center gap-[6px]">
                  <span class="h-[8px] w-[8px] flex-none rounded-full bg-act"></span>
                  <span class="font-medium text-act">{devicesError.text}</span>
                </span>
              {:else}
                <span class="inline-flex items-center gap-[6px]">
                  <span class="h-[8px] w-[8px] flex-none rounded-full bg-safe"></span>
                  <span class="text-ink-60">{t("ui.overview_health_ok")}</span>
                </span>
              {/if}
            </div>
          {/if}

          {#if !isServiceRunning(serviceState)}
            <Card
              variant={blocker?.tone === "act" ? "danger" : "default"}
              class="text-[16px] {blocker?.tone === 'waiting' ? 'border-waiting bg-waiting-bg' : ''}"
              role={blocker?.tone === "act" ? "alert" : "status"}
              data-testid="service-blocker"
            >
              {#if blocker?.tone !== "idle"}
                <p class="m-0 text-[13px] leading-[1.6] text-ink-40">
                  {#if serviceState === "starting"}
                    {t("ui.starting")}
                  {:else}
                    {t(serviceStateActionKey(serviceState))}
                  {/if}
                </p>
              {/if}
              {#if serviceRecoveryAction(serviceState) === "start"}
                <Button class="{blocker?.tone === 'idle' ? '' : 'mt-[12px]'} self-start" disabled={starting} onclick={startDaemonNow}>
                  {starting ? t("ui.starting") : t("ui.start_service")}
                </Button>
              {:else if serviceRecoveryAction(serviceState) === "restart"}
                <Button class="mt-[12px] self-start" disabled={restartingService} onclick={() => restartDaemonProcess("recover")} data-testid="blocker-restart">
                  {restartingService ? t("ui.restarting_service") : t("ui.restart_service")}
                </Button>
              {/if}
              {#if serviceRecoveryAction(serviceState) !== "restart" && blocker?.tone !== "idle"}
                <p class="text-[13px] leading-[1.6] text-ink-40">{t("ui.refresh_hint")}</p>
              {/if}
            </Card>
          {:else if status?.relocating}
            <Card class="border-waiting bg-waiting-bg text-[16px]" role="status" data-testid="relocating">
              <p class="m-0 text-[14px] leading-[1.6] text-ink">
                {#if status.relocate_total_bytes > 0}
                  {t("ui.relocating_progress", { done: formatBytes(status.relocate_done_bytes), total: formatBytes(status.relocate_total_bytes), to: status.relocate_to })}
                {:else}
                  {t("ui.relocating_to", { to: status.relocate_to })}
                {/if}
              </p>
            </Card>
          {:else if status?.library_missing}
            <Card variant="danger" class="text-[16px]" role="alert" data-testid="library-missing">
              <strong class="flex items-center gap-[8px] text-act">
                <CircleAlertIcon class="size-[18px] flex-none" aria-hidden="true" />{t("ui.library_missing_title")}
              </strong>
              <p class="m-0 whitespace-pre-line text-[14px] leading-[1.6] text-ink">{t("ui.library_missing_body", { dir: status.library_dir })}</p>
              {#if status.library_missing_picked > 0}
                <p class="m-0 text-[14px] leading-[1.6] text-ink" data-testid="library-missing-picked">{t("ui.library_missing_picked", { count: status.library_missing_picked })}</p>
              {/if}
              <Button class="mt-[12px] self-start" disabled={libraryRecheckBusy} onclick={recheckLibraryNow} data-testid="library-recheck">
                {t("ui.library_missing_recheck")}
              </Button>
            </Card>
          {:else}
            {#if pendingCount > 0 && !showConfirmModal}
              <div class="flex items-center gap-[16px] rounded-xl border border-border bg-waiting-bg px-[22px] py-[18px]">
                <div class="flex flex-1 flex-col gap-[3px]">
                  <strong class="text-[16px]">{t("diag.desktop.pairing")}</strong>
                  {#if pendingList.length > 0}
                    <span class="text-[14px] text-ink-60">{t(isKnownDevice(pendingList[0]) ? "ui.pending_banner_text_known" : "ui.pending_banner_text", { name: pendingList[0].name })}</span>
                  {:else}
                    <span class="text-[14px] text-ink-60">{t("ui.pending_pairs", { n: pendingCount })}</span>
                  {/if}
                </div>
                <div class="flex flex-none flex-wrap gap-[10px]">
                  <Button variant="secondary" disabled={pendingList.length === 0} onclick={() => confirmPair(false, pendingList[0])}>{t("ui.deny")}</Button>
                  <Button disabled={pendingList.length === 0} onclick={() => (showConfirmModal = true)}>{t("ui.pending_enter_code")}</Button>
                </div>
              </div>
            {/if}

            {#if deleteWarning}
              <div class="flex items-center gap-[16px] rounded-xl border border-border bg-act-bg px-[22px] py-[18px]">
                <div class="flex flex-1 flex-col gap-[3px]">
                  <span class="text-[14px] leading-[1.6] text-ink-60"
                    >{t("ui.library_delete_warn", { n: deleteWarning.count })}</span
                  >
                </div>
                <div class="flex flex-none">
                  <Button
                    variant="secondary"
                    onclick={() => (deleteWarnDismissedAt = deleteWarning.latestAt)}
                    >{t("ui.library_delete_warn_dismiss")}</Button
                  >
                </div>
              </div>
            {/if}

            {#if status !== null && !devicesError && pairedCount === 0}
              <Card class="max-w-[520px] gap-[12px] text-[16px]" data-testid="overview-empty-add">
                <h3 class="mb-0 text-[15px] font-semibold">{t("ui.add_first_device")}</h3>
                <p class="m-0 text-[13px] leading-[1.6] text-ink-40">{t("ui.add_device_body")}</p>
                {#if disconnectedCount > 0}
                  <p class="m-0 text-[13px] leading-[1.6] text-ink-40">{noDevicesText(disconnectedCount)}</p>
                {/if}
                <Button variant="primary" class="self-start" onclick={() => startPairing()}>{t("ui.generate_qr")}</Button>
                <Button variant="link" class="self-start" onclick={copyPairQuiet}>{t("ui.qr_fallback")}</Button>
                <Button
                  variant="link"
                  class="self-start text-[12.5px] font-normal text-ink-40 no-underline hover:text-ink hover:underline"
                  data-testid="mobile-download-empty"
                  onclick={() => openAboutLink("https://p-pass.hawkeye-xb.com")}
                >{t("ui.mobile_download_hint")}</Button>
              </Card>
            {:else}
              <div class="overview-grid" data-testid="overview-grid" bind:this={overviewGridEl}>
                <Card bind:ref={overviewBackupEl} class="min-w-0 text-[16px]" data-testid="overview-backup-card">
                  <h3 class="mb-[12px] text-[15px] font-semibold">{t("ui.backup_status")}</h3>
                  {#if devicesError}
                    <p class="m-0 mb-[10px] text-[13px] leading-[1.6] text-act" data-testid="devices-error">
                      {devicesError.text}<span class="mt-[2px] block text-[12px]">{errCodeLine(devicesError)}</span>
                    </p>
                  {/if}
                  <ul class="m-0 list-none p-0">
                    {#each waterRows.shown as { d, row }}
                      <li class="border-b border-divider last:border-b-0">
                        <button
                          type="button"
                          class="-mx-[10px] flex w-[calc(100%+20px)] cursor-pointer items-center gap-[12px] rounded-sm border-0 bg-transparent px-[10px] py-[12px] text-left font-sans transition-colors outline-none hover:bg-linen focus-visible:ring-3 focus-visible:ring-ring"
                          onclick={() => goToDevice(d.node_id)}
                        >
                          <span class="h-[9px] w-[9px] flex-none rounded-full {DOT_BG[row.dot]}"></span>
                          <div class="min-w-0 flex-1">
                            <div class="truncate text-[15px] font-semibold text-ink">{displayName(d)}</div>
                            <div class="mt-[2px] truncate text-[12.5px] {row.alert ? 'text-act' : 'text-ink-40'}">{row.sub}</div>
                          </div>
                          <span class="flex flex-none items-center gap-[8px] text-[13px] {row.alert ? 'text-act' : 'text-ink-40'}">
                            <span>{row.right}</span>
                            <span class="text-ink-40" aria-hidden="true">›</span>
                          </span>
                        </button>
                      </li>
                    {/each}
                  </ul>
                  {#if waterRows.moreOk > 0}
                    <Button variant="link" class="mt-[8px] self-start" onclick={() => go("devices")}
                      >{t("ui.water_more_ok", { n: waterRows.moreOk })} ›</Button
                    >
                  {/if}
                </Card>

                <section class="min-w-0 pt-[4px]" data-testid="overview-activity-card" bind:this={overviewActivityEl}>
                  <h3 class="m-0 mb-[10px] text-[13px] font-semibold tracking-[0.02em] text-ink-60">{t("ui.recent_activity")}</h3>
                  {#if visibleAudit.length === 0}
                    <p class="m-0 text-[13px] leading-[1.6] text-ink-40">{t("ui.no_activity")}</p>
                  {:else}
                    <ul class="m-0 flex list-none flex-col p-0 text-[13px] text-ink-60">
                      {#each visibleAudit.slice(0, overviewAuditLimit) as e (e.id)}
                        {@const at = humanTime(e.ts, nowMs)}
                        {@const actor = auditActorParts(e, devices)}
                        <li
                          class="flex items-center justify-between gap-[12px] border-b border-divider py-[9px] last:border-b-0"
                          title={auditWho(e, devices)}
                        >
                          <span class="min-w-0 flex-1 truncate">
                            <span class="text-ink-60">{actor.name}</span>{" "}
                            <span class="text-ink-40">{auditText(e)}</span>
                          </span>
                          {#if at}
                            <span class="flex-none whitespace-nowrap text-[12.5px] tabular-nums text-ink-40">{at}</span>
                          {/if}
                        </li>
                      {/each}
                    </ul>
                  {/if}
                  <Button variant="link" class="mt-[8px] self-start text-[13px]" onclick={() => go("log")}>{t("ui.all_activity")} ›</Button>
                </section>
              </div>
            {/if}
          {/if}
        </section>
      {:else if page === "devices"}
        <section class="page" data-testid="page-devices">
          <div class="lede">
            <h2 class="m-0 font-serif text-[28px] font-normal leading-[1.3]">{t("ui.nav_devices")}</h2>
            <p class="mt-[6px] text-[14px] text-ink-40">{t("ui.devices_paired_line", { n: pairedCount })}{disconnectedClause(disconnectedCount)}</p>
          </div>
          <Card size="flush" class="min-h-0 flex-1 overflow-y-auto">
            {#if devicesError}
              <p class="m-0 px-[22px] py-[18px] text-[13px] leading-[1.6] text-act" data-testid="devices-error">
                {devicesError.text}<span class="mt-[2px] block text-[12px]">{errCodeLine(devicesError)}</span>
              </p>
            {/if}
            {#if devices.length === 0}
              <p class="m-0 px-[22px] py-[18px] text-[13px] leading-[1.6] text-ink-40">{t("ui.no_devices")}</p>
            {:else}
              {#if deviceGroups.length === 0}
                <p class="m-0 px-[22px] py-[18px] text-[13px] leading-[1.6] text-ink-40">{t("ui.no_devices")}</p>
              {:else}
                {#each deviceGroups as group}
                  <h3 data-testid="device-group-{group.key}" class="px-[22px] pt-[14px] pb-[4px] text-[13px] font-semibold text-ink-60">{t(group.title)}</h3>
                  <ul>
                    {#each group.items as d}
                      {@const row = deviceRow(d, watermarks[d.node_id], nowMs)}
                    <li
                      data-device-id={d.node_id}
                      tabindex="-1"
                      data-highlighted={highlightedDeviceId === d.node_id ? "true" : undefined}
                      class="flex flex-wrap items-center gap-x-[14px] gap-y-[6px] border-b border-divider px-[22px] py-[18px] outline-none transition-colors last:border-b-0 {highlightedDeviceId === d.node_id ? 'bg-linen ring-2 ring-inset ring-ink/30' : ''}"
                    >
                      <span class="h-[9px] w-[9px] flex-none rounded-full {DOT_BG[row.dot]}"></span>
                      <!-- truncate 放在内层 span，避免外层设 overflow-hidden 裁掉 focus-visible:ring-3。 -->
                      <span class="flex flex-1 basis-[160px] flex-col items-start gap-[2px] min-w-[min(100%,160px)]">
                        {#if renameTarget?.nodeId === d.node_id}
                          <!-- NAME-01: 改名输入框 -->
                          <input
                            aria-label={t("ui.rename")}
                            class="w-full max-w-[260px] flex-none self-start rounded-sm border-[1.5px] border-border-strong bg-paper px-[6px] py-[2px] font-sans text-[16px] font-semibold text-ink focus:border-safe"
                            value={renameValue}
                            oninput={(e) => (renameValue = e.currentTarget.value)}
                            onkeydown={(e) => {
                              if (e.key === "Enter") commitRename();
                              else if (e.key === "Escape") renameTarget = null;
                            }}
                            onblur={commitRename}
                            autofocus
                          />
                        {:else}
                          <!-- self-start + justify-start 覆盖 Button 默认 justify-center 以钉死左对齐。 -->
                          <Button
                            variant="link"
                            class="group -ml-[6px] h-auto min-h-0 max-w-full min-w-0 flex-none self-start justify-start rounded-sm border-0 border-none px-[6px] py-[2px] text-left text-[16px] leading-[1.38] font-semibold text-ink no-underline hover:bg-linen hover:underline hover:underline-offset-[3px]"
                            title={t("ui.rename")}
                            onclick={() => startRename(d)}
                          ><span class="truncate">{displayName(d)}</span><PencilIcon size={13} aria-hidden="true" class="size-[13px] shrink-0 text-ink-40/70 transition-colors group-hover:text-ink" /></Button>
                        {/if}
                        {#if d.needs_update === "phone" || d.needs_update === "desktop"}
                          <span class="text-[12.5px] font-semibold text-act" data-testid="device-needs-update">
                            {t(d.needs_update === "phone" ? "ui.device_needs_update_phone" : "ui.device_needs_update_desktop")}
                          </span>
                        {/if}
                      </span>
                      <span
                        class="w-[76px] flex-none truncate font-mono text-[12.5px] text-ink-40"
                        title={d.node_id}
                      >#{d.node_id.slice(0, 8)}</span>
                      <span class="w-[168px] flex-none text-[13.5px] {row.alert ? 'text-act' : 'text-ink-40'}">{row.sub}</span>
                      <span class="w-[140px] flex-none text-[13.5px] {row.alert ? 'text-act' : 'text-ink-40'}">{row.right}</span>
                      <Button
                        variant="link"
                        class="h-auto min-h-0 flex-none rounded-sm border-0 border-none px-[4px] py-[8px] text-[13.5px] font-medium text-ink-60 no-underline hover:bg-linen hover:text-ink"
                        title={t("ui.device_open_folder")}
                        aria-label={`${t("ui.device_open_folder")} ${displayName(d)}`}
                        onclick={() => openDeviceFolder(d.node_id)}
                      ><FolderOpenIcon size={15} aria-hidden="true" class="size-[15px]" /><span>{t("ui.device_folder_btn")}</span></Button>
                      {#if group.key === "paired"}
                        <Button
                          variant="link"
                          class="h-auto min-h-0 rounded-sm border-0 border-none px-[4px] py-[8px] text-[13.5px] font-medium text-ink-40 no-underline hover:bg-act-bg hover:text-act focus-visible:bg-act-bg focus-visible:text-act"
                          aria-label={`${t("ui.disconnect")} ${displayName(d)}`}
                          onclick={() => disconnectDevice(d.node_id, displayName(d))}
                        >{t("ui.disconnect")}</Button>
                      {:else}
                        <Button
                          variant="link"
                          class="h-auto min-h-0 rounded-sm border-0 border-none px-[4px] py-[8px] text-[13.5px] font-medium text-ink-40 no-underline hover:bg-act-bg hover:text-act focus-visible:bg-act-bg focus-visible:text-act"
                          aria-label={`${t("ui.remove")} ${displayName(d)}`}
                          onclick={() => revoke(d.node_id, displayName(d))}
                        >{t("ui.remove")}</Button>
                      {/if}
                    </li>
                    {/each}
                  </ul>
                {/each}
              {/if}
            {/if}
          </Card>
          <p class="text-[13px] leading-[1.6] text-ink-40">{t("ui.devices_footnote")}</p>
        </section>
      {:else if page === "photos"}
        <section class="page" data-testid="page-photos">
          <div class="flex flex-wrap items-start justify-between gap-[12px]">
            <div class="min-w-0">
              <h2 class="m-0 font-serif text-[28px] font-normal leading-[1.3]">{t("ui.nav_photos")}</h2>
              <p class="mt-[6px] text-[14px] text-ink-40">
                {#if status?.library_dir}
                  {t("ui.photos_count_path", {
                    n: photoCount !== null ? photoCount : 0,
                    path: status.library_dir,
                  })}
                {:else}
                  {t("ui.photos_count", {
                    n: photoCount !== null ? photoCount : 0,
                    m: photoSources !== null ? photoSources : 0,
                  })}
                {/if}
              </p>
            </div>
            <div class="flex flex-none flex-wrap items-center gap-[10px]">
              <label class="flex items-center gap-2 text-sm text-ink-60">
                {t("ui.photos_device_filter")}
                <select class="min-h-11 rounded-md border border-border-strong bg-paper px-3 text-ink focus-visible:ring-3 focus-visible:ring-ring" value={photoDevice} onchange={selectPhotoDevice}>
                  <option value="">{t("ui.photos_all_devices")}</option>
                  {#each devices.filter((d) => d.node_id) as device (device.node_id)}
                    <option value={device.node_id}>{displayName(device)}</option>
                  {/each}
                </select>
              </label>
              <Button variant="secondary" class="flex-none" onclick={openLibrary}>{t("ui.photos_open_library")}</Button>
              <Button variant="secondary" class="flex-none" onclick={resetPhotosWall}>
                {photosLoading ? t("ui.photos_refreshing") : t("ui.photos_refresh")}
              </Button>
            </div>
          </div>
          <Card class="min-h-0 flex-1 overflow-y-auto text-[16px]">
            {#if photosLoaded && photos.length === 0}
              <p class="m-0 text-[13px] leading-[1.6] text-ink-40">{t("ui.photos_empty")}</p>
            {:else if !photosLoaded}
              <p class="m-0 text-[13px] leading-[1.6] text-ink-40">{t("ui.photos_loading")}</p>
            {:else}
              {#each photoGroups as g (g.key)}
                <h3 class="mt-[14px] mb-[8px] text-[13px] font-semibold text-ink-60 first:mt-0">{g.label}</h3>
                <div class="grid grid-cols-[repeat(auto-fill,minmax(110px,1fr))] gap-[6px]">
                  {#each g.items as item (item.hash)}
                    {@const duration = item.media_type === "video" ? formatVideoDuration(item.duration_ms) : null}
                    <button
                      class="relative aspect-square cursor-zoom-in overflow-hidden rounded-sm border-0 border-none bg-border p-0 hover:outline-2 hover:outline-ink hover:outline-offset-2"
                      onclick={() => openPhotoViewer(item, null, photos)}
                      aria-label={photoName(item)}
                    >
                      <PhotoThumb hash={item.hash} thumbhash={item.thumbhash} serviceEpoch={thumbServiceEpoch} />
                      {#if item.media_type === "video"}
                        <span
                          class="pointer-events-none absolute bottom-[5px] right-[5px] rounded-[4px] bg-black/65 px-[5px] py-[1px] font-mono text-[11px] leading-[1.3] text-white tabular-nums"
                          data-testid="video-duration-badge"
                        >{duration ?? "▶"}</span>
                      {/if}
                    </button>
                  {/each}
                </div>
              {/each}
              {#if photosNext}
                <div class="h-6 text-center text-[12px] text-ink-60" bind:this={sentinelEl}>
                  {photosLoading ? t("ui.loading") : ""}
                </div>
              {/if}
            {/if}
          </Card>
          <p class="mt-[10px] text-[13px] leading-[1.6] text-ink-40">{t("ui.photos_footnote")}</p>
        </section>
      {:else if page === "albums"}
        <section class="page" data-testid="page-albums">
          <PhotoAlbums {call} {devices} revision={albumsRevision} serviceEpoch={thumbServiceEpoch}
            {photoName} onView={openPhotoViewer} onWarning={warnAlbumSnapshot} confirmDelete={confirmAlbumDelete} />
        </section>
      {:else if page === "log"}
        <section class="page" data-testid="page-log">
          <div class="flex flex-wrap items-end justify-between gap-[20px]">
            <div>
              <h2 class="m-0 font-serif text-[28px] font-normal leading-[1.3]">{t("ui.nav_log")}</h2>
              <p class="mt-[6px] text-[14px] text-ink-40">{t("ui.log_subtitle")}</p>
            </div>
          </div>
          <!-- 滚动容器设 tabindex=0 与 region 名称，确保无交互行时键盘也可滚动。 -->
          <Card size="flush" class="min-h-0 flex-1 overflow-y-auto text-[16px]" role="region" aria-label={t("ui.nav_log")} tabindex="0">
            {#if auditError}
              <p class="m-0 px-[22px] py-[18px] text-[13px] leading-[1.6] text-act" data-testid="audit-error"
                >{auditError.text}<span class="mt-[2px] block text-[12px]">{errCodeLine(auditError)}</span></p
              >
            {:else if visibleAudit.length === 0}
              <p class="m-0 px-[22px] py-[18px] text-[13px] leading-[1.6] text-ink-40">{t("ui.log_empty")}</p>
            {:else}
              <ul class="m-0 list-none p-0">
                {#each visibleAudit as e (e.id)}
                  {@const at = humanTime(e.ts, nowMs)}
                  {@const exact = exactTime(e.ts)}
                  {@const actor = auditActorParts(e, devices)}
                  <li class="flex items-baseline gap-[14px] border-b border-divider px-[22px] py-[16px] last:border-b-0">
                    <span class="flex-1 text-[15px] text-ink"
                      ><b class="font-semibold text-ink">{actor.name}</b>{#if actor.shortId}<span class="ml-1.5 font-mono text-[12px] font-normal text-ink-40">{actor.shortId}</span>{/if} {auditText(e)}</span
                    >
                    <span
                      class="ml-auto flex-none whitespace-nowrap text-[13px] tabular-nums text-ink-40"
                      title={exact ?? ""}>{at ?? ""}</span
                    >
                  </li>
                {/each}
              </ul>
            {/if}
          </Card>
          <p class="mt-[10px] text-[13px] leading-[1.6] text-ink-40">{t("ui.log_footnote")}</p>
        </section>
      {:else if page === "settings"}
        <section class="page" data-testid="page-settings">
          <div>
            <h2 class="m-0 font-serif text-[28px] font-normal leading-[1.3]">{t("ui.settings")}</h2>
          </div>
          <!-- DOM 顺序与大屏 Grid 视觉定位一致（照片库 → 停止服务 / 关于与更新），符合 WCAG 2.4.3。 -->
          <div class="settings-grid" data-testid="settings-layers">
            <Card class="settings-library-card text-[16px]" data-testid="settings-library-card">
              <h3 class="mb-[12px] text-[15px] font-semibold">{t("ui.library")}</h3>
              {#if status?.library_dir}
                <code class="block rounded-sm bg-linen px-[16px] py-[12px] text-[14px] break-all">{status.library_dir}</code>
              {/if}
              <div class="mt-[12px] flex flex-wrap gap-[10px]">
                <Button onclick={openLibrary}>{t("ui.open_library")}</Button>
                <Button variant="secondary" onclick={chooseFolder} data-testid="change-library">{t("ui.change_library")}</Button>
              </div>
              {#if diskFree !== null && diskTotal !== null && diskPct !== null}
                <div class="mt-[14px] flex justify-between gap-[12px] border-t border-divider pt-[14px] text-[14px] font-semibold">
                  <span>{t("ui.disk_space")}</span>
                  <span class="text-[14px] font-normal text-ink-40">{t("ui.disk_free_of_total", { free: diskFree, total: diskTotal })}</span>
                </div>
                <div
                  class="mt-[10px] h-2 overflow-hidden rounded-full bg-hairline"
                  role="progressbar"
                  aria-label={t("ui.disk_space")}
                  aria-valuemin="0"
                  aria-valuemax="100"
                  aria-valuenow={diskPct}
                ><div class="h-full rounded-full bg-ink" style="width:{diskPct}%"></div></div>
              {/if}
              {#if status?.relocate_leftover}
                <p class="m-0 mt-[10px] text-[13px] leading-[1.6] break-all text-waiting" data-testid="relocate-leftover">{t("ui.relocate_leftover", { dir: status.relocate_leftover })}</p>
              {/if}
              {#if status?.disk_encryption === "off"}
                <div class="mt-[14px] flex justify-between gap-[12px] border-t border-divider pt-[14px] text-[14px] font-semibold" data-testid="disk-encryption-off">
                  <span>{t("ui.disk_encryption")}</span>
                  <span class="text-[14px] font-normal text-ink-40">{t("ui.disk_encryption_off")}</span>
                </div>
              {/if}
              <p class="m-0 mt-[10px] text-[13px] leading-[1.6] text-ink-40">{t("ui.library_change_hint")}</p>
            </Card>

            <Card size="flush" class="settings-about-card text-[16px]" data-testid="about-card">
              <h3 class="m-0 border-b border-divider px-[22px] py-[14px] text-[15px] font-semibold">{t("ui.about")}</h3>
              <div class="flex items-center justify-between gap-[12px] border-b border-divider px-[22px] py-[13px] text-[15px] font-medium">
                <span>{t("ui.about_shell_version")}</span>
                <span class="flex items-center gap-[8px] font-mono text-[13.5px] font-normal text-ink-40" data-testid="about-shell-version">
                  {#if isTestBuild}
                    <span class="env-badge" data-testid="about-test-build">{t("ui.env_badge_test")}</span>
                  {/if}
                  {shellVersion ? `v${shellVersion}` : "—"}
                </span>
              </div>
              <div class="flex items-center justify-between gap-[12px] px-[22px] py-[13px] text-[15px] font-medium">
                <span>{t("ui.about_service_version")}</span>
                <span class="flex items-center gap-[8px] font-mono text-[13.5px] font-normal text-ink-40" data-testid="about-service-version">
                  {#if versionsDiffer}
                    <span class="env-badge" data-testid="about-versions-differ">{t("ui.about_versions_differ")}</span>
                  {/if}
                  {serviceVersion ? `v${serviceVersion}` : "—"}
                </span>
              </div>
              <div class="flex items-center justify-between gap-[12px] border-t border-divider px-[22px] py-[8px] text-[15px] font-medium">
                <span>{t("ui.software_update")}</span>
                <Button variant="secondary" class="h-[30px] min-h-[30px] px-3 text-[13px]" onclick={() => checkForUpdate(true)} disabled={updateBusy}>
                  {t("ui.check_update")}
                </Button>
              </div>
              <!-- 常驻 role="status" 区域，空闲时零高度。 -->
              <div role="status" data-testid="update-status" class={updatePhase === "idle" ? "text-[13px] leading-[1.6] text-ink-40" : "border-t border-divider px-[22px] py-[12px] text-[13px] leading-[1.6] text-ink-40"}>
                {#if updatePhase === "checking"}
                  <span>{t("ui.update_checking")}</span>
                {:else if updatePhase === "up-to-date"}
                  <span>{t("ui.update_up_to_date")}</span>
                {:else if updatePhase === "available"}
                  <span>{t("ui.update_available_short", { version: pendingVersion })}</span>
                {:else if updatePhase === "downloading"}
                  <span>{t("ui.update_downloading")}{updateProgress === null ? "" : ` ${updateProgress}%`}</span>
                  {#if updateProgress !== null}
                    <div
                      class="mt-[10px] h-2 overflow-hidden rounded-full bg-hairline"
                      role="progressbar"
                      aria-label={t("ui.update_downloading")}
                      aria-valuemin="0"
                      aria-valuemax="100"
                      aria-valuenow={updateProgress}
                    >
                      <div class="h-full rounded-full bg-ink" style="width:{updateProgress}%"></div>
                    </div>
                  {/if}
                {:else if updatePhase === "installing"}
                  <span>{t("ui.update_installing")}</span>
                {:else if updatePhase === "installed" || updatePhase === "relaunching"}
                  <span>{t("ui.update_installed_state")}</span>
                {:else if updatePhase === "failed"}
                  <span role="alert" class="text-act">{updateError?.text}{#if updateError}<span class="mt-[2px] block text-[12px]">{errCodeLine(updateError)}</span>{/if}</span>
                  <Button variant="secondary" class="ml-[10px]" onclick={() => checkForUpdate(true)}>
                    {t("ui.update_retry")}
                  </Button>
                {/if}
              </div>
              {#if shellIsStale}
                <div class="flex items-center justify-between gap-[12px] border-t border-divider px-[22px] py-[13px] text-[15px] font-medium">
                  <span>{t("ui.shell_restart_needed", { version: installedVersion })}</span>
                  <Button variant="secondary" onclick={relaunchShellNow} disabled={updateBusy}>
                    {t("ui.restart_app_now")}
                  </Button>
                </div>
              {/if}
              {#if serviceIsStale && kernelPhase === "restarting"}
                <p class="m-0 border-t border-divider px-[22px] py-[13px] text-[13px] leading-[1.6] text-ink-40">{t("ui.kernel_converge_restarting")}</p>
              {:else if serviceIsStale}
                <div class="flex items-center justify-between gap-[12px] border-t border-divider px-[22px] py-[13px] text-[15px] font-medium">
                  <span>{t("ui.restart_service")}</span>
                  <Button variant="secondary" onclick={() => restartDaemonProcess("update")} disabled={restartingService}>
                    {restartingService ? t("ui.restarting_service") : t("ui.restart_service_btn")}
                  </Button>
                </div>
                <p class="m-0 border-t border-divider px-[22px] py-[12px] text-[13px] leading-[1.6] text-ink-40">{kernelPhase === "deferred" ? t("ui.kernel_converge_deferred") : t("ui.restart_service_hint")}</p>
              {/if}
              {#each aboutLinks(getLocale()) as link (link.id)}
                <button
                  type="button"
                  class="flex w-full cursor-pointer items-center justify-between gap-[12px] border-t border-divider bg-transparent px-[22px] py-[12px] text-left font-sans text-[15px] font-medium text-ink transition-colors outline-none hover:bg-linen focus-visible:ring-3 focus-visible:ring-ring"
                  data-testid={`about-link-${link.id}`}
                  onclick={() => openAboutLink(link.url)}
                >
                  <span>{t(link.labelKey)}</span>
                  <span class="flex items-center gap-[6px] text-[13.5px] font-normal text-ink-40">
                    {#if link.valueKey || link.value}
                      <span>{link.valueKey ? t(link.valueKey) : link.value}</span>
                    {/if}
                    <ExternalLinkIcon class="size-[15px] shrink-0" aria-hidden="true" />
                  </span>
                </button>
              {/each}
            </Card>

            {#if canStopService(serviceState)}
              <Card
                class="settings-danger-card flex-row flex-wrap items-center justify-between gap-[16px] py-[16px] text-[16px]"
                data-testid="settings-danger-zone"
              >
                <div class="min-w-0 flex-1 basis-[260px]">
                  <h3 class="m-0 text-[14px] font-semibold text-ink">{t("ui.stop_service")}</h3>
                  <p class="m-0 mt-[4px] text-[13px] leading-[1.5] text-ink-40">{t("ui.stop_hint")}</p>
                </div>
                <Button variant="danger" class="flex-none" onclick={stopService}>{t("ui.stop_service")}</Button>
              </Card>
            {/if}
          </div>
        </section>
      {/if}
      </div>
    </main>
    <Dialog
      open={showPairModal}
      onClose={closePairModal}
      class="flex flex-col items-center gap-[14px]"
      ariaLabel={t("ui.pair_qr_title")}
    >
      <h3 class="m-0 text-[15px] font-semibold">{t("ui.pair_qr_title")}</h3>
      {#if qrDataUrl && qrState === "expired"}
        <div class="qr-lg qr-expired m-0" data-testid="pair-qr-expired">
          <p class="m-0 font-semibold">{t("ui.pair_qr_expired")}</p>
          <Button onclick={() => startPairing()}>{t("ui.refresh_qr")}</Button>
        </div>
        <div class="modal-actions m-0">
          <Button variant="secondary" onclick={closePairModal}>{t("ui.close")}</Button>
        </div>
      {:else if qrDataUrl}
        <img class="qr-lg m-0" src={qrDataUrl} alt={t("ui.pair_qr_title")} data-testid="pair-qr" />
        <p class="hint modal-hint m-0">
          {t("ui.pair_qr_body")}
        </p>
        <div class="modal-actions m-0">
          <Button variant="secondary" onclick={() => startPairing()}>{t("ui.refresh_qr")}</Button>
          <Button variant="secondary" onclick={closePairModal}>{t("ui.close")}</Button>
        </div>
        <Button variant="link" onclick={copyPairString}>{t("ui.qr_fallback")}</Button>
      {:else if qrError}
        <div class="modal-hint m-0" role="alert" data-testid="pair-qr-error">
          <p class="m-0">{qrError.text}</p>
          <p class="m-0 text-[12px] text-ink-40">{errCodeLine(qrError)}</p>
        </div>
        <div class="modal-actions m-0">
          {#if offersServiceRestart(qrError.key)}
            <Button variant="secondary" disabled={restartingService} onclick={() => restartDaemonProcess("recover")}>
              {restartingService ? t("ui.restarting_service") : t("ui.restart_service")}
            </Button>
          {/if}
          <Button disabled={qrRefreshing} onclick={() => startPairing()} data-testid="pair-qr-retry">{t("ui.retry")}</Button>
        </div>
      {:else}
        <p class="hint modal-hint m-0">{t("ui.pair_generating")}</p>
      {/if}
      <Button
        variant="link"
        class="text-[12.5px] font-normal text-ink-40 no-underline hover:text-ink hover:underline"
        data-testid="mobile-download-modal"
        onclick={() => openAboutLink("https://p-pass.hawkeye-xb.com")}
      >{t("ui.mobile_download_hint")}</Button>
    </Dialog>

    <Dialog
      open={showConfirmModal && pairRequests.length > 0}
      onClose={closeConfirmModal}
      closeLabel={t("ui.close")}
      ariaLabel={pendingDialogText(pairRequests.map((r) => r.item)).title}
    >
      {@const many = pairRequests.length > 1}
      <h3 class="pending-title">{pendingDialogText(pairRequests.map((r) => r.item)).title}</h3>
      {#if status?.desktop_fingerprint}
        <p class="pair-identity" data-testid="desktop-fingerprint">{t("ui.pair_desktop_identity", { fingerprint: status.desktop_fingerprint })}</p>
      {/if}
      <div class="pending-list">
        {#each pairRequests as req (req.id)}
          {@const item = req.item}
          {@const sub = pendingSubText(item, humanTime(item.paired_at, nowMs))}
          {@const code = pairCodes[req.id] ?? ""}
          <section class="pending-request" data-testid="pending-request" data-phase={req.phase}>
            {#if many}<p class="pending-name">{item.name}</p>{/if}
            {#if sub}<p class="pending-meta">{sub}</p>{/if}
            {#if req.phase === "failed"}
              <p class="pending-error" role="alert">{t("ui.err_pair_code_wrong")}<span class="mt-[2px] block text-[12px]">{errCodeLine(errMessage("ui.err_pair_code_wrong"))}</span></p>
              <div class="pending-actions" data-testid="pending-actions">
                <Button onclick={() => showQrAgain(req.id)}>{t("ui.pair_show_qr_again")}</Button>
              </div>
            {:else}
              <div class="pending-code">
                <Input
                  data-testid="pair-code-input"
                  class="h-11 w-[12ch] bg-paper text-center font-mono text-[20px] tracking-[0.3em] indent-[0.3em] tabular-nums md:text-[20px]"
                  aria-label={t("ui.pair_code_placeholder")}
                  inputmode="numeric"
                  autocomplete="one-time-code"
                  maxlength={6}
                  spellcheck={false}
                  disabled={req.phase === "busy"}
                  value={code}
                  oninput={(e) => {
                    clearPairError(req.id);
                    pairCodes = { ...pairCodes, [req.id]: onDigitsInput(e.currentTarget) };
                  }}
                  onpaste={(e) => {
                    e.preventDefault();
                    clearPairError(req.id);
                    pairCodes = { ...pairCodes, [req.id]: onDigitsPaste(e.currentTarget, e.clipboardData?.getData("text") ?? "") };
                  }}
                  onkeydown={(e) => { if (e.key === "Enter" && isPairCode(code)) confirmPair(true, item, code); }}
                />
              </div>
              <p class="pending-hint">{t("ui.pair_code_hint")}</p>
              {#if pairErrors[req.id]}
                <p class="pending-error" role="alert" data-testid="pair-confirm-error">
                  {pairErrors[req.id].text}<span class="mt-[2px] block text-[12px]">{errCodeLine(pairErrors[req.id])}</span>
                </p>
                {#if offersServiceRestart(pairErrors[req.id].key)}
                  <div class="pending-actions" data-testid="pair-error-actions">
                    <Button variant="secondary" disabled={restartingService} onclick={() => restartPairService(req.id)}>
                      {restartingService ? t("ui.restarting_service") : t("ui.restart_service")}
                    </Button>
                  </div>
                {/if}
              {/if}
              <div class="pending-actions" data-testid="pending-actions">
                <Button variant="secondary" disabled={req.phase === "busy"} onclick={() => confirmPair(false, item)}>{t("ui.deny")}</Button>
                <Button data-testid="pair-code-confirm" aria-busy={req.phase === "busy"} disabled={!isPairCode(code) || req.phase === "busy"} onclick={() => confirmPair(true, item, code)}>
                  {#if req.phase === "busy"}<Loader2Icon class="size-4 animate-spin" aria-hidden="true" />{/if}
                  {t(pendingAllowKey(item))}
                </Button>
              </div>
            {/if}
          </section>
        {/each}
      </div>
    </Dialog>
    <Dialog
      open={!!photoViewer}
      onClose={closePhotoViewer}
      class="max-h-[94vh] w-[min(88vw,880px)] overflow-y-auto"
      ariaLabel={photoName(photoViewer) || t("ui.photo_view_large")}
    >
      <div class="photo-viewer-wrap" bind:this={viewerViewportEl} data-testid="photo-viewer-stage">
            {#if viewerVideoSrc}
              <!-- {#key viewerVideoToken.gen} 确保每次打开换新 DOM，使旧元素异步错误保持旧代快照。 -->
              {#key viewerVideoToken.gen}
                <video
                  class="photo-viewer-video"
                  src={viewerVideoSrc}
                  controls
                  muted
                  data-video-gen={viewerVideoToken.gen}
                  data-video-hash={viewerVideoToken.hash}
                  onloadedmetadata={onVideoLoadedMetadata}
                  onerror={onVideoError}></video>
              {/key}
            {:else if imageFrame?.src}
              {#key imageFrame}
                {@const frame = imageFrame}
                <img class="photo-viewer-img" src={frame.src} alt={photoName(photoViewer)}
                  bind:this={viewerImgEl}
                  onerror={() => imageViewer?.onError(frame)} />
              {/key}
            {:else if viewerSrc}
              <img class="photo-viewer-img" src={viewerSrc} alt={photoName(photoViewer)}
                bind:this={viewerImgEl}
                onerror={() => { viewerSrc = null; viewerFailed = true; }} />
            {:else if viewerFailed || imageFrame?.kind === "failed"}
              <div class="photo-viewer-loading">{t(viewerFailed ? "ui.video_load_failed" : "ui.photo_load_failed")}</div>
            {:else}
              <div class="photo-viewer-loading">{t("ui.loading")}</div>
            {/if}
          </div>
      {#if viewerImageActive || viewerList.length > 1}
        <div class="mt-[10px] flex flex-wrap items-center justify-between gap-2" data-testid="photo-viewer-controls">
          <div class="flex items-center gap-1.5">
            {#if viewerList.length > 1}
              <Button variant="secondary" size="compact" onclick={() => stepPhotoViewer(-1)} disabled={!viewerHasPrev} aria-label={t("ui.photo_prev")}>
                {t("ui.photo_prev")}
              </Button>
              <Button variant="secondary" size="compact" onclick={() => stepPhotoViewer(1)} disabled={!viewerHasNext} aria-label={t("ui.photo_next")}>
                {t("ui.photo_next")}
              </Button>
            {/if}
          </div>
          {#if viewerImageActive}
            <div class="flex items-center gap-1.5">
              <Button variant="secondary" size="compact" onclick={() => viewerZoom?.zoomOut()} disabled={viewerZoomScale <= VIEWER_MIN_SCALE} aria-label={t("ui.photo_zoom_out")}>
                {t("ui.photo_zoom_out")}
              </Button>
              <span class="min-w-[46px] text-center font-mono text-[12px] text-ink-60 tabular-nums" data-testid="photo-zoom-scale">
                {Math.round(viewerZoomScale * 100)}%
              </span>
              <Button variant="secondary" size="compact" onclick={() => viewerZoom?.zoomIn()} disabled={viewerZoomScale >= VIEWER_MAX_SCALE} aria-label={t("ui.photo_zoom_in")}>
                {t("ui.photo_zoom_in")}
              </Button>
              <Button variant="secondary" size="compact" onclick={() => viewerZoom?.reset()} disabled={viewerZoomScale <= VIEWER_MIN_SCALE} aria-label={t("ui.photo_zoom_reset")}>
                {t("ui.photo_zoom_reset")}
              </Button>
            </div>
          {/if}
        </div>
      {/if}
      {#if photoViewer && viewerSourceNames.length > 0}
        <p class="mt-[10px] mb-0 text-left text-[13px] text-ink-60" data-testid="photo-viewer-sources">
          {t("ui.photo_backup_sources", { names: viewerSourceNames.join(t("ui.list_separator")) })}
        </p>
      {/if}
      {#if albumPickerOpen && photoViewer}
        <AlbumPicker {call} {devices} hash={photoViewer.hash} revision={albumsRevision}
          onWarning={warnAlbumSnapshot} onAdded={onAlbumAdded} onClose={() => { albumPickerOpen = false; }} />
      {/if}
      <div class="modal-actions mt-[14px] flex-wrap">
        {#if photoViewer?.media_type !== "video"}
          <Button variant="secondary" onclick={() => originalAction("open_asset", "ui.photo_open_original_failed")} disabled={!viewerHasOriginal}>
            {t("ui.photo_open_original")}
          </Button>
        {/if}
        {#if !albumPickerOpen}
          <Button variant="secondary" onclick={() => { albumPickerOpen = true; }}>{t("ui.album_add_action")}</Button>
        {/if}
        {#if viewerAlbum?.kind === "shared"}
          <Button variant="danger" onclick={removeViewerPhotoFromAlbum} disabled={viewerRemovingFromAlbum}>
            {t("ui.album_remove_item")}
          </Button>
        {/if}
        <Button variant="secondary" onclick={() => originalAction("reveal_asset", "ui.reveal_failed")} disabled={!viewerHasOriginal}>
          {t("ui.photos_open_in_finder")}
        </Button>
        <Button onclick={closePhotoViewer}>{t("ui.close")}</Button>
      </div>
    </Dialog>
  </div>
  {#if relocLock}
    <div class="relocate-lock" data-testid="relocate-lock">
      <div class="titlebar-drag-region shell-titlebar-drag-region" aria-hidden="true"></div>
      <Card class="w-full max-w-[520px] border-waiting bg-waiting-bg text-[16px]" role="status" aria-live="polite">
        <h2 class="m-0 font-serif text-[24px] font-normal leading-[1.3] text-waiting">{t("ui.blocked_relocating")}</h2>
        <p class="m-0 text-[14px] leading-[1.6] text-ink">
          {#if status.relocate_total_bytes > 0}
            {t("ui.relocating_progress", { done: formatBytes(status.relocate_done_bytes), total: formatBytes(status.relocate_total_bytes), to: status.relocate_to })}
          {:else}
            {t("ui.relocating_to", { to: status.relocate_to })}
          {/if}
        </p>
      </Card>
    </div>
  {/if}
{/if}

<style>
  /* 包进 @layer components，让 Tailwind utilities 层的工具类优先于 Svelte 作用域规则。 */
  @layer components {
  :global(body) {
    margin: 0;
    font-family: var(--pp-font-sans);
    background: var(--pp-paper);
    color: var(--pp-ink);
    font-size: var(--pp-body-min);
  }
  :global(html), :global(body), :global(#app) {
    height: 100%;
  }
  :global(:focus-visible) {
    outline: 2px solid var(--pp-ink);
    outline-offset: 2px;
  }

  .relocate-lock {
    position: fixed;
    inset: 0;
    z-index: 50;
    display: flex;
    align-items: center;
    justify-content: center;
    padding: 48px 16px 16px;
    box-sizing: border-box;
    background: var(--pp-paper);
  }

  .shell {
    display: flex;
    height: 100vh;
    overflow: hidden;
  }
  .sidebar {
    width: 216px;
    flex: none;
    background: var(--pp-linen);
    border-right: 1px solid var(--pp-border);
    display: flex;
    flex-direction: column;
    padding: 16px 12px;
    box-sizing: border-box;
  }
  .brand {
    font-family: var(--pp-font-serif);
    font-size: 22px;
    font-weight: 500;
    padding: 4px 12px 16px;
  }
  nav {
    display: flex;
    flex-direction: column;
    gap: 2px;
  }
  .service-pill {
    margin-top: auto;
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 10px 12px;
    border-radius: var(--pp-radius-pill);
    font-size: 13px;
    font-weight: 600;
    background: var(--pp-idle-bg);
    color: var(--pp-ink-60);
  }
  .service-pill .dot {
    width: 8px;
    height: 8px;
    border-radius: 50%;
    background: var(--pp-idle);
    flex: none;
  }
  .service-pill.ok {
    background: var(--pp-safe-bg);
    color: var(--pp-safe);
  }
  .service-pill.ok .dot {
    background: var(--pp-safe);
  }
  .service-pill.bad {
    background: var(--pp-act-bg);
    color: var(--pp-act);
  }
  .service-pill.wait {
    background: var(--pp-waiting-bg);
    color: var(--pp-waiting);
  }
  .service-pill.wait .dot {
    background: var(--pp-waiting);
  }
  .service-pill.bad .dot {
    background: var(--pp-act);
  }
  .content {
    flex: 1;
    min-width: 0;
    overflow-x: hidden;
    overflow-y: auto;
    padding: 34px 38px 48px;
    box-sizing: border-box;
  }
  .content-container {
    container-type: inline-size;
    width: 100%;
    min-width: 0;
  }
  main[data-page="log"] .content-container,
  main[data-page="photos"] .content-container,
  main[data-page="albums"] .content-container,
  main[data-page="devices"] .content-container {
    height: 100%;
  }
  .page {
    display: flex;
    flex-direction: column;
    gap: 22px;
    width: 100%;
    min-width: 0;
  }
  .overview-grid {
    display: grid;
    grid-template-columns: minmax(0, 1fr);
    align-items: start;
    gap: 22px;
  }
  .settings-grid {
    display: grid;
    grid-template-columns: minmax(0, 1fr);
    align-items: start;
    gap: 22px;
  }
  :global(.settings-library-card),
  :global(.settings-about-card),
  :global(.settings-danger-card) {
    min-width: 0;
  }
  @container (min-width: 760px) {
    .overview-grid {
      grid-template-columns: minmax(0, 1.6fr) minmax(260px, 1fr);
      align-items: start;
      gap: 28px;
    }
  }
  @container (min-width: 860px) {
    .settings-grid {
      grid-template-columns: minmax(0, 1.4fr) minmax(300px, 1fr);
      grid-template-rows: auto 1fr;
      align-items: start;
    }
    :global(.settings-library-card) {
      grid-column: 1;
      grid-row: 1;
    }
    :global(.settings-danger-card) {
      grid-column: 1;
      grid-row: 2;
    }
    :global(.settings-about-card) {
      grid-column: 2;
      grid-row: 1 / span 2;
    }
  }

  .wizard-shell {
    max-width: 680px;
    height: 100vh;
    overflow-y: auto;
    box-sizing: border-box;
    margin: 0 auto;
    padding: 24px;
  }
  header {
    display: flex;
    align-items: center;
    gap: 12px;
  }
  h1 {
    font-size: 15px;
    font-weight: 700;
    letter-spacing: 0.16em;
    text-transform: uppercase;
    margin: 0;
  }
  h3 {
    font-size: 15px;
    font-weight: 600;
    margin: 0 0 12px;
  }

  /* 撑满内容区高度，使内部卡片 flex-1 + overflow-y-auto 可独立滚动。 */
  main[data-page="log"] .page,
  main[data-page="photos"] .page,
  main[data-page="albums"] .page,
  main[data-page="devices"] .page {
    height: 100%;
    box-sizing: border-box;
  }

  .env-badge {
    display: inline-block;
    padding: 1px 7px;
    border-radius: 999px;
    background: var(--pp-act-bg);
    color: var(--pp-act);
    font-size: 10px;
    font-weight: 700;
    letter-spacing: 0.02em;
  }
  .qr-lg {
    width: 360px;
    max-width: 100%;
    image-rendering: pixelated;
    border-radius: var(--pp-radius-control-sm);
    margin: 0;
  }
  .qr-expired {
    aspect-ratio: 1;
    display: flex;
    flex-direction: column;
    align-items: center;
    justify-content: center;
    gap: 16px;
    background: var(--pp-idle-bg);
  }
  .modal-hint {
    margin: 0;
  }
  .modal-actions {
    display: flex;
    gap: 10px;
    justify-content: center;
    margin: 0;
  }
  .pending-list {
    display: flex;
    flex-direction: column;
    max-height: min(60vh, 440px);
    overflow-y: auto;
  }
  .pending-title {
    margin-bottom: 2px;
  }
  .pending-request {
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding: 12px 0 0;
  }
  .pending-request + .pending-request {
    margin-top: 12px;
    border-top: 1px solid var(--pp-divider);
  }
  .pending-name {
    margin: 0;
    font-weight: 600;
    overflow-wrap: anywhere;
  }
  .pending-meta {
    margin: -4px 0 0;
    font-size: 13px;
    line-height: 1.5;
    color: var(--pp-ink-60);
  }
  .pending-code {
    display: flex;
    justify-content: center;
    padding-top: 6px;
  }
  .pending-hint,
  .pending-error {
    margin: 0;
    font-size: 13px;
    line-height: 1.5;
  }
  .pending-hint {
    color: var(--pp-ink-60);
  }
  .pending-error {
    color: var(--pp-act);
  }
  .pending-actions {
    display: flex;
    justify-content: flex-end;
    flex-wrap: wrap;
    gap: 8px;
    padding-top: 4px;
  }
  .pair-identity {
    margin: 0;
    font-size: 14px;
    font-variant-numeric: tabular-nums;
    letter-spacing: 0.05em;
  }
  .hint {
    color: var(--pp-ink-40);
    font-size: 13px;
    margin: 10px 0 0;
    line-height: 1.6;
  }

  .photo-viewer-wrap {
    display: flex;
    align-items: center;
    justify-content: center;
    min-height: 260px;
    max-height: 70vh;
    overflow: hidden;
    background: #14100c;
    border-radius: var(--pp-radius-control-sm, 6px);
  }
  .photo-viewer-img {
    max-width: 100%;
    max-height: 70vh;
    object-fit: contain;
  }
  .photo-viewer-video {
    max-width: 100%;
    max-height: 70vh;
    width: 100%;
    outline: none;
  }
  .photo-viewer-loading {
    color: #cbbfa8;
    padding: 40px;
    font-size: 13px;
  }

  /* 媒体查询放在 <style> 最末尾，保证层叠顺序下覆盖同优先级无条件规则。 */
  @media (max-width: 1079px) {
    .sidebar {
      width: 64px;
      padding: 14px 0;
      align-items: center;
    }
    .brand {
      display: none;
    }
    nav {
      align-items: center;
      gap: 4px;
    }
    .service-pill {
      background: transparent !important;
      padding: 0;
      gap: 0;
    }
    .service-pill .dot {
      width: 12px;
      height: 12px;
    }
    .service-label {
      display: none;
    }
  }
  }
</style>
