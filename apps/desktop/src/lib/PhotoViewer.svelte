<script>
  import { Dialog } from "$lib/components/ui/dialog";
  import * as DropdownMenu from "$lib/components/ui/dropdown-menu";
  import ArrowLeftIcon from "@lucide/svelte/icons/arrow-left";
  import ChevronLeftIcon from "@lucide/svelte/icons/chevron-left";
  import ChevronRightIcon from "@lucide/svelte/icons/chevron-right";
  import EllipsisIcon from "@lucide/svelte/icons/ellipsis";
  import ExternalLinkIcon from "@lucide/svelte/icons/external-link";
  import FolderOpenIcon from "@lucide/svelte/icons/folder-open";
  import FolderPlusIcon from "@lucide/svelte/icons/folder-plus";
  import InfoIcon from "@lucide/svelte/icons/info";
  import RotateCcwIcon from "@lucide/svelte/icons/rotate-ccw";
  import XIcon from "@lucide/svelte/icons/x";
  import ZoomInIcon from "@lucide/svelte/icons/zoom-in";
  import ZoomOutIcon from "@lucide/svelte/icons/zoom-out";
  import {
    createImageViewer,
    decodedImageUrl,
    originalImageUrl,
    releaseOriginalCache,
  } from "./viewerImage.js";
  import VideoControlBar from "./VideoControlBar.svelte";
  import {
    VIDEO_ERROR_KIND,
    clampSeekTime,
    classifyVideoError,
    handleVideoError,
    handleVideoLoadedMetadata,
    loadMotionClipViewer,
    loadVideoThumbnail,
    loadVideoViewer,
    normalizeVolume,
  } from "./viewerVideo.js";
  import {
    createViewerZoom,
    VIEWER_MAX_SCALE,
    VIEWER_MIN_SCALE,
    viewerShortcutAction,
  } from "./viewerZoom.js";
  import { formatVideoDuration, resolveMotionClip, resolveSourceDeviceNames } from "./mediaMeta.js";
  import { t } from "./i18n.js";

  let {
    item = null,
    album = null,
    list = [],
    devices = [],
    removingFromAlbum = false,
    suspended = false,
    call,
    invoke,
    convertFileSrc,
    resolveMotionClipSrc = null,
    photoName,
    formatExactTime,
    onClose,
    onSelectItem,
    onAddToAlbum,
    onOriginalAction,
    onRemoveFromAlbum,
  } = $props();

  let viewerSrc = $state(null);
  let imageFrame = $state.raw(null);
  let imageViewer;
  let viewerHasOriginal = $state(false);
  let viewerOriginalPath = $state(null);
  let viewerSourceDevices = $state(null);
  let viewerVideoSrc = $state(null);
  let viewerVideoEl = $state(null);
  let viewerCloseBtnEl = $state(null);
  let videoPlayBtnEl = $state(null);
  let videoPlaying = $state(false);
  let videoCurrentTime = $state(0);
  let videoDuration = $state(0);
  let videoMuted = $state(true);
  let videoVolume = $state(1);
  let lastNonZeroVolume = 1;
  let videoErrorKind = $state(null);
  const MOTION_CLIP_FADE_OUT_MS = 160;
  let motionClipSrc = $state(null);
  let motionClipEl = $state(null);
  let motionClipPlaying = $state(false);
  let motionClipMounted = $state(false);
  let motionClipReady = $state(false);
  let motionClipLoading = $state(false);
  let motionClipError = $state(null);
  let motionClipGen = 0;
  let motionClipFadeTimer = null;
  let viewerFailed = $state(false);
  let viewerVideoGen = 0;
  let viewerVideoToken = $state(null);
  let viewerZoomScale = $state(VIEWER_MIN_SCALE);
  let viewerViewportEl = $state(null);
  let viewerImgEl = $state(null);
  let viewerZoom = null;
  let menuOpen = $state(false);
  let detailsOpen = $state(false);
  // 0.13.3 Track C：翻页始终先贴 1440；只有放大（zoom > 1x）才叠加原盘高清层。
  // 原盘 WebView 解不开时保留下面的 1440，再换后端 `ppf-decoder` 内存解码结果。
  let viewerOriginalSrc = $state(null);
  let viewerOriginalReady = $state(false);
  let viewerOriginalStage = $state(null);
  let viewerOriginalFailed = $state(false);
  let viewerHadItem = false;

  const viewerIndex = $derived(
    item ? list.findIndex((it) => it.hash === item.hash) : -1,
  );
  const viewerHasPrev = $derived(viewerIndex > 0);
  const viewerHasNext = $derived(viewerIndex >= 0 && viewerIndex < list.length - 1);
  const viewerSourceNames = $derived(
    resolveSourceDeviceNames(item, viewerSourceDevices, devices),
  );
  const isVideoItem = $derived(String(item?.media_type || "").startsWith("video"));
  const motionClip = $derived(!isVideoItem ? resolveMotionClip(item) : null);
  const viewerImageActive = $derived(
    Boolean(item && !viewerVideoSrc && !motionClipPlaying && (imageFrame?.src || viewerSrc)),
  );
  // 能干放大看原图的条件：静态照片、库内确有原文件、底层 1440 已上屏。
  const viewerOriginalEligible = $derived(
    Boolean(
      item &&
        !isVideoItem &&
        !motionClipPlaying &&
        viewerHasOriginal &&
        (imageFrame?.src || viewerSrc),
    ),
  );
  const takenLabel = $derived(
    item && typeof item.taken_at === "number" && item.taken_at > 0
      ? formatExactTime(item.taken_at * 1000)
      : null,
  );
  const videoDurationLabel = $derived(
    isVideoItem ? formatVideoDuration(item?.duration_ms) : null,
  );

  function step(delta) {
    if (viewerIndex < 0) return;
    const next = list[viewerIndex + delta];
    if (next) onSelectItem?.(next);
  }

  function requestClose() {
    if (menuOpen) {
      menuOpen = false;
      return;
    }
    onClose?.();
  }

  function onViewerKeydown(event) {
    if (!item || suspended || menuOpen) return;
    const action = viewerShortcutAction(event);
    if (!action) return;
    if (action === "prev" && viewerHasPrev) {
      event.preventDefault();
      step(-1);
    } else if (action === "next" && viewerHasNext) {
      event.preventDefault();
      step(1);
    } else if (action === "zoom-in" && viewerZoom) {
      event.preventDefault();
      viewerZoom.zoomIn();
    } else if (action === "zoom-out" && viewerZoom) {
      event.preventDefault();
      viewerZoom.zoomOut();
    } else if (action === "reset" && viewerZoom) {
      event.preventDefault();
      viewerZoom.reset();
    } else if (action === "toggle-play" && viewerVideoSrc) {
      event.preventDefault();
      if (!event.repeat) toggleVideoPlay();
    } else if (action === "toggle-play" && motionClip) {
      event.preventDefault();
      if (!event.repeat) toggleMotionClip();
    }
  }

  $effect(() => {
    const v = item;
    viewerSrc = null;
    imageFrame = null;
    viewerHasOriginal = false;
    viewerOriginalPath = null;
    viewerSourceDevices = null;
    viewerZoomScale = VIEWER_MIN_SCALE;
    viewerOriginalSrc = null;
    viewerOriginalReady = false;
    viewerOriginalStage = null;
    viewerOriginalFailed = false;
    viewerVideoSrc = null;
    viewerVideoEl = null;
    viewerVideoToken = null;
    videoPlaying = false;
    videoCurrentTime = 0;
    videoDuration =
      typeof v?.duration_ms === "number" && Number.isFinite(v.duration_ms) && v.duration_ms > 0
        ? v.duration_ms / 1000
        : 0;
    videoMuted = true;
    videoVolume = 1;
    lastNonZeroVolume = 1;
    videoErrorKind = null;
    clearMotionClipFadeTimer();
    motionClipGen += 1;
    motionClipSrc = null;
    motionClipEl = null;
    motionClipPlaying = false;
    motionClipMounted = false;
    motionClipReady = false;
    motionClipLoading = false;
    motionClipError = null;
    viewerFailed = false;
    menuOpen = false;
    if (!v) {
      detailsOpen = false;
      // 关闭看图器：发一次 `/release` 探针，立即清空后端 `ppf-decoder` 内存 LRU。
      if (viewerHadItem) {
        viewerHadItem = false;
        releaseOriginalCache(convertFileSrc);
      }
      return;
    }
    viewerHadItem = true;
    let cancelled = false;
    const isCancelled = () => cancelled;
    const isVideo = String(v.media_type || "").startsWith("video");
    if (isVideo) {
      viewerVideoGen += 1;
      viewerVideoToken = { gen: viewerVideoGen, hash: v.hash };
    }

    call("asset.path", { hash: v.hash })
      .then((result) => {
        if (cancelled) return;
        viewerOriginalPath = result?.path ?? null;
        if (!isVideo) viewerHasOriginal = !!result?.path;
        if (Array.isArray(result?.source_devices)) {
          viewerSourceDevices = result.source_devices;
        }
      })
      .catch(() => {});

    if (isVideo) {
      (async () => {
        const r = await loadVideoViewer(
          { invoke, call, convertFileSrc, isCancelled },
          { hash: v.hash },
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
      imageViewer = createImageViewer(
        {
          call,
          convertFileSrc,
          onChange: (frame) => {
            imageFrame = frame;
          },
          scheduleRetry: (ms, retry) => {
            const timer = setTimeout(retry, ms);
            return () => clearTimeout(timer);
          },
        },
        v.hash,
      );
      imageViewer.load();
    }
    return () => {
      cancelled = true;
      clearMotionClipFadeTimer();
      imageViewer?.dispose();
      imageViewer = null;
    };
  });

  $effect(() => {
    const img = viewerImgEl;
    const viewport = viewerViewportEl;
    if (!item || !img || viewerVideoSrc || motionClipPlaying) {
      viewerZoomScale = VIEWER_MIN_SCALE;
      if (img) img.style.transform = "";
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

  // 放大（Zoom > 1x）才请求高清原盘：先直读 WebView 原生硬解；切回 1x 立即撤掉高清层，
  // 1440 底图始终在下面，任何失败都不会白屏。
  $effect(() => {
    const zoomed = viewerZoomScale > VIEWER_MIN_SCALE + 0.01;
    if (!zoomed || !viewerOriginalEligible) {
      viewerOriginalSrc = null;
      viewerOriginalReady = false;
      viewerOriginalStage = null;
      viewerOriginalFailed = false;
      return;
    }
    if (viewerOriginalFailed || viewerOriginalSrc) return;
    const url = originalImageUrl(convertFileSrc, item.hash);
    if (url) {
      viewerOriginalStage = "raw";
      viewerOriginalSrc = url;
    } else {
      viewerOriginalFailed = true;
    }
  });

  // 1440 本身换帧（如直读缺档 → 本次生成）时，高清层先隐藏到新图载入，避免闪旧内容。
  $effect(() => {
    imageFrame;
    viewerOriginalReady = false;
  });

  function onOriginalImageLoad() {
    viewerOriginalReady = true;
  }

  function onOriginalImageError() {
    if (viewerOriginalStage === "raw" && item) {
      // Windows 看 HEIC / 双端看 RAW：原盘 WebView 解不开，保留下面的 1440，
      // 改请求后端 `ppf-decoder` 内存解码结果（0 字节写盘）。
      const decoded = decodedImageUrl(convertFileSrc, item.hash);
      if (decoded) {
        viewerOriginalStage = "decoded";
        viewerOriginalReady = false;
        viewerOriginalSrc = decoded;
        return;
      }
    }
    // 连解码器也解不开：稳停在 1440；极端 RAW 继续走右上角「系统应用打开」。
    viewerOriginalFailed = true;
    viewerOriginalReady = false;
    viewerOriginalSrc = null;
  }

  $effect(() => {
    const el = viewerVideoEl;
    if (!el) return;
    el.muted = videoMuted;
    el.volume = videoVolume;
  });

  $effect(() => {
    const el = motionClipEl;
    if (!el || !motionClipPlaying) return;
    let active = true;
    el.muted = true;
    try {
      if (el.ended || el.currentTime > 0) el.currentTime = 0;
      const res = el.play?.();
      if (res && typeof res.catch === "function") {
        res.catch(() => {
          if (active && motionClipEl === el) {
            resetMotionClipImmediate();
          }
        });
      }
    } catch {
      if (active && motionClipEl === el) {
        resetMotionClipImmediate();
      }
    }
    return () => {
      active = false;
    };
  });

  $effect(() => {
    const playBtn = videoPlayBtnEl;
    if (!viewerVideoSrc || !playBtn || suspended || menuOpen) return;
    const active = document.activeElement;
    if (active === viewerCloseBtnEl || active?.getAttribute?.("role") === "dialog") {
      playBtn.focus();
    }
  });

  function toggleVideoPlay() {
    const el = viewerVideoEl;
    if (!el || !viewerVideoSrc) return;
    if (videoPlaying && !el.ended) {
      try {
        el.pause?.();
      } catch {
        // 不可用媒体上下文下忽略
      }
      videoPlaying = false;
      return;
    }
    if (el.ended) {
      el.currentTime = 0;
      videoCurrentTime = 0;
    }
    try {
      const res = el.play?.();
      videoPlaying = true;
      if (res && typeof res.catch === "function") {
        res.catch(() => {
          videoPlaying = !el.paused && !el.ended;
        });
      }
    } catch {
      videoPlaying = !el.paused && !el.ended;
    }
  }

  function seekVideo(nextSeconds) {
    const el = viewerVideoEl;
    const clamped = clampSeekTime(nextSeconds, videoDuration);
    videoCurrentTime = clamped;
    if (el && Number.isFinite(clamped)) {
      try {
        el.currentTime = clamped;
      } catch {
        // 媒体尚未就绪时保留目标时间状态
      }
    }
  }

  function toggleVideoMute() {
    const el = viewerVideoEl;
    if (videoMuted || videoVolume <= 0) {
      const restored = lastNonZeroVolume > 0 ? lastNonZeroVolume : 1;
      videoVolume = restored;
      videoMuted = false;
    } else {
      if (videoVolume > 0) lastNonZeroVolume = videoVolume;
      videoMuted = true;
    }
    if (el) {
      el.volume = videoVolume;
      el.muted = videoMuted;
    }
  }

  function setVideoVolume(rawValue) {
    const el = viewerVideoEl;
    const next = normalizeVolume(rawValue);
    videoVolume = next;
    if (next > 0) {
      lastNonZeroVolume = next;
      videoMuted = false;
    } else {
      videoMuted = true;
    }
    if (el) {
      el.volume = videoVolume;
      el.muted = videoMuted;
    }
  }

  function onVideoDurationChange(event) {
    const el = event?.currentTarget;
    if (el && Number.isFinite(el.duration) && el.duration > 0) {
      videoDuration = el.duration;
    }
  }

  function onVideoTimeUpdate(event) {
    const el = event?.currentTarget;
    if (el && Number.isFinite(el.currentTime)) {
      videoCurrentTime = el.currentTime;
    }
  }

  function onVideoPlay() {
    videoPlaying = true;
  }

  function onVideoPause() {
    videoPlaying = false;
  }

  function onVideoEnded(event) {
    const el = event?.currentTarget;
    videoPlaying = false;
    if (el && Number.isFinite(el.duration) && el.duration > 0) {
      videoDuration = el.duration;
      videoCurrentTime = el.duration;
    }
  }

  function onVideoVolumeChange(event) {
    const el = event?.currentTarget;
    if (!el) return;
    videoMuted = Boolean(el.muted);
    if (Number.isFinite(el.volume)) {
      videoVolume = normalizeVolume(el.volume);
      if (videoVolume > 0) lastNonZeroVolume = videoVolume;
    }
  }

  function clearMotionClipFadeTimer() {
    if (motionClipFadeTimer !== null) {
      clearTimeout(motionClipFadeTimer);
      motionClipFadeTimer = null;
    }
  }

  function resetMotionClipImmediate() {
    clearMotionClipFadeTimer();
    try {
      motionClipEl?.pause?.();
    } catch {
      // 不可用媒体上下文下忽略
    }
    motionClipPlaying = false;
    motionClipReady = false;
    motionClipMounted = false;
  }

  function stopMotionClip() {
    clearMotionClipFadeTimer();
    try {
      motionClipEl?.pause?.();
    } catch {
      // 不可用媒体上下文下忽略
    }
    const wasReady = motionClipReady;
    motionClipPlaying = false;
    motionClipReady = false;
    if (!wasReady) {
      motionClipMounted = false;
      return;
    }
    const token = motionClipGen;
    motionClipFadeTimer = setTimeout(() => {
      motionClipFadeTimer = null;
      if (token === motionClipGen && !motionClipPlaying) {
        motionClipMounted = false;
      }
    }, MOTION_CLIP_FADE_OUT_MS);
  }

  function onMotionClipReady() {
    if (!motionClipPlaying || motionClipError) return;
    motionClipReady = true;
  }

  function onMotionClipTransitionEnd(event) {
    if (event?.propertyName && event.propertyName !== "opacity") return;
    if (!motionClipPlaying && !motionClipReady) {
      clearMotionClipFadeTimer();
      motionClipMounted = false;
    }
  }

  async function toggleMotionClip() {
    if (!motionClip || motionClipLoading) return;
    if (motionClipPlaying) {
      stopMotionClip();
      return;
    }
    clearMotionClipFadeTimer();
    motionClipError = null;
    if (motionClipSrc) {
      motionClipReady = false;
      motionClipMounted = true;
      motionClipPlaying = true;
      return;
    }
    const token = ++motionClipGen;
    const targetItem = item;
    const targetClip = motionClip;
    motionClipLoading = true;
    const r = await loadMotionClipViewer(
      {
        invoke,
        call,
        convertFileSrc,
        resolveMotionClipSrc,
        isCancelled: () => token !== motionClipGen,
      },
      { item: targetItem, motionClip: targetClip },
    );
    if (token !== motionClipGen) return;
    motionClipLoading = false;
    if (r.kind === "clip") {
      motionClipSrc = r.src;
      motionClipReady = false;
      motionClipMounted = true;
      motionClipPlaying = true;
    } else if (r.kind === "unavailable" || r.kind === "failed") {
      motionClipError = r.kind;
    }
  }

  function onMotionClipError(event) {
    const kind = classifyVideoError(event?.currentTarget?.error);
    resetMotionClipImmediate();
    motionClipError =
      kind === VIDEO_ERROR_KIND.UNSUPPORTED_CODEC
        ? VIDEO_ERROR_KIND.UNSUPPORTED_CODEC
        : "failed";
  }

  function onMotionClipLoadedMetadata(event) {
    const el = event?.currentTarget;
    if ((Number(el?.videoWidth) || 0) <= 0 || (Number(el?.videoHeight) || 0) <= 0) {
      resetMotionClipImmediate();
      motionClipError = VIDEO_ERROR_KIND.UNSUPPORTED_CODEC;
    }
  }

  function applyVideoFallbackOutcome(out, fallbackErrorKind = null) {
    if (out === "ignored" || out.kind !== "applied") return;
    const r = out.result;
    videoErrorKind = out.errorKind ?? fallbackErrorKind ?? null;
    viewerVideoSrc = null;
    viewerVideoEl = null;
    videoPlaying = false;
    if (r.kind === "thumb") {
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
    const el = event?.currentTarget;
    const token = readVideoToken(el);
    if (!token) return;
    const isActive = () =>
      viewerVideoToken?.gen === token.gen && viewerVideoToken?.hash === token.hash;
    const out = await handleVideoError({
      token,
      error: el?.error ?? null,
      isActive,
      loadThumb: (h) => loadVideoThumbnail({ call, isCancelled: () => false }, { hash: h }),
    });
    applyVideoFallbackOutcome(out);
  }

  async function onVideoLoadedMetadata(event) {
    const el = event?.currentTarget;
    if (el && Number.isFinite(el.duration) && el.duration > 0) {
      videoDuration = el.duration;
    }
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
    applyVideoFallbackOutcome(out, VIDEO_ERROR_KIND.UNSUPPORTED_CODEC);
  }
</script>

<svelte:window onkeydown={onViewerKeydown} />

{#snippet motionClipOverlay()}
  <!-- Live 动图以绝对定位叠层覆盖在常驻静图之上：首帧可播前透明，播完/停止淡出后清理，实现 0 黑帧平滑过渡。 -->
  <div
    class="absolute inset-0 flex h-full w-full items-center justify-center overflow-hidden {motionClipPlaying ? '' : 'pointer-events-none'}"
    data-testid="photo-viewer-motion-stage"
  >
    {#key `${item?.hash}:${motionClipSrc}`}
      <!-- svelte-ignore a11y_media_has_caption -->
      <video
        class="h-full w-full object-contain outline-none transition-opacity duration-150 {motionClipPlaying ? 'cursor-pointer' : 'pointer-events-none'} {motionClipReady ? 'opacity-100' : 'opacity-0'}"
        src={motionClipSrc}
        muted
        autoplay
        playsinline
        data-testid="motion-clip-video"
        bind:this={motionClipEl}
        onclick={stopMotionClip}
        onloadeddata={onMotionClipReady}
        onplaying={onMotionClipReady}
        onended={stopMotionClip}
        onerror={onMotionClipError}
        onloadedmetadata={onMotionClipLoadedMetadata}
        ontransitionend={onMotionClipTransitionEnd}
      ></video>
    {/key}
  </div>
{/snippet}

<Dialog
  open={!!item}
  fullscreen
  onClose={requestClose}
  ariaLabel={photoName(item) || t("ui.photo_view_large")}
>
  <header
    class="photo-viewer-topbar flex flex-none items-center justify-between gap-3 px-4 py-3"
    data-testid="photo-viewer-topbar"
  >
    <button
      type="button"
      class="inline-flex size-11 cursor-pointer items-center justify-center rounded-full border-0 bg-transparent text-paper transition-colors outline-none hover:bg-white/15 focus-visible:ring-2 focus-visible:ring-paper"
      aria-label={t("ui.close")}
      title={t("ui.close")}
      bind:this={viewerCloseBtnEl}
      onclick={() => onClose?.()}
    >
      <ArrowLeftIcon class="size-5" aria-hidden="true" />
    </button>

    <div class="flex items-center gap-1">
      {#if motionClip}
        <button
          type="button"
          class="mr-1 inline-flex h-8 cursor-pointer items-center gap-1.5 rounded-full border border-paper/25 px-2.5 text-[12px] font-semibold leading-[1.3] tracking-[0.04em] transition-colors outline-none focus-visible:ring-2 focus-visible:ring-paper {motionClipPlaying ? 'bg-paper text-ink' : 'bg-white/10 text-paper hover:bg-white/20'}"
          aria-label={t(motionClipPlaying ? "ui.live_photo_stop" : "ui.live_photo_play")}
          aria-pressed={motionClipPlaying}
          title={t(motionClipPlaying ? "ui.live_photo_stop" : "ui.live_photo_play")}
          disabled={motionClipLoading}
          data-testid="photo-viewer-live-toggle"
          onclick={toggleMotionClip}
        >
          <span
            class="size-1.5 rounded-full {motionClipPlaying ? 'bg-ink animate-pulse' : 'bg-paper'}"
            aria-hidden="true"
          ></span>
          <span>{t("ui.live_photo_badge")}</span>
        </button>
      {/if}
      {#if viewerImageActive}
        <div class="mr-1 flex items-center gap-0.5" data-testid="photo-viewer-zoom-controls">
          <button
            type="button"
            class="inline-flex size-10 cursor-pointer items-center justify-center rounded-full border-0 bg-transparent text-paper transition-colors outline-none hover:bg-white/15 focus-visible:ring-2 focus-visible:ring-paper disabled:pointer-events-none disabled:opacity-40"
            aria-label={t("ui.photo_zoom_out")}
            title={t("ui.photo_zoom_out")}
            disabled={viewerZoomScale <= VIEWER_MIN_SCALE}
            onclick={() => viewerZoom?.zoomOut()}
          >
            <ZoomOutIcon class="size-[18px]" aria-hidden="true" />
          </button>
          <span
            class="min-w-[46px] text-center font-mono text-[13px] text-paper tabular-nums"
            data-testid="photo-zoom-scale"
          >
            {Math.round(viewerZoomScale * 100)}%
          </span>
          <button
            type="button"
            class="inline-flex size-10 cursor-pointer items-center justify-center rounded-full border-0 bg-transparent text-paper transition-colors outline-none hover:bg-white/15 focus-visible:ring-2 focus-visible:ring-paper disabled:pointer-events-none disabled:opacity-40"
            aria-label={t("ui.photo_zoom_in")}
            title={t("ui.photo_zoom_in")}
            disabled={viewerZoomScale >= VIEWER_MAX_SCALE}
            onclick={() => viewerZoom?.zoomIn()}
          >
            <ZoomInIcon class="size-[18px]" aria-hidden="true" />
          </button>
          <button
            type="button"
            class="inline-flex size-10 cursor-pointer items-center justify-center rounded-full border-0 bg-transparent text-paper transition-colors outline-none hover:bg-white/15 focus-visible:ring-2 focus-visible:ring-paper disabled:pointer-events-none disabled:opacity-40"
            aria-label={t("ui.photo_zoom_reset")}
            title={t("ui.photo_zoom_reset")}
            disabled={viewerZoomScale <= VIEWER_MIN_SCALE}
            onclick={() => viewerZoom?.reset()}
          >
            <RotateCcwIcon class="size-4" aria-hidden="true" />
          </button>
        </div>
      {/if}

      <DropdownMenu.Root bind:open={menuOpen}>
        <DropdownMenu.Trigger
          class="inline-flex size-11 cursor-pointer items-center justify-center rounded-full border-0 bg-transparent text-paper transition-colors outline-none hover:bg-white/15 focus-visible:ring-2 focus-visible:ring-paper data-[state=open]:bg-white/15"
          aria-label={t("ui.photo_more_actions")}
          title={t("ui.photo_more_actions")}
          data-testid="photo-viewer-more"
        >
          <EllipsisIcon class="size-5" aria-hidden="true" />
        </DropdownMenu.Trigger>
        <DropdownMenu.Content
          align="end"
          sideOffset={8}
          portalProps={{ disabled: true }}
          class="z-[60] w-auto min-w-[224px] rounded-md border border-border bg-paper p-1 text-ink shadow-lg"
        >
          <DropdownMenu.Item
            class="cursor-pointer py-2"
            onSelect={() => {
              if (item) onAddToAlbum?.([item.hash]);
            }}
          >
            <FolderPlusIcon class="size-4" aria-hidden="true" />
            <span>{t("ui.album_add_action")}</span>
          </DropdownMenu.Item>
          <DropdownMenu.Item
            class="cursor-pointer py-2"
            onSelect={() => {
              detailsOpen = !detailsOpen;
            }}
          >
            <InfoIcon class="size-4" aria-hidden="true" />
            <span>{t("ui.photo_details")}</span>
          </DropdownMenu.Item>
          {#if !isVideoItem}
            <DropdownMenu.Item
              class="cursor-pointer py-2"
              disabled={!viewerHasOriginal}
              onSelect={() => {
                if (viewerHasOriginal) onOriginalAction?.("open_asset", "ui.photo_open_original_failed");
              }}
            >
              <ExternalLinkIcon class="size-4" aria-hidden="true" />
              <span>{t("ui.photo_open_original")}</span>
            </DropdownMenu.Item>
          {/if}
          <DropdownMenu.Item
            class="cursor-pointer py-2"
            disabled={!viewerHasOriginal}
            onSelect={() => {
              if (viewerHasOriginal) onOriginalAction?.("reveal_asset", "ui.reveal_failed");
            }}
          >
            <FolderOpenIcon class="size-4" aria-hidden="true" />
            <span>{t("ui.photos_open_in_finder")}</span>
          </DropdownMenu.Item>
          {#if album?.kind === "shared"}
            <DropdownMenu.Separator />
            <DropdownMenu.Item
              variant="destructive"
              class="cursor-pointer py-2"
              disabled={removingFromAlbum}
              onSelect={() => {
                if (!removingFromAlbum) onRemoveFromAlbum?.();
              }}
            >
              <XIcon class="size-4" aria-hidden="true" />
              <span>{t("ui.album_remove_item")}</span>
            </DropdownMenu.Item>
          {/if}
        </DropdownMenu.Content>
      </DropdownMenu.Root>
    </div>
  </header>

  <div class="flex min-h-0 flex-1 overflow-hidden">
    <div
      class="relative flex min-h-0 min-w-0 flex-1 items-center justify-center overflow-hidden bg-surface-dark px-6 pb-6"
      bind:this={viewerViewportEl}
      data-testid="photo-viewer-stage"
    >
      {#if viewerVideoSrc}
        <!-- {#key viewerVideoToken.gen} 确保每次打开换新 DOM，使旧元素异步错误保持旧代快照。 -->
        <!-- 视频主体与轻量底部播控条纵向分排，移除原生 controls 避免 hover 整屏压暗遮罩。 -->
        <div
          class="flex h-full w-full flex-col items-center justify-center gap-3"
          data-testid="photo-viewer-video-layout"
        >
          <div class="flex min-h-0 w-full flex-1 items-center justify-center overflow-hidden">
            {#key viewerVideoToken.gen}
              <!-- svelte-ignore a11y_media_has_caption -->
              <video
                class="max-h-full max-w-full cursor-pointer outline-none"
                src={viewerVideoSrc}
                playsinline
                muted={videoMuted}
                data-video-gen={viewerVideoToken.gen}
                data-video-hash={viewerVideoToken.hash}
                bind:this={viewerVideoEl}
                onclick={toggleVideoPlay}
                onloadedmetadata={onVideoLoadedMetadata}
                ondurationchange={onVideoDurationChange}
                ontimeupdate={onVideoTimeUpdate}
                onplay={onVideoPlay}
                onpause={onVideoPause}
                onended={onVideoEnded}
                onvolumechange={onVideoVolumeChange}
                onerror={onVideoError}
              ></video>
            {/key}
          </div>
          <VideoControlBar
            playing={videoPlaying}
            currentTime={videoCurrentTime}
            duration={videoDuration}
            muted={videoMuted}
            volume={videoVolume}
            bind:playButtonEl={videoPlayBtnEl}
            onTogglePlay={toggleVideoPlay}
            onSeek={seekVideo}
            onToggleMute={toggleVideoMute}
            onVolumeChange={setVideoVolume}
          />
        </div>
      {:else if imageFrame?.src}
        <div class="flex h-full w-full flex-col items-center justify-center gap-3">
          <div class="relative flex min-h-0 w-full flex-1 items-center justify-center overflow-hidden">
            {#key imageFrame}
              {@const frame = imageFrame}
              <!-- 1440 底图与高清原图叠在同一缩放层里：底图始终在，原图失败只是撤掉上层，绝不白屏。 -->
              <div
                class="relative flex h-full w-full items-center justify-center"
                bind:this={viewerImgEl}
                data-testid="photo-viewer-image-layer"
              >
                <img
                  class="max-h-full max-w-full object-contain select-none"
                  src={frame.src}
                  alt={photoName(item)}
                  data-testid="photo-viewer-base-image"
                  onerror={() => imageViewer?.onError(frame)}
                />
                {#if viewerOriginalSrc}
                  <img
                    class="pointer-events-none absolute inset-0 h-full w-full object-contain select-none transition-opacity duration-150 {viewerOriginalReady ? 'opacity-100' : 'opacity-0'}"
                    src={viewerOriginalSrc}
                    alt=""
                    aria-hidden="true"
                    data-testid="viewer-original-image"
                    data-original-stage={viewerOriginalStage}
                    onload={onOriginalImageLoad}
                    onerror={onOriginalImageError}
                  />
                {/if}
              </div>
            {/key}
            {#if motionClipMounted && motionClipSrc}
              {@render motionClipOverlay()}
            {/if}
          </div>
          {#if motionClipError}
            <div
              class="max-w-[680px] flex-none rounded-xl border border-paper/15 bg-ink/90 px-4 py-2 text-[13px] text-paper shadow-sm"
              role="status"
              data-testid="motion-clip-guidance"
            >
              {t(
                motionClipError === VIDEO_ERROR_KIND.UNSUPPORTED_CODEC
                  ? "ui.video_unsupported_codec"
                  : "ui.live_photo_unavailable",
              )}
            </div>
          {/if}
        </div>
      {:else if viewerSrc}
        <div class="flex h-full w-full flex-col items-center justify-center gap-3">
          <div class="flex min-h-0 w-full flex-1 items-center justify-center overflow-hidden">
            <img
              class="max-h-full max-w-full object-contain select-none"
              src={viewerSrc}
              alt={photoName(item)}
              bind:this={viewerImgEl}
              onerror={() => {
                viewerSrc = null;
                viewerFailed = true;
              }}
            />
          </div>
          {#if videoErrorKind === VIDEO_ERROR_KIND.UNSUPPORTED_CODEC}
            <div
              class="flex max-w-[680px] flex-none flex-wrap items-center justify-center gap-3 rounded-xl border border-paper/15 bg-ink/90 px-4 py-2.5 text-[13px] text-paper shadow-sm"
              role="status"
              data-testid="video-unsupported-guidance"
            >
              <span>{t("ui.video_unsupported_codec")}</span>
              {#if viewerHasOriginal && onOriginalAction}
                <button
                  type="button"
                  class="inline-flex cursor-pointer items-center gap-1.5 rounded-full border border-paper/25 bg-white/10 px-3 py-1 text-[12.5px] font-medium text-paper transition-colors outline-none hover:bg-white/20 focus-visible:ring-2 focus-visible:ring-paper"
                  onclick={() => onOriginalAction?.("reveal_asset", "ui.reveal_failed")}
                >
                  <FolderOpenIcon class="size-3.5" aria-hidden="true" />
                  <span>{t("ui.photos_open_in_finder")}</span>
                </button>
              {/if}
            </div>
          {:else if videoErrorKind === VIDEO_ERROR_KIND.NETWORK}
            <div
              class="max-w-[680px] flex-none rounded-xl border border-paper/15 bg-ink/90 px-4 py-2.5 text-[13px] text-paper shadow-sm"
              role="status"
              data-testid="video-network-guidance"
            >
              {t("ui.video_network_failed")}
            </div>
          {/if}
        </div>
      {:else if motionClipMounted && motionClipSrc}
        <div class="relative flex h-full w-full items-center justify-center overflow-hidden">
          {@render motionClipOverlay()}
        </div>
      {:else if viewerFailed || imageFrame?.kind === "failed"}
        {#if viewerFailed && videoErrorKind === VIDEO_ERROR_KIND.UNSUPPORTED_CODEC}
          <div
            class="flex flex-col items-center gap-3 p-10 text-center text-[14px] text-paper"
            role="status"
            data-testid="video-unsupported-guidance"
          >
            <p class="m-0 max-w-[440px]">{t("ui.video_unsupported_codec")}</p>
            {#if viewerHasOriginal && onOriginalAction}
              <button
                type="button"
                class="inline-flex cursor-pointer items-center gap-1.5 rounded-full border border-paper/25 bg-white/10 px-3.5 py-1.5 text-[13px] font-medium text-paper transition-colors outline-none hover:bg-white/20 focus-visible:ring-2 focus-visible:ring-paper"
                onclick={() => onOriginalAction?.("reveal_asset", "ui.reveal_failed")}
              >
                <FolderOpenIcon class="size-4" aria-hidden="true" />
                <span>{t("ui.photos_open_in_finder")}</span>
              </button>
            {/if}
          </div>
        {:else}
          <div class="p-10 text-[14px] text-paper" data-testid="video-load-failed">
            {t(
              viewerFailed
                ? videoErrorKind === VIDEO_ERROR_KIND.NETWORK
                  ? "ui.video_network_failed"
                  : "ui.video_load_failed"
                : "ui.photo_load_failed",
            )}
          </div>
        {/if}
      {:else}
        <div class="p-10 text-[14px] text-paper" role="status">{t("ui.loading")}</div>
      {/if}

      {#if list.length > 1}
        <button
          type="button"
          class="absolute top-1/2 left-4 inline-flex size-11 -translate-y-1/2 cursor-pointer items-center justify-center rounded-full border-0 bg-surface-dark/70 text-paper transition-colors outline-none hover:bg-white/20 focus-visible:ring-2 focus-visible:ring-paper disabled:pointer-events-none disabled:opacity-30"
          aria-label={t("ui.photo_prev")}
          title={t("ui.photo_prev")}
          disabled={!viewerHasPrev}
          onclick={() => step(-1)}
        >
          <ChevronLeftIcon class="size-6" aria-hidden="true" />
        </button>
        <button
          type="button"
          class="absolute top-1/2 right-4 inline-flex size-11 -translate-y-1/2 cursor-pointer items-center justify-center rounded-full border-0 bg-surface-dark/70 text-paper transition-colors outline-none hover:bg-white/20 focus-visible:ring-2 focus-visible:ring-paper disabled:pointer-events-none disabled:opacity-30"
          aria-label={t("ui.photo_next")}
          title={t("ui.photo_next")}
          disabled={!viewerHasNext}
          onclick={() => step(1)}
        >
          <ChevronRightIcon class="size-6" aria-hidden="true" />
        </button>
      {/if}
    </div>

    {#if detailsOpen && item}
      <aside
        class="w-[300px] max-w-[85vw] shrink-0 overflow-y-auto border-l border-white/15 bg-surface-dark px-5 py-4 text-left text-paper"
        aria-label={t("ui.photo_details")}
        data-testid="photo-viewer-details"
      >
        <div class="flex items-center justify-between gap-2 pb-3">
          <h3 class="m-0 text-[15px] font-semibold text-paper">{t("ui.photo_details")}</h3>
          <button
            type="button"
            class="inline-flex size-9 cursor-pointer items-center justify-center rounded-full border-0 bg-transparent text-paper transition-colors outline-none hover:bg-white/15 focus-visible:ring-2 focus-visible:ring-paper"
            aria-label={`${t("ui.close")} ${t("ui.photo_details")}`}
            onclick={() => {
              detailsOpen = false;
            }}
          >
            <XIcon class="size-4" aria-hidden="true" />
          </button>
        </div>

        <dl class="m-0 flex flex-col gap-3.5 text-[13.5px]">
          {#if takenLabel}
            <div>
              <dt class="text-[12.5px] text-[#BFB7AA]">{t("ui.photo_details_taken")}</dt>
              <dd class="m-0 mt-0.5 tabular-nums text-paper">{takenLabel}</dd>
            </div>
          {/if}
          <div>
            <dt class="text-[12.5px] text-[#BFB7AA]">{t("ui.photo_details_type")}</dt>
            <dd class="m-0 mt-0.5 text-paper">
              {t(isVideoItem ? "ui.photo_details_video" : motionClip ? "ui.photo_details_live_photo" : "ui.photo_details_photo")}
            </dd>
          </div>
          {#if videoDurationLabel}
            <div>
              <dt class="text-[12.5px] text-[#BFB7AA]">{t("ui.photo_details_duration")}</dt>
              <dd class="m-0 mt-0.5 font-mono tabular-nums text-paper">{videoDurationLabel}</dd>
            </div>
          {/if}
          {#if viewerOriginalPath}
            <div>
              <dt class="text-[12.5px] text-[#BFB7AA]">{t("ui.photo_details_path")}</dt>
              <dd class="m-0 mt-0.5 break-all font-mono text-[12.5px] text-paper">
                {viewerOriginalPath}
              </dd>
            </div>
          {/if}
        </dl>
        {#if viewerSourceNames.length > 0}
          <p class="m-0 mt-3.5 text-[13.5px] text-paper" data-testid="photo-viewer-sources">
            {t("ui.photo_backup_sources", {
              names: viewerSourceNames.join(t("ui.list_separator")),
            })}
          </p>
        {/if}
      </aside>
    {/if}
  </div>
</Dialog>
