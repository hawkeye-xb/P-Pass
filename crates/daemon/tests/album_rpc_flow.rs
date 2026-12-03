//! M1-3 (#2151) acceptance:
//! - `hello` negotiates `thumb.1440.v1` and `albums.v1` on wire v3.
//! - Public album `album.*` RPCs enforce the "creator ownership + desktop fallback"
//!   permission matrix across Viewer, Member A, Member B, Desktop Shell, and Daemon client.
//! - Every album write advances `albums_rev`, atomically syncs `<library_root>/.ppf/albums.json`,
//!   and broadcasts `albums.changed` to both Desktop IPC and QUIC `timeline.subscribe`.
//! - `album.delete` never deletes `asset` rows or physical files under `originals/`.
//! - `library_missing` and `relocating` modes reject `album.*` with `Reason::LibraryUnavailable`.
//! - `TimelineQuery` filters (`device_id`, `album_id`, `media_kind`) and `AssetMeta` extended
//!   fields (`duration_ms`, `thumbhash`, `source_count`, `pair_id`, `pair_role`) work end-to-end.

use std::sync::Arc;
use std::time::Duration;

use base64::Engine as _;
use daemon::ipc::{IpcClient, DAEMON_CLIENT_METHODS};
use daemon::subscriptions::SubscriptionRegistry;
use daemon::{DiagAgg, IpcServer, Pairing, QueryEngine, Router};
use interprocess::local_socket::tokio::prelude::*;
use interprocess::local_socket::GenericNamespaced;
use proto::{
    capabilities, methods, AlbumAddItemsReply, AlbumCreateReply, AlbumDeleteReply, AlbumItemsReply,
    AlbumListReply, AlbumRemoveItemsReply, AlbumRenameReply, AssetMeta, Hello, MotionClip, Reason,
    Req, Resp, ThumbData, ThumbGet, ThumbSize, TimelinePage, TimelineQuery, PROTO_VER,
};
use serde_json::{json, Value};
use storage::{
    Asset, AssetMotion, AssetPair, AssetSource, Db, PairKind, Pairing as PairingRow, Role,
};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use transport::{Blobs, IrohTransport, Transport, TransportConfig};

const ALPNS: &[&str] = &[transport::ALPN_CTRL, transport::ALPN_BLOBS];

fn hex32(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn next_socket_name(tag: &str) -> String {
    static NEXT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    format!("ppf-test-{}-2151-{tag}-{n}", std::process::id())
}

async fn endpoint() -> IrohTransport {
    IrohTransport::bind(TransportConfig::loopback(
        ALPNS.iter().map(|s| s.to_string()).collect(),
    ))
    .await
    .unwrap()
}

async fn pair_device(db: &Db, node: &[u8; 32], name: &str, role: Role) {
    db.accept_pairing(
        node,
        name,
        &PairingRow {
            id: format!("pair-{}", hex32(node)),
            node_id: node.to_vec(),
            role,
            paired_at: 1_700_000_000_000,
        },
    )
    .await
    .unwrap();
}

async fn quic_call(
    tp: &IrohTransport,
    daemon: transport::NodeId,
    method: &str,
    params: Value,
) -> Resp {
    let mut stream = tokio::time::timeout(
        Duration::from_secs(5),
        tp.connect(daemon, transport::ALPN_CTRL),
    )
    .await
    .unwrap_or_else(|_| panic!("quic connect timeout for {method}"))
    .unwrap();
    let req = Req {
        id: format!("req-{method}"),
        method: method.into(),
        params,
        ..Default::default()
    };
    stream
        .send_frame(&proto::codec::encode(&req).unwrap())
        .await
        .unwrap();
    stream.finish().unwrap();
    let frame = tokio::time::timeout(Duration::from_secs(5), stream.recv_frame())
        .await
        .unwrap_or_else(|_| panic!("quic recv timeout for {method}"))
        .unwrap()
        .expect("a response");
    proto::codec::decode::<Resp>(&frame).unwrap()
}

async fn connect_ipc(
    socket: &str,
    token: &str,
) -> (
    BufReader<tokio::io::ReadHalf<interprocess::local_socket::tokio::Stream>>,
    tokio::io::WriteHalf<interprocess::local_socket::tokio::Stream>,
) {
    let name = socket
        .to_string()
        .to_ns_name::<GenericNamespaced>()
        .unwrap();
    let stream = tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            match interprocess::local_socket::tokio::Stream::connect(name.clone()).await {
                Ok(s) => return s,
                Err(_) => tokio::time::sleep(Duration::from_millis(15)).await,
            }
        }
    })
    .await
    .expect("ipc socket bind");
    let (r, mut w) = tokio::io::split(stream);
    let r = BufReader::new(r);
    let auth = format!("{token}\n");
    w.write_all(auth.as_bytes()).await.unwrap();
    (r, w)
}

async fn ipc_call(
    r: &mut BufReader<tokio::io::ReadHalf<interprocess::local_socket::tokio::Stream>>,
    w: &mut tokio::io::WriteHalf<interprocess::local_socket::tokio::Stream>,
    method: &str,
    params: Value,
) -> Resp {
    let req = Req {
        id: format!("ipc-{method}"),
        method: method.into(),
        params,
        ..Default::default()
    };
    let line = serde_json::to_string(&req).unwrap() + "\n";
    w.write_all(line.as_bytes()).await.unwrap();
    let mut resp_line = String::new();
    tokio::time::timeout(Duration::from_secs(5), r.read_line(&mut resp_line))
        .await
        .unwrap_or_else(|_| panic!("ipc read timeout for {method}"))
        .unwrap();
    serde_json::from_str(&resp_line).unwrap()
}

struct FullHarness {
    _dir: tempfile::TempDir,
    library_root: std::path::PathBuf,
    db: Db,
    storage_tp: IrohTransport,
    storage_addr: transport::PeerAddr,
    ipc_socket: String,
    ipc_token: String,
    event_bus: daemon::events::EventBus,
    _tasks: Vec<tokio::task::JoinHandle<()>>,
}

