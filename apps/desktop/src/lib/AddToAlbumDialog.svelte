<script>
  import { tick } from "svelte";
  import { Button } from "$lib/components/ui/button";
  import { Dialog } from "$lib/components/ui/dialog";
  import { Input } from "$lib/components/ui/input";
  import ImagesIcon from "@lucide/svelte/icons/images";
  import PlusIcon from "@lucide/svelte/icons/plus";
  import PhotoThumb from "./PhotoThumb.svelte";
  import { albumDetailMeta, albumGroups } from "./photoAlbums.js";
  import { t } from "./i18n.js";

  let {
    open = false,
    hashes = [],
    call,
    devices = [],
    revision = 0,
    serviceEpoch = 0,
    onClose,
    onAdded,
    onWarning,
  } = $props();

  let albums = $state([]);
  let loading = $state(false);
  let loadError = $state(false);
  let writeError = $state(false);
  let busy = $state(false);
  let retry = $state(0);
  let creating = $state(false);
  let newName = $state("");
  let createInputEl = $state(null);
  let disposed = false;

  $effect(() => () => {
    disposed = true;
  });

  $effect(() => {
    if (!open) {
      creating = false;
      newName = "";
      writeError = false;
      busy = false;
      return;
    }
    revision;
    retry;
    let live = true;
    loading = true;
    loadError = false;
    call("album.list")
      .then((reply) => {
        if (!live) return;
        albums = albumGroups(reply?.albums ?? []).shared;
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

  function handleClose() {
    if (busy) return;
    onClose?.();
  }

  async function startCreate() {
    if (busy) return;
    creating = true;
    newName = "";
    writeError = false;
    await tick();
    createInputEl?.focus();
  }

  function cancelCreate() {
    if (busy) return;
    creating = false;
    newName = "";
    writeError = false;
  }

  async function addToAlbum(album) {
    if (!album?.album_id || !hashes?.length || busy) return;
    busy = true;
    writeError = false;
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

  async function createAndAdd(event) {
    event.preventDefault();
    const normalized = newName.trim();
    if (!normalized || !hashes?.length || busy) return;
    busy = true;
    writeError = false;
    let createdAlbum = null;
    try {
      const created = await call("album.create", { name: normalized });
      if (disposed) return;
      if (created?.snapshot_pending) onWarning?.();
      createdAlbum = created?.album ?? null;
      if (!createdAlbum?.album_id) throw new Error("missing album_id");
      const reply = await call("album.add_items", {
        album_id: createdAlbum.album_id,
        hashes,
      });
      if (disposed) return;
      if (reply?.snapshot_pending) onWarning?.();
      onAdded?.({
        added: reply?.added ?? 0,
        albumId: createdAlbum.album_id,
        albumName: createdAlbum.name,
        total: hashes.length,
      });
      onClose?.();
    } catch (_) {
      if (!disposed) {
        if (createdAlbum?.album_id) {
          if (!albums.some((a) => a.album_id === createdAlbum.album_id)) {
            albums = [createdAlbum, ...albums];
          }
          creating = false;
          newName = "";
        }
        writeError = true;
      }
    } finally {
      if (!disposed) busy = false;
    }
  }
</script>

<Dialog
  {open}
  onClose={handleClose}
  closeLabel={t("ui.close")}
  ariaLabel={t("ui.album_add_action")}
  class="w-[440px] max-w-[92vw] px-6 pt-6 pb-5 text-left"
>
  <div class="pr-8">
    <h3 class="m-0 text-[17px] font-semibold leading-[1.35] text-ink">{t("ui.album_add_action")}</h3>
    {#if hashes.length > 1}
      <p class="m-0 mt-1 text-[13px] text-ink-40" data-testid="add-to-album-count">
        {t("ui.album_add_selected_count", { n: hashes.length })}
      </p>
    {/if}
  </div>

  <div class="mt-4 border-b border-divider pb-3">
    {#if creating}
      <form class="flex items-center gap-2" onsubmit={createAndAdd} data-testid="add-to-album-create-form">
        <Input
          bind:ref={createInputEl}
          bind:value={newName}
          placeholder={t("ui.album_name")}
          aria-label={t("ui.album_name")}
          disabled={busy}
          class="flex-1"
        />
        <Button type="submit" size="compact" disabled={busy || !newName.trim()}>
          {t("ui.album_create")}
        </Button>
        <Button type="button" variant="secondary" size="compact" onclick={cancelCreate} disabled={busy}>
          {t("ui.album_picker_cancel")}
        </Button>
      </form>
    {:else}
      <button
        type="button"
        class="flex w-full cursor-pointer items-center gap-3 rounded-md border-0 bg-transparent px-2 py-2 text-left font-sans transition-colors outline-none hover:bg-linen focus-visible:ring-2 focus-visible:ring-ring disabled:pointer-events-none disabled:opacity-50"
        data-testid="add-to-album-new"
        onclick={startCreate}
        disabled={busy}
      >
        <span class="flex size-11 shrink-0 items-center justify-center rounded-sm bg-linen text-ink">
          <PlusIcon class="size-5" aria-hidden="true" />
        </span>
        <span class="text-[15px] font-semibold text-ink">{t("ui.album_new")}</span>
      </button>
    {/if}
  </div>

  <div class="mt-3 max-h-[min(48vh,340px)] overflow-y-auto">
    {#if loading}
      <p class="m-0 py-4 text-sm text-ink-60" role="status">{t("ui.loading")}</p>
    {:else if loadError}
      <div class="flex flex-col items-start gap-2.5 py-3">
        <p class="m-0 text-sm text-act" role="alert">{t("ui.album_load_failed")}</p>
        <Button variant="secondary" size="compact" onclick={() => { retry++; }}>
          {t("ui.update_retry")}
        </Button>
      </div>
    {:else if !albums.length}
      <p class="m-0 py-4 text-sm text-ink-40">{t("ui.album_picker_empty")}</p>
    {:else}
      <ul class="m-0 flex list-none flex-col gap-1 p-0" data-testid="add-to-album-list">
        {#each albums as album (album.album_id)}
          <li class="min-w-0">
            <button
              type="button"
              class="flex w-full cursor-pointer items-center gap-3 rounded-md border-0 bg-transparent px-2 py-2 text-left font-sans transition-colors outline-none hover:bg-linen focus-visible:ring-2 focus-visible:ring-ring disabled:pointer-events-none disabled:opacity-50"
              disabled={busy}
              onclick={() => addToAlbum(album)}
            >
              <span class="block size-11 shrink-0 overflow-hidden rounded-sm bg-linen">
                {#if album.cover_hash}
                  {#key album.cover_hash}
                    <PhotoThumb hash={album.cover_hash} {serviceEpoch} />
                  {/key}
                {:else}
                  <span class="flex h-full w-full items-center justify-center text-ink-40">
                    <ImagesIcon class="size-5" aria-hidden="true" />
                  </span>
                {/if}
              </span>
              <span class="min-w-0 flex-1">
                <span class="block truncate text-[14.5px] font-semibold leading-[1.35] text-ink">
                  {album.name}
                </span>
                <span class="mt-0.5 block truncate text-[12.5px] text-ink-40">
                  {albumDetailMeta(album, devices)}
                </span>
              </span>
            </button>
          </li>
        {/each}
      </ul>
    {/if}
  </div>

  {#if writeError}
    <p class="m-0 mt-3 text-sm text-act" role="alert">{t("ui.album_write_failed")}</p>
  {/if}
</Dialog>
