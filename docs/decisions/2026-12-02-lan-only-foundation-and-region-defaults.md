# 0.13.1 纯局域网底座（mDNS + 直连 IP 兜底）与地区默认传输模式分流

- 状态：提议（暂缓实现：2026-12-03 产品负责人决定优先完成核心体验闭环，暂不拆卡开发；重启时再拍板转为「已采纳」）
- 日期：2026-12-02
- 关联：#2248（0.13.1 追踪卡）、#535（手机双通道自建中继同步）、#1144（官方中继 SLO）、#1180（`provider.rs` 15s `online()` 阻塞）

## 结论

落实 0.13.1 极简定调——**国内不做官方中继、单 App 统一架构不拆包（复用现有 Bundle ID / Application ID）、仅桌面端做首次地区初值判定与中继配置、手机端彻底移除地区判断成为纯跟随客户端**：

1. **传输层三模式枚举**：在 `crates/transport` 引入 `TransportMode`（`LanOnly` / `CustomRelay` / `PublicN0`），取代模糊的 `n0_services: bool + relay_urls`；`LanOnly` 与 `CustomRelay` 均以 `iroh::endpoint::presets::Minimal` 构造，彻底消除向 `n0.computer`（`iroh.link`）的隐式 Pkarr/DNS 与中继外联。
2. **统一纯局域网底座（三层直连兜底）**：基于仓内已锁定的 `iroh 1.5.0` 引入官方 `iroh-mdns-address-lookup 0.6.1`（零核心依赖分裂），叠加「配对二维码携带 `mode + lan_addrs + relay_urls` + 本地持久化记住上次成功局域网 IP」作为 AP 隔离/无组播环境兜底；同时经统一 UniFFI 绑定（`mobile_ffi.rs`）同步至手机控制面 `CtrlClient` 与数据面 `BlobsProvider`（覆盖 #535）。
3. **桌面唯一地区初值判定 + 手机纯跟随（未配对 0 外联）**：
   - **Desktop（macOS / Windows）**：仅首次无配置初始化时读取系统准确 Region（只看地区码、不看语言；获取不到按 CN / `LanOnly` 保守兜底），**零 GeoIP 外联**。海外准确地区默认 `PublicN0`（家里仍优先 mDNS + 内网 IP 秒直连，外出走 n0 兜底）；CN 或地区未知默认 `LanOnly`，对外明确口径为「默认纯局域网直传，需要远程访问请配置自建中继（`CustomRelay`）」。CN Desktop Onboarding 出码页直接展示配对二维码、**零拦截可自然跳过**，仅给轻量提示「同一 Wi-Fi 下扫码直连」，出码页/设置页支持配置自建中继（保存实时刷新二维码）并附轻量 **FAQ 链接**说明远程访问与自建方法；CN 界面**不主动推荐、不显眼暴露** `PublicN0` 开关（懂行用户可自行查阅 FAQ / 文档后在高级配置或自定义中继中填写/开启）。
   - **手机端（iOS / Android）**：**彻底移除一切地区判断**，自身无内置默认中继、未配对 0 外联；扫码建连时完全跟随桌面二维码携带的 `mode + lan_addrs + relay_urls` 并落盘；配对后桌面变更配置经加密 `hello` 握手自动同步；在「更多 → 连接方式」低调展示当前模式并保留应急手动修改或重新扫码刷新入口（防死锁）。
   - **存量老用户升级**：遵循「读现状初始化，不写迁移」，已配对存量用户升级后保留原可用通道语义，绝不静默断连。

## 背景

