# 0.13.1 纯局域网底座（mDNS + 直连 IP 兜底）与地区默认传输模式分流

- 状态：提议（待产品负责人拍板）
- 日期：2026-12-02
- 关联：#2248（0.13.1 追踪卡）、#535（手机双通道自建中继同步）、#1144（官方中继 SLO）、#1180（`provider.rs` 15s `online()` 阻塞）

## 结论

落实 0.13.1 三项产品定调——**国内不做官方中继、单 App 统一架构不拆包（复用现有 Bundle ID / Application ID）、首次初始化按地区分流默认传输模式**：

1. **传输层三模式枚举**：在 `crates/transport` 引入 `TransportMode`（`LanOnly` / `CustomRelay` / `PublicN0`），取代模糊的 `n0_services: bool + relay_urls`；`LanOnly` 与 `CustomRelay` 均以 `iroh::endpoint::presets::Minimal` 构造，彻底消除向 `n0.computer`（`iroh.link`）的隐式 Pkarr/DNS 与中继外联。
2. **统一纯局域网底座（三层直连兜底）**：基于仓内已锁定的 `iroh 1.5.0` 引入官方 `iroh-mdns-address-lookup 0.6.1`（零核心依赖分裂），叠加「配对二维码携带局域网 IP（`&ip=`）+ 本地持久化记住上次成功局域网 IP」作为 AP 隔离/无组播环境兜底；同时经统一 UniFFI 绑定（`mobile_ffi.rs`）同步至手机控制面 `CtrlClient` 与数据面 `BlobsProvider`（覆盖 #535）。
3. **首次初始化地区分流 + 存量非静默断连**：纯本机判定地区（iOS 优先异步读 `StoreKit.Storefront.current?.countryCode == "CHN"`，离线/`nil` 回退 `Locale`；macOS / Windows / Android 读系统 Locale 地区码 `CN`），**零 GeoIP 外联**。中国大陆新装默认 `LanOnly`（Onboarding 轻量提示，远程传输收口在「高级设置」：可填自建中继，或经手动二次确认后启用 `PublicN0`）；海外新装默认 `PublicN0`（仍局域网直连优先）。存量已配对用户遵循「读现状初始化，不写迁移」，升级后保留原可用通道语义，绝不静默断连。

## 背景

1. **仓内传输现状（已核实代码）**：
   - `Cargo.lock` 已锁定 `iroh = "1.5.0"`、`iroh-blobs = "0.103.1"`、`tokio = "1.53.3"`；`crates/transport/src/iroh_impl.rs` 当前 `TransportConfig::from_endpoints` 恒设 `n0_services = true`，以 `Endpoint::builder(presets::N0)` 绑定端点——即便用户配置了自建 `relay_urls`，`presets::N0` 仍默认挂载 `PkarrPublisher::n0_dns()` / `PkarrResolver::n0_dns()` / `DnsAddressLookup::n0_dns()`。
   - 移动端在 #1124 / #1126 后已全部统一为共享 Rust UniFFI 绑定（`crates/transport/src/mobile_ffi.rs`，Android 手写 JNI 与 `presetN0()` 已移除），但现状两端仍写死默认 n0：Android `DaemonClient.kt:106` 与 iOS `LiveTransport.swift:85` 均以 `CtrlConfig(relayUrls: [], offline: false)` 绑定 `CtrlClient`；Android `AndroidNativeIrohBlobsProvider.kt:88` 与 iOS `LiveFlowPorts.swift:51` 均调 `Provider(root)` → `BlobsProvider::new` → `TransportConfig::from_endpoints(vec![], ...)`，导致自建中继与纯局域网均无法覆盖手机双通道（#535）。
   - 配对二维码（`crates/daemon/src/pairing.rs:440`）当前仅生成 `ppf://pair?node=<64hex>&t=<24hex>[&r=<relay>]`，`crates/transport/src/pair_link.rs` 仅解析 `&r=`（及历史 `&a=`），无局域网直连 IP；无外网或 n0 不可达时配对与回连全部失败。
   - `crates/daemon/src/main.rs:737` 启动无条件 `wait_online(10s)`，`crates/transport/src/provider.rs:250` 在 `waits_for_online()` 为真时阻塞等待 `PROVIDER_ONLINE_TIMEOUT`（15s，关联 #1180）。
