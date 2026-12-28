# 流式同步数据面、权威状态与推送三层边界方案

- 状态：已采纳
- 日期：2026-12-28
- 采纳：已确认采用「推送纯加速零反杀 + 停滞仅触发权威 `flow.status` 对账 + 三段独立预算 + 桌面失败与成功同权（双保险存储/代次 staging/原子 CAS）+ 能力位双向兼容」方案（产品拍板见 [#2479 评论](https://github.com/hawkeye-xb/P-Pass/issues/2479#issuecomment-8138592337)，并吸收 `kimi-k3.1-pro` 与 `glm-5.3` 独立盲审的 5 条架构硬约束，作为 `0.14.2` 同步不断流系列 `#2479` 独立落地依据）
- 关联：[#2479](https://github.com/hawkeye-xb/P-Pass/issues/2479)

## 背景与源码根因证据

流式同步（Flow）当前将「推送通道健康」「本地字节推进」与「桌面权威终态」混为一谈，导致大视频长传被误杀、桌面失败后手机盲目重拉锤盘，且缺乏新旧端双向兼容契约。基于当前 `origin/main`（`50994a0d9fa0eb80518081321874977cfd3dfe8b`）逐行核实，根因如下：

1. **推送断连反向掐断活跃数据流**：
   - iOS `DeliveryPort.swift:472-490, :584` 与 Android `NativeFlowDeliveryPort.kt:544-570, :679` 在推送订阅重建失败时置 `r.subscriptionLost = true`，等待循环随即用 3 秒短超时（`stallStatusTimeoutMs = 3_000`）调用 `quickStatus(tuple)`（iOS `:428-437`，Android `:484-489`）；只要控制面短时拥塞或超 3 秒未答，便直接 `provider.pause(served)` 掐断仍在正常传字节的大视频流。
2. **停滞判定直掐活跃流，且未拆分三段独立预算**：
   - iOS `DeliveryClassification.swift:253-269` / `DeliveryPort.swift:513-517` 与 Android `NativeFlowDeliveryPort.kt:601-606, :827-852` 在 `flowWaitStep` 中将 `byteIdleForMs ?? attemptElapsedMs >= byteStallThresholdMs` 直接判为 `.stalled` 并立刻 `pause(served)`，未先向桌面权威 `flow.status` 对账；慢盘背压、QUIC 拥塞或 iOS 后台挂起恢复的单调时钟跳变均可触发误杀。
   - 同时，等待循环把「等首字节（`byteIdleForMs == nil`）」「传输中字节推进」与「本地发完等电脑落盘（`local == .completed`）」混在同套逻辑里，未显式固化「本地发完 ≠ 电脑落盘完」期间的供数保留与无短总死亡超时约束。
3. **桌面失败未成为权威可查状态，且 `status()` 盲目 respawn 锤盘**：
   - `crates/daemon/src/flow_delivery.rs:1290-1293, :1397-1424` 在后台拉取/入库失败（如 `storage_full`、`library_unavailable`）时仅发送内存 broadcast `flow.failed`（无订阅者即丢弃），不落失败终态，数据库行仍停留在 `active`。
   - `flow_delivery.rs:1765-1796` 的 `status()` 看到 `state == Active && !tasks.is_running(...)` 即无条件 `touch_active_flow_grant` 并 `spawn_fetch_task`；手机漏收推送后轮询 `flow.status` 会反复拉起注定失败的任务锤盘。
4. **桌面取消等待无界、staging 无代次隔离、过期 `lease_token` 丢失语义**：
   - `flow_delivery.rs:506-510, :1744, :1853` 的 `Interrupted::exited().await` 无超时上界，慢盘卡死 I/O 时会阻塞后续尝试与控制面。
   - `flow_delivery.rs:1487-1488, :2091-2098` 的 `staged_path` 仅按 `node_id-queue_sequence-content_hash` 命名，无尝试代次隔离，旧任务清理可能误删新任务 staging 文件。
   - `flow_delivery.rs:1876-1893` 的 `tuple_grant` 遇到 `stored.lease_token != tuple.lease_token` 一律返回 `None` → `not_found`，被手机端 `flowStatusPollOutcome` 判为 `InconsistentReply` 消耗单张失败次数。
5. **新旧端协议演进存在静默死等风险**：
   - 现有 `FlowStatusReply`（`crates/proto/src/msgs.rs:731-744`、iOS `Messages.swift:875-902`、Android `Proto.kt:484-488`）仅含 `state / receipt / task_running`；旧版手机 `flowStatusPollOutcome`（iOS `DeliveryClassification.swift:164-173`、Android `NativeFlowDeliveryPort.kt:771-777`）对未知 `state` 统一返回 `KeepPolling`。若新桌面直接向旧手机返回 `state = "failed"` 或 `"superseded"`，旧手机将永久死等。

## 第一性原理本质与标准解

### 本质要保证的三层边界

1. **数据面（Data Plane）独立存活**：`iroh-blobs` 字节传输是唯一大流量通道；推送断连、观测采样或辅助控制面波动**零反向中断权限**，绝不得取消、暂停或限速活跃数据流。
2. **权威状态面（Authoritative State Plane）单一真值**：桌面 `flow.status` 是单次交付尝试的唯一权威裁判——**成功回执与失败终态同权**，均可按尝试身份查询，且查询路径零锁竞争、只读快照优先、绝不因一次查询无条件锤盘。
3. **推送面（Push Plane）纯加速通知**：`timeline.subscribe` 上的 `flow.delivered` / `flow.failed` 仅用于缩短手机感知延迟，丢失或断连只后台退避重连，不影响正确性也不驱动取消决策。

### 标准做法与对齐说明

采用分布式长任务交付的通行标准解：**控制面/数据面解耦 + 权威状态机对账（Reconciliation）+ 单飞去重（Single-flight）+ 乐观并发 CAS + 代次隔离暂存目录 + 能力位协商渐进兼容（`Hello.capabilities`）**。

## 验收不变量（`INV-2479-1`..`INV-2479-5`）

### `INV-2479-1`（推送纯加速、零反向中断权限）

- **条件**：活跃大视频传输期间，`timeline.subscribe` 推送流断开、持续重建失败、或控制面出现 >3s 瞬时抖动。
- **结果**：
  - 彻底删除 iOS `DeliveryPort.swift` 与 Android `NativeFlowDeliveryPort.kt` 中的 `subscriptionLost` 标志、`subscription_lost -> quickStatus(3s) -> pause()` 分支及 `stallStatusTimeoutMs` 3 秒短超时掐断逻辑。
  - `keepSubscribed` 仅在后台按 `subscriptionRetryDelaysMs` 退避重建订阅；任何推送异常绝不向等待循环传递中断信号、绝不调用 `provider.pause(served)`。
- **反例**：推送流断开或重连失败后触发 `quickStatus` 超时并 `pause(served)` 打断仍在传输字节的数据流。

### `INV-2479-2`（停滞只触发权威 `flow.status` 对账、绝不直掐活跃流；`single-flight` 与快照/WAL 零锁竞争）

- **条件**：传输期间出现慢盘背压、QUIC 拥塞导致字节阶段性无前进、iOS 后台挂起恢复引发单调时钟跳变、`local == .aborted`、或高并发/慢盘入库期间手机查询 `flow.status`。
- **结果**：
  - **绝不直掐活跃流**：本地停滞或中止信号不再直接调用 `provider.pause(served)`，而是先触发权威 `flow.status` 对账；仅当桌面返回权威终态（`completed` / `failed` / `cancelled` / `superseded`）或连续控制面状态查询耗尽重试上限（确认路径不可达）时，才结束本次尝试。
  - **抗时钟跳变**：手机端对单调时钟差值做步进夹紧/挂起恢复锚点重置（单次 tick 间隔异常跳变不直接计入停滞时长，需在恢复后继续观测完整停滞窗口并经 `flow.status` 对账确认）。
  - **单飞与零锁竞争**：手机端对同一 `FlowTupleRef` 的 `flow.status` 实行 `single-flight`（在飞查询复用结果，禁止并发堆叠 RPC）；桌面端 `flow.status` 只读查询走内存失败表与 SQLite WAL 快照读，不获取 `fetch_locks` 或阻塞于磁盘 I/O / 入库写锁。
- **反例**：`byteIdleForMs >= 180s` 或 iOS 唤醒后 `clock() - startedAt` 跳变直接 `pause(served)`；或慢盘入库期间 `flow.status` 被写锁/拉取锁卡住超时。

### `INV-2479-3`（三段独立状态与预算：「本地发完 ≠ 电脑落盘完」）

- **条件**：手机端 `waitForCompletion` 依次经历「offer 后等待桌面建连拉首字节」「传输中持续推进字节」「本地 `iroh-blobs` 发送完成等待桌面多 GB 导出/BLAKE3/fsync/入库」。
- **结果**：
  - iOS 与 Android 统一拆分为三段独立状态与独立预算：
    1. **`awaiting_first_byte`（等首字节）**：`bytesSent == nil || bytesSent == 0` 且本地未结束；独立首字节空闲对账阈值（`firstByteReconcileThresholdMs = 15_000`），超阈值发起 `flow.status` 对账而非直判失败。
    2. **`transferring`（传输中字节推进）**：`bytesSent > 0` 且本地未结束；仅真实字节增量刷新推进锚点，超字节停滞对账阈值（`transferStallReconcileThresholdMs = 180_000`）时发起权威 `flow.status` 对账（按 `INV-2479-2`）。
    3. **`awaiting_desktop_commit`（发完等电脑落盘）**：`local == .completed` 明确视为「本地发完、电脑尚未确认落盘」——**不设短总死亡超时**，期间**保持 `served` 供数租约与同轮导入引用不释放**（允许桌面因慢盘/重启重拉缺失区间而不命中 `NotImported`），仅靠推送 + 退避 `flow.status` 轮询等待，**唯有权威 `completed(receipt)`（四字段核对通过）或权威终态（`failed` / `cancelled` / `superseded`）才算结束**。
- **反例**：`local == .completed` 后提前释放租约或按固定短总超时强行放弃仍在慢盘 BLAKE3+fsync 的 4 GiB 视频；或未收到首字节前将 `attemptElapsedMs` 误算为传输中停滞。

### `INV-2479-4`（桌面失败与成功同权：有界 `cancel-and-await`、staging 代次隔离、原子 CAS 互斥、双保险失败存储与重启收敛、过期 `lease_token` 兜底）

- **条件**：桌面后台任务发生可预期/不可预期失败（含磁盘已满导致 SQLite 写入失败）、并发取消/重提、慢盘卡死、daemon 崩溃重启、或手机持过期 `lease_token` 查询 `flow.status`。
- **结果**：
  - **有界 `cancel-and-await`**：`Interrupted::exited()` 改为有界等待（默认 `CANCEL_AWAIT_TIMEOUT = 2s`）；超时后记录告警并分离旧任务句柄，**绝不阻塞新尝试启动与 `flow.status` 响应**。
  - **staging 代次隔离**：每次后台尝试分配单调 `attempt_gen: u64`，`staged_path` 纳入 `attempt_gen`（如 `<node>-<seq>-<gen>-<hash>`），新旧任务文件物理隔离；旧任务退出只删自身代次路径，永不误删新尝试暂存文件。
  - **原子 CAS 互斥**：`complete_flow_grant`（写 `receipt_id` → `completed`）与 `fail_flow_grant`（写 `failure_reason` / `failure_class` / `retry_after_ms` → `failed`）均以 `WHERE pairing_id = ? AND queue_sequence = ? AND lease_token = ? AND state = 'active'` 原子 CAS 执行，**成功回执与失败终态严格互斥、先赢者不可覆写**。
  - **双保险失败存储**：任务失败时①先写入进程内有界失败表 `FailedOutcomeCache`（按容量上限如 1024 条 FIFO/LRU 淘汰，按 `(peer, pairing_id, queue_sequence, lease_token)` 索引），②再尽力执行 `fail_flow_grant` 持久化进 SQLite `flow_delivery`；即使磁盘已满（ENOSPC）导致 SQLite 写失败，内存有界表仍保证 `flow.status` 立即返回 `storage_full`；正常有空间时 SQLite 保证 daemon 重启后仍可查到权威失败终态。
  - **重启收敛**：daemon 启动初始化 `FlowDelivery` 时，扫描遗留 `state = 'active'` 行：对无活跃任务的遗留行收敛为可观察状态（标记为 `failed(reason = "fetch_failed", class = "transient", retry_after_ms = 2000)` 或允许带退避的新 offer 接管，**禁止 `flow.status` 无条件立即 respawn 死循环**）。
  - **过期 `lease_token` 兜底**：`flow.status` 查库时若 `(peer, pairing_id, queue_sequence)` 存在但 `stored.lease_token != tuple.lease_token`，不再一律返回 `not_found`，而是先查内存/持久化失败表识别该旧 `lease_token` 是否已有 `failed` 终态，否则依据更新的 `stored` 行明确返回 `superseded`（若 `stored` 已 `completed` 同 `content_hash` 则仍按既有 `rebind` / `superseded` 口径清晰收敛，绝不误判协议损坏 `InconsistentReply`）。
- **反例**：磁盘满时 SQLite 写失败导致 `flow.status` 仍报 `active` 并无限 respawn；或旧任务退出删掉新尝试 staging；或过期 `lease_token` 查 `flow.status` 返 `not_found` 扣减单张失败次数。

### `INV-2479-5`（失败分级防锤盘 + 能力位双向兼容与 Wire Fixture）

- **条件**：桌面发生 permanent 失败（`storage_full`、`library_unavailable`、`pairing_mismatch`、`not_paired`、`bad_request`）或 transient 失败（`fetch_failed`、瞬时 `storage_failed`、重启中断）；以及「旧手机 × 新桌面」「新手机 × 旧桌面」混跑。
- **结果**：
  - **失败分级与防锤盘**：失败终态显式携带 `failure_class`（`"permanent"` / `"transient"`）与可选 `retry_after_ms`。`permanent` 失败后 `flow.status` **永不 respawn**，手机收到后直接按对应 `PeerFailure` / `PairingLost` / `ItemFailure` 退出本轮；`transient` 失败携带退避建议，由手机按退避节流重提 `flow.offer`，消除无间隔锤盘。
  - **能力位协商双向兼容**：在 `proto::capabilities` 新增 `FLOW_STATUS_TERMINAL_V1 = "flow.status.terminal.v1"`（同时在 `FlowTupleRef` / `Hello` 双向可识别：新手机发 `flow.status` 可携带可选 `supports_terminal_status: true` 标记，或经会话能力位协商，零破坏旧 JSON 解析）：
    - **新手机 × 旧桌面**：旧桌面不声明 `flow.status.terminal.v1` 且仅返回 `active / completed / cancelled / not_found`；新手机对旧桌面保留三段预算、推送去毒与 `flow.status` 对账，兼容旧桌面 `flow.failed` 推送与 `active + task_running == false` 退避恢复。
    - **旧手机 × 新桌面**：未携带新能力标记的旧手机调用 `flow.status` 时，新桌面**绝不返回旧手机不认识的 `state = "failed"` 或 `"superseded"`**——命中 `failed` 终态时返回结构化控制面拒绝错误 `Resp::err(id, RespError::new(reason))`（旧手机 `DesktopRejected` 与推送共用同一分类表，立即按 `storage_full` / `fetch_failed` 退出，绝不死等）；命中 `superseded` 时返回 `state = "cancelled"`（旧手机识别为 `.cancelled` 安全退出）。
- **反例**：新桌面直接向旧手机返回 `{"state":"failed",...}` 导致旧手机落入 `default: keepPolling` 永久死等；或 `storage_full` 后手机轮询 `flow.status` 持续触发桌面重新拉取。

## 详细设计：改动范围、协议扩展与状态机

### 1. 改动文件清单

| 文件路径 | 基线行号 | 改动摘要 |
| --- | --- | --- |
| `crates/proto/src/msgs.rs` | `:718-744, :1106-1120` | 新增能力常量 `capabilities::FLOW_STATUS_TERMINAL_V1 = "flow.status.terminal.v1"`；`FlowTupleRef` 新增可选向后兼容字段 `#[serde(default, skip_serializing_if = "Option::is_none")] pub supports_terminal_status: Option<bool>`；`FlowStatusReply` 新增可选字段 `reason: Option<Reason>`、`failure_class: Option<String>`、`retry_after_ms: Option<u64>`，约定 `state` 扩展 `"failed"` 与 `"superseded"`（仅在客户端支持时下发）。 |
| `crates/storage/migrations/0019_flow_delivery_failed_state.sql` & `crates/storage/src/flow_delivery_repo.rs` | `0013:39-51`; `flow_delivery_repo.rs:17-63, :128-167, :232-302` | `flow_delivery` 表重建/扩展 `CHECK (state IN ('active', 'cancelled', 'completed', 'failed'))` 并增加 `failure_reason TEXT`、`failure_class TEXT`、`retry_after_ms INTEGER`；新增 `fail_flow_grant` 原子 CAS、重启收敛 `converge_inflight_grants_on_boot`、`flow_grant_by_sequence` 兜底查询，保持 `complete_flow_grant` 与 `fail_flow_grant` 互斥。 |
| `crates/daemon/src/flow_delivery.rs` & `crates/daemon/src/router.rs` | `flow_delivery.rs:407-511, :671-745, :1244-1301, :1483-1573, :1765-1893, :2091-2098`; `router.rs:34-40, :980-1002` | 引入有界 `FailedOutcomeCache`（内存双保险）与 `CANCEL_AWAIT_TIMEOUT` 有界退出；`spawn_fetch_task` 分配单调 `attempt_gen` 隔离 `staged_path`，失败时先写内存表再 CAS 落库并继续推送 `flow.failed`；启动时收敛遗留 `active` 行；`status()` 改纯只读优先（不再盲目 respawn）、支持 `(peer, pairing_id, queue_sequence)` 过期 `lease_token` 兜底，并按 `tuple.supports_terminal_status` 对旧手机平滑回退（`failed` → 结构化 `Resp::err(reason)`、`superseded` → `state = "cancelled"`）；`router.rs` 注册 `FLOW_STATUS_TERMINAL_V1`。 |
| `apps/ios/Packages/PPassCore/Sources/PPassCore/{Proto/Messages.swift,Flow/DeliveryClassification.swift,Flow/DeliveryPort.swift}` | `Messages.swift:865-902`; `DeliveryClassification.swift:157-299`; `DeliveryPort.swift:426-592` | 同步 `FlowTupleRef` / `FlowStatusReply` 扩展字段与 `FLOW_STATUS_TERMINAL_V1`；彻底删除 `subscriptionLost` 与 `quickStatus(3s) -> pause()`；`flowWaitStep` 拆分为三段独立状态机（`awaitingFirstByte` / `transferring` / `awaitingDesktopCommit`），超阈值仅返回 `.reconcileStatusNow`（不再直掐），加入单调时钟跳变夹紧与同 tuple `single-flight` 状态查询；`flowStatusPollOutcome` 识别 `failed(reason, class, retryAfterMs)` 与 `superseded`。 |
| `apps/android/app/src/main/java/com/hawkeyexb/ppass/{proto/Proto.kt,backup/flow/NativeFlowDeliveryPort.kt}` | `Proto.kt:475-488`; `NativeFlowDeliveryPort.kt:480-685, :764-883` | 与 iOS 完全对称：同步 proto 扩展、删除 `subscriptionLost` 与 `quickStatus(3s) -> pause()`、三段独立状态机与预算、抗时钟跳变、同 tuple `single-flight` `flow.status`、以及 `failed` / `superseded` 权威终态消费。 |

### 2. 三段独立状态与权威对账流转

| 阶段 | 进入条件 | 局部信号阈值 | 超阈值动作 | 退出条件（唯一权威） |
| --- | --- | --- | --- | --- |
| **A. `awaiting_first_byte`** | `offer` 返回 `active` 后，`bytesSent == nil \|\| 0` | `firstByteReconcileThresholdMs = 15_000`（时钟步进夹紧） | 发起 single-flight `flow.status` 对账（**不 `pause`**） | 收到首字节 → 转 B；或权威终态 / 连续状态查询失败上限 |
| **B. `transferring`** | `bytesSent > 0` 且本地未结束 | `transferStallReconcileThresholdMs = 180_000`（仅真实字节增量重置） | 发起 single-flight `flow.status` 对账（**不直掐**）；桌面报 `active` 则退避复查 | `local == .completed` → 转 C；或权威终态 / 连续状态查询失败上限 |
| **C. `awaiting_desktop_commit`** | `local == .completed`（本地发完 ≠ 电脑落盘完） | **无短总死亡超时**；保留 `served` 供数租约 | 推送加速 + 退避 single-flight `flow.status` 轮询 | 唯权威 `completed(receipt)`（四字段核对通过）或 `failed` / `cancelled` / `superseded` |

### 3. 桌面 `flow.status` 权威裁决与旧端兼容矩阵

| 桌面权威状态 | 新手机（`supports_terminal_status == Some(true)`） | 旧手机（`None` / `Some(false)`） |
| --- | --- | --- |
| `active`（任务在跑） | `FlowStatusReply { state: "active", task_running: true }` | 同左 |
| `completed` | `FlowStatusReply { state: "completed", receipt: Some(r), task_running: false }` | 同左 |
| `cancelled` | `FlowStatusReply { state: "cancelled", task_running: false }` | 同左 |
| `failed`（内存表或 DB 命中） | `FlowStatusReply { state: "failed", reason: Some(r), failure_class, retry_after_ms, task_running: false }` | **控制面结构化拒绝** `Resp::err(id, RespError::new(r))`（旧端立刻按 `reasonClass` 退出，绝不死等） |
| 过期 `lease_token` 命中新行 | `FlowStatusReply { state: "superseded", task_running: false }`（若旧租约有失败记录则优先返 `failed`） | `FlowStatusReply { state: "cancelled", task_running: false }`（旧端安全退出，不扣单张失败） |

## 测试与反证映射（红 → 绿 → 撤销回红）

| 用例编号 | 对应不变量 | 生产接缝与红 → 绿 → 撤销回红闭环 |
| --- | --- | --- |
| `TC-2479-01` | `INV-2479-1` | **iOS/Android 推送断连不反杀**：大视频持续推进字节期间注入推送断连 + 连续重建失败 + `flow.status` 4s 慢响应；**红**：基线 `subscription_lost -> quickStatus(3s)` 调用 `pause()` 掐断流；**绿**：零 `pause()`、推送后台退避重建、最终经 `flow.status` 拿到回执确认；**撤销回红**：恢复 `subscriptionLost -> quickStatus -> pause` 即红。 |
| `TC-2479-02` | `INV-2479-2` | **停滞对账 + 时钟跳变 + single-flight + WAL 快照读**：分别注入慢盘背压、单调时钟 +300s 跳变与并发状态轮询；**红**：基线直接 `.stalled -> pause()`；**绿**：超阈值仅发 single-flight `flow.status` 对账、活跃任务不被掐断、桌面入库期间 `flow.status` 零锁阻塞在 100ms 内返回；**撤销回红**：恢复 `.stalled` 直调 `pause()` 或在 `status()` 加 `fetch_locks` 即红。 |
| `TC-2479-03` | `INV-2479-3` | **三段预算与慢盘落盘保留供数**：`local == .completed` 后注入 10 分钟虚拟时钟慢盘 fsync 延迟且期间桌面重拉一次缺失块；**红**：提前释放租约或短总超时放弃；**绿**：阶段 C 保持 `served` 供数不报 `NotImported`，直至收到权威 `completed(receipt)` 才释保留；**撤销回红**：阶段 C 加短超时或本地发完即释保留即红。 |
| `TC-2479-04` | `INV-2479-4` | **桌面双保险失败、CAS 互斥、代次 staging、有界取消、重启收敛与过期 lease**：① 注入磁盘满（DB 写失败），验证内存 `FailedOutcomeCache` 仍让 `flow.status` 返 `storage_full`；② 并发 `complete` 与 `fail` 验证严格互斥；③ 旧任务退出不删新 `attempt_gen` staging；④ 阻塞旧任务不超 `CANCEL_AWAIT_TIMEOUT` 拖死新尝试；⑤ 重启后遗留 `active` 收敛且不再无脑 respawn；⑥ 过期 `lease_token` 查询返回 `superseded` / `failed` 而非 `not_found`；**撤销回红**：去掉内存表、代次路径或 CAS 守卫即红。 |
| `TC-2479-05` | `INV-2479-5` | **防锤盘与双向 Wire Fixture**：① `storage_full`（permanent）后连查 5 次 `flow.status` 验证零 respawn、`fetch_failed`（transient）带 `retry_after_ms`；② 固定 JSON wire fixture 覆盖「旧手机 × 新桌面」（收 `Resp::err(storage_full)` 与 `state="cancelled"` 均立即退出不死等）与「新手机 × 旧桌面」（忽略缺失扩展字段并平滑收敛）；**撤销回红**：向旧手机下发 `state="failed"` 即红。 |

## `.github/core-paths.txt` 门禁分级与合入条件

- **路径命中与级别判定**：后续代码实现将改动 `crates/proto/**`（`:39`）、`crates/storage/**`（`:89`）、`apps/ios/Packages/PPassCore/Sources/PPassCore/Proto/**`（`:77`）及 `crates/daemon/src/flow_delivery.rs` 与双端流式交付代码，按 `tools/flow/acceptance-gate.sh` 判定为 **`core`（人控·用户可见核心）**。
- **合入硬条件**：
  1. 本决策文档先合入 `origin/main` 且状态为 `已采纳`（本 PR 仅落文档，不动实现代码）。
  2. `#2480`（PR `#2498`）合入 `main` 后，代码实现 PR（`closes #2479`）正文引用 `docs/decisions/2026-12-28-0142-flow-control-data-plane-boundary.md`，并附 `INV-2479-1..5` → `TC-2479-01..05` 对照表与双向 wire fixture 反证。

## 备选方案（未采纳）

1. **保留 `subscription_lost -> quickStatus`，仅把 3 秒超时拉长到 30 秒**：
   - 仍允许辅助推送通道反向取消主数据面，未根治跨层越权；网络抖动或慢盘时只是把误杀延后，而非结构消除。
2. **失败终态只存内存或只存 SQLite**：
   - 只存内存无法跨 daemon 重启保持权威状态；只存 SQLite 在最典型的 `storage_full`（ENOSPC）场景下自身就会写库失败，导致最需要回报的磁盘满反而退化回无限重试。必须采用「内存有界表 + SQLite 持久化」双保险。
3. **直接升级协议主版本号（`proto_ver`）强制双端同步升级**：
   - 代价过高且会打断存量用户升级窗口；通过 `Hello.capabilities` + `FlowTupleRef.supports_terminal_status` 能力位协商即可实现新旧端零死等平滑兼容。

## 后果、最坏失效分析与明确不做

### 后果与代价

- `flow_delivery` 表新增 1 次向后兼容迁移（`0019`）与进程内有界 `FailedOutcomeCache`；双端等待循环从单一 `flowWaitStep` 升级为显式三段状态机，代码略有增加，但彻底消除了隐式状态耦合与跨端行为漂移。
- 取消任务改为有界 `cancel-and-await` 后，极端慢盘下被分离的旧任务可能在后台短暂收尾；由于 staging 按 `attempt_gen` 物理隔离且写回执受 SQLite 原子 CAS 保护，旧任务无法污染新尝试或破坏数据一致性。

### 最坏失效分析

- **内存 `FailedOutcomeCache` 在极端高频失败下发生淘汰**：正常空间下已同步落 SQLite，仍可查到权威失败；仅在「磁盘持续满且单机连续触发超 1024 次不同尝试失败」时最老记录被淘汰，此时手机重提 `flow.offer` 仍会被 `admit()` 空间预检立即以 `storage_full` 拦截，不会发生无界锤盘。
- **旧手机绕过 `supports_terminal_status` 字段**：桌面默认将其视为 `false`（fail-safe），始终走旧端可识别的结构化错误/`cancelled` 出口，绝不向旧端吐出未知 `state`。

### 明确不做

- **不包含诊断包脱敏与 Windows `daemon-boot.log` 采集**（已拆出为独立卡 `#2506`，规划在 `0.14.3`）；
- 不修改桌面连接池租约与 60s 数据面停滞看门狗（归 `#2475`）、不修改手机 `pause()` 租约与导入句柄生命周期（归 `#2476`）；
- 不修改 `.github/core-paths.txt`。
