//! testclient — integration-test harness for the P-Pass daemon (T-005).
//!
//! Skeleton card: argument parsing + human-readable "daemon unreachable"
//! errors. Real flows land with the P3 cards:
//! pair (T-031) · backup (T-032) · browse (T-033) · revoke-check (T-030).

use clap::{Parser, Subcommand};

#[derive(Parser)]
#[command(name = "testclient", about = "P-Pass daemon 集成测试客户端", version)]
struct Cli {
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// 配对流程测试：扫码令牌 → PairRequest → 等待确认（T-031 实装）
    Pair {
        /// ppf://pair?node=<hex>&t=<token> 配对串（daemon 启动时打印）
        #[arg(long)]
        token: Option<String>,
        /// 报给存储端看的设备名
        #[arg(long, default_value = "testclient")]
        name: String,
        /// 身份密钥文件（不存在则生成；配对后 backup/browse 用同一身份）
        #[arg(long, default_value = "testclient.key")]
        identity: String,
    },
    /// 备份剧本：推送 N 个文件走 manifest→missing→接收→commit（T-032 实装）
    Backup {
        /// 模拟推送的文件数
        #[arg(long, default_value = "500")]
        files: u32,
        /// 存储端 NodeId（64 位 hex，daemon 启动时打印）
        #[arg(long)]
        node: String,
        /// 身份密钥文件
        #[arg(long, default_value = "testclient.key")]
        identity: String,
        /// 每个文件的字节数（T-070 大文件剧本）：生成稀疏文件（全零，
        /// seek 定位零实际磁盘占用），流式哈希，跨运行 hash 确定 → 幂等保留
        #[arg(long)]
        file_size: Option<u64>,
    },
    /// 浏览剧本：分页遍历时间线 + 拉取缩略图校验（T-033 实装）
    Browse {
        /// 每页条数
        #[arg(long, default_value = "200")]
        limit: u32,
        /// 存储端 NodeId（64 位 hex，daemon 启动时打印）
        #[arg(long)]
        node: String,
        /// 身份密钥文件
        #[arg(long, default_value = "testclient.key")]
        identity: String,
    },
    /// 吊销验证：以未配对/已吊销身份连接，期望 not_authorized（T-030 实装）
    RevokeCheck {
        /// 存储端 NodeId（64 位 hex，daemon 启动时打印）
        #[arg(long)]
        node: String,
        /// 身份密钥文件
        #[arg(long, default_value = "testclient.key")]
        identity: String,
    },
}

fn main() {
    let cli = Cli::parse();
    let code = match cli.cmd {
        Cmd::Pair {
            token: Some(qr),
            name,
            identity,
        } => run_async(pair(&qr, &name, &identity)),
        Cmd::Pair { token: None, .. } => {
            eprintln!("缺少 --token：把 daemon 启动时打印的 ppf://pair?... 串传进来。");
            1
        }
        Cmd::Backup {
            files,
            node,
            identity,
            file_size,
        } => run_async(backup(files, &node, &identity, file_size)),
        Cmd::Browse {
            limit,
            node,
            identity,
        } => run_async(browse(limit, &node, &identity)),
        Cmd::RevokeCheck { node, identity } => run_async(revoke_check(&node, &identity)),
    };
    std::process::exit(code);
}

