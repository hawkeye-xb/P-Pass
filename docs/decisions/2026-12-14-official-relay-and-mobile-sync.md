# 官方自建中继、手机双通道同步（#535）、三层体验与 SLO 运维方案（#1144）

- 状态：提议
- 日期：2026-12-14
- 关联：#535（手机端双通道同步中继配置）、#1144（官方中继 SLO、监控告警与事故流程）、#1270（中继作用域过滤）

## 结论

围绕官方自建中继就位、#535 手机端双通道同步及 #1144 运维保障，按以下 6 条主线落地（与暂缓中的 `2026-12-02-lan-only-foundation-and-region-defaults.md` 正交兼容）：

1. **方向 A 双通道同步 + 原子建连票据（#535）**：桌面配置为唯一源头，QR `&r=` 仅携单主中继、加密 `hello`（`Hello.{relay_urls, lan_addrs}`）同步全量列表与局域网直连地址；手机侧经 Rust 单一真源重建 `peerToken` / `daemonAddrToken` 并同步落盘，同时驱动 `CtrlClient` 与 `BlobsProvider`。
2. **局域网独立存活与真实故障暴露**：`relay_urls` 非空时切至 `presets::Minimal` + `RelayMode::custom` 并**强制配套 mDNS + `lastLanAddrs` + 局域网免卡 `wait_online`**，确保中继宕机时局域网照常备份；中继失联单独识别为 `WaitReason.RELAY_UNREACHABLE`，如实提示中继故障而非伪装电脑离线。
3. **非传输中继定位与直连批量规则**：官方中继本意仅承载连接建立、控制信令、时间线与缩略图/1440 预览等小数据；**批量原图与视频自动备份仅在确认直连（`Lan` / `Direct`）时进行**（基于 `call_traced` 1.5s 路径升级窗判定，进 `WaitReason.RELAY_DIRECT_REQUIRED` 后由网络切换/前台/低频后台三源唤醒）；BYO 自建中继豁免。
4. **限速定案与共享宿主容器部署**：每客户端限速已拍板 `bytes_per_second = 1048576`（1024 KB/s），建议突发 `max_burst_bytes = 2097152`（2 MiB）；限速依据为单节点机器容量（1 核 1 GB 与现有服务共用宿主）及多用户公平性。`iroh-relay v1.6.0` 以非 root 容器运行（只开自身端口、不占 443），模板落盘 `infra/relay/`，预留低 TTL 切独立实例路径。
5. **公开文档口径同步**：Phase 2 切默认时同步更新中英文隐私政策、使用条款、FAQ / `llms.txt`、`docs/security/threat-model.md` 与双语 README，列明中继可见元数据、日志 7 天硬删除及可用性边界。
6. **#1144 可落地运维与两阶段切换**：采用 `journald` `MaxRetentionSec=7day` 实现操作系统级 7 天硬删除，独立外部探针 + 本机 `systemd timer` 分离告警，`docs/runbook/relay-down.md` 落地并演练；先发 Phase 1 同步与应急入口，再切 Phase 2 默认端点。

## 背景

1. **第三方公共中继边界**：n0 公共中继定位为开发与测试基础设施，无可用性保证且存在动态限速，不能长期作为正式发布后的默认兜底路径。
2. **#535 手机双通道写死默认中继**：桌面端 `crates/daemon/src/main.rs` 将 `config.relay_urls` 传入 `TransportConfig::from_endpoints`，且 `crates/transport/src/iroh_impl.rs` 的 `scoped()`（`#1270`）会丢弃非本端配置的中继 URL；但手机控制面调用点（`DaemonClient.kt:110`、`LiveTransport.swift:85`）写死传空 `relayUrls`，供数端（`AndroidNativeIrohBlobsProvider.kt:88`、`LiveFlowPorts.swift:51`）调 `Provider(root)` → `BlobsProvider::new` 传入空列表。由于照片由电脑反向拉手机（走手机端 home relay），自建或官方中继完全覆盖不到照片路径，且会因 `scoped()` 过滤导致跨网回落彻底不通。
3. **首启配置覆盖隐患**：`crates/daemon/src/config.rs` 的 `render_first_run_config` 在首次向导时将 `relay_urls = []` 显式写入桌面 `config.toml`，覆盖内置的 `config/endpoints.default.toml`，必须在切换默认端点前收口。
4. **#1144 运维缺口**：仓内已有 `infra/relay/kuma.example.yml` 模板，但 `infra/relay/README.md` 引用的 `docs/runbook/relay-down.md` 尚不存在，缺少 SLI/SLO、错误预算、部署模板及日志硬删除载体。

