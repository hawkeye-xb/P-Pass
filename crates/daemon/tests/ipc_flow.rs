//! T-034 acceptance: IPC round-trips over a real local socket (token
//! gate, status, device management, pairing confirmation) and the
//! logs.export zip carries no real user paths.

mod common;

use common::PairingExt;
use std::sync::Arc;

use daemon::{DiagAgg, IpcServer, Pairing};
use interprocess::local_socket::tokio::prelude::*;
use interprocess::local_socket::GenericNamespaced;
use storage::{Db, Role};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

/// 造一台已配对设备：档案 + 配对记录（#1117：配对记录 id 即线上 pairing_id）。
async fn pair_dev(
    db: &Db,
    node: &[u8; 32],
    name: &str,
    role: Role,
    paired_at: i64,
    last_seen: Option<i64>,
) {
    db.accept_pairing(
        node,
        name,
        &storage::Pairing {
            id: format!("pairing-{:02x}", node[0]),
            node_id: node.to_vec(),
            role,
            paired_at,
        },
    )
    .await
    .unwrap();
    if let Some(t) = last_seen {
        db.touch_last_seen(node, t).await.unwrap();
    }
}

struct IpcClient {
    lines: tokio::io::Lines<BufReader<interprocess::local_socket::tokio::RecvHalf>>,
    tx: interprocess::local_socket::tokio::SendHalf,
}

impl IpcClient {
    async fn connect(socket: &str, token: &str) -> IpcClient {
        let name = socket.to_ns_name::<GenericNamespaced>().unwrap();
        let conn = interprocess::local_socket::tokio::Stream::connect(name)
            .await
            .unwrap();
        let (rx, mut tx) = conn.split();
        tx.write_all(format!("{token}\n").as_bytes()).await.unwrap();
        IpcClient {
            lines: BufReader::new(rx).lines(),
            tx,
        }
    }

    async fn call(&mut self, method: &str, params: serde_json::Value) -> proto::Resp {
        let req = proto::Req {
            id: method.into(),
            method: method.into(),
            params,
            ..Default::default()
        };
        let mut line = serde_json::to_string(&req).unwrap();
        line.push('\n');
        self.tx.write_all(line.as_bytes()).await.unwrap();
        let resp_line = self.lines.next_line().await.unwrap().expect("a response");
        serde_json::from_str(&resp_line).unwrap()
    }

    /// IPC-02: events.subscribe——握手应答后连接转为事件流。
    async fn subscribe(&mut self, types: Option<Vec<&str>>) -> proto::Resp {
        let params = match types {
            Some(t) => serde_json::json!({ "types": t }),
            None => serde_json::json!({}),
        };
        self.call("events.subscribe", params).await
    }

    /// 读一条事件帧 `{"event":"...","data":{...}}`。
    async fn next_event(&mut self) -> serde_json::Value {
        let line = self
            .lines
            .next_line()
            .await
            .unwrap()
            .expect("an event line");
        serde_json::from_str(&line).unwrap()
    }

    /// 显式退订——连接应被服务端关闭（再读返回 None）。
    async fn unsubscribe(&mut self) {
        let req = proto::Req {
            id: "events.unsubscribe".into(),
            method: "events.unsubscribe".into(),
            params: serde_json::json!({}),
            ..Default::default()
        };
        let mut line = serde_json::to_string(&req).unwrap();
        line.push('\n');
        self.tx.write_all(line.as_bytes()).await.unwrap();
    }
}

/// Unique socket name per test (namespaced sockets are machine-global).
fn socket_name(tag: &str) -> String {
    format!("ppf-test-{}-{}", std::process::id(), tag)
}

async fn start(dir: &std::path::Path, tag: &str) -> (Db, Pairing, String, String) {
    start_with_clock(dir, tag, None).await
}

async fn start_with_clock(
    dir: &std::path::Path,
    tag: &str,
    clock: Option<i64>,
) -> (Db, Pairing, String, String) {
    let db = Db::open_in_memory().await.unwrap();
    let (event_bus, _probe) = daemon::events::bus();
    let (pairing, pending_rx) = Pairing::new(db.clone(), transport::NodeId([0xCC; 32]), None);
    let pairing = pairing.with_events(event_bus.clone());
    let diag = DiagAgg::new(db.clone());
    let ipc = IpcServer::new(
        db.clone(),
        pairing.clone(),
        diag,
        dir.to_path_buf(),
        pending_rx,
        event_bus,
    );
    let ipc = Arc::new(match clock {
        Some(fixed) => ipc.with_clock(move || fixed),
        None => ipc,
    });
    let socket = socket_name(tag);
    let token = [0x5A; 32];
    let token_hex: String = token.iter().map(|b| format!("{b:02x}")).collect();
    tokio::spawn({
        let ipc = Arc::clone(&ipc);
        let socket = socket.clone();
        async move {
            let _ = ipc.serve(&socket, token).await;
        }
    });
    // Wait for the socket to accept connections. serve() writes the
    // token file BEFORE binding the socket (ipc.rs), so waiting on the
    // file alone can race the bind — a fast connect then hits ENOENT
    // under parallel load. Poll the connect itself; an empty probe
    // connection is a no-op for the server (read EOF → drop).
    let name = socket.clone().to_ns_name::<GenericNamespaced>().unwrap();
    let mut bound = false;
    for _ in 0..200 {
        if interprocess::local_socket::tokio::Stream::connect(name.clone())
            .await
            .is_ok()
        {
            bound = true;
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    assert!(bound, "socket {socket} never became connectable");
    let _ = ipc;
    (db, pairing, socket, token_hex)
}

#[tokio::test(flavor = "multi_thread")]
async fn status_devices_and_revoke_roundtrip() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "roundtrip").await;
    pair_dev(&db, &[0xAA; 32], "妈妈的手机", Role::Member, 1, None).await;

    let mut c = IpcClient::connect(&socket, &token).await;

    let resp = c.call("status", serde_json::Value::Null).await;
    assert!(resp.ok);
    let status = resp.result.unwrap();
    assert_eq!(status["devices"], 1);
    assert_eq!(status["state"], "ONLINE_DIRECT");

    let resp = c.call("devices.list", serde_json::Value::Null).await;
    let devices = resp.result.unwrap();
    assert_eq!(devices["devices"][0]["name"], "妈妈的手机");

    // #2079：已配对设备禁止直接调 `device.revoke`（必须先走 `device.disconnect`）。
    let resp = c
        .call(
            "device.revoke",
            serde_json::json!({ "node_id": "aa".repeat(32) }),
        )
        .await;
    assert!(!resp.ok, "已配对设备直接调 device.revoke 必须被拒");
    assert_eq!(
        resp.error.as_ref().map(|e| e.reason()),
        Some(&proto::Reason::BadRequest)
    );
    assert!(
        db.get_device(&[0xAA; 32])
            .await
            .unwrap()
            .unwrap()
            .pairing
            .is_some(),
        "被拒后配对记录必须完好保留"
    );

    let resp = c
        .call(
            "device.disconnect",
            serde_json::json!({ "node_id": "aa".repeat(32) }),
        )
        .await;
    assert_eq!(resp.result.unwrap()["disconnected"], true);
    let gone = db.get_device(&[0xAA; 32]).await.unwrap().unwrap();
    assert!(gone.pairing.is_none(), "配对记录必须已物理删除");
    assert_eq!(
        gone.profile.departed_by,
        Some(storage::DepartedBy::OwnerDisconnect)
    );
    // AUDIT-04 card decision #4: revoking authorization is a user decision
    // and must land in audit_decision, referencing the disconnected device.
    let decisions = db.list_decisions(10).await.unwrap();
    let revoke_decision = decisions
        .iter()
        .find(|d| d.entry.decision_kind == "revoke_authorization")
        .expect("device.disconnect must write an audit_decision row");
    assert_eq!(
        revoke_decision.entry.causal_object_ref.as_deref(),
        Some("aa".repeat(32).as_str())
    );

    // 断开后留在「已断开」分组，此时才能再调 `device.revoke` 移出主列表。
    let resp = c.call("devices.list", serde_json::Value::Null).await;
    let listed = resp.result.unwrap();
    assert_eq!(listed["devices"][0]["removal"], "disconnected");
    assert_eq!(listed["devices"][0]["paired"], false);

    let resp = c
        .call(
            "device.revoke",
            serde_json::json!({ "node_id": "aa".repeat(32) }),
        )
        .await;
    assert_eq!(resp.result.unwrap()["revoked"], true);
    let removed = db.get_device(&[0xAA; 32]).await.unwrap().unwrap();
    assert_eq!(
        removed.profile.departed_by,
        Some(storage::DepartedBy::Owner)
    );
    let resp = c.call("devices.list", serde_json::Value::Null).await;
    assert!(resp.result.unwrap()["devices"]
        .as_array()
        .unwrap()
        .is_empty());
}

/// #1055 / #2079: 业主断开 / 移除设备时 `departed_at` 与审计时间取注入的时钟。
#[tokio::test(flavor = "multi_thread")]
async fn device_revoke_stamps_time_from_the_injected_clock() {
    const FAKE_NOW: i64 = 1_999_000_000_000;
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) =
        start_with_clock(dir.path(), "revclock", Some(FAKE_NOW)).await;
    pair_dev(&db, &[0xAB; 32], "手机", Role::Member, 1, None).await;
    let mut c = IpcClient::connect(&socket, &token).await;
    let resp = c
        .call(
            "device.disconnect",
            serde_json::json!({ "node_id": "ab".repeat(32) }),
        )
        .await;
    assert_eq!(resp.result.unwrap()["disconnected"], true);
    let d = db.get_device(&[0xAB; 32]).await.unwrap().unwrap();
    assert_eq!(d.profile.departed_at, Some(FAKE_NOW));
    let decisions = db.list_decisions(10).await.unwrap();
    let dec = decisions
        .iter()
        .find(|d| d.entry.decision_kind == "revoke_authorization")
        .unwrap();
    assert_eq!(dec.entry.occurred_at, FAKE_NOW);

    let resp = c
        .call(
            "device.revoke",
            serde_json::json!({ "node_id": "ab".repeat(32) }),
        )
        .await;
    assert_eq!(resp.result.unwrap()["revoked"], true);
    let d2 = db.get_device(&[0xAB; 32]).await.unwrap().unwrap();
    assert_eq!(d2.profile.departed_by, Some(storage::DepartedBy::Owner));
    assert_eq!(d2.profile.departed_at, Some(FAKE_NOW));
}

