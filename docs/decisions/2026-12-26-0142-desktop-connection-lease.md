# 桌面连接租约、入站长连接隔离与代次解绑方案

- 状态：已采纳
- 日期：2026-12-26
- 采纳：已确认采用 `OutboundTable` 单锁原子租约、入站长连接物理隔离与 `peer_epochs` 代次解绑方案（作为 `0.14.2` 同步不断流系列 `#2475` 独立落地依据）
- 关联：[#2475](https://github.com/hawkeye-xb/P-Pass/issues/2475)

## 背景与源码根因证据

桌面端在接收大视频（持续超过 120 秒）或维护手机端静默的 `timeline.subscribe` 推送长连接时，存在结构性的连接生命周期错配。基于当前 `origin/main`（`e5dacc7d161b19d3ab34e40d313f6bd8c0662d6a`，锁定依赖 `iroh-blobs 0.105.0`、`noq 1.6.0`）逐行核实，根因如下：

1. **连接缓存不持活跃租约，空闲清扫误杀持续传输的数据流**：
   - 桌面端 4 个数据拉取入口——`fetch_from_addr`（`crates/transport/src/blobs.rs:857-869`，调用在 `:861`）、`fetch_from_observing_path`（`blobs.rs:876-895`，`:887`）、`fetch_from_observing_path_with_stall`（`blobs.rs:910-931`，`:923`）与 `fetch_byte_ranges`（`blobs.rs:944-984`，`:979`）——均经由 `IrohTransport::connect_raw`（`crates/transport/src/iroh_impl.rs:761-768`）委托 `get_or_connect_at`（`iroh_impl.rs:675-709`）将连接存入空闲阈值为 `CONNECTION_IDLE_TIMEOUT = 120s` 的 `ConnectionCache`（`iroh_impl.rs:161`）。
   - `CachedConnection` 仅记录上次缓存命中或插入时间 `last_stream_at`（`iroh_impl.rs:178-209`），拉取期间不持任何租约计数。清扫任务 `spawn_connection_reaper` / `evict_idle`（`iroh_impl.rs:225-236, 263-277`）每 120 秒扫描一次，单条持续传输越过空闲阈值（120–240 秒窗口）而未再次触发 `get_live` 时，即被直接发送 `conn.close(0u32.into(), b"connection cache idle")`（`iroh_impl.rs:274`）。
2. **共享 `ALPN_BLOBS` 连接上的单路停滞误杀健康并发流**：
   - 同设备不同 hash 的并发 `FlowDelivery` 拉取（`crates/daemon/src/flow_delivery.rs:1319-1356`，`claim_hash` 仅按 `(peer, hash)` 合并且不持 `fetch_lock`）与 `flow.supersede` 范围拉取（`flow_delivery.rs:1610, 1635-1638` → `blobs.rs:979`）共用同一 `(peer, ALPN_BLOBS)` 缓存连接。
   - `drive_with_stall`（`blobs.rs:1146-1183`）在单条流触发停滞超时时于 `:1178` 直接执行 `conn.close(0u32.into(), b"fetch stalled")`，会连带掐断同一共享连接上仍在正常收字节的其他健康流。
   - 锁定依赖 `iroh-blobs 0.105.0`（`src/api/remote.rs:99-115, 199-223, 639-681`）中，`Get` future 由进度流持有并在其内部轮询，所开双向流归该次请求所有；`noq 1.6.0`（`src/recv_stream.rs:627-654`）在未读完的 `RecvStream` 析构时会停止接收。该能力允许先取消单条停滞请求流而不强迫所有拉取退化为专拨。
3. **入站长连接混入出站缓存，且移出清扫池后缺显式关闭归属**：
   - `IrohTransport::listen()`（`iroh_impl.rs:785-864`，写入在 `:815-821`）将入站连接写入同一出站 `ConnectionCache`，既可能覆盖同 `(peer, ALPN_CTRL)` 的健康出站连接，也会在手机切后台停止前台心跳（`apps/ios/PPass/Live/LiveBackend.swift:1256`）且无新请求刷新时，将静默超过空闲阈值的入站 `timeline.subscribe` 推送长连接（`crates/daemon/src/router.rs:591-634`）误清扫。
   - 同时，`track_inbound`（`iroh_impl.rs:283-298`）仅被动等待 `conn.closed().await` 后摘表；将入站连接移出出站清扫池后，`iroh_impl.rs:850-858`（无 `blobs_handler`、处理器退出或 `tx.send` 通道关闭）与 `crates/daemon/src/router.rs:360-364`（`classify(peer)` 返回 `None` 名额满拒收）均直接 `return` 而未主动关闭连接，会留下长期悬挂的无主连接。
4. **在途重拨、桌面专拨与 `close_peer` 解绑存在代次空窗**：
   - `get_or_connect_at`（`iroh_impl.rs:675-709`）在锁外拨号，`Transport::connect`（`iroh_impl.rs:866-884`）在 `open_bi` 失败后顶替旧缓存条目，桌面专拨 `dial_dedicated`（`iroh_impl.rs:772-778`，两处调用位于 `crates/transport/src/video_stream.rs:191, 288`）不进缓存。若缺乏统一的在途出站账本与单调 `peer` 代次，`close_peer`（`iroh_impl.rs:599-627`）会漏关正在握手的并发拨号、已被顶替但仍持流的旧连接或活跃中的桌面专拨连接。
5. **只读状态查询产生续命副作用且与入站视图分裂**：
   - `connection_status`（`iroh_impl.rs:566-573`）与 `conn_info`（`iroh_impl.rs:886-892`）均调用 `latest_live`（`iroh_impl.rs:212-223`），`path_of`（`iroh_impl.rs:576-584`）调用 `get_live`，均在查询时副作用刷新 `last_stream_at = now`（导致高频状态轮询阻止空闲连接回收），且在持有同步锁期间调用 `path_facts(&conn)`。入站连接移出出站表后，状态查询若不回退入站表，还会导致仅有入站连接时两接口口径分裂。

## 第一性原理本质与标准解

### 本质要保证的四件事

1. **「空闲」的严格定义**：一条多路复用 QUIC 连接只有在其上活跃借用者归零（`active_leases == 0`）后才进入空闲计时，绝不能以「上次获取连接的时间」近似替代。
2. **出站复用池与入站接收表物理隔离**：出站连接由本端按需发起、按租约复用与空闲回收；入站连接由对端发起、生命周期归具体入站处理者（或明确拒收点）负责，两者语义正交，不得共用一张按 `(peer, alpn)` 相互覆盖的缓存表。
3. **解绑是单调代次屏障**：`close_peer(peer)` 必须推进该对端的单调代次，既关闭解绑瞬间该对端全部仍存活的出站/入站/专拨连接，又拦截跨越解绑边界才完成握手的旧代拨号。
4. **观测零副作用**：路径与在线状态查询必须是纯只读快照，不改写空闲时间戳，也不在同步互斥锁内执行路径采集或连接关闭。

### 标准做法与对齐说明

本方案采用多路复用连接池（HTTP/2 / QUIC `Transport`）的通行标准解：**单锁原子 RAII 租约（`ConnectionLease`）+ 尾借用归零起算空闲 + 单调代次栅栏（Epoch Fencing）+ 入站所有者显式关闭**。

### 明确不变边界：保留上层 60 秒字节停滞检测阈值

- **不改变上层 60 秒字节停滞检测阈值**：`crates/daemon/src/flow_delivery.rs:744` 定义的 `FETCH_BYTE_STALL_LIMIT = 60s`（NET-29 字节停滞看门狗，仅在连续 60 秒零载荷字节进展时判停滞，且有意低于手机端 180 秒停滞放弃阈值以便桌面端先感知并回报）**保持原值与原语义不变**。
- 本方案解决的是「有字节在持续推进却因连接缓存未持租约被 120 秒空闲清扫误杀」以及「单路真停滞误关共享连接上的其他健康流」，绝不通过放宽或关闭 60 秒字节停滞看门狗来掩盖问题。

## 验收不变量（`INV-2475-1`..`INV-2475-4`）

### `INV-2475-1`（同锁原子租约、尾流释放起算空闲与共享连接停滞隔离）

- **条件**：任一出站连接在 `OutboundTable` 中命中或新拨入表，直至其关联的全部 `BiStream` 或 `blobs` 拉取任务释放 `ConnectionLease`（含同设备普通拉取与 `fetch_byte_ranges` 并发共享同一 `ALPN_BLOBS` 连接而其中一路触发 `drive_with_stall`）。
- **结果**：
  - `active_leases` 递增与连接获取/入表在同一把 `OutboundTable` 互斥锁临界区内按 `conn.stable_id()` 原子完成；`active_leases > 0` 期间空闲清扫器跳过该连接。
  - 共享连接上的单路拉取触发真字节停滞时，先**销毁拥有进度流的值**（触发 `noq 1.6.0` `RecvStream` 析构停收），再在同一把 `OutboundTable` 锁内从 `reusable` 退休该 `stable_id` 并检查 `active_leases`：仅当当前调用者为唯一持有者（`active_leases == 1`）时解锁后立即关连接；若仍有其他健康并发流持有租约（`active_leases > 1`），则仅标记 `close_when_idle` 让停滞方重试立即拨新连接、待最后一条健康流释放尾租约时再关闭旧连接。
  - 正常情况下仅当 `active_leases` 从 `1` 归 `0` 时写入 `last_idle_at = clock.now()`，持续无借用满 `idle_timeout` 后由清扫器回收。
- **反例**：锁外拿到裸 `Connection` 后尚未递增计数即被清扫器关闭；或两条并发流中第一条释放即提前起算空闲时间；或流 A 停滞直接 `conn.close` 掐断同连接上仍在收字节的健康流 B；或 `Drop` 按 `(peer, alpn)` 键误减重拨后的新连接计数。

### `INV-2475-2`（可复用槽位与在途出站账本分离 + `peer` 代次解绑全覆盖）

- **条件**：对端 `peer` 在任意时刻（含并发 `dial` 握手中、`open_bi` 失败重拨顶替旧连接、桌面 `dial_dedicated` 在线预览专拨活跃中）触发 `close_peer(peer)` 解绑。
- **结果**：`close_peer(peer)` 在锁内原子递增 `peer_epochs[peer]`，并抽走该 `peer` 此刻仍存活且尚未关闭的全部可复用连接、已顶替在途出站连接与桌面专拨连接，结合 `inbound` 与 `blobs_handler` 按 `stable_id` 去重后在锁外发送恰一次 `UNPAIRED_CLOSE_CODE`（`410`）；跨越解绑边界晚完成的旧代 `dial` 在入表核验 `dial_epoch != current_epoch` 时立即在锁外以 `UNPAIRED_CLOSE_CODE` 自关且绝不入表；解绑前已正常关闭的连接与解绑完成后的新配对连接各自独立，不受旧踢线污染。
- **反例**：重拨握手中发生解绑仍把新拨通的未授权连接写入可用缓存；或已被顶替但仍持流的旧连接、桌面 `dial_dedicated` 连接漏收 `UNPAIRED_CLOSE_CODE`。

### `INV-2475-3`（入站长流物理隔离与无主连接显式主动关闭）

- **条件**：`listen()` 接纳 `ALPN_CTRL`（含 `timeline.subscribe`）或 `ALPN_BLOBS` 入站连接，且订阅流静默超过 120s/240s；或遇到无 `blobs_handler`、处理器退出、监听接收通道已关闭、`Router::classify` 拒收、流服务循环结束或桌面 `dial_dedicated` 最后持有者退出。
- **结果**：入站连接只写入 `inbound` 追踪表与 `peers` 地址簿，**绝不写入出站 `OutboundTable`**，出站与入站 `stable_id` 互不覆盖、活跃处理者持有的静默订阅不被空闲清扫器关闭；在拒绝接纳、无 `blobs_handler`、`Incoming` 队列投递失败、处理者退出及桌面 `dial_dedicated` 最后持有者 `Drop` 时，由明确的连接所有者主动调用 `conn.close(...)`；`track_inbound` 的 `conn.closed()` 观察器仅负责连接关闭后的表项回收。
- **反例**：入站短请求覆盖同 `(peer, alpn)` 出站缓存条目；静默 150 秒的 `timeline.subscribe` 被清扫器误断；或无 `blobs_handler` / 名额拒收的入站连接因移出清扫池后无人调 `close` 而长期悬挂。

### `INV-2475-4`（只读状态采样同源、零续命副作用与租约绑定路径采样）

- **条件**：任意时刻调用 `connection_status(peer)`、`conn_info(peer)`、`path_of(peer, alpn)` 或在 `blobs` 拉取建连回调中采样传输路径。
- **结果**：所有查询方法均为纯只读（**不刷新 `last_idle_at`**）；`connection_status` 与 `conn_info` 共用同一无副作用选择函数（优先未关闭出站连接，无出站时回退最新未关闭入站连接，锁内仅克隆句柄、锁外提取 `path_facts`）；`blobs` 拉取直接对本次 `LeasedConnection` 持有的 `&Connection` 采样路径，不再按 `(peer, alpn)` 二次查表。
- **反例**：高频轮询 `devices.list`（调用 `connection_status`）导致空闲出站连接永远无法在 120 秒后回收；或仅有入站连接时 `connection_status` 报在线而 `conn_info` 报 `ConnInfo::NONE`。

## 详细设计：数据结构、改动范围、并发锁序与状态机

### 1. 改动文件清单

| 文件路径 | 基线行号 | 改动摘要 |
| --- | --- | --- |
| `crates/transport/src/iroh_impl.rs` | `:12, :161-348, :396, :454-505, :566-627, :675-778, :785-892, :982-988` | 将 `ConnectionCache` 升级为单锁 `OutboundTable` + RAII `ConnectionLease` + `LeasedConnection`；注入可测单调时钟 `MonotonicClock` 与空闲阈值/手动清扫接缝；`BiStream` 持有 `_lease: Option<ConnectionLease>`；桌面 `dial_dedicated` 返回受管专拨连接（纳入 `live_outbound` 与 `peer_epochs`，末位持有者 `Drop` 时主动关闭）；`listen()` 移除出站缓存写入并在 `blobs_handler == None`、处理器异常退出或 `tx.send` 失败时主动 `close`；统一 `connection_status` 与 `conn_info` 只读快照选择器且锁外采集 `path_facts`。 |
| `crates/transport/src/blobs.rs` | `:857-895, :910-931, :944-984, :1146-1183` | `fetch_from_addr`、`fetch_from_observing_path`、`fetch_from_observing_path_with_stall`、`fetch_byte_ranges` 改调 `transport.connect_leased(...)`，路径回调直接读 `leased.path_status()`；`drive_with_stall` 真字节停滞时先销毁拥有进度流的值，再区分共享租约连接（调用 `transport.retire_stalled_leased(&leased)` 按 `active_leases` 裁决立即关闭或置 `close_when_idle`）与独占连接调用方（`pull_observed` `:835`、`video_stream.rs` `:295` 仅关闭自身专拨连接）。 |
| `crates/transport/src/video_stream.rs` | `:191, :288` | 两处桌面 `dial_dedicated` 调用持有返回的受管专拨守卫并贯穿视频流整个生命周期，确保在途预览受 `peer_epochs` 解绑覆盖且在最后持有者释放时主动关闭。 |
| `crates/daemon/src/router.rs` | `:360-364` | `Router::serve_conn` 在 `self.classify(peer)` 返回 `None`（名额满拒收）时显式调用 `conn.close_not_paired()` 后再返回。 |
| `crates/transport/tests/connection_lease_and_inbound.rs` | 新增文件 | 落地 `TC-CORE-001`..`TC-CORE-004` 缩尺时钟与确定性事件门闩集成测试，满足 `core-hidden` 独立测试文件门禁。 |

> **桌面专拨与手机控制面专拨的明确边界**：本方案管控的专拨范围为桌面 `IrohTransport::dial_dedicated`（`crates/transport/src/iroh_impl.rs:772-778`），全仓两处调用方位于 `crates/transport/src/video_stream.rs:191, 288`。手机控制面 `IrohTransport::connect_dedicated`（`crates/transport/src/iroh_impl.rs:734-756`，`#[cfg(feature = "mobile-ffi")]`）属于另一条独立的单请求一连接链，其调用方已负责持有并在结束时关闭连接，不纳入本次桌面 `dial_dedicated` 改造范围。

### 2. 核心类型与接口

```rust
pub(crate) type MonotonicClock = Arc<dyn Fn() -> Instant + Send + Sync>;

struct ReusableSlot {
    stable_id: usize,
}

struct OutboundRecord {
    peer: NodeId,
    key: Option<ConnectionKey>,           // Some = 可复用池条目；None = 桌面 dial_dedicated 专拨
    superseded: bool,                     // 被 open_bi 重拨顶替或 stall 摘除后置 true
    close_when_idle: Option<&'static [u8]>, // 共享连接遇单路 stall 或延后关闭时的尾租约关闭原因
    epoch: u64,                           // 拨号发起时的 peer_epochs[peer]
    conn: Connection,
    active_leases: usize,
    last_idle_at: Instant,
}

#[derive(Default)]
struct OutboundTable {
    reusable: HashMap<ConnectionKey, ReusableSlot>,
    live_outbound: HashMap<usize, OutboundRecord>, // key = conn.stable_id()
    peer_epochs: HashMap<NodeId, u64>,
}

pub(crate) struct ConnectionLease {
    table: Weak<Mutex<OutboundTable>>,
    stable_id: usize,
    clock: MonotonicClock,
}

pub(crate) struct LeasedConnection {
    pub(crate) conn: Connection,
    pub(crate) lease: ConnectionLease,
}

impl LeasedConnection {
    pub(crate) fn path_status(&self) -> ConnectionStatus {
        status_of_live(classify(&path_facts(&self.conn)))
    }
}
```

- `InboundConnections` 同步升级为 `Arc<Mutex<HashMap<usize, InboundRecord>>>`，每条 `InboundRecord` 记录 `{ peer: NodeId, accepted_seq: u64, conn: Connection }`，保证多条入站连接并存时状态快照能确定性选取最新存活连接。
- 桌面 `dial_dedicated` 返回受管连接句柄（内部持有 `ConnectionLease` 且对应记录 `key = None`、`close_when_idle = Some(b"dedicated closed")`），使之自动受 `live_outbound` 追踪、`peer_epochs` 代次拦截与尾持有者 `Drop` 主动关闭保护。

### 3. 并发锁序规则

为彻底消除死锁、持锁跨 `.await` 与锁内阻塞 I/O，锁序严格固定如下：

1. **串行拨号门**：先短锁 `connect_gates`（`std::sync::Mutex`）取出或创建对应 `(peer, alpn)` 的 `Arc<tokio::sync::Mutex<()>>` 并立即解锁，再 `.await` 该 `connect_gate`（确保同键并发 cache miss 不重复握手、不同键互不阻塞）。
2. **叶子同步锁互不嵌套**：`outbound`（`std::sync::Mutex<OutboundTable>`）、`inbound`（`std::sync::Mutex<HashMap<usize, InboundRecord>>`）、`peers`（`std::sync::Mutex<LruCache<...>>`）、`blobs_handler`（`std::sync::Mutex<Option<GatedBlobs>>`）全部为独立叶子锁，**任何代码路径均不得在持有其中一把同步锁时获取另一把**。
3. **锁外执行 I/O 与观测**：**严禁**在持有上述任一 `std::sync::Mutex` 期间执行 `.await`、`conn.close(...)` 或 `path_facts(&conn)`；锁内仅做状态转移与句柄克隆，关闭与路径提取一律移至锁外。

### 4. 连接生命周期状态机

| 状态转移 | 锁内原子操作 | 锁外动作与边界保证 |
| --- | --- | --- |
| **1. 命中获取（`acquire_leased`）** | 锁 `outbound` → 查 `reusable[key]` 得 `stable_id` → 核验 `conn.close_reason().is_none() && !rec.superseded && rec.epoch == current_epoch` → 同锁 `rec.active_leases += 1` 并克隆 `conn`。 | 解锁后返回 `LeasedConnection`；连接从命中起即受租约保护，不存在获取与加计数之间的抢占窗口。 |
| **2. 未命中拨号与代次核验** | 锁 `outbound` 读 `dial_epoch = table.epoch_of(peer)` 解锁 → 持 `connect_gate.lock().await` 二次复查缓存（命中且同代则同锁 `+1` 返回）→ 锁外 `dial(peer, hint, alpn).await?` → 重新锁 `outbound` 核验 `table.epoch_of(peer) == dial_epoch`：若失配则**不入表**；若匹配则将 `reusable[key]` 原有 `old_id` 标 `superseded = true`（若 `old.active_leases == 0` 移出待关，否则留在 `live_outbound` 待尾租约清理），写入新 `OutboundRecord { active_leases: 1, last_idle_at: now, .. }` 与 `reusable[key]`。 | 代次失配时解锁后立即 `conn.close(UNPAIRED_CLOSE_CODE.into(), b"unpaired")` 并返回已吊销错误；入表成功后解锁启动按 `stable_id` 精确匹配的 `watch_outbound_close` 清理任务，并关闭被顶替且 `active_leases == 0` 的旧连接。 |
| **3. `open_bi` 重拨、单路停滞退休与无主连接关闭** | ① `open_bi` 失败：锁 `outbound` 仅当 `reusable[key].stable_id == stable_id` 时摘除 `reusable[key]` 并标 `superseded = true`。<br>② 共享连接真 stall：在锁外先**销毁拥有进度流的值**（基线 `blobs.rs:1156` 的 `pin!(progress.stream())` 令局部变量 `items` 为 `Pin<&mut _>` 借用，不能靠 `drop(items)` 析构流；须改为内层词法作用域结束或 `Box::pin(progress.stream())` 显式析构流所有者以触发 `noq 1.6.0` `RecvStream` 停收），再锁 `outbound` 调用 `retire_stalled_leased(&leased)`——从 `reusable` 退休该 `stable_id`、置 `rec.superseded = true` 并检查 `rec.active_leases`：若 `== 1` 则记为立即关闭目标；若 `> 1` 则设 `rec.close_when_idle = Some(b"fetch stalled")` 保住共享健康流。 | 仅当 `active_leases == 1` 时在解锁后立即 `conn.close(0u32.into(), b"fetch stalled")`；`> 1` 时不当场杀连接，由停滞方重试拨新连接、共享健康流继续收完并在尾租约释放时自动关停旧连接。<br>入站侧：`listen()` 在 `alpn == ALPN_BLOBS && blobs_handler.is_none()`、`h.accept` 退出未关连接或 `tx.send` 失败时主动 `conn.close(...)`；`Router::serve_conn` 在 `classify(peer) == None` 时主动 `conn.close_not_paired()`；`track_inbound` 仅负责关闭后摘表。 |
| **4. 租约释放（`ConnectionLease::drop`）** | 锁 `outbound` → 按 `self.stable_id` 查 `live_outbound` → `rec.active_leases = rec.active_leases.saturating_sub(1)`；仅当归 `0` 时写入 `rec.last_idle_at = (self.clock)()`；若同时满足 `rec.superseded \|\| rec.close_when_idle.is_some() \|\| rec.conn.close_reason().is_some()`，从 `live_outbound`（及指向同一 `stable_id` 的 `reusable`）移出记录。 | 解锁后若该记录带有 `close_when_idle` 或已 `superseded` 且尚未关闭，按对应关闭原因执行 `conn.close(...)`。 |
| **5. 空闲清扫（`evict_idle`）** | 锁 `outbound` → 仅收集满足 `active_leases == 0 && !superseded && key.is_some() && now.saturating_duration_since(last_idle_at) >= idle_timeout` 的条目，同时从 `reusable` 与 `live_outbound` 移除。 | 解锁后逐条执行 `conn.close(0u32.into(), b"connection cache idle")`，并打印含 8 位 `peer` 前缀、`alpn`、`idle_ms` 的 `tracing::info!` 日志。 |
| **6. 解绑踢线（`close_peer`）** | ① 锁 `outbound` 原子递增 `peer_epochs[peer]`，抽走该 `peer` 在 `reusable` 与 `live_outbound` 中的全部 `Connection`（含 `active_leases > 0`、已顶替在途与桌面 `dial_dedicated`）；<br>② 独立锁 `inbound` 克隆该 `peer` 全部入站 `Connection`；<br>③ 独立锁 `blobs_handler` 克隆 `connections_of(peer)`。 | 锁外按 `stable_id` 去重，对集合中每条连接恰发送一次 `conn.close(UNPAIRED_CLOSE_CODE.into(), b"unpaired")`。 |

## 测试与反证映射（红 → 绿 → 撤销回红）

| 用例编号 | 层级 | 生产接缝（Seam）依赖 | 红 → 绿 → 撤销回红精确闭环 |
| --- | --- | --- | --- |
| `TC-CORE-001` | E2 Rust 快检 | `IrohTransport` 可注入单调时钟 `MonotonicClock`、可配置 `idle_timeout` / `evict_idle_now()` 及接收块进展事件门闩 | **红**：基线无租约，8 MiB 流在第 2 块闩住后推进时钟至 500 ms（空闲阈值 150 ms）即被 `connection cache idle` 关断；**绿**：持 `ConnectionLease` 期间 `stable_id` 不变且完整收完，释放后 149 ms 存活、150 ms 清扫精确关闭；**撤销回红**：去掉 `blobs.rs` 所持 `_lease`，500 ms 前复现 idle 关闭。 |
| `TC-CORE-002` | E2 Rust 快检 | 注入清扫时钟 + 出/入站 `stable_id` 只读观测口 + 无 `blobs_handler` / 通道关闭 / 名额拒收夹具 | **红**：基线 `listen()` 写入出站缓存，入站订阅覆盖同 key 或静默至 500 ms 被扫断，或移出缓存后无主入站连接无人关闭；**绿**：出/入站 `stable_id` 独立，正常静默订阅 500 ms 后推送事件一次送达；无 `blobs_handler`、接收端关闭、名额拒收及处理任务取消的无主入站连接立即主动关闭并从 `inbound` 移除；仅入站时 `connection_status` 与 `conn_info` 同源；**撤销回红**：恢复 `listen()` 写 `outbound` 或去掉无主入站主动 `close` 即回红。 |
| `TC-CORE-003` | E2 Rust 快检 | `open_bi` 失败后、重拨入表前门闩 + 同设备双流（普通流与范围流）单路 stall 注入 + `dial_dedicated` 活跃夹具 | **红**：基线重拨握手中发生 `close_peer` 会漏关新拨连接，且共享 `ALPN_BLOBS` 连接上流 A 真 stall 直接 `conn.close` 会把持续收字节的流 B 一并掐断；**绿**：同设备流 A 销毁进度流所有者并退休槽位时，流 B 在原连接完整收完且尾租约释放后旧连接自动关闭；解绑裁决时刻仍由 peer A 持有且未关闭的连接（含在途拨号与桌面专拨）恰收一次 `UNPAIRED_CLOSE_CODE`（先行正常关闭连接与后续新配对连接分别独立断言），无关 peer C 照常传完；**撤销回红**：撤掉 `active_leases == 1` 关连接守卫、`stable_id` 校验或 `dial_epoch` 校验即回红。 |
| `TC-CORE-004` | E2 Rust 快检 | 注入单调时钟与只读状态采样观测 | **红**：基线 `connection_status` / `conn_info` 调 `latest_live`、`path_of` 调 `get_live` 刷新 `last_stream_at` 续命，且无尾流计数；**绿**：双流并发 `t=0` 放流 1、`t=250ms` 放流 2，每 25 ms 调用状态采样不续命，`t=399ms` 仍在、`t=400ms`（`250+150`）准时回收；**撤销回红**：改为任一流释放即重置时间或恢复状态采样写 `last_idle_at` 即回红。 |
| `TC-CORE-015` | E3 真机 | 既有生产链路（联合控制面稳态回归） | 真机限速传输 ≥512 MiB 9:16 竖屏视频持续 ≥150 s 且入站订阅静默，跨越 120 s 零 `connection cache idle`，订阅事后正常收到推送事件，单回执字节完全一致。 |
| `TC-CORE-016` | E3 真机 | 既有接收库范围查询 + 断网续传链路 | 真机传 512 MiB 验证 ≥32 MiB 后断网 5 s 切网续传，已持有范围不重拉、断点续传与真实局部范围一致。 |
| `TC-CORE-017` | E3 真机 | 既有共享 `flow_blobs` 与 60s `active_flow_content_hashes` GC | iOS + Android 双机并发传同 hash / 异 hash 256 MiB 并强制触发 GC，活跃 hash 不被误删、一份正本双端独立回执。 |
| `TC-SOAK-001` | Tier-3 夜间 | 既有 64 位长度/范围链路 | `2^31±1`、`2^32±1` 共 6 档实编码视频跨 120s 租约保护传输无 32 位回绕、无提前 EOF，排空后缓存 ≤64 MiB。 |
| `TC-SOAK-002` | Tier-3 周末真机 | 既有生产链路（联合外部目录零拷贝） | 15/30/50 GB ProRes/4K60 从相册与外部目录双来源长传跨多个 120s 周期零断流，稳态占盘 ≤1.05×。 |
| `TC-SOAK-004` | Tier-3 夜间 | 生产 120s 清扫器（不缩尺墙钟） | 2/6/12 GiB 限速跑满 5/15/30 min 真实墙钟跨 120/240 s，活动流零 `connection cache idle`，释放后 120–245 s 正常回收。 |
| `TC-SOAK-005` | Tier-3 周末真机 | 既有生产链路（联合 iOS 前台与后台接力） | 8–12 GiB 单片 15–30 min 跨锁屏与后台任务接力，桌面连接全程不断流。 |
| `TC-SOAK-006` | Tier-3 夜间 | 既有生产链路 | 2 h 持续收发 ≥48 GiB / ≥36 大文件，连接租约与 GC 排空后 FD 斜率 ≤4/h、RSS 斜率 ≤32 MiB/h。 |
| `TC-SOAK-007` | Tier-3 周末真机 | 既有生产链路 | 8 h 连续队列 ≥64 GiB，连接与文件句柄零泄漏。 |
| `TC-SOAK-016` | Tier-3 周末真机 | 既有生产链路 | 6–12 GiB 文件在 20%/50%/75% 断网 30/120/300 s 及 Wi-Fi/蜂窝换路，断点续拉不从零重传。 |
| `TC-SOAK-018` | Tier-3 夜间 | 既有 60s GC `active_flow_content_hashes` | 3–4 端点同 hash / 异 hash 8 GiB 跨 ≥5 个真实 GC tick，不引入按 hash 即时删除，活跃 partial 零误删。 |
| `TC-SOAK-019` | Tier-3 周末真机 | 既有生产链路 | 多真机 12 GiB + 6 GiB 叠加抖动/丢包/UDP 乱序与慢盘，跨多次 GC 零串单、零额外全量重传。 |

## `.github/core-paths.txt` 门禁分级与合入条件

- **路径命中与级别判定**：
  - `crates/transport/**` 命中 `.github/core-paths.txt:40`（`+ crates/transport/**`）。
  - `crates/daemon/src/router.rs` 不单独命中核心路径，且整份改动不触碰 `apps/**` 或 `tools/flow/acceptance-gate.sh` 的 `UI_GLOBS`。
  - 按 `tools/flow/acceptance-gate.sh` 分类规则，本方案对应的代码实现 PR 判定为 **`core-hidden`（人控·用户不可见核心）**。
- **合入硬条件**：
  1. 本决策文档先合入 `origin/main` 且状态维持 `已采纳`。
  2. 代码实现 PR（`closes #2475`）正文必须引用 `docs/decisions/2026-12-26-0142-desktop-connection-lease.md`。
  3. 代码实现 PR 的变更文件列表中**必须包含**符合 `TEST_RE` 的独立测试文件 **`crates/transport/tests/connection_lease_and_inbound.rs`**（仅在 `src/*.rs` 内嵌 `#[cfg(test)]` 无法通过 `core-hidden` 门禁），并落地 `TC-CORE-001`..`TC-CORE-004` 的确定性红 → 绿 → 撤销回红反证。
  4. 代码实现 PR 不要求真机验收行；后续随版本发版前按回归与泡机矩阵验证 E3 与 Tier-3 场景。

## 备选方案（未采纳）

1. **单纯调大或取消 `CONNECTION_IDLE_TIMEOUT`（例如改到 30 分钟或永久不回收）**：
   - 属于打补丁而非根治：超长 ProRes 视频传输仍会撞上更大阈值，取消回收则导致长驻桌面守护进程持续堆积空闲 QUIC 连接与文件描述符，且无法解决入站覆盖出站、共享连接 stall 误杀与重拨解绑漏关。
2. **所有桌面 `blobs` 拉取全部改为非复用专拨（每次拉取新拨 QUIC 连接）**：
   - 锁定依赖 `iroh-blobs 0.105.0` + `noq 1.6.0` 已原生支持单请求进度流析构取消，不必放弃 QUIC 多路复用优势；全面专拨会在批量中小图同步时放大握手延迟与端口/内存开销。
3. **在传输或状态轮询期间用定时任务周期刷新 `last_stream_at` 续命**：
   - 引入额外定时器与并发竞态窗口，无法消除「获取连接后、首次心跳前被清扫」的边界，也会使状态轮询继续破坏空闲回收语义。
4. **仅对 `pin!(progress.stream())` 调用 `drop(items)` 后直接关连接，或继续依赖 `track_inbound` 被动回收无主入站连接**：
   - `pin!()` 绑定的是 `Pin<&mut _>` 借用，`drop(items)` 不会销毁底层进度流与接收流；仅靠被动观察器则会在移出出站清扫池后造成无 `blobs_handler` 或名额拒收连接永久悬挂。

## 后果、最坏失效分析与明确不做

### 后果与代价

- `IrohTransport` 的连接管理从单一 `HashMap<ConnectionKey, CachedConnection>` 升级为分离的 `OutboundTable`（`reusable` + `live_outbound` + `peer_epochs`）与 `InboundConnections`，并为单测增加可注入 `MonotonicClock` 与手动触发清扫接缝，代码复杂度略增，但换取了可确定性验证的零竞态生命周期边界。
- 共享连接在一路停滞而另一路仍活跃时，旧连接会短暂保留直至健康流完成并释放尾租约（期间不再接纳新借用，新重试立即拨新连接），最坏仅多保留一条过渡连接至现有健康流结束或触及 60 秒字节停滞上限。

### 最坏失效分析

- **锁内误调用 `conn.close` 或 `path_facts` 引发阻塞或死锁**：严格执行「叶子锁互不嵌套 + 锁内零 I/O 与零 `.await`」，由代码审查与并发单测共同把关。
- **某调用方提前丢弃 `LeasedConnection` 但克隆裸 `Connection` 继续传输**：`connect_leased` 明确返回 `LeasedConnection` 并将 `_lease` 绑定到 `BiStream` 与 `blobs` 拉取作用域全生命周期，`TC-CORE-001` 的撤销回红反证专门守护该约束。
- **单路停滞未真正析构进度流所有者导致对端仍持续发包**：实现强制通过词法作用域结束或 `Box::pin(progress.stream())` 销毁所有者后再调用 `retire_stalled_leased`，避免仅释放 `Pin<&mut _>` 借用。
- **共享连接上健康流滞留过久导致已标 `close_when_idle` 的旧连接迟迟不关**：每条拉取流自身仍受上层既有 60 秒 `FETCH_BYTE_STALL_LIMIT` 看门狗约束，一旦健康流完成或真停滞即释放尾租约并触发 `ConnectionLease::drop` 立即关闭旧连接。

### 明确不做

- 不修改上层 60 秒字节停滞检测阈值（`crates/daemon/src/flow_delivery.rs:744` `FETCH_BYTE_STALL_LIMIT`）；
- 不修改手机控制面 `IrohTransport::connect_dedicated`（`crates/transport/src/iroh_impl.rs:734-756`）；
- 不引入 `evict_completed` / `blobs.delete()` 或 `ExportMode::TryReference` 接收缓存改动；
- 不修改 `.github/core-paths.txt` 或任何移动端 / 桌面前端可见行为。