async fn setup_full_harness() -> FullHarness {
    let dir = tempfile::tempdir().unwrap();
    let library_root = dir.path().join("library");
    std::fs::create_dir_all(library_root.join(".ppf")).unwrap();
    std::fs::create_dir_all(library_root.join("originals")).unwrap();
    let db = Db::open(&library_root.join(".ppf-index.sqlite"))
        .await
        .unwrap();
    let storage_tp = endpoint().await;
    let storage_addr = storage_tp.local_addr();
    let blobs = Arc::new(
        Blobs::open(&storage_tp, &dir.path().join("blobs"))
            .await
            .unwrap(),
    );
    let query = QueryEngine::new(db.clone(), blobs, &library_root);

    let (event_bus, _keep) = daemon::events::bus();
    let subs = SubscriptionRegistry::new();

    let router = Router::new(db.clone(), "test-desktop")
        .with_query(query.clone())
        .with_events(event_bus.clone())
        .with_subscriptions(subs.clone());
    let tp_for_serve = storage_tp.clone();
    let router_task = tokio::spawn(async move {
        let _ = router.serve(&tp_for_serve).await;
    });

    let (pairing, pending_rx) = Pairing::new(db.clone(), storage_tp.node_id(), None);
    let diag = DiagAgg::new(db.clone());
    let mut ipc = IpcServer::new(
        db.clone(),
        pairing,
        diag,
        dir.path().to_path_buf(),
        pending_rx,
        event_bus.clone(),
    );
    ipc.set_subscriptions(subs);
    let ipc = Arc::new(ipc);
    ipc.set_query(query);
    let ipc_socket = next_socket_name("main");
    let ipc_token_bytes = [0x42u8; 32];
    let ipc_token = hex32(&ipc_token_bytes);
    let ipc_for_serve = ipc.clone();
    let sock_for_serve = ipc_socket.clone();
    let ipc_task = tokio::spawn(async move {
        let _ = ipc_for_serve.serve(&sock_for_serve, ipc_token_bytes).await;
    });

    FullHarness {
        _dir: dir,
        library_root,
        db,
        storage_tp,
        storage_addr,
        ipc_socket,
        ipc_token,
        event_bus,
        _tasks: vec![router_task, ipc_task],
    }
}

async fn assert_published_revision(
    h: &FullHarness,
    previous: &mut i64,
    revision: i64,
    ipc: &mut (impl tokio::io::AsyncBufRead + Unpin),
    quic: &mut transport::BiStream,
) {
    assert_eq!(*previous + 1, revision, "one revision per committed write");
    *previous = revision;
    let disk = core_index::read_albums_snapshot(&h.library_root)
        .unwrap()
        .expect("committed snapshot");
    assert_eq!(disk.albums_rev, revision);
    assert_eq!(disk, h.db.export_albums_snapshot().await.unwrap());
    let expected =
        json!({"event": daemon::events::ALBUMS_CHANGED, "data": {"albums_rev": revision}});
    let mut line = String::new();
    assert!(
        tokio::time::timeout(Duration::from_secs(5), ipc.read_line(&mut line))
            .await
            .expect("IPC albums.changed timeout")
            .unwrap()
            > 0
    );
    assert_eq!(serde_json::from_str::<Value>(&line).unwrap(), expected);
    let frame = tokio::time::timeout(Duration::from_secs(5), quic.recv_frame())
        .await
        .expect("QUIC albums.changed timeout")
        .unwrap()
        .expect("event frame");
    assert_eq!(proto::codec::decode::<Value>(&frame).unwrap(), expected);
}