/// T-033 剧本：分页遍历时间线（校验无重漏）+ 抽查缩略图可解码。
async fn browse(limit: u32, node: &str, identity: &str) -> anyhow::Result<String> {
    let daemon: transport::NodeId = node
        .parse()
        .map_err(|_| anyhow::anyhow!("--node 不是合法的 64 位 hex NodeId：{node}"))?;
    let tp = bind_endpoint(identity).await?;
    load_daemon_addr(identity, &tp, daemon);

    let call = |method: &str, params: serde_json::Value| {
        let tp = tp.clone();
        let method = method.to_string();
        async move {
            let mut stream = connect_ctrl(&tp, daemon).await?;
            let req = proto::Req {
                id: method.clone(),
                method,
                params,
                ..Default::default()
            };
            roundtrip(&mut stream, &req).await
        }
    };

    let mut seen = std::collections::HashSet::new();
    let mut cursor: Option<String> = None;
    let mut first_hash: Option<String> = None;
    loop {
        let q = proto::TimelineQuery {
            cursor,
            limit,
            ..Default::default()
        };
        let resp = call("timeline.page", serde_json::to_value(&q)?).await?;
        anyhow::ensure!(resp.ok, "timeline.page 被拒：{:?}", resp.error);
        let page: proto::TimelinePage = serde_json::from_value(resp.result.unwrap_or_default())?;
        for item in &page.items {
            anyhow::ensure!(
                seen.insert(item.hash.clone()),
                "分页出现重复：{}",
                item.hash
            );
            first_hash.get_or_insert_with(|| item.hash.clone());
        }
        match page.next {
            Some(c) => cursor = Some(c),
            None => break,
        }
    }

    let mut thumb_note = "（库为空，未抽查缩略图）".to_string();
    if let Some(hash) = first_hash {
        let t = proto::ThumbGet {
            hash: hash.clone(),
            size: proto::ThumbSize::S256,
        };
        let resp = call("thumb.get", serde_json::to_value(&t)?).await?;
        anyhow::ensure!(resp.ok, "thumb.get 失败：{:?}", resp.error);
        let data: proto::ThumbData = serde_json::from_value(resp.result.unwrap_or_default())?;
        anyhow::ensure!(!data.jpeg_base64.is_empty(), "缩略图为空");
        thumb_note = format!("抽查缩略图 {} … OK", &hash[..8]);
    }

    use transport::Transport as _;
    let conn = tp.conn_info(daemon);
    let path_note = match conn.path {
        Some(p) => format!("连接路径 {:?}，RTT {}ms", p, conn.rtt_ms),
        None => "无活跃连接".to_string(),
    };
    Ok(format!(
        "✅ 浏览完成：时间线共 {} 项，分页无重复；{}；{}",
        seen.len(),
        thumb_note,
        path_note
    ))
}

/// Run one async scenario to completion; success message on stdout.
fn run_async(fut: impl std::future::Future<Output = anyhow::Result<String>>) -> i32 {
    let rt = match tokio::runtime::Runtime::new() {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("无法启动异步运行时：{e}");
            return 1;
        }
    };
    match rt.block_on(fut) {
        Ok(msg) => {
            println!("{msg}");
            0
        }
        Err(e) => {
            eprintln!("失败：{e:#}");
            1
        }
    }
}