## 决定

### 1. 传输底座、局域网独立存活与故障暴露（#535 底座 + 阻断 1）

- **去 n0 外联与三层局域网独立存活**：在 `crates/transport/src/iroh_impl.rs` 中，当 `relay_urls` 非空时采用 `Endpoint::builder(presets::Minimal)` + `RelayMode::custom(relays)`，彻底消除对第三方 n0 DNS/Pkarr 的外联（`relay_urls` 为空时保留 `presets::N0`）。为保证中继宕机或弱网失联时局域网 100% 可用，在**同一核心底座卡内强制同步落地三层本地兜底**：
  1. **mDNS 本地发现**：桌面端与 Android 接入兼容 `iroh 1.6.0` 的 `iroh-mdns-address-lookup 0.6.x`（配合 `AddrFilter` 剔除 CGNAT 与虚拟网卡，UDP 5353 绑定受阻记 `warn` 降级；Android 按需持放 `MulticastLock`）；iOS 优先用 Apple 原生 `Network.framework` `NWBrowser` 监听 `_irohv1._udp` 并在 `Info.plist` 声明 `NSBonjourServices`（免额外 Multicast entitlement 审批）。
  2. **局域网直连地址同步与持久化**：`Hello` 新增选填 `lan_addrs: Option<Vec<String>>`（桌面过滤 CGNAT 与裸 link-local 的局域网 `IP:port`）；手机在 `PathKind::Lan` 建连成功或收到 `Hello` 时落盘 `lastLanAddrs` 并合并进拨号地址，覆盖 AP 隔离（禁组播）路由器场景。
  3. **解除 `provider.rs` 强等中继阻塞**：现状 `crates/transport/src/provider.rs:261, 1201-1267` 在 `relay_urls` 非空时无条件阻塞 `wait_online(15s)` 并在超时后直接拒签 `BlobTicket`，导致中继挂掉时局域网也断。修订为为 `BlobsProvider::serve` 传入路径允许标记（控制面 `probe()` 已确认 `PathKind::Lan` 时置 `allow_direct_without_relay = true`）：当端点已有非 CGNAT 直连地址且处于局域网可用前提时，若中继未在线仅记 `warn` 并直接带本机直连地址签发 `BlobTicket`，不再阻断局域网拉取；跨网场景仍保持 15s 超时与 `did not become online` 兼容归类。
- **真实暴露中继故障**：`CtrlClient` 与 `BlobsProvider` 经 `endpoint.home_relay_status()` 采集结构化 `RelayHealth`（`configured_urls`、`any_connected`、`last_error`）透传至 `CallTrace` / `ProbeResult` / `Provider` 报错。新增 **`WaitReason.RELAY_UNREACHABLE`**，当 `any_connected == false` 且无局域网直连可用时，区分于「电脑离线（`DESKTOP_UNREACHABLE`）」如实提示：「官方中继暂不可用，无法远程连接家中电脑；回到同一局域网后仍可直连备份」（BYO 自建中继则提示检查自建中继地址或服务）。

### 2. 手机双通道同步、票据重建与防死锁兼容（#535 + 阻断 2）