1. **仓内传输现状（已核实代码）**：
   - `Cargo.lock` 已锁定 `iroh = "1.5.0"`、`iroh-blobs = "0.103.1"`、`tokio = "1.53.3"`；`crates/transport/src/iroh_impl.rs` 当前 `TransportConfig::from_endpoints` 恒设 `n0_services = true`，以 `Endpoint::builder(presets::N0)` 绑定端点——即便用户配置了自建 `relay_urls`，`presets::N0` 仍默认挂载 `PkarrPublisher::n0_dns()` / `PkarrResolver::n0_dns()` / `DnsAddressLookup::n0_dns()`。
   - 移动端在 #1124 / #1126 后已全部统一为共享 Rust UniFFI 绑定（`crates/transport/src/mobile_ffi.rs`，Android 手写 JNI 与 `presetN0()` 已移除），但现状两端仍写死默认 n0：Android `DaemonClient.kt:106` 与 iOS `LiveTransport.swift:85` 均以 `CtrlConfig(relayUrls: [], offline: false)` 绑定 `CtrlClient`；Android `AndroidNativeIrohBlobsProvider.kt:88` 与 iOS `LiveFlowPorts.swift:51` 均调 `Provider(root)` → `BlobsProvider::new` → `TransportConfig::from_endpoints(vec![], ...)`，导致自建中继与纯局域网均无法覆盖手机双通道（#535）。
   - 配对二维码（`crates/daemon/src/pairing.rs:440`）当前仅生成 `ppf://pair?node=<64hex>&t=<24hex>[&r=<relay>]`，`crates/transport/src/pair_link.rs` 仅解析 `&r=`（及历史 `&a=`），既无模式声明也无局域网直连 IP；无外网或 n0 不可达时配对与回连全部失败。
   - `crates/daemon/src/main.rs:737` 启动无条件 `wait_online(10s)`，`crates/transport/src/provider.rs:250` 在 `waits_for_online()` 为真时阻塞等待 `PROVIDER_ONLINE_TIMEOUT`（15s，关联 #1180）。
2. **战略与合规背景**：国内不建设官方中继服务（#1144 随之降级为按需/海外议题），且保持单 App 统一包体；由桌面端作为唯一配置源头、手机端纯跟随，既避免双端地区判定分裂，又保证未配对手机零外联；须先在 `docs/decisions/` 落盘核心技术方案 ADR 待产品负责人拍板（`AGENTS.md` 红线 6）。

## 决定

### 1. 传输层三模式枚举与 `iroh 1.5.0` 映射

在 `crates/transport/src/iroh_impl.rs` 定义 `TransportMode` 并替换 `TransportConfig.n0_services`（测试用 `loopback` 保留为无 mDNS/无中继的内部隔离模式）：

| `TransportMode` | iroh `Preset` | `RelayMode` | `AddressLookup` | `wait_online` | 公网外联 |
|---|---|---|---|---|---|
| `LanOnly` | `presets::Minimal` | `RelayMode::Disabled` | `MdnsAddressLookup`（过滤 CGNAT 与 relay） | 跳过（0s 阻塞） | **零**（仅 LAN 组播与直连） |
| `CustomRelay { relay_urls }` | `presets::Minimal` | `RelayMode::custom(relays)` | `MdnsAddressLookup`（过滤 CGNAT） | 仅等待自建中继 | **仅用户自建中继**（零 n0） |
| `PublicN0` | `presets::N0` | `default_relay_mode()` | n0 Pkarr/DNS + `MdnsAddressLookup` | 沿用现有机制 | n0 公共中继/DNS（直连优先） |

- **`MdnsAddressLookup` 容错与过滤**：使用 `iroh-mdns-address-lookup = "0.6.1"`，通过 `AddrFilter` 剔除 CGNAT（`100.64.0.0/10`）与虚拟隧道地址；`LanOnly` 下同时剥离所有 `Relay` 地址。若宿主环境禁止绑定 UDP 5353（权限被拒/无组播网卡），记录 `warn` 并降级继续绑定端点，**绝不阻塞 `IrohTransport::bind`**。
- **消除 `LanOnly` 下的无意义 `online()` 阻塞**：`IrohTransport::wait_online()` 在无中继模式（`LanOnly`）下直接返回 `true`（`ep.online()` 无 relay 时永不就绪），同步消除 `crates/daemon/src/main.rs:737` 启动白等 10s 与误报日志；`crates/transport/src/provider.rs` 的 `ProviderEndpoint::waits_for_online()` 亦仅在 `CustomRelay` / `PublicN0` 下返回 `true`，`LanOnly` 立即就绪（注：`PublicN0` / `CustomRelay` 下网络恢复仍由 #1180 独立跟踪，不因本方案关闭）。

### 2. 三层局域网直连兜底、手机纯跟随与 #535 双通道同步

