# 官方自建中继、手机双通道同步（#535）、三层体验与 SLO 运维方案（#1144）

- 状态：提议
- 日期：2026-12-14
- 关联：#535（手机端双通道同步中继配置）、#1144（官方中继 SLO、监控告警与事故流程）、#1270（中继作用域过滤）

## 结论

围绕官方自建中继就位、#535 手机端双通道同步及 #1144 运维保障，按以下 6 条主线落地（与暂缓中的 `2026-12-02-lan-only-foundation-and-region-defaults.md` 正交兼容）：

1. **方向 A 双通道同步（#535）**：桌面配置为唯一中继源头，配对 QR（`&r=`）与配对后加密 `hello`（`Hello.relay_urls`）把 `relay_urls` 同步到手机落盘，同时驱动手机控制面（`CtrlClient`）与供数端（`BlobsProvider`）。
2. **官方自建 `iroh-relay v1.6.0`**：升级 `infra/selfhost/relay/Dockerfile` 至官方 glibc 二进制，推荐采用独立三级域名、DNS-01 证书与 `cert_mode = "Reloading"` 热加载，启用 relay protocol v3 签名校验。
3. **三层服务承诺**：① 家中/可直连全速无限制；② 仅能走官方中继时尽力而为，服务端启用 `iroh-relay` 原生 `[limits.client.rx]` 令牌桶限速，客户端自动备份延后大文件，缩略图、预览与常规小图照常；③ 高级用户可配置自建中继（BYO relay）全链路不限速不延后。
4. **实测与容量驱动限速**：严守 `#949` 零遥测红线不加客户端上报，依据本机 `ppf::stats` 40 天实测、5G 外网穿透实证与单节点月/小时出向流量包络给出三档参数，首期推荐 **256 KB/s + 2 MiB 突发** 与 **>20 MiB 大文件走官方中继延后**，上线后靠中继 `:9090` 聚合指标校准。
5. **公开文档与隐私口径同步**：中继默认运营方变更为 P-Pass 团队后，同步更新中英文隐私政策、使用条款、FAQ / `llms.txt`、`docs/security/threat-model.md` 与双语 README。
6. **#1144 SLO、监控与兼容过渡**：确立单节点 **99.0%** 月可用率 SLO、告警规则、7 天日志轮转与 `docs/runbook/relay-down.md`，按「先发手机同步能力、后切默认官方端点」两阶段推进，避免老版本断连。

## 背景

1. **第三方公共中继边界**：n0 公共中继定位为开发与测试基础设施，无可用性保证并带有动态限速，不能长期作为正式发布后的默认兜底路径。
2. **#535 手机双通道写死默认中继**：桌面端 `crates/daemon/src/main.rs` 将 `config.relay_urls` 传入 `TransportConfig::from_endpoints`，且 `crates/transport/src/iroh_impl.rs` 的 `scoped()`（`#1270`）在拨号时会丢弃非本端配置的中继 URL；但手机控制面（`DaemonClient.kt`、`LiveTransport.swift`）固定传 `CtrlConfig(relayUrls: [], offline: false)`，手机供数端（`AndroidNativeIrohBlobsProvider.kt`、`LiveFlowPorts.swift`）固定调 `Provider(root)` → `BlobsProvider::new` 传入空列表。由于照片备份由电脑反向拉取手机，数据流走手机端 home relay，自建或官方中继完全覆盖不到照片路径，且会因 `scoped()` 过滤导致跨网回落彻底不通。
3. **首启配置覆盖隐患**：`crates/daemon/src/config.rs` 的 `render_first_run_config` 在首次向导时将 `relay_urls = []` 显式写入桌面用户 `config.toml`，覆盖编译期内置的 `config/endpoints.default.toml`，必须在切换默认端点前收口。
4. **#1144 运维缺口**：仓内已有 `infra/relay/kuma.example.yml` 探针模板，但 `infra/relay/README.md` 引用的 `docs/runbook/relay-down.md` 尚未建立，缺少明确的 SLI/SLO、错误预算与日志保留规范。

## 决定

### 1. 手机双通道同步与配置语义（#535 方向 A）