- **`&r=` 兼容规则与 `pair_link.rs` 演进**：核实 `crates/transport/src/pair_link.rs:47-114` 对 `&r=` 整串按单 URL 调用 `valid_relay()`（禁止逗号 `,` 与多余 `&`）。为不破坏老手机扫码兼容，**规定 QR `&r=` 永远只放 1 个主中继 URL（严禁拼逗号）**，Phase 1 `pairing.rs` 维持既有 QR 格式；同时把新版 `pair_link.rs` 升级为 `&` 键值解析器（认识 `&r=` 与未来可选 `&ip=`、安全忽略未知键），供 Phase 2 按需扩展「中继宕机下纯局域网首配」。
- **`hello` 全量下发与 `peerToken` 原子同步**：`crates/proto/src/msgs.rs` 的 `Hello`（及 Android/iOS 镜像）新增选填 `relay_urls: Option<Vec<String>>` 与 `lan_addrs: Option<Vec<String>>`（维持 `PROTO_VER = 3`，遵循 `pairing_id` / `health` 同等零数据规则：仅向已配对成员或配对窗口开启期下发）。`None` = 旧桌面不改现状；`Some(urls)` = 新桌面权威下发（经 Rust `valid_relay` 逐条校验，任一非法整组拒收）。**在 `crates/transport/src/iroh_impl.rs` 与 `mobile_ffi.rs` 新增单一真源 `build_peer_token(node_id, relay_urls, direct_addrs)`**（Android `PeerAddrParts` 扩展支持 `relayUrls: List<String>` 并兼容单中继 JSON）。每次收到 `Hello` 变更或建连刷新地址时，Android `Stores.kt`（`Pairing` 新增 `relayUrls`、`lastLanAddrs`、`localRelayOverride`）与 iOS `PairingRecord.swift`（`decodeIfPresent` 默认空）**必须原子同时更新配置字段与重算 `daemonAddrToken` / `peerToken`**，防止旧 token 携带已淘汰中继在 `Minimal` 下被 `scoped()`（`iroh_impl.rs:406-420`）滤空而拨号失败。
- **双通道绑定与热更新**：核实 `crates/transport/src/mobile_ffi.rs:730, 1020` 的 `CtrlConfig.relay_urls` **已存在且已接入** `TransportConfig::from_endpoints`，真实缺口在于手机控制面调用点（`DaemonClient.kt:110`、`LiveTransport.swift:85`）传空列表，以及 `Provider`（`mobile_ffi.rs:575`、`provider.rs:726`）缺 `relay_urls` 构造与运行期更新接口。本方案在两端接入配置列表：控制面在 `closeIfIdle` 或下一次懒绑定重建生效；`Provider` 通过 `with_relay_urls` 与 `update_relay_urls` 更新配置工厂，在 `park()` 闲置或下次 `serve()` 前换绑，绝不打断在飞传输。
- **桌面配置修正与中继宕机防死锁入口（明确落卡）**：`crates/daemon/src/config.rs` 首启不再写 `relay_urls = []`；存量空列表解释为跟随内置默认（`config/endpoints.default.toml`），桌面设置页提供「官方中继（默认）/ 自建中继 / 应急公共中继（`use_n0_relay`）」切换与恢复默认入口。中继宕机导致 `hello` 无法送达时，在手机端「更多 → 连接与中继」提供：**① 只读展示当前生效中继与连通态；②「重新扫码刷新连接」**（校验 `node_id == daemonNodeId` 后仅原地更新 `relayUrls`/`lastLanAddrs`/`peerToken` 并重建双端点，保留原配对与备份账本）；**③「应急手动修改 / 切换中继」**（置 `localRelayOverride` 防被旧缓存回写，直至与桌面配置一致或点「跟随电脑」收敛）。

### 3. 三层产品承诺与「批量原图仅直连」可实现机制（阻断 3 + 产品拍板 3）

| 层级 | 适用条件 | 传输定位与速率策略 | 客户端行为与状态提示 |
|---|---|---|---|
| **L1 核心保证** | `PathKind::Lan` 或 `PathKind::Direct` | 全速直连，无服务端限速 | 批量原图、大视频、预览与控制信令全部立即执行 |
| **L2 尽力而为** | `PathKind::Relay` 且使用官方中继 | 服务端 `[limits.client.rx]` 定额 `1024 KB/s` | 控制信令、时间线与缩略图/1440 预览照常；**批量原图/视频自动备份进入等待直连** |
| **L3 自主掌控** | 配置 BYO 自建中继（`relay_urls` 非默认） | 不加官方客户端约束（速率由自建端定） | 手机跟随电脑配置，批量原图/视频在中继路径照常传输 |

- **可实现的路径判定点与中途退化处理**：
  1. 双端已有全局 `wifiOnly`（`FlowCore.kt:138`、`FlowTypes.swift:96`，默认开启），而 `LivePhotoBackfillGate`（`#2307`）仅管 iOS Live Photo `.MOV` 存量回填，主引擎尚无按路径门禁。
  2. 为解决 `CtrlClient` 短连接初始首包可能走中继且打洞延迟的问题，双端 `probe()` 统一走 `CtrlClient::call_traced("hello")`（Android `NativeFlowDeliveryPort.kt:211` 已有，iOS `DeliveryPort.swift:608` 同步接入），扩展 `ProbeResult.Reachable` 携带 `pathKind: PathKind`。在 `crates/transport/src/mobile_ffi.rs` 的 `traced_round_trip` 中，若 `hello` 往返成功时路径仍为 `relay`，关闭连接前增加有界短观测窗（最多 **1.5 秒**监听 `conn.paths()` 升级事件并参考同 `Endpoint` `remote_info` 活跃直连状态），仅当观测窗结束仍为 `relay` 才上报告知 `PathKind::Relay`。
  3. 供数面 `Provider`（`TransferStatus::InProgress` / `last_peer_path_kind()`）同步暴露已 accept 入站连接的 `path_facts`：若批量传输起初直连、途中退化为官方中继，当前单张完成后由引擎收口进入等待，不再续发下一张。