2. **战略与合规背景**：国内不建设官方中继服务（#1144 随之降级为按需/海外议题），且保持单 App 统一包体；须先在 `docs/decisions/` 落盘核心技术方案 ADR 待产品负责人拍板（`AGENTS.md` 红线 6）。

## 决定

### 1. 传输层三模式枚举与 `iroh 1.5.0` 映射

在 `crates/transport/src/iroh_impl.rs` 定义 `TransportMode` 并替换 `TransportConfig.n0_services`（测试用 `loopback` 保留为无 mDNS/无中继的内部隔离模式）：

| `TransportMode` | iroh `Preset` | `RelayMode` | `AddressLookup` | `wait_online` | 公网外联 |
|---|---|---|---|---|---|
| `LanOnly` | `presets::Minimal` | `RelayMode::Disabled` | `MdnsAddressLookup`（过滤 CGNAT 与 relay） | 跳过（0s 阻塞） | **零**（仅 LAN 组播与直连） |
| `CustomRelay { relay_urls }` | `presets::Minimal` | `RelayMode::custom(relays)` | `MdnsAddressLookup`（过滤 CGNAT） | 仅等待自建中继 | **仅用户自建中继**（零 n0） |
| `PublicN0` | `presets::N0` | `default_relay_mode()` | n0 Pkarr/DNS + `MdnsAddressLookup` | 沿用现有机制 | n0 公共中继/DNS（直连优先） |

- **`MdnsAddressLookup` 容错与过滤**：使用 `iroh-mdns-address-lookup = "0.6.1"`，通过 `AddrFilter` 剔除 CGNAT（`100.64.0.0/10`）与虚拟隧道地址；`LanOnly` 下同时剥离所有 `Relay` 地址。若宿主环境禁止绑定 UDP 5353（权限被拒/无组播网卡），记录 `warn` 并降级继续绑定端点，**绝不阻塞 `IrohTransport::bind`**。
- **消除 `LanOnly` 下的无意义 `online()` 阻塞（含 #1180）**：`IrohTransport::wait_online()` 在无中继模式（`LanOnly`）下直接返回 `true`（`ep.online()` 无 relay 时永不就绪），同步消除 `crates/daemon/src/main.rs:737` 启动白等 10s 与误报日志；`crates/transport/src/provider.rs` 的 `ProviderEndpoint::waits_for_online()` 亦仅在 `CustomRelay` / `PublicN0` 下返回 `true`，`LanOnly` 立即就绪。

### 2. 三层局域网直连兜底与 #535 双通道同步

1. **第一层（mDNS 自动发现）**：桌面常驻 daemon 持续发布 `_irohv1._udp`；手机端随 `CtrlClient` / `BlobsProvider` 绑定按需启停（`closeIfIdle` / `park` 时连同 `MdnsAddressLookup` `DropGuard` 一并释放，零后台常驻耗电）。
2. **第二层（二维码携带局域网 IP）**：
   - `crates/daemon/src/pairing.rs` 在生成 `ppf://pair?...` 时从 `IrohTransport::local_addr()` 筛选最多 2 个优选非 CGNAT 局域网地址（优先私有 IPv4 `192.168/10/172.16` 搭配 `local_addr()` 返回的实际监听端口——桌面首启默认 `41145`，若经 `config.toml` / `PPF_BIND_ADDR` 自定义或系统分配端口则原样保留；按需附带非裸 link-local IPv6），追加 `&ip=<addr1>[,<addr2>]`；`pair_qr.rs` 低纠错 `EcLevel::L` 下仍保持低密度易扫。
   - `crates/transport/src/pair_link.rs` 扩展解析 `&ip=` 写入 `PeerAddr`，并保持对既有 `&r=`、历史 `&a=`、纯 `node+t` 向后兼容；校验 IP:port 合法性并拒绝非单播/非法端口。`LanOnly` 仅输出 `&ip=`；`CustomRelay` 输出 `&r=<自建>&ip=<局域网>`；`PublicN0` 输出 `&r=<n0>&ip=<局域网>`。