#[tokio::test(flavor = "multi_thread")]
async fn album_rpc_permission_matrix_snapshot_and_push_events() {
    let h = setup_full_harness().await;

    // 1. Pair Viewer, Member A, Member B.
    let viewer = endpoint().await;
    let member_a = endpoint().await;
    let member_b = endpoint().await;
    for tp in [&viewer, &member_a, &member_b] {
        tp.add_peer(h.storage_addr.clone());
    }
    pair_device(&h.db, &viewer.node_id().0, "Viewer Phone", Role::Viewer).await;
    pair_device(&h.db, &member_a.node_id().0, "Member A", Role::Member).await;
    pair_device(&h.db, &member_b.node_id().0, "Member B", Role::Member).await;

    // 2. Verify hello advertises proto_ver == 3 + thumb.1440.v1 + albums.v1.
    let hello_resp = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::HELLO,
        Value::Null,
    )
    .await;
    assert!(hello_resp.ok, "hello failed: {hello_resp:?}");
    let hello: Hello = serde_json::from_value(hello_resp.result.unwrap()).unwrap();
    assert_eq!(hello.proto_ver, PROTO_VER);
    assert!(
        hello
            .capabilities
            .iter()
            .any(|c| c == capabilities::THUMB_1440_V1),
        "missing thumb.1440.v1: {:?}",
        hello.capabilities
    );
    assert!(
        hello
            .capabilities
            .iter()
            .any(|c| c == capabilities::ALBUMS_V1),
        "missing albums.v1: {:?}",
        hello.capabilities
    );
    assert!(
        hello
            .capabilities
            .iter()
            .any(|c| c == capabilities::VIDEO_RANGE_V1),
        "missing video.range.v1: {:?}",
        hello.capabilities
    );
    assert!(
        hello
            .capabilities
            .iter()
            .any(|c| c == capabilities::LIVEPHOTO_V1),
        "missing livephoto.v1: {:?}",
        hello.capabilities
    );

    // 3. Seed two physical files + assets in library, plus one kind='source' album.
    let hash1 = [0x11u8; 32];
    let hash2 = [0x22u8; 32];
    let hash1_hex = hex32(&hash1);
    let hash2_hex = hex32(&hash2);
    let rel1 = "originals/p1.jpg";
    let rel2 = "originals/p2.jpg";
    std::fs::write(h.library_root.join(rel1), b"photo-one-bytes").unwrap();
    std::fs::write(h.library_root.join(rel2), b"photo-two-bytes").unwrap();

    for (hash, rel, taken_at) in [
        (hash1, rel1, 1_700_000_100_000i64),
        (hash2, rel2, 1_700_000_200_000i64),
    ] {
        h.db.insert_asset(&Asset {
            hash: hash.to_vec(),
            rel_path: rel.into(),
            media_type: "image/jpeg".into(),
            bytes: 15,
            taken_at: Some(taken_at),
            width: Some(1200),
            height: Some(800),
            src_device: member_a.node_id().0.to_vec(),
            added_at: taken_at,
            thumb_state: 0,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        })
        .await
        .unwrap();
    }

    // Create a kind='source' album via record_source_delivery.
    let source_changed =
        h.db.record_source_delivery(&AssetSource {
            hash: hash1.to_vec(),
            rel_path: rel1.into(),
            src_device: member_a.node_id().0.to_vec(),
            file_name: "p1.jpg".into(),
            source_kind: "library".into(),
            source_album: Some("Camera".into()),
            added_at: 1_700_000_100_000,
        })
        .await
        .unwrap();
    assert!(source_changed);
    let source_album_id =
        h.db.list_albums()
            .await
            .unwrap()
            .into_iter()
            .find(|a| a.kind == storage::AlbumKind::Source)
            .expect("source album")
            .album_id;

    // 4. Viewer may list/items, but EVERY album write returns RoleForbidden.
    let viewer_list = quic_call(
        &viewer,
        h.storage_tp.node_id(),
        methods::ALBUM_LIST,
        json!({}),
    )
    .await;
    assert!(
        viewer_list.ok,
        "viewer album.list must succeed: {viewer_list:?}"
    );
    let viewer_items = quic_call(
        &viewer,
        h.storage_tp.node_id(),
        methods::ALBUM_ITEMS,
        json!({ "album_id": source_album_id }),
    )
    .await;
    assert!(
        viewer_items.ok,
        "viewer album.items must succeed: {viewer_items:?}"
    );
    for (method, params) in [
        (methods::ALBUM_CREATE, json!({ "name": "Nope" })),
        (
            methods::ALBUM_RENAME,
            json!({ "album_id": source_album_id, "name": "Nope" }),
        ),
        (
            methods::ALBUM_DELETE,
            json!({ "album_id": source_album_id }),
        ),
        (
            methods::ALBUM_ADD_ITEMS,
            json!({ "album_id": source_album_id, "hashes": [hash1_hex] }),
        ),
        (
            methods::ALBUM_REMOVE_ITEMS,
            json!({ "album_id": source_album_id, "hashes": [hash1_hex] }),
        ),
    ] {
        let r = quic_call(&viewer, h.storage_tp.node_id(), method, params).await;
        assert!(!r.ok, "viewer must be denied {method}");
        assert_eq!(
            r.error.unwrap().reason(),
            &Reason::RoleForbidden,
            "{method}"
        );
    }

    // 5. Open a QUIC timeline.subscribe stream on Viewer and a broadcast receiver on EventBus.
    let mut sub_stream = viewer
        .connect(h.storage_tp.node_id(), transport::ALPN_CTRL)
        .await
        .unwrap();
    let sub_req = Req {
        id: "sub-1".into(),
        method: methods::TIMELINE_SUBSCRIBE.into(),
        params: json!({}),
        ..Default::default()
    };
    sub_stream
        .send_frame(&proto::codec::encode(&sub_req).unwrap())
        .await
        .unwrap();
    sub_stream.finish().unwrap();
    // Consume ack + initial timeline.invalidated push.
    let ack_frame = tokio::time::timeout(Duration::from_secs(5), sub_stream.recv_frame())
        .await
        .expect("subscribe ack timeout")
        .unwrap()
        .expect("ack frame");
    let ack: Resp = proto::codec::decode(&ack_frame).unwrap();
    assert!(ack.ok, "subscribe ack failed: {ack:?}");
    let init_frame = tokio::time::timeout(Duration::from_secs(5), sub_stream.recv_frame())
        .await
        .expect("subscribe initial push timeout")
        .unwrap()
        .expect("initial push frame");
    let init_ev: Value = proto::codec::decode(&init_frame).unwrap();
    assert_eq!(init_ev["event"], daemon::events::TIMELINE_INVALIDATED);
    let (mut events_r, mut events_w) = connect_ipc(&h.ipc_socket, &h.ipc_token).await;
    assert!(
        ipc_call(
            &mut events_r,
            &mut events_w,
            "events.subscribe",
            json!({"types": [daemon::events::ALBUMS_CHANGED]})
        )
        .await
        .ok
    );
    let mut previous_rev = h.db.albums_rev().await.unwrap();

    // 6. Member A creates a shared album and adds hash1.
    let create_resp = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::ALBUM_CREATE,
        json!({ "name": "Family Trip" }),
    )
    .await;
    assert!(create_resp.ok, "member A create failed: {create_resp:?}");
    let created: AlbumCreateReply = serde_json::from_value(create_resp.result.unwrap()).unwrap();
    let shared_id = created.album.album_id.clone();
    assert_eq!(created.album.kind, "shared");
    assert_eq!(
        created.album.owner_device.as_deref(),
        Some(hex32(&member_a.node_id().0).as_str())
    );
    assert_published_revision(
        &h,
        &mut previous_rev,
        created.albums_rev,
        &mut events_r,
        &mut sub_stream,
    )
    .await;

    let missing = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::ALBUM_ADD_ITEMS,
        json!({"album_id": shared_id, "hashes": [hash1_hex, "ff".repeat(32)]}),
    )
    .await;
    assert_eq!(missing.error.unwrap().reason(), &Reason::NotFound);
    assert_eq!(h.db.albums_rev().await.unwrap(), previous_rev);
    assert!(h.db.list_album_items(&shared_id).await.unwrap().is_empty());

    // Member A adds hash1.
    let add_a = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::ALBUM_ADD_ITEMS,
        json!({ "album_id": shared_id, "hashes": [hash1_hex] }),
    )
    .await;
    assert!(add_a.ok, "member A add failed: {add_a:?}");
    let add_a_reply: AlbumAddItemsReply = serde_json::from_value(add_a.result.unwrap()).unwrap();
    assert_eq!(add_a_reply.added, 1);
    assert_published_revision(
        &h,
        &mut previous_rev,
        add_a_reply.albums_rev,
        &mut events_r,
        &mut sub_stream,
    )
    .await;

    // 7. Member B can add hash2 to Member A's shared album, but cannot rename/delete
    //    the album or remove Member A's hash1 (including atomic rollback on mixed batch).
    let add_b = quic_call(
        &member_b,
        h.storage_tp.node_id(),
        methods::ALBUM_ADD_ITEMS,
        json!({ "album_id": shared_id, "hashes": [hash2_hex] }),
    )
    .await;
    assert!(add_b.ok, "member B add failed: {add_b:?}");
    assert_published_revision(
        &h,
        &mut previous_rev,
        add_b.result.unwrap()["albums_rev"].as_i64().unwrap(),
        &mut events_r,
        &mut sub_stream,
    )
    .await;

    let b_rename = quic_call(
        &member_b,
        h.storage_tp.node_id(),
        methods::ALBUM_RENAME,
        json!({ "album_id": shared_id, "name": "Hijacked" }),
    )
    .await;
    assert_eq!(b_rename.error.unwrap().reason(), &Reason::RoleForbidden);

    let b_delete = quic_call(
        &member_b,
        h.storage_tp.node_id(),
        methods::ALBUM_DELETE,
        json!({ "album_id": shared_id }),
    )
    .await;
    assert_eq!(b_delete.error.unwrap().reason(), &Reason::RoleForbidden);

    // Mixed remove [hash2 (added by B), hash1 (added by A)] must fail atomically — hash2 stays!
    let b_mixed_remove = quic_call(
        &member_b,
        h.storage_tp.node_id(),
        methods::ALBUM_REMOVE_ITEMS,
        json!({ "album_id": shared_id, "hashes": [hash2_hex, hash1_hex] }),
    )
    .await;
    assert_eq!(
        b_mixed_remove.error.unwrap().reason(),
        &Reason::RoleForbidden
    );
    assert_eq!(
        h.db.list_album_items(&shared_id).await.unwrap().len(),
        2,
        "mixed forbidden remove must roll back atomically"
    );

    // Member B can remove its own hash2.
    let b_remove_own = quic_call(
        &member_b,
        h.storage_tp.node_id(),
        methods::ALBUM_REMOVE_ITEMS,
        json!({ "album_id": shared_id, "hashes": [hash2_hex] }),
    )
    .await;
    assert!(
        b_remove_own.ok,
        "member B remove own failed: {b_remove_own:?}"
    );
    let b_removed: AlbumRemoveItemsReply =
        serde_json::from_value(b_remove_own.result.unwrap()).unwrap();
    assert_eq!(b_removed.removed, 1);
    assert_published_revision(
        &h,
        &mut previous_rev,
        b_removed.albums_rev,
        &mut events_r,
        &mut sub_stream,
    )
    .await;

    // Member B re-adds hash2 so we can test creator A removing B's item.
    let readded = quic_call(
        &member_b,
        h.storage_tp.node_id(),
        methods::ALBUM_ADD_ITEMS,
        json!({ "album_id": shared_id, "hashes": [hash2_hex] }),
    )
    .await;
    assert!(readded.ok, "{readded:?}");
    assert_published_revision(
        &h,
        &mut previous_rev,
        readded.result.unwrap()["albums_rev"].as_i64().unwrap(),
        &mut events_r,
        &mut sub_stream,
    )
    .await;

    // Member A (creator) can rename album and remove Member B's hash2.
    let a_rename = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::ALBUM_RENAME,
        json!({ "album_id": shared_id, "name": "Summer Trip" }),
    )
    .await;
    assert!(a_rename.ok, "creator rename failed: {a_rename:?}");
    let a_renamed: AlbumRenameReply = serde_json::from_value(a_rename.result.unwrap()).unwrap();
    assert_eq!(a_renamed.album.name, "Summer Trip");
    assert_published_revision(
        &h,
        &mut previous_rev,
        a_renamed.albums_rev,
        &mut events_r,
        &mut sub_stream,
    )
    .await;

    let a_remove_b = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::ALBUM_REMOVE_ITEMS,
        json!({ "album_id": shared_id, "hashes": [hash2_hex] }),
    )
    .await;
    assert!(
        a_remove_b.ok,
        "creator remove B's item failed: {a_remove_b:?}"
    );

    assert_published_revision(
        &h,
        &mut previous_rev,
        a_remove_b.result.unwrap()["albums_rev"].as_i64().unwrap(),
        &mut events_r,
        &mut sub_stream,
    )
    .await;

    // Writes against kind='source' album are forbidden for Member A too.
    for (method, params) in [
        (
            methods::ALBUM_RENAME,
            json!({ "album_id": source_album_id, "name": "Renamed Source" }),
        ),
        (
            methods::ALBUM_DELETE,
            json!({ "album_id": source_album_id }),
        ),
        (
            methods::ALBUM_ADD_ITEMS,
            json!({ "album_id": source_album_id, "hashes": [hash2_hex] }),
        ),
        (
            methods::ALBUM_REMOVE_ITEMS,
            json!({ "album_id": source_album_id, "hashes": [hash1_hex] }),
        ),
    ] {
        let r = quic_call(&member_a, h.storage_tp.node_id(), method, params).await;
        assert_eq!(
            r.error.unwrap().reason(),
            &Reason::RoleForbidden,
            "source album must reject {method}"
        );
    }

    // 8. Desktop IPC (IpcClient::Shell) has fallback admin power on Member A's shared album,
    //    still cannot mutate kind='source' albums, and creates albums with owner_device == None.
    let (mut ipc_r, mut ipc_w) = connect_ipc(&h.ipc_socket, &h.ipc_token).await;

    let shell_source_del = ipc_call(
        &mut ipc_r,
        &mut ipc_w,
        methods::ALBUM_DELETE,
        json!({ "album_id": source_album_id }),
    )
    .await;
    assert_eq!(
        shell_source_del.error.unwrap().reason(),
        &Reason::RoleForbidden
    );

    let shell_create = ipc_call(
        &mut ipc_r,
        &mut ipc_w,
        methods::ALBUM_CREATE,
        json!({ "name": "Desktop Curated" }),
    )
    .await;
    assert!(shell_create.ok, "shell create failed: {shell_create:?}");
    let shell_album: AlbumCreateReply =
        serde_json::from_value(shell_create.result.unwrap()).unwrap();
    assert_eq!(shell_album.album.owner_device, None);
    assert_published_revision(
        &h,
        &mut previous_rev,
        shell_album.albums_rev,
        &mut events_r,
        &mut sub_stream,
    )
    .await;
    let desktop_album_id = shell_album.album.album_id;

    // Desktop adds hash1; Member A cannot remove Desktop's hash1 nor rename/delete Desktop's album.
    let shell_added = ipc_call(
        &mut ipc_r,
        &mut ipc_w,
        methods::ALBUM_ADD_ITEMS,
        json!({ "album_id": desktop_album_id, "hashes": [hash1_hex] }),
    )
    .await;
    assert!(shell_added.ok, "{shell_added:?}");
    assert_published_revision(
        &h,
        &mut previous_rev,
        shell_added.result.unwrap()["albums_rev"].as_i64().unwrap(),
        &mut events_r,
        &mut sub_stream,
    )
    .await;
    assert_eq!(
        quic_call(
            &member_a,
            h.storage_tp.node_id(),
            methods::ALBUM_REMOVE_ITEMS,
            json!({ "album_id": desktop_album_id, "hashes": [hash1_hex] }),
        )
        .await
        .error
        .unwrap()
        .reason(),
        &Reason::RoleForbidden
    );
    assert_eq!(
        quic_call(
            &member_a,
            h.storage_tp.node_id(),
            methods::ALBUM_RENAME,
            json!({ "album_id": desktop_album_id, "name": "Steal" }),
        )
        .await
        .error
        .unwrap()
        .reason(),
        &Reason::RoleForbidden
    );

    // Desktop fallback: rename & delete Member A's shared album.
    let shell_rename_a = ipc_call(
        &mut ipc_r,
        &mut ipc_w,
        methods::ALBUM_RENAME,
        json!({ "album_id": shared_id, "name": "Desktop Renamed" }),
    )
    .await;
    assert!(
        shell_rename_a.ok,
        "shell fallback rename failed: {shell_rename_a:?}"
    );

    assert_published_revision(
        &h,
        &mut previous_rev,
        shell_rename_a.result.unwrap()["albums_rev"]
            .as_i64()
            .unwrap(),
        &mut events_r,
        &mut sub_stream,
    )
    .await;

    let shell_delete_a = ipc_call(
        &mut ipc_r,
        &mut ipc_w,
        methods::ALBUM_DELETE,
        json!({ "album_id": shared_id }),
    )
    .await;
    assert!(
        shell_delete_a.ok,
        "shell fallback delete failed: {shell_delete_a:?}"
    );
    let del_reply: AlbumDeleteReply =
        serde_json::from_value(shell_delete_a.result.unwrap()).unwrap();
    assert!(del_reply.deleted);
    assert_published_revision(
        &h,
        &mut previous_rev,
        del_reply.albums_rev,
        &mut events_r,
        &mut sub_stream,
    )
    .await;

    // Physical safety check: album & album_item gone, asset rows & originals/ untouched!
    assert!(h.db.get_album(&shared_id).await.unwrap().is_none());
    assert!(h.db.list_album_items(&shared_id).await.unwrap().is_empty());
    assert!(h.db.get_asset(&hash1).await.unwrap().is_some());
    assert!(h.db.get_asset(&hash2).await.unwrap().is_some());
    assert_eq!(
        std::fs::read(h.library_root.join(rel1)).unwrap(),
        b"photo-one-bytes"
    );
    assert_eq!(
        std::fs::read(h.library_root.join(rel2)).unwrap(),
        b"photo-two-bytes"
    );

    // 9. IpcClient::Daemon strictly remains restricted to DAEMON_CLIENT_METHODS.
    assert_eq!(
        DAEMON_CLIENT_METHODS,
        ["status", "daemon.step_down", "logs.export"]
    );
    for m in [
        methods::ALBUM_LIST,
        methods::ALBUM_ITEMS,
        methods::ALBUM_CREATE,
        methods::ALBUM_RENAME,
        methods::ALBUM_DELETE,
        methods::ALBUM_ADD_ITEMS,
        methods::ALBUM_REMOVE_ITEMS,
    ] {
        assert!(
            !IpcClient::Daemon.may_call(m),
            "daemon client must not call {m}"
        );
        assert!(IpcClient::Shell.may_call(m), "shell client may call {m}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn timeline_filters_asset_meta_hydration_and_s1440_thumb() {
    let h = setup_full_harness().await;
    let member_a = endpoint().await;
    let member_b = endpoint().await;
    member_a.add_peer(h.storage_addr.clone());
    member_b.add_peer(h.storage_addr.clone());
    pair_device(&h.db, &member_a.node_id().0, "Phone A", Role::Member).await;
    pair_device(&h.db, &member_b.node_id().0, "Phone B", Role::Member).await;

    let photo_hash = [0x31u8; 32];
    let video_hash = [0x32u8; 32];
    let other_photo_hash = [0x33u8; 32];
    let extra_companion_hash = [0x34u8; 32];
    let standalone_video_hash = [0x35u8; 32];
    let thumbhash_bytes = vec![1u8, 2, 3, 4, 5, 6];
    let thumbhash_b64 = base64::engine::general_purpose::STANDARD.encode(&thumbhash_bytes);

    // Primary Live Photo (from A, also delivered by B -> source_count == 2).
    h.db.insert_asset(&Asset {
        hash: photo_hash.to_vec(),
        rel_path: "originals/live.heic".into(),
        media_type: "image/heic".into(),
        bytes: 1000,
        taken_at: Some(1_700_001_000_000),
        width: Some(4032),
        height: Some(3024),
        src_device: member_a.node_id().0.to_vec(),
        added_at: 1_700_001_000_000,
        thumb_state: 1,
        duration_ms: None,
        thumbhash: Some(thumbhash_bytes.clone()),
        meta_state: 1,
    })
    .await
    .unwrap();
    for dev in [member_a.node_id().0, member_b.node_id().0] {
        h.db.record_source_delivery(&AssetSource {
            hash: photo_hash.to_vec(),
            rel_path: "originals/live.heic".into(),
            src_device: dev.to_vec(),
            file_name: "live.heic".into(),
            source_kind: "library".into(),
            source_album: None,
            added_at: 1_700_001_000_000,
        })
        .await
        .unwrap();
    }

    // Companion video (from A, duration_ms == 3200).
    h.db.insert_asset(&Asset {
        hash: video_hash.to_vec(),
        rel_path: "originals/live.mov".into(),
        media_type: "video/quicktime".into(),
        bytes: 2000,
        taken_at: Some(1_700_002_000_000),
        width: Some(1920),
        height: Some(1080),
        src_device: member_a.node_id().0.to_vec(),
        added_at: 1_700_002_000_000,
        thumb_state: 1,
        duration_ms: Some(3200),
        thumbhash: Some(thumbhash_bytes.clone()),
        meta_state: 1,
    })
    .await
    .unwrap();
    h.db.record_source_delivery(&AssetSource {
        hash: video_hash.to_vec(),
        rel_path: "originals/live.mov".into(),
        src_device: member_a.node_id().0.to_vec(),
        file_name: "live.mov".into(),
        source_kind: "library".into(),
        source_album: None,
        added_at: 1_700_002_000_000,
    })
    .await
    .unwrap();
    h.db.upsert_asset_pair(&AssetPair {
        pair_id: "pair-live-1".into(),
        pair_kind: PairKind::LivePhoto,
        primary_hash: photo_hash.to_vec(),
        companion_hash: video_hash.to_vec(),
        src_device: member_a.node_id().0.to_vec(),
        created_at: 1_700_002_000_000,
    })
    .await
    .unwrap();

    // Another photo from B only (unpaired, so it stays in main timeline grid).
    h.db.insert_asset(&Asset {
        hash: other_photo_hash.to_vec(),
        rel_path: "originals/b.jpg".into(),
        media_type: "image/jpeg".into(),
        bytes: 500,
        taken_at: Some(1_700_003_000_000),
        width: Some(800),
        height: Some(600),
        src_device: member_b.node_id().0.to_vec(),
        added_at: 1_700_003_000_000,
        thumb_state: 0,
        duration_ms: None,
        thumbhash: None,
        meta_state: 0,
    })
    .await
    .unwrap();

    // Extra companion MOV for deterministic pair ordering check ("a-later-pair" vs "pair-live-1").
    h.db.insert_asset(&Asset {
        hash: extra_companion_hash.to_vec(),
        rel_path: "originals/live-alt.mov".into(),
        media_type: "video/quicktime".into(),
        bytes: 1500,
        taken_at: Some(1_700_002_500_000),
        width: Some(1920),
        height: Some(1080),
        src_device: member_b.node_id().0.to_vec(),
        added_at: 1_700_002_500_000,
        thumb_state: 0,
        duration_ms: Some(1800),
        thumbhash: None,
        meta_state: 0,
    })
    .await
    .unwrap();

    h.db.upsert_asset_pair(&AssetPair {
        pair_id: "a-later-pair".into(),
        pair_kind: PairKind::LivePhoto,
        primary_hash: photo_hash.to_vec(),
        companion_hash: extra_companion_hash.to_vec(),
        src_device: member_b.node_id().0.to_vec(),
        created_at: 1_700_003_000_000,
    })
    .await
    .unwrap();

    // Standalone video (not paired -> visible in TIMELINE_PAGE media_kind="video").
    h.db.insert_asset(&Asset {
        hash: standalone_video_hash.to_vec(),
        rel_path: "originals/clip.mp4".into(),
        media_type: "video/mp4".into(),
        bytes: 4096,
        taken_at: Some(1_700_004_000_000),
        width: Some(1920),
        height: Some(1080),
        src_device: member_a.node_id().0.to_vec(),
        added_at: 1_700_004_000_000,
        thumb_state: 1,
        duration_ms: Some(4800),
        thumbhash: Some(thumbhash_bytes.clone()),
        meta_state: 1,
    })
    .await
    .unwrap();
    h.db.record_source_delivery(&AssetSource {
        hash: standalone_video_hash.to_vec(),
        rel_path: "originals/clip.mp4".into(),
        src_device: member_a.node_id().0.to_vec(),
        file_name: "clip.mp4".into(),
        source_kind: "library".into(),
        source_album: None,
        added_at: 1_700_004_000_000,
    })
    .await
    .unwrap();

    // Create a shared album containing only photo_hash.
    let create_resp = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::ALBUM_CREATE,
        json!({ "name": "Picks" }),
    )
    .await;
    let album_id = serde_json::from_value::<AlbumCreateReply>(create_resp.result.unwrap())
        .unwrap()
        .album
        .album_id;
    assert!(
        quic_call(
            &member_a,
            h.storage_tp.node_id(),
            methods::ALBUM_ADD_ITEMS,
            json!({ "album_id": album_id, "hashes": [hex32(&photo_hash)] }),
        )
        .await
        .ok
    );

    // Filter by media_kind = "video" (companion MOVs are collapsed; only standalone video appears).
    let video_page_resp = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::TIMELINE_PAGE,
        serde_json::to_value(TimelineQuery {
            media_kind: Some("video".into()),
            ..Default::default()
        })
        .unwrap(),
    )
    .await;
    assert!(video_page_resp.ok);
    let video_page: TimelinePage = serde_json::from_value(video_page_resp.result.unwrap()).unwrap();
    assert_eq!(video_page.items.len(), 1);
    let v = &video_page.items[0];
    assert_eq!(v.hash, hex32(&standalone_video_hash));
    assert_eq!(v.duration_ms, Some(4800));
    assert_eq!(v.thumbhash.as_deref(), Some(thumbhash_b64.as_str()));
    assert_eq!(v.source_count, Some(1));
    assert_eq!(v.pair_id, None);
    assert_eq!(v.pair_role, None);

    // Companion MOV still hydrates full pair/thumb metadata via ASSET_META directly.
    let comp_meta_resp = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::ASSET_META,
        json!({ "hash": hex32(&video_hash) }),
    )
    .await;
    assert!(comp_meta_resp.ok);
    let comp_meta: AssetMeta = serde_json::from_value(comp_meta_resp.result.unwrap()).unwrap();
    assert_eq!(comp_meta.duration_ms, Some(3200));
    assert_eq!(comp_meta.thumbhash.as_deref(), Some(thumbhash_b64.as_str()));
    assert_eq!(comp_meta.source_count, Some(1));
    assert_eq!(comp_meta.pair_id.as_deref(), Some("pair-live-1"));
    assert_eq!(comp_meta.pair_role.as_deref(), Some("companion"));

    // Filter by device_id = member_b (must include BOTH other_photo_hash and multi-source photo_hash!).
    let dev_b_resp = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::TIMELINE_PAGE,
        serde_json::to_value(TimelineQuery {
            device_id: Some(hex32(&member_b.node_id().0)),
            ..Default::default()
        })
        .unwrap(),
    )
    .await;
    assert!(dev_b_resp.ok);
    let dev_b_page: TimelinePage = serde_json::from_value(dev_b_resp.result.unwrap()).unwrap();
    let dev_b_hashes: Vec<&str> = dev_b_page.items.iter().map(|i| i.hash.as_str()).collect();
    assert_eq!(
        dev_b_hashes,
        vec![hex32(&other_photo_hash), hex32(&photo_hash)]
    );

    // Filter by album_id.
    let alb_page_resp = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::TIMELINE_PAGE,
        serde_json::to_value(TimelineQuery {
            album_id: Some(album_id.clone()),
            ..Default::default()
        })
        .unwrap(),
    )
    .await;
    assert!(alb_page_resp.ok);
    let alb_page: TimelinePage = serde_json::from_value(alb_page_resp.result.unwrap()).unwrap();
    assert_eq!(alb_page.items.len(), 1);
    let p = &alb_page.items[0];
    assert_eq!(p.hash, hex32(&photo_hash));
    assert_eq!(p.source_count, Some(2));
    assert_eq!(p.pair_id.as_deref(), Some("pair-live-1"));
    assert_eq!(p.pair_role.as_deref(), Some("primary"));
    assert_eq!(p.thumbhash.as_deref(), Some(thumbhash_b64.as_str()));

    // asset.meta and album.items hydrate the exact same extended fields.
    let meta_resp = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::ASSET_META,
        json!({ "hash": hex32(&photo_hash) }),
    )
    .await;
    assert!(meta_resp.ok);
    let meta: AssetMeta = serde_json::from_value(meta_resp.result.unwrap()).unwrap();
    assert_eq!(meta.source_count, Some(2));
    assert_eq!(meta.pair_id.as_deref(), Some("pair-live-1"));
    assert_eq!(meta.pair_role.as_deref(), Some("primary"));

    let items_resp = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::ALBUM_ITEMS,
        json!({ "album_id": album_id }),
    )
    .await;
    assert!(items_resp.ok);
    let items_reply: AlbumItemsReply = serde_json::from_value(items_resp.result.unwrap()).unwrap();
    assert_eq!(items_reply.items.len(), 1);
    assert_eq!(items_reply.items[0].asset, meta);
    assert_eq!(
        items_reply.items[0].added_by.as_deref(),
        Some(hex32(&member_a.node_id().0).as_str())
    );

    h.db.delete_asset(&photo_hash).await.unwrap();
    let renamed = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::ALBUM_RENAME,
        json!({"album_id": album_id, "name": "Visible picks"}),
    )
    .await;
    let renamed: AlbumRenameReply = serde_json::from_value(renamed.result.unwrap()).unwrap();
    assert_eq!(renamed.album.cover_hash, None);
    assert_eq!(renamed.album.item_count, 0);
    assert_eq!(h.db.list_album_items(&album_id).await.unwrap().len(), 1);

    // Invalid timeline filters return BadRequest.
    let bad_kind = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::TIMELINE_PAGE,
        serde_json::to_value(TimelineQuery {
            media_kind: Some("audio".into()),
            ..Default::default()
        })
        .unwrap(),
    )
    .await;
    assert_eq!(bad_kind.error.unwrap().reason(), &Reason::BadRequest);

    let bad_dev = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::TIMELINE_PAGE,
        serde_json::to_value(TimelineQuery {
            device_id: Some("not-hex".into()),
            ..Default::default()
        })
        .unwrap(),
    )
    .await;
    assert_eq!(bad_dev.error.unwrap().reason(), &Reason::BadRequest);

    // album.list reflects item_count == 1 for Picks.
    let list_resp = quic_call(
        &member_a,
        h.storage_tp.node_id(),
        methods::ALBUM_LIST,
        json!({}),
    )
    .await;
    assert!(list_resp.ok);
    let list: AlbumListReply = serde_json::from_value(list_resp.result.unwrap()).unwrap();
    let picks = list.albums.iter().find(|a| a.album_id == album_id).unwrap();
    assert_eq!(picks.item_count, 0);
    assert_eq!(picks.cover_hash, None);

    let paths = media_codec::thumb_paths(&h.library_root.join(".ppf/thumbs"), &photo_hash);
    std::fs::create_dir_all(paths.t1440.parent().unwrap()).unwrap();
    let jpeg = |width| {
        let mut bytes = Vec::new();
        let image = image::RgbImage::new(width, 8);
        image::codecs::jpeg::JpegEncoder::new(&mut bytes)
            .encode_image(&image)
            .unwrap();
        bytes
    };
    let preview = jpeg(8);
    let full = jpeg(16);
    std::fs::write(&paths.t1024, &preview).unwrap();
    std::fs::write(&paths.t1440, &full).unwrap();
    // S1440 reads the new preview; legacy clients still get their cached S1024.
    for (size, expected) in [(ThumbSize::S1440, &full), (ThumbSize::S1024, &preview)] {
        let response = quic_call(
            &member_a,
            h.storage_tp.node_id(),
            methods::THUMB_GET,
            serde_json::to_value(ThumbGet {
                hash: hex32(&photo_hash),
                size,
            })
            .unwrap(),
        )
        .await;
        let thumb: ThumbData = serde_json::from_value(response.result.unwrap()).unwrap();
        assert!(!thumb.placeholder);
        assert_eq!(
            &base64::engine::general_purpose::STANDARD
                .decode(thumb.jpeg_base64)
                .unwrap(),
            expected
        );
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn committed_write_reports_pending_snapshot_and_noop_repairs_it() {
    let h = setup_full_harness().await;
    let (mut reader, mut writer) = connect_ipc(&h.ipc_socket, &h.ipc_token).await;
    let path = h.library_root.join(core_index::ALBUMS_SNAPSHOT_REL);
    std::fs::create_dir(&path).unwrap();
    let mut events = h.event_bus.subscribe();
    let created = ipc_call(
        &mut reader,
        &mut writer,
        methods::ALBUM_CREATE,
        json!({"name":"Trip"}),
    )
    .await;
    assert!(
        created.ok,
        "a committed create must not be reported as failed: {created:?}"
    );
    let created = created.result.unwrap();
    assert_eq!(created["snapshot_pending"], true);
    assert_eq!(h.db.count_albums().await.unwrap(), 1);
    assert!(events.try_recv().is_err(), "snapshot not yet published");
    std::fs::remove_dir(&path).unwrap();
    let noop = ipc_call(
        &mut reader,
        &mut writer,
        methods::ALBUM_ADD_ITEMS,
        json!({"album_id": created["album"]["album_id"], "hashes": []}),
    )
    .await
    .result
    .unwrap();
    assert_eq!(noop["added"], 0);
    assert_eq!(noop["albums_rev"], created["albums_rev"]);
    assert!(noop.get("snapshot_pending").is_none());
    assert_eq!(
        core_index::read_albums_snapshot(&h.library_root)
            .unwrap()
            .unwrap()
            .albums_rev,
        created["albums_rev"].as_i64().unwrap()
    );
    let event = events.try_recv().expect("repaired revision announced");
    assert_eq!(event["data"]["albums_rev"], created["albums_rev"]);
}

/// M2.5 (#2264 / #2265) 回归：
/// - `timeline.page`、`asset.meta`、`album.items` 全链路水合 `motion_clip`：
///   iPhone Live Photo (`offset == 0`, `blob_hash == companion`)、
///   Android Motion Photo (`offset > 0`, `blob_hash == primary`)、
///   普通静图与非 `ftyp` 假 `LIVE` 图为 `None`；
/// - `asset_pair.companion_hash` 同时从 `timeline.page`、`album.items` 与 `album.list` 计数/封面中折叠隐藏。
#[tokio::test(flavor = "multi_thread")]
async fn motion_clip_projection_and_companion_folding_across_timeline_asset_and_albums() {
    let h = setup_full_harness().await;
    let member = endpoint().await;
    member.add_peer(h.storage_addr.clone());
    pair_device(&h.db, &member.node_id().0, "Member Phone", Role::Member).await;

    let live_primary = [0xA1u8; 32];
    let live_companion = [0xA2u8; 32];
    let android_motion = [0xB1u8; 32];
    let fake_live_still = [0xC1u8; 32];

    for (hash, rel, media_type, bytes, taken_at) in [
        (
            live_primary,
            "originals/IMG_LIVE.HEIC",
            "image/heic",
            400_000i64,
            1_700_000_400_000i64,
        ),
        (
            live_companion,
            "originals/IMG_LIVE.MOV",
            "video/quicktime",
            1_800_000i64,
            1_700_000_400_000i64,
        ),
        (
            android_motion,
            "originals/PXL_MOTION.jpg",
            "image/jpeg",
            684_382i64,
            1_700_000_300_000i64,
        ),
        (
            fake_live_still,
            "originals/PXL_FAKE_TRUNCATED.jpg",
            "image/jpeg",
            12_634i64,
            1_700_000_200_000i64,
        ),
    ] {
        h.db.insert_asset(&Asset {
            hash: hash.to_vec(),
            rel_path: rel.into(),
            media_type: media_type.into(),
            bytes,
            taken_at: Some(taken_at),
            width: Some(1280),
            height: Some(960),
            src_device: member.node_id().0.to_vec(),
            added_at: taken_at,
            thumb_state: 0,
            duration_ms: None,
            thumbhash: None,
            meta_state: 0,
        })
        .await
        .unwrap();
    }

    // iPhone Live Photo pair: primary HEIC + companion MOV.
    h.db.upsert_asset_pair(&AssetPair {
        pair_id: "live-pair-01".into(),
        pair_kind: PairKind::LivePhoto,
        primary_hash: live_primary.to_vec(),
        companion_hash: live_companion.to_vec(),
        src_device: member.node_id().0.to_vec(),
        created_at: 1_700_000_400_000,
    })
    .await
    .unwrap();

    // Android Motion Photo single-file offset metadata (fake_live_still intentionally stays None).
    h.db.set_asset_motion(
        &android_motion,
        Some(&AssetMotion {
            offset: 8_524,
            bytes: 675_858,
            kind: PairKind::MotionPhoto,
        }),
    )
    .await
    .unwrap();

    // Put ALL four assets (including companion MOV) into a shared album to verify companion folding in albums too.
    let (mut ipc_r, mut ipc_w) = connect_ipc(&h.ipc_socket, &h.ipc_token).await;
    let created: AlbumCreateReply = serde_json::from_value(
        ipc_call(
            &mut ipc_r,
            &mut ipc_w,
            methods::ALBUM_CREATE,
            json!({"name": "Motion Album"}),
        )
        .await
        .result
        .unwrap(),
    )
    .unwrap();
    let album_id = created.album.album_id;
    let added = ipc_call(
        &mut ipc_r,
        &mut ipc_w,
        methods::ALBUM_ADD_ITEMS,
        json!({
            "album_id": album_id,
            "hashes": [
                hex32(&live_companion),
                hex32(&live_primary),
                hex32(&android_motion),
                hex32(&fake_live_still),
            ],
        }),
    )
    .await;
    assert!(added.ok, "album.add_items failed: {added:?}");

    let expected_live_clip = MotionClip {
        blob_hash: hex32(&live_companion),
        offset: 0,
        length: 1_800_000,
        kind: "live_photo".into(),
    };
    let expected_android_clip = MotionClip {
        blob_hash: hex32(&android_motion),
        offset: 8_524,
        length: 675_858,
        kind: "motion_photo".into(),
    };

    // 1. timeline.page over QUIC: companion MOV folded out; Live + Android Motion carry motion_clip; fake still has None.
    let page_resp = quic_call(
        &member,
        h.storage_tp.node_id(),
        methods::TIMELINE_PAGE,
        serde_json::to_value(TimelineQuery {
            cursor: None,
            limit: 20,
            device_id: None,
            album_id: None,
            media_kind: None,
        })
        .unwrap(),
    )
    .await;
    assert!(page_resp.ok, "timeline.page failed: {page_resp:?}");
    let page: TimelinePage = serde_json::from_value(page_resp.result.unwrap()).unwrap();
    let hashes: Vec<&str> = page.items.iter().map(|i| i.hash.as_str()).collect();
    assert_eq!(
        hashes.len(),
        3,
        "companion MOV must be folded out: {hashes:?}"
    );
    assert!(
        !hashes.contains(&hex32(&live_companion).as_str()),
        "companion MOV leaked into timeline.page"
    );
    let item_by_hash = |target: &[u8; 32]| -> &AssetMeta {
        let want = hex32(target);
        page.items
            .iter()
            .find(|i| i.hash == want)
            .unwrap_or_else(|| panic!("missing {want} in timeline.page"))
    };
    assert_eq!(
        item_by_hash(&live_primary).motion_clip.as_ref(),
        Some(&expected_live_clip)
    );
    assert_eq!(
        item_by_hash(&android_motion).motion_clip.as_ref(),
        Some(&expected_android_clip)
    );
    assert_eq!(item_by_hash(&fake_live_still).motion_clip, None);

    // 2. asset.meta over QUIC and IPC: returns identical motion_clip hydration.
    for (target, expected) in [
        (&live_primary, Some(expected_live_clip.clone())),
        (&android_motion, Some(expected_android_clip.clone())),
        (&fake_live_still, None),
    ] {
        let meta_resp = quic_call(
            &member,
            h.storage_tp.node_id(),
            methods::ASSET_META,
            json!({ "hash": hex32(target) }),
        )
        .await;
        assert!(meta_resp.ok, "asset.meta failed: {meta_resp:?}");
        let meta: AssetMeta = serde_json::from_value(meta_resp.result.unwrap()).unwrap();
        assert_eq!(meta.motion_clip, expected);
    }

    // 3. album.list + album.items over QUIC: companion MOV folded from count, cover, and page; motion_clip hydrated.
    let list_resp = quic_call(
        &member,
        h.storage_tp.node_id(),
        methods::ALBUM_LIST,
        json!({}),
    )
    .await;
    let list: AlbumListReply = serde_json::from_value(list_resp.result.unwrap()).unwrap();
    let album_summary = list
        .albums
        .iter()
        .find(|a| a.album_id == album_id)
        .expect("album present in album.list");
    assert_eq!(
        album_summary.item_count, 3,
        "album.list item_count must exclude folded companion MOV"
    );
    assert_ne!(
        album_summary.cover_hash.as_deref(),
        Some(hex32(&live_companion).as_str()),
        "album cover must never resolve to a folded companion MOV"
    );

    let items_resp = quic_call(
        &member,
        h.storage_tp.node_id(),
        methods::ALBUM_ITEMS,
        json!({ "album_id": album_id, "limit": 20 }),
    )
    .await;
    assert!(items_resp.ok, "album.items failed: {items_resp:?}");
    let album_page: AlbumItemsReply = serde_json::from_value(items_resp.result.unwrap()).unwrap();
    assert_eq!(
        album_page.items.len(),
        3,
        "companion MOV must be folded out of album.items"
    );
    assert!(
        album_page
            .items
            .iter()
            .all(|it| it.asset.hash != hex32(&live_companion)),
        "companion MOV leaked into album.items"
    );
    let album_live = album_page
        .items
        .iter()
        .find(|it| it.asset.hash == hex32(&live_primary))
        .unwrap();
    let album_android = album_page
        .items
        .iter()
        .find(|it| it.asset.hash == hex32(&android_motion))
        .unwrap();
    let album_fake = album_page
        .items
        .iter()
        .find(|it| it.asset.hash == hex32(&fake_live_still))
        .unwrap();
    assert_eq!(
        album_live.asset.motion_clip.as_ref(),
        Some(&expected_live_clip)
    );
    assert_eq!(
        album_android.asset.motion_clip.as_ref(),
        Some(&expected_android_clip)
    );
    assert_eq!(album_fake.asset.motion_clip, None);
}
