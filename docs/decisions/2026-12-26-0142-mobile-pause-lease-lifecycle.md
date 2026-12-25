# 手机端暂停租约、供数预约与导入句柄生命周期方案

- 状态：已采纳
- 日期：2026-12-26
- 采纳：已确认采用暂停（`stop_lease`）与解绑（`revoke`）正交解耦、单调 `serve_reservation_id` 供数预约、`LeaseSlot` 统一代次核验、原配对不可变 `(pairing_id, expected_epoch)` 导入守卫及原生返回即建兜底释放方案（作为 `0.14.2` 同步不断流系列 `#2476` 独立落地依据）
- 关联：[#2476](https://github.com/hawkeye-xb/P-Pass/issues/2476)

## 背景与源码根因证据

手机端在同轮断网短重试、并发供数切换、跨断开/同电脑重配排队导入以及原生导入后的失败/取消路径上，存在结构性的租约与导入所有权错配。基于当前 `origin/main`（`d2c5080f6ec24d6e58bae4be92106a241491cf2f`，锁定依赖 `iroh-blobs 0.105.0`）逐行核实，根因如下：

1. **`pause()` 误调全量 `revoke()` 清空已导入内容，破坏同轮 `2s + 4s` 短重试**：
   - iOS `DeliveryPort.swift`（`:331, :359, :368, :372, :414, :432, :443, :449, :472, :478, :485, :511`）与 Android `NativeFlowDeliveryPort.kt`（`:396, :436, :446, :451, :504, :519, :535, :544, :574, :584, :610`）在单次尝试遇到网络中断、取消或控制面异常返回 `pathFailure` 前均调用 `pause(lease)`。
   - 然而，iOS `apps/ios/PPass/Live/LiveFlowPorts.swift:257-261` 与 Android `apps/android/app/src/main/java/com/hawkeyexb/ppass/backup/flow/IrohBlobsProviderBridge.kt:100-106`（其原生 `revoke()` 覆写位于 `AndroidNativeIrohBlobsProvider.kt:42-44`）在 `pause()` 内均调用了 `provider.revoke()`，在 `crates/transport/src/provider.rs:950-961` 中将 `self.imports` 整表清空。
   - 2 秒后同轮 `deliverWithRetries`（`apps/ios/Packages/PPassCore/Sources/PPassCore/Flow/FlowEngine.swift:243-244, :1818-1849`、`apps/android/app/src/main/java/com/hawkeyexb/ppass/backup/flow/FlowEngine.kt:1382-1424, :1667-1668`，路径退避固定为 `2s + 4s`）复用同一 `request` 不重导直接二次 `serve`，当场命中 `ServeError::NotImported`（`provider.rs:2268-2269` → `crates/transport/src/mobile_ffi.rs:686`）。
   - 由于 iOS `DeliveryClassification.swift:126-136` 与 Android `NativeFlowDeliveryPort.kt:287-302` / `AndroidNativeIrohBlobsProvider.kt:95-109` 将 `NotImported` 归类为单文件错误（`itemFailure`），引擎**不再消耗第 2 段 `4s` 路径退避**，而是切入独立的单件失败立即重试 1 次分支（`itemRetries: 0 -> 1`），再次命中 `NotImported` 后当场退出本轮并记 1 次订单失败，跨轮累计达 `maxFailures = 2` 后打入永久 `FAILED`（`apps/ios/Packages/PPassCore/Sources/PPassCore/Storage/OrderTypes.swift:29`）。
2. **双锁分步切换、上线前陈旧探测、无代次原生接口与同配对旧 `serve` 抢槽**：
   - `provider.rs` 当前使用两把独立互斥锁 `dispatch` 与 `active`（`provider.rs:77-78, :951-958, :1391-1404, :2276-2285`），在 `serve_async`（`:2264-2290`）中先在 `online_endpoint("serving").await`（`:1219-1263, :2275`）之前探测源健康，返回后才调用 `ensure_active_handler` 并原地 `activity.reset()` 复用旧 `StopAwareBlobsProtocol`；且槽切换前未在同锁内同步置旧 handler `accepting = false`（`:574-586, :696-717`）。
   - `mobile_ffi.rs:697-717` 与 `provider.rs:969-1002` 的 `stop_active_fetch`、`release_retention`、`transfer_status` 与 `source_fault` 均无代次参数，且 `handler.status()`（`provider.rs:606-629`）内部另取连接表锁，易造成锁嵌套或清槽后返回陈旧状态。
   - 双端桥接（`LiveFlowPorts.swift:10-24, :67-70, :229-240`、`IrohBlobsProviderBridge.kt:84, :93-120, :128-137`、`NativeFlowDeliveryPort.kt:379-398`）维护可变单槽仅按同轮不变的 `(orderId, leaseToken)` 比对。在同一配对内，旧 `serve` A 若在进入 FFI 前已取消或卡在 `online_endpoint().await` 期间被同配对新尝试 B 先装入槽位并开始供数，A 恢复后若仅复查导入身份而不核对供数预约，仍可在最终短锁内禁用并替换 B；事后桥接层按 A 的新 `lease_gen` 停止也无法恢复已被关闭的 B。
3. **跨断开与同电脑重配缺少原配对不可变 `(pairing_id, expected_epoch)` 归属绑定**：
   - `crates/transport/src/mobile_ffi.rs:649-664` 在进入串行锁前先执行打开文件（`:650`）或复制 FD（`:661`），随后调用在 `provider.rs:2079-2083` 的 `import_lock` 上排队串行执行整次导入，直至 `:2187-2193` / `:2239-2245` 才写入 `self.imports`。
   - 移动端在进入导入层之前已确定原配对与条目：iOS `LiveFlowPorts.swift:67-70, :140-147, :168-175` 在取原图后派发 `Task.detached`，且 `FlowEngine.swift:1467-1499` 的 `importWithRetry` 遇错会再次进入 importer（即使 `LiveBackend.swift:1006-1010` / `FlowEngine.swift:615-627` 在正常断开时取消并等待轮次）；Android `FlowEngine.kt:981-986, :992-1008, :1132-1149` 已持有 `pid` 但在 `withContext(io)` 内调用 importer，且 `AndroidFlowRuntime.kt:224-240, :243-258, :272-285` 跨配对复用同一进程原生 provider、取消旧 scope 不等待阻塞原生调用退出，复用键仅取 `daemonNodeId` 无法区分同电脑重新配对。若直到进入 importer 或拿到 `import_lock` 后才读取全局 `current_revoke_epoch()`，或代次失配后进入普通重试再领新代次，旧配对在途工作即可跨同电脑重配领到新代次并写入新表。
4. **原生导入返回到外层接管之间存在所有权泄漏空窗，且按裸 `hash` 覆写释放会误伤同内容持有者**：
   - `provider.rs:2187-2193, :2239-2245, :2295-2308`、`LiveFlowPorts.swift:143-146, :171-174, :194-200` 与 `FolderImporter.swift:80-85, :98-118` 按裸 `hash` 覆盖与删除引用，同 `hash` 并发或相邻持有者会互相误清。
   - iOS `apps/ios/PPass/Live/FolderImporter.swift:61-65` 在原生 `importMedia` 返回已入表句柄后才检查回退枚举并可能直接抛错重试，外层引擎拿不到句柄导致原生持有泄漏；Android `FlowEngine.kt:1000-1008, :1133-1149` 在 `withContext(io)` 切回外层 dispatcher 前若协程取消，已成功的原生导入结果在进入外层 `finally` 之前丢失，同样造成泄漏。
5. **非成功退出分支普遍漏调 `release`**：
   - 此前 `pause()` 误调 `revoke()` 掩盖了上层引擎释放缺口：iOS `FlowEngine.swift:1723-1725, :1762-1764, :1782-1796` 与 Android `FlowEngine.kt:1052-1056, :1302-1321, :1348-1364` 在回执四字段不匹配、状态跃迁未命中、`pathFailure` 耗尽退 `desktopUnreachable`、`peerFailure`（如桌面 `storage_full`）、`pairingLost` 与 `versionMismatch` 退出分支上均未释放导入引用。

## 第一性原理本质与标准解

### 本质要保证的四件事

1. **供数尝试租约（Attempt Lease）与导入内容持有（Import Hold）正交解耦**：一次网络拉取尝试的启停（`stop_lease`）只控制该次传输通道与活跃连接，绝不销毁同一条目在同轮内可复用的已导入内容；只有条目离开作用域时按唯一 `import_id` 精确释放，或显式断连/解绑时才通过 `revoke()` 全量清空。
2. **所有异步跨边界操作均受单调代次与预约栅栏保护**：
   - 供数发布受原生单调 `serve_reservation_id` 保护，杜绝同配对旧尝试在进 FFI 前或上线等待恢复后抢占已活跃的新槽；
   - 全部单次尝试原生操作（停止、释放保留、健康快照）均在 Rust 生效点核对 `lease_gen`（快照另核 `slot.active.is_some()`）；
   - 导入全链由原配对所有者前置绑定不可变 `(pairing_id, expected_epoch)`，杜绝跨断开或同电脑重配的旧调用在排队后领到新代次。
3. **资源所有权自原生返回瞬间零空窗托管**：凡原生已入表的 `ImportHandle(hash, import_id, revoke_epoch)`，必须在接到返回值的同一执行段立即建立精确释放兜底，直至安全转交外层条目作用域（`defer` / `finally`）后才解除本段兜底，且按 `(hash, import_id)` 引用计数隔离同 `hash` 多持有者。
4. **严格单调锁序与锁外 I/O**：`BlobsProvider` 内部锁序固定为 `import_lock -> stored -> imports -> lease_slot`（叶子锁 `imports -> lease_slot`），所有异步等待、连接关闭、连接表状态读取、源探测与 `HeldImport` 析构均在锁外执行。

### 标准做法与对齐说明

本方案采用资源生命周期管理与并发协议的通行标准解：**RAII / Scope-Guard 所有权接力 + 单调代次栅栏（Epoch / Generation Fencing）+ 预领预约句柄（Pre-claimed Monotonic Reservation）+ 引用计数句柄表**。

### 明确不变边界：保持既有 `2s + 4s` 短重试退避窗口不变

- **不改变既有 `2s + 4s` 路径失败短重试退避常量与重试语义**：iOS `FlowEngine.swift:243-244, :1818-1849`（`pathFailureRetryDelaysMs = [2_000, 4_000]`）与 Android `FlowEngine.kt:1382-1424, :1667-1668`（`PATH_FAILURE_RETRY_DELAYS_MS = listOf(2_000L, 4_000L)`）保持原值不变。
- 真正的 `ServeError::NotImported` 仍维持为单文件错误（`itemFailure`，见 iOS `DeliveryClassification.swift:126-136`、Android `NativeFlowDeliveryPort.kt:287-302` / `AndroidNativeIrohBlobsProvider.kt:95-109`）：若首段 `2s` 退避后持续遇到 `NotImported`，仅走独立的 `itemFailure` 立即重试 1 次分支（不消耗第 2 段 `4s` 路径退避），连续失败即退出本轮。本方案通过使 `pause()` 保留同轮导入，确保正常断网重试不再误触发 `NotImported`，从而能完整走通 `2s` 与 `4s` 两段路径退避。

## 验收不变量（`INV-2476-1`..`INV-2476-3`）

### `INV-2476-1`（暂停供数租约与保留同轮导入内容正交解耦，严格维持 `2s + 4s` 短重试窗口）

- **条件**：单件素材已通过 `import_media` / `import_file` 取得 `ImportHandle { content_hash, import_id, revoke_epoch }`，在同轮 `deliverWithRetries`（严格保持 `2s + 4s` 两段路径失败退避不变）内因网络中断或超时触发 `pause(servedAttempt)` 后，不重导直接再次 `serve`。
- **结果**：
  - `pause()` 仅调用按代次校验的 `stop_lease(lease_gen)`、绝不调用 `revoke()`（仅显式断连/解绑调用全量 `revoke()`）。
  - `stop_lease(lease_gen)` 在 `lease_slot` 短锁内同步置该代次 handler 的 `accepting = false`、清空匹配槽位并在锁外关闭在飞连接，**`self.imports` 中该 `import_id` 对应的 `HeldImport` 保持完好**。
  - 下一次 `serve_leased` 在 `online_endpoint("serving").await` 之后执行最终源健康探测，并在 `imports -> lease_slot` 短锁内同锁禁用旧 handler 接纳并安装全新的独立 `StopAwareBlobsProtocol`（拥有独立 `TransferActivity`），锁外关闭被替换旧连接，成功续传缺失区间；跑满 `2s` 与 `4s` 两段路径重试均零 `NotImported`、零整文件重读重算 Bao 树。
- **反例**：`pause` 调用 `revoke()` 清空 `self.imports` 导致 2 秒后重试报 `NotImported` 落入 `itemFailure` 立即重试分支退出；或切换槽位后旧 handler 在锁外关闭前仍短暂接纳新入站连接；或复用 `online_endpoint().await` 之前的陈旧源预检结果。

### `INV-2476-2`（单调供数预约防同配对抢槽 + 全原生生效点核验 `lease_gen` + 原配对不可变 `(pairing_id, expected_epoch)` 导入三关守卫）

- **条件**：
  1. 同配对内旧供数尝试 A 在进入 FFI 前已取消、卡在 `online_endpoint().await` 上线等待中、或已完成原生发布但结果尚未返回桥接层期间，同配对新尝试 B 先装入槽位并开始供数；或并发调用 `stop_lease` / `release_lease_retention` / `lease_health_snapshot`（含 `stop_lease` 清槽后未增代次）。
  2. 旧配对轮次/条目已确定原 `pairing_id` 后，在尚未进入 importer、等待原图/打开文件/复制 FD、`Task.detached` 或 `withContext(io)` 派发进 FFI、在 `import_lock` 上排队、或长耗时 Bao 哈希期间并发发生断开 `revoke()` 或同台电脑重新配对（产生新 `pairing_id` 与新 `revoke_epoch`）。
- **结果**：
  1. **单调供数预约（`serve_reservation_id`）与返回后条件停止**：移动端在认领本次 `serve`、派发至异步任务/FFI 之前，先向原生预领单调 `serve_reservation_id`（任一取消、撤配或更新的 `serve` 预领请求均使其在原生失效）。`serve_leased` 最终短锁在禁用当前活跃 handler 之前，**同时核验该预约仍为当前有效、导入身份匹配且未取消**——任一失配立即放弃、绝不触碰同配对已活跃的 B；保留返回后若任务已取消/归属变更则按本次精确 `served.lease_gen` 条件调用 `stop_lease` 的后置兜底（覆盖发布已成功但返回迟到的窗口）。
  2. **全原生生效点校验 `lease_gen` 与 `lease_health_snapshot`**：`stop_lease(lease_gen)`、`release_lease_retention(lease_gen)` 与 `lease_health_snapshot(lease_gen)` 均在 Rust 生效点核对 `slot.lease_gen == expected_gen`；`lease_health_snapshot` 在 `lease_slot` 短锁内仅克隆轻量 `handler` 与 `watch` 引用，在锁外计算 `handler.status()` 与源探测，返回前再次短锁**同时核对 `slot.lease_gen == expected_gen && slot.active.is_some()`**，任一不满足统一返回 `NoLease`。移动端移除可变桥接单槽。
  3. **原配对不可变 `(pairing_id, expected_epoch)` 绑定与三关核验**：在轮次或条目已知原 `pairing_id` 的所有者处、进入 I/O 或导入层**之前**，从与撤配及新配对启用统一排序的配对状态中取得相符的不可变 `(pairing_id, expected_epoch)` 令牌（Android 运行时复用键纳入 `pairing_id` 以区分同电脑重配）。该令牌贯穿该条目全过程与导入重试，并直传 FFI 与 `BlobsProvider`，在三处核对 `revoke_epoch == expected_epoch`：① FFI 入口（打开文件 `mobile_ffi.rs:650` / 复制 FD `mobile_ffi.rs:661` 前，零打开、零复制 FD）；② 在 `import_lock` 上排队拿锁后；③ 写 `imports` 表前。任一处报过期代次，上层直接按取消或配对已变化分支退出，**绝不重新领取新代次、绝不消耗 `itemFailure` 失败预算**。
- **反例**：旧 `serve` A 在上线等待恢复后未验预约直接替换同配对 B；或 `lease_health_snapshot` 在 `stop_lease` 清槽后未验 `slot.active.is_some()` 返回过期状态；或在进入 importer / 拿到 `import_lock` 后才读取全局 `current_revoke_epoch()`，或过期代次落入普通导入重试重新领取代次，导致跨同电脑重配的旧导入打开文件并写入新表。

### `INV-2476-3`（原生返回即建立释放兜底 + 按 `ImportHandle(hash, import_id, revoke_epoch)` 精确释放 + 显式断连全清）

- **条件**：原生 `import_file` / `import_media` 已将条目写入 `self.imports` 并返回 `ImportHandle`，随后在本地后置校验拒收回退（如 iOS `FolderImporter.swift:61-65`）、切回外层调度器/协程取消（如 Android `FlowEngine.kt:1000-1008, :1133-1149`）、或单件任意业务退出路径（确认成功、回执失配、状态跃迁未命中、源文件缺失/改写、单项失败、短重试耗尽进等待、对端满盘等待、配对失效、版本不兼容、取消、目录移除）离开作用域；或发生自动/手选/多路径同 `hash` 交叠；或发生显式断开配对。
- **结果**：
  - 在接到原生 `ImportHandle`（含唯一 `import_id`）的**同一执行段**先建立精确释放兜底（iOS 位于 `FolderImporter` 回退判定及本地 `heldScopes` 登记之前，Android 位于 `withContext(io)` 等可能因取消丢弃返回值的上下文切换之前），任何校验失败、异常或取消均立即按该 `(hash, import_id)` 释放句柄；仅在安全转交外层 `withHeldImport(handle)` 作用域（`defer` / `finally`）后才解除本段兜底。
  - 外层离开单件作用域时统一调用 `release_import(hash, import_id)` 仅摘除本次认领的 `import_id`（仅当该 `hash` 下最后一个 `import_id` 释放时才移除底层共享 `HeldImport`），绝不误清其他同 `hash` 持有者。
  - 显式断连/解绑路径继续调用全量 `revoke()`，递增 `revoke_epoch`、使活跃预约与当前 `LeaseSlot` 同步失效并清空全部导入持有。
- **反例**：iOS `FolderImporter` 在原生成功后因回退不可接受直接抛错而未释放句柄；或 Android `withContext(io)` 内原生返回成功但切回外层前取消导致句柄无人回收；或非成功退出分支漏调 `release`；或按裸 `hash` 释放误清同 `hash` 其他活跃持有者。

## 详细设计：数据结构、改动范围、并发锁序与状态机

### 1. 改动文件清单

| 文件路径 | 基线行号 | 改动摘要 |
| --- | --- | --- |
| `crates/transport/src/provider.rs` | `:76-88, :238-257, :335-395, :574-629, :696-717, :944-1005, :1219-1263, :1391-1405, :2079-2117, :2185-2308` | 将 `dispatch` 与 `active` 合并为单一 `lease_slot: Arc<Mutex<LeaseSlot>>`（含单调 `lease_gen: u64` 与预约状态 `active_reservation: Option<u64>` / `next_reservation_id: u64`），保留 `:335-395` 已配对准入、端点连接表与关闭钩子；`imports` 升级为带 `revoke_epoch: u64` 与唯一 `import_id: u64` 的 `ImportsTable`；新增 `current_revoke_epoch()`、`begin_serve_reservation()`、`cancel_serve_reservation(reservation_id)`；导入接收 `expected_epoch: u64`，在入 `import_lock` 前、在 `import_lock` 上排队拿锁后及写 `imports` 前三处核对；`serve_leased(hash, import_id, expected_epoch, reservation_id)` 将最终源探测置于 `online_endpoint("serving").await` 之后，最终短锁在禁用旧 handler 前同验预约、导入身份与未取消；统一提供按 `lease_gen` 校验的 `stop_lease`、`release_lease_retention`、`lease_health_snapshot` 与按 `(hash, import_id)` 释放的 `release_import`。 |
| `crates/transport/src/mobile_ffi.rs` | `:645-717` | UniFFI 导出 `current_revoke_epoch() -> u64`、`begin_serve_reservation() -> u64`、`cancel_serve_reservation(reservation_id: u64)`；更新 `import_file(path, expected_epoch)` 与 `import_media(path, fd, expected_epoch)` 在打开文件（`:650`）/ 复制 FD（`:661`）之前即核对 `current_revoke_epoch() == expected_epoch`（失配返回类型化 `FfiError::RevokedEpoch`，零打开/零复制 FD）；扩展 `MediaImport` 携带 `import_id: u64` 与 `revoke_epoch: u64`；导出 `ServedLease { ticket: String, lease_gen: u64 }`、`LeaseHealthSnapshot { status: TransferStatus, source_fault: Option<String> }` 及 `serve_leased`、`stop_lease`、`release_lease_retention`、`lease_health_snapshot`、`release_import`（生产交付链禁用无代次旧包装）。 |
| `apps/ios/PPass/Live/{LiveBackend,LiveFlowPorts,FolderImporter}.swift` & `apps/ios/Packages/PPassCore/Sources/PPassCore/Flow/{FlowTypes,DeliveryPort,FlowEngine}.swift` | `LiveBackend.swift:1006-1010`; `LiveFlowPorts.swift:10-42, :67-71, :140-178, :187-264`; `FolderImporter.swift:44-118`; `DeliveryPort.swift:315-520`; `FlowEngine.swift:615-627, :1467-1501, :1715-1852` | 在配对状态与撤配/重配统一排序处获取不可变 `(pairingId, expectedEpoch)` 令牌，由 `FlowEngine` 贯穿条目导入与重试（过期代次直接按取消/配对变化退出，不重取代次、不耗 `itemFailure`）；`PhotoImporter` / `FolderImporter` 在原生返回 `ImportHandle` 的同一执行段先建立精确释放兜底（覆盖 `FolderImporter.swift:61-65` 回退抛错与 `heldScopes` 登记失败）并按 `importId` 管理 `held` / `heldScopes`；移除 `NativeProvider` 可变单槽，`DeliveryPort` 认领 `serve` 前预领 `serve_reservation_id`、取消时立即 `cancel_serve_reservation`、返回迟到时按 `served.leaseGen` 条件 `stop_lease`，所有暂停/释放保留/快照统一直传 `attempt.leaseGen`；`FlowEngine` 全退出路径通过 `withHeldImport(handle)` 的 `defer` 精确释放。 |
| `apps/android/app/src/main/java/com/hawkeyexb/ppass/backup/flow/{AndroidFlowRuntime,AndroidMediaImporter,IrohBlobsProviderBridge,AndroidNativeIrohBlobsProvider,NativeFlowDeliveryPort,FlowEngine}.kt` | `AndroidFlowRuntime.kt:224-290`; `AndroidMediaImporter.kt:25-58`; `IrohBlobsProviderBridge.kt:83-142`; `AndroidNativeIrohBlobsProvider.kt:25-112`; `NativeFlowDeliveryPort.kt:287-302, :379-615`; `FlowEngine.kt:981-1058, :1132-1149, :1300-1425` | `AndroidFlowRuntime` 复用键纳入 `pairingId`（与 `daemonNodeId` 共同标识配对归属），将撤配 `revoke()`、新配对启用与 `(pairingId, expectedEpoch)` 令牌发放纳入同一串行配对状态锁；`FlowEngine.kt` 在进入 `withContext(io)` 之前即绑定不可变 `(pairingId, expectedEpoch)`，过期代次不重取代次、不耗 `itemFailure`；在 `withContext(io)` 接到原生 `ImportHandle` 的同一执行段内先登记精确释放兜底（防止切回外层 dispatcher 前取消丢失返回值），成功转交外层 `withHeldImport(handle)` 的 `finally` 后才解除本段兜底；移除 `IrohBlobsProviderBridge` 可变 `@Volatile var active` 单槽，派发 `serve` 前预领 `serve_reservation_id` 并以 `NonCancellable` 衔接取消与返回后按 `served.leaseGen` 条件 `stopLease`，全操作直传 `attempt.leaseGen`。 |
| `crates/transport/tests/provider_pause_lease_lifecycle.rs`、`apps/ios/PPassTests/FfiBlobProviderPauseTests.swift` 及 Android 真桥测试 | `FfiBlobProviderPauseTests.swift:50-98` 及新增/扩展测试 | 将既有暂停测试更新为验证「`pause` 保留同轮 `ImportHandle` 跑满 `2s + 4s` 续传，`release_import` / 显式断连 `revoke` 后才 `NotImported`」，并落地 `TC-CORE-005`..`TC-CORE-009` 全套红 → 绿 → 撤销回红反证。 |

### 2. 核心类型与跨语言接口

```rust
struct ImportsTable {
    revoke_epoch: u64,
    next_import_id: u64,
    entries: HashMap<Hash, Vec<(u64, HeldImport)>>,
}

struct LeaseSlot {
    lease_gen: u64,
    next_reservation_id: u64,
    current_reservation: Option<u64>, // 仅允许最新未取消的预约成功安装新槽
    active: Option<ActiveProvider>,   // ActiveProvider.served = Some((Hash, u64 /* import_id */))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServedLease {
    pub ticket: String,
    pub lease_gen: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LeaseHealthSnapshot {
    pub status: ActiveTransferStatus,
    pub source_fault: Option<SourceFault>,
}
```

- 移动端统一引入不可变配对归属令牌 `ImportOwnershipToken(pairingId, expectedEpoch)` 与精确导入句柄 `ImportHandle(contentHash, importId, revokeEpoch)`，并在 `BlobProvider.serve` 返回不可混用的 `ServedProviderLease(ticket, leaseGen)`。
- `FfiError` 显式区分 `RevokedEpoch`（导入/供数代次已过期）与 `ServeReservationStale`（预约已取消或被同配对新请求取代），确保移动端不会把代次失配或预约失效误归类为单文件 `itemFailure` 进而重试或扣减订单失败预算。

### 3. 并发锁序规则

为彻底消除死锁、持锁跨 `.await`、连接表锁嵌套与锁内阻塞 I/O，锁序严格固定如下：

1. **全局单调锁序**：`import_lock` → `stored` → `imports` → `lease_slot`。
2. **叶子短锁顺序**：`imports` → `lease_slot`（两者均为纯内存短临界区，任何路径均不得反向在持有 `lease_slot` 时请求 `imports`、`stored` 或 `import_lock`）。
3. **严禁锁内等待、状态读取、关连接与析构**：**所有** `.await`（包括 `online_endpoint().await`）、文件/目录 I/O 与源探测、`handler.status()`（内部独立获取 `provider.rs:606-629` 连接锁）、`close_active_connections()` 以及 `HeldImport` / `TempTag` 析构均必须在释放全部同步互斥锁之后执行。

### 4. 导入、供数预约、租约停控与释放生命周期状态机

| 阶段 / 操作 | 锁内原子操作 | 锁外动作与边界保证 |
| --- | --- | --- |
| **1. 原配对所有权绑定与三关校验导入** | ① 配对状态所有者（撤配与新配对启用统一排序）签发不可变 `(pairing_id, expected_epoch)`；<br>② FFI 入口在打开文件（`mobile_ffi.rs:650`）/ 复制 FD（`mobile_ffi.rs:661`）前短锁 `imports` 核对 `revoke_epoch == expected_epoch`；<br>③ 调用在 `import_lock` 上排队拿锁后，短锁 `imports` 复核 `revoke_epoch == expected_epoch` 并分配唯一 `import_id` 随即解锁；<br>④ 锁外完成文件探测与 Bao 导入后，写 `imports` 前再次短锁核对 `revoke_epoch == expected_epoch`，通过才将 `(import_id, held)` 插入 `entries[hash]`。 | 任一关失配立即返回 `RevokedEpoch`：入口失配保证零文件打开、零 FD 复制、零入队；尾关失配解锁后仅销毁本次临时 `TempTag`/引用资源、绝不写入表；上层收到 `RevokedEpoch` 直接按取消/配对已变化退出，绝不重领代次、绝不耗 `itemFailure` 预算。Android 运行时以 `(daemonNodeId, pairingId)` 区分同电脑重配。 |
| **2. 原生返回即建立释放兜底与外层转交** | 原生返回已入表的 `ImportHandle(hash, import_id, revoke_epoch)` 时，引用计数已在 `imports` 生效。 | 在接到原生返回值的**同一执行段**先登记精确释放兜底（closure/defer/try-catch-NonCancellable）：iOS 在 `FolderImporter.swift:61-65` 回退检查及 `heldScopes` 登记前先接住句柄，Android 在 `withContext(io)` 切回外层 dispatcher 之前先接住句柄；任一校验拒收、异常或取消均立即调 `release_import(hash, import_id)` 释放本次引用；仅在转交给外层 `withHeldImport(handle)` 作用域（`defer`/`finally`）后才解除本段兜底。 |
| **3. 单调 `serve_reservation_id` 预约与 `serve_leased` 供数发布** | ① 移动端认领本次 `serve`、派发前调 `begin_serve_reservation()`：短锁 `lease_slot` 递增 `next_reservation_id` 并写入 `current_reservation = Some(id)`（自动令该配对更早未完成预约失效）；取消时调 `cancel_serve_reservation(id)` 仅当 `current_reservation == Some(id)` 时置 `None`。<br>② `serve_leased(hash, import_id, expected_epoch, reservation_id)` 入口按 `imports -> lease_slot` 快检 `revoke_epoch == expected_epoch`、`(import_id, held)` 存在且 `current_reservation == Some(reservation_id)` 后解锁。<br>③ 锁外等待 `online_endpoint("serving").await` 完成后，短锁 `imports -> lease_slot` 复核上述三项并克隆 `watch` 与 `store` 解锁；锁外执行**最终源健康探测**并构造全新 `fresh_handler = StopAwareBlobsProtocol::new(store)`。<br>④ 最终短锁 `imports -> lease_slot`：**在禁用当前 handler 之前**同时核验 `current_reservation == Some(reservation_id)`、`revoke_epoch == expected_epoch` 且 `(import_id, held)` 仍在表；任一失配立即解锁返回 `ServeReservationStale` / `RevokedEpoch`，**完全不动已活跃槽 B**；全部通过则在 `lease_slot` 锁内同步对旧 `active` 调 `old.handler.disable_accepting()`、递增 `lease_gen`、置 `current_reservation = None` 并替换 `active` 为新 `ActiveProvider` 后依次解锁。 | 锁外若替换了旧 `active`，调用 `old.handler.close_active_connections()` 并析构；返回 `ServedLease { ticket, lease_gen }`。若移动端在收到返回值时任务已取消或配对已变更，立即以本次精确 `served.lease_gen` 条件调用 `stop_lease(served.lease_gen)` 兜底弃用，绝不触碰已接管的新尝试 B。 |
| **4. `stop_lease` / `release_lease_retention` / `lease_health_snapshot`** | ① `stop_lease(expected_gen)`：短锁 `lease_slot` → `slot.lease_gen != expected_gen` 返 `false`；匹配则在锁内同步 `disable_accepting()` 并 `take()` `slot.active`。<br>② `release_lease_retention(expected_gen)`：按 `imports -> lease_slot` 核对 `slot.lease_gen == expected_gen`，取出 `served.take()`（`(hash, import_id)`）与 `retained.take()`，同锁仅从 `imports` 摘出该 `(hash, import_id)` 项。<br>③ `lease_health_snapshot(expected_gen)`：短锁 `lease_slot` 核对 `slot.lease_gen == expected_gen && slot.active.is_some()`，仅克隆 `(handler.clone(), watch.clone())` 即刻解锁；锁外算完状态与源探测后，再次短锁 `lease_slot` **同时核对 `slot.lease_gen == expected_gen && slot.active.is_some()`**，任一不满足返回 `NoLease`。 | ① `stop_lease` 解锁后关闭旧连接并析构 `ActiveProvider`，**不触碰 `imports` 表**；<br>② `release_lease_retention` 解锁后析构摘出的 `HeldImport` 与 `retained`；<br>③ `lease_health_snapshot` 锁外执行 `handler.status()`（避免与 `provider.rs:606-629` 连接锁嵌套）与 `SourceWatch::check`。 |
| **5. 单件作用域精确释放与 `revoke()` 显式解绑全清** | ① `release_import(hash, import_id)`：按 `imports -> lease_slot` 仅摘出 `entries[hash]` 中匹配 `import_id` 的那一项（若 `slot.active.served == Some((hash, import_id))` 则置 `served = None`；队列清空时移除 `hash` 键）。<br>② `revoke()`（仅显式断连/解绑调用）：按 `imports -> lease_slot` 递增 `revoke_epoch` 并 `take` 全部 `entries`，同时递增 `lease_gen`、置 `current_reservation = None`、对旧 `active` 同步调 `disable_accepting()` 并 `take()`。 | 解锁后在锁外析构所有摘出的 `HeldImport`（`release_import` 仅析构本 `import_id`，保留同 `hash` 其他持有者）并关闭旧连接。 |

## 测试与反证映射（红 → 绿 → 撤销回红）

| 用例编号 | 层级 | 生产接缝（Seam）依赖 | 红 → 绿 → 撤销回红精确闭环 |
| --- | --- | --- | --- |
| `TC-CORE-005` | E2 Rust 快检 | `BlobsProvider::serve_leased` / `stop_lease` / `release_import` 与 `online_endpoint().await` 后置探测门闩 | **红**：基线暂停调 `revoke()`，二次 `serve` 报 `ServeError::NotImported`；**绿**：2 MiB 导入 1 次 → 预领预约并 `serve_leased` 收首段 → `stop_lease(gen)` 后仍持 1 个 `HeldImport` → 不重导再次预领并 `serve_leased` 补齐范围字节一致（且在 `online_endpoint().await` 期间注入源改写可被上线后最终探测拦截）→ `release_import(hash, import_id)` 后引用归 `0`；**撤销回红**：将 `stop_lease` 改回调 `revoke()` 或把最终源探测退回 `online_endpoint` 之前即回红。 |
| `TC-CORE-006` | E2 iOS 扩展 | 既有 `FlowEngine` + `FfiBlobProvider` + 本地真实 daemon（注入连续两次瞬时路径中断与受控退避时钟） | **红**：基线 `LiveFlowPorts.swift:260` `revoke()` 使第 2 单 2 MiB 首次断流后在 `2s` 首段重试即报 `NotImported` 转入 `itemFailure` 立即重试失败并增加 `attempts`（第 2 段 `4s` 未消耗）；**绿**：用受控时钟**连续注入两次瞬时路径中断跑满 `2s + 4s` 两段退避**，断言两段间隔精确为 `2000 ms` 与 `4000 ms`、同轮原生导入次数恒为 `1`、全程零 `NotImported`、两单 `confirmed` 且订单失败计数 `attempts` 不增；**撤销回红**：恢复 `FfiBlobProvider.pause` 调 `revoke()` 即回红。 |
| `TC-CORE-007` | E2 Android 扩展 | 既有 `FlowEngine.kt` + `IrohBlobsProviderBridge` + 真实 `libtransport.so` + 本地 daemon | **红**：基线 `IrohBlobsProviderBridge.kt:104` `native.revoke` 导致 `2s` 重试抛 `IllegalStateException(NotImported)`；**绿**：2 MiB 首段后连续注入断流，受控时钟跑满 `2s + 4s` 两段重试复用原导入（原生导入次数恒为 `1`）并连同后续 64 KiB 顺序确认，结束后引用归 `0`；**撤销回红**：恢复 `native.revoke` 即回红。 |
| `TC-CORE-008` | E2 Rust + 双端真桥快检 | 进 FFI 前门闩、`online_endpoint().await` 上线等待门闩、发布后返回前门闩、`stop_lease` 清槽后快照复核门闩与已克隆旧 handler 切换门闩 | **红**：无单调 `serve_reservation_id`、无 `lease_gen`/`slot.active.is_some()` 复核或无同锁 `disable_accepting` 时，同配对旧 `serve` A 在取消或上线等待恢复后会抢占替换已活跃的 B，清槽后快照返回过期状态或旧 handler 继续接纳连接；**绿**：① **同配对抢槽三时序反证**：分别将旧 A 卡在**进 FFI 前**、**`online_endpoint().await` 上线等待中**与**原生发布后返回前**，让同配对 B 先装入槽位并实际读出字节——前两种时序下 A **零发布**（预约失效立即放弃、完全不动 B），第三种时序下 A 仅按自身 `served.lease_gen` 条件 `stop_lease` 清理且**绝不触碰 B**；② 已派发尚未进 FFI 时跨断开：旧导入**在 FFI 入口拒绝，打开文件或复制 FD 次数为零**；③ 并发 `stop_lease(gen_A)` 清槽（未增代次）后 `lease_health_snapshot(gen_A)` 因复核 `slot.active.is_some()` 为假精确返 `NoLease`；④ 已拿旧 handler 克隆后切换槽位，旧 `handler.accept` 立即拒收；**撤销回红**：移除 `serve_reservation_id` 最终短锁校验、前置 `expected_epoch`、`slot.active.is_some()` 复核、`lease_gen` 校验或 `disable_accepting` 同锁设置即回红。 |
| `TC-CORE-009` | E2 Rust + iOS/Android 扩展 | 已选条目未进 importer 门闩、等待 `import_lock` 排队门闩、已派发未进 FFI 门闩、长哈希跨断开门闩、目录回退拒收与 Android `withContext(io)` 取消门闩及按 `(hash, import_id)` 持有计数探针 | **红**：在 importer 内或拿住 `import_lock` 后才读全局 `current_revoke_epoch()`、过期代次落入导入重试重领代次、原生成功后在回退抛错或切 dispatcher 取消前未建释放兜底、或按裸 `hash` 释放，均会导致跨同电脑重配写入旧导入或泄漏/误清持有句柄；**绿**：① **原配对所有权与同电脑重配反证**：旧条目**已选中但尚未开始执行 importer** 时触发断开并在**同一台电脑重新配对**后才放门闩，以及在**已派发未进 FFI**、**等待 `import_lock` 排队**与**长哈希途中**分别跨断开/重配——均断言旧导入**零打开文件/复制 FD、零入表、订单未增失败**，且首次导入因 `RevokedEpoch` 返回后**不会重新领取代次**，新配对导入与供数完全正常；② **原生返回即建释放兜底反证**：分别触发 **iOS 原生导入成功但 `FolderImporter` 拒收回退抛错**，以及 **Android 原生导入成功但在 `withContext(io)` 恢复至外层之前协程取消**——均断言本次 `import_id` 引用归 `0`，且同 `hash` 其他活跃持有者仍可正常读取；③ 自动、手选、多路径同内容与全退出边（确认、回执失配、跃迁未命中、`pathFailure`、`peerFailure`、`pairingLost`、`versionMismatch`、取消）均仅释放自身 `import_id`，全部退出后归 `0`；**撤销回红**：改为在 importer 或拿 `import_lock` 后现读 `revoke_epoch`、允许过期代次重领代次、移除原生返回同段释放兜底或退回按裸 `hash` 全删即回红。 |
| `#2476` 假替身补强 | E2 iOS/Android 快检 | 既有 `apps/ios/Packages/PPassCore/Tests/PPassCoreTests/Flow/PathFailureRetryTests.swift` 与 `apps/android/app/src/test/java/com/hawkeyexb/ppass/backup/flow/C2308PathFailureRetryTest.kt` | 保留既有脚本化 `2s + 4s` 退避时序单测，同时由 `TC-CORE-005`..`TC-CORE-009` 接入真实原生库锁死「回退 `revoke` 必红」，消除内存假 `BlobProvider` 漏检。 |
| `TC-CORE-016` | E3 真机 | 既有真机断网续传链路（联合 `#2475`） | 真机传 512 MiB 验证 ≥32 MiB 后断网 5 s 切网，同轮自动短重试复用原导入续传成功，订单不进 `FAILED`。 |
| `TC-CORE-017` | E3 真机 | 既有双机并发链路（联合 `#2475`） | iOS + Android 双机并发传同 `hash` / 异 `hash` 256 MiB 并触发 GC，活跃条目互不误清、独立确认。 |
| `TC-SOAK-006` / `007` / `016` | Tier-3 夜间与周末真机 | 既有长跑与多切网链路（联合 `#2475` / `#2479` / `#2482`） | 2 h 桌面、8 h 手机泡机及 6–12 GiB 多次 Wi-Fi/蜂窝切网，未变源文件零重复整文件重导，排空后 `TempTag`/FD 零累积增长。 |

## `.github/core-paths.txt` 门禁分级与合入条件

- **路径命中与级别判定**：
  - `crates/transport/**` 命中 `.github/core-paths.txt:40`（`+ crates/transport/**`）。
  - 同时改动 `apps/ios/**` 与 `apps/android/**` 生产代码（命中 `tools/flow/acceptance-gate.sh` 的用户可见范围）。
  - 按 `tools/flow/acceptance-gate.sh` 分类规则，本方案对应的代码实现 PR 判定为 **`core`（人控·用户可见核心）**。
- **合入硬条件**：
  1. 本决策文档先合入 `origin/main` 且状态维持 `已采纳`。
  2. 代码实现 PR（`closes #2476`）正文必须引用 `docs/decisions/2026-12-26-0142-mobile-pause-lease-lifecycle.md`。
  3. 四端 CI 全绿 + 独立评审通过，且落地 `TC-CORE-005`..`TC-CORE-009` 真实原生桥接反证测试。
  4. 合入 PR 不附带真机验收行；合入后随 `0.14.2` 版本验收台账在真机清零核销。

## 备选方案（未采纳）

1. **保持 `pause()` 调用 `revoke()`，改由 `FlowEngine` 在 `2s` / `4s` 重试前每次重新导入整个文件**：
   - 违背短重试语义：大视频（数 GB）每次瞬时切网都要重新读取整文件并重算 Bao 树，耗尽短重试窗口、加剧手机存储 I/O 与发热，且无法消除跨断开导入排队、同配对抢槽与原生返回空窗泄漏。
2. **仅在移动端桥接层维护可变 `active` 单槽，按 `(orderId, leaseToken)` 做暂停与快照门控**：
   - 同轮短重试的 `(orderId, leaseToken)` 不变，无法区分同订单旧尝试 A 与新尝试 B，且桥接锁与原生锁之间仍存在抢占空窗；必须将 `lease_gen` 与 `serve_reservation_id` 下沉至 Rust 生效点原子校验。
3. **在进入 importer 或拿到 `import_lock` 后再读取全局 `current_revoke_epoch()`**：
   - 无法拦截「已选条目但尚未进 importer」「已派发未进 FFI」及「在 `import_lock` 上排队」期间跨断开或同电脑重配的旧调用；该旧调用醒来后会领到新代次并合法写入新配对表。
4. **放宽或改动 `2s + 4s` 退避常量，或把 `NotImported` 改归为 `pathFailure` 掩盖症状**：
   - 属于掩盖根因的打补丁做法；真正的 `NotImported` 属于单件状态异常，保留其 `itemFailure` 分类才能在未来出现真实回归时第一时间暴露。

## 后果、最坏失效分析与明确不做

### 后果与代价

- `BlobsProvider` 与 UniFFI 边界新增 `expected_epoch`、`serve_reservation_id`、`lease_gen` 与 `import_id` 四个显式单调标识符，双端导入与供数桥接代码量略有增加，但彻底消除了隐式全局单槽状态与跨异步边界的时序竞态。
- 每次 `serve_leased` 均创建新的 `StopAwareBlobsProtocol`（轻量化对象，复用既有底层端点与存储），替代原地 `reset` 旧 handler，换取在飞连接与统计事件的完全代次隔离。

### 最坏失效分析

- **某移动端新入口绕过所有者令牌直接读取全局 `current_revoke_epoch()`**：生产交付链禁用无 `expected_epoch` / 无 `lease_gen` 的旧 FFI 包装，仅允许由配对状态所有者签发的不可变 `ImportOwnershipToken` 进入导入端口。
- **单件退出路径漏进 `withHeldImport` 或原生返回后在本地校验抛错导致 `TempTag` 滞留**：所有导入入口强制在接到原生 `ImportHandle` 的同一执行段先建立释放兜底，外层统一收束到单一 `withHeldImport` 的 `defer` / `finally`，并由 `TC-CORE-009` 覆盖全退出边与目录回退/协程取消空窗。
- **预约释放漏调导致后续 `serve` 阻塞**：`begin_serve_reservation()` 采用单调覆盖语义，任何更新的 `serve` 预领都会自然作废更早预约，不会因旧调用漏调 `cancel_serve_reservation` 而死锁后续供数。

### 明确不做

- 不修改既有 `2s + 4s` 路径失败短重试退避常量（`FlowEngine.swift:244`、`FlowEngine.kt:1668`），不改变 `NotImported -> itemFailure` 分类语义；
- 不改变外部素材目录的零拷贝存储隔离、冷却持久化与分页对账（归 `#2482`）；
- 不修改桌面连接池、控制面 `F/S/R` 预算或协议消息结构（分归 `#2475` / `#2479`）；
- 不修改 `.github/core-paths.txt`。