3. **第三层（持久化记住上次成功局域网 IP）**：
   - 控制面或数据面建立 `PathKind::Lan` 连接时，提取对端已选直连 `SocketAddr`（经 `is_cgnat` 过滤），回写至本地配对记录：iOS `PairingRecord.swift` 与 Android `Stores.kt`（`Pairing`）新增可选字段 `lastLanAddrs: [String]`（默认空、兼容旧 JSON），重连拨号时合并进 `PeerAddrParts` / `peerToken`；桌面端在 `pairing_store` / 内存地址簿保留最近成功局域网地址。AP 隔离导致 mDNS 失效时，只要 IP 未变即可零配置回连。
4. **手机双通道配置同步（覆盖 #535）**：
   - `crates/transport/src/mobile_ffi.rs` 导出 `FfiTransportMode`（`LanOnly` / `CustomRelay { relay_urls }` / `PublicN0`），同时接入 `CtrlConfig.mode` 与 `Provider::with_config(root, config)`（取代无参 `Provider::new` 的写死 n0）。
   - 配对扫码解析出非 n0 自建 `&r=` 时，在确认配对后同步落盘为 `CustomRelay`（或由「高级设置」显式配置）；模式变更时原子更新本地配置并触发 `CtrlClient.shutdown()` + `Provider.park()` 重建双端点，确保控制面与 `blobs` 供数路径始终一致。

### 3. 首次初始化按地区分流与存量升级语义

| 平台 | 地区判定（纯本机，零网络请求） | CN 判据 | CN 新装默认 | 海外新装默认 |
|---|---|---|---|---|
| **iOS** | 首屏引导前异步读 `StoreKit.Storefront.current?.countryCode`；离线或 `nil` 回退 `Locale.current.region?.identifier` | `"CHN"`（Storefront）或 `"CN"`（Locale） | `LanOnly` | `PublicN0`（直连优先） |
| **macOS / Windows** | 读系统 Locale 地区码（桌面首启 `config::init_config` / `init_config_with` → `render_first_run_config` 经 IPC 落盘 `transport_mode`） | `"CN"` | `LanOnly` | `PublicN0`（直连优先） |
| **Android** | 读 `Locale.getDefault().country`（支持 `LocaleList.getDefault()[0]`） | `"CN"` | `LanOnly` | `PublicN0`（直连优先） |

- **Onboarding 与高级设置交互**：
  - CN 默认 `LanOnly`：Onboarding 仅展示轻量提示（如「当前仅在同一局域网内直连传输」），不阻塞主流程；
  - 「高级设置 → 传输模式」三选一：`仅局域网（推荐）` / `自建中继（输入 https://... URL，复用现有严格域名校验）` / `公共中继（n0）`；
  - CN 用户手动切换至 `PublicN0` 时，弹**二次确认对话框**说明「将连接海外第三方 n0 公共中继协助跨网打洞与转发（照片全程端到端加密），国内网络可能不稳定」，确认后方生效。
- **存量已配对用户升级语义（严格遵循「读现状初始化，不写迁移」）**：
  - **桌面端**（`crates/daemon/src/config.rs`）：旧 `config.toml` 无 `transport_mode` 字段时，按现状推导——`relay_urls` 非空 ⇒ `CustomRelay`；`relay_urls` 为空且已存在已配对设备 ⇒ 推导为 `PublicN0`（保住存量用户既有跨网通道，绝不静默断连）；全新安装或无已配对设备首次启动 ⇒ 按地区分流并显式写入 `transport_mode`。
  - **移动端**（Android / iOS）：偏好无存值时读 `PairingStore` 现状——若已配对且 `peerToken` 含自定义中继 ⇒ `CustomRelay`；若已配对且无模式记录 ⇒ 推导为 `PublicN0`；未配对新装 ⇒ 按地区分流初始化。

