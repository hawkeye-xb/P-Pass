//! 公共相册与来源相册控制面 RPC 处理（手机 QUIC `Router` 与桌面 `IpcServer` 共用）。
//!
//! 权限边界（方案 `docs/decisions/2026-11-30-013-m1-foundation.md` §2）：
//! - 调用者身份：`actor = Some(&node_id)` 为已配对手机 `Member`；`actor = None` 为桌面端
//!   `IpcClient::Shell`（拥有全部公共相册的兜底管理权，新建/加图记录为 `NULL`）。
//! - `Viewer` 的写拦截已在 `authz.rs` 入口挡下；`IpcClient::Daemon` 已在 `ipc.rs` 白名单挡下。
//! - 所有写操作都在 SQLite 单写者事务内校验 `kind == 'shared'` 及创建者/添加者归属，
//!   同事务推进 `albums_rev`，随后原子同步 `<library_root>/.ppf/albums.json` 并广播 `albums.changed`。

use std::path::Path;

use proto::{
    methods, AlbumAddItemsReply, AlbumAddItemsRequest, AlbumCreateReply, AlbumCreateRequest,
    AlbumDeleteReply, AlbumDeleteRequest, AlbumItemMeta, AlbumItemsQuery, AlbumItemsReply,
    AlbumListReply, AlbumRemoveItemsReply, AlbumRemoveItemsRequest, AlbumRenameReply,
    AlbumRenameRequest, AlbumSummary, Reason, Req, Resp, RespError,
};
use serde_json::json;
use storage::{AlbumOpError, AlbumWithCount, Db, StorageError};

use crate::events::{self, EventBus};
use crate::query::{asset_meta_with_extra, parse_hex_32};

/// 统一分发全部 `album.*` 方法。
pub async fn handle(
    db: &Db,
    library_root: &Path,
    events: Option<&EventBus>,
    actor: Option<&[u8]>,
    now_ms: i64,
    req: &Req,
) -> Resp {
    match req.method.as_str() {
        methods::ALBUM_LIST => handle_list(db, req).await,
        methods::ALBUM_ITEMS => handle_items(db, req).await,
        methods::ALBUM_CREATE => handle_create(db, library_root, events, actor, now_ms, req).await,
        methods::ALBUM_RENAME => handle_rename(db, library_root, events, actor, now_ms, req).await,
        methods::ALBUM_DELETE => handle_delete(db, library_root, events, actor, req).await,
        methods::ALBUM_ADD_ITEMS => {
            handle_add_items(db, library_root, events, actor, now_ms, req).await
        }
        methods::ALBUM_REMOVE_ITEMS => {
            handle_remove_items(db, library_root, events, actor, now_ms, req).await
        }
        _ => Resp::err(req.id.clone(), RespError::new(Reason::UnsupportedMethod)),
    }
}

async fn handle_list(db: &Db, req: &Req) -> Resp {
    match db.list_albums_with_counts().await {
        Ok((albums_rev, rows)) => {
            let reply = AlbumListReply {
                albums_rev,
                albums: rows.iter().map(album_summary).collect(),
            };
            ok_json(&req.id, &reply)
        }
        Err(e) => {
            tracing::warn!("album.list failed: {e}");
            internal(&req.id)
        }
    }
}

async fn handle_items(db: &Db, req: &Req) -> Resp {
    let Ok(q) = serde_json::from_value::<AlbumItemsQuery>(req.params.clone()) else {
        return bad_request(&req.id);
    };
    let album_id = q.album_id.trim();
    if album_id.is_empty() {
        return bad_request(&req.id);
    }

    let page = match db
        .album_items_page(album_id, q.cursor.as_deref(), q.limit)
        .await
    {
        Ok(Some(p)) => p,
        Ok(None) => return Resp::err(req.id.clone(), RespError::new(Reason::NotFound)),
        Err(StorageError::InvalidCursor) => return bad_request(&req.id),
        Err(e) => {
            tracing::warn!("album.items failed: {e}");
            return internal(&req.id);
        }
    };

    let hashes: Vec<Vec<u8>> = page.items.iter().map(|it| it.asset.hash.clone()).collect();
    let extras = match db.asset_meta_extras(&hashes).await {
        Ok(map) => map,
        Err(e) => {
            tracing::warn!("album.items meta extras failed: {e}");
            return internal(&req.id);
        }
    };

    let items = page
        .items
        .iter()
        .map(|entry| AlbumItemMeta {
            asset: asset_meta_with_extra(&entry.asset, extras.get(&entry.asset.hash)),
            added_by: entry.added_by.as_deref().map(hex_encode),
            added_at: entry.added_at,
        })
        .collect();

    let reply = AlbumItemsReply {
        album_id: album_id.to_string(),
        albums_rev: page.albums_rev,
        items,
        next: page.next_cursor,
    };
    ok_json(&req.id, &reply)
}

