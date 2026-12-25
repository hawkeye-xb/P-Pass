//! T-020 acceptance: two in-process endpoints exchange 1000 proto messages
//! over the ctrl ALPN and the connection classifies as `PathKind::Lan`.
//! Runs fully offline (no relays, no address lookup).

use std::pin::Pin;
use std::time::Duration;

use futures_core::Stream;
use transport::{
    Blobs, ConnInfo, IrohTransport, NodeId, PathKind, Transport, TransportConfig, ALPN_CTRL,
};

/// Minimal `StreamExt::next` stand-in — saves a futures-util dependency.
async fn next<S: Stream + Unpin>(s: &mut S) -> Option<S::Item> {
    std::future::poll_fn(|cx| Pin::new(&mut *s).poll_next(cx)).await
}

#[tokio::test]
async fn ctrl_loopback_1000_proto_messages() {
    let alpns = vec![ALPN_CTRL.to_string()];
    let server = IrohTransport::bind(TransportConfig::loopback(alpns.clone()))
        .await
        .expect("bind server");
    let client = IrohTransport::bind(TransportConfig::loopback(alpns))
        .await
        .expect("bind client");

    let server_id = client.add_peer(server.local_addr());
    assert_eq!(server_id, server.node_id());

    // listen()'s returned stream borrows the transport (§3.1 signature), so
    // the serving task owns its own clone.
    let server_for_task = server.clone();
    let server_task = tokio::spawn(async move {
        let mut incoming = server_for_task.listen().await;
        let inc = next(&mut incoming).await.expect("one inbound connection");
        assert_eq!(inc.alpn(), ALPN_CTRL);
        let mut bi = inc.accept_bi().await.expect("accept bi");
        let mut count = 0u32;
        while let Some(frame) = bi.recv_frame().await.expect("recv frame") {
            let req: proto::Req = proto::codec::decode(&frame).expect("decode req");
            let resp = proto::Resp::ok(req.id, serde_json::json!({ "echo": req.params }));
            let out = proto::codec::encode(&resp).expect("encode resp");
            bi.send_frame(&out).await.expect("send resp");
            count += 1;
        }
        bi.finish().expect("finish server side");
        count
    });

    let mut bi = client
        .connect(server_id, ALPN_CTRL)
        .await
        .expect("connect over ctrl ALPN");

    for i in 0..1000u32 {
        let req = proto::Req {
            id: format!("req-{i}"),
            method: "diag.status".into(),
            params: serde_json::json!({ "seq": i }),
            ..Default::default()
        };
        let out = proto::codec::encode(&req).expect("encode req");
        bi.send_frame(&out).await.expect("send req");

        let frame = bi
            .recv_frame()
            .await
            .expect("recv resp")
            .expect("stream still open");
        let resp: proto::Resp = proto::codec::decode(&frame).expect("decode resp");
        assert!(resp.ok, "resp #{i} not ok: {resp:?}");
        assert_eq!(resp.id, format!("req-{i}"), "id correlation broken at #{i}");
        assert_eq!(
            resp.result.as_ref().and_then(|r| r["echo"]["seq"].as_u64()),
            Some(u64::from(i)),
            "payload mismatch at #{i}"
        );
    }

    // Path classification while the connection is still alive: both
    // endpoints sit on this machine, so the selected path must be Lan.
    let info = client.conn_info(server_id);
    assert_eq!(
        info.path,
        Some(PathKind::Lan),
        "loopback must classify as Lan, got {info:?}"
    );

    bi.finish().expect("finish client side");
    let served = server_task.await.expect("server task");
    assert_eq!(served, 1000, "server must see all 1000 messages");

    client.close().await;
    server.close().await;
}

#[tokio::test]
async fn conn_info_for_unknown_peer_is_none() {
    let t = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_CTRL.to_string()]))
        .await
        .expect("bind");
    assert_eq!(t.conn_info(NodeId([7u8; 32])), ConnInfo::NONE);
    t.close().await
}

