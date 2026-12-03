<script>
  import { Button } from "$lib/components/ui/button";
  import { Dialog } from "$lib/components/ui/dialog";
  import PhotoTile from "./PhotoTile.svelte";
  import { applyRangeSelection, toggleSelection } from "./photoSelection.js";
  import { t } from "./i18n.js";

  const PAGE_SIZE = 60;

  let {
    open = false,
    album = null,
    existingHashes = [],
    call,
    serviceEpoch = 0,
    photoName,
    onClose,
    onAdded,
    onWarning,
  } = $props();

  let items = $state([]);
  let nextCursor = $state(null);
  let loading = $state(false);
  let loadingMore = $state(false);
  let loadError = $state(false);
  let writeError = $state(false);
  let busy = $state(false);
  let retry = $state(0);
  let picked = $state(new Set());
  let anchor = $state(null);
  let disposed = false;

  const existingSet = $derived(new Set(existingHashes ?? []));
  const orderedHashes = $derived(items.map((it) => it.hash));

  $effect(() => () => {
    disposed = true;
  });

  $effect(() => {
    if (!open || !album?.album_id) {
      items = [];
      nextCursor = null;
      picked = new Set();
      anchor = null;
      writeError = false;
      loadError = false;
      busy = false;
      return;
    }
    retry;
    let live = true;
    loading = true;
    loadError = false;
    call("timeline.page", { cursor: null, limit: PAGE_SIZE })
      .then((reply) => {
        if (!live) return;
        items = reply?.items ?? [];
        nextCursor = reply?.next ?? null;
      })
      .catch(() => {
        if (live) loadError = true;
      })
      .finally(() => {
        if (live) loading = false;
      });
    return () => {
      live = false;
    };
  });

  async function loadMore() {
    if (loadingMore || !nextCursor) return;
    loadingMore = true;
    try {
      const reply = await call("timeline.page", { cursor: nextCursor, limit: PAGE_SIZE });
      if (disposed) return;
      items = items.concat(reply?.items ?? []);
      nextCursor = reply?.next ?? null;
    } catch (_) {
      if (!disposed) nextCursor = null;
    } finally {
      if (!disposed) loadingMore = false;
    }
  }

  function handleClose() {
    if (busy) return;
    onClose?.();
  }

  function togglePick(hash, shiftKey = false) {
    if (busy) return;
    picked = shiftKey
      ? applyRangeSelection(picked, orderedHashes, anchor, hash)
      : toggleSelection(picked, hash);
    anchor = hash;
  }

  async function submit() {
    if (!album?.album_id || picked.size === 0 || busy) return;
    busy = true;
    writeError = false;
    const hashes = [...picked];
    try {
      const reply = await call("album.add_items", {
        album_id: album.album_id,
        hashes,
      });
      if (disposed) return;
      if (reply?.snapshot_pending) onWarning?.();
      onAdded?.({
        added: reply?.added ?? 0,
        albumId: album.album_id,
        albumName: album.name,
        total: hashes.length,
      });
      onClose?.();
    } catch (_) {
      if (!disposed) writeError = true;
    } finally {
      if (!disposed) busy = false;
    }
  }
</script>

<Dialog
  {open}
  onClose={handleClose}
  closeLabel={t("ui.close")}
  ariaLabel={t("ui.album_add_photos_title", { name: album?.name ?? "" })}
  class="flex max-h-[86vh] w-[min(92vw,760px)] flex-col px-6 pt-6 pb-5 text-left"
>
  <div class="pr-8">
    <h3 class="m-0 text-[17px] font-semibold leading-[1.35] text-ink">
      {t("ui.album_add_photos_title", { name: album?.name ?? "" })}
    </h3>
  </div>

  <div class="mt-4 min-h-[200px] flex-1 overflow-y-auto pr-1" data-testid="album-photo-picker-grid">
    {#if loading}
      <p class="m-0 py-6 text-sm text-ink-60" role="status">{t("ui.photos_loading")}</p>
    {:else if loadError}
      <div class="flex flex-col items-start gap-2.5 py-4">
        <p class="m-0 text-sm text-act" role="alert">{t("ui.album_load_failed")}</p>
        <Button variant="secondary" size="compact" onclick={() => { retry++; }}>
          {t("ui.update_retry")}
        </Button>
      </div>
    {:else if !items.length}
      <p class="m-0 py-6 text-sm text-ink-40">{t("ui.photos_empty")}</p>
    {:else}
      <ul class="m-0 grid list-none grid-cols-[repeat(auto-fill,minmax(104px,1fr))] gap-[6px] p-0">
        {#each items as item (item.hash)}
          {@const selected = picked.has(item.hash)}
          {@const alreadyIn = existingSet.has(item.hash)}
          <li class="group relative min-w-0">
            <PhotoTile
              hash={item.hash}
              thumbhash={item.thumbhash}
              {serviceEpoch}
              mediaType={item.media_type}
              durationMs={item.duration_ms}
              motionClip={item.motion_clip}
              label={photoName(item)}
              {selected}
              selectMode={true}
              alwaysShowCheckbox={true}
              {alreadyIn}
              disabled={busy}
              onclick={(e) => togglePick(item.hash, e.shiftKey)}
              onToggle={(shift) => togglePick(item.hash, shift)}
            />
          </li>
        {/each}
      </ul>
      {#if nextCursor}
        <div class="mt-4">
          <Button variant="secondary" size="compact" disabled={loadingMore || busy} onclick={loadMore}>
            {t(loadingMore ? "ui.loading" : "ui.album_more")}
          </Button>
        </div>
      {/if}
    {/if}
  </div>

  {#if writeError}
    <p class="m-0 mt-3 text-sm text-act" role="alert">{t("ui.album_write_failed")}</p>
  {/if}

  <div class="mt-4 flex flex-wrap items-center justify-between gap-3 border-t border-divider pt-4">
    <span class="text-[13.5px] font-medium text-ink-60" data-testid="album-photo-picker-count">
      {t("ui.album_add_selected_count", { n: picked.size })}
    </span>
    <div class="flex items-center gap-2">
      <Button variant="secondary" size="compact" onclick={handleClose} disabled={busy}>
        {t("ui.album_picker_cancel")}
      </Button>
      <Button size="compact" onclick={submit} disabled={busy || picked.size === 0}>
        {picked.size > 0
          ? t("ui.album_add_photos_confirm", { n: picked.size })
          : t("ui.album_add_photos")}
      </Button>
    </div>
  </div>
</Dialog>