/// T-031 剧本：解析 QR 串 → 连接存储端 → PairRequest → 等 owner 确认。
async fn pair(qr: &str, name: &str, identity: &str) -> anyhow::Result<String> {
    // 解析与 iOS 绑定共用 transport::parse_pair_link（新 &r= / 旧 &a= / 只有 node+token）。
    let link =
        transport::parse_pair_link(qr).map_err(|e| anyhow::anyhow!("配对串无法解析：{e}"))?;
    let (daemon, token) = (link.node_id, link.token);

    let tp = bind_endpoint(identity).await?;
    // QR 自带地址：扫码即连，不依赖任何发现服务。
    tp.add_peer(link.peer_addr.clone());
    // #1118：与手机同一套口令与编码——令牌按 hex 解成字节，A = 本机 NodeId，B = 二维码里的电脑。
    let token = token.trim().to_string();
    let token_bytes = unhex(&token).ok_or_else(|| anyhow::anyhow!("配对令牌不是 hex：{token}"))?;
    let code = pair_pake::generate_code().map_err(|e| anyhow::anyhow!("生成验证码失败：{e}"))?;
    let (phone, msg_a) =
        pair_pake::PhoneStart::start(&code, &token_bytes, tp.node_id().0, daemon.0)
            .map_err(|e| anyhow::anyhow!("PAKE 起步失败：{e}"))?;
    let mut phone = Some(phone);
    let mut check: Option<(pair_pake::PhoneConfirm, String)> = None;
    let mut stream = connect_ctrl(&tp, daemon).await?;
    let req = proto::Req {
        id: "pair".into(),
        method: "pair.request".into(),
        params: serde_json::to_value(proto::PairRequest {
            token,
            device_name: name.into(),
            role: "member".into(),
            // #1050：daemon 只认「先回执、再轮询 pair.status」这一种配对形状。
            ack_then_poll: true,
            pake_a: hex(&msg_a),
        })?,
        ..Default::default()
    };
    let resp = roundtrip(&mut stream, &req).await?;
    if let Some(err) = resp.error {
        anyhow::bail!(
            "配对被拒绝（{} / {}）——令牌过期、已用过，或 owner 拒绝了。",
            err.code(),
            err.reason()
        );
    }
    let submitted: proto::PairSubmitted = serde_json::from_value(resp.result.unwrap_or_default())?;
    // 只在申请被收下后才给出验证码（与手机一致）；宿主脚本从这一行读码去电脑上确认。
    println!("PAIR_CODE={code} node={}", tp.node_id());
    println!("已发送配对请求：在存储端输入验证码 {code}……");
    use std::io::Write as _;
    let _ = std::io::stdout().flush();
    let deadline = std::time::Instant::now()
        + std::time::Duration::from_millis(submitted.ttl_ms.max(0) as u64 + 5_000);
    let accepted = loop {
        let poll = proto::Req {
            id: "pair-status".into(),
            method: "pair.status".into(),
            params: serde_json::to_value(proto::PairStatusRequest {
                request_id: submitted.request_id.clone(),
            })?,
            ..Default::default()
        };
        // #1123：一条流一个请求（daemon ctrl 契约；roundtrip 发完即半关发送端）——每次轮询新开一条。
        let mut stream = connect_ctrl(&tp, daemon).await?;
        let reply = roundtrip(&mut stream, &poll).await?;
        if let Some(err) = reply.error {
            anyhow::bail!("查询配对结果失败（{} / {}）", err.code(), err.reason());
        }
        let status: proto::PairStatusReply =
            serde_json::from_value(reply.result.unwrap_or_default())?;
        // 业主输完码：电脑回 pake_b → 本机 finish 出 cA，发 pair.confirm（回复丢了就下一轮重发同一个 cA）。
        let status = match (&status.pake_b, phone.take()) {
            (Some(pake_b), Some(start)) => {
                let msg_b = unhex(pake_b).ok_or_else(|| anyhow::anyhow!("pake_b 不是 hex"))?;
                let (c, confirm_a) = start
                    .finish(&msg_b)
                    .map_err(|e| anyhow::anyhow!("电脑的 PAKE 消息无效：{e}"))?;
                check = Some((c, hex(&confirm_a)));
                pair_confirm(
                    &tp,
                    daemon,
                    &submitted.request_id,
                    &check.as_ref().unwrap().1,
                )
                .await?
            }
            (_, start) => {
                phone = start;
                match (&check, status.state) {
                    (Some((_, confirm_a)), proto::PairStatusState::Pending) => {
                        pair_confirm(&tp, daemon, &submitted.request_id, confirm_a).await?
                    }
                    _ => status,
                }
            }
        };
        match status.state {
            proto::PairStatusState::Accepted => {
                // 电脑也得证明它知道这个码，否则不认这次加入。
                let (c, _) = check
                    .take()
                    .ok_or_else(|| anyhow::anyhow!("未交换验证码就被接受"))?;
                let confirm_b = status
                    .confirm_b
                    .as_deref()
                    .and_then(unhex)
                    .ok_or_else(|| anyhow::anyhow!("电脑没有给出密钥确认"))?;
                c.verify(&confirm_b)
                    .map_err(|e| anyhow::anyhow!("电脑的密钥确认不对：{e}"))?;
                break status.accepted.unwrap_or_default();
            }
            proto::PairStatusState::Pending if std::time::Instant::now() < deadline => {
                tokio::time::sleep(std::time::Duration::from_millis(1_000)).await;
            }
            proto::PairStatusState::Failed => anyhow::bail!("验证码不对，这次申请已作废。"),
            other => anyhow::bail!("配对被拒绝（{other:?}）——令牌过期、已用过，或 owner 拒绝了。"),
        }
    };
    // 存储端地址存进 sidecar——backup/browse 等后续命令免发现服务.
    let _ = std::fs::write(
        format!("{identity}.daemon"),
        format!("{daemon}\n{}\n", link.peer_addr),
    );
    Ok(format!(
        "✅ 配对成功：已加入「{}」。本机 NodeId: {}",
        accepted.storage_device_name,
        tp.node_id()
    ))
}