#[tokio::test]
async fn connection_cache_reuses_a_key_but_keeps_alpns_separate() {
    let alpns = vec![ALPN_CTRL.to_string(), transport::ALPN_BLOBS.to_string()];
    let server = IrohTransport::bind(TransportConfig::loopback(alpns.clone()))
        .await
        .expect("bind server");
    let dir = tempfile::tempdir().expect("tempdir");
    let provider = transport::Blobs::open(&server, &dir.path().join("provider-store"))
        .await
        .expect("open provider store");
    let gate: transport::PeerGate = std::sync::Arc::new(
        |_peer: NodeId| -> std::pin::Pin<Box<dyn std::future::Future<Output = bool> + Send>> {
            Box::pin(async { true })
        },
    );
    provider.attach_to_listener(gate);
    let client = IrohTransport::bind(TransportConfig::loopback(alpns))
        .await
        .expect("bind client");
    let server_id = client.add_peer(server.local_addr());
    let server_for_task = server.clone();
    let server_task = tokio::spawn(async move {
        let mut incoming = server_for_task.listen().await;
        let ctrl = next(&mut incoming).await.expect("ctrl connection");
        assert_eq!(ctrl.alpn(), ALPN_CTRL);
        let _first_stream = ctrl.accept_bi().await.expect("first ctrl stream");
        let second = tokio::time::timeout(Duration::from_secs(1), ctrl.accept_bi()).await;
        (second, ctrl)
    });

    let mut first = client
        .connect(server_id, ALPN_CTRL)
        .await
        .expect("first ctrl stream");
    first
        .send_frame(&[0, 0, 0, 0])
        .await
        .expect("start first stream");
    let mut second = client
        .connect(server_id, ALPN_CTRL)
        .await
        .expect("second ctrl stream");
    second
        .send_frame(&[0, 0, 0, 0])
        .await
        .expect("start second stream");
    let _blobs = client
        .connect(server_id, transport::ALPN_BLOBS)
        .await
        .expect("blobs stream");

    let (second_res, _ctrl_guard) = server_task.await.expect("server task");
    assert!(
        second_res.is_ok(),
        "a second stream on the same (peer, ALPN) must arrive on the original connection"
    );
    let ctrl_path = client.path_of(server_id, ALPN_CTRL).expect("ctrl path");
    let blobs_path = client
        .path_of(server_id, transport::ALPN_BLOBS)
        .expect("blobs path");
    assert_eq!(ctrl_path.path, Some(PathKind::Lan));
    assert_eq!(blobs_path.path, Some(PathKind::Lan));

    drop(_ctrl_guard);
    provider.close().await;
    client.close().await;
    server.close().await;
}

