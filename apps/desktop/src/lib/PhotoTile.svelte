<script>
  import { Checkbox } from "$lib/components/ui/checkbox";
  import PhotoThumb from "./PhotoThumb.svelte";
  import { formatVideoDuration, normalizeMotionClip } from "./mediaMeta.js";
  import { t } from "./i18n.js";

  let {
    hash,
    thumbhash = null,
    serviceEpoch = 0,
    mediaType = "photo",
    durationMs = null,
    motionClip = null,
    label,
    selected = false,
    selectMode = false,
    alwaysShowCheckbox = false,
    alreadyIn = false,
    disabled = false,
    onclick,
    onToggle,
  } = $props();

  let checkboxShift = false;
  const isVideo = $derived(String(mediaType || "").startsWith("video"));
  const duration = $derived(isVideo ? formatVideoDuration(durationMs) : null);
  const isLivePhoto = $derived(!isVideo && Boolean(normalizeMotionClip(motionClip)));
</script>

<button
  type="button"
  class="relative block aspect-square w-full overflow-hidden rounded-sm border-0 border-none bg-linen p-0 outline-none focus-visible:ring-2 focus-visible:ring-ring {selectMode ? 'cursor-pointer' : 'cursor-zoom-in'}"
  aria-label={label}
  aria-pressed={selectMode ? selected : undefined}
  {disabled}
  {onclick}
>
  <span
    class="block size-full overflow-hidden transition-transform duration-150 {selected ? 'scale-[0.94] rounded-[3px]' : ''}"
  >
    <PhotoThumb {hash} {thumbhash} {serviceEpoch} />
  </span>
  {#if isVideo}
    <span
      class="pointer-events-none absolute right-[5px] bottom-[5px] rounded-[4px] bg-black/65 px-[5px] py-[1px] font-mono text-[11px] leading-[1.3] text-white tabular-nums"
      data-testid="video-duration-badge"
    >{duration ?? "▶"}</span>
  {:else if isLivePhoto}
    <span
      class="pointer-events-none absolute top-[5px] right-[5px] rounded-[4px] bg-black/65 px-[5px] py-[1px] font-mono text-[10px] font-semibold leading-[1.3] tracking-[0.04em] text-white"
      data-testid="live-photo-badge"
      aria-hidden="true"
    >{t("ui.live_photo_badge")}</span>
  {/if}
  {#if alreadyIn && !selected}
    <span
      class="pointer-events-none absolute inset-0 bg-surface-dark/25"
      aria-hidden="true"
    ></span>
  {/if}
  {#if selected}
    <span
      class="pointer-events-none absolute inset-0 bg-ink/8"
      data-selected-overlay="true"
      aria-hidden="true"
    ></span>
  {/if}
</button>
<div
  class="absolute top-2 left-2 z-10 flex items-center justify-center {alwaysShowCheckbox ? '' : `transition-opacity ${selectMode || selected ? 'opacity-100' : 'opacity-0 group-hover:opacity-100 group-focus-within:opacity-100'}`}"
>
  <Checkbox
    checked={selected}
    {disabled}
    aria-label={`${t("ui.photos_select_item")} ${label}`}
    class="size-[18px] rounded-[5px] border-[1.5px] border-white bg-ink/20 shadow-[0_1px_3px_rgba(0,0,0,0.45)] data-checked:border-ink data-checked:bg-ink data-checked:text-paper"
    onclick={(e) => {
      e.stopPropagation();
      checkboxShift = e.shiftKey;
    }}
    onCheckedChange={() => {
      const s = checkboxShift;
      checkboxShift = false;
      onToggle?.(s);
    }}
  />
</div>