- **队列门禁与三源唤醒闭环**：官方中继下 `probe()` 判 `PathKind::Relay` 时，`FlowEngine` 不申请 FGS/后台租约，进入持久化 **`WaitReason.RELAY_DIRECT_REQUIRED`**（不计失败，界面显示「当前经中继连接，原图将在直连或回到局域网后自动备份」）。恢复直连由三源协同唤醒：**① 网络切换回调**（Android `NetworkCallback` / iOS `NWPathMonitor` 触发轻量 `probe()`）；**② 前台回流**（打开 App 回前台时触发一次轻量 `probe()`）；**③ 低频后台兜底**（复用既有 Android 5h WorkManager 与 iOS 夜间 `BGProcessingTask`，不增高频心跳）。
- **手选上传与按需查看/播放例外取舍（待复审最终确认）**：
  - 现状核实：`VideoRangeStream`（`mobile_ffi.rs:779`）与 `fetch_blob` 当前**未暴露**连接 `PathKind` 查询接口。
  - **推荐规则**：按需查看原图、保存相册、视频流式播放（`VideoRangeStream` 16 KiB 按需分片拉流）与手选上传（`source == "picked"`）属用户明确触发的少数高意图操作，在官方中继下**推荐例外放行**（受服务端 `1024 KB/s` 限速与客户端 `wifiOnly` 开关约束），并在 `mobile_ffi.rs` 为 `VideoRangeStream` / `fetch_blob` 补齐 `path_kind()` 暴露以展示轻量降速提示。**备选方案**：若严守「中继绝不传原图与视频」，则中继下看图仅给 1440px 预览、手选与保存排入 `RELAY_DIRECT_REQUIRED` 等直连，代价是外出时无法即时查看/救回单张原图或播放视频。

### 4. 官方中继配置、限速依据与共享宿主迁移策略（阻断 4 + 产品拍板 1, 2, 4）

- **限速参数与立论依据**：
  - **参数定案**：`[limits.client.rx]` 设置 **`bytes_per_second = 1048576`（1024 KB/s）**；按单节点轻量机（1 vCPU / 1 GB RAM，与既有服务共用宿主）及缩略图/信令瞬间通过需求，建议突发配 **`max_burst_bytes = 2097152`（2 MiB）**，建连限流 `accept_conn_limit = 20.0`、`accept_conn_burst = 50`，上线后依 `:9090` 聚合计数调优。
  - **立论依据**：本机 40 天 `ppf::stats` 日志（1,307 笔 100% 直连，94.1% 小于 1 MB）与公开 5G NAT 穿透实测（干净单层 NAT+IPv6 场景 100% 直连）表明中继属于窄场景兜底；严守 `#949` 零遥测红线不采集客户端占比。限速旨在：**① 保护 1 核 1 GB 共享宿主机资源**（防止少数并发长流耗尽 CPU、内存缓冲或 NIC 带宽影响同机现有服务）；**② 保障多用户公平性**（防止单连接大流量阻塞他人的握手与缩略图响应）；**③ 辅助控制按月累计的出向总流量趋势**（云厂商按小时累积发放当月配额、未用额度当月可继续使用，无每小时独立硬线）。
- **共用宿主容器隔离与独立实例迁移**：
  - **公开部署模板（`infra/relay/`）**：升级 `infra/selfhost/relay/Dockerfile` 至官方 `iroh-relay v1.6.0` glibc 二进制（锁定 SHA-256 校验值）并以**非 root 专用用户**运行；新增 `infra/relay/relay-config.official.example.toml`、`infra/relay/docker-compose.official.example.yml`（`user` 非 root、`cap_drop: [ALL]`、`read_only: true`、只绑定 `8443/tcp` + `7842/udp` + `127.0.0.1:9090`，绝不触碰宿主机 `80/443`）、`infra/relay/journald-ppass-relay.conf.example` 与 `infra/relay/host-monitor.example.sh`（全部零密钥零真实 IP）。证书推荐采用独立三级域名（`p-pass-relay-us.hawkeye-xb.com` 避开子域 CNAME CAA 限制）+ certbot DNS-01 配合 `cert_mode = "Reloading"`。
  - **防滥用双层机制**：常规靠 `[limits]` 建连限流 + `1024 KB/s` 每客户端限速兜底；若发生公网滥用，按需在 `iroh-relay` 配置中一级启用 `access.shared_token` 阻断非 P-Pass 流量，二级经评估后启用 `access.http` 对接设备准入列表仅放行已配对设备。
  - **迁移独立实例触发条件与步骤**：满足任一条件即迁移独立主机：① 连续 7 天日均出向趋势预计触及单机月配额 70%；② 宿主 CPU 持续 >70% 或内存 >80% 影响同机服务延迟；③ 限速/并发持续高位需扩展多区域。迁移步骤：按同模板在新实例启服务、签同域名证书并验 `/healthz` 200 → 切低 TTL（300s）域名 A/AAAA 记录至新 IP → 观察旧容器连接自然排空后停机，客户端零发版。