// ── NAME-01: device.rename（ID 与显示名分离，decisions ②）──────────

#[tokio::test(flavor = "multi_thread")]
async fn device_rename_updates_list_and_appends_audit() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "rename").await;
    pair_dev(&db, &[0xBB; 32], "默认名字", Role::Member, 1, None).await;

    let mut c = IpcClient::connect(&socket, &token).await;

    // 改名成功：返回旧名/新名，devices.list 出新名，ID 不变。
    let resp = c
        .call(
            "device.rename",
            serde_json::json!({ "node_id": "bb".repeat(32), "name": "爸爸的手机" }),
        )
        .await;
    assert!(resp.ok, "rename should succeed: {resp:?}");
    let r = resp.result.unwrap();
    assert_eq!(r["renamed"], true);
    assert_eq!(r["old_name"], "默认名字");
    assert_eq!(r["name"], "爸爸的手机");

    let resp = c.call("devices.list", serde_json::Value::Null).await;
    let devices = resp.result.unwrap();
    assert_eq!(devices["devices"][0]["name"], "爸爸的手机");
    assert_eq!(devices["devices"][0]["node_id"], "bb".repeat(32));

    // 审计有记录（device.renamed 旧名→新名+node_id）。
    let resp = c.call("audit.list", serde_json::Value::Null).await;
    let audits = resp.result.unwrap();
    let renamed: Vec<_> = audits["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|a| a["kind"] == "device.renamed")
        .collect();
    assert_eq!(renamed.len(), 1, "audit 必须有 device.renamed 记录");
    let payload = &renamed[0]["payload"];
    assert_eq!(payload["oldName"], "默认名字");
    assert_eq!(payload["newName"], "爸爸的手机");
    assert_eq!(payload["nodeId"], "bb".repeat(32));

    // 反证：audit 断言删掉必红——改名没审计 = 本测试第一个 assert 挂。
    //（验收要求显式反证；此处通过上面 renamed.len()==1 锁死。）
}

#[tokio::test(flavor = "multi_thread")]
async fn device_rename_rejects_bad_input_and_unknown_device() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "rename-bad").await;
    pair_dev(&db, &[0xCC; 32], "A", Role::Member, 1, None).await;

    let mut c = IpcClient::connect(&socket, &token).await;

    // 空名 = 非法请求。
    let resp = c
        .call(
            "device.rename",
            serde_json::json!({ "node_id": "cc".repeat(32), "name": "   " }),
        )
        .await;
    assert!(!resp.ok, "blank name must be rejected");

    // 名称上限 `MAX_DEVICE_NAME_CHARS` = 64 个**字符**（不是字节）：64 个汉字（192 字节）
    // 通过，65 个被拒，被拒后名字不变。首尾空白先 trim 再数。
    // 反证：把判据改成数字节 → 64 个汉字那条红；`>` 改 `>=` → 恰好 64 那条红；去掉上限 → 65 那条红。
    let too_long = "长".repeat(65);
    let resp = c
        .call(
            "device.rename",
            serde_json::json!({ "node_id": "cc".repeat(32), "name": too_long }),
        )
        .await;
    assert!(!resp.ok, "65 个字符必须被拒");
    assert_eq!(
        resp.error.as_ref().unwrap().reason(),
        &proto::Reason::BadRequest
    );
    let resp = c.call("devices.list", serde_json::Value::Null).await;
    assert_eq!(
        resp.result.unwrap()["devices"][0]["name"],
        "A",
        "被拒的改名不许改动现有名字"
    );
    let at_limit = format!("  {}  ", "长".repeat(64));
    let resp = c
        .call(
            "device.rename",
            serde_json::json!({ "node_id": "cc".repeat(32), "name": at_limit }),
        )
        .await;
    assert!(resp.ok, "恰好 64 个字符（trim 后）应通过: {resp:?}");
    assert_eq!(resp.result.unwrap()["name"], "长".repeat(64));

    // 缺 node_id / 缺 name = 非法请求。
    let resp = c
        .call("device.rename", serde_json::json!({ "name": "X" }))
        .await;
    assert!(!resp.ok);
    let resp = c
        .call(
            "device.rename",
            serde_json::json!({ "node_id": "cc".repeat(32) }),
        )
        .await;
    assert!(!resp.ok);

    // 未知设备 = NOT_FOUND 语义。
    let resp = c
        .call(
            "device.rename",
            serde_json::json!({ "node_id": "ee".repeat(32), "name": "幽灵" }),
        )
        .await;
    assert!(!resp.ok, "unknown device must fail");
    assert_eq!(
        resp.error.as_ref().unwrap().code(),
        "NOT_FOUND",
        "unknown device must be NOT_FOUND",
    );
}

// ── T-090: data-plane extensions (status / activity.list / connection) ──

/// Seed helper: one asset from `src` added at `added_at` (unix ms).
fn seeded_asset(src: u8, hash_byte: u8, added_at: i64) -> storage::Asset {
    storage::Asset {
        hash: {
            let mut h = vec![0u8; 32];
            h[0] = src;
            h[1] = hash_byte;
            h
        },
        rel_path: format!("originals/{src:02x}/{hash_byte:02x}.jpg"),
        media_type: "image/jpeg".into(),
        bytes: 1000,
        taken_at: Some(added_at),
        width: None,
        height: None,
        src_device: vec![src; 32],
        added_at,
        thumb_state: 1,
        duration_ms: None,
        thumbhash: None,
        meta_state: 0,
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn status_reports_photo_count_and_disk_watermarks() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "t090status").await;
    for n in 0..3u8 {
        db.insert_asset(&seeded_asset(0xA1, n, 1_700_000_000_000 + i64::from(n)))
            .await
            .unwrap();
    }

    let mut c = IpcClient::connect(&socket, &token).await;
    let resp = c.call("status", serde_json::Value::Null).await;
    assert!(resp.ok);
    let status = resp.result.unwrap();

    // 三个新字段在场；photo_count == 种子数。
    assert_eq!(status["photo_count"], 3, "photo_count must equal seeds");
    let free = status["disk_free_bytes"].as_u64().expect(
        "disk_free_bytes present and numeric (DAE-05: unix statvfs / Windows GetDiskFreeSpaceExW)",
    );
    let total = status["disk_total_bytes"].as_u64().expect(
        "disk_total_bytes present and numeric (DAE-05: unix statvfs / Windows GetDiskFreeSpaceExW)",
    );
    assert!(total > 0, "library volume has a size");
    assert!(free <= total, "free space cannot exceed the volume size");
}

#[tokio::test(flavor = "multi_thread")]
async fn activity_list_aggregates_backup_batches() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "t090activity").await;
    pair_dev(&db, &[0xA1; 32], "妈妈的手机", Role::Member, 1, None).await;

    let t0 = 1_700_000_000_000i64;
    let min = 60_000i64;
    // Device A1: burst of 3 (1 min apart) + burst of 2 after a 30-min
    // silence → two batches. Device B2: single asset → one batch.
    for (n, at) in [(1, t0), (2, t0 + min), (3, t0 + 2 * min)] {
        db.insert_asset(&seeded_asset(0xA1, n, at)).await.unwrap();
    }
    for (n, at) in [(4, t0 + 32 * min), (5, t0 + 33 * min)] {
        db.insert_asset(&seeded_asset(0xA1, n, at)).await.unwrap();
    }
    db.insert_asset(&seeded_asset(0xB2, 6, t0 + min))
        .await
        .unwrap();

    let mut c = IpcClient::connect(&socket, &token).await;
    let resp = c.call("activity.list", serde_json::Value::Null).await;
    assert!(resp.ok, "{resp:?}");
    let batches = resp.result.unwrap()["batches"].clone();
    let batches = batches.as_array().expect("batches array");

    // 10 分钟窗聚合：正确批次数 = 3（A1 两批 + B2 一批），倒序。
    assert_eq!(batches.len(), 3, "expected 3 aggregated batches");
    assert_eq!(batches[0]["node_id"], "a1".repeat(32));
    assert_eq!(batches[0]["at"], t0 + 33 * min);
    assert_eq!(batches[0]["asset_count"], 2);
    assert_eq!(batches[0]["name"], "妈妈的手机");
    assert_eq!(batches[1]["node_id"], "a1".repeat(32));
    assert_eq!(batches[1]["at"], t0 + 2 * min);
    assert_eq!(batches[1]["asset_count"], 3);
    assert_eq!(batches[2]["node_id"], "b2".repeat(32));
    assert_eq!(batches[2]["asset_count"], 1);
    assert_eq!(
        batches[2]["name"],
        serde_json::Value::Null,
        "非名册设备名为 null"
    );

    // limit param truncates from the newest end.
    let resp = c
        .call("activity.list", serde_json::json!({ "limit": 1 }))
        .await;
    let top = resp.result.unwrap()["batches"].clone();
    assert_eq!(top.as_array().unwrap().len(), 1);
    assert_eq!(top[0]["at"], t0 + 33 * min);
}