1. **第一层（mDNS 自动发现）**：桌面常驻 daemon 持续发布 `_irohv1._udp`；手机端未配对时不绑定网络端点（0 外联），配对后随 `CtrlClient` / `BlobsProvider` 按需启停（`closeIfIdle` / `park` 时连同 `MdnsAddressLookup` `DropGuard` 一并释放，零后台常驻耗电）。
2. **第二层（二维码携带 `mode + lan_addrs + relay_urls`）**：
   - `crates/daemon/src/pairing.rs` 生成 `ppf://pair?node=<64hex>&t=<24hex>&m=<lan|custom|n0>[&r=<relay1>[,<relay2>]][&ip=<addr1>[,<addr2>]]`：
     - `&ip=` 从 `IrohTransport::local_addr()` 筛选最多 2 个优选非 CGNAT 局域网地址（优先私有 IPv4 `192.168/10/172.16` 搭配 `local_addr()` 返回的实际监听端口——桌面首启默认 `41145`，若经 `config.toml` / `PPF_BIND_ADDR` 自定义或系统分配端口则原样保留；按需附带非裸 link-local IPv6），`pair_qr.rs` 低纠错 `EcLevel::L` 下保持低密度易扫；
     - `LanOnly` 仅输出 `&m=lan&ip=...`；`CustomRelay` 输出 `&m=custom&r=<自建>&ip=...`；`PublicN0` 输出 `&m=n0[&r=<n0>]&ip=...`。
   - `crates/transport/src/pair_link.rs` 扩展解析 `&m=`、`&r=`（支持多地址校验）与 `&ip=`（校验单播 IP:port），并兼容既有无 `&m=` 的旧版二维码（缺 `&m=` 时按兼容旧桌面推导为 `PublicN0` 或按 `&a=` 解析）。
3. **第三层（持久化记住上次成功局域网 IP）**：
   - 控制面或数据面建立 `PathKind::Lan` 连接时，提取对端已选直连 `SocketAddr`（经 `is_cgnat` 过滤），回写至本地配对记录：iOS `PairingRecord.swift`（采用 `Optional` 字段或自定义 `init(from:)` 的 `decodeIfPresent`，确保旧 `pairing.json` 缺键绝不抛错触发误判未配对）与 Android `Stores.kt`（`Pairing` 默认值 + `ignoreUnknownKeys`）新增可选字段 `transportMode`、`relayUrls`、`lastLanAddrs`，重连拨号时合并进 `PeerAddrParts` / `peerToken`；桌面端在 `pairing_store` / 内存地址簿保留最近成功局域网地址。AP 隔离导致 mDNS 失效时，只要 IP 未变即可零配置回连。
4. **手机纯跟随与配对后加密 `hello` 同步（覆盖 #535 + 防死锁）**：
   - **双通道同源（#535）**：`crates/transport/src/mobile_ffi.rs` 导出 `FfiTransportMode`（`LanOnly` / `CustomRelay { relay_urls }` / `PublicN0`），同时接入 `CtrlConfig.mode` 与 `Provider::with_config(root, config)`（取代无参 `Provider::new` 的写死 n0）。扫码时手机先解析二维码得到 `mode + relay_urls + lan_addrs`，再以对应模式绑定 `CtrlClient` 建连；SPAKE2 验签通过后原子落盘并同步应用到 `BlobsProvider`。
   - **配对后自动同步**：在 `crates/proto/src/msgs.rs` 的 `Hello`（以及 iOS `PPassCore/Proto`、Android `proto` 镜像模型）新增可选字段 `transport_config: Option<TransportSyncConfig>`（含 `mode` 与 `relay_urls`，沿用 `Hello` 既有规则：仅向已配对成员下发、未配对 peer 一律省略，旧客户端按 `ignoreUnknownKeys` / `#[serde(default)]` 安全忽略）。桌面修改传输模式或自建中继后，在手机未启用本地手动覆盖时，下次加密 `hello` 握手即自动更新本地落盘配置并重建双端点（`CtrlClient.shutdown()` + `Provider.park()`）。
   - **防死锁补丁与优先级**：在手机端「更多 → 连接方式」低调展示当前模式（`仅局域网` / `自建中继` / `公共中继`），同时保留**应急手动修改**（编辑自建中继地址或切换模式）与**重新扫码刷新连接**入口，防止电脑更换自建中继域名时手机离线无法经 `hello` 同步导致失联死锁；手动修改后标记本地覆盖（与桌面 `hello` 配置一致时自动清标收敛，不一致时不静默回滚，直至用户重扫或点「跟随电脑」）。

### 3. Desktop 唯一地区初值判定与存量升级语义

