<script>
  import { untrack } from "svelte";
  import { Button } from "$lib/components/ui/button";
  import { Input } from "$lib/components/ui/input";
  import { Card } from "$lib/components/ui/card";
  import PhotoThumb from "./PhotoThumb.svelte";
  import { albumDeviceName, albumGroups, albumOwnerText, createAlbumBrowser } from "./photoAlbums.js";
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
</script>

<Card class="min-h-0 flex-1 overflow-y-auto">
  {#if view.selected}
    {@const album = view.selected}
    <div class="flex flex-wrap items-center gap-2">
      <Button variant="secondary" onclick={() => select(null)} disabled={busy}>{t("ui.album_back")}</Button>
      {#if album.kind === "shared"}
        <Button variant="secondary" onclick={() => startEdit(album)} disabled={busy}>{t("ui.rename")}</Button>
        <Button variant="danger" onclick={() => removeAlbum(album)} disabled={busy}>{t("ui.album_delete")}</Button>
      {/if}
    </div>
    <h3 class="mt-4 mb-1 text-lg font-semibold text-ink">{album.name}</h3>
    <p class="mb-3 text-sm text-ink-60">{albumOwnerText(album, devices)}</p>
  {:else}
    <Button variant="secondary" onclick={() => startEdit(null)} disabled={busy || !!view.error}>{t("ui.album_new")}</Button>
  {/if}

  {#if edit}
    <form class="my-3 flex flex-wrap items-end gap-2" onsubmit={save}>
      <label class="min-w-40 text-sm text-ink-60">
        {t("ui.album_name")}
        <Input bind:value={name} disabled={busy} />
      </label>
      <Button type="submit" disabled={busy || !name.trim()}>{t(edit.album_id ? "ui.album_save" : "ui.album_create")}</Button>
      <Button variant="secondary" onclick={() => { edit = null; }} disabled={busy}>{t("ui.close")}</Button>
    </form>
  {/if}
  {#if writeError}
    <p class="my-2 text-sm text-ink" role="alert">{t("ui.album_write_failed")}</p>
  {/if}

  {#if view.error}
    <p class="my-2 text-sm text-ink" role="alert">{t("ui.album_load_failed")}</p>
    <Button variant="secondary" onclick={browser.refresh}>{t("ui.update_retry")}</Button>
  {:else if view.loading && !view.items.length}
    <p class="my-2 text-sm text-ink-60" role="status">{t("ui.loading")}</p>
  {:else if view.selected}
    {@const album = view.selected}
    {#if !view.items.length}
      <p class="my-2 text-sm text-ink-60">{t("ui.album_items_empty")}</p>
    {:else}
      <ul class="grid list-none grid-cols-[repeat(auto-fill,minmax(150px,1fr))] gap-3 p-0">
        {#each view.items as item (item.asset.hash)}
          <li class="min-w-0 overflow-hidden rounded-md border border-border p-2">
            <button class="block aspect-square w-full cursor-zoom-in overflow-hidden rounded-sm bg-border p-0 focus-visible:ring-3 focus-visible:ring-ring"
              aria-label={photoName(item.asset)} onclick={() => onView(item.asset)}>
              <PhotoThumb hash={item.asset.hash} {serviceEpoch} />
            </button>
            <p class="my-2 break-words text-sm text-ink-60">
              {t(album.kind === "source" ? "ui.album_source_device" : "ui.album_added_by", { name: albumDeviceName(item.added_by ?? (album.kind === "source" ? album.owner_device : null), devices) })}
            </p>
            {#if album.kind === "shared"}
              <Button variant="secondary" size="compact" disabled={busy} onclick={() => write("album.remove_items", { album_id: album.album_id, hashes: [item.asset.hash] })}>
                {t("ui.album_remove_item")}
              </Button>
            {/if}
          </li>
        {/each}
      </ul>
    {/if}
    {#if view.next}
      <Button variant="secondary" disabled={view.loading} onclick={browser.more}>{t(view.loading ? "ui.loading" : "ui.album_more")}</Button>
    {/if}
  {:else}
    {#each [["ui.album_shared", groups.shared], ["ui.album_source", groups.source]] as [title, albums] (title)}
      <section class="mt-4">
        <h3 class="mb-2 text-lg font-semibold text-ink">{t(title)}</h3>
        {#if !albums.length}
          <p class="my-2 text-sm text-ink-60">{t("ui.album_group_empty")}</p>
        {:else}
          <ul class="grid list-none grid-cols-[repeat(auto-fill,minmax(184px,1fr))] gap-2 p-0">
            {#each albums as album (album.album_id)}
              <li class="min-w-0">
                <button class="block w-full rounded-md border border-border p-3 text-left hover:bg-linen focus-visible:ring-3 focus-visible:ring-ring"
                  onclick={() => select(album)} disabled={busy}>
                  {#if album.cover_hash}
                    {#key album.cover_hash}
                      <span class="mb-2 block aspect-video overflow-hidden rounded-sm bg-border">
                        <PhotoThumb hash={album.cover_hash} {serviceEpoch} />
                      </span>
                    {/key}
                  {/if}
                  <span class="block break-words font-semibold text-ink">{album.name}</span>
                  <span class="block break-words text-sm text-ink-60">{albumOwnerText(album, devices)}</span>
                </button>
              </li>
            {/each}
          </ul>
        {/if}
      </section>
    {/each}
  {/if}
</Card>