#[tokio::test(flavor = "multi_thread")]
async fn devices_list_reports_connection_unknown_without_transport() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "t090conn").await;
    pair_dev(
        &db,
        &[0xAB; 32],
        "test-device",
        Role::Member,
        1,
        Some(now()),
    )
    .await;

    let mut c = IpcClient::connect(&socket, &token).await;
    let resp = c.call("devices.list", serde_json::Value::Null).await;
    let devices = resp.result.unwrap();
    // No transport injected (this harness) → the honest answer is
    // "unknown" — never "direct"/"offline" guessed from last_seen.
    assert_eq!(devices["devices"][0]["connection"], "unknown");
}

#[tokio::test(flavor = "multi_thread")]
async fn wrong_token_is_dropped_silently() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, _token) = start(dir.path(), "badtoken").await;

    let name = socket.to_ns_name::<GenericNamespaced>().unwrap();
    let conn = interprocess::local_socket::tokio::Stream::connect(name)
        .await
        .unwrap();
    let (rx, mut tx) = conn.split();
    tx.write_all(b"not-the-token\n").await.unwrap();
    tx.write_all(b"{\"id\":\"x\",\"method\":\"status\"}\n")
        .await
        .unwrap();
    let mut lines = BufReader::new(rx).lines();
    // The server hangs up without answering.
    let got = tokio::time::timeout(std::time::Duration::from_secs(2), lines.next_line())
        .await
        .expect("connection must be closed, not hang");
    assert!(
        matches!(got, Ok(None) | Err(_)),
        "no answer for a bad token"
    );
    // And the attempt is on the diagnostic record.
    let events = db.list_diag(10).await.unwrap();
    assert!(events.iter().any(|e| e.kind == "ipc.bad_token"));
}

#[tokio::test(flavor = "multi_thread")]
async fn pairing_start_and_confirm_over_ipc() {
    let dir = tempfile::tempdir().unwrap();
    let (db, pairing, socket, token) = start(dir.path(), "pairing").await;
    let mut c = IpcClient::connect(&socket, &token).await;

    let before = now();
    let resp = c.call("pairing.start", serde_json::Value::Null).await;
    let result = resp.result.unwrap();
    let qr = result["qr"].as_str().unwrap().to_string();
    assert!(qr.starts_with("ppf://pair?node="));
    // #1264: the window learns when this code dies from the daemon, not from a copy of the TTL.
    let expires_at = result["expires_at_ms"].as_i64().expect("expires_at_ms");
    assert!((before + daemon::TOKEN_TTL_MS..=now() + daemon::TOKEN_TTL_MS).contains(&expires_at));

    // A device knocks (directly through the engine — the network leg is
    // T-031's tests). The request parks in the IPC pending queue.
    let pairing_token = qr.rsplit("&t=").next().unwrap().to_string();
    let handle = {
        let pairing = pairing.clone();
        tokio::spawn(async move {
            pairing
                .submit_and_wait(
                    transport::NodeId([0xDD; 32]),
                    &proto::PairRequest {
                        token: pairing_token,
                        device_name: "IPC 测试机".into(),
                        role: "member".into(),
                        ..Default::default()
                    },
                    now(),
                )
                .await
        })
    };
    // Wait until it shows up in status.
    for _ in 0..100 {
        let resp = c.call("status", serde_json::Value::Null).await;
        if resp.result.unwrap()["pending_pairs"] == 1 {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }

    let resp = c
        .call(
            "pairing.confirm",
            serde_json::json!({ "device_name": "IPC 测试机", "accept": true, "code": "246810" }),
        )
        .await;
    assert!(resp.ok, "{resp:?}");
    assert!(handle.await.unwrap().is_ok(), "device side sees acceptance");
    let device = db.get_device(&[0xDD; 32]).await.unwrap().expect("row");
    assert_eq!(device.profile.name, "IPC 测试机");
}

#[tokio::test(flavor = "multi_thread")]
async fn pairing_pending_lists_all_waiting_then_confirm_by_name() {
    // UX-08: 多台同时扫码 → pairing.pending 全量列出，逐行按名确认——
    // 不弹挤牙膏式顺序弹窗。三台入队 → 列表三行 → 按名确认中间那台 →
    // 剩两台 → 全清后列表空、status.pending_pairs = 0。
    let dir = tempfile::tempdir().unwrap();
    let (db, pairing, socket, token) = start(dir.path(), "pending").await;
    let mut c = IpcClient::connect(&socket, &token).await;

    let resp = c.call("pairing.start", serde_json::Value::Null).await;
    let qr = resp.result.unwrap()["qr"].as_str().unwrap().to_string();
    assert!(qr.starts_with("ppf://pair?node="));

    // 三台设备先后敲门——每台一枚独立一次性 token。#1118：刷新二维码（`start`）会作废
    // 之前所有令牌，所以每台都是「start → 提交」，等它入队后再放下一台；三行照样并存。
    let pairing = pairing.clone();
    let names = ["设备A", "设备B", "设备C"];
    for (i, name) in names.iter().enumerate() {
        let qr = pairing.start([0x11 + i as u8; 12], now());
        let token = qr.rsplit("&t=").next().unwrap().to_string();
        let pairing = pairing.clone();
        let name = name.to_string();
        tokio::spawn(async move {
            pairing
                .submit_and_wait(
                    transport::NodeId([0xE0 + i as u8; 32]),
                    &proto::PairRequest {
                        token,
                        device_name: name,
                        role: "member".into(),
                        ..Default::default()
                    },
                    now(),
                )
                .await
        });
        for _ in 0..200 {
            let resp = c.call("status", serde_json::Value::Null).await;
            if resp.result.unwrap()["pending_pairs"] == i as u64 + 1 {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    }

    // 轮询直到三台都在 pending 列表里（一屏三行）。
    // pending 项是对象（`IpcServer::pending_summary`；DEV-01 的 hint_match 已删）。
    let mut list: Vec<String> = Vec::new();
    for _ in 0..200 {
        let resp = c.call("pairing.pending", serde_json::Value::Null).await;
        let arr = resp.result.unwrap()["pending"].as_array().unwrap().clone();
        list = arr
            .iter()
            .map(|v| {
                v["name"]
                    .as_str()
                    .unwrap_or_else(|| v.as_str().unwrap())
                    .to_string()
            })
            .collect();
        if list.len() == 3 {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    assert_eq!(list.len(), 3, "pending 必须全量列出三台: {list:?}");

    // 按名确认中间那台 → 列表剩两台（其余不受影响）。
    let resp = c
        .call(
            "pairing.confirm",
            serde_json::json!({ "device_name": "设备B", "accept": true, "code": "246810" }),
        )
        .await;
    assert!(resp.ok, "{resp:?}");
    let decided = resp.result.unwrap();
    assert_eq!(decided["device"], "设备B");
    // #1118：按名定位也等那台手机的密钥确认（手机一侧在后台轮询、finish、`pair.confirm`），
    // 业主当场看到「已加入」，不是「验证中」。
    assert_eq!(decided["decided"], true, "{decided}");
    assert!(
        decided.get("verifying").is_none(),
        "按名确认也要等到结果: {decided}"
    );
    let resp = c.call("pairing.pending", serde_json::Value::Null).await;
    let mut list: Vec<String> = resp.result.unwrap()["pending"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| {
            v["name"]
                .as_str()
                .unwrap_or_else(|| v.as_str().unwrap())
                .to_string()
        })
        .collect();
    // 并发入队顺序不保证——排序后断言集合等价。
    list.sort();
    assert_eq!(list, vec!["设备A".to_string(), "设备C".to_string()]);

    // 剩下两台按名拒绝 → 全清 → 列表空 + status.pending_pairs = 0。
    for name in ["设备A", "设备C"] {
        let resp = c
            .call(
                "pairing.confirm",
                serde_json::json!({ "device_name": name, "accept": false }),
            )
            .await;
        assert!(resp.ok, "{resp:?}");
    }
    let resp = c.call("pairing.pending", serde_json::Value::Null).await;
    assert_eq!(
        resp.result.unwrap()["pending"].as_array().unwrap().len(),
        0,
        "全清后列表必须为空（无残留状态）"
    );
    let resp = c.call("status", serde_json::Value::Null).await;
    assert_eq!(resp.result.unwrap()["pending_pairs"], 0);
    // B 已被允许——设备表里有它（上面的确认已等到手机验证通过）。
    let device = db.get_device(&[0xE1; 32]).await.unwrap().expect("row");
    assert_eq!(device.profile.name, "设备B");
}

#[tokio::test(flavor = "multi_thread")]
async fn logs_export_zip_leaks_no_username() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "logs").await;
    // #1056 Windows 真机：原来只读 `HOME`，Windows 上它是空的，于是造出一条
    // `/home/testuser/...` 的 Unix 形状路径——脱敏基准是真实家目录，这条路径
    // 不在它下面，断言 `<DATA>` 必红。按平台变量取真实家目录（与
    // `platform::adapter().home_dir()` 同一来源）。
    let home = std::env::var("USERPROFILE")
        .or_else(|_| std::env::var("HOME"))
        .unwrap_or_else(|_| "/home/testuser".into());

    // A diag event that embeds a real user path — the classic leak.
    db.append_diag(&storage::DiagEvent {
        ts: 1,
        kind: "ingest.error".into(),
        detail: Some(format!("file {home}/Pictures/secret.jpg: denied")),
    })
    .await
    .unwrap();
    // DESK-10 补漏：diag 的 detail 是同一个洞的另一半——它也只过
    // 家目录替换，嵌在里面的全长 NodeId 会原样进包。
    db.append_diag(&storage::DiagEvent {
        ts: 2,
        kind: "backup.commit".into(),
        detail: Some(format!(
            "rel_path originals/{}/2026/08/a.jpg",
            "d7".repeat(32)
        )),
    })
    .await
    .unwrap();

    let mut c = IpcClient::connect(&socket, &token).await;
    let resp = c.call("logs.export", serde_json::Value::Null).await;
    assert!(resp.ok, "{resp:?}");
    let all_text = export_entries(&resp).into_values().collect::<String>();
    assert!(
        !all_text.contains(&home),
        "the export must not contain the real home path"
    );
    assert!(
        all_text.contains("<DATA>/Pictures/<file>.jpg"),
        "the path must be present but sanitised: {all_text}"
    );
    assert!(
        !all_text.contains(&"d7".repeat(32)),
        "diag detail 里的全长 NodeId 也不许进包: {all_text}"
    );
    assert!(
        all_text.contains("d7d7d7d7…<masked>"),
        "长 hex 应掩到前 8 位: {all_text}"
    );
}

/// DESK-10: 导出包里必须有 audit.json（审计事件——配对/吊销/外部删除
/// 都在这条流里）。桌面壳把 daemon 这三份 JSON 原样搬进它本地组装的
/// bundle，少一份就等于支持案子里少一段时间线。actor 只出前缀。
#[tokio::test(flavor = "multi_thread")]
async fn logs_export_zip_carries_audit_events() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "logs-audit").await;
    db.append_audit(&storage::AuditEntry::local(
        42,
        Some(vec![0xAB; 32]),
        "device.revoked",
        None,
        // DESK-10 真机验收暴露的漏：库的布局是
        // `originals/<nodeid>/YYYY/MM/<file>`，所以 payload 里嵌的
        // rel_path 本身就以全长 NodeId 开头——脱敏必须按「值的形状」
        // 做，不能只给 actor 这个字段名做前缀掩码。
        Some(
            serde_json::json!({
                "detail": format!(
                    "外部删除 originals/{}/2026/08/IMG_0042.jpg",
                    "c4".repeat(32)
                ),
            })
            .to_string(),
        ),
    ))
    .await
    .unwrap();

    let mut c = IpcClient::connect(&socket, &token).await;
    let resp = c.call("logs.export", serde_json::Value::Null).await;
    assert!(resp.ok, "{resp:?}");
    let entries = export_entries(&resp);
    let audit = entries
        .get("audit.json")
        .cloned()
        .unwrap_or_else(|| panic!("audit.json must be in the export: {:?}", entries.keys()));
    assert!(audit.contains("device.revoked"), "{audit}");
    assert!(audit.contains("\"actor_prefix\": \"abababab\""), "{audit}");
    // 全量 NodeId（64 hex）绝不进包——actor 字段。
    assert!(!audit.contains(&"ab".repeat(32)), "{audit}");
    // …也不许从 detail 里的路径漏出去（这条就是真机验收抓到的漏）。
    // 判据加强：不看单个字段，而是扫整个包里有没有 ≥24 位连续 hex。
    let all_text = entries.values().cloned().collect::<String>();
    assert!(
        !all_text.contains(&"c4".repeat(32)),
        "detail 里的全长 NodeId 泄漏了: {all_text}"
    );
    assert!(
        all_text.contains("c4c4c4c4…<masked>"),
        "路径应保留前 8 位便于对话: {all_text}"
    );
    if let Some(run) = longest_hex_run(&all_text) {
        assert!(
            run.len() < 24,
            "包里还有 {} 位连续 hex，脱敏不按值的形状做就会漏: {run}",
            run.len()
        );
    }
}

/// 扫出字符串里最长的一段连续 hex——导出包的脱敏判据用它，
/// 而不是「某个字段名不含某个已知常量」（后者会因为漏掉的字段
/// 而空转，DESK-10 真机验收就是这么漏的）。
fn longest_hex_run(s: &str) -> Option<String> {
    let mut best: Option<String> = None;
    let mut cur = String::new();
    for ch in s.chars() {
        if ch.is_ascii_hexdigit() {
            cur.push(ch);
        } else {
            if best.as_ref().is_none_or(|b| cur.len() > b.len()) {
                best = Some(std::mem::take(&mut cur));
            }
            cur.clear();
        }
    }
    if best.as_ref().is_none_or(|b| cur.len() > b.len()) {
        best = Some(cur);
    }
    best.filter(|b| !b.is_empty())
}

/// #544：导出包即使被整包公开，也不能带出任何能连上设备、定位或识别用户
/// 的东西。把共用向量里的每一种敏感输入（公网 IPv4/IPv6、全长 NodeId 的
/// hex / base32 / 字节数组形式、hash、iroh 票据、base64url 地址令牌、配对
/// 令牌、自建 relay 域名）塞进 diag 与 audit，再加一台起了真名的设备和
/// 库目录路径，导出后用**独立检测器**（不复用 redact 本身）扫整个包。
#[tokio::test(flavor = "multi_thread")]
async fn logs_export_zip_carries_no_address_identifier_or_name() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "logs-544").await;
    let vectors: serde_json::Value =
        serde_json::from_str(include_str!("../../../assets/privacy/redact-vectors.json")).unwrap();
    let inputs: Vec<String> = ["exact", "export"]
        .iter()
        .flat_map(|g| vectors[*g].as_array().unwrap().iter())
        .map(|c| c["in"].as_str().unwrap().to_string())
        .collect();
    for (i, input) in inputs.iter().enumerate() {
        db.append_diag(&storage::DiagEvent {
            ts: i as i64,
            kind: "probe".into(),
            detail: Some(input.clone()),
        })
        .await
        .unwrap();
    }
    db.append_audit(&storage::AuditEntry::local(
        99,
        Some(vec![0xAB; 32]),
        "probe",
        None,
        Some(serde_json::json!({ "all": inputs.join(" | ") }).to_string()),
    ))
    .await
    .unwrap();
    let library = dir.path().display().to_string();
    db.append_diag(&storage::DiagEvent {
        ts: 1000,
        kind: "probe.path".into(),
        detail: Some(format!("{library}/originals/x.jpg")),
    })
    .await
    .unwrap();
    pair_dev(
        &db,
        &[0xEA; 32],
        "张三的手机",
        storage::Role::Member,
        1,
        None,
    )
    .await;

    let mut c = IpcClient::connect(&socket, &token).await;
    let resp = c.call("logs.export", serde_json::Value::Null).await;
    assert!(resp.ok, "{resp:?}");
    let all_text = export_entries(&resp).into_values().collect::<String>();
    for needle in [
        "张三",
        "Zhang San",
        "Li Si",
        "王五",
        "wangwu",
        "Alice",
        "alice",
        "家庭",
        "zhangsan",
        "IMG_0001",
        "DSC",
        "family-example",
        &library,
        "203.0.113.",
        "198.51.100.",
        "2001:db8",
    ] {
        assert!(!all_text.contains(needle), "{needle} leaked: {all_text}");
    }
    assert!(
        all_text.contains("<LIBRARY>/originals/<file>.jpg"),
        "{all_text}"
    );
    assert_no_leak(&all_text);
}