### 4. 平台底层细节（已从真实 crate 源码核实）

1. **iOS（`apps/ios/PPass/Info.plist` & `PPass.entitlements`）**：
   - **真实 Bonjour 服务类型**：经核实 `iroh-mdns-address-lookup 0.6.1`（`src/lib.rs:83`）硬编码默认 `const N0_SERVICE_NAME: &str = "irohv1"`，`swarm-discovery 0.6.6`（`src/lib.rs:384`）拼装为 `_{name}._udp.local.`，因此准确 Bonjour 服务类型字符串为 **`_irohv1._udp`**（**不是** `_iroh._udp`）。
   - **`Info.plist` 核对**：现有 `Info.plist:75-76` 已配置 `NSLocalNetworkUsageDescription`（及中英 `InfoPlist.strings`），**缺失 `NSBonjourServices`**；落地时须补充 `<key>NSBonjourServices</key><array><string>_irohv1._udp</string></array>`。
   - **Multicast Entitlement 关键门禁**：`swarm-discovery 0.6.6`（`src/socket.rs:101-282`）直接使用 BSD raw UDP 组播套接字（`224.0.0.251:5353` / `ff02::fb:5353`）。iOS 14+ 对 raw UDP 组播要求 Apple 审批的 **`com.apple.developer.networking.multicast`** entitlement（当前 `PPass.entitlements` 仅有 `application-groups`）。因此须**并行向 Apple Developer 申请 Multicast Networking 权限**；在审批通过前（或用户拒绝本地网络权限时），mDNS 静默降级，由二维码 `&ip=` + 持久化 `lastLanAddrs` 兜底保证可用。若审批长期受阻，备选在 iOS 侧通过 `Network.framework`（`NWBrowser`/`NWListener` 仅需 `NSBonjourServices`）做 Bonjour 桥接。
2. **Android（`apps/android/app/src/main/AndroidManifest.xml` & `MulticastLock`）**：
   - `AndroidManifest.xml` 当前缺失 `android.permission.CHANGE_WIFI_MULTICAST_STATE`（普通权限，安装即授、无弹窗），须新增声明。
   - 封装 `MulticastLockGuard`（`WifiManager.createMulticastLock("ppass-mdns")`、`setReferenceCounted(false)`）：**仅在扫码配对页、前台活跃探测/建连窗口及 `FlowTransferForegroundService` 建连阶段持有**，建连进入数据流或退后台/`closeIfIdle`/`park` 时立即 `release()`，避免阻塞 Wi-Fi 省电滤包。
3. **macOS / Windows 多网卡与防火墙**：
   - `swarm-discovery` 默认 `IpClass::Auto`（IPv4 优先发查询，按收包协议回包），多网卡下借助 `AddrFilter` 剔除 CGNAT/虚拟网卡、跳过无接口索引的裸 IPv6 `fe80::` 跨机提示（优先 RFC 1918 IPv4）；Windows Defender 首次放行专用网络 UDP 5353/41145，企业网/防病毒禁组播时走 `&ip=` + `lastLanAddrs` 兜底。

## 理由

- **本质保证**：在无官方中继与单包体前提下，既要让国内用户在纯局域网零外网、零外部依赖开箱即用，又要让海外用户保留跨网可用性、让自建用户真正脱离 n0 第三方依赖（#535），同时不因升级静默断开存量配对。
- **行业标准对齐**：mDNS/DNS-SD 对齐 RFC 6762 / RFC 6763；iOS 本地网络权限与 Bonjour 声明对齐 Apple TN3179；Android 组播锁按需持放对齐 AOSP 省电指引；地区分流采用设备本地 `StoreKit.Storefront` + `Locale`，严守 P-Pass 零遥测、零 GeoIP 隐私红线（`AGENTS.md` 红线 2）。

## 后果

### 1. 核心路径与适应度门禁影响