/// #1118：把本机的密钥确认交给电脑；码错是终局（`pair_code_wrong`）。
async fn pair_confirm(
    tp: &transport::IrohTransport,
    daemon: transport::NodeId,
    request_id: &str,
    confirm_a: &str,
) -> anyhow::Result<proto::PairStatusReply> {
    let req = proto::Req {
        id: "pair-confirm".into(),
        method: "pair.confirm".into(),
        params: serde_json::to_value(proto::PairConfirmRequest {
            request_id: request_id.into(),
            confirm_a: confirm_a.into(),
        })?,
        ..Default::default()
    };
    let mut stream = connect_ctrl(tp, daemon).await?;
    let reply = roundtrip(&mut stream, &req).await?;
    if let Some(err) = reply.error {
        if *err.reason() == proto::Reason::PairCodeWrong {
            anyhow::bail!("验证码不对，这次申请已作废。");
        }
        anyhow::bail!("提交验证结果失败（{} / {}）", err.code(), err.reason());
    }
    Ok(serde_json::from_value(reply.result.unwrap_or_default())?)
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn unhex(s: &str) -> Option<Vec<u8>> {
    if !s.len().is_multiple_of(2) {
        return None;
    }
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(s.get(i..i + 2)?, 16).ok())
        .collect()
}