/// 独立检测器（#544）：公网 IP、≥24 位 hex、≥32 位含数字的不透明串一个都不许有。
fn assert_no_leak(text: &str) {
    use std::net::IpAddr;
    let public = |ip: IpAddr| match ip {
        IpAddr::V4(v4) => {
            let o = v4.octets();
            !(v4.is_private()
                || v4.is_loopback()
                || v4.is_link_local()
                || v4.is_unspecified()
                || (o[0] == 100 && (64..128).contains(&o[1])))
        }
        IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
            Some(v4) => !(v4.is_private() || v4.is_loopback()),
            None => {
                !(v6.is_loopback()
                    || v6.is_unspecified()
                    || (v6.segments()[0] & 0xfe00) == 0xfc00
                    || (v6.segments()[0] & 0xffc0) == 0xfe80)
            }
        },
    };
    for tok in text.split(|c: char| !(c.is_ascii_hexdigit() || c == ':' || c == '.')) {
        for cand in [tok, tok.trim_matches(|c| c == ':' || c == '.')] {
            if let Ok(ip) = cand.parse::<IpAddr>() {
                assert!(!public(ip), "public IP {ip} leaked");
            }
            // IPv4:端口
            if let Some((a, port)) = cand.rsplit_once(':') {
                if port.bytes().all(|b| b.is_ascii_digit()) {
                    if let Ok(ip) = a.parse::<std::net::Ipv4Addr>() {
                        assert!(!public(IpAddr::V4(ip)), "public IP {ip} leaked");
                    }
                }
            }
        }
    }
    if let Some(run) = longest_hex_run(text) {
        assert!(run.len() < 24, "{}-char hex run leaked: {run}", run.len());
    }
    for tok in text.split(|c: char| !(c.is_ascii_alphanumeric() || c == '_' || c == '-')) {
        let digits = tok.bytes().filter(u8::is_ascii_digit).count();
        assert!(
            tok.len() < 32 || digits < 2,
            "{}-char opaque token leaked: {tok}",
            tok.len()
        );
    }
}

// ── IPC-02: events.subscribe——事件订阅通道（桌面壳告别 3s 轮询）──

