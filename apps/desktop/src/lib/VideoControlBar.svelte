<script>
  import PauseIcon from "@lucide/svelte/icons/pause";
  import PlayIcon from "@lucide/svelte/icons/play";
  import Volume1Icon from "@lucide/svelte/icons/volume-1";
  import Volume2Icon from "@lucide/svelte/icons/volume-2";
  import VolumeXIcon from "@lucide/svelte/icons/volume-x";
  import { clampSeekTime, formatPlaybackTime, normalizeVolume } from "./viewerVideo.js";
  import { t } from "./i18n.js";

  let {
    playing = false,
    currentTime = 0,
    duration = 0,
    muted = true,
    volume = 1,
    playButtonEl = $bindable(null),
    onTogglePlay,
    onSeek,
    onToggleMute,
    onVolumeChange,
  } = $props();

  const safeDuration = $derived(
    typeof duration === "number" && Number.isFinite(duration) && duration > 0 ? duration : 0,
  );
  const clampedTime = $derived(clampSeekTime(currentTime, safeDuration));
  const progressPercent = $derived(
    safeDuration > 0 ? Math.min(100, Math.max(0, (clampedTime / safeDuration) * 100)) : 0,
  );
  const currentLabel = $derived(formatPlaybackTime(clampedTime));
  const durationLabel = $derived(formatPlaybackTime(safeDuration));
  const safeVolume = $derived(normalizeVolume(volume));
  const isMuted = $derived(muted || safeVolume <= 0);
  const effectiveVolume = $derived(isMuted ? 0 : safeVolume);
  const volumePercent = $derived(Math.round(effectiveVolume * 100));
  const playLabel = $derived(playing ? t("ui.video_pause") : t("ui.video_play"));
  const muteLabel = $derived(isMuted ? t("ui.video_unmute") : t("ui.video_mute"));

  function handleSeekInput(event) {
    onSeek?.(Number(event.currentTarget.value));
  }

  function handleVolumeInput(event) {
    onVolumeChange?.(Number(event.currentTarget.value));
  }
</script>

<div
  class="flex w-full max-w-[680px] flex-none items-center gap-2.5 rounded-full border border-paper/15 bg-ink/90 px-3 py-1 text-paper shadow-sm"
  role="group"
  aria-label={t("ui.video_controls")}
  data-testid="video-control-bar"
>
  <button
    type="button"
    class="inline-flex size-11 shrink-0 cursor-pointer items-center justify-center rounded-full border-0 bg-transparent text-paper transition-colors outline-none hover:bg-paper/15 focus-visible:ring-2 focus-visible:ring-paper"
    aria-label={playLabel}
    title={playLabel}
    data-testid="video-play-toggle"
    bind:this={playButtonEl}
    onclick={() => onTogglePlay?.()}
  >
    {#if playing}
      <PauseIcon class="size-5" aria-hidden="true" />
    {:else}
      <PlayIcon class="size-5" aria-hidden="true" />
    {/if}
  </button>

  <span
    class="shrink-0 font-mono text-[13px] tabular-nums text-paper select-none"
    data-testid="video-time-display"
  >
    {currentLabel} / {durationLabel}
  </span>

  <input
    type="range"
    class="video-range h-8 min-w-[80px] flex-1 cursor-pointer bg-transparent outline-none focus-visible:ring-2 focus-visible:ring-paper focus-visible:ring-offset-2 focus-visible:ring-offset-ink disabled:cursor-default disabled:opacity-45"
    style={`--range-progress: ${progressPercent}%`}
    min={0}
    max={safeDuration}
    step={0.1}
    value={clampedTime}
    disabled={safeDuration <= 0}
    aria-label={t("ui.video_seek")}
    aria-valuetext={`${currentLabel} / ${durationLabel}`}
    data-testid="video-seek-slider"
    oninput={handleSeekInput}
  />

  <button
    type="button"
    class="inline-flex size-11 shrink-0 cursor-pointer items-center justify-center rounded-full border-0 bg-transparent text-paper transition-colors outline-none hover:bg-paper/15 focus-visible:ring-2 focus-visible:ring-paper"
    aria-label={muteLabel}
    title={muteLabel}
    data-testid="video-mute-toggle"
    onclick={() => onToggleMute?.()}
  >
    {#if isMuted}
      <VolumeXIcon class="size-5" aria-hidden="true" />
    {:else if effectiveVolume < 0.5}
      <Volume1Icon class="size-5" aria-hidden="true" />
    {:else}
      <Volume2Icon class="size-5" aria-hidden="true" />
    {/if}
  </button>

  <input
    type="range"
    class="video-range h-8 w-[76px] shrink-0 cursor-pointer bg-transparent outline-none focus-visible:ring-2 focus-visible:ring-paper focus-visible:ring-offset-2 focus-visible:ring-offset-ink"
    style={`--range-progress: ${volumePercent}%`}
    min={0}
    max={1}
    step={0.05}
    value={effectiveVolume}
    aria-label={t("ui.video_volume")}
    aria-valuetext={`${volumePercent}%`}
    data-testid="video-volume-slider"
    oninput={handleVolumeInput}
  />
</div>

<style>
  .video-range {
    -webkit-appearance: none;
    appearance: none;
    border-radius: 999px;
  }

  .video-range::-webkit-slider-runnable-track {
    height: 4px;
    border-radius: 999px;
    background: linear-gradient(
      to right,
      var(--pp-paper) var(--range-progress, 0%),
      color-mix(in srgb, var(--pp-paper) 28%, transparent) var(--range-progress, 0%)
    );
  }

  .video-range::-webkit-slider-thumb {
    -webkit-appearance: none;
    appearance: none;
    width: 14px;
    height: 14px;
    margin-top: -5px;
    border-radius: 999px;
    border: 2px solid var(--pp-ink);
    background: var(--pp-paper);
  }

  .video-range::-moz-range-track {
    height: 4px;
    border-radius: 999px;
    background: color-mix(in srgb, var(--pp-paper) 28%, transparent);
  }

  .video-range::-moz-range-progress {
    height: 4px;
    border-radius: 999px;
    background: var(--pp-paper);
  }

  .video-range::-moz-range-thumb {
    width: 14px;
    height: 14px;
    border-radius: 999px;
    border: 2px solid var(--pp-ink);
    background: var(--pp-paper);
  }
</style>