/// #1119：桌面删掉一台设备的配对记录后，`close_peer` 立即关掉与它的全部连接
/// （不等空闲回收），对端看到 UNPAIRED_CLOSE_CODE；别的设备的连接不受影响。
/// 反证：close_peer 不关连接（只从缓存里摘掉），对端读不到关闭 ⇒ 超时变红。
#[tokio::test]
async fn close_peer_closes_every_connection_of_that_peer_only() {
    let alpns = vec![ALPN_CTRL.to_string()];
    let server = IrohTransport::bind(TransportConfig::loopback(alpns.clone()))
        .await
        .expect("bind server");
    let phone_a = IrohTransport::bind(TransportConfig::loopback(alpns.clone()))
        .await
        .expect("bind a");
    let phone_b = IrohTransport::bind(TransportConfig::loopback(alpns))
        .await
        .expect("bind b");
    let server_id = phone_a.add_peer(server.local_addr());
    phone_b.add_peer(server.local_addr());

    // 服务端只接受连接、在每条连接上收一个流，保持连接存活。
    let server_for_task = server.clone();
    tokio::spawn(async move {
        let mut incoming = server_for_task.listen().await;
        while let Some(inc) = next(&mut incoming).await {
            tokio::spawn(async move {
                if let Ok(mut bi) = inc.accept_bi().await {
                    while let Ok(Some(_)) = bi.recv_frame().await {}
                }
            });
        }
    });

    let mut a = phone_a
        .connect(server_id, ALPN_CTRL)
        .await
        .expect("a connects");
    let mut b = phone_b
        .connect(server_id, ALPN_CTRL)
        .await
        .expect("b connects");
    a.send_frame(b"hi").await.expect("a sends");
    b.send_frame(b"hi").await.expect("b sends");
    // 等服务端登记两条连接。
    for _ in 0..50 {
        if server.path_of(phone_a.node_id(), ALPN_CTRL).is_some()
            && server.path_of(phone_b.node_id(), ALPN_CTRL).is_some()
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    assert_eq!(server.close_peer(phone_a.node_id()), 1);
    assert!(server.path_of(phone_a.node_id(), ALPN_CTRL).is_none());

    // A 那一端很快读到连接被关（不是挂着等超时）。
    let closed = tokio::time::timeout(Duration::from_secs(5), a.recv_frame())
        .await
        .expect("phone A must observe the close promptly");
    assert!(closed.is_err() || matches!(closed, Ok(None)), "{closed:?}");
    // B 不受影响。
    assert!(server.path_of(phone_b.node_id(), ALPN_CTRL).is_some());
    b.send_frame(b"still here")
        .await
        .expect("b keeps its connection");
    assert_eq!(
        server.close_peer(NodeId([9; 32])),
        0,
        "未知设备：什么都不关"
    );
}

/// #1119 真机回归（三星 E3）：手机客户端每次请求新开一条连接。缓存按
/// (设备, ALPN) 只记一条，长连接（订阅）的登记会被后来的短连接覆盖、又随短连接
/// 关闭被摘掉——长连接还活着，却不在缓存里。`close_peer` 必须照样把它关掉。
/// 反证：close_peer 只看连接缓存，长连接活下来 ⇒ 超时变红。
#[tokio::test]
async fn close_peer_closes_a_long_lived_connection_shadowed_by_a_later_short_one() {
    let alpns = vec![ALPN_CTRL.to_string()];
    let server = IrohTransport::bind(TransportConfig::loopback(alpns.clone()))
        .await
        .expect("bind server");
    // 同一身份的两个端点 = 服务端眼里同一台设备的两条连接（模拟手机每次请求新开连接）。
    let key = [7u8; 32];
    let with_key = |alpns: Vec<String>| {
        let mut cfg = TransportConfig::loopback(alpns);
        cfg.secret_key = Some(key);
        cfg
    };
    let phone = IrohTransport::bind(with_key(alpns.clone()))
        .await
        .expect("bind phone");
    let phone_again = IrohTransport::bind(with_key(alpns.clone()))
        .await
        .expect("bind phone #2");
    assert_eq!(phone.node_id(), phone_again.node_id());
    let server_id = phone.add_peer(server.local_addr());
    phone_again.add_peer(server.local_addr());

    let server_for_task = server.clone();
    tokio::spawn(async move {
        let mut incoming = server_for_task.listen().await;
        while let Some(inc) = next(&mut incoming).await {
            tokio::spawn(async move {
                while let Ok(mut bi) = inc.accept_bi().await {
                    tokio::spawn(async move { while let Ok(Some(_)) = bi.recv_frame().await {} });
                }
            });
        }
    });

    // 长连接：手机侧这条留在它自己的缓存里。
    let mut long = phone
        .connect(server_id, ALPN_CTRL)
        .await
        .expect("long-lived");
    long.send_frame(b"subscribe").await.expect("send");
    tokio::time::sleep(Duration::from_millis(200)).await;
    // 短连接：同一台设备的第二条连接，发一次就整体关掉。
    let mut short = phone_again
        .connect(server_id, ALPN_CTRL)
        .await
        .expect("short");
    short.send_frame(b"hello").await.expect("send");
    short.finish().expect("finish");
    tokio::time::sleep(Duration::from_millis(200)).await;
    drop(short);
    phone_again.close_peer(server_id);
    for _ in 0..50 {
        if server.inbound_live_ids(phone.node_id()).len() == 1 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert_eq!(
        server.inbound_live_ids(phone.node_id()).len(),
        1,
        "短连接关闭后，长连接仍独立存活于入站追踪表且不被覆盖"
    );
    assert!(
        server.path_of(phone.node_id(), ALPN_CTRL).is_some(),
        "入站表隔离后，短连接退出不再让存活的长连接从路径快照消失"
    );

    assert!(
        server.close_peer(phone.node_id()) >= 1,
        "长连接必须被找到并关闭"
    );
    let closed = tokio::time::timeout(Duration::from_secs(5), long.recv_frame())
        .await
        .expect("phone must observe the close of its long-lived connection");
    assert!(closed.is_err() || matches!(closed, Ok(None)), "{closed:?}");
}

/// #2321 upgrade acceptance: on one loopback endpoint pair, a real ctrl
/// `proto` frame round-trips while the same server endpoint serves blobs
/// through the transport's accept loop; a full push → pull → export then
/// agrees on the BLAKE3 content hash and the byte count.
///
/// This exercises the upgraded iroh 1.6.0 endpoint/router and
/// iroh-blobs 0.105.0 fetch+export paths end to end. Everything is driven
/// by real I/O awaits — no `sleep`-based timing gates.
#[tokio::test(flavor = "multi_thread")]
async fn ctrl_roundtrip_and_blob_pull_agree_after_iroh_upgrade() {
    const LEN: usize = 256 * 1024 + 37; // not a 16 KiB multiple: the tail chunk is short

    fn payload() -> Vec<u8> {
        let mut v = Vec::with_capacity(LEN);
        let mut s: u64 = 0x2321_1600_0105_0001;
        while v.len() < LEN {
            s ^= s << 13;
            s ^= s >> 7;
            s ^= s << 17;
            v.extend_from_slice(&s.to_le_bytes());
        }
        v.truncate(LEN);
        v
    }

    let alpns = vec![ALPN_CTRL.to_string(), transport::ALPN_BLOBS.to_string()];
    let server = IrohTransport::bind(TransportConfig::loopback(alpns.clone()))
        .await
        .expect("bind server");
    let client = IrohTransport::bind(TransportConfig::loopback(alpns))
        .await
        .expect("bind client");
    let server_id = client.add_peer(server.local_addr());
    assert_eq!(server_id, server.node_id());

    let dir = tempfile::tempdir().expect("temp dir");

    // The server answers blob fetches through its own `listen` loop (the
    // daemon shape): one endpoint carries ctrl and blobs. This test is a
    // pure loopback fixture, so the gate admits every peer.
    let provider = Blobs::open(&server, &dir.path().join("provider-store"))
        .await
        .expect("open provider store");
    let gate: transport::PeerGate = std::sync::Arc::new(
        |_peer: NodeId| -> std::pin::Pin<Box<dyn std::future::Future<Output = bool> + Send>> {
            Box::pin(async { true })
        },
    );
    provider.attach_to_listener(gate);

    let server_for_task = server.clone();
    let server_task = tokio::spawn(async move {
        let mut incoming = server_for_task.listen().await;
        while let Some(inc) = next(&mut incoming).await {
            assert_eq!(inc.alpn(), ALPN_CTRL);
            tokio::spawn(async move {
                let mut bi = inc.accept_bi().await.expect("accept ctrl bi");
                while let Some(frame) = bi.recv_frame().await.expect("recv ctrl frame") {
                    let req: proto::Req = proto::codec::decode(&frame).expect("decode req");
                    let resp = proto::Resp::ok(
                        req.id,
                        serde_json::json!({ "echo": req.params, "version": "1.6.0" }),
                    );
                    let out = proto::codec::encode(&resp).expect("encode resp");
                    bi.send_frame(&out).await.expect("send resp");
                }
            });
        }
    });

    // (1) Control plane: a real proto frame goes over the upgraded iroh
    // connection and comes back correlated and decoded.
    let mut ctrl = client
        .connect(server_id, ALPN_CTRL)
        .await
        .expect("connect ctrl");
    let req = proto::Req {
        id: "upgrade-2321".into(),
        method: "diag.status".into(),
        params: serde_json::json!({ "iroh": "1.6.0", "blobs": "0.105.0" }),
        ..Default::default()
    };
    ctrl.send_frame(&proto::codec::encode(&req).expect("encode req"))
        .await
        .expect("send ctrl req");
    let frame = ctrl
        .recv_frame()
        .await
        .expect("recv ctrl resp")
        .expect("ctrl stream still open");
    let resp: proto::Resp = proto::codec::decode(&frame).expect("decode resp");
    assert!(resp.ok, "ctrl resp not ok: {resp:?}");
    assert_eq!(resp.id, "upgrade-2321");
    assert_eq!(
        resp.result.as_ref().and_then(|r| r["version"].as_str()),
        Some("1.6.0"),
        "control round-trip must carry the upgraded endpoint's response"
    );

    // (2) Data plane: push the payload into the provider store, then a
    // separate endpoint pulls and exports it over ALPN_BLOBS.
    let data = payload();
    let src = dir.path().join("original.bin");
    std::fs::write(&src, &data).expect("write source");
    let hash = *blake3::hash(&data).as_bytes();
    let ticket = provider.push(hash, &src).await.expect("push blob");
    let (provider_addr, ticket_hash) = Blobs::parse_blob_ticket(&ticket).expect("parse ticket");
    assert_eq!(provider_addr.node_id(), server.node_id());
    assert_eq!(ticket_hash, hash, "ticket carries the pushed hash");

    let rx = Blobs::open(&client, &dir.path().join("rx-store"))
        .await
        .expect("open receiver store");
    let dest = dir.path().join("pulled.bin");
    let pulled = rx.pull(&ticket, &dest).await.expect("pull blob");
    assert_eq!(pulled, hash, "pull returns the verified BLAKE3 hash");

    let pulled_bytes = std::fs::read(&dest).expect("read exported file");
    assert_eq!(
        pulled_bytes.len(),
        LEN,
        "exported byte count must match the source"
    );
    assert_eq!(
        pulled_bytes, data,
        "exported content must be byte-identical"
    );
    assert_eq!(
        *blake3::hash(&pulled_bytes).as_bytes(),
        hash,
        "exported bytes hash back to the ticket hash"
    );
    assert_eq!(
        rx.local_bytes(hash).await.expect("receiver local bytes"),
        LEN as u64,
        "receiver store holds the whole verified blob"
    );

    rx.close().await;
    provider.close().await;
    server_task.abort();
    client.close().await;
    server.close().await;
}

/// #2410 INV-2：回环测试端点必须仅绑定回环地址（127.0.0.1，0 个 0.0.0.0 / [::] 通配监听）。
/// 反证：将 `TransportConfig::loopback` 退回 `bind_addr: None` 或去掉
/// `IrohTransport::bind` 的 `clear_ip_transports()` 后，本用例稳定变红（出现 `[::]` / `0.0.0.0`）。
#[tokio::test]
async fn loopback_binds_only_loopback_sockets() {
    let tp = IrohTransport::bind(TransportConfig::loopback(vec![ALPN_CTRL.to_string()]))
        .await
        .expect("bind loopback");
    let bound = tp.bound_sockets();
    assert!(
        !bound.is_empty(),
        "loopback endpoint must bind at least one socket"
    );
    assert!(
        bound.iter().all(|addr| addr.ip().is_loopback()),
        "loopback endpoint must bind loopback-only sockets, got {bound:?}"
    );
    tp.close().await;
}

/// #2410 INV-3：`TransportConfig::offline` 与 `from_endpoints` 保持 `bind_addr: None`（不锁 127.0.0.1）；
/// 非 macOS CI 上实绑 `offline` 验证允许通配端口。macOS 本地跳过实绑避免单条用例触发防火墙弹窗
/// （见 `docs/decisions/2026-12-16-transport-loopback-bind-localhost.md`「后果」第 2 条；平台判断通过
/// `platform::test_support` 守住 arch-check B.2）。
#[tokio::test]
async fn offline_config_keeps_wildcard_bind_outside_firewall_prompt_hosts() {
    let offline = TransportConfig::offline(vec![ALPN_CTRL.to_string()]);
    assert_eq!(offline.bind_addr, None);
    assert!(!offline.n0_services);
    assert!(offline.relay_urls.is_empty());

    let prod = TransportConfig::from_endpoints(Vec::new(), vec![ALPN_CTRL.to_string()]);
    assert_eq!(prod.bind_addr, None);
    assert!(prod.n0_services);

    if platform::test_support::wildcard_bind_prompts_local_firewall() {
        eprintln!(
            "skipping live wildcard bind check on macOS to avoid local firewall prompt (#2410); verified in Linux/Windows CI"
        );
        return;
    }

    let tp = IrohTransport::bind(offline)
        .await
        .expect("bind offline wildcard");
    let bound = tp.bound_sockets();
    assert!(
        !bound.is_empty(),
        "offline endpoint must bind at least one socket"
    );
    assert!(
        bound.iter().any(|addr| !addr.ip().is_loopback()),
        "offline endpoint must remain reachable beyond loopback, got {bound:?}"
    );
    tp.close().await;
}