/// T-032 剧本：生成 N 个混合文件（每 10 个 1 个重复内容），本机作为
/// blobs 提供方，走 begin → manifest → missing → commit 全链。
async fn backup(
    files: u32,
    node: &str,
    identity: &str,
    file_size: Option<u64>,
) -> anyhow::Result<String> {
    let daemon: transport::NodeId = node
        .parse()
        .map_err(|_| anyhow::anyhow!("--node 不是合法的 64 位 hex NodeId：{node}"))?;
    let dir = tempfile::tempdir()?;

    let tp = bind_endpoint(identity).await?;
    load_daemon_addr(identity, &tp, daemon);
    let mut blobs = transport::Blobs::open(&tp, &dir.path().join("blobs")).await?;
    blobs.serve();

    // 生成语料：确定性伪随机内容，每 10 个复用前一个的内容（去重演示）。
    // `--file-size` 时（T-070 大文件剧本）：稀疏文件（seek 定位，零实际磁盘
    // 占用），全零内容 → 跨运行 hash 确定 → 幂等去重语义保留；流式哈希不整读入内存。
    let mut items = Vec::new();
    let mut s: u64 = 0x5EED_2026_0730_0005;
    let mut prev: Vec<u8> = Vec::new();
    for i in 0..files {
        let (hash, name, path): ([u8; 32], String, std::path::PathBuf) =
            if let Some(size) = file_size {
                let name = format!("BIG_{i:04}.bin");
                let path = dir.path().join(&name);
                let f = std::fs::File::create(&path)?;
                f.set_len(size)?; // 稀疏：文件逻辑大小 size，实际磁盘 ~0
                let mut f = std::fs::File::open(&path)?;
                let mut hasher = blake3::Hasher::new();
                hasher.update_reader(&mut f)?;
                let hash = *hasher.finalize().as_bytes();
                (hash, name, path)
            } else {
                let content = if i > 0 && i % 10 == 0 {
                    prev.clone()
                } else {
                    let mut v = i.to_le_bytes().to_vec();
                    // ~16KB/文件（2048×8B）：dogfood 50 文件 ≈ 800KB 无感，
                    // 但 disk_full 剧本 500 文件 ≈ 8MB > 6MB tmpfs——故障必然触发
                    // （T-070b：判据不再依赖"恰好放不下"的巧合）。
                    for _ in 0..2048 {
                        s ^= s << 13;
                        s ^= s >> 7;
                        s ^= s << 17;
                        v.extend_from_slice(&s.to_le_bytes());
                    }
                    v
                };
                let hash = *blake3::hash(&content).as_bytes();
                let name = format!("IMG_{i:04}.jpg");
                let path = dir.path().join(&name);
                std::fs::write(&path, &content)?;
                // prev 只在小文件分支维护（供第 10 个文件去重）。大文件分支
                // 绝不能把 2-4GB 稀疏文件读进内存（T-070b：streaming-hash 设计
                // 被这行 `std::fs::read` 推翻）。失败直接传播，不 unwrap_or_default。
                prev = std::fs::read(&path)?;
                (hash, name, path)
            };
        let hash_hex: String = hash.iter().map(|b| format!("{b:02x}")).collect();
        blobs.import(hash, &path).await?;
        items.push(proto::BackupItem {
            hash: hash_hex,
            file_name: name,
            media_type: "image/jpeg".into(),
        });
    }

    let call = |method: &str, params: serde_json::Value| {
        let tp = tp.clone();
        let method = method.to_string();
        async move {
            let mut stream = connect_ctrl(&tp, daemon).await?;
            let req = proto::Req {
                id: method.clone(),
                method,
                params,
                ..Default::default()
            };
            roundtrip(&mut stream, &req).await
        }
    };

    let resp = call("backup.begin", serde_json::Value::Null).await?;
    anyhow::ensure!(resp.ok, "backup.begin 被拒：{:?}", resp.error);
    let manifest = proto::BackupManifest {
        hashes: vec![],
        items,
        provider: Some(tp.local_addr().to_string()),
    };
    let resp = call("backup.manifest", serde_json::to_value(&manifest)?).await?;
    anyhow::ensure!(resp.ok, "backup.manifest 失败：{:?}", resp.error);
    let missing: proto::BackupMissing = serde_json::from_value(resp.result.unwrap_or_default())?;
    println!(
        "清单 {} 个文件，存储端缺 {} 个，开始传输……",
        files,
        missing.hashes.len()
    );
    // commit 幂等（已入库的跳过、部分传的续传），失败自动重试——真实
    // 客户端就该这样：弱网、跨 NAT 打洞偶发超时不该甩给用户手动重跑
    // （同机冒烟实测抓到的健壮性缺口）。Android 执行器 T-054 同此语义。
    let commit = serde_json::to_value(&proto::BackupCommit {
        generation: Some(files as i64),
    })?;
    let mut last_err = None;
    for attempt in 1..=4 {
        let resp = call("backup.commit", commit.clone()).await?;
        match resp.error {
            None => {
                return Ok(format!(
                    "✅ 备份完成：{} 个文件（含重复内容），存储端实收 {} 个新 blob，水位已推进。{}",
                    files,
                    missing.hashes.len(),
                    if attempt > 1 {
                        format!("（第 {attempt} 次尝试成功）")
                    } else {
                        String::new()
                    }
                ));
            }
            Some(err) => {
                println!(
                    "传输第 {attempt} 次未完成（{}），自动重试续传……",
                    err.reason()
                );
                last_err = Some(err);
                tokio::time::sleep(std::time::Duration::from_secs(2)).await;
            }
        }
    }
    let err = last_err.expect("loop ran at least once");
    anyhow::bail!(
        "备份多次未完成（{} / {}），请检查网络后重试。",
        err.code(),
        err.reason()
    )
}

/// 配对时存下的存储端地址（`<identity>.daemon`）——加载后 connect
/// 不依赖任何发现服务。
fn load_daemon_addr(identity: &str, tp: &transport::IrohTransport, node: transport::NodeId) {
    let Ok(content) = std::fs::read_to_string(format!("{identity}.daemon")) else {
        return;
    };
    let mut lines = content.lines();
    let (Some(saved_node), Some(addr)) = (lines.next(), lines.next()) else {
        return;
    };
    if saved_node.trim() != node.to_string() {
        return; // 不是同一台存储端，别乱加
    }
    if let Ok(a) = saved_node.trim().parse::<transport::NodeId>() {
        let _ = a; // node 合法性顺带校验
    }
    if let Ok(peer) = addr.trim().parse::<transport::PeerAddr>() {
        tp.add_peer(peer);
    }
}

