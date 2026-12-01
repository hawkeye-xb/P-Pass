import { displayName } from "./deviceDisplayName.js";
import { t } from "./i18n.js";

export function albumGroups(albums) {
  return {
    shared: albums.filter(({ kind }) => kind === "shared"),
    source: albums.filter(({ kind }) => kind === "source"),
  };
}

export function albumDeviceName(id, devices) {
  if (!id) return t("ui.album_this_computer");
  return displayName(devices.find((device) => device.node_id === id) ?? { node_id: id });
}

export function albumOwnerText(album, devices) {
  return t(album.kind === "source" ? "ui.album_source_device" : "ui.album_creator", {
    name: albumDeviceName(album.owner_device, devices),
  });
}

export function albumCardMeta(album, devices) {
  const count =
    typeof album.item_count === "number" && Number.isFinite(album.item_count)
      ? t("ui.album_count", { n: album.item_count })
      : null;
  const label =
    album.kind === "source"
      ? albumDeviceName(album.owner_device, devices)
      : t("ui.album_shared_label");
  return count ? `${count} · ${label}` : label;
}

export function albumDetailMeta(album, devices, loadedCount) {
  const n =
    typeof album.item_count === "number" && Number.isFinite(album.item_count)
      ? album.item_count
      : typeof loadedCount === "number" && Number.isFinite(loadedCount)
        ? loadedCount
        : null;
  const owner = albumOwnerText(album, devices);
  return n !== null ? `${t("ui.album_count", { n })} · ${owner}` : owner;
}

export function createAlbumBrowser({ call, onChange }) {
  let state = { albums: [], items: [], selected: null, next: null, loading: true, error: null };
  let epoch = 0;

  function update(patch) {
    state = { ...state, ...patch };
    onChange(state);
  }

  async function readItems(id, cursor, generation) {
    try {
      const page = await call("album.items", { album_id: id, cursor, limit: 60 });
      if (generation !== epoch) return;
      const items = cursor ? [...state.items, ...page.items] : page.items;
      update({ items, next: page.next ?? null, loading: false, error: null });
    } catch (error) {
      if (generation === epoch) update({ loading: false, error });
    }
  }

  async function refresh({ selectId = null } = {}) {
    const generation = ++epoch;
    update({ loading: true, error: null });
    try {
      const { albums } = await call("album.list");
      if (generation !== epoch) return;
      const targetId = selectId ?? state.selected?.album_id ?? null;
      const selected = targetId
        ? albums.find(({ album_id }) => album_id === targetId) ?? null
        : null;
      update({ albums, selected, items: [], next: null, loading: !!selected });
      if (selected) await readItems(selected.album_id, null, generation);
    } catch (error) {
      if (generation === epoch) update({ loading: false, error });
    }
  }

  function select(album) {
    const generation = ++epoch;
    update({ selected: album, items: [], next: null, loading: !!album, error: null });
    if (album) return readItems(album.album_id, null, generation);
  }

  function more() {
    if (!state.selected || !state.next || state.loading) return;
    const generation = ++epoch;
    update({ loading: true, error: null });
    return readItems(state.selected.album_id, state.next, generation);
  }

  return { refresh, select, more, dispose() { ++epoch; } };
}
