<script>
  import { untrack } from "svelte";
  import { Button } from "$lib/components/ui/button";
  import { Checkbox } from "$lib/components/ui/checkbox";
  import { Dialog } from "$lib/components/ui/dialog";
  import * as DropdownMenu from "$lib/components/ui/dropdown-menu";
  import { Input } from "$lib/components/ui/input";
  import ArrowLeftIcon from "@lucide/svelte/icons/arrow-left";
  import EllipsisIcon from "@lucide/svelte/icons/ellipsis";
  import ImagesIcon from "@lucide/svelte/icons/images";
  import PencilIcon from "@lucide/svelte/icons/pencil";
  import PlusIcon from "@lucide/svelte/icons/plus";
  import Trash2Icon from "@lucide/svelte/icons/trash-2";
  import XIcon from "@lucide/svelte/icons/x";
  import AlbumPhotoPickerDialog from "./AlbumPhotoPickerDialog.svelte";
  import PhotoThumb from "./PhotoThumb.svelte";
  import { formatVideoDuration } from "./mediaMeta.js";
  import {
    albumCardMeta,
    albumDetailMeta,
    albumGroups,
    createAlbumBrowser,
  } from "./photoAlbums.js";
  import { applyRangeSelection, pruneSelection, toggleSelection } from "./photoSelection.js";
  import { t } from "./i18n.js";

  let {
    call,
    devices,
    revision,
    serviceEpoch,
    photoName,
    suspended = false,
    onView,
    onAddToAlbum,
    onAdded,
    onRemoved,
    onWarning,
    confirmDelete,
  } = $props();

  let view = $state.raw({ albums: [], items: [], selected: null, next: null, loading: true, error: null });
  let edit = $state(null);
  let name = $state("");
  let busy = $state(false);
  let writeError = $state(false);
  let pickerOpen = $state(false);
  let selectMode = $state(false);
  let selectedHashes = $state(new Set());
  let selectAnchor = $state(null);
  let checkboxShift = false;

  const browser = createAlbumBrowser({
    call: (...args) => call(...args),
    onChange: (next) => {
      view = next;
    },
  });
  const groups = $derived(albumGroups(view.albums));
  const detailOrderedHashes = $derived(view.items.map((x) => x.asset.hash));
  const allSelected = $derived(
    detailOrderedHashes.length > 0 && selectedHashes.size === detailOrderedHashes.length,
  );

  $effect(() => {
    revision;
    untrack(() => browser.refresh());
    return browser.dispose;
  });

  $effect(() => {
    if (!view.selected) {
      selectMode = false;
      selectedHashes = new Set();
      selectAnchor = null;
      pickerOpen = false;
    }
  });

  $effect(() => {
    const hashes = detailOrderedHashes;
    if (selectedHashes.size > 0) {
      const pruned = pruneSelection(selectedHashes, hashes);
      if (pruned.size !== selectedHashes.size) selectedHashes = pruned;
    }
  });

  function select(album) {
    edit = null;
    writeError = false;
    pickerOpen = false;
    exitSelectMode();
    browser.select(album);
  }

  function enterSelectMode() {
    if (!view.items.length) return;
    selectMode = true;
    selectedHashes = new Set();
    selectAnchor = null;
  }

  function exitSelectMode() {
    selectMode = false;
    selectedHashes = new Set();
    selectAnchor = null;
  }

  function toggleItemSelect(hash, shiftKey = false) {
    selectMode = true;
    selectedHashes = shiftKey
      ? applyRangeSelection(selectedHashes, detailOrderedHashes, selectAnchor, hash)
      : toggleSelection(selectedHashes, hash);
    selectAnchor = hash;
  }

  function toggleSelectAll() {
    if (allSelected) {
      selectedHashes = new Set();
      selectAnchor = null;
    } else {
      selectedHashes = new Set(detailOrderedHashes);
      selectAnchor = detailOrderedHashes[detailOrderedHashes.length - 1] ?? null;
    }
  }

  function onTileClick(album, item, event) {
    if (selectMode) {
      toggleItemSelect(item.asset.hash, event.shiftKey);
      return;
    }
    onView(item.asset, album, view.items.map((x) => x.asset));
  }

  function onKeydown(event) {
    if (event.key !== "Escape" || event.defaultPrevented) return;
    if (suspended || edit || pickerOpen || !selectMode) return;
    event.preventDefault();
    exitSelectMode();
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

  function openPicker() {
    if (view.selected?.kind !== "shared") return;
    writeError = false;
    pickerOpen = true;
  }

  async function write(method, params, { confirm, onSuccess, refreshOpts } = {}) {
    if (busy) return;
    busy = true;
    writeError = false;
    let opts;
    try {
      if (confirm && !(await confirm())) return;
      const result = await call(method, params);
      if (result.snapshot_pending) onWarning();
      opts = onSuccess?.(result) ?? refreshOpts;
    } catch (_) {
      writeError = true;
      return;
    } finally {
      busy = false;
    }
    await browser.refresh(opts);
  }

  function save(event) {
    event.preventDefault();
    const normalized = name.trim();
    if (!edit || !normalized) return;
    const album_id = edit.album_id;
    return write(
      album_id ? "album.rename" : "album.create",
      {
        ...(album_id ? { album_id } : {}),
        name: normalized,
      },
      {
        onSuccess: (result) => {
          edit = null;
          // 新建公共相册后自动进入详情页，方便直接点击「+ 添加照片」选图。
          if (!album_id && result?.album?.album_id) {
            exitSelectMode();
            return { selectId: result.album.album_id };
          }
          return undefined;
        },
      },
    );
  }

  function removeAlbum(album) {
    return write(
      "album.delete",
      { album_id: album.album_id },
      {
        confirm: () => confirmDelete(album.name),
      },
    );
  }

  function removeSelectedItems(album) {
    const hashes = [...selectedHashes];
    if (!hashes.length) return;
    return write(
      "album.remove_items",
      { album_id: album.album_id, hashes },
      {
        onSuccess: (result) => {
          const removed = typeof result?.removed === "number" ? result.removed : hashes.length;
          exitSelectMode();
          onRemoved?.(removed);
        },
      },
    );
  }

  function handlePickerAdded(info) {
    onAdded?.(info);
    void browser.refresh();
  }
</script>

<svelte:window onkeydown={onKeydown} />

<div class="flex min-h-0 flex-1 flex-col gap-5">
  {#if view.selected}
    {@const album = view.selected}
    {#if selectMode}
      <header
        class="flex flex-wrap items-center justify-between gap-3 rounded-md bg-linen px-4 py-2.5"
        data-testid="album-selection-bar"
      >
        <div class="flex items-center gap-2.5">
          <Button
            variant="ghost"
            size="icon"
            class="size-9 min-h-9 min-w-9 rounded-full"
            aria-label={t("ui.photos_exit_select")}
            title={t("ui.photos_exit_select")}
            onclick={exitSelectMode}
            disabled={busy}
          >
            <XIcon class="size-4" aria-hidden="true" />
          </Button>
          <h2 class="m-0 text-[15px] font-semibold text-ink" data-testid="album-selected-count">
            {t("ui.album_add_selected_count", { n: selectedHashes.size })}
          </h2>
        </div>
        <div class="flex flex-none flex-wrap items-center gap-2">
          <Button
            variant="secondary"
            size="compact"
            onclick={toggleSelectAll}
            disabled={busy || !detailOrderedHashes.length}
          >
            {t(allSelected ? "ui.photos_deselect_all" : "ui.photos_select_all")}
          </Button>
          {#if album.kind === "shared"}
            <Button
              variant="danger"
              size="compact"
              onclick={() => removeSelectedItems(album)}
              disabled={busy || selectedHashes.size === 0}
            >
              {t("ui.album_remove_item")}
            </Button>
          {:else}
            <Button
              size="compact"
              onclick={() => onAddToAlbum?.([...selectedHashes], exitSelectMode)}
              disabled={busy || selectedHashes.size === 0}
            >
              {t("ui.album_add_action")}
            </Button>
          {/if}
        </div>
      </header>
    {:else}
      <header
        class="flex flex-wrap items-start justify-between gap-3 border-b border-divider pb-4"
        data-testid="album-detail-header"
      >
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
        <div class="flex flex-none flex-wrap items-center gap-2 pt-1">
          {#if album.kind === "shared"}
            <Button variant="primary" size="compact" onclick={openPicker}>
              <PlusIcon class="size-4" aria-hidden="true" />
              <span>{t("ui.album_add_photos")}</span>
            </Button>
          {/if}
          <Button
            variant="secondary"
            size="compact"
            onclick={enterSelectMode}
            disabled={busy || !view.items.length}
          >
            {t("ui.photos_select")}
          </Button>
          {#if album.kind === "shared"}
            <DropdownMenu.Root>
              <DropdownMenu.Trigger
                class="inline-flex size-10 cursor-pointer items-center justify-center rounded-md border-[1.5px] border-border-strong bg-transparent text-ink-60 transition-colors outline-none hover:bg-linen hover:text-ink focus-visible:ring-2 focus-visible:ring-ring disabled:pointer-events-none disabled:opacity-50 data-[state=open]:bg-linen"
                aria-label={t("ui.photo_more_actions")}
                title={t("ui.photo_more_actions")}
                disabled={busy}
                data-testid="album-detail-more"
              >
                <EllipsisIcon class="size-5" aria-hidden="true" />
              </DropdownMenu.Trigger>
              <DropdownMenu.Content
                align="end"
                sideOffset={6}
                portalProps={{ disabled: true }}
                class="z-50 w-auto min-w-[180px] rounded-md border border-border bg-paper p-1 text-ink shadow-lg"
              >
                <DropdownMenu.Item class="cursor-pointer py-2" onSelect={() => startEdit(album)}>
                  <PencilIcon class="size-4" aria-hidden="true" />
                  <span>{t("ui.rename")}</span>
                </DropdownMenu.Item>
                <DropdownMenu.Separator />
                <DropdownMenu.Item
                  variant="destructive"
                  class="cursor-pointer py-2"
                  onSelect={() => removeAlbum(album)}
                >
                  <Trash2Icon class="size-4" aria-hidden="true" />
                  <span>{t("ui.album_delete")}</span>
                </DropdownMenu.Item>
              </DropdownMenu.Content>
            </DropdownMenu.Root>
          {/if}
        </div>
      </header>
    {/if}
  {:else}
    <header class="flex flex-wrap items-center justify-between gap-3" data-testid="albums-header">
      <h2 class="m-0 font-serif text-[28px] font-normal leading-[1.3] text-ink">{t("ui.nav_albums")}</h2>
      <div class="flex flex-none items-center gap-2">
        <Button variant="primary" size="compact" onclick={() => startEdit(null)} disabled={busy || !!view.error}>
          <PlusIcon class="size-4" aria-hidden="true" />
          <span>{t("ui.album_new")}</span>
        </Button>
        <Button variant="secondary" size="compact" onclick={() => browser.refresh()} disabled={busy || view.loading}>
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
        <Button variant="secondary" size="compact" onclick={() => browser.refresh()}>{t("ui.update_retry")}</Button>
      </div>
    {:else if view.loading && !view.items.length && (view.selected || !view.albums.length)}
      <p class="m-0 py-4 text-sm text-ink-40" role="status">{t("ui.loading")}</p>
    {:else if view.selected}
      {@const album = view.selected}
      {#if !view.items.length}
        <div class="flex flex-col items-start gap-3 py-6">
          <p class="m-0 text-sm text-ink-40">{t("ui.album_items_empty")}</p>
          {#if album.kind === "shared"}
            <Button
              variant="secondary"
              size="compact"
              onclick={openPicker}
              data-testid="album-empty-add-photos"
            >
              <PlusIcon class="size-4" aria-hidden="true" />
              <span>{t("ui.album_add_photos")}</span>
            </Button>
          {/if}
        </div>
      {:else}
        <ul class="m-0 grid list-none grid-cols-[repeat(auto-fill,minmax(124px,1fr))] gap-[6px] p-0" data-testid="album-photo-wall">
          {#each view.items as item (item.asset.hash)}
            {@const duration = item.asset.media_type === "video" ? formatVideoDuration(item.asset.duration_ms) : null}
            {@const selected = selectedHashes.has(item.asset.hash)}
            <li class="group relative min-w-0">
              <button
                type="button"
                class="relative block aspect-square w-full overflow-hidden rounded-sm border-0 bg-border p-0 outline-none focus-visible:ring-2 focus-visible:ring-ring {selectMode ? 'cursor-pointer' : 'cursor-zoom-in'} {selected ? 'ring-2 ring-ink ring-offset-2' : 'hover:outline-2 hover:outline-offset-2 hover:outline-ink'}"
                aria-label={photoName(item.asset)}
                aria-pressed={selectMode ? selected : undefined}
                onclick={(e) => onTileClick(album, item, e)}
              >
                <PhotoThumb hash={item.asset.hash} thumbhash={item.asset.thumbhash} {serviceEpoch} />
                {#if item.asset.media_type === "video"}
                  <span
                    class="pointer-events-none absolute right-[5px] bottom-[5px] rounded-[4px] bg-black/65 px-[5px] py-[1px] font-mono text-[11px] leading-[1.3] text-white tabular-nums"
                    data-testid="video-duration-badge"
                  >{duration ?? "▶"}</span>
                {/if}
              </button>
              <div
                class="absolute top-1.5 left-1.5 z-10 flex size-7 items-center justify-center rounded-full bg-surface-dark/65 transition-opacity {selectMode || selected ? 'opacity-100' : 'opacity-0 group-hover:opacity-100 group-focus-within:opacity-100'}"
              >
                <Checkbox
                  checked={selected}
                  disabled={busy}
                  aria-label={`${t("ui.photos_select_item")} ${photoName(item.asset)}`}
                  class="size-4 border-paper/90 bg-transparent data-checked:border-paper data-checked:bg-paper data-checked:text-ink"
                  onclick={(e) => {
                    e.stopPropagation();
                    checkboxShift = e.shiftKey;
                  }}
                  onCheckedChange={() => {
                    const s = checkboxShift;
                    checkboxShift = false;
                    toggleItemSelect(item.asset.hash, s);
                  }}
                />
              </div>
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

<AlbumPhotoPickerDialog
  open={pickerOpen && view.selected?.kind === "shared"}
  album={view.selected?.kind === "shared" ? view.selected : null}
  existingHashes={detailOrderedHashes}
  {call}
  {serviceEpoch}
  {photoName}
  onClose={() => { pickerOpen = false; }}
  onAdded={handlePickerAdded}
  {onWarning}
/>