/// 持久身份：密钥文件存在则复用，否则生成并写入——配对得到的授权
/// 属于这个身份，backup/browse 必须用同一把钥匙。
async fn bind_endpoint(identity: &str) -> anyhow::Result<transport::IrohTransport> {
    let key: [u8; 32] = match std::fs::read(identity) {
        Ok(bytes) if bytes.len() == 32 => {
            let mut k = [0u8; 32];
            k.copy_from_slice(&bytes);
            k
        }
        _ => {
            let mut k = [0u8; 32];
            getrandom::fill(&mut k).map_err(|e| anyhow::anyhow!("系统随机数不可用：{e}"))?;
            std::fs::write(identity, k)?;
            println!("已生成新身份密钥：{identity}");
            k
        }
    };
    let mut cfg = transport::TransportConfig::from_endpoints(
        Vec::new(),
        vec![transport::ALPN_CTRL.into(), transport::ALPN_BLOBS.into()],
    );
    cfg.secret_key = Some(key);
    transport::IrohTransport::bind(cfg)
        .await
        .map_err(|e| anyhow::anyhow!("绑定本机端点失败：{e}"))
}

async fn connect_ctrl(
    tp: &transport::IrohTransport,
    daemon: transport::NodeId,
) -> anyhow::Result<transport::BiStream> {
    use transport::Transport as _;
    tp.connect(daemon, transport::ALPN_CTRL)
        .await
        .map_err(|e| anyhow::anyhow!("连接存储端失败（它在线吗？）：{e}"))
}

/// Send one request, half-close, read the one response.
async fn roundtrip(
    stream: &mut transport::BiStream,
    req: &proto::Req,
) -> anyhow::Result<proto::Resp> {
    let frame = proto::codec::encode(req)?;
    stream
        .send_frame(&frame)
        .await
        .map_err(|e| anyhow::anyhow!("发送请求失败：{e}"))?;
    stream.finish().ok();
    let frame = stream
        .recv_frame()
        .await
        .map_err(|e| anyhow::anyhow!("等待响应失败：{e}"))?
        .ok_or_else(|| anyhow::anyhow!("存储端没有回应就关闭了流"))?;
    Ok(proto::codec::decode(&frame)?)
}

async fn revoke_check(node: &str, identity: &str) -> anyhow::Result<String> {
    let daemon: transport::NodeId = node
        .parse()
        .map_err(|_| anyhow::anyhow!("--node 不是合法的 64 位 hex NodeId：{node}"))?;

    let tp = bind_endpoint(identity).await?;
    load_daemon_addr(identity, &tp, daemon);
    let mut stream = connect_ctrl(&tp, daemon).await?;
    let req = proto::Req {
        id: "revoke-check".into(),
        method: "timeline.page".into(),
        params: serde_json::Value::Null,
        ..Default::default()
    };
    let resp = roundtrip(&mut stream, &req).await?;

    match resp.error {
        Some(err) if err.code() == proto::codes::NOT_AUTHORIZED => Ok(format!(
            "✅ 授权检查点在岗：本机被正确拒绝（{}）。吊销/未配对语义生效。",
            err.reason()
        )),
        Some(err) => anyhow::bail!(
            "收到了错误但不是 NOT_AUTHORIZED：{} / {}",
            err.code(),
            err.reason()
        ),
        None => anyhow::bail!("存储端竟然放行了未授权设备的浏览请求——检查点失守！"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::CommandFactory;

    #[test]
    fn help_lists_all_four_subcommands() {
        let cmd = Cli::command();
        let names: Vec<_> = cmd.get_subcommands().map(|c| c.get_name()).collect();
        for expected in ["pair", "backup", "browse", "revoke-check"] {
            assert!(names.contains(&expected), "missing subcommand {expected}");
        }
        assert_eq!(names.len(), 4);
    }

    #[test]
    fn cli_definition_is_consistent() {
        Cli::command().debug_assert();
    }
}