### 5. 隐私政策、官网、`llms.txt`、SLO 与可落地运维载体（#1144 + 建议 1）

- **公开文案同步（随 Phase 2 切默认）**：同步更新 `site/src/pages/privacy.astro`、`site/src/pages/zh/privacy.astro`、`site/src/pages/terms.astro`、`site/src/pages/zh/terms.astro`、`site/src/i18n/faq.ts`（`where-photos-go` 自动同步到 `site/src/pages/llms.txt.ts`）、`docs/security/threat-model.md`（§3/§4 TB3）及 `README.md` / `README.zh.md`，明确写清：官方中继由 P-Pass 团队运营、仅转发端到端密文不存照片、中继仅见设备公钥（`NodeId`）/ 来源 IP / 连接时间与流量大小、服务日志保留 **7 天**自动销毁、支持自建中继，以及直连核心保障与中继尽力而为的可用性边界（#1144 验收 5）。
- **SLO 与错误预算**：SLI 为 `/healthz` 外部探针可用率、`:9090` 连接错误率与限速命中率。单区域节点阶段月可用率目标定为 **99.0%**（月错误预算 **7.2 小时**），多区域扩展后提至 99.5%；预算耗尽暂停传输新功能先修稳定性。
- **7 天硬删除与告警可落地载体**：
  - **日志硬删除**：中继容器禁用 `json-file`，改用 **`logging: driver: journald`**，并在宿主机写入 `/etc/systemd/journald.conf.d/ppass-relay.conf`（`MaxRetentionSec=7day`、`SystemMaxUse=200M`），由 `systemd-journald` 强制按 7 天过期销毁；`RUST_LOG=info`，零客户端上报。
  - **外部探针与分离告警**：更新 `infra/relay/kuma.example.yml` 并在**独立于中继宿主机之外的外部实例**运行 Uptime Kuma（60s 周期 + 3 次重试测 `/healthz` 与 TLS 到期 <14d/<7d），通过 Webhook/邮件直达维护者；中继宿主机另跑轻量 `systemd timer`（15 分钟周期脚本）检查磁盘 >80%、内存 >85% 与 `:9090` 月累计出向趋势并上送外部告警通道。
  - **事故响应与演练**：落地 `` `docs/runbook/relay-down.md` ``（SEV-1 全局不可用 / SEV-2 单区降级或限流异常、迁移独立实例 SOP、用户通知与 `docs/lessons/` 无责复盘模板），上线前完成停服恢复演练取证。
  - **适应度登记**：Phase 2 切默认时同步更新 `tools/egress-allowlist.txt` 与三端日志脱敏白名单 `ALLOWED_HOSTS`（`redact.rs`、`Redact.kt`、`SharedRedact.swift`）。

### 6. 两阶段兼容上线与回退

- **Phase 1（先上同步与直连规则）**：合入 #535 双通道同步、局域网三层保底、批量直连门禁与手机应急入口；`config/endpoints.default.toml` 暂维持 `[]`（内部测试机用配置覆盖走官方 VPS 跑外网与断中继回归）。新手机收到旧桌面 `Hello.relay_urls = None` 时保持默认 n0 完全兼容。
- **Phase 2（手机覆盖后切默认）**：切换 `config/endpoints.default.toml` 为官方三级域名，同步发布官网/隐私政策/威胁模型与脱敏白名单更新；任何节点故障均可靠低 TTL（300s）或桌面 `use_n0_relay` / 配置热更新快速回退。

## 理由