- **配对链接扩展**：`crates/daemon/src/pairing.rs` 与 `crates/transport/src/pair_link.rs` 复用 `&r=` 携带中继地址（单中继格式不变，多中继支持逗号分隔，最多 8 个），Rust 侧统一执行 `valid_relay` 校验（仅限 `https://` + 合法主机名 + 可选端口，禁止 userinfo/路径/参数）并导出 `ParsedPairLink.relay_urls: Vec<String>`。扫码后手机以解析到的中继列表绑定 `CtrlClient`，待 SPAKE2 `confirm_b` 验签通过后与配对记录原子落盘。
- **`hello` 握手滚动同步**：在 `crates/proto/src/msgs.rs` 的 `Hello`（及 Android/iOS 镜像 proto 模型）新增选填字段 `relay_urls: Option<Vec<String>>`（保持 `PROTO_VER = 3`）：
  - **零数据原则**：`crates/daemon/src/router.rs` 仅当 `pairing_id.is_some()` 或配对窗口开启时填充 `relay_urls`，未配对对端一律省略（`None`）。
  - **三态语义**：`None` 表示旧桌面未携带（手机保持现状）；`Some(urls)` 为权威同步（非空为指定列表，空数组为回退默认）；手机端调用共享 Rust 校验函数，任一条目非法整组拒收并记 `warn`。
- **手机持久化和双端热生效**：Android `Stores.kt`（`Pairing.relayUrls: List<String> = emptyList()`，`ignoreUnknownKeys = true`）与 iOS `PairingRecord.swift`（`decodeIfPresent` 缺省 `[]`）保存最近一次同步的列表。`crates/transport/src/mobile_ffi.rs` 新增 `CtrlConfig.relay_urls` 读取并应用，同时在 `Provider`（`crates/transport/src/provider.rs` `BlobsProvider`）提供 `Provider::with_relay_urls` 与 `update_relay_urls`：控制面在空闲回收或下次懒绑定重建生效，供数端仅更新配置工厂并在 `park()` 闲置或下次 `serve()` 前换绑，绝不掐断在飞传输。
- **发现与隔离模式（待拍板项 3）**：在 `crates/transport/src/iroh_impl.rs` 中，当 `relay_urls` 非空时默认推荐采用 `Endpoint::builder(presets::Minimal)` + `RelayMode::custom(relays)`（端点凭借配对/同步拿到的 `NodeId + relay_urls` 会合与 QAD 打洞直连，消除对第三方 n0 DNS/Pkarr 的外联）；`relay_urls` 为空时保留 `presets::N0` 兼容模式。
- **桌面配置语义修正**：`crates/daemon/src/config.rs` 首启不再写死 `relay_urls = []`；存量配置中 `relay_urls = []` 语义调整为「跟随版本内置默认（`config/endpoints.default.toml`）」，写明具体 URL 或设置 `PPF_RELAY_URLS` 时覆盖为自建中继；另提供显式开关（如 `use_n0_relay = true`）支持回退第三方公共中继，并在桌面端提供中继配置与恢复默认入口。

### 2. 官方自建 `iroh-relay` 部署与安全规范

- **构建与版本**：将 `infra/selfhost/relay/Dockerfile` 从 `v1.0.3` 升级至 `v1.6.0` 官方 `x86_64-unknown-linux-gnu` 二进制并固定 SHA-256 校验（规避官方 musl 镜像的 `noq-udp` cmsg 对齐 SIGSEGV 故障）。
- **域名与端口共存（待拍板项 4）**：推荐使用独立三级域名（如 `p-pass-relay-us.hawkeye-xb.com`，参照 `p-pass-dl.hawkeye-xb.com`），避开 `*.p-pass.hawkeye-xb.com` 继承 GitHub CNAME CAA 导致的证书签发限制；未来多区按 `p-pass-relay-{us,eu,ap}.hawkeye-xb.com` 扩展。单机共存端口保持 `8443/tcp`（HTTPS/WebSocket）、`7842/udp`（QUIC QAD 打洞辅助）与 `127.0.0.1:9090`（仅本机监听 Prometheus metrics）；利用 `iroh-relay 1.6.0` 内置 `cert_mode = "Reloading"`（`DEFAULT_CERT_RELOAD_INTERVAL`）自动重载证书，配合 certbot DNS-01 续期不占宿主机 `80/443`。
- **访问与抗滥用**：官方配置文件启用 `relay_urls` 以强制 relay protocol v3 握手签名绑定防跨站重放；初期保持 `access = "everyone"`（QUIC 层已有 TLS 1.3 + `NodeId` 准入门禁），中继层靠 `[limits]` 连接限流（`accept_conn_limit = 20.0`、`accept_conn_burst = 50`）与每客户端带宽限速防护，后续按需演进 `access.shared_token`。
- **适应度与日志脱敏**：Phase 2 切默认前，在 `tools/egress-allowlist.txt` 登记官方中继域名，并在 `crates/daemon/src/redact.rs`、Android `Redact.kt`、iOS `SharedRedact.swift` 的 `ALLOWED_HOSTS` 加入官方中继域名；用户自定义 BYO 中继仍脱敏为 `<host>`。