/// 验收 1：订阅后注入配对请求 → pending_changed 事件帧 <100ms 到达
/// （对照轮询 3s 延迟）。走真实 pending 入队链路（Pairing 引擎 →
/// pending_tx → IpcServer 队列）。
#[tokio::test(flavor = "multi_thread")]
async fn subscription_delivers_pending_change_under_100ms() {
    let dir = tempfile::tempdir().unwrap();
    let (db, pairing, socket, token) = start(dir.path(), "sub-fast").await;

    // 订阅客户端：全量事件。
    let mut sub = IpcClient::connect(&socket, &token).await;
    let resp = sub.subscribe(None).await;
    assert!(resp.ok, "{resp:?}");
    assert_eq!(resp.result.unwrap()["subscribed"], true);

    // 注入配对请求：真实 pending 入队链路（submit_and_wait 在 owner
    // 决策前入队——spawn 后挂住在 decision 上，confirm 才收尾）。
    let qr = pairing.start([0x11; 12], now() + 60_000);
    assert!(qr.contains("t=111111111111111111111111"));
    let pair_req = proto::PairRequest {
        token: "11".repeat(12),
        device_name: "事件测试机".into(),
        role: "member".into(),
        ..Default::default()
    };
    let peer = transport::NodeId([0xBB; 32]);
    let pairing2 = pairing.clone();
    let handle = tokio::spawn(async move {
        let _ = pairing2.submit_and_wait(peer, &pair_req, now() + 1).await;
    });

    let t0 = std::time::Instant::now();
    let ev = sub.next_event().await;
    let elapsed = t0.elapsed();
    assert_eq!(ev["event"], "pairing.pending_changed", "{ev}");
    assert!(
        elapsed < std::time::Duration::from_millis(100),
        "事件延迟 {elapsed:?} 应 <100ms（对照轮询 3s）"
    );

    // 收尾：confirm 让 submit_and_wait 结束，避免悬空 task。
    let mut c2 = IpcClient::connect(&socket, &token).await;
    let resp = c2
        .call(
            "pairing.confirm",
            serde_json::json!({ "accept": true, "code": "246810", "device_name": "事件测试机" }),
        )
        .await;
    assert!(resp.ok, "{resp:?}");
    handle.await.unwrap();
    // confirm 处理掉 pending → 队列减（pending_changed），随后 accept
    // 落定 → device.changed（配对成功即时反映到桌面设备行）。
    let ev2 = sub.next_event().await;
    assert_eq!(ev2["event"], "pairing.pending_changed", "{ev2}");
    let ev3 = sub.next_event().await;
    assert_eq!(ev3["event"], "device.changed", "{ev3}");
    let device = db.get_device(&[0xBB; 32]).await.unwrap().expect("row");
    assert_eq!(device.profile.name, "事件测试机");
}

/// 反证①：类型过滤——只订阅 status.changed 的连接收不到 pending 事件。
#[tokio::test(flavor = "multi_thread")]
async fn subscription_filter_blocks_unwanted_event_types() {
    let dir = tempfile::tempdir().unwrap();
    let (_db, pairing, socket, token) = start(dir.path(), "sub-filter").await;

    let mut sub = IpcClient::connect(&socket, &token).await;
    let resp = sub.subscribe(Some(vec!["status.changed"])).await;
    assert!(resp.ok, "{resp:?}");

    // 注入配对请求（pending 变化）。
    let _ = pairing.start([0x22; 12], now() + 60_000);
    let pair_req = proto::PairRequest {
        token: "22".repeat(12),
        device_name: "过滤测试机".into(),
        role: "member".into(),
        ..Default::default()
    };
    let pairing2 = pairing.clone();
    let handle = tokio::spawn(async move {
        let _ = pairing2
            .submit_and_wait(transport::NodeId([0xBC; 32]), &pair_req, now() + 1)
            .await;
    });

    // 过滤连接：200ms 内必须没有任何事件行。
    let nothing =
        tokio::time::timeout(std::time::Duration::from_millis(200), sub.next_event()).await;
    assert!(nothing.is_err(), "过滤订阅收到了不该收的事件: {nothing:?}");

    // 收尾：confirm 结束挂起 task。
    let mut c2 = IpcClient::connect(&socket, &token).await;
    let resp = c2
        .call(
            "pairing.confirm",
            serde_json::json!({ "accept": true, "code": "246810", "device_name": "过滤测试机" }),
        )
        .await;
    assert!(resp.ok, "{resp:?}");
    handle.await.unwrap();
}

/// 反证②：events.unsubscribe → 连接被服务端关闭（再读 = EOF）。
/// 客户端退订后依赖 60s 兜底轮询仍可用（降级路径）。
#[tokio::test(flavor = "multi_thread")]
async fn unsubscribe_closes_subscription_connection() {
    let dir = tempfile::tempdir().unwrap();
    let (_db, pairing, socket, token) = start(dir.path(), "sub-unsub").await;

    let mut sub = IpcClient::connect(&socket, &token).await;
    let resp = sub.subscribe(None).await;
    assert!(resp.ok, "{resp:?}");

    sub.unsubscribe().await;
    // 服务端应关闭连接——next_line 返回 None（EOF）。
    let eof =
        tokio::time::timeout(std::time::Duration::from_millis(500), sub.lines.next_line()).await;
    assert!(matches!(eof, Ok(Ok(None))), "退订后连接应被关闭: {eof:?}");

    // 退订后再发事件——没有连接接收，事件静默丢弃（不报错不阻塞）。
    let _ = pairing.start([0x33; 12], now() + 60_000);
    let pair_req = proto::PairRequest {
        token: "33".repeat(12),
        device_name: "退订测试机".into(),
        role: "member".into(),
        ..Default::default()
    };
    let pairing2 = pairing.clone();
    let handle = tokio::spawn(async move {
        let _ = pairing2
            .submit_and_wait(transport::NodeId([0xBD; 32]), &pair_req, now() + 1)
            .await;
    });
    // 让事件发送路径跑完（sleep 后 submit_and_wait 仍在等 decision——无妨）。
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    let mut c2 = IpcClient::connect(&socket, &token).await;
    let resp = c2
        .call(
            "pairing.confirm",
            serde_json::json!({ "accept": true, "code": "246810", "device_name": "退订测试机" }),
        )
        .await;
    assert!(resp.ok, "{resp:?}");
    handle.await.unwrap();
}

fn now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// DESK-08：同一毫秒写进去的 N 条审计，`audit.list` 必须给出 **N 个互不相同
/// 的 id**。
///
/// 现场：WATCH-02 一次删 5 张照片 → 5 条 `asset.removed_external` 全落在
/// `ts=1787292449250`。桌面端活动流的 `#each` 用 `ts + ":" + action` 当 key，
/// 撞键 → Svelte 抛 `each_key_duplicate` → **整个活动流挂掉**。
/// 时间戳不是身份，主键才是。
#[tokio::test(flavor = "multi_thread")]
async fn audit_rows_in_the_same_millisecond_get_distinct_ids() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "audit-ids").await;
    let mut c = IpcClient::connect(&socket, &token).await;

    // 五条一模一样的动作、一模一样的时间戳——就是用户撞到的那个形状。
    const SAME_MS: i64 = 1_787_292_449_250;
    for i in 0..5 {
        db.append_audit(&storage::AuditEntry::local(
            SAME_MS,
            None,
            "asset.removed_external",
            None,
            Some(serde_json::json!({ "relPath": format!("originals/x/{i}.jpg") }).to_string()),
        ))
        .await
        .unwrap();
    }

    let resp = c.call("audit.list", serde_json::Value::Null).await;
    assert!(resp.ok, "{resp:?}");
    let events = resp.result.unwrap()["events"].as_array().unwrap().clone();
    let removed: Vec<_> = events
        .iter()
        .filter(|e| e["kind"] == "asset.removed_external")
        .collect();
    assert_eq!(removed.len(), 5, "五条都该回来");

    let mut ids: Vec<i64> = removed
        .iter()
        .map(|e| {
            e["id"]
                .as_i64()
                .expect("每条审计都必须带 id——前端拿它做 each key")
        })
        .collect();
    let before = ids.len();
    ids.sort_unstable();
    ids.dedup();
    assert_eq!(
        ids.len(),
        before,
        "同毫秒的审计行 id 必须互不相同，否则前端 each key 撞键、活动流整块挂掉",
    );

    // 顺带钉死：ts 确实全都一样——否则这个测试根本没测到撞键的前提。
    assert!(
        removed.iter().all(|e| e["ts"].as_i64() == Some(SAME_MS)),
        "前提失效：五条的 ts 必须相同，测试才在测撞键",
    );
}

/// AUDIT-02：活动记录的「已备份 N 张」只能来自 daemon 由 item evidence
/// 重算的 summary，不能读取手机上报的 final_counts。`audit.list` 必须把这
/// 个 canonical 值原样给 Desktop。
#[tokio::test(flavor = "multi_thread")]
async fn audit_list_exposes_canonical_evidence_summary_for_activity_projection() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "audit-evidence-summary").await;
    db.append_operation(&storage::AuditOperationEntry {
        operation_id: "round-for-activity".into(),
        occurred_at: 1_700_000_000_000,
        kind: "flow.round.finished".into(),
        evidence_summary: Some(
            serde_json::json!({ "confirmed": 2, "failed": 1, "source_missing": 1 }).to_string(),
        ),
        ..Default::default()
    })
    .await
    .unwrap();

    let mut c = IpcClient::connect(&socket, &token).await;
    let resp = c.call("audit.list", serde_json::Value::Null).await;
    assert!(resp.ok, "{resp:?}");
    let result = resp.result.unwrap();
    let event = result["events"]
        .as_array()
        .unwrap()
        .iter()
        .find(|event| event["eventId"] == "round-for-activity")
        .expect("audit.list must return the stored operation");
    assert_eq!(
        event["evidenceSummary"],
        serde_json::json!({ "confirmed": 2, "failed": 1, "source_missing": 1 }),
        "the activity projection must receive canonical evidence counts, not phone final_counts",
    );
}

