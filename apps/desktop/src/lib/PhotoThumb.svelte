<script>
  import { untrack } from "svelte";
  import { convertFileSrc } from "@tauri-apps/api/core";
  import { callDaemon } from "./daemonApi.js";
  import { decodeThumbHashUrl } from "./mediaMeta.js";
  import { createThumbLoader, directThumbUrl } from "./thumbLoader.js";

  let { hash, size = 256, serviceEpoch = 0, thumbhash = null } = $props();
  let src = $state(null);
  let isPlaceholderSrc = $state(false);
  let loaded = $state(false);
  let failed = $state(false);
  let el = $state(null);
  let started = false;
  const placeholderUrl = $derived(decodeThumbHashUrl(thumbhash));

  function whenVisible(fn) {
    if (!el) return () => {};
    const io = new IntersectionObserver((entries) => {
      if (!entries[0].isIntersecting) return;
      io.disconnect();
      fn();
    });
    io.observe(el);
    return () => io.disconnect();
  }

  const loader = createThumbLoader(
    {
      call: (method, params) => callDaemon(method, params),
      directUrl: () => directThumbUrl(convertFileSrc, hash, size),
      schedule: (ms, fn) => {
        const t = setTimeout(fn, ms);
        return () => clearTimeout(t);
      },
      whenVisible: (fn) => whenVisible(fn),
      onSrc: (s, meta) => {
        if (s) failed = false;
        const nextPlaceholder = Boolean(meta?.placeholder);
        if (s !== src || nextPlaceholder !== isPlaceholderSrc) loaded = false;
        isPlaceholderSrc = nextPlaceholder;
        src = s;
      },
      onFailed: () => {
        src = null;
        isPlaceholderSrc = false;
        loaded = false;
        failed = true;
      },
    },
    {
      get hash() {
        return hash;
      },
      get size() {
        return size;
      },
    }
  );

  $effect(() => () => loader.dispose());

  // 只跟踪 serviceEpoch，用 untrack 避免 el 切换成灰块时在离线状态下重复重试。
  $effect(() => {
    serviceEpoch;
    untrack(() => loader.retryFailed());
  });

  $effect(() => {
    if (!el || started) return;
    const io = new IntersectionObserver(
      (entries) => {
        if (!entries[0].isIntersecting) return;
        io.disconnect();
        started = true;
        loader.load();
      },
      { rootMargin: "200px" }
    );
    io.observe(el);
    return () => io.disconnect();
  });
</script>

<div class="thumb-frame" bind:this={el}>
  {#if placeholderUrl && !loaded}
    <img class="thumb thumb-placeholder" src={placeholderUrl} alt="" aria-hidden="true" data-testid="thumbhash-placeholder" />
  {/if}
  {#if src && !(placeholderUrl && isPlaceholderSrc)}
    <img
      class="thumb thumb-real"
      class:thumb-ready={loaded}
      src={src}
      alt=""
      loading="lazy"
      onload={() => { if (!isPlaceholderSrc) loaded = true; }}
      onerror={() => { loaded = false; loader.onImgError(src); }}
    />
  {:else if failed && !placeholderUrl}
    <div class="thumb thumb-fail"></div>
  {:else if !placeholderUrl}
    <div class="thumb thumb-skeleton"></div>
  {/if}
</div>

<style>
  .thumb-frame {
    position: relative;
    width: 100%;
    height: 100%;
    border-radius: var(--pp-radius-control-sm, 6px);
    overflow: hidden;
    background: var(--pp-border, #e8e0d5);
  }
  .thumb {
    width: 100%;
    height: 100%;
    object-fit: cover;
    display: block;
    border-radius: var(--pp-radius-control-sm, 6px);
    background: var(--pp-border, #e8e0d5);
  }
  .thumb-placeholder {
    position: absolute;
    inset: 0;
    filter: blur(2px);
    transform: scale(1.04);
  }
  .thumb-real {
    position: relative;
    background: transparent;
  }
  .thumb-fail {
    background: var(--pp-border, #e8e0d5);
  }
  .thumb-skeleton {
    background: var(--pp-border, #e8e0d5);
  }
</style>