### 3. 三层产品承诺、服务端限速与客户端分流

| 层级 | 适用网络条件 | 连接与速率策略 | 客户端队列与提示 |
|---|---|---|---|
| **L1 核心保证** | `PathKind::Lan` 或 `PathKind::Direct` | 全速直连，无中继限速 | 所有尺寸照片、视频与预览立即传输 |
| **L2 尽力而为** | `PathKind::Relay` 且使用官方中继 | 服务端 `[limits.client.rx]` 令牌桶限速 | 缩略图、1440 预览、`≤ 阈值` 照常；大文件自动延后，手选/观看尽力放行 |
| **L3 自主掌控** | 配置自建中继（BYO relay） | 客户端不加官方限制（由自建端配置决定） | 手机自动跟随电脑配置，大文件不触发官方延后策略 |

- **服务端令牌桶机制（核自 `iroh-relay v1.6.0` 源码）**：`[limits.client.rx]` 按每客户端连接执行 100ms 周期令牌桶限速（`bytes_per_second` 为稳态上限，`max_burst_bytes` 为单次突发桶容，缺省 `bytes_per_second / 10`）；超限触发反压与 `Status::RateLimited` 并累计 `bytes_rx_ratelimited_total` / `conns_rx_ratelimited_total`。客户端既有停滞超时（`stall_ms` 仅在无新字节到达时计时）可平滑适应限速不被误杀。
- **客户端分流（复用既有门禁模式，待拍板项 2）**：经核查，双端已有全局 `wifiOnly`（`FlowCore.kt`、`FlowTypes.swift`）及 iOS `LivePhotoBackfillGate`（`#2307` 区分增量与存量仅 Wi-Fi）。在其上新增纯函数分流判定（仅当**目标为官方中继且路径为 `PathKind::Relay`** 生效）：
  1. 缩略图、1440 预览、控制 RPC 与 `≤ 阈值` 照片正常排入并发传；
  2. 自动/存量回填队列中 `> 阈值`（推荐 **20 MiB**）的视频与超大原图标记为「等待直连或 Wi-Fi 后继传」，**不计单张失败、不阻塞后续小图队列**，切回直连或满足 Wi-Fi 时自动唤醒续传；
  3. 用户主动操作（查看原图、播放视频、保存相册、手选上传 `source == "picked"`）按「主动操作尽力满足」原则放行，其中视频播放复用 `VideoRangeStream` 按需拉取播放区间，并展示轻量中继降速提示。

### 4. 实测依据、流量包络与限速建议值

- **数据口径声明**：远端 TEL 上报已于 `#949`（`docs/product/2026-10-13-telemetry-removal.md`）彻底移除，当前零云端遥测样本，本方案严守红线不恢复用户侧统计。限速测算基于两份一手实证：
  1. 本机 `ppf::stats` 40 天日志（2026-11-04 ~ 2026-12-13）：1,307 次 `conn` 与 1,274 笔 `flow_item`（721.55 MiB），在默认 `wifiOnly = true` 下 `direct` 占比 **100%**；文件分布 `<1 MB` 占 **94.1%**（1,199 笔）、`1–10 MB` 占 **5.0%**（64 笔）、`10–50 MB` 占 **0.9%**（11 笔），常规照片绝大多数落于单次突发可覆盖区间。
  2. 公开 5G NAT 穿透实测（`site/src/content/blog/nat-traversal-home-backup-field-test.md`）：同局域网 Wi-Fi 20/20 直连（均值 43.9 Mbps）；5G 对干净单层 NAT+IPv6 家宽 100% IPv6 直连（51.9–68.1 Mbps）；仅双层 NAT/代理阻断场景回落中继（11.3 Mbps）。因此需走官方中继的流量为少数跨网且无法打洞的窄集。
- **单节点容量模型与参数对照（待拍板项 1）**：中继转发每笔照片产生等量出向流量。按单节点月出向包络 1 TB（或账户共享 3 TB 池）折算 672 小时，小时均匀红线约为 **1.5 GB/h ~ 4.5 GB/h**：

