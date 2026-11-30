<script>
  import { Button } from "$lib/components/ui/button";
  import { albumGroups, albumOwnerText } from "./photoAlbums.js";
  import { t } from "./i18n.js";

  let { call, hash, devices, revision, onClose, onAdded, onWarning } = $props();
  let albums = $state([]);
  let selected = $state("");
  let loading = $state(true);
  let loadError = $state(false);
  let writeError = $state(false);
  let busy = $state(false);
  let retry = $state(0);
  let disposed = false;
  $effect(() => () => { disposed = true; });

  $effect(() => {
    revision;
    retry;
    let live = true;
    loading = true;
    loadError = false;
    call("album.list").then((reply) => {
      if (!live) return;
      albums = albumGroups(reply.albums).shared;
      if (!albums.some(({ album_id }) => album_id === selected)) selected = "";
    }).catch(() => {
      if (live) loadError = true;
    }).finally(() => {
      if (live) loading = false;
    });
    return () => { live = false; };
  });

  async function submit(event) {
    event.preventDefault();
    if (!selected || busy) return;
    busy = true;
    writeError = false;
    try {
      const reply = await call("album.add_items", { album_id: selected, hashes: [hash] });
      if (disposed) return;
      if (reply.snapshot_pending) onWarning();
      onAdded(reply.added > 0);
      onClose();
    } catch (_) {
      if (!disposed) writeError = true;
    } finally {
      if (!disposed) busy = false;
    }
  }
</script>

{#if loading}
  <p class="my-2 text-sm text-ink-60" role="status">{t("ui.loading")}</p>
{:else if loadError}
  <p class="my-2 text-sm text-ink" role="alert">{t("ui.album_load_failed")}</p>
  <Button variant="secondary" onclick={() => { retry++; }}>{t("ui.update_retry")}</Button>
{:else if !albums.length}
  <p class="my-2 text-sm text-ink-60">{t("ui.album_picker_empty")}</p>
{:else}
  <form class="mt-3 flex flex-wrap items-end justify-center gap-2" onsubmit={submit}>
    <label class="min-w-36 text-left text-sm text-ink-60">
      {t("ui.album_shared")}
      <select class="block min-h-11 w-full rounded-md border border-border-strong bg-paper px-3 text-ink focus-visible:ring-3 focus-visible:ring-ring" bind:value={selected} disabled={busy}>
        <option value="" disabled>{t("ui.album_choose")}</option>
        {#each albums as album (album.album_id)}
          <option value={album.album_id}>{album.name} — {albumOwnerText(album, devices)}</option>
        {/each}
      </select>
    </label>
    <Button type="submit" disabled={!selected || busy}>{t("ui.album_add")}</Button>
    <Button variant="secondary" onclick={onClose} disabled={busy}>{t("ui.album_picker_cancel")}</Button>
  </form>
{/if}
{#if !albums.length || loading || loadError}
  <Button variant="secondary" size="compact" onclick={onClose} disabled={busy}>{t("ui.album_picker_cancel")}</Button>
{/if}
{#if writeError}
  <p class="my-2 text-sm text-ink" role="alert">{t("ui.album_write_failed")}</p>
{/if}
