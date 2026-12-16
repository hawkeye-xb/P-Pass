# TransportConfig::loopback 改绑 127.0.0.1 消除 macOS 测试防火墙弹窗

- 状态：已采纳
- 日期：2026-12-16
- 采纳：产品负责人 2026-12-16 拍板建小卡从根解决 macOS 测试防火墙弹窗
- 关联：#2410

## 结论

1. **回环测试默认锁死 `127.0.0.1:0`**：将 `crates/transport/src/iroh_impl.rs` 的 `TransportConfig::loopback(alpns)` 改为默认 `bind_addr: Some(SocketAddr::from(([127, 0, 0, 1], 0)))`。
2. **仅在显式绑定回环 IP 时剥离双栈通配与 UPnP 探测**：在 `IrohTransport::bind` 中，仅当 `cfg.bind_addr` 为 `Some(addr)` 且 `addr.ip().is_loopback()` 时，先调用 `.clear_ip_transports()` 与 `.portmapper_config(PortmapperConfig::Disabled)` 再调用 `.bind_addr(addr)`，彻底消除 `0.0.0.0`、`[::]` 与 SSDP 组播监听；正式版（`None` 或 `0.0.0.0:41145`）行为零改变。
3. **局域网离线模式显式解耦**：新增 `TransportConfig::offline(alpns)`（`n0_services: false`、`bind_addr: None`），令 `crates/transport/src/mobile_ffi.rs` 中 `CtrlClient::bind` 的 `config.offline == true` 分支改用 `TransportConfig::offline`，防止纯局域网手机连电脑被误锁到 `127.0.0.1`。`TransportConfig::from_endpoints` 保持不变。

## 背景

1. **现象与现场（#2410）**：`TransportConfig::loopback` 将 `bind_addr` 设为 `None`，导致 `crates/transport` 与 `crates/daemon` 的所有本地集成测试都绑定全部网卡通配端口。在启用 macOS 应用防火墙（`socketfilterfw`）的本机编译运行 `cargo nextest` 时，每次重编译生成带新随机哈希后缀的 ad-hoc 签名测试二进制（如 `flow_awake-*`），系统连续弹出 20 余次入站放行弹窗并打断运行。
2. **Step 0A 源码核查（`iroh = "1.6.0"` / `portmapper = "0.20.2"` / `igd-next = "0.18.0"`）**：仅把 `bind_addr` 设为 `127.0.0.1:0` 不足以消灭通配套接字，根因共有三处：
   - **默认双栈通配传输**：`Endpoint::builder(presets::Minimal)` 调用 `Builder::empty()`（`iroh-1.6.0/src/endpoint.rs:183-200`），预装 `default_ipv4()`（`0.0.0.0:0`）和 `default_ipv6()`（`[::]:0`）。
   - **单设 `bind_addr` 仍留 IPv6 通配**：`Transports::bind`（`iroh-1.6.0/src/socket/transports.rs:198-219`）只替换同地址族默认路由，单设 `127.0.0.1:0` 仍残留 `[::]:0`（`iroh` 单测 `test_bind_addr_no_clear` 验证了会绑定 2 个套接字）。必须配合 `.clear_ip_transports()` 才仅绑 1 个 `127.0.0.1:<port>`（对应 `test_bind_addr_clear`）。
   - **隐式 `portmapper`（UPnP/SSDP）通配套接字**：`crates/transport/Cargo.toml` 启用 `iroh` 默认特性（含 `portmapper`），且 `Builder::empty()` 默认开启 `PortmapperConfig::Enabled {}`。`EndpointInner::bind`（`iroh-1.6.0/src/socket.rs:950-964`）对任何已绑定 IPv4 端口（含 `127.0.0.1`，未跳过回环）均会调用 `port_mapper.update_local_port(non_zero_port)`，随后 `portmapper-0.20.2/src/lib.rs:593-695` 触发 `Mapping::new_upnp` → `igd-next-0.18.0/src/aio/tokio.rs:129` 绑定 `0.0.0.0:0`（`SearchOptions::default()`，`options.rs:54`）并向 `239.255.255.250:1900` 发送 SSDP 组播。该套接字不出现在 `Endpoint::bound_sockets()` 中，但会被 macOS `socketfilterfw` 捕获弹窗（`iroh-1.6.0/src/portmapper.rs:28-31` 文档亦明确注明 macOS 下可用 `PortmapperConfig::Disabled` 规避防火墙弹窗）。