| 档位 | `bytes_per_second` | `max_burst_bytes` | 单客户端满载出向 | 小图/预览体验 | 建议定位 |
|---|---|---|---|---|---|
| **保守档（推荐首期）** | `262144`（256 KB/s） | `2097152`（2 MiB） | ~0.9 GB/h | 缩略图与 1–2 MB 照片突发秒过 | 单节点兜底与小时流量保护最稳 |
| **均衡档** | `524288`（512 KB/s） | `4194304`（4 MiB） | ~1.8 GB/h | 4 MB 常规原图基本突发传完 | 流量充裕或中继并发极低时可选 |
| **宽松档** | `1048576`（1 MB/s） | `4194304`（4 MiB） | ~3.6 GB/h | 10 MB 内图明显更快 | 仅适合多区扩容或令牌准入后 |

- **无遥测校准闭环**：上线运行 2–4 周后，仅通过中继容器 `:9090` 聚合计数器（`bytes_sent`、`bytes_rx_ratelimited_total`、`conns_rx_ratelimited_total`、`unique_client_keys`）校准限速阈值，零用户侧上报。

### 5. 隐私政策、官网、`llms.txt` 与威胁模型同步

随 Phase 2 官方中继切默认时同步更新以下公开文本，保证代码、界面与法律/文档口径逐字对齐：

- `site/src/pages/privacy.astro` 与 `site/src/pages/zh/privacy.astro`：将「目前由 number 0 运营」更新为默认官方中继由 P-Pass 团队运营（保留端到端密文不存照片、可见元数据为 IP/公钥/连接时间/流量大小、日志保留 7 天说明，并补充配置自建中继或选择第三方中继后的边界说明）。
- `site/src/pages/terms.astro` 与 `site/src/pages/zh/terms.astro`：补充官方中继「尽力而为（best-effort）」与本地直连核心保障区分，明确可随时自建替代。
- `site/src/i18n/faq.ts`（`where-photos-go` 条目）：同步更新数据路径描述，`site/src/pages/llms.txt.ts` 自动读取该条目生成 `llms.txt`。
- `docs/security/threat-model.md`（§3/§4 TB3）与 `README.md` / `README.zh.md`：更新 TB3 中继主体说明、官方中继可用性目标与自建入口（覆盖 #1144 验收要求 5）。

### 6. #1144 SLO、监控告警、日志保留与事故流程

- **SLI 与 SLO**：SLI 取三项：① `/healthz` 外网探针月成功占比；② `:9090` 连接错误率（`http_connections_errored / http_connections` 与 `qad_connections_errored / qad_connections`）；③ 限速触发占比（`conns_rx_ratelimited_total / accepts`）。单区域节点阶段月可用率目标定为 **99.0%**（月错误预算 **7.2 小时**）；未来多区域互备后提至 **99.5%**。月度预算耗尽时暂停传输/中继新功能，优先排障加固。明确写明「同一局域网及可打洞直连场景不受中继停机影响」。
- **监控告警**：完善 `infra/relay/kuma.example.yml` 覆盖 `/healthz`（60s 间隔、重试 3 次，含域名 TLS 到期 <14 天/<7 天告警）；主机层面监控磁盘（>80%）、内存（>85%）与网卡出向流量三档预警（月包络 50% / 75% / 90% 或小时突增）。告警仅推送维护者本人，屏蔽无行动意义的瞬时抖动。
- **事故响应与演练**：新增 `` `docs/runbook/relay-down.md` ``，分级定义 **SEV-1**（全部官方中继不可用，影响跨网回落用户）与 **SEV-2**（单区域降级/高丢包或限流异常），固化「探针确认 → 日志定位 → 容器重启/证书续期/快照重建与低 TTL 切解析 → 状态通知 → `docs/lessons/` 无责复盘」标准流程，并在正式启用前完成一次停服恢复演练取证。
- **日志保留**：中继容器统一配置 Docker `json-file` 限容轮转（`max-size: 10m`、`max-file: 3`）并按定时任务清理 **7 天前**归档，运行级别固定 `RUST_LOG=info`，仅存排障所需事件与聚合计数，不做长期明细留存，不新增客户端数据采集。

### 7. 迁移、向后兼容与回退策略