- **桌面端首次无配置初始化（唯一地区判定点，零网络请求）**：
  - 仅当桌面端首次初始化（无既有 `config.toml`，经 `config::init_config` / `init_config_with` → `render_first_run_config` 由 IPC 调起）时，调用 `crates/platform/` 的系统地区接口读取 **OS Region 码（只看 Region，不看界面语言**——macOS 读系统 Locale Country/Region Code，Windows 读 `GetUserGeoID` / `GetGeoInfoEx` ISO 3166-1 alpha-2）；**无法获取地区码、为空或格式异常时，保守按 `CN` / `LanOnly` 兜底**。
  - **海外准确地区（非 `CN` 且合法）**：默认写入 `PublicN0`（同局域网仍优先 mDNS + 内网 IP 秒直连，外出自动走 n0 兜底）。
  - **CN 或地区未知**：默认写入 `LanOnly`。对外明确口径与引导为**「默认纯局域网直传，需要远程访问请配置自建中继（`CustomRelay`）」**：
    - **Onboarding 出码页零拦截**：直接展示配对二维码，**零拦截可自然跳过**（不弹阻断框），仅提供轻量提示「同一 Wi-Fi 下扫码直连」；
    - **自建中继与 FAQ 入口**：出码页（如轻挂「家人不在同一 Wi-Fi？」）与桌面设置页均允许配置自建中继（`CustomRelay`，保存后二维码立即刷新带入最新 `mode + relay_urls + lan_addrs`），并附轻量 **FAQ 链接**（复用白名单官网域名 `p-pass.hawkeye-xb.com`）说明远程访问与自建配置方法；
    - **不主动暴露或推销 `n0`**：CN 界面**不主动推荐、不显眼暴露** `PublicN0` 公共中继开关；有动手能力的用户自行查阅 FAQ / 文档研究出 `n0` 后，可在高级配置（如 `config.toml` 或折叠的高级选项）或自定义中继中自行填写/开启即可。
- **手机端（iOS / Android）**：**不做任何地区判定**，无内置默认中继、未配对 0 外联，完全跟随桌面。
- **存量老用户升级语义（严格遵循「读现状初始化，不写迁移」）**：
  - **桌面端**（`crates/daemon/src/config.rs`）：旧 `config.toml` 无 `transport_mode` 字段时，按现状推导——`relay_urls` 非空 ⇒ `CustomRelay`；`relay_urls` 为空且已存在已配对设备 ⇒ 推导为 `PublicN0`（保住存量用户既有跨网通道，绝不静默断连）；全新安装（无 `config.toml`）才走上述地区判定并显式写入 `transport_mode`。
  - **移动端**（Android / iOS）：`pairing.json` 缺模式字段时读 `PairingStore` 现状——若已配对且 `peerToken` 含非 n0 自定义中继 ⇒ `CustomRelay`；若已配对且无模式记录 ⇒ 推导为 `PublicN0`（绝不静默断连），连上新版桌面后由加密 `hello` 自动收敛；未配对新装保持无模式/0 外联直到扫码。

### 4. 平台底层细节（已从真实 crate 源码核实）

1. **iOS（`apps/ios/PPass/Info.plist` & `Network.framework`）**：
   - **真实 Bonjour 服务类型**：经核实 `iroh-mdns-address-lookup 0.6.1`（`src/lib.rs:83`）硬编码默认 `const N0_SERVICE_NAME: &str = "irohv1"`，`swarm-discovery 0.6.6`（`src/lib.rs:384`）拼装为 `_{name}._udp.local.`，因此准确 Bonjour 服务类型字符串为 **`_irohv1._udp`**（**不是** `_iroh._udp`）。
   - **`Info.plist` 核对**：现有 `Info.plist:75-76` 已配置 `NSLocalNetworkUsageDescription`（及中英 `InfoPlist.strings`），**缺失 `NSBonjourServices`**；落地时须补充 `<key>NSBonjourServices</key><array><string>_irohv1._udp</string></array>`。
   - **首选路径（第一性原理推荐）：Apple 原生 `Network.framework`（`NWBrowser`）**：iOS 端由 Swift 侧调用 `NWBrowser` 监听 `_irohv1._udp`，配合 `Info.plist` 的 `NSBonjourServices` 将发现的对端地址经地址提示注入连接（桌面常驻 `iroh-mdns-address-lookup` 持续广播，手机作为主动发起连接的客户端无需常驻广播）。该路径**零 Apple Multicast entitlement 审批门槛**，且与 PhotoKit/MediaStore 一样把局域网广播能力交由 OS 原生托管；用户拒绝本地网络权限或处于受限网络环境时，静默降级至二维码 `&ip=` + 持久化 `lastLanAddrs` 兜底。
   - **备选路径：Rust `swarm-discovery` raw UDP 组播 + Multicast Entitlement**：`swarm-discovery 0.6.6`（`src/socket.rs:101-282`）直接使用 BSD raw UDP 组播套接字（`224.0.0.251:5353` / `ff02::fb:5353`），在 iOS 14+ 须申请 Apple 审批的 **`com.apple.developer.networking.multicast`** entitlement（当前 `PPass.entitlements` 仅有 `application-groups`）。仅当需要 iOS 侧与 Rust 发现实现完全同构且已完成 Apple entitlement 审批时作为备选启用。