async fn handle_create(
    db: &Db,
    library_root: &Path,
    events: Option<&EventBus>,
    actor: Option<&[u8]>,
    now_ms: i64,
    req: &Req,
) -> Resp {
    let Ok(body) = serde_json::from_value::<AlbumCreateRequest>(req.params.clone()) else {
        return bad_request(&req.id);
    };
    let name = body.name.trim();
    if name.is_empty() {
        return bad_request(&req.id);
    }

    let (album, albums_rev) = match db.create_shared_album_with_rev(name, actor, now_ms).await {
        Ok(res) => res,
        Err(e) => {
            tracing::warn!("album.create failed: {e}");
            return internal(&req.id);
        }
    };

    if let Err(e) = sync_and_emit(db, library_root, events, albums_rev).await {
        tracing::warn!("album.create snapshot sync failed: {e}");
        return internal(&req.id);
    }

    let reply = AlbumCreateReply {
        album: album_summary(&AlbumWithCount {
            album,
            item_count: 0,
        }),
        albums_rev,
    };
    ok_json(&req.id, &reply)
}

async fn handle_rename(
    db: &Db,
    library_root: &Path,
    events: Option<&EventBus>,
    actor: Option<&[u8]>,
    now_ms: i64,
    req: &Req,
) -> Resp {
    let Ok(body) = serde_json::from_value::<AlbumRenameRequest>(req.params.clone()) else {
        return bad_request(&req.id);
    };
    let album_id = body.album_id.trim();
    let name = body.name.trim();
    if album_id.is_empty() || name.is_empty() {
        return bad_request(&req.id);
    }

    let (album_with_count, albums_rev) = match db
        .rename_shared_album_authorized(album_id, name, actor, now_ms)
        .await
    {
        Ok(Ok(res)) => res,
        Ok(Err(op_err)) => return map_op_err(&req.id, op_err),
        Err(e) => {
            tracing::warn!("album.rename failed: {e}");
            return internal(&req.id);
        }
    };

    if let Err(e) = sync_and_emit(db, library_root, events, albums_rev).await {
        tracing::warn!("album.rename snapshot sync failed: {e}");
        return internal(&req.id);
    }

    let reply = AlbumRenameReply {
        album: album_summary(&album_with_count),
        albums_rev,
    };
    ok_json(&req.id, &reply)
}

async fn handle_delete(
    db: &Db,
    library_root: &Path,
    events: Option<&EventBus>,
    actor: Option<&[u8]>,
    req: &Req,
) -> Resp {
    let Ok(body) = serde_json::from_value::<AlbumDeleteRequest>(req.params.clone()) else {
        return bad_request(&req.id);
    };
    let album_id = body.album_id.trim();
    if album_id.is_empty() {
        return bad_request(&req.id);
    }

    let albums_rev = match db.delete_shared_album_authorized(album_id, actor).await {
        Ok(Ok(rev)) => rev,
        Ok(Err(op_err)) => return map_op_err(&req.id, op_err),
        Err(e) => {
            tracing::warn!("album.delete failed: {e}");
            return internal(&req.id);
        }
    };

    if let Err(e) = sync_and_emit(db, library_root, events, albums_rev).await {
        tracing::warn!("album.delete snapshot sync failed: {e}");
        return internal(&req.id);
    }

    let reply = AlbumDeleteReply {
        deleted: true,
        albums_rev,
    };
    ok_json(&req.id, &reply)
}