/// #1044 B1：`audit.list(visibility:"user")` 在截断**之前**过滤。监听一次拖入
/// 几百张写几百条 `ingest.new`，过去 daemon 先取最新 N 条再由前端过滤，
/// 可见事件被挤出窗口。反证：去掉 storage 层的排除条件，这里只剩 ingest 行，
/// `pair.accepted` 拿不回来。
#[tokio::test(flavor = "multi_thread")]
async fn user_visibility_filters_before_the_limit_truncates() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "audit-visibility").await;
    db.append_audit(&storage::AuditEntry::local(
        1_000,
        None,
        "pair.accepted",
        None,
        None,
    ))
    .await
    .unwrap();
    for i in 0..20 {
        for kind in [
            "ingest.new",
            "asset.relocated",
            "index.adopted",
            "flow.round.controlled",
        ] {
            db.append_audit(&storage::AuditEntry::local(
                2_000 + i,
                None,
                kind,
                None,
                None,
            ))
            .await
            .unwrap();
        }
    }

    let mut c = IpcClient::connect(&socket, &token).await;
    let resp = c
        .call(
            "audit.list",
            serde_json::json!({ "limit": 5, "visibility": "user" }),
        )
        .await;
    assert!(resp.ok, "{resp:?}");
    let kinds: Vec<String> = resp.result.unwrap()["events"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| e["kind"].as_str().unwrap().to_string())
        .collect();
    assert_eq!(
        kinds,
        vec!["pair.accepted".to_string()],
        "隐藏 kind 不占窗口"
    );

    // 不带 visibility = 全量（诊断口径），行为不变。
    let all = c
        .call("audit.list", serde_json::json!({ "limit": 5 }))
        .await;
    assert_eq!(all.result.unwrap()["events"].as_array().unwrap().len(), 5);
}

/// #1044 B1：每轮的计数由 daemon 分好类给出（已备份 / 需处理 / 已跳过），
/// 前端不再自己把 failed + remote_missing 加起来。
#[tokio::test(flavor = "multi_thread")]
async fn round_counts_are_classified_by_the_daemon() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "audit-round-counts").await;
    db.append_operation(&storage::AuditOperationEntry {
        operation_id: "round-counts".into(),
        occurred_at: 1_700_000_000_000,
        kind: "flow.round.finished".into(),
        evidence_summary: Some(
            serde_json::json!({ "confirmed": 2, "failed": 1, "remote_missing": 2, "source_missing": 1 })
                .to_string(),
        ),
        ..Default::default()
    })
    .await
    .unwrap();

    let mut c = IpcClient::connect(&socket, &token).await;
    let resp = c
        .call("audit.list", serde_json::json!({ "visibility": "user" }))
        .await;
    let result = resp.result.unwrap();
    let event = &result["events"][0];
    assert_eq!(
        event["counts"],
        serde_json::json!({ "backedUp": 2, "needsAttention": 3, "skipped": 1 })
    );
}

/// DEV-03：`devices.list` 默认口径 = 「家人与设备」该看见的。
///
/// 旧口径 `WHERE revoked = 0` 把两件事混成一件：手机点「断开与这台电脑的
/// 连接」和业主点「移除设备」都只是 `revoked = 1`，于是手机一断开，设备就
/// 从桌面列表里凭空消失。验收人原话：「又不是我主动移除的」「不要主动让它
/// 消失，因为它可能改过名称，回头审计时我得明确到底是哪个设备」。
///
/// 反证：把主列表过滤（`Removal::is_listed`）换成只留有配对记录的行，
/// 「自己断开的那台还在列表里」这条立刻变红。
#[tokio::test(flavor = "multi_thread")]
async fn devices_list_keeps_self_disconnected_and_hides_owner_removed() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "dev03").await;
    for (n, name) in [
        (0xAAu8, "在用的"),
        (0xBB, "自己断开的"),
        (0xCC, "业主移除的"),
    ] {
        pair_dev(
            &db,
            &[n; 32],
            name,
            Role::Member,
            i64::from(n),
            Some(1_700_000_000_000),
        )
        .await;
    }
    // 手机自己断开走 router 的 handle_unpair（这里直接落库，等价）。
    db.remove_pairing(
        &[0xBB; 32],
        None,
        storage::DepartedBy::Device,
        1_700_000_001_000,
    )
    .await
    .unwrap();

    let mut c = IpcClient::connect(&socket, &token).await;

    // #2079：业主先走 IPC `device.disconnect` 断开——留在主列表（「已断开」分组），
    // `departed_by` 记为 `owner_disconnect`；再调 `device.revoke` 才归档到 `owner`
    // 并从主列表消失。
    let resp = c
        .call(
            "device.disconnect",
            serde_json::json!({ "node_id": "cc".repeat(32) }),
        )
        .await;
    assert_eq!(resp.result.unwrap()["disconnected"], true);
    assert_eq!(
        db.get_device(&[0xCC; 32])
            .await
            .unwrap()
            .unwrap()
            .profile
            .departed_by,
        Some(storage::DepartedBy::OwnerDisconnect),
        "业主经 IPC 断开必须记成 owner_disconnect"
    );

    let after_disc = c.call("devices.list", serde_json::Value::Null).await;
    let after_disc = after_disc.result.unwrap();
    let names_after_disc: Vec<&str> = after_disc["devices"]
        .as_array()
        .unwrap()
        .iter()
        .map(|d| d["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        names_after_disc,
        vec!["在用的", "自己断开的", "业主移除的"],
        "业主断开后仍留在主列表已断开分组里"
    );
    let owner_disc = &after_disc["devices"][2];
    assert_eq!(owner_disc["paired"], false);
    assert_eq!(owner_disc["departed_by"], "owner_disconnect");
    assert_eq!(owner_disc["removal"], "disconnected");
    assert_eq!(owner_disc["presence"], "offline");

    let resp = c
        .call(
            "device.revoke",
            serde_json::json!({ "node_id": "cc".repeat(32) }),
        )
        .await;
    assert_eq!(resp.result.unwrap()["revoked"], true);
    assert_eq!(
        db.get_device(&[0xCC; 32])
            .await
            .unwrap()
            .unwrap()
            .profile
            .departed_by,
        Some(storage::DepartedBy::Owner),
        "业主经 IPC 移除必须记成 owner"
    );

    let resp = c.call("devices.list", serde_json::Value::Null).await;
    let listed = resp.result.unwrap();
    let names: Vec<&str> = listed["devices"]
        .as_array()
        .unwrap()
        .iter()
        .map(|d| d["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        names,
        vec!["在用的", "自己断开的"],
        "自己断开的要留在列表里；业主移除的不该在"
    );

    let gone = &listed["devices"][1];
    assert_eq!(gone["paired"], false);
    assert_eq!(gone["departed_by"], "device");
    assert_eq!(
        gone["departed_at"], 1_700_000_001_000i64,
        "业主要能答「它什么时候断的」"
    );
    // 已吊销的设备一律不报在线：授权没了就是离线，不做组合判断——否则
    // 一台刚断开的设备会显示「在线」，等于告诉用户「它还在备份」。
    assert_eq!(gone["presence"], "offline");
    assert_eq!(gone["connection"], "offline");
    assert!(gone["flow_connection"].is_null());

    // include_departed=true 仍是全量（诊断/统计口径不变）。
    let resp = c
        .call(
            "devices.list",
            serde_json::json!({ "include_departed": true }),
        )
        .await;
    assert_eq!(resp.result.unwrap()["devices"].as_array().unwrap().len(), 3);
}

/// #1044 B4 / #1402 卡1：设备分组、「需要看看」、行状态、最近活跃、页头计数由
/// daemon 给结论。「已配对 N 台」= 有授权的（`removal == none`），手机自己断开的
/// 单列在 `disconnected_devices`，已移除另计；三者互斥、加起来是档案数。
/// 反证：把 `paired_devices` 改回数主列表行（`Removal::is_listed`），这里变 2。
#[tokio::test(flavor = "multi_thread")]
async fn device_rows_carry_daemon_conclusions_and_status_counts_match_the_list() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "dev-projection").await;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64;
    const DAY: i64 = 24 * 3600 * 1000;
    for (n, name) in [
        (0xAAu8, "在用的"),
        (0xBB, "自己断开的"),
        (0xCC, "业主移除的"),
    ] {
        pair_dev(
            &db,
            &[n; 32],
            name,
            Role::Member,
            i64::from(n),
            Some(now - 6 * DAY),
        )
        .await;
    }
    // 备份水位挂在配对记录上（#1117）：键是 pairing_id。
    db.set_watermark("pairing-aa", 1, now - 6 * DAY - 5)
        .await
        .unwrap();
    db.remove_pairing(&[0xBB; 32], None, storage::DepartedBy::Device, now)
        .await
        .unwrap();
    db.remove_pairing(&[0xCC; 32], None, storage::DepartedBy::Owner, now)
        .await
        .unwrap();

    let mut c = IpcClient::connect(&socket, &token).await;
    let status = c
        .call("status", serde_json::Value::Null)
        .await
        .result
        .unwrap();
    assert_eq!(status["paired_devices"], 1, "只数有授权的，不含自己断开的");
    assert_eq!(status["disconnected_devices"], 1, "手机自己断开的单独计");
    assert_eq!(status["removed_devices"], 1);

    let listed = c
        .call(
            "devices.list",
            serde_json::json!({ "include_departed": true }),
        )
        .await
        .result
        .unwrap();
    let row = |name: &str| {
        listed["devices"]
            .as_array()
            .unwrap()
            .iter()
            .find(|d| d["name"] == name)
            .unwrap()
            .clone()
    };
    let active = row("在用的");
    assert_eq!(active["removal"], "none");
    assert_eq!(active["needs_attention"], true, "6 天没备份");
    assert_eq!(active["row_state"], "needs_attention");
    assert_eq!(active["last_activity_at"], now - 6 * DAY);
    let selfgone = row("自己断开的");
    assert_eq!(selfgone["removal"], "disconnected");
    assert_eq!(selfgone["row_state"], "disconnected");
    assert_eq!(selfgone["needs_attention"], false);
    assert_eq!(row("业主移除的")["removal"], "removed");
}

