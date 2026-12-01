<script>
  import { untrack } from "svelte";
  import { Button } from "$lib/components/ui/button";
  import { Dialog } from "$lib/components/ui/dialog";
  import { Input } from "$lib/components/ui/input";
  import ArrowLeftIcon from "@lucide/svelte/icons/arrow-left";
  import ImagesIcon from "@lucide/svelte/icons/images";
  import PlusIcon from "@lucide/svelte/icons/plus";
  import XIcon from "@lucide/svelte/icons/x";
  import PhotoThumb from "./PhotoThumb.svelte";
  import { formatVideoDuration } from "./mediaMeta.js";
  import {
    albumCardMeta,
    albumDetailMeta,
    albumGroups,
    createAlbumBrowser,
  } from "./photoAlbums.js";
  import { t } from "./i18n.js";

  let { call, devices, revision, serviceEpoch, photoName, onView, onWarning, confirmDelete } = $props();
  let view = $state.raw({ albums: [], items: [], selected: null, next: null, loading: true, error: null });
  let edit = $state(null);
  let name = $state("");
  let busy = $state(false);
  let writeError = $state(false);
  const browser = createAlbumBrowser({ call: (...args) => call(...args), onChange: (next) => { view = next; } });
  const groups = $derived(albumGroups(view.albums));

  $effect(() => {
    revision;
    untrack(browser.refresh);
    return browser.dispose;
  });

  function select(album) {
    edit = null;
    writeError = false;
    browser.select(album);
  }

  function startEdit(album) {
    name = album?.name ?? "";
    edit = album ? { album_id: album.album_id } : {};
    writeError = false;
  }

  function closeEdit() {
    if (busy) return;
    edit = null;
    writeError = false;
  }

  async function write(method, params, { confirm, onSuccess } = {}) {
    if (busy) return;
    busy = true;
    writeError = false;
    try {
      if (confirm && !await confirm()) return;
      const result = await call(method, params);
      if (result.snapshot_pending) onWarning();
      onSuccess?.();
      await browser.refresh();
    } catch (_) {
      writeError = true;
    } finally {
      busy = false;
    }
  }

  function save(event) {
    event.preventDefault();
    const normalized = name.trim();
    if (!edit || !normalized) return;
    const album_id = edit.album_id;
    return write(album_id ? "album.rename" : "album.create", {
      ...(album_id ? { album_id } : {}), name: normalized,
    }, { onSuccess: () => { edit = null; } });
  }

  function removeAlbum(album) {
    return write("album.delete", { album_id: album.album_id }, {
      confirm: () => confirmDelete(album.name),
    });
  }

  function removeItem(album, asset) {
    return write("album.remove_items", { album_id: album.album_id, hashes: [asset.hash] });
  }
</script>

