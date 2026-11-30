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
  // DESK-07: shadcn-svelte 组件（组件代码进仓库 src/lib/components/ui/，
  // 不是 node_modules 黑箱；Tailwind 工具类全局可用）
  import { Button } from "$lib/components/ui/button";
  import { Card } from "$lib/components/ui/card";
  import { Dialog } from "$lib/components/ui/dialog";
  import { Input } from "$lib/components/ui/input";
  import { onDigitsInput, onDigitsPaste } from "./lib/digitsField.js";
  import Loader2Icon from "@lucide/svelte/icons/loader-2";
  import { Toaster } from "$lib/components/ui/sonner";
  import { NavItem } from "$lib/components/ui/nav-item";
  import { toast } from "svelte-sonner";
  // ICON-02: 功能小图标走开源图标库（lucide），不再手抄设计稿的 SVG
  // path。深路径 import（`@lucide/svelte/icons/<name>`）是官方推荐用法，
  // 只打包用到的图标，不拉整个 barrel。
  import HouseIcon from "@lucide/svelte/icons/house";
  import ImageIcon from "@lucide/svelte/icons/image";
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
  // #1699：设备页分组——未知/缺失的 removal 值留在列表里（fail-open）。
  import { deviceGroups as deviceGroupsOf } from "./lib/deviceGroups.js";
  // #1433：设备名兜底（空名 → 「手机 · <ID 前 4 位>」）抽成共用函数，所有显示
  // 设备名的地方都走它——主行、水位卡、移除确认弹窗各写一套口径一定会漂。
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
  // MOB-29: 「刚从库里删掉照片」警告的判据（纯函数，externalDelete.test.js
  // 钉边界）——删除会被手机传回来，这是对的，但得让用户知道。
  import { externalDeleteNotice } from "./lib/externalDelete.js";
  import { auditActorParts, auditText, auditWho } from "./auditProjection.js";
  // MOB-47: 视频查看器加载编排（asset 协议 hash 授权 + thumb.get 兜底 +
  // isCancelled 竞态闸）——纯函数可单测，App.svelte 只做接线的薄壳。
  import {
    loadVideoViewer,
    loadVideoThumbnail,
    handleVideoError,
    handleVideoLoadedMetadata,
  } from "./lib/viewerVideo.js";
  import { loadImageViewer, handleImageError } from "./lib/viewerImage.js";
  // T-072: 状态/错误文案的唯一来源是 diag 字典（crates/diag 注册表 +
  // assets/i18n/*.json，Rust 测试保证双语文案齐全）。
  // I18N-03 (#492): t() 抽到 lib/i18n.js 共享（向导、lib/*.js 同源）；
  // T-081 暂写死在组件里的导航/页面文案已全部收编进字典。errText 负责
  // 把 Rust 壳回来的错误（key + 参数 / 裸已注册 key；不认识的一律通用错误，原串只进 console）渲染成人话。
  import { t, errText, errMessage, errCodeLine, errKey, offersServiceRestart, getLocale, readLangPref, applyLangPref } from "./lib/i18n.js";

  // ---- T-081 布局 v1：侧边栏四页（总览 / 家人与设备 / 活动记录 / 设置，
  // 照片库并入设置）。hash 同步只为可验证/可深链，不引入路由依赖。
  // DESK-03: 新增「照片」页（照片墙）——侧边栏第五项，文案走 i18n。
  // 2026-08-13: icon 字段供 <1080px 收起态的 64px 图标轨使用（设计稿
  // 离线版 v2「第 3 轮响应式」新增）。
  // ICON-02（2026-08-19）：icon 从「手抄设计稿 SVG path 字符串 +
  // {@html} 注入」改成 @lucide/svelte 图标组件——标准图标库用法，形状
  // 不再逐个手绘（功能驱动阶段：语义清楚、视觉不违和即可，不要求像素
  // 复刻）。尺寸 20 + strokeWidth 2（lucide 默认）跟旧的内联 svg 一致。
  // ≥1080px 展开态不画图标，跟设计稿交互原型一致（原型的 nav 只有
  // label，没有 icon——图标是收起态专属，不是随时都显示的装饰）。
  const NAV = [
    { id: "overview", label: t("ui.nav_overview"), icon: HouseIcon },
    { id: "photos", label: t("ui.nav_photos"), icon: ImageIcon },
    { id: "devices", label: t("ui.nav_devices"), icon: SmartphoneIcon },
    { id: "log", label: t("ui.nav_log"), icon: ClockIcon },
    { id: "settings", label: t("ui.settings"), icon: SettingsIcon },
  ];
  const pageFromHash = () => {
    const m = (location.hash || "").match(/^#\/(overview|photos|devices|log|settings)$/);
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

  // null=检测中。`show_wizard` 是 Rust 给的结论（判据只在 Rust，#1045）；
  // 前端不拿 configured / installed / user_stopped 自己拼。
  let wizard = $state(null); // {show_wizard, unconfigured, default_dir, configured_library_dir}
  // #1043：平台界面能力（platform_ux）。null = 还没问到；向导等它到了再选视图。
  let platformUx = $state(null);
  let starting = $state(false);
  // W1 (2026-08-26 real-box run): the update flow pauses ppf-daemon.exe
  // before install() (#1060: after download; see checkForUpdate() below) so the
  // Windows installer can overwrite its file — but NSIS's silent
  // installer terminates the calling process itself (CheckIfAppIsRunning
  // macro) partway through, so the resume call queued right after
  // install() may never run: the shell that would call it is
  // dead. Rather than depend on that one line of JS surviving, self-heal
  // is triggered by the Rust-owned `unreachable` state (see
  // maybeSelfHeal): if a config already exists and the user did not stop
  // the service, try resuming it once per cooldown window. Silent: this
  // must never surface a dialog on every reconnect for a machine that's
  // genuinely offline for another reason.
  let lastSelfHealAttempt = 0;
  let selfHealRetry;

  // #557: Settings → language. Options render their own labels via t();
  // the switch persists, re-tells the tray and reloads (t() is not reactive;
  // the #/settings hash survives the reload, so the user stays here).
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

  // 并发读取只认最后发出的那次：服务状态连续变化时，先发后到的旧应答不许覆盖新结论。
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
    // DESK-63 (#946)：状态点由 Rust 的 service-state 事件立刻更新；这里只
    // 重新对账数据与 wizard_state（user_stopped 刚落盘，向导门靠它不把人
    // 打回 onboard）。
    await syncServiceState();
  }

  // DESK-36 (#456)：托盘里点「停止后台服务」时 Rust 发来的通知（payload =
  // 失败原因，成功为 null）。和窗口里的按钮同一个 stop_daemon、同一份标记。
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
    // DESK-36 (#456)：start_daemon 清掉了「用户主动停止」——重读 wizard_state，
    // 然后按 ui.refresh_hint 说的每 3 秒刷新一次，服务起来就停（最多 30s，
    // 之后交还给 60s 兜底轮询）。
    try {
      await checkWizard();
    } catch (_) {}
    // Wait for the event-driven state, not for a data refresh to succeed.
    // `refresh()` below is data reconciliation only.
    for (let i = 0; i < 10 && !isServiceRunning(serviceState); i++) {
      await new Promise((r) => setTimeout(r, 3000));
      await refresh();
    }
  }

  // DESK-63 (#946): the service state is owned by the Rust shell and pushed
  // through the `service-state` event. `starting` is the honest initial
  // value: the shell and the daemon are separate processes, and the daemon
  // may still be booting. Data refreshes never write this.
  let serviceState = $state("starting");
  // F7：最近一次状态变化的原因（Rust 给的）。`stopped` 要分是本 App 里停的还是外面正常停掉的。
  let serviceReason = $state(null);
  let status = $state(null);
  // DESK-63 (#946): a devices.list failure is a data error, not a service
  // outage. It gets its own state and its own message.
  let devicesError = $state(null); // B13：{ text, code }
  // #413 §7 / #1044 B11：低空间通知何时该弹由 daemon 判定并持久化（阈值、
  // 回差、布防状态都在 crates/daemon/src/low_space.rs）。status 带出待展示的
  // 那一次（low_space_notice），这里弹完就 ack 消费掉；重开 App 不再重弹。
  // 正在弹/正在 ack 时跳过：refresh 可能并发（轮询 + 事件触发），两次都在
  // ack 之前看到同一条 notice 就会弹两遍。
  let lowSpaceNoticeBusy = false;
  async function showLowSpaceNotice(notice) {
    if (!notice || lowSpaceNoticeBusy) return;
    lowSpaceNoticeBusy = true;
    try {
      // 尽力而为：系统通知失败不影响任何界面状态。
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
  // #1264：这张码的失效时刻（daemon 的 `expires_at_ms`；老 daemon 不给 = null）与弹窗里的时钟。
  let qrExpiresAt = $state(null);
  let qrNow = $state(Date.now());
  let qrAutoRefreshes = $state(0);
  let qrRefreshing = false;
  const qrState = $derived(qrPhase({ now: qrNow, expiresAt: qrExpiresAt, autoRefreshes: qrAutoRefreshes }));
  let pendingCount = $state(0);
  // UX-08: 待确认配对请求全量列表（pairing.pending）——一屏一行，逐行
  // 允许/拒绝；处理完该行消失，全清后模态关闭，无残留状态。
  let pendingList = $state([]);

  // T4 (H-10b): 配对状态机——二维码是弹窗模块，不是常驻卡片。有人扫码
  // （pending 出现）→ 关二维码弹窗 → 切「允许/拒绝」模态 → 处理完关闭，
  // 状态消失（不再一直占空间）。审计记录在 T5。
  let showPairModal = $state(false);
  // F4：生成配对码失败的原因（errMessage 形状）。有它就不转圈，弹窗里说原因并给「重试」。
  let qrError = $state(null);
  let showConfirmModal = $state(false);
  // T-091: node_id -> {last_backup_at, asset_count}（device.watermarks，毫秒）
  let watermarks = $state({});
  // #1066：devices.list 给的「最近一次备份」{at, name}。
  let lastBackupOverallWire = $state(null);
  // AUDIT-01: 审计事件流 v2（{ts, kind, actor, roundId, payload}）——
  // 配对请求/允许/拒绝、吊销、外部删除、Flow 用户操作/终态，活动页的
  // 主数据源。v1 的 action/detail 自由文本已随 audit_log 一并移除。
  let auditEvents = $state([]);
  // AUDIT-07（#499）：audit.list 读失败的原因。这个列表是活动记录页的唯一数据源，
  // 读不到时页面会渲染成空——空列表看起来就是「还没有任何记录」，用户会以为备份
  // 从未发生过。所以失败必须显示出来（成功一次就清掉）。
  let auditError = $state(null); // B13：{ text, code }
  // T1 (H-10b): 界面显示版本号——报问题/排查时先知道装的是什么版本。
  let version = $state("");
  // #1044 B13：壳版本要随 status 报给 daemon 才有 shell_relation。首轮 refresh
  // 可能早于这里返回（那一轮报的是空串 → relation 为 null），拿到版本立刻
  // 补一轮，不让「关于」页/重启服务行等到下一次事件或 60s 兜底。
  getVersion()
    .then((v) => {
      version = v;
      void refresh();
    })
    .catch(() => {});
  // UPD-06 (#616): **磁盘上装的那个版本**，只在它与运行中的壳不同时才有值——
  // "更新装完了、但运行中的壳还是旧的"。同不同由壳的 Rust 侧按共享的版本规则
  // 判（#1044 B13，crates/version-cmp），前端不比版本。读不到就空着。
  let installedVersion = $state("");
  invoke("pending_shell_version")
    .then((v) => (installedVersion = v || ""))
    .catch(() => {});
  // UPD-06 (#616): **版本真相源**——壳版本与服务版本分开，不再互相冒充。
  const shellVersion = $derived(version);
  const serviceVersion = $derived(status?.version || "");
  // #1044 B13：壳与内核的版本关系由 daemon 下结论（status.shell_relation：
  // same / shell_older / shell_newer；壳没报版本时为 null = 不提示）。
  const shellRelation = $derived(status?.shell_relation ?? null);
  const versionsDiffer = $derived(!!shellRelation && shellRelation !== "same");
  const shellIsStale = $derived(!!installedVersion);
  // #1066：发行通道由壳按版本规则判（version_cmp::is_test_build），前端不查版本串。
  let isTestBuild = $state(false);
  invoke("is_test_build")
    .then((v) => (isTestBuild = !!v))
    .catch(() => {});
  // DAE-04 + UPD-06 (#616)：**分向**。服务旧（且壳不旧）才是「重启后台服务」的
  // 场合；旧实现只判"不一致"、不判方向，于是在"壳旧/服务新"方向按了永不收敛
  // ——杀 daemon 拉起来的还是同版本，按钮永远不消失（0.7.5 真机现场）。
  const serviceIsStale = $derived(shellRelation === "shell_newer" && !shellIsStale);
  // 人性化时间的「现在」——随每次 refresh 一起推进，行文案不会停在旧相对时间
  let nowMs = $state(Date.now());

  async function call(method, params = {}) {
    return await callDaemon(method, params);
  }

  // UI-04b：所有短反馈统一委托官方 Sonner；成功/等待/错误分别走三种含义色。
  // action：Sonner 的 toast 按钮 `{ label, onClick }`，可选。
  function flashMessage(msg, tone = "success", description, action) {
    const opts = description || action ? { description, action } : undefined;
    if (tone === "error") toast.error(msg, opts);
    else if (tone === "warning") toast.warning(msg, opts);
    else toast.success(msg, opts);
  }

  // B13：报错 toast = 正文 + 「错误代码」小字。内层是已登记 key 就显示内层（出路最具体），
  // 否则显示包装句；原始内容只进 console（lib/i18n.js errMessage）。
  // 偏离 1：窗口联系不上后台服务的那几类报错，toast 上当场给「重启后台服务」。
  function flashError(e, wrapperKey) {
    const m = errMessage(e, wrapperKey);
    const action = offersServiceRestart(m.key)
      ? { label: t("ui.restart_service"), onClick: () => restartDaemonProcess("recover") }
      : undefined;
    flashMessage(m.text, "error", errCodeLine(m), action);
  }

  // 首页提示分级 L1：备份完全停了（服务没在跑 / 找不到照片库）。在场时它就是首页结论，见 lib/homeBlocker.js。
  const blocker = $derived(homeBlocker(serviceState, status, serviceReason));
  // #639：搬迁期间整个窗口锁住——下面的界面不可操作（inert），只显示进度；服务那边同样拒绝一切写。
  const relocLock = $derived(status?.relocating === true);

  // #1253：照片库找不到——状态变化时让壳强提示一次；「重新检查」如实回答。
  const libraryAlert = createLibraryAlert(invoke, getLocale);
  let lastRelocateError = null;
  let lastRelocateLeftover = null;
  let libraryRecheckBusy = $state(false);
  async function recheckLibraryNow() {
    libraryRecheckBusy = true;
    try {
      // 10-29 定稿：「仍然找不到」是一次性结果，用 toast 说；阻断卡片本身不变。
      if ((await recheckLibrary(callDaemon)) === "still_missing") {
        flashMessage(t("ui.library_missing_still"), "warning");
      }
    } catch (_) {
      // 后台正在带着库重启（连接断了）或暂时连不上：等下一次 refresh 看新状态。
    } finally {
      libraryRecheckBusy = false;
    }
  }

  async function refresh() {
    try {
      status = await call("status", { shell_version: version });
      void showLowSpaceNotice(status.low_space_notice);
      libraryAlert.sync(status.library_missing);
      // #639：上一次搬迁没成——提示一次原因（同一条不重复提示）。
      if (status.relocate_error && status.relocate_error !== lastRelocateError) {
        flashMessage(t("ui.relocate_failed", { err: errText(status.relocate_error) }), "error");
      }
      lastRelocateError = status.relocate_error ?? null;
      // F6：搬完了、原目录删不干净——告诉用户残留在哪（同一处只提示一次；设置页常驻显示到删掉为止）。
      if (status.relocate_leftover && status.relocate_leftover !== lastRelocateLeftover) {
        flashMessage(t("ui.relocate_leftover", { dir: status.relocate_leftover }), "warning");
      }
      lastRelocateLeftover = status.relocate_leftover ?? null;
      pendingCount = status.pending_pairs ?? 0;
      // UX-08: pending 全量列表（pairing.pending，只读）——列表化显示
      // 的基础；拿不到时回退数量（老 daemon 升级过渡）。
      // 每项可能是 {name}（新 daemon）或纯字符串（老 daemon）——
      // 统一 normalize 成对象。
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
      // 弹窗里的块按「申请」对齐（lib/pairRequests.js）。新申请到达就自动弹出、
      // 内容立即可用——不管二维码弹窗开没开；首页横幅只是关掉弹窗后的再入口。
      // 弹窗何时收起由块决定（open 条件），不看队列是否为空。
      const synced = syncRequests(pairRequests, pendingList);
      // #1875：非码错的提交失败（如连不上后台）发生时，队列往往也读不到——
      // 这时按队列对齐会把这块连同弹窗内的错误一起收掉，用户什么也看不到。
      // 队列读不到就留着带错误的块；队列读到了、里面确实没有它，才随「请求被
      // 移除」一起消失（下面的清理顺手把它的错误也清掉）。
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
        // 弹窗同时只留一个：确认弹窗打开时把还开着的大图查看器关掉。两个遮罩
        // 同 z-50，查看器后渲染仍盖在上面，被 inert 后用户看到的是一层点不动
        // 的查看器，可操作的确认弹窗反而在底下（CodeRabbit）。两个 open 翻转
        // 落在同一轮更新里：背景 inert 与焦点的交接由 dialog 组件按栈接管
        //（谁标谁摘、焦点归最上层），这里不用关心顺序（#1132 独立评审阻断）。
        photoViewer = null;
        showConfirmModal = true;
      }
      // DEV-03 + #1577：主列表要渲染「已配对」与「已断开」两组，而「已断开」的
      // 行带 departed 状态（departed_by = device/identity），所以用 include_departed
      // 拿全量；「已移除」（removal === "removed"）的行已随 #1577 不再渲染，由前端
      // 分组（deviceGroups）时过滤掉。
      try {
        const d = await call("devices.list", { include_departed: true });
        devices = d.devices ?? [];
        lastBackupOverallWire = d.last_backup_overall ?? null;
        devicesError = null;
      } catch (e) {
        // DESK-63 (#946): a data error stays in the data area. It must not
        // flip the service state — that was the bug: any failure in this
        // try-block used to make the overview say "not running".
        devicesError = errMessage(e);
      }
      nowMs = Date.now();
      // T-091: 水位数据单独容错——拿不到不拖垮整页（保留上次值）
      try {
        const w = await call("device.watermarks");
        watermarks = Object.fromEntries((w.watermarks ?? []).map((x) => [x.node_id, x]));
      } catch (_) {}
      // AUDIT-01: 审计事件流 v2（配对/吊销/外部删除/Flow 事实）——活动页
      // 主数据源。#1044 B1：给用户看哪些由 daemon 决定，且在截断之前过滤
      // （visibility:"user"），逐文件的 ingest.* 不再占 500 条窗口。
      try {
        const au = await call("audit.list", { limit: 500, visibility: "user" });
        auditEvents = (au.events ?? []).slice().sort((x, y) => (y.ts ?? 0) - (x.ts ?? 0));
        auditError = null;
      } catch (e) {
        // AUDIT-07（#499）：这里原来是 `catch (_) {}`——失败被吞掉，活动记录页
        // 只是变空（跟「确实还没有记录」长得一模一样）。改成把错误显示在那一页上。
        auditEvents = [];
        auditError = errMessage(e, "ui.log_load_failed");
      }
    } catch (e) {
      // DESK-63 (#946): only the `status` probe can reach here now
      // (devices.list has its own catch below; watermarks /
      // audit were already individually guarded). This is a data failure
      // for THIS refresh — not a service-state decision. The Rust event
      // stream owns that, and the failure reason is in desktop.log.
      // Clear stale counts, but leave the service state alone.
      status = null;
      void e;
    }
  }

  // AUDIT-02：文案与身份由 auditProjection.js 统一渲染，页面只传当前设备
  // 索引；可见集与计数分类由 daemon 给出（#1044）。

  // 2026-08-18（用户反馈④）：精确时刻——humanTime 的相对说法（"昨天
  // 14:32"/"周三"/"08-11"）读起来舒服，但超过 7 天就只剩日期没有钟点，
  // 排查"到底几点传的"时不够用。活动记录页给每行补一条精确时间小字，
  // 只在这一页用（总览"最近动静"迷你卡仍然只要一行相对时间）。
  function exactTime(tsMs) {
    if (typeof tsMs !== "number" || !Number.isFinite(tsMs) || tsMs <= 0) return null;
    const d = new Date(tsMs);
    const p = (n) => String(n).padStart(2, "0");
    return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
  }
  // AUDIT-01: 批次备份的 backup.started/backup.finished 会话审计已经
  // 随本卡移除（card 决定：旧 batch backup.* 不再作为任何活动页或统计
  // 来源）——耗时统计随之一起下线，不拿批次到达时间伪造一个「耗时」出来
  // （没有会话起止）。

  // MOB-29: 用户点过「知道了」的时刻——**只压住这一刻及之前的删除**，
  // 之后再删又会出来（一次 dismiss 不换来永久静默）。刻意只存在内存里：
  // 落盘就得管迁移和过期，而警告本身只有 24h 寿命，重开 App 再看到一次
  // 是可接受的（而漏掉一次删除警告不可接受）。
  let deleteWarnDismissedAt = $state(0);
  const deleteWarning = $derived(
    externalDeleteNotice(auditEvents, nowMs, { dismissedAt: deleteWarnDismissedAt })
  );

  // AUDIT-02：活动表只展示用户结果、数据风险和安全事实——可见集由
  // daemon 给出（audit.list visibility:"user"），这里不再二次过滤。
  const visibleAudit = $derived(auditEvents);
  // AUDIT-01: 本周「新备份/去重跳过」统计原本读 backup.finished 的
  // ingested=/duplicates= 汇总；该审计事件已随本卡移除（card 决定：
  // 旧 batch backup.* 不再作为任何活动页或统计来源），且 Flow 路径的
  // `flow.round.finished` payload 口径尚未约定同名字段——不编造数字，
  // 这张统计条本身随之下线（模板同步移除，见 log 页头部）。

  // PRES-01: sub 槽接 devices.list[].presence 三档（online 优先展示连接
  // 路径事实：已直连/经中继；心跳新鲜无活连接 → 「在线」；recent →
  // 「x 分钟前在线」；offline → 「离线，最后在线 <时间>」/「等待下次备份
  // 上报」）。哨兵红优先级高于 presence——一台设备两个真相时先说要紧的。
  // DESK-07: 设备行状态点色 map（语义色仅 safe/wait/idle/act 四种，
  // 颜色值全来自 tokens.css，见其注释）
  const DOT_BG = { idle: "bg-idle", act: "bg-act", safe: "bg-safe", wait: "bg-waiting" };

  // #1044 B4：行状态（含优先级：已断开 > 需要看看 > 正在传输 > 在线态）
  // 由 daemon 给出（devices.list 的 `row_state`），这里只按结论取文案。

  // 设计稿离线版：总览标题副标题是"全家 N 张照片…"+"最近一次备份：
  // <时间> · 来自 <设备>"，不是"已配对设备 N 台 · 照片库 M 张"——
  // 取所有设备水位里 last_backup_at 最大的那条，真实数据，没有就
  // 优雅退回旧文案（没备份过/watermarks 还没加载完时不假装有数据）。
  // #1066：由 daemon 在 devices.list 里给结论（{at, name} | null），前端不再拿水位推导。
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

  // auto = 快到期时的自动换码（计次、失败不弹提示：码到期后自会盖住，给刷新按钮）。
  async function startPairing({ auto = false } = {}) {
    showPairModal = true; // T4: 二维码是弹窗模块，不是常驻卡片
    if (!auto) qrAutoRefreshes = 0;
    qrRefreshing = true;
    qrError = null;
    try {
      const r = await call("pairing.start");
      qrText = r.qr;
      qrExpiresAt = Number.isFinite(r.expires_at_ms) ? r.expires_at_ms : null;
      qrNow = Date.now();
      // 二维码由壳生成 SVG（src-tauri/src/pair_qr.rs）：npm qrcode 与
      // freezePrototype 冲突会整页白屏。矢量图，弹窗内 360px 照样清晰。
      const svg = await invoke("pair_qr_svg", { text: r.qr });
      qrDataUrl = "data:image/svg+xml;charset=utf-8," + encodeURIComponent(svg);
    } catch (e) {
      // F4：失败就在弹窗里说原因 + 「重试」，不再停在「正在生成配对码…」一直转圈。
      // 自动换码失败时手上那张码还能用到过期，过期后再盖住、给刷新——不打断。
      // 手动的失败：清掉旧码，免得旧码（或它过期的遮罩）盖住失败原因。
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

  // #1264：弹窗显示期间每秒拿当前时刻比一次失效时刻（不只设一个到期定时器：Mac 睡眠、窗口在后台时
  // 定时器会被推迟，醒来那一刻就要判对）；回到前台立即比一次。弹窗收起（任何途径）即停。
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
    // #1122：二维码关了，配对窗口随之关闭——收回未用的令牌，未配对的设备
    // 从此连不进来（已提交申请的那台照常能等结果）。失败不打扰用户：令牌
    // 最多 10 分钟后自然过期。
    call("pairing.stop").catch(() => {});
  }

  /* 扫码有困难的退路：复制配对串本文，用户自己找办法传给手机（隔空
   * 投送/微信自己发自己）。剪贴板失败静默不打扰——这是个次要退路，
   * 不是关键路径。 */
  async function copyPairString() {
    if (!qrText) return;
    try {
      await navigator.clipboard.writeText(qrText);
      flashMessage(t("ui.pair_string_copied"));
    } catch {
      // 静默——剪贴板权限问题不值得打断用户，主路径还是扫码。
    }
  }

  /* 设计稿 v2 对齐：卡片级「无法扫码？复制配对串」——不打开弹窗，静默
   * 取一次配对串（pairing.start 每次调用即轮换，与弹窗「刷新二维码」
   * 同一语义）复制；失败静默。主路径仍是扫码，这是退路。 */
  async function copyPairQuiet() {
    try {
      const r = qrText || (await call("pairing.start")).qr;
      qrText = r;
      await navigator.clipboard.writeText(r);
      flashMessage(t("ui.pair_string_copied"));
    } catch {
      // 静默
    }
  }

  // 弹窗里的块：一块 = 一次申请（id = node_id + requested_at），带自己的阶段
  // input / busy / failed（见 lib/pairRequests.js）。验证码也按申请存——同一台手机
  // 重新扫码是新申请，从干净状态开始。
  let pairRequests = $state([]);
  let pairCodes = $state({});
  // #1875：配对确认弹窗里「非码错」的提交失败（连不上后台、IO 错等），按申请 id
  // 存 errMessage 形状。弹窗打开期间背景整树 inert（dialog.svelte），顶层 toast
  // 也在 inert 里——读屏播报和键盘都到不了，所以这类错误改成在弹窗内用
  // role="alert" 呈现；重新提交、改验证码、请求被移除或服务恢复后清掉。
  let pairErrors = $state({});

  // Esc / 右上角关闭 / 点遮罩：只收起弹窗，不等于拒绝——请求留在首页「待处理」，可再打开。
  // 已作废的块随之确认掉（主人已经看到了）。
  function closeConfirmModal() {
    showConfirmModal = false;
    pairRequests = pairRequests.filter((r) => r.phase !== "failed");
  }

  // #1875：弹窗内错误按申请 id 存，清的时候只动这一条（一次失败不该抹掉
  // 另一台设备刚报出来的原因）。
  function clearPairError(id) {
    if (!(id in pairErrors)) return;
    const next = { ...pairErrors };
    delete next[id];
    pairErrors = next;
  }

  // 弹窗内的「重启后台服务」：服务回来后，这条「连不上后台」的错误就过时了，清掉。
  async function restartPairService(id) {
    if (await restartDaemonProcess("recover")) clearPairError(id);
  }

  // 作废块的「重新显示二维码」：关掉这一块，收起确认弹窗，走首页「显示配对二维码」同一个入口。
  // 不想重来就点右上角 ✕（closeConfirmModal）。
  function showQrAgain(id) {
    pairRequests = removeRequest(pairRequests, id);
    showConfirmModal = false;
    startPairing();
  }

  async function confirmPair(accept, item, code = null) {
    const id = requestId(item);
    const row = pairRequests.find((r) => r.id === id);
    if (row?.phase === "busy" || row?.phase === "failed") return;
    // 重新提交 = 上一次失败的那条提示已经过时，等这次的结果说话。
    clearPairError(id);
    pairRequests = setPhase(pairRequests, id, "busy");
    try {
      // UX-08: 逐台处理——pairing.confirm 精确确认该台。#1044：横幅与弹窗
      // 都显式传要决定的那一台（node_id），不靠「不带参数 = daemon 队首」。
      //
      // DEV-04: 定位必须按 node_id。老设备改过名之后，弹窗上显示的是
      // 桌面的名字，而队列里存的是手机自报名——继续按名字找就是
      // NOT_FOUND，业主再也批不了这台设备（正是本卡要保的那个场景）。
      const r = await call("pairing.confirm", {
        accept,
        node_id: item?.node_id,
        device_name: item?.name,
        // #1118：允许 = 输入手机显示的验证码；拒绝不带码。
        code: accept ? code : null,
      });
      // DEV-06: 结果提示的名字以设备表为准。`r.device` 是队列里的自报名
      // （SM-S9210），弹窗标题用的却是 pending 行里 daemon 解析过的名字
      // （客厅的手机）——同一次操作两个名字。
      // `r.device` 留作最后兜底（列表取不到）。
      const shown = pairResultName(item, r);
      const toast = pairConfirmToast(accept, r, shown);
      flashMessage(t(toast.key, toast.params), toast.tone);
      pairRequests = removeRequest(pairRequests, id);
    } catch (e) {
      if (accept && errKey(e) === "ui.err_pair_code_wrong") {
        // #1118：码错 = 这次申请作废（daemon 已撤）。块停在终态，主人点「知道了」才消失。
        pairRequests = setPhase(pairRequests, id, "failed");
      } else if (showConfirmModal) {
        // #1875：弹窗开着时非码错失败不走走顶层的 flashError——弹窗打开期间背景整树
        // inert，那条 toast（连同「重启后台服务」按钮）读屏和键盘都够不到。错误留在
        // 这一块里，弹窗内用 role="alert" 播报，恢复操作也放进弹窗。
        pairErrors = { ...pairErrors, [id]: errMessage(e, "ui.confirm_failed") };
        // 还在队列里就回到可输入；不在了下一轮对齐会收掉。
        pairRequests = setPhase(pairRequests, id, "input");
      } else {
        // 首页横幅上的「拒绝」不经过弹窗（背景不 inert），照旧用 toast 说。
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

  // ── NAME-01: 设备改名（decisions ② ID 与显示名分离）──────────────
  // 点设备名 → 变输入框；回车/失焦保存（空名/未改动不提交）；Esc 取消。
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
    if (!trimmed || trimmed === target.name) return; // 空名/未改动 = 不提交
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
      // #1150：揭示由壳完成，网页不碰路径。
      await openLibraryDir({ reveal: () => invoke("reveal_library") });
    } catch (e) {
      flashError(e, "ui.open_failed");
    }
  }

  // NET-13: 打开某台设备自己的存储目录。路径由 daemon 给（#1044
  // `device.folder`：与入库落位同一口径的绝对路径；该设备还没备份过时
  // daemon 退回 originals/），桌面不再自己拼路径。
  async function openDeviceFolder(nodeId) {
    try {
      // #1150：路径由壳向 daemon 取并揭示，网页不经手。
      await invoke("reveal_device_folder", { node_id: nodeId });
    } catch (e) {
      flashError(e, "ui.device_open_folder_failed");
    }
  }

  async function chooseFolder() {
    // #1150：系统对话框由壳弹，选定的目录留在壳里，这里只拿到展示用的字符串。
    const dir = await invoke("pick_library_dir", {
      title: t("ui.change_title"),
      fromDefault: false,
    });
    if (!dir) return;
    // #639：先预检（别的库 / 嵌套 / 网络盘 / 重名 / 空间不够当场拒绝），确认框里写明最终位置；
    // 选的文件夹里已有别的东西就额外提示（照片会和它们放在一起，我们不动它们）。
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
      // #639：更改位置 = 整库搬迁（手机不重扫码、不重传）。后台服务校验、落计划后自己重启去搬，
      // 搬迁期间整个窗口锁住、只显示进度（lib/homeBlocker.js）。
      await invoke("relocate_library", { dryRun: false });
      flashMessage(t("ui.change_saved", { dir: check?.to ?? dir }));
    } catch (e) {
      flashError(e, "ui.save_failed");
    }
  }

  // DESK-10: 导出走桌面壳本地组装的 export_logs_bundle（不是 daemon 的
  // logs.export IPC）——daemon 起不来时这个入口必须照样出包，那正是最
  // 需要日志的场景。daemon 活着时壳会把它那三份（diag/devices/audit）
  // 附进同一个包。
  // #550：入口在托盘菜单——Rust 先把窗口拉到前台，再发
  // `export-logs-requested`，这里收到后照旧导出、照旧 toast + 在 Finder 里展示。
  // 导出要起 diag 子进程（壳侧已移出主线程），等待期间再次触发（托盘菜单连点）不重入：
  // 两次导出会写同一个 zip。
  let exportingLogs = false;
  async function exportLogs() {
    if (exportingLogs) return;
    exportingLogs = true;
    try {
      // #1122：诊断包由用户选择保存位置，不再写进照片库目录；取消就什么都不做。
      // #1150：保存对话框由壳弹，导出后壳也负责在 Finder/资源管理器中展示。
      const r = await invoke("export_logs_bundle");
      if (!r) return;
      flashMessage(t("ui.logs_exported", { path: r.zip }));
    } catch (e) {
      flashError(e, "ui.export_failed");
    } finally {
      exportingLogs = false;
    }
  }

  // DESK-23 (#172)：Rust 侧每次关窗都会发 `hidden-to-tray`，要不要弹在这里判。
  // 判定规则本身抽在 trayHint.js 里单测（macOS 那条没 Mac 验不了端到端，
  // 但规则可以测）；这里只负责读写标记和真正把话说出来。
  // #1043：要不要提示由 Rust 侧平台适配器回答（platformUx.js 的 platform_ux）。
  async function onHiddenToTray() {
    let shown = null;
    try {
      shown = localStorage.getItem(TRAY_HINT_SHOWN_KEY);
    } catch {
      // 隐私模式/存储被禁时 localStorage 会抛。当成"没提示过"继续走：
      // 多提示一次可以忍，静默不行。
    }
    if (!shouldShowTrayHint(await loadPlatformUx(), shown)) return;
    try {
      localStorage.setItem(TRAY_HINT_SHOWN_KEY, "1");
    } catch {
      // 同上，置不上就下次还会提示——不影响这次把话说清楚。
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
  // #667：壳启动时 Rust 侧自动换内核的阶段（idle / deferred / restarting / done / failed）。
  // deferred = 正在传输、推迟换版（界面说事实句，不是失败）；restarting 时不给手动按钮，
  // 免得和自动那次叠成两次重启。done 之后靠状态刷新让「重启后台服务」行自然消失。
  let kernelPhase = $state("idle");
  function onKernelPhase(ev) {
    kernelPhase = ev?.payload || "idle";
    if (kernelPhase === "done" || kernelPhase === "failed") refresh();
  }
  onMount(() => {
    // I18N-03 (#492)：托盘菜单跟窗口同一种语言——把这里判出来的语言报给
    // Rust 壳，它从同一份 assets/i18n 取托盘文案。失败只影响托盘语言，静默。
    invoke("set_tray_locale", { lang: getLocale() }).catch(() => {});
    loadPlatformUx()
      .then((ux) => (platformUx = ux))
      .catch((e) => console.warn("[platform_ux] unavailable:", e));
    checkWizard();
    // DESK-02①: 更新检查放首次 status 落地后（#852 起 test / stable 同一条插件路径，
    // 通道由构建期写进插件的清单地址决定，不再在前端推导）。
    refresh().then(() => checkForUpdate(false));
    // IPC-02: 事件驱动为主——daemon 事件（扫码/配对落定/备份落地/设备
    // 变化）即时刷新；轮询降级为 60s 兜底对账（防漏事件，不再是主通道）。
    timer = setInterval(refresh, FALLBACK_REFRESH_MS); // 契约: 兜底对账 60s
    // 订阅线程在 src-tauri setup 启动（start_event_stream），事件经
    // `daemon-event` 转发——这里只负责收。
    listen("daemon-event", onDaemonEvent).then((f) => (unlisten = f));
    // DESK-23 (#172): 关窗藏到托盘时 Rust 发来的通知。
    listen("hidden-to-tray", onHiddenToTray).then((f) => (unlistenTray = f));
    // DESK-36 (#456): 托盘停止服务后 Rust 发来的通知。
    listen("service-stopped", onServiceStopped).then((f) => (unlistenStopped = f));
    // #550: 托盘「导出诊断包」——窗口已被 Rust 拉到前台，结果走 toast。
    listen("export-logs-requested", exportLogs).then((f) => (unlistenExportLogs = f));
    // #667：自动换内核的阶段——先挂监听，再读一次当前值（事件可能早于监听发出）。
    listen("kernel-convergence", onKernelPhase).then((f) => (unlistenKernel = f));
    invoke("kernel_convergence_phase")
      .then((p) => (kernelPhase = p || "idle"))
      .catch(() => {});
    // #1063：上次安装失败留下的标记——读一次，主界面顶部给横幅。
    loadUpdateFailure();
    // DESK-63 (#946): service state is event-driven. Subscribe first, then
    // read the snapshot — the event may fire before the listener is ready.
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

  // IPC-02: daemon 事件 → 即时刷新。事件是加速器，丢了也有 60s 兜底
  // 对账——全量 refresh() 简单可靠（本地 IPC 快、事件频率低）。
  function onDaemonEvent(ev) {
    const name = ev?.payload?.event;
    if (!name) return;
    // DESK-05 + 照片墙同步: activity.appended（备份审计落地）/
    // device.changed（水位推进）/ timeline.invalidated（WATCH-01 秒级
    // 监听 + SYNC-01 对账：Finder 删除/新增）任一发生都要让照片墙感知
    // 到——但 2026-08-17 改成增量合并，不再整墙清空重拉（见
    // syncPhotosWallIncremental 注释：清空重拉会让已经渲染好的缩略图
    // 全部销毁重建，来一次事件卡一下，照片多的库尤其明显）。
    if (
      name === "activity.appended" ||
      name === "device.changed" ||
      name === "timeline.invalidated"
    ) {
      syncPhotosWallIncremental();
    }
    // 事件帧 {event, data}——data 是占位/增量提示，具体状态一律全量拉。
    refresh();
  }

  // 照片墙硬重置——手动"刷新"按钮专用，用户主动要求"就要最新真相"时
  // 才整墙清空重拉，代价（缩略图重新请求+滚动位置归零）用户自己选的，
  // 不是背着用户在后台悄悄发生。唯一的后台调用是 DESK-38 的「服务恢复、
  // 墙是空的」（onServiceBackOnline）——空墙没有缩略图和滚动位置可丢。
  function resetPhotosWall() {
    photosGen++;
    photosLoaded = false;
    photos = [];
    photosNext = null;
  }

  // DESK-38 (#475)：服务从不可达变可达。设备/活动/审计每次 refresh() 都全量
  // 重拉，自己会跟上；照片墙不会——停服时进过照片页，首拉失败后
  // photosLoaded 照样置 true、墙留空，之后只有 daemon 事件才会同步它，服务
  // 刚起来又没有新照片就永远空着（要重开 App）。
  //
  // 墙是空的 → 打回「未加载」，在照片页上时 $effect 立刻重拉，不在照片页
  // 则进页时拉。墙上已经有照片 → 只做增量对账：一次 IPC 超时也会让 refresh
  // 记成「离线」，下一轮成功时不许把满墙缩略图清掉、滚动位置打回顶部。
  function onServiceBackOnline() {
    if (photos.length > 0) syncPhotosWallIncremental();
    else resetPhotosWall();
    // #551：停服期间进视口的缩略图 thumb.get 失败成了灰块；墙不重建 DOM，
    // 就由这个代际让失败态格子（且只有它们）在可见时重取一次。
    thumbServiceEpoch++;
  }
  let thumbServiceEpoch = $state(0);

  // DESK-63 (#946): the Rust shell owns the service state and pushes every
  // transition. This function only renders it; `refresh()` never writes it.
  function applyServiceState(next, reason) {
    if (!next) return;
    const previous = serviceState;
    serviceState = next;
    serviceReason = reason ?? null;
    // 向导要不要显示取决于「服务是否在线」，那是 Rust 一侧的状态——每次服务状态
    // 变化都重读 wizard_state，拿 Rust 的结论（#1045）。
    checkWizard().catch(() => {});
    if (next === "running") {
      clearTimeout(selfHealRetry);
      if (isServiceRecovery(previous, next)) onServiceBackOnline();
      refresh();
    } else if (next === "unreachable") {
      maybeSelfHeal();
    } else if (next === "stopped") {
      clearTimeout(selfHealRetry);
      // 托盘停止先走到这里、再弹 toast：上面已经按 Rust 的结论重读了
      // wizard_state（用户停的不会被当成向导中途退出）。
    }
  }

  // DESK-36 (#456): self-heal is now triggered by the state transition to
  // `unreachable`, not by a failed data refresh. The Rust side re-reads the
  // stop marker at call time, so a stale wizard cache cannot revive a service
  // the user stopped.
  async function maybeSelfHeal() {
    // One retry chain per unreachable episode. The old code got this for
    // free from the 60s refresh; now state is event-driven, so the retry
    // has to live here.
    if (serviceState !== "unreachable") {
      clearTimeout(selfHealRetry);
      return;
    }
    clearTimeout(selfHealRetry);
    // 要不要自愈（配置过、且不是用户主动停的）由 Rust 的 `self_heal_allowed`
    // 在调用那一刻判；前端只管冷却节流，不拿向导状态自己拼一份判据（#1045）。
    const now = Date.now();
    const wait = SELF_HEAL_COOLDOWN_MS - (now - lastSelfHealAttempt);
    if (wait > 0) {
      // Keep the retry chain alive; clearing the timer at the top must not
      // drop a pending attempt.
      selfHealRetry = setTimeout(maybeSelfHeal, wait);
      return;
    }
    lastSelfHealAttempt = now;
    try {
      await invoke("self_heal_daemon");
    } catch (_) {
      // Best effort; the offline card's start button is the fallback.
    }
    if (serviceState === "unreachable") {
      selfHealRetry = setTimeout(maybeSelfHeal, SELF_HEAL_COOLDOWN_MS);
    }
  }

  // 照片墙窗口对账 —— 判据全部在 src/photoWall.js（纯函数 + 单测）。
  //
  // 墙持有的是「按拍摄时间降序的前 K 条」这个**前缀窗口**。对账 = 重取同一个
  // 窗口，按 hash 三向合并：新增插入 / 已有原地更新 / 窗口内消失的移除。
  //
  // 为什么不是"只拉第一页 + 只插新 hash"（2026-08-17 那版）：墙按拍摄时间排，
  // 而到达顺序与拍摄时间无关（手机按 MediaStore 修改代号升序扫）。第一页被
  // 较新的占满之后，后到的老照片永远不出现；已有条目的缩略图/尺寸到齐也刷
  // 不出来；外部删除更是永不消失（DESK-06 修过的问题悄悄回来了）。用户
  // 2026-08-20 用 186 张、拍摄时间跨 7 个月的库全撞上了。
  //
  // 为什么不卡：卡顿来自 `photos = []` 销毁全部缩略图 DOM，**不来自重取几十
  // 条元数据**。reconcilePhotoWall 对没变的条目保持同一个对象引用，Svelte 的
  // keyed each 不会重建 DOM，缩略图（按 hash 独立请求 + 缓存）也不会重发。
  let photosSyncing = false;

  async function syncPhotosWallIncremental() {
    if (!photosLoaded || photosSyncing) return; // 首拉交给进页时的 $effect
    photosSyncing = true;
    const gen = photosGen;
    try {
      // 重取**当前已加载的整个窗口**，不是只取第一页。
      const held = photos.length;
      const fresh = [];
      let cursor = null;
      let reachedEnd = false;
      // 上限 = 窗口 + 一页：给"同步中新到达"留出空间，同时防止用户滚很深时
      // 每次事件都把整库拉一遍。超出上限就不 reachedEnd，移除判据自动收紧到
      // "只删覆盖区间内缺席的"，不会误删深层分页的条目。
      const cap = held + PHOTOS_PAGE_SIZE;
      while (fresh.length < cap) {
        const r = await call("timeline.page", { cursor, limit: PHOTOS_PAGE_SIZE });
        const items = r.items ?? [];
        fresh.push(...items);
        cursor = r.next ?? null;
        if (!cursor) {
          reachedEnd = true;
          break;
        }
        if (items.length === 0) break; // 防御：有 cursor 却空页，别转圈
      }
      if (gen !== photosGen) return; // 同步途中墙被重置了（DESK-38），交给首拉
      const merged = reconcilePhotoWall(photos, fresh, reachedEnd);
      if (merged.added || merged.updated || merged.removed) {
        photos = merged.items;
        // 窗口末尾可能因为新增/移除而移动——游标跟着走，否则往下滚会跳条或重条。
        if (reachedEnd) photosNext = null;
      }
    } catch (_) {
      // 静默失败——不影响墙上已有内容，下次事件/60s 兜底再试。
    } finally {
      photosSyncing = false;
    }
  }

  // UPD-01: 启动时检查一次更新（tauri-plugin-updater；manifest 在
  // tauri.conf.json endpoints，release 资产直链——draft/无 release 时
  // 404 = 无更新，静默）。失败静默，绝不打扰用户。
  // UPD-01 / #616：check 阶段失败记为 updatePhase = "failed"（不弹窗），
  // 与「没有新版本」（up-to-date）分开，不把网络问题伪装成已是最新。
  // T-081: 设置页「检查更新」手动入口复用同一函数。形参 `manual` 目前未被读取：
  // 自动与手动检查都把结果写进 updatePhase（含 up-to-date / failed），由设置页展示。
  // #852：test 通道与 stable 走同一条插件应用内更新（检查 → 下载 → 验签 → 替换 → 重启），
  // 只有清单地址不同。地址是构建期写进插件配置的：tools/release/tauri-config.mjs 在 test 版本上
  // 把 endpoints 换成 test-channel 里本端的分端清单（macOS = manifest-macos.json，
  // Windows = manifest-windows.json），这里不再区分通道。

  // UPD-06 (#616)：更新流程 = **显式状态机**。界面只呈现，不靠用户猜。
  // idle → checking → (up-to-date | available → downloading → installing → installed → relaunching) | failed
  let updatePhase = $state("idle");
  let updateProgress = $state(null); // 0..100；null = 总长未知（不画百分比）
  let updateError = $state(null); // B13：{ text, code }
  let pendingVersion = $state("");
  // 忙的时候按钮必须禁用：既防重复点击（同一份更新被下两遍），也让"过程就在眼前"。
  const updateBusy = $derived(
    updatePhase === "checking" ||
      updatePhase === "downloading" ||
      updatePhase === "installing" ||
      updatePhase === "relaunching"
  );

  // #1063：上一次安装失败（安装器 `.onInstFailed` 写的标记）。App 启动读一次，
  // 在主界面顶部给横幅：重试 / 手动下载 / 关闭。关闭或重试都会清标记。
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

  // 换壳（UPD-06）：壳旧时点「立即重启 App」。Rust 侧先试系统路径（launchd
  // kickstart：杀 + 拉都不在壳里发生），不行退化到壳自己重启；都走不到才报错。
  async function relaunchShellNow() {
    updateError = null;
    // 先进 relaunching：按钮随 updateBusy 置灰，等 launchctl 期间不能再点一次。
    updatePhase = "relaunching";
    try {
      await invoke("relaunch_shell");
    } catch (e) {
      updatePhase = "installed";
      flashMessage(t("ui.update_relaunch_failed"), "warning");
      console.warn("[updater] relaunch_shell failed:", e);
    }
  }

  // DAE-04: 桌面壳更新后手动重启后台服务——杀旧 daemon，靠 launchd 拉起
  // 磁盘上的新版本（Windows 无 KeepAlive 语义，Rust 命令内显式重拉）。
  // 成功/失败都明说：版本真变了才报成功；没变 = 服务文件没更新，提示重装。
  let restartingService = $state(false);
  // purpose：`update` = 设置页「立即重启」（服务还是旧版本）；`recover` = 失联报错 toast /
  // 首页阻断卡上的「重启后台服务」。两种场景对「版本没变」的说法不同（lib/restartOutcome.js）。
  // 返回值：重启命令跑完了（true）还是被取消/失败了（false）——#1875 的弹窗内
  // 恢复按钮靠它决定能不能把那条陈旧错误清掉。
  async function restartDaemonProcess(purpose = "update") {
    if (restartingService) return false;
    const yes = await confirmDialog(t("ui.restart_service_confirm_body"), {
      title: t("ui.restart_service_confirm_title"),
      kind: "warning",
    });
    if (!yes) return false;
    restartingService = true;
    try {
      // DESK-44 (#606)：宽限期内 daemon **还没答上** ⇒ **不说失败**（still_starting），
      // 3 秒状态轮询会在版本一致后自己把这一行收掉。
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
    // UPD-06 (#616)：防重复点击（按钮同时禁用，双保险）。旧实现两个都没有，
    // 同一份更新会被下两遍。
    if (updateBusy) return;
    updateError = null;
    updateProgress = null;
    updatePhase = "checking";
    let update;
    try {
      // #1151：清单请求有总时长上限（插件的 timeout 选项，毫秒），更新源不回应时不会一直挂着。
      update = await checkUpdate({ timeout: UPDATE_CHECK_TIMEOUT_MS });
    } catch (e) {
      // ⚠️ #616：**检查失败 ≠ 没有新版本**。旧实现把两者都显示成
      // 「没有发现新版本」，于是网络/代理问题会伪装成"已是最新"
      // （10-01 真机就是被这句误导的）。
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
      // B15：按钮直接说点了会怎样。
      okLabel: t("ui.update_install_btn"),
      cancelLabel: t("ui.update_cancel_btn"),
    });
    if (!ok) {
      updatePhase = "idle";
      return;
    }
    // #1060：下载 → 暂停 daemon → 安装（两平台一致），顺序在 updateFlow.js。
    // 暂停放在下载之后：下载期间备份不被打断；暂停由壳侧完成（不写用户停止标记）。
    try {
      await runUpdate({
        // #1121：下载与安装走壳的命令（安装前校验发布者），不直接调插件。
        update: verifiedUpdate(update),
        pauseDaemon: () => invoke("pause_daemon_for_update"),
        // 失败恢复必须走 resume_after_failed_update：先关「为更新暂停」窗口再自愈。
        selfHeal: () => invoke("resume_after_failed_update"),
        onPhase: (p) => (updatePhase = p),
        // UPD-06 (#616)：官方进度回调是"过程可见"的唯一来源；总长拿不到时
        // 保持 null（只画不确定态，绝不编假百分比）。
        onProgress: (pct) => (updateProgress = pct),
        warn: (m, e) => console.warn("[updater]", m, e),
      });
      // #1046（S-11）：装完不在这里把 daemon 拉回来——更新流程是「停 → 替换 →
      // 重启壳 → 新壳启动对账」：新壳启动时由 Rust 对账（开机自启登记 + 内核，
      // 不是用户停的才拉）。Windows 的安装器本来就会退出旧壳、拉起新壳。
      // UPD-05 (#605) + UPD-06 (#616)：装完由用户点「好」后换壳——这一跳跑的是
      // **旧壳的代码**，所以"新对话框"只对装过这一版之后的机器生效；旧壳仍会走到
      // 这里（它自己的老文案 + 老动作），这也是"存量壳只能靠 daemon owner 兜"的原因。
      // relaunch_shell：先系统路径（launchd kickstart，杀+拉都不在壳里发生），
      // 不行退化到壳自己重启；两处都走不到才提示手动完全退出重开。
      await messageDialog(t("ui.update_installed"), {
        title: "P-Pass",
        kind: "info",
        // B15：按钮写「重启」（message 的 okLabel 已弃用，用 buttons，插件 2.4.0 起支持）。
        buttons: { ok: t("ui.update_restart_btn") },
      });
      updatePhase = "installed";
      await relaunchShellNow();
    } catch (e) {
      // 失败时的自愈已在 runUpdate 里做过（#1046：用户主动停过的不拉）。
      const msg = String(e);
      // B13：系统原文只进 console，界面只说人话 + 错误代码。
      console.warn("[updater] update failed:", e);
      // UPD-06 (#616)：失败也是一个**显式状态**（原因留在界面上，可重试），
      // 不再只靠一闪而过的 toast。
      updatePhase = "failed";
      updateError = errMessage("ui.update_failed");
      // Windows「文件被占用」这类失败（pause/resume 也清不掉的：第三方占用、
      // 杀软扫描握着句柄等）给用户一句能照做的话，而不是系统原文。判据在
      // Rust 侧（#1043：按系统错误码，由平台适配器回答），这里只拿 key。
      let key = "ui.update_failed";
      try {
        key = await invoke("update_failure_key", { message: msg });
      } catch (_) {}
      updateError = errMessage(key, "ui.update_failed");
      flashError(key, "ui.update_failed");
    }
  }

  // UX-04: 徽章 = 服务态二元（运行中 / 后台服务未运行），不再展示连接
  // 状态（直连/中继是连接路径事实，不属于服务态；现状 ONLINE_DIRECT 是
  // 状态机默认值，当作徽章文案是假话）。T-081: 徽章落位侧栏底部胶囊，
  // 只说服务状态；连接状态归属每台设备行（daemon 的 devices.list 每行给出
  // presence / connection / flow_connection / row_state）。
  // #1044 B4 / #1402 卡1：「已配对 N 台」只数有授权的（手机自己断开的另计），
  // daemon 给数；总览顶部、备份状态卡、设备页都读这一组，不自己数列表。
  const pairedCount = $derived(status?.paired_devices ?? 0);
  const disconnectedCount = $derived(status?.disconnected_devices ?? 0);
  // T-092: 磁盘水位（status.disk_free_bytes/disk_total_bytes 可能 null——
  // 拿不到时三个值都是 null，设置页整行隐藏，绝不渲染 undefined/NaN）
  const diskFree = $derived(formatBytes(status?.disk_free_bytes ?? null));
  const diskTotal = $derived(formatBytes(status?.disk_total_bytes ?? null));
  const diskPct = $derived(
    diskUsedPercent(status?.disk_free_bytes ?? null, status?.disk_total_bytes ?? null)
  );
  // T-092: 总览副标题「照片库 M 张」——photo_count 缺失时整段隐藏
  const photoCount = $derived(
    typeof status?.photo_count === "number" && Number.isFinite(status.photo_count)
      ? status.photo_count
      : null
  );

  // ---- DESK-03: 照片墙（与手机同一数据源 query.timeline / thumb） ----
  // 缩略图墙分页懒加载；点开 = 原图内存展示（asset.original，不落盘）+
  // 「在 Finder 中显示」（asset.path → originals 原文件）。被外删的照片
  // 由 SYNC-01 对账从墙上自然消失（两卡独立可验）。
  const photoSources = $derived(
    typeof status?.photo_sources === "number" && Number.isFinite(status.photo_sources)
      ? status.photo_sources
      : null
  );
  const PHOTOS_PAGE_SIZE = 60;
  let photos = $state([]); // AssetMeta[]，timeline 顺序（新→旧）
  let photosNext = $state(null); // 分页游标
  let photosLoading = $state(false);
  let photosLoaded = $state(false); // 首次加载完成（区分空库与未加载）
  // DESK-38 (#475)：墙的代际——每次 resetPhotosWall 递增。重置前发出、重置后
  // 才回来的请求（比如停服时发出的首拉，失败回来时服务刚好恢复）不许把旧
  // 结果写回墙、更不许把 photosLoaded 置 true 挡住重拉。非响应式，只做比较。
  let photosGen = 0;
  let sentinelEl = $state(null); // 墙底哨兵 → 触发下一页
  let photoViewer = $state(null); // {hash, taken_at, media_type} 大图目标
  let viewerSrc = $state(null); // 大图 data URL（原图或 1024 降级）
  let viewerSrcIsOriginal = $state(false); // viewerSrc 是原图（true）还是缩略图
  let viewerPath = $state(null); // 原文件绝对路径（Finder 揭示）
  // MOB-47: 视频走 asset 协议磁盘 streaming 的 src；video 资产打开时设置，
  // 图片资产永远为 null（图片仍走 viewerSrc 的 <img> data URL 路径）。
  let viewerVideoSrc = $state(null);
  let viewerFailed = $state(false); // 取原图/原片都失败 → 显示降级提示
  // MOB-47: 视频 viewer 的「代际」标记——每次打开/重开 viewer 单调递增，
  // 随 <video> 元素一起渲染为不可变身份。`<video>` onerror 异步兜底时
  // 据此判断错误是否仍属于「发起它的那一次渲染」，而不是读可变全局
  // viewer 状态（旧 A 的迟到错误不能覆盖已换人的 B；关闭重开同 hash
  // 也不能威胁新代）。
  let viewerVideoGen = 0; // 非响应式计数器，只在打开 viewer 时 +1 并快照
  let viewerVideoToken = $state(null); // {gen, hash} 当前活跃 video 的身份

  async function loadPhotosPage() {
    if (photosLoading || !photosNext) return;
    photosLoading = true;
    const gen = photosGen;
    try {
      const r = await call("timeline.page", { cursor: photosNext, limit: PHOTOS_PAGE_SIZE });
      if (gen !== photosGen) return;
      photos = photos.concat(r.items ?? []);
      photosNext = r.next ?? null;
    } catch (_) {
      if (gen === photosGen) photosNext = null; // 下一页拿不到就停，不循环报错
    } finally {
      photosLoading = false;
      if (gen === photosGen) photosLoaded = true;
    }
  }

  // 进照片页拉第一页；哨兵可见 → 拉下一页（滚动流畅的关键：按需加载）。
  $effect(() => {
    if (page !== "photos") return;
    if (!photosLoaded && !photosLoading) {
      photosLoading = true;
      const gen = photosGen;
      call("timeline.page", { cursor: null, limit: PHOTOS_PAGE_SIZE })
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
          // 过期的这一拉不算「已加载」——photosLoading 落下会让本 $effect
          // 重跑，按新代际重新拉。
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

  // taken_at 是秒（proto AssetMeta）——2026-08-18（用户反馈②）分组从三档
  // 细化到五档：今天 / 昨天 / 本周 / 本月 / 更早。边界用「本地时区当天
  // 0 点」的时间戳算，不用 toDateString 字符串比对（跨月/跨年的本周同样
  // 落对档：本周一 0 点是唯一判据，与月份无关）。判定顺序即档位优先级，
  // 昨天先于本周命中，所以周一~周日的"昨天"不会被本周吞掉。
  function photoDayBounds(now) {
    const startOfToday = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
    const DAY = 86400000;
    // 周一为一周之首：getDay() 周日=0 → (day + 6) % 7 天前是本周一。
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
    // nowMs 随刷新推进 → 跨零点时分组自动重算，不会停在昨天的"今天"。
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

  // #1132 D6：缩略图与大图的可访问名。照片在库里没有名字，用「查看大图 +
  // 拍摄时间 + 全墙序号」——序号保证同名分钟连拍也各不相同（审计发现 40
  // 个按钮都叫"查看大图"）。hash → 序号只建一次，渲染不再 O(n²)。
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

  // 大图：原图内存展示（asset.original）；>12MiB/视频/失败 → 1024 缩略图
  // 降级。关闭即清引用——「不长期落盘」由不写任何临时文件天然满足。
  // MOB-47: 视频资产不走 base64（会把整段视频拉进内存），改走 asset
  // 协议 streaming 播放（后端只收 hash，见 allow_media_scope）。
  // 编排逻辑在 lib/viewerVideo.js（可单测），这里只做接线。
  $effect(() => {
    const v = photoViewer;
    viewerSrc = null;
    viewerSrcIsOriginal = false;
    viewerPath = null;
    viewerVideoSrc = null;
    viewerVideoToken = null;
    viewerFailed = false;
    if (!v) return;
    let cancelled = false;
    // 每次打开设一个本代 viewer 的闸；异步加载每步都要过闸，防止旧
    // 请求回来覆盖已关闭/已换人的 viewer。
    const isCancelled = () => cancelled;
    const isVideo = String(v.media_type || "").startsWith("video");
    if (isVideo) {
      // 本代 viewer 的身份快照：gen 单调递增（关闭重开同 hash 也不同代），
      // hash 是本代目标 asset。这个 token 要和 <video> 元素一起渲染，
      // 让 onerror 拿到的是「元素自己那代」的 gen/hash，而不是全局。
      viewerVideoGen += 1;
      viewerVideoToken = { gen: viewerVideoGen, hash: v.hash };
    }

    if (isVideo) {
      // 视频：asset 协议（hash 授权 + 单文件 scope）→ 失败走 thumb.get。
      (async () => {
        const r = await loadVideoViewer(
          { invoke, call, convertFileSrc, isCancelled },
          { hash: v.hash }
        );
        if (isCancelled()) return;
        if (r.kind === "video") {
          viewerPath = r.path;
          viewerVideoSrc = r.src;
        } else if (r.kind === "thumb") {
          viewerSrc = r.src; // 缩略图走 <img>（图片路径不变）
        } else {
          viewerFailed = true; // 缩略图也失败 → 才真正降级提示
        }
      })();
    } else {
      // 图片（#1054）：原图按 daemon 给的真实 media_type 组 data URL；daemon 对
      // HEIC/RAW 等不可显示格式返回 NotFound → 1024 缩略图；<img> 加载失败另有
      // onViewerImgError 兜底。编排在 lib/viewerImage.js（可单测）。
      (async () => {
        const r = await loadImageViewer({ call, isCancelled }, { hash: v.hash });
        if (!cancelled && (r.kind === "original" || r.kind === "thumb")) {
          viewerSrcIsOriginal = r.kind === "original";
          viewerSrc = r.src;
        }
        try {
          const p = await call("asset.path", { hash: v.hash });
          if (!cancelled) viewerPath = p.path;
        } catch (_) {}
      })();
    }
    // The request can finish after the user closes the viewer or opens a
    // different asset.  Cancel this generation just like the image path;
    // otherwise a late video response can overwrite the next viewer state.
    return () => {
      cancelled = true;
    };
  });

  async function revealPhotoInFinder() {
    if (!viewerPath || !photoViewer) return;
    try {
      await invoke("reveal_asset", { hash: photoViewer.hash });
    } catch (e) {
      flashError(e, "ui.reveal_failed");
    }
  }

  // MOB-47: `<video>` 元素级错误（源不被支持 / 解码失败 / 文件在授权后被
  // 外删）——按文档化回退落到 thumb.get 缩略图，缩略图也失败才亮降级提示。
  // 错误事件必须归属于「发起它的那一次渲染」：从事件元素的 data-* 读出该
  // 元素自己渲染时的 gen/hash（不可变快照），而不是读可变全局；这样旧 A
  // 的迟到错误（即使 hash 与 B 不同、或关闭重开同 hash）都不会覆盖新 viewer。
  // #1054：`<img>` 解不了原图（WebView 不支持的编码等）→ 回退 1024 缩略图；
  // 缩略图也出错才亮降级提示。
  async function onViewerImgError(event) {
    const hash = event?.currentTarget?.dataset?.imgHash;
    if (!hash) return;
    const r = await handleImageError({
      call,
      hash,
      showingOriginal: viewerSrcIsOriginal,
      isActive: () => photoViewer?.hash === hash,
    });
    if (r.kind === "thumb") {
      viewerSrcIsOriginal = false;
      viewerSrc = r.src;
    } else if (r.kind === "failed") {
      viewerSrc = null;
      viewerFailed = true;
    }
  }

  function applyVideoFallbackOutcome(out) {
    if (out === "ignored" || out.kind !== "applied") return;
    const r = out.result;
    if (r.kind === "thumb") {
      viewerVideoSrc = null;
      viewerSrcIsOriginal = false;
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

{#if wizard?.show_wizard}
  <!-- T-042: onboarding 进行中不展示"后台服务未运行"终态——服务本来
       就要在这一步才被拉起，提前暴露只有困惑（xixi 实测反馈 1）。
       配置写了但服务没注册 = wizard 中途退出，重进继续走 wizard
       （xixi 实测反馈 3），而不是丢到"启动后台服务"裸界面。
       DESK-36 (#456)：用户自己点了停止（user_stopped）不算中途退出——
       留在主界面给「启动服务」，判定见 serviceGate.js。 -->
  <div class="titlebar-drag-region wizard-titlebar-drag-region" aria-hidden="true"></div>
  <main class="wizard-shell" tabindex="-1">
    <header>
      <h1>P-Pass</h1>
    </header>

    <!-- W1 (2026-08-26): 整块按平台选择组件渲染，不在单个 Wizard 内部
         塞 if isWindows —— macOS/Windows 的 onboarding 是两条完全独立的
         文案+流程分支，拆成两个组件更好维护、也不会互相牵连回归。 -->
    <!-- DESK-69 (#997) / #1043：按 Rust 侧给的「睡眠由谁负责」选视图
         （platformUx.wizardVariant）；没有桌面向导的平台直接报错，不再默认落到
         macOS 那份。能力还没问到时先不渲染。 -->
    {#if !platformUx}
      <!-- platform_ux 尚未返回 -->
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
      <!-- 顶部徽章只表示服务状态（UX-04），落位侧栏底部胶囊；<1080px
           收起态缩成纯色点（设计稿：服务状态缩成底部绿点）。 -->
      <!-- 有阻断时胶囊说的是阻断本身、用它的含义色（红 = 要用户动手，琥珀 = 等待，中性 = 用户自己停的）；绿色只在一切正常时出现。
           #1132 D8：收起态（<1080px）文字 display:none，只剩一个圆点，title 挂在
           不可聚焦的 div 上谁也读不到——给它 role="status" 与 aria-label，读屏与
           状态变化播报都有名称；展开态 aria-label 与可见文字同源（serviceStateLabelKey）。 -->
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

    <!-- tabindex=-1：弹窗触发元素被移除（关掉后焦点回不来）时，Dialog 组件把
         焦点兜底到这里——可编程聚焦、不进 Tab 序，向导壳同理。 -->
    <main class="content" data-page={page} tabindex="-1" bind:this={contentEl}>
      <div class="content-container">
      <!-- #1132 D11：主界面缺 h1（axe `page-has-heading-one`）；不放可见大标题，
           视觉由各页的 h2 页题承担，这里补一个读屏可见的 sr-only h1。 -->
      <h1 class="sr-only">P-Pass</h1>

      {#if updateFailure}
        <!-- #1063：安装器写下的「上次更新失败」标记。旧版本继续可用；服务已由
             安装器按判据恢复（用户停过的保持停止）。重试复用设置页的检查更新。 -->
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
          <!-- 顶层：Hero 视觉焦点（32px 衬线主标题 + 副标题 + 右侧克制次级按钮） -->
          <div class="flex flex-wrap items-start justify-between gap-[16px]">
            <div class="min-w-0 flex-1">
              {#if blocker}
                <!-- L1 阻塞：标题就是状态本身，不给「安全地住在这台电脑上」这类完成度结论。 -->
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
            <!-- 极轻的 3 项核心摘要带（细上下分隔线，无厚白框） -->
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
              <!-- F7：外面正常停掉的（中性）标题已说「后台服务已停止」，卡片里只留启动按钮，不重复。 -->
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
                <!-- 偏离 1：失联多半是进程在、不应答；重启先杀再拉，结果用 restart_service_* 提示。 -->
                <Button class="mt-[12px] self-start" disabled={restartingService} onclick={() => restartDaemonProcess("recover")} data-testid="blocker-restart">
                  {restartingService ? t("ui.restarting_service") : t("ui.restart_service")}
                </Button>
              {/if}
              <!-- 这句教的是「启动」那条路；重启的结果由 restart_service_* toast 当场说。 -->
              {#if serviceRecoveryAction(serviceState) !== "restart" && blocker?.tone !== "idle"}
                <p class="text-[13px] leading-[1.6] text-ink-40">{t("ui.refresh_hint")}</p>
              {/if}
            </Card>
          {:else if status?.relocating}
            <!-- #639：正在搬迁照片库——等待（琥珀），给出进度与新位置；搬完服务自己重启恢复。 -->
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
            <!-- #1253：服务在，但照片库找不到——说明原因与路径；用户放回后点「重新检查」，库在就带着库重启。 -->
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
                  <!-- 设计稿 v2：横幅直接点名刚扫码的设备（pendingList 里
                       有真实名字）；列表为空时退回数量摘要（老 daemon 过渡）。 -->
                  {#if pendingList.length > 0}
                    <!-- B9：已配对过的设备说「请求重新加入」，与审批弹窗标题同词。 -->
                    <span class="text-[14px] text-ink-60">{t(isKnownDevice(pendingList[0]) ? "ui.pending_banner_text_known" : "ui.pending_banner_text", { name: pendingList[0].name })}</span>
                  {:else}
                    <span class="text-[14px] text-ink-60">{t("ui.pending_pairs", { n: pendingCount })}</span>
                  {/if}
                </div>
                <div class="flex flex-none flex-wrap gap-[10px]">
                  <!-- #1044：按钮显式带横幅上点名的那一台（node_id），列表还没
                       取到时不可点——不让 daemon 按「队首」替我们猜是哪台。 -->
                  <Button variant="secondary" disabled={pendingList.length === 0} onclick={() => confirmPair(false, pendingList[0])}>{t("ui.deny")}</Button>
                  <!-- #1118：允许 = 输入手机上的验证码，在确认框里做。 -->
                  <Button disabled={pendingList.length === 0} onclick={() => (showConfirmModal = true)}>{t("ui.pending_enter_code")}</Button>
                </div>
              </div>
            {/if}

            <!-- MOB-29: 删除发生在这台电脑上，所以警告出在这里。告诉用户
                 删了几张、还在手机上的那些会被传回来、想真删该先删手机上
                 的原图。**只针对 delete**——add/move 对我们影响为零
                 （收录 / 按 hash 重新认领），警告一旦对"挪个位置"也响，
                 用户就会开始无视它。判据在 lib/externalDelete.js。 -->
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
              <!-- 0 台设备：主舞台只突出「添加第一台设备」主卡片，不展示空的设备状态与活动卡。 -->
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
              <!-- 3 层视觉金字塔中层 + 底层：<760px 单列竖排，≥760px 左主栏「备份状态」卡片（1.6fr）+ 右辅栏安静「最近活动」时间线（1fr）。 -->
              <div class="overview-grid" data-testid="overview-grid" bind:this={overviewGridEl}>
                <Card bind:ref={overviewBackupEl} class="min-w-0 text-[16px]" data-testid="overview-backup-card">
                  <h3 class="mb-[12px] text-[15px] font-semibold">{t("ui.backup_status")}</h3>
                  {#if devicesError}
                    <!-- DESK-63 (#946): the service may be running fine while
                         this one data call failed. Say it here, never turn the
                         service badge red for it. -->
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
                          <!-- T-091: 右侧接 device.watermarks 真数据。T-092: 行点变四色——哨兵 act > 连接态。 -->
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

                <!-- 底层 / 右辅栏：彻底降重的安静时间线（无厚重白卡边框、无 <b> 加粗、克制 4–6 条） -->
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
        <!-- DESK-07: 本页已迁到 Tailwind CSS + shadcn-svelte（Button/Card）。
             样式一律工具类，不再吃 App.svelte 手写 CSS；数据流与交互逻辑
             （改名/移除/状态推导）一字未动。像素基准（列表贴边 18px 22px、
             移除=纯文字链接、标题 28px/副标题 14px/提示 13px）验收见卡记录。 -->
        <section class="page" data-testid="page-devices">
          <div class="lede">
            <h2 class="m-0 font-serif text-[28px] font-normal leading-[1.3]">{t("ui.nav_devices")}</h2>
            <p class="mt-[6px] text-[14px] text-ink-40">{t("ui.devices_paired_line", { n: pairedCount })}{disconnectedClause(disconnectedCount)}</p>
          </div>
          <!-- 2026-08-18（用户反馈③）：设备列表在卡内自己滚，标题/副标题和
               底部说明不跟着长——与活动记录页/照片页同一套 min-h-0 flex-1
               overflow-y-auto 处理（那两页踩过"整个右侧内容区跟着长高"的坑）。 -->
          <Card size="flush" class="min-h-0 flex-1 overflow-y-auto">
            {#if devicesError}
              <p class="m-0 px-[22px] py-[18px] text-[13px] leading-[1.6] text-act" data-testid="devices-error">
                {devicesError.text}<span class="mt-[2px] block text-[12px]">{errCodeLine(devicesError)}</span>
              </p>
            {/if}
            {#if devices.length === 0}
              <p class="m-0 px-[22px] py-[18px] text-[13px] leading-[1.6] text-ink-40">{t("ui.no_devices")}</p>
            {:else}
              <!-- T-082: 设计稿两行结构——首行设备名加粗，次行「机型 · 连接状态」
                   槽位；daemon 尚未暴露机型/连接事实，数据未接前显示中性占位，
                   不捏造「已直连」。不再渲染原始 role 字串。 -->
              <!-- 2026-08-18（用户反馈③）：按最近一次有动静倒序（新的在上）
                   ——与总览水位卡同一个 last_activity_at 口径（last_seen 与
                   last_backup_at 取大者），不是 daemon 返回的入库顺序。 -->
              <!-- DEV-03: 两种「离开」要分开。手机点「断开与这台电脑的连接」
                   不是业主的决定，那台设备必须留在主列表里标「已断开」——
                   业主有权知道它什么时候断的、到底是哪一台（可能被改过名）。
                   业主自己点「移除设备」才收进下面的折叠区。
                   判据是 daemon 给的 removal（由档案上的 departed_by 推出）；
                   电脑换了身份的也留在主列表、提示重新扫码（#1117）。 -->
              {#if deviceGroups.length === 0}
                <p class="m-0 px-[22px] py-[18px] text-[13px] leading-[1.6] text-ink-40">{t("ui.no_devices")}</p>
              {:else}
                {#each deviceGroups as group}
                  <h3 data-testid="device-group-{group.key}" class="px-[22px] pt-[14px] pb-[4px] text-[13px] font-semibold text-ink-60">{t(group.title)}</h3>
                  <ul>
                    {#each group.items as d}
                      {@const row = deviceRow(d, watermarks[d.node_id], nowMs)}
                    <!-- #1132 D9：固定宽度的列在窄窗 / 200% 缩放下会把按钮裁出
                         可视区、名称与 ID 重叠——允许换行（flex-wrap），装不下
                         的列落到下一行，任何宽度都不裁切（1.4.10 重排）。 -->
                    <li
                      data-device-id={d.node_id}
                      tabindex="-1"
                      data-highlighted={highlightedDeviceId === d.node_id ? "true" : undefined}
                      class="flex flex-wrap items-center gap-x-[14px] gap-y-[6px] border-b border-divider px-[22px] py-[18px] outline-none transition-colors last:border-b-0 {highlightedDeviceId === d.node_id ? 'bg-linen ring-2 ring-inset ring-ink/30' : ''}"
                    >
                      <!-- T-091: 哨兵行 ACT 色 + 「需要看看」；T-092: 连接态点色
                           （direct=safe 绿，relay=wait 琥珀）——语义色仅此四种 -->
                      <span class="h-[9px] w-[9px] flex-none rounded-full {DOT_BG[row.dot]}"></span>
                      <!-- #1924 / #1132 D9：设备名列给非零 min-w 与 basis，避免
                           flex-wrap 在 200% 缩放的中间宽度下不触发换行却把名称列压到
                           几十像素、让按钮文字横向溢出盖住右侧 #ID；改名按钮与输入框
                           各自受容器宽度约束（truncate 落在按钮内层 span，不在外层
                           设 overflow-hidden 以免裁掉 focus-visible:ring-3）。 -->
                      <span class="flex flex-1 basis-[160px] flex-col items-start gap-[2px] min-w-[min(100%,160px)]">
                        {#if renameTarget?.nodeId === d.node_id}
                          <!-- NAME-01: 改名输入框——回车保存 / Esc 取消 /
                               失焦保存（空名与未改动不提交）。
                               #1132 D2：给输入框可访问名称（axe `label`
                               critical 的根因）；去掉原来吞掉焦点的
                               outline 类，让全局 :focus-visible 墨色轮廓
                               露出来——此前焦点只靠换边框色，看不见
                               （审计原发现）。 -->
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
                          <!-- NAME-01: 设备名可点击编辑——Button link 变体保持
                               纸底墨字（hover 提亮 + 下划线），与移除按钮同族但低调。
                               2026-08-17：shadcn Button 基类自带
                               justify-center，父容器 flex-col 默认拉伸满宽会把
                               名字挤到行中间（design v2 对齐轮实测发现）——
                               self-start + justify-start 双保险钉死左对齐。 -->
                          <Button
                            variant="link"
                            class="group -ml-[6px] h-auto min-h-0 max-w-full min-w-0 flex-none self-start justify-start rounded-sm border-0 border-none px-[6px] py-[2px] text-left text-[16px] leading-[1.38] font-semibold text-ink no-underline hover:bg-linen hover:underline hover:underline-offset-[3px]"
                            title={t("ui.rename")}
                            onclick={() => startRename(d)}
                          ><span class="truncate">{displayName(d)}</span><PencilIcon size={13} aria-hidden="true" class="size-[13px] shrink-0 text-ink-40/70 transition-colors group-hover:text-ink" /></Button>
                        {/if}
                        <!-- #1071：协议版本不符的一端要更新才能互通；daemon 在
                             devices.list 每行给 needs_update（"phone" | "desktop" | null）。 -->
                        {#if d.needs_update === "phone" || d.needs_update === "desktop"}
                          <span class="text-[12.5px] font-semibold text-act" data-testid="device-needs-update">
                            {t(d.needs_update === "phone" ? "ui.device_needs_update_phone" : "ui.device_needs_update_desktop")}
                          </span>
                        {/if}
                      </span>
                      <!-- NET-13: 设备 ID 独立列——8 位短指纹，与活动记录页
                           auditProjection.js 的 #xxxxxxx 风格一致；title 原生
                           tooltip 悬停看 64 位全量（devices.list 返回的
                           node_id 已经是全量 hex，不需要额外转换）。 -->
                      <span
                        class="w-[76px] flex-none truncate font-mono text-[12.5px] text-ink-40"
                        title={d.node_id}
                      >#{d.node_id.slice(0, 8)}</span>
                      <!-- NET-13: 在线状态从名字下面的行内文案挪成独立固定
                           位置的一列（用户反馈：混在标题里不好扫）。 -->
                      <span class="w-[168px] flex-none text-[13.5px] {row.alert ? 'text-act' : 'text-ink-40'}">{row.sub}</span>
                      <span class="w-[140px] flex-none text-[13.5px] {row.alert ? 'text-act' : 'text-ink-40'}">{row.right}</span>
                      <!-- NET-13: 打开该设备存储目录（originals/<node_id>/），
                           与照片页「在文件管理器中打开」同一 revealItemInDir
                           机制；该设备还没落过任何照片时目录不存在，退回
                           打开 originals/ 根目录（openDeviceFolder 内部处理）。 -->
                      <Button
                        variant="link"
                        class="h-auto min-h-0 flex-none rounded-sm border-0 border-none px-[4px] py-[8px] text-[13.5px] font-medium text-ink-60 no-underline hover:bg-linen hover:text-ink"
                        title={t("ui.device_open_folder")}
                        aria-label={`${t("ui.device_open_folder")} ${displayName(d)}`}
                        onclick={() => openDeviceFolder(d.node_id)}
                      ><FolderOpenIcon size={15} aria-hidden="true" class="size-[15px]" /><span>{t("ui.device_folder_btn")}</span></Button>
                      <!-- #1132 D10 / #2079：已配对行只提供「断开」，已断开行才提供「移除」，
                           可访问名均带上设备名方便读屏分辨。 -->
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
          <!-- 设计稿 v2：区块间距靠 .page 的 flex gap(22px)统一撑开，
               这里不再叠加 mt——叠加会让卡片到提示文字的间距变成 32px，
               跟标题到卡片的 22px 不一致（design v2 是整段 20px 等距）。 -->
          <p class="text-[13px] leading-[1.6] text-ink-40">{t("ui.devices_footnote")}</p>
        </section>
      {:else if page === "photos"}
        <!-- DESK-03: 照片墙——与手机时间线同一数据源（query.timeline +
             thumb.get），本机直连 daemon 拉取；分组 今天/昨天/本周/本月/更早；
             点开 = 原图内存查看（不落盘）+「在 Finder 中显示」原文件。 -->
        <section class="page" data-testid="page-photos">
          <!-- DESK-08: 照片页已迁 Tailwind + 组件库（Card + Button）；数据流
               （timeline 拉取/分组/查看大图/哨兵加载）一字未动。 -->
          <div class="flex items-start justify-between gap-[12px]">
            <div class="min-w-0">
              <h2 class="m-0 font-serif text-[28px] font-normal leading-[1.3]">{t("ui.nav_photos")}</h2>
              <p class="mt-[6px] text-[14px] text-ink-40">
                {#if status?.library_dir}
                  <!-- 设计稿 v2：照片页副标题 = 张数 + 「按原始文件存在 <库路径>」
                       （真实 library_dir，不写死路径） -->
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
            <!-- 设计稿 v2：lede 右侧「在 Finder 中打开」（openLibrary 揭示
                 originals/）；「刷新」是 DESK-06 的事件驱动失效兜底，保留。 -->
            <div class="flex flex-none items-center gap-[10px]">
              <Button variant="secondary" class="mt-[2px] flex-none" onclick={openLibrary}>{t("ui.photos_open_library")}</Button>
              <Button variant="secondary" class="mt-[2px] flex-none" onclick={resetPhotosWall}>
                {photosLoading ? t("ui.photos_refreshing") : t("ui.photos_refresh")}
              </Button>
            </div>
          </div>
          <!-- 2026-08-17：DESK-08 迁 Tailwind 时把这张卡的 flex-1/min-h-0/
               overflow-y-auto 弄丢了，变回整个右侧内容区跟着长高再滚动
               （回归到 2026-08-13 已经修过一次的老问题）——照活动记录页
               同款处理补回来，照片格子在卡内自己滚，标题/工具栏不跟着走。 -->
          <Card class="min-h-0 flex-1 overflow-y-auto text-[16px]">
            {#if photosLoaded && photos.length === 0}
              <p class="m-0 text-[13px] leading-[1.6] text-ink-40">{t("ui.photos_empty")}</p>
            {:else if !photosLoaded}
              <p class="m-0 text-[13px] leading-[1.6] text-ink-40">{t("ui.photos_loading")}</p>
            {:else}
              {#each photoGroups as g (g.key)}
                <!-- #1132 D11：分组标题 h4 → h3（页面里是 h2 → h4 跳级）。 -->
                <h3 class="mt-[14px] mb-[8px] text-[13px] font-semibold text-ink-60 first:mt-0">{g.label}</h3>
                <div class="grid grid-cols-[repeat(auto-fill,minmax(110px,1fr))] gap-[6px]">
                  {#each g.items as item (item.hash)}
                    <!-- #1132 D6：可访问名带拍摄时间与序号，不再 40 个都叫「查看大图」。 -->
                    <button
                      class="relative aspect-square cursor-zoom-in overflow-hidden rounded-sm border-0 border-none bg-border p-0 hover:outline-2 hover:outline-ink hover:outline-offset-2"
                      onclick={() => (photoViewer = item)}
                      aria-label={photoName(item)}
                    >
                      <PhotoThumb hash={item.hash} serviceEpoch={thumbServiceEpoch} />
                      {#if item.media_type === "video"}
                        <span class="pointer-events-none absolute bottom-[5px] right-[5px] rounded-[4px] bg-black/55 px-[5px] py-[1px] text-[11px] text-white">▶</span>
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
      {:else if page === "log"}
        <section class="page" data-testid="page-log">
          <!-- AUDIT-01: 活动记录页数据源改读 audit_event v2（kind/payload）；
               本周统计条（新备份/去重跳过）随旧 batch backup.* 审计一并
               下线，Flow 侧尚无同口径汇总字段，不编造数字。 -->
          <div class="flex flex-wrap items-end justify-between gap-[20px]">
            <div>
              <h2 class="m-0 font-serif text-[28px] font-normal leading-[1.3]">{t("ui.nav_log")}</h2>
              <p class="mt-[6px] text-[14px] text-ink-40">{t("ui.log_subtitle")}</p>
            </div>
          </div>
          <!-- AUDIT-01: 活动记录页展示审计事件流 v2——配对请求/允许/拒绝、
               设备吊销/断开/改名、外部删除、Flow 用户操作与终态，全部带
               时间倒序。ingest.* 逐文件行过滤不展示（全路径噪音）。
               #1132 D3：这一卡是滚动区但行本身都不可聚焦——键盘无法滚动
               （axe `scrollable-region-focusable`）；滚动容器自己可聚焦
               （tabindex=0）并给 region 名称，别页的滚动卡里有按钮，不缺。 -->
          <Card size="flush" class="min-h-0 flex-1 overflow-y-auto text-[16px]" role="region" aria-label={t("ui.nav_log")} tabindex="0">
            {#if auditError}
              <!-- AUDIT-07（#499）：audit.list 失败必须说出来。原先失败被静默
                   吞掉，这一页只是变空——和「确实还没有任何记录」长得一模一样，
                   用户会以为备份从没发生过。 -->
              <p class="m-0 px-[22px] py-[18px] text-[13px] leading-[1.6] text-act" data-testid="audit-error"
                >{auditError.text}<span class="mt-[2px] block text-[12px]">{errCodeLine(auditError)}</span></p
              >
            {:else if visibleAudit.length === 0}
              <p class="m-0 px-[22px] py-[18px] text-[13px] leading-[1.6] text-ink-40">{t("ui.log_empty")}</p>
            {:else}
              <ul class="m-0 list-none p-0">
                <!-- DESK-08: 同上——key 必须是审计主键，不是 ts+kind。 -->
                {#each visibleAudit as e (e.id)}
                  {@const at = humanTime(e.ts, nowMs)}
                  {@const exact = exactTime(e.ts)}
                  {@const actor = auditActorParts(e, devices)}
                  <li class="flex items-baseline gap-[14px] border-b border-divider px-[22px] py-[16px] last:border-b-0">
                    <span class="flex-1 text-[15px] text-ink"
                      ><b class="font-semibold text-ink">{actor.name}</b>{#if actor.shortId}<span class="ml-1.5 font-mono text-[12px] font-normal text-ink-40">{actor.shortId}</span>{/if} {auditText(e)}</span
                    >
                    <!-- 2026-08-20（用户反馈）：右侧原来堆两行——相对时间
                         「3 分钟前」+ 精确时刻「2026-08-20 16:15」。两行指同一
                         个瞬间，是重复表达；而左侧是 items-baseline 对齐第一行
                         基线，第二行往下撑，左边就空出一块。
                         改成只留相对时间，精确时刻进 title（悬停可见）——
                         空白消失，信息一个不少。 -->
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
          <!-- DESK-08: 设置页已迁 Tailwind + Card/Button；所有 IPC 调用与
               条件渲染（serviceIsStale 重启行/磁盘水位行）一字未动。 -->
          <div>
            <h2 class="m-0 font-serif text-[28px] font-normal leading-[1.3]">{t("ui.settings")}</h2>
          </div>
          <!-- 设置页两档主次布局（按内容区真实可用宽度响应）：<860px 单栏三层竖排（照片库 → 关于与更新 → 停止后台服务）；≥860px 用 CSS Grid 网格位置定位为左主列「照片库 + 停止后台服务」、右辅列「关于与更新」，DOM/焦点顺序严格一致（WCAG 2.4.3）。 -->
          <div class="settings-grid" data-testid="settings-layers">
            <!-- ① 核心区：照片库 -->
            <Card class="settings-library-card text-[16px]" data-testid="settings-library-card">
              <h3 class="mb-[12px] text-[15px] font-semibold">{t("ui.library")}</h3>
              {#if status?.library_dir}
                <code class="block rounded-sm bg-linen px-[16px] py-[12px] text-[14px] break-all">{status.library_dir}</code>
              {/if}
              <div class="mt-[12px] flex flex-wrap gap-[10px]">
                <Button onclick={openLibrary}>{t("ui.open_library")}</Button>
                <!-- #639：「更改照片库位置」恢复，语义改为整库搬迁（手机零重扫码、零重传、原目录搬空）。 -->
                <Button variant="secondary" onclick={chooseFolder} data-testid="change-library">{t("ui.change_library")}</Button>
              </div>
              <!-- T-092: 磁盘水位（status.disk_free_bytes/disk_total_bytes）——
                   「可用 X GB / 共 Y GB」+ 细进度条（token 色）；任一字段
                   null（磁盘统计拿不到）整行连进度条一起隐藏。 -->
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
                <!-- F6：原位置删不掉的残留，显示到用户删掉为止（daemon 每次 status 核一次目录还在不在）。 -->
                <p class="m-0 mt-[10px] text-[13px] leading-[1.6] break-all text-waiting" data-testid="relocate-leftover">{t("ui.relocate_leftover", { dir: status.relocate_leftover })}</p>
              {/if}
              <!-- W-4：只在确认系统盘没开磁盘加密时出现一行现状，不阻断使用；
                   查不到（"unknown"）不提示。 -->
              {#if status?.disk_encryption === "off"}
                <div class="mt-[14px] flex justify-between gap-[12px] border-t border-divider pt-[14px] text-[14px] font-semibold" data-testid="disk-encryption-off">
                  <span>{t("ui.disk_encryption")}</span>
                  <span class="text-[14px] font-normal text-ink-40">{t("ui.disk_encryption_off")}</span>
                </div>
              {/if}
              <!-- #639：后果说明随入口恢复，文案改为整库搬迁。 -->
              <p class="m-0 mt-[10px] text-[13px] leading-[1.6] text-ink-40">{t("ui.library_change_hint")}</p>
            </Card>

            <!-- ② 常规与支持：软件更新 + 关于（版本与外链）合进同一张紧凑分组列表卡 -->
            <Card size="flush" class="settings-about-card text-[16px]" data-testid="about-card">
              <!-- UI-19（2026-10-01 验收人拍板）：语言切换入口**暂时隐藏**——
                   观感不佳，先不露面。i18n 机制与文案一律未删：LANG_OPTIONS /
                   langPref / changeLanguage 原样保留，字典键也在。
                   恢复方式：把 issue #608 卡面里保存的那段标记放回本位置即可
                   （源码契约测试见 languageSetting.test.js
                   「入口已隐藏 + 能力未损坏」两条）。 -->
              <!-- DESK-02①: 更新通道零 UI——由构建推导（版本含 -test. →
                   test），旧 REL-02 通道选择行已删。 -->
              <!-- #1044 B13：「关于」——壳与后台服务（内核）版本分开列；两者不一致
                   （daemon 下发的 status.shell_relation ≠ same）时标出来。 -->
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
              <!-- UPD-06 (#616)：状态机的显式状态行——过程可见、失败可重试；
                   #1132 D4：常驻 role="status" 区域（ARIA22），空闲时零高度。 -->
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
              <!-- UPD-06 (#616)：壳旧 ⇒ 换壳。 -->
              {#if shellIsStale}
                <div class="flex items-center justify-between gap-[12px] border-t border-divider px-[22px] py-[13px] text-[15px] font-medium">
                  <span>{t("ui.shell_restart_needed", { version: installedVersion })}</span>
                  <Button variant="secondary" onclick={relaunchShellNow} disabled={updateBusy}>
                    {t("ui.restart_app_now")}
                  </Button>
                </div>
              {/if}
              <!-- DAE-04: 桌面壳更新后 daemon 还是旧版时才显示。 -->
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

            <!-- ③ 危险区：低权重独立紧凑区 -->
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
    <!-- T4 (H-10b): 配对状态机模态——二维码弹窗 + 允许/拒绝弹窗。
         #1132 D1：弹窗要读得出名称（axe `aria-dialog-name`）。 -->
    <Dialog
      open={showPairModal}
      onClose={closePairModal}
      class="flex flex-col items-center gap-[14px]"
      ariaLabel={t("ui.pair_qr_title")}
    >
      <!-- 设计稿 v2：弹窗标题「配对二维码 · 放大版」——亮码用途一目了然 -->
      <h3 class="m-0 text-[15px] font-semibold">{t("ui.pair_qr_title")}</h3>
      {#if qrDataUrl && qrState === "expired"}
        <!-- #1264：过期的码不留在屏幕上——盖住，只留刷新入口（失效时刻以 daemon 为准）。 -->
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
        <!-- 设计稿离线版 v2：扫码有困难的退路——复制配对串手动传给
             手机（比如隔空投送/微信发给家人自己粘）。 -->
        <Button variant="link" onclick={copyPairString}>{t("ui.qr_fallback")}</Button>
      {:else if qrError}
        <!-- F4：生成失败——说原因 + 错误代码，给「重试」；联系不上后台服务的那几类再给「重启后台服务」。 -->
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

    <!-- UX-08: 待确认加入列表。一块 = 一次申请（lib/pairRequests.js）。关掉（Esc / 右上角 /
         点遮罩）只是收起，不等于拒绝：请求留在首页「待处理」，可以再打开。
         样式参照 macOS 提示框：单台时内容直接放在弹窗里，不套卡片；多台用分隔线分开。 -->
    <Dialog
      open={showConfirmModal && pairRequests.length > 0}
      onClose={closeConfirmModal}
      closeLabel={t("ui.close")}
      ariaLabel={pendingDialogText(pairRequests.map((r) => r.item)).title}
    >
      <!-- DEV-04: 老设备重连 ≠ 陌生设备加入。判据是 node_id（daemon 查设备档案，档案永不
           删除），所以改过名的设备照样认得出来，且用桌面上那个名字称呼它。措辞在 lib/pending.js。 -->
      {@const many = pairRequests.length > 1}
      <h3 class="pending-title">{pendingDialogText(pairRequests.map((r) => r.item)).title}</h3>
      <!-- #1257：核对就在这一步——手机验证码页上写着「电脑标识」，这里给出同一串（本机的，每个弹窗一次）。 -->
      {#if status?.desktop_fingerprint}
        <p class="pair-identity" data-testid="desktop-fingerprint">{t("ui.pair_desktop_identity", { fingerprint: status.desktop_fingerprint })}</p>
      {/if}
      <div class="pending-list">
        {#each pairRequests as req (req.id)}
          {@const item = req.item}
          {@const sub = pendingSubText(item, humanTime(item.paired_at, nowMs))}
          {@const code = pairCodes[req.id] ?? ""}
          <!-- 顺序：（多台时）设备名 →（重连）事实小字 → 6 格验证码 → 提示 → 按钮行右对齐。不显示角色。 -->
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
                <!-- 普通输入框：只收数字（输入、粘贴都过滤，光标留在原处，可在任意位置改）；
                     等宽数字、适度字距、居中，宽度够放 6 位。 -->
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
                    // #1875：改验证码 = 用户在重试，上一次的失败原因不再代表这次。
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
              <!-- #1875：非码错的提交失败留在弹窗里播报（背景 inert 时顶层 toast
                   读屏和键盘都到不了）；连不上后台的几类错误就地给恢复按钮。 -->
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
                <!-- DEV-04: 按钮跟标题走：重连是「允许重连」，不是「允许加入」。 -->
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
    <!-- DESK-03: 大图查看——原图内存展示（不落盘），关闭即弃；
         「在 Finder 中显示」揭示 originals 里的原文件。 -->
    <Dialog
      open={!!photoViewer}
      onClose={() => (photoViewer = null)}
      class="w-[min(88vw,880px)]"
      ariaLabel={photoName(photoViewer) || t("ui.photo_view_large")}
    >
      <div class="photo-viewer-wrap">
            {#if viewerVideoSrc}
              <!-- MOB-47: 视频走原生 <video>（磁盘 streaming），平台默认控件
                   即带播放/暂停/进度/seek。src 由 convertFileSrc 生成。
                   {#key viewerVideoToken.gen} 让每次打开/重开 viewer 都换一块
                   全新 <video> DOM：旧元素的媒体错误事件仍归旧代（其 data-*
                   快照不变），不会借新 viewer 的 onerror 误伤新代。 -->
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
            {:else if viewerSrc}
              <img
                class="photo-viewer-img"
                src={viewerSrc}
                alt={photoName(photoViewer)}
                data-img-hash={photoViewer?.hash}
                onerror={onViewerImgError}
              />
            {:else if viewerFailed}
              <div class="photo-viewer-loading">{t("ui.video_load_failed")}</div>
            {:else}
              <div class="photo-viewer-loading">{t("ui.loading")}</div>
            {/if}
          </div>
      <div class="modal-actions mt-[14px]">
        <Button variant="secondary" onclick={revealPhotoInFinder} disabled={!viewerPath}>
          {t("ui.photos_open_in_finder")}
        </Button>
        <Button onclick={() => (photoViewer = null)}>{t("ui.close")}</Button>
      </div>
    </Dialog>
  </div>
  {#if relocLock}
    <!-- #639：搬迁锁定层——等待（琥珀），只有标题与进度，没有任何可点的东西；搬完服务自己重启，状态一变层就消失。 -->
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
  /* DESK-08: 整个组件样式包进 @layer components——Tailwind v4 的
     utilities 层声明在 components 之后，工具类才能压过手写规则
     （Svelte 会把 button 等元素选择器加作用域类提升特异性，
     不包 layer 的话 44px min-height 这类基类永远赢）。 */
  @layer components {
  /* All colours/typography come from assets/design/tokens.css (single
     source of truth). Meaning colours: green=safe, amber=waiting,
     red=act — nothing else carries meaning. */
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
  /* T-082: 键盘焦点统一用 token 色 outline，消灭系统默认蓝色焦点圈。
     :global 覆盖本窗口全部可聚焦元素（含 Wizard）。 */
  :global(:focus-visible) {
    outline: 2px solid var(--pp-ink);
    outline-offset: 2px;
  }

  /* #639：搬迁锁定层盖住整个窗口（标题栏拖动区除外）。 */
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

  /* ---- shell：侧栏 + 内容区（布局 v1） ---- */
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
  /* DESK-15：.nav-item/.nav-icon/.nav-label（含 <1080px 收起覆盖）已收进
     NavItem 组件（lib/components/ui/nav-item/nav-item.svelte）。 */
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








  /* wizard 全窗（首启向导独占，无侧栏） */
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




  






  
  





  



  /* 2026-08-13：列表本身内部滚动，不是靠整个右边内容区变高再滚动
     （用户实测反馈：应该是表格内滚动，游标加载，不是整个右边区域
     滚动）。真正的游标分页（滚到底再补一批，而不是一次性取全量）需要
     后端加 cursor 参数，这部分先留白不假装做了，只把"列表内部滚动"
     这一半先落地。 */
  main[data-page="log"] .page,
  main[data-page="photos"] .page,
  /* 2026-08-18（用户反馈③）：设备列表卡内滚——.page 撑满内容区高度是
     卡片 flex-1 + overflow-y-auto 生效的前提（log/photos 同款）。 */
  main[data-page="devices"] .page {
    height: 100%;
    box-sizing: border-box;
  }







  



  



  



  /* DESK-15：原生 button/.primary/.link-more 视觉规则已删——全部收编进
     Button 组件（variant=primary/secondary/danger/link），
     不再有第二套按钮视觉实现。 */
  /* DESK-02①: 环境徽标——prerelease 构建琥珀小徽标（测试版），
     环境在 UI 上一眼可辨；正式构建不渲染。 */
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
  /* DESK-15：弹窗外壳（遮罩+面板）已收进 Dialog 组件，这里只留内容级
     class（qr-lg / modal-hint / modal-actions / pending-row 等 / photo-viewer-wrap 等）。 */
  .qr-lg {
    width: 360px;
    max-width: 100%;
    image-rendering: pixelated;
    border-radius: var(--pp-radius-control-sm);
    margin: 0;
  }
  /* #1264：盖住过期的码——占原来二维码的位置，居中放一句话和刷新按钮。 */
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
  /* UX-08: pending 全量列表——一屏一行，逐行允许/拒绝 */
  .pending-list {
    display: flex;
    flex-direction: column;
    max-height: min(60vh, 440px);
    overflow-y: auto;
  }
  /* 一块 = 一次申请，纵向排。参照 macOS 提示框：不套卡片，多台之间用分隔线。 */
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
  /* 重连实证：小字次要色。 */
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




  







  /* 大图 modal：图片区域限高、object-contain 保完整（大图看全貌优先）；
     弹窗本身加宽已经在调用处用 Dialog 的 class="w-[min(88vw,880px)]" 传入。 */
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
  /* MOB-47: 视频元素与图片同框约束——填满弹窗可用宽度、限高、保持比例。 */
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

  /* ============================================================
   * 三档响应式（离线版设计稿 v2「第 3 轮」），断点数值是设计稿原文。
   * 2026-08-13 二次修复：这几条媒体查询之前写在文件中段，被后面的
   * 无条件 .page/.cols 规则（同优先级、后出现）盖掉，等于白写——
   * CSS 层叠顺序下同优先级选择器谁在后面谁赢。媒体查询必须放在
   * 所有同选择器的无条件规则之后，这里统一挪到 <style> 最末尾。
   * ============================================================ */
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
    /* 服务状态缩成一个纯色点（设计稿原文），不再是文字胶囊。 */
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