- **本质保证**：以桌面为唯一配置锚点并经 Rust 单一真源同步重建 `peerToken` / `daemonAddrToken`，解决控制面与供数面分裂；同时靠「mDNS + `lastLanAddrs` + 局域网免卡 `wait_online`」守住「中继再烂、局域网永远能备」的底线；再以「非传输走中继、批量原图仅直连 + 服务端 `1024 KB/s` 限流」保住 1 核 1 GB 共享机器稳定与多用户公平。
- **标准对齐**：协议扩展遵循可选向后兼容字段约定；令牌桶对齐 RFC 2697 流量塑形；日志 7 天强销毁依赖 OS `systemd-journald` 保留策略而非软轮转；可用性管理遵循 SRE 错误预算模型。

## 后果

- **命中 `.github/core-paths.txt`（人控）**：`crates/proto/**`、`crates/transport/**`、`crates/daemon/src/pairing.rs`、`apps/android/.../transport/{DaemonClient,PeerAddrToken,Stores,PairFlow}.kt`、`apps/ios/PPass/Live/{PairingRecord,LivePairing,LiveTransport}.swift`、`apps/ios/Packages/PPassCore/Sources/PPassCore/Proto/**`、`apps/android/app/src/main/AndroidManifest.xml`、`apps/ios/PPass/Info.plist`。
- **适应度与红线**：`config/endpoints.default.toml` 切默认须同步更新 `tools/egress-allowlist.txt`；不新增持久目录（守 1x 占盘）；零客户端遥测。
- **最坏失效**：手机离线且桌面更换自定义中继后无法收到 `hello`，需使用手机「更多 → 连接与中继」重扫或手动应急修改解除失联；若老版本手机未升至 Phase 1 而桌面先行切官方中继，跨网回落不互通（由两阶段切换规避）。

## 备选

1. **走官方中继时按文件体积阈值（如 `>20 MiB`）放行自动备份**：不采纳（与产品定位冲突，且在大量中小图下仍会把中继当主力备份管道并增加断点切分复杂度）。改为「批量原图仅直连，中继只跑非传输任务」。
2. **用 Docker `json-file` 替代 `journald` 做 7 天日志保留**：不采纳（`json-file` 仅支持按大小/文件数轮转，无法保证 7 天准时删除）。
3. **仅依赖 `presets::Minimal` 而不配套 mDNS / `lastLanAddrs` / `provider.rs` 局域网免等**：不采纳（中继故障会连带拖死局域网备份）。

## 拆卡与待确认点

1. **卡 1（核心 · 传输底座、局域网保底与 #535 双通道同步）**：`presets::Minimal` + mDNS（`iroh-mdns-address-lookup` / iOS `NWBrowser` + `Info.plist` / Android `MulticastLock`）、`provider.rs` 局域网免卡 `wait_online`、`RelayHealth`、`Hello.{relay_urls, lan_addrs}`、`pair_link.rs` 兼容键值解析（`&r=` 单 URL）、`build_peer_token` 与 `pairing.json` 原子同步、`config.rs` 去空、`CtrlClient` + `BlobsProvider` 接线。
2. **卡 2（核心/盯梢 · 批量直连门禁、故障提示与手机应急入口）**：双端 `probe()` 统一 `call_traced` + 1.5s 路径升级窗、`Provider` / `VideoRangeStream` 路径暴露、`WaitReason.RELAY_DIRECT_REQUIRED` + 三源唤醒、`WaitReason.RELAY_UNREACHABLE` 故障暴露、桌面中继/回退设置、手机「更多 → 连接与中继」重扫与应急覆盖。
3. **卡 3（运维 · `infra/relay/` 模板、非 root 容器与 #1144 监控演练）**：`Dockerfile`（`v1.6.0` glibc + SHA-256 + 非 root）、官方限速配置模板（`1024 KB/s` + `2 MiB` burst）、`journald` 7 天保留配置、外部 Kuma 模板与宿主 `systemd timer` 监测脚本、`docs/runbook/relay-down.md` + 停服恢复演练。
4. **卡 4（盯梢 · Phase 2 切默认、隐私/官网同步与双场景 E3 回归）**：`endpoints.default.toml`、`egress-allowlist` 与日志脱敏白名单、隐私政策/使用条款/FAQ/`llms.txt`/威胁模型/README 同步、蜂窝外网直连延后 + 断中继纯局域网实证。

**仅剩 2 项取舍待最终确认**：① 官方中继下**手选上传（`picked`）与按需查看/视频流播放**是否例外放行（推荐放行并给降速提示，已列备选）；② 官方三级域名 `p-pass-relay-us.hawkeye-xb.com` 命名与 Phase 1→2 节奏。