/// #1044 B11：待展示的低空间通知随 status 带出，`low_space.ack` 消费掉；
/// 状态在库里，换一个连接（= 重开 App）也不会再出现。
#[tokio::test(flavor = "multi_thread")]
async fn low_space_notice_rides_on_status_until_acknowledged() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "low-space").await;
    // 布防中且有一次待展示。本机真实剩余空间 ≥ 5 GiB 时状态不变（仍是 123）；
    // < 5 GiB 时会被新的一次判定替换——两种都必须带出一条通知。
    db.set_low_space_notice(&storage::LowSpaceNotice {
        armed: true,
        pending_free_bytes: Some(123),
    })
    .await
    .unwrap();

    let mut c = IpcClient::connect(&socket, &token).await;
    let status = c
        .call("status", serde_json::Value::Null)
        .await
        .result
        .unwrap();
    let first = status["low_space_notice"]["free_bytes"].as_i64();
    assert!(first.is_some(), "待展示的通知随 status 带出：{status}");
    let again = c
        .call("status", serde_json::Value::Null)
        .await
        .result
        .unwrap();
    assert_eq!(
        again["low_space_notice"]["free_bytes"].as_i64(),
        first,
        "确认之前一直挂着"
    );

    assert!(c.call("low_space.ack", serde_json::Value::Null).await.ok);
    let mut reopened = IpcClient::connect(&socket, &token).await;
    let after = reopened
        .call("status", serde_json::Value::Null)
        .await
        .result
        .unwrap();
    assert!(after["low_space_notice"].is_null(), "确认过就不再弹");
}

/// #1044：设备目录由 daemon 给绝对路径（与入库落位同一口径），桌面不再用
/// `/` 拼。目录还不存在时退回 originals/，并如实标出。
#[tokio::test(flavor = "multi_thread")]
async fn device_folder_returns_the_absolute_landing_directory() {
    let dir = tempfile::tempdir().unwrap();
    let (_db, _pairing, socket, token) = start(dir.path(), "device-folder").await;
    let mut c = IpcClient::connect(&socket, &token).await;
    let node = "ab".repeat(32);

    std::fs::create_dir_all(dir.path().join("originals")).unwrap();
    let r = c
        .call("device.folder", serde_json::json!({ "node_id": node }))
        .await
        .result
        .unwrap();
    assert_eq!(r["is_device_dir"], false, "还没落过照片");
    assert_eq!(
        std::path::PathBuf::from(r["path"].as_str().unwrap()),
        dir.path().join("originals")
    );

    let device_dir = dir.path().join("originals").join(&node);
    std::fs::create_dir_all(&device_dir).unwrap();
    let r = c
        .call("device.folder", serde_json::json!({ "node_id": node }))
        .await
        .result
        .unwrap();
    assert_eq!(r["is_device_dir"], true);
    let path = std::path::PathBuf::from(r["path"].as_str().unwrap());
    assert!(path.is_absolute());
    assert_eq!(path, device_dir);

    let bad = c
        .call("device.folder", serde_json::json!({ "node_id": "zz" }))
        .await;
    assert!(!bad.ok, "非法 node_id 拒绝");
}

/// #1044 B13：壳与内核的版本关系由 daemon 下结论；壳不报版本时为 null。
#[tokio::test(flavor = "multi_thread")]
async fn status_reports_the_shell_relation_from_the_shared_version_rule() {
    let dir = tempfile::tempdir().unwrap();
    let (_db, _pairing, socket, token) = start(dir.path(), "shell-relation").await;
    let mut c = IpcClient::connect(&socket, &token).await;
    let daemon = c
        .call("status", serde_json::Value::Null)
        .await
        .result
        .unwrap();
    assert!(daemon["shell_relation"].is_null(), "壳没报版本就不下结论");
    let ours = daemon["version"].as_str().unwrap().to_string();

    let rel = |v: serde_json::Value| v["shell_relation"].as_str().unwrap().to_string();
    let same = c
        .call("status", serde_json::json!({ "shell_version": ours }))
        .await;
    assert_eq!(rel(same.result.unwrap()), "same");
    let newer = c
        .call("status", serde_json::json!({ "shell_version": "9999.1.1" }))
        .await;
    assert_eq!(rel(newer.result.unwrap()), "shell_newer");
    let older = c
        .call(
            "status",
            serde_json::json!({ "shell_version": "0.0.1-test.1" }),
        )
        .await;
    assert_eq!(rel(older.result.unwrap()), "shell_older");
}

