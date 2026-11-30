<script>
  import { untrack } from "svelte";
  import { convertFileSrc } from "@tauri-apps/api/core";
  import { callDaemon } from "./daemonApi.js";
  import { createThumbLoader, directThumbUrl } from "./thumbLoader.js";

  let { hash, size = 256, serviceEpoch = 0 } = $props();
  let src = $state(null);
  let failed = $state(false);
  let el = $state(null);
  let started = false;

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
      onSrc: (s) => {
        if (s) failed = false;
        src = s;
      },
      onFailed: () => {
        src = null;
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

{#if src}
  <img class="thumb" src={src} alt="" loading="lazy" bind:this={el} onerror={() => loader.onImgError(src)} />
{:else if failed}
  <!-- 失败格子保留 el 绑定，供服务恢复后可见性重取使用。 -->
  <div class="thumb thumb-fail" bind:this={el}></div>
{:else}
  <div class="thumb thumb-skeleton" bind:this={el}></div>
{/if}

<style>
  .thumb {
    width: 100%;
    height: 100%;
    object-fit: cover;
    display: block;
    border-radius: var(--pp-radius-control-sm, 6px);
    background: var(--pp-border, #e8e0d5);
  }
  .thumb-fail {
    background: var(--pp-border, #e8e0d5);
  }
  .thumb-skeleton {
    background: var(--pp-border, #e8e0d5);
  }
</style>