3. **Step 0A 单二进制本机实证结果**：
   - 在本机开启 macOS 防火墙（`State = 1`、stealth mode on、当前工作区白名单 `0 entries`）下，临时对 `loopback()` 应用 `127.0.0.1:0` + `clear_ip_transports()` + `PortmapperConfig::Disabled`，编译生成全新 ad-hoc 签名测试二进制（`Signature=adhoc`，`flags=0x20002(adhoc,linker-signed)`，`transport --test loopback`）。
   - 探针绑定服务端与客户端两个端点并等待 2 秒后检查：
     - `bound_sockets()` 返回服务端 `[127.0.0.1:58796]`、客户端 `[127.0.0.1:65354]`，各仅 1 个回环地址；
     - `lsof -nP -i -a -p <pid>` 仅列出上述 2 个 `IPv4 UDP 127.0.0.1` 套接字，**0 个** `0.0.0.0` / `*:*` / `[::]` 通配监听；
     - 运行全部 7 条 `loopback` 测试（含 1000 条控制面消息及 `iroh-blobs` 推拉导出）全绿通过（`7 passed; 0 failed`），`socketfilterfw` 系统日志（含 `--info --debug`）与 `--listapps` 均为 **0 条事件、0 次弹窗、0 条新增白名单**。
4. **回环地址发现与分类兼容性**：`iroh-1.6.0/src/socket.rs:1979-1985` 会将非通配的显式绑定地址（`127.0.0.1:<port>`）直接写入 `direct_addrs`（且不再展开本机局域网/VPN IP），`crates/transport/src/conninfo.rs:130` 也将 `v4.is_loopback()` 判为 `PathKind::Lan`，因此本地 `local_addr()` / `connect()` / `iroh-blobs` 链路完全自足。
5. **局域网复用风险**：`crates/transport/src/mobile_ffi.rs:1017-1021` 的 `CtrlConfig.offline` 文档注明兼用于「tests, LAN-only」，当前直接调用 `TransportConfig::loopback(alpns)`。若直接改绑 `loopback()` 而不拆分，将导致纯局域网手机端连电脑误锁 `127.0.0.1`。

## 决定

1. **`crates/transport/src/iroh_impl.rs` 拆分 `loopback` 与 `offline`，并在回环绑定时收口传输与端口映射**：
   - `TransportConfig::loopback(alpns: Vec<String>)`：保持 `relay_urls: Vec::new()`、`n0_services: false`、`secret_key: None`，将 `bind_addr` 设为 `Some(SocketAddr::from(([127, 0, 0, 1], 0)))`。
   - 新增 `TransportConfig::offline(alpns: Vec<String>)`：`relay_urls: Vec::new()`、`n0_services: false`、`secret_key: None`、`alpns`、`bind_addr: None`，供需要跨机直连但禁用 n0 公网服务的场景（如纯局域网）使用。
   - `TransportConfig::from_endpoints(relay_urls, alpns)`：保持原样（`n0_services: true`、`bind_addr: None`），零改动。
   - `IrohTransport::bind(cfg)`：在 `if let Some(addr) = cfg.bind_addr` 分支内，仅当 `addr.ip().is_loopback()` 时先执行 `builder = builder.clear_ip_transports().portmapper_config(iroh::endpoint::PortmapperConfig::Disabled)`，再调用 `builder.bind_addr(addr)`。当 `bind_addr` 为 `None` 或非回环地址（如 `crates/daemon/src/main.rs:697-703` 的 `0.0.0.0:41145`）时，完整保留默认双栈与 `portmapper`。
   - 新增公开方法 `IrohTransport::bound_sockets(&self) -> Vec<SocketAddr>`，内部转发 `self.ep.bound_sockets()`，不向 crate 外暴露任何 `iroh` 类型（守住架构红线 B.1）。
2. **`crates/transport/src/mobile_ffi.rs` 解耦 `CtrlConfig.offline`**：
   - 将 `CtrlClient::bind`（`crates/transport/src/mobile_ffi.rs:1017-1021`）中 `if config.offline { TransportConfig::loopback(alpns) }` 改为调用 `TransportConfig::offline(alpns)`（可抽为纯映射辅助函数以支持零副作用单测）。
3. **收口存量测试夹具与既有临时补丁**：
   - 4 处手写 `TransportConfig { bind_addr: None, .. }` 的本地离线/本地中继测试夹具（`crates/transport/src/provider.rs:1538`、`crates/transport/tests/media_import.rs:189`、`crates/transport/tests/android_provider.rs:715,743,860`、`crates/daemon/tests/provider_relay.rs:111`）改为基于 `..TransportConfig::loopback(...)` 构造，避免继续在测试中绑定 `0.0.0.0` / `[::]`；
   - 3 处既有 `loopback_v4()` 局部补丁（`crates/transport/src/blobs.rs:1281`、`crates/transport/src/video_stream.rs:1442`、`crates/transport/tests/video_stream_regression.rs:14`）随 `loopback()` 到位后可直接化简复用 `TransportConfig::loopback(...)`；
   - 1 处绕过 `IrohTransport::bind` 直接调用 `iroh::Endpoint::builder(iroh::endpoint::presets::Minimal).bind()` 构造的测试端点（`crates/transport/tests/blobs_authz.rs:170`），在 Step 1 代码 PR 中一并改为回环绑定（`clear_ip_transports()` + `PortmapperConfig::Disabled` + `127.0.0.1:0`），避免 `crates/transport` 残余通配套接字。