/// DEV-04：老设备重连，`pairing.pending` 必须认得出来——判据是
/// `node_id`，不是名字。
///
/// 验收人 2026-09-20 实测报的是两件事，这个测试同时钉死：
///
/// 1. **弹窗认不出老设备。** `pending_summary` 此前只传 `{name}`，桌面
///    无从分辨新旧，一律按「有设备请求加入」措辞。
/// 2. **改过的名字被重连冲掉。** 审计流水里 19:32:29 `device.renamed`
///    → 19:32:42 `pair.accepted`，`upsert_device` 的
///    `name = excluded.name` 把桌面上的名字换回了手机自报名。
///
/// 这里两台手机**自报同一个名字**——真机上就是这样（同型号默认名），
/// 也正因如此，确认必须按 `node_id` 定位：按名字找会命中错的那台。
///
/// 反证：把 `submit_and_wait` 的 `name` 改回无条件
/// `safe_name(&req.device_name)`，「改过的名字必须活下来」立刻变红；
/// 把 `pending_summary` 改回只传 `{name}`，「known」那几条全红。
#[tokio::test(flavor = "multi_thread")]
async fn pairing_pending_knows_a_returning_device_by_node_id() {
    let dir = tempfile::tempdir().unwrap();
    let (db, pairing, socket, token) = start(dir.path(), "dev04").await;

    // 老设备：首次配对在很久以前，业主在桌面上给它改过名，然后手机自己
    // 断开了（revoked = 1）——它依然算「以前连过」。
    const FIRST_PAIRED_AT: i64 = 1_700_000_000_000;
    pair_dev(
        &db,
        &[0xE1; 32],
        "客厅的旧手机",
        Role::Member,
        FIRST_PAIRED_AT,
        Some(FIRST_PAIRED_AT),
    )
    .await;
    db.remove_pairing(
        &[0xE1; 32],
        None,
        storage::DepartedBy::Device,
        FIRST_PAIRED_AT + 1,
    )
    .await
    .unwrap();
    for n in 0..3u8 {
        db.insert_asset(&seeded_asset(0xE1, n, FIRST_PAIRED_AT + i64::from(n)))
            .await
            .unwrap();
    }

    let mut c = IpcClient::connect(&socket, &token).await;

    // 两台先后敲门（#1118：`start` 作废旧令牌，等上一台入队再刷新），**自报同一个名字**：
    // 0xE0 从没连过，0xE1 是上面那台。
    let pairing = pairing.clone();
    for (i, node) in [0xE0u8, 0xE1].into_iter().enumerate() {
        let qr = pairing.start([0x31 + i as u8; 12], now());
        let token = qr.rsplit("&t=").next().unwrap().to_string();
        let pairing = pairing.clone();
        tokio::spawn(async move {
            pairing
                .submit_and_wait(
                    transport::NodeId([node; 32]),
                    &proto::PairRequest {
                        token,
                        device_name: "SM-S9210".into(),
                        role: "member".into(),
                        ..Default::default()
                    },
                    now(),
                )
                .await
        });
        for _ in 0..200 {
            let resp = c.call("status", serde_json::Value::Null).await;
            if resp.result.unwrap()["pending_pairs"] == i as u64 + 1 {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    }

    let mut pending = Vec::new();
    for _ in 0..200 {
        let resp = c.call("pairing.pending", serde_json::Value::Null).await;
        pending = resp.result.unwrap()["pending"].as_array().unwrap().clone();
        if pending.len() == 2 {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    assert_eq!(pending.len(), 2, "两台都该在队列里: {pending:?}");

    let by_node = |hex: &str| -> serde_json::Value {
        pending
            .iter()
            .find(|v| v["node_id"] == hex)
            .unwrap_or_else(|| panic!("pending 必须带 node_id: {pending:?}"))
            .clone()
    };

    // 全新设备：未知，名字用手机自报名。
    let fresh = by_node(&"e0".repeat(32));
    assert_eq!(fresh["known"], false, "从没连过的必须判为未知: {fresh}");
    assert_eq!(fresh["name"], "SM-S9210", "未知设备只能用自报名: {fresh}");

    // 老设备：已知（**尽管配对记录已删**），名字用桌面上那个。
    let returning = by_node(&"e1".repeat(32));
    assert_eq!(
        returning["known"], true,
        "被移除过的设备再回来依然是「以前连过」: {returning}"
    );
    assert_eq!(
        returning["name"], "客厅的旧手机",
        "改过名的设备必须按桌面上的名字称呼，不是手机自报名: {returning}"
    );
    // #1117：`paired: false` = 以前连过、现在没有配对记录；`paired_at` 是档案上
    // 的首次配对时间（「首次配对 …」），不随配对记录删除。
    assert_eq!(returning["paired"], false, "{returning}");
    assert_eq!(
        returning["paired_at"], FIRST_PAIRED_AT,
        "「首次配对」时间来自永不删除的档案: {returning}"
    );
    assert_eq!(
        returning["photo_count"], 3,
        "「允许后会恢复备份」恢复的是这些照片: {returning}"
    );

    // 确认必须按 node_id——两台自报名相同，按名字找会命中错的那台。
    let resp = c
        .call(
            "pairing.confirm",
            serde_json::json!({ "node_id": "e1".repeat(32), "accept": true, "code": "246810" }),
        )
        .await;
    assert!(resp.ok, "按 node_id 确认必须成功: {resp:?}");

    // 队列里只剩那台全新的——确认精确落在 0xE1 上。
    let resp = c.call("pairing.pending", serde_json::Value::Null).await;
    let left = resp.result.unwrap()["pending"].as_array().unwrap().clone();
    assert_eq!(left.len(), 1, "只该处理掉一台: {left:?}");
    assert_eq!(left[0]["node_id"], "e0".repeat(32), "处理错了台: {left:?}");

    // 重连落定后，改过的名字必须活下来，首次配对时间不被重置。
    // `confirm` 只是把决定投给 submit_and_wait，落库在它那一侧——等写完
    // 再断言，否则读到的是**配对前**那一行，三条断言全部落空（真机上
    // 恰恰是配对之后才被冲掉的）。
    let mut row = db.get_device(&[0xE1; 32]).await.unwrap().unwrap();
    for _ in 0..200 {
        if row.pairing.is_some() {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        row = db.get_device(&[0xE1; 32]).await.unwrap().unwrap();
    }
    assert!(row.pairing.is_some(), "业主批准了，授权要恢复");
    assert_eq!(
        row.profile.name, "客厅的旧手机",
        "重新配对不许把桌面上改过的名字冲回手机自报名"
    );
    // #1117：「首次」配对时间现在是档案上的 first_seen_at（配对记录每次重配都是
    // 新记录，其 paired_at 是本次配对时间）；重连不重置档案的 first_seen_at。
    assert_eq!(
        row.profile.first_seen_at, FIRST_PAIRED_AT,
        "first_seen_at 是「首次」配对时间，重连不重置"
    );
}

/// DEV-07 后续（#463，产品拍板「撤回的那一行直接消失」），走桌面真实用的
/// 那条 IPC 口径验收：
/// - 手机撤回 → 订阅连接收到已有的 `pairing.pending_changed`（桌面靠它
///   即时 refresh，不等兜底轮询）；
/// - refresh 读到的 `pairing.pending` 与 `status.pending_pairs` 都不再算这
///   一行——横幅（按 `pending_pairs` 显示、按钮走队首语义）不会在弹窗关掉
///   之后重新露出一个可点的「允许」；
/// - 按 node_id 点、按队首点，都点不到它，不写设备行。
///
/// 反证靶子：去掉 `await_owner` 里的 emit → 等事件超时变红；`status` 不走
/// `live_queue` → `pending_pairs` 断言变红。
#[tokio::test(flavor = "multi_thread")]
async fn withdrawn_request_leaves_queue_and_pushes_pending_changed() {
    let dir = tempfile::tempdir().unwrap();
    let (db, pairing, socket, token) = start(dir.path(), "withdraw").await;
    let mut c = IpcClient::connect(&socket, &token).await;

    let phone_a = transport::NodeId([0xA7; 32]);
    let phone_b = transport::NodeId([0xB7; 32]);
    let mut request_ids = Vec::new();
    for (i, (peer, name)) in [(phone_a, "撤回的手机"), (phone_b, "还在等的手机")]
        .into_iter()
        .enumerate()
    {
        let qr = pairing.start([0x31 + i as u8; 12], now());
        let t = qr.rsplit("&t=").next().unwrap().to_string();
        let (req, _start) = common::with_pake(
            &proto::PairRequest {
                token: t,
                device_name: name.into(),
                role: "member".into(),
                ..Default::default()
            },
            peer,
            pairing.node_id(),
        );
        let sub = pairing
            .submit_request(peer, &req, now())
            .await
            .expect("submitted");
        request_ids.push(sub.request_id);
    }
    for _ in 0..200 {
        let resp = c.call("status", serde_json::Value::Null).await;
        if resp.result.unwrap()["pending_pairs"] == 2 {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    let resp = c.call("status", serde_json::Value::Null).await;
    assert_eq!(resp.result.unwrap()["pending_pairs"], 2);

    // 订阅建立在撤回之前（桌面壳常驻订阅）。
    let mut sub = IpcClient::connect(&socket, &token).await;
    assert!(
        sub.subscribe(Some(vec!["pairing.pending_changed"]))
            .await
            .ok,
        "subscribe"
    );

    let settled = pairing.cancel(phone_a, &request_ids[0], now()).await;
    assert_eq!(settled, Some(daemon::PairState::Expired));

    let ev = tokio::time::timeout(std::time::Duration::from_secs(3), sub.next_event())
        .await
        .expect("撤回必须推 pairing.pending_changed，桌面才会即时 refresh");
    assert_eq!(ev["event"], "pairing.pending_changed", "{ev}");

    // 桌面 refresh 读到的两样东西。
    let resp = c.call("pairing.pending", serde_json::Value::Null).await;
    let rows = resp.result.unwrap()["pending"].as_array().unwrap().clone();
    assert_eq!(rows.len(), 1, "撤回的行必须离开列表: {rows:?}");
    assert_eq!(rows[0]["name"], "还在等的手机");
    let resp = c.call("status", serde_json::Value::Null).await;
    assert_eq!(
        resp.result.unwrap()["pending_pairs"],
        1,
        "横幅计数也不能再算撤回的行"
    );

    // 按身份点撤回的那一行：点不到。
    let hex_a: String = phone_a.0.iter().map(|b| format!("{b:02x}")).collect();
    let resp = c
        .call(
            "pairing.confirm",
            serde_json::json!({ "node_id": hex_a, "accept": true, "code": "246810" }),
        )
        .await;
    assert!(!resp.ok, "撤回的行不许被允许: {resp:?}");

    // 另一台也撤回 → 队列空；横幅的队首「允许」无从落下。
    let settled = pairing.cancel(phone_b, &request_ids[1], now()).await;
    assert_eq!(settled, Some(daemon::PairState::Expired));
    let resp = c.call("status", serde_json::Value::Null).await;
    assert_eq!(resp.result.unwrap()["pending_pairs"], 0);
    let resp = c.call("pairing.pending", serde_json::Value::Null).await;
    assert!(resp.result.unwrap()["pending"]
        .as_array()
        .unwrap()
        .is_empty());
    let resp = c
        .call(
            "pairing.confirm",
            serde_json::json!({ "accept": true, "code": "246810" }),
        )
        .await;
    assert!(!resp.ok, "队首语义也点不到撤回的行: {resp:?}");

    assert!(db.get_device(&phone_a.0).await.unwrap().is_none());
    assert!(db.get_device(&phone_b.0).await.unwrap().is_none());
}

/// #1122：`logs.export` 直接在应答里给三份 JSON（不在库目录写文件）。
fn export_entries(resp: &proto::Resp) -> std::collections::BTreeMap<String, String> {
    resp.result.as_ref().expect("logs.export ok")["entries"]
        .as_object()
        .expect("entries object")
        .iter()
        .map(|(k, v)| (k.clone(), v.as_str().expect("text").to_string()))
        .collect()
}

/// #1122：导出审计时去掉设备名（含改名前后的名字）；`pair.accepted` 只留「是否重新
/// 加入」。导出不在库目录写任何文件。
/// 反证：export_logs 不调 audit_payload_for_export，名字断言变红；`logs.export`
/// 退回写 zip，库目录断言变红。
#[tokio::test]
async fn logs_export_strips_device_names_and_writes_nothing_to_the_library() {
    let dir = tempfile::tempdir().unwrap();
    let (db, _pairing, socket, token) = start(dir.path(), "logs-names").await;
    for (kind, payload) in [
        (
            "pair.requested",
            serde_json::json!({ "deviceName": "张三的手机" }),
        ),
        (
            "pair.accepted",
            serde_json::json!({ "detail": "张三的手机 (rejoined)" }),
        ),
        (
            "device.renamed",
            serde_json::json!({ "oldName": "张三的手机", "newName": "客厅 iPad" }),
        ),
    ] {
        db.append_audit(&storage::AuditEntry::local(
            7,
            Some(vec![0xAB; 32]),
            kind,
            None,
            Some(payload.to_string()),
        ))
        .await
        .unwrap();
    }
    let before: std::collections::BTreeSet<_> = std::fs::read_dir(dir.path())
        .unwrap()
        .map(|e| e.unwrap().file_name())
        .collect();

    let mut c = IpcClient::connect(&socket, &token).await;
    let resp = c.call("logs.export", serde_json::Value::Null).await;
    assert!(resp.ok, "{resp:?}");
    let audit = export_entries(&resp)["audit.json"].clone();
    for name in ["张三", "客厅 iPad"] {
        assert!(!audit.contains(name), "设备名不许进导出：{name} in {audit}");
    }
    let rows: Vec<serde_json::Value> = serde_json::from_str(&audit).unwrap();
    let accepted = rows.iter().find(|r| r["kind"] == "pair.accepted").unwrap();
    let payload: serde_json::Value =
        serde_json::from_str(accepted["payload"].as_str().unwrap()).unwrap();
    assert_eq!(payload["rejoined"], true, "{audit}");
    assert!(
        audit.contains("device.renamed"),
        "事件本身照常导出：{audit}"
    );

    let after: std::collections::BTreeSet<_> = std::fs::read_dir(dir.path())
        .unwrap()
        .map(|e| e.unwrap().file_name())
        .collect();
    assert_eq!(before, after, "导出不在库目录留任何文件");
}