2. **Android（`apps/android/app/src/main/AndroidManifest.xml` & `MulticastLock`）**：
   - `AndroidManifest.xml` 当前缺失 `android.permission.CHANGE_WIFI_MULTICAST_STATE`（普通权限，安装即授、无弹窗），须新增声明。
   - 封装 `MulticastLockGuard`（`WifiManager.createMulticastLock("ppass-mdns")`、`setReferenceCounted(false)`）：**仅在扫码配对页、前台活跃探测/建连窗口及 `FlowTransferForegroundService` 建连阶段持有**，建连进入数据流或退后台/`closeIfIdle`/`park` 时立即 `release()`，避免阻塞 Wi-Fi 省电滤包。
3. **macOS / Windows 多网卡与防火墙**：
   - `swarm-discovery` 默认 `IpClass::Auto`（IPv4 优先发查询，按收包协议回包），多网卡下借助 `AddrFilter` 剔除 CGNAT/虚拟网卡、跳过无接口索引的裸 IPv6 `fe80::` 跨机提示（优先 RFC 1918 IPv4）；Windows Defender 首次放行专用网络 UDP 5353/41145，企业网/防病毒禁组播时走 `&ip=` + `lastLanAddrs` 兜底。

## 理由

- **本质保证**：桌面端是照片库与配对锚点，由桌面端作为唯一地区初值判定与中继配置源头、手机端纯跟随，天然消除「电脑与手机判出不同模式导致连不上」的裂脑问题，并让未配对手机做到真正零外联；同时覆盖国内纯局域网开箱、海外 `PublicN0` 兜底、自建中继双通道零 n0（#535）及存量用户无感升级。
- **iOS 局域网发现的第一性原理选型**：iOS 把局域网组播与 mDNS 服务发现视作 OS 级受控能力（类似媒体库归属 PhotoKit/MediaStore），App 只应消费系统提供的服务发现能力而非在沙箱内自建 raw UDP 5353 组播收发栈。优先采用 `Network.framework`（`NWBrowser` 监听 `_irohv1._udp` + `Info.plist` 声明 `NSBonjourServices`）即可满足「发现桌面 `_irohv1._udp` 服务」的本质需求，彻底免除 `com.apple.developer.networking.multicast` 额外审批阻塞，并把 Rust `swarm-discovery` + Multicast entitlement 降为备选方案。
- **行业标准对齐**：mDNS/DNS-SD 对齐 RFC 6762 / RFC 6763；iOS 本地网络权限、Bonjour 声明与 `NWBrowser` 使用对齐 Apple TN3179；Android 组播锁按需持放对齐 AOSP 省电指引；仅桌面端本机读 OS Region（不看语言、不发 GeoIP），严守 P-Pass 零遥测、零多余外联红线（`AGENTS.md` 红线 2）。

## 后果

### 1. 核心路径与适应度门禁影响