- **两阶段平滑上线（待拍板项 4）**：因旧版手机写死 n0，若桌面端在手机未升级前切至官方中继，跨网回落将因两侧 home relay 不一致与 `scoped()` 过滤而失联。故先发布 **Phase 1**（合并 #535 双通道同步与大文件延后逻辑，保持 `endpoints.default.toml` 为 `[]` 即默认 n0，仅测试机覆盖官方端点做真机外网回归）；待手机端发布覆盖后，再在 **Phase 2** 将 `endpoints.default.toml` 切至官方域名并切换隐私政策/官网口径。
- **新手机兼容老桌面**：当老桌面下发 `Hello.relay_urls = None` 时，手机保持现有默认行为不重置。
- **故障快速回退**：域名保留低 TTL（300s），单机故障可在 15–30 分钟内从干净快照重建换区恢复，无需手机端发版；若官方中继需紧急退回，可通过更新发布或用户桌面 `config.toml` 配置显式回退开关经 `hello` 自动同步给手机。

## 理由

- **本质保证**：电脑端是家庭照片库与信任锚点，由桌面统一下发并经加密握手同步 `relay_urls`，彻底消除控制面与供数面中继分裂及双端配置失步；在此前提下，用「服务端令牌桶保底 + 客户端大文件延后减压」在有限单节点带宽下维持核心照片与控制面的长期可用性。
- **行业标准对齐**：双端状态同步采用协议向后兼容可选字段（类似 HTTP/QUIC 能力协商）；限速采用令牌桶背压（RFC 2697 思路映射到 `iroh-relay` 原生 `Bucket`）；可用性管理遵循 Google SRE SLI/SLO/错误预算模型，在零客户端遥测红线下以服务端最小聚合计数实现闭环观测。

## 后果

- **命中 `.github/core-paths.txt`（人控核心路径）**：后续拆卡实现将涉及 `crates/proto/**`、`crates/transport/**`、`crates/daemon/src/pairing.rs`、`apps/android/.../transport/{DaemonClient,PeerAddrToken,Stores,PairFlow}.kt`、`apps/ios/PPass/Live/{PairingRecord,LivePairing,LiveTransport}.swift`、`apps/ios/Packages/PPassCore/Sources/PPassCore/Proto/**`。
- **适应度与红线约束**：新增官方中继域名须在切默认时同步登记 `tools/egress-allowlist.txt`；不新增持久落盘目录（复用 `pairing.json` / `config.toml`），守住 1x 占盘与自启红线；日志保留严格控制在 7 天且零用户遥测。
- **最坏失效与代价**：若桌面在手机离线期间更换自定义中继域名且无公网直连，手机无法收到新 `hello`，需在手机端重新扫码或使用「连接方式」应急刷新解除失联；老版本手机未升级到 Phase 1 前，若桌面强行改配自建/官方中继，跨网无法经中继互通（需保留两阶段过渡或提示升级）。

## 备选

1. **在手机端独立设置中继地址（方向 B）**：不采纳。容易导致手机与电脑中继配置不一致而静默失联，并向普通用户暴露无必要的技术概念；仅保留异常失联时的防死锁入口。
2. **默认同时混配官方中继与 n0 公共中继**：不采纳。无法兑现「默认不经第三方中继」的隐私政策口径，且会导致真实中继流量分布失真、无法建立有效容量观测。
3. **恢复客户端遥测上报统计中继比例**：不采纳。违反 `#949` 与 `AGENTS.md` 红线 2，改用服务端 `:9090` 聚合计数与本地用户自愿导出日志即可完成校准。
4. **仅做客户端限速或延后，不配服务端 `[limits.client.rx]`**：不采纳。无法防御未升级老版本、异常重连或外部连接占用全部主机流量配额。

## 后续拆卡与待拍板项

本方案转为「已采纳」后建议按 4 张卡推进：① **核心协议与手机双通道同步（#535 闭环）**；② **客户端官方中继识别、大文件延后与设置页适配**；③ **官方中继部署（镜像/限速/监控/7 天日志）与 `docs/runbook/relay-down.md` + 演练（#1144）**；④ **Phase 2 切默认与隐私政策/官网/`llms.txt`/威胁模型同步 + 蜂窝外网 E3 回归**。

**待 Owner 拍板的 4 个取舍**：① 服务端首期限速（256 KB/s+2 MiB 突发 vs 512 KB/s+4 MiB）；② 走官方中继自动备份延后阈值（`>20 MiB` vs `>50 MiB` vs 仅视频）；③ `relay_urls` 非空是否切 `presets::Minimal`（零 n0 发现）；④ 三级域名命名与两阶段切换节奏。