- **命中 `.github/core-paths.txt`（人控）**：`crates/transport/**`、`crates/daemon/src/{pairing.rs,pairing_store.rs}`、`crates/storage/**`（若 `lastLanAddrs` 持久化进配对表）、`apps/ios/PPass/{Info.plist,PPass.entitlements,Live/{LiveTransport,LivePairing,PairingRecord}.swift}`、`apps/android/app/src/main/{AndroidManifest.xml,java/com/hawkeyexb/ppass/transport/{DaemonClient,PairFlow,PeerAddrToken,Stores}.kt}`。
- **`tools/check-egress.py`**：`iroh-mdns-address-lookup` / `swarm-discovery` 非 `HTTP_DEPS` 亦非 `BANNED_DEPS`；`crates/transport/src/iroh_impl.rs` 已登记在 `tools/egress-allowlist.txt`（仅更新用途说明）；iOS `StoreKit.Storefront.current` 不触发 `SWIFT` 网络正则且无外联 host；**零新增外联白名单条目**。
- **`tools/check-autostart.py` 与 `tools/check-disk-growth.py`**：无新增自启/后台拉起点；模式与 `lastLanAddrs` 复用既有 `config.toml` / `pairing.json` / 偏好存储，**不新增落盘目录**，严守 1x 占盘。
- **`deny.toml` 许可证**：新增依赖 `iroh-mdns-address-lookup 0.6.1`（MIT OR Apache-2.0）、`swarm-discovery 0.6.6`（Apache-2.0）、`acto 0.8.2`（Apache-2.0 OR MIT）、`hickory-proto 0.26.4`（MIT OR Apache-2.0）全部在 `allow` 白名单内。

### 2. 代价、风险与回滚

- **已知限制**：处于 `LanOnly` 且路由器开启 AP 隔离（禁用组播）时，若电脑 DHCP 更换了局域网 IP，需重新扫码一次刷新 `&ip=`。
- **iOS 审批前置**：`com.apple.developer.networking.multicast` 需由产品负责人用 Apple Developer 账号提交审批；审批完成前 iOS 仍可通过二维码 `&ip=` + `lastLanAddrs` 完成纯局域网配对与备份。
- **回滚策略**：手机端 `pairing.json`（`ignoreUnknownKeys` / `Codable` 默认值）可安全回滚；桌面端因旧版 `crates/daemon/src/config.rs` 的 `Overlay` 启用了 `#[serde(deny_unknown_fields)]`，若需从 0.13.1 降级回旧版 daemon，须先从 `config.toml` 移除 `transport_mode` 行（否则旧版 daemon 会因未知字段拒启）。线上无需降级时，亦可随时将地区默认切回 `PublicN0` 或停用 mDNS 挂载而不影响已有配对数据。

## 备选

1. **国内部署官方中继服务**：不采纳。面临持续带宽费用、运维值守与合规备案成本，不符合单人维护定位（#1144 同步暂缓）。
2. **拆分为国内版 / 海外版两个独立 App 包**：不采纳。双 Bundle ID / 双发版链 / 双审核成本过高，且跨区切换账号体验割裂。
3. **联网请求 GeoIP 接口判定地区**：不采纳。违背零遥测/最小外联红线，且离线首启不可用。
4. **仅靠二维码携带局域网 IP，不接 mDNS**：不采纳。家庭路由 DHCP 租期到期电脑换 IP 后即失联，无法达到开箱免维护体验。

## 技术实证（`/tmp/ppass-mdns-spike`）

在仓库外独立项目 `/tmp/ppass-mdns-spike`（锁定与仓内 `Cargo.lock` 一致的 `iroh = "=1.5.0"`、`iroh-blobs = "=0.103.1"`、`iroh-mdns-address-lookup = "=0.6.1"`）完成依赖解析与真实集成测试验证：

1. **依赖兼容性与零分裂验证**：
   - `iroh 1.5.0` 无内置 `address-lookup-mdns` feature，mDNS 发现由官方独立 crate **`iroh-mdns-address-lookup = "0.6.1"`**（底层 `swarm-discovery = "0.6.6"`）提供。
   - 命令：`cargo tree --manifest-path /tmp/ppass-mdns-spike/Cargo.toml -e normal -d | grep -E '^(iroh|tokio|noq|rustls|swarm-discovery|hickory)'`
   - 结果：输出为空（`iroh v1.5.0`、`iroh-base v1.5.0`、`iroh-blobs v0.103.1`、`noq v1.5.0`、`rustls v0.23.46`、`tokio` 全依赖树单一版本，**零分裂**）。