- **命中 `.github/core-paths.txt`（人控）**：`crates/transport/**`、`crates/proto/**`、`crates/daemon/src/{pairing.rs,pairing_store.rs}`、`crates/storage/**`（若 `lastLanAddrs` 持久化进配对表）、`crates/platform/src/{macos.rs,windows.rs}`（若系统 Region 探测落在这两文件；新建独立 `region.rs` 则不触碰既有文件）、`apps/ios/PPass/{Info.plist,Live/{LiveTransport,LivePairing,PairingRecord}.swift}`（仅备选 raw UDP 方案时涉及 `PPass.entitlements`）、`apps/ios/Packages/PPassCore/Sources/PPassCore/Proto/**`、`apps/android/app/src/main/{AndroidManifest.xml,java/com/hawkeyexb/ppass/transport/{DaemonClient,PairFlow,PeerAddrToken,Stores}.kt}`。
- **`tools/check-egress.py`**：`iroh-mdns-address-lookup` / `swarm-discovery` 非 `HTTP_DEPS` 亦非 `BANNED_DEPS`；`crates/transport/src/iroh_impl.rs` 已登记在 `tools/egress-allowlist.txt`（仅更新用途说明）；手机端无地区/StoreKit 探测且未配对 0 外联；**零新增外联白名单条目**。
- **`tools/check-autostart.py` 与 `tools/check-disk-growth.py`**：无新增自启/后台拉起点；模式与 `lastLanAddrs` 复用既有 `config.toml` / `pairing.json`，**不新增落盘目录**，严守 1x 占盘。
- **`deny.toml` 许可证**：新增依赖 `iroh-mdns-address-lookup 0.6.1`（MIT OR Apache-2.0）、`swarm-discovery 0.6.6`（Apache-2.0）、`acto 0.8.2`（Apache-2.0 OR MIT）、`hickory-proto 0.26.4`（MIT OR Apache-2.0）全部在 `allow` 白名单内。

### 2. 代价、风险与回滚

- **已知限制**：处于 `LanOnly` 且路由器开启 AP 隔离（禁用组播）时，若电脑 DHCP 更换了局域网 IP，需在手机端重新扫码刷新 `&ip=`；若电脑在手机离线期间更换了自建中继域名，用户可通过手机「更多 → 连接方式」手动修改或重扫二维码解除死锁。
- **iOS 组播审批与降级**：默认采用 `Network.framework`（`NWBrowser` + `NSBonjourServices`），无需申请 Apple `com.apple.developer.networking.multicast` 审批；仅当启用备选 Rust `swarm-discovery` raw UDP 方案时才需额外提交该 entitlement 审批。若用户拒绝本地网络权限，iOS 仍可通过二维码 `&ip=` + `lastLanAddrs` 完成纯局域网配对与备份。
- **回滚策略**：手机端 `pairing.json`（`ignoreUnknownKeys` / `Codable` 默认值）与 `Hello.transport_config` 可选字段均可安全回滚；桌面端因旧版 `crates/daemon/src/config.rs` 的 `Overlay` 启用了 `#[serde(deny_unknown_fields)]`，若需从 0.13.1 降级回旧版 daemon，须先从 `config.toml` 移除 `transport_mode` 行（否则旧版 daemon 会因未知字段拒启）。线上无需降级时，亦可随时切回默认配置或停用 mDNS 挂载而不影响已有配对数据。

## 备选

1. **手机端也各自做地区判定（如 iOS 读 `StoreKit.Storefront`、Android 读 `Locale`）**：不采纳。已由产品负责人拍板否决——手机端作为配对跟随者无需独立维护地区默认值，否则不仅增加双端实现与审核/账号区错位复杂度，还会造成手机与电脑初值不一致。
2. **国内部署官方中继服务 / 拆分为国内版与海外版双包**：不采纳。维护、带宽与合规成本过高，双 Bundle ID / 双发版链割裂体验（#1144 同步暂缓）。
3. **联网请求 GeoIP 接口判定地区**：不采纳。违背零遥测/最小外联红线，且离线首启不可用。
4. **仅靠二维码携带局域网 IP，不接 mDNS**：不采纳。家庭路由 DHCP 换 IP 即失联，无法达到开箱免维护体验。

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
   - 结论：用例 A 证明两节点仅配 `presets::Minimal` + `RelayMode::Disabled` + `MdnsAddressLookup`（`home_relay_status` 为空），仅凭 bare `EndpointId` 即可在 ~0.78s 内完成 mDNS 发现、QUIC 建连与自定义 ALPN `ppf/ctrl/1` 双向流收发；用例 B 先反证无 mDNS/无地址提示时必报 `No addressing information available`，再验证显式直连 `SocketAddr` 在 ~24ms 内稳定建连收发。