4. **`#2410` 验收与反证矩阵（`INV-1..4`）**：
   - `INV-1`（E3，本 ADR 已完成）：Step 0A 实证单二进制仅监听 `127.0.0.1`、0 通配端口、macOS 开启防火墙 0 弹窗。
   - `INV-2`（E2）：在 `crates/transport/tests/loopback.rs` 新增集成测试，断言 `IrohTransport::bind(TransportConfig::loopback(...))` 返回的 `bound_sockets()` 非空且每项均满足 `addr.ip().is_loopback()`（覆盖无 `0.0.0.0` / `[::]` 通配）；**撤销反证**：若将 `loopback()` 退回 `bind_addr: None` 或去掉 `clear_ip_transports()`，该测试稳定变红。
   - `INV-3`（E1/E2）：单测验证 `TransportConfig::from_endpoints`、`TransportConfig::offline` 以及 `CtrlClient::bind` 在 `CtrlConfig { offline: true, .. }` 下映射出的配置均为 `bind_addr == None`（不锁 `127.0.0.1`），且绑定后 `bound_sockets()` 不受 `is_loopback()` 限制。
   - `INV-4`（E1）：三端全量 CI（Linux / Windows / macOS）通过，`just ci-docs`、`cargo clippy --workspace --all-targets --all-features -- -D warnings` 与 `cargo nextest run` 全绿（其中 Linux CI 按 `.github/workflows/ci-rust.yml:362` 运行 `cargo nextest run --all-features`，Windows / macOS 按各自平台参数运行）。

## 理由

- **第一性原理**：回环测试的通信边界是本机 `127.0.0.1` 进程内/进程间互连，既不需要向外部网卡与局域网广播自身端口，也不需要向家用路由器发起 UPnP/SSDP 端口映射探测。把监听面与探测面收口在回环接口上，才会在内核入口处被 `socketfilterfw` 视为纯本地环回而不触发入站放行提示。
- **业界标准与对齐**：网络库与 QUIC 协议栈的单元/集成测试标准实践是显式绑定 loopback 接口（`127.0.0.1:0`）并关闭外部地址发现与 NAT 端口映射；`iroh 1.6.0` 官方在 `Builder::bind_addr` 文档及 `portmapper.rs` 文档中也明确推荐 `clear_ip_transports()` + `bind_addr("127.0.0.1:0")` + `PortmapperConfig::Disabled` 的组合。我们在不修改上游库且不影响生产默认行为的前提下，精准对齐了该标准用法。

## 后果

- **正面影响**：
  - 消除 macOS 开启应用防火墙下运行 Rust 联网测试产生的大量未签名二进制放行弹窗，恢复本机无人工值守测试流；
  - `loopback` 测试不再暴露局域网 IP、不再受 VPN / Tailscale 虚拟网卡或跨网卡路由干扰，测试稳定性提升；
  - `CtrlConfig.offline` 通过 `TransportConfig::offline` 与纯回环测试解耦，确保纯局域网直连能力不受影响。
- **代价与不再覆盖的范围**：
  - 所有使用 `TransportConfig::loopback` 的测试不再覆盖 IPv6（`[::]`）套接字绑定路径与 `portmapper`（UPnP/SSDP）逻辑；这两部分能力由生产形态构造（`from_endpoints` / `offline`）与专项回归测试承担。
  - 若后续新增测试刻意用 `TransportConfig::offline` 或 `from_endpoints` 并在 macOS 本地跑入站连接，仍会正常绑定通配地址并受系统防火墙策略约束（属预期行为）。

## 备选

1. **仅给 `TransportConfig::loopback` 设 `bind_addr = Some(127.0.0.1:0)`，不调 `clear_ip_transports()` 与 `PortmapperConfig::Disabled`**：不采纳。`iroh 1.6.0` 默认预置 `default_ipv6()`（`[::]:0`）且 `EndpointInner::bind` 会为任意非零 IPv4 端口触发 `igd-next` 绑定 `0.0.0.0:0` 发送 SSDP 组播，无法真正做到 0 通配端口与 0 防火墙弹窗。
2. **在 `IrohTransport::bind` 对所有 `Some(bind_addr)` 无条件调用 `clear_ip_transports()` 与禁用 `portmapper`**：不采纳。桌面守护进程生产启动路径（`crates/daemon/src/main.rs`）会向 `from_endpoints` 传入配置中的 `bind_addr`（默认 `0.0.0.0:41145`），无条件清理会抹掉默认 IPv6 双栈与路由器端口映射能力，削弱正式版直连率。
3. **保留 `CtrlConfig.offline` 复用 `TransportConfig::loopback`**：不采纳。`CtrlConfig.offline` 兼用于纯局域网（LAN-only）手机端直连电脑，改绑 `127.0.0.1` 会导致跨设备局域网拨号彻底失效。
4. **在本机使用自签证书给测试二进制签名或脚本批量写 `socketfilterfw` 白名单**：不采纳。Cargo 每次改动都会重新生成带新哈希的二进制，批量修改系统防火墙数据库既污染宿主机安全状态、又对新接入机器与并行工作区无效，属于掩盖症状而非根治。