2. **双用例真实集成测试（经 `tools/heavy-lock` 执行）**：
   - 命令：`./tools/heavy-lock cargo test --manifest-path /tmp/ppass-mdns-spike/Cargo.toml -- --nocapture --test-threads=1`
   - 真实输出：
     ```text
     running 2 tests
     test case_a_minimal_preset_mdns_discovery_without_internet ... [case_a] ok in 786.328584ms: server=71e45fc0d2 paths=1 direct_ips=[Ip(10.1.150.113:64782)]
     ok
     test case_b_explicit_socket_addr_fallback_when_mdns_unavailable ... [case_b] counter-proof (bare EndpointId fails as expected): No addressing information available
     [case_b] ok in 24.487959ms: server=504e849fb8 explicit_addrs=[127.0.0.1:54161, [::1]:51524]
     ok

     test result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.82s
     ```
   - 结论：用例 A 证明两节点仅配 `presets::Minimal` + `RelayMode::Disabled` + `MdnsAddressLookup`（`home_relay_status` 为空），仅凭 bare `EndpointId` 即可在 ~0.79s 内完成 mDNS 发现、QUIC 建连与自定义 ALPN `ppf/ctrl/1` 双向流收发；用例 B 先反证无 mDNS/无地址提示时必报 `No addressing information available`，再验证显式直连 `SocketAddr` 在 ~24ms 内稳定建连收发。

## 拆卡建议（拍板后按序推进）

1. **卡 1（核心 · 传输底座）**：`crates/transport` 引入 `TransportMode`（`LanOnly`/`CustomRelay`/`PublicN0`）、接入 `iroh-mdns-address-lookup 0.6.1` 与 `AddrFilter`、`IrohTransport::wait_online` 与 `provider.rs` 在 `LanOnly` 直接就绪（含 E2 断外网 mDNS 与反证测试）。
2. **卡 2（核心 · 配对串与 daemon 配置）**：`crates/daemon/src/{config.rs,pairing.rs,pairing_store.rs,main.rs}`、`crates/storage/**`（若扩展配对表）与 `crates/transport/src/pair_link.rs` 支持 `transport_mode` 配置（含存量无迁移推导与 `main.rs` 跳过 `LanOnly` 中继等待）、二维码 `&ip=`（实际监听端口）编解码及桌面 `lastLanAddrs` 持久化。
3. **卡 3（核心 · 手机双通道 UniFFI 同步，关闭 #535）**：`crates/transport/src/mobile_ffi.rs`、`apps/ios/PPass/Live/{LiveTransport,LivePairing,LiveFlowPorts,PairingRecord}.swift`、`apps/android/.../{DaemonClient,PeerAddrToken,Stores,PairFlow,AndroidNativeIrohBlobsProvider}.kt` 全链路透传 `FfiTransportMode` 与 `lastLanAddrs` 刷新。
4. **卡 4（盯梢 · 地区默认初始化与高级设置 UI）**：三端地区判定（iOS `StoreKit.Storefront` + `Locale`；桌面/Android `Locale`）、CN Onboarding 轻量提示、三端「高级设置 → 传输模式」与 CN 切 `PublicN0` 二次确认弹窗及 i18n 同步。
5. **卡 5（核心 · 平台组播权限与 E3 真机验收）**：iOS `Info.plist` 补 `NSBonjourServices: [_irohv1._udp]` 与 `PPass.entitlements` 接 Apple Multicast entitlement（并行提审）；Android `AndroidManifest.xml` 补 `CHANGE_WIFI_MULTICAST_STATE` 与 `MulticastLockGuard` 生命周期；四端断外网局域网配对/传输 + AP 隔离回退真机实证。