3. **本次实证未覆盖边界（重启实现时必须补齐为强制 E3 验收项）**：
   - 本次 `/tmp/ppass-mdns-spike` 仅为单机 macOS 实证，**未覆盖**以下三类真实场景，重启拆卡时全部列为强制 E3 真机验收项：
     1. **无 Multicast entitlement 的 iPhone 真机**：实测 `Info.plist` 声明 `NSBonjourServices: [_irohv1._udp]` + `NWBrowser` 桥接（及用户首次授予/拒绝本地网络权限）下的 mDNS 发现与 `&ip=` 降级行为。
     2. **Windows Defender 首次运行防火墙弹窗**：实测 Windows 首次绑定 UDP 5353 / 41145 时系统防火墙放行与拒绝场景下的发现及直连表现。
     3. **路由器开启 AP 隔离（Client Isolation）场景**：实测局域网组播被路由器隔离时，由二维码 `&ip=` 与持久化 `lastLanAddrs` 兜底完成建连及回连的真实表现。

## 拆卡建议（拍板后按序推进）

1. **卡 1（核心 · 传输底座）**：`crates/transport` 引入 `TransportMode`（`LanOnly`/`CustomRelay`/`PublicN0`）、接入 `iroh-mdns-address-lookup 0.6.1` 与 `AddrFilter`、`IrohTransport::wait_online` 与 `provider.rs` 在 `LanOnly` 直接就绪（含 E2 断外网 mDNS 与反证测试）。
2. **卡 2（核心 · 桌面地区初值、配对串与 `hello` 同步协议）**：`crates/platform/`（桌面 OS Region 读取，缺失按 CN 兜底）、`crates/proto/src/msgs.rs`（`Hello.transport_config`）、`crates/daemon/src/{config.rs,pairing.rs,pairing_store.rs,main.rs}`、`crates/storage/**`（若扩展配对表）与 `crates/transport/src/pair_link.rs` 支持 `transport_mode`（含存量无迁移推导与 `main.rs` 跳过 `LanOnly` 中继等待）、二维码 `&m=&r=&ip=`（实际监听端口）编解码及桌面 `lastLanAddrs` 持久化（含 E2 合同测试：旧 `config.toml` 无迁移推导、未知地区保守回退 `LanOnly`、`&m=&r=&ip=` 往返与非法参数反证、`Hello.transport_config` 仅向已配对成员下发）。
3. **卡 3（核心 · 手机纯跟随与双通道 UniFFI 同步，关闭 #535）**：`crates/transport/src/mobile_ffi.rs`、`apps/ios/Packages/PPassCore/Sources/PPassCore/Proto/**`、`apps/ios/PPass/Live/{LiveTransport,LivePairing,LiveFlowPorts,PairingRecord}.swift`、`apps/android/.../{proto,transport/{DaemonClient,PeerAddrToken,Stores,PairFlow},backup/flow/AndroidNativeIrohBlobsProvider}.kt` 实现未配对 0 外联、扫码跟随 `mode + lan_addrs + relay_urls`、配对后 `hello` 自动同步（含应急手动覆盖优先级）、`CtrlClient`/`BlobsProvider` 双通道重建及 `lastLanAddrs` 刷新（含 E2 合同测试：未配对 0 外联、旧 `pairing.json` 解码兼容、`CustomRelay` 零 n0 双通道同步与手动覆盖不静默回滚）。
4. **卡 4（盯梢 · 桌面引导/FAQ 与手机防死锁入口 UI）**：CN Desktop Onboarding 出码页零拦截直接出码 + 轻量提示「同一 Wi-Fi 下扫码直连」；出码页与设置页自建中继（`CustomRelay`）配置入口 + 轻量 FAQ 链接（保存实时刷新二维码），CN 界面不主动推荐或显眼暴露 `PublicN0` 开关（仅高级配置/自定义中继可自行填写或开启）；手机端「更多 → 连接方式」低调展示当前模式 + 应急手动修改 / 重扫二维码刷新入口及三端 i18n 同步（无手机端地区判定）。
5. **卡 5（核心 · 平台局域网发现接入与 E3 真机验收）**：iOS `Info.plist` 补 `NSBonjourServices: [_irohv1._udp]` 并优先接入 `Network.framework` `NWBrowser` 发现桥接（无须 Multicast entitlement 审批，仅备选 raw UDP 方案时接 `PPass.entitlements`）；Android `AndroidManifest.xml` 补 `CHANGE_WIFI_MULTICAST_STATE` 与 `MulticastLockGuard` 生命周期；四端断外网局域网配对/传输、配对后改自建中继 `hello` 同步与 AP 隔离回退真机实证。