async fn handle_add_items(
    db: &Db,
    library_root: &Path,
    events: Option<&EventBus>,
    actor: Option<&[u8]>,
    now_ms: i64,
    req: &Req,
) -> Resp {
    let Ok(body) = serde_json::from_value::<AlbumAddItemsRequest>(req.params.clone()) else {
        return bad_request(&req.id);
    };
    let album_id = body.album_id.trim();
    if album_id.is_empty() {
        return bad_request(&req.id);
    }
    let Some(hashes) = parse_hash_list(&body.hashes) else {
        return bad_request(&req.id);
    };

    let (added, albums_rev) = match db
        .add_shared_album_items_authorized(album_id, &hashes, actor, now_ms)
        .await
    {
        Ok(Ok(res)) => res,
        Ok(Err(op_err)) => return map_op_err(&req.id, op_err),
        Err(e) => {
            tracing::warn!("album.add_items failed: {e}");
            return internal(&req.id);
        }
    };

    if added > 0 {
        if let Err(e) = sync_and_emit(db, library_root, events, albums_rev).await {
            tracing::warn!("album.add_items snapshot sync failed: {e}");
            return internal(&req.id);
        }
    }

    let reply = AlbumAddItemsReply { added, albums_rev };
    ok_json(&req.id, &reply)
}

async fn handle_remove_items(
    db: &Db,
    library_root: &Path,
    events: Option<&EventBus>,
    actor: Option<&[u8]>,
    now_ms: i64,
    req: &Req,
) -> Resp {
    let Ok(body) = serde_json::from_value::<AlbumRemoveItemsRequest>(req.params.clone()) else {
        return bad_request(&req.id);
    };
    let album_id = body.album_id.trim();
    if album_id.is_empty() {
        return bad_request(&req.id);
    }
    let Some(hashes) = parse_hash_list(&body.hashes) else {
        return bad_request(&req.id);
    };

    let (removed, albums_rev) = match db
        .remove_shared_album_items_authorized(album_id, &hashes, actor, now_ms)
        .await
    {
        Ok(Ok(res)) => res,
        Ok(Err(op_err)) => return map_op_err(&req.id, op_err),
        Err(e) => {
            tracing::warn!("album.remove_items failed: {e}");
            return internal(&req.id);
        }
    };

    if removed > 0 {
        if let Err(e) = sync_and_emit(db, library_root, events, albums_rev).await {
            tracing::warn!("album.remove_items snapshot sync failed: {e}");
            return internal(&req.id);
        }
    }

    let reply = AlbumRemoveItemsReply {
        removed,
        albums_rev,
    };
    ok_json(&req.id, &reply)
}

async fn sync_and_emit(
    db: &Db,
    library_root: &Path,
    events: Option<&EventBus>,
    albums_rev: i64,
) -> core_index::Result<()> {
    core_index::sync_albums_snapshot(db, library_root).await?;
    if let Some(bus) = events {
        events::emit(
            bus,
            events::ALBUMS_CHANGED,
            json!({ "albums_rev": albums_rev }),
        );
    }
    Ok(())
}

fn parse_hash_list(raw: &[String]) -> Option<Vec<Vec<u8>>> {
    let mut out = Vec::with_capacity(raw.len());
    for h in raw {
        out.push(parse_hex_32(h)?.to_vec());
    }
    Some(out)
}

fn album_summary(row: &AlbumWithCount) -> AlbumSummary {
    AlbumSummary {
        album_id: row.album.album_id.clone(),
        kind: row.album.kind.as_str().to_string(),
        owner_device: row.album.owner_device.as_deref().map(hex_encode),
        source_key: row.album.source_key.clone(),
        name: row.album.name.clone(),
        cover_hash: row.album.cover_hash.as_deref().map(hex_encode),
        item_count: row.item_count,
        rev: row.album.rev,
        created_at: row.album.created_at,
        updated_at: row.album.updated_at,
    }
}

fn hex_encode(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn map_op_err(id: &str, err: AlbumOpError) -> Resp {
    let reason = match err {
        AlbumOpError::NotFound => Reason::NotFound,
        AlbumOpError::Forbidden => Reason::RoleForbidden,
    };
    Resp::err(id.to_string(), RespError::new(reason))
}

fn bad_request(id: &str) -> Resp {
    Resp::err(id.to_string(), RespError::new(Reason::BadRequest))
}

fn internal(id: &str) -> Resp {
    Resp::err(id.to_string(), RespError::new(Reason::Internal))
}

fn ok_json(id: &str, payload: &impl serde::Serialize) -> Resp {
    match serde_json::to_value(payload) {
        Ok(v) => Resp::ok(id.to_string(), v),
        Err(_) => internal(id),
    }
}