<div class="flex min-h-0 flex-1 flex-col gap-5">
  {#if view.selected}
    {@const album = view.selected}
    <header class="flex flex-wrap items-start justify-between gap-3 border-b border-divider pb-4" data-testid="album-detail-header">
      <div class="min-w-0 flex-1">
        <button
          type="button"
          class="mb-2 inline-flex cursor-pointer items-center gap-1.5 rounded-sm border-0 bg-transparent px-1 py-0.5 text-[13.5px] font-medium text-ink-60 transition-colors outline-none hover:bg-linen hover:text-ink focus-visible:ring-2 focus-visible:ring-ring disabled:pointer-events-none disabled:opacity-50"
          aria-label={t("ui.album_back")}
          onclick={() => select(null)}
          disabled={busy}
        >
          <ArrowLeftIcon class="size-4 shrink-0" aria-hidden="true" />
          <span>{t("ui.nav_albums")}</span>
        </button>
        <h2 class="m-0 truncate font-serif text-[28px] font-normal leading-[1.3] text-ink">{album.name}</h2>
        <p class="m-0 mt-1 text-[13.5px] text-ink-40">{albumDetailMeta(album, devices, view.items.length)}</p>
      </div>
      {#if album.kind === "shared"}
        <div class="flex flex-none flex-wrap items-center gap-2 pt-1">
          <Button variant="secondary" size="compact" onclick={() => startEdit(album)} disabled={busy}>{t("ui.rename")}</Button>
          <Button variant="danger" size="compact" onclick={() => removeAlbum(album)} disabled={busy}>{t("ui.album_delete")}</Button>
        </div>
      {/if}
    </header>
  {:else}
    <header class="flex flex-wrap items-center justify-between gap-3" data-testid="albums-header">
      <h2 class="m-0 font-serif text-[28px] font-normal leading-[1.3] text-ink">{t("ui.nav_albums")}</h2>
      <div class="flex flex-none items-center gap-2">
        <Button variant="primary" size="compact" onclick={() => startEdit(null)} disabled={busy || !!view.error}>
          <PlusIcon class="size-4" aria-hidden="true" />
          <span>{t("ui.album_new")}</span>
        </Button>
        <Button variant="secondary" size="compact" onclick={browser.refresh} disabled={busy || view.loading}>
          {view.loading ? t("ui.photos_refreshing") : t("ui.photos_refresh")}
        </Button>
      </div>
    </header>
  {/if}

  {#if writeError && !edit}
    <p class="m-0 text-sm text-act" role="alert">{t("ui.album_write_failed")}</p>
  {/if}

  <div class="min-h-0 flex-1 overflow-y-auto pr-1" data-testid="albums-scroll">
    {#if view.error}
      <div class="flex flex-col items-start gap-3 py-4">
        <p class="m-0 text-sm text-act" role="alert">{t("ui.album_load_failed")}</p>
        <Button variant="secondary" size="compact" onclick={browser.refresh}>{t("ui.update_retry")}</Button>
      </div>
    {:else if view.loading && !view.items.length && (view.selected || !view.albums.length)}
      <p class="m-0 py-4 text-sm text-ink-40" role="status">{t("ui.loading")}</p>
    {:else if view.selected}
      {@const album = view.selected}
      {#if !view.items.length}
        <p class="m-0 py-6 text-sm text-ink-40">{t("ui.album_items_empty")}</p>
      {:else}
        <ul class="m-0 grid list-none grid-cols-[repeat(auto-fill,minmax(124px,1fr))] gap-[6px] p-0" data-testid="album-photo-wall">
          {#each view.items as item (item.asset.hash)}
            {@const duration = item.asset.media_type === "video" ? formatVideoDuration(item.asset.duration_ms) : null}
            <li class="group relative min-w-0">
              <button
                type="button"
                class="relative block aspect-square w-full cursor-zoom-in overflow-hidden rounded-sm border-0 bg-border p-0 outline-none hover:outline-2 hover:outline-offset-2 hover:outline-ink focus-visible:ring-2 focus-visible:ring-ring"
                aria-label={photoName(item.asset)}
                onclick={() => onView(item.asset, album, view.items.map((x) => x.asset))}
              >
                <PhotoThumb hash={item.asset.hash} thumbhash={item.asset.thumbhash} {serviceEpoch} />
                {#if item.asset.media_type === "video"}
                  <span
                    class="pointer-events-none absolute right-[5px] bottom-[5px] rounded-[4px] bg-black/65 px-[5px] py-[1px] font-mono text-[11px] leading-[1.3] text-white tabular-nums"
                    data-testid="video-duration-badge"
                  >{duration ?? "▶"}</span>
                {/if}
              </button>
              {#if album.kind === "shared"}
                <button
                  type="button"
                  class="absolute top-1.5 right-1.5 inline-flex size-7 cursor-pointer items-center justify-center rounded-full border-0 bg-surface-dark/75 text-paper opacity-0 transition-opacity outline-none group-hover:opacity-100 group-focus-within:opacity-100 hover:bg-surface-dark focus-visible:opacity-100 focus-visible:ring-2 focus-visible:ring-ring disabled:pointer-events-none disabled:opacity-40"
                  aria-label={t("ui.album_remove_item")}
                  title={t("ui.album_remove_item")}
                  disabled={busy}
                  onclick={() => removeItem(album, item.asset)}
                >
                  <XIcon class="size-3.5" aria-hidden="true" />
                </button>
              {/if}
            </li>
          {/each}
        </ul>
      {/if}
      {#if view.next}
        <div class="mt-4">
          <Button variant="secondary" size="compact" disabled={view.loading} onclick={browser.more}>
            {t(view.loading ? "ui.loading" : "ui.album_more")}
          </Button>
        </div>
      {/if}
    {:else}
      <div class="flex flex-col gap-7 pb-4">
        {#each [["shared", "ui.album_shared", groups.shared], ["source", "ui.album_source", groups.source]] as [groupKey, title, albums] (groupKey)}
          <section data-testid={`album-section-${groupKey}`}>
            <h3 class="m-0 mb-3 text-[15px] font-semibold text-ink">{t(title)}</h3>
            {#if !albums.length}
              <p class="m-0 text-[13.5px] text-ink-40">{t("ui.album_group_empty")}</p>
            {:else}
              <ul class="m-0 grid list-none grid-cols-[repeat(auto-fill,minmax(176px,1fr))] gap-x-4 gap-y-5 p-0" data-testid={`album-grid-${groupKey}`}>
                {#each albums as album (album.album_id)}
                  <li class="min-w-0">
                    <button
                      type="button"
                      class="group block w-full cursor-pointer border-0 bg-transparent p-0 text-left outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:rounded-md disabled:pointer-events-none disabled:opacity-50"
                      onclick={() => select(album)}
                      disabled={busy}
                    >
                      <span class="block aspect-[4/3] w-full overflow-hidden rounded-md bg-linen transition-transform duration-150 group-hover:scale-[1.02]">
                        {#if album.cover_hash}
                          {#key album.cover_hash}
                            <PhotoThumb hash={album.cover_hash} {serviceEpoch} />
                          {/key}
                        {:else}
                          <span class="flex h-full w-full items-center justify-center bg-linen text-ink-40">
                            <ImagesIcon class="size-8" aria-hidden="true" />
                          </span>
                        {/if}
                      </span>
                      <span class="mt-2 block truncate text-[14.5px] font-semibold leading-[1.35] text-ink">{album.name}</span>
                      <span class="mt-0.5 block truncate text-[12.5px] text-ink-40">{albumCardMeta(album, devices)}</span>
                    </button>
                  </li>
                {/each}
              </ul>
            {/if}
          </section>
        {/each}
      </div>
    {/if}
  </div>
</div>

<Dialog
  open={!!edit}
  onClose={closeEdit}
  closeLabel={t("ui.close")}
  class="text-left"
  ariaLabel={t(edit?.album_id ? "ui.rename" : "ui.album_new")}
>
  <h3 class="m-0 text-[16px] font-semibold text-ink">{t(edit?.album_id ? "ui.rename" : "ui.album_new")}</h3>
  <form class="mt-4 flex flex-col gap-4" onsubmit={save}>
    <label class="flex flex-col gap-1.5 text-[13.5px] font-medium text-ink-60">
      <span>{t("ui.album_name")}</span>
      <Input bind:value={name} disabled={busy} />
    </label>
    {#if writeError}
      <p class="m-0 text-sm text-act" role="alert">{t("ui.album_write_failed")}</p>
    {/if}
    <div class="flex justify-end gap-2">
      <Button variant="secondary" size="compact" onclick={closeEdit} disabled={busy}>{t("ui.album_picker_cancel")}</Button>
      <Button type="submit" size="compact" disabled={busy || !name.trim()}>{t(edit?.album_id ? "ui.album_save" : "ui.album_create")}</Button>
    </div>
  </form>
</Dialog>
